-- 015_trash.sql · Thùng rác 30 ngày + hàng đợi dọn file R2 (Phase 6: P6-04, D-42)
--
-- Làm gì:     cột deleted_by trên spaces / items; hàm ghi chỉ-cho-nội-dung-còn-sống space_live /
--             item_live / can_write_space / can_write_item (can_edit_item giữ nguyên: đổi nó sẽ âm
--             thầm đổi get_quiz flags, get_lesson source, quiz_stats và policy của 012 / 014);
--             mọi đường ghi nội dung báo in_trash khi mục / không gian nằm trong thùng rác
--             (quiz_guard, lesson_guard, save_link_item, set_item_file, register_asset,
--             rename_asset, delete_assets, can_write_content_object, can_write_public_media,
--             set_space_password, publish_space, reorder_items, policy items / links / quizzes /
--             quiz_sections / questions, trigger check_item_row + spaces_trash_guard); slug của
--             dòng trong thùng rác vẫn giữ chỗ (slug_taken, detail in_trash); bảng
--             storage_gc_queue; RPC trash_space / trash_item / restore_space / restore_item /
--             purge_space / purge_item / list_trash / claim_storage_gc / ack_storage_gc; hàm
--             purge_expired_trash (không cấp cho client; job pg_cron nằm ở
--             supabase/proposals/015b_purge_trash.sql, chờ chủ dự án duyệt). INSERT items của
--             người không phải admin: id do server sinh (như spaces ở 011). claim_storage_gc bỏ
--             dòng đã nhận storage_gc_max_attempts() (10) lần.
-- Chạy trước: 014_annotations.
-- Chạy lại:   an toàn (create or replace, drop ... if exists, add column if not exists).
--
-- Luật (04-access-control.md §9):
--   R1 người học thấy không gian / mục trong thùng rác như không tồn tại (not_found, đã đúng từ 003).
--   R2 người sửa được không gian (can_edit_space) vẫn đọc được mục trong thùng rác.
--   R3 ghi nội dung vào mục trong thùng rác, hoặc trong không gian trong thùng rác → in_trash.
--   R4 danh sách và số liệu tổng hợp bỏ dòng trong thùng rác (đã đúng từ 010 / 013 / 014).
--   R5 xoá vĩnh viễn = xoá cứng + đưa đường dẫn R2 vào storage_gc_queue.
--   R6 khôi phục mục cần không gian còn sống (space_in_trash).
-- Policy DELETE của bảng spaces / items giữ tới W16 (frontend đang chạy còn xoá thẳng, D-19).
--
-- Đặc tả: docs/project/baseline/04-access-control.md §9; 06-data-model.md §12; D-42.

-- Cột ---------------------------------------------------------------------------------

alter table public.spaces
  add column if not exists deleted_by uuid references public.profiles (id) on delete set null;
alter table public.items
  add column if not exists deleted_by uuid references public.profiles (id) on delete set null;

comment on column public.spaces.deleted_by is 'Người chuyển không gian vào thùng rác (trash_space).';
comment on column public.items.deleted_by is 'Người chuyển mục vào thùng rác (trash_item).';

create index if not exists spaces_trash_idx on public.spaces (deleted_at)
  where deleted_at is not null;
create index if not exists items_trash_idx on public.items (deleted_at)
  where deleted_at is not null;
create index if not exists spaces_deleted_by_idx on public.spaces (deleted_by)
  where deleted_by is not null;
create index if not exists items_deleted_by_idx on public.items (deleted_by)
  where deleted_by is not null;

-- Hàng đợi dọn file R2 -----------------------------------------------------------------

-- Xoá vĩnh viễn ghi đường dẫn vào đây trong cùng transaction với lệnh xoá; trang thùng rác của
-- admin lấy ra (claim_storage_gc), gọi Edge Function `files` action delete, rồi xác nhận
-- (ack_storage_gc). Chỉ admin dọn được: không gian đã xoá hẳn thì 004 can_delete_content_object
-- chỉ trả true cho admin. space_id không có khoá ngoại (dòng không gian đã bị xoá).
create table if not exists public.storage_gc_queue (
  id bigint generated always as identity primary key,
  area text not null check (area in ('content', 'public')),
  path text not null check (char_length(path) between 3 and 512),
  space_id uuid,
  enqueued_at timestamptz not null default now(),
  claimed_at timestamptz,
  attempts int not null default 0,
  unique (area, path)
);

create index if not exists storage_gc_queue_claim_idx
  on public.storage_gc_queue (claimed_at nulls first, id);

-- RLS bật, không policy nào: chỉ hàm security definer đụng tới.
alter table public.storage_gc_queue enable row level security;
revoke all on table public.storage_gc_queue from anon, authenticated;

-- Hàm phụ -----------------------------------------------------------------------------

-- Thời gian giữ trong thùng rác.
create or replace function public.trash_retention()
returns interval
language sql
immutable
set search_path = ''
as $$
  select interval '30 days';
$$;

-- Số lần nhận tối đa một dòng storage_gc_queue (claim_storage_gc). Quá số này mà chưa ack thì
-- dòng nằm lại làm dòng chết, không được nhận nữa.
create or replace function public.storage_gc_max_attempts()
returns int
language sql
immutable
set search_path = ''
as $$
  select 10;
$$;

create or replace function public.space_live(p_space_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from public.spaces s where s.id = p_space_id and s.deleted_at is null);
$$;

create or replace function public.item_live(p_item_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.items i
    join public.spaces s on s.id = i.space_id
    where i.id = p_item_id and i.deleted_at is null and s.deleted_at is null
  );
$$;

-- Quyền ghi nội dung = quyền sửa + còn sống. Chỉ dùng cho đường ghi; đọc vẫn theo can_edit_*.
create or replace function public.can_write_space(p_space_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select public.can_edit_space(p_space_id) and public.space_live(p_space_id);
$$;

create or replace function public.can_write_item(p_item_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select public.can_edit_item(p_item_id) and public.item_live(p_item_id);
$$;

-- Trigger -----------------------------------------------------------------------------

-- Như 003 (type / space_id bất biến, created_by mặc định), thêm:
--   INSERT: người gọi qua API không phải admin không đặt được deleted_at / deleted_by; thêm mục
--           vào không gian trong thùng rác → in_trash (chỉ báo cho người sửa được không gian,
--           người khác nhận lỗi RLS như cũ).
--   UPDATE: không phải admin mà đổi deleted_at / deleted_by không qua RPC thùng rác (cờ
--           studyvault.trash_rpc) → forbidden_field; sửa mục vẫn nằm trong thùng rác, hoặc thuộc
--           không gian trong thùng rác → in_trash (chỉ đổi sort_order thì cho qua).
--   Slug đang bị một mục trong thùng rác giữ → slug_taken, detail in_trash.
-- GUC "role" giữ 'authenticated' cả bên trong hàm security definer, nên luật áp cho mọi RPC ghi;
-- RPC thùng rác bật cờ để đi qua.
create or replace function public.check_item_row()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_api boolean := public.is_api_caller();
  v_restricted boolean := v_api and not public.is_admin();
  v_flag boolean := coalesce(current_setting('studyvault.trash_rpc', true), '') = 'on';
begin
  if tg_op = 'UPDATE' then
    if new.type is distinct from old.type then
      raise exception 'item_type_immutable' using errcode = 'P0001';
    end if;
    -- Đường dẫn file trong Storage chứa space_id, nên không cho chuyển mục sang không gian khác.
    if new.space_id is distinct from old.space_id then
      raise exception 'item_space_immutable' using errcode = 'P0001';
    end if;
    if v_api and not v_flag then
      if v_restricted and (new.deleted_at is distinct from old.deleted_at
                           or new.deleted_by is distinct from old.deleted_by) then
        raise exception 'forbidden_field' using errcode = '42501';
      end if;
      if ((old.deleted_at is not null and new.deleted_at is not null)
          or not public.space_live(old.space_id))
         and (to_jsonb(new) - array['sort_order', 'updated_at'])
             is distinct from (to_jsonb(old) - array['sort_order', 'updated_at']) then
        raise exception 'in_trash' using errcode = 'P0001';
      end if;
    end if;
  else
    if new.created_by is null then
      new.created_by := auth.uid();
    end if;
    if v_restricted then
      -- id do server sinh (như spaces ở 011): không cho tạo mục trùng id một mục đã xoá hẳn ở
      -- không gian khác. Nếu không, đường dẫn R2 <không gian cũ>/<id>/… còn trong storage_gc_queue
      -- thành can_delete_content_object = false với cả admin, kẹt hàng đợi dọn R2.
      new.id := gen_random_uuid();
      new.deleted_at := null;
      new.deleted_by := null;
    end if;
    if v_api and not public.space_live(new.space_id) and public.can_edit_space(new.space_id) then
      raise exception 'in_trash' using errcode = 'P0001';
    end if;
  end if;
  if (tg_op = 'INSERT' or new.slug is distinct from old.slug)
     and exists (select 1 from public.items x
                 where x.space_id = new.space_id and x.slug = new.slug and x.id <> new.id
                   and x.deleted_at is not null) then
    raise exception 'slug_taken' using errcode = 'P0001', detail = 'in_trash';
  end if;
  return new;
end;
$$;

-- spaces: check_space_row (011) đã chặn đổi deleted_at không qua cờ. Trigger này (chạy sau nó,
-- tên xếp sau) thêm: deleted_by như deleted_at; sửa không gian vẫn nằm trong thùng rác → in_trash
-- (chỉ đổi sort_order thì cho qua: reorder_spaces của admin); slug đang bị không gian trong
-- thùng rác giữ → slug_taken, detail in_trash. Security definer: thấy cả không gian của người khác.
create or replace function public.check_space_trash()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_api boolean := public.is_api_caller();
  v_restricted boolean := v_api and not public.is_admin();
  v_flag boolean := coalesce(current_setting('studyvault.trash_rpc', true), '') = 'on';
begin
  if tg_op = 'INSERT' then
    if v_restricted then
      new.deleted_by := null;
    end if;
  elsif v_api and not v_flag then
    if v_restricted and new.deleted_by is distinct from old.deleted_by then
      raise exception 'forbidden_field' using errcode = '42501';
    end if;
    if old.deleted_at is not null and new.deleted_at is not null
       and (to_jsonb(new) - array['sort_order', 'updated_at'])
           is distinct from (to_jsonb(old) - array['sort_order', 'updated_at']) then
      raise exception 'in_trash' using errcode = 'P0001';
    end if;
  end if;
  if (tg_op = 'INSERT' or new.slug is distinct from old.slug)
     and exists (select 1 from public.spaces x
                 where x.slug = new.slug and x.id <> new.id and x.deleted_at is not null) then
    raise exception 'slug_taken' using errcode = 'P0001', detail = 'in_trash';
  end if;
  return new;
end;
$$;

drop trigger if exists spaces_trash_guard on public.spaces;
create trigger spaces_trash_guard
  before insert or update on public.spaces
  for each row execute function public.check_space_trash();

-- Guard của quiz / bài học: như 007 / 009, thêm in_trash ở nhánh p_edit ------------------

create or replace function public.quiz_guard(p_item_id uuid, p_edit boolean)
returns void
language plpgsql
volatile
set search_path = ''
as $$
begin
  if p_item_id is null
     or not exists (select 1 from public.quizzes q where q.item_id = p_item_id)
     or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if p_edit then
    if not public.can_edit_item(p_item_id) then
      raise exception 'forbidden' using errcode = '42501';
    end if;
    if not public.item_live(p_item_id) then
      raise exception 'in_trash' using errcode = 'P0001';
    end if;
    perform 1 from public.quizzes q where q.item_id = p_item_id for update;
  end if;
end;
$$;

create or replace function public.lesson_guard(p_item_id uuid, p_edit boolean)
returns void
language plpgsql
volatile
set search_path = ''
as $$
begin
  if p_item_id is null
     or not exists (select 1 from public.lessons l where l.item_id = p_item_id)
     or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if p_edit then
    if not public.can_edit_item(p_item_id) then
      raise exception 'forbidden' using errcode = '42501';
    end if;
    if not public.item_live(p_item_id) then
      raise exception 'in_trash' using errcode = 'P0001';
    end if;
    perform 1 from public.lessons l where l.item_id = p_item_id for update;
  end if;
end;
$$;

-- File R2: như 004, không ký upload vào mục / không gian trong thùng rác ----------------------

create or replace function public.can_write_content_object(p_path text)
returns boolean
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_parts text[];
  v_space uuid;
  v_item uuid;
begin
  if not public.valid_file_path(p_path) then
    return false;
  end if;
  v_parts := string_to_array(p_path, '/');
  if cardinality(v_parts) < 3 then
    return false;
  end if;
  v_space := public.path_uuid(v_parts[1]);
  if v_space is null or not public.can_write_space(v_space) then
    return false;
  end if;
  if v_parts[2] = '_shared' then
    return true;
  end if;
  v_item := public.path_uuid(v_parts[2]);
  return v_item is not null
         and exists (select 1 from public.items i
                     where i.id = v_item and i.space_id = v_space and i.deleted_at is null);
end;
$$;

-- Edge Function `files` cũng dùng hàm này để xoá ảnh bìa (khu public): không gian đã xoá hẳn
-- (không còn dòng) vẫn cho admin xoá như trước, để hàng đợi dọn được bìa của không gian đã purge.
create or replace function public.can_write_public_media(p_path text)
returns boolean
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_parts text[];
  v_space uuid;
begin
  if not public.valid_file_path(p_path) then
    return false;
  end if;
  v_parts := string_to_array(p_path, '/');
  if v_parts[1] = 'site' then
    return public.is_admin();
  end if;
  if v_parts[1] = 'covers' and cardinality(v_parts) >= 3 then
    v_space := public.path_uuid(v_parts[2]);
    return public.can_edit_space(v_space)
           and not exists (select 1 from public.spaces s
                           where s.id = v_space and s.deleted_at is not null);
  end if;
  return false;
end;
$$;

-- RPC ghi: như 003 / 005 / 009 / 011, thêm in_trash ------------------------------------------

create or replace function public.set_space_password(p_space_id uuid, p_password text)
returns int
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_version int;
begin
  if not public.can_manage_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.space_live(p_space_id) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;

  if p_password is null then
    if exists (select 1 from public.spaces s where s.id = p_space_id
               and s.visibility = 'password' and s.status = 'published') then
      raise exception 'password_required' using errcode = 'P0001',
        hint = 'Đổi mức truy cập hoặc gỡ xuất bản trước khi gỡ mật khẩu.';
    end if;
    delete from public.space_secrets where space_id = p_space_id;
  else
    -- bcrypt chỉ dùng 72 byte đầu.
    if char_length(p_password) < 4 or octet_length(p_password) > 72 then
      raise exception 'invalid_password_length' using errcode = '22023';
    end if;
    insert into public.space_secrets (space_id, password_hash)
    values (p_space_id, extensions.crypt(p_password, extensions.gen_salt('bf', 10)))
    on conflict (space_id) do update set password_hash = excluded.password_hash;
  end if;

  perform set_config('studyvault.password_rpc', 'on', true);
  update public.spaces set password_version = password_version + 1
  where id = p_space_id
  returning password_version into v_version;
  perform set_config('studyvault.password_rpc', 'off', true);
  return v_version;
end;
$$;

create or replace function public.publish_space(p_space_id uuid, p_publish boolean)
returns text
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_status text;
begin
  if not public.can_manage_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.space_live(p_space_id) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;
  -- check_space_row chặn xuất bản không gian 'password' chưa có mật khẩu.
  update public.spaces
  set status = case when p_publish then 'published' else 'draft' end
  where id = p_space_id
  returning status into v_status;
  if v_status is null then
    raise exception 'not_found' using errcode = 'P0002';
  end if;
  return v_status;
end;
$$;

-- Sắp xếp lại mục: p_ids phải là đúng toàn bộ mục (chưa xoá) của không gian, theo thứ tự mới.
create or replace function public.reorder_items(p_space_id uuid, p_ids uuid[])
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
begin
  if not public.can_edit_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.space_live(p_space_id) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;
  if coalesce(cardinality(p_ids), 0) <> (select count(distinct x) from unnest(p_ids) x)
     or exists (select 1 from unnest(p_ids) x
                where not exists (select 1 from public.items i
                                  where i.id = x and i.space_id = p_space_id
                                    and i.deleted_at is null))
     or cardinality(p_ids) <> (select count(*) from public.items i
                               where i.space_id = p_space_id and i.deleted_at is null) then
    raise exception 'invalid_ids' using errcode = '22023';
  end if;
  update public.items i set sort_order = (x.ord * 10)::int
  from unnest(p_ids) with ordinality as x(id, ord)
  where i.id = x.id and i.space_id = p_space_id;
end;
$$;

-- p_item_id null = tạo mới. p_data: { slug, title, summary?, group_label?, status?, url, note_md? }.
create or replace function public.save_link_item(p_space_id uuid, p_item_id uuid, p_data jsonb)
returns uuid
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_id uuid := p_item_id;
  v_status text := coalesce(p_data ->> 'status', 'draft');
begin
  if not public.can_edit_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.space_live(p_space_id)
     or (v_id is not null and exists (select 1 from public.items i
                                      where i.id = v_id and i.space_id = p_space_id
                                        and i.deleted_at is not null)) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;
  if jsonb_typeof(p_data) is distinct from 'object' or v_status not in ('draft', 'published') then
    raise exception 'invalid_input' using errcode = '22023';
  end if;

  if v_id is null then
    insert into public.items (space_id, type, slug, title, summary, group_label, status, sort_order)
    values (p_space_id, 'link', p_data ->> 'slug', p_data ->> 'title',
            nullif(btrim(p_data ->> 'summary'), ''), nullif(btrim(p_data ->> 'group_label'), ''),
            v_status,
            coalesce((select max(i.sort_order) + 10 from public.items i
                      where i.space_id = p_space_id), 10))
    returning id into v_id;
  else
    update public.items
    set slug = p_data ->> 'slug',
        title = p_data ->> 'title',
        summary = nullif(btrim(p_data ->> 'summary'), ''),
        group_label = nullif(btrim(p_data ->> 'group_label'), ''),
        status = v_status
    where id = v_id and space_id = p_space_id and type = 'link';
    if not found then
      raise exception 'not_found' using errcode = 'P0002';
    end if;
  end if;

  insert into public.links (item_id, url, note_md)
  values (v_id, p_data ->> 'url', nullif(btrim(p_data ->> 'note_md'), ''))
  on conflict (item_id) do update set url = excluded.url, note_md = excluded.note_md;

  return v_id;
end;
$$;

-- Như 009. Trả { item_file: {...}, previous_path }.
create or replace function public.set_item_file(p_item_id uuid, p_file jsonb)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_type text;
  v_key text;
  v_old public.item_files;
  v_row public.item_files;
  v_prev text;
begin
  if p_item_id is null or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_item(p_item_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.item_live(p_item_id) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;
  -- Khoá mục: các lần gắn file cùng mục chạy tuần tự.
  select i.type into v_type from public.items i where i.id = p_item_id for update;
  if v_type not in ('pdf', 'html') then
    raise exception 'item_type_mismatch' using errcode = 'P0001';
  end if;
  if jsonb_typeof(p_file) is distinct from 'object' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'not_object';
  end if;
  for v_key in select jsonb_object_keys(p_file) loop
    if v_key not in ('storage_path', 'mime', 'size_bytes', 'original_name', 'sha256',
                     'page_count', 'allow_download') then
      raise exception 'invalid_input' using errcode = '22023', detail = 'unknown_key:' || v_key;
    end if;
  end loop;
  -- Kiểu JSON của từng khoá (giá trị do trigger check_item_file_row kiểm).
  if jsonb_typeof(p_file -> 'storage_path') not in ('string') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'storage_path';
  end if;
  if jsonb_typeof(p_file -> 'mime') not in ('string') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'mime';
  end if;
  if jsonb_typeof(p_file -> 'size_bytes') not in ('number')
     or (p_file ->> 'size_bytes') !~ '^[0-9]{1,12}$' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'size_bytes';
  end if;
  if jsonb_typeof(p_file -> 'original_name') not in ('string', 'null') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'original_name';
  end if;
  if jsonb_typeof(p_file -> 'sha256') not in ('string', 'null') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'sha256';
  end if;
  if jsonb_typeof(p_file -> 'page_count') not in ('number', 'null')
     or (jsonb_typeof(p_file -> 'page_count') = 'number'
         and (p_file ->> 'page_count') !~ '^[0-9]{1,6}$') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'page_count';
  end if;
  if jsonb_typeof(p_file -> 'allow_download') not in ('boolean') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'allow_download';
  end if;

  select * into v_old from public.item_files f where f.item_id = p_item_id;

  if p_file ? 'storage_path' then
    if not (p_file ? 'mime') then
      raise exception 'invalid_input' using errcode = '22023', detail = 'mime';
    end if;
    if not (p_file ? 'size_bytes') then
      raise exception 'invalid_input' using errcode = '22023', detail = 'size_bytes';
    end if;
    insert into public.item_files as f (item_id, storage_path, original_name, mime, size_bytes,
                                        sha256, page_count, allow_download)
    values (p_item_id, p_file ->> 'storage_path', p_file ->> 'original_name', p_file ->> 'mime',
            (p_file ->> 'size_bytes')::bigint, p_file ->> 'sha256',
            (p_file ->> 'page_count')::int,
            coalesce((p_file ->> 'allow_download')::boolean, v_old.allow_download, true))
    on conflict (item_id) do update
      set storage_path = excluded.storage_path,
          original_name = excluded.original_name,
          mime = excluded.mime,
          size_bytes = excluded.size_bytes,
          sha256 = excluded.sha256,
          page_count = excluded.page_count,
          allow_download = excluded.allow_download
    returning * into v_row;
    if v_old.storage_path is distinct from v_row.storage_path then
      v_prev := v_old.storage_path;
    end if;
  else
    if v_old.item_id is null then
      raise exception 'invalid_input' using errcode = '22023', detail = 'storage_path';
    end if;
    if p_file ? 'mime' or p_file ? 'size_bytes' or p_file ? 'sha256' then
      raise exception 'invalid_input' using errcode = '22023', detail = 'storage_path';
    end if;
    update public.item_files f
    set allow_download = coalesce((p_file ->> 'allow_download')::boolean, f.allow_download),
        original_name = case when p_file ? 'original_name' then p_file ->> 'original_name'
                             else f.original_name end,
        page_count = case when p_file ? 'page_count' then (p_file ->> 'page_count')::int
                          else f.page_count end
    where f.item_id = p_item_id
    returning * into v_row;
  end if;

  return jsonb_build_object('item_file', to_jsonb(v_row), 'previous_path', v_prev);
end;
$$;

-- Như 009. Trả dòng asset vừa tạo.
create or replace function public.register_asset(p_space_id uuid, p_asset jsonb)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_key text;
  v_item uuid;
  v_row public.assets;
  v_constraint text;
begin
  if p_space_id is null or not public.can_view_space(p_space_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.space_live(p_space_id) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;
  if jsonb_typeof(p_asset) is distinct from 'object' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'not_object';
  end if;
  for v_key in select jsonb_object_keys(p_asset) loop
    if v_key not in ('name', 'storage_path', 'mime', 'size_bytes', 'item_id', 'width', 'height',
                     'sha256') then
      raise exception 'invalid_input' using errcode = '22023', detail = 'unknown_key:' || v_key;
    end if;
  end loop;
  if jsonb_typeof(p_asset -> 'name') is distinct from 'string' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'name';
  end if;
  if jsonb_typeof(p_asset -> 'storage_path') is distinct from 'string' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'storage_path';
  end if;
  if jsonb_typeof(p_asset -> 'mime') is distinct from 'string' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'mime';
  end if;
  if jsonb_typeof(p_asset -> 'size_bytes') is distinct from 'number'
     or (p_asset ->> 'size_bytes') !~ '^[0-9]{1,12}$' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'size_bytes';
  end if;
  if jsonb_typeof(p_asset -> 'item_id') not in ('string', 'null') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'item_id';
  end if;
  if jsonb_typeof(p_asset -> 'item_id') = 'string' then
    v_item := public.path_uuid(p_asset ->> 'item_id');
    if v_item is null then
      raise exception 'invalid_input' using errcode = '22023', detail = 'item_id';
    end if;
    if exists (select 1 from public.items i where i.id = v_item and i.deleted_at is not null) then
      raise exception 'in_trash' using errcode = 'P0001';
    end if;
  end if;
  if jsonb_typeof(p_asset -> 'width') not in ('number', 'null')
     or (jsonb_typeof(p_asset -> 'width') = 'number' and (p_asset ->> 'width') !~ '^[0-9]{1,6}$') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'width';
  end if;
  if jsonb_typeof(p_asset -> 'height') not in ('number', 'null')
     or (jsonb_typeof(p_asset -> 'height') = 'number' and (p_asset ->> 'height') !~ '^[0-9]{1,6}$') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'height';
  end if;
  if jsonb_typeof(p_asset -> 'sha256') not in ('string', 'null') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'sha256';
  end if;

  if exists (select 1 from public.assets a
             where a.space_id = p_space_id and a.name = p_asset ->> 'name') then
    raise exception 'asset_name_taken' using errcode = 'P0001';
  end if;

  begin
    insert into public.assets (space_id, item_id, name, storage_path, mime, size_bytes, width,
                               height, sha256)
    values (p_space_id, v_item, p_asset ->> 'name', p_asset ->> 'storage_path',
            p_asset ->> 'mime', (p_asset ->> 'size_bytes')::bigint, (p_asset ->> 'width')::int,
            (p_asset ->> 'height')::int, p_asset ->> 'sha256')
    returning * into v_row;
  exception when unique_violation then
    -- Gửi song song cùng tên, hoặc đăng ký lại cùng một đường dẫn.
    get stacked diagnostics v_constraint = constraint_name;
    if v_constraint like '%storage_path%' then
      raise exception 'asset_path_taken' using errcode = 'P0001';
    end if;
    raise exception 'asset_name_taken' using errcode = 'P0001';
  end;

  return to_jsonb(v_row);
end;
$$;

-- Như 009. Trả { id, name, old_name }.
create or replace function public.rename_asset(p_asset_id uuid, p_name text)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_old public.assets;
begin
  select * into v_old from public.assets a where a.id = p_asset_id;
  if v_old.id is null or not public.can_view_asset(v_old.space_id, v_old.item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_space(v_old.space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.space_live(v_old.space_id)
     or (v_old.item_id is not null and not public.item_live(v_old.item_id)) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;
  if p_name is null then
    raise exception 'invalid_input' using errcode = '22023', detail = 'name';
  end if;
  if exists (select 1 from public.assets a
             where a.space_id = v_old.space_id and a.name = p_name and a.id <> p_asset_id) then
    raise exception 'asset_name_taken' using errcode = 'P0001';
  end if;
  begin
    update public.assets a set name = p_name where a.id = p_asset_id;
  exception when unique_violation then
    raise exception 'asset_name_taken' using errcode = 'P0001';
  end;
  return jsonb_build_object('id', p_asset_id, 'name', p_name, 'old_name', v_old.name);
end;
$$;

-- Như 009. Xoá tối đa 200 asset, tất cả hoặc không gì; trả đường dẫn R2 của chúng.
create or replace function public.delete_assets(p_ids uuid[])
returns text[]
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_id uuid;
  v_space uuid;
  v_item uuid;
  v_paths text[];
begin
  if p_ids is null or cardinality(p_ids) = 0 or cardinality(p_ids) > 200
     or array_position(p_ids, null) is not null then
    raise exception 'invalid_input' using errcode = '22023', detail = 'ids';
  end if;
  foreach v_id in array p_ids loop
    select a.space_id, a.item_id into v_space, v_item from public.assets a where a.id = v_id;
    if not found or not public.can_view_asset(v_space, v_item) then
      raise exception 'not_found' using errcode = 'P0001';
    end if;
    if not public.can_edit_space(v_space) then
      raise exception 'forbidden' using errcode = '42501';
    end if;
    if not public.space_live(v_space) or (v_item is not null and not public.item_live(v_item)) then
      raise exception 'in_trash' using errcode = 'P0001';
    end if;
  end loop;
  with d as (
    delete from public.assets a where a.id = any (p_ids) returning a.storage_path
  )
  select coalesce(array_agg(d.storage_path order by d.storage_path), '{}') into v_paths from d;
  return v_paths;
end;
$$;

-- Policy ghi: chỉ nội dung còn sống --------------------------------------------------------

-- items_update: USING giữ can_edit_space để trigger check_item_row báo in_trash rõ ràng (USING
-- lọc mất dòng thì client chỉ thấy 0 dòng). spaces_update giữ nguyên (003): trigger
-- spaces_trash_guard báo in_trash.
drop policy if exists items_insert on public.items;
create policy items_insert on public.items
  for insert to authenticated
  with check (public.can_write_space(space_id));

drop policy if exists items_update on public.items;
create policy items_update on public.items
  for update to authenticated
  using (public.can_edit_space(space_id))
  with check (public.can_write_space(space_id));

drop policy if exists links_write on public.links;
create policy links_write on public.links
  for all to authenticated
  using (public.can_write_item(item_id))
  with check (public.can_write_item(item_id));

drop policy if exists quizzes_update on public.quizzes;
create policy quizzes_update on public.quizzes
  for update to authenticated
  using (public.can_write_item(item_id))
  with check (public.can_write_item(item_id));

drop policy if exists quiz_sections_insert on public.quiz_sections;
create policy quiz_sections_insert on public.quiz_sections
  for insert to authenticated
  with check (public.can_write_item(quiz_id));

drop policy if exists quiz_sections_update on public.quiz_sections;
create policy quiz_sections_update on public.quiz_sections
  for update to authenticated
  using (public.can_write_item(quiz_id))
  with check (public.can_write_item(quiz_id));

drop policy if exists quiz_sections_delete on public.quiz_sections;
create policy quiz_sections_delete on public.quiz_sections
  for delete to authenticated
  using (public.can_write_item(quiz_id));

drop policy if exists questions_insert on public.questions;
create policy questions_insert on public.questions
  for insert to authenticated
  with check (public.can_write_item(quiz_id));

drop policy if exists questions_update on public.questions;
create policy questions_update on public.questions
  for update to authenticated
  using (public.can_write_item(quiz_id))
  with check (public.can_write_item(quiz_id));

drop policy if exists questions_delete on public.questions;
create policy questions_delete on public.questions
  for delete to authenticated
  using (public.can_write_item(quiz_id));

-- RPC thùng rác ----------------------------------------------------------------------------

-- Chuyển không gian vào thùng rác (người quản lý). Gọi lại khi đã ở thùng rác: không đổi gì.
-- Trả purge_at (thời điểm job xoá vĩnh viễn).
create or replace function public.trash_space(p_space_id uuid)
returns timestamptz
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_deleted timestamptz;
begin
  if p_space_id is null
     or not exists (select 1 from public.spaces s where s.id = p_space_id)
     or not public.can_view_space(p_space_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_manage_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  select s.deleted_at into v_deleted from public.spaces s where s.id = p_space_id for update;
  if v_deleted is null then
    perform set_config('studyvault.trash_rpc', 'on', true);
    update public.spaces set deleted_at = now(), deleted_by = auth.uid()
    where id = p_space_id
    returning deleted_at into v_deleted;
    perform set_config('studyvault.trash_rpc', 'off', true);
  end if;
  return v_deleted + public.trash_retention();
end;
$$;

-- Chuyển mục vào thùng rác (người sửa được không gian). Không gian đã ở thùng rác →
-- space_in_trash. Gọi lại khi mục đã ở thùng rác: không đổi gì. Trả purge_at.
create or replace function public.trash_item(p_item_id uuid)
returns timestamptz
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_item public.items%rowtype;
begin
  select * into v_item from public.items i where i.id = p_item_id;
  if not found or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_space(v_item.space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.space_live(v_item.space_id) then
    raise exception 'space_in_trash' using errcode = 'P0001';
  end if;
  select * into v_item from public.items i where i.id = p_item_id for update;
  if v_item.deleted_at is null then
    perform set_config('studyvault.trash_rpc', 'on', true);
    update public.items set deleted_at = now(), deleted_by = auth.uid()
    where id = p_item_id
    returning * into v_item;
    perform set_config('studyvault.trash_rpc', 'off', true);
  end if;
  return v_item.deleted_at + public.trash_retention();
end;
$$;

-- Khôi phục không gian (người quản lý), tuỳ chọn đổi slug. Slug của dòng trong thùng rác vẫn giữ
-- chỗ nên khôi phục với slug cũ luôn được. Không ở thùng rác: chỉ đổi slug nếu có p_new_slug.
-- Trả { id, slug }.
create or replace function public.restore_space(p_space_id uuid, p_new_slug text default null)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_slug text := nullif(lower(btrim(coalesce(p_new_slug, ''))), '');
  v_row public.spaces%rowtype;
begin
  if p_space_id is null
     or not exists (select 1 from public.spaces s where s.id = p_space_id)
     or not public.can_view_space(p_space_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_manage_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  perform set_config('studyvault.trash_rpc', 'on', true);
  update public.spaces
  set deleted_at = null, deleted_by = null, slug = coalesce(v_slug, slug)
  where id = p_space_id
  returning * into v_row;
  perform set_config('studyvault.trash_rpc', 'off', true);
  return jsonb_build_object('id', v_row.id, 'slug', v_row.slug);
end;
$$;

-- Khôi phục mục (người sửa được không gian), tuỳ chọn đổi slug. Không gian còn trong thùng rác →
-- space_in_trash (khôi phục không gian trước). Trả { id, slug, space_id }.
create or replace function public.restore_item(p_item_id uuid, p_new_slug text default null)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_slug text := nullif(lower(btrim(coalesce(p_new_slug, ''))), '');
  v_row public.items%rowtype;
begin
  select * into v_row from public.items i where i.id = p_item_id;
  if not found or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_space(v_row.space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.space_live(v_row.space_id) then
    raise exception 'space_in_trash' using errcode = 'P0001';
  end if;
  perform set_config('studyvault.trash_rpc', 'on', true);
  update public.items
  set deleted_at = null, deleted_by = null, slug = coalesce(v_slug, slug)
  where id = p_item_id
  returning * into v_row;
  perform set_config('studyvault.trash_rpc', 'off', true);
  return jsonb_build_object('id', v_row.id, 'slug', v_row.slug, 'space_id', v_row.space_id);
end;
$$;

-- Lõi xoá vĩnh viễn (không cấp cho client; RPC purge_* và purge_expired_trash gọi). Gom đường
-- dẫn R2 (file pdf / html, asset, ảnh bìa) vào storage_gc_queue rồi xoá dòng; cascade xoá quizzes,
-- questions, attempts, question_stats, lessons, item_files, assets, annotations, import_runs…
create or replace function public.trash_purge_item_core(p_item_id uuid)
returns text[]
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_space uuid;
  v_paths text[];
begin
  select i.space_id into v_space from public.items i where i.id = p_item_id;
  if v_space is null then
    return '{}';
  end if;
  with p as (
    select f.storage_path as path from public.item_files f where f.item_id = p_item_id
    union
    select a.storage_path from public.assets a where a.item_id = p_item_id
  ), q as (
    insert into public.storage_gc_queue (area, path, space_id)
    select 'content', p.path, v_space from p
    on conflict (area, path) do nothing
    returning path
  )
  select coalesce(array_agg(p.path order by p.path), '{}') into v_paths from p;
  delete from public.items where id = p_item_id;
  return v_paths;
end;
$$;

create or replace function public.trash_purge_space_core(p_space_id uuid)
returns text[]
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_cover text;
  v_paths text[];
begin
  select s.cover_path into v_cover from public.spaces s where s.id = p_space_id;
  if not found then
    return '{}';
  end if;
  with p as (
    select 'content'::text as area, f.storage_path as path
    from public.item_files f join public.items i on i.id = f.item_id
    where i.space_id = p_space_id
    union
    select 'content', a.storage_path from public.assets a where a.space_id = p_space_id
    union
    -- Chỉ ảnh bìa nằm dưới tiền tố của chính không gian này.
    select 'public', v_cover
    where v_cover like 'covers/' || p_space_id::text || '/%' and public.valid_file_path(v_cover)
  ), q as (
    insert into public.storage_gc_queue (area, path, space_id)
    select p.area, p.path, p_space_id from p
    on conflict (area, path) do nothing
    returning path
  )
  select coalesce(array_agg(p.path order by p.area, p.path), '{}') into v_paths from p;
  delete from public.spaces where id = p_space_id;
  return v_paths;
end;
$$;

-- Xoá vĩnh viễn không gian đã ở thùng rác (người quản lý). Chưa ở thùng rác → not_in_trash.
-- Trả đường dẫn R2 đã đưa vào hàng đợi.
create or replace function public.purge_space(p_space_id uuid)
returns text[]
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_deleted timestamptz;
begin
  if p_space_id is null
     or not exists (select 1 from public.spaces s where s.id = p_space_id)
     or not public.can_view_space(p_space_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_manage_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  select s.deleted_at into v_deleted from public.spaces s where s.id = p_space_id for update;
  if v_deleted is null then
    raise exception 'not_in_trash' using errcode = 'P0001';
  end if;
  return public.trash_purge_space_core(p_space_id);
end;
$$;

-- Xoá vĩnh viễn mục đã ở thùng rác (người sửa được không gian). Chưa ở thùng rác → not_in_trash.
-- Không gian đang ở thùng rác → space_in_trash (như trash_item / restore_item): mục của không gian
-- trong thùng rác đi theo không gian (list_trash cũng không liệt kê), không ai xoá hẳn riêng lẻ
-- được, kể cả người cùng sửa không thấy chúng.
create or replace function public.purge_item(p_item_id uuid)
returns text[]
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_item public.items%rowtype;
begin
  select * into v_item from public.items i where i.id = p_item_id;
  if not found or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_space(v_item.space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  -- Khoá dòng không gian (FOR SHARE): trash_space chạy song song không lọt giữa kiểm tra và xoá.
  perform 1 from public.spaces s where s.id = v_item.space_id for share;
  if not public.space_live(v_item.space_id) then
    raise exception 'space_in_trash' using errcode = 'P0001';
  end if;
  select * into v_item from public.items i where i.id = p_item_id for update;
  if v_item.deleted_at is null then
    raise exception 'not_in_trash' using errcode = 'P0001';
  end if;
  return public.trash_purge_item_core(p_item_id);
end;
$$;

-- Trang thùng rác: { spaces: [...], items: [...] }. spaces = không gian người gọi quản lý được;
-- items = mục trong thùng rác của không gian còn sống mà người gọi sửa được (mục của không gian
-- trong thùng rác đi theo không gian). Mới xoá trước.
create or replace function public.list_trash()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not (public.is_admin() or public.is_editor()) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  return jsonb_build_object(
    'spaces', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', s.id, 'slug', s.slug, 'title', s.title, 'visibility', s.visibility,
               'status', s.status, 'deleted_at', s.deleted_at, 'deleted_by', s.deleted_by,
               'deleted_by_name', p.display_name,
               'purge_at', s.deleted_at + public.trash_retention(),
               'item_count', (select count(*) from public.items i
                              where i.space_id = s.id and i.deleted_at is null))
             order by s.deleted_at desc, s.id)
      from public.spaces s
      left join public.profiles p on p.id = s.deleted_by
      where s.deleted_at is not null and public.can_manage_space(s.id)), '[]'::jsonb),
    'items', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', i.id, 'slug', i.slug, 'title', i.title, 'type', i.type,
               'status', i.status, 'space_id', s.id, 'space_slug', s.slug,
               'space_title', s.title, 'deleted_at', i.deleted_at, 'deleted_by', i.deleted_by,
               'deleted_by_name', p.display_name,
               'purge_at', i.deleted_at + public.trash_retention(),
               'question_count', q.question_count)
             order by i.deleted_at desc, i.id)
      from public.items i
      join public.spaces s on s.id = i.space_id
      left join public.profiles p on p.id = i.deleted_by
      left join public.quizzes q on q.item_id = i.id
      where i.deleted_at is not null and s.deleted_at is null
        and public.can_edit_space(s.id)), '[]'::jsonb)
  );
end;
$$;

-- Hàng đợi dọn R2 (admin) -------------------------------------------------------------------

-- Lấy tối đa p_limit (1…500) dòng chưa ai nhận, hoặc đã nhận quá 15 phút mà chưa xác nhận.
-- Dòng đã nhận storage_gc_max_attempts() lần mà vẫn chưa ack thì thôi (dòng chết, ở lại bảng để
-- admin xem bằng SQL), để một đường dẫn hỏng không kéo cả lô theo mãi.
create or replace function public.claim_storage_gc(p_limit int default 100)
returns table (id bigint, area text, path text)
language plpgsql
volatile
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  return query
  with c as (
    select g.id from public.storage_gc_queue g
    where (g.claimed_at is null or g.claimed_at < now() - interval '15 minutes')
      and g.attempts < public.storage_gc_max_attempts()
    order by g.id
    limit least(greatest(coalesce(p_limit, 100), 1), 500)
    for update skip locked
  )
  update public.storage_gc_queue g
  set claimed_at = now(), attempts = g.attempts + 1
  from c
  where g.id = c.id
  returning g.id, g.area, g.path;
end;
$$;

-- Xác nhận đã xoá trên R2: bỏ khỏi hàng đợi. Trả số dòng đã bỏ.
create or replace function public.ack_storage_gc(p_ids bigint[])
returns int
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_n int;
begin
  if not public.is_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  delete from public.storage_gc_queue g where g.id = any (coalesce(p_ids, '{}'));
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

-- Job xoá vĩnh viễn (không cấp cho client). Lịch pg_cron 'studyvault-purge-trash' (04:20 UTC
-- mỗi ngày) nằm ở supabase/proposals/015b_purge_trash.sql, chờ chủ dự án duyệt.
-- Trả { spaces, items } = số dòng đã xoá.
create or replace function public.purge_expired_trash()
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_id uuid;
  v_spaces int := 0;
  v_items int := 0;
begin
  for v_id in
    select s.id from public.spaces s
    where s.deleted_at is not null and s.deleted_at < now() - public.trash_retention()
  loop
    perform public.trash_purge_space_core(v_id);
    v_spaces := v_spaces + 1;
  end loop;
  for v_id in
    select i.id from public.items i
    where i.deleted_at is not null and i.deleted_at < now() - public.trash_retention()
  loop
    perform public.trash_purge_item_core(v_id);
    v_items := v_items + 1;
  end loop;
  return jsonb_build_object('spaces', v_spaces, 'items', v_items);
end;
$$;

-- Quyền hàm ---------------------------------------------------------------------------

-- Supabase cấp EXECUTE thẳng cho anon / authenticated (default privileges), nên thu hồi cả hai.
revoke all on function public.trash_retention() from public, anon, authenticated;
revoke all on function public.storage_gc_max_attempts() from public, anon, authenticated;
revoke all on function public.space_live(uuid) from public, anon, authenticated;
revoke all on function public.item_live(uuid) from public, anon, authenticated;
revoke all on function public.can_write_space(uuid) from public, anon, authenticated;
revoke all on function public.can_write_item(uuid) from public, anon, authenticated;
revoke all on function public.check_space_trash() from public, anon, authenticated;
revoke all on function public.trash_space(uuid) from public, anon, authenticated;
revoke all on function public.trash_item(uuid) from public, anon, authenticated;
revoke all on function public.restore_space(uuid, text) from public, anon, authenticated;
revoke all on function public.restore_item(uuid, text) from public, anon, authenticated;
revoke all on function public.trash_purge_item_core(uuid) from public, anon, authenticated;
revoke all on function public.trash_purge_space_core(uuid) from public, anon, authenticated;
revoke all on function public.purge_space(uuid) from public, anon, authenticated;
revoke all on function public.purge_item(uuid) from public, anon, authenticated;
revoke all on function public.list_trash() from public, anon, authenticated;
revoke all on function public.claim_storage_gc(int) from public, anon, authenticated;
revoke all on function public.ack_storage_gc(bigint[]) from public, anon, authenticated;
revoke all on function public.purge_expired_trash() from public, anon, authenticated;

-- Policy gọi can_write_* với quyền của người ghi; trash_retention dùng trong biểu thức của
-- list_trash (security definer) nên không cần cấp.
grant execute on function public.space_live(uuid) to authenticated;
grant execute on function public.item_live(uuid) to authenticated;
grant execute on function public.can_write_space(uuid) to authenticated;
grant execute on function public.can_write_item(uuid) to authenticated;
grant execute on function public.trash_space(uuid) to authenticated;
grant execute on function public.trash_item(uuid) to authenticated;
grant execute on function public.restore_space(uuid, text) to authenticated;
grant execute on function public.restore_item(uuid, text) to authenticated;
grant execute on function public.purge_space(uuid) to authenticated;
grant execute on function public.purge_item(uuid) to authenticated;
grant execute on function public.list_trash() to authenticated;
grant execute on function public.claim_storage_gc(int) to authenticated;
grant execute on function public.ack_storage_gc(bigint[]) to authenticated;

-- PostgREST nạp lại schema (hàm mới).
notify pgrst, 'reload schema';

-- Ghi sổ ------------------------------------------------------------------------------

insert into public.app_migrations (id) values ('015_trash') on conflict (id) do nothing;

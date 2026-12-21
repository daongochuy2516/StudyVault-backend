-- 022_lockdown.sql · Khoá xoá thẳng spaces / items: mọi đường xoá đi qua thùng rác (Phase 6 W16, D-42)
--
-- Làm gì:     thu quyền DELETE trên bảng spaces / items của anon / authenticated (và public) và bỏ
--             policy spaces_delete (011) / items_delete (003). Lệnh DELETE thẳng qua PostgREST
--             (`DELETE /rest/v1/items?id=eq.…`) từ nay báo 42501 với mọi tài khoản, kể cả admin, kể
--             cả dòng đã nằm trong thùng rác. Đường còn lại:
--               trash_space / trash_item      → chuyển vào thùng rác (giữ 30 ngày)
--               restore_space / restore_item  → khôi phục
--               purge_space / purge_item      → xoá vĩnh viễn dòng đã ở thùng rác, đưa đường dẫn R2
--                                               vào storage_gc_queue
--               purge_expired_trash (pg_cron) → xoá vĩnh viễn dòng quá hạn
--             Các hàm trên là security definer (chủ là postgres) nên không cần quyền DELETE của
--             client. Xoá thẳng cũng không đưa file R2 vào hàng đợi dọn (file mồ côi), nên kể cả
--             admin với dòng đã ở thùng rác cũng không được giữ lại đường này.
-- Không đổi:  links / quiz_sections / questions vẫn xoá thẳng được theo can_write_item (sửa nội dung
--             của mục còn sống, không phải xoá mục); quizzes / lessons / item_files / assets chưa bao
--             giờ cấp DELETE cho client; service_role (Edge Function) và cascade khoá ngoại (xoá tài
--             khoản) không bị ảnh hưởng.
-- Tương thích (D-19): frontend đang chạy (frontend HEAD 5a0781c, deploy batch C) xoá qua
--             trash_item / trash_space / purge_*; deleteItem / deleteSpace / deleteItemWithFiles
--             cũ chỉ còn là export không ai gọi (đã gỡ ở bản frontend kế tiếp).
-- Bổ sung:    sửa sau review bảo mật đóng Phase 6 (chi tiết ở từng khối cuối file):
--               1. duplicate_space / duplicate_item sang không gian khác cần can_manage_space (D-44)
--               2. check_item_row: không đổi được items.id; created_by không mạo danh được
--               3. can_delete_content_object: file của không gian / mục trong thùng rác chỉ admin xoá
--               4. add / set / remove_space_member: không gian trong thùng rác → in_trash
--               5. annotations: ≤ 20 000 dòng và ≤ 50 MB nét vẽ mỗi người
--               6. record_view: khoá theo IP, trần 1000 / IP / ngày không bị vượt khi đồng thời
--               7. job pg_cron 'studyvault-prune-views' (021b đã duyệt): dọn muối, mã băm IP
-- Chạy trước: 015_trash (RPC thùng rác), 011_editor_members (spaces_delete), 014_annotations,
--             018_duplicate, 021_ops_stats (record_view, bảng view_*).
-- Chạy lại:   an toàn (revoke, drop policy if exists, create or replace, cron.schedule cùng tên).
--
-- Đặc tả: docs/project/baseline/04-access-control.md §8.1, §9; 12-decisions.md D-42, D-44, D-47.

revoke delete on table public.spaces from public, anon, authenticated;
revoke delete on table public.items from public, anon, authenticated;

-- Không còn policy DELETE: lỡ có ai cấp lại quyền DELETE thì RLS vẫn mặc định từ chối mọi dòng.
drop policy if exists spaces_delete on public.spaces;
drop policy if exists items_delete on public.items;

-- ============================================================================================
-- Bổ sung sau review bảo mật Phase 6 (đóng Phase 6). Mọi khối dưới đây chạy lại an toàn
-- (create or replace; cron.schedule cùng tên thì thay lịch cũ).
-- ============================================================================================

-- 1. Nhân bản (018, D-44): chỉ người quản lý -------------------------------------------------
-- Bản sao thuộc người gọi (owner_id = auth.uid()), nên người cùng sửa nhân bản được thì tự đổi
-- được mức truy cập, xuất bản cả nội dung nháp của không gian người khác (vượt luật chỉ người quản
-- lý ở 04 §8.1). Từ nay: duplicate_space cần can_manage_space(nguồn); duplicate_item sang không gian
-- khác cũng vậy; người cùng sửa vẫn nhân bản mục trong chính không gian đó. Đây là trạng thái "tắt"
-- mặc định của công tắc "cho phép nhân bản" theo không gian (batch E).

create or replace function public.duplicate_space(p_space_id uuid, p_slug text, p_title text)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_src public.spaces;
  v_new uuid;
  v_slug text;
  v_title text;
  v_items int;
  v_files int;
  v_copies jsonb := '[]'::jsonb;
  v_res jsonb;
  v_it record;
  v_a record;
  v_path text;
  v_cover text;
begin
  select * into v_src from public.spaces s where s.id = p_space_id;
  if not found or not (public.can_view_space(p_space_id) or public.can_edit_space(p_space_id)) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  -- Chỉ người quản lý (chủ / admin) nhân bản cả không gian: bản sao thuộc người gọi, nên người
  -- cùng sửa nhân bản được thì tự đổi được mức truy cập / xuất bản nội dung của người khác.
  if not public.can_manage_space(p_space_id) or not public.can_create_space() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.space_live(p_space_id) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;

  v_slug := coalesce(nullif(btrim(p_slug), ''),
                     rtrim(left(v_src.slug, 52), '-') || '-ban-sao');
  v_title := coalesce(nullif(btrim(p_title), ''), left(v_src.title, 109) || ' (bản sao)');
  if v_slug !~ '^[a-z0-9]+(-[a-z0-9]+)*$' or char_length(v_slug) not between 3 and 60 then
    raise exception 'slug_invalid' using errcode = 'P0001';
  end if;
  if char_length(v_title) > 120 then
    raise exception 'invalid_input' using errcode = '22023', detail = 'title';
  end if;
  if exists (select 1 from public.spaces x where x.slug = v_slug and x.deleted_at is not null) then
    raise exception 'slug_taken' using errcode = 'P0001', detail = 'in_trash';
  end if;
  if exists (select 1 from public.spaces x where x.slug = v_slug) then
    raise exception 'slug_taken' using errcode = 'P0001';
  end if;

  select count(*) into v_items
  from public.items i where i.space_id = p_space_id and i.deleted_at is null;
  select (select count(*) from public.item_files f join public.items i on i.id = f.item_id
          where i.space_id = p_space_id and i.deleted_at is null)
       + (select count(*) from public.assets a
          left join public.items i on i.id = a.item_id
          where a.space_id = p_space_id and (a.item_id is null or i.deleted_at is null))
       + (case when v_src.cover_path is not null then 1 else 0 end)
  into v_files;
  if v_items > 500 or v_files > 2000 then
    raise exception 'too_large' using errcode = 'P0001',
      detail = format('items=%s files=%s', v_items, v_files);
  end if;

  begin
    insert into public.spaces (slug, title, description_md, accent, icon, visibility,
                               members_skip_password, grant_ttl, listed, status, owner_id)
    values (v_slug, v_title, v_src.description_md, v_src.accent, v_src.icon, 'private',
            v_src.members_skip_password, v_src.grant_ttl, v_src.listed, 'draft', auth.uid())
    returning id into v_new;
  exception when unique_violation then
    raise exception 'slug_taken' using errcode = 'P0001';
  end;

  -- Ảnh bìa dưới tiền tố của chính không gian nguồn: chép sang covers/<id mới>/. Bìa nằm chỗ khác
  -- (không thuộc riêng không gian nào) thì trỏ chung, không chép.
  if v_src.cover_path is not null then
    if v_src.cover_path like 'covers/' || p_space_id::text || '/%'
       and public.valid_file_path(v_src.cover_path) then
      v_cover := 'covers/' || v_new::text || '/' || public.duplicate_file_segment(v_src.cover_path);
      v_copies := v_copies || jsonb_build_object('from', v_src.cover_path, 'to', v_cover,
                                                 'area', 'public');
    else
      v_cover := v_src.cover_path;
    end if;
    update public.spaces set cover_path = v_cover where id = v_new;
  end if;

  -- Mọi ảnh dùng chung (cùng tên: không gian mới trống nên không trùng).
  for v_a in
    select a.* from public.assets a
    where a.space_id = p_space_id and a.item_id is null order by a.name
  loop
    v_path := v_new::text || '/_shared/' || public.duplicate_file_segment(v_a.storage_path);
    insert into public.assets (space_id, item_id, name, storage_path, mime, size_bytes, width,
                               height, sha256)
    values (v_new, null, v_a.name, v_path, v_a.mime, v_a.size_bytes, v_a.width, v_a.height,
            v_a.sha256);
    v_copies := v_copies || jsonb_build_object('from', v_a.storage_path, 'to', v_path,
                                               'area', 'content');
  end loop;

  for v_it in
    select i.id, i.slug, i.title, i.status, i.sort_order from public.items i
    where i.space_id = p_space_id and i.deleted_at is null
    order by i.sort_order, i.created_at, i.id
  loop
    v_res := public.duplicate_item_core(v_it.id, v_new, v_it.slug, v_it.title, v_it.status,
                                        v_it.sort_order, false);
    v_copies := v_copies || (v_res -> 'file_copies');
  end loop;

  return jsonb_build_object('space_id', v_new, 'slug', v_slug, 'item_count', v_items,
                            'file_copies', v_copies);
end;
$$;


create or replace function public.duplicate_item(
  p_item_id uuid, p_target_space_id uuid, p_slug text, p_title text
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_src public.items;
  v_target uuid;
  v_slug text;
  v_title text;
  v_res jsonb;
begin
  select * into v_src from public.items i where i.id = p_item_id;
  if not found or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_space(v_src.space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.item_live(p_item_id) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;

  v_target := coalesce(p_target_space_id, v_src.space_id);
  -- Không gian không tồn tại: not_found trước (admin qua được can_edit_space với mọi uuid, rồi
  -- can_write_space sai sẽ thành in_trash nhầm).
  if not exists (select 1 from public.spaces s where s.id = v_target) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  -- Chép sang không gian khác cần quyền quản lý không gian nguồn (như nhân bản cả không gian);
  -- người cùng sửa chỉ nhân bản trong chính không gian đó (bản sao vẫn theo mức truy cập cũ).
  if v_target <> v_src.space_id and not public.can_manage_space(v_src.space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.can_edit_space(v_target) then
    if public.can_view_space(v_target) then
      raise exception 'forbidden' using errcode = '42501';
    end if;
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_write_space(v_target) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;

  v_slug := coalesce(nullif(btrim(p_slug), ''),
                     rtrim(left(v_src.slug, 72), '-') || '-ban-sao');
  v_title := coalesce(nullif(btrim(p_title), ''), left(v_src.title, 189) || ' (bản sao)');
  if v_slug !~ '^[a-z0-9]+(-[a-z0-9]+)*$' or char_length(v_slug) not between 1 and 80 then
    raise exception 'slug_invalid' using errcode = 'P0001';
  end if;
  if char_length(v_title) > 200 then
    raise exception 'invalid_input' using errcode = '22023', detail = 'title';
  end if;
  if exists (select 1 from public.items x
             where x.space_id = v_target and x.slug = v_slug and x.deleted_at is not null) then
    raise exception 'slug_taken' using errcode = 'P0001', detail = 'in_trash';
  end if;
  if exists (select 1 from public.items x where x.space_id = v_target and x.slug = v_slug) then
    raise exception 'slug_taken' using errcode = 'P0001';
  end if;

  begin
    v_res := public.duplicate_item_core(
      p_item_id, v_target, v_slug, v_title, 'draft',
      coalesce((select max(i.sort_order) + 10 from public.items i where i.space_id = v_target), 10),
      v_target <> v_src.space_id);
  exception when unique_violation then
    raise exception 'slug_taken' using errcode = 'P0001';
  end;

  return v_res || jsonb_build_object('space_id', v_target, 'slug', v_slug);
end;
$$;


-- 2. check_item_row (015): khoá id và created_by ----------------------------------------------
-- Như 015, thêm cho người gọi qua API:
--   UPDATE: đổi id → forbidden_field (mọi vai trò: lấy id của một mục đã xoá hẳn làm kẹt hàng đợi
--           dọn R2, xáo trộn nhật ký / thống kê); người không phải admin đổi created_by sang người
--           khác → forbidden_field (về null vẫn được: khoá ngoại "on delete set null" khi xoá tài
--           khoản).
--   INSERT: người không phải admin luôn có created_by = chính mình (không mạo danh người tạo).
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
    if v_api and new.id is distinct from old.id then
      raise exception 'forbidden_field' using errcode = '42501', detail = 'id';
    end if;
    if v_restricted and new.created_by is distinct from old.created_by
       and new.created_by is not null then
      raise exception 'forbidden_field' using errcode = '42501', detail = 'created_by';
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
    if v_restricted then
      new.created_by := auth.uid();
    elsif new.created_by is null then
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

-- 3. Xoá file R2 (004): không xoá file của không gian / mục trong thùng rác ------------------
-- Xoá file là ghi nội dung (D-42 R3): khôi phục xong thì dòng còn mà file mất. Không gian hoặc mục
-- đang nằm trong thùng rác: chỉ admin xoá được (hàng đợi dọn R2 sau purge chạy bằng admin, lúc đó
-- dòng đã mất nên vào nhánh "không còn dòng"). Còn lại như 004.
create or replace function public.can_delete_content_object(p_path text)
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
  v_item_space uuid;
  v_item_deleted timestamptz;
begin
  if not public.valid_file_path(p_path) then
    return false;
  end if;
  v_parts := string_to_array(p_path, '/');
  if cardinality(v_parts) < 3 then
    return false;
  end if;
  v_space := public.path_uuid(v_parts[1]);
  if v_space is null then
    return false;
  end if;
  if not exists (select 1 from public.spaces s where s.id = v_space) then
    return public.is_admin();
  end if;
  if exists (select 1 from public.spaces s where s.id = v_space and s.deleted_at is not null) then
    return public.is_admin();
  end if;
  if not public.can_edit_space(v_space) then
    return false;
  end if;
  if v_parts[2] = '_shared' then
    return true;
  end if;
  v_item := public.path_uuid(v_parts[2]);
  if v_item is null then
    return false;
  end if;
  select i.space_id, i.deleted_at into v_item_space, v_item_deleted
  from public.items i where i.id = v_item;
  if not found then
    -- Mục đã xoá hẳn: người sửa được không gian dọn được file mồ côi (như 004).
    return true;
  end if;
  if v_item_space <> v_space then
    return false;
  end if;
  if v_item_deleted is not null then
    return public.is_admin();
  end if;
  return true;
end;
$$;

-- 4. Thành viên không gian (011): không gian trong thùng rác → in_trash ----------------------
-- Như 011, thêm kiểm thùng rác (D-42 R3) sau kiểm quyền.

create or replace function public.add_space_member(p_space_id uuid, p_email text,
                                                   p_role text default 'viewer')
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_role text := coalesce(p_role, 'viewer');
  v_email text := lower(btrim(coalesce(p_email, '')));
  v_user public.profiles%rowtype;
  v_owner uuid;
  v_deleted timestamptz;
  v_existed boolean;
begin
  if not public.can_manage_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  select s.owner_id, s.deleted_at into v_owner, v_deleted from public.spaces s where s.id = p_space_id;
  if not found then
    raise exception 'not_found' using errcode = 'P0002';
  end if;
  if v_deleted is not null then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;
  if v_role not in ('viewer', 'editor') then
    raise exception 'invalid_role' using errcode = '22023';
  end if;
  if v_email = '' or char_length(v_email) > 320 then
    raise exception 'invalid_email' using errcode = '22023';
  end if;

  select * into v_user from public.profiles p
  where lower(p.email) = v_email and not p.disabled
  order by p.created_at
  limit 1;
  if not found then
    return jsonb_build_object('status', 'not_found');
  end if;

  if v_user.id = v_owner then
    return jsonb_build_object('status', 'is_owner', 'user_id', v_user.id);
  end if;
  if v_role = 'editor' and v_user.role not in ('editor', 'admin') then
    return jsonb_build_object('status', 'not_editor_account', 'user_id', v_user.id);
  end if;

  select exists (select 1 from public.space_members m
                 where m.space_id = p_space_id and m.user_id = v_user.id) into v_existed;
  insert into public.space_members (space_id, user_id, role)
  values (p_space_id, v_user.id, v_role)
  on conflict (space_id, user_id) do update set role = excluded.role;

  return jsonb_build_object('status', case when v_existed then 'updated' else 'added' end,
                            'user_id', v_user.id);
end;
$$;

create or replace function public.set_space_member_role(p_space_id uuid, p_user_id uuid,
                                                        p_role text)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
begin
  if not public.can_manage_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if exists (select 1 from public.spaces s where s.id = p_space_id and s.deleted_at is not null) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;
  if p_role is null or p_role not in ('viewer', 'editor') then
    raise exception 'invalid_role' using errcode = '22023';
  end if;
  if not exists (select 1 from public.space_members m
                 where m.space_id = p_space_id and m.user_id = p_user_id) then
    raise exception 'not_found' using errcode = 'P0002';
  end if;
  if p_role = 'editor' and not exists (select 1 from public.profiles p
                                       where p.id = p_user_id and p.role in ('editor', 'admin')
                                         and not p.disabled) then
    raise exception 'not_editor_account' using errcode = 'P0001';
  end if;
  update public.space_members set role = p_role
  where space_id = p_space_id and user_id = p_user_id;
end;
$$;

create or replace function public.remove_space_member(p_space_id uuid, p_user_id uuid)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
begin
  if not public.can_manage_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if exists (select 1 from public.spaces s where s.id = p_space_id and s.deleted_at is not null) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;
  if exists (select 1 from public.spaces s where s.id = p_space_id and s.owner_id = p_user_id) then
    raise exception 'owner_implicit' using errcode = 'P0001';
  end if;
  delete from public.space_members where space_id = p_space_id and user_id = p_user_id;
  if not found then
    raise exception 'not_found' using errcode = 'P0002';
  end if;
end;
$$;

-- 5. Ghi chú (014): giới hạn tổng theo người -------------------------------------------------
-- Như 014, thêm: ≤ 20 000 dòng / người (mọi mục) và ≤ 50 MB nét vẽ / người (pg_column_size, tính
-- theo bản đã nén). Vượt → annotation_limit, detail = user | ink_bytes (detail rỗng như cũ = giới
-- hạn 2000 dòng / mục). Khoá theo người (thay khoá theo (người, mục)) để ghi đồng thời không lọt.
create or replace function public.annotation_user_row_cap()
returns int
language sql
immutable
set search_path = ''
as $$
  select 20000;
$$;

create or replace function public.annotation_user_ink_cap()
returns bigint
language sql
immutable
set search_path = ''
as $$
  select 52428800::bigint;
$$;

create or replace function public.check_annotation_row()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_type text;
  v_reason text;
begin
  if tg_op = 'UPDATE' then
    if new.user_id is distinct from old.user_id or new.item_id is distinct from old.item_id then
      raise exception 'invalid_annotation' using errcode = 'P0001', detail = 'immutable';
    end if;
  end if;

  if public.is_api_caller() then
    if not public.is_account() or new.user_id is distinct from auth.uid()
       or not public.can_view_item(new.item_id) then
      raise exception 'forbidden' using errcode = '42501';
    end if;
  end if;

  select i.type into v_type from public.items i where i.id = new.item_id;
  if not found then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if v_type not in ('lesson', 'pdf') then
    raise exception 'item_type_mismatch' using errcode = 'P0001', detail = 'annotation';
  end if;

  v_reason := public.annotation_anchor_reason(v_type, new.anchor);
  if v_reason is not null then
    raise exception 'invalid_annotation' using errcode = 'P0001', detail = v_reason;
  end if;

  -- Nét vẽ chỉ có nghĩa trên trang pdf cố định (bài học tự dàn trang lại).
  if new.kind = 'ink' then
    if v_type <> 'pdf' or new.ink is null
       or jsonb_typeof(new.ink) not in ('object', 'array') then
      raise exception 'invalid_annotation' using errcode = 'P0001', detail = 'ink';
    end if;
  elsif new.ink is not null then
    raise exception 'invalid_annotation' using errcode = 'P0001', detail = 'ink';
  end if;

  if tg_op = 'INSERT' or (new.ink is not null and new.ink is distinct from old.ink) then
    -- Khoá theo người để hai lệnh ghi đồng thời không cùng lọt qua giới hạn.
    perform pg_advisory_xact_lock(hashtextextended('annotations:user:' || new.user_id::text, 0));
  end if;
  if tg_op = 'INSERT' then
    new.created_at := now();
    new.updated_at := now();
    if (select count(*) from public.annotations a
        where a.user_id = new.user_id and a.item_id = new.item_id) >= 2000 then
      raise exception 'annotation_limit' using errcode = 'P0001';
    end if;
    if (select count(*) from public.annotations a where a.user_id = new.user_id)
       >= public.annotation_user_row_cap() then
      raise exception 'annotation_limit' using errcode = 'P0001', detail = 'user';
    end if;
  end if;
  if new.ink is not null and (tg_op = 'INSERT' or new.ink is distinct from old.ink)
     and (select coalesce(sum(pg_column_size(a.ink)), 0) from public.annotations a
          where a.user_id = new.user_id and a.ink is not null
            and (tg_op = 'INSERT' or a.id <> new.id))
         + pg_column_size(new.ink) > public.annotation_user_ink_cap() then
    raise exception 'annotation_limit' using errcode = 'P0001', detail = 'ink_bytes';
  end if;
  return new;
end;
$$;

revoke all on function public.annotation_user_row_cap() from public, anon, authenticated;
revoke all on function public.annotation_user_ink_cap() from public, anon, authenticated;

-- 6. record_view (021): trần theo IP không bị vượt khi beacon đồng thời ---------------------
-- Như 021, thêm khoá advisory theo mã băm IP trước khi đọc bộ đếm (đọc rồi mới ghi).
create or replace function public.record_view(p_space_id uuid, p_item_id uuid default null)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_day date := (now() at time zone 'utc')::date;
  v_key uuid := coalesce(p_item_id, public.view_space_key());
  v_headers jsonb := '{}'::jsonb;
  v_ua text;
  v_ip text;
  v_salt bytea;
  v_ip_hash bytea;
  v_hash bytea;
  v_n int;
  v_space_views int;
  v_new_visitor boolean;
begin
  if p_space_id is null then
    return;
  end if;
  if p_item_id is null then
    if not public.can_view_space(p_space_id) then
      return;
    end if;
  elsif not exists (select 1 from public.items i
                    where i.id = p_item_id and i.space_id = p_space_id)
        or not public.can_view_item(p_item_id) then
    return;
  end if;
  if public.can_edit_space(p_space_id) then
    return;
  end if;

  begin
    v_headers := coalesce(nullif(current_setting('request.headers', true), '')::jsonb, '{}'::jsonb);
    if jsonb_typeof(v_headers) <> 'object' then
      v_headers := '{}'::jsonb;
    end if;
  exception when others then
    v_headers := '{}'::jsonb;
  end;
  v_ua := left(coalesce(v_headers ->> 'user-agent', ''), 512);
  if public.view_is_bot(v_ua) then
    return;
  end if;

  -- Trần của cả không gian trong ngày: chạm trần thì không ghi gì thêm.
  select d.views into v_space_views
  from public.space_view_daily d
  where d.space_id = p_space_id and d.item_key = public.view_space_key() and d.day = v_day;
  v_space_views := coalesce(v_space_views, 0);
  if v_space_views >= public.view_space_day_cap() then
    return;
  end if;

  v_ip := public.view_client_ip(v_headers);
  if v_ip is null then
    -- Không biết IP: chỉ cộng lượt xem (không người xem duy nhất, không chống trùng được), và chỉ
    -- khi không gian còn dưới trần lượt xem không IP. Trang tình trạng cảnh báo.
    perform public.ops_touch('views.no_ip');
    if v_space_views >= public.view_no_ip_cap() then
      return;
    end if;
    perform public.view_bump(p_space_id, public.view_space_key(), v_day, 1, 0);
    if p_item_id is not null then
      perform public.view_bump(p_space_id, p_item_id, v_day, 1, 0);
    end if;
    return;
  end if;
  perform public.ops_touch('views.ip');

  -- Muối của hôm nay: tạo lần đầu cần tới (hai UUID v4 = 244 bit ngẫu nhiên).
  insert into public.view_salts (day, salt)
  values (v_day, decode(replace(pg_catalog.gen_random_uuid()::text, '-', '')
                        || replace(pg_catalog.gen_random_uuid()::text, '-', ''), 'hex'))
  on conflict (day) do nothing;
  select s.salt into v_salt from public.view_salts s where s.day = v_day;

  -- Trần theo IP: đếm cặp (người xem, trang) mới, kiểm trước khi ghi view_seen (đổi UA mỗi lần là
  -- người xem mới nên vẫn tính vào trần).
  v_ip_hash := pg_catalog.sha256(v_salt || convert_to(v_ip, 'UTF8'));
  -- Khoá theo IP tới cuối giao dịch: các beacon đồng thời của cùng một IP xếp hàng, nên kiểm trần
  -- rồi mới ghi không bị vượt (IP khác nhau không chờ nhau).
  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('record_view:' || encode(v_ip_hash, 'hex'), 0));
  select d.n into v_n from public.view_ip_day d where d.day = v_day and d.ip_hash = v_ip_hash;
  if coalesce(v_n, 0) >= public.view_ip_cap() then
    return;
  end if;

  v_hash := pg_catalog.sha256(v_salt || convert_to(
    v_ip || chr(10) || v_ua || chr(10) || p_space_id::text, 'UTF8'));
  insert into public.view_seen (day, hash, space_id, item_key)
  values (v_day, v_hash, p_space_id, v_key)
  on conflict do nothing;
  if not found then
    return;  -- người này đã được đếm cho trang này hôm nay: không tốn lượt của IP
  end if;

  insert into public.view_ip_day as d (day, ip_hash, n)
  values (v_day, v_ip_hash, 1)
  on conflict (day, ip_hash) do update set n = d.n + 1;

  insert into public.view_seen (day, hash, space_id, item_key)
  values (v_day, v_hash, p_space_id, public.view_visitor_key())
  on conflict do nothing;
  v_new_visitor := found;

  perform public.view_bump(p_space_id, public.view_space_key(), v_day, 1,
                           case when v_new_visitor then 1 else 0 end);
  if p_item_id is not null then
    perform public.view_bump(p_space_id, p_item_id, v_day, 1, 1);
  end if;
exception when others then
  return;
end;
$$;


-- 7. Job dọn thống kê lượt xem (021b, chủ dự án đã duyệt) -----------------------------------
-- Lịch: 00:20 UTC hằng ngày (pg_cron 'studyvault-prune-views').
-- Xoá: muối (view_salts) của mọi ngày trước hôm nay (record_view chỉ dùng muối của hôm nay); mã
-- người xem (view_seen), bộ đếm theo IP đã băm (view_ip_day) cũ hơn 2 ngày; số liệu tổng hợp
-- (space_view_daily) cũ hơn 400 ngày.
-- Vì sao (điều kiện của cam kết ở 10-security-and-privacy.md §4, D-47): còn muối của một ngày thì ai
-- đọc được DB dò lại được IPv4 của ngày đó từ mã băm (thử hết 2^32 địa chỉ chỉ mất vài giây); bảng
-- không được dọn thì lớn mãi (record_view khách gọi được).
create or replace function public.prune_view_stats()
returns jsonb
language plpgsql
volatile
set search_path = ''
as $$
declare
  v_today date := (now() at time zone 'utc')::date;
  -- Mã băm: giữ hôm nay và hôm qua (ngày UTC).
  v_cut date := v_today - 1;
  v_salts int;
  v_seen int;
  v_ip int;
  v_daily int;
begin
  delete from public.view_salts where day < v_today;
  get diagnostics v_salts = row_count;
  delete from public.view_seen where day < v_cut;
  get diagnostics v_seen = row_count;
  delete from public.view_ip_day where day < v_cut;
  get diagnostics v_ip = row_count;
  delete from public.space_view_daily where day < v_today - 400;
  get diagnostics v_daily = row_count;
  return jsonb_build_object('salts', v_salts, 'seen', v_seen, 'ip', v_ip, 'daily', v_daily);
end;
$$;

revoke all on function public.prune_view_stats() from public, anon, authenticated;

select cron.schedule('studyvault-prune-views', '20 0 * * *', 'select public.prune_view_stats()');

notify pgrst, 'reload schema';

insert into public.app_migrations (id) values ('022_lockdown') on conflict (id) do nothing;

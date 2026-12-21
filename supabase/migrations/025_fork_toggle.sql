-- 025_fork_toggle.sql · Công tắc "cho phép nhân bản" theo không gian (batch E, D-44)
--
-- Làm gì:     cột spaces.allow_duplicate (mặc định false). Chỉ người quản lý không gian
--             (can_manage_space: chủ / admin) đổi được (check_space_row → forbidden_field, detail
--             allow_duplicate). Hàm nội bộ can_duplicate_from(space) = can_manage_space hoặc
--             (allow_duplicate và can_edit_space); RPC can_duplicate_space(space) cho giao diện.
--               duplicate_item:  nguồn cần can_duplicate_from cho cả chép trong cùng không gian lẫn
--                                sang không gian khác (thay luật 022 "sang không gian khác cần
--                                can_manage_space"); đích vẫn cần can_edit_space + can_write_space.
--               duplicate_space: cần can_duplicate_from(nguồn) và can_create_space(); bản sao luôn
--                                có allow_duplicate = false (không chép công tắc).
--             Từ chối: người không sửa được nguồn (người học, biên tập viên chỉ xem) → forbidden như
--             trước; người sửa được nhưng công tắc tắt (người cùng sửa) → forbidden kèm
--             detail = duplicate_disabled.
-- Tương thích (D-19): cột có mặc định, giao diện cũ không gửi cột này; chọn '*' nên thấy thêm cột
--             (zod bỏ qua). Thay đổi hành vi có chủ đích: từ lúc chạy, người cùng sửa gọi nhân bản
--             (kể cả trong cùng không gian) nhận forbidden tới khi người quản lý bật công tắc;
--             giao diện cũ đã hiểu forbidden.
-- Chạy trước: 011_editor_members (check_space_row, can_manage_space), 018_duplicate, 022_lockdown
--             (thân duplicate_item / duplicate_space mới nhất).
-- Chạy lại:   an toàn (add column if not exists, create or replace).
--
-- Đặc tả: docs/project/baseline/04-access-control.md §8; 06-data-model.md; 12-decisions.md D-44.

alter table public.spaces
  add column if not exists allow_duplicate boolean not null default false;

comment on column public.spaces.allow_duplicate is
  'Cho phép người cùng sửa (can_edit_space) nhân bản mục / cả không gian. Chỉ người quản lý đổi (025).';

-- Trigger check_space_row (thân 011) -----------------------------------------------------------
-- Như 011, thêm: người gọi qua API không phải người quản lý mà đổi allow_duplicate →
-- forbidden_field (detail allow_duplicate). INSERT không đụng: người tạo là chủ không gian mới.
create or replace function public.check_space_row()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_restricted boolean := public.is_api_caller() and not public.is_admin();
begin
  if tg_op = 'INSERT' then
    if new.grant_ttl is null then
      select s.default_grant_ttl into new.grant_ttl from public.site_settings s where s.id;
      new.grant_ttl := coalesce(new.grant_ttl, interval '30 days');
    end if;
    if v_restricted then
      -- id do server sinh: không cho tạo lại không gian trùng id một không gian đã xoá hẳn (file
      -- R2 dưới tiền tố <space_id>/ của nó còn lại, can_edit_space sẽ mở chúng ra).
      new.id := gen_random_uuid();
      new.owner_id := auth.uid();
      new.sort_order := 0;
      new.deleted_at := null;
      new.published_at := null;
      new.password_version := 0;
    elsif new.owner_id is null then
      new.owner_id := auth.uid();
    end if;
  elsif v_restricted then
    if new.id is distinct from old.id
       or new.owner_id is distinct from old.owner_id
       or new.sort_order is distinct from old.sort_order then
      raise exception 'forbidden_field' using errcode = '42501';
    end if;
    if new.deleted_at is distinct from old.deleted_at
       and coalesce(current_setting('studyvault.trash_rpc', true), '') <> 'on' then
      raise exception 'forbidden_field' using errcode = '42501';
    end if;
    new.published_at := old.published_at;
    if (new.visibility is distinct from old.visibility
        or new.listed is distinct from old.listed
        or new.status is distinct from old.status
        or new.members_skip_password is distinct from old.members_skip_password
        or new.grant_ttl is distinct from old.grant_ttl)
       and not public.can_manage_space(old.id) then
      raise exception 'forbidden_field' using errcode = '42501';
    end if;
    -- 025: công tắc cho phép nhân bản chỉ người quản lý đổi.
    if new.allow_duplicate is distinct from old.allow_duplicate
       and not public.can_manage_space(old.id) then
      raise exception 'forbidden_field' using errcode = '42501', detail = 'allow_duplicate';
    end if;
  end if;
  if new.status = 'published' and new.visibility = 'password'
     and not exists (select 1 from public.space_secrets x where x.space_id = new.id) then
    raise exception 'password_required' using errcode = 'P0001',
      hint = 'Đặt mật khẩu trước khi xuất bản không gian có mật khẩu.';
  end if;
  if new.status = 'published' and (tg_op = 'INSERT' or old.status <> 'published') then
    new.published_at := now();
  end if;
  -- password_version chỉ set_space_password đổi (nó bật cờ studyvault.password_rpc trong
  -- transaction; client qua PostgREST không gọi được set_config).
  if tg_op = 'UPDATE' and new.password_version is distinct from old.password_version
     and public.is_api_caller()
     and coalesce(current_setting('studyvault.password_rpc', true), '') <> 'on' then
    raise exception 'forbidden_field' using errcode = '42501';
  end if;
  return new;
end;
$$;


-- Hàm quyền nhân bản ----------------------------------------------------------------------------

-- Nội bộ (không cấp cho client): nguồn có cho người gọi nhân bản không.
create or replace function public.can_duplicate_from(p_space uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  -- Không gian phải tồn tại (admin qua được can_manage_space với mọi uuid).
  select exists (
    select 1 from public.spaces s
    where s.id = p_space
      and (public.can_manage_space(s.id)
           or (s.allow_duplicate and public.can_edit_space(s.id)))
  );
$$;

-- Cho giao diện (ẩn / hiện nút nhân bản). Chỉ phản ánh; duplicate_item / duplicate_space tự kiểm.
create or replace function public.can_duplicate_space(p_space_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select public.can_duplicate_from(p_space_id);
$$;

revoke all on function public.can_duplicate_from(uuid) from public, anon, authenticated;
revoke all on function public.can_duplicate_space(uuid) from public, anon, authenticated;
grant execute on function public.can_duplicate_space(uuid) to authenticated;

-- duplicate_space / duplicate_item (thân 022) ----------------------------------------------------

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
  -- Người không sửa được nguồn (người học, biên tập viên chỉ xem) hoặc không tạo được không gian:
  -- forbidden như trước. Người sửa được nhưng công tắc tắt (người cùng sửa): forbidden kèm detail
  -- duplicate_disabled (bản sao thuộc người gọi, nên chỉ khi người quản lý bật công tắc).
  if not public.can_edit_space(p_space_id) or not public.can_create_space() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.can_duplicate_from(p_space_id) then
    raise exception 'forbidden' using errcode = '42501', detail = 'duplicate_disabled';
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
    -- allow_duplicate không chép: bản sao luôn tắt công tắc.
    insert into public.spaces (slug, title, description_md, accent, icon, visibility,
                               members_skip_password, grant_ttl, listed, status, owner_id,
                               allow_duplicate)
    values (v_slug, v_title, v_src.description_md, v_src.accent, v_src.icon, 'private',
            v_src.members_skip_password, v_src.grant_ttl, v_src.listed, 'draft', auth.uid(),
            false)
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
  -- 025 (thay luật 022 "sang không gian khác cần can_manage_space"): cả trong cùng không gian lẫn
  -- sang không gian khác đều cần can_duplicate_from(nguồn) = người quản lý, hoặc người sửa được
  -- khi công tắc allow_duplicate bật.
  if not public.can_duplicate_from(v_src.space_id) then
    raise exception 'forbidden' using errcode = '42501', detail = 'duplicate_disabled';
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

-- Quyền gọi giữ như 018 (create or replace không đổi grant); nhắc lại cho chắc.
revoke all on function public.duplicate_item(uuid, uuid, text, text) from public, anon, authenticated;
revoke all on function public.duplicate_space(uuid, text, text) from public, anon, authenticated;
grant execute on function public.duplicate_item(uuid, uuid, text, text) to authenticated;
grant execute on function public.duplicate_space(uuid, text, text) to authenticated;

-- PostgREST nạp lại schema (cột mới, RPC can_duplicate_space).
notify pgrst, 'reload schema';

-- Ghi sổ ------------------------------------------------------------------------------------------

insert into public.app_migrations (id) values ('025_fork_toggle') on conflict (id) do nothing;

-- 004_files.sql · Quyền với file trên R2 (Phase 1: P1-15, D-28)
--
-- Làm gì:     hàm quyết định ai đọc / ghi được file nào. File không nằm trong Supabase Storage
--             mà ở Cloudflare R2 (bucket được cấp, mọi key dưới tiền tố `studyvault/`).
--             Edge Function `files` gọi các hàm này bằng JWT của người dùng rồi mới ký URL R2.
-- Chạy trước: 003_spaces.
-- Chạy lại:   an toàn.
--
-- Đường dẫn (tương đối, không gồm tiền tố `studyvault/<khu>/`):
--   content (riêng tư): {space_id}/{item_id}/{uuid}-{tên-file}   hoặc   {space_id}/_shared/{...}
--   public  (công khai, ai cũng đọc): covers/{space_id}/{...}   hoặc   site/{...}

-- Đường dẫn hợp lệ: các đoạn [A-Za-z0-9._-], không có đoạn rỗng, '.' hay '..'.
create or replace function public.valid_file_path(p_path text)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select p_path is not null
     and char_length(p_path) between 3 and 512
     and p_path ~ '^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)+$'
     and not exists (select 1 from unnest(string_to_array(p_path, '/')) s where s in ('.', '..'));
$$;

-- uuid chỉ nhận dạng chuẩn (chữ thường, có gạch): một không gian / mục chỉ có một tiền tố key.
create or replace function public.path_uuid(p_segment text)
returns uuid
language sql
immutable
set search_path = ''
as $$
  select case
    when p_segment ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    then p_segment::uuid
  end;
$$;

-- Security definer: đọc items bỏ qua RLS, tự kiểm quyền bằng can_view_*.
create or replace function public.can_read_content_object(p_path text)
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
  if v_space is null then
    return false;
  end if;
  if v_parts[2] = '_shared' then
    return public.can_view_space(v_space);
  end if;
  v_item := public.path_uuid(v_parts[2]);
  if v_item is null then
    return false;
  end if;
  return exists (select 1 from public.items i where i.id = v_item and i.space_id = v_space)
         and public.can_view_item(v_item);
end;
$$;

-- Bản theo lô cho trang có nhiều file (trả lại những đường dẫn đọc được).
create or replace function public.readable_content_objects(p_paths text[])
returns text[]
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(array_agg(p), '{}')
  from (select distinct p from unnest(p_paths[1:200]) p) x
  where public.can_read_content_object(p);
$$;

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
  if v_space is null or not public.can_edit_space(v_space) then
    return false;
  end if;
  if v_parts[2] = '_shared' then
    return true;
  end if;
  v_item := public.path_uuid(v_parts[2]);
  return v_item is not null
         and exists (select 1 from public.items i where i.id = v_item and i.space_id = v_space);
end;
$$;

-- Xoá file: như ghi, nhưng vẫn cho xoá khi mục (hoặc cả không gian) đã bị xoá, để dọn file mồ côi.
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
  if not public.can_edit_space(v_space) then
    return false;
  end if;
  if v_parts[2] = '_shared' then
    return true;
  end if;
  v_item := public.path_uuid(v_parts[2]);
  -- Mục còn thì phải thuộc đúng không gian; mục đã xoá thì người sửa được không gian dọn được.
  return v_item is not null
         and not exists (select 1 from public.items i where i.id = v_item and i.space_id <> v_space);
end;
$$;

create or replace function public.can_write_public_media(p_path text)
returns boolean
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_parts text[];
begin
  if not public.valid_file_path(p_path) then
    return false;
  end if;
  v_parts := string_to_array(p_path, '/');
  if v_parts[1] = 'site' then
    return public.is_admin();
  end if;
  if v_parts[1] = 'covers' and cardinality(v_parts) >= 3 then
    return public.can_edit_space(public.path_uuid(v_parts[2]));
  end if;
  return false;
end;
$$;

-- Supabase cấp EXECUTE thẳng cho anon / authenticated (default privileges), nên thu hồi cả hai.
revoke all on function public.can_read_content_object(text) from public, anon, authenticated;
revoke all on function public.readable_content_objects(text[]) from public, anon, authenticated;
revoke all on function public.can_write_content_object(text) from public, anon, authenticated;
revoke all on function public.can_delete_content_object(text) from public, anon, authenticated;
revoke all on function public.can_write_public_media(text) from public, anon, authenticated;
grant execute on function public.can_read_content_object(text) to anon, authenticated;
grant execute on function public.readable_content_objects(text[]) to anon, authenticated;
grant execute on function public.can_write_content_object(text) to authenticated;
grant execute on function public.can_write_public_media(text) to authenticated;
grant execute on function public.can_delete_content_object(text) to authenticated;
grant execute on function public.valid_file_path(text) to anon, authenticated;

-- Ghi sổ ------------------------------------------------------------------------------

insert into public.app_migrations (id) values ('004_files') on conflict (id) do nothing;

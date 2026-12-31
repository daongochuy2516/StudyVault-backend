-- 040_wallpapers.sql · Hình nền riêng của tài khoản (P6-47, D-78)
--
-- Làm gì:     bảng user_wallpapers (tối đa 5 ảnh mỗi tài khoản: 5 ô đánh số, unique (user_id, slot))
--             và wallpaper_prefs (ảnh đang dùng, độ phủ, độ mờ). File nằm trên R2, mỗi ô một key cố
--             định nên một tài khoản không bao giờ chiếm quá 5 file. RPC my_wallpapers,
--             add_wallpaper, remove_wallpaper, set_wallpaper_prefs (đều trả trạng thái mới) và ba hàm
--             quyền file cho Edge Function `files` (vùng `wallpaper`). Riêng tư: chỉ chính chủ đọc,
--             admin không xem được. Khách không có gì ở đây (ảnh nằm trong localStorage).
-- Chạy trước: 002_accounts (is_account, is_admin), 004_files (path_uuid).
-- Chạy lại:   an toàn.
-- Tương thích ngược (D-19): chỉ thêm mới.
--
-- Số 038, 039 để dành cho phase "Thi thật" đang tạm gác (docs/project/examexmode/plan.md).
-- Đường dẫn R2 (vùng wallpaper): {user_id}/{slot}, dưới `studyvault/content/_wallpapers/`.
-- Mã lỗi: forbidden (42501), invalid_input (22023, detail = slot | mime | size_bytes | cover | blur),
-- wallpaper_slot_taken, not_found (P0001).
-- Đặc tả: docs/project/baseline/12-decisions.md D-78; 04-access-control.md §5; 06-data-model.md §6c.

-- Bảng --------------------------------------------------------------------------------

create table if not exists public.user_wallpapers (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  slot smallint not null constraint user_wallpapers_slot_check check (slot between 1 and 5),
  mime text not null
    constraint user_wallpapers_mime_check check (mime in ('image/webp', 'image/jpeg')),
  size_bytes int not null
    constraint user_wallpapers_size_check check (size_bytes between 1 and 3145728),
  created_at timestamptz not null default now(),
  constraint user_wallpapers_user_slot_key unique (user_id, slot)
);

comment on table public.user_wallpapers is
  'Hình nền của tài khoản, tối đa 5 ô. id đổi mỗi lần thêm ảnh (client dùng làm khoá cache). '
  'Chỉ chính chủ đọc; ghi qua add_wallpaper / remove_wallpaper.';

create table if not exists public.wallpaper_prefs (
  user_id uuid primary key references public.profiles (id) on delete cascade,
  -- null = không dùng hình nền.
  active_id uuid references public.user_wallpapers (id) on delete set null,
  -- Lớp màu nền phủ lên ảnh (%), để chữ đọc được.
  cover smallint not null default 75
    constraint wallpaper_prefs_cover_check check (cover between 30 and 95),
  -- Độ mờ của ảnh (px).
  blur smallint not null default 0
    constraint wallpaper_prefs_blur_check check (blur between 0 and 20),
  updated_at timestamptz not null default now()
);

create index if not exists wallpaper_prefs_active_idx on public.wallpaper_prefs (active_id);

-- RLS ---------------------------------------------------------------------------------
-- Chỉ đọc dòng của mình; không vai trò API nào ghi thẳng (đi qua RPC bên dưới).

alter table public.user_wallpapers enable row level security;
alter table public.wallpaper_prefs enable row level security;

drop policy if exists user_wallpapers_select on public.user_wallpapers;
create policy user_wallpapers_select on public.user_wallpapers
  for select to authenticated
  using (user_id = (select auth.uid()) and (select public.is_account()));

drop policy if exists wallpaper_prefs_select on public.wallpaper_prefs;
create policy wallpaper_prefs_select on public.wallpaper_prefs
  for select to authenticated
  using (user_id = (select auth.uid()) and (select public.is_account()));

revoke all on table public.user_wallpapers from public, anon, authenticated;
revoke all on table public.wallpaper_prefs from public, anon, authenticated;
grant select on table public.user_wallpapers to authenticated;
grant select on table public.wallpaper_prefs to authenticated;

-- Hàm phụ -----------------------------------------------------------------------------

-- uid của tài khoản đang gọi; khách, phiên ẩn danh, tài khoản bị khoá → forbidden.
create or replace function public.wallpaper_require_account()
returns uuid
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.is_account() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  return auth.uid();
end;
$$;

create or replace function public.wallpaper_state(p_user uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'wallpapers', coalesce((
      select jsonb_agg(jsonb_build_object('id', w.id, 'slot', w.slot) order by w.slot)
      from public.user_wallpapers w
      where w.user_id = p_user), '[]'::jsonb),
    'active_id', (select p.active_id from public.wallpaper_prefs p where p.user_id = p_user),
    'cover', coalesce((select p.cover from public.wallpaper_prefs p where p.user_id = p_user), 75),
    'blur', coalesce((select p.blur from public.wallpaper_prefs p where p.user_id = p_user), 0));
$$;

-- RPC ---------------------------------------------------------------------------------

-- { wallpapers: [{ id, slot }], active_id, cover, blur }. Các RPC ghi trả cùng dạng.
create or replace function public.my_wallpapers()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  return public.wallpaper_state(public.wallpaper_require_account());
end;
$$;

-- Ghi nhận ảnh vừa tải lên ô p_slot và dùng luôn ảnh đó.
create or replace function public.add_wallpaper(p_slot int, p_mime text, p_size_bytes int)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_uid uuid := public.wallpaper_require_account();
  v_id uuid;
begin
  if p_slot is null or p_slot not between 1 and 5 then
    raise exception 'invalid_input' using errcode = '22023', detail = 'slot';
  end if;
  if p_mime is null or p_mime not in ('image/webp', 'image/jpeg') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'mime';
  end if;
  if p_size_bytes is null or p_size_bytes not between 1 and 3145728 then
    raise exception 'invalid_input' using errcode = '22023', detail = 'size_bytes';
  end if;

  insert into public.user_wallpapers (user_id, slot, mime, size_bytes)
  values (v_uid, p_slot, p_mime, p_size_bytes)
  on conflict (user_id, slot) do nothing
  returning id into v_id;
  if v_id is null then
    raise exception 'wallpaper_slot_taken' using errcode = 'P0001';
  end if;

  insert into public.wallpaper_prefs (user_id, active_id)
  values (v_uid, v_id)
  on conflict (user_id) do update set active_id = excluded.active_id, updated_at = now();

  return public.wallpaper_state(v_uid);
end;
$$;

-- Gỡ một ảnh (client đã xoá file trên R2 trước). Ảnh đang dùng thì thành không dùng hình nền. Id không
-- còn (máy khác vừa xoá) không phải lỗi.
create or replace function public.remove_wallpaper(p_id uuid)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_uid uuid := public.wallpaper_require_account();
begin
  delete from public.user_wallpapers w where w.id = p_id and w.user_id = v_uid;
  return public.wallpaper_state(v_uid);
end;
$$;

-- p_active_id null = không dùng hình nền.
create or replace function public.set_wallpaper_prefs(p_active_id uuid, p_cover int, p_blur int)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_uid uuid := public.wallpaper_require_account();
begin
  if p_cover is null or p_cover not between 30 and 95 then
    raise exception 'invalid_input' using errcode = '22023', detail = 'cover';
  end if;
  if p_blur is null or p_blur not between 0 and 20 then
    raise exception 'invalid_input' using errcode = '22023', detail = 'blur';
  end if;
  if p_active_id is not null and not exists (
       select 1 from public.user_wallpapers w where w.id = p_active_id and w.user_id = v_uid) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;

  insert into public.wallpaper_prefs (user_id, active_id, cover, blur)
  values (v_uid, p_active_id, p_cover, p_blur)
  on conflict (user_id) do update
    set active_id = excluded.active_id, cover = excluded.cover, blur = excluded.blur,
        updated_at = now();

  return public.wallpaper_state(v_uid);
end;
$$;

-- Quyền file (Edge Function `files`, vùng `wallpaper`) --------------------------------------

-- Chủ của đường dẫn {user_id}/{1..5}; sai dạng → null.
create or replace function public.wallpaper_path_owner(p_path text)
returns uuid
language sql
immutable
set search_path = ''
as $$
  select case
    when p_path ~ '^[0-9a-f-]{36}/[1-5]$' then public.path_uuid(split_part(p_path, '/', 1))
  end;
$$;

create or replace function public.can_read_wallpaper(p_path text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(public.is_account() and public.wallpaper_path_owner(p_path) = auth.uid(), false);
$$;

-- Chỉ ghi vào ô còn trống: danh sách cũ ở một máy khác không đè được lên ảnh đang có.
create or replace function public.can_write_wallpaper(p_path text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select public.can_read_wallpaper(p_path) and not exists (
    select 1 from public.user_wallpapers w
    where w.user_id = auth.uid() and w.slot::text = split_part(p_path, '/', 2));
$$;

-- Chính chủ, hoặc admin dọn file của tài khoản đã bị xoá (còn tài khoản thì admin không đụng được).
create or replace function public.can_delete_wallpaper(p_path text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select public.can_read_wallpaper(p_path) or (
    public.is_admin()
    and public.wallpaper_path_owner(p_path) is not null
    and not exists (
      select 1 from public.profiles p where p.id = public.wallpaper_path_owner(p_path)));
$$;

-- Quyền gọi ---------------------------------------------------------------------------

revoke all on function public.wallpaper_require_account() from public, anon, authenticated;
revoke all on function public.wallpaper_state(uuid) from public, anon, authenticated;
revoke all on function public.wallpaper_path_owner(text) from public, anon, authenticated;
revoke all on function public.my_wallpapers() from public, anon, authenticated;
revoke all on function public.add_wallpaper(int, text, int) from public, anon, authenticated;
revoke all on function public.remove_wallpaper(uuid) from public, anon, authenticated;
revoke all on function public.set_wallpaper_prefs(uuid, int, int) from public, anon, authenticated;
revoke all on function public.can_read_wallpaper(text) from public, anon, authenticated;
revoke all on function public.can_write_wallpaper(text) from public, anon, authenticated;
revoke all on function public.can_delete_wallpaper(text) from public, anon, authenticated;

grant execute on function public.my_wallpapers() to authenticated;
grant execute on function public.add_wallpaper(int, text, int) to authenticated;
grant execute on function public.remove_wallpaper(uuid) to authenticated;
grant execute on function public.set_wallpaper_prefs(uuid, int, int) to authenticated;
grant execute on function public.can_read_wallpaper(text) to authenticated;
grant execute on function public.can_write_wallpaper(text) to authenticated;
grant execute on function public.can_delete_wallpaper(text) to authenticated;

notify pgrst, 'reload schema';

-- Ghi sổ ------------------------------------------------------------------------------

insert into public.app_migrations (id) values ('040_wallpapers') on conflict (id) do nothing;

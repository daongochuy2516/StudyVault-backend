-- 003_spaces.sql · Không gian, mục, quyền xem, mở khoá bằng mật khẩu (Phase 1: P1-10…P1-14)
--
-- Làm gì:     bảng spaces, space_secrets, space_grants, unlock_attempts, space_members (dùng ở
--             Phase 6, tạo trước vì can_view_space tham chiếu), items, links; hàm quyền
--             can_create_space / can_edit_space / can_view_space / can_view_item / can_edit_item;
--             RLS; RPC space_access, unlock_space, set_space_password, publish_space,
--             reorder_items, reorder_spaces; job pg_cron dọn dữ liệu mở khoá.
-- Chạy trước: 002_accounts.
-- Chạy lại:   an toàn.
--
-- Đặc tả: docs/project/baseline/04-access-control.md §2–4; 06-data-model.md §3–4.

-- Bảng --------------------------------------------------------------------------------

create table if not exists public.spaces (
  id uuid primary key default gen_random_uuid(),
  slug text not null unique
    check (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$' and char_length(slug) between 3 and 60),
  title text not null check (char_length(btrim(title)) between 1 and 120),
  description_md text check (char_length(description_md) <= 20000),
  cover_path text,
  accent text check (accent in ('indigo', 'emerald', 'rose', 'amber', 'sky', 'violet', 'teal',
                                'orange')),
  icon text check (char_length(icon) <= 40),
  visibility text not null default 'private'
    check (visibility in ('public', 'password', 'members', 'restricted', 'private')),
  members_skip_password boolean not null default true,
  password_version int not null default 0,
  -- Không có default: trigger check_space_row lấy site_settings.default_grant_ttl khi bỏ trống.
  grant_ttl interval not null
    check (grant_ttl between interval '1 hour' and interval '365 days'),
  listed boolean not null default true,
  status text not null default 'draft' check (status in ('draft', 'published')),
  published_at timestamptz,
  sort_order int not null default 0,
  owner_id uuid references public.profiles (id) on delete set null,
  deleted_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists spaces_owner_idx on public.spaces (owner_id);
create index if not exists spaces_home_idx on public.spaces (sort_order, created_at)
  where status = 'published' and deleted_at is null;

-- Hash mật khẩu tách riêng: spaces ai cũng đọc được siêu dữ liệu, bảng này thì không ai.
create table if not exists public.space_secrets (
  space_id uuid primary key references public.spaces (id) on delete cascade,
  password_hash text not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.space_grants (
  space_id uuid not null references public.spaces (id) on delete cascade,
  user_id uuid not null references auth.users (id) on delete cascade,
  password_version int not null,
  granted_at timestamptz not null default now(),
  expires_at timestamptz not null,
  created_at timestamptz not null default now(),
  primary key (space_id, user_id)
);

create index if not exists space_grants_user_idx on public.space_grants (user_id, space_id);

create table if not exists public.unlock_attempts (
  id bigint generated always as identity primary key,
  space_id uuid not null references public.spaces (id) on delete cascade,
  user_id uuid not null references auth.users (id) on delete cascade,
  success boolean not null,
  created_at timestamptz not null default now()
);

create index if not exists unlock_attempts_lookup_idx
  on public.unlock_attempts (user_id, space_id, created_at desc);
create index if not exists unlock_attempts_created_idx on public.unlock_attempts (created_at);
create index if not exists unlock_attempts_space_idx on public.unlock_attempts (space_id);

create table if not exists public.space_members (
  space_id uuid not null references public.spaces (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  role text not null default 'viewer' check (role in ('viewer', 'editor')),
  created_at timestamptz not null default now(),
  primary key (space_id, user_id)
);

create index if not exists space_members_user_idx on public.space_members (user_id, space_id);

create table if not exists public.items (
  id uuid primary key default gen_random_uuid(),
  space_id uuid not null references public.spaces (id) on delete cascade,
  type text not null check (type in ('quiz', 'lesson', 'pdf', 'html', 'link')),
  slug text not null
    check (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$' and char_length(slug) between 1 and 80),
  title text not null check (char_length(btrim(title)) between 1 and 200),
  summary text check (char_length(summary) <= 500),
  group_label text check (char_length(group_label) <= 80),
  sort_order int not null default 0,
  status text not null default 'draft' check (status in ('draft', 'published')),
  created_by uuid references public.profiles (id) on delete set null,
  deleted_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (space_id, slug)
);

create index if not exists items_space_idx on public.items (space_id, sort_order);
create index if not exists items_created_by_idx on public.items (created_by);

create table if not exists public.links (
  item_id uuid primary key references public.items (id) on delete cascade,
  url text not null check (url ~ '^https?://' and char_length(url) <= 2000),
  note_md text check (char_length(note_md) <= 20000),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- Hàm quyền ----------------------------------------------------------------------------

create or replace function public.can_create_space()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  -- Phase 6: thêm editor.
  select public.is_admin();
$$;

create or replace function public.can_edit_space(p_space_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  -- Phase 6: hoặc editor là owner_id / space_members.role = 'editor'.
  select p_space_id is not null and public.is_admin();
$$;

create or replace function public.can_view_space(p_space_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.spaces s
    where s.id = p_space_id
      and (
        public.can_edit_space(s.id)
        or (
          s.status = 'published' and s.deleted_at is null and (
               s.visibility = 'public'
            or (s.visibility = 'members' and public.is_account())
            or (s.visibility = 'password' and (
                  (s.members_skip_password and public.is_account())
                  or exists (select 1 from public.space_grants g
                             where g.space_id = s.id
                               and g.user_id = auth.uid()
                               and g.password_version = s.password_version
                               and g.expires_at > now())))
            or (s.visibility = 'restricted' and public.is_account() and exists (
                  select 1 from public.space_members m
                  where m.space_id = s.id and m.user_id = auth.uid()))
          )
        )
      )
  );
$$;

create or replace function public.can_view_item(p_item_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.items i
    where i.id = p_item_id
      and (
        public.can_edit_space(i.space_id)
        or (i.status = 'published' and i.deleted_at is null and public.can_view_space(i.space_id))
      )
  );
$$;

create or replace function public.can_edit_item(p_item_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.items i where i.id = p_item_id and public.can_edit_space(i.space_id)
  );
$$;

-- Trigger -----------------------------------------------------------------------------

drop trigger if exists spaces_set_updated_at on public.spaces;
create trigger spaces_set_updated_at
  before update on public.spaces
  for each row execute function public.set_updated_at();

drop trigger if exists items_set_updated_at on public.items;
create trigger items_set_updated_at
  before update on public.items
  for each row execute function public.set_updated_at();

drop trigger if exists links_set_updated_at on public.links;
create trigger links_set_updated_at
  before update on public.links
  for each row execute function public.set_updated_at();

drop trigger if exists space_secrets_set_updated_at on public.space_secrets;
create trigger space_secrets_set_updated_at
  before update on public.space_secrets
  for each row execute function public.set_updated_at();

-- Gọi từ API (PostgREST đặt role anon / authenticated) hay từ service_role, postgres, hàm
-- security definer khác? GUC "role" giữ giá trị SET ROLE kể cả bên trong hàm security definer.
create or replace function public.is_api_caller()
returns boolean
language sql
stable
set search_path = ''
as $$
  select coalesce(current_setting('role', true), 'none') in ('anon', 'authenticated');
$$;

-- Không gian 'password' đã xuất bản phải có mật khẩu. RLS không kiểm tra liên bảng được nên
-- kiểm ở đây (áp cho cả update thẳng qua API, không chỉ RPC publish_space).
-- Security definer để đọc space_secrets (không có policy) và site_settings.
create or replace function public.check_space_row()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    if new.grant_ttl is null then
      select s.default_grant_ttl into new.grant_ttl from public.site_settings s where s.id;
      new.grant_ttl := coalesce(new.grant_ttl, interval '30 days');
    end if;
    if new.owner_id is null then
      new.owner_id := auth.uid();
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

drop trigger if exists spaces_check_row on public.spaces;
create trigger spaces_check_row
  before insert or update on public.spaces
  for each row execute function public.check_space_row();

create or replace function public.check_item_row()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' then
    if new.type is distinct from old.type then
      raise exception 'item_type_immutable' using errcode = 'P0001';
    end if;
    -- Đường dẫn file trong Storage chứa space_id, nên không cho chuyển mục sang không gian khác.
    if new.space_id is distinct from old.space_id then
      raise exception 'item_space_immutable' using errcode = 'P0001';
    end if;
  elsif new.created_by is null then
    new.created_by := auth.uid();
  end if;
  return new;
end;
$$;

drop trigger if exists items_check_row on public.items;
create trigger items_check_row
  before insert or update on public.items
  for each row execute function public.check_item_row();

-- Bảng con theo loại mục (links; Phase 2+: quizzes, lessons, item_files): item phải đúng loại.
-- TG_ARGV[0] = loại mong đợi.
create or replace function public.check_item_child_type()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_type text;
begin
  select i.type into v_type from public.items i where i.id = new.item_id;
  if v_type is distinct from tg_argv[0] then
    raise exception 'item_type_mismatch' using errcode = 'P0001',
      detail = format('Cần mục loại %s, mục này loại %s.', tg_argv[0], coalesce(v_type, '?'));
  end if;
  return new;
end;
$$;

drop trigger if exists links_check_type on public.links;
create trigger links_check_type
  before insert or update on public.links
  for each row execute function public.check_item_child_type('link');

-- RLS ---------------------------------------------------------------------------------

alter table public.spaces enable row level security;
alter table public.space_secrets enable row level security;
alter table public.space_grants enable row level security;
alter table public.unlock_attempts enable row level security;
alter table public.space_members enable row level security;
alter table public.items enable row level security;
alter table public.links enable row level security;

-- spaces: siêu dữ liệu của không gian đã xuất bản, không riêng tư thì ai cũng đọc được
-- (trang khoá cần tiêu đề, mô tả, bìa). Nội dung (items…) mới theo can_view_space.
drop policy if exists spaces_select on public.spaces;
create policy spaces_select on public.spaces
  for select to anon, authenticated
  -- (select is_admin()) tính một lần cho cả câu. Phase 6 (editor) thêm can_edit_space(id).
  using (
    (select public.is_admin())
    or (status = 'published' and deleted_at is null and visibility <> 'private')
  );

drop policy if exists spaces_insert on public.spaces;
create policy spaces_insert on public.spaces
  for insert to authenticated
  with check ((select public.can_create_space()));

drop policy if exists spaces_update on public.spaces;
create policy spaces_update on public.spaces
  for update to authenticated
  using (public.can_edit_space(id))
  with check (public.can_edit_space(id));

drop policy if exists spaces_delete on public.spaces;
create policy spaces_delete on public.spaces
  for delete to authenticated
  using (public.can_edit_space(id));

-- space_secrets, unlock_attempts: không policy nào. Chỉ hàm security definer đụng tới.

drop policy if exists space_grants_select on public.space_grants;
create policy space_grants_select on public.space_grants
  for select to authenticated
  using (user_id = (select auth.uid()) or (select public.is_admin()));

drop policy if exists space_grants_delete on public.space_grants;
create policy space_grants_delete on public.space_grants
  for delete to authenticated
  using (user_id = (select auth.uid()) or public.can_edit_space(space_id));

drop policy if exists space_members_select on public.space_members;
create policy space_members_select on public.space_members
  for select to authenticated
  using (user_id = (select auth.uid()) or public.can_edit_space(space_id));

drop policy if exists space_members_write on public.space_members;
create policy space_members_write on public.space_members
  for all to authenticated
  using ((select public.is_admin()))
  with check ((select public.is_admin()));

drop policy if exists items_select on public.items;
create policy items_select on public.items
  for select to anon, authenticated
  using (
    (select public.is_admin())
    or (status = 'published' and deleted_at is null and public.can_view_space(space_id))
  );

drop policy if exists items_insert on public.items;
create policy items_insert on public.items
  for insert to authenticated
  with check (public.can_edit_space(space_id));

drop policy if exists items_update on public.items;
create policy items_update on public.items
  for update to authenticated
  using (public.can_edit_space(space_id))
  with check (public.can_edit_space(space_id));

drop policy if exists items_delete on public.items;
create policy items_delete on public.items
  for delete to authenticated
  using (public.can_edit_space(space_id));

drop policy if exists links_select on public.links;
create policy links_select on public.links
  for select to anon, authenticated
  using (public.can_view_item(item_id));

drop policy if exists links_write on public.links;
create policy links_write on public.links
  for all to authenticated
  using (public.can_edit_item(item_id))
  with check (public.can_edit_item(item_id));

-- Quyền bảng (RLS lọc dòng, grant lọc thao tác).
revoke all on table public.space_secrets from anon, authenticated;
revoke all on table public.unlock_attempts from anon, authenticated;

revoke all on table public.space_grants from anon, authenticated;
grant select, delete on table public.space_grants to authenticated;

revoke all on table public.space_members from anon, authenticated;
grant select, insert, update, delete on table public.space_members to authenticated;

revoke all on table public.spaces from anon, authenticated;
grant select on table public.spaces to anon, authenticated;
grant insert, update, delete on table public.spaces to authenticated;

revoke all on table public.items from anon, authenticated;
grant select on table public.items to anon, authenticated;
grant insert, update, delete on table public.items to authenticated;

revoke all on table public.links from anon, authenticated;
grant select on table public.links to anon, authenticated;
grant insert, update, delete on table public.links to authenticated;

-- RPC ---------------------------------------------------------------------------------

create or replace function public.space_public_json(p_space public.spaces)
returns jsonb
language sql
stable
set search_path = ''
as $$
  select jsonb_build_object(
    'id', p_space.id,
    'slug', p_space.slug,
    'title', p_space.title,
    'description_md', p_space.description_md,
    'cover_path', p_space.cover_path,
    'accent', p_space.accent,
    'icon', p_space.icon,
    'visibility', p_space.visibility,
    'members_skip_password', p_space.members_skip_password,
    'listed', p_space.listed,
    'status', p_space.status,
    'published_at', p_space.published_at
  );
$$;

-- Giao diện cần biết hiện trang nào (RLS chỉ trả rỗng, không nói vì sao).
-- reason: ok | need_password | need_login | not_invited | not_found.
-- Không gian riêng tư / nháp / đã xoá với người không sửa được = not_found (như không tồn tại).
create or replace function public.space_access(p_slug text)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_space public.spaces%rowtype;
  v_reason text;
begin
  select * into v_space from public.spaces s where s.slug = lower(btrim(p_slug));
  if not found
     or (not public.can_edit_space(v_space.id)
         and (v_space.status <> 'published' or v_space.deleted_at is not null
              or v_space.visibility = 'private')) then
    return jsonb_build_object('space', null, 'can_view', false, 'reason', 'not_found');
  end if;

  if public.can_view_space(v_space.id) then
    v_reason := 'ok';
  elsif v_space.visibility = 'password' then
    v_reason := 'need_password';
  elsif v_space.visibility = 'restricted' and public.is_account() then
    v_reason := 'not_invited';
  else
    v_reason := 'need_login';
  end if;

  return jsonb_build_object(
    'space', public.space_public_json(v_space),
    'can_view', v_reason = 'ok',
    'reason', v_reason,
    'can_edit', public.can_edit_space(v_space.id)
  );
end;
$$;

-- Mở khoá không gian có mật khẩu (D-06, 04 §3.2). Cần một phiên (ẩn danh cũng được).
-- Trả jsonb thay vì raise để lượt sai được ghi lại (raise thì insert unlock_attempts bị huỷ).
create or replace function public.unlock_space(p_space_id uuid, p_password text)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  c_max_failures constant int := 10;
  c_window constant interval := interval '15 minutes';
  v_uid uuid := auth.uid();
  v_space public.spaces%rowtype;
  v_hash text;
  v_failures int;
  v_oldest timestamptz;
  v_ok boolean;
  v_expires timestamptz;
begin
  if v_uid is null then
    raise exception 'not_authenticated' using errcode = '42501';
  end if;

  select * into v_space from public.spaces s
  where s.id = p_space_id and s.visibility = 'password'
    and ((s.status = 'published' and s.deleted_at is null) or public.can_edit_space(s.id));
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'not_found');
  end if;

  -- Tuần tự hoá theo (người, không gian): gửi song song nhiều lượt không vượt được giới hạn.
  perform pg_advisory_xact_lock(hashtextextended(v_uid::text || ':' || p_space_id::text, 0));

  select count(*), min(a.created_at) into v_failures, v_oldest
  from public.unlock_attempts a
  where a.user_id = v_uid and a.space_id = p_space_id and not a.success
    and a.created_at > now() - c_window;
  if v_failures >= c_max_failures then
    return jsonb_build_object('ok', false, 'reason', 'rate_limited',
                              'retry_at', v_oldest + c_window);
  end if;

  select x.password_hash into v_hash from public.space_secrets x where x.space_id = p_space_id;
  v_ok := v_hash is not null and p_password is not null
          and extensions.crypt(p_password, v_hash) = v_hash;

  insert into public.unlock_attempts (space_id, user_id, success)
  values (p_space_id, v_uid, v_ok);

  if not v_ok then
    return jsonb_build_object('ok', false, 'reason', 'wrong_password',
                              'remaining', greatest(c_max_failures - v_failures - 1, 0));
  end if;

  v_expires := now() + v_space.grant_ttl;
  insert into public.space_grants (space_id, user_id, password_version, granted_at, expires_at)
  values (p_space_id, v_uid, v_space.password_version, now(), v_expires)
  on conflict (space_id, user_id) do update
    set password_version = excluded.password_version,
        granted_at = excluded.granted_at,
        expires_at = excluded.expires_at;

  return jsonb_build_object('ok', true, 'reason', 'ok', 'expires_at', v_expires);
end;
$$;

-- Đặt / đổi / gỡ (null) mật khẩu. Luôn tăng password_version: mọi quyền mở khoá cũ hết hiệu lực.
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
  if not public.can_edit_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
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

create or replace function public.space_has_password(p_space_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select public.can_edit_space(p_space_id)
     and exists (select 1 from public.space_secrets x where x.space_id = p_space_id);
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
  if not public.can_edit_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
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

create or replace function public.reorder_spaces(p_ids uuid[])
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if coalesce(cardinality(p_ids), 0) <> (select count(distinct x) from unnest(p_ids) x) then
    raise exception 'invalid_ids' using errcode = '22023';
  end if;
  update public.spaces s set sort_order = (x.ord * 10)::int
  from unnest(p_ids) with ordinality as x(id, ord)
  where s.id = x.id;
end;
$$;

-- Dọn dữ liệu mở khoá (04 §3.3): lượt thử > 30 ngày, quyền đã hết hạn > 30 ngày, phiên ẩn danh
-- tạo > 60 ngày mà không còn quyền mở khoá nào còn hạn.
create or replace function public.cleanup_access_data()
returns void
language sql
volatile
security definer
set search_path = ''
as $$
  delete from public.unlock_attempts where created_at < now() - interval '30 days';
  delete from public.space_grants where expires_at < now() - interval '30 days';
  delete from auth.users u
  where u.is_anonymous
    and u.created_at < now() - interval '60 days'
    and not exists (select 1 from public.space_grants g
                    where g.user_id = u.id and g.expires_at > now());
$$;

revoke all on function public.cleanup_access_data() from public, anon, authenticated;
revoke all on function public.check_space_row() from public, anon, authenticated;
revoke all on function public.check_item_row() from public, anon;
revoke all on function public.check_item_child_type() from public, anon, authenticated;
revoke all on function public.unlock_space(uuid, text) from public, anon;
revoke all on function public.set_space_password(uuid, text) from public, anon;
revoke all on function public.publish_space(uuid, boolean) from public, anon;
revoke all on function public.reorder_items(uuid, uuid[]) from public, anon;
revoke all on function public.reorder_spaces(uuid[]) from public, anon;
revoke all on function public.space_has_password(uuid) from public, anon;
grant execute on function public.unlock_space(uuid, text) to authenticated;
grant execute on function public.set_space_password(uuid, text) to authenticated;
grant execute on function public.publish_space(uuid, boolean) to authenticated;
grant execute on function public.reorder_items(uuid, uuid[]) to authenticated;
grant execute on function public.reorder_spaces(uuid[]) to authenticated;
grant execute on function public.space_has_password(uuid) to authenticated;
grant execute on function public.space_access(text) to anon, authenticated;
grant execute on function public.can_view_space(uuid) to anon, authenticated;
grant execute on function public.can_view_item(uuid) to anon, authenticated;
grant execute on function public.can_edit_space(uuid) to anon, authenticated;
grant execute on function public.can_edit_item(uuid) to anon, authenticated;
grant execute on function public.can_create_space() to anon, authenticated;

-- Job định kỳ: Chủ nhật 03:40 UTC. cron.schedule cùng tên thì ghi đè, nên chạy lại an toàn.
select cron.schedule('studyvault-cleanup-access', '40 3 * * 0',
                     'select public.cleanup_access_data()');

-- Ghi sổ ------------------------------------------------------------------------------

insert into public.app_migrations (id) values ('003_spaces') on conflict (id) do nothing;

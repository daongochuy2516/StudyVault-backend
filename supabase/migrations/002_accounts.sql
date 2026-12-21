-- 002_accounts.sql · Tài khoản, mã mời, cài đặt site (Phase 1: P1-01, P1-02, P1-04c)
--
-- Làm gì:     bảng profiles, site_settings, invite_codes, invite_redemptions; hàm quyền
--             current_role_name / is_admin / is_account; trigger handle_new_user (đăng ký
--             bằng mã mời, D-18; chặn phiên ẩn danh tự nâng cấp), protect_profile_fields (chặn tự đổi vai trò, chặn hạ admin
--             cuối cùng); RPC check_invite / create_invite / revoke_invite / touch_last_seen.
-- Chạy trước: 001_init.
-- Chạy lại:   an toàn (if not exists, create or replace, drop ... if exists).
--
-- Đặc tả: docs/project/baseline/04-access-control.md §1, §6; 06-data-model.md §2, §5.

-- Bảng --------------------------------------------------------------------------------

create table if not exists public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  email text,
  display_name text not null check (char_length(btrim(display_name)) between 1 and 80),
  role text not null default 'member' check (role in ('member', 'editor', 'admin')),
  disabled boolean not null default false,
  last_seen_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

comment on table public.profiles is
  'Một dòng cho mỗi tài khoản thật (phiên ẩn danh không có). role / disabled chỉ admin đổi.';

create index if not exists profiles_role_idx on public.profiles (role) where role = 'admin';

create table if not exists public.site_settings (
  id boolean primary key default true check (id),
  site_name text not null default 'StudyVault' check (char_length(site_name) between 1 and 60),
  tagline text check (char_length(tagline) <= 200),
  og_image_path text,
  default_grant_ttl interval not null default '30 days'
    check (default_grant_ttl between interval '1 hour' and interval '365 days'),
  signup_enabled boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

comment on table public.site_settings is
  'Đúng một dòng. Ai cũng đọc được; chỉ admin sửa. signup_enabled = false tạm ngừng mọi mã mời.';

insert into public.site_settings (id) values (true) on conflict (id) do nothing;

create table if not exists public.invite_codes (
  code text primary key check (code ~ '^[A-Z2-7]{12}$'),
  note text check (char_length(note) <= 200),
  role text not null default 'member' check (role in ('member', 'editor')),
  max_uses int not null default 1 check (max_uses between 1 and 1000),
  used_count int not null default 0 check (used_count >= 0),
  expires_at timestamptz,
  revoked_at timestamptz,
  created_by uuid references public.profiles (id) on delete set null,
  created_at timestamptz not null default now()
);

comment on table public.invite_codes is
  'Mã mời đăng ký (D-18). Chỉ admin đọc; tạo / thu hồi qua RPC; used_count chỉ trigger tăng.';

create table if not exists public.invite_redemptions (
  user_id uuid primary key references public.profiles (id) on delete cascade,
  code text not null references public.invite_codes (code) on delete cascade,
  redeemed_at timestamptz not null default now()
);

create index if not exists invite_redemptions_code_idx on public.invite_redemptions (code);

-- Hàm quyền ----------------------------------------------------------------------------
-- security definer để đọc profiles mà không vòng lại RLS của chính profiles.

create or replace function public.jwt_is_anonymous()
returns boolean
language sql
stable
set search_path = ''
as $$
  select coalesce((auth.jwt() ->> 'is_anonymous')::boolean, false);
$$;

create or replace function public.current_role_name()
returns text
language sql
stable
security definer
set search_path = ''
as $$
  select case
    when auth.uid() is null then 'visitor'
    when public.jwt_is_anonymous() then 'anonymous'
    else coalesce(
      (select p.role from public.profiles p where p.id = auth.uid() and not p.disabled),
      -- Có phiên nhưng không có profile đang hoạt động (bị khoá, hoặc ẩn danh đã gắn email
      -- mà không qua mã mời): không có quyền gì hơn phiên ẩn danh.
      'anonymous'
    )
  end;
$$;

comment on function public.current_role_name() is
  '''visitor'' | ''anonymous'' | ''member'' | ''editor'' | ''admin''. Tài khoản bị khoá = anonymous.';

create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.profiles p
    where p.id = auth.uid() and p.role = 'admin' and not p.disabled
  ) and not public.jwt_is_anonymous();
$$;

create or replace function public.is_account()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  -- "Đã đăng nhập thật": có profile, không bị khoá, không phải phiên ẩn danh.
  -- Đừng dùng auth.uid() is not null: phiên ẩn danh mở khoá mật khẩu cũng có uid.
  select exists (
    select 1 from public.profiles p where p.id = auth.uid() and not p.disabled
  ) and not public.jwt_is_anonymous();
$$;

-- Trigger -----------------------------------------------------------------------------

drop trigger if exists profiles_set_updated_at on public.profiles;
create trigger profiles_set_updated_at
  before update on public.profiles
  for each row execute function public.set_updated_at();

drop trigger if exists site_settings_set_updated_at on public.site_settings;
create trigger site_settings_set_updated_at
  before update on public.site_settings
  for each row execute function public.set_updated_at();

-- Đăng ký (D-18, 04 §6.1). Constraint trigger hoãn tới lúc commit transaction của GoTrue:
-- GoTrue tạo user (INSERT) rồi mới ghi app_metadata (UPDATE) trong cùng transaction, nên phải đọc
-- lại dòng lúc commit mới thấy provisioned_by. raise ở đây thì commit hỏng, việc tạo user bị huỷ,
-- client nhận "Database error saving new user".
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user auth.users%rowtype;
  v_name text;
  v_role text := 'member';
  v_code text;
  v_invite public.invite_codes%rowtype;
  v_signup_enabled boolean;
begin
  -- Đọc bản mới nhất của dòng (NEW là bản lúc INSERT). User đã bị xoá trong cùng transaction: bỏ qua.
  select * into v_user from auth.users u where u.id = new.id;
  if not found or exists (select 1 from public.profiles p where p.id = new.id) then
    return null;
  end if;

  -- Phiên ẩn danh (mở khoá mật khẩu) không phải tài khoản: không tạo profile.
  if coalesce(v_user.is_anonymous, false) then
    return null;
  end if;

  -- raw_user_meta_data do client tự ghi: chỉ dùng cho tên hiển thị và mã mời,
  -- không bao giờ để quyết định vai trò.
  v_name := left(btrim(coalesce(v_user.raw_user_meta_data ->> 'display_name', '')), 80);
  if v_name = '' then
    v_name := left(split_part(coalesce(v_user.email, ''), '@', 1), 80);
  end if;
  if v_name = '' then
    v_name := 'Thành viên';
  end if;

  -- app_metadata chỉ service_role ghi được (Edge Function admin-users).
  if coalesce(v_user.raw_app_meta_data ->> 'provisioned_by', '') = 'admin' then
    if v_user.raw_app_meta_data ->> 'initial_role' in ('member', 'editor') then
      v_role := v_user.raw_app_meta_data ->> 'initial_role';
    end if;
    insert into public.profiles (id, email, display_name, role)
    values (v_user.id, v_user.email, v_name, v_role);
    return null;
  end if;

  v_code := regexp_replace(upper(coalesce(v_user.raw_user_meta_data ->> 'invite_code', '')),
                           '[^A-Z0-9]', '', 'g');
  if v_code = '' then
    raise exception 'invite_required' using errcode = 'P0001';
  end if;

  select s.signup_enabled into v_signup_enabled from public.site_settings s where s.id;
  if not coalesce(v_signup_enabled, true) then
    raise exception 'signup_disabled' using errcode = 'P0001';
  end if;

  -- Khoá dòng mã: hai người tranh lượt cuối thì người sau chờ, đọc lại used_count rồi bị từ chối.
  select * into v_invite from public.invite_codes c where c.code = v_code for update;
  if not found then
    raise exception 'invite_not_found' using errcode = 'P0001';
  elsif v_invite.revoked_at is not null then
    raise exception 'invite_revoked' using errcode = 'P0001';
  elsif v_invite.expires_at is not null and v_invite.expires_at <= now() then
    raise exception 'invite_expired' using errcode = 'P0001';
  elsif v_invite.used_count >= v_invite.max_uses then
    raise exception 'invite_used_up' using errcode = 'P0001';
  end if;

  update public.invite_codes set used_count = used_count + 1 where code = v_code;

  insert into public.profiles (id, email, display_name, role)
  values (v_user.id, v_user.email, v_name, v_invite.role);

  insert into public.invite_redemptions (user_id, code) values (v_user.id, v_code);

  return null;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create constraint trigger on_auth_user_created
  after insert on auth.users
  deferrable initially deferred
  for each row execute function public.handle_new_user();

-- Phiên ẩn danh không được tự "nâng cấp" thành tài khoản thật (gắn email / mật khẩu qua
-- updateUser): làm vậy là có tài khoản mà không qua mã mời, và chiếm được email chưa đăng ký.
create or replace function public.block_anonymous_upgrade()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if coalesce(old.is_anonymous, false) and not coalesce(new.is_anonymous, false) then
    raise exception 'anonymous_upgrade_disabled' using errcode = 'P0001';
  end if;
  return new;
end;
$$;

drop trigger if exists on_auth_user_anonymous_upgrade on auth.users;
create trigger on_auth_user_anonymous_upgrade
  before update of is_anonymous on auth.users
  for each row execute function public.block_anonymous_upgrade();

-- Giữ profiles.email khớp auth.users.email (đổi email qua Auth).
create or replace function public.handle_user_email_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.profiles set email = new.email where id = new.id;
  return new;
end;
$$;

drop trigger if exists on_auth_user_email_changed on auth.users;
create trigger on_auth_user_email_changed
  after update of email on auth.users
  for each row
  when (old.email is distinct from new.email)
  execute function public.handle_user_email_change();

-- Không security definer: cần current_user thật để biết ai đang sửa.
-- anon / authenticated (qua API) chỉ đổi được display_name, last_seen_at của mình, trừ admin.
-- service_role (Edge Function), postgres (npm run db) đổi được mọi cột.
-- Không ai hạ / khoá / xoá được admin đang hoạt động cuối cùng.
create or replace function public.protect_profile_fields()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_last_admin boolean;
begin
  if tg_op = 'UPDATE' and current_user in ('anon', 'authenticated') and not public.is_admin() then
    if new.id is distinct from old.id
       or new.role is distinct from old.role
       or new.disabled is distinct from old.disabled
       or new.email is distinct from old.email then
      raise exception 'forbidden_profile_field' using errcode = '42501';
    end if;
  end if;

  if old.role = 'admin' and not old.disabled
     and (tg_op = 'DELETE' or new.role <> 'admin' or new.disabled) then
    -- Tuần tự hoá: hai lệnh hạ hai admin khác nhau chạy song song không được cùng lọt.
    perform pg_advisory_xact_lock(hashtext('studyvault.last_admin'));
    v_last_admin := not public.has_other_active_admin(old.id);
    if v_last_admin then
      raise exception 'last_admin' using errcode = 'P0001',
        hint = 'Phong admin khác trước khi hạ, khoá hoặc xoá admin này.';
    end if;
  end if;

  if tg_op = 'DELETE' then
    return old;
  end if;
  return new;
end;
$$;

create or replace function public.has_other_active_admin(p_user_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.profiles p
    where p.role = 'admin' and not p.disabled and p.id <> p_user_id
  );
$$;

-- Không cấp cho client: qua API không ai đổi được role / disabled / xoá profile (grant cột), nên
-- nhánh "admin cuối cùng" của protect_profile_fields chỉ chạy với service_role / postgres.
revoke all on function public.has_other_active_admin(uuid) from public, anon, authenticated;

drop trigger if exists profiles_protect_fields on public.profiles;
create trigger profiles_protect_fields
  before update or delete on public.profiles
  for each row execute function public.protect_profile_fields();

-- RLS ---------------------------------------------------------------------------------

alter table public.profiles enable row level security;
alter table public.site_settings enable row level security;
alter table public.invite_codes enable row level security;
alter table public.invite_redemptions enable row level security;

drop policy if exists profiles_select on public.profiles;
create policy profiles_select on public.profiles
  for select to authenticated
  using (id = (select auth.uid()) or (select public.is_admin()));

drop policy if exists profiles_update on public.profiles;
create policy profiles_update on public.profiles
  for update to authenticated
  using ((id = (select auth.uid()) and (select public.is_account())) or (select public.is_admin()))
  with check ((id = (select auth.uid()) and (select public.is_account()))
              or (select public.is_admin()));

drop policy if exists site_settings_select on public.site_settings;
create policy site_settings_select on public.site_settings
  for select to anon, authenticated
  using (true);

drop policy if exists site_settings_update on public.site_settings;
create policy site_settings_update on public.site_settings
  for update to authenticated
  using ((select public.is_admin()))
  with check ((select public.is_admin()));

drop policy if exists invite_codes_select on public.invite_codes;
create policy invite_codes_select on public.invite_codes
  for select to authenticated
  using ((select public.is_admin()));

drop policy if exists invite_redemptions_select on public.invite_redemptions;
create policy invite_redemptions_select on public.invite_redemptions
  for select to authenticated
  using ((select public.is_admin()));

-- Quyền bảng: tạo / xoá tài khoản chỉ qua Auth (trigger, Edge Function). Client chỉ sửa
-- display_name, last_seen_at (role / disabled do Edge Function admin-users đổi bằng service_role).
revoke all on table public.profiles from anon, authenticated;
grant select on table public.profiles to authenticated;
grant update (display_name, last_seen_at) on table public.profiles to authenticated;

revoke all on table public.site_settings from anon, authenticated;
grant select on table public.site_settings to anon, authenticated;
grant update (site_name, tagline, og_image_path, default_grant_ttl, signup_enabled)
  on table public.site_settings to authenticated;

revoke all on table public.invite_codes from anon, authenticated;
grant select on table public.invite_codes to authenticated;

revoke all on table public.invite_redemptions from anon, authenticated;
grant select on table public.invite_redemptions to authenticated;

-- RPC ---------------------------------------------------------------------------------

-- Báo sớm ở trang /signup. Không phải hàng rào (trigger mới là hàng rào); không lộ ghi chú
-- hay số lượt. Mã 12 ký tự base32 (60 bit) nên dò thử không khả thi.
create or replace function public.check_invite(p_code text)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_code text := regexp_replace(upper(coalesce(p_code, '')), '[^A-Z0-9]', '', 'g');
  v_invite public.invite_codes%rowtype;
begin
  if not coalesce((select s.signup_enabled from public.site_settings s where s.id), true) then
    return jsonb_build_object('valid', false, 'reason', 'signup_disabled');
  end if;
  select * into v_invite from public.invite_codes c where c.code = v_code;
  if not found then
    return jsonb_build_object('valid', false, 'reason', 'not_found');
  elsif v_invite.revoked_at is not null then
    return jsonb_build_object('valid', false, 'reason', 'revoked');
  elsif v_invite.expires_at is not null and v_invite.expires_at <= now() then
    return jsonb_build_object('valid', false, 'reason', 'expired');
  elsif v_invite.used_count >= v_invite.max_uses then
    return jsonb_build_object('valid', false, 'reason', 'used_up');
  end if;
  return jsonb_build_object('valid', true, 'reason', 'ok');
end;
$$;

create or replace function public.create_invite(
  p_note text default null,
  p_max_uses int default 1,
  p_expires_at timestamptz default (now() + interval '14 days'),
  p_role text default 'member'
)
returns text
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  c_alphabet constant text := 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';
  v_bytes bytea;
  v_code text;
begin
  if not public.is_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if p_role not in ('member', 'editor') then
    raise exception 'invalid_role' using errcode = '22023';
  end if;
  if p_expires_at is not null and p_expires_at <= now() then
    raise exception 'invalid_expiry' using errcode = '22023';
  end if;

  loop
    -- 256 chia hết cho 32 nên lấy byte % 32 không lệch phân bố.
    v_bytes := extensions.gen_random_bytes(12);
    v_code := '';
    for i in 0..11 loop
      v_code := v_code || substr(c_alphabet, (get_byte(v_bytes, i) % 32) + 1, 1);
    end loop;
    exit when not exists (select 1 from public.invite_codes c where c.code = v_code);
  end loop;

  insert into public.invite_codes (code, note, role, max_uses, expires_at, created_by)
  values (v_code, nullif(btrim(p_note), ''), p_role, coalesce(p_max_uses, 1), p_expires_at,
          auth.uid());
  return v_code;
end;
$$;

create or replace function public.revoke_invite(p_code text)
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
  update public.invite_codes set revoked_at = now()
  where code = p_code and revoked_at is null;
end;
$$;

-- Cập nhật last_seen_at tối đa một lần mỗi giờ (client gọi khi mở app).
create or replace function public.touch_last_seen()
returns void
language sql
volatile
security definer
set search_path = ''
as $$
  update public.profiles set last_seen_at = now()
  where id = auth.uid()
    and not public.jwt_is_anonymous()
    and (last_seen_at is null or last_seen_at < now() - interval '1 hour');
$$;

-- Hàm security definer mặc định ai cũng gọi được (grant cho public). Chỉ mở cái cần.
revoke all on function public.handle_new_user() from public, anon, authenticated;
revoke all on function public.handle_user_email_change() from public, anon, authenticated;
revoke all on function public.block_anonymous_upgrade() from public, anon, authenticated;
revoke all on function public.protect_profile_fields() from public, anon;
revoke all on function public.jwt_is_anonymous() from public;
grant execute on function public.jwt_is_anonymous() to anon, authenticated;
revoke all on function public.create_invite(text, int, timestamptz, text) from public, anon;
revoke all on function public.revoke_invite(text) from public, anon;
revoke all on function public.touch_last_seen() from public, anon;
grant execute on function public.create_invite(text, int, timestamptz, text) to authenticated;
grant execute on function public.revoke_invite(text) to authenticated;
grant execute on function public.touch_last_seen() to authenticated;
revoke all on function public.check_invite(text) from public;
grant execute on function public.check_invite(text) to anon, authenticated;
grant execute on function public.current_role_name() to anon, authenticated;
grant execute on function public.is_admin() to anon, authenticated;
grant execute on function public.is_account() to anon, authenticated;

-- Ghi sổ ------------------------------------------------------------------------------

insert into public.app_migrations (id) values ('002_accounts') on conflict (id) do nothing;

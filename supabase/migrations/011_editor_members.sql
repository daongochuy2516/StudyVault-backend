-- 011_editor_members.sql · Biên tập viên, không gian được mời, thành viên không gian (Phase 6: P6-01, P6-02)
--
-- Làm gì:     hàm quyền is_editor / can_manage_space; can_create_space / can_edit_space mở cho
--             biên tập viên (chủ không gian hoặc space_members.role = 'editor'); policy spaces /
--             items đọc thêm nhánh biên tập viên; space_grants đọc / xoá theo can_manage_space; trigger check_space_row chặn đổi
--             owner_id / sort_order / deleted_at và chặn biên tập viên cùng sửa đổi các cột truy
--             cập; set_space_password / publish_space chỉ người quản lý; RPC list_editable_spaces,
--             list_space_members, add_space_member, set_space_member_role, remove_space_member;
--             invite_codes.space_id + create_invite 5 tham số (p_space_id) + tự vào không gian
--             khi đăng ký bằng mã gắn không gian.
-- Chạy trước: 010_progress.
-- Chạy lại:   an toàn (create or replace, drop ... if exists, add column if not exists).
--
-- Đặc tả: docs/project/baseline/04-access-control.md §1, §2.1, §4, §8; 06-data-model.md §11; D-36.

-- Hàm quyền ----------------------------------------------------------------------------

-- Biên tập viên thật: profile role = 'editor', không bị khoá, không phải phiên ẩn danh.
create or replace function public.is_editor()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.profiles p
    where p.id = auth.uid() and p.role = 'editor' and not p.disabled
  ) and not public.jwt_is_anonymous();
$$;

create or replace function public.can_create_space()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select public.is_admin() or public.is_editor();
$$;

-- Sửa nội dung: admin, hoặc biên tập viên là chủ (owner_id) / được mời sửa (space_members 'editor').
-- Chữ ký giữ nguyên nên mọi policy và RPC từ 003 tự áp luật mới.
create or replace function public.can_edit_space(p_space_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select p_space_id is not null and (
    public.is_admin()
    or (public.is_editor() and exists (
          select 1 from public.spaces s
          where s.id = p_space_id
            and (s.owner_id = auth.uid()
                 or exists (select 1 from public.space_members m
                            where m.space_id = s.id and m.user_id = auth.uid()
                              and m.role = 'editor'))))
  );
$$;

-- Quản lý không gian (mức truy cập, mật khẩu, xuất bản, xoá, thành viên): admin hoặc biên tập
-- viên là chủ. Biên tập viên cùng sửa chỉ sửa nội dung.
create or replace function public.can_manage_space(p_space_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select p_space_id is not null and (
    public.is_admin()
    or (public.is_editor() and exists (
          select 1 from public.spaces s
          where s.id = p_space_id and s.owner_id = auth.uid()))
  );
$$;

-- Policy --------------------------------------------------------------------------------

-- Nhánh owner_id = auth.uid() cho INSERT … RETURNING: lúc kiểm dòng vừa chèn, hàm STABLE
-- can_edit_space chưa thấy dòng đó.
drop policy if exists spaces_select on public.spaces;
create policy spaces_select on public.spaces
  for select to anon, authenticated
  using (
    (select public.is_admin())
    or (status = 'published' and deleted_at is null and visibility <> 'private')
    or ((select public.is_editor())
        and (owner_id = (select auth.uid()) or public.can_edit_space(id)))
  );

drop policy if exists spaces_delete on public.spaces;
create policy spaces_delete on public.spaces
  for delete to authenticated
  using (public.can_manage_space(id));

-- Người quản lý không gian thấy và thu hồi được quyền mở khoá của không gian mình (DELETE có
-- WHERE cũng phải qua policy SELECT, nên mở cả hai).
drop policy if exists space_grants_select on public.space_grants;
create policy space_grants_select on public.space_grants
  for select to authenticated
  using (user_id = (select auth.uid()) or (select public.is_admin())
         or ((select public.is_editor()) and public.can_manage_space(space_id)));

drop policy if exists space_grants_delete on public.space_grants;
create policy space_grants_delete on public.space_grants
  for delete to authenticated
  using (user_id = (select auth.uid()) or (select public.is_admin())
         or ((select public.is_editor()) and public.can_manage_space(space_id)));

drop policy if exists items_select on public.items;
create policy items_select on public.items
  for select to anon, authenticated
  using (
    (select public.is_admin())
    or (status = 'published' and deleted_at is null and public.can_view_space(space_id))
    or ((select public.is_editor()) and public.can_edit_space(space_id))
  );

-- Trigger -----------------------------------------------------------------------------

-- Như 003 (grant_ttl mặc định, owner mặc định, password_required, published_at, cờ
-- password_version), thêm luật cho người gọi qua API không phải admin:
--   INSERT: id do server sinh; owner_id = người gọi; sort_order mặc định; deleted_at, published_at, password_version
--           về mặc định.
--   UPDATE: id, owner_id, sort_order đổi → forbidden_field; deleted_at chỉ đổi qua RPC thùng rác
--           (cờ studyvault.trash_rpc, Phase 6 W2); published_at client gửi lên bị bỏ qua;
--           không phải người quản lý mà đổi visibility / listed / status / members_skip_password /
--           grant_ttl → forbidden_field.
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

-- RPC: mật khẩu, xuất bản (chỉ người quản lý) -------------------------------------------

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

-- RPC: danh sách không gian sửa được -----------------------------------------------------

-- Trang quản trị: admin thấy mọi không gian, biên tập viên chỉ không gian mình sửa được (không
-- lẫn không gian công khai của người khác như khi đọc thẳng bảng spaces). p_include_trashed cho
-- thùng rác (Phase 6 W2). Security invoker: RLS của spaces vẫn áp.
create or replace function public.list_editable_spaces(p_include_trashed boolean default false)
returns setof public.spaces
language sql
stable
security invoker
set search_path = ''
as $$
  select s.*
  from public.spaces s
  where public.can_edit_space(s.id)
    and (coalesce(p_include_trashed, false) or s.deleted_at is null)
  order by s.sort_order, s.created_at desc;
$$;

-- RPC: thành viên không gian -------------------------------------------------------------

-- Người sửa được không gian xem danh sách: chủ (role 'owner', quyền ngầm định, không có dòng
-- space_members) rồi tới các dòng space_members. Email, account_role, disabled chỉ trả cho admin
-- (biên tập viên không dò được vai trò / trạng thái tài khoản của người khác).
create or replace function public.list_space_members(p_space_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_admin boolean := public.is_admin();
  v_owner uuid;
begin
  if not public.can_edit_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  select s.owner_id into v_owner from public.spaces s where s.id = p_space_id;

  return coalesce((
    select jsonb_agg(r.obj order by r.ord, r.created_at, r.display_name)
    from (
      select 0 as ord, p.created_at, p.display_name,
             jsonb_build_object('user_id', p.id, 'display_name', p.display_name,
                                'email', case when v_admin then p.email end,
                                'role', 'owner',
                                'account_role', case when v_admin then p.role end,
                                'disabled', case when v_admin then p.disabled end,
                                'created_at', null) as obj
      from public.profiles p
      where p.id = v_owner
      union all
      select 1, m.created_at, p.display_name,
             jsonb_build_object('user_id', p.id, 'display_name', p.display_name,
                                'email', case when v_admin then p.email end,
                                'role', m.role,
                                'account_role', case when v_admin then p.role end,
                                'disabled', case when v_admin then p.disabled end,
                                'created_at', m.created_at)
      from public.space_members m
      join public.profiles p on p.id = m.user_id
      where m.space_id = p_space_id and m.user_id is distinct from v_owner
    ) as r
  ), '[]'::jsonb);
end;
$$;

-- Thêm (hoặc đổi vai trò) theo email: khớp đúng lower(email) của tài khoản đang hoạt động.
-- Trả { status: added | updated | not_found | not_editor_account | is_owner, user_id? }.
-- Vai trò 'editor' cần tài khoản có vai trò editor hoặc admin.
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
  v_existed boolean;
begin
  if not public.can_manage_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  select s.owner_id into v_owner from public.spaces s where s.id = p_space_id;
  if not found then
    raise exception 'not_found' using errcode = 'P0002';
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

-- Gỡ thành viên: mất quyền ngay (tiến độ học giữ nguyên). Chủ không gian không gỡ được (quyền
-- của chủ là ngầm định theo owner_id).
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
  if exists (select 1 from public.spaces s where s.id = p_space_id and s.owner_id = p_user_id) then
    raise exception 'owner_implicit' using errcode = 'P0001';
  end if;
  delete from public.space_members where space_id = p_space_id and user_id = p_user_id;
  if not found then
    raise exception 'not_found' using errcode = 'P0002';
  end if;
end;
$$;

-- Mã mời gắn không gian ------------------------------------------------------------------

alter table public.invite_codes
  add column if not exists space_id uuid references public.spaces (id) on delete set null;

create index if not exists invite_codes_space_idx on public.invite_codes (space_id)
  where space_id is not null;

comment on column public.invite_codes.space_id is
  'Không gian người đăng ký bằng mã này tự được thêm vào (space_members, vai trò viewer).';

-- Bản 5 tham số giữ toàn bộ logic; mọi tham số đều bắt buộc (không default) để không mơ hồ với
-- bản 4 tham số của 002: lời gọi có tên của PostgREST chỉ khớp một bản (không PGRST203), lời
-- gọi cũ 4 tham số (có tên hoặc theo vị trí) vẫn vào bản 4 tham số, nay chuyển tiếp sang đây.
create or replace function public.create_invite(
  p_note text,
  p_max_uses int,
  p_expires_at timestamptz,
  p_role text,
  p_space_id uuid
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
  if p_space_id is not null then
    if not exists (select 1 from public.spaces s where s.id = p_space_id) then
      raise exception 'not_found' using errcode = 'P0002';
    end if;
    if not public.can_manage_space(p_space_id) then
      raise exception 'forbidden' using errcode = '42501';
    end if;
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

  insert into public.invite_codes (code, note, role, max_uses, expires_at, created_by, space_id)
  values (v_code, nullif(btrim(p_note), ''), p_role, coalesce(p_max_uses, 1), p_expires_at,
          auth.uid(), p_space_id);
  return v_code;
end;
$$;

-- Bản 4 tham số (002): giữ chữ ký và default, chuyển tiếp sang bản 5 tham số (không gắn không gian).
create or replace function public.create_invite(
  p_note text default null,
  p_max_uses int default 1,
  p_expires_at timestamptz default (now() + interval '14 days'),
  p_role text default 'member'
)
returns text
language sql
volatile
security definer
set search_path = ''
as $$
  select public.create_invite(p_note, p_max_uses, p_expires_at, p_role, null::uuid);
$$;

-- Đăng ký bằng mã gắn không gian → thêm vào space_members (viewer). handle_new_user không đổi.
create or replace function public.join_invite_space()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.space_members (space_id, user_id, role)
  select c.space_id, new.user_id, 'viewer'
  from public.invite_codes c
  where c.code = new.code and c.space_id is not null
  on conflict (space_id, user_id) do nothing;
  return null;
end;
$$;

drop trigger if exists invite_redemptions_join_space on public.invite_redemptions;
create trigger invite_redemptions_join_space
  after insert on public.invite_redemptions
  for each row execute function public.join_invite_space();

-- Quyền hàm ---------------------------------------------------------------------------

revoke all on function public.join_invite_space() from public, anon, authenticated;
revoke all on function public.create_invite(text, int, timestamptz, text, uuid) from public, anon;
revoke all on function public.create_invite(text, int, timestamptz, text) from public, anon;
revoke all on function public.list_editable_spaces(boolean) from public, anon;
revoke all on function public.list_space_members(uuid) from public, anon;
revoke all on function public.add_space_member(uuid, text, text) from public, anon;
revoke all on function public.set_space_member_role(uuid, uuid, text) from public, anon;
revoke all on function public.remove_space_member(uuid, uuid) from public, anon;
grant execute on function public.create_invite(text, int, timestamptz, text, uuid) to authenticated;
grant execute on function public.create_invite(text, int, timestamptz, text) to authenticated;
grant execute on function public.list_editable_spaces(boolean) to authenticated;
grant execute on function public.list_space_members(uuid) to authenticated;
grant execute on function public.add_space_member(uuid, text, text) to authenticated;
grant execute on function public.set_space_member_role(uuid, uuid, text) to authenticated;
grant execute on function public.remove_space_member(uuid, uuid) to authenticated;
grant execute on function public.is_editor() to anon, authenticated;
grant execute on function public.can_manage_space(uuid) to anon, authenticated;

-- PostgREST nạp lại schema (hàm mới, bản create_invite 5 tham số).
notify pgrst, 'reload schema';

-- Ghi sổ ------------------------------------------------------------------------------

insert into public.app_migrations (id) values ('011_editor_members') on conflict (id) do nothing;

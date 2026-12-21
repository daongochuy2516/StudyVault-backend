-- P1-42b, P1-41 (một phần): đăng ký bằng mã mời (D-18), hàm quyền, bảo vệ profiles.
-- Đặc tả: docs/project/baseline/04-access-control.md §1, §6; testing-strategy.md §2.4.
begin;

create extension if not exists pgtap with schema extensions;

select plan(60);

-- handle_new_user hoãn tới lúc commit; test chạy trong một transaction rồi rollback nên cho chạy ngay.
set constraints auth.on_auth_user_created immediate;

-- Trợ giúp ---------------------------------------------------------------------------

create schema tests;
grant usage on schema tests to anon, authenticated;

create function tests.new_user(
  p_email text, p_user jsonb default '{}', p_app jsonb default '{}', p_anon boolean default false
) returns uuid language plpgsql as $$
declare
  v uuid := gen_random_uuid();
begin
  insert into auth.users (id, instance_id, aud, role, email, raw_user_meta_data,
                          raw_app_meta_data, is_anonymous, created_at, updated_at)
  values (v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', p_email,
          p_user, p_app, p_anon, now(), now());
  return v;
end;
$$;

-- Đóng vai: null = khách (anon); còn lại = phiên authenticated, p_anon = phiên ẩn danh.
create function tests.act_as(p_uid uuid, p_anon boolean default false)
returns void language plpgsql as $$
begin
  if p_uid is null then
    perform set_config('request.jwt.claims', '{"role":"anon"}', true);
    execute 'set local role anon';
  else
    perform set_config('request.jwt.claims',
      json_build_object('sub', p_uid, 'role', 'authenticated', 'is_anonymous', p_anon)::text, true);
    execute 'set local role authenticated';
  end if;
end;
$$;

create function tests.affected(p_sql text) returns int language plpgsql as $$
declare
  n int;
begin
  execute p_sql;
  get diagnostics n = row_count;
  return n;
end;
$$;

grant execute on all functions in schema tests to anon, authenticated;

-- Dữ liệu: một admin (do admin-users tạo), các mã mời --------------------------------

create temp table ids (name text primary key, id uuid);
grant all on ids to anon, authenticated;

insert into ids values ('admin', tests.new_user('admin@test.local', '{}',
  '{"provisioned_by":"admin"}'));
update public.profiles set role = 'admin' where id = (select id from ids where name = 'admin');

insert into public.invite_codes (code, max_uses, expires_at, revoked_at, used_count, role) values
  ('AAAAAAAAAAAA', 5, now() + interval '1 day', null, 0, 'member'),
  ('BBBBBBBBBBBB', 1, now() - interval '1 minute', null, 0, 'member'),
  ('CCCCCCCCCCCC', 2, null, null, 2, 'member'),
  ('DDDDDDDDDDDD', 5, null, now(), 0, 'member'),
  ('EEEEEEEEEEEE', 1, null, null, 0, 'member'),
  ('FFFFFFFFFFFF', 3, null, null, 0, 'editor');

-- Đăng ký ----------------------------------------------------------------------------

select throws_ok($$ select tests.new_user('a@test.local') $$,
  'P0001', 'invite_required', 'Không có mã mời: huỷ đăng ký');
select throws_ok($$ select tests.new_user('b@test.local', '{"invite_code":"ZZZZZZZZZZZZ"}') $$,
  'P0001', 'invite_not_found', 'Mã sai: huỷ đăng ký');
select throws_ok($$ select tests.new_user('c@test.local', '{"invite_code":"BBBBBBBBBBBB"}') $$,
  'P0001', 'invite_expired', 'Mã hết hạn: huỷ đăng ký');
select throws_ok($$ select tests.new_user('d@test.local', '{"invite_code":"CCCCCCCCCCCC"}') $$,
  'P0001', 'invite_used_up', 'Mã hết lượt: huỷ đăng ký');
select throws_ok($$ select tests.new_user('e@test.local', '{"invite_code":"DDDDDDDDDDDD"}') $$,
  'P0001', 'invite_revoked', 'Mã đã thu hồi: huỷ đăng ký');
select is((select count(*)::int from public.profiles where email like '_@test.local'), 0,
  'Đăng ký hỏng không sinh profiles');

insert into ids values ('member', tests.new_user('member@test.local',
  '{"invite_code":"aaaa-aaaa-aaaa","display_name":"Bạn A","role":"admin"}'));
select is((select role from public.profiles where id = (select id from ids where name = 'member')),
  'member', 'Mã hợp lệ (gõ thường, có gạch) tạo profile member; role trong user_metadata bị bỏ qua');
select is((select display_name from public.profiles
           where id = (select id from ids where name = 'member')), 'Bạn A',
  'display_name lấy từ user_metadata');
select is((select used_count from public.invite_codes where code = 'AAAAAAAAAAAA'), 1,
  'used_count tăng đúng 1');
select is((select code from public.invite_redemptions
           where user_id = (select id from ids where name = 'member')), 'AAAAAAAAAAAA',
  'Ghi invite_redemptions');

select lives_ok($$ select tests.new_user('race1@test.local', '{"invite_code":"EEEEEEEEEEEE"}') $$,
  'Người đầu tiên lấy lượt cuối');
select throws_ok($$ select tests.new_user('race2@test.local', '{"invite_code":"EEEEEEEEEEEE"}') $$,
  'P0001', 'invite_used_up', 'Người thứ hai cùng mã 1 lượt bị từ chối');
select is((select used_count from public.invite_codes where code = 'EEEEEEEEEEEE'), 1,
  'used_count không vượt max_uses');

select lives_ok($$ select tests.new_user('editor@test.local', '{"invite_code":"FFFFFFFFFFFF"}') $$,
  'Mã mời editor');
select is((select role from public.profiles where email = 'editor@test.local'), 'editor',
  'Mã editor cho vai trò editor');

insert into ids values ('provisioned', tests.new_user('prov@test.local', '{}',
  '{"provisioned_by":"admin","initial_role":"admin"}'));
select is((select role from public.profiles where email = 'prov@test.local'), 'member',
  'Tài khoản admin-users tạo không cần mã; initial_role không thể là admin');

insert into ids values ('anon', tests.new_user(null, '{}', '{}', true));
select is((select count(*)::int from public.profiles
           where id = (select id from ids where name = 'anon')), 0,
  'Phiên ẩn danh không có profile');

update public.site_settings set signup_enabled = false;
select throws_ok($$ select tests.new_user('f@test.local', '{"invite_code":"AAAAAAAAAAAA"}') $$,
  'P0001', 'signup_disabled', 'signup_enabled = false: mã hợp lệ cũng bị từ chối');
select is(public.check_invite('AAAAAAAAAAAA') ->> 'reason', 'signup_disabled',
  'check_invite báo signup_disabled');
update public.site_settings set signup_enabled = true;

-- Cách GoTrue admin tạo user: INSERT (chưa có app_metadata) rồi UPDATE app_metadata, cùng
-- transaction. Trigger hoãn tới commit phải thấy provisioned_by.
set constraints auth.on_auth_user_created deferred;
insert into ids values ('gotrue_admin', tests.new_user('gotrue@test.local'));
update auth.users set raw_app_meta_data = raw_app_meta_data || '{"provisioned_by":"admin"}'
where email = 'gotrue@test.local';
set constraints auth.on_auth_user_created immediate;
select is((select role from public.profiles where email = 'gotrue@test.local'), 'member',
  'User do GoTrue admin tạo (app_metadata ghi sau INSERT) vẫn có profile');

-- Phiên ẩn danh không tự nâng cấp thành tài khoản được.
select throws_ok(format($$ update auth.users set is_anonymous = false, email = 'squat@test.local'
                           where id = %L $$, (select id from ids where name = 'anon')),
  'P0001', 'anonymous_upgrade_disabled', 'Phiên ẩn danh không gắn email thành tài khoản được');

-- check_invite -----------------------------------------------------------------------

select tests.act_as(null);
select is(public.check_invite('AAAAAAAAAAAA'), '{"valid": true, "reason": "ok"}'::jsonb,
  'check_invite: hợp lệ (khách gọi được)');
select is(public.check_invite('ZZZZZZZZZZZZ') ->> 'reason', 'not_found', 'check_invite: not_found');
select is(public.check_invite('BBBBBBBBBBBB') ->> 'reason', 'expired', 'check_invite: expired');
select is(public.check_invite('CCCCCCCCCCCC') ->> 'reason', 'used_up', 'check_invite: used_up');
select is(public.check_invite('DDDDDDDDDDDD') ->> 'reason', 'revoked', 'check_invite: revoked');
select throws_ok('select * from public.invite_codes', '42501', null,
  'Khách không đọc được invite_codes');
reset role;

-- Hàm quyền --------------------------------------------------------------------------

insert into ids values ('disabled', tests.new_user('disabled@test.local', '{}',
  '{"provisioned_by":"admin"}'));
update public.profiles set disabled = true where id = (select id from ids where name = 'disabled');

select tests.act_as(null);
select is(public.current_role_name(), 'visitor', 'Khách: visitor');
select is(public.is_account(), false, 'Khách: không phải tài khoản');
reset role;

select tests.act_as((select id from ids where name = 'anon'), true);
select is(public.current_role_name(), 'anonymous', 'Phiên ẩn danh: anonymous');
select is(public.is_account(), false, 'Phiên ẩn danh: không phải tài khoản');
reset role;

-- Giả claim is_anonymous = false cho phiên ẩn danh vẫn không thành tài khoản (không có profile).
select tests.act_as((select id from ids where name = 'anon'), false);
select is(public.is_account(), false, 'Ẩn danh giả claim: vẫn không phải tài khoản');
reset role;

select tests.act_as((select id from ids where name = 'member'));
select is(public.current_role_name(), 'member', 'Thành viên: member');
select is(public.is_account(), true, 'Thành viên: là tài khoản');
select is(public.is_admin(), false, 'Thành viên: không phải admin');
select is((select count(*)::int from public.invite_codes), 0, 'Thành viên không thấy mã mời');
select is((select count(*)::int from public.profiles), 1, 'Thành viên chỉ thấy profile của mình');
select throws_ok($$ select public.create_invite('x') $$, '42501', 'forbidden',
  'Thành viên không tạo được mã mời');
select throws_ok($$ select public.revoke_invite('AAAAAAAAAAAA') $$, '42501', 'forbidden',
  'Thành viên không thu hồi được mã mời');
select lives_ok($$ update public.profiles set display_name = 'Tên mới'
                   where id = auth.uid() $$, 'Thành viên đổi được tên hiển thị');
select throws_ok($$ update public.profiles set role = 'admin' where id = auth.uid() $$,
  '42501', null, 'Thành viên không tự phong admin');
select throws_ok($$ update public.profiles set disabled = false where id = auth.uid() $$,
  '42501', null, 'Thành viên không đổi được disabled');
select is(tests.affected(format($$ update public.profiles set display_name = 'Hack'
                                    where id = %L $$, (select id from ids where name = 'admin'))),
  0, 'Thành viên không sửa được profile người khác');
reset role;

select tests.act_as((select id from ids where name = 'disabled'));
select is(public.current_role_name(), 'anonymous', 'Tài khoản bị khoá: không còn quyền tài khoản');
select is(public.is_account(), false, 'Tài khoản bị khoá: is_account = false');
select is(tests.affected($$ update public.profiles set display_name = 'Vẫn sửa' where id = auth.uid() $$),
  0, 'Tài khoản bị khoá không sửa được profile (JWT còn hạn)');
select is((select count(*)::int from public.profiles), 1, 'Tài khoản bị khoá vẫn đọc được profile của mình');
reset role;

select ok(not has_function_privilege('authenticated', 'public.has_other_active_admin(uuid)', 'execute'),
  'Client không gọi được has_other_active_admin');
select ok(not has_function_privilege('anon', 'public.create_invite(text, int, timestamptz, text)', 'execute'),
  'Khách không gọi được create_invite');
select ok(not has_function_privilege('authenticated', 'public.handle_new_user()', 'execute'),
  'Client không gọi được handle_new_user');

select tests.act_as((select id from ids where name = 'admin'));
select is(public.is_admin(), true, 'Admin: is_admin');
select matches(public.create_invite('Lớp Triết K1', 3), '^[A-Z2-7]{12}$',
  'Admin tạo mã: 12 ký tự base32');
select ok((select expires_at between now() + interval '13 days' and now() + interval '15 days'
           from public.invite_codes where note = 'Lớp Triết K1'),
  'Mã mới mặc định hết hạn sau 14 ngày');
select throws_ok($$ select public.create_invite('x', 1, null, 'admin') $$, '22023', 'invalid_role',
  'Không tạo được mã mời vai trò admin');
select lives_ok($$ select public.revoke_invite('AAAAAAAAAAAA') $$, 'Admin thu hồi mã');
-- Bỏ mã của seed.sql: Playwright đăng ký bằng SEEDINVITE22 trên cùng DB local.
select is((select count(*)::int from public.invite_redemptions where code <> 'SEEDINVITE22'), 3,
  'Admin xem được ai đã dùng mã');
reset role;

-- Admin cuối cùng ----------------------------------------------------------------------

-- seed.sql có admin riêng: hạ xuống trong transaction của test để admin test là người cuối.
update public.profiles set role = 'member'
where role = 'admin' and id <> (select id from ids where name = 'admin');

select throws_ok(format($$ update public.profiles set role = 'member' where id = %L $$,
                        (select id from ids where name = 'admin')),
  'P0001', 'last_admin', 'Không hạ được admin cuối cùng (kể cả service / SQL)');
select throws_ok(format($$ delete from auth.users where id = %L $$,
                        (select id from ids where name = 'admin')),
  'P0001', 'last_admin', 'Không xoá được admin cuối cùng');
update public.profiles set role = 'admin' where email = 'prov@test.local';
select lives_ok(format($$ update public.profiles set role = 'member' where id = %L $$,
                       (select id from ids where name = 'admin')),
  'Có admin khác thì hạ được');

-- Đồng bộ email ------------------------------------------------------------------------

update auth.users set email = 'member2@test.local'
where id = (select id from ids where name = 'member');
select is((select email from public.profiles where id = (select id from ids where name = 'member')),
  'member2@test.local', 'Đổi email ở Auth thì profiles.email đổi theo');

select * from finish();
rollback;

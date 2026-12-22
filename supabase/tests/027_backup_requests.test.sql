-- 027_backup_requests: nút "Sao lưu lên R2" (P6-34, D-59).
-- Đặc tả: supabase/migrations/027_backup_requests.sql; docs/project/plan/deployment-and-ops.md §5.
begin;

create extension if not exists pgtap with schema extensions;

select * from no_plan();

set constraints auth.on_auth_user_created immediate;

create schema tests;
grant usage on schema tests to anon, authenticated;

create function tests.new_user(p_email text) returns uuid language plpgsql as $$
declare
  v uuid := gen_random_uuid();
begin
  insert into auth.users (id, instance_id, aud, role, email, raw_app_meta_data, raw_user_meta_data,
                          is_anonymous, created_at, updated_at)
  values (v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', p_email,
          '{"provisioned_by":"admin"}'::jsonb, '{}'::jsonb, false, now(), now());
  return v;
end;
$$;

create table tests.who (name text primary key, id uuid);
insert into tests.who values
  ('visitor', null),
  ('member', tests.new_user('bk-member@test.local')),
  ('editor', tests.new_user('bk-editor@test.local')),
  ('admin', tests.new_user('bk-admin@test.local'));
update public.profiles set role = 'editor' where email = 'bk-editor@test.local';
update public.profiles set role = 'admin' where email = 'bk-admin@test.local';
grant select on tests.who to anon, authenticated;

create function tests.login(p_name text) returns void language plpgsql as $$
declare
  v uuid := (select id from tests.who where name = p_name);
begin
  if v is null then
    perform set_config('request.jwt.claims', '{"role":"anon"}', true);
    execute 'set local role anon';
  else
    perform set_config('request.jwt.claims',
      json_build_object('sub', v, 'role', 'authenticated', 'is_anonymous', false)::text, true);
    execute 'set local role authenticated';
  end if;
end;
$$;

create function tests.errd(p_sql text) returns text language plpgsql as $$
declare
  v_msg text;
  v_detail text;
begin
  execute p_sql;
  return 'ok';
exception when others then
  get stacked diagnostics v_msg = message_text, v_detail = pg_exception_detail;
  return v_msg || '|' || coalesce(v_detail, '');
end;
$$;

create table tests.res (name text primary key, val jsonb);
grant select, insert on tests.res to authenticated;

create function tests.keep(p_name text, p_sql text) returns text language plpgsql as $$
declare
  v jsonb;
begin
  execute p_sql into v;
  insert into tests.res values (p_name, v);
  return 'ok';
exception when others then
  return sqlerrm;
end;
$$;

grant execute on all functions in schema tests to anon, authenticated;

-- Bảng đóng với client ---------------------------------------------------------------------

select ok(
  (select relrowsecurity from pg_class where oid = 'public.backup_requests'::regclass),
  'backup_requests bật RLS'
);
select ok(
  not has_table_privilege('authenticated', 'public.backup_requests', 'select')
    and not has_table_privilege('anon', 'public.backup_requests', 'select')
    and not has_table_privilege('authenticated', 'public.backup_requests', 'insert'),
  'client không đọc / ghi thẳng backup_requests'
);
select ok(
  not has_function_privilege('authenticated', 'public.backup_claim()', 'execute')
    and not has_function_privilege('anon', 'public.backup_claim()', 'execute')
    and not has_function_privilege('authenticated',
      'public.backup_finish(bigint, boolean, text, bigint, text)', 'execute'),
  'backup_claim / backup_finish không cấp cho client'
);

-- Chỉ admin -------------------------------------------------------------------------------

select tests.login('visitor');
select is(tests.errd('select public.request_backup()'), 'permission denied for function request_backup|',
  'khách: không gọi được request_backup');
select tests.login('member');
select is(tests.errd('select public.request_backup()'), 'forbidden|', 'member: forbidden');
select is(tests.errd('select public.list_backups()'), 'forbidden|', 'member: list_backups forbidden');
select tests.login('editor');
select is(tests.errd('select public.request_backup()'), 'forbidden|', 'editor: forbidden');

-- Admin tạo yêu cầu; bấm lại khi còn chờ trả đúng yêu cầu cũ --------------------------------

select tests.login('admin');
select is(tests.keep('r1', 'select public.request_backup()'), 'ok', 'admin: tạo yêu cầu');
select is(tests.keep('r2', 'select public.request_backup()'), 'ok', 'admin: bấm lại');
select is((select val ->> 'status' from tests.res where name = 'r1'), 'pending', 'yêu cầu mới ở trạng thái pending');
select is((select val ->> 'requested_by_name' from tests.res where name = 'r1'),
  (select display_name from public.profiles where email = 'bk-admin@test.local'), 'kèm tên người bấm');
select is((select val ->> 'id' from tests.res where name = 'r2'),
  (select val ->> 'id' from tests.res where name = 'r1'), 'bấm lại khi còn chờ: cùng một yêu cầu');
select is(jsonb_array_length(public.list_backups()), 1, 'list_backups: một yêu cầu');
reset role;

-- Máy chủ nhận và xong ---------------------------------------------------------------------

select is(public.backup_claim(), (select (val ->> 'id')::bigint from tests.res where name = 'r1'),
  'backup_claim nhận yêu cầu chờ');
select is(public.backup_claim(), null, 'không còn yêu cầu chờ: null');
select is((select status from public.backup_requests), 'running', 'đang chạy');

select tests.login('admin');
select is(tests.keep('r3', 'select public.request_backup()'), 'ok', 'bấm khi đang chạy');
select is((select val ->> 'status' from tests.res where name = 'r3'), 'running', 'trả yêu cầu đang chạy');
reset role;

select lives_ok($$ select public.backup_finish(
  (select id from public.backup_requests), true,
  'studyvault/backups/studyvault-20261222-150000.tar.enc', 12345, null) $$, 'backup_finish ok');
select is((select status || ' ' || object_key || ' ' || size_bytes from public.backup_requests),
  'done studyvault/backups/studyvault-20261222-150000.tar.enc 12345', 'xong: lưu key và cỡ');
select throws_ok($$ update public.backup_requests set object_key = 'ugc-backups/x' $$, '23514', null,
  'object_key ngoài studyvault/backups/ bị từ chối');

-- 5 phút một lần ----------------------------------------------------------------------------

select tests.login('admin');
select matches(tests.errd('select public.request_backup()'), '^rate_limited\|[0-9]+$',
  'vừa xong dưới 5 phút: rate_limited kèm số giây');
reset role;

update public.backup_requests set requested_at = now() - interval '6 minutes';
select tests.login('admin');
select is(tests.keep('r4', 'select public.request_backup()'), 'ok', 'sau 5 phút: tạo được');
reset role;

-- Hỏng giữa chừng: quá 30 phút → timeout; backup_finish lỗi --------------------------------

select ok(public.backup_claim() is not null, 'nhận r4');
update public.backup_requests set started_at = now() - interval '31 minutes' where status = 'running';
select is(public.backup_claim(), null, 'chạy quá 30 phút: không có gì mới để nhận');
select is((select error from public.backup_requests where id = (select (val ->> 'id')::bigint from tests.res where name = 'r4')),
  'timeout', 'đánh dấu failed timeout');

update public.backup_requests set requested_at = now() - interval '6 minutes';
select tests.login('admin');
select is(tests.keep('r5', 'select public.request_backup()'), 'ok', 'tạo r5');
reset role;
select ok(public.backup_claim() is not null, 'nhận r5');
select lives_ok($$ select public.backup_finish(
  (select id from public.backup_requests where status = 'running'), false, null, null, 'upload 403') $$,
  'backup_finish lỗi');
select is((select status || ' ' || error from public.backup_requests
  where id = (select (val ->> 'id')::bigint from tests.res where name = 'r5')),
  'failed upload 403', 'lỗi: failed kèm thông báo');

select tests.login('admin');
select is(jsonb_array_length(public.list_backups(2)), 2, 'list_backups(2): hai dòng');
select is(public.list_backups() -> 0 ->> 'id', (select val ->> 'id' from tests.res where name = 'r5'),
  'mới nhất trước');
reset role;

select * from finish();
rollback;

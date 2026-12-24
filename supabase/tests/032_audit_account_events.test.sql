-- 032_audit_account_events (D-71): dòng nhật ký khi admin xác nhận email / đặt lại mật khẩu.
begin;

create extension if not exists pgtap with schema extensions;

select * from no_plan();

-- handle_new_user hoãn tới lúc commit; test rollback nên cho chạy ngay.
set constraints auth.on_auth_user_created immediate;

create temp table who (name text primary key, id uuid not null default gen_random_uuid());
insert into who (name) values ('admin'), ('member');
insert into auth.users (id, instance_id, aud, role, email, raw_app_meta_data, raw_user_meta_data,
                        is_anonymous, created_at, updated_at)
select w.id, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
       'ae-' || w.name || '@test.local', '{"provisioned_by":"admin"}'::jsonb,
       jsonb_build_object('display_name', 'AE ' || w.name), false, now(), now()
from who w;
update public.profiles set role = 'admin' where id = (select id from who where name = 'admin');
grant select on who to anon, authenticated, service_role;

create temp table mark as select coalesce(max(id), 0) as v from public.audit_logs;

-- Quyền: chỉ service_role.
select ok(not has_function_privilege('anon', 'public.audit_account_event(uuid, text)', 'execute')
          and not has_function_privilege('authenticated', 'public.audit_account_event(uuid, text)', 'execute'),
  'Client không gọi được audit_account_event');
select ok(has_function_privilege('service_role', 'public.audit_account_event(uuid, text)', 'execute'),
  'service_role (Edge Function admin-users) gọi được');

-- Như Edge Function gọi: claim service_role + header x-sv-actor là admin.
select set_config('request.jwt.claims', '{"role":"service_role"}', true);
select set_config('request.headers',
  json_build_object('x-sv-actor', (select id from who where name = 'admin'))::text, true);
set local role service_role;
select ok(public.audit_account_event((select id from who where name = 'member'), 'confirm_email'),
  'Ghi được dòng xác nhận email');
select ok(public.audit_account_event((select id from who where name = 'member'), 'password_reset'),
  'Ghi được dòng đặt lại mật khẩu');
select ok(not public.audit_account_event(gen_random_uuid(), 'confirm_email'),
  'Không có tài khoản: không ghi');
select throws_ok(
  format('select public.audit_account_event(%L, %L)', (select id from who where name = 'member'), 'delete'),
  '22023', 'invalid_event', 'Loại sự kiện lạ bị từ chối');
reset role;

select results_eq(
  $$select action, entity, entity_id, entity_label, actor_id, actor_role, diff
    from public.audit_logs where id > (select v from mark) order by id$$,
  $$select x.action, 'profiles', m.id::text, 'AE member', a.id, 'admin', x.diff
    from (values
      (1, 'update', '{"old": {"email_confirmed": false}, "new": {"email_confirmed": true}}'::jsonb),
      (2, 'password_change', '{}'::jsonb)) as x (n, action, diff)
    cross join (select id from who where name = 'member') m
    cross join (select id from who where name = 'admin') a
    order by x.n$$,
  'Đúng hai dòng, mang tên admin đang thao tác, không có mật khẩu');

-- Header trỏ tới người không phải admin: không nhận người đó làm người thao tác.
update mark set v = (select max(id) from public.audit_logs);
select set_config('request.headers',
  json_build_object('x-sv-actor', (select id from who where name = 'member'))::text, true);
set local role service_role;
select ok(public.audit_account_event((select id from who where name = 'member'), 'password_reset'),
  'Header không phải admin: vẫn ghi');
reset role;
select results_eq(
  $$select actor_id, actor_role from public.audit_logs where id > (select v from mark)$$,
  $$values (null::uuid, 'system')$$, '… nhưng người làm là hệ thống');

select ok(exists (select 1 from public.app_migrations where id = '032_audit_account_events'), 'Đã ghi sổ 032');

select * from finish();
rollback;

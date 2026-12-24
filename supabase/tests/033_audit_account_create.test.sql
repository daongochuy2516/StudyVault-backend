-- 033_audit_account_create (D-71): dòng nhật ký khi admin tạo tài khoản / mời qua email.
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
       'ac-' || w.name || '@test.local', '{"provisioned_by":"admin"}'::jsonb,
       jsonb_build_object('display_name', 'AC ' || w.name), false, now(), now()
from who w;
update public.profiles set role = 'admin' where id = (select id from who where name = 'admin');
grant select on who to anon, authenticated, service_role;

create temp table mark as select coalesce(max(id), 0) as v from public.audit_logs;

select ok(not has_function_privilege('anon', 'public.audit_account_event(uuid, text)', 'execute')
          and not has_function_privilege('authenticated', 'public.audit_account_event(uuid, text)', 'execute'),
  'Client vẫn không gọi được audit_account_event');

select set_config('request.jwt.claims', '{"role":"service_role"}', true);
select set_config('request.headers',
  json_build_object('x-sv-actor', (select id from who where name = 'admin'))::text, true);
set local role service_role;
select ok(public.audit_account_event((select id from who where name = 'member'), 'create'), 'Ghi được dòng tạo');
select ok(public.audit_account_event((select id from who where name = 'member'), 'invite'), 'Ghi được dòng mời');
reset role;

select results_eq(
  $$select action, entity, entity_id, entity_label, actor_id, actor_role, diff
    from public.audit_logs where id > (select v from mark) order by id$$,
  $$select 'insert', 'profiles', m.id::text, 'AC member', a.id, 'admin',
           jsonb_build_object('new', jsonb_build_object('display_name', 'AC member', 'role', 'member', 'via', x.via))
    from (values (1, 'admin_create'), (2, 'email_invite')) as x (n, via)
    cross join (select id from who where name = 'member') m
    cross join (select id from who where name = 'admin') a
    order by x.n$$,
  'Hai dòng insert mang tên admin, có cách tạo, không có email');

select ok(exists (select 1 from public.app_migrations where id = '033_audit_account_create'), 'Đã ghi sổ 033');

select * from finish();
rollback;

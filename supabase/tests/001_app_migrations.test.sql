-- app_migrations chỉ đọc được bằng role postgres (npm run db, SQL Editor), client thì không.
begin;

create extension if not exists pgtap with schema extensions;

select plan(3);

set local role anon;
select throws_ok(
  'select * from public.app_migrations',
  '42501',
  null,
  'anon không đọc được app_migrations'
);
reset role;

set local role authenticated;
select throws_ok(
  'select * from public.app_migrations',
  '42501',
  null,
  'authenticated không đọc được app_migrations'
);
select throws_ok(
  $$ insert into public.app_migrations (id) values ('999_fake') $$,
  '42501',
  null,
  'authenticated không ghi được app_migrations'
);
reset role;

select * from finish();
rollback;

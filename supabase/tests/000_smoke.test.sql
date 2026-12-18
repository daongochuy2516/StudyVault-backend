-- Kiểm tra nền: 001 đã chạy, và các luật áp cho MỌI bảng / hàm / view trong schema public.
-- Các kiểm tra "mọi bảng bật RLS", "mọi hàm security definer có search_path", "mọi view là
-- security_invoker" sẽ tự áp cho bảng mới ở các phase sau.
begin;

create extension if not exists pgtap with schema extensions;

select plan(7);

select has_extension('pgcrypto', 'Có pgcrypto');
select has_extension('pg_cron', 'Có pg_cron');
select has_table('public', 'app_migrations', 'Có bảng app_migrations');

select ok(
  exists (select 1 from public.app_migrations where id = '001_init'),
  '001_init đã ghi sổ'
);

select is_empty(
  $$
    select c.relname
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public'
      and c.relkind in ('r', 'p')
      and not c.relrowsecurity
  $$,
  'Mọi bảng public bật RLS'
);

select is_empty(
  $$
    select p.proname
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.prosecdef
      and not exists (
        select 1 from unnest(coalesce(p.proconfig, '{}')) as cfg where cfg like 'search_path=%'
      )
  $$,
  'Mọi hàm security definer trong public đặt search_path'
);

select is_empty(
  $$
    select c.relname
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public'
      and c.relkind = 'v'
      and not coalesce(
        'security_invoker=true' = any (c.reloptions) or 'security_invoker=on' = any (c.reloptions),
        false
      )
  $$,
  'Mọi view public là security_invoker'
);

select * from finish();
rollback;

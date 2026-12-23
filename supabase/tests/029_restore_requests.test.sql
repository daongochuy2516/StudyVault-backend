-- 029_restore_requests: khôi phục từ R2 xác nhận bằng OTP (P6-35, D-67).
-- Đặc tả: supabase/migrations/029_restore_requests.sql; docs/project/plan/deployment-and-ops.md §5.1.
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
  ('member', tests.new_user('rs-member@test.local')),
  ('editor', tests.new_user('rs-editor@test.local')),
  ('admin', tests.new_user('rs-admin@test.local')),
  ('admin2', tests.new_user('rs-admin2@test.local'));
update public.profiles set role = 'editor' where email = 'rs-editor@test.local';
update public.profiles set role = 'admin' where email in ('rs-admin@test.local', 'rs-admin2@test.local');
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

grant execute on all functions in schema tests to anon, authenticated;

create function tests.uid(p_name text) returns uuid language sql as $$
  select id from tests.who where name = p_name;
$$;
create function tests.mk(p_name text, p_hash text default repeat('a', 64)) returns jsonb language sql as $$
  select public.restore_code_create(tests.uid(p_name), 'RS-' || p_name || '@test.local',
    'studyvault/backups/studyvault-20261223-051301.tar.enc', 1351712, p_hash);
$$;
create function tests.last() returns public.restore_requests language sql as $$
  select * from public.restore_requests order by id desc limit 1;
$$;
create function tests.confirm(p_name text, p_hash text default repeat('a', 64)) returns text language sql as $$
  select concat_ws(' ', r ->> 'ok', r ->> 'error', r ->> 'attempts_left')
  from public.restore_code_confirm((select id from tests.last()), tests.uid(p_name),
    'rs-' || p_name || '@test.local', p_hash) r;
$$;
-- Lùi thời gian để khỏi vướng giới hạn 60 giây / 5 mã mỗi giờ.
create function tests.age(p interval) returns void language sql as $$
  update public.restore_requests set requested_at = requested_at - p;
$$;

-- Đóng với client ---------------------------------------------------------------------------

select ok((select relrowsecurity from pg_class where oid = 'public.restore_requests'::regclass),
  'restore_requests bật RLS');
select is(
  (select count(*)::int from unnest(array['anon', 'authenticated', 'service_role']) r,
     unnest(array['select', 'insert', 'update', 'delete']) p
   where has_table_privilege(r, 'public.restore_requests', p)), 0,
  'không vai trò nào của API đọc / ghi thẳng bảng');
select is(
  (select count(*)::int from pg_proc p, unnest(array['anon', 'authenticated']) r
   where p.pronamespace = 'public'::regnamespace and p.proname like 'restore\_%'
     and p.proname not in ('restore_space', 'restore_item')
     and has_function_privilege(r, p.oid, 'execute')), 0,
  'client (kể cả admin trên web) không gọi được hàm khôi phục nào');
select is(
  (select string_agg(p.proname, ' ' order by p.proname) from pg_proc p
   where p.pronamespace = 'public'::regnamespace and p.proname like 'restore\_%'
     and p.proname not in ('restore_space', 'restore_item')
     and has_function_privilege('service_role', p.oid, 'execute')),
  'restore_code_cancel restore_code_confirm restore_code_create restore_list',
  'service_role chỉ có bốn hàm của Edge Function');

-- Tạo mã --------------------------------------------------------------------------------------

select is(tests.errd($$ select tests.mk('editor') $$), 'forbidden|', 'không phải admin: forbidden');
select is(tests.errd($$ select tests.mk('admin') $$), 'ok', 'admin: tạo mã');
select is((select admin_email || ' ' || status from tests.last()), 'rs-admin@test.local code_sent',
  'email chữ thường, chờ mã');
select matches(tests.errd($$ select tests.mk('admin2') $$), '^rate_limited\|[0-9]+$',
  'dưới 60 giây (kể cả admin khác): rate_limited');
select is(tests.errd($$ select public.restore_code_create(tests.uid('admin'), 'a@b.c', 'ugc-backups/x', 1, repeat('a', 64)) $$)
  like 'rate_limited%', true, 'khoá lạ cũng không vượt được giới hạn');
select throws_ok($$ update public.restore_requests set object_key = 'ugc-backups/x' $$, '23514', null,
  'object_key ngoài studyvault/backups/ bị từ chối');

-- Nhập mã -------------------------------------------------------------------------------------

select is(tests.confirm('admin2'), 'false code_expired', 'admin khác không dùng được mã của người này');
select is((select count(*)::int from public.restore_claim()), 0, 'chưa xác nhận: máy chủ không nhận gì');
select is(tests.confirm('admin', repeat('b', 64)), 'false code_wrong 4', 'mã sai: còn 4 lần');
select is(tests.confirm('admin'), 'true', 'đúng mã');
select is((select status from tests.last()), 'pending', 'chuyển sang chờ máy chủ');
select is((select code_hash from tests.last()), null, 'mã bị xoá');
select is(tests.confirm('admin'), 'false code_expired', 'mã dùng một lần');
select tests.age('2 minutes');
select is(tests.errd($$ select tests.mk('admin') $$), 'restore_in_progress|', 'đang có lần khôi phục mở');

select is((select admin_email from public.restore_claim()), 'rs-admin@test.local', 'máy chủ nhận');
select is((select count(*)::int from public.restore_claim()), 0, 'không nhận hai lần');
select lives_ok($$ select public.restore_finish((select id from tests.last()), false, null, 'R2 trả HTTP 404') $$, 'ghi lỗi');
select is((select status || ' ' || error from tests.last()), 'failed R2 trả HTTP 404', 'lưu lỗi');

-- Sai quá 5 lần, mã hết hạn, mã mới thay mã cũ ----------------------------------------------------

select lives_ok($$ select tests.mk('admin') $$, 'mã thứ hai');
select tests.confirm('admin', repeat('b', 64)) from generate_series(1, 4);
select is(tests.confirm('admin', repeat('b', 64)), 'false code_expired', 'sai lần 5: huỷ mã');
select is(tests.confirm('admin'), 'false code_expired', 'mã đúng cũng không dùng được nữa');

select tests.age('2 minutes');
select lives_ok($$ select tests.mk('admin') $$, 'mã thứ ba');
update public.restore_requests set code_expires_at = now() where status = 'code_sent';
select is(tests.confirm('admin'), 'false code_expired', 'quá 10 phút: hết hạn');

select tests.age('2 minutes');
select lives_ok($$ select tests.mk('admin') $$, 'mã thứ tư');
select public.restore_code_cancel((select id from tests.last()));
select lives_ok($$ select tests.mk('admin') $$, 'thư hỏng: gửi lại ngay được');
select tests.age('2 minutes');
select matches(tests.errd($$ select tests.mk('admin') $$), '^rate_limited\|[0-9]+$', 'quá 5 mã một giờ');

-- Người yêu cầu bị khoá, máy chủ không nhận ----------------------------------------------------

select is(tests.confirm('admin'), 'true', 'xác nhận');
update public.profiles set disabled = true where id = tests.uid('admin');
select is((select count(*)::int from public.restore_claim()), 0, 'bị khoá sau khi nhập mã: không chạy');
select is((select error from tests.last()), 'forbidden', 'ghi lý do');
update public.profiles set disabled = false where id = tests.uid('admin');

select tests.age('2 hours');
select lives_ok($$ select tests.mk('admin') $$, 'mã mới');
select is(tests.confirm('admin'), 'true', 'xác nhận');
update public.restore_requests set confirmed_at = now() - interval '16 minutes' where status = 'pending';
select is((select count(*)::int from public.restore_claim()), 0, 'để quá 15 phút: không khôi phục bất ngờ');
select is((select error from tests.last()), 'not_picked_up', 'ghi lý do');

-- Ghi vào database vừa khôi phục -------------------------------------------------------------------

select tests.age('2 hours');
select lives_ok($$ select tests.mk('admin') $$, 'dòng còn mở trong bản chụp');
select lives_ok($$ select public.restore_log('RS-admin@test.local',
  'studyvault/backups/studyvault-20261223-051301.tar.enc', 10, 'db-20261223-100000.dump') $$, 'restore_log');
select is((select count(*)::int from public.restore_requests where status in ('code_sent', 'pending', 'running')),
  0, 'không còn dòng mở');
select is((select status || ' ' || safety_backup || ' ' || (requested_by = tests.uid('admin'))::text from tests.last()),
  'done db-20261223-100000.dump true', 'thêm dòng xong');
select is(public.restore_list(1) -> 0 ->> 'status', 'done', 'restore_list mới nhất trước');

select * from finish();
rollback;

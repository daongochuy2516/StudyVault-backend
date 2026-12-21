-- P6-03 nhật ký thao tác (audit_logs), D-43.
-- Đặc tả: docs/project/baseline/06-data-model.md §7; 10-security-and-privacy.md §4.
begin;

create extension if not exists pgtap with schema extensions;

select * from no_plan();

-- handle_new_user hoãn tới lúc commit; test rollback nên cho chạy ngay.
set constraints auth.on_auth_user_created immediate;

-- Trợ giúp ---------------------------------------------------------------------------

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
  ('member', tests.new_user('au-member@test.local')),
  ('owner', tests.new_user('au-owner@test.local')),
  ('coeditor', tests.new_user('au-coeditor@test.local')),
  ('other', tests.new_user('au-other@test.local')),
  ('admin', tests.new_user('au-admin@test.local')),
  ('guest', gen_random_uuid());
update public.profiles set role = 'editor'
where email in ('au-owner@test.local', 'au-coeditor@test.local', 'au-other@test.local');
update public.profiles set role = 'admin' where email = 'au-admin@test.local';
grant select on tests.who to anon, authenticated;

create function tests.uid(p_name text) returns uuid language sql stable as $$
  select id from tests.who where name = p_name;
$$;

create function tests.claims(p_name text) returns text language sql stable as $$
  select case
    when p_name = 'visitor' then '{"role":"anon"}'
    when p_name = 'guest' then json_build_object('sub', tests.uid('guest'), 'role', 'authenticated',
                                                 'is_anonymous', true)::text
    else json_build_object('sub', tests.uid(p_name), 'role', 'authenticated',
                           'is_anonymous', false)::text
  end;
$$;

-- Đăng nhập thật (đổi role): dùng để kiểm RLS / quyền bảng.
create function tests.login(p_name text) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims', tests.claims(p_name), true);
  if p_name = 'visitor' then
    execute 'set local role anon';
  else
    execute 'set local role authenticated';
  end if;
end;
$$;

-- Chỉ đặt danh tính (giữ role postgres): người thực hiện thao tác trong nhật ký.
create function tests.as_user(p_name text) returns void language sql as $$
  select set_config('request.jwt.claims', case when p_name is null then '' else tests.claims(p_name) end, true);
$$;

create function tests.err(p_sql text) returns text language plpgsql as $$
begin
  execute p_sql;
  return 'ok';
exception when others then
  return sqlerrm;
end;
$$;

create function tests.n(p_sql text) returns text language plpgsql as $$
declare
  v int;
begin
  execute p_sql;
  get diagnostics v = row_count;
  return v::text;
exception when others then
  return sqlerrm;
end;
$$;

-- Mốc: chỉ xét dòng nhật ký ghi sau lần đánh dấu gần nhất.
create table tests.mark_t (k int primary key, v bigint not null);
create function tests.mark() returns void language sql security definer as $$
  insert into tests.mark_t values (1, coalesce((select max(id) from public.audit_logs), 0))
  on conflict (k) do update set v = excluded.v;
$$;

create function tests.fresh() returns setof public.audit_logs language sql stable security definer as $$
  select * from public.audit_logs where id > (select v from tests.mark_t where k = 1) order by id;
$$;

create function tests.fresh_n() returns int language sql stable security definer as $$
  select count(*)::int from tests.fresh();
$$;

create function tests.one(p_entity text) returns public.audit_logs
language sql stable security definer as $$
  select * from tests.fresh() f where f.entity = p_entity order by f.id desc limit 1;
$$;

create table tests.id (name text primary key, id uuid not null default gen_random_uuid());
insert into tests.id (name)
select unnest(array['A', 'B', 'qa', 'la', 'lk', 'lb', 'sa', 'xa', 'lk2', 'G']);
grant select on tests.id to anon, authenticated;

create function tests.id(p_name text) returns uuid language sql stable as $$
  select id from tests.id where name = p_name;
$$;

create function tests.iq(p_n int) returns jsonb language sql immutable as $$
  select jsonb_build_object('number', p_n, 'type', 'single', 'stem_md', 'Câu ' || p_n,
    'options', '[{"id":"a","md":"A"},{"id":"b","md":"B"}]'::jsonb, 'answer', 'a',
    'explanation_md', null, 'lock_options', false, 'tags', '[]'::jsonb, 'difficulty', null,
    'source_ref', null, 'flags', '[]'::jsonb);
$$;

grant execute on all functions in schema tests to anon, authenticated;
grant select on all tables in schema tests to anon, authenticated;

-- Dữ liệu (role postgres, không danh tính → actor system) ----------------------------------

select tests.as_user(null);

insert into public.spaces (id, slug, title, visibility, status, owner_id) values
  (tests.id('A'), 'au-a', 'Không gian A', 'public', 'published', tests.uid('owner')),
  (tests.id('B'), 'au-b', 'Không gian B', 'public', 'published', tests.uid('other'));
insert into public.space_members (space_id, user_id, role)
values (tests.id('A'), tests.uid('coeditor'), 'editor');
insert into public.items (id, space_id, type, slug, title, status, sort_order) values
  (tests.id('qa'), tests.id('A'), 'quiz', 'qa', 'Quiz A', 'published', 10),
  (tests.id('la'), tests.id('A'), 'lesson', 'la', 'Bài A', 'published', 20),
  (tests.id('lk'), tests.id('A'), 'link', 'lk', 'Link A', 'draft', 30),
  (tests.id('lb'), tests.id('B'), 'link', 'lb', 'Link B', 'published', 10);
insert into public.links (item_id, url) values
  (tests.id('lk'), 'https://example.com/a'), (tests.id('lb'), 'https://example.com/b');
insert into public.quiz_sections (id, quiz_id, key, title, sort_order)
values (tests.id('sa'), tests.id('qa'), 's1', 'Phần 1', 10);
insert into public.questions (id, section_id, number, type, stem_md, options, answer, sort_order)
values (tests.id('xa'), tests.id('sa'), 1, 'single', 'Câu A',
        '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"', 10);

-- Cấu trúc, quyền --------------------------------------------------------------------------

select has_table('public', 'audit_logs', 'Có bảng audit_logs');
select ok((select relrowsecurity from pg_class where oid = 'public.audit_logs'::regclass),
  'audit_logs bật RLS');
select is((select array_agg(cmd::text order by cmd) from pg_policies
           where schemaname = 'public' and tablename = 'audit_logs'),
  array['SELECT'], 'audit_logs chỉ có policy SELECT');
select ok(exists (select 1 from pg_indexes where schemaname = 'public' and tablename = 'audit_logs'
                  and indexdef like '%(created_at DESC, id DESC)'), 'Chỉ mục (created_at desc, id desc)');
select ok(exists (select 1 from pg_indexes where schemaname = 'public' and tablename = 'audit_logs'
                  and indexdef like '%(space_id, created_at DESC)%'), 'Chỉ mục (space_id, created_at desc)');
select ok(exists (select 1 from pg_indexes where schemaname = 'public' and tablename = 'audit_logs'
                  and indexdef like '%(actor_id, created_at DESC)%'), 'Chỉ mục (actor_id, created_at desc)');
select has_trigger('public', tb, tg, format('Trigger %s.%s', tb, tg))
from (values ('spaces', 'spaces_audit'), ('items', 'items_audit'), ('links', 'links_audit'),
             ('quizzes', 'quizzes_audit'), ('lessons', 'lessons_audit'),
             ('item_files', 'item_files_audit'), ('assets', 'assets_audit'),
             ('space_members', 'space_members_audit'), ('invite_codes', 'invite_codes_audit'),
             ('site_settings', 'site_settings_audit'), ('prompt_overrides', 'prompt_overrides_audit'),
             ('import_runs', 'import_runs_audit'), ('space_secrets', 'space_secrets_audit'),
             ('profiles', 'profiles_audit'), ('profiles', 'profiles_audit_delete'),
             ('questions', 'questions_audit_insert'), ('questions', 'questions_audit_update'),
             ('questions', 'questions_audit_delete'), ('quiz_sections', 'quiz_sections_audit_insert'),
             ('quiz_sections', 'quiz_sections_audit_update'),
             ('quiz_sections', 'quiz_sections_audit_delete')) as x(tb, tg);
select is((select count(*)::int from pg_trigger
           where tgrelid in ('public.question_stats'::regclass, 'public.attempts'::regclass)
             and tgname like '%audit%'), 0, 'question_stats / attempts không có trigger nhật ký');

select ok(not has_table_privilege('anon', 'public.audit_logs', p), 'anon không ' || p || ' audit_logs')
from unnest(array['select', 'insert', 'update', 'delete']) p;
select ok(has_table_privilege('authenticated', 'public.audit_logs', 'select'),
  'authenticated select được (RLS lọc)');
select ok(not has_table_privilege(r, 'public.audit_logs', p), r || ' không ' || p || ' audit_logs')
from unnest(array['authenticated', 'service_role']) r, unnest(array['insert', 'update', 'delete']) p;
select ok(not has_function_privilege('authenticated', f, 'execute'), 'Client không gọi được ' || f)
from unnest(array['public.audit_row()', 'public.audit_stmt()', 'public.prune_audit_logs()',
                  'public.audit_clean(jsonb, text[], boolean)', 'public.audit_cap(jsonb, text[])',
                  'public.audit_pick(jsonb, text[])', 'public.audit_retention()',
                  'public.audit_actor()', 'public.audit_attribute_account_delete(uuid, uuid)']) f;
select ok(not has_function_privilege('anon', 'public.audit_attribute_account_delete(uuid, uuid)', 'execute'),
  'anon không gọi được audit_attribute_account_delete');
select ok(has_function_privilege('service_role', 'public.audit_attribute_account_delete(uuid, uuid)', 'execute'),
  'service_role (Edge Function admin-users) gọi được audit_attribute_account_delete');
select ok((select p.prosecdef and 'search_path=""' = any (p.proconfig) from pg_proc p
           where p.oid = 'public.audit_attribute_account_delete(uuid, uuid)'::regprocedure),
  'audit_attribute_account_delete là security definer, search_path = ''''');
select is(
  (select array_agg(p.proname::text order by p.proname) from pg_proc p
   where p.pronamespace = 'public'::regnamespace and p.prosecdef
     and p.proname in ('audit_row', 'audit_stmt') and 'search_path=""' = any (p.proconfig)),
  array['audit_row', 'audit_stmt'], 'Trigger nhật ký là security definer, search_path = ''''');
select is(public.audit_retention(), interval '180 days', 'Giữ nhật ký 180 ngày');
select ok(not exists (select 1 from cron.job where jobname = 'studyvault-prune-audit'),
  'Job dọn nhật ký chưa hẹn giờ (chờ chủ dự án duyệt)');

-- Mỗi thao tác ghi đúng dòng ----------------------------------------------------------------

-- Sửa tiêu đề mục.
select tests.as_user('owner');
select tests.mark();
update public.items set title = 'Quiz A2' where id = tests.id('qa');
select is(tests.fresh_n(), 1, 'Sửa tiêu đề mục: một dòng');
select is((select row(f.action, f.entity, f.entity_id, f.space_id, f.item_id, f.actor_id, f.actor_role,
                      f.entity_label)::text from tests.one('items') f),
  row('update', 'items', tests.id('qa')::text, tests.id('A'), tests.id('qa'), tests.uid('owner'),
      'editor', 'Quiz A2')::text,
  'Dòng sửa mục: hành động, thực thể, không gian, người làm');
select is((tests.one('items')).actor_name,
  (select display_name from public.profiles where id = tests.uid('owner')), 'Chụp tên người làm');
select is((tests.one('items')).diff,
  '{"old": {"title": "Quiz A"}, "new": {"title": "Quiz A2"}}'::jsonb, 'diff chỉ có cột đã đổi');

-- Chỉ đổi cột nhiễu.
select tests.mark();
update public.items set sort_order = 99 where id = tests.id('qa');
update public.spaces set sort_order = 7 where id = tests.id('A');
select is(tests.fresh_n(), 0, 'Chỉ đổi sort_order: không ghi');

-- Thùng rác, khôi phục.
select tests.mark();
select public.trash_item(tests.id('lk'));
select is((tests.one('items')).action, 'trash', 'trash_item ghi trash');
select tests.mark();
select public.restore_item(tests.id('lk'), null);
select is((tests.one('items')).action, 'restore', 'restore_item ghi restore');

-- Xuất bản, gỡ xuất bản.
select tests.mark();
update public.items set status = 'published' where id = tests.id('lk');
select is((tests.one('items')).action, 'publish', 'draft → published ghi publish');
select tests.mark();
update public.items set status = 'draft' where id = tests.id('lk');
select is((tests.one('items')).action, 'unpublish', 'published → draft ghi unpublish');

-- Cột chữ lớn thành {len, md5}.
select tests.mark();
update public.lessons set body_md = 'Nội dung bài rất riêng tư ZXQ' where item_id = tests.id('la');
select is((tests.one('lessons')).diff -> 'new' -> 'body_md',
  jsonb_build_object('len', char_length('Nội dung bài rất riêng tư ZXQ'),
                     'md5', md5('Nội dung bài rất riêng tư ZXQ')), 'body_md ghi {len, md5}');
select ok((tests.one('lessons')).diff::text not like '%ZXQ%', 'Không chép nguyên văn thân bài');
select is(((tests.one('lessons')).space_id, (tests.one('lessons')).entity_label)::text,
  (tests.id('A'), 'Bài A')::text, 'Bảng con lấy không gian / tên từ mục');

-- Thêm mục link + ghi chú.
select tests.mark();
insert into public.items (id, space_id, type, slug, title) values
  (tests.id('lk2'), tests.id('A'), 'link', 'lk2', 'Link 2');
insert into public.links (item_id, url, note_md) values (tests.id('lk2'), 'https://example.com/2', 'Ghi chú QWZ');
select is((tests.one('items')).action, 'insert', 'Thêm mục ghi insert');
select is((tests.one('items')).diff -> 'new' ->> 'title', 'Link 2', 'insert có giá trị mới');
select ok(not ((tests.one('items')).diff -> 'new' ? 'deleted_at'), 'insert bỏ cột null');
select is((tests.one('links')).diff -> 'new' -> 'note_md' ->> 'len', '11', 'note_md ghi {len, md5}');
select ok((tests.one('links')).diff::text not like '%QWZ%', 'Không chép nguyên văn ghi chú');

-- Xoá mục: một dòng, không có dòng của bảng con (cascade).
select tests.as_user('admin');
select tests.mark();
delete from public.items where id = tests.id('la');
select is(tests.fresh_n(), 1, 'Xoá mục bài học: chỉ một dòng');
select is(((tests.one('items')).action, (tests.one('items')).actor_role)::text, ('delete', 'admin')::text,
  'Dòng xoá mục, người làm admin');

-- Thành viên không gian.
select tests.mark();
insert into public.space_members (space_id, user_id, role) values (tests.id('A'), tests.uid('member'), 'viewer');
select is(((tests.one('space_members')).entity_id, (tests.one('space_members')).space_id,
           (tests.one('space_members')).entity_label)::text,
  (tests.uid('member')::text, tests.id('A'),
   (select display_name from public.profiles where id = tests.uid('member')))::text,
  'Thêm thành viên: entity_id = user, không gian, tên');
select tests.mark();
delete from public.space_members where space_id = tests.id('A') and user_id = tests.uid('member');
select is((tests.one('space_members')).action, 'delete', 'Gỡ thành viên ghi delete');

-- Mã mời: chỉ admin thấy (space_id của nhật ký null), không gian nằm trong diff.
select tests.mark();
insert into public.invite_codes (code, note, space_id) values ('AUDITCODE234', 'Lớp A', tests.id('A'));
select is(((tests.one('invite_codes')).entity_id, (tests.one('invite_codes')).space_id,
           (tests.one('invite_codes')).diff -> 'new' ->> 'space_id')::text,
  ('AUDITCODE234', null::uuid, tests.id('A')::text)::text, 'Mã mời: space_id null, không gian trong diff');
select tests.mark();
update public.invite_codes set used_count = 1 where code = 'AUDITCODE234';
select is(tests.fresh_n(), 0, 'Tăng used_count: không ghi');

-- Cài đặt site.
select tests.mark();
update public.site_settings set tagline = 'Khẩu hiệu nhật ký';
select is((tests.one('site_settings')).diff -> 'new' ->> 'tagline', 'Khẩu hiệu nhật ký', 'Sửa cài đặt site');
select tests.mark();
update public.site_settings set updated_at = now() - interval '1 minute';
select is(tests.fresh_n(), 0, 'Chỉ đổi updated_at: không ghi');

-- Mẫu prompt ghi đè: body thành {len, md5}.
select tests.mark();
insert into public.prompt_overrides (template_id, body, based_on_version) values ('au-tpl', 'Mẫu PQX', 1);
select is(((tests.one('prompt_overrides')).entity_id, (tests.one('prompt_overrides')).diff -> 'new' -> 'body' ->> 'len')::text,
  ('au-tpl', '7')::text, 'Mẫu prompt: entity_id, body {len, md5}');
select ok((tests.one('prompt_overrides')).diff::text not like '%PQX%', 'Không chép nguyên văn mẫu prompt');

-- Hồ sơ: chỉ role / disabled / display_name.
select tests.mark();
update public.profiles set display_name = 'Thành viên mới' where id = tests.uid('member');
select is((tests.one('profiles')).diff -> 'new' ->> 'display_name', 'Thành viên mới', 'Đổi tên hiển thị ghi nhật ký');
select is((tests.one('profiles')).space_id, null, 'Dòng hồ sơ không thuộc không gian');
select tests.mark();
update public.profiles set last_seen_at = now() where id = tests.uid('member');
select is(tests.fresh_n(), 0, 'Đổi last_seen_at: không ghi');
update public.profiles set last_seen_at = null where id = tests.uid('member');
select tests.mark();
select tests.login('member');
select public.touch_last_seen();
reset role;
select ok((select last_seen_at is not null from public.profiles where id = tests.uid('member')),
  'touch_last_seen đã chạy');
select is(tests.fresh_n(), 0, 'touch_last_seen không ghi gì');

-- Mật khẩu không gian: chỉ sự kiện, không bao giờ có hash.
select tests.as_user('owner');
select tests.mark();
select public.set_space_password(tests.id('A'), 'matkhau-au-1');
select is(((tests.one('space_secrets')).action, (tests.one('space_secrets')).space_id,
           (tests.one('space_secrets')).diff)::text,
  ('password_change', tests.id('A'), '{}'::jsonb)::text, 'Đặt mật khẩu: password_change, diff rỗng');
select is((select count(*)::int from tests.fresh() f where f.entity = 'spaces'), 0,
  'password_version tăng không ghi thêm dòng spaces');
select public.set_space_password(tests.id('A'), 'matkhau-au-2');
select public.set_space_password(tests.id('A'), null);
select is((select array_agg(f.diff::text order by f.id) from tests.fresh() f where f.entity = 'space_secrets'),
  array['{}', '{}', '{"cleared": true}'], 'Đổi / gỡ mật khẩu đều chỉ là sự kiện');
select ok(not exists (select 1 from public.audit_logs a where a.diff::text like '%password_hash%'
                      or a.diff::text like '%$2a$%' or a.diff::text like '%$2b$%'),
  'Không dòng nào chứa hash mật khẩu');

-- Nhập 1000 câu: một dòng tóm tắt mỗi câu lệnh; hoàn tác ghi undo.
select tests.as_user('admin');
select tests.mark();
select public.import_quiz(tests.id('qa'),
  jsonb_build_object('title', null, 'language', 'vi', 'sections', jsonb_build_array(
    jsonb_build_object('key', 'big', 'title', 'Phần lớn', 'description', null,
                       'questions', (select jsonb_agg(tests.iq(g) order by g) from generate_series(1, 1000) g)))),
  'append');
select is((select count(*)::int from tests.fresh() f where f.entity = 'questions'), 1,
  'Nhập 1000 câu: một dòng questions');
select is(((tests.one('questions')).action, (tests.one('questions')).diff ->> 'n',
           jsonb_array_length((tests.one('questions')).diff -> 'sample_numbers'),
           (tests.one('questions')).diff -> 'sample_numbers' -> 0)::text,
  ('bulk_insert', '1000', 20, '1'::jsonb)::text, 'Tóm tắt: bulk_insert, n = 1000, 20 số mẫu');
select is(((tests.one('questions')).space_id, (tests.one('questions')).item_id)::text,
  (tests.id('A'), tests.id('qa'))::text, 'Tóm tắt gắn không gian / mục');
select is(((tests.one('quiz_sections')).action, (tests.one('quiz_sections')).diff)::text,
  ('bulk_insert', '{"n": 1, "sample_keys": ["big"]}'::jsonb)::text, 'Phần mới: một dòng tóm tắt');
select ok(tests.fresh_n() <= 4, 'Cả lần nhập chỉ vài dòng nhật ký');

select tests.mark();
select public.undo_import_run(
  (select r.id from public.import_runs r where r.item_id = tests.id('qa') order by r.created_at desc, r.id desc limit 1),
  false);
select is(((tests.one('import_runs')).action, (tests.one('import_runs')).diff ->> 'mode',
           (tests.one('import_runs')).item_id)::text,
  ('undo', 'append', tests.id('qa'))::text, 'Hoàn tác lần nhập ghi undo');
select is(((tests.one('questions')).action, (tests.one('questions')).diff ->> 'n')::text,
  ('bulk_delete', '1000')::text, 'Hoàn tác xoá 1000 câu: một dòng bulk_delete');

-- Sửa hàng loạt: bỏ cột nhiễu, ghi danh sách cột.
select tests.mark();
update public.questions set sort_order = sort_order + 1 where quiz_id = tests.id('qa');
select is(tests.fresh_n(), 0, 'Chỉ đổi sort_order của câu: không ghi');
update public.questions set difficulty = 2 where quiz_id = tests.id('qa');
select is(((tests.one('questions')).action, (tests.one('questions')).diff)::text,
  ('bulk_update', '{"n": 1, "fields": ["difficulty"], "sample_numbers": [1]}'::jsonb)::text,
  'bulk_update: n, cột đã đổi, số mẫu');
select tests.mark();
update public.questions set difficulty = 2 where quiz_id = tests.id('qa');
select is(tests.fresh_n(), 0, 'Lệnh không đổi gì: không ghi');

-- Không có người gọi → system.
select tests.as_user(null);
select tests.mark();
update public.spaces set title = 'Không gian A (hệ thống)' where id = tests.id('A');
select is(((tests.one('spaces')).actor_id, (tests.one('spaces')).actor_role)::text,
  (null::uuid, 'system')::text, 'Không có người gọi: actor null, role system');

-- Ghi nhật ký lỗi không làm hỏng lệnh ghi.
select tests.as_user('owner');
alter table public.audit_logs add constraint audit_logs_fail_probe check (false) not valid;
set local client_min_messages = error;
select tests.mark();
select is(tests.n(format('update public.items set title = %L where id = %L', 'Quiz A3', tests.id('qa'))), '1',
  'Nhật ký lỗi: lệnh sửa vẫn chạy');
select is(tests.n(format('update public.questions set difficulty = 3 where quiz_id = %L', tests.id('qa'))), '1',
  'Nhật ký lỗi: lệnh sửa hàng loạt vẫn chạy');
set local client_min_messages = warning;
alter table public.audit_logs drop constraint audit_logs_fail_probe;
select is((select title from public.items where id = tests.id('qa')), 'Quiz A3', 'Giá trị mới đã lưu');
select is(tests.fresh_n(), 0, 'Nhật ký lỗi thì không có dòng');

-- Trần 16 KB.
select is(public.audit_cap('{"new": {"title": "x"}}'::jsonb, array['title']), '{"new": {"title": "x"}}'::jsonb,
  'diff nhỏ giữ nguyên');
select is(public.audit_cap(jsonb_build_object('new', jsonb_build_object('tags', repeat('a', 20000))), array['tags'])
            - 'bytes',
  '{"truncated": true, "keys": ["tags"]}'::jsonb, 'diff > 16 KB chỉ giữ danh sách cột');

-- Đọc nhật ký (RLS) -----------------------------------------------------------------------

select tests.as_user('other');
update public.items set title = 'Link B2' where id = tests.id('lb');

select tests.login('admin');
select ok((select count(*) from public.audit_logs) > 0, 'admin đọc được nhật ký');
select ok(exists (select 1 from public.audit_logs where entity = 'profiles'), 'admin thấy dòng hồ sơ');
select ok(exists (select 1 from public.audit_logs where entity = 'invite_codes'), 'admin thấy dòng mã mời');
select ok(exists (select 1 from public.audit_logs where space_id = tests.id('B')), 'admin thấy dòng không gian B');
select is(tests.err('insert into public.audit_logs (action, entity) values (''insert'', ''x'')'),
  'permission denied for table audit_logs', 'admin cũng không ghi tay được');
select is(tests.err('update public.audit_logs set action = ''delete'''),
  'permission denied for table audit_logs', 'Không ai sửa được nhật ký');
select is(tests.err('delete from public.audit_logs'),
  'permission denied for table audit_logs', 'Không ai xoá được nhật ký');
reset role;

select tests.login('owner');
select ok((select count(*) from public.audit_logs where space_id = tests.id('A')) > 0,
  'Chủ không gian thấy nhật ký không gian A');
select is((select count(*)::int from public.audit_logs where space_id is distinct from tests.id('A')), 0,
  'Chủ không gian không thấy dòng khác (hồ sơ, mã mời, cài đặt, không gian B)');
reset role;

select tests.login('coeditor');
select ok((select count(*) from public.audit_logs where space_id = tests.id('A')) > 0,
  'Biên tập viên cùng sửa thấy nhật ký không gian A');
select is((select count(*)::int from public.audit_logs where space_id is distinct from tests.id('A')), 0,
  'Biên tập viên cùng sửa chỉ thấy không gian A');
reset role;

select tests.login('other');
select ok((select count(*) from public.audit_logs where space_id = tests.id('B')) > 0,
  'Biên tập viên khác thấy không gian B của mình');
select is((select count(*)::int from public.audit_logs where space_id is distinct from tests.id('B')), 0,
  'Biên tập viên khác không thấy không gian A');
reset role;

select tests.login('member');
select is((select count(*)::int from public.audit_logs), 0, 'Thành viên không thấy nhật ký');
reset role;

select tests.login('guest');
select is((select count(*)::int from public.audit_logs), 0, 'Phiên ẩn danh không thấy nhật ký');
reset role;

select tests.login('visitor');
select is(tests.err('select count(*) from public.audit_logs'), 'permission denied for table audit_logs',
  'Khách không đọc được nhật ký');
reset role;

-- Xoá vĩnh viễn không gian: không có dòng cascade của mục / link.
select tests.as_user('other');
select tests.mark();
select public.trash_space(tests.id('B'));
select is((tests.one('spaces')).action, 'trash', 'trash_space ghi trash');
select tests.as_user('admin');
select tests.mark();
select public.purge_space(tests.id('B'));
select is((select array_agg(f.entity || ':' || f.action order by f.id) from tests.fresh() f),
  array['spaces:delete'], 'purge_space: một dòng, không có dòng cascade');
select tests.login('other');
select is((select count(*)::int from public.audit_logs where space_id = tests.id('B')), 0,
  'Không gian đã xoá hẳn: biên tập viên không còn thấy nhật ký của nó');
reset role;
select tests.login('admin');
select ok((select count(*) from public.audit_logs where space_id = tests.id('B')) > 0,
  'Admin vẫn thấy nhật ký không gian đã xoá hẳn');
reset role;

-- Cascade trong một không gian còn sống: xoá phần → chỉ dòng của phần; xoá quiz → chỉ dòng mục.
select tests.as_user('admin');
select tests.mark();
delete from public.quiz_sections where id = tests.id('sa');
select is((select array_agg(f.entity || ':' || f.action || ':' || (f.diff ->> 'n') order by f.id) from tests.fresh() f),
  array['quiz_sections:bulk_delete:1'], 'Xoá phần: một dòng, câu xoá theo không ghi riêng');
select tests.mark();
delete from public.items where id = tests.id('qa');
select is((select array_agg(f.entity || ':' || f.action order by f.id) from tests.fresh() f),
  array['items:delete'], 'Xoá mục quiz: một dòng');

-- Xoá tài khoản (cascade từ auth.users) vẫn ghi; email không vào nhật ký.
select tests.as_user(null);
select tests.mark();
delete from auth.users where id = tests.uid('coeditor');
select is((select array_agg(f.entity || ':' || f.action order by f.id) from tests.fresh() f),
  array['profiles:delete'], 'Xoá tài khoản: một dòng hồ sơ, thành viên không gian xoá theo không ghi');
select is((tests.one('profiles')).diff -> 'old' ->> 'role', 'editor', 'Dòng xoá tài khoản có vai trò cũ');
select ok(not ((tests.one('profiles')).diff -> 'old' ? 'email'), 'Email không vào nhật ký');

-- Edge Function admin-users (service_role, không có auth.uid()): người làm lấy từ header x-sv-actor,
-- chỉ khi claim role là service_role và người đó là admin đang hoạt động.
create function tests.as_service(p_actor text) returns void language sql as $$
  select set_config('request.jwt.claims', '{"role":"service_role"}', true),
         set_config('request.headers',
                    case when p_actor is null then '{}' else json_build_object('x-sv-actor', p_actor)::text end,
                    true);
$$;
create function tests.actor_of(p_entity text) returns text language sql stable security definer as $$
  select ((tests.one(p_entity)).actor_id, (tests.one(p_entity)).actor_role, (tests.one(p_entity)).actor_name)::text;
$$;
grant execute on function tests.as_service(text), tests.actor_of(text) to service_role;
grant usage on schema tests to service_role;
grant select on all tables in schema tests to service_role;
grant execute on all functions in schema tests to service_role;

select tests.as_service(tests.uid('admin')::text);
select tests.mark();
set local role service_role;
update public.profiles set role = 'editor' where id = tests.uid('member');
update public.profiles set disabled = true where id = tests.uid('member');
reset role;
select is((select array_agg(f.actor_id::text || '/' || f.actor_role || '/' || f.action order by f.id) from tests.fresh() f),
  array[tests.uid('admin')::text || '/admin/update', tests.uid('admin')::text || '/admin/update'],
  'service_role + x-sv-actor admin: đổi vai trò / khoá tài khoản ghi đúng admin');
select is((tests.one('profiles')).actor_name,
  (select display_name from public.profiles where id = tests.uid('admin')), 'Chụp tên admin từ header');

select tests.mark();
set local role service_role;
update public.spaces set title = 'Không gian A (svc)' where id = tests.id('A');
reset role;
select is(tests.actor_of('spaces'),
  (tests.uid('admin'), 'admin', (select display_name from public.profiles where id = tests.uid('admin')))::text,
  'Trigger dòng với service_role + header: người làm là admin');

-- Header trỏ tới người không phải admin / admin bị khoá / rác / thiếu: system.
select tests.as_service(tests.uid('owner')::text);
select tests.mark();
update public.spaces set title = 'Không gian A (svc2)' where id = tests.id('A');
select is(tests.actor_of('spaces'), (null::uuid, 'system', null::text)::text,
  'Header trỏ tới biên tập viên: không tin, ghi system');
select tests.as_service('not-a-uuid');
select tests.mark();
update public.spaces set title = 'Không gian A (svc3)' where id = tests.id('A');
select is(tests.actor_of('spaces'), (null::uuid, 'system', null::text)::text, 'Header rác: ghi system');
select tests.as_service(null);
select tests.mark();
update public.spaces set title = 'Không gian A (svc4)' where id = tests.id('A');
select is(tests.actor_of('spaces'), (null::uuid, 'system', null::text)::text,
  'service_role không có header (cron, SQL): ghi system');
select set_config('request.headers', '{', true);
select tests.mark();
update public.spaces set title = 'Không gian A (svc5)' where id = tests.id('A');
select is(tests.actor_of('spaces'), (null::uuid, 'system', null::text)::text,
  'Header không phải JSON: vẫn ghi (system), lệnh không hỏng');

-- Người dùng thường gửi header giả: bỏ qua, người làm là chính họ; phiên khách (anon) cũng không được tin.
select set_config('request.jwt.claims', tests.claims('owner'), true),
       set_config('request.headers', json_build_object('x-sv-actor', tests.uid('admin'))::text, true);
select tests.mark();
update public.spaces set title = 'Không gian A (giả)' where id = tests.id('A');
select is(tests.actor_of('spaces'),
  (tests.uid('owner'), 'editor', (select display_name from public.profiles where id = tests.uid('owner')))::text,
  'Biên tập viên gửi x-sv-actor của admin: header bị bỏ qua');
select set_config('request.jwt.claims', '{"role":"anon"}', true);
select tests.mark();
update public.spaces set title = 'Không gian A (anon giả)' where id = tests.id('A');
select is(tests.actor_of('spaces'), (null::uuid, 'system', null::text)::text,
  'Claim anon gửi x-sv-actor: không tin');
-- Admin trong header đã bị khoá: không tin.
select tests.as_user(null);
update public.profiles set disabled = false where id = tests.uid('member');
update public.profiles set role = 'admin' where id = tests.uid('member');
update public.profiles set disabled = true where id = tests.uid('member');
select tests.as_service(tests.uid('member')::text);
select tests.mark();
update public.spaces set title = 'Không gian A (admin khoá)' where id = tests.id('A');
select is(tests.actor_of('spaces'), (null::uuid, 'system', null::text)::text,
  'Header trỏ tới admin đã bị khoá: không tin');
select set_config('request.headers', '', true);

-- Xoá tài khoản (GoTrue, không header) rồi Edge Function gắn người làm. Khoá ngoại set null
-- (created_by / deleted_by của mã mời, mục, ảnh) không ghi dòng riêng; spaces.owner_id vẫn ghi.
-- Kèm: xoá tài khoản từng tải ảnh lên không còn vấp asset_immutable (lỗi có sẵn của 009).
create table tests.gone (id uuid primary key);
insert into tests.gone values (tests.new_user('au-gone@test.local'));
grant select on tests.gone to authenticated, service_role;
update public.profiles set role = 'editor' where id = (select id from tests.gone);
select tests.as_user('admin');
insert into public.spaces (id, slug, title, visibility, status, owner_id)
values (tests.id('G'), 'au-gone', 'Không gian G', 'public', 'published', (select id from tests.gone));
insert into public.items (space_id, type, slug, title, status, created_by)
values (tests.id('G'), 'link', 'g1', 'Link G', 'published', (select id from tests.gone));
insert into public.assets (space_id, name, storage_path, mime, size_bytes, created_by)
values (tests.id('G'), 'g.png', tests.id('G') || '/_shared/g.png', 'image/png', 10, (select id from tests.gone));
insert into public.invite_codes (code, created_by) values ('AUDITGONE234', (select id from tests.gone)),
  ('AUDITGONE235', (select id from tests.gone));
select is(tests.err(format('update public.assets set created_by = null where space_id = %L', tests.id('G'))),
  'asset_immutable', 'Ảnh vẫn khoá created_by khi người tải lên còn tài khoản');
select tests.as_user(null);
select tests.mark();
select is(tests.err(format('delete from auth.users where id = %L', (select id from tests.gone))), 'ok',
  'Xoá tài khoản từng tải ảnh lên chạy được');
select is((select created_by from public.assets where space_id = tests.id('G')), null,
  'Ảnh còn lại, created_by thành null');
select is((select array_agg(f.entity || ':' || f.action || ':' || f.actor_role order by f.id) from tests.fresh() f),
  array['profiles:delete:system', 'spaces:update:system'],
  'Xoá tài khoản: dòng hồ sơ + chủ không gian, không có dòng set null của mã mời / mục / ảnh');

set local role authenticated;
select is(tests.err(format('select public.audit_attribute_account_delete(%L, %L)', tests.uid('admin'),
                           (select id from tests.gone))),
  'permission denied for function audit_attribute_account_delete',
  'authenticated không gọi được audit_attribute_account_delete');
reset role;
set local role service_role;
select is(public.audit_attribute_account_delete(tests.uid('owner'), (select id from tests.gone)), 0,
  'p_actor không phải admin: không gắn');
select is(public.audit_attribute_account_delete(tests.uid('admin'), gen_random_uuid()), 0,
  'Không có dòng xoá của người đó: không gắn');
select is(public.audit_attribute_account_delete(tests.uid('admin'), (select id from tests.gone)), 2,
  'Gắn admin vào các dòng của lần xoá tài khoản');
select is(public.audit_attribute_account_delete(tests.uid('admin'), (select id from tests.gone)), 0,
  'Gọi lại: không còn dòng system nào để gắn');
reset role;
select is((select array_agg(f.entity || ':' || f.actor_role || ':' || (f.actor_id = tests.uid('admin'))::text order by f.id) from tests.fresh() f),
  array['profiles:admin:true', 'spaces:admin:true'], 'Lần xoá tài khoản mang tên admin');

select ok(exists (select 1 from public.app_migrations where id = '017_audit'), 'Đã ghi sổ 017');

select * from finish();
rollback;

-- Batch E bước 1: đề PDF cho quiz + ảnh của quiz kín theo nội dung (024_quiz_paper_assets, D-52).
-- Ảnh ở đề / phương án của quiz kín: ai xem được quiz là đọc được. Ảnh chỉ ở lời giải: chỉ người
-- sửa được, hoặc sau khi nộp phiên thi mà công tắc showExplanationInExam đang bật và câu nằm trong
-- lần nộp (kể cả câu bỏ trống, chủ dự án chốt 2026-12-21). Khách: readable_exam_assets.
-- Đặc tả: docs/project/baseline/12-decisions.md D-52; HANDOFF-batchE-plan.json migrations[1].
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
  ('guest', gen_random_uuid()),
  ('member', tests.new_user('pa-member@test.local')),
  ('m2', tests.new_user('pa-m2@test.local')),
  ('owner', tests.new_user('pa-owner@test.local'));
insert into auth.users (id, instance_id, aud, role, is_anonymous, created_at, updated_at,
                        raw_app_meta_data, raw_user_meta_data)
select w.id, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', true, now(),
       now(), '{}', '{}'
from tests.who w where w.name = 'guest';
update public.profiles set role = 'editor' where email = 'pa-owner@test.local';

create function tests.uid(p_name text) returns uuid language sql stable as $$
  select id from tests.who where name = p_name;
$$;

create function tests.login(p_name text) returns void language plpgsql as $$
begin
  if p_name = 'visitor' then
    perform set_config('request.jwt.claims', '{"role":"anon"}', true);
    execute 'set local role anon';
  else
    perform set_config('request.jwt.claims', json_build_object(
      'sub', tests.uid(p_name), 'role', 'authenticated',
      'is_anonymous', p_name = 'guest')::text, true);
    execute 'set local role authenticated';
  end if;
end;
$$;

create function tests.hdr(p_ip text) returns void language sql as $$
  select set_config('request.headers', jsonb_build_object(
    'cf-connecting-ip', p_ip, 'user-agent', 'Mozilla/5.0 (X11; Linux) Firefox/140.0')::text, true);
$$;

-- Chạy SQL trả jsonb; lỗi → {error, detail}.
create function tests.q(p_sql text) returns jsonb language plpgsql as $$
declare
  v jsonb;
  v_detail text;
begin
  execute p_sql into v;
  return v;
exception when others then
  get stacked diagnostics v_detail = pg_exception_detail;
  return jsonb_build_object('error', sqlerrm, 'detail', nullif(v_detail, ''));
end;
$$;

-- 'lỗi:detail' (hoặc 'ok').
create function tests.e(p jsonb) returns text language sql immutable as $$
  select case when p ? 'error' then (p ->> 'error') || coalesce(':' || (p ->> 'detail'), '')
              else 'ok' end;
$$;

create function tests.secret(p_tag text) returns text language sql immutable as $$
  select md5(p_tag) || md5(p_tag || '#');
$$;

create table tests.id (name text primary key, id uuid not null default gen_random_uuid());
insert into tests.id (name)
select unnest(array['A', 'B', 'qs', 'qb', 'la', 'ss', 'sb', 's1', 's2', 's3', 'b1', 'qp', 'qq']);

create function tests.id(p_name text) returns uuid language sql stable as $$
  select id from tests.id where name = p_name;
$$;

-- Đường dẫn R2 tương đối của file p_file trong thư mục mục p_item (không gian A).
create function tests.p(p_item text, p_file text) returns text language sql stable as $$
  select tests.id('A')::text || '/' || tests.id(p_item)::text || '/' || p_file;
$$;

-- Tên các đường dẫn đọc được (readable_content_objects), bỏ tiền tố thư mục, sắp xếp.
create function tests.readable(p_paths text[]) returns text[] language sql as $$
  select coalesce(array_agg(regexp_replace(r.p, '^.*/', '') order by regexp_replace(r.p, '^.*/', '')),
                  '{}')
  from unnest(public.readable_content_objects(p_paths)) as r(p);
$$;

create function tests.exam_readable(p_session uuid, p_secret text, p_paths text[])
returns text[] language sql as $$
  select coalesce(array_agg(regexp_replace(r.p, '^.*/', '') order by regexp_replace(r.p, '^.*/', '')),
                  '{}')
  from unnest(public.readable_exam_assets(p_session, p_secret, p_paths)) as r(p);
$$;

create table tests.kv (k text primary key, v jsonb);
create function tests.put(p_k text, p_v jsonb) returns jsonb language sql as $$
  insert into tests.kv values (p_k, p_v) on conflict (k) do update set v = excluded.v returning v;
$$;
create function tests.get(p_k text) returns jsonb language sql stable as $$
  select v from tests.kv where k = p_k;
$$;

grant select, insert, update on all tables in schema tests to anon, authenticated;
grant execute on all functions in schema tests to anon, authenticated;

-- Dữ liệu ----------------------------------------------------------------------------------
-- A công khai, B công khai (chủ cả hai: owner). qs: quiz kín (chỉ thi), mở cho khách; s1 có ảnh ở
-- đề (de-s1), phương án (pa-s1), lời giải (giai-s1 + ảnh dùng chung chung.png); s2, s3 có ảnh chỉ ở
-- lời giải. qb: cả hai chế độ, ảnh lời giải giai-b1; đề b1 còn gọi giai-s2 (ảnh lời giải của qs).
-- la: bài học gọi de-s1 và giai-s1. qp: quiz chưa chọn chế độ, qq: chọn rõ cả hai (gắn đề PDF).

insert into public.spaces (id, slug, title, visibility, status, owner_id) values
  (tests.id('A'), 'pa-a', 'Không gian A', 'public', 'published', tests.uid('owner')),
  (tests.id('B'), 'pa-b', 'Không gian B', 'public', 'published', tests.uid('owner'));

insert into public.items (id, space_id, type, slug, title, status) values
  (tests.id('qs'), tests.id('A'), 'quiz', 'qs', 'Đề thi giấy', 'published'),
  (tests.id('qb'), tests.id('A'), 'quiz', 'qb', 'Cả hai', 'published'),
  (tests.id('la'), tests.id('A'), 'lesson', 'la', 'Bài A', 'published'),
  (tests.id('qp'), tests.id('A'), 'quiz', 'qp', 'Đề giấy mới', 'published'),
  (tests.id('qq'), tests.id('A'), 'quiz', 'qq', 'Đề giấy cho luyện tập', 'published');

update public.quizzes set settings = '{"modes":["exam"],"examAccountsOnly":false}'
  where item_id = tests.id('qs');
update public.quizzes set settings = '{"modes":["practice","exam"]}' where item_id = tests.id('qq');

insert into public.quiz_sections (id, quiz_id, key, title, sort_order) values
  (tests.id('ss'), tests.id('qs'), 'p1', 'Phần 1', 10),
  (tests.id('sb'), tests.id('qb'), 'p1', 'Phần B', 10);

insert into public.questions (id, section_id, number, type, stem_md, options, answer, explanation_md,
                              sort_order)
values
  (tests.id('s1'), tests.id('ss'), 1, 'single', 'Câu zyxtamgiac ![](asset:de-s1.png)',
   '[{"id":"a","md":"A ![](asset:pa-s1.png)"},{"id":"b","md":"B"}]', '"b"',
   'Vì ![](asset:giai-s1.png) và ![](asset:chung.png)', 10),
  (tests.id('s2'), tests.id('ss'), 2, 'single', 'Câu hai',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"', 'Giải ![](asset:giai-s2.png)', 20),
  (tests.id('s3'), tests.id('ss'), 3, 'single', 'Câu ba',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"', 'Giải ![](asset:giai-s3.png)', 30),
  (tests.id('b1'), tests.id('sb'), 1, 'single', 'Câu B1 ![](asset:giai-s2.png)',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"', 'Giải ![](asset:giai-b1.png)', 10);

insert into public.assets (space_id, item_id, name, storage_path, mime, size_bytes, width, height,
                           sha256)
values
  (tests.id('A'), tests.id('qs'), 'de-s1.png', tests.p('qs', 'de-s1.png'), 'image/png', 100, 10, 10, null),
  (tests.id('A'), tests.id('qs'), 'pa-s1.png', tests.p('qs', 'pa-s1.png'), 'image/png', 100, 10, 10, null),
  (tests.id('A'), tests.id('qs'), 'giai-s1.png', tests.p('qs', 'giai-s1.png'), 'image/png', 100, 10, 10, null),
  (tests.id('A'), tests.id('qs'), 'giai-s2.png', tests.p('qs', 'giai-s2.png'), 'image/png', 100, 10, 10, null),
  (tests.id('A'), tests.id('qs'), 'giai-s3.png', tests.p('qs', 'giai-s3.png'), 'image/png', 100, 10, 10, null),
  (tests.id('A'), tests.id('qb'), 'giai-b1.png', tests.p('qb', 'giai-b1.png'), 'image/png', 100, 10, 10, null),
  (tests.id('A'), null, 'chung.png', tests.id('A')::text || '/_shared/chung.png', 'image/png', 100, 10,
   10, repeat('cd', 32));

update public.lessons set body_md = '![](asset:de-s1.png) ![](asset:giai-s1.png)', toc = '[]',
                          reading_minutes = 1
  where item_id = tests.id('la');

-- Mọi đường dẫn ảnh trong thư mục qs + một file chưa đăng ký.
create function tests.qs_paths() returns text[] language sql stable as $$
  select array[tests.p('qs', 'de-s1.png'), tests.p('qs', 'pa-s1.png'), tests.p('qs', 'giai-s1.png'),
               tests.p('qs', 'giai-s2.png'), tests.p('qs', 'giai-s3.png'), tests.p('qs', 'mo-coi.png'),
               tests.id('A')::text || '/_shared/chung.png'];
$$;

-- Cấu trúc ---------------------------------------------------------------------------------

select ok(exists (select 1 from public.app_migrations where id = '024_quiz_paper_assets'),
  '024_quiz_paper_assets đã ghi sổ');
select ok(has_function_privilege('authenticated', 'public.remove_quiz_paper(uuid)', 'execute')
          and not has_function_privilege('anon', 'public.remove_quiz_paper(uuid)', 'execute'),
  'remove_quiz_paper chỉ cho authenticated');
select ok(has_function_privilege('anon', 'public.readable_exam_assets(uuid, text, text[])', 'execute')
          and has_function_privilege('authenticated', 'public.readable_exam_assets(uuid, text, text[])',
                                     'execute'),
  'readable_exam_assets cho anon + authenticated');
select ok(has_function_privilege('anon', 'public.can_view_asset_row(uuid, uuid, text)', 'execute')
          and has_function_privilege('anon', 'public.can_read_content_object(text)', 'execute'),
  'Hàm của policy assets_select và can_read_content_object vẫn cấp cho client');
select is((select count(*)::int
           from unnest(array['quiz_asset_allowed(uuid, text)', 'quiz_object_allowed(uuid, text)',
                             'quiz_assets_json(uuid, text[])', 'check_item_file_row()',
                             'duplicate_item_core(uuid, uuid, text, text, text, int, boolean)']) as f(sig)
           where has_function_privilege('anon', ('public.' || f.sig)::regprocedure, 'execute')
              or has_function_privilege('authenticated', ('public.' || f.sig)::regprocedure, 'execute')
              or has_function_privilege('public', ('public.' || f.sig)::regprocedure, 'execute')), 0,
  'Hàm phụ không cấp cho client');
select ok((select bool_and(p.prosecdef and 'search_path=""' = any (p.proconfig))
           from pg_proc p
           where p.oid in ('public.remove_quiz_paper(uuid)'::regprocedure,
                           'public.readable_exam_assets(uuid, text, text[])'::regprocedure,
                           'public.quiz_asset_allowed(uuid, text)'::regprocedure,
                           'public.quiz_object_allowed(uuid, text)'::regprocedure,
                           'public.can_view_asset_row(uuid, uuid, text)'::regprocedure)),
  'Hàm mới là security definer, search_path = ''''');
select is((select provolatile::text from pg_proc
           where oid = 'public.readable_exam_assets(uuid, text, text[])'::regprocedure),
  'v', 'readable_exam_assets volatile: PostgREST chỉ nhận POST, bí mật khách không lên URL');
select ok(exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'assets'
                  and policyname = 'assets_select' and qual like '%can_view_asset_row%'),
  'Policy assets_select dùng can_view_asset_row');

-- Tìm kiếm trước khi gắn đề: câu của qs tìm được -----------------------------------------------

-- 034: câu của quiz chỉ thi không lên tìm kiếm, nên tạm cho qs luyện tập để chỉ đo luật đề PDF.
update public.quizzes set settings = settings || '{"modes":["practice","exam"]}' where item_id = tests.id('qs');
select tests.login('visitor');
select is(jsonb_array_length(public.search_content('zyxtamgiac', null, array['question']) -> 'hits'), 1,
  'search_content: câu của quiz chưa có đề PDF tìm được');
reset role;
update public.quizzes set settings = settings || '{"modes":["exam"]}' where item_id = tests.id('qs');

-- Đề PDF: set_item_file / remove_quiz_paper ------------------------------------------------------

select tests.login('owner');
select is(tests.e(tests.q(format('select public.set_item_file(%L, %L)', tests.id('qs'),
            jsonb_build_object('storage_path', tests.p('qs', 'de.html'), 'mime', 'text/html',
                               'size_bytes', 100)))),
  'invalid_file:mime', 'set_item_file trên quiz với HTML → invalid_file:mime');
select is(tests.e(tests.q(format('select public.set_item_file(%L, %L)', tests.id('qs'),
            jsonb_build_object('storage_path', tests.p('qs', 'de.pdf'), 'mime', 'application/pdf',
                               'size_bytes', 52428801)))),
  'invalid_file:size_bytes', 'Đề PDF > 50 MiB → invalid_file:size_bytes');
select is(tests.q(format('select public.set_item_file(%L, %L)', tests.id('qs'),
            jsonb_build_object('storage_path', tests.p('qs', 'de.pdf'), 'mime', 'application/pdf',
                               'size_bytes', 2048, 'page_count', 4, 'original_name', 'Đề.pdf',
                               'allow_download', false))) -> 'previous_path',
  'null'::jsonb, 'set_item_file trên quiz với PDF: gắn đề, previous_path null');
select is(tests.e(tests.q(format('select public.set_item_file(%L, %L)', tests.id('qp'),
            jsonb_build_object('storage_path', tests.p('qp', 'de.pdf'), 'mime', 'application/pdf',
                               'size_bytes', 1024, 'page_count', 2, 'allow_download', false)))),
  'ok', 'set_item_file: gắn đề vào quiz chưa chọn chế độ');
select is(tests.e(tests.q(format('select public.set_item_file(%L, %L)', tests.id('qq'),
            jsonb_build_object('storage_path', tests.p('qq', 'de.pdf'), 'mime', 'application/pdf',
                               'size_bytes', 1024)))),
  'ok', 'set_item_file: gắn đề vào quiz đã chọn rõ cả hai chế độ');
select is(tests.q(format('select public.set_item_file(%L, %L)', tests.id('qp'),
            '{"allow_download": true}')) -> 'item_file' ->> 'allow_download',
  'true', 'set_item_file chỉ đổi allow_download trên quiz đã có đề');
reset role;

select is((select q.settings from public.quizzes q where q.item_id = tests.id('qp')),
  '{"modes":["exam"]}'::jsonb, 'Gắn đề vào quiz chưa chọn chế độ → modes ["exam"]');
select ok(public.quiz_is_secret(tests.id('qp')) and not public.quiz_guest_allowed(tests.id('qp')),
  'Đề PDF mặc định: quiz kín, chỉ tài khoản');
select is((select q.settings from public.quizzes q where q.item_id = tests.id('qq')),
  '{"modes":["practice","exam"]}'::jsonb, 'Chế độ đã chọn rõ thì gắn đề không đổi');
select ok(public.quiz_guest_allowed(tests.id('qq')), 'Quiz đề PDF cho luyện tập: khách thi được như cũ');
select is((select f.storage_path || ' ' || f.allow_download || ' ' || f.page_count
           from public.item_files f where f.item_id = tests.id('qp')),
  tests.p('qp', 'de.pdf') || ' true 2', 'Đổi allow_download giữ nguyên đề và số trang');

select tests.login('owner');
select is(tests.q(format('select public.get_quiz_content(%L, ''questions'')', tests.id('qs'))) -> 'paper',
  jsonb_build_object('storage_path', tests.p('qs', 'de.pdf'), 'original_name', 'Đề.pdf',
                     'size_bytes', 2048, 'page_count', 4, 'allow_download', false),
  'get_quiz_content (người sửa được, questions) trả paper');
select tests.login('member');
select is(tests.readable(array[tests.p('qs', 'de.pdf')]), '{}'::text[],
  'Người học chưa mở phiên thi: không đọc được đề PDF của quiz kín (036)');
select is(tests.readable(array[tests.p('qq', 'de.pdf')]), array['de.pdf'],
  'Người học đọc được đề PDF của quiz cho luyện tập');
select is(tests.e(tests.q(format('select public.remove_quiz_paper(%L)', tests.id('qs')))),
  'forbidden', 'remove_quiz_paper: người học → forbidden');
reset role;

select tests.login('visitor');
select is(tests.readable(array[tests.p('qs', 'de.pdf'), tests.p('qq', 'de.pdf')]), array['de.pdf'],
  'Khách chưa đăng nhập: chỉ đề PDF của quiz cho luyện tập (036)');
select is((select array_agg(a.name order by a.name) from public.assets a where a.item_id = tests.id('qs')),
  null::text[], 'select assets: khách không thấy dòng ảnh nào của quiz kín (036)');
reset role;
update public.quizzes set settings = settings || '{"modes":["practice","exam"]}' where item_id = tests.id('qs');
select tests.login('visitor');
select is(jsonb_array_length(public.search_content('zyxtamgiac', null, array['question']) -> 'hits'), 0,
  'search_content bỏ câu của quiz có đề PDF');
reset role;
update public.quizzes set settings = settings || '{"modes":["exam"]}' where item_id = tests.id('qs');

-- Quiz kín, người học chưa mở phiên thi: không ảnh nào của quiz (036) ---------------------------------

select tests.login('member');
select is(tests.readable(tests.qs_paths()),
  array['chung.png'], 'Quiz kín: chưa mở phiên thì chỉ đọc được ảnh dùng chung của không gian');
select is((select array_agg(a.name order by a.name) from public.assets a where a.item_id = tests.id('qs')),
  null::text[], 'select assets: chưa mở phiên thì không thấy dòng ảnh nào của quiz kín');
select is((select array_agg(e ->> 'name' order by e ->> 'name')
           from jsonb_array_elements(public.get_lesson(tests.id('la')) -> 'assets') as e),
  null::text[], 'get_lesson không trả ảnh của quiz kín mà bài học gọi tới');
select is((select array_agg(e ->> 'name' order by e ->> 'name')
           from jsonb_array_elements(public.get_quiz_content(tests.id('qb'), 'questions') -> 'assets') as e),
  null::text[], 'get_quiz_content của quiz khác không liệt kê ảnh lời giải của quiz kín');
select is(tests.readable(array[tests.p('qb', 'giai-b1.png')]), array['giai-b1.png'],
  'Quiz cho luyện tập: ảnh lời giải đọc được như trước');
select is(tests.exam_readable(gen_random_uuid(), null, tests.qs_paths()), '{}'::text[],
  'readable_exam_assets: phiên không có → rỗng, không lỗi');
reset role;

select tests.login('owner');
select is(tests.readable(tests.qs_paths()),
  array['chung.png', 'de-s1.png', 'giai-s1.png', 'giai-s2.png', 'giai-s3.png', 'mo-coi.png', 'pa-s1.png'],
  'Người sửa được đọc mọi file của quiz kín');
select is((select count(*)::int from public.assets a where a.item_id = tests.id('qs')), 5,
  'select assets: người sửa thấy mọi dòng');
reset role;

-- Tài khoản: phiên thi đã nộp mở ảnh lời giải khi công tắc bật ---------------------------------------

select tests.login('member');
select tests.hdr('203.0.113.23');
select tests.put('ms', public.start_exam(jsonb_build_object(
  'quiz_id', tests.id('qs'), 'client_id', gen_random_uuid(),
  'question_ids', jsonb_build_array(tests.id('s1'), tests.id('s2')))));
reset role;
update public.quizzes set settings = settings || '{"showExplanationInExam":true}'
  where item_id = tests.id('qs');
select tests.login('member');
select is(tests.readable(tests.qs_paths()), array['chung.png', 'de-s1.png', 'pa-s1.png'],
  'Phiên chưa nộp (công tắc bật): mở ảnh đề / phương án của câu trong phiên, chưa mở ảnh lời giải');
select is(tests.exam_readable((tests.get('ms') ->> 'session_id')::uuid, null, tests.qs_paths()),
  array['de-s1.png', 'pa-s1.png'],
  'readable_exam_assets: phiên chưa nộp mở ảnh đề / phương án của câu trong phiên (035), chưa mở lời giải');
reset role;
update public.quizzes set settings = settings || '{"showExplanationInExam":false}'
  where item_id = tests.id('qs');

select tests.login('member');
select is(tests.e(tests.q(format('select public.submit_exam(%L)', jsonb_build_object(
            'session_id', tests.get('ms') -> 'session_id',
            'answers', jsonb_build_array(jsonb_build_object('q', tests.id('s1'), 'c', 'b')))))),
  'ok', 'Nộp phiên (chỉ trả lời s1, s2 bỏ trống)');
select is(tests.readable(tests.qs_paths()), array['chung.png', 'de-s1.png', 'pa-s1.png'],
  'Đã nộp nhưng công tắc tắt: không mở ảnh lời giải');
select is(tests.exam_readable((tests.get('ms') ->> 'session_id')::uuid, null, tests.qs_paths()),
  array['de-s1.png', 'pa-s1.png'], 'readable_exam_assets: công tắc tắt → không có ảnh lời giải');
reset role;

update public.quizzes set settings = settings || '{"showExplanationInExam":true}'
  where item_id = tests.id('qs');

select tests.login('member');
select is(tests.readable(tests.qs_paths()),
  array['chung.png', 'de-s1.png', 'giai-s1.png', 'giai-s2.png', 'pa-s1.png'],
  'Công tắc bật: mở ảnh lời giải của MỌI câu trong lần nộp (kể cả s2 bỏ trống), không mở s3 ngoài lần nộp');
select is((select array_agg(a.name order by a.name) from public.assets a where a.item_id = tests.id('qs')),
  array['de-s1.png', 'giai-s1.png', 'giai-s2.png', 'pa-s1.png'],
  'select assets theo cùng luật');
select is(tests.exam_readable((tests.get('ms') ->> 'session_id')::uuid, null, tests.qs_paths()),
  array['chung.png', 'de-s1.png', 'giai-s1.png', 'giai-s2.png', 'pa-s1.png'],
  'readable_exam_assets (tài khoản, không bí mật): ảnh đề + ảnh lời giải của câu được lộ');
select is((select array_agg(e ->> 'name' order by e ->> 'name')
           from jsonb_array_elements(public.get_lesson(tests.id('la')) -> 'assets') as e),
  array['de-s1.png', 'giai-s1.png'], 'get_lesson theo cùng luật (ảnh đã mở cho người này)');
reset role;

select tests.login('m2');
select is(tests.readable(tests.qs_paths()), array['chung.png'],
  'Tài khoản khác (chưa có phiên nào) không đọc được ảnh của quiz kín');
select is(tests.exam_readable((tests.get('ms') ->> 'session_id')::uuid, null, tests.qs_paths()),
  '{}'::text[], 'readable_exam_assets với phiên của người khác → rỗng');
reset role;

-- Khách: bí mật phiên --------------------------------------------------------------------------

select tests.login('guest');
select tests.hdr('203.0.113.24');
select tests.put('gs', public.start_exam(jsonb_build_object(
  'quiz_id', tests.id('qs'), 'secret', tests.secret('g1'),
  'question_ids', jsonb_build_array(tests.id('s2'), tests.id('s3')))));
select is(tests.exam_readable((tests.get('gs') ->> 'session_id')::uuid, tests.secret('g1'), tests.qs_paths()),
  '{}'::text[], 'Khách: phiên chưa nộp → rỗng');
select is(tests.e(tests.q(format('select public.submit_exam(%L)', jsonb_build_object(
            'session_id', tests.get('gs') -> 'session_id', 'secret', tests.secret('g1'),
            'answers', jsonb_build_array(jsonb_build_object('q', tests.id('s3'), 'c', 'a')))))),
  'ok', 'Khách nộp phiên');
select is(tests.exam_readable((tests.get('gs') ->> 'session_id')::uuid, tests.secret('g1'), tests.qs_paths()),
  array['giai-s2.png', 'giai-s3.png'],
  'Khách đúng bí mật, công tắc bật: ảnh lời giải của các câu trong lần nộp');
select is(tests.exam_readable((tests.get('gs') ->> 'session_id')::uuid, tests.secret('sai'), tests.qs_paths()),
  '{}'::text[], 'Khách sai bí mật → rỗng');
select is(tests.exam_readable((tests.get('gs') ->> 'session_id')::uuid, 'khong-hex', tests.qs_paths()),
  '{}'::text[], 'Bí mật sai dạng → rỗng');
select is(tests.exam_readable((tests.get('gs') ->> 'session_id')::uuid, tests.secret('g1'),
                              array[tests.p('qs', 'giai-s2.png')]),
  array['giai-s2.png'], 'Chỉ trả đường dẫn có trong p_paths');
select is(tests.readable(tests.qs_paths()), array['chung.png'],
  'Phiên ẩn danh không mở ảnh qua can_read_content_object (chỉ tài khoản thật)');
reset role;

select tests.login('visitor');
select is(tests.exam_readable((tests.get('gs') ->> 'session_id')::uuid, tests.secret('g1'),
                              array[tests.p('qs', 'giai-s3.png')]),
  array['giai-s3.png'], 'Bí mật là chìa khoá: khách chưa đăng nhập giữ bí mật cũng đọc được');
reset role;

update public.quizzes set settings = settings || '{"showExplanationInExam":false}'
  where item_id = tests.id('qs');
select tests.login('guest');
select is(tests.exam_readable((tests.get('gs') ->> 'session_id')::uuid, tests.secret('g1'), tests.qs_paths()),
  '{}'::text[], 'Tắt công tắc lại → khách không còn đọc được (đọc lúc gọi)');
reset role;
select tests.login('member');
select is(tests.readable(tests.qs_paths()), array['chung.png', 'de-s1.png', 'pa-s1.png'],
  'Tắt công tắc lại → tài khoản cũng không còn đọc được');
reset role;

-- Quiz chuyển sang cho luyện tập: không còn bí mật, ảnh đọc được như mọi mục --------------------

update public.quizzes set settings = '{"modes":["practice","exam"]}' where item_id = tests.id('qs');
select tests.login('m2');
select is(tests.readable(tests.qs_paths()),
  array['chung.png', 'de-s1.png', 'giai-s1.png', 'giai-s2.png', 'giai-s3.png', 'mo-coi.png', 'pa-s1.png'],
  'Quiz cho luyện tập: mọi file đọc được như trước 024');
reset role;
update public.quizzes set settings = '{"modes":["exam"],"examAccountsOnly":false}'
  where item_id = tests.id('qs');

-- Nhân bản: chép đề PDF, đổi tên ảnh trong câu, chép ảnh dùng chung sang không gian khác ----------

select tests.login('owner');
select tests.put('dup', public.duplicate_item(tests.id('qs'), null, null, null));
reset role;

select is((select f.mime || ' ' || f.page_count || ' ' || f.allow_download || ' '
                  || (f.storage_path like tests.id('A')::text || '/' || (tests.get('dup') ->> 'item_id') || '/%-de.pdf')
           from public.item_files f where f.item_id = (tests.get('dup') ->> 'item_id')::uuid),
  'application/pdf 4 false true', 'duplicate_item (cùng không gian) chép đề PDF sang thư mục mục mới');
select ok(exists (select 1 from jsonb_array_elements(tests.get('dup') -> 'file_copies') as c(e)
                  where c.e ->> 'from' = tests.p('qs', 'de.pdf')),
  'file_copies có cặp của đề PDF');
select is((select array_agg(a.name order by a.name) from public.assets a
           where a.item_id = (tests.get('dup') ->> 'item_id')::uuid),
  array['de-s1-2.png', 'giai-s1-2.png', 'giai-s2-2.png', 'giai-s3-2.png', 'pa-s1-2.png'],
  'Ảnh riêng của quiz đổi tên khi chép trong cùng không gian');
select is((select x.stem_md || ' | ' || (x.options -> 0 ->> 'md') || ' | ' || x.explanation_md
           from public.questions x
           where x.quiz_id = (tests.get('dup') ->> 'item_id')::uuid and x.number = 1),
  'Câu zyxtamgiac ![](asset:de-s1-2.png) | A ![](asset:pa-s1-2.png) | Vì ![](asset:giai-s1-2.png) và ![](asset:chung.png)',
  'Câu bản sao gọi tên ảnh mới ở đề / phương án / lời giải (ảnh dùng chung giữ tên)');
select is((select x.explanation_md from public.questions x
           where x.quiz_id = (tests.get('dup') ->> 'item_id')::uuid and x.number = 2),
  'Giải ![](asset:giai-s2-2.png)', 'Lời giải câu 2 đổi theo');
select is((select array_agg(r.name || ':' || r.part order by r.name, r.part)
           from public.question_asset_refs r
           where r.quiz_id = (tests.get('dup') ->> 'item_id')::uuid),
  array['chung.png:explanation', 'de-s1-2.png:stem', 'giai-s1-2.png:explanation',
        'giai-s2-2.png:explanation', 'giai-s3-2.png:explanation', 'pa-s1-2.png:option'],
  'question_asset_refs của bản sao theo tên mới');
select is((select q.settings from public.quizzes q where q.item_id = (tests.get('dup') ->> 'item_id')::uuid),
  '{"modes":["exam"],"examAccountsOnly":false}'::jsonb, 'Bản sao giữ chế độ quiz kín');

select tests.login('owner');
select tests.put('dupb', public.duplicate_item(tests.id('qs'), tests.id('B'), null, null));
reset role;
select is((select array_agg(a.name order by a.name) from public.assets a
           where a.space_id = tests.id('B') and a.item_id is null),
  array['chung.png'], 'Sang không gian khác: chép ảnh dùng chung mà lời giải gọi tới');
select is((select array_agg(a.name order by a.name) from public.assets a
           where a.item_id = (tests.get('dupb') ->> 'item_id')::uuid),
  array['de-s1.png', 'giai-s1.png', 'giai-s2.png', 'giai-s3.png', 'pa-s1.png'],
  'Sang không gian khác: ảnh riêng giữ tên (không trùng)');
select ok(exists (select 1 from public.item_files f
                  where f.item_id = (tests.get('dupb') ->> 'item_id')::uuid
                    and f.storage_path like tests.id('B')::text || '/%'),
  'Sang không gian khác: đề PDF chép vào thư mục của không gian đích');
select is((select count(*)::int from jsonb_array_elements(tests.get('dupb') -> 'file_copies')), 7,
  'file_copies: đề + 5 ảnh riêng + 1 ảnh dùng chung');

-- Ảnh dùng chung cùng tên, khác nội dung ở đích → asset_name_conflict (luật như bài học).
delete from public.assets where space_id = tests.id('B') and name = 'chung.png';
insert into public.assets (space_id, item_id, name, storage_path, mime, size_bytes, width, height, sha256)
values (tests.id('B'), null, 'chung.png', tests.id('B')::text || '/_shared/chung-khac.png', 'image/png',
        100, 10, 10, repeat('ef', 32));
select tests.login('owner');
select is(tests.e(tests.q(format('select public.duplicate_item(%L, %L, %L, null)', tests.id('qs'),
            tests.id('B'), 'qs-lan-hai'))),
  'asset_name_conflict:chung.png', 'Ảnh dùng chung trùng tên khác nội dung → asset_name_conflict');
reset role;

-- Gỡ đề ------------------------------------------------------------------------------------------

select tests.login('owner');
select is(tests.q(format('select public.remove_quiz_paper(%L)', tests.id('qs'))),
  jsonb_build_object('previous_path', tests.p('qs', 'de.pdf')),
  'remove_quiz_paper trả previous_path');
select is(tests.q(format('select public.remove_quiz_paper(%L)', tests.id('qs'))),
  '{"previous_path": null}'::jsonb, 'Gỡ lần nữa: previous_path null');
select is(tests.q(format('select public.get_quiz_content(%L, ''edit'')', tests.id('qs'))) -> 'paper',
  'null'::jsonb, 'Sau khi gỡ: paper null');
select is(tests.e(tests.q(format('select public.remove_quiz_paper(%L)', tests.id('la')))),
  'item_type_mismatch', 'remove_quiz_paper trên bài học → item_type_mismatch');
select is(tests.e(tests.q(format('select public.remove_quiz_paper(%L)', gen_random_uuid()))),
  'not_found', 'remove_quiz_paper id không có → not_found');
select ok(public.trash_item(tests.id('qp')) is not null, 'Chuyển quiz qp vào thùng rác');
select is(tests.e(tests.q(format('select public.remove_quiz_paper(%L)', tests.id('qp')))),
  'in_trash', 'remove_quiz_paper trên quiz trong thùng rác → in_trash');
reset role;
select ok(exists (select 1 from public.item_files f where f.item_id = tests.id('qp')),
  'Quiz trong thùng rác giữ đề');

update public.quizzes set settings = settings || '{"modes":["practice","exam"]}' where item_id = tests.id('qs');
select tests.login('visitor');
select is(jsonb_array_length(public.search_content('zyxtamgiac', null, array['question']) -> 'hits'), 1,
  'Gỡ đề → câu tìm được lại');
reset role;

select * from finish();
rollback;

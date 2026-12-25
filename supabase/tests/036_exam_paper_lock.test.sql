-- 036_exam_paper_lock (D-74): người học chưa mở phiên thi không lấy được chữ, ảnh hay file nào của đề
-- quiz chỉ thi bằng bất kỳ đường nào; quiz cho luyện tập, mục khác và người sửa được giữ nguyên.
begin;

create extension if not exists pgtap with schema extensions;

select * from no_plan();

-- handle_new_user hoãn tới lúc commit; test rollback nên cho chạy ngay.
set constraints auth.on_auth_user_created immediate;

create schema tests;
grant usage on schema tests to anon, authenticated;

create table tests.id (name text primary key, id uuid not null default gen_random_uuid());
insert into tests.id (name) select unnest(array['owner', 'member', 'other', 'A', 'qe', 's1', 's2',
  'e1', 'e2', 'e3', 'c1', 'c2', 'qb', 'sb', 'b1', 'la', 'f1']);
grant select on tests.id to anon, authenticated;
create function tests.id(p_name text) returns uuid language sql stable as $$
  select id from tests.id where name = p_name;
$$;
create function tests.secret(p text) returns text language sql immutable as $$
  select encode(sha256(convert_to(p, 'UTF8')), 'hex');
$$;
create function tests.p(p_file text) returns text language sql stable as $$
  select tests.id('A')::text || '/' || tests.id('qe')::text || '/' || p_file;
$$;
create table tests.kv (k text primary key, v jsonb);
grant select, insert on tests.kv to anon, authenticated;
create function tests.get(p_k text) returns jsonb language sql stable as $$
  select v from tests.kv where k = p_k;
$$;

insert into auth.users (id, instance_id, aud, role, email, raw_app_meta_data, raw_user_meta_data,
                        is_anonymous, created_at, updated_at)
select tests.id(n), '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
       'el-' || n || '@test.local', '{"provisioned_by":"admin"}'::jsonb, '{}'::jsonb, false, now(), now()
from unnest(array['owner', 'member', 'other']) as n;
update public.profiles set role = 'editor' where id = tests.id('owner');

create function tests.login(p_name text) returns void language plpgsql as $$
begin
  if p_name = 'visitor' then
    perform set_config('request.jwt.claims', '{"role":"anon"}', true);
    execute 'set local role anon';
  else
    perform set_config('request.jwt.claims', json_build_object(
      'sub', tests.id(p_name), 'role', 'authenticated', 'is_anonymous', false)::text, true);
    execute 'set local role authenticated';
  end if;
end;
$$;

-- Chữ canh gác có trong đề (SVPAPER…) hoặc đáp án (SVKEY…) của một phản hồi.
create function tests.words(p jsonb) returns text[] language sql immutable as $$
  select coalesce(array_agg(distinct m[1] order by m[1]), '{}')
  from regexp_matches(coalesce(p::text, ''), '(SV(?:PAPER|KEY)[A-Z0-9]+)', 'g') as m;
$$;
create function tests.files(p_session jsonb, p_secret text) returns text[] language sql as $$
  select coalesce(array_agg(regexp_replace(r.p, '^.*/', '') order by regexp_replace(r.p, '^.*/', '')), '{}')
  from unnest(public.readable_exam_assets((p_session ->> 'session_id')::uuid, p_secret,
    array[tests.p('de1.png'), tests.p('de3.png'), tests.p('giai1.png'), tests.p('de.pdf')])) as r(p);
$$;
grant execute on all functions in schema tests to anon, authenticated;

-- qe: chỉ thi, mở cho khách, cố định 60 phút, có đề PDF 3 trang; e1, e2 ở phần 1, e3 ở phần 2.
insert into public.spaces (id, slug, title, visibility, status, owner_id) values
  (tests.id('A'), 'el-a', 'Không gian A', 'public', 'published', tests.id('owner'));
insert into public.items (id, space_id, type, slug, title, status) values
  (tests.id('qe'), tests.id('A'), 'quiz', 'el-qe', 'Đề chỉ thi', 'published');
insert into public.quiz_sections (id, quiz_id, key, title, description, sort_order) values
  (tests.id('s1'), tests.id('qe'), 'p1', 'Phần 1', 'Đoạn văn SVPAPERDESC1', 10),
  (tests.id('s2'), tests.id('qe'), 'p2', 'Phần 2', 'Đoạn văn SVPAPERDESC2', 20);
insert into public.questions (id, quiz_id, section_id, number, type, stem_md, options, answer,
                              explanation_md, tags, difficulty, source_ref, sort_order)
values
  (tests.id('e1'), tests.id('qe'), tests.id('s1'), 1, 'single', 'SVPAPERSTEM1 ![](asset:de1.png)',
   '[{"id":"a","md":"SVPAPEROPT1"},{"id":"b","md":"B"}]', '"b"', 'SVKEYEXPL1 ![](asset:giai1.png)',
   array['dao-ham'], 2, 'SVPAPERSRC1 tr. 1', 10),
  (tests.id('e2'), tests.id('qe'), tests.id('s1'), 2, 'short_text', 'SVPAPERSTEM2', '[]',
   '["SVKEYANS2"]', 'SVKEYEXPL2', '{}', null, null, 20),
  (tests.id('e3'), tests.id('qe'), tests.id('s2'), 1, 'single', 'SVPAPERSTEM3 ![](asset:de3.png)',
   '[{"id":"a","md":"SVPAPEROPT3"},{"id":"b","md":"B"}]', '"a"', null, '{}', null, null, 10);
insert into public.assets (space_id, item_id, name, storage_path, mime, size_bytes)
select tests.id('A'), tests.id('qe'), n, tests.p(n), 'image/png', 100
from unnest(array['de1.png', 'de3.png', 'giai1.png']) as n;
insert into public.item_files (item_id, storage_path, original_name, mime, size_bytes, page_count)
values (tests.id('qe'), tests.p('de.pdf'), 'SVPAPERFILE.pdf', 'application/pdf', 1000, 3);
update public.quizzes set settings =
  '{"modes":["exam"],"examAccountsOnly":false,"defaultTimeMin":60,"timeLocked":true}'
  where item_id = tests.id('qe');

-- qb: cả hai chế độ, có PDF; la: bài học gọi ảnh đề và nhúng câu của qe; f1: mục PDF thường.
insert into public.items (id, space_id, type, slug, title, status) values
  (tests.id('qb'), tests.id('A'), 'quiz', 'el-qb', 'Cả hai', 'published'),
  (tests.id('la'), tests.id('A'), 'lesson', 'el-la', 'Bài học', 'published'),
  (tests.id('f1'), tests.id('A'), 'pdf', 'el-f1', 'Tài liệu', 'published');
insert into public.quiz_sections (id, quiz_id, key, title, sort_order) values
  (tests.id('sb'), tests.id('qb'), 'p1', 'Phần B', 10);
insert into public.questions (id, quiz_id, section_id, number, type, stem_md, options, answer, sort_order)
values (tests.id('b1'), tests.id('qb'), tests.id('sb'), 1, 'single', 'Câu B',
        '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"', 10);
insert into public.item_files (item_id, storage_path, original_name, mime, size_bytes, page_count) values
  (tests.id('qb'), tests.id('A') || '/' || tests.id('qb') || '/qb.pdf', 'qb.pdf', 'application/pdf', 1000, 1),
  (tests.id('f1'), tests.id('A') || '/' || tests.id('f1') || '/f1.pdf', 'f1.pdf', 'application/pdf', 1000, 1);
update public.quizzes set settings = '{"modes":["practice","exam"]}' where item_id = tests.id('qb');
update public.lessons set body_md = '![](asset:de1.png)' where item_id = tests.id('la');

create function tests.try(p_sql text) returns jsonb language plpgsql as $$
declare
  v jsonb;
  v_detail text;
begin
  execute p_sql into v;
  return v;
exception when others then
  get stacked diagnostics v_detail = pg_exception_detail;
  return jsonb_build_object('error', sqlerrm || ':' || coalesce(v_detail, ''));
end;
$$;

-- Mọi đường tới đề của qe mà người gọi thử được: đếm dòng, file, chữ canh gác.
create function tests.probe() returns jsonb language sql as $$
  select jsonb_build_object(
    'questions', (select count(*) from (select stem_md, options from public.questions x
                                        where x.quiz_id = tests.id('qe')) as t),
    'sections', (select count(*) from public.quiz_sections s where s.quiz_id = tests.id('qe')),
    'item_files', (select count(*) from public.item_files f where f.item_id = tests.id('qe')),
    'assets', (select count(*) from public.assets a where a.item_id = tests.id('qe')),
    'files', coalesce((select jsonb_agg(regexp_replace(r.p, '^.*/', '') order by regexp_replace(r.p, '^.*/', ''))
              from unnest(public.readable_content_objects(array[tests.p('de1.png'), tests.p('de3.png'),
                tests.p('giai1.png'), tests.p('de.pdf')])) as r(p)), '[]'),
    'lesson_assets', jsonb_array_length(public.get_lesson(tests.id('la')) -> 'assets'),
    'get_quiz', tests.try(format('select public.get_quiz(%L)', tests.id('qe'))) ->> 'error',
    'content', tests.try(format('select public.get_quiz_content(%L, ''questions'')', tests.id('qe'))) ->> 'error',
    'words', to_jsonb(tests.words(jsonb_build_array(
      tests.try(format('select public.get_quiz(%L)', tests.id('qe'))),
      tests.try(format('select public.get_quiz_content(%L, ''questions'')', tests.id('qe'))),
      tests.try(format('select public.get_quiz_content(%L, ''practice'')', tests.id('qe'))),
      tests.try(format('select public.get_quiz_content(%L, ''edit'')', tests.id('qe'))),
      tests.try(format('select public.export_quiz(%L)', tests.id('qe'))),
      tests.try(format('select public.get_lesson(%L)', tests.id('la'))),
      tests.try('select public.search_content(''SVPAPERSTEM1'', null, null)'),
      tests.try(format('select public.get_embedded_questions(%L, ''[{"item":"el-qe","section":"p1","number":1}]'')',
                       tests.id('la')))))));
$$;
grant execute on all functions in schema tests to anon, authenticated;

create function tests.closed() returns jsonb language sql immutable as $$
  select '{"questions":0,"sections":0,"item_files":0,"assets":0,"files":[],"lesson_assets":0,"words":[],
           "get_quiz":"forbidden:exam_server_only","content":"forbidden:exam_server_only"}'::jsonb;
$$;
grant execute on function tests.closed() to anon, authenticated;

-- Chưa mở phiên: không đường nào ra đề ---------------------------------------------------------------

select tests.login('visitor');
select is(tests.probe(), tests.closed(), 'Khách: mọi đường tới đề đều đóng');
select tests.login('member');
select is(tests.probe(), tests.closed(), 'Thành viên chưa mở phiên: mọi đường tới đề đều đóng');

-- Quiz cho luyện tập và mục PDF: như cũ.
select is((select count(*)::int from public.questions x where x.quiz_id = tests.id('qb')), 1,
  'Quiz cả hai: đọc thẳng câu như cũ');
select is((select count(*)::int from public.quiz_sections s where s.quiz_id = tests.id('qb')), 1,
  'Quiz cả hai: đọc thẳng phần như cũ');
select is((select count(*)::int from public.item_files f where f.item_id in (tests.id('qb'), tests.id('f1'))), 2,
  'PDF của quiz cả hai và của mục PDF: đọc dòng như cũ');
select is(cardinality(public.readable_content_objects(array[
    tests.id('A') || '/' || tests.id('qb') || '/qb.pdf', tests.id('A') || '/' || tests.id('f1') || '/f1.pdf'])), 2,
  'PDF của quiz cả hai và của mục PDF: ký được như cũ');
select is(jsonb_array_length(public.get_quiz_content(tests.id('qb'), 'questions') -> 'questions'), 1,
  'Quiz cả hai: chế độ questions như cũ');
select is(jsonb_array_length(public.get_quiz(tests.id('qb')) -> 'questions'), 1, 'Quiz cả hai: get_quiz như cũ');

-- Người sửa được: đủ mọi thứ.
select tests.login('owner');
select is(tests.probe() - 'words' - 'lesson_assets', '{"questions":3,"sections":2,"item_files":1,"assets":3,
    "files":["de.pdf","de1.png","de3.png","giai1.png"],"get_quiz":null,"content":null}'::jsonb,
  'Người sửa được: không đổi');
select ok(tests.words(public.get_quiz(tests.id('qe'))) @> array['SVPAPERSTEM1', 'SVKEYEXPL1'],
  'Người sửa được: get_quiz đủ đề và đáp án');

-- Có phiên thi: chỉ câu, ảnh, file của phiên ------------------------------------------------------------

select tests.login('member');
insert into tests.kv select 'm', public.start_exam(jsonb_build_object('quiz_id', tests.id('qe'),
  'strict', true, 'client_id', tests.id('c1'), 'question_ids', jsonb_build_array(tests.id('e1'))));
select is(tests.probe() - 'words', tests.closed() - 'words'
    || '{"assets":1,"files":["de.pdf","de1.png"],"lesson_assets":1,"content":null}'::jsonb,
  'Đang thi: ảnh đề của câu trong phiên + PDF; bảng câu hỏi và get_quiz vẫn đóng');
select is(public.get_quiz_content(tests.id('qe'), 'questions'),
  public.get_exam_paper((tests.get('m') ->> 'session_id')::uuid, null) -> 'content',
  'Tab cũ đang thi dở: chế độ questions trả đúng đề của phiên đang mở');
select lives_ok(format('select public.submit_exam(%L)', jsonb_build_object(
    'session_id', tests.get('m') -> 'session_id', 'final', true, 'answers', '[]'::jsonb)), 'Nộp bài');
select is(tests.probe(), tests.closed() || '{"assets":1,"files":["de.pdf","de1.png"],"lesson_assets":1}'::jsonb,
  'Đã nộp: vẫn xem lại được ảnh + PDF của phiên; questions đóng lại');
select is(tests.words(public.get_exam_paper((tests.get('m') ->> 'session_id')::uuid, null)),
  array['SVPAPERDESC1', 'SVPAPERFILE', 'SVPAPEROPT1', 'SVPAPERSRC1', 'SVPAPERSTEM1'],
  'Xem lại bài đã nộp: get_exam_paper vẫn trả đề của phiên');
select tests.login('other');
select is(tests.probe(), tests.closed(), 'Phiên của người này không mở đề cho người khác');

-- Khách có phiên: chỉ đi qua bí mật phiên.
select tests.login('visitor');
insert into tests.kv select 'g', public.start_exam(jsonb_build_object('quiz_id', tests.id('qe'),
  'strict', true, 'paper', true, 'secret', tests.secret('g1'), 'question_ids', jsonb_build_array(tests.id('e1'))));
select is(tests.words(tests.get('g')),
  array['SVPAPERDESC1', 'SVPAPERFILE', 'SVPAPEROPT1', 'SVPAPERSRC1', 'SVPAPERSTEM1'],
  'Khách: start_exam vẫn giao đề của phiên');
select is(tests.probe(), tests.closed(), 'Khách có phiên: các đường khác vẫn đóng');
select is(tests.files(tests.get('g'), tests.secret('g1')), array['de.pdf', 'de1.png'],
  'Khách đúng bí mật: ký được PDF + ảnh đề của phiên');
reset role;

-- Đổi chế độ có hiệu lực ngay.
update public.quizzes set settings = settings || '{"modes":["practice","exam"]}' where item_id = tests.id('qe');
select tests.login('other');
select is((select count(*)::int from public.questions x where x.quiz_id = tests.id('qe')), 3,
  'Bật luyện tập: đề mở lại cho người xem được quiz');
reset role;

-- Quyền ----------------------------------------------------------------------------------------------

select ok(has_function_privilege('anon', 'public.can_read_item_rows(uuid)', 'execute')
          and not has_function_privilege('public', 'public.can_read_item_rows(uuid)', 'execute'),
  'can_read_item_rows cấp cho client (policy gọi), không cấp cho public');
select is((select count(*)::int from pg_policies where schemaname = 'public'
           and policyname in ('questions_select', 'quiz_sections_select', 'item_files_select')
           and qual like '%can_read_item_rows%'), 3, 'Ba policy dùng can_read_item_rows');
select ok(exists (select 1 from public.app_migrations where id = '036_exam_paper_lock'), 'Đã ghi sổ 036');

select * from finish();
rollback;

-- 035_exam_paper_on_start (D-74): đề của quiz chỉ thi giao qua phiên thi. Chế độ `setup` không có chữ
-- nào của đề; start_exam với `paper: true` và get_exam_paper trả đúng các câu của phiên cho đúng người
-- (tài khoản theo uid, khách theo bí mật); readable_exam_assets mở ảnh đề và PDF theo phiên.
begin;

create extension if not exists pgtap with schema extensions;

select * from no_plan();

-- handle_new_user hoãn tới lúc commit; test rollback nên cho chạy ngay.
set constraints auth.on_auth_user_created immediate;

create schema tests;
grant usage on schema tests to anon, authenticated;

create table tests.id (name text primary key, id uuid not null default gen_random_uuid());
insert into tests.id (name) select unnest(array['owner', 'member', 'other', 'A', 'qe', 's1', 's2',
  'e1', 'e2', 'e3', 'c1', 'c2']);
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
       'ep-' || n || '@test.local', '{"provisioned_by":"admin"}'::jsonb, '{}'::jsonb, false, now(), now()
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
  (tests.id('A'), 'ep-a', 'Không gian A', 'public', 'published', tests.id('owner'));
insert into public.items (id, space_id, type, slug, title, status) values
  (tests.id('qe'), tests.id('A'), 'quiz', 'ep-qe', 'Đề chỉ thi', 'published');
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

-- Chế độ setup -----------------------------------------------------------------------------------

select tests.login('visitor');
insert into tests.kv select 'setup', public.get_quiz_content(tests.id('qe'), 'setup');
select is(tests.words(tests.get('setup')), '{}'::text[], 'setup: không có chữ nào của đề hay đáp án');
select ok(tests.get('setup')::text !~ 'stem_md|options|source_ref|"type"|storage_path|asset|description',
  'setup: không có cả tên trường của đề, loại câu, ảnh, đường dẫn PDF');
select is(tests.get('setup') -> 'questions' -> 0, jsonb_build_object(
    'id', tests.id('e1'), 'section_id', tests.id('s1'), 'number', 1, 'tags', '["dao-ham"]'::jsonb,
    'difficulty', 2, 'sort_order', 10),
  'setup: đủ id / phần / số / thẻ / độ khó để chọn câu');
select is(tests.get('setup') #- '{questions}' #- '{sections}' #- '{updated_at}' #- '{settings}',
  jsonb_build_object('item_id', tests.id('qe'), 'language', 'vi', 'exam_accounts_only', false,
    'question_count', 3, 'answers_included', false, 'paper_hidden', true, 'has_paper', true,
    'paper_pages', 3),
  'setup: số câu, có đề PDF mấy trang');
select is(tests.get('setup') #>> '{settings,defaultTimeMin}', '60', 'setup: có cài đặt thời gian');
select is(jsonb_array_length(tests.get('setup') -> 'sections'), 2, 'setup: có tên các phần');
reset role;
update public.items set status = 'draft' where id = tests.id('qe');
select tests.login('visitor');
select throws_ok(format('select public.get_quiz_content(%L, ''setup'')', tests.id('qe')),
  'P0001', 'not_found', 'setup: mục không xem được → not_found');
reset role;
update public.items set status = 'published' where id = tests.id('qe');

-- Tài khoản: start_exam giao đề ----------------------------------------------------------------------

create function tests.start(p_extra jsonb) returns jsonb language sql as $$
  select public.start_exam(jsonb_build_object('quiz_id', tests.id('qe'), 'strict', true,
    'question_ids', jsonb_build_array(tests.id('e2'), tests.id('e1'))) || p_extra);
$$;
grant execute on function tests.start(jsonb) to anon, authenticated;

select tests.login('member');
insert into tests.kv select 'plain', tests.start(jsonb_build_object('client_id', tests.id('c1')));
select ok(not tests.get('plain') ? 'content', 'Không gửi paper: phản hồi y như 030 (frontend cũ)');
insert into tests.kv select 'm', tests.start(jsonb_build_object('client_id', tests.id('c2'), 'paper', true));
select is(tests.words(tests.get('m')),
  array['SVPAPERDESC1', 'SVPAPERFILE', 'SVPAPEROPT1', 'SVPAPERSRC1', 'SVPAPERSTEM1', 'SVPAPERSTEM2'],
  'start_exam paper: đủ đề của câu trong phiên, không có câu / phần ngoài phiên, không có đáp án');
select is((select array_agg(e ->> 'answer') || array_agg(e ->> 'explanation_md')
           from jsonb_array_elements(tests.get('m') #> '{content,questions}') as e),
  array[null, null, null, null]::text[], 'start_exam paper: đáp án và lời giải null');
select is(tests.get('m') #> '{content,assets}' -> 0 ->> 'name', 'de1.png', 'Có ảnh đề của câu trong phiên');
select is(jsonb_array_length(tests.get('m') #> '{content,assets}'), 1, 'Không có ảnh câu khác, ảnh lời giải');
select is(tests.get('m') #>> '{content,paper,storage_path}', tests.p('de.pdf'), 'Có đường dẫn đề PDF');

-- Gửi lại (mất phản hồi): đúng phiên cũ kèm đề, không tốn thêm lượt.
insert into tests.kv select 'again', tests.start(jsonb_build_object('client_id', tests.id('c2'), 'paper', true,
  'question_ids', jsonb_build_array(tests.id('e3'))));
select is((tests.get('again') - 'server_now'), (tests.get('m') - 'server_now'),
  'Gửi lại cùng client_id: cùng phiên, cùng giờ, cùng đề (question_ids mới bị bỏ qua)');
reset role;
select is((select count(*)::int from public.exam_sessions where user_id = tests.id('member')), 2,
  'Gửi lại không tạo thêm phiên');
select is((select sum(n)::int from public.exam_rate where scope = 'quiz_user'), 2,
  'Gửi lại không tính thêm lượt');

-- get_exam_paper: tài khoản theo uid ------------------------------------------------------------------

select tests.login('member');
insert into tests.kv select 'paper', public.get_exam_paper((tests.get('m') ->> 'session_id')::uuid, null);
select is(tests.get('paper') -> 'content', tests.get('m') -> 'content', 'Tải lại trang: cùng đề của phiên');
select is(tests.get('paper') -> 'deadline_at', tests.get('m') -> 'deadline_at', 'Hạn nộp không đổi');
select is(tests.files(tests.get('m'), null), array['de.pdf', 'de1.png'],
  'Đang làm: ký được PDF và ảnh đề của câu trong phiên; không có ảnh câu khác, ảnh lời giải');
select tests.login('other');
select throws_ok(format('select public.get_exam_paper(%L, null)', tests.get('m') ->> 'session_id'),
  'P0001', 'not_found', 'Người khác không lấy được đề bằng id phiên');
select is(tests.files(tests.get('m'), null), '{}'::text[], 'Người khác không ký được file bằng id phiên');
select throws_ok(format('select public.get_exam_paper(%L, null)', gen_random_uuid()),
  'P0001', 'not_found', 'Phiên không có → not_found');

select tests.login('member');
select lives_ok(format('select public.submit_exam(%L)', jsonb_build_object(
    'session_id', tests.get('m') -> 'session_id', 'final', true, 'answers', '[]'::jsonb)), 'Nộp bài');
select is(tests.words(public.get_exam_paper((tests.get('m') ->> 'session_id')::uuid, null)),
  tests.words(tests.get('m')), 'Đã nộp: vẫn lấy lại được đề của phiên, vẫn không có đáp án');
select is(tests.files(tests.get('m'), null), array['de.pdf', 'de1.png'],
  'Đã nộp, công tắc tắt: PDF + ảnh đề, không có ảnh lời giải');
reset role;
update public.quizzes set settings = settings || '{"showExplanationInExam":true}' where item_id = tests.id('qe');
select tests.login('member');
select is(tests.files(tests.get('m'), null), array['de.pdf', 'de1.png', 'giai1.png'],
  'Đã nộp, công tắc bật: thêm ảnh lời giải');
reset role;

-- Khách: theo bí mật phiên ------------------------------------------------------------------------------

select tests.login('visitor');
insert into tests.kv select 'g', tests.start(jsonb_build_object('secret', tests.secret('g1'), 'paper', true));
select is(tests.words(tests.get('g')), tests.words(tests.get('m')), 'Khách: start_exam giao đề');
select is(tests.start(jsonb_build_object('secret', tests.secret('g1'), 'paper', true)) - 'server_now',
  tests.get('g') - 'server_now', 'Khách gửi lại cùng bí mật: cùng phiên, cùng đề');
select is(public.get_exam_paper((tests.get('g') ->> 'session_id')::uuid, tests.secret('g1')) -> 'content',
  tests.get('g') -> 'content', 'Khách lấy lại đề bằng bí mật');
select throws_ok(format('select public.get_exam_paper(%L, %L)', tests.get('g') ->> 'session_id', tests.secret('sai')),
  'P0001', 'not_found', 'Sai bí mật → not_found');
select throws_ok(format('select public.get_exam_paper(%L, null)', tests.get('g') ->> 'session_id'),
  'P0001', 'not_found', 'Không có bí mật → not_found');
select is(tests.files(tests.get('g'), tests.secret('g1')), array['de.pdf', 'de1.png'],
  'Khách đúng bí mật: ký được PDF + ảnh đề');
select is(tests.files(tests.get('g'), tests.secret('sai')), '{}'::text[], 'Khách sai bí mật: không');
reset role;

-- Quyền ----------------------------------------------------------------------------------------------

select ok(has_function_privilege('anon', 'public.get_exam_paper(uuid, text)', 'execute')
          and has_function_privilege('authenticated', 'public.get_exam_paper(uuid, text)', 'execute')
          and not has_function_privilege('public', 'public.get_exam_paper(uuid, text)', 'execute'),
  'get_exam_paper cho anon + authenticated');
select is((select count(*)::int from unnest(array['quiz_setup_json(uuid)', 'exam_paper_json(uuid)']) as f(sig)
           where has_function_privilege('anon', ('public.' || f.sig)::regprocedure, 'execute')
              or has_function_privilege('authenticated', ('public.' || f.sig)::regprocedure, 'execute')), 0,
  'Hàm dựng nội dung không cấp cho client');
select is((select provolatile::text from pg_proc where oid = 'public.get_exam_paper(uuid, text)'::regprocedure),
  'v', 'get_exam_paper volatile: bí mật khách không lên URL');
select ok(exists (select 1 from public.app_migrations where id = '035_exam_paper_on_start'), 'Đã ghi sổ 035');

select * from finish();
rollback;

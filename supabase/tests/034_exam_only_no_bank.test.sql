-- 034_exam_only_no_bank (D-73): quiz chỉ thi không có kho đáp án. my_revealed_answers luôn rỗng,
-- search_content bỏ câu của quiz đó; quiz có luyện tập và trang xem lại bài đã nộp giữ nguyên.
begin;

create extension if not exists pgtap with schema extensions;

select * from no_plan();

-- handle_new_user hoãn tới lúc commit; test rollback nên cho chạy ngay.
set constraints auth.on_auth_user_created immediate;

create schema tests;
grant usage on schema tests to anon, authenticated;

create table tests.id (name text primary key, id uuid not null default gen_random_uuid());
insert into tests.id (name) select unnest(array['owner', 'member', 'A', 'qe', 'qb', 'qd', 'se', 'sb', 'sd', 'e1', 'b1', 'd1']);
grant select on tests.id to anon, authenticated;
create function tests.id(p_name text) returns uuid language sql stable as $$
  select id from tests.id where name = p_name;
$$;

insert into auth.users (id, instance_id, aud, role, email, raw_app_meta_data, raw_user_meta_data,
                        is_anonymous, created_at, updated_at)
select tests.id(n), '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
       'nb-' || n || '@test.local', '{"provisioned_by":"admin"}'::jsonb, '{}'::jsonb, false, now(), now()
from unnest(array['owner', 'member']) as n;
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

-- Quiz có câu khớp chữ tìm, sắp theo slug.
create function tests.found(p_types text[]) returns text[] language sql as $$
  select coalesce(array_agg(h ->> 'item_slug' order by h ->> 'item_slug'), '{}')
  from jsonb_array_elements(public.search_content('zyxkhodapan', null, p_types) -> 'hits') as t(h);
$$;

-- Nộp một bài thi có một câu, trả session_id.
create function tests.take(p_quiz text, p_q text) returns uuid language plpgsql as $$
declare
  v_id uuid;
begin
  v_id := (public.start_exam(jsonb_build_object('quiz_id', tests.id(p_quiz),
    'client_id', gen_random_uuid(), 'question_ids', jsonb_build_array(tests.id(p_q)))) ->> 'session_id')::uuid;
  perform public.submit_exam(jsonb_build_object('session_id', v_id, 'final', true,
    'answers', jsonb_build_array(jsonb_build_object('q', tests.id(p_q), 'c', 'b'))));
  return v_id;
end;
$$;
grant execute on all functions in schema tests to anon, authenticated;

-- qe: chỉ thi; qb: cả hai; qd: không ghi modes (mặc định cả hai). Cả ba bật xem đáp án sau khi nộp.
insert into public.spaces (id, slug, title, visibility, status, owner_id) values
  (tests.id('A'), 'nb-a', 'Không gian A', 'public', 'published', tests.id('owner'));
insert into public.items (id, space_id, type, slug, title, status) values
  (tests.id('qe'), tests.id('A'), 'quiz', 'nb-qe', 'Zyxkhodapan chỉ thi', 'published'),
  (tests.id('qb'), tests.id('A'), 'quiz', 'nb-qb', 'Cả hai', 'published'),
  (tests.id('qd'), tests.id('A'), 'quiz', 'nb-qd', 'Mặc định', 'published');
update public.quizzes set settings = '{"modes":["exam"],"showExplanationInExam":true,"openBank":true}'
  where item_id = tests.id('qe');
update public.quizzes set settings = '{"modes":["practice","exam"],"showExplanationInExam":true}'
  where item_id = tests.id('qb');
update public.quizzes set settings = '{"showExplanationInExam":true}' where item_id = tests.id('qd');
insert into public.quiz_sections (id, quiz_id, key, title, sort_order) values
  (tests.id('se'), tests.id('qe'), 'p1', 'Phần 1', 10),
  (tests.id('sb'), tests.id('qb'), 'p1', 'Phần 1', 10),
  (tests.id('sd'), tests.id('qd'), 'p1', 'Phần 1', 10);
insert into public.questions (id, quiz_id, section_id, number, type, stem_md, options, answer, explanation_md)
select tests.id(v.q), tests.id(v.quiz), tests.id(v.sec), 1, 'single', 'Câu zyxkhodapan của ' || v.quiz,
       '[{"id":"a","md":"A"},{"id":"b","md":"B"}]'::jsonb, '"a"'::jsonb, 'Giải ' || v.q
from (values ('e1', 'qe', 'se'), ('b1', 'qb', 'sb'), ('d1', 'qd', 'sd')) as v(q, quiz, sec);

-- Kho đáp án -----------------------------------------------------------------------------------

create temp table taken (quiz text primary key, session_id uuid);
grant select, insert on taken to authenticated;

select tests.login('member');
insert into taken values ('qe', tests.take('qe', 'e1')), ('qb', tests.take('qb', 'b1'));
select is(public.my_revealed_answers(tests.id('qe')),
  '{"reveal": false, "answers": [], "assets": []}'::jsonb,
  'Quiz chỉ thi: đã nộp, công tắc và openBank đều bật vẫn không trả đáp án nào');
select is(public.my_revealed_answers(tests.id('qb')) -> 'answers',
  jsonb_build_array(jsonb_build_object('q', tests.id('b1'), 'answer', 'a', 'explanation_md', 'Giải b1')),
  'Quiz cả hai: kho vẫn có đáp án của câu đã nộp');
select is(public.get_exam_review((select session_id from taken where quiz = 'qe'), null) #>> '{results,0,answer}',
  'a', 'Xem lại bài đã nộp của quiz chỉ thi vẫn theo công tắc');
select throws_ok(format('select public.get_quiz_content(%L, ''practice'')', tests.id('qe')),
  '42501', 'forbidden', 'Quiz chỉ thi: không xin được bản có đáp án');
reset role;

select tests.login('owner');
select is(public.my_revealed_answers(tests.id('qe')) -> 'reveal', 'false'::jsonb,
  'Người sửa được cũng không lấy đáp án qua đường này (đã có bản edit)');
reset role;

-- Bật lại luyện tập thì kho có lại; tắt thì mất.
update public.quizzes set settings = settings || '{"modes":["practice","exam"]}' where item_id = tests.id('qe');
select tests.login('member');
select is(public.my_revealed_answers(tests.id('qe')) #>> '{answers,0,answer}', 'a',
  'Cho phép luyện tập → kho có lại đáp án câu đã nộp');
select is(tests.found(array['question']), array['nb-qb', 'nb-qd', 'nb-qe'],
  'Cho phép luyện tập → câu tìm được');
reset role;
update public.quizzes set settings = settings || '{"modes":["exam"]}' where item_id = tests.id('qe');

-- Tìm kiếm -------------------------------------------------------------------------------------

select tests.login('visitor');
select is(tests.found(array['question']), array['nb-qb', 'nb-qd'],
  'Khách: câu của quiz chỉ thi không lên kết quả; quiz cả hai và quiz không ghi modes vẫn có');
select is(tests.found(array['quiz']), array['nb-qe'], 'Quiz chỉ thi vẫn tìm được theo tên');
reset role;
select tests.login('owner');
select is(tests.found(array['question']), array['nb-qb', 'nb-qd'], 'Chủ không gian: cũng vậy');
reset role;

-- Quyền ----------------------------------------------------------------------------------------

select ok(not has_function_privilege('anon', 'public.my_revealed_answers(uuid)', 'execute')
          and has_function_privilege('authenticated', 'public.my_revealed_answers(uuid)', 'execute')
          and has_function_privilege('anon', 'public.search_content(text, uuid, text[], integer, integer)', 'execute'),
  'Quyền gọi hàm giữ nguyên');
select ok(exists (select 1 from public.app_migrations where id = '034_exam_only_no_bank'), 'Đã ghi sổ 034');

select * from finish();
rollback;

-- 037_exam_history (D-75): my_exam_history chỉ trả bài đã nộp của chính người gọi, ở quiz còn xem được,
-- mới nộp trước, không kèm câu hỏi / lựa chọn / đáp án. Mỗi bài trong danh sách mở lại được bằng
-- get_exam_paper + get_exam_review; người khác thì không.
begin;

create extension if not exists pgtap with schema extensions;

select * from no_plan();

-- handle_new_user hoãn tới lúc commit; test rollback nên cho chạy ngay.
set constraints auth.on_auth_user_created immediate;

create schema tests;
grant usage on schema tests to anon, authenticated;

create table tests.id (name text primary key, id uuid not null default gen_random_uuid());
insert into tests.id (name) select unnest(array['owner', 'member', 'other', 'A', 'M', 'q1', 'q2', 'q3',
  'sec1', 'sec2', 'sec3', 'x1', 'x2', 'x3', 'old', 'new', 'open', 'hers', 'm2', 'm3', 'none']);
grant select on tests.id to anon, authenticated;
create function tests.id(p_name text) returns uuid language sql stable as $$
  select id from tests.id where name = p_name;
$$;

insert into auth.users (id, instance_id, aud, role, email, raw_app_meta_data, raw_user_meta_data,
                        is_anonymous, created_at, updated_at)
select tests.id(n), '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
       'eh-' || n || '@test.local', '{"provisioned_by":"admin"}'::jsonb, '{}'::jsonb, false, now(), now()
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
-- Tên các bài trong một kết quả, theo thứ tự trả về.
create function tests.names(p jsonb) returns text[] language sql stable as $$
  select coalesce(array_agg(n.name order by r.o), '{}')
  from jsonb_array_elements(p -> 'sessions') with ordinality as r(e, o)
  join tests.id n on n.id = (r.e ->> 'session_id')::uuid;
$$;
grant execute on all functions in schema tests to anon, authenticated;

-- A công khai (q1 chỉ thi, q2 cả hai); M riêng tư, chỉ thành viên (q3).
insert into public.spaces (id, slug, title, visibility, status, owner_id) values
  (tests.id('A'), 'eh-a', 'Không gian A', 'public', 'published', tests.id('owner')),
  (tests.id('M'), 'eh-m', 'Không gian M', 'private', 'published', tests.id('owner'));
insert into public.space_members (space_id, user_id) values (tests.id('M'), tests.id('member'));
insert into public.items (id, space_id, type, slug, title, status) values
  (tests.id('q1'), tests.id('A'), 'quiz', 'eh-q1', 'Đề một', 'published'),
  (tests.id('q2'), tests.id('A'), 'quiz', 'eh-q2', 'Đề hai', 'published'),
  (tests.id('q3'), tests.id('M'), 'quiz', 'eh-q3', 'Đề ba', 'published');
insert into public.quiz_sections (id, quiz_id, key, title, sort_order)
select tests.id('sec' || n), tests.id('q' || n), 'p1', 'Phần 1', 10 from generate_series(1, 3) as n;
insert into public.questions (id, quiz_id, section_id, number, type, stem_md, options, answer,
                              explanation_md, sort_order)
select tests.id('x' || n), tests.id('q' || n), tests.id('sec' || n), 1, 'single', 'SVSTEM',
       '[{"id":"a","md":"SVOPT"},{"id":"b","md":"B"}]', '"b"', 'SVEXPL', 10
from generate_series(1, 3) as n;
update public.quizzes set settings = '{"modes":["exam"],"showExplanationInExam":false}'
  where item_id = tests.id('q1');

-- open: chưa nộp; hers: của người khác.
insert into public.exam_sessions (id, quiz_id, user_id, client_id, question_ids, started_at, submitted_at,
                                  duration_s, results, correct, wrong, blank, total, auto_submitted)
select tests.id(s), tests.id(q), tests.id(u), gen_random_uuid(), array[tests.id(x)],
       now() - interval '9 days', t, case when t is not null then 65 end,
       case when t is not null
         then jsonb_build_array(jsonb_build_object('q', tests.id(x), 'c', 'b', 'ok', true)) end,
       case when t is not null then 1 else 0 end, 0, 0, case when t is not null then 1 else 0 end, s = 'old'
from (values
  ('old', 'q1', 'member', 'x1', now() - interval '5 days'),
  ('new', 'q1', 'member', 'x1', now() - interval '1 day'),
  ('open', 'q1', 'member', 'x1', null),
  ('hers', 'q1', 'other', 'x1', now() - interval '2 days'),
  ('m2', 'q2', 'member', 'x2', now() - interval '3 days'),
  ('m3', 'q3', 'member', 'x3', now() - interval '2 days')) as v(s, q, u, x, t);

-- Danh sách ----------------------------------------------------------------------------------------

select tests.login('member');
select is(tests.names(public.my_exam_history(tests.id('q1'))), array['new', 'old'],
  'một quiz: chỉ bài đã nộp của mình, mới nộp trước');
select is(tests.names(public.my_exam_history()), array['new', 'm3', 'm2', 'old'],
  'không truyền quiz: bài ở mọi quiz còn xem được');
select is(public.my_exam_history(tests.id('q1')) -> 'sessions' -> 1, jsonb_build_object(
    'session_id', tests.id('old'), 'quiz_id', tests.id('q1'), 'item_slug', 'eh-q1', 'title', 'Đề một',
    'space_slug', 'eh-a', 'space_title', 'Không gian A', 'submitted_at', now() - interval '5 days',
    'score_pct', 100, 'correct', 1, 'wrong', 0, 'blank', 0, 'total', 1, 'duration_s', 65,
    'late', false, 'auto_submitted', true, 'time_unverified', false),
  'một dòng: đúng các trường này, không có câu hỏi, lựa chọn hay đáp án');
select is(tests.names(public.my_exam_history(null, 2)), array['new', 'm3'], 'p_limit: các bài mới nhất');
select is(public.my_exam_history(null, 2) -> 'total', '4'::jsonb, 'total đếm cả bài không nằm trong danh sách');
select is(jsonb_array_length(public.my_exam_history(null, 0) -> 'sessions'), 1, 'p_limit nhỏ nhất là 1');
select is(jsonb_array_length(public.my_exam_history(null, null) -> 'sessions'), 4, 'p_limit null: mặc định');
select throws_ok(format('select public.my_exam_history(%L)', tests.id('none')), 'P0001', 'not_found',
  'quiz không tồn tại: not_found');

-- Mở lại từng bài ----------------------------------------------------------------------------------

select is(public.get_exam_paper(tests.id('old')) #>> '{content,questions,0,stem_md}', 'SVSTEM',
  'bài cũ của quiz chỉ thi: lấy lại được đề');
select is(public.get_exam_review(tests.id('old')) -> 'results',
  jsonb_build_array(jsonb_build_object('q', tests.id('x1'), 'c', 'b')),
  'công tắc tắt: xem lại chỉ có lựa chọn');

select tests.login('other');
select is(tests.names(public.my_exam_history()), array['hers'], 'người khác chỉ thấy bài của họ');
select throws_ok(format('select public.get_exam_paper(%L)', tests.id('old')), 'P0001', 'not_found',
  'người khác không mở được đề của bài đó');
select throws_ok(format('select public.get_exam_review(%L)', tests.id('old')), 'P0001', 'not_found',
  'người khác không xem lại được bài đó');
select throws_ok(format('select public.my_exam_history(%L)', tests.id('q3')), 'P0001', 'not_found',
  'quiz không xem được: not_found');

-- Mất quyền / thùng rác -----------------------------------------------------------------------------

reset role;
delete from public.space_members where space_id = tests.id('M') and user_id = tests.id('member');
select tests.login('owner');
select public.trash_item(tests.id('q2'));
reset role;
select tests.login('member');
select is(tests.names(public.my_exam_history()), array['new', 'old'],
  'không còn là thành viên, mục vào thùng rác: bài ở đó không hiện');
select is(public.my_exam_history() -> 'total', '2'::jsonb, 'total cũng không đếm các bài đó');

select public.delete_my_progress(tests.id('q1'));
select is(public.my_exam_history(tests.id('q1')), '{"total": 0, "sessions": []}'::jsonb,
  'xoá tiến độ của quiz: danh sách trống');

-- Khách --------------------------------------------------------------------------------------------

select tests.login('visitor');
select throws_ok('select public.my_exam_history()', '42501', null, 'khách không gọi được');
reset role;
select set_config('request.jwt.claims', json_build_object(
  'sub', tests.id('other'), 'role', 'authenticated', 'is_anonymous', true)::text, true);
set local role authenticated;
select throws_ok('select public.my_exam_history()', '42501', 'forbidden', 'phiên ẩn danh: forbidden');

reset role;
select ok(exists (select 1 from public.app_migrations where id = '037_exam_history'), 'Đã ghi sổ 037');
select * from finish();
rollback;

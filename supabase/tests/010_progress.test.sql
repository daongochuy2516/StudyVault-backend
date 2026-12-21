-- P5-11: tiến độ học (010_progress). RLS chỉ chủ sở hữu hoặc admin đọc, không ai ghi thẳng;
-- RPC chỉ cho tài khoản thật; submit_attempt chấm lại ở server (không tin điểm client gửi),
-- idempotent theo client_id, bỏ qua câu không thuộc quiz, giới hạn kích thước; câu sai còn lại,
-- đánh dấu, xoá danh sách câu sai, gộp dữ liệu khách, vị trí đọc, tổng quan, thống kê admin;
-- xoá tài khoản / câu hỏi là xoá theo.
-- Đặc tả: docs/project/baseline/06-data-model.md §6, §8; 04-access-control.md; 10 §4; D-20.
-- Không phụ thuộc bảng của 009 (mục loại lesson chèn được dù 009 đã chạy hay chưa).
begin;

create extension if not exists pgtap with schema extensions;

select * from no_plan();

-- handle_new_user hoãn tới lúc commit; test rollback nên cho chạy ngay.
set constraints auth.on_auth_user_created immediate;

-- Trợ giúp ---------------------------------------------------------------------------

create schema tests;
grant usage on schema tests to anon, authenticated;

create function tests.new_user(p_email text, p_anon boolean default false)
returns uuid language plpgsql as $$
declare
  v uuid := gen_random_uuid();
begin
  insert into auth.users (id, instance_id, aud, role, email, raw_app_meta_data, is_anonymous,
                          created_at, updated_at)
  values (v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', p_email,
          case when p_anon then '{}'::jsonb else '{"provisioned_by":"admin"}'::jsonb end,
          p_anon, now(), now());
  return v;
end;
$$;

create function tests.act_as(p_uid uuid, p_anon boolean default false)
returns void language plpgsql as $$
begin
  if p_uid is null then
    perform set_config('request.jwt.claims', '{"role":"anon"}', true);
    execute 'set local role anon';
  else
    perform set_config('request.jwt.claims',
      json_build_object('sub', p_uid, 'role', 'authenticated', 'is_anonymous', p_anon)::text, true);
    execute 'set local role authenticated';
  end if;
end;
$$;

create function tests.affected(p_sql text) returns int language plpgsql as $$
declare
  n int;
begin
  execute p_sql;
  get diagnostics n = row_count;
  return n;
end;
$$;

-- Chạy một câu SQL trả jsonb; lỗi thì trả {"error": ..., "detail": ...} thay vì làm hỏng cả file.
create function tests.try_json(p_sql text) returns jsonb language plpgsql as $$
declare
  v jsonb;
  v_detail text;
begin
  execute p_sql into v;
  return v;
exception when others then
  get stacked diagnostics v_detail = pg_exception_detail;
  return jsonb_build_object('error', sqlerrm, 'detail', v_detail);
end;
$$;

-- Chạy một câu SQL; trả 'ok' hoặc '<thông báo lỗi>:<detail>'.
create function tests.reason(p_sql text) returns text language plpgsql as $$
declare
  v_detail text;
begin
  execute p_sql;
  return 'ok';
exception when others then
  get stacked diagnostics v_detail = pg_exception_detail;
  return sqlerrm || ':' || coalesce(v_detail, '');
end;
$$;

-- Danh tính ----------------------------------------------------------------------------

create table tests.who (name text primary key, id uuid, anon boolean not null);
insert into tests.who values
  ('visitor', null, false),
  ('anon_s', tests.new_user(null, true), true),
  ('a', tests.new_user('a@progress.test'), false),
  ('b', tests.new_user('b@progress.test'), false),
  ('c', tests.new_user('c@progress.test'), false),
  ('r', tests.new_user('r@progress.test'), false),
  ('disabled', tests.new_user('disabled@progress.test'), false),
  ('admin', tests.new_user('admin@progress.test'), false);

update public.profiles set role = 'admin' where email = 'admin@progress.test';
update public.profiles set disabled = true where email = 'disabled@progress.test';

create function tests.uid(p_name text) returns uuid language sql stable as $$
  select id from tests.who where name = p_name;
$$;

create function tests.login(p_name text) returns void language sql as $$
  select tests.act_as(w.id, w.anon) from tests.who w where w.name = p_name;
$$;

-- Id có tên (không gian, mục, câu, client_id) -------------------------------------------

create table tests.ids (name text primary key, id uuid not null default gen_random_uuid());
insert into tests.ids (name)
select n from unnest(array[
  'sp_pub', 'sp_priv', 'sp_pwl',
  'Q', 'Q2', 'D', 'P', 'W', 'L', 'K', 'BIG',
  'q1', 'q2', 'q3', 'q4', 'q5', 'q6', 'q7', 'q8', 'q9',
  'c1', 'c2', 'c3', 'c4', 'cb', 'cd', 'cm', 'cx',
  'e1', 'e2', 'e3', 'e4', 'e5', 'e6', 'e7', 'big', 'r1', 'r2']) as n;

create function tests.id(p_name text) returns uuid language sql stable as $$
  select id from tests.ids where name = p_name;
$$;

-- Không gian: công khai, riêng tư, mật khẩu (thành viên cũng phải nhập mật khẩu).
insert into public.spaces (id, slug, title, visibility, status, members_skip_password) values
  (tests.id('sp_pub'), 'pg-pub', 'Không gian công khai', 'public', 'draft', true),
  (tests.id('sp_priv'), 'pg-priv', 'Không gian riêng', 'private', 'draft', true),
  (tests.id('sp_pwl'), 'pg-pwl', 'Không gian mật khẩu', 'password', 'draft', false);
insert into public.space_secrets (space_id, password_hash)
values (tests.id('sp_pwl'), extensions.crypt('dung-roi', extensions.gen_salt('bf', 4)));
update public.spaces set password_version = 1 where id = tests.id('sp_pwl');
update public.spaces set status = 'published'
where id in (tests.id('sp_pub'), tests.id('sp_priv'), tests.id('sp_pwl'));

insert into public.items (id, space_id, type, slug, title, status, sort_order) values
  (tests.id('Q'), tests.id('sp_pub'), 'quiz', 'quiz-q', 'Quiz Q', 'published', 10),
  (tests.id('Q2'), tests.id('sp_pub'), 'quiz', 'quiz-q2', 'Quiz Q2', 'published', 20),
  (tests.id('D'), tests.id('sp_pub'), 'quiz', 'quiz-d', 'Quiz nháp', 'draft', 30),
  (tests.id('L'), tests.id('sp_pub'), 'lesson', 'bai-l', 'Bài L', 'published', 40),
  (tests.id('K'), tests.id('sp_pub'), 'link', 'link-k', 'Link K', 'published', 50),
  (tests.id('BIG'), tests.id('sp_pub'), 'quiz', 'quiz-big', 'Quiz lớn', 'published', 60),
  (tests.id('P'), tests.id('sp_priv'), 'quiz', 'quiz-p', 'Quiz riêng', 'published', 10),
  (tests.id('W'), tests.id('sp_pwl'), 'quiz', 'quiz-w', 'Quiz mật khẩu', 'published', 10);

insert into public.quiz_sections (quiz_id, key, title, sort_order) values
  (tests.id('Q'), 's1', 'Phần 1', 10),
  (tests.id('Q'), 's2', 'Phần 2', 20),
  (tests.id('Q2'), 's1', 'Phần 1', 10),
  (tests.id('BIG'), 's1', 'Phần 1', 10),
  (tests.id('D'), 's1', 'Phần 1', 10),
  (tests.id('P'), 's1', 'Phần 1', 10),
  (tests.id('W'), 's1', 'Phần 1', 10);

create function tests.sec(p_quiz text, p_key text) returns uuid language sql stable as $$
  select s.id from public.quiz_sections s where s.quiz_id = tests.id(p_quiz) and s.key = p_key;
$$;

insert into public.questions (id, section_id, number, type, stem_md, options, answer, sort_order)
values
  (tests.id('q1'), tests.sec('Q', 's1'), 1, 'single', 'Câu một',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"', 10),
  (tests.id('q2'), tests.sec('Q', 's1'), 2, 'multiple', 'Câu hai',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"},{"id":"c","md":"C"}]', '["a","c"]', 20),
  (tests.id('q3'), tests.sec('Q', 's2'), 1, 'true_false', 'Câu ba',
   '[{"id":"a","md":"Đúng"},{"id":"b","md":"Sai"}]', '"b"', 10),
  (tests.id('q4'), tests.sec('Q', 's2'), 2, 'short_text', 'Câu bốn', '[]', '["Hồ Chí Minh"]', 20),
  (tests.id('q5'), tests.sec('Q2', 's1'), 1, 'single', 'Câu Q2',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"', 10),
  (tests.id('q6'), tests.sec('P', 's1'), 1, 'single', 'Câu riêng',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"', 10),
  (tests.id('q7'), tests.sec('D', 's1'), 1, 'single', 'Câu nháp',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"', 10),
  (tests.id('q8'), tests.sec('W', 's1'), 1, 'single', 'Câu mật khẩu',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"', 10),
  (tests.id('q9'), tests.sec('Q2', 's1'), 2, 'single', 'Câu Q2 số hai',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"b"', 20);

-- Quiz 2001 câu (vượt giới hạn 2000 câu mỗi lượt khi gửi nhiều phần).
insert into public.questions (section_id, number, type, stem_md, options, answer, sort_order)
select tests.sec('BIG', 's1'), g, 'single', 'Câu ' || g, '[{"id":"a","md":"A"},{"id":"b","md":"B"}]',
       '"a"', g
from generate_series(1, 2001) as g;

-- Payload gồm n câu đầu (hoặc từ câu thứ p_from) của quiz lớn, trả lời "a".
create function tests.big_answers(p_from int, p_n int) returns jsonb language sql stable as $$
  select jsonb_agg(jsonb_build_object('q', x.id, 'c', 'a') order by x.number)
  from public.questions x
  where x.section_id = tests.sec('BIG', 's1') and x.number between p_from and p_from + p_n - 1;
$$;

-- Payload submit_attempt.
create function tests.ans(p_q text, p_c jsonb) returns jsonb language sql stable as $$
  select jsonb_build_object('q', tests.id(p_q), 'c', p_c);
$$;

create function tests.pl(p_quiz text, p_client text, p_mode text, p_final boolean,
                         variadic p_answers jsonb[]) returns jsonb language sql stable as $$
  select jsonb_build_object('quiz_id', tests.id(p_quiz), 'client_id', tests.id(p_client),
                            'mode', p_mode, 'final', p_final, 'config', '{"count": null}'::jsonb,
                            'answers', to_jsonb(p_answers), 'duration_s', 60,
                            'started_at', now() - interval '5 minutes');
$$;

create function tests.submit(p jsonb) returns jsonb language sql as $$
  select tests.try_json(format('select public.submit_attempt(%L::jsonb)', p));
$$;

create function tests.submit_err(p jsonb) returns text language sql as $$
  select tests.reason(format('select public.submit_attempt(%L::jsonb)', p));
$$;

create function tests.call(p_sql text) returns jsonb language sql as $$
  select tests.try_json(p_sql);
$$;

-- Tra cứu bỏ qua RLS (security definer), dùng được dưới mọi danh tính.
create function tests.stat(p_user text, p_q text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('seen', s.seen, 'correct', s.correct, 'wrong', s.wrong,
                            'last_ok', s.last_ok, 'flagged', s.flagged)
  from public.question_stats s
  where s.user_id = tests.uid(p_user) and s.question_id = tests.id(p_q);
$$;

create function tests.attempt(p_client text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select to_jsonb(a) from public.attempts a where a.client_id = tests.id(p_client);
$$;

create function tests.rows_of(p_user text) returns int
language sql stable security definer set search_path = '' as $$
  select ((select count(*) from public.attempts where user_id = tests.uid(p_user))
          + (select count(*) from public.question_stats where user_id = tests.uid(p_user))
          + (select count(*) from public.lesson_progress where user_id = tests.uid(p_user)))::int;
$$;

create function tests.elem(p_arr jsonb, p_item text) returns jsonb language sql immutable as $$
  select e from jsonb_array_elements(p_arr) as a(e) where e ->> 'item_id' = p_item limit 1;
$$;

create table tests.res (name text primary key, v jsonb);

grant select on all tables in schema tests to anon, authenticated;
grant insert on tests.res to anon, authenticated;
grant execute on all functions in schema tests to anon, authenticated;

-- Cấu trúc, quyền bảng và hàm ---------------------------------------------------------------

select has_table('public', 'attempts', 'Có bảng attempts');
select has_table('public', 'question_stats', 'Có bảng question_stats');
select has_table('public', 'lesson_progress', 'Có bảng lesson_progress');

select ok(c.relrowsecurity, format('%s bật RLS', c.relname))
from pg_class c
where c.oid in ('public.attempts'::regclass, 'public.question_stats'::regclass,
                'public.lesson_progress'::regclass)
order by c.relname;

select policies_are('public', 'attempts', array['attempts_select'], 'attempts chỉ có policy đọc');
select policies_are('public', 'question_stats', array['question_stats_select'],
  'question_stats chỉ có policy đọc');
select policies_are('public', 'lesson_progress', array['lesson_progress_select'],
  'lesson_progress chỉ có policy đọc');

select ok(has_table_privilege('authenticated', t, 'select'), format('authenticated đọc được %s', t))
from unnest(array['public.attempts', 'public.question_stats', 'public.lesson_progress']) as t;
select ok(not has_table_privilege('authenticated', t, p),
          format('authenticated không %s thẳng %s', p, t))
from unnest(array['public.attempts', 'public.question_stats', 'public.lesson_progress']) as t
cross join unnest(array['insert', 'update', 'delete', 'truncate']) as p;
select ok(not has_table_privilege('anon', t, 'select'), format('anon không đọc %s', t))
from unnest(array['public.attempts', 'public.question_stats', 'public.lesson_progress']) as t;

select ok(has_function_privilege('authenticated', f, 'execute')
          and not has_function_privilege('anon', f, 'execute'),
          format('Chỉ authenticated gọi được %s', f))
from unnest(array[
  'public.submit_attempt(jsonb)', 'public.my_quiz_summary(uuid)',
  'public.my_wrong_questions(uuid)', 'public.toggle_flag(uuid, boolean)',
  'public.reset_my_wrong(uuid)', 'public.delete_my_progress(uuid)',
  'public.import_guest_progress(jsonb)', 'public.save_lesson_progress(uuid, jsonb, boolean)',
  'public.my_lesson_progress(uuid)', 'public.my_progress()', 'public.user_progress(uuid)',
  'public.my_space_progress(uuid)', 'public.quiz_stats(uuid)']) as f;

select ok(not has_function_privilege('authenticated', f, 'execute')
          and not has_function_privilege('anon', f, 'execute'),
          format('Client không gọi được hàm phụ %s', f))
from unnest(array[
  'public.progress_require_account()', 'public.progress_normalize_text(text)',
  'public.progress_grade(text, jsonb, jsonb)', 'public.progress_score_pct(integer, integer)',
  'public.progress_wrong_ids(uuid, uuid)', 'public.progress_overview(uuid)']) as f;

select ok(exists (select 1 from public.app_migrations where id = '010_progress'), '010 đã ghi sổ');

-- Hàm chấm (giống engine/grade.ts) ----------------------------------------------------------

select is(public.progress_normalize_text(E'  Hồ   CHÍ\tMinh  Đà '), 'ho chi minh da',
  'Chuẩn hoá: bỏ dấu, đ → d, gộp khoảng trắng, chữ thường');
select is(public.progress_grade(c.t, c.ans::jsonb, c.ch::jsonb), c.expect, c.descr)
from (values
  ('single', '"a"', '"a"', true, 'single đúng'),
  ('single', '"a"', '"b"', false, 'single sai'),
  ('single', '"a"', '["a"]', true, 'single nhận mảng một phần tử'),
  ('single', '"a"', '["a","b"]', false, 'single chọn hai: sai'),
  ('single', '"a"', 'null', null, 'null = bỏ trống'),
  ('single', '"a"', '"  "', null, 'chuỗi trắng = bỏ trống'),
  ('multiple', '["a","c"]', '["c","a"]', true, 'multiple đủ, khác thứ tự: đúng'),
  ('multiple', '["a","c"]', '["a"]', false, 'multiple thiếu: sai'),
  ('multiple', '["a","c"]', '["a","b","c"]', false, 'multiple thừa: sai'),
  ('multiple', '["a"]', '"a"', true, 'multiple nhận chuỗi = tập một phần tử'),
  ('multiple', '["a","c"]', '[]', null, 'mảng rỗng = bỏ trống'),
  ('true_false', '"b"', '"b"', true, 'true_false đúng'),
  ('short_text', '["Hồ Chí Minh"]', '" ho chi   MINH "', true, 'short_text so không dấu'),
  ('short_text', '["Hồ Chí Minh"]', '"Hà Nội"', false, 'short_text sai'),
  ('short_text', '["Hồ Chí Minh"]', '["Hồ Chí Minh"]', false, 'short_text nhận mảng: sai'),
  ('short_text', '["x"]', E'"\u0301"', false, 'short_text chỉ còn dấu rời: sai, không khớp rỗng'),
  ('single', '"a"', '123', false, 'kiểu lạ: sai')
) as c(t, ans, ch, expect, descr);
select is(public.progress_score_pct(c.ok, c.total), c.expect, c.descr)
from (values
  (1, 3, 33, 'score_pct làm tròn'),
  (0, 0, 0, 'score_pct total 0 = 0'),
  (199, 200, 99, 'score_pct 199/200 = 99 (100 chỉ khi đúng hết, giống scorePercent)'),
  (1, 201, 1, 'score_pct 1/201 = 1 (0 chỉ khi không đúng câu nào)'),
  (200, 200, 100, 'score_pct đúng hết = 100'),
  (0, 5, 0, 'score_pct không đúng câu nào = 0')
) as c(ok, total, expect, descr);

-- Khách, phiên ẩn danh, tài khoản bị khoá ----------------------------------------------------

select tests.login('visitor');
select throws_ok(format('select public.submit_attempt(%L::jsonb)',
                        tests.pl('Q', 'cx', 'exam', true, tests.ans('q1', '"a"'))),
  '42501', null, 'Khách (anon) không gọi được submit_attempt');
select throws_ok('select public.my_progress()', '42501', null, 'Khách không gọi được my_progress');
select throws_ok('select count(*) from public.attempts', '42501', null, 'Khách không đọc attempts');
select throws_ok('select count(*) from public.question_stats', '42501', null,
  'Khách không đọc question_stats');
select throws_ok('select count(*) from public.lesson_progress', '42501', null,
  'Khách không đọc lesson_progress');
reset role;

select tests.login(w.name)
from tests.who w where w.name = 'anon_s';
select is(tests.submit_err(tests.pl('Q', 'cx', 'exam', true, tests.ans('q1', '"a"'))),
  'forbidden:', 'Phiên ẩn danh: submit_attempt forbidden');
select is(tests.submit_err('{}'::jsonb), 'forbidden:',
  'Phiên ẩn danh: forbidden trước cả kiểm payload (không lộ gì)');
select is(tests.reason(format('select public.toggle_flag(%L)', tests.id('q1'))), 'forbidden:',
  'Phiên ẩn danh: toggle_flag forbidden');
select is(tests.reason(format($$ select public.save_lesson_progress(%L, '{"ratio":0.1}') $$,
                              tests.id('L'))), 'forbidden:',
  'Phiên ẩn danh: save_lesson_progress forbidden');
select is(tests.reason('select public.my_progress()'), 'forbidden:', 'Phiên ẩn danh: my_progress forbidden');
select is(tests.reason(format('select public.my_quiz_summary(%L)', tests.id('Q'))), 'forbidden:',
  'Phiên ẩn danh: my_quiz_summary forbidden');
select is(tests.reason($$ select public.import_guest_progress('{"quizzes":[]}') $$), 'forbidden:',
  'Phiên ẩn danh: import_guest_progress forbidden');
select is(tests.reason(format('select public.quiz_stats(%L)', tests.id('Q'))), 'forbidden:',
  'Phiên ẩn danh: quiz_stats forbidden');
select is(tests.reason('select public.reset_my_wrong()'), 'forbidden:',
  'Phiên ẩn danh: reset_my_wrong forbidden');
select is(tests.reason('select public.delete_my_progress()'), 'forbidden:',
  'Phiên ẩn danh: delete_my_progress forbidden');
select is((select count(*)::int from public.attempts), 0, 'Phiên ẩn danh không thấy dòng attempts nào');
reset role;

select tests.login('disabled');
select is(tests.submit_err(tests.pl('Q', 'cx', 'exam', true, tests.ans('q1', '"a"'))),
  'forbidden:', 'Tài khoản bị khoá: submit_attempt forbidden');
select is(tests.reason(format('select public.toggle_flag(%L)', tests.id('q1'))), 'forbidden:',
  'Tài khoản bị khoá: toggle_flag forbidden');
select is(tests.reason(format($$ select public.save_lesson_progress(%L, '{"ratio":0.1}') $$,
                              tests.id('L'))), 'forbidden:',
  'Tài khoản bị khoá: save_lesson_progress forbidden');
select is(tests.reason('select public.my_progress()'), 'forbidden:', 'Tài khoản bị khoá: my_progress forbidden');
reset role;

select is((select count(*)::int from public.attempts where client_id = tests.id('cx')), 0,
  'Không ai trong số trên ghi được lượt nào');

-- submit_attempt: chấm lại ở server ----------------------------------------------------------

select tests.login('a');
-- Client gửi điểm giả và ok giả: bị bỏ qua. Câu lạ và câu của quiz khác: bỏ qua.
insert into tests.res values ('c1', tests.submit(
  tests.pl('Q', 'c1', 'practice', true,
           tests.ans('q1', '"b"') || '{"ok": true}'::jsonb,
           tests.ans('q2', '["c","a"]'),
           tests.ans('q3', 'null') || '{"f": true}'::jsonb,
           tests.ans('q4', '"  ho chi   minh "'),
           jsonb_build_object('q', gen_random_uuid(), 'c', 'a'),
           tests.ans('q5', '"a"'))
  || '{"correct": 99, "score_pct": 100, "total": 1}'::jsonb));
reset role;

select is((select v - 'attempt_id' - 'results' from tests.res where name = 'c1'),
  '{"final": true, "replayed": false, "correct": 2, "wrong": 1, "blank": 1, "total": 4, "score_pct": 50}'::jsonb,
  'Nộp: server tự chấm (2 đúng, 1 sai, 1 trống / 4), bỏ qua điểm client gửi');
select is(jsonb_array_length((select v -> 'results' from tests.res where name = 'c1')), 4,
  'results chỉ gồm câu thuộc quiz');
select ok((select v -> 'results' from tests.res where name = 'c1')
            @> jsonb_build_array(jsonb_build_object('q', tests.id('q1'), 'ok', false),
                                 jsonb_build_object('q', tests.id('q3'), 'ok', null),
                                 jsonb_build_object('q', tests.id('q4'), 'ok', true)),
  'results: q1 sai (ok giả bị bỏ qua), q3 trống, q4 đúng nhờ chuẩn hoá');
select is((select (v ->> 'attempt_id')::uuid from tests.res where name = 'c1'),
  (tests.attempt('c1') ->> 'id')::uuid, 'attempt_id là id dòng attempts');
select ok(tests.attempt('c1') ->> 'finished_at' is not null, 'Lượt đã nộp có finished_at');
select is(tests.attempt('c1') ->> 'user_id', tests.uid('a')::text, 'Lượt ghi đúng người gọi');
select is((tests.attempt('c1') ->> 'total')::int, 4, 'attempts.total = 4');
select is((tests.attempt('c1') ->> 'duration_s')::int, 60, 'attempts.duration_s theo payload');
select is(tests.attempt('c1') -> 'config', '{"count": null}'::jsonb, 'attempts.config theo payload');
select ok((tests.attempt('c1') -> 'answers')
            @> jsonb_build_array(jsonb_build_object('q', tests.id('q1'), 'c', 'b', 'ok', false, 'f', false),
                                 jsonb_build_object('q', tests.id('q3'), 'c', null, 'ok', null, 'f', true)),
  'answers lưu {q, c, ok, f}');
select is(jsonb_array_length(tests.attempt('c1') -> 'answers'), 4, 'answers không lưu câu bị bỏ qua');
select is(tests.stat('a', 'q1'), '{"seen":1,"correct":0,"wrong":1,"last_ok":false,"flagged":false}'::jsonb,
  'question_stats q1: sai một lần');
select is(tests.stat('a', 'q2'), '{"seen":1,"correct":1,"wrong":0,"last_ok":true,"flagged":false}'::jsonb,
  'question_stats q2: đúng một lần');
select is(tests.stat('a', 'q3'), null::jsonb, 'Câu bỏ trống không tạo dòng question_stats');
select is(tests.stat('a', 'q5'), null::jsonb, 'Câu của quiz khác không tạo dòng question_stats');
select is((select quiz_id from public.question_stats where user_id = tests.uid('a') and question_id = tests.id('q1')),
  tests.id('Q'), 'question_stats.quiz_id lấy từ câu hỏi');

-- Lượt 1 nộp sớm hơn (now() cố định trong transaction test).
update public.attempts set finished_at = now() - interval '2 hours' where client_id = tests.id('c1');

select tests.login('a');
select is(tests.call(format('select public.my_wrong_questions(%L)', tests.id('Q'))),
  jsonb_build_array(tests.id('q1')), 'my_wrong_questions = [q1]');
insert into tests.res values ('c2', tests.submit(
  tests.pl('Q', 'c2', 'practice', true, tests.ans('q1', '"a"'), tests.ans('q2', '["a","c"]'),
           tests.ans('q3', '"b"'), tests.ans('q4', '"Hồ Chí Minh"'))));
select is((select (v ->> 'score_pct')::int from tests.res where name = 'c2'), 100, 'Lượt 2: 100%');
select is(tests.call(format('select public.my_wrong_questions(%L)', tests.id('Q'))), '[]'::jsonb,
  'Làm lại đúng q1: danh sách câu sai rỗng');
reset role;
select is(tests.stat('a', 'q1'), '{"seen":2,"correct":1,"wrong":1,"last_ok":true,"flagged":false}'::jsonb,
  'q1: seen 2, correct 1, wrong 1');
update public.attempts set finished_at = now() - interval '1 hour' where client_id = tests.id('c2');

-- Luyện tập: ghi từng câu (final = false), idempotent theo client_id ----------------------------

select tests.login('a');
insert into tests.res values ('c3a', tests.submit(
  tests.pl('Q', 'c3', 'practice', false, tests.ans('q1', '"b"'))));
insert into tests.res values ('c3b', tests.submit(
  tests.pl('Q', 'c3', 'practice', false, tests.ans('q1', '"b"'))));
insert into tests.res values ('c3c', tests.submit(
  tests.pl('Q', 'c3', 'practice', false, tests.ans('q1', '"a"'))));
reset role;
select is((select v - 'attempt_id' from tests.res where name = 'c3a'),
  jsonb_build_object('final', false, 'replayed', false, 'correct', 0, 'wrong', 1, 'blank', 0,
                     'total', 1, 'score_pct', 0,
                     'results', jsonb_build_array(jsonb_build_object('q', tests.id('q1'), 'ok', false))),
  'Ghi từng câu: kết quả phần đã ghi');
select is((select v from tests.res where name = 'c3b'), (select v from tests.res where name = 'c3a'),
  'Gửi lại cùng câu: cùng kết quả');
select is((select v -> 'results' from tests.res where name = 'c3c'),
  jsonb_build_array(jsonb_build_object('q', tests.id('q1'), 'ok', false)),
  'Đổi đáp án câu đã ghi: giữ lần đầu (câu luyện tập đã khoá)');
select is(tests.stat('a', 'q1'), '{"seen":3,"correct":1,"wrong":2,"last_ok":false,"flagged":false}'::jsonb,
  'Gửi ba lần cùng câu: question_stats chỉ tăng một lần');
select is((select count(*)::int from public.attempts where client_id = tests.id('c3')), 1,
  'Một dòng attempts cho cả lượt');
select ok(tests.attempt('c3') ->> 'finished_at' is null, 'Lượt luyện tập đang làm: finished_at null');

select tests.login('a');
select is(tests.call(format('select public.my_quiz_summary(%L)', tests.id('Q'))) -> 'attempts',
  '2'::jsonb, 'Lượt đang làm dở không tính vào số lượt');
insert into tests.res values ('c3f', tests.submit(
  tests.pl('Q', 'c3', 'practice', true, tests.ans('q1', '"a"'), tests.ans('q2', 'null'),
           tests.ans('q3', '"a"'), tests.ans('q4', '"hồ chí minh"'))));
insert into tests.res values ('c3r', tests.submit(
  tests.pl('Q', 'c3', 'practice', true, tests.ans('q1', '"a"'), tests.ans('q2', '["a","c"]'),
           tests.ans('q3', '"b"'), tests.ans('q4', '"x"'))));
select is(tests.submit_err(tests.pl('Q2', 'c3', 'practice', true, tests.ans('q5', '"a"'))),
  'invalid_input:client_id', 'Cùng client_id với quiz khác: invalid_input');
-- 026 (bước 2): thi của người không sửa được chỉ qua submit_exam, từ chối trước cả kiểm client_id.
select is(tests.submit_err(tests.pl('Q', 'c3', 'exam', true, tests.ans('q1', '"a"'))),
  'forbidden:exam_server_only', 'Thi qua submit_attempt (người học, quiz cho thi): exam_server_only');
reset role;
-- Cùng client_id với chế độ khác: dòng thi có sẵn (ghi thẳng, như lượt thi cũ trước 026).
insert into public.attempts (user_id, quiz_id, client_id, mode)
values (tests.uid('a'), tests.id('Q'), tests.id('cm'), 'exam');
select tests.login('a');
select is(tests.submit_err(tests.pl('Q', 'cm', 'practice', true, tests.ans('q1', '"a"'))),
  'invalid_input:client_id', 'Cùng client_id với chế độ khác: invalid_input');
reset role;
delete from public.attempts where client_id = tests.id('cm');

select is((select v - 'attempt_id' - 'results' from tests.res where name = 'c3f'),
  '{"final": true, "replayed": false, "correct": 1, "wrong": 2, "blank": 1, "total": 4, "score_pct": 25}'::jsonb,
  'Nộp lượt luyện tập: đếm trên câu đã gộp (q1 giữ kết quả đã ghi)');
select ok((select v -> 'results' from tests.res where name = 'c3f')
            @> jsonb_build_array(jsonb_build_object('q', tests.id('q1'), 'ok', false)),
  'results của câu đã ghi lấy từ bản đã lưu');
select ok(tests.attempt('c3') ->> 'finished_at' is not null, 'Nộp: finished_at được đặt');
select is((select v - 'results' from tests.res where name = 'c3r'),
  (select v - 'results' from tests.res where name = 'c3f') || '{"replayed": true}'::jsonb,
  'Gửi lại sau khi nộp: replayed, cùng attempt_id và điểm');
select is(tests.stat('a', 'q4'), '{"seen":3,"correct":3,"wrong":0,"last_ok":true,"flagged":false}'::jsonb,
  'Gửi lại sau khi nộp không đổi question_stats');
select is(tests.stat('a', 'q3'), '{"seen":2,"correct":1,"wrong":1,"last_ok":false,"flagged":false}'::jsonb,
  'q3: đúng rồi sai, còn sai');
select is(tests.stat('a', 'q2'), '{"seen":2,"correct":2,"wrong":0,"last_ok":true,"flagged":false}'::jsonb,
  'q2: bỏ trống lần nộp không tính');

-- Không xem được: not_found -------------------------------------------------------------------

select tests.login('a');
select is(tests.submit_err(tests.pl('D', 'c4', 'exam', true, tests.ans('q7', '"a"'))),
  'not_found:', 'Quiz nháp: not_found');
select is(tests.submit_err(tests.pl('P', 'c4', 'exam', true, tests.ans('q6', '"a"'))),
  'not_found:', 'Quiz trong không gian riêng: not_found');
select is(tests.submit_err(tests.pl('W', 'c4', 'exam', true, tests.ans('q8', '"a"'))),
  'not_found:', 'Quiz trong không gian mật khẩu chưa mở khoá: not_found');
select is(tests.submit_err(jsonb_set(tests.pl('Q', 'c4', 'exam', true, tests.ans('q1', '"a"')),
                                     '{quiz_id}', to_jsonb(gen_random_uuid()))),
  'not_found:', 'Quiz không tồn tại: not_found');
select is(tests.submit_err(jsonb_set(tests.pl('Q', 'c4', 'exam', true, tests.ans('q1', '"a"')),
                                     '{quiz_id}', to_jsonb(tests.id('L')))),
  'not_found:', 'Mục không phải quiz: not_found');
select is((select count(*)::int from public.attempts where client_id = tests.id('c4')), 0,
  'Không lượt nào được ghi khi bị từ chối');
reset role;

select tests.login('admin');
insert into tests.res values ('cd', tests.submit(
  jsonb_set(tests.pl('D', 'cd', 'exam', true, tests.ans('q7', '"a"')) - 'duration_s',
            '{started_at}', '"2000-01-01T00:00:00Z"')));
reset role;
select is((select (v ->> 'correct')::int from tests.res where name = 'cd'), 1, 'Admin làm được quiz nháp');
select is((tests.attempt('cd') ->> 'started_at')::timestamptz, now() - interval '7 days',
  'started_at quá cũ bị kẹp về now() - 7 ngày');
select is((tests.attempt('cd') ->> 'duration_s')::int, 604800,
  'duration_s mặc định = now() - started_at, tối đa 7 ngày');
-- 026 (bước 2): người sửa được vẫn ghi lượt thi qua submit_attempt; dòng và tóm tắt đúng chế độ.
select is(tests.attempt('cd') ->> 'mode', 'exam', 'Lượt thi của người sửa được ghi với mode exam');
select ok(tests.attempt('cd') ->> 'finished_at' is not null, 'Lượt thi của người sửa được đã nộp');
select tests.login('admin');
insert into tests.res values ('cd_sum', tests.call(format('select public.my_quiz_summary(%L)', tests.id('D'))));
reset role;
select is((select jsonb_build_object('attempts', v -> 'attempts', 'best', v -> 'best_score_pct',
                                     'mode', v #> '{last,mode}', 'pct', v #> '{last,score_pct}')
           from tests.res where name = 'cd_sum'),
  '{"attempts": 1, "best": 100, "mode": "exam", "pct": 100}'::jsonb,
  'my_quiz_summary của người sửa được tính lượt thi qua submit_attempt');

-- Giới hạn và dạng payload --------------------------------------------------------------------

select tests.login('a');
select is(tests.submit_err(c.p), c.expect, c.descr)
from (values
  (jsonb_set(tests.pl('Q', 'c4', 'exam', true, tests.ans('q1', '"a"')),
             '{answers}', (select jsonb_agg(jsonb_build_object('q', gen_random_uuid(), 'c', 'a'))
                           from generate_series(1, 2001))),
   'too_large:answers', '2001 câu: too_large'),
  (jsonb_set(tests.pl('Q', 'c4', 'exam', true, tests.ans('q1', '"a"')),
             '{config}', jsonb_build_object('x', repeat('a', 5000))),
   'too_large:config', 'config 5 KB: too_large'),
  (tests.pl('Q', 'c4', 'exam', true, tests.ans('q1', '"a"'))
     || jsonb_build_object('junk', repeat('x', 1000001)),
   'too_large:payload', 'Payload > 1 MB: too_large'),
  (tests.pl('Q', 'c4', 'exam', true, tests.ans('q1', '123')),
   'invalid_input:answer', 'c là số: invalid_input'),
  (tests.pl('Q', 'c4', 'exam', true, tests.ans('q1', to_jsonb(repeat('x', 501)))),
   'invalid_input:answer', 'c dài hơn 500 ký tự: invalid_input'),
  (tests.pl('Q', 'c4', 'exam', true, tests.ans('q2', '["a","b","c","d","e","f","g","h","i","j","k"]')),
   'invalid_input:answer', 'Mảng hơn 10 lựa chọn: invalid_input'),
  (tests.pl('Q', 'c4', 'exam', true, tests.ans('q2', '["a", 1]')),
   'invalid_input:answer', 'Mảng có phần tử không phải chuỗi: invalid_input'),
  (tests.pl('Q', 'c4', 'exam', true, '{"q": "abc", "c": "a"}'::jsonb),
   'invalid_input:answer', 'q không phải uuid: invalid_input'),
  (tests.pl('Q', 'c4', 'exam', true, tests.ans('q1', '"a"') || '{"f": "yes"}'::jsonb),
   'invalid_input:answer', 'f không phải boolean: invalid_input'),
  (tests.pl('Q', 'c4', 'exam', true, '"x"'::jsonb),
   'invalid_input:answer', 'Phần tử không phải object: invalid_input'),
  (tests.pl('Q', 'c4', 'exam', true, tests.ans('q1', '"a"'), tests.ans('q1', '"b"')),
   'invalid_input:duplicate_q', 'Trùng câu: invalid_input'),
  (tests.pl('Q', 'c4', 'exam', true, tests.ans('q1', '"a"')) - 'answers',
   'invalid_input:answers', 'Thiếu answers: invalid_input'),
  (jsonb_set(tests.pl('Q', 'c4', 'exam', true, tests.ans('q1', '"a"')), '{quiz_id}', '"abc"'),
   'invalid_input:quiz_id', 'quiz_id sai dạng: invalid_input'),
  (jsonb_set(tests.pl('Q', 'c4', 'exam', true, tests.ans('q1', '"a"')), '{client_id}', 'null'),
   'invalid_input:client_id', 'Thiếu client_id: invalid_input'),
  (jsonb_set(tests.pl('Q', 'c4', 'exam', true, tests.ans('q1', '"a"')), '{mode}', '"quiz"'),
   'invalid_input:mode', 'mode lạ: invalid_input'),
  (jsonb_set(tests.pl('Q', 'c4', 'exam', true, tests.ans('q1', '"a"')), '{final}', '"yes"'),
   'invalid_input:final', 'final không phải boolean: invalid_input'),
  (jsonb_set(tests.pl('Q', 'c4', 'exam', true, tests.ans('q1', '"a"')), '{config}', '[]'),
   'invalid_input:config', 'config không phải object: invalid_input'),
  (jsonb_set(tests.pl('Q', 'c4', 'exam', true, tests.ans('q1', '"a"')), '{duration_s}', '"60"'),
   'invalid_input:duration_s', 'duration_s là chuỗi: invalid_input'),
  (jsonb_set(tests.pl('Q', 'c4', 'exam', true, tests.ans('q1', '"a"')), '{started_at}', '"hôm qua"'),
   'invalid_input:started_at', 'started_at sai dạng: invalid_input'),
  ('[]'::jsonb, 'invalid_input:payload', 'Payload không phải object: invalid_input')
) as c(p, expect, descr);
select is((select count(*)::int from public.attempts where client_id = tests.id('c4')), 0,
  'Payload sai không ghi gì');
reset role;

-- Kẹp thời lượng, lượt chia nhiều phần, lượt rỗng (người C, quiz Q2 / BIG) --------------------

select tests.login('c');
insert into tests.res values ('e1', tests.submit(
  jsonb_set(tests.pl('Q2', 'e1', 'practice', true, tests.ans('q5', '"a"')), '{duration_s}', '604801'))),
  ('e2', tests.submit(
  jsonb_set(tests.pl('Q2', 'e2', 'practice', true, tests.ans('q5', '"a"')), '{duration_s}', '-5')));
reset role;
select is((tests.attempt('e1') ->> 'duration_s')::int, 604800,
  'duration_s quá 7 ngày: kẹp về 604800, không từ chối (tab để mở lâu vẫn ghi được)');
select is((tests.attempt('e2') ->> 'duration_s')::int, 0, 'duration_s âm: kẹp về 0');

select tests.login('c');
-- Lượt gửi hai phần cùng client_id: phần đầu final = false, phần cuối final = true.
insert into tests.res values ('e3a', tests.submit(
  tests.pl('Q2', 'e3', 'practice', false, tests.ans('q5', '"a"'))));
insert into tests.res values ('e3b', tests.submit(
  tests.pl('Q2', 'e3', 'practice', true, tests.ans('q9', '"a"'))));
reset role;
select is((select v -> 'final' from tests.res where name = 'e3a'), 'false'::jsonb,
  'Gửi phần đầu (final = false): chưa nộp');
select is((select v - 'attempt_id' - 'results' from tests.res where name = 'e3b'),
  '{"final": true, "replayed": false, "correct": 1, "wrong": 1, "blank": 0, "total": 2, "score_pct": 50}'::jsonb,
  'Gửi phần cuối: gộp cả hai phần rồi chấm (1 đúng, 1 sai / 2)');
select is((select count(*)::int from public.attempts where client_id = tests.id('e3')), 1,
  'Lượt chia hai phần vẫn một dòng attempts');

select tests.login('c');
insert into tests.res values ('e4', tests.submit(
  jsonb_set(tests.pl('Q2', 'e4', 'practice', true, tests.ans('q5', '"a"')), '{answers}', '[]')));
insert into tests.res values ('e5', tests.submit(
  tests.pl('Q2', 'e5', 'practice', true, tests.ans('q1', '"a"'))));
insert into tests.res values ('sum_c', tests.call(format('select public.my_quiz_summary(%L)', tests.id('Q2'))));
reset role;
select is((select v - 'attempt_id' - 'results' from tests.res where name = 'e4'),
  '{"final": false, "replayed": false, "correct": 0, "wrong": 0, "blank": 0, "total": 0, "score_pct": 0}'::jsonb,
  'Nộp không có câu nào: không thành lượt đã nộp');
select ok(tests.attempt('e4') ->> 'finished_at' is null, 'Nộp rỗng: finished_at vẫn null');
select is((select (v -> 'final')::text from tests.res where name = 'e5'), 'false',
  'Nộp chỉ gồm câu của quiz khác: không thành lượt đã nộp');
select is((select v -> 'attempts' from tests.res where name = 'sum_c'), '3'::jsonb,
  'Lượt rỗng không vào số lượt (chỉ e1, e2, e3)');
select ok((select (v #>> '{last,total}')::int from tests.res where name = 'sum_c') > 0,
  'Lượt rỗng không thành "lượt gần nhất" 0%');

select tests.login('c');
-- Quiz 2001 câu: 1000 + 1000 câu được, phần thứ ba làm lượt vượt 2000 câu thì từ chối cả phần.
insert into tests.res values ('big1', tests.submit(jsonb_set(
  tests.pl('BIG', 'big', 'practice', false, tests.ans('q5', '"a"')), '{answers}', tests.big_answers(1, 1000))));
insert into tests.res values ('big2', tests.submit(jsonb_set(
  tests.pl('BIG', 'big', 'practice', false, tests.ans('q5', '"a"')), '{answers}', tests.big_answers(1001, 1000))));
select is(tests.submit_err(jsonb_set(
  tests.pl('BIG', 'big', 'practice', true, tests.ans('q5', '"a"')), '{answers}', tests.big_answers(2001, 1))),
  'too_large:answers', 'Lượt gộp quá 2000 câu: too_large');
reset role;
select is((select (v ->> 'total')::int from tests.res where name = 'big2'), 2000,
  'Hai phần 1000 câu: lượt giữ 2000 câu');
select is((tests.attempt('big') ->> 'total')::int, 2000, 'Phần bị từ chối không ghi gì vào lượt');
select ok(tests.attempt('big') ->> 'finished_at' is null, 'Phần bị từ chối không nộp lượt');
select is((select count(*)::int from public.question_stats s
           join public.questions x on x.id = s.question_id
           where s.user_id = tests.uid('c') and x.number = 2001 and s.quiz_id = tests.id('BIG')), 0,
  'Phần bị từ chối không ghi question_stats');

-- Giữ tối đa 20 lượt dở mỗi người ---------------------------------------------------------------

-- C đã có 3 lượt dở (e4, e5, big). Thêm 20 lượt dở cũ (1–20 ngày trước).
insert into public.attempts (user_id, quiz_id, client_id, mode, created_at, updated_at)
select tests.uid('c'), tests.id('Q2'), gen_random_uuid(), 'practice',
       now() - make_interval(days => g), now() - make_interval(days => g)
from generate_series(1, 20) as g;
select tests.login('c');
insert into tests.res values ('e6', tests.submit(
  tests.pl('Q2', 'e6', 'practice', false, tests.ans('q5', '"a"'))));
reset role;
select is((select count(*)::int from public.attempts
           where user_id = tests.uid('c') and finished_at is null), 20,
  'Lượt mới: chỉ giữ 20 lượt dở gần nhất, bỏ lượt dở cũ nhất');
select ok(tests.attempt('e6') is not null and tests.attempt('big') is not null,
  'Lượt dở mới nhất còn nguyên');
select is((select count(*)::int from public.attempts
           where user_id = tests.uid('c') and finished_at is not null), 3,
  'Lượt đã nộp không bị bỏ');

-- Giới hạn số lượt mới mỗi phút -----------------------------------------------------------------

-- R đã tạo 30 lượt trong phút này (lượt r1 còn dở).
insert into public.attempts (user_id, quiz_id, client_id, mode, finished_at)
select tests.uid('r'), tests.id('Q2'), gen_random_uuid(), 'exam', now()
from generate_series(1, 29);
insert into public.attempts (user_id, quiz_id, client_id, mode)
values (tests.uid('r'), tests.id('Q2'), tests.id('r1'), 'practice');
select tests.login('r');
select is(tests.submit_err(tests.pl('Q2', 'r2', 'practice', true, tests.ans('q5', '"a"'))),
  'rate_limited:attempts', 'Lượt mới thứ 31 trong một phút: rate_limited');
insert into tests.res values ('r1', tests.submit(
  tests.pl('Q2', 'r1', 'practice', true, tests.ans('q5', '"a"'))));
reset role;
select is((select (v ->> 'score_pct')::int from tests.res where name = 'r1'), 100,
  'Lượt đã có (cùng client_id) vẫn gửi tiếp được khi bị giới hạn');
select is((select count(*)::int from public.attempts where client_id = tests.id('r2')), 0,
  'Lượt bị giới hạn không được ghi');

-- Dọn lượt dở cũ (pg_cron) --------------------------------------------------------------------

alter table public.attempts disable trigger attempts_set_updated_at;
update public.attempts set updated_at = now() - interval '31 days' where client_id = tests.id('e4');
update public.attempts set updated_at = now() - interval '31 days', finished_at = now() - interval '31 days'
where client_id = tests.id('e1');
alter table public.attempts enable trigger attempts_set_updated_at;
select public.cleanup_progress_data();
select is(tests.attempt('e4'), null::jsonb, 'cleanup_progress_data xoá lượt dở quá 30 ngày');
select ok(tests.attempt('e1') is not null, 'cleanup_progress_data giữ lượt đã nộp');
select ok(tests.attempt('e6') is not null, 'cleanup_progress_data giữ lượt dở còn mới');
select ok(exists (select 1 from cron.job where jobname = 'studyvault-cleanup-progress'
                  and command = 'select public.cleanup_progress_data()'),
  'Có job pg_cron dọn lượt dở');
select ok(not has_function_privilege('authenticated', 'public.cleanup_progress_data()', 'execute'),
  'Client không gọi được cleanup_progress_data');

-- Người B làm một lượt (cho RLS và thống kê) -----------------------------------------------------

select tests.login('b');
insert into tests.res values ('cb', tests.submit(
  tests.pl('Q', 'cb', 'practice', true, tests.ans('q1', '"b"'))));
select is((select (v ->> 'score_pct')::int from tests.res where name = 'cb'), 0, 'B: 0%');
select ok(tests.call(format($$ select public.save_lesson_progress(%L, '{"ratio":0.2}') $$, tests.id('L')))
            ? 'item_id', 'B lưu vị trí đọc');
reset role;

-- Vị trí đọc bài học --------------------------------------------------------------------------

select tests.login('a');
select is(tests.call(format($$ select public.my_lesson_progress(%L) $$, tests.id('L'))), 'null'::jsonb,
  'Chưa đọc: my_lesson_progress = null');
select is(tests.call(format($$ select public.save_lesson_progress(%L, '{"heading":"h2","ratio":0.4}') $$,
                            tests.id('L'))) - 'updated_at',
  jsonb_build_object('item_id', tests.id('L'), 'position', '{"heading":"h2","ratio":0.4}'::jsonb,
                     'completed_at', null),
  'save_lesson_progress lưu vị trí');
select is(tests.call(format('select public.my_lesson_progress(%L)', tests.id('L'))) -> 'position',
  '{"heading":"h2","ratio":0.4}'::jsonb, 'my_lesson_progress đọc lại vị trí');
select ok(tests.call(format('select public.save_lesson_progress(%L, null, true)', tests.id('L')))
            ->> 'completed_at' is not null, 'p_completed true: đặt completed_at');
select is(tests.call(format('select public.my_lesson_progress(%L)', tests.id('L'))) -> 'position',
  '{"heading":"h2","ratio":0.4}'::jsonb, 'p_position null: giữ vị trí cũ');
select ok(tests.call(format($$ select public.save_lesson_progress(%L, '{"ratio":0.5}') $$, tests.id('L')))
            ->> 'completed_at' is not null, 'p_completed null: giữ completed_at');
select ok(tests.call(format('select public.save_lesson_progress(%L, null, false)', tests.id('L')))
            ->> 'completed_at' is null, 'p_completed false: bỏ completed_at');
select is(tests.reason(format('select public.save_lesson_progress(%L, %L::jsonb)', tests.id('L'), c.pos)),
  'invalid_input:position', c.descr)
from (values
  ('{"foo":1}', 'Khoá lạ: invalid_input'),
  ('{"ratio":2}', 'ratio > 1: invalid_input'),
  ('{"ratio":"0.5"}', 'ratio là chuỗi: invalid_input'),
  ('{"page":0}', 'page < 1: invalid_input'),
  ('{"page":1.5}', 'page lẻ: invalid_input'),
  ('{"heading":""}', 'heading rỗng: invalid_input'),
  ('[]', 'Không phải object: invalid_input'),
  (jsonb_build_object('heading', repeat('h', 200), 'x', repeat('y', 900))::text, 'Khoá lạ / quá 1 KB: invalid_input'),
  (jsonb_build_object('heading', repeat('h', 1100))::text, 'Quá 1 KB: invalid_input')
) as c(pos, descr);
select is(tests.reason(format($$ select public.save_lesson_progress(%L, '{"ratio":0.1}') $$, c.id)),
  'not_found:', c.descr)
from (values
  (tests.id('Q'), 'Mục quiz: not_found'),
  (tests.id('K'), 'Mục link: not_found'),
  (gen_random_uuid(), 'Mục không tồn tại: not_found')
) as c(id, descr);
select is(tests.call(format('select public.my_lesson_progress(%L)', tests.id('K'))), 'null'::jsonb,
  'my_lesson_progress mục xem được không có dòng: null');
select is(tests.reason(format('select public.my_lesson_progress(%L)', tests.id('P'))), 'not_found:',
  'my_lesson_progress mục không xem được: not_found');
reset role;

-- RLS ---------------------------------------------------------------------------------------

select tests.login('b');
select is((select count(*)::int from public.attempts where user_id = tests.uid('a')), 0,
  'B không thấy attempts của A');
select is((select count(*)::int from public.question_stats where user_id = tests.uid('a')), 0,
  'B không thấy question_stats của A');
select is((select count(*)::int from public.lesson_progress where user_id = tests.uid('a')), 0,
  'B không thấy lesson_progress của A');
select is((select count(*)::int from public.attempts), 1, 'B chỉ thấy lượt của mình');
reset role;

select tests.login('a');
select is((select count(*)::int from public.attempts), 3, 'A thấy 3 lượt của mình');
select is((select count(*)::int from public.lesson_progress), 1, 'A thấy vị trí đọc của mình');
select throws_ok(format($$ insert into public.attempts (user_id, quiz_id, client_id, mode)
                           values (%L, %L, gen_random_uuid(), 'exam') $$, tests.uid('a'), tests.id('Q')),
  '42501', null, 'A không chèn thẳng attempts');
select throws_ok('update public.attempts set correct = total', '42501', null, 'A không sửa thẳng attempts');
select throws_ok('delete from public.attempts', '42501', null, 'A không xoá thẳng attempts');
select throws_ok(format($$ insert into public.question_stats (user_id, question_id, quiz_id)
                           values (%L, %L, %L) $$, tests.uid('a'), tests.id('q5'), tests.id('Q2')),
  '42501', null, 'A không chèn thẳng question_stats');
select throws_ok('update public.question_stats set last_ok = true', '42501', null,
  'A không sửa thẳng question_stats');
select throws_ok('delete from public.question_stats', '42501', null, 'A không xoá thẳng question_stats');
select throws_ok(format($$ insert into public.lesson_progress (user_id, item_id) values (%L, %L) $$,
                        tests.uid('a'), tests.id('K')),
  '42501', null, 'A không chèn thẳng lesson_progress');
select throws_ok($$ update public.lesson_progress set position = '{}' $$, '42501', null,
  'A không sửa thẳng lesson_progress');
select throws_ok('delete from public.lesson_progress', '42501', null, 'A không xoá thẳng lesson_progress');
reset role;

select tests.login('admin');
select is((select count(*)::int from public.attempts where user_id = tests.uid('a')), 3,
  'Admin đọc được attempts của A');
select ok((select count(*)::int from public.question_stats where user_id = tests.uid('a')) > 0,
  'Admin đọc được question_stats của A');
select is((select count(*)::int from public.lesson_progress where user_id = tests.uid('a')), 1,
  'Admin đọc được lesson_progress của A');
select throws_ok('delete from public.attempts', '42501', null, 'Admin cũng không xoá thẳng attempts');
reset role;

-- Đánh dấu ------------------------------------------------------------------------------------

select tests.login('a');
select is(tests.call(format('select to_jsonb(public.toggle_flag(%L))', tests.id('q2'))), 'true'::jsonb,
  'toggle_flag lần 1: true');
select is(tests.call(format('select to_jsonb(public.toggle_flag(%L))', tests.id('q2'))), 'false'::jsonb,
  'toggle_flag lần 2: false');
select is(tests.call(format('select to_jsonb(public.toggle_flag(%L, true))', tests.id('q2'))), 'true'::jsonb,
  'toggle_flag(true): true');
select is(tests.call(format('select to_jsonb(public.toggle_flag(%L, true))', tests.id('q2'))), 'true'::jsonb,
  'toggle_flag(true) lần nữa: vẫn true (idempotent)');
select is(tests.reason(format('select public.toggle_flag(%L)', tests.id('q6'))), 'not_found:',
  'toggle_flag câu của quiz riêng: not_found');
select is(tests.reason(format('select public.toggle_flag(%L)', tests.id('q7'))), 'not_found:',
  'toggle_flag câu của quiz nháp: not_found');
select is(tests.reason(format('select public.toggle_flag(%L)', gen_random_uuid())), 'not_found:',
  'toggle_flag câu không tồn tại: not_found');
reset role;
select is(tests.stat('a', 'q2') -> 'seen', '2'::jsonb, 'Đánh dấu không đổi seen');

-- Tóm tắt quiz --------------------------------------------------------------------------------

select tests.login('a');
insert into tests.res values ('sum1', tests.call(format('select public.my_quiz_summary(%L)', tests.id('Q'))));
reset role;
select is((select v - 'last' from tests.res where name = 'sum1'),
  jsonb_build_object('quiz_id', tests.id('Q'), 'attempts', 3, 'best_score_pct', 100, 'seen_count', 4,
                     'wrong_ids', jsonb_build_array(tests.id('q1'), tests.id('q3')),
                     'flagged_ids', jsonb_build_array(tests.id('q2'))),
  'my_quiz_summary: số lượt, tốt nhất, câu đã làm, câu sai theo thứ tự quiz, câu đánh dấu');
select is((select (v -> 'last') - 'finished_at' from tests.res where name = 'sum1'),
  jsonb_build_object('attempt_id', tests.attempt('c3') -> 'id', 'mode', 'practice', 'correct', 1,
                     'wrong', 2, 'blank', 1, 'total', 4, 'score_pct', 25),
  'my_quiz_summary.last = lượt nộp gần nhất');

select tests.login('a');
select is(tests.reason(format('select public.my_quiz_summary(%L)', tests.id('P'))), 'not_found:',
  'my_quiz_summary quiz riêng: not_found');
select is(tests.reason(format('select public.my_wrong_questions(%L)', tests.id('D'))), 'not_found:',
  'my_wrong_questions quiz nháp: not_found');
select is(tests.call(format('select public.my_quiz_summary(%L)', tests.id('Q2'))),
  jsonb_build_object('quiz_id', tests.id('Q2'), 'attempts', 0, 'best_score_pct', null, 'last', null,
                     'seen_count', 0, 'wrong_ids', '[]'::jsonb, 'flagged_ids', '[]'::jsonb),
  'my_quiz_summary quiz chưa làm: rỗng');
reset role;

-- Xoá danh sách câu sai -----------------------------------------------------------------------

select tests.login('a');
select is(tests.call(format('select to_jsonb(public.reset_my_wrong(%L))', tests.id('Q'))), '2'::jsonb,
  'reset_my_wrong trả số câu được xoá khỏi danh sách');
select is(tests.call(format('select public.my_wrong_questions(%L)', tests.id('Q'))), '[]'::jsonb,
  'Sau reset: danh sách câu sai rỗng');
reset role;
select is(tests.stat('a', 'q1'), '{"seen":3,"correct":1,"wrong":2,"last_ok":null,"flagged":false}'::jsonb,
  'reset giữ bộ đếm (thống kê admin), chỉ bỏ last_ok');
select is(tests.stat('b', 'q1') -> 'last_ok', 'false'::jsonb, 'reset của A không đụng dữ liệu của B');

-- Gộp dữ liệu khách -----------------------------------------------------------------------------

select tests.login('a');
insert into tests.res values ('imp1', tests.call(format('select public.import_guest_progress(%L::jsonb)',
  jsonb_build_object('quizzes', jsonb_build_array(
    jsonb_build_object('quiz_id', tests.id('Q'), 'wrong', jsonb_build_array(tests.id('q3'), gen_random_uuid()),
                       'flagged', jsonb_build_array(tests.id('q4'))),
    jsonb_build_object('quiz_id', tests.id('P'), 'wrong', jsonb_build_array(tests.id('q6'))))))));
select is((select v from tests.res where name = 'imp1'),
  jsonb_build_object('wrong_added', 1, 'flagged_added', 1, 'skipped_quizzes', 1, 'skipped_ids', 1,
                     'imported_quiz_ids', jsonb_build_array(tests.id('Q'))),
  'import_guest_progress: thêm 1 câu sai, 1 đánh dấu; bỏ qua quiz riêng và id lạ; báo quiz đã nhận');
select is(tests.call(format('select public.my_wrong_questions(%L)', tests.id('Q'))),
  jsonb_build_array(tests.id('q3')), 'Câu sai của khách lên tài khoản');
select is(tests.call(format('select public.import_guest_progress(%L::jsonb)',
  jsonb_build_object('quizzes', jsonb_build_array(
    jsonb_build_object('quiz_id', tests.id('Q'), 'wrong', jsonb_build_array(tests.id('q3')),
                       'flagged', jsonb_build_array(tests.id('q4'))))))),
  jsonb_build_object('wrong_added', 0, 'flagged_added', 0, 'skipped_quizzes', 0, 'skipped_ids', 0,
                     'imported_quiz_ids', jsonb_build_array(tests.id('Q'))),
  'Gộp lại lần nữa: không thêm gì (idempotent)');
select is(tests.call(format('select public.import_guest_progress(%L::jsonb)',
  jsonb_build_object('quizzes', jsonb_build_array(
    jsonb_build_object('quiz_id', tests.id('P'), 'wrong', jsonb_build_array(tests.id('q6'))))))) -> 'imported_quiz_ids',
  '[]'::jsonb, 'Chỉ quiz chưa xem được: imported_quiz_ids rỗng (client giữ câu sai của khách)');
select is(tests.call(format('select public.import_guest_progress(%L::jsonb)',
  jsonb_build_object('quizzes', jsonb_build_array(
    jsonb_build_object('quiz_id', tests.id('Q'), 'wrong', jsonb_build_array(tests.id('q2'))))))) -> 'wrong_added',
  '1'::jsonb, 'Gộp câu server đang ghi đúng: vẫn thành câu sai còn lại (người dùng đã xác nhận)');
select is(tests.reason(format('select public.import_guest_progress(%L::jsonb)', c.p)), c.expect, c.descr)
from (values
  (jsonb_build_object('quizzes', (select jsonb_agg(jsonb_build_object('quiz_id', gen_random_uuid(),
                                                                      'wrong', '[]'::jsonb))
                                  from generate_series(1, 201))),
   'too_large:quizzes', '201 quiz: too_large'),
  (jsonb_build_object('quizzes', jsonb_build_array(jsonb_build_object(
     'quiz_id', tests.id('Q'),
     'wrong', (select jsonb_agg(gen_random_uuid()) from generate_series(1, 10001))))),
   'too_large:ids', 'Hơn 10000 id: too_large'),
  (jsonb_build_object('quizzes', jsonb_build_array(jsonb_build_object(
     'quiz_id', tests.id('Q'), 'wrong', '["abc"]'::jsonb))),
   'invalid_input:ids', 'id không phải uuid: invalid_input'),
  (jsonb_build_object('quizzes', jsonb_build_array(jsonb_build_object(
     'quiz_id', tests.id('Q'), 'wrong', '[]'::jsonb, 'flagged', '[1]'::jsonb))),
   'invalid_input:ids', 'flagged có số: invalid_input'),
  (jsonb_build_object('quizzes', jsonb_build_array(jsonb_build_object('quiz_id', 'x', 'wrong', '[]'::jsonb))),
   'invalid_input:quizzes', 'quiz_id sai dạng: invalid_input'),
  (jsonb_build_object('quizzes', jsonb_build_array(jsonb_build_object('quiz_id', tests.id('Q')))),
   'invalid_input:quizzes', 'Thiếu wrong: invalid_input'),
  ('{}'::jsonb, 'invalid_input:quizzes', 'Thiếu quizzes: invalid_input'),
  ('[]'::jsonb, 'invalid_input:payload', 'Payload không phải object: invalid_input')
) as c(p, expect, descr);
reset role;

-- A từng có tiến độ ở quiz riêng (vd. trước khi bị thu quyền): giữ dữ liệu nhưng A không thấy.
insert into public.question_stats (user_id, question_id, quiz_id, seen, wrong, last_ok)
values (tests.uid('a'), tests.id('q6'), tests.id('P'), 1, 1, false);

-- Tổng quan /me và tiến độ từng người ---------------------------------------------------------

select tests.login('a');
insert into tests.res values ('me', tests.call('select public.my_progress()'));
reset role;
select is((select v ->> 'user_id' from tests.res where name = 'me'), tests.uid('a')::text,
  'my_progress.user_id');
select is(tests.elem((select v -> 'quizzes' from tests.res where name = 'me'), tests.id('Q')::text)
            - 'last_finished_at' - 'last_activity_at',
  jsonb_build_object('item_id', tests.id('Q'), 'item_slug', 'quiz-q', 'title', 'Quiz Q',
                     'space_id', tests.id('sp_pub'), 'space_slug', 'pg-pub',
                     'space_title', 'Không gian công khai', 'question_count', 4, 'attempts', 3,
                     'last_score_pct', 25, 'best_score_pct', 100, 'wrong_remaining', 2, 'flagged', 2),
  'my_progress: quiz Q đủ số liệu');
select is(jsonb_array_length((select v -> 'quizzes' from tests.res where name = 'me')), 1,
  'my_progress chỉ liệt kê quiz xem được (không có quiz riêng)');
select is(tests.elem((select v -> 'lessons' from tests.res where name = 'me'), tests.id('L')::text)
            -> 'position', '{"ratio":0.5}'::jsonb, 'my_progress: bài đang đọc');

select tests.login('b');
select is(tests.reason(format('select public.user_progress(%L)', tests.uid('a'))), 'forbidden:',
  'B xem tiến độ của A: forbidden');
select is(tests.reason(format('select public.user_progress(%L)', gen_random_uuid())), 'forbidden:',
  'B dò id lạ: forbidden (không lộ id nào tồn tại)');
select ok(tests.call(format('select public.user_progress(%L)', tests.uid('b'))) ? 'quizzes',
  'B xem tiến độ của chính mình qua user_progress');
reset role;

select tests.login('admin');
insert into tests.res values ('adm', tests.call(format('select public.user_progress(%L)', tests.uid('a'))));
select is(tests.reason(format('select public.user_progress(%L)', gen_random_uuid())), 'not_found:',
  'Admin: user_progress người không tồn tại: not_found');
select is(tests.reason('select public.user_progress(null)'), 'invalid_input:user_id',
  'user_progress(null): invalid_input');
reset role;
select is((select v ->> 'user_id' from tests.res where name = 'adm'), tests.uid('a')::text,
  'Admin xem được tiến độ của A');
select is(jsonb_array_length((select v -> 'quizzes' from tests.res where name = 'adm')), 2,
  'Admin thấy cả quiz trong không gian riêng');
select is(tests.elem((select v -> 'quizzes' from tests.res where name = 'adm'), tests.id('Q')::text) -> 'attempts',
  '3'::jsonb, 'Admin thấy số lượt của A');

-- Tiến độ trên trang không gian ---------------------------------------------------------------

select tests.login('a');
insert into tests.res values ('sp', tests.call(format('select public.my_space_progress(%L)', tests.id('sp_pub'))));
select is(tests.reason(format('select public.my_space_progress(%L)', tests.id('sp_priv'))), 'not_found:',
  'my_space_progress không gian riêng: not_found');
select is(tests.reason(format('select public.my_space_progress(%L)', tests.id('sp_pwl'))), 'not_found:',
  'my_space_progress không gian mật khẩu chưa mở: not_found');
select is(tests.reason(format('select public.my_space_progress(%L)', gen_random_uuid())), 'not_found:',
  'my_space_progress không gian không tồn tại: not_found');
reset role;
select is((select v -> 'items' from tests.res where name = 'sp'),
  jsonb_build_array(
    jsonb_build_object('item_id', tests.id('Q'), 'type', 'quiz', 'attempts', 3, 'last_score_pct', 25,
                       'best_score_pct', 100, 'wrong_remaining', 2, 'seen_count', 4, 'question_count', 4),
    jsonb_build_object('item_id', tests.id('L'), 'type', 'lesson', 'ratio', 0.5, 'completed_at', null)),
  'my_space_progress: quiz Q và bài L theo thứ tự mục, chỉ mục có tiến độ');

-- Thống kê cho admin --------------------------------------------------------------------------

select tests.login('a');
select is(tests.reason(format('select public.quiz_stats(%L)', tests.id('Q'))), 'forbidden:',
  'Thành viên: quiz_stats forbidden');
select is(tests.reason(format('select public.quiz_stats(%L)', tests.id('P'))), 'not_found:',
  'Thành viên: quiz_stats quiz riêng not_found');
reset role;

select tests.login('admin');
insert into tests.res values ('st', tests.call(format('select public.quiz_stats(%L)', tests.id('Q'))));
select is(tests.reason(format('select public.quiz_stats(%L)', gen_random_uuid())), 'not_found:',
  'Admin: quiz_stats quiz không tồn tại: not_found');
reset role;
select is((select v - 'top_wrong' - 'takers' - 'exam_flags' from tests.res where name = 'st'),
  jsonb_build_object('quiz_id', tests.id('Q'), 'attempts', 4, 'users', 2, 'avg_score_pct', 44),
  'quiz_stats: 4 lượt nộp, 2 người, trung bình (50 + 100 + 25 + 0) / 4 = 44');
select is((select v #> '{top_wrong,0}' from tests.res where name = 'st'),
  jsonb_build_object('question_id', tests.id('q1'), 'section_id', tests.sec('Q', 's1'), 'number', 1,
                     'stem_md', 'Câu một', 'wrong', 3, 'seen', 4, 'users_wrong_remaining', 1),
  'quiz_stats.top_wrong[0] = q1 (A sai 2, B sai 1; còn sai: B)');
select is(jsonb_array_length((select v -> 'takers' from tests.res where name = 'st')), 2,
  'quiz_stats.takers: A và B');
select is((select e - 'last_finished_at' - 'last_activity_at'
           from tests.res r, jsonb_array_elements(r.v -> 'takers') as t(e)
           where r.name = 'st' and e ->> 'user_id' = tests.uid('a')::text),
  jsonb_build_object('user_id', tests.uid('a'), 'display_name', 'a', 'email', 'a@progress.test',
                     'attempts', 3, 'last_score_pct', 25, 'best_score_pct', 100, 'wrong_remaining', 2),
  'quiz_stats.takers: dòng của A');

-- Xoá dữ liệu của tôi -------------------------------------------------------------------------

select tests.login('a');
select is(tests.call(format('select public.delete_my_progress(%L)', tests.id('Q'))),
  '{"attempts": 3, "question_stats": 4, "lesson_progress": 0}'::jsonb,
  'delete_my_progress(Q) xoá lượt và thống kê của quiz Q');
select is(tests.call(format('select public.my_quiz_summary(%L)', tests.id('Q'))) -> 'attempts', '0'::jsonb,
  'Sau khi xoá: không còn lượt nào');
select is(tests.call('select public.delete_my_progress()'),
  '{"attempts": 0, "question_stats": 1, "lesson_progress": 1}'::jsonb,
  'delete_my_progress() xoá phần còn lại (kể cả mục không còn xem được)');
reset role;
select is(tests.rows_of('a'), 0, 'A không còn dòng tiến độ nào');
select ok(tests.rows_of('b') > 0, 'Dữ liệu của B còn nguyên');

-- Xoá theo (cascade) ------------------------------------------------------------------------

select is((select count(*)::int from public.question_stats where question_id = tests.id('q1')), 1,
  'Trước khi xoá câu: B có thống kê q1');
delete from public.questions where id = tests.id('q1');
select is((select count(*)::int from public.question_stats where question_id = tests.id('q1')), 0,
  'Xoá câu hỏi xoá luôn question_stats của câu đó');

select is((select count(*)::int from public.attempts where user_id = tests.uid('b'))
          + (select count(*)::int from public.lesson_progress where user_id = tests.uid('b')), 2,
  'Trước khi xoá tài khoản: B có lượt làm và vị trí đọc');
insert into public.question_stats (user_id, question_id, quiz_id, flagged)
values (tests.uid('b'), tests.id('q2'), tests.id('Q'), true);
delete from auth.users where id = tests.uid('b');
select is(tests.rows_of('b'), 0, 'Xoá tài khoản xoá sạch attempts, question_stats, lesson_progress (DoD)');

delete from public.items where id = tests.id('D');
select is((select count(*)::int from public.attempts where quiz_id = tests.id('D')), 0,
  'Xoá mục quiz xoá luôn các lượt làm');

select * from finish();
rollback;

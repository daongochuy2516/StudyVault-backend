-- P6-12 / P6-11: ôn tập ngắt quãng (013_srs). Trigger question_stats_srs tính lịch SM-2 chấm nhị
-- phân (D-38): dãy khoảng 1 → 6 → 15 khi ôn đúng hạn, ôn sớm không tiến, sai thì về đầu và hệ số
-- dễ có sàn 1.3, dòng của toggle_flag không có lịch, gộp dữ liệu khách, một lượt submit_attempt
-- tiến mỗi câu tối đa một lần (D-32), INSERT … ON CONFLICT không làm rò dòng đề xuất; RPC
-- my_due_summary / my_due_questions / my_review_status chỉ cho tài khoản thật, không thấy dòng của
-- người khác, bỏ mục đã xoá mềm / không xem được. Cuối file: bộ mẫu chấm chung với
-- src/features/quiz/engine/gradeParity.test.ts của repo frontend (bản sao nguyên văn khối JSON giữa
-- hai dấu $fixture$ ở src/test/fixtures/grade-parity.json; npm run check:parity so hai bản).
-- Đặc tả: docs/project/baseline/06-data-model.md §6, §8; 12-decisions.md D-38.
-- Lưu ý: now() cố định trong một transaction, nên "thời gian trôi" = đặt due_at về quá khứ.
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

create table tests.who (name text primary key, id uuid, anon boolean not null);
insert into tests.who values
  ('visitor', null, false),
  ('anon_s', tests.new_user(null, true), true),
  ('a', tests.new_user('a@srs.test'), false),
  ('b', tests.new_user('b@srs.test'), false),
  ('c', tests.new_user('c@srs.test'), false),
  ('d', tests.new_user('d@srs.test'), false),
  ('e', tests.new_user('e@srs.test'), false),
  ('disabled', tests.new_user('disabled@srs.test'), false),
  ('admin', tests.new_user('admin@srs.test'), false);

update public.profiles set role = 'admin' where email = 'admin@srs.test';
update public.profiles set disabled = true where email = 'disabled@srs.test';

create function tests.uid(p_name text) returns uuid language sql stable as $$
  select id from tests.who where name = p_name;
$$;

create function tests.login(p_name text) returns void language sql as $$
  select tests.act_as(w.id, w.anon) from tests.who w where w.name = p_name;
$$;

create table tests.ids (name text primary key, id uuid not null default gen_random_uuid());
insert into tests.ids (name)
select n from unnest(array[
  'sp_pub', 'sp_priv', 'sp_pwl', 'sp_gone',
  'Q', 'Q2', 'D', 'P', 'W', 'T', 'S', 'E', 'L',
  'q1', 'q2', 'q3', 'q4', 'q5', 'q6', 'q7', 'q8', 'qt', 'qs',
  'c1', 'c2', 'c3', 'c4', 'g1', 'g2', 'pb1', 'pb2', 'x1']) as n;

create function tests.id(p_name text) returns uuid language sql stable as $$
  select id from tests.ids where name = p_name;
$$;

insert into public.spaces (id, slug, title, visibility, status, members_skip_password) values
  (tests.id('sp_pub'), 'srs-pub', 'Không gian công khai', 'public', 'draft', true),
  (tests.id('sp_priv'), 'srs-priv', 'Không gian riêng', 'private', 'draft', true),
  (tests.id('sp_pwl'), 'srs-pwl', 'Không gian mật khẩu', 'password', 'draft', false),
  (tests.id('sp_gone'), 'srs-gone', 'Không gian sẽ xoá', 'public', 'draft', true);
insert into public.space_secrets (space_id, password_hash)
values (tests.id('sp_pwl'), extensions.crypt('dung-roi', extensions.gen_salt('bf', 4)));
update public.spaces set password_version = 1 where id = tests.id('sp_pwl');
update public.spaces set status = 'published'
where id in (tests.id('sp_pub'), tests.id('sp_priv'), tests.id('sp_pwl'), tests.id('sp_gone'));

insert into public.items (id, space_id, type, slug, title, status, sort_order) values
  (tests.id('Q'), tests.id('sp_pub'), 'quiz', 'quiz-q', 'Quiz Q', 'published', 10),
  (tests.id('Q2'), tests.id('sp_pub'), 'quiz', 'quiz-q2', 'Quiz Q2', 'published', 20),
  (tests.id('D'), tests.id('sp_pub'), 'quiz', 'quiz-d', 'Quiz nháp', 'draft', 30),
  (tests.id('T'), tests.id('sp_pub'), 'quiz', 'quiz-t', 'Quiz sẽ vào thùng rác', 'published', 40),
  (tests.id('E'), tests.id('sp_pub'), 'quiz', 'quiz-e', 'Quiz chưa ôn', 'published', 50),
  (tests.id('L'), tests.id('sp_pub'), 'lesson', 'bai-l', 'Bài L', 'published', 60),
  (tests.id('P'), tests.id('sp_priv'), 'quiz', 'quiz-p', 'Quiz riêng', 'published', 10),
  (tests.id('W'), tests.id('sp_pwl'), 'quiz', 'quiz-w', 'Quiz mật khẩu', 'published', 10),
  (tests.id('S'), tests.id('sp_gone'), 'quiz', 'quiz-s', 'Quiz trong không gian sẽ xoá', 'published', 10);

insert into public.quiz_sections (quiz_id, key, title, sort_order)
select tests.id(n), 's1', 'Phần 1', 10 from unnest(array['Q', 'Q2', 'D', 'T', 'E', 'P', 'W', 'S']) as n;
insert into public.quiz_sections (quiz_id, key, title, sort_order)
values (tests.id('Q'), 's2', 'Phần 2', 20);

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
  (tests.id('qt'), tests.sec('T', 's1'), 1, 'single', 'Câu thùng rác',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"', 10),
  (tests.id('qs'), tests.sec('S', 's1'), 1, 'single', 'Câu không gian xoá',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"', 10);

create function tests.ans(p_q text, p_c jsonb) returns jsonb language sql stable as $$
  select jsonb_build_object('q', tests.id(p_q), 'c', p_c);
$$;

create function tests.pl(p_quiz text, p_client text, p_mode text, p_final boolean,
                         variadic p_answers jsonb[]) returns jsonb language sql stable as $$
  select jsonb_build_object('quiz_id', tests.id(p_quiz), 'client_id', tests.id(p_client),
                            'mode', p_mode, 'final', p_final, 'config', '{}'::jsonb,
                            'answers', to_jsonb(p_answers), 'duration_s', 60,
                            'started_at', now() - interval '5 minutes');
$$;

create function tests.submit(p jsonb) returns jsonb language sql as $$
  select tests.try_json(format('select public.submit_attempt(%L::jsonb)', p));
$$;

create function tests.call(p_sql text) returns jsonb language sql as $$
  select tests.try_json(p_sql);
$$;

-- Lịch ôn của một dòng (bỏ qua RLS). due = số giây từ now() tới due_at (null khi chưa có lịch).
create function tests.st(p_user text, p_q text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
           'correct', s.correct, 'wrong', s.wrong, 'reps', s.srs_reps,
           'iv', s.srs_interval_days, 'ease', round(s.srs_ease::numeric, 2),
           'due', extract(epoch from s.due_at - now())::int)
  from public.question_stats s
  where s.user_id = tests.uid(p_user) and s.question_id = tests.id(p_q);
$$;

-- "Thời gian trôi": đưa due_at về quá khứ (cột SRS không làm trigger chạy).
create function tests.past(p_user text, p_q text) returns void
language sql security definer set search_path = '' as $$
  update public.question_stats set due_at = now() - interval '1 minute'
  where user_id = tests.uid(p_user) and question_id = tests.id(p_q);
$$;

create function tests.set_due(p_user text, p_q text, p_offset interval) returns void
language sql security definer set search_path = '' as $$
  update public.question_stats set due_at = case when p_offset is null then null else now() + p_offset end
  where user_id = tests.uid(p_user) and question_id = tests.id(p_q);
$$;

-- Ghi thẳng bộ đếm như RPC của 010 (để thử trigger độc lập với submit_attempt).
create function tests.bump(p_user text, p_q text, p_dc int, p_dw int) returns void
language sql security definer set search_path = '' as $$
  update public.question_stats set correct = correct + p_dc, wrong = wrong + p_dw
  where user_id = tests.uid(p_user) and question_id = tests.id(p_q);
$$;

-- Tạo dòng không có lịch (0 / 0, như toggle_flag) cho người p_user, câu p_q.
create function tests.seed(p_user text, p_q text) returns void
language sql security definer set search_path = '' as $$
  insert into public.question_stats (user_id, question_id, quiz_id)
  select tests.uid(p_user), x.id, x.quiz_id from public.questions x where x.id = tests.id(p_q);
$$;

create function tests.ids_of(variadic p_names text[]) returns jsonb language sql stable as $$
  select coalesce(jsonb_agg(tests.id(n) order by o), '[]'::jsonb)
  from unnest(p_names) with ordinality as u(n, o);
$$;

-- Bỏ oldest_due_at (thời điểm) và tổng (kiểm riêng) để so phần còn lại của my_due_summary.
create function tests.strip(p jsonb) returns jsonb language sql immutable as $$
  select coalesce(jsonb_agg(e - 'oldest_due_at' - 'total_due' - 'total_quizzes' order by o), '[]'::jsonb)
  from jsonb_array_elements(p) with ordinality as a(e, o);
$$;

grant select on all tables in schema tests to anon, authenticated;
grant execute on all functions in schema tests to anon, authenticated;

-- Cấu trúc, ràng buộc, quyền --------------------------------------------------------------

select has_column('public', 'question_stats', 'srs_ease', 'Có cột srs_ease');
select has_column('public', 'question_stats', 'srs_interval_days', 'Có cột srs_interval_days');
select has_column('public', 'question_stats', 'srs_reps', 'Có cột srs_reps');
select col_type_is('public', 'question_stats', 'srs_ease', 'real', 'srs_ease là real');
select col_type_is('public', 'question_stats', 'srs_interval_days', 'integer', 'srs_interval_days là int');
select col_type_is('public', 'question_stats', 'srs_reps', 'integer', 'srs_reps là int');
select col_not_null('public', 'question_stats', c, c || ' not null')
from unnest(array['srs_ease', 'srs_interval_days', 'srs_reps']) as c;
select col_default_is('public', 'question_stats', 'srs_ease', '2.5', 'srs_ease mặc định 2.5');
select col_default_is('public', 'question_stats', 'srs_interval_days', '0', 'srs_interval_days mặc định 0');
select col_default_is('public', 'question_stats', 'srs_reps', '0', 'srs_reps mặc định 0');

select has_trigger('public', 'question_stats', 'question_stats_srs', 'Có trigger question_stats_srs');
select ok((select t.tgtype & 2 = 2 and t.tgtype & 4 = 4 and t.tgtype & 16 = 16 and t.tgtype & 8 = 0
           from pg_trigger t where t.tgname = 'question_stats_srs'
             and t.tgrelid = 'public.question_stats'::regclass),
  'Trigger: BEFORE, INSERT và UPDATE, không DELETE');
select is((select array_agg(a.attname::text order by a.attname)
           from pg_trigger t
           cross join lateral unnest(t.tgattr) as k(attnum)
           join pg_attribute a on a.attrelid = t.tgrelid and a.attnum = k.attnum
           where t.tgname = 'question_stats_srs' and t.tgrelid = 'public.question_stats'::regclass),
  array['correct', 'wrong'], 'Trigger UPDATE chỉ theo cột correct, wrong');
select ok(exists (select 1 from pg_indexes
                  where schemaname = 'public' and indexname = 'question_stats_user_due_idx'
                    and indexdef like '%(user_id, due_at)%'
                    and indexdef like '%WHERE (due_at IS NOT NULL)%'),
  'Index một phần (user_id, due_at) where due_at is not null');

select ok(not p.prosecdef and exists (select 1 from unnest(p.proconfig) c where c like 'search_path=%'),
  'question_stats_srs không phải security definer và có search_path')
from pg_proc p where p.oid = 'public.question_stats_srs()'::regprocedure;
select ok(p.prosecdef and exists (select 1 from unnest(p.proconfig) c where c = 'search_path=""'),
  format('%s là security definer, search_path rỗng', p.oid::regprocedure))
from pg_proc p
where p.oid in ('public.my_due_summary()'::regprocedure, 'public.my_due_questions(uuid, integer)'::regprocedure,
                'public.my_review_status(uuid)'::regprocedure, 'public.srs_quiz_visible(uuid)'::regprocedure)
order by p.proname;

select ok(has_function_privilege('authenticated', f, 'execute')
          and not has_function_privilege('anon', f, 'execute'),
          format('Chỉ authenticated gọi được %s', f))
from unnest(array['public.my_due_summary()', 'public.my_due_questions(uuid, integer)',
                  'public.my_review_status(uuid)']) as f;
select ok(not has_function_privilege('authenticated', f, 'execute')
          and not has_function_privilege('anon', f, 'execute'),
          format('Client không gọi được hàm phụ %s', f))
from unnest(array['public.question_stats_srs()', 'public.srs_quiz_visible(uuid)',
                  'public.progress_normalize_text(text)', 'public.progress_grade(text, jsonb, jsonb)']) as f;
select ok(exists (select 1 from public.app_migrations where id = '013_srs'), '013 đã ghi sổ');

-- Ràng buộc (ghi thẳng bằng postgres, như một lỗi ở RPC sau này).
select tests.seed('e', 'q1');
select throws_ok(format('update public.question_stats set srs_ease = %s where user_id = %L', v, tests.uid('e')),
  '23514', null, format('srs_ease = %s bị check chặn', v))
from unnest(array['1.2', '3.1']) as v;
select throws_ok(format('update public.question_stats set srs_interval_days = %s where user_id = %L', v, tests.uid('e')),
  '23514', null, format('srs_interval_days = %s bị check chặn', v))
from unnest(array['-1', '3651']) as v;
select throws_ok(format('update public.question_stats set srs_reps = -1 where user_id = %L', tests.uid('e')),
  '23514', null, 'srs_reps âm bị check chặn');
select lives_ok(format('update public.question_stats set srs_ease = 1.3, srs_interval_days = 3650 where user_id = %L',
                       tests.uid('e')), 'Biên 1.3 / 3650 hợp lệ');
delete from public.question_stats where user_id = tests.uid('e');

-- Khách, phiên ẩn danh, tài khoản bị khoá -------------------------------------------------

select tests.login('visitor');
select throws_ok('select public.my_due_summary()', '42501', null, 'Khách (anon) không gọi được my_due_summary');
select throws_ok(format('select public.my_due_questions(%L)', tests.id('Q')), '42501', null,
  'Khách (anon) không gọi được my_due_questions');
select throws_ok(format('select public.my_review_status(%L)', tests.id('Q')), '42501', null,
  'Khách (anon) không gọi được my_review_status');
reset role;

select tests.login(w.name)
from tests.who w where w.name = 'anon_s';
select is(tests.reason('select public.my_due_summary()'), 'forbidden:', 'Phiên ẩn danh: my_due_summary forbidden');
select is(tests.reason(format('select public.my_due_questions(%L)', tests.id('Q'))), 'forbidden:',
  'Phiên ẩn danh: my_due_questions forbidden');
select is(tests.reason(format('select public.my_review_status(%L)', tests.id('Q'))), 'forbidden:',
  'Phiên ẩn danh: my_review_status forbidden');
reset role;

select tests.login('disabled');
select is(tests.reason('select public.my_due_summary()'), 'forbidden:', 'Tài khoản bị khoá: my_due_summary forbidden');
select is(tests.reason(format('select public.my_due_questions(%L)', tests.id('Q'))), 'forbidden:',
  'Tài khoản bị khoá: my_due_questions forbidden');
select is(tests.reason(format('select public.my_review_status(%L)', tests.id('Q'))), 'forbidden:',
  'Tài khoản bị khoá: my_review_status forbidden');
reset role;

-- Dãy khoảng qua submit_attempt (A, q1) ----------------------------------------------------

select tests.login('a');
select is(tests.submit(tests.pl('Q', 'c1', 'practice', true, tests.ans('q1', '"a"'))) -> 'correct', '1'::jsonb,
  'A nộp q1 đúng');
reset role;
select is(tests.st('a', 'q1'), '{"correct":1,"wrong":0,"reps":1,"iv":1,"ease":2.50,"due":86400}'::jsonb,
  'Lần đúng đầu tiên: reps 1, khoảng 1 ngày, ease 2.5');

select tests.past('a', 'q1');
select tests.login('a');
select is(tests.submit(tests.pl('Q', 'c2', 'practice', true, tests.ans('q1', '"a"'))) -> 'correct', '1'::jsonb,
  'A ôn q1 đúng hạn');
reset role;
select is(tests.st('a', 'q1'), '{"correct":2,"wrong":0,"reps":2,"iv":6,"ease":2.50,"due":518400}'::jsonb,
  'Ôn đúng hạn lần 2: khoảng 6 ngày');

-- Ôn sớm (chưa tới due_at): không tiến. Đồng thời ghim INSERT … ON CONFLICT: dòng đề xuất của
-- BEFORE INSERT có reps 1 / khoảng 1 ngày, dòng thật phải giữ reps 2 / 6 ngày.
select tests.login('a');
select is(tests.submit(tests.pl('Q', 'c3', 'practice', true, tests.ans('q1', '"a"'))) -> 'correct', '1'::jsonb,
  'A làm lại q1 đúng khi chưa tới hạn');
reset role;
select is(tests.st('a', 'q1'), '{"correct":3,"wrong":0,"reps":2,"iv":6,"ease":2.50,"due":518400}'::jsonb,
  'Ôn sớm: bộ đếm tăng, lịch không đổi (không rò dòng đề xuất của ON CONFLICT)');

select tests.past('a', 'q1');
select tests.bump('a', 'q1', 1, 0);
select is(tests.st('a', 'q1'), '{"correct":4,"wrong":0,"reps":3,"iv":15,"ease":2.50,"due":1296000}'::jsonb,
  'Ôn đúng hạn lần 3: khoảng ceil(6 × 2.5) = 15 ngày');
select tests.past('a', 'q1');
select tests.bump('a', 'q1', 1, 0);
select is(tests.st('a', 'q1') ->> 'iv', '38', 'Lần 4: ceil(15 × 2.5) = 38 ngày');

-- Sai: về đầu, ease giảm 0.2, ôn lại sau 10 phút.
select tests.bump('a', 'q1', 0, 1);
select is(tests.st('a', 'q1'), '{"correct":5,"wrong":1,"reps":0,"iv":1,"ease":2.30,"due":600}'::jsonb,
  'Sai (kể cả khi chưa tới hạn): reps 0, khoảng 1, ease 2.3, ôn lại sau 10 phút');
select tests.bump('a', 'q1', 1, 0);
select is(tests.st('a', 'q1'), '{"correct":6,"wrong":1,"reps":0,"iv":1,"ease":2.30,"due":600}'::jsonb,
  'Đúng ngay sau khi sai (chưa hết 10 phút): ôn sớm, không tiến');
select tests.past('a', 'q1');
select tests.bump('a', 'q1', 1, 0);
select is(tests.st('a', 'q1'), '{"correct":7,"wrong":1,"reps":1,"iv":1,"ease":2.30,"due":86400}'::jsonb,
  'Đúng hạn sau khi sai: reps 1, khoảng 1 ngày, ease giữ 2.3 (đúng không tăng ease)');
select tests.past('a', 'q1');
select tests.bump('a', 'q1', 1, 0);
select tests.past('a', 'q1');
select tests.bump('a', 'q1', 1, 0);
select is(tests.st('a', 'q1') - 'correct', '{"wrong":1,"reps":3,"iv":14,"ease":2.30,"due":1209600}'::jsonb,
  'Sau khi sai: 1 → 6 → ceil(6 × 2.3) = 14 ngày');

-- Sàn ease 1.3 (A, q2).
select tests.seed('a', 'q2');
create table tests.ease_seq (n int primary key, ease numeric);
do $$
begin
  for i in 1..8 loop
    perform tests.bump('a', 'q2', 0, 1);
    insert into tests.ease_seq values (i, (tests.st('a', 'q2') ->> 'ease')::numeric);
  end loop;
end;
$$;
select is((select array_agg(ease order by n) from tests.ease_seq),
  array[2.30, 2.10, 1.90, 1.70, 1.50, 1.30, 1.30, 1.30]::numeric[],
  'Sai liên tiếp: ease giảm 0.2 mỗi lần, dừng ở sàn 1.3');
select is(tests.st('a', 'q2') ->> 'reps', '0', 'Sai liên tiếp: reps vẫn 0');
select tests.past('a', 'q2');
select tests.bump('a', 'q2', 1, 0);
select tests.past('a', 'q2');
select tests.bump('a', 'q2', 1, 0);
select tests.past('a', 'q2');
select tests.bump('a', 'q2', 1, 0);
select is(tests.st('a', 'q2') ->> 'iv', '8', 'Ease ở sàn: 1 → 6 → ceil(6 × 1.3) = 8 ngày');

-- Trần khoảng 3650 ngày.
update public.question_stats set srs_reps = 5, srs_interval_days = 3000, due_at = now() - interval '1 day'
where user_id = tests.uid('a') and question_id = tests.id('q2');
select tests.bump('a', 'q2', 1, 0);
select is(tests.st('a', 'q2') ->> 'iv', '3650', 'Khoảng không vượt 3650 ngày');
select is(tests.st('a', 'q2') ->> 'due', (3650 * 86400)::text, 'due_at = now() + 3650 ngày');

-- Đúng và sai cùng lúc (không xảy ra qua RPC): coi là sai.
select tests.bump('a', 'q2', 1, 1);
select is(tests.st('a', 'q2') - 'correct' - 'wrong' - 'ease', '{"reps":0,"iv":1,"due":600}'::jsonb,
  'correct và wrong cùng tăng: tính như sai');

-- Cột khác đổi (flagged, last_ok, seen, last_answered_at): lịch giữ nguyên.
update public.question_stats
set flagged = true, last_ok = null, seen = seen + 1, last_answered_at = now() - interval '1 day'
where user_id = tests.uid('a') and question_id = tests.id('q2');
select is(tests.st('a', 'q2') - 'correct' - 'wrong' - 'ease', '{"reps":0,"iv":1,"due":600}'::jsonb,
  'Đổi flagged / last_ok / seen không đổi lịch');

-- toggle_flag: dòng 0 / 0 không có lịch -------------------------------------------------

select tests.login('a');
select is(tests.call(format('select to_jsonb(public.toggle_flag(%L))', tests.id('q3'))), 'true'::jsonb,
  'A đánh dấu q3 (dòng mới)');
reset role;
select is(tests.st('a', 'q3'), '{"correct":0,"wrong":0,"reps":0,"iv":0,"ease":2.50,"due":null}'::jsonb,
  'Dòng tạo bởi toggle_flag: không có lịch');
select tests.login('a');
select is(tests.call(format('select to_jsonb(public.toggle_flag(%L))', tests.id('q3'))), 'false'::jsonb,
  'A bỏ đánh dấu q3');
select is(tests.call(format('select to_jsonb(public.my_review_status(%L))', tests.id('Q'))) -> 'scheduled',
  '2'::jsonb, 'A: my_review_status chỉ đếm 2 câu có lịch (q1, q2), không đếm q3');
reset role;
select is(tests.st('a', 'q3') ->> 'due', null, 'toggle_flag lần 2: vẫn không có lịch');

-- Một lượt submit_attempt tiến mỗi câu tối đa một lần (D-32), B -------------------------------

select tests.login('b');
select is(tests.submit(tests.pl('Q', 'pb1', 'practice', false, tests.ans('q1', '"a"'))) -> 'correct', '1'::jsonb,
  'B luyện tập: ghi q1 đúng (final = false)');
reset role;
select is(tests.st('b', 'q1') - 'ease', '{"correct":1,"wrong":0,"reps":1,"iv":1,"due":86400}'::jsonb,
  'B q1: reps 1');
select tests.past('b', 'q1');
select tests.login('b');
select is(tests.submit(tests.pl('Q', 'pb1', 'practice', false, tests.ans('q1', '"a"'))) -> 'correct', '1'::jsonb,
  'B gửi lại q1 trong cùng lượt');
reset role;
select is(tests.st('b', 'q1') - 'ease' - 'due', '{"correct":1,"wrong":0,"reps":1,"iv":1}'::jsonb,
  'Gửi lại cùng lượt (kể cả khi đã tới hạn): không tiến, không đếm lại');
select tests.login('b');
select is(tests.submit(tests.pl('Q', 'pb1', 'practice', true, tests.ans('q1', '"a"'), tests.ans('q3', '"b"')))
          -> 'final', 'true'::jsonb, 'B nộp lượt pb1 (q1 đã ghi, q3 mới)');
select is(tests.submit(tests.pl('Q', 'pb1', 'practice', true, tests.ans('q1', '"a"'), tests.ans('q3', '"b"')))
          -> 'replayed', 'true'::jsonb, 'B gửi lại sau khi nộp: replayed');
reset role;
select is(tests.st('b', 'q1') - 'ease' - 'due', '{"correct":1,"wrong":0,"reps":1,"iv":1}'::jsonb,
  'Nộp + gửi lại sau nộp: q1 vẫn reps 1, correct 1');
select is(tests.st('b', 'q3') - 'ease', '{"correct":1,"wrong":0,"reps":1,"iv":1,"due":86400}'::jsonb,
  'q3 (mới trong lần nộp) tiến đúng một lần');
select tests.login('b');
select is(tests.submit(tests.pl('Q', 'pb2', 'practice', true, tests.ans('q3', '"b"'), tests.ans('q3', '"b"')))
          ->> 'detail', 'duplicate_q', 'Một câu hai lần trong một lần gửi: duplicate_q');
reset role;
select is(tests.st('b', 'q3') - 'ease', '{"correct":1,"wrong":0,"reps":1,"iv":1,"due":86400}'::jsonb,
  'Lần gửi bị từ chối không đổi lịch');

-- B sai q2 qua submit_attempt: lịch sai 10 phút.
select tests.login('b');
select is(tests.submit(tests.pl('Q', 'pb2', 'practice', true, tests.ans('q2', '["a"]'))) -> 'wrong', '1'::jsonb,
  'B nộp q2 sai');
reset role;
select is(tests.st('b', 'q2'), '{"correct":0,"wrong":1,"reps":0,"iv":1,"ease":2.30,"due":600}'::jsonb,
  'Sai lần đầu qua submit_attempt: ôn lại sau 10 phút, ease 2.3');

-- Gộp dữ liệu khách (C) --------------------------------------------------------------------

select tests.login('c');
select is(tests.call(format('select public.import_guest_progress(%L::jsonb)',
            jsonb_build_object('quizzes', jsonb_build_array(jsonb_build_object(
              'quiz_id', tests.id('Q'), 'wrong', tests.ids_of('q1')))))) -> 'wrong_added',
  '1'::jsonb, 'C gộp câu sai q1 của khách');
reset role;
select is(tests.st('c', 'q1'), '{"correct":0,"wrong":1,"reps":0,"iv":1,"ease":2.30,"due":600}'::jsonb,
  'Câu sai của khách (dòng mới) = một lần sai: ôn lại sau 10 phút');
select tests.past('c', 'q1');
select tests.login('c');
select tests.call(format('select public.import_guest_progress(%L::jsonb)',
  jsonb_build_object('quizzes', jsonb_build_array(jsonb_build_object(
    'quiz_id', tests.id('Q'), 'wrong', tests.ids_of('q1'))))));
reset role;
select is(tests.st('c', 'q1') - 'due', '{"correct":0,"wrong":1,"reps":0,"iv":1,"ease":2.30}'::jsonb,
  'Gộp lại câu đã có wrong ≥ 1: greatest(wrong, 1) giữ nguyên, không xếp lịch lại');
select ok((tests.st('c', 'q1') ->> 'due')::int < 0, 'Gộp lại: due_at cũ (đã tới hạn) giữ nguyên');

select tests.login('c');
select is(tests.submit(tests.pl('Q2', 'g1', 'practice', true, tests.ans('q5', '"a"'))) -> 'correct', '1'::jsonb,
  'C làm q5 đúng');
reset role;
select is(tests.st('c', 'q5') ->> 'reps', '1', 'C q5: reps 1');
select tests.login('c');
select tests.call(format('select public.import_guest_progress(%L::jsonb)',
  jsonb_build_object('quizzes', jsonb_build_array(jsonb_build_object(
    'quiz_id', tests.id('Q2'), 'wrong', tests.ids_of('q5'))))));
reset role;
select is(tests.st('c', 'q5'), '{"correct":1,"wrong":1,"reps":0,"iv":1,"ease":2.30,"due":600}'::jsonb,
  'Gộp câu sai vào dòng chưa từng sai: wrong 0 → 1 tính như một lần sai');

-- reset_my_wrong giữ lịch; delete_my_progress xoá lịch.
select tests.login('c');
select is(tests.call(format('select to_jsonb(public.reset_my_wrong(%L))', tests.id('Q2'))), '1'::jsonb,
  'C xoá danh sách câu sai của Q2');
reset role;
select is(tests.st('c', 'q5'), '{"correct":1,"wrong":1,"reps":0,"iv":1,"ease":2.30,"due":600}'::jsonb,
  'reset_my_wrong không đổi lịch ôn');
select tests.login('c');
select tests.call(format('select public.delete_my_progress(%L)', tests.id('Q2')));
select is(tests.call(format('select public.my_review_status(%L)', tests.id('Q2'))) - 'quiz_id',
  '{"due":0,"scheduled":0,"next_due_at":null}'::jsonb, 'delete_my_progress xoá luôn lịch ôn');
reset role;

-- Không thấy dòng của người khác -------------------------------------------------------------

select tests.login('b');
select is((select count(*)::int from public.question_stats where user_id = tests.uid('a')), 0,
  'B không đọc được question_stats của A (RLS)');
select is((select count(*)::int from public.question_stats where user_id = tests.uid('b')), 3,
  'B đọc được dòng của mình');
reset role;

-- RPC: dữ liệu dựng sẵn cho D ----------------------------------------------------------------

select tests.seed('d', n) from unnest(array['q1', 'q2', 'q3', 'q4', 'q5', 'q6', 'q7', 'q8', 'qt', 'qs']) as n;
select tests.set_due('d', 'q1', interval '-2 hours');
select tests.set_due('d', 'q2', interval '-1 hour');
select tests.set_due('d', 'q3', interval '1 hour');
select tests.set_due('d', 'q4', null);
select tests.set_due('d', 'q5', interval '-3 hours');
select tests.set_due('d', n, interval '-1 hour') from unnest(array['q6', 'q7', 'q8', 'qt', 'qs']) as n;

select tests.login('d');
select is(tests.strip(tests.call('select public.my_due_summary()')),
  jsonb_build_array(
    jsonb_build_object('quiz_id', tests.id('Q2'), 'item_id', tests.id('Q2'), 'title', 'Quiz Q2',
                       'space_slug', 'srs-pub', 'space_title', 'Không gian công khai',
                       'item_slug', 'quiz-q2', 'due', 1),
    jsonb_build_object('quiz_id', tests.id('Q'), 'item_id', tests.id('Q'), 'title', 'Quiz Q',
                       'space_slug', 'srs-pub', 'space_title', 'Không gian công khai',
                       'item_slug', 'quiz-q', 'due', 2),
    jsonb_build_object('quiz_id', tests.id('T'), 'item_id', tests.id('T'), 'title', 'Quiz sẽ vào thùng rác',
                       'space_slug', 'srs-pub', 'space_title', 'Không gian công khai',
                       'item_slug', 'quiz-t', 'due', 1),
    jsonb_build_object('quiz_id', tests.id('S'), 'item_id', tests.id('S'), 'title', 'Quiz trong không gian sẽ xoá',
                       'space_slug', 'srs-gone', 'space_title', 'Không gian sẽ xoá',
                       'item_slug', 'quiz-s', 'due', 1)),
  'my_due_summary: quá hạn lâu nhất trước; bỏ câu chưa tới hạn / không lịch, quiz riêng, quiz mật khẩu chưa mở, mục nháp');
select ok((select bool_and((e ->> 'oldest_due_at')::timestamptz <= now())
           from jsonb_array_elements(tests.call('select public.my_due_summary()')) as a(e)),
  'oldest_due_at là thời điểm đã qua');
select is((select jsonb_agg(jsonb_build_array(e -> 'total_due', e -> 'total_quizzes'))
           from jsonb_array_elements(tests.call('select public.my_due_summary()')) as a(e)),
  '[[5, 4], [5, 4], [5, 4], [5, 4]]'::jsonb, 'my_due_summary: mỗi dòng mang tổng câu / tổng quiz đến hạn');
select is(tests.call(format('select to_jsonb(public.my_due_questions(%L))', tests.id('Q'))),
  tests.ids_of('q1', 'q2'), 'my_due_questions: câu đến hạn theo due_at (q1 trước q2), bỏ q3 chưa tới, q4 không lịch');
select is(tests.call(format('select to_jsonb(public.my_due_questions(%L, 1))', tests.id('Q'))),
  tests.ids_of('q1'), 'p_limit 1');
select is(tests.call(format('select to_jsonb(public.my_due_questions(%L, 0))', tests.id('Q'))),
  tests.ids_of('q1'), 'p_limit 0 kẹp lên 1');
select is(tests.call(format('select to_jsonb(public.my_due_questions(%L, -5))', tests.id('Q'))),
  tests.ids_of('q1'), 'p_limit âm kẹp lên 1');
select is(tests.call(format('select to_jsonb(public.my_due_questions(%L, null))', tests.id('Q'))),
  tests.ids_of('q1', 'q2'), 'p_limit null = mặc định 200');
select is(tests.call(format('select to_jsonb(public.my_due_questions(%L, 100000))', tests.id('Q'))),
  tests.ids_of('q1', 'q2'), 'p_limit quá lớn kẹp xuống 2000');
select is(tests.call(format('select to_jsonb(public.my_due_questions(%L))', tests.id('E'))),
  '[]'::jsonb, 'Quiz chưa có lịch: mảng rỗng');
select is(tests.call(format('select public.my_review_status(%L)', tests.id('Q'))),
  jsonb_build_object('quiz_id', tests.id('Q'), 'due', 2, 'scheduled', 3,
                     'next_due_at', to_jsonb(now() + interval '1 hour')),
  'my_review_status: 2 đến hạn, 3 có lịch, lần ôn tới = câu chưa tới hạn gần nhất');
select is(tests.call(format('select public.my_review_status(%L)', tests.id('Q2'))) - 'quiz_id',
  '{"due":1,"scheduled":1,"next_due_at":null}'::jsonb, 'my_review_status: mọi câu đã tới hạn → next_due_at null');
select is(tests.call(format('select public.my_review_status(%L)', tests.id('E'))) - 'quiz_id',
  '{"due":0,"scheduled":0,"next_due_at":null}'::jsonb, 'my_review_status: quiz chưa ôn');
select is(tests.reason(format('select public.%s(%L)', f, tests.id(q))), 'not_found:',
  format('%s(%s) không xem được: not_found', f, q))
from unnest(array['my_due_questions', 'my_review_status']) as f
cross join unnest(array['P', 'W', 'D', 'L']) as q;
select is(tests.reason(format('select public.my_due_questions(%L)', gen_random_uuid())), 'not_found:',
  'my_due_questions id lạ: not_found');
select is(tests.reason('select public.my_due_questions(null)'), 'not_found:', 'my_due_questions(null): not_found');
select is(tests.reason('select public.my_review_status(null)'), 'not_found:', 'my_review_status(null): not_found');
reset role;

-- Khác người: B không thấy lịch của D, D không thấy lịch của B.
select tests.login('b');
select is(tests.call(format('select to_jsonb(public.my_due_questions(%L))', tests.id('Q2'))), '[]'::jsonb,
  'B: my_due_questions(Q2) không lẫn câu đến hạn của D');
select ok(not (tests.call('select public.my_due_summary()') @> jsonb_build_array(jsonb_build_object('quiz_id', tests.id('Q2')))),
  'B: my_due_summary không có Q2 (chỉ D có câu đến hạn ở đó)');
reset role;
select tests.past('b', 'q1');
select tests.login('d');
select is(tests.call(format('select to_jsonb(public.my_due_questions(%L))', tests.id('Q'))),
  tests.ids_of('q1', 'q2'), 'D: câu đến hạn của B ở Q không lẫn vào');
reset role;

-- Xoá mềm mục / không gian: bỏ khỏi danh sách, RPC theo quiz trả not_found.
update public.items set deleted_at = now() where id = tests.id('T');
update public.spaces set deleted_at = now() where id = tests.id('sp_gone');
select tests.login('d');
select is(tests.call('select jsonb_agg(e -> ''quiz_id'') from jsonb_array_elements(public.my_due_summary()) as a(e)'),
  jsonb_build_array(tests.id('Q2'), tests.id('Q')), 'Mục / không gian đã xoá mềm bị bỏ khỏi my_due_summary');
select is(tests.reason(format('select public.my_due_questions(%L)', tests.id('T'))), 'not_found:',
  'my_due_questions mục đã xoá mềm: not_found');
select is(tests.reason(format('select public.my_review_status(%L)', tests.id('S'))), 'not_found:',
  'my_review_status quiz trong không gian đã xoá mềm: not_found');
reset role;

-- Admin xem được mọi mục (kể cả đã xoá mềm qua can_edit_space) nhưng không ôn trên mục đã xoá.
select tests.seed('admin', n) from unnest(array['q6', 'qt', 'q7']) as n;
select tests.set_due('admin', n, interval '-1 hour') from unnest(array['q6', 'qt', 'q7']) as n;
select tests.login('admin');
select is(tests.call('select jsonb_agg(e -> ''quiz_id'' order by e ->> ''title'') from jsonb_array_elements(public.my_due_summary()) as a(e)'),
  jsonb_build_array(tests.id('D'), tests.id('P')), 'Admin: thấy quiz riêng và quiz nháp, không thấy mục đã xoá mềm');
select is(tests.reason(format('select public.my_due_questions(%L)', tests.id('T'))), 'not_found:',
  'Admin: my_due_questions mục đã xoá mềm vẫn not_found');
select is(tests.call(format('select to_jsonb(public.my_due_questions(%L))', tests.id('P'))),
  tests.ids_of('q6'), 'Admin: my_due_questions quiz riêng');
reset role;

-- Câu bị xoá: mất khỏi danh sách (question_stats xoá theo).
delete from public.questions where id = tests.id('q2');
select tests.login('d');
select is(tests.call(format('select to_jsonb(public.my_due_questions(%L))', tests.id('Q'))),
  tests.ids_of('q1'), 'Câu đã xoá không còn trong my_due_questions');
reset role;

-- Tối đa 50 quiz.
insert into public.items (space_id, type, slug, title, status, sort_order)
select tests.id('sp_pub'), 'quiz', 'srs-many-' || g, 'Nhiều ' || lpad(g::text, 2, '0'), 'published', 100 + g
from generate_series(1, 51) as g;
insert into public.quiz_sections (quiz_id, key, title, sort_order)
select i.id, 's1', 'Phần 1', 10 from public.items i where i.slug like 'srs-many-%';
insert into public.questions (section_id, number, type, stem_md, options, answer, sort_order)
select s.id, 1, 'single', 'Câu', '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"', 10
from public.quiz_sections s join public.items i on i.id = s.quiz_id where i.slug like 'srs-many-%';
insert into public.question_stats (user_id, question_id, quiz_id)
select tests.uid('e'), x.id, x.quiz_id
from public.questions x join public.items i on i.id = x.quiz_id where i.slug like 'srs-many-%';
update public.question_stats set due_at = now() - interval '1 hour' where user_id = tests.uid('e');
select tests.login('e');
select is(jsonb_array_length(tests.call('select public.my_due_summary()')), 50, 'my_due_summary: tối đa 50 quiz');
select is((select jsonb_build_array(e -> 'total_due', e -> 'total_quizzes')
           from jsonb_array_elements(tests.call('select public.my_due_summary()')) as a(e) limit 1),
  '[51, 51]'::jsonb, 'my_due_summary: tổng tính trên mọi quiz đến hạn, không chỉ 50 dòng trả về');
reset role;

-- Chuẩn hoá short_text (khoảng trắng tường minh) ---------------------------------------------

select is(public.progress_normalize_text(E'  Hồ   CHÍ\tMinh  Đà '), 'ho chi minh da',
  'Chuẩn hoá: bỏ dấu, đ → d, gộp khoảng trắng, chữ thường (giữ hành vi 010)');
select is(public.progress_normalize_text(E'ha\u00a0noi\u3000x\u0085y\u2028z\u001fw\u000bv'),
  'ha noi x y z w v', 'NBSP, U+3000, NEL, U+2028, U+001F, VT là khoảng trắng');
select is(public.progress_normalize_text(E'ha\ufeffnoi'), E'ha\ufeffnoi', 'U+FEFF không phải khoảng trắng');
select is(public.progress_normalize_text(E'\u0130stanbul'), 'istanbul', 'İ: bỏ dấu trước rồi mới chữ thường');
select is(public.progress_normalize_text('ΟΔΟΣ'), 'οδος', 'Chữ thường ICU: sigma cuối thành ς như toLowerCase của JS');

-- Không phụ thuộc collation: thân hàm không còn \s / \S theo locale, lower() ghim "und-x-icu".
select ok(pg_get_functiondef('public.progress_grade(text, jsonb, jsonb)'::regprocedure) !~ '\\[sS]',
  'progress_grade không dùng \\S (thử bỏ trống bằng tập khoảng trắng tường minh)');
select ok(pg_get_functiondef('public.progress_normalize_text(text)'::regprocedure) !~ '\\[sS]',
  'progress_normalize_text không dùng \\s');
select ok(pg_get_functiondef('public.progress_normalize_text(text)'::regprocedure) ~ 'collate "und-x-icu"',
  'progress_normalize_text ghim lower() vào collation "und-x-icu"');
-- Gọi với đối số mang collation libc (nếu cụm có): kết quả vẫn như ICU / JS.
create function tests.libc_probe(p_sql text) returns text language plpgsql as $$
declare v text;
begin
  if not exists (select 1 from pg_catalog.pg_collation where collname = 'en_US.utf8' and collprovider = 'c') then
    return 'skip';
  end if;
  execute p_sql into v;
  return v;
end;
$$;
select ok(tests.libc_probe($q$select public.progress_normalize_text('ΟΔΟΣ' collate "en_US.utf8")$q$) in ('οδος', 'skip'),
  'Đối số collation libc: lower() vẫn ra οδος');
select ok(tests.libc_probe($q$select (E'ha\u00a0noi\u0085x' collate "en_US.utf8") ~
  '^[\u0009-\u000d\u001c-\u0020\u0085\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]*$'$q$) in ('false', 'skip'),
  'Lớp khoảng trắng tường minh: chuỗi có chữ không bị coi là bỏ trống dưới libc');
select ok(tests.libc_probe($q$select (E'\u00a0\u0085 ' collate "en_US.utf8") ~
  '^[\u0009-\u000d\u001c-\u0020\u0085\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]*$'$q$) in ('true', 'skip'),
  'Lớp khoảng trắng tường minh: NBSP / NEL là bỏ trống cả dưới libc (\\S của libc thì không)');

-- Đáp án short_text chuẩn hoá ra rỗng bị từ chối (trigger questions_short_text_check) -----------

create function tests.stq(p_answer text, p_number int default 9) returns text language sql stable as $$
  select format('insert into public.questions (section_id, number, type, stem_md, options, answer, sort_order) '
                'values (%L, %s, ''short_text'', ''Đề'', ''[]'', %L::jsonb, 90)',
                tests.sec('Q', 's2'), p_number, p_answer);
$$;
select is(tests.reason(tests.stq('["\u0301"]')), 'invalid_question:answer @ s2#9',
  'short_text: đáp án chỉ có dấu rời bị từ chối (không bao giờ chấm đúng được)');
select is(tests.reason(tests.stq('["Hà Nội", "\u0301\u0302 "]')), 'invalid_question:answer @ s2#9',
  'short_text: một đáp án chuẩn hoá ra rỗng trong danh sách cũng bị từ chối');
select is(tests.reason(tests.stq('["Hà Nội", "Ha Noi"]', 10)), 'ok', 'short_text: đáp án bình thường vẫn ghi được');
select is(tests.reason(format('update public.questions set answer = ''["\u0300"]'' where id = %L', tests.id('q4'))),
  'invalid_question:answer @ s2#2', 'Sửa đáp án short_text thành chuỗi chuẩn hoá ra rỗng: bị từ chối');
select is(tests.reason(format('update public.questions set stem_md = ''Câu bốn (sửa)'' where id = %L', tests.id('q4'))),
  'ok', 'Sửa trường khác của câu short_text hợp lệ: không bị chặn');
select is(tests.reason(tests.stq('["\u0301"]', 11) || ' on conflict do nothing'), 'invalid_question:answer @ s2#11',
  'Chặn cả khi ghi kèm on conflict');
select tests.login('admin');
select is(tests.reason(format('select public.save_question(%L::jsonb)',
  jsonb_build_object('section_id', tests.sec('Q', 's2'), 'type', 'short_text', 'stem_md', 'Đề',
                     'options', '[]'::jsonb, 'answer', '["\u0301"]'::jsonb, 'number', 12)))
  , 'invalid_question:answer @ s2#12', 'Admin qua save_question: invalid_question answer');
reset role;
select tests.login('a');
select throws_ok(tests.stq('["\u0301"]', 13), '42501', 'forbidden',
  'Người không sửa được quiz: forbidden, không lộ lý do');
reset role;
select ok(exists (select 1 from pg_trigger where tgname = 'questions_short_text_check'
                  and tgrelid = 'public.questions'::regclass), 'Có trigger questions_short_text_check');

-- Bộ mẫu chấm dùng chung với client --------------------------------------------------------
-- Repo frontend chép khối JSON giữa hai dấu $fixture$ dưới đây vào src/test/fixtures/grade-parity.json
-- (và các ca short_text ở trên vào short-text-answers.json); gradeParity.test.ts chạy grade() với
-- cùng kỳ vọng. Sửa ở đây thì sửa cả bản sao ở frontend (CI chạy npm run check:parity).
-- expect: true = đúng, false = sai, null = bỏ trống.

create table tests.parity (n int primary key, t text, ans jsonb, ch jsonb, expect boolean, note text);
insert into tests.parity
select o::int, e ->> 'type', e -> 'answer', e -> 'choice',
       case when e -> 'expect' = 'null'::jsonb then null else (e ->> 'expect')::boolean end,
       e ->> 'note'
from jsonb_array_elements($fixture$[
  {"type": "single", "answer": "a", "choice": "a", "expect": true, "note": "single đúng"},
  {"type": "single", "answer": "a", "choice": "b", "expect": false, "note": "single sai"},
  {"type": "single", "answer": "a", "choice": ["a"], "expect": true, "note": "single nhận mảng một phần tử"},
  {"type": "single", "answer": "a", "choice": ["a", "b"], "expect": false, "note": "single chọn hai"},
  {"type": "single", "answer": "a", "choice": null, "expect": null, "note": "null = bỏ trống"},
  {"type": "single", "answer": "a", "choice": "  ", "expect": null, "note": "chuỗi trắng = bỏ trống"},
  {"type": "true_false", "answer": "b", "choice": "b", "expect": true, "note": "true_false đúng"},
  {"type": "true_false", "answer": "b", "choice": "a", "expect": false, "note": "true_false sai"},
  {"type": "multiple", "answer": ["a", "c"], "choice": ["c", "a"], "expect": true, "note": "multiple đủ, khác thứ tự"},
  {"type": "multiple", "answer": ["a", "c"], "choice": ["a"], "expect": false, "note": "multiple thiếu"},
  {"type": "multiple", "answer": ["a", "c"], "choice": ["a", "b", "c"], "expect": false, "note": "multiple thừa"},
  {"type": "multiple", "answer": ["a", "c"], "choice": ["a", "a", "c"], "expect": true, "note": "multiple trùng phần tử"},
  {"type": "multiple", "answer": ["a"], "choice": "a", "expect": true, "note": "multiple nhận chuỗi"},
  {"type": "multiple", "answer": ["a", "c"], "choice": [], "expect": null, "note": "mảng rỗng = bỏ trống"},
  {"type": "short_text", "answer": ["Hồ Chí Minh", "Nguyễn Ái Quốc"], "choice": "  ho   chi minh ", "expect": true, "note": "không dấu, gộp khoảng trắng"},
  {"type": "short_text", "answer": ["Hồ Chí Minh", "Nguyễn Ái Quốc"], "choice": "NGUYỄN ÁI QUỐC", "expect": true, "note": "đáp án thứ hai, chữ hoa"},
  {"type": "short_text", "answer": ["Hồ Chí Minh"], "choice": "Nguyen Tat Thanh", "expect": false, "note": "sai"},
  {"type": "short_text", "answer": ["Hồ Chí Minh"], "choice": ["Hồ Chí Minh"], "expect": false, "note": "short_text nhận mảng: sai"},
  {"type": "short_text", "answer": ["Hồ Chí Minh"], "choice": "   ", "expect": null, "note": "chỉ khoảng trắng = bỏ trống"},
  {"type": "short_text", "answer": ["Hồ Chí Minh"], "choice": "\t\n\u3000\u00a0", "expect": null, "note": "khoảng trắng Unicode = bỏ trống"},
  {"type": "short_text", "answer": ["Hồ Chí Minh"], "choice": "\u0085", "expect": null, "note": "NEL = bỏ trống"},
  {"type": "short_text", "answer": ["x"], "choice": "\u0301", "expect": false, "note": "chỉ dấu rời: sai, không khớp rỗng"},
  {"type": "short_text", "answer": [""], "choice": "\u0301", "expect": false, "note": "dấu rời không khớp đáp án rỗng"},
  {"type": "short_text", "answer": ["Hà Nội"], "choice": "\ufeff", "expect": false, "note": "U+FEFF không phải khoảng trắng: không bỏ trống, sai"},
  {"type": "short_text", "answer": ["Hà Nội"], "choice": "ha\ufeffnoi", "expect": false, "note": "U+FEFF không bị gộp"},
  {"type": "short_text", "answer": ["Hà Nội"], "choice": "ha\u00a0noi", "expect": true, "note": "NBSP gộp thành khoảng trắng"},
  {"type": "short_text", "answer": ["Hà Nội"], "choice": "ha\u3000\u2028noi", "expect": true, "note": "U+3000, U+2028 gộp"},
  {"type": "short_text", "answer": ["Hà Nội"], "choice": "ha\u0085noi", "expect": true, "note": "NEL gộp"},
  {"type": "short_text", "answer": ["Hà Nội"], "choice": "ha\u001fnoi", "expect": true, "note": "U+001F gộp như \\s của Postgres"},
  {"type": "short_text", "answer": ["Hà Nội"], "choice": "Ha\u0300 No\u0302\u0323i", "expect": true, "note": "dạng NFD"},
  {"type": "short_text", "answer": ["  Đà  Nẵng "], "choice": "DA NANG", "expect": true, "note": "đáp án có khoảng trắng thừa, đ"},
  {"type": "short_text", "answer": "Huế", "choice": "hue", "expect": true, "note": "đáp án dạng chuỗi"},
  {"type": "short_text", "answer": ["İstanbul"], "choice": "istanbul", "expect": true, "note": "İ"},
  {"type": "short_text", "answer": ["σοφία"], "choice": "ΣΟΦΊΑ", "expect": true, "note": "Hy Lạp, chữ hoa có dấu"},
  {"type": "short_text", "answer": ["Ελληνικά"], "choice": "ελληνικα", "expect": true, "note": "Hy Lạp không dấu"},
  {"type": "short_text", "answer": ["ΟΔΟΣ"], "choice": "οδος", "expect": true, "note": "sigma cuối: chữ thường đầy đủ như ICU / JS"},
  {"type": "short_text", "answer": ["Hà Nội"], "choice": "\u00a0\u0085\u2007", "expect": null, "note": "NBSP, NEL, U+2007 = bỏ trống (không theo locale)"},
  {"type": "short_text", "answer": ["café"], "choice": "CAFE\u0301", "expect": true, "note": "dấu kết hợp sau chữ hoa"},
  {"type": "short_text", "answer": ["x²"], "choice": "x2", "expect": false, "note": "chỉ số trên không bị gấp"},
  {"type": "short_text", "answer": ["Ｈａ"], "choice": "ha", "expect": false, "note": "chữ toàn khổ không bị gấp"}
]$fixture$::jsonb) with ordinality as a(e, o);

select is(public.progress_grade(p.t, p.ans, p.ch), p.expect, format('Mẫu chung #%s: %s', p.n, p.note))
from tests.parity p order by p.n;

select * from finish();
rollback;

-- 030_fixed_exam_time (D-68): quiz cố định thời gian: server lấy giờ từ cài đặt, không tạo phiên muộn,
-- lưu nháp, quá hạn chỉ chấm câu đã lưu, job nộp thay; quiz không cố định chạy như 023.
-- now() đứng yên trong giao dịch test nên "quá hạn" = lùi started_at / deadline_at của phiên.
begin;

create extension if not exists pgtap with schema extensions;

select * from no_plan();

set constraints auth.on_auth_user_created immediate;

create schema tests;
grant usage on schema tests to anon, authenticated;

create table tests.id (name text primary key, id uuid not null default gen_random_uuid());
insert into tests.id (name) select unnest(array['member', 'owner', 'A', 'qf', 'qk', 'qc', 'sf', 'sk',
  'sc', 'f1', 'f2', 'k1', 'c1', 'c2']);
create function tests.id(p_name text) returns uuid language sql stable as $$
  select id from tests.id where name = p_name;
$$;
create function tests.ids(p_names text[]) returns jsonb language sql stable as $$
  select jsonb_agg(tests.id(n) order by o) from unnest(p_names) with ordinality as u(n, o);
$$;

insert into auth.users (id, instance_id, aud, role, email, raw_app_meta_data, raw_user_meta_data,
                        is_anonymous, created_at, updated_at)
select tests.id(n), '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
       'ft-' || n || '@test.local', '{"provisioned_by":"admin"}', '{}', false, now(), now()
from unnest(array['member', 'owner']) as u(n);
update public.profiles set role = 'editor' where id = tests.id('owner');

create function tests.login(p_name text) returns void language plpgsql as $$
begin
  if p_name = 'visitor' then
    perform set_config('request.jwt.claims', '{"role":"anon"}', true);
    execute 'set local role anon';
  else
    perform set_config('request.jwt.claims', json_build_object('sub', tests.id(p_name),
      'role', 'authenticated', 'is_anonymous', false)::text, true);
    execute 'set local role authenticated';
  end if;
end;
$$;

-- Gọi RPC một đối số jsonb; lỗi → {error, detail}.
create function tests.call(p_fn text, p_arg jsonb) returns jsonb language plpgsql as $$
declare
  v jsonb;
  v_detail text;
begin
  execute format('select public.%I($1)', p_fn) into v using p_arg;
  return v;
exception when others then
  get stacked diagnostics v_detail = pg_exception_detail;
  return jsonb_build_object('error', sqlerrm, 'detail', nullif(v_detail, ''));
end;
$$;

create table tests.kv (k text primary key, v jsonb);
create function tests.put(p_k text, p_v jsonb) returns jsonb language sql as $$
  insert into tests.kv values (p_k, p_v) on conflict (k) do update set v = excluded.v returning v;
$$;
create function tests.get(p_k text) returns jsonb language sql stable as $$
  select v from tests.kv where k = p_k;
$$;
create function tests.sid(p_k text) returns uuid language sql stable as $$
  select (tests.get(p_k) ->> 'session_id')::uuid;
$$;
create function tests.ans(p_q text, p_c text) returns jsonb language sql stable as $$
  select jsonb_build_array(jsonb_build_object('q', tests.id(p_q), 'c', p_c));
$$;
-- Lùi phiên: hạn nộp đã qua p_s giây (âm = còn chừng ấy giây).
create function tests.overdue(p_k text, p_s int) returns void language sql as $$
  update public.exam_sessions
  set deadline_at = now() - make_interval(secs => p_s),
      started_at = now() - make_interval(secs => p_s) - make_interval(secs => time_limit_s)
  where id = tests.sid(p_k);
$$;
grant select, insert, update on all tables in schema tests to anon, authenticated;
grant execute on all functions in schema tests to anon, authenticated;

-- qf: cả hai chế độ, cố định 45 phút. qk: chỉ thi (kín), cố định 10 phút, mở cho khách.
-- qc: gợi ý 45 phút nhưng người học tự chọn.
insert into public.spaces (id, slug, title, visibility, status, owner_id)
values (tests.id('A'), 'ft-a', 'Không gian A', 'public', 'published', tests.id('owner'));
insert into public.items (id, space_id, type, slug, title, status) values
  (tests.id('qf'), tests.id('A'), 'quiz', 'qf', 'Cố định', 'published'),
  (tests.id('qk'), tests.id('A'), 'quiz', 'qk', 'Kín', 'published'),
  (tests.id('qc'), tests.id('A'), 'quiz', 'qc', 'Tự chọn', 'published');
update public.quizzes set settings = '{"timeLocked":true,"defaultTimeMin":45,"showExplanationInExam":true}'
  where item_id = tests.id('qf');
update public.quizzes set settings = '{"modes":["exam"],"timeLocked":true,"defaultTimeMin":10,"examAccountsOnly":false}'
  where item_id = tests.id('qk');
update public.quizzes set settings = '{"timeLocked":false,"defaultTimeMin":45}'
  where item_id = tests.id('qc');
insert into public.quiz_sections (id, quiz_id, key, title, sort_order) values
  (tests.id('sf'), tests.id('qf'), 'p1', 'F', 10),
  (tests.id('sk'), tests.id('qk'), 'p1', 'K', 10),
  (tests.id('sc'), tests.id('qc'), 'p1', 'C', 10);
insert into public.questions (id, section_id, number, type, stem_md, options, answer)
select tests.id(x.q), tests.id(x.s), x.n, 'single', 'Câu ' || x.q,
       '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"'
from (values ('f1', 'sf', 1), ('f2', 'sf', 2), ('k1', 'sk', 1), ('c1', 'sc', 1), ('c2', 'sc', 2))
  as x(q, s, n);

-- Cấu trúc -------------------------------------------------------------------------------------

select ok(exists (select 1 from public.app_migrations where id = '030_fixed_exam_time'), 'Đã ghi sổ');
select is(public.quiz_settings_clean('{"timeLocked":true,"openBank":true,"defaultTimeMin":45}'),
  '{"timeLocked":true,"openBank":true,"defaultTimeMin":45}'::jsonb, 'Cài đặt nhận timeLocked');
select throws_ok($$ select public.quiz_settings_clean('{"timeLocked":"x"}') $$, 'P0001',
  'invalid_settings', 'timeLocked không phải boolean → invalid_settings');
select throws_ok($$ select public.quiz_settings_clean('{"khac":true}') $$, 'P0001',
  'invalid_settings', 'Khoá lạ vẫn bị từ chối');
select is(public.quiz_fixed_time_s(tests.id('qf')), 2700, 'Cố định 45 phút = 2700 giây');
select is(public.quiz_fixed_time_s(tests.id('qc')), null, 'timeLocked tắt → null');
select is((select count(*)::int from cron.job where jobname = 'studyvault-finalize-exams'
           and schedule = '* * * * *' and command = 'select public.finalize_expired_exams()'), 1,
  'Job nộp thay chạy mỗi phút');
select ok(has_function_privilege('anon', 'public.exam_state(uuid, text)', 'execute')
          and has_function_privilege('authenticated', 'public.exam_state(uuid, text)', 'execute'),
  'Người học gọi được exam_state');
select is((select count(*)::int
           from unnest(array['quiz_fixed_time_s(uuid)', 'exam_finalize(uuid, jsonb, int, boolean)',
                             'finalize_expired_exams(int)']) as f(n)
           cross join unnest(array['anon', 'authenticated']) as r(n)
           where has_function_privilege(r.n, 'public.' || f.n, 'execute')), 0,
  'Hàm nội bộ không cấp cho client');

-- Mở phiên: giờ theo cài đặt quiz -------------------------------------------------------------------

select tests.login('member');
select tests.put('s1', tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qf'),
  'client_id', gen_random_uuid(), 'question_ids', tests.ids(array['f1', 'f2']),
  'time_limit_s', 36000, 'strict', true)));
select ok((tests.get('s1') ->> 'time_limit_s')::int = 2700 and tests.get('s1') -> 'strict' = 'true'
          and (tests.get('s1') ->> 'deadline_at')::timestamptz
              = (tests.get('s1') ->> 'started_at')::timestamptz + interval '45 minutes',
  'Bỏ qua 10 giờ trình duyệt gửi, dùng 45 phút của quiz');
select tests.put('s2', tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qf'),
  'client_id', gen_random_uuid(), 'question_ids', tests.ids(array['f1', 'f2']), 'strict', true)));
select is((tests.get('s2') ->> 'time_limit_s')::int, 2700, 'Không gửi giới hạn vẫn bị cố định');
select is(tests.call('submit_exam', jsonb_build_object('quiz_id', tests.id('qf'),
    'client_id', gen_random_uuid(), 'question_ids', tests.ids(array['f1']),
    'started_at', now(), 'answers', tests.ans('f1', 'a'))),
  '{"error":"forbidden","detail":"online_start_required"}'::jsonb,
  'Không tạo phiên muộn lúc nộp');

select is(tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qf'),
    'client_id', gen_random_uuid(), 'question_ids', tests.ids(array['f1']), 'time_limit_s', 2700)),
  '{"error":"forbidden","detail":"exam_server_only"}'::jsonb,
  'Trang bản cũ (không gửi strict): báo tải lại trang, không mở phiên rồi chấm trắng');

-- Giờ server khi mở lại trang
select ok(e ->> 'server_now' is not null and e -> 'strict' = 'true' and e -> 'submitted' = 'false'
          and e -> 'deadline_at' = tests.get('s1') -> 'deadline_at'
          and (e ->> 'time_limit_s')::int = 2700, 'exam_state trả giờ của phiên')
from (select public.exam_state(tests.sid('s1')) as e) as t;

-- Lưu nháp: vượt trần 20 của phiên thường
reset role;
update public.exam_sessions set saves = 20 where id = tests.sid('s1');
select tests.login('member');
select is(tests.call('submit_exam', jsonb_build_object('session_id', tests.sid('s1'), 'final', false,
    'answers', tests.ans('f1', 'a'))) -> 'saves', '21'::jsonb, 'Phiên strict lưu nháp quá 20 lần');

-- Đang mở mà người soạn đổi giờ: phiên giữ giờ cũ
reset role;
update public.quizzes set settings = settings || '{"defaultTimeMin":5}' where item_id = tests.id('qf');
select tests.login('member');
select is((public.exam_state(tests.sid('s1')) ->> 'time_limit_s')::int, 2700,
  'Đổi cài đặt không đổi phiên đang mở');
reset role;

-- Trong khoảng chờ mạng: nhận câu trả lời, không tính trễ -------------------------------------------

select tests.overdue('s2', 30);
select is(public.finalize_expired_exams(), 0, 'Còn trong khoảng chờ: job chưa nộp thay');
select tests.login('member');
select ok(r -> 'correct' = '1' and r -> 'late' = 'false' and r -> 'auto_submitted' = 'false',
  'Nộp trong khoảng chờ: chấm đủ, không trễ')
from (select tests.call('submit_exam', jsonb_build_object('session_id', tests.sid('s2'),
        'answers', tests.ans('f1', 'a'))) as r) as t;
reset role;

-- Quá hạn: chỉ câu đã lưu ---------------------------------------------------------------------------

select tests.overdue('s1', 61);
select tests.login('member');
select tests.put('r1', tests.call('submit_exam', jsonb_build_object('session_id', tests.sid('s1'),
  'answers', jsonb_build_array(jsonb_build_object('q', tests.id('f1'), 'c', 'b'),
                               jsonb_build_object('q', tests.id('f2'), 'c', 'a')))));
select ok(tests.get('r1') -> 'correct' = '1' and tests.get('r1') -> 'wrong' = '0'
          and tests.get('r1') -> 'blank' = '1' and tests.get('r1') -> 'auto_submitted' = 'true'
          and tests.get('r1') -> 'late' = 'false' and tests.get('r1') -> 'duration_s' = '2700',
  'Gửi sau hạn: bỏ câu mới, chấm câu đã lưu, thời gian = giới hạn');
select is(public.exam_state(tests.sid('s1')) -> 'submitted', 'true'::jsonb, 'exam_state báo đã nộp');
reset role;
select is((select a.finished_at from public.attempts a join public.exam_sessions s
             on s.attempt_id = a.id where s.id = tests.sid('s1')),
  (select deadline_at from public.exam_sessions where id = tests.sid('s1')),
  'Lượt thi ghi xong đúng lúc hết giờ');

-- Job nộp thay (người học đóng trang) ----------------------------------------------------------------

select tests.login('member');
select tests.put('s3', tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qf'),
  'client_id', gen_random_uuid(), 'question_ids', tests.ids(array['f1', 'f2']), 'strict', true)));
select tests.call('submit_exam', jsonb_build_object('session_id', tests.sid('s3'), 'final', false,
  'answers', tests.ans('f2', 'a')));
select tests.login('visitor');
select tests.put('g1', tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qk'),
  'secret', repeat('ab', 32), 'question_ids', tests.ids(array['k1']), 'time_limit_s', null,
  'strict', true)));
select is((tests.get('g1') ->> 'time_limit_s')::int, 600, 'Khách, quiz kín: cũng bị cố định');
select is(tests.call('submit_exam', jsonb_build_object('session_id', tests.sid('g1'),
    'secret', repeat('ab', 32), 'final', false, 'answers', tests.ans('k1', 'a'))) -> 'final',
  'false'::jsonb, 'Khách lưu nháp: không lộ điểm');
select throws_ok(format('select public.exam_state(%L, %L)', tests.sid('g1'), repeat('cd', 32)),
  'P0001', 'not_found', 'Sai bí mật → not_found');
select throws_ok(format('select public.exam_state(%L)', tests.sid('s3')),
  'P0001', 'not_found', 'Phiên của tài khoản khác → not_found');
reset role;
select tests.overdue('s3', 61);
select tests.overdue('g1', 61);
select set_config('request.jwt.claims', '', true);
select is(public.finalize_expired_exams(), 2, 'Job nộp thay cả hai phiên quá hạn');
select is(public.finalize_expired_exams(), 0, 'Chạy lại không nộp hai lần');
select ok((select bool_and(auto_submitted and submitted_at = deadline_at and not late and correct = 1)
           from public.exam_sessions where id in (tests.sid('s3'), tests.sid('g1'))),
  'Nộp với câu đã lưu, giờ nộp = hạn nộp');
select is((select count(*)::int from public.attempts a join public.exam_sessions s
             on s.attempt_id = a.id where s.id = tests.sid('s3')), 1, 'Tài khoản có lượt thi');
select tests.login('member');
select ok(r -> 'replayed' = 'true' and r -> 'correct' = '1' and r -> 'blank' = '1',
  'Mở lại trang rồi nộp: nhận kết quả đã chấm')
from (select tests.call('submit_exam', jsonb_build_object('session_id', tests.sid('s3'),
        'answers', tests.ans('f1', 'a'))) as r) as t;

-- Thời gian tự chọn: như 023 --------------------------------------------------------------------------

select tests.put('c1', tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qc'),
  'client_id', gen_random_uuid(), 'question_ids', tests.ids(array['c1', 'c2']),
  'time_limit_s', 900)));
select ok((tests.get('c1') ->> 'time_limit_s')::int = 900 and tests.get('c1') -> 'strict' = 'false',
  'Tự chọn: dùng số giây người học chọn');
reset role;
select tests.overdue('c1', 3600);
select is(public.finalize_expired_exams(), 0, 'Job không đụng phiên tự chọn');
update public.exam_sessions set saves = 20 where id = tests.sid('c1');
select tests.login('member');
select is(tests.call('submit_exam', jsonb_build_object('session_id', tests.sid('c1'), 'final', false,
    'answers', '[]'::jsonb)), '{"error":"too_large","detail":"saves"}'::jsonb,
  'Phiên thường vẫn tối đa 20 lần lưu nháp');
select ok(r -> 'correct' = '2' and r -> 'late' = 'true' and r -> 'auto_submitted' = 'false',
  'Tự chọn, nộp trễ: vẫn chấm đủ, cờ late')
from (select tests.call('submit_exam', jsonb_build_object('session_id', tests.sid('c1'),
        'answers', tests.ans('c1', 'a') || tests.ans('c2', 'a'))) as r) as t;
select is(tests.call('submit_exam', jsonb_build_object('quiz_id', tests.id('qc'),
    'client_id', gen_random_uuid(), 'question_ids', tests.ids(array['c1']),
    'started_at', now(), 'answers', tests.ans('c1', 'a'))) -> 'time_unverified', 'true'::jsonb,
  'Tự chọn: vẫn làm offline rồi nộp được');
reset role;

select * from finish();
rollback;

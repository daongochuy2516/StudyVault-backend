-- Batch E bước 1: chấm bài thi phía server (023_exam_grading, D-51 thay D-07; D-52 bảng
-- question_asset_refs). Quiz kín (chỉ thi) không lộ đáp án trước khi nộp; sau khi nộp công tắc
-- showExplanationInExam bật → đáp án + lời giải của MỌI câu trong lần nộp (chủ dự án chốt
-- 2026-12-21); giới hạn exam_rate (khách: 10 phiên / mạng / 24 giờ trượt, chốt 2026-12-22); phiên
-- khách bị xoá 12 giờ sau khi tạo; quiz kín không có câu sai / ôn tập / question_stats.
-- Đặc tả: docs/project/baseline/12-decisions.md D-51, D-52; HANDOFF-batchE-plan.json migrations[0].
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
  ('member', tests.new_user('ex-member@test.local')),
  ('m2', tests.new_user('ex-m2@test.local')),
  ('rater', tests.new_user('ex-rater@test.local')),
  ('rater2', tests.new_user('ex-rater2@test.local')),
  ('rater3', tests.new_user('ex-rater3@test.local')),
  ('owner', tests.new_user('ex-owner@test.local'));
insert into auth.users (id, instance_id, aud, role, is_anonymous, created_at, updated_at,
                        raw_app_meta_data, raw_user_meta_data)
select w.id, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', true, now(),
       now(), '{}', '{}'
from tests.who w where w.name = 'guest';
update public.profiles set role = 'editor' where email = 'ex-owner@test.local';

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

-- Header của PostgREST cho lần gọi tiếp theo (null = không có header IP).
create function tests.hdr(p_ip text, p_xff text default null) returns void language sql as $$
  select set_config('request.headers', jsonb_strip_nulls(jsonb_build_object(
    'cf-connecting-ip', p_ip, 'x-forwarded-for', p_xff,
    'user-agent', 'Mozilla/5.0 (X11; Linux) Firefox/140.0'))::text, true);
$$;

-- Gọi một RPC một đối số jsonb; lỗi → {error, detail, state}.
create function tests.call(p_fn text, p_arg jsonb) returns jsonb language plpgsql as $$
declare
  v jsonb;
  v_detail text;
  v_state text;
begin
  execute format('select public.%I($1)', p_fn) into v using p_arg;
  return v;
exception when others then
  get stacked diagnostics v_detail = pg_exception_detail, v_state = returned_sqlstate;
  return jsonb_build_object('error', sqlerrm, 'detail', nullif(v_detail, ''), 'state', v_state);
end;
$$;

-- Chạy SQL trả jsonb; lỗi → {error, detail, state}.
create function tests.q(p_sql text) returns jsonb language plpgsql as $$
declare
  v jsonb;
  v_detail text;
  v_state text;
begin
  execute p_sql into v;
  return v;
exception when others then
  get stacked diagnostics v_detail = pg_exception_detail, v_state = returned_sqlstate;
  return jsonb_build_object('error', sqlerrm, 'detail', nullif(v_detail, ''), 'state', v_state);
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
select unnest(array['A', 'B', 'qe', 'qb', 'qp', 'qg', 'qd', 'qt', 'qx', 'la', 'se1', 'se2', 'sb',
                    'sp', 'sg', 'sd', 'st', 'sx', 'e1', 'e2', 'e3', 'e4', 'b1', 'b2', 'p1', 'g1',
                    'd1', 't1', 'x1']);

create function tests.id(p_name text) returns uuid language sql stable as $$
  select id from tests.id where name = p_name;
$$;

create function tests.ids(p_names text[]) returns jsonb language sql stable as $$
  select jsonb_agg(tests.id(n) order by o) from unnest(p_names) with ordinality as u(n, o);
$$;

-- Lưu giá trị giữa các bước (session id, kết quả…).
create table tests.kv (k text primary key, v jsonb);
create function tests.put(p_k text, p_v jsonb) returns jsonb language sql as $$
  insert into tests.kv values (p_k, p_v) on conflict (k) do update set v = excluded.v returning v;
$$;
create function tests.get(p_k text) returns jsonb language sql stable as $$
  select v from tests.kv where k = p_k;
$$;

-- Mở p_n phiên liền (tài khoản: client_id mới; khách: bí mật p_tag || i). Dừng ở lỗi đầu tiên.
create function tests.burst(p_quiz text, p_n int, p_tag text default null) returns jsonb
language plpgsql as $$
declare
  v jsonb;
  v_ok int := 0;
  v_ids jsonb := (select jsonb_agg(x.id) from (select tests.id(n) as id
                    from unnest(array['e1', 'b1', 'p1', 'g1']) as n) x);
begin
  for i in 1..p_n loop
    if p_tag is null then
      v := tests.call('start_exam', jsonb_build_object('quiz_id', tests.id(p_quiz),
             'client_id', gen_random_uuid(), 'question_ids', v_ids));
    else
      v := tests.call('start_exam', jsonb_build_object('quiz_id', tests.id(p_quiz),
             'secret', tests.secret(p_tag || i), 'question_ids', v_ids));
    end if;
    if v ? 'error' then
      return jsonb_build_object('ok', v_ok, 'last', v);
    end if;
    v_ok := v_ok + 1;
  end loop;
  return jsonb_build_object('ok', v_ok);
end;
$$;

-- Nộp (trắng) các phiên khách p_tag || 1..p_n.
create function tests.close_guest(p_tag text, p_n int) returns int language plpgsql as $$
declare
  v jsonb;
  v_ok int := 0;
begin
  for i in 1..p_n loop
    v := tests.call('submit_exam', jsonb_build_object('secret', tests.secret(p_tag || i),
                                                      'answers', '[]'::jsonb));
    if not v ? 'error' then
      v_ok := v_ok + 1;
    end if;
  end loop;
  return v_ok;
end;
$$;

grant select, insert, update on all tables in schema tests to anon, authenticated;
grant execute on all functions in schema tests to anon, authenticated;

-- Dữ liệu ----------------------------------------------------------------------------------
-- A công khai (chủ: owner). qe: chỉ thi (kín, mặc định chỉ tài khoản), 2 phần, đủ 4 kiểu câu, ảnh
-- ở đề / phương án / lời giải. qb: cả hai. qp: chỉ luyện tập. qg: chỉ thi nhưng mở cho khách.
-- qd: nháp. qt: trong thùng rác. la: bài học. B: không gian khác có qx.

insert into public.spaces (id, slug, title, visibility, status, owner_id) values
  (tests.id('A'), 'ex-a', 'Không gian A', 'public', 'published', tests.uid('owner')),
  (tests.id('B'), 'ex-b', 'Không gian B', 'public', 'published', tests.uid('owner'));

insert into public.items (id, space_id, type, slug, title, status, deleted_at) values
  (tests.id('qe'), tests.id('A'), 'quiz', 'qe', 'Thi kín', 'published', null),
  (tests.id('qb'), tests.id('A'), 'quiz', 'qb', 'Cả hai', 'published', null),
  (tests.id('qp'), tests.id('A'), 'quiz', 'qp', 'Luyện tập', 'published', null),
  (tests.id('qg'), tests.id('A'), 'quiz', 'qg', 'Thi mở cho khách', 'published', null),
  (tests.id('qd'), tests.id('A'), 'quiz', 'qd', 'Nháp', 'draft', null),
  (tests.id('qt'), tests.id('A'), 'quiz', 'qt', 'Thùng rác', 'published', now()),
  (tests.id('la'), tests.id('A'), 'lesson', 'la', 'Bài A', 'published', null),
  (tests.id('qx'), tests.id('B'), 'quiz', 'qx', 'Quiz B', 'published', null);

update public.quizzes set settings = '{"modes":["exam"]}' where item_id = tests.id('qe');
update public.quizzes set settings = '{"modes":["practice"]}' where item_id = tests.id('qp');
update public.quizzes set settings = '{"modes":["exam"],"examAccountsOnly":false}'
  where item_id = tests.id('qg');

insert into public.quiz_sections (id, quiz_id, key, title, sort_order) values
  (tests.id('se1'), tests.id('qe'), 'p1', 'Phần 1', 10),
  (tests.id('se2'), tests.id('qe'), 'p2', 'Phần 2', 20),
  (tests.id('sb'), tests.id('qb'), 'p1', 'Phần B', 10),
  (tests.id('sp'), tests.id('qp'), 'p1', 'Phần P', 10),
  (tests.id('sg'), tests.id('qg'), 'p1', 'Phần G', 10),
  (tests.id('sd'), tests.id('qd'), 'p1', 'Phần D', 10),
  (tests.id('st'), tests.id('qt'), 'p1', 'Phần T', 10),
  (tests.id('sx'), tests.id('qx'), 'p1', 'Phần X', 10);

insert into public.questions (id, section_id, number, type, stem_md, options, answer, explanation_md,
                              sort_order, flags)
values
  (tests.id('e1'), tests.id('se1'), 1, 'single', 'Câu một ![](asset:de-e1.png)',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"b"', 'Vì ![](asset:giai-e1.png)', 10,
   '{ai_unsure}'),
  (tests.id('e2'), tests.id('se1'), 2, 'multiple', 'Chọn số chẵn',
   '[{"id":"a","md":"2 ![](asset:pa-e2.png)"},{"id":"b","md":"3"},{"id":"c","md":"4"}]',
   '["a","c"]', null, 20, '{}'),
  (tests.id('e3'), tests.id('se2'), 1, 'true_false', 'Trời xanh',
   '[{"id":"a","md":"Đúng"},{"id":"b","md":"Sai"}]', '"a"', 'Giải e3', 10, '{}'),
  (tests.id('e4'), tests.id('se2'), 2, 'short_text', 'Thủ đô của Việt Nam?', '[]',
   '["Hà Nội","Ha Noi"]', 'Thủ đô', 20, '{}'),
  (tests.id('b1'), tests.id('sb'), 1, 'single', 'Câu B1',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"', 'Giải b1', 10, '{}'),
  (tests.id('b2'), tests.id('sb'), 2, 'single', 'Câu B2',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"b"', null, 20, '{}'),
  (tests.id('p1'), tests.id('sp'), 1, 'single', 'Câu P1',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"', 'Giải p1', 10, '{}'),
  (tests.id('g1'), tests.id('sg'), 1, 'single', 'Câu G1',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"', 'Giải g1', 10, '{}'),
  (tests.id('d1'), tests.id('sd'), 1, 'single', 'Câu D1',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"', null, 10, '{}'),
  (tests.id('t1'), tests.id('st'), 1, 'single', 'Câu T1',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"', null, 10, '{}'),
  (tests.id('x1'), tests.id('sx'), 1, 'single', 'Câu X1',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"', null, 10, '{}');

insert into public.assets (space_id, item_id, name, storage_path, mime, size_bytes, width, height)
values
  (tests.id('A'), null, 'de-e1.png', tests.id('A')::text || '/_shared/de-e1.png', 'image/png', 100, 10, 10),
  (tests.id('A'), null, 'pa-e2.png', tests.id('A')::text || '/_shared/pa-e2.png', 'image/png', 100, 10, 10),
  (tests.id('A'), tests.id('qe'), 'giai-e1.png',
   tests.id('A')::text || '/' || tests.id('qe')::text || '/giai-e1.png', 'image/png', 100, 10, 10);

-- Cấu trúc ---------------------------------------------------------------------------------

select ok(exists (select 1 from public.app_migrations where id = '023_exam_grading'),
  '023_exam_grading đã ghi sổ');
select ok((select bool_and(c.relrowsecurity) from pg_class c
           where c.oid in ('public.exam_sessions'::regclass, 'public.exam_rate'::regclass,
                           'public.question_asset_refs'::regclass)),
  'exam_sessions / exam_rate / question_asset_refs bật RLS');
select is((select count(*)::int from pg_policies
           where schemaname = 'public'
             and tablename in ('exam_sessions', 'exam_rate', 'question_asset_refs')), 0,
  'Ba bảng mới không có policy nào');
select ok(not has_table_privilege('anon', 'public.exam_sessions', 'select')
          and not has_table_privilege('authenticated', 'public.exam_sessions', 'select')
          and not has_table_privilege('authenticated', 'public.exam_sessions', 'insert')
          and not has_table_privilege('authenticated', 'public.exam_rate', 'select')
          and not has_table_privilege('anon', 'public.question_asset_refs', 'select')
          and not has_table_privilege('authenticated', 'public.question_asset_refs', 'select'),
  'Client không có quyền gì trên ba bảng mới');
select is((select count(*)::int from pg_publication_tables
           where schemaname = 'public'
             and tablename in ('questions', 'exam_sessions', 'exam_rate', 'attempts',
                               'question_stats')), 0,
  'Không publication nào chứa questions / exam_sessions / exam_rate / attempts / question_stats');
select ok(exists (select 1 from cron.job where jobname = 'studyvault-prune-exams'
                  and schedule = '40 * * * *' and command = 'select public.prune_exam_data()'),
  'Có job pg_cron studyvault-prune-exams mỗi giờ (phút 40)');

select ok(has_function_privilege('anon', 'public.get_quiz_content(uuid, text)', 'execute')
          and has_function_privilege('anon', 'public.start_exam(jsonb)', 'execute')
          and has_function_privilege('anon', 'public.submit_exam(jsonb)', 'execute')
          and has_function_privilege('anon', 'public.get_exam_review(uuid, text)', 'execute')
          and has_function_privilege('anon', 'public.check_embedded_answers(uuid, jsonb)', 'execute'),
  'Khách gọi được get_quiz_content / start_exam / submit_exam / get_exam_review / check_embedded_answers');
select ok(not has_function_privilege('anon', 'public.my_revealed_answers(uuid)', 'execute')
          and has_function_privilege('authenticated', 'public.my_revealed_answers(uuid)', 'execute'),
  'my_revealed_answers chỉ cho authenticated');
select is((select count(*)::int
           from unnest(array['quiz_modes(jsonb)', 'quiz_allows(uuid, text)', 'quiz_is_secret(uuid)',
                             'quiz_reveal(uuid)', 'quiz_guest_allowed(uuid)', 'quiz_payload(uuid, text)',
                             'quiz_asset_names(uuid, text[], uuid[])', 'quiz_assets_json(uuid, text[])',
                             'quiz_paper_json(uuid)', 'exam_limits()', 'exam_headers()',
                             'exam_client_net(jsonb)', 'exam_rate_key(text, text)',
                             'exam_rate_key_day(date, text, text)', 'exam_rate_hit(text, bytea)',
                             'exam_rate_hit_rolling(text, text)', 'exam_valid_choice(jsonb)',
                             'exam_compact_choice(text, jsonb)',
                             'exam_secret_hash(text)', 'exam_session_for(uuid, text, boolean)',
                             'exam_revealed_ids(uuid)', 'exam_result(uuid, boolean)',
                             'exam_create(jsonb, boolean)', 'prune_exam_data()',
                             'questions_sync_asset_refs()', 'quiz_settings_clean(jsonb)']) as f(sig)
           where has_function_privilege('anon', ('public.' || f.sig)::regprocedure, 'execute')
              or has_function_privilege('authenticated', ('public.' || f.sig)::regprocedure, 'execute')
              or has_function_privilege('public', ('public.' || f.sig)::regprocedure, 'execute')), 0,
  'Hàm phụ không cấp cho client');
select ok((select bool_and(p.prosecdef and 'search_path=""' = any (p.proconfig))
           from pg_proc p
           where p.oid in ('public.get_quiz_content(uuid, text)'::regprocedure,
                           'public.start_exam(jsonb)'::regprocedure,
                           'public.submit_exam(jsonb)'::regprocedure,
                           'public.get_exam_review(uuid, text)'::regprocedure,
                           'public.my_revealed_answers(uuid)'::regprocedure,
                           'public.check_embedded_answers(uuid, jsonb)'::regprocedure)),
  'RPC mới là security definer, search_path = ''''');
select is((select provolatile::text from pg_proc where oid = 'public.get_quiz(uuid)'::regprocedure),
  's', 'get_quiz về lại stable (026 bỏ ops_touch)');
select is((select provolatile::text from pg_proc
           where oid = 'public.get_exam_review(uuid, text)'::regprocedure),
  'v', 'get_exam_review volatile: PostgREST chỉ nhận POST, bí mật khách không lên URL');

-- quiz_settings_clean: examAccountsOnly ----------------------------------------------------

select lives_ok(format($$ update public.quizzes set settings = settings || '{"examAccountsOnly":true}'
                          where item_id = %L $$, tests.id('qb')),
  'examAccountsOnly boolean được nhận');
select throws_ok(format($$ update public.quizzes set settings = '{"examAccountsOnly":"x"}'
                           where item_id = %L $$, tests.id('qb')),
  'P0001', 'invalid_settings', 'examAccountsOnly không phải boolean → invalid_settings');
select throws_ok(format($$ update public.quizzes set settings = '{"khac":1}' where item_id = %L $$,
                        tests.id('qb')),
  'P0001', 'invalid_settings', 'Khoá lạ vẫn bị từ chối');
update public.quizzes set settings = settings - 'examAccountsOnly' where item_id = tests.id('qb');

-- examAccountsOnly null = bỏ khoá (save_quiz_settings gộp bằng ||, không thì không xoá được).
select tests.login('owner');
select ok(tests.q(format($$ select public.save_quiz_settings(%L, '{"examAccountsOnly":true}') $$,
                         tests.id('qb'))) ->> 'examAccountsOnly' = 'true', 'Người soạn đặt examAccountsOnly');
select ok(not tests.q(format($$ select public.save_quiz_settings(%L, '{"examAccountsOnly":null}') $$,
                             tests.id('qb'))) ? 'examAccountsOnly', 'Gửi null: trả về không còn khoá');
reset role;
select ok(not (select settings ? 'examAccountsOnly' from public.quizzes where item_id = tests.id('qb')),
  'examAccountsOnly null → khoá bị bỏ khỏi settings đã lưu (về mặc định theo chế độ)');

-- question_asset_refs ----------------------------------------------------------------------

select is((select array_agg(r.name || '@' || r.part order by r.name, r.part)
           from public.question_asset_refs r where r.quiz_id = tests.id('qe')),
  array['de-e1.png@stem', 'giai-e1.png@explanation', 'pa-e2.png@option'],
  'Trigger ghi ảnh theo phần (đề / phương án / lời giải)');
insert into tests.id (name) values ('b3');
insert into public.questions (id, section_id, number, type, stem_md, options, answer, explanation_md)
values (tests.id('b3'), tests.id('sb'), 3, 'single', 'Đề asset:x1.png',
        '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"', 'Giải asset:y1.png');
select is((select array_agg(r.name || '@' || r.part order by r.name)
           from public.question_asset_refs r where r.question_id = tests.id('b3')),
  array['x1.png@stem', 'y1.png@explanation'], 'Insert: ghi ref');
update public.questions set stem_md = 'Đề asset:x2.png' where id = tests.id('b3');
select is((select array_agg(r.name || '@' || r.part order by r.name)
           from public.question_asset_refs r where r.question_id = tests.id('b3')),
  array['x2.png@stem', 'y1.png@explanation'], 'Sửa đề: ref cũ bỏ, ref mới thêm, lời giải giữ');
update public.questions set sort_order = 99 where id = tests.id('b3');
select is((select count(*)::int from public.question_asset_refs r
           where r.question_id = tests.id('b3')), 2, 'Sửa thứ tự: ref không đổi');
delete from public.questions where id = tests.id('b3');
select is((select count(*)::int from public.question_asset_refs r
           where r.question_id = tests.id('b3')), 0, 'Xoá câu: ref xoá theo');

-- Thu quyền cột + get_quiz / export_quiz cũ trên quiz kín ----------------------------------

select tests.login('visitor');
select throws_ok('select answer from public.questions', '42501', null,
  'Khách không đọc thẳng questions.answer');
select throws_ok('select explanation_md from public.questions', '42501', null,
  'Khách không đọc thẳng questions.explanation_md');
select lives_ok('select id, stem_md, options, type from public.questions',
  'Khách vẫn đọc được các cột khác');
reset role;

select tests.login('member');
select throws_ok('select x.answer from public.quiz_sections s join public.questions x on x.section_id = s.id',
  '42501', null, 'Thành viên không đọc answer qua join');
select is(tests.e(tests.q(format('select public.get_quiz(%L)', tests.id('qe')))),
  'forbidden:exam_server_only', 'get_quiz quiz kín, người học: bị từ chối (036)');
-- 026 (bước 2): quiz cho luyện tập cũng không còn đáp án qua get_quiz / export_quiz.
select is(tests.q(format('select public.get_quiz(%L)', tests.id('qb'))) #> '{questions,0,answer}',
  'null'::jsonb, 'get_quiz quiz cho luyện tập, người học: answer null (026)');
select ok(not jsonb_path_exists(tests.q(format('select public.get_quiz(%L)', tests.id('qb'))),
                                '$.questions[*] ? (@.answer != null || @.explanation_md != null)'),
  'get_quiz quiz cho luyện tập, người học: không câu nào có đáp án / giải thích (026)');
select is(tests.q(format('select public.get_quiz(%L)', tests.id('qp'))) #> '{questions,0,answer}',
  'null'::jsonb, 'get_quiz quiz chỉ luyện tập, người học: answer null (026)');
select is(jsonb_array_length(tests.q(format('select public.get_quiz(%L)', tests.id('qb'))) -> 'questions'),
  2, 'get_quiz người học vẫn nhận đủ câu (đề + phương án)');
select is(tests.e(tests.q(format('select public.export_quiz(%L)', tests.id('qe')))),
  'forbidden:secret_quiz', 'export_quiz quiz kín, người học → forbidden secret_quiz');
select is(tests.q(format('select public.export_quiz(%L)', tests.id('qe'))) ->> 'state', '42501',
  'export_quiz quiz kín: SQLSTATE 42501');
select is(tests.e(tests.q(format('select public.export_quiz(%L)', tests.id('qb')))),
  'forbidden', 'export_quiz quiz cho luyện tập, người học → forbidden (026)');
select is(tests.q(format('select public.export_quiz(%L)', tests.id('qp'))) ->> 'state', '42501',
  'export_quiz quiz chỉ luyện tập, người học: SQLSTATE 42501 (026)');
reset role;
select tests.login('visitor');
select is(tests.q(format('select public.get_quiz(%L)', tests.id('qb'))) #> '{questions,0,answer}',
  'null'::jsonb, 'get_quiz khách: answer null (026)');
select is(tests.e(tests.q(format('select public.export_quiz(%L)', tests.id('qb')))),
  'forbidden', 'export_quiz khách → forbidden (026)');
reset role;
-- 026 bỏ ops_touch: gọi get_quiz không ghi gì (bộ đếm cũ, nếu có, giữ nguyên).
create temp table tests_touch as
  select (select o.value from public.ops_status o where o.key = 'legacy.get_quiz.viewer') as v;
select tests.login('member');
select tests.q(format('select public.get_quiz(%L)', tests.id('qb')));
reset role;
select is((select o.value from public.ops_status o where o.key = 'legacy.get_quiz.viewer'),
  (select v from tests_touch), 'get_quiz không còn ghi ops_touch legacy.get_quiz.viewer (026)');

select tests.login('owner');
select is(tests.q(format('select public.get_quiz(%L)', tests.id('qe'))) #> '{questions,0,answer}',
  '"b"'::jsonb, 'get_quiz quiz kín, người sửa được: đủ đáp án');
select is(tests.q(format('select public.export_quiz(%L)', tests.id('qe'))) #> '{sections,0,questions,0,answer}',
  '"B"'::jsonb, 'export_quiz quiz kín, người sửa được: đủ');
select is(tests.q(format('select public.get_quiz(%L)', tests.id('qb'))) #> '{questions,0,answer}',
  '"a"'::jsonb, 'get_quiz quiz cho luyện tập, người sửa được: đủ đáp án (026 giữ nguyên)');
select is(tests.q(format('select public.export_quiz(%L)', tests.id('qb'))) ->> 'format',
  'studyvault.quiz', 'export_quiz quiz cho luyện tập, người sửa được: được (026 giữ nguyên)');
reset role;

-- get_quiz_content ---------------------------------------------------------------------------

-- 036: người học không xin được `questions` của quiz kín; người sửa được vẫn xin được, để kiểm hình dạng.
select tests.login('owner');
select tests.put('vq', tests.q(format('select public.get_quiz_content(%L, ''questions'')', tests.id('qe'))));
select is(tests.get('vq') -> 'answers_included', 'false'::jsonb, 'questions: answers_included = false');
select ok(not jsonb_path_exists(tests.get('vq'),
                                '$.questions[*] ? (@.answer != null || @.explanation_md != null)'),
  'questions: không câu nào có answer / explanation_md khác null');
select is((select jsonb_agg(e -> 'has_explanation' order by o)
           from jsonb_array_elements(tests.get('vq') -> 'questions') with ordinality as t(e, o)),
  '[true, false, true, true]'::jsonb, 'questions: has_explanation đúng từng câu');
select is((select jsonb_agg(e ->> 'name' order by e ->> 'name')
           from jsonb_array_elements(tests.get('vq') -> 'assets') as t(e)),
  '["de-e1.png", "pa-e2.png"]'::jsonb, 'questions: ảnh của đề + phương án, không có ảnh lời giải');
select is(tests.get('vq') -> 'paper', 'null'::jsonb, 'paper null khi quiz không có file đề');
select is(tests.get('vq') -> 'exam_accounts_only', 'true'::jsonb,
  'Quiz kín không ghi examAccountsOnly: exam_accounts_only = true (mặc định chỉ tài khoản)');
select ok(not (tests.get('vq') -> 'settings') ? 'examAccountsOnly',
  'settings chỉ chứa khoá đã lưu: không chèn examAccountsOnly suy ra');
select is(tests.get('vq') #> '{questions,0,flags}', '[]'::jsonb, 'questions: flags rỗng');
select tests.login('visitor');
select is(tests.e(tests.q(format('select public.get_quiz_content(%L, ''questions'')', tests.id('qe')))),
  'forbidden:exam_server_only', 'questions trên quiz kín, khách: bị từ chối (036)');
select is(tests.q(format('select public.get_quiz_content(%L, ''setup'')', tests.id('qg')))
            -> 'exam_accounts_only', 'false'::jsonb, 'examAccountsOnly false ghi rõ: mở cho khách');
select is(tests.q(format('select public.get_quiz_content(%L, ''setup'')', tests.id('qg')))
            #> '{settings,examAccountsOnly}', 'false'::jsonb, 'Khoá đã lưu vẫn có trong settings');
select is(tests.q(format('select public.get_quiz_content(%L, ''questions'')', tests.id('qb')))
            -> 'exam_accounts_only', 'false'::jsonb, 'Quiz cho luyện tập: mặc định mở cho khách');
select is(tests.e(tests.q(format('select public.get_quiz_content(%L, ''practice'')', tests.id('qe')))),
  'forbidden:mode_not_allowed:practice', 'practice trên quiz chỉ thi → forbidden');
select is(tests.q(format('select public.get_quiz_content(%L, ''practice'')', tests.id('qe'))) ->> 'state',
  '42501', 'practice trên quiz chỉ thi: SQLSTATE 42501');
select is(tests.q(format('select public.get_quiz_content(%L, ''practice'')', tests.id('qb'))) #> '{questions,0,answer}',
  '"a"'::jsonb, 'practice trên quiz cho luyện tập: có đáp án');
select is(tests.q(format('select public.get_quiz_content(%L, ''practice'')', tests.id('qb'))) -> 'answers_included',
  'true'::jsonb, 'practice: answers_included = true');
select is(tests.e(tests.q(format('select public.get_quiz_content(%L, ''edit'')', tests.id('qb')))),
  'forbidden', 'edit bởi người học → forbidden');
select is(tests.e(tests.q(format('select public.get_quiz_content(%L, ''x'')', tests.id('qb')))),
  'invalid_input:mode', 'mode lạ → invalid_input');
select is(tests.e(tests.q(format('select public.get_quiz_content(%L, ''questions'')', tests.id('qd')))),
  'not_found', 'Quiz nháp với khách → not_found');
select is(tests.e(tests.q(format('select public.get_quiz_content(%L, ''questions'')', gen_random_uuid()))),
  'not_found', 'Id lạ → not_found');
reset role;

select tests.login('owner');
select is(tests.q(format('select public.get_quiz_content(%L, ''edit'')', tests.id('qe'))) #> '{questions,0,flags}',
  '["ai_unsure"]'::jsonb, 'edit: người sửa được thấy flags');
select ok(not (tests.q(format('select public.get_quiz_content(%L, ''edit'')', tests.id('qe'))) -> 'settings')
              ? 'examAccountsOnly'
          and tests.q(format('select public.get_quiz_content(%L, ''edit'')', tests.id('qe')))
                -> 'exam_accounts_only' = 'true'::jsonb,
  'edit: settings là bản đã lưu (không có examAccountsOnly), exam_accounts_only là giá trị đang dùng');
select is(tests.q(format('select public.get_quiz_content(%L, ''practice'')', tests.id('qe'))) #> '{questions,0,answer}',
  '"b"'::jsonb, 'practice trên quiz kín: người sửa được bỏ qua chế độ');
select is(tests.q(format('select public.get_quiz_content(%L, ''practice'')', tests.id('qe'))) #> '{questions,0,flags}',
  '[]'::jsonb, 'practice: flags rỗng kể cả người sửa được');
select is((select jsonb_agg(e ->> 'name' order by e ->> 'name')
           from jsonb_array_elements(tests.q(format('select public.get_quiz_content(%L, ''edit'')',
                                                    tests.id('qe'))) -> 'assets') as t(e)),
  '["de-e1.png", "giai-e1.png", "pa-e2.png"]'::jsonb, 'edit: đủ ảnh kể cả lời giải');
reset role;

-- start_exam -----------------------------------------------------------------------------------

select tests.login('visitor');
select tests.hdr('198.51.100.1');
select is(tests.e(tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qe'),
            'secret', tests.secret('v-qe'), 'question_ids', tests.ids(array['e1'])))),
  'forbidden:accounts_only', 'Khách trên quiz chỉ thi (mặc định chỉ tài khoản) → forbidden accounts_only');
select is(tests.e(tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qp'),
            'secret', tests.secret('v-qp'), 'question_ids', tests.ids(array['p1'])))),
  'forbidden:mode_not_allowed:exam', 'Quiz chỉ luyện tập → forbidden mode_not_allowed:exam');
select is(tests.e(tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qg'),
            'secret', 'xyz', 'question_ids', tests.ids(array['g1'])))),
  'invalid_input:secret', 'Bí mật sai dạng → invalid_input');
select is(tests.e(tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qt'),
            'secret', tests.secret('v-qt'), 'question_ids', tests.ids(array['t1'])))),
  'not_found', 'Quiz trong thùng rác → not_found');
reset role;

update public.quizzes set settings = settings || '{"examAccountsOnly":true}' where item_id = tests.id('qb');
select tests.login('visitor');
select is(tests.e(tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qb'),
            'secret', tests.secret('v-qb'), 'question_ids', tests.ids(array['b1'])))),
  'forbidden:accounts_only', 'Quiz cả hai + examAccountsOnly true → khách bị từ chối');
reset role;
update public.quizzes set settings = settings - 'examAccountsOnly' where item_id = tests.id('qb');

select tests.login('owner');
select ok(not tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qp'),
            'client_id', gen_random_uuid(), 'question_ids', tests.ids(array['p1']))) ? 'error',
  'Người sửa được thi thử quiz chỉ luyện tập');
reset role;

select tests.login('member');
select tests.put('m1c', to_jsonb(gen_random_uuid()));
select tests.put('m1', tests.call('start_exam', jsonb_build_object(
  'quiz_id', tests.id('qe'), 'client_id', tests.get('m1c'), 'time_limit_s', 3600,
  'question_ids', tests.ids(array['e3', 'b1', 'e1', 'e2', 'e4']) || to_jsonb(gen_random_uuid()),
  'config', '{"order":"x"}'::jsonb)));
select is(tests.get('m1') -> 'question_ids', tests.ids(array['e3', 'e1', 'e2', 'e4']),
  'Id câu không thuộc quiz bị bỏ, giữ thứ tự gửi');
select is((tests.get('m1') ->> 'deadline_at')::timestamptz - (tests.get('m1') ->> 'started_at')::timestamptz,
  interval '1 hour', 'deadline_at = started_at + time_limit_s');
select is(tests.get('m1') -> 'time_unverified', 'false'::jsonb, 'Mở online: time_unverified false');
select is(tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qe'),
            'client_id', tests.get('m1c'), 'question_ids', tests.ids(array['e1']))) -> 'session_id',
  tests.get('m1') -> 'session_id', 'Idempotent theo client_id: trả phiên cũ');
select is(tests.e(tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qb'),
            'client_id', tests.get('m1c'), 'question_ids', tests.ids(array['b1'])))),
  'invalid_input:client_id', 'client_id đã dùng cho quiz khác → invalid_input');
select is(tests.e(tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qe'),
            'client_id', gen_random_uuid(), 'question_ids', tests.ids(array['b1', 'x1'])))),
  'invalid_input:question_ids', 'Mọi id đều ngoài quiz → invalid_input');
select is(tests.e(tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qe'),
            'client_id', gen_random_uuid(),
            'question_ids', (select jsonb_agg(gen_random_uuid()) from generate_series(1, 2001))))),
  'too_large:question_ids', '> 2000 câu → too_large');
select is(tests.e(tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qe'),
            'client_id', gen_random_uuid(), 'question_ids', tests.ids(array['e1', 'e1'])))),
  'invalid_input:question_ids', 'Id trùng → invalid_input');
select is(tests.e(tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qe'),
            'question_ids', tests.ids(array['e1'])))),
  'invalid_input:client_id', 'Tài khoản thiếu client_id → invalid_input');
select is(tests.e(tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qe'),
            'client_id', gen_random_uuid(), 'question_ids', tests.ids(array['e1']), 'time_limit_s', 30))),
  'invalid_input:time_limit_s', 'time_limit_s < 60 → invalid_input');
select is(tests.e(tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qe'),
            'client_id', gen_random_uuid(), 'question_ids', tests.ids(array['e1']),
            'config', jsonb_build_object('x', repeat('y', 5000))))),
  'too_large:config', 'config > 4 KB → too_large');
reset role;

-- submit_exam: tài khoản, quiz kín, công tắc tắt -------------------------------------------------

select tests.login('member');
select tests.put('m1s', tests.call('submit_exam', jsonb_build_object(
  'session_id', tests.get('m1') -> 'session_id', 'final', false,
  'answers', jsonb_build_array(jsonb_build_object('q', tests.id('e1'), 'c', 'a')))));
select is((select array_agg(k order by k) from jsonb_object_keys(tests.get('m1s')) as k),
  array['deadline_at', 'final', 'saved', 'saves', 'server_now', 'session_id'],
  'Lưu nháp: chỉ trạng thái, không có điểm / kết quả');
select ok(tests.get('m1s')::text !~ '"(ok|answer|correct|results|score_pct)"',
  'Lưu nháp: không có ok / answer / correct / results');
select is(tests.get('m1s') -> 'saved', '1'::jsonb, 'Lưu nháp: đã lưu 1 câu');
select is(tests.e(tests.call('submit_exam', jsonb_build_object(
            'session_id', tests.get('m1') -> 'session_id', 'final', false,
            'answers', (select jsonb_agg(jsonb_build_object('q', gen_random_uuid(), 'c', 'a'))
                        from generate_series(1, 501))))),
  'too_large:answers', '> 500 câu mỗi lần → too_large');
select is(tests.e(tests.call('submit_exam', jsonb_build_object(
            'session_id', tests.get('m1') -> 'session_id', 'final', false,
            'answers', jsonb_build_array(jsonb_build_object('q', tests.id('e1'), 'c', 5))))),
  'invalid_input:answer', 'Lựa chọn sai kiểu → invalid_input');
select is(tests.e(tests.call('submit_exam', jsonb_build_object(
            'session_id', tests.get('m1') -> 'session_id', 'final', false,
            'answers', jsonb_build_array(jsonb_build_object('q', tests.id('e1'), 'c', 'a'),
                                         jsonb_build_object('q', tests.id('e1'), 'c', 'b'))))),
  'invalid_input:duplicate_q', 'Câu trùng trong một lần gửi → invalid_input');
select is(tests.e(tests.q(format('select public.get_exam_review(%L)', tests.get('m1') ->> 'session_id'))),
  'not_submitted', 'get_exam_review phiên chưa nộp → not_submitted');

-- Nộp: e1 sửa thành b (đúng), e2 [c,a] (đúng), e3 bỏ trống, e4 short_text chuẩn hoá (đúng), b1
-- ngoài phiên (bỏ qua).
select tests.put('m1r', tests.call('submit_exam', jsonb_build_object(
  'session_id', tests.get('m1') -> 'session_id',
  'answers', jsonb_build_array(
    jsonb_build_object('q', tests.id('e1'), 'c', 'b'),
    jsonb_build_object('q', tests.id('e2'), 'c', '["c","a"]'::jsonb),
    jsonb_build_object('q', tests.id('e3'), 'c', null),
    jsonb_build_object('q', tests.id('e4'), 'c', '  HÀ   nội '),
    jsonb_build_object('q', tests.id('b1'), 'c', 'a')))));
select is(tests.get('m1r') -> 'correct', '3'::jsonb, 'Chấm: 3 đúng');
select is(tests.get('m1r') -> 'wrong', '0'::jsonb, 'Chấm: 0 sai');
select is(tests.get('m1r') -> 'blank', '1'::jsonb, 'Chấm: 1 bỏ trống (câu không trả lời)');
select is(tests.get('m1r') -> 'total', '4'::jsonb, 'Chấm: tổng = số câu của phiên (câu ngoài phiên bỏ qua)');
select is(tests.get('m1r') -> 'score_pct', '75'::jsonb, 'score_pct = progress_score_pct');
select is(tests.get('m1r') -> 'reveal', 'false'::jsonb, 'Công tắc tắt: reveal false');
select ok(not jsonb_path_exists(tests.get('m1r'), '$.**.ok')
          and not jsonb_path_exists(tests.get('m1r'), '$.**.answer')
          and not jsonb_path_exists(tests.get('m1r'), '$.**.explanation_md'),
  'Công tắc tắt: không có ok / answer / explanation_md ở đâu cả');
select is(tests.get('m1r') -> 'results',
  jsonb_build_array(jsonb_build_object('q', tests.id('e3'), 'c', null),
                    jsonb_build_object('q', tests.id('e1'), 'c', 'b'),
                    jsonb_build_object('q', tests.id('e2'), 'c', '["c","a"]'::jsonb),
                    jsonb_build_object('q', tests.id('e4'), 'c', '  HÀ   nội ')),
  'Công tắc tắt: results = [{q, c}] theo thứ tự phiên');
select is(tests.get('m1r') -> 'per_section', '[]'::jsonb, 'Công tắc tắt: per_section rỗng');
select is(tests.get('m1r') -> 'assets', '[]'::jsonb, 'Công tắc tắt: assets rỗng');
select is(tests.get('m1r') -> 'late', 'false'::jsonb, 'Nộp trong hạn: late false');
select is((tests.call('submit_exam', jsonb_build_object('session_id', tests.get('m1') -> 'session_id',
             'answers', jsonb_build_array(jsonb_build_object('q', tests.id('e3'), 'c', 'b'))))) - 'replayed',
  tests.get('m1r') - 'replayed', 'Gửi lại sau khi nộp: cùng kết quả, không chấm lại');
select is(tests.call('submit_exam', jsonb_build_object('session_id', tests.get('m1') -> 'session_id',
            'answers', '[]'::jsonb)) -> 'replayed', 'true'::jsonb, 'Gửi lại: replayed true');
select is(tests.q(format('select public.get_exam_review(%L)', tests.get('m1') ->> 'session_id')) - 'replayed',
  tests.get('m1r') - 'replayed', 'get_exam_review = kết quả lúc nộp');
reset role;

-- Đối chiếu chấm với progress_grade (013, bộ mẫu chung) và dữ liệu đã lưu.
select ok((select bool_and(coalesce(r.e -> 'ok', 'null'::jsonb)
                           = coalesce(to_jsonb(public.progress_grade(x.type, x.answer, r.e -> 'c')),
                                      'null'::jsonb))
           from public.exam_sessions s
           cross join lateral jsonb_array_elements(s.results) as r(e)
           join public.questions x on x.id = (r.e ->> 'q')::uuid
           where s.id = (tests.get('m1') ->> 'session_id')::uuid),
  'ok đã lưu = progress_grade trên cả 4 kiểu câu');
select is(public.progress_grade('short_text', '["Hà Nội","Ha Noi"]', '"  HÀ   nội "'), true,
  'short_text: chuẩn hoá dấu / hoa thường / khoảng trắng như bộ mẫu 013');
select is((select a.answers from public.attempts a
           where a.client_id = (tests.get('m1') ->> 'session_id')::uuid), '[]'::jsonb,
  'Lượt thi của quiz kín trong attempts: answers rỗng');
select is((select a.mode || '|' || a.correct || '|' || a.total from public.attempts a
           where a.user_id = tests.uid('member')
             and a.client_id = (tests.get('m1') ->> 'session_id')::uuid), 'exam|3|4',
  'attempts: client_id = id phiên, mode exam, điểm đúng');
select is(tests.get('m1r') -> 'attempt_id',
  (select to_jsonb(a.id) from public.attempts a
   where a.client_id = (tests.get('m1') ->> 'session_id')::uuid), 'attempt_id trả về khớp');
select is((select count(*)::int from public.question_stats
           where user_id = tests.uid('member') and quiz_id = tests.id('qe')), 0,
  'Quiz kín: không ghi question_stats');

-- Công tắc bật: đáp án + lời giải của MỌI câu trong lần nộp (kể cả bỏ trống), đọc lúc xem ----------

update public.quizzes set settings = settings || '{"showExplanationInExam":true}'
  where item_id = tests.id('qe');
select tests.login('member');
select tests.put('m1on', tests.q(format('select public.get_exam_review(%L)', tests.get('m1') ->> 'session_id')));
select is(tests.get('m1on') -> 'reveal', 'true'::jsonb, 'Bật công tắc: reveal true ngay (đọc lúc xem)');
select is(tests.get('m1on') #> '{results,0}',
  jsonb_build_object('q', tests.id('e3'), 'c', null, 'ok', null, 'answer', 'a',
                     'explanation_md', 'Giải e3'),
  'Bật: câu bỏ trống cũng có đáp án + lời giải (chủ dự án chốt)');
select is(tests.get('m1on') #> '{results,1}',
  jsonb_build_object('q', tests.id('e1'), 'c', 'b', 'ok', true, 'answer', 'b',
                     'explanation_md', 'Vì ![](asset:giai-e1.png)'),
  'Bật: câu đã trả lời có ok + đáp án + lời giải');
select is(tests.get('m1on') -> 'per_section',
  jsonb_build_array(
    jsonb_build_object('section_id', tests.id('se1'), 'correct', 2, 'wrong', 0, 'blank', 0, 'total', 2),
    jsonb_build_object('section_id', tests.id('se2'), 'correct', 1, 'wrong', 0, 'blank', 1, 'total', 2)),
  'Bật: per_section theo phần');
select is((select jsonb_agg(e ->> 'name') from jsonb_array_elements(tests.get('m1on') -> 'assets') as t(e)),
  '["giai-e1.png"]'::jsonb, 'Bật: assets = ảnh lời giải của câu được lộ');
select is(tests.get('m1on') -> 'correct', '3'::jsonb, 'Bật: điểm không đổi');
reset role;

update public.quizzes set settings = settings || '{"showExplanationInExam":false}'
  where item_id = tests.id('qe');
select tests.login('member');
select ok(not jsonb_path_exists(tests.q(format('select public.get_exam_review(%L)',
                                               tests.get('m1') ->> 'session_id')), '$.**.answer'),
  'Tắt lại: get_exam_review ẩn đáp án ngay');
reset role;

-- Người khác / khách không xem được phiên của tài khoản.
select tests.login('m2');
select is(tests.e(tests.q(format('select public.get_exam_review(%L)', tests.get('m1') ->> 'session_id'))),
  'not_found', 'Tài khoản khác → not_found');
select is(tests.e(tests.call('submit_exam', jsonb_build_object('session_id', tests.get('m1') -> 'session_id',
            'answers', '[]'::jsonb))), 'not_found', 'Tài khoản khác nộp vào phiên người khác → not_found');
reset role;
select tests.login('visitor');
select is(tests.e(tests.q(format('select public.get_exam_review(%L, %L)', tests.get('m1') ->> 'session_id',
                                 tests.secret('bất kỳ')))),
  'not_found', 'Khách với phiên của tài khoản → not_found');
reset role;

-- my_revealed_answers ------------------------------------------------------------------------------

-- m2 nộp phiên chỉ gồm e1, e3 (e3 trả lời sai) trên quiz kín.
select tests.login('m2');
select tests.put('m2s', tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qe'),
  'client_id', gen_random_uuid(), 'question_ids', tests.ids(array['e1', 'e3']))));
select tests.put('m2r', tests.call('submit_exam', jsonb_build_object('session_id', tests.get('m2s') -> 'session_id',
  'answers', jsonb_build_array(jsonb_build_object('q', tests.id('e3'), 'c', 'b')))));
select is(tests.get('m2r') -> 'wrong', '1'::jsonb, 'm2: e3 sai');
select is(tests.q(format('select public.my_revealed_answers(%L)', tests.id('qe'))),
  '{"reveal": false, "answers": [], "assets": []}'::jsonb, 'my_revealed_answers tắt: rỗng');
-- Phiên dở (chưa nộp) có e2: không được tính.
select ok(not tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qe'),
  'client_id', gen_random_uuid(), 'question_ids', tests.ids(array['e2']))) ? 'error', 'm2 mở phiên dở có e2');
reset role;

update public.quizzes set settings = settings || '{"showExplanationInExam":true}'
  where item_id = tests.id('qe');
select tests.login('m2');
select is(tests.q(format('select public.my_revealed_answers(%L)', tests.id('qe'))),
  '{"reveal": false, "answers": [], "assets": []}'::jsonb,
  'Quiz chỉ thi: không có kho đáp án kể cả khi công tắc bật (034)');
reset role;
-- Kho chỉ có ở quiz cho luyện tập (034): tạm mở cả hai chế độ.
update public.quizzes set settings = settings || '{"modes":["practice","exam"]}'
  where item_id = tests.id('qe');
select tests.login('m2');
select tests.put('m2b', tests.q(format('select public.my_revealed_answers(%L)', tests.id('qe'))));
select is(tests.get('m2b') -> 'reveal', 'true'::jsonb, 'my_revealed_answers bật: reveal true');
select is((select jsonb_agg(e -> 'q') from jsonb_array_elements(tests.get('m2b') -> 'answers') as t(e)),
  tests.ids(array['e1', 'e3']), 'Bật: chỉ câu từng có trong phiên ĐÃ NỘP của người gọi (cả câu bỏ trống)');
select is(tests.get('m2b') #> '{answers,1}',
  jsonb_build_object('q', tests.id('e3'), 'answer', 'a', 'explanation_md', 'Giải e3'),
  'Bật: mỗi câu có answer + explanation_md');
select is((select jsonb_agg(e ->> 'name') from jsonb_array_elements(tests.get('m2b') -> 'assets') as t(e)),
  '["giai-e1.png"]'::jsonb, 'Bật: ảnh lời giải của câu được lộ');
reset role;
select tests.login('guest');
select is(tests.e(tests.q(format('select public.my_revealed_answers(%L)', tests.id('qe')))),
  'forbidden', 'Phiên ẩn danh → forbidden');
reset role;
select tests.login('visitor');
select is(tests.q(format('select public.my_revealed_answers(%L)', tests.id('qe'))) ->> 'state',
  '42501', 'Khách (anon) không gọi được my_revealed_answers');
reset role;
update public.quizzes set settings = settings || '{"modes":["exam"],"showExplanationInExam":false}'
  where item_id = tests.id('qe');

-- Quiz cho luyện tập: lượt thi đủ từng câu, có question_stats --------------------------------------

select tests.login('member');
select tests.put('mb', tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qb'),
  'client_id', gen_random_uuid(), 'question_ids', tests.ids(array['b1', 'b2']))));
select tests.put('mbr', tests.call('submit_exam', jsonb_build_object('session_id', tests.get('mb') -> 'session_id',
  'answers', jsonb_build_array(jsonb_build_object('q', tests.id('b1'), 'c', 'a'),
                               jsonb_build_object('q', tests.id('b2'), 'c', 'a')))));
select is(tests.get('mbr') -> 'score_pct', '50'::jsonb, 'Quiz cả hai: 1/2 = 50%');
reset role;
select is((select jsonb_array_length(a.answers) from public.attempts a
           where a.client_id = (tests.get('mb') ->> 'session_id')::uuid), 2,
  'Quiz cho luyện tập: attempts.answers đủ từng câu');
select is((select a.answers #> '{1,ok}' from public.attempts a
           where a.client_id = (tests.get('mb') ->> 'session_id')::uuid), 'false'::jsonb,
  'attempts.answers có ok');
select is((select count(*)::int from public.question_stats
           where user_id = tests.uid('member') and quiz_id = tests.id('qb')), 2,
  'Quiz cho luyện tập: question_stats ghi cho câu đã trả lời');

-- Lượt của quiz khác dùng id phiên làm client_id: phiên thi không nhận lượt đó.
select tests.login('member');
select tests.put('hj', tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qb'),
  'client_id', gen_random_uuid(), 'question_ids', tests.ids(array['b1']))));
select tests.put('hja', tests.call('submit_attempt', jsonb_build_object('quiz_id', tests.id('qp'),
  'client_id', tests.get('hj') -> 'session_id', 'mode', 'practice',
  'answers', jsonb_build_array(jsonb_build_object('q', tests.id('p1'), 'c', 'a')))));
select ok(not tests.get('hja') ? 'error', 'submit_attempt quiz qp với client_id = id phiên thi qb');
select tests.put('hjr', tests.call('submit_exam', jsonb_build_object(
  'session_id', tests.get('hj') -> 'session_id', 'answers', '[]'::jsonb)));
reset role;
select is((select i.slug || '|' || a.mode || '|' || a.total from public.attempts a
           join public.items i on i.id = a.quiz_id
           where a.id = (tests.get('hjr') ->> 'attempt_id')::uuid), 'qb|exam|1',
  'attempt_id trỏ tới lượt thi của chính quiz qb (không nhận lượt luyện tập của qp)');
select is((select count(*)::int from public.attempts a
           where a.user_id = tests.uid('member') and a.quiz_id = tests.id('qp')
             and a.client_id = (tests.get('hj') ->> 'session_id')::uuid and a.mode = 'practice'), 1,
  'Lượt luyện tập của qp giữ nguyên');

-- Tạo muộn lúc nộp (offline), nộp trễ, hết hạn -----------------------------------------------------

select tests.login('member');
select tests.put('lz', tests.call('submit_exam', jsonb_build_object(
  'quiz_id', tests.id('qe'), 'client_id', gen_random_uuid(),
  'question_ids', tests.ids(array['e1', 'e2']), 'time_limit_s', 3600,
  'started_at', now() - interval '2 hours',
  'answers', jsonb_build_array(jsonb_build_object('q', tests.id('e1'), 'c', 'a')))));
select is(tests.get('lz') -> 'time_unverified', 'true'::jsonb, 'Tạo muộn: time_unverified true');
select is(tests.get('lz') -> 'late', 'true'::jsonb, 'Quá hạn + 2 phút: vẫn chấm, late true');
select is(tests.get('lz') -> 'wrong', '1'::jsonb, 'Tạo muộn: chấm như thường');
reset role;
select is((select jsonb_build_array(a.config -> 'late', a.config -> 'time_unverified') from public.attempts a
           where a.id = (tests.get('lz') ->> 'attempt_id')::uuid), '[true, true]'::jsonb,
  'Nộp trễ / tạo muộn: attempts.config ghi late + time_unverified cho người soạn thấy');
select is((select a.config ? 'late' from public.attempts a
           where a.id = (tests.get('m1r') ->> 'attempt_id')::uuid), false,
  'Nộp đúng hạn, mở online: attempts.config không có cờ');
select tests.login('member');
select tests.put('ex', tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qe'),
  'client_id', gen_random_uuid(), 'question_ids', tests.ids(array['e1']))));
reset role;
update public.exam_sessions set started_at = now() - interval '8 days'
  where id = (tests.get('ex') ->> 'session_id')::uuid;
select tests.login('member');
select is(tests.e(tests.call('submit_exam', jsonb_build_object('session_id', tests.get('ex') -> 'session_id',
            'answers', '[]'::jsonb))), 'expired', 'Phiên mở quá 7 ngày → expired');
reset role;

-- Khách ------------------------------------------------------------------------------------------

select tests.login('visitor');
select tests.hdr('198.51.100.2');
select tests.put('g', tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qg'),
  'secret', tests.secret('g-main'), 'question_ids', tests.ids(array['g1']))));
select ok(tests.get('g') ? 'session_id', 'Khách mở phiên trên quiz kín mở cho khách');
select is(tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qg'),
            'secret', upper(tests.secret('g-main')), 'question_ids', tests.ids(array['g1']))) -> 'session_id',
  tests.get('g') -> 'session_id', 'Idempotent theo bí mật (không phân biệt hoa thường)');
select tests.put('gr', tests.call('submit_exam', jsonb_build_object('session_id', tests.get('g') -> 'session_id',
  'secret', tests.secret('g-main'),
  'answers', jsonb_build_array(jsonb_build_object('q', tests.id('g1'), 'c', 'b')))));
select is(tests.get('gr') -> 'wrong', '1'::jsonb, 'Khách nộp: chấm ở server');
select is(tests.get('gr') -> 'attempt_id', 'null'::jsonb, 'Khách: không có lượt trong attempts');
select is(tests.q(format('select public.get_exam_review(%L, %L)', tests.get('g') ->> 'session_id',
                         tests.secret('g-main'))) -> 'wrong', '1'::jsonb, 'Khách xem lại bằng bí mật');
select is(tests.e(tests.q(format('select public.get_exam_review(%L, %L)', tests.get('g') ->> 'session_id',
                                 tests.secret('sai')))), 'not_found', 'Sai bí mật → not_found');
select is(tests.e(tests.q(format('select public.get_exam_review(%L)', tests.get('g') ->> 'session_id'))),
  'not_found', 'Không có bí mật → not_found');
-- Tạo muộn của khách (không session_id): tìm / tạo theo bí mật.
select tests.put('gl', tests.call('submit_exam', jsonb_build_object('quiz_id', tests.id('qg'),
  'secret', tests.secret('g-lazy'), 'question_ids', tests.ids(array['g1']), 'final', false,
  'answers', jsonb_build_array(jsonb_build_object('q', tests.id('g1'), 'c', 'a')))));
select is(tests.get('gl') -> 'final', 'false'::jsonb, 'Khách tạo muộn + lưu nháp');
select is(tests.call('submit_exam', jsonb_build_object('secret', tests.secret('g-lazy'),
            'answers', '[]'::jsonb)) -> 'correct', '1'::jsonb, 'Khách nộp theo bí mật: giữ lựa chọn đã lưu');
reset role;
select is((select s.secret_hash from public.exam_sessions s
           where s.id = (tests.get('g') ->> 'session_id')::uuid),
  sha256(decode(tests.secret('g-main'), 'hex')), 'Chỉ lưu sha256 của bí mật');
select ok((select position(tests.secret('g-main') in to_jsonb(s)::text) = 0
           from public.exam_sessions s where s.id = (tests.get('g') ->> 'session_id')::uuid),
  'Bí mật không nằm trong dòng phiên');

-- Phiên ẩn danh (anonymous session) cũng là khách.
select tests.login('guest');
select tests.hdr('198.51.100.3');
select is(tests.e(tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qe'),
            'secret', tests.secret('anon-qe'), 'question_ids', tests.ids(array['e1'])))),
  'forbidden:accounts_only', 'Phiên ẩn danh trên quiz chỉ tài khoản → forbidden');
select ok(tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qg'),
            'secret', tests.secret('anon-qg'), 'question_ids', tests.ids(array['g1']))) ? 'session_id',
  'Phiên ẩn danh mở được phiên khách');
reset role;

-- Dung lượng phiên khách (≤ 256 KB lựa chọn) ------------------------------------------------------

-- exam_compact_choice không đổi kết quả chấm.
select is((select count(*)::int
           from (values
             ('single', '"b"'::jsonb, '"b"'::jsonb), ('single', '"b"', '"a"'),
             ('single', '"b"', to_jsonb(repeat('z', 500))), ('single', '"b"', '"   "'),
             ('single', '"b"', '""'), ('single', '"b"', '["b"]'), ('single', '"b"', '["b","b"]'),
             ('single', '"b"', '["b","zz"]'), ('single', '"b"', '[]'), ('single', '"b"', 'null'),
             ('single', '"b"', '" b"'), ('single', '"b"', '"B"'),
             ('true_false', '"a"', '"Đúng"'), ('true_false', '"a"', '"a"'),
             ('multiple', '["a","c"]', '["c","a"]'), ('multiple', '["a","c"]', '["a","c","zz"]'),
             ('multiple', '["a","c"]', '["a","a","c"]'), ('multiple', '["a","c"]', '[]'),
             ('multiple', '["a","c"]', '["a"]'), ('multiple', '["a","c"]', '"a"'),
             ('short_text', '["Hà Nội","Ha Noi"]', '"  HÀ   nội "'),
             ('short_text', '["Hà Nội"]', '["Hà Nội"]'), ('short_text', '["Hà Nội"]', '[]'),
             ('short_text', '["Hà Nội"]', to_jsonb(E'\u00a0\u3000'::text)), ('short_text', '["?"]', '"?"'),
             ('short_text', '["Hà Nội"]', '"Sài Gòn"')
           ) as t(ty, ans, c)
           where public.progress_grade(t.ty, t.ans, public.exam_compact_choice(t.ty, t.c))
                 is distinct from public.progress_grade(t.ty, t.ans, t.c)), 0,
  'exam_compact_choice: progress_grade cho cùng kết quả trên mọi trường hợp');
select is(public.exam_compact_choice('single', to_jsonb(repeat('z', 500))), '"?"'::jsonb,
  'Câu một lựa chọn: chuỗi bừa 500 ký tự → "?"');
select is(public.exam_compact_choice('multiple', '["a","zzz"]'), '["a","?"]'::jsonb,
  'Câu nhiều lựa chọn: phần tử không phải id phương án → "?"');
select is(public.exam_compact_choice('short_text', to_jsonb(repeat(' ', 400))), '""'::jsonb,
  'Chuỗi chỉ có khoảng trắng → "" (vẫn bỏ trống)');
select is(public.exam_compact_choice('short_text', '"  HÀ   nội "'), '"  HÀ   nội "'::jsonb,
  'short_text: giữ nguyên chuỗi trả lời');

select tests.login('visitor');
select tests.hdr('198.51.100.70');
select tests.put('gz', tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qb'),
  'secret', tests.secret('gz'), 'question_ids', tests.ids(array['b1', 'b2']))));
select ok(not tests.call('submit_exam', jsonb_build_object('session_id', tests.get('gz') -> 'session_id',
            'secret', tests.secret('gz'), 'final', false,
            'answers', jsonb_build_array(jsonb_build_object('q', tests.id('b1'), 'c', repeat('z', 500))))) ? 'error',
  'Khách lưu nháp lựa chọn bừa');
select tests.put('gzr', tests.call('submit_exam', jsonb_build_object('session_id', tests.get('gz') -> 'session_id',
  'secret', tests.secret('gz'),
  'answers', jsonb_build_array(jsonb_build_object('q', tests.id('b2'), 'c', '["a","zzz"]'::jsonb)))));
select is(tests.get('gzr') -> 'wrong', '2'::jsonb, 'Lựa chọn bừa vẫn chấm sai như cũ');
reset role;
select is((select s.results from public.exam_sessions s where s.id = (tests.get('gz') ->> 'session_id')::uuid),
  jsonb_build_array(jsonb_build_object('q', tests.id('b1'), 'c', '?', 'ok', false),
                    jsonb_build_object('q', tests.id('b2'), 'c', '["a","?"]'::jsonb, 'ok', false)),
  'results lưu lựa chọn đã thu gọn');
select is((select s.choices from public.exam_sessions s where s.id = (tests.get('gz') ->> 'session_id')::uuid),
  '{}'::jsonb, 'Nộp xong: choices rỗng (lựa chọn chỉ còn một bản trong results)');

-- Trần dung lượng lựa chọn của phiên khách (256 KB): quiz 600 câu short_text.
insert into tests.id (name) values ('qbig'), ('sbig');
insert into public.items (id, space_id, type, slug, title, status)
values (tests.id('qbig'), tests.id('A'), 'quiz', 'qbig', 'Quiz lớn', 'published');
insert into public.quiz_sections (id, quiz_id, key, title, sort_order)
values (tests.id('sbig'), tests.id('qbig'), 'p1', 'Phần lớn', 10);
insert into public.questions (section_id, number, type, stem_md, options, answer, sort_order)
select tests.id('sbig'), g, 'short_text', 'Câu ' || g, '[]', '["x"]', g
from generate_series(1, 600) as g;
select tests.put('bigids', (select jsonb_agg(x.id order by x.number) from public.questions x
                            where x.quiz_id = tests.id('qbig')));
select tests.login('visitor');
select tests.hdr('198.51.100.71');
select tests.put('bz', tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qbig'),
  'secret', tests.secret('bz'), 'question_ids', tests.get('bigids'))));
select is(jsonb_array_length(tests.get('bz') -> 'question_ids'), 600, 'Khách mở phiên 600 câu');
select is(tests.e(tests.call('submit_exam', jsonb_build_object('session_id', tests.get('bz') -> 'session_id',
            'secret', tests.secret('bz'), 'final', false,
            'answers', (select jsonb_agg(jsonb_build_object('q', e, 'c', repeat('x', 500)))
                        from jsonb_array_elements(tests.get('bigids')) with ordinality as t(e, o)
                        where o <= 500)))),
  'too_large:choices', 'Phiên khách: lựa chọn > 256 KB → too_large choices');
select is(tests.call('submit_exam', jsonb_build_object('session_id', tests.get('bz') -> 'session_id',
            'secret', tests.secret('bz'), 'final', false,
            'answers', (select jsonb_agg(jsonb_build_object('q', e, 'c', repeat('x', 500)))
                        from jsonb_array_elements(tests.get('bigids')) with ordinality as t(e, o)
                        where o <= 400))) -> 'saved', '400'::jsonb, 'Dưới trần: lưu được 400 câu');
select is(tests.e(tests.call('submit_exam', jsonb_build_object('session_id', tests.get('bz') -> 'session_id',
            'secret', tests.secret('bz'),
            'answers', (select jsonb_agg(jsonb_build_object('q', e, 'c', repeat('x', 500)))
                        from jsonb_array_elements(tests.get('bigids')) with ordinality as t(e, o)
                        where o > 400)))),
  'too_large:choices', 'Trần tính trên tổng các lần gửi');
select is(tests.call('submit_exam', jsonb_build_object('session_id', tests.get('bz') -> 'session_id',
            'secret', tests.secret('bz'), 'answers', '[]'::jsonb)) -> 'total', '600'::jsonb,
  'Nộp phần đã lưu: chấm đủ 600 câu');
reset role;

-- quiz_stats: quiz kín lấy câu sai từ exam_sessions (cả khách) -----------------------------------

select tests.login('owner');
select is(tests.q(format('select public.quiz_stats(%L)', tests.id('qg'))) #> '{top_wrong,0,question_id}',
  to_jsonb(tests.id('g1')), 'quiz_stats quiz kín: câu sai lấy từ phiên thi');
select is(tests.q(format('select public.quiz_stats(%L)', tests.id('qg'))) #> '{top_wrong,0,wrong}',
  '1'::jsonb, 'quiz_stats quiz kín: đếm cả phiên khách');
select is(tests.q(format('select public.quiz_stats(%L)', tests.id('qe'))) #> '{top_wrong,0,question_id}',
  to_jsonb(tests.id('e1')), 'quiz_stats qe: e1 sai nhiều nhất (phiên tạo muộn)');
select is((tests.q(format('select public.quiz_stats(%L)', tests.id('qe'))) #>> '{exam_flags,late}')::int
            >= 1
          and (tests.q(format('select public.quiz_stats(%L)', tests.id('qe')))
                 #>> '{exam_flags,time_unverified}')::int >= 1, true,
  'quiz_stats.exam_flags đếm lượt nộp trễ và lượt không kiểm được giờ');
reset role;

-- submit_attempt: chặn chế độ không được phép ---------------------------------------------------

select tests.login('member');
select is(tests.e(tests.call('submit_attempt', jsonb_build_object('quiz_id', tests.id('qe'),
            'client_id', gen_random_uuid(), 'mode', 'practice',
            'answers', jsonb_build_array(jsonb_build_object('q', tests.id('e1'), 'c', 'b'))))),
  'forbidden:mode_not_allowed:practice', 'submit_attempt luyện tập trên quiz chỉ thi → forbidden');
select is(tests.e(tests.call('submit_attempt', jsonb_build_object('quiz_id', tests.id('qe'),
            'client_id', gen_random_uuid(), 'mode', 'exam',
            'answers', jsonb_build_array(jsonb_build_object('q', tests.id('e1'), 'c', 'b'))))),
  'forbidden:exam_server_only', 'submit_attempt thi trên quiz kín → forbidden exam_server_only');
select is(tests.call('submit_attempt', jsonb_build_object('quiz_id', tests.id('qe'),
            'client_id', gen_random_uuid(), 'mode', 'exam', 'answers', '[]'::jsonb)) ->> 'state',
  '42501', 'Từ chối bằng SQLSTATE 42501 (outbox cũ bỏ, không kẹt)');
-- 026 (bước 2): thi của người không sửa được chỉ qua submit_exam, trên mọi quiz.
select is(tests.e(tests.call('submit_attempt', jsonb_build_object('quiz_id', tests.id('qp'),
            'client_id', gen_random_uuid(), 'mode', 'exam', 'answers', '[]'::jsonb))),
  'forbidden:exam_server_only', 'submit_attempt thi trên quiz chỉ luyện tập → forbidden exam_server_only (026)');
select is(tests.e(tests.call('submit_attempt', jsonb_build_object('quiz_id', tests.id('qb'),
            'client_id', gen_random_uuid(), 'mode', 'exam',
            'answers', jsonb_build_array(jsonb_build_object('q', tests.id('b1'), 'c', 'a'))))),
  'forbidden:exam_server_only', 'submit_attempt thi trên quiz cho cả hai → forbidden exam_server_only (026)');
select ok(not tests.call('submit_attempt', jsonb_build_object('quiz_id', tests.id('qp'),
            'client_id', gen_random_uuid(), 'mode', 'practice',
            'answers', jsonb_build_array(jsonb_build_object('q', tests.id('p1'), 'c', 'a')))) ? 'error',
  'submit_attempt luyện tập trên quiz cho luyện tập: được');
reset role;
select tests.login('owner');
select is(tests.call('submit_attempt', jsonb_build_object('quiz_id', tests.id('qe'),
            'client_id', gen_random_uuid(), 'mode', 'practice',
            'answers', jsonb_build_array(jsonb_build_object('q', tests.id('e1'), 'c', 'a')))) -> 'correct',
  '0'::jsonb, 'Người sửa được bỏ qua chế độ (chấm như thường)');
select is(tests.call('submit_attempt', jsonb_build_object('quiz_id', tests.id('qb'),
            'client_id', gen_random_uuid(), 'mode', 'exam',
            'answers', jsonb_build_array(jsonb_build_object('q', tests.id('b1'), 'c', 'a')))) -> 'correct',
  '1'::jsonb, 'Người sửa được: thi qua submit_attempt vẫn được (026 giữ nguyên)');
reset role;
select is((select count(*)::int from public.question_stats
           where user_id = tests.uid('owner') and quiz_id = tests.id('qe')), 0,
  'Quiz kín không ghi question_stats kể cả người sửa được');

-- Luật quiz kín: câu sai / ôn tập rỗng, không lỗi -------------------------------------------------

insert into public.question_stats (user_id, question_id, quiz_id, seen, wrong, last_ok, last_wrong_at,
                                   last_answered_at)
values (tests.uid('member'), tests.id('e1'), tests.id('qe'), 1, 1, false, now(), now());
update public.question_stats set due_at = now() - interval '1 hour'
  where user_id = tests.uid('member') and question_id in (tests.id('e1'), tests.id('b2'));
select tests.login('member');
select is(tests.q(format('select public.my_quiz_summary(%L)', tests.id('qe'))) -> 'wrong_ids', '[]'::jsonb,
  'my_quiz_summary quiz kín: wrong_ids rỗng');
select is(tests.q(format('select public.my_wrong_questions(%L)', tests.id('qe'))), '[]'::jsonb,
  'my_wrong_questions quiz kín: rỗng, không lỗi');
select is(tests.q(format('select to_jsonb(public.my_due_questions(%L))', tests.id('qe'))), '[]'::jsonb,
  'my_due_questions quiz kín: rỗng, không lỗi');
select is(tests.q(format('select public.my_review_status(%L)', tests.id('qe'))),
  jsonb_build_object('quiz_id', tests.id('qe'), 'due', 0, 'scheduled', 0, 'next_due_at', null),
  'my_review_status quiz kín: không có lịch');
select ok(not exists (select 1 from jsonb_array_elements(public.my_due_summary()) as t(e)
                      where e ->> 'quiz_id' = tests.id('qe')::text),
  'my_due_summary bỏ quiz kín');
select ok(exists (select 1 from jsonb_array_elements(public.my_due_summary()) as t(e)
                  where e ->> 'quiz_id' = tests.id('qb')::text),
  'my_due_summary vẫn có quiz cho luyện tập');
select is(tests.q(format('select public.my_wrong_questions(%L)', tests.id('qb'))),
  tests.ids(array['b2']), 'my_wrong_questions quiz cho luyện tập: như cũ');
reset role;

-- import_guest_progress: quiz kín bị bỏ qua (không ghi question_stats) ----------------------------

select tests.login('member');
select tests.put('ig', tests.call('import_guest_progress', jsonb_build_object('quizzes', jsonb_build_array(
  jsonb_build_object('quiz_id', tests.id('qe'), 'wrong', tests.ids(array['e2']),
                     'flagged', tests.ids(array['e3'])),
  jsonb_build_object('quiz_id', tests.id('qb'), 'wrong', '[]'::jsonb)))));
select is(tests.get('ig') -> 'skipped_quizzes', '1'::jsonb, 'import_guest_progress: quiz kín tính là bỏ qua');
select is(tests.get('ig') -> 'imported_quiz_ids', jsonb_build_array(tests.id('qb')),
  'import_guest_progress: quiz kín không nằm trong imported_quiz_ids');
reset role;
select is((select count(*)::int from public.question_stats
           where user_id = tests.uid('member') and question_id in (tests.id('e2'), tests.id('e3'))), 0,
  'import_guest_progress không ghi question_stats cho quiz kín (cả câu sai lẫn đánh dấu)');

-- delete_my_progress xoá phiên thi, không xoá bộ đếm giới hạn -------------------------------------

select tests.put('rate_before', to_jsonb((select count(*) from public.exam_rate)));
select tests.login('m2');
select ok(not tests.q('select public.delete_my_progress(null)') ? 'error', 'm2 xoá tiến độ');
reset role;
select is((select count(*)::int from public.exam_sessions where user_id = tests.uid('m2')), 0,
  'delete_my_progress xoá mọi phiên thi của người gọi');
select is(to_jsonb((select count(*) from public.exam_rate)), tests.get('rate_before'),
  'delete_my_progress không đụng exam_rate');

-- Giới hạn -------------------------------------------------------------------------------------

-- Khoá mạng: IPv4 nguyên địa chỉ, IPv6 theo /48, ánh xạ IPv4, chặng công khai phải nhất của XFF.
select is(public.exam_client_net('{"cf-connecting-ip":"203.0.113.9"}'), '203.0.113.9', 'IPv4: nguyên địa chỉ');
select is(public.exam_client_net('{"cf-connecting-ip":"2001:db8:1:2::5"}'), '2001:db8:1::/48',
  'IPv6: tiền tố /48');
select is(public.exam_client_net('{"cf-connecting-ip":"2001:db8:1:ffff::1"}'),
  public.exam_client_net('{"cf-connecting-ip":"2001:db8:1:2::5"}'), 'Hai địa chỉ cùng /48 → cùng khoá');
select isnt(public.exam_client_net('{"cf-connecting-ip":"2001:db8:2::1"}'),
  public.exam_client_net('{"cf-connecting-ip":"2001:db8:1:2::5"}'), 'Khác /48 → khác khoá');
select is(public.exam_client_net('{"cf-connecting-ip":"::ffff:203.0.113.9"}'), '203.0.113.9',
  'IPv6 ánh xạ IPv4 → IPv4');
select is(public.exam_client_net('{"x-forwarded-for":"1.2.3.4, 198.51.100.20, 10.0.0.1"}'),
  '198.51.100.20', 'XFF: chặng công khai phải nhất');
select is(public.exam_client_net('{}'), null::text, 'Không header → null (thùng noip)');

-- Tài khoản: 30 phiên mới / phút; giữ ≤ 20 phiên dở.
select tests.login('rater');
select tests.put('r1', tests.burst('qb', 31));
select is(tests.get('r1') -> 'ok', '30'::jsonb, 'Tài khoản: 30 phiên mới trong một phút');
select is(tests.e(tests.get('r1') -> 'last') ~ '^rate_limited:[0-9]+$', true,
  'Phiên thứ 31 → rate_limited, detail = số giây');
reset role;
select is((select count(*)::int from public.exam_sessions
           where user_id = tests.uid('rater') and submitted_at is null), 20,
  'Tài khoản giữ tối đa 20 phiên dở (cũ nhất bị xoá)');

-- Tài khoản trên quiz kín: 20 phiên / ngày; xoá tiến độ không làm mới bộ đếm.
select tests.login('rater2');
select tests.put('r2', tests.burst('qe', 21));
select is(tests.get('r2') -> 'ok', '20'::jsonb, 'Quiz kín: 20 phiên / ngày / tài khoản');
select is(tests.e(tests.get('r2') -> 'last') ~ '^rate_limited:[0-9]+$', true, 'Phiên thứ 21 → rate_limited');
select ok(not tests.q('select public.delete_my_progress(null)') ? 'error', 'rater2 xoá tiến độ');
select is(tests.e(tests.burst('qe', 1) -> 'last') ~ '^rate_limited', true,
  'Sau delete_my_progress vẫn bị giới hạn (exam_rate không bị xoá)');
select is(tests.burst('qb', 1) -> 'ok', '1'::jsonb, 'Quiz cho luyện tập không có trần theo quiz');
reset role;

-- Khách: một trần duy nhất, 10 phiên mỗi mạng trong 24 giờ trượt, mọi quiz cộng chung (chủ dự án
-- chốt 2026-12-22). Bộ đếm: thùng mỗi giờ, khoá muối hôm nay (đếm) + muối ngày mai (cho ngày mai).
create function tests.gkey(p_ident text, p_days int default 0) returns bytea language sql as $$
  select public.exam_rate_key_day((now() at time zone 'utc')::date + p_days, p_ident, '');
$$;
create function tests.gsum(p_ident text) returns int language sql as $$
  select coalesce(sum(n), 0)::int from public.exam_rate
  where scope = 'guest_net_24h' and key = tests.gkey(p_ident);
$$;

select tests.login('visitor');
select tests.hdr('198.51.100.30');
select tests.put('o1', tests.burst('qb', 11, 'cap-'));
select is(tests.get('o1') -> 'ok', '10'::jsonb, 'Khách: 10 phiên trên một mạng');
select is(tests.e(tests.get('o1') -> 'last') ~ '^rate_limited:[0-9]+$', true,
  'Phiên thứ 11 → rate_limited, detail = số giây');
select ok((tests.get('o1') #>> '{last,detail}')::int between 82800 and 86400,
  'detail = số giây tới khi thùng cũ nhất (giờ hiện tại) ra khỏi cửa sổ 24 giờ');
select is(tests.e(tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qg'),
            'secret', tests.secret('cap-qg'), 'question_ids', tests.ids(array['g1'])))) ~ '^rate_limited:[0-9]+$',
  true, 'Quiz khác cùng mạng: trần cộng chung mọi quiz');
select is(tests.close_guest('cap-', 10), 10, 'Nộp cả 10 phiên đã mở vẫn được (nộp không tính trần)');
select is(tests.e(tests.burst('qb', 1, 'cap-b') -> 'last') ~ '^rate_limited', true,
  'Nộp xong không trả lại lượt (đếm lúc tạo phiên)');
select is(tests.e(tests.call('submit_exam', jsonb_build_object('quiz_id', tests.id('qb'),
            'secret', tests.secret('cap-lazy'), 'question_ids', tests.ids(array['b1']),
            'answers', '[]'::jsonb))) ~ '^rate_limited', true,
  'Phiên tạo muộn lúc nộp (làm offline) cũng bị trần');
select tests.hdr('198.51.100.31');
select is(tests.burst('qb', 1, 'cap-c') -> 'ok', '1'::jsonb, 'Mạng khác không bị ảnh hưởng');
reset role;
select is(tests.gsum('n:198.51.100.30'), 10, 'Lần bị từ chối không làm tăng bộ đếm');
select is((select coalesce(sum(n), 0)::int from public.exam_rate
           where scope = 'guest_net_24h' and key = tests.gkey('n:198.51.100.30', 1)), 10,
  'Mỗi lần cũng ghi khoá muối ngày mai (ngày mai còn đếm được các thùng hôm nay)');

-- Tài khoản không bị trần của khách, kể cả từ mạng đã chạm trần.
select tests.login('member');
select tests.hdr('198.51.100.30');
select ok(not tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qb'),
            'client_id', gen_random_uuid(), 'question_ids', tests.ids(array['b1']))) ? 'error',
  'Tài khoản không bị trần của khách (cùng mạng đã chạm trần)');
reset role;
select is((select count(*)::int from public.exam_rate r
           where r.scope = 'guest_net_24h' and r.key = tests.gkey('u:' || tests.uid('member')::text)), 0,
  'Tài khoản không ghi bộ đếm của khách');

-- Phiên tạo muộn lúc nộp đếm như start_exam: 9 phiên + 1 tạo muộn = 10, phiên thứ 11 bị chặn.
select tests.login('visitor');
select tests.hdr('198.51.100.33');
select is(tests.burst('qb', 9, 'lz-') -> 'ok', '9'::jsonb, 'Mạng mới: 9 phiên');
select is(tests.call('submit_exam', jsonb_build_object('quiz_id', tests.id('qb'),
            'secret', tests.secret('lz-lazy'), 'question_ids', tests.ids(array['b1']),
            'answers', '[]'::jsonb)) -> 'total', '1'::jsonb, 'Phiên thứ 10 tạo muộn lúc nộp: được chấm');
select is(tests.e(tests.burst('qb', 1, 'lz-x') -> 'last') ~ '^rate_limited', true,
  'Phiên thứ 11 → rate_limited (phiên tạo muộn đã tính)');
reset role;

-- Phiên ẩn danh (đăng nhập ẩn danh, không phải is_account()) là khách: chung thùng với khách
-- không đăng nhập trên cùng mạng.
select tests.login('guest');
select tests.hdr('198.51.100.34');
select is(tests.burst('qb', 5, 'ag-') -> 'ok', '5'::jsonb, 'Phiên ẩn danh: 5 phiên trên mạng mới');
select tests.login('visitor');
select tests.put('o4', tests.burst('qb', 6, 'av-'));
select is(tests.get('o4') -> 'ok', '5'::jsonb, 'Khách không đăng nhập cùng mạng: chỉ còn 5 lượt');
select is(tests.e(tests.get('o4') -> 'last') ~ '^rate_limited:[0-9]+$', true,
  'Phiên thứ 11 của mạng (ẩn danh + không đăng nhập cộng chung) → rate_limited');
reset role;
select is(tests.gsum('n:198.51.100.34'), 10, 'Phiên ẩn danh và khách cùng một bộ đếm của mạng');

-- Cửa sổ trượt: dời các thùng của mạng .30 về quá khứ (mô phỏng thời gian trôi).
update public.exam_rate set window_start = window_start - interval '23 hours'
where scope = 'guest_net_24h'
  and key in (tests.gkey('n:198.51.100.30'), tests.gkey('n:198.51.100.30', 1));
select tests.login('visitor');
select tests.hdr('198.51.100.30');
select tests.put('o2', tests.burst('qb', 1, 'roll-a'));
select is(tests.e(tests.get('o2') -> 'last') ~ '^rate_limited:[0-9]+$', true,
  'Thùng 23 giờ trước vẫn trong cửa sổ → rate_limited');
select ok((tests.get('o2') #>> '{last,detail}')::int between 1 and 3600,
  'detail ≤ 1 giờ: thùng cũ nhất sắp ra khỏi cửa sổ');
reset role;
update public.exam_rate set window_start = window_start - interval '1 hour'
where scope = 'guest_net_24h'
  and key in (tests.gkey('n:198.51.100.30'), tests.gkey('n:198.51.100.30', 1));
select tests.login('visitor');
select tests.hdr('198.51.100.30');
select is(tests.burst('qb', 10, 'roll-b') -> 'ok', '10'::jsonb,
  'Thùng đủ 24 giờ đã ra khỏi cửa sổ: mở lại được 10 phiên');
select is(tests.e(tests.burst('qb', 1, 'roll-c') -> 'last') ~ '^rate_limited', true, 'Rồi lại chạm trần');
reset role;

-- Qua ngày UTC: thùng hôm qua được ghi bằng khoá muối hôm nay (bản "ngày mai" của hôm qua) nên
-- vẫn được đếm. Mô phỏng: 10 lượt 20 giờ trước dưới khoá muối hôm nay.
insert into public.exam_rate (scope, key, window_start, n)
values ('guest_net_24h', tests.gkey('n:198.51.100.34'),
        date_bin(interval '3600 seconds', now() - interval '20 hours', timestamptz '2000-01-01 00:00:00+00'), 10);
select tests.login('visitor');
select tests.hdr('198.51.100.34');
select tests.put('o3', tests.burst('qb', 1, 'day-'));
select is(tests.e(tests.get('o3') -> 'last') ~ '^rate_limited:[0-9]+$', true,
  'Lượt của 20 giờ trước (có thể là hôm qua) vẫn tính');
select ok((tests.get('o3') #>> '{last,detail}')::int between 10800 and 14400,
  'detail = số giây tới khi thùng 20 giờ trước đủ 24 giờ (3–4 giờ)');
reset role;

-- IPv6: cùng /48 dùng chung bộ đếm, khác /48 thì không.
insert into public.exam_rate (scope, key, window_start, n)
values ('guest_net_24h', tests.gkey('n:2001:db8:aa::/48'),
        date_bin(interval '3600 seconds', now(), timestamptz '2000-01-01 00:00:00+00'), 9)
on conflict (scope, key, window_start) do update set n = 9;
select tests.login('visitor');
select tests.hdr('2001:db8:aa:1::1');
select is(tests.burst('qb', 1, 'n6a-') -> 'ok', '1'::jsonb, 'Phiên thứ 10 của 2001:db8:aa::/48');
select tests.hdr('2001:db8:aa:2::9');
select is(tests.e(tests.burst('qb', 1, 'n6c-') -> 'last') ~ '^rate_limited:[0-9]+$', true,
  'Phiên thứ 11 từ địa chỉ khác cùng /48 → rate_limited');
select tests.hdr('2001:db8:bb::1');
select is(tests.burst('qb', 1, 'n6d-') -> 'ok', '1'::jsonb, 'Khác /48: không bị ảnh hưởng');
reset role;

-- Không có IP: mọi khách như vậy chung một thùng 'noip' trong cùng trần 10 / 24 giờ.
insert into public.exam_rate (scope, key, window_start, n)
values ('guest_net_24h', tests.gkey('noip'),
        date_bin(interval '3600 seconds', now(), timestamptz '2000-01-01 00:00:00+00'), 10)
on conflict (scope, key, window_start) do update set n = 10;
select set_config('request.headers', '{"user-agent":"Mozilla/5.0"}', true);
select tests.login('visitor');
select is(tests.e(tests.burst('qb', 1, 'noip-b-') -> 'last') ~ '^rate_limited', true,
  'Thùng noip đầy → rate_limited');
select tests.hdr('203.0.113.42');
select is(tests.burst('qb', 1, 'noip-c-') -> 'ok', '1'::jsonb, 'Có IP: không dùng thùng noip');
reset role;

-- Tài khoản trên quiz kín: trần 20 lượt nộp / ngày đếm lúc nộp.
select tests.login('rater3');
select tests.put('r3', tests.call('start_exam', jsonb_build_object('quiz_id', tests.id('qe'),
  'client_id', gen_random_uuid(), 'question_ids', tests.ids(array['e1']))));
reset role;
insert into public.exam_rate (scope, key, window_start, n)
values ('quiz_user_sub', public.exam_rate_key('u:' || tests.uid('rater3')::text, tests.id('qe')::text),
        date_bin(interval '86400 seconds', now(), timestamptz '2000-01-01 00:00:00+00'), 20)
on conflict (scope, key, window_start) do update set n = 20;
select tests.login('rater3');
select is(tests.e(tests.call('submit_exam', jsonb_build_object('session_id', tests.get('r3') -> 'session_id',
            'answers', '[]'::jsonb))) ~ '^rate_limited:[0-9]+$', true,
  'Quiz kín: tài khoản đã nộp 20 lượt hôm nay → lượt thứ 21 bị rate_limited (phiên mở từ trước)');
reset role;
select is((select submitted_at is null from public.exam_sessions
           where id = (tests.get('r3') ->> 'session_id')::uuid), true, 'Phiên vẫn mở, nộp lại được sau');
update public.exam_rate set n = 19
  where scope = 'quiz_user_sub'
    and key = public.exam_rate_key('u:' || tests.uid('rater3')::text, tests.id('qe')::text);
select tests.login('rater3');
select is(tests.call('submit_exam', jsonb_build_object('session_id', tests.get('r3') -> 'session_id',
            'answers', '[]'::jsonb)) -> 'total', '1'::jsonb, 'Còn lượt: nộp được');
reset role;
select is((select count(*)::int from public.exam_rate
           where scope = 'quiz_user_sub' and key = public.exam_rate_key('u:' || tests.uid('member')::text,
                                                                        tests.id('qb')::text)), 0,
  'Quiz cho luyện tập: không đếm lượt nộp');

select ok(not exists (select 1 from public.exam_rate r where r.n > 1000000), 'Bộ đếm hợp lệ');

-- check_embedded_answers ---------------------------------------------------------------------------

select tests.login('visitor');
select tests.put('ce', tests.q(format('select public.check_embedded_answers(%L, %L::jsonb)', tests.id('la'),
  jsonb_build_array(
    jsonb_build_object('q', tests.id('b1'), 'c', 'a'),
    jsonb_build_object('q', tests.id('e1'), 'c', 'b'),
    jsonb_build_object('q', tests.id('x1'), 'c', 'a'),
    jsonb_build_object('q', tests.id('t1'), 'c', 'a'),
    jsonb_build_object('q', tests.id('d1'), 'c', 'a'),
    jsonb_build_object('q', gen_random_uuid(), 'c', 'a'),
    jsonb_build_object('q', tests.id('p1'), 'c', 'b')))));
select is(tests.get('ce') #> '{results,0}',
  jsonb_build_object('q', tests.id('b1'), 'checkable', true, 'ok', true, 'answer', 'a',
                     'explanation_md', 'Giải b1'),
  'Quiz cho luyện tập cùng không gian: chấm được, kèm đáp án + lời giải');
select is(tests.get('ce') #> '{results,1}', jsonb_build_object('q', tests.id('e1'), 'checkable', false),
  'Quiz kín → checkable false, không lộ gì');
select is(tests.get('ce') #> '{results,2,checkable}', 'false'::jsonb, 'Quiz ở không gian khác → false');
select is(tests.get('ce') #> '{results,3,checkable}', 'false'::jsonb, 'Quiz trong thùng rác → false');
select is(tests.get('ce') #> '{results,4,checkable}', 'false'::jsonb, 'Quiz nháp (không xem được) → false');
select is(tests.get('ce') #> '{results,5,checkable}', 'false'::jsonb, 'Câu không tồn tại → false');
select is(tests.get('ce') #> '{results,6,ok}', 'false'::jsonb, 'Quiz chỉ luyện tập: chấm được (sai)');
select is(tests.get('ce') -> 'assets', '[]'::jsonb, 'Không câu nào có ảnh → assets rỗng');
select is(tests.e(tests.q(format('select public.check_embedded_answers(%L, %L::jsonb)', tests.id('la'),
            (select jsonb_agg(jsonb_build_object('q', gen_random_uuid(), 'c', 'a'))
             from generate_series(1, 51))))),
  'invalid_input:too_many_answers', '> 50 câu → invalid_input');
select is(tests.e(tests.q(format('select public.check_embedded_answers(%L, %L::jsonb)', tests.id('la'),
            '{"q":1}'))), 'invalid_input:answers', 'Không phải mảng → invalid_input');
select is(tests.e(tests.q(format('select public.check_embedded_answers(%L, %L::jsonb)', tests.id('la'),
            jsonb_build_array(jsonb_build_object('q', tests.id('b1'), 'c', 1))))),
  'invalid_input:answer', 'Lựa chọn sai kiểu → invalid_input');
select is(tests.e(tests.q(format('select public.check_embedded_answers(%L, ''[]'')', gen_random_uuid()))),
  'not_found', 'Bài học không có → not_found');
select is(tests.e(tests.q(format('select public.check_embedded_answers(%L, ''[]'')', tests.id('qb')))),
  'not_found', 'Id của quiz (không phải bài học) → not_found');
reset role;
select tests.login('owner');
select tests.put('ceo', tests.q(format('select public.check_embedded_answers(%L, %L::jsonb)', tests.id('la'),
  jsonb_build_array(jsonb_build_object('q', tests.id('e1'), 'c', 'b')))));
select is(tests.get('ceo') #> '{results,0,ok}', 'true'::jsonb, 'Người sửa được: chấm được câu quiz kín');
select is((select jsonb_agg(e ->> 'name' order by e ->> 'name')
           from jsonb_array_elements(tests.get('ceo') -> 'assets') as t(e)),
  '["de-e1.png", "giai-e1.png"]'::jsonb, 'assets: ảnh của câu chấm được');
reset role;

-- prune_exam_data --------------------------------------------------------------------------------

insert into tests.id (name) values ('pg_old'), ('pg_old_sub'), ('pg_new'), ('pg_new_sub'),
                                    ('pa_old'), ('pa_new'), ('pa_sub');
insert into public.exam_sessions (id, quiz_id, user_id, secret_hash, client_id, question_ids,
                                  started_at, created_at)
values
  (tests.id('pg_old'), tests.id('qb'), null, sha256('\x01'::bytea), null,
   array[tests.id('b1')], now() - interval '13 hours', now() - interval '13 hours'),
  (tests.id('pg_new'), tests.id('qb'), null, sha256('\x02'::bytea), null,
   array[tests.id('b1')], now() - interval '11 hours', now() - interval '11 hours'),
  (tests.id('pa_old'), tests.id('qb'), tests.uid('member'), null, gen_random_uuid(),
   array[tests.id('b1')], now() - interval '31 days', now() - interval '31 days'),
  (tests.id('pa_new'), tests.id('qb'), tests.uid('member'), null, gen_random_uuid(),
   array[tests.id('b1')], now() - interval '29 days', now() - interval '29 days');
insert into public.exam_sessions (id, quiz_id, user_id, secret_hash, client_id, question_ids,
                                  started_at, submitted_at, results, created_at)
values
  (tests.id('pg_old_sub'), tests.id('qb'), null, sha256('\x03'::bytea), null, array[tests.id('b1')],
   now() - interval '13 hours', now() - interval '12 hours 30 minutes', '[]', now() - interval '13 hours'),
  (tests.id('pg_new_sub'), tests.id('qb'), null, sha256('\x04'::bytea), null, array[tests.id('b1')],
   now() - interval '11 hours', now() - interval '10 hours', '[]', now() - interval '11 hours'),
  (tests.id('pa_sub'), tests.id('qb'), tests.uid('member'), null, gen_random_uuid(), array[tests.id('b1')],
   now() - interval '400 days', now() - interval '400 days', '[]', now() - interval '400 days');
insert into public.exam_rate (scope, key, window_start, n) values
  ('guest_net_24h', '\x01', now() - interval '3 days', 1),
  ('guest_net_24h', '\x02', now() - interval '1 day', 1);
select tests.put('prune', public.prune_exam_data());
select is((tests.get('prune') ->> 'guest')::int >= 2, true, 'prune_exam_data chạy, báo số phiên khách đã xoá');
select is((select array_agg(n order by n) from tests.id t(n, i)
           where t.n in ('pg_old', 'pg_old_sub', 'pg_new', 'pg_new_sub', 'pa_old', 'pa_new', 'pa_sub')
             and exists (select 1 from public.exam_sessions s where s.id = t.i)),
  array['pa_new', 'pa_sub', 'pg_new', 'pg_new_sub'],
  'Xoá mọi phiên khách > 12 giờ (đã nộp lẫn chưa nộp) + phiên tài khoản dở > 30 ngày; giữ phiên khách < 12 giờ và phiên tài khoản đã nộp');
select is((select count(*)::int from public.exam_sessions
           where user_id is null and created_at < now() - interval '12 hours'), 0,
  'Không còn phiên khách nào quá 12 giờ');
select is((select array_agg(key order by key) from public.exam_rate where key in ('\x01', '\x02')),
  array['\x02'::bytea], 'exam_rate > 2 ngày bị xoá');

-- Không gian chuyển riêng tư → phiên không còn xem được ---------------------------------------------

update public.spaces set visibility = 'private' where id = tests.id('A');
select tests.login('member');
select is(tests.e(tests.q(format('select public.get_exam_review(%L)', tests.get('m1') ->> 'session_id'))),
  'not_found', 'Không gian chuyển riêng tư → get_exam_review not_found');
select is(tests.e(tests.call('submit_exam', jsonb_build_object('session_id', tests.get('mb') -> 'session_id',
            'answers', '[]'::jsonb))), 'not_found', 'Không gian riêng tư → submit_exam not_found');
select is(tests.e(tests.q(format('select public.get_quiz_content(%L, ''questions'')', tests.id('qe')))),
  'not_found', 'Không gian riêng tư → get_quiz_content not_found');
reset role;

select * from finish();
rollback;

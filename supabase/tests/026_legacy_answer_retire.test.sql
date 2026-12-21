-- Batch E bước 2 · 026_legacy_answer_retire (P6-33, D-51): RPC cũ không còn trả đáp án cho người không
-- sửa được. get_quiz → answer / explanation_md null; get_embedded_questions → null với mọi người;
-- export_quiz → forbidden; submit_attempt mode exam → forbidden exam_server_only trên mọi quiz.
-- Người sửa được giữ nguyên (trừ câu nhúng). Ma trận theo vai trò: khách, thành viên xem, người
-- cùng sửa, chủ, admin.
-- Đặc tả: supabase/migrations/026_legacy_answer_retire.sql; docs/project/plan/deployment-and-ops.md §3.5.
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

create table tests.who (name text primary key, id uuid, editor boolean not null);
insert into tests.who values
  ('visitor', null, false),
  ('member', tests.new_user('lr-member@test.local'), false),
  ('coeditor', tests.new_user('lr-coeditor@test.local'), true),
  ('owner', tests.new_user('lr-owner@test.local'), true),
  ('admin', tests.new_user('lr-admin@test.local'), true);
update public.profiles set role = 'editor'
where email in ('lr-owner@test.local', 'lr-coeditor@test.local');
update public.profiles set role = 'admin' where email = 'lr-admin@test.local';
grant select on tests.who to anon, authenticated;

create function tests.uid(p_name text) returns uuid language sql stable as $$
  select id from tests.who where name = p_name;
$$;

create function tests.login(p_name text) returns void language plpgsql as $$
declare
  v uuid := tests.uid(p_name);
begin
  if v is null then
    perform set_config('request.jwt.claims', '{"role":"anon"}', true);
    execute 'set local role anon';
  else
    perform set_config('request.jwt.claims',
      json_build_object('sub', v, 'role', 'authenticated', 'is_anonymous', false)::text, true);
    execute 'set local role authenticated';
  end if;
end;
$$;

-- jsonb của câu SQL; lỗi → {"error": thông báo, "detail": detail}.
create function tests.q(p_sql text) returns jsonb language plpgsql as $$
declare
  v jsonb;
  v_detail text;
begin
  execute p_sql into v;
  return v;
exception when others then
  get stacked diagnostics v_detail = pg_exception_detail;
  return jsonb_build_object('error', sqlerrm, 'detail', coalesce(v_detail, ''));
end;
$$;

-- 'ok' hoặc 'lỗi:detail'.
create function tests.e(p jsonb) returns text language sql immutable as $$
  select case when p ? 'error' then (p ->> 'error') || ':' || (p ->> 'detail') else 'ok' end;
$$;

-- Số câu còn đáp án hoặc lời giải trong một mảng câu.
create function tests.leaks(p jsonb) returns int language sql immutable as $$
  select count(*)::int from jsonb_array_elements(coalesce(p, '[]'::jsonb)) as e(q)
  where coalesce(e.q -> 'answer', 'null'::jsonb) <> 'null'::jsonb
     or coalesce(e.q -> 'explanation_md', 'null'::jsonb) <> 'null'::jsonb;
$$;

create table tests.id (name text primary key, id uuid not null default gen_random_uuid());
insert into tests.id (name) select unnest(array['A', 'qb', 'qe', 'la', 'sb', 'se', 'b1', 'b2', 'e1']);
grant select on tests.id to anon, authenticated;

create function tests.id(p_name text) returns uuid language sql stable as $$
  select id from tests.id where name = p_name;
$$;

create function tests.attempt(p_quiz text, p_mode text, p_q text, p_c text) returns jsonb
language sql as $$
  select tests.q(format('select public.submit_attempt(%L::jsonb)', jsonb_build_object(
    'quiz_id', tests.id(p_quiz), 'client_id', gen_random_uuid(), 'mode', p_mode, 'final', true,
    'answers', jsonb_build_array(jsonb_build_object('q', tests.id(p_q), 'c', p_c)))));
$$;

create table tests.obs (who text primary key, v jsonb);
grant select, insert on tests.obs to anon, authenticated;
grant execute on all functions in schema tests to anon, authenticated;

-- Dữ liệu ----------------------------------------------------------------------------------
-- A công khai (chủ owner; coeditor cùng sửa; member xem). qb: cả hai chế độ; qe: chỉ thi (kín).
-- la: bài học nhúng câu của qb.

insert into public.spaces (id, slug, title, visibility, status, owner_id) values
  (tests.id('A'), 'lr-a', 'Không gian A', 'public', 'published', tests.uid('owner'));
insert into public.space_members (space_id, user_id, role) values
  (tests.id('A'), tests.uid('coeditor'), 'editor'),
  (tests.id('A'), tests.uid('member'), 'viewer');
insert into public.items (id, space_id, type, slug, title, status) values
  (tests.id('qb'), tests.id('A'), 'quiz', 'qb', 'Cả hai', 'published'),
  (tests.id('qe'), tests.id('A'), 'quiz', 'qe', 'Thi kín', 'published'),
  (tests.id('la'), tests.id('A'), 'lesson', 'la', 'Bài A', 'published');
insert into public.lessons (item_id, body_md) values (tests.id('la'), 'x') on conflict do nothing;
update public.quizzes set settings = '{"modes":["exam"]}' where item_id = tests.id('qe');
insert into public.quiz_sections (id, quiz_id, key, title, sort_order) values
  (tests.id('sb'), tests.id('qb'), 'p1', 'Phần B', 10),
  (tests.id('se'), tests.id('qe'), 'p1', 'Phần E', 10);
insert into public.questions (id, section_id, number, type, stem_md, options, answer, explanation_md,
                              sort_order)
values
  (tests.id('b1'), tests.id('sb'), 1, 'single', 'Câu B1',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"', 'Giải b1', 10),
  (tests.id('b2'), tests.id('sb'), 2, 'short_text', 'Thủ đô?', '[]', '["Hà Nội"]', null, 20),
  (tests.id('e1'), tests.id('se'), 1, 'single', 'Câu E1',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"b"', 'Giải e1', 10);

-- Cấu trúc ---------------------------------------------------------------------------------

select ok(exists (select 1 from public.app_migrations where id = '026_legacy_answer_retire'),
  '026_legacy_answer_retire đã ghi sổ');
select ok((select bool_and(p.prosecdef and 'search_path=""' = any (p.proconfig))
           from pg_proc p
           where p.oid in ('public.get_quiz(uuid)'::regprocedure,
                           'public.export_quiz(uuid)'::regprocedure,
                           'public.get_embedded_questions(uuid, jsonb)'::regprocedure,
                           'public.submit_attempt(jsonb)'::regprocedure)),
  'Bốn RPC vẫn security definer, search_path = ''''');
select is((select string_agg(p.proname || '=' || p.provolatile::text, ',' order by p.proname)
           from pg_proc p
           where p.oid in ('public.get_quiz(uuid)'::regprocedure,
                           'public.export_quiz(uuid)'::regprocedure,
                           'public.get_embedded_questions(uuid, jsonb)'::regprocedure,
                           'public.submit_attempt(jsonb)'::regprocedure)),
  'export_quiz=s,get_embedded_questions=s,get_quiz=s,submit_attempt=v',
  'get_quiz / export_quiz / get_embedded_questions stable (không ghi gì), submit_attempt volatile');
select ok(has_function_privilege('anon', 'public.get_quiz(uuid)', 'execute')
          and has_function_privilege('anon', 'public.export_quiz(uuid)', 'execute')
          and has_function_privilege('anon', 'public.get_embedded_questions(uuid, jsonb)', 'execute')
          and has_function_privilege('authenticated', 'public.submit_attempt(jsonb)', 'execute'),
  'Quyền gọi giữ như 023 (frontend cũ nhận lỗi rõ ràng thay vì 404 hàm)');
select ok(not has_function_privilege('anon', 'public.submit_attempt(jsonb)', 'execute')
          and not has_function_privilege('public', 'public.get_quiz(uuid)', 'execute')
          and not has_function_privilege('public', 'public.submit_attempt(jsonb)', 'execute'),
  'Không cấp thêm: anon không gọi submit_attempt, PUBLIC không gọi gì');

-- Ma trận theo vai trò ---------------------------------------------------------------------

create function tests.observe() returns jsonb language plpgsql as $$
declare
  v_quiz jsonb := tests.q(format('select public.get_quiz(%L)', tests.id('qb')));
  v_secret jsonb := tests.q(format('select public.get_quiz(%L)', tests.id('qe')));
  v_embed jsonb := tests.q(format($q$ select public.get_embedded_questions(%L,
                     '[{"item":"qb","section":"p1","number":1},{"item":"qb","section":"p1","number":2},
                       {"item":"qe","section":"p1","number":1}]'::jsonb) $q$, tests.id('la')));
begin
  return jsonb_build_object(
    'get_questions', jsonb_array_length(v_quiz -> 'questions'),
    'get_leaks', tests.leaks(v_quiz -> 'questions'),
    'secret_leaks', tests.leaks(v_secret -> 'questions'),
    'export', tests.e(tests.q(format('select public.export_quiz(%L)', tests.id('qb')))),
    'export_secret', tests.e(tests.q(format('select public.export_quiz(%L)', tests.id('qe')))),
    'embed_found', (select count(*)::int from jsonb_array_elements(v_embed) as e(r) where e.r ? 'id'),
    'embed_leaks', tests.leaks(v_embed),
    'exam', tests.e(tests.attempt('qb', 'exam', 'b1', 'a')),
    'exam_secret', tests.e(tests.attempt('qe', 'exam', 'e1', 'b')),
    'practice', tests.e(tests.attempt('qb', 'practice', 'b1', 'a')));
end;
$$;
grant execute on function tests.observe() to anon, authenticated;

do $$
declare
  w record;
begin
  for w in select name from tests.who loop
    perform tests.login(w.name);
    insert into tests.obs values (w.name, tests.observe());
    reset role;
  end loop;
end;
$$;

select is((select v from tests.obs where who = 'visitor'), jsonb_build_object(
    'get_questions', 2, 'get_leaks', 0, 'secret_leaks', 0,
    'export', 'forbidden:', 'export_secret', 'forbidden:secret_quiz',
    'embed_found', 2, 'embed_leaks', 0,
    'exam', 'permission denied for function submit_attempt:',
    'exam_secret', 'permission denied for function submit_attempt:',
    'practice', 'permission denied for function submit_attempt:'),
  'Khách: get_quiz không đáp án, export forbidden, câu nhúng không đáp án, không gọi được submit_attempt');
select is((select v from tests.obs where who = 'member'), jsonb_build_object(
    'get_questions', 2, 'get_leaks', 0, 'secret_leaks', 0,
    'export', 'forbidden:', 'export_secret', 'forbidden:secret_quiz',
    'embed_found', 2, 'embed_leaks', 0,
    'exam', 'forbidden:exam_server_only', 'exam_secret', 'forbidden:exam_server_only', 'practice', 'ok'),
  'Thành viên xem: get_quiz không đáp án, export forbidden, thi qua submit_attempt → exam_server_only, luyện tập được');
select is((select v from tests.obs where who = w.name), jsonb_build_object(
    'get_questions', 2, 'get_leaks', 2, 'secret_leaks', 1,
    'export', 'ok', 'export_secret', 'ok',
    'embed_found', 3, 'embed_leaks', 0,
    'exam', 'ok', 'exam_secret', 'ok', 'practice', 'ok'),
  format('%s (sửa được): get_quiz / export_quiz / submit_attempt giữ nguyên; câu nhúng cũng không đáp án', w.name))
from tests.who w where w.editor;

-- Không đổi dữ liệu ------------------------------------------------------------------------

select is((select count(*)::int from public.questions
           where quiz_id in (tests.id('qb'), tests.id('qe')) and answer is not null), 3,
  'Câu hỏi giữ nguyên đáp án trong bảng (026 chỉ đổi RPC)');

select * from finish();
rollback;

-- P6-07 / P6-08: lịch sử nhập + hoàn tác (import_runs, list_import_runs, undo_import_run),
-- import_quiz / save_lesson bọc ngoài (giữ mã lỗi và hình dạng kết quả cũ), prompt_overrides,
-- prune_import_runs (chưa hẹn giờ). Đặc tả: supabase/migrations/012_import_history.sql, D-37.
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

-- 011 (biên tập viên) đã chạy chưa: kỳ vọng của prompt_overrides với biên tập viên phụ thuộc.
create table tests.flags as
select exists (select 1 from public.app_migrations where id = '011_editor_members') as has011;
grant select on tests.flags to anon, authenticated;

create table tests.who (name text primary key, id uuid, anon boolean not null);
insert into tests.who values
  ('visitor', null, false),
  ('guest', tests.new_user(null, true), true),
  ('member', tests.new_user('member@test.local'), false),
  ('editor', tests.new_user('editor@test.local'), false),
  ('admin', tests.new_user('admin@test.local'), false);
update public.profiles set role = 'admin', display_name = 'Quản trị 012' where email = 'admin@test.local';
update public.profiles set role = 'editor' where email = 'editor@test.local';

create function tests.uid(p_name text) returns uuid language sql stable security definer as $$
  select id from tests.who where name = p_name;
$$;

create function tests.login(p_name text) returns void language plpgsql as $$
declare
  w tests.who;
begin
  select * into w from tests.who where name = p_name;
  if w.id is null then
    perform set_config('request.jwt.claims', '{"role":"anon"}', true);
    execute 'set local role anon';
  else
    perform set_config('request.jwt.claims',
      json_build_object('sub', w.id, 'role', 'authenticated', 'is_anonymous', w.anon)::text, true);
    execute 'set local role authenticated';
  end if;
end;
$$;

-- Chạy một câu SQL; trả 'ok' hoặc '<thông báo>[:<detail>]'.
create function tests.reason(p_sql text) returns text language plpgsql as $$
declare
  v_detail text;
begin
  execute p_sql;
  return 'ok';
exception when others then
  get stacked diagnostics v_detail = pg_exception_detail;
  return sqlerrm || coalesce(':' || nullif(v_detail, ''), '');
end;
$$;

-- Chạy một câu SQL trả jsonb; lỗi thì trả {"error": ..., "detail": ...}.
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

-- Không gian, mục ------------------------------------------------------------------------

insert into public.spaces (slug, title, visibility, status)
values ('ih-pub', 'Lịch sử nhập', 'public', 'draft');
insert into public.items (space_id, type, slug, title, status)
select s.id, v.type, v.slug, 'Mục ' || v.slug, v.status
from public.spaces s
cross join (values ('quiz', 'q-main', 'published'), ('quiz', 'q-all', 'published'),
                   ('quiz', 'q-app', 'published'), ('quiz', 'q-big', 'published'),
                   ('quiz', 'q-conf', 'published'), ('quiz', 'q-chain', 'published'),
                   ('quiz', 'q-misc', 'published'), ('quiz', 'q-draft', 'draft'),
                   ('quiz', 'q-prune', 'published'), ('quiz', 'q-prune2', 'published'),
                   ('quiz', 'q-prune3', 'published'), ('quiz', 'q-solo', 'published'),
                   ('lesson', 'l-main', 'published'), ('lesson', 'l-draft', 'draft'),
                   ('lesson', 'l-big', 'published')) as v(type, slug, status)
where s.slug = 'ih-pub';
update public.spaces set status = 'published' where slug = 'ih-pub';

create function tests.item(p_slug text) returns uuid language sql stable security definer as $$
  select i.id from public.items i join public.spaces s on s.id = i.space_id
  where s.slug = 'ih-pub' and i.slug = p_slug;
$$;

create function tests.sec(p_item text, p_key text) returns uuid language sql stable security definer as $$
  select s.id from public.quiz_sections s where s.quiz_id = tests.item(p_item) and s.key = p_key;
$$;

create function tests.qid(p_item text, p_key text, p_n int) returns uuid
language sql stable security definer as $$
  select x.id from public.questions x where x.section_id = tests.sec(p_item, p_key) and x.number = p_n;
$$;

create function tests.qcount(p_item text) returns int language sql stable security definer as $$
  select question_count from public.quizzes where item_id = tests.item(p_item);
$$;

create function tests.latest(p_item text) returns uuid language sql stable security definer as $$
  select r.id from public.import_runs r where r.item_id = tests.item(p_item)
  order by r.created_at desc, r.id desc limit 1;
$$;

create function tests.run(p_id uuid) returns public.import_runs language sql stable security definer as $$
  select * from public.import_runs where id = p_id;
$$;

create function tests.runs(p_item text) returns int language sql stable security definer as $$
  select count(*)::int from public.import_runs where item_id = tests.item(p_item);
$$;

create function tests.iq(p_n int, p_stem text default null) returns jsonb language sql immutable as $$
  select jsonb_build_object('number', p_n, 'type', 'single',
    'stem_md', coalesce(p_stem, 'Câu ' || coalesce(p_n::text, 'mới')),
    'options', '[{"id":"a","md":"A"},{"id":"b","md":"B"}]'::jsonb, 'answer', 'a',
    'explanation_md', null, 'lock_options', false, 'tags', '[]'::jsonb, 'difficulty', null,
    'source_ref', null, 'flags', '[]'::jsonb);
$$;

create function tests.isec(p_key text, p_questions jsonb, p_title text default null)
returns jsonb language sql immutable as $$
  select jsonb_build_object('key', p_key, 'title', coalesce(p_title, 'Phần ' || p_key),
                            'description', null, 'questions', p_questions);
$$;

create function tests.payload(p_source jsonb, variadic p_sections jsonb[]) returns jsonb
language sql immutable as $$
  select jsonb_build_object('title', null, 'language', 'vi', 'sections', to_jsonb(p_sections))
         || case when p_source is null then '{}'::jsonb else jsonb_build_object('source', p_source) end;
$$;

create function tests.imp(p_item text, p_payload jsonb, p_mode text) returns jsonb language sql as $$
  select tests.try_json(format('select public.import_quiz(%L, %L::jsonb, %L)',
                               tests.item(p_item), p_payload, p_mode));
$$;

create function tests.undo(p_run uuid, p_force boolean default false) returns jsonb language sql as $$
  select tests.try_json(format('select public.undo_import_run(%L, %L)', p_run, p_force));
$$;

create function tests.list(p_item text) returns jsonb language sql as $$
  select tests.try_json(format('select public.list_import_runs(%L)', tests.item(p_item)));
$$;

create function tests.save(p_item text, p_lesson jsonb) returns jsonb language sql as $$
  select tests.try_json(format('select public.save_lesson(%L, %L::jsonb)', tests.item(p_item), p_lesson));
$$;

create function tests.keys(p jsonb) returns text[] language sql immutable as $$
  select array_agg(k order by k collate "C") from jsonb_object_keys(p) as k;
$$;

grant select on all tables in schema tests to anon, authenticated;

create temp table ids (name text primary key, id uuid);
grant select on ids to anon, authenticated;

-- Cấu trúc, quyền --------------------------------------------------------------------------

select has_table('public', 'import_runs', 'Có bảng import_runs');
select has_table('public', 'prompt_overrides', 'Có bảng prompt_overrides');
select ok((select c.relrowsecurity from pg_class c where c.oid = ('public.' || t)::regclass),
          t || ' bật RLS')
from unnest(array['import_runs', 'prompt_overrides']) t;
select ok(exists (select 1 from pg_indexes where schemaname = 'public' and tablename = 'import_runs'
                 and indexname = 'import_runs_item_idx' and indexdef like '%(item_id, created_at DESC)'),
  'Chỉ mục (item_id, created_at desc)');

select ok(not has_table_privilege('anon', 'public.' || t, p), format('anon không %s %s', p, t))
from unnest(array['import_runs', 'prompt_overrides']) t,
     unnest(array['select', 'insert', 'update', 'delete']) p;
select ok(not has_table_privilege('authenticated', 'public.import_runs', p),
          'Client không ' || p || ' thẳng import_runs')
from unnest(array['insert', 'update', 'delete']) p;
select ok(not has_column_privilege('authenticated', 'public.import_runs', 'snapshot', 'select'),
  'Client không đọc thẳng cột snapshot');
select ok(has_column_privilege('authenticated', 'public.import_runs', 'mode', 'select'),
  'Client đọc được cột khác của import_runs (RLS lọc dòng)');
select ok(not has_column_privilege('authenticated', 'public.prompt_overrides', c, 'insert'),
  'Client không tự ghi ' || c || ' của prompt_overrides')
from unnest(array['updated_by', 'updated_at']) c;

select ok(has_function_privilege('authenticated', f, 'execute'), 'authenticated gọi được ' || f)
from unnest(array['public.import_quiz(uuid, jsonb, text)', 'public.save_lesson(uuid, jsonb)',
                  'public.list_import_runs(uuid)', 'public.undo_import_run(uuid, boolean)']) f;
select ok(not has_function_privilege('anon', f, 'execute'), 'anon không gọi được ' || f)
from unnest(array['public.import_quiz(uuid, jsonb, text)', 'public.save_lesson(uuid, jsonb)',
                  'public.list_import_runs(uuid)', 'public.undo_import_run(uuid, boolean)']) f;
select ok(not has_function_privilege(r, f, 'execute'), r || ' không gọi được ' || f)
from unnest(array['anon', 'authenticated']) r,
     unnest(array['public.save_lesson_core(uuid, jsonb)', 'public.import_quiz_core(uuid, jsonb, text)',
                  'public.prune_import_runs()', 'public.import_snapshot_max_bytes()',
                  'public.import_source_clean(jsonb, text[])', 'public.set_prompt_override_meta()']) f;
select is(
  (select array_agg(p.proname::text order by p.proname) from pg_proc p
   where p.pronamespace = 'public'::regnamespace and p.prosecdef
     and p.proname in ('import_quiz', 'save_lesson', 'save_lesson_core', 'list_import_runs',
                       'undo_import_run')
     and 'search_path=""' = any (p.proconfig)),
  array['import_quiz', 'list_import_runs', 'save_lesson', 'save_lesson_core', 'undo_import_run'],
  'Hàm security definer đặt search_path = ''''');
select is((select count(*)::int from cron.job where jobname = 'studyvault-prune-imports'), 1,
  'Có đúng một job dọn lịch sử nhập (hẹn giờ ở 016_approved_jobs sau khi chủ dự án duyệt)');
select ok(exists (select 1 from public.app_migrations where id = '012_import_history'), 'Ghi sổ 012');

-- Lần nhập 1: replace_all vào quiz rỗng (có nguồn, xin run_id) ------------------------------

select tests.login('admin');
create temp table r1 as
select tests.imp('q-main', tests.payload(
         '{"via":"ai-paste","template":"quiz-extract","templateVersion":3,"override":true,"returnRunId":true,"evil":"x"}',
         tests.isec('p1', jsonb_build_array(tests.iq(1), tests.iq(2), tests.iq(3))),
         tests.isec('p2', jsonb_build_array(tests.iq(1), tests.iq(2)))), 'replace_all') as v;
reset role;
insert into ids select 'run1', (v ->> 'run_id')::uuid from r1;

select is(tests.keys((select v from r1)),
  array['deleted', 'inserted', 'run_id', 'sections_created', 'updated'],
  'returnRunId: kết quả như 007 + run_id');
select is((select v - 'run_id' from r1),
  '{"inserted":5,"updated":0,"deleted":0,"sections_created":2}'::jsonb, 'Lần nhập 1: số liệu');
select is((select id from ids where name = 'run1'), tests.latest('q-main'), 'run_id là dòng import_runs vừa ghi');
select is((tests.run((select id from ids where name = 'run1'))).kind, 'quiz', 'kind = quiz');
select is((tests.run((select id from ids where name = 'run1'))).mode, 'replace_all', 'mode = replace_all');
select is((tests.run((select id from ids where name = 'run1'))).actor_id, tests.uid('admin'), 'actor = admin');
select is((tests.run((select id from ids where name = 'run1'))).space_id,
  (select id from public.spaces where slug = 'ih-pub'), 'space_id của mục');
select is((tests.run((select id from ids where name = 'run1'))).source,
  '{"via":"ai-paste","template":"quiz-extract","templateVersion":3,"override":true}'::jsonb,
  'source của lần nhập chỉ giữ khoá hợp lệ (có override)');
select is((tests.run((select id from ids where name = 'run1'))).stats,
  '{"inserted":5,"updated":0,"deleted":0,"sections_created":2}'::jsonb, 'stats = kết quả core');
select is((select array_agg(u order by u) from unnest((tests.run((select id from ids where name = 'run1'))).inserted_question_ids) u),
  (select array_agg(x.id order by x.id) from public.questions x where x.quiz_id = tests.item('q-main')),
  'inserted_question_ids = mọi câu vừa thêm');
select is((select array_agg(u order by u) from unnest((tests.run((select id from ids where name = 'run1'))).created_section_ids) u),
  (select array_agg(s.id order by s.id) from public.quiz_sections s where s.quiz_id = tests.item('q-main')),
  'created_section_ids = hai phần vừa tạo');
select is(cardinality((tests.run((select id from ids where name = 'run1'))).deleted_question_ids), 0,
  'Không xoá câu nào');
select is((tests.run((select id from ids where name = 'run1'))).snapshot,
  jsonb_build_object('quiz', jsonb_build_object('language', 'vi', 'source', null),
                     'sections', '[]'::jsonb, 'questions', '[]'::jsonb),
  'Ảnh chụp quiz rỗng: chỉ ngôn ngữ / nguồn');
select is((tests.run((select id from ids where name = 'run1'))).snapshot_bytes,
  octet_length((tests.run((select id from ids where name = 'run1'))).snapshot::text), 'snapshot_bytes đúng');
select ok((tests.run((select id from ids where name = 'run1'))).undoable, 'undoable');
select is((tests.run((select id from ids where name = 'run1'))).target_updated_at,
  (select updated_at from public.quizzes where item_id = tests.item('q-main')), 'target_updated_at = quizzes.updated_at');
select is((select source - 'importedAt' from public.quizzes where item_id = tests.item('q-main')),
  '{"format":"svqf","version":1,"via":"ai-paste","template":"quiz-extract","templateVersion":3,"override":true}'::jsonb,
  'quizzes.source như 008 + override');

-- Không xin run_id: kết quả đúng hình dạng 007; nhập lỗi không ghi lịch sử ------------------

select tests.login('admin');
select is(tests.imp('q-misc', tests.payload(null, tests.isec('m1', jsonb_build_array(tests.iq(1)))), 'append'),
  '{"inserted":1,"updated":0,"deleted":0,"sections_created":1}'::jsonb,
  'Không gửi nguồn: kết quả như 007 (không run_id), vẫn ghi lịch sử');
select is(tests.imp('q-misc', tests.payload('{"via":"file","returnRunId":"yes"}',
            tests.isec('m1', jsonb_build_array(tests.iq(2)))), 'append') ? 'run_id', false,
  'returnRunId không phải boolean true: không run_id');
reset role;
select is(tests.runs('q-misc'), 2, 'Mỗi lần import_quiz ghi một dòng');
select is((tests.run(tests.latest('q-misc'))).source, '{"via":"file"}'::jsonb, 'Nhập file: source via file');
select is((tests.run(tests.latest('q-misc'))).mode, 'append', 'mode = append');
select tests.login('admin');
select is(tests.imp('q-misc', tests.payload('{"returnRunId":true}', tests.isec('m1', jsonb_build_array(tests.iq(1)))),
                    'append') ->> 'error', 'number_conflict', 'Lỗi core đi thẳng ra (number_conflict)');
select is(tests.imp('q-misc', tests.payload(null, tests.isec('m1', jsonb_build_array(tests.iq(9)))), 'merge') ->> 'error',
  'invalid_input', 'Chế độ lạ: invalid_input như 007');
select is(tests.try_json(format('select public.import_quiz(%L, %L::jsonb, %L)', tests.item('q-misc'), '[]', 'append')) ->> 'error',
  'invalid_input', 'Payload không phải object: invalid_input như 007');
reset role;
select is(tests.runs('q-misc'), 2, 'Nhập lỗi không ghi lịch sử');

-- Thống kê học của thành viên trên câu sẽ bị sửa tại chỗ (p1#1) và câu không đụng tới (p2#1).
insert into public.question_stats (user_id, question_id, quiz_id, seen, correct, wrong, last_ok)
values (tests.uid('member'), tests.qid('q-main', 'p1', 1), tests.item('q-main'), 3, 2, 1, true),
       (tests.uid('member'), tests.qid('q-main', 'p2', 1), tests.item('q-main'), 4, 4, 0, true);

-- Trạng thái phần p1 trước lần nhập 2 (để so sau khi hoàn tác).
create temp table before2 as
select x.id, x.section_id, x.number, x.type, x.stem_md, x.options, x.answer, x.explanation_md,
       x.lock_options, x.tags, x.difficulty, x.source_ref, x.sort_order, x.flags, x.created_at
from public.questions x where x.section_id = tests.sec('q-main', 'p1');
create temp table before2s as
select s.id, s.key, s.title, s.description, s.sort_order
from public.quiz_sections s where s.quiz_id = tests.item('q-main');
insert into ids values ('p1_1', tests.qid('q-main', 'p1', 1)), ('p1_2', tests.qid('q-main', 'p1', 2)),
                       ('p1_3', tests.qid('q-main', 'p1', 3)), ('p2_1', tests.qid('q-main', 'p2', 1));

-- Lần nhập 2: replace_section p1 (sửa câu 1, thêm câu 4, xoá câu 2 và 3) -------------------

select tests.login('admin');
create temp table r2 as
select tests.imp('q-main', tests.payload('{"via":"ai-paste","returnRunId":true}',
         tests.isec('p1', jsonb_build_array(tests.iq(1, 'Câu 1 sửa'), tests.iq(4, 'Câu 4 mới')), 'Phần 1 mới')),
         'replace_section') as v;
reset role;
insert into ids select 'run2', (v ->> 'run_id')::uuid from r2;

select is((select v - 'run_id' from r2), '{"inserted":1,"updated":1,"deleted":2,"sections_created":0}'::jsonb,
  'Lần nhập 2: sửa 1, thêm 1, xoá 2');
select is((tests.run((select id from ids where name = 'run2'))).mode, 'replace_section', 'mode = replace_section');
select is((tests.run((select id from ids where name = 'run2'))).inserted_question_ids,
  array[tests.qid('q-main', 'p1', 4)], 'inserted_question_ids = câu 4');
select is((select array_agg(u order by u) from unnest((tests.run((select id from ids where name = 'run2'))).deleted_question_ids) u),
  (select array_agg(id order by id) from ids where name in ('p1_2', 'p1_3')), 'deleted_question_ids = câu 2, 3');
select is(cardinality((tests.run((select id from ids where name = 'run2'))).created_section_ids), 0, 'Không tạo phần');
select is((select array_agg(e ->> 'key') from jsonb_array_elements((tests.run((select id from ids where name = 'run2'))).snapshot -> 'sections') e),
  array['p1'], 'Ảnh chụp chỉ có phần trùng khoá với lô');
select is((select array_agg((e ->> 'id')::uuid order by (e ->> 'id')::uuid)
           from jsonb_array_elements((tests.run((select id from ids where name = 'run2'))).snapshot -> 'questions') e),
  (select array_agg(id order by id) from before2), 'Ảnh chụp có đủ 3 câu cũ của p1, không có câu p2');
select is(((tests.run((select id from ids where name = 'run2'))).snapshot -> 'questions' -> 0) ? 'flags', true,
  'Ảnh chụp giữ dòng đầy đủ (cả flags)');

-- Ai đọc / hoàn tác được ---------------------------------------------------------------------

select tests.login('member');
select is(tests.list('q-main') ->> 'error', 'forbidden', 'Thành viên: list_import_runs forbidden');
select is(tests.undo((select id from ids where name = 'run2')) ->> 'error', 'forbidden', 'Thành viên: undo forbidden');
select is((select count(*)::int from public.import_runs), 0, 'Thành viên không đọc thẳng import_runs');
select is(tests.list('q-draft') ->> 'error', 'not_found', 'Mục nháp: not_found (không lộ sự tồn tại)');
select tests.login('editor');
select is(tests.list('q-main') ->> 'error', 'forbidden', 'Biên tập viên không gian khác: list forbidden');
select is(tests.undo((select id from ids where name = 'run2')) ->> 'error', 'forbidden',
  'Biên tập viên không gian khác: undo forbidden');
select is((select count(*)::int from public.import_runs), 0, 'Biên tập viên không gian khác không đọc import_runs');
select tests.login('guest');
select is(tests.list('q-main') ->> 'error', 'forbidden', 'Phiên ẩn danh: list forbidden');
select is(tests.undo((select id from ids where name = 'run2')) ->> 'error', 'forbidden', 'Phiên ẩn danh: undo forbidden');
select tests.login('visitor');
select is(tests.list('q-main') ->> 'error', 'permission denied for function list_import_runs',
  'Khách: không gọi được list_import_runs');
select is(tests.undo((select id from ids where name = 'run2')) ->> 'error',
  'permission denied for function undo_import_run', 'Khách: không gọi được undo_import_run');
select is(tests.reason('select count(*) from public.import_runs'), 'permission denied for table import_runs',
  'Khách không đọc import_runs');
select tests.login('admin');
select is(tests.undo(gen_random_uuid()) ->> 'error', 'not_found', 'Lần nhập không có: not_found');
select is(tests.reason('select snapshot from public.import_runs limit 1'),
  'permission denied for table import_runs', 'Admin cũng không đọc thẳng cột snapshot');
select is((select count(*)::int from public.import_runs where item_id = tests.item('q-main')), 2,
  'Admin đọc thẳng được dòng của mục mình sửa');

create temp table l1 as select tests.list('q-main') as v;
select is(jsonb_array_length((select v from l1)), 2, 'list: 2 lần nhập');
select is((select v -> 0 ->> 'id' from l1)::uuid, (select id from ids where name = 'run2'), 'list: mới trước');
select is((select (v -> 0 ->> 'latest')::boolean and not (v -> 1 ->> 'latest')::boolean from l1), true,
  'list: chỉ lần mới nhất có latest');
select is(tests.keys((select v -> 0 from l1)),
  array['actor_id', 'actor_name', 'created_at', 'deleted_count', 'id', 'inserted_count', 'kind', 'latest',
        'mode', 'sections_created_count', 'snapshot_bytes', 'source', 'stale', 'stats', 'undoable',
        'undone_at', 'undone_by', 'undone_by_name'],
  'list: đúng các khoá, không có snapshot');
select is((select v -> 0 ->> 'actor_name' from l1), 'Quản trị 012', 'list: tên người nhập');
select is((select (v -> 0 ->> 'inserted_count')::int * 10 + (v -> 0 ->> 'deleted_count')::int from l1), 12,
  'list: đếm câu thêm / xoá');
select is((select (v -> 0 ->> 'snapshot_bytes')::int from l1),
  (tests.run((select id from ids where name = 'run2'))).snapshot_bytes, 'list: snapshot_bytes');
select is((select (v -> 0 ->> 'stale')::boolean from l1), false, 'list: chưa đổi gì sau lần nhập');

-- Chỉ lần mới nhất; mục đã đổi thì phải xác nhận --------------------------------------------

select is(tests.undo((select id from ids where name = 'run1')) ->> 'error', 'not_latest',
  'Hoàn tác lần cũ khi còn lần mới hơn: not_latest');
reset role;
update public.import_runs set target_updated_at = target_updated_at - interval '1 minute'
where id = (select id from ids where name = 'run2');
select tests.login('admin');
select is((tests.list('q-main') -> 0 ->> 'stale')::boolean, true, 'list: stale khi mục đổi sau lần nhập');
select is(tests.undo((select id from ids where name = 'run2')) ->> 'error', 'stale', 'Mục đã đổi: stale');
select is(tests.undo((select id from ids where name = 'run2'), null) ->> 'error', 'stale', 'p_force null = không cưỡng bức');
reset role;
select is((tests.run((select id from ids where name = 'run2'))).undone_at, null, 'stale: không đánh dấu hoàn tác');
update public.import_runs set target_updated_at = (select updated_at from public.quizzes where item_id = tests.item('q-main'))
where id = (select id from ids where name = 'run2');

-- Hoàn tác lần nhập 2 ----------------------------------------------------------------------

select tests.login('admin');
select is(tests.undo((select id from ids where name = 'run2')),
  '{"restored":1,"deleted":1,"reinserted":2}'::jsonb, 'Hoàn tác replace_section: trả 1 câu, xoá 1, chèn lại 2');
reset role;
select set_eq(
  format('select id, section_id, number, type, stem_md, options, answer, explanation_md, lock_options, tags,
                 difficulty, source_ref, sort_order, flags, created_at
          from public.questions where section_id = %L', tests.sec('q-main', 'p1')),
  'select * from before2',
  'Phần p1 về đúng từng dòng cũ (id, số câu, đáp án, thứ tự, created_at)');
select set_eq(
  format('select id, key, title, description, sort_order from public.quiz_sections where quiz_id = %L',
         tests.item('q-main')),
  'select * from before2s', 'Phần về đúng tiêu đề / thứ tự cũ');
select is(tests.qid('q-main', 'p1', 4), null, 'Câu lần nhập thêm đã xoá');
select is(tests.qcount('q-main'), 5, 'question_count = 5');
select is((select seen from public.question_stats
           where user_id = tests.uid('member') and question_id = (select id from ids where name = 'p1_1')), 3,
  'Thống kê học trên câu sửa tại chỗ còn nguyên');
select is((select seen from public.question_stats
           where user_id = tests.uid('member') and question_id = (select id from ids where name = 'p2_1')), 4,
  'Thống kê học trên câu không đụng tới còn nguyên');
select isnt((tests.run((select id from ids where name = 'run2'))).undone_at, null, 'Đánh dấu đã hoàn tác');
select is((tests.run((select id from ids where name = 'run2'))).undone_by, tests.uid('admin'), 'undone_by = admin');
select tests.login('admin');
select is(tests.undo((select id from ids where name = 'run2')) ->> 'error', 'already_undone', 'Hoàn tác hai lần: already_undone');
create temp table l2 as select tests.list('q-main') as v;
select is((select (v -> 1 ->> 'latest')::boolean and not (v -> 0 ->> 'latest')::boolean from l2), true,
  'list: lần nhập 1 thành lần mới nhất');
select is((select v -> 0 ->> 'undone_by_name' from l2), 'Quản trị 012', 'list: tên người hoàn tác');

-- Hoàn tác lần nhập 1 (quiz về rỗng): thống kê của câu lần nhập thêm mất theo -------------------

select is(tests.undo((select id from ids where name = 'run1')),
  '{"restored":0,"deleted":5,"reinserted":0}'::jsonb, 'Hoàn tác replace_all vào quiz rỗng: xoá 5 câu');
reset role;
select is((select count(*)::int from public.quiz_sections where quiz_id = tests.item('q-main')), 0,
  'Phần lần nhập tạo bị xoá');
select is(tests.qcount('q-main'), 0, 'Quiz về rỗng');
select is((select count(*)::int from public.question_stats where quiz_id = tests.item('q-main')), 0,
  'Thống kê của câu lần nhập thêm mất khi hoàn tác (đã ghi trong tài liệu)');
select is((select source from public.quizzes where item_id = tests.item('q-main')), null, 'Nguồn quiz về như trước');

-- replace_all xoá phần: hoàn tác chèn lại phần + câu với id gốc ---------------------------------

select tests.login('admin');
select is(tests.imp('q-all', tests.payload('{"via":"file"}',
            tests.isec('s1', jsonb_build_array(tests.iq(1), tests.iq(2))),
            tests.isec('s2', jsonb_build_array(tests.iq(1), tests.iq(2), tests.iq(3, 'Câu ba có $x^2$')))),
            'replace_all') ->> 'inserted', '5', 'q-all: nhập 5 câu');
reset role;
create temp table before_all as
select x.id, x.section_id, x.number, x.type, x.stem_md, x.options, x.answer, x.explanation_md,
       x.lock_options, x.tags, x.difficulty, x.source_ref, x.sort_order, x.flags, x.created_at
from public.questions x where x.quiz_id = tests.item('q-all');
create temp table before_alls as
select s.id, s.key, s.title, s.description, s.sort_order, s.created_at
from public.quiz_sections s where s.quiz_id = tests.item('q-all');
create temp table before_allq as select language, source from public.quizzes where item_id = tests.item('q-all');
insert into public.question_stats (user_id, question_id, quiz_id, seen)
values (tests.uid('member'), tests.qid('q-all', 's1', 1), tests.item('q-all'), 7);

select tests.login('admin');
select is(tests.imp('q-all', tests.payload('{"via":"ai-paste"}',
            tests.isec('s1', jsonb_build_array(tests.iq(1, 'Câu 1 đổi'), tests.iq(5)))) || '{"language":"en"}',
            'replace_all'),
  '{"inserted":1,"updated":1,"deleted":4,"sections_created":0}'::jsonb, 'q-all: replace_all bỏ phần s2');
reset role;
insert into ids values ('allB', tests.latest('q-all'));
select is(cardinality((tests.run((select id from ids where name = 'allB'))).deleted_question_ids), 4,
  'deleted_question_ids gồm cả câu của phần bị xoá');
select is(jsonb_array_length((tests.run((select id from ids where name = 'allB'))).snapshot -> 'sections'), 2,
  'Ảnh chụp replace_all: mọi phần');
select is(jsonb_array_length((tests.run((select id from ids where name = 'allB'))).snapshot -> 'questions'), 5,
  'Ảnh chụp replace_all: mọi câu');
select tests.login('admin');
select is(tests.undo((select id from ids where name = 'allB')),
  '{"restored":1,"deleted":1,"reinserted":4}'::jsonb, 'Hoàn tác replace_all: trả 1, xoá 1, chèn lại 4');
reset role;
select set_eq(
  format('select id, section_id, number, type, stem_md, options, answer, explanation_md, lock_options, tags,
                 difficulty, source_ref, sort_order, flags, created_at
          from public.questions where quiz_id = %L', tests.item('q-all')),
  'select * from before_all', 'Mọi câu về đúng (phần bị xoá có lại câu với id gốc)');
select set_eq(
  format('select id, key, title, description, sort_order, created_at from public.quiz_sections where quiz_id = %L',
         tests.item('q-all')),
  'select * from before_alls', 'Phần bị xoá được chèn lại với id, khoá, thứ tự gốc');
select is((select language from public.quizzes where item_id = tests.item('q-all')), 'vi', 'Ngôn ngữ về như trước');
select is((select source from public.quizzes where item_id = tests.item('q-all')),
  (select source from before_allq), 'Nguồn quiz về đúng bản trước lần nhập');
select is((select seen from public.question_stats where question_id = tests.qid('q-all', 's1', 1)), 7,
  'Thống kê học trên câu sửa tại chỗ còn nguyên');
select is(tests.qcount('q-all'), 5, 'question_count = 5 sau hoàn tác');

-- Mọi lần nhập đã hoàn tác: latest vẫn là boolean (false), không null (zod phía client đòi boolean).
select tests.login('admin');
select is(tests.imp('q-solo', tests.payload(null, tests.isec('s1', jsonb_build_array(tests.iq(1)))),
                    'replace_all') ->> 'inserted', '1', 'q-solo: nhập 1 câu');
select is(tests.undo(tests.latest('q-solo')) ->> 'deleted', '1', 'q-solo: hoàn tác lần nhập duy nhất');
select is((select jsonb_agg(jsonb_typeof(e -> 'latest')) from jsonb_array_elements(tests.list('q-solo')) e),
  '["boolean"]'::jsonb, 'list: hết lần chưa hoàn tác thì latest = false, không null');
select is((tests.list('q-solo') -> 0 ->> 'latest')::boolean, false, 'list: latest false sau khi hoàn tác hết');
reset role;

-- append / "Tạo phần mới" ------------------------------------------------------------------

select tests.login('admin');
select is(tests.imp('q-app', tests.payload(null, tests.isec('a1', jsonb_build_array(tests.iq(1), tests.iq(2)))),
                    'replace_all') ->> 'inserted', '2', 'q-app: nhập 2 câu');
select is(tests.imp('q-app', tests.payload('{"via":"ai-paste","saveMode":"new_section","returnRunId":true}',
            tests.isec('a1', jsonb_build_array(tests.iq(3))), tests.isec('a9', jsonb_build_array(tests.iq(null)))),
            'append') - 'run_id',
  '{"inserted":2,"updated":0,"deleted":0,"sections_created":1}'::jsonb, 'append thêm câu 3 và phần a9');
reset role;
select is((tests.run(tests.latest('q-app'))).mode, 'new_section', 'saveMode new_section ghi đúng chế độ');
select is((tests.run(tests.latest('q-app'))).source, '{"via":"ai-paste"}'::jsonb, 'saveMode không vào source');
select is(jsonb_array_length((tests.run(tests.latest('q-app'))).snapshot -> 'questions'), 0, 'append: ảnh chụp không có câu');
select tests.login('admin');
select is(tests.undo(tests.latest('q-app')), '{"restored":0,"deleted":2,"reinserted":0}'::jsonb, 'Hoàn tác append');
reset role;
select results_eq(format('select number from public.questions where section_id = %L order by number', tests.sec('q-app', 'a1')),
  array[1, 2], 'append hoàn tác: phần a1 còn câu 1, 2');
select is(tests.sec('q-app', 'a9'), null, 'append hoàn tác: phần a9 lần nhập tạo bị xoá');
select tests.login('admin');
select is(tests.imp('q-app', tests.payload('{"saveMode":"bogus"}', tests.isec('a1', jsonb_build_array(tests.iq(7)))),
                    'append') ->> 'inserted', '1', 'saveMode lạ vẫn nhập');
reset role;
select is((tests.run(tests.latest('q-app'))).mode, 'append', 'saveMode lạ: mode = append');
select tests.login('admin');
select is(tests.imp('q-app', tests.payload('{"saveMode":"new_section"}', tests.isec('a1', jsonb_build_array(tests.iq(7)))),
                    'replace_section') ->> 'updated', '1', 'saveMode với replace_section');
reset role;
select is((tests.run(tests.latest('q-app'))).mode, 'replace_section', 'saveMode chỉ áp cho append');

-- Ảnh chụp quá lớn: không lưu, không hoàn tác được --------------------------------------------

select tests.login('admin');
select is(tests.imp('q-big', tests.payload(null, tests.isec('b1', jsonb_build_array(tests.iq(1), tests.iq(2)))),
                    'replace_all') ->> 'inserted', '2', 'q-big: nhập 2 câu');
reset role;
create or replace function public.import_snapshot_max_bytes() returns int language sql stable
set search_path = '' as $$ select 50 $$;
select tests.login('admin');
select is(tests.imp('q-big', tests.payload(null, tests.isec('b1', jsonb_build_array(tests.iq(1, 'Khác')))),
                    'replace_all') ->> 'deleted', '1', 'q-big: replace_all khi trần ảnh chụp = 50 byte');
reset role;
select is((tests.run(tests.latest('q-big'))).snapshot, null, 'Ảnh chụp quá trần: snapshot null');
select is((tests.run(tests.latest('q-big'))).undoable, false, 'Ảnh chụp quá trần: undoable = false');
select cmp_ok((tests.run(tests.latest('q-big'))).snapshot_bytes, '>', 50, 'snapshot_bytes vẫn ghi kích thước thật');
select is(cardinality((tests.run(tests.latest('q-big'))).deleted_question_ids), 1,
  'deleted_question_ids vẫn đúng khi không lưu ảnh chụp');
select tests.login('admin');
select is((tests.list('q-big') -> 0 ->> 'undoable')::boolean, false, 'list: undoable = false');
select is(tests.undo(tests.latest('q-big')) ->> 'error', 'not_undoable', 'Hoàn tác: not_undoable');
select is(tests.qcount('q-big'), 1, 'not_undoable: không đổi gì');
create temp table lbig as
select tests.save('l-big', '{"body_md":"## Một","toc":[{"depth":2,"text":"Một","slug":"mot"}],"reading_minutes":1,"source":{"via":"ai-paste"}}') as v;
reset role;
select is((select v ? 'error' from lbig), false, 'Bài học: lưu được khi ảnh chụp quá trần');
select is((tests.run(tests.latest('l-big'))).snapshot, null, 'Bài học: ảnh chụp quá trần = null');
select is((tests.run(tests.latest('l-big'))).undoable, false, 'Bài học: undoable = false');
create or replace function public.import_snapshot_max_bytes() returns int language sql stable
set search_path = '' as $$ select 8 * 1024 * 1024 $$;

-- Hoàn tác đụng khoá phần đã có: undo_conflict, không đổi gì ----------------------------------

select tests.login('admin');
select is(tests.imp('q-conf', tests.payload(null, tests.isec('k1', jsonb_build_array(tests.iq(1))),
                    tests.isec('k2', jsonb_build_array(tests.iq(1)))), 'replace_all') ->> 'inserted', '2', 'q-conf: 2 phần');
select is(tests.imp('q-conf', tests.payload(null, tests.isec('k1', jsonb_build_array(tests.iq(1, 'Đổi')))), 'replace_all') ->> 'deleted',
  '1', 'q-conf: bỏ phần k2');
reset role;
insert into public.quiz_sections (quiz_id, key, title) values (tests.item('q-conf'), 'k2', 'Phần k2 mới');
select tests.login('admin');
select is(tests.undo(tests.latest('q-conf')) ->> 'error', 'undo_conflict', 'Khoá phần đã bị dùng lại: undo_conflict');
reset role;
select is((select title from public.quiz_sections where quiz_id = tests.item('q-conf') and key = 'k2'), 'Phần k2 mới',
  'undo_conflict: phần mới giữ nguyên');
select is((select stem_md from public.questions where section_id = tests.sec('q-conf', 'k1')), 'Đổi',
  'undo_conflict: câu không bị trả về');
select is((tests.run(tests.latest('q-conf'))).undone_at, null, 'undo_conflict: chưa đánh dấu hoàn tác');

-- Hoàn tác cưỡng bức khi mục đã đổi ----------------------------------------------------------

update public.import_runs set target_updated_at = '2000-01-01' where id = tests.latest('q-misc');
select tests.login('admin');
select is(tests.undo(tests.latest('q-misc')) ->> 'error', 'stale', 'q-misc: stale');
select is(tests.undo(tests.latest('q-misc'), true), '{"restored":0,"deleted":1,"reinserted":0}'::jsonb,
  'p_force = true: hoàn tác dù mục đã đổi');
reset role;
select is(tests.qcount('q-misc'), 1, 'q-misc: còn câu của lần trước');

-- Hoàn tác nối tiếp: lần trước không bị coi là "đã đổi" nếu giữa hai lần không ai sửa ----------

select tests.login('admin');
select is(tests.imp('q-chain', tests.payload(null, tests.isec('c1', jsonb_build_array(tests.iq(1)))), 'append') ->> 'inserted',
  '1', 'q-chain: lần A');
select is(tests.imp('q-chain', tests.payload(null, tests.isec('c1', jsonb_build_array(tests.iq(2)))), 'append') ->> 'inserted',
  '1', 'q-chain: lần B');
reset role;
insert into ids values ('chainB', tests.latest('q-chain'));
insert into ids select 'chainA', r.id from public.import_runs r
where r.item_id = tests.item('q-chain') and r.id <> (select id from ids where name = 'chainB');
-- Giả lập thời gian thật: sau A là 2000-01-01, B bắt đầu từ đúng trạng thái đó.
update public.import_runs set target_updated_at = '2000-01-01' where id = (select id from ids where name = 'chainA');
update public.import_runs set base_updated_at = '2000-01-01' where id = (select id from ids where name = 'chainB');
select tests.login('admin');
select is(tests.undo((select id from ids where name = 'chainB')) ->> 'deleted', '1', 'Hoàn tác B');
select is((tests.list('q-chain') -> 1 ->> 'stale')::boolean, false, 'A không bị coi là đã đổi sau khi hoàn tác B');
select is(tests.undo((select id from ids where name = 'chainA')) ->> 'deleted', '1', 'Hoàn tác tiếp A không cần xác nhận');
select is(tests.imp('q-chain', tests.payload(null, tests.isec('c1', jsonb_build_array(tests.iq(1)))), 'append') ->> 'inserted',
  '1', 'q-chain: lần C');
select is(tests.imp('q-chain', tests.payload(null, tests.isec('c1', jsonb_build_array(tests.iq(2)))), 'append') ->> 'inserted',
  '1', 'q-chain: lần D');
reset role;
insert into ids values ('chainD', tests.latest('q-chain'));
-- Giữa C và D có người sửa: D bắt đầu từ trạng thái khác trạng thái sau C.
update public.import_runs set target_updated_at = '2000-01-01'
where item_id = tests.item('q-chain') and undone_at is null and id <> (select id from ids where name = 'chainD');
update public.import_runs set base_updated_at = '2000-01-02' where id = (select id from ids where name = 'chainD');
select tests.login('admin');
select is(tests.undo((select id from ids where name = 'chainD')) ->> 'deleted', '1', 'Hoàn tác D');
select is((tests.list('q-chain') -> 1 ->> 'stale')::boolean, true, 'C vẫn bị coi là đã đổi (có sửa giữa C và D)');
reset role;

-- save_lesson: giữ mã lỗi và hình dạng kết quả, ghi lần nhập khi via = ai-paste -----------------

select tests.login('admin');
create temp table s0 as
select tests.save('l-main', '{"body_md":"Bản đầu","toc":[],"reading_minutes":1,"title":"Bài gốc","summary":"Tóm tắt gốc","tags":["a"],"layout":"flow","source":{"via":"editor"}}') as v;
reset role;
select is(tests.keys((select v from s0)), array['item_id', 'reading_minutes', 'tags', 'toc', 'updated_at'],
  'save_lesson (không ai-paste): đúng 5 khoá như 009');
select is(tests.runs('l-main'), 0, 'Không ai-paste: không ghi lịch sử');
create temp table lesson0 as
select l.body_md, l.toc, l.reading_minutes, l.tags, l.layout, l.source, i.title, i.summary
from public.lessons l join public.items i on i.id = l.item_id where l.item_id = tests.item('l-main');

select tests.login('admin');
create temp table s1 as
select tests.save('l-main', '{"body_md":"## Mới\n\nNội dung","toc":[{"depth":2,"text":"Mới","slug":"moi"}],"reading_minutes":2,"title":"Bài mới","summary":null,"tags":["b"],"layout":"paged","source":{"via":"ai-paste","template":"lesson-convert","templateVersion":2}}') as v;
reset role;
select is(tests.keys((select v from s1)), array['item_id', 'reading_minutes', 'tags', 'toc', 'updated_at'],
  'ai-paste không xin run_id: kết quả đúng hình dạng 009');
select is(tests.runs('l-main'), 1, 'ai-paste: ghi một lần nhập');
insert into ids values ('les1', tests.latest('l-main'));
select is((tests.run((select id from ids where name = 'les1'))).kind || '/' || (tests.run((select id from ids where name = 'les1'))).mode,
  'lesson/lesson', 'kind / mode = lesson');
select is((tests.run((select id from ids where name = 'les1'))).source,
  '{"via":"ai-paste","template":"lesson-convert","templateVersion":2}'::jsonb, 'source của lần nhập bài học');
select is((tests.run((select id from ids where name = 'les1'))).stats,
  jsonb_build_object('body_chars', char_length(E'## Mới\n\nNội dung'), 'toc', 1), 'stats bài học');
select is((tests.run((select id from ids where name = 'les1'))).snapshot - 'updated_at' - 'source',
  '{"body_md":"Bản đầu","toc":[],"reading_minutes":1,"tags":["a"],"layout":"flow","title":"Bài gốc","summary":"Tóm tắt gốc"}'::jsonb,
  'Ảnh chụp bài học = bản trước khi lưu');
select is((tests.run((select id from ids where name = 'les1'))).target_updated_at,
  (select updated_at from public.lessons where item_id = tests.item('l-main')), 'target_updated_at = lessons.updated_at');
select is((tests.run((select id from ids where name = 'les1'))).target_meta,
  '{"title":"Bài mới","summary":null}'::jsonb, 'target_meta = tiêu đề / tóm tắt ngay sau lần nhập');

select tests.login('admin');
create temp table s2 as
select tests.save('l-main', '{"body_md":"## Lần ba","toc":[{"depth":2,"text":"Lần ba","slug":"lan-ba"}],"reading_minutes":3,"source":{"via":"ai-paste","override":true,"returnRunId":true}}') as v;
reset role;
select is(tests.keys((select v from s2)), array['item_id', 'reading_minutes', 'run_id', 'tags', 'toc', 'updated_at'],
  'returnRunId: thêm run_id');
select is((select (v ->> 'run_id')::uuid from s2), tests.latest('l-main'), 'run_id đúng dòng vừa ghi');
select is((select source ->> 'override' from public.lessons where item_id = tests.item('l-main')), 'true',
  'lessons.source có override');
select is((tests.run(tests.latest('l-main'))).source, '{"via":"ai-paste","override":true}'::jsonb,
  'source của lần nhập có override, không có returnRunId');

-- Lỗi đi thẳng ra, không ghi lịch sử.
select tests.login('admin');
select is(tests.save('l-main', '{"foo":1,"source":{"via":"ai-paste"}}') ->> 'error', 'invalid_input',
  'ai-paste: khoá lạ = invalid_input');
select is(tests.save('l-main', '{"foo":1,"source":{"via":"ai-paste"}}') ->> 'detail', 'unknown_key:foo',
  'ai-paste: detail unknown_key như 009');
select is(tests.save('l-main', '{"layout":"flow","base_updated_at":"2000-01-01T00:00:00Z","source":{"via":"ai-paste"}}') ->> 'error',
  'edit_conflict', 'ai-paste: base_updated_at cũ = edit_conflict');
select is(tests.save('l-main', '{"body_md":"x","source":{"via":"ai-paste"}}') ->> 'detail', 'toc',
  'ai-paste: thân bài thiếu toc = invalid_input:toc');
select is(tests.save('l-main', '{"foo":1}') ->> 'detail', 'unknown_key:foo', 'Không ai-paste: lỗi như 009');
select is(tests.try_json(format('select public.save_lesson(%L, %L::jsonb)', tests.item('l-main'), '[]')) ->> 'detail',
  'not_object', 'Không phải object: not_object như 009');
select is(tests.save('q-main', '{"layout":"flow","source":{"via":"ai-paste"}}') ->> 'error', 'not_found',
  'ai-paste vào mục không phải bài học: not_found');
select is(tests.try_json(format('select public.save_lesson_core(%L, %L::jsonb)', tests.item('l-main'), '{"layout":"flow"}')) ->> 'error',
  'permission denied for function save_lesson_core', 'authenticated không gọi thẳng save_lesson_core');
reset role;
select is(tests.runs('l-main'), 2, 'Lưu lỗi không ghi lịch sử');
select tests.login('member');
select is(tests.save('l-main', '{"layout":"flow","source":{"via":"ai-paste"}}') ->> 'error', 'forbidden',
  'Thành viên: forbidden (ai-paste)');
select is(tests.save('l-main', '{"layout":"flow"}') ->> 'error', 'forbidden', 'Thành viên: forbidden');
select is(tests.save('l-draft', '{"layout":"flow","source":{"via":"ai-paste"}}') ->> 'error', 'not_found',
  'Thành viên, bài nháp: not_found');
select tests.login('visitor');
select is(tests.save('l-main', '{"layout":"flow","source":{"via":"ai-paste"}}') ->> 'error',
  'permission denied for function save_lesson', 'Khách: không gọi được save_lesson');
reset role;
select is(tests.runs('l-main'), 2, 'Người không có quyền không ghi lịch sử');

-- Hoàn tác bài học.
select tests.login('admin');
select is(tests.undo((select id from ids where name = 'les1')) ->> 'error', 'not_latest', 'Bài học: not_latest');
select is(tests.undo(tests.latest('l-main')), '{"restored":1,"deleted":0,"reinserted":0}'::jsonb, 'Hoàn tác lần lưu thứ ba');
reset role;
select is((select body_md from public.lessons where item_id = tests.item('l-main')), E'## Mới\n\nNội dung',
  'Thân bài về bản lần nhập trước');
select is((select source - 'importedAt' from public.lessons where item_id = tests.item('l-main')),
  '{"format":"svlf","version":1,"via":"ai-paste","template":"lesson-convert","templateVersion":2}'::jsonb,
  'Nguồn bài học về bản trước');
select tests.login('admin');
select is(tests.undo((select id from ids where name = 'les1')), '{"restored":1,"deleted":0,"reinserted":0}'::jsonb,
  'Hoàn tác tiếp lần lưu ai-paste đầu');
reset role;
select is(
  (select row(l.body_md, l.toc, l.reading_minutes, l.tags, l.layout, l.source, i.title, i.summary)::text
   from public.lessons l join public.items i on i.id = l.item_id where l.item_id = tests.item('l-main')),
  (select row(body_md, toc, reading_minutes, tags, layout, source, title, summary)::text from lesson0),
  'Bài học về đúng bản đầu (thân bài, toc, thẻ, layout, nguồn, tiêu đề, tóm tắt)');

select tests.login('admin');
select is(tests.save('l-main', '{"layout":"paged","source":{"via":"ai-paste"}}') ? 'error', false, 'Lưu ai-paste lần nữa');
reset role;
update public.import_runs set target_updated_at = '2000-01-01' where id = tests.latest('l-main');
select tests.login('admin');
select is(tests.undo(tests.latest('l-main')) ->> 'error', 'stale', 'Bài học đã đổi: stale');
select is(tests.undo(tests.latest('l-main'), true) ->> 'restored', '1', 'Bài học: p_force hoàn tác được');
reset role;
select is((select layout from public.lessons where item_id = tests.item('l-main')), 'flow', 'layout về bản trước');

-- Đổi tên ở tab Mục (ghi thẳng items, không chạm lessons.updated_at) sau lần nhập: coi là đã đổi,
-- hoàn tác không xác nhận không được lặng lẽ trả tên cũ (review W5 #2).
select tests.login('admin');
select is(tests.save('l-main', '{"body_md":"Nhập AI","toc":[],"reading_minutes":1,"title":"Tên AI","summary":"Tóm tắt AI","source":{"via":"ai-paste"}}') ? 'error',
  false, 'Lưu ai-paste có tiêu đề');
select is((tests.list('l-main') -> 0 ->> 'stale')::boolean, false, 'Ngay sau lần nhập: chưa đổi');
select lives_ok(format($$update public.items set title = 'Tên sửa tay' where id = %L$$, tests.item('l-main')),
  'Admin đổi tên mục (tab Mục)');
select is((tests.list('l-main') -> 0 ->> 'stale')::boolean, true, 'Đổi tên sau lần nhập: stale = true');
select is(tests.undo(tests.latest('l-main')) ->> 'error', 'stale', 'Đổi tên sau lần nhập: hoàn tác không xác nhận bị chặn');
reset role;
select is((select title from public.items where id = tests.item('l-main')), 'Tên sửa tay', 'Tên sửa tay còn nguyên');
select is((tests.run(tests.latest('l-main'))).undone_at, null, 'stale: chưa đánh dấu hoàn tác');
update public.items set title = 'Tên AI', summary = 'Tóm tắt sửa tay' where id = tests.item('l-main');
select tests.login('admin');
select is((tests.list('l-main') -> 0 ->> 'stale')::boolean, true, 'Đổi tóm tắt sau lần nhập: stale = true');
reset role;
update public.items set summary = 'Tóm tắt AI' where id = tests.item('l-main');
select tests.login('admin');
select is((tests.list('l-main') -> 0 ->> 'stale')::boolean, false, 'Đổi về đúng bản lần nhập: hết stale');
select lives_ok(format($$update public.items set title = 'Tên sửa tay 2' where id = %L$$, tests.item('l-main')),
  'Đổi tên lần nữa');
select is(tests.undo(tests.latest('l-main'), true) ->> 'restored', '1', 'p_force: vẫn hoàn tác được');
reset role;
select is((select title || '|' || layout from public.items i join public.lessons l on l.item_id = i.id
           where i.id = tests.item('l-main')), 'Bài gốc|flow', 'p_force: tiêu đề về bản trước lần nhập');

-- Quiz: đổi tên mục không làm lần nhập quiz bị coi là đã đổi (hoàn tác quiz không đụng tên mục).
select tests.login('admin');
select is(tests.imp('q-chain', tests.payload(null, tests.isec('c9', jsonb_build_array(tests.iq(1)))), 'append') ->> 'inserted',
  '1', 'q-chain: lần nhập để thử đổi tên');
select lives_ok(format($$update public.items set title = 'Quiz đổi tên' where id = %L$$, tests.item('q-chain')),
  'Đổi tên quiz');
select is((tests.list('q-chain') -> 0 ->> 'stale')::boolean, false, 'Quiz đổi tên: không stale');
select is((tests.run(tests.latest('q-chain'))).target_meta, null, 'Quiz: target_meta null');
select is(tests.undo(tests.latest('q-chain')) ->> 'deleted', '1', 'Quiz đổi tên: hoàn tác không cần xác nhận');
reset role;
select is((select title from public.items where id = tests.item('q-chain')), 'Quiz đổi tên', 'Hoàn tác quiz giữ tên mới');

-- prompt_overrides ---------------------------------------------------------------------------

select tests.login('admin');
select is(tests.reason(format($$insert into public.prompt_overrides (template_id, body, based_on_version, updated_by)
                                values ('quiz-extract', 'x', 3, %L)$$, tests.uid('member'))),
  'permission denied for table prompt_overrides', 'Không tự ghi updated_by');
select is(tests.reason($$insert into public.prompt_overrides (template_id, body, based_on_version)
                         values ('quiz-extract', 'Mẫu {{SPEC_SVQF}}', 3)$$), 'ok', 'Admin thêm mẫu ghi đè');
select is((select updated_by from public.prompt_overrides where template_id = 'quiz-extract'), tests.uid('admin'),
  'updated_by do server ghi = admin');
select is(tests.reason($$insert into public.prompt_overrides (template_id, body, based_on_version)
                         values ('quiz-extract', 'Bản mới {{SPEC_SVQF}}', 4)
                         on conflict (template_id) do update
                         set template_id = excluded.template_id, body = excluded.body,
                             based_on_version = excluded.based_on_version$$), 'ok',
  'Admin upsert (như PostgREST merge-duplicates)');
select is((select body || '|' || based_on_version from public.prompt_overrides where template_id = 'quiz-extract'),
  'Bản mới {{SPEC_SVQF}}|4', 'Upsert ghi đè');
select is(tests.reason($$insert into public.prompt_overrides (template_id, body, based_on_version) values ('Bad Id', 'x', 1)$$),
  'new row for relation "prompt_overrides" violates check constraint "prompt_overrides_template_id_check"',
  'template_id sai dạng bị từ chối');
select is(tests.reason($$insert into public.prompt_overrides (template_id, body, based_on_version) values ('quiz-solve', '   ', 1)$$),
  'new row for relation "prompt_overrides" violates check constraint "prompt_overrides_body_check"',
  'Thân mẫu toàn khoảng trắng bị từ chối');
select is(tests.reason(format($$insert into public.prompt_overrides (template_id, body, based_on_version) values ('quiz-solve', %L, 1)$$,
                              repeat('a', 50001))),
  'new row for relation "prompt_overrides" violates check constraint "prompt_overrides_body_check"',
  'Thân mẫu quá 50000 ký tự bị từ chối');
select is(tests.reason(format($$insert into public.prompt_overrides (template_id, body, based_on_version) values ('quiz-solve', %L, 1)$$,
                              repeat('a', 50000))), 'ok', 'Thân mẫu đúng 50000 ký tự');
select is(tests.reason($$insert into public.prompt_overrides (template_id, body, based_on_version) values ('lesson-convert', 'x', 0)$$),
  'new row for relation "prompt_overrides" violates check constraint "prompt_overrides_based_on_version_check"',
  'based_on_version 0 bị từ chối');
select is((select count(*)::int from public.prompt_overrides), 2, 'Admin đọc được');

select tests.login('member');
select is((select count(*)::int from public.prompt_overrides), 0, 'Thành viên không đọc được (can_create_space)');
select throws_ok($$insert into public.prompt_overrides (template_id, body, based_on_version) values ('quiz-generate', 'x', 1)$$,
  '42501', null, 'Thành viên không thêm được');
select lives_ok($$update public.prompt_overrides set body = 'hack' where template_id = 'quiz-extract'$$,
  'Thành viên update: không lỗi, không dòng nào');
select lives_ok($$delete from public.prompt_overrides$$, 'Thành viên delete: không dòng nào');

select tests.login('editor');
-- Trước 011 can_create_space() = is_admin(); sau 011 thêm is_editor().
select is((select count(*)::int from public.prompt_overrides),
  case when (select has011 from tests.flags) then 2 else 0 end,
  'Biên tập viên đọc được khi đã có 011 (can_create_space)');
select throws_ok($$insert into public.prompt_overrides (template_id, body, based_on_version) values ('quiz-generate', 'x', 1)$$,
  '42501', null, 'Biên tập viên không thêm được');
select lives_ok($$update public.prompt_overrides set body = 'hack'$$, 'Biên tập viên update: không dòng nào');
select lives_ok($$delete from public.prompt_overrides$$, 'Biên tập viên delete: không dòng nào');

select tests.login('guest');
select is((select count(*)::int from public.prompt_overrides), 0, 'Phiên ẩn danh không đọc được');
select throws_ok($$insert into public.prompt_overrides (template_id, body, based_on_version) values ('quiz-generate', 'x', 1)$$,
  '42501', null, 'Phiên ẩn danh không thêm được');

select tests.login('visitor');
select is(tests.reason('select count(*) from public.prompt_overrides'), 'permission denied for table prompt_overrides',
  'Khách không đọc prompt_overrides');
reset role;
select is((select body from public.prompt_overrides where template_id = 'quiz-extract'), 'Bản mới {{SPEC_SVQF}}',
  'Người không phải admin không sửa được');
select is((select count(*)::int from public.prompt_overrides), 2, 'Người không phải admin không xoá được');
select tests.login('admin');
select is(tests.reason($$delete from public.prompt_overrides where template_id = 'quiz-solve'$$), 'ok', 'Admin xoá (về mặc định)');
reset role;
select is((select count(*)::int from public.prompt_overrides), 1, 'Còn một mẫu ghi đè');

-- prune_import_runs (chưa hẹn giờ) --------------------------------------------------------------

-- Lần mới nhất chưa hoàn tác (duy nhất hoàn tác được) không bị xoá dù 20 lần mới hơn đã hoàn tác
-- (review W5 #7).
-- q-prune3: 21 lần mới nhất đã hoàn tác, rồi 2 lần chưa hoàn tác cũ hơn.
insert into public.import_runs (item_id, space_id, kind, mode, snapshot, created_at, undone_at)
select tests.item('q-prune3'), (select id from public.spaces where slug = 'ih-pub'), 'quiz', 'append', '{}'::jsonb,
       now() - make_interval(secs => g), case when g <= 21 then now() end
from generate_series(1, 23) g;
insert into ids select 'prune-keep', r.id from public.import_runs r
where r.item_id = tests.item('q-prune3') and r.undone_at is null
order by r.created_at desc limit 1;

insert into public.import_runs (item_id, space_id, kind, mode, snapshot, created_at)
select tests.item('q-prune'), (select id from public.spaces where slug = 'ih-pub'), 'quiz', 'append', '{}'::jsonb,
       now() - make_interval(mins => g)
from generate_series(1, 25) g;
insert into public.import_runs (item_id, space_id, kind, mode, snapshot, created_at)
values (tests.item('q-prune2'), (select id from public.spaces where slug = 'ih-pub'), 'quiz', 'append', '{"a":1}', now() - interval '100 days'),
       (tests.item('q-prune2'), (select id from public.spaces where slug = 'ih-pub'), 'quiz', 'append', '{"a":2}', now() - interval '1 day');
select is((public.prune_import_runs() ->> 'deleted')::int >= 5, true, 'prune: báo số dòng đã xoá');
select is(tests.runs('q-prune'), 20, 'prune: giữ 20 lần mới nhất mỗi mục');
select is((select min(created_at) from public.import_runs where item_id = tests.item('q-prune')),
  now() - interval '20 minutes', 'prune: xoá các lần cũ nhất');
select is((select count(*)::int from public.import_runs where item_id = tests.item('q-prune2')), 2,
  'prune: mục ít lần nhập giữ nguyên');
select is((select count(*)::int from public.import_runs where item_id = tests.item('q-prune3')), 21,
  'prune q-prune3: giữ 20 lần mới nhất + lần mới nhất chưa hoàn tác');
select is((select count(*)::int from public.import_runs where id = (select id from ids where name = 'prune-keep')), 1,
  'prune: lần mới nhất chưa hoàn tác được giữ dù 20 lần mới hơn đã hoàn tác');
select is((select count(*)::int from public.import_runs
           where item_id = tests.item('q-prune3') and undone_at is null
             and id <> (select id from ids where name = 'prune-keep')), 0,
  'prune: lần chưa hoàn tác cũ hơn vẫn bị xoá');
select is((select snapshot is null and not undoable from public.import_runs
           where item_id = tests.item('q-prune2') and created_at < now() - interval '90 days'), true,
  'prune: bỏ ảnh chụp quá 90 ngày, không hoàn tác được nữa');
select is((select snapshot from public.import_runs
           where item_id = tests.item('q-prune2') and created_at > now() - interval '90 days'), '{"a":2}'::jsonb,
  'prune: ảnh chụp mới giữ nguyên');

-- Xoá mục xoá luôn lịch sử ------------------------------------------------------------------

insert into ids values ('q-prune', tests.item('q-prune'));
delete from public.items where id = (select id from ids where name = 'q-prune');
select is((select count(*)::int from public.import_runs where item_id = (select id from ids where name = 'q-prune')), 0,
  'Xoá mục: lịch sử xoá theo (cascade)');

select * from finish();
rollback;

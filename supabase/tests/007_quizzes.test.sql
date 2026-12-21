-- P2-06: quiz (007_quizzes). Ma trận đọc quiz theo danh tính × mức truy cập (get_quiz và đọc
-- thẳng 3 bảng), chỉ người sửa được mới ghi (thẳng và qua RPC), flags ẩn với người học, ràng
-- buộc kiểu câu, RPC soạn câu / phần, import_quiz (append / replace_section / replace_all,
-- giới hạn), export_quiz (SVQF v1), question_count.
-- Đặc tả: docs/project/baseline/06-data-model.md §4, §8; 07-content-formats.md §1.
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

-- Chạy một câu SQL; trả 'ok' hoặc '<thông báo lỗi>:<lý do>' (lý do = phần detail trước ' @ ').
-- Kiểm đúng nhánh ràng buộc nào bắt lỗi, không chỉ "có lỗi".
create function tests.reason(p_sql text) returns text language plpgsql as $$
declare
  v_detail text;
begin
  execute p_sql;
  return 'ok';
exception when others then
  get stacked diagnostics v_detail = pg_exception_detail;
  return sqlerrm || ':' || split_part(coalesce(v_detail, ''), ' @ ', 1);
end;
$$;

create table tests.errors (step text, err text);

-- Chạy một câu SQL trả uuid; lỗi thì ghi tests.errors và trả null.
create function tests.try_id(p_step text, p_sql text) returns uuid language plpgsql as $$
declare
  v uuid;
  v_detail text;
begin
  execute p_sql into v;
  return v;
exception when others then
  get stacked diagnostics v_detail = pg_exception_detail;
  insert into tests.errors values (p_step, sqlerrm || coalesce(' / ' || v_detail, ''));
  return null;
end;
$$;

-- Danh tính ----------------------------------------------------------------------------

create table tests.who (name text primary key, id uuid, anon boolean not null);
insert into tests.who values
  ('visitor', null, false),
  ('anon_fresh', tests.new_user(null, true), true),
  ('anon_unlocked', tests.new_user(null, true), true),
  ('member', tests.new_user('member@test.local'), false),
  ('member_disabled', tests.new_user('disabled@test.local'), false),
  ('admin', tests.new_user('admin@test.local'), false);

update public.profiles set role = 'admin' where email = 'admin@test.local';
update public.profiles set disabled = true where email = 'disabled@test.local';

create function tests.uid(p_name text) returns uuid language sql stable as $$
  select id from tests.who where name = p_name;
$$;

create function tests.login(p_name text) returns void language sql as $$
  select tests.act_as(w.id, w.anon) from tests.who w where w.name = p_name;
$$;

-- Không gian và mục quiz ----------------------------------------------------------------

create table tests.sp (
  name text primary key, id uuid not null default gen_random_uuid(),
  visibility text not null, published boolean not null
);
insert into tests.sp (name, visibility, published) values
  ('pub', 'public', true),
  ('pw', 'password', true),
  ('mem', 'members', true),
  ('priv', 'private', true),
  ('dsp', 'public', false),
  ('lab', 'public', true);

insert into public.spaces (id, slug, title, visibility, status)
select id, 'qz-' || name, 'Không gian ' || name, visibility, 'draft' from tests.sp;

insert into public.space_secrets (space_id, password_hash)
select id, extensions.crypt('dung-roi', extensions.gen_salt('bf', 4))
from tests.sp where visibility = 'password';
update public.spaces s set password_version = 1
from tests.sp t where t.id = s.id and t.visibility = 'password';
update public.spaces s set status = 'published'
from tests.sp t where t.id = s.id and t.published;

-- matrix: dùng cho ma trận đọc (mỗi quiz 2 phần, 3 câu, câu đầu có cờ).
create table tests.qz (
  name text primary key, id uuid not null default gen_random_uuid(), sp text not null,
  published boolean not null, matrix boolean not null
);
insert into tests.qz (name, sp, published, matrix) values
  ('pub', 'pub', true, true),
  ('pub_draft', 'pub', false, true),
  ('pw', 'pw', true, true),
  ('mem', 'mem', true, true),
  ('priv', 'priv', true, true),
  ('dsp', 'dsp', true, true),
  ('lab', 'lab', true, false),
  ('val', 'lab', true, false),
  ('imp', 'lab', true, false),
  ('big', 'lab', true, false),
  ('exp', 'lab', true, false);

insert into public.items (id, space_id, type, slug, title, status)
select q.id, s.id, 'quiz', replace(q.name, '_', '-'), 'Quiz ' || q.name,
       case when q.published then 'published' else 'draft' end
from tests.qz q join tests.sp s on s.name = q.sp;

insert into public.quiz_sections (quiz_id, key, title, sort_order)
select q.id, k.key, k.title, k.ord
from tests.qz q
cross join (values ('s1', 'Phần 1', 10), ('s2', 'Phần 2', 20)) as k(key, title, ord)
where q.matrix;

insert into public.quiz_sections (quiz_id, key, title, sort_order)
values ((select id from tests.qz where name = 'val'), 'v', 'Kiểm tra ràng buộc', 10);

-- quiz_id để trống: trigger điền từ phần.
insert into public.questions (section_id, number, type, stem_md, options, answer, sort_order, flags)
select s.id, v.n, 'single', 'Câu ' || v.n,
       '[{"id":"a","md":"Đúng"},{"id":"b","md":"Sai"}]'::jsonb, '"a"'::jsonb, v.n * 10, v.flags
from public.quiz_sections s
join tests.qz q on q.id = s.quiz_id and q.matrix
join (values ('s1', 1, '{ai_unsure}'::text[]), ('s1', 2, '{}'::text[]), ('s2', 1, '{}'::text[]))
  as v(key, n, flags) on v.key = s.key;

-- Phiên ẩn danh đã mở khoá không gian password.
insert into public.space_grants (space_id, user_id, password_version, expires_at)
values ((select id from tests.sp where name = 'pw'), tests.uid('anon_unlocked'), 1,
        now() + interval '1 day');

create function tests.space(p_name text) returns uuid language sql stable as $$
  select id from tests.sp where name = p_name;
$$;

create function tests.quiz(p_name text) returns uuid language sql stable as $$
  select id from tests.qz where name = p_name;
$$;

-- Tra cứu bỏ qua RLS (security definer), dùng được dưới mọi danh tính.
create function tests.sec(p_quiz text, p_key text) returns uuid
language sql stable security definer set search_path = '' as $$
  select s.id from public.quiz_sections s join tests.qz q on q.id = s.quiz_id
  where q.name = p_quiz and s.key = p_key;
$$;

create function tests.qid(p_quiz text, p_key text, p_number int) returns uuid
language sql stable security definer set search_path = '' as $$
  select x.id from public.questions x
  join public.quiz_sections s on s.id = x.section_id
  join tests.qz q on q.id = s.quiz_id
  where q.name = p_quiz and s.key = p_key and x.number = p_number;
$$;

create function tests.qcount(p_quiz text) returns int
language sql stable security definer set search_path = '' as $$
  select q.question_count from public.quizzes q where q.item_id = (select id from tests.qz where name = p_quiz);
$$;

create function tests.flags(p_id uuid) returns text[]
language sql stable security definer set search_path = '' as $$
  select x.flags from public.questions x where x.id = p_id;
$$;

-- Cả dòng câu hỏi (kể cả answer / explanation_md: từ 023 không ai đọc thẳng được hai cột này).
create function tests.qrow(p_id uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select to_jsonb(x) from public.questions x where x.id = p_id;
$$;

create table tests.ids (name text primary key, id uuid);

create function tests.id(p_name text) returns uuid language sql stable as $$
  select id from tests.ids where name = p_name;
$$;

-- Câu hỏi cho import_quiz (ImportQuestion) và phần (ImportSection), lô (ImportPayload).
create function tests.iq(p_number int, p_stem text default null) returns jsonb
language sql immutable as $$
  select jsonb_build_object(
    'number', p_number, 'type', 'single', 'stem_md', coalesce(p_stem, 'Câu ' || coalesce(p_number::text, '?')),
    'options', '[{"id":"a","md":"A"},{"id":"b","md":"B"}]'::jsonb, 'answer', 'a',
    'explanation_md', null, 'lock_options', false, 'tags', '[]'::jsonb, 'difficulty', null,
    'source_ref', null, 'flags', '[]'::jsonb);
$$;

create function tests.isec(p_key text, p_questions jsonb, p_title text default null) returns jsonb
language sql immutable as $$
  select jsonb_build_object('key', p_key, 'title', coalesce(p_title, 'Phần ' || p_key),
                            'description', null, 'questions', p_questions);
$$;

create function tests.payload(variadic p_sections jsonb[]) returns jsonb
language sql immutable as $$
  select jsonb_build_object('title', null, 'language', 'vi', 'sections', to_jsonb(p_sections));
$$;

create function tests.import(p_quiz text, p_payload jsonb, p_mode text) returns jsonb
language sql as $$
  select tests.try_json(format('select public.import_quiz(%L, %L::jsonb, %L)',
                               tests.quiz(p_quiz), p_payload, p_mode));
$$;

-- save_question vào quiz 'val' (phần v) với câu single hợp lệ, ghi đè bằng p_fields.
create function tests.sq(p_fields jsonb) returns text language sql stable as $$
  select format('select public.save_question(%L::jsonb)',
    jsonb_build_object('section_id', tests.sec('val', 'v'), 'type', 'single', 'stem_md', 'Đề',
                       'options', '[{"id":"a","md":"A"},{"id":"b","md":"B"}]'::jsonb,
                       'answer', 'a') || p_fields);
$$;

-- Ma trận đọc ---------------------------------------------------------------------------

-- Kỳ vọng viết độc lập với can_view_item.
create function tests.expect(p_who text, p_quiz text) returns text language sql immutable as $$
  select case
    when p_who = 'admin'
      or p_quiz = 'pub'
      or (p_quiz = 'pw' and p_who in ('anon_unlocked', 'member'))
      or (p_quiz = 'mem' and p_who = 'member')
    -- 026: chỉ người sửa được (admin) nhận đáp án qua get_quiz và export được.
    then format('get=ok export=%s questions=3 answers=%s quizzes=1 sections=2 rows=3 flags=%s',
                case when p_who = 'admin' then 'ok' else 'forbidden' end,
                case when p_who = 'admin' then 3 else 0 end, (p_who = 'admin')::text)
    else 'get=not_found export=not_found questions=0 answers=0 quizzes=0 sections=0 rows=0 flags=false'
  end;
$$;

create function tests.observe(p_quiz uuid) returns text language plpgsql as $$
declare
  v jsonb;
  v_get text := 'ok';
  v_export text := 'ok';
begin
  begin
    v := public.get_quiz(p_quiz);
  exception when others then
    v_get := sqlerrm;
  end;
  begin
    perform public.export_quiz(p_quiz);
  exception when others then
    v_export := sqlerrm;
  end;
  return format('get=%s export=%s questions=%s answers=%s quizzes=%s sections=%s rows=%s flags=%s',
    v_get, v_export,
    coalesce(jsonb_array_length(v -> 'questions'), 0),
    (select count(*) from jsonb_array_elements(coalesce(v -> 'questions', '[]'::jsonb)) as e(q)
     where coalesce(e.q -> 'answer', 'null'::jsonb) <> 'null'::jsonb
        or coalesce(e.q -> 'explanation_md', 'null'::jsonb) <> 'null'::jsonb),
    (select count(*) from public.quizzes q where q.item_id = p_quiz),
    (select count(*) from public.quiz_sections s where s.quiz_id = p_quiz),
    (select count(x.id) from public.questions x where x.quiz_id = p_quiz),
    coalesce((v -> 'questions') @> '[{"flags": ["ai_unsure"]}]'::jsonb, false)::text);
end;
$$;

create table tests.observed (who text, quiz text, result text);

create function tests.snapshot(p_who text) returns void language plpgsql as $$
begin
  perform tests.login(p_who);
  insert into tests.observed select p_who, q.name, tests.observe(q.id) from tests.qz q where q.matrix;
  reset role;
end;
$$;

grant select on all tables in schema tests to anon, authenticated;
grant insert on tests.observed, tests.ids, tests.errors to anon, authenticated;
grant execute on all functions in schema tests to anon, authenticated;

select is(tests.qcount('pub'), 3, 'question_count đếm khi insert');
select is((select count(*)::int from public.quizzes where item_id = tests.quiz('lab')), 1,
  'Mục quiz mới tự có dòng quizzes');

select tests.snapshot(name) from tests.who;

select is(o.result, tests.expect(o.who, o.quiz), format('Đọc: %s × %s', o.who, o.quiz))
from tests.observed o
order by o.who, o.quiz;

select is((select count(*)::int from tests.observed), 36, 'Ma trận đọc đủ 6 × 6 ô');

-- flags ---------------------------------------------------------------------------------

select tests.login('visitor');
select throws_ok('select flags from public.questions', '42501', null, 'Khách không đọc thẳng cột flags');
select throws_ok('select * from public.questions', '42501', null, 'select * trên questions bị từ chối (cột flags)');
reset role;

select tests.login('member');
select throws_ok('select flags from public.questions', '42501', null, 'Thành viên không đọc thẳng cột flags');
select lives_ok('select id, quiz_id, section_id, number, type, stem_md, options, lock_options, tags,
                   difficulty, source_ref, sort_order, created_at, updated_at from public.questions',
  'Thành viên đọc được các cột còn lại');
-- 023: cột đáp án / giải thích không đọc thẳng được (REST, nhúng PostgREST, GraphQL).
select throws_ok('select answer from public.questions', '42501', null,
  'Thành viên không đọc thẳng cột answer (023)');
select throws_ok('select explanation_md from public.questions', '42501', null,
  'Thành viên không đọc thẳng cột explanation_md (023)');
select is(tests.try_json(format('select public.get_quiz(%L)', tests.quiz('pub'))) #> '{questions,0,flags}',
  '[]'::jsonb, 'Người học nhận flags rỗng qua get_quiz');
reset role;

select tests.login('admin');
select throws_ok('select flags from public.questions', '42501', null,
  'Admin cũng không đọc thẳng flags (đọc qua get_quiz)');
select throws_ok('select answer from public.questions', '42501', null,
  'Admin cũng không đọc thẳng answer (023; đọc qua get_quiz / get_quiz_content)');
select is(tests.try_json(format('select public.get_quiz(%L)', tests.quiz('pub'))) #> '{questions,0,flags}',
  '["ai_unsure"]'::jsonb, 'Admin thấy flags qua get_quiz');
reset role;

-- Ghi: người không sửa được -------------------------------------------------------------

select tests.login('member');
select throws_ok(format($$ insert into public.quiz_sections (quiz_id, key, title, sort_order)
                           values (%L, 'x', 'X', 1) $$, tests.quiz('pub')),
  '42501', null, 'Thành viên không thêm được phần');
select is(tests.affected($$ update public.quiz_sections set title = 'x' $$), 0,
  'Thành viên không sửa được phần nào');
select is(tests.affected($$ delete from public.quiz_sections $$), 0,
  'Thành viên không xoá được phần nào');
select throws_ok(format($$ insert into public.questions (section_id, number, type, stem_md, options, answer)
                           values (%L, 9, 'single', 'x', '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"') $$,
                        tests.sec('pub', 's1')),
  '42501', null, 'Thành viên không thêm được câu');
-- Câu sai ghi vào quiz không sửa được: forbidden, không lộ khoá phần / lý do qua invalid_question.
select throws_ok(format($$ insert into public.questions (section_id, number, type, stem_md, options, answer)
                           values (%L, 9, 'single', 'x', '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"z"') $$,
                        tests.sec('priv', 's1')),
  '42501', 'forbidden', 'Câu sai vào quiz private: forbidden, không phải invalid_question');
select throws_ok(format($$ insert into public.questions (section_id, number, type, stem_md, options, answer)
                           values (%L, 9, 'single', 'x', '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"z"') $$,
                        tests.sec('pub', 's1')),
  '42501', 'forbidden', 'Câu sai vào quiz xem được nhưng không sửa được: forbidden');
select is(tests.affected($$ update public.questions set stem_md = 'x' $$), 0,
  'Thành viên không sửa được câu nào');
select is(tests.affected($$ delete from public.questions $$), 0,
  'Thành viên không xoá được câu nào');
select is(tests.affected($$ update public.quizzes set language = 'en' $$), 0,
  'Thành viên không sửa được quiz nào');
select throws_ok($$ update public.quizzes set question_count = 0 $$, '42501', null,
  'question_count không sửa thẳng được');
select throws_ok(format($$ insert into public.quizzes (item_id) values (%L) $$, tests.quiz('pub')),
  '42501', null, 'Không thêm thẳng dòng quizzes');
select throws_ok(format($$ select public.save_section(%L, '{"title":"X"}') $$, tests.quiz('pub')),
  '42501', 'forbidden', 'Thành viên: save_section forbidden');
select throws_ok(format($$ select public.save_question(%L::jsonb) $$,
                        jsonb_build_object('section_id', tests.sec('pub', 's1'), 'type', 'single',
                                           'stem_md', 'x', 'answer', 'a',
                                           'options', '[{"id":"a","md":"A"},{"id":"b","md":"B"}]'::jsonb)),
  '42501', 'forbidden', 'Thành viên: save_question forbidden');
select throws_ok(format($$ select public.save_quiz_settings(%L, '{"defaultCount":10}') $$, tests.quiz('pub')),
  '42501', 'forbidden', 'Thành viên: save_quiz_settings forbidden');
select throws_ok(format($$ select public.import_quiz(%L, %L::jsonb, 'append') $$, tests.quiz('pub'),
                        tests.payload(tests.isec('s9', jsonb_build_array(tests.iq(null))))),
  '42501', 'forbidden', 'Thành viên: import_quiz forbidden');
select throws_ok(format($$ select public.delete_questions(array[%L]::uuid[]) $$, tests.qid('pub', 's1', 1)),
  '42501', 'forbidden', 'Thành viên: delete_questions forbidden');
select throws_ok(format($$ select public.move_questions(array[%L]::uuid[], %L) $$,
                        tests.qid('pub', 's1', 1), tests.sec('pub', 's2')),
  '42501', 'forbidden', 'Thành viên: move_questions forbidden');
select throws_ok(format($$ select public.reorder_questions(%L, array[%L, %L]::uuid[]) $$,
                        tests.sec('pub', 's1'), tests.qid('pub', 's1', 2), tests.qid('pub', 's1', 1)),
  '42501', 'forbidden', 'Thành viên: reorder_questions forbidden');
select throws_ok(format($$ select public.reorder_sections(%L, array[%L, %L]::uuid[]) $$,
                        tests.quiz('pub'), tests.sec('pub', 's2'), tests.sec('pub', 's1')),
  '42501', 'forbidden', 'Thành viên: reorder_sections forbidden');
select throws_ok(format($$ select public.set_question_tags(array[%L]::uuid[], array['x'], null) $$,
                        tests.qid('pub', 's1', 1)),
  '42501', 'forbidden', 'Thành viên: set_question_tags forbidden');
select throws_ok(format($$ select public.clear_question_flags(array[%L]::uuid[]) $$, tests.qid('pub', 's1', 1)),
  '42501', 'forbidden', 'Thành viên: clear_question_flags forbidden');
select throws_ok(format($$ select public.delete_section(%L) $$, tests.sec('pub', 's2')),
  '42501', 'forbidden', 'Thành viên: delete_section forbidden');
-- Quiz không xem được: not_found (không lộ sự tồn tại).
select throws_ok(format($$ select public.get_quiz(%L) $$, tests.quiz('priv')),
  'P0001', 'not_found', 'get_quiz quiz private: not_found');
select throws_ok(format($$ select public.export_quiz(%L) $$, tests.quiz('priv')),
  'P0001', 'not_found', 'export_quiz quiz private: not_found');
select throws_ok(format($$ select public.save_section(%L, '{"title":"X"}') $$, tests.quiz('priv')),
  'P0001', 'not_found', 'save_section quiz private: not_found');
select throws_ok(format($$ select public.import_quiz(%L, %L::jsonb, 'append') $$, tests.quiz('priv'),
                        tests.payload(tests.isec('s9', jsonb_build_array(tests.iq(null))))),
  'P0001', 'not_found', 'import_quiz quiz private: not_found');
select throws_ok(format($$ select public.delete_questions(array[%L]::uuid[]) $$, tests.qid('priv', 's1', 1)),
  'P0001', 'not_found', 'delete_questions quiz private: not_found');
select throws_ok(format($$ select public.delete_section(%L) $$, tests.sec('pub_draft', 's1')),
  'P0001', 'not_found', 'delete_section quiz nháp: not_found');
select throws_ok(format($$ select public.get_quiz(%L) $$, gen_random_uuid()),
  'P0001', 'not_found', 'get_quiz id không tồn tại: not_found');
reset role;

select tests.login('anon_unlocked');
select throws_ok(format($$ select public.save_section(%L, '{"title":"X"}') $$, tests.quiz('pw')),
  '42501', 'forbidden', 'Ẩn danh đã mở khoá: xem được nhưng không sửa được');
reset role;

select tests.login('visitor');
select throws_ok($$ select public.save_question('{}'::jsonb) $$, '42501', null,
  'Khách không gọi được save_question');
select throws_ok(format($$ select public.import_quiz(%L, '{}'::jsonb, 'append') $$, tests.quiz('pub')),
  '42501', null, 'Khách không gọi được import_quiz');
select is(tests.try_json(format('select public.export_quiz(%L)', tests.quiz('pub'))) ->> 'error', 'forbidden',
  'Khách không export được quiz công khai (026: bản xuất có đáp án, chỉ người sửa được)');
reset role;

select ok(has_function_privilege('anon', 'public.get_quiz(uuid)', 'execute'), 'anon gọi được get_quiz');
select ok(has_function_privilege('anon', 'public.export_quiz(uuid)', 'execute'), 'anon gọi được export_quiz');
select ok(not has_function_privilege('anon', 'public.import_quiz(uuid, jsonb, text)', 'execute'),
  'anon không gọi được import_quiz');
select ok(not has_function_privilege('authenticated', 'public.quiz_guard(uuid, boolean)', 'execute'),
  'Client không gọi được hàm phụ quiz_guard');
select ok(not has_function_privilege('authenticated', 'public.check_question_row()', 'execute'),
  'Client không gọi được hàm trigger');

-- Dòng quizzes theo loại mục ---------------------------------------------------------------

select tests.login('admin');
select lives_ok(format($$ insert into public.items (space_id, type, slug, title) values (%L, 'quiz', 'moi', 'Quiz mới') $$,
                       tests.space('lab')), 'Admin tạo mục quiz');
select is((select q.settings from public.quizzes q join public.items i on i.id = q.item_id
           where i.slug = 'moi' and i.space_id = tests.space('lab')), '{}'::jsonb,
  'Mục quiz mới có dòng quizzes với settings rỗng');
select is(tests.try_json(format('select public.get_quiz(%L)',
            (select id from public.items where slug = 'moi' and space_id = tests.space('lab')))) - 'updated_at' - 'item_id',
  '{"language": "vi", "settings": {"modes": ["practice", "exam"], "defaultTimeMin": null, "defaultCount": null,
    "showExplanationInExam": false}, "question_count": 0, "sections": [], "questions": []}'::jsonb,
  'get_quiz quiz rỗng: settings trộn mặc định, mảng rỗng');
select lives_ok(format($$ insert into public.items (space_id, type, slug, title) values (%L, 'link', 'lien-ket', 'Link') $$,
                       tests.space('lab')), 'Admin tạo mục link');
select is((select count(*)::int from public.quizzes q join public.items i on i.id = q.item_id where i.type <> 'quiz'),
  0, 'Mục không phải quiz không có dòng quizzes');
select throws_ok(format($$ select public.get_quiz(%L) $$,
                        (select id from public.items where slug = 'lien-ket' and space_id = tests.space('lab'))),
  'P0001', 'not_found', 'get_quiz trên mục link: not_found');
select throws_ok(format($$ update public.quizzes set question_count = 99 where item_id = %L $$, tests.quiz('lab')),
  '42501', null, 'Admin cũng không sửa thẳng question_count');
reset role;

select throws_ok(format($$ insert into public.quizzes (item_id)
                           select id from public.items where slug = 'lien-ket' and space_id = %L $$, tests.space('lab')),
  'P0001', 'item_type_mismatch', 'Không gắn quizzes vào mục link');
select throws_ok(format($$ update public.quizzes set item_id = (select id from public.items where slug = 'lien-ket' and space_id = %L)
                           where item_id = %L $$, tests.space('lab'), tests.quiz('lab')),
  'P0001', 'item_type_mismatch', 'Không chuyển quizzes sang mục link');

-- Ràng buộc kiểu câu (admin, qua save_question → trigger) ----------------------------------

select tests.login('admin');
-- Mỗi ô đổi đúng một trường của câu single hợp lệ; kỳ vọng cả nhánh lý do (detail).
select throws_ok(tests.sq('{"type":"essay"}'), 'P0001', 'invalid_question', 'type lạ: mã lỗi P0001');
select is(tests.reason(tests.sq(c.fields)), 'invalid_question:' || c.reason, c.descr)
from (values
  ('{"type":"essay"}'::jsonb, 'type', 'type lạ'),
  ('{"stem_md":"   "}', 'stem', 'Đề rỗng'),
  (jsonb_build_object('stem_md', repeat('x', 5001)), 'stem', 'Đề > 5000 ký tự'),
  ('{"number":0}', 'number', 'number < 1'),
  ('{"options":[{"id":"a","md":"A"}]}', 'options_count', 'single: cần ≥ 2 phương án'),
  (jsonb_build_object('options',
     (select jsonb_agg(jsonb_build_object('id', chr(97 + g), 'md', 'P' || g)) from generate_series(0, 10) g)),
   'options', 'single: 11 phương án (id thứ 11 vượt a…j)'),
  ('{"options":[{"id":"A","md":"A"},{"id":"b","md":"B"}],"answer":"b"}', 'options', 'id phương án phải là a…j'),
  ('{"options":[{"id":"a","md":"A"},{"id":"a","md":"B"}]}', 'option_ids', 'id phương án không trùng'),
  ('{"options":[{"id":"a","md":"  "},{"id":"b","md":"B"}]}', 'options', 'Phương án rỗng'),
  (jsonb_build_object('options', jsonb_build_array(jsonb_build_object('id', 'a', 'md', repeat('x', 2001)),
                                                   jsonb_build_object('id', 'b', 'md', 'B'))),
   'options', 'Phương án > 2000 ký tự'),
  ('{"options":["A","B"]}', 'options', 'Phương án phải là object'),
  ('{"options":[{"id":"a"},{"id":"b","md":"B"}]}', 'options', 'Phương án thiếu md'),
  ('{"options":{"a":"A"}}', 'options', 'options phải là mảng'),
  ('{"answer":"c"}', 'answer', 'single: đáp án phải có trong phương án'),
  ('{"answer":["a"]}', 'answer', 'single: đáp án là một chuỗi'),
  ('{"answer":null}', 'answer', 'Thiếu đáp án'),
  ('{"type":"multiple","answer":[]}', 'answer', 'multiple: cần ≥ 1 đáp án'),
  ('{"type":"multiple","answer":["a","a"]}', 'answer', 'multiple: đáp án không trùng'),
  ('{"type":"multiple","answer":["a","c"]}', 'answer', 'multiple: đáp án phải có trong phương án'),
  ('{"type":"multiple","answer":"a"}', 'answer', 'multiple: đáp án là mảng'),
  ('{"type":"multiple","options":[{"id":"a","md":"A"}],"answer":["a"]}', 'options_count',
   'multiple: cần ≥ 2 phương án'),
  ('{"type":"true_false","options":[{"id":"a","md":"Đúng"},{"id":"b","md":"Sai"},{"id":"c","md":"?"}]}',
   'options_count', 'true_false: đúng 2 phương án'),
  ('{"type":"true_false","options":[{"id":"a","md":"Đúng"},{"id":"c","md":"Sai"}]}', 'options_count',
   'true_false: id là a, b'),
  ('{"type":"true_false","answer":"c"}', 'answer', 'true_false: đáp án a hoặc b'),
  ('{"type":"true_false","answer":true}', 'answer', 'true_false: đáp án là id, không phải boolean'),
  ('{"type":"short_text","answer":["x"]}', 'options_count', 'short_text: không có phương án'),
  ('{"type":"short_text","options":[],"answer":[]}', 'answer', 'short_text: cần ≥ 1 đáp án'),
  ('{"type":"short_text","options":[],"answer":["  "]}', 'answer', 'short_text: đáp án không rỗng'),
  ('{"type":"short_text","options":[],"answer":"x"}', 'answer', 'short_text: đáp án là mảng'),
  ('{"type":"short_text","options":[],"answer":[1]}', 'answer', 'short_text: đáp án là chuỗi'),
  (jsonb_build_object('type', 'short_text', 'options', '[]'::jsonb, 'answer', jsonb_build_array(repeat('x', 201))),
   'answer', 'short_text: đáp án ≤ 200 ký tự'),
  (jsonb_build_object('type', 'short_text', 'options', '[]'::jsonb,
                      'answer', (select jsonb_agg('d' || g) from generate_series(1, 21) g)),
   'answer', 'short_text: ≤ 20 đáp án'),
  (jsonb_build_object('tags', (select jsonb_agg('t' || g) from generate_series(1, 21) g)), 'tags', '≤ 20 thẻ'),
  ('{"tags":["  "]}', 'tags', 'Thẻ không rỗng'),
  (jsonb_build_object('tags', jsonb_build_array(repeat('t', 51))), 'tags', 'Thẻ ≤ 50 ký tự'),
  ('{"flags":["  "]}', 'flags', 'Cờ không rỗng'),
  ('{"difficulty":4}', 'difficulty', 'difficulty 1…3'),
  (jsonb_build_object('explanation_md', repeat('x', 10001)), 'explanation', 'Giải thích ≤ 10000 ký tự'),
  (jsonb_build_object('source_ref', repeat('x', 201)), 'source_ref', 'Nguồn ≤ 200 ký tự')
) as c(fields, reason, descr);

select lives_ok(tests.sq('{}'), 'single hợp lệ');
select lives_ok(tests.sq('{"type":"multiple","options":[{"id":"a","md":"A"},{"id":"b","md":"B"},{"id":"c","md":"C"}],"answer":["c"]}'),
  'multiple một đáp án hợp lệ');
select lives_ok(tests.sq('{"type":"true_false","options":[{"id":"a","md":"Đúng"},{"id":"b","md":"Sai"}],"answer":"b"}'),
  'true_false hợp lệ');
select lives_ok(tests.sq('{"type":"short_text","options":[],"answer":["Hà Nội","Ha Noi"]}'), 'short_text hợp lệ');
select lives_ok(tests.sq(jsonb_build_object('options',
                   (select jsonb_agg(jsonb_build_object('id', chr(97 + g), 'md', 'P' || g)) from generate_series(0, 9) g))),
  '10 phương án hợp lệ');
select results_eq(format('select number from public.questions where section_id = %L order by number', tests.sec('val', 'v')),
  array[1, 2, 3, 4, 5], 'Câu không ghi số được đánh 1, 2, 3…');
select throws_ok(tests.sq('{"number":1}'), 'P0001', 'number_conflict', 'save_question: số câu đã có trong phần');
reset role;

-- Trigger áp cả khi ghi thẳng.
select throws_ok(format($$ insert into public.questions (quiz_id, section_id, number, type, stem_md, options, answer)
                           values (%L, %L, 99, 'single', 'x', '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"') $$,
                        tests.quiz('pub'), tests.sec('val', 'v')),
  'P0001', 'invalid_question', 'quiz_id phải khớp quiz của phần');
select throws_ok(format($$ update public.questions set section_id = %L where id = %L $$,
                        tests.sec('pub', 's2'), tests.qid('val', 'v', 1)),
  'P0001', 'invalid_question', 'Không chuyển câu sang phần của quiz khác');
select throws_ok(format($$ update public.questions set answer = '"z"' where id = %L $$, tests.qid('val', 'v', 1)),
  'P0001', 'invalid_question', 'Update thẳng đáp án sai bị chặn');
select throws_ok(format($$ update public.quiz_sections set quiz_id = %L where id = %L $$,
                        tests.quiz('pub'), tests.sec('val', 'v')),
  'P0001', 'section_quiz_immutable', 'Không chuyển phần sang quiz khác');
select throws_ok(format($$ insert into public.quiz_sections (quiz_id, key, title) values (%L, 'Có Dấu', 'x') $$,
                        tests.quiz('val')),
  '23514', null, 'Khoá phần sai dạng');
select throws_ok(format($$ insert into public.quiz_sections (quiz_id, key, title) values (%L, 'v', 'x') $$,
                        tests.quiz('val')),
  '23505', null, 'Khoá phần không trùng trong quiz');

-- RPC soạn quiz (admin, quiz 'lab') -----------------------------------------------------

select tests.login('admin');
insert into tests.ids values
  ('sec_v', tests.try_id('sec_v', format($$ select public.save_section(%L, '{"key":"v","title":"Kiểm tra"}') $$, tests.quiz('lab'))));
insert into tests.ids values
  ('sec_db', tests.try_id('sec_db', format($$ select public.save_section(%L, '{"title":"Phần Đặc biệt"}') $$, tests.quiz('lab'))));
insert into tests.ids values
  ('sec_db2', tests.try_id('sec_db2', format($$ select public.save_section(%L, '{"title":"Phần đặc biệt!"}') $$, tests.quiz('lab'))));
select is((select key from public.quiz_sections where id = tests.id('sec_db')), 'phan-dac-biet',
  'Khoá phần sinh từ tiêu đề, bỏ dấu');
select is((select key from public.quiz_sections where id = tests.id('sec_db2')), 'phan-dac-biet-2',
  'Khoá trùng thì thêm hậu tố số');
select results_eq(format('select key from public.quiz_sections where quiz_id = %L order by sort_order', tests.quiz('lab')),
  array['v', 'phan-dac-biet', 'phan-dac-biet-2'], 'Phần mới xếp cuối');
select throws_ok(format($$ select public.save_section(%L, '{"key":"v","title":"Trùng"}') $$, tests.quiz('lab')),
  'P0001', 'section_key_taken', 'save_section: khoá đã có');
select throws_ok(format($$ select public.save_section(%L, '{"title":"  "}') $$, tests.quiz('lab')),
  '22023', 'invalid_input', 'save_section: tiêu đề rỗng');
select throws_ok(format($$ select public.save_section(%L, '{"key":"Có Dấu","title":"x"}') $$, tests.quiz('lab')),
  '22023', 'invalid_input', 'save_section: khoá sai dạng');
select is(tests.try_id('sec_db rename', format($$ select public.save_section(%L, %L::jsonb) $$, tests.quiz('lab'),
            jsonb_build_object('id', tests.id('sec_db'), 'title', 'Đổi tên', 'description', 'Mô tả'))),
  tests.id('sec_db'), 'save_section sửa: trả cùng id');
select is((select title || '|' || key || '|' || description from public.quiz_sections where id = tests.id('sec_db')),
  'Đổi tên|phan-dac-biet|Mô tả', 'save_section sửa tiêu đề, giữ khoá');

insert into tests.ids values
  ('q1', tests.try_id('q1', format('select public.save_question(%L::jsonb)', jsonb_build_object(
    'section_id', tests.id('sec_v'), 'type', 'single', 'stem_md', 'Câu một',
    'options', '[{"id":"a","md":"A","extra":1},{"id":"b","md":"B"}]'::jsonb, 'answer', 'b',
    'tags', '[" a ", "a", "b"]'::jsonb, 'explanation_md', '   ', 'flags', '["ai_unsure"]'::jsonb))));
insert into tests.ids values
  ('q2', tests.try_id('q2', format('select public.save_question(%L::jsonb)', jsonb_build_object(
    'section_id', tests.id('sec_v'), 'type', 'multiple', 'stem_md', 'Câu hai',
    'options', '[{"id":"a","md":"A"},{"id":"b","md":"B"},{"id":"c","md":"C"}]'::jsonb,
    'answer', '["a","c"]'::jsonb, 'flags', '["duplicate"]'::jsonb))));
insert into tests.ids values
  ('q3', tests.try_id('q3', format('select public.save_question(%L::jsonb)', jsonb_build_object(
    'section_id', tests.id('sec_v'), 'type', 'true_false', 'stem_md', 'Câu ba',
    'options', '[{"id":"a","md":"Đúng"},{"id":"b","md":"Sai"}]'::jsonb, 'answer', 'a'))));
insert into tests.ids values
  ('q4', tests.try_id('q4', format('select public.save_question(%L::jsonb)', jsonb_build_object(
    'section_id', tests.id('sec_v'), 'type', 'short_text', 'stem_md', 'Câu bốn',
    'answer', '["x"]'::jsonb))));
select is((select array_agg(number order by number) from public.questions where section_id = tests.id('sec_v')),
  array[1, 2, 3, 4], 'save_question: number trống → max + 1');
select is((select options from public.questions where id = tests.id('q1')),
  '[{"id":"a","md":"A"},{"id":"b","md":"B"}]'::jsonb, 'Phương án chỉ giữ id, md');
select is((select tags from public.questions where id = tests.id('q1')), array['a', 'b'],
  'Thẻ cắt khoảng trắng, bỏ trùng');
select is(tests.qrow(tests.id('q1')) ->> 'explanation_md', null::text,
  'Giải thích rỗng → null');
select is(tests.flags(tests.id('q1')), array['ai_unsure'], 'flags được lưu');
select is(tests.qcount('lab'), 4, 'question_count = 4');

select is(tests.try_id('q1 edit', format('select public.save_question(%L::jsonb)',
            jsonb_build_object('id', tests.id('q1'), 'stem_md', 'Câu một (sửa)'))),
  tests.id('q1'), 'save_question sửa: giữ id');
select is((select (r ->> 'stem_md') || '|' || (r -> 'answer' #>> '{}') from tests.qrow(tests.id('q1')) as r),
  'Câu một (sửa)|b', 'Sửa trường được gửi, giữ trường không gửi');
select throws_ok(format('select public.save_question(%L::jsonb)',
                        jsonb_build_object('id', tests.id('q1'), 'number', 2)),
  'P0001', 'number_conflict', 'save_question sửa: số câu trùng');

select is(public.set_question_tags(array[tests.id('q1'), tests.id('q2')], array['c', ' d '], array['a']), 2,
  'set_question_tags trả số câu');
select is((select tags from public.questions where id = tests.id('q1')), array['b', 'c', 'd'],
  'set_question_tags: gỡ a, thêm c, d');
select is((select tags from public.questions where id = tests.id('q2')), array['c', 'd'],
  'set_question_tags trên câu chưa có thẻ');
select is(public.set_question_tags(array[tests.id('q2')], array[null, '  '], array[null]), 1,
  'set_question_tags: phần tử null / rỗng bị bỏ qua');
select is((select tags from public.questions where id = tests.id('q2')), array['c', 'd'],
  'set_question_tags: null trong p_remove không gỡ sạch thẻ');
select throws_ok(format($$ select public.set_question_tags(array[%L, %L]::uuid[], array['x'], null) $$,
                        tests.id('q1'), gen_random_uuid()),
  '22023', 'invalid_ids', 'set_question_tags: id không tồn tại');
select is(public.clear_question_flags(array[tests.id('q1')]), 1, 'clear_question_flags trả số câu');
select is(tests.flags(tests.id('q1')), '{}'::text[], 'clear_question_flags xoá cờ');
select is(tests.flags(tests.id('q2')), array['duplicate'], 'Câu khác giữ cờ');

insert into tests.ids values
  ('q5', tests.try_id('q5', format('select public.save_question(%L::jsonb)', jsonb_build_object(
    'section_id', tests.id('sec_db'), 'number', 5, 'type', 'single', 'stem_md', 'Câu năm',
    'options', '[{"id":"a","md":"A"},{"id":"b","md":"B"}]'::jsonb, 'answer', 'a'))));
select is(public.move_questions(array[tests.id('q2'), tests.id('q1')], tests.id('sec_db')), 2,
  'move_questions trả số câu đã chuyển');
select results_eq(format('select id from public.questions where section_id = %L order by sort_order', tests.id('sec_db')),
  array[tests.id('q5'), tests.id('q1'), tests.id('q2')], 'Câu chuyển tới xếp cuối, giữ thứ tự cũ');
select results_eq(format('select number from public.questions where section_id = %L order by sort_order', tests.id('sec_db')),
  array[5, 6, 7], 'Câu chuyển tới đánh số sau số lớn nhất của phần đích');
select is(tests.qcount('lab'), 5, 'question_count không đổi khi chuyển phần');
select throws_ok(format($$ select public.move_questions(array[%L]::uuid[], %L) $$, tests.id('q3'), tests.sec('pub', 's1')),
  '22023', 'invalid_ids', 'move_questions: phần đích thuộc quiz khác');

select throws_ok(format($$ select public.reorder_questions(%L, array[%L]::uuid[]) $$, tests.id('sec_v'), tests.id('q3')),
  '22023', 'invalid_ids', 'reorder_questions cần đủ mọi câu của phần');
select throws_ok(format($$ select public.reorder_questions(%L, array[%L, %L, %L]::uuid[]) $$,
                        tests.id('sec_v'), tests.id('q4'), tests.id('q3'), tests.id('q5')),
  '22023', 'invalid_ids', 'reorder_questions từ chối câu của phần khác');
select throws_ok(format($$ select public.reorder_questions(%L, null) $$, tests.id('sec_v')),
  '22023', 'invalid_ids', 'reorder_questions: p_ids null bị từ chối');
select lives_ok(format($$ select public.reorder_questions(%L, array[%L, %L]::uuid[]) $$,
                       tests.id('sec_v'), tests.id('q4'), tests.id('q3')), 'reorder_questions đủ bộ');
select results_eq(format('select id from public.questions where section_id = %L order by sort_order', tests.id('sec_v')),
  array[tests.id('q4'), tests.id('q3')], 'Thứ tự câu mới được lưu');

select throws_ok(format($$ select public.reorder_sections(%L, array[%L]::uuid[]) $$, tests.quiz('lab'), tests.id('sec_v')),
  '22023', 'invalid_ids', 'reorder_sections cần đủ mọi phần');
select throws_ok(format($$ select public.reorder_sections(%L, array[%L, %L, %L, %L]::uuid[]) $$, tests.quiz('lab'),
                        tests.id('sec_db2'), tests.id('sec_db'), tests.id('sec_v'), tests.sec('pub', 's1')),
  '22023', 'invalid_ids', 'reorder_sections từ chối phần của quiz khác');
select throws_ok(format($$ select public.reorder_sections(%L, null) $$, tests.quiz('lab')),
  '22023', 'invalid_ids', 'reorder_sections: p_ids null bị từ chối');
select lives_ok(format($$ select public.reorder_sections(%L, array[%L, %L, %L]::uuid[]) $$, tests.quiz('lab'),
                       tests.id('sec_db2'), tests.id('sec_db'), tests.id('sec_v')), 'reorder_sections đủ bộ');
select results_eq(format('select key from public.quiz_sections where quiz_id = %L order by sort_order', tests.quiz('lab')),
  array['phan-dac-biet-2', 'phan-dac-biet', 'v'], 'Thứ tự phần mới được lưu');

select is((select jsonb_agg(e -> 'id' order by o)
           from jsonb_array_elements(tests.try_json(format('select public.get_quiz(%L)', tests.quiz('lab'))) -> 'questions')
                with ordinality as t(e, o)),
  jsonb_build_array(tests.id('q5'), tests.id('q1'), tests.id('q2'), tests.id('q4'), tests.id('q3')),
  'get_quiz sắp câu theo phần rồi theo sort_order');
select is((select array_agg(k order by k collate "C")
           from jsonb_object_keys(tests.try_json(format('select public.get_quiz(%L)', tests.quiz('lab')))) as k),
  array['item_id', 'language', 'question_count', 'questions', 'sections', 'settings', 'updated_at'],
  'get_quiz: đủ khoá QuizData');
select is((select array_agg(k order by k collate "C")
           from jsonb_object_keys(tests.try_json(format('select public.get_quiz(%L)', tests.quiz('lab'))) #> '{questions,0}') as k),
  array['answer', 'difficulty', 'explanation_md', 'flags', 'id', 'lock_options', 'number', 'options', 'section_id',
        'sort_order', 'source_ref', 'stem_md', 'tags', 'type'],
  'get_quiz: đủ khoá QuizQuestion');
select is((select array_agg(k order by k collate "C")
           from jsonb_object_keys(tests.try_json(format('select public.get_quiz(%L)', tests.quiz('lab'))) #> '{sections,0}') as k),
  array['description', 'id', 'key', 'sort_order', 'title'], 'get_quiz: đủ khoá QuizSection');

select is(public.delete_questions(array[tests.id('q3'), gen_random_uuid()]), 1,
  'delete_questions bỏ qua id không có, trả số câu đã xoá');
select is(tests.qcount('lab'), 4, 'question_count sau khi xoá câu');
select throws_ok(format($$ select public.delete_questions(array[%L, %L]::uuid[]) $$, tests.id('q4'), tests.qid('pub', 's1', 1)),
  '22023', 'invalid_ids', 'delete_questions: các câu phải cùng một quiz');
select lives_ok(format($$ select public.delete_section(%L) $$, tests.id('sec_db')), 'delete_section');
select is((select count(*)::int from public.questions where id in (tests.id('q5'), tests.id('q1'), tests.id('q2'))), 0,
  'Xoá phần xoá luôn câu của phần');
select is(tests.qcount('lab'), 1, 'question_count sau khi xoá phần');

-- Cài đặt quiz.
select is(tests.try_json(format($$ select public.save_quiz_settings(%L, '{"modes":["exam"],"defaultTimeMin":45}') $$,
                                tests.quiz('lab'))),
  '{"modes":["exam"],"defaultTimeMin":45,"defaultCount":null,"showExplanationInExam":false}'::jsonb,
  'save_quiz_settings trả cài đặt đầy đủ');
select is(tests.try_json(format($$ select public.save_quiz_settings(%L, '{"defaultCount":40,"showExplanationInExam":true}') $$,
                                tests.quiz('lab'))),
  '{"modes":["exam"],"defaultTimeMin":45,"defaultCount":40,"showExplanationInExam":true}'::jsonb,
  'save_quiz_settings gộp với cài đặt cũ');
select is(tests.try_json(format('select public.get_quiz(%L)', tests.quiz('lab'))) -> 'settings',
  '{"modes":["exam"],"defaultTimeMin":45,"defaultCount":40,"showExplanationInExam":true}'::jsonb,
  'get_quiz trả cài đặt đã lưu');
select throws_ok(format($$ select public.save_quiz_settings(%L, %L::jsonb) $$, tests.quiz('lab'), s.v),
  'P0001', 'invalid_settings', 'Cài đặt sai: ' || s.v)
from (values ('{"modes":[]}'), ('{"modes":["exam","exam"]}'), ('{"modes":["quiz"]}'), ('{"modes":"exam"}'),
             ('{"defaultTimeMin":0}'), ('{"defaultTimeMin":601}'), ('{"defaultTimeMin":"30"}'),
             ('{"defaultTimeMin":1.5}'), ('{"defaultCount":2001}'), ('{"showExplanationInExam":"yes"}'),
             ('{"foo":1}'), ('[]')) as s(v);
select throws_ok(format($$ update public.quizzes set settings = '{"modes":[]}' where item_id = %L $$, tests.quiz('lab')),
  'P0001', 'invalid_settings', 'Update thẳng settings cũng bị kiểm');
select is(tests.affected(format($$ update public.quizzes set language = 'en' where item_id = %L $$, tests.quiz('lab'))), 1,
  'Admin sửa thẳng được language');
reset role;

-- import_quiz (admin, quiz 'imp') -------------------------------------------------------

select tests.login('admin');
select is(tests.import('imp', tests.payload(tests.isec('p1', jsonb_build_array(tests.iq(1), tests.iq(null))),
                                            tests.isec('p2', jsonb_build_array(tests.iq(5)))), 'append'),
  '{"inserted":3,"updated":0,"deleted":0,"sections_created":2}'::jsonb, 'append: thêm 3 câu, tạo 2 phần');
select results_eq(format('select number from public.questions where section_id = %L order by sort_order', tests.sec('imp', 'p1')),
  array[1, 2], 'append: câu không số được đánh số tiếp');
select is((select source ->> 'format' from public.quizzes where item_id = tests.quiz('imp')), 'svqf', 'Ghi nguồn nhập');
select throws_ok(format('select public.import_quiz(%L, %L::jsonb, %L)', tests.quiz('imp'),
                        tests.payload(tests.isec('p1', jsonb_build_array(tests.iq(1), tests.iq(null)))), 'append'),
  'P0001', 'number_conflict', 'append: dán lại cùng lô thì báo trùng số');
select is(tests.qcount('imp'), 3, 'Trùng số thì không thêm câu nào');
select throws_ok(format('select public.import_quiz(%L, %L::jsonb, %L)', tests.quiz('imp'),
                        tests.payload(tests.isec('p9', jsonb_build_array(tests.iq(7), tests.iq(7)))), 'append'),
  'P0001', 'number_conflict', 'Trùng số trong cùng lô');
select is(tests.import('imp', tests.payload(tests.isec('p1', jsonb_build_array(tests.iq(null), tests.iq(null)), 'Tên khác')),
                       'append'),
  '{"inserted":2,"updated":0,"deleted":0,"sections_created":0}'::jsonb, 'append vào phần có sẵn');
select results_eq(format('select number from public.questions where section_id = %L order by sort_order', tests.sec('imp', 'p1')),
  array[1, 2, 3, 4], 'append: nối tiếp số và thứ tự');
select is((select title from public.quiz_sections where id = tests.sec('imp', 'p1')), 'Phần p1',
  'append không đổi tiêu đề phần có sẵn');
select throws_ok(format('select public.import_quiz(%L, %L::jsonb, %L)', tests.quiz('imp'),
                        tests.payload(tests.isec('p2', jsonb_build_array(tests.iq(8), tests.iq(9) || '{"answer":"z"}')))
                        , 'append'),
  'P0001', 'invalid_question', 'Một câu sai thì báo invalid_question');
select is(tests.qcount('imp'), 5, 'Một câu sai thì huỷ cả lần nhập');
select throws_ok(format('select public.import_quiz(%L, %L::jsonb, %L)', tests.quiz('imp'),
                        tests.payload(tests.isec('p1', jsonb_build_array(tests.iq(null)))), 'merge'),
  '22023', 'invalid_input', 'Chế độ nhập lạ');
select throws_ok(format('select public.import_quiz(%L, %L::jsonb, %L)', tests.quiz('imp'),
                        tests.payload(tests.isec('p1', jsonb_build_array(tests.iq(null))),
                                      tests.isec('p1', jsonb_build_array(tests.iq(null)))), 'append'),
  '22023', 'invalid_input', 'Lô có hai phần trùng khoá');
select throws_ok(format('select public.import_quiz(%L, %L::jsonb, %L)', tests.quiz('imp'),
                        tests.payload(tests.isec('P 1', jsonb_build_array(tests.iq(null)))), 'append'),
  '22023', 'invalid_input', 'Khoá phần sai dạng trong lô');
select throws_ok(format('select public.import_quiz(%L, %L::jsonb, %L)', tests.quiz('imp'),
                        tests.payload(tests.isec('p1', jsonb_build_array(tests.iq(null) || '{"number":1.5}'))), 'append'),
  '22023', 'invalid_input', 'Số câu không nguyên');

insert into tests.ids values ('imp_p1_1', tests.qid('imp', 'p1', 1)), ('imp_p2_5', tests.qid('imp', 'p2', 5));
select is(tests.import('imp', tests.payload(tests.isec('p1', jsonb_build_array(tests.iq(1, 'Câu 1 sửa'), tests.iq(7)),
                                                       'Phần 1 mới')), 'replace_section'),
  '{"inserted":1,"updated":1,"deleted":3,"sections_created":0}'::jsonb, 'replace_section: sửa 1, thêm 1, xoá 3');
select is(tests.qid('imp', 'p1', 1), tests.id('imp_p1_1'), 'replace_section: câu trùng số giữ nguyên id');
select is((select stem_md from public.questions where id = tests.id('imp_p1_1')), 'Câu 1 sửa',
  'replace_section: nội dung câu được thay');
select results_eq(format('select number from public.questions where section_id = %L order by sort_order', tests.sec('imp', 'p1')),
  array[1, 7], 'replace_section: phần chỉ còn câu trong lô, theo thứ tự lô');
select is((select title from public.quiz_sections where id = tests.sec('imp', 'p1')), 'Phần 1 mới',
  'replace_section: cập nhật tiêu đề phần');
select is(tests.qid('imp', 'p2', 5), tests.id('imp_p2_5'), 'replace_section: phần không có trong lô giữ nguyên');
select is(tests.qcount('imp'), 3, 'question_count sau replace_section');

select is(tests.import('imp', tests.payload(tests.isec('p2', jsonb_build_array(tests.iq(5, 'Câu 5 sửa'), tests.iq(6))),
                                            tests.isec('p3', jsonb_build_array(tests.iq(null))))
                              || '{"language":"en"}', 'replace_all'),
  '{"inserted":2,"updated":1,"deleted":2,"sections_created":1}'::jsonb, 'replace_all: sửa 1, thêm 2, xoá 2, tạo 1 phần');
select results_eq(format('select key from public.quiz_sections where quiz_id = %L order by sort_order', tests.quiz('imp')),
  array['p2', 'p3'], 'replace_all: xoá phần không có trong lô, thứ tự phần theo lô');
select is(tests.qid('imp', 'p2', 5), tests.id('imp_p2_5'), 'replace_all: giữ id theo (phần, số câu)');
select is((select stem_md from public.questions where id = tests.id('imp_p2_5')), 'Câu 5 sửa', 'replace_all: nội dung được thay');
select is(tests.qcount('imp'), 3, 'question_count sau replace_all');
select is((select language from public.quizzes where item_id = tests.quiz('imp')), 'en', 'Ngôn ngữ lấy theo lô');

-- Giới hạn.
select throws_ok(format('select public.import_quiz(%L, %L::jsonb, %L)', tests.quiz('big'),
                        tests.payload(tests.isec('a', (select jsonb_agg(tests.iq(g)) from generate_series(1, 2001) g))),
                        'append'),
  'P0001', 'too_large', 'Quá 2000 câu một lần nhập');
select throws_ok(format('select public.import_quiz(%L, %L::jsonb, %L)', tests.quiz('big'),
                        jsonb_build_object('title', null, 'language', 'vi', 'sections',
                          (select jsonb_agg(tests.isec('s' || g, jsonb_build_array(tests.iq(1)))) from generate_series(1, 51) g)),
                        'append'),
  'P0001', 'too_large', 'Quá 50 phần một lần nhập');
select is(tests.import('big', tests.payload(
            tests.isec('a', (select jsonb_agg(tests.iq(g)) from generate_series(1, 1000) g)),
            tests.isec('b', (select jsonb_agg(tests.iq(null)) from generate_series(1, 1000) g))), 'replace_all') -> 'inserted',
  '2000'::jsonb, 'Nhập đúng 2000 câu một lần');
select is(tests.qcount('big'), 2000, 'question_count = 2000 sau khi nhập');
select is((select max(number) from public.questions where section_id = tests.sec('big', 'b')), 1000,
  'Câu không số đánh 1…1000');
reset role;

-- export_quiz (SVQF v1) -----------------------------------------------------------------

select tests.login('admin');
select is(tests.import('exp', '{"title": null, "language": "vi", "sections": [{"key": "e1", "title": "Phần E",
  "description": "Mô tả", "questions": [
  {"number": 1, "type": "single", "stem_md": "Một", "options": [{"id": "b", "md": "B"}, {"id": "a", "md": "A"}],
   "answer": "a", "explanation_md": "Vì vậy", "lock_options": true, "tags": ["t"], "difficulty": 2,
   "source_ref": "tr. 3", "flags": ["ai_unsure"]},
  {"number": 2, "type": "multiple", "stem_md": "Hai",
   "options": [{"id": "a", "md": "A"}, {"id": "b", "md": "B"}, {"id": "c", "md": "C"}], "answer": ["c", "a"],
   "explanation_md": null, "lock_options": false, "tags": [], "difficulty": null, "source_ref": null, "flags": []},
  {"number": 3, "type": "true_false", "stem_md": "Ba", "options": [{"id": "a", "md": "Đúng"}, {"id": "b", "md": "Sai"}],
   "answer": "a", "explanation_md": null, "lock_options": false, "tags": [], "difficulty": null, "source_ref": null,
   "flags": []},
  {"number": 4, "type": "true_false", "stem_md": "Bốn", "options": [{"id": "a", "md": "Đúng"}, {"id": "b", "md": "Sai"}],
   "answer": "b", "explanation_md": null, "lock_options": false, "tags": [], "difficulty": null, "source_ref": null,
   "flags": []},
  {"number": 5, "type": "short_text", "stem_md": "Năm", "options": [], "answer": ["x", "y"],
   "explanation_md": null, "lock_options": false, "tags": [], "difficulty": null, "source_ref": null, "flags": []}
  ]}]}'::jsonb, 'replace_all'),
  '{"inserted":5,"updated":0,"deleted":0,"sections_created":1}'::jsonb, 'Dữ liệu cho export');
reset role;

select tests.login('member');
select is(tests.try_json(format('select public.export_quiz(%L)', tests.quiz('exp'))),
  '{"error":"forbidden","detail":""}'::jsonb, 'export: người không sửa được → forbidden (026)');
reset role;

select tests.login('admin');
select is(tests.try_json(format('select public.export_quiz(%L)', tests.quiz('exp'))) - 'sections',
  '{"format":"studyvault.quiz","version":1,"title":"Quiz exp","language":"vi"}'::jsonb, 'export: trường gốc');
select is((tests.try_json(format('select public.export_quiz(%L)', tests.quiz('exp'))) #> '{sections,0}') - 'questions',
  '{"key":"e1","title":"Phần E","description":"Mô tả"}'::jsonb, 'export: phần');
select is(tests.try_json(format('select public.export_quiz(%L)', tests.quiz('exp'))) #> '{sections,0,questions,0}',
  '{"n":1,"type":"single","stem":"Một","options":["B","A"],"answer":"B","explanation":"Vì vậy","lockOptions":true,
    "tags":["t"],"difficulty":2,"source":"tr. 3"}'::jsonb,
  'export single: chữ cái theo vị trí phương án, không có flags');
select is(tests.try_json(format('select public.export_quiz(%L)', tests.quiz('exp'))) #> '{sections,0,questions,1}',
  '{"n":2,"type":"multiple","stem":"Hai","options":["A","B","C"],"answer":["A","C"]}'::jsonb,
  'export multiple: mảng chữ cái, bỏ trường null');
select is(tests.try_json(format('select public.export_quiz(%L)', tests.quiz('exp'))) #> '{sections,0,questions,2}',
  '{"n":3,"type":"true_false","stem":"Ba","answer":true}'::jsonb, 'export true_false a → true, không có options');
select is(tests.try_json(format('select public.export_quiz(%L)', tests.quiz('exp'))) #> '{sections,0,questions,3,answer}',
  'false'::jsonb, 'export true_false b → false');
select is(tests.try_json(format('select public.export_quiz(%L)', tests.quiz('exp'))) #> '{sections,0,questions,4}',
  '{"n":5,"type":"short_text","stem":"Năm","answer":["x","y"]}'::jsonb, 'export short_text');
reset role;

-- Xoá mục quiz: cascade ------------------------------------------------------------------

select tests.login('admin');
-- 022_lockdown: không xoá thẳng bảng items; vào thùng rác rồi xoá vĩnh viễn (015).
select lives_ok(format('select public.trash_item(%L)', tests.quiz('exp')), 'Mục quiz vào thùng rác');
select lives_ok(format('select public.purge_item(%L)', tests.quiz('exp')), 'Xoá mục quiz');
reset role;
select is((select count(*)::int from public.quizzes where item_id = tests.quiz('exp'))
          + (select count(*)::int from public.quiz_sections where quiz_id = tests.quiz('exp'))
          + (select count(*)::int from public.questions where quiz_id = tests.quiz('exp')), 0,
  'Xoá mục xoá luôn quizzes, phần, câu');

-- Tổng kết ---------------------------------------------------------------------------------

select is_empty($$ select q.item_id from public.quizzes q
                   where q.question_count <> (select count(*) from public.questions x where x.quiz_id = q.item_id) $$,
  'question_count khớp số câu thật ở mọi quiz');
select is_empty('select step, err from tests.errors', 'Không bước chuẩn bị nào lỗi');

select * from finish();
rollback;

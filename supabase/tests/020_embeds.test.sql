-- P6-16: câu hỏi nhúng trong bài học (020_embeds, D-46). get_embedded_questions chỉ trả câu của quiz
-- cùng không gian với bài học, quiz phải xem được và không nằm trong thùng rác; bài học không xem
-- được → not_found; quá 50 tham chiếu / sai dạng → invalid_input. Từ 026 (batch E bước 2) không bao
-- giờ trả đáp án / lời giải (answer / explanation_md null với mọi người; chấm bằng check_embedded_answers).
-- Đặc tả: docs/project/baseline/07-content-formats.md §2.7; 12-decisions.md D-46.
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
  ('member', tests.new_user('em-member@test.local')),
  ('owner', tests.new_user('em-owner@test.local'));
update public.profiles set role = 'editor' where email = 'em-owner@test.local';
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

create function tests.err(p_sql text) returns text language plpgsql as $$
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

create function tests.state(p_sql text) returns text language plpgsql as $$
begin
  execute p_sql;
  return 'ok';
exception when others then
  return sqlstate;
end;
$$;

create table tests.id (name text primary key, id uuid not null default gen_random_uuid());
insert into tests.id (name)
select unnest(array['A', 'B', 'P', 'la', 'ld', 'lp', 'qa', 'qd', 'qt', 'qb', 'sa1', 'sa2', 'sd',
                    'st', 'sb', 'xa1', 'xa2', 'xa3', 'xd', 'xt', 'xb']);
grant select on tests.id to anon, authenticated;

create function tests.id(p_name text) returns uuid language sql stable as $$
  select id from tests.id where name = p_name;
$$;

-- Gọi get_embedded_questions(bài học, refs) với vai trò hiện tại.
create function tests.embed(p_lesson text, p_refs jsonb) returns jsonb language sql as $$
  select public.get_embedded_questions(tests.id(p_lesson), p_refs);
$$;

grant execute on all functions in schema tests to anon, authenticated;

-- Dữ liệu ----------------------------------------------------------------------------------
-- A: công khai, đã xuất bản (bài học la + ld nháp; quiz qa, qd nháp, qt trong thùng rác).
-- B: công khai, quiz qb (slug khác) và quiz cùng slug 'qa' → không bao giờ lấy được từ bài của A.
-- P: hạn chế (restricted, không ai được mời) có bài học lp: khách và thành viên đều bị khoá.

insert into public.spaces (id, slug, title, visibility, status, owner_id) values
  (tests.id('A'), 'em-a', 'Không gian A', 'public', 'published', tests.uid('owner')),
  (tests.id('B'), 'em-b', 'Không gian B', 'public', 'published', tests.uid('owner')),
  (tests.id('P'), 'em-p', 'Không gian P', 'restricted', 'published', tests.uid('owner'));

insert into public.items (id, space_id, type, slug, title, status, sort_order, deleted_at) values
  (tests.id('la'), tests.id('A'), 'lesson', 'bai-a', 'Bài A', 'published', 10, null),
  (tests.id('ld'), tests.id('A'), 'lesson', 'bai-nhap', 'Bài nháp', 'draft', 20, null),
  (tests.id('qa'), tests.id('A'), 'quiz', 'qa', 'Quiz A', 'published', 30, null),
  (tests.id('qd'), tests.id('A'), 'quiz', 'quiz-nhap', 'Quiz nháp', 'draft', 40, null),
  (tests.id('qt'), tests.id('A'), 'quiz', 'quiz-rac', 'Quiz thùng rác', 'published', 50, now()),
  (tests.id('qb'), tests.id('B'), 'quiz', 'qa', 'Quiz B cùng slug', 'published', 10, null),
  (tests.id('lp'), tests.id('P'), 'lesson', 'bai-p', 'Bài P', 'published', 10, null);

insert into public.quiz_sections (id, quiz_id, key, title, sort_order) values
  (tests.id('sa1'), tests.id('qa'), 'p1', 'Phần 1', 10),
  (tests.id('sa2'), tests.id('qa'), 'p2', 'Phần 2', 20),
  (tests.id('sd'), tests.id('qd'), 'p1', 'Phần nháp', 10),
  (tests.id('st'), tests.id('qt'), 'p1', 'Phần rác', 10),
  (tests.id('sb'), tests.id('qb'), 'p1', 'Phần B', 10);

insert into public.questions (id, section_id, number, type, stem_md, options, answer,
                              explanation_md, lock_options, sort_order, flags)
values
  (tests.id('xa1'), tests.id('sa1'), 12, 'single', 'Câu 12 của A',
   '[{"id":"a","md":"Một"},{"id":"b","md":"Hai"}]', '"b"', 'Vì **hai**.', true, 10, '{answer_guess}'),
  (tests.id('xa2'), tests.id('sa1'), 13, 'short_text', 'Thủ đô của Việt Nam?', '[]',
   '["Hà Nội","Ha Noi"]', null, false, 20, '{}'),
  (tests.id('xa3'), tests.id('sa2'), 1, 'multiple', 'Chọn số chẵn',
   '[{"id":"a","md":"2"},{"id":"b","md":"3"},{"id":"c","md":"4"}]', '["a","c"]', null, false, 10,
   '{}'),
  (tests.id('xd'), tests.id('sd'), 1, 'true_false', 'Câu nháp',
   '[{"id":"a","md":"Đúng"},{"id":"b","md":"Sai"}]', '"a"', null, false, 10, '{}'),
  (tests.id('xt'), tests.id('st'), 1, 'single', 'Câu rác',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"', null, false, 10, '{}'),
  (tests.id('xb'), tests.id('sb'), 12, 'single', 'Câu 12 của B',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"', null, false, 10, '{}');

-- Cấu trúc ---------------------------------------------------------------------------------

select has_function('public', 'get_embedded_questions', array['uuid', 'jsonb'],
  'Có get_embedded_questions(uuid, jsonb)');
select ok((select prosecdef from pg_proc where oid = 'public.get_embedded_questions(uuid, jsonb)'::regprocedure),
  'get_embedded_questions là security definer');
select ok((select 'search_path=""' = any (proconfig) from pg_proc
           where oid = 'public.get_embedded_questions(uuid, jsonb)'::regprocedure),
  'get_embedded_questions đặt search_path = ''''');
select is((select provolatile::text from pg_proc
           where oid = 'public.get_embedded_questions(uuid, jsonb)'::regprocedure), 's',
  'get_embedded_questions là stable');
select ok(has_function_privilege('anon', 'public.get_embedded_questions(uuid, jsonb)', 'execute'),
  'Khách gọi được get_embedded_questions (bài công khai)');
select ok(has_function_privilege('authenticated', 'public.get_embedded_questions(uuid, jsonb)', 'execute'),
  'Tài khoản gọi được get_embedded_questions');
select ok(not has_function_privilege('public', 'public.get_embedded_questions(uuid, jsonb)', 'execute'),
  'PUBLIC không có quyền mặc định');
select ok(exists (select 1 from public.app_migrations where id = '020_embeds'), '020_embeds đã ghi sổ');

-- Khách trên bài công khai: đủ trường, đúng thứ tự, kèm đáp án ---------------------------------

select tests.login('visitor');

select is(jsonb_array_length(tests.embed('la', '[
    {"item":"qa","section":"p1","number":13},
    {"item":"qa","section":"p1","number":12},
    {"item":"qa","section":"p2","number":1}]')), 3, 'Ba tham chiếu → ba phần tử');
select is(tests.embed('la', '[{"item":"qa","section":"p1","number":13},
                              {"item":"qa","section":"p1","number":12}]') -> 0 -> 'id',
  to_jsonb(tests.id('xa2')), 'Giữ đúng thứ tự p_refs (câu 13 trước câu 12)');
select is(tests.embed('la', '[{"item":"qa","section":"p1","number":12}]') -> 0,
  jsonb_build_object(
    'ref', '{"item":"qa","section":"p1","number":12}'::jsonb,
    'id', tests.id('xa1'),
    'type', 'single',
    'stem_md', 'Câu 12 của A',
    'options', '[{"id":"a","md":"Một"},{"id":"b","md":"Hai"}]'::jsonb,
    'lock_options', true,
    'answer', null,
    'explanation_md', null,
    'section_title', 'Phần 1',
    'number', 12,
    'checkable', true,
    'learner_hidden', false,
    'assets', '[]'::jsonb),
  'Câu tìm thấy: đủ trường, đáp án + giải thích null (026), checkable / learner_hidden / assets (023), không có flags');
select is(tests.embed('la', '[{"item":"qa","section":"p1","number":13}]') -> 0 -> 'answer',
  'null'::jsonb, 'short_text: cũng không có đáp án (026)');
select is(tests.embed('la', '[{"item":"qa","section":"p1","number":13}]') -> 0 -> 'type',
  '"short_text"'::jsonb, 'short_text: vẫn trả kiểu câu');
select is(tests.embed('la', '[{"item":" QA ","section":"P1","number":12}]') -> 0 -> 'ref',
  '{"item":"qa","section":"p1","number":12}'::jsonb, 'Slug / khoá phần được chuẩn hoá (chữ thường, bỏ khoảng trắng)');
select is(tests.embed('la', '[]'), '[]'::jsonb, 'Mảng rỗng → mảng rỗng');

-- missing: câu không có, phần không có, quiz không có, quiz ở không gian khác, mục không phải quiz
select is(tests.embed('la', '[{"item":"qa","section":"p1","number":99}]') -> 0,
  '{"ref":{"item":"qa","section":"p1","number":99},"missing":true}'::jsonb, 'Số câu không có → missing');
select is(tests.embed('la', '[{"item":"qa","section":"zz","number":12}]') -> 0 -> 'missing',
  'true'::jsonb, 'Phần không có → missing');
select is(tests.embed('la', '[{"item":"khong-co","section":"p1","number":12}]') -> 0 -> 'missing',
  'true'::jsonb, 'Quiz không có → missing');
select is(tests.embed('la', '[{"item":"bai-a","section":"p1","number":1}]') -> 0 -> 'missing',
  'true'::jsonb, 'Slug của mục không phải quiz → missing');
select is(tests.embed('la', '[{"item":"qa","section":"p1","number":12}]') -> 0 -> 'stem_md',
  '"Câu 12 của A"'::jsonb, 'Slug trùng ở không gian khác: chỉ lấy quiz cùng không gian với bài học');
select is(tests.embed('la', '[{"item":"qb","section":"p1","number":12}]') -> 0 -> 'missing',
  'true'::jsonb, 'Không gian khác: ref chéo không gian → missing');

-- Quiz nháp / thùng rác
select is(tests.embed('la', '[{"item":"quiz-nhap","section":"p1","number":1}]') -> 0 -> 'missing',
  'true'::jsonb, 'Quiz nháp → missing với khách');
select is(tests.embed('la', '[{"item":"quiz-rac","section":"p1","number":1}]') -> 0 -> 'missing',
  'true'::jsonb, 'Quiz trong thùng rác → missing với khách');

-- Bài học không xem được → not_found
select is(tests.err(format('select public.get_embedded_questions(%L, %L::jsonb)', tests.id('lp'),
    '[{"item":"qa","section":"p1","number":12}]')), 'not_found',
  'Bài học ở không gian bị khoá (restricted) → not_found');
select is(tests.err(format('select public.get_embedded_questions(%L, %L::jsonb)', tests.id('ld'),
    '[]')), 'not_found', 'Bài học nháp → not_found với khách');
select is(tests.err(format('select public.get_embedded_questions(%L, %L::jsonb)', tests.id('qa'),
    '[]')), 'not_found', 'Id của quiz (không phải bài học) → not_found');
select is(tests.err(format('select public.get_embedded_questions(%L, %L::jsonb)', gen_random_uuid(),
    '[]')), 'not_found', 'Id lạ → not_found');
select is(tests.err('select public.get_embedded_questions(null, ''[]''::jsonb)'), 'not_found',
  'Id null → not_found');

-- invalid_input
select is(tests.err(format('select public.get_embedded_questions(%L, %L::jsonb)', tests.id('la'),
    (select jsonb_agg(jsonb_build_object('item', 'qa', 'section', 'p1', 'number', g))
     from generate_series(1, 51) g))), 'invalid_input:too_many_refs', '51 tham chiếu → invalid_input');
select is(jsonb_array_length(public.get_embedded_questions(tests.id('la'),
    (select jsonb_agg(jsonb_build_object('item', 'qa', 'section', 'p1', 'number', g))
     from generate_series(1, 50) g))), 50, '50 tham chiếu: được');
select is(tests.state(format('select public.get_embedded_questions(%L, %L::jsonb)', tests.id('la'),
    (select jsonb_agg(jsonb_build_object('item', 'qa', 'section', 'p1', 'number', g))
     from generate_series(1, 51) g))), '22023', 'invalid_input có SQLSTATE 22023');
select is(tests.err(format('select public.get_embedded_questions(%L, %L::jsonb)', tests.id('la'),
    '{"item":"qa"}')), 'invalid_input:refs', 'p_refs không phải mảng → invalid_input');
select is(tests.err(format('select public.get_embedded_questions(%L, null)', tests.id('la'))),
  'invalid_input:refs', 'p_refs null → invalid_input');
select is(tests.err(format('select public.get_embedded_questions(%L, %L::jsonb)', tests.id('la'),
    '[{"item":"qa","section":"p1","number":"12"}]')), 'invalid_input:ref', 'number là chuỗi → invalid_input');
select is(tests.err(format('select public.get_embedded_questions(%L, %L::jsonb)', tests.id('la'),
    '[{"item":"qa","section":"p1","number":1.5}]')), 'invalid_input:ref', 'number không nguyên → invalid_input');
select is(tests.err(format('select public.get_embedded_questions(%L, %L::jsonb)', tests.id('la'),
    '[{"item":"qa","number":1}]')), 'invalid_input:ref', 'Thiếu section → invalid_input');
select is(tests.err(format('select public.get_embedded_questions(%L, %L::jsonb)', tests.id('la'),
    '["qa/p1/1"]')), 'invalid_input:ref', 'Phần tử không phải object → invalid_input');
-- Kiểm tham chiếu trước, nhưng sau quyền: bài học khoá không lộ lỗi dạng refs.
select is(tests.err(format('select public.get_embedded_questions(%L, %L::jsonb)', tests.id('lp'),
    '"x"')), 'not_found', 'Bài học khoá: not_found trước invalid_input');
reset role;

-- Thành viên: giống khách với quiz nháp ----------------------------------------------------

select tests.login('member');
select is(tests.embed('la', '[{"item":"quiz-nhap","section":"p1","number":1}]') -> 0 -> 'missing',
  'true'::jsonb, 'Quiz nháp → missing với thành viên (người học)');
select is(tests.err(format('select public.get_embedded_questions(%L, %L::jsonb)', tests.id('lp'),
    '[]')), 'not_found', 'Thành viên không được mời vào không gian restricted → not_found');
reset role;

-- Chủ không gian (biên tập viên): thấy quiz nháp và bài nháp; quiz trong thùng rác vẫn missing ------

select tests.login('owner');
select is(tests.embed('la', '[{"item":"quiz-nhap","section":"p1","number":1}]') -> 0 -> 'id',
  to_jsonb(tests.id('xd')), 'Người sửa được thấy câu của quiz nháp');
select is(tests.embed('ld', '[{"item":"qa","section":"p2","number":1}]') -> 0 -> 'type',
  '"multiple"'::jsonb, 'Người sửa được đọc bài nháp');
select ok(not jsonb_path_exists(tests.embed('ld', '[{"item":"qa","section":"p2","number":1}]'),
            '$[*] ? (@.answer != null || @.explanation_md != null)'),
  'Người sửa được: câu nhúng cũng không kèm đáp án / lời giải (026)');
select is(tests.embed('la', '[{"item":"quiz-rac","section":"p1","number":1}]') -> 0 -> 'missing',
  'true'::jsonb, 'Quiz trong thùng rác → missing cả với người sửa được');
select is(tests.embed('lp', '[{"item":"qa","section":"p1","number":12}]') -> 0 -> 'missing',
  'true'::jsonb, 'Bài của P tham chiếu slug qa: P không có quiz qa → missing (không lấy của A / B)');
select ok(not (tests.embed('la', '[{"item":"qa","section":"p1","number":12}]') -> 0 ? 'flags'),
  'Không trả flags kể cả cho người sửa được');
reset role;

-- Thêm danh tính và kiểu không gian (bổ sung sau review W10) ------------------------------------
-- W: mật khẩu (khách phiên ẩn danh cần quyền mở khoá còn hạn, đúng password_version);
-- M: members; D: không gian nháp; lt: bài trong thùng rác của A.
-- coed: biên tập viên đồng soạn của A (space_members editor); demoted: còn dòng space_members
-- nhưng vai trò hồ sơ đã hạ xuống member; disabled: biên tập viên bị khoá; other_ed: biên tập viên
-- không thuộc A.

insert into tests.who values
  ('guest', gen_random_uuid()),
  ('coed', tests.new_user('em-coed@test.local')),
  ('demoted', tests.new_user('em-dem@test.local')),
  ('disabled', tests.new_user('em-dis@test.local')),
  ('other_ed', tests.new_user('em-oe@test.local'));
insert into auth.users (id, instance_id, aud, role, is_anonymous, created_at, updated_at,
                        raw_app_meta_data, raw_user_meta_data)
values (tests.uid('guest'), '00000000-0000-0000-0000-000000000000', 'authenticated',
        'authenticated', true, now(), now(), '{}', '{}');
update public.profiles set role = 'editor'
  where email in ('em-coed@test.local', 'em-dem@test.local', 'em-dis@test.local', 'em-oe@test.local');
update public.profiles set disabled = true where email = 'em-dis@test.local';

insert into tests.id (name) values ('W'), ('M'), ('D'), ('lw'), ('qw'), ('sw'), ('xw'), ('lm'),
  ('lD'), ('lt');
insert into public.spaces (id, slug, title, visibility, status, owner_id, password_version) values
  (tests.id('W'), 'em-w', 'Không gian W', 'password', 'draft', tests.uid('owner'), 1),
  (tests.id('M'), 'em-m', 'Không gian M', 'members', 'published', tests.uid('owner'), 1),
  (tests.id('D'), 'em-d', 'Không gian D', 'public', 'draft', tests.uid('owner'), 1);
insert into public.space_secrets (space_id, password_hash) values (tests.id('W'), 'x');
update public.spaces set status = 'published' where id = tests.id('W');
insert into public.space_members (space_id, user_id, role) values
  (tests.id('A'), tests.uid('coed'), 'editor'),
  (tests.id('A'), tests.uid('demoted'), 'editor'),
  (tests.id('A'), tests.uid('disabled'), 'editor');
update public.profiles set role = 'member' where email = 'em-dem@test.local';

insert into public.items (id, space_id, type, slug, title, status) values
  (tests.id('lw'), tests.id('W'), 'lesson', 'bai-w', 'Bài W', 'published'),
  (tests.id('qw'), tests.id('W'), 'quiz', 'qw', 'Quiz W', 'published'),
  (tests.id('lm'), tests.id('M'), 'lesson', 'bai-m', 'Bài M', 'published'),
  (tests.id('lD'), tests.id('D'), 'lesson', 'bai-d', 'Bài D', 'published'),
  (tests.id('lt'), tests.id('A'), 'lesson', 'bai-rac', 'Bài thùng rác', 'published');
update public.items set deleted_at = now() where id = tests.id('lt');
insert into public.lessons (item_id, body_md)
  select id, 'x' from public.items
  where id in (tests.id('lw'), tests.id('lm'), tests.id('lD'), tests.id('lt'))
on conflict do nothing;
insert into public.quizzes (item_id) values (tests.id('qw')) on conflict do nothing;
insert into public.quiz_sections (id, quiz_id, key, title) values
  (tests.id('sw'), tests.id('qw'), 'p1', 'Phần W');
insert into public.questions (id, section_id, number, type, stem_md, options, answer) values
  (tests.id('xw'), tests.id('sw'), 1, 'single', 'Câu W',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"');

create function tests.guest_login() returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims', json_build_object('sub', tests.uid('guest'),
    'role', 'authenticated', 'is_anonymous', true)::text, true);
  execute 'set local role authenticated';
end;
$$;
grant execute on function tests.guest_login() to anon, authenticated;

create function tests.locked(p_lesson text) returns text language sql as $$
  select tests.err(format('select public.get_embedded_questions(%L, ''[]'')', tests.id(p_lesson)));
$$;
grant execute on function tests.locked(text) to anon, authenticated;

select tests.login('visitor');
select is(tests.locked('lw'), 'not_found', 'Khách: bài trong không gian mật khẩu → not_found');
select is(tests.locked('lm'), 'not_found', 'Khách: bài trong không gian members → not_found');
select is(tests.locked('lD'), 'not_found', 'Khách: bài trong không gian nháp → not_found');
select is(tests.locked('lt'), 'not_found', 'Khách: bài trong thùng rác → not_found');
reset role;

select tests.guest_login();
select is(tests.locked('lw'), 'not_found', 'Phiên ẩn danh chưa mở khoá → not_found');
select is(tests.locked('lm'), 'not_found', 'Phiên ẩn danh không phải thành viên → not_found (members)');
reset role;
insert into public.space_grants (space_id, user_id, password_version, expires_at)
  values (tests.id('W'), tests.uid('guest'), 1, now() + interval '1 day');
select tests.guest_login();
select is(tests.embed('lw', '[{"item":"qw","section":"p1","number":1}]') -> 0 -> 'id',
  to_jsonb(tests.id('xw')), 'Phiên ẩn danh đã mở khoá: thấy câu');
select is(tests.embed('lw', '[{"item":"qw","section":"p1","number":1}]') -> 0 -> 'answer',
  'null'::jsonb, 'Phiên ẩn danh đã mở khoá: không kèm đáp án (026)');
reset role;
update public.spaces set password_version = 2 where id = tests.id('W');
select tests.guest_login();
select is(tests.locked('lw'), 'not_found', 'Đổi mật khẩu (quyền mở khoá cũ) → not_found');
reset role;

select tests.login('member');
select is(tests.embed('lm', '[]'), '[]'::jsonb, 'Thành viên đọc được bài trong không gian members');
select is(tests.locked('lt'), 'not_found', 'Thành viên: bài trong thùng rác → not_found');
reset role;

select tests.login('coed');
select is(tests.embed('la', '[{"item":"quiz-nhap","section":"p1","number":1}]') -> 0 -> 'id',
  to_jsonb(tests.id('xd')), 'Biên tập viên đồng soạn thấy câu của quiz nháp');
select is(tests.embed('lt', '[]'), '[]'::jsonb,
  'Biên tập viên đồng soạn đọc được bài trong thùng rác (R2)');
reset role;

select tests.login('demoted');
select is(tests.embed('la', '[{"item":"quiz-nhap","section":"p1","number":1}]') -> 0 -> 'missing',
  'true'::jsonb, 'Bị hạ xuống member (còn dòng space_members) → quiz nháp missing');
reset role;

select tests.login('disabled');
select is(tests.embed('la', '[{"item":"quiz-nhap","section":"p1","number":1}]') -> 0 -> 'missing',
  'true'::jsonb, 'Biên tập viên bị khoá → quiz nháp missing');
select is(tests.locked('lm'), 'not_found', 'Tài khoản bị khoá: bài members → not_found');
reset role;

select tests.login('other_ed');
select is(tests.embed('la', '[{"item":"quiz-nhap","section":"p1","number":1}]') -> 0 -> 'missing',
  'true'::jsonb, 'Biên tập viên không gian khác → quiz nháp missing');
select is(tests.locked('ld'), 'not_found', 'Biên tập viên không gian khác: bài nháp → not_found');
reset role;

-- Dữ liệu vào lạ
select tests.login('visitor');
select is(tests.err(format('select public.get_embedded_questions(%L, %L::jsonb)', tests.id('la'),
    '[{"item":"qa","section":"p1","number":-1}]')), 'invalid_input:ref', 'Số câu âm → invalid_input');
select is(tests.embed('la', '[{"item":"qa","section":"p1","number":12,"extra":{"x":1}}]') -> 0 -> 'id',
  to_jsonb(tests.id('xa1')), 'Khoá thừa trong tham chiếu bị bỏ qua');
select is(jsonb_array_length(tests.embed('la',
    '[{"item":"qa","section":"p1","number":12},{"item":"qa","section":"p1","number":12}]')), 2,
  'Tham chiếu trùng → mỗi tham chiếu một phần tử');
reset role;

-- 023: quiz kín (chỉ thi) → missing với người không sửa được; người sửa được vẫn thấy ----------

insert into tests.id (name) values ('qs'), ('ss'), ('xs');
insert into public.items (id, space_id, type, slug, title, status) values
  (tests.id('qs'), tests.id('A'), 'quiz', 'quiz-kin', 'Quiz kín', 'published');
update public.quizzes set settings = '{"modes":["exam"]}' where item_id = tests.id('qs');
insert into public.quiz_sections (id, quiz_id, key, title) values
  (tests.id('ss'), tests.id('qs'), 'p1', 'Phần kín');
insert into public.questions (id, section_id, number, type, stem_md, options, answer, explanation_md)
values (tests.id('xs'), tests.id('ss'), 1, 'single', 'Câu kín',
        '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"b"', 'Lời giải kín');

select tests.login('visitor');
select is(tests.embed('la', '[{"item":"quiz-kin","section":"p1","number":1}]') -> 0,
  '{"ref":{"item":"quiz-kin","section":"p1","number":1},"missing":true}'::jsonb,
  'Khách: tham chiếu vào quiz kín → missing (không lộ đáp án)');
reset role;

select tests.login('member');
select is(tests.embed('la', '[{"item":"quiz-kin","section":"p1","number":1}]') -> 0 -> 'missing',
  'true'::jsonb, 'Thành viên: quiz kín → missing');
select is(tests.embed('la', '[{"item":"qa","section":"p1","number":12}]') -> 0 -> 'checkable',
  'true'::jsonb, 'Quiz cho luyện tập: checkable = true');
reset role;

select tests.login('owner');
select is(tests.embed('la', '[{"item":"quiz-kin","section":"p1","number":1}]') -> 0 -> 'id',
  to_jsonb(tests.id('xs')), 'Người sửa được: thấy câu của quiz kín');
select is(tests.embed('la', '[{"item":"quiz-kin","section":"p1","number":1}]') -> 0 -> 'answer',
  'null'::jsonb, 'Người sửa được: câu quiz kín cũng không kèm đáp án (026)');
select is(tests.embed('la', '[{"item":"quiz-kin","section":"p1","number":1}]') -> 0 -> 'checkable',
  'true'::jsonb, 'Người sửa được: câu quiz kín checkable (bỏ qua điều kiện luyện tập)');
reset role;

update public.quizzes set settings = '{"modes":["exam","practice"]}' where item_id = tests.id('qs');
select tests.login('visitor');
select is(tests.embed('la', '[{"item":"quiz-kin","section":"p1","number":1}]') -> 0 -> 'id',
  to_jsonb(tests.id('xs')), 'Mở lại luyện tập → khách thấy câu');
reset role;

-- 023: ảnh đề + phương án đi kèm câu nhúng (không kèm ảnh lời giải); learner_hidden cho người sửa --

insert into tests.id (name) values ('xi');
insert into public.assets (space_id, item_id, name, storage_path, mime, size_bytes) values
  (tests.id('A'), tests.id('qa'), 'stem-img',
   tests.id('A')::text || '/' || tests.id('qa')::text || '/stem-img.png', 'image/png', 10),
  (tests.id('A'), tests.id('qa'), 'opt-img',
   tests.id('A')::text || '/' || tests.id('qa')::text || '/opt-img.png', 'image/png', 10),
  (tests.id('A'), tests.id('qa'), 'expl-img',
   tests.id('A')::text || '/' || tests.id('qa')::text || '/expl-img.png', 'image/png', 10);
insert into public.questions (id, section_id, number, type, stem_md, options, answer, explanation_md)
values (tests.id('xi'), tests.id('sa1'), 50, 'single', 'Hình: ![](asset:stem-img)',
        '[{"id":"a","md":"![](asset:opt-img)"},{"id":"b","md":"B"}]', '"a"',
        'Xem ![](asset:expl-img)');
update public.quizzes set settings = '{"modes":["exam"]}' where item_id = tests.id('qs');

select tests.login('visitor');
select is((select array_agg(e ->> 'name' order by e ->> 'name')
           from jsonb_array_elements(
             tests.embed('la', '[{"item":"qa","section":"p1","number":50}]') -> 0 -> 'assets') e),
  array['opt-img', 'stem-img'],
  'Khách: câu nhúng kèm ảnh đề + phương án, không kèm ảnh lời giải');
select ok(tests.embed('la', '[{"item":"qa","section":"p1","number":50}]') -> 0 -> 'assets' -> 0
          ? 'storage_path', 'Ảnh có storage_path để ký URL');
select is(tests.embed('la', '[{"item":"qa","section":"p1","number":12}]') -> 0 -> 'learner_hidden',
  'false'::jsonb, 'Quiz cho luyện tập: learner_hidden false');
reset role;

select tests.login('owner');
select is(tests.embed('la', '[{"item":"quiz-kin","section":"p1","number":1}]') -> 0 -> 'learner_hidden',
  'true'::jsonb, 'Người sửa được: câu quiz kín có learner_hidden true');
select is(tests.embed('la', '[{"item":"qd","section":"p1","number":1}]') -> 0 -> 'missing',
  'true'::jsonb, 'Slug không tồn tại vẫn missing với người sửa được');
reset role;

select * from finish();
rollback;

-- P6-04 thùng rác 30 ngày + hàng đợi dọn R2, D-42.
-- Đặc tả: docs/project/baseline/04-access-control.md §9 (R1–R6); 06-data-model.md §12.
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
  ('member', tests.new_user('tr-member@test.local')),
  ('owner', tests.new_user('tr-owner@test.local')),
  ('coeditor', tests.new_user('tr-coeditor@test.local')),
  ('admin', tests.new_user('tr-admin@test.local'));
update public.profiles set role = 'editor'
where email in ('tr-owner@test.local', 'tr-coeditor@test.local');
update public.profiles set role = 'admin' where email = 'tr-admin@test.local';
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

-- 'ok' hoặc "thông báo lỗi[:detail]" (lỗi thì savepoint của khối exception huỷ mọi ghi).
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

-- Số dòng bị ảnh hưởng, hoặc thông báo lỗi.
create function tests.n(p_sql text) returns text language plpgsql as $$
declare
  v int;
begin
  execute p_sql;
  get diagnostics v = row_count;
  return v::text;
exception when others then
  return sqlerrm;
end;
$$;

create function tests.val(p_sql text) returns jsonb language plpgsql as $$
declare
  v jsonb;
begin
  execute p_sql into v;
  return v;
end;
$$;

grant execute on all functions in schema tests to anon, authenticated;

-- Dữ liệu ------------------------------------------------------------------------------
-- A: công khai, xuất bản, chủ = owner, coeditor được mời sửa. Mục: quiz qa (thùng rác ở giữa
--    test), quiz q2 (còn sống), bài học la, link lk, pdf pa (file + ảnh gắn mục).
-- B: công khai, có bìa, pdf pb + ảnh dùng chung (purge_space).
-- C: không gian đưa vào thùng rác (mục cc ở thùng rác trước khi C vào thùng rác).

create table tests.id (name text primary key, id uuid not null default gen_random_uuid());
insert into tests.id (name)
select unnest(array['A', 'B', 'C', 'qa', 'q2', 'la', 'lk', 'pa', 'pb', 'cc', 'cl',
                    'sa', 'xa', 's2', 'x2', 'asset_pa', 'asset_b']);
grant select on tests.id to anon, authenticated;

create function tests.id(p_name text) returns uuid language sql stable as $$
  select id from tests.id where name = p_name;
$$;

insert into public.spaces (id, slug, title, visibility, status, owner_id, cover_path)
values
  (tests.id('A'), 'tr-a', 'Không gian A', 'public', 'published', tests.uid('owner'), null),
  (tests.id('B'), 'tr-b', 'Không gian B', 'public', 'published', tests.uid('owner'),
   'covers/' || tests.id('B') || '/bia.webp'),
  (tests.id('C'), 'tr-c', 'Không gian C', 'public', 'published', tests.uid('owner'), null);
insert into public.space_members (space_id, user_id, role)
values (tests.id('A'), tests.uid('coeditor'), 'editor');

insert into public.items (id, space_id, type, slug, title, status, sort_order) values
  (tests.id('qa'), tests.id('A'), 'quiz', 'qa', 'Quiz A', 'published', 10),
  (tests.id('q2'), tests.id('A'), 'quiz', 'q2', 'Quiz 2', 'published', 20),
  (tests.id('la'), tests.id('A'), 'lesson', 'la', 'Bài A', 'published', 30),
  (tests.id('lk'), tests.id('A'), 'link', 'lk', 'Link A', 'published', 40),
  (tests.id('pa'), tests.id('A'), 'pdf', 'pa', 'PDF A', 'published', 50),
  (tests.id('pb'), tests.id('B'), 'pdf', 'pb', 'PDF B', 'published', 10),
  (tests.id('cc'), tests.id('C'), 'link', 'cc', 'Link C', 'published', 10),
  (tests.id('cl'), tests.id('C'), 'link', 'cl', 'Link C2', 'published', 20);
insert into public.links (item_id, url) values
  (tests.id('lk'), 'https://example.com/a'),
  (tests.id('cc'), 'https://example.com/c'),
  (tests.id('cl'), 'https://example.com/c2');

insert into public.quiz_sections (id, quiz_id, key, title, sort_order) values
  (tests.id('sa'), tests.id('qa'), 's1', 'Phần 1', 10),
  (tests.id('s2'), tests.id('q2'), 's1', 'Phần 1', 10);
insert into public.questions (id, section_id, number, type, stem_md, options, answer, sort_order, flags)
values
  (tests.id('xa'), tests.id('sa'), 1, 'single', 'Câu A',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"', 10, '{answer_guess}'),
  (tests.id('x2'), tests.id('s2'), 1, 'single', 'Câu 2',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"', 10, '{}');

insert into public.item_files (item_id, storage_path, mime, size_bytes) values
  (tests.id('pa'), tests.id('A') || '/' || tests.id('pa') || '/f1-a.pdf', 'application/pdf', 10),
  (tests.id('pb'), tests.id('B') || '/' || tests.id('pb') || '/f1-b.pdf', 'application/pdf', 10);
insert into public.assets (id, space_id, item_id, name, storage_path, mime, size_bytes) values
  (tests.id('asset_pa'), tests.id('A'), tests.id('pa'), 'anh-pa.png',
   tests.id('A') || '/' || tests.id('pa') || '/a1-anh.png', 'image/png', 10),
  (tests.id('asset_b'), tests.id('B'), null, 'anh-b.png',
   tests.id('B') || '/_shared/a1-anh-b.png', 'image/png', 10);

-- Tiến độ của member ở hai quiz của A (my_progress / my_space_progress).
insert into public.question_stats (user_id, question_id, quiz_id, seen, correct)
values (tests.uid('member'), tests.id('xa'), tests.id('qa'), 1, 1),
       (tests.uid('member'), tests.id('x2'), tests.id('q2'), 1, 1);

-- Cấu trúc ---------------------------------------------------------------------------------

select has_column('public', 'spaces', 'deleted_by', 'spaces.deleted_by');
select has_column('public', 'items', 'deleted_by', 'items.deleted_by');
select has_table('public', 'storage_gc_queue', 'Có bảng storage_gc_queue');
select ok((select relrowsecurity from pg_class where oid = 'public.storage_gc_queue'::regclass),
  'storage_gc_queue bật RLS');
select is((select count(*)::int from pg_policies
           where schemaname = 'public' and tablename = 'storage_gc_queue'), 0,
  'storage_gc_queue không có policy nào');
select ok(not has_function_privilege('authenticated', 'public.purge_expired_trash()', 'execute'),
  'purge_expired_trash không cấp cho authenticated');
select ok(not has_function_privilege('authenticated', 'public.trash_purge_item_core(uuid)', 'execute'),
  'trash_purge_item_core không cấp cho authenticated');
select ok(not has_function_privilege('anon', 'public.trash_item(uuid)', 'execute'),
  'trash_item không cấp cho anon');

-- Ai được chuyển vào thùng rác --------------------------------------------------------------

select tests.login('visitor');
select is(tests.err(format('select public.trash_item(%L)', tests.id('lk'))),
  'permission denied for function trash_item', 'Khách không gọi được trash_item');
select is(tests.err('select public.list_trash()'),
  'permission denied for function list_trash', 'Khách không gọi được list_trash');
reset role;

select tests.login('member');
select is(tests.err(format('select public.trash_item(%L)', tests.id('lk'))), 'forbidden',
  'Thành viên không chuyển mục vào thùng rác được');
select is(tests.err(format('select public.trash_space(%L)', tests.id('A'))), 'forbidden',
  'Thành viên không chuyển không gian vào thùng rác được');
select is(tests.err('select public.list_trash()'), 'forbidden', 'Thành viên không xem thùng rác');
select is(tests.err(format('select public.trash_item(%L)', gen_random_uuid())), 'not_found',
  'trash_item id lạ: not_found');
reset role;

select tests.login('coeditor');
select is(tests.err(format('select public.trash_space(%L)', tests.id('A'))), 'forbidden',
  'Biên tập viên cùng sửa không chuyển không gian vào thùng rác được');
select is(tests.err(format('select public.trash_item(%L)', tests.id('pb'))), 'forbidden',
  'Biên tập viên cùng sửa không đụng được mục ở không gian không được mời');
create temp table t_purge on commit drop as
  select public.trash_item(tests.id('lk')) as purge_at;
grant select on t_purge to authenticated;
select ok((select purge_at from t_purge) between now() + interval '30 days' - interval '1 minute'
                                              and now() + interval '30 days' + interval '1 minute',
  'trash_item trả purge_at = deleted_at + 30 ngày');
select is(public.trash_item(tests.id('lk')), (select purge_at from t_purge),
  'trash_item gọi lại: không đổi, cùng purge_at');
reset role;
select is((select deleted_by from public.items where id = tests.id('lk')), tests.uid('coeditor'),
  'deleted_by = người chuyển vào thùng rác');

select tests.login('member');
select is(tests.err(format('select public.purge_item(%L)', tests.id('lk'))), 'not_found',
  'Thành viên không thấy mục trong thùng rác (purge_item: not_found)');
select is(tests.err(format('select public.restore_item(%L)', tests.id('lk'))), 'not_found',
  'Thành viên không khôi phục được (not_found)');
reset role;

-- R1 / R2: đọc mục trong thùng rác ----------------------------------------------------------

select tests.login('owner');
select ok(public.trash_item(tests.id('qa')) is not null, 'Chủ không gian chuyển quiz qa vào thùng rác');
reset role;

select tests.login('member');
select is(tests.err(format('select public.get_quiz(%L)', tests.id('qa'))), 'not_found',
  'R1: get_quiz mục trong thùng rác với thành viên: not_found');
select is((select count(*)::int from public.items where id = tests.id('qa')), 0,
  'R1: thành viên không thấy dòng items');
select is(tests.err(format('select public.submit_attempt(%L::jsonb)', jsonb_build_object(
    'quiz_id', tests.id('qa'), 'client_id', gen_random_uuid(), 'mode', 'practice',
    'answers', jsonb_build_array(jsonb_build_object('q', tests.id('xa'), 'c', 'a'))))),
  'not_found', 'submit_attempt mục trong thùng rác: not_found');
select is(tests.val('select jsonb_agg(e -> ''item_id'') from jsonb_array_elements(public.my_progress() -> ''quizzes'') as a(e)'),
  jsonb_build_array(tests.id('q2')), 'R4: my_progress bỏ quiz trong thùng rác');
select is(tests.val(format('select jsonb_agg(e -> ''item_id'') from jsonb_array_elements(public.my_space_progress(%L) -> ''items'') as a(e)', tests.id('A'))),
  jsonb_build_array(tests.id('q2')), 'R4: my_space_progress bỏ quiz trong thùng rác');
reset role;

select tests.login('owner');
select is(tests.val(format('select public.get_quiz(%L) -> ''questions'' -> 0 -> ''flags''', tests.id('qa'))),
  '["answer_guess"]'::jsonb, 'R2: người sửa vẫn đọc get_quiz (kèm flags)');
select is((select count(*)::int from public.items where id = tests.id('qa')), 1,
  'R2: người sửa vẫn thấy dòng items');
reset role;
select tests.login('coeditor');
select is(tests.val(format('select public.get_quiz(%L) -> ''item_id''', tests.id('qa'))),
  to_jsonb(tests.id('qa')), 'R2: biên tập viên cùng sửa đọc được quiz trong thùng rác');
reset role;

-- R3: ghi vào mục trong thùng rác → in_trash -----------------------------------------------

select tests.login('owner');
select ok(public.trash_item(tests.id('la')) is not null, 'Bài học la vào thùng rác');
select ok(public.trash_item(tests.id('pa')) is not null, 'PDF pa vào thùng rác');

select is(tests.err(format('select public.save_question(%L::jsonb)', jsonb_build_object(
    'id', tests.id('xa'), 'section_id', tests.id('sa'), 'type', 'single', 'stem_md', 'Sửa',
    'options', '[{"id":"a","md":"A"},{"id":"b","md":"B"}]'::jsonb, 'answer', 'a'))),
  'in_trash', 'save_question: in_trash');
select is(tests.err(format('select public.import_quiz(%L, %L::jsonb, %L)', tests.id('qa'),
    jsonb_build_object('title', null, 'language', 'vi', 'sections', jsonb_build_array(
      jsonb_build_object('key', 's1', 'title', 'Phần 1', 'description', null, 'questions',
        jsonb_build_array(jsonb_build_object('number', 9, 'type', 'single', 'stem_md', 'Mới',
          'options', '[{"id":"a","md":"A"},{"id":"b","md":"B"}]'::jsonb, 'answer', 'a',
          'explanation_md', null, 'lock_options', false, 'tags', '[]'::jsonb,
          'difficulty', null, 'source_ref', null, 'flags', '[]'::jsonb))))), 'append')),
  'in_trash', 'import_quiz: in_trash');
select is(tests.err(format('select public.save_quiz_settings(%L, %L::jsonb)', tests.id('qa'), '{}')),
  'in_trash', 'save_quiz_settings: in_trash');
select is(tests.err(format('select public.save_section(%L, %L::jsonb)', tests.id('qa'),
    '{"key":"s9","title":"Phần 9"}')), 'in_trash', 'save_section: in_trash');
select is(tests.err(format('select public.delete_questions(%L::uuid[])', array[tests.id('xa')])),
  'in_trash', 'delete_questions: in_trash');
select is(tests.err(format('select public.set_question_tags(%L::uuid[], %L::text[], null)',
    array[tests.id('xa')], array['t'])), 'in_trash', 'set_question_tags: in_trash');
select is(tests.err(format('select public.clear_question_flags(%L::uuid[])', array[tests.id('xa')])),
  'in_trash', 'clear_question_flags: in_trash');
select is(tests.err(format('select public.save_lesson(%L, %L::jsonb)', tests.id('la'), '{"layout":"paged"}')),
  'in_trash', 'save_lesson: in_trash');
select is(tests.err(format('select public.set_item_file(%L, %L::jsonb)', tests.id('pa'),
    '{"allow_download":false}')), 'in_trash', 'set_item_file: in_trash');
select is(tests.err(format('select public.register_asset(%L, %L::jsonb)', tests.id('A'), jsonb_build_object(
    'name', 'moi.png', 'mime', 'image/png', 'size_bytes', 10, 'item_id', tests.id('pa'),
    'storage_path', tests.id('A') || '/' || tests.id('pa') || '/a2-moi.png'))),
  'in_trash', 'register_asset gắn mục trong thùng rác: in_trash');
select is(tests.err(format('select public.rename_asset(%L, %L)', tests.id('asset_pa'), 'ten-moi.png')),
  'in_trash', 'rename_asset ảnh của mục trong thùng rác: in_trash');
select is(tests.err(format('select public.delete_assets(%L::uuid[])', array[tests.id('asset_pa')])),
  'in_trash', 'delete_assets ảnh của mục trong thùng rác: in_trash');
select is(tests.err(format('select public.save_link_item(%L, %L, %L::jsonb)', tests.id('A'), tests.id('lk'),
    '{"slug":"lk","title":"Sửa","url":"https://example.com/b"}')), 'in_trash', 'save_link_item: in_trash');
select is(public.can_write_content_object(tests.id('A') || '/' || tests.id('pa') || '/x.pdf'), false,
  'can_write_content_object mục trong thùng rác: false');
select is(public.can_write_content_object(tests.id('A') || '/' || tests.id('q2') || '/x.pdf'), true,
  'can_write_content_object mục còn sống: true');
select is(tests.err(format('update public.items set title = %L where id = %L', 'Đổi', tests.id('qa'))),
  'in_trash', 'UPDATE thẳng mục trong thùng rác: in_trash');
select is(tests.n(format('update public.items set sort_order = 99 where id = %L', tests.id('qa'))), '1',
  'Chỉ đổi sort_order của mục trong thùng rác thì cho qua');
select is(tests.n(format('update public.questions set stem_md = %L where id = %L', 'x', tests.id('xa'))), '0',
  'UPDATE thẳng câu của quiz trong thùng rác: 0 dòng (policy can_write_item)');
select is(tests.n(format('delete from public.questions where id = %L', tests.id('xa'))), '0',
  'DELETE thẳng câu của quiz trong thùng rác: 0 dòng');
select is(tests.err(format('insert into public.quiz_sections (quiz_id, key, title) values (%L, %L, %L)',
    tests.id('qa'), 's7', 'Phần 7')),
  'new row violates row-level security policy for table "quiz_sections"',
  'INSERT thẳng phần vào quiz trong thùng rác: RLS chặn');
select is(tests.n(format('update public.quizzes set language = %L where item_id = %L', 'en', tests.id('qa'))), '0',
  'UPDATE thẳng quizzes của mục trong thùng rác: 0 dòng');
select is(tests.n(format('update public.links set url = %L where item_id = %L', 'https://x.example', tests.id('lk'))), '0',
  'UPDATE thẳng links của mục trong thùng rác: 0 dòng');
-- Mục còn sống vẫn sửa bình thường.
select is(tests.n(format('update public.questions set stem_md = %L where id = %L', 'Câu 2 sửa', tests.id('x2'))), '1',
  'Mục còn sống: UPDATE thẳng câu vẫn được');
select is(tests.err(format('select public.save_quiz_settings(%L, %L::jsonb)', tests.id('q2'), '{}')), 'ok',
  'Mục còn sống: save_quiz_settings vẫn được');
reset role;

-- deleted_at / deleted_by chỉ đổi qua RPC ------------------------------------------------------

select tests.login('owner');
select is(tests.err(format('update public.items set deleted_at = now() where id = %L', tests.id('q2'))),
  'forbidden_field', 'UPDATE thẳng deleted_at (đặt) của mục: forbidden_field');
select is(tests.err(format('update public.items set deleted_at = null where id = %L', tests.id('qa'))),
  'forbidden_field', 'UPDATE thẳng deleted_at (xoá) của mục: forbidden_field');
select is(tests.err(format('update public.items set deleted_by = auth.uid() where id = %L', tests.id('q2'))),
  'forbidden_field', 'UPDATE thẳng deleted_by của mục: forbidden_field');
select is(tests.err(format('update public.spaces set deleted_by = auth.uid() where id = %L', tests.id('A'))),
  'forbidden_field', 'UPDATE thẳng deleted_by của không gian: forbidden_field');
select is(tests.err(format('update public.spaces set deleted_at = now() where id = %L', tests.id('A'))),
  'forbidden_field', 'UPDATE thẳng deleted_at của không gian: forbidden_field');
select is(tests.err(format($$insert into public.items (space_id, type, slug, title, deleted_at, deleted_by)
                              values (%L, 'link', 'chen-xoa', 'Chèn', now(), auth.uid())$$, tests.id('A'))),
  'ok', 'INSERT kèm deleted_at / deleted_by không lỗi');
reset role;
select is((select format('%s/%s', deleted_at is null, deleted_by is null) from public.items
           where space_id = tests.id('A') and slug = 'chen-xoa'), 't/t',
  'INSERT của người không phải admin: deleted_at / deleted_by bị bỏ');

-- Slug của dòng trong thùng rác vẫn giữ chỗ ---------------------------------------------------

select tests.login('owner');
select is(tests.err(format($$insert into public.items (space_id, type, slug, title)
                              values (%L, 'link', 'qa', 'Trùng')$$, tests.id('A'))),
  'slug_taken:in_trash', 'Slug của mục trong thùng rác: slug_taken (detail in_trash)');
select is(tests.err(format($$update public.items set slug = 'qa' where id = %L$$, tests.id('q2'))),
  'slug_taken:in_trash', 'Đổi slug sang slug của mục trong thùng rác: slug_taken (in_trash)');
reset role;

-- Không gian trong thùng rác ---------------------------------------------------------------------

select tests.login('owner');
select ok(public.trash_item(tests.id('cc')) is not null, 'Mục cc của C vào thùng rác');
select ok(public.trash_space(tests.id('C')) is not null, 'Không gian C vào thùng rác');
select is(public.trash_space(tests.id('C')),
  (select deleted_at + interval '30 days' from public.spaces where id = tests.id('C')),
  'trash_space gọi lại: cùng purge_at');
select is(tests.err(format('select public.set_space_password(%L, %L)', tests.id('C'), 'abcd1234')),
  'in_trash', 'set_space_password: in_trash');
select is(tests.err(format('select public.publish_space(%L, false)', tests.id('C'))),
  'in_trash', 'publish_space: in_trash');
select is(tests.err(format('select public.reorder_items(%L, %L::uuid[])', tests.id('C'), array[tests.id('cl')])),
  'in_trash', 'reorder_items: in_trash');
select is(tests.err(format('select public.register_asset(%L, %L::jsonb)', tests.id('C'), jsonb_build_object(
    'name', 'c.png', 'mime', 'image/png', 'size_bytes', 10,
    'storage_path', tests.id('C') || '/_shared/a1-c.png'))), 'in_trash', 'register_asset: in_trash');
select is(tests.err(format('select public.save_link_item(%L, null, %L::jsonb)', tests.id('C'),
    '{"slug":"moi","title":"Mới","url":"https://example.com/m"}')), 'in_trash',
  'save_link_item (tạo mới) trong không gian trong thùng rác: in_trash');
select is(tests.err(format($$insert into public.items (space_id, type, slug, title)
                              values (%L, 'link', 'chen', 'Chèn')$$, tests.id('C'))),
  'in_trash', 'INSERT thẳng mục vào không gian trong thùng rác: in_trash');
select is(tests.err(format('update public.spaces set title = %L where id = %L', 'Đổi', tests.id('C'))),
  'in_trash', 'UPDATE thẳng không gian trong thùng rác: in_trash');
select is(tests.err(format('update public.items set title = %L where id = %L', 'Đổi', tests.id('cl'))),
  'in_trash', 'UPDATE thẳng mục (còn sống) của không gian trong thùng rác: in_trash');
select is(public.can_write_content_object(tests.id('C') || '/_shared/x.png'), false,
  'can_write_content_object không gian trong thùng rác: false');
select is(public.can_write_public_media('covers/' || tests.id('C') || '/a.webp'), false,
  'can_write_public_media bìa của không gian trong thùng rác: false');
select is(public.can_write_public_media('covers/' || tests.id('A') || '/a.webp'), true,
  'can_write_public_media không gian còn sống: true');
select is(tests.err(format('select public.trash_item(%L)', tests.id('cl'))), 'space_in_trash',
  'trash_item trong không gian trong thùng rác: space_in_trash');
select is(tests.err(format('select public.restore_item(%L)', tests.id('cc'))), 'space_in_trash',
  'R6: restore_item trong không gian trong thùng rác: space_in_trash');
select is(tests.err(format($$insert into public.spaces (slug, title) values ('tr-c', 'Trùng')$$)),
  'slug_taken:in_trash', 'Tạo không gian trùng slug không gian trong thùng rác: slug_taken (in_trash)');
reset role;

select tests.login('member');
select is(tests.err(format($$insert into public.items (space_id, type, slug, title)
                              values (%L, 'link', 'chen', 'Chèn')$$, tests.id('C'))),
  'new row violates row-level security policy for table "items"',
  'Người không sửa được: INSERT vào không gian trong thùng rác chỉ gặp lỗi RLS');
select is(tests.err(format('select public.restore_space(%L)', tests.id('C'))), 'not_found',
  'Thành viên không thấy không gian trong thùng rác (restore_space: not_found)');
reset role;

-- Xoá hẳn riêng lẻ mục của không gian trong thùng rác: space_in_trash (mục đi theo không gian;
-- người cùng sửa còn không thấy mục trong list_trash). Mời coeditor vào C tạm thời.
insert into public.space_members (space_id, user_id, role)
values (tests.id('C'), tests.uid('coeditor'), 'editor');
select tests.login('coeditor');
select is(tests.val('select to_jsonb(public.list_trash() -> ''items'' @> jsonb_build_array(jsonb_build_object(''slug'', ''cc'')))'),
  'false'::jsonb, 'Người cùng sửa C: list_trash không liệt kê mục cc của không gian trong thùng rác');
select is(tests.err(format('select public.purge_item(%L)', tests.id('cc'))), 'space_in_trash',
  'Người cùng sửa: purge_item mục của không gian trong thùng rác: space_in_trash');
reset role;
delete from public.space_members where space_id = tests.id('C') and user_id = tests.uid('coeditor');
select tests.login('owner');
select is(tests.err(format('select public.purge_item(%L)', tests.id('cc'))), 'space_in_trash',
  'Chủ: purge_item mục của không gian trong thùng rác: space_in_trash');
reset role;
select tests.login('admin');
select is(tests.err(format('select public.purge_item(%L)', tests.id('cc'))), 'space_in_trash',
  'Admin: purge_item mục của không gian trong thùng rác: space_in_trash');
reset role;
select is((select count(*)::int from public.items where id = tests.id('cc')), 1,
  'Mục cc còn nguyên (khôi phục C sẽ thấy lại)');

-- list_trash ------------------------------------------------------------------------------------

select tests.login('owner');
select is(tests.val('select jsonb_agg(e -> ''id'') from jsonb_array_elements(public.list_trash() -> ''spaces'') as a(e)'),
  jsonb_build_array(tests.id('C')), 'list_trash (chủ): không gian C');
select is(tests.val('select jsonb_agg(e ->> ''slug'' order by e ->> ''slug'') from jsonb_array_elements(public.list_trash() -> ''items'') as a(e)'),
  '["la", "lk", "pa", "qa"]'::jsonb,
  'list_trash (chủ): mục trong thùng rác của không gian còn sống (cc đi theo C)');
select is(tests.val('select e -> ''item_count'' from jsonb_array_elements(public.list_trash() -> ''spaces'') as a(e)'),
  '1'::jsonb, 'list_trash: item_count chỉ đếm mục còn sống');
select is(tests.val('select e - ''deleted_at'' - ''purge_at'' - ''id'' - ''space_id'' - ''deleted_by'' from jsonb_array_elements(public.list_trash() -> ''items'') as a(e) where e ->> ''slug'' = ''qa'''),
  jsonb_build_object('slug', 'qa', 'title', 'Quiz A', 'type', 'quiz', 'status', 'published',
                     'space_slug', 'tr-a', 'space_title', 'Không gian A',
                     'deleted_by_name', (select display_name from public.profiles where id = tests.uid('owner')),
                     'question_count', 1),
  'list_trash: trường của một mục');
reset role;

select tests.login('coeditor');
select is(tests.val('select public.list_trash() -> ''spaces'''), '[]'::jsonb,
  'list_trash (cùng sửa): không thấy không gian (không quản lý)');
select is(tests.val('select jsonb_array_length(public.list_trash() -> ''items'')'), '4'::jsonb,
  'list_trash (cùng sửa): thấy mục trong thùng rác của không gian được mời');
reset role;

select tests.login('admin');
select ok(tests.val('select public.list_trash() -> ''spaces''') @> jsonb_build_array(jsonb_build_object('id', tests.id('C'))),
  'list_trash (admin): thấy không gian của biên tập viên');
reset role;

-- Khôi phục --------------------------------------------------------------------------------------

select tests.login('coeditor');
select is(tests.err(format('select public.restore_space(%L)', tests.id('C'))), 'not_found',
  'Biên tập viên không được mời vào C: restore_space not_found');
select is(tests.err(format('select public.restore_space(%L)', tests.id('A'))), 'forbidden',
  'Biên tập viên cùng sửa không gọi được restore_space (không quản lý)');
reset role;

select tests.login('owner');
select is(tests.n(format('select public.restore_space(%L, %L)', tests.id('C'), 'tr-a')),
  'duplicate key value violates unique constraint "spaces_slug_key"',
  'restore_space slug mới đã có không gian còn sống dùng: lỗi trùng slug');
select is(public.restore_space(tests.id('C'), ' TR-C-Moi '),
  jsonb_build_object('id', tests.id('C'), 'slug', 'tr-c-moi'), 'restore_space với p_new_slug');
select is(tests.n(format('select public.restore_item(%L, %L)', tests.id('cc'), 'cl')),
  'duplicate key value violates unique constraint "items_space_id_slug_key"',
  'restore_item slug mới trùng mục còn sống: lỗi trùng slug');
select is(public.restore_item(tests.id('cc')),
  jsonb_build_object('id', tests.id('cc'), 'slug', 'cc', 'space_id', tests.id('C')),
  'restore_item sau khi không gian sống lại: giữ slug cũ');
select is(public.restore_item(tests.id('qa'), 'qa-moi') ->> 'slug', 'qa-moi', 'restore_item với p_new_slug');
reset role;
select is((select format('%s/%s', deleted_at is null, deleted_by is null) from public.items where id = tests.id('qa')),
  't/t', 'Khôi phục: deleted_at / deleted_by về null');
select tests.login('member');
select is(tests.val(format('select public.get_quiz(%L) -> ''item_id''', tests.id('qa'))), to_jsonb(tests.id('qa')),
  'Sau khôi phục thành viên đọc lại được quiz');
select is(tests.val('select jsonb_array_length(public.my_progress() -> ''quizzes'')'), '2'::jsonb,
  'Sau khôi phục tiến độ quay lại my_progress');
reset role;

-- Xoá vĩnh viễn ----------------------------------------------------------------------------------

select tests.login('owner');
select is(tests.err(format('select public.purge_item(%L)', tests.id('q2'))), 'not_in_trash',
  'purge_item mục chưa ở thùng rác: not_in_trash');
select is(tests.err(format('select public.purge_space(%L)', tests.id('A'))), 'not_in_trash',
  'purge_space không gian chưa ở thùng rác: not_in_trash');
select is(public.purge_item(tests.id('pa')),
  (select array_agg(p order by p) from unnest(array[
     tests.id('A') || '/' || tests.id('pa') || '/f1-a.pdf',
     tests.id('A') || '/' || tests.id('pa') || '/a1-anh.png']) as p),
  'R5: purge_item trả đúng đường dẫn file + ảnh của mục');
reset role;
select is((select array_agg(area || ':' || path order by path) from public.storage_gc_queue
           where space_id = tests.id('A')),
  (select array_agg('content:' || p order by p) from unnest(array[
     tests.id('A') || '/' || tests.id('pa') || '/f1-a.pdf',
     tests.id('A') || '/' || tests.id('pa') || '/a1-anh.png']) as p),
  'R5: hàng đợi có đúng đường dẫn của mục, khu content');
select is((select count(*)::int from public.items where id = tests.id('pa')), 0, 'Mục pa đã xoá hẳn');

-- Không dùng lại được id của mục đã xoá hẳn ở không gian khác (đường dẫn R2 trong hàng đợi phải
-- còn xoá được): INSERT của người không phải admin luôn được id do server sinh.
select tests.login('owner');
select isnt(tests.val(format($$insert into public.items (id, space_id, type, slug, title)
                                values (%L, %L, 'link', 'id-cu', 'Id cũ') returning to_jsonb(id)$$,
                             tests.id('pa'), tests.id('B'))),
  to_jsonb(tests.id('pa')), 'INSERT items (không phải admin): id truyền vào bị bỏ, server tự sinh');
reset role;
select is((select count(*)::int from public.items where id = tests.id('pa')), 0,
  'Không có mục nào mang lại id của pa');
select tests.login('admin');
select is(public.can_delete_content_object(tests.id('A') || '/' || tests.id('pa') || '/f1-a.pdf'), true,
  'Admin vẫn xoá được file của mục đã xoá hẳn (đường dẫn trong hàng đợi)');
reset role;
select is((select count(*)::int from public.item_files where item_id = tests.id('pa'))
          + (select count(*)::int from public.assets where id = tests.id('asset_pa')), 0,
  'item_files / assets của mục đã xoá theo (cascade)');

-- Quiz: xoá hẳn kéo theo câu và tiến độ.
select tests.login('owner');
select ok(public.trash_item(tests.id('qa')) is not null, 'qa vào thùng rác lần nữa');
select is(public.purge_item(tests.id('qa')), '{}'::text[], 'purge_item quiz không có file: mảng rỗng');
reset role;
select is((select count(*)::int from public.questions where quiz_id = tests.id('qa'))
          + (select count(*)::int from public.question_stats where quiz_id = tests.id('qa')), 0,
  'Xoá hẳn quiz: câu hỏi và question_stats đi theo');

-- Không gian B: file pdf, ảnh dùng chung, ảnh bìa.
select tests.login('coeditor');
select is(tests.err(format('select public.purge_space(%L)', tests.id('B'))), 'forbidden',
  'Biên tập viên không được mời: purge_space forbidden');
reset role;
select tests.login('owner');
select ok(public.trash_space(tests.id('B')) is not null, 'B vào thùng rác');
select is((select array_agg(x order by x) from unnest(public.purge_space(tests.id('B'))) as x),
  (select array_agg(x order by x) from unnest(array[
     tests.id('B') || '/' || tests.id('pb') || '/f1-b.pdf', tests.id('B') || '/_shared/a1-anh-b.png',
     'covers/' || tests.id('B') || '/bia.webp']) as x),
  'purge_space trả file của mục, ảnh dùng chung, bìa');
select is(public.can_write_public_media('covers/' || tests.id('B') || '/bia.webp'), false,
  'Biên tập viên không xoá được bìa của không gian đã xoá hẳn (để admin dọn)');
reset role;
select is((select array_agg(area order by area, path) from public.storage_gc_queue where space_id = tests.id('B')),
  array['content', 'content', 'public'], 'Hàng đợi: 2 content + 1 public cho B');
select is((select count(*)::int from public.spaces where id = tests.id('B'))
          + (select count(*)::int from public.items where space_id = tests.id('B')), 0,
  'Không gian B và mục của nó đã xoá hẳn');
select tests.login('admin');
select is(public.can_write_public_media('covers/' || tests.id('B') || '/bia.webp'), true,
  'Admin vẫn xoá được bìa của không gian đã xoá hẳn (Edge Function files, khu public)');
select is(public.can_delete_content_object(tests.id('B') || '/_shared/a1-anh-b.png'), true,
  'Admin xoá được file của không gian đã xoá hẳn');
reset role;

-- Hàng đợi dọn R2 -----------------------------------------------------------------------------

select tests.login('owner');
select is(tests.err('select * from public.claim_storage_gc()'), 'forbidden',
  'Biên tập viên không lấy hàng đợi được');
select is(tests.err('select public.ack_storage_gc(array[1::bigint])'), 'forbidden',
  'Biên tập viên không xác nhận hàng đợi được');
select is(tests.err('select count(*) from public.storage_gc_queue'),
  'permission denied for table storage_gc_queue', 'authenticated không đọc thẳng storage_gc_queue');
reset role;

-- Hàng đợi chung của test DB có thể có dòng khác: chỉ xét dòng của A / B.
update public.storage_gc_queue set claimed_at = now()
where space_id is distinct from tests.id('A') and space_id is distinct from tests.id('B');
select tests.login('admin');
create temp table t_claim on commit drop as select * from public.claim_storage_gc(500);
grant select on t_claim to authenticated;
select is((select count(*)::int from t_claim), 5, 'claim_storage_gc: 5 dòng (2 của pa, 3 của B)');
select is((select count(*)::int from public.claim_storage_gc(500)), 0,
  'Dòng vừa nhận không bị nhận lại trong 15 phút');
reset role;
update public.storage_gc_queue set claimed_at = now() - interval '16 minutes'
where id = (select min(id) from t_claim);
select tests.login('admin');
select is((select array_agg(id) from public.claim_storage_gc(500)), array[(select min(id) from t_claim)],
  'Quá 15 phút chưa xác nhận: nhận lại được');
reset role;
select is((select attempts from public.storage_gc_queue where id = (select min(id) from t_claim)), 2,
  'attempts tăng mỗi lần nhận');
select tests.login('admin');
select is(public.ack_storage_gc((select array_agg(id) from t_claim)), 5, 'ack_storage_gc bỏ 5 dòng');
reset role;
select is((select count(*)::int from public.storage_gc_queue
           where space_id in (tests.id('A'), tests.id('B'))), 0, 'Hàng đợi của A / B đã trống');

-- Dòng chết: đã nhận storage_gc_max_attempts() lần thì không nhận nữa (không kéo cả lô theo mãi).
select is(public.storage_gc_max_attempts(), 10, 'storage_gc_max_attempts = 10');
insert into public.storage_gc_queue (area, path, space_id, attempts) values
  ('content', tests.id('A') || '/x/chet.pdf', tests.id('A'), 10),
  ('content', tests.id('A') || '/x/song.pdf', tests.id('A'), 9);
select tests.login('admin');
select is((select array_agg(path) from public.claim_storage_gc(500)),
  array[tests.id('A') || '/x/song.pdf'],
  'claim_storage_gc: bỏ dòng đã nhận 10 lần, vẫn nhận dòng mới nhận 9 lần');
reset role;
select is((select attempts from public.storage_gc_queue where path = tests.id('A') || '/x/chet.pdf'), 10,
  'Dòng chết ở lại bảng, attempts không tăng');
delete from public.storage_gc_queue where path like tests.id('A') || '/x/%';

-- Job xoá vĩnh viễn: chỉ dòng quá hạn -----------------------------------------------------------

-- Test DB chung có thể có dòng khác đã quá hạn (seed, e2e bỏ dở): dời deleted_at của chúng về
-- hiện tại để số đếm dưới đây chỉ là dòng của file này (rollback cuối file trả lại như cũ).
update public.spaces set deleted_at = now() where deleted_at < now() - public.trash_retention();
update public.items set deleted_at = now() where deleted_at < now() - public.trash_retention();

insert into tests.id (name) values ('old_sp'), ('old_it'), ('new_it'), ('old_it_file');
insert into public.spaces (id, slug, title, visibility, status, owner_id, deleted_at)
values (tests.id('old_sp'), 'tr-old', 'Cũ', 'public', 'draft', tests.uid('owner'), now() - interval '31 days');
insert into public.items (id, space_id, type, slug, title, deleted_at) values
  (tests.id('old_it'), tests.id('A'), 'pdf', 'cu', 'Mục cũ', now() - interval '31 days'),
  (tests.id('new_it'), tests.id('A'), 'link', 'moi-xoa', 'Mục mới xoá', now() - interval '29 days');
insert into public.item_files (item_id, storage_path, mime, size_bytes)
values (tests.id('old_it'), tests.id('A') || '/' || tests.id('old_it') || '/f-cu.pdf', 'application/pdf', 5);
select is(public.purge_expired_trash(), jsonb_build_object('spaces', 1, 'items', 1),
  'purge_expired_trash: xoá 1 không gian + 1 mục quá hạn');
select is((select count(*)::int from public.spaces where id = tests.id('old_sp')), 0, 'Không gian quá hạn đã xoá');
select is((select count(*)::int from public.items where id = tests.id('old_it')), 0, 'Mục quá hạn đã xoá');
select is((select count(*)::int from public.items where id = tests.id('new_it')), 1, 'Mục chưa quá hạn còn nguyên');
select is((select count(*)::int from public.spaces where id = tests.id('C')), 1, 'Không gian còn sống không bị đụng');
select is((select path from public.storage_gc_queue where space_id = tests.id('A')),
  tests.id('A') || '/' || tests.id('old_it') || '/f-cu.pdf', 'Job cũng đưa file của mục quá hạn vào hàng đợi');

select * from finish();
rollback;

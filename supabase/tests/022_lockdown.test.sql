-- P6 W16 · 022_lockdown: DELETE thẳng trên spaces / items không còn vượt thùng rác (D-42).
-- Đặc tả: docs/project/baseline/04-access-control.md §9; supabase/migrations/022_lockdown.sql.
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
  ('member', tests.new_user('ld-member@test.local')),
  ('owner', tests.new_user('ld-owner@test.local')),
  ('coeditor', tests.new_user('ld-coeditor@test.local')),
  ('admin', tests.new_user('ld-admin@test.local'));
update public.profiles set role = 'editor'
where email in ('ld-owner@test.local', 'ld-coeditor@test.local');
update public.profiles set role = 'admin' where email = 'ld-admin@test.local';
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

-- 'ok' hoặc "thông báo lỗi" (lỗi thì savepoint của khối exception huỷ mọi ghi).
create function tests.err(p_sql text) returns text language plpgsql as $$
begin
  execute p_sql;
  return 'ok';
exception when others then
  return sqlerrm;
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

grant execute on all functions in schema tests to anon, authenticated;

-- Dữ liệu ------------------------------------------------------------------------------
-- A: công khai, xuất bản, chủ = owner, coeditor cùng sửa. Mục: link lk, quiz qa (1 phần, 1 câu),
--    pdf pa (file + ảnh gắn mục), link lk2 (để xoá thẳng dòng links).
-- B: công khai, chủ = owner (trash → restore → trash → purge_space).
-- C: công khai, chủ = owner, nằm sẵn trong thùng rác (admin xoá thẳng vẫn bị chặn; admin purge).

create table tests.id (name text primary key, id uuid not null default gen_random_uuid());
insert into tests.id (name)
select unnest(array['A', 'B', 'C', 'lk', 'lk2', 'qa', 'pa', 'bl', 'cl', 'sa', 'xa', 'asset_pa']);
grant select on tests.id to anon, authenticated;

create function tests.id(p_name text) returns uuid language sql stable as $$
  select id from tests.id where name = p_name;
$$;

insert into public.spaces (id, slug, title, visibility, status, owner_id) values
  (tests.id('A'), 'ld-a', 'Không gian A', 'public', 'published', tests.uid('owner')),
  (tests.id('B'), 'ld-b', 'Không gian B', 'public', 'published', tests.uid('owner')),
  (tests.id('C'), 'ld-c', 'Không gian C', 'public', 'published', tests.uid('owner'));
insert into public.space_members (space_id, user_id, role)
values (tests.id('A'), tests.uid('coeditor'), 'editor');

insert into public.items (id, space_id, type, slug, title, status, sort_order) values
  (tests.id('lk'), tests.id('A'), 'link', 'lk', 'Link A', 'published', 10),
  (tests.id('lk2'), tests.id('A'), 'link', 'lk2', 'Link A2', 'published', 20),
  (tests.id('qa'), tests.id('A'), 'quiz', 'qa', 'Quiz A', 'published', 30),
  (tests.id('pa'), tests.id('A'), 'pdf', 'pa', 'PDF A', 'published', 40),
  (tests.id('bl'), tests.id('B'), 'link', 'bl', 'Link B', 'published', 10),
  (tests.id('cl'), tests.id('C'), 'link', 'cl', 'Link C', 'published', 10);
insert into public.links (item_id, url) values
  (tests.id('lk'), 'https://example.com/a'),
  (tests.id('lk2'), 'https://example.com/a2'),
  (tests.id('bl'), 'https://example.com/b'),
  (tests.id('cl'), 'https://example.com/c');
insert into public.quiz_sections (id, quiz_id, key, title, sort_order)
values (tests.id('sa'), tests.id('qa'), 's1', 'Phần 1', 10);
insert into public.questions (id, section_id, number, type, stem_md, options, answer, sort_order)
values (tests.id('xa'), tests.id('sa'), 1, 'single', 'Câu A',
        '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"', 10);
insert into public.item_files (item_id, storage_path, mime, size_bytes)
values (tests.id('pa'), tests.id('A') || '/' || tests.id('pa') || '/f1-a.pdf', 'application/pdf', 10);
insert into public.assets (id, space_id, item_id, name, storage_path, mime, size_bytes)
values (tests.id('asset_pa'), tests.id('A'), tests.id('pa'), 'anh-pa.png',
        tests.id('A') || '/' || tests.id('pa') || '/a1-anh.png', 'image/png', 10);

-- C vào thùng rác trước (qua RPC, như giao diện).
select tests.login('owner');
select ok(public.trash_space(tests.id('C')) is not null, 'Chuẩn bị: owner chuyển C vào thùng rác');
reset role;

-- Cấu trúc ---------------------------------------------------------------------------------

select ok(not has_table_privilege('authenticated', 'public.spaces', 'delete'),
  'authenticated không có quyền DELETE trên spaces');
select ok(not has_table_privilege('authenticated', 'public.items', 'delete'),
  'authenticated không có quyền DELETE trên items');
select ok(not has_table_privilege('anon', 'public.spaces', 'delete'),
  'anon không có quyền DELETE trên spaces');
select ok(not has_table_privilege('anon', 'public.items', 'delete'),
  'anon không có quyền DELETE trên items');
select is((select count(*)::int from pg_policies
           where schemaname = 'public' and tablename in ('spaces', 'items') and cmd = 'DELETE'), 0,
  'spaces / items không còn policy DELETE nào');
select ok(has_table_privilege('authenticated', 'public.items', 'insert')
          and has_table_privilege('authenticated', 'public.items', 'update')
          and has_table_privilege('authenticated', 'public.spaces', 'insert')
          and has_table_privilege('authenticated', 'public.spaces', 'update'),
  'INSERT / UPDATE trên spaces / items giữ nguyên');
select ok(has_table_privilege('authenticated', 'public.links', 'delete')
          and has_table_privilege('authenticated', 'public.quiz_sections', 'delete')
          and has_table_privilege('authenticated', 'public.questions', 'delete'),
  'links / quiz_sections / questions vẫn xoá thẳng được (sửa nội dung)');
select ok(has_function_privilege('authenticated', 'public.trash_item(uuid)', 'execute')
          and has_function_privilege('authenticated', 'public.trash_space(uuid)', 'execute')
          and has_function_privilege('authenticated', 'public.restore_item(uuid, text)', 'execute')
          and has_function_privilege('authenticated', 'public.restore_space(uuid, text)', 'execute')
          and has_function_privilege('authenticated', 'public.purge_item(uuid)', 'execute')
          and has_function_privilege('authenticated', 'public.purge_space(uuid)', 'execute'),
  'RPC thùng rác vẫn cấp cho authenticated');
select is((select id from public.app_migrations where id = '022_lockdown'), '022_lockdown',
  'app_migrations ghi 022_lockdown');

-- Xoá thẳng: mọi vai trò đều bị chặn ----------------------------------------------------------

select tests.login('visitor');
select throws_ok(format('delete from public.items where id = %L', tests.id('lk')), '42501', null,
  'anon: xoá thẳng mục bị chặn');
select throws_ok(format('delete from public.spaces where id = %L', tests.id('A')), '42501', null,
  'anon: xoá thẳng không gian bị chặn');
reset role;

select tests.login('member');
select throws_ok(format('delete from public.items where id = %L', tests.id('lk')), '42501', null,
  'member: xoá thẳng mục bị chặn');
select throws_ok('delete from public.spaces', '42501', null,
  'member: xoá thẳng không gian bị chặn');
reset role;

select tests.login('coeditor');
select throws_ok(format('delete from public.items where id = %L', tests.id('lk')), '42501', null,
  'Biên tập viên cùng sửa: xoá thẳng mục bị chặn');
reset role;

select tests.login('owner');
select throws_ok(format('delete from public.items where id = %L', tests.id('lk')), '42501', null,
  'Chủ không gian (editor): xoá thẳng mục còn sống bị chặn');
select throws_ok(format('delete from public.spaces where id = %L', tests.id('A')), '42501', null,
  'Chủ không gian (editor): xoá thẳng không gian còn sống bị chặn');
reset role;

select tests.login('admin');
select throws_ok(format('delete from public.items where id = %L', tests.id('lk')), '42501', null,
  'admin: xoá thẳng mục còn sống bị chặn');
select throws_ok(format('delete from public.spaces where id = %L', tests.id('A')), '42501', null,
  'admin: xoá thẳng không gian còn sống bị chặn');
select throws_ok(format('delete from public.spaces where id = %L', tests.id('C')), '42501', null,
  'admin: xoá thẳng không gian đã ở thùng rác cũng bị chặn (sẽ bỏ sót file R2)');
select ok(public.trash_item(tests.id('lk')) is not null, 'admin chuyển lk vào thùng rác');
select throws_ok(format('delete from public.items where id = %L', tests.id('lk')), '42501', null,
  'admin: xoá thẳng mục đã ở thùng rác cũng bị chặn');
select is(public.restore_item(tests.id('lk')) ->> 'slug', 'lk', 'admin khôi phục lk');
reset role;

select is((select count(*)::int from public.items where id in (tests.id('lk'), tests.id('cl'))), 2,
  'Sau mọi lệnh bị chặn: các mục vẫn còn');
select is((select count(*)::int from public.spaces where id in (tests.id('A'), tests.id('C'))), 2,
  'Sau mọi lệnh bị chặn: các không gian vẫn còn');

-- Sửa nội dung vẫn xoá thẳng được -------------------------------------------------------------

select tests.login('owner');
select is(tests.n(format('delete from public.links where item_id = %L', tests.id('lk2'))), '1',
  'Chủ không gian vẫn xoá thẳng dòng links của mục còn sống');
reset role;

-- Đường RPC: mục ---------------------------------------------------------------------------

select tests.login('coeditor');
select ok(public.trash_item(tests.id('lk')) is not null, 'Biên tập viên cùng sửa: trash_item');
select is((select deleted_by from public.items where id = tests.id('lk')), tests.uid('coeditor'),
  'deleted_by = người chuyển vào thùng rác');
select is(public.restore_item(tests.id('lk')) ->> 'slug', 'lk', 'Biên tập viên cùng sửa: restore_item');
select ok(public.trash_item(tests.id('lk')) is not null, 'trash_item lần hai');
select is(public.purge_item(tests.id('lk')), '{}'::text[], 'purge_item mục link: không có file R2');
reset role;
select is((select count(*)::int from public.items where id = tests.id('lk')), 0,
  'purge_item xoá hẳn mục');
select is((select count(*)::int from public.links where item_id = tests.id('lk')), 0,
  'purge_item: cascade xoá links');

select tests.login('owner');
select is(tests.err(format('select public.purge_item(%L)', tests.id('qa'))), 'not_in_trash',
  'purge_item mục còn sống: not_in_trash');
select ok(public.trash_item(tests.id('qa')) is not null, 'owner: trash_item quiz');
select ok(public.trash_item(tests.id('pa')) is not null, 'owner: trash_item pdf');
select is(public.purge_item(tests.id('qa')), '{}'::text[], 'owner: purge_item quiz');
select is(public.purge_item(tests.id('pa')),
  array[tests.id('A') || '/' || tests.id('pa') || '/a1-anh.png',
        tests.id('A') || '/' || tests.id('pa') || '/f1-a.pdf'],
  'owner: purge_item pdf trả đường dẫn R2 (file + ảnh)');
reset role;
select is((select count(*)::int from public.quizzes where item_id = tests.id('qa'))
          + (select count(*)::int from public.quiz_sections where quiz_id = tests.id('qa'))
          + (select count(*)::int from public.questions where quiz_id = tests.id('qa')), 0,
  'purge_item quiz: cascade xoá quizzes / phần / câu');
select is((select count(*)::int from public.item_files where item_id = tests.id('pa'))
          + (select count(*)::int from public.assets where item_id = tests.id('pa')), 0,
  'purge_item pdf: cascade xoá item_files / assets');
select is((select count(*)::int from public.storage_gc_queue
           where space_id = tests.id('A') and path like '%' || tests.id('pa') || '%'), 2,
  'purge_item pdf: hai đường dẫn vào storage_gc_queue');

-- Đường RPC: không gian ----------------------------------------------------------------------

select tests.login('coeditor');
select is(tests.err(format('select public.trash_space(%L)', tests.id('A'))), 'forbidden',
  'Biên tập viên cùng sửa: trash_space forbidden (chỉ người quản lý)');
reset role;

select tests.login('owner');
select ok(public.trash_space(tests.id('B')) is not null, 'owner: trash_space B');
select is(public.restore_space(tests.id('B')) ->> 'slug', 'ld-b', 'owner: restore_space B');
select is(tests.err(format('select public.purge_space(%L)', tests.id('B'))), 'not_in_trash',
  'purge_space không gian còn sống: not_in_trash');
select ok(public.trash_space(tests.id('B')) is not null, 'owner: trash_space B lần hai');
select is(public.purge_space(tests.id('B')), '{}'::text[], 'owner: purge_space B');
reset role;
select is((select count(*)::int from public.spaces where id = tests.id('B'))
          + (select count(*)::int from public.items where space_id = tests.id('B')), 0,
  'purge_space xoá hẳn không gian và mục của nó');

select tests.login('admin');
select is(public.purge_space(tests.id('C')), '{}'::text[], 'admin: purge_space C (đã ở thùng rác)');
reset role;
select is((select count(*)::int from public.spaces where id = tests.id('C')), 0,
  'admin purge_space: C đã xoá hẳn');

-- anon: không gọi được RPC thùng rác ----------------------------------------------------------

select tests.login('visitor');
select is(tests.err(format('select public.trash_item(%L)', tests.id('lk2'))),
  'permission denied for function trash_item', 'anon: trash_item bị từ chối');
select is(tests.err(format('select public.purge_space(%L)', tests.id('A'))),
  'permission denied for function purge_space', 'anon: purge_space bị từ chối');
reset role;

-- ============================================================================================
-- Sửa sau review bảo mật đóng Phase 6 (khối 1–7 cuối 022_lockdown.sql)
-- ============================================================================================
-- S1: công khai, xuất bản, chủ = owner, coeditor cùng sửa. Mục: link nháp d1 (có links), pdf p1
--     (chưa có file), bài học ls1, pdf pd1 (xuất bản, cho ghi chú / nét vẽ).
-- S2: của coeditor (riêng tư, nháp). S3: của owner.

-- Thông báo lỗi kèm detail: "thông báo|detail".
create function tests.errd(p_sql text) returns text language plpgsql as $$
declare
  v_msg text;
  v_detail text;
begin
  execute p_sql;
  return 'ok';
exception when others then
  get stacked diagnostics v_msg = message_text, v_detail = pg_exception_detail;
  return v_msg || '|' || coalesce(v_detail, '');
end;
$$;
grant execute on function tests.errd(text) to anon, authenticated;

insert into tests.id (name)
select unnest(array['S1', 'S2', 'S3', 'd1', 'p1', 'ls1', 'pd1']);

insert into public.spaces (id, slug, title, visibility, status, owner_id) values
  (tests.id('S1'), 'ld-s1', 'Không gian S1', 'public', 'published', tests.uid('owner')),
  (tests.id('S2'), 'ld-s2', 'Không gian S2', 'private', 'draft', tests.uid('coeditor')),
  (tests.id('S3'), 'ld-s3', 'Không gian S3', 'private', 'draft', tests.uid('owner'));
insert into public.space_members (space_id, user_id, role)
values (tests.id('S1'), tests.uid('coeditor'), 'editor');
insert into public.items (id, space_id, type, slug, title, status, sort_order, created_by) values
  (tests.id('d1'), tests.id('S1'), 'link', 'd1', 'Link nháp', 'draft', 10, tests.uid('owner')),
  (tests.id('p1'), tests.id('S1'), 'pdf', 'p1', 'PDF chưa có file', 'draft', 20, tests.uid('owner')),
  (tests.id('ls1'), tests.id('S1'), 'lesson', 'ls1', 'Bài học', 'published', 30, tests.uid('owner')),
  (tests.id('pd1'), tests.id('S1'), 'pdf', 'pd1', 'PDF', 'published', 40, tests.uid('owner'));
insert into public.links (item_id, url) values (tests.id('d1'), 'https://example.com/nhap');

-- 1. Nhân bản: chỉ người quản lý -------------------------------------------------------------

select tests.login('coeditor');
select is(tests.err(format('select public.duplicate_space(%L, %L, %L)', tests.id('S1'), 'ld-s1-co', 'S1 co')),
  'forbidden', 'Người cùng sửa: duplicate_space forbidden (bản sao sẽ thuộc họ)');
select is(tests.err(format('select public.duplicate_item(%L, %L, %L, %L)', tests.id('d1'), tests.id('S2'), 'd1', 'D1')),
  'forbidden', 'Người cùng sửa: duplicate_item mục nháp sang không gian của mình forbidden');
-- 025: trong chính không gian cũng cần công tắc allow_duplicate (mặc định tắt) do chủ bật.
select is(tests.errd(format('select public.duplicate_item(%L, null, %L, %L)', tests.id('d1'), 'd1-ban-sao', 'D1 bản sao')),
  'forbidden|duplicate_disabled', 'Người cùng sửa: duplicate_item trong chính không gian bị chặn khi công tắc tắt (025)');
reset role;
update public.spaces set allow_duplicate = true where id = tests.id('S1');
select tests.login('coeditor');
select is(tests.err(format('select public.duplicate_item(%L, null, %L, %L)', tests.id('d1'), 'd1-ban-sao', 'D1 bản sao')),
  'ok', 'Người cùng sửa: duplicate_item trong chính không gian được khi công tắc bật');
reset role;
update public.spaces set allow_duplicate = false where id = tests.id('S1');
select results_eq(
  format($q$ select status, created_by from public.items where space_id = %L and slug = 'd1-ban-sao' $q$, tests.id('S1')),
  format($q$ values ('draft'::text, %L::uuid) $q$, tests.uid('coeditor')),
  'Bản sao cùng không gian: nháp, người tạo = người cùng sửa');

select tests.login('owner');
select is(tests.err(format('select public.duplicate_item(%L, %L, %L, %L)', tests.id('d1'), tests.id('S3'), 'd1', 'D1')),
  'ok', 'Chủ không gian: duplicate_item sang không gian khác của mình');
select is(tests.err(format('select public.duplicate_space(%L, %L, %L)', tests.id('S1'), 'ld-s1-owner', 'S1 owner')),
  'ok', 'Chủ không gian: duplicate_space được');
reset role;
select tests.login('admin');
select is(tests.err(format('select public.duplicate_space(%L, %L, %L)', tests.id('S1'), 'ld-s1-admin', 'S1 admin')),
  'ok', 'Admin: duplicate_space không gian của người khác được');
reset role;

-- 2. check_item_row: id, created_by --------------------------------------------------------

select tests.login('coeditor');
select is(tests.errd(format('update public.items set id = gen_random_uuid() where id = %L', tests.id('p1'))),
  'forbidden_field|id', 'Người cùng sửa: đổi items.id bị chặn');
reset role;
select tests.login('admin');
select is(tests.errd(format('update public.items set id = gen_random_uuid() where id = %L', tests.id('p1'))),
  'forbidden_field|id', 'Admin: đổi items.id qua API cũng bị chặn');
reset role;
select is((select count(*)::int from public.items where id = tests.id('p1')), 1, 'p1 giữ nguyên id');

select tests.login('coeditor');
select is(tests.err(format(
  'insert into public.items (space_id, type, slug, title, created_by) values (%L, %L, %L, %L, %L)',
  tests.id('S1'), 'link', 'gia-mao', 'Giả mạo', tests.uid('admin'))), 'ok',
  'Người cùng sửa: thêm mục kèm created_by của người khác (vẫn thêm được)');
reset role;
select is((select created_by from public.items where space_id = tests.id('S1') and slug = 'gia-mao'),
  tests.uid('coeditor'), 'INSERT: created_by bị ép về chính người gọi');
select tests.login('coeditor');
select is(tests.errd(format('update public.items set created_by = %L where id = %L', tests.uid('admin'), tests.id('d1'))),
  'forbidden_field|created_by', 'Người cùng sửa: đổi created_by sang người khác bị chặn');
select is(tests.n(format('update public.items set created_by = null where id = %L', tests.id('d1'))), '1',
  'Người cùng sửa: created_by về null vẫn được (khoá ngoại on delete set null)');
reset role;
select tests.login('admin');
select is(tests.n(format('update public.items set created_by = %L where id = %L', tests.uid('owner'), tests.id('d1'))), '1',
  'Admin: sửa created_by được');
reset role;

-- 3. Xoá file R2 khi không gian / mục ở thùng rác -------------------------------------------

select tests.login('coeditor');
select ok(public.can_delete_content_object(tests.id('S1') || '/' || tests.id('p1') || '/x.pdf'),
  'Đối chứng: người cùng sửa xoá được file của mục còn sống');
reset role;
select tests.login('owner');
select ok(public.trash_item(tests.id('p1')) is not null, 'owner: trash_item p1');
select ok(not public.can_delete_content_object(tests.id('S1') || '/' || tests.id('p1') || '/x.pdf'),
  'Mục trong thùng rác: chủ không gian không xoá được file');
reset role;
select tests.login('coeditor');
select ok(not public.can_delete_content_object(tests.id('S1') || '/' || tests.id('p1') || '/x.pdf'),
  'Mục trong thùng rác: người cùng sửa không xoá được file');
reset role;
select tests.login('admin');
select ok(public.can_delete_content_object(tests.id('S1') || '/' || tests.id('p1') || '/x.pdf'),
  'Mục trong thùng rác: admin vẫn xoá được file');
reset role;
select tests.login('owner');
select is(public.restore_item(tests.id('p1')) ->> 'slug', 'p1', 'owner: restore_item p1');
select ok(public.trash_space(tests.id('S1')) is not null, 'owner: trash_space S1');
select ok(not public.can_delete_content_object(tests.id('S1') || '/' || tests.id('p1') || '/x.pdf'),
  'Không gian trong thùng rác: chủ không xoá được file của mục');
reset role;
select tests.login('coeditor');
select ok(not public.can_delete_content_object(tests.id('S1') || '/' || tests.id('p1') || '/x.pdf'),
  'Không gian trong thùng rác: người cùng sửa không xoá được file của mục');
select ok(not public.can_delete_content_object(tests.id('S1') || '/_shared/x.png'),
  'Không gian trong thùng rác: người cùng sửa không xoá được ảnh dùng chung');
reset role;
select tests.login('admin');
select ok(public.can_delete_content_object(tests.id('S1') || '/_shared/x.png'),
  'Không gian trong thùng rác: admin vẫn xoá được');
reset role;

-- 4. Thành viên của không gian trong thùng rác ---------------------------------------------

select tests.login('owner');
select is(tests.err(format('select public.add_space_member(%L, %L, %L)', tests.id('S1'), 'ld-member@test.local', 'viewer')),
  'in_trash', 'Không gian trong thùng rác: add_space_member in_trash');
select is(tests.err(format('select public.set_space_member_role(%L, %L, %L)', tests.id('S1'), tests.uid('coeditor'), 'viewer')),
  'in_trash', 'Không gian trong thùng rác: set_space_member_role in_trash');
select is(tests.err(format('select public.remove_space_member(%L, %L)', tests.id('S1'), tests.uid('coeditor'))),
  'in_trash', 'Không gian trong thùng rác: remove_space_member in_trash');
select is(public.restore_space(tests.id('S1')) ->> 'slug', 'ld-s1', 'owner: restore_space S1');
select is(public.add_space_member(tests.id('S1'), 'ld-member@test.local', 'viewer') ->> 'status', 'added',
  'Đối chứng: khôi phục xong thì add_space_member được');
select is(tests.err(format('select public.add_space_member(%L, %L, %L)', gen_random_uuid(), 'x@test.local', 'viewer')),
  'forbidden', 'Không gian không tồn tại (editor): forbidden như cũ');
reset role;
select tests.login('admin');
select is(tests.err(format('select public.add_space_member(%L, %L, %L)', gen_random_uuid(), 'x@test.local', 'viewer')),
  'not_found', 'Không gian không tồn tại (admin): not_found, không phải in_trash');
reset role;

-- 5. Ghi chú: giới hạn tổng theo người (hạ trần trong giao dịch test) -----------------------

create or replace function public.annotation_user_row_cap() returns int language sql immutable
  set search_path = '' as $$ select 2; $$;
create or replace function public.annotation_user_ink_cap() returns bigint language sql immutable
  set search_path = '' as $$ select 300::bigint; $$;

select tests.login('member');
select is(tests.err(format($q$insert into public.annotations (item_id, kind, anchor) values (%L, 'bookmark', '{}')$q$, tests.id('ls1'))),
  'ok', 'Ghi chú 1 (bài học)');
select is(tests.err(format($q$insert into public.annotations (item_id, kind, anchor, ink) values (%L, 'ink', '{"page":1}', %L)$q$,
  tests.id('pd1'), jsonb_build_object('s', repeat('a', 150)))), 'ok', 'Ghi chú 2 (nét vẽ ~160 byte)');
select is(tests.errd(format($q$insert into public.annotations (item_id, kind, anchor) values (%L, 'bookmark', '{"page":3}')$q$, tests.id('pd1'))),
  'annotation_limit|user', 'Quá trần dòng / người (mọi mục): annotation_limit, detail user');
reset role;

create or replace function public.annotation_user_row_cap() returns int language sql immutable
  set search_path = '' as $$ select 20000; $$;
select tests.login('member');
select is(tests.errd(format($q$insert into public.annotations (item_id, kind, anchor, ink) values (%L, 'ink', '{"page":2}', %L)$q$,
  tests.id('pd1'), jsonb_build_object('s', repeat('b', 150)))), 'annotation_limit|ink_bytes',
  'Quá trần dung lượng nét vẽ / người: annotation_limit, detail ink_bytes');
select is(tests.errd(format($q$update public.annotations set ink = %L where item_id = %L and kind = 'ink'$q$,
  jsonb_build_object('s', repeat('c', 400)), tests.id('pd1'))), 'annotation_limit|ink_bytes',
  'Sửa nét vẽ to quá trần: annotation_limit');
select is(tests.n(format($q$update public.annotations set ink = %L where item_id = %L and kind = 'ink'$q$,
  jsonb_build_object('s', repeat('d', 100)), tests.id('pd1'))), '1',
  'Sửa nét vẽ nhỏ hơn: được (không tính chính dòng đang sửa hai lần)');
reset role;

-- 6. record_view: khoá theo IP -------------------------------------------------------------

select ok(pg_get_functiondef('public.record_view(uuid, uuid)'::regprocedure) like '%pg_advisory_xact_lock%',
  'record_view khoá advisory theo IP trước khi kiểm trần');

-- 7. Job dọn thống kê lượt xem (021b) ------------------------------------------------------

select is((select schedule from cron.job where jobname = 'studyvault-prune-views'), '20 0 * * *',
  'pg_cron studyvault-prune-views 00:20 UTC');
select is((select command from cron.job where jobname = 'studyvault-prune-views'),
  'select public.prune_view_stats()', 'Lệnh của job: prune_view_stats()');
select ok(not has_function_privilege('anon', 'public.prune_view_stats()', 'execute')
          and not has_function_privilege('authenticated', 'public.prune_view_stats()', 'execute'),
  'prune_view_stats không cấp cho anon / authenticated');

delete from public.view_salts;
insert into public.view_salts (day, salt) values
  ((now() at time zone 'utc')::date, decode(repeat('01', 32), 'hex')),
  ((now() at time zone 'utc')::date - 1, decode(repeat('02', 32), 'hex'));
insert into public.view_seen (day, hash, space_id, item_key) values
  ((now() at time zone 'utc')::date - 1, '\x0a', tests.id('S1'), tests.id('ls1')),
  ((now() at time zone 'utc')::date - 2, '\x0b', tests.id('S1'), tests.id('ls1'));
insert into public.view_ip_day (day, ip_hash, n) values
  ((now() at time zone 'utc')::date - 1, '\x0c', 1), ((now() at time zone 'utc')::date - 2, '\x0d', 1);
insert into public.space_view_daily (space_id, item_key, day, views, visitors) values
  (tests.id('S1'), tests.id('ls1'), (now() at time zone 'utc')::date - 400, 1, 1),
  (tests.id('S1'), tests.id('ls1'), (now() at time zone 'utc')::date - 401, 1, 1);
select ok((public.prune_view_stats() ->> 'salts')::int >= 1, 'prune_view_stats chạy');
select is((select array_agg(salt order by day) from public.view_salts), array[decode(repeat('01', 32), 'hex')],
  'Chỉ còn muối của hôm nay (muối cũ mất: mã băm IP cũ không dò lại được)');
select is((select array_agg(hash) from public.view_seen where hash in ('\x0a', '\x0b')), array['\x0a'::bytea],
  'view_seen: giữ hôm qua, xoá cũ hơn');
select is((select array_agg(ip_hash) from public.view_ip_day where ip_hash in ('\x0c', '\x0d')), array['\x0c'::bytea],
  'view_ip_day: giữ hôm qua, xoá cũ hơn');
select is((select count(*)::int from public.space_view_daily where space_id = tests.id('S1')), 1,
  'space_view_daily: giữ 400 ngày');

select * from finish();
rollback;

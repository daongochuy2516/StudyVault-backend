-- P6-17 (+ nền P6-14): annotations (014_annotations). Chỉ chính chủ đọc / ghi / xoá, admin cũng không
-- thấy (D-39); không ghi được vào mục không xem được; mất quyền xem là dòng bị ẩn nhưng
-- delete_my_annotations vẫn xoá được; trigger kiểm loại mục, hình dạng anchor, ink, giới hạn
-- 2000 dòng / (người, mục), user_id / item_id không đổi; my_bookmarks bỏ mục trong thùng rác và mục
-- đã khoá; xoá mục / tài khoản là xoá theo.
-- Đặc tả: docs/project/baseline/06-data-model.md §6b; 04-access-control.md; 12-decisions.md D-39.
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

-- Mã SQLSTATE của lỗi (hoặc 'ok').
create function tests.state(p_sql text) returns text language plpgsql as $$
begin
  execute p_sql;
  return 'ok';
exception when others then
  return sqlstate;
end;
$$;

-- Số dòng một câu lệnh sẽ đụng tới, rồi hoàn tác (khối exception = subtransaction).
create function tests.dry_affected(p_sql text) returns int language plpgsql as $$
declare
  n int;
begin
  begin
    execute p_sql;
    get diagnostics n = row_count;
    raise exception 'dry_run';
  exception when raise_exception then
    if sqlerrm <> 'dry_run' then
      raise;
    end if;
  end;
  return n;
end;
$$;

-- Các id trong một mảng jsonb [{ id, … }], đã sắp xếp (so như tập hợp).
create function tests.ids_of(p jsonb) returns text[] language sql immutable as $$
  select coalesce(array_agg(e ->> 'id' order by e ->> 'id'), '{}')
  from jsonb_array_elements(p) as e;
$$;

-- Thời gian chạy một câu lệnh (ms).
create function tests.ms(p_sql text) returns numeric language plpgsql as $$
declare
  t0 timestamptz := clock_timestamp();
begin
  execute p_sql;
  return extract(epoch from clock_timestamp() - t0) * 1000;
end;
$$;

create table tests.who (name text primary key, id uuid, anon boolean not null);
insert into tests.who values
  ('visitor', null, false),
  ('anon_s', tests.new_user(null, true), true),
  ('a', tests.new_user('a@annot.test'), false),
  ('b', tests.new_user('b@annot.test'), false),
  ('disabled', tests.new_user('disabled@annot.test'), false),
  ('admin', tests.new_user('admin@annot.test'), false),
  ('perf', tests.new_user('perf@annot.test'), false);

update public.profiles set role = 'admin' where email = 'admin@annot.test';
update public.profiles set disabled = true where email = 'disabled@annot.test';

create function tests.uid(p_name text) returns uuid language sql stable as $$
  select id from tests.who where name = p_name;
$$;

create function tests.login(p_name text) returns void language sql as $$
  select tests.act_as(w.id, w.anon) from tests.who w where w.name = p_name;
$$;

create table tests.ids (name text primary key, id uuid not null default gen_random_uuid());
insert into tests.ids (name)
select n from unnest(array[
  'sp_pub', 'sp_res', 'sp_pwd', 'sp_priv', 'sp_trash',
  'L', 'L2', 'PD', 'QZ', 'LK', 'DR', 'TR', 'LR', 'LW', 'LV', 'LT',
  'a1', 'a2', 'a3', 'a4', 'a5', 'a6', 'a7', 'b1', 'x1', 'x2', 'x3', 'x4', 'x5', 'x6', 'x7',
  'm1', 'm2', 'm3', 'm4', 'm5', 'm6', 'm7', 'm8', 'm9', 'adm1', 'adm2']) as n;

create function tests.id(p_name text) returns uuid language sql stable as $$
  select id from tests.ids where name = p_name;
$$;

insert into public.spaces (id, slug, title, visibility, status, members_skip_password) values
  (tests.id('sp_pub'), 'an-pub', 'Công khai', 'public', 'draft', true),
  (tests.id('sp_res'), 'an-res', 'Hạn chế', 'restricted', 'draft', true),
  (tests.id('sp_pwd'), 'an-pwd', 'Mật khẩu', 'password', 'draft', false),
  (tests.id('sp_priv'), 'an-priv', 'Riêng', 'private', 'draft', true),
  (tests.id('sp_trash'), 'an-trash', 'Thùng rác', 'public', 'draft', true);
insert into public.space_secrets (space_id, password_hash)
values (tests.id('sp_pwd'), extensions.crypt('dung-roi', extensions.gen_salt('bf', 4)));
update public.spaces set password_version = 1 where id = tests.id('sp_pwd');
update public.spaces set status = 'published'
where id in (tests.id('sp_pub'), tests.id('sp_res'), tests.id('sp_pwd'), tests.id('sp_priv'),
             tests.id('sp_trash'));
insert into public.space_members (space_id, user_id) values
  (tests.id('sp_res'), tests.uid('a')),
  (tests.id('sp_res'), tests.uid('b'));

insert into public.items (id, space_id, type, slug, title, status, sort_order) values
  (tests.id('L'), tests.id('sp_pub'), 'lesson', 'bai-l', 'Bài L', 'published', 10),
  (tests.id('L2'), tests.id('sp_pub'), 'lesson', 'bai-l2', 'Bài L2', 'published', 20),
  (tests.id('PD'), tests.id('sp_pub'), 'pdf', 'tai-lieu', 'Tài liệu PDF', 'published', 30),
  (tests.id('QZ'), tests.id('sp_pub'), 'quiz', 'quiz', 'Quiz', 'published', 40),
  (tests.id('LK'), tests.id('sp_pub'), 'link', 'link', 'Link', 'published', 50),
  (tests.id('DR'), tests.id('sp_pub'), 'lesson', 'nhap', 'Bài nháp', 'draft', 60),
  (tests.id('TR'), tests.id('sp_pub'), 'lesson', 'rac', 'Bài sắp vào thùng rác', 'published', 70),
  (tests.id('LR'), tests.id('sp_res'), 'lesson', 'bai-han-che', 'Bài hạn chế', 'published', 10),
  (tests.id('LW'), tests.id('sp_pwd'), 'lesson', 'bai-mat-khau', 'Bài mật khẩu', 'published', 10),
  (tests.id('LV'), tests.id('sp_priv'), 'lesson', 'bai-rieng', 'Bài riêng', 'published', 10),
  (tests.id('LT'), tests.id('sp_trash'), 'lesson', 'bai-trong-rac', 'Bài trong không gian rác',
   'published', 10);

-- Đếm bỏ qua RLS (security definer), dùng được dưới mọi danh tính.
create function tests.n_rows(p_user text, p_item text default null) returns int
language sql stable security definer set search_path = '' as $$
  select count(*)::int from public.annotations a
  where a.user_id = tests.uid(p_user) and (p_item is null or a.item_id = tests.id(p_item));
$$;

create function tests.row_of(p_name text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select to_jsonb(a) from public.annotations a where a.id = tests.id(p_name);
$$;

-- Thêm một dòng với id có tên (dưới danh tính hiện tại).
create function tests.ins(p_id text, p_item text, p_kind text, p_anchor jsonb,
                          p_extra text default '') returns text language sql as $$
  select tests.reason(format(
    'insert into public.annotations (id, item_id, kind, anchor%s) values (%L, %L, %L, %L::jsonb%s)',
    case when p_extra = '' then '' else ', ' || split_part(p_extra, '=', 1) end,
    tests.id(p_id), tests.id(p_item), p_kind, p_anchor,
    case when p_extra = '' then '' else ', ' || split_part(p_extra, '=', 2) end));
$$;

-- Thử anchor trên một mục (id ngẫu nhiên, không cần tên).
create function tests.try_anchor(p_item text, p_kind text, p_anchor jsonb) returns text
language sql as $$
  select tests.reason(format(
    'insert into public.annotations (item_id, kind, anchor) values (%L, %L, %L::jsonb)',
    tests.id(p_item), p_kind, p_anchor));
$$;

create table tests.res (name text primary key, v jsonb);

grant select on all tables in schema tests to anon, authenticated;
grant insert on tests.res to anon, authenticated;
grant execute on all functions in schema tests to anon, authenticated;

-- Cấu trúc, quyền bảng và hàm ---------------------------------------------------------------

select has_table('public', 'annotations', 'Có bảng annotations');
select ok((select relrowsecurity from pg_class where oid = 'public.annotations'::regclass),
  'annotations bật RLS');
select columns_are('public', 'annotations',
  array['id', 'user_id', 'item_id', 'kind', 'anchor', 'color', 'label', 'note_md', 'ink',
        'created_at', 'updated_at'], 'annotations đủ cột theo thiết kế');
select has_index('public', 'annotations', 'annotations_user_item_idx', array['user_id', 'item_id'],
  'Index (user_id, item_id)');
select has_index('public', 'annotations', 'annotations_item_idx', array['item_id'], 'Index (item_id)');
select policies_are('public', 'annotations',
  array['annotations_select', 'annotations_insert', 'annotations_update', 'annotations_delete'],
  'annotations có đúng 4 policy');
select has_trigger('public', 'annotations', 'annotations_check', 'Có trigger annotations_check');
select has_trigger('public', 'annotations', 'annotations_set_updated_at',
  'Có trigger annotations_set_updated_at');

select ok(not has_table_privilege('anon', 'public.annotations', p), format('anon không %s annotations', p))
from unnest(array['select', 'insert', 'update', 'delete']) as p;
select ok(has_table_privilege('authenticated', 'public.annotations', p),
          format('authenticated %s được annotations (RLS lọc dòng)', p))
from unnest(array['select', 'delete']) as p;
select ok(not has_table_privilege('authenticated', 'public.annotations', 'truncate'),
  'authenticated không truncate annotations');
select ok(has_column_privilege('authenticated', 'public.annotations', c, 'insert'),
          format('authenticated insert được cột %s', c))
from unnest(array['id', 'item_id', 'kind', 'anchor', 'color', 'label', 'note_md', 'ink']) as c;
select ok(not has_column_privilege('authenticated', 'public.annotations', c, 'insert'),
          format('authenticated không tự đặt %s', c))
from unnest(array['created_at', 'updated_at']) as c;
select ok(has_column_privilege('authenticated', 'public.annotations', c, 'update'),
          format('authenticated sửa được cột %s', c))
from unnest(array['kind', 'anchor', 'color', 'label', 'note_md', 'ink']) as c;
select ok(not has_column_privilege('authenticated', 'public.annotations', c, 'update'),
          format('authenticated không sửa được cột %s', c))
from unnest(array['id', 'user_id', 'item_id', 'created_at', 'updated_at']) as c;

select ok(has_function_privilege('authenticated', f, 'execute')
          and not has_function_privilege('anon', f, 'execute')
          and not has_function_privilege('public', f, 'execute'),
          format('Chỉ authenticated gọi được %s', f))
from unnest(array['public.my_bookmarks()', 'public.my_annotations(uuid, text[])',
                  'public.delete_my_annotations(uuid, text[])']) as f;
select ok(not has_function_privilege('authenticated', f, 'execute')
          and not has_function_privilege('anon', f, 'execute'),
          format('Client không gọi được hàm phụ %s', f))
from unnest(array['public.annotation_anchor_reason(text, jsonb)',
                  'public.check_annotation_row()']) as f;
select ok(p.prosecdef and 'search_path=""' = any (p.proconfig),
          format('%s là security definer, search_path rỗng', p.proname))
from pg_proc p
where p.oid in ('public.my_bookmarks()'::regprocedure,
                'public.my_annotations(uuid, text[])'::regprocedure,
                'public.delete_my_annotations(uuid, text[])'::regprocedure,
                'public.check_annotation_row()'::regprocedure)
order by p.proname;
select ok(exists (select 1 from public.app_migrations where id = '014_annotations'),
  '014 đã ghi sổ');

-- Khách, phiên ẩn danh, tài khoản bị khoá ----------------------------------------------------

select tests.login('visitor');
select throws_ok('select count(*) from public.annotations', '42501', null,
  'Khách (anon) không đọc annotations');
select throws_ok(format($$ insert into public.annotations (item_id, kind) values (%L, 'bookmark') $$,
                        tests.id('L')), '42501', null, 'Khách không ghi annotations');
select throws_ok('select public.my_bookmarks()', '42501', null, 'Khách không gọi được my_bookmarks');
select throws_ok('select public.my_annotations()', '42501', null, 'Khách không gọi được my_annotations');
select throws_ok('select public.delete_my_annotations()', '42501', null,
  'Khách không gọi được delete_my_annotations');
reset role;

select tests.login('anon_s');
select is(tests.ins('x1', 'L', 'bookmark', '{}'), 'forbidden:',
  'Phiên ẩn danh (mở khoá mật khẩu) không ghi được dù mục công khai');
select is(tests.reason('select public.my_bookmarks()'), 'forbidden:', 'Phiên ẩn danh: my_bookmarks forbidden');
select is(tests.reason(format('select public.my_annotations(%L)', tests.id('L'))), 'forbidden:',
  'Phiên ẩn danh: my_annotations forbidden');
select is(tests.reason('select public.delete_my_annotations()'), 'forbidden:',
  'Phiên ẩn danh: delete_my_annotations forbidden');
reset role;

select tests.login('disabled');
select is(tests.ins('x2', 'L', 'bookmark', '{}'), 'forbidden:', 'Tài khoản bị khoá không ghi được');
select is(tests.reason('select public.my_bookmarks()'), 'forbidden:',
  'Tài khoản bị khoá: my_bookmarks forbidden');
select is(tests.reason('select public.my_annotations()'), 'forbidden:',
  'Tài khoản bị khoá: my_annotations forbidden');
reset role;
select is(tests.n_rows('disabled') + tests.n_rows('anon_s'), 0, 'Không dòng nào được ghi ở trên');

-- Chủ sở hữu ghi, đọc, sửa, xoá ---------------------------------------------------------------

select tests.login('a');
select is(tests.ins('a1', 'L', 'bookmark', '{"heading":"muc-1"}', 'label=''Mục một'''), 'ok',
  'A thêm dấu trang vào bài học công khai (user_id tự là A)');
select is(tests.ins('a2', 'PD', 'highlight',
                    '{"page":3,"rects":[[0.1,0.2,0.3,0.05],[0,0,1,1]],"quote":"đoạn"}',
                    'color=''yellow'''), 'ok', 'A tô sáng PDF (page + rects chuẩn hoá + quote)');
select is(tests.ins('a3', 'PD', 'ink', '{"page":1}', 'ink=''{"strokes":[[0.1,0.1,0.2,0.2]]}''::jsonb'),
  'ok', 'A vẽ nét trên trang PDF');
select is(tests.ins('a4', 'L', 'note',
                    '{"heading":"muc-2","quote":"câu trích","prefix":"trước","suffix":"sau","offset":12}',
                    'note_md=''**ghi chú**'''), 'ok', 'A ghi chú bài học (anchor đủ khoá)');
select is(tests.ins('a5', 'PD', 'bookmark', '{"page":7}'), 'ok', 'A thêm dấu trang PDF trang 7');
select is(tests.ins('a6', 'L', 'highlight', '{}'), 'ok', 'Anchor rỗng hợp lệ với bài học (đầu bài)');
select is((select count(*)::int from public.annotations), 6, 'A đọc được 6 dòng của mình');
select is(tests.affected(format($$ update public.annotations set label = 'Đổi tên' where id = %L $$,
                                tests.id('a1'))), 1, 'A sửa nhãn dòng của mình');
select is(tests.affected(format('delete from public.annotations where id = %L', tests.id('a6'))), 1,
  'A xoá dòng của mình');
reset role;
select is(tests.row_of('a1') ->> 'label', 'Đổi tên', 'Nhãn đã đổi');
select is(tests.row_of('a1') ->> 'user_id', tests.uid('a')::text, 'user_id mặc định = auth.uid()');
select ok((tests.row_of('a1') ->> 'updated_at')::timestamptz >= (tests.row_of('a1') ->> 'created_at')::timestamptz,
  'updated_at được đặt');
select is(tests.n_rows('a'), 5, 'A còn 5 dòng');

-- my_annotations: đường đọc chính (kiểm quyền một lần mỗi mục).
select tests.login('a');
insert into tests.res values ('ma_L', public.my_annotations(tests.id('L')));
insert into tests.res values ('ma_all', public.my_annotations());
insert into tests.res values ('ma_bm', public.my_annotations(null, array['bookmark']));
insert into tests.res values ('ma_none', public.my_annotations(gen_random_uuid()));
select is(tests.reason($$ select public.my_annotations(null, array[]::text[]) $$),
  'invalid_input:kinds', 'my_annotations: p_kinds rỗng là invalid_input');
select is(tests.reason($$ select public.my_annotations(null, array['comment']) $$),
  'invalid_input:kinds', 'my_annotations: loại lạ là invalid_input');
reset role;
select is((select tests.ids_of(v) from tests.res where name = 'ma_L'),
  (select array_agg(x order by x) from unnest(array[tests.id('a1')::text, tests.id('a4')::text]) as x),
  'my_annotations(L): đúng a1, a4');
select is((select jsonb_path_query_first(v, '$[*] ? (@.id == $x)', jsonb_build_object('x', tests.id('a4')))
                  - 'created_at' - 'updated_at'
           from tests.res where name = 'ma_L'),
  jsonb_build_object('id', tests.id('a4'), 'item_id', tests.id('L'), 'kind', 'note',
                     'anchor', '{"heading":"muc-2","quote":"câu trích","prefix":"trước","suffix":"sau","offset":12}'::jsonb,
                     'color', null, 'label', null, 'note_md', '**ghi chú**', 'ink', null),
  'my_annotations: phần tử đủ trường (id, item_id, kind, anchor, color, label, note_md, ink)');
select ok((select (v -> 0 ->> 'created_at') is not null and (v -> 0 ->> 'updated_at') is not null
           from tests.res where name = 'ma_L'), 'my_annotations: có created_at, updated_at');
select is((select jsonb_array_length(v) from tests.res where name = 'ma_all'), 5,
  'my_annotations(): 5 dòng của A ở mọi mục');
select is((select tests.ids_of(v) from tests.res where name = 'ma_bm'),
  (select array_agg(x order by x) from unnest(array[tests.id('a1')::text, tests.id('a5')::text]) as x),
  'my_annotations lọc theo loại (bookmark): a1, a5');
select is((select v from tests.res where name = 'ma_none'), '[]'::jsonb,
  'my_annotations: mục không tồn tại là mảng rỗng');

-- Người khác và admin không thấy gì ------------------------------------------------------------

select tests.login('b');
select is((select count(*)::int from public.annotations), 0, 'B không thấy dòng nào của A');
select is(tests.affected(format($$ update public.annotations set label = 'hack' where id = %L $$,
                                tests.id('a1'))), 0, 'B không sửa được dòng của A');
select is(tests.affected(format('delete from public.annotations where id = %L', tests.id('a1'))), 0,
  'B không xoá được dòng của A');
select is(tests.ins('x3', 'L', 'bookmark', format('{"heading":"%s"}', 'h')::jsonb,
                    format('user_id=%L', tests.uid('a'))), 'forbidden:',
  'B không ghi hộ A (user_id của người khác)');
select is(tests.reason(format('select public.delete_my_annotations(%L)', tests.id('L'))), 'ok',
  'B gọi delete_my_annotations trên bài của A: chạy được…');
select is(tests.ins('b1', 'L', 'bookmark', '{}'), 'ok', 'B thêm dấu trang của riêng B');
select is(jsonb_path_query_array(public.my_annotations(tests.id('L')), '$[*].id'),
  jsonb_build_array(tests.id('b1')), 'my_annotations của B ở L chỉ có dòng của B');
reset role;
select is(tests.n_rows('a'), 5, '…nhưng dòng của A còn nguyên');

select tests.login('admin');
select is((select count(*)::int from public.annotations), 0,
  'Admin cũng không thấy ghi chú của người khác (D-39)');
select is(public.my_annotations(), '[]'::jsonb, 'my_annotations của admin không có dòng của A');
select is(tests.affected(format($$ update public.annotations set label = 'admin' where id = %L $$,
                                tests.id('a1'))), 0, 'Admin không sửa được dòng của A');
select is(tests.affected(format('delete from public.annotations where id = %L', tests.id('a1'))), 0,
  'Admin không xoá được dòng của A');
reset role;
select is(tests.n_rows('a'), 5, 'Dòng của A còn nguyên sau khi admin thử');

-- Mục không xem được / sai loại -----------------------------------------------------------------

select tests.login('a');
select is(tests.ins('x4', 'LV', 'bookmark', '{}'), 'forbidden:', 'Không ghi được vào mục riêng tư');
select is(tests.ins('x5', 'DR', 'bookmark', '{}'), 'forbidden:', 'Không ghi được vào mục nháp');
select is(tests.ins('x6', 'LW', 'bookmark', '{}'), 'forbidden:',
  'Không ghi được vào mục có mật khẩu khi chưa mở khoá');
select is(tests.reason(format($$ insert into public.annotations (item_id, kind) values (%L, 'bookmark') $$,
                              gen_random_uuid())), 'forbidden:',
  'Mục không tồn tại cũng là forbidden (không lộ id)');
select is(tests.ins('x7', 'QZ', 'bookmark', '{}'), 'item_type_mismatch:annotation',
  'Mục quiz không có annotations');
select is(tests.try_anchor('LK', 'bookmark', '{}'), 'item_type_mismatch:annotation',
  'Mục link không có annotations');
select is(tests.try_anchor('L', 'ink', '{}'), 'invalid_annotation:ink',
  'Nét vẽ chỉ cho PDF (bài học tự dàn trang)');
select is(tests.try_anchor('PD', 'ink', '{"page":1}'), 'invalid_annotation:ink', 'Nét vẽ phải có ink');
select is(tests.reason(format(
  $$ insert into public.annotations (item_id, kind, anchor, ink) values (%L, 'ink', '{"page":1}', '"x"') $$,
  tests.id('PD'))), 'invalid_annotation:ink', 'ink phải là object / mảng');
select is(tests.reason(format(
  $$ insert into public.annotations (item_id, kind, anchor, ink) values (%L, 'highlight', '{"page":1}', '[]') $$,
  tests.id('PD'))), 'invalid_annotation:ink', 'Loại khác ink không được kèm ink');
select is(tests.n_rows('a'), 5, 'Không dòng nào lọt qua ở trên');

-- Hình dạng anchor -------------------------------------------------------------------------------

select is(tests.try_anchor('L', 'bookmark', c.anchor::jsonb), 'invalid_annotation:anchor', c.descr)
from (values
  ('{"page":1}', 'Bài học không nhận page'),
  ('{"rects":[]}', 'Bài học không nhận rects'),
  ('{"foo":"x"}', 'Khoá lạ bị từ chối'),
  ('{"heading":""}', 'heading rỗng'),
  ('{"heading":1}', 'heading phải là chuỗi'),
  (format('{"heading":"%s"}', repeat('h', 201)), 'heading > 200 ký tự'),
  (format('{"quote":"%s"}', repeat('q', 1001)), 'quote > 1000 ký tự'),
  (format('{"prefix":"%s"}', repeat('p', 65)), 'prefix > 64 ký tự'),
  (format('{"suffix":"%s"}', repeat('s', 65)), 'suffix > 64 ký tự'),
  ('{"offset":-1}', 'offset âm'),
  ('{"offset":1.5}', 'offset không nguyên'),
  ('{"offset":"3"}', 'offset là chuỗi')
) as c(anchor, descr);
select is(tests.try_anchor('L', 'highlight',
                           format('{"heading":"%s","quote":"%s","prefix":"%s","suffix":"%s","offset":0}',
                                  repeat('h', 200), repeat('q', 1000), repeat('p', 64),
                                  repeat('s', 64))::jsonb),
  'ok', 'Đúng giới hạn (200 / 1000 / 64 / 64, offset 0) thì nhận');

select is(tests.try_anchor('PD', 'highlight', c.anchor::jsonb), 'invalid_annotation:anchor', c.descr)
from (values
  ('{}', 'PDF phải có page'),
  ('{"rects":[[0,0,1,1]]}', 'PDF thiếu page'),
  ('{"page":0}', 'page < 1'),
  ('{"page":100001}', 'page > 100000'),
  ('{"page":1.5}', 'page không nguyên'),
  ('{"page":"2"}', 'page là chuỗi'),
  ('{"page":1,"heading":"h"}', 'PDF không nhận heading'),
  ('{"page":1,"offset":2}', 'PDF không nhận offset'),
  ('{"page":1,"rects":{}}', 'rects phải là mảng'),
  ('{"page":1,"rects":[[0,0,1]]}', 'rect phải đủ 4 số'),
  ('{"page":1,"rects":[[0,0,1,1,0]]}', 'rect thừa số'),
  ('{"page":1,"rects":[[0,0,1.2,1]]}', 'Toạ độ > 1'),
  ('{"page":1,"rects":[[-0.1,0,1,1]]}', 'Toạ độ < 0'),
  ('{"page":1,"rects":[["0",0,1,1]]}', 'Toạ độ là chuỗi'),
  ('{"page":1,"rects":[0.1]}', 'Phần tử rects phải là mảng'),
  (format('{"page":1,"quote":"%s"}', repeat('q', 1001)), 'quote PDF > 1000 ký tự')
) as c(anchor, descr);
select is(tests.try_anchor('PD', 'highlight',
                           jsonb_build_object('page', 1, 'rects',
                             (select jsonb_agg('[0,0,0.5,0.5]'::jsonb) from generate_series(1, 51)))),
  'invalid_annotation:anchor', 'Quá 50 rects');
select is(tests.try_anchor('PD', 'highlight',
                           jsonb_build_object('page', 100000, 'rects',
                             (select jsonb_agg('[0,0,0.5,0.5]'::jsonb) from generate_series(1, 50)))),
  'ok', 'Đúng 50 rects, page 100000 thì nhận');
select is(tests.reason(format(
  $$ insert into public.annotations (item_id, kind, anchor) values (%L, 'bookmark', '[]') $$,
  tests.id('L'))), 'invalid_annotation:anchor', 'anchor phải là object');

-- Ràng buộc cột -------------------------------------------------------------------------------

select is(tests.state(format(
  $$ insert into public.annotations (item_id, kind, anchor) values (%L, 'bookmark', %L::jsonb) $$,
  tests.id('L'),
  jsonb_build_object('heading', repeat('😀', 200), 'quote', repeat('😀', 1000))::text)), '23514',
  'anchor > 4096 byte bị chặn (dù từng khoá đúng giới hạn ký tự)');
select is(tests.state(format(
  $$ insert into public.annotations (item_id, kind, label) values (%L, 'bookmark', %L) $$,
  tests.id('L'), repeat('n', 121))), '23514', 'label > 120 ký tự');
select is(tests.state(format(
  $$ insert into public.annotations (item_id, kind, label) values (%L, 'highlight', %L) $$,
  tests.id('L'), repeat('n', 120))), 'ok', 'label đúng 120 ký tự thì nhận');
select is(tests.state(format(
  $$ insert into public.annotations (item_id, kind, note_md) values (%L, 'note', %L) $$,
  tests.id('L'), repeat('n', 5001))), '23514', 'note_md > 5000 ký tự');
select is(tests.state(format(
  $$ insert into public.annotations (item_id, kind, color) values (%L, 'highlight', 'red') $$,
  tests.id('L'))), '23514', 'Màu ngoài bảng màu');
select is(tests.state(format(
  $$ insert into public.annotations (item_id, kind) values (%L, 'comment') $$,
  tests.id('L'))), '23514', 'kind lạ');
select is(tests.state(format(
  $$ insert into public.annotations (item_id, kind, anchor, ink) values (%L, 'ink', '{"page":1}', %L::jsonb) $$,
  tests.id('PD'), jsonb_build_object('d', repeat('x', 65536))::text)), '23514', 'ink > 64 KB');
select is(tests.state(format(
  $$ insert into public.annotations (item_id, kind, created_at) values (%L, 'bookmark', now() - interval '9 years') $$,
  tests.id('L'))), '42501', 'Client không tự đặt created_at');

-- Không đổi chủ / mục ---------------------------------------------------------------------------

select is(tests.state(format('update public.annotations set item_id = %L where id = %L',
                             tests.id('L2'), tests.id('a1'))), '42501',
  'Client không sửa được item_id (quyền cột)');
select is(tests.state(format('update public.annotations set user_id = %L where id = %L',
                             tests.uid('b'), tests.id('a1'))), '42501',
  'Client không sửa được user_id (quyền cột)');
select is(tests.reason(format($$ update public.annotations set anchor = '{"page":1}' where id = %L $$,
                              tests.id('a1'))), 'invalid_annotation:anchor',
  'Sửa cũng qua kiểm anchor (bài học không nhận page)');
select is(tests.reason(format($$ update public.annotations set kind = 'ink', ink = '{}' where id = %L $$,
                              tests.id('a1'))), 'invalid_annotation:ink',
  'Sửa thành ink trên bài học bị chặn');
reset role;
select is(tests.reason(format('update public.annotations set item_id = %L where id = %L',
                              tests.id('L2'), tests.id('a1'))), 'invalid_annotation:immutable',
  'Kể cả postgres: item_id không đổi');
select is(tests.reason(format('update public.annotations set user_id = %L where id = %L',
                              tests.uid('b'), tests.id('a1'))), 'invalid_annotation:immutable',
  'Kể cả postgres: user_id không đổi');

-- Giới hạn 2000 dòng / (người, mục) ----------------------------------------------------------------

alter table public.annotations disable trigger annotations_check;
insert into public.annotations (user_id, item_id, kind)
select tests.uid('a'), tests.id('L2'), 'highlight' from generate_series(1, 1999);
alter table public.annotations enable trigger annotations_check;
select is(tests.n_rows('a', 'L2'), 1999, 'A có sẵn 1999 dòng ở L2');

select tests.login('a');
select is(tests.try_anchor('L2', 'bookmark', '{}'), 'ok', 'Dòng thứ 2000 vẫn nhận');
select is(tests.try_anchor('L2', 'bookmark', '{}'), 'annotation_limit:',
  'Dòng thứ 2001 bị chặn (annotation_limit)');
select is(tests.try_anchor('PD', 'highlight', '{"page":2}'), 'ok', 'Giới hạn tính theo từng mục');
reset role;
select tests.login('b');
select is(tests.try_anchor('L2', 'bookmark', '{}'), 'ok', 'Giới hạn tính theo từng người');
reset role;
select is(tests.n_rows('a', 'L2'), 2000, 'A đúng 2000 dòng ở L2');

-- Mất quyền xem: dòng bị ẩn, vẫn xoá được qua RPC ---------------------------------------------------

select tests.login('a');
select is(tests.ins('m1', 'LR', 'highlight', '{"quote":"bí mật"}'), 'ok',
  'A (thành viên) ghi vào bài của không gian restricted');
select is(tests.ins('m2', 'LR', 'bookmark', '{"heading":"h"}'), 'ok', 'A thêm dấu trang ở bài restricted');
select is((select count(*)::int from public.annotations where item_id = tests.id('LR')), 2,
  'Còn là thành viên: thấy 2 dòng');
reset role;

delete from public.space_members where space_id = tests.id('sp_res') and user_id = tests.uid('a');

select tests.login('a');
select is((select count(*)::int from public.annotations where item_id = tests.id('LR')), 0,
  'Sau khi bị gỡ khỏi không gian: không đọc được trích dẫn nữa');
select is((select count(*)::int from public.annotations where anchor ->> 'quote' = 'bí mật'), 0,
  'Lọc theo nội dung trích dẫn cũng không ra');
select is(public.my_annotations(tests.id('LR')), '[]'::jsonb,
  'my_annotations(LR) sau khi mất quyền: mảng rỗng');
select ok(not jsonb_path_exists(public.my_annotations(), '$[*] ? (@.item_id == $x)',
                                jsonb_build_object('x', tests.id('LR'))),
  'my_annotations() không lộ dòng ở mục đã mất quyền');
reset role;
insert into tests.res values ('a_total', to_jsonb(tests.n_rows('a')));
select tests.login('a');
select is(tests.dry_affected('delete from public.annotations'),
          (select (v #>> '{}')::int from tests.res where name = 'a_total'),
  'DELETE không WHERE chỉ qua policy delete: đụng mọi dòng của A kể cả dòng đã ẩn (vô hại, dữ liệu của mình)');
select is(tests.affected(format($$ update public.annotations set label = 'x' where id = %L $$,
                                tests.id('m1'))), 0, 'Không sửa được dòng đã ẩn');
select is(tests.affected(format('delete from public.annotations where id = %L', tests.id('m1'))), 0,
  'DELETE … WHERE thẳng không xoá được dòng đã ẩn (policy select cũng áp)');
select is(tests.ins('m3', 'LR', 'bookmark', '{}'), 'forbidden:', 'Không ghi thêm được');
select is(tests.reason(format($$ select public.delete_my_annotations(%L, array['bookmark']) $$,
                              tests.id('LR'))), 'ok', 'delete_my_annotations lọc theo loại chạy được');
reset role;
select is(tests.n_rows('a', 'LR'), 1, 'Chỉ dấu trang bị xoá, còn tô sáng');
select tests.login('a');
select is(tests.try_json(format('select to_jsonb(public.delete_my_annotations(%L))', tests.id('LR'))),
  '1'::jsonb, 'delete_my_annotations(item) xoá nốt dòng đã ẩn, trả số dòng');
reset role;
select is(tests.n_rows('a', 'LR'), 0, 'Không còn dòng nào ở bài restricted');
select is(tests.n_rows('b', 'L'), 1, 'Dòng của B không bị đụng');

select tests.login('a');
select is(tests.reason($$ select public.delete_my_annotations(null, array['comment']) $$),
  'invalid_input:kinds', 'Loại lạ trong p_kinds: invalid_input');
select is(tests.reason($$ select public.delete_my_annotations(null, array[]::text[]) $$),
  'invalid_input:kinds', 'p_kinds rỗng: invalid_input (tránh hiểu nhầm là "không xoá gì")');
select is(tests.reason($$ select public.delete_my_annotations(null, array[null]::text[]) $$),
  'invalid_input:kinds', 'p_kinds chứa null: invalid_input');
reset role;

-- my_bookmarks: chỉ mục còn xem được, bỏ thùng rác và mục đã khoá -------------------------------------

-- Dòng ghi khi còn quyền (chèn thẳng để dựng trạng thái): bài mật khẩu, riêng tư, nháp, thùng rác.
alter table public.annotations disable trigger annotations_check;
insert into public.annotations (id, user_id, item_id, kind, anchor, created_at) values
  (tests.id('m4'), tests.uid('a'), tests.id('LW'), 'bookmark', '{"heading":"w"}', now() - interval '1 hour'),
  (tests.id('m5'), tests.uid('a'), tests.id('LV'), 'bookmark', '{}', now() - interval '2 hours'),
  (tests.id('m6'), tests.uid('a'), tests.id('DR'), 'bookmark', '{}', now() - interval '3 hours'),
  (tests.id('m7'), tests.uid('a'), tests.id('TR'), 'bookmark', '{}', now() - interval '4 hours'),
  (tests.id('m8'), tests.uid('a'), tests.id('LT'), 'bookmark', '{}', now() - interval '5 hours'),
  (tests.id('adm1'), tests.uid('admin'), tests.id('DR'), 'bookmark', '{}', now() - interval '1 hour'),
  (tests.id('adm2'), tests.uid('admin'), tests.id('TR'), 'bookmark', '{}', now() - interval '2 hours');
alter table public.annotations enable trigger annotations_check;
update public.annotations set created_at = now() - interval '10 minutes' where id = tests.id('a1');
update public.annotations set created_at = now() - interval '20 minutes' where id = tests.id('a5');

-- Trước khi vào thùng rác, TR và LT đều xem được.
select tests.login('a');
insert into tests.res values ('bm_before', public.my_bookmarks());
reset role;
select ok((select jsonb_path_exists(v, format('$[*] ? (@.id == "%s")', tests.id('m7'))::jsonpath)
           and jsonb_path_exists(v, format('$[*] ? (@.id == "%s")', tests.id('m8'))::jsonpath)
           from tests.res where name = 'bm_before'),
  'Trước khi xoá mềm: dấu trang ở TR và LT có trong my_bookmarks');

update public.items set deleted_at = now() where id = tests.id('TR');
update public.spaces set deleted_at = now() where id = tests.id('sp_trash');

select tests.login('a');
insert into tests.res values ('bm_a', public.my_bookmarks());
reset role;

select is((select jsonb_array_length(v) from tests.res where name = 'bm_a'), 3,
  'my_bookmarks của A: đúng 3 dấu trang còn xem được (L2 tạo trong lúc thử giới hạn, L, trang 7 PDF)');
select is((select v -> 1 ->> 'id' from tests.res where name = 'bm_a'), tests.id('a1')::text,
  'Mới nhất trước: a1 (10 phút trước) đứng sau dấu trang L2 vừa tạo');
select is((select v -> 1 from tests.res where name = 'bm_a') - 'created_at',
  jsonb_build_object('id', tests.id('a1'), 'item_id', tests.id('L'), 'title', 'Bài L',
                     'type', 'lesson', 'space_id', tests.id('sp_pub'), 'space_slug', 'an-pub',
                     'space_title', 'Công khai', 'item_slug', 'bai-l',
                     'anchor', '{"heading":"muc-1"}'::jsonb, 'label', 'Đổi tên'),
  'Phần tử có đủ trường (id, item_id, title, type, space_*, item_slug, anchor, label)');
select ok((select (v -> 1 ->> 'created_at') is not null from tests.res where name = 'bm_a'),
  'Phần tử có created_at');
select is((select v -> 2 ->> 'id' from tests.res where name = 'bm_a'), tests.id('a5')::text,
  'Dấu trang PDF (20 phút trước) đứng thứ ba');
select is((select v -> 2 -> 'anchor' from tests.res where name = 'bm_a'), '{"page":7}'::jsonb,
  'Dấu trang PDF giữ anchor page');
select ok((select not jsonb_path_exists(v, '$[*] ? (@.id == $x)',
                                        jsonb_build_object('x', tests.id(n)))
           from tests.res where name = 'bm_a'),
          format('my_bookmarks bỏ %s', n))
from unnest(array['m4', 'm5', 'm6', 'm7', 'm8', 'a2', 'a4', 'b1']) as n;

-- Mở khoá mật khẩu: dấu trang ở bài mật khẩu hiện lại; hết hạn thì ẩn.
insert into public.space_grants (space_id, user_id, password_version, expires_at)
values (tests.id('sp_pwd'), tests.uid('a'), 1, now() + interval '1 day');
select tests.login('a');
insert into tests.res values ('bm_unlocked', public.my_bookmarks());
select is((select count(*)::int from public.annotations where id = tests.id('m4')), 1,
  'Đã mở khoá: đọc được dòng ở bài mật khẩu');
reset role;
select ok((select jsonb_path_exists(v, '$[*] ? (@.id == $x)', jsonb_build_object('x', tests.id('m4')))
           from tests.res where name = 'bm_unlocked'),
  'Đã mở khoá: dấu trang bài mật khẩu có trong my_bookmarks');
update public.space_grants set expires_at = now() - interval '1 minute'
where space_id = tests.id('sp_pwd') and user_id = tests.uid('a');
select tests.login('a');
insert into tests.res values ('bm_expired', public.my_bookmarks());
reset role;
select ok((select not jsonb_path_exists(v, '$[*] ? (@.id == $x)', jsonb_build_object('x', tests.id('m4')))
           from tests.res where name = 'bm_expired'),
  'Hết hạn mở khoá: dấu trang bài mật khẩu bị ẩn lại');

-- Admin: can_view_item vẫn true với mục nháp / đã xoá, nhưng thùng rác vẫn bị bỏ.
select tests.login('admin');
insert into tests.res values ('bm_admin', public.my_bookmarks());
reset role;
select is((select jsonb_array_length(v) from tests.res where name = 'bm_admin'), 1,
  'my_bookmarks của admin chỉ có dấu trang của chính admin, không có của A');
select is((select v -> 0 ->> 'id' from tests.res where name = 'bm_admin'), tests.id('adm1')::text,
  'Admin thấy dấu trang ở mục nháp (sửa được không gian)…');
select ok((select not jsonb_path_exists(v, '$[*] ? (@.id == $x)', jsonb_build_object('x', tests.id('adm2')))
           from tests.res where name = 'bm_admin'),
  '…nhưng không thấy mục đã vào thùng rác dù can_view_item còn true');

select tests.login('b');
insert into tests.res values ('bm_b', public.my_bookmarks());
reset role;
select is((select jsonb_array_length(v) from tests.res where name = 'bm_b'), 2,
  'my_bookmarks của B: 2 dấu trang của B (L và L2)');
select ok((select bool_and((e ->> 'item_id')::uuid in (tests.id('L'), tests.id('L2')))
           from tests.res, jsonb_array_elements(v) as e where name = 'bm_b'),
  'my_bookmarks của B chỉ chứa mục của B');

-- delete_my_annotations(): xoá tất cả của mình -----------------------------------------------------

select tests.login('a');
insert into tests.res values ('del_all', tests.try_json('select to_jsonb(public.delete_my_annotations())'));
reset role;
select ok((select (v #>> '{}')::int >= 2000 from tests.res where name = 'del_all'),
  'delete_my_annotations() trả số dòng đã xoá (≥ 2000)');
select is(tests.n_rows('a'), 0, 'A không còn dòng nào (kể cả dòng ở mục đã ẩn / thùng rác)');
select ok(tests.n_rows('b') > 0, 'Dòng của B còn nguyên');
select is(tests.n_rows('admin'), 2, 'Dòng của admin còn nguyên');

-- Tài khoản bị khoá không xoá thẳng được (policy delete có is_account) -------------------------

alter table public.annotations disable trigger annotations_check;
insert into public.annotations (id, user_id, item_id, kind) values
  (tests.id('m9'), tests.uid('disabled'), tests.id('L'), 'bookmark');
alter table public.annotations enable trigger annotations_check;
select tests.login('disabled');
select is(tests.affected('delete from public.annotations'), 0,
  'Tài khoản bị khoá: DELETE thẳng không xoá được gì');
reset role;
select is(tests.n_rows('disabled'), 1, 'Dòng của tài khoản bị khoá còn nguyên');

-- Hiệu năng: đọc nhiều dòng không gọi can_view_item mỗi dòng ------------------------------------
-- (policy gọi mỗi dòng: ~2 ms / dòng, 1500 dòng ≈ 3 s; RPC kiểm một lần mỗi mục.)

alter table public.annotations disable trigger annotations_check;
insert into public.annotations (user_id, item_id, kind, anchor, created_at)
select tests.uid('perf'), tests.id('L'), 'bookmark', '{}'::jsonb, now() - g * interval '1 second'
from generate_series(1, 1500) as g;
insert into public.annotations (user_id, item_id, kind, anchor)
select tests.uid('perf'), tests.id('PD'), 'highlight', '{"page":1}'::jsonb
from generate_series(1, 500);
alter table public.annotations enable trigger annotations_check;
analyze public.annotations;

select tests.login('perf');
insert into tests.res values
  ('perf_ma_ms', to_jsonb(tests.ms(format('select public.my_annotations(%L)', tests.id('L'))))),
  ('perf_all_ms', to_jsonb(tests.ms('select public.my_annotations()'))),
  ('perf_bm_ms', to_jsonb(tests.ms('select public.my_bookmarks()'))),
  ('perf_ma', public.my_annotations(tests.id('L'))),
  ('perf_bm', public.my_bookmarks());
reset role;
select is((select jsonb_array_length(v) from tests.res where name = 'perf_ma'), 1500,
  'my_annotations(L) trả đủ 1500 dòng');
select ok((select (v -> 0 ->> 'created_at')::timestamptz < (v -> 1499 ->> 'created_at')::timestamptz
           from tests.res where name = 'perf_ma'), 'my_annotations: cũ trước');
select is((select jsonb_array_length(v) from tests.res where name = 'perf_bm'), 1000,
  'my_bookmarks cắt ở 1000 dấu trang');
select cmp_ok((select (v #>> '{}')::numeric from tests.res where name = 'perf_ma_ms'), '<', 1000::numeric,
  'my_annotations(mục) với 1500 dòng < 1 s (không kiểm quyền mỗi dòng)');
select cmp_ok((select (v #>> '{}')::numeric from tests.res where name = 'perf_all_ms'), '<', 1000::numeric,
  'my_annotations() với 2000 dòng ở 2 mục < 1 s');
select cmp_ok((select (v #>> '{}')::numeric from tests.res where name = 'perf_bm_ms'), '<', 1000::numeric,
  'my_bookmarks với 1500 dấu trang < 1 s');
delete from public.annotations where user_id = tests.uid('perf');

-- Xoá theo (cascade) ---------------------------------------------------------------------------

select is(tests.n_rows('b', 'L2'), 1, 'Trước khi xoá mục: B có dòng ở L2');
delete from public.items where id = tests.id('L2');
select is(tests.n_rows('b', 'L2'), 0, 'Xoá mục xoá luôn annotations của mục');
select ok(tests.n_rows('b') > 0, 'Trước khi xoá tài khoản: B còn dòng');
delete from auth.users where id = tests.uid('b');
select is(tests.n_rows('b'), 0, 'Xoá tài khoản xoá sạch annotations');

select * from finish();
rollback;

-- P4-30: bài học, file PDF / HTML, asset (009_lessons_files). Ma trận đọc theo danh tính × mức
-- truy cập (get_lesson, đọc thẳng 3 bảng, readable_content_objects trên đường dẫn R2 mới), chỉ
-- người sửa được mới ghi (mọi RPC; ghi thẳng bị từ chối với mọi người), trigger (tự tạo lessons,
-- kiểm loại mục, đường dẫn, mime, kích thước, asset chỉ đổi tên), kiểm dữ liệu của từng RPC,
-- quyền R2 của 004 trên đường dẫn của asset / item_files, cascade khi xoá mục.
-- Đặc tả: docs/project/baseline/06-data-model.md §4, 04-access-control.md §4–5, 07 §2.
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

-- Chạy một câu SQL; trả 'ok' hoặc thông báo lỗi.
create function tests.err(p_sql text) returns text language plpgsql as $$
begin
  execute p_sql;
  return 'ok';
exception when others then
  return sqlerrm;
end;
$$;

-- Như err nhưng kèm detail: '<thông báo>:<detail>' (kiểm đúng nhánh nào bắt lỗi).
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

-- Không gian, mục, file, asset -------------------------------------------------------------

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
  ('oth', 'public', true);

insert into public.spaces (id, slug, title, visibility, status)
select id, 'lf-' || name, 'Không gian ' || name, visibility, 'draft' from tests.sp;

insert into public.space_secrets (space_id, password_hash)
select id, extensions.crypt('dung-roi', extensions.gen_salt('bf', 4))
from tests.sp where visibility = 'password';
update public.spaces s set password_version = 1
from tests.sp t where t.id = s.id and t.visibility = 'password';
update public.spaces s set status = 'published'
from tests.sp t where t.id = s.id and t.published;

insert into public.space_grants (space_id, user_id, password_version, expires_at)
values ((select id from tests.sp where name = 'pw'), tests.uid('anon_unlocked'), 1,
        now() + interval '1 day');

create table tests.it (
  name text primary key, id uuid not null default gen_random_uuid(), sp text not null,
  type text not null, published boolean not null
);
insert into tests.it (name, sp, type, published) values
  ('l_pub', 'pub', 'lesson', true), ('l_pw', 'pw', 'lesson', true),
  ('l_mem', 'mem', 'lesson', true), ('l_priv', 'priv', 'lesson', true),
  ('l_dsp', 'dsp', 'lesson', true), ('l_draft', 'pub', 'lesson', false),
  ('f_pub', 'pub', 'pdf', true), ('f_pw', 'pw', 'pdf', true),
  ('f_mem', 'mem', 'pdf', true), ('f_priv', 'priv', 'pdf', true),
  ('f_dsp', 'dsp', 'pdf', true), ('f_draft', 'pub', 'pdf', false),
  ('l_w', 'pub', 'lesson', true), ('f_w', 'pub', 'pdf', true), ('h_w', 'pub', 'html', true),
  ('q_w', 'pub', 'quiz', true), ('k_w', 'pub', 'link', true),
  ('l_del', 'pub', 'lesson', true), ('f_del', 'pub', 'pdf', true),
  ('l_oth', 'oth', 'lesson', true);

insert into public.items (id, space_id, type, slug, title, status)
select i.id, s.id, i.type, replace(i.name, '_', '-'), 'Mục ' || i.name,
       case when i.published then 'published' else 'draft' end
from tests.it i join tests.sp s on s.name = i.sp
where i.type <> 'link';
insert into public.items (id, space_id, type, slug, title, status)
select i.id, s.id, 'link', replace(i.name, '_', '-'), 'Mục ' || i.name, 'published'
from tests.it i join tests.sp s on s.name = i.sp
where i.type = 'link';
insert into public.links (item_id, url)
select id, 'https://example.com' from tests.it where type = 'link';

create function tests.space(p_name text) returns uuid language sql stable as $$
  select id from tests.sp where name = p_name;
$$;

create function tests.item(p_name text) returns uuid language sql stable as $$
  select id from tests.it where name = p_name;
$$;

-- Đường dẫn R2 tương đối: {space}/{item | _shared}/{tên}.
create function tests.path(p_sp text, p_item text, p_file text) returns text
language sql stable as $$
  select tests.space(p_sp)::text || '/' || coalesce(tests.item(p_item)::text, '_shared') || '/' || p_file;
$$;

-- Tra cứu bỏ qua RLS (security definer), dùng được dưới mọi danh tính.
create function tests.asset(p_sp text, p_name text) returns uuid
language sql stable security definer set search_path = '' as $$
  select a.id from public.assets a
  where a.space_id = (select id from tests.sp where name = p_sp) and a.name = p_name;
$$;

create function tests.lesson(p_item text) returns public.lessons
language sql stable security definer set search_path = '' as $$
  select l.* from public.lessons l where l.item_id = (select id from tests.it where name = p_item);
$$;

create function tests.file(p_item text) returns public.item_files
language sql stable security definer set search_path = '' as $$
  select f.* from public.item_files f where f.item_id = (select id from tests.it where name = p_item);
$$;

insert into public.item_files (item_id, storage_path, original_name, mime, size_bytes, page_count)
select i.id, tests.path(i.sp, i.name, 'a1-doc.pdf'), 'doc.pdf', 'application/pdf', 1000, 3
from tests.it i where i.type = 'pdf' and i.name not in ('f_w');

insert into public.assets (space_id, item_id, name, storage_path, mime, size_bytes, width, height)
select s.id, null, 'shared-' || s.name || '.png', tests.path(s.name, null, 'a1-shared.png'),
       'image/png', 100, 10, 10
from tests.sp s where s.name in ('pub', 'pw', 'mem', 'priv', 'dsp');
insert into public.assets (space_id, item_id, name, storage_path, mime, size_bytes)
select tests.space(i.sp), i.id, 'item-' || i.sp || '.webp', tests.path(i.sp, i.name, 'a1-item.webp'),
       'image/webp', 100
from tests.it i where i.name in ('l_pub', 'l_pw', 'l_mem', 'l_priv', 'l_dsp');
insert into public.assets (space_id, item_id, name, storage_path, mime, size_bytes)
values (tests.space('pub'), tests.item('l_draft'), 'draft-pub.png',
        tests.path('pub', 'l_draft', 'a1-draft.png'), 'image/png', 100),
       (tests.space('pub'), tests.item('l_del'), 'del-pub.png',
        tests.path('pub', 'l_del', 'a1-del.png'), 'image/png', 100);

-- Thân bài gọi asset của chính không gian, một tên chưa có, và asset của mục nháp ở 'pub'.
update public.lessons l
set body_md = format(E'## Một\n![x](asset:shared-%s.png)\n![y](asset:item-%s.webp).\n'
                     'asset:missing.png asset:draft-pub.png', i.sp, i.sp)
from tests.it i
where i.id = l.item_id and i.name in ('l_pub', 'l_pw', 'l_mem', 'l_priv', 'l_dsp', 'l_draft');

-- Ma trận đọc ---------------------------------------------------------------------------

-- Kỳ vọng viết độc lập với can_view_*. Admin ở 'pub' thấy thêm asset của mục nháp.
create function tests.expect(p_who text, p_sp text) returns text language sql immutable as $$
  select case
    when p_who = 'admin'
      or p_sp = 'pub'
      or (p_sp = 'pw' and p_who in ('anon_unlocked', 'member'))
      or (p_sp = 'mem' and p_who = 'member')
    -- 'pub' còn asset của l_del (mục đã xuất bản, thân bài không gọi tới).
    then format('get=ok get_assets=%s lessons=1 files=1 assets=%s readable=3',
                case when p_who = 'admin' and p_sp = 'pub' then 3 else 2 end,
                case when p_sp <> 'pub' then 2 when p_who = 'admin' then 4 else 3 end)
    else 'get=not_found get_assets=0 lessons=0 files=0 assets=0 readable=0'
  end;
$$;

create function tests.observe(p_sp text) returns text language plpgsql as $$
declare
  v jsonb;
  v_get text := 'ok';
  l uuid := tests.item('l_' || p_sp);
  f uuid := tests.item('f_' || p_sp);
begin
  begin
    v := public.get_lesson(l);
  exception when others then
    v_get := sqlerrm;
  end;
  return format('get=%s get_assets=%s lessons=%s files=%s assets=%s readable=%s',
    v_get,
    coalesce(jsonb_array_length(v -> 'assets'), 0),
    (select count(*) from public.lessons x where x.item_id = l),
    (select count(*) from public.item_files x where x.item_id = f),
    (select count(*) from public.assets x where x.space_id = tests.space(p_sp)),
    cardinality(public.readable_content_objects(array[
      tests.path(p_sp, null, 'a1-shared.png'),
      tests.path(p_sp, 'l_' || p_sp, 'a1-item.webp'),
      tests.path(p_sp, 'f_' || p_sp, 'a1-doc.pdf')])));
end;
$$;

create table tests.observed (who text, sp text, result text);

create function tests.snapshot(p_who text) returns void language plpgsql as $$
begin
  perform tests.login(p_who);
  insert into tests.observed
  select p_who, s, tests.observe(s) from unnest(array['pub', 'pw', 'mem', 'priv', 'dsp']) as s;
  reset role;
end;
$$;

-- Quyền ghi: mỗi RPC với tham số hợp lệ trên không gian p_sp (người không sửa được thì không
-- ghi gì nên không cần dọn).
create function tests.write_probe(p_sp text) returns text language plpgsql as $$
begin
  return format('save=%s file=%s reg=%s ren=%s del=%s',
    tests.err(format('select public.save_lesson(%L, %L::jsonb)', tests.item('l_' || p_sp),
                     '{"layout":"paged"}')),
    tests.err(format('select public.set_item_file(%L, %L::jsonb)', tests.item('f_' || p_sp),
                     '{"allow_download":false}')),
    tests.err(format('select public.register_asset(%L, %L::jsonb)', tests.space(p_sp),
                     jsonb_build_object('name', 'probe.png', 'mime', 'image/png', 'size_bytes', 10,
                                        'storage_path', tests.path(p_sp, null, 'a1-probe.png')))),
    tests.err(format('select public.rename_asset(%L, %L)', tests.asset(p_sp, 'shared-' || p_sp || '.png'),
                     'doi-ten.png')),
    tests.err(format('select public.delete_assets(array[%L]::uuid[])',
                     tests.asset(p_sp, 'item-' || p_sp || '.webp'))));
end;
$$;

create function tests.write_expect(p_who text, p_sp text) returns text language sql immutable as $$
  select case
    when p_who = 'visitor' then
      'save=permission denied for function save_lesson file=permission denied for function set_item_file '
      'reg=permission denied for function register_asset ren=permission denied for function rename_asset '
      'del=permission denied for function delete_assets'
    when p_sp = 'pub' or (p_sp = 'mem' and p_who = 'member') then
      'save=forbidden file=forbidden reg=forbidden ren=forbidden del=forbidden'
    else 'save=not_found file=not_found reg=not_found ren=not_found del=not_found'
  end;
$$;

-- Ghi thẳng vào bảng: không ai có quyền (kể cả admin), chỉ RPC.
create function tests.direct_probe() returns text language plpgsql as $$
begin
  return format('lu=%s li=%s fi=%s fu=%s fd=%s ai=%s au=%s ad=%s',
    tests.err(format('update public.lessons set body_md = %L where item_id = %L', 'x', tests.item('l_pub'))),
    tests.err(format('insert into public.lessons (item_id) values (%L)', tests.item('l_pub'))),
    tests.err(format('insert into public.item_files (item_id, storage_path, mime, size_bytes) values (%L, %L, %L, 1)',
                     tests.item('f_w'), tests.path('pub', 'f_w', 'a1-x.pdf'), 'application/pdf')),
    tests.err(format('update public.item_files set allow_download = false where item_id = %L', tests.item('f_pub'))),
    tests.err(format('delete from public.item_files where item_id = %L', tests.item('f_pub'))),
    tests.err(format('insert into public.assets (space_id, name, storage_path, mime, size_bytes) values (%L, %L, %L, %L, 1)',
                     tests.space('pub'), 'x.png', tests.path('pub', null, 'a1-x.png'), 'image/png')),
    tests.err(format('update public.assets set name = %L where id = %L', 'y.png', tests.asset('pub', 'shared-pub.png'))),
    tests.err(format('delete from public.assets where id = %L', tests.asset('pub', 'shared-pub.png'))));
end;
$$;

grant select on all tables in schema tests to anon, authenticated;
grant insert on tests.observed to anon, authenticated;
grant execute on all functions in schema tests to anon, authenticated;

-- Bảng, RLS, trigger, quyền hàm -------------------------------------------------------------

select has_table('public', t, 'Có bảng ' || t) from unnest(array['lessons', 'item_files', 'assets']) t;
select ok((select c.relrowsecurity from pg_class c where c.oid = ('public.' || t)::regclass),
          t || ' bật RLS')
from unnest(array['lessons', 'item_files', 'assets']) t;
select has_trigger('public', tb, tg, format('Trigger %s.%s', tb, tg))
from (values ('items', 'items_create_lesson'), ('lessons', 'lessons_check_type'),
             ('lessons', 'lessons_check_row'), ('lessons', 'lessons_set_updated_at'),
             ('item_files', 'item_files_check_row'), ('item_files', 'item_files_set_updated_at'),
             ('assets', 'assets_check_row'), ('assets', 'assets_set_updated_at')) as x(tb, tg);
select ok(has_function_privilege('anon', 'public.get_lesson(uuid)', 'execute'), 'anon gọi được get_lesson');
select ok(not has_function_privilege('anon', f, 'execute'), 'anon không gọi được ' || f)
from unnest(array['public.save_lesson(uuid, jsonb)', 'public.set_item_file(uuid, jsonb)',
                  'public.register_asset(uuid, jsonb)', 'public.rename_asset(uuid, text)',
                  'public.delete_assets(uuid[])']) f;
select ok(not has_function_privilege('authenticated', f, 'execute'), 'Client không gọi được ' || f)
from unnest(array['public.lesson_guard(uuid, boolean)', 'public.content_path_matches(text, uuid, uuid)',
                  'public.markdown_asset_refs(text)', 'public.check_lesson_row()',
                  'public.check_item_file_row()', 'public.check_asset_row()',
                  'public.create_lesson_for_item()']) f;
select is(
  (select array_agg(p.proname::text order by p.proname) from pg_proc p
   where p.pronamespace = 'public'::regnamespace and p.prosecdef
     and p.proname in ('get_lesson', 'save_lesson', 'set_item_file', 'register_asset', 'rename_asset',
                       'delete_assets', 'can_view_asset', 'check_item_file_row', 'check_asset_row',
                       'create_lesson_for_item')
     and 'search_path=""' = any (p.proconfig)),
  array['can_view_asset', 'check_asset_row', 'check_item_file_row', 'create_lesson_for_item',
        'delete_assets', 'get_lesson', 'register_asset', 'rename_asset', 'save_lesson', 'set_item_file'],
  'Hàm security definer mới đặt search_path = ''''');

-- Trigger tạo dòng / kiểm loại ----------------------------------------------------------------

select is((select count(*)::int from public.lessons where item_id = tests.item('l_w')), 1,
  'Mục lesson mới tự có dòng lessons');
select is((select count(*)::int from public.lessons where item_id in (tests.item('q_w'), tests.item('f_w'))), 0,
  'Mục quiz / pdf không có dòng lessons');
select is(tests.err(format('insert into public.lessons (item_id) values (%L)', tests.item('f_w'))),
  'item_type_mismatch', 'lessons chỉ cho mục lesson');
select is(tests.err(format('insert into public.item_files (item_id, storage_path, mime, size_bytes) values (%L, %L, %L, 1)',
                           tests.item('l_w'), tests.path('pub', 'l_w', 'a1-x.pdf'), 'application/pdf')),
  'item_type_mismatch', 'item_files không nhận mục lesson');
select is(tests.err(format('insert into public.item_files (item_id, storage_path, mime, size_bytes) values (%L, %L, %L, 1)',
                           tests.item('k_w'), tests.path('pub', 'k_w', 'a1-x.pdf'), 'application/pdf')),
  'item_type_mismatch', 'item_files không nhận mục link');
select is(tests.err(format('insert into public.item_files (item_id, storage_path, mime, size_bytes) values (%L, %L, %L, 1)',
                           tests.item('f_pub'), tests.path('pub', 'f_pub', 'a1-y.pdf'), 'application/pdf')),
  'duplicate key value violates unique constraint "item_files_pkey"', 'Mỗi mục một dòng item_files');
select is(tests.err(format('update public.lessons set item_id = %L where item_id = %L',
                           tests.item('f_w'), tests.item('l_w'))),
  'item_type_mismatch', 'Không chuyển dòng lessons sang mục loại khác');
select is(tests.err(format('update public.item_files set item_id = %L where item_id = %L',
                           tests.item('f_w'), tests.item('f_pub'))),
  'item_type_mismatch', 'Không đổi item_id của item_files');
select is(tests.reason(format('update public.assets set storage_path = %L where id = %L',
                              tests.path('pub', null, 'a1-moved.png'), tests.asset('pub', 'shared-pub.png'))),
  'asset_immutable', 'Asset: không đổi đường dẫn sau khi tạo');
select is(tests.reason(format('update public.assets set item_id = %L where id = %L',
                              tests.item('l_pub'), tests.asset('pub', 'shared-pub.png'))),
  'asset_immutable', 'Asset: không đổi mục sau khi tạo');
select is((select l.toc from public.lessons l where l.item_id = tests.item('l_w')), '[]'::jsonb,
  'lessons mới: toc = []');
select is((select l.reading_minutes from public.lessons l where l.item_id = tests.item('l_w')), 0,
  'lessons mới: reading_minutes = 0');
-- Khớp extractAssetRefs (svlf.test.ts): ký tự đứng trước `asset:` so theo ASCII.
select is(public.markdown_asset_refs('ảasset:x (asset:y) a-asset:z _asset:w xasset:v asset:u. asset:y'),
  array['x', 'y', 'u'], 'markdown_asset_refs: chữ có dấu đứng trước vẫn là tham chiếu, chữ ASCII / - / _ thì không');

-- Ma trận đọc ------------------------------------------------------------------------------

select tests.snapshot(name) from tests.who;

select is(o.result, tests.expect(o.who, o.sp), format('Đọc: %s × %s', o.who, o.sp))
from tests.observed o order by o.who, o.sp;

select is(count(*)::int, 30, 'Ma trận đọc đủ 6 danh tính × 5 không gian') from tests.observed;

-- Mục nháp trong không gian công khai: chỉ admin.
select tests.login('member');
select is(tests.err(format('select public.get_lesson(%L)', tests.item('l_draft'))), 'not_found',
  'member: get_lesson mục nháp = not_found');
select is((select count(*)::int from public.item_files where item_id = tests.item('f_draft')), 0,
  'member: không thấy item_files của mục nháp');
select is((select count(*)::int from public.assets where item_id = tests.item('l_draft')), 0,
  'member: không thấy asset của mục nháp');
select is(cardinality(public.readable_content_objects(array[
            tests.path('pub', 'l_draft', 'a1-draft.png'), tests.path('pub', 'f_draft', 'a1-doc.pdf')])), 0,
  'member: không ký được file của mục nháp');
select is(tests.try_json(format('select public.get_lesson(%L)', tests.item('l_pub'))) -> 'assets'
            @> '[{"name": "draft-pub.png"}]'::jsonb, false,
  'member: get_lesson không trả asset của mục nháp dù thân bài gọi tới');
select is(tests.try_json(format('select public.get_lesson(%L)', tests.item('l_pub'))) -> 'source',
  'null'::jsonb, 'member: get_lesson không có source');
select is(public.can_write_content_object(tests.path('pub', 'l_pub', 'a1-new.png')), false,
  'member: không ghi được file của bài học');
select is(public.can_write_content_object(tests.path('pub', null, 'a1-new.png')), false,
  'member: không ghi được _shared');
reset role;

select tests.login('admin');
select is(tests.err(format('select public.get_lesson(%L)', tests.item('l_draft'))), 'ok',
  'admin: get_lesson mục nháp');
select is(cardinality(public.readable_content_objects(array[
            tests.path('pub', 'l_draft', 'a1-draft.png'), tests.path('pub', 'f_draft', 'a1-doc.pdf')])), 2,
  'admin: ký được file của mục nháp');
select is(public.can_write_content_object(tests.path('pub', 'l_pub', 'a1-new.png')), true,
  'admin: ghi được file của bài học');
select is(public.can_write_content_object(tests.path('pub', null, 'a1-new.png')), true,
  'admin: ghi được _shared');
select is(public.can_write_content_object(tests.path('pub', 'l_oth', 'a1-new.png')), false,
  'admin: không ghi vào thư mục mục của không gian khác');
reset role;

-- Mục đã xuất bản nhưng bị xoá mềm (deleted_at) trong không gian công khai: như mục nháp.
insert into tests.it (name, sp, type, published) values
  ('l_sdel', 'pub', 'lesson', true), ('f_sdel', 'pub', 'pdf', true);
insert into public.items (id, space_id, type, slug, title, status)
select i.id, tests.space(i.sp), i.type, replace(i.name, '_', '-'), 'Mục ' || i.name, 'published'
from tests.it i where i.name in ('l_sdel', 'f_sdel');
insert into public.item_files (item_id, storage_path, mime, size_bytes)
values (tests.item('f_sdel'), tests.path('pub', 'f_sdel', 'a1-doc.pdf'), 'application/pdf', 1000);
insert into public.assets (space_id, item_id, name, storage_path, mime, size_bytes)
values (tests.space('pub'), tests.item('l_sdel'), 'sdel-pub.png',
        tests.path('pub', 'l_sdel', 'a1-sdel.png'), 'image/png', 100);
update public.lessons set body_md = 'Ảnh asset:sdel-pub.png' where item_id = tests.item('l_sdel');
update public.lessons set body_md = body_md || ' asset:sdel-pub.png' where item_id = tests.item('l_pub');
update public.items set deleted_at = now() where id in (tests.item('l_sdel'), tests.item('f_sdel'));

create function tests.sdel_observe() returns text language plpgsql as $$
begin
  return format('get=%s lessons=%s files=%s assets=%s readable=%s',
    tests.err(format('select public.get_lesson(%L)', tests.item('l_sdel'))),
    (select count(*) from public.lessons x where x.item_id = tests.item('l_sdel')),
    (select count(*) from public.item_files x where x.item_id = tests.item('f_sdel')),
    (select count(*) from public.assets x where x.item_id = tests.item('l_sdel')),
    cardinality(public.readable_content_objects(array[
      tests.path('pub', 'l_sdel', 'a1-sdel.png'), tests.path('pub', 'f_sdel', 'a1-doc.pdf')])));
end;
$$;
grant execute on function tests.sdel_observe() to anon, authenticated;

select tests.login('visitor');
select is(tests.sdel_observe(), 'get=not_found lessons=0 files=0 assets=0 readable=0',
  'visitor: mục đã xoá mềm không đọc được (get_lesson, 3 bảng, file R2)');
reset role;
select tests.login('anon_fresh');
select is(tests.sdel_observe(), 'get=not_found lessons=0 files=0 assets=0 readable=0',
  'anon_fresh: mục đã xoá mềm không đọc được');
reset role;
select tests.login('member');
select is(tests.sdel_observe(), 'get=not_found lessons=0 files=0 assets=0 readable=0',
  'member: mục đã xoá mềm không đọc được');
select is(tests.try_json(format('select public.get_lesson(%L)', tests.item('l_pub'))) -> 'assets'
            @> '[{"name": "sdel-pub.png"}]'::jsonb, false,
  'member: get_lesson không trả asset của mục đã xoá mềm');
reset role;
select tests.login('admin');
select is(tests.sdel_observe(), 'get=ok lessons=1 files=1 assets=1 readable=2',
  'admin: vẫn thấy mục đã xoá mềm (khôi phục được)');
reset role;

-- get_lesson: hình dạng kết quả ------------------------------------------------------------

select tests.login('anon_unlocked');
select is(
  (select jsonb_agg(e ->> 'name' order by e ->> 'name') from jsonb_array_elements(
     tests.try_json(format('select public.get_lesson(%L)', tests.item('l_pw'))) -> 'assets') e),
  '["item-pw.webp", "shared-pw.png"]'::jsonb,
  'get_lesson: asset theo tên trong thân bài, chỉ trong cùng không gian, bỏ tên chưa có');
select is(
  tests.try_json(format('select public.get_lesson(%L)', tests.item('l_pw'))) #>> '{assets,1,storage_path}',
  tests.path('pw', null, 'a1-shared.png'), 'get_lesson: trả đường dẫn R2 tương đối');
select ok(
  tests.try_json(format('select public.get_lesson(%L)', tests.item('l_pw')))
    ?& array['item_id', 'space_id', 'title', 'summary', 'body_md', 'layout', 'tags', 'toc',
             'reading_minutes', 'source', 'updated_at', 'assets'],
  'get_lesson: đủ khoá');
reset role;

select tests.login('member');
select is(tests.err(format('select public.get_lesson(%L)', tests.item('q_w'))), 'not_found',
  'get_lesson trên mục quiz = not_found');
select is(tests.err(format('select public.get_lesson(%L)', gen_random_uuid())), 'not_found',
  'get_lesson id không có = not_found');
select is(tests.err('select public.get_lesson(null)'), 'not_found', 'get_lesson null = not_found');
reset role;

-- Quyền ghi --------------------------------------------------------------------------------

create table tests.wobserved (who text, sp text, result text);
grant insert on tests.wobserved to anon, authenticated;

create function tests.wsnapshot(p_who text) returns void language plpgsql as $$
begin
  perform tests.login(p_who);
  insert into tests.wobserved select p_who, s, tests.write_probe(s) from unnest(array['pub', 'mem']) s;
  reset role;
end;
$$;
grant execute on function tests.wsnapshot(text) to anon, authenticated;

select tests.wsnapshot(name) from tests.who where name <> 'admin';

select is(o.result, tests.write_expect(o.who, o.sp), format('Ghi qua RPC: %s × %s', o.who, o.sp))
from tests.wobserved o order by o.who, o.sp;

select is((select l.layout from public.lessons l where l.item_id = tests.item('l_pub')), 'flow',
  'Không ai trong số trên đổi được bài học');
select is((select count(*)::int from public.assets where name in ('probe.png', 'doi-ten.png')), 0,
  'Không ai trong số trên tạo / đổi tên được asset');
select is((select count(*)::int from public.assets where name like 'item-%'), 5,
  'Không ai trong số trên xoá được asset');

create function tests.direct_expect() returns text language sql immutable as $$
  select 'lu=permission denied for table lessons li=permission denied for table lessons '
         'fi=permission denied for table item_files fu=permission denied for table item_files '
         'fd=permission denied for table item_files ai=permission denied for table assets '
         'au=permission denied for table assets ad=permission denied for table assets';
$$;

grant execute on function tests.direct_expect() to anon, authenticated;

select tests.login('visitor');
select is(tests.direct_probe(), tests.direct_expect(), 'Ghi thẳng: visitor bị từ chối');
reset role;
select tests.login('member');
select is(tests.direct_probe(), tests.direct_expect(), 'Ghi thẳng: member bị từ chối');
reset role;
select tests.login('admin');
select is(tests.direct_probe(), tests.direct_expect(), 'Ghi thẳng: admin cũng bị từ chối (chỉ RPC)');
reset role;

-- save_lesson ------------------------------------------------------------------------------

create function tests.save(p_item text, p_lesson jsonb) returns text language sql as $$
  select tests.reason(format('select public.save_lesson(%L, %L::jsonb)', tests.item(p_item), p_lesson));
$$;
grant execute on function tests.save(text, jsonb) to authenticated;

select tests.login('admin');

select is(
  tests.try_json(format('select public.save_lesson(%L, %L::jsonb)', tests.item('l_w'), jsonb_build_object(
    'body_md', E'## Câu 1\n\nNội dung ![h](asset:hinh.png)\n\n### Ý a\n',
    'toc', '[{"depth":2,"text":"Câu 1","slug":"cau-1","extra":1},{"depth":3,"text":"Ý a","slug":"y-a"}]'::jsonb,
    'reading_minutes', 1,
    'tags', '[" đề thi ", "lưu đồ", "đề thi"]'::jsonb,
    'title', '  Giải đề 1  ',
    'summary', 'Lời giải chi tiết',
    'layout', 'paged',
    'source', '{"via":"ai-paste","template":"lesson-convert","templateVersion":2,"bad":"x"}'::jsonb)))
    - 'updated_at',
  '{"item_id": null, "toc": [{"depth":2,"text":"Câu 1","slug":"cau-1"},{"depth":3,"text":"Ý a","slug":"y-a"}],
    "reading_minutes": 1, "tags": ["đề thi", "lưu đồ"]}'::jsonb || jsonb_build_object('item_id', tests.item('l_w')),
  'save_lesson: lưu, chuẩn hoá toc (bỏ khoá lạ) và thẻ (cắt khoảng trắng, bỏ trùng)');
select is((select i.title || ' | ' || i.summary from public.items i where i.id = tests.item('l_w')),
  'Giải đề 1 | Lời giải chi tiết', 'save_lesson: title / summary ghi vào items');
select is((tests.lesson('l_w')).layout, 'paged', 'save_lesson: layout');
select is((tests.lesson('l_w')).source - 'importedAt',
  '{"format":"svlf","version":1,"via":"ai-paste","template":"lesson-convert","templateVersion":2}'::jsonb,
  'save_lesson: source chỉ giữ khoá hợp lệ');
select is(tests.try_json(format('select public.get_lesson(%L)', tests.item('l_w'))) #>> '{source,format}',
  'svlf', 'admin: get_lesson có source');

-- Lưu một phần: chỉ đổi khoá được gửi.
select is(tests.save('l_w', '{"layout":"flow"}'), 'ok', 'save_lesson: chỉ layout');
select is((tests.lesson('l_w')).body_md, E'## Câu 1\n\nNội dung ![h](asset:hinh.png)\n\n### Ý a\n',
  'save_lesson một phần giữ thân bài');
select is(jsonb_array_length((tests.lesson('l_w')).toc), 2, 'save_lesson một phần giữ toc');
select is(tests.save('l_w', '{"summary":null}'), 'ok', 'save_lesson: summary null');
select is((select i.summary from public.items i where i.id = tests.item('l_w')), null, 'summary null xoá tóm tắt');
select is(tests.save('l_w', '{"source":null}'), 'ok', 'save_lesson: source null');
select is((tests.lesson('l_w')).source, null, 'source null xoá nguồn');
select is(tests.save('l_w', '{"source":{"via":"hack","templateVersion":"2"}}'), 'ok',
  'save_lesson: source lạ không báo lỗi');
select is((tests.lesson('l_w')).source - 'importedAt', '{"format":"svlf","version":1}'::jsonb,
  'source lạ: chỉ còn format / version');

-- base_updated_at (khoá lạc quan).
select is(tests.save('l_w', jsonb_build_object('layout', 'flow', 'base_updated_at', (tests.lesson('l_w')).updated_at)),
  'ok', 'save_lesson: base_updated_at khớp');
select is(tests.save('l_w', '{"layout":"paged","base_updated_at":"2000-01-01T00:00:00Z"}'),
  'edit_conflict', 'save_lesson: base_updated_at cũ = edit_conflict');
select is((tests.lesson('l_w')).layout, 'flow', 'edit_conflict không ghi gì');
select is(tests.save('l_w', '{"base_updated_at":"hôm qua"}'), 'invalid_input:base_updated_at',
  'save_lesson: base_updated_at sai dạng');
select is(tests.save('l_w', '{"base_updated_at":12}'), 'invalid_input:base_updated_at',
  'save_lesson: base_updated_at không phải chuỗi');

-- Kiểm dữ liệu.
select is(tests.reason(format('select public.save_lesson(%L, %L::jsonb)', tests.item('l_w'), '[]')),
  'invalid_input:not_object', 'save_lesson: không phải object');
select is(tests.save('l_w', '{"foo":1}'), 'invalid_input:unknown_key:foo', 'save_lesson: khoá lạ');
select is(tests.save('l_w', '{"body_md":"x"}'), 'invalid_input:toc', 'save_lesson: thân bài thiếu toc');
select is(tests.save('l_w', '{"body_md":"x","toc":[]}'), 'invalid_input:toc',
  'save_lesson: thân bài thiếu reading_minutes');
select is(tests.save('l_w', '{"body_md":1,"toc":[],"reading_minutes":0}'), 'invalid_input:body_md',
  'save_lesson: body_md không phải chuỗi');
select is(tests.save('l_w', jsonb_build_object('body_md', repeat('a', 500001), 'toc', '[]'::jsonb, 'reading_minutes', 1)),
  'invalid_lesson:body', 'save_lesson: thân bài quá 500000 ký tự');
select is(tests.save('l_w', jsonb_build_object('body_md', repeat('a', 500000), 'toc', '[]'::jsonb, 'reading_minutes', 1)),
  'ok', 'save_lesson: thân bài đúng 500000 ký tự');
select is(tests.save('l_w', '{"toc":{"a":1}}'), 'invalid_input:toc', 'save_lesson: toc không phải mảng');
select is(tests.save('l_w', '{"toc":[{"depth":7,"text":"A","slug":"a"}]}'), 'invalid_lesson:toc', 'toc: depth ngoài 1–6');
select is(tests.save('l_w', '{"toc":[{"depth":"2","text":"A","slug":"a"}]}'), 'invalid_lesson:toc', 'toc: depth là chuỗi');
select is(tests.save('l_w', '{"toc":[{"depth":2,"text":"  ","slug":"a"}]}'), 'invalid_lesson:toc', 'toc: text rỗng');
select is(tests.save('l_w', '{"toc":[{"depth":2,"text":"A","slug":"Câu-1"}]}'), 'invalid_lesson:toc', 'toc: slug sai dạng');
select is(tests.save('l_w', '{"toc":[{"depth":2,"text":"A","slug":"a"},{"depth":3,"text":"B","slug":"a"}]}'),
  'invalid_lesson:toc', 'toc: slug trùng');
select is(tests.save('l_w', '{"toc":["a"]}'), 'invalid_lesson:toc', 'toc: phần tử không phải object');
select is(tests.save('l_w', jsonb_build_object('toc', (select jsonb_agg(jsonb_build_object('depth', 2, 'text', 'A', 'slug', 'a-' || g))
                                                       from generate_series(1, 1001) g))),
  'invalid_lesson:toc', 'toc: quá 1000 mục');
select is(tests.save('l_w', '{"layout":"grid"}'), 'invalid_lesson:layout', 'save_lesson: layout lạ');
select is(tests.save('l_w', '{"layout":1}'), 'invalid_input:layout', 'save_lesson: layout không phải chuỗi');
select is(tests.save('l_w', '{"tags":"a"}'), 'invalid_input:tags', 'save_lesson: tags không phải mảng');
select is(tests.save('l_w', '{"tags":[1]}'), 'invalid_input:tags', 'save_lesson: thẻ không phải chuỗi');
select is(tests.save('l_w', jsonb_build_object('tags', jsonb_build_array(repeat('x', 51)))), 'invalid_lesson:tags',
  'save_lesson: thẻ quá 50 ký tự');
select is(tests.save('l_w', jsonb_build_object('tags', (select jsonb_agg('t' || g) from generate_series(1, 21) g))),
  'invalid_lesson:tags', 'save_lesson: quá 20 thẻ');
select is(tests.save('l_w', '{"tags":[" "]}'), 'invalid_lesson:tags', 'save_lesson: thẻ rỗng');
select is(tests.save('l_w', '{"reading_minutes":-1}'), 'invalid_input:reading_minutes', 'reading_minutes âm');
select is(tests.save('l_w', '{"reading_minutes":1.5}'), 'invalid_input:reading_minutes', 'reading_minutes không nguyên');
select is(tests.save('l_w', '{"reading_minutes":"3"}'), 'invalid_input:reading_minutes', 'reading_minutes là chuỗi');
select is(tests.save('l_w', '{"reading_minutes":20000}'), 'invalid_lesson:reading_minutes', 'reading_minutes quá 10000');
select is(tests.save('l_w', '{"title":"  "}'), 'invalid_input:title', 'save_lesson: title rỗng');
select is(tests.save('l_w', jsonb_build_object('title', repeat('x', 201))), 'invalid_input:title', 'save_lesson: title quá dài');
select is(tests.save('l_w', '{"title":null}'), 'invalid_input:title', 'save_lesson: title null');
select is(tests.save('l_w', jsonb_build_object('summary', repeat('x', 501))), 'invalid_input:summary', 'save_lesson: summary quá dài');
select is(tests.save('l_w', '{"summary":3}'), 'invalid_input:summary', 'save_lesson: summary không phải chuỗi');
select is(tests.save('l_w', '{"source":"ai"}'), 'invalid_input:source', 'save_lesson: source không phải object');
select is(tests.save('q_w', '{"layout":"flow"}'), 'not_found', 'save_lesson trên mục quiz = not_found');
select is(tests.reason(format('select public.save_lesson(%L, %L::jsonb)', gen_random_uuid(), '{}')),
  'not_found', 'save_lesson id không có = not_found');
select is(tests.save('l_draft', '{"layout":"paged"}'), 'ok', 'admin sửa được bài học nháp');

reset role;

-- Trigger lessons cho đường ghi khác RPC (postgres / service_role).
select is(tests.reason(format('update public.lessons set toc = %L where item_id = %L',
                              '[{"depth":2,"text":"A"}]', tests.item('l_w'))),
  'invalid_lesson:toc', 'Trigger lessons kiểm toc cả khi ghi thẳng bằng postgres');

-- set_item_file ------------------------------------------------------------------------------

create function tests.setf(p_item text, p_file jsonb) returns text language sql as $$
  select tests.reason(format('select public.set_item_file(%L, %L::jsonb)', tests.item(p_item), p_file));
$$;
grant execute on function tests.setf(text, jsonb) to authenticated;

create function tests.pdf(p_item text, p_file text, p_extra jsonb default '{}') returns jsonb
language sql stable as $$
  select jsonb_build_object('storage_path', tests.path('pub', p_item, p_file), 'mime', 'application/pdf',
                            'size_bytes', 2048) || p_extra;
$$;
grant execute on function tests.pdf(text, text, jsonb) to authenticated;

select tests.login('admin');

select is(
  tests.try_json(format('select public.set_item_file(%L, %L::jsonb)', tests.item('f_w'),
    tests.pdf('f_w', 'a1-de-thi.pdf', '{"original_name":" Đề thi.pdf ","sha256":"%s","page_count":12}'::jsonb
                                      || jsonb_build_object('sha256', repeat('ab', 32)))))
    -> 'previous_path',
  'null'::jsonb, 'set_item_file: gắn file đầu tiên, previous_path null');
select is((tests.file('f_w')).original_name || ' ' || (tests.file('f_w')).page_count || ' ' || (tests.file('f_w')).allow_download,
  'Đề thi.pdf 12 true', 'set_item_file: original_name cắt khoảng trắng, page_count, allow_download mặc định true');
select is(tests.setf('f_w', '{"allow_download":false}'), 'ok', 'set_item_file: chỉ đổi allow_download');
select is((tests.file('f_w')).allow_download::text || ' ' || (tests.file('f_w')).storage_path,
  'false ' || tests.path('pub', 'f_w', 'a1-de-thi.pdf'), 'Đổi allow_download giữ nguyên file');
select is(
  tests.try_json(format('select public.set_item_file(%L, %L::jsonb)', tests.item('f_w'),
    tests.pdf('f_w', 'a2-de-thi-v2.pdf'))) ->> 'previous_path',
  tests.path('pub', 'f_w', 'a1-de-thi.pdf'), 'set_item_file: thay file trả previous_path');
select is((tests.file('f_w')).allow_download::text || ' ' || coalesce((tests.file('f_w')).page_count::text, 'null')
          || ' ' || coalesce((tests.file('f_w')).sha256, 'null'),
  'false null null', 'Thay file: giữ allow_download, các trường không gửi thành null');
select is(
  tests.try_json(format('select public.set_item_file(%L, %L::jsonb)', tests.item('f_w'),
    tests.pdf('f_w', 'a2-de-thi-v2.pdf'))) -> 'previous_path',
  'null'::jsonb, 'Gắn lại cùng đường dẫn: previous_path null');
select is(tests.setf('h_w', jsonb_build_object('storage_path', tests.path('pub', 'h_w', 'a1-trang.html'),
                                                'mime', 'text/html', 'size_bytes', 5000)),
  'ok', 'set_item_file: mục html');

select is(tests.setf('f_w', tests.pdf('f_w', 'a3.pdf', '{"mime":"text/html"}')), 'invalid_file:mime', 'pdf phải application/pdf');
select is(tests.setf('h_w', jsonb_build_object('storage_path', tests.path('pub', 'h_w', 'a2.html'),
                                                'mime', 'application/pdf', 'size_bytes', 5)),
  'invalid_file:mime', 'html phải text/html');
select is(tests.setf('f_w', tests.pdf('f_pub', 'a3.pdf')), 'invalid_file:storage_path', 'Đường dẫn của mục khác');
select is(tests.setf('f_w', jsonb_build_object('storage_path', tests.path('oth', 'f_w', 'a3.pdf'),
                                                'mime', 'application/pdf', 'size_bytes', 5)),
  'invalid_file:storage_path', 'Đường dẫn của không gian khác');
select is(tests.setf('f_w', tests.pdf('f_w', 'a3.pdf') || jsonb_build_object('storage_path', tests.path('pub', 'f_w', 'x/a3.pdf'))),
  'invalid_file:storage_path', 'Đường dẫn quá ba đoạn');
select is(tests.setf('f_w', tests.pdf('f_w', 'a3.pdf') || jsonb_build_object('storage_path', tests.path('pub', 'f_w', '..'))),
  'invalid_file:storage_path', 'Đường dẫn có ..');
select is(tests.setf('f_w', tests.pdf('f_w', 'a3.pdf', '{"size_bytes":52428801}')), 'invalid_file:size_bytes', 'pdf quá 50 MiB');
select is(tests.setf('f_w', tests.pdf('f_w', 'a3.pdf', '{"size_bytes":0}')), 'invalid_file:size_bytes', 'size_bytes = 0');
select is(tests.setf('h_w', jsonb_build_object('storage_path', tests.path('pub', 'h_w', 'a2.html'),
                                                'mime', 'text/html', 'size_bytes', 10485761)),
  'invalid_file:size_bytes', 'html quá 10 MiB');
select is(tests.setf('h_w', jsonb_build_object('storage_path', tests.path('pub', 'h_w', 'a2.html'),
                                                'mime', 'text/html', 'size_bytes', 5, 'page_count', 2)),
  'invalid_file:page_count', 'html không có page_count');
select is(tests.setf('f_w', tests.pdf('f_w', 'a3.pdf', '{"page_count":0}')), 'invalid_file:page_count', 'page_count = 0');
select is(tests.setf('f_w', tests.pdf('f_w', 'a3.pdf', '{"sha256":"ABC"}')), 'invalid_file:sha256', 'sha256 sai dạng');
select is(tests.setf('f_w', tests.pdf('f_w', 'a3.pdf', jsonb_build_object('original_name', repeat('x', 256)))),
  'invalid_file:original_name', 'original_name quá 255 ký tự');
select is(tests.setf('f_w', jsonb_build_object('storage_path', tests.path('pub', 'f_w', 'a3.pdf'), 'size_bytes', 5)),
  'invalid_input:mime', 'Thay file thiếu mime');
select is(tests.setf('f_w', jsonb_build_object('storage_path', tests.path('pub', 'f_w', 'a3.pdf'), 'mime', 'application/pdf')),
  'invalid_input:size_bytes', 'Thay file thiếu size_bytes');
select is(tests.setf('f_w', tests.pdf('f_w', 'a3.pdf', '{"size_bytes":"5"}')), 'invalid_input:size_bytes', 'size_bytes là chuỗi');
select is(tests.setf('f_w', tests.pdf('f_w', 'a3.pdf', '{"size_bytes":1.5}')), 'invalid_input:size_bytes', 'size_bytes không nguyên');
select is(tests.setf('f_w', tests.pdf('f_w', 'a3.pdf', '{"page_count":"2"}')), 'invalid_input:page_count', 'page_count là chuỗi');
select is(tests.setf('f_w', tests.pdf('f_w', 'a3.pdf', '{"allow_download":"yes"}')), 'invalid_input:allow_download', 'allow_download không phải boolean');
select is(tests.setf('f_w', '{"storage_path":null}'), 'invalid_input:storage_path', 'storage_path null');
select is(tests.setf('f_w', '{"mime":"application/pdf"}'), 'invalid_input:storage_path', 'Đổi mime mà không thay file');
select is(tests.setf('f_w', '{"x":1}'), 'invalid_input:unknown_key:x', 'set_item_file: khoá lạ');
select is(tests.setf('f_w', '"a"'), 'invalid_input:not_object', 'set_item_file: không phải object');
select is(tests.setf('h_w', '{"allow_download":true}'), 'ok', 'set_item_file: sửa thuộc tính mục html đã có file');
select is(tests.setf('l_w', tests.pdf('l_w', 'a1.pdf')), 'item_type_mismatch', 'set_item_file trên mục lesson');
select is(tests.setf('q_w', '{"allow_download":true}'), 'invalid_input:storage_path',
  'set_item_file trên mục quiz chưa có đề PDF (024 cho quiz gắn đề): thiếu storage_path');
select is(tests.reason(format('select public.set_item_file(%L, %L::jsonb)', gen_random_uuid(), '{}')),
  'not_found', 'set_item_file id không có = not_found');
select is((tests.file('f_w')).storage_path, tests.path('pub', 'f_w', 'a2-de-thi-v2.pdf'), 'Lần gọi lỗi không đổi file');

-- Gắn file vào mục pdf mới chưa có file: chỉ thuộc tính = invalid_input.
select is(tests.reason(format('select public.set_item_file(%L, %L::jsonb)',
  (select id from public.items where space_id = tests.space('pub') and slug = 'f-w'), '{}')), 'ok',
  'set_item_file {} trên mục đã có file: không đổi gì');
reset role;

insert into public.items (space_id, type, slug, title, status)
values (tests.space('pub'), 'pdf', 'pdf-trong', 'PDF chưa có file', 'published');
select tests.login('admin');
select is(tests.reason(format('select public.set_item_file(%L, %L::jsonb)',
  (select id from public.items where space_id = tests.space('pub') and slug = 'pdf-trong'), '{"allow_download":false}')),
  'invalid_input:storage_path', 'Mục chưa có file: phải gửi storage_path');
reset role;

-- register_asset / rename_asset / delete_assets ----------------------------------------------

create function tests.reg(p_sp text, p_asset jsonb) returns text language sql as $$
  select tests.reason(format('select public.register_asset(%L, %L::jsonb)', tests.space(p_sp), p_asset));
$$;
grant execute on function tests.reg(text, jsonb) to authenticated;

create function tests.img(p_name text, p_item text, p_file text, p_extra jsonb default '{}') returns jsonb
language sql stable as $$
  select jsonb_build_object('name', p_name, 'storage_path', tests.path('pub', p_item, p_file),
                            'mime', 'image/webp', 'size_bytes', 500,
                            'item_id', tests.item(p_item)) || p_extra;
$$;
grant execute on function tests.img(text, text, text, jsonb) to authenticated;

select tests.login('admin');

select is(
  tests.try_json(format('select public.register_asset(%L, %L::jsonb)', tests.space('pub'),
    tests.img('so-do-khoi.webp', null, 'a1-so-do-khoi.webp', '{"width":800,"height":600}'::jsonb
              || jsonb_build_object('sha256', repeat('0f', 32))))) - 'id' - 'created_at' - 'updated_at',
  jsonb_build_object('space_id', tests.space('pub'), 'item_id', null, 'name', 'so-do-khoi.webp',
    'storage_path', tests.path('pub', null, 'a1-so-do-khoi.webp'), 'mime', 'image/webp',
    'size_bytes', 500, 'width', 800, 'height', 600, 'sha256', repeat('0f', 32),
    'created_by', tests.uid('admin')),
  'register_asset: asset dùng chung, created_by = người gọi');
select is(tests.reg('pub', tests.img('hinh.png', 'l_w', 'a1-hinh.png', '{"mime":"image/png"}')), 'ok',
  'register_asset: asset gắn với bài học');
select is(tests.reg('pub', tests.img('hinh.png', null, 'a2-hinh.png')), 'asset_name_taken', 'Tên trùng trong không gian');
select is(tests.reg('pub', tests.img('hinh-2.png', 'l_w', 'a1-hinh.png')), 'asset_path_taken', 'Đường dẫn đã đăng ký');
-- Một đường dẫn R2 không thuộc cả item_files lẫn assets (xoá dòng này sẽ xoá file của dòng kia).
select is(tests.reg('pub', tests.img('trung-pdf.png', 'f_w', 'a2-de-thi-v2.pdf', '{"mime":"image/png"}')),
  'asset_path_taken', 'register_asset: đường dẫn đang là file của mục pdf');
select is(tests.reg('pub', tests.img('anh-cua-pdf.png', 'f_w', 'a9-anh.png', '{"mime":"image/png"}')), 'ok',
  'register_asset: ảnh gắn với mục pdf, đường dẫn riêng');
select is(tests.setf('f_w', tests.pdf('f_w', 'a9-anh.png')), 'invalid_file:storage_path',
  'set_item_file: đường dẫn đang là của asset');
select is((tests.file('f_w')).storage_path, tests.path('pub', 'f_w', 'a2-de-thi-v2.pdf'),
  'set_item_file lỗi đường dẫn trùng asset: giữ file cũ');
reset role;
select is(tests.err(format('insert into public.assets (space_id, item_id, name, storage_path, mime, size_bytes) values (%L, %L, %L, %L, %L, 1)',
                           tests.space('pub'), tests.item('f_pub'), 'trung-2.png', tests.path('pub', 'f_pub', 'a1-doc.pdf'), 'image/png')),
  'asset_path_taken', 'Trigger chặn cả đường ghi khác RPC (postgres)');
select is(tests.reason(format('update public.item_files set storage_path = %L where item_id = %L',
                              tests.path('pub', 'f_w', 'a9-anh.png'), tests.item('f_w'))),
  'invalid_file:storage_path', 'item_files không lấy được đường dẫn của asset (postgres)');
select tests.login('admin');
select is(tests.reg('oth', jsonb_build_object('name', 'hinh.png', 'storage_path', tests.path('oth', null, 'a1-hinh.png'),
                                              'mime', 'image/png', 'size_bytes', 5)),
  'ok', 'Cùng tên ở không gian khác thì được');
select is(tests.reg('pub', tests.img('Hinh.PNG', null, 'a3.png')), 'invalid_asset:name', 'Tên có chữ hoa');
select is(tests.reg('pub', tests.img('hinh.', null, 'a3.png')), 'invalid_asset:name', 'Tên kết thúc bằng dấu chấm');
select is(tests.reg('pub', tests.img('hình.png', null, 'a3.png')), 'invalid_asset:name', 'Tên có dấu');
select is(tests.reg('pub', tests.img(repeat('a', 121), null, 'a3.png')), 'invalid_asset:name', 'Tên quá 120 ký tự');
select is(tests.reg('pub', tests.img('a3.png', 'l_oth', 'a3.png')), 'invalid_asset:item', 'Mục của không gian khác');
select is(tests.reg('pub', tests.img('a3.png', 'l_w', 'a3.png') || '{"item_id":null}'), 'invalid_asset:storage_path',
  'item_id null nhưng đường dẫn nằm trong thư mục mục');
select is(tests.reg('pub', tests.img('a3.png', null, 'a3.png') || jsonb_build_object('item_id', tests.item('l_w'))),
  'invalid_asset:storage_path', 'Có item_id nhưng đường dẫn ở _shared');
select is(tests.reg('pub', tests.img('a3.png', null, 'a3.png') || jsonb_build_object('storage_path', tests.path('oth', null, 'a3.png'))),
  'invalid_asset:storage_path', 'Đường dẫn của không gian khác');
select is(tests.reg('pub', tests.img('a3.svg', null, 'a3.svg', '{"mime":"image/svg+xml"}')), 'invalid_asset:mime', 'SVG không được');
select is(tests.reg('pub', tests.img('a3.html', null, 'a3.html', '{"mime":"text/html"}')), 'invalid_asset:mime', 'HTML không phải asset');
select is(tests.reg('pub', tests.img('a3.pdf', null, 'a3.pdf', '{"mime":"application/pdf"}')), 'ok', 'PDF nhỏ làm asset được');
select is(tests.reg('pub', tests.img('a4.png', null, 'a4.png', '{"size_bytes":10485761}')), 'invalid_asset:size_bytes', 'Asset quá 10 MiB');
select is(tests.reg('pub', tests.img('a4.png', null, 'a4.png', '{"width":0}')), 'invalid_asset:dimensions', 'width = 0');
select is(tests.reg('pub', tests.img('a4.png', null, 'a4.png', '{"height":20001}')), 'invalid_asset:dimensions', 'height quá lớn');
select is(tests.reg('pub', tests.img('a4.png', null, 'a4.png', '{"sha256":"xyz"}')), 'invalid_asset:sha256', 'sha256 sai dạng');
select is(tests.reg('pub', tests.img('a4.png', null, 'a4.png', '{"item_id":"abc"}')), 'invalid_input:item_id', 'item_id không phải uuid');
select is(tests.reg('pub', tests.img('a4.png', null, 'a4.png', '{"item_id":5}')), 'invalid_input:item_id', 'item_id là số');
select is(tests.reg('pub', tests.img('a4.png', null, 'a4.png', '{"size_bytes":"5"}')), 'invalid_input:size_bytes', 'size_bytes là chuỗi');
select is(tests.reg('pub', tests.img('a4.png', null, 'a4.png', '{"width":"5"}')), 'invalid_input:width', 'width là chuỗi');
select is(tests.reg('pub', tests.img('a4.png', null, 'a4.png', '{"height":1.5}')), 'invalid_input:height', 'height không nguyên');
select is(tests.reg('pub', tests.img('a4.png', null, 'a4.png', '{"sha256":1}')), 'invalid_input:sha256', 'sha256 là số');
select is(tests.reg('pub', tests.img('a4.png', null, 'a4.png') - 'name'), 'invalid_input:name', 'Thiếu name');
select is(tests.reg('pub', tests.img('a4.png', null, 'a4.png') - 'storage_path'), 'invalid_input:storage_path', 'Thiếu storage_path');
select is(tests.reg('pub', tests.img('a4.png', null, 'a4.png') - 'mime'), 'invalid_input:mime', 'Thiếu mime');
select is(tests.reg('pub', tests.img('a4.png', null, 'a4.png', '{"x":1}')), 'invalid_input:unknown_key:x', 'register_asset: khoá lạ');
select is(tests.reg('pub', '[]'), 'invalid_input:not_object', 'register_asset: không phải object');
select is(tests.reason(format('select public.register_asset(%L, %L::jsonb)', gen_random_uuid(), '{}')),
  'not_found', 'register_asset không gian không có = not_found');
select is(tests.reg('dsp', jsonb_build_object('name', 'nhap.png', 'storage_path', tests.path('dsp', null, 'a1-nhap.png'),
                                              'mime', 'image/png', 'size_bytes', 5)),
  'ok', 'admin đăng ký asset ở không gian nháp');

-- get_lesson trả asset vừa đăng ký mà thân bài gọi tới (asset:hinh.png gắn với l_w).
select is(tests.save('l_w', jsonb_build_object('body_md', 'Xem ![h](asset:hinh.png) và asset:so-do-khoi.webp.',
                                               'toc', '[]'::jsonb, 'reading_minutes', 1)), 'ok',
  'Lưu thân bài gọi asset vừa đăng ký');
select is(
  (select jsonb_agg(e ->> 'name' order by e ->> 'name') from jsonb_array_elements(
     tests.try_json(format('select public.get_lesson(%L)', tests.item('l_w'))) -> 'assets') e),
  '["hinh.png", "so-do-khoi.webp"]'::jsonb, 'get_lesson: asset của bài + asset dùng chung, bỏ dấu chấm cuối');

-- rename_asset
select is(tests.try_json(format('select public.rename_asset(%L, %L)', tests.asset('pub', 'hinh.png'), 'hinh-1.png'))
            - 'id', '{"name":"hinh-1.png","old_name":"hinh.png"}'::jsonb, 'rename_asset: trả tên cũ / mới');
select is(tests.reason(format('select public.rename_asset(%L, %L)', tests.asset('pub', 'hinh-1.png'), 'so-do-khoi.webp')),
  'asset_name_taken', 'rename_asset: tên đã có');
select is(tests.reason(format('select public.rename_asset(%L, %L)', tests.asset('pub', 'hinh-1.png'), 'Hinh 1.png')),
  'invalid_asset:name', 'rename_asset: tên sai dạng');
select is(tests.reason(format('select public.rename_asset(%L, null)', tests.asset('pub', 'hinh-1.png'))),
  'invalid_input:name', 'rename_asset: tên null');
select is(tests.reason(format('select public.rename_asset(%L, %L)', tests.asset('pub', 'hinh-1.png'), 'hinh-1.png')),
  'ok', 'rename_asset: giữ nguyên tên được');
select is(tests.reason(format('select public.rename_asset(%L, %L)', gen_random_uuid(), 'x.png')),
  'not_found', 'rename_asset id không có = not_found');

-- delete_assets
select is(tests.reason('select public.delete_assets(array[]::uuid[])'), 'invalid_input:ids', 'delete_assets: mảng rỗng');
select is(tests.reason('select public.delete_assets(null)'), 'invalid_input:ids', 'delete_assets: null');
select is(tests.reason(format('select public.delete_assets(array[%L, null]::uuid[])', tests.asset('pub', 'a3.pdf'))),
  'invalid_input:ids', 'delete_assets: có phần tử null');
select is(tests.reason(format('select public.delete_assets(array[%L, %L]::uuid[])', tests.asset('pub', 'a3.pdf'), gen_random_uuid())),
  'not_found', 'delete_assets: id không có = not_found, không xoá gì');
select is(tests.asset('pub', 'a3.pdf') is not null, true, 'delete_assets lỗi không xoá asset nào');
select is(tests.try_json(format('select to_jsonb(public.delete_assets(array[%L, %L]::uuid[]))',
                                tests.asset('pub', 'a3.pdf'), tests.asset('oth', 'hinh.png'))),
  to_jsonb((select array_agg(p order by p) from unnest(array[tests.path('pub', null, 'a3.pdf'), tests.path('oth', null, 'a1-hinh.png')]) p)),
  'delete_assets: xoá nhiều không gian một lần, trả đường dẫn R2');
select is(tests.asset('pub', 'a3.pdf'), null, 'Asset đã xoá');

reset role;

-- Không gian 'mem': member xem được nhưng không sửa được; anon_unlocked không thấy 'mem'.
select tests.login('member');
select is(tests.reason(format('select public.rename_asset(%L, %L)', tests.asset('mem', 'item-mem.webp'), 'x.png')),
  'forbidden', 'member: rename_asset ở không gian members = forbidden');
reset role;

-- Cascade khi xoá mục; quyền xoá file R2 của mục đã xoá ----------------------------------------

select tests.login('admin');
-- 022_lockdown: không xoá thẳng bảng items; vào thùng rác rồi xoá vĩnh viễn (015).
select lives_ok(format('select public.trash_item(%L), public.trash_item(%L)', tests.item('l_del'), tests.item('f_del')),
  'Mục lesson và pdf vào thùng rác');
select lives_ok(format('select public.purge_item(%L), public.purge_item(%L)', tests.item('l_del'), tests.item('f_del')),
  'Xoá mục lesson và pdf');
reset role;
select is((select count(*)::int from public.lessons where item_id = tests.item('l_del'))
          + (select count(*)::int from public.item_files where item_id = tests.item('f_del'))
          + (select count(*)::int from public.assets where item_id = tests.item('l_del')), 0,
  'Xoá mục xoá luôn lessons, item_files, asset của mục');
select is(tests.asset('pub', 'shared-pub.png') is not null, true, 'Asset dùng chung còn nguyên');

select tests.login('admin');
select is(public.can_delete_content_object(tests.path('pub', 'l_del', 'a1-del.png')), true,
  'admin: xoá được file của bài học đã xoá (dọn file mồ côi)');
select is(public.can_delete_content_object(tests.path('pub', 'f_del', 'a1-doc.pdf')), true,
  'admin: xoá được file PDF của mục đã xoá');
select is(public.can_read_content_object(tests.path('pub', 'l_del', 'a1-del.png')), false,
  'File của mục đã xoá không ký đọc được nữa');
reset role;
select tests.login('member');
select is(public.can_delete_content_object(tests.path('pub', 'l_del', 'a1-del.png')), false,
  'member: không xoá được file');
reset role;

-- Xoá không gian xoá luôn asset của nó.
delete from public.spaces where id = tests.space('oth');
select is((select count(*)::int from public.assets where space_id = tests.space('oth')), 0,
  'Xoá không gian xoá luôn asset');

select * from finish();
rollback;

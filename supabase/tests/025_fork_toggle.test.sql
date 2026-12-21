-- Batch E · 025_fork_toggle: công tắc "cho phép nhân bản" theo không gian (D-44).
-- Đặc tả: docs/project/baseline/04-access-control.md §8; supabase/migrations/025_fork_toggle.sql.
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
  ('member', tests.new_user('fk-member@test.local')),
  ('owner', tests.new_user('fk-owner@test.local')),
  ('coeditor', tests.new_user('fk-coeditor@test.local')),
  ('admin', tests.new_user('fk-admin@test.local'));
update public.profiles set role = 'editor'
where email in ('fk-owner@test.local', 'fk-coeditor@test.local');
update public.profiles set role = 'admin' where email = 'fk-admin@test.local';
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

-- 'ok' hoặc "thông báo|detail" (lỗi thì savepoint của khối exception huỷ mọi ghi).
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

-- Kết quả RPC giữ lại theo tên để kiểm sau (bằng role postgres).
create table tests.res (name text primary key, val jsonb);
grant select, insert on tests.res to authenticated;

create function tests.keep(p_name text, p_sql text) returns text language plpgsql as $$
declare
  v jsonb;
begin
  execute p_sql into v;
  insert into tests.res values (p_name, v);
  return 'ok';
exception when others then
  return sqlerrm;
end;
$$;

create function tests.new_id(p_name text) returns uuid language sql stable as $$
  select coalesce(val ->> 'item_id', val ->> 'space_id')::uuid from tests.res where name = p_name;
$$;

create table tests.id (name text primary key, id uuid not null default gen_random_uuid());
insert into tests.id (name) select unnest(array['F', 'G', 'H', 'P', 'k', 'g']);
grant select on tests.id to anon, authenticated;

create function tests.id(p_name text) returns uuid language sql stable as $$
  select id from tests.id where name = p_name;
$$;

grant execute on all functions in schema tests to anon, authenticated;

-- Dữ liệu ------------------------------------------------------------------------------
-- F: công khai, xuất bản, chủ = owner, coeditor cùng sửa, member là thành viên xem. Mục: link k.
-- G: của coeditor (riêng tư, nháp; đích chép của coeditor). H: của owner (riêng tư, nháp).
-- P: công khai, xuất bản, của owner, có mục link g (coeditor xem được, không sửa được).

insert into public.spaces (id, slug, title, visibility, status, owner_id) values
  (tests.id('F'), 'fk-f', 'Không gian F', 'public', 'published', tests.uid('owner')),
  (tests.id('G'), 'fk-g', 'Không gian G', 'private', 'draft', tests.uid('coeditor')),
  (tests.id('H'), 'fk-h', 'Không gian H', 'private', 'draft', tests.uid('owner')),
  (tests.id('P'), 'fk-p', 'Không gian P', 'public', 'published', tests.uid('owner'));
insert into public.space_members (space_id, user_id, role) values
  (tests.id('F'), tests.uid('coeditor'), 'editor'),
  (tests.id('F'), tests.uid('member'), 'viewer');
insert into public.items (id, space_id, type, slug, title, status, sort_order, created_by) values
  (tests.id('k'), tests.id('F'), 'link', 'k', 'Link F', 'published', 10, tests.uid('owner')),
  (tests.id('g'), tests.id('P'), 'link', 'g', 'Link P', 'published', 10, tests.uid('owner'));
insert into public.links (item_id, url) values
  (tests.id('k'), 'https://example.com/k'),
  (tests.id('g'), 'https://example.com/g');

-- 1. Cột, hàm ----------------------------------------------------------------------------

select col_not_null('public', 'spaces', 'allow_duplicate', 'spaces.allow_duplicate not null');
select col_default_is('public', 'spaces', 'allow_duplicate', 'false',
  'spaces.allow_duplicate mặc định false');
select is((select bool_or(allow_duplicate) from public.spaces where slug like 'fk-%'), false,
  'Không gian mới: công tắc tắt');
select ok(has_function_privilege('authenticated', 'public.can_duplicate_space(uuid)', 'execute'),
  'authenticated gọi được can_duplicate_space');
select ok(not has_function_privilege('anon', 'public.can_duplicate_space(uuid)', 'execute'),
  'anon không gọi được can_duplicate_space');
select ok(not has_function_privilege('authenticated', 'public.can_duplicate_from(uuid)', 'execute'),
  'can_duplicate_from là hàm nội bộ (không cấp cho authenticated)');
select ok(not has_function_privilege('anon', 'public.can_duplicate_from(uuid)', 'execute'),
  'can_duplicate_from không cấp cho anon');
select is((select count(*)::int from public.app_migrations where id = '025_fork_toggle'), 1,
  'Ghi sổ 025_fork_toggle');

-- 2. Ai đổi được công tắc ----------------------------------------------------------------

select tests.login('coeditor');
select is(tests.errd(format('update public.spaces set allow_duplicate = true where id = %L', tests.id('F'))),
  'forbidden_field|allow_duplicate', 'Người cùng sửa: đổi allow_duplicate bị chặn');
select is(tests.errd(format('update public.spaces set title = %L where id = %L', 'F mới', tests.id('F'))),
  'ok', 'Người cùng sửa: vẫn sửa được tiêu đề');
select is(tests.errd(format('update public.spaces set allow_duplicate = true where id = %L', tests.id('G'))),
  'ok', 'Người cùng sửa: bật được công tắc không gian của chính mình');
reset role;
select is((select allow_duplicate from public.spaces where id = tests.id('F')), false,
  'F vẫn tắt sau lần đổi bị chặn');
update public.spaces set allow_duplicate = false where id = tests.id('G');

select tests.login('member');
select is(tests.errd(format('update public.spaces set allow_duplicate = true where id = %L', tests.id('F'))),
  'ok', 'Người học: UPDATE không khớp dòng nào (RLS), không lỗi');
reset role;
select is((select allow_duplicate from public.spaces where id = tests.id('F')), false,
  'Người học không đổi được công tắc');

select tests.login('admin');
select is(tests.errd(format('update public.spaces set allow_duplicate = true where id = %L', tests.id('H'))),
  'ok', 'Admin: đổi được công tắc không gian của người khác');
reset role;
select is((select allow_duplicate from public.spaces where id = tests.id('H')), true,
  'H đã bật (admin)');
update public.spaces set allow_duplicate = false where id = tests.id('H');

-- 3. Công tắc tắt -----------------------------------------------------------------------

select tests.login('coeditor');
select is(public.can_duplicate_space(tests.id('F')), false, 'Tắt: can_duplicate_space(F) = false cho người cùng sửa');
select is(public.can_duplicate_space(tests.id('G')), true, 'can_duplicate_space(G) = true cho chủ G');
select is(public.can_duplicate_space(tests.id('H')), false, 'can_duplicate_space(H) = false (không sửa được)');
select is(tests.errd(format('select public.duplicate_item(%L, null, %L, %L)', tests.id('k'), 'k-co', 'K co')),
  'forbidden|duplicate_disabled', 'Tắt: người cùng sửa duplicate_item cùng không gian → duplicate_disabled');
select is(tests.errd(format('select public.duplicate_item(%L, %L, %L, %L)', tests.id('k'), tests.id('G'), 'k', 'K')),
  'forbidden|duplicate_disabled', 'Tắt: người cùng sửa duplicate_item sang không gian của mình → duplicate_disabled');
select is(tests.errd(format('select public.duplicate_space(%L, %L, %L)', tests.id('F'), 'fk-f-co', 'F co')),
  'forbidden|duplicate_disabled', 'Tắt: người cùng sửa duplicate_space → duplicate_disabled');
select is(tests.errd(format('select public.duplicate_item(%L, %L, %L, %L)', tests.id('g'), tests.id('G'), 'g', 'G')),
  'forbidden|', 'Không sửa được nguồn (chỉ xem P): forbidden không kèm detail');
reset role;
select is((select count(*)::int from public.items where slug in ('k-co') or (space_id = tests.id('G'))), 0,
  'Tắt: không có bản sao nào được tạo');

select tests.login('member');
select is(public.can_duplicate_space(tests.id('F')), false, 'Người học: can_duplicate_space(F) = false');
select is(tests.errd(format('select public.duplicate_item(%L, null, %L, %L)', tests.id('k'), 'k-m', 'K m')),
  'forbidden|', 'Người học: duplicate_item forbidden không kèm detail');
select is(tests.errd(format('select public.duplicate_space(%L, %L, %L)', tests.id('F'), 'fk-f-m', 'F m')),
  'forbidden|', 'Người học: duplicate_space forbidden không kèm detail');
reset role;

select tests.login('visitor');
select is(tests.errd(format('select public.can_duplicate_space(%L)', tests.id('F'))),
  'permission denied for function can_duplicate_space|', 'Khách: không gọi được can_duplicate_space');
reset role;

select tests.login('owner');
select is(public.can_duplicate_space(tests.id('F')), true, 'Chủ: can_duplicate_space(F) = true khi tắt');
select is(tests.keep('ownSame', format('select public.duplicate_item(%L, null, %L, %L)', tests.id('k'), 'k-own', 'K own')),
  'ok', 'Tắt: chủ duplicate_item cùng không gian');
select is(tests.keep('ownCross', format('select public.duplicate_item(%L, %L, %L, %L)', tests.id('k'), tests.id('H'), 'k', 'K')),
  'ok', 'Tắt: chủ duplicate_item sang không gian khác của mình');
select is(tests.keep('ownSpace', format('select public.duplicate_space(%L, %L, %L)', tests.id('F'), 'fk-f-own', 'F own')),
  'ok', 'Tắt: chủ duplicate_space');
reset role;

select tests.login('admin');
select is(public.can_duplicate_space(tests.id('F')), true, 'Admin: can_duplicate_space(F) = true khi tắt');
select is(public.can_duplicate_space(gen_random_uuid()), false,
  'Admin: can_duplicate_space(không gian không tồn tại) = false');
select is(public.can_duplicate_space(null), false, 'Admin: can_duplicate_space(null) = false');
select is(tests.keep('admSame', format('select public.duplicate_item(%L, null, %L, %L)', tests.id('k'), 'k-adm', 'K adm')),
  'ok', 'Tắt: admin duplicate_item cùng không gian');
select is(tests.keep('admSpace', format('select public.duplicate_space(%L, %L, %L)', tests.id('F'), 'fk-f-adm', 'F adm')),
  'ok', 'Tắt: admin duplicate_space không gian của người khác');
reset role;

select is((select count(*)::int from public.items
           where id in (tests.new_id('ownSame'), tests.new_id('ownCross'), tests.new_id('admSame'))), 3,
  'Ba bản sao mục của chủ / admin');

-- 4. Công tắc bật -----------------------------------------------------------------------

select tests.login('owner');
select is(tests.errd(format('update public.spaces set allow_duplicate = true where id = %L', tests.id('F'))),
  'ok', 'Chủ bật công tắc của F');
reset role;
select is((select allow_duplicate from public.spaces where id = tests.id('F')), true, 'F đã bật');

select tests.login('coeditor');
select is(public.can_duplicate_space(tests.id('F')), true, 'Bật: can_duplicate_space(F) = true cho người cùng sửa');
select is(tests.keep('coSame', format('select public.duplicate_item(%L, null, %L, %L)', tests.id('k'), 'k-co', 'K co')),
  'ok', 'Bật: người cùng sửa duplicate_item cùng không gian');
select is(tests.keep('coCross', format('select public.duplicate_item(%L, %L, %L, %L)', tests.id('k'), tests.id('G'), 'k', 'K')),
  'ok', 'Bật: người cùng sửa duplicate_item sang không gian của mình');
select is(tests.errd(format('select public.duplicate_item(%L, %L, %L, %L)', tests.id('k'), tests.id('P'), 'k', 'K')),
  'forbidden|', 'Bật: đích chỉ xem được (P) vẫn forbidden (đích cần quyền sửa)');
select is(tests.errd(format('select public.duplicate_item(%L, %L, %L, %L)', tests.id('k'), tests.id('H'), 'k', 'K')),
  'not_found|', 'Bật: đích không xem được (H) → not_found');
select is(tests.keep('coSpace', format('select public.duplicate_space(%L, %L, %L)', tests.id('F'), 'fk-f-co', 'F co')),
  'ok', 'Bật: người cùng sửa duplicate_space');
reset role;

select results_eq(
  format($q$ select space_id, status, created_by from public.items where id = %L $q$, tests.new_id('coSame')),
  format($q$ values (%L::uuid, 'draft'::text, %L::uuid) $q$, tests.id('F'), tests.uid('coeditor')),
  'Bản sao cùng không gian: nháp, người tạo = người cùng sửa');
select results_eq(
  format($q$ select space_id from public.items where id = %L $q$, tests.new_id('coCross')),
  format($q$ values (%L::uuid) $q$, tests.id('G')),
  'Bản sao sang G nằm ở G');
select results_eq(
  format($q$ select owner_id, visibility, status, allow_duplicate from public.spaces where id = %L $q$,
         tests.new_id('coSpace')),
  format($q$ values (%L::uuid, 'private'::text, 'draft'::text, false) $q$, tests.uid('coeditor')),
  'Bản sao không gian của người cùng sửa: thuộc họ, riêng tư, nháp, công tắc tắt');

select tests.login('member');
select is(tests.errd(format('select public.duplicate_item(%L, null, %L, %L)', tests.id('k'), 'k-m', 'K m')),
  'forbidden|', 'Bật: người học vẫn không nhân bản được');
reset role;

select tests.login('owner');
select is(tests.keep('ownSpace2', format('select public.duplicate_space(%L, %L, %L)', tests.id('F'), 'fk-f-own2', 'F own2')),
  'ok', 'Bật: chủ duplicate_space');
reset role;
select is((select allow_duplicate from public.spaces where id = tests.new_id('ownSpace2')), false,
  'Bản sao không gian không chép công tắc (nguồn bật, bản sao tắt)');
select is((select allow_duplicate from public.spaces where id = tests.new_id('ownSpace')), false,
  'Bản sao không gian lúc tắt: công tắc tắt');

-- 5. Tắt lại: người cùng sửa mất quyền ngay ------------------------------------------------

select tests.login('owner');
select is(tests.errd(format('update public.spaces set allow_duplicate = false where id = %L', tests.id('F'))),
  'ok', 'Chủ tắt công tắc');
reset role;
select tests.login('coeditor');
select is(public.can_duplicate_space(tests.id('F')), false, 'Tắt lại: can_duplicate_space(F) = false');
select is(tests.errd(format('select public.duplicate_item(%L, null, %L, %L)', tests.id('k'), 'k-co2', 'K co2')),
  'forbidden|duplicate_disabled', 'Tắt lại: duplicate_item → duplicate_disabled');
reset role;

select * from finish();
rollback;

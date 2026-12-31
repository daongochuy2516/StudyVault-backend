-- P6-47: hình nền của tài khoản (040_wallpapers, D-78). Tối đa 5 ô mỗi người, chỉ chính chủ đọc (admin
-- cũng không), khách / phiên ẩn danh / tài khoản bị khoá không dùng được, không ghi thẳng vào bảng;
-- quyền file theo đường dẫn {user_id}/{1..5}; xoá tài khoản là xoá theo và admin dọn được file mồ côi.
begin;

create extension if not exists pgtap with schema extensions;

select * from no_plan();

set constraints auth.on_auth_user_created immediate;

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

create function tests.state(p_sql text) returns text language plpgsql as $$
begin
  execute p_sql;
  return 'ok';
exception when others then
  return sqlstate;
end;
$$;

create table tests.who (name text primary key, id uuid, anon boolean not null);
insert into tests.who values
  ('admin', tests.new_user('admin@t.local'), false),
  ('a', tests.new_user('a@t.local'), false),
  ('b', tests.new_user('b@t.local'), false),
  ('locked', tests.new_user('locked@t.local'), false),
  ('guest', tests.new_user(null, true), true);
grant select on tests.who to anon, authenticated;
update public.profiles set role = 'admin' where id = (select id from tests.who where name = 'admin');
update public.profiles set disabled = true where id = (select id from tests.who where name = 'locked');

create function tests.act(p_name text) returns void language plpgsql as $$
declare
  w tests.who;
begin
  execute 'reset role';
  if p_name = 'anon' then
    perform set_config('request.jwt.claims', '{"role":"anon"}', true);
    execute 'set local role anon';
    return;
  end if;
  select * into w from tests.who where name = p_name;
  perform set_config('request.jwt.claims',
    json_build_object('sub', w.id, 'role', 'authenticated', 'is_anonymous', w.anon)::text, true);
  execute 'set local role authenticated';
end;
$$;
grant execute on all functions in schema tests to anon, authenticated;

create function tests.path(p_name text, p_slot text) returns text language sql stable as $$
  select id::text || '/' || p_slot from tests.who where name = p_name;
$$;
grant execute on function tests.path(text, text) to anon, authenticated;

-- Người không phải tài khoản thật ------------------------------------------------------------

select tests.act('anon');
select is(tests.state('select public.my_wallpapers()'), '42501', 'Khách: my_wallpapers bị chặn');
select is(tests.state($$select public.can_read_wallpaper('x/1')$$), '42501',
          'Khách: không gọi được hàm quyền file');

select tests.act('guest');
select is(tests.reason('select public.my_wallpapers()'), 'forbidden:', 'Phiên ẩn danh: forbidden');
select is(tests.reason($$select public.add_wallpaper(1, 'image/webp', 10)$$), 'forbidden:',
          'Phiên ẩn danh: không thêm được');
select ok(not public.can_write_wallpaper(tests.path('guest', '1')),
          'Phiên ẩn danh: không ghi được file dù đúng uid');

select tests.act('locked');
select is(tests.reason('select public.my_wallpapers()'), 'forbidden:', 'Tài khoản bị khoá: forbidden');
select ok(not public.can_read_wallpaper(tests.path('locked', '1')),
          'Tài khoản bị khoá: không đọc được file');

-- Thêm, giới hạn 5 ô -------------------------------------------------------------------------

select tests.act('a');
select is(public.my_wallpapers(),
          '{"wallpapers": [], "active_id": null, "cover": 75, "blur": 0}'::jsonb,
          'Chưa có gì: trạng thái mặc định');
select ok(public.can_write_wallpaper(tests.path('a', '1')), 'Ô trống: ghi được file');
select is(tests.reason($$select public.set_wallpaper_prefs(null, 60, 8)$$), 'ok', 'Đặt độ phủ, độ mờ');

create temp table st as select public.add_wallpaper(1, 'image/webp', 1000) as s;
select is((select s -> 'wallpapers' -> 0 ->> 'id' from st), (select s ->> 'active_id' from st),
          'Thêm ảnh thì dùng luôn ảnh đó');
select is((select (s ->> 'cover')::int from st), 60, 'Thêm ảnh giữ độ phủ đã chọn');
select ok(not public.can_write_wallpaper(tests.path('a', '1')), 'Ô đã có ảnh: không ghi đè được file');
select ok(public.can_read_wallpaper(tests.path('a', '1')), 'Chính chủ đọc được file');
select is(tests.reason($$select public.add_wallpaper(1, 'image/webp', 1000)$$),
          'wallpaper_slot_taken:', 'Ô đã có ảnh: từ chối');

select is(tests.reason(format('select public.add_wallpaper(%s, %L, 1000)', n, 'image/jpeg')), 'ok',
          'Thêm được ô ' || n)
from generate_series(2, 5) as n;
select is(jsonb_array_length(public.my_wallpapers() -> 'wallpapers'), 5, 'Đủ 5 ảnh');
select is(tests.reason($$select public.add_wallpaper(6, 'image/webp', 1000)$$), 'invalid_input:slot',
          'Không có ô thứ 6');
select is(tests.reason($$select public.add_wallpaper(0, 'image/webp', 1000)$$), 'invalid_input:slot',
          'Không có ô 0');
select ok(not public.can_write_wallpaper(tests.path('a', '6')), 'Không ký được file ô thứ 6');

select is(tests.reason($$select public.add_wallpaper(1, 'image/svg+xml', 10)$$), 'invalid_input:mime',
          'Loại file lạ');
select is(tests.reason($$select public.add_wallpaper(1, 'image/webp', 3145729)$$),
          'invalid_input:size_bytes', 'Quá 3 MiB');
select is(tests.reason('select public.set_wallpaper_prefs(null, 10, 0)'), 'invalid_input:cover',
          'Độ phủ ngoài khoảng');
select is(tests.reason('select public.set_wallpaper_prefs(null, 75, 21)'), 'invalid_input:blur',
          'Độ mờ ngoài khoảng');

-- Không ghi thẳng vào bảng -------------------------------------------------------------------

select is(tests.state($$insert into public.user_wallpapers (user_id, slot, mime, size_bytes)
                        values (auth.uid(), 1, 'image/webp', 1)$$), '42501', 'Không insert thẳng');
select is(tests.state('update public.wallpaper_prefs set cover = 30'), '42501', 'Không update thẳng');
select is(tests.state('delete from public.user_wallpapers'), '42501', 'Không delete thẳng');
select is(tests.state('select public.wallpaper_state(auth.uid())'), '42501',
          'Không gọi được wallpaper_state của người bất kỳ');

-- Người khác, admin --------------------------------------------------------------------------

select tests.act('b');
select is((select count(*)::int from public.user_wallpapers), 0, 'Người khác không thấy ảnh');
select is((select count(*)::int from public.wallpaper_prefs), 0, 'Người khác không thấy cài đặt');
select ok(not public.can_read_wallpaper(tests.path('a', '1')), 'Người khác không đọc được file');
select ok(not public.can_write_wallpaper(tests.path('a', '1')), 'Người khác không ghi được file');
select ok(not public.can_delete_wallpaper(tests.path('a', '1')), 'Người khác không xoá được file');
select is(tests.reason(format('select public.set_wallpaper_prefs(%L, 75, 0)',
                              (select s ->> 'active_id' from st))), 'not_found:',
          'Không dùng được ảnh của người khác');
select is(tests.reason(format('select public.remove_wallpaper(%L)',
                              (select s ->> 'active_id' from st))), 'ok',
          'Gỡ id của người khác: không lỗi, không tác dụng');

select tests.act('admin');
select is((select count(*)::int from public.user_wallpapers), 0, 'Admin không thấy ảnh của thành viên');
select ok(not public.can_read_wallpaper(tests.path('a', '1')), 'Admin không đọc được file');
select ok(not public.can_delete_wallpaper(tests.path('a', '1')),
          'Admin không xoá được file của tài khoản còn đó');

-- Đường dẫn sai dạng -------------------------------------------------------------------------

select tests.act('a');
select is(jsonb_array_length(public.my_wallpapers() -> 'wallpapers'), 5, 'Ảnh của a còn nguyên');
select ok(not public.can_read_wallpaper(p), 'Đường dẫn sai dạng: ' || coalesce(p, 'null'))
from unnest(array[
  tests.path('a', '1') || '/x', tests.path('a', '01'), tests.path('a', ''),
  upper(tests.path('a', '1')), '_wallpapers/' || tests.path('a', '1'), '', null
]) as p;
select ok(not public.can_read_content_object('_wallpapers/' || tests.path('a', '1')),
          'Vùng content không mở được hình nền');
select ok(not public.can_delete_content_object('_wallpapers/' || tests.path('a', '1')),
          'Vùng content không xoá được hình nền');

-- Chọn, gỡ -----------------------------------------------------------------------------------

select is(public.set_wallpaper_prefs(
            (public.my_wallpapers() -> 'wallpapers' -> 1 ->> 'id')::uuid, 80, 4) ->> 'cover', '80',
          'Chọn ảnh khác');
create temp table before_remove as select public.my_wallpapers() as s;
select is(public.remove_wallpaper((select (s -> 'wallpapers' -> 0 ->> 'id')::uuid from before_remove))
            ->> 'active_id',
          (select s ->> 'active_id' from before_remove),
          'Gỡ ảnh không dùng: ảnh đang dùng giữ nguyên');
select ok(public.can_write_wallpaper(tests.path('a', '1')), 'Gỡ xong thì ô ghi được lại');
select is(public.remove_wallpaper((public.my_wallpapers() ->> 'active_id')::uuid) -> 'active_id',
          'null'::jsonb, 'Gỡ ảnh đang dùng: thành không dùng hình nền');
select is((public.my_wallpapers() ->> 'cover')::int, 80, 'Gỡ ảnh giữ độ phủ');
select is(tests.reason($$select public.add_wallpaper(1, 'image/webp', 1000)$$), 'ok',
          'Thêm lại vào ô vừa gỡ');

-- Xoá tài khoản ------------------------------------------------------------------------------

reset role;
select set_config('request.jwt.claims', '', true);
delete from auth.users where id = (select id from tests.who where name = 'a');
select is((select count(*)::int from public.user_wallpapers), 0, 'Xoá tài khoản: xoá ảnh theo');
select is((select count(*)::int from public.wallpaper_prefs), 0, 'Xoá tài khoản: xoá cài đặt theo');

select tests.act('admin');
select ok(public.can_delete_wallpaper(tests.path('a', '1')), 'Admin dọn được file của tài khoản đã xoá');
select ok(not public.can_delete_wallpaper('khong-phai-uuid/1'), 'Admin: đường dẫn sai dạng vẫn bị chặn');

select * from finish();
rollback;

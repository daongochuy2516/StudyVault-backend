-- P1-40 (ma trận đọc), P1-41 (ma trận ghi), P1-42 (mật khẩu), quyền file (D-28).
-- Đặc tả: docs/project/baseline/04-access-control.md §2–5; testing-strategy.md §2.
--
-- Ma trận đọc: mỗi danh tính × mỗi không gian so số dòng thấy được ở spaces / items / links,
-- số file đọc được và reason của space_access với một "bảng kỳ vọng" viết độc lập ở dưới
-- (tests.expect), không gọi lại can_view_space. Thêm mức truy cập = thêm nhánh ở tests.expect.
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

-- Danh tính ----------------------------------------------------------------------------

create table tests.who (name text primary key, id uuid, anon boolean not null);
insert into tests.who values
  ('visitor', null, false),
  ('anon_fresh', tests.new_user(null, true), true),
  ('anon_unlocked', tests.new_user(null, true), true),
  ('anon_expired', tests.new_user(null, true), true),
  ('anon_old_version', tests.new_user(null, true), true),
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

-- Không gian: mỗi mức × nháp / xuất bản, thêm một không gian đã xoá mềm --------------------

create table tests.sp (
  name text primary key, id uuid not null default gen_random_uuid(),
  visibility text not null, skip boolean not null, published boolean not null,
  deleted boolean not null default false,
  item_pub uuid not null default gen_random_uuid(), item_draft uuid not null default gen_random_uuid()
);
insert into tests.sp (name, visibility, skip, published, deleted) values
  ('pub', 'public', true, true, false),
  ('pub_draft', 'public', true, false, false),
  ('pub_deleted', 'public', true, true, true),
  ('pw', 'password', true, true, false),
  ('pw_draft', 'password', true, false, false),
  ('pwn', 'password', false, true, false),
  ('pwn_draft', 'password', false, false, false),
  ('mem', 'members', true, true, false),
  ('mem_draft', 'members', true, false, false),
  ('res', 'restricted', true, true, false),
  ('priv', 'private', true, true, false),
  ('priv_draft', 'private', true, false, false);

insert into public.spaces (id, slug, title, visibility, members_skip_password, status)
select id, replace(name, '_', '-') || '-space', 'Không gian ' || name, visibility, skip, 'draft'
from tests.sp;

-- Mật khẩu 'dung-roi' cho mọi không gian password, phiên bản 1.
insert into public.space_secrets (space_id, password_hash)
select id, extensions.crypt('dung-roi', extensions.gen_salt('bf', 4))
from tests.sp where visibility = 'password';
update public.spaces s set password_version = 1
from tests.sp t where t.id = s.id and t.visibility = 'password';

update public.spaces s set status = 'published'
from tests.sp t where t.id = s.id and t.published;
update public.spaces s set deleted_at = now()
from tests.sp t where t.id = s.id and t.deleted;

insert into public.items (id, space_id, type, slug, title, status)
select item_pub, id, 'link', 'a', 'Mục xuất bản', 'published' from tests.sp
union all
select item_draft, id, 'link', 'b', 'Mục nháp', 'draft' from tests.sp;

insert into public.links (item_id, url)
select item_pub, 'https://example.com/a' from tests.sp
union all
select item_draft, 'https://example.com/b' from tests.sp;

insert into public.space_members (space_id, user_id)
select (select id from tests.sp where name = 'res'), tests.uid('member');

-- Quyền mở khoá: còn hạn / hết hạn / phiên bản cũ, trên mọi không gian password.
insert into public.space_grants (space_id, user_id, password_version, expires_at)
select t.id, tests.uid(g.who), g.version, now() + g.ttl
from tests.sp t
cross join (values ('anon_unlocked', 1, interval '1 day'),
                   ('anon_expired', 1, interval '-1 minute'),
                   ('anon_old_version', 0, interval '1 day')) as g(who, version, ttl)
where t.visibility = 'password';

-- Kỳ vọng, viết độc lập với can_view_space ------------------------------------------------

create function tests.expect(p_who text, p_sp tests.sp) returns text language sql stable as $$
  with v as (
    select
      p_who = 'admin'
        or (p_sp.published and not p_sp.deleted and p_sp.visibility <> 'private') as meta,
      p_who = 'admin' or (p_sp.published and not p_sp.deleted and case p_sp.visibility
        when 'public' then true
        when 'password' then p_who = 'anon_unlocked' or (p_sp.skip and p_who = 'member')
        when 'members' then p_who = 'member'
        when 'restricted' then p_who = 'member'
        else false end) as content
  )
  select format('spaces=%s items=%s links=%s files=%s reason=%s',
    case when meta then 1 else 0 end,
    case when not content then 0 when p_who = 'admin' then 2 else 1 end,
    case when not content then 0 when p_who = 'admin' then 2 else 1 end,
    case when not content then 0 when p_who = 'admin' then 3 else 2 end,
    case when not meta then 'not_found'
         when content then 'ok'
         when p_sp.visibility = 'password' then 'need_password'
         else 'need_login' end)
  from v;
$$;

-- Thực tế: chạy dưới role / claim của danh tính.
create function tests.observe(p_sp tests.sp) returns text language sql as $$
  select format('spaces=%s items=%s links=%s files=%s reason=%s',
    (select count(*) from public.spaces where id = p_sp.id),
    (select count(*) from public.items where space_id = p_sp.id),
    (select count(*) from public.links l where l.item_id in (p_sp.item_pub, p_sp.item_draft)),
    cardinality(public.readable_content_objects(array[
      p_sp.id || '/' || p_sp.item_pub || '/abc-file.pdf',
      p_sp.id || '/' || p_sp.item_draft || '/abc-file.pdf',
      p_sp.id || '/_shared/anh.png'])),
    public.space_access(replace(p_sp.name, '_', '-') || '-space') ->> 'reason');
$$;

create table tests.observed (who text, sp text, result text);

grant select on all tables in schema tests to anon, authenticated;
grant insert on tests.observed to anon, authenticated;
grant execute on all functions in schema tests to anon, authenticated;

create function tests.snapshot(p_who text) returns void language plpgsql as $$
begin
  perform tests.login(p_who);
  insert into tests.observed select p_who, s.name, tests.observe(s) from tests.sp s;
  reset role;
end;
$$;

select tests.snapshot(name) from tests.who;

-- P1-40: ma trận đọc ---------------------------------------------------------------------

select is(o.result, tests.expect(o.who, s), format('Đọc: %s × %s', o.who, o.sp))
from tests.observed o
join tests.sp s on s.name = o.sp
order by o.who, o.sp;

select is((select count(*)::int from tests.observed), 96, 'Ma trận đọc đủ 8 × 12 ô');

-- Nội dung không gian private không lộ qua space_access.
select tests.login('member');
select is(public.space_access('priv-space'), '{"space": null, "reason": "not_found", "can_view": false}'::jsonb,
  'space_access của không gian private: như không tồn tại');
select is(public.space_access('khong-co-dau'), '{"space": null, "reason": "not_found", "can_view": false}'::jsonb,
  'space_access của slug không tồn tại');
reset role;

-- Bảng bí mật ----------------------------------------------------------------------------

select tests.login('visitor');
select throws_ok('select * from public.space_secrets', '42501', null, 'Khách không đọc space_secrets');
select throws_ok('select * from public.unlock_attempts', '42501', null, 'Khách không đọc unlock_attempts');
select throws_ok('select * from public.space_grants', '42501', null, 'Khách không đọc space_grants');
reset role;
select tests.login('admin');
select throws_ok('select * from public.space_secrets', '42501', null, 'Admin cũng không đọc thẳng space_secrets');
select throws_ok('select * from public.unlock_attempts', '42501', null, 'Admin không đọc thẳng unlock_attempts');
reset role;
select tests.login('anon_unlocked');
select is((select count(*)::int from public.space_grants), 4, 'Ẩn danh chỉ thấy quyền mở khoá của mình');
select throws_ok($$ insert into public.space_grants (space_id, user_id, password_version, expires_at)
                    values ((select id from tests.sp where name = 'mem'), auth.uid(), 0, now() + interval '1 day') $$,
  '42501', null, 'Không tự cấp quyền mở khoá');
reset role;

-- P1-41: ma trận ghi ---------------------------------------------------------------------

select tests.login('visitor');
select throws_ok($$ insert into public.spaces (slug, title) values ('khach-tao', 'x') $$,
  '42501', null, 'Khách không tạo được không gian');
reset role;

select tests.login('anon_unlocked');
select throws_ok($$ insert into public.spaces (slug, title) values ('an-danh-tao', 'x') $$,
  '42501', null, 'Ẩn danh không tạo được không gian');
select is(tests.affected($$ update public.spaces set title = 'x' $$), 0,
  'Ẩn danh không sửa được không gian nào');
reset role;

select tests.login('member');
select throws_ok($$ insert into public.spaces (slug, title) values ('thanh-vien-tao', 'x') $$,
  '42501', null, 'Thành viên không tạo được không gian');
select is(tests.affected($$ update public.spaces set title = 'x' $$), 0,
  'Thành viên không sửa được không gian nào');
-- 022_lockdown: client không còn quyền DELETE trên spaces (xoá qua trash_space / purge_space).
select throws_ok($$ delete from public.spaces $$, '42501', null,
  'Thành viên không xoá được không gian nào');
select throws_ok(format($$ insert into public.items (space_id, type, slug, title)
                           values (%L, 'link', 'c', 'x') $$, (select id from tests.sp where name = 'pub')),
  '42501', null, 'Thành viên không thêm được mục');
select is(tests.affected($$ update public.items set title = 'x' $$), 0,
  'Thành viên không sửa được mục nào');
select is(tests.affected($$ update public.links set url = 'https://evil.example' $$), 0,
  'Thành viên không sửa được link nào');
select throws_ok(format($$ select public.set_space_password(%L, 'abcd1234') $$,
                        (select id from tests.sp where name = 'pw')),
  '42501', 'forbidden', 'Thành viên không đặt được mật khẩu');
select throws_ok(format($$ select public.publish_space(%L, true) $$,
                        (select id from tests.sp where name = 'pub_draft')),
  '42501', 'forbidden', 'Thành viên không xuất bản được');
select throws_ok(format($$ select public.reorder_items(%L, array[]::uuid[]) $$,
                        (select id from tests.sp where name = 'pub')),
  '42501', 'forbidden', 'Thành viên không sắp xếp được mục');
select is(public.can_write_content_object((select id from tests.sp where name = 'pub') || '/_shared/x.png'),
  false, 'Thành viên không ghi được file');
select is(public.can_write_public_media('covers/' || (select id from tests.sp where name = 'pub') || '/a.webp'),
  false, 'Thành viên không ghi được ảnh bìa');
reset role;

select tests.login('admin');
select lives_ok($$ insert into public.spaces (slug, title, visibility) values ('admin-tao', 'Mới', 'password') $$,
  'Admin tạo được không gian');
select is((select owner_id from public.spaces where slug = 'admin-tao'), auth.uid(),
  'owner_id tự đặt là người tạo');
select throws_ok($$ select public.publish_space((select id from public.spaces where slug = 'admin-tao'), true) $$,
  'P0001', 'password_required', 'Không xuất bản được không gian password chưa có mật khẩu');
select throws_ok($$ update public.spaces set status = 'published' where slug = 'admin-tao' $$,
  'P0001', 'password_required', 'Update thẳng cũng bị chặn');
select is(public.set_space_password((select id from public.spaces where slug = 'admin-tao'), 'mat-khau-1'), 1,
  'Đặt mật khẩu: password_version = 1');
select is(public.space_has_password((select id from public.spaces where slug = 'admin-tao')), true,
  'space_has_password');
select is(public.publish_space((select id from public.spaces where slug = 'admin-tao'), true), 'published',
  'Có mật khẩu thì xuất bản được');
select ok((select published_at is not null from public.spaces where slug = 'admin-tao'),
  'published_at được đặt');
select throws_ok($$ update public.spaces set password_version = 99 where slug = 'admin-tao' $$,
  '42501', 'forbidden_field', 'password_version không sửa thẳng được');
select throws_ok($$ select public.set_space_password((select id from public.spaces where slug = 'admin-tao'), null) $$,
  'P0001', 'password_required', 'Không gỡ mật khẩu khi không gian password đang xuất bản');
select throws_ok($$ select public.set_space_password((select id from public.spaces where slug = 'admin-tao'), 'abc') $$,
  '22023', 'invalid_password_length', 'Mật khẩu quá ngắn');
select lives_ok($$ insert into public.items (space_id, type, slug, title)
                   values ((select id from public.spaces where slug = 'admin-tao'), 'quiz', 'q', 'Quiz') $$,
  'Admin thêm được mục');
select throws_ok($$ update public.items set type = 'link' where slug = 'q' $$,
  'P0001', 'item_type_immutable', 'Không đổi được loại mục');
select throws_ok($$ update public.items set space_id = (select id from tests.sp where name = 'pub')
                    where slug = 'q' $$,
  'P0001', 'item_space_immutable', 'Không chuyển mục sang không gian khác');
select throws_ok($$ insert into public.links (item_id, url)
                    values ((select id from public.items where slug = 'q'), 'https://x.example') $$,
  'P0001', 'item_type_mismatch', 'Không gắn link vào mục quiz');
select throws_ok($$ insert into public.items (space_id, type, slug, title)
                    values ((select id from public.spaces where slug = 'admin-tao'), 'link', 'Có Dấu', 'x') $$,
  '23514', null, 'Slug mục phải không dấu, chữ thường');
select lives_ok(format($$ select public.reorder_items(%L, array[%L, %L]::uuid[]) $$,
                       (select id from tests.sp where name = 'pub'),
                       (select item_draft from tests.sp where name = 'pub'),
                       (select item_pub from tests.sp where name = 'pub')),
  'Admin sắp xếp lại mục');
select ok((select (select sort_order from public.items where id = t.item_draft)
                < (select sort_order from public.items where id = t.item_pub)
           from tests.sp t where t.name = 'pub'), 'Thứ tự mới được lưu');
select throws_ok(format($$ select public.reorder_items(%L, array[%L]::uuid[]) $$,
                        (select id from tests.sp where name = 'pub'),
                        (select item_pub from tests.sp where name = 'mem')),
  '22023', 'invalid_ids', 'reorder_items từ chối id của không gian khác');
select is(public.can_write_content_object((select id from tests.sp where name = 'pub') || '/'
            || (select item_pub from tests.sp where name = 'pub') || '/u-file.pdf'),
  true, 'Admin ghi được file của mục');
select is(public.can_write_content_object((select id from tests.sp where name = 'pub') || '/'
            || (select item_pub from tests.sp where name = 'mem') || '/u-file.pdf'),
  false, 'Không ghi file với mục thuộc không gian khác');
select is(public.can_write_content_object((select id from tests.sp where name = 'pub') || '/../x/y.pdf'),
  false, 'Đường dẫn có .. bị từ chối');
select is(public.can_write_public_media('covers/' || (select id from tests.sp where name = 'pub') || '/a.webp'),
  true, 'Admin ghi được ảnh bìa');
select is(public.can_write_public_media('site/og.png'), true, 'Admin ghi được ảnh site');
select is(public.can_write_public_media('khac/og.png'), false, 'Thư mục lạ bị từ chối');
select is(public.can_delete_content_object((select id from tests.sp where name = 'pub') || '/'
            || gen_random_uuid() || '/mo-coi.pdf'), true, 'Xoá được file mồ côi của mục đã xoá');
select is(public.can_delete_content_object(gen_random_uuid() || '/_shared/x.png'), true,
  'Admin xoá được file của không gian đã xoá');
select is(public.can_delete_content_object((select id from tests.sp where name = 'pub') || '/'
            || (select item_pub from tests.sp where name = 'mem') || '/x.pdf'), false,
  'Không xoá file với mục của không gian khác');
select is((select grant_ttl from public.spaces where slug = 'admin-tao'), interval '30 days',
  'grant_ttl lấy từ site_settings.default_grant_ttl');
select throws_ok(format($$ select public.reorder_items(%L, array[%L]::uuid[]) $$,
                        (select id from tests.sp where name = 'pub'),
                        (select item_pub from tests.sp where name = 'pub')),
  '22023', 'invalid_ids', 'reorder_items cần đủ mọi mục của không gian');
reset role;

select tests.login('member');
select is(public.can_read_content_object('khong-phai-uuid/x/y.pdf'), false,
  'Đường dẫn sai dạng: false, không lỗi');
select is(public.can_read_content_object(upper((select id from tests.sp where name = 'pub')::text)
            || '/_shared/a.png'), false, 'uuid không chuẩn (chữ hoa) bị từ chối');
select is(public.can_read_content_object((select id from tests.sp where name = 'pub') || '/_shared/a.png'),
  true, 'Ảnh dùng chung của không gian public đọc được');
reset role;

select ok(not has_function_privilege('anon', 'public.can_write_content_object(text)', 'execute'),
  'Khách không gọi được can_write_content_object');
select ok(not has_function_privilege('anon', 'public.can_delete_content_object(text)', 'execute'),
  'Khách không gọi được can_delete_content_object');
select ok(not has_function_privilege('anon', 'public.unlock_space(uuid, text)', 'execute'),
  'Khách không gọi được unlock_space');

-- P1-42: mật khẩu ------------------------------------------------------------------------

select tests.login('visitor');
select throws_ok(format($$ select public.unlock_space(%L, 'dung-roi') $$,
                        (select id from tests.sp where name = 'pw')),
  '42501', null, 'Khách (chưa có phiên) không gọi được unlock_space');
reset role;

select tests.login('anon_fresh');
select is(public.unlock_space((select id from tests.sp where name = 'pw'), 'sai') ->> 'reason',
  'wrong_password', 'Sai mật khẩu');
select is(public.can_view_space((select id from tests.sp where name = 'pw')), false,
  'Sai mật khẩu: vẫn khoá');
select is(public.unlock_space((select id from tests.sp where name = 'pw'), 'dung-roi') ->> 'ok',
  'true', 'Đúng mật khẩu');
select is(public.can_view_space((select id from tests.sp where name = 'pw')), true,
  'Đúng mật khẩu: mở khoá');
select is((select count(*)::int from public.items where space_id = (select id from tests.sp where name = 'pw')),
  1, 'Mở khoá: thấy mục xuất bản');
select is(public.unlock_space((select id from tests.sp where name = 'pub'), 'x') ->> 'reason',
  'not_found', 'unlock_space trên không gian không có mật khẩu: not_found');
select is(public.unlock_space((select id from tests.sp where name = 'pw_draft'), 'dung-roi') ->> 'reason',
  'not_found', 'unlock_space trên không gian nháp: not_found');
reset role;

-- Đổi mật khẩu: quyền cũ mất hiệu lực ngay.
select tests.login('admin');
select is(public.set_space_password((select id from tests.sp where name = 'pw'), 'mat-khau-moi'), 2,
  'Đổi mật khẩu tăng password_version');
reset role;
select tests.login('anon_fresh');
select is(public.can_view_space((select id from tests.sp where name = 'pw')), false,
  'Đổi mật khẩu: quyền mở khoá cũ hết hiệu lực');
select is(public.unlock_space((select id from tests.sp where name = 'pw'), 'mat-khau-moi') ->> 'ok',
  'true', 'Mật khẩu mới mở được');
reset role;

-- Chặn dồn: 10 lần sai / 15 phút, lần 11 bị chặn kể cả đúng mật khẩu.
insert into tests.who values ('anon_brute', tests.new_user(null, true), true);
select tests.login('anon_brute');
select is((select count(*)::int from generate_series(1, 10) g
           where public.unlock_space((select id from tests.sp where name = 'pwn'), 'doan-' || g) ->> 'reason'
                 = 'wrong_password'), 10, '10 lần sai đầu tiên: wrong_password');
select is(public.unlock_space((select id from tests.sp where name = 'pwn'), 'dung-roi') ->> 'reason',
  'rate_limited', 'Lần 11 bị chặn dồn, kể cả đúng mật khẩu');
select is(public.can_view_space((select id from tests.sp where name = 'pwn')), false,
  'Bị chặn thì không được cấp quyền');
reset role;
update public.unlock_attempts set created_at = now() - interval '16 minutes'
where user_id = tests.uid('anon_brute');
select tests.login('anon_brute');
select is(public.unlock_space((select id from tests.sp where name = 'pwn'), 'dung-roi') ->> 'ok', 'true',
  'Hết 15 phút thì thử lại được');
reset role;

-- Dọn dữ liệu.
insert into tests.who values ('anon_old', tests.new_user(null, true), true);
update auth.users set created_at = now() - interval '61 days' where id = tests.uid('anon_old');
update auth.users set created_at = now() - interval '61 days' where id = tests.uid('anon_unlocked');
update public.unlock_attempts set created_at = now() - interval '31 days'
where user_id = tests.uid('anon_brute');
select public.cleanup_access_data();
select is((select count(*)::int from public.unlock_attempts where user_id = tests.uid('anon_brute')
           and created_at < now() - interval '30 days'), 0, 'cleanup_access_data xoá lượt thử > 30 ngày');
select is((select count(*)::int from auth.users where id = tests.uid('anon_old')), 0,
  'Dọn phiên ẩn danh > 60 ngày không còn quyền');
select is((select count(*)::int from auth.users where id = tests.uid('anon_unlocked')), 1,
  'Giữ phiên ẩn danh cũ còn quyền mở khoá');
select ok(exists (select 1 from cron.job where jobname = 'studyvault-cleanup-access'),
  'Job pg_cron dọn dữ liệu đã đăng ký');

select * from finish();
rollback;

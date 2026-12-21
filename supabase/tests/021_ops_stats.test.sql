-- P6-23 trang tình trạng (ops_status, admin_status) + P6-24 thống kê lượt xem không cookie, D-47.
-- Đặc tả: docs/project/plan/deployment-and-ops.md §6; 10-security-and-privacy.md §4.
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
  ('member', tests.new_user('os-member@test.local')),
  ('owner', tests.new_user('os-owner@test.local')),
  ('coeditor', tests.new_user('os-coeditor@test.local')),
  ('other', tests.new_user('os-other@test.local')),
  ('admin', tests.new_user('os-admin@test.local')),
  ('guest', gen_random_uuid());
update public.profiles set role = 'editor'
where email in ('os-owner@test.local', 'os-coeditor@test.local', 'os-other@test.local');
update public.profiles set role = 'admin' where email = 'os-admin@test.local';

create function tests.uid(p_name text) returns uuid language sql stable as $$
  select id from tests.who where name = p_name;
$$;

create function tests.claims(p_name text) returns text language sql stable as $$
  select case
    when p_name = 'visitor' then '{"role":"anon"}'
    when p_name = 'guest' then json_build_object('sub', tests.uid('guest'), 'role', 'authenticated',
                                                 'is_anonymous', true)::text
    else json_build_object('sub', tests.uid(p_name), 'role', 'authenticated',
                           'is_anonymous', false)::text
  end;
$$;

create function tests.login(p_name text) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims', tests.claims(p_name), true);
  if p_name = 'visitor' then
    execute 'set local role anon';
  else
    execute 'set local role authenticated';
  end if;
end;
$$;

create function tests.err(p_sql text) returns text language plpgsql as $$
begin
  execute p_sql;
  return 'ok';
exception when others then
  return sqlerrm;
end;
$$;

-- Header của PostgREST (request.headers) cho lần gọi tiếp theo.
create function tests.hdr(p_ip text, p_ua text default 'Mozilla/5.0 (X11; Linux) Firefox/140.0',
                          p_xff text default null) returns void language sql as $$
  select set_config('request.headers', jsonb_strip_nulls(jsonb_build_object(
    'cf-connecting-ip', p_ip, 'user-agent', p_ua, 'x-forwarded-for', p_xff))::text, true);
$$;

-- Gọi record_view n lần, mỗi lần một UA khác (trình duyệt thật), cùng IP.
create function tests.burst(p_space uuid, p_ip text, p_n int, p_tag text) returns void
language plpgsql as $$
begin
  for i in 1..p_n loop
    perform tests.hdr(p_ip, 'Mozilla/5.0 ' || p_tag || ' ' || i);
    perform public.record_view(p_space);
  end loop;
end;
$$;

create table tests.id (name text primary key, id uuid not null default gen_random_uuid());
insert into tests.id (name)
select unnest(array['PUB', 'PW', 'MEM', 'DRAFT', 'B', 'C', 'i1', 'i2', 'idraft', 'ib', 'ipw',
                     'ic']);

create function tests.id(p_name text) returns uuid language sql stable as $$
  select id from tests.id where name = p_name;
$$;

-- Số liệu (đọc bằng postgres, không qua RLS).
create function tests.v(p_space text, p_item text default null) returns int
language sql stable security definer as $$
  select coalesce(sum(views), 0)::int from public.space_view_daily
  where space_id = tests.id(p_space)
    and item_key = coalesce(tests.id(p_item), '00000000-0000-0000-0000-000000000000');
$$;

create function tests.u(p_space text, p_item text default null) returns int
language sql stable security definer as $$
  select coalesce(sum(visitors), 0)::int from public.space_view_daily
  where space_id = tests.id(p_space)
    and item_key = coalesce(tests.id(p_item), '00000000-0000-0000-0000-000000000000');
$$;

grant execute on all functions in schema tests to anon, authenticated;
grant select on all tables in schema tests to anon, authenticated;

-- Dữ liệu ----------------------------------------------------------------------------------

insert into public.spaces (id, slug, title, visibility, status, owner_id) values
  (tests.id('PUB'), 'os-pub', 'Công khai', 'public', 'published', tests.uid('owner')),
  (tests.id('PW'), 'os-pw', 'Mật khẩu', 'password', 'draft', tests.uid('owner')),
  (tests.id('MEM'), 'os-mem', 'Thành viên', 'members', 'published', tests.uid('owner')),
  (tests.id('DRAFT'), 'os-draft', 'Nháp', 'public', 'draft', tests.uid('owner')),
  (tests.id('B'), 'os-b', 'Không gian B', 'public', 'published', tests.uid('other')),
  (tests.id('C'), 'os-c', 'Không gian C', 'public', 'published', tests.uid('other'));

insert into public.space_secrets (space_id, password_hash)
values (tests.id('PW'), extensions.crypt('dung-roi', extensions.gen_salt('bf', 4)));
update public.spaces set password_version = 1, status = 'published' where id = tests.id('PW');

insert into public.space_members (space_id, user_id, role)
values (tests.id('PUB'), tests.uid('coeditor'), 'editor');

insert into public.items (id, space_id, slug, title, type, status) values
  (tests.id('i1'), tests.id('PUB'), 'muc-1', 'Mục 1', 'link', 'published'),
  (tests.id('i2'), tests.id('PUB'), 'muc-2', 'Mục 2', 'link', 'published'),
  (tests.id('idraft'), tests.id('PUB'), 'muc-nhap', 'Mục nháp', 'link', 'draft'),
  (tests.id('ib'), tests.id('B'), 'muc-b', 'Mục B', 'link', 'published'),
  (tests.id('ipw'), tests.id('PW'), 'muc-pw', 'Mục PW', 'link', 'published'),
  (tests.id('ic'), tests.id('C'), 'muc-c', 'Mục C', 'link', 'published');

-- Cấu trúc, quyền bảng ----------------------------------------------------------------------

select has_table('public', 'ops_status', 'Có bảng ops_status');
select has_table('public', 'view_salts', 'Có bảng view_salts');
select has_table('public', 'view_seen', 'Có bảng view_seen');
select has_table('public', 'view_ip_day', 'Có bảng view_ip_day');
select has_table('public', 'space_view_daily', 'Có bảng space_view_daily');

select is(
  (select count(*)::int from pg_policies where schemaname = 'public'
     and tablename in ('ops_status', 'view_salts', 'view_seen', 'view_ip_day', 'space_view_daily')),
  0, 'Năm bảng mới không có policy nào cho client');

select ok(
  not exists (
    select 1
    from unnest(array['ops_status', 'view_salts', 'view_seen', 'view_ip_day',
                      'space_view_daily']) as t(name)
    cross join unnest(array['anon', 'authenticated']) as r(role)
    cross join unnest(array['select', 'insert', 'update', 'delete']) as p(priv)
    where has_table_privilege(r.role, 'public.' || t.name, p.priv)
  ),
  'anon / authenticated không có quyền gì trên năm bảng mới');

select ok(
  not has_function_privilege('anon', 'public.admin_status()', 'execute')
  and not has_function_privilege('anon', 'public.space_view_stats(uuid, int)', 'execute')
  and not has_function_privilege('anon', 'public.site_view_top(int, int)', 'execute'),
  'anon không gọi được admin_status / space_view_stats / site_view_top');

select ok(
  has_function_privilege('anon', 'public.record_view(uuid, uuid)', 'execute')
  and has_function_privilege('authenticated', 'public.record_view(uuid, uuid)', 'execute'),
  'anon và authenticated gọi được record_view');

select ok(
  not exists (
    select 1
    from unnest(array['public.view_space_key()', 'public.view_visitor_key()',
                      'public.view_ip_cap()', 'public.view_space_day_cap()',
                      'public.view_no_ip_cap()', 'public.view_parse_ip(text)',
                      'public.view_ip_internal(inet)',
                      'public.view_is_bot(text)', 'public.view_client_ip(jsonb)',
                      'public.ops_touch(text)',
                      'public.view_bump(uuid, uuid, date, int, int)']) as f(sig)
    cross join unnest(array['anon', 'authenticated']) as r(role)
    where has_function_privilege(r.role, f.sig, 'execute')
  ),
  'Hàm phụ không cấp cho client');

select is(
  (select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public'
     and p.proname in ('record_view', 'space_view_stats', 'site_view_top', 'admin_status',
                       'ops_touch', 'view_bump')
     and p.prosecdef
     and exists (select 1 from unnest(p.proconfig) c where c = 'search_path=""')),
  6, 'Hàm security definer mới đặt search_path rỗng');

select is((select id from public.app_migrations where id = '021_ops_stats'), '021_ops_stats',
          '021_ops_stats đã ghi sổ');

-- Hàm phụ ---------------------------------------------------------------------------------

select is(public.view_client_ip('{"cf-connecting-ip":"1.2.3.4","x-forwarded-for":"9.9.9.9"}'),
          '1.2.3.4', 'IP: ưu tiên cf-connecting-ip');
select is(public.view_client_ip('{"x-forwarded-for":" 5.6.7.8 , 10.0.0.1"}'), '5.6.7.8',
          'IP: không có cf-connecting-ip thì lấy x-forwarded-for, bỏ chặng nội bộ');
select is(public.view_client_ip(
            '{"x-forwarded-for":"10.9.0.1, 1.1.1.1, 203.0.113.7, 172.18.0.5, 127.0.0.1"}'),
          '203.0.113.7',
          'IP: x-forwarded-for lấy chặng công khai phải nhất, không lấy chặng đầu (client tự viết)');
select is(public.view_client_ip('{"x-forwarded-for":"1.1.1.1, rác, 172.18.0.5"}'), null,
          'IP: gặp chặng sai dạng khi đi từ phải sang thì dừng → null');
select is(public.view_client_ip('{"x-forwarded-for":"10.0.0.1, 172.18.0.5"}'), null,
          'IP: x-forwarded-for toàn chặng nội bộ → null');
select is(public.view_client_ip('{"cf-connecting-ip":"rác","x-forwarded-for":"5.6.7.8"}'), null,
          'IP: cf-connecting-ip sai dạng thì không lùi về x-forwarded-for');
select is(public.view_client_ip('{"cf-connecting-ip":"2001:DB8:1:1::1"}'), '2001:db8:1:1::/64',
          'IP: IPv6 → tiền tố /64, viết thường');
select is(public.view_client_ip('{"cf-connecting-ip":"2001:db8:1:1:ffff:ffff:ffff:ffff"}'),
          '2001:db8:1:1::/64', 'IP: hai địa chỉ cùng /64 cho cùng một khoá');
select is(public.view_client_ip('{"cf-connecting-ip":"::ffff:1.2.3.4"}'), '1.2.3.4',
          'IP: IPv6 ánh xạ IPv4 → IPv4');
select is(public.view_client_ip('{"cf-connecting-ip":"1.2.3.4/8"}'), null,
          'IP: dạng CIDR → null');
select is(public.view_client_ip('{}'), null, 'IP: không có header → null');
select is(public.view_client_ip('{"cf-connecting-ip":"1.2.3.4; drop"}'), null,
          'IP: sai dạng → null');
select ok(public.view_is_bot('') and public.view_is_bot(null)
          and public.view_is_bot('Googlebot/2.1 (+http://www.google.com/bot.html)')
          and public.view_is_bot('curl/8.5.0')
          and public.view_is_bot('Mozilla/5.0 HeadlessChrome/140.0')
          and not public.view_is_bot('Mozilla/5.0 (iPhone; CPU iPhone OS 18_0) Safari/604.1'),
          'UA: rỗng / bot / curl / headless bị loại, trình duyệt thật thì không');
select ok(not public.view_is_bot('Mozilla/5.0 (Linux; Android 10; CUBOT X30) AppleWebKit/537.36 '
                                 || '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36')
          and public.view_is_bot('Mozilla/5.0 (compatible; Discordbot/2.0)')
          and public.view_is_bot('Twitterbot/1.0')
          and public.view_is_bot('Slackbot-LinkExpanding 1.0'),
          'UA: điện thoại Cubot không bị coi là bot; Discordbot / Twitterbot / Slackbot vẫn bị loại');

-- record_view: ai được đếm ------------------------------------------------------------------

select tests.login('visitor');
select tests.hdr('203.0.113.1');

select is(tests.err($$select public.record_view(tests.id('PUB'))$$), 'ok',
          'Khách gọi record_view được');
select is(tests.v('PUB'), 1, 'Trang không gian công khai: +1 lượt xem');
select is(tests.u('PUB'), 1, 'Trang không gian công khai: +1 người xem');

select public.record_view(tests.id('PUB'));
select is(tests.v('PUB'), 1, 'Cùng người, cùng trang, cùng ngày: không cộng thêm');

select public.record_view(tests.id('PUB'), tests.id('i1'));
select is(tests.v('PUB', 'i1'), 1, 'Trang mục: +1 lượt xem của mục');
select is(tests.v('PUB'), 2, 'Trang mục cũng cộng vào lượt xem của không gian');
select is(tests.u('PUB'), 1, 'Cùng người xem mục khác: người xem của không gian không tăng');
select is(tests.u('PUB', 'i1'), 1, 'Người xem của mục: 1');

select public.record_view(tests.id('PUB'), tests.id('i1'));
select is(tests.v('PUB', 'i1'), 1, 'Mở lại mục trong ngày: không cộng');

select tests.hdr('203.0.113.1', 'Mozilla/5.0 (Android 15) Chrome/140.0');
select public.record_view(tests.id('PUB'), tests.id('i1'));
select is(tests.u('PUB'), 2, 'Cùng IP, khác UA (máy khác trong cùng mạng): người xem mới');
select is(tests.v('PUB', 'i1'), 2, 'Cùng IP, khác UA: lượt xem mục +1');

select tests.hdr('203.0.113.1');
select public.record_view(tests.id('PUB'), tests.id('idraft'));
select is(tests.v('PUB', 'idraft'), 0, 'Mục nháp (khách không xem được): không đếm');
select public.record_view(tests.id('PUB'), tests.id('ib'));
select is(tests.v('PUB', 'ib') + tests.v('B', 'ib'), 0,
          'Mục của không gian khác truyền kèm không gian sai: không đếm');
select public.record_view(tests.id('PW'));
select public.record_view(tests.id('PW'), tests.id('ipw'));
select is(tests.v('PW'), 0, 'Không gian mật khẩu chưa mở khoá: không đếm');
select public.record_view(tests.id('MEM'));
select is(tests.v('MEM'), 0, 'Không gian thành viên, khách chưa đăng nhập: không đếm');
select public.record_view(tests.id('DRAFT'));
select is(tests.v('DRAFT'), 0, 'Không gian nháp: không đếm');

select tests.login('member');
select tests.hdr('203.0.113.2');
select public.record_view(tests.id('MEM'));
select is(tests.v('MEM'), 1, 'Không gian thành viên, tài khoản thật: đếm');

select tests.login('guest');
select tests.hdr('203.0.113.3');
select public.record_view(tests.id('MEM'));
select is(tests.v('MEM'), 1, 'Phiên ẩn danh (khách) không xem được không gian thành viên: không đếm');
select public.record_view(tests.id('B'));
select is(tests.v('B'), 1, 'Phiên ẩn danh xem không gian công khai: đếm');

-- Người sửa không gian, admin: không đếm.
select tests.login('owner');
select tests.hdr('198.51.100.10');
select public.record_view(tests.id('PUB'));
select public.record_view(tests.id('PUB'), tests.id('i2'));
select tests.login('coeditor');
select tests.hdr('198.51.100.11');
select public.record_view(tests.id('PUB'), tests.id('i2'));
select tests.login('admin');
select tests.hdr('198.51.100.12');
select public.record_view(tests.id('PUB'), tests.id('i2'));
select is(tests.v('PUB', 'i2'), 0, 'Chủ, người cùng sửa, admin xem: không đếm');
select is(tests.v('PUB'), 3, 'Lượt xem của không gian không đổi khi người sửa xem');
select tests.login('other');
select tests.hdr('198.51.100.13');
select public.record_view(tests.id('PUB'), tests.id('i2'));
select is(tests.v('PUB', 'i2'), 1, 'Biên tập viên không sửa được không gian này: đếm như người học');

-- Bot.
select tests.login('visitor');
select tests.hdr('192.0.2.50', 'Mozilla/5.0 (compatible; bingbot/2.0)');
select public.record_view(tests.id('B'));
select tests.hdr('192.0.2.51', '');
select public.record_view(tests.id('B'));
select tests.hdr('192.0.2.52', 'curl/8.5.0');
select public.record_view(tests.id('B'));
select is(tests.v('B'), 1, 'UA bot / rỗng / curl: không đếm');

-- Không bao giờ báo lỗi.
select is(tests.err($$select public.record_view(null)$$), 'ok', 'record_view(null): không lỗi');
select is(tests.err($$select public.record_view(gen_random_uuid(), gen_random_uuid())$$), 'ok',
          'Không gian / mục không có: không lỗi');
select set_config('request.headers', 'không phải json', true);
select is(tests.err($$select public.record_view(tests.id('B'))$$), 'ok',
          'request.headers hỏng: không lỗi');
select set_config('request.headers', '[1,2]', true);
select is(tests.err($$select public.record_view(tests.id('B'))$$), 'ok',
          'request.headers không phải object: không lỗi');
select is(tests.v('B'), 1, 'request.headers hỏng (không có UA): không đếm');

-- IP: x-forwarded-for, không có header ---------------------------------------------------------

select tests.hdr(null, 'Mozilla/5.0 Safari/1', '192.0.2.60, 10.0.0.1');
select public.record_view(tests.id('B'));
select public.record_view(tests.id('B'));
select is(tests.u('B'), 2, 'x-forwarded-for: đếm người xem (chặng công khai), có chống trùng');

select tests.hdr(null, 'Mozilla/5.0 Safari/1');
select public.record_view(tests.id('B'), tests.id('ib'));
select public.record_view(tests.id('B'), tests.id('ib'));
select is(tests.v('B', 'ib'), 2, 'Không có IP: mỗi lần gọi +1 lượt xem mục (không chống trùng)');
select is(tests.u('B'), 2, 'Không có IP: không cộng người xem');
select is(tests.u('B', 'ib'), 0, 'Không có IP: người xem của mục = 0');

-- Muối, băm, không lưu IP thô --------------------------------------------------------------------

reset role;

select is((select count(*)::int from public.view_salts
           where day = (now() at time zone 'utc')::date and octet_length(salt) = 32),
          1, 'Muối của hôm nay được tạo khi cần (32 byte), chỉ một dòng');
select ok(not exists (select 1 from public.view_ip_day
                      where position(convert_to('203.0.113.1', 'UTF8') in ip_hash) > 0
                         or octet_length(ip_hash) <> 32),
          'view_ip_day chỉ chứa sha256, không chứa IP thô');
select ok(not exists (select 1 from public.view_seen where octet_length(hash) <> 32),
          'view_seen chỉ chứa sha256');
select ok((select count(*) from public.view_ip_day) >= 5, 'Mỗi IP một bộ đếm theo ngày');
select ok(
  not exists (
    select 1 from information_schema.columns
    where table_schema = 'public'
      and table_name in ('view_salts', 'view_seen', 'view_ip_day', 'space_view_daily', 'ops_status')
      and data_type in ('inet', 'cidr', 'text', 'character varying')
      and column_name <> 'key'
  ),
  'Không bảng thống kê nào có cột chữ / inet có thể chứa IP');

select ok((select updated_at from public.ops_status where key = 'views.no_ip') is not null,
          'Lượt xem không có IP đánh dấu ops_status views.no_ip');
select ok((select updated_at from public.ops_status where key = 'views.ip') is not null,
          'Lượt xem có IP đánh dấu ops_status views.ip');

-- Trần theo IP, độc lập với UA ------------------------------------------------------------------

select tests.login('visitor');
select tests.burst(tests.id('B'), '192.0.2.99', 1005, 'xoay-ua');
select is(tests.u('B'), 2 + 1000, 'Trần 1000 lượt / IP / ngày: đổi UA mỗi lần cũng chỉ đếm 1000');
select tests.hdr('192.0.2.100', 'Mozilla/5.0 khac');
select public.record_view(tests.id('B'));
select is(tests.u('B'), 1003, 'IP khác vẫn được đếm sau khi một IP chạm trần');
reset role;
select is((select max(n) from public.view_ip_day), 1000,
          'Bộ đếm IP dừng ở trần (lần gọi bị chặn không ghi gì)');

-- Lần gọi lặp lại (đã đếm) không tốn lượt của IP: một người tải lại trang 1000 lần không làm người
-- khác cùng IP (lớp học, CGNAT) hết lượt.
select tests.login('visitor');
do $$ begin
  for i in 1..1001 loop
    perform tests.hdr('198.51.100.9', 'Mozilla/5.0 TaiLaiLienTuc');
    perform public.record_view(tests.id('C'), tests.id('ic'));
  end loop;
end $$;
select tests.hdr('198.51.100.9', 'Mozilla/5.0 (iPhone) Safari BanCungLop');
select public.record_view(tests.id('C'), tests.id('ic'));
select is(tests.u('C', 'ic'), 2, 'Người thứ hai cùng IP vẫn được đếm sau 1001 lần tải lại của người đầu');
reset role;
select is((select d.n from public.view_ip_day d join public.view_salts s on s.day = d.day
           where d.day = (now() at time zone 'utc')::date
             and d.ip_hash = sha256(s.salt || convert_to('198.51.100.9', 'UTF8'))), 2,
          'Bộ đếm IP chỉ tính lượt được đếm (2), không tính lần gọi lặp');

-- IPv6: trần và mã người xem theo /64, đổi địa chỉ trong /64 không vượt được.
select tests.login('visitor');
do $$ begin
  for i in 1..1005 loop
    perform tests.hdr('2001:db8:1:1::' || to_hex(i), 'Mozilla/5.0 v6 ' || i);
    perform public.record_view(tests.id('C'));
  end loop;
end $$;
select is(tests.u('C'), 2 + 1000, 'IPv6: 1005 địa chỉ + UA khác nhau trong một /64 chỉ đếm 1000');
do $$ begin
  for i in 1..20 loop
    perform tests.hdr('2001:db8:2:2::' || to_hex(i), 'Mozilla/5.0 cung-may');
    perform public.record_view(tests.id('C'));
  end loop;
end $$;
select is(tests.u('C'), 1003, 'IPv6: cùng UA, đổi địa chỉ trong /64 mới: chỉ một người xem');
reset role;
select is((select count(*)::int from public.view_ip_day d join public.view_salts s on s.day = d.day
           where d.day = (now() at time zone 'utc')::date
             and d.ip_hash in (sha256(s.salt || convert_to('2001:db8:1:1::/64', 'UTF8')),
                               sha256(s.salt || convert_to('2001:db8:2:2::/64', 'UTF8')))), 2,
          'IPv6: mỗi /64 một bộ đếm');

-- x-forwarded-for giả ở chặng đầu không vượt được trần (không có cf-connecting-ip).
select tests.login('visitor');
do $$ begin
  for i in 1..50 loop
    perform set_config('request.headers', jsonb_build_object(
      'user-agent', 'Mozilla/5.0 xff',
      'x-forwarded-for', '10.9.' || (i / 256) || '.' || (i % 256) || ', 8.8.' || i || '.1, '
                         || '203.0.113.7, 172.18.0.5')::text, true);
    perform public.record_view(tests.id('C'), tests.id('ic'));
  end loop;
end $$;
select is(tests.u('C', 'ic'), 3, 'x-forwarded-for: 50 chặng đầu giả khác nhau, cùng IP thật → 1 người xem');

-- Trần của cả không gian trong ngày.
reset role;
update public.space_view_daily set views = 20000
where space_id = tests.id('C') and item_key = '00000000-0000-0000-0000-000000000000'
  and day = (now() at time zone 'utc')::date;
create temp table seen_before as select count(*)::int as n from public.view_seen;
select tests.login('visitor');
select tests.hdr('192.0.2.200', 'Mozilla/5.0 tran-khong-gian');
select public.record_view(tests.id('C'), tests.id('ic'));
select is(tests.v('C'), 20000, 'Không gian chạm trần 20000 lượt / ngày: không cộng thêm');
select is(tests.u('C', 'ic'), 3, 'Chạm trần không gian: lượt xem của mục cũng không cộng');
reset role;
select is((select count(*)::int from public.view_seen), (select n from seen_before),
          'Chạm trần không gian: không ghi thêm dòng nào vào view_seen');

-- Không có IP: chỉ cộng khi không gian còn dưới 1000 lượt trong ngày.
update public.space_view_daily set views = 999
where space_id = tests.id('C') and item_key = '00000000-0000-0000-0000-000000000000'
  and day = (now() at time zone 'utc')::date;
select tests.login('visitor');
select tests.hdr(null, 'Mozilla/5.0 khong-ip');
select public.record_view(tests.id('C'));
select is(tests.v('C'), 1000, 'Không có IP, không gian dưới 1000 lượt: +1');
select public.record_view(tests.id('C'));
select public.record_view(tests.id('C'), tests.id('ic'));
select is(tests.v('C'), 1000, 'Không có IP, không gian đã 1000 lượt: không cộng nữa');
reset role;
-- Dọn số liệu của C để các kiểm tra xếp hạng phía sau không đổi.
delete from public.space_view_daily where space_id = tests.id('C');

-- Client không đọc được muối / băm ----------------------------------------------------------------

select tests.login('admin');
select is(tests.err('select * from public.view_salts'),
          'permission denied for table view_salts', 'Admin cũng không đọc được muối qua API');
select is(tests.err('select * from public.view_seen'),
          'permission denied for table view_seen', 'Không đọc được view_seen');
select is(tests.err('select * from public.space_view_daily'),
          'permission denied for table space_view_daily', 'Không đọc thẳng space_view_daily');
select tests.login('visitor');
select is(tests.err('select * from public.view_ip_day'),
          'permission denied for table view_ip_day', 'Khách không đọc được view_ip_day');
select is(tests.err('select * from public.ops_status'),
          'permission denied for table ops_status', 'Khách không đọc được ops_status');
select is(tests.err($$insert into public.space_view_daily (space_id, day, views)
                      values (tests.id('PUB'), current_date, 1000)$$),
          'permission denied for table space_view_daily', 'Khách không tự ghi lượt xem được');

-- space_view_stats --------------------------------------------------------------------------------

select tests.login('owner');
select is((public.space_view_stats(tests.id('PUB')) -> 'totals' ->> 'views')::int, 4,
          'Chủ không gian đọc được số liệu: tổng lượt xem 30 ngày');
select is(jsonb_array_length(public.space_view_stats(tests.id('PUB')) -> 'days'), 30,
          'Mặc định 30 ngày, ngày không có lượt xem = 0');
select is(jsonb_array_length(public.space_view_stats(tests.id('PUB'), 90) -> 'days'), 90,
          '90 ngày');
select is(jsonb_array_length(public.space_view_stats(tests.id('PUB'), 5000) -> 'days'), 400,
          'Tối đa 400 ngày');
select is((public.space_view_stats(tests.id('PUB')) -> 'days' -> 29 ->> 'views')::int, 4,
          'Ngày cuối của chuỗi là hôm nay');
select is((public.space_view_stats(tests.id('PUB')) -> 'items' -> 0 ->> 'slug'), 'muc-1',
          'Bảng theo mục: mục xem nhiều nhất trước');
select is((public.space_view_stats(tests.id('PUB')) -> 'items' -> 0 ->> 'views')::int, 2,
          'Bảng theo mục: số lượt xem');

select tests.login('coeditor');
select is(tests.err($$select public.space_view_stats(tests.id('PUB'))$$), 'ok',
          'Người cùng sửa đọc được số liệu');
select tests.login('other');
select is(tests.err($$select public.space_view_stats(tests.id('PUB'))$$), 'forbidden',
          'Biên tập viên khác: forbidden');
select tests.login('member');
select is(tests.err($$select public.space_view_stats(tests.id('PUB'))$$), 'forbidden',
          'Thành viên: forbidden');
select tests.login('guest');
select is(tests.err($$select public.space_view_stats(tests.id('PUB'))$$), 'forbidden',
          'Phiên ẩn danh: forbidden');
select tests.login('visitor');
select is(tests.err($$select public.space_view_stats(tests.id('PUB'))$$),
          'permission denied for function space_view_stats', 'Khách: không có quyền gọi');
select tests.login('admin');
select is((public.space_view_stats(tests.id('B')) -> 'totals' ->> 'visitors')::int, 1003,
          'Admin đọc được mọi không gian');

-- Mục đã xoá vẫn có trong bảng, gắn cờ deleted.
reset role;
delete from public.items where id = tests.id('i1');
select tests.login('owner');
select ok((select bool_or((e ->> 'deleted')::boolean and e ->> 'title' is null)
           from jsonb_array_elements(public.space_view_stats(tests.id('PUB')) -> 'items') e),
          'Mục đã xoá hẳn: số liệu còn, deleted = true');

-- site_view_top ------------------------------------------------------------------------------------

select tests.login('admin');
select is((public.site_view_top() -> 0 ->> 'slug'), 'os-b', 'site_view_top: xem nhiều nhất trước');
select is(jsonb_array_length(public.site_view_top(30, 1)), 1, 'site_view_top: giới hạn số dòng');
select tests.login('owner');
select is(tests.err('select public.site_view_top()'), 'forbidden',
          'site_view_top: biên tập viên → forbidden');
select tests.login('member');
select is(tests.err('select public.site_view_top()'), 'forbidden',
          'site_view_top: thành viên → forbidden');

-- Không gian xoá hẳn: số liệu đi theo (cascade).
reset role;
delete from public.spaces where id = tests.id('DRAFT');
select is((select count(*)::int from public.space_view_daily where space_id = tests.id('DRAFT')),
          0, 'Xoá không gian xoá luôn số liệu');

-- admin_status -------------------------------------------------------------------------------------

reset role;
insert into public.ops_status (key, value)
values ('backup', '{"ok": true, "disk_used_pct": 41}')
on conflict (key) do update set value = excluded.value, updated_at = now();

select tests.login('admin');
select is(tests.err('select public.admin_status()'), 'ok', 'Admin gọi được admin_status');
select ok(public.admin_status() ?& array['server_time', 'pg_version', 'db_size', 'tables', 'counts',
                                         'migrations', 'cron', 'ops', 'storage', 'gc_queue',
                                         'views'],
          'admin_status đủ các khoá');
select ok(jsonb_array_length(public.admin_status() -> 'tables') between 1 and 15,
          'admin_status: tối đa 15 bảng lớn nhất');
select ok((public.admin_status() -> 'migrations') @> '[{"id": "021_ops_stats"}]',
          'admin_status: có danh sách migration đã chạy');
select is((public.admin_status() -> 'ops' -> 'backup' -> 'value' ->> 'disk_used_pct')::int, 41,
          'admin_status: trả ops_status (backup.sh)');
select ok(not (public.admin_status() -> 'ops' ? 'views.ip'),
          'admin_status: khoá views.* tách riêng khỏi ops');
select ok((public.admin_status() -> 'views' ->> 'no_ip_at') is not null
          and (public.admin_status() -> 'views' ->> 'ip_seen_at') is not null,
          'admin_status: cờ IP của thống kê lượt xem');
select ok(jsonb_typeof(public.admin_status() -> 'cron') = 'array',
          'admin_status: danh sách job pg_cron');
select ok((public.admin_status() -> 'gc_queue') ? 'len', 'admin_status: độ dài hàng đợi dọn R2');
select ok((public.admin_status() -> 'counts' ->> 'spaces')::int >= 4,
          'admin_status: đếm dòng');

select tests.login('owner');
select is(tests.err('select public.admin_status()'), 'forbidden',
          'admin_status: biên tập viên → forbidden');
select tests.login('member');
select is(tests.err('select public.admin_status()'), 'forbidden',
          'admin_status: thành viên → forbidden');
select tests.login('guest');
select is(tests.err('select public.admin_status()'), 'forbidden',
          'admin_status: phiên ẩn danh → forbidden');
select tests.login('visitor');
select is(tests.err('select public.admin_status()'),
          'permission denied for function admin_status', 'admin_status: khách → không có quyền');

-- Admin bị khoá: hết quyền ngay.
reset role;
update public.profiles set disabled = true where id = tests.uid('admin');
select tests.login('admin');
select is(tests.err('select public.admin_status()'), 'forbidden',
          'admin_status: admin bị khoá → forbidden');

select * from finish();
rollback;

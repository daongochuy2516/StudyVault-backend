-- 021_ops_stats.sql · Trang tình trạng hệ thống + thống kê lượt xem không cookie (Phase 6: P6-23,
-- P6-24, D-47)
--
-- Làm gì:     bảng ops_status (VPS cron ghi bằng postgres: sao lưu, đĩa, container); RPC
--             admin_status() (chỉ admin: giờ server, bản Postgres, dung lượng DB, bảng lớn nhất, số
--             dòng, migration đã chạy, lần chạy cron gần nhất, ops_status, dung lượng file, hàng đợi
--             dọn R2, cờ IP của thống kê); bảng lượt xem view_salts / view_seen / view_ip_day /
--             space_view_daily; RPC record_view() (khách gọi được, không bao giờ báo lỗi),
--             space_view_stats() (can_edit_space), site_view_top() (admin).
-- Chạy trước: 020_embeds.
-- Chạy lại:   an toàn (create … if not exists, create or replace).
-- Không có:   job dọn dữ liệu (xoá muối / băm / lượt xem cũ): đề xuất 021b, chủ dự án đã duyệt,
--             nằm ở 022_lockdown (pg_cron 'studyvault-prune-views', prune_view_stats()).
--             Không có cron xoay muối: record_view tự tạo muối của ngày UTC hiện tại khi cần.
--
-- Luật đếm (10-security-and-privacy.md §4, D-47):
--   - Không cookie, không localStorage, không lưu IP thô. Mỗi ngày UTC một muối ngẫu nhiên
--     (view_salts, không client nào đọc được). ip_hash = sha256(muối || khoá IP); mã người xem
--     = sha256(muối || khoá IP || UA || không gian). Khoá IP = IPv4, hoặc tiền tố /64 của IPv6.
--   - Muối còn nằm trong DB thì ai có quyền đọc DB / bản sao lưu vẫn dò lại được IPv4 (chỉ 2^32
--     khả năng). Vì vậy: backup.sh không sao lưu dữ liệu của view_salts / view_seen / view_ip_day,
--     và job dọn (021b, chạy ở 022) xoá muối khi hết ngày, mã băm sau 2 ngày. Chỉ khi muối của một
--     ngày đã bị xoá mới chắc chắn không nối được người xem của ngày đó với ngày khác.
--   - Chỉ đếm khi người gọi xem được (can_view_space / can_view_item, mục phải thuộc đúng không
--     gian); bỏ qua người sửa được không gian (can_edit_space, gồm admin), UA rỗng hoặc giống bot.
--   - IP: header cf-connecting-ip (Cloudflare ghi đè, client không giả được); không có thì chặng
--     công khai ở phải nhất của x-forwarded-for (bỏ chặng nội bộ; các chặng bên trái do client tự
--     viết nên không dùng). Không có cả hai: chỉ cộng lượt xem (không người xem duy nhất, không
--     chống trùng) khi không gian còn dưới 1000 lượt trong ngày, và đánh dấu ops_status
--     'views.no_ip' để trang tình trạng cảnh báo.
--   - Trần theo khoá IP: 1000 cặp (người xem, trang) mới mỗi ngày; lần gọi lặp lại (đã đếm) không
--     tính, đổi UA thì vẫn tính. Trần cả không gian: 20000 lượt mỗi ngày.
--   - Chống trùng theo (người xem, trang, ngày): views của trang = số người xem khác nhau trong
--     ngày; dòng cấp không gian (item_key = uuid toàn 0) cộng mọi trang của không gian (trang chủ
--     + từng mục), visitors = người xem khác nhau của cả không gian trong ngày (dấu item_key toàn f
--     trong view_seen, nguyên tử theo khoá chính).
--
-- Đặc tả: docs/project/plan/deployment-and-ops.md §6; 10-security-and-privacy.md §4; D-47.

-- Bảng --------------------------------------------------------------------------------

-- Trạng thái vận hành do máy chủ tự ghi (backup.sh trên VPS, record_view). Không client nào đọc
-- thẳng: admin xem qua admin_status().
create table if not exists public.ops_status (
  key text primary key check (key ~ '^[a-z0-9_.-]{1,60}$'),
  value jsonb not null default '{}'::jsonb
    check (jsonb_typeof(value) = 'object' and octet_length(value::text) <= 16384),
  updated_at timestamptz not null default now()
);

comment on table public.ops_status is
  'Trạng thái vận hành (P6-23, D-47): backup.sh trên VPS ghi bằng postgres; admin đọc qua admin_status().';

-- Muối của từng ngày UTC (record_view tạo khi cần). Không ai ngoài hàm security definer đọc được.
create table if not exists public.view_salts (
  day date primary key,
  salt bytea not null check (octet_length(salt) >= 16)
);

comment on table public.view_salts is
  'Muối băm IP theo ngày UTC (P6-24, D-47). Không client nào đọc được; job 021b xoá khi hết ngày.';

-- Người xem đã được đếm hôm nay, theo trang (item_key = uuid toàn 0: trang chủ không gian; uuid
-- toàn f: dấu "đã đếm người xem cho không gian").
create table if not exists public.view_seen (
  day date not null,
  hash bytea not null,
  space_id uuid not null,
  item_key uuid not null,
  primary key (day, hash, space_id, item_key)
);

comment on table public.view_seen is
  'Mã người xem đã đếm trong ngày (P6-24, D-47): chống trùng. Job 021b giữ 2 ngày.';

-- Số cặp (người xem, trang) mới đã đếm theo IP (đã băm; IPv6 theo /64) trong ngày: trần chống bơm
-- lượt xem.
create table if not exists public.view_ip_day (
  day date not null,
  ip_hash bytea not null,
  n int not null default 0,
  primary key (day, ip_hash)
);

comment on table public.view_ip_day is
  'Số lượt đã đếm theo IP đã băm (IPv6: /64) trong ngày (P6-24, D-47). Job 021b giữ 2 ngày.';

-- Số liệu tổng hợp theo ngày: item_key uuid toàn 0 = cả không gian; còn lại = id mục (không khoá
-- ngoại: số liệu của mục đã xoá hẳn vẫn còn, hiện "mục đã xoá").
create table if not exists public.space_view_daily (
  space_id uuid not null references public.spaces (id) on delete cascade,
  item_key uuid not null default '00000000-0000-0000-0000-000000000000',
  day date not null,
  views int not null default 0 check (views >= 0),
  visitors int not null default 0 check (visitors >= 0),
  primary key (space_id, item_key, day)
);

comment on table public.space_view_daily is
  'Lượt xem theo ngày UTC (P6-24, D-47): item_key toàn 0 = cả không gian. Job 021b giữ 400 ngày.';

create index if not exists space_view_daily_day_idx on public.space_view_daily (day, space_id)
  where item_key = '00000000-0000-0000-0000-000000000000';

-- RLS bật, không policy nào, không cấp cho client: chỉ hàm security definer đụng tới.
alter table public.ops_status enable row level security;
alter table public.view_salts enable row level security;
alter table public.view_seen enable row level security;
alter table public.view_ip_day enable row level security;
alter table public.space_view_daily enable row level security;

revoke all on public.ops_status from public, anon, authenticated;
revoke all on public.view_salts from public, anon, authenticated;
revoke all on public.view_seen from public, anon, authenticated;
revoke all on public.view_ip_day from public, anon, authenticated;
revoke all on public.space_view_daily from public, anon, authenticated;

-- Hàm phụ (không cấp cho client) --------------------------------------------------------

create or replace function public.view_space_key()
returns uuid
language sql
immutable
set search_path = ''
as $$
  select '00000000-0000-0000-0000-000000000000'::uuid;
$$;

-- Dấu "người xem này đã được đếm cho không gian hôm nay" trong view_seen (item_key toàn f: id mục
-- là uuid v4 nên không bao giờ trùng). Khoá chính của view_seen làm việc chống trùng nguyên tử: hai
-- lần gọi đồng thời cho hai trang khác nhau của cùng không gian chỉ cộng một người xem.
create or replace function public.view_visitor_key()
returns uuid
language sql
immutable
set search_path = ''
as $$
  select 'ffffffff-ffff-ffff-ffff-ffffffffffff'::uuid;
$$;

-- Số cặp (người xem, trang) mới tối đa mỗi IP (IPv6: mỗi /64) mỗi ngày. Chỉ lần gọi được đếm mới
-- tính vào trần: một người tải lại trang không làm cả mạng chung IP (lớp học, CGNAT) hết lượt.
create or replace function public.view_ip_cap()
returns int
language sql
immutable
set search_path = ''
as $$
  select 1000;
$$;

-- Trần lượt xem của một không gian mỗi ngày (cả không gian, mọi trang): chặn bơm vô hạn bằng
-- nhiều IP (vd. nhiều /64 của một khối IPv6 lớn). Chạm trần thì ngừng ghi gì thêm cho không gian
-- đó trong ngày.
create or replace function public.view_space_day_cap()
returns int
language sql
immutable
set search_path = ''
as $$
  select 20000;
$$;

-- Lượt xem không có IP (không chống trùng được) chỉ cộng khi lượt xem của không gian trong ngày còn
-- dưới mức này.
create or replace function public.view_no_ip_cap()
returns int
language sql
immutable
set search_path = ''
as $$
  select 1000;
$$;

-- UA rỗng, công cụ dòng lệnh, trình duyệt không giao diện, crawler, bản xem trước link. "bot" không
-- tính khi đứng sau "cu" (điện thoại hãng Cubot).
create or replace function public.view_is_bot(p_ua text)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select coalesce(btrim(p_ua), '') = ''
      or p_ua ~* '((?<!cu)bot|crawl|spider|slurp|archiver|facebookexternalhit|embedly|preview|headless|phantomjs|lighthouse|pagespeed|playwright|puppeteer|selenium|curl|wget|httpie|python|java/|okhttp|go-http|axios|node-fetch|undici|libwww|scrapy|feedfetcher|monitor|uptime)';
$$;

-- Một địa chỉ IP (không CIDR) → inet; IPv6 dạng ánh xạ IPv4 (::ffff:a.b.c.d) → IPv4. Sai dạng → null.
create or replace function public.view_parse_ip(p text)
returns inet
language plpgsql
immutable
set search_path = ''
as $$
declare
  v inet;
begin
  if p is null or char_length(p) > 45 or p !~ '^[0-9A-Fa-f:.]+$' then
    return null;
  end if;
  v := p::inet;
  if family(v) = 6 and v <<= '::ffff:0.0.0.0/96'::inet then
    v := '0.0.0.0'::inet + (v - '::ffff:0.0.0.0'::inet);
  end if;
  return v;
exception when others then
  return null;
end;
$$;

-- Địa chỉ nội bộ (loopback, mạng riêng, CGNAT / Tailscale, link-local, IPv6 ULA): chặng proxy của
-- chính máy chủ trong x-forwarded-for, không phải người xem.
create or replace function public.view_ip_internal(p inet)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select p <<= any (array['10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', '127.0.0.0/8',
                          '169.254.0.0/16', '100.64.0.0/10', '0.0.0.0/8', '::1/128', '::/128',
                          'fc00::/7', 'fe80::/10']::inet[]);
$$;

-- Khoá IP của người xem từ header của PostgREST, dùng cho cả trần lẫn mã người xem:
--   - cf-connecting-ip (Cloudflare ghi đè, client không giả được); có mà sai dạng → null.
--   - Không có: chặng công khai ở PHẢI NHẤT của x-forwarded-for. Mỗi proxy nối IP người gọi nó vào
--     cuối, nên các chặng bên trái do client tự viết; bỏ qua chặng nội bộ (proxy của máy chủ), gặp
--     chặng sai dạng thì dừng.
--   - IPv4: chính địa chỉ. IPv6: tiền tố /64 (một nhà / một VPS có cả /64, đổi địa chỉ trong đó
--     không vượt được trần).
create or replace function public.view_client_ip(p_headers jsonb)
returns text
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_cf text := nullif(btrim(coalesce(p_headers ->> 'cf-connecting-ip', '')), '');
  v_hops text[];
  v_hop inet;
  v inet;
begin
  if v_cf is not null then
    v := public.view_parse_ip(v_cf);
  else
    v_hops := string_to_array(coalesce(p_headers ->> 'x-forwarded-for', ''), ',');
    for i in reverse coalesce(array_length(v_hops, 1), 0) .. 1 loop
      v_hop := public.view_parse_ip(btrim(v_hops[i]));
      exit when v_hop is null;
      if not public.view_ip_internal(v_hop) then
        v := v_hop;
        exit;
      end if;
    end loop;
  end if;
  if v is null then
    return null;
  elsif family(v) = 4 then
    return host(v);
  end if;
  return host(network(set_masklen(v, 64))) || '/64';
end;
$$;

-- Đánh dấu "lúc gần nhất thấy …" trong ops_status, ghi tối đa 5 phút một lần (đỡ ghi mỗi lượt).
-- Đọc trước rồi mới upsert: ON CONFLICT DO UPDATE … WHERE vẫn khoá dòng dù WHERE sai, nên upsert
-- mọi lần sẽ bắt mọi beacon xếp hàng chờ một dòng tới khi commit.
create or replace function public.ops_touch(p_key text)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
begin
  if exists (select 1 from public.ops_status o
             where o.key = p_key and o.updated_at >= now() - interval '5 minutes') then
    return;
  end if;
  insert into public.ops_status (key, value, updated_at)
  values (p_key, '{}'::jsonb, now())
  on conflict (key) do update set updated_at = excluded.updated_at
  where public.ops_status.updated_at < now() - interval '5 minutes';
end;
$$;

-- Cộng vào space_view_daily.
create or replace function public.view_bump(
  p_space_id uuid, p_item_key uuid, p_day date, p_views int, p_visitors int)
returns void
language sql
volatile
security definer
set search_path = ''
as $$
  insert into public.space_view_daily as d (space_id, item_key, day, views, visitors)
  values (p_space_id, p_item_key, p_day, p_views, p_visitors)
  on conflict (space_id, item_key, day) do update
    set views = d.views + excluded.views,
        visitors = d.visitors + excluded.visitors;
$$;

-- Ghi lượt xem ----------------------------------------------------------------------------

-- Trang không gian (p_item_id null) hoặc trang mục. Không trả gì, không bao giờ báo lỗi: beacon
-- của trình duyệt không cần biết có được đếm hay không.
create or replace function public.record_view(p_space_id uuid, p_item_id uuid default null)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_day date := (now() at time zone 'utc')::date;
  v_key uuid := coalesce(p_item_id, public.view_space_key());
  v_headers jsonb := '{}'::jsonb;
  v_ua text;
  v_ip text;
  v_salt bytea;
  v_ip_hash bytea;
  v_hash bytea;
  v_n int;
  v_space_views int;
  v_new_visitor boolean;
begin
  if p_space_id is null then
    return;
  end if;
  if p_item_id is null then
    if not public.can_view_space(p_space_id) then
      return;
    end if;
  elsif not exists (select 1 from public.items i
                    where i.id = p_item_id and i.space_id = p_space_id)
        or not public.can_view_item(p_item_id) then
    return;
  end if;
  if public.can_edit_space(p_space_id) then
    return;
  end if;

  begin
    v_headers := coalesce(nullif(current_setting('request.headers', true), '')::jsonb, '{}'::jsonb);
    if jsonb_typeof(v_headers) <> 'object' then
      v_headers := '{}'::jsonb;
    end if;
  exception when others then
    v_headers := '{}'::jsonb;
  end;
  v_ua := left(coalesce(v_headers ->> 'user-agent', ''), 512);
  if public.view_is_bot(v_ua) then
    return;
  end if;

  -- Trần của cả không gian trong ngày: chạm trần thì không ghi gì thêm.
  select d.views into v_space_views
  from public.space_view_daily d
  where d.space_id = p_space_id and d.item_key = public.view_space_key() and d.day = v_day;
  v_space_views := coalesce(v_space_views, 0);
  if v_space_views >= public.view_space_day_cap() then
    return;
  end if;

  v_ip := public.view_client_ip(v_headers);
  if v_ip is null then
    -- Không biết IP: chỉ cộng lượt xem (không người xem duy nhất, không chống trùng được), và chỉ
    -- khi không gian còn dưới trần lượt xem không IP. Trang tình trạng cảnh báo.
    perform public.ops_touch('views.no_ip');
    if v_space_views >= public.view_no_ip_cap() then
      return;
    end if;
    perform public.view_bump(p_space_id, public.view_space_key(), v_day, 1, 0);
    if p_item_id is not null then
      perform public.view_bump(p_space_id, p_item_id, v_day, 1, 0);
    end if;
    return;
  end if;
  perform public.ops_touch('views.ip');

  -- Muối của hôm nay: tạo lần đầu cần tới (hai UUID v4 = 244 bit ngẫu nhiên).
  insert into public.view_salts (day, salt)
  values (v_day, decode(replace(pg_catalog.gen_random_uuid()::text, '-', '')
                        || replace(pg_catalog.gen_random_uuid()::text, '-', ''), 'hex'))
  on conflict (day) do nothing;
  select s.salt into v_salt from public.view_salts s where s.day = v_day;

  -- Trần theo IP: đếm cặp (người xem, trang) mới, kiểm trước khi ghi view_seen (đổi UA mỗi lần là
  -- người xem mới nên vẫn tính vào trần).
  v_ip_hash := pg_catalog.sha256(v_salt || convert_to(v_ip, 'UTF8'));
  select d.n into v_n from public.view_ip_day d where d.day = v_day and d.ip_hash = v_ip_hash;
  if coalesce(v_n, 0) >= public.view_ip_cap() then
    return;
  end if;

  v_hash := pg_catalog.sha256(v_salt || convert_to(
    v_ip || chr(10) || v_ua || chr(10) || p_space_id::text, 'UTF8'));
  insert into public.view_seen (day, hash, space_id, item_key)
  values (v_day, v_hash, p_space_id, v_key)
  on conflict do nothing;
  if not found then
    return;  -- người này đã được đếm cho trang này hôm nay: không tốn lượt của IP
  end if;

  insert into public.view_ip_day as d (day, ip_hash, n)
  values (v_day, v_ip_hash, 1)
  on conflict (day, ip_hash) do update set n = d.n + 1;

  insert into public.view_seen (day, hash, space_id, item_key)
  values (v_day, v_hash, p_space_id, public.view_visitor_key())
  on conflict do nothing;
  v_new_visitor := found;

  perform public.view_bump(p_space_id, public.view_space_key(), v_day, 1,
                           case when v_new_visitor then 1 else 0 end);
  if p_item_id is not null then
    perform public.view_bump(p_space_id, p_item_id, v_day, 1, 1);
  end if;
exception when others then
  return;
end;
$$;

comment on function public.record_view(uuid, uuid) is
  'Beacon lượt xem không cookie (P6-24, D-47). Không bao giờ báo lỗi; chỉ đếm người xem được, không phải người sửa, không phải bot.';

-- Đọc số liệu -----------------------------------------------------------------------------

-- Số liệu một không gian: p_days ngày gần nhất (1..400, tính cả hôm nay, ngày UTC).
-- { from, to, days: [{day, views, visitors}], items: [{item_id, slug, title, type, deleted, views,
--   last_day}], totals: {views, visitors} }. totals.visitors = tổng người xem của từng ngày.
create or replace function public.space_view_stats(p_space_id uuid, p_days int default 30)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_to date := (now() at time zone 'utc')::date;
  v_days int := least(greatest(coalesce(p_days, 30), 1), 400);
  v_from date;
  v_series jsonb;
  v_items jsonb;
  v_totals jsonb;
begin
  if p_space_id is null or not public.can_edit_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  v_from := v_to - (v_days - 1);

  select coalesce(jsonb_agg(jsonb_build_object(
           'day', g.d::date,
           'views', coalesce(s.views, 0),
           'visitors', coalesce(s.visitors, 0)) order by g.d), '[]'::jsonb)
  into v_series
  from generate_series(v_from::timestamp, v_to::timestamp, interval '1 day') as g(d)
  left join public.space_view_daily s
    on s.space_id = p_space_id and s.item_key = public.view_space_key() and s.day = g.d::date;

  select jsonb_build_object('views', coalesce(sum(s.views), 0),
                            'visitors', coalesce(sum(s.visitors), 0))
  into v_totals
  from public.space_view_daily s
  where s.space_id = p_space_id and s.item_key = public.view_space_key() and s.day >= v_from;

  select coalesce(jsonb_agg(jsonb_build_object(
           'item_id', x.item_key,
           'slug', i.slug,
           'title', i.title,
           'type', i.type,
           'deleted', i.id is null or i.deleted_at is not null,
           'views', x.views,
           'last_day', x.last_day) order by x.views desc, i.title nulls last), '[]'::jsonb)
  into v_items
  from (
    select s.item_key, sum(s.views)::int as views, max(s.day) as last_day
    from public.space_view_daily s
    where s.space_id = p_space_id and s.item_key <> public.view_space_key() and s.day >= v_from
    group by s.item_key
  ) x
  left join public.items i on i.id = x.item_key and i.space_id = p_space_id;

  return jsonb_build_object('from', v_from, 'to', v_to, 'days', v_series, 'items', v_items,
                            'totals', v_totals);
end;
$$;

-- Không gian xem nhiều nhất toàn site (admin): [{space_id, slug, title, deleted, views, visitors}].
create or replace function public.site_view_top(p_days int default 30, p_limit int default 10)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_to date := (now() at time zone 'utc')::date;
  v_from date := v_to - (least(greatest(coalesce(p_days, 30), 1), 400) - 1);
  v jsonb;
begin
  if not public.is_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
           'space_id', x.space_id,
           'slug', sp.slug,
           'title', sp.title,
           'deleted', sp.deleted_at is not null,
           'views', x.views,
           'visitors', x.visitors) order by x.views desc, sp.title), '[]'::jsonb)
  into v
  from (
    select s.space_id, sum(s.views)::int as views, sum(s.visitors)::int as visitors
    from public.space_view_daily s
    where s.item_key = public.view_space_key() and s.day >= v_from
    group by s.space_id
    order by sum(s.views) desc
    limit least(greatest(coalesce(p_limit, 10), 1), 50)
  ) x
  join public.spaces sp on sp.id = x.space_id;
  return v;
end;
$$;

-- Tình trạng hệ thống (admin) -------------------------------------------------------------

create or replace function public.admin_status()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_cron jsonb;
  v_tables jsonb;
  v_ops jsonb;
begin
  if not public.is_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  -- pg_cron có thể chưa cài (bản cài lại từ đầu thiếu extension): trả null, không hỏng cả trang.
  begin
    select coalesce(jsonb_agg(jsonb_build_object(
             'name', j.jobname,
             'schedule', j.schedule,
             'active', j.active,
             'last_status', r.status,
             'last_start', r.start_time,
             'last_end', r.end_time,
             'last_message', left(r.return_message, 300),
             'failed_7d', f.n) order by j.jobname), '[]'::jsonb)
    into v_cron
    from cron.job j
    left join lateral (
      select d.status, d.start_time, d.end_time, d.return_message
      from cron.job_run_details d
      where d.jobid = j.jobid
      order by d.runid desc
      limit 1
    ) r on true
    left join lateral (
      select count(*)::int as n
      from cron.job_run_details d
      where d.jobid = j.jobid and d.status = 'failed' and d.start_time > now() - interval '7 days'
    ) f on true;
  exception when others then
    v_cron := null;
  end;

  select coalesce(jsonb_agg(t order by t.bytes desc), '[]'::jsonb)
  into v_tables
  from (
    select n.nspname as schema, c.relname as name, pg_total_relation_size(c.oid) as bytes,
           case when c.reltuples < 0 then null else c.reltuples::bigint end as rows_estimate
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    where c.relkind in ('r', 'p', 'm')
      and n.nspname not in ('pg_catalog', 'information_schema')
      and n.nspname not like 'pg\_toast%'
    order by pg_total_relation_size(c.oid) desc
    limit 15
  ) t;

  select coalesce(jsonb_object_agg(o.key, jsonb_build_object('value', o.value,
                                                             'updated_at', o.updated_at)),
                  '{}'::jsonb)
  into v_ops
  from public.ops_status o
  where o.key not like 'views.%';

  return jsonb_build_object(
    'server_time', now(),
    'pg_version', current_setting('server_version'),
    'db_size', pg_database_size(current_database()),
    'tables', v_tables,
    'counts', jsonb_build_object(
      'profiles', (select count(*) from public.profiles),
      'spaces', (select count(*) from public.spaces),
      'items', (select count(*) from public.items),
      'questions', (select count(*) from public.questions),
      'lessons', (select count(*) from public.lessons),
      'item_files', (select count(*) from public.item_files),
      'assets', (select count(*) from public.assets),
      'attempts', (select count(*) from public.attempts),
      'question_stats', (select count(*) from public.question_stats),
      'annotations', (select count(*) from public.annotations),
      'import_runs', (select count(*) from public.import_runs),
      'audit_logs', (select count(*) from public.audit_logs)),
    'migrations', (select coalesce(jsonb_agg(jsonb_build_object('id', m.id,
                                                                'applied_at', m.applied_at)
                                             order by m.id), '[]'::jsonb)
                   from public.app_migrations m),
    'cron', v_cron,
    'ops', v_ops,
    'storage', jsonb_build_object(
      'item_files_bytes', (select coalesce(sum(f.size_bytes), 0) from public.item_files f),
      'assets_bytes', (select coalesce(sum(a.size_bytes), 0) from public.assets a)),
    'gc_queue', (select jsonb_build_object(
                   'len', count(*),
                   'stuck', count(*) filter (where q.attempts >= public.storage_gc_max_attempts()),
                   'oldest', min(q.enqueued_at))
                 from public.storage_gc_queue q),
    'views', jsonb_build_object(
      'ip_seen_at', (select o.updated_at from public.ops_status o where o.key = 'views.ip'),
      'no_ip_at', (select o.updated_at from public.ops_status o where o.key = 'views.no_ip'),
      'today', (select coalesce(sum(s.views), 0) from public.space_view_daily s
                where s.item_key = public.view_space_key()
                  and s.day = (now() at time zone 'utc')::date))
  );
end;
$$;

-- Quyền -----------------------------------------------------------------------------------

revoke all on function public.view_space_key() from public, anon, authenticated;
revoke all on function public.view_visitor_key() from public, anon, authenticated;
revoke all on function public.view_ip_cap() from public, anon, authenticated;
revoke all on function public.view_space_day_cap() from public, anon, authenticated;
revoke all on function public.view_no_ip_cap() from public, anon, authenticated;
revoke all on function public.view_parse_ip(text) from public, anon, authenticated;
revoke all on function public.view_ip_internal(inet) from public, anon, authenticated;
revoke all on function public.view_is_bot(text) from public, anon, authenticated;
revoke all on function public.view_client_ip(jsonb) from public, anon, authenticated;
revoke all on function public.ops_touch(text) from public, anon, authenticated;
revoke all on function public.view_bump(uuid, uuid, date, int, int)
  from public, anon, authenticated;

revoke all on function public.record_view(uuid, uuid) from public;
grant execute on function public.record_view(uuid, uuid) to anon, authenticated;

revoke all on function public.space_view_stats(uuid, int) from public, anon;
revoke all on function public.site_view_top(int, int) from public, anon;
revoke all on function public.admin_status() from public, anon;
grant execute on function public.space_view_stats(uuid, int) to authenticated;
grant execute on function public.site_view_top(int, int) to authenticated;
grant execute on function public.admin_status() to authenticated;

insert into public.app_migrations (id) values ('021_ops_stats') on conflict (id) do nothing;

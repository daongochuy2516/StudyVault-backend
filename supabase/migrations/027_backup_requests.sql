-- 027_backup_requests.sql · Nút "Sao lưu lên R2" ở /admin/status (P6-34, D-59)
--
-- Làm gì:     bảng backup_requests: hàng đợi yêu cầu sao lưu do admin bấm. Máy chủ (VPS) có cron
--             mỗi phút chạy backup-r2.sh bằng supabase_admin: backup_claim() nhận yêu cầu cũ nhất
--             → chạy backup.sh (pg_dump + nén Storage) → mã hoá → đẩy lên R2 dưới
--             studyvault/backups/ → backup_finish() ghi kết quả. Client không đọc / ghi thẳng bảng.
--             RPC cho client (chỉ admin):
--               request_backup():   tạo yêu cầu; đang có yêu cầu chờ / đang chạy thì trả lại chính
--                                   nó (bấm nhiều lần không tạo thêm); yêu cầu trước mới tạo dưới
--                                   5 phút → rate_limited, detail = số giây phải đợi.
--               list_backups(p_limit): các yêu cầu gần nhất (mặc định 10, tối đa 50).
--             Hàm cho máy chủ (không cấp cho client):
--               backup_claim():     yêu cầu đang chạy quá 30 phút → failed 'timeout'; nhận yêu cầu
--                                   chờ cũ nhất (pending → running), trả id hoặc null.
--               backup_finish(...): running → done (kèm object_key, size_bytes) / failed (kèm lỗi).
-- Chạy trước: 002_accounts (profiles, is_admin).
-- Chạy lại:   an toàn (if not exists, create or replace).
-- Tương thích ngược (D-19): chỉ thêm bảng / hàm mới; frontend cũ không gọi tới.
--
-- Đặc tả: docs/project/baseline/12-decisions.md D-59; docs/project/plan/deployment-and-ops.md §5.

-- Bảng --------------------------------------------------------------------------------

create table if not exists public.backup_requests (
  id bigint generated always as identity primary key,
  requested_by uuid references public.profiles (id) on delete set null,
  requested_at timestamptz not null default now(),
  status text not null default 'pending'
    check (status in ('pending', 'running', 'done', 'failed')),
  started_at timestamptz,
  finished_at timestamptz,
  object_key text
    check (object_key is null or object_key ~ '^studyvault/backups/[A-Za-z0-9._-]{1,120}$'),
  size_bytes bigint check (size_bytes is null or size_bytes >= 0),
  error text check (error is null or char_length(error) <= 500)
);

comment on table public.backup_requests is
  'Yêu cầu sao lưu lên R2 (P6-34, D-59): admin tạo qua request_backup(), cron trên VPS xử lý qua backup_claim() / backup_finish().';

-- Mỗi lúc chỉ một yêu cầu chờ / đang chạy.
create unique index if not exists backup_requests_one_open
  on public.backup_requests ((true)) where status in ('pending', 'running');

create index if not exists backup_requests_requested_at_idx
  on public.backup_requests (requested_at desc);

-- RLS bật, không policy, không cấp cho client: chỉ hàm security definer đụng tới.
alter table public.backup_requests enable row level security;
revoke all on public.backup_requests from public, anon, authenticated;

-- Hàm ----------------------------------------------------------------------------------

create or replace function public.backup_row(p public.backup_requests)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'id', p.id,
    'requested_at', p.requested_at,
    'requested_by_name', (select pr.display_name from public.profiles pr where pr.id = p.requested_by),
    'status', p.status,
    'started_at', p.started_at,
    'finished_at', p.finished_at,
    'object_key', p.object_key,
    'size_bytes', p.size_bytes,
    'error', p.error
  );
$$;

create or replace function public.request_backup()
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v public.backup_requests;
  v_wait int;
begin
  if not public.is_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  select * into v from public.backup_requests b
  where b.status in ('pending', 'running')
  order by b.requested_at
  limit 1;
  if found then
    return public.backup_row(v);
  end if;

  select ceil(extract(epoch from (max(b.requested_at) + interval '5 minutes' - now())))::int
    into v_wait
  from public.backup_requests b
  where b.requested_at > now() - interval '5 minutes';
  if v_wait is not null and v_wait > 0 then
    raise exception 'rate_limited' using errcode = 'P0001', detail = v_wait::text;
  end if;

  begin
    insert into public.backup_requests (requested_by) values (auth.uid()) returning * into v;
  exception when unique_violation then
    -- Hai lần bấm cùng lúc: lần sau nhận lại yêu cầu của lần trước.
    select * into v from public.backup_requests b
    where b.status in ('pending', 'running')
    limit 1;
  end;
  return public.backup_row(v);
end;
$$;

create or replace function public.list_backups(p_limit int default 10)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  return coalesce((
    select jsonb_agg(public.backup_row(b) order by b.requested_at desc, b.id desc)
    from (
      select * from public.backup_requests
      order by requested_at desc, id desc
      limit least(greatest(coalesce(p_limit, 10), 1), 50)
    ) b
  ), '[]'::jsonb);
end;
$$;

-- Máy chủ: nhận yêu cầu chờ cũ nhất. Gọi bằng supabase_admin từ backup-r2.sh.
create or replace function public.backup_claim()
returns bigint
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_id bigint;
begin
  update public.backup_requests
  set status = 'failed', finished_at = now(), error = 'timeout'
  where status = 'running' and started_at < now() - interval '30 minutes';

  update public.backup_requests b
  set status = 'running', started_at = now()
  where b.id = (
    select p.id from public.backup_requests p
    where p.status = 'pending'
    order by p.requested_at
    limit 1
    for update skip locked
  )
  returning b.id into v_id;
  return v_id;
end;
$$;

create or replace function public.backup_finish(
  p_id bigint,
  p_ok boolean,
  p_object_key text default null,
  p_size_bytes bigint default null,
  p_error text default null
)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
begin
  update public.backup_requests
  set status = case when p_ok then 'done' else 'failed' end,
      finished_at = now(),
      object_key = case when p_ok then p_object_key end,
      size_bytes = case when p_ok then p_size_bytes end,
      error = case when p_ok then null else left(coalesce(p_error, 'error'), 500) end
  where id = p_id and status = 'running';
end;
$$;

revoke all on function public.backup_row(public.backup_requests) from public, anon, authenticated;
revoke all on function public.request_backup() from public, anon, authenticated;
revoke all on function public.list_backups(int) from public, anon, authenticated;
revoke all on function public.backup_claim() from public, anon, authenticated;
revoke all on function public.backup_finish(bigint, boolean, text, bigint, text)
  from public, anon, authenticated;
grant execute on function public.request_backup() to authenticated;
grant execute on function public.list_backups(int) to authenticated;

insert into public.app_migrations (id) values ('027_backup_requests') on conflict (id) do nothing;

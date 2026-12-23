-- 029_restore_requests.sql · Khôi phục hệ thống từ bản sao lưu R2, xác nhận bằng OTP (P6-35, D-67)
--
-- Làm gì:     bảng restore_requests: yêu cầu khôi phục + mã OTP (chỉ lưu HMAC). Luồng:
--               Edge Function `restore` (kiểm is_admin + email nằm trong STUDYVAULT_RESTORE_ADMINS
--               của .env trên VPS) → restore_code_create() → gửi mã qua email → restore_code_confirm()
--               đúng mã thì dòng thành `pending` → cron root trên VPS (restore-r2.sh) nhận bằng
--               restore_claim(), tự kiểm lại danh sách tin cậy trong .env, tráo database →
--               restore_log() ghi kết quả vào database MỚI (dòng yêu cầu nằm ở database cũ nên không
--               đi theo), hoặc restore_finish() ghi lỗi khi đã quay về database cũ.
--             Không hàm nào cấp cho anon / authenticated: admin trên web không tự gọi được, danh sách
--             tin cậy không nằm trong DB nên không sửa được từ web.
--             Hàm cho service_role: restore_code_create, restore_code_cancel, restore_code_confirm,
--             restore_list. Hàm cho máy chủ (supabase_admin): restore_claim, restore_finish, restore_log.
-- Giới hạn:   mã sống 10 phút, sai tối đa 5 lần; hai lần gửi mã cách nhau ≥ 60 giây, ≤ 5 mã / giờ (cả
--             hệ thống); xác nhận rồi mà máy chủ không nhận trong 15 phút thì bỏ (không khôi phục bất
--             ngờ khi VPS chạy lại sau nhiều giờ).
-- Chạy trước: 002_accounts (profiles).
-- Chạy lại:   an toàn (if not exists, create or replace).
-- Tương thích ngược (D-19): chỉ thêm bảng / hàm mới.
--
-- Đặc tả: docs/project/baseline/12-decisions.md D-67; docs/project/plan/deployment-and-ops.md §5.1.

create table if not exists public.restore_requests (
  id bigint generated always as identity primary key,
  requested_by uuid references public.profiles (id) on delete set null,
  admin_email text not null check (char_length(admin_email) between 3 and 254),
  object_key text not null
    check (object_key ~ '^studyvault/backups/studyvault-[0-9]{8}-[0-9]{6}\.tar\.enc$'),
  size_bytes bigint check (size_bytes is null or size_bytes >= 0),
  status text not null default 'code_sent'
    check (status in ('code_sent', 'pending', 'running', 'done', 'failed', 'expired')),
  code_hash text check (code_hash is null or code_hash ~ '^[0-9a-f]{64}$'),
  code_expires_at timestamptz,
  code_attempts int not null default 0,
  requested_at timestamptz not null default now(),
  confirmed_at timestamptz,
  started_at timestamptz,
  finished_at timestamptz,
  safety_backup text check (safety_backup is null or char_length(safety_backup) <= 120),
  error text check (error is null or char_length(error) <= 500),
  -- Mã chỉ tồn tại khi còn chờ nhập.
  check (status = 'code_sent' or code_hash is null)
);

comment on table public.restore_requests is
  'Yêu cầu khôi phục từ bản sao lưu R2 (P6-35, D-67): Edge Function restore tạo + xác nhận bằng OTP, restore-r2.sh trên VPS thực hiện.';

-- Mỗi lúc chỉ một lần khôi phục chờ / đang chạy.
create unique index if not exists restore_requests_one_open
  on public.restore_requests ((true)) where status in ('pending', 'running');
create index if not exists restore_requests_requested_at_idx
  on public.restore_requests (requested_at desc);

alter table public.restore_requests enable row level security;
revoke all on public.restore_requests from public, anon, authenticated, service_role;

-- Quá hạn: mã chưa nhập, yêu cầu máy chủ không nhận, lần chạy chết hẳn.
create or replace function public.restore_sweep()
returns void
language sql
volatile
security definer
set search_path = ''
as $$
  update public.restore_requests
  set status = case when status = 'code_sent' then 'expired' else 'failed' end,
      code_hash = null,
      finished_at = now(),
      error = case status when 'pending' then 'not_picked_up' when 'running' then 'timeout' end
  where (status = 'code_sent' and code_expires_at <= now())
     or (status = 'pending' and confirmed_at < now() - interval '15 minutes')
     or (status = 'running' and started_at < now() - interval '60 minutes');
$$;

create or replace function public.restore_admin_ok(p_user uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.profiles p
    where p.id = p_user and p.role = 'admin' and not p.disabled
  );
$$;

create or replace function public.restore_code_create(
  p_user uuid,
  p_email text,
  p_object_key text,
  p_size_bytes bigint,
  p_code_hash text
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v public.restore_requests;
  v_wait int;
begin
  perform pg_advisory_xact_lock(hashtext('studyvault.restore'));
  if not public.restore_admin_ok(p_user) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  perform public.restore_sweep();
  if exists (select 1 from public.restore_requests r where r.status in ('pending', 'running')) then
    raise exception 'restore_in_progress' using errcode = 'P0001';
  end if;

  -- Thư gửi hỏng (error = email_failed) không bắt đợi 60 giây, nhưng vẫn tính vào trần mỗi giờ.
  select ceil(extract(epoch from (greatest(
           (select max(r.requested_at) + interval '60 seconds' from public.restore_requests r
            where r.error is distinct from 'email_failed'),
           (select r.requested_at + interval '1 hour' from public.restore_requests r
            order by r.requested_at desc offset 4 limit 1)
         ) - now())))::int
    into v_wait;
  if v_wait > 0 then
    raise exception 'rate_limited' using errcode = 'P0001', detail = v_wait::text;
  end if;

  -- Mã mới làm mã cũ hết hiệu lực.
  update public.restore_requests
  set status = 'expired', code_hash = null, finished_at = now()
  where status = 'code_sent';

  insert into public.restore_requests
    (requested_by, admin_email, object_key, size_bytes, code_hash, code_expires_at)
  values
    (p_user, lower(p_email), p_object_key, p_size_bytes, p_code_hash, now() + interval '10 minutes')
  returning * into v;
  return jsonb_build_object('id', v.id, 'expires_at', v.code_expires_at);
end;
$$;

-- Thư không gửi được.
create or replace function public.restore_code_cancel(p_id bigint)
returns void
language sql
volatile
security definer
set search_path = ''
as $$
  update public.restore_requests
  set status = 'failed', code_hash = null, finished_at = now(), error = 'email_failed'
  where id = p_id and status = 'code_sent';
$$;

-- Trả { ok, error?, attempts_left? } thay vì raise khi mã sai: raise sẽ huỷ luôn lần đếm.
create or replace function public.restore_code_confirm(
  p_id bigint,
  p_user uuid,
  p_email text,
  p_code_hash text
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v public.restore_requests;
  c_max constant int := 5;
begin
  perform pg_advisory_xact_lock(hashtext('studyvault.restore'));
  if not public.restore_admin_ok(p_user) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  perform public.restore_sweep();

  select * into v from public.restore_requests r
  where r.id = p_id and r.requested_by = p_user and r.admin_email = lower(p_email)
  for update;
  if not found or v.status <> 'code_sent' then
    return jsonb_build_object('ok', false, 'error', 'code_expired');
  end if;

  if v.code_hash is distinct from p_code_hash then
    update public.restore_requests
    set code_attempts = code_attempts + 1,
        status = case when code_attempts + 1 >= c_max then 'expired' else status end,
        code_hash = case when code_attempts + 1 >= c_max then null else code_hash end,
        finished_at = case when code_attempts + 1 >= c_max then now() end,
        error = case when code_attempts + 1 >= c_max then 'too_many_attempts' end
    where id = v.id
    returning * into v;
    if v.status = 'expired' then
      return jsonb_build_object('ok', false, 'error', 'code_expired');
    end if;
    return jsonb_build_object('ok', false, 'error', 'code_wrong',
      'attempts_left', c_max - v.code_attempts);
  end if;

  update public.restore_requests
  set status = 'pending', code_hash = null, confirmed_at = now()
  where id = v.id;
  return jsonb_build_object('ok', true);
end;
$$;

create or replace function public.restore_list(p_limit int default 5)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
begin
  perform public.restore_sweep();
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', r.id, 'object_key', r.object_key, 'status', r.status, 'admin_email', r.admin_email,
      'requested_at', r.requested_at, 'started_at', r.started_at, 'finished_at', r.finished_at,
      'safety_backup', r.safety_backup, 'error', r.error) order by r.requested_at desc, r.id desc)
    from (
      select * from public.restore_requests
      where status in ('pending', 'running', 'done', 'failed')
      order by requested_at desc, id desc
      limit least(greatest(coalesce(p_limit, 5), 1), 50)
    ) r
  ), '[]'::jsonb);
end;
$$;

-- Máy chủ ------------------------------------------------------------------------------------

create or replace function public.restore_claim()
returns table (id bigint, object_key text, admin_email text)
language plpgsql
volatile
security definer
set search_path = ''
as $$
begin
  perform public.restore_sweep();
  -- Người yêu cầu bị khoá / hạ quyền sau khi nhập mã thì không chạy.
  update public.restore_requests r
  set status = 'failed', finished_at = now(), error = 'forbidden'
  where r.status = 'pending' and not public.restore_admin_ok(r.requested_by);

  return query
  update public.restore_requests r
  set status = 'running', started_at = now()
  where r.status = 'pending'
  returning r.id, r.object_key, r.admin_email;
end;
$$;

create or replace function public.restore_finish(
  p_id bigint, p_ok boolean, p_safety text, p_error text
)
returns void
language sql
volatile
security definer
set search_path = ''
as $$
  update public.restore_requests
  set status = case when p_ok then 'done' else 'failed' end,
      finished_at = now(),
      safety_backup = left(p_safety, 120),
      error = case when p_ok then null else left(coalesce(p_error, 'error'), 500) end
  where id = p_id and status = 'running';
$$;

-- Gọi trong database vừa khôi phục: đóng các dòng mở chụp theo bản sao lưu, thêm dòng "xong".
-- p_email / p_key null khi khôi phục bằng tay trên máy chủ.
create or replace function public.restore_log(
  p_email text, p_key text, p_size_bytes bigint, p_safety text
)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
begin
  update public.restore_requests
  set status = 'expired', code_hash = null, finished_at = now()
  where status in ('code_sent', 'pending', 'running');
  if p_key is null then
    return;
  end if;
  insert into public.restore_requests
    (requested_by, admin_email, object_key, size_bytes, status, started_at, finished_at, safety_backup)
  values (
    (select u.id from auth.users u join public.profiles p on p.id = u.id
     where lower(u.email) = lower(p_email) limit 1),
    coalesce(lower(p_email), 'ssh'), p_key, p_size_bytes, 'done', now(), now(), left(p_safety, 120));
end;
$$;

revoke all on function public.restore_sweep() from public, anon, authenticated, service_role;
revoke all on function public.restore_admin_ok(uuid) from public, anon, authenticated, service_role;
revoke all on function public.restore_code_create(uuid, text, text, bigint, text)
  from public, anon, authenticated, service_role;
revoke all on function public.restore_code_cancel(bigint)
  from public, anon, authenticated, service_role;
revoke all on function public.restore_code_confirm(bigint, uuid, text, text)
  from public, anon, authenticated, service_role;
revoke all on function public.restore_list(int) from public, anon, authenticated, service_role;
revoke all on function public.restore_claim() from public, anon, authenticated, service_role;
revoke all on function public.restore_finish(bigint, boolean, text, text)
  from public, anon, authenticated, service_role;
revoke all on function public.restore_log(text, text, bigint, text)
  from public, anon, authenticated, service_role;
grant execute on function public.restore_code_create(uuid, text, text, bigint, text) to service_role;
grant execute on function public.restore_code_cancel(bigint) to service_role;
grant execute on function public.restore_code_confirm(bigint, uuid, text, text) to service_role;
grant execute on function public.restore_list(int) to service_role;

insert into public.app_migrations (id) values ('029_restore_requests') on conflict (id) do nothing;

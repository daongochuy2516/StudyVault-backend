-- 001_init.sql · Khởi tạo
--
-- Làm gì:     bật extension cần dùng, tạo bảng app_migrations (ghi file nào đã chạy)
--             và hàm trigger dùng chung set_updated_at().
-- Chạy trước: không có (file đầu tiên).
-- Chạy lại:   an toàn.
--
-- Cách chạy: Supabase Dashboard → SQL Editor → dán toàn bộ file → Run. Xem supabase/README.md.

-- Extension ---------------------------------------------------------------

-- bcrypt cho mật khẩu không gian, gen_random_bytes cho mã mời (Phase 1).
create extension if not exists pgcrypto with schema extensions;

-- Job định kỳ: dọn unlock_attempts, quyền mở khoá hết hạn, file mồ côi (Phase 1+).
create extension if not exists pg_cron with schema pg_catalog;

-- Sổ ghi migration ---------------------------------------------------------
-- Mỗi file migration kết thúc bằng một dòng insert vào đây, để biết prod đã chạy tới file nào:
--   select * from public.app_migrations order by id;

create table if not exists public.app_migrations (
  id text primary key,
  applied_at timestamptz not null default now()
);

comment on table public.app_migrations is
  'File migration nào đã chạy. Mỗi file tự ghi dòng của mình ở cuối. Chỉ đọc trong SQL Editor.';

alter table public.app_migrations enable row level security;
-- Không có policy và thu hồi quyền: client (anon / authenticated) không đọc, không ghi được.
revoke all on table public.app_migrations from anon, authenticated;

-- Hàm dùng chung -----------------------------------------------------------

create or replace function public.set_updated_at()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

comment on function public.set_updated_at() is
  'Trigger before update: đặt cột updated_at = now().';

-- Ghi sổ -------------------------------------------------------------------

insert into public.app_migrations (id) values ('001_init') on conflict (id) do nothing;

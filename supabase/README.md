# Cài database StudyVault trên Supabase cloud

Làm theo thứ tự từ trên xuống là dựng được database giống hệt bản đang chạy, không cần Docker hay Supabase CLI. Quy ước migration: [D-17](../docs/project/baseline/12-decisions.md), chỉ có một project prod: [D-19](../docs/project/baseline/12-decisions.md).

## 1. Tạo project

1. [supabase.com/dashboard](https://supabase.com/dashboard) → **New project**.
2. Tên `studyvault`, region **Southeast Asia (Singapore)**, gói Free.
3. Lưu **mật khẩu database** vào trình quản lý mật khẩu (cần cho sao lưu).
4. Project Settings → API: ghi lại **Project URL**, **publishable key** (`sb_publishable_...`) và **Project ref** (chuỗi trong URL).

## 2. Chạy migration

SQL Editor → **New query** → dán **toàn bộ** một file → **Run**. Lần lượt từng file theo bảng, không bỏ file nào.

| File | Làm gì | Phase |
| --- | --- | --- |
| [`001_init.sql`](migrations/001_init.sql) | Extension `pgcrypto`, `pg_cron`; bảng `app_migrations`; hàm `set_updated_at()` | 0 |

Kiểm tra đã chạy tới đâu:

```sql
select * from public.app_migrations order by id;
```

Luật khi thêm file mới:

- Đặt tên `NNN_ten.sql` (số tiếp theo), đầu file ghi: làm gì, cần file nào chạy trước, chạy lại có an toàn không.
- Cuối file luôn có `insert into public.app_migrations (id) values ('NNN_ten') on conflict (id) do nothing;`.
- **Không sửa file đã chạy ở prod.** Sửa hàm thì viết file mới với `create or replace`.
- Thêm một dòng vào bảng ở trên trong cùng PR.
- Không dùng `supabase db push` vào prod: bảng lịch sử của CLI sẽ lệch với các file chạy tay.

## 3. Cấu hình Auth

Authentication → Sign In / Providers:

- **Email**: bật. **Confirm email**: tắt ([D-21](../docs/project/baseline/12-decisions.md)).
- **Allow new users to sign up**: **giữ bật**. Tắt là hỏng cả đăng nhập ẩn danh (mở khoá không gian có mật khẩu) lẫn đăng ký bằng mã mời. Hàng rào chặn người lạ là trigger trong database (Phase 1).
- **Allow anonymous sign-ins**: bật.

Mật khẩu: độ dài tối thiểu **8**; bật leaked password protection nếu gói cho phép.

Attack Protection → **CAPTCHA**: bật, nhà cung cấp Cloudflare Turnstile, dán **secret key** của Turnstile. Site key (công khai) đặt ở Netlify (mục 5).

URL Configuration:

- Site URL: `https://studyvault.netlify.app` (hoặc domain riêng).
- Redirect URLs: `http://localhost:5173/**`, `https://deploy-preview-*--studyvault.netlify.app/**`.

Emails / SMTP: để mặc định. Bộ gửi mặc định chỉ gửi tới email thành viên team của project, nên chưa dùng cho người học được. Khi cần thì cấu hình SMTP riêng (Phase 6).

Tên các mục trong Dashboard có thể đổi theo thời gian; nếu không thấy thì tìm theo tên cài đặt.

## 4. Edge Functions và admin đầu tiên

Có từ Phase 1 (`admin-users`, cách phong admin đầu tiên). Phần này sẽ được viết khi làm Phase 1.

## 5. Biến môi trường

Netlify → Site configuration → Environment variables (áp cho cả Production và Deploy Previews, vì chỉ có một project):

| Biến | Giá trị |
| --- | --- |
| `VITE_SUPABASE_URL` | Project URL |
| `VITE_SUPABASE_PUBLISHABLE_KEY` | publishable key. **Không bao giờ** dùng `service_role` / secret key |
| `VITE_TURNSTILE_SITE_KEY` | site key của Turnstile |

Máy dev: chép `.env.example` thành `.env.local` ở thư mục gốc rồi điền như trên.

## 6. Dành cho người phát triển

- Sinh kiểu TypeScript sau khi chạy migration: đặt `SUPABASE_PROJECT_ID` (Project ref) và `SUPABASE_ACCESS_TOKEN` (Account → Access Tokens) trong `.env.local`, rồi `npm run gen:types`.
- Test pgTAP (`supabase/tests/`) chạy trong CI trên Supabase local dựng từ chính các file `migrations/`. Máy có Docker thì chạy được tại chỗ: `npx supabase db start` rồi `npm run test:db`.

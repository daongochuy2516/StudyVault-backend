# StudyVault backend

Phần máy chủ của StudyVault: Supabase self-host (Postgres + RLS, Auth, Storage, Edge Functions) trên VPS, migration, test pgTAP, Worker Cloudflare.

Repo này là submodule `backend/` của [StudyVault](https://github.com/daongochuy2516/StudyVault) (tài liệu thiết kế, luật dự án). Giao diện nằm ở [StudyVault-frontend](https://github.com/daongochuy2516/StudyVault-frontend).

## Nội dung

| Ở đâu | Cái gì |
| --- | --- |
| `supabase/migrations/` | `NNN_ten.sql`, chạy lần lượt lên prod bằng `npm run db -- migrate` |
| `supabase/tests/` | pgTAP; `000_smoke` kiểm mọi bảng bật RLS, mọi hàm security definer có `search_path`, mọi view `security_invoker` |
| `supabase/functions/` | Edge Functions (Deno), đưa lên VPS bằng `npm run functions:deploy` |
| `supabase/schema.sql` | Toàn bộ schema trong một file, chỉ để đọc (không tự cập nhật; dựng database bằng `migrations/`) |
| `supabase/selfhost/` | Lớp phủ Docker Compose, edge-gw (Envoy), script sao lưu |
| `supabase/seed.sql`, `config.jsonc` | Dữ liệu mẫu và cấu hình cho Supabase local (CI, e2e của frontend) |
| `workers/` | Worker Cloudflare `files` (R2) và `sandbox` (trang HTML), mỗi cái có `package.json` riêng |
| `tests/` | Vitest cho Edge Function (chạy bằng Node, không cần Supabase) |

Hướng dẫn dựng và vận hành: [`supabase/README.md`](supabase/README.md).

## Lệnh

Cần Node 22 trở lên. `cp .env.example .env.local` rồi đặt `SUPABASE_SSH` (máy dev SSH được vào VPS bằng khoá).

```bash
npm ci
npm run db -- status          # migration nào đã chạy ở prod
npm run db -- migrate         # sao lưu rồi chạy các file còn chờ, mỗi file một transaction
npm run db -- sql "select 1"  # chạy SQL ở prod (lệnh phá dữ liệu phải hỏi chủ dự án trước)
npm run functions:deploy      # chép Edge Functions lên VPS, tạo lại container functions
npm test                      # Vitest: Edge Function admin-users, Worker sandbox
npm run test:db               # pgTAP, cần Docker: npx supabase db start trước
npm run check:parity -- ../frontend   # bộ mẫu chấm 013_srs khớp bản sao ở frontend
npm run format:check
```

Sau khi chạy migration, sinh lại kiểu TypeScript ở repo frontend: `npm run gen:types`.

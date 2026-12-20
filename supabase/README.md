# Cài database StudyVault (Supabase self-host)

Supabase chạy bằng Docker Compose trên VPS riêng, ra Internet qua Cloudflare Tunnel tại `https://stvapi.daongochuy.qzz.io` ([D-24](../docs/project/baseline/12-decisions.md)). Làm theo thứ tự từ trên xuống là dựng được database giống hệt bản đang chạy. Quy ước migration: [D-17](../docs/project/baseline/12-decisions.md), chỉ có một bản prod: [D-19](../docs/project/baseline/12-decisions.md).

Các lệnh dưới đây chạy trên VPS (Ubuntu 24.04, user `ubuntu`) nếu không ghi khác. `<ip>` là IP của VPS.

**Mọi thứ của dự án trên VPS nằm trong `~/workspace/studyvault/`** (quy ước của VPS: mỗi dự án một thư mục trong `~/workspace`, không để gì ở thẳng `~`):

```
~/workspace/studyvault/
├─ supabase-project/   bộ Docker Compose đang chạy (.env, volumes/ chứa dữ liệu DB và Storage)
└─ backup.sh           script sao lưu (cron root)
```

```
Trình duyệt ──HTTPS──▶ Cloudflare ──tunnel──▶ cloudflared (VPS) ──▶ 127.0.0.1:8000 (api-gw) ──▶ auth / rest / storage / functions / realtime
Máy dev ──ssh -L──▶ 127.0.0.1:8000 trên VPS ──▶ Studio (basic auth)
```

## 1. Dựng Supabase trên VPS

### 1.1 Kiểm tra máy

```bash
df -h /                                         # cần ≥ 40 GB trống
docker --version; docker compose version        # Compose ≥ 2.24.4
sudo ss -tlnp | grep -E ':(8000|5432|6543)\b'   # phải không ra gì (cổng còn trống)
systemctl status cloudflared --no-pager         # cloudflared chạy như dịch vụ của máy
```

- Cổng nào đã bị chiếm thì dừng việc lại, báo để đổi cổng trong lớp phủ (mục 1.4).
- cloudflared chạy trong Docker chứ không phải dịch vụ của máy thì `127.0.0.1` ở mục 1.6 không trỏ tới VPS. Lúc đó chạy cloudflared với `--network host`.

Chưa có Docker thì cài bằng script chính thức. Có sẵn Docker rồi vẫn phải thêm `ubuntu` vào nhóm `docker` (báo `permission denied ... docker.sock` là thiếu bước này), rồi đăng xuất, đăng nhập lại:

```bash
curl -fsSL https://get.docker.com | sudo sh   # bỏ qua nếu đã có Docker
sudo usermod -aG docker ubuntu
```

### 1.2 Lấy bộ Docker của Supabase

Ghim theo tag phát hành. Lần đầu cài là `self-hosted/v0.8.6`; nâng cấp xem mục 7.

```bash
mkdir -p ~/workspace/studyvault && cd ~/workspace/studyvault
git clone --depth 1 --branch self-hosted/v0.8.6 https://github.com/supabase/supabase /tmp/supabase-src
mkdir supabase-project
cp -rf /tmp/supabase-src/docker/. supabase-project
rm -rf /tmp/supabase-src            # chỉ cần thư mục docker/; update.sh tự tải bản mới khi nâng cấp
cd supabase-project
cp .env.example .env
printf 'ref=self-hosted/v0.8.6\n' > .supabase-version
```

### 1.3 Điền `.env`

Sinh khoá (hai script ghi thẳng vào `.env`, bản cũ giữ ở `.env.old`):

```bash
sh utils/generate-keys.sh --update-env
sh utils/add-new-auth-keys.sh --update-env
```

Mở `nano .env`. **Mọi giá trị mặc định đều phải đổi trước lần chạy đầu.** Ở `self-hosted/v0.8.6`, `generate-keys.sh` đã sinh đủ các biến dưới đây (kể cả `POSTGRES_PASSWORD`, `DASHBOARD_PASSWORD`); bản khác thì kiểm lại, biến nào còn giá trị mẫu thì tự sinh:

| Biến | Sinh bằng |
| --- | --- |
| `POSTGRES_PASSWORD` | `openssl rand -hex 24` (chỉ chữ và số) |
| `DASHBOARD_PASSWORD` | `openssl rand -hex 24` (không ký tự đặc biệt); `DASHBOARD_USERNAME` tuỳ chọn |
| `SECRET_KEY_BASE` | `openssl rand -base64 48` |
| `VAULT_ENC_KEY` | `openssl rand -hex 16` (đúng 32 ký tự) |
| `REALTIME_DB_ENC_KEY` | `openssl rand -hex 8` (đúng 16 ký tự) |
| `PG_META_CRYPTO_KEY`, `LOGFLARE_PUBLIC_ACCESS_TOKEN`, `LOGFLARE_PRIVATE_ACCESS_TOKEN` | `openssl rand -base64 24` |
| `S3_PROTOCOL_ACCESS_KEY_ID` / `S3_PROTOCOL_ACCESS_KEY_SECRET` | `openssl rand -hex 16` / `openssl rand -hex 32` |

`JWT_SECRET`, `ANON_KEY`, `SERVICE_ROLE_KEY`, `SUPABASE_PUBLISHABLE_KEY`, `SUPABASE_SECRET_KEY`, `JWT_KEYS`, `JWT_JWKS` do script sinh, không sửa tay. Đổi `JWT_SECRET` thì phải sinh lại cả bộ.

Đặt các giá trị sau (thêm dòng nếu chưa có):

```ini
SUPABASE_PUBLIC_URL=https://stvapi.daongochuy.qzz.io
API_EXTERNAL_URL=https://stvapi.daongochuy.qzz.io/auth/v1
SITE_URL=https://studyvault.netlify.app
ADDITIONAL_REDIRECT_URLS=http://localhost:5173/**,https://deploy-preview-*--studyvault.netlify.app/**

# Auth (mục 3)
DISABLE_SIGNUP=false
ENABLE_EMAIL_SIGNUP=true
ENABLE_EMAIL_AUTOCONFIRM=true
ENABLE_ANONYMOUS_USERS=true
ENABLE_PHONE_SIGNUP=false

# Dùng trong docker-compose.studyvault.yml
STUDYVAULT_CAPTCHA_ENABLED=false
TURNSTILE_SECRET_KEY=
```

### 1.4 Bật lớp phủ StudyVault

Chép [`selfhost/docker-compose.studyvault.yml`](selfhost/docker-compose.studyvault.yml) vào `~/workspace/studyvault/supabase-project/` (dán bằng `nano` hoặc `scp` từ máy dev), rồi:

```bash
sh run.sh config add studyvault
sh run.sh config          # danh sách phải có docker-compose.studyvault.yml
```

Lớp phủ làm ba việc:

- Mở các cổng 8000, 5432 và 6543 chỉ trên `127.0.0.1`. Docker mở cổng xuyên qua ufw, nên để mặc định `0.0.0.0` là lộ Studio và Postgres ra Internet.
- Thêm các cài đặt Auth mà file gốc chưa có: mật khẩu tối thiểu 8 ký tự, CAPTCHA Turnstile.
- Cho Auth đọc IP thật từ header `CF-Connecting-IP`, để giới hạn tốc độ tính theo từng người dùng.

### 1.5 Chạy

```bash
docker compose pull
sh run.sh start
docker compose ps                               # mọi dịch vụ "Up ... (healthy)"
sudo ss -tlnp | grep -E ':(8000|5432|6543)\b'   # cả ba phải là 127.0.0.1, không phải 0.0.0.0 / [::]
```

Lưu bí mật vào trình quản lý mật khẩu: `sh run.sh secrets` (trong `~/workspace/studyvault/supabase-project`) (mật khẩu Postgres, mật khẩu Studio, publishable key, secret key).

### 1.6 Cloudflare Tunnel

Chỉ cho API ra ngoài, **không** cho Studio ra ngoài. Thêm một route cho hostname `stvapi.daongochuy.qzz.io` vào tunnel đang chạy trên VPS:

| Trường | Giá trị |
| --- | --- |
| Hostname | `stvapi.daongochuy.qzz.io` |
| Path | `^/(auth\|rest\|realtime\|storage\|functions\|graphql)/v1(/\|$)` |
| Service | `http://127.0.0.1:8000` |

- Tunnel quản lý trên dashboard (cài bằng token): Cloudflare Zero Trust → Networks → Tunnels → chọn tunnel → Public hostname → Add. Path ở dashboard là regex, bỏ các dấu `\` trước `|` (dấu `\` chỉ để bảng Markdown không vỡ).
- Tunnel quản lý bằng file `/etc/cloudflared/config.yml`: thêm rule **trước** rule cuối `http_status:404`, rồi `sudo systemctl restart cloudflared`. Tên miền phải có bản ghi DNS trỏ vào tunnel (`cloudflared tunnel route dns <tên-tunnel> stvapi.daongochuy.qzz.io`):

  ```yaml
  - hostname: stvapi.daongochuy.qzz.io
    path: ^/(auth|rest|realtime|storage|functions|graphql)/v1(/|$)
    service: http://127.0.0.1:8000
  ```

Kiểm tra từ máy dev:

```bash
curl https://stvapi.daongochuy.qzz.io/auth/v1/health -H "apikey: <publishable key>"   # JSON có "version"
curl -I https://stvapi.daongochuy.qzz.io/                                             # 404: Studio không lộ ra ngoài
```

Cloudflare chặn file upload lớn hơn 100 MB ở gói Free. Storage giới hạn 50 MB nên không vướng.

### 1.7 Vào Studio

Studio chỉ vào được qua đường hầm SSH. Trên máy dev:

```bash
ssh -N -L 8000:127.0.0.1:8000 ubuntu@<ip>
```

Mở `http://localhost:8000`, đăng nhập bằng `DASHBOARD_USERNAME` / `DASHBOARD_PASSWORD`.

Kiểm tra extension một lần (SQL Editor): `select name, default_version from pg_available_extensions where name in ('pgcrypto', 'pg_cron');` phải ra đủ hai dòng.

### 1.8 Sao lưu tự động

Chép [`selfhost/backup.sh`](selfhost/backup.sh) vào `~/workspace/studyvault/backup.sh`, rồi:

```bash
chmod +x ~/workspace/studyvault/backup.sh
sudo /home/ubuntu/workspace/studyvault/backup.sh   # chạy thử, phải in "Đã sao lưu"
sudo crontab -e
# thêm dòng:
15 3 * * * PROJECT_DIR=/home/ubuntu/workspace/studyvault/supabase-project /home/ubuntu/workspace/studyvault/backup.sh >> /var/log/studyvault-backup.log 2>&1
```

Bản sao lưu nằm ở `/var/backups/studyvault`, giữ 14 ngày. Nó nằm trên chính VPS, nên thỉnh thoảng phải chép ra ngoài: `scp -r ubuntu@<ip>:/var/backups/studyvault .` (cần `sudo chown` thư mục hoặc chép bằng root).

## 2. Chạy migration

Studio (mục 1.7) → SQL Editor → **New query** → dán **toàn bộ** một file → **Run**. Lần lượt từng file theo bảng, không bỏ file nào.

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

Bản self-host không có trang cài đặt Auth trong Studio. Mọi cài đặt nằm trong `.env` (mục 1.3) và lớp phủ (mục 1.4). Đổi xong chạy `sh run.sh recreate auth`; `restart` không nạp lại biến.

| Cài đặt | Giá trị | Ở đâu |
| --- | --- | --- |
| Đăng ký bằng email | bật | `ENABLE_EMAIL_SIGNUP=true` |
| Cho phép đăng ký mới | **giữ bật**: tắt là hỏng cả đăng nhập ẩn danh lẫn đăng ký bằng mã mời. Hàng rào chặn người lạ là trigger trong database (Phase 1) | `DISABLE_SIGNUP=false` |
| Xác nhận email | tắt ([D-21](../docs/project/baseline/12-decisions.md)) | `ENABLE_EMAIL_AUTOCONFIRM=true` |
| Đăng nhập ẩn danh | bật | `ENABLE_ANONYMOUS_USERS=true` |
| Mật khẩu tối thiểu | 8 | lớp phủ, `GOTRUE_PASSWORD_MIN_LENGTH` |
| CAPTCHA Turnstile | bật khi frontend gửi token (Phase 1) | `.env`: `STUDYVAULT_CAPTCHA_ENABLED=true`, `TURNSTILE_SECRET_KEY=<secret key>` |
| Site URL, Redirect URLs | như mục 1.3 | `SITE_URL`, `ADDITIONAL_REDIRECT_URLS` |

SMTP: để giá trị giả mặc định. Xác nhận email đã tắt, nên MVP không gửi mail. Khi cần thì điền `SMTP_*` bằng dịch vụ thật (ví dụ Resend) ở Phase 6.

## 4. Edge Functions và admin đầu tiên

Có từ Phase 1 (`admin-users`, cách phong admin đầu tiên). Function nằm ở `~/workspace/studyvault/supabase-project/volumes/functions/<tên>/index.ts`. Chép mã vào đó rồi chạy `sh run.sh restart functions`; đổi biến môi trường thì dùng `recreate functions`. Phần chi tiết sẽ viết khi làm Phase 1.

## 5. Biến môi trường

Netlify → Site configuration → Environment variables (áp cho cả Production và Deploy Previews, vì chỉ có một bản prod):

| Biến | Giá trị |
| --- | --- |
| `VITE_SUPABASE_URL` | `https://stvapi.daongochuy.qzz.io` |
| `VITE_SUPABASE_PUBLISHABLE_KEY` | `SUPABASE_PUBLISHABLE_KEY` (`sb_publishable_...`) từ `sh run.sh secrets`. **Không bao giờ** dùng secret key / `SERVICE_ROLE_KEY` |
| `VITE_TURNSTILE_SITE_KEY` | site key của Turnstile |

Máy dev: chép `.env.example` thành `.env.local` ở thư mục gốc rồi điền như trên.

Đổi tên miền API thì sửa cả CSP trong `netlify.toml` (`img-src`, `connect-src`).

## 6. Dành cho người phát triển

- Sinh kiểu TypeScript sau khi chạy migration: đặt `SUPABASE_SSH=ubuntu@<ip>` trong `.env.local` (máy dev phải SSH được vào VPS bằng khoá; khoá không nằm ở `~/.ssh` thì thêm `SUPABASE_SSH_KEY=<đường dẫn khoá>`), rồi `npm run gen:types`. VPS hiện chỉ SSH được qua Tailscale, nên máy dev phải bật Tailscale. Script SSH vào VPS và gọi trình sinh kiểu của container `supabase-meta`, nên máy dev không cần Docker.
- Test pgTAP (`supabase/tests/`) chạy trong CI trên Supabase local dựng từ chính các file `migrations/`. Máy có Docker thì chạy được tại chỗ: `npx supabase db start` rồi `npm run test:db`.

## 7. Vận hành

| Việc | Lệnh (trong `~/workspace/studyvault/supabase-project`) |
| --- | --- |
| Xem trạng thái / log | `docker compose ps`, `sh run.sh logs auth` (hoặc `rest`, `storage`, `functions`, `db`) |
| Khởi động lại | `sh run.sh restart`; đổi `.env` thì `sh run.sh recreate` |
| Nâng cấp Supabase | Sao lưu trước (`sudo /home/ubuntu/workspace/studyvault/backup.sh`), rồi `sh update.sh --dry-run` → `sh update.sh` → `sh run.sh pull` → `sh run.sh recreate`. `update.sh` chỉ sao lưu file cấu hình, không sao lưu dữ liệu |
| Khôi phục database | `docker exec -i -e PGPASSWORD=<POSTGRES_PASSWORD> supabase-db pg_restore -h 127.0.0.1 -U supabase_admin -d postgres --clean --if-exists < db-....dump`. **Chưa thử**: phải thử một lần trên máy khác trước MVP |
| Khôi phục Storage | Dừng (`sh run.sh stop`), giải nén `storage-....tgz` vào `volumes/`, rồi chạy lại |
| Đổi mật khẩu Postgres | `sh utils/db-passwd.sh` rồi `sh run.sh recreate` |
| Lộ secret key | `sh utils/rotate-new-api-keys.sh --update-env` → `sh run.sh recreate`; nếu publishable key cũng đổi thì cập nhật lên Netlify |

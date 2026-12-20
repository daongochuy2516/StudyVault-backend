# Cài database StudyVault (Supabase self-host)

Supabase chạy bằng Docker Compose trên VPS riêng, ra Internet qua Cloudflare Tunnel: API tại `https://stvapi.daongochuy.qzz.io` ([D-24](../docs/project/baseline/12-decisions.md)), Studio tại `https://stvstudio.daongochuy.qzz.io` sau Cloudflare Access ([D-26](../docs/project/baseline/12-decisions.md)). Làm theo thứ tự từ trên xuống là dựng được database giống hệt bản đang chạy. Quy ước migration: [D-17](../docs/project/baseline/12-decisions.md), chỉ có một bản prod: [D-19](../docs/project/baseline/12-decisions.md).

Các lệnh dưới đây chạy trên VPS (Ubuntu 24.04, user `ubuntu`) nếu không ghi khác. `<ip>` là IP của VPS.

**Mọi thứ của dự án trên VPS nằm trong `~/workspace/studyvault/`** (quy ước của VPS: mỗi dự án một thư mục trong `~/workspace`, không để gì ở thẳng `~`):

```
~/workspace/studyvault/
├─ supabase-project/   bộ Docker Compose đang chạy (.env, volumes/ chứa dữ liệu DB và Storage)
│  ├─ docker-compose.studyvault.yml   lớp phủ (mục 1.4)
│  └─ volumes/studyvault/edge-gw/     cấu hình edge-gw (mục 1.4)
└─ backup.sh           script sao lưu (cron root)
```

```
Trình duyệt ─▶ Cloudflare ─tunnel─▶ cloudflared ─▶ 127.0.0.1:8001 (edge-gw, chỉ đường dẫn API) ─▶ api-gw:8000 ─▶ auth / rest / storage / functions / realtime
Chủ dự án ─▶ Cloudflare Access ─tunnel─▶ cloudflared ─▶ 127.0.0.1:8100 (edge-gw, kiểm JWT Access, gắn basic auth) ─▶ api-gw:8000 ─▶ Studio
Dự phòng: máy dev ─ssh -L─▶ 127.0.0.1:8000 (api-gw) ─▶ Studio (nhập basic auth)
```

## 1. Dựng Supabase trên VPS

### 1.1 Kiểm tra máy

```bash
df -h /                                         # cần ≥ 40 GB trống
docker --version; docker compose version        # Compose ≥ 2.24.4
sudo ss -tlnp | grep -E ':(8000|8001|8100|5432|6543)\b'   # phải không ra gì (cổng còn trống)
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
SITE_URL=https://studyvault.daongochuy.qzz.io
ADDITIONAL_REDIRECT_URLS=http://localhost:5173/**,https://studyvault.netlify.app/**,https://deploy-preview-*--studyvault.netlify.app/**

# Auth (mục 3)
DISABLE_SIGNUP=false
ENABLE_EMAIL_SIGNUP=true
ENABLE_EMAIL_AUTOCONFIRM=true
ENABLE_ANONYMOUS_USERS=true
ENABLE_PHONE_SIGNUP=false

# Dùng trong docker-compose.studyvault.yml
STUDYVAULT_CAPTCHA_ENABLED=false
TURNSTILE_SECRET_KEY=
# Studio qua Cloudflare Access (mục 1.7). Để trống thì cổng Studio của edge-gw chặn mọi request
CF_ACCESS_TEAM_DOMAIN=     # <team>.cloudflareaccess.com (hiện: daongochuy.cloudflareaccess.com)
CF_ACCESS_AUD=             # Application Audience (AUD) Tag, 64 ký tự hex
CF_ACCESS_OWNER_EMAIL=     # email đăng nhập Access của chủ dự án; JWT của email khác bị chặn
```

### 1.4 Bật lớp phủ StudyVault

Chép [`selfhost/docker-compose.studyvault.yml`](selfhost/docker-compose.studyvault.yml) vào `~/workspace/studyvault/supabase-project/`, và hai file trong [`selfhost/edge-gw/`](selfhost/edge-gw/) vào `~/workspace/studyvault/supabase-project/volumes/studyvault/edge-gw/` (dùng `scp` từ máy dev), rồi:

```bash
sh run.sh config add studyvault
sh run.sh config          # danh sách phải có docker-compose.studyvault.yml
```

Lớp phủ làm bốn việc:

- Mở các cổng 8000, 5432 và 6543 chỉ trên `127.0.0.1`. Docker mở cổng xuyên qua ufw, nên để mặc định `0.0.0.0` là lộ Studio và Postgres ra Internet.
- Thêm **edge-gw** (Envoy, D-26), cổng vào duy nhất của cloudflared. Cổng `127.0.0.1:8001` chuẩn hoá đường dẫn rồi chỉ cho qua đường dẫn API. Cổng `127.0.0.1:8100` chỉ phục vụ Studio: nhận request có JWT Cloudflare Access hợp lệ của đúng `CF_ACCESS_OWNER_EMAIL`, chặn request ghi đến từ trang khác (CSRF), rồi tự gắn basic auth của Studio. Container chạy bằng user `envoy`, hệ thống file chỉ đọc, bỏ hết capability. edge-gw nén brotli/gzip mọi phản hồi văn bản trước khi đẩy lên tunnel, vì đường lên của VPS chỉ khoảng 1 Mbit/s ([R-14](../docs/project/plan/risks.md)); Studio không tự nén (lần tải đầu khoảng 11 MB JS, nén còn khoảng 3 MB). Log edge-gw có dung lượng gửi đi và thời gian xử lý từng request. Zone `daongochuy.qzz.io` bật Tiered Cache (Smart topology) để các điểm Cloudflare lấy file từ cache của nhau thay vì về VPS.
- Thêm các cài đặt Auth mà file gốc chưa có: mật khẩu tối thiểu 8 ký tự, CAPTCHA Turnstile.
- Cho Auth đọc IP thật từ header `CF-Connecting-IP`, để giới hạn tốc độ tính theo từng người dùng.

### 1.5 Chạy

```bash
docker compose pull
sh run.sh start
docker compose ps                               # mọi dịch vụ "Up ... (healthy)"
sudo ss -tlnp | grep -E ':(8000|8001|8100|5432|6543)\b'   # tất cả phải là 127.0.0.1, không phải 0.0.0.0 / [::]
```

Lưu bí mật vào trình quản lý mật khẩu: `sh run.sh secrets` (trong `~/workspace/studyvault/supabase-project`) (mật khẩu Postgres, mật khẩu Studio, publishable key, secret key).

### 1.6 Cloudflare Tunnel

Hai hostname, cả hai trỏ vào **edge-gw**, **không bao giờ** trỏ vào `127.0.0.1:8000`. api-gw chuẩn hoá `../` rồi mới định tuyến, nên `https://stvapi.../rest/v1/../../project/default` vào thẳng Studio (đã thử, chỉ còn basic auth chặn). edge-gw chuẩn hoá trước rồi mới lọc, nên đường đó bị 404.

| Hostname | Path | Service |
| --- | --- | --- |
| `stvapi.daongochuy.qzz.io` | `^/(auth\|rest\|realtime\|storage\|functions\|graphql)/v1(/\|$)` | `http://127.0.0.1:8001` |
| `stvstudio.daongochuy.qzz.io` | (để trống) | `http://127.0.0.1:8100` |

- Tunnel quản lý trên dashboard (cài bằng token): Cloudflare Zero Trust → Networks → Tunnels → chọn tunnel → Public hostname → Add. Path ở dashboard là regex, bỏ các dấu `\` trước `|` (dấu `\` chỉ để bảng Markdown không vỡ).
- Tunnel quản lý bằng file `/etc/cloudflared/config.yml`: thêm rule **trước** rule cuối `http_status:404`, rồi `sudo systemctl restart cloudflared`. Mỗi tên miền cần bản ghi DNS trỏ vào tunnel (`cloudflared tunnel route dns <tên-tunnel> <hostname>`).
- Hostname `stvstudio` chỉ thêm **sau** khi đã tạo ứng dụng Access (mục 1.7). Thêm trước cũng không lộ gì (edge-gw trả 401 khi thiếu JWT), nhưng làm đúng thứ tự cho gọn.

Kiểm tra từ máy dev:

```bash
curl https://stvapi.daongochuy.qzz.io/auth/v1/health -H "apikey: <publishable key>"     # JSON có "version"
curl -I https://stvapi.daongochuy.qzz.io/                                               # 404
curl -s -o /dev/null -w '%{http_code}\n' --path-as-is \
  https://stvapi.daongochuy.qzz.io/rest/v1/../../project/default                        # 404 (không phải 401)
curl -I https://stvstudio.daongochuy.qzz.io/                                            # 302 sang trang đăng nhập Access
```

Cloudflare chặn file upload lớn hơn 100 MB ở gói Free. Storage giới hạn 50 MB nên không vướng.

### 1.7 Vào Studio

**Cách chính: Cloudflare Access** (không cần mật khẩu Studio). Đã dựng sẵn; dựng lại từ đầu thì làm trên Cloudflare Zero Trust (hoặc bằng `cf` CLI, như lần đầu):

1. **Access → Applications → Add an application → Self-hosted.** Tên `StudyVault Studio`, domain `stvstudio.daongochuy.qzz.io`, session duration `8h` (edge-gw kiểm JWT offline, thu hồi phiên không có tác dụng ngay, nên giữ ngắn). Trong **Advanced settings → Cookie settings**: SameSite `Strict`, bật HTTP Only.
2. **Policy:** dùng policy dùng chung `owner only` (Allow, Include → Emails → email chủ dự án). Không thêm ai khác.
3. **Login method:** bật **Allow One Client (WARP) authentication identity** (máy đã đăng nhập Cloudflare One Client bằng email chủ dự án thì vào thẳng, không hiện trang đăng nhập; tổ chức đã bật sẵn ở Settings → Authentication → WARP authentication identity, phiên 2160 giờ). One Client chạy split tunnel kiểu Include, nên `stvstudio.daongochuy.qzz.io` phải nằm trong danh sách Include của profile thiết bị (Settings → WARP Client → Device settings → profile → Split Tunnels): đã thêm vào profile mặc định và profile "ugcstudio auth client". Máy không có One Client thì dùng One-time PIN (mã gửi qua email), bật "Instant Auth".
4. Chép **Application Audience (AUD) Tag** của ứng dụng. Team domain xem ở **Settings → Custom Pages**: `daongochuy.cloudflareaccess.com`.
5. Trên VPS điền `CF_ACCESS_TEAM_DOMAIN`, `CF_ACCESS_AUD`, `CF_ACCESS_OWNER_EMAIL` vào `.env` (mục 1.3), rồi `docker compose up -d edge-gw`. Log phải **không** có dòng "chưa đặt hoặc sai dạng": `docker logs supabase-edge-gw | head`.
6. Thêm hostname `stvstudio` vào tunnel (mục 1.6). Ở **Additional application settings → Access** của hostname đó, bật **Protect with Access** (team `daongochuy`, AUD ở bước 4), để cloudflared cũng kiểm JWT (hai lớp).

Mở `https://stvstudio.daongochuy.qzz.io`: máy đang bật Cloudflare One Client thì vào thẳng Studio; máy khác thì nhập email, nhập mã nhận được.

Cách hoạt động: Cloudflare Access gắn header `Cf-Access-Jwt-Assertion` (JWT ký bằng khoá của team) vào mọi request đã đăng nhập. edge-gw kiểm chữ ký theo JWKS `https://<team>.cloudflareaccess.com/cdn-cgi/access/certs`, kiểm `iss`, `aud` và `email` (phải là `CF_ACCESS_OWNER_EMAIL`), chặn request ghi có `Origin` / `Sec-Fetch-Site` từ trang khác, rồi mới chuyển vào api-gw kèm basic auth. Thiếu hoặc sai JWT thì trả 401, sai email thì 403. Cổng 8100 chỉ mở trên `127.0.0.1`, nên chỉ cloudflared trên VPS gọi tới được. Hostname này chỉ phục vụ Studio: các đường dẫn API, `/pg/`, `/mcp` trả 404.

**Câu lệnh chạy lâu (trên 100 giây)** không chạy qua `stvstudio`: Cloudflare cắt kết nối ở khoảng 100 giây (lỗi 524) trong khi câu lệnh có thể vẫn chạy tiếp trong Postgres. Migration nặng hoặc backfill thì dùng cách dự phòng bên dưới. Gặp 524 thì xem `select * from public.app_migrations` trước khi chạy lại.

**Cách dự phòng: đường hầm SSH** (khi Cloudflare Access trục trặc). Trên máy dev:

```bash
ssh -N -L 8000:127.0.0.1:8000 ubuntu@<ip>
```

Mở `http://localhost:8000`, đăng nhập bằng `DASHBOARD_USERNAME` / `DASHBOARD_PASSWORD` (vẫn phải giữ mật khẩu này mạnh: nó là lớp chặn cuối của cổng 8000).

Kiểm tra extension một lần (`npm run db -- sql "..."` hoặc SQL Editor): `select name, default_version from pg_available_extensions where name in ('pgcrypto', 'pg_cron');` phải ra đủ hai dòng.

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

Từ máy dev (cần `SUPABASE_SSH` trong `.env.local`, mục 6), Claude hoặc người cài chạy (D-27):

```bash
npm run db -- status    # ☑ đã chạy, ☐ còn chờ
npm run db -- migrate   # chạy backup.sh trên VPS, rồi chạy lần lượt các file còn chờ, mỗi file một transaction
npm run gen:types       # schema đổi thì sinh lại kiểu và commit
```

Lệnh chạy bằng role `postgres` (giống SQL Editor của bản cloud và CI), đọc mật khẩu từ `.env` trên VPS. Không có máy dev thì vẫn cài được bằng tay: Studio (mục 1.7) → SQL Editor → **New query** → dán **toàn bộ** một file → **Run**, lần lượt từng file theo bảng, không bỏ file nào.

| File | Làm gì | Phase |
| --- | --- | --- |
| [`001_init.sql`](migrations/001_init.sql) | Extension `pgcrypto`, `pg_cron`; bảng `app_migrations`; hàm `set_updated_at()` | 0 |

Kiểm tra đã chạy tới đâu: `npm run db -- status`, hoặc `select * from public.app_migrations order by id;`.

Luật khi thêm file mới:

- Đặt tên `NNN_ten.sql` (số tiếp theo), đầu file ghi: làm gì, cần file nào chạy trước, chạy lại có an toàn không.
- Cuối file luôn có `insert into public.app_migrations (id) values ('NNN_ten') on conflict (id) do nothing;`.
- **Không sửa file đã chạy ở prod.** Sửa hàm thì viết file mới với `create or replace`.
- Thêm một dòng vào bảng ở trên trong cùng PR.
- Tên file chữ thường, không dấu (`002_spaces.sql`, không phải `002_không_gian.sql`), không trùng số, số lớn hơn mọi file đã chạy. Sai thì `migrate` báo lỗi chứ không bỏ qua.
- Không tự viết `begin;` / `commit;`: `migrate` đã bọc mỗi file trong một transaction và kiểm dòng ghi sổ có thật trước khi commit (thiếu thì rollback). Lệnh không chạy được trong transaction (`create index concurrently`, `vacuum`) không đặt trong migration: chạy riêng bằng `npm run db -- file --no-transaction <file>` rồi ghi lại trong README này.
- Không dùng `supabase db push` vào prod: bảng lịch sử của CLI sẽ lệch với `public.app_migrations`.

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

Frontend chạy ở `https://studyvault.daongochuy.qzz.io` (D-25): trong Netlify vào **Domain management → Add a domain** nhập tên miền này; trong Cloudflare DNS thêm `CNAME studyvault → <tên-site>.netlify.app` ở chế độ **DNS only** (mây xám) để Netlify tự cấp chứng chỉ HTTPS. Backend `stvapi` đi qua tunnel, tách riêng.

Đổi tên miền API thì sửa cả CSP trong `netlify.toml` (`img-src`, `connect-src`). Đổi tên miền frontend thì sửa `SITE_URL` (mục 1.3) rồi `sh run.sh recreate auth`, và thêm tên miền mới vào danh sách hostname của widget Turnstile.

## 6. Dành cho người phát triển

- Sinh kiểu TypeScript sau khi chạy migration: đặt `SUPABASE_SSH=ubuntu@<ip>` trong `.env.local` (máy dev phải SSH được vào VPS bằng khoá; khoá không nằm ở `~/.ssh` thì thêm `SUPABASE_SSH_KEY=<đường dẫn khoá>`), rồi `npm run gen:types`. VPS hiện chỉ SSH được qua Tailscale, nên máy dev phải bật Tailscale. Script SSH vào VPS và gọi trình sinh kiểu của container `supabase-meta`, nên máy dev không cần Docker.
- Thao tác DB prod: `npm run db -- sql "select ..."` cho câu một dòng, `... | npm run db -- sql -` cho SQL nhiều dòng (npm trên Windows cắt tham số ở dấu xuống dòng), `npm run db -- file <đường dẫn.sql>` cho một file. Mỗi lần là một transaction, dừng ở lỗi đầu tiên. Lệnh phá dữ liệu phải hỏi chủ dự án trước.
- Test pgTAP (`supabase/tests/`) chạy trong CI trên Supabase local dựng từ chính các file `migrations/`. Máy có Docker thì chạy được tại chỗ: `npx supabase db start` rồi `npm run test:db`.

## 7. Vận hành

| Việc | Lệnh (trong `~/workspace/studyvault/supabase-project`) |
| --- | --- |
| Xem trạng thái / log | `docker compose ps`, `sh run.sh logs auth` (hoặc `rest`, `storage`, `functions`, `db`) |
| Khởi động lại | `sh run.sh restart`; đổi `.env` thì `sh run.sh recreate` |
| Nâng cấp Supabase | Sao lưu trước (`sudo /home/ubuntu/workspace/studyvault/backup.sh`), rồi `sh update.sh --dry-run` → `sh update.sh` → `sh run.sh pull` → `sh run.sh recreate`. `update.sh` chỉ sao lưu file cấu hình, không sao lưu dữ liệu. Sau đó so tag `envoyproxy/envoy` của `api-gw` trong `docker-compose.yml` với `edge-gw` trong lớp phủ: khác thì sửa lớp phủ cho bằng (hai bên phải chuẩn hoá đường dẫn giống hệt nhau) |
| Khôi phục database | `docker exec -i -e PGPASSWORD=<POSTGRES_PASSWORD> supabase-db pg_restore -h 127.0.0.1 -U supabase_admin -d postgres --clean --if-exists < db-....dump`. **Chưa thử**: phải thử một lần trên máy khác trước MVP |
| Khôi phục Storage | Dừng (`sh run.sh stop`), giải nén `storage-....tgz` vào `volumes/`, rồi chạy lại |
| Đổi mật khẩu Postgres | `sh utils/db-passwd.sh` rồi `sh run.sh recreate` |
| Lộ secret key | `sh utils/rotate-new-api-keys.sh --update-env` → `sh run.sh recreate`; nếu publishable key cũng đổi thì cập nhật lên Netlify |
| Đổi mật khẩu Studio | Sửa `DASHBOARD_PASSWORD` trong `.env` rồi `sh run.sh recreate` (api-gw và edge-gw cùng đọc biến này) |
| Xem ai vào Studio | `docker logs supabase-edge-gw \| grep '^studio'` (IP thật từ `CF-Connecting-IP`), và Zero Trust → Logs → Access |

# Cài database StudyVault (Supabase self-host)

Supabase chạy bằng Docker Compose trên VPS riêng, ra Internet qua Cloudflare Tunnel: API tại `https://stvapi.daongochuy.qzz.io` ([D-24](https://github.com/daongochuy2516/StudyVault/blob/main/docs/project/baseline/12-decisions.md)), Studio tại `https://stvstudio.daongochuy.qzz.io` sau Cloudflare Access ([D-26](https://github.com/daongochuy2516/StudyVault/blob/main/docs/project/baseline/12-decisions.md)). Làm theo thứ tự từ trên xuống là dựng được một bản mới, trống. **Chuyển máy hoặc dựng lại kèm dữ liệu cũ** thì theo [playbook cài lại](https://github.com/daongochuy2516/StudyVault/blob/main/docs/project/plan/reinstall-playbook.md). Quy ước migration: [D-17](https://github.com/daongochuy2516/StudyVault/blob/main/docs/project/baseline/12-decisions.md), chỉ có một bản prod: [D-19](https://github.com/daongochuy2516/StudyVault/blob/main/docs/project/baseline/12-decisions.md).

Các lệnh dưới đây chạy trên VPS (Ubuntu 24.04, user `ubuntu`) nếu không ghi khác. `<ip>` là IP của VPS.

**Mọi thứ của dự án trên VPS nằm trong `~/workspace/studyvault/`** (quy ước của VPS: mỗi dự án một thư mục trong `~/workspace`, không để gì ở thẳng `~`):

```
~/workspace/studyvault/
├─ supabase-project/   bộ Docker Compose đang chạy (.env, volumes/ chứa dữ liệu DB và Storage)
│  ├─ docker-compose.studyvault.yml   lớp phủ (mục 1.4)
│  └─ volumes/studyvault/edge-gw/     cấu hình edge-gw (mục 1.4)
├─ backup.sh           script sao lưu (cron root)
├─ backup-r2.sh        đẩy bản sao lưu lên R2 khi admin bấm (cron root mỗi phút)
├─ restore-r2.sh       khôi phục từ R2 (cron root mỗi phút, hoặc chạy tay)
└─ backup-r2.key       khoá mã hoá bản sao lưu (root, 600; phải có một bản ở nơi khác)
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

**Đang dựng lại từ bản sao lưu thì chép `.env` cũ vào, bỏ qua mục này.**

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
# Không thêm URL Deploy Preview (deploy-preview-*): repo frontend công khai, nếu site Netlify nối Git
# và build PR từ fork thì người ngoài có origin được GoTrue chuyển hướng tới, token trong link
# đặt lại mật khẩu / mời rơi vào JS của họ (chiếm tài khoản). Cần thử link email ở preview thì thêm
# đúng một URL rồi gỡ sau.
ADDITIONAL_REDIRECT_URLS=http://localhost:5173/**,https://studyvault-441.netlify.app/**,https://studyvault.daongochuy.qzz.io/**

# Auth (mục 3)
DISABLE_SIGNUP=false
ENABLE_EMAIL_SIGNUP=true
# false = bắt xác nhận email, cần SMTP bên dưới. Chưa có SMTP thì để true
ENABLE_EMAIL_AUTOCONFIRM=false
ENABLE_ANONYMOUS_USERS=true
ENABLE_PHONE_SIGNUP=false

# Gửi thư (Resend; tên miền gửi phải xác minh SPF / DKIM ở Resend)
SMTP_HOST=smtp.resend.com
SMTP_PORT=465
SMTP_USER=resend
SMTP_PASS=                 # API key của Resend
SMTP_ADMIN_EMAIL=          # địa chỉ gửi
SMTP_SENDER_NAME=StudyVault
# true = GoTrue gửi thư qua HTTP API của Resend (cổng 443) thay cho SMTP (D-72, mục 3.1). Vẫn cần các
# SMTP_* ở trên: function dùng lại khoá và địa chỉ gửi, và để quay lui bằng cách đặt false
STUDYVAULT_MAIL_HOOK=false
# Để trống khi chưa bật; mục 3.1 sinh giá trị. Đừng ghi chú thích cùng dòng: GoTrue đọc nhầm thành secret
STUDYVAULT_MAIL_HOOK_SECRET=

# Dùng trong docker-compose.studyvault.yml
SMTP_CONFIGURED=true       # Edge Function được gửi thư; chưa có SMTP thì false
STUDYVAULT_CAPTCHA_ENABLED=true   # cần TURNSTILE_SECRET_KEY và VITE_TURNSTILE_SITE_KEY ở frontend
TURNSTILE_SECRET_KEY=
# File trên R2 (mục 4.2)
STUDYVAULT_R2_ENDPOINT=
STUDYVAULT_R2_BUCKET=
STUDYVAULT_R2_ACCESS_KEY_ID=
STUDYVAULT_R2_SECRET_ACCESS_KEY=
# Email admin được khôi phục hệ thống từ R2 trên web (D-67), cách nhau bằng dấu phẩy. Trống = tắt
STUDYVAULT_RESTORE_ADMINS=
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
- Thêm **edge-gw** (Envoy, D-26), cổng vào duy nhất của cloudflared. Cổng `127.0.0.1:8001` chuẩn hoá đường dẫn rồi chỉ cho qua đường dẫn API. Cổng `127.0.0.1:8100` chỉ phục vụ Studio: nhận request có JWT Cloudflare Access hợp lệ của đúng `CF_ACCESS_OWNER_EMAIL`, chặn request ghi đến từ trang khác (CSRF), rồi tự gắn basic auth của Studio. Container chạy bằng user `envoy`, hệ thống file chỉ đọc, bỏ hết capability. edge-gw nén brotli/gzip mọi phản hồi văn bản trước khi đẩy lên tunnel, vì đường lên của VPS chỉ khoảng 1 Mbit/s ([R-14](https://github.com/daongochuy2516/StudyVault/blob/main/docs/project/plan/risks.md)); Studio không tự nén (lần tải đầu khoảng 11 MB JS, nén còn khoảng 3 MB). Log edge-gw có dung lượng gửi đi và thời gian xử lý từng request. Zone `daongochuy.qzz.io` bật Tiered Cache (Smart topology) để các điểm Cloudflare lấy file từ cache của nhau thay vì về VPS.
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

Bản sao lưu nằm ở `/var/backups/studyvault`, giữ 14 ngày, trên chính VPS.

**Sao lưu ra R2 và khôi phục từ R2** (D-59, D-67): chép [`selfhost/backup-r2.sh`](selfhost/backup-r2.sh) và [`selfhost/restore-r2.sh`](selfhost/restore-r2.sh) vào cùng thư mục, `chmod +x`, rồi đặt khoá mã hoá:

```bash
# Máy mới thay máy cũ: chép lại backup-r2.key CŨ, khoá mới không mở được bản sao lưu cũ.
# Cài lần đầu thì sinh khoá, và chép ngay một bản ra ngoài VPS:
sudo sh -c 'umask 077; openssl rand -base64 48 > /home/ubuntu/workspace/studyvault/backup-r2.key'
sudo crontab -e
# thêm hai dòng:
* * * * * PROJECT_DIR=/home/ubuntu/workspace/studyvault/supabase-project /home/ubuntu/workspace/studyvault/backup-r2.sh >> /var/log/studyvault-backup.log 2>&1
* * * * * PROJECT_DIR=/home/ubuntu/workspace/studyvault/supabase-project /home/ubuntu/workspace/studyvault/restore-r2.sh >> /var/log/studyvault-restore.log 2>&1
```

Bản sao lưu **không** chứa `.env` và `backup-r2.key`: giữ một bản của cả hai ở nơi khác.

### 1.9 Chặn cổng của stack test (chỉ khi chạy Supabase CLI trên cùng VPS)

`npx supabase start` mở cổng 54320–54329 trên `0.0.0.0` và `[::]` với mật khẩu mặc định ai cũng biết, và đặt container tự bật lại sau khi reboot. Cài lớp chặn **trước** khi chạy nó: chép [`selfhost/test-stack-guard.nft`](selfhost/test-stack-guard.nft) và [`selfhost/studyvault-test-guard.service`](selfhost/studyvault-test-guard.service) vào `~/workspace/studyvault/`, rồi:

```bash
cd ~/workspace/studyvault
sudo install -o root -g root -m 644 studyvault-test-guard.service /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now studyvault-test-guard
sudo nft list table inet studyvault_test_guard   # phải có dòng "drop"
```

Từ đó chỉ vào được các cổng này qua đường hầm SSH (`ssh -N -L 54321:127.0.0.1:54321 …`). Kiểm từ máy khác lúc stack đang chạy: `curl --max-time 5 http://<ip>:54321/auth/v1/health` phải hết giờ.

- Đừng thay bằng `iptables -I DOCKER-USER … --dport 54321`: ở đó cổng đích đã bị Docker đổi thành cổng trong container nên rule không khớp; kết nối IPv6 vào `docker-proxy` không đi qua chuỗi này; và Tailscale cho qua mọi thứ từ `tailscale0` trước khi tới đó. Đừng cài `iptables-persistent`: nó gỡ `ufw`.
- Dùng xong thì tắt: `npx supabase stop` trong thư mục của stack (giữ dữ liệu trong volume).

## 2. Chạy migration

Từ máy dev (cần `SUPABASE_SSH` trong `.env.local`, mục 6), Claude hoặc người cài chạy (D-27):

```bash
npm run db -- status    # ☑ đã chạy, ☐ còn chờ
npm run db -- migrate   # chạy backup.sh trên VPS, rồi chạy lần lượt các file còn chờ, mỗi file một transaction
# rồi ở repo frontend: npm run gen:types (schema đổi thì sinh lại kiểu và commit)
```

Lệnh chạy bằng role `postgres` (giống SQL Editor của bản cloud và CI), đọc mật khẩu từ `.env` trên VPS. Không có máy dev thì vẫn cài được bằng tay: Studio (mục 1.7) → SQL Editor → **New query** → dán **toàn bộ** một file → **Run**, lần lượt từng file theo bảng, không bỏ file nào.

| File | Làm gì | Phase |
| --- | --- | --- |
| [`001_init.sql`](migrations/001_init.sql) | Extension `pgcrypto`, `pg_cron`; bảng `app_migrations`; hàm `set_updated_at()` | 0 |
| [`002_accounts.sql`](migrations/002_accounts.sql) | `profiles`, `site_settings`, `invite_codes`, `invite_redemptions`; `current_role_name`, `is_admin`, `is_account`; trigger `handle_new_user` (deferred, kiểm mã mời), chặn nâng phiên ẩn danh, `protect_profile_fields` (admin cuối cùng); RPC `check_invite`, `create_invite`, `revoke_invite`, `touch_last_seen` | 1 |
| [`003_spaces.sql`](migrations/003_spaces.sql) | `spaces`, `space_secrets`, `space_grants`, `unlock_attempts`, `space_members`, `items`, `links`; `can_view_space` / `can_view_item` / `can_edit_*`; RPC `unlock_space`, `set_space_password`, `publish_space`, `reorder_items`, `reorder_spaces`; job dọn `cleanup_access_data` (pg_cron) | 1 |
| [`004_files.sql`](migrations/004_files.sql) | Hàm quyền file R2 (D-28): `readable_content_objects`, `can_write_content_object`, `can_delete_content_object`, `can_write_public_media` | 1 |
| [`005_link_items.sql`](migrations/005_link_items.sql) | RPC `save_link_item` (mục + dòng `links` trong một transaction) | 1 |
| [`006_space_access_inline.sql`](migrations/006_space_access_inline.sql) | Viết lại `space_access`, bỏ `space_public_json` (PostgREST coi nhầm là cột tính) | 1 |
| [`007_quizzes.sql`](migrations/007_quizzes.sql) | `quizzes`, `quiz_sections`, `questions`; trigger tự tạo `quizzes` cho mục quiz, kiểm ràng buộc kiểu câu, đếm `question_count`; cột `flags` không đọc thẳng được; RPC `get_quiz`, `export_quiz`, `import_quiz`, `save_quiz_settings`, `save_section`, `delete_section`, `reorder_sections`, `save_question`, `delete_questions`, `move_questions`, `reorder_questions`, `set_question_tags`, `clear_question_flags` | 2 |
| [`008_import_source.sql`](migrations/008_import_source.sql) | `import_quiz` ghi thêm nguồn lần nhập (`via`, `template`, `templateVersion` từ `p_payload.source`) vào `quizzes.source`; hàm cũ đổi tên thành `import_quiz_core` (không cấp quyền gọi thẳng) | 3 |
| [`009_lessons_files.sql`](migrations/009_lessons_files.sql) | `lessons` (1–1 mục lesson, trigger tự tạo), `item_files` (mục pdf / html), `assets` (ảnh của không gian, `asset:<name>`); trigger kiểm loại mục, đường dẫn R2 khớp `{space_id}/{item_id \| _shared}/…`, mime, kích thước; chỉ đọc thẳng được, ghi qua RPC `get_lesson`, `save_lesson`, `set_item_file`, `register_asset`, `rename_asset`, `delete_assets`. Hàm quyền R2 của 004 giữ nguyên | 4 |
| [`010_progress.sql`](migrations/010_progress.sql) | Tiến độ học: `attempts`, `question_stats`, `lesson_progress` (chỉ đọc qua RLS chủ sở hữu hoặc admin, ghi qua RPC, xoá tài khoản là xoá theo); RPC `submit_attempt` (chấm lại ở server, idempotent theo `client_id`), `my_quiz_summary`, `my_wrong_questions`, `toggle_flag`, `reset_my_wrong`, `delete_my_progress`, `import_guest_progress`, `save_lesson_progress`, `my_lesson_progress`, `my_progress`, `user_progress`, `my_space_progress`, `quiz_stats`; giới hạn ≤ 2000 câu / lượt, ≤ 30 lượt mới / phút, ≤ 20 lượt dở / người; job pg_cron `studyvault-cleanup-progress` dọn lượt dở quá 30 ngày | 5 |
| [`011_editor_members.sql`](migrations/011_editor_members.sql) | Vai trò editor + mức `restricted` (D-36): hàm `is_editor`, `can_manage_space`, thay `can_create_space` / `can_edit_space` (editor chủ hoặc cùng sửa); policy `spaces_select` / `items_select` có nhánh editor, `spaces_delete` và `space_grants_delete` theo `can_manage_space`, `space_grants_select` thêm người quản lý; trigger `check_space_row` thay bản 003 (ép `owner_id`, chặn `owner_id` / `sort_order` / `deleted_at`, cột truy cập chỉ người quản lý); `set_space_password`, `publish_space` theo `can_manage_space`; RPC `list_editable_spaces`, `list_space_members`, `add_space_member`, `set_space_member_role`, `remove_space_member`; cột `invite_codes.space_id` + `create_invite` 5 tham số (bản 4 tham số giữ, gọi bản 5) + trigger `invite_redemptions_join_space` | 6 |
| [`012_import_history.sql`](migrations/012_import_history.sql) | Lịch sử nhập + hoàn tác (D-37): bảng `import_runs` (chỉ người sửa được mục đọc, không đọc thẳng cột `snapshot`, ghi qua RPC), `prompt_overrides` (mẫu prompt admin sửa trong web; mọi tài khoản thật đọc, chỉ admin ghi); `import_quiz` ghi thêm một lần nhập (ảnh chụp ≤ 8 MB trước khi ghi); `save_lesson` cũ đổi tên thành `save_lesson_core` (không cấp quyền gọi thẳng), `save_lesson` mới ghi lần nhập khi `source.via = 'ai-paste'`; kết quả chỉ thêm `run_id` khi gửi `source.returnRunId = true`; RPC `list_import_runs`, `undo_import_run`; hàm `prune_import_runs` (job pg_cron ở [`016_approved_jobs.sql`](migrations/016_approved_jobs.sql)) | 6 |
| [`013_srs.sql`](migrations/013_srs.sql) | Ôn tập ngắt quãng (D-38): cột `srs_ease`, `srs_interval_days`, `srs_reps` của `question_stats` (`due_at` có từ 010), trigger `question_stats_srs` (SM-2 chấm nhị phân khi `correct` / `wrong` tăng; ôn sớm không tiến), index một phần `(user_id, due_at)`; RPC `my_due_summary`, `my_due_questions`, `my_review_status` (chỉ tài khoản thật, bỏ mục / không gian đã xoá mềm); `progress_normalize_text` dùng tập khoảng trắng tường minh và `lower(... collate "und-x-icu")`, `progress_grade` viết lại với phép thử bỏ trống cùng tập (chấm `short_text` không phụ thuộc locale, khớp client; cần Postgres có ICU); trigger `questions_short_text_check` từ chối đáp án `short_text` chuẩn hoá ra rỗng. Backfill lịch cho dòng cũ: [`016_approved_jobs.sql`](migrations/016_approved_jobs.sql) | 6 |
| [`014_annotations.sql`](migrations/014_annotations.sql) | Dấu trang / tô sáng / ghi chú / nét vẽ (D-39): bảng `annotations` riêng tư tuyệt đối (RLS chủ sở hữu + `is_account()` + `can_view_item`, admin không đọc của người khác; ghi thẳng theo cột, xoá thẳng dòng còn thấy); trigger `check_annotation_row` (chỉ mục lesson / pdf, hình dạng `anchor` qua `annotation_anchor_reason`, `ink` chỉ pdf, ≤ 2000 dòng mỗi (người, mục), `user_id` / `item_id` không đổi); RPC `my_annotations` (đường đọc chính: kiểm quyền một lần mỗi mục thay vì mỗi dòng như policy), `my_bookmarks`, `delete_my_annotations` (xoá được cả dòng đã ẩn vì mất quyền) | 6 |
| [`015_trash.sql`](migrations/015_trash.sql) | Thùng rác 30 ngày (D-42): cột `deleted_by` của `spaces` / `items`; hàm `space_live`, `item_live`, `can_write_space`, `can_write_item` (`can_edit_item` giữ nguyên); mọi đường ghi nội dung báo `in_trash` khi mục / không gian nằm trong thùng rác (`quiz_guard`, `lesson_guard`, `save_link_item`, `set_item_file`, `register_asset`, `rename_asset`, `delete_assets`, `can_write_content_object`, `can_write_public_media`, `set_space_password`, `publish_space`, `reorder_items`, policy ghi `items` / `links` / `quizzes` / `quiz_sections` / `questions`, trigger `check_item_row` + `spaces_trash_guard`); slug của dòng trong thùng rác vẫn giữ chỗ (`slug_taken`, detail `in_trash`); bảng `storage_gc_queue` (RLS, không policy); RPC `trash_space`, `trash_item`, `restore_space`, `restore_item`, `purge_space`, `purge_item`, `list_trash`, `claim_storage_gc`, `ack_storage_gc` (hai hàm cuối chỉ admin); hàm `purge_expired_trash` (job pg_cron ở [`016_approved_jobs.sql`](migrations/016_approved_jobs.sql)). Policy DELETE của `spaces` / `items` giữ tới W16 | 6 |
| [`016_approved_jobs.sql`](migrations/016_approved_jobs.sql) | Job dữ liệu chủ dự án duyệt 2026-12-21: pg_cron `studyvault-prune-imports` (04:10, `prune_import_runs`) và `studyvault-purge-trash` (04:20, `purge_expired_trash`); backfill lịch ôn SM-2 cho `question_stats` chưa có `due_at` | 6 |
| [`017_audit.sql`](migrations/017_audit.sql) | Nhật ký thao tác (D-43): bảng `audit_logs` (chỉ trigger ghi, không client nào ghi / sửa / xoá kể cả `service_role`; admin đọc hết, biên tập viên đọc dòng của không gian `can_edit_space`); trigger dòng `audit_row` (security definer, cột nhiễu qua tham số, diff chỉ cột đã đổi, chữ lớn → `{len, md5}`, không bao giờ `password_hash`, ≤ 16 KB, lỗi chỉ thành warning) trên `spaces`, `items`, `links`, `quizzes`, `lessons`, `item_files`, `assets`, `space_members`, `invite_codes`, `site_settings`, `prompt_overrides`, `import_runs` (hoàn tác), `space_secrets` (chỉ sự kiện `password_change`), `profiles` (WHEN đổi role / disabled / display_name; xoá tài khoản); trigger câu lệnh `audit_stmt` (transition table) trên `questions` / `quiz_sections`: một dòng tóm tắt mỗi (câu lệnh, quiz); xoá do cascade / set null khi xoá tài khoản không ghi; người làm qua `audit_actor()` (Edge Function `admin-users` bằng `service_role` gửi admin trong header `x-sv-actor`) và RPC `audit_attribute_account_delete` (chỉ `service_role`, gắn admin vào lần xoá tài khoản); hàm `prune_audit_logs` + `audit_retention` (job pg_cron đề xuất ở [`proposals/017b_prune_audit.sql`](proposals/017b_prune_audit.sql) không được duyệt: nhật ký giữ vĩnh viễn, không job nào chạy hàm này); kèm sửa `check_asset_row` (xoá tài khoản từng tải ảnh lên không còn vấp `asset_immutable`) | 6 |
| [`018_duplicate.sql`](migrations/018_duplicate.sql) | Nhân bản (D-44): RPC `duplicate_item` (cần quyền sửa không gian nguồn + ghi được đích; mục nháp, đứng cuối) và `duplicate_space` (cần quyền sửa nguồn + tạo không gian; không gian mới private, nháp, không mật khẩu / thành viên, chủ = người gọi; ≤ 500 mục, ≤ 2000 file) chép sâu trong một transaction (link, quiz + phần + câu, bài học, `item_files`, asset, ảnh bìa) với đường dẫn R2 mới, trả `file_copies` để client chép file qua Edge Function `files` action `copy`; asset riêng trùng tên được đổi tên và `asset:` trong bài đổi theo; asset `_shared` trùng tên khác nội dung → `asset_name_conflict`; hàm phụ `duplicate_item_core`, `duplicate_file_segment`, `duplicate_asset_name`, `duplicate_rename_asset_refs` (không cấp cho client) | 6 |
| [`019_search.sql`](migrations/019_search.sql) | Tìm kiếm toàn site (D-45): hàm `search_normalize` (cùng thân với `progress_normalize_text` của 013, thay cho `unaccent`, `cost 10000`) và `question_options_text` (cấp cho `anon` / `authenticated` / `service_role` vì nằm trong biểu thức index); index GIN theo biểu thức `spaces_search_idx`, `items_search_idx`, `questions_search_idx` (đề + phương án, không đáp án / giải thích), không thêm cột vào các bảng đó; bảng phụ `lesson_search` (thân bài đã bỏ khối `:::quiz` + tsvector, trigger `lessons_search_sync` trên `lessons`, điền lại cho mọi bài đã có; RLS bật, không policy, không cấp cho client); RPC `search_content` (chỉ nội dung đã xuất bản, không trong thùng rác, xem được; không gian không liệt kê chỉ với người sửa được / thành viên / có quyền mở khoá còn hạn; đoạn trích + heading gần nhất); hàm phụ `search_space_visible`, `search_lesson_text`, `search_lesson_tsv`, `search_strip_md`, `search_excerpt` (không cấp) | 6 |
| [`020_embeds.sql`](migrations/020_embeds.sql) | Câu hỏi nhúng trong bài học `:::quiz` (D-46): RPC `get_embedded_questions(p_lesson_item_id, p_refs)` (bài học phải xem được, không thì `not_found`; ≤ 50 tham chiếu `{item, section, number}`, sai dạng → `invalid_input`; quiz chỉ tìm trong cùng không gian, phải xem được và không nằm trong thùng rác; trả kèm đáp án + giải thích như `get_quiz`, câu không tìm thấy → `{ref, missing: true}`). Không có RPC chấm bài, nhúng không ghi lượt làm | 6 |
| [`021_ops_stats.sql`](migrations/021_ops_stats.sql) | Trang tình trạng + thống kê lượt xem không cookie (D-47): bảng `ops_status` (VPS `backup.sh` ghi key `backup`; `record_view` ghi `views.ip` / `views.no_ip`), `view_salts`, `view_seen`, `view_ip_day`, `space_view_daily` (RLS bật, không policy, không cấp cho client); RPC `admin_status()` (chỉ admin: giờ server, bản Postgres, dung lượng, 15 bảng lớn nhất, số dòng, migration, pg_cron, `ops_status`, dung lượng file, hàng đợi dọn R2, cờ IP), `record_view(p_space_id, p_item_id)` (`anon` / `authenticated`; không bao giờ báo lỗi; chỉ người xem được, không phải người sửa, không phải bot; IP từ `cf-connecting-ip` / chặng công khai phải nhất của `x-forwarded-for`, IPv6 theo /64, chỉ lưu sha256 với muối theo ngày UTC tạo lười; chống trùng theo người xem / trang / ngày; trần 1000 lượt mới / khoá IP / ngày và 20000 lượt / không gian / ngày), `space_view_stats` (`can_edit_space`), `site_view_top` (admin); hàm phụ `view_*`, `ops_touch` (không cấp). Job dọn (đề xuất 021b, đã duyệt) nằm ở `022_lockdown` (điều kiện của cam kết riêng tư: chạy 021 và 022 cùng đợt) | 6 |
| [`022_lockdown.sql`](migrations/022_lockdown.sql) | Khoá xoá thẳng (D-42, W16): thu quyền `DELETE` trên `spaces` / `items` của `anon` / `authenticated`, bỏ policy `spaces_delete` / `items_delete`; xoá chỉ qua `trash_space` / `trash_item` → `purge_space` / `purge_item` (đưa file R2 vào `storage_gc_queue`) và job `purge_expired_trash`. `links` / `quiz_sections` / `questions` vẫn xoá thẳng theo `can_write_item`. Sửa sau review bảo mật đóng Phase 6: `duplicate_space` / `duplicate_item` sang không gian khác cần `can_manage_space` (D-44); `check_item_row` chặn đổi `items.id` và mạo danh `created_by`; `can_delete_content_object` chỉ admin khi không gian / mục trong thùng rác; RPC thành viên báo `in_trash` khi không gian trong thùng rác; ghi chú ≤ 20 000 dòng và ≤ 50 MB nét vẽ mỗi người (`annotation_user_row_cap` / `annotation_user_ink_cap`); `record_view` khoá advisory theo IP; job pg_cron `studyvault-prune-views` 00:20 UTC (`prune_view_stats()`, 021b đã duyệt) | 6 |
| [`023_exam_grading.sql`](migrations/023_exam_grading.sql) | Chấm bài thi phía server (D-51 thay D-07, batch E bước 1): chế độ quiz từ `settings.modes` (quiz kín = không cho luyện tập), khoá cài đặt mới `examAccountsOnly` (không ghi thì quiz kín mặc định chỉ tài khoản); bảng `exam_sessions` (khách: chỉ lưu sha256 của bí mật 64 hex), `exam_rate` (khoá sha256 với muối ngày, IPv6 theo /48; không xoá theo yêu cầu người dùng), `question_asset_refs` (trigger duy trì ảnh theo phần đề / phương án / lời giải) — RLS bật, không policy, không cấp cho client; RPC `get_quiz_content(p_item_id, p_mode)` (`edit` / `practice` / `questions`: không đáp án, kèm `has_explanation`, `assets`, `paper`, `exam_accounts_only` = giá trị đang dùng; `settings` chỉ chứa khoá đã lưu, gửi `examAccountsOnly: null` để bỏ khoá), `start_exam`, `submit_exam` (≤ 500 câu mỗi lần, lựa chọn thu gọn theo kiểu câu mà không đổi kết quả chấm, phiên khách ≤ 256 KB lựa chọn, nộp xong chỉ giữ một bản trong `results`, lưu nháp không trả điểm, tạo muộn khi offline → `time_unverified`, nộp trễ → `late`, > 7 ngày → `expired`), `get_exam_review` (volatile: chỉ POST), `my_revealed_answers` (tài khoản), `check_embedded_answers` (≤ 50, chỉ quiz cho luyện tập cùng không gian); công tắc `showExplanationInExam` đọc lúc xem: bật → đáp án + lời giải MỌI câu của lần nộp, tắt → chỉ điểm + lựa chọn của mình. Giới hạn (`exam_limits()`): tài khoản 30 phiên / phút, ≤ 20 phiên dở, quiz kín 20 / ngày / tài khoản (đếm cả lúc mở phiên lẫn lúc nộp); khách (không phải `is_account()`) chỉ một trần `guest_net_24h`: 10 phiên / mạng (IPv4, IPv6 /48, không IP thì chung thùng `noip`) / 24 giờ trượt, mọi quiz cộng chung, tính cả phiên tạo muộn lúc nộp (thùng mỗi giờ; mỗi lượt ghi khoá muối hôm nay + muối ngày mai; `rate_limited` detail = số giây tới khi thùng cũ nhất ra khỏi cửa sổ) (D-57). Nộp trễ / tạo muộn vẫn chấm nhưng ghi cờ `late` / `time_unverified` vào `attempts.config`, `quiz_stats.exam_flags` đếm cho người soạn. Đóng đường lộ của quiz kín ngay bước 1: thu quyền đọc cột `questions.answer` / `explanation_md`; `get_quiz` (đổi sang volatile, ghi `ops_touch('legacy.get_quiz.viewer')`) trả answer null, `export_quiz` → `forbidden` `secret_quiz`, `get_embedded_questions` → `missing` với người không sửa được (+ khoá `checkable`, `learner_hidden`, `assets` ảnh đề / phương án); `submit_attempt` → `forbidden` `mode_not_allowed:<mode>` / `exam_server_only`; quiz kín không ghi `question_stats`, câu sai / ôn tập trả rỗng; `quiz_stats` quiz kín lấy câu sai từ `exam_sessions`; `delete_my_progress` xoá cả phiên thi; `import_guest_progress` bỏ qua quiz kín; phiên thi chỉ nhận lượt `attempts` cùng quiz, mode `exam`. Job pg_cron `studyvault-prune-exams` mỗi giờ phút 40 (`prune_exam_data()`: bộ đếm > 2 ngày, MỌI phiên khách đã nộp hay chưa sau 12 giờ kể từ khi tạo (`guest_keep_h`, chủ dự án duyệt 2026-12-22), phiên tài khoản dở sau 30 ngày; phiên tài khoản đã nộp không đụng) | 6 |
| [`024_quiz_paper_assets.sql`](migrations/024_quiz_paper_assets.sql) | Đề PDF cho quiz + ảnh của quiz kín theo nội dung (D-52, batch E bước 1): `item_files` nhận mục quiz (chỉ `application/pdf`, ≤ 50 MiB; mime khác → `invalid_file:mime`), `set_item_file` nhận quiz, RPC `remove_quiz_paper(p_item_id)` (`authenticated`, người sửa được; trả `{previous_path}` để client xoá file R2); hàm nội bộ `quiz_asset_allowed(mục, tên)` / `quiz_object_allowed` (không cấp): ảnh của quiz kín ở đề / phương án ai xem được quiz cũng đọc, ảnh CHỈ ở lời giải chỉ người sửa được hoặc tài khoản có phiên thi đã nộp chứa câu đó khi `showExplanationInExam` đang bật (mọi câu của lần nộp, kể cả bỏ trống); file chưa đăng ký trong thư mục quiz kín chỉ người sửa được; đề PDF theo `can_view_item`. Áp ở `can_read_content_object` (sign-download và copy của Edge Function `files`), policy `assets_select` (qua `can_view_asset_row`, cấp cho client), `get_lesson`, `quiz_assets_json`. RPC `readable_exam_assets(p_session_id, p_secret, p_paths)` (`anon` / `authenticated`, volatile: chỉ POST; phiên sai / chưa nộp / công tắc tắt → rỗng): Edge Function `files` sign-download nhận thêm `exam: {session_id, secret?}` và ký hợp hai tập. `duplicate_item_core` chép đề PDF, ảnh dùng chung mà câu hỏi gọi tới (sang không gian khác, luật trùng tên như bài học) và sửa `asset:` trong đề / phương án / lời giải khi ảnh riêng đổi tên; `search_content` bỏ câu của quiz có đề PDF. Còn hở: ảnh dùng chung / của mục khác mà lời giải quiz kín gọi tới (cảnh báo `W_SHARED_EXPLANATION_ASSET`). Chạy cùng đợt với 023, deploy `files` ngay sau | 6 |
| [`025_fork_toggle.sql`](migrations/025_fork_toggle.sql) | Công tắc "cho phép nhân bản" theo không gian (D-44, batch E): cột `spaces.allow_duplicate` (mặc định `false`, chỉ người quản lý đổi: `check_space_row` → `forbidden_field` detail `allow_duplicate`); hàm nội bộ `can_duplicate_from` (`can_manage_space` hoặc công tắc bật + `can_edit_space`) và RPC `can_duplicate_space` (`authenticated`, giao diện chỉ phản ánh); `duplicate_item` (cả trong cùng không gian lẫn sang không gian khác) và `duplicate_space` cần `can_duplicate_from(nguồn)`, người sửa được mà công tắc tắt → `forbidden` detail `duplicate_disabled`; bản sao không gian luôn tắt công tắc. Khi chạy, người cùng sửa mất quyền nhân bản tới khi chủ bật | 6 |
| [`026_legacy_answer_retire.sql`](migrations/026_legacy_answer_retire.sql) | Bỏ đường đáp án cũ (D-51, batch E bước 2, P6-33): `get_quiz` cho người không sửa được luôn trả `answer` / `explanation_md` null (mọi quiz), bỏ `ops_touch('legacy.get_quiz.viewer')`, về lại stable; `get_embedded_questions` luôn `answer` / `explanation_md` null với mọi người (kể cả người sửa được; chấm bằng `check_embedded_answers`); `export_quiz` của người không sửa được → `forbidden` (quiz kín giữ detail `secret_quiz`); `submit_attempt` mode `exam` của người không sửa được → `forbidden` `exam_server_only` trên mọi quiz (bài thi chỉ qua `submit_exam`). Người sửa được giữ nguyên `get_quiz` / `export_quiz` / `submit_attempt`. Không xoá / sửa dữ liệu. Chỉ chạy khi bản frontend batch E đã deploy ≥ 48 giờ và bộ đếm `legacy.get_quiz.viewer` thôi tăng; tab bản cũ hơn batch E hỏng trang học quiz tới khi tải lại | 6 |
| [`027_backup_requests.sql`](migrations/027_backup_requests.sql) | Nút "Sao lưu lên R2" (P6-34, D-59): bảng `backup_requests` (RLS bật, không policy, không cấp cho client; mỗi lúc một yêu cầu chờ / đang chạy); RPC admin `request_backup()` (đang có yêu cầu mở thì trả lại nó; 5 phút một lần, `rate_limited` detail = số giây), `list_backups(p_limit)`; hàm cho máy chủ `backup_claim()` (đang chạy > 30 phút → `failed` `timeout`) và `backup_finish(...)`, chỉ `supabase_admin` gọi từ `selfhost/backup-r2.sh` (cron root mỗi phút) | 6 |
| [`028_open_bank.sql`](migrations/028_open_bank.sql) | Công tắc "Cho người học xem toàn bộ kho đáp án" (D-66): `quiz_settings_clean` nhận thêm khoá `openBank` (boolean, thiếu = tắt). Không đổi dữ liệu server gửi: quiz kín vẫn kín |
| [`029_restore_requests.sql`](migrations/029_restore_requests.sql) | Khôi phục từ bản sao lưu R2, xác nhận bằng OTP (P6-35, D-67): bảng `restore_requests` (RLS bật, không policy, không vai trò API nào đọc / ghi thẳng; mã chỉ lưu HMAC); hàm cho `service_role` (Edge Function `restore`) `restore_code_create`, `restore_code_cancel`, `restore_code_confirm`, `restore_list`; hàm cho máy chủ (`supabase_admin`, `selfhost/restore-r2.sh`) `restore_claim`, `restore_finish`, `restore_log`. Mã sống 10 phút, sai tối đa 5 lần, ≥ 60 giây giữa hai mã, ≤ 5 mã / giờ | 6 |
| [`030_fixed_exam_time.sql`](migrations/030_fixed_exam_time.sql) | Cố định thời gian thi (D-68): `quiz_settings_clean` nhận khoá `timeLocked`; `exam_sessions` thêm `time_fixed`, `auto_submitted`; quiz cố định lấy giờ từ cài đặt, không tạo phiên muộn, quá hạn 60 giây thì chỉ chấm câu đã lưu; RPC `exam_state` (giờ còn lại theo server); job `studyvault-finalize-exams` mỗi phút nộp thay bài quá hạn | 6 |
| [`031_prune_job_log.sql`](migrations/031_prune_job_log.sql) | Xoá nhật ký chạy nền cũ hơn 7 ngày (D-69): hàm nội bộ `prune_job_log()` + job `studyvault-prune-job-log` 04:30 UTC hằng ngày, dọn `cron.job_run_details`, giữ lần chạy gần nhất của mỗi job. Không đụng bài làm | 6 |
| [`032_audit_account_events.sql`](migrations/032_audit_account_events.sql) | Nhật ký khi admin xác nhận email hộ / đặt lại mật khẩu (D-71): hàm `audit_account_event(p_user, p_event)`, chỉ `service_role` gọi (Edge Function `admin-users`), ghi tên admin đang thao tác, không bao giờ có mật khẩu | 6 |
| [`033_audit_account_create.sql`](migrations/033_audit_account_create.sql) | Nhật ký khi admin tạo tài khoản / mời qua email (D-71): `audit_account_event` nhận thêm `create`, `invite` (ghi tên, vai trò, cách tạo; không có email) | 6 |
| [`034_exam_only_no_bank.sql`](migrations/034_exam_only_no_bank.sql) | Quiz chỉ thi không có kho đáp án (D-73): `my_revealed_answers` luôn rỗng, `search_content` bỏ câu của quiz chỉ thi. Xem lại bài đã nộp giữ nguyên | 6 |
| [`035_exam_paper_on_start.sql`](migrations/035_exam_paper_on_start.sql) | Giấu đề quiz chỉ thi, bước 1/2 (D-74), chỉ thêm đường mới: `get_quiz_content` chế độ `setup`, `start_exam` với `paper: true` trả đề của phiên, `get_exam_paper`, `readable_exam_assets` mở ảnh đề + PDF theo phiên | 6 |
| [`036_exam_paper_lock.sql`](migrations/036_exam_paper_lock.sql) | Giấu đề quiz chỉ thi, bước 2/2 (D-74): đóng đường cũ với người không sửa được (`get_quiz_content` `questions`, `get_quiz`, đọc thẳng `questions` / `quiz_sections` / `item_files`, ảnh đề và đề PDF khi chưa có phiên thi). **Chỉ chạy khi frontend dùng `setup` đã lên prod** | 6 |
| [`037_exam_history.sql`](migrations/037_exam_history.sql) | Xem lại bài đã nộp (D-75): `my_exam_history(p_quiz_id, p_limit)` liệt kê bài thi đã nộp của tài khoản (một quiz hoặc mọi quiz), chỉ có điểm và mã phiên | 6 |
| [`040_wallpapers.sql`](migrations/040_wallpapers.sql) | Hình nền riêng của tài khoản (P6-47, D-78): bảng `user_wallpapers` (5 ô mỗi tài khoản) và `wallpaper_prefs`, chỉ chính chủ đọc; RPC `my_wallpapers`, `add_wallpaper`, `remove_wallpaper`, `set_wallpaper_prefs`; quyền file `can_read_wallpaper` / `can_write_wallpaper` / `can_delete_wallpaper` cho Edge Function `files`. Số 038, 039 để dành cho phase Thi thật đang tạm gác | 6 |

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
| Xác nhận email | bật ([D-48](https://github.com/daongochuy2516/StudyVault/blob/main/docs/project/baseline/12-decisions.md)) | `ENABLE_EMAIL_AUTOCONFIRM=false` |
| Đăng nhập ẩn danh | bật | `ENABLE_ANONYMOUS_USERS=true` |
| Mật khẩu tối thiểu | 8 | lớp phủ, `GOTRUE_PASSWORD_MIN_LENGTH` |
| CAPTCHA Turnstile | bật; frontend phải có `VITE_TURNSTILE_SITE_KEY`, không thì không ai đăng nhập được | `.env`: `STUDYVAULT_CAPTCHA_ENABLED=true`, `TURNSTILE_SECRET_KEY=<secret key>` |
| Site URL, Redirect URLs | như mục 1.3 | `SITE_URL`, `ADDITIONAL_REDIRECT_URLS` |

SMTP: prod dùng Resend (`SMTP_*` ở mục 1.3). Mẫu thư và tiêu đề nằm trong lớp phủ, tải từ frontend, nên frontend phải chạy trước. Bật / tắt cả nhóm tính năng email: [deployment-and-ops §3.4](https://github.com/daongochuy2516/StudyVault/blob/main/docs/project/plan/deployment-and-ops.md).

### 3.1 Gửi thư qua HTTP API của Resend (D-72)

VPS không mở được cổng SMTP ra ngoài thì cho GoTrue giao thư cho Edge Function `send-email` (Send Email Hook). Áp dụng cho mọi thư của GoTrue; mã OTP của `restore` luôn đi đường HTTP. Kiểm trước, phải ra `401` (tới được Resend, chưa có khoá):

```bash
curl -s -m 10 -o /dev/null -w '%{http_code}\n' -X POST https://api.resend.com/emails -d '{}'
```

Bật, trên VPS:

```bash
cd ~/workspace/studyvault/supabase-project
cp -p .env .env.bak-$(date +%Y%m%d)-mailhook
cp -p docker-compose.studyvault.yml docker-compose.studyvault.yml.bak-$(date +%Y%m%d)-mailhook
# sinh secret thẳng vào .env, không in ra màn hình
grep -q '^STUDYVAULT_MAIL_HOOK_SECRET=v1' .env || {
  sed -i '/^STUDYVAULT_MAIL_HOOK/d' .env
  printf 'STUDYVAULT_MAIL_HOOK=false\nSTUDYVAULT_MAIL_HOOK_SECRET=v1,whsec_%s\n' "$(openssl rand -base64 32)" >> .env
}
```

Trên máy dev chạy `npm run functions:deploy` (chép function và lớp phủ, tạo lại container functions với secret). Rồi trên VPS:

```bash
sed -i 's/^STUDYVAULT_MAIL_HOOK=.*/STUDYVAULT_MAIL_HOOK=true/' .env
sh run.sh recreate auth
docker logs supabase-edge-functions 2>&1 | grep -F '[send-email]' | tail   # sau khi gửi thử: "recovery sent 480ms"
```

- **Quay lui:** `STUDYVAULT_MAIL_HOOK=false` rồi `sh run.sh recreate auth`. GoTrue gửi SMTP lại như cũ. Secret phải đúng dạng hoặc để trống: GoTrue kiểm cả khi hook tắt, sai dạng thì auth không khởi động.
- **Deploy function lúc vắng người:** thư yêu cầu đúng lúc container functions khởi động lại có thể tới kèm link chết, người dùng phải yêu cầu lại.
- **Mẫu thư:** bản gốc 4 mẫu nằm ở frontend (`public/email-templates`). Function mang bản sao trong `functions/send-email/templates.ts`; sửa mẫu xong chạy `npm run gen:email-templates` rồi `npm run functions:deploy` (CI báo lỗi nếu bản sao cũ). Đổi tiêu đề thì sửa cả lớp phủ và `functions/send-email/index.ts`.
- **Thư báo "vừa đổi mật khẩu"… của GoTrue** (`GOTRUE_MAILER_NOTIFICATIONS_*`) đang tắt và function chưa có mẫu: bật lên thì phải thêm mẫu trước.
- **Lỗi:** log ghi loại thư, kết quả và mã lỗi của Resend, không có địa chỉ người nhận. `failed` là Resend từ chối (khoá, tên miền gửi), `timeout` là quá 3,5 giây, `retry` là lỗi tạm thời.
- **Xoay secret:** đặt `<mới>|<cũ>`, tạo lại `functions` rồi `auth`, sau đó bỏ khoá cũ và tạo lại cả hai.

## 4. Edge Functions, file R2 và admin đầu tiên

### 4.1 Edge Functions

| Function | Làm gì |
| --- | --- |
| `admin-users` | Admin tạo / sửa / khoá / đặt lại mật khẩu / xoá tài khoản (kiểm `is_admin()` bằng JWT người gọi rồi mới dùng `service_role`). Thêm cho P6-06 (D-48): `capabilities` (`{ smtp }`), `invite` (tạo tài khoản không mật khẩu + liên kết `/welcome`, gửi thư khi `SMTP_CONFIGURED=true` hoặc trả liên kết cho admin), `send-link` (chỉ tài khoản còn chờ kích hoạt, `409 not_pending` với tài khoản đang dùng hay admin). Env: `SMTP_CONFIGURED`, `STUDYVAULT_SITE_URL` |
| `restore` | Khôi phục từ bản sao lưu R2 (D-67): kiểm admin tin cậy (`STUDYVAULT_RESTORE_ADMINS` trong `.env`), gửi mã OTP qua email, xếp yêu cầu cho `restore-r2.sh`. Env: `STUDYVAULT_RESTORE_ADMINS`; thư dùng lại `SMTP_HOST` / `SMTP_PASS` / `SMTP_ADMIN_EMAIL` (chỉ hỗ trợ Resend) |
| `send-email` | Gửi mọi thư của GoTrue qua HTTP API của Resend khi `STUDYVAULT_MAIL_HOOK=true` (D-72, mục 3.1). Chỉ nhận request có chữ ký của hook. Env: `STUDYVAULT_MAIL_HOOK_SECRET`, `SITE_URL`, `SMTP_HOST` / `SMTP_PASS` / `SMTP_ADMIN_EMAIL` / `SMTP_SENDER_NAME` (chỉ hỗ trợ Resend) |
| `files` | Ký URL R2: `sign-download`, `sign-upload`, `delete`; chép trên R2 khi nhân bản: `copy` (D-44). Quyền do hàm Postgres trong `004_files.sql` quyết, gọi bằng JWT người gọi |

Mã nằm ở [`functions/`](functions/) (`_shared/` dùng chung). Triển khai từ máy dev:

```bash
npm run functions:deploy   # chép functions/ vào volumes/functions trên VPS, đẩy lớp phủ, tạo lại container functions
```

Bản self-host chạy `VERIFY_JWT=false`: mỗi function tự chuyển JWT của người gọi sang PostgREST, nên RLS và hàm quyền vẫn là nơi quyết định.

### 4.2 File trên Cloudflare R2 (D-28)

Mọi object nằm dưới tiền tố `studyvault/` (`content/` riêng tư, `public/` công khai). **Không ghi ra gốc bucket, không đụng thư mục của dự án khác trong cùng bucket.**

1. Biến trong `.env` trên VPS (chmod 600; lớp phủ chuyển chúng vào container `functions`):

   ```bash
   STUDYVAULT_R2_ENDPOINT=https://<account-id>.r2.cloudflarestorage.com
   STUDYVAULT_R2_BUCKET=<tên bucket>
   STUDYVAULT_R2_ACCESS_KEY_ID=<access key>
   STUDYVAULT_R2_SECRET_ACCESS_KEY=<secret key>
   ```

   Lớp phủ đặt sẵn `R2_PREFIX=studyvault/` và `FILES_BASE_URL=https://stvfiles.daongochuy.qzz.io`. Đổi biến thì chạy lại `npm run functions:deploy` (tạo lại container).

2. Worker [`../workers/files/`](../workers/files/) (`studyvault-files`, CLI `cf`, tên miền `stvfiles.daongochuy.qzz.io`): chuyển request đã ký sang R2 kèm CORS (khoá R2 không có quyền đặt CORS cho bucket) và phục vụ `/public/*` có cache. Triển khai:

   ```bash
   cd workers/files && npm ci
   # secrets.json (không commit, xoá ngay sau khi dùng):
   # {"R2_ENDPOINT":"...","R2_BUCKET":"...","R2_ACCESS_KEY_ID":"...","R2_SECRET_ACCESS_KEY":"..."}
   npx cf deploy --secrets-file secrets.json
   ```

   Đổi tên miền frontend thì sửa `ALLOWED_ORIGINS` trong `cloudflare.config.ts` (và danh sách tương tự trong `functions/_shared/http.ts`) rồi deploy lại cả hai.

3. CSP trong `public/_headers` của frontend đã có `https://stvfiles.daongochuy.qzz.io` ở `img-src`, `media-src`, `connect-src`, `frame-src`.

### 4.3 Admin đầu tiên (P1-08)

Khôi phục từ bản sao lưu thì tài khoản admin đã có sẵn, bỏ qua mục này.

Chưa có admin thì `/admin/invites` chưa dùng được, nên mã mời đầu tiên tạo bằng SQL (role `postgres`, không qua RLS):

```bash
npm run db -- sql "insert into public.invite_codes (code, role, max_uses, note, expires_at) values ('ADMINBOOTSTRAP', 'member', 1, 'admin đầu tiên', now() + interval '1 day') returning code"
```

`code` phải khớp `^[A-Z2-7]{12}$`: thay `ADMINBOOTSTRAP` bằng 12 ký tự A–Z / 2–7 tự chọn. Mở `/signup?code=<mã>`, đăng ký, rồi:

```bash
npm run db -- sql "update public.profiles set role = 'admin' where email = '<email vừa đăng ký>'"
```

Từ đó tạo tài khoản ở `/admin/users` (đặt `provisioned_by = 'admin'`) hoặc bằng mã mời. **Không** dùng nút Add user của Studio: không có `provisioned_by` nên trigger từ chối.

### 4.4 Worker `studyvault-sandbox` (D-31)

Origin riêng `stvsandbox.daongochuy.qzz.io` để chạy trang HTML của mục `html`. Không có secret:

```bash
cd workers/sandbox && npm ci
npx cf deploy
```

Đổi tên miền frontend thì sửa `ALLOWED_PARENT_ORIGINS` trong `cloudflare.config.ts` rồi deploy lại.

## 5. Biến môi trường

Đặt trong `frontend/.env.deploy.local` (không commit), `npm run deploy` đọc khi dựng bản production (D-64):

| Biến | Giá trị |
| --- | --- |
| `VITE_SUPABASE_URL` | `https://stvapi.daongochuy.qzz.io` |
| `VITE_SUPABASE_PUBLISHABLE_KEY` | `SUPABASE_PUBLISHABLE_KEY` (`sb_publishable_...`) từ `sh run.sh secrets`. **Không bao giờ** dùng secret key / `SERVICE_ROLE_KEY` |
| `VITE_TURNSTILE_SITE_KEY` | site key của Turnstile |
| `VITE_SANDBOX_ORIGIN` | `https://stvsandbox.daongochuy.qzz.io` (mục 4.4). Trống thì script trong mục HTML không chạy |
| `VITE_EMAIL_AUTH_ENABLED` | `true` khi đã có SMTP: quên mật khẩu, mời qua email |

Máy dev: chép `.env.example` thành `.env.local` ở thư mục gốc rồi điền như trên.

Frontend chạy ở `https://studyvault.daongochuy.qzz.io` (D-25), do Worker `studyvault-web` phục vụ: tên miền khai trong `domains` của `frontend/worker/cloudflare.config.ts`, Cloudflare tự tạo bản ghi DNS và chứng chỉ khi deploy. Tên miền đang có bản ghi `CNAME` khác thì phải thay bản ghi đó. Backend `stvapi` đi qua tunnel, tách riêng.

Đổi tên miền API thì sửa cả CSP trong `public/_headers` và `netlify.toml` của frontend (`img-src`, `connect-src`). Đổi tên miền frontend thì sửa `SITE_URL` (mục 1.3) rồi `sh run.sh recreate auth`, và thêm tên miền mới vào danh sách hostname của widget Turnstile.

## 6. Dành cho người phát triển

- Sinh kiểu TypeScript sau khi chạy migration: đặt `SUPABASE_SSH=ubuntu@<ip>` trong `.env.local` (máy dev phải SSH được vào VPS bằng khoá; khoá không nằm ở `~/.ssh` thì thêm `SUPABASE_SSH_KEY=<đường dẫn khoá>`), rồi chạy `npm run gen:types` trong repo frontend. VPS hiện chỉ SSH được qua Tailscale, nên máy dev phải bật Tailscale. Script SSH vào VPS và gọi trình sinh kiểu của container `supabase-meta`, nên máy dev không cần Docker.
- Thao tác DB prod: `npm run db -- sql "select ..."` cho câu một dòng, `... | npm run db -- sql -` cho SQL nhiều dòng (npm trên Windows cắt tham số ở dấu xuống dòng), `npm run db -- file <đường dẫn.sql>` cho một file. Mỗi lần là một transaction, dừng ở lỗi đầu tiên. Lệnh phá dữ liệu phải hỏi chủ dự án trước.
- Test pgTAP (`supabase/tests/`) chạy trong CI trên Supabase local dựng từ chính các file `migrations/`. Máy có Docker thì chạy được tại chỗ: `npx supabase db start` rồi `npm run test:db`.

## 7. Vận hành

| Việc | Lệnh (trong `~/workspace/studyvault/supabase-project`) |
| --- | --- |
| Xem trạng thái / log | `docker compose ps`, `sh run.sh logs auth` (hoặc `rest`, `storage`, `functions`, `db`) |
| Khởi động lại | `sh run.sh restart`; đổi `.env` thì `sh run.sh recreate` |
| Nâng cấp Supabase | Sao lưu trước (`sudo /home/ubuntu/workspace/studyvault/backup.sh`), rồi `sh update.sh --dry-run` → `sh update.sh` → `sh run.sh pull` → `sh run.sh recreate`. `update.sh` chỉ sao lưu file cấu hình, không sao lưu dữ liệu. Sau đó so tag `envoyproxy/envoy` của `api-gw` trong `docker-compose.yml` với `edge-gw` trong lớp phủ: khác thì sửa lớp phủ cho bằng (hai bên phải chuẩn hoá đường dẫn giống hệt nhau) |
| Khôi phục từ R2 | Trên web: `/admin/status` → "Khôi phục từ R2" (admin tin cậy + mã OTP). Trên máy chủ: `sudo ../restore-r2.sh --list`, rồi `sudo ../restore-r2.sh --key <tên bản>` (hoặc `--file <file .tar.enc>`). Lỗi thì tự quay về dữ liệu cũ. Chi tiết: [deployment-and-ops §5.1](https://github.com/daongochuy2516/StudyVault/blob/main/docs/project/plan/deployment-and-ops.md) |
| Khôi phục từ file trong `/var/backups/studyvault` | Gói lại đúng dạng của R2 rồi dùng `--file`: `sudo sh -c 'cd /var/backups/studyvault && tar -cf - db-<stamp>.dump storage-<stamp>.tgz \| openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt -pass file:/home/ubuntu/workspace/studyvault/backup-r2.key -out /root/sv.tar.enc'` |
| Đổi mật khẩu Postgres | `sh utils/db-passwd.sh` rồi `sh run.sh recreate` |
| Lộ secret key | `sh utils/rotate-new-api-keys.sh --update-env` → `sh run.sh recreate`; nếu publishable key cũng đổi thì sửa `frontend/.env.deploy.local` rồi `npm run deploy` |
| Đổi mật khẩu Studio | Sửa `DASHBOARD_PASSWORD` trong `.env` rồi `sh run.sh recreate` (api-gw và edge-gw cùng đọc biến này) |
| Xem ai vào Studio | `docker logs supabase-edge-gw \| grep '^studio'` (IP thật từ `CF-Connecting-IP`), và Zero Trust → Logs → Access |

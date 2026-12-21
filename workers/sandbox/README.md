# Worker `studyvault-sandbox` (origin sandbox cho mục HTML)

Đề xuất D-31, task P4-16 / P4-17. Tên miền: `https://stvsandbox.daongochuy.qzz.io`.

## Vì sao cần

Mục `html` (vd. trang tự chứa `nmthck1`) chạy trong `<iframe sandbox>` **không** có `allow-same-origin`, nên script trong trang không đụng được phiên Supabase, `localStorage` hay DOM của app. Nhưng nếu nạp bằng `srcdoc` / `blob:` thì iframe **thừa hưởng CSP của app** (`script-src 'self'`), script inline của trang cũ bị chặn. Không nới CSP của app; thay vào đó iframe trỏ tới trang loader trên origin riêng này, có CSP riêng.

## Cách chạy

1. App (`src/components/html/HtmlFrame.tsx` ở repo frontend) tạo `<iframe sandbox="allow-scripts allow-popups allow-modals allow-forms" src="https://stvsandbox…/loader" referrerpolicy="origin">`.
2. Iframe `load` → app gửi `init{nonce}` (128 bit ngẫu nhiên).
3. Loader chỉ nhận tin từ `window.parent` có origin trong `ALLOWED_PARENT_ORIGINS` (hoặc khớp mẫu Deploy Preview `https://deploy-preview-<số>--studyvault-441.netlify.app`). Lần `init` đầu chốt origin + nonce; loader trả `ready{nonce}` tới **đúng origin đó** (không bao giờ `'*'`).
4. App chỉ nhận tin có `event.source === iframe.contentWindow`, origin `"null"` (origin mờ do sandbox) hoặc đúng origin sandbox, dữ liệu qua zod, nonce khớp → gửi `render{nonce, html, title}`.
5. Loader ghi HTML vào một iframe con (`srcdoc`, cùng cờ sandbox), trả `rendered` hoặc `error{too_large|bad_message}`. Giới hạn 10 MB.

Giao thức ở hai nơi phải khớp nhau: `src/components/html/protocol.ts` (app, repo frontend) và `src/loader.ts` (loader).

CSP của `/loader` (xem `loaderCsp` trong `src/index.ts`):

- Cho trang cũ chạy: `script-src 'unsafe-inline' 'unsafe-eval' https: data: blob:`, ảnh / font / style / media từ `https:` và `data:`.
- Không kết nối mạng: `connect-src 'none'` (không fetch / XHR / WebSocket tới API Supabase hay bất kỳ đâu), `form-action 'none'`, `base-uri 'none'`.
- Chỉ app nhúng được: `frame-ancestors` = `ALLOWED_PARENT_ORIGINS` (+ đúng một Deploy Preview đọc từ `Referer`, chỉ khi khớp mẫu).
- `sandbox allow-scripts allow-popups allow-modals allow-forms` lặp lại cờ của iframe, phòng khi ai mở `/loader` trực tiếp.

Worker không có binding, không secret, không đọc / lưu dữ liệu. HTML của người dùng không đi qua Worker.

## Triển khai (chủ dự án hoặc Claude khi được bảo)

```bash
cd workers/sandbox && npm ci
CLOUDFLARE_ACCOUNT_ID=<account id> npx cf deploy
```

`cf` cần đăng nhập (`npx cf login`, OAuth). Tên miền `stvsandbox.daongochuy.qzz.io` được `cf deploy` gắn làm custom domain của Worker (zone `daongochuy.qzz.io` cùng tài khoản, như `stvfiles`).

Sau khi deploy:

1. Kiểm: `curl -sI https://stvsandbox.daongochuy.qzz.io/loader` → 200, có `content-security-policy` với `connect-src 'none'` và `frame-ancestors https://studyvault.daongochuy.qzz.io …`; `curl -sI https://stvsandbox.daongochuy.qzz.io/` → 404.
2. Netlify (Site configuration → Environment variables): thêm `VITE_SANDBOX_ORIGIN=https://stvsandbox.daongochuy.qzz.io` cho mọi context (Production, Deploy Previews), rồi deploy lại site. `.env.local` của máy dev cũng thêm dòng này nếu muốn thử ở `localhost:5173`.
3. CSP của app (`netlify.toml`) đã có `https://stvsandbox.daongochuy.qzz.io` trong `frame-src`.

Đổi tên miền frontend thì sửa `ALLOWED_PARENT_ORIGINS` trong `cloudflare.config.ts` rồi deploy lại. Đổi tên miền sandbox thì sửa `domains` ở đây, `frame-src` trong `netlify.toml` của frontend (và khối CSP trong `docs/project/baseline/10-security-and-privacy.md` của repo StudyVault), và biến `VITE_SANDBOX_ORIGIN`.

## Test

Chạy từ thư mục gốc repo backend (`vitest.config.mjs` có include `workers/sandbox/src/**/*.test.ts`):

```bash
npm test -- workers/sandbox
```

Kiểm kiểu riêng của Worker: `cd workers/sandbox && npm ci && npm run check`.

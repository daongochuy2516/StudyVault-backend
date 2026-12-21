// Worker stvfiles (D-28). Không giữ quyết định quyền: quyền nằm ở Postgres, Edge Function `files`
// chỉ ký URL khi được phép. Worker chỉ (1) chuyển tiếp URL đã ký tới R2 và gắn CORS, (2) phục vụ
// khu công khai studyvault/public/. Mọi key bắt buộc nằm dưới R2_PREFIX, không bao giờ ở gốc bucket.
import { AwsClient } from 'aws4fetch';

export interface Env {
  R2_PREFIX: string; // 'studyvault/'
  ALLOWED_ORIGINS: string; // danh sách cách nhau bởi dấu phẩy
  R2_ENDPOINT: string; // https://<account>.r2.cloudflarestorage.com
  R2_BUCKET: string;
  R2_ACCESS_KEY_ID: string;
  R2_SECRET_ACCESS_KEY: string;
}

const MiB = 1024 * 1024;
// Khu → giới hạn kích thước upload (khớp Edge Function `files` và 04 §5).
const AREAS: Record<string, number> = { content: 50 * MiB, public: 5 * MiB };
const SEGMENT = /^[A-Za-z0-9._-]+$/;
const PASS_HEADERS = [
  'content-type',
  'content-length',
  'content-range',
  'accept-ranges',
  'etag',
  'last-modified',
  'content-disposition',
];
const PREVIEW_ORIGIN = /^https:\/\/deploy-preview-\d+--studyvault-441\.netlify\.app$/;

function allowedOrigin(req: Request, env: Env): string | null {
  const origin = req.headers.get('origin');
  if (!origin) return null;
  const list = env.ALLOWED_ORIGINS.split(',').map((s) => s.trim());
  return list.includes(origin) || PREVIEW_ORIGIN.test(origin) ? origin : null;
}

/** Đường dẫn tương đối hợp lệ: các đoạn [A-Za-z0-9._-], không rỗng, không '.' hay '..'. */
export function validPath(path: string): boolean {
  if (path.length < 3 || path.length > 600) return false;
  const parts = path.split('/');
  return parts.length >= 2 && parts.every((p) => SEGMENT.test(p) && p !== '.' && p !== '..');
}

/** Tách key `studyvault/<khu>/<path>` → khu, hoặc null nếu key nằm ngoài khu cho phép. */
export function areaOf(key: string, prefix: string): string | null {
  if (!key.startsWith(prefix)) return null;
  const rest = key.slice(prefix.length);
  const slash = rest.indexOf('/');
  if (slash < 0) return null;
  const area = rest.slice(0, slash);
  if (!(area in AREAS) || !validPath(rest.slice(slash + 1))) return null;
  return area;
}

function corsHeaders(origin: string | null, publicArea: boolean): Headers {
  const h = new Headers();
  if (publicArea) h.set('access-control-allow-origin', '*');
  else if (origin) {
    h.set('access-control-allow-origin', origin);
    h.append('vary', 'Origin');
  }
  h.set('access-control-expose-headers', 'content-length, content-range, etag, accept-ranges');
  return h;
}

function plain(status: number, text: string, origin: string | null): Response {
  const h = corsHeaders(origin, false);
  h.set('content-type', 'text/plain; charset=utf-8');
  h.set('cache-control', 'no-store');
  return new Response(text, { status, headers: h });
}

function relay(upstream: Response, headers: Headers, contentArea: boolean): Response {
  for (const name of PASS_HEADERS) {
    const v = upstream.headers.get(name);
    if (v) headers.set(name, v);
  }
  headers.set('x-content-type-options', 'nosniff');
  headers.set('cross-origin-resource-policy', 'cross-origin');
  // Trang HTML người dùng tải lên chạy trong origin "mờ", không đụng được gì của stvfiles.
  if (contentArea && (upstream.headers.get('content-type') ?? '').includes('html')) {
    headers.set('content-security-policy', 'sandbox allow-scripts allow-popups allow-forms');
  }
  return new Response(upstream.body, { status: upstream.status, headers });
}

async function handleSigned(req: Request, env: Env, url: URL, origin: string | null) {
  if (!['GET', 'HEAD', 'PUT'].includes(req.method)) return plain(405, 'method', origin);
  // Giữ nguyên đường dẫn đã mã hoá: chữ ký R2 tính trên đúng chuỗi này.
  const rawKey = url.pathname.slice('/o/'.length);
  let key: string;
  try {
    key = decodeURIComponent(rawKey);
  } catch {
    return plain(400, 'key', origin);
  }
  const area = areaOf(key, env.R2_PREFIX);
  if (!area || rawKey !== key) return plain(400, 'key', origin);
  const q = url.searchParams;
  if (!q.get('X-Amz-Signature') || !q.get('X-Amz-Credential') || !q.get('X-Amz-Expires')) {
    return plain(403, 'unsigned', origin);
  }

  const headers = new Headers();
  for (const name of ['range', 'if-none-match', 'if-modified-since', 'if-match']) {
    const v = req.headers.get(name);
    if (v) headers.set(name, v);
  }
  let body: ReadableStream | null = null;
  if (req.method === 'PUT') {
    const len = Number(req.headers.get('content-length') ?? 'NaN');
    if (!Number.isFinite(len) || len <= 0) return plain(411, 'length', origin);
    if (len > AREAS[area]) return plain(413, 'too_large', origin);
    headers.set('content-length', String(len));
    const type = req.headers.get('content-type');
    if (type) headers.set('content-type', type);
    body = req.body;
  }

  const target = `${env.R2_ENDPOINT}/${env.R2_BUCKET}/${rawKey}${url.search}`;
  const upstream = await fetch(target, { method: req.method, headers, body });
  const out = corsHeaders(origin, false);
  out.set('cache-control', req.method === 'GET' ? 'private, max-age=3000' : 'no-store');
  if (upstream.status >= 400) {
    // Không chuyển tiếp thông báo lỗi XML của R2 (có thể lộ tên bucket / tài khoản).
    return plain(
      upstream.status === 404 ? 404 : upstream.status === 403 ? 403 : 502,
      upstream.status === 404 ? 'not_found' : 'upstream',
      origin,
    );
  }
  return relay(upstream, out, area === 'content');
}

// Ảnh công khai (bìa): tên file luôn chứa uuid (đổi ảnh = file mới) nên trình duyệt cache lâu được.
// Bản trong cache của Worker (Cache API, theo từng trung tâm dữ liệu) chỉ giữ PUBLIC_EDGE_TTL_S: gỡ
// một ảnh khỏi R2 (ảnh không phù hợp, không gian bị xoá hẳn) thì sau tối đa chừng ấy giây không
// còn ai mới tải được, không phải đợi cả năm.
const PUBLIC_BROWSER_CACHE = 'public, max-age=31536000, immutable';
const PUBLIC_EDGE_TTL_S = 3600;

async function handlePublic(req: Request, env: Env, url: URL, ctx: ExecutionContext) {
  if (req.method !== 'GET' && req.method !== 'HEAD') return plain(405, 'method', null);
  let path: string;
  try {
    path = decodeURIComponent(url.pathname.slice('/public/'.length));
  } catch {
    return plain(400, 'path', null);
  }
  if (!validPath(path)) return plain(400, 'path', null);

  const cache = (caches as unknown as { default: Cache }).default;
  const cacheKey = new Request(`${url.origin}/public/${path}`, { method: 'GET' });
  const cacheable = req.method === 'GET' && !req.headers.has('range');
  if (cacheable) {
    const hit = await cache.match(cacheKey);
    if (hit) {
      const res = new Response(hit.body, hit);
      res.headers.set('cache-control', PUBLIC_BROWSER_CACHE);
      return res;
    }
  }

  const r2 = new AwsClient({
    accessKeyId: env.R2_ACCESS_KEY_ID,
    secretAccessKey: env.R2_SECRET_ACCESS_KEY,
    service: 's3',
    region: 'auto',
  });
  const key = `${env.R2_PREFIX}public/${path}`.split('/').map(encodeURIComponent).join('/');
  const headers: Record<string, string> = {};
  const range = req.headers.get('range');
  if (range) headers.range = range;
  const upstream = await r2.fetch(`${env.R2_ENDPOINT}/${env.R2_BUCKET}/${key}`, {
    method: req.method,
    headers,
  });
  if (upstream.status >= 400) {
    return plain(
      upstream.status === 404 ? 404 : 502,
      upstream.status === 404 ? 'not_found' : 'upstream',
      null,
    );
  }
  const out = corsHeaders(null, true);
  out.set('cache-control', PUBLIC_BROWSER_CACHE);
  const res = relay(upstream, out, false);
  if (cacheable && upstream.status === 200) {
    const edge = new Response(res.clone().body, res);
    edge.headers.set('cache-control', `public, max-age=${PUBLIC_EDGE_TTL_S}`);
    ctx.waitUntil(cache.put(cacheKey, edge));
  }
  return res;
}

export default {
  async fetch(req: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
    const url = new URL(req.url);
    const origin = allowedOrigin(req, env);

    if (req.method === 'OPTIONS') {
      const h = corsHeaders(origin, url.pathname.startsWith('/public/'));
      if (!h.has('access-control-allow-origin')) return new Response(null, { status: 403 });
      h.set('access-control-allow-methods', 'GET, HEAD, PUT');
      h.set('access-control-allow-headers', 'content-type, range, if-none-match');
      h.set('access-control-max-age', '86400');
      return new Response(null, { status: 204, headers: h });
    }
    if (url.pathname.startsWith('/o/')) return handleSigned(req, env, url, origin);
    if (url.pathname.startsWith('/public/')) return handlePublic(req, env, url, ctx);
    return plain(404, 'not_found', origin);
  },
};

interface ExecutionContext {
  waitUntil(promise: Promise<unknown>): void;
}

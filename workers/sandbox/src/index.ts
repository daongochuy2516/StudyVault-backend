// Worker stvsandbox (D-31). Không giữ dữ liệu, không quyền: chỉ trả trang /loader với CSP riêng.
// HTML người dùng không bao giờ đi qua Worker; app gửi thẳng cho loader bằng postMessage.
import { loaderHtml, type LoaderConfig } from './loader';

export interface Env {
  ALLOWED_PARENT_ORIGINS: string; // danh sách cách nhau bởi dấu phẩy
}

/** Deploy Preview của Netlify; CSP frame-ancestors không có wildcard giữa tên nên thêm động. */
export const PREVIEW_ORIGIN = /^https:\/\/deploy-preview-\d+--studyvault-441\.netlify\.app$/;
const MAX_HTML_CHARS = 10 * 1024 * 1024;

export function parseOrigins(list: string): string[] {
  return list
    .split(',')
    .map((s) => s.trim())
    .filter((s) => /^https?:\/\/[A-Za-z0-9.-]+(?::\d+)?$/.test(s));
}

/** Origin của trang nhúng (Referer, app đặt referrerpolicy="origin") nếu là Deploy Preview. */
export function previewAncestor(req: Request): string | null {
  const referer = req.headers.get('referer');
  if (!referer) return null;
  try {
    const origin = new URL(referer).origin;
    return PREVIEW_ORIGIN.test(origin) ? origin : null;
  } catch {
    return null;
  }
}

/**
 * CSP của loader. Nội dung (trang cũ tự chứa) được chạy script inline, eval, tải ảnh/font/script
 * https, nhưng không kết nối mạng (connect-src 'none': không gọi được API Supabase hay gửi dữ
 * liệu bằng fetch/XHR/WebSocket), không gửi form, chỉ app mới nhúng được. `sandbox` lặp lại cờ
 * của iframe phòng khi ai đó mở /loader trực tiếp.
 */
export function loaderCsp(ancestors: string[]): string {
  return [
    "default-src 'none'",
    "script-src 'unsafe-inline' 'unsafe-eval' https: data: blob:",
    "style-src 'unsafe-inline' https: data:",
    'img-src data: blob: https:',
    'font-src data: https:',
    'media-src data: blob: https:',
    'frame-src https: data: blob:',
    'child-src https: data: blob:',
    'worker-src blob: data:',
    "connect-src 'none'",
    "form-action 'none'",
    "base-uri 'none'",
    "manifest-src 'none'",
    `frame-ancestors ${ancestors.length > 0 ? ancestors.join(' ') : "'none'"}`,
    'sandbox allow-scripts allow-popups allow-modals allow-forms',
  ].join('; ');
}

function text(status: number, body: string): Response {
  return new Response(body, {
    status,
    headers: {
      'content-type': 'text/plain; charset=utf-8',
      'cache-control': 'no-store',
      'x-content-type-options': 'nosniff',
    },
  });
}

export function handle(req: Request, env: Env): Response {
  const url = new URL(req.url);
  if (url.pathname !== '/loader') return text(404, 'not_found');
  if (req.method !== 'GET' && req.method !== 'HEAD') return text(405, 'method');

  const origins = parseOrigins(env.ALLOWED_PARENT_ORIGINS);
  const preview = previewAncestor(req);
  const ancestors = preview && !origins.includes(preview) ? [...origins, preview] : origins;
  const config: LoaderConfig = {
    allowedOrigins: origins,
    previewPattern: PREVIEW_ORIGIN.source,
    maxChars: MAX_HTML_CHARS,
  };
  return new Response(req.method === 'HEAD' ? null : loaderHtml(config), {
    status: 200,
    headers: {
      'content-type': 'text/html; charset=utf-8',
      'content-security-policy': loaderCsp(ancestors),
      'x-content-type-options': 'nosniff',
      'referrer-policy': 'no-referrer',
      'permissions-policy':
        'camera=(), microphone=(), geolocation=(), payment=(), usb=(), serial=(), bluetooth=()',
      'cross-origin-resource-policy': 'cross-origin',
      'x-robots-tag': 'noindex',
      // frame-ancestors thay đổi theo Referer (Deploy Preview) nên không cache dùng chung.
      'cache-control': 'no-store',
    },
  });
}

export default {
  fetch(req: Request, env: Env): Response {
    return handle(req, env);
  },
};

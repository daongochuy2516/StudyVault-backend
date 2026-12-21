// Dùng chung cho Edge Function của StudyVault (Deno, chạy trong supabase-edge-functions trên VPS).
import { createClient, type SupabaseClient } from 'npm:@supabase/supabase-js@2';

const ORIGINS = (
  Deno.env.get('STUDYVAULT_ALLOWED_ORIGINS') ??
  'https://studyvault.daongochuy.qzz.io,https://studyvault-441.netlify.app,http://localhost:5173,http://localhost:4173'
)
  .split(',')
  .map((s) => s.trim());
const PREVIEW_ORIGIN = /^https:\/\/deploy-preview-\d+--studyvault-441\.netlify\.app$/;

export function corsHeaders(req: Request): Record<string, string> {
  const origin = req.headers.get('origin') ?? '';
  const ok = ORIGINS.includes(origin) || PREVIEW_ORIGIN.test(origin);
  return {
    ...(ok ? { 'access-control-allow-origin': origin, vary: 'Origin' } : {}),
    'access-control-allow-headers': 'authorization, x-client-info, apikey, content-type',
    'access-control-allow-methods': 'POST, OPTIONS',
    'access-control-max-age': '86400',
  };
}

/** Origin nằm đúng trong danh sách STUDYVAULT_ALLOWED_ORIGINS (không tính Deploy Preview), hoặc
 *  undefined. Dùng khi origin được ghi vào thứ mang bí mật (liên kết có token của admin-users):
 *  bản xem trước có thể dựng từ PR của người ngoài, không được nhận token tài khoản. */
export function listedOrigin(req: Request): string | undefined {
  const origin = req.headers.get('origin') ?? '';
  return ORIGINS.includes(origin) ? origin : undefined;
}

export function json(req: Request, body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      ...corsHeaders(req),
      'content-type': 'application/json',
      'cache-control': 'no-store',
    },
  });
}

export class HttpError extends Error {
  constructor(
    public status: number,
    public code: string,
  ) {
    super(code);
  }
}

/** Client gọi PostgREST bằng chính JWT của người gọi: RLS và is_admin() tính theo người đó.
 *  Không có JWT (khách) thì đi bằng anon key. JWT giả thì PostgREST từ chối. */
export function callerClient(req: Request): SupabaseClient {
  const auth = req.headers.get('authorization') ?? '';
  const token = auth.startsWith('Bearer ') ? auth.slice(7).trim() : '';
  const isJwt = token.split('.').length === 3;
  return createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_ANON_KEY')!, {
    global: { headers: isJwt ? { Authorization: `Bearer ${token}` } : {} },
    auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
  });
}

/** headers: thêm vào mọi request (vd. x-sv-actor cho nhật ký 017_audit). */
export function serviceClient(headers?: Record<string, string>): SupabaseClient {
  return createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
    ...(headers ? { global: { headers } } : {}),
    auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
  });
}

export async function readJson(req: Request): Promise<Record<string, unknown>> {
  if (req.method !== 'POST') throw new HttpError(405, 'method_not_allowed');
  const text = await req.text();
  if (text.length > 64 * 1024) throw new HttpError(413, 'too_large');
  try {
    const body = JSON.parse(text);
    if (body && typeof body === 'object' && !Array.isArray(body)) return body;
  } catch {
    // rơi xuống lỗi chung
  }
  throw new HttpError(400, 'invalid_json');
}

/** Bọc handler: OPTIONS, lỗi HttpError → JSON, lỗi lạ → 500 không lộ chi tiết. */
export function serve(name: string, handler: (req: Request) => Promise<Response>) {
  Deno.serve(async (req) => {
    if (req.method === 'OPTIONS')
      return new Response(null, { status: 204, headers: corsHeaders(req) });
    try {
      return await handler(req);
    } catch (e) {
      if (e instanceof HttpError) return json(req, { error: e.code }, e.status);
      console.error(`[${name}]`, e);
      return json(req, { error: 'internal' }, 500);
    }
  });
}

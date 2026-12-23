// Edge Function `restore` (P6-35, D-67): khôi phục hệ thống từ bản sao lưu R2, xác nhận bằng OTP email.
//
// Người gọi phải (1) là admin (is_admin() bằng JWT của họ), (2) có phiên còn sống ở GoTrue và (3) có
// email nằm trong STUDYVAULT_RESTORE_ADMINS. Biến đó chỉ nằm trong .env trên VPS: không đọc / sửa
// được từ web hay database. Function chỉ xếp hàng yêu cầu; restore-r2.sh (cron root) mới tráo
// database, và tự kiểm lại danh sách lần nữa.
//
// POST { action: 'status' }              admin → { configured, trusted, email?, requests }
// POST { action: 'list' }                → { backups: [{ key, size }] } mới nhất trước
// POST { action: 'send-code', key }      → { id, expires_at }: gửi mã 6 số tới email của người gọi
// POST { action: 'confirm', id, code }   → { ok: true }: máy chủ bắt đầu trong khoảng 1 phút
import { callerClient, HttpError, json, readJson, serve, serviceClient } from '../_shared/http.ts';
import { mailConfigured, sendMail } from '../_shared/mail.ts';
import { r2Client } from '../_shared/r2.ts';

const PREFIX = 'studyvault/backups/';
const KEY =
  /^studyvault\/backups\/studyvault-(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})(\d{2})\.tar\.enc$/;

function trustedEmails(): string[] {
  return (Deno.env.get('STUDYVAULT_RESTORE_ADMINS') ?? '')
    .split(/[,;]/)
    .map((s) => s.trim().toLowerCase())
    .filter(Boolean);
}

/** "huy@gmail.com" → "h***@gmail.com". */
function maskEmail(email: string): string {
  const [name, domain] = email.split('@');
  return `${name.slice(0, 1)}***@${domain}`;
}

type DbError = { code?: string; message?: string; details?: string | null };

/** Lỗi RPC → mã ngắn. Hàm chưa có (database cũ hơn 029, vd. vừa khôi phục bản cũ) → 503. */
function dbError(e: DbError): never {
  const msg = e.message ?? '';
  if (e.code === 'PGRST202' || e.code === '42883') throw new HttpError(503, 'restore_not_ready');
  if (e.code === '42501') throw new HttpError(403, 'forbidden');
  if (msg === 'restore_in_progress') throw new HttpError(409, 'restore_in_progress');
  console.error('[restore]', e.code, msg);
  throw new HttpError(500, 'internal');
}

async function listBackups(): Promise<Array<{ key: string; size: number }>> {
  const id = Deno.env.get('R2_ACCESS_KEY_ID');
  const secret = Deno.env.get('R2_SECRET_ACCESS_KEY');
  const endpoint = Deno.env.get('R2_ENDPOINT');
  const bucket = Deno.env.get('R2_BUCKET');
  if (!id || !secret || !endpoint || !bucket) throw new HttpError(503, 'storage_not_configured');
  const client = r2Client(id, secret);
  const out: Array<{ key: string; size: number }> = [];
  let after = '';
  for (let page = 0; page < 10; page++) {
    const url = new URL(`${endpoint}/${bucket}`);
    url.searchParams.set('list-type', '2');
    url.searchParams.set('prefix', PREFIX);
    if (after) url.searchParams.set('start-after', after);
    let text: string;
    try {
      const res = await client.fetch(url.toString(), { method: 'GET' });
      text = await res.text();
      if (!res.ok) throw new Error(`R2 ${res.status}`);
    } catch (e) {
      console.error('[restore] list', e instanceof Error ? e.message : e);
      throw new HttpError(502, 'storage_unavailable');
    }
    let last = '';
    for (const [, body] of text.matchAll(/<Contents>([\s\S]*?)<\/Contents>/g)) {
      const key = /<Key>([^<]+)<\/Key>/.exec(body)?.[1] ?? '';
      const size = Number(/<Size>(\d+)<\/Size>/.exec(body)?.[1]);
      last = key || last;
      if (KEY.test(key) && size > 0) out.push({ key, size });
    }
    if (!text.includes('<IsTruncated>true</IsTruncated>') || !last) break;
    after = last;
  }
  // Tên chứa thời điểm UTC nên thứ tự chữ là thứ tự thời gian.
  return out.sort((a, b) => (a.key < b.key ? 1 : -1));
}

/** Mã 6 số, bỏ phần dư để mọi mã có xác suất bằng nhau. */
function newCode(): string {
  const buf = new Uint32Array(1);
  do crypto.getRandomValues(buf);
  while (buf[0] >= 4_294_000_000);
  return String(buf[0] % 1_000_000).padStart(6, '0');
}

/** DB chỉ giữ HMAC (khoá là service_role key, không nằm trong DB): đọc được bảng cũng không dò ra mã. */
async function hashCode(userId: string, code: string): Promise<string> {
  const enc = new TextEncoder();
  const key = await crypto.subtle.importKey(
    'raw',
    enc.encode(Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  const sig = await crypto.subtle.sign('HMAC', key, enc.encode(`restore:${userId}:${code}`));
  return Array.from(new Uint8Array(sig), (b) => b.toString(16).padStart(2, '0')).join('');
}

function backupTime(key: string): string {
  const [, y, mo, d, h, mi, s] = KEY.exec(key)!;
  return new Intl.DateTimeFormat('vi-VN', {
    dateStyle: 'short',
    timeStyle: 'short',
    timeZone: 'Asia/Ho_Chi_Minh',
  }).format(new Date(`${y}-${mo}-${d}T${h}:${mi}:${s}Z`));
}

function codeMail(code: string, key: string) {
  const when = backupTime(key);
  const p = 'margin:0 0 12px;font-size:15px;line-height:1.6';
  return {
    subject: 'StudyVault: mã xác nhận khôi phục hệ thống',
    text:
      `Mã xác nhận: ${code}\n\n` +
      `Mã này cho phép thay toàn bộ dữ liệu StudyVault bằng bản sao lưu lúc ${when}. ` +
      `Mã hết hạn sau 10 phút.\n\n` +
      `Không phải bạn yêu cầu? Đừng đưa mã cho ai và đổi mật khẩu tài khoản admin ngay: ` +
      `có người đang dùng được tài khoản của bạn.`,
    html:
      `<!doctype html><html lang="vi"><body style="margin:0;padding:24px;background:#f4f4f5;color:#18181b;font-family:Arial,Helvetica,sans-serif">` +
      `<div style="max-width:464px;margin:0 auto;padding:28px;background:#fff;border:1px solid #e4e4e7">` +
      `<p style="margin:0 0 16px;font-size:14px;font-weight:bold;color:#2b55c6">StudyVault</p>` +
      `<h1 style="margin:0 0 12px;font-size:22px">Khôi phục hệ thống</h1>` +
      `<p style="${p}">Mã này cho phép thay <strong>toàn bộ dữ liệu</strong> StudyVault bằng bản sao lưu lúc <strong>${when}</strong>:</p>` +
      `<p style="margin:0 0 12px;font-size:32px;font-weight:bold;letter-spacing:6px">${code}</p>` +
      `<p style="${p}">Mã hết hạn sau 10 phút.</p>` +
      `<p style="margin:0;font-size:13px;line-height:1.5;color:#52525b">Không phải bạn yêu cầu? Đừng đưa mã cho ai và đổi mật khẩu tài khoản admin ngay: có người đang dùng được tài khoản của bạn.</p>` +
      `</div></body></html>`,
  };
}

serve('restore', async (req) => {
  const body = await readJson(req);
  const { data: isAdmin, error: authError } = await callerClient(req).rpc('is_admin');
  // Ngay sau khi tráo database, PostgREST / GoTrue mất vài giây mới sẵn sàng: đó không phải lỗi phiên.
  if (authError)
    throw /^PGRST3/.test(authError.code ?? '')
      ? new HttpError(401, 'unauthorized')
      : new HttpError(503, 'unavailable');
  if (isAdmin !== true) throw new HttpError(403, 'forbidden');

  // Hỏi GoTrue thay vì tin JWT: phiên đã đăng xuất / bị thu hồi thì dừng, email là email hiện tại.
  const svc = serviceClient();
  const token = (req.headers.get('authorization') ?? '').replace(/^Bearer\s+/i, '');
  const { data: auth, error: userError } = await svc.auth.getUser(token);
  const user = auth?.user;
  if (userError || !user)
    throw [401, 403, 404].includes(userError?.status ?? 0)
      ? new HttpError(401, 'unauthorized')
      : new HttpError(503, 'unavailable');
  const email = (user.email_confirmed_at && user.email?.toLowerCase()) || '';

  const allowed = trustedEmails();
  const configured = allowed.length > 0 && mailConfigured();
  const trusted = configured && email !== '' && allowed.includes(email);

  if (body.action === 'status') {
    if (!trusted) return json(req, { configured, trusted, requests: [] });
    const { data, error } = await svc.rpc('restore_list', { p_limit: 5 });
    if (error) dbError(error);
    const requests = (data as Array<{ admin_email: string }>).map((r) => ({
      ...r,
      admin_email: r.admin_email.includes('@') ? maskEmail(r.admin_email) : r.admin_email,
    }));
    return json(req, { configured, trusted, email: maskEmail(email), requests });
  }

  if (!configured) throw new HttpError(503, 'restore_not_configured');
  if (!trusted) throw new HttpError(403, 'restore_not_trusted');

  switch (body.action) {
    case 'list':
      return json(req, { backups: (await listBackups()).slice(0, 100) });

    case 'send-code': {
      const key = body.key;
      if (typeof key !== 'string' || !KEY.test(key)) throw new HttpError(400, 'invalid_input');
      const backup = (await listBackups()).find((b) => b.key === key);
      if (!backup) throw new HttpError(404, 'not_found');
      const code = newCode();
      const { data, error } = await svc.rpc('restore_code_create', {
        p_user: user.id,
        p_email: email,
        p_object_key: key,
        p_size_bytes: backup.size,
        p_code_hash: await hashCode(user.id, code),
      });
      if (error) {
        if (error.message === 'rate_limited')
          return json(req, { error: 'rate_limited', detail: error.details ?? '' }, 429);
        dbError(error);
      }
      if (!(await sendMail({ to: email, ...codeMail(code, key) }))) {
        await svc.rpc('restore_code_cancel', { p_id: data.id });
        throw new HttpError(502, 'email_failed');
      }
      return json(req, { id: data.id, expires_at: data.expires_at });
    }

    case 'confirm': {
      const { id, code } = body;
      if (!Number.isSafeInteger(id) || typeof code !== 'string' || !/^\d{6}$/.test(code))
        throw new HttpError(400, 'invalid_input');
      const { data, error } = await svc.rpc('restore_code_confirm', {
        p_id: id,
        p_user: user.id,
        p_email: email,
        p_code_hash: await hashCode(user.id, code),
      });
      if (error) dbError(error);
      if (data.ok !== true)
        return json(req, { error: data.error, detail: data.attempts_left?.toString() ?? '' }, 409);
      return json(req, { ok: true });
    }

    default:
      throw new HttpError(400, 'unknown_action');
  }
});

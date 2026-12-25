// Edge Function `send-email` (D-72): Send Email Hook của GoTrue, gửi thư qua HTTP API của Resend thay
// cho SMTP. Bật bằng STUDYVAULT_MAIL_HOOK=true; tắt thì GoTrue gửi SMTP như cũ, không gọi tới đây.
//
// GoTrue gọi nội bộ (http://host.docker.internal:9000/send-email) và đợi tối đa 5 giây tính cả các
// lần thử lại. Cổng API cũng dẫn tới được đường này, nên chữ ký của hook là hàng rào duy nhất.
//
// Trả về: 200 đã gửi · 401 chữ ký sai · 400 dữ liệu sai / loại thư lạ · 503 + retry-after lỗi tạm thời
// (GoTrue gọi lại ngay) · 502 Resend từ chối · 504 hết giờ. Log không có email, token hay nội dung thư.
import { deliverMail, mailConfigured, type Mail, type MailResult } from '../_shared/mail.ts';
import { EMAIL_CHANGE, REAUTHENTICATION } from './accountTemplates.ts';
import { render, type Vars } from './render.ts';
import { verifySignature } from './signature.ts';
import { TEMPLATES } from './templates.ts';

const MAX_BODY = 256 * 1024;
const SEND_TIMEOUT_MS = 3_500;
// Lỗi muộn hơn mức này thì không xin gọi lại (503): tối đa 3 lần gọi phải vừa trong 5 giây của GoTrue,
// nếu không thư có thể đi sau khi GoTrue đã bỏ token (người nhận bấm vào link chết). Không che được
// trường hợp GoTrue tự gọi lại sau 2 giây vì container functions đang khởi động lại.
const RETRY_WITHIN_MS = 700;

// Tiêu đề phải khớp GOTRUE_MAILER_SUBJECTS_* trong lớp phủ (đường SMTP); có test so hai bên.
const KINDS: Record<string, { subject: string; html: string }> = {
  signup: { subject: 'Xác nhận email StudyVault', html: TEMPLATES.confirmation },
  recovery: { subject: 'StudyVault: đặt mật khẩu', html: TEMPLATES.recovery },
  invite: { subject: 'Lời mời tham gia StudyVault', html: TEMPLATES.invite },
  magiclink: { subject: 'Đăng nhập StudyVault', html: TEMPLATES.magicLink },
  email_change: { subject: 'Xác nhận đổi email StudyVault', html: EMAIL_CHANGE },
  reauthentication: { subject: 'Mã xác thực StudyVault', html: REAUTHENTICATION },
};

class BadPayload extends Error {}

const record = (v: unknown): Vars =>
  v !== null && typeof v === 'object' && !Array.isArray(v) ? (v as Vars) : {};
const string = (v: unknown) => (typeof v === 'string' ? v : '');

function required(v: unknown, name: string): string {
  if (typeof v !== 'string' || v === '') throw new BadPayload(`thiếu ${name}`);
  return v;
}

/** Payload của hook → các thư phải gửi. Đổi email an toàn có hai thư, còn lại một. */
function buildMails(kind: string, user: Vars, data: Vars): Mail[] {
  const { subject, html } = KINDS[kind];
  const vars = {
    // Không dùng `email_data.site_url`: GoTrue đặt ở đó URL của API, không phải của trang web.
    SiteURL: required(Deno.env.get('MAIL_SITE_URL'), 'MAIL_SITE_URL').replace(/\/+$/, ''),
    Email: string(user.email),
    Data: record(user.user_metadata),
    RedirectTo: string(data.redirect_to),
  };
  const mail = (to: string, extra: Vars): Mail => ({
    to,
    subject,
    html: render(html, { ...vars, ...extra }),
  });

  if (kind === 'email_change') {
    const newEmail = required(user.new_email, 'new_email');
    // Tên trường của GoTrue bị ngược: token_hash là của email mới, token_hash_new của email cũ.
    const currentHash = string(data.token_hash_new);
    const both = currentHash !== '' && vars.Email !== '';
    const change = (to: string, TokenHash: string) =>
      mail(to, { NewEmail: newEmail, SendingTo: to, TokenHash, Both: both });
    const mails = [change(newEmail, required(data.token_hash, 'token_hash'))];
    if (both) mails.push(change(vars.Email, currentHash));
    return mails;
  }

  const to = required(user.email, 'email');
  return kind === 'reauthentication'
    ? [mail(to, { Token: required(data.token, 'token') })]
    : [mail(to, { TokenHash: required(data.token_hash, 'token_hash') })];
}

function reply(status: number, error?: string, headers: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(error ? { error } : {}), {
    status,
    // GoTrue bắt buộc application/json, kể cả khi lỗi.
    headers: { 'content-type': 'application/json', 'cache-control': 'no-store', ...headers },
  });
}

/** Đọc body, dừng ngay khi quá MAX_BODY: ai cũng gọi được, và content-length có thể không có. */
async function readBody(req: Request): Promise<string | null> {
  const reader = req.body?.getReader();
  const decoder = new TextDecoder();
  let text = '';
  let size = 0;
  while (reader) {
    const { done, value } = await reader.read();
    if (done) break;
    size += value.byteLength;
    if (size > MAX_BODY) {
      await reader.cancel();
      return null;
    }
    text += decoder.decode(value, { stream: true });
  }
  return text + decoder.decode();
}

async function handle(req: Request): Promise<Response> {
  if (req.method !== 'POST') return reply(405, 'method_not_allowed');
  if (Number(req.headers.get('content-length')) > MAX_BODY) return reply(413, 'too_large');
  const body = await readBody(req);
  if (body === null) return reply(413, 'too_large');
  if (!(await verifySignature(req.headers, body, Deno.env.get('MAIL_HOOK_SECRET') ?? '')))
    return reply(401, 'invalid_signature');

  if (!mailConfigured()) {
    console.error('[send-email] chưa cấu hình Resend');
    return reply(500, 'mail_not_configured');
  }

  let kind = '';
  let mails: Mail[];
  try {
    const payload = record(JSON.parse(body));
    const data = record(payload.email_data);
    kind = string(data.email_action_type);
    if (!Object.hasOwn(KINDS, kind)) {
      // Thư báo "vừa đổi mật khẩu"… của GoTrue: đang tắt, chưa có mẫu.
      console.error(
        '[send-email] loại thư chưa hỗ trợ:',
        kind.replace(/[^a-z_]/g, '').slice(0, 60),
      );
      return reply(400, 'unsupported_type');
    }
    mails = buildMails(kind, record(payload.user), data);
  } catch (e) {
    console.error('[send-email]', kind, e instanceof BadPayload ? e.message : 'payload hỏng');
    return reply(400, 'invalid_payload');
  }

  const start = performance.now();
  const results = await Promise.all(mails.map((m) => deliverMail(m, SEND_TIMEOUT_MS)));
  const elapsed = Math.round(performance.now() - start);
  const has = (r: MailResult) => results.includes(r);
  console.log('[send-email]', kind, results.join(','), `${elapsed}ms`);

  if (has('failed')) return reply(502, 'mail_rejected');
  if (has('timeout')) return reply(504, 'mail_timeout');
  if (has('retry'))
    return elapsed <= RETRY_WITHIN_MS
      ? reply(503, 'mail_unavailable', { 'retry-after': '1' })
      : reply(502, 'mail_unavailable');
  return reply(200);
}

Deno.serve(async (req) => {
  try {
    return await handle(req);
  } catch (e) {
    console.error('[send-email]', e instanceof Error ? e.name : 'error');
    return reply(500, 'internal');
  }
});

// Gửi thư từ Edge Function qua HTTP API của Resend. Dùng cho mã OTP của `restore` và mọi thư của
// GoTrue khi bật hook (`send-email`, D-72). Khoá là SMTP_PASS trong .env: với Resend, mật khẩu SMTP
// chính là API key.

export function mailConfigured(): boolean {
  return (
    Deno.env.get('MAIL_HOST') === 'smtp.resend.com' &&
    !!Deno.env.get('MAIL_API_KEY') &&
    !!Deno.env.get('MAIL_FROM')
  );
}

export interface Mail {
  to: string;
  subject: string;
  html: string;
  text?: string;
}

/** sent: Resend đã nhận. retry: lỗi tạm thời, chưa gửi. timeout: không rõ đã gửi chưa. */
export type MailResult = 'sent' | 'retry' | 'failed' | 'timeout';

async function sha256Hex(text: string): Promise<string> {
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text));
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, '0')).join('');
}

/**
 * Gửi một thư. Idempotency-Key là mã băm của chính nội dung request: mỗi thư mang token riêng nên
 * hai thư khác nhau không trùng khoá, còn thử lại đúng thư đó trong 24 giờ thì Resend không gửi lần
 * hai. Không ghi địa chỉ hay nội dung thư ra log.
 */
export async function deliverMail(mail: Mail, timeoutMs: number): Promise<MailResult> {
  const name = (Deno.env.get('MAIL_FROM_NAME') || 'StudyVault').replace(/["\\<>\r\n]/g, '');
  const body = JSON.stringify({ ...mail, from: `"${name}" <${Deno.env.get('MAIL_FROM')}>` });
  try {
    const res = await fetch('https://api.resend.com/emails', {
      method: 'POST',
      headers: {
        authorization: `Bearer ${Deno.env.get('MAIL_API_KEY')}`,
        'content-type': 'application/json',
        'idempotency-key': await sha256Hex(body),
      },
      body,
      signal: AbortSignal.timeout(timeoutMs),
    });
    if (res.ok) {
      await res.body?.cancel();
      return 'sent';
    }
    // Chỉ lấy mã lỗi (`name`): `message` của Resend có thể chứa địa chỉ người nhận.
    const error = (await res.json().catch(() => null)) as { name?: unknown } | null;
    const code =
      typeof error?.name === 'string' && /^[a-z_]{1,60}$/.test(error.name) ? error.name : '';
    console.error('[mail] Resend trả HTTP', res.status, code);
    // 409 concurrent: lần gửi trước của đúng thư này còn đang chạy.
    return res.status === 429 || res.status >= 500 || code === 'concurrent_idempotent_requests'
      ? 'retry'
      : 'failed';
  } catch (e) {
    const error = e instanceof Error ? e.name : 'error';
    console.error('[mail]', error);
    return error === 'TimeoutError' || error === 'AbortError' ? 'timeout' : 'retry';
  }
}

export async function sendMail(mail: Mail): Promise<boolean> {
  return (await deliverMail(mail, 15_000)) === 'sent';
}

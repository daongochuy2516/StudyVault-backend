// Gửi thư từ Edge Function qua HTTP API của Resend (GoTrue gửi thư của nó bằng SMTP, không dùng file
// này). Khoá là SMTP_PASS trong .env: với Resend, mật khẩu SMTP chính là API key.

export function mailConfigured(): boolean {
  return (
    Deno.env.get('MAIL_HOST') === 'smtp.resend.com' &&
    !!Deno.env.get('MAIL_API_KEY') &&
    !!Deno.env.get('MAIL_FROM')
  );
}

export async function sendMail(mail: {
  to: string;
  subject: string;
  html: string;
  text: string;
}): Promise<boolean> {
  try {
    const res = await fetch('https://api.resend.com/emails', {
      method: 'POST',
      headers: {
        authorization: `Bearer ${Deno.env.get('MAIL_API_KEY')}`,
        'content-type': 'application/json',
      },
      body: JSON.stringify({ ...mail, from: `StudyVault <${Deno.env.get('MAIL_FROM')}>` }),
      signal: AbortSignal.timeout(15_000),
    });
    // Không ghi địa chỉ hay nội dung thư ra log.
    if (!res.ok) console.error('[mail] Resend trả HTTP', res.status);
    await res.body?.cancel();
    return res.ok;
  } catch (e) {
    console.error('[mail]', e instanceof Error ? e.name : 'error');
    return false;
  }
}

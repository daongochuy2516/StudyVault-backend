// Hai mẫu StudyVault chưa có ở frontend (GoTrue gửi bằng mẫu tiếng Anh mặc định khi dùng SMTP): đổi
// email và mã xác thực lại. App chưa có màn nào gọi tới, nhưng API của GoTrue thì có. Cùng khung với
// các mẫu trong templates.ts, cùng cú pháp (render.ts).

const layout = (title: string, body: string, footer: string) => `<!doctype html>
<html lang="vi">
  <head>
    <meta charset="utf-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1" />
    <meta name="color-scheme" content="light dark" />
    <title>StudyVault: ${title.toLowerCase()}</title>
  </head>
  <body style="margin: 0; padding: 0; background: #f4f4f5; color: #18181b">
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background: #f4f4f5">
      <tr>
        <td align="center" style="padding: 24px 12px">
          <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width: 520px; background: #ffffff; border: 1px solid #e4e4e7; border-radius: 16px">
            <tr>
              <td style="padding: 28px 28px 8px; font-family: Arial, Helvetica, sans-serif; font-size: 15px; line-height: 1.6">
                <p style="margin: 0 0 16px; font-size: 14px; font-weight: bold; color: #2b55c6">StudyVault</p>
                <h1 style="margin: 0 0 12px; font-size: 22px; line-height: 1.3; color: #18181b">${title}</h1>
                ${body}
              </td>
            </tr>
            <tr>
              <td style="padding: 8px 28px 28px; font-family: Arial, Helvetica, sans-serif; font-size: 13px; line-height: 1.5; color: #52525b">
                ${footer}
              </td>
            </tr>
          </table>
          <p style="margin: 16px 0 0; font-family: Arial, Helvetica, sans-serif; font-size: 12px; color: #71717a">
            Thư tự động từ StudyVault ({{ .SiteURL }}). StudyVault không bao giờ hỏi mật khẩu qua email.
          </p>
        </td>
      </tr>
    </table>
  </body>
</html>
`;

// email = địa chỉ nhận chính thư này (.SendingTo): /auth/confirm so nó với tài khoản sau verifyOtp.
const CHANGE_LINK =
  '{{ .SiteURL }}/auth/confirm?token_hash={{ .TokenHash }}&amp;type=email_change&amp;email={{ .SendingTo | urlquery }}';

export const EMAIL_CHANGE = layout(
  'Xác nhận đổi email',
  `<p style="margin: 0 0 12px">Có yêu cầu đổi email tài khoản StudyVault{{ if .Email }} từ <strong>{{ .Email }}</strong>{{ end }} sang <strong>{{ .NewEmail }}</strong>.{{ if .Both }} Phải bấm xác nhận trong thư gửi tới cả hai địa chỉ thì email mới đổi.{{ end }}</p>
                <p style="margin: 16px 0 8px"><a href="${CHANGE_LINK}" style="display: inline-block; padding: 12px 20px; background: #2b55c6; color: #ffffff; text-decoration: none; border-radius: 10px; font-weight: bold">Xác nhận đổi email</a></p>`,
  `<p style="margin: 0">Liên kết dùng được một lần, hết hạn sau 1 giờ. Không yêu cầu đổi email? Đừng bấm, email sẽ giữ nguyên.</p>
                <p style="margin: 12px 0 0">Nút không bấm được? Chép liên kết này vào trình duyệt:<br /><span style="word-break: break-all; color: #2b55c6">${CHANGE_LINK}</span></p>`,
);

export const REAUTHENTICATION = layout(
  'Mã xác thực',
  `<p style="margin: 0 0 12px">Nhập mã này để xác nhận thao tác trên tài khoản <strong>{{ .Email }}</strong>:</p>
                <p style="margin: 0 0 12px; font-size: 28px; font-weight: bold; letter-spacing: 4px">{{ .Token }}</p>`,
  `<p style="margin: 0">Mã dùng được một lần, hết hạn sau 1 giờ. Không phải bạn yêu cầu? Đừng đưa mã cho ai và đổi mật khẩu.</p>`,
);

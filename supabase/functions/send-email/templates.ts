// SINH TỰ ĐỘNG từ public/email-templates của repo frontend, đừng sửa tay:
//   npm run gen:email-templates
export const TEMPLATES = {
  confirmation: `<!doctype html>
<html lang="vi">
  <head>
    <meta charset="utf-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1" />
    <meta name="color-scheme" content="light dark" />
    <title>StudyVault: xác nhận email</title>
  </head>
  
  <body style="margin: 0; padding: 0; background: #f4f4f5; color: #18181b">
    <div style="display: none; max-height: 0; overflow: hidden">
      Xác nhận email để kích hoạt tài khoản StudyVault.
    </div>
    <table
      role="presentation"
      width="100%"
      cellpadding="0"
      cellspacing="0"
      style="background: #f4f4f5"
    >
      <tr>
        <td align="center" style="padding: 24px 12px">
          <table
            role="presentation"
            width="100%"
            cellpadding="0"
            cellspacing="0"
            style="
              max-width: 520px;
              background: #ffffff;
              border: 1px solid #e4e4e7;
              border-radius: 16px;
            "
          >
            <tr>
              <td style="padding: 28px 28px 8px; font-family: Arial, Helvetica, sans-serif">
                <p style="margin: 0 0 16px; font-size: 14px; font-weight: bold; color: #2b55c6">
                  StudyVault
                </p>
                <h1 style="margin: 0 0 12px; font-size: 22px; line-height: 1.3; color: #18181b">
                  Xác nhận email của bạn
                </h1>
                <p style="margin: 0 0 12px; font-size: 15px; line-height: 1.6">
                  Xin chào{{ if .Data.display_name }} {{ .Data.display_name }}{{ end }},
                </p>
                <p style="margin: 0 0 12px; font-size: 15px; line-height: 1.6">
                  Bạn vừa đăng ký StudyVault bằng <strong>{{ .Email }}</strong>. Bấm nút dưới đây để
                  kích hoạt tài khoản.
                </p>
              </td>
            </tr>
            <tr>
              <td
                align="left"
                style="padding: 8px 28px 8px; font-family: Arial, Helvetica, sans-serif"
              >
                <a
                  href="{{ .SiteURL }}/auth/confirm?token_hash={{ .TokenHash }}&amp;type=signup&amp;email={{ .Email | urlquery }}&amp;next={{ .RedirectTo | urlquery }}"
                  style="
                    display: inline-block;
                    padding: 12px 20px;
                    background: #2b55c6;
                    color: #ffffff;
                    text-decoration: none;
                    border-radius: 10px;
                    font-size: 15px;
                    font-weight: bold;
                  "
                  >Xác nhận email</a
                >
              </td>
            </tr>
            <tr>
              <td
                style="
                  padding: 8px 28px 28px;
                  font-family: Arial, Helvetica, sans-serif;
                  font-size: 13px;
                  line-height: 1.5;
                  color: #52525b;
                "
              >
                <p style="margin: 0">
                  Liên kết hết hạn sau 1 giờ. Không đăng ký StudyVault? Cứ bỏ qua thư.
                </p>
                <p style="margin: 12px 0 0">
                  Nút không bấm được? Chép liên kết này vào trình duyệt:<br />
                  
                  <span style="word-break: break-all; color: #2b55c6">{{ .SiteURL }}/auth/confirm?token_hash={{ .TokenHash }}&amp;type=signup&amp;email={{ .Email | urlquery }}&amp;next={{ .RedirectTo | urlquery }}</span>
                </p>
              </td>
            </tr>
          </table>
          <p
            style="
              margin: 16px 0 0;
              font-family: Arial, Helvetica, sans-serif;
              font-size: 12px;
              color: #71717a;
            "
          >
            Thư tự động từ StudyVault ({{ .SiteURL }}). StudyVault không bao giờ hỏi mật khẩu qua
            email.
          </p>
        </td>
      </tr>
    </table>
  </body>
</html>
`,
  invite: `<!doctype html>
<html lang="vi">
  <head>
    <meta charset="utf-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1" />
    <meta name="color-scheme" content="light dark" />
    <title>Lời mời tham gia StudyVault</title>
  </head>
  
  <body style="margin: 0; padding: 0; background: #f4f4f5; color: #18181b">
    <div style="display: none; max-height: 0; overflow: hidden">
      Bạn được mời dùng StudyVault. Bấm liên kết để đặt mật khẩu.
    </div>
    <table
      role="presentation"
      width="100%"
      cellpadding="0"
      cellspacing="0"
      style="background: #f4f4f5"
    >
      <tr>
        <td align="center" style="padding: 24px 12px">
          <table
            role="presentation"
            width="100%"
            cellpadding="0"
            cellspacing="0"
            style="
              max-width: 520px;
              background: #ffffff;
              border: 1px solid #e4e4e7;
              border-radius: 16px;
            "
          >
            <tr>
              <td style="padding: 28px 28px 8px; font-family: Arial, Helvetica, sans-serif">
                <p style="margin: 0 0 16px; font-size: 14px; font-weight: bold; color: #2b55c6">
                  StudyVault
                </p>
                <h1 style="margin: 0 0 12px; font-size: 22px; line-height: 1.3; color: #18181b">
                  Bạn được mời tham gia StudyVault
                </h1>
                <p style="margin: 0 0 12px; font-size: 15px; line-height: 1.6">
                  Xin chào{{ if .Data.display_name }} {{ .Data.display_name }}{{ end }},
                </p>
                <p style="margin: 0 0 12px; font-size: 15px; line-height: 1.6">
                  Admin của StudyVault đã tạo tài khoản cho <strong>{{ .Email }}</strong>. Bấm nút
                  dưới đây để đặt mật khẩu và bắt đầu học.
                </p>
              </td>
            </tr>
            <tr>
              <td
                align="left"
                style="padding: 8px 28px 8px; font-family: Arial, Helvetica, sans-serif"
              >
                <a
                  href="{{ .SiteURL }}/auth/confirm?token_hash={{ .TokenHash }}&amp;type=invite&amp;email={{ .Email | urlquery }}"
                  style="
                    display: inline-block;
                    padding: 12px 20px;
                    background: #2b55c6;
                    color: #ffffff;
                    text-decoration: none;
                    border-radius: 10px;
                    font-size: 15px;
                    font-weight: bold;
                  "
                  >Đặt mật khẩu</a
                >
              </td>
            </tr>
            <tr>
              <td
                style="
                  padding: 8px 28px 28px;
                  font-family: Arial, Helvetica, sans-serif;
                  font-size: 13px;
                  line-height: 1.5;
                  color: #52525b;
                "
              >
                <p style="margin: 0">
                  Liên kết dùng được một lần, hết hạn sau 1 giờ. Hết hạn thì nhờ admin gửi lại.
                  Không biết lời mời này? Cứ bỏ qua thư.
                </p>
                <p style="margin: 12px 0 0">
                  Nút không bấm được? Chép liên kết này vào trình duyệt:<br />
                  
                  <span style="word-break: break-all; color: #2b55c6">{{ .SiteURL }}/auth/confirm?token_hash={{ .TokenHash }}&amp;type=invite&amp;email={{ .Email | urlquery }}</span>
                </p>
              </td>
            </tr>
          </table>
          <p
            style="
              margin: 16px 0 0;
              font-family: Arial, Helvetica, sans-serif;
              font-size: 12px;
              color: #71717a;
            "
          >
            Thư tự động từ StudyVault ({{ .SiteURL }}). StudyVault không bao giờ hỏi mật khẩu qua
            email.
          </p>
        </td>
      </tr>
    </table>
  </body>
</html>
`,
  magicLink: `<!doctype html>
<html lang="vi">
  <head>
    <meta charset="utf-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1" />
    <meta name="color-scheme" content="light dark" />
    <title>StudyVault: liên kết đăng nhập</title>
  </head>
  
  <body style="margin: 0; padding: 0; background: #f4f4f5; color: #18181b">
    <div style="display: none; max-height: 0; overflow: hidden">
      Liên kết đăng nhập StudyVault của bạn.
    </div>
    <table
      role="presentation"
      width="100%"
      cellpadding="0"
      cellspacing="0"
      style="background: #f4f4f5"
    >
      <tr>
        <td align="center" style="padding: 24px 12px">
          <table
            role="presentation"
            width="100%"
            cellpadding="0"
            cellspacing="0"
            style="
              max-width: 520px;
              background: #ffffff;
              border: 1px solid #e4e4e7;
              border-radius: 16px;
            "
          >
            <tr>
              <td style="padding: 28px 28px 8px; font-family: Arial, Helvetica, sans-serif">
                <p style="margin: 0 0 16px; font-size: 14px; font-weight: bold; color: #2b55c6">
                  StudyVault
                </p>
                <h1 style="margin: 0 0 12px; font-size: 22px; line-height: 1.3; color: #18181b">
                  Đăng nhập StudyVault
                </h1>
                <p style="margin: 0 0 12px; font-size: 15px; line-height: 1.6">
                  Bấm nút dưới đây để đăng nhập vào tài khoản <strong>{{ .Email }}</strong>, không
                  cần mật khẩu.
                </p>
              </td>
            </tr>
            <tr>
              <td
                align="left"
                style="padding: 8px 28px 8px; font-family: Arial, Helvetica, sans-serif"
              >
                <a
                  href="{{ .SiteURL }}/auth/confirm?token_hash={{ .TokenHash }}&amp;type=magiclink&amp;email={{ .Email | urlquery }}&amp;next={{ .RedirectTo | urlquery }}"
                  style="
                    display: inline-block;
                    padding: 12px 20px;
                    background: #2b55c6;
                    color: #ffffff;
                    text-decoration: none;
                    border-radius: 10px;
                    font-size: 15px;
                    font-weight: bold;
                  "
                  >Đăng nhập</a
                >
              </td>
            </tr>
            <tr>
              <td
                style="
                  padding: 8px 28px 28px;
                  font-family: Arial, Helvetica, sans-serif;
                  font-size: 13px;
                  line-height: 1.5;
                  color: #52525b;
                "
              >
                <p style="margin: 0">
                  Liên kết dùng được một lần, hết hạn sau 1 giờ. Không yêu cầu đăng nhập? Cứ bỏ qua
                  thư; không ai vào được tài khoản nếu không có liên kết này.
                </p>
                <p style="margin: 12px 0 0">
                  Nút không bấm được? Chép liên kết này vào trình duyệt:<br />
                  
                  <span style="word-break: break-all; color: #2b55c6">{{ .SiteURL }}/auth/confirm?token_hash={{ .TokenHash }}&amp;type=magiclink&amp;email={{ .Email | urlquery }}&amp;next={{ .RedirectTo | urlquery }}</span>
                </p>
              </td>
            </tr>
          </table>
          <p
            style="
              margin: 16px 0 0;
              font-family: Arial, Helvetica, sans-serif;
              font-size: 12px;
              color: #71717a;
            "
          >
            Thư tự động từ StudyVault ({{ .SiteURL }}). StudyVault không bao giờ hỏi mật khẩu qua
            email.
          </p>
        </td>
      </tr>
    </table>
  </body>
</html>
`,
  recovery: `<!doctype html>
<html lang="vi">
  <head>
    <meta charset="utf-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1" />
    <meta name="color-scheme" content="light dark" />
    <title>StudyVault: đặt mật khẩu</title>
  </head>
  
  <body style="margin: 0; padding: 0; background: #f4f4f5; color: #18181b">
    
    <div style="display: none; max-height: 0; overflow: hidden">{{ if .Data.sv_welcome }}Bạn được mời dùng StudyVault.{{ else }}Liên kết đặt lại mật khẩu StudyVault.{{ end }}</div>
    <table
      role="presentation"
      width="100%"
      cellpadding="0"
      cellspacing="0"
      style="background: #f4f4f5"
    >
      <tr>
        <td align="center" style="padding: 24px 12px">
          <table
            role="presentation"
            width="100%"
            cellpadding="0"
            cellspacing="0"
            style="
              max-width: 520px;
              background: #ffffff;
              border: 1px solid #e4e4e7;
              border-radius: 16px;
            "
          >
            <tr>
              <td style="padding: 28px 28px 8px; font-family: Arial, Helvetica, sans-serif">
                <p style="margin: 0 0 16px; font-size: 14px; font-weight: bold; color: #2b55c6">
                  StudyVault
                </p>
                <h1 style="margin: 0 0 12px; font-size: 22px; line-height: 1.3; color: #18181b">
                  {{ if .Data.sv_welcome }}Bạn được mời tham gia StudyVault{{ else }}Đặt lại mật
                  khẩu{{ end }}
                </h1>
                <p style="margin: 0 0 12px; font-size: 15px; line-height: 1.6">
                  Xin chào{{ if .Data.display_name }} {{ .Data.display_name }}{{ end }},
                </p>
                {{ if .Data.sv_welcome }}
                <p style="margin: 0 0 12px; font-size: 15px; line-height: 1.6">
                  Admin của StudyVault đã tạo tài khoản cho <strong>{{ .Email }}</strong>. Bấm nút
                  dưới đây để đặt mật khẩu và bắt đầu học.
                </p>
                {{ else }}
                <p style="margin: 0 0 12px; font-size: 15px; line-height: 1.6">
                  Có người (hy vọng là bạn) vừa yêu cầu đặt lại mật khẩu cho tài khoản
                  <strong>{{ .Email }}</strong>.
                </p>
                {{ end }}
              </td>
            </tr>
            <tr>
              <td
                align="left"
                style="padding: 8px 28px 8px; font-family: Arial, Helvetica, sans-serif"
              >
                <a
                  href="{{ .SiteURL }}/auth/confirm?token_hash={{ .TokenHash }}&amp;type=recovery&amp;email={{ .Email | urlquery }}"
                  style="
                    display: inline-block;
                    padding: 12px 20px;
                    background: #2b55c6;
                    color: #ffffff;
                    text-decoration: none;
                    border-radius: 10px;
                    font-size: 15px;
                    font-weight: bold;
                  "
                  >{{ if .Data.sv_welcome }}Đặt mật khẩu{{ else }}Đặt mật khẩu mới{{ end }}</a
                >
              </td>
            </tr>
            <tr>
              <td
                style="
                  padding: 8px 28px 28px;
                  font-family: Arial, Helvetica, sans-serif;
                  font-size: 13px;
                  line-height: 1.5;
                  color: #52525b;
                "
              >
                <p style="margin: 0">
                  Liên kết dùng được một lần, hết hạn sau 1 giờ. {{ if .Data.sv_welcome }}Hết hạn
                  thì nhờ admin gửi lại.{{ else }}Không yêu cầu đặt lại? Cứ bỏ qua thư, mật khẩu cũ
                  vẫn dùng được.{{ end }}
                </p>
                <p style="margin: 12px 0 0">
                  Nút không bấm được? Chép liên kết này vào trình duyệt:<br />
                  
                  <span style="word-break: break-all; color: #2b55c6">{{ .SiteURL }}/auth/confirm?token_hash={{ .TokenHash }}&amp;type=recovery&amp;email={{ .Email | urlquery }}</span>
                </p>
              </td>
            </tr>
          </table>
          <p
            style="
              margin: 16px 0 0;
              font-family: Arial, Helvetica, sans-serif;
              font-size: 12px;
              color: #71717a;
            "
          >
            Thư tự động từ StudyVault ({{ .SiteURL }}). StudyVault không bao giờ hỏi mật khẩu qua
            email.
          </p>
        </td>
      </tr>
    </table>
  </body>
</html>
`,
};

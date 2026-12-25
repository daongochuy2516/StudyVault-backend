// Mẫu thư gốc nằm ở repo frontend (public/email-templates/*.html, GoTrue tải khi gửi bằng SMTP). Edge
// Function `send-email` mang bản sao trong templates.ts: khỏi phải tải mẫu qua mạng trong 5 giây của
// hook. File này sinh bản sao đó.
//
//   npm run gen:email-templates -- <thư mục repo frontend>   (mặc định ../frontend)
//
// CI chạy check:parity để bắt bản sao cũ.
import { readFileSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

export const OUTPUT = 'supabase/functions/send-email/templates.ts';
const FILES = {
  confirmation: 'confirmation.html',
  invite: 'invite.html',
  magicLink: 'magic-link.html',
  recovery: 'recovery.html',
};

export function buildTemplates(frontend) {
  const entries = Object.entries(FILES).map(([key, file]) => {
    const html = readFileSync(join(frontend, 'public/email-templates', file), 'utf8')
      .replace(/\r\n/g, '\n')
      // html/template của GoTrue cũng bỏ chú thích HTML khi dựng.
      .replace(/<!--[\s\S]*?-->/g, '');
    if (/[`\\]|\$\{/.test(html)) throw new Error(`${file}: có ký tự không đặt được vào template`);
    return `  ${key}: \`${html}\`,\n`;
  });
  return `// SINH TỰ ĐỘNG từ public/email-templates của repo frontend, đừng sửa tay:
//   npm run gen:email-templates
export const TEMPLATES = {
${entries.join('')}};
`;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  writeFileSync(OUTPUT, buildTemplates(process.argv[2] ?? '../frontend'));
  console.log(`Đã sinh ${OUTPUT}`);
}

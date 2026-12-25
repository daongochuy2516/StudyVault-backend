// Dựng mẫu thư của GoTrue bên ngoài GoTrue: hook bật thì GoTrue không tự dựng mẫu nữa. Chỉ hiểu phần
// cú pháp html/template mà các mẫu đang dùng; gặp thứ khác thì ném lỗi thay vì gửi thư sai:
//   {{ .Ten }}  {{ .Data.ten }}  {{ .Ten | urlquery }}  {{ if .Ten }} … {{ else }} … {{ end }}
// Mọi giá trị chèn vào đều escape HTML, đúng bộ ký tự của html/template.

export type Vars = Record<string, unknown>;

const HTML: Record<string, string> = {
  '&': '&amp;',
  '<': '&lt;',
  '>': '&gt;',
  '"': '&#34;',
  "'": '&#39;',
  '+': '&#43;',
  '\0': '\uFFFD',
};
const escapeHtml = (s: string) => s.replace(/[&<>"'+\0]/g, (c) => HTML[c]);

/** url.QueryEscape của Go: chỉ giữ chữ, số và - _ . ~ ; khoảng trắng thành "+". */
export function queryEscape(s: string): string {
  return encodeURIComponent(s.toWellFormed())
    .replace(/[!'()*]/g, (c) => `%${c.charCodeAt(0).toString(16).toUpperCase()}`)
    .replace(/%20/g, '+');
}

function lookup(vars: Vars, path: string): unknown {
  let value: unknown = vars;
  for (const key of path.slice(1).split('.')) {
    if (value === null || typeof value !== 'object' || !Object.hasOwn(value, key)) return undefined;
    value = (value as Vars)[key];
  }
  return value;
}

/** Chỉ in chữ và số: user_metadata do người dùng tự đặt, có thể là object. */
const text = (v: unknown) => (typeof v === 'string' || typeof v === 'number' ? String(v) : '');

export function render(template: string, vars: Vars): string {
  const parts = template.split(/\{\{\s*(.*?)\s*\}\}/s);
  const stack: Array<{ show: boolean; parent: boolean; otherwise: boolean }> = [];
  let show = true;
  let out = '';
  for (let i = 0; i < parts.length; i++) {
    const part = parts[i];
    if (i % 2 === 0) {
      if (show) out += part;
      continue;
    }
    const cond = /^if (\.[\w.]+)$/.exec(part);
    const value = /^(\.[\w.]+)( \| urlquery)?$/.exec(part);
    const top = stack.at(-1);
    if (cond) {
      const yes = Boolean(lookup(vars, cond[1]));
      stack.push({ show: yes, parent: show, otherwise: false });
      show = show && yes;
    } else if (part === 'else' && top && !top.otherwise) {
      top.otherwise = true;
      show = top.parent && !top.show;
    } else if (part === 'end' && top) {
      show = top.parent;
      stack.pop();
    } else if (value) {
      const raw = text(lookup(vars, value[1]));
      if (show) out += escapeHtml(value[2] ? queryEscape(raw) : raw);
    } else {
      throw new Error('mẫu thư có cú pháp chưa hỗ trợ');
    }
  }
  if (stack.length) throw new Error('mẫu thư thiếu {{ end }}');
  return out;
}

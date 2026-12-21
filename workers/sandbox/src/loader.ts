/*
  Trang loader (D-31). Chạy trên origin sandbox, bên trong iframe `sandbox` của app (không
  allow-same-origin ⇒ origin mờ). Giao thức khớp src/components/html/protocol.ts của app:

    app ──init{nonce}──▶ loader: chỉ nhận từ window.parent, origin trong danh sách cho phép; lần
                                 init đầu chốt origin + nonce, mọi tin sau phải khớp cả hai.
    app ◀─ready{nonce}── loader: gửi tới đúng origin đã chốt (không bao giờ '*').
    app ──render{html}─▶ loader: ghi HTML vào iframe con sandbox (srcdoc), thay iframe cũ.
    app ◀─rendered | error{code}── loader

  installLoader phải TỰ ĐỦ (không tham chiếu gì ngoài tham số): Worker nhúng nó vào trang bằng
  Function.prototype.toString().
*/

export interface LoaderConfig {
  allowedOrigins: string[];
  /** RegExp (chuỗi) cho origin Deploy Preview. */
  previewPattern: string;
  maxChars: number;
}

export const CHANNEL = 'studyvault-sandbox';
export const INNER_SANDBOX = 'allow-scripts allow-popups allow-modals allow-forms';

export function installLoader(win: Window, config: LoaderConfig): void {
  const doc = win.document;
  const channel = 'studyvault-sandbox';
  let parentOrigin: string | null = null;
  let nonce: string | null = null;
  let frame: HTMLIFrameElement | null = null;
  let preview: RegExp | null = null;
  try {
    preview = new RegExp(config.previewPattern);
  } catch {
    preview = null;
  }

  const allowed = (origin: string): boolean =>
    config.allowedOrigins.indexOf(origin) !== -1 || (preview !== null && preview.test(origin));

  const send = (message: Record<string, unknown>): void => {
    if (parentOrigin === null || nonce === null) return;
    const payload: Record<string, unknown> = { channel, v: 1, nonce };
    for (const key of Object.keys(message)) payload[key] = message[key];
    win.parent.postMessage(payload, parentOrigin);
  };

  // Trang trong iframe sandbox không allow-same-origin có origin mờ: chỉ đọc `localStorage` /
  // `sessionStorage` đã ném SecurityError, làm chết cả script của trang cũ (vd. nmthck1 đọc
  // localStorage ở đầu file rồi mới phân trang A4). Chèn trước một script nhỏ thay bằng kho trong
  // bộ nhớ: trang chạy được, chỉ mất phần lưu lại giữa các lần mở (14 §2). CSP của loader cho
  // script inline, iframe con srcdoc thừa hưởng CSP đó. Thẻ đóng ghép bằng mã ký tự để chuỗi
  // này (nằm trong <script> của trang loader) không bao giờ chứa "</script" theo nghĩa đen, dù
  // trình biên dịch có gộp chuỗi.
  const close = String.fromCharCode(60) + '/script>';
  const storageShim =
    '<script>(function(){function mem(){var d=Object.create(null);return{' +
    'get length(){return Object.keys(d).length},' +
    'key:function(i){var k=Object.keys(d);return i>=0&&i<k.length?k[i]:null},' +
    'getItem:function(k){k=String(k);return k in d?d[k]:null},' +
    'setItem:function(k,v){d[String(k)]=String(v)},' +
    'removeItem:function(k){delete d[String(k)]},' +
    'clear:function(){d=Object.create(null)}}}' +
    "['localStorage','sessionStorage'].forEach(function(n){" +
    'try{if(window[n])return}catch(e){}' +
    'try{Object.defineProperty(window,n,{value:mem(),configurable:true})}catch(e){}' +
    '})})()' +
    close;

  // Shim phải chạy trước mọi script của trang, nhưng đứng sau <!doctype> (đứng trước thì trang
  // rơi vào quirks mode, lệch bố cục in A4).
  const withShim = (html: string): string => {
    const doctype = /^(\uFEFF?\s*<!doctype[^>]*>)/i.exec(html);
    return doctype ? doctype[1] + storageShim + html.slice(doctype[1].length) : storageShim + html;
  };

  const render = (html: string, title: string): void => {
    // Cờ sandbox đặt ngay dòng dưới (setAttribute), trước khi gắn vào DOM.
    const tag = 'iframe';
    const next = doc.createElement(tag) as HTMLIFrameElement;
    next.setAttribute('sandbox', 'allow-scripts allow-popups allow-modals allow-forms');
    next.setAttribute('allow', 'fullscreen');
    next.setAttribute('referrerpolicy', 'no-referrer');
    next.title = title;
    next.srcdoc = withShim(html);
    if (frame) frame.replaceWith(next);
    else doc.body.appendChild(next);
    frame = next;
  };

  win.addEventListener('message', (event: MessageEvent) => {
    if (win.parent === win || event.source !== win.parent) return;
    if (!allowed(event.origin)) return;
    const data = event.data as Record<string, unknown> | null;
    if (!data || typeof data !== 'object' || data.channel !== channel || data.v !== 1) return;
    if (typeof data.nonce !== 'string' || !/^[0-9a-f]{32}$/.test(data.nonce)) return;

    if (data.type === 'init') {
      if (parentOrigin === null) {
        parentOrigin = event.origin;
        nonce = data.nonce;
      }
      if (event.origin !== parentOrigin || data.nonce !== nonce) return;
      send({ type: 'ready' });
      return;
    }
    if (event.origin !== parentOrigin || data.nonce !== nonce) return;
    if (data.type === 'render') {
      if (typeof data.html !== 'string') {
        send({ type: 'error', code: 'bad_message' });
        return;
      }
      if (data.html.length > config.maxChars) {
        send({ type: 'error', code: 'too_large' });
        return;
      }
      render(data.html, typeof data.title === 'string' ? data.title.slice(0, 300) : '');
      send({ type: 'rendered' });
    }
  });
}

/** Chuỗi JSON an toàn để đặt trong <script>: không thể đóng thẻ hay mở chú thích HTML. */
function scriptJson(value: unknown): string {
  return JSON.stringify(value)
    .replace(/</g, '\\u003c')
    .replace(/>/g, '\\u003e')
    .replace(/\u2028/g, '\\u2028')
    .replace(/\u2029/g, '\\u2029');
}

export function loaderHtml(config: LoaderConfig): string {
  return `<!doctype html>
<html lang="vi">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="referrer" content="no-referrer">
<meta name="robots" content="noindex">
<title>StudyVault sandbox</title>
<style>html,body{margin:0;height:100%;background:#fff}iframe{display:block;border:0;width:100%;height:100%}</style>
</head>
<body>
<script>(${installLoader.toString()})(window, ${scriptJson(config)});</script>
</body>
</html>
`;
}

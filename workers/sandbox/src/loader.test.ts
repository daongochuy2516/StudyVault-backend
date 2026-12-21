import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installLoader, loaderHtml, type LoaderConfig } from './loader';

/*
  Kiểm giao thức phía loader trong jsdom: dựng một "cửa sổ" giả có parent riêng, gửi
  MessageEvent với source/origin tuỳ ý.
*/

const APP = 'https://studyvault.daongochuy.qzz.io';
const NONCE = 'a'.repeat(32);
const OTHER_NONCE = 'b'.repeat(32);
const config: LoaderConfig = {
  allowedOrigins: [APP, 'http://localhost:5173'],
  previewPattern: '^https:\\/\\/deploy-preview-\\d+--studyvault-441\\.netlify\\.app$',
  maxChars: 1000,
};

type PostMessage = ReturnType<typeof vi.fn<(message: unknown, targetOrigin: string) => void>>;

interface FakeWin {
  win: Window;
  parent: { postMessage: PostMessage };
  dispatch: (data: unknown, opts?: { origin?: string; source?: unknown }) => void;
}

function setup(): FakeWin {
  const target = new EventTarget();
  const parent = { postMessage: vi.fn<(message: unknown, targetOrigin: string) => void>() };
  const win = {
    document,
    parent,
    addEventListener: target.addEventListener.bind(target),
  } as unknown as Window;
  installLoader(win, config);
  return {
    win,
    parent,
    dispatch: (data, opts = {}) => {
      const event = new MessageEvent('message', { data, origin: opts.origin ?? APP });
      Object.defineProperty(event, 'source', { value: 'source' in opts ? opts.source : parent });
      target.dispatchEvent(event);
    },
  };
}

const msg = (type: string, extra: Record<string, unknown> = {}, nonce = NONCE) => ({
  channel: 'studyvault-sandbox',
  v: 1,
  type,
  nonce,
  ...extra,
});

beforeEach(() => {
  document.body.innerHTML = '';
});
afterEach(() => {
  document.body.innerHTML = '';
});

describe('loader sandbox', () => {
  it('init từ app → ready gửi đúng origin (không phải *)', () => {
    const { parent, dispatch } = setup();
    dispatch(msg('init'));
    expect(parent.postMessage).toHaveBeenCalledWith(
      { channel: 'studyvault-sandbox', v: 1, nonce: NONCE, type: 'ready' },
      APP,
    );
  });

  it('render ghi HTML vào iframe con sandbox không allow-same-origin', () => {
    const { parent, dispatch } = setup();
    dispatch(msg('init'));
    dispatch(msg('render', { html: '<p>xin chào</p><script>1</script>', title: 'Đề 1' }));
    const frame = document.body.querySelector('iframe');
    expect(frame?.getAttribute('sandbox')).toBe(
      'allow-scripts allow-popups allow-modals allow-forms',
    );
    expect(frame?.srcdoc.endsWith('<p>xin chào</p><script>1</script>')).toBe(true);
    expect(frame?.title).toBe('Đề 1');
    expect(parent.postMessage).toHaveBeenLastCalledWith(
      expect.objectContaining({ type: 'rendered' }),
      APP,
    );
    // Gửi lại thì thay iframe, không chồng thêm.
    dispatch(msg('render', { html: '<p>2</p>', title: '' }));
    expect(document.body.querySelectorAll('iframe')).toHaveLength(1);
    expect(document.body.querySelector('iframe')?.srcdoc.endsWith('<p>2</p>')).toBe(true);
  });

  describe('shim localStorage / sessionStorage', () => {
    const SHIM = /^<script>(\(function\(\)\{[\s\S]*?\}\)\(\))<\/script>/;

    function rendered(html: string): string {
      document.body.innerHTML = '';
      const { dispatch } = setup();
      dispatch(msg('init'));
      dispatch(msg('render', { html, title: '' }));
      return document.body.querySelector('iframe')?.srcdoc ?? '';
    }

    it('chèn trước mọi script của trang nhưng sau <!doctype> (giữ standards mode)', () => {
      const out = rendered('<!DOCTYPE html>\n<html><head><script>localStorage.x</script>');
      expect(out.startsWith('<!DOCTYPE html><script>(function(){')).toBe(true);
      expect(out.endsWith('\n<html><head><script>localStorage.x</script>')).toBe(true);
      expect(rendered('<p>a</p>')).toMatch(SHIM);
    });

    function runShim(win: object): void {
      const code = SHIM.exec(rendered('<p>a</p>'))?.[1];
      if (!code) throw new Error('no shim');
      // Chạy đúng mã sẽ chạy trong iframe, với `window` giả.
      new Function('window', code)(win);
    }

    it('origin mờ (đọc storage ném SecurityError): thay bằng kho trong bộ nhớ', () => {
      const win: Record<string, unknown> = {};
      for (const name of ['localStorage', 'sessionStorage']) {
        Object.defineProperty(win, name, {
          configurable: true,
          get() {
            throw new DOMException('denied', 'SecurityError');
          },
        });
      }
      runShim(win);
      const ls = win.localStorage as Storage;
      expect(ls.getItem('k')).toBeNull();
      ls.setItem('k', 1 as unknown as string);
      expect(ls.getItem('k')).toBe('1');
      expect(ls.length).toBe(1);
      expect(ls.key(0)).toBe('k');
      ls.removeItem('k');
      expect(ls.length).toBe(0);
      (win.sessionStorage as Storage).setItem('a', 'b');
      (win.sessionStorage as Storage).clear();
      expect((win.sessionStorage as Storage).getItem('a')).toBeNull();
    });

    it('storage dùng được thì giữ nguyên', () => {
      const real = { getItem: () => 'x' };
      const win = { localStorage: real, sessionStorage: real };
      runShim(win);
      expect(win.localStorage).toBe(real);
    });
  });

  it('origin lạ bị bỏ qua', () => {
    const { parent, dispatch } = setup();
    for (const origin of [
      'https://evil.example',
      'null',
      'https://studyvault.daongochuy.qzz.io.evil.example',
    ]) {
      dispatch(msg('init'), { origin });
    }
    expect(parent.postMessage).not.toHaveBeenCalled();
  });

  it('Deploy Preview được nhận theo mẫu', () => {
    const { parent, dispatch } = setup();
    const origin = 'https://deploy-preview-7--studyvault-441.netlify.app';
    dispatch(msg('init'), { origin });
    expect(parent.postMessage).toHaveBeenCalledWith(
      expect.objectContaining({ type: 'ready' }),
      origin,
    );
  });

  it('tin không đến từ window.parent (vd. trang con) bị bỏ qua', () => {
    const { parent, dispatch } = setup();
    dispatch(msg('init'), { source: {} });
    dispatch(msg('init'), { source: null });
    expect(parent.postMessage).not.toHaveBeenCalled();
  });

  it('render trước init, sai nonce, sai kênh / phiên bản đều bị bỏ qua', () => {
    const { parent, dispatch } = setup();
    dispatch(msg('render', { html: '<p>x</p>' }));
    dispatch(msg('init'));
    parent.postMessage.mockClear();
    dispatch(msg('render', { html: '<p>x</p>' }, OTHER_NONCE));
    dispatch({ ...msg('render', { html: '<p>x</p>' }), channel: 'other' });
    dispatch({ ...msg('render', { html: '<p>x</p>' }), v: 2 });
    dispatch(msg('render', { html: '<p>x</p>' }, 'not-hex'));
    dispatch('chuỗi');
    dispatch(null);
    expect(parent.postMessage).not.toHaveBeenCalled();
    expect(document.body.querySelector('iframe')).toBeNull();
  });

  it('init lần hai với nonce khác hoặc origin khác không chiếm được kênh', () => {
    const { parent, dispatch } = setup();
    dispatch(msg('init'));
    parent.postMessage.mockClear();
    dispatch(msg('init', {}, OTHER_NONCE));
    dispatch(msg('init'), { origin: 'http://localhost:5173' });
    expect(parent.postMessage).not.toHaveBeenCalled();
    dispatch(msg('render', { html: '<p>x</p>' }, OTHER_NONCE));
    expect(document.body.querySelector('iframe')).toBeNull();
  });

  it('HTML quá lớn hoặc sai kiểu → error', () => {
    const { parent, dispatch } = setup();
    dispatch(msg('init'));
    dispatch(msg('render', { html: 'x'.repeat(1001) }));
    expect(parent.postMessage).toHaveBeenLastCalledWith(
      expect.objectContaining({ type: 'error', code: 'too_large' }),
      APP,
    );
    dispatch(msg('render', { html: 42 }));
    expect(parent.postMessage).toHaveBeenLastCalledWith(
      expect.objectContaining({ type: 'error', code: 'bad_message' }),
      APP,
    );
    expect(document.body.querySelector('iframe')).toBeNull();
  });

  it('mở /loader trực tiếp (không có cha) thì không làm gì', () => {
    const target = new EventTarget();
    const win = {
      document,
      addEventListener: target.addEventListener.bind(target),
    } as unknown as Window & { parent: unknown };
    (win as { parent: unknown }).parent = win;
    installLoader(win, config);
    const event = new MessageEvent('message', { data: msg('init'), origin: APP });
    Object.defineProperty(event, 'source', { value: win });
    target.dispatchEvent(event);
    expect(document.body.querySelector('iframe')).toBeNull();
  });

  it('loaderHtml: cấu hình có </script> không phá được thẻ script', () => {
    const html = loaderHtml({ ...config, allowedOrigins: ['</script><script>alert(1)</script>'] });
    expect(html.match(/<\/script>/g)).toHaveLength(1);
  });

  it('loaderHtml: mã shim nhúng trong trang không chứa "</script" theo nghĩa đen', () => {
    expect(loaderHtml(config).match(/<\/script/gi)).toHaveLength(1);
  });
});

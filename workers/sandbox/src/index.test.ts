// @vitest-environment node
import { describe, expect, it } from 'vitest';
import worker, { handle, loaderCsp, parseOrigins, previewAncestor, type Env } from './index';

const env: Env = {
  ALLOWED_PARENT_ORIGINS:
    'https://studyvault.daongochuy.qzz.io, https://studyvault-441.netlify.app,http://localhost:5173,not a url',
};

function req(path: string, init: RequestInit = {}) {
  return new Request(`https://stvsandbox.daongochuy.qzz.io${path}`, init);
}

function directives(csp: string): Map<string, string> {
  return new Map(
    csp.split(';').map((d) => {
      const [name = '', ...rest] = d.trim().split(/\s+/);
      return [name, rest.join(' ')] as const;
    }),
  );
}

describe('worker stvsandbox', () => {
  it('GET /loader trả trang HTML với CSP riêng', async () => {
    const res = handle(req('/loader'), env);
    expect(res.status).toBe(200);
    expect(res.headers.get('content-type')).toBe('text/html; charset=utf-8');
    expect(res.headers.get('x-content-type-options')).toBe('nosniff');
    expect(res.headers.get('referrer-policy')).toBe('no-referrer');
    expect(res.headers.get('x-frame-options')).toBeNull();
    const csp = directives(res.headers.get('content-security-policy') ?? '');
    expect(csp.get('default-src')).toBe("'none'");
    expect(csp.get('connect-src')).toBe("'none'");
    expect(csp.get('form-action')).toBe("'none'");
    expect(csp.get('base-uri')).toBe("'none'");
    expect(csp.get('script-src')).toContain("'unsafe-inline'");
    expect(csp.get('sandbox')).toBe('allow-scripts allow-popups allow-modals allow-forms');
    expect(csp.get('sandbox')).not.toContain('allow-same-origin');
    expect(csp.get('frame-ancestors')).toBe(
      'https://studyvault.daongochuy.qzz.io https://studyvault-441.netlify.app http://localhost:5173',
    );
    const body = await res.text();
    expect(body).toContain('<script>');
    expect(body).toContain('"allowedOrigins":["https://studyvault.daongochuy.qzz.io"');
  });

  it('script nhúng trong trang là JS hợp lệ và không thể đóng thẻ script sớm', async () => {
    const body = await handle(req('/loader'), env).text();
    const scripts = body.match(/<script>([\s\S]*?)<\/script>/g) ?? [];
    expect(scripts).toHaveLength(1);
    const code = (scripts[0] ?? '').replace(/^<script>|<\/script>$/g, '');
    expect(() => new Function('window', code)).not.toThrow();
  });

  it('Deploy Preview được thêm vào frame-ancestors theo Referer, origin lạ thì không', () => {
    const preview = handle(
      req('/loader', {
        headers: { referer: 'https://deploy-preview-42--studyvault-441.netlify.app/' },
      }),
      env,
    );
    expect(preview.headers.get('content-security-policy')).toContain(
      'https://deploy-preview-42--studyvault-441.netlify.app;',
    );
    for (const referer of [
      'https://evil.netlify.app/',
      'https://deploy-preview-42--studyvault-441.netlify.app.evil.example/',
      'https://deploy-preview-x--studyvault-441.netlify.app/',
      'not a url',
    ]) {
      const res = handle(req('/loader', { headers: { referer } }), env);
      expect(res.headers.get('content-security-policy')).not.toContain('evil');
      expect(res.headers.get('content-security-policy')).not.toContain('deploy-preview');
    }
  });

  it('HEAD không có thân; phương thức khác 405; đường dẫn khác 404', async () => {
    const head = handle(req('/loader', { method: 'HEAD' }), env);
    expect(head.status).toBe(200);
    expect(await head.text()).toBe('');
    expect(handle(req('/loader', { method: 'POST', body: 'x' }), env).status).toBe(405);
    expect(handle(req('/'), env).status).toBe(404);
    expect(handle(req('/loader/../x'), env).status).toBe(404);
    expect(handle(req('/loader.js'), env).status).toBe(404);
  });

  it('export default dùng được như Worker', async () => {
    const res = await worker.fetch(req('/loader'), env);
    expect(res.status).toBe(200);
  });

  it('parseOrigins bỏ giá trị không phải origin', () => {
    expect(
      parseOrigins('https://a.vn, http://localhost:4173 ,javascript:x,https://b.vn/path'),
    ).toEqual(['https://a.vn', 'http://localhost:4173']);
  });

  it('không có origin nào thì frame-ancestors là none', () => {
    expect(loaderCsp([])).toContain("frame-ancestors 'none'");
    expect(previewAncestor(req('/loader'))).toBeNull();
  });
});

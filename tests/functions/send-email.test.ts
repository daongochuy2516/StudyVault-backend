// @vitest-environment node
// Edge Function send-email (D-72) chạy thật trong Vitest: ký như GoTrue, chỉ giả `Deno` và fetch tới
// Resend. Trọng tâm: chữ ký sai thì không gửi gì, từng loại thư đúng người nhận và đúng link.
import { createHmac } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { beforeAll, beforeEach, describe, expect, it, vi } from 'vitest';
import { queryEscape, render } from '../../supabase/functions/send-email/render.ts';

type Row = Record<string, unknown>;
interface Sent {
  headers: Record<string, string>;
  body: { from: string; to: string; subject: string; html: string };
}

const KEY = Buffer.from('khoa-chi-dung-trong-test-0123456');
const SECRET = `v1,whsec_${KEY.toString('base64')}`;
const SITE = 'https://site.test';
const HASH = 'a'.repeat(56);
const OLD_HASH = 'b'.repeat(56);

let handler: (req: Request) => Promise<Response>;
let env: Record<string, string>;
let sent: Sent[];
let resend: (init: RequestInit) => Promise<Response>;
let logs: string;

const ok = async () => Response.json({ id: 'x' });

beforeAll(async () => {
  vi.stubGlobal('Deno', {
    env: { get: (k: string) => env[k] },
    serve: (h: typeof handler) => {
      handler = h;
    },
  });
  vi.stubGlobal('fetch', async (url: string, init: RequestInit) => {
    expect(url).toBe('https://api.resend.com/emails');
    sent.push({
      headers: init.headers as Record<string, string>,
      body: JSON.parse(init.body as string),
    });
    return resend(init);
  });
  for (const level of ['log', 'error'] as const)
    vi.spyOn(console, level).mockImplementation((...args) => {
      logs += args.join(' ') + '\n';
    });
  await import(/* @vite-ignore */ '../../supabase/functions/send-email/index.ts');
});

beforeEach(() => {
  env = {
    MAIL_HOST: 'smtp.resend.com',
    MAIL_API_KEY: 're_test',
    MAIL_FROM: 'noreply@site.test',
    MAIL_FROM_NAME: 'StudyVault',
    MAIL_SITE_URL: SITE,
    MAIL_HOOK_SECRET: SECRET,
  };
  sent = [];
  resend = ok;
  logs = '';
});

const payload = (type: string, data: Row = {}, user: Row = {}) => ({
  metadata: { name: 'send-email' },
  user: { id: 'u1', email: 'an+1@test.local', user_metadata: {}, ...user },
  email_data: {
    token: '123456',
    token_hash: HASH,
    redirect_to: `${SITE}/s/toan?a=1&b=2`,
    email_action_type: type,
    // GoTrue thật đặt URL của API ở đây, không phải trang web.
    site_url: 'https://api.test/auth/v1',
    token_new: '',
    token_hash_new: '',
    ...data,
  },
});

function sign(body: string, ts = Math.floor(Date.now() / 1000), key = KEY, id = 'msg-1') {
  const mac = createHmac('sha256', key).update(`${id}.${ts}.${body}`).digest('base64');
  return {
    'webhook-id': id,
    'webhook-timestamp': String(ts),
    'webhook-signature': `v1,${mac}`,
  };
}
const post = (body: string, headers: Record<string, string>) =>
  handler(new Request('http://fn/send-email', { method: 'POST', body, headers }));
const call = (p: unknown) => {
  const body = JSON.stringify(p);
  return post(body, sign(body));
};

/** Link trong nút, đã giải mã thực thể HTML như trình đọc thư. */
const decode = (s: string) =>
  s
    .replace(/&#(\d+);/g, (_, n) => String.fromCharCode(Number(n)))
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&amp;/g, '&');
function link(html: string): URL {
  const hrefs = [...html.matchAll(/href="([^"]*)"/g)].map((m) => decode(m[1]));
  expect(hrefs).toHaveLength(1);
  // Bản chép tay dưới nút phải giống hệt.
  expect(decode(html)).toContain(`>${hrefs[0]}</span`);
  return new URL(hrefs[0]);
}

describe('chữ ký', () => {
  const body = JSON.stringify(payload('recovery'));
  const now = () => Math.floor(Date.now() / 1000);

  it.each<[string, () => Record<string, string>]>([
    ['thiếu header', () => ({})],
    ['sai khoá', () => sign(body, now(), Buffer.from('khoa-khac-khoa-khac-khoa-khac-00'))],
    ['ký cho nội dung khác', () => sign(`${body} `)],
    ['quá cũ', () => sign(body, now() - 301)],
    ['ở tương lai', () => sign(body, now() + 301)],
    ['đổi webhook-id', () => ({ ...sign(body), 'webhook-id': 'msg-2' })],
    ['chữ ký rỗng', () => ({ ...sign(body), 'webhook-signature': 'v1,' })],
  ])('%s → 401, không gửi', async (_name, headers) => {
    const res = await post(body, headers());
    expect(res.status).toBe(401);
    expect(sent).toHaveLength(0);
  });

  it.each(['', 'v1,whsec_', 'khong-dung-dang'])('chưa đặt secret (%j) → 401', async (secret) => {
    env.MAIL_HOOK_SECRET = secret;
    const empty = sign(body, now(), Buffer.alloc(0));
    expect((await post(body, empty)).status).toBe(401);
    expect(sent).toHaveLength(0);
  });

  it('xoay khoá: hai secret cách nhau bằng "|", nhiều chữ ký nối bằng ", "', async () => {
    const other = Buffer.from('khoa-cu-khoa-cu-khoa-cu-khoa-cu-');
    env.MAIL_HOOK_SECRET = `v1,whsec_${other.toString('base64')}|${SECRET}`;
    const good = sign(body);
    const bad = sign(body, now(), Buffer.from('khoa-la-khoa-la-khoa-la-khoa-la-'));
    const joined = `${bad['webhook-signature']}, ${good['webhook-signature']}`;
    expect((await post(body, { ...good, 'webhook-signature': joined })).status).toBe(200);
  });

  it('GET → 405; body quá lớn → 413', async () => {
    expect((await handler(new Request('http://fn/send-email'))).status).toBe(405);
    expect((await post('x'.repeat(256 * 1024 + 1), {})).status).toBe(413);
  });
});

describe('đọc body', () => {
  it('stream không có content-length, quá giới hạn → 413 và dừng đọc sớm', async () => {
    let pulled = 0;
    const body = new ReadableStream({
      pull(c) {
        pulled++;
        if (pulled > 100) c.close();
        else c.enqueue(new Uint8Array(64 * 1024));
      },
    });
    const init = { method: 'POST', body, duplex: 'half' } as RequestInit;
    expect((await handler(new Request('http://fn/send-email', init))).status).toBe(413);
    expect(pulled).toBeLessThan(10);
  });

  it('ký tự nhiều byte bị cắt giữa hai mảnh vẫn đúng chữ ký', async () => {
    const text = JSON.stringify(
      payload('signup', {}, { user_metadata: { display_name: 'Đỗ Ngọc' } }),
    );
    const body = new ReadableStream({
      start(c) {
        for (const byte of new TextEncoder().encode(text)) c.enqueue(new Uint8Array([byte]));
        c.close();
      },
    });
    const init = { method: 'POST', body, headers: sign(text), duplex: 'half' } as RequestInit;
    expect((await handler(new Request('http://fn/send-email', init))).status).toBe(200);
    expect(sent[0].body.html).toContain('Đỗ Ngọc');
  });
});

describe('từng loại thư', () => {
  it.each([
    ['signup', 'Xác nhận email StudyVault', '/s/toan?a=1&b=2'],
    ['magiclink', 'Đăng nhập StudyVault', '/s/toan?a=1&b=2'],
    ['recovery', 'StudyVault: đặt mật khẩu', null],
    ['invite', 'Lời mời tham gia StudyVault', null],
  ])('%s', async (type, subject, next) => {
    const res = await call(payload(type));
    expect(res.status).toBe(200);
    expect(res.headers.get('content-type')).toBe('application/json');
    expect(sent).toHaveLength(1);
    expect(sent[0].headers.authorization).toBe('Bearer re_test');
    const { body } = sent[0];
    expect(body).toMatchObject({
      from: '"StudyVault" <noreply@site.test>',
      to: 'an+1@test.local',
      subject,
    });
    const url = link(body.html);
    expect(url.origin + url.pathname).toBe(`${SITE}/auth/confirm`);
    expect(Object.fromEntries(url.searchParams)).toEqual({
      token_hash: HASH,
      type,
      email: 'an+1@test.local',
      ...(next ? { next: SITE + next } : {}),
    });
    expect(body.html).not.toContain('{{');
    expect(body.html).not.toContain('api.test');
  });

  it('recovery của người được mời (sv_welcome) dùng lời mời', async () => {
    await call(payload('recovery'));
    await call(payload('recovery', {}, { user_metadata: { sv_welcome: true } }));
    expect(sent[0].body.html).toContain('vừa yêu cầu đặt lại mật khẩu');
    expect(sent[0].body.html).not.toContain('Bạn được mời');
    expect(sent[1].body.html).toContain('Bạn được mời tham gia StudyVault');
    expect(sent[1].body.html).not.toContain('đặt lại mật khẩu');
  });

  it('email_change: mỗi địa chỉ nhận đúng token của mình (tên trường của GoTrue bị ngược)', async () => {
    const res = await call(
      payload('email_change', { token_hash_new: OLD_HASH }, { new_email: 'moi@test.local' }),
    );
    expect(res.status).toBe(200);
    const byTo = Object.fromEntries(sent.map((s) => [s.body.to, link(s.body.html).searchParams]));
    expect(Object.keys(byTo).sort()).toEqual(['an+1@test.local', 'moi@test.local']);
    expect(byTo['moi@test.local'].get('token_hash')).toBe(HASH);
    expect(byTo['moi@test.local'].get('email')).toBe('moi@test.local');
    expect(byTo['an+1@test.local'].get('token_hash')).toBe(OLD_HASH);
    expect(byTo['an+1@test.local'].get('email')).toBe('an+1@test.local');
    expect(byTo['an+1@test.local'].get('type')).toBe('email_change');
    expect(sent[0].headers['idempotency-key']).not.toBe(sent[1].headers['idempotency-key']);
  });

  it('email_change không bật xác nhận hai đầu, hoặc tài khoản chưa có email: chỉ gửi email mới', async () => {
    await call(payload('email_change', {}, { new_email: 'moi@test.local' }));
    await call(payload('email_change', {}, { email: '', new_email: 'moi@test.local' }));
    expect(sent.map((s) => s.body.to)).toEqual(['moi@test.local', 'moi@test.local']);
    expect(sent[0].body.html).not.toContain('cả hai địa chỉ');
  });

  it('reauthentication: có mã, không có link', async () => {
    expect((await call(payload('reauthentication'))).status).toBe(200);
    expect(sent[0].body.html).toContain('123456');
    expect(sent[0].body.html).not.toContain('href=');
  });

  it('loại lạ, thiếu token hoặc email, JSON hỏng → 400, không gửi', async () => {
    const bad = [
      payload('password_changed_notification'),
      payload('constructor'),
      payload('recovery', { token_hash: '' }),
      payload('recovery', {}, { email: '' }),
      payload('email_change'),
      [],
      null,
    ];
    for (const p of bad) expect((await call(p)).status).toBe(400);
    expect((await post('{', sign('{'))).status).toBe(400);
    expect(sent).toHaveLength(0);
  });

  it('dữ liệu người dùng được escape', async () => {
    const evil = `<a href="https://xau.test">x</a>'&{{ .TokenHash }}`;
    await call(payload('signup', {}, { user_metadata: { display_name: evil } }));
    const { html } = sent[0].body;
    expect(html).toContain(
      '&lt;a href=&#34;https://xau.test&#34;&gt;x&lt;/a&gt;&#39;&amp;{{ .Token',
    );
    link(html); // vẫn chỉ có một href
  });

  it('tiêu đề khớp GOTRUE_MAILER_SUBJECTS_* của đường SMTP', async () => {
    const overlay = readFileSync('supabase/selfhost/docker-compose.studyvault.yml', 'utf8');
    for (const [type, name] of [
      ['signup', 'CONFIRMATION'],
      ['recovery', 'RECOVERY'],
      ['invite', 'INVITE'],
      ['magiclink', 'MAGIC_LINK'],
    ]) {
      await call(payload(type));
      expect(overlay).toContain(`GOTRUE_MAILER_SUBJECTS_${name}: '${sent.at(-1)!.body.subject}'`);
    }
  });
});

describe('Resend lỗi', () => {
  const fail = (status: number, name: string) => async () =>
    Response.json({ name, message: 'Không gửi được tới an+1@test.local' }, { status });

  it.each([
    [429, 'rate_limit_exceeded'],
    [500, 'application_error'],
    [503, 'service_unavailable'],
    [409, 'concurrent_idempotent_requests'],
  ])('%i %s: lỗi tạm thời → 503 + retry-after để GoTrue gọi lại', async (status, name) => {
    resend = fail(status, name);
    const res = await call(payload('recovery'));
    expect(res.status).toBe(503);
    expect(res.headers.get('retry-after')).toBeTruthy();
    expect(logs).toContain(name);
  });

  it.each([
    [401, 'validation_error'],
    [403, 'validation_error'],
    [422, 'missing_required_field'],
  ])('%i %s: lỗi cố định → 502, không thử lại', async (status, name) => {
    resend = fail(status, name);
    const res = await call(payload('recovery'));
    expect(res.status).toBe(502);
    expect(res.headers.get('retry-after')).toBeNull();
  });

  it('mất mạng → 503; lỗi tạm thời nhưng đã trễ → 502, không xin gọi lại', async () => {
    resend = async () => {
      throw new TypeError('fetch failed');
    };
    expect((await call(payload('recovery'))).status).toBe(503);

    const clock = vi.spyOn(performance, 'now').mockReturnValueOnce(0).mockReturnValue(2_000);
    const res = await call(payload('recovery'));
    clock.mockRestore();
    expect(res.status).toBe(502);
    expect(res.headers.get('retry-after')).toBeNull();
  });

  it('hết giờ → 504 trước giới hạn 5 giây của GoTrue', async () => {
    const real = AbortSignal.timeout.bind(AbortSignal);
    const timeout = vi.spyOn(AbortSignal, 'timeout').mockImplementation((ms) => {
      expect(ms).toBeLessThan(5_000);
      return real(20);
    });
    resend = (init) =>
      new Promise((_, reject) => {
        init.signal!.addEventListener('abort', () => reject(init.signal!.reason));
      });
    const res = await call(payload('recovery'));
    timeout.mockRestore();
    expect(res.status).toBe(504);
  });

  it('gọi lại cùng thư (webhook-id khác) giữ nguyên idempotency key; thư khác thì khác', async () => {
    const body = JSON.stringify(payload('recovery'));
    await post(body, sign(body, undefined, KEY, 'msg-1'));
    await post(body, sign(body, undefined, KEY, 'msg-2'));
    await call(payload('recovery', { token_hash: OLD_HASH }));
    const keys = sent.map((s) => s.headers['idempotency-key']);
    expect(keys[0]).toMatch(/^[0-9a-f]{64}$/);
    expect(keys[1]).toBe(keys[0]);
    expect(keys[2]).not.toBe(keys[0]);
  });

  it('email_change: một thư lỗi thì cả lần gọi lỗi', async () => {
    let n = 0;
    resend = () => (n++ ? fail(422, 'validation_error')() : ok());
    const p = payload(
      'email_change',
      { token_hash_new: OLD_HASH },
      { new_email: 'moi@test.local' },
    );
    expect((await call(p)).status).toBe(502);
  });

  it('chưa cấu hình Resend → 500', async () => {
    env.MAIL_API_KEY = '';
    expect((await call(payload('recovery'))).status).toBe(500);
    expect(sent).toHaveLength(0);
  });

  it('log không có email, token hay khoá', async () => {
    await call(payload('recovery'));
    resend = fail(403, 'validation_error');
    await call(payload('recovery'));
    await call(payload('recovery', { token_hash: '' }));
    expect(logs).toContain('recovery');
    for (const secret of ['test.local', HASH, '123456', 're_test', KEY.toString('base64')])
      expect(logs).not.toContain(secret);
  });
});

describe('render', () => {
  it('if / else lồng nhau, biến thiếu thành rỗng, object không in ra', () => {
    const t =
      '{{ if .A }}a{{ if .B }}b{{ else }}-{{ end }}{{ else }}{{ if .B }}B{{ end }}{{ end }}';
    expect(render(t, { A: 1, B: 1 })).toBe('ab');
    expect(render(t, { A: 1 })).toBe('a-');
    expect(render(t, { B: 1 })).toBe('B');
    expect(render('[{{ .X }}{{ .Data.y }}{{ .Data.constructor }}]', { Data: { y: {} } })).toBe(
      '[]',
    );
  });

  it('cú pháp chưa hỗ trợ hoặc thiếu end thì ném lỗi', () => {
    for (const t of [
      '{{ range .A }}',
      '{{ .A | html }}',
      '{{ if .A }}x',
      '{{ end }}',
      '{{ else }}',
    ])
      expect(() => render(t, {})).toThrow();
  });

  it('queryEscape như url.QueryEscape của Go', () => {
    expect(queryEscape("a b+c@d.vn/?&=#%~!*'()đ")).toBe(
      'a+b%2Bc%40d.vn%2F%3F%26%3D%23%25~%21%2A%27%28%29%C4%91',
    );
  });
});

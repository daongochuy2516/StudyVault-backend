// Edge Function restore (P6-35, D-67) chạy thật trong Vitest: thay _shared/http.ts, mail.ts, r2.ts bằng
// bản giả. Trọng tâm: ai không nằm trong STUDYVAULT_RESTORE_ADMINS thì không chạm được R2 / DB / thư.
import { beforeAll, beforeEach, describe, expect, it, vi } from 'vitest';

type Row = Record<string, unknown>;

const h = vi.hoisted(() => {
  class HttpError extends Error {
    constructor(
      public status: number,
      public code: string,
    ) {
      super(code);
    }
  }
  const state = {
    handler: null as unknown as (req: unknown) => Promise<{ status: number; body: Row }>,
    isAdmin: true as unknown,
    user: null as Row | null,
    userStatus: 403,
    rpc: [] as Array<{ fn: string; args: Row }>,
    results: {} as Record<string, { data?: unknown; error?: Row | null }>,
    mails: [] as Array<{ to: string; subject: string; text: string; html: string }>,
    mailOk: true,
    mailConfigured: true,
    listed: 0,
    env: {} as Record<string, string>,
  };
  return { HttpError, state };
});

vi.mock('../../supabase/functions/_shared/http.ts', () => ({
  HttpError: h.HttpError,
  serve: (_n: string, handler: typeof h.state.handler) => {
    h.state.handler = handler;
  },
  readJson: async (req: { body: Row }) => req.body,
  json: (_req: unknown, body: Row, status = 200) => ({ status, body }),
  callerClient: () => ({ rpc: async () => ({ data: h.state.isAdmin, error: null }) }),
  serviceClient: () => ({
    auth: {
      getUser: async () =>
        h.state.user
          ? { data: { user: h.state.user }, error: null }
          : { data: { user: null }, error: { status: h.state.userStatus } },
    },
    rpc: async (fn: string, args: Row) => {
      h.state.rpc.push({ fn, args });
      return { data: null, error: null, ...h.state.results[fn] };
    },
  }),
}));
vi.mock('../../supabase/functions/_shared/mail.ts', () => ({
  mailConfigured: () => h.state.mailConfigured,
  sendMail: async (m: (typeof h.state.mails)[number]) => {
    h.state.mails.push(m);
    return h.state.mailOk;
  },
}));
const K1 = 'studyvault/backups/studyvault-20261222-154401.tar.enc';
const K2 = 'studyvault/backups/studyvault-20261223-051301.tar.enc';
vi.mock('../../supabase/functions/_shared/r2.ts', () => ({
  r2Client: () => ({
    fetch: async () => {
      h.state.listed++;
      const row = (k: string) => `<Contents><Key>${k}</Key><Size>1351712</Size></Contents>`;
      return new Response(
        `<R><IsTruncated>false</IsTruncated>${row(K1)}${row(K2)}${row('studyvault/backups/khac.txt')}</R>`,
      );
    },
  }),
}));

const call = (body: Row) =>
  h.state.handler({ body, headers: new Headers({ authorization: 'Bearer a.b.c' }) });
const rejected = (body: Row) =>
  call(body).then(
    () => {
      throw new Error('handler phải ném HttpError');
    },
    (e: unknown) => e as { status: number; code: string },
  );

beforeAll(async () => {
  vi.stubGlobal('Deno', { env: { get: (k: string) => h.state.env[k] } });
  await import(/* @vite-ignore */ '../../supabase/functions/restore/index.ts');
});

beforeEach(() => {
  Object.assign(h.state, {
    isAdmin: true,
    userStatus: 403,
    user: { id: 'u1', email: 'Boss@Test.local', email_confirmed_at: '2026-12-01T00:00:00Z' },
    rpc: [],
    results: { restore_code_create: { data: { id: 7, expires_at: 'x' } } },
    mails: [],
    mailOk: true,
    mailConfigured: true,
    listed: 0,
    env: {
      STUDYVAULT_RESTORE_ADMINS: 'x@test.local, boss@test.local',
      SUPABASE_SERVICE_ROLE_KEY: 'service-key',
      R2_ACCESS_KEY_ID: 'k',
      R2_SECRET_ACCESS_KEY: 's',
      R2_ENDPOINT: 'https://r2.test',
      R2_BUCKET: 'bucket',
    },
  });
});

const ACTIONS: Row[] = [
  { action: 'list' },
  { action: 'send-code', key: K2 },
  { action: 'confirm', id: 7, code: '123456' },
];

describe('restore: ai được dùng', () => {
  async function blocked(code: string) {
    for (const a of ACTIONS) expect(await rejected(a)).toMatchObject({ code });
    expect([h.state.listed, h.state.rpc.length, h.state.mails.length]).toEqual([0, 0, 0]);
  }
  it('không phải admin', async () => {
    h.state.isAdmin = false;
    await blocked('forbidden');
  });
  it('phiên đã bị thu hồi', async () => {
    h.state.user = null;
    await blocked('unauthorized');
  });
  it('GoTrue đang khởi động lại: không báo nhầm là hết phiên', async () => {
    h.state.user = null;
    h.state.userStatus = 502;
    await blocked('unavailable');
  });
  it('admin không có trong danh sách', async () => {
    h.state.user!.email = 'other@test.local';
    await blocked('restore_not_trusted');
    expect((await call({ action: 'status' })).body).toEqual({
      configured: true,
      trusted: false,
      requests: [],
    });
  });
  it('email trong danh sách nhưng chưa xác nhận', async () => {
    h.state.user!.email_confirmed_at = null;
    await blocked('restore_not_trusted');
  });
  it('danh sách trống hoặc chưa có dịch vụ thư: tắt', async () => {
    h.state.env.STUDYVAULT_RESTORE_ADMINS = ' , ';
    await blocked('restore_not_configured');
    h.state.env.STUDYVAULT_RESTORE_ADMINS = 'boss@test.local';
    h.state.mailConfigured = false;
    await blocked('restore_not_configured');
  });
});

describe('restore: luồng OTP', () => {
  it('status che email; list mới nhất trước, bỏ tên lạ', async () => {
    h.state.results.restore_list = { data: [{ id: 1, admin_email: 'boss@test.local' }] };
    expect((await call({ action: 'status' })).body).toEqual({
      configured: true,
      trusted: true,
      email: 'b***@test.local',
      requests: [{ id: 1, admin_email: 'b***@test.local' }],
    });
    const { body } = await call({ action: 'list' });
    expect((body.backups as Row[]).map((b) => b.key)).toEqual([K2, K1]);
  });

  it('send-code: mã chỉ nằm trong thư gửi tới email tin cậy, DB nhận HMAC; confirm khớp HMAC', async () => {
    const r = await call({ action: 'send-code', key: K2 });
    expect(r.body).toEqual({ id: 7, expires_at: 'x' });
    const mail = h.state.mails[0];
    expect(mail.to).toBe('boss@test.local');
    const code = /Mã xác nhận: (\d{6})\n/.exec(mail.text)![1];
    expect(mail.html).toContain(code);
    expect(mail.subject).not.toContain(code);
    const args = h.state.rpc[0].args;
    expect(args).toMatchObject({ p_user: 'u1', p_object_key: K2, p_size_bytes: 1351712 });
    expect(args.p_code_hash).toMatch(/^[0-9a-f]{64}$/);
    expect(JSON.stringify([r.body, args])).not.toContain(code);

    h.state.results.restore_code_confirm = { data: { ok: true } };
    expect((await call({ action: 'confirm', id: 7, code })).body).toEqual({ ok: true });
    expect(h.state.rpc[1].args.p_code_hash).toBe(args.p_code_hash);
  });

  it('bản không có trên R2 hoặc tên lạ: không gửi thư', async () => {
    expect(
      await rejected({ action: 'send-code', key: K2.replace('051301', '000000') }),
    ).toMatchObject({ status: 404 });
    expect(await rejected({ action: 'send-code', key: 'ugc-backups/x' })).toMatchObject({
      status: 400,
    });
    expect(h.state.mails).toHaveLength(0);
  });

  it('gửi thư hỏng: huỷ mã', async () => {
    h.state.mailOk = false;
    expect(await rejected({ action: 'send-code', key: K2 })).toMatchObject({
      code: 'email_failed',
    });
    expect(h.state.rpc.at(-1)).toEqual({ fn: 'restore_code_cancel', args: { p_id: 7 } });
  });

  it('gửi dồn dập: 429 kèm số giây, không gửi thư', async () => {
    h.state.results.restore_code_create = { error: { message: 'rate_limited', details: '42' } };
    expect(await call({ action: 'send-code', key: K2 })).toEqual({
      status: 429,
      body: { error: 'rate_limited', detail: '42' },
    });
    expect(h.state.mails).toHaveLength(0);
  });

  it('mã sai: 409 kèm số lần còn lại; sai dạng thì không hỏi DB; DB chưa có 029 → 503', async () => {
    h.state.results.restore_code_confirm = {
      data: { ok: false, error: 'code_wrong', attempts_left: 4 },
    };
    expect(await call({ action: 'confirm', id: 7, code: '000000' })).toEqual({
      status: 409,
      body: { error: 'code_wrong', detail: '4' },
    });
    h.state.rpc = [];
    expect(await rejected({ action: 'confirm', id: 7, code: '12' })).toMatchObject({ status: 400 });
    expect(h.state.rpc).toHaveLength(0);
    h.state.results.restore_list = { error: { code: 'PGRST202', message: '' } };
    expect(await rejected({ action: 'status' })).toMatchObject({ code: 'restore_not_ready' });
  });
});

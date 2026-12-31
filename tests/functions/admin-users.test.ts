// Edge Function admin-users (supabase/functions/admin-users/index.ts) chạy thật trong Vitest: thay
// _shared/http.ts bằng bản giả (bắt handler, client Supabase giả) và Deno.env. Kiểm các luật P6-06
// (D-48) mà e2e trên stack thật cũng kiểm, nhưng chạy được cả khi không có Supabase local.
import { beforeAll, beforeEach, describe, expect, it, vi } from 'vitest';

type Row = Record<string, unknown>;
type Handler = (req: FakeRequest) => Promise<{ status: number; body: Row }>;
interface FakeRequest {
  body: Row;
  origin?: string;
  headers?: Headers;
}

const h = vi.hoisted(() => {
  class HttpError extends Error {
    status: number;
    code: string;
    constructor(status: number, code: string) {
      super(code);
      this.status = status;
      this.code = code;
    }
  }
  const state = {
    handler: null as unknown as (req: unknown) => Promise<unknown>,
    users: [] as Array<Record<string, unknown>>,
    tables: {} as Record<string, Record<string, unknown> | null>,
    isAdmin: true,
    listUsersError: null as { message: string } | null,
    r2: [] as string[],
    r2Down: false,
    linkProperties: {} as Record<string, unknown>,
    calls: {
      resetPasswordForEmail: [] as unknown[][],
      generateLink: [] as unknown[],
      createUser: [] as unknown[],
      updateUserById: [] as unknown[][],
      serviceHeaders: [] as unknown[],
      rpc: [] as unknown[][],
      deleteUser: [] as unknown[],
    },
  };
  const svc = {
    auth: {
      resetPasswordForEmail: async (...args: unknown[]) => {
        state.calls.resetPasswordForEmail.push(args);
        return { error: null };
      },
      admin: {
        listUsers: async () => ({ data: { users: state.users }, error: state.listUsersError }),
        createUser: async (attrs: unknown) => {
          state.calls.createUser.push(attrs);
          return { data: { user: { id: 'new-user' } }, error: null };
        },
        deleteUser: async (uid: unknown) => {
          state.calls.deleteUser.push(uid);
          return { error: null };
        },
        getUserById: async (uid: unknown) => {
          const user = state.users.find((u) => u.id === uid);
          return user
            ? { data: { user }, error: null }
            : { data: { user: null }, error: { status: 404, message: 'User not found' } };
        },
        updateUserById: async (...args: unknown[]) => {
          state.calls.updateUserById.push(args);
          return { error: null };
        },
        generateLink: async (opts: unknown) => {
          state.calls.generateLink.push(opts);
          return { data: { properties: state.linkProperties }, error: null };
        },
      },
    },
    rpc: async (...args: unknown[]) => {
      state.calls.rpc.push(args);
      return { data: 0, error: null };
    },
    from: (table: string) => {
      const query = {
        select: () => query,
        eq: () => query,
        maybeSingle: async () => ({ data: state.tables[table] ?? null, error: null }),
        upsert: async () => ({ error: null }),
      };
      return query;
    },
  };
  return { HttpError, state, svc };
});

const LISTED = vi.hoisted(() => ['http://localhost:5173', 'http://localhost:4173']);

vi.mock('../../supabase/functions/_shared/http.ts', () => ({
  HttpError: h.HttpError,
  serve: (_name: string, handler: (req: unknown) => Promise<unknown>) => {
    h.state.handler = handler;
  },
  readJson: async (req: FakeRequest) => req.body,
  json: (_req: unknown, body: Row, status = 200) => ({ status, body }),
  // Như bản thật: CORS nhận cả Deploy Preview; listedOrigin chỉ nhận đúng danh sách.
  corsHeaders: (req: FakeRequest): Record<string, string> =>
    req.origin &&
    (LISTED.includes(req.origin) ||
      /^https:\/\/deploy-preview-\d+--studyvault-441\.netlify\.app$/.test(req.origin))
      ? { 'access-control-allow-origin': req.origin }
      : {},
  listedOrigin: (req: FakeRequest): string | undefined =>
    req.origin && LISTED.includes(req.origin) ? req.origin : undefined,
  callerClient: () => ({ rpc: async () => ({ data: h.state.isAdmin, error: null }) }),
  serviceClient: (headers?: unknown) => {
    h.state.calls.serviceHeaders.push(headers);
    return h.svc;
  },
}));

vi.mock('../../supabase/functions/_shared/r2.ts', () => ({
  r2Client: () => ({
    fetch: async (url: string, init: { method: string; signal?: AbortSignal }) => {
      // Có hạn giờ: R2 treo không được giữ lệnh xoá tài khoản.
      if (!init.signal) throw new Error('thiếu signal');
      if (h.state.r2Down) throw new Error('R2 không trả lời');
      h.state.r2.push(`${init.method} ${url}`);
      return new Response(null, { status: 204 });
    },
  }),
}));

const FUNCTION_PATH = '../../supabase/functions/admin-users/index.ts';
const SITE = 'https://site.example';
let call: Handler;
let fn: { appConfirmLink: (base: string, properties: unknown, to: string) => string };

beforeAll(async () => {
  vi.stubGlobal('Deno', {
    env: {
      get: (k: string) =>
        ({
          SMTP_CONFIGURED: 'true',
          STUDYVAULT_SITE_URL: SITE,
          R2_ENDPOINT: 'https://r2.test',
          R2_BUCKET: 'bucket',
          R2_PREFIX: 'studyvault/',
        })[k],
    },
  });
  fn = (await import(/* @vite-ignore */ FUNCTION_PATH)) as typeof fn;
  const handler = h.state.handler as unknown as Handler;
  call = (req) => handler({ headers: new Headers(), ...req });
});

beforeEach(() => {
  h.state.users = [];
  h.state.tables = {};
  h.state.isAdmin = true;
  h.state.listUsersError = null;
  h.state.r2 = [];
  h.state.r2Down = false;
  h.state.linkProperties = {
    action_link: 'https://api.test/auth/v1/verify?token=abc123def456&type=recovery',
    hashed_token: 'abc123def456',
    verification_type: 'recovery',
  };
  for (const list of Object.values(h.state.calls)) list.length = 0;
});

async function rejected(req: FakeRequest) {
  return call(req).then(
    () => {
      throw new Error('handler phải ném HttpError');
    },
    (e: unknown) => e as { status: number; code: string },
  );
}

describe('admin-users: liên kết /welcome trỏ về đâu', () => {
  const invite = {
    action: 'invite',
    email: 'moi@vidu.vn',
    display_name: 'Mới',
    role: 'member',
  };

  it('thư gửi thẳng cho người được mời: luôn về STUDYVAULT_SITE_URL, kể cả admin mời từ localhost', async () => {
    const r = await call({
      body: { ...invite, delivery: 'email' },
      origin: 'http://localhost:5173',
    });
    expect(r.body).toMatchObject({ id: 'new-user', delivery: 'email' });
    expect(h.state.calls.resetPasswordForEmail[0]).toEqual([
      'moi@vidu.vn',
      { redirectTo: `${SITE}/welcome` },
    ]);
  });

  it('liên kết tự gửi: theo origin của frontend đang gọi nếu được phép, không thì tên miền chính', async () => {
    const local = await call({
      body: { ...invite, delivery: 'link' },
      origin: 'http://localhost:5173',
    });
    expect(h.state.calls.generateLink[0]).toMatchObject({
      type: 'recovery',
      options: { redirectTo: 'http://localhost:5173/welcome' },
    });
    expect(local.body.link).toBe(
      'http://localhost:5173/auth/confirm?token_hash=abc123def456&type=recovery&email=moi%40vidu.vn',
    );
    const other = await call({
      body: { ...invite, delivery: 'link' },
      origin: 'https://evil.example',
    });
    expect(h.state.calls.generateLink[1]).toMatchObject({
      options: { redirectTo: `${SITE}/welcome` },
    });
    expect(other.body.link).toBe(
      `${SITE}/auth/confirm?token_hash=abc123def456&type=recovery&email=moi%40vidu.vn`,
    );
  });

  it('liên kết tự gửi từ Deploy Preview (CORS nhận) vẫn về tên miền chính: token không tới bản xem trước', async () => {
    const r = await call({
      body: { ...invite, delivery: 'link' },
      origin: 'https://deploy-preview-12--studyvault-441.netlify.app',
    });
    expect(h.state.calls.generateLink[0]).toMatchObject({
      options: { redirectTo: `${SITE}/welcome` },
    });
    expect(String(r.body.link).startsWith(`${SITE}/auth/confirm?`)).toBe(true);
  });
});

describe('admin-users: liên kết về /auth/confirm của app (10 §4b)', () => {
  it('dựng từ hashed_token + verification_type, không dùng action_link của GoTrue', async () => {
    h.state.users = [{ id: 'u1', email: 'moi@vidu.vn', last_sign_in_at: null, user_metadata: {} }];
    h.state.tables.profiles = { role: 'member' };
    const r = await call({
      body: { action: 'send-link', email: 'moi@vidu.vn', delivery: 'link' },
      origin: 'http://localhost:4173',
    });
    const link = new URL(String(r.body.link));
    expect(link.origin + link.pathname).toBe('http://localhost:4173/auth/confirm');
    expect(Object.fromEntries(link.searchParams)).toEqual({
      token_hash: 'abc123def456',
      type: 'recovery',
      email: 'moi@vidu.vn',
    });
    expect(String(r.body.link)).not.toContain('/auth/v1/verify');
  });

  it('thiếu hashed_token (GoTrue cũ / lỗi) → 500 internal, không lùi về action_link', async () => {
    h.state.linkProperties = { action_link: 'https://api.test/auth/v1/verify?token=t' };
    const e = await rejected({
      body: { action: 'invite', email: 'moi@vidu.vn', display_name: 'Mới', delivery: 'link' },
    });
    expect(e).toMatchObject({ status: 500, code: 'internal' });
  });

  it('appConfirmLink: mã hoá tham số, bỏ / thừa ở gốc, loại lạ thì về recovery, hash sai dạng thì ném', () => {
    expect(
      fn.appConfirmLink('https://a.example/', { hashed_token: 'pkce_ab-C_9' }, 'a+b@vidu.vn'),
    ).toBe(
      'https://a.example/auth/confirm?token_hash=pkce_ab-C_9&type=recovery&email=a%2Bb%40vidu.vn',
    );
    expect(
      fn.appConfirmLink(
        'https://a.example',
        { hashed_token: 'abcdef', verification_type: 'magiclink' },
        'x@y.vn',
      ),
    ).toBe('https://a.example/auth/confirm?token_hash=abcdef&type=magiclink&email=x%40y.vn');
    expect(
      fn.appConfirmLink(
        'https://a.example',
        { hashed_token: 'abcdef', verification_type: 'sms' },
        'x@y.vn',
      ),
    ).toContain('type=recovery');
    for (const bad of [undefined, null, {}, { hashed_token: 'a&b=c' }, { hashed_token: 'abc' }]) {
      expect(() => fn.appConfirmLink('https://a.example', bad, 'x@y.vn')).toThrow('internal');
    }
  });
});

describe('admin-users: invite vào không gian', () => {
  it('không gian đang trong thùng rác (deleted_at) coi như không có, chưa tạo tài khoản', async () => {
    const spaceId = '00000000-0000-4000-8000-000000000001';
    h.state.tables.spaces = { id: spaceId, deleted_at: '2026-12-20T00:00:00Z' };
    const e = await rejected({
      body: {
        action: 'invite',
        email: 'moi@vidu.vn',
        display_name: 'Mới',
        role: 'member',
        space_id: spaceId,
        delivery: 'link',
      },
    });
    expect(e).toMatchObject({ status: 404, code: 'not_found' });
    expect(h.state.calls.createUser).toHaveLength(0);
  });

  it('không gian bình thường (chưa có cột deleted_at, trước 015) vẫn mời được', async () => {
    const spaceId = '00000000-0000-4000-8000-000000000002';
    h.state.tables.spaces = { id: spaceId };
    const r = await call({
      body: {
        action: 'invite',
        email: 'moi@vidu.vn',
        display_name: 'Mới',
        role: 'member',
        space_id: spaceId,
        delivery: 'link',
      },
    });
    expect(r.body).toMatchObject({ id: 'new-user', delivery: 'link' });
  });
});

describe('admin-users: send-link chỉ cho người còn chờ kích hoạt', () => {
  const sendLink = (email: string) => ({
    body: { action: 'send-link', email, delivery: 'link' },
  });

  it('được mời, chưa đặt mật khẩu (sv_welcome) → trả liên kết', async () => {
    h.state.users = [
      {
        id: 'u1',
        email: 'Moi@Vidu.vn',
        last_sign_in_at: '2026-12-20T00:00:00Z',
        user_metadata: { sv_welcome: true },
      },
    ];
    h.state.tables.profiles = { role: 'member' };
    const r = await call(sendLink('moi@vidu.vn'));
    expect(r.body).toMatchObject({ delivery: 'link' });
  });

  it('chưa đăng nhập lần nào → trả liên kết', async () => {
    h.state.users = [{ id: 'u1', email: 'moi@vidu.vn', last_sign_in_at: null, user_metadata: {} }];
    h.state.tables.profiles = { role: 'editor' };
    expect((await call(sendLink('moi@vidu.vn'))).body).toMatchObject({ delivery: 'link' });
  });

  it('tài khoản đang dùng → 409 not_pending, không tạo liên kết (admin không lặng lẽ vào được)', async () => {
    h.state.users = [
      { id: 'u1', email: 'cu@vidu.vn', last_sign_in_at: '2026-12-01T00:00:00Z', user_metadata: {} },
    ];
    h.state.tables.profiles = { role: 'member' };
    expect(await rejected(sendLink('cu@vidu.vn'))).toMatchObject({
      status: 409,
      code: 'not_pending',
    });
    expect(h.state.calls.generateLink).toHaveLength(0);
  });

  it('tài khoản admin → 409 not_pending dù chưa đăng nhập', async () => {
    h.state.users = [
      {
        id: 'a1',
        email: 'admin@vidu.vn',
        last_sign_in_at: null,
        user_metadata: { sv_welcome: true },
      },
    ];
    h.state.tables.profiles = { role: 'admin' };
    expect(await rejected(sendLink('admin@vidu.vn'))).toMatchObject({ code: 'not_pending' });
    expect(h.state.calls.generateLink).toHaveLength(0);
  });

  it('không có tài khoản → 404 user_not_found', async () => {
    expect(await rejected(sendLink('khong@vidu.vn'))).toMatchObject({
      status: 404,
      code: 'user_not_found',
    });
  });
});

describe('admin-users: reset-password', () => {
  it('admin đặt hộ mật khẩu thì xác nhận email luôn (D-70) và bỏ cờ sv_welcome (thôi bắt về /welcome)', async () => {
    const id = '00000000-0000-4000-8000-0000000000aa';
    h.state.users = [{ id, email_confirmed_at: '2026-12-01T00:00:00Z' }];
    await call({ body: { action: 'reset-password', id, password: 'matkhau-moi' } });
    // Email đã xác nhận từ trước: nhật ký chỉ có dòng đổi mật khẩu, không có mật khẩu (D-71).
    expect(h.state.calls.rpc).toEqual([
      ['audit_account_event', { p_user: id, p_event: 'password_reset' }],
    ]);
    expect(h.state.calls.updateUserById[0]).toEqual([
      id,
      { password: 'matkhau-moi', email_confirm: true, user_metadata: { sv_welcome: null } },
    ]);
  });
});

describe('admin-users: xác nhận email hộ (D-70)', () => {
  const id = '00000000-0000-4000-8000-0000000000aa';
  beforeEach(() => {
    h.state.users = [{ id, email_confirmed_at: null }];
  });

  it('confirm-email chỉ xác nhận email, không đụng mật khẩu', async () => {
    await call({ body: { action: 'confirm-email', id } });
    expect(h.state.calls.updateUserById).toEqual([[id, { email_confirm: true }]]);
    expect(h.state.calls.rpc).toEqual([
      ['audit_account_event', { p_user: id, p_event: 'confirm_email' }],
    ]);
  });

  it('đã xác nhận rồi: không gọi Auth lần nữa, không ghi nhật ký (D-71)', async () => {
    h.state.users = [{ id, email_confirmed_at: '2026-12-01T00:00:00Z' }];
    await expect(call({ body: { action: 'confirm-email', id } })).resolves.toMatchObject({
      body: { ok: true },
    });
    expect(h.state.calls.updateUserById).toEqual([]);
    expect(h.state.calls.rpc).toEqual([]);
  });

  it('đặt lại mật khẩu khi chưa xác nhận: ghi cả hai việc; tài khoản lạ → user_not_found', async () => {
    await call({ body: { action: 'reset-password', id, password: 'matkhau-moi' } });
    expect(h.state.calls.rpc).toEqual([
      ['audit_account_event', { p_user: id, p_event: 'password_reset' }],
      ['audit_account_event', { p_user: id, p_event: 'confirm_email' }],
    ]);
    h.state.users = [];
    await expect(call({ body: { action: 'confirm-email', id } })).rejects.toMatchObject({
      code: 'user_not_found',
    });
  });

  it('không phải admin hoặc id sai thì từ chối, không gọi Auth', async () => {
    await expect(call({ body: { action: 'confirm-email', id: 'x' } })).rejects.toMatchObject({
      code: 'invalid_id',
    });
    h.state.isAdmin = false;
    await expect(call({ body: { action: 'confirm-email', id } })).rejects.toMatchObject({
      code: 'forbidden',
    });
    expect(h.state.calls.updateUserById).toEqual([]);
  });
});

describe('admin-users: ghi đúng admin vào nhật ký (017_audit, D-43)', () => {
  const ADMIN = '11111111-2222-4333-8444-555555555555';
  const TARGET = '99999999-8888-4777-8666-555555555555';
  const b64url = (o: unknown) =>
    btoa(JSON.stringify(o)).replace(/=+$/, '').replace(/\+/g, '-').replace(/\//g, '_');
  const bearer = (claims: unknown) => ({
    authorization: `Bearer ${b64url({ alg: 'HS256' })}.${b64url(claims)}.sig`,
  });

  it('client service_role mang x-sv-actor = sub của admin đang gọi', async () => {
    h.state.tables.profiles = { role: 'member', disabled: false };
    await call({
      body: { action: 'delete', id: TARGET },
      headers: new Headers(bearer({ sub: ADMIN })),
    });
    expect(h.state.calls.serviceHeaders).toEqual([{ 'x-sv-actor': ADMIN }]);
    expect(h.state.calls.deleteUser).toEqual([TARGET]);
    expect(h.state.calls.rpc).toEqual([
      ['audit_attribute_account_delete', { p_actor: ADMIN, p_user: TARGET }],
    ]);
  });

  it('token không đọc được sub: không gửi header, không gắn nhật ký', async () => {
    h.state.tables.profiles = { role: 'member', disabled: false };
    await call({
      body: { action: 'delete', id: TARGET },
      headers: new Headers({ authorization: 'Bearer khong-phai-jwt' }),
    });
    expect(h.state.calls.serviceHeaders).toEqual([undefined]);
    expect(h.state.calls.deleteUser).toEqual([TARGET]);
    expect(h.state.calls.rpc).toEqual([]);
  });
});

describe('admin-users: xoá tài khoản thì dọn file hình nền (040, D-78)', () => {
  const TARGET = '99999999-8888-4777-8666-555555555555';

  it('xoá đúng 5 key của tài khoản đó', async () => {
    h.state.tables.profiles = { role: 'member', disabled: false };
    await call({ body: { action: 'delete', id: TARGET } });
    expect(h.state.r2).toEqual(
      [1, 2, 3, 4, 5].map(
        (n) => `DELETE https://r2.test/bucket/studyvault/content/_wallpapers/${TARGET}/${n}`,
      ),
    );
  });

  it('R2 lỗi thì tài khoản vẫn xoá xong', async () => {
    h.state.tables.profiles = { role: 'member', disabled: false };
    h.state.r2Down = true;
    const res = await call({ body: { action: 'delete', id: TARGET } });
    expect(res.body).toEqual({ ok: true });
    expect(h.state.calls.deleteUser).toEqual([TARGET]);
  });
});

describe('admin-users: nhật ký khi tạo / mời tài khoản (D-71)', () => {
  const invite = {
    action: 'invite',
    email: 'moi@vidu.vn',
    display_name: 'Mới',
    role: 'member',
    delivery: 'link',
  };

  it('create và invite mỗi lần ghi đúng một sự kiện, không gửi email hay mật khẩu', async () => {
    await call({
      body: {
        action: 'create',
        email: 'a@vidu.vn',
        password: 'matkhau-moi',
        display_name: 'A',
        role: 'member',
      },
    });
    await call({ body: invite });
    expect(h.state.calls.rpc).toEqual([
      ['audit_account_event', { p_user: 'new-user', p_event: 'create' }],
      ['audit_account_event', { p_user: 'new-user', p_event: 'invite' }],
    ]);
  });

  it('mời hỏng trước khi tạo tài khoản thì không ghi', async () => {
    const space_id = '00000000-0000-4000-8000-0000000000bb';
    expect(await rejected({ body: { ...invite, space_id } })).toMatchObject({ code: 'not_found' });
    expect(h.state.calls.createUser).toEqual([]);
    expect(h.state.calls.rpc).toEqual([]);
  });
});

describe('admin-users: health (trang tình trạng, P6-23)', () => {
  it('admin: Auth admin API trả lời → ok, có độ trễ và cờ SMTP', async () => {
    const r = await call({ body: { action: 'health' } });
    expect(r.status).toBe(200);
    expect(r.body).toMatchObject({ ok: true, smtp: true });
    expect(typeof r.body.latencyMs).toBe('number');
  });

  it('Auth lỗi: ok false, không ném, không lộ chi tiết lỗi', async () => {
    h.state.listUsersError = { message: 'connection refused 10.0.0.5:9999' };
    const r = await call({ body: { action: 'health' } });
    expect(r.status).toBe(200);
    expect(r.body).toMatchObject({ ok: false, error: 'auth' });
    expect(JSON.stringify(r.body)).not.toContain('10.0.0.5');
  });

  it('không phải admin: 403, không gọi Auth', async () => {
    h.state.isAdmin = false;
    expect(await rejected({ body: { action: 'health' } })).toMatchObject({
      status: 403,
      code: 'forbidden',
    });
    expect(h.state.calls.serviceHeaders).toEqual([]);
  });
});

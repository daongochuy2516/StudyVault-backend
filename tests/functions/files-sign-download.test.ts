// Edge Function files, action 'sign-download' chạy thật trong Vitest: thay _shared/http.ts và
// aws4fetch bằng bản giả. Khoá exam (024): ký hợp của readable_content_objects và
// readable_exam_assets (ảnh lời giải mở nhờ phiên thi đã nộp), cùng client JWT người gọi; khoá exam
// sai dạng → 400; RPC phiên lỗi / trả rỗng → chỉ phần đọc được bình thường; không có exam thì như cũ.
import { beforeAll, beforeEach, describe, expect, it, vi } from 'vitest';

type Row = Record<string, unknown>;
type Handler = (req: { body: Row }) => Promise<{ status: number; body: Row }>;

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
    readable: [] as string[],
    exam: [] as string[],
    examError: false,
    rpcCalls: [] as Array<[string, Row]>,
  };
  const db = {
    rpc: async (fn: string, args: Row) => {
      state.rpcCalls.push([fn, args]);
      const list = args.p_paths as string[];
      if (fn === 'readable_content_objects')
        return { data: list.filter((p) => state.readable.includes(p)), error: null };
      if (fn === 'readable_exam_assets') {
        if (state.examError) return { data: null, error: { code: 'P0001', message: 'x' } };
        // Bản giả "lỗi" trả cả đường dẫn ngoài p_paths: function phải tự lọc.
        return { data: [...state.exam, 'ngoai/danh/sach.png'], error: null };
      }
      return { data: null, error: { code: '42883', message: 'unknown' } };
    },
  };
  return { HttpError, state, db };
});

vi.mock('../../supabase/functions/_shared/http.ts', () => ({
  HttpError: h.HttpError,
  serve: (_name: string, handler: (req: unknown) => Promise<unknown>) => {
    h.state.handler = handler;
  },
  readJson: async (req: { body: Row }) => req.body,
  json: (_req: unknown, body: Row, status = 200) => ({ status, body }),
  callerClient: () => h.db,
}));

vi.mock('../../supabase/functions/_shared/r2.ts', () => ({
  r2Client: () =>
    new (class {
      async sign(req: Request) {
        const url = new URL(req.url);
        url.searchParams.set('X-Amz-Signature', 'sig');
        return new Request(url, { method: req.method });
      }
    })(),
}));

const ENV: Record<string, string> = {
  R2_ACCESS_KEY_ID: 'k',
  R2_SECRET_ACCESS_KEY: 's',
  R2_ENDPOINT: 'https://r2.test',
  R2_BUCKET: 'bucket',
  R2_PREFIX: 'studyvault/',
  FILES_BASE_URL: 'https://files.test',
};

let call: Handler;

beforeAll(async () => {
  vi.stubGlobal('Deno', { env: { get: (k: string) => ENV[k] } });
  await import(/* @vite-ignore */ '../../supabase/functions/files/index.ts');
  call = h.state.handler as unknown as Handler;
});

beforeEach(() => {
  h.state.readable = [];
  h.state.exam = [];
  h.state.examError = false;
  h.state.rpcCalls = [];
});

const S = '11111111-1111-4111-8111-111111111111';
const Q = '33333333-3333-4333-8333-333333333333';
const SESSION = '55555555-5555-4555-8555-555555555555';
const SECRET = 'ab'.repeat(32);
const STEM = `${S}/${Q}/aaaa-de.png`;
const EXPL = `${S}/${Q}/bbbb-giai.png`;
const OTHER = `${S}/${Q}/cccc-giai-khac.png`;

async function rejected(body: Row) {
  return call({ body }).then(
    () => {
      throw new Error('handler phải ném HttpError');
    },
    (e: unknown) => e as { status: number; code: string },
  );
}

const signedKeys = (r: { body: Row }) => Object.keys(r.body.urls as Record<string, string>).sort();

describe('files sign-download', () => {
  it('không có exam: chỉ readable_content_objects, không gọi readable_exam_assets', async () => {
    h.state.readable = [STEM];
    h.state.exam = [EXPL];
    const r = await call({ body: { action: 'sign-download', paths: [STEM, EXPL] } });
    expect(signedKeys(r)).toEqual([STEM]);
    expect(r.body.expiresIn).toBe(3600);
    expect((r.body.urls as Record<string, string>)[STEM]).toMatch(
      new RegExp(`^https://files\\.test/o/studyvault/content/${STEM}\\?`),
    );
    expect(h.state.rpcCalls.map(([fn]) => fn)).toEqual(['readable_content_objects']);
  });

  it('exam của khách: ký hợp hai tập, gửi bí mật, chỉ hỏi phần chưa đọc được', async () => {
    h.state.readable = [STEM];
    h.state.exam = [EXPL];
    const r = await call({
      body: {
        action: 'sign-download',
        paths: [STEM, EXPL, OTHER],
        exam: { session_id: SESSION, secret: SECRET },
      },
    });
    expect(signedKeys(r)).toEqual([EXPL, STEM].sort());
    expect(h.state.rpcCalls).toContainEqual([
      'readable_exam_assets',
      { p_session_id: SESSION, p_secret: SECRET, p_paths: [EXPL, OTHER] },
    ]);
  });

  it('exam của tài khoản (không bí mật): p_secret null', async () => {
    h.state.exam = [EXPL];
    const r = await call({
      body: { action: 'sign-download', paths: [EXPL], exam: { session_id: SESSION } },
    });
    expect(signedKeys(r)).toEqual([EXPL]);
    expect(h.state.rpcCalls).toContainEqual([
      'readable_exam_assets',
      { p_session_id: SESSION, p_secret: null, p_paths: [EXPL] },
    ]);
  });

  it('đường dẫn RPC trả mà không có trong yêu cầu thì không ký', async () => {
    h.state.exam = [EXPL];
    const r = await call({
      body: {
        action: 'sign-download',
        paths: [EXPL],
        exam: { session_id: SESSION, secret: SECRET },
      },
    });
    expect(signedKeys(r)).toEqual([EXPL]);
  });

  it('bí mật sai (RPC trả rỗng) → chỉ phần đọc được bình thường', async () => {
    h.state.readable = [STEM];
    const r = await call({
      body: {
        action: 'sign-download',
        paths: [STEM, EXPL],
        exam: { session_id: SESSION, secret: 'cd'.repeat(32) },
      },
    });
    expect(signedKeys(r)).toEqual([STEM]);
  });

  it('RPC phiên lỗi → bỏ phần exam, không hỏng cả yêu cầu', async () => {
    h.state.readable = [STEM];
    h.state.examError = true;
    const r = await call({
      body: {
        action: 'sign-download',
        paths: [STEM, EXPL],
        exam: { session_id: SESSION, secret: SECRET },
      },
    });
    expect(signedKeys(r)).toEqual([STEM]);
  });

  it('mọi đường dẫn đã đọc được: không gọi readable_exam_assets', async () => {
    h.state.readable = [STEM, EXPL];
    await call({
      body: {
        action: 'sign-download',
        paths: [STEM, EXPL],
        exam: { session_id: SESSION, secret: SECRET },
      },
    });
    expect(h.state.rpcCalls.map(([fn]) => fn)).toEqual(['readable_content_objects']);
  });

  it('exam null như không có', async () => {
    h.state.readable = [STEM];
    const r = await call({ body: { action: 'sign-download', paths: [STEM, EXPL], exam: null } });
    expect(signedKeys(r)).toEqual([STEM]);
    expect(h.state.rpcCalls.map(([fn]) => fn)).toEqual(['readable_content_objects']);
  });

  it.each([
    ['không phải object', 'x'],
    ['mảng', [SESSION]],
    ['thiếu session_id', { secret: SECRET }],
    ['session_id không phải uuid', { session_id: 'abc', secret: SECRET }],
    ['bí mật không phải 64 hex', { session_id: SESSION, secret: 'xyz' }],
    ['bí mật không phải chuỗi', { session_id: SESSION, secret: 5 }],
    ['khoá lạ', { session_id: SESSION, secret: SECRET, user_id: S }],
  ])('exam sai dạng (%s) → 400 invalid_exam, không gọi RPC nào', async (_name, exam) => {
    const e = await rejected({ action: 'sign-download', paths: [STEM], exam });
    expect(e.status).toBe(400);
    expect(e.code).toBe('invalid_exam');
    expect(h.state.rpcCalls).toEqual([]);
  });
});

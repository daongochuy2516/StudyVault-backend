// Edge Function files, vùng 'wallpaper' (040, D-78) chạy thật trong Vitest: thay _shared/http.ts và
// aws4fetch bằng bản giả. Quyền hỏi Postgres theo từng đường dẫn; key nằm dưới content/_wallpapers/;
// chỉ WebP / JPEG tới 3 MiB; action copy không nhận vùng này.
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
    allowed: [] as string[],
    rpcCalls: [] as Array<[string, Row]>,
    fetched: [] as Array<[string, string]>,
  };
  const db = {
    rpc: async (fn: string, args: Row) => {
      state.rpcCalls.push([fn, args]);
      return { data: state.allowed.includes(args.p_path as string), error: null };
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
  r2Client: () => ({
    sign: async (req: Request) => {
      const url = new URL(req.url);
      url.searchParams.set('X-Amz-Signature', 'sig');
      return new Request(url, { method: req.method });
    },
    fetch: async (url: string, init: { method: string }) => {
      h.state.fetched.push([init.method, url]);
      return new Response(null, { status: 204 });
    },
  }),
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
  h.state.allowed = [];
  h.state.rpcCalls = [];
  h.state.fetched = [];
});

const U = '11111111-1111-4111-8111-111111111111';
const MINE = `${U}/1`;
const OTHER = '22222222-2222-4222-8222-222222222222/1';

async function rejected(body: Row) {
  return call({ body }).then(
    () => {
      throw new Error('handler phải ném HttpError');
    },
    (e: unknown) => e as { status: number; code: string },
  );
}

const upload = (over: Row = {}) => ({
  action: 'sign-upload',
  area: 'wallpaper',
  path: MINE,
  contentType: 'image/webp',
  size: 1000,
  ...over,
});

describe('files, vùng wallpaper', () => {
  it('sign-download: chỉ ký đường dẫn can_read_wallpaper cho phép', async () => {
    h.state.allowed = [MINE];
    const r = await call({
      body: { action: 'sign-download', area: 'wallpaper', paths: [MINE, OTHER] },
    });
    const urls = r.body.urls as Record<string, string>;
    expect(Object.keys(urls)).toEqual([MINE]);
    expect(
      urls[MINE]!.startsWith(`https://files.test/o/studyvault/content/_wallpapers/${MINE}?`),
    ).toBe(true);
    expect(h.state.rpcCalls.map(([fn]) => fn)).toEqual([
      'can_read_wallpaper',
      'can_read_wallpaper',
    ]);
  });

  it('sign-download: tối đa 5 đường dẫn', async () => {
    const paths = Array.from({ length: 6 }, (_, i) => `${U}/${i}`);
    expect(await rejected({ action: 'sign-download', area: 'wallpaper', paths })).toMatchObject({
      status: 400,
      code: 'invalid_paths',
    });
  });

  it('sign-upload: hỏi can_write_wallpaper, không có publicUrl', async () => {
    h.state.allowed = [MINE];
    const r = await call({ body: upload() });
    expect(r.body.url).toMatch(/\/o\/studyvault\/content\/_wallpapers\//);
    expect(r.body.publicUrl).toBeNull();
    expect(h.state.rpcCalls).toEqual([['can_write_wallpaper', { p_path: MINE }]]);
  });

  it('sign-upload: từ chối khi không có quyền, sai loại, quá 3 MiB', async () => {
    expect(await rejected(upload())).toMatchObject({ status: 403 });
    h.state.allowed = [MINE];
    expect(await rejected(upload({ contentType: 'image/gif' }))).toMatchObject({ status: 415 });
    expect(await rejected(upload({ contentType: 'application/pdf' }))).toMatchObject({
      status: 415,
    });
    expect(await rejected(upload({ size: 3 * 1024 * 1024 + 1 }))).toMatchObject({ status: 413 });
  });

  it('delete: hỏi can_read_wallpaper (chính chủ) rồi xoá đúng key', async () => {
    const body = { action: 'delete', area: 'wallpaper', paths: [MINE] };
    expect(await rejected(body)).toMatchObject({ status: 403 });
    expect(h.state.fetched).toEqual([]);
    h.state.allowed = [MINE];
    expect((await call({ body })).body).toEqual({ deleted: 1 });
    expect(h.state.fetched).toEqual([
      ['DELETE', `https://r2.test/bucket/studyvault/content/_wallpapers/${MINE}`],
    ]);
    expect(h.state.rpcCalls.every(([fn]) => fn === 'can_read_wallpaper')).toBe(true);
  });

  it('copy: không nhận vùng wallpaper', async () => {
    h.state.allowed = [MINE, OTHER];
    expect(
      await rejected({ action: 'copy', area: 'wallpaper', pairs: [{ from: OTHER, to: MINE }] }),
    ).toMatchObject({ status: 400, code: 'invalid_area' });
  });
});

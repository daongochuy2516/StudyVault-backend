// Edge Function files, action 'copy' (nhân bản, D-44) chạy thật trong Vitest: thay _shared/http.ts
// và aws4fetch bằng bản giả. Kiểm quyền từng cặp, giới hạn 200 cặp, chỉ chép dưới R2_PREFIX + khu,
// kết quả từng cặp (cặp lỗi không chặn cặp khác).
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
    writable: new Set<string>(),
    rpcCalls: [] as Array<[string, Row]>,
    fetches: [] as Array<{
      url: string;
      init: { method?: string; headers?: Record<string, string> };
    }>,
    missing: new Set<string>(),
  };
  const db = {
    rpc: async (fn: string, args: Row) => {
      state.rpcCalls.push([fn, args]);
      if (fn === 'readable_content_objects')
        return {
          data: (args.p_paths as string[]).filter((p) => state.readable.includes(p)),
          error: null,
        };
      return { data: state.writable.has(args.p_path as string), error: null };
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
      async fetch(url: string, init: { method?: string; headers?: Record<string, string> }) {
        h.state.fetches.push({ url, init });
        const src = init.headers?.['x-amz-copy-source'] ?? '';
        if ([...h.state.missing].some((m) => src.endsWith(`/${m}`)))
          return new Response('<Error><Code>NoSuchKey</Code></Error>', { status: 404 });
        return new Response('<CopyObjectResult></CopyObjectResult>', { status: 200 });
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
  h.state.writable = new Set();
  h.state.rpcCalls = [];
  h.state.fetches = [];
  h.state.missing = new Set();
});

const S = '11111111-1111-4111-8111-111111111111';
const N = '22222222-2222-4222-8222-222222222222';
const I = '33333333-3333-4333-8333-333333333333';
const J = '44444444-4444-4444-8444-444444444444';

async function rejected(body: Row) {
  return call({ body }).then(
    () => {
      throw new Error('handler phải ném HttpError');
    },
    (e: unknown) => e as { status: number; code: string },
  );
}

describe('files copy', () => {
  it('chép cặp đọc được nguồn + ghi được đích, dưới studyvault/<khu>/', async () => {
    const from = `${S}/${I}/aaaa-hinh.png`;
    const to = `${N}/${J}/bbbb-hinh.png`;
    h.state.readable = [from];
    h.state.writable.add(to);
    const r = await call({ body: { action: 'copy', area: 'content', pairs: [{ from, to }] } });
    expect(r.body).toEqual({ results: [{ from, to, ok: true }], copied: 1 });
    expect(h.state.fetches).toHaveLength(1);
    expect(h.state.fetches[0].url).toBe(`https://r2.test/bucket/studyvault/content/${to}`);
    expect(h.state.fetches[0].init.method).toBe('PUT');
    expect(h.state.fetches[0].init.headers?.['x-amz-copy-source']).toBe(
      `/bucket/studyvault/content/${from}`,
    );
    expect(h.state.rpcCalls).toContainEqual(['can_write_content_object', { p_path: to }]);
  });

  it('kết quả từng cặp: nguồn không đọc được, đích không ghi được, nguồn đã mất', async () => {
    const ok = { from: `${S}/${I}/a-1.png`, to: `${N}/${J}/b-1.png` };
    const noRead = { from: `${S}/${I}/a-2.png`, to: `${N}/${J}/b-2.png` };
    const noWrite = { from: `${S}/${I}/a-3.png`, to: `${N}/${J}/b-3.png` };
    const gone = { from: `${S}/${I}/a-4.png`, to: `${N}/${J}/b-4.png` };
    h.state.readable = [ok.from, noWrite.from, gone.from];
    h.state.writable = new Set([ok.to, noRead.to, gone.to]);
    h.state.missing.add('a-4.png');
    const r = await call({
      body: { action: 'copy', area: 'content', pairs: [ok, noRead, noWrite, gone] },
    });
    expect(r.body).toEqual({
      results: [
        { ...ok, ok: true },
        { ...noRead, ok: false, error: 'source_forbidden' },
        { ...noWrite, ok: false, error: 'forbidden' },
        { ...gone, ok: false, error: 'source_missing' },
      ],
      copied: 1,
    });
    // Không gọi R2 cho cặp bị từ chối quyền.
    expect(h.state.fetches).toHaveLength(2);
  });

  it('khu public: nguồn chỉ nhận covers/ và site/, đích kiểm can_write_public_media', async () => {
    const cover = { from: `covers/${S}/aaaa.webp`, to: `covers/${N}/bbbb.webp` };
    const odd = { from: `other/${S}/x.webp`, to: `covers/${N}/cccc.webp` };
    h.state.writable = new Set([cover.to, odd.to]);
    const r = await call({ body: { action: 'copy', area: 'public', pairs: [cover, odd] } });
    expect(r.body).toEqual({
      results: [
        { ...cover, ok: true },
        { ...odd, ok: false, error: 'source_forbidden' },
      ],
      copied: 1,
    });
    expect(h.state.fetches[0].url).toBe(`https://r2.test/bucket/studyvault/public/${cover.to}`);
    expect(h.state.rpcCalls).toContainEqual(['can_write_public_media', { p_path: cover.to }]);
    expect(h.state.rpcCalls.some(([fn]) => fn === 'readable_content_objects')).toBe(false);
  });

  it('từ chối: quá 200 cặp, danh sách rỗng, đường dẫn sai, from = to, khu lạ', async () => {
    const pair = { from: `${S}/${I}/a.png`, to: `${N}/${J}/b.png` };
    expect(
      await rejected({ action: 'copy', area: 'content', pairs: Array(201).fill(pair) }),
    ).toMatchObject({ status: 400, code: 'invalid_pairs' });
    expect(await rejected({ action: 'copy', area: 'content', pairs: [] })).toMatchObject({
      code: 'invalid_pairs',
    });
    expect(
      await rejected({
        action: 'copy',
        area: 'content',
        pairs: [{ from: '../etc/passwd', to: pair.to }],
      }),
    ).toMatchObject({ code: 'invalid_path' });
    expect(
      await rejected({
        action: 'copy',
        area: 'content',
        pairs: [{ from: pair.from, to: pair.from }],
      }),
    ).toMatchObject({ code: 'invalid_path' });
    expect(await rejected({ action: 'copy', area: 'root', pairs: [pair] })).toMatchObject({
      code: 'invalid_area',
    });
    expect(h.state.fetches).toHaveLength(0);
  });

  it('cặp trùng chỉ chép một lần', async () => {
    const pair = { from: `${S}/${I}/a.png`, to: `${N}/${J}/b.png` };
    h.state.readable = [pair.from];
    h.state.writable.add(pair.to);
    const r = await call({ body: { action: 'copy', area: 'content', pairs: [pair, pair] } });
    expect(r.body).toEqual({ results: [{ ...pair, ok: true }], copied: 1 });
  });
});

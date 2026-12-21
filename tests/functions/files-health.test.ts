// Edge Function files, action 'health' (trang /admin/status, P6-23, D-47) chạy thật trong Vitest:
// thay _shared/http.ts và aws4fetch bằng bản giả. Chỉ admin; liệt kê tối đa 1 key dưới R2_PREFIX;
// lỗi R2 trả ok: false thay vì ném.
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
    isAdmin: true as unknown,
    rpcError: null as { code: string } | null,
    rpcCalls: [] as string[],
    fetches: [] as Array<{ url: string; method?: string }>,
    respond: (): Response | Promise<Response> =>
      new Response(
        '<ListBucketResult><Contents><Key>studyvault/a</Key></Contents></ListBucketResult>',
      ),
  };
  const db = {
    rpc: async (fn: string) => {
      state.rpcCalls.push(fn);
      return { data: state.rpcError ? null : state.isAdmin, error: state.rpcError };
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
      async fetch(url: string, init: { method?: string }) {
        h.state.fetches.push({ url, method: init.method });
        return h.state.respond();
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
  h.state.isAdmin = true;
  h.state.rpcError = null;
  h.state.rpcCalls = [];
  h.state.fetches = [];
  h.state.respond = () =>
    new Response(
      '<ListBucketResult><Contents><Key>studyvault/a</Key></Contents></ListBucketResult>',
    );
});

async function rejected(body: Row) {
  return call({ body }).then(
    () => {
      throw new Error('handler phải ném HttpError');
    },
    (e: unknown) => e as { status: number; code: string },
  );
}

describe('files health', () => {
  it('admin: ListObjectsV2 tối đa 1 key, chỉ dưới studyvault/, trả ok + độ trễ', async () => {
    const r = await call({ body: { action: 'health' } });
    expect(r.status).toBe(200);
    expect(r.body).toMatchObject({ ok: true, empty: false });
    expect(typeof r.body.latencyMs).toBe('number');
    expect(h.state.rpcCalls).toEqual(['is_admin']);
    expect(h.state.fetches).toHaveLength(1);
    const url = new URL(h.state.fetches[0].url);
    expect(url.origin + url.pathname).toBe('https://r2.test/bucket');
    expect(url.searchParams.get('list-type')).toBe('2');
    expect(url.searchParams.get('prefix')).toBe('studyvault/');
    expect(url.searchParams.get('max-keys')).toBe('1');
    expect(h.state.fetches[0].method).toBe('GET');
    // Không trả tên object nào.
    expect(JSON.stringify(r.body)).not.toContain('studyvault/a');
  });

  it('bucket trống dưới prefix: vẫn ok, empty = true', async () => {
    h.state.respond = () =>
      new Response('<ListBucketResult><KeyCount>0</KeyCount></ListBucketResult>');
    const r = await call({ body: { action: 'health' } });
    expect(r.body).toMatchObject({ ok: true, empty: true });
  });

  it('R2 trả lỗi: ok false kèm mã HTTP, không ném', async () => {
    h.state.respond = () =>
      new Response('<Error><Code>AccessDenied</Code></Error>', { status: 403 });
    const r = await call({ body: { action: 'health' } });
    expect(r.status).toBe(200);
    expect(r.body).toMatchObject({ ok: false, status: 403, error: 'r2_error' });
  });

  it('không tới được R2: ok false, r2_unreachable', async () => {
    h.state.respond = () => Promise.reject(new Error('ECONNREFUSED'));
    const r = await call({ body: { action: 'health' } });
    expect(r.body).toMatchObject({ ok: false, error: 'r2_unreachable' });
  });

  it('không phải admin: 403; JWT hỏng: 401; không gọi R2', async () => {
    h.state.isAdmin = false;
    expect(await rejected({ action: 'health' })).toMatchObject({ status: 403, code: 'forbidden' });
    h.state.rpcError = { code: 'PGRST301' };
    expect(await rejected({ action: 'health' })).toMatchObject({
      status: 401,
      code: 'unauthorized',
    });
    expect(h.state.fetches).toHaveLength(0);
  });
});

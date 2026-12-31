// Edge Function `files` (D-28): cổng duy nhất để đọc / ghi / xoá file trên R2.
// Quyền do Postgres quyết định (can_read_content_object, can_write_*), gọi bằng JWT người dùng.
// Được phép thì ký URL R2 ngắn hạn, trả về dạng https://stvfiles.../o/<key>?X-Amz-... (Worker
// chuyển tiếp và gắn CORS). Mọi key nằm dưới R2_PREFIX ('studyvault/'), không bao giờ ở gốc bucket.
//
// POST { action: 'sign-download', paths: string[], download?: string,
//        exam?: { session_id: uuid, secret?: 64 hex } }   exam (024): ký thêm ảnh lời giải mà phiên
//   thi đã nộp mở được (readable_exam_assets, cùng JWT người gọi); không có exam thì như cũ.
// POST { action: 'sign-download', area: 'wallpaper', paths: string[] }   hình nền của chính người gọi
//   (040, D-78), tối đa 5 đường dẫn {user_id}/{1..5}
// POST { action: 'sign-upload', area: 'content' | 'public' | 'wallpaper', path, contentType, size }
// POST { action: 'delete', area: 'content' | 'public' | 'wallpaper', paths: string[] }
// POST { action: 'copy', area: 'content' | 'public', pairs: { from, to }[] }   (nhân bản, D-44)
// POST { action: 'health' }   chỉ admin: liệt kê một object dưới R2_PREFIX → { ok, latencyMs }
//   (trang /admin/status, P6-23, D-47)
import { callerClient, HttpError, json, readJson, serve } from '../_shared/http.ts';
import { r2Client } from '../_shared/r2.ts';

const env = (k: string) => {
  const v = Deno.env.get(k);
  if (!v) throw new HttpError(503, 'storage_not_configured');
  return v;
};

const MiB = 1024 * 1024;
const IMAGE_TYPES = ['image/png', 'image/jpeg', 'image/webp', 'image/gif', 'image/avif'];
const AREAS = {
  content: {
    folder: 'content',
    maxSize: 50 * MiB,
    types: ['application/pdf', 'text/html', 'text/markdown', ...IMAGE_TYPES],
    canWrite: 'can_write_content_object',
    // Xoá vẫn được khi mục đã bị xoá (dọn file mồ côi).
    canDelete: 'can_delete_content_object',
  },
  public: {
    folder: 'public',
    maxSize: 5 * MiB,
    types: IMAGE_TYPES,
    canWrite: 'can_write_public_media',
    canDelete: 'can_write_public_media',
  },
  // Hình nền của tài khoản (040, D-78): riêng tư, mỗi người 5 key cố định. Nằm dưới content/ để Worker
  // stvfiles chuyển tiếp như file riêng tư khác; các hàm quyền của vùng content không nhận đường dẫn
  // này (đoạn đầu không phải uuid).
  wallpaper: {
    folder: 'content/_wallpapers',
    maxSize: 3 * MiB,
    types: ['image/webp', 'image/jpeg'],
    canWrite: 'can_write_wallpaper',
    // Chỉ chính chủ; file của tài khoản bị xoá do Edge Function admin-users dọn.
    canDelete: 'can_read_wallpaper',
  },
} as const;
type Area = keyof typeof AREAS;

const SEGMENT = /^[A-Za-z0-9._-]+$/;
/** Khớp public.valid_file_path ở 004_files.sql. */
function validPath(p: unknown): p is string {
  if (typeof p !== 'string' || p.length < 3 || p.length > 512) return false;
  const parts = p.split('/');
  return parts.length >= 2 && parts.every((s) => SEGMENT.test(s) && s !== '.' && s !== '..');
}

function area(v: unknown): Area {
  if (v === 'content' || v === 'public' || v === 'wallpaper') return v;
  throw new HttpError(400, 'invalid_area');
}

function paths(v: unknown, max: number): string[] {
  if (!Array.isArray(v) || v.length === 0 || v.length > max)
    throw new HttpError(400, 'invalid_paths');
  if (!v.every(validPath)) throw new HttpError(400, 'invalid_path');
  return [...new Set(v as string[])];
}

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const SECRET = /^[0-9a-f]{64}$/i;

interface ExamContext {
  session_id: string;
  secret: string | null;
}

/** Khoá exam của sign-download: không có (undefined / null) → null; có thì phải đúng dạng
 *  { session_id: uuid, secret?: 64 hex | null } (khách gửi bí mật, tài khoản không), không khoá lạ. */
function examContext(v: unknown): ExamContext | null {
  if (v === undefined || v === null) return null;
  if (typeof v !== 'object' || Array.isArray(v)) throw new HttpError(400, 'invalid_exam');
  const o = v as Record<string, unknown>;
  if (Object.keys(o).some((k) => k !== 'session_id' && k !== 'secret'))
    throw new HttpError(400, 'invalid_exam');
  if (typeof o.session_id !== 'string' || !UUID.test(o.session_id))
    throw new HttpError(400, 'invalid_exam');
  if (o.secret !== undefined && o.secret !== null) {
    if (typeof o.secret !== 'string' || !SECRET.test(o.secret))
      throw new HttpError(400, 'invalid_exam');
  }
  return { session_id: o.session_id, secret: typeof o.secret === 'string' ? o.secret : null };
}

/** Mảng chuỗi từ kết quả RPC text[] (khác dạng → rỗng). */
function stringList(v: unknown): string[] {
  return Array.isArray(v) ? v.filter((x): x is string => typeof x === 'string') : [];
}

interface CopyPair {
  from: string;
  to: string;
}

/** Cặp file của action copy: 1..max cặp, đường dẫn hợp lệ, from khác to, bỏ cặp trùng. */
function copyPairs(v: unknown, max: number): CopyPair[] {
  if (!Array.isArray(v) || v.length === 0 || v.length > max)
    throw new HttpError(400, 'invalid_pairs');
  const seen = new Set<string>();
  const out: CopyPair[] = [];
  for (const p of v) {
    const from = (p as { from?: unknown } | null)?.from;
    const to = (p as { to?: unknown } | null)?.to;
    if (!validPath(from) || !validPath(to) || from === to) throw new HttpError(400, 'invalid_path');
    const key = `${from}\n${to}`;
    if (seen.has(key)) continue;
    seen.add(key);
    out.push({ from, to });
  }
  return out;
}

/** Chạy fn cho từng phần tử, tối đa `limit` việc cùng lúc, giữ thứ tự kết quả. */
async function mapLimit<T, R>(list: T[], limit: number, fn: (x: T) => Promise<R>): Promise<R[]> {
  const out = new Array<R>(list.length);
  let next = 0;
  const worker = async () => {
    while (next < list.length) {
      const i = next++;
      out[i] = await fn(list[i]);
    }
  };
  await Promise.all(Array.from({ length: Math.min(limit, list.length) }, worker));
  return out;
}

function r2() {
  return r2Client(env('R2_ACCESS_KEY_ID'), env('R2_SECRET_ACCESS_KEY'));
}

const objectUrl = (a: Area, path: string) =>
  `${env('R2_ENDPOINT')}/${env('R2_BUCKET')}/${env('R2_PREFIX')}${AREAS[a].folder}/${path}`;

/** Ký URL rồi đổi host R2 thành Worker stvfiles (đường dẫn và query giữ nguyên). */
async function presign(
  a: Area,
  path: string,
  method: 'GET' | 'PUT',
  expires: number,
  opts: { contentType?: string; contentLength?: number; download?: string } = {},
): Promise<string> {
  const url = new URL(objectUrl(a, path));
  url.searchParams.set('X-Amz-Expires', String(expires));
  if (opts.download) {
    const name = opts.download.replace(/["\\\r\n]/g, '').slice(0, 150) || 'file';
    url.searchParams.set(
      'response-content-disposition',
      `attachment; filename*=UTF-8''${encodeURIComponent(name)}`,
    );
  }
  const headers: Record<string, string> = {};
  if (opts.contentType) headers['content-type'] = opts.contentType;
  // Ký cả content-length: R2 từ chối body có số byte khác kích thước đã kiểm ở sign-upload,
  // nên giới hạn theo loại (10 MiB HTML/ảnh…) áp vào byte thật, không chỉ con số client khai.
  // Trình duyệt tự đặt content-length đúng cho Blob; Worker stvfiles chuyển tiếp nguyên giá trị.
  if (opts.contentLength !== undefined) headers['content-length'] = String(opts.contentLength);
  const signed = await r2().sign(new Request(url, { method, headers }), {
    aws: { signQuery: true, allHeaders: Object.keys(headers).length > 0 },
  });
  const s = new URL(signed.url);
  return `${env('FILES_BASE_URL')}/o/${env('R2_PREFIX')}${AREAS[a].folder}/${path}${s.search}`;
}

async function rpcBool(db: ReturnType<typeof callerClient>, fn: string, path: string) {
  const { data, error } = await db.rpc(fn, { p_path: path });
  if (error) throw new HttpError(error.code === 'PGRST301' ? 401 : 403, 'forbidden');
  return data === true;
}

serve('files', async (req) => {
  const body = await readJson(req);
  const db = callerClient(req);

  switch (body.action) {
    case 'sign-download': {
      if (body.area === 'wallpaper') {
        const urls: Record<string, string> = {};
        for (const p of paths(body.paths, 5)) {
          if (await rpcBool(db, 'can_read_wallpaper', p))
            urls[p] = await presign('wallpaper', p, 'GET', 3600);
        }
        return json(req, { urls, expiresIn: 3600 });
      }
      const list = paths(body.paths, 200);
      const exam = examContext(body.exam);
      const { data, error } = await db.rpc('readable_content_objects', { p_paths: list });
      if (error) throw new HttpError(401, 'unauthorized');
      const readable = new Set(stringList(data));
      // Ảnh lời giải mở nhờ phiên thi đã nộp (024): hợp với phần đọc được bình thường. Phiên sai /
      // chưa nộp / công tắc tắt → RPC trả rỗng; lỗi gọi RPC cũng chỉ bỏ phần này.
      if (exam) {
        const rest = list.filter((p) => !readable.has(p));
        if (rest.length > 0) {
          const r = await db.rpc('readable_exam_assets', {
            p_session_id: exam.session_id,
            p_secret: exam.secret,
            p_paths: rest,
          });
          if (!r.error) for (const p of stringList(r.data)) if (rest.includes(p)) readable.add(p);
        }
      }
      const download = typeof body.download === 'string' ? body.download : undefined;
      const urls: Record<string, string> = {};
      for (const p of readable) urls[p] = await presign('content', p, 'GET', 3600, { download });
      return json(req, { urls, expiresIn: 3600 });
    }

    case 'sign-upload': {
      const a = area(body.area);
      const cfg = AREAS[a];
      if (!validPath(body.path)) throw new HttpError(400, 'invalid_path');
      const type = typeof body.contentType === 'string' ? body.contentType.toLowerCase() : '';
      if (!(cfg.types as readonly string[]).includes(type))
        throw new HttpError(415, 'unsupported_type');
      const size = Number(body.size);
      if (!Number.isInteger(size) || size <= 0) throw new HttpError(400, 'invalid_size');
      if (size > cfg.maxSize) throw new HttpError(413, 'too_large');
      if (!(await rpcBool(db, cfg.canWrite, body.path))) throw new HttpError(403, 'forbidden');
      const url = await presign(a, body.path, 'PUT', 600, {
        contentType: type,
        contentLength: size,
      });
      return json(req, {
        url,
        method: 'PUT',
        headers: { 'content-type': type },
        expiresIn: 600,
        publicUrl: a === 'public' ? `${env('FILES_BASE_URL')}/public/${body.path}` : null,
      });
    }

    case 'delete': {
      const a = area(body.area);
      const list = paths(body.paths, 100);
      for (const p of list) {
        if (!(await rpcBool(db, AREAS[a].canDelete, p))) throw new HttpError(403, 'forbidden');
      }
      const client = r2();
      let deleted = 0;
      for (const p of list) {
        const res = await client.fetch(objectUrl(a, p), { method: 'DELETE' });
        if (res.ok || res.status === 404) deleted++;
        await res.body?.cancel();
      }
      return json(req, { deleted });
    }

    // Nhân bản (D-44): RPC duplicate_item / duplicate_space trả các cặp { from, to }; chép trên R2
    // bằng CopyObject (file không đi qua Edge Function). Mỗi cặp: đọc được `from`
    // (can_read_content_object; khu public ai cũng đọc, chỉ nhận covers/ và site/) và ghi được `to`
    // (can_write_content_object / can_write_public_media), cả hai dưới R2_PREFIX + khu. Trả kết quả
    // từng cặp, không dừng ở cặp lỗi: client giữ cặp lỗi để chép lại.
    case 'copy': {
      const a = area(body.area);
      if (a === 'wallpaper') throw new HttpError(400, 'invalid_area');
      const list = copyPairs(body.pairs, 200);
      const froms = [...new Set(list.map((p) => p.from))];
      let readable: Set<string>;
      if (a === 'content') {
        const { data, error } = await db.rpc('readable_content_objects', { p_paths: froms });
        if (error) throw new HttpError(401, 'unauthorized');
        readable = new Set((data ?? []) as string[]);
      } else {
        readable = new Set(froms.filter((p) => p.startsWith('covers/') || p.startsWith('site/')));
      }
      const tos = [...new Set(list.map((p) => p.to))];
      const writable = new Map(
        await mapLimit(
          tos,
          8,
          async (to) => [to, await rpcBool(db, AREAS[a].canWrite, to)] as const,
        ),
      );

      const client = r2();
      const source = (p: string) =>
        `/${env('R2_BUCKET')}/${env('R2_PREFIX')}${a}/${p}`
          .split('/')
          .map(encodeURIComponent)
          .join('/');
      const results = await mapLimit(list, 6, async ({ from, to }) => {
        if (!readable.has(from)) return { from, to, ok: false, error: 'source_forbidden' };
        if (!writable.get(to)) return { from, to, ok: false, error: 'forbidden' };
        try {
          const res = await client.fetch(objectUrl(a, to), {
            method: 'PUT',
            headers: { 'x-amz-copy-source': source(from) },
          });
          // S3 có thể trả 200 kèm <Error> trong thân khi chép lỗi giữa chừng.
          const text = await res.text();
          if (res.ok && !text.includes('<Error>')) return { from, to, ok: true };
          return {
            from,
            to,
            ok: false,
            error: res.status === 404 ? 'source_missing' : 'copy_failed',
          };
        } catch {
          return { from, to, ok: false, error: 'copy_failed' };
        }
      });
      return json(req, { results, copied: results.filter((r) => r.ok).length });
    }

    // Trang tình trạng (P6-23, D-47): R2 có trả lời không, mất bao lâu. Chỉ admin (is_admin() bằng
    // JWT người gọi). ListObjectsV2 tối đa 1 key, chỉ dưới R2_PREFIX: không đọc nội dung file nào,
    // không trả tên object. Lỗi R2 trả ok: false (không ném) để trang hiện được độ trễ và mã HTTP.
    case 'health': {
      const { data: isAdmin, error } = await db.rpc('is_admin');
      if (error) throw new HttpError(401, 'unauthorized');
      if (isAdmin !== true) throw new HttpError(403, 'forbidden');
      const url = new URL(`${env('R2_ENDPOINT')}/${env('R2_BUCKET')}`);
      url.searchParams.set('list-type', '2');
      url.searchParams.set('prefix', env('R2_PREFIX'));
      url.searchParams.set('max-keys', '1');
      const client = r2();
      const started = Date.now();
      try {
        const res = await client.fetch(url.toString(), { method: 'GET' });
        const text = await res.text();
        const latencyMs = Date.now() - started;
        if (!res.ok || text.includes('<Error>'))
          return json(req, { ok: false, latencyMs, status: res.status, error: 'r2_error' });
        return json(req, { ok: true, latencyMs, empty: !text.includes('<Key>') });
      } catch {
        return json(req, { ok: false, latencyMs: Date.now() - started, error: 'r2_unreachable' });
      }
    }

    default:
      throw new HttpError(400, 'unknown_action');
  }
});

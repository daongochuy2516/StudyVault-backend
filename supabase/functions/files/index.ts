// Edge Function `files` (D-28): cổng duy nhất để đọc / ghi / xoá file trên R2.
// Quyền do Postgres quyết định (can_read_content_object, can_write_*), gọi bằng JWT người dùng.
// Được phép thì ký URL R2 ngắn hạn, trả về dạng https://stvfiles.../o/<key>?X-Amz-... (Worker
// chuyển tiếp và gắn CORS). Mọi key nằm dưới R2_PREFIX ('studyvault/'), không bao giờ ở gốc bucket.
//
// POST { action: 'sign-download', paths: string[], download?: string }
// POST { action: 'sign-upload', area: 'content' | 'public', path, contentType, size }
// POST { action: 'delete', area: 'content' | 'public', paths: string[] }
import { AwsClient } from 'npm:aws4fetch@1';
import { callerClient, HttpError, json, readJson, serve } from '../_shared/http.ts';

const env = (k: string) => {
  const v = Deno.env.get(k);
  if (!v) throw new HttpError(503, 'storage_not_configured');
  return v;
};

const MiB = 1024 * 1024;
const IMAGE_TYPES = ['image/png', 'image/jpeg', 'image/webp', 'image/gif', 'image/avif'];
const AREAS = {
  content: {
    maxSize: 50 * MiB,
    types: ['application/pdf', 'text/html', 'text/markdown', ...IMAGE_TYPES],
    canWrite: 'can_write_content_object',
    // Xoá vẫn được khi mục đã bị xoá (dọn file mồ côi).
    canDelete: 'can_delete_content_object',
  },
  public: {
    maxSize: 5 * MiB,
    types: IMAGE_TYPES,
    canWrite: 'can_write_public_media',
    canDelete: 'can_write_public_media',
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
  if (v === 'content' || v === 'public') return v;
  throw new HttpError(400, 'invalid_area');
}

function paths(v: unknown, max: number): string[] {
  if (!Array.isArray(v) || v.length === 0 || v.length > max)
    throw new HttpError(400, 'invalid_paths');
  if (!v.every(validPath)) throw new HttpError(400, 'invalid_path');
  return [...new Set(v as string[])];
}

function r2() {
  return new AwsClient({
    accessKeyId: env('R2_ACCESS_KEY_ID'),
    secretAccessKey: env('R2_SECRET_ACCESS_KEY'),
    service: 's3',
    region: 'auto',
  });
}

const objectUrl = (a: Area, path: string) =>
  `${env('R2_ENDPOINT')}/${env('R2_BUCKET')}/${env('R2_PREFIX')}${a}/${path}`;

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
  return `${env('FILES_BASE_URL')}/o/${env('R2_PREFIX')}${a}/${path}${s.search}`;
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
      const list = paths(body.paths, 200);
      const { data, error } = await db.rpc('readable_content_objects', { p_paths: list });
      if (error) throw new HttpError(401, 'unauthorized');
      const readable = (data ?? []) as string[];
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

    default:
      throw new HttpError(400, 'unknown_action');
  }
});

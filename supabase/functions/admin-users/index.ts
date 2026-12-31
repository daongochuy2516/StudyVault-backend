// Edge Function `admin-users` (P1-06): tạo / khoá / xoá tài khoản bằng service_role.
// Người gọi phải là admin (is_admin() tính bằng chính JWT của họ). Luật "không hạ / khoá / xoá
// admin cuối cùng" nằm ở trigger protect_profile_fields, áp cả cho service_role.
//
// POST { action: 'list' }
// POST { action: 'create', email, password, display_name, role }
// POST { action: 'update', id, role?, disabled?, display_name? }
// POST { action: 'reset-password', id, password }
// POST { action: 'confirm-email', id }                 → xác nhận email hộ, giữ nguyên mật khẩu (D-70)
// POST { action: 'delete', id }
// POST { action: 'capabilities' }                     → { smtp } (P6-06, D-48)
// POST { action: 'health' }                           → { ok, latencyMs, smtp } (P6-23, D-47)
// POST { action: 'invite', email, display_name, role, space_id?, delivery? }
// POST { action: 'send-link', email, delivery? }       → gửi lại / lấy lại liên kết đặt mật khẩu
//   chỉ cho tài khoản còn chờ kích hoạt (sv_welcome hoặc chưa đăng nhập lần nào), không cho admin
//   delivery 'email' (cần SMTP_CONFIGURED=true) → { delivery: 'email' }
//   delivery 'link'                             → { delivery: 'link', link } để admin tự gửi
//   link = <app>/auth/confirm?token_hash=…&type=recovery&email=… (10 §4b): app hiện email đích,
//   chỉ gọi verifyOtp sau khi người nhận bấm xác nhận, rồi so email với tài khoản vừa đăng nhập;
//   không dùng action_link của GoTrue (mở là đăng nhập ngay).
import {
  callerClient,
  listedOrigin,
  HttpError,
  json,
  readJson,
  serve,
  serviceClient,
} from '../_shared/http.ts';
import { r2Client } from '../_shared/r2.ts';

const ROLES = ['member', 'editor', 'admin'] as const;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
// Khoá = ban rất dài trong Auth + profiles.disabled (is_account() mất quyền ngay cả khi JWT còn hạn).
const BAN_FOREVER = '876000h';
const EMAIL = /^[^@\s]+@[^@\s]+\.[^@\s]+$/;
// Chủ dự án đặt SMTP_CONFIGURED=true trong env của edge-functions khi GoTrue đã có SMTP thật
// (checklist trong deployment-and-ops). Chưa đặt: chỉ cho lấy liên kết để admin tự gửi.
const SMTP_CONFIGURED = Deno.env.get('SMTP_CONFIGURED') === 'true';
const DEFAULT_SITE = (
  Deno.env.get('STUDYVAULT_SITE_URL') ?? 'https://studyvault.daongochuy.qzz.io'
).replace(/\/+$/, '');

function str(v: unknown, code: string, max = 200): string {
  if (typeof v !== 'string' || v.trim() === '' || v.length > max) throw new HttpError(400, code);
  return v.trim();
}
function password(v: unknown): string {
  if (typeof v !== 'string' || v.length < 8 || v.length > 72)
    throw new HttpError(400, 'weak_password');
  return v;
}
function id(v: unknown): string {
  if (typeof v !== 'string' || !UUID.test(v)) throw new HttpError(400, 'invalid_id');
  return v;
}
function email(v: unknown): string {
  const e = str(v, 'invalid_email', 254).toLowerCase();
  if (!EMAIL.test(e)) throw new HttpError(400, 'invalid_email');
  return e;
}
function delivery(v: unknown): 'email' | 'link' {
  const d = v ?? (SMTP_CONFIGURED ? 'email' : 'link');
  if (d !== 'email' && d !== 'link') throw new HttpError(400, 'invalid_delivery');
  if (d === 'email' && !SMTP_CONFIGURED) throw new HttpError(409, 'smtp_not_configured');
  return d;
}
/** Gốc của app mà liên kết trỏ về. Thư gửi thẳng cho người được mời luôn về tên miền chính
 *  (STUDYVAULT_SITE_URL): admin mời từ `npm run dev` hay Deploy Preview không được gửi cho người
 *  thật một liên kết về localhost / bản xem trước. Liên kết "tự gửi" thì admin thấy trước khi gửi,
 *  nên theo frontend đang gọi, nhưng chỉ khi origin nằm đúng trong STUDYVAULT_ALLOWED_ORIGINS:
 *  token đi thẳng tới <origin>/auth/confirm, không còn qua allow list của GoTrue, nên Deploy Preview
 *  (dựng được từ PR của người ngoài) về tên miền chính. */
function appBase(req: Request, how: 'email' | 'link'): string {
  const origin = how === 'link' ? listedOrigin(req) : undefined;
  return origin ?? DEFAULT_SITE;
}

/** Loại token GoTrue (`verification_type` của generateLink) mà trang /auth/confirm nhận. */
const LINK_TYPES = new Set(['recovery', 'invite', 'magiclink', 'signup', 'email_change']);
const TOKEN_HASH = /^[A-Za-z0-9_-]{6,256}$/;

/**
 * Liên kết "tự gửi" (10 §4b, D-58): về trang /auth/confirm của app, mang `token_hash` + `type` +
 * `email` (email đích: app hiện trước khi bấm, so với tài khoản sau verifyOtp; thiếu thì app không
 * nhận link).
 * Không dùng `action_link` (…/auth/v1/verify?token=…): mở là GoTrue đổi token thành phiên ngay,
 * rồi chuyển về app kèm `#access_token` (app không đọc nữa). Trang /auth/confirm chỉ gọi
 * `verifyOtp` khi người nhận bấm nút, và không âm thầm thay phiên đang có.
 */
export function appConfirmLink(
  base: string,
  properties: { hashed_token?: unknown; verification_type?: unknown } | null | undefined,
  to: string,
): string {
  const hash = properties?.hashed_token;
  if (typeof hash !== 'string' || !TOKEN_HASH.test(hash)) throw new HttpError(500, 'internal');
  const raw = properties?.verification_type;
  const type = typeof raw === 'string' && LINK_TYPES.has(raw) ? raw : 'recovery';
  const params = new URLSearchParams({ token_hash: hash, type, email: to });
  return `${base.replace(/\/+$/, '')}/auth/confirm?${params.toString()}`;
}

function role(v: unknown): (typeof ROLES)[number] {
  if (!ROLES.includes(v as (typeof ROLES)[number])) throw new HttpError(400, 'invalid_role');
  return v as (typeof ROLES)[number];
}

/** Lỗi Postgres từ trigger (last_admin…) đi qua GoTrue / PostgREST: dịch thành mã ngắn. */
function dbError(e: { message?: string } | null): never {
  const msg = e?.message ?? '';
  if (msg.includes('last_admin')) throw new HttpError(409, 'last_admin');
  if (/already (been )?registered|already exists/i.test(msg))
    throw new HttpError(409, 'email_exists');
  const status = (e as { status?: number } | null)?.status;
  if (status === 429 || /rate limit|you can only request/i.test(msg))
    throw new HttpError(429, 'rate_limited');
  if (status === 404 || /user not found/i.test(msg)) throw new HttpError(404, 'user_not_found');
  console.error('[admin-users]', msg);
  throw new HttpError(500, 'internal');
}

/** sub của JWT người gọi. Chỉ dùng sau khi is_admin() trả true: PostgREST đã kiểm chữ ký của chính
 *  token này, nên sub là admin thật. */
function callerId(req: Request): string | null {
  const auth = req.headers.get('authorization') ?? '';
  const part = (auth.startsWith('Bearer ') ? auth.slice(7).trim() : '').split('.')[1];
  if (!part) return null;
  try {
    const b64 = part.replace(/-/g, '+').replace(/_/g, '/');
    const claims = JSON.parse(atob(b64.padEnd(Math.ceil(b64.length / 4) * 4, '=')));
    return typeof claims?.sub === 'string' && UUID.test(claims.sub) ? claims.sub : null;
  } catch {
    return null;
  }
}

/** service_role kèm header x-sv-actor: trigger nhật ký (017_audit, D-43) ghi đúng admin đang thao
 *  tác thay vì "Hệ thống". Postgres chỉ tin header này khi claim role là service_role và người đó
 *  là admin đang hoạt động (audit_actor), nên client thường có gửi cũng vô ích. */
function auditedServiceClient(actor: string | null) {
  return serviceClient(actor ? { 'x-sv-actor': actor } : undefined);
}

type Svc = ReturnType<typeof serviceClient>;

/** Ghi nhật ký cho thao tác trong schema auth, nơi trigger 017 không thấy (032, 033, D-71). Người làm lấy
 *  từ header x-sv-actor của `svc`. Lỗi ở đây không làm hỏng thao tác đã xong. */
async function auditAccount(
  svc: Svc,
  uid: string,
  event: 'confirm_email' | 'password_reset' | 'create' | 'invite',
) {
  const { error } = await svc.rpc('audit_account_event', { p_user: uid, p_event: event });
  if (error) console.warn('[admin-users] audit_account_event', error.message);
}

/** Xoá file hình nền của tài khoản vừa bị xoá: 5 key cố định (040, D-78; khớp vùng `wallpaper` của
 *  function files). Lỗi ở đây không làm hỏng thao tác đã xong, chỉ để lại tối đa 5 file mồ côi; R2
 *  treo hay lỗi liên tục (aws4fetch tự thử lại) thì thôi sau 5 giây, admin không phải đợi. */
async function deleteWallpaperFiles(uid: string) {
  const env = (k: string) => Deno.env.get(k) ?? '';
  const [endpoint, bucket, prefix] = [env('R2_ENDPOINT'), env('R2_BUCKET'), env('R2_PREFIX')];
  if (!endpoint || !bucket || !prefix) return;
  try {
    const client = r2Client(env('R2_ACCESS_KEY_ID'), env('R2_SECRET_ACCESS_KEY'));
    const base = `${endpoint}/${bucket}/${prefix}content/_wallpapers/${uid.toLowerCase()}`;
    const signal = AbortSignal.timeout(5000);
    await Promise.all(
      [1, 2, 3, 4, 5].map(async (slot) => {
        const res = await client.fetch(`${base}/${slot}`, { method: 'DELETE', signal });
        await res.body?.cancel();
        if (!res.ok && res.status !== 404) throw new Error(`R2 ${res.status}`);
      }),
    );
  } catch (e) {
    console.warn('[admin-users] deleteWallpaperFiles', e instanceof Error ? e.message : e);
  }
}

/** Tài khoản đã xác nhận email chưa (đọc trước khi sửa, để nhật ký chỉ ghi khi thật sự đổi). */
async function isEmailConfirmed(svc: Svc, uid: string): Promise<boolean> {
  const { data, error } = await svc.auth.admin.getUserById(uid);
  if (error) dbError(error);
  return Boolean(data.user?.email_confirmed_at);
}

/** Liên kết đặt mật khẩu (loại recovery): gửi email qua GoTrue hoặc trả về để copy. Cả hai đều
 *  về /auth/confirm của app (mẫu thư recovery dựng link từ `{{ .TokenHash }}`); app thấy
 *  `sv_welcome` thì đưa sang /welcome. `redirectTo` (/welcome) chỉ còn là `{{ .RedirectTo }}`.
 *  Lỗi gửi email trả về mã thay vì ném, để `invite` lùi về liên kết khi tài khoản đã tạo xong. */
async function welcomeLink(
  svc: Svc,
  req: Request,
  to: string,
  how: 'email' | 'link',
): Promise<{ delivery: 'email' } | { delivery: 'link'; link: string }> {
  const base = appBase(req, how);
  const redirectTo = `${base}/welcome`;
  if (how === 'email') {
    // Gọi bằng service_role nên GoTrue bỏ qua captcha; vẫn chịu giới hạn gửi email của GoTrue.
    const { error } = await svc.auth.resetPasswordForEmail(to, { redirectTo });
    if (error) dbError(error);
    return { delivery: 'email' };
  }
  const { data, error } = await svc.auth.admin.generateLink({
    type: 'recovery',
    email: to,
    options: { redirectTo },
  });
  if (error) dbError(error);
  return { delivery: 'link', link: appConfirmLink(base, data.properties, to) };
}

/** Tìm tài khoản theo email (Auth admin API không có tra cứu theo email; số tài khoản nhỏ). */
async function findUserByEmail(svc: Svc, to: string) {
  for (let page = 1; page <= 20; page++) {
    const { data, error } = await svc.auth.admin.listUsers({ page, perPage: 500 });
    if (error) dbError(error);
    const found = data.users.find((u) => (u.email ?? '').toLowerCase() === to);
    if (found) return found;
    if (data.users.length < 500) break;
  }
  throw new HttpError(404, 'user_not_found');
}

/**
 * `send-link` chỉ dành cho người còn chờ kích hoạt: còn cờ sv_welcome (được mời, chưa đặt mật khẩu)
 * hoặc chưa đăng nhập lần nào. Tài khoản đang dùng thì không: liên kết đăng nhập được mà không đổi
 * mật khẩu, admin sẽ lặng lẽ vào được tài khoản người khác. Không bao giờ cho tài khoản admin.
 */
function isPendingInvite(
  user: { last_sign_in_at?: string | null; user_metadata?: Record<string, unknown> | null },
  profileRole: string | null | undefined,
): boolean {
  if (profileRole === 'admin') return false;
  return user.user_metadata?.sv_welcome === true || !user.last_sign_in_at;
}

serve('admin-users', async (req) => {
  const body = await readJson(req);
  const caller = callerClient(req);
  const { data: isAdmin, error: authError } = await caller.rpc('is_admin');
  if (authError) throw new HttpError(401, 'unauthorized');
  if (isAdmin !== true) throw new HttpError(403, 'forbidden');
  const actor = callerId(req);
  const svc = auditedServiceClient(actor);

  switch (body.action) {
    case 'list': {
      const users: Array<Record<string, unknown>> = [];
      for (let page = 1; page <= 20; page++) {
        const { data, error } = await svc.auth.admin.listUsers({ page, perPage: 500 });
        if (error) dbError(error);
        users.push(...data.users.filter((u) => !u.is_anonymous));
        if (data.users.length < 500) break;
      }
      const { data: profiles, error } = await svc
        .from('profiles')
        .select('id, display_name, role, disabled, last_seen_at, created_at');
      if (error) dbError(error);
      const { data: redemptions } = await svc.from('invite_redemptions').select('user_id, code');
      const byId = new Map((profiles ?? []).map((p) => [p.id, p]));
      const codes = new Map((redemptions ?? []).map((r) => [r.user_id, r.code]));
      return json(req, {
        users: users
          .filter((u) => byId.has(u.id as string))
          .map((u) => {
            const p = byId.get(u.id as string)!;
            return {
              id: u.id,
              email: u.email ?? null,
              display_name: p.display_name,
              role: p.role,
              disabled: p.disabled,
              created_at: p.created_at,
              last_seen_at: p.last_seen_at,
              last_sign_in_at: u.last_sign_in_at ?? null,
              email_confirmed: Boolean(u.email_confirmed_at),
              invite_code: codes.get(u.id as string) ?? null,
            };
          }),
      });
    }

    case 'create': {
      const email = str(body.email, 'invalid_email', 254).toLowerCase();
      if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email)) throw new HttpError(400, 'invalid_email');
      const r = role(body.role ?? 'member');
      const { data, error } = await svc.auth.admin.createUser({
        email,
        password: password(body.password),
        email_confirm: true,
        user_metadata: { display_name: str(body.display_name, 'invalid_name', 80) },
        // Client không ghi được app_metadata: trigger handle_new_user dựa vào đây để cho qua.
        app_metadata: { provisioned_by: 'admin', initial_role: r === 'admin' ? 'member' : r },
      });
      if (error) dbError(error);
      // Trước khi phong admin: lần đổi vai trò có dòng nhật ký riêng (trigger profiles).
      await auditAccount(svc, data.user.id, 'create');
      if (r === 'admin') {
        const { error: e2 } = await svc
          .from('profiles')
          .update({ role: 'admin' })
          .eq('id', data.user.id);
        if (e2) dbError(e2);
      }
      return json(req, { id: data.user.id });
    }

    case 'update': {
      const uid = id(body.id);
      const patch: Record<string, unknown> = {};
      if (body.role !== undefined) patch.role = role(body.role);
      if (body.disabled !== undefined) {
        if (typeof body.disabled !== 'boolean') throw new HttpError(400, 'invalid_disabled');
        patch.disabled = body.disabled;
      }
      if (body.display_name !== undefined)
        patch.display_name = str(body.display_name, 'invalid_name', 80);
      if (Object.keys(patch).length === 0) throw new HttpError(400, 'nothing_to_update');
      // Profile trước: trigger chặn hạ / khoá admin cuối cùng thì dừng luôn, chưa ban.
      const { error } = await svc.from('profiles').update(patch).eq('id', uid);
      if (error) dbError(error);
      if (typeof patch.disabled === 'boolean') {
        const { error: e2 } = await svc.auth.admin.updateUserById(uid, {
          ban_duration: patch.disabled ? BAN_FOREVER : 'none',
        });
        if (e2) dbError(e2);
      }
      return json(req, { ok: true });
    }

    case 'reset-password': {
      const uid = id(body.id);
      const next = password(body.password);
      const confirmed = await isEmailConfirmed(svc, uid);
      const { error } = await svc.auth.admin.updateUserById(uid, {
        password: next,
        // Đổi mật khẩu làm GoTrue xoá token xác nhận đang chờ: không xác nhận luôn thì người đăng ký
        // chưa bấm link trong thư có mật khẩu mới vẫn bị chặn (email_not_confirmed) (D-70).
        email_confirm: true,
        // Người được mời chưa tự đặt mật khẩu mà admin đặt hộ: bỏ cờ chờ, frontend thôi bắt về /welcome.
        user_metadata: { sv_welcome: null },
      });
      if (error) dbError(error);
      await auditAccount(svc, uid, 'password_reset');
      if (!confirmed) await auditAccount(svc, uid, 'confirm_email');
      return json(req, { ok: true });
    }

    // Người tự đăng ký chưa bấm link trong thư: admin bảo đảm email đúng chủ, mật khẩu giữ nguyên.
    case 'confirm-email': {
      const uid = id(body.id);
      // Đã xác nhận rồi (hai admin cùng bấm, người dùng vừa bấm link): giữ giờ xác nhận cũ, không ghi.
      if (await isEmailConfirmed(svc, uid)) return json(req, { ok: true });
      const { error } = await svc.auth.admin.updateUserById(uid, { email_confirm: true });
      if (error) dbError(error);
      await auditAccount(svc, uid, 'confirm_email');
      return json(req, { ok: true });
    }

    case 'delete': {
      const uid = id(body.id);
      // GoTrue nuốt lỗi của trigger protect_profile_fields (xoá cascade sang profiles) thành
      // "Database error deleting user" chung chung, nên kiểm trước để trả last_admin rõ ràng.
      // Trigger vẫn là chốt chặn thật (có khoá advisory chống hai lệnh xoá chạy song song).
      const { data: target, error: e1 } = await svc
        .from('profiles')
        .select('role, disabled')
        .eq('id', uid)
        .maybeSingle();
      if (e1) dbError(e1);
      if (target?.role === 'admin' && target.disabled === false) {
        const { count, error: e2 } = await svc
          .from('profiles')
          .select('id', { count: 'exact', head: true })
          .eq('role', 'admin')
          .eq('disabled', false)
          .neq('id', uid);
        if (e2) dbError(e2);
        if (!count) throw new HttpError(409, 'last_admin');
      }
      const { error } = await svc.auth.admin.deleteUser(uid);
      if (error) dbError(error);
      // GoTrue xoá trong giao dịch riêng, không có header: gắn admin vào các dòng nhật ký của lần xoá
      // đó (017_audit). Lỗi ở đây (017 chưa chạy…) không làm hỏng thao tác đã xong.
      if (actor) {
        const { error: e3 } = await svc.rpc('audit_attribute_account_delete', {
          p_actor: actor,
          p_user: uid,
        });
        if (e3) console.warn('[admin-users] audit_attribute_account_delete', e3.message);
      }
      await deleteWallpaperFiles(uid);
      return json(req, { ok: true });
    }

    case 'capabilities':
      return json(req, { smtp: SMTP_CONFIGURED });

    // Trang tình trạng (P6-23, D-47): Edge Function chạy, service_role gọi được Auth admin API.
    // Lỗi Auth trả ok: false (không ném) để trang hiện độ trễ; không trả chi tiết lỗi.
    case 'health': {
      const started = Date.now();
      try {
        const { error } = await svc.auth.admin.listUsers({ page: 1, perPage: 1 });
        const latencyMs = Date.now() - started;
        if (error) return json(req, { ok: false, latencyMs, smtp: SMTP_CONFIGURED, error: 'auth' });
        return json(req, { ok: true, latencyMs, smtp: SMTP_CONFIGURED });
      } catch {
        return json(req, {
          ok: false,
          latencyMs: Date.now() - started,
          smtp: SMTP_CONFIGURED,
          error: 'auth',
        });
      }
    }

    case 'invite': {
      // Đường "admin cấp" (D-18): app_metadata.provisioned_by nên handle_new_user cho qua mà không
      // cần mã mời, chạy được cả khi tạm dừng đăng ký. Không đặt mật khẩu: người được mời tự đặt ở
      // /welcome qua liên kết. user_metadata.sv_welcome: mẫu email chọn lời "mời", frontend
      // bắt về /welcome cho tới khi đặt mật khẩu (D-48).
      const to = email(body.email);
      const name = str(body.display_name, 'invalid_name', 80);
      // Không mời thẳng làm admin: lộ liên kết = lộ quyền admin. Phong admin sau ở danh sách.
      const r = role(body.role ?? 'member');
      if (r === 'admin') throw new HttpError(400, 'invalid_role');
      const how = delivery(body.delivery);
      const spaceId = body.space_id == null ? null : id(body.space_id);
      if (spaceId) {
        // Kiểm trước khi tạo tài khoản để không gian sai không để lại tài khoản mồ côi.
        // select('*'): 015_trash thêm spaces.deleted_at; trước khi 015 chạy cột chưa có, chọn tên cột
        // cụ thể sẽ lỗi. Không gian trong thùng rác coi như không có.
        const { data: space, error } = await svc
          .from('spaces')
          .select('*')
          .eq('id', spaceId)
          .maybeSingle();
        if (error) dbError(error);
        if (!space || (space as { deleted_at?: string | null }).deleted_at)
          throw new HttpError(404, 'not_found');
      }
      const { data, error } = await svc.auth.admin.createUser({
        email: to,
        email_confirm: true,
        user_metadata: { display_name: name, sv_welcome: true },
        app_metadata: { provisioned_by: 'admin', initial_role: r },
      });
      if (error) dbError(error);
      const uid = data.user.id;
      try {
        if (spaceId) {
          const { error: e3 } = await svc
            .from('space_members')
            .upsert(
              { space_id: spaceId, user_id: uid, role: 'viewer' },
              { onConflict: 'space_id,user_id', ignoreDuplicates: true },
            );
          if (e3) dbError(e3);
        }
      } catch (e) {
        // Chưa gửi gì cho ai: gỡ tài khoản vừa tạo để admin thử lại sạch sẽ.
        await svc.auth.admin.deleteUser(uid).catch(() => undefined);
        throw e;
      }
      await auditAccount(svc, uid, 'invite');
      try {
        return json(req, { id: uid, ...(await welcomeLink(svc, req, to, how)) });
      } catch (e) {
        // Tài khoản đã có; gửi email hỏng (giới hạn gửi, SMTP lỗi) thì đưa liên kết để admin tự gửi.
        if (how !== 'email') throw e;
        const code = e instanceof HttpError ? e.code : 'email_failed';
        const fallback = await welcomeLink(svc, req, to, 'link');
        return json(req, { id: uid, ...fallback, email_error: code });
      }
    }

    case 'send-link': {
      // Liên kết recovery hết hạn sau GOTRUE_MAILER_OTP_EXP (mặc định 1 giờ): admin lấy lại cái mới.
      const to = email(body.email);
      const how = delivery(body.delivery);
      const user = await findUserByEmail(svc, to);
      const { data: profile, error } = await svc
        .from('profiles')
        .select('role')
        .eq('id', user.id)
        .maybeSingle();
      if (error) dbError(error);
      if (!isPendingInvite(user, profile?.role)) throw new HttpError(409, 'not_pending');
      return json(req, await welcomeLink(svc, req, to, how));
    }

    default:
      throw new HttpError(400, 'unknown_action');
  }
});

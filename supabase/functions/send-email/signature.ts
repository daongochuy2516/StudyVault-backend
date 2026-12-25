// Chữ ký Standard Webhooks mà GoTrue gắn vào hook: HMAC-SHA256 của `<id>.<timestamp>.<body>`.

const TOLERANCE_S = 300;

/** `v1,whsec_<base64>`, nhiều khoá cách nhau bằng "|" (lúc xoay khoá), như GOTRUE_HOOK_*_SECRETS. */
function secretKeys(secrets: string): Array<Uint8Array<ArrayBuffer>> {
  return secrets
    .split('|')
    .filter((s) => s.startsWith('v1,whsec_'))
    .map((s) => decodeBase64(s.slice('v1,whsec_'.length)))
    .filter((k) => k !== null && k.length >= 24) as Array<Uint8Array<ArrayBuffer>>;
}

function decodeBase64(s: string): Uint8Array<ArrayBuffer> | null {
  try {
    return Uint8Array.from(atob(s), (c) => c.charCodeAt(0));
  } catch {
    return null;
  }
}

export async function verifySignature(
  headers: Headers,
  body: string,
  secrets: string,
  now = Date.now(),
): Promise<boolean> {
  const id = headers.get('webhook-id') ?? '';
  const timestamp = headers.get('webhook-timestamp') ?? '';
  if (!id || !/^\d{1,12}$/.test(timestamp)) return false;
  if (Math.abs(now / 1000 - Number(timestamp)) > TOLERANCE_S) return false;

  // GoTrue nối nhiều chữ ký bằng ", ", chuẩn Standard Webhooks bằng khoảng trắng: nhận cả hai.
  const signatures = Array.from(
    (headers.get('webhook-signature') ?? '').matchAll(/v1,([A-Za-z0-9+/]{43}=)/g),
    (m) => decodeBase64(m[1]),
  ).slice(0, 5);
  const signed = new TextEncoder().encode(`${id}.${timestamp}.${body}`);
  for (const raw of secretKeys(secrets)) {
    const key = await crypto.subtle.importKey(
      'raw',
      raw,
      { name: 'HMAC', hash: 'SHA-256' },
      false,
      ['verify'],
    );
    for (const signature of signatures) {
      if (signature && (await crypto.subtle.verify('HMAC', key, signature, signed))) return true;
    }
  }
  return false;
}

// Client S3 của R2 cho Edge Function (D-28). Tách riêng để test Vitest thay được (Node không nạp
// được specifier npm: của Deno).
import { AwsClient } from 'npm:aws4fetch@1';

export function r2Client(accessKeyId: string, secretAccessKey: string): AwsClient {
  return new AwsClient({ accessKeyId, secretAccessKey, service: 's3', region: 'auto' });
}

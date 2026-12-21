// Worker stvfiles (D-28): đứng trước bucket R2 được cấp.
// - /o/<key>?X-Amz-...  chuyển tiếp URL R2 đã ký sẵn (Edge Function `files` trên VPS ký sau khi
//   Postgres cho phép) và gắn CORS: key R2 không có quyền đặt CORS cho bucket.
// - /public/<path>      ảnh công khai (bìa không gian, ảnh site) dưới studyvault/public/, cache dài.
// Giá trị bí mật (endpoint, bucket, key) đặt bằng `cf workers secrets update`, không nằm trong repo.
import { bindings, defineConfig } from 'cf/config';

export default defineConfig({
  worker: {
    name: 'studyvault-files',
    entrypoint: './src/index.ts',
    compatibilityDate: '2026-12-01',
    workersDev: false,
    domains: ['stvfiles.daongochuy.qzz.io'],
    observability: { enabled: true, redactQueryString: true },
    env: {
      R2_PREFIX: bindings.text('studyvault/'),
      ALLOWED_ORIGINS: bindings.text(
        'https://studyvault.daongochuy.qzz.io,https://studyvault-441.netlify.app,http://localhost:5173,http://localhost:4173',
      ),
      R2_ENDPOINT: bindings.secret(),
      R2_BUCKET: bindings.secret(),
      R2_ACCESS_KEY_ID: bindings.secret(),
      R2_SECRET_ACCESS_KEY: bindings.secret(),
    },
  },
});

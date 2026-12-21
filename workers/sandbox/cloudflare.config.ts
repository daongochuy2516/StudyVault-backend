// Worker stvsandbox (D-31): origin riêng chạy trang HTML tự chứa của mục `html`.
// Chỉ phục vụ một trang /loader tĩnh (không binding, không secret, không lưu gì). Trang loader
// nhận HTML từ app qua postMessage rồi ghi vào iframe con sandbox; CSP riêng cho phép script
// inline của trang nhưng cấm kết nối mạng (connect-src 'none') và chỉ cho app nhúng.
import { bindings, defineConfig } from 'cf/config';

export default defineConfig({
  worker: {
    name: 'studyvault-sandbox',
    entrypoint: './src/index.ts',
    compatibilityDate: '2026-12-01',
    workersDev: false,
    domains: ['stvsandbox.daongochuy.qzz.io'],
    observability: { enabled: true, redactQueryString: true },
    env: {
      // Origin của app được nhúng loader và gửi HTML. Deploy Preview Netlify khớp bằng mẫu trong code.
      ALLOWED_PARENT_ORIGINS: bindings.text(
        'https://studyvault.daongochuy.qzz.io,https://studyvault-441.netlify.app,http://localhost:5173,http://localhost:4173',
      ),
    },
  },
});

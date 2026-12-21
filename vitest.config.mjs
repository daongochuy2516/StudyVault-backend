import { defineConfig } from 'vitest/config';

// Test chạy bằng Node, không cần Supabase: Edge Function (thay _shared/http.ts bằng bản giả) và
// Worker sandbox. Test SQL (pgTAP) chạy bằng `npm run test:db`.
export default defineConfig({
  test: {
    environment: 'jsdom',
    include: ['tests/**/*.test.ts', 'workers/sandbox/src/**/*.test.ts'],
  },
});

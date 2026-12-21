// Chạy Vitest với thư mục làm việc có ổ đĩa viết hoa.
// Windows: mở dự án bằng VS Code / Git Bash cho cwd dạng d:\ (chữ thường); Vitest khi đó nạp
// hai bản module 'vitest' (d:/ và D:/) → "Vitest failed to find the current suite", 0 test.
// Đổi cwd trong config không kịp vì vitest đã được nạp trước, nên phải đổi trước khi khởi động.
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const upperDrive = (path) =>
  process.platform === 'win32' && /^[a-z]:/.test(path)
    ? path[0].toUpperCase() + path.slice(1)
    : path;

const cwd = upperDrive(process.cwd());
// Đường dẫn tới vitest cũng phải viết hoa, nếu không chính vitest bị nạp ở d:/.
const bin = upperDrive(
  fileURLToPath(new URL('../node_modules/vitest/vitest.mjs', import.meta.url)),
);
const result = spawnSync(process.execPath, [bin, ...process.argv.slice(2)], {
  cwd,
  stdio: 'inherit',
});
process.exit(result.status ?? 1);

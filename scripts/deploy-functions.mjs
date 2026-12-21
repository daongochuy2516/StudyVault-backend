// Đưa Edge Function lên Supabase self-host (D-24) qua SSH.
//
//   npm run functions:deploy              chép mọi function trong supabase/functions/ (+ _shared)
//                                         và lớp phủ docker-compose.studyvault.yml, rồi tạo lại
//                                         container functions để nạp code và biến môi trường mới
//   npm run functions:deploy -- files     chỉ chép function `files` (+ _shared)
//
// Cần SUPABASE_SSH (và SUPABASE_SSH_KEY) trong .env.local. Không đụng tới function mẫu `main`
// (router của edge-runtime) trên VPS.
import { spawnSync } from 'node:child_process';
import { existsSync, readdirSync, readFileSync } from 'node:fs';

if (existsSync('.env.local')) process.loadEnvFile('.env.local');

const host = process.env.SUPABASE_SSH;
const projectDir =
  process.env.SUPABASE_PROJECT_DIR || '/home/ubuntu/workspace/studyvault/supabase-project';
const FUNCTIONS_DIR = 'supabase/functions';

function fail(message) {
  console.error(message);
  process.exit(1);
}

if (!host) fail('Thiếu SUPABASE_SSH (ví dụ ubuntu@<ip VPS>). Đặt trong .env.local.');
if (!/^[\w./-]+$/.test(projectDir)) fail('SUPABASE_PROJECT_DIR không hợp lệ.');

const all = readdirSync(FUNCTIONS_DIR, { withFileTypes: true })
  .filter((d) => d.isDirectory() && !d.name.startsWith('_') && d.name !== 'main')
  .map((d) => d.name);
const wanted = process.argv.slice(2);
const names = wanted.length ? wanted : all;
const unknown = names.filter((n) => !all.includes(n));
if (unknown.length) fail(`Không có function: ${unknown.join(', ')}`);

const keyArgs = process.env.SUPABASE_SSH_KEY ? ['-i', process.env.SUPABASE_SSH_KEY] : [];
const sshArgs = [...keyArgs, '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=15', host];

// Đóng gói bằng tar (có sẵn trên Windows 10+ và Linux), giải nén thẳng vào volumes/functions.
const tar = spawnSync('tar', ['-cf', '-', '-C', FUNCTIONS_DIR, '_shared', ...names], {
  maxBuffer: 64 * 1024 * 1024,
});
if (tar.status !== 0) fail(`tar lỗi: ${tar.stderr}`);

const dirs = ['_shared', ...names].map((n) => `volumes/functions/${n}`).join(' ');
const remote = [
  'set -e',
  `cd ${projectDir}`,
  `rm -rf ${dirs}`,
  'tar -xf - -C volumes/functions',
  `echo "Đã chép: ${names.join(', ')}"`,
].join(' && ');
const copy = spawnSync('ssh', [...sshArgs, remote], {
  input: tar.stdout,
  stdio: ['pipe', 'inherit', 'inherit'],
});
if (copy.status !== 0) fail('Chép function lên VPS lỗi.');

// Lớp phủ compose (biến môi trường của functions) rồi tạo lại container.
const overlay = spawnSync(
  'ssh',
  [...sshArgs, `cat > ${projectDir}/docker-compose.studyvault.yml`],
  {
    input: readFileSync('supabase/selfhost/docker-compose.studyvault.yml'),
    stdio: ['pipe', 'inherit', 'inherit'],
  },
);
if (overlay.status !== 0) fail('Chép docker-compose.studyvault.yml lỗi.');

const up = spawnSync(
  'ssh',
  [
    ...sshArgs,
    `cd ${projectDir} && docker compose up -d --no-deps --force-recreate functions 2>&1 | tail -3`,
  ],
  { stdio: 'inherit' },
);
if (up.status !== 0) fail('Tạo lại container functions lỗi.');

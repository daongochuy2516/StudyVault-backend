// Thao tác DB prod (Supabase self-host, D-24) qua SSH, không cần Docker ở máy dev (D-27).
//
//   npm run db -- status              file migration nào đã chạy, file nào còn chờ
//   npm run db -- migrate             sao lưu rồi chạy các file còn chờ, mỗi file một transaction
//   npm run db -- migrate --no-backup bỏ qua bước sao lưu (chỉ khi vừa sao lưu xong)
//   npm run db -- sql "select 1"      chạy câu lệnh SQL một dòng (một transaction, dừng ở lỗi đầu tiên)
//   ... | npm run db -- sql -         SQL nhiều dòng qua stdin (npm trên Windows cắt tham số ở dấu xuống dòng)
//   npm run db -- file đường/dẫn.sql  chạy một file SQL bất kỳ (một transaction)
//   sql / file --no-transaction ...   cho lệnh không chạy được trong transaction (VACUUM, CONCURRENTLY)
//
// Cần SUPABASE_SSH (và SUPABASE_SSH_KEY nếu khoá không ở ~/.ssh) trong .env.local.
// Chạy bằng role postgres, giống SQL Editor của bản cloud và giống CI (supabase db start).
// Mật khẩu Postgres đọc từ .env trên VPS, không bao giờ qua máy dev.
import { spawnSync } from 'node:child_process';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { basename, join } from 'node:path';

if (existsSync('.env.local')) process.loadEnvFile('.env.local');

const host = process.env.SUPABASE_SSH;
const projectDir =
  process.env.SUPABASE_PROJECT_DIR || '/home/ubuntu/workspace/studyvault/supabase-project';
const container = process.env.SUPABASE_DB_CONTAINER || 'supabase-db';
const MIGRATIONS_DIR = 'supabase/migrations';

function fail(message) {
  console.error(message);
  process.exit(1);
}

if (!host) fail('Thiếu SUPABASE_SSH (ví dụ ubuntu@<ip VPS>). Đặt trong .env.local.');
if (!/^[\w./-]+$/.test(projectDir)) fail('SUPABASE_PROJECT_DIR không hợp lệ.');
if (!/^[\w.-]+$/.test(container)) fail('SUPABASE_DB_CONTAINER không hợp lệ.');

const keyArgs = process.env.SUPABASE_SSH_KEY ? ['-i', process.env.SUPABASE_SSH_KEY] : [];
const sshArgs = [...keyArgs, '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=15', host];

// psql trong container DB; SQL đi vào qua stdin nên không phải lo dấu nháy.
function psql(sql, { extra = [], capture = false } = {}) {
  const remote = [
    `cd ${projectDir} &&`,
    `PGPASSWORD="$(grep '^POSTGRES_PASSWORD=' .env | cut -d= -f2-)"`,
    `docker exec -i -e PGPASSWORD -e PGCLIENTENCODING=UTF8 ${container}`,
    'psql -h 127.0.0.1 -U postgres -d postgres -X -q -v ON_ERROR_STOP=1',
    ...extra,
  ].join(' ');
  const result = spawnSync('ssh', [...sshArgs, remote], {
    input: sql,
    encoding: 'utf8',
    stdio: ['pipe', capture ? 'pipe' : 'inherit', 'inherit'],
    maxBuffer: 64 * 1024 * 1024,
  });
  if (result.error) fail(result.error.message);
  return result;
}

function appliedMigrations() {
  const sql = [
    "select to_regclass('public.app_migrations') is not null as has_table \\gset",
    '\\if :has_table',
    'select id from public.app_migrations order by id;',
    '\\endif',
  ].join('\n');
  const result = psql(sql, { extra: ['-At'], capture: true });
  if (result.status !== 0) fail('Không đọc được public.app_migrations.');
  return new Set(
    result.stdout
      .split('\n')
      .map((line) => line.trim())
      .filter(Boolean),
  );
}

// Mọi file .sql trong thư mục phải đúng mẫu NNN_ten.sql (chữ thường, không dấu) và không trùng số,
// nếu không thì báo lỗi thay vì lặng lẽ bỏ qua.
function localMigrations() {
  const names = readdirSync(MIGRATIONS_DIR).filter((name) => /\.sql$/i.test(name));
  const bad = names.filter((name) => !/^\d{3}_[a-z0-9_-]+\.sql$/.test(name));
  if (bad.length)
    fail(`Tên file migration sai mẫu NNN_ten.sql (chữ thường, không dấu): ${bad.join(', ')}`);
  const numbers = names.map((name) => name.slice(0, 3));
  const dup = numbers.filter((n, i) => numbers.indexOf(n) !== i);
  if (dup.length) fail(`Hai file migration trùng số: ${[...new Set(dup)].join(', ')}`);
  return names
    .sort()
    .map((name) => ({ id: basename(name, '.sql'), path: join(MIGRATIONS_DIR, name) }));
}

// Bỏ chú thích và thân hàm $$...$$ để kiểm câu lệnh ở cấp cao nhất của file.
function topLevelSql(body) {
  return body
    .replace(/\$([A-Za-z_]*)\$[\s\S]*?\$\1\$/g, ' ')
    .replace(/\/\*[\s\S]*?\*\//g, ' ')
    .replace(/--[^\n]*/g, ' ');
}

// Lỗi chặn trước khi chạy: file tự mở / đóng transaction, hoặc dùng lệnh không chạy được trong transaction.
function checkMigrationBody(m, body) {
  const top = topLevelSql(body);
  if (/^\s*(begin|start\s+transaction|commit|end|rollback)\s*;/im.test(top))
    fail(
      `${m.path} tự mở / đóng transaction (begin/commit/rollback). Bỏ đi: migrate đã bọc mỗi file trong một transaction.`,
    );
  if (/\bconcurrently\b/i.test(top))
    fail(
      `${m.path} dùng CONCURRENTLY (không chạy được trong transaction). Tách ra, chạy riêng bằng: npm run db -- file --no-transaction <file>`,
    );
  if (!top.includes(`insert into public.app_migrations (id) values ('${m.id}')`))
    fail(
      `${m.path} thiếu dòng ghi sổ: insert into public.app_migrations (id) values ('${m.id}') on conflict (id) do nothing;`,
    );
}

function pendingMigrations() {
  const applied = appliedMigrations();
  const local = localMigrations();
  const unknown = [...applied].filter((id) => !local.some((m) => m.id === id));
  return { applied, local, unknown, pending: local.filter((m) => !applied.has(m.id)) };
}

function status() {
  const { applied, local, unknown, pending } = pendingMigrations();
  for (const m of local) console.log(`${applied.has(m.id) ? '☑' : '☐'} ${m.id}`);
  for (const id of unknown) console.log(`? ${id} (có trên prod, không có file trong repo)`);
  console.log(pending.length ? `Còn ${pending.length} file chờ chạy.` : 'Prod đã chạy hết.');
}

function backup() {
  console.log('Sao lưu trước khi chạy migration...');
  const script =
    process.env.SUPABASE_BACKUP_SCRIPT ||
    projectDir.replace(/\/supabase-project\/?$/, '') + '/backup.sh';
  if (!/^[\w./-]+$/.test(script)) fail('SUPABASE_BACKUP_SCRIPT không hợp lệ.');
  const remote = `sudo PROJECT_DIR=${projectDir} DB_CONTAINER=${container} ${script}`;
  const result = spawnSync('ssh', [...sshArgs, remote], { stdio: 'inherit' });
  if (result.status !== 0)
    fail(`Sao lưu thất bại (${script}), dừng lại. Bỏ qua bằng --no-backup nếu chắc chắn.`);
}

function migrate(args) {
  const { applied, unknown, pending } = pendingMigrations();
  if (unknown.length)
    fail(`Prod có migration không có trong repo: ${unknown.join(', ')}. Kéo code mới về trước.`);
  if (!pending.length) {
    console.log('Prod đã chạy hết, không có gì để làm.');
    return;
  }
  // File mới phải có số lớn hơn mọi file đã chạy (gộp nhánh muộn dễ sinh file chạy sai thứ tự).
  const newest = [...applied].sort().at(-1);
  if (newest && pending[0].id < newest && !args.includes('--allow-out-of-order'))
    fail(
      `${pending[0].id} có số nhỏ hơn ${newest} đã chạy. Đổi số file, hoặc chắc chắn thì thêm --allow-out-of-order.`,
    );
  const bodies = new Map(pending.map((m) => [m.id, readFileSync(m.path, 'utf8')]));
  for (const m of pending) checkMigrationBody(m, bodies.get(m.id));
  if (!args.includes('--no-backup')) backup();
  for (const m of pending) {
    console.log(`Chạy ${m.id}...`);
    // Tự gửi begin / commit (không dùng --single-transaction): mất kết nối giữa chừng thì chưa tới
    // commit, Postgres tự rollback. Trước commit kiểm dòng ghi sổ (D-23) đã có thật, thiếu thì rollback.
    const sql = [
      'begin;',
      bodies.get(m.id),
      ';',
      `do $check$ begin if not exists (select 1 from public.app_migrations where id = '${m.id}') then raise exception 'File ${m.id} chạy xong nhưng không ghi sổ public.app_migrations'; end if; end $check$;`,
      'commit;',
      '',
    ].join('\n');
    const result = psql(sql);
    if (result.status !== 0) fail(`${m.id} lỗi, transaction đã huỷ. Các file sau chưa chạy.`);
    console.log(`☑ ${m.id}`);
  }
  console.log('Xong. Đổi schema thì chạy tiếp: npm run gen:types');
}

const [command, ...args] = process.argv.slice(2);
switch (command) {
  case 'status':
    status();
    break;
  case 'migrate':
    migrate(args);
    break;
  case 'sql':
  case 'file': {
    // --no-transaction: cho lệnh không chạy được trong transaction (VACUUM, CREATE INDEX CONCURRENTLY).
    const noTx = args[0] === '--no-transaction';
    const rest = noTx ? args.slice(1) : args;
    let sql;
    if (command === 'file') {
      if (!rest[0] || !existsSync(rest[0]))
        fail('Dùng: npm run db -- file [--no-transaction] <đường dẫn .sql>');
      sql = readFileSync(rest[0], 'utf8');
    } else if (rest[0] === '-') {
      if (process.stdin.isTTY)
        fail('sql - đọc SQL từ stdin: ví dụ  cat x.sql | npm run db -- sql -');
      sql = readFileSync(0, 'utf8');
    } else {
      sql = rest.join(' ');
    }
    if (!sql.trim()) fail('SQL rỗng, không có gì để chạy.');
    const result = psql(sql, { extra: noTx ? [] : ['--single-transaction'] });
    process.exit(result.status ?? 1);
    break;
  }
  default:
    fail(
      'Dùng: npm run db -- status | migrate [--no-backup] [--allow-out-of-order] | sql [--no-transaction] "<SQL>" | sql - | file [--no-transaction] <đường dẫn .sql>',
    );
}

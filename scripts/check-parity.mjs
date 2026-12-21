// So bộ mẫu chấm chung client/server: khối JSON giữa hai dấu $fixture$ và các ca short_text
// tests.reason(tests.stq(...)) trong supabase/tests/013_srs.test.sql, với bản sao ở repo frontend
// (src/test/fixtures/grade-parity.json, src/test/fixtures/short-text-answers.json).
//
//   npm run check:parity -- <thư mục repo frontend>   (mặc định ./frontend, CI checkout vào đó)
import { readFileSync } from 'node:fs';
import { isDeepStrictEqual } from 'node:util';
import { join } from 'node:path';

const frontend = process.argv[2] ?? 'frontend';
const sql = readFileSync('supabase/tests/013_srs.test.sql', 'utf8');

const block = /\$fixture\$(\[[\s\S]*?\])\$fixture\$/.exec(sql)?.[1];
if (!block) {
  console.error('Không thấy khối $fixture$ trong supabase/tests/013_srs.test.sql');
  process.exit(1);
}
const shortText = Array.from(
  sql.matchAll(/tests\.reason\(tests\.stq\('(\[[^']*\])'[^)]*\)[^,]*,\s*'([^' @]+)/g),
  (m) => ({ answer: JSON.parse(m[1]), expect: m[2] }),
);

const read = (name) => JSON.parse(readFileSync(join(frontend, 'src/test/fixtures', name), 'utf8'));

let failed = false;
for (const [name, expected] of [
  ['grade-parity.json', JSON.parse(block)],
  ['short-text-answers.json', shortText],
]) {
  if (isDeepStrictEqual(read(name), expected)) {
    console.log(`Khớp: ${name} (${expected.length} mẫu)`);
  } else {
    console.error(`Lệch: ${name} của frontend khác supabase/tests/013_srs.test.sql`);
    failed = true;
  }
}
process.exit(failed ? 1 : 0);

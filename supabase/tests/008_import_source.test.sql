-- 008: import_quiz ghi nguồn lần nhập; import_quiz_core không gọi thẳng được.
begin;

create extension if not exists pgtap with schema extensions;

select plan(9);

set constraints auth.on_auth_user_created immediate;

create temp table u (name text primary key, id uuid);
grant select on u to authenticated;
insert into u
select n, gen_random_uuid() from unnest(array['admin', 'member']) n;
insert into auth.users (id, instance_id, aud, role, email, raw_app_meta_data, created_at, updated_at)
select id, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
       name || '@test.local', '{"provisioned_by":"admin"}', now(), now()
from u;
update public.profiles set role = 'admin' where email = 'admin@test.local';
insert into public.spaces (slug, title, visibility) values ('khong-gian-nguon', 'K', 'public');
insert into public.items (space_id, type, slug, title)
select id, 'quiz', 'quiz-nguon', 'Q' from public.spaces where slug = 'khong-gian-nguon';

create temp table p (payload jsonb);
grant select on p to authenticated;
insert into p values ('{"title":"T","language":"vi","sections":[{"key":"p1","title":"Phần 1","description":null,
  "questions":[{"number":1,"type":"single","stem_md":"Đề","options":[{"id":"a","md":"A"},{"id":"b","md":"B"}],
  "answer":"a","explanation_md":null,"lock_options":false,"tags":[],"difficulty":null,"source_ref":null,"flags":[]}]}]}');

select ok(not has_function_privilege('authenticated', 'public.import_quiz_core(uuid, jsonb, text)', 'execute'),
  'authenticated không gọi thẳng import_quiz_core');
select ok(not has_function_privilege('anon', 'public.import_quiz(uuid, jsonb, text)', 'execute'),
  'anon không gọi được import_quiz');

select set_config('request.jwt.claims',
  json_build_object('sub', (select id from u where name = 'member'), 'role', 'authenticated')::text, true);
set local role authenticated;
select throws_ok($$ select public.import_quiz((select id from public.items where slug = 'quiz-nguon'),
                    (select payload from p), 'append') $$,
  'P0001', 'not_found', 'Thành viên không nhập được (mục nháp: not_found như 007)');
reset role;

select set_config('request.jwt.claims',
  json_build_object('sub', (select id from u where name = 'admin'), 'role', 'authenticated')::text, true);
set local role authenticated;
select is(public.import_quiz((select id from public.items where slug = 'quiz-nguon'),
            (select payload || '{"source":{"via":"ai-paste","template":"quiz-extract","templateVersion":2,"evil":"x"}}'
             from p), 'replace_all') ->> 'inserted', '1', 'Admin nhập có nguồn');
reset role;

select is((select source - 'importedAt' from public.quizzes q join public.items i on i.id = q.item_id
           where i.slug = 'quiz-nguon'),
  '{"format":"svqf","version":1,"via":"ai-paste","template":"quiz-extract","templateVersion":2}'::jsonb,
  'source có via / template / templateVersion, bỏ khoá lạ');
select ok((select source ? 'importedAt' from public.quizzes q join public.items i on i.id = q.item_id
           where i.slug = 'quiz-nguon'), 'Vẫn có importedAt');

set local role authenticated;
select lives_ok($$ select public.import_quiz((select id from public.items where slug = 'quiz-nguon'),
            (select payload || '{"source":{"via":"<script>","template":"Bad Name","templateVersion":"2"}}' from p),
            'replace_all') $$, 'Nguồn sai kiểu không làm hỏng lần nhập');
reset role;
select is((select source - 'importedAt' from public.quizzes q join public.items i on i.id = q.item_id
           where i.slug = 'quiz-nguon'),
  '{"format":"svqf","version":1}'::jsonb, 'Giá trị nguồn sai bị bỏ qua');

set local role authenticated;
select lives_ok($$ select public.import_quiz((select id from public.items where slug = 'quiz-nguon'),
            (select payload from p), 'replace_all') $$, 'Không gửi nguồn: như 007');
reset role;

select * from finish();
rollback;

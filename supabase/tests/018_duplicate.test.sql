-- P6-05 nhân bản không gian / mục, D-44.
-- Đặc tả: docs/project/baseline/06-data-model.md §8 (duplicate_item / duplicate_space); 12 D-44.
begin;

create extension if not exists pgtap with schema extensions;

select * from no_plan();

-- handle_new_user hoãn tới lúc commit; test rollback nên cho chạy ngay.
set constraints auth.on_auth_user_created immediate;

-- Trợ giúp ---------------------------------------------------------------------------

create schema tests;
grant usage on schema tests to anon, authenticated;

create function tests.new_user(p_email text) returns uuid language plpgsql as $$
declare
  v uuid := gen_random_uuid();
begin
  insert into auth.users (id, instance_id, aud, role, email, raw_app_meta_data, raw_user_meta_data,
                          is_anonymous, created_at, updated_at)
  values (v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', p_email,
          '{"provisioned_by":"admin"}'::jsonb, '{}'::jsonb, false, now(), now());
  return v;
end;
$$;

create table tests.who (name text primary key, id uuid);
insert into tests.who values
  ('visitor', null),
  ('member', tests.new_user('dup-member@test.local')),
  ('owner', tests.new_user('dup-owner@test.local')),
  ('coeditor', tests.new_user('dup-coeditor@test.local')),
  ('vieweditor', tests.new_user('dup-vieweditor@test.local')),
  ('admin', tests.new_user('dup-admin@test.local'));
update public.profiles set role = 'editor'
where email in ('dup-owner@test.local', 'dup-coeditor@test.local', 'dup-vieweditor@test.local');
update public.profiles set role = 'admin' where email = 'dup-admin@test.local';
grant select on tests.who to anon, authenticated;

create function tests.uid(p_name text) returns uuid language sql stable as $$
  select id from tests.who where name = p_name;
$$;

create function tests.login(p_name text) returns void language plpgsql as $$
declare
  v uuid := tests.uid(p_name);
begin
  if v is null then
    perform set_config('request.jwt.claims', '{"role":"anon"}', true);
    execute 'set local role anon';
  else
    perform set_config('request.jwt.claims',
      json_build_object('sub', v, 'role', 'authenticated', 'is_anonymous', false)::text, true);
    execute 'set local role authenticated';
  end if;
end;
$$;

-- 'ok' hoặc "thông báo lỗi[:detail]" (lỗi thì savepoint của khối exception huỷ mọi ghi).
create function tests.err(p_sql text) returns text language plpgsql as $$
declare
  v_detail text;
begin
  execute p_sql;
  return 'ok';
exception when others then
  get stacked diagnostics v_detail = pg_exception_detail;
  return sqlerrm || coalesce(':' || nullif(v_detail, ''), '');
end;
$$;

-- Kết quả RPC giữ lại theo tên để kiểm sau (bằng role postgres).
create table tests.res (name text primary key, val jsonb);
grant select, insert on tests.res to authenticated;

create function tests.keep(p_name text, p_sql text) returns text language plpgsql as $$
declare
  v jsonb;
begin
  execute p_sql into v;
  insert into tests.res values (p_name, v);
  return 'ok';
end;
$$;

create function tests.res(p_name text) returns jsonb language sql stable as $$
  select val from tests.res where name = p_name;
$$;

create function tests.new_id(p_name text) returns uuid language sql stable as $$
  select coalesce(val ->> 'item_id', val ->> 'space_id')::uuid from tests.res where name = p_name;
$$;

grant execute on all functions in schema tests to anon, authenticated;

-- Dữ liệu ------------------------------------------------------------------------------
-- A: mật khẩu, xuất bản (thành viên vào không cần mật khẩu), có bìa; chủ = owner, coeditor cùng
--    sửa, member + vieweditor chỉ xem (vieweditor là editor ở nơi khác: chủ không gian V).
--    Mục: quiz q, bài học l (nháp, ảnh riêng hinh.png + ảnh chung chung.png), link k, pdf p,
--    link z (thùng rác).
-- B: của owner, có _shared chung.png cùng sha256 với A (dùng lại). C: của owner, chung.png khác
--    sha256 (asset_name_conflict). T: của owner, trong thùng rác. V: của vieweditor.
-- E: 501 mục (too_large).

create table tests.id (name text primary key, id uuid not null default gen_random_uuid());
insert into tests.id (name)
select unnest(array['A', 'B', 'C', 'T', 'V', 'E', 'q', 'l', 'k', 'p', 'z', 's1', 's2']);
grant select on tests.id to anon, authenticated;

create function tests.id(p_name text) returns uuid language sql stable as $$
  select id from tests.id where name = p_name;
$$;

insert into public.spaces (id, slug, title, description_md, accent, icon, visibility, status,
                           owner_id, cover_path, listed, members_skip_password, grant_ttl,
                           password_version)
values
  (tests.id('A'), 'dup-a', 'Không gian A', 'Mô tả A', 'rose', 'A', 'password', 'draft',
   tests.uid('owner'), 'covers/' || tests.id('A') || '/0b4f2a8e-3c1d-4e5f-8a9b-0c1d2e3f4a5b.webp',
   false, true, interval '7 days', 3),
  (tests.id('B'), 'dup-b', 'Không gian B', null, null, null, 'private', 'draft',
   tests.uid('owner'), null, true, true, interval '30 days', 0),
  (tests.id('C'), 'dup-c', 'Không gian C', null, null, null, 'private', 'draft',
   tests.uid('owner'), null, true, true, interval '30 days', 0),
  (tests.id('T'), 'dup-t', 'Không gian T', null, null, null, 'private', 'draft',
   tests.uid('owner'), null, true, true, interval '30 days', 0),
  (tests.id('V'), 'dup-v', 'Không gian V', null, null, null, 'private', 'draft',
   tests.uid('vieweditor'), null, true, true, interval '30 days', 0),
  (tests.id('E'), 'dup-e', 'Không gian E', null, null, null, 'private', 'draft',
   tests.uid('owner'), null, true, true, interval '30 days', 0);
insert into public.space_secrets (space_id, password_hash)
values (tests.id('A'), extensions.crypt('matkhau', extensions.gen_salt('bf', 4)));
update public.spaces set status = 'published' where id = tests.id('A');
update public.spaces set deleted_at = now() where id = tests.id('T');

insert into public.space_members (space_id, user_id, role) values
  (tests.id('A'), tests.uid('coeditor'), 'editor'),
  (tests.id('A'), tests.uid('member'), 'viewer');
insert into public.space_grants (space_id, user_id, password_version, expires_at)
values (tests.id('A'), tests.uid('member'), 3, now() + interval '1 day');

insert into public.items (id, space_id, type, slug, title, summary, group_label, status, sort_order)
values
  (tests.id('q'), tests.id('A'), 'quiz', 'q', 'Quiz A', 'Tóm tắt', 'Chương 1', 'published', 10),
  (tests.id('l'), tests.id('A'), 'lesson', 'l', 'Bài A', null, null, 'draft', 20),
  (tests.id('k'), tests.id('A'), 'link', 'k', 'Link A', null, null, 'published', 30),
  (tests.id('p'), tests.id('A'), 'pdf', 'p', 'PDF A', null, null, 'published', 40),
  (tests.id('z'), tests.id('A'), 'link', 'z', 'Link Z', null, null, 'published', 50);
update public.items set deleted_at = now() where id = tests.id('z');
insert into public.links (item_id, url, note_md) values
  (tests.id('k'), 'https://example.com/k', 'Ghi chú'),
  (tests.id('z'), 'https://example.com/z', null);

update public.quizzes set settings = '{"defaultTimeMin": 15, "modes": ["practice"]}', language = 'en'
where item_id = tests.id('q');
insert into public.quiz_sections (id, quiz_id, key, title, description, sort_order) values
  (tests.id('s1'), tests.id('q'), 'p1', 'Phần 1', 'Mô tả phần 1', 20),
  (tests.id('s2'), tests.id('q'), 'p2', 'Phần 2', null, 10);
insert into public.questions (section_id, number, type, stem_md, options, answer, explanation_md,
                              tags, difficulty, source_ref, sort_order, flags)
values
  (tests.id('s1'), 1, 'single', 'Câu 1', '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"b"',
   'Vì B', '{t1}', 2, 'Trang 1', 10, '{ai_unsure}'),
  (tests.id('s1'), 2, 'multiple', 'Câu 2',
   '[{"id":"a","md":"A"},{"id":"b","md":"B"},{"id":"c","md":"C"}]', '["a","c"]', null, '{}', null,
   null, 20, '{duplicate}'),
  (tests.id('s2'), 5, 'short_text', 'Thủ đô?', '[]', '["Hà Nội"]', null, '{}', null, null, 10, '{}'),
  (tests.id('s2'), 7, 'true_false', 'Đúng không?', '[{"id":"a","md":"Đúng"},{"id":"b","md":"Sai"}]',
   '"a"', null, '{}', 1, null, 20, '{}');

update public.lessons
set body_md = E'# Mở\n\nẢnh asset:hinh.png và asset:chung.png. Lại (asset:hinh.png), thiếu asset:khac.png.\n'
              || E'Không đổi: xasset:hinh.png asset:hinh.png2\n',
    layout = 'paged', tags = '{a,b}', reading_minutes = 3,
    toc = '[{"depth":1,"text":"Mở","slug":"mo"}]',
    source = '{"format":"svlf","version":1,"via":"ai-paste"}'
where item_id = tests.id('l');

insert into public.item_files (item_id, storage_path, original_name, mime, size_bytes, sha256,
                               page_count, allow_download)
values (tests.id('p'), tests.id('A') || '/' || tests.id('p') || '/1a2b3c4d-1111-4222-8333-444455556666-de.pdf',
        'Đề.pdf', 'application/pdf', 1000, repeat('d', 64), 3, false);

insert into public.assets (space_id, item_id, name, storage_path, mime, size_bytes, width, height, sha256)
values
  (tests.id('A'), null, 'chung.png',
   tests.id('A') || '/_shared/2a2b3c4d-1111-4222-8333-444455556666-chung.png', 'image/png', 10, 4, 3,
   repeat('a', 64)),
  (tests.id('A'), null, 'logo.png',
   tests.id('A') || '/_shared/3a2b3c4d-1111-4222-8333-444455556666-logo.png', 'image/png', 11, null,
   null, repeat('e', 64)),
  (tests.id('A'), tests.id('l'), 'hinh.png',
   tests.id('A') || '/' || tests.id('l') || '/4a2b3c4d-1111-4222-8333-444455556666-hinh.png',
   'image/png', 12, 8, 6, repeat('b', 64)),
  (tests.id('B'), null, 'chung.png',
   tests.id('B') || '/_shared/5a2b3c4d-1111-4222-8333-444455556666-chung.png', 'image/png', 10, 4, 3,
   repeat('a', 64)),
  (tests.id('C'), null, 'chung.png',
   tests.id('C') || '/_shared/6a2b3c4d-1111-4222-8333-444455556666-chung.png', 'image/png', 10, 4, 3,
   repeat('c', 64));

-- Dữ liệu cá nhân trên nguồn: không bao giờ được chép.
insert into public.attempts (user_id, quiz_id, client_id, mode, finished_at)
values (tests.uid('member'), tests.id('q'), gen_random_uuid(), 'exam', now());
insert into public.question_stats (user_id, question_id, quiz_id, seen, wrong, last_ok)
select tests.uid('member'), q.id, q.quiz_id, 1, 1, false
from public.questions q where q.quiz_id = tests.id('q');
insert into public.lesson_progress (user_id, item_id, position)
values (tests.uid('owner'), tests.id('l'), '{"ratio":0.5}');
insert into public.annotations (user_id, item_id, kind, anchor, label)
values (tests.uid('owner'), tests.id('l'), 'bookmark', '{"heading":"mo"}', 'Mở');
insert into public.import_runs (item_id, space_id, kind, mode, actor_id)
values (tests.id('l'), tests.id('A'), 'lesson', 'lesson', tests.uid('owner'));

insert into public.items (space_id, type, slug, title)
select tests.id('E'), 'link', 'e-' || g, 'Mục ' || g from generate_series(1, 501) g;

-- 1. Ai được gọi ------------------------------------------------------------------------

select tests.login('visitor');
select is(tests.err($$ select public.duplicate_item(tests.id('k'), null, 'k2', 'K2') $$),
          'permission denied for function duplicate_item', 'Khách: không gọi được duplicate_item');
select is(tests.err($$ select public.duplicate_space(tests.id('A'), 'a2-x', 'A2') $$),
          'permission denied for function duplicate_space', 'Khách: không gọi được duplicate_space');

select tests.login('member');
select is(tests.err($$ select public.duplicate_item(tests.id('q'), null, 'q2', 'Q2') $$),
          'forbidden', 'Người học xem được A: không nhân bản được mục');
select is(tests.err($$ select public.duplicate_space(tests.id('A'), 'a2-x', 'A2') $$),
          'forbidden', 'Người học xem được A: không nhân bản được không gian');

select tests.login('vieweditor');
select ok(public.can_view_space(tests.id('A')) and public.is_editor(),
          'vieweditor là editor và xem được A (chỉ xem)');
select is(tests.err($$ select public.duplicate_item(tests.id('q'), tests.id('V'), 'q2', 'Q2') $$),
          'forbidden', 'Editor chỉ xem A: không chép mục sang không gian của mình');
select is(tests.err($$ select public.duplicate_space(tests.id('A'), 'a2-x', 'A2') $$),
          'forbidden', 'Editor chỉ xem A: không chép được cả không gian');
select is(tests.err($$ select public.duplicate_item(tests.id('l'), tests.id('V'), 'l2', 'L2') $$),
          'not_found', 'Bài nháp không xem được: not_found (không lộ sự tồn tại)');

select tests.login('owner');
select is(tests.err($$ select public.duplicate_item(tests.id('k'), tests.id('V'), 'k2', 'K2') $$),
          'not_found', 'Đích là không gian không xem được: not_found');
select is(tests.err($$ select public.duplicate_item(tests.id('k'), tests.id('T'), 'k2', 'K2') $$),
          'in_trash', 'Đích trong thùng rác: in_trash');
select is(tests.err($$ select public.duplicate_item(tests.id('z'), null, 'z2', 'Z2') $$),
          'in_trash', 'Nguồn trong thùng rác: in_trash');
select is(tests.err($$ select public.duplicate_space(tests.id('T'), 'dup-t2', 'T2') $$),
          'in_trash', 'Không gian nguồn trong thùng rác: in_trash');
select is(tests.err($$ select public.duplicate_item(tests.id('k'), null, 'Sai Slug', 'K2') $$),
          'slug_invalid', 'Slug sai dạng: slug_invalid');
select is(tests.err($$ select public.duplicate_item(tests.id('k'), null, 'k', 'K2') $$),
          'slug_taken', 'Slug đã có trong đích: slug_taken');
select is(tests.err($$ select public.duplicate_item(tests.id('k'), null, 'z', 'K2') $$),
          'slug_taken:in_trash', 'Slug bị mục trong thùng rác giữ: slug_taken:in_trash');
select is(tests.err($$ select public.duplicate_space(tests.id('A'), 'dup-b', 'A2') $$),
          'slug_taken', 'Slug không gian đã có: slug_taken');
select is(tests.err($$ select public.duplicate_space(tests.id('A'), 'dup-t', 'A2') $$),
          'slug_taken:in_trash', 'Slug không gian bị thùng rác giữ: slug_taken:in_trash');
select is(tests.err($$ select public.duplicate_item(tests.id('k'), null, 'k-x', repeat('x', 201)) $$),
          'invalid_input:title', 'Tiêu đề quá dài: invalid_input:title');
select is(tests.err($$ select public.duplicate_space(tests.id('E'), 'dup-e2', 'E2') $$),
          'too_large:items=501 files=0', 'Quá 500 mục: too_large');

-- 2. Ảnh dùng chung trùng tên khác nội dung ------------------------------------------------

select is(tests.err($$ select public.duplicate_item(tests.id('l'), tests.id('C'), 'l', 'L') $$),
          'asset_name_conflict:chung.png', 'Đích có chung.png khác sha256: asset_name_conflict');
reset role;
select is((select count(*)::int from public.items where space_id = tests.id('C')), 0,
          'asset_name_conflict: không tạo gì ở C');

-- 3. Bài học sang không gian khác (B có chung.png cùng sha256: dùng lại) ---------------------

select tests.login('owner');
select is(tests.keep('lB', $$ select public.duplicate_item(tests.id('l'), tests.id('B'), 'bai-a', 'Bài A (bản sao)') $$),
          'ok', 'Owner nhân bản bài học sang B');
reset role;
select isnt(tests.new_id('lB'), tests.id('l'), 'Mục mới có id mới');
select results_eq(
  $$ select space_id, type, slug, title, status, sort_order, created_by from public.items
     where id = tests.new_id('lB') $$,
  $$ values (tests.id('B'), 'lesson'::text, 'bai-a'::text, 'Bài A (bản sao)'::text, 'draft'::text, 10,
             tests.uid('owner')) $$,
  'Mục mới: ở B, nháp, đứng cuối, người tạo = người gọi');
select results_eq(
  $$ select body_md, layout, tags, toc, reading_minutes from public.lessons
     where item_id = tests.new_id('lB') $$,
  $$ select body_md, layout, tags, toc, reading_minutes from public.lessons
     where item_id = tests.id('l') $$,
  'Bài học: thân bài, bố cục, thẻ, mục lục, thời gian đọc giống hệt (không đổi tên ảnh)');
select is((select source ->> 'duplicatedFrom' from public.lessons where item_id = tests.new_id('lB')),
          tests.id('l')::text, 'lessons.source ghi duplicatedFrom');
select is((select count(*)::int from public.assets where space_id = tests.id('B') and name = 'chung.png'),
          1, 'chung.png cùng sha256 ở B: dùng lại, không chép thêm');
select ok(exists (select 1 from public.assets
                  where space_id = tests.id('B') and item_id = tests.new_id('lB') and name = 'hinh.png'
                    and storage_path like tests.id('B') || '/' || tests.new_id('lB') || '/%-hinh.png'
                    and sha256 = repeat('b', 64) and width = 8 and height = 6),
          'Ảnh riêng: dòng mới ở B, đường dẫn R2 theo không gian / mục mới');
select is(jsonb_array_length(tests.res('lB') -> 'file_copies'), 1, 'Một cặp file cần chép');
select ok((tests.res('lB') -> 'file_copies' -> 0) @> jsonb_build_object(
            'from', tests.id('A') || '/' || tests.id('l') || '/4a2b3c4d-1111-4222-8333-444455556666-hinh.png',
            'area', 'content')
          and (tests.res('lB') -> 'file_copies' -> 0 ->> 'to')
              = (select storage_path from public.assets where item_id = tests.new_id('lB')),
          'Cặp file: từ đường dẫn nguồn tới đường dẫn của dòng mới');
select is(tests.res('lB') ->> 'space_id', tests.id('B')::text, 'Kết quả có space_id đích');
select is((select count(*)::int from public.lesson_progress where item_id = tests.new_id('lB'))
          + (select count(*)::int from public.annotations where item_id = tests.new_id('lB'))
          + (select count(*)::int from public.import_runs where item_id = tests.new_id('lB')),
          0, 'Không chép tiến độ đọc, ghi chú / dấu trang, lịch sử nhập');

-- 4. Bài học trong cùng không gian: ảnh riêng đổi tên, thân bài đổi theo -------------------

select tests.login('owner');
select is(tests.keep('lA', $$ select public.duplicate_item(tests.id('l'), null, 'l-ban-sao', null) $$),
          'ok', 'Nhân bản bài học trong cùng không gian (tiêu đề mặc định)');
reset role;
select is((select title from public.items where id = tests.new_id('lA')), 'Bài A (bản sao)',
          'Tiêu đề mặc định: "(bản sao)"');
select is((select sort_order from public.items where id = tests.new_id('lA')), 60,
          'Đứng cuối không gian (max + 10, kể cả mục trong thùng rác)');
select ok(exists (select 1 from public.assets
                  where item_id = tests.new_id('lA') and name = 'hinh-2.png'
                    and storage_path like tests.id('A') || '/' || tests.new_id('lA') || '/%-hinh.png'),
          'Ảnh riêng trùng tên trong cùng không gian: đổi thành hinh-2.png');
select is((select body_md from public.lessons where item_id = tests.new_id('lA')),
          E'# Mở\n\nẢnh asset:hinh-2.png và asset:chung.png. Lại (asset:hinh-2.png), thiếu asset:khac.png.\n'
          || E'Không đổi: xasset:hinh.png asset:hinh.png2\n',
          'Thân bài: asset:hinh.png → asset:hinh-2.png đúng chỗ, tên khác giữ nguyên');
select is(jsonb_array_length(tests.res('lA') -> 'file_copies'), 1,
          'Cùng không gian: chỉ chép ảnh riêng (ảnh dùng chung đã có)');

-- 5. Quiz: chép sâu ----------------------------------------------------------------------

select tests.login('owner');
select is(tests.keep('qA', $$ select public.duplicate_item(tests.id('q'), null, 'q-ban-sao', 'Quiz bản sao') $$),
          'ok', 'Nhân bản quiz');
reset role;
select results_eq(
  $$ select settings, language, question_count from public.quizzes where item_id = tests.new_id('qA') $$,
  $$ select settings, language, question_count from public.quizzes where item_id = tests.id('q') $$,
  'Quiz: cài đặt, ngôn ngữ, số câu giống nguồn');
select is((select source ->> 'duplicatedFrom' from public.quizzes where item_id = tests.new_id('qA')),
          tests.id('q')::text, 'quizzes.source ghi duplicatedFrom');
select results_eq(
  $$ select key, title, description, sort_order from public.quiz_sections
     where quiz_id = tests.new_id('qA') order by sort_order, key $$,
  $$ select key, title, description, sort_order from public.quiz_sections
     where quiz_id = tests.id('q') order by sort_order, key $$,
  'Phần: cùng khoá, tiêu đề, mô tả, thứ tự');
select results_eq(
  $$ select s.key, q.number, q.type, q.stem_md, q.options, q.answer, q.explanation_md, q.lock_options,
            q.tags, q.difficulty, q.source_ref, q.sort_order
     from public.questions q join public.quiz_sections s on s.id = q.section_id
     where q.quiz_id = tests.new_id('qA') order by s.key, q.number $$,
  $$ select s.key, q.number, q.type, q.stem_md, q.options, q.answer, q.explanation_md, q.lock_options,
            q.tags, q.difficulty, q.source_ref, q.sort_order
     from public.questions q join public.quiz_sections s on s.id = q.section_id
     where q.quiz_id = tests.id('q') order by s.key, q.number $$,
  'Câu: cùng phần, số, loại, đề, phương án, đáp án, giải thích, thẻ');
select is((select count(*)::int from public.questions
           where quiz_id = tests.new_id('qA') and flags <> '{}'), 0, 'Câu mới: bỏ cờ cảnh báo');
select is((select count(*)::int from public.questions n join public.questions o on o.id = n.id
           where n.quiz_id = tests.new_id('qA') and o.quiz_id = tests.id('q')), 0,
          'Câu mới có id mới');
select is((select count(*)::int from public.quiz_sections n
           where n.quiz_id = tests.new_id('qA') and n.id in (tests.id('s1'), tests.id('s2'))), 0,
          'Phần mới có id mới');
select is((select count(*)::int from public.attempts where quiz_id = tests.new_id('qA'))
          + (select count(*)::int from public.question_stats where quiz_id = tests.new_id('qA')), 0,
          'Không chép lượt làm, thống kê câu');
select results_eq(
  $$ select summary, group_label from public.items where id = tests.new_id('qA') $$,
  $$ values ('Tóm tắt'::text, 'Chương 1'::text) $$,
  'Mục mới giữ tóm tắt, nhãn nhóm');
select is(tests.res('qA') -> 'file_copies', '[]'::jsonb, 'Quiz không có file');

-- 6. PDF sang B, link bởi người cùng sửa ------------------------------------------------------

select tests.login('owner');
select is(tests.keep('pB', $$ select public.duplicate_item(tests.id('p'), tests.id('B'), 'p', 'PDF A') $$),
          'ok', 'Nhân bản PDF sang B (slug giữ nguyên được vì khác không gian)');
reset role;
select ok(exists (select 1 from public.item_files
                  where item_id = tests.new_id('pB')
                    and storage_path like tests.id('B') || '/' || tests.new_id('pB') || '/%-de.pdf'
                    and original_name = 'Đề.pdf' and size_bytes = 1000 and sha256 = repeat('d', 64)
                    and page_count = 3 and not allow_download),
          'File PDF: dòng mới, đường dẫn mới, giữ siêu dữ liệu');
select ok((tests.res('pB') -> 'file_copies') @> jsonb_build_array(jsonb_build_object(
            'from', tests.id('A') || '/' || tests.id('p') || '/1a2b3c4d-1111-4222-8333-444455556666-de.pdf',
            'to', (select storage_path from public.item_files where item_id = tests.new_id('pB')),
            'area', 'content')),
          'Cặp file PDF');

-- 025: người cùng sửa chỉ nhân bản khi chủ bật công tắc allow_duplicate (mặc định tắt).
select tests.login('coeditor');
select is(tests.err($$ select public.duplicate_item(tests.id('k'), null, 'k-ban-sao', 'Link bản sao') $$),
          'forbidden:duplicate_disabled', 'Công tắc tắt: người cùng sửa không nhân bản được mục (025)');
select tests.login('owner');
update public.spaces set allow_duplicate = true where id = tests.id('A');
select tests.login('coeditor');
select is(tests.keep('kA', $$ select public.duplicate_item(tests.id('k'), null, 'k-ban-sao', 'Link bản sao') $$),
          'ok', 'Công tắc bật: người cùng sửa nhân bản được mục');
reset role;
select results_eq(
  $$ select l.url, l.note_md, i.created_by from public.links l join public.items i on i.id = l.item_id
     where l.item_id = tests.new_id('kA') $$,
  $$ values ('https://example.com/k'::text, 'Ghi chú'::text, tests.uid('coeditor')) $$,
  'Link: cùng URL, ghi chú; người tạo = người cùng sửa');

-- 7. Nhân bản cả không gian (chủ không gian; người cùng sửa chỉ khi công tắc bật, 025) ----------

select tests.login('owner');
update public.spaces set allow_duplicate = false where id = tests.id('A');
select tests.login('coeditor');
select is(tests.err($$ select public.duplicate_space(tests.id('A'), 'dup-a-co', 'A co') $$),
          'forbidden:duplicate_disabled', 'Công tắc tắt: người cùng sửa không nhân bản được cả không gian (025)');
select tests.login('owner');
select is(tests.keep('sA', $$ select public.duplicate_space(tests.id('A'), 'dup-a-copy', 'A copy') $$),
          'ok', 'Chủ không gian (editor) nhân bản được cả không gian');
reset role;
select results_eq(
  $$ select visibility, status, owner_id, password_version, published_at is null, title,
            description_md, accent, icon, listed, grant_ttl, sort_order
     from public.spaces where id = tests.new_id('sA') $$,
  $$ values ('private'::text, 'draft'::text, tests.uid('owner'), 0, true, 'A copy'::text,
             'Mô tả A'::text, 'rose'::text, 'A'::text, false, interval '7 days', 0) $$,
  'Không gian mới: private, nháp, chủ = người gọi, password_version 0; giữ mô tả, màu, biểu tượng');
select is((select count(*)::int from public.space_secrets where space_id = tests.new_id('sA')), 0,
          'Không có mật khẩu');
select is((select count(*)::int from public.space_members where space_id = tests.new_id('sA'))
          + (select count(*)::int from public.space_grants where space_id = tests.new_id('sA')), 0,
          'Không có thành viên, quyền mở khoá');
select ok((select cover_path from public.spaces where id = tests.new_id('sA'))
            like 'covers/' || tests.new_id('sA') || '/%.webp'
          and (tests.res('sA') -> 'file_copies') @> jsonb_build_array(jsonb_build_object(
                'from', 'covers/' || tests.id('A') || '/0b4f2a8e-3c1d-4e5f-8a9b-0c1d2e3f4a5b.webp',
                'to', (select cover_path from public.spaces where id = tests.new_id('sA')),
                'area', 'public')),
          'Ảnh bìa: đường dẫn mới dưới covers/<id mới>/, cặp file vùng public');
select results_eq(
  $$ select slug, type, status, sort_order from public.items
     where space_id = tests.new_id('sA') order by slug $$,
  $$ select slug, type, status, sort_order from public.items
     where space_id = tests.id('A') and deleted_at is null order by slug $$,
  'Mọi mục còn sống: cùng slug, loại, trạng thái, thứ tự; bỏ mục trong thùng rác');
select is((tests.res('sA') ->> 'item_count')::int,
          (select count(*)::int from public.items where space_id = tests.id('A') and deleted_at is null),
          'item_count đúng');
select results_eq(
  $$ select name, item_id is null, sha256 from public.assets
     where space_id = tests.new_id('sA') order by name $$,
  $$ select name, item_id is null, sha256 from public.assets
     where space_id = tests.id('A') order by name $$,
  'Ảnh: cùng tên, cùng loại (chung / riêng), cùng nội dung');
select is((select count(*)::int from public.assets n join public.assets o
             on o.storage_path = n.storage_path and o.id <> n.id
           where n.space_id = tests.new_id('sA')), 0, 'Ảnh: mọi đường dẫn R2 đều mới');
select is(jsonb_array_length(tests.res('sA') -> 'file_copies'),
          (select count(*)::int from public.assets where space_id = tests.id('A'))
          + (select count(*)::int from public.item_files f join public.items i on i.id = f.item_id
             where i.space_id = tests.id('A') and i.deleted_at is null)
          + 1,
          'Số cặp file = ảnh + file mục + ảnh bìa');
select is((select count(*)::int from public.questions q join public.items i on i.id = q.quiz_id
           where i.space_id = tests.new_id('sA')),
          (select count(*)::int from public.questions q join public.items i on i.id = q.quiz_id
           where i.space_id = tests.id('A') and i.deleted_at is null),
          'Câu hỏi của mọi quiz được chép');
select is((select count(*)::int from public.attempts a join public.items i on i.id = a.quiz_id
           where i.space_id = tests.new_id('sA'))
          + (select count(*)::int from public.annotations a join public.items i on i.id = a.item_id
             where i.space_id = tests.new_id('sA'))
          + (select count(*)::int from public.import_runs where space_id = tests.new_id('sA')), 0,
          'Không gian mới: không có lượt làm, ghi chú, lịch sử nhập');

select tests.login('owner');
select ok(public.can_manage_space(tests.new_id('sA')), 'Người nhân bản quản lý được không gian mới');
select is(tests.err($$ select public.duplicate_space(tests.id('A'), 'dup-a-copy', 'A copy') $$),
          'slug_taken', 'Nhân bản lại cùng slug: slug_taken');

-- 8. Admin, tham số mặc định ------------------------------------------------------------------

select tests.login('admin');
select is(tests.keep('sV', $$ select public.duplicate_space(tests.id('V'), null, null) $$),
          'ok', 'Admin nhân bản không gian bất kỳ (slug, tiêu đề mặc định)');
reset role;
select results_eq(
  $$ select slug, title, owner_id from public.spaces where id = tests.new_id('sV') $$,
  $$ values ('dup-v-ban-sao'::text, 'Không gian V (bản sao)'::text, tests.uid('admin')) $$,
  'Mặc định: <slug>-ban-sao, "(bản sao)", chủ = admin');

-- 9. Hồi quy sau review ---------------------------------------------------------------------
-- N1 (nguồn): bài học n gọi asset:rong.png (_shared, sha256 null), asset:co.png (_shared, có
-- sha256) và asset:rieng.png (_shared). N2 (đích): rong.png cùng mọi thứ trừ sha256 có giá trị,
-- co.png sha256 null, rieng.png là ảnh riêng của mục m (D-35). Cả ba phải là asset_name_conflict.
-- N3 (đích): chỉ có rong.png sha256 null (hai bên đều thiếu sha256: không coi là cùng nội dung).

reset role;
insert into tests.id (name) values ('N1'), ('N2'), ('N3'), ('n'), ('m');
insert into public.spaces (id, slug, title, visibility, status, owner_id)
values
  (tests.id('N1'), 'dup-n1', 'Không gian N1', 'private', 'draft', tests.uid('owner')),
  (tests.id('N2'), 'dup-n2', 'Không gian N2', 'private', 'draft', tests.uid('owner')),
  (tests.id('N3'), 'dup-n3', 'Không gian N3', 'private', 'draft', tests.uid('owner'));
insert into public.items (id, space_id, type, slug, title) values
  (tests.id('n'), tests.id('N1'), 'lesson', 'n', 'Bài N'),
  (tests.id('m'), tests.id('N2'), 'lesson', 'm', 'Bài M');
update public.lessons set body_md = E'asset:rong.png asset:co.png asset:rieng.png\n'
where item_id = tests.id('n');
insert into public.assets (space_id, item_id, name, storage_path, mime, size_bytes, sha256)
values
  (tests.id('N1'), null, 'rong.png',
   tests.id('N1') || '/_shared/7a2b3c4d-1111-4222-8333-444455556666-rong.png', 'image/png', 10, null),
  (tests.id('N1'), null, 'co.png',
   tests.id('N1') || '/_shared/7b2b3c4d-1111-4222-8333-444455556666-co.png', 'image/png', 10,
   repeat('f', 64)),
  (tests.id('N1'), null, 'rieng.png',
   tests.id('N1') || '/_shared/7c2b3c4d-1111-4222-8333-444455556666-rieng.png', 'image/png', 10,
   repeat('1', 64)),
  (tests.id('N2'), null, 'rong.png',
   tests.id('N2') || '/_shared/8a2b3c4d-1111-4222-8333-444455556666-rong.png', 'image/png', 99,
   repeat('f', 64)),
  (tests.id('N2'), null, 'co.png',
   tests.id('N2') || '/_shared/8b2b3c4d-1111-4222-8333-444455556666-co.png', 'image/png', 10, null),
  (tests.id('N2'), tests.id('m'), 'rieng.png',
   tests.id('N2') || '/' || tests.id('m') || '/8c2b3c4d-1111-4222-8333-444455556666-rieng.png',
   'image/png', 10, repeat('1', 64)),
  (tests.id('N3'), null, 'rong.png',
   tests.id('N3') || '/_shared/9a2b3c4d-1111-4222-8333-444455556666-rong.png', 'image/png', 10, null);

select tests.login('owner');
select is(tests.err($$ select public.duplicate_item(tests.id('n'), tests.id('N2'), 'n', 'N') $$),
          'asset_name_conflict:co.png,rieng.png,rong.png',
          'sha256 thiếu ở nguồn hoặc ở đích, hay tên là ảnh riêng của mục khác: asset_name_conflict');
select is(tests.err($$ select public.duplicate_item(tests.id('n'), tests.id('N3'), 'n', 'N') $$),
          'asset_name_conflict:rong.png',
          'sha256 thiếu ở cả hai bên: vẫn asset_name_conflict (không coi là cùng nội dung)');
reset role;
select is((select count(*)::int from public.items where space_id in (tests.id('N2'), tests.id('N3'))),
          1, 'asset_name_conflict do sha256 thiếu: không tạo mục nào ở N2 / N3');

select tests.login('admin');
select is(tests.err($$ select public.duplicate_item(tests.id('k'), gen_random_uuid(), 'k-x', 'K') $$),
          'not_found', 'Admin, không gian đích không tồn tại: not_found (không phải in_trash)');
select is(tests.err($$ select public.duplicate_item(tests.id('k'), tests.id('T'), 'k-x', 'K') $$),
          'in_trash', 'Admin, đích trong thùng rác: vẫn in_trash');
select tests.login('owner');
select is(tests.err($$ select public.duplicate_item(tests.id('k'), gen_random_uuid(), 'k-x', 'K') $$),
          'not_found', 'Owner, không gian đích không tồn tại: not_found');

select * from finish();
rollback;

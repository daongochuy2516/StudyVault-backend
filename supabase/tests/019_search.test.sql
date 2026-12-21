-- P6-10 tìm kiếm toàn site, D-45 (019_search).
-- Đặc tả: docs/project/baseline/05-architecture.md §9b (luật S1–S4); 06-data-model.md §8.
begin;

create extension if not exists pgtap with schema extensions;

select * from no_plan();

-- handle_new_user hoãn tới lúc commit; test rollback nên cho chạy ngay.
set constraints auth.on_auth_user_created immediate;

-- Trợ giúp ---------------------------------------------------------------------------

create schema tests;
grant usage on schema tests to anon, authenticated;

create function tests.new_user(p_email text, p_anon boolean default false) returns uuid
language plpgsql as $$
declare
  v uuid := gen_random_uuid();
begin
  insert into auth.users (id, instance_id, aud, role, email, raw_app_meta_data, raw_user_meta_data,
                          is_anonymous, created_at, updated_at)
  values (v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', p_email,
          case when p_anon then '{}'::jsonb else '{"provisioned_by":"admin"}'::jsonb end,
          '{}'::jsonb, p_anon, now(), now());
  return v;
end;
$$;

create table tests.who (name text primary key, id uuid, anon boolean not null);
insert into tests.who (name, id, anon) values
  ('visitor', null, false),
  ('anon_unlocked', tests.new_user(null, true), true),
  ('member', tests.new_user('sr-member@test.local'), false),
  ('member_viewer', tests.new_user('sr-viewer@test.local'), false),
  ('editor', tests.new_user('sr-editor@test.local'), false),
  ('admin', tests.new_user('sr-admin@test.local'), false);
update public.profiles set role = 'editor' where email = 'sr-editor@test.local';
update public.profiles set role = 'admin' where email = 'sr-admin@test.local';
grant select on tests.who to anon, authenticated;

create function tests.uid(p_name text) returns uuid language sql stable as $$
  select id from tests.who where name = p_name;
$$;

create function tests.login(p_name text) returns void language plpgsql as $$
declare
  w tests.who;
begin
  select * into w from tests.who where name = p_name;
  if w.id is null then
    perform set_config('request.jwt.claims', '{"role":"anon"}', true);
    execute 'set local role anon';
  else
    perform set_config('request.jwt.claims',
      json_build_object('sub', w.id, 'role', 'authenticated', 'is_anonymous', w.anon)::text, true);
    execute 'set local role authenticated';
  end if;
end;
$$;

-- 'ok' hoặc "thông báo lỗi[:detail]".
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

-- Các hit của một lần tìm (mảng jsonb).
create function tests.hits(p_q text, p_types text[] default null, p_space uuid default null,
                           p_limit int default 50, p_offset int default 0)
returns setof jsonb language sql as $$
  select h from jsonb_array_elements(
    public.search_content(p_q, p_space, p_types, p_limit, p_offset) -> 'hits') as h;
$$;

-- "space_slug/item_slug#number" của các hit thuộc dữ liệu ma trận (slug sr-m-…), sắp xếp.
create function tests.keys(p_q text, p_types text[]) returns text[] language sql as $$
  select coalesce(array_agg(k order by k), '{}') from (
    select concat_ws('/', h ->> 'space_slug', h ->> 'item_slug')
           || coalesce('#' || (h ->> 'number'), '') as k
    from tests.hits(p_q, p_types) as h
    where h ->> 'space_slug' like 'sr-m-%') as x;
$$;

grant execute on all functions in schema tests to anon, authenticated;

-- Dữ liệu ma trận ----------------------------------------------------------------------
-- 5 mức × 3 trạng thái (pub = xuất bản, draft = nháp, trash = xuất bản rồi vào thùng rác) × liệt kê
-- / không liệt kê. Mỗi không gian: bài học xuất bản "bai", bài nháp "nhap", bài trong thùng rác
-- "rac", quiz xuất bản "quiz" (1 câu), quiz nháp "quiz-nhap" (1 câu). Mọi tiêu đề / đề có "Kvasir".
-- member_viewer: dòng space_members viewer ở mọi không gian; editor: được mời cùng sửa mọi không
-- gian; anon_unlocked: quyền mở khoá còn hạn ở mọi không gian password.

create table tests.sp (
  name text primary key,
  vis text not null,
  state text not null,
  listed boolean not null,
  id uuid not null default gen_random_uuid(),
  quiz uuid not null default gen_random_uuid(),
  quiz_draft uuid not null default gen_random_uuid(),
  sec uuid not null default gen_random_uuid(),
  sec_draft uuid not null default gen_random_uuid()
);
insert into tests.sp (name, vis, state, listed)
select m.vis || '-' || st.s || '-' || case when l.v then 'l' else 'u' end, m.vis, st.s, l.v
from (values ('public'), ('password'), ('members'), ('restricted'), ('private')) as m(vis)
cross join (values ('pub'), ('draft'), ('trash')) as st(s)
cross join (values (true), (false)) as l(v);
grant select on tests.sp to anon, authenticated;

create function tests.slug(p_name text) returns text language sql immutable as $$
  select 'sr-m-' || p_name;
$$;

insert into public.spaces (id, slug, title, description_md, visibility, status, listed)
select id, tests.slug(name), 'Kvasir ' || name, 'Mô tả ' || name, vis, 'draft', listed
from tests.sp;
insert into public.space_secrets (space_id, password_hash)
select id, extensions.crypt('matkhau1', extensions.gen_salt('bf', 4)) from tests.sp
where vis = 'password';

insert into public.items (space_id, type, slug, title, status)
select id, 'lesson', 'bai', 'Kvasir bài ' || name, 'published' from tests.sp
union all
select id, 'lesson', 'nhap', 'Kvasir nháp ' || name, 'draft' from tests.sp
union all
select id, 'lesson', 'rac', 'Kvasir rác ' || name, 'published' from tests.sp;
insert into public.items (id, space_id, type, slug, title, status)
select quiz, id, 'quiz', 'quiz', 'Kvasir quiz ' || name, 'published' from tests.sp
union all
select quiz_draft, id, 'quiz', 'quiz-nhap', 'Kvasir quiz nháp ' || name, 'draft' from tests.sp;
insert into public.quiz_sections (id, quiz_id, key, title)
select sec, quiz, 's1', 'Phần 1' from tests.sp
union all
select sec_draft, quiz_draft, 's1', 'Phần 1' from tests.sp;
insert into public.questions (section_id, number, type, stem_md, options, answer)
select sec, 1, 'single', 'Kvasir câu ' || name, '[{"id":"a","md":"A"},{"id":"b","md":"B"}]'::jsonb,
       '"a"'::jsonb
from tests.sp
union all
select sec_draft, 1, 'single', 'Kvasir câu nháp ' || name,
       '[{"id":"a","md":"A"},{"id":"b","md":"B"}]'::jsonb, '"a"'::jsonb
from tests.sp;
update public.lessons l set body_md = 'Thân bài Kvasir.'
from public.items i where i.id = l.item_id and i.slug in ('bai', 'nhap', 'rac')
  and i.space_id in (select id from tests.sp);

update public.spaces set status = 'published'
where id in (select id from tests.sp where state <> 'draft');
update public.items set deleted_at = now()
where slug = 'rac' and space_id in (select id from tests.sp);
update public.spaces set deleted_at = now()
where id in (select id from tests.sp where state = 'trash');

insert into public.space_members (space_id, user_id, role)
select id, tests.uid('member_viewer'), 'viewer' from tests.sp
union all
select id, tests.uid('editor'), 'editor' from tests.sp;
insert into public.space_grants (space_id, user_id, password_version, expires_at)
select id, tests.uid('anon_unlocked'), 0, now() + interval '1 day' from tests.sp
where vis = 'password';

-- Ai thấy không gian nào trong kết quả (S1–S3).
create function tests.expect_visible(p_who text, p_vis text, p_state text, p_listed boolean)
returns boolean language sql immutable as $$
  select p_state = 'pub' and case p_who
    when 'visitor' then p_vis = 'public' and p_listed
    when 'anon_unlocked' then (p_vis = 'public' and p_listed) or p_vis = 'password'
    when 'member' then p_listed and p_vis in ('public', 'password', 'members')
    when 'member_viewer' then p_vis in ('public', 'password', 'members', 'restricted')
    else true  -- editor (cùng sửa mọi không gian), admin
  end;
$$;

create function tests.expected(p_who text, p_suffix text) returns text[] language sql stable as $$
  select coalesce(array_agg(tests.slug(name) || p_suffix order by tests.slug(name) || p_suffix), '{}')
  from tests.sp where tests.expect_visible(p_who, vis, state, listed);
$$;

-- Ma trận quyền -------------------------------------------------------------------------

create function tests.matrix(p_who text) returns setof text language plpgsql as $$
begin
  perform tests.login(p_who);
  return next is(tests.keys('kvasir', array['space']), tests.expected(p_who, ''),
    p_who || ': kết quả không gian đúng luật phạm vi');
  return next is(tests.keys('kvasir', array['lesson']), tests.expected(p_who, '/bai'),
    p_who || ': chỉ bài học đã xuất bản, không nháp / thùng rác');
  return next is(tests.keys('kvasir', array['quiz']), tests.expected(p_who, '/quiz'),
    p_who || ': chỉ quiz đã xuất bản');
  return next is(tests.keys('kvasir', array['question']), tests.expected(p_who, '/quiz#1'),
    p_who || ': câu hỏi chỉ của quiz đã xuất bản xem được');
  return next is(
    (select count(*)::int from tests.hits('kvasir', array['pdf', 'html', 'link']) as h
     where h ->> 'space_slug' like 'sr-m-%'),
    0, p_who || ': lọc theo loại không có mục khác');
  execute 'reset role';
end;
$$;

grant execute on all functions in schema tests to anon, authenticated;

select tests.matrix('visitor');
select tests.matrix('anon_unlocked');
select tests.matrix('member');
select tests.matrix('member_viewer');
select tests.matrix('editor');
select tests.matrix('admin');

-- Không gian công khai không liệt kê: người lạ không thấy dù mở link được.
select tests.login('visitor');
select is((select count(*)::int from tests.hits('kvasir public-pub-u') as h
           where h ->> 'space_slug' = 'sr-m-public-pub-u'),
  0, 'Người lạ không tìm thấy không gian công khai không liệt kê');
select is(public.can_view_space((select id from tests.sp where name = 'public-pub-u')), true,
  '… dù vẫn mở được bằng link');
reset role;
select tests.login('admin');
select is((select count(*)::int from tests.hits('kvasir public-pub-u', array['space']) as h
           where h ->> 'space_slug' = 'sr-m-public-pub-u'),
  1, '… cùng câu tìm đó admin thấy (đối chứng)');
reset role;

-- Quyền mở khoá hết hạn / mật khẩu đổi → không gian password không liệt kê biến mất.
update public.space_grants set expires_at = now() - interval '1 minute'
where user_id = tests.uid('anon_unlocked')
  and space_id = (select id from tests.sp where name = 'password-pub-u');
update public.space_grants g set password_version = 1
where g.user_id = tests.uid('anon_unlocked')
  and g.space_id = (select id from tests.sp where name = 'password-pub-l');
select tests.login('anon_unlocked');
select is(tests.keys('kvasir', array['space']),
  array['sr-m-public-pub-l'],
  'Quyền mở khoá hết hạn hoặc sai password_version không còn tính');
reset role;

-- Dữ liệu riêng: chuẩn hoá, đoạn trích, xếp hạng ------------------------------------------

create table tests.id (name text primary key, id uuid not null default gen_random_uuid());
insert into tests.id (name)
select unnest(array['D', 'R', 'lesson', 'quiz', 'sec', 'q1', 'q2', 'link', 'rank_item',
                    'embed', 'fence', 'crlf', 'setext', 'big']);
grant select on tests.id to anon, authenticated;
create function tests.id(p_name text) returns uuid language sql stable as $$
  select id from tests.id where name = p_name;
$$;

grant execute on all functions in schema tests to anon, authenticated;

-- Claims của lần đăng nhập trước còn trong transaction (set_config local): xoá đi.
select set_config('request.jwt.claims', '', true);
insert into public.spaces (id, slug, title, description_md, visibility, status, owner_id) values
  (tests.id('D'), 'sr-dac-biet', 'Triết học Mác Lênin',
   'Đường lối cách mạng. Có **rankword** ở mô tả.', 'public', 'published', tests.uid('admin')),
  (tests.id('R'), 'sr-rank-a', 'Rankword alpha', null, 'public', 'published', tests.uid('admin'));
insert into public.items (id, space_id, type, slug, title, summary, status, sort_order) values
  (tests.id('lesson'), tests.id('D'), 'lesson', 'bai-hoc', 'Kinh tế chính trị', null, 'published', 1),
  (tests.id('quiz'), tests.id('D'), 'quiz', 'trac-nghiem', 'Trắc nghiệm', null, 'published', 2),
  (tests.id('link'), tests.id('D'), 'link', 'duong-ke', 'Duong ke thang', 'Tóm tắt **in đậm**',
   'published', 3),
  (tests.id('rank_item'), tests.id('D'), 'link', 'rank-item', 'Rankword mục', null, 'published', 4);
insert into public.links (item_id, url) values
  (tests.id('link'), 'https://example.com/a'),
  (tests.id('rank_item'), 'https://example.com/b');
update public.lessons set body_md = E'# Mở đầu\n\nVăn bản **đầu**.\n\n## Mục tiêu\n\n'
  || E'Nội dung về [zebrafoo](https://example.com) ở đây.\n\n## Lặp\n\nx\n\n## Lặp\n\n'
  || E'Chỗ này có quokkabar.\n\n' || repeat('rankword ', 5) || E'\n\n'
  || repeat('Đoạn dài để kiểm tra cắt đoạn trích. ', 40) || E'\n\nCuối cùng là tapirend.\n'
where item_id = tests.id('lesson');
-- Bài có khối :::quiz (D-46), code fence, CRLF, heading setext (review W6: mục 3, 4).
insert into public.items (id, space_id, type, slug, title, status, sort_order) values
  (tests.id('embed'), tests.id('D'), 'lesson', 'bai-nhung', 'Bài nhúng câu hỏi', 'published', 5),
  (tests.id('fence'), tests.id('D'), 'lesson', 'bai-fence', 'Bài có code', 'published', 6),
  (tests.id('crlf'), tests.id('D'), 'lesson', 'bai-crlf', 'Bài CRLF', 'published', 7),
  (tests.id('setext'), tests.id('D'), 'lesson', 'bai-setext', 'Bài setext', 'published', 8);
update public.lessons set body_md = E'## Phần A\n\nTrước khối pelicanpre.\n\n:::quiz\n'
  || E'{"type":"single","stem":"Thủ đô của Pháp?","options":["Paris","Lyon"],'
  || E'"answer":"A","explanation":"Paris là thủ đô giaithichnhung."}\n:::\n\n'
  || E'Sau khối pelicanpost.\n\n:::quiz item="trac-nghiem" ref="s1/1"\n\n'
  || E'> :::quiz\n> ```json\n> {"stem":"x","options":["dapannhungtrich","b"],"answer":"A"}\n> ```\n> :::\n\n'
  || E':::quiz\n{"stem":"Chưa đóng","answer":"A","explanation":"giaithichchuadong"}\n\n'
  || E'## Phần B\n\nChữ pelicanend sau khối chưa đóng.\n'
where item_id = tests.id('embed');
update public.lessons set body_md = E'## Cài đặt\n\n```bash\n# Lặp\nsudo apt update koalacode\n```\n\n'
  || E'~~~~\n## Giả heading\n~~~\nvẫn trong fence\n~~~~\n\n## Lặp\n\nChạy lệnh koalarun ở đây.\n'
where item_id = tests.id('fence');
update public.lessons set body_md = E'## Mở đầu\r\n\r\nNội dung lemurcr.\r\n'
where item_id = tests.id('crlf');
update public.lessons set body_md = E'Tiêu đề lớn\n===\n\nĐoạn.\n\nMục setext\n---\n\nChữ otterset ở đây.\n'
where item_id = tests.id('setext');
insert into public.quiz_sections (id, quiz_id, key, title)
values (tests.id('sec'), tests.id('quiz'), 's1', 'Phần 1');
insert into public.questions (id, section_id, number, type, stem_md, options, answer, explanation_md)
values
  (tests.id('q1'), tests.id('sec'), 1, 'single', 'Câu về **giraffeqq** nhé',
   '[{"id":"a","md":"Phương án kvasiropt"},{"id":"b","md":"Khác"}]', '"a"', 'giaithichbimat'),
  (tests.id('q2'), tests.id('sec'), 2, 'short_text', 'Điền từ còn thiếu: sloth ___', '[]',
   '["dapanbimat"]', 'giaithichbimat2');

select tests.login('visitor');

select ok(exists (select 1 from tests.hits('triet hoc', array['space']) as h
                  where h ->> 'space_slug' = 'sr-dac-biet'),
  '"triet hoc" tìm thấy "Triết học"');
select ok(exists (select 1 from tests.hits('TRIẾT   HỌC', array['space']) as h
                  where h ->> 'space_slug' = 'sr-dac-biet'),
  'Chữ hoa, có dấu, nhiều khoảng trắng vẫn khớp');
select ok(exists (select 1 from tests.hits('duong loi', array['space']) as h
                  where h ->> 'space_slug' = 'sr-dac-biet'),
  'đ → d: "duong loi" khớp "Đường lối" trong mô tả');
select ok(exists (select 1 from tests.hits('đường kẻ', array['link']) as h
                  where h ->> 'item_slug' = 'duong-ke'),
  'd ← đ: "đường kẻ" khớp tiêu đề "Duong ke"');
select ok(exists (select 1 from tests.hits('zebraf', array['lesson']) as h
                  where h ->> 'item_slug' = 'bai-hoc'),
  'Từ cuối khớp tiền tố (đang gõ dở)');
select is((select count(*)::int from tests.hits('"zebraf"', array['lesson'])), 0,
  'Trong ngoặc kép thì không tự thêm tiền tố');

-- Đoạn trích bài học: heading gần nhất, bỏ Markdown, giữ dấu gốc.
select is((select h -> 'heading' from tests.hits('zebrafoo', array['lesson']) as h
           where h ->> 'item_slug' = 'bai-hoc'),
  '"Mục tiêu"'::jsonb, 'Bài học: heading gần nhất phía trên chỗ khớp');
select ok((select (h ->> 'excerpt') like '%Nội dung về zebrafoo ở đây.%'
                  and (h ->> 'excerpt') not like '%](%' and (h ->> 'excerpt') not like '%#%'
                  and (h ->> 'excerpt') not like '%**%'
           from tests.hits('zebrafoo', array['lesson']) as h where h ->> 'item_slug' = 'bai-hoc'),
  'Đoạn trích giữ chữ gốc có dấu, bỏ cú pháp link / heading / in đậm');
select is((select format('%s|%s', h ->> 'heading', h ->> 'heading_n')
           from tests.hits('quokkabar', array['lesson']) as h where h ->> 'item_slug' = 'bai-hoc'),
  'Lặp|1', 'Heading trùng chữ: heading_n đếm heading cùng chữ phía trước');
select ok((select (h ->> 'excerpt') like '… %tapirend.%' and char_length(h ->> 'excerpt') <= 210
           from tests.hits('tapirend', array['lesson']) as h where h ->> 'item_slug' = 'bai-hoc'),
  'Chỗ khớp ở cuối bài: đoạn trích bắt đầu bằng … và không quá bề rộng');
select is((select h -> 'heading' from tests.hits('kinh te', array['lesson']) as h
           where h ->> 'item_slug' = 'bai-hoc'),
  '"Mở đầu"'::jsonb, 'Khớp ở tiêu đề mục (không có trong thân bài): trích từ đầu bài');

-- Khối :::quiz không vào chữ được tìm / đoạn trích (S4, D-46; review W6 mục 3).
select is((public.search_content('giaithichnhung') ->> 'total_estimate')::int, 0,
  ':::quiz viết thẳng: giải thích trong JSON không khớp');
select is((public.search_content('dapannhungtrich') ->> 'total_estimate')::int, 0,
  ':::quiz trong trích dẫn, có fence ```json bọc: phương án / đáp án không khớp');
select is((public.search_content('giaithichchuadong') ->> 'total_estimate')::int, 0,
  ':::quiz chưa đóng: JSON tới heading kế tiếp không khớp');
select ok((select (h ->> 'excerpt') like '%pelicanpost%' and position('{' in h ->> 'excerpt') = 0
                  and position('answer' in h ->> 'excerpt') = 0
                  and position('trac-nghiem' in h ->> 'excerpt') = 0
                  and position(':::' in h ->> 'excerpt') = 0
           from tests.hits('pelicanpost', array['lesson']) as h where h ->> 'item_slug' = 'bai-nhung'),
  'Đoạn trích quanh khối :::quiz không có JSON, đáp án, dòng tham chiếu');
select is((select format('%s|%s', h ->> 'heading', (h ->> 'excerpt') like '%pelicanend%')
           from tests.hits('pelicanend', array['lesson']) as h where h ->> 'item_slug' = 'bai-nhung'),
  'Phần B|t', 'Chữ sau khối chưa đóng (sau heading) vẫn tìm được, đúng heading');
reset role;
select ok(position('giaithich' in (select ls.body_text from public.lesson_search ls
                                    where ls.item_id = tests.id('embed'))) = 0
          and position('Paris' in (select ls.body_text from public.lesson_search ls
                                   where ls.item_id = tests.id('embed'))) = 0,
  'lesson_search.body_text không chứa nội dung khối :::quiz');
select tests.login('visitor');

-- Heading: bỏ qua dòng # trong code fence, CRLF, setext (review W6 mục 4).
select is((select format('%s|%s', h ->> 'heading', h ->> 'heading_n')
           from tests.hits('koalacode', array['lesson']) as h where h ->> 'item_slug' = 'bai-fence'),
  'Cài đặt|0', 'Chỗ khớp trong code fence: heading là heading thật phía trên, không phải dòng # trong fence');
select is((select format('%s|%s', h ->> 'heading', h ->> 'heading_n')
           from tests.hits('koalarun', array['lesson']) as h where h ->> 'item_slug' = 'bai-fence'),
  'Lặp|0', 'Heading trùng chữ với dòng # trong fence: heading_n không đếm dòng trong fence (~~~~ dài hơn ~~~)');
select is((select h ->> 'heading' from tests.hits('lemurcr', array['lesson']) as h
           where h ->> 'item_slug' = 'bai-crlf'),
  'Mở đầu', 'Thân bài CRLF: heading không dính \r');
select is((select h ->> 'heading' from tests.hits('otterset', array['lesson']) as h
           where h ->> 'item_slug' = 'bai-setext'),
  'Mục setext', 'Heading setext (---) được nhận');
select ok((select (h ->> 'excerpt') like '%koalacode%'
           from tests.hits('koalacode', array['lesson']) as h where h ->> 'item_slug' = 'bai-fence'),
  'Chữ trong code fence vẫn tìm được và có trong đoạn trích');

-- Câu hỏi: đề + phương án; không bao giờ đáp án / giải thích.
select is((select format('%s|%s|%s|%s', h ->> 'item_slug', h ->> 'number', h ->> 'section_key',
                         (h ->> 'excerpt') like '%giraffeqq%' and (h ->> 'excerpt') not like '%*%')
           from tests.hits('giraffeqq', array['question']) as h),
  'trac-nghiem|1|s1|t', 'Câu hỏi: số câu, khoá phần, đoạn trích từ đề (bỏ Markdown)');
select is((select format('%s|%s', h ->> 'number', (h ->> 'excerpt') like '%kvasiropt%')
           from tests.hits('kvasiropt', array['question']) as h),
  '1|f', 'Khớp chữ phương án; đoạn trích chỉ lấy đề');
select is((public.search_content('giaithichbimat') ->> 'total_estimate')::int, 0,
  'Không khớp chữ trong giải thích');
select is((public.search_content('dapanbimat') ->> 'total_estimate')::int, 0,
  'Không khớp đáp án short_text');
select ok((select position('dapanbimat' in public.search_content('sloth')::text) = 0
                  and position('giaithichbimat' in public.search_content('sloth')::text) = 0
                  and (public.search_content('sloth') ->> 'total_estimate')::int = 1),
  'Kết quả không chứa đáp án hay giải thích');
select is((select array_agg(k order by k) from tests.hits('sloth') as h, jsonb_object_keys(h) as k),
  array['excerpt', 'heading', 'heading_n', 'item_id', 'item_slug', 'item_title', 'item_type',
        'kind', 'number', 'question_id', 'rank', 'section_key', 'space_id', 'space_slug',
        'space_title'],
  'Hit chỉ có các khoá đã định (không answer / explanation)');
select is((select h ->> 'excerpt' from tests.hits('duong ke', array['link']) as h
           where h ->> 'item_slug' = 'duong-ke'),
  'Tóm tắt in đậm', 'Mục khác: đoạn trích là tóm tắt đã bỏ Markdown');

-- Xếp hạng.
select is((select h ->> 'space_slug' from tests.hits('rankword', array['space']) as h limit 1),
  'sr-rank-a', 'Khớp tiêu đề (A) xếp trên khớp mô tả (C)');
select ok((select min(o) filter (where h ->> 'item_slug' = 'rank-item')
                  < min(o) filter (where h ->> 'item_slug' = 'bai-hoc')
           from tests.hits('rankword', array['link', 'lesson']) with ordinality as x(h, o)),
  'Tiêu đề mục xếp trên thân bài nhắc nhiều lần');
select ok((select bool_and(a.r >= b.r)
           from (select (h ->> 'rank')::numeric as r, o from tests.hits('rankword') with ordinality as x(h, o)) a
           join (select (h ->> 'rank')::numeric as r, o from tests.hits('rankword') with ordinality as x(h, o)) b
             on b.o = a.o + 1),
  'Kết quả sắp theo rank giảm dần');

-- Lọc theo không gian, phân trang.
select ok((select count(*) > 0 and bool_and(h ->> 'space_slug' = 'sr-dac-biet')
           from tests.hits('rankword', null, tests.id('D')) as h),
  'p_space_id chỉ trả kết quả của không gian đó');
select is((select count(*)::int from tests.hits('rankword', null, tests.id('R'), 50, 0)), 1,
  'p_space_id của không gian khác: chỉ không gian đó');
reset role;

select tests.login('admin');
select is(
  (select count(*)::int from (
     select h ->> 'space_slug' || coalesce(h ->> 'item_slug', '') || coalesce(h ->> 'number', '')
     from tests.hits('kvasir', null, null, 7, 0) as h
     intersect
     select h ->> 'space_slug' || coalesce(h ->> 'item_slug', '') || coalesce(h ->> 'number', '')
     from tests.hits('kvasir', null, null, 7, 7) as h) as x),
  0, 'Trang 1 và trang 2 không trùng');
select is((select count(*)::int from tests.hits('kvasir', null, null, 7, 7)), 7, 'Trang 2 đủ 7 hit');
select is((public.search_content('kvasir', null, null, 7, 0) ->> 'total_estimate'),
          (public.search_content('kvasir', null, null, 50, 500) ->> 'total_estimate'),
  'total_estimate không đổi theo trang');
select is(jsonb_array_length(public.search_content('kvasir', null, null, 50, 500) -> 'hits'), 0,
  'offset 500 (giới hạn) trả mảng rỗng');
reset role;

-- Giới hạn độ dài / tham số.
select tests.login('visitor');
select is(tests.err($$ select public.search_content('a') $$), 'invalid_input:q', 'q 1 ký tự → invalid_input');
select is(tests.err($$ select public.search_content('   a   ') $$), 'invalid_input:q',
  'q sau chuẩn hoá còn 1 ký tự → invalid_input');
select is(tests.err($$ select public.search_content(null) $$), 'invalid_input:q', 'q null → invalid_input');
select is(tests.err(format('select public.search_content(%L)', repeat('a', 201))), 'invalid_input:q',
  'q 201 ký tự → invalid_input');
select is(tests.err(format('select public.search_content(%L)', repeat('a', 200))), 'ok', 'q 200 ký tự được');
select is(tests.err(format('select public.search_content(%L)', repeat(' ', 999) || 'ab')),
  'invalid_input:q', 'q thô quá 1000 ký tự → invalid_input');
select is(tests.err($$ select public.search_content('ab', null, null, 0) $$), 'invalid_input:limit', 'limit 0');
select is(tests.err($$ select public.search_content('ab', null, null, 51) $$), 'invalid_input:limit', 'limit 51');
select is(tests.err($$ select public.search_content('ab', null, null, 50) $$), 'ok', 'limit 50 được');
select is(tests.err($$ select public.search_content('ab', null, null, 20, 501) $$), 'invalid_input:offset',
  'offset 501');
select is(tests.err($$ select public.search_content('ab', null, null, 20, -1) $$), 'invalid_input:offset',
  'offset âm');
select is(tests.err($$ select public.search_content('ab', null, array['bogus']) $$), 'invalid_input:types',
  'loại lạ');
select is(tests.err($$ select public.search_content('ab', null, '{}'::text[]) $$), 'invalid_input:types',
  'mảng loại rỗng');
select is(tests.err($$ select public.search_content('ab', null, array[null]::text[]) $$),
  'invalid_input:types', 'loại null');
select is(public.search_content('--'), '{"hits": [], "total_estimate": 0}'::jsonb,
  'Chỉ dấu câu → không có kết quả');
select is(public.search_content('-kvasir'), '{"hits": [], "total_estimate": 0}'::jsonb,
  'Chỉ vế loại trừ → không có kết quả (không quét toàn bộ)');
reset role;
select tests.login('admin');
select is(tests.keys('kvasir -public', array['space']),
  (select array_agg(tests.slug(name) order by tests.slug(name)) from tests.sp
   where state = 'pub' and vis <> 'public'),
  'Loại trừ kèm từ dương: bỏ đúng các không gian có từ bị loại');
reset role;

-- Chuẩn hoá giống progress_normalize_text --------------------------------------------------

select is(public.search_normalize(x), public.progress_normalize_text(x),
          format('search_normalize = progress_normalize_text: %s', x))
from unnest(array['Triết học Mác–Lênin', 'ĐƯỜNG LỐI', E'  a\u00a0\u2003b\t\nc  ', 'Ở ĐÂY Ỡ',
                  E'Tie\u0302\u0301ng Vie\u0323\u0302t (NFD)', 'ΟΔΟΣ', '', 'abc123 ĐẠI-học']) as x;
select is(public.search_normalize('Triết  Học Đ'), 'triet hoc d', 'search_normalize: ví dụ');
select is(public.question_options_text('[{"id":"a","md":"Một"},{"id":"b","md":"Hai"}]'),
  'Một Hai', 'question_options_text nối chữ phương án theo thứ tự');
select is(public.question_options_text('"x"'), '', 'question_options_text: không phải mảng → rỗng');

-- Index dùng được (biểu thức chép nguyên văn như search_content) -----------------------------

set local enable_seqscan = off;
create function tests.plan(p_sql text) returns text language plpgsql as $$
declare
  r record;
  v text := '';
begin
  for r in execute 'explain ' || p_sql loop
    v := v || r."QUERY PLAN" || E'\n';
  end loop;
  return v;
end;
$$;
select ok(tests.plan($$ select 1 from public.spaces s
  where (setweight(to_tsvector('simple'::regconfig, public.search_normalize(s.title)), 'A')
         || setweight(to_tsvector('simple'::regconfig,
                                  public.search_normalize(coalesce(s.description_md, ''))), 'C'))
        @@ to_tsquery('simple', 'kvasir') $$) like '%spaces_search_idx%', 'Index spaces_search_idx');
select ok(tests.plan($$ select 1 from public.items i
  where (setweight(to_tsvector('simple'::regconfig, public.search_normalize(i.title)), 'A')
         || setweight(to_tsvector('simple'::regconfig,
                                  public.search_normalize(coalesce(i.summary, '') || ' '
                                                          || coalesce(i.group_label, ''))), 'B'))
        @@ to_tsquery('simple', 'kvasir') $$) like '%items_search_idx%', 'Index items_search_idx');
select ok(tests.plan($$ select 1 from public.questions q
  where (setweight(to_tsvector('simple'::regconfig, public.search_normalize(q.stem_md)), 'B')
         || setweight(to_tsvector('simple'::regconfig,
                                  public.search_normalize(public.question_options_text(q.options))),
                      'C'))
        @@ to_tsquery('simple', 'kvasir') $$) like '%questions_search_idx%', 'Index questions_search_idx');
select ok(tests.plan($$ select 1 from public.lesson_search y where y.tsv @@ to_tsquery('simple', 'kvasir') $$)
  like '%lesson_search_tsv_idx%', 'Index lesson_search_tsv_idx');
reset enable_seqscan;

-- Không ép tắt seqscan: cost cao của hàm chuẩn hoá làm planner tự chọn index theo biểu thức
-- (review W6 mục 1: cost mặc định → quét tuần tự, tách từ lại mọi dòng).
analyze public.spaces;
analyze public.items;
analyze public.questions;
select ok(tests.plan($$ select 1 from public.questions q
  where (setweight(to_tsvector('simple'::regconfig, public.search_normalize(q.stem_md)), 'B')
         || setweight(to_tsvector('simple'::regconfig,
                                  public.search_normalize(public.question_options_text(q.options))),
                      'C'))
        @@ to_tsquery('simple', 'kvasir') $$) like '%questions_search_idx%',
  'questions_search_idx được chọn khi seqscan vẫn bật');
select ok(tests.plan($$ select 1 from public.items i
  where (setweight(to_tsvector('simple'::regconfig, public.search_normalize(i.title)), 'A')
         || setweight(to_tsvector('simple'::regconfig,
                                  public.search_normalize(coalesce(i.summary, '') || ' '
                                                          || coalesce(i.group_label, ''))), 'B'))
        @@ to_tsquery('simple', 'kvasir') $$) like '%items_search_idx%',
  'items_search_idx được chọn khi seqscan vẫn bật');
select ok(p.procost >= 1000, format('%s khai cost cao (%s)', p.oid::regprocedure, p.procost))
from pg_proc p
where p.oid in ('public.search_normalize(text)'::regprocedure,
                'public.question_options_text(jsonb)'::regprocedure);

-- search_lesson_text: chữ thân bài dùng để index / trích -----------------------------------

select is(public.search_lesson_text(E'a\r\nb\rc'), E'a\nb\nc', 'search_lesson_text: CRLF / CR → LF');
select is(public.search_lesson_text(E'x\n```sh\n# c\n```\ny'), E'x\n```sh\n    # c\n```\ny',
  'search_lesson_text: dòng trong fence thụt 4 dấu cách, giữ chữ');
select is(public.search_lesson_text(E'> ```\n> # c\n> ```'), E'> ```\n    > # c\n> ```',
  'search_lesson_text: fence trong trích dẫn');
select is(public.search_lesson_text(E'`a` ```b``` c\n# h'), E'`a` ```b``` c\n# h',
  'search_lesson_text: ``` có backtick phía sau không mở fence');
select is(public.search_lesson_text(E'a\n:::quiz item="q" ref="s1/1"\n:::\nb'), E'a\nb',
  'search_lesson_text: bỏ dòng :::quiz tham chiếu (và dòng ::: ngay sau)');
select is(public.search_lesson_text(E'a\n:::QUIZ\n{"answer":"A"}\n:::\nb'), E'a\nb',
  'search_lesson_text: bỏ khối :::quiz viết thẳng (không phân biệt hoa thường)');
select is(public.search_lesson_text(E'a\n:::quiz\n{"x":1}\n\n# H\nb'), E'a\n# H\nb',
  'search_lesson_text: khối chưa đóng dừng ở heading');
select is(public.search_lesson_text(E'a\n```\n:::quiz\n```\nb'), E'a\n```\n    :::quiz\n```\nb',
  'search_lesson_text: :::quiz trong fence là chữ thường');
select is(public.search_lesson_text(E'Tên\n===\n\nCon\n---\n\n- mục\n---'),
  E'# Tên\n\n## Con\n\n- mục\n---', 'search_lesson_text: setext → ATX, không ghép sau mục danh sách');
select is(public.search_lesson_text(E':::note\nchữ\n:::'), E':::note\nchữ\n:::',
  'search_lesson_text: khối ::: khác giữ nguyên');
select is(public.search_lesson_text(null), '', 'search_lesson_text(null) = rỗng');

-- lesson_search: bảng phụ không client nào đọc được, trigger giữ đồng bộ ----------------------

select ok((select relrowsecurity from pg_class where oid = 'public.lesson_search'::regclass),
  'lesson_search bật RLS');
select is((select count(*)::int from pg_policies
           where schemaname = 'public' and tablename = 'lesson_search'), 0,
  'lesson_search không có policy nào');
select ok(not has_table_privilege(r, 'public.lesson_search', p), format('%s không %s lesson_search', r, p))
from unnest(array['anon', 'authenticated']) as r,
     unnest(array['select', 'insert', 'update', 'delete']) as p;
select is((select count(*)::int from public.lessons l
           where not exists (select 1 from public.lesson_search s where s.item_id = l.item_id)), 0,
  'Mọi dòng lessons có dòng lesson_search');

update public.lessons set body_md = E'## Mới\n\nChữ narwhalnew.' where item_id = tests.id('crlf');
select tests.login('visitor');
select is((select count(*)::int from tests.hits('narwhalnew', array['lesson'])), 1,
  'Sửa thân bài: chữ mới tìm được ngay (trigger)');
select is((select count(*)::int from tests.hits('lemurcr', array['lesson'])), 0,
  '… chữ cũ không còn khớp');
reset role;
select is((select ls.updated_at from public.lesson_search ls where ls.item_id = tests.id('crlf')),
          now(), 'lesson_search.updated_at cập nhật');
delete from public.items where id = tests.id('crlf');
select is((select count(*)::int from public.lesson_search where item_id = tests.id('crlf')), 0,
  'Xoá mục: dòng lesson_search xoá theo (cascade)');

-- Thân bài hợp lệ mà tsvector vượt 1 MB: vẫn lưu được (review W6 mục 2). 100 000 từ 2 ký tự
-- CJK Ext-B (4 byte) khác nhau, 299 999 ký tự.
insert into public.items (id, space_id, type, slug, title, status)
values (tests.id('big'), tests.id('D'), 'lesson', 'bai-lon', 'Bài lớn', 'draft');
select lives_ok(format('update public.lessons set body_md = %L where item_id = %L',
  (select string_agg(chr(131072 + (i % 40000)) || chr(131072 + (i / 40000)), ' ')
   from generate_series(1, 100000) as g(i)), tests.id('big')),
  'Lưu thân bài 299 999 ký tự có tsvector > 1 MB không lỗi');
select ok((select length(ls.tsv) > 1000 from public.lesson_search ls where ls.item_id = tests.id('big')),
  '… lesson_search giữ tsvector đã cắt cho vừa');
select ok(octet_length(public.search_lesson_tsv(repeat('ab ', 1000))::text) > 0,
  'search_lesson_tsv chữ thường: chạy bình thường');

-- Hiệu năng: 30 bài × ~20 000 ký tự, seqscan bật, gọi bằng anon (statement_timeout 3 s). Trước khi
-- sửa: ~9 s cho câu phổ biến. Ngưỡng 2 s để chừa chỗ cho máy CI chậm.
insert into public.spaces (id, slug, title, visibility, status, listed)
values ('00000000-0000-0000-0000-00000000f019', 'sr-perf', 'Hiệu năng', 'public', 'draft', true);
insert into public.items (space_id, type, slug, title, status)
select '00000000-0000-0000-0000-00000000f019', 'lesson', 'bai-' || g, 'Bài ' || g, 'published'
from generate_series(1, 30) as g;
update public.lessons l
set body_md = (select string_agg('Các bạn học sinh cần nắm vững khái niệm vật chất và ý thức số '
                                 || (k % 50) || '.', E'\n')
               from generate_series(1, 300) as k)
from public.items i
where i.id = l.item_id and i.space_id = '00000000-0000-0000-0000-00000000f019';
update public.spaces set status = 'published' where id = '00000000-0000-0000-0000-00000000f019';
analyze public.lessons;
analyze public.lesson_search;
analyze public.items;

create table tests.timing (q text primary key, ms numeric, total int);
grant insert, select on tests.timing to anon;
create function tests.time_search(p_q text) returns void language plpgsql as $$
declare
  v_t timestamptz := clock_timestamp();
  v jsonb;
begin
  v := public.search_content(p_q, null, null, 50, 0);
  insert into tests.timing values (p_q, extract(epoch from clock_timestamp() - v_t) * 1000,
                                   (v ->> 'total_estimate')::int);
end;
$$;
grant execute on function tests.time_search(text) to anon;
select tests.login('visitor');
select tests.time_search('vat chat');
select tests.time_search('cac b');
select tests.time_search('zzzrare');
reset role;
select ok(t.ms < 2000, format('Hiệu năng "%s": %s ms (%s kết quả)', t.q, round(t.ms), t.total))
from tests.timing t order by t.q;
select ok((select total >= 30 from tests.timing where q = 'vat chat'), '… câu phổ biến khớp cả 30 bài');

-- Ghi thẳng vẫn chạy sau 019 (biểu thức index gọi hàm với quyền người ghi) ----------------------

create table tests.vars (name text primary key, id uuid);
grant insert, select on tests.vars to anon, authenticated;
create function tests.create_space(p_slug text) returns uuid language plpgsql as $$
declare
  v uuid;
begin
  insert into public.spaces (slug, title, description_md) values (p_slug, 'Biên tập Kvasir', 'Mô tả')
  returning id into v;
  return v;
end;
$$;
create function tests.create_item(p_space uuid, p_type text, p_slug text) returns uuid
language plpgsql as $$
declare
  v uuid;
begin
  insert into public.items (space_id, type, slug, title, summary, group_label)
  values (p_space, p_type, p_slug, 'Mục Kvasir', 'Tóm tắt', 'Nhóm')
  returning id into v;
  return v;
end;
$$;
grant execute on all functions in schema tests to anon, authenticated;

select tests.login('editor');
select lives_ok($$ insert into tests.vars values ('space', tests.create_space('sr-bien-tap')) $$,
  'Biên tập viên tạo không gian bằng INSERT … RETURNING sau 019');
select lives_ok($$ insert into tests.vars values
                     ('item', tests.create_item((select id from tests.vars where name = 'space'),
                                                'quiz', 'quiz-moi')) $$,
  'Biên tập viên thêm mục bằng INSERT … RETURNING sau 019');
select lives_ok($$ update public.items set title = 'Đổi tên', summary = 'Khác'
                   where id = (select id from tests.vars where name = 'item') $$,
  'Biên tập viên sửa tiêu đề mục');
select lives_ok($$ update public.spaces set title = 'Đổi tên', description_md = 'Khác'
                   where id = (select id from tests.vars where name = 'space') $$,
  'Biên tập viên sửa không gian');
select lives_ok($$ insert into public.quiz_sections (quiz_id, key, title)
                   values ((select id from tests.vars where name = 'item'), 's1', 'Phần 1') $$,
  'Biên tập viên thêm phần quiz bằng INSERT');
select lives_ok($$ insert into public.questions (quiz_id, section_id, number, type, stem_md, options, answer)
                   values ((select id from tests.vars where name = 'item'),
                           (select s.id from public.quiz_sections s
                            where s.quiz_id = (select id from tests.vars where name = 'item')),
                           1, 'single', 'Câu **mới** Kvasir',
                           '[{"id":"a","md":"A"},{"id":"b","md":"B"}]', '"a"') $$,
  'Biên tập viên thêm câu hỏi bằng INSERT (index questions)');
select lives_ok($$ update public.questions set stem_md = 'Câu đã sửa', options = '[{"id":"a","md":"X"},{"id":"b","md":"Y"}]'
                   where quiz_id = (select id from tests.vars where name = 'item') $$,
  'Biên tập viên sửa đề / phương án bằng UPDATE');
select lives_ok($$ insert into tests.vars values
                     ('lesson', tests.create_item((select id from tests.vars where name = 'space'),
                                                  'lesson', 'bai-moi')) $$,
  'Biên tập viên thêm bài học (trigger tạo dòng lessons, index lessons)');
select is(public.search_content('kvasir', (select id from tests.vars where name = 'space')),
  '{"hits": [], "total_estimate": 0}'::jsonb,
  'Không gian nháp của chính biên tập viên không lên kết quả (S1)');
reset role;

-- Quyền hàm -----------------------------------------------------------------------------

select ok(has_function_privilege(r, f, 'execute'), format('%s gọi được %s', r, f))
from unnest(array['anon', 'authenticated']) as r,
     unnest(array['public.search_normalize(text)', 'public.question_options_text(jsonb)',
                  'public.search_content(text, uuid, text[], integer, integer)']) as f;
select ok(not has_function_privilege(r, f, 'execute'), format('%s không gọi được hàm phụ %s', r, f))
from unnest(array['anon', 'authenticated']) as r,
     unnest(array['public.search_space_visible(uuid)', 'public.search_strip_md(text)',
                  'public.search_excerpt(text, text[], integer, boolean)',
                  'public.search_lesson_text(text)', 'public.search_lesson_tsv(text)',
                  'public.lessons_search_sync()']) as f;
select ok(p.prosecdef and 'search_path=""' = any (p.proconfig),
          format('%s: security definer, search_path rỗng', p.oid::regprocedure))
from pg_proc p
where p.oid in ('public.search_content(text, uuid, text[], integer, integer)'::regprocedure,
                'public.search_space_visible(uuid)'::regprocedure,
                'public.lessons_search_sync()'::regprocedure);
select ok(p.provolatile = 'i', format('%s là immutable', p.oid::regprocedure))
from pg_proc p
where p.oid in ('public.search_normalize(text)'::regprocedure,
                'public.question_options_text(jsonb)'::regprocedure,
                'public.search_lesson_text(text)'::regprocedure);
select is((select array_agg(table_name || '.' || column_name order by table_name, column_name)
           from information_schema.columns
           where table_schema = 'public' and data_type = 'tsvector'),
  array['lesson_search.tsv'],
  'Cột tsvector duy nhất là lesson_search.tsv (spaces / items / questions / lessons không chở tsvector)');
select ok(exists (select 1 from public.app_migrations where id = '019_search'), '019_search đã ghi sổ');

select * from finish();
rollback;

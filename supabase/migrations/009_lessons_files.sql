-- 009_lessons_files.sql · Bài học, file PDF / HTML, ảnh của không gian (Phase 4: P4-01, P4-07, P4-10)
--
-- Làm gì:     bảng lessons (1–1 với mục loại lesson), item_files (1–1 với mục pdf / html),
--             assets (ảnh / file nhỏ của không gian, gọi bằng `asset:<name>` trong Markdown);
--             trigger tự tạo dòng lessons cho mục lesson, kiểm dữ liệu từng bảng, updated_at;
--             RLS chỉ cho đọc (theo can_view_item / can_view_space), mọi thao tác ghi qua RPC:
--             get_lesson, save_lesson, set_item_file, register_asset, rename_asset, delete_assets.
-- Chạy trước: 003_spaces, 004_files, 007_quizzes (dùng lại check_item_child_type, set_updated_at).
-- Chạy lại:   an toàn (create … if not exists, create or replace, drop … if exists).
--
-- Đặc tả: docs/project/baseline/06-data-model.md §4 (lessons, item_files, assets),
--         04-access-control.md §4–5 (R2, D-28), 07-content-formats.md §2 (SVLF v1),
--         src/formats/svlf.ts (computeToc / readingMinutes: client tính, server kiểm hình dạng).
--
-- File trên R2 (D-28): không đổi hàm quyền của 004. Đường dẫn trong các bảng này là đường dẫn
-- tương đối trong khu `content` (không gồm tiền tố `studyvault/content/`), đúng ba đoạn:
--   item_files.storage_path   {space_id}/{item_id}/{uuid}-{tên}      (item_id = mục pdf / html)
--   assets.storage_path       {space_id}/{item_id}/{uuid}-{tên}      (ảnh gắn với một mục)
--                             {space_id}/_shared/{uuid}-{tên}        (item_id null: dùng chung)
-- nên can_read_content_object / can_write_content_object / can_delete_content_object của 004
-- đã phủ đủ: đọc = can_view_item (hoặc can_view_space với _shared), ghi = can_edit_space, xoá
-- được cả khi mục đã bị xoá (dọn file mồ côi). Trigger ở đây bắt đường dẫn phải khớp đúng
-- space_id / item_id của dòng, nên quyền đọc dòng và quyền đọc file luôn trùng nhau.
--
-- Quyết định chỗ 06 chưa rõ (ghi lại vào 06):
--   - lessons.tags: thẻ từ front matter SVLF (items không có cột thẻ). title / summary của front
--     matter ghi vào items (save_lesson nhận luôn trong cùng transaction).
--   - lessons.toc, reading_minutes not null (mặc định [] và 0) để client khỏi xử lý null.
--   - lessons.source: lần nhập gần nhất { format: 'svlf', version: 1, importedAt, via?, template?,
--     templateVersion? }, như quizzes.source; chỉ save_lesson ghi.
--   - assets.name: chữ thường [a-z0-9._-], không kết thúc bằng '.', ≤ 120 ký tự (khớp regex
--     `asset:` của client, vốn bỏ dấu câu dính cuối). Duy nhất trong không gian.
--   - assets thêm sha256, created_by, updated_at; mime: ảnh (png, jpeg, webp, gif, avif) hoặc
--     application/pdf; ≤ 10 MiB. item_files: pdf ≤ 50 MiB, html ≤ 10 MiB (P4-11, P4-15).
--   - Xoá mục xoá luôn dòng lessons / item_files / assets của nó (cascade). File trên R2 thì
--     client gom đường dẫn trước khi xoá mục rồi gọi `files` action `delete` (004 cho phép).
--
-- Mã lỗi: not_found (P0001: không có hoặc không xem được, không lộ sự tồn tại), forbidden
-- (42501: xem được nhưng không sửa được), invalid_input (22023: tham số sai dạng, detail = tên
-- trường), invalid_lesson / invalid_file / invalid_asset (P0001, từ trigger, detail = lý do),
-- item_type_mismatch (P0001), asset_name_taken / asset_path_taken (P0001), asset_immutable (P0001),
-- edit_conflict (P0001: base_updated_at không khớp, có người vừa lưu trước).

-- Bảng --------------------------------------------------------------------------------

create table if not exists public.lessons (
  item_id uuid primary key references public.items (id) on delete cascade,
  -- SVLF không có front matter.
  body_md text not null default '' check (char_length(body_md) <= 500000),
  layout text not null default 'flow' check (layout in ('flow', 'paged')),
  tags text[] not null default '{}' check (cardinality(tags) <= 20),
  -- [{ depth: 2 | 3, text, slug }], client tính khi lưu (computeToc), trigger kiểm hình dạng.
  toc jsonb not null default '[]'::jsonb check (jsonb_typeof(toc) = 'array'),
  reading_minutes int not null default 0 check (reading_minutes between 0 and 10000),
  source jsonb check (source is null or jsonb_typeof(source) = 'object'),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.item_files (
  item_id uuid primary key references public.items (id) on delete cascade,
  storage_path text not null unique check (char_length(storage_path) <= 512),
  original_name text check (char_length(original_name) between 1 and 255),
  mime text not null check (mime in ('application/pdf', 'text/html')),
  size_bytes bigint not null check (size_bytes between 1 and 52428800),
  sha256 text check (sha256 ~ '^[0-9a-f]{64}$'),
  page_count int check (page_count between 1 and 100000),
  -- Chỉ là giao diện (người xem được thì vẫn ký URL đọc được).
  allow_download boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists item_files_sha256_idx on public.item_files (sha256)
  where sha256 is not null;

create table if not exists public.assets (
  id uuid primary key default gen_random_uuid(),
  space_id uuid not null references public.spaces (id) on delete cascade,
  -- null = dùng chung cả không gian (_shared/).
  item_id uuid references public.items (id) on delete cascade,
  name text not null
    check (name ~ '^[a-z0-9]([a-z0-9._-]*[a-z0-9_-])?$' and char_length(name) <= 120),
  storage_path text not null unique check (char_length(storage_path) <= 512),
  mime text not null check (mime in ('image/png', 'image/jpeg', 'image/webp', 'image/gif',
                                     'image/avif', 'application/pdf')),
  size_bytes bigint not null check (size_bytes between 1 and 10485760),
  width int check (width between 1 and 20000),
  height int check (height between 1 and 20000),
  sha256 text check (sha256 ~ '^[0-9a-f]{64}$'),
  created_by uuid references public.profiles (id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (space_id, name)
);

-- unique (space_id, name) phủ FK space_id.
create index if not exists assets_item_idx on public.assets (item_id) where item_id is not null;
create index if not exists assets_sha256_idx on public.assets (space_id, sha256)
  where sha256 is not null;
create index if not exists assets_created_by_idx on public.assets (created_by);

-- Hàm phụ (chỉ hàm security definer khác gọi) -------------------------------------------

-- Đường dẫn file của một dòng phải đúng {space_id}/{item_id hoặc _shared}/{tên}.
create or replace function public.content_path_matches(p_path text, p_space_id uuid, p_item_id uuid)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select public.valid_file_path(p_path)
     and cardinality(string_to_array(p_path, '/')) = 3
     and split_part(p_path, '/', 1) = p_space_id::text
     and split_part(p_path, '/', 2) = coalesce(p_item_id::text, '_shared');
$$;

-- Kiểm quyền trên bài học (item_id). Không có / không xem được = not_found; p_edit mà không sửa
-- được = forbidden. p_edit còn khoá dòng lessons: các lần lưu cùng bài chạy tuần tự.
create or replace function public.lesson_guard(p_item_id uuid, p_edit boolean)
returns void
language plpgsql
volatile
set search_path = ''
as $$
begin
  if p_item_id is null
     or not exists (select 1 from public.lessons l where l.item_id = p_item_id)
     or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if p_edit then
    if not public.can_edit_item(p_item_id) then
      raise exception 'forbidden' using errcode = '42501';
    end if;
    perform 1 from public.lessons l where l.item_id = p_item_id for update;
  end if;
end;
$$;

-- Người gọi xem được dòng asset không (khớp policy assets_select).
create or replace function public.can_view_asset(p_space_id uuid, p_item_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select case when p_item_id is null then public.can_view_space(p_space_id)
              else public.can_view_item(p_item_id) end;
$$;

-- Tên sau `asset:` trong Markdown (khớp assetRefs / extractAssetRefs của client: bỏ dấu câu
-- dính cuối), không trùng, theo thứ tự xuất hiện. Ký tự đứng trước `asset:` so theo ASCII
-- (\w của Postgres gồm cả chữ Unicode, \w của JS thì không: hai bên sẽ lệch).
create or replace function public.markdown_asset_refs(p_md text)
returns text[]
language sql
immutable
set search_path = ''
as $$
  select coalesce(array_agg(r.name order by r.first), '{}')
  from (
    select x.name, min(x.o) as first
    from (
      select rtrim(m.v[1], '.,;:!?') as name, m.o
      from regexp_matches(coalesce(p_md, ''), '(?<![A-Za-z0-9_-])asset:([^\s()"''<>\[\]]+)', 'g')
             with ordinality as m(v, o)
    ) x
    where x.name <> ''
    group by x.name
  ) r;
$$;

-- Trigger -----------------------------------------------------------------------------

-- Mục loại lesson luôn có đúng một dòng lessons (tạo cùng lúc với mục).
create or replace function public.create_lesson_for_item()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.lessons (item_id) values (new.id) on conflict (item_id) do nothing;
  return null;
end;
$$;

drop trigger if exists items_create_lesson on public.items;
create trigger items_create_lesson
  after insert on public.items
  for each row when (new.type = 'lesson')
  execute function public.create_lesson_for_item();

drop trigger if exists lessons_check_type on public.lessons;
create trigger lessons_check_type
  before insert or update of item_id on public.lessons
  for each row execute function public.check_item_child_type('lesson');

-- Kiểm và chuẩn hoá dòng lessons cho mọi đường ghi (RPC, postgres, service_role).
-- Lỗi: invalid_lesson, detail = lý do (body / layout / tags / toc / reading_minutes / source).
create or replace function public.check_lesson_row()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_reason text;
begin
  new.body_md := coalesce(new.body_md, '');
  new.layout := coalesce(new.layout, 'flow');
  new.reading_minutes := coalesce(new.reading_minutes, 0);
  new.toc := coalesce(new.toc, '[]'::jsonb);
  -- Thẻ: cắt khoảng trắng, bỏ trùng (giữ thứ tự).
  new.tags := array(
    select d.t from (select btrim(u.t) as t, min(u.o) as o
                     from unnest(coalesce(new.tags, '{}')) with ordinality as u(t, o)
                     group by btrim(u.t)) as d
    order by d.o);

  if char_length(new.body_md) > 500000 then
    v_reason := 'body';
  elsif new.layout not in ('flow', 'paged') then
    v_reason := 'layout';
  elsif cardinality(new.tags) > 20
        or exists (select 1 from unnest(new.tags) as u(t)
                   where coalesce(u.t, '') !~ '\S' or char_length(u.t) > 50) then
    v_reason := 'tags';
  elsif new.reading_minutes not between 0 and 10000 then
    v_reason := 'reading_minutes';
  elsif new.source is not null and jsonb_typeof(new.source) <> 'object' then
    v_reason := 'source';
  elsif jsonb_typeof(new.toc) <> 'array' or jsonb_array_length(new.toc) > 1000 then
    v_reason := 'toc';
  elsif exists (select 1 from jsonb_array_elements(new.toc) as a(e)
                where jsonb_typeof(a.e) <> 'object'
                   or jsonb_typeof(a.e -> 'depth') is distinct from 'number'
                   or (a.e ->> 'depth') !~ '^[1-6]$'
                   or jsonb_typeof(a.e -> 'text') is distinct from 'string'
                   or (a.e ->> 'text') !~ '\S'
                   or char_length(a.e ->> 'text') > 300
                   or jsonb_typeof(a.e -> 'slug') is distinct from 'string'
                   or (a.e ->> 'slug') !~ '^[a-z0-9]+(-[a-z0-9]+)*$'
                   or char_length(a.e ->> 'slug') > 100)
        or jsonb_array_length(new.toc)
             <> (select count(distinct a.e ->> 'slug') from jsonb_array_elements(new.toc) as a(e)) then
    v_reason := 'toc';
  end if;

  if v_reason is not null then
    raise exception 'invalid_lesson' using errcode = 'P0001', detail = v_reason;
  end if;

  -- Chỉ giữ { depth, text, slug } của mỗi mục.
  new.toc := coalesce(
    (select jsonb_agg(jsonb_build_object('depth', (a.e ->> 'depth')::int, 'text', a.e ->> 'text',
                                         'slug', a.e ->> 'slug') order by a.o)
     from jsonb_array_elements(new.toc) with ordinality as a(e, o)),
    '[]'::jsonb);
  return new;
end;
$$;

drop trigger if exists lessons_check_row on public.lessons;
create trigger lessons_check_row
  before insert or update on public.lessons
  for each row execute function public.check_lesson_row();

drop trigger if exists lessons_set_updated_at on public.lessons;
create trigger lessons_set_updated_at
  before update on public.lessons
  for each row execute function public.set_updated_at();

-- item_files: mục phải là pdf / html, mime khớp loại mục, đường dẫn đúng thư mục của mục.
-- Security definer: đọc items bỏ qua RLS.
create or replace function public.check_item_file_row()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_type text;
  v_space uuid;
  v_reason text;
begin
  if tg_op = 'UPDATE' and new.item_id is distinct from old.item_id then
    raise exception 'item_type_mismatch' using errcode = 'P0001', detail = 'item_id_immutable';
  end if;
  select i.type, i.space_id into v_type, v_space from public.items i where i.id = new.item_id;
  if v_type is null or v_type not in ('pdf', 'html') then
    raise exception 'item_type_mismatch' using errcode = 'P0001',
      detail = format('Cần mục loại pdf hoặc html, mục này loại %s.', coalesce(v_type, '?'));
  end if;

  new.original_name := nullif(btrim(new.original_name), '');
  new.allow_download := coalesce(new.allow_download, true);

  -- Một đường dẫn R2 chỉ thuộc một dòng của item_files hoặc assets (unique từng bảng không chặn
  -- chéo): nếu không, xoá dòng này trả đường dẫn và client xoá mất file của dòng kia.
  -- Khoá theo đường dẫn để hai lần ghi song song vào hai bảng chạy tuần tự (cùng khoá với
  -- check_asset_row).
  perform pg_advisory_xact_lock(hashtext('studyvault.content_path'), hashtext(new.storage_path));

  if not public.content_path_matches(new.storage_path, v_space, new.item_id) then
    v_reason := 'storage_path';
  elsif exists (select 1 from public.assets a where a.storage_path = new.storage_path) then
    v_reason := 'storage_path';
  elsif new.mime is distinct from (case v_type when 'pdf' then 'application/pdf' else 'text/html' end) then
    v_reason := 'mime';
  elsif new.size_bytes is null or new.size_bytes < 1
        or new.size_bytes > (case v_type when 'pdf' then 52428800 else 10485760 end) then
    v_reason := 'size_bytes';
  elsif new.page_count is not null and (v_type <> 'pdf' or new.page_count not between 1 and 100000) then
    v_reason := 'page_count';
  elsif new.sha256 is not null and new.sha256 !~ '^[0-9a-f]{64}$' then
    v_reason := 'sha256';
  elsif char_length(new.original_name) > 255 then
    v_reason := 'original_name';
  end if;

  if v_reason is not null then
    raise exception 'invalid_file' using errcode = 'P0001', detail = v_reason;
  end if;
  return new;
end;
$$;

drop trigger if exists item_files_check_row on public.item_files;
create trigger item_files_check_row
  before insert or update on public.item_files
  for each row execute function public.check_item_file_row();

drop trigger if exists item_files_set_updated_at on public.item_files;
create trigger item_files_set_updated_at
  before update on public.item_files
  for each row execute function public.set_updated_at();

-- assets: mục (nếu có) cùng không gian, đường dẫn đúng thư mục; sau khi tạo chỉ đổi được tên
-- (file trên R2 nằm ở đúng đường dẫn đó). Security definer: đọc items bỏ qua RLS.
create or replace function public.check_asset_row()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_reason text;
begin
  if tg_op = 'UPDATE' then
    if new.space_id is distinct from old.space_id or new.item_id is distinct from old.item_id
       or new.storage_path is distinct from old.storage_path or new.mime is distinct from old.mime
       or new.size_bytes is distinct from old.size_bytes or new.width is distinct from old.width
       or new.height is distinct from old.height or new.sha256 is distinct from old.sha256
       or new.created_by is distinct from old.created_by
       or new.created_at is distinct from old.created_at then
      raise exception 'asset_immutable' using errcode = 'P0001';
    end if;
  elsif new.created_by is null then
    new.created_by := (select p.id from public.profiles p where p.id = auth.uid());
  end if;

  if new.name is null or new.name !~ '^[a-z0-9]([a-z0-9._-]*[a-z0-9_-])?$'
     or char_length(new.name) > 120 then
    v_reason := 'name';
  elsif new.item_id is not null
        and not exists (select 1 from public.items i
                        where i.id = new.item_id and i.space_id = new.space_id) then
    v_reason := 'item';
  elsif not public.content_path_matches(new.storage_path, new.space_id, new.item_id) then
    v_reason := 'storage_path';
  elsif new.mime is null or new.mime not in ('image/png', 'image/jpeg', 'image/webp', 'image/gif',
                                             'image/avif', 'application/pdf') then
    v_reason := 'mime';
  elsif new.size_bytes is null or new.size_bytes not between 1 and 10485760 then
    v_reason := 'size_bytes';
  elsif (new.width is not null and new.width not between 1 and 20000)
        or (new.height is not null and new.height not between 1 and 20000) then
    v_reason := 'dimensions';
  elsif new.sha256 is not null and new.sha256 !~ '^[0-9a-f]{64}$' then
    v_reason := 'sha256';
  end if;

  if v_reason is not null then
    raise exception 'invalid_asset' using errcode = 'P0001', detail = v_reason;
  end if;

  -- Đường dẫn đã thuộc item_files (xem check_item_file_row) = asset_path_taken, như khi trùng
  -- đường dẫn của asset khác. storage_path không đổi sau khi tạo nên chỉ cần kiểm lúc insert.
  if tg_op = 'INSERT' then
    perform pg_advisory_xact_lock(hashtext('studyvault.content_path'), hashtext(new.storage_path));
    if exists (select 1 from public.item_files f where f.storage_path = new.storage_path) then
      raise exception 'asset_path_taken' using errcode = 'P0001';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists assets_check_row on public.assets;
create trigger assets_check_row
  before insert or update on public.assets
  for each row execute function public.check_asset_row();

drop trigger if exists assets_set_updated_at on public.assets;
create trigger assets_set_updated_at
  before update on public.assets
  for each row execute function public.set_updated_at();

-- Mục lesson tạo trước file này (nếu có) cũng cần dòng lessons.
insert into public.lessons (item_id)
select i.id from public.items i where i.type = 'lesson'
on conflict (item_id) do nothing;

-- RLS ---------------------------------------------------------------------------------
-- Chỉ có policy đọc. Không cấp insert / update / delete cho anon / authenticated: mọi thao tác
-- ghi đi qua RPC (security definer, tự kiểm can_edit_*), nên trigger kiểm dữ liệu không bao giờ
-- chạy trước RLS với người không có quyền (không lộ lý do lỗi của dòng không xem được).

alter table public.lessons enable row level security;
alter table public.item_files enable row level security;
alter table public.assets enable row level security;

drop policy if exists lessons_select on public.lessons;
create policy lessons_select on public.lessons
  for select to anon, authenticated
  using (public.can_view_item(item_id));

drop policy if exists item_files_select on public.item_files;
create policy item_files_select on public.item_files
  for select to anon, authenticated
  using (public.can_view_item(item_id));

drop policy if exists assets_select on public.assets;
create policy assets_select on public.assets
  for select to anon, authenticated
  using (public.can_view_asset(space_id, item_id));

revoke all on table public.lessons from anon, authenticated;
grant select on table public.lessons to anon, authenticated;

revoke all on table public.item_files from anon, authenticated;
grant select on table public.item_files to anon, authenticated;

revoke all on table public.assets from anon, authenticated;
grant select on table public.assets to anon, authenticated;

-- RPC: đọc ------------------------------------------------------------------------------

-- Cả bài học + ảnh mà thân bài gọi tới (`asset:<name>`) và người gọi xem được (đường dẫn R2
-- tương đối; ký URL là việc của Edge Function `files`). source chỉ có với người sửa được.
-- Tên `asset:` không có trong kết quả = chưa upload hoặc không xem được (giao diện báo thiếu).
create or replace function public.get_lesson(p_item_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_result jsonb;
begin
  if p_item_id is null
     or not exists (select 1 from public.lessons l where l.item_id = p_item_id)
     or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;

  select jsonb_build_object(
    'item_id', l.item_id,
    'space_id', i.space_id,
    'title', i.title,
    'summary', i.summary,
    'body_md', l.body_md,
    'layout', l.layout,
    'tags', to_jsonb(l.tags),
    'toc', l.toc,
    'reading_minutes', l.reading_minutes,
    'source', case when public.can_edit_item(l.item_id) then l.source end,
    'updated_at', l.updated_at,
    'assets', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', a.id, 'name', a.name, 'item_id', a.item_id, 'storage_path', a.storage_path,
               'mime', a.mime, 'width', a.width, 'height', a.height)
             order by a.name)
      from public.assets a
      where a.space_id = i.space_id
        and a.name = any (public.markdown_asset_refs(l.body_md))
        and (a.item_id is null or a.item_id = l.item_id or public.can_view_item(a.item_id))),
      '[]'::jsonb)
  ) into v_result
  from public.lessons l
  join public.items i on i.id = l.item_id
  where l.item_id = p_item_id;

  return v_result;
end;
$$;

-- RPC: ghi ------------------------------------------------------------------------------

-- p_lesson: các khoá được gửi mới đổi. { body_md?, toc?, reading_minutes?, layout?, tags?,
-- title?, summary?, source?, base_updated_at? }.
--   body_md đi kèm bắt buộc toc + reading_minutes (client tính lại khi thân bài đổi).
--   title / summary ghi vào items (front matter SVLF).
--   source (object): ghi { format: 'svlf', version: 1, importedAt: now() } + via / template /
--     templateVersion hợp lệ (khoá lạ bỏ qua, như 008); null = xoá.
--   base_updated_at: updated_at client đã đọc; khác hiện tại = edit_conflict (không ghi gì).
-- Trả { item_id, updated_at, toc, reading_minutes, tags }.
create or replace function public.save_lesson(p_item_id uuid, p_lesson jsonb)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_key text;
  v_row public.lessons;
  v_base timestamptz;
  v_title text;
  v_summary text;
  v_src jsonb;
  v_source jsonb;
begin
  perform public.lesson_guard(p_item_id, true);
  if jsonb_typeof(p_lesson) is distinct from 'object' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'not_object';
  end if;
  for v_key in select jsonb_object_keys(p_lesson) loop
    if v_key not in ('body_md', 'toc', 'reading_minutes', 'layout', 'tags', 'title', 'summary',
                     'source', 'base_updated_at') then
      raise exception 'invalid_input' using errcode = '22023', detail = 'unknown_key:' || v_key;
    end if;
  end loop;

  select * into v_row from public.lessons l where l.item_id = p_item_id;

  if p_lesson ? 'base_updated_at' then
    if jsonb_typeof(p_lesson -> 'base_updated_at') is distinct from 'string' then
      raise exception 'invalid_input' using errcode = '22023', detail = 'base_updated_at';
    end if;
    begin
      v_base := (p_lesson ->> 'base_updated_at')::timestamptz;
    exception when others then
      raise exception 'invalid_input' using errcode = '22023', detail = 'base_updated_at';
    end;
    if v_base is distinct from v_row.updated_at then
      raise exception 'edit_conflict' using errcode = 'P0001';
    end if;
  end if;

  if p_lesson ? 'body_md' then
    if jsonb_typeof(p_lesson -> 'body_md') is distinct from 'string' then
      raise exception 'invalid_input' using errcode = '22023', detail = 'body_md';
    end if;
    if not (p_lesson ? 'toc' and p_lesson ? 'reading_minutes') then
      raise exception 'invalid_input' using errcode = '22023', detail = 'toc';
    end if;
    v_row.body_md := p_lesson ->> 'body_md';
  end if;

  if p_lesson ? 'toc' then
    if jsonb_typeof(p_lesson -> 'toc') is distinct from 'array' then
      raise exception 'invalid_input' using errcode = '22023', detail = 'toc';
    end if;
    v_row.toc := p_lesson -> 'toc';
  end if;

  if p_lesson ? 'reading_minutes' then
    if jsonb_typeof(p_lesson -> 'reading_minutes') is distinct from 'number'
       or (p_lesson ->> 'reading_minutes') !~ '^[0-9]{1,5}$' then
      raise exception 'invalid_input' using errcode = '22023', detail = 'reading_minutes';
    end if;
    v_row.reading_minutes := (p_lesson ->> 'reading_minutes')::int;
  end if;

  if p_lesson ? 'layout' then
    if jsonb_typeof(p_lesson -> 'layout') is distinct from 'string' then
      raise exception 'invalid_input' using errcode = '22023', detail = 'layout';
    end if;
    v_row.layout := p_lesson ->> 'layout';
  end if;

  if p_lesson ? 'tags' then
    if jsonb_typeof(p_lesson -> 'tags') is distinct from 'array'
       or exists (select 1 from jsonb_array_elements(p_lesson -> 'tags') as a(e)
                  where jsonb_typeof(a.e) <> 'string') then
      raise exception 'invalid_input' using errcode = '22023', detail = 'tags';
    end if;
    v_row.tags := array(select a.e from jsonb_array_elements_text(p_lesson -> 'tags')
                          with ordinality as a(e, o) order by a.o);
  end if;

  if p_lesson ? 'title' then
    v_title := btrim(p_lesson ->> 'title');
    if jsonb_typeof(p_lesson -> 'title') is distinct from 'string'
       or v_title = '' or char_length(v_title) > 200 then
      raise exception 'invalid_input' using errcode = '22023', detail = 'title';
    end if;
  end if;

  if p_lesson ? 'summary' then
    if jsonb_typeof(p_lesson -> 'summary') not in ('string', 'null') then
      raise exception 'invalid_input' using errcode = '22023', detail = 'summary';
    end if;
    v_summary := nullif(btrim(p_lesson ->> 'summary'), '');
    if char_length(v_summary) > 500 then
      raise exception 'invalid_input' using errcode = '22023', detail = 'summary';
    end if;
  end if;

  if p_lesson ? 'source' then
    v_src := p_lesson -> 'source';
    if jsonb_typeof(v_src) = 'null' then
      v_row.source := null;
    elsif jsonb_typeof(v_src) = 'object' then
      v_source := jsonb_build_object('format', 'svlf', 'version', 1, 'importedAt', now());
      if v_src ->> 'via' in ('ai-paste', 'file', 'legacy', 'editor') then
        v_source := v_source || jsonb_build_object('via', v_src ->> 'via');
      end if;
      if jsonb_typeof(v_src -> 'template') = 'string'
         and (v_src ->> 'template') ~ '^[a-z0-9]+(-[a-z0-9]+)*$'
         and char_length(v_src ->> 'template') <= 40 then
        v_source := v_source || jsonb_build_object('template', v_src ->> 'template');
      end if;
      if jsonb_typeof(v_src -> 'templateVersion') = 'number'
         and (v_src ->> 'templateVersion') ~ '^[1-9][0-9]{0,3}$' then
        v_source := v_source
          || jsonb_build_object('templateVersion', (v_src ->> 'templateVersion')::int);
      end if;
      v_row.source := v_source;
    else
      raise exception 'invalid_input' using errcode = '22023', detail = 'source';
    end if;
  end if;

  -- Trigger check_lesson_row kiểm độ dài thân bài, layout, thẻ, toc (invalid_lesson).
  update public.lessons l
  set body_md = v_row.body_md,
      toc = v_row.toc,
      reading_minutes = v_row.reading_minutes,
      layout = v_row.layout,
      tags = v_row.tags,
      source = v_row.source
  where l.item_id = p_item_id
  returning * into v_row;

  if p_lesson ? 'title' or p_lesson ? 'summary' then
    update public.items i
    set title = coalesce(v_title, i.title),
        summary = case when p_lesson ? 'summary' then v_summary else i.summary end
    where i.id = p_item_id;
  end if;

  return jsonb_build_object(
    'item_id', v_row.item_id,
    'updated_at', v_row.updated_at,
    'toc', v_row.toc,
    'reading_minutes', v_row.reading_minutes,
    'tags', to_jsonb(v_row.tags));
end;
$$;

-- Gắn file (đã PUT lên R2 qua `files` sign-upload) vào mục pdf / html, hoặc sửa thuộc tính.
-- p_file: { storage_path?, mime?, size_bytes?, original_name?, sha256?, page_count?,
--           allow_download? }.
--   Có storage_path = thay file: mime, size_bytes bắt buộc; original_name / sha256 / page_count
--     không gửi thì thành null; allow_download không gửi thì giữ (mặc định true).
--   Không storage_path = chỉ sửa các khoá được gửi (allow_download, original_name, page_count);
--     mục chưa có file thì invalid_input.
-- Trả { item_file: {...}, previous_path }: previous_path = file cũ cần xoá khỏi R2 (null nếu
-- không thay hoặc trùng đường dẫn).
create or replace function public.set_item_file(p_item_id uuid, p_file jsonb)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_type text;
  v_key text;
  v_old public.item_files;
  v_row public.item_files;
  v_prev text;
begin
  if p_item_id is null or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_item(p_item_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  -- Khoá mục: các lần gắn file cùng mục chạy tuần tự.
  select i.type into v_type from public.items i where i.id = p_item_id for update;
  if v_type not in ('pdf', 'html') then
    raise exception 'item_type_mismatch' using errcode = 'P0001';
  end if;
  if jsonb_typeof(p_file) is distinct from 'object' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'not_object';
  end if;
  for v_key in select jsonb_object_keys(p_file) loop
    if v_key not in ('storage_path', 'mime', 'size_bytes', 'original_name', 'sha256',
                     'page_count', 'allow_download') then
      raise exception 'invalid_input' using errcode = '22023', detail = 'unknown_key:' || v_key;
    end if;
  end loop;
  -- Kiểu JSON của từng khoá (giá trị do trigger check_item_file_row kiểm).
  if jsonb_typeof(p_file -> 'storage_path') not in ('string') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'storage_path';
  end if;
  if jsonb_typeof(p_file -> 'mime') not in ('string') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'mime';
  end if;
  if jsonb_typeof(p_file -> 'size_bytes') not in ('number')
     or (p_file ->> 'size_bytes') !~ '^[0-9]{1,12}$' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'size_bytes';
  end if;
  if jsonb_typeof(p_file -> 'original_name') not in ('string', 'null') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'original_name';
  end if;
  if jsonb_typeof(p_file -> 'sha256') not in ('string', 'null') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'sha256';
  end if;
  if jsonb_typeof(p_file -> 'page_count') not in ('number', 'null')
     or (jsonb_typeof(p_file -> 'page_count') = 'number'
         and (p_file ->> 'page_count') !~ '^[0-9]{1,6}$') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'page_count';
  end if;
  if jsonb_typeof(p_file -> 'allow_download') not in ('boolean') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'allow_download';
  end if;

  select * into v_old from public.item_files f where f.item_id = p_item_id;

  if p_file ? 'storage_path' then
    if not (p_file ? 'mime') then
      raise exception 'invalid_input' using errcode = '22023', detail = 'mime';
    end if;
    if not (p_file ? 'size_bytes') then
      raise exception 'invalid_input' using errcode = '22023', detail = 'size_bytes';
    end if;
    insert into public.item_files as f (item_id, storage_path, original_name, mime, size_bytes,
                                        sha256, page_count, allow_download)
    values (p_item_id, p_file ->> 'storage_path', p_file ->> 'original_name', p_file ->> 'mime',
            (p_file ->> 'size_bytes')::bigint, p_file ->> 'sha256',
            (p_file ->> 'page_count')::int,
            coalesce((p_file ->> 'allow_download')::boolean, v_old.allow_download, true))
    on conflict (item_id) do update
      set storage_path = excluded.storage_path,
          original_name = excluded.original_name,
          mime = excluded.mime,
          size_bytes = excluded.size_bytes,
          sha256 = excluded.sha256,
          page_count = excluded.page_count,
          allow_download = excluded.allow_download
    returning * into v_row;
    if v_old.storage_path is distinct from v_row.storage_path then
      v_prev := v_old.storage_path;
    end if;
  else
    if v_old.item_id is null then
      raise exception 'invalid_input' using errcode = '22023', detail = 'storage_path';
    end if;
    if p_file ? 'mime' or p_file ? 'size_bytes' or p_file ? 'sha256' then
      raise exception 'invalid_input' using errcode = '22023', detail = 'storage_path';
    end if;
    update public.item_files f
    set allow_download = coalesce((p_file ->> 'allow_download')::boolean, f.allow_download),
        original_name = case when p_file ? 'original_name' then p_file ->> 'original_name'
                             else f.original_name end,
        page_count = case when p_file ? 'page_count' then (p_file ->> 'page_count')::int
                          else f.page_count end
    where f.item_id = p_item_id
    returning * into v_row;
  end if;

  return jsonb_build_object('item_file', to_jsonb(v_row), 'previous_path', v_prev);
end;
$$;

-- Đăng ký ảnh / file nhỏ đã PUT lên R2. p_asset: { name, storage_path, mime, size_bytes,
-- item_id?, width?, height?, sha256? }. Tên trùng trong không gian = asset_name_taken.
-- Trả dòng asset vừa tạo.
create or replace function public.register_asset(p_space_id uuid, p_asset jsonb)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_key text;
  v_item uuid;
  v_row public.assets;
  v_constraint text;
begin
  if p_space_id is null or not public.can_view_space(p_space_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_space(p_space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if jsonb_typeof(p_asset) is distinct from 'object' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'not_object';
  end if;
  for v_key in select jsonb_object_keys(p_asset) loop
    if v_key not in ('name', 'storage_path', 'mime', 'size_bytes', 'item_id', 'width', 'height',
                     'sha256') then
      raise exception 'invalid_input' using errcode = '22023', detail = 'unknown_key:' || v_key;
    end if;
  end loop;
  if jsonb_typeof(p_asset -> 'name') is distinct from 'string' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'name';
  end if;
  if jsonb_typeof(p_asset -> 'storage_path') is distinct from 'string' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'storage_path';
  end if;
  if jsonb_typeof(p_asset -> 'mime') is distinct from 'string' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'mime';
  end if;
  if jsonb_typeof(p_asset -> 'size_bytes') is distinct from 'number'
     or (p_asset ->> 'size_bytes') !~ '^[0-9]{1,12}$' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'size_bytes';
  end if;
  if jsonb_typeof(p_asset -> 'item_id') not in ('string', 'null') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'item_id';
  end if;
  if jsonb_typeof(p_asset -> 'item_id') = 'string' then
    v_item := public.path_uuid(p_asset ->> 'item_id');
    if v_item is null then
      raise exception 'invalid_input' using errcode = '22023', detail = 'item_id';
    end if;
  end if;
  if jsonb_typeof(p_asset -> 'width') not in ('number', 'null')
     or (jsonb_typeof(p_asset -> 'width') = 'number' and (p_asset ->> 'width') !~ '^[0-9]{1,6}$') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'width';
  end if;
  if jsonb_typeof(p_asset -> 'height') not in ('number', 'null')
     or (jsonb_typeof(p_asset -> 'height') = 'number' and (p_asset ->> 'height') !~ '^[0-9]{1,6}$') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'height';
  end if;
  if jsonb_typeof(p_asset -> 'sha256') not in ('string', 'null') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'sha256';
  end if;

  if exists (select 1 from public.assets a
             where a.space_id = p_space_id and a.name = p_asset ->> 'name') then
    raise exception 'asset_name_taken' using errcode = 'P0001';
  end if;

  begin
    insert into public.assets (space_id, item_id, name, storage_path, mime, size_bytes, width,
                               height, sha256)
    values (p_space_id, v_item, p_asset ->> 'name', p_asset ->> 'storage_path',
            p_asset ->> 'mime', (p_asset ->> 'size_bytes')::bigint, (p_asset ->> 'width')::int,
            (p_asset ->> 'height')::int, p_asset ->> 'sha256')
    returning * into v_row;
  exception when unique_violation then
    -- Gửi song song cùng tên, hoặc đăng ký lại cùng một đường dẫn.
    get stacked diagnostics v_constraint = constraint_name;
    if v_constraint like '%storage_path%' then
      raise exception 'asset_path_taken' using errcode = 'P0001';
    end if;
    raise exception 'asset_name_taken' using errcode = 'P0001';
  end;

  return to_jsonb(v_row);
end;
$$;

-- Đổi tên asset (tham chiếu `asset:` trong bài không tự đổi; giao diện cảnh báo nơi đang dùng).
-- Trả { id, name, old_name }.
create or replace function public.rename_asset(p_asset_id uuid, p_name text)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_old public.assets;
begin
  select * into v_old from public.assets a where a.id = p_asset_id;
  if v_old.id is null or not public.can_view_asset(v_old.space_id, v_old.item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_space(v_old.space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if p_name is null then
    raise exception 'invalid_input' using errcode = '22023', detail = 'name';
  end if;
  if exists (select 1 from public.assets a
             where a.space_id = v_old.space_id and a.name = p_name and a.id <> p_asset_id) then
    raise exception 'asset_name_taken' using errcode = 'P0001';
  end if;
  begin
    update public.assets a set name = p_name where a.id = p_asset_id;
  exception when unique_violation then
    raise exception 'asset_name_taken' using errcode = 'P0001';
  end;
  return jsonb_build_object('id', p_asset_id, 'name', p_name, 'old_name', v_old.name);
end;
$$;

-- Xoá tối đa 200 asset (cùng hay khác không gian), tất cả hoặc không gì. Trả đường dẫn R2 của
-- chúng để client gọi `files` action `delete`.
create or replace function public.delete_assets(p_ids uuid[])
returns text[]
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_id uuid;
  v_space uuid;
  v_item uuid;
  v_paths text[];
begin
  if p_ids is null or cardinality(p_ids) = 0 or cardinality(p_ids) > 200
     or array_position(p_ids, null) is not null then
    raise exception 'invalid_input' using errcode = '22023', detail = 'ids';
  end if;
  foreach v_id in array p_ids loop
    select a.space_id, a.item_id into v_space, v_item from public.assets a where a.id = v_id;
    if not found or not public.can_view_asset(v_space, v_item) then
      raise exception 'not_found' using errcode = 'P0001';
    end if;
    if not public.can_edit_space(v_space) then
      raise exception 'forbidden' using errcode = '42501';
    end if;
  end loop;
  with d as (
    delete from public.assets a where a.id = any (p_ids) returning a.storage_path
  )
  select coalesce(array_agg(d.storage_path order by d.storage_path), '{}') into v_paths from d;
  return v_paths;
end;
$$;

-- Quyền gọi hàm -------------------------------------------------------------------------

-- Supabase cấp EXECUTE thẳng cho anon / authenticated (default privileges), nên thu hồi cả hai.
revoke all on function public.content_path_matches(text, uuid, uuid) from public, anon, authenticated;
revoke all on function public.lesson_guard(uuid, boolean) from public, anon, authenticated;
revoke all on function public.can_view_asset(uuid, uuid) from public, anon, authenticated;
revoke all on function public.markdown_asset_refs(text) from public, anon, authenticated;
revoke all on function public.create_lesson_for_item() from public, anon, authenticated;
revoke all on function public.check_lesson_row() from public, anon, authenticated;
revoke all on function public.check_item_file_row() from public, anon, authenticated;
revoke all on function public.check_asset_row() from public, anon, authenticated;
revoke all on function public.get_lesson(uuid) from public, anon, authenticated;
revoke all on function public.save_lesson(uuid, jsonb) from public, anon, authenticated;
revoke all on function public.set_item_file(uuid, jsonb) from public, anon, authenticated;
revoke all on function public.register_asset(uuid, jsonb) from public, anon, authenticated;
revoke all on function public.rename_asset(uuid, text) from public, anon, authenticated;
revoke all on function public.delete_assets(uuid[]) from public, anon, authenticated;

-- Policy assets_select gọi can_view_asset với quyền của người đọc.
grant execute on function public.can_view_asset(uuid, uuid) to anon, authenticated;
grant execute on function public.get_lesson(uuid) to anon, authenticated;
grant execute on function public.save_lesson(uuid, jsonb) to authenticated;
grant execute on function public.set_item_file(uuid, jsonb) to authenticated;
grant execute on function public.register_asset(uuid, jsonb) to authenticated;
grant execute on function public.rename_asset(uuid, text) to authenticated;
grant execute on function public.delete_assets(uuid[]) to authenticated;

-- Ghi sổ ------------------------------------------------------------------------------

insert into public.app_migrations (id) values ('009_lessons_files') on conflict (id) do nothing;

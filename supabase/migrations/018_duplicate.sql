-- 018_duplicate.sql · Nhân bản không gian / mục (Phase 6: P6-05, D-44)
--
-- Làm gì:     RPC duplicate_item (chép một mục sang cùng hoặc khác không gian) và duplicate_space
--             (chép cả không gian) trong một transaction; hàm lõi duplicate_item_core và hàm phụ
--             duplicate_file_segment / duplicate_asset_name / duplicate_rename_asset_refs (không cấp
--             cho client). Trả danh sách cặp file R2 cần chép { from, to, area }: client gọi Edge
--             Function `files` action `copy` (tối đa 200 cặp mỗi lần) sau khi RPC xong.
-- Chạy trước: 017_audit theo thứ tự số (chỉ dùng hàm của 009_lessons_files, 011, 015_trash).
-- Chạy lại:   an toàn (create or replace).
--
-- Luật (04-access-control.md, D-44):
--   - Chép cần quyền SỬA nguồn (can_edit_space), không chỉ quyền xem: quyền xem sẽ cho một
--     biên tập viên chép không gian members / password / restricted họ chỉ được xem ra chỗ khác
--     rồi xuất bản lại.
--   - duplicate_item: can_edit_space(không gian nguồn) + mục nguồn còn sống + can_write_space(đích).
--   - duplicate_space: can_edit_space(nguồn) + nguồn còn sống + can_create_space().
--   - Đường dẫn R2 mới: key chứa {space}/{item} và can_read_content_object so key với dòng, nên
--     bản sao luôn có đường dẫn riêng ({space mới}/{item mới}/{uuid mới}-{tên}).
--   - Mục mới là nháp (duplicate_item); duplicate_space giữ trạng thái từng mục nhưng không gian
--     mới là nháp, private, không mật khẩu, không thành viên / quyền mở khoá, chủ = người gọi.
--   - Không chép: tiến độ học, lượt làm, thống kê câu, ghi chú / dấu trang, lịch sử nhập, thành
--     viên, quyền mở khoá, mật khẩu.
--   - Id của mục / không gian mới do server sinh (trigger 011 / 015 ghi đè id với người gọi không
--     phải admin): luôn đọc bằng RETURNING.
--
-- Mã lỗi: not_found (P0001: không có hoặc không xem được), forbidden (42501: xem được nhưng không
-- sửa được / không tạo được không gian), in_trash (P0001: nguồn hoặc đích trong thùng rác),
-- slug_invalid / slug_taken (P0001; slug_taken detail in_trash khi slug bị dòng trong thùng rác
-- giữ), invalid_input (22023, detail title), too_large (P0001: > 500 mục hoặc > 2000 cặp file),
-- asset_name_conflict (P0001, detail = các tên cách nhau bởi dấu phẩy).

-- Hàm phụ (không cấp cho client) ---------------------------------------------------------

-- Đoạn cuối của đường dẫn R2 cho bản sao: uuid mới + phần tên cũ. `<uuid>-ten.png` → `<uuid mới>-ten.png`;
-- `<uuid>.webp` (ảnh bìa) → `<uuid mới>.webp`; đoạn không bắt đầu bằng uuid → `<uuid mới>-<đoạn>`.
create or replace function public.duplicate_file_segment(p_path text)
returns text
language sql
volatile
set search_path = ''
as $$
  select gen_random_uuid()::text || left(
    case
      when x.seg ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
        then substr(x.seg, 37)
      else '-' || x.seg
    end, 400)
  from (select (string_to_array(p_path, '/'))[cardinality(string_to_array(p_path, '/'))] as seg) x;
$$;

-- Tên asset còn trống trong không gian đích: `ten.png` → `ten-2.png`, `ten-3.png`… (≤ 120 ký tự,
-- đúng regex của assets.name). p_avoid: tên phải tránh thêm (tên của các asset còn chờ chép).
create or replace function public.duplicate_asset_name(p_space_id uuid, p_name text, p_avoid text[])
returns text
language plpgsql
stable
set search_path = ''
as $$
declare
  v_stem text := p_name;
  v_ext text := '';
  v_try text;
  v_k int := 2;
begin
  if p_name ~ '\.[a-z0-9]{1,10}$' then
    v_ext := substring(p_name from '(\.[a-z0-9]{1,10})$');
    v_stem := left(p_name, char_length(p_name) - char_length(v_ext));
  end if;
  loop
    v_try := rtrim(left(v_stem, 120 - char_length(v_ext) - char_length(v_k::text) - 1), '.')
             || '-' || v_k || v_ext;
    exit when not exists (select 1 from public.assets a
                          where a.space_id = p_space_id and a.name = v_try)
              and not (v_try = any (coalesce(p_avoid, '{}')));
    v_k := v_k + 1;
  end loop;
  return v_try;
end;
$$;

-- Đổi `asset:<cũ>` thành `asset:<mới>` trong Markdown, đúng như markdown_asset_refs nhận tên (ký
-- tự đứng trước không phải [A-Za-z0-9_-], sau tên chỉ còn dấu câu rồi tới ký tự ngắt hoặc hết
-- chuỗi). Hai lượt qua chỗ giữ tạm để tên mới trùng một tên cũ khác không bị đổi lần nữa.
create or replace function public.duplicate_rename_asset_refs(p_md text, p_map jsonb)
returns text
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_md text := coalesce(p_md, '');
  v_rec record;
  v_i int := 0;
  v_tags text[] := '{}';
  v_new text[] := '{}';
begin
  if p_map is null or jsonb_typeof(p_map) <> 'object' or p_map = '{}'::jsonb then
    return p_md;
  end if;
  for v_rec in select e.key, e.value from jsonb_each_text(p_map) as e(key, value) order by e.key loop
    v_i := v_i + 1;
    v_tags := v_tags || (chr(1) || 'svdup' || v_i || chr(1));
    v_new := v_new || v_rec.value;
    v_md := regexp_replace(
      v_md,
      '(?<![A-Za-z0-9_-])asset:' || regexp_replace(v_rec.key, '([.\-])', '\\\1', 'g')
        || '(?=[.,;:!?]*([\s()"''<>\[\]]|$))',
      'asset:' || v_tags[v_i],
      'g');
  end loop;
  for v_i in 1 .. cardinality(v_tags) loop
    v_md := replace(v_md, 'asset:' || v_tags[v_i], 'asset:' || v_new[v_i]);
  end loop;
  return v_md;
end;
$$;

-- Lõi chép một mục (đã kiểm quyền ở RPC gọi nó). Trả { item_id, file_copies }.
--   p_status / p_sort_order: trạng thái và thứ tự của mục mới.
--   p_copy_shared: chép ảnh dùng chung (_shared) mà thân bài học gọi tới sang không gian đích
--     (nhân bản mục sang không gian khác). duplicate_space chép mọi ảnh dùng chung một lần trước.
create or replace function public.duplicate_item_core(
  p_src_id uuid, p_target_space_id uuid, p_slug text, p_title text, p_status text,
  p_sort_order int, p_copy_shared boolean
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_src public.items;
  v_new uuid;
  v_copies jsonb := '[]'::jsonb;
  v_body text;
  v_refs text[];
  v_conflicts text[] := '{}';
  v_rename jsonb := '{}'::jsonb;
  v_own_names text[];
  v_a record;
  v_t public.assets;
  v_name text;
  v_path text;
begin
  select * into v_src from public.items i where i.id = p_src_id;

  insert into public.items (space_id, type, slug, title, summary, group_label, sort_order, status,
                            created_by)
  values (p_target_space_id, v_src.type, p_slug, p_title, v_src.summary, v_src.group_label,
          p_sort_order, p_status, auth.uid())
  returning id into v_new;

  if v_src.type = 'link' then
    insert into public.links (item_id, url, note_md)
    select v_new, l.url, l.note_md from public.links l where l.item_id = p_src_id;

  elsif v_src.type = 'quiz' then
    -- Trigger items_create_quiz đã tạo dòng quizzes trống.
    update public.quizzes q
    set settings = s.settings,
        language = s.language,
        source = coalesce(s.source, '{}'::jsonb) || jsonb_build_object('duplicatedFrom', p_src_id)
    from public.quizzes s
    where q.item_id = v_new and s.item_id = p_src_id;

    insert into public.quiz_sections (quiz_id, key, title, description, sort_order)
    select v_new, s.key, s.title, s.description, s.sort_order
    from public.quiz_sections s where s.quiz_id = p_src_id;

    -- Phần mới khớp phần cũ theo key (unique trong quiz). Câu: id mới, cùng số, bỏ cờ cảnh báo.
    insert into public.questions (quiz_id, section_id, number, type, stem_md, options, answer,
                                  explanation_md, lock_options, tags, difficulty, source_ref,
                                  sort_order, flags)
    select v_new, ns.id, q.number, q.type, q.stem_md, q.options, q.answer, q.explanation_md,
           q.lock_options, q.tags, q.difficulty, q.source_ref, q.sort_order, '{}'
    from public.questions q
    join public.quiz_sections os on os.id = q.section_id
    join public.quiz_sections ns on ns.quiz_id = v_new and ns.key = os.key
    where q.quiz_id = p_src_id
    order by os.sort_order, q.sort_order, q.number;

  elsif v_src.type = 'lesson' then
    select l.body_md into v_body from public.lessons l where l.item_id = p_src_id;
    -- Trigger items_create_lesson đã tạo dòng lessons trống.
    update public.lessons n
    set body_md = s.body_md,
        layout = s.layout,
        tags = s.tags,
        toc = s.toc,
        reading_minutes = s.reading_minutes,
        source = case when s.source is null then null
                      else s.source || jsonb_build_object('duplicatedFrom', p_src_id) end
    from public.lessons s
    where n.item_id = v_new and s.item_id = p_src_id;

  elsif v_src.type in ('pdf', 'html') then
    for v_a in select f.* from public.item_files f where f.item_id = p_src_id loop
      v_path := p_target_space_id::text || '/' || v_new::text || '/'
                || public.duplicate_file_segment(v_a.storage_path);
      insert into public.item_files (item_id, storage_path, original_name, mime, size_bytes,
                                     sha256, page_count, allow_download)
      values (v_new, v_path, v_a.original_name, v_a.mime, v_a.size_bytes, v_a.sha256,
              v_a.page_count, v_a.allow_download);
      v_copies := v_copies || jsonb_build_object('from', v_a.storage_path, 'to', v_path,
                                                 'area', 'content');
    end loop;
  end if;

  -- Ảnh dùng chung mà thân bài gọi tới (chép mục sang không gian khác). Kiểm trùng tên trước khi
  -- ghi gì: cùng tên + cùng sha256 ở _shared của đích thì dùng lại; khác thì asset_name_conflict
  -- để bài không bao giờ âm thầm hiện ảnh khác.
  if p_copy_shared and v_src.type = 'lesson' then
    v_refs := public.markdown_asset_refs(v_body);
    for v_a in
      select a.* from public.assets a
      where a.space_id = v_src.space_id and a.item_id is null and a.name = any (v_refs)
      order by a.name
    loop
      select * into v_t from public.assets t
      where t.space_id = p_target_space_id and t.name = v_a.name;
      -- coalesce: sha256 thiếu ở nguồn hoặc đích (cột cho null) → so sánh ra null, phải tính là
      -- xung đột chứ không phải "cùng nội dung".
      if found and not coalesce(v_t.item_id is null and v_t.sha256 = v_a.sha256, false) then
        v_conflicts := v_conflicts || v_a.name;
      end if;
    end loop;
    if cardinality(v_conflicts) > 0 then
      raise exception 'asset_name_conflict' using errcode = 'P0001',
        detail = array_to_string(v_conflicts, ',');
    end if;
    for v_a in
      select a.* from public.assets a
      where a.space_id = v_src.space_id and a.item_id is null and a.name = any (v_refs)
        and not exists (select 1 from public.assets t
                        where t.space_id = p_target_space_id and t.name = a.name)
      order by a.name
    loop
      v_path := p_target_space_id::text || '/_shared/' || public.duplicate_file_segment(v_a.storage_path);
      insert into public.assets (space_id, item_id, name, storage_path, mime, size_bytes, width,
                                 height, sha256)
      values (p_target_space_id, null, v_a.name, v_path, v_a.mime, v_a.size_bytes, v_a.width,
              v_a.height, v_a.sha256);
      v_copies := v_copies || jsonb_build_object('from', v_a.storage_path, 'to', v_path,
                                                 'area', 'content');
    end loop;
  end if;

  -- Ảnh riêng của mục: tên trùng trong không gian đích (luôn vậy khi chép trong cùng không gian)
  -- thì đặt tên mới và đổi `asset:` trong thân bài theo.
  select coalesce(array_agg(a.name), '{}') into v_own_names
  from public.assets a where a.item_id = p_src_id;
  for v_a in select a.* from public.assets a where a.item_id = p_src_id order by a.name loop
    v_name := v_a.name;
    if exists (select 1 from public.assets t
               where t.space_id = p_target_space_id and t.name = v_name) then
      v_name := public.duplicate_asset_name(p_target_space_id, v_a.name, v_own_names);
      v_rename := v_rename || jsonb_build_object(v_a.name, v_name);
    end if;
    v_path := p_target_space_id::text || '/' || v_new::text || '/'
              || public.duplicate_file_segment(v_a.storage_path);
    insert into public.assets (space_id, item_id, name, storage_path, mime, size_bytes, width,
                               height, sha256)
    values (p_target_space_id, v_new, v_name, v_path, v_a.mime, v_a.size_bytes, v_a.width,
            v_a.height, v_a.sha256);
    v_copies := v_copies || jsonb_build_object('from', v_a.storage_path, 'to', v_path,
                                               'area', 'content');
  end loop;

  if v_rename <> '{}'::jsonb and v_src.type = 'lesson' then
    update public.lessons l
    set body_md = public.duplicate_rename_asset_refs(l.body_md, v_rename)
    where l.item_id = v_new;
  end if;

  return jsonb_build_object('item_id', v_new, 'file_copies', v_copies);
end;
$$;

-- RPC ---------------------------------------------------------------------------------

-- Nhân bản một mục vào p_target_space_id (null = cùng không gian). Mục mới là nháp, đứng cuối
-- danh sách. p_slug / p_title null = `<slug>-ban-sao` / `<tiêu đề> (bản sao)`.
-- Trả { item_id, space_id, slug, file_copies: [{ from, to, area }] }.
create or replace function public.duplicate_item(
  p_item_id uuid, p_target_space_id uuid, p_slug text, p_title text
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_src public.items;
  v_target uuid;
  v_slug text;
  v_title text;
  v_res jsonb;
begin
  select * into v_src from public.items i where i.id = p_item_id;
  if not found or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_space(v_src.space_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.item_live(p_item_id) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;

  v_target := coalesce(p_target_space_id, v_src.space_id);
  -- Không gian không tồn tại: not_found trước (admin qua được can_edit_space với mọi uuid, rồi
  -- can_write_space sai sẽ thành in_trash nhầm).
  if not exists (select 1 from public.spaces s where s.id = v_target) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_space(v_target) then
    if public.can_view_space(v_target) then
      raise exception 'forbidden' using errcode = '42501';
    end if;
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_write_space(v_target) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;

  v_slug := coalesce(nullif(btrim(p_slug), ''),
                     rtrim(left(v_src.slug, 72), '-') || '-ban-sao');
  v_title := coalesce(nullif(btrim(p_title), ''), left(v_src.title, 189) || ' (bản sao)');
  if v_slug !~ '^[a-z0-9]+(-[a-z0-9]+)*$' or char_length(v_slug) not between 1 and 80 then
    raise exception 'slug_invalid' using errcode = 'P0001';
  end if;
  if char_length(v_title) > 200 then
    raise exception 'invalid_input' using errcode = '22023', detail = 'title';
  end if;
  if exists (select 1 from public.items x
             where x.space_id = v_target and x.slug = v_slug and x.deleted_at is not null) then
    raise exception 'slug_taken' using errcode = 'P0001', detail = 'in_trash';
  end if;
  if exists (select 1 from public.items x where x.space_id = v_target and x.slug = v_slug) then
    raise exception 'slug_taken' using errcode = 'P0001';
  end if;

  begin
    v_res := public.duplicate_item_core(
      p_item_id, v_target, v_slug, v_title, 'draft',
      coalesce((select max(i.sort_order) + 10 from public.items i where i.space_id = v_target), 10),
      v_target <> v_src.space_id);
  exception when unique_violation then
    raise exception 'slug_taken' using errcode = 'P0001';
  end;

  return v_res || jsonb_build_object('space_id', v_target, 'slug', v_slug);
end;
$$;

-- Nhân bản cả không gian: private, nháp, không mật khẩu / thành viên / quyền mở khoá, chủ =
-- người gọi; ảnh bìa và mọi mục còn sống (giữ trạng thái, thứ tự). ≤ 500 mục, ≤ 2000 cặp file.
-- Trả { space_id, slug, item_count, file_copies: [{ from, to, area }] }.
create or replace function public.duplicate_space(p_space_id uuid, p_slug text, p_title text)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_src public.spaces;
  v_new uuid;
  v_slug text;
  v_title text;
  v_items int;
  v_files int;
  v_copies jsonb := '[]'::jsonb;
  v_res jsonb;
  v_it record;
  v_a record;
  v_path text;
  v_cover text;
begin
  select * into v_src from public.spaces s where s.id = p_space_id;
  if not found or not (public.can_view_space(p_space_id) or public.can_edit_space(p_space_id)) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_space(p_space_id) or not public.can_create_space() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.space_live(p_space_id) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;

  v_slug := coalesce(nullif(btrim(p_slug), ''),
                     rtrim(left(v_src.slug, 52), '-') || '-ban-sao');
  v_title := coalesce(nullif(btrim(p_title), ''), left(v_src.title, 109) || ' (bản sao)');
  if v_slug !~ '^[a-z0-9]+(-[a-z0-9]+)*$' or char_length(v_slug) not between 3 and 60 then
    raise exception 'slug_invalid' using errcode = 'P0001';
  end if;
  if char_length(v_title) > 120 then
    raise exception 'invalid_input' using errcode = '22023', detail = 'title';
  end if;
  if exists (select 1 from public.spaces x where x.slug = v_slug and x.deleted_at is not null) then
    raise exception 'slug_taken' using errcode = 'P0001', detail = 'in_trash';
  end if;
  if exists (select 1 from public.spaces x where x.slug = v_slug) then
    raise exception 'slug_taken' using errcode = 'P0001';
  end if;

  select count(*) into v_items
  from public.items i where i.space_id = p_space_id and i.deleted_at is null;
  select (select count(*) from public.item_files f join public.items i on i.id = f.item_id
          where i.space_id = p_space_id and i.deleted_at is null)
       + (select count(*) from public.assets a
          left join public.items i on i.id = a.item_id
          where a.space_id = p_space_id and (a.item_id is null or i.deleted_at is null))
       + (case when v_src.cover_path is not null then 1 else 0 end)
  into v_files;
  if v_items > 500 or v_files > 2000 then
    raise exception 'too_large' using errcode = 'P0001',
      detail = format('items=%s files=%s', v_items, v_files);
  end if;

  begin
    insert into public.spaces (slug, title, description_md, accent, icon, visibility,
                               members_skip_password, grant_ttl, listed, status, owner_id)
    values (v_slug, v_title, v_src.description_md, v_src.accent, v_src.icon, 'private',
            v_src.members_skip_password, v_src.grant_ttl, v_src.listed, 'draft', auth.uid())
    returning id into v_new;
  exception when unique_violation then
    raise exception 'slug_taken' using errcode = 'P0001';
  end;

  -- Ảnh bìa dưới tiền tố của chính không gian nguồn: chép sang covers/<id mới>/. Bìa nằm chỗ khác
  -- (không thuộc riêng không gian nào) thì trỏ chung, không chép.
  if v_src.cover_path is not null then
    if v_src.cover_path like 'covers/' || p_space_id::text || '/%'
       and public.valid_file_path(v_src.cover_path) then
      v_cover := 'covers/' || v_new::text || '/' || public.duplicate_file_segment(v_src.cover_path);
      v_copies := v_copies || jsonb_build_object('from', v_src.cover_path, 'to', v_cover,
                                                 'area', 'public');
    else
      v_cover := v_src.cover_path;
    end if;
    update public.spaces set cover_path = v_cover where id = v_new;
  end if;

  -- Mọi ảnh dùng chung (cùng tên: không gian mới trống nên không trùng).
  for v_a in
    select a.* from public.assets a
    where a.space_id = p_space_id and a.item_id is null order by a.name
  loop
    v_path := v_new::text || '/_shared/' || public.duplicate_file_segment(v_a.storage_path);
    insert into public.assets (space_id, item_id, name, storage_path, mime, size_bytes, width,
                               height, sha256)
    values (v_new, null, v_a.name, v_path, v_a.mime, v_a.size_bytes, v_a.width, v_a.height,
            v_a.sha256);
    v_copies := v_copies || jsonb_build_object('from', v_a.storage_path, 'to', v_path,
                                               'area', 'content');
  end loop;

  for v_it in
    select i.id, i.slug, i.title, i.status, i.sort_order from public.items i
    where i.space_id = p_space_id and i.deleted_at is null
    order by i.sort_order, i.created_at, i.id
  loop
    v_res := public.duplicate_item_core(v_it.id, v_new, v_it.slug, v_it.title, v_it.status,
                                        v_it.sort_order, false);
    v_copies := v_copies || (v_res -> 'file_copies');
  end loop;

  return jsonb_build_object('space_id', v_new, 'slug', v_slug, 'item_count', v_items,
                            'file_copies', v_copies);
end;
$$;

-- Quyền -------------------------------------------------------------------------------

revoke all on function public.duplicate_file_segment(text) from public, anon, authenticated;
revoke all on function public.duplicate_asset_name(uuid, text, text[]) from public, anon, authenticated;
revoke all on function public.duplicate_rename_asset_refs(text, jsonb) from public, anon, authenticated;
revoke all on function public.duplicate_item_core(uuid, uuid, text, text, text, int, boolean)
  from public, anon, authenticated;
revoke all on function public.duplicate_item(uuid, uuid, text, text) from public, anon, authenticated;
revoke all on function public.duplicate_space(uuid, text, text) from public, anon, authenticated;

grant execute on function public.duplicate_item(uuid, uuid, text, text) to authenticated;
grant execute on function public.duplicate_space(uuid, text, text) to authenticated;

-- PostgREST nạp lại schema (hàm mới).
notify pgrst, 'reload schema';

-- Ghi sổ ------------------------------------------------------------------------------

insert into public.app_migrations (id) values ('018_duplicate') on conflict (id) do nothing;

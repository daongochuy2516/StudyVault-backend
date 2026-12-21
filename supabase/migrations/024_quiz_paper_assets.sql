-- 024_quiz_paper_assets.sql · Đề PDF cho quiz + ảnh của quiz kín theo nội dung (batch E bước 1, D-52)
--
-- Làm gì:     (1) Quiz gắn được một file đề PDF (item_files, chỉ application/pdf, ≤ 50 MiB): đề thi
--             giấy, người học đọc PDF rồi tô phiếu trả lời, server chấm theo đáp án (023). RPC
--             remove_quiz_paper gỡ đề. Nhân bản quiz chép cả đề. Tìm kiếm bỏ qua câu của quiz có
--             đề PDF (đề là chỗ giữ "Câu N", không phải nội dung thật). Gắn đề vào quiz chưa chọn
--             chế độ thì ghi modes ["exam"]: đề PDF mặc định là quiz kín, chỉ tài khoản.
--             (2) Ảnh của quiz kín (không cho luyện tập) bí mật theo NỘI DUNG, không theo cờ tay:
--             quiz_asset_allowed(mục, tên) quyết định ảnh gắn với quiz có đọc được không. Ảnh ở đề /
--             phương án: ai xem được quiz là đọc được. Ảnh CHỈ có ở lời giải: chỉ người sửa được,
--             hoặc sau khi nộp một phiên thi mà công tắc showExplanationInExam đang bật và câu đó
--             nằm trong lần nộp (chủ dự án chốt 2026-12-21: mọi câu của lần nộp, kể cả bỏ trống).
--             Áp ở can_read_content_object (Edge Function `files` ký URL và chép file), policy
--             assets_select, get_lesson, quiz_assets_json (danh sách ảnh trong payload của 023).
--             Khách không có tài khoản: readable_exam_assets(phiên, bí mật, đường dẫn), Edge
--             Function `files` sign-download nhận thêm exam: { session_id, secret? }.
-- Chạy trước: 023_exam_grading (quiz_is_secret, quiz_reveal, question_asset_refs, exam_session_for,
--             exam_revealed_ids, quiz_asset_names).
-- Chạy lại:   an toàn (create or replace, drop policy if exists).
-- Tương thích ngược (D-19): ảnh của mục không phải quiz và của quiz cho luyện tập không đổi gì
--             (quiz_asset_allowed trả true ngay); prod chưa có quiz kín. Frontend cũ không bao giờ
--             gắn file vào quiz; tab cũ mở quiz có đề PDF chỉ thấy câu giữ chỗ (vô hại). Edge
--             Function `files`: khoá exam là thêm vào, không có thì như cũ (deploy ngay sau migrate).
--
-- Phần còn hở (ghi ở 10-security-and-privacy.md): ảnh DÙNG CHUNG (_shared) hoặc gắn với mục khác
-- mà lời giải của quiz kín gọi tới vẫn đọc được như trước (theo can_view_space / mục kia); trình
-- soạn và wizard cảnh báo W_SHARED_EXPLANATION_ASSET và luôn tải ảnh của quiz vào thư mục của quiz.
--
-- Đặc tả: docs/project/baseline/12-decisions.md D-52; 04-access-control.md §4–5;
--         06-data-model.md (item_files của quiz); HANDOFF-batchE-plan.json migrations[1].
--
-- Mã lỗi: not_found (P0001), forbidden (42501), in_trash (P0001), item_type_mismatch (P0001),
-- invalid_file (P0001, detail = lý do; quiz chỉ nhận mime application/pdf).

-- item_files: thêm quiz (chỉ PDF) ------------------------------------------------------------

-- Như 009; mục quiz được một file đề PDF (cùng giới hạn với mục pdf).
create or replace function public.check_item_file_row()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_type text;
  v_kind text;
  v_space uuid;
  v_reason text;
begin
  if tg_op = 'UPDATE' and new.item_id is distinct from old.item_id then
    raise exception 'item_type_mismatch' using errcode = 'P0001', detail = 'item_id_immutable';
  end if;
  select i.type, i.space_id into v_type, v_space from public.items i where i.id = new.item_id;
  if v_type is null or v_type not in ('pdf', 'html', 'quiz') then
    raise exception 'item_type_mismatch' using errcode = 'P0001',
      detail = format('Cần mục loại pdf, html hoặc quiz, mục này loại %s.', coalesce(v_type, '?'));
  end if;
  -- Đề của quiz là PDF.
  v_kind := case when v_type = 'quiz' then 'pdf' else v_type end;

  new.original_name := nullif(btrim(new.original_name), '');
  new.allow_download := coalesce(new.allow_download, true);

  -- Một đường dẫn R2 chỉ thuộc một dòng của item_files hoặc assets (xem 009).
  perform pg_advisory_xact_lock(hashtext('studyvault.content_path'), hashtext(new.storage_path));

  if not public.content_path_matches(new.storage_path, v_space, new.item_id) then
    v_reason := 'storage_path';
  elsif exists (select 1 from public.assets a where a.storage_path = new.storage_path) then
    v_reason := 'storage_path';
  elsif new.mime is distinct from (case v_kind when 'pdf' then 'application/pdf' else 'text/html' end) then
    v_reason := 'mime';
  elsif new.size_bytes is null or new.size_bytes < 1
        or new.size_bytes > (case v_kind when 'pdf' then 52428800 else 10485760 end) then
    v_reason := 'size_bytes';
  elsif new.page_count is not null and (v_kind <> 'pdf' or new.page_count not between 1 and 100000) then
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

-- Như 015; nhận cả mục quiz (đề PDF; mime khác bị trigger trả invalid_file:mime; quiz chưa chọn
-- chế độ thì thành chỉ thi).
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
  if not public.item_live(p_item_id) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;
  -- Khoá mục: các lần gắn file cùng mục chạy tuần tự.
  select i.type into v_type from public.items i where i.id = p_item_id for update;
  if v_type not in ('pdf', 'html', 'quiz') then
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
    -- Đề PDF mặc định là quiz kín (chủ dự án chốt 2026-12-21): quiz chưa từng chọn chế độ thì ghi
    -- modes ["exam"], nên chỉ thi và (examAccountsOnly chưa ghi) chỉ tài khoản theo
    -- quiz_guest_allowed. Chế độ đã chọn rõ thì giữ; người soạn đổi lại bằng save_quiz_settings.
    if v_type = 'quiz' then
      update public.quizzes q set settings = q.settings || '{"modes": ["exam"]}'::jsonb
      where q.item_id = p_item_id and not (q.settings ? 'modes');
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

-- Gỡ đề PDF khỏi quiz. Trả { previous_path } (null nếu quiz chưa có đề): client xoá file trên R2
-- bằng Edge Function `files` action delete, như khi thay file của mục pdf (previous_path của
-- set_item_file).
create or replace function public.remove_quiz_paper(p_item_id uuid)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_type text;
  v_prev text;
begin
  if p_item_id is null or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_item(p_item_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not public.item_live(p_item_id) then
    raise exception 'in_trash' using errcode = 'P0001';
  end if;
  select i.type into v_type from public.items i where i.id = p_item_id for update;
  if v_type is distinct from 'quiz' then
    raise exception 'item_type_mismatch' using errcode = 'P0001';
  end if;
  delete from public.item_files f where f.item_id = p_item_id returning f.storage_path into v_prev;
  return jsonb_build_object('previous_path', v_prev);
end;
$$;

-- Ảnh của quiz kín ---------------------------------------------------------------------------

-- Ảnh tên p_name gắn với mục p_item_id đọc được không (người gọi đã qua can_view_item của mục).
-- true khi: mục không phải quiz; quiz cho luyện tập; người gọi sửa được; ảnh nằm ở đề / phương án
-- của quiz; hoặc tài khoản thật có phiên thi ĐÃ NỘP của quiz chứa một câu mà lời giải gọi ảnh này,
-- và công tắc showExplanationInExam đang bật (đọc lúc gọi). p_name null (file không khớp dòng
-- assets nào trong thư mục quiz) chỉ qua ba nhánh đầu. Không cấp cho client.
create or replace function public.quiz_asset_allowed(p_item_id uuid, p_name text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select case
    when not exists (select 1 from public.items i where i.id = p_item_id and i.type = 'quiz') then true
    when not public.quiz_is_secret(p_item_id) then true
    when public.can_edit_item(p_item_id) then true
    when p_name is null then false
    when exists (select 1 from public.question_asset_refs r
                 where r.quiz_id = p_item_id and r.name = p_name and r.part in ('stem', 'option'))
      then true
    when public.is_account() and public.quiz_reveal(p_item_id) and exists (
           select 1
           from public.question_asset_refs r
           join public.exam_sessions s
             on s.quiz_id = p_item_id
            and s.user_id = auth.uid()
            and s.submitted_at is not null
            and s.results @> jsonb_build_array(jsonb_build_object('q', r.question_id))
           where r.quiz_id = p_item_id and r.name = p_name and r.part = 'explanation')
      then true
    else false
  end;
$$;

-- Một file trong thư mục của mục p_item_id đọc được thêm theo luật quiz kín không: đề PDF của quiz
-- (item_files) theo can_view_item như mục pdf; file khớp dòng assets của chính mục theo
-- quiz_asset_allowed; file khác (chưa đăng ký) chỉ người được đọc mọi thứ của quiz.
create or replace function public.quiz_object_allowed(p_item_id uuid, p_path text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select case
    when not exists (select 1 from public.items i where i.id = p_item_id and i.type = 'quiz') then true
    when exists (select 1 from public.item_files f
                 where f.item_id = p_item_id and f.storage_path = p_path) then true
    else coalesce(
      (select public.quiz_asset_allowed(p_item_id, a.name) from public.assets a
       where a.storage_path = p_path and a.item_id = p_item_id),
      public.quiz_asset_allowed(p_item_id, null))
  end;
$$;

-- Như 004, thêm quiz_object_allowed cho file trong thư mục của một mục (phủ sign-download và copy
-- của Edge Function `files`). _shared giữ can_view_space.
create or replace function public.can_read_content_object(p_path text)
returns boolean
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_parts text[];
  v_space uuid;
  v_item uuid;
begin
  if not public.valid_file_path(p_path) then
    return false;
  end if;
  v_parts := string_to_array(p_path, '/');
  if cardinality(v_parts) < 3 then
    return false;
  end if;
  v_space := public.path_uuid(v_parts[1]);
  if v_space is null then
    return false;
  end if;
  if v_parts[2] = '_shared' then
    return public.can_view_space(v_space);
  end if;
  v_item := public.path_uuid(v_parts[2]);
  if v_item is null then
    return false;
  end if;
  return exists (select 1 from public.items i where i.id = v_item and i.space_id = v_space)
         and public.can_view_item(v_item)
         and public.quiz_object_allowed(v_item, p_path);
end;
$$;

-- Dòng assets đọc được không (policy assets_select gọi bằng quyền người đọc, nên hàm này cấp cho
-- client; chỉ trả điều người gọi vốn đọc được bằng select).
create or replace function public.can_view_asset_row(p_space_id uuid, p_item_id uuid, p_name text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select public.can_view_asset(p_space_id, p_item_id)
         and (p_item_id is null or public.quiz_asset_allowed(p_item_id, p_name));
$$;

drop policy if exists assets_select on public.assets;
create policy assets_select on public.assets
  for select to anon, authenticated
  using (public.can_view_asset_row(space_id, item_id, name));

-- Như 023; ảnh gắn với mục khác (không phải chính quiz) thêm quiz_asset_allowed, để payload của quiz
-- này không liệt kê ảnh lời giải của một quiz kín khác.
create or replace function public.quiz_assets_json(p_quiz_id uuid, p_names text[])
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'name', a.name, 'storage_path', a.storage_path, 'mime', a.mime,
           'width', a.width, 'height', a.height)
         order by a.name), '[]'::jsonb)
  from public.items i
  join public.assets a on a.space_id = i.space_id
  where i.id = p_quiz_id
    and cardinality(p_names) > 0
    and a.name = any (p_names)
    and (a.item_id is null or a.item_id = p_quiz_id
         or (public.can_view_item(a.item_id) and public.quiz_asset_allowed(a.item_id, a.name)));
$$;

-- Như 009; ảnh gắn với mục khác thêm quiz_asset_allowed (bài học không mở được ảnh lời giải của
-- quiz kín bằng cách gọi `asset:<tên>`).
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
        and (a.item_id is null or a.item_id = l.item_id
             or (public.can_view_item(a.item_id) and public.quiz_asset_allowed(a.item_id, a.name)))),
      '[]'::jsonb)
  ) into v_result
  from public.lessons l
  join public.items i on i.id = l.item_id
  where l.item_id = p_item_id;

  return v_result;
end;
$$;

-- Ảnh lời giải mở được nhờ một phiên thi đã nộp (khách giữ bí mật, tài khoản sở hữu phiên): trong
-- p_paths (≤ 200), những đường dẫn của dòng assets cùng không gian với quiz mà tên nằm trong lời
-- giải của các câu được lộ (exam_revealed_ids: phiên đã nộp + công tắc bật lúc gọi). Ảnh gắn với
-- mục khác vẫn phải đọc được theo can_read_content_object (không mở hộ ảnh của quiz kín khác).
-- Phiên không có / sai bí mật / chưa nộp / công tắc tắt → mảng rỗng (không báo lỗi, Edge Function
-- vẫn ký phần đọc được bình thường). Volatile: PostgREST chỉ nhận POST, bí mật không lên URL.
create or replace function public.readable_exam_assets(p_session_id uuid, p_secret text,
                                                       p_paths text[])
returns text[]
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  s public.exam_sessions;
  v_names text[];
  v_result text[];
begin
  if p_session_id is null or p_paths is null or cardinality(p_paths) = 0 then
    return '{}';
  end if;
  begin
    s := public.exam_session_for(p_session_id, p_secret, false);
  exception when sqlstate 'P0001' then
    return '{}';
  end;
  if s.submitted_at is null or not public.quiz_reveal(s.quiz_id) then
    return '{}';
  end if;
  v_names := public.quiz_asset_names(s.quiz_id, array['explanation'],
                                     public.exam_revealed_ids(s.id));
  if cardinality(v_names) = 0 then
    return '{}';
  end if;
  select coalesce(array_agg(distinct a.storage_path), '{}') into v_result
  from public.items i
  join public.assets a on a.space_id = i.space_id
  where i.id = s.quiz_id
    and a.name = any (v_names)
    and a.storage_path = any (p_paths[1:200])
    and (a.item_id = s.quiz_id
         or (a.item_id is null and public.can_view_space(a.space_id))
         or (a.item_id is not null and public.can_read_content_object(a.storage_path)));
  return v_result;
end;
$$;

-- Nhân bản: chép đề PDF của quiz, ảnh dùng chung mà câu hỏi gọi tới, đổi tên ảnh trong câu ------

-- Như 018 (022 / 025 gọi với cùng chữ ký). Thêm cho quiz: chép đề PDF (item_files); sang không
-- gian khác chép ảnh dùng chung mà câu hỏi gọi tới (cùng luật trùng tên với bài học); đổi tên ảnh
-- riêng thì sửa `asset:` trong đề / phương án / lời giải (trước đây câu bản sao vẫn gọi tên cũ, tức
-- ảnh của quiz nguồn).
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

  end if;

  -- File của mục pdf / html, đề PDF của quiz (024).
  if v_src.type in ('pdf', 'html', 'quiz') then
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
  -- Quiz (024): tên lấy từ question_asset_refs của quiz nguồn (đề, phương án, lời giải).
  if p_copy_shared and v_src.type in ('lesson', 'quiz') then
    if v_src.type = 'lesson' then
      v_refs := public.markdown_asset_refs(v_body);
    else
      select coalesce(array_agg(distinct r.name), '{}') into v_refs
      from public.question_asset_refs r where r.quiz_id = p_src_id;
    end if;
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

  -- Quiz (024): đổi `asset:` trong đề, từng phương án và lời giải của các câu gọi tên bị đổi.
  if v_rename <> '{}'::jsonb and v_src.type = 'quiz' then
    update public.questions x
    set stem_md = public.duplicate_rename_asset_refs(x.stem_md, v_rename),
        options = coalesce((
          select jsonb_agg(case when jsonb_typeof(o.e -> 'md') = 'string'
                                then jsonb_set(o.e, '{md}', to_jsonb(
                                       public.duplicate_rename_asset_refs(o.e ->> 'md', v_rename)))
                                else o.e end
                           order by o.n)
          from jsonb_array_elements(x.options) with ordinality as o(e, n)), '[]'::jsonb),
        explanation_md = case when x.explanation_md is null then null
                              else public.duplicate_rename_asset_refs(x.explanation_md, v_rename) end
    where x.quiz_id = v_new
      and exists (select 1 from public.question_asset_refs r
                  where r.question_id = x.id
                    and r.name in (select jsonb_object_keys(v_rename)));
  end if;

  return jsonb_build_object('item_id', v_new, 'file_copies', v_copies);
end;
$$;


-- Tìm kiếm: bỏ câu của quiz có đề PDF ------------------------------------------------------------

-- Như 019, thêm điều kiện bỏ câu của quiz có đề PDF.
create or replace function public.search_content(
  p_q text,
  p_space_id uuid default null,
  p_types text[] default null,
  p_limit int default 20,
  p_offset int default 0
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  c_kinds constant text[] := array['space', 'lesson', 'quiz', 'question', 'pdf', 'html', 'link'];
  v_q text;
  v_types text[];
  v_limit int := coalesce(p_limit, 20);
  v_offset int := coalesce(p_offset, 0);
  v_tsq tsquery;
  v_last text;
  v_head text;
  v_terms text[];
  v_result jsonb;
begin
  if p_q is null or char_length(p_q) > 1000 then
    raise exception 'invalid_input' using errcode = '22023', detail = 'q';
  end if;
  v_q := public.search_normalize(p_q);
  if char_length(v_q) not between 2 and 200 then
    raise exception 'invalid_input' using errcode = '22023', detail = 'q';
  end if;
  if v_limit not between 1 and 50 then
    raise exception 'invalid_input' using errcode = '22023', detail = 'limit';
  end if;
  if v_offset not between 0 and 500 then
    raise exception 'invalid_input' using errcode = '22023', detail = 'offset';
  end if;
  if p_types is null then
    v_types := c_kinds;
  else
    v_types := array(select distinct t.k from unnest(p_types) as t(k));
    if cardinality(v_types) = 0 or not (v_types <@ c_kinds) then
      raise exception 'invalid_input' using errcode = '22023', detail = 'types';
    end if;
  end if;

  -- Từ cuối là chữ / số đứng riêng (không có '-' phía trước, không trong cặp ngoặc kép dở) → tiền tố.
  v_last := substring(v_q from '(?:^| )([[:alnum:]]+)$');
  if v_last is not null
     and (char_length(v_q) - char_length(replace(v_q, '"', ''))) % 2 = 0 then
    v_tsq := to_tsquery('simple'::regconfig, quote_literal(v_last) || ':*');
    v_head := btrim(left(v_q, char_length(v_q) - char_length(v_last)));
    if v_head <> '' and numnode(websearch_to_tsquery('simple'::regconfig, v_head)) > 0 then
      v_tsq := websearch_to_tsquery('simple'::regconfig, v_head) && v_tsq;
    end if;
  else
    v_tsq := websearch_to_tsquery('simple'::regconfig, v_q);
  end if;
  -- Không còn từ nào (chỉ dấu câu), hoặc chỉ có vế loại trừ ("-abc": querytree = 'T', không dùng
  -- được index, sẽ quét và trả gần như mọi thứ) → không có kết quả.
  if v_tsq is null or numnode(v_tsq) = 0 or querytree(v_tsq) = 'T' then
    return jsonb_build_object('hits', '[]'::jsonb, 'total_estimate', 0);
  end if;

  -- Từ dùng để đặt đoạn trích (bỏ toán tử "or").
  v_terms := array(
    select t.w from regexp_split_to_table(v_q, '[^[:alnum:]]+') with ordinality as t(w, n)
    where t.w <> '' and t.w <> 'or'
    group by t.w order by min(t.n) limit 10);

  with sp as (
    select s.id, s.slug, s.title
    from public.spaces s
    where s.status = 'published' and s.deleted_at is null
      and (p_space_id is null or s.id = p_space_id)
      and public.search_space_visible(s.id)
  ),
  -- S2: mục xuất bản, không trong thùng rác, của không gian thấy được (sp đã qua can_view_space).
  -- Đúng bằng nhánh người học của can_view_item (i.status = 'published' and i.deleted_at is null
  -- and can_view_space(i.space_id)); nhánh can_edit_space chỉ thêm bản nháp / thùng rác mà S1 đã
  -- loại. Không gọi can_view_item (security definer, ~4 ms mỗi lần: 200 bài khớp = 0,8 s).
  it as (
    select i.id, i.space_id, i.type, i.slug, i.title, sp.slug as space_slug, sp.title as space_title
    from public.items i
    join sp on sp.id = i.space_id
    where i.status = 'published' and i.deleted_at is null
  ),
  hits as (
    select 'space'::text as kind, 0 as ord, s.id as space_id, s.slug as space_slug,
           s.title as space_title, null::uuid as item_id, null::text as item_slug,
           null::text as item_title, null::text as item_type, null::uuid as question_id,
           null::int as number, null::text as section_key, null::boolean as body_match,
           ts_rank_cd(
             setweight(to_tsvector('simple'::regconfig, public.search_normalize(s.title)), 'A')
             || setweight(to_tsvector('simple'::regconfig,
                                      public.search_normalize(coalesce(s.description_md, ''))), 'C'),
             v_tsq, 1) as rank
    from public.spaces s
    join sp on sp.id = s.id
    where 'space' = any (v_types)
      and (setweight(to_tsvector('simple'::regconfig, public.search_normalize(s.title)), 'A')
           || setweight(to_tsvector('simple'::regconfig,
                                    public.search_normalize(coalesce(s.description_md, ''))), 'C'))
          @@ v_tsq

    union all

    select i.type, 1, it.space_id, it.space_slug, it.space_title, i.id, i.slug, i.title, i.type,
           null::uuid, null::int, null::text, null::boolean,
           ts_rank_cd(
             setweight(to_tsvector('simple'::regconfig, public.search_normalize(i.title)), 'A')
             || setweight(to_tsvector('simple'::regconfig,
                                      public.search_normalize(coalesce(i.summary, '') || ' '
                                                              || coalesce(i.group_label, ''))), 'B'),
             v_tsq, 1)
    from public.items i
    join it on it.id = i.id
    where i.type <> 'lesson' and i.type = any (v_types)
      and (setweight(to_tsvector('simple'::regconfig, public.search_normalize(i.title)), 'A')
           || setweight(to_tsvector('simple'::regconfig,
                                    public.search_normalize(coalesce(i.summary, '') || ' '
                                                            || coalesce(i.group_label, ''))), 'B'))
          @@ v_tsq

    union all

    -- Bài học: khớp tiêu đề / tóm tắt (index items) HOẶC thân bài (lesson_search, tsvector đã
    -- tính sẵn). Hạng = hạng tiêu đề / tóm tắt + hạng thân bài (không ghép hai tsvector: thân bài
    -- gần 1 MB ghép thêm có thể vượt giới hạn; không tách từ lại thân bài lúc tìm).
    select 'lesson', 1, it.space_id, it.space_slug, it.space_title, it.id, it.slug, it.title,
           'lesson', null::uuid, null::int, null::text, coalesce(ls.tsv @@ v_tsq, false),
           ts_rank_cd(
             setweight(to_tsvector('simple'::regconfig, public.search_normalize(i.title)), 'A')
             || setweight(to_tsvector('simple'::regconfig,
                                      public.search_normalize(coalesce(i.summary, '') || ' '
                                                              || coalesce(i.group_label, ''))), 'B'),
             v_tsq, 1)
           + coalesce(ts_rank_cd(ls.tsv, v_tsq, 1), 0)
    from (
      select x.id
      from public.items x
      where x.type = 'lesson'
        and (setweight(to_tsvector('simple'::regconfig, public.search_normalize(x.title)), 'A')
             || setweight(to_tsvector('simple'::regconfig,
                                      public.search_normalize(coalesce(x.summary, '') || ' '
                                                              || coalesce(x.group_label, ''))), 'B'))
            @@ v_tsq
      union
      select y.item_id
      from public.lesson_search y
      where y.tsv @@ v_tsq
    ) as m
    join it on it.id = m.id and it.type = 'lesson'
    join public.items i on i.id = m.id
    left join public.lesson_search ls on ls.item_id = m.id
    where 'lesson' = any (v_types)

    union all

    select 'question', 2, it.space_id, it.space_slug, it.space_title, it.id, it.slug, it.title,
           'quiz', q.id, q.number, sec.key, null::boolean,
           ts_rank_cd(
             setweight(to_tsvector('simple'::regconfig, public.search_normalize(q.stem_md)), 'B')
             || setweight(to_tsvector('simple'::regconfig,
                                      public.search_normalize(public.question_options_text(q.options))),
                          'C'),
             v_tsq, 1)
    from public.questions q
    join it on it.id = q.quiz_id and it.type = 'quiz'
    join public.quiz_sections sec on sec.id = q.section_id
    where 'question' = any (v_types)
      -- 024: quiz có đề PDF chỉ có câu giữ chỗ ("Câu N"), không tìm trong đó.
      and not exists (select 1 from public.item_files pf where pf.item_id = q.quiz_id)
      and (setweight(to_tsvector('simple'::regconfig, public.search_normalize(q.stem_md)), 'B')
           || setweight(to_tsvector('simple'::regconfig,
                                    public.search_normalize(public.question_options_text(q.options))),
                        'C'))
          @@ v_tsq
  ),
  ranked as (
    select h.*,
           row_number() over (order by h.rank desc, h.ord, coalesce(h.item_title, h.space_title),
                              h.space_slug, h.item_slug nulls first, h.number nulls first,
                              h.question_id) as rn
    from hits h
  )
  select jsonb_build_object(
    'total_estimate', (select count(*)::int from ranked),
    'hits', coalesce((
      select jsonb_agg(jsonb_build_object(
               'kind', r.kind,
               'space_id', r.space_id,
               'space_slug', r.space_slug,
               'space_title', r.space_title,
               'item_id', r.item_id,
               'item_slug', r.item_slug,
               'item_title', r.item_title,
               'item_type', r.item_type,
               'question_id', r.question_id,
               'number', r.number,
               'section_key', r.section_key,
               'heading', e.x -> 'heading',
               'heading_n', coalesce((e.x ->> 'heading_n')::int, 0),
               'excerpt', coalesce(e.x ->> 'excerpt', ''),
               'rank', round(r.rank::numeric, 6)) order by r.rn)
      from ranked r
      cross join lateral (
        select case r.kind
          when 'space' then public.search_excerpt(
            (select normalize(coalesce(s.description_md, ''), NFC) from public.spaces s
             where s.id = r.space_id), v_terms, 200, false)
          when 'question' then public.search_excerpt(
            (select normalize(q.stem_md, NFC) from public.questions q where q.id = r.question_id),
            v_terms, 200, false)
          -- Thân bài không khớp (chỉ khớp tiêu đề / tóm tắt): trích từ đầu, khỏi tìm cả bài.
          when 'lesson' then public.search_excerpt(
            (select ls.body_text from public.lesson_search ls where ls.item_id = r.item_id),
            case when r.body_match then v_terms else '{}'::text[] end, 200, true)
          else public.search_excerpt(
            (select normalize(coalesce(i.summary, ''), NFC) from public.items i where i.id = r.item_id),
            v_terms, 200, false)
        end as x
        -- offset 0: không cho planner kéo phẳng subquery (nếu kéo phẳng, e.x được thay bằng cả biểu
        -- thức ở ba chỗ dùng bên trên → search_excerpt chạy ba lần mỗi hit).
        offset 0
      ) as e
      where r.rn > v_offset and r.rn <= v_offset + v_limit
    ), '[]'::jsonb))
  into v_result;

  return v_result;
end;
$$;


-- Quyền gọi hàm ---------------------------------------------------------------------------------

revoke all on function public.check_item_file_row() from public, anon, authenticated;
revoke all on function public.quiz_asset_allowed(uuid, text) from public, anon, authenticated;
revoke all on function public.quiz_object_allowed(uuid, text) from public, anon, authenticated;
revoke all on function public.quiz_assets_json(uuid, text[]) from public, anon, authenticated;
revoke all on function public.duplicate_item_core(uuid, uuid, text, text, text, int, boolean)
  from public, anon, authenticated;

-- Hàm 004 giữ quyền cũ (create or replace không đổi grant); nhắc lại cho chắc.
revoke all on function public.can_read_content_object(text) from public, anon, authenticated;
grant execute on function public.can_read_content_object(text) to anon, authenticated;

revoke all on function public.can_view_asset_row(uuid, uuid, text) from public, anon, authenticated;
grant execute on function public.can_view_asset_row(uuid, uuid, text) to anon, authenticated;

revoke all on function public.get_lesson(uuid) from public, anon, authenticated;
grant execute on function public.get_lesson(uuid) to anon, authenticated;
revoke all on function public.set_item_file(uuid, jsonb) from public, anon, authenticated;
grant execute on function public.set_item_file(uuid, jsonb) to authenticated;
revoke all on function public.remove_quiz_paper(uuid) from public, anon, authenticated;
grant execute on function public.remove_quiz_paper(uuid) to authenticated;
revoke all on function public.readable_exam_assets(uuid, text, text[]) from public, anon, authenticated;
grant execute on function public.readable_exam_assets(uuid, text, text[]) to anon, authenticated;
revoke all on function public.search_content(text, uuid, text[], int, int) from public;
grant execute on function public.search_content(text, uuid, text[], int, int) to anon, authenticated;

-- PostgREST nạp lại schema (hàm mới).
notify pgrst, 'reload schema';

-- Ghi sổ ------------------------------------------------------------------------------

insert into public.app_migrations (id) values ('024_quiz_paper_assets') on conflict (id) do nothing;

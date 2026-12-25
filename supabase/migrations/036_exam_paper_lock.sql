-- 036_exam_paper_lock.sql · Quiz chỉ thi: đề giao lúc bấm Bắt đầu, bước 2/2 (P6-45, D-74)
--
-- Làm gì:     đóng mọi đường cũ còn đưa đề của quiz kín (quiz_is_secret) cho người không sửa được:
--               get_quiz_content `questions`, get_quiz: forbidden detail exam_server_only (frontend cũ
--                 hiện lời nhắc tải lại trang). Riêng tài khoản đang có phiên thi chưa nộp vẫn nhận đề
--                 của đúng phiên đó qua `questions`, để tab cũ đang thi dở không hỏng.
--               đọc thẳng questions, quiz_sections, item_files (PostgREST): không thấy dòng nào.
--               ảnh đề / phương án và đề PDF (ký URL, dòng assets, ảnh gọi trong bài học): chỉ tài khoản
--                 có phiên thi của mình (ảnh: phiên có câu gọi ảnh đó). Khách ký qua
--                 readable_exam_assets theo bí mật phiên (035).
--             Quiz cho luyện tập và người sửa được: không đổi.
-- Chạy trước: 035_exam_paper_on_start, và frontend dùng `setup` / start_exam `paper` đã deploy.
-- Chạy lại:   an toàn.
-- Giới hạn:   ảnh dùng chung của không gian (_shared, không gắn với mục nào) vẫn đọc được với ai xem được
--             không gian: ảnh đề của quiz chỉ thi phải gắn với chính quiz (trình nhập làm sẵn như vậy).
--
-- Đặc tả: docs/project/baseline/12-decisions.md D-74; 04-access-control.md; 06-data-model.md.

-- Nội dung ---------------------------------------------------------------------------------------

-- Như 035, đóng `questions` của quiz kín.
create or replace function public.get_quiz_content(p_item_id uuid, p_mode text)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_session uuid;
begin
  if p_mode is null or p_mode not in ('edit', 'practice', 'questions', 'setup') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'mode';
  end if;
  if p_item_id is null
     or not exists (select 1 from public.quizzes q where q.item_id = p_item_id)
     or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if p_mode = 'setup' then
    return public.quiz_setup_json(p_item_id);
  end if;
  if p_mode = 'edit' and not public.can_edit_item(p_item_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if p_mode = 'practice' and not public.quiz_allows(p_item_id, 'practice')
     and not public.can_edit_item(p_item_id) then
    raise exception 'forbidden' using errcode = '42501', detail = 'mode_not_allowed:practice';
  end if;
  if p_mode = 'questions' and public.quiz_is_secret(p_item_id)
     and not public.can_edit_item(p_item_id) then
    -- Tab còn chạy frontend cũ đang thi dở (tài khoản): đề của phiên đang mở, không hơn.
    if public.is_account() then
      select s.id into v_session from public.exam_sessions s
      where s.quiz_id = p_item_id and s.user_id = auth.uid() and s.submitted_at is null
      order by s.started_at desc limit 1;
    end if;
    if v_session is null then
      raise exception 'forbidden' using errcode = '42501', detail = 'exam_server_only';
    end if;
    return public.exam_paper_json(v_session);
  end if;
  return public.quiz_payload(p_item_id, p_mode);
end;
$$;

-- Như 026, đóng hẳn với quiz kín.
create or replace function public.get_quiz(p_item_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_edit boolean;
  v_result jsonb;
begin
  if p_item_id is null
     or not exists (select 1 from public.quizzes q where q.item_id = p_item_id)
     or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  v_edit := public.can_edit_item(p_item_id);
  if not v_edit and public.quiz_is_secret(p_item_id) then
    raise exception 'forbidden' using errcode = '42501', detail = 'exam_server_only';
  end if;

  select jsonb_build_object(
    'item_id', q.item_id,
    'language', q.language,
    'settings', '{"modes": ["practice", "exam"], "defaultTimeMin": null, "defaultCount": null,
                  "showExplanationInExam": false}'::jsonb || q.settings,
    'question_count', q.question_count,
    'updated_at', q.updated_at,
    'sections', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', s.id, 'key', s.key, 'title', s.title, 'description', s.description,
               'sort_order', s.sort_order)
             order by s.sort_order, s.key)
      from public.quiz_sections s where s.quiz_id = q.item_id), '[]'::jsonb),
    'questions', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', x.id,
               'section_id', x.section_id,
               'number', x.number,
               'type', x.type,
               'stem_md', x.stem_md,
               'options', x.options,
               'answer', case when v_edit then x.answer end,
               'explanation_md', case when v_edit then x.explanation_md end,
               'lock_options', x.lock_options,
               'tags', to_jsonb(x.tags),
               'difficulty', x.difficulty,
               'source_ref', x.source_ref,
               'sort_order', x.sort_order,
               'flags', case when v_edit then to_jsonb(x.flags) else '[]'::jsonb end)
             order by s.sort_order, s.key, x.sort_order, x.number)
      from public.questions x
      join public.quiz_sections s on s.id = x.section_id
      where x.quiz_id = q.item_id), '[]'::jsonb)
  ) into v_result
  from public.quizzes q
  where q.item_id = p_item_id;

  return v_result;
end;
$$;

-- Đọc thẳng bảng -----------------------------------------------------------------------------------

-- Dòng con của mục (câu, phần, file) mà người gọi đọc thẳng được: như can_view_item, trừ quiz kín chỉ
-- người sửa được. Mục không phải quiz không có dòng quizzes nên không đổi. Policy gọi bằng quyền người
-- đọc nên hàm này cấp cho client; chỉ trả điều người gọi vốn biết (cài đặt quiz công khai với người xem).
create or replace function public.can_read_item_rows(p_item_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select public.can_view_item(p_item_id)
         and (not exists (select 1 from public.quizzes q
                          where q.item_id = p_item_id
                            and 'practice' <> all (public.quiz_modes(q.settings)))
              or public.can_edit_item(p_item_id));
$$;

drop policy if exists questions_select on public.questions;
create policy questions_select on public.questions
  for select to anon, authenticated
  using (public.can_read_item_rows(quiz_id));

drop policy if exists quiz_sections_select on public.quiz_sections;
create policy quiz_sections_select on public.quiz_sections
  for select to anon, authenticated
  using (public.can_read_item_rows(quiz_id));

drop policy if exists item_files_select on public.item_files;
create policy item_files_select on public.item_files
  for select to anon, authenticated
  using (public.can_read_item_rows(item_id));

-- File -----------------------------------------------------------------------------------------------

-- Như 024; ảnh đề / phương án của quiz kín cần phiên thi của chính tài khoản có câu gọi ảnh (đang làm
-- hay đã nộp). Ảnh lời giải giữ luật cũ.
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
    when p_name is null or not public.is_account() then false
    when exists (
           select 1
           from public.question_asset_refs r
           join public.exam_sessions s
             on s.quiz_id = p_item_id
            and s.user_id = auth.uid()
            and r.question_id = any (s.question_ids)
           where r.quiz_id = p_item_id and r.name = p_name and r.part in ('stem', 'option'))
      then true
    when public.quiz_reveal(p_item_id) and exists (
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

-- Như 024; đề PDF của quiz kín cần phiên thi của chính tài khoản.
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
                 where f.item_id = p_item_id and f.storage_path = p_path)
      then not public.quiz_is_secret(p_item_id)
           or public.can_edit_item(p_item_id)
           or (public.is_account() and exists (
                 select 1 from public.exam_sessions s
                 where s.quiz_id = p_item_id and s.user_id = auth.uid()))
    else coalesce(
      (select public.quiz_asset_allowed(p_item_id, a.name) from public.assets a
       where a.storage_path = p_path and a.item_id = p_item_id),
      public.quiz_asset_allowed(p_item_id, null))
  end;
$$;

-- Quyền hàm ----------------------------------------------------------------------------------------

revoke all on function public.can_read_item_rows(uuid) from public, anon, authenticated;
grant execute on function public.can_read_item_rows(uuid) to anon, authenticated;
revoke all on function public.get_quiz_content(uuid, text) from public, anon, authenticated;
grant execute on function public.get_quiz_content(uuid, text) to anon, authenticated;
revoke all on function public.get_quiz(uuid) from public, anon, authenticated;
grant execute on function public.get_quiz(uuid) to anon, authenticated;
revoke all on function public.quiz_asset_allowed(uuid, text) from public, anon, authenticated;
revoke all on function public.quiz_object_allowed(uuid, text) from public, anon, authenticated;

notify pgrst, 'reload schema';

insert into public.app_migrations (id) values ('036_exam_paper_lock') on conflict (id) do nothing;

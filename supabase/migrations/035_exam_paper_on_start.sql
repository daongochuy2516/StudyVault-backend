-- 035_exam_paper_on_start.sql · Quiz chỉ thi: đề giao lúc bấm Bắt đầu, bước 1/2 (P6-45, D-74)
--
-- Làm gì:     chỉ THÊM đường mới cho quiz kín (quiz_is_secret: modes không có practice), chưa đóng
--             đường cũ (036 đóng, sau khi frontend mới đã deploy):
--               get_quiz_content:     thêm chế độ `setup`: thứ màn Thiết lập cần (cài đặt, phần, id /
--                                     số / thẻ / độ khó của câu, có đề PDF không và mấy trang). Không có
--                                     đề, phương án, loại câu, nguồn, mô tả phần, ảnh, đường dẫn PDF.
--               start_exam:           payload có `paper: true` thì phản hồi kèm `content` = đề của đúng
--                                     các câu trong phiên. Gọi lại cùng client_id / bí mật trả phiên cũ
--                                     kèm đề, không tốn thêm lượt (exam_create vốn idempotent).
--               get_exam_paper:       đề + giờ của phiên mình (tải lại trang giữa giờ, xem lại bài đã
--                                     nộp). Tài khoản theo uid, khách theo bí mật phiên.
--               readable_exam_assets: mở thêm ảnh đề / phương án của các câu trong phiên và đề PDF, kể
--                                     cả khi phiên chưa nộp. Ảnh lời giải giữ luật cũ (đã nộp + công tắc).
--             Đề không bao giờ kèm đáp án / lời giải (has_explanation vẫn có như chế độ questions).
-- Chạy trước: 030_fixed_exam_time (exam_create, start_exam), 024 (readable_exam_assets), 023.
-- Chạy lại:   an toàn (create or replace).
-- Tương thích ngược (D-19): bản frontend đang chạy không gửi `paper`, không xin `setup`: phản hồi y như
--             cũ. Đề lấy theo nội dung quiz lúc gọi (không chụp lại lúc mở phiên), như trước.
--
-- Đặc tả: docs/project/baseline/12-decisions.md D-74; 04-access-control.md; 06-data-model.md.

-- Nội dung ---------------------------------------------------------------------------------------

-- Thứ màn Thiết lập cần, không có chữ nào của đề. Nơi gọi đã kiểm can_view_item.
create or replace function public.quiz_setup_json(p_item_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'item_id', q.item_id,
    'language', q.language,
    'settings', '{"modes": ["practice", "exam"], "defaultTimeMin": null, "defaultCount": null,
                  "showExplanationInExam": false}'::jsonb || q.settings,
    'exam_accounts_only', not public.quiz_guest_allowed(q.item_id),
    'question_count', q.question_count,
    'updated_at', q.updated_at,
    'answers_included', false,
    'paper_hidden', true,
    'sections', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', s.id, 'key', s.key, 'title', s.title, 'sort_order', s.sort_order)
             order by s.sort_order, s.key)
      from public.quiz_sections s where s.quiz_id = q.item_id), '[]'::jsonb),
    'questions', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', x.id,
               'section_id', x.section_id,
               'number', x.number,
               'tags', to_jsonb(x.tags),
               'difficulty', x.difficulty,
               'sort_order', x.sort_order)
             order by s.sort_order, s.key, x.sort_order, x.number)
      from public.questions x
      join public.quiz_sections s on s.id = x.section_id
      where x.quiz_id = q.item_id), '[]'::jsonb),
    'has_paper', exists (select 1 from public.item_files f where f.item_id = q.item_id),
    'paper_pages', (select f.page_count from public.item_files f where f.item_id = q.item_id))
  from public.quizzes q
  where q.item_id = p_item_id;
$$;

-- Đề của một phiên thi: cùng hình dạng với get_quiz_content chế độ `questions` (023 quiz_payload),
-- nhưng chỉ các câu trong phiên. Nơi gọi đã kiểm quyền trên phiên.
create or replace function public.exam_paper_json(p_session_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'item_id', q.item_id,
    'language', q.language,
    'settings', '{"modes": ["practice", "exam"], "defaultTimeMin": null, "defaultCount": null,
                  "showExplanationInExam": false}'::jsonb || q.settings,
    'exam_accounts_only', not public.quiz_guest_allowed(q.item_id),
    'question_count', q.question_count,
    'updated_at', q.updated_at,
    'answers_included', false,
    'sections', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', s.id, 'key', s.key, 'title', s.title,
               -- Mô tả phần là chữ của đề: chỉ phần có câu trong phiên.
               'description', case when exists (
                 select 1 from public.questions y
                 where y.section_id = s.id and y.id = any (e.question_ids)) then s.description end,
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
               'answer', null,
               'explanation_md', null,
               'has_explanation', x.explanation_md is not null,
               'lock_options', x.lock_options,
               'tags', to_jsonb(x.tags),
               'difficulty', x.difficulty,
               'source_ref', x.source_ref,
               'sort_order', x.sort_order,
               'flags', '[]'::jsonb)
             order by s.sort_order, s.key, x.sort_order, x.number)
      from public.questions x
      join public.quiz_sections s on s.id = x.section_id
      where x.quiz_id = q.item_id and x.id = any (e.question_ids)), '[]'::jsonb),
    'assets', public.quiz_assets_json(q.item_id, public.quiz_asset_names(
                q.item_id, array['stem', 'option'], e.question_ids)),
    'paper', public.quiz_paper_json(q.item_id))
  from public.exam_sessions e
  join public.quizzes q on q.item_id = e.quiz_id
  where e.id = p_session_id;
$$;

-- Như 023, thêm chế độ `setup` (ai xem được quiz cũng xin được).
create or replace function public.get_quiz_content(p_item_id uuid, p_mode text)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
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
  return public.quiz_payload(p_item_id, p_mode);
end;
$$;

-- Phiên thi ----------------------------------------------------------------------------------------

-- Thân của 030 + `content` khi payload có `paper: true`. Đề chỉ ra sau khi exam_create đã tính lượt và
-- ghi giờ bắt đầu (hoặc nhận lại phiên cũ của đúng người gọi).
create or replace function public.start_exam(p_payload jsonb)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_row public.exam_sessions;
  v_result jsonb;
begin
  if octet_length(p_payload::text) > 1000000 then
    raise exception 'too_large' using errcode = 'P0001', detail = 'payload';
  end if;
  if jsonb_typeof(p_payload) is distinct from 'object' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'payload';
  end if;
  v_row := public.exam_create(p_payload, false);
  v_result := jsonb_build_object(
    'session_id', v_row.id,
    'quiz_id', v_row.quiz_id,
    'started_at', v_row.started_at,
    'deadline_at', v_row.deadline_at,
    'time_limit_s', v_row.time_limit_s,
    'server_now', now(),
    'question_ids', to_jsonb(v_row.question_ids),
    'time_unverified', v_row.time_unverified,
    'strict', v_row.time_fixed,
    'submitted', v_row.submitted_at is not null);
  if (p_payload -> 'paper') is not distinct from 'true'::jsonb then
    v_result := v_result || jsonb_build_object('content', public.exam_paper_json(v_row.id));
  end if;
  return v_result;
end;
$$;

-- Đề của phiên mình, cả khi đang làm lẫn khi đã nộp; kèm giờ như exam_state để đồng hồ chạy tiếp.
-- Phiên người khác / sai bí mật / mục không còn xem được → not_found (exam_session_for). volatile:
-- PostgREST chỉ nhận POST, bí mật của khách không nằm trên URL / log.
create or replace function public.get_exam_paper(p_session_id uuid, p_secret text default null)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  s public.exam_sessions;
begin
  s := public.exam_session_for(p_session_id, p_secret, false);
  return public.exam_state(p_session_id, p_secret)
         || jsonb_build_object('content', public.exam_paper_json(s.id));
end;
$$;

-- File ---------------------------------------------------------------------------------------------

-- Thân của 024, thêm: ảnh đề / phương án của các câu trong phiên và đề PDF của quiz mở theo phiên của
-- chính người gọi, đã nộp hay chưa. Ảnh lời giải: chỉ phiên đã nộp + công tắc bật, như cũ. Ảnh gắn với
-- mục khác vẫn phải đọc được theo can_read_content_object.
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
  v_paper text;
begin
  if p_session_id is null or p_paths is null or cardinality(p_paths) = 0 then
    return '{}';
  end if;
  begin
    s := public.exam_session_for(p_session_id, p_secret, false);
  exception when sqlstate 'P0001' then
    return '{}';
  end;
  -- exam_revealed_ids rỗng khi chưa nộp / công tắc tắt.
  v_names := public.quiz_asset_names(s.quiz_id, array['stem', 'option'], s.question_ids)
             || public.quiz_asset_names(s.quiz_id, array['explanation'],
                                        public.exam_revealed_ids(s.id));
  select coalesce(array_agg(distinct a.storage_path), '{}') into v_result
  from public.items i
  join public.assets a on a.space_id = i.space_id
  where i.id = s.quiz_id
    and a.name = any (v_names)
    and a.storage_path = any (p_paths[1:200])
    and (a.item_id = s.quiz_id
         or (a.item_id is null and public.can_view_space(a.space_id))
         or (a.item_id is not null and public.can_read_content_object(a.storage_path)));
  select f.storage_path into v_paper
  from public.item_files f
  where f.item_id = s.quiz_id and f.storage_path = any (p_paths[1:200]);
  if v_paper is not null and v_paper <> all (v_result) then
    v_result := v_result || v_paper;
  end if;
  return v_result;
end;
$$;

-- Quyền hàm ----------------------------------------------------------------------------------------

revoke all on function public.quiz_setup_json(uuid) from public, anon, authenticated;
revoke all on function public.exam_paper_json(uuid) from public, anon, authenticated;
revoke all on function public.get_quiz_content(uuid, text) from public, anon, authenticated;
grant execute on function public.get_quiz_content(uuid, text) to anon, authenticated;
revoke all on function public.start_exam(jsonb) from public, anon, authenticated;
grant execute on function public.start_exam(jsonb) to anon, authenticated;
revoke all on function public.get_exam_paper(uuid, text) from public, anon, authenticated;
grant execute on function public.get_exam_paper(uuid, text) to anon, authenticated;
revoke all on function public.readable_exam_assets(uuid, text, text[])
  from public, anon, authenticated;
grant execute on function public.readable_exam_assets(uuid, text, text[]) to anon, authenticated;

notify pgrst, 'reload schema';

insert into public.app_migrations (id) values ('035_exam_paper_on_start') on conflict (id) do nothing;

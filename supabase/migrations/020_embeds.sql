-- 020_embeds: câu hỏi nhúng trong bài học (P6-16, `:::quiz` của SVLF v2, D-46).
-- Đặc tả: docs/project/baseline/07-content-formats.md §2.7; 04-access-control.md; 12-decisions.md D-46.
--
-- get_embedded_questions(p_lesson_item_id, p_refs) trả các câu hỏi mà một bài học tham chiếu bằng
-- `:::quiz item="<slug quiz>" ref="p1/12,p1/13"`, ĐẦY ĐỦ đáp án và giải thích, giống get_quiz
-- (D-07: ai xem được quiz là tải được đáp án; ẩn đáp án tới khi trả lời chỉ là việc của giao diện).
-- Vì vậy không có RPC chấm bài phía server: nó không thêm chút bí mật nào. Nhúng không ghi lượt làm.
--
-- Luật:
--   - Bài học phải xem được (can_view_item), không thì not_found (giống get_lesson).
--   - p_refs: mảng ≤ 50 phần tử { item: slug, section: key, number: int }; sai dạng → invalid_input.
--   - Quiz tìm theo (space của bài học, slug): chỉ cùng không gian, không bao giờ sang không gian khác.
--   - Mỗi quiz phải qua can_view_item và không nằm trong thùng rác: quiz nháp ẩn với người học dù
--     bài học đã xuất bản; quiz trong thùng rác ẩn với mọi người (kể cả người sửa được).
--   - Trả mảng theo đúng thứ tự p_refs: câu tìm thấy {ref, id, type, stem_md, options, lock_options,
--     answer, explanation_md, section_title, number}; không tìm thấy {ref, missing: true}.
--     `ref` = { item, section, number } đã chuẩn hoá. Không trả flags.
-- Chạy lại an toàn.

create or replace function public.get_embedded_questions(p_lesson_item_id uuid, p_refs jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_space uuid;
  v_result jsonb;
begin
  if p_lesson_item_id is null
     or not exists (select 1 from public.lessons l where l.item_id = p_lesson_item_id)
     or not public.can_view_item(p_lesson_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;

  if p_refs is null or jsonb_typeof(p_refs) <> 'array' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'refs';
  end if;
  if jsonb_array_length(p_refs) > 50 then
    raise exception 'invalid_input' using errcode = '22023', detail = 'too_many_refs';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_refs) as e
    where jsonb_typeof(e) <> 'object'
       or jsonb_typeof(e -> 'item') is distinct from 'string'
       or jsonb_typeof(e -> 'section') is distinct from 'string'
       or jsonb_typeof(e -> 'number') is distinct from 'number'
       or (e ->> 'number') !~ '^[0-9]{1,5}$'
       or char_length(e ->> 'item') > 80
       or char_length(e ->> 'section') > 32
  ) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'ref';
  end if;

  select i.space_id into v_space from public.items i where i.id = p_lesson_item_id;

  with refs as (
    select r.ord,
           lower(btrim(r.e ->> 'item')) as slug,
           lower(btrim(r.e ->> 'section')) as skey,
           (r.e ->> 'number')::int as num
    from jsonb_array_elements(p_refs) with ordinality as r (e, ord)
  ),
  -- can_view_item một lần mỗi slug (≤ 50), không phải mỗi dòng nối.
  quiz as materialized (
    select i.slug, i.id
    from public.items i
    where i.space_id = v_space
      and i.type = 'quiz'
      and i.deleted_at is null
      and i.slug in (select distinct refs.slug from refs)
      and public.can_view_item(i.id)
  )
  select coalesce(jsonb_agg(
           case
             when x.id is null then jsonb_build_object(
               'ref', jsonb_build_object('item', r.slug, 'section', r.skey, 'number', r.num),
               'missing', true)
             else jsonb_build_object(
               'ref', jsonb_build_object('item', r.slug, 'section', r.skey, 'number', r.num),
               'id', x.id,
               'type', x.type,
               'stem_md', x.stem_md,
               'options', x.options,
               'lock_options', x.lock_options,
               'answer', x.answer,
               'explanation_md', x.explanation_md,
               'section_title', s.title,
               'number', x.number)
           end
           order by r.ord), '[]'::jsonb)
  into v_result
  from refs r
  left join quiz q on q.slug = r.slug
  left join public.quiz_sections s on s.quiz_id = q.id and s.key = r.skey
  left join public.questions x on x.section_id = s.id and x.number = r.num;

  return v_result;
end;
$$;

revoke all on function public.get_embedded_questions(uuid, jsonb) from public, anon, authenticated;
grant execute on function public.get_embedded_questions(uuid, jsonb) to anon, authenticated;

comment on function public.get_embedded_questions(uuid, jsonb) is
  'Câu hỏi :::quiz của một bài học (P6-16, D-46): cùng không gian, quiz xem được, kèm đáp án như get_quiz.';

notify pgrst, 'reload schema';

insert into public.app_migrations (id) values ('020_embeds') on conflict (id) do nothing;

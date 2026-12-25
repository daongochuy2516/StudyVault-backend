-- 034_exam_only_no_bank.sql · Quiz chỉ thi không có kho đáp án (D-73)
--
-- Làm gì:     quiz không cho luyện tập (quiz_is_secret) không còn kho đáp án ở bất kỳ dạng nào:
--               my_revealed_answers: luôn trả { reveal: false, answers: [], assets: [] }, kể cả khi
--                                    công tắc showExplanationInExam bật và người gọi đã nộp bài.
--                                    Quiz có luyện tập giữ nguyên như 023.
--               search_content:      bỏ câu hỏi của quiz chỉ thi khỏi kết quả (kết quả loại câu hỏi
--                                    vốn mở kho đáp án ở đúng câu). Mục quiz vẫn tìm được theo tên.
--             Xem lại từng bài đã nộp (get_exam_review) không đổi: vẫn theo công tắc. Phiếu thi
--             (get_quiz_content `questions`) cũng không đổi: đề không đáp án, cần để làm bài.
-- Chạy trước: 023_exam_grading (quiz_modes, quiz_is_secret), 024_quiz_paper_assets (thân mới nhất
--             của search_content).
-- Chạy lại:   an toàn (create or replace).
-- Tương thích ngược (D-19): cùng chữ ký, cùng hình dạng kết quả. Frontend cũ nhận kho rỗng như khi
--             công tắc tắt.
--
-- Đặc tả: docs/project/baseline/12-decisions.md D-73; 04-access-control.md; 09-ui-ux.md §3.4.

-- my_revealed_answers (023) + quiz chỉ thi luôn rỗng ------------------------------------------------
create or replace function public.my_revealed_answers(p_quiz_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_uid uuid;
  v_ids uuid[];
begin
  v_uid := public.progress_require_account();
  if p_quiz_id is null
     or not exists (select 1 from public.quizzes q where q.item_id = p_quiz_id)
     or not public.can_view_item(p_quiz_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  -- 034: quiz chỉ thi không có kho đáp án (xem lại từng bài qua get_exam_review).
  if public.quiz_is_secret(p_quiz_id) or not public.quiz_reveal(p_quiz_id) then
    return jsonb_build_object('reveal', false, 'answers', '[]'::jsonb, 'assets', '[]'::jsonb);
  end if;

  v_ids := array(
    select distinct (r.e ->> 'q')::uuid
    from public.exam_sessions s
    cross join lateral jsonb_array_elements(s.results) as r(e)
    where s.user_id = v_uid and s.quiz_id = p_quiz_id and s.submitted_at is not null);

  return jsonb_build_object(
    'reveal', true,
    'answers', coalesce((
      select jsonb_agg(jsonb_build_object('q', x.id, 'answer', x.answer,
                                          'explanation_md', x.explanation_md)
                       order by sec.sort_order, sec.key, x.sort_order, x.number)
      from public.questions x
      join public.quiz_sections sec on sec.id = x.section_id
      where x.quiz_id = p_quiz_id and x.id = any (v_ids)), '[]'::jsonb),
    'assets', public.quiz_assets_json(p_quiz_id,
                public.quiz_asset_names(p_quiz_id, array['explanation'], v_ids)));
end;
$$;

-- search_content (024) + bỏ câu của quiz chỉ thi ---------------------------------------------------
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
      -- 034: quiz chỉ thi không có kho đáp án để mở câu, và đề không lộ ra ngoài bài thi.
      and exists (select 1 from public.quizzes qz
                  where qz.item_id = q.quiz_id
                    and 'practice' = any (public.quiz_modes(qz.settings)))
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

-- Quyền: create or replace giữ quyền cũ; đặt lại cho chắc (như 023, 024).
revoke all on function public.my_revealed_answers(uuid) from public, anon, authenticated;
grant execute on function public.my_revealed_answers(uuid) to authenticated;
revoke all on function public.search_content(text, uuid, text[], int, int) from public;
grant execute on function public.search_content(text, uuid, text[], int, int) to anon, authenticated;

notify pgrst, 'reload schema';

insert into public.app_migrations (id) values ('034_exam_only_no_bank') on conflict (id) do nothing;

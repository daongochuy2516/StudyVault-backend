-- 026_legacy_answer_retire.sql · Bỏ đường đáp án cũ (batch E bước 2, P6-33, D-51)
--
-- Làm gì:     bước 1 (023) đã đưa người học sang get_quiz_content / start_exam / submit_exam /
--             check_embedded_answers và chỉ giấu đáp án của quiz kín. Bước này bỏ đáp án khỏi các
--             RPC cũ cho MỌI quiz:
--               get_quiz:               người không sửa được luôn nhận answer / explanation_md null
--                                       (như get_quiz_content mode questions, không kèm
--                                       has_explanation); người sửa được giữ nguyên. Bỏ
--                                       ops_touch('legacy.get_quiz.viewer'), về lại stable.
--               get_embedded_questions: answer / explanation_md luôn null với mọi người (kể cả người
--                                       sửa được: trình đọc chấm câu tham chiếu bằng
--                                       check_embedded_answers, khung xem trước của trang soạn
--                                       không gọi RPC này). Giữ khoá cho đúng hình dạng cũ.
--               export_quiz:            người không sửa được → forbidden (quiz kín giữ detail
--                                       secret_quiz của bước 1).
--               submit_attempt:         người không sửa được gửi mode exam → forbidden detail
--                                       exam_server_only trên mọi quiz (bài thi chỉ chấm qua
--                                       submit_exam). Luyện tập giữ nguyên; người sửa được giữ nguyên.
--             Không xoá / sửa dữ liệu (lượt thi cũ trong attempts, bộ đếm ops_status giữ nguyên).
-- Chạy trước: 023_exam_grading (thân mới nhất của bốn hàm), 024, 025.
-- Chạy lại:   an toàn (create or replace).
-- Tương thích ngược (D-19): chỉ chạy khi bản frontend batch E đã deploy ≥ 48 giờ và bộ đếm
--             legacy.get_quiz.viewer ngừng tăng (prod: 0 lượt). Frontend hiện tại không gọi get_quiz,
--             chỉ người sửa được gọi export_quiz, bài thi không gửi submit_attempt, câu tham chiếu
--             không đọc đáp án từ get_embedded_questions. Tab còn chạy bundle cũ hơn batch E: quiz
--             của người học lỗi tới khi tải lại (deployment-and-ops §3.5); lượt thi cũ trong outbox
--             nhận forbidden và bị bỏ (forbidden có trong PERMANENT_CODES), không kẹt hàng đợi.
--
-- Đặc tả: docs/project/baseline/12-decisions.md D-51; 04-access-control.md; 06-data-model.md;
--         docs/project/plan/deployment-and-ops.md §3.5.

-- get_quiz (023): người không sửa được không bao giờ nhận đáp án / lời giải --------------------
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

-- export_quiz (023): bản xuất SVQF có đáp án, chỉ người sửa được ------------------------------
create or replace function public.export_quiz(p_item_id uuid)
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
     or not exists (select 1 from public.quizzes q where q.item_id = p_item_id)
     or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  -- Bản xuất chứa đáp án: chỉ người sửa được. Quiz kín giữ detail secret_quiz của bước 1.
  if not public.can_edit_item(p_item_id) then
    if public.quiz_is_secret(p_item_id) then
      raise exception 'forbidden' using errcode = '42501', detail = 'secret_quiz';
    end if;
    raise exception 'forbidden' using errcode = '42501';
  end if;

  select jsonb_build_object(
    'format', 'studyvault.quiz',
    'version', 1,
    'title', i.title,
    'language', q.language,
    'sections', coalesce((
      select jsonb_agg(
               jsonb_strip_nulls(jsonb_build_object(
                 'key', s.key, 'title', s.title, 'description', s.description))
               || jsonb_build_object('questions', coalesce((
                    select jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
                             'n', x.number,
                             'type', x.type,
                             'stem', x.stem_md,
                             'options', case when x.type in ('single', 'multiple') then (
                               select jsonb_agg(a.e -> 'md' order by a.o)
                               from jsonb_array_elements(x.options) with ordinality as a(e, o)) end,
                             'answer', case x.type
                               when 'single' then (
                                 select to_jsonb(chr(64 + a.o::int))
                                 from jsonb_array_elements(x.options) with ordinality as a(e, o)
                                 where (a.e ->> 'id') = (x.answer #>> '{}'))
                               when 'multiple' then (
                                 select jsonb_agg(chr(64 + a.o::int) order by a.o)
                                 from jsonb_array_elements(x.options) with ordinality as a(e, o)
                                 where x.answer ? (a.e ->> 'id'))
                               when 'true_false' then to_jsonb((x.answer #>> '{}') = 'a')
                               else x.answer end,
                             'explanation', x.explanation_md,
                             'lockOptions', case when x.lock_options then true end,
                             'tags', case when cardinality(x.tags) > 0 then to_jsonb(x.tags) end,
                             'difficulty', x.difficulty,
                             'source', x.source_ref))
                           order by x.sort_order, x.number)
                    from public.questions x where x.section_id = s.id), '[]'::jsonb))
             order by s.sort_order, s.key)
      from public.quiz_sections s where s.quiz_id = q.item_id), '[]'::jsonb)
  ) into v_result
  from public.quizzes q
  join public.items i on i.id = q.item_id
  where q.item_id = p_item_id;

  return v_result;
end;
$$;

-- get_embedded_questions (023): không bao giờ trả đáp án / lời giải (chấm bằng
-- check_embedded_answers). Phần còn lại giữ nguyên 023.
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
  -- can_view_item một lần mỗi slug (≤ 50), không phải mỗi dòng nối. Quiz kín chỉ người sửa được.
  quiz as materialized (
    select i.slug, i.id
    from public.items i
    where i.space_id = v_space
      and i.type = 'quiz'
      and i.deleted_at is null
      and i.slug in (select distinct refs.slug from refs)
      and public.can_view_item(i.id)
      and (public.quiz_allows(i.id, 'practice') or public.can_edit_item(i.id))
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
               'answer', null,
               'explanation_md', null,
               'section_title', s.title,
               'number', x.number,
               'checkable', public.item_live(q.id),
               'learner_hidden', not public.quiz_allows(q.id, 'practice'),
               'assets', public.quiz_assets_json(q.id,
                 public.quiz_asset_names(q.id, array['stem', 'option'], array[x.id])))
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

-- submit_attempt (023): mode exam của người không sửa được → forbidden exam_server_only trên mọi
-- quiz; chế độ khác không được phép → mode_not_allowed:<mode> như 023. Phần còn lại giữ nguyên.
create or replace function public.submit_attempt(p_payload jsonb)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  c_uuid constant text := '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$';
  v_uid uuid;
  v_quiz uuid;
  v_client uuid;
  v_mode text;
  v_final boolean;
  v_config jsonb;
  v_answers jsonb;
  v_started timestamptz;
  v_duration int;
  v_row public.attempts;
  v_calc jsonb;
  v_merged jsonb;
  v_results jsonb;
  v_correct int;
  v_wrong int;
  v_blank int;
  v_total int;
  v_secret boolean;
begin
  v_uid := public.progress_require_account();

  -- Dạng payload.
  if octet_length(p_payload::text) > 1000000 then
    raise exception 'too_large' using errcode = 'P0001', detail = 'payload';
  end if;
  if jsonb_typeof(p_payload) is distinct from 'object' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'payload';
  end if;
  if jsonb_typeof(p_payload -> 'quiz_id') is distinct from 'string'
     or (p_payload ->> 'quiz_id') !~ c_uuid then
    raise exception 'invalid_input' using errcode = '22023', detail = 'quiz_id';
  end if;
  v_quiz := (p_payload ->> 'quiz_id')::uuid;
  if jsonb_typeof(p_payload -> 'client_id') is distinct from 'string'
     or (p_payload ->> 'client_id') !~ c_uuid then
    raise exception 'invalid_input' using errcode = '22023', detail = 'client_id';
  end if;
  v_client := (p_payload ->> 'client_id')::uuid;
  if jsonb_typeof(p_payload -> 'mode') is distinct from 'string'
     or (p_payload ->> 'mode') not in ('practice', 'exam') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'mode';
  end if;
  v_mode := p_payload ->> 'mode';
  if coalesce(jsonb_typeof(p_payload -> 'final'), 'null') = 'null' then
    v_final := true;
  elsif jsonb_typeof(p_payload -> 'final') = 'boolean' then
    v_final := (p_payload ->> 'final')::boolean;
  else
    raise exception 'invalid_input' using errcode = '22023', detail = 'final';
  end if;
  if coalesce(jsonb_typeof(p_payload -> 'config'), 'null') = 'null' then
    v_config := '{}'::jsonb;
  elsif jsonb_typeof(p_payload -> 'config') = 'object' then
    v_config := p_payload -> 'config';
    if octet_length(v_config::text) > 4096 then
      raise exception 'too_large' using errcode = 'P0001', detail = 'config';
    end if;
  else
    raise exception 'invalid_input' using errcode = '22023', detail = 'config';
  end if;
  if jsonb_typeof(p_payload -> 'answers') is distinct from 'array' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'answers';
  end if;
  v_answers := p_payload -> 'answers';
  if jsonb_array_length(v_answers) > 2000 then
    raise exception 'too_large' using errcode = 'P0001', detail = 'answers';
  end if;
  if exists (
    select 1 from jsonb_array_elements(v_answers) as a(e)
    where case
      when jsonb_typeof(a.e) <> 'object' then true
      when jsonb_typeof(a.e -> 'q') is distinct from 'string' then true
      when (a.e ->> 'q') !~ c_uuid then true
      when coalesce(jsonb_typeof(a.e -> 'f'), 'null') not in ('null', 'boolean') then true
      when coalesce(jsonb_typeof(a.e -> 'c'), 'null') = 'null' then false
      when jsonb_typeof(a.e -> 'c') = 'string' then char_length(a.e ->> 'c') > 500
      when jsonb_typeof(a.e -> 'c') = 'array' then
        jsonb_array_length(a.e -> 'c') > 10
        or exists (select 1 from jsonb_array_elements(a.e -> 'c') as b(v)
                   where jsonb_typeof(b.v) <> 'string' or char_length(b.v #>> '{}') > 50)
      else true
    end
  ) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'answer';
  end if;
  if (select count(*) from jsonb_array_elements(v_answers))
     <> (select count(distinct lower(a.e ->> 'q')) from jsonb_array_elements(v_answers) as a(e)) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'duplicate_q';
  end if;
  if coalesce(jsonb_typeof(p_payload -> 'started_at'), 'null') = 'null' then
    v_started := now();
  elsif jsonb_typeof(p_payload -> 'started_at') = 'string' then
    begin
      v_started := (p_payload ->> 'started_at')::timestamptz;
    exception when others then
      raise exception 'invalid_input' using errcode = '22023', detail = 'started_at';
    end;
    if v_started is null or not isfinite(v_started) then
      raise exception 'invalid_input' using errcode = '22023', detail = 'started_at';
    end if;
    v_started := least(greatest(v_started, now() - interval '7 days'), now());
  else
    raise exception 'invalid_input' using errcode = '22023', detail = 'started_at';
  end if;
  if coalesce(jsonb_typeof(p_payload -> 'duration_s'), 'null') = 'null' then
    v_duration := least(greatest(extract(epoch from now() - v_started), 0), 604800)::int;
  elsif jsonb_typeof(p_payload -> 'duration_s') = 'number' then
    -- Kẹp vào 0…7 ngày thay vì từ chối (tab luyện tập để mở lâu vẫn ghi được).
    v_duration := least(greatest(round((p_payload ->> 'duration_s')::numeric), 0), 604800)::int;
  else
    raise exception 'invalid_input' using errcode = '22023', detail = 'duration_s';
  end if;

  -- Quiz phải xem được.
  if not exists (select 1 from public.quizzes q where q.item_id = v_quiz)
     or not public.can_view_item(v_quiz) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;

  -- Chế độ quiz (023, 026): forbidden kèm lý do (outbox cũ bỏ forbidden, không kẹt hàng đợi). Thi
  -- của người không sửa được chỉ qua start_exam / submit_exam, trên mọi quiz.
  v_secret := public.quiz_is_secret(v_quiz);
  if not public.can_edit_item(v_quiz) then
    if v_mode = 'exam' then
      raise exception 'forbidden' using errcode = '42501', detail = 'exam_server_only';
    elsif not public.quiz_allows(v_quiz, v_mode) then
      raise exception 'forbidden' using errcode = '42501', detail = 'mode_not_allowed:' || v_mode;
    end if;
  end if;

  -- Lượt mới (client_id chưa có): giới hạn số lượt tạo mỗi phút và số lượt dở còn giữ, để một
  -- tài khoản không làm phình bảng hay thổi phồng thống kê của người soạn.
  if not exists (select 1 from public.attempts a where a.user_id = v_uid and a.client_id = v_client)
  then
    if (select count(*) from public.attempts a
        where a.user_id = v_uid and a.created_at > now() - interval '1 minute') >= 30 then
      raise exception 'rate_limited' using errcode = 'P0001', detail = 'attempts';
    end if;
    -- Giữ tối đa 19 lượt dở cũ + lượt sắp tạo = 20.
    delete from public.attempts a
    where a.id in (select o.id from public.attempts o
                   where o.user_id = v_uid and o.finished_at is null
                   order by o.updated_at desc, o.created_at desc
                   offset 19);
  end if;

  -- Một dòng mỗi (người, client_id); khoá dòng để các lần gửi song song của cùng lượt chạy tuần tự.
  insert into public.attempts (user_id, quiz_id, client_id, mode, config, started_at, duration_s)
  values (v_uid, v_quiz, v_client, v_mode, v_config, v_started, v_duration)
  on conflict (user_id, client_id) do nothing;
  select * into v_row from public.attempts a
  where a.user_id = v_uid and a.client_id = v_client
  for update;
  if v_row.quiz_id <> v_quiz or v_row.mode <> v_mode then
    raise exception 'invalid_input' using errcode = '22023', detail = 'client_id';
  end if;

  -- Gửi lại sau khi đã nộp: không đổi gì, trả kết quả đã lưu.
  if v_row.finished_at is not null then
    select coalesce(jsonb_agg(jsonb_build_object('q', s.e -> 'q', 'ok', s.e -> 'ok') order by p.o),
                    '[]'::jsonb)
    into v_results
    from jsonb_array_elements(v_answers) with ordinality as p(e, o)
    join jsonb_array_elements(v_row.answers) as s(e) on (s.e ->> 'q')::uuid = (p.e ->> 'q')::uuid;
    return jsonb_build_object(
      'attempt_id', v_row.id, 'final', true, 'replayed', true,
      'correct', v_row.correct, 'wrong', v_row.wrong, 'blank', v_row.blank, 'total', v_row.total,
      'score_pct', public.progress_score_pct(v_row.correct, v_row.total),
      'results', v_results);
  end if;

  -- Câu của lần gửi này có trong quiz: câu đã ghi giữ nguyên (lần đầu thắng), câu mới chấm lại.
  with p as (
    select (a.e ->> 'q')::uuid as q, coalesce(a.e -> 'c', 'null'::jsonb) as c,
           coalesce((a.e ->> 'f')::boolean, false) as f, a.o
    from jsonb_array_elements(v_answers) with ordinality as a(e, o)
  ),
  s as (
    select (a.e ->> 'q')::uuid as q, a.e as entry
    from jsonb_array_elements(v_row.answers) as a(e)
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'entry', coalesce(s.entry, jsonb_build_object(
                      'q', x.id, 'c', p.c, 'ok', public.progress_grade(x.type, x.answer, p.c),
                      'f', p.f)),
           'new', s.entry is null)
         order by p.o), '[]'::jsonb)
  into v_calc
  from p
  join public.questions x on x.id = p.q and x.quiz_id = v_quiz
  left join s on s.q = p.q;

  -- Thống kê từng câu: chỉ câu mới ghi và không bỏ trống; quiz kín không bao giờ ghi.
  if not v_secret then
    insert into public.question_stats as qs
      (user_id, question_id, quiz_id, seen, correct, wrong, last_answered_at, last_wrong_at, last_ok)
    select v_uid, n.q, v_quiz, 1, n.ok::int, (not n.ok)::int, now(),
           case when not n.ok then now() end, n.ok
    from (select (c.e #>> '{entry,q}')::uuid as q, (c.e #>> '{entry,ok}')::boolean as ok
          from jsonb_array_elements(v_calc) as c(e)
          where (c.e ->> 'new')::boolean) as n
    where n.ok is not null
    on conflict (user_id, question_id) do update
    set seen = qs.seen + 1,
        correct = qs.correct + excluded.correct,
        wrong = qs.wrong + excluded.wrong,
        last_answered_at = now(),
        last_wrong_at = coalesce(excluded.last_wrong_at, qs.last_wrong_at),
        last_ok = excluded.last_ok;
  end if;

  -- Gộp: câu đã ghi trước mà lần này không gửi (giữ ở đầu) + câu của lần này theo thứ tự gửi.
  select coalesce(jsonb_agg(m.entry order by m.grp, m.o), '[]'::jsonb)
  into v_merged
  from (
    select 0 as grp, a.o, a.e as entry
    from jsonb_array_elements(v_row.answers) with ordinality as a(e, o)
    where not exists (select 1 from jsonb_array_elements(v_calc) as c(e)
                      where (c.e #>> '{entry,q}')::uuid = (a.e ->> 'q')::uuid)
    union all
    select 1, c.o, c.e -> 'entry'
    from jsonb_array_elements(v_calc) with ordinality as c(e, o)
  ) as m;

  select count(*) filter (where m.e -> 'ok' = 'true'::jsonb),
         count(*) filter (where m.e -> 'ok' = 'false'::jsonb),
         count(*) filter (where coalesce(m.e -> 'ok', 'null'::jsonb) = 'null'::jsonb),
         count(*)
  into v_correct, v_wrong, v_blank, v_total
  from jsonb_array_elements(v_merged) as m(e);

  -- Một lượt giữ tối đa 2000 câu (gửi nhiều phần cũng vậy). raise huỷ cả lần gọi, kể cả
  -- question_stats vừa ghi ở trên.
  if v_total > 2000 then
    raise exception 'too_large' using errcode = 'P0001', detail = 'answers';
  end if;
  -- Nộp mà không có câu nào được chấm (gửi rỗng, mọi câu đã bị xoá): không tính là một lượt
  -- 0%, để lượt ở trạng thái dở (không vào số lượt / điểm, được dọn như lượt dở khác).
  if v_final and v_total = 0 then
    v_final := false;
  end if;

  update public.attempts a
  set answers = v_merged,
      correct = v_correct,
      wrong = v_wrong,
      blank = v_blank,
      total = v_total,
      finished_at = case when v_final then now() else a.finished_at end,
      duration_s = case when v_final then v_duration else a.duration_s end,
      config = case when v_final then v_config else a.config end
  where a.id = v_row.id;

  select coalesce(jsonb_agg(jsonb_build_object('q', c.e #> '{entry,q}', 'ok', c.e #> '{entry,ok}')
                            order by c.o), '[]'::jsonb)
  into v_results
  from jsonb_array_elements(v_calc) with ordinality as c(e, o);

  return jsonb_build_object(
    'attempt_id', v_row.id, 'final', v_final, 'replayed', false,
    'correct', v_correct, 'wrong', v_wrong, 'blank', v_blank, 'total', v_total,
    'score_pct', public.progress_score_pct(v_correct, v_total),
    'results', v_results);
end;
$$;

-- Quyền: create or replace giữ quyền cũ; đặt lại cho chắc (như 023).
revoke all on function public.get_quiz(uuid) from public;
grant execute on function public.get_quiz(uuid) to anon, authenticated;
revoke all on function public.export_quiz(uuid) from public;
grant execute on function public.export_quiz(uuid) to anon, authenticated;
revoke all on function public.get_embedded_questions(uuid, jsonb) from public, anon, authenticated;
grant execute on function public.get_embedded_questions(uuid, jsonb) to anon, authenticated;
revoke all on function public.submit_attempt(jsonb) from public, anon, authenticated;
grant execute on function public.submit_attempt(jsonb) to authenticated;

notify pgrst, 'reload schema';

-- Ghi sổ ------------------------------------------------------------------------------------------

insert into public.app_migrations (id) values ('026_legacy_answer_retire') on conflict (id) do nothing;

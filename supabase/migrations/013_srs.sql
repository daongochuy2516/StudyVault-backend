-- 013_srs.sql · Ôn tập ngắt quãng (Phase 6: P6-12) + chấm short_text không phụ thuộc locale (P6-11)
--
-- Làm gì:     thêm lịch ôn vào question_stats (srs_ease, srs_interval_days, srs_reps; due_at đã có
--             từ 010). Trigger question_stats_srs (BEFORE INSERT OR UPDATE OF correct, wrong) tính
--             lịch theo SM-2 chấm nhị phân (D-38): mỗi lần correct / wrong tăng là một lần ôn.
--             submit_attempt (010) ghi question_stats một lần mỗi câu mỗi lượt (D-32) nên không phải
--             viết lại submit_attempt hay import_guest_progress.
--             RPC: my_due_summary (thẻ "Hôm nay cần ôn" ở /me), my_due_questions (danh sách câu đến
--             hạn của một quiz, cho chế độ "Ôn tập đến hạn"), my_review_status (số câu đến hạn và lần
--             ôn tới của một quiz, cho màn kết quả). Chỉ tài khoản thật (is_account()); khách không
--             có lịch ôn.
--             Chấm short_text không phụ thuộc locale của cụm Postgres: progress_normalize_text
--             dùng lớp khoảng trắng viết tường minh (đúng tập \s của ICU) và lower(... collate
--             "und-x-icu") (chữ thường Unicode đầy đủ như toLowerCase của JS, kể cả sigma cuối);
--             progress_grade (viết lại từ 010, chỉ đổi phép thử bỏ trống) dùng cùng tập khoảng
--             trắng thay cho !~ '\S'. Client (engine/grade.ts normalizeShortText / isBlank) dùng
--             cùng tập; bộ mẫu chung trong supabase/tests/013_srs.test.sql. Cần Postgres dựng có
--             ICU (collation "und-x-icu"; prod: ICU, PG 17.6, đã kiểm).
--             Trigger questions_short_text_check: từ chối đáp án short_text chuẩn hoá ra rỗng (không
--             bao giờ chấm đúng được), lỗi invalid_question 'answer' như 007.
-- Chạy trước: 010_progress.
-- Chạy lại:   an toàn (add column if not exists, create or replace, drop trigger if exists).
-- Tương thích ngược: chỉ thêm cột có mặc định, thêm hàm; frontend cũ không đọc các cột mới.
--
-- Đặc tả: docs/project/baseline/06-data-model.md §6 (question_stats), §8; 12-decisions.md D-38.
--
-- Luật lịch ôn (dC = correct mới - correct cũ, dW = wrong mới - wrong cũ; INSERT coi cũ = 0):
--   dW > 0                         → reps = 0, interval = 1, ease = max(1.3, ease - 0.2),
--                                    due_at = now() + 10 phút (sai thì ôn lại sớm).
--   dC > 0 và (INSERT hoặc chưa có due_at hoặc now() >= due_at cũ)
--                                  → reps += 1; interval = 1 (reps 1) / 6 (reps 2) /
--                                    min(3650, ceil(interval * ease)) (reps ≥ 3);
--                                    due_at = now() + interval ngày. Ease giữ nguyên.
--   dC > 0 nhưng ôn sớm (chưa tới due_at) → không đổi gì (ôn sớm không được tính tiến).
--   Không đổi bộ đếm (toggle_flag, reset_my_wrong…) → không đổi lịch; dòng 0 / 0 không có lịch.
--   import_guest_progress đặt wrong = greatest(wrong, 1): dòng đã có wrong ≥ 1 thì dW = 0, không
--   bị xếp lại lịch; dòng mới hoặc chưa từng sai thì tính như một lần sai.
--   reset_my_wrong giữ nguyên lịch; delete_my_progress xoá dòng nên mất lịch.
--   INSERT … ON CONFLICT DO UPDATE: trigger BEFORE INSERT sửa dòng đề xuất, vô hại vì DO UPDATE
--   SET của 010 không dùng cột SRS; trigger BEFORE UPDATE tính lại từ dòng cũ (test ghim).

-- Cột ----------------------------------------------------------------------------------

alter table public.question_stats
  add column if not exists srs_ease real not null default 2.5
    constraint question_stats_srs_ease_check
    check (srs_ease >= 1.3::real and srs_ease <= 3.0::real),
  add column if not exists srs_interval_days int not null default 0
    constraint question_stats_srs_interval_check
    check (srs_interval_days between 0 and 3650),
  add column if not exists srs_reps int not null default 0
    constraint question_stats_srs_reps_check
    check (srs_reps >= 0);

comment on column public.question_stats.due_at is
  'Lần ôn tới (013_srs, trigger question_stats_srs). null = chưa có lịch.';
comment on column public.question_stats.srs_ease is 'Hệ số dễ SM-2 (1.3..3.0, mặc định 2.5).';
comment on column public.question_stats.srs_interval_days is 'Khoảng ôn hiện tại (ngày, 0..3650).';
comment on column public.question_stats.srs_reps is 'Số lần ôn đúng liên tiếp đúng hạn.';

-- Câu đến hạn của một người: lọc theo due_at <= now().
create index if not exists question_stats_user_due_idx
  on public.question_stats (user_id, due_at)
  where due_at is not null;

-- Trigger --------------------------------------------------------------------------------

-- Không phải security definer: chạy với quyền của lệnh ghi (các RPC security definer của 010).
create or replace function public.question_stats_srs()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_dc int := new.correct - case when tg_op = 'UPDATE' then old.correct else 0 end;
  v_dw int := new.wrong - case when tg_op = 'UPDATE' then old.wrong else 0 end;
begin
  if v_dw > 0 then
    new.srs_reps := 0;
    new.srs_interval_days := 1;
    new.srs_ease := greatest(round(new.srs_ease::numeric - 0.2, 2), 1.3)::real;
    new.due_at := now() + interval '10 minutes';
  elsif v_dc > 0
        and (tg_op = 'INSERT' or old.due_at is null or now() >= old.due_at) then
    new.srs_reps := new.srs_reps + 1;
    new.srs_interval_days := case
      when new.srs_reps = 1 then 1
      when new.srs_reps = 2 then 6
      else least(3650,
                 ceil(greatest(new.srs_interval_days, 1) * least(greatest(new.srs_ease::numeric, 1.3), 3.0)))::int
    end;
    new.due_at := now() + make_interval(days => new.srs_interval_days);
  end if;
  return new;
end;
$$;

drop trigger if exists question_stats_srs on public.question_stats;
create trigger question_stats_srs
  before insert or update of correct, wrong on public.question_stats
  for each row execute function public.question_stats_srs();

-- Chấm short_text: khoảng trắng tường minh ------------------------------------------------

-- Giống normalizeShortText (src/features/quiz/engine/grade.ts): NFD, bỏ dấu (các khối dấu kết hợp
-- dưới đây), đ → d, gộp khoảng trắng (tập dưới đây = \s của ICU, không gồm U+FEFF), bỏ khoảng trắng
-- hai đầu, chữ thường. Trước đây dùng \s và lower() theo collation mặc định nên kết quả phụ thuộc
-- locale của cụm Postgres (libc: NBSP / NEL không là khoảng trắng, lower('ΟΔΟΣ') = 'οδοσ').
-- collate "und-x-icu": chữ thường ICU gốc, khớp toLowerCase của JS bất kể collation của đối số.
create or replace function public.progress_normalize_text(p text)
returns text
language sql
immutable
set search_path = ''
as $$
  select lower(btrim(regexp_replace(
    translate(
      regexp_replace(normalize(coalesce(p, ''), NFD),
                     '[\u0300-\u036f\u1ab0-\u1aff\u1dc0-\u1dff\u20d0-\u20ff\ufe20-\ufe2f]', '', 'g'),
      'đĐ', 'dD'),
    '[\u0009-\u000d\u001c-\u0020\u0085\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]+',
    ' ', 'g'), ' ') collate "und-x-icu");
$$;

-- Như 010, chỉ đổi phép thử bỏ trống: chuỗi chỉ gồm tập khoảng trắng tường minh ở trên (giống
-- isBlank của client) thay cho !~ '\S' (theo locale: libc coi NBSP / NEL là ký tự thường).
create or replace function public.progress_grade(p_type text, p_answer jsonb, p_choice jsonb)
returns boolean
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_kind text := jsonb_typeof(p_choice);
  v_picked text[];
  v_expected text[];
  v_given text;
begin
  if v_kind is null or v_kind = 'null'
     or (v_kind = 'string' and (p_choice #>> '{}') ~
         '^[\u0009-\u000d\u001c-\u0020\u0085\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]*$')
     or (v_kind = 'array' and jsonb_array_length(p_choice) = 0) then
    return null;
  end if;
  if v_kind not in ('string', 'array') then
    return false;
  end if;

  if p_type = 'short_text' then
    if v_kind <> 'string' then
      return false;
    end if;
    v_given := public.progress_normalize_text(p_choice #>> '{}');
    if v_given = '' then
      return false;
    end if;
    if jsonb_typeof(p_answer) = 'array' then
      return exists (select 1 from jsonb_array_elements_text(p_answer) as a(t)
                     where public.progress_normalize_text(a.t) = v_given);
    end if;
    return coalesce(public.progress_normalize_text(p_answer #>> '{}') = v_given, false);
  end if;

  if v_kind = 'string' then
    v_picked := array[p_choice #>> '{}'];
  else
    v_picked := array(select a.t from jsonb_array_elements_text(p_choice) as a(t));
  end if;
  if jsonb_typeof(p_answer) = 'array' then
    v_expected := array(select a.t from jsonb_array_elements_text(p_answer) as a(t));
  else
    v_expected := array[p_answer #>> '{}'];
  end if;

  if p_type in ('single', 'true_false') then
    if cardinality(v_picked) <> 1 then
      return false;
    end if;
    return coalesce(v_picked[1] = v_expected[1], false);
  elsif p_type = 'multiple' then
    -- Đúng khi chọn đủ và không thừa (so tập hợp).
    return v_picked <@ v_expected and v_expected <@ v_picked;
  end if;
  return false;
end;
$$;

-- Đáp án short_text không bao giờ chấm đúng được: chuẩn hoá ra rỗng (vd. chỉ có dấu rời U+0301;
-- hay chỉ NBSP / NEL trên cụm libc, nơi \S của 007 coi chúng là chữ). check_question_row (007) chặn \S theo
-- locale; trigger này chặn thêm theo đúng hàm chấm, cùng lỗi invalid_question 'answer'. Tên
-- questions_short_text_check xếp sau questions_check_row nên chạy sau (quiz_id đã được điền).
create or replace function public.check_short_text_answer()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_key text;
begin
  if new.type = 'short_text' and jsonb_typeof(new.answer) = 'array'
     and exists (select 1 from jsonb_array_elements(new.answer) as a(e)
                 where jsonb_typeof(a.e) = 'string'
                   and public.progress_normalize_text(a.e #>> '{}') = '') then
    -- Như 007: người không sửa được quiz chỉ nhận forbidden, không thấy khoá phần / lý do.
    if public.is_api_caller() and not public.can_edit_item(new.quiz_id) then
      raise exception 'forbidden' using errcode = '42501';
    end if;
    select s.key into v_key from public.quiz_sections s where s.id = new.section_id;
    raise exception 'invalid_question' using errcode = 'P0001',
      detail = format('answer @ %s#%s', coalesce(v_key, '?'), coalesce(new.number::text, '?'));
  end if;
  return new;
end;
$$;

drop trigger if exists questions_short_text_check on public.questions;
create trigger questions_short_text_check
  before insert or update of type, answer on public.questions
  for each row execute function public.check_short_text_answer();

-- RPC ------------------------------------------------------------------------------------

-- Quiz còn xem được và không nằm trong thùng rác (mục / không gian). Admin / người sửa xem được
-- mục đã xoá mềm qua can_view_item, nhưng không ôn tập trên mục đó.
create or replace function public.srs_quiz_visible(p_quiz_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select p_quiz_id is not null
    and exists (
      select 1
      from public.quizzes q
      join public.items i on i.id = q.item_id
      join public.spaces sp on sp.id = i.space_id
      where q.item_id = p_quiz_id and i.deleted_at is null and sp.deleted_at is null)
    and public.can_view_item(p_quiz_id);
$$;

-- Thẻ "Hôm nay cần ôn" (/me): mỗi quiz còn câu đến hạn một dòng, quá hạn lâu nhất trước, ≤ 50 quiz.
create or replace function public.my_due_summary()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_uid uuid;
begin
  v_uid := public.progress_require_account();
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'quiz_id', r.quiz_id, 'item_id', r.quiz_id, 'title', r.title,
             'space_slug', r.space_slug, 'space_title', r.space_title, 'item_slug', r.item_slug,
             'due', r.due, 'oldest_due_at', r.oldest,
             'total_due', r.total_due, 'total_quizzes', r.total_quizzes)
           order by r.oldest, r.title, r.quiz_id)
    from (
      -- Tổng tính trên mọi quiz xem được (hàm cửa sổ chạy trước limit), không chỉ 50 dòng trả về.
      select d.quiz_id, i.title, i.slug as item_slug, sp.slug as space_slug,
             sp.title as space_title, d.due, d.oldest,
             (sum(d.due) over ())::int as total_due, (count(*) over ())::int as total_quizzes
      from (
        select s.quiz_id, count(*)::int as due, min(s.due_at) as oldest
        from public.question_stats s
        join public.questions x on x.id = s.question_id and x.quiz_id = s.quiz_id
        where s.user_id = v_uid and s.due_at is not null and s.due_at <= now()
        group by s.quiz_id
      ) as d
      join public.items i on i.id = d.quiz_id
      join public.spaces sp on sp.id = i.space_id
      where d.due > 0 and i.deleted_at is null and sp.deleted_at is null
        and public.can_view_item(i.id)
      order by d.oldest, i.title, d.quiz_id
      limit 50
    ) as r), '[]'::jsonb);
end;
$$;

-- Id câu đến hạn của tôi trong một quiz, quá hạn lâu nhất trước. p_limit kẹp vào 1..2000.
create or replace function public.my_due_questions(p_quiz_id uuid, p_limit int default 200)
returns uuid[]
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_uid uuid;
  v_limit int := least(greatest(coalesce(p_limit, 200), 1), 2000);
begin
  v_uid := public.progress_require_account();
  if not public.srs_quiz_visible(p_quiz_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  return array(
    select s.question_id
    from public.question_stats s
    join public.questions x on x.id = s.question_id and x.quiz_id = p_quiz_id
    join public.quiz_sections sec on sec.id = x.section_id
    where s.user_id = v_uid and s.quiz_id = p_quiz_id
      and s.due_at is not null and s.due_at <= now()
    order by s.due_at, sec.sort_order, sec.key, x.sort_order, x.number, s.question_id
    limit v_limit);
end;
$$;

-- Lịch ôn của tôi trong một quiz: số câu đến hạn, số câu có lịch, lần ôn tới (câu chưa tới hạn
-- gần nhất; null khi không có).
create or replace function public.my_review_status(p_quiz_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_uid uuid;
begin
  v_uid := public.progress_require_account();
  if not public.srs_quiz_visible(p_quiz_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  return (
    select jsonb_build_object(
             'quiz_id', p_quiz_id,
             'due', count(*) filter (where s.due_at <= now())::int,
             'scheduled', count(*)::int,
             'next_due_at', min(s.due_at) filter (where s.due_at > now()))
    from public.question_stats s
    join public.questions x on x.id = s.question_id and x.quiz_id = p_quiz_id
    where s.user_id = v_uid and s.quiz_id = p_quiz_id and s.due_at is not null);
end;
$$;

-- Quyền hàm ---------------------------------------------------------------------------

revoke all on function public.question_stats_srs() from public, anon, authenticated;
revoke all on function public.progress_normalize_text(text) from public, anon, authenticated;
revoke all on function public.progress_grade(text, jsonb, jsonb) from public, anon, authenticated;
revoke all on function public.check_short_text_answer() from public, anon, authenticated;
revoke all on function public.srs_quiz_visible(uuid) from public, anon, authenticated;
revoke all on function public.my_due_summary() from public, anon, authenticated;
revoke all on function public.my_due_questions(uuid, int) from public, anon, authenticated;
revoke all on function public.my_review_status(uuid) from public, anon, authenticated;

grant execute on function public.my_due_summary() to authenticated;
grant execute on function public.my_due_questions(uuid, int) to authenticated;
grant execute on function public.my_review_status(uuid) to authenticated;

notify pgrst, 'reload schema';

-- Ghi sổ ------------------------------------------------------------------------------

insert into public.app_migrations (id) values ('013_srs') on conflict (id) do nothing;

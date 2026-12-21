-- 010_progress.sql · Tiến độ học trên server (Phase 5: P5-01…P5-03, P5-05, P5-07…P5-10b)
--
-- Làm gì:     bảng attempts (lượt làm bài), question_stats (thống kê từng câu của từng người:
--             câu sai còn lại, đánh dấu), lesson_progress (vị trí đọc bài học). RLS chỉ cho đọc
--             dòng của chính mình hoặc admin (D-20); không có policy ghi: mọi lệnh ghi đi qua RPC
--             security definer, chỉ tài khoản thật (is_account()). Xoá tài khoản là xoá theo
--             (auth.users → profiles → 3 bảng, on delete cascade).
--             RPC: submit_attempt (chấm lại ở server từ questions.answer, không tin điểm client
--             gửi; idempotent theo client_id: chế độ luyện tập gửi từng câu với final = false,
--             mỗi câu chỉ ghi một lần mỗi lượt), my_quiz_summary, my_wrong_questions, toggle_flag,
--             reset_my_wrong, delete_my_progress, import_guest_progress, save_lesson_progress,
--             my_lesson_progress, my_progress, user_progress, my_space_progress, quiz_stats.
-- Chạy trước: 007_quizzes.
-- Chạy lại:   an toàn.
--
-- Đặc tả: docs/project/baseline/06-data-model.md §6, §8; 04-access-control.md;
--         10-security-and-privacy.md §4; 12-decisions.md D-20.
--
-- Mã lỗi (giống 007): forbidden (42501: không phải tài khoản thật, kiểm đầu tiên ở mọi RPC nên
-- không lộ gì về id; hoặc xem được nhưng không được phép), not_found (P0001: không có hoặc không
-- xem được, không lộ sự tồn tại), invalid_input (22023, detail = tên trường), too_large (P0001,
-- detail = tên trường), rate_limited (P0001: tạo quá nhiều lượt mới trong một phút; client gửi
-- lại sau). Thứ tự kiểm: is_account → dạng payload → not_found → forbidden.
-- Job pg_cron studyvault-cleanup-progress: xoá lượt dở không đụng tới quá 30 ngày.

-- Bảng --------------------------------------------------------------------------------

create table if not exists public.attempts (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  quiz_id uuid not null references public.quizzes (item_id) on delete cascade,
  -- Session.attemptId sinh ở trình duyệt; khoá idempotent (gửi lại không ghi hai lần).
  client_id uuid not null,
  mode text not null check (mode in ('practice', 'exam')),
  config jsonb not null default '{}'::jsonb
    check (jsonb_typeof(config) = 'object' and octet_length(config::text) <= 4096),
  -- Phần tử: { q: uuid, c: chuỗi | mảng chuỗi | null, ok: true | false | null (bỏ trống), f: bool }.
  answers jsonb not null default '[]'::jsonb
    check (jsonb_typeof(answers) = 'array' and jsonb_array_length(answers) <= 2000),
  correct int not null default 0 check (correct >= 0),
  wrong int not null default 0 check (wrong >= 0),
  blank int not null default 0 check (blank >= 0),
  total int not null default 0 check (total >= 0),
  duration_s int not null default 0 check (duration_s between 0 and 604800),
  started_at timestamptz not null default now(),
  -- null = lượt luyện tập đang làm dở (đã ghi từng câu); không tính vào số lượt / điểm.
  finished_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (correct + wrong + blank = total),
  -- Phủ luôn FK user_id.
  constraint attempts_user_client_key unique (user_id, client_id)
);

create index if not exists attempts_user_quiz_idx
  on public.attempts (user_id, quiz_id, finished_at desc);
create index if not exists attempts_quiz_idx on public.attempts (quiz_id, finished_at desc);

create table if not exists public.question_stats (
  user_id uuid not null references public.profiles (id) on delete cascade,
  question_id uuid not null references public.questions (id) on delete cascade,
  -- Thừa (= questions.quiz_id, câu không đổi quiz), RPC luôn điền từ questions.
  quiz_id uuid not null references public.quizzes (item_id) on delete cascade,
  seen int not null default 0 check (seen >= 0),
  correct int not null default 0 check (correct >= 0),
  wrong int not null default 0 check (wrong >= 0),
  last_answered_at timestamptz,
  last_wrong_at timestamptz,
  -- Kết quả lần trả lời (không bỏ trống) gần nhất; null = chưa trả lời hoặc đã xoá danh sách
  -- câu sai. "Câu sai còn lại" = wrong > 0 and last_ok = false.
  last_ok boolean,
  flagged boolean not null default false,
  -- Phase 6 (ôn ngắt quãng), chưa dùng.
  due_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  primary key (user_id, question_id)
);

create index if not exists question_stats_user_quiz_idx on public.question_stats (user_id, quiz_id);
create index if not exists question_stats_quiz_idx on public.question_stats (quiz_id);
create index if not exists question_stats_question_idx on public.question_stats (question_id);

create table if not exists public.lesson_progress (
  user_id uuid not null references public.profiles (id) on delete cascade,
  item_id uuid not null references public.items (id) on delete cascade,
  -- { heading?: id mục (1–200 ký tự), ratio?: 0..1, page?: 1..100000 }.
  position jsonb not null default '{}'::jsonb
    check (jsonb_typeof(position) = 'object' and octet_length(position::text) <= 1024),
  completed_at timestamptz,
  updated_at timestamptz not null default now(),
  primary key (user_id, item_id)
);

create index if not exists lesson_progress_item_idx on public.lesson_progress (item_id);

-- Trigger -----------------------------------------------------------------------------

drop trigger if exists attempts_set_updated_at on public.attempts;
create trigger attempts_set_updated_at
  before update on public.attempts
  for each row execute function public.set_updated_at();

drop trigger if exists question_stats_set_updated_at on public.question_stats;
create trigger question_stats_set_updated_at
  before update on public.question_stats
  for each row execute function public.set_updated_at();

-- RLS ---------------------------------------------------------------------------------
-- Chỉ đọc: chủ sở hữu hoặc admin (D-20). Không có policy insert / update / delete.

alter table public.attempts enable row level security;
alter table public.question_stats enable row level security;
alter table public.lesson_progress enable row level security;

drop policy if exists attempts_select on public.attempts;
create policy attempts_select on public.attempts
  for select to authenticated
  using (user_id = (select auth.uid()) or (select public.is_admin()));

drop policy if exists question_stats_select on public.question_stats;
create policy question_stats_select on public.question_stats
  for select to authenticated
  using (user_id = (select auth.uid()) or (select public.is_admin()));

drop policy if exists lesson_progress_select on public.lesson_progress;
create policy lesson_progress_select on public.lesson_progress
  for select to authenticated
  using (user_id = (select auth.uid()) or (select public.is_admin()));

revoke all on table public.attempts from public, anon, authenticated;
grant select on table public.attempts to authenticated;
revoke all on table public.question_stats from public, anon, authenticated;
grant select on table public.question_stats to authenticated;
revoke all on table public.lesson_progress from public, anon, authenticated;
grant select on table public.lesson_progress to authenticated;

-- Hàm phụ (chỉ hàm security definer khác gọi) -------------------------------------------

-- Người gọi phải là tài khoản thật (không phải khách, phiên ẩn danh, tài khoản bị khoá).
create or replace function public.progress_require_account()
returns uuid
language plpgsql
volatile
security definer
set search_path = ''
as $$
begin
  if not public.is_account() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  return auth.uid();
end;
$$;

-- Giống normalizeForSearch (src/lib/text.ts): bỏ dấu (gồm đ), gộp khoảng trắng, chữ thường.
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
    '\s+', ' ', 'g')));
$$;

-- Giống grade() (src/features/quiz/engine/grade.ts): null = bỏ trống, true = đúng, false = sai.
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
     or (v_kind = 'string' and (p_choice #>> '{}') !~ '\S')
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

-- Giống scorePercent (src/features/quiz/engine/summary.ts): làm tròn, nhưng 100 chỉ khi đúng hết
-- và 0 chỉ khi không đúng câu nào (199/200 là 99%, không phải 100%).
create or replace function public.progress_score_pct(p_correct int, p_total int)
returns int
language sql
immutable
set search_path = ''
as $$
  select case
    when p_total is null or p_correct is null or p_total <= 0 or p_correct <= 0 then 0
    when p_correct >= p_total then 100
    else least(99, greatest(1, round(100.0 * p_correct / p_total)::int))
  end;
$$;

-- Id câu sai còn lại của một người trong một quiz, theo thứ tự hiển thị của quiz.
create or replace function public.progress_wrong_ids(p_user_id uuid, p_quiz_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(s.question_id order by sec.sort_order, sec.key, x.sort_order, x.number),
                  '[]'::jsonb)
  from public.question_stats s
  join public.questions x on x.id = s.question_id
  join public.quiz_sections sec on sec.id = x.section_id
  where s.user_id = p_user_id and s.quiz_id = p_quiz_id and s.wrong > 0 and s.last_ok = false;
$$;

-- Tổng quan tiến độ của một người (thân chung của my_progress / user_progress). Chỉ liệt kê mục
-- mà NGƯỜI GỌI đang xem được (admin thấy hết).
create or replace function public.progress_overview(p_user_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  with qa as (
    select a.quiz_id,
           count(*) filter (where a.finished_at is not null)::int as attempts,
           max(public.progress_score_pct(a.correct, a.total))
             filter (where a.finished_at is not null) as best,
           max(a.finished_at) as last_finished,
           max(a.updated_at) as last_upd
    from public.attempts a
    where a.user_id = p_user_id
    group by a.quiz_id
  ),
  ql as (
    select distinct on (a.quiz_id) a.quiz_id, public.progress_score_pct(a.correct, a.total) as pct
    from public.attempts a
    where a.user_id = p_user_id and a.finished_at is not null
    order by a.quiz_id, a.finished_at desc, a.created_at desc
  ),
  qs as (
    select s.quiz_id,
           count(*) filter (where s.wrong > 0 and s.last_ok = false)::int as wrong_remaining,
           count(*) filter (where s.flagged)::int as flagged,
           max(s.updated_at) as last_upd
    from public.question_stats s
    where s.user_id = p_user_id
    group by s.quiz_id
  ),
  quiz_rows as (
    select i.id as item_id, i.slug as item_slug, i.title, sp.id as space_id,
           sp.slug as space_slug, sp.title as space_title, q.question_count,
           coalesce(qa.attempts, 0) as attempts, ql.pct as last_pct, qa.best,
           qa.last_finished, greatest(qa.last_upd, qs.last_upd) as last_activity,
           coalesce(qs.wrong_remaining, 0) as wrong_remaining, coalesce(qs.flagged, 0) as flagged
    from (select qa.quiz_id from qa union select qs.quiz_id from qs) as ids
    join public.items i on i.id = ids.quiz_id
    join public.spaces sp on sp.id = i.space_id
    join public.quizzes q on q.item_id = i.id
    left join qa on qa.quiz_id = ids.quiz_id
    left join ql on ql.quiz_id = ids.quiz_id
    left join qs on qs.quiz_id = ids.quiz_id
    where i.deleted_at is null and sp.deleted_at is null and public.can_view_item(i.id)
    order by last_activity desc
    limit 500
  ),
  lesson_rows as (
    select i.id as item_id, i.slug as item_slug, i.title, sp.id as space_id,
           sp.slug as space_slug, sp.title as space_title, lp.position, lp.completed_at,
           lp.updated_at
    from public.lesson_progress lp
    join public.items i on i.id = lp.item_id
    join public.spaces sp on sp.id = i.space_id
    where lp.user_id = p_user_id
      and i.deleted_at is null and sp.deleted_at is null and public.can_view_item(i.id)
    order by lp.updated_at desc
    limit 500
  )
  select jsonb_build_object(
    'user_id', p_user_id,
    'quizzes', coalesce((
      select jsonb_agg(jsonb_build_object(
               'item_id', r.item_id, 'item_slug', r.item_slug, 'title', r.title,
               'space_id', r.space_id, 'space_slug', r.space_slug, 'space_title', r.space_title,
               'question_count', r.question_count, 'attempts', r.attempts,
               'last_score_pct', r.last_pct, 'best_score_pct', r.best,
               'last_finished_at', r.last_finished, 'last_activity_at', r.last_activity,
               'wrong_remaining', r.wrong_remaining, 'flagged', r.flagged)
             order by r.last_activity desc)
      from quiz_rows r), '[]'::jsonb),
    'lessons', coalesce((
      select jsonb_agg(jsonb_build_object(
               'item_id', r.item_id, 'item_slug', r.item_slug, 'title', r.title,
               'space_id', r.space_id, 'space_slug', r.space_slug, 'space_title', r.space_title,
               'position', r.position, 'completed_at', r.completed_at, 'updated_at', r.updated_at)
             order by r.updated_at desc)
      from lesson_rows r), '[]'::jsonb));
$$;

-- RPC: lượt làm bài ---------------------------------------------------------------------

-- Ghi một lượt (hoặc một phần của lượt). Payload: { quiz_id, client_id, mode, final?, config,
-- answers: [{ q, c, f? }], duration_s?, started_at? }. Trường khác (điểm, ok…) bị bỏ qua:
-- server tự chấm từ questions.answer. Câu không thuộc quiz (đã xoá, quiz khác) bị bỏ qua. Mỗi
-- câu chỉ ghi một lần mỗi lượt (lần đầu thắng), gửi lại không tính hai lần. final = false dùng
-- cho luyện tập (ghi từng câu) và để chia lượt lớn thành nhiều phần (≤ 500 câu / lần), cả hai
-- chế độ. Lượt mới: tối đa 30 lượt / phút (rate_limited), giữ tối đa 20 lượt dở mỗi người.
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

  -- Thống kê từng câu: chỉ câu mới ghi và không bỏ trống.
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

-- Tóm tắt tiến độ của tôi trên một quiz (màn Thiết lập).
create or replace function public.my_quiz_summary(p_quiz_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_uid uuid;
  v_last jsonb;
begin
  v_uid := public.progress_require_account();
  if p_quiz_id is null
     or not exists (select 1 from public.quizzes q where q.item_id = p_quiz_id)
     or not public.can_view_item(p_quiz_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;

  select jsonb_build_object(
           'attempt_id', a.id, 'mode', a.mode, 'correct', a.correct, 'wrong', a.wrong,
           'blank', a.blank, 'total', a.total,
           'score_pct', public.progress_score_pct(a.correct, a.total),
           'finished_at', a.finished_at)
  into v_last
  from public.attempts a
  where a.user_id = v_uid and a.quiz_id = p_quiz_id and a.finished_at is not null
  order by a.finished_at desc, a.created_at desc
  limit 1;

  return jsonb_build_object(
    'quiz_id', p_quiz_id,
    'attempts', (select count(*)::int from public.attempts a
                 where a.user_id = v_uid and a.quiz_id = p_quiz_id and a.finished_at is not null),
    'best_score_pct', (select max(public.progress_score_pct(a.correct, a.total))
                       from public.attempts a
                       where a.user_id = v_uid and a.quiz_id = p_quiz_id
                         and a.finished_at is not null),
    'last', v_last,
    'seen_count', (select count(*)::int from public.question_stats s
                   where s.user_id = v_uid and s.quiz_id = p_quiz_id and s.seen > 0),
    'wrong_ids', public.progress_wrong_ids(v_uid, p_quiz_id),
    'flagged_ids', coalesce((
      select jsonb_agg(s.question_id order by sec.sort_order, sec.key, x.sort_order, x.number)
      from public.question_stats s
      join public.questions x on x.id = s.question_id
      join public.quiz_sections sec on sec.id = x.section_id
      where s.user_id = v_uid and s.quiz_id = p_quiz_id and s.flagged), '[]'::jsonb));
end;
$$;

create or replace function public.my_wrong_questions(p_quiz_id uuid)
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
  if p_quiz_id is null
     or not exists (select 1 from public.quizzes q where q.item_id = p_quiz_id)
     or not public.can_view_item(p_quiz_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  return public.progress_wrong_ids(v_uid, p_quiz_id);
end;
$$;

-- p_flagged null = đảo, true / false = đặt (idempotent khi đồng bộ). Trả giá trị mới.
create or replace function public.toggle_flag(p_question_id uuid, p_flagged boolean default null)
returns boolean
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_uid uuid;
  v_quiz uuid;
  v_flagged boolean;
begin
  v_uid := public.progress_require_account();
  select x.quiz_id into v_quiz from public.questions x where x.id = p_question_id;
  if v_quiz is null or not public.can_view_item(v_quiz) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  insert into public.question_stats as qs (user_id, question_id, quiz_id, flagged)
  values (v_uid, p_question_id, v_quiz, coalesce(p_flagged, true))
  on conflict (user_id, question_id) do update
  set flagged = coalesce(p_flagged, not qs.flagged)
  returning qs.flagged into v_flagged;
  return v_flagged;
end;
$$;

-- Xoá danh sách câu sai (một quiz hoặc tất cả): giữ bộ đếm cho thống kê của admin.
create or replace function public.reset_my_wrong(p_quiz_id uuid default null)
returns int
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_uid uuid;
  v_n int;
begin
  v_uid := public.progress_require_account();
  update public.question_stats s
  set last_ok = null
  where s.user_id = v_uid and s.last_ok = false
    and (p_quiz_id is null or s.quiz_id = p_quiz_id);
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

-- Xoá tiến độ của tôi: một mục (quiz hoặc bài học) hoặc tất cả (null).
create or replace function public.delete_my_progress(p_item_id uuid default null)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_uid uuid;
  v_attempts int;
  v_stats int;
  v_lessons int;
begin
  v_uid := public.progress_require_account();
  delete from public.attempts a
  where a.user_id = v_uid and (p_item_id is null or a.quiz_id = p_item_id);
  get diagnostics v_attempts = row_count;
  delete from public.question_stats s
  where s.user_id = v_uid and (p_item_id is null or s.quiz_id = p_item_id);
  get diagnostics v_stats = row_count;
  delete from public.lesson_progress lp
  where lp.user_id = v_uid and (p_item_id is null or lp.item_id = p_item_id);
  get diagnostics v_lessons = row_count;
  return jsonb_build_object('attempts', v_attempts, 'question_stats', v_stats,
                            'lesson_progress', v_lessons);
end;
$$;

-- Gộp dữ liệu khách (localStorage) khi đăng nhập. Payload { quizzes: [{ quiz_id, wrong: [uuid],
-- flagged?: [uuid] }] }. Quiz không xem được / câu không thuộc quiz: bỏ qua và đếm. Trả kèm
-- imported_quiz_ids (quiz đã nhận).
create or replace function public.import_guest_progress(p_payload jsonb)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  c_uuid constant text := '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$';
  v_uid uuid;
  v_quizzes jsonb;
  v_elem jsonb;
  v_quiz uuid;
  v_wrong uuid[];
  v_flagged uuid[];
  v_wrong_ok uuid[];
  v_flagged_ok uuid[];
  v_n int;
  v_wrong_added int := 0;
  v_flagged_added int := 0;
  v_skipped_quizzes int := 0;
  v_skipped_ids int := 0;
  v_imported uuid[] := '{}';
begin
  v_uid := public.progress_require_account();

  if octet_length(p_payload::text) > 1000000 then
    raise exception 'too_large' using errcode = 'P0001', detail = 'payload';
  end if;
  if jsonb_typeof(p_payload) is distinct from 'object' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'payload';
  end if;
  v_quizzes := p_payload -> 'quizzes';
  if jsonb_typeof(v_quizzes) is distinct from 'array' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'quizzes';
  end if;
  if jsonb_array_length(v_quizzes) > 200 then
    raise exception 'too_large' using errcode = 'P0001', detail = 'quizzes';
  end if;
  if exists (
    select 1 from jsonb_array_elements(v_quizzes) as a(e)
    where case
      when jsonb_typeof(a.e) <> 'object' then true
      when jsonb_typeof(a.e -> 'quiz_id') is distinct from 'string' then true
      when (a.e ->> 'quiz_id') !~ c_uuid then true
      when jsonb_typeof(a.e -> 'wrong') is distinct from 'array' then true
      when coalesce(jsonb_typeof(a.e -> 'flagged'), 'null') not in ('null', 'array') then true
      else false
    end
  ) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'quizzes';
  end if;
  if (select coalesce(sum(jsonb_array_length(a.e -> 'wrong')
                          + case when jsonb_typeof(a.e -> 'flagged') = 'array'
                                 then jsonb_array_length(a.e -> 'flagged') else 0 end), 0)
      from jsonb_array_elements(v_quizzes) as a(e)) > 10000 then
    raise exception 'too_large' using errcode = 'P0001', detail = 'ids';
  end if;
  if exists (
    select 1
    from jsonb_array_elements(v_quizzes) as a(e)
    cross join lateral jsonb_array_elements(
      a.e -> 'wrong'
      || case when jsonb_typeof(a.e -> 'flagged') = 'array' then a.e -> 'flagged'
              else '[]'::jsonb end) as i(v)
    where jsonb_typeof(i.v) <> 'string' or (i.v #>> '{}') !~ c_uuid
  ) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'ids';
  end if;

  for v_elem in select a.e from jsonb_array_elements(v_quizzes) as a(e) loop
    v_quiz := (v_elem ->> 'quiz_id')::uuid;
    if not exists (select 1 from public.quizzes q where q.item_id = v_quiz)
       or not public.can_view_item(v_quiz) then
      v_skipped_quizzes := v_skipped_quizzes + 1;
      continue;
    end if;
    if not (v_quiz = any (v_imported)) then
      v_imported := v_imported || v_quiz;
    end if;
    v_wrong := array(select distinct (i.v #>> '{}')::uuid
                     from jsonb_array_elements(v_elem -> 'wrong') as i(v));
    v_flagged := array(select distinct (i.v #>> '{}')::uuid
                       from jsonb_array_elements(coalesce(nullif(v_elem -> 'flagged', 'null'::jsonb),
                                                          '[]'::jsonb)) as i(v));
    v_wrong_ok := array(select x.id from public.questions x
                        where x.quiz_id = v_quiz and x.id = any (v_wrong));
    v_flagged_ok := array(select x.id from public.questions x
                          where x.quiz_id = v_quiz and x.id = any (v_flagged));
    v_skipped_ids := v_skipped_ids + (
      select count(*)::int from (select unnest(v_wrong) union select unnest(v_flagged)) as u(id)
      where not (u.id = any (v_wrong_ok)) and not (u.id = any (v_flagged_ok)));

    -- Câu sai: người dùng đã xác nhận, đánh dấu là "sai còn lại" kể cả khi server ghi đúng.
    select count(*)::int into v_n
    from unnest(v_wrong_ok) as u(id)
    where not exists (select 1 from public.question_stats s
                      where s.user_id = v_uid and s.question_id = u.id
                        and s.wrong > 0 and s.last_ok = false);
    v_wrong_added := v_wrong_added + v_n;
    insert into public.question_stats as qs
      (user_id, question_id, quiz_id, seen, wrong, last_ok, last_wrong_at, last_answered_at)
    select v_uid, u.id, v_quiz, 1, 1, false, now(), now()
    from unnest(v_wrong_ok) as u(id)
    on conflict (user_id, question_id) do update
    set seen = greatest(qs.seen, 1),
        wrong = greatest(qs.wrong, 1),
        last_ok = false,
        last_wrong_at = now(),
        last_answered_at = coalesce(qs.last_answered_at, now());

    select count(*)::int into v_n
    from unnest(v_flagged_ok) as u(id)
    where not exists (select 1 from public.question_stats s
                      where s.user_id = v_uid and s.question_id = u.id and s.flagged);
    v_flagged_added := v_flagged_added + v_n;
    insert into public.question_stats as qs (user_id, question_id, quiz_id, flagged)
    select v_uid, u.id, v_quiz, true
    from unnest(v_flagged_ok) as u(id)
    on conflict (user_id, question_id) do update set flagged = true;
  end loop;

  -- imported_quiz_ids: quiz đã nhận (client chỉ xoá câu sai của khách thuộc các quiz này; quiz bị
  -- bỏ qua vì tài khoản chưa xem được thì giữ lại trên trình duyệt).
  return jsonb_build_object('wrong_added', v_wrong_added, 'flagged_added', v_flagged_added,
                            'skipped_quizzes', v_skipped_quizzes, 'skipped_ids', v_skipped_ids,
                            'imported_quiz_ids', to_jsonb(v_imported));
end;
$$;

-- RPC: vị trí đọc bài học ---------------------------------------------------------------

-- p_position null = giữ vị trí cũ. p_completed: true = đánh dấu đã đọc xong (giữ thời điểm đầu
-- tiên), false = bỏ đánh dấu, null = không đổi. Client tự giãn (≤ 1 lần / 10 giây).
create or replace function public.save_lesson_progress(
  p_item_id uuid,
  p_position jsonb,
  p_completed boolean default null
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_uid uuid;
  v_pos jsonb := p_position;
  v_row public.lesson_progress;
begin
  v_uid := public.progress_require_account();

  if v_pos is not null and jsonb_typeof(v_pos) = 'null' then
    v_pos := null;
  end if;
  if v_pos is not null then
    if jsonb_typeof(v_pos) <> 'object' or octet_length(v_pos::text) > 1024 then
      raise exception 'invalid_input' using errcode = '22023', detail = 'position';
    end if;
    if exists (select 1 from jsonb_object_keys(v_pos) as k(k)
               where k.k not in ('heading', 'ratio', 'page')) then
      raise exception 'invalid_input' using errcode = '22023', detail = 'position';
    end if;
    if v_pos ? 'heading' then
      if jsonb_typeof(v_pos -> 'heading') <> 'string'
         or char_length(v_pos ->> 'heading') not between 1 and 200 then
        raise exception 'invalid_input' using errcode = '22023', detail = 'position';
      end if;
    end if;
    if v_pos ? 'ratio' then
      if jsonb_typeof(v_pos -> 'ratio') <> 'number' then
        raise exception 'invalid_input' using errcode = '22023', detail = 'position';
      end if;
      if (v_pos ->> 'ratio')::numeric not between 0 and 1 then
        raise exception 'invalid_input' using errcode = '22023', detail = 'position';
      end if;
    end if;
    if v_pos ? 'page' then
      if jsonb_typeof(v_pos -> 'page') <> 'number' or (v_pos ->> 'page') !~ '^[0-9]{1,6}$' then
        raise exception 'invalid_input' using errcode = '22023', detail = 'position';
      end if;
      if (v_pos ->> 'page')::int not between 1 and 100000 then
        raise exception 'invalid_input' using errcode = '22023', detail = 'position';
      end if;
    end if;
  end if;

  if not exists (select 1 from public.items i where i.id = p_item_id and i.type = 'lesson')
     or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;

  insert into public.lesson_progress as lp (user_id, item_id, position, completed_at, updated_at)
  values (v_uid, p_item_id, coalesce(v_pos, '{}'::jsonb),
          case when p_completed then now() end, now())
  on conflict (user_id, item_id) do update
  set position = coalesce(v_pos, lp.position),
      completed_at = case p_completed when true then coalesce(lp.completed_at, now())
                                      when false then null
                                      else lp.completed_at end,
      updated_at = now()
  returning lp.* into v_row;

  return jsonb_build_object('item_id', v_row.item_id, 'position', v_row.position,
                            'completed_at', v_row.completed_at, 'updated_at', v_row.updated_at);
end;
$$;

-- Vị trí đọc của tôi; JSON null khi chưa có.
create or replace function public.my_lesson_progress(p_item_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_uid uuid;
  v_result jsonb;
begin
  v_uid := public.progress_require_account();
  if p_item_id is null
     or not exists (select 1 from public.items i where i.id = p_item_id)
     or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  select jsonb_build_object('item_id', lp.item_id, 'position', lp.position,
                            'completed_at', lp.completed_at, 'updated_at', lp.updated_at)
  into v_result
  from public.lesson_progress lp
  where lp.user_id = v_uid and lp.item_id = p_item_id;
  return coalesce(v_result, 'null'::jsonb);
end;
$$;

-- RPC: tổng quan ------------------------------------------------------------------------

create or replace function public.my_progress()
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
  return public.progress_overview(v_uid);
end;
$$;

-- Tiến độ của một người: chính mình hoặc admin (D-20).
create or replace function public.user_progress(p_user_id uuid)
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
  if p_user_id is null then
    raise exception 'invalid_input' using errcode = '22023', detail = 'user_id';
  end if;
  -- Kiểm quyền trước khi tra profile: người không phải admin không dò được id nào tồn tại.
  if p_user_id <> v_uid and not public.is_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not exists (select 1 from public.profiles p where p.id = p_user_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  return public.progress_overview(p_user_id);
end;
$$;

-- Tiến độ của tôi trên từng mục của một không gian (trang không gian).
create or replace function public.my_space_progress(p_space_id uuid)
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
  if p_space_id is null
     or not exists (select 1 from public.spaces s where s.id = p_space_id)
     or not public.can_view_space(p_space_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;

  return jsonb_build_object('items', coalesce((
    select jsonb_agg(r.obj order by r.sort_order, r.created_at)
    from (
      select i.sort_order, i.created_at, jsonb_build_object(
               'item_id', i.id, 'type', 'quiz',
               'attempts', (select count(*)::int from public.attempts a
                            where a.user_id = v_uid and a.quiz_id = i.id
                              and a.finished_at is not null),
               'last_score_pct', (select public.progress_score_pct(a.correct, a.total)
                                  from public.attempts a
                                  where a.user_id = v_uid and a.quiz_id = i.id
                                    and a.finished_at is not null
                                  order by a.finished_at desc, a.created_at desc limit 1),
               'best_score_pct', (select max(public.progress_score_pct(a.correct, a.total))
                                  from public.attempts a
                                  where a.user_id = v_uid and a.quiz_id = i.id
                                    and a.finished_at is not null),
               'wrong_remaining', (select count(*)::int from public.question_stats s
                                   where s.user_id = v_uid and s.quiz_id = i.id
                                     and s.wrong > 0 and s.last_ok = false),
               'seen_count', (select count(*)::int from public.question_stats s
                              where s.user_id = v_uid and s.quiz_id = i.id and s.seen > 0),
               'question_count', q.question_count) as obj
      from public.items i
      join public.quizzes q on q.item_id = i.id
      where i.space_id = p_space_id and i.deleted_at is null and public.can_view_item(i.id)
        and (exists (select 1 from public.attempts a where a.user_id = v_uid and a.quiz_id = i.id)
             or exists (select 1 from public.question_stats s
                        where s.user_id = v_uid and s.quiz_id = i.id))
      union all
      select i.sort_order, i.created_at, jsonb_build_object(
               'item_id', i.id, 'type', 'lesson',
               'ratio', case when jsonb_typeof(lp.position -> 'ratio') = 'number'
                             then lp.position -> 'ratio' else 'null'::jsonb end,
               'completed_at', lp.completed_at)
      from public.items i
      join public.lesson_progress lp on lp.item_id = i.id and lp.user_id = v_uid
      where i.space_id = p_space_id and i.type = 'lesson' and i.deleted_at is null
        and public.can_view_item(i.id)
    ) as r), '[]'::jsonb));
end;
$$;

-- Thống kê một quiz cho người sửa được (P5-10). Danh sách từng người ("Ai đã làm", kèm email)
-- chỉ admin nhận (D-20).
create or replace function public.quiz_stats(p_quiz_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_takers jsonb := '[]'::jsonb;
begin
  perform public.progress_require_account();
  if p_quiz_id is null
     or not exists (select 1 from public.quizzes q where q.item_id = p_quiz_id)
     or not public.can_view_item(p_quiz_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_item(p_quiz_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  if public.is_admin() then
    with ua as (
      select a.user_id,
             count(*) filter (where a.finished_at is not null)::int as attempts,
             max(public.progress_score_pct(a.correct, a.total))
               filter (where a.finished_at is not null) as best,
             max(a.finished_at) as last_finished,
             max(a.updated_at) as last_upd
      from public.attempts a where a.quiz_id = p_quiz_id group by a.user_id
    ),
    ul as (
      select distinct on (a.user_id) a.user_id,
             public.progress_score_pct(a.correct, a.total) as pct
      from public.attempts a
      where a.quiz_id = p_quiz_id and a.finished_at is not null
      order by a.user_id, a.finished_at desc, a.created_at desc
    ),
    us as (
      select s.user_id,
             count(*) filter (where s.wrong > 0 and s.last_ok = false)::int as wrong_remaining,
             max(s.updated_at) as last_upd,
             bool_or(s.seen > 0) as any_seen
      from public.question_stats s where s.quiz_id = p_quiz_id group by s.user_id
    ),
    t as (
      select p.id as user_id, p.display_name, p.email, coalesce(ua.attempts, 0) as attempts,
             ul.pct as last_pct, ua.best, ua.last_finished,
             greatest(ua.last_upd, us.last_upd) as last_activity,
             coalesce(us.wrong_remaining, 0) as wrong_remaining
      from public.profiles p
      left join ua on ua.user_id = p.id
      left join ul on ul.user_id = p.id
      left join us on us.user_id = p.id
      where ua.user_id is not null or coalesce(us.any_seen, false)
      order by last_activity desc
      limit 500
    )
    select coalesce(jsonb_agg(jsonb_build_object(
             'user_id', t.user_id, 'display_name', t.display_name, 'email', t.email,
             'attempts', t.attempts, 'last_score_pct', t.last_pct, 'best_score_pct', t.best,
             'last_finished_at', t.last_finished, 'last_activity_at', t.last_activity,
             'wrong_remaining', t.wrong_remaining)
           order by t.last_activity desc), '[]'::jsonb)
    into v_takers
    from t;
  end if;

  return jsonb_build_object(
    'quiz_id', p_quiz_id,
    'attempts', (select count(*)::int from public.attempts a
                 where a.quiz_id = p_quiz_id and a.finished_at is not null),
    'users', (select count(distinct a.user_id)::int from public.attempts a
              where a.quiz_id = p_quiz_id and a.finished_at is not null),
    'avg_score_pct', (select round(avg(public.progress_score_pct(a.correct, a.total)))::int
                      from public.attempts a
                      where a.quiz_id = p_quiz_id and a.finished_at is not null),
    'top_wrong', coalesce((
      select jsonb_agg(jsonb_build_object(
               'question_id', w.question_id, 'section_id', w.section_id, 'number', w.number,
               'stem_md', w.stem_md, 'wrong', w.wrong, 'seen', w.seen,
               'users_wrong_remaining', w.users_wrong_remaining)
             order by w.wrong desc, w.seen desc, w.number)
      from (
        select s.question_id, x.section_id, x.number, left(x.stem_md, 200) as stem_md,
               sum(s.wrong)::int as wrong, sum(s.seen)::int as seen,
               count(*) filter (where s.wrong > 0 and s.last_ok = false)::int
                 as users_wrong_remaining
        from public.question_stats s
        join public.questions x on x.id = s.question_id
        where s.quiz_id = p_quiz_id
        group by s.question_id, x.section_id, x.number, x.stem_md
        having sum(s.wrong) > 0
        order by sum(s.wrong) desc, sum(s.seen) desc, x.number
        limit 20
      ) as w), '[]'::jsonb),
    'takers', v_takers);
end;
$$;

-- Dọn định kỳ ---------------------------------------------------------------------------

-- Lượt dở (luyện tập không nộp, phần đầu của lượt chia nhỏ bị bỏ) không đụng tới quá 30 ngày.
-- question_stats giữ nguyên (câu sai còn lại không mất).
create or replace function public.cleanup_progress_data()
returns void
language sql
volatile
security definer
set search_path = ''
as $$
  delete from public.attempts
  where finished_at is null and updated_at < now() - interval '30 days';
$$;

-- Quyền hàm ---------------------------------------------------------------------------

revoke all on function public.cleanup_progress_data() from public, anon, authenticated;
revoke all on function public.progress_require_account() from public, anon, authenticated;
revoke all on function public.progress_normalize_text(text) from public, anon, authenticated;
revoke all on function public.progress_grade(text, jsonb, jsonb) from public, anon, authenticated;
revoke all on function public.progress_score_pct(int, int) from public, anon, authenticated;
revoke all on function public.progress_wrong_ids(uuid, uuid) from public, anon, authenticated;
revoke all on function public.progress_overview(uuid) from public, anon, authenticated;
revoke all on function public.submit_attempt(jsonb) from public, anon, authenticated;
revoke all on function public.my_quiz_summary(uuid) from public, anon, authenticated;
revoke all on function public.my_wrong_questions(uuid) from public, anon, authenticated;
revoke all on function public.toggle_flag(uuid, boolean) from public, anon, authenticated;
revoke all on function public.reset_my_wrong(uuid) from public, anon, authenticated;
revoke all on function public.delete_my_progress(uuid) from public, anon, authenticated;
revoke all on function public.import_guest_progress(jsonb) from public, anon, authenticated;
revoke all on function public.save_lesson_progress(uuid, jsonb, boolean) from public, anon, authenticated;
revoke all on function public.my_lesson_progress(uuid) from public, anon, authenticated;
revoke all on function public.my_progress() from public, anon, authenticated;
revoke all on function public.user_progress(uuid) from public, anon, authenticated;
revoke all on function public.my_space_progress(uuid) from public, anon, authenticated;
revoke all on function public.quiz_stats(uuid) from public, anon, authenticated;

grant execute on function public.submit_attempt(jsonb) to authenticated;
grant execute on function public.my_quiz_summary(uuid) to authenticated;
grant execute on function public.my_wrong_questions(uuid) to authenticated;
grant execute on function public.toggle_flag(uuid, boolean) to authenticated;
grant execute on function public.reset_my_wrong(uuid) to authenticated;
grant execute on function public.delete_my_progress(uuid) to authenticated;
grant execute on function public.import_guest_progress(jsonb) to authenticated;
grant execute on function public.save_lesson_progress(uuid, jsonb, boolean) to authenticated;
grant execute on function public.my_lesson_progress(uuid) to authenticated;
grant execute on function public.my_progress() to authenticated;
grant execute on function public.user_progress(uuid) to authenticated;
grant execute on function public.my_space_progress(uuid) to authenticated;
grant execute on function public.quiz_stats(uuid) to authenticated;

-- Job định kỳ: Chủ nhật 03:50 UTC (sau studyvault-cleanup-access). Cùng tên thì ghi đè, chạy lại an toàn.
select cron.schedule('studyvault-cleanup-progress', '50 3 * * 0',
                     'select public.cleanup_progress_data()');

-- Ghi sổ ------------------------------------------------------------------------------

insert into public.app_migrations (id) values ('010_progress') on conflict (id) do nothing;

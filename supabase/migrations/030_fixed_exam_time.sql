-- 030_fixed_exam_time.sql · Cố định thời gian thi, server giữ giờ và tự nộp (D-68)
--
-- Làm gì:     1. quiz_settings_clean nhận thêm khoá `timeLocked` (boolean, thiếu = tắt). Bật và có
--                defaultTimeMin = quiz cố định thời gian: mọi bài thi mở từ lúc đó dùng đúng số phút
--                ấy, bỏ qua time_limit_s trình duyệt gửi. Phiên đang mở giữ giờ lúc bắt đầu.
--             2. Phiên của quiz đó mang cờ exam_sessions.time_fixed ("phiên strict"; `strict` là từ
--                khoá PL/pgSQL, không làm tên cột được): không tạo muộn được (forbidden, detail
--                online_start_required) và chỉ mở cho trang gửi `strict: true`; được lưu nháp nhiều lần (strict_saves); quá hạn +
--                strict_grace_s (chờ mạng) thì chỉ chấm câu đã lưu.
--             3. Job `studyvault-finalize-exams` mỗi phút nộp thay các phiên strict đã quá hạn (người
--                học đóng trang / mất mạng), cờ auto_submitted.
--             4. RPC exam_state(phiên, bí mật): giờ còn lại theo đồng hồ server, để trang mở lại /
--                có mạng lại chỉnh đồng hồ.
--             Phần chấm của submit_exam tách thành exam_finalize (nội dung như 023) để job dùng chung.
-- Chạy trước: 028_open_bank (quiz_settings_clean), 023_exam_grading (các hàm thi).
-- Chạy lại:   an toàn (add column if not exists, create or replace, cron.schedule ghi đè cùng tên).
-- Tương thích ngược (D-19): chữ ký RPC giữ nguyên, kết quả chỉ thêm khoá. Quiz không bật timeLocked
--             chạy như cũ (nộp trễ vẫn chấm đủ, cờ late; làm offline vẫn được).
--
-- Đặc tả: docs/project/baseline/12-decisions.md D-68; 04-access-control.md §10.4.

alter table public.exam_sessions add column if not exists time_fixed boolean not null default false;
alter table public.exam_sessions
  add column if not exists auto_submitted boolean not null default false;

create index if not exists exam_sessions_strict_due_idx on public.exam_sessions (deadline_at)
  where time_fixed and submitted_at is null;

-- Cài đặt ------------------------------------------------------------------------------------------

-- Thân của 028 + khoá timeLocked.
create or replace function public.quiz_settings_clean(p_settings jsonb)
returns jsonb
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_key text;
  v_value jsonb;
begin
  if jsonb_typeof(p_settings) is distinct from 'object' then
    raise exception 'invalid_settings' using errcode = 'P0001', detail = 'not_object';
  end if;
  for v_key, v_value in select e.key, e.value from jsonb_each(p_settings) as e loop
    if v_key = 'modes' then
      if jsonb_typeof(v_value) <> 'array' then
        raise exception 'invalid_settings' using errcode = 'P0001', detail = v_key;
      end if;
      if jsonb_array_length(v_value) = 0
         or exists (select 1 from jsonb_array_elements(v_value) as m(e)
                    where m.e not in ('"practice"'::jsonb, '"exam"'::jsonb))
         or jsonb_array_length(v_value)
              <> (select count(distinct m.e) from jsonb_array_elements(v_value) as m(e)) then
        raise exception 'invalid_settings' using errcode = 'P0001', detail = v_key;
      end if;
    elsif v_key in ('defaultTimeMin', 'defaultCount') then
      if jsonb_typeof(v_value) <> 'null' then
        if jsonb_typeof(v_value) <> 'number' or (v_value #>> '{}') !~ '^[0-9]{1,4}$' then
          raise exception 'invalid_settings' using errcode = 'P0001', detail = v_key;
        end if;
        if (v_value #>> '{}')::int
             not between 1 and (case when v_key = 'defaultTimeMin' then 600 else 2000 end) then
          raise exception 'invalid_settings' using errcode = 'P0001', detail = v_key;
        end if;
      end if;
    elsif v_key = 'examAccountsOnly' and jsonb_typeof(v_value) = 'null' then
      p_settings := p_settings - 'examAccountsOnly';
    elsif v_key in ('showExplanationInExam', 'examAccountsOnly', 'openBank', 'timeLocked') then
      if jsonb_typeof(v_value) <> 'boolean' then
        raise exception 'invalid_settings' using errcode = 'P0001', detail = v_key;
      end if;
    else
      raise exception 'invalid_settings' using errcode = 'P0001', detail = 'unknown_key:' || v_key;
    end if;
  end loop;
  return p_settings;
end;
$$;

-- Giây làm bài cố định của quiz; null = người học tự chọn (timeLocked tắt hoặc chưa đặt số phút).
create or replace function public.quiz_fixed_time_s(p_quiz_id uuid)
returns int
language sql
stable
security definer
set search_path = ''
as $$
  select case when (q.settings ->> 'timeLocked')::boolean
              then (q.settings ->> 'defaultTimeMin')::int * 60 end
  from public.quizzes q where q.item_id = p_quiz_id;
$$;

-- Thân của 023 + strict_grace_s, strict_saves.
create or replace function public.exam_limits()
returns jsonb
language sql
immutable
set search_path = ''
as $$
  select '{
    "user_min": {"window_s": 60, "limit": 30},
    "quiz_user": {"window_s": 86400, "limit": 20},
    "quiz_user_sub": {"window_s": 86400, "limit": 20},
    "guest_net_24h": {"window_s": 86400, "bucket_s": 3600, "limit": 10},
    "guest_keep_h": 12,
    "open_account": 20,
    "guest_choices_bytes": 262144,
    "saves": 20,
    "answers_per_call": 500,
    "questions": 2000,
    "max_age_days": 7,
    "late_grace_s": 120,
    "strict_grace_s": 60,
    "strict_saves": 4000,
    "embed_answers": 50
  }'::jsonb;
$$;

-- Phiên thi ----------------------------------------------------------------------------------------

-- Thân của 023 + auto_submitted.
create or replace function public.exam_result(p_session_id uuid, p_replayed boolean)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  s public.exam_sessions;
  v_reveal boolean;
  v_results jsonb;
  v_sections jsonb := '[]'::jsonb;
  v_assets jsonb := '[]'::jsonb;
begin
  select * into s from public.exam_sessions x where x.id = p_session_id;
  v_reveal := public.quiz_reveal(s.quiz_id);

  if v_reveal then
    select coalesce(jsonb_agg(jsonb_build_object(
             'q', r.e -> 'q',
             'c', coalesce(r.e -> 'c', 'null'::jsonb),
             'ok', coalesce(r.e -> 'ok', 'null'::jsonb),
             'answer', x.answer,
             'explanation_md', x.explanation_md)
           order by r.o), '[]'::jsonb)
    into v_results
    from jsonb_array_elements(s.results) with ordinality as r(e, o)
    left join public.questions x on x.id = (r.e ->> 'q')::uuid and x.quiz_id = s.quiz_id;

    select coalesce(jsonb_agg(jsonb_build_object(
             'section_id', t.section_id, 'correct', t.c, 'wrong', t.w, 'blank', t.b, 'total', t.n)
           order by t.sort_order, t.key), '[]'::jsonb)
    into v_sections
    from (
      select x.section_id, sec.sort_order, sec.key,
             count(*) filter (where r.e -> 'ok' = 'true'::jsonb)::int as c,
             count(*) filter (where r.e -> 'ok' = 'false'::jsonb)::int as w,
             count(*) filter (where coalesce(r.e -> 'ok', 'null'::jsonb) = 'null'::jsonb)::int as b,
             count(*)::int as n
      from jsonb_array_elements(s.results) as r(e)
      join public.questions x on x.id = (r.e ->> 'q')::uuid and x.quiz_id = s.quiz_id
      join public.quiz_sections sec on sec.id = x.section_id
      group by x.section_id, sec.sort_order, sec.key
    ) as t;

    v_assets := public.quiz_assets_json(s.quiz_id, public.quiz_asset_names(
      s.quiz_id, array['explanation'], public.exam_revealed_ids(s.id)));
  else
    select coalesce(jsonb_agg(jsonb_build_object(
             'q', r.e -> 'q', 'c', coalesce(r.e -> 'c', 'null'::jsonb))
           order by r.o), '[]'::jsonb)
    into v_results
    from jsonb_array_elements(s.results) with ordinality as r(e, o);
  end if;

  return jsonb_build_object(
    'session_id', s.id,
    'quiz_id', s.quiz_id,
    'attempt_id', s.attempt_id,
    'final', true,
    'replayed', p_replayed,
    'submitted_at', s.submitted_at,
    'late', s.late,
    'auto_submitted', s.auto_submitted,
    'time_unverified', s.time_unverified,
    'duration_s', s.duration_s,
    'correct', s.correct,
    'wrong', s.wrong,
    'blank', s.blank,
    'total', s.total,
    'score_pct', public.progress_score_pct(s.correct, s.total),
    'reveal', v_reveal,
    'results', v_results,
    'per_section', v_sections,
    'assets', v_assets);
end;
$$;

-- Thân của 023 + thời gian cố định.
create or replace function public.exam_create(p_payload jsonb, p_lazy boolean)
returns public.exam_sessions
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  c_uuid constant text := '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$';
  v_account boolean := public.is_account();
  v_uid uuid := case when public.is_account() then auth.uid() end;
  v_lim jsonb := public.exam_limits();
  v_quiz uuid;
  v_client uuid;
  v_hash bytea;
  v_ids uuid[];
  v_time_limit int;
  v_fixed int;
  v_config jsonb := '{}'::jsonb;
  v_started timestamptz := now();
  v_editor boolean;
  v_secret boolean;
  v_net text;
  v_row public.exam_sessions;
begin
  -- Dạng.
  if jsonb_typeof(p_payload -> 'quiz_id') is distinct from 'string'
     or (p_payload ->> 'quiz_id') !~ c_uuid then
    raise exception 'invalid_input' using errcode = '22023', detail = 'quiz_id';
  end if;
  v_quiz := (p_payload ->> 'quiz_id')::uuid;
  if v_account then
    if jsonb_typeof(p_payload -> 'client_id') is distinct from 'string'
       or (p_payload ->> 'client_id') !~ c_uuid then
      raise exception 'invalid_input' using errcode = '22023', detail = 'client_id';
    end if;
    v_client := (p_payload ->> 'client_id')::uuid;
  else
    if jsonb_typeof(p_payload -> 'secret') is distinct from 'string' then
      raise exception 'invalid_input' using errcode = '22023', detail = 'secret';
    end if;
    v_hash := public.exam_secret_hash(p_payload ->> 'secret');
    if v_hash is null then
      raise exception 'invalid_input' using errcode = '22023', detail = 'secret';
    end if;
  end if;
  if jsonb_typeof(p_payload -> 'question_ids') is distinct from 'array' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'question_ids';
  end if;
  if jsonb_array_length(p_payload -> 'question_ids') > (v_lim ->> 'questions')::int then
    raise exception 'too_large' using errcode = 'P0001', detail = 'question_ids';
  end if;
  if jsonb_array_length(p_payload -> 'question_ids') = 0
     or exists (select 1 from jsonb_array_elements(p_payload -> 'question_ids') as a(e)
                where jsonb_typeof(a.e) <> 'string' or (a.e #>> '{}') !~ c_uuid) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'question_ids';
  end if;
  v_ids := array(select (a.e #>> '{}')::uuid
                 from jsonb_array_elements(p_payload -> 'question_ids') with ordinality as a(e, o)
                 order by a.o);
  if cardinality(v_ids) <> (select count(distinct u.q) from unnest(v_ids) as u(q)) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'question_ids';
  end if;
  if coalesce(jsonb_typeof(p_payload -> 'time_limit_s'), 'null') <> 'null' then
    if jsonb_typeof(p_payload -> 'time_limit_s') <> 'number'
       or (p_payload ->> 'time_limit_s') !~ '^[0-9]{1,5}$'
       or (p_payload ->> 'time_limit_s')::int not between 60 and 36000 then
      raise exception 'invalid_input' using errcode = '22023', detail = 'time_limit_s';
    end if;
    v_time_limit := (p_payload ->> 'time_limit_s')::int;
  end if;
  if coalesce(jsonb_typeof(p_payload -> 'config'), 'null') <> 'null' then
    if jsonb_typeof(p_payload -> 'config') <> 'object' then
      raise exception 'invalid_input' using errcode = '22023', detail = 'config';
    end if;
    v_config := p_payload -> 'config';
    if octet_length(v_config::text) > 4096 then
      raise exception 'too_large' using errcode = 'P0001', detail = 'config';
    end if;
  end if;
  if p_lazy and coalesce(jsonb_typeof(p_payload -> 'started_at'), 'null') <> 'null' then
    if jsonb_typeof(p_payload -> 'started_at') <> 'string' then
      raise exception 'invalid_input' using errcode = '22023', detail = 'started_at';
    end if;
    begin
      v_started := (p_payload ->> 'started_at')::timestamptz;
    exception when others then
      raise exception 'invalid_input' using errcode = '22023', detail = 'started_at';
    end;
    if v_started is null or not isfinite(v_started) then
      raise exception 'invalid_input' using errcode = '22023', detail = 'started_at';
    end if;
    v_started := least(greatest(v_started, now() - interval '7 days'), now());
  end if;

  -- Quyền.
  if not exists (select 1 from public.quizzes q where q.item_id = v_quiz)
     or not public.can_view_item(v_quiz)
     or not public.item_live(v_quiz) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  v_editor := public.can_edit_item(v_quiz);
  if not v_editor and not public.quiz_allows(v_quiz, 'exam') then
    raise exception 'forbidden' using errcode = '42501', detail = 'mode_not_allowed:exam';
  end if;
  if not v_account and not public.quiz_guest_allowed(v_quiz) then
    raise exception 'forbidden' using errcode = '42501', detail = 'accounts_only';
  end if;

  -- Idempotent: gửi lại (mạng chập chờn, tạo muộn lúc nộp) trả phiên cũ.
  if v_account then
    select * into v_row from public.exam_sessions s
    where s.user_id = v_uid and s.client_id = v_client;
  else
    select * into v_row from public.exam_sessions s where s.secret_hash = v_hash;
  end if;
  if v_row.id is not null then
    if v_row.quiz_id <> v_quiz then
      raise exception 'invalid_input' using errcode = '22023',
        detail = case when v_account then 'client_id' else 'secret' end;
    end if;
    return v_row;
  end if;

  -- Quiz cố định thời gian (030): giờ lấy từ cài đặt quiz, bỏ qua số trình duyệt gửi. Không tạo
  -- muộn được: giờ bắt đầu phải do server ghi.
  v_fixed := public.quiz_fixed_time_s(v_quiz);
  if v_fixed is not null then
    if p_lazy then
      raise exception 'forbidden' using errcode = '42501', detail = 'online_start_required';
    end if;
    -- Trang bản cũ (tab / PWA chưa cập nhật) không gửi `strict`: nó không theo giờ server, không tự
    -- lưu, tới hạn sẽ bị chấm trắng. Từ chối bằng detail mà bản cũ đã có câu báo "Tải lại trang".
    if (p_payload -> 'strict') is distinct from 'true'::jsonb then
      raise exception 'forbidden' using errcode = '42501', detail = 'exam_server_only';
    end if;
    v_time_limit := v_fixed;
  end if;

  -- Giới hạn tạo phiên.
  v_secret := public.quiz_is_secret(v_quiz);
  if v_account then
    perform public.exam_rate_hit('user_min', public.exam_rate_key('u:' || v_uid::text, ''));
    if v_secret and not v_editor then
      perform public.exam_rate_hit('quiz_user',
                                   public.exam_rate_key('u:' || v_uid::text, v_quiz::text));
    end if;
  else
    -- Khách: một trần duy nhất, 10 phiên mỗi mạng trong 24 giờ trượt, mọi quiz (start_exam và
    -- phiên tạo muộn lúc nộp đều qua đây). Không có IP → chung thùng 'noip'.
    v_net := public.exam_client_net(public.exam_headers());
    perform public.exam_rate_hit_rolling('guest_net_24h',
                                         case when v_net is null then 'noip' else 'n:' || v_net end);
  end if;

  -- Id câu không thuộc quiz bị bỏ (giữ thứ tự).
  v_ids := array(select u.q from unnest(v_ids) with ordinality as u(q, o)
                 where exists (select 1 from public.questions x
                               where x.id = u.q and x.quiz_id = v_quiz)
                 order by u.o);
  if cardinality(v_ids) = 0 then
    raise exception 'invalid_input' using errcode = '22023', detail = 'question_ids';
  end if;

  -- Tài khoản giữ tối đa 19 phiên dở cũ + phiên sắp tạo.
  if v_account then
    delete from public.exam_sessions s
    where s.id in (select o.id from public.exam_sessions o
                   where o.user_id = v_uid and o.submitted_at is null
                   order by o.created_at desc
                   offset (v_lim ->> 'open_account')::int - 1);
  end if;

  insert into public.exam_sessions (quiz_id, user_id, secret_hash, client_id, question_ids,
                                    config, time_limit_s, started_at, deadline_at, time_unverified,
                                    time_fixed)
  values (v_quiz, v_uid, v_hash, v_client, v_ids, v_config, v_time_limit, v_started,
          v_started + make_interval(secs => v_time_limit), p_lazy, v_fixed is not null)
  on conflict do nothing
  returning * into v_row;
  if v_row.id is null then
    -- Lần gửi song song cùng khoá đã tạo trước.
    if v_account then
      select * into v_row from public.exam_sessions s
      where s.user_id = v_uid and s.client_id = v_client;
    else
      select * into v_row from public.exam_sessions s where s.secret_hash = v_hash;
    end if;
    if v_row.id is null or v_row.quiz_id <> v_quiz then
      raise exception 'invalid_input' using errcode = '22023',
        detail = case when v_account then 'client_id' else 'secret' end;
    end if;
  end if;
  return v_row;
end;
$$;

-- Thân của 023 + strict.
create or replace function public.start_exam(p_payload jsonb)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_row public.exam_sessions;
begin
  if octet_length(p_payload::text) > 1000000 then
    raise exception 'too_large' using errcode = 'P0001', detail = 'payload';
  end if;
  if jsonb_typeof(p_payload) is distinct from 'object' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'payload';
  end if;
  v_row := public.exam_create(p_payload, false);
  return jsonb_build_object(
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
end;
$$;

-- Chấm và đóng một phiên đang mở (phần cuối của submit_exam 023). Nơi gọi đã khoá dòng và kiểm quyền;
-- không đọc auth.uid() vì job cũng gọi. p_auto = server nộp thay lúc quá hạn: tính là nộp đúng hạn.
create or replace function public.exam_finalize(p_id uuid, p_choices jsonb, p_duration int,
                                                p_auto boolean)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_lim jsonb := public.exam_limits();
  s public.exam_sessions;
  v_at timestamptz := now();
  v_secret boolean;
  v_duration int;
  v_elapsed int;
  v_results jsonb;
  v_correct int;
  v_wrong int;
  v_blank int;
  v_total int;
  v_attempt uuid;
  v_attempt_client uuid;
  v_late boolean;
  v_attempt_config jsonb;
begin
  select * into s from public.exam_sessions x where x.id = p_id;
  if s.id is null or s.submitted_at is not null then
    return;
  end if;
  if p_auto then
    v_at := least(now(), s.deadline_at);
  end if;
  v_secret := public.quiz_is_secret(s.quiz_id);

  -- Chấm: mọi câu của phiên còn tồn tại, theo thứ tự phiên.
  select coalesce(jsonb_agg(jsonb_build_object(
           'q', x.id,
           'c', coalesce(p_choices -> x.id::text, 'null'::jsonb),
           'ok', public.progress_grade(x.type, x.answer, coalesce(p_choices -> x.id::text, 'null'::jsonb)))
         order by u.o), '[]'::jsonb)
  into v_results
  from unnest(s.question_ids) with ordinality as u(q, o)
  join public.questions x on x.id = u.q and x.quiz_id = s.quiz_id;

  select count(*) filter (where r.e -> 'ok' = 'true'::jsonb),
         count(*) filter (where r.e -> 'ok' = 'false'::jsonb),
         count(*) filter (where coalesce(r.e -> 'ok', 'null'::jsonb) = 'null'::jsonb),
         count(*)
  into v_correct, v_wrong, v_blank, v_total
  from jsonb_array_elements(v_results) as r(e);

  v_elapsed := least(greatest(extract(epoch from now() - s.started_at), 0), 604800)::int;
  v_duration := coalesce(p_duration, v_elapsed);
  if not s.time_unverified then
    v_duration := least(v_duration, v_elapsed);
  end if;
  -- Nộp trễ vẫn chấm (không từ chối: mất mạng lúc hết giờ không được mất bài), nhưng đánh dấu
  -- cho người soạn thấy (attempts.config + quiz_stats.exam_flags).
  v_late := not p_auto and s.deadline_at is not null
            and now() > s.deadline_at + make_interval(secs => (v_lim ->> 'late_grace_s')::int);
  if p_auto then
    v_duration := least(v_elapsed, s.time_limit_s);
  end if;
  v_attempt_config := s.config - 'late' - 'time_unverified';
  if v_late or s.time_unverified then
    v_attempt_config := v_attempt_config
      || jsonb_build_object('late', v_late, 'time_unverified', s.time_unverified);
    if octet_length(v_attempt_config::text) > 4096 then
      v_attempt_config := jsonb_build_object('late', v_late, 'time_unverified', s.time_unverified);
    end if;
  end if;

  -- Tài khoản: một lượt thi trong attempts (client_id = id phiên). Quiz kín: không lưu từng câu.
  -- Chỉ nhận lượt đã có với client_id đó khi đúng là lượt thi của quiz này; lượt khác (vd.
  -- submit_attempt của quiz khác gửi id phiên làm client_id) thì ghi lượt thi với client_id mới.
  if s.user_id is not null and v_total > 0 then
    v_attempt_client := s.id;
    if exists (select 1 from public.attempts a
               where a.user_id = s.user_id and a.client_id = s.id
                 and (a.quiz_id <> s.quiz_id or a.mode <> 'exam')) then
      v_attempt_client := pg_catalog.gen_random_uuid();
    end if;
    insert into public.attempts (user_id, quiz_id, client_id, mode, config, answers, correct, wrong,
                                 blank, total, duration_s, started_at, finished_at)
    values (s.user_id, s.quiz_id, v_attempt_client, 'exam', v_attempt_config,
            case when v_secret then '[]'::jsonb else v_results end,
            v_correct, v_wrong, v_blank, v_total, v_duration, s.started_at, v_at)
    on conflict (user_id, client_id) do nothing
    returning id into v_attempt;
    if v_attempt is null then
      select a.id into v_attempt from public.attempts a
      where a.user_id = s.user_id and a.client_id = v_attempt_client
        and a.quiz_id = s.quiz_id and a.mode = 'exam';
    end if;

    -- Thống kê từng câu như submit_attempt (D-32), không bao giờ cho quiz kín.
    if not v_secret then
      insert into public.question_stats as qs
        (user_id, question_id, quiz_id, seen, correct, wrong, last_answered_at, last_wrong_at, last_ok)
      select s.user_id, n.q, s.quiz_id, 1, n.ok::int, (not n.ok)::int, now(),
             case when not n.ok then now() end, n.ok
      from (select (r.e ->> 'q')::uuid as q, (r.e ->> 'ok')::boolean as ok
            from jsonb_array_elements(v_results) as r(e)) as n
      where n.ok is not null
      on conflict (user_id, question_id) do update
      set seen = qs.seen + 1,
          correct = qs.correct + excluded.correct,
          wrong = qs.wrong + excluded.wrong,
          last_answered_at = now(),
          last_wrong_at = coalesce(excluded.last_wrong_at, qs.last_wrong_at),
          last_ok = excluded.last_ok;
    end if;
  end if;

  update public.exam_sessions x
  set choices = '{}'::jsonb,
      submitted_at = v_at,
      auto_submitted = p_auto,
      results = v_results,
      correct = v_correct,
      wrong = v_wrong,
      blank = v_blank,
      total = v_total,
      late = v_late,
      duration_s = v_duration,
      attempt_id = v_attempt
  where x.id = s.id;
end;
$$;

-- Thân của 023, phần chấm chuyển sang exam_finalize; thêm luật quá hạn của phiên strict.
create or replace function public.submit_exam(p_payload jsonb)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  c_uuid constant text := '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$';
  v_lim jsonb := public.exam_limits();
  v_account boolean := public.is_account();
  v_uid uuid := case when public.is_account() then auth.uid() end;
  v_final boolean;
  v_answers jsonb;
  v_duration int;
  v_hash bytea;
  v_id uuid;
  s public.exam_sessions;
  v_created boolean := false;
  v_choices jsonb;
  v_secret boolean;
begin
  -- Dạng.
  if octet_length(p_payload::text) > 1000000 then
    raise exception 'too_large' using errcode = 'P0001', detail = 'payload';
  end if;
  if jsonb_typeof(p_payload) is distinct from 'object' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'payload';
  end if;
  if coalesce(jsonb_typeof(p_payload -> 'final'), 'null') = 'null' then
    v_final := true;
  elsif jsonb_typeof(p_payload -> 'final') = 'boolean' then
    v_final := (p_payload ->> 'final')::boolean;
  else
    raise exception 'invalid_input' using errcode = '22023', detail = 'final';
  end if;
  if coalesce(jsonb_typeof(p_payload -> 'answers'), 'null') = 'null' then
    v_answers := '[]'::jsonb;
  elsif jsonb_typeof(p_payload -> 'answers') = 'array' then
    v_answers := p_payload -> 'answers';
  else
    raise exception 'invalid_input' using errcode = '22023', detail = 'answers';
  end if;
  if jsonb_array_length(v_answers) > (v_lim ->> 'answers_per_call')::int then
    raise exception 'too_large' using errcode = 'P0001', detail = 'answers';
  end if;
  if exists (
    select 1 from jsonb_array_elements(v_answers) as a(e)
    where jsonb_typeof(a.e) <> 'object'
       or jsonb_typeof(a.e -> 'q') is distinct from 'string'
       or (a.e ->> 'q') !~ c_uuid
       or not public.exam_valid_choice(a.e -> 'c')
  ) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'answer';
  end if;
  if (select count(*) from jsonb_array_elements(v_answers))
     <> (select count(distinct lower(a.e ->> 'q')) from jsonb_array_elements(v_answers) as a(e)) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'duplicate_q';
  end if;
  if coalesce(jsonb_typeof(p_payload -> 'duration_s'), 'null') = 'null' then
    v_duration := null;
  elsif jsonb_typeof(p_payload -> 'duration_s') = 'number' then
    v_duration := least(greatest(round((p_payload ->> 'duration_s')::numeric), 0), 604800)::int;
  else
    raise exception 'invalid_input' using errcode = '22023', detail = 'duration_s';
  end if;
  if coalesce(jsonb_typeof(p_payload -> 'session_id'), 'null') <> 'null' then
    if jsonb_typeof(p_payload -> 'session_id') <> 'string'
       or (p_payload ->> 'session_id') !~ c_uuid then
      raise exception 'invalid_input' using errcode = '22023', detail = 'session_id';
    end if;
    v_id := (p_payload ->> 'session_id')::uuid;
  end if;

  -- Tìm phiên (khoá dòng: các lần gửi song song của cùng phiên chạy tuần tự).
  if v_id is not null then
    s := public.exam_session_for(v_id, p_payload ->> 'secret', true);
  else
    if v_account then
      if jsonb_typeof(p_payload -> 'client_id') is distinct from 'string'
         or (p_payload ->> 'client_id') !~ c_uuid then
        raise exception 'invalid_input' using errcode = '22023', detail = 'client_id';
      end if;
      select * into s from public.exam_sessions x
      where x.user_id = v_uid and x.client_id = (p_payload ->> 'client_id')::uuid
      for update;
    else
      v_hash := public.exam_secret_hash(p_payload ->> 'secret');
      if v_hash is null then
        raise exception 'invalid_input' using errcode = '22023', detail = 'secret';
      end if;
      select * into s from public.exam_sessions x where x.secret_hash = v_hash for update;
    end if;
    if s.id is null then
      s := public.exam_create(p_payload, true);
      v_created := true;
      select * into s from public.exam_sessions x where x.id = s.id for update;
    elsif not public.can_view_item(s.quiz_id) then
      raise exception 'not_found' using errcode = 'P0001';
    end if;
  end if;

  if s.submitted_at is not null then
    return public.exam_result(s.id, true);
  end if;
  -- Cố định thời gian, quá hạn (kể cả khoảng chờ mạng): chỉ chấm câu đã lưu trước hạn, bỏ câu
  -- trả lời vừa gửi. Thường job studyvault-finalize-exams đã nộp trước.
  if s.time_fixed and public.item_live(s.quiz_id)
     and now() > s.deadline_at + make_interval(secs => (v_lim ->> 'strict_grace_s')::int) then
    perform public.exam_finalize(s.id, s.choices, null, true);
    return public.exam_result(s.id, false);
  end if;
  if s.started_at < now() - make_interval(days => (v_lim ->> 'max_age_days')::int) then
    raise exception 'expired' using errcode = 'P0001';
  end if;
  if not public.item_live(s.quiz_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;

  -- Gộp lựa chọn: chỉ câu thuộc phiên (và còn trong quiz), thu gọn theo kiểu câu; lần sau ghi
  -- đè lần trước. Phiên khách có trần dung lượng.
  select s.choices || coalesce(jsonb_object_agg(x.id::text,
                                                public.exam_compact_choice(x.type, a.e -> 'c')),
                               '{}'::jsonb)
  into v_choices
  from jsonb_array_elements(v_answers) as a(e)
  join public.questions x on x.id = (a.e ->> 'q')::uuid and x.quiz_id = s.quiz_id
  where (a.e ->> 'q')::uuid = any (s.question_ids);
  if s.user_id is null
     and octet_length(v_choices::text) > (v_lim ->> 'guest_choices_bytes')::int then
    raise exception 'too_large' using errcode = 'P0001', detail = 'choices';
  end if;

  if not v_final then
    if s.saves >= (v_lim ->> case when s.time_fixed then 'strict_saves' else 'saves' end)::int then
      raise exception 'too_large' using errcode = 'P0001', detail = 'saves';
    end if;
    update public.exam_sessions x
    set choices = v_choices, saves = x.saves + 1
    where x.id = s.id;
    return jsonb_build_object(
      'session_id', s.id, 'final', false,
      'saved', (select count(*)::int from jsonb_object_keys(v_choices)),
      'saves', s.saves + 1,
      'deadline_at', s.deadline_at,
      'server_now', now());
  end if;

  -- Tài khoản: trần lượt nộp quiz kín trong một ngày UTC, đếm lúc nộp (trần lúc mở phiên không
  -- đủ: phiên mở hôm trước vẫn nộp được tới 7 ngày). Người sửa được bỏ qua như lúc mở. Khách
  -- không có trần lúc nộp: mỗi phiên khách đã tính vào guest_net_24h lúc tạo và bị xoá sau 12 giờ.
  v_secret := public.quiz_is_secret(s.quiz_id);
  if v_secret and s.user_id is not null and not public.can_edit_item(s.quiz_id) then
    perform public.exam_rate_hit('quiz_user_sub',
                                 public.exam_rate_key('u:' || s.user_id::text, s.quiz_id::text));
  end if;

  perform public.exam_finalize(s.id, v_choices, v_duration, false);
  return public.exam_result(s.id, false);
end;
$$;

-- Giờ của một phiên theo đồng hồ server (không đổi gì). volatile: PostgREST chỉ nhận POST, bí mật của
-- khách không nằm trên URL / log.
create or replace function public.exam_state(p_session_id uuid, p_secret text default null)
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
  return jsonb_build_object(
    'session_id', s.id,
    'started_at', s.started_at,
    'deadline_at', s.deadline_at,
    'time_limit_s', s.time_limit_s,
    'server_now', now(),
    'strict', s.time_fixed,
    'submitted', s.submitted_at is not null);
end;
$$;

-- Nộp thay các phiên strict quá hạn. Một phiên lỗi không chặn các phiên khác. Quiz trong thùng rác
-- thì để yên (khôi phục xong job nộp tiếp).
create or replace function public.finalize_expired_exams(p_limit int default 200)
returns int
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  r record;
  v_n int := 0;
begin
  for r in
    select x.id, x.choices from public.exam_sessions x
    where x.time_fixed and x.submitted_at is null
      and x.deadline_at < now() - make_interval(
            secs => (public.exam_limits() ->> 'strict_grace_s')::int)
      and public.item_live(x.quiz_id)
    order by x.deadline_at
    limit p_limit
    for update skip locked
  loop
    begin
      perform public.exam_finalize(r.id, r.choices, null, true);
      v_n := v_n + 1;
    exception when others then
      raise warning 'finalize_expired_exams %: %', r.id, sqlerrm;
    end;
  end loop;
  return v_n;
end;
$$;

-- Quyền hàm ----------------------------------------------------------------------------------------

revoke all on function public.quiz_fixed_time_s(uuid) from public, anon, authenticated;
revoke all on function public.exam_finalize(uuid, jsonb, int, boolean)
  from public, anon, authenticated;
revoke all on function public.finalize_expired_exams(int) from public, anon, authenticated;
revoke all on function public.exam_state(uuid, text) from public, anon, authenticated;
grant execute on function public.exam_state(uuid, text) to anon, authenticated;

select cron.schedule('studyvault-finalize-exams', '* * * * *',
                     'select public.finalize_expired_exams()');

notify pgrst, 'reload schema';

insert into public.app_migrations (id) values ('030_fixed_exam_time') on conflict (id) do nothing;

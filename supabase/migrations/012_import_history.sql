-- 012_import_history.sql · Lịch sử nhập + hoàn tác lần nhập, mẫu prompt ghi đè (Phase 6: P6-07, P6-08)
--
-- Làm gì:     bảng import_runs (mỗi lần nhập quiz / bài học bằng AI: chế độ, nguồn, thống kê, id câu
--             thêm / xoá, ảnh chụp trước khi ghi để hoàn tác) và prompt_overrides (admin sửa mẫu prompt
--             ngay trong web, ghi đè bản trong code); import_quiz (008) ghi thêm một lần nhập;
--             save_lesson (009) đổi tên thành save_lesson_core, save_lesson mới bọc ngoài ghi lần nhập
--             khi nguồn là "ai-paste"; RPC list_import_runs, undo_import_run; hàm prune_import_runs
--             (CHƯA hẹn giờ: job pg_cron nằm ở supabase/proposals/012b_prune_imports.sql, chờ chủ dự
--             án duyệt vì có xoá dữ liệu).
-- Chạy trước: 007_quizzes, 008_import_source, 009_lessons_files, 010_progress.
-- Chạy lại:   an toàn (create … if not exists, create or replace, đổi tên save_lesson có kiểm).
--
-- Đặc tả: docs/project/baseline/06-data-model.md (import_runs, prompt_overrides),
--         08-ai-import-assistant.md §3 (ghi đè mẫu), 12-decisions.md D-37.
--
-- Tương thích ngược (D-37): import_quiz / save_lesson giữ nguyên chữ ký, mã lỗi và hình dạng kết quả.
-- Kết quả chỉ có thêm `run_id` khi người gọi xin bằng `source.returnRunId = true` (wizard mới);
-- frontend đang chạy và test 007 / 009 thấy đúng hình dạng cũ.
--
-- Hoàn tác (undo_import_run): chỉ lần nhập mới nhất chưa hoàn tác của mục; mục đã đổi sau lần nhập
-- (updated_at của quiz / bài học khác, hoặc với bài học: tiêu đề / tóm tắt của mục khác bản lần nhập
-- ghi, vì đổi tên ở tab Mục không chạm lessons.updated_at) thì phải xác nhận (p_force). Quiz: xoá câu lần nhập thêm, xoá phần lần nhập tạo
-- (nếu đã rỗng), trả câu / phần trong ảnh chụp về đúng giá trị cũ theo id (sửa tại chỗ: thống kê học
-- của người học theo id câu còn nguyên), chèn lại với id gốc câu / phần đã bị xoá. Thống kê học của
-- câu do lần nhập thêm sẽ mất khi hoàn tác; của câu lần nhập đã xoá thì đã mất từ lúc nhập.
-- Ảnh chụp > 8 MB không lưu (undoable = false).
--
-- Mã lỗi: not_found (P0001: không có / không xem được), forbidden (42501), not_latest,
-- already_undone, not_undoable, stale, undo_conflict (P0001: trùng khoá phần / số câu khi hoàn tác
-- cưỡng bức sau khi mục đã đổi). save_lesson / import_quiz: như 007 / 008 / 009.

-- Bảng --------------------------------------------------------------------------------

create table if not exists public.import_runs (
  id uuid primary key default gen_random_uuid(),
  item_id uuid not null references public.items (id) on delete cascade,
  space_id uuid not null references public.spaces (id) on delete cascade,
  kind text not null check (kind in ('quiz', 'lesson')),
  mode text not null
    check (mode in ('append', 'replace_section', 'replace_all', 'new_section', 'lesson')),
  actor_id uuid references public.profiles (id) on delete set null,
  -- { via?, template?, templateVersion?, override? } (khoá đã lọc).
  source jsonb not null default '{}'::jsonb check (jsonb_typeof(source) = 'object'),
  -- Quiz: kết quả import_quiz_core { inserted, updated, deleted, sections_created }.
  -- Bài học: { body_chars, toc }.
  stats jsonb not null default '{}'::jsonb check (jsonb_typeof(stats) = 'object'),
  inserted_question_ids uuid[] not null default '{}',
  created_section_ids uuid[] not null default '{}',
  deleted_question_ids uuid[] not null default '{}',
  -- Quiz: { quiz: { language, source }, sections: [dòng đầy đủ], questions: [dòng đầy đủ] }.
  -- Bài học: { body_md, toc, reading_minutes, tags, layout, title, summary, source, updated_at }.
  -- null = quá lớn (hoặc đã dọn): không hoàn tác được.
  snapshot jsonb check (snapshot is null or jsonb_typeof(snapshot) = 'object'),
  snapshot_bytes int not null default 0 check (snapshot_bytes >= 0),
  undoable boolean not null default true,
  -- updated_at của quizzes / lessons ngay trước và ngay sau lần nhập (phát hiện mục đã đổi).
  base_updated_at timestamptz,
  target_updated_at timestamptz,
  -- Bài học: { title, summary } của mục ngay sau lần nhập (đổi tên ở tab Mục không chạm
  -- lessons.updated_at: so cả hai trường này mới biết mục đã đổi). Quiz: null.
  target_meta jsonb check (target_meta is null or jsonb_typeof(target_meta) = 'object'),
  created_at timestamptz not null default now(),
  undone_at timestamptz,
  undone_by uuid references public.profiles (id) on delete set null
);

create index if not exists import_runs_item_idx on public.import_runs (item_id, created_at desc);
create index if not exists import_runs_space_idx on public.import_runs (space_id);

create table if not exists public.prompt_overrides (
  template_id text primary key
    check (template_id ~ '^[a-z0-9]+(-[a-z0-9]+)*$' and char_length(template_id) <= 40),
  body text not null check (char_length(body) between 1 and 50000 and body ~ '\S'),
  -- Version của mẫu trong code lúc sửa: code mới hơn thì trang /admin/prompts cảnh báo.
  based_on_version int not null check (based_on_version between 1 and 9999),
  updated_by uuid references public.profiles (id) on delete set null,
  updated_at timestamptz not null default now()
);

-- Hàm phụ (không cấp cho client) --------------------------------------------------------

-- Trần kích thước ảnh chụp (byte của snapshot::text). Hàm riêng để test thay được trong transaction.
create or replace function public.import_snapshot_max_bytes()
returns int
language sql
stable
set search_path = ''
as $$
  select 8 * 1024 * 1024;
$$;

-- Lọc nguồn lần nhập: chỉ khoá đã biết, giá trị hợp lệ (như 008), thêm override (boolean).
create or replace function public.import_source_clean(p_src jsonb, p_vias text[])
returns jsonb
language plpgsql
immutable
set search_path = ''
as $$
declare
  v jsonb := '{}'::jsonb;
begin
  if jsonb_typeof(p_src) is distinct from 'object' then
    return v;
  end if;
  if p_src ->> 'via' = any (p_vias) then
    v := v || jsonb_build_object('via', p_src ->> 'via');
  end if;
  if jsonb_typeof(p_src -> 'template') = 'string'
     and (p_src ->> 'template') ~ '^[a-z0-9]+(-[a-z0-9]+)*$'
     and char_length(p_src ->> 'template') <= 40 then
    v := v || jsonb_build_object('template', p_src ->> 'template');
  end if;
  if jsonb_typeof(p_src -> 'templateVersion') = 'number'
     and (p_src ->> 'templateVersion') ~ '^[1-9][0-9]{0,3}$' then
    v := v || jsonb_build_object('templateVersion', (p_src ->> 'templateVersion')::int);
  end if;
  if jsonb_typeof(p_src -> 'override') = 'boolean' then
    v := v || jsonb_build_object('override', (p_src ->> 'override')::boolean);
  end if;
  return v;
end;
$$;

-- prompt_overrides: người sửa và thời điểm do server ghi (không tin client).
create or replace function public.set_prompt_override_meta()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.updated_by := auth.uid();
  new.updated_at := now();
  return new;
end;
$$;

drop trigger if exists prompt_overrides_set_meta on public.prompt_overrides;
create trigger prompt_overrides_set_meta
  before insert or update on public.prompt_overrides
  for each row execute function public.set_prompt_override_meta();

-- Mục đã đổi sau lần nhập (hoàn tác phải xác nhận): updated_at của quiz / bài học khác mốc ghi lúc
-- nhập, hoặc (bài học) tiêu đề / tóm tắt của mục khác bản lần nhập ghi.
create or replace function public.import_run_stale(p_run public.import_runs)
returns boolean
language sql
stable
set search_path = ''
as $$
  select p_run.target_updated_at is distinct from (
           case p_run.kind
             when 'quiz' then (select q.updated_at from public.quizzes q where q.item_id = p_run.item_id)
             else (select l.updated_at from public.lessons l where l.item_id = p_run.item_id)
           end)
      or (p_run.target_meta is not null and exists (
            select 1 from public.items i
            where i.id = p_run.item_id
              and (i.title, i.summary) is distinct from
                  (p_run.target_meta ->> 'title', p_run.target_meta ->> 'summary')));
$$;

-- import_quiz: ghi lần nhập ---------------------------------------------------------------

-- Cùng chữ ký với 007 / 008. Thân: kiểm quyền → ảnh chụp → import_quiz_core → gộp nguồn (như 008,
-- thêm override) → ghi import_runs. Lỗi nào ném ra thì không ghi gì (cả lần nhập lẫn lịch sử).
create or replace function public.import_quiz(p_item_id uuid, p_payload jsonb, p_mode text)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_result jsonb;
  v_src jsonb := p_payload -> 'source';
  v_extra jsonb;
  v_keys text[] := '{}';
  v_pre_q uuid[];
  v_pre_s uuid[];
  v_snapshot jsonb;
  v_bytes int;
  v_undoable boolean := true;
  v_base timestamptz;
  v_target timestamptz;
  v_space uuid;
  v_mode text := p_mode;
  v_run uuid;
begin
  -- Quyền như core (not_found / forbidden), khoá dòng quizzes: ảnh chụp và lần ghi nhất quán.
  perform public.quiz_guard(p_item_id, true);

  if jsonb_typeof(p_payload) = 'object' and jsonb_typeof(p_payload -> 'sections') = 'array' then
    v_keys := array(select t.s ->> 'key' from jsonb_array_elements(p_payload -> 'sections') as t(s)
                    where jsonb_typeof(t.s) = 'object' and jsonb_typeof(t.s -> 'key') = 'string');
  end if;

  select q.updated_at,
         jsonb_build_object('language', q.language, 'source', q.source)
  into v_base, v_snapshot
  from public.quizzes q where q.item_id = p_item_id;

  v_pre_q := array(select x.id from public.questions x where x.quiz_id = p_item_id);
  v_pre_s := array(select s.id from public.quiz_sections s where s.quiz_id = p_item_id);

  -- Ảnh chụp: replace_section = các phần trùng khoá với lô (khớp đúng như core: theo key) và câu
  -- của chúng; replace_all = mọi phần, mọi câu; append = chỉ ngôn ngữ / nguồn của quiz.
  v_snapshot := jsonb_build_object(
    'quiz', v_snapshot,
    'sections', coalesce((
      select jsonb_agg(to_jsonb(s) order by s.sort_order, s.id)
      from public.quiz_sections s
      where s.quiz_id = p_item_id
        and (p_mode = 'replace_all' or (p_mode = 'replace_section' and s.key = any (v_keys)))),
      '[]'::jsonb),
    'questions', coalesce((
      select jsonb_agg(to_jsonb(x) order by x.section_id, x.number)
      from public.questions x
      join public.quiz_sections s on s.id = x.section_id
      where s.quiz_id = p_item_id
        and (p_mode = 'replace_all' or (p_mode = 'replace_section' and s.key = any (v_keys)))),
      '[]'::jsonb));
  v_bytes := octet_length(v_snapshot::text);
  if v_bytes > public.import_snapshot_max_bytes() then
    v_snapshot := null;
    v_undoable := false;
  end if;

  v_result := public.import_quiz_core(p_item_id, p_payload, p_mode);

  -- Gộp nguồn vào quizzes.source (008 + override).
  v_extra := public.import_source_clean(v_src, array['ai-paste', 'file', 'legacy']);
  if v_extra <> '{}'::jsonb then
    update public.quizzes q
    set source = coalesce(q.source, '{}'::jsonb) || v_extra
    where q.item_id = p_item_id;
  end if;

  -- "Tạo phần mới" của wizard gọi append với khoá đã đổi; ghi đúng tên chế độ người dùng chọn.
  if p_mode = 'append' and jsonb_typeof(v_src) = 'object' and v_src ->> 'saveMode' = 'new_section' then
    v_mode := 'new_section';
  end if;

  select q.updated_at into v_target from public.quizzes q where q.item_id = p_item_id;
  select i.space_id into v_space from public.items i where i.id = p_item_id;

  insert into public.import_runs (item_id, space_id, kind, mode, actor_id, source, stats,
                                  inserted_question_ids, created_section_ids, deleted_question_ids,
                                  snapshot, snapshot_bytes, undoable, base_updated_at,
                                  target_updated_at, created_at)
  values (
    p_item_id, v_space, 'quiz', v_mode,
    (select p.id from public.profiles p where p.id = auth.uid()),
    v_extra, v_result,
    array(select x.id from public.questions x where x.quiz_id = p_item_id
          except select unnest(v_pre_q)),
    array(select s.id from public.quiz_sections s where s.quiz_id = p_item_id
          except select unnest(v_pre_s)),
    array(select unnest(v_pre_q)
          except select x.id from public.questions x where x.quiz_id = p_item_id),
    v_snapshot, v_bytes, v_undoable, v_base, v_target,
    -- clock_timestamp: nhiều lần nhập trong một transaction (test) vẫn có thứ tự.
    clock_timestamp())
  returning id into v_run;

  if jsonb_typeof(v_src -> 'returnRunId') = 'boolean' and (v_src ->> 'returnRunId')::boolean then
    return v_result || jsonb_build_object('run_id', v_run);
  end if;
  return v_result;
end;
$$;

-- save_lesson: tách lõi, bọc ngoài ghi lần nhập -------------------------------------------

do $$
begin
  if to_regprocedure('public.save_lesson_core(uuid, jsonb)') is null then
    alter function public.save_lesson(uuid, jsonb) rename to save_lesson_core;
  end if;
end;
$$;
revoke all on function public.save_lesson_core(uuid, jsonb) from public, anon, authenticated;

-- Cùng chữ ký, mã lỗi, kết quả { item_id, updated_at, toc, reading_minutes, tags } như 009. Chỉ ghi
-- lần nhập khi p_lesson.source.via = 'ai-paste' (wizard); kết quả có thêm run_id khi
-- source.returnRunId = true.
create or replace function public.save_lesson(p_item_id uuid, p_lesson jsonb)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_src jsonb;
  v_prev public.lessons;
  v_title text;
  v_summary text;
  v_space uuid;
  v_snapshot jsonb;
  v_bytes int;
  v_undoable boolean := true;
  v_result jsonb;
  v_clean jsonb;
  v_target timestamptz;
  v_meta jsonb;
  v_run uuid;
begin
  if jsonb_typeof(p_lesson) is distinct from 'object'
     or jsonb_typeof(p_lesson -> 'source') is distinct from 'object'
     or (p_lesson -> 'source' ->> 'via') is distinct from 'ai-paste' then
    return public.save_lesson_core(p_item_id, p_lesson);
  end if;
  v_src := p_lesson -> 'source';

  -- Quyền như core (not_found / forbidden), khoá dòng lessons.
  perform public.lesson_guard(p_item_id, true);
  select * into v_prev from public.lessons l where l.item_id = p_item_id;
  select i.title, i.summary, i.space_id into v_title, v_summary, v_space
  from public.items i where i.id = p_item_id;

  v_snapshot := jsonb_build_object(
    'body_md', v_prev.body_md, 'toc', v_prev.toc, 'reading_minutes', v_prev.reading_minutes,
    'tags', to_jsonb(v_prev.tags), 'layout', v_prev.layout, 'title', v_title,
    'summary', v_summary, 'source', v_prev.source, 'updated_at', v_prev.updated_at);
  v_bytes := octet_length(v_snapshot::text);
  if v_bytes > public.import_snapshot_max_bytes() then
    v_snapshot := null;
    v_undoable := false;
  end if;

  -- Lỗi của lõi (unknown_key, edit_conflict, invalid_lesson…) đi thẳng ra, không ghi lịch sử.
  v_result := public.save_lesson_core(p_item_id, p_lesson);

  v_clean := public.import_source_clean(v_src, array['ai-paste', 'file', 'legacy', 'editor']);
  if v_clean ? 'override' then
    update public.lessons l
    set source = coalesce(l.source, '{}'::jsonb) || jsonb_build_object('override', v_clean -> 'override')
    where l.item_id = p_item_id and l.source is not null;
  end if;
  select l.updated_at into v_target from public.lessons l where l.item_id = p_item_id;
  select jsonb_build_object('title', i.title, 'summary', i.summary) into v_meta
  from public.items i where i.id = p_item_id;

  insert into public.import_runs (item_id, space_id, kind, mode, actor_id, source, stats, snapshot,
                                  snapshot_bytes, undoable, base_updated_at, target_updated_at,
                                  target_meta, created_at)
  values (
    p_item_id, v_space, 'lesson', 'lesson',
    (select p.id from public.profiles p where p.id = auth.uid()),
    v_clean,
    jsonb_build_object('body_chars', (select char_length(l.body_md) from public.lessons l
                                      where l.item_id = p_item_id),
                       'toc', jsonb_array_length(v_result -> 'toc')),
    v_snapshot, v_bytes, v_undoable, v_prev.updated_at, v_target, v_meta, clock_timestamp())
  returning id into v_run;

  if jsonb_typeof(v_src -> 'returnRunId') = 'boolean' and (v_src ->> 'returnRunId')::boolean then
    return v_result || jsonb_build_object('run_id', v_run);
  end if;
  return v_result;
end;
$$;

-- RPC: lịch sử ----------------------------------------------------------------------------

-- Lịch sử nhập của một mục (50 lần gần nhất, mới trước), không kèm ảnh chụp. Mỗi dòng:
-- { id, kind, mode, actor_id, actor_name, source, stats, inserted_count, sections_created_count,
--   deleted_count, snapshot_bytes, undoable, created_at, undone_at, undone_by, undone_by_name,
--   latest, stale }. latest = lần mới nhất chưa hoàn tác (lần duy nhất hoàn tác được);
-- stale = mục đã đổi sau lần nhập đó (hoàn tác phải xác nhận).
create or replace function public.list_import_runs(p_item_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_latest uuid;
begin
  if p_item_id is null or not public.can_edit_item(p_item_id) then
    if p_item_id is not null and public.can_view_item(p_item_id) then
      raise exception 'forbidden' using errcode = '42501';
    end if;
    raise exception 'not_found' using errcode = 'P0001';
  end if;

  select r.id into v_latest from public.import_runs r
  where r.item_id = p_item_id and r.undone_at is null
  order by r.created_at desc, r.id desc limit 1;

  return coalesce((
    select jsonb_agg(x.j order by x.created_at desc, x.id desc)
    from (
      select r.created_at, r.id, jsonb_build_object(
        'id', r.id,
        'kind', r.kind,
        'mode', r.mode,
        'actor_id', r.actor_id,
        'actor_name', a.display_name,
        'source', r.source,
        'stats', r.stats,
        'inserted_count', cardinality(r.inserted_question_ids),
        'sections_created_count', cardinality(r.created_section_ids),
        'deleted_count', cardinality(r.deleted_question_ids),
        'snapshot_bytes', r.snapshot_bytes,
        'undoable', r.undoable and r.snapshot is not null,
        'created_at', r.created_at,
        'undone_at', r.undone_at,
        'undone_by', r.undone_by,
        'undone_by_name', u.display_name,
        'latest', coalesce(r.id = v_latest, false),
        'stale', public.import_run_stale(r)) as j
      from public.import_runs r
      left join public.profiles a on a.id = r.actor_id
      left join public.profiles u on u.id = r.undone_by
      where r.item_id = p_item_id
      order by r.created_at desc, r.id desc
      limit 50) as x),
    '[]'::jsonb);
end;
$$;

-- Hoàn tác một lần nhập. Trả { restored, deleted, reinserted }: số câu được trả về giá trị cũ tại
-- chỗ, số câu lần nhập thêm bị xoá, số câu bị xoá được chèn lại (bài học: restored = 1).
create or replace function public.undo_import_run(p_run_id uuid, p_force boolean default false)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_run public.import_runs;
  v_item uuid;
  v_snap jsonb;
  v_after timestamptz;
  v_restored int := 0;
  v_deleted int := 0;
  v_reinserted int := 0;
  v_cnt int;
begin
  select * into v_run from public.import_runs r where r.id = p_run_id;
  if not found or not public.can_view_item(v_run.item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if not public.can_edit_item(v_run.item_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  v_item := v_run.item_id;

  -- Khoá quiz / bài học (mọi lần ghi khác chờ), rồi đọc lại lần nhập dưới khoá.
  if v_run.kind = 'quiz' then
    perform public.quiz_guard(v_item, true);
  else
    perform public.lesson_guard(v_item, true);
  end if;
  select * into v_run from public.import_runs r where r.id = p_run_id for update;

  if v_run.undone_at is not null then
    raise exception 'already_undone' using errcode = 'P0001';
  end if;
  if exists (select 1 from public.import_runs r
             where r.item_id = v_item and r.undone_at is null and r.id <> v_run.id
               and (r.created_at, r.id) > (v_run.created_at, v_run.id)) then
    raise exception 'not_latest' using errcode = 'P0001';
  end if;
  if not v_run.undoable or v_run.snapshot is null then
    raise exception 'not_undoable' using errcode = 'P0001';
  end if;
  if public.import_run_stale(v_run) and not coalesce(p_force, false) then
    raise exception 'stale' using errcode = 'P0001';
  end if;
  v_snap := v_run.snapshot;

  if v_run.kind = 'lesson' then
    perform public.save_lesson_core(v_item, jsonb_build_object(
      'body_md', v_snap -> 'body_md', 'toc', v_snap -> 'toc',
      'reading_minutes', v_snap -> 'reading_minutes', 'layout', v_snap -> 'layout',
      'tags', v_snap -> 'tags', 'title', v_snap -> 'title', 'summary', v_snap -> 'summary'));
    update public.lessons l
    set source = nullif(v_snap -> 'source', 'null'::jsonb)
    where l.item_id = v_item;
    v_restored := 1;
    select l.updated_at into v_after from public.lessons l where l.item_id = v_item;
  else
    begin
      -- Số câu trùng giữa lúc trả về: kiểm ở cuối (constraint deferrable của 007).
      set constraints public.questions_section_number_key deferred;

      -- (1) Câu lần nhập thêm.
      delete from public.questions x
      where x.quiz_id = v_item and x.id = any (v_run.inserted_question_ids);
      get diagnostics v_deleted = row_count;

      -- (2) Phần lần nhập tạo, nếu đã rỗng (người soạn có thể đã chuyển câu vào sau đó).
      delete from public.quiz_sections s
      where s.quiz_id = v_item and s.id = any (v_run.created_section_ids)
        and not exists (select 1 from public.questions x where x.section_id = s.id);

      -- (3) Phần trong ảnh chụp: còn thì trả giá trị cũ, mất thì chèn lại với id gốc.
      update public.quiz_sections s
      set key = r.key, title = r.title, description = r.description, sort_order = r.sort_order
      from jsonb_populate_recordset(null::public.quiz_sections, v_snap -> 'sections') as r
      where s.id = r.id and s.quiz_id = v_item
        and (s.key, s.title, s.description, s.sort_order)
            is distinct from (r.key, r.title, r.description, r.sort_order);
      insert into public.quiz_sections (id, quiz_id, key, title, description, sort_order,
                                        created_at, updated_at)
      select r.id, v_item, r.key, r.title, r.description, r.sort_order, r.created_at, r.updated_at
      from jsonb_populate_recordset(null::public.quiz_sections, v_snap -> 'sections') as r
      where not exists (select 1 from public.quiz_sections s where s.id = r.id);

      -- (4) Câu trong ảnh chụp: sửa tại chỗ theo id (giữ thống kê học), mất thì chèn lại id gốc.
      update public.questions x
      set section_id = r.section_id, number = r.number, type = r.type, stem_md = r.stem_md,
          options = r.options, answer = r.answer, explanation_md = r.explanation_md,
          lock_options = r.lock_options, tags = r.tags, difficulty = r.difficulty,
          source_ref = r.source_ref, sort_order = r.sort_order, flags = r.flags
      from jsonb_populate_recordset(null::public.questions, v_snap -> 'questions') as r
      where x.id = r.id and x.quiz_id = v_item
        and (x.section_id, x.number, x.type, x.stem_md, x.options, x.answer, x.explanation_md,
             x.lock_options, x.tags, x.difficulty, x.source_ref, x.sort_order, x.flags)
            is distinct from
            (r.section_id, r.number, r.type, r.stem_md, r.options, r.answer, r.explanation_md,
             r.lock_options, r.tags, r.difficulty, r.source_ref, r.sort_order, r.flags);
      get diagnostics v_restored = row_count;
      insert into public.questions (id, quiz_id, section_id, number, type, stem_md, options, answer,
                                    explanation_md, lock_options, tags, difficulty, source_ref,
                                    sort_order, flags, created_at, updated_at)
      select r.id, v_item, r.section_id, r.number, r.type, r.stem_md, r.options, r.answer,
             r.explanation_md, r.lock_options, r.tags, r.difficulty, r.source_ref, r.sort_order,
             r.flags, r.created_at, r.updated_at
      from jsonb_populate_recordset(null::public.questions, v_snap -> 'questions') as r
      where not exists (select 1 from public.questions x where x.id = r.id);
      get diagnostics v_reinserted = row_count;

      set constraints public.questions_section_number_key immediate;
    exception when unique_violation then
      raise exception 'undo_conflict' using errcode = 'P0001';
    end;

    -- (5) Ngôn ngữ và nguồn của quiz như trước lần nhập.
    update public.quizzes q
    set language = coalesce(v_snap #>> '{quiz,language}', q.language),
        source = nullif(v_snap #> '{quiz,source}', 'null'::jsonb)
    where q.item_id = v_item;
    select q.updated_at into v_after from public.quizzes q where q.item_id = v_item;
  end if;

  update public.import_runs r
  set undone_at = now(), undone_by = (select p.id from public.profiles p where p.id = auth.uid())
  where r.id = v_run.id;

  -- Hoàn tác không cưỡng bức đưa mục về đúng trạng thái sau lần nhập trước (nếu giữa hai lần không
  -- ai sửa): lần trước hoàn tác tiếp được mà không bị coi là "đã đổi".
  if not coalesce(p_force, false) then
    update public.import_runs r
    set target_updated_at = v_after
    where r.id = (select p.id from public.import_runs p
                  where p.item_id = v_item and p.undone_at is null
                  order by p.created_at desc, p.id desc limit 1)
      and r.target_updated_at is not distinct from v_run.base_updated_at;
  end if;

  return jsonb_build_object('restored', v_restored, 'deleted', v_deleted,
                            'reinserted', v_reinserted);
end;
$$;

-- Dọn lịch sử: giữ 20 lần mới nhất mỗi mục (và luôn giữ lần mới nhất chưa hoàn tác: lần duy nhất
-- hoàn tác được, kể cả khi 20 lần mới hơn đều đã hoàn tác), bỏ ảnh chụp quá 90 ngày. Job pg_cron gọi hàm này nằm
-- ở supabase/proposals/012b_prune_imports.sql (chờ duyệt), file này không hẹn giờ.
create or replace function public.prune_import_runs()
returns jsonb
language plpgsql
volatile
set search_path = ''
as $$
declare
  v_deleted int;
  v_trimmed int;
begin
  delete from public.import_runs r
  using (select x.id,
                row_number() over (partition by x.item_id
                                   order by x.created_at desc, x.id desc) as rn,
                first_value(x.id) over (partition by x.item_id
                                        order by (x.undone_at is null) desc, x.created_at desc,
                                                 x.id desc) as keep
         from public.import_runs x) as k
  where r.id = k.id and k.rn > 20 and r.id <> k.keep;
  get diagnostics v_deleted = row_count;

  update public.import_runs r
  set snapshot = null, undoable = false
  where r.snapshot is not null and r.created_at < now() - interval '90 days';
  get diagnostics v_trimmed = row_count;

  return jsonb_build_object('deleted', v_deleted, 'trimmed', v_trimmed);
end;
$$;

-- RLS ---------------------------------------------------------------------------------

alter table public.import_runs enable row level security;
alter table public.prompt_overrides enable row level security;

-- import_runs: chỉ đọc, người sửa được mục. Ghi chỉ qua RPC security definer.
drop policy if exists import_runs_select on public.import_runs;
create policy import_runs_select on public.import_runs
  for select to authenticated
  using (public.can_edit_item(item_id));

-- prompt_overrides: người tạo được không gian đọc (admin; biên tập viên sau 011 — đúng những người mở
-- được wizard nhập, vì can_edit_space cũng đòi is_editor / is_admin); chỉ admin ghi. Thành viên,
-- phiên ẩn danh không đọc (Claude Skill tải ở /help khi đó dùng mẫu trong code).
drop policy if exists prompt_overrides_select on public.prompt_overrides;
create policy prompt_overrides_select on public.prompt_overrides
  for select to authenticated
  using (public.can_create_space());

drop policy if exists prompt_overrides_insert on public.prompt_overrides;
create policy prompt_overrides_insert on public.prompt_overrides
  for insert to authenticated
  with check (public.is_admin());

drop policy if exists prompt_overrides_update on public.prompt_overrides;
create policy prompt_overrides_update on public.prompt_overrides
  for update to authenticated
  using (public.is_admin())
  with check (public.is_admin());

drop policy if exists prompt_overrides_delete on public.prompt_overrides;
create policy prompt_overrides_delete on public.prompt_overrides
  for delete to authenticated
  using (public.is_admin());

-- Quyền bảng. snapshot (có thể vài MB) không cấp select: lịch sử đọc qua list_import_runs.
revoke all on table public.import_runs from public, anon, authenticated;
grant select (id, item_id, space_id, kind, mode, actor_id, source, stats, inserted_question_ids,
              created_section_ids, deleted_question_ids, snapshot_bytes, undoable, base_updated_at,
              target_updated_at, target_meta, created_at, undone_at, undone_by)
  on table public.import_runs to authenticated;

revoke all on table public.prompt_overrides from public, anon, authenticated;
grant select, delete on table public.prompt_overrides to authenticated;
-- update cả template_id: upsert của PostgREST ghi lại mọi cột gửi lên (kể cả khoá).
grant insert (template_id, body, based_on_version), update (template_id, body, based_on_version)
  on table public.prompt_overrides to authenticated;

-- Quyền hàm ---------------------------------------------------------------------------

revoke all on function public.import_snapshot_max_bytes() from public, anon, authenticated;
revoke all on function public.import_source_clean(jsonb, text[]) from public, anon, authenticated;
revoke all on function public.set_prompt_override_meta() from public, anon, authenticated;
revoke all on function public.import_run_stale(public.import_runs) from public, anon, authenticated;
revoke all on function public.prune_import_runs() from public, anon, authenticated;
revoke all on function public.import_quiz(uuid, jsonb, text) from public, anon, authenticated;
revoke all on function public.save_lesson(uuid, jsonb) from public, anon, authenticated;
revoke all on function public.list_import_runs(uuid) from public, anon, authenticated;
revoke all on function public.undo_import_run(uuid, boolean) from public, anon, authenticated;

grant execute on function public.import_quiz(uuid, jsonb, text) to authenticated;
grant execute on function public.save_lesson(uuid, jsonb) to authenticated;
grant execute on function public.list_import_runs(uuid) to authenticated;
grant execute on function public.undo_import_run(uuid, boolean) to authenticated;

-- Ghi sổ ------------------------------------------------------------------------------

notify pgrst, 'reload schema';

insert into public.app_migrations (id) values ('012_import_history') on conflict (id) do nothing;

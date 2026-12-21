-- 007_quizzes.sql · Quiz: bảng, ràng buộc kiểu câu, RLS, RPC (Phase 2: P2-01…P2-05)
--
-- Làm gì:     bảng quizzes, quiz_sections, questions; trigger tự tạo dòng quizzes cho mục loại
--             quiz, kiểm cài đặt quiz, kiểm ràng buộc kiểu câu, đếm question_count; RLS theo
--             can_view_item / can_edit_item (cột flags không đọc thẳng được); RPC get_quiz,
--             save_quiz_settings, save_section, delete_section, reorder_sections, save_question,
--             delete_questions, move_questions, reorder_questions, set_question_tags,
--             clear_question_flags, import_quiz, export_quiz.
-- Chạy trước: 003_spaces.
-- Chạy lại:   an toàn.
--
-- Đặc tả: docs/project/baseline/06-data-model.md §4, §8; 07-content-formats.md §1;
--         src/features/quiz/types.ts (hình dạng JSON của get_quiz / import_quiz).
--
-- Mã lỗi: not_found (P0001: không có hoặc không xem được, không lộ sự tồn tại), forbidden
-- (42501: xem được nhưng không sửa được), invalid_input / invalid_ids (22023: tham số sai dạng),
-- invalid_question / invalid_settings / number_conflict / section_key_taken / too_large (P0001).

-- Bảng --------------------------------------------------------------------------------

create table if not exists public.quizzes (
  item_id uuid primary key references public.items (id) on delete cascade,
  settings jsonb not null default '{}'::jsonb check (jsonb_typeof(settings) = 'object'),
  language text not null default 'vi' check (language ~ '^[a-z]{2,3}(-[A-Za-z0-9]{2,8})*$'),
  -- Lần nhập gần nhất: { format, version, importedAt }.
  source jsonb check (source is null or jsonb_typeof(source) = 'object'),
  question_count int not null default 0 check (question_count >= 0),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.quiz_sections (
  id uuid primary key default gen_random_uuid(),
  quiz_id uuid not null references public.quizzes (item_id) on delete cascade,
  key text not null check (key ~ '^[a-z0-9_-]{1,32}$'),
  title text not null check (char_length(btrim(title)) between 1 and 200),
  description text check (char_length(description) <= 2000),
  sort_order int not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (quiz_id, key)
);

create table if not exists public.questions (
  id uuid primary key default gen_random_uuid(),
  -- Thừa (suy ra từ section) nhưng giúp RLS và truy vấn; trigger tự điền và kiểm khớp.
  quiz_id uuid not null references public.quizzes (item_id) on delete cascade,
  section_id uuid not null references public.quiz_sections (id) on delete cascade,
  number int not null check (number >= 1),
  type text not null check (type in ('single', 'multiple', 'true_false', 'short_text')),
  stem_md text not null check (char_length(stem_md) between 1 and 5000),
  options jsonb not null default '[]'::jsonb check (jsonb_typeof(options) = 'array'),
  answer jsonb not null,
  explanation_md text check (char_length(explanation_md) <= 10000),
  lock_options boolean not null default false,
  tags text[] not null default '{}' check (cardinality(tags) <= 20),
  difficulty smallint check (difficulty between 1 and 3),
  source_ref text check (char_length(source_ref) <= 200),
  sort_order int not null default 0,
  flags text[] not null default '{}' check (cardinality(flags) <= 20),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  -- Deferrable: RPC đánh số lại nhiều lệnh trong một transaction được (set constraints ... deferred).
  constraint questions_section_number_key unique (section_id, number)
    deferrable initially immediate
);

-- unique (quiz_id, key) phủ FK quiz_sections.quiz_id; unique (section_id, number) phủ FK section_id.
create index if not exists questions_quiz_idx on public.questions (quiz_id, section_id, sort_order);

-- Hàm phụ (chỉ hàm security definer khác gọi) -------------------------------------------

-- Kiểm cài đặt quiz, trả lại chính object đó. Khoá lạ / kiểu sai = invalid_settings.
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
    elsif v_key = 'showExplanationInExam' then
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

-- jsonb mảng chuỗi → text[]; null = mảng rỗng.
create or replace function public.quiz_text_array(p_value jsonb)
returns text[]
language plpgsql
immutable
set search_path = ''
as $$
begin
  if p_value is null or jsonb_typeof(p_value) = 'null' then
    return '{}';
  end if;
  if jsonb_typeof(p_value) <> 'array' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'text_array';
  end if;
  if exists (select 1 from jsonb_array_elements(p_value) as a(e) where jsonb_typeof(a.e) <> 'string') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'text_array';
  end if;
  return array(select a.e from jsonb_array_elements_text(p_value) with ordinality as a(e, o)
               order by a.o);
end;
$$;

-- Khoá phần sinh từ tiêu đề: bỏ dấu (gồm đ), chữ thường, nối bằng '-', ≤ 28 ký tự, trùng thì
-- thêm hậu tố -2, -3…
create or replace function public.quiz_section_key(p_quiz_id uuid, p_title text)
returns text
language plpgsql
stable
set search_path = ''
as $$
declare
  v_base text;
  v_key text;
  v_i int := 1;
begin
  v_base := lower(translate(
    regexp_replace(normalize(coalesce(p_title, ''), NFD), '[\u0300-\u036f]', '', 'g'),
    'đĐ', 'dd'));
  v_base := btrim(regexp_replace(v_base, '[^a-z0-9]+', '-', 'g'), '-');
  v_base := rtrim(left(v_base, 28), '-');
  if v_base = '' then
    v_base := 'phan';
  end if;
  v_key := v_base;
  while exists (select 1 from public.quiz_sections s where s.quiz_id = p_quiz_id and s.key = v_key) loop
    v_i := v_i + 1;
    v_key := v_base || '-' || v_i;
  end loop;
  return v_key;
end;
$$;

-- Kiểm quyền trên quiz (item_id). Không có / không xem được = not_found; p_edit mà không sửa
-- được = forbidden. p_edit còn khoá dòng quizzes: các lệnh ghi trên cùng quiz chạy tuần tự
-- (đánh số max + 1 không bị trùng khi gửi song song).
create or replace function public.quiz_guard(p_item_id uuid, p_edit boolean)
returns void
language plpgsql
volatile
set search_path = ''
as $$
begin
  if p_item_id is null
     or not exists (select 1 from public.quizzes q where q.item_id = p_item_id)
     or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if p_edit then
    if not public.can_edit_item(p_item_id) then
      raise exception 'forbidden' using errcode = '42501';
    end if;
    perform 1 from public.quizzes q where q.item_id = p_item_id for update;
  end if;
end;
$$;

-- Mọi id câu phải thuộc cùng một quiz người gọi sửa được; trả quiz đó (null nếu không id nào
-- tồn tại và không p_strict). p_strict: id không tồn tại = invalid_ids.
create or replace function public.quiz_of_questions(p_ids uuid[], p_strict boolean)
returns uuid
language plpgsql
volatile
set search_path = ''
as $$
declare
  v_quizzes uuid[];
  v_quiz uuid;
begin
  select array_agg(distinct x.quiz_id) into v_quizzes
  from public.questions x where x.id = any (p_ids);
  if v_quizzes is null then
    if p_strict and coalesce(cardinality(p_ids), 0) > 0 then
      raise exception 'not_found' using errcode = 'P0001';
    end if;
    return null;
  end if;
  foreach v_quiz in array v_quizzes loop
    perform public.quiz_guard(v_quiz, true);
  end loop;
  if cardinality(v_quizzes) > 1
     or (p_strict and exists (select 1 from unnest(p_ids) as i(id)
                              where not exists (select 1 from public.questions x where x.id = i.id))) then
    raise exception 'invalid_ids' using errcode = '22023';
  end if;
  return v_quizzes[1];
end;
$$;

-- Trigger -----------------------------------------------------------------------------

-- Mục loại quiz luôn có đúng một dòng quizzes (tạo cùng lúc với mục).
create or replace function public.create_quiz_for_item()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.quizzes (item_id) values (new.id) on conflict (item_id) do nothing;
  return null;
end;
$$;

drop trigger if exists items_create_quiz on public.items;
create trigger items_create_quiz
  after insert on public.items
  for each row when (new.type = 'quiz')
  execute function public.create_quiz_for_item();

drop trigger if exists quizzes_check_type on public.quizzes;
create trigger quizzes_check_type
  before insert or update of item_id on public.quizzes
  for each row execute function public.check_item_child_type('quiz');

-- Security definer: gọi quiz_settings_clean (không cấp cho client) cả khi admin update thẳng.
create or replace function public.check_quiz_row()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  new.settings := public.quiz_settings_clean(new.settings);
  return new;
end;
$$;

drop trigger if exists quizzes_check_settings on public.quizzes;
create trigger quizzes_check_settings
  before insert or update of settings on public.quizzes
  for each row execute function public.check_quiz_row();

drop trigger if exists quizzes_set_updated_at on public.quizzes;
create trigger quizzes_set_updated_at
  before update on public.quizzes
  for each row execute function public.set_updated_at();

create or replace function public.check_quiz_section_row()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  -- Chuyển phần sang quiz khác sẽ làm lệch questions.quiz_id.
  if tg_op = 'UPDATE' and new.quiz_id is distinct from old.quiz_id then
    raise exception 'section_quiz_immutable' using errcode = 'P0001';
  end if;
  if new.description is not null and new.description !~ '\S' then
    new.description := null;
  end if;
  return new;
end;
$$;

drop trigger if exists quiz_sections_check_row on public.quiz_sections;
create trigger quiz_sections_check_row
  before insert or update on public.quiz_sections
  for each row execute function public.check_quiz_section_row();

drop trigger if exists quiz_sections_set_updated_at on public.quiz_sections;
create trigger quiz_sections_set_updated_at
  before update on public.quiz_sections
  for each row execute function public.set_updated_at();

-- Ràng buộc kiểu câu (06 §4). Áp cho mọi đường ghi: RPC, import_quiz, update thẳng qua API.
-- Lỗi: invalid_question, detail = '<lý do> @ <khoá phần>#<số câu>'.
create or replace function public.check_question_row()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_quiz uuid;
  v_key text;
  v_reason text;
  v_ids text[];
  v_n int;
  v_atype text;
begin
  select s.quiz_id, s.key into v_quiz, v_key from public.quiz_sections s where s.id = new.section_id;
  if v_quiz is null then
    v_reason := 'section';
  elsif new.quiz_id is null then
    new.quiz_id := v_quiz;
  elsif new.quiz_id <> v_quiz then
    v_reason := 'section';
  end if;

  -- Chuẩn hoá: thẻ / cờ cắt khoảng trắng, bỏ trùng (giữ thứ tự); chuỗi rỗng thành null.
  new.tags := array(
    select d.t from (select btrim(u.t) as t, min(u.o) as o
                     from unnest(new.tags) with ordinality as u(t, o) group by btrim(u.t)) as d
    order by d.o);
  new.flags := array(
    select d.t from (select btrim(u.t) as t, min(u.o) as o
                     from unnest(new.flags) with ordinality as u(t, o) group by btrim(u.t)) as d
    order by d.o);
  if new.explanation_md is not null and new.explanation_md !~ '\S' then
    new.explanation_md := null;
  end if;
  new.source_ref := nullif(btrim(new.source_ref), '');
  new.lock_options := coalesce(new.lock_options, false);
  new.options := coalesce(new.options, '[]'::jsonb);

  if v_reason is not null then
    null;
  elsif new.type is null or new.type not in ('single', 'multiple', 'true_false', 'short_text') then
    v_reason := 'type';
  elsif new.number is null or new.number < 1 then
    v_reason := 'number';
  elsif new.stem_md is null or new.stem_md !~ '\S' or char_length(new.stem_md) > 5000 then
    v_reason := 'stem';
  elsif char_length(new.explanation_md) > 10000 then
    v_reason := 'explanation';
  elsif char_length(new.source_ref) > 200 then
    v_reason := 'source_ref';
  elsif new.difficulty is not null and new.difficulty not between 1 and 3 then
    v_reason := 'difficulty';
  elsif cardinality(new.tags) > 20
        or exists (select 1 from unnest(new.tags) as u(t)
                   where coalesce(u.t, '') !~ '\S' or char_length(u.t) > 50) then
    v_reason := 'tags';
  elsif cardinality(new.flags) > 20
        or exists (select 1 from unnest(new.flags) as u(t)
                   where coalesce(u.t, '') !~ '\S' or char_length(u.t) > 50) then
    v_reason := 'flags';
  elsif jsonb_typeof(new.options) <> 'array' then
    v_reason := 'options';
  elsif exists (select 1 from jsonb_array_elements(new.options) as a(e)
                where jsonb_typeof(a.e) <> 'object'
                   or jsonb_typeof(a.e -> 'id') is distinct from 'string'
                   or jsonb_typeof(a.e -> 'md') is distinct from 'string'
                   or (a.e ->> 'id') !~ '^[a-j]$'
                   or (a.e ->> 'md') !~ '\S'
                   or char_length(a.e ->> 'md') > 2000) then
    v_reason := 'options';
  else
    v_ids := array(select a.e ->> 'id'
                   from jsonb_array_elements(new.options) with ordinality as a(e, o) order by a.o);
    v_n := cardinality(v_ids);
    v_atype := coalesce(jsonb_typeof(new.answer), 'null');
    if v_n <> (select count(distinct u.id) from unnest(v_ids) as u(id)) then
      v_reason := 'option_ids';
    elsif new.type in ('single', 'multiple') and v_n not between 2 and 10 then
      v_reason := 'options_count';
    elsif new.type = 'true_false' and not (v_n = 2 and v_ids @> array['a', 'b']) then
      v_reason := 'options_count';
    elsif new.type = 'short_text' and v_n <> 0 then
      v_reason := 'options_count';
    elsif new.type in ('single', 'true_false') then
      if v_atype <> 'string' then
        v_reason := 'answer';
      elsif not ((new.answer #>> '{}') = any (v_ids)) then
        v_reason := 'answer';
      end if;
    elsif new.type = 'multiple' then
      if v_atype <> 'array' then
        v_reason := 'answer';
      elsif jsonb_array_length(new.answer) < 1
            or exists (select 1 from jsonb_array_elements(new.answer) as a(e)
                       where jsonb_typeof(a.e) <> 'string' or not ((a.e #>> '{}') = any (v_ids)))
            or jsonb_array_length(new.answer)
                 <> (select count(distinct a.e) from jsonb_array_elements(new.answer) as a(e)) then
        v_reason := 'answer';
      end if;
    else
      -- short_text
      if v_atype <> 'array' then
        v_reason := 'answer';
      elsif jsonb_array_length(new.answer) not between 1 and 20
            or exists (select 1 from jsonb_array_elements(new.answer) as a(e)
                       where jsonb_typeof(a.e) <> 'string'
                          or (a.e #>> '{}') !~ '\S'
                          or char_length(a.e #>> '{}') > 200) then
        v_reason := 'answer';
      end if;
    end if;
  end if;

  if v_reason is not null then
    -- Trigger chạy trước RLS WITH CHECK: người không sửa được quiz chỉ nhận forbidden, không
    -- được thấy khoá phần / lý do (không lộ dữ liệu quiz không xem được).
    if public.is_api_caller() and not public.can_edit_item(coalesce(v_quiz, new.quiz_id)) then
      raise exception 'forbidden' using errcode = '42501';
    end if;
    raise exception 'invalid_question' using errcode = 'P0001',
      detail = format('%s @ %s#%s', v_reason, coalesce(v_key, '?'), coalesce(new.number::text, '?'));
  end if;

  -- Chỉ giữ { id, md } của mỗi phương án.
  new.options := coalesce(
    (select jsonb_agg(jsonb_build_object('id', a.e ->> 'id', 'md', a.e ->> 'md') order by a.o)
     from jsonb_array_elements(new.options) with ordinality as a(e, o)),
    '[]'::jsonb);
  return new;
end;
$$;

-- Bỏ sort_order khỏi danh sách cột: sắp xếp lại không phải kiểm lại cả câu.
drop trigger if exists questions_check_row on public.questions;
create trigger questions_check_row
  before insert or update of quiz_id, section_id, number, type, stem_md, options, answer,
    explanation_md, lock_options, tags, difficulty, source_ref, flags
  on public.questions
  for each row execute function public.check_question_row();

drop trigger if exists questions_set_updated_at on public.questions;
create trigger questions_set_updated_at
  before update on public.questions
  for each row execute function public.set_updated_at();

-- Đếm lại question_count theo lệnh (statement-level, bảng chuyển tiếp): nhập 2000 câu chỉ đếm
-- một lần cho mỗi lệnh insert. Cập nhật quizzes cũng đẩy quizzes.updated_at (đánh dấu nội dung
-- đổi). Dùng cho cả questions và quiz_sections (cùng có cột quiz_id).
create or replace function public.refresh_quiz_counts()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    update public.quizzes q
    set question_count = (select count(*) from public.questions x where x.quiz_id = q.item_id)
    where q.item_id in (select n.quiz_id from new_rows n);
  elsif tg_op = 'DELETE' then
    update public.quizzes q
    set question_count = (select count(*) from public.questions x where x.quiz_id = q.item_id)
    where q.item_id in (select o.quiz_id from old_rows o);
  else
    update public.quizzes q
    set question_count = (select count(*) from public.questions x where x.quiz_id = q.item_id)
    where q.item_id in (select n.quiz_id from new_rows n union select o.quiz_id from old_rows o);
  end if;
  return null;
end;
$$;

drop trigger if exists questions_count_insert on public.questions;
create trigger questions_count_insert
  after insert on public.questions
  referencing new table as new_rows
  for each statement execute function public.refresh_quiz_counts();

drop trigger if exists questions_count_update on public.questions;
create trigger questions_count_update
  after update on public.questions
  referencing old table as old_rows new table as new_rows
  for each statement execute function public.refresh_quiz_counts();

drop trigger if exists questions_count_delete on public.questions;
create trigger questions_count_delete
  after delete on public.questions
  referencing old table as old_rows
  for each statement execute function public.refresh_quiz_counts();

drop trigger if exists quiz_sections_touch_insert on public.quiz_sections;
create trigger quiz_sections_touch_insert
  after insert on public.quiz_sections
  referencing new table as new_rows
  for each statement execute function public.refresh_quiz_counts();

drop trigger if exists quiz_sections_touch_update on public.quiz_sections;
create trigger quiz_sections_touch_update
  after update on public.quiz_sections
  referencing old table as old_rows new table as new_rows
  for each statement execute function public.refresh_quiz_counts();

drop trigger if exists quiz_sections_touch_delete on public.quiz_sections;
create trigger quiz_sections_touch_delete
  after delete on public.quiz_sections
  referencing old table as old_rows
  for each statement execute function public.refresh_quiz_counts();

-- Mục quiz tạo trước file này (nếu có) cũng cần dòng quizzes.
insert into public.quizzes (item_id)
select i.id from public.items i where i.type = 'quiz'
on conflict (item_id) do nothing;

-- RLS ---------------------------------------------------------------------------------

alter table public.quizzes enable row level security;
alter table public.quiz_sections enable row level security;
alter table public.questions enable row level security;

drop policy if exists quizzes_select on public.quizzes;
create policy quizzes_select on public.quizzes
  for select to anon, authenticated
  using (public.can_view_item(item_id));

-- Không có policy insert / delete: dòng quizzes do trigger tạo, xoá theo mục (cascade).
drop policy if exists quizzes_update on public.quizzes;
create policy quizzes_update on public.quizzes
  for update to authenticated
  using (public.can_edit_item(item_id))
  with check (public.can_edit_item(item_id));

drop policy if exists quiz_sections_select on public.quiz_sections;
create policy quiz_sections_select on public.quiz_sections
  for select to anon, authenticated
  using (public.can_view_item(quiz_id));

drop policy if exists quiz_sections_insert on public.quiz_sections;
create policy quiz_sections_insert on public.quiz_sections
  for insert to authenticated
  with check (public.can_edit_item(quiz_id));

drop policy if exists quiz_sections_update on public.quiz_sections;
create policy quiz_sections_update on public.quiz_sections
  for update to authenticated
  using (public.can_edit_item(quiz_id))
  with check (public.can_edit_item(quiz_id));

drop policy if exists quiz_sections_delete on public.quiz_sections;
create policy quiz_sections_delete on public.quiz_sections
  for delete to authenticated
  using (public.can_edit_item(quiz_id));

drop policy if exists questions_select on public.questions;
create policy questions_select on public.questions
  for select to anon, authenticated
  using (public.can_view_item(quiz_id));

drop policy if exists questions_insert on public.questions;
create policy questions_insert on public.questions
  for insert to authenticated
  with check (public.can_edit_item(quiz_id));

drop policy if exists questions_update on public.questions;
create policy questions_update on public.questions
  for update to authenticated
  using (public.can_edit_item(quiz_id))
  with check (public.can_edit_item(quiz_id));

drop policy if exists questions_delete on public.questions;
create policy questions_delete on public.questions
  for delete to authenticated
  using (public.can_edit_item(quiz_id));

-- Quyền bảng (RLS lọc dòng, grant lọc thao tác và cột).
revoke all on table public.quizzes from anon, authenticated;
grant select on table public.quizzes to anon, authenticated;
-- question_count, source chỉ trigger / RPC ghi.
grant update (settings, language) on table public.quizzes to authenticated;

revoke all on table public.quiz_sections from anon, authenticated;
grant select on table public.quiz_sections to anon, authenticated;
grant insert, update, delete on table public.quiz_sections to authenticated;

-- flags (cảnh báo lúc nhập, chỉ người soạn cần) không cấp select cho ai: người soạn đọc qua
-- get_quiz. Hệ quả: `select *` thẳng trên questions bị từ chối, phải liệt kê cột.
revoke all on table public.questions from anon, authenticated;
grant select (id, quiz_id, section_id, number, type, stem_md, options, answer, explanation_md,
              lock_options, tags, difficulty, source_ref, sort_order, created_at, updated_at)
  on table public.questions to anon, authenticated;
grant insert, update, delete on table public.questions to authenticated;

-- RPC: đọc ------------------------------------------------------------------------------

-- Cả quiz (QuizData trong src/features/quiz/types.ts). flags chỉ có với người sửa được.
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
               'answer', x.answer,
               'explanation_md', x.explanation_md,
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

-- SVQF v1 (07 §1): chữ cái theo vị trí phương án, true_false → boolean, bỏ trường null.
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

-- RPC: ghi ------------------------------------------------------------------------------

-- Gộp p_settings vào cài đặt hiện có (gửi cả object hay một phần đều được); trả cài đặt đầy đủ.
create or replace function public.save_quiz_settings(p_item_id uuid, p_settings jsonb)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_settings jsonb;
begin
  perform public.quiz_guard(p_item_id, true);
  if jsonb_typeof(p_settings) is distinct from 'object' then
    raise exception 'invalid_settings' using errcode = 'P0001', detail = 'not_object';
  end if;
  -- Trigger check_quiz_row kiểm.
  update public.quizzes q set settings = q.settings || p_settings
  where q.item_id = p_item_id
  returning q.settings into v_settings;
  return '{"modes": ["practice", "exam"], "defaultTimeMin": null, "defaultCount": null,
           "showExplanationInExam": false}'::jsonb || v_settings;
end;
$$;

-- p_section: { id?, key?, title, description? }. Không id = tạo (cuối danh sách; không key thì
-- sinh từ title). Có id = sửa các trường được gửi.
create or replace function public.save_section(p_item_id uuid, p_section jsonb)
returns uuid
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_id uuid;
  v_key text;
  v_title text;
  v_desc text;
begin
  perform public.quiz_guard(p_item_id, true);
  if jsonb_typeof(p_section) is distinct from 'object' then
    raise exception 'invalid_input' using errcode = '22023';
  end if;
  v_id := (p_section ->> 'id')::uuid;
  v_key := nullif(btrim(p_section ->> 'key'), '');
  v_title := btrim(p_section ->> 'title');
  v_desc := nullif(btrim(p_section ->> 'description'), '');

  if (v_id is null or p_section ? 'title')
     and (v_title is null or v_title = '' or char_length(v_title) > 200) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'title';
  end if;
  if char_length(v_desc) > 2000 then
    raise exception 'invalid_input' using errcode = '22023', detail = 'description';
  end if;
  if v_key is not null and v_key !~ '^[a-z0-9_-]{1,32}$' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'key';
  end if;
  if v_key is not null and exists (select 1 from public.quiz_sections s
                                   where s.quiz_id = p_item_id and s.key = v_key
                                     and s.id is distinct from v_id) then
    raise exception 'section_key_taken' using errcode = 'P0001';
  end if;

  if v_id is null then
    insert into public.quiz_sections (quiz_id, key, title, description, sort_order)
    values (p_item_id, coalesce(v_key, public.quiz_section_key(p_item_id, v_title)), v_title, v_desc,
            (select coalesce(max(s.sort_order), 0) + 10 from public.quiz_sections s
             where s.quiz_id = p_item_id))
    returning id into v_id;
  else
    update public.quiz_sections s
    set key = coalesce(v_key, s.key),
        title = case when p_section ? 'title' then v_title else s.title end,
        description = case when p_section ? 'description' then v_desc else s.description end
    where s.id = v_id and s.quiz_id = p_item_id;
    if not found then
      raise exception 'not_found' using errcode = 'P0001';
    end if;
  end if;
  return v_id;
end;
$$;

-- Xoá phần cùng mọi câu của nó.
create or replace function public.delete_section(p_section_id uuid)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_quiz uuid;
begin
  select s.quiz_id into v_quiz from public.quiz_sections s where s.id = p_section_id;
  if v_quiz is null then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  perform public.quiz_guard(v_quiz, true);
  delete from public.quiz_sections s where s.id = p_section_id;
end;
$$;

-- p_ids phải là đúng toàn bộ phần của quiz, theo thứ tự mới (như reorder_items).
create or replace function public.reorder_sections(p_item_id uuid, p_ids uuid[])
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
begin
  perform public.quiz_guard(p_item_id, true);
  if coalesce(cardinality(p_ids), 0) <> (select count(distinct x.id) from unnest(p_ids) as x(id))
     or exists (select 1 from unnest(p_ids) as x(id)
                where not exists (select 1 from public.quiz_sections s
                                  where s.id = x.id and s.quiz_id = p_item_id))
     or coalesce(cardinality(p_ids), 0) <> (select count(*) from public.quiz_sections s
                                            where s.quiz_id = p_item_id) then
    raise exception 'invalid_ids' using errcode = '22023';
  end if;
  update public.quiz_sections s set sort_order = (x.ord * 10)::int
  from unnest(p_ids) with ordinality as x(id, ord)
  where s.id = x.id and s.quiz_id = p_item_id;
end;
$$;

-- p_question: { id?, section_id, number?, type, stem_md, options, answer, explanation_md?,
-- lock_options?, tags?, difficulty?, source_ref?, flags? }.
-- Tạo: number trống = lớn nhất trong phần + 1; xếp cuối phần.
-- Sửa: chỉ đổi trường được gửi; đổi phần thì xếp cuối phần mới (number trống = max + 1).
create or replace function public.save_question(p_question jsonb)
returns uuid
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_id uuid;
  v_section uuid;
  v_quiz uuid;
  v_old public.questions%rowtype;
  v_number int;
  v_sort int;
begin
  if jsonb_typeof(p_question) is distinct from 'object' then
    raise exception 'invalid_input' using errcode = '22023';
  end if;
  v_id := (p_question ->> 'id')::uuid;
  v_section := (p_question ->> 'section_id')::uuid;
  if v_section is null and v_id is not null then
    select x.section_id into v_section from public.questions x where x.id = v_id;
  end if;
  select s.quiz_id into v_quiz from public.quiz_sections s where s.id = v_section;
  if v_quiz is null then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  perform public.quiz_guard(v_quiz, true);
  v_number := (p_question ->> 'number')::int;

  if v_id is not null then
    select * into v_old from public.questions x where x.id = v_id and x.quiz_id = v_quiz;
    if not found then
      raise exception 'not_found' using errcode = 'P0001';
    end if;
    if v_section <> v_old.section_id then
      select coalesce(v_number, coalesce(max(x.number), 0) + 1), coalesce(max(x.sort_order), 0) + 10
      into v_number, v_sort
      from public.questions x where x.section_id = v_section;
    else
      v_number := coalesce(v_number, v_old.number);
      v_sort := v_old.sort_order;
    end if;
    if exists (select 1 from public.questions x
               where x.section_id = v_section and x.number = v_number and x.id <> v_id) then
      raise exception 'number_conflict' using errcode = 'P0001', detail = v_number::text;
    end if;

    update public.questions x set
      section_id = v_section,
      number = v_number,
      sort_order = v_sort,
      type = case when p_question ? 'type' then p_question ->> 'type' else x.type end,
      stem_md = case when p_question ? 'stem_md' then p_question ->> 'stem_md' else x.stem_md end,
      options = case when p_question ? 'options'
                     then coalesce(nullif(p_question -> 'options', 'null'::jsonb), '[]'::jsonb)
                     else x.options end,
      answer = case when p_question ? 'answer' then p_question -> 'answer' else x.answer end,
      explanation_md = case when p_question ? 'explanation_md'
                            then p_question ->> 'explanation_md' else x.explanation_md end,
      lock_options = case when p_question ? 'lock_options'
                          then coalesce((p_question ->> 'lock_options')::boolean, false)
                          else x.lock_options end,
      tags = case when p_question ? 'tags'
                  then public.quiz_text_array(p_question -> 'tags') else x.tags end,
      difficulty = case when p_question ? 'difficulty'
                        then (p_question ->> 'difficulty')::smallint else x.difficulty end,
      source_ref = case when p_question ? 'source_ref'
                        then p_question ->> 'source_ref' else x.source_ref end,
      flags = case when p_question ? 'flags'
                   then public.quiz_text_array(p_question -> 'flags') else x.flags end
    where x.id = v_id;
  else
    select coalesce(v_number, coalesce(max(x.number), 0) + 1), coalesce(max(x.sort_order), 0) + 10
    into v_number, v_sort
    from public.questions x where x.section_id = v_section;
    if exists (select 1 from public.questions x
               where x.section_id = v_section and x.number = v_number) then
      raise exception 'number_conflict' using errcode = 'P0001', detail = v_number::text;
    end if;

    insert into public.questions (quiz_id, section_id, number, type, stem_md, options, answer,
                                  explanation_md, lock_options, tags, difficulty, source_ref,
                                  sort_order, flags)
    values (v_quiz, v_section, v_number, p_question ->> 'type', p_question ->> 'stem_md',
            coalesce(nullif(p_question -> 'options', 'null'::jsonb), '[]'::jsonb),
            p_question -> 'answer',
            p_question ->> 'explanation_md',
            coalesce((p_question ->> 'lock_options')::boolean, false),
            public.quiz_text_array(p_question -> 'tags'),
            (p_question ->> 'difficulty')::smallint,
            p_question ->> 'source_ref',
            v_sort,
            public.quiz_text_array(p_question -> 'flags'))
    returning id into v_id;
  end if;
  return v_id;
end;
$$;

-- Trả số câu đã xoá. Id không tồn tại thì bỏ qua (xoá lại lần hai không lỗi).
create or replace function public.delete_questions(p_ids uuid[])
returns int
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_quiz uuid;
  v_n int;
begin
  v_quiz := public.quiz_of_questions(p_ids, false);
  if v_quiz is null then
    return 0;
  end if;
  delete from public.questions x where x.id = any (p_ids) and x.quiz_id = v_quiz;
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

-- Chuyển câu sang phần khác cùng quiz: đánh số tiếp sau số lớn nhất của phần đích, giữ thứ tự
-- cũ, xếp cuối. Câu đã ở phần đích thì giữ nguyên. Trả số câu đã chuyển.
create or replace function public.move_questions(p_ids uuid[], p_section_id uuid)
returns int
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_quiz uuid;
  v_max_number int;
  v_max_sort int;
  v_n int;
begin
  select s.quiz_id into v_quiz from public.quiz_sections s where s.id = p_section_id;
  if v_quiz is null then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  perform public.quiz_guard(v_quiz, true);
  if exists (select 1 from unnest(p_ids) as i(id)
             where not exists (select 1 from public.questions x
                               where x.id = i.id and x.quiz_id = v_quiz)) then
    raise exception 'invalid_ids' using errcode = '22023';
  end if;

  select coalesce(max(x.number), 0), coalesce(max(x.sort_order), 0)
  into v_max_number, v_max_sort
  from public.questions x where x.section_id = p_section_id;

  update public.questions q
  set section_id = p_section_id,
      number = v_max_number + m.rn,
      sort_order = v_max_sort + m.rn * 10
  from (select x.id, (row_number() over (order by s.sort_order, s.key, x.sort_order, x.number))::int as rn
        from public.questions x
        join public.quiz_sections s on s.id = x.section_id
        where x.id = any (p_ids) and x.section_id <> p_section_id) as m
  where q.id = m.id;
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

-- p_ids phải là đúng toàn bộ câu của phần, theo thứ tự mới.
create or replace function public.reorder_questions(p_section_id uuid, p_ids uuid[])
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_quiz uuid;
begin
  select s.quiz_id into v_quiz from public.quiz_sections s where s.id = p_section_id;
  if v_quiz is null then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  perform public.quiz_guard(v_quiz, true);
  if coalesce(cardinality(p_ids), 0) <> (select count(distinct x.id) from unnest(p_ids) as x(id))
     or exists (select 1 from unnest(p_ids) as x(id)
                where not exists (select 1 from public.questions q
                                  where q.id = x.id and q.section_id = p_section_id))
     or coalesce(cardinality(p_ids), 0) <> (select count(*) from public.questions q
                                            where q.section_id = p_section_id) then
    raise exception 'invalid_ids' using errcode = '22023';
  end if;
  update public.questions q set sort_order = (x.ord * 10)::int
  from unnest(p_ids) with ordinality as x(id, ord)
  where q.id = x.id and q.section_id = p_section_id;
end;
$$;

-- Gỡ p_remove rồi thêm p_add (bỏ trùng, giữ thứ tự). Trả số câu đã cập nhật.
create or replace function public.set_question_tags(p_ids uuid[], p_add text[], p_remove text[])
returns int
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_quiz uuid;
  v_remove text[];
  v_n int;
begin
  v_quiz := public.quiz_of_questions(p_ids, true);
  if v_quiz is null then
    return 0;
  end if;
  -- Bỏ phần tử null / rỗng: null trong v_remove làm "= any" ra null và gỡ sạch thẻ.
  v_remove := array(select btrim(r.t) from unnest(coalesce(p_remove, '{}')) as r(t)
                    where btrim(r.t) <> '');
  update public.questions x
  set tags = array(
    select d.t from (
      select u.t, min(u.o) as o from (
        select a.t, a.o from unnest(x.tags) with ordinality as a(t, o)
        where not (a.t = any (v_remove))
        union all
        select btrim(b.t), 100000 + b.o from unnest(coalesce(p_add, '{}')) with ordinality as b(t, o)
        where btrim(b.t) <> ''
      ) as u
      group by u.t
    ) as d
    order by d.o)
  where x.id = any (p_ids) and x.quiz_id = v_quiz;
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

create or replace function public.clear_question_flags(p_ids uuid[])
returns int
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_quiz uuid;
  v_n int;
begin
  v_quiz := public.quiz_of_questions(p_ids, true);
  if v_quiz is null then
    return 0;
  end if;
  update public.questions x set flags = '{}' where x.id = any (p_ids) and x.quiz_id = v_quiz;
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

-- Nhập SVQF đã chuẩn hoá ở client (ImportPayload: id phương án a…j, đáp án là id). Cả lần nhập
-- là một transaction: một câu sai (trigger check_question_row) là huỷ hết.
-- p_mode:
--   append           phần ghép theo key (thiếu thì tạo cuối); câu thêm vào cuối phần; number
--                    trống = đánh số tiếp; number đã có trong phần = number_conflict (dán lại
--                    cùng lô thì báo lỗi rõ ràng).
--   replace_section  mỗi phần trong lô: câu trùng number được sửa tại chỗ (giữ id: tiến độ học
--                    bám theo id), câu mới được thêm, câu cũ không có trong lô bị xoá; cập nhật
--                    tiêu đề / mô tả phần. Phần không có trong lô giữ nguyên.
--   replace_all      như replace_section, và xoá phần (cùng câu) không có trong lô; thứ tự
--                    phần theo lô.
-- Trả { inserted, updated, deleted, sections_created }.
create or replace function public.import_quiz(p_item_id uuid, p_payload jsonb, p_mode text)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  c_max_questions constant int := 2000;
  c_max_sections constant int := 50;
  v_sections jsonb;
  v_sec jsonb;
  v_ord bigint;
  v_qs jsonb;
  v_key text;
  v_title text;
  v_desc text;
  v_section_id uuid;
  v_keys text[];
  v_nums int[];
  v_dup text;
  v_max_number int;
  v_max_sort int;
  v_cnt int;
  v_inserted int := 0;
  v_updated int := 0;
  v_deleted int := 0;
  v_created int := 0;
begin
  perform public.quiz_guard(p_item_id, true);
  if p_mode is null or p_mode not in ('append', 'replace_section', 'replace_all') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'mode';
  end if;
  if jsonb_typeof(p_payload) is distinct from 'object'
     or jsonb_typeof(p_payload -> 'sections') is distinct from 'array'
     or coalesce(jsonb_typeof(p_payload -> 'language'), 'null') not in ('null', 'string') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'payload';
  end if;
  v_sections := p_payload -> 'sections';
  if jsonb_array_length(v_sections) > c_max_sections then
    raise exception 'too_large' using errcode = 'P0001', detail = 'sections';
  end if;
  if jsonb_array_length(v_sections) = 0 then
    raise exception 'invalid_input' using errcode = '22023', detail = 'sections';
  end if;

  -- Hình dạng phần.
  if exists (select 1 from jsonb_array_elements(v_sections) as t(s)
             where jsonb_typeof(t.s) <> 'object'
                or jsonb_typeof(t.s -> 'key') is distinct from 'string'
                or jsonb_typeof(t.s -> 'title') is distinct from 'string'
                or coalesce(jsonb_typeof(t.s -> 'description'), 'null') not in ('null', 'string')
                or jsonb_typeof(t.s -> 'questions') is distinct from 'array') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'section';
  end if;
  if exists (select 1 from jsonb_array_elements(v_sections) as t(s)
             where (t.s ->> 'key') !~ '^[a-z0-9_-]{1,32}$'
                or char_length(btrim(t.s ->> 'title')) not between 1 and 200
                or coalesce(char_length(t.s ->> 'description'), 0) > 2000) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'section';
  end if;
  v_keys := array(select t.s ->> 'key' from jsonb_array_elements(v_sections) as t(s));
  if cardinality(v_keys) <> (select count(distinct k.k) from unnest(v_keys) as k(k)) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'duplicate_section_key';
  end if;
  if (select sum(jsonb_array_length(t.s -> 'questions')) from jsonb_array_elements(v_sections) as t(s))
       > c_max_questions then
    raise exception 'too_large' using errcode = 'P0001', detail = 'questions';
  end if;

  -- Hình dạng câu: object, number null hoặc số nguyên ≥ 1. Phần còn lại do trigger kiểm.
  if exists (select 1
             from jsonb_array_elements(v_sections) as t(s)
             cross join lateral jsonb_array_elements(t.s -> 'questions') as q(e)
             where jsonb_typeof(q.e) <> 'object'
                or coalesce(jsonb_typeof(q.e -> 'number'), 'null') not in ('null', 'number')) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'question';
  end if;
  if exists (select 1
             from jsonb_array_elements(v_sections) as t(s)
             cross join lateral jsonb_array_elements(t.s -> 'questions') as q(e)
             where jsonb_typeof(q.e -> 'number') = 'number'
               and (q.e ->> 'number') !~ '^[1-9][0-9]{0,8}$') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'number';
  end if;
  -- Trùng số trong cùng một phần của lô.
  select format('%s#%s', t.s ->> 'key', q.e ->> 'number') into v_dup
  from jsonb_array_elements(v_sections) as t(s)
  cross join lateral jsonb_array_elements(t.s -> 'questions') as q(e)
  where jsonb_typeof(q.e -> 'number') = 'number'
  group by t.s ->> 'key', q.e ->> 'number'
  having count(*) > 1
  limit 1;
  if v_dup is not null then
    raise exception 'number_conflict' using errcode = 'P0001', detail = v_dup;
  end if;

  if p_mode = 'replace_all' then
    select count(*) into v_cnt
    from public.questions x
    join public.quiz_sections s on s.id = x.section_id
    where s.quiz_id = p_item_id and not (s.key = any (v_keys));
    delete from public.quiz_sections s where s.quiz_id = p_item_id and not (s.key = any (v_keys));
    v_deleted := v_deleted + v_cnt;
  end if;

  for v_sec, v_ord in
    select t.s, t.o from jsonb_array_elements(v_sections) with ordinality as t(s, o)
  loop
    v_key := v_sec ->> 'key';
    v_title := btrim(v_sec ->> 'title');
    v_desc := nullif(btrim(v_sec ->> 'description'), '');
    v_qs := v_sec -> 'questions';

    select s.id into v_section_id
    from public.quiz_sections s where s.quiz_id = p_item_id and s.key = v_key;
    if v_section_id is null then
      insert into public.quiz_sections (quiz_id, key, title, description, sort_order)
      values (p_item_id, v_key, v_title, v_desc,
              case when p_mode = 'replace_all' then (v_ord * 10)::int
                   else (select coalesce(max(s.sort_order), 0) + 10 from public.quiz_sections s
                         where s.quiz_id = p_item_id) end)
      returning id into v_section_id;
      v_created := v_created + 1;
    elsif p_mode <> 'append' then
      update public.quiz_sections s
      set title = v_title,
          description = v_desc,
          sort_order = case when p_mode = 'replace_all' then (v_ord * 10)::int else s.sort_order end
      where s.id = v_section_id;
    end if;

    v_nums := array(select (q.e ->> 'number')::int from jsonb_array_elements(v_qs) as q(e)
                    where jsonb_typeof(q.e -> 'number') = 'number');

    if p_mode = 'append' then
      select x.number::text into v_dup
      from public.questions x
      where x.section_id = v_section_id and x.number = any (v_nums)
      order by x.number
      limit 1;
      if v_dup is not null then
        raise exception 'number_conflict' using errcode = 'P0001',
          detail = format('%s#%s', v_key, v_dup);
      end if;
      select coalesce(max(x.sort_order), 0) into v_max_sort
      from public.questions x where x.section_id = v_section_id;
    else
      delete from public.questions x
      where x.section_id = v_section_id and not (x.number = any (v_nums));
      get diagnostics v_cnt = row_count;
      v_deleted := v_deleted + v_cnt;

      -- Sửa tại chỗ (giữ id) câu trùng số.
      update public.questions x
      set type = q.e ->> 'type',
          stem_md = q.e ->> 'stem_md',
          options = coalesce(nullif(q.e -> 'options', 'null'::jsonb), '[]'::jsonb),
          answer = q.e -> 'answer',
          explanation_md = q.e ->> 'explanation_md',
          lock_options = coalesce((q.e ->> 'lock_options')::boolean, false),
          tags = public.quiz_text_array(q.e -> 'tags'),
          difficulty = (q.e ->> 'difficulty')::smallint,
          source_ref = q.e ->> 'source_ref',
          flags = public.quiz_text_array(q.e -> 'flags'),
          sort_order = (q.o * 10)::int
      from jsonb_array_elements(v_qs) with ordinality as q(e, o)
      where x.section_id = v_section_id
        and jsonb_typeof(q.e -> 'number') = 'number'
        and x.number = (q.e ->> 'number')::int;
      get diagnostics v_cnt = row_count;
      v_updated := v_updated + v_cnt;
      v_max_sort := 0;
    end if;

    select greatest(coalesce(max(x.number), 0),
                    coalesce((select max(n.n) from unnest(v_nums) as n(n)), 0))
    into v_max_number
    from public.questions x where x.section_id = v_section_id;

    insert into public.questions (quiz_id, section_id, number, type, stem_md, options, answer,
                                  explanation_md, lock_options, tags, difficulty, source_ref,
                                  sort_order, flags)
    select p_item_id, v_section_id,
           coalesce((q.e ->> 'number')::int,
                    v_max_number + (sum(case when jsonb_typeof(q.e -> 'number') = 'number' then 0 else 1 end)
                                      over (order by q.o))::int),
           q.e ->> 'type',
           q.e ->> 'stem_md',
           coalesce(nullif(q.e -> 'options', 'null'::jsonb), '[]'::jsonb),
           q.e -> 'answer',
           q.e ->> 'explanation_md',
           coalesce((q.e ->> 'lock_options')::boolean, false),
           public.quiz_text_array(q.e -> 'tags'),
           (q.e ->> 'difficulty')::smallint,
           q.e ->> 'source_ref',
           (v_max_sort + q.o * 10)::int,
           public.quiz_text_array(q.e -> 'flags')
    from jsonb_array_elements(v_qs) with ordinality as q(e, o)
    where jsonb_typeof(q.e -> 'number') is distinct from 'number'
       or not exists (select 1 from public.questions x
                      where x.section_id = v_section_id and x.number = (q.e ->> 'number')::int);
    get diagnostics v_cnt = row_count;
    v_inserted := v_inserted + v_cnt;
  end loop;

  update public.quizzes q
  set source = jsonb_build_object('format', 'svqf', 'version', 1, 'importedAt', now()),
      language = coalesce(nullif(btrim(p_payload ->> 'language'), ''), q.language)
  where q.item_id = p_item_id;

  return jsonb_build_object('inserted', v_inserted, 'updated', v_updated, 'deleted', v_deleted,
                            'sections_created', v_created);
end;
$$;

-- Quyền hàm ---------------------------------------------------------------------------

revoke all on function public.quiz_settings_clean(jsonb) from public, anon, authenticated;
revoke all on function public.quiz_text_array(jsonb) from public, anon, authenticated;
revoke all on function public.quiz_section_key(uuid, text) from public, anon, authenticated;
revoke all on function public.quiz_guard(uuid, boolean) from public, anon, authenticated;
revoke all on function public.quiz_of_questions(uuid[], boolean) from public, anon, authenticated;
revoke all on function public.create_quiz_for_item() from public, anon, authenticated;
revoke all on function public.check_quiz_row() from public, anon, authenticated;
revoke all on function public.check_quiz_section_row() from public, anon, authenticated;
revoke all on function public.check_question_row() from public, anon, authenticated;
revoke all on function public.refresh_quiz_counts() from public, anon, authenticated;
revoke all on function public.get_quiz(uuid) from public, anon, authenticated;
revoke all on function public.export_quiz(uuid) from public, anon, authenticated;
revoke all on function public.save_quiz_settings(uuid, jsonb) from public, anon, authenticated;
revoke all on function public.save_section(uuid, jsonb) from public, anon, authenticated;
revoke all on function public.delete_section(uuid) from public, anon, authenticated;
revoke all on function public.reorder_sections(uuid, uuid[]) from public, anon, authenticated;
revoke all on function public.save_question(jsonb) from public, anon, authenticated;
revoke all on function public.delete_questions(uuid[]) from public, anon, authenticated;
revoke all on function public.move_questions(uuid[], uuid) from public, anon, authenticated;
revoke all on function public.reorder_questions(uuid, uuid[]) from public, anon, authenticated;
revoke all on function public.set_question_tags(uuid[], text[], text[]) from public, anon, authenticated;
revoke all on function public.clear_question_flags(uuid[]) from public, anon, authenticated;
revoke all on function public.import_quiz(uuid, jsonb, text) from public, anon, authenticated;

grant execute on function public.get_quiz(uuid) to anon, authenticated;
grant execute on function public.export_quiz(uuid) to anon, authenticated;
grant execute on function public.save_quiz_settings(uuid, jsonb) to authenticated;
grant execute on function public.save_section(uuid, jsonb) to authenticated;
grant execute on function public.delete_section(uuid) to authenticated;
grant execute on function public.reorder_sections(uuid, uuid[]) to authenticated;
grant execute on function public.save_question(jsonb) to authenticated;
grant execute on function public.delete_questions(uuid[]) to authenticated;
grant execute on function public.move_questions(uuid[], uuid) to authenticated;
grant execute on function public.reorder_questions(uuid, uuid[]) to authenticated;
grant execute on function public.set_question_tags(uuid[], text[], text[]) to authenticated;
grant execute on function public.clear_question_flags(uuid[]) to authenticated;
grant execute on function public.import_quiz(uuid, jsonb, text) to authenticated;

-- Ghi sổ ------------------------------------------------------------------------------

insert into public.app_migrations (id) values ('007_quizzes') on conflict (id) do nothing;

-- 023_exam_grading.sql · Chấm bài thi phía server (batch E bước 1, D-51 thay D-07)
--
-- Làm gì:     quiz có chế độ lấy từ settings.modes (chỉ thi / chỉ luyện tập / cả hai, mặc định cả
--             hai). "Quiz kín" = không cho luyện tập. Thi: trình duyệt nhận đề KHÔNG đáp án
--             (get_quiz_content mode questions), mở phiên exam_sessions (start_exam; khách: bí mật
--             64 hex do trình duyệt sinh, server chỉ giữ sha256), nộp bằng submit_exam (≤ 500 câu
--             mỗi lần; lưu nháp không trả điểm), server chấm bằng progress_grade (013, giữ khớp bộ
--             mẫu chấm). Sau khi nộp: công tắc showExplanationInExam bật → đáp án + lời giải của MỌI
--             câu trong lần nộp (kể cả câu bỏ trống, chủ dự án chốt 2026-12-21); tắt → chỉ điểm và
--             lựa chọn của mình, không đúng / sai từng câu. Công tắc đọc lúc xem (get_exam_review,
--             my_revealed_answers). Câu nhúng tham chiếu chấm bằng check_embedded_answers.
--             Bảng question_asset_refs (trigger duy trì): ảnh nằm ở đề, phương án hay lời giải.
--             Giới hạn trong exam_rate (khoá = sha256(muối ngày || danh tính || phụ), IPv6 theo /48):
--             khách (không phải is_account) mở tối đa 10 phiên thi mỗi mạng trong 24 giờ trượt, mọi
--             quiz cộng chung (chủ dự án chốt 2026-12-22). Job dọn prune_exam_data chạy mỗi giờ: xoá
--             mọi phiên khách (đã nộp hay chưa) 12 giờ sau khi tạo; phiên tài khoản chỉ xoá phiên dở
--             bị bỏ > 30 ngày.
--             Đóng mọi đường lộ đáp án của quiz kín ngay ở bước 1: thu quyền đọc cột
--             questions.answer / explanation_md; get_quiz / get_embedded_questions không trả đáp án
--             quiz kín cho người không sửa được; export_quiz từ chối; submit_attempt từ chối chế độ
--             không được phép (forbidden + detail, hàng đợi cũ của frontend bỏ được, không kẹt).
--             Quiz kín không ghi question_stats, không có câu sai / ôn tập (trả rỗng, không lỗi).
-- Chạy trước: 022_lockdown.
-- Chạy lại:   an toàn (create … if not exists, create or replace, drop trigger if exists,
--             cron.schedule cùng tên).
-- Tương thích ngược (D-19): frontend đang chạy không đọc thẳng bảng questions (chỉ get_quiz /
--             export_quiz) nên thu quyền cột vô hình với nó; thay đổi của get_quiz / export_quiz /
--             nhúng chỉ đụng quiz kín (prod chưa có quiz kín); submit_attempt từ chối bằng forbidden
--             (có trong PERMANENT_CODES của outbox cũ); SRS / câu sai trả ít hơn, không lỗi; bảng /
--             RPC / khoá JSON mới đều là thêm vào. get_quiz đổi sang volatile (ghi ops_touch).
--
-- Đặc tả: docs/project/baseline/12-decisions.md D-51, D-52; 04-access-control.md;
--         06-data-model.md; 10-security-and-privacy.md (T8: điểm tổng vẫn là "máy dò" khi tắt).
--
-- Mã lỗi: not_found (P0001), forbidden (42501; detail ∈ mode_not_allowed:practice,
-- mode_not_allowed:exam, exam_server_only, accounts_only, secret_quiz), rate_limited (P0001,
-- detail = số giây tới khi thử lại được), invalid_input (22023, detail = trường), too_large
-- (P0001, detail = trường), expired (P0001: phiên mở quá 7 ngày), not_submitted (P0001).

-- Bảng --------------------------------------------------------------------------------

-- Ảnh mà mỗi câu tham chiếu (asset:tên), theo phần: đề / phương án / lời giải. Trigger trên
-- questions duy trì; xoá câu thì xoá theo (khoá ngoại cascade).
create table if not exists public.question_asset_refs (
  question_id uuid not null references public.questions (id) on delete cascade,
  quiz_id uuid not null,
  name text not null check (char_length(name) between 1 and 200),
  part text not null check (part in ('stem', 'option', 'explanation')),
  primary key (question_id, name, part)
);

create index if not exists question_asset_refs_quiz_idx
  on public.question_asset_refs (quiz_id, name);

comment on table public.question_asset_refs is
  'Ảnh asset: mà câu hỏi tham chiếu theo phần (023, D-52). Trigger duy trì; không client nào đọc.';

-- Phiên thi. user_id null = khách (xác thực bằng bí mật, chỉ lưu sha256).
create table if not exists public.exam_sessions (
  id uuid primary key default gen_random_uuid(),
  quiz_id uuid not null references public.quizzes (item_id) on delete cascade,
  user_id uuid references public.profiles (id) on delete cascade,
  secret_hash bytea unique check (secret_hash is null or octet_length(secret_hash) = 32),
  client_id uuid,
  question_ids uuid[] not null check (cardinality(question_ids) between 1 and 2000),
  -- { "<id câu>": lựa chọn } (chuỗi, mảng chuỗi hoặc null; thu gọn bằng exam_compact_choice).
  -- Nộp xong thì làm rỗng (lựa chọn đã nằm trong results), không giữ hai bản.
  choices jsonb not null default '{}'::jsonb check (jsonb_typeof(choices) = 'object'),
  config jsonb not null default '{}'::jsonb
    check (jsonb_typeof(config) = 'object' and octet_length(config::text) <= 4096),
  time_limit_s int check (time_limit_s between 60 and 36000),
  started_at timestamptz not null default now(),
  deadline_at timestamptz,
  -- Phiên tạo muộn lúc nộp (làm offline): started_at do trình duyệt báo, không kiểm được.
  time_unverified boolean not null default false,
  saves int not null default 0 check (saves >= 0),
  submitted_at timestamptz,
  late boolean not null default false,
  duration_s int check (duration_s between 0 and 604800),
  -- [{ q, c, ok }] theo thứ tự question_ids (câu đã xoá lúc nộp thì không có).
  results jsonb check (results is null or jsonb_typeof(results) = 'array'),
  correct int not null default 0 check (correct >= 0),
  wrong int not null default 0 check (wrong >= 0),
  blank int not null default 0 check (blank >= 0),
  total int not null default 0 check (total >= 0),
  attempt_id uuid references public.attempts (id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check ((user_id is null) <> (secret_hash is null)),
  check ((submitted_at is null) = (results is null)),
  check (user_id is null or client_id is not null),
  check (correct + wrong + blank = total)
);

-- Bản nháp trước của file này (chỉ từng chạy trên stack thử, chưa lên prod) có cột net_key để
-- đếm phiên dở theo mạng; trần đó đã bỏ (2026-12-22). Cài mới: không làm gì.
alter table public.exam_sessions drop column if exists net_key;

create unique index if not exists exam_sessions_user_client_key
  on public.exam_sessions (user_id, client_id)
  where user_id is not null and client_id is not null;
create index if not exists exam_sessions_user_quiz_idx
  on public.exam_sessions (user_id, quiz_id, created_at desc);
create index if not exists exam_sessions_quiz_idx on public.exam_sessions (quiz_id, submitted_at);
create index if not exists exam_sessions_open_idx on public.exam_sessions (created_at)
  where submitted_at is null;
create index if not exists exam_sessions_guest_idx on public.exam_sessions (created_at)
  where user_id is null;
create index if not exists exam_sessions_attempt_idx on public.exam_sessions (attempt_id)
  where attempt_id is not null;

comment on table public.exam_sessions is
  'Phiên thi chấm ở server (023, D-51). Không client nào đọc thẳng: start_exam / submit_exam / get_exam_review.';

drop trigger if exists exam_sessions_set_updated_at on public.exam_sessions;
create trigger exam_sessions_set_updated_at
  before update on public.exam_sessions
  for each row execute function public.set_updated_at();

-- Bộ đếm giới hạn theo cửa sổ thời gian (guest_net_24h: thùng mỗi giờ, cộng 24 thùng gần nhất).
-- Không bao giờ xoá theo yêu cầu người dùng (delete_my_progress không đụng tới); chỉ
-- prune_exam_data xoá theo tuổi (> 2 ngày).
create table if not exists public.exam_rate (
  scope text not null,
  key bytea not null,
  window_start timestamptz not null,
  n int not null default 0 check (n >= 0),
  primary key (scope, key, window_start)
);

-- Ràng buộc tên phạm vi đặt riêng (drop + add) để chạy lại file vẫn cập nhật được danh sách.
-- Bộ đếm của phạm vi đã bỏ (bản nháp trước, chỉ ở stack thử) không còn ý nghĩa: xoá trước khi
-- thêm lại ràng buộc. Cài mới: bảng rỗng, không làm gì.
alter table public.exam_rate drop constraint if exists exam_rate_scope_check;
delete from public.exam_rate
where scope not in ('user_min', 'quiz_user', 'quiz_user_sub', 'guest_net_24h');
alter table public.exam_rate add constraint exam_rate_scope_check
  check (scope in ('user_min', 'quiz_user', 'quiz_user_sub', 'guest_net_24h'));

create index if not exists exam_rate_window_idx on public.exam_rate (window_start);

comment on table public.exam_rate is
  'Bộ đếm giới hạn thi (023, D-51): khoá sha256(muối ngày || danh tính || phụ). Job prune_exam_data giữ 2 ngày.';

alter table public.question_asset_refs enable row level security;
alter table public.exam_sessions enable row level security;
alter table public.exam_rate enable row level security;

revoke all on table public.question_asset_refs from public, anon, authenticated;
revoke all on table public.exam_sessions from public, anon, authenticated;
revoke all on table public.exam_rate from public, anon, authenticated;

-- Cài đặt quiz: thêm examAccountsOnly -------------------------------------------------------

-- Thân mới nhất (007) + khoá examAccountsOnly (boolean; null = bỏ khoá, quay về mặc định theo
-- chế độ, vì save_quiz_settings gộp bằng ||). Khoá lạ vẫn bị từ chối.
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
    elsif v_key in ('showExplanationInExam', 'examAccountsOnly') then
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

-- Hàm phụ: chế độ quiz (không cấp cho client) -----------------------------------------------

-- settings.modes (đã kiểm bởi quiz_settings_clean); không có = cả hai.
create or replace function public.quiz_modes(p_settings jsonb)
returns text[]
language sql
immutable
set search_path = ''
as $$
  select case
    when jsonb_typeof(p_settings -> 'modes') = 'array' and jsonb_array_length(p_settings -> 'modes') > 0
      then array(select m.e from jsonb_array_elements_text(p_settings -> 'modes') as m(e))
    else array['practice', 'exam']
  end;
$$;

create or replace function public.quiz_allows(p_quiz_id uuid, p_mode text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((select p_mode = any (public.quiz_modes(q.settings))
                   from public.quizzes q where q.item_id = p_quiz_id), false);
$$;

-- Quiz kín = không cho luyện tập (chỉ thi; mọi đề PDF mặc định). Không có quiz → true.
create or replace function public.quiz_is_secret(p_quiz_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select not public.quiz_allows(p_quiz_id, 'practice');
$$;

-- Công tắc "sau khi nộp: cho xem đáp án và giải thích" (mặc định tắt). Đọc lúc xem.
create or replace function public.quiz_reveal(p_quiz_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((select (q.settings ->> 'showExplanationInExam')::boolean
                   from public.quizzes q where q.item_id = p_quiz_id), false);
$$;

-- Khách được thi không. examAccountsOnly ghi rõ thì theo nó; không ghi thì quiz kín (chỉ thi,
-- đề PDF) mặc định chỉ tài khoản, quiz cho luyện tập mặc định mở cho khách (chủ dự án chốt
-- 2026-12-21).
create or replace function public.quiz_guest_allowed(p_quiz_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((
    select case
      when jsonb_typeof(q.settings -> 'examAccountsOnly') = 'boolean'
        then not (q.settings ->> 'examAccountsOnly')::boolean
      else 'practice' = any (public.quiz_modes(q.settings))
    end
    from public.quizzes q where q.item_id = p_quiz_id), false);
$$;

-- Hàm phụ: ảnh của câu hỏi ------------------------------------------------------------------

-- Tên ảnh mà các câu của quiz tham chiếu ở các phần p_parts (p_question_ids null = mọi câu).
create or replace function public.quiz_asset_names(p_quiz_id uuid, p_parts text[],
                                                   p_question_ids uuid[] default null)
returns text[]
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(array_agg(distinct r.name), '{}')
  from public.question_asset_refs r
  where r.quiz_id = p_quiz_id
    and r.part = any (p_parts)
    and (p_question_ids is null or r.question_id = any (p_question_ids));
$$;

-- Dòng assets (cùng không gian với quiz) của các tên đã cho, như get_lesson (009): dùng chung,
-- gắn với chính quiz, hoặc gắn với mục khác mà người gọi xem được.
create or replace function public.quiz_assets_json(p_quiz_id uuid, p_names text[])
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'name', a.name, 'storage_path', a.storage_path, 'mime', a.mime,
           'width', a.width, 'height', a.height)
         order by a.name), '[]'::jsonb)
  from public.items i
  join public.assets a on a.space_id = i.space_id
  where i.id = p_quiz_id
    and cardinality(p_names) > 0
    and a.name = any (p_names)
    and (a.item_id is null or a.item_id = p_quiz_id or public.can_view_item(a.item_id));
$$;

-- File đề PDF của quiz (item_files; 024 mới cho phép dòng của quiz). Không có → null.
create or replace function public.quiz_paper_json(p_quiz_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select (select jsonb_build_object(
                   'storage_path', f.storage_path, 'original_name', f.original_name,
                   'size_bytes', f.size_bytes, 'page_count', f.page_count,
                   'allow_download', f.allow_download)
          from public.item_files f where f.item_id = p_quiz_id);
$$;

-- Duy trì question_asset_refs. Statement-level với bảng chuyển tiếp: nhập 2000 câu là một lần.
-- Sửa thứ tự / thẻ (không đổi chữ) thì không làm gì.
create or replace function public.questions_sync_asset_refs()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' then
    delete from public.question_asset_refs r
    using new_rows n
    join old_rows o on o.id = n.id
    where r.question_id = n.id
      and (n.stem_md is distinct from o.stem_md
           or n.options is distinct from o.options
           or n.explanation_md is distinct from o.explanation_md
           or n.quiz_id is distinct from o.quiz_id);
    insert into public.question_asset_refs (question_id, quiz_id, name, part)
    select n.id, n.quiz_id, u.name, u.part
    from new_rows n
    join old_rows o on o.id = n.id
    cross join lateral (
      select unnest(public.markdown_asset_refs(n.stem_md)) as name, 'stem' as part
      union
      select unnest(public.markdown_asset_refs(
               (select string_agg(a.e ->> 'md', chr(10)) from jsonb_array_elements(n.options) as a(e)))),
             'option'
      union
      select unnest(public.markdown_asset_refs(n.explanation_md)), 'explanation'
    ) as u
    where n.stem_md is distinct from o.stem_md
       or n.options is distinct from o.options
       or n.explanation_md is distinct from o.explanation_md
       or n.quiz_id is distinct from o.quiz_id
    on conflict do nothing;
  else
    insert into public.question_asset_refs (question_id, quiz_id, name, part)
    select n.id, n.quiz_id, u.name, u.part
    from new_rows n
    cross join lateral (
      select unnest(public.markdown_asset_refs(n.stem_md)) as name, 'stem' as part
      union
      select unnest(public.markdown_asset_refs(
               (select string_agg(a.e ->> 'md', chr(10)) from jsonb_array_elements(n.options) as a(e)))),
             'option'
      union
      select unnest(public.markdown_asset_refs(n.explanation_md)), 'explanation'
    ) as u
    on conflict do nothing;
  end if;
  return null;
end;
$$;

drop trigger if exists questions_asset_refs_insert on public.questions;
create trigger questions_asset_refs_insert
  after insert on public.questions
  referencing new table as new_rows
  for each statement execute function public.questions_sync_asset_refs();

drop trigger if exists questions_asset_refs_update on public.questions;
create trigger questions_asset_refs_update
  after update on public.questions
  referencing old table as old_rows new table as new_rows
  for each statement execute function public.questions_sync_asset_refs();

-- Câu đã có từ trước.
insert into public.question_asset_refs (question_id, quiz_id, name, part)
select x.id, x.quiz_id, u.name, u.part
from public.questions x
cross join lateral (
  select unnest(public.markdown_asset_refs(x.stem_md)) as name, 'stem' as part
  union
  select unnest(public.markdown_asset_refs(
           (select string_agg(a.e ->> 'md', chr(10)) from jsonb_array_elements(x.options) as a(e)))),
         'option'
  union
  select unnest(public.markdown_asset_refs(x.explanation_md)), 'explanation'
) as u
on conflict do nothing;

-- Hàm phụ: nội dung quiz --------------------------------------------------------------------

-- Hình dạng get_quiz + answers_included + has_explanation + assets + paper + exam_accounts_only
-- (giá trị khách có bị chặn thi đang dùng; settings chỉ chứa khoá đã lưu: examAccountsOnly không
-- ghi thì không có, để trình soạn phân biệt "chưa đặt" với "đặt"). p_mode: questions
-- (không đáp án / giải thích; ảnh của đề + phương án), practice (đủ; flags rỗng), edit (đủ +
-- flags). Người gọi đã kiểm quyền.
create or replace function public.quiz_payload(p_item_id uuid, p_mode text)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_full boolean := p_mode in ('practice', 'edit');
  v_flags boolean := p_mode = 'edit';
  v_result jsonb;
begin
  select jsonb_build_object(
    'item_id', q.item_id,
    'language', q.language,
    'settings', '{"modes": ["practice", "exam"], "defaultTimeMin": null, "defaultCount": null,
                  "showExplanationInExam": false}'::jsonb || q.settings,
    'exam_accounts_only', not public.quiz_guest_allowed(q.item_id),
    'question_count', q.question_count,
    'updated_at', q.updated_at,
    'answers_included', v_full,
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
               'answer', case when v_full then x.answer end,
               'explanation_md', case when v_full then x.explanation_md end,
               'has_explanation', x.explanation_md is not null,
               'lock_options', x.lock_options,
               'tags', to_jsonb(x.tags),
               'difficulty', x.difficulty,
               'source_ref', x.source_ref,
               'sort_order', x.sort_order,
               'flags', case when v_flags then to_jsonb(x.flags) else '[]'::jsonb end)
             order by s.sort_order, s.key, x.sort_order, x.number)
      from public.questions x
      join public.quiz_sections s on s.id = x.section_id
      where x.quiz_id = q.item_id), '[]'::jsonb),
    'assets', public.quiz_assets_json(q.item_id, public.quiz_asset_names(q.item_id,
                case when v_full then array['stem', 'option', 'explanation']
                     else array['stem', 'option'] end)),
    'paper', public.quiz_paper_json(q.item_id)
  ) into v_result
  from public.quizzes q
  where q.item_id = p_item_id;
  return v_result;
end;
$$;

-- Hàm phụ: giới hạn ---------------------------------------------------------------------------

-- Nguồn duy nhất của các con số. Mục có window_s / limit là phạm vi đếm trong exam_rate.
-- Tài khoản: user_min (mọi quiz), quiz_user / quiz_user_sub (quiz kín, đếm lúc mở phiên để báo
-- sớm và lúc nộp để bảo đảm trần lượt chấm trong một ngày UTC, kể cả phiên mở từ hôm trước).
-- Khách: guest_net_24h là trần DUY NHẤT: 10 phiên mỗi mạng (IPv4 nguyên địa chỉ, IPv6 theo /48;
-- không có IP thì chung một thùng 'noip') trong 24 giờ trượt (thùng bucket_s, cộng các thùng
-- trong window_s), mọi quiz cộng chung, kể cả phiên tạo muộn lúc nộp. Một lớp học sau một IP nên
-- dùng tài khoản. guest_keep_h: phiên khách (đã nộp hay chưa) bị prune_exam_data xoá sau từng
-- ấy giờ kể từ lúc tạo. guest_choices_bytes: dung lượng lựa chọn tối đa của một phiên khách.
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
    "embed_answers": 50
  }'::jsonb;
$$;

-- Header của PostgREST (request.headers); hỏng / không có → {}.
create or replace function public.exam_headers()
returns jsonb
language plpgsql
stable
set search_path = ''
as $$
declare
  v jsonb;
begin
  v := coalesce(nullif(current_setting('request.headers', true), '')::jsonb, '{}'::jsonb);
  if jsonb_typeof(v) <> 'object' then
    return '{}'::jsonb;
  end if;
  return v;
exception when others then
  return '{}'::jsonb;
end;
$$;

-- Khoá mạng của khách: như view_client_ip (021) nhưng IPv6 theo /48 (một nhà mạng cấp cả /48
-- cho một khách hàng; đổi /64 không vượt được trần). Không có IP → null (thùng noip).
create or replace function public.exam_client_net(p_headers jsonb)
returns text
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_cf text := nullif(btrim(coalesce(p_headers ->> 'cf-connecting-ip', '')), '');
  v_hops text[];
  v_hop inet;
  v inet;
begin
  if v_cf is not null then
    v := public.view_parse_ip(v_cf);
  else
    v_hops := string_to_array(coalesce(p_headers ->> 'x-forwarded-for', ''), ',');
    for i in reverse coalesce(array_length(v_hops, 1), 0) .. 1 loop
      v_hop := public.view_parse_ip(btrim(v_hops[i]));
      exit when v_hop is null;
      if not public.view_ip_internal(v_hop) then
        v := v_hop;
        exit;
      end if;
    end loop;
  end if;
  if v is null then
    return null;
  elsif family(v) = 4 then
    return host(v);
  end if;
  return host(network(set_masklen(v, 48))) || '/48';
end;
$$;

-- Khoá đếm = sha256(muối của ngày UTC p_day || 'exam' || danh tính || phụ). Muối dùng chung với
-- thống kê lượt xem (021, tạo lười như record_view, job 021b xoá muối của các ngày trước hôm nay).
-- p_day = ngày mai chỉ dùng cho guest_net_24h (xem exam_rate_hit_rolling).
create or replace function public.exam_rate_key_day(p_day date, p_ident text, p_extra text)
returns bytea
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_day date := p_day;
  v_salt bytea;
begin
  insert into public.view_salts (day, salt)
  values (v_day, decode(replace(pg_catalog.gen_random_uuid()::text, '-', '')
                        || replace(pg_catalog.gen_random_uuid()::text, '-', ''), 'hex'))
  on conflict (day) do nothing;
  select s.salt into v_salt from public.view_salts s where s.day = v_day;
  return pg_catalog.sha256(v_salt || convert_to(
    'exam' || chr(10) || coalesce(p_ident, '') || chr(10) || coalesce(p_extra, ''), 'UTF8'));
end;
$$;

-- Khoá đếm với muối của hôm nay (ngày UTC).
create or replace function public.exam_rate_key(p_ident text, p_extra text)
returns bytea
language sql
volatile
security definer
set search_path = ''
as $$
  select public.exam_rate_key_day((now() at time zone 'utc')::date, p_ident, p_extra);
$$;

-- Cộng một lần vào cửa sổ hiện tại của phạm vi; quá trần → rate_limited (detail = số giây tới
-- hết cửa sổ). raise huỷ cả lần gọi nên lần bị từ chối không làm tăng bộ đếm.
create or replace function public.exam_rate_hit(p_scope text, p_key bytea)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_cfg jsonb := public.exam_limits() -> p_scope;
  v_window int := (v_cfg ->> 'window_s')::int;
  v_limit int := (v_cfg ->> 'limit')::int;
  v_start timestamptz;
  v_n int;
begin
  v_start := date_bin(make_interval(secs => v_window), now(), timestamptz '2000-01-01 00:00:00+00');
  insert into public.exam_rate as r (scope, key, window_start, n)
  values (p_scope, p_key, v_start, 1)
  on conflict (scope, key, window_start) do update set n = r.n + 1
  returning r.n into v_n;
  if v_n > v_limit then
    raise exception 'rate_limited' using errcode = 'P0001',
      detail = greatest(1, ceil(extract(epoch from
                 v_start + make_interval(secs => v_window) - now())))::int::text;
  end if;
end;
$$;

-- Cửa sổ trượt (guest_net_24h): mỗi lần cộng 1 vào thùng bucket_s hiện tại, rồi cộng mọi thùng
-- có window_start trong window_s gần nhất (kể cả thùng hiện tại); quá trần → rate_limited
-- (detail = số giây tới khi thùng cũ nhất còn đếm ra khỏi cửa sổ, ≥ 1). raise huỷ cả lần gọi nên
-- lần bị từ chối không làm tăng bộ đếm; ghi trước rồi mới đếm nên hai lần gọi song song cùng
-- khoá chạy tuần tự (khoá dòng của thùng), không vượt trần.
-- Muối đổi theo ngày UTC và muối hôm qua bị xoá lúc 00:20, nên mỗi lần ghi cả hai khoá: muối hôm
-- nay (đếm hôm nay) và muối ngày mai (để ngày mai còn đếm được các thùng của hôm nay). Chỉ đếm
-- theo khoá muối hôm nay. Muối ngày mai vì thế có sớm tối đa một ngày (10 §4).
create or replace function public.exam_rate_hit_rolling(p_scope text, p_ident text)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_cfg jsonb := public.exam_limits() -> p_scope;
  v_window int := (v_cfg ->> 'window_s')::int;
  v_bucket int := (v_cfg ->> 'bucket_s')::int;
  v_limit int := (v_cfg ->> 'limit')::int;
  v_day date := (now() at time zone 'utc')::date;
  v_key bytea := public.exam_rate_key_day(v_day, p_ident, '');
  v_next bytea := public.exam_rate_key_day(v_day + 1, p_ident, '');
  v_start timestamptz;
  v_n int;
  v_oldest timestamptz;
begin
  v_start := date_bin(make_interval(secs => v_bucket), now(), timestamptz '2000-01-01 00:00:00+00');
  insert into public.exam_rate as r (scope, key, window_start, n)
  values (p_scope, v_key, v_start, 1), (p_scope, v_next, v_start, 1)
  on conflict (scope, key, window_start) do update set n = r.n + 1;
  select coalesce(sum(r.n), 0)::int, min(r.window_start) into v_n, v_oldest
  from public.exam_rate r
  where r.scope = p_scope and r.key = v_key
    and r.window_start > v_start - make_interval(secs => v_window);
  if v_n > v_limit then
    raise exception 'rate_limited' using errcode = 'P0001',
      detail = greatest(1, ceil(extract(epoch from
                 v_oldest + make_interval(secs => v_window) - now())))::int::text;
  end if;
end;
$$;

-- Hàm phụ: phiên thi ------------------------------------------------------------------------

-- Lựa chọn hợp lệ (như submit_attempt 010): null, chuỗi ≤ 500, mảng ≤ 10 chuỗi ≤ 50.
create or replace function public.exam_valid_choice(p_c jsonb)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select case
    when p_c is null or jsonb_typeof(p_c) = 'null' then true
    when jsonb_typeof(p_c) = 'string' then char_length(p_c #>> '{}') <= 500
    when jsonb_typeof(p_c) = 'array' then
      jsonb_array_length(p_c) <= 10
      and not exists (select 1 from jsonb_array_elements(p_c) as b(v)
                      where jsonb_typeof(b.v) <> 'string' or char_length(b.v #>> '{}') > 50)
    else false
  end;
$$;

-- Lựa chọn thu gọn để lưu, progress_grade cho cùng kết quả: câu chọn phương án chỉ giữ id a–j
-- (id phương án theo 007), giá trị khác thành '?' (vẫn sai); chuỗi chỉ có khoảng trắng (tập của
-- progress_grade) thành '' (vẫn bỏ trống); short_text giữ chuỗi, mảng không rỗng thành ["?"]
-- (vẫn sai). Không giữ thứ khách gửi bừa (chuỗi 500 ký tự cho câu một lựa chọn).
create or replace function public.exam_compact_choice(p_type text, p_c jsonb)
returns jsonb
language sql
immutable
set search_path = ''
as $$
  select case
    when p_c is null or jsonb_typeof(p_c) = 'null' then 'null'::jsonb
    when jsonb_typeof(p_c) = 'string' and (p_c #>> '{}') ~
         '^[\u0009-\u000d\u001c-\u0020\u0085\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]*$'
      then '""'::jsonb
    when p_type = 'short_text' then
      case when jsonb_typeof(p_c) <> 'array' then p_c
           when jsonb_array_length(p_c) = 0 then '[]'::jsonb
           else '["?"]'::jsonb end
    when jsonb_typeof(p_c) = 'string' then
      case when (p_c #>> '{}') ~ '^[a-j]$' then p_c else '"?"'::jsonb end
    when jsonb_typeof(p_c) = 'array' then
      (select coalesce(jsonb_agg(case when jsonb_typeof(b.v) = 'string' and (b.v #>> '{}') ~ '^[a-j]$'
                                      then b.v else '"?"'::jsonb end order by b.o), '[]'::jsonb)
       from jsonb_array_elements(p_c) with ordinality as b(v, o))
    else '"?"'::jsonb
  end;
$$;

-- Bí mật của khách: 64 ký tự hex → sha256 của 32 byte; sai dạng → null.
create or replace function public.exam_secret_hash(p_secret text)
returns bytea
language sql
immutable
set search_path = ''
as $$
  select case when p_secret ~ '^[0-9a-fA-F]{64}$'
              then pg_catalog.sha256(decode(lower(p_secret), 'hex')) end;
$$;

-- Phiên của người gọi: tài khoản thật sở hữu, hoặc phiên khách và đúng bí mật. Quiz phải còn
-- xem được. Không thì not_found (không lộ phiên tồn tại).
create or replace function public.exam_session_for(p_id uuid, p_secret text, p_lock boolean)
returns public.exam_sessions
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v public.exam_sessions;
  v_hash bytea := public.exam_secret_hash(p_secret);
  v_uid uuid := case when public.is_account() then auth.uid() end;
begin
  if p_lock then
    select * into v from public.exam_sessions s
    where s.id = p_id
      and ((v_uid is not null and s.user_id = v_uid)
           or (s.user_id is null and v_hash is not null and s.secret_hash = v_hash))
    for update;
  else
    select * into v from public.exam_sessions s
    where s.id = p_id
      and ((v_uid is not null and s.user_id = v_uid)
           or (s.user_id is null and v_hash is not null and s.secret_hash = v_hash));
  end if;
  if v.id is null or not public.can_view_item(v.quiz_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  return v;
end;
$$;

-- Câu được lộ đáp án của một phiên: mọi câu trong lần nộp (kể cả bỏ trống, chủ dự án chốt
-- 2026-12-21), chỉ khi đã nộp và công tắc đang bật.
create or replace function public.exam_revealed_ids(p_session_id uuid)
returns uuid[]
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((
    select array(select (r.e ->> 'q')::uuid from jsonb_array_elements(s.results) as r(e))
    from public.exam_sessions s
    where s.id = p_session_id and s.submitted_at is not null and public.quiz_reveal(s.quiz_id)),
    '{}'::uuid[]);
$$;

-- Kết quả của phiên đã nộp (công tắc đọc lúc gọi).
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

-- Tạo phiên (start_exam; submit_exam khi chưa có phiên: p_lazy, started_at do client báo,
-- time_unverified). Thứ tự kiểm: dạng → quiz xem được và còn sống → quiz cho thi (hoặc người
-- gọi sửa được) → khách và quiz chỉ cho tài khoản → idempotent (đã có thì trả phiên cũ, không
-- tính giới hạn) → giới hạn → bỏ id câu không thuộc quiz.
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
                                    config, time_limit_s, started_at, deadline_at, time_unverified)
  values (v_quiz, v_uid, v_hash, v_client, v_ids, v_config, v_time_limit, v_started,
          v_started + make_interval(secs => v_time_limit), p_lazy)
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

-- RPC: nội dung quiz ---------------------------------------------------------------------------

-- p_mode: edit (người sửa được; đủ, kèm flags), practice (quiz cho luyện tập hoặc người sửa
-- được; đủ đáp án + giải thích, flags rỗng), questions (mọi người xem được; answer và
-- explanation_md là JSON null, has_explanation cho biết có lời giải).
create or replace function public.get_quiz_content(p_item_id uuid, p_mode text)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if p_mode is null or p_mode not in ('edit', 'practice', 'questions') then
    raise exception 'invalid_input' using errcode = '22023', detail = 'mode';
  end if;
  if p_item_id is null
     or not exists (select 1 from public.quizzes q where q.item_id = p_item_id)
     or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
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

-- RPC: thi ---------------------------------------------------------------------------------------

-- Mở phiên thi. Payload { quiz_id, client_id (tài khoản) | secret (khách, 64 hex), question_ids
-- (1..2000, không trùng, theo thứ tự hiển thị), time_limit_s (null | 60..36000), config (≤ 4 KB) }.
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
    'submitted', v_row.submitted_at is not null);
end;
$$;

-- Lưu nháp / nộp bài. Payload { session_id?, secret? (khách), client_id? (tài khoản, khi chưa
-- có session_id), answers: [{ q, c }] (≤ 500 mỗi lần), final (mặc định true), duration_s? }.
-- Không có session_id và chưa có phiên với client_id / secret đó: tạo muộn (làm offline) từ các
-- trường của start_exam + started_at, cùng kiểm tra và giới hạn, đánh dấu time_unverified.
-- final = false: gộp lựa chọn (lần sau ghi đè lần trước), không trả điểm (≤ 20 lần mỗi phiên).
-- final = true: chấm toàn bộ phiên bằng progress_grade, trả exam_result. Đã nộp → trả lại kết quả
-- (replayed: true). Phiên mở quá 7 ngày → expired. Nộp trễ (quá hạn + 2 phút) vẫn chấm, late.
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
  v_elapsed int;
  v_hash bytea;
  v_id uuid;
  s public.exam_sessions;
  v_created boolean := false;
  v_choices jsonb;
  v_results jsonb;
  v_correct int;
  v_wrong int;
  v_blank int;
  v_total int;
  v_secret boolean;
  v_attempt uuid;
  v_attempt_client uuid;
  v_late boolean;
  v_attempt_config jsonb;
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
    if s.saves >= (v_lim ->> 'saves')::int then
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

  -- Chấm: mọi câu của phiên còn tồn tại, theo thứ tự phiên.
  select coalesce(jsonb_agg(jsonb_build_object(
           'q', x.id,
           'c', coalesce(v_choices -> x.id::text, 'null'::jsonb),
           'ok', public.progress_grade(x.type, x.answer, coalesce(v_choices -> x.id::text, 'null'::jsonb)))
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
  v_duration := coalesce(v_duration, v_elapsed);
  if not s.time_unverified then
    v_duration := least(v_duration, v_elapsed);
  end if;
  -- Nộp trễ vẫn chấm (không từ chối: mất mạng lúc hết giờ không được mất bài), nhưng đánh dấu
  -- cho người soạn thấy (attempts.config + quiz_stats.exam_flags).
  v_late := s.deadline_at is not null
            and now() > s.deadline_at + make_interval(secs => (v_lim ->> 'late_grace_s')::int);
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
            v_correct, v_wrong, v_blank, v_total, v_duration, s.started_at, now())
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
      submitted_at = now(),
      results = v_results,
      correct = v_correct,
      wrong = v_wrong,
      blank = v_blank,
      total = v_total,
      late = v_late,
      duration_s = v_duration,
      attempt_id = v_attempt
  where x.id = s.id;

  return public.exam_result(s.id, false);
end;
$$;

-- Xem lại phiên đã nộp (công tắc đọc lúc gọi). Khách gửi kèm bí mật.
-- volatile: PostgREST chỉ nhận POST, bí mật của khách không nằm trên URL / log.
create or replace function public.get_exam_review(p_session_id uuid, p_secret text default null)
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
  if s.submitted_at is null then
    raise exception 'not_submitted' using errcode = 'P0001';
  end if;
  return public.exam_result(s.id, false);
end;
$$;

-- Ngân hàng câu hỏi của tài khoản sau khi thi: đáp án + lời giải của mọi câu từng xuất hiện trong
-- một phiên ĐÃ NỘP của người gọi trên quiz này, chỉ khi công tắc đang bật. Khách tự ghép từ
-- get_exam_review của các phiên họ giữ bí mật.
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
  if not public.quiz_reveal(p_quiz_id) then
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

-- Chấm câu nhúng tham chiếu (:::quiz item= ref=) của một bài học, không ghi gì. p_answers:
-- [{ q, c }] ≤ 50. Chấm được (checkable) khi quiz của câu cùng không gian với bài học, còn sống,
-- người gọi xem được và quiz cho luyện tập (người sửa được bỏ qua điều kiện cuối). Trả
-- { results: [{ q, checkable: false } | { q, checkable: true, ok, answer, explanation_md }],
--   assets: ảnh của các câu chấm được }.
create or replace function public.check_embedded_answers(p_lesson_item_id uuid, p_answers jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  c_uuid constant text := '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$';
  v_space uuid;
  v_results jsonb;
  v_assets jsonb;
begin
  if p_lesson_item_id is null
     or not exists (select 1 from public.lessons l where l.item_id = p_lesson_item_id)
     or not public.can_view_item(p_lesson_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if p_answers is null or jsonb_typeof(p_answers) <> 'array' then
    raise exception 'invalid_input' using errcode = '22023', detail = 'answers';
  end if;
  if jsonb_array_length(p_answers) > (public.exam_limits() ->> 'embed_answers')::int then
    raise exception 'invalid_input' using errcode = '22023', detail = 'too_many_answers';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_answers) as a(e)
    where jsonb_typeof(a.e) <> 'object'
       or jsonb_typeof(a.e -> 'q') is distinct from 'string'
       or (a.e ->> 'q') !~ c_uuid
       or not public.exam_valid_choice(a.e -> 'c')
  ) then
    raise exception 'invalid_input' using errcode = '22023', detail = 'answer';
  end if;

  select i.space_id into v_space from public.items i where i.id = p_lesson_item_id;

  with p as (
    select a.o, (a.e ->> 'q')::uuid as q, coalesce(a.e -> 'c', 'null'::jsonb) as c
    from jsonb_array_elements(p_answers) with ordinality as a(e, o)
  ),
  -- Quiz chấm được: kiểm một lần mỗi quiz (≤ 50).
  quiz as materialized (
    select i.id
    from public.items i
    where i.id in (select x.quiz_id from public.questions x where x.id in (select p.q from p))
      and i.space_id = v_space
      and i.type = 'quiz'
      and public.item_live(i.id)
      and public.can_view_item(i.id)
      and (public.quiz_allows(i.id, 'practice') or public.can_edit_item(i.id))
  ),
  g as (
    select p.o, p.q, p.c, x.id as xid, x.quiz_id, x.type, x.answer, x.explanation_md
    from p
    left join public.questions x on x.id = p.q and x.quiz_id in (select quiz.id from quiz)
  )
  select coalesce(jsonb_agg(
           case when g.xid is null then jsonb_build_object('q', g.q, 'checkable', false)
                else jsonb_build_object('q', g.q, 'checkable', true,
                                        'ok', public.progress_grade(g.type, g.answer, g.c),
                                        'answer', g.answer, 'explanation_md', g.explanation_md)
           end
           order by g.o), '[]'::jsonb),
         coalesce((
           select jsonb_agg(e order by e ->> 'name')
           from (
             select distinct on (e ->> 'name') e
             from (
               select distinct g2.quiz_id from g as g2 where g2.xid is not null
             ) as qz
             cross join lateral jsonb_array_elements(public.quiz_assets_json(qz.quiz_id,
               public.quiz_asset_names(qz.quiz_id, array['stem', 'option', 'explanation'],
                 array(select g3.xid from g as g3 where g3.quiz_id = qz.quiz_id and g3.xid is not null))))
               as t(e)
           ) as d), '[]'::jsonb)
  into v_results, v_assets
  from g;

  return jsonb_build_object('results', v_results, 'assets', v_assets);
end;
$$;

-- Thay đổi RPC có sẵn (tương thích ngược) ------------------------------------------------------

-- get_quiz (007): người không sửa được nhận answer / explanation_md null trên quiz kín; mỗi lần
-- người không sửa được gọi đánh dấu ops_touch('legacy.get_quiz.viewer') (bước 2 chờ mốc này
-- ngừng tăng). Đổi sang volatile vì có ghi.
create or replace function public.get_quiz(p_item_id uuid)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_edit boolean;
  v_strip boolean;
  v_result jsonb;
begin
  if p_item_id is null
     or not exists (select 1 from public.quizzes q where q.item_id = p_item_id)
     or not public.can_view_item(p_item_id) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  v_edit := public.can_edit_item(p_item_id);
  v_strip := not v_edit and public.quiz_is_secret(p_item_id);
  if not v_edit then
    begin
      perform public.ops_touch('legacy.get_quiz.viewer');
    exception when others then
      null;
    end;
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
               'answer', case when v_strip then null else x.answer end,
               'explanation_md', case when v_strip then null else x.explanation_md end,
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

-- export_quiz (007): người không sửa được trên quiz kín → forbidden (secret_quiz).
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
  if public.quiz_is_secret(p_item_id) and not public.can_edit_item(p_item_id) then
    raise exception 'forbidden' using errcode = '42501', detail = 'secret_quiz';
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

-- get_embedded_questions (020): tham chiếu vào quiz kín → {ref, missing: true} với người không
-- sửa được. Thêm (cộng thêm, frontend cũ bỏ qua): checkable (quiz còn sống, như điều kiện của
-- check_embedded_answers), learner_hidden (quiz kín: chỉ người sửa được tới đây, để trình đọc báo
-- riêng cho người soạn) và assets (ảnh đề + phương án, không bao giờ ảnh lời giải) để hiện câu
-- trước khi chấm.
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
               'answer', x.answer,
               'explanation_md', x.explanation_md,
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

-- submit_attempt (010): người không sửa được gửi chế độ quiz không cho → forbidden
-- (mode_not_allowed:<mode>); chế độ thi trên quiz kín → forbidden (exam_server_only: thi quiz kín
-- chỉ qua submit_exam). Quiz kín không bao giờ ghi question_stats. Phần còn lại giữ nguyên 010.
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

  -- Chế độ quiz (023): forbidden kèm lý do (outbox cũ bỏ forbidden, không kẹt hàng đợi).
  v_secret := public.quiz_is_secret(v_quiz);
  if not public.can_edit_item(v_quiz) then
    if v_mode = 'exam' and v_secret then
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

-- my_quiz_summary (010): wrong_ids rỗng với quiz kín.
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
    'wrong_ids', case when public.quiz_is_secret(p_quiz_id) then '[]'::jsonb
                      else public.progress_wrong_ids(v_uid, p_quiz_id) end,
    'flagged_ids', coalesce((
      select jsonb_agg(s.question_id order by sec.sort_order, sec.key, x.sort_order, x.number)
      from public.question_stats s
      join public.questions x on x.id = s.question_id
      join public.quiz_sections sec on sec.id = x.section_id
      where s.user_id = v_uid and s.quiz_id = p_quiz_id and s.flagged), '[]'::jsonb));
end;
$$;

-- my_wrong_questions (010): quiz kín → mảng rỗng (không lỗi).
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
  if public.quiz_is_secret(p_quiz_id) then
    return '[]'::jsonb;
  end if;
  return public.progress_wrong_ids(v_uid, p_quiz_id);
end;
$$;

-- my_due_summary (013): bỏ quiz kín.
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
        and not public.quiz_is_secret(i.id)
      order by d.oldest, i.title, d.quiz_id
      limit 50
    ) as r), '[]'::jsonb);
end;
$$;

-- my_due_questions (013): quiz kín → mảng rỗng.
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
  if public.quiz_is_secret(p_quiz_id) then
    return '{}'::uuid[];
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

-- my_review_status (013): quiz kín → không có lịch.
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
  if public.quiz_is_secret(p_quiz_id) then
    return jsonb_build_object('quiz_id', p_quiz_id, 'due', 0, 'scheduled', 0, 'next_due_at', null);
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

-- import_guest_progress (010): quiz kín bị bỏ qua như quiz không xem được (đếm vào
-- skipped_quizzes, không vào imported_quiz_ids): quiz kín không bao giờ ghi question_stats.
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
       or not public.can_view_item(v_quiz)
       or public.quiz_is_secret(v_quiz) then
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

-- delete_my_progress (010): xoá cả phiên thi của người gọi (không xoá exam_rate).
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
  delete from public.exam_sessions e
  where e.user_id = v_uid and (p_item_id is null or e.quiz_id = p_item_id);
  delete from public.attempts a
  where a.user_id = v_uid and (p_item_id is null or a.quiz_id = p_item_id);
  get diagnostics v_attempts = row_count;
  delete from public.question_stats s
  where s.user_id = v_uid and (p_item_id is null or s.quiz_id = p_item_id);
  get diagnostics v_stats = row_count;
  delete from public.lesson_progress lp
  where lp.user_id = v_uid and (p_item_id is null or lp.item_id = p_item_id);
  get diagnostics v_lessons = row_count;
  -- Hình dạng giữ nguyên 010 (frontend cũ so khớp); số phiên thi đã xoá không trả về.
  return jsonb_build_object('attempts', v_attempts, 'question_stats', v_stats,
                            'lesson_progress', v_lessons);
end;
$$;

-- quiz_stats (010): quiz kín lấy top_wrong từ exam_sessions.results (cả khách). Hình dạng giữ
-- nguyên 010, thêm exam_flags (số lượt nộp trễ / không kiểm được giờ).
create or replace function public.quiz_stats(p_quiz_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_takers jsonb := '[]'::jsonb;
  v_top jsonb;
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

  if public.quiz_is_secret(p_quiz_id) then
    select coalesce(jsonb_agg(jsonb_build_object(
             'question_id', w.question_id, 'section_id', w.section_id, 'number', w.number,
             'stem_md', w.stem_md, 'wrong', w.wrong, 'seen', w.seen,
             'users_wrong_remaining', 0)
           order by w.wrong desc, w.seen desc, w.number), '[]'::jsonb)
    into v_top
    from (
      select x.id as question_id, x.section_id, x.number, left(x.stem_md, 200) as stem_md,
             e.wrong, e.seen
      from (
        select (r.e ->> 'q')::uuid as q,
               count(*) filter (where r.e -> 'ok' = 'false'::jsonb)::int as wrong,
               count(*) filter (where coalesce(r.e -> 'ok', 'null'::jsonb) <> 'null'::jsonb)::int
                 as seen
        from public.exam_sessions es
        cross join lateral jsonb_array_elements(es.results) as r(e)
        where es.quiz_id = p_quiz_id and es.submitted_at is not null
        group by 1
      ) as e
      join public.questions x on x.id = e.q and x.quiz_id = p_quiz_id
      where e.wrong > 0
      order by e.wrong desc, e.seen desc, x.number
      limit 20
    ) as w;
  else
    select coalesce(jsonb_agg(jsonb_build_object(
             'question_id', w.question_id, 'section_id', w.section_id, 'number', w.number,
             'stem_md', w.stem_md, 'wrong', w.wrong, 'seen', w.seen,
             'users_wrong_remaining', w.users_wrong_remaining)
           order by w.wrong desc, w.seen desc, w.number), '[]'::jsonb)
    into v_top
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
    ) as w;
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
    'top_wrong', v_top,
    'takers', v_takers,
    -- Lượt thi chấm ở server (cả khách, nhưng phiên khách chỉ còn 12 giờ) nộp quá giờ / làm
    -- offline không kiểm được giờ.
    'exam_flags', (select jsonb_build_object(
                     'submitted', count(*)::int,
                     'late', count(*) filter (where es.late)::int,
                     'time_unverified', count(*) filter (where es.time_unverified)::int)
                   from public.exam_sessions es
                   where es.quiz_id = p_quiz_id and es.submitted_at is not null));
end;
$$;

-- Dọn định kỳ ------------------------------------------------------------------------------------

-- Xoá: bộ đếm giới hạn > 2 ngày (cửa sổ dài nhất là 24 giờ); MỌI phiên khách (user_id null, đã
-- nộp hay chưa) sau guest_keep_h = 12 giờ kể từ created_at (chủ dự án chốt và duyệt 2026-12-22:
-- kết quả của khách chỉ giữ 12 giờ, muốn giữ lâu thì đăng nhập; thay cho đề xuất 023b xoá sau
-- 180 ngày đã bị từ chối); phiên tài khoản chưa nộp > 30 ngày. Phiên tài khoản đã nộp không đụng.
-- Phiên khách không có dòng nào khác ở server (không attempts, không question_stats).
create or replace function public.prune_exam_data()
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_rate int;
  v_guest int;
  v_account int;
begin
  delete from public.exam_rate where window_start < now() - interval '2 days';
  get diagnostics v_rate = row_count;
  delete from public.exam_sessions s
  where s.user_id is null
    and s.created_at < now() - make_interval(hours => (public.exam_limits() ->> 'guest_keep_h')::int);
  get diagnostics v_guest = row_count;
  delete from public.exam_sessions s
  where s.user_id is not null and s.submitted_at is null
    and s.created_at < now() - interval '30 days';
  get diagnostics v_account = row_count;
  return jsonb_build_object('rate', v_rate, 'guest', v_guest, 'account_open', v_account);
end;
$$;

-- Thu quyền đọc cột đáp án ----------------------------------------------------------------------
-- answer / explanation_md (và flags như cũ) không ai đọc thẳng được: REST, nhúng PostgREST,
-- /graphql/v1. Đọc qua get_quiz_content / get_quiz (người sửa được: đủ). revoke ở mức bảng thu
-- luôn quyền cột, rồi cấp lại các cột còn lại (danh sách theo 007, đã kiểm lúc viết).
revoke select on table public.questions from anon, authenticated;
grant select (id, quiz_id, section_id, number, type, stem_md, options, lock_options, tags,
              difficulty, source_ref, sort_order, created_at, updated_at)
  on table public.questions to anon, authenticated;

-- Quyền hàm ---------------------------------------------------------------------------------------

revoke all on function public.quiz_settings_clean(jsonb) from public, anon, authenticated;
revoke all on function public.quiz_modes(jsonb) from public, anon, authenticated;
revoke all on function public.quiz_allows(uuid, text) from public, anon, authenticated;
revoke all on function public.quiz_is_secret(uuid) from public, anon, authenticated;
revoke all on function public.quiz_reveal(uuid) from public, anon, authenticated;
revoke all on function public.quiz_guest_allowed(uuid) from public, anon, authenticated;
revoke all on function public.quiz_asset_names(uuid, text[], uuid[]) from public, anon, authenticated;
revoke all on function public.quiz_assets_json(uuid, text[]) from public, anon, authenticated;
revoke all on function public.quiz_paper_json(uuid) from public, anon, authenticated;
revoke all on function public.questions_sync_asset_refs() from public, anon, authenticated;
revoke all on function public.quiz_payload(uuid, text) from public, anon, authenticated;
revoke all on function public.exam_limits() from public, anon, authenticated;
revoke all on function public.exam_headers() from public, anon, authenticated;
revoke all on function public.exam_client_net(jsonb) from public, anon, authenticated;
revoke all on function public.exam_rate_key_day(date, text, text) from public, anon, authenticated;
revoke all on function public.exam_rate_key(text, text) from public, anon, authenticated;
revoke all on function public.exam_rate_hit(text, bytea) from public, anon, authenticated;
revoke all on function public.exam_rate_hit_rolling(text, text) from public, anon, authenticated;
revoke all on function public.exam_valid_choice(jsonb) from public, anon, authenticated;
revoke all on function public.exam_compact_choice(text, jsonb) from public, anon, authenticated;
revoke all on function public.exam_secret_hash(text) from public, anon, authenticated;
revoke all on function public.exam_session_for(uuid, text, boolean) from public, anon, authenticated;
revoke all on function public.exam_revealed_ids(uuid) from public, anon, authenticated;
revoke all on function public.exam_result(uuid, boolean) from public, anon, authenticated;
revoke all on function public.exam_create(jsonb, boolean) from public, anon, authenticated;
revoke all on function public.prune_exam_data() from public, anon, authenticated;

revoke all on function public.get_quiz_content(uuid, text) from public, anon, authenticated;
revoke all on function public.start_exam(jsonb) from public, anon, authenticated;
revoke all on function public.submit_exam(jsonb) from public, anon, authenticated;
revoke all on function public.get_exam_review(uuid, text) from public, anon, authenticated;
revoke all on function public.my_revealed_answers(uuid) from public, anon, authenticated;
revoke all on function public.check_embedded_answers(uuid, jsonb) from public, anon, authenticated;

grant execute on function public.get_quiz_content(uuid, text) to anon, authenticated;
grant execute on function public.start_exam(jsonb) to anon, authenticated;
grant execute on function public.submit_exam(jsonb) to anon, authenticated;
grant execute on function public.get_exam_review(uuid, text) to anon, authenticated;
grant execute on function public.check_embedded_answers(uuid, jsonb) to anon, authenticated;
grant execute on function public.my_revealed_answers(uuid) to authenticated;

-- RPC có sẵn viết lại: create or replace giữ quyền cũ; đặt lại cho chắc.
revoke all on function public.get_quiz(uuid) from public;
grant execute on function public.get_quiz(uuid) to anon, authenticated;
revoke all on function public.export_quiz(uuid) from public;
grant execute on function public.export_quiz(uuid) to anon, authenticated;
revoke all on function public.get_embedded_questions(uuid, jsonb) from public, anon, authenticated;
grant execute on function public.get_embedded_questions(uuid, jsonb) to anon, authenticated;
revoke all on function public.submit_attempt(jsonb) from public, anon, authenticated;
grant execute on function public.submit_attempt(jsonb) to authenticated;
revoke all on function public.my_quiz_summary(uuid) from public, anon, authenticated;
grant execute on function public.my_quiz_summary(uuid) to authenticated;
revoke all on function public.my_wrong_questions(uuid) from public, anon, authenticated;
grant execute on function public.my_wrong_questions(uuid) to authenticated;
revoke all on function public.my_due_summary() from public, anon, authenticated;
grant execute on function public.my_due_summary() to authenticated;
revoke all on function public.my_due_questions(uuid, int) from public, anon, authenticated;
grant execute on function public.my_due_questions(uuid, int) to authenticated;
revoke all on function public.my_review_status(uuid) from public, anon, authenticated;
grant execute on function public.my_review_status(uuid) to authenticated;
revoke all on function public.delete_my_progress(uuid) from public, anon, authenticated;
grant execute on function public.delete_my_progress(uuid) to authenticated;
revoke all on function public.import_guest_progress(jsonb) from public, anon, authenticated;
grant execute on function public.import_guest_progress(jsonb) to authenticated;
revoke all on function public.quiz_stats(uuid) from public, anon, authenticated;
grant execute on function public.quiz_stats(uuid) to authenticated;

-- Job định kỳ: phút 40 mỗi giờ (phiên khách sống tối đa 12 giờ + < 1 giờ chờ job). Cùng tên thì
-- cron.schedule ghi đè lịch cũ (bản nháp trước chạy 00:40 hằng ngày).
select cron.schedule('studyvault-prune-exams', '40 * * * *', 'select public.prune_exam_data()');

notify pgrst, 'reload schema';

-- Ghi sổ ------------------------------------------------------------------------------------------

insert into public.app_migrations (id) values ('023_exam_grading') on conflict (id) do nothing;

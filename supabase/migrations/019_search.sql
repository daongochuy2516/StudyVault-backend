-- 019_search.sql · Tìm kiếm toàn site (Phase 6: P6-10, D-45)
--
-- Làm gì:     hàm chuẩn hoá search_normalize (cùng thân với progress_normalize_text bản 013: bỏ
--             dấu kết hợp, đ → d, gộp khoảng trắng, chữ thường ICU) thay cho extension unaccent;
--             hàm question_options_text (nối chữ các phương án); index GIN theo biểu thức trên
--             spaces / items / questions (không thêm cột: `select *` của danh sách không gian không
--             phải chở tsvector, ghi thẳng không dính quyền gọi hàm của cột sinh); bảng phụ
--             lesson_search (tsvector của thân bài học, trigger giữ đồng bộ, RLS bật không policy,
--             không cấp cho client); RPC search_content (chỉ trả nội dung người gọi xem được, chỉ
--             bản đã xuất bản, không bao giờ đáp án / giải thích); hàm phụ search_space_visible,
--             search_lesson_text, search_lesson_tsv, search_strip_md, search_excerpt (không cấp cho
--             client).
-- Chạy trước: 016_approved_jobs (độc lập với 017_audit / 018_duplicate / 020_embeds).
-- Chạy lại:   an toàn (create or replace, if not exists, upsert lesson_search).
--
-- Luật phạm vi (05-architecture.md §9b, D-45):
--   S1 chỉ không gian và mục đã xuất bản, không nằm trong thùng rác, kể cả với admin / biên tập
--      viên (tìm kiếm là góc nhìn người học, nháp không lên kết quả).
--   S2 mục phải qua can_view_item; không gian phải qua can_view_space.
--   S3 không gian không liệt kê (listed = false) chỉ hiện với người sửa được nó, thành viên có
--      dòng space_members, hoặc người có quyền mở khoá còn hạn (space_grants đúng password_version).
--      Người lạ có link vẫn mở được, nhưng tìm kiếm không làm lộ nó.
--   S4 câu hỏi: khớp theo đề + chữ phương án; đoạn trích chỉ lấy từ đề. Không đọc answer,
--      explanation_md ở bất cứ đâu. Bài học: khối `:::quiz` (câu nhúng, có đáp án / giải thích
--      trong JSON, D-46) bị bỏ khỏi chữ được index và đoạn trích (search_lesson_text).
--
-- Hiệu năng (review W6): thân bài học dài nên không index theo biểu thức (planner ước lượng sai,
-- quét tuần tự và tách từ lại từng bài; xếp hạng phải tách từ lại mọi bài khớp). tsvector của thân
-- bài tính MỘT lần lúc ghi, lưu ở lesson_search. Hàm chuẩn hoá khai cost cao để planner chọn index
-- GIN trên spaces / items / questions.
--
-- Đặc tả: docs/project/baseline/05-architecture.md §9b; 06-data-model.md §8; D-45.

-- Chuẩn hoá -----------------------------------------------------------------------------

-- Cùng thân với progress_normalize_text (013_srs) — test 019 so hai hàm trên cùng bộ mẫu. Hàm riêng
-- vì progress_normalize_text không cấp cho client, còn hàm dùng trong biểu thức index thì người ghi
-- bảng (anon / authenticated qua API) phải gọi được.
-- Tương đương normalizeForSearch của client (lib/text.ts) với chữ Việt / Latin, KHÔNG giống hệt:
-- client bỏ mọi dấu kết hợp (\p{M}) và dùng \s của JS (có U+FEFF), còn đây chỉ bỏ các dải dấu
-- kết hợp liệt kê dưới đây (dấu Thái, Devanagari… giữ nguyên) và dùng tập khoảng trắng của ICU.
-- Vì vậy client gửi chữ thô (search_content tự chuẩn hoá), không gửi chữ đã chuẩn hoá phía client.
-- cost 10000: tách từ + chuẩn hoá tốn kém; cost mặc định làm planner chọn quét tuần tự (gọi hàm
-- trên MỌI dòng) thay vì index GIN theo biểu thức.
create or replace function public.search_normalize(p text)
returns text
language sql
immutable
parallel safe
cost 10000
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

-- Chữ của các phương án ([{id, md}]) nối bằng dấu cách, theo thứ tự. Không đụng tới answer.
create or replace function public.question_options_text(p_options jsonb)
returns text
language sql
immutable
parallel safe
cost 1000
set search_path = ''
as $$
  select coalesce(string_agg(a.e ->> 'md', ' ' order by a.o), '')
  from jsonb_array_elements(case when jsonb_typeof(p_options) = 'array' then p_options
                                 else '[]'::jsonb end) with ordinality as a(e, o)
  where jsonb_typeof(a.e) = 'object';
$$;

-- Index ---------------------------------------------------------------------------------
-- search_content dùng ĐÚNG các biểu thức này (chép nguyên văn) để planner dùng được index.
-- Thân bài học không index theo biểu thức: xem bảng lesson_search bên dưới.

create index if not exists spaces_search_idx on public.spaces using gin ((
  setweight(to_tsvector('simple'::regconfig, public.search_normalize(title)), 'A')
  || setweight(to_tsvector('simple'::regconfig,
                           public.search_normalize(coalesce(description_md, ''))), 'C')));

create index if not exists items_search_idx on public.items using gin ((
  setweight(to_tsvector('simple'::regconfig, public.search_normalize(title)), 'A')
  || setweight(to_tsvector('simple'::regconfig,
                           public.search_normalize(coalesce(summary, '') || ' '
                                                   || coalesce(group_label, ''))), 'B')));

create index if not exists questions_search_idx on public.questions using gin ((
  setweight(to_tsvector('simple'::regconfig, public.search_normalize(stem_md)), 'B')
  || setweight(to_tsvector('simple'::regconfig,
                           public.search_normalize(public.question_options_text(options))), 'C')));

-- Thân bài học → chữ để index và trích (không cấp cho client) ----------------------------
-- Đi từng dòng (gần đúng như formats/svlf listHeadings + formats/quizBlocks của client):
--   - CRLF / CR → LF (heading không còn dính '\r').
--   - Trong code fence (``` / ~~~, kể cả trong trích dẫn `> `): giữ chữ (tìm được lệnh, tên hàm)
--     nhưng thụt 4 dấu cách, nên dòng `# chú thích` trong fence không bị coi là heading.
--   - Khối `:::quiz` (D-46): dạng tham chiếu (`:::quiz item=… ref=…`, một dòng, cùng dòng `:::`
--     ngay sau nếu có) và dạng viết thẳng (`:::quiz` trơn + JSON có answer / explanation + `:::`)
--     bị bỏ hẳn. Khối viết thẳng chưa đóng: bỏ tới heading / `:::quiz` kế tiếp / hết bài (bỏ dư
--     hơn trình đọc, không bao giờ lộ JSON).
--   - Heading setext (dòng chữ + dòng `===` / `---`) đổi thành ATX (`# ` / `## `) để đoạn trích
--     tìm được heading gần nhất như trình đọc.
create or replace function public.search_lesson_text(p_body text)
returns text
language plpgsql
immutable
parallel safe
cost 10000
set search_path = ''
as $$
declare
  v_lines text[];
  v_out text[] := '{}';
  v_n int;
  i int := 1;
  v_line text;
  v_rest text;
  v_m text[];
  v_fence text;          -- null: ngoài fence; không thì chuỗi mở fence (``` / ~~~…)
  v_quiz boolean := false;
  v_para boolean := false;  -- dòng ra cuối cùng là dòng đoạn văn (ghép được heading setext)
begin
  if p_body is null or p_body = '' then
    return '';
  end if;
  v_lines := string_to_array(replace(replace(p_body, E'\r\n', E'\n'), E'\r', E'\n'), E'\n');
  v_n := cardinality(v_lines);
  while i <= v_n loop
    v_line := v_lines[i];
    v_rest := regexp_replace(v_line, '^(?: {0,3}>[ \t]?)*', '');

    if v_fence is not null then
      v_m := regexp_match(v_rest, '^ {0,3}(`{3,}|~{3,})[ \t]*$');
      if v_m is not null and left(v_m[1], 1) = left(v_fence, 1)
         and char_length(v_m[1]) >= char_length(v_fence) then
        v_fence := null;
        v_out := v_out || v_line;
      else
        v_out := v_out || ('    ' || v_line);
      end if;
      v_para := false;
      i := i + 1;
      continue;
    end if;

    if v_quiz then
      if v_rest ~ '^[ \t]*:::[ \t]*$' then
        v_quiz := false;
        i := i + 1;
      elsif v_rest ~* '^ {0,3}:::quiz([ \t]|$)' or v_rest ~ '^ {0,3}#{1,6}([ \t]|$)' then
        v_quiz := false;          -- khối chưa đóng; xét lại dòng này như thường
      else
        i := i + 1;
      end if;
      continue;
    end if;

    v_m := regexp_match(v_rest, '^ {0,3}:::quiz([ \t].*)?$', 'i');
    if v_m is not null then
      if btrim(coalesce(v_m[1], ''), E' \t') = '' then
        v_quiz := true;
      elsif i < v_n
            and regexp_replace(v_lines[i + 1], '^(?: {0,3}>[ \t]?)*', '') ~ '^[ \t]*:::[ \t]*$' then
        i := i + 1;
      end if;
      v_para := false;
      i := i + 1;
      continue;
    end if;

    v_m := regexp_match(v_rest, '^ {0,3}(`{3,}|~{3,})(.*)$');
    if v_m is not null and not (left(v_m[1], 1) = '`' and strpos(v_m[2], '`') > 0) then
      v_fence := v_m[1];
      v_out := v_out || v_line;
      v_para := false;
      i := i + 1;
      continue;
    end if;

    if v_para and v_line ~ '^ {0,3}(=+|-+)[ \t]*$' then
      v_out[cardinality(v_out)] := case when strpos(v_line, '=') > 0 then '# ' else '## ' end
                                   || btrim(v_out[cardinality(v_out)], E' \t');
      v_para := false;
      i := i + 1;
      continue;
    end if;

    v_out := v_out || v_line;
    v_para := v_line !~ '^[ \t]*$'
              and v_line !~ '^( {4}|\t)'
              and v_line !~ '^ {0,3}(#{1,6}([ \t]|$)|>|[-+*]([ \t]|$)|[0-9]{1,9}[.)]([ \t]|$)|:::|<|\|)';
    i := i + 1;
  end loop;
  return array_to_string(v_out, E'\n');
end;
$$;

-- tsvector của chữ thân bài (p_text = kết quả search_lesson_text, đã bỏ khối :::quiz). tsvector
-- tối đa 1 MB: thân bài hợp lệ (≤ 500 000 ký tự) vẫn có thể vượt (chữ 4 byte, toàn từ khác nhau) →
-- bắt lỗi program_limit_exceeded và cắt đôi phần chữ tới khi vừa. Không bao giờ làm hỏng lần lưu bài.
create or replace function public.search_lesson_tsv(p_text text)
returns tsvector
language plpgsql
immutable
cost 10000
set search_path = ''
as $$
declare
  v_text text := public.search_normalize(p_text);
  v_cap int := char_length(v_text);
begin
  loop
    begin
      return to_tsvector('simple'::regconfig, left(v_text, v_cap));
    exception when program_limit_exceeded then
      v_cap := v_cap / 2;
      if v_cap < 1000 then
        return ''::tsvector;
      end if;
    end;
  end loop;
end;
$$;

-- Bảng phụ: chữ thân bài đã làm sạch (body_text, cho đoạn trích) + tsvector của nó, tính MỘT lần
-- lúc ghi. RLS bật, không policy, không cấp cho anon / authenticated: chỉ search_content (security
-- definer) đọc, chỉ trigger ghi. Không là cột của lessons nên `select *` của get_lesson / danh sách
-- không chở tsvector.
create table if not exists public.lesson_search (
  item_id uuid primary key
    references public.lessons (item_id) on delete cascade on update cascade,
  body_text text not null default '',
  tsv tsvector not null default ''::tsvector,
  updated_at timestamptz not null default now()
);
create index if not exists lesson_search_tsv_idx on public.lesson_search using gin (tsv);

alter table public.lesson_search enable row level security;
revoke all on table public.lesson_search from public, anon, authenticated;

create or replace function public.lessons_search_sync()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_text text := normalize(public.search_lesson_text(new.body_md), NFC);
begin
  insert into public.lesson_search (item_id, body_text, tsv, updated_at)
  values (new.item_id, v_text, public.search_lesson_tsv(v_text), now())
  on conflict (item_id) do update
    set body_text = excluded.body_text, tsv = excluded.tsv, updated_at = excluded.updated_at;
  return null;
end;
$$;

drop trigger if exists lessons_search_sync_ins on public.lessons;
create trigger lessons_search_sync_ins
  after insert on public.lessons
  for each row execute function public.lessons_search_sync();
drop trigger if exists lessons_search_sync_upd on public.lessons;
create trigger lessons_search_sync_upd
  after update of body_md on public.lessons
  for each row when (old.body_md is distinct from new.body_md)
  execute function public.lessons_search_sync();

-- Bài học đã có (chạy lại thì tính lại).
insert into public.lesson_search (item_id, body_text, tsv, updated_at)
select l.item_id, t.v, public.search_lesson_tsv(t.v), now()
from public.lessons l
cross join lateral (select normalize(public.search_lesson_text(l.body_md), NFC) as v) as t
on conflict (item_id) do update
  set body_text = excluded.body_text, tsv = excluded.tsv, updated_at = excluded.updated_at;

-- Hàm phụ (không cấp cho client) ---------------------------------------------------------

-- Không gian hiện trong kết quả tìm kiếm của người gọi (S1–S3).
create or replace function public.search_space_visible(p_space_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.spaces s
    where s.id = p_space_id
      and s.status = 'published' and s.deleted_at is null
      and public.can_view_space(s.id)
      and (s.listed
           or public.can_edit_space(s.id)
           or exists (select 1 from public.space_members m
                      where m.space_id = s.id and m.user_id = auth.uid())
           or exists (select 1 from public.space_grants g
                      where g.space_id = s.id and g.user_id = auth.uid()
                        and g.password_version = s.password_version and g.expires_at > now()))
  );
$$;

-- Markdown → chữ thường (gần đúng, cho đoạn trích): bỏ rào code, ảnh / link giữ chữ, thẻ HTML,
-- dòng :::, dấu heading / trích dẫn / danh sách, ký hiệu nhấn mạnh, ống bảng; gộp khoảng trắng.
create or replace function public.search_strip_md(p text)
returns text
language sql
immutable
parallel safe
set search_path = ''
as $$
  select btrim(regexp_replace(
    regexp_replace(regexp_replace(regexp_replace(regexp_replace(regexp_replace(
    regexp_replace(regexp_replace(regexp_replace(regexp_replace(regexp_replace(
      coalesce(p, ''),
      '(```|~~~)[^\n]*', ' ', 'g'),
      '!?\[([^]\n]*)\]\([^)\n]*\)', '\1', 'g'),
      '\]\([^)\s]*\)', ' ', 'g'),
      '<[^>\n]*>', ' ', 'g'),
      '(^|\n)[ \t]*:::[^\n]*', '\1', 'g'),
      '(^|\n)[ \t]{0,3}#{1,6}[ \t]+', '\1', 'g'),
      '(^|\n)[ \t]*>+[ \t]?', '\1', 'g'),
      '(^|\n)[ \t]*([-+*]|[0-9]+[.)])[ \t]+', '\1', 'g'),
      '(\*\*|__|~~|[*`])', '', 'g'),
      '\||-{3,}', ' ', 'g'),
    '\s+', ' ', 'g'));
$$;

-- Đoạn trích quanh lần khớp đầu tiên của một trong các từ p_terms (đã chuẩn hoá, chỉ chữ / số;
-- mảng rỗng = trích từ đầu, không tìm). p_text phải là NFC (người gọi chuẩn hoá; body_text của
-- lesson_search lưu sẵn NFC để khỏi chuẩn hoá lại cả thân bài mỗi lần tìm). Tìm theo từng khúc 4096 ký tự (dừng ở khúc đầu tiên có chỗ
-- khớp, không gấp cả thân bài dài): mỗi khúc gấp bằng NFD + bỏ dấu kết hợp + chữ thường + đ → d,
-- giữ nguyên độ dài với chữ Việt / Latin (một ký tự NFC = một chữ gốc + dấu); khúc nào độ dài lệch
-- (Hangul, dấu đứng riêng, ký tự đổi độ dài khi lower) thì bỏ qua khúc đó. Vị trí khớp trên khúc gấp
-- = vị trí trên chuỗi gốc NFC. Mọi chỉ số đều kẹp trong [1, độ dài].
-- p_heading: kèm heading ATX gần nhất phía trên (chữ thô, client tính slug bằng svlf + lib/slug)
-- và heading_n = số heading cùng chữ đứng trước nó (để client đánh số -1, -2 như slugger). Thân bài
-- học phải qua search_lesson_text trước (fence đã thụt lề, setext đã đổi, :::quiz đã bỏ, LF).
create or replace function public.search_excerpt(p_text text, p_terms text[], p_width int,
                                                 p_heading boolean)
returns jsonb
language plpgsql
immutable
parallel safe
cost 1000
set search_path = ''
as $$
declare
  c_chunk constant int := 4096;
  v_src text := coalesce(p_text, '');
  v_len int;
  v_width int := least(greatest(coalesce(p_width, 200), 40), 1000);
  v_terms text[];
  v_off int := 1;
  v_piece text;
  v_fold text;
  v_best int;
  v_pos int := 0;
  v_p int;
  v_term text;
  v_start int;
  v_end int;
  v_raw text;
  v_snip text;
  v_heads text[];
  v_heading text;
  v_dup int := 0;
begin
  v_len := char_length(v_src);
  if v_len = 0 then
    return jsonb_build_object('excerpt', '', 'heading', null, 'heading_n', 0);
  end if;

  v_terms := array(select t from unnest(coalesce(p_terms, '{}'::text[])) as t
                   where t ~ '^[[:alnum:]]{1,100}$');
  while cardinality(v_terms) > 0 and v_pos = 0 and v_off <= v_len loop
    -- Khúc dư 100 ký tự để từ nằm vắt qua ranh giới khúc vẫn khớp.
    v_piece := substr(v_src, v_off, c_chunk + 100);
    v_fold := translate(lower(regexp_replace(normalize(v_piece, NFD),
                    '[\u0300-\u036f\u1ab0-\u1aff\u1dc0-\u1dff\u20d0-\u20ff\ufe20-\ufe2f]', '', 'g')),
                        'đ', 'd');
    if char_length(v_fold) = char_length(v_piece) then
      v_best := 0;
      foreach v_term in array v_terms loop
        -- Ưu tiên đầu từ; không có thì bất cứ đâu.
        v_p := regexp_instr(v_fold, '(?:^|[^[:alnum:]])(' || v_term || ')', 1, 1, 0, '', 1);
        if v_p = 0 then
          v_p := strpos(v_fold, v_term);
        end if;
        if v_p > 0 and (v_best = 0 or v_p < v_best) then
          v_best := v_p;
        end if;
      end loop;
      if v_best > 0 then
        v_pos := v_off + v_best - 1;
      end if;
    end if;
    v_off := v_off + c_chunk;
  end loop;
  v_pos := least(greatest(v_pos, 1), v_len);

  -- Bắt đầu khoảng 1/3 bề rộng trước chỗ khớp, lùi tới sau một khoảng trắng để khỏi cắt giữa chữ.
  v_start := greatest(1, v_pos - v_width / 3);
  if v_start > 1 then
    v_p := regexp_instr(substr(v_src, v_start, greatest(v_pos - v_start, 0)), '\s');
    if v_p > 0 then
      v_start := v_start + v_p;
    end if;
  end if;
  v_start := least(greatest(v_start, 1), v_len);

  -- Lấy dư gấp đôi (bỏ Markdown làm ngắn đi) rồi cắt lại theo bề rộng, ở ranh giới từ.
  v_raw := substr(v_src, v_start, v_width * 2);
  v_snip := public.search_strip_md(v_raw);
  if char_length(v_snip) > v_width then
    v_snip := left(v_snip, v_width);
    v_p := char_length(v_snip) - strpos(reverse(v_snip), ' ') + 1;
    if strpos(v_snip, ' ') > 0 and v_p > v_width / 2 then
      v_snip := left(v_snip, v_p - 1);
    end if;
    v_snip := rtrim(v_snip) || ' …';
  elsif v_start + v_width * 2 <= v_len then
    v_snip := v_snip || ' …';
  end if;
  if v_start > 1 and v_snip <> '' then
    v_snip := '… ' || v_snip;
  end if;

  if p_heading then
    -- Tới hết dòng chứa chỗ khớp (chỗ khớp nằm ngay trong heading thì heading là chính nó). Chỉ
    -- xét 1000 ký tự sau chỗ khớp (dòng heading không dài hơn), khỏi chép cả phần còn lại.
    v_p := strpos(substr(v_src, v_pos, 1000), E'\n');
    v_end := case when v_p = 0 then least(v_pos + 999, v_len) else v_pos + v_p - 2 end;
    v_end := least(greatest(v_end, 0), v_len);
    v_heads := array(
      select btrim(regexp_replace(r.m[2], '[ \t]+#+[ \t]*$', ''), E' \t\r')
      from regexp_matches(left(v_src, v_end), '(?:^|\n) {0,3}(#{1,6})[ \t]+([^\n]+)', 'g')
           with ordinality as r(m, n)
      order by r.n);
    if cardinality(v_heads) > 0 then
      v_heading := nullif(v_heads[cardinality(v_heads)], '');
      if v_heading is not null then
        select count(*)::int - 1 into v_dup from unnest(v_heads) as h(t) where h.t = v_heading;
        v_heading := left(v_heading, 200);
      end if;
    end if;
  end if;

  return jsonb_build_object('excerpt', v_snip, 'heading', v_heading,
                            'heading_n', case when v_heading is null then 0 else v_dup end);
end;
$$;

-- RPC -----------------------------------------------------------------------------------

-- Tìm toàn site. p_q: chuỗi người dùng gõ (cú pháp websearch: "cụm từ", -loại trừ, or); từ cuối
-- khớp tiền tố khi gõ dở. p_types: lọc theo kind ('space', 'lesson', 'quiz', 'question', 'pdf',
-- 'html', 'link'); null = tất cả. Trả {hits: [...], total_estimate}. Lỗi: invalid_input (detail q /
-- limit / offset / types).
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

-- Quyền hàm ---------------------------------------------------------------------------

-- Hai hàm trong biểu thức index: mọi role ghi bảng (anon / authenticated qua API, service_role của
-- Edge Function) phải gọi được, nếu không INSERT / UPDATE spaces, items, questions hỏng. Thân bài học
-- tính trong trigger security definer (lessons_search_sync) nên các hàm của nó không cấp cho client.
revoke all on function public.search_normalize(text) from public;
revoke all on function public.question_options_text(jsonb) from public;
grant execute on function public.search_normalize(text) to anon, authenticated, service_role;
grant execute on function public.question_options_text(jsonb) to anon, authenticated, service_role;

revoke all on function public.search_space_visible(uuid) from public, anon, authenticated;
revoke all on function public.search_lesson_text(text) from public, anon, authenticated;
revoke all on function public.search_lesson_tsv(text) from public, anon, authenticated;
revoke all on function public.lessons_search_sync() from public, anon, authenticated;
revoke all on function public.search_strip_md(text) from public, anon, authenticated;
revoke all on function public.search_excerpt(text, text[], int, boolean)
  from public, anon, authenticated;
revoke all on function public.search_content(text, uuid, text[], int, int) from public;
grant execute on function public.search_content(text, uuid, text[], int, int) to anon, authenticated;

-- PostgREST nạp lại schema (hàm mới).
notify pgrst, 'reload schema';

-- Ghi sổ ------------------------------------------------------------------------------

insert into public.app_migrations (id) values ('019_search') on conflict (id) do nothing;

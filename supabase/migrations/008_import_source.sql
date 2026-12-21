-- 008: import_quiz ghi nguồn lần nhập (06 §4 quizzes.source, 08 §6): via / mẫu / version mẫu.
-- 007 (đã chạy) luôn ghi đè source = { format, version, importedAt } và bỏ qua p_payload.source.
-- Không sửa file đã chạy: đổi tên hàm cũ thành import_quiz_core (giữ nguyên thân), hàm
-- import_quiz mới gọi nó rồi gộp thêm các khoá nguồn hợp lệ. Cùng chữ ký, frontend cũ vẫn chạy.

alter function public.import_quiz(uuid, jsonb, text) rename to import_quiz_core;
revoke all on function public.import_quiz_core(uuid, jsonb, text) from public, anon, authenticated;

create or replace function public.import_quiz(p_item_id uuid, p_payload jsonb, p_mode text)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_result jsonb;
  v_src jsonb;
  v_extra jsonb := '{}'::jsonb;
begin
  -- Quyền, kiểm dữ liệu và ghi câu hỏi: y như 007 (lỗi nào ném ra ở đây thì không ghi gì).
  v_result := public.import_quiz_core(p_item_id, p_payload, p_mode);

  -- Chỉ nhận khoá đã biết, giá trị hợp lệ; còn lại bỏ qua (không báo lỗi để client cũ / mới
  -- gửi gì cũng không làm hỏng lần nhập).
  v_src := p_payload -> 'source';
  if jsonb_typeof(v_src) = 'object' then
    if v_src ->> 'via' in ('ai-paste', 'file', 'legacy') then
      v_extra := v_extra || jsonb_build_object('via', v_src ->> 'via');
    end if;
    if jsonb_typeof(v_src -> 'template') = 'string'
       and (v_src ->> 'template') ~ '^[a-z0-9]+(-[a-z0-9]+)*$'
       and char_length(v_src ->> 'template') <= 40 then
      v_extra := v_extra || jsonb_build_object('template', v_src ->> 'template');
    end if;
    if jsonb_typeof(v_src -> 'templateVersion') = 'number'
       and (v_src ->> 'templateVersion') ~ '^[1-9][0-9]{0,3}$' then
      v_extra := v_extra || jsonb_build_object('templateVersion', (v_src ->> 'templateVersion')::int);
    end if;
  end if;

  if v_extra <> '{}'::jsonb then
    update public.quizzes q
    set source = coalesce(q.source, '{}'::jsonb) || v_extra
    where q.item_id = p_item_id;
  end if;

  return v_result;
end;
$$;

revoke all on function public.import_quiz(uuid, jsonb, text) from public, anon, authenticated;
grant execute on function public.import_quiz(uuid, jsonb, text) to authenticated;

insert into public.app_migrations (id) values ('008_import_source') on conflict (id) do nothing;

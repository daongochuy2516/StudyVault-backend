-- 028_open_bank.sql · Công tắc "Cho người học xem toàn bộ kho đáp án" (D-66)
--
-- Làm gì:     quiz_settings_clean nhận thêm khoá `openBank` (boolean) trong quizzes.settings. Thiếu
--             khoá = tắt, như trước. Chỉ là luật giao diện của quiz có cả luyện tập và thi thử: quiz
--             đó vốn đã gửi đáp án cho người học qua get_quiz_content `practice`. Quiz kín (chỉ thi)
--             không đổi: server vẫn không gửi đáp án dù khoá này bật.
-- Chạy trước: 023_exam_grading (thân mới nhất của quiz_settings_clean).
-- Chạy lại:   an toàn (create or replace).
-- Tương thích ngược (D-19): chỉ nhận thêm khoá; frontend cũ bỏ qua khoá lạ.
--
-- Đặc tả: docs/project/baseline/12-decisions.md D-66; 09-ui-ux.md §3.4.

-- Thân của 023 + khoá openBank.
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
    elsif v_key in ('showExplanationInExam', 'examAccountsOnly', 'openBank') then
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

insert into public.app_migrations (id) values ('028_open_bank') on conflict (id) do nothing;

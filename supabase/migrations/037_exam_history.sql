-- 037_exam_history.sql · Danh sách bài thi đã nộp của tôi (P6-46, D-75)
--
-- Làm gì:     my_exam_history: các bài thi đã nộp của tài khoản đang gọi, mới nộp trước, của một quiz
--             hoặc của mọi quiz (p_quiz_id null, trang "Của tôi"). Chỉ có điểm và mã phiên; không có câu
--             hỏi, lựa chọn, đáp án. Mở từng bài vẫn qua get_exam_paper + get_exam_review (không đổi):
--             đúng chủ phiên, quiz còn xem được, đáp án theo công tắc showExplanationInExam lúc xem.
--             Khách không gọi được (phiên khách chỉ giữ 12 giờ, mở bằng bí mật trên máy).
-- Chạy trước: 010_progress (progress_require_account, progress_score_pct), 023_exam_grading,
--             030_fixed_exam_time (auto_submitted).
-- Chạy lại:   an toàn (create or replace).
-- Tương thích ngược (D-19): chỉ thêm hàm mới.
--
-- Đặc tả: docs/project/baseline/12-decisions.md D-75; 04-access-control.md; 09-ui-ux.md §3.4.

create or replace function public.my_exam_history(p_quiz_id uuid default null, p_limit int default 100)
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
  if p_quiz_id is not null
     and (not exists (select 1 from public.quizzes q where q.item_id = p_quiz_id)
          or not public.can_view_item(p_quiz_id)) then
    raise exception 'not_found' using errcode = 'P0001';
  end if;

  return (
    -- Kiểm quyền một lần cho mỗi quiz, không phải mỗi bài.
    with viewable as materialized (
      select i.id, i.slug, i.title, sp.slug as space_slug, sp.title as space_title
      from (select distinct e.quiz_id from public.exam_sessions e
            where e.user_id = v_uid and e.submitted_at is not null
              and (p_quiz_id is null or e.quiz_id = p_quiz_id)) as d
      join public.items i on i.id = d.quiz_id
      join public.spaces sp on sp.id = i.space_id
      where i.deleted_at is null and sp.deleted_at is null and public.can_view_item(i.id)
    ),
    mine as (
      select s.id, s.submitted_at, s.correct, s.wrong, s.blank, s.total, s.duration_s,
             s.late, s.auto_submitted, s.time_unverified,
             v.id as quiz_id, v.slug, v.title, v.space_slug, v.space_title,
             count(*) over () as n
      from public.exam_sessions s
      join viewable v on v.id = s.quiz_id
      where s.user_id = v_uid and s.submitted_at is not null
      order by s.submitted_at desc, s.id
      limit least(greatest(coalesce(p_limit, 100), 1), 200)
    )
    select jsonb_build_object(
      -- Tổng số bài, kể cả bài cũ hơn không nằm trong danh sách.
      'total', coalesce(max(m.n), 0),
      'sessions', coalesce(jsonb_agg(jsonb_build_object(
          'session_id', m.id,
          'quiz_id', m.quiz_id,
          'item_slug', m.slug,
          'title', m.title,
          'space_slug', m.space_slug,
          'space_title', m.space_title,
          'submitted_at', m.submitted_at,
          'score_pct', public.progress_score_pct(m.correct, m.total),
          'correct', m.correct,
          'wrong', m.wrong,
          'blank', m.blank,
          'total', m.total,
          'duration_s', m.duration_s,
          'late', m.late,
          'auto_submitted', m.auto_submitted,
          'time_unverified', m.time_unverified)
        order by m.submitted_at desc, m.id), '[]'::jsonb))
    from mine m);
end;
$$;

-- Quyền hàm ----------------------------------------------------------------------------------------

revoke all on function public.my_exam_history(uuid, int) from public, anon, authenticated;
grant execute on function public.my_exam_history(uuid, int) to authenticated;

notify pgrst, 'reload schema';

insert into public.app_migrations (id) values ('037_exam_history') on conflict (id) do nothing;

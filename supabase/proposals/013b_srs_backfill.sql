-- 013b_srs_backfill.sql · ĐỀ XUẤT, CHƯA CHẠY: xếp lịch ôn cho dòng question_stats có từ trước 013 (P6-12, D-38).
--
-- Không nằm trong supabase/migrations vì sửa hàng loạt dữ liệu của người học (CLAUDE.md: phải hỏi
-- chủ dự án trước). Không chạy thì vẫn đúng: dòng cũ có lịch ngay lần trả lời kế tiếp; chỉ là thẻ
-- "Hôm nay cần ôn" trống cho tới lúc đó. Duyệt rồi thì chép thành file migration số kế tiếp (ví dụ
-- 0NN_srs_backfill.sql), đổi id ghi sổ bên dưới theo tên file đó, chạy bằng `npm run db -- migrate`.
--
-- Làm gì (chỉ dòng chưa có lịch, due_at is null; không đổi bộ đếm nên trigger question_stats_srs
-- không chạy):
--   - câu sai còn lại (wrong > 0 và last_ok = false): đến hạn ngay (due_at = now()), khoảng 1 ngày,
--     reps 0, ease 2.3 như vừa sai một lần;
--   - câu đã trả lời, lần gần nhất đúng (last_ok = true): đến hạn 1 ngày sau lần trả lời gần nhất,
--     reps 1, khoảng 1 ngày, ease giữ mặc định 2.5;
--   - còn lại (dòng chỉ đánh dấu, đã xoá danh sách câu sai…): giữ nguyên, không có lịch.
-- Chạy trước: 013_srs. Chạy lại: an toàn (chỉ đụng dòng due_at is null).

update public.question_stats
set due_at = now(),
    srs_reps = 0,
    srs_interval_days = 1,
    srs_ease = 2.3
where due_at is null and wrong > 0 and last_ok = false;

update public.question_stats
set due_at = coalesce(last_answered_at, now()) + interval '1 day',
    srs_reps = 1,
    srs_interval_days = 1
where due_at is null and last_ok = true and correct > 0;

insert into public.app_migrations (id) values ('0NN_srs_backfill') on conflict (id) do nothing;

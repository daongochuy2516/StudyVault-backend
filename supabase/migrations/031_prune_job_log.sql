-- 031_prune_job_log.sql · Xoá nhật ký chạy nền cũ hơn 7 ngày (P6-37, D-69)
--
-- Làm gì:     job pg_cron `studyvault-prune-job-log` 04:30 UTC hằng ngày xoá dòng cũ hơn 7 ngày trong
--             cron.job_run_details. Từ 030 có job chạy mỗi phút nên bảng này thêm khoảng 1.440 dòng
--             mỗi ngày, pg_cron không tự dọn.
-- Giữ lại:    lần chạy gần nhất của mỗi job, dù cũ hơn 7 ngày: /admin/status hiện lần chạy gần nhất, mà
--             có job chỉ chạy mỗi tuần. Số lần lỗi trên trang đó cũng chỉ tính 7 ngày.
-- Không đụng: bài làm, tiến độ và mọi bảng trong schema public.
-- Chạy trước: 030_fixed_exam_time.
-- Chạy lại:   an toàn (create or replace, cron.schedule ghi đè cùng tên).
-- Tương thích ngược (D-19): không đổi gì với frontend.
--
-- Chủ dự án duyệt việc xoá 2026-12-23. Đặc tả: docs/project/baseline/12-decisions.md D-69.

create or replace function public.prune_job_log()
returns int
language plpgsql
volatile
set search_path = ''
as $$
declare
  v_deleted int;
begin
  delete from cron.job_run_details d
  where coalesce(d.end_time, d.start_time) < now() - interval '7 days'
    and d.runid not in (
      select max(x.runid)
      from cron.job_run_details x
      join cron.job j on j.jobid = x.jobid
      group by x.jobid
    );
  get diagnostics v_deleted = row_count;
  return v_deleted;
end;
$$;

revoke all on function public.prune_job_log() from public, anon, authenticated;

select cron.schedule('studyvault-prune-job-log', '30 4 * * *', 'select public.prune_job_log()');

insert into public.app_migrations (id) values ('031_prune_job_log') on conflict (id) do nothing;

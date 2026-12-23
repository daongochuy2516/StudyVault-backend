-- 031_prune_job_log (D-69): xoá nhật ký pg_cron cũ hơn 7 ngày, giữ lần chạy gần nhất của mỗi job.
begin;

create extension if not exists pgtap with schema extensions;

select * from no_plan();

select is((select schedule || ' | ' || command from cron.job
           where jobname = 'studyvault-prune-job-log'),
  '30 4 * * * | select public.prune_job_log()', 'Job dọn nhật ký chạy 04:30 UTC hằng ngày');
select ok(not has_function_privilege('anon', 'public.prune_job_log()', 'execute')
          and not has_function_privilege('authenticated', 'public.prune_job_log()', 'execute'),
  'Client không gọi được prune_job_log');

-- Job mỗi phút có bản ghi mới; job mỗi tuần chỉ có bản ghi cũ; job đã gỡ (không còn trong cron.job).
create temp table j as
select (select jobid from cron.job where jobname = 'studyvault-finalize-exams') as often,
       (select jobid from cron.job where jobname = 'studyvault-cleanup-access') as weekly,
       (select max(jobid) + 1000 from cron.job) as gone;

delete from cron.job_run_details;
insert into cron.job_run_details (jobid, runid, database, username, command, status, start_time, end_time)
select v.jobid, v.runid, current_database(), current_user, 'select 1', v.status,
       now() - v.age, case when v.ended then now() - v.age end
from j, lateral (values
  (j.often, 900000001, 'succeeded', interval '8 days', true),
  (j.often, 900000002, 'failed', interval '7 days 1 minute', true),
  (j.often, 900000003, 'running', interval '9 days', false),
  (j.often, 900000004, 'failed', interval '6 days 23 hours', true),
  (j.often, 900000005, 'succeeded', interval '1 minute', true),
  (j.weekly, 900000006, 'succeeded', interval '20 days', true),
  (j.weekly, 900000007, 'succeeded', interval '13 days', true),
  (j.gone, 900000008, 'succeeded', interval '8 days', true)
) as v (jobid, runid, status, age, ended);

select is(public.prune_job_log(), 5, 'Xoá đúng số dòng cũ');
select results_eq(
  'select runid::bigint from cron.job_run_details where runid >= 900000001 order by runid',
  array[900000004, 900000005, 900000007]::bigint[],
  'Giữ dòng trong 7 ngày và lần chạy gần nhất của job mỗi tuần');
select is(public.prune_job_log(), 0, 'Chạy lại không xoá thêm');
select ok(exists (select 1 from public.app_migrations where id = '031_prune_job_log'),
  'Đã ghi app_migrations');

select * from finish();
rollback;

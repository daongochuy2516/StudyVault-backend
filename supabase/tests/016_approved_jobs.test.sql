-- 016_approved_jobs: hai job pg_cron đã lên lịch, job 010 còn nguyên, backfill SRS chỉ điền dòng chưa có lịch.
begin;

create extension if not exists pgtap with schema extensions;

select * from no_plan();

select is((select schedule from cron.job where jobname = 'studyvault-prune-imports'), '10 4 * * *',
  'Job dọn lịch sử nhập chạy 04:10 hằng ngày');
select is((select command from cron.job where jobname = 'studyvault-prune-imports'),
  'select public.prune_import_runs()', 'Job dọn lịch sử nhập gọi prune_import_runs');
select is((select schedule from cron.job where jobname = 'studyvault-purge-trash'), '20 4 * * *',
  'Job xoá hẳn thùng rác chạy 04:20 hằng ngày');
select is((select command from cron.job where jobname = 'studyvault-purge-trash'),
  'select public.purge_expired_trash()', 'Job xoá hẳn thùng rác gọi purge_expired_trash');
select is((select count(*)::int from cron.job where jobname = 'studyvault-cleanup-progress'), 1,
  'Job dọn lượt dở (010) vẫn còn');
select ok(exists (select 1 from public.app_migrations where id = '016_approved_jobs'), 'Đã ghi sổ 016');
select is((select count(*)::int from public.question_stats where due_at is null and wrong > 0 and last_ok = false), 0,
  'Không còn câu sai lần cuối mà chưa có lịch ôn');
select is((select count(*)::int from public.question_stats where due_at is null and last_ok = true and correct > 0), 0,
  'Không còn câu đúng lần cuối mà chưa có lịch ôn');

select * from finish();
rollback;

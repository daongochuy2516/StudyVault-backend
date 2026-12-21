-- 016_approved_jobs: các job dữ liệu chủ dự án đã duyệt ngày 2026-12-21 (gộp từ supabase/proposals/
-- 012b_prune_imports, 013b_srs_backfill, 015b_purge_trash; xem các file đó để biết chi tiết).
--   1. pg_cron 'studyvault-prune-imports' 04:10 UTC hằng ngày: public.prune_import_runs() (012, D-37).
--   2. Điền lịch ôn SM-2 cho question_stats có sẵn (chỉ dòng due_at is null; 013, D-38).
--   3. pg_cron 'studyvault-purge-trash' 04:20 UTC hằng ngày: public.purge_expired_trash() (015, D-42).
-- Job 'studyvault-cleanup-progress' (010, D-33) giữ nguyên. Chạy lại an toàn.

select cron.schedule('studyvault-prune-imports', '10 4 * * *', 'select public.prune_import_runs()');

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

select cron.schedule('studyvault-purge-trash', '20 4 * * *', 'select public.purge_expired_trash()');

insert into public.app_migrations (id) values ('016_approved_jobs') on conflict (id) do nothing;

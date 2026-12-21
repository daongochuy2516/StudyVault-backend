-- KHÔNG DUYỆT (chủ dự án 2026-12-21): giữ nhật ký thao tác lâu dài. Giữ file để tham khảo; đừng chạy.
-- 017b_prune_audit (ĐỀ XUẤT, CHƯA CHẠY): job pg_cron xoá nhật ký thao tác cũ hơn 180 ngày.
-- Chờ chủ dự án duyệt (có xoá dữ liệu, D-43). Duyệt xong: chép vào migration mới (vd. gộp như
-- 016_approved_jobs) rồi chạy bằng `npm run db -- migrate`. Đổi thời hạn = sửa audit_retention()
-- trong migration mới (create or replace), không sửa 017.
--   Lịch: 04:30 UTC Chủ nhật hằng tuần (sau prune-imports 04:10, purge-trash 04:20).
--   Gọi: public.prune_audit_logs() (017_audit; xoá audit_logs có created_at < now() - 180 ngày,
--   trả số dòng đã xoá). Chạy lại an toàn: cron.schedule cùng tên thì thay lịch cũ.

select cron.schedule('studyvault-prune-audit', '30 4 * * 0', 'select public.prune_audit_logs()');

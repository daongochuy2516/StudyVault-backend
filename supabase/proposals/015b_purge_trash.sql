-- 015b_purge_trash.sql · ĐỀ XUẤT, CHƯA CHẠY: job pg_cron xoá vĩnh viễn thùng rác quá 30 ngày (P6-04, D-42).
--
-- Không nằm trong supabase/migrations vì có xoá dữ liệu theo lịch: chủ dự án duyệt trước khi chạy
-- lên prod. Duyệt rồi thì chép thành file migration số kế tiếp (ví dụ 0NN_purge_trash.sql), đổi id
-- ghi sổ bên dưới theo tên file đó, chạy bằng `npm run db -- migrate`.
--
-- Làm gì: mỗi ngày 04:20 UTC gọi public.purge_expired_trash() (định nghĩa ở 015_trash):
--   - không gian và mục nằm trong thùng rác quá 30 ngày (deleted_at < now() - 30 ngày) bị xoá
--     hẳn, kéo theo câu hỏi, lượt làm bài, tiến độ, bài học, file, ảnh, ghi chú, lịch sử nhập
--     (cascade). Không khôi phục được nữa, trừ khi phục hồi bản sao lưu;
--   - đường dẫn file trên R2 của chúng được đưa vào storage_gc_queue; trang /admin/trash của admin
--     dọn file trên R2 khi được mở.
-- Chưa duyệt thì thùng rác không tự dọn: dòng nằm đó tới khi người quản lý bấm "Xoá vĩnh viễn".
-- Chạy trước: 015_trash. Chạy lại: an toàn (cron.schedule cùng tên thì ghi đè).
--
-- Trước khi duyệt: đếm dòng sẽ bị xoá ngay ở lần chạy đầu (dòng xoá mềm từ trước 015 cũng tính):
--   npm run db -- sql "select (select count(*) from public.spaces where deleted_at < now() - interval '30 days') as spaces, (select count(*) from public.items where deleted_at < now() - interval '30 days') as items"
-- Kiểm dòng chết của hàng đợi R2 (đã nhận 10 lần mà chưa xoá được):
--   npm run db -- sql "select id, area, path, attempts from public.storage_gc_queue where attempts >= public.storage_gc_max_attempts()"

select cron.schedule('studyvault-purge-trash', '20 4 * * *', 'select public.purge_expired_trash()');

insert into public.app_migrations (id) values ('0NN_purge_trash') on conflict (id) do nothing;

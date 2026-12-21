-- 012b_prune_imports.sql · ĐỀ XUẤT, CHƯA CHẠY: job pg_cron dọn lịch sử nhập (P6-07, D-37).
--
-- Không nằm trong supabase/migrations vì có xoá dữ liệu theo lịch: chủ dự án duyệt trước khi chạy
-- lên prod. Duyệt rồi thì chép thành file migration số kế tiếp (ví dụ 0NN_prune_imports.sql), đổi id
-- ghi sổ bên dưới theo tên file đó, chạy bằng `npm run db -- migrate`.
--
-- Làm gì: mỗi ngày 04:10 UTC gọi public.prune_import_runs() (định nghĩa ở 012_import_history):
--   - giữ 20 lần nhập mới nhất của mỗi mục, xoá các lần cũ hơn (mất khả năng xem lịch sử cũ), trừ
--     lần mới nhất chưa hoàn tác của mục: đó là lần duy nhất hoàn tác được, nên luôn được giữ kể cả
--     khi 20 lần mới hơn đều đã hoàn tác;
--   - bỏ ảnh chụp (snapshot) của lần nhập quá 90 ngày, đặt undoable = false.
-- Chạy trước: 012_import_history. Chạy lại: an toàn (cron.schedule cùng tên thì ghi đè).

select cron.schedule('studyvault-prune-imports', '10 4 * * *', 'select public.prune_import_runs()');

insert into public.app_migrations (id) values ('0NN_prune_imports') on conflict (id) do nothing;

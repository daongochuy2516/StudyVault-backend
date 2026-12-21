#!/bin/sh
# Sao lưu database và Storage của Supabase self-host (D-24). Chạy bằng root từ cron, ví dụ:
#   15 3 * * * PROJECT_DIR=/home/ubuntu/workspace/studyvault/supabase-project /home/ubuntu/workspace/studyvault/backup.sh >> /var/log/studyvault-backup.log 2>&1
# Bản sao lưu nằm cùng VPS: hỏng VPS là mất cả bản sao. Chép định kỳ ra ngoài (máy cá nhân, R2, Drive).
set -eu

PROJECT_DIR="${PROJECT_DIR:-/home/ubuntu/workspace/studyvault/supabase-project}"
BACKUP_DIR="${BACKUP_DIR:-/var/backups/studyvault}"
KEEP_DAYS="${KEEP_DAYS:-14}"
DB_CONTAINER="${DB_CONTAINER:-supabase-db}"
STAMP=$(date +%Y%m%d-%H%M%S)

PGPASSWORD=$(grep '^POSTGRES_PASSWORD=' "$PROJECT_DIR/.env" | cut -d= -f2-)
if [ -z "$PGPASSWORD" ]; then
  echo "$(date -Is) Không đọc được POSTGRES_PASSWORD trong $PROJECT_DIR/.env" >&2
  exit 1
fi

umask 077
mkdir -p "$BACKUP_DIR"

# supabase_admin là superuser của bản self-host (mật khẩu = POSTGRES_PASSWORD); role postgres
# không đọc được hết các schema nội bộ. Mật khẩu đi qua biến môi trường, không nằm trong tham số
# dòng lệnh (ps / /proc/<pid>/cmdline đọc được).
# Không sao lưu dữ liệu của muối và mã băm thống kê lượt xem (021_ops_stats, D-47): có muối là dò
# lại được IPv4 từ mã băm, nên chúng không được nằm 14 ngày trong bản sao lưu. Khôi phục thì các
# bảng này rỗng: record_view tự tạo muối mới, chỉ mất việc chống trùng của ngày hôm đó. Bảng chưa
# có (021 chưa chạy) thì pg_dump bỏ qua tên này.
export PGPASSWORD
docker exec -e PGPASSWORD "$DB_CONTAINER" \
  pg_dump -h 127.0.0.1 -U supabase_admin -d postgres -Fc \
    --exclude-table-data=public.view_salts \
    --exclude-table-data=public.view_seen \
    --exclude-table-data=public.view_ip_day \
  > "$BACKUP_DIR/db-$STAMP.dump.part"
mv "$BACKUP_DIR/db-$STAMP.dump.part" "$BACKUP_DIR/db-$STAMP.dump"

tar -C "$PROJECT_DIR/volumes" -czf "$BACKUP_DIR/storage-$STAMP.tgz" storage

find "$BACKUP_DIR" -type f -name 'db-*.dump' -mtime +"$KEEP_DAYS" -delete
find "$BACKUP_DIR" -type f -name 'storage-*.tgz' -mtime +"$KEEP_DAYS" -delete
find "$BACKUP_DIR" -type f -name '*.part' -delete

echo "$(date -Is) Đã sao lưu: db-$STAMP.dump, storage-$STAMP.tgz"

# Báo tình trạng cho trang /admin/status (P6-23, D-47): ghi public.ops_status key 'backup'. Trang
# cảnh báo khi dòng này cũ hơn 26 giờ (cron hỏng, sao lưu lỗi giữa chừng vì set -e dừng trước khi
# tới đây). Lỗi ở bước này không làm hỏng lần sao lưu đã xong. Bảng chưa có (021 chưa chạy) thì
# psql báo lỗi và bỏ qua. Chỉ số và tên container: không có bí mật nào trong JSON.
DB_BYTES=$(stat -c %s "$BACKUP_DIR/db-$STAMP.dump" 2>/dev/null || echo 0)
STORAGE_BYTES=$(stat -c %s "$BACKUP_DIR/storage-$STAMP.tgz" 2>/dev/null || echo 0)
# df -P: dòng 2 = <fs> <tổng KB> <đã dùng KB> <còn KB> <dùng %> <mount>
DISK=$(df -Pk "$BACKUP_DIR" | awk 'NR == 2 { sub("%", "", $5); printf "%d %.0f %.0f\n", $5, $4 * 1024, $2 * 1024 }')
DISK_PCT=$(echo "$DISK" | cut -d' ' -f1)
DISK_FREE=$(echo "$DISK" | cut -d' ' -f2)
DISK_TOTAL=$(echo "$DISK" | cut -d' ' -f3)
# Container của bản self-host (tên supabase-*, gồm supabase-edge-gw; stack test supabase_*_studyvault
# không khớp): tổng, số đang chạy, tên các container unhealthy / khởi động lại / đã dừng.
PS_OUT=$(docker ps -a --filter name=supabase- --format '{{.Names}} {{.Status}}' 2>/dev/null || true)
C_TOTAL=$(printf '%s\n' "$PS_OUT" | grep -c . || true)
C_UP=$(printf '%s\n' "$PS_OUT" | grep -c ' Up ' || true)
BAD=$(printf '%s\n' "$PS_OUT" | grep -E 'unhealthy|Restarting|Exited|Dead' | cut -d' ' -f1 \
  | grep -E '^[A-Za-z0-9_.-]+$' | head -20 | awk 'BEGIN { ORS = "" } { if (NR > 1) print ","; print "\"" $0 "\"" }')
PAYLOAD=$(printf '{"ok":true,"at":"%s","db_file":"db-%s.dump","db_bytes":%s,"storage_bytes":%s,"disk_used_pct":%s,"disk_free_bytes":%s,"disk_total_bytes":%s,"containers_total":%s,"containers_up":%s,"containers_bad":[%s],"keep_days":%s}' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$STAMP" "${DB_BYTES:-0}" "${STORAGE_BYTES:-0}" \
  "${DISK_PCT:-0}" "${DISK_FREE:-0}" "${DISK_TOTAL:-0}" "${C_TOTAL:-0}" "${C_UP:-0}" "$BAD" "$KEEP_DAYS")
# JSON đi qua biến psql (:'payload' tự đặt nháy), không ghép vào chuỗi SQL.
printf '%s\n' "insert into public.ops_status (key, value, updated_at) values ('backup', :'payload'::jsonb, now()) on conflict (key) do update set value = excluded.value, updated_at = excluded.updated_at;" \
  | docker exec -i -e PGPASSWORD "$DB_CONTAINER" \
      psql -h 127.0.0.1 -U supabase_admin -d postgres -X -q -v ON_ERROR_STOP=1 -v payload="$PAYLOAD" \
  || echo "$(date -Is) Không ghi được ops_status (021_ops_stats đã chạy chưa?)" >&2

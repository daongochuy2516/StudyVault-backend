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
export PGPASSWORD
docker exec -e PGPASSWORD "$DB_CONTAINER" \
  pg_dump -h 127.0.0.1 -U supabase_admin -d postgres -Fc \
  > "$BACKUP_DIR/db-$STAMP.dump.part"
mv "$BACKUP_DIR/db-$STAMP.dump.part" "$BACKUP_DIR/db-$STAMP.dump"

tar -C "$PROJECT_DIR/volumes" -czf "$BACKUP_DIR/storage-$STAMP.tgz" storage

find "$BACKUP_DIR" -type f -name 'db-*.dump' -mtime +"$KEEP_DAYS" -delete
find "$BACKUP_DIR" -type f -name 'storage-*.tgz' -mtime +"$KEEP_DAYS" -delete
find "$BACKUP_DIR" -type f -name '*.part' -delete

echo "$(date -Is) Đã sao lưu: db-$STAMP.dump, storage-$STAMP.tgz"

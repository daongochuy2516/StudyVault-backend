#!/bin/sh
# Sao lưu theo yêu cầu lên R2 (P6-34, D-59): admin bấm "Sao lưu lên R2" ở /admin/status → dòng
# pending trong public.backup_requests (027). Cron của root chạy script này mỗi phút:
#   * * * * * PROJECT_DIR=/home/ubuntu/workspace/studyvault/supabase-project /home/ubuntu/workspace/studyvault/backup-r2.sh >> /var/log/studyvault-backup.log 2>&1
# Không có yêu cầu thì thoát im lặng. Có thì: backup_claim() → backup.sh (pg_dump + nén Storage,
# ghi ops_status) → gói db-*.dump + storage-*.tgz thành tar, mã hoá AES-256 (openssl, khoá trong
# backup-r2.key cạnh script, chỉ root đọc; bản sao khoá ở máy chủ dự án) → PUT lên
# <bucket>/studyvault/backups/studyvault-<stamp>.tar.enc (curl --aws-sigv4, khoá R2 đi qua stdin,
# không nằm trên dòng lệnh) → backup_finish(). Bucket là của bên thứ ba nên chỉ đẩy bản đã mã hoá.
# Giải mã:
#   openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -pass file:backup-r2.key -in studyvault-<stamp>.tar.enc | tar -x
set -eu

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
PROJECT_DIR="${PROJECT_DIR:-/home/ubuntu/workspace/studyvault/supabase-project}"
BACKUP_DIR="${BACKUP_DIR:-/var/backups/studyvault}"
DB_CONTAINER="${DB_CONTAINER:-supabase-db}"
KEY_FILE="${KEY_FILE:-$SCRIPT_DIR/backup-r2.key}"
LOCK_FILE="${LOCK_FILE:-/run/studyvault-backup-r2.lock}"

# Một lần chạy mỗi lúc (lần sao lưu dài hơn một phút không bị cron chạy chồng).
exec 9>"$LOCK_FILE"
flock -n 9 || exit 0

envget() { grep "^$1=" "$PROJECT_DIR/.env" | head -n1 | cut -d= -f2-; }

PGPASSWORD=$(envget POSTGRES_PASSWORD)
export PGPASSWORD
psql_q() {
  docker exec -i -e PGPASSWORD "$DB_CONTAINER" \
    psql -h 127.0.0.1 -U supabase_admin -d postgres -X -q -At -v ON_ERROR_STOP=1 "$@"
}

ID=$(echo "select public.backup_claim();" | psql_q)
[ -n "$ID" ] || exit 0
case "$ID" in *[!0-9]*) echo "$(date -Is) backup_claim trả giá trị lạ" >&2; exit 1 ;; esac

TMP=""
finish_fail() {
  echo "$(date -Is) Sao lưu R2 #$ID lỗi: $1" >&2
  printf '%s\n' "select public.backup_finish(:id, false, null, null, :'err');" \
    | psql_q -v id="$ID" -v err="$1" || true
  [ -n "$TMP" ] && rm -f "$TMP"
  exit 1
}

R2_ENDPOINT=$(envget STUDYVAULT_R2_ENDPOINT)
R2_BUCKET=$(envget STUDYVAULT_R2_BUCKET)
R2_ID=$(envget STUDYVAULT_R2_ACCESS_KEY_ID)
R2_SECRET=$(envget STUDYVAULT_R2_SECRET_ACCESS_KEY)
[ -n "$R2_ENDPOINT" ] && [ -n "$R2_BUCKET" ] && [ -n "$R2_ID" ] && [ -n "$R2_SECRET" ] \
  || finish_fail "thiếu STUDYVAULT_R2_* trong .env"
[ -s "$KEY_FILE" ] || finish_fail "thiếu khoá mã hoá backup-r2.key"

OUT=$(PROJECT_DIR="$PROJECT_DIR" BACKUP_DIR="$BACKUP_DIR" DB_CONTAINER="$DB_CONTAINER" \
  "$SCRIPT_DIR/backup.sh" 2>&1) || finish_fail "backup.sh lỗi: $(printf '%s' "$OUT" | tail -n1 | cut -c1-300)"
printf '%s\n' "$OUT"
STAMP=$(printf '%s\n' "$OUT" | sed -n 's/.*db-\([0-9]\{8\}-[0-9]\{6\}\)\.dump.*/\1/p' | tail -n1)
[ -n "$STAMP" ] || finish_fail "không đọc được tên bản sao lưu từ backup.sh"
[ -s "$BACKUP_DIR/db-$STAMP.dump" ] && [ -f "$BACKUP_DIR/storage-$STAMP.tgz" ] \
  || finish_fail "không thấy db-$STAMP.dump / storage-$STAMP.tgz"

umask 077
TMP=$(mktemp "$BACKUP_DIR/r2-$STAMP.XXXXXX")
tar -C "$BACKUP_DIR" -cf - "db-$STAMP.dump" "storage-$STAMP.tgz" \
  | openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt -pass "file:$KEY_FILE" -out "$TMP" \
  || finish_fail "mã hoá lỗi"
SIZE=$(stat -c %s "$TMP")

KEY="studyvault/backups/studyvault-$STAMP.tar.enc"
URL="${R2_ENDPOINT%/}/$R2_BUCKET/$KEY"
HTTP=$(printf 'user = "%s:%s"\n' "$R2_ID" "$R2_SECRET" \
  | curl -sS -K - --aws-sigv4 'aws:amz:auto:s3' -o /dev/null -w '%{http_code}' \
      --retry 3 --retry-delay 5 --max-time 900 \
      -H 'Content-Type: application/octet-stream' -T "$TMP" "$URL" 2>&1) \
  || finish_fail "tải lên R2 lỗi: $(printf '%s' "$HTTP" | tail -n1 | cut -c1-200)"
[ "$HTTP" = "200" ] || finish_fail "R2 trả HTTP $HTTP"

# Đọc lại kích thước trên R2 cho chắc đã nhận đủ.
REMOTE=$(printf 'user = "%s:%s"\n' "$R2_ID" "$R2_SECRET" \
  | curl -sS -K - --aws-sigv4 'aws:amz:auto:s3' -I --max-time 60 "$URL" 2>/dev/null \
  | tr -d '\r' | awk 'tolower($1) == "content-length:" { print $2 }' | tail -n1)
[ "$REMOTE" = "$SIZE" ] || finish_fail "kích thước trên R2 ($REMOTE) khác bản gửi ($SIZE)"

rm -f "$TMP"
TMP=""
printf '%s\n' "select public.backup_finish(:id, true, :'key', :size, null);" \
  | psql_q -v id="$ID" -v key="$KEY" -v size="$SIZE"
echo "$(date -Is) Sao lưu R2 #$ID xong: $KEY ($SIZE byte)"

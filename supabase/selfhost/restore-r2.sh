#!/bin/bash
# Khôi phục cả hệ thống từ một bản sao lưu R2 (D-67). Chạy bằng root. Hai cách dùng:
#
# 1. Từ web (/admin/status): admin tin cậy chọn bản, nhập mã OTP gửi qua email → dòng `pending`
#    trong public.restore_requests (029). Cron của root chạy script không tham số mỗi phút:
#      * * * * * PROJECT_DIR=/home/ubuntu/workspace/studyvault/supabase-project /home/ubuntu/workspace/studyvault/restore-r2.sh >> /var/log/studyvault-restore.log 2>&1
#    Script tự đọc lại STUDYVAULT_RESTORE_ADMINS trong .env: email không có trong đó thì từ chối, kể
#    cả khi dòng trong DB nói là đã xác nhận.
#
# 2. Bằng tay qua SSH (máy mới, hoặc web / DB hỏng; ai có root thì không cần OTP):
#      sudo ./restore-r2.sh --list
#      sudo ./restore-r2.sh --key studyvault/backups/studyvault-<stamp>.tar.enc
#      sudo ./restore-r2.sh --file /đường/dẫn/studyvault-<stamp>.tar.enc
#    Thêm --yes để không hỏi lại.
#
# Các bước: tải → giải mã → kiểm bản dump → backup.sh (bản an toàn của hiện tại) → dừng dịch vụ →
# đổi tên DB `postgres` thành `postgres_before_restore` → pg_restore vào DB `postgres` mới → kiểm dữ
# liệu → bật lại dịch vụ. Lỗi ở bất kỳ bước nào (kể cả máy khởi động lại giữa chừng: lần cron sau đọc
# file đánh dấu) thì DB cũ được đổi tên về chỗ cũ. DB cũ giữ tới lần khôi phục sau.
#
# Không đụng tới: .env, file nội dung trên R2 (studyvault/content, studyvault/public).
set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
PROJECT_DIR="${PROJECT_DIR:-/home/ubuntu/workspace/studyvault/supabase-project}"
BACKUP_DIR="${BACKUP_DIR:-/var/backups/studyvault}"
DB_CONTAINER="${DB_CONTAINER:-supabase-db}"
KEY_FILE="${KEY_FILE:-$SCRIPT_DIR/backup-r2.key}"
BACKUP_SCRIPT="${BACKUP_SCRIPT:-$SCRIPT_DIR/backup.sh}"
# Chung khoá với backup-r2.sh: không sao lưu và khôi phục cùng lúc.
LOCK_FILE="${LOCK_FILE:-/run/studyvault-backup-r2.lock}"
MARKER="${MARKER:-$BACKUP_DIR/.restore-in-progress}"
# Mọi dịch vụ giữ kết nối tới DB `postgres` hoặc gắn thư mục volumes/storage.
SERVICES="${SERVICES-supabase-auth supabase-rest supabase-storage supabase-imgproxy supabase-edge-functions realtime-dev.supabase-realtime supabase-meta}"
OLD_DB=postgres_before_restore
KEY_RE='^studyvault/backups/studyvault-[0-9]{8}-[0-9]{6}\.tar\.enc$'

REQ_ID=""
TMP=""
ERR=""

log() { echo "$(date -Is) $*"; }
envget() { grep "^$1=" "$PROJECT_DIR/.env" | head -n1 | cut -d= -f2-; }

[ "$(id -u)" = 0 ] || { echo "Phải chạy bằng root (sudo)." >&2; exit 1; }
[ -r "$PROJECT_DIR/.env" ] || { echo "Không đọc được $PROJECT_DIR/.env" >&2; exit 1; }
PGPASSWORD=$(envget POSTGRES_PASSWORD)
export PGPASSWORD

# psql vào một DB, SQL qua stdin, dừng ở lỗi đầu tiên.
psql_in() {
  local db=$1
  shift
  docker exec -i -e PGPASSWORD "$DB_CONTAINER" \
    psql -h 127.0.0.1 -U supabase_admin -d "$db" -X -q -At -v ON_ERROR_STOP=1 "$@"
}

# R2 -------------------------------------------------------------------------------------

r2_curl() { # khoá R2 đi qua stdin, không nằm trên dòng lệnh
  printf 'user = "%s:%s"\n' "$(envget STUDYVAULT_R2_ACCESS_KEY_ID)" "$(envget STUDYVAULT_R2_SECRET_ACCESS_KEY)" \
    | curl -sS -K - --aws-sigv4 'aws:amz:auto:s3' --retry 3 --retry-delay 5 "$@"
}
r2_url() {
  local endpoint
  endpoint=$(envget STUDYVAULT_R2_ENDPOINT)
  printf '%s/%s' "${endpoint%/}" "$(envget STUDYVAULT_R2_BUCKET)"
}
r2_list() {
  r2_curl -f --max-time 60 "$(r2_url)?list-type=2&max-keys=1000&prefix=studyvault%2Fbackups%2F" \
    | grep -oE '<Key>[^<]+</Key>' | sed -E 's#</?Key>##g' | grep -E "$KEY_RE" | sort -r
}

# Quay lui -------------------------------------------------------------------------------

set_marker() { # giai đoạn + dịch vụ đã dừng + id yêu cầu
  printf '%s\n%s\n%s\n' "$1" "$STOPPED" "$REQ_ID" > "$MARKER.tmp" && mv "$MARKER.tmp" "$MARKER" && sync
}

db_exists() {
  [ "$(printf '%s\n' "select 1 from pg_database where datname = '$1';" | psql_in template1)" = 1 ]
}

# Cấm kết nối mới rồi ngắt kết nối cũ: pg_cron, pg_net tự nối lại mỗi giây nên chỉ ngắt là không đủ.
close_db() {
  printf '%s\n' \
    "alter database $1 with allow_connections false;" \
    "select count(pg_terminate_backend(pid)) from pg_stat_activity where datname = '$1';" \
    | psql_in template1 > /dev/null
}

start_services() {
  local s
  for s in $STOPPED; do docker start "$s" > /dev/null || log "Không bật lại được $s" >&2; done
}

# Đọc file đánh dấu và đưa hệ thống về trạng thái dùng được. Chạy lại nhiều lần vẫn đúng.
recover() {
  [ -f "$MARKER" ] || return 0
  local phase
  phase=$(sed -n 1p "$MARKER")
  STOPPED=$(sed -n 2p "$MARKER")
  [ -n "$REQ_ID" ] || REQ_ID=$(sed -n 3p "$MARKER")
  if [ "$phase" = swap ]; then
    if db_exists "$OLD_DB"; then
      log "Quay lui: bỏ DB khôi phục dở, đưa DB cũ về"
      if db_exists postgres; then
        close_db postgres \
          && echo "drop database postgres with (force);" | psql_in template1 || return 1
      fi
      echo "alter database $OLD_DB rename to postgres;" | psql_in template1 || return 1
    fi
    echo "alter database postgres with allow_connections true;" | psql_in template1 || return 1
  fi
  start_services
  rm -f "$MARKER"
}

# SQL ghi kết quả vào hàng đợi (không có bảng / hàm thì bỏ qua: DB cũ hơn 029).
finish_request() { # ok, bản an toàn, lỗi
  [ -n "$REQ_ID" ] || return 0
  printf '%s\n' \
    "select to_regprocedure('public.restore_finish(bigint,boolean,text,text)') is not null as ok \\gset" \
    '\if :ok' \
    "select public.restore_finish(:id, :done, nullif(:'safety', ''), nullif(:'err', ''));" \
    '\endif' \
    | psql_in postgres -v id="$REQ_ID" -v done="$1" -v safety="$2" -v err="$3" > /dev/null \
    || log "Không ghi được kết quả yêu cầu #$REQ_ID" >&2
}

cleanup() {
  local code=$?
  trap - EXIT
  if [ -f "$MARKER" ]; then
    if ! recover; then
      log "QUAY LUI KHÔNG XONG. Lần cron sau thử lại; xem $MARKER và DB $OLD_DB." >&2
      code=1
    fi
  fi
  if [ -n "$ERR" ]; then
    log "Khôi phục lỗi: $ERR" >&2
    finish_request false "" "$ERR"
    code=1
  fi
  docker exec "$DB_CONTAINER" rm -f /tmp/sv-restore.dump 2> /dev/null
  [ -n "$TMP" ] && rm -rf "$TMP"
  exit "$code"
}
die() {
  ERR=$(printf '%s' "$1" | tr '\n' ' ' | cut -c1-400)
  exit 1
}

# Tham số --------------------------------------------------------------------------------

KEY="" FILE="" YES="" MODE=queue
while [ $# -gt 0 ]; do
  case "$1" in
    --list) MODE=list ;;
    --key) MODE=manual KEY=${2:-}; shift ;;
    --file) MODE=manual FILE=${2:-}; shift ;;
    --yes) YES=1 ;;
    *) echo "Tham số lạ: $1. Xem đầu file." >&2; exit 2 ;;
  esac
  shift
done
if [ "$MODE" = list ]; then
  r2_list
  exit
fi

umask 077
mkdir -p "$BACKUP_DIR"
exec 9> "$LOCK_FILE"
if [ "$MODE" = queue ]; then
  # Có yêu cầu mà đang sao lưu dở thì lần cron sau nhận.
  flock -n 9 || exit 0
else
  flock -w 600 9 || { echo "Đang có sao lưu / khôi phục khác chạy." >&2; exit 1; }
fi

STOPPED=""
trap cleanup EXIT
trap 'die "bị ngắt"' INT TERM HUP

# Lần trước chết giữa chừng (mất điện, khởi động lại máy): dọn trước đã.
if [ -f "$MARKER" ]; then
  PHASE=$(sed -n 1p "$MARKER")
  log "Thấy lần khôi phục dở (giai đoạn $PHASE)"
  recover || die "chưa quay lui được lần khôi phục dở"
  [ "$PHASE" = committed ] || finish_request false "" "bị ngắt giữa chừng, đã quay về dữ liệu cũ"
  REQ_ID=""
  STOPPED=""
fi

# Thư mục tạm (có bản dump đã giải mã) của lần bị giết ngang. Đang giữ khoá nên không ai dùng.
rm -rf "$BACKUP_DIR"/restore.??????

EMAIL=""
if [ "$MODE" = queue ]; then
  ROW=$(printf '%s\n' \
    "select to_regprocedure('public.restore_claim()') is not null as ok \\gset" \
    '\if :ok' \
    'select id, object_key, admin_email from public.restore_claim();' \
    '\endif' | psql_in postgres -F '|') || exit 1
  [ -n "$ROW" ] || exit 0
  IFS='|' read -r REQ_ID KEY EMAIL <<< "$ROW"
  case "$REQ_ID" in '' | *[!0-9]*) REQ_ID=""; die "restore_claim trả giá trị lạ" ;; esac
  # Chốt cuối: danh sách tin cậy chỉ nằm trong .env của máy chủ.
  TRUSTED=$(envget STUDYVAULT_RESTORE_ADMINS | tr 'A-Z,;' 'a-z\n\n' | tr -d ' "'\''\r')
  printf '%s\n' "$TRUSTED" | grep -Fxq -- "$(printf '%s' "$EMAIL" | tr 'A-Z' 'a-z')" && [ -n "$EMAIL" ] \
    || die "người yêu cầu không có trong STUDYVAULT_RESTORE_ADMINS"
  log "Nhận yêu cầu khôi phục #$REQ_ID: $KEY"
fi

# Tải, giải mã, kiểm ----------------------------------------------------------------------

[ -s "$KEY_FILE" ] || die "thiếu khoá giải mã $KEY_FILE"
TMP=$(mktemp -d "$BACKUP_DIR/restore.XXXXXX") || die "không tạo được thư mục tạm"
if [ -n "$FILE" ]; then
  [ -s "$FILE" ] || die "không thấy file $FILE"
  ENC=$FILE
else
  [[ "$KEY" =~ $KEY_RE ]] || die "tên bản sao lưu không hợp lệ"
  ENC="$TMP/backup.enc"
  HTTP=$(r2_curl --max-time 1800 -o "$ENC" -w '%{http_code}' "$(r2_url)/$KEY") || die "tải từ R2 lỗi"
  [ "$HTTP" = 200 ] || die "R2 trả HTTP $HTTP"
fi
SIZE=$(stat -c %s "$ENC")
mkdir "$TMP/x"
openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -pass "file:$KEY_FILE" -in "$ENC" -out "$TMP/backup.tar" 2> /dev/null \
  || die "giải mã lỗi (sai khoá backup-r2.key hoặc file hỏng)"
NAMES=$(tar -tf "$TMP/backup.tar" 2> /dev/null | sort) || die "bản sao lưu hỏng (tar)"
STAMP=$(printf '%s\n' "$NAMES" | sed -n 's/^db-\([0-9]\{8\}-[0-9]\{6\}\)\.dump$/\1/p')
[ -n "$STAMP" ] && [ "$NAMES" = "$(printf 'db-%s.dump\nstorage-%s.tgz' "$STAMP" "$STAMP")" ] \
  || die "bản sao lưu không đúng cấu trúc"
tar -C "$TMP/x" --no-same-owner -xf "$TMP/backup.tar" || die "giải nén lỗi"
DUMP="$TMP/x/db-$STAMP.dump"

docker cp -q "$DUMP" "$DB_CONTAINER:/tmp/sv-restore.dump" || die "không chép được bản dump vào container"
docker exec "$DB_CONTAINER" pg_restore -l /tmp/sv-restore.dump > "$TMP/toc" 2> /dev/null || die "bản dump hỏng"
for t in 'auth users' 'public profiles' 'public app_migrations' 'public spaces' 'public items'; do
  grep -q "TABLE DATA $t " "$TMP/toc" || die "bản dump thiếu bảng $t"
done

# Role này do dịch vụ Realtime tạo lúc chạy lần đầu: máy mới phải bật đủ dịch vụ trước.
[ "$(echo "select 1 from pg_roles where rolname = 'supabase_realtime_admin';" | psql_in template1)" = 1 ] \
  || die "thiếu role supabase_realtime_admin: chạy sh run.sh start, đợi mọi dịch vụ healthy rồi thử lại"

# File của Supabase Storage (hiện không dùng, D-28): giải nén sẵn, chỉ thay khi bản lưu có file.
STORAGE_NEW=""
if tar -tvzf "$TMP/x/storage-$STAMP.tgz" 2> /dev/null | grep -q '^-'; then
  STORAGE_NEW="$PROJECT_DIR/volumes/storage.restore-new"
  rm -rf "$STORAGE_NEW"
  mkdir "$STORAGE_NEW" && tar -C "$STORAGE_NEW" -xzpf "$TMP/x/storage-$STAMP.tgz" || die "giải nén Storage lỗi"
fi

if [ "$MODE" = manual ] && [ -z "$YES" ]; then
  echo "Sẽ THAY toàn bộ database của $PROJECT_DIR bằng bản $STAMP (UTC). Dữ liệu sau thời điểm đó mất khỏi web."
  read -r -p "Gõ $STAMP để tiếp tục: " ANSWER
  [ "$ANSWER" = "$STAMP" ] || die "đã huỷ"
fi

# Bản an toàn của trạng thái hiện tại --------------------------------------------------------

OUT=$(PROJECT_DIR="$PROJECT_DIR" BACKUP_DIR="$BACKUP_DIR" DB_CONTAINER="$DB_CONTAINER" "$BACKUP_SCRIPT" 2>&1) \
  || die "sao lưu an toàn lỗi: $(printf '%s' "$OUT" | tail -n1)"
SAFETY=$(printf '%s\n' "$OUT" | sed -n 's/.*\(db-[0-9]\{8\}-[0-9]\{6\}\.dump\).*/\1/p' | tail -n1)
[ -n "$SAFETY" ] && [ -s "$BACKUP_DIR/$SAFETY" ] || die "không thấy bản sao lưu an toàn"
log "Bản an toàn: $SAFETY"
# Báo cáo sao lưu mới nhất, chép sang DB mới để trang tình trạng không báo cũ.
OPS_BACKUP=$(echo "select value::text from public.ops_status where key = 'backup';" | psql_in postgres 2> /dev/null)

# Tráo database ----------------------------------------------------------------------------

RUNNING=$(docker ps --format '{{.Names}}')
for s in $SERVICES; do
  printf '%s\n' "$RUNNING" | grep -Fxq -- "$s" && STOPPED="$STOPPED $s"
done
set_marker prepare || die "không ghi được file đánh dấu"
START=$(date +%s)
if [ -n "$STOPPED" ]; then
  # shellcheck disable=SC2086
  docker stop -t 5 $STOPPED > /dev/null || die "không dừng được dịch vụ"
fi
echo "drop database if exists $OLD_DB with (force);" | psql_in template1 2> /dev/null || die "không xoá được DB cũ của lần trước"
set_marker swap || die "không ghi được file đánh dấu"
close_db postgres || die "không đóng được DB hiện tại"
echo "alter database postgres rename to $OLD_DB;" | psql_in template1 || die "không đổi tên được DB hiện tại"

# -C: tạo DB `postgres` từ template0 kèm chủ, quyền, cài đặt riêng của DB. Chỉ pg_cron chạy được trong
# DB tên `postgres` (cron.database_name), nên phải đổi tên DB cũ trước chứ không dựng ở DB tên khác.
docker exec -e PGPASSWORD "$DB_CONTAINER" \
  pg_restore -h 127.0.0.1 -U supabase_admin -d template1 -C --exit-on-error /tmp/sv-restore.dump > "$TMP/restore.log" 2>&1 \
  || die "pg_restore: $(grep -m1 -i 'error' "$TMP/restore.log" || tail -n1 "$TMP/restore.log")"

CHECK=$(printf '%s\n' \
  "select (select count(*) from public.app_migrations) > 0
      and exists (select 1 from public.profiles p join auth.users u on u.id = p.id
                  where p.role = 'admin' and not p.disabled);" \
  | psql_in postgres) || die "không kiểm được dữ liệu vừa khôi phục"
[ "$CHECK" = t ] || die "bản khôi phục không có admin nào đang hoạt động"

# Ghi kết quả vào DB mới. Bản dump chụp lúc chính yêu cầu sao lưu của nó đang chạy, nên đóng dòng đó
# lại; restore_log có từ 029, bản cũ hơn chỉ có ops_status (021).
printf '%s\n' \
  "select to_regclass('public.backup_requests') is not null as has_b, to_regclass('public.ops_status') is not null as has_o, to_regprocedure('public.restore_log(text,text,bigint,text)') is not null as has_l \\gset" \
  'begin;' \
  '\if :has_b' \
  "update public.backup_requests set status = 'done', finished_at = coalesce(finished_at, now()), object_key = :'key', size_bytes = :size where status = 'running' and :'key' <> '';" \
  "update public.backup_requests set status = 'failed', finished_at = now(), error = 'restored' where status in ('pending', 'running');" \
  '\endif' \
  '\if :has_o' \
  "insert into public.ops_status (key, value, updated_at) values ('restore', jsonb_build_object('at', now(), 'stamp', :'stamp', 'safety', :'safety'), now()) on conflict (key) do update set value = excluded.value, updated_at = excluded.updated_at;" \
  "insert into public.ops_status (key, value, updated_at) select 'backup', o.v, now() from (select nullif(:'ops', '')::jsonb as v) o where o.v is not null on conflict (key) do update set value = excluded.value, updated_at = excluded.updated_at;" \
  '\endif' \
  '\if :has_l' \
  "select public.restore_log(nullif(:'email', ''), nullif(:'key', ''), :size, :'safety');" \
  '\endif' \
  'commit;' \
  'analyze;' \
  | psql_in postgres -v key="$KEY" -v size="$SIZE" -v stamp="$STAMP" -v safety="$SAFETY" \
    -v ops="$OPS_BACKUP" -v email="$EMAIL" > /dev/null || die "không ghi được kết quả vào DB mới"

if [ -n "$STORAGE_NEW" ]; then
  rm -rf "$PROJECT_DIR/volumes/storage.before-restore"
  mv "$PROJECT_DIR/volumes/storage" "$PROJECT_DIR/volumes/storage.before-restore" \
    && mv "$STORAGE_NEW/storage" "$PROJECT_DIR/volumes/storage" || die "không thay được thư mục Storage"
  rmdir "$STORAGE_NEW"
fi

# Từ đây coi như xong: chết giữa chừng thì chỉ còn việc bật lại dịch vụ.
set_marker committed || die "không ghi được file đánh dấu"
start_services
rm -f "$MARKER"
log "Khôi phục xong bản $STAMP (UTC), ngừng $(($(date +%s) - START)) giây. DB trước đó: $OLD_DB; bản an toàn: $SAFETY"
echo "Bản cũ hơn migration mới nhất thì chạy tiếp ở máy dev: npm run db -- status && npm run db -- migrate"

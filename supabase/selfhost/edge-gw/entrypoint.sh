#!/bin/sh
# Sinh cấu hình edge-gw từ template rồi chạy Envoy (D-26). Chạy bằng user envoy (compose: user 101:101).
# Không in giá trị bí mật ra log.
set -eu

TEAM="${CF_ACCESS_TEAM_DOMAIN:-}"
AUD="${CF_ACCESS_AUD:-}"
OWNER="${CF_ACCESS_OWNER_EMAIL:-}"

# Thiếu hoặc sai dạng thì đóng cổng Studio: JWKS không tải được, email không khớp ai, mọi request bị từ chối.
# Cổng API (8001) vẫn chạy bình thường.
if ! printf '%s' "$TEAM" | grep -Eq '^[a-z0-9-]+\.cloudflareaccess\.com$' \
  || ! printf '%s' "$AUD" | grep -Eq '^[a-f0-9]{64}$' \
  || ! printf '%s' "$OWNER" | grep -Eq '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$'; then
  echo "edge-gw: CF_ACCESS_TEAM_DOMAIN / CF_ACCESS_AUD / CF_ACCESS_OWNER_EMAIL chưa đặt hoặc sai dạng -> cổng Studio từ chối mọi request"
  TEAM="access-not-configured.invalid"
  AUD="access-not-configured"
  OWNER="nobody@access-not-configured.invalid"
fi

if [ -z "${DASHBOARD_USERNAME:-}" ] || [ -z "${DASHBOARD_PASSWORD:-}" ]; then
  echo "edge-gw: thiếu DASHBOARD_USERNAME / DASHBOARD_PASSWORD" >&2
  exit 1
fi
BASIC_B64=$(printf '%s:%s' "$DASHBOARD_USERNAME" "$DASHBOARD_PASSWORD" | base64 -w0)

umask 077
sed -e "s|\${CF_ACCESS_TEAM_DOMAIN}|${TEAM}|g" \
    -e "s|\${CF_ACCESS_AUD}|${AUD}|g" \
    -e "s|\${CF_ACCESS_OWNER_EMAIL}|${OWNER}|g" \
    -e "s|\${DASHBOARD_BASIC_B64}|${BASIC_B64}|g" \
    /etc/envoy/edge.template.yaml > /tmp/envoy.yaml

echo "edge-gw: cấu hình đã sinh, chạy Envoy"
exec envoy -c /tmp/envoy.yaml "$@"

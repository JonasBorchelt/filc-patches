#!/usr/bin/env bash
# Smoke-test and drop-in acceptance test for a built filc-nginx Docker image.
# Uses docker build contexts (no host bind mounts) and in-container TCP probes
# so the same script works identically in local Docker, GitHub Actions, and
# Docker-out-of-Docker CI runners.
#
# Usage: docker/nginx/smoke.sh <image-ref> <nginx-series> <nginx-version> [variant]
# Example: docker/nginx/smoke.sh jonasborchelt/filc-nginx:1.30-slim 1.30 1.30.9 slim

set -euo pipefail

IMAGE="${1:?usage: smoke.sh <image-ref> <nginx-series> <nginx-version> [variant]}"
NGINX_SERIES="${2:?usage: smoke.sh <image-ref> <nginx-series> <nginx-version> [variant]}"
NGINX_VERSION="${3:?usage: smoke.sh <image-ref> <nginx-series> <nginx-version> [variant]}"
VARIANT="${4:-slim}"

echo "=== Smoke-testing ${IMAGE} (nginx ${NGINX_VERSION}, series=${NGINX_SERIES}, variant=${VARIANT}) ==="

CONTAINERS=()
TMP_DIRS=()
DROPIN_TAGS=()
cleanup() {
  for cid in "${CONTAINERS[@]:-}"; do
    docker rm -f "$cid" >/dev/null 2>&1 || true
  done
  for tag in "${DROPIN_TAGS[@]:-}"; do
    docker rmi -f "$tag" >/dev/null 2>&1 || true
  done
  for dir in "${TMP_DIRS[@]:-}"; do
    rm -rf "$dir"
  done
}
trap cleanup EXIT

# Issue a real HTTP/1.1 request over loopback port 80 inside the running container.
# Pass an optional extra header without trailing CR/LF (e.g. "Accept-Encoding: gzip").
http_get() {
  local cid="$1"
  local path="$2"
  local extra_hdr="${3:-}"
  docker exec "$cid" bash -euo pipefail -c '
    exec 3<>/dev/tcp/127.0.0.1/80
    if [ -n "$2" ]; then
      printf "GET %s HTTP/1.1\r\nHost: localhost\r\n%s\r\nConnection: close\r\n\r\n" "$1" "$2" >&3
    else
      printf "GET %s HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n" "$1" >&3
    fi
    cat <&3
  ' _ "$path" "$extra_hdr"
}

wait_for_http_200() {
  local cid="$1"
  local path="$2"
  local resp=""
  for _ in $(seq 1 40); do
    if resp="$(http_get "$cid" "$path" 2>/dev/null)" && printf '%s\n' "$resp" | head -n 1 | grep -Fq " 200 "; then
      printf '%s\n' "$resp"
      return 0
    fi
    sleep 0.25
  done
  docker logs "$cid" >&2 || true
  return 1
}

set -x

# 1. Verify image metadata (STOPSIGNAL SIGQUIT, EXPOSE 80/tcp)
STOP_SIG="$(docker inspect -f '{{.Config.StopSignal}}' "${IMAGE}")"
test "${STOP_SIG}" = "SIGQUIT"
EXPOSED="$(docker inspect -f '{{json .Config.ExposedPorts}}' "${IMAGE}")"
printf '%s\n' "${EXPOSED}" | grep -Fq '"80/tcp"'

# 2. Verify official layout, symlinks, nginx user, runtime hygiene, and nginx -t / -V
docker run --rm "${IMAGE}" sh -eux -c '
  test -x /usr/sbin/nginx
  test -x /usr/local/sbin/nginx
  test -x /docker-entrypoint.sh
  test -x /docker-entrypoint.d/20-envsubst-on-templates.sh
  test -f /etc/nginx/nginx.conf
  test -f /etc/nginx/conf.d/default.conf
  test -f /etc/nginx/mime.types
  test -f /usr/share/nginx/html/index.html
  test "$(readlink /var/log/nginx/access.log)" = "/dev/stdout"
  test "$(readlink /var/log/nginx/error.log)" = "/dev/stderr"
  test "$(id -u nginx)" = "101"
  test "$(id -g nginx)" = "101"
  test "$NGINX_SERIES" = "'"${NGINX_SERIES}"'"
  test "$NGINX_VERSION" = "'"${NGINX_VERSION}"'"
  # Ensure no compiler toolchain or static archives leaked into the runtime stage
  test ! -e "/opt/filc/${FILC_CHANNEL}/build"
  test -z "$(find /opt/filc -name "*.a" 2>/dev/null)"
  nginx -t
'

VER_OUT="$(docker run --rm "${IMAGE}" nginx -V 2>&1)"
echo "${VER_OUT}"
printf '%s\n' "${VER_OUT}" | grep -Fq "nginx version: nginx/${NGINX_VERSION}"
printf '%s\n' "${VER_OUT}" | grep -Fq -- '--with-http_ssl_module'
printf '%s\n' "${VER_OUT}" | grep -Fq -- '--with-http_v2_module'
printf '%s\n' "${VER_OUT}" | grep -Fq -- '--with-pcre'

# 3. Live container smoke: starts with default CMD, GET / returns 200, logs on stdout, graceful SIGQUIT
CID1="filc-nginx-smoke-$$-1"
CONTAINERS+=("$CID1")
docker run -d --name "$CID1" "${IMAGE}" >/dev/null

RESP1="$(wait_for_http_200 "$CID1" "/")"
printf '%s\n' "$RESP1" | grep -Fq "Welcome to nginx!"

# Verify access log emitted to container stdout
LOGS1="$(docker logs "$CID1" 2>&1)"
printf '%s\n' "$LOGS1" | grep -Fq '"GET / HTTP/1.1" 200'

# Graceful SIGQUIT shutdown via docker stop
docker stop -t 10 "$CID1" >/dev/null
EXIT_CODE="$(docker inspect -f '{{.State.ExitCode}}' "$CID1")"
test "$EXIT_CODE" = "0"

# 4. Entrypoint + /docker-entrypoint.d + envsubst template + PCRE2 + gzip test
TMP_TPL="$(mktemp -d)"
TMP_DIRS+=("$TMP_TPL")
TPL_TAG="filc-nginx-tpl-test:${NGINX_SERIES}-${VARIANT}-$$"
DROPIN_TAGS+=("$TPL_TAG")
cat > "${TMP_TPL}/default.conf.template" <<'EOF'
server {
    listen 80;
    server_name localhost;
    gzip on;
    gzip_min_length 1;
    gzip_types text/plain;

    location = /healthz {
        default_type text/plain;
        return 200 "FILC_NGINX_ENVSUBST:${GREETING_TOKEN}\n";
    }

    location ~ ^/re/([a-z0-9]+)$ {
        default_type text/plain;
        return 200 "RE:$1\n";
    }
}
EOF
cat > "${TMP_TPL}/99-custom-marker.sh" <<'EOF'
#!/bin/sh
set -e
echo "CUSTOM_ENTRYPOINT_HOOK_OK"
EOF
chmod 0755 "${TMP_TPL}/99-custom-marker.sh"
cat > "${TMP_TPL}/Dockerfile" <<EOF
FROM ${IMAGE}
COPY default.conf.template /etc/nginx/templates/default.conf.template
COPY 99-custom-marker.sh /docker-entrypoint.d/99-custom-marker.sh
RUN chmod 0755 /docker-entrypoint.d/99-custom-marker.sh
EOF
docker build -q -t "$TPL_TAG" "$TMP_TPL" >/dev/null

CID2="filc-nginx-smoke-$$-2"
CONTAINERS+=("$CID2")
docker run -d --name "$CID2" -e GREETING_TOKEN="filc-ok-42" "$TPL_TAG" >/dev/null

RESP2="$(wait_for_http_200 "$CID2" "/healthz")"
printf '%s\n' "$RESP2" | grep -Fq "FILC_NGINX_ENVSUBST:filc-ok-42"

# Verify PCRE2 regex capture (Fil-C pcre2)
RE_RESP="$(http_get "$CID2" "/re/nginx130")"
printf '%s\n' "$RE_RESP" | head -n 1 | grep -Fq " 200 "
printf '%s\n' "$RE_RESP" | grep -Fq "RE:nginx130"

# Verify gzip compression response header (Fil-C zlib)
GZ_HDRS="$(http_get "$CID2" "/healthz" "Accept-Encoding: gzip" | LC_ALL=C tr -d '\000\r' | awk 'BEGIN{hdr=1} hdr{if ($0 == "") {hdr=0} else {print}}')"
printf '%s\n' "$GZ_HDRS" | head -n 1 | grep -Fq " 200 "
printf '%s\n' "$GZ_HDRS" | grep -iq '^content-encoding:[[:space:]]*gzip'

LOGS2="$(docker logs "$CID2" 2>&1)"
printf '%s\n' "$LOGS2" | grep -Fq "CUSTOM_ENTRYPOINT_HOOK_OK"
docker stop -t 10 "$CID2" >/dev/null

# 5. Drop-in acceptance test (downstream Dockerfile swapping only FROM)
TMP_CTX="$(mktemp -d)"
TMP_DIRS+=("$TMP_CTX")
DROPIN_TAG="filc-nginx-dropin-test:${NGINX_SERIES}-${VARIANT}-$$"
DROPIN_TAGS+=("$DROPIN_TAG")
cat > "${TMP_CTX}/index.html" <<'EOF'
FILC_NGINX_DROPIN_OK
EOF
cat > "${TMP_CTX}/Dockerfile" <<EOF
FROM ${IMAGE}
COPY index.html /usr/share/nginx/html/index.html
EOF
docker build -q -t "$DROPIN_TAG" "$TMP_CTX" >/dev/null

CID3="filc-nginx-smoke-$$-3"
CONTAINERS+=("$CID3")
docker run -d --name "$CID3" "$DROPIN_TAG" >/dev/null

RESP3="$(wait_for_http_200 "$CID3" "/")"
printf '%s\n' "$RESP3" | grep -Fq "FILC_NGINX_DROPIN_OK"
docker stop -t 10 "$CID3" >/dev/null

# 6. Verify bundled toolchain & port licenses inside the image
docker run --rm --entrypoint /bin/sh "$IMAGE" -ceu '
  root="/opt/filc/${FILC_CHANNEL}"
  test -s "${root}/NOTICE"
  test -s "${root}/IMAGE-LICENSES.txt"
  test -d "${root}/LICENSES"
  test -s "${root}/pizfix/share/licenses/nginx/PACKAGE-NOTICE.txt"
  count=0
  for d in "${root}/pizfix/share/licenses"/*; do
    [ -d "$d" ] || continue
    test -s "$d/PACKAGE-NOTICE.txt"
    up=0
    for f in "$d"/*; do
      [ -f "$f" ] && [ "$(basename "$f")" != "PACKAGE-NOTICE.txt" ] && [ -s "$f" ] && up=$((up + 1))
    done
    test "$up" -ge 1
    count=$((count + 1))
  done
  test "$count" -ge 1
  echo "IMAGE_LICENSES_OK: count=${count}"
'

echo "SMOKE_OK: ${IMAGE}"

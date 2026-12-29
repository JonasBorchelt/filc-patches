#!/usr/bin/env bash
# Verified Fil-C runtime + nginx port installer for container image builds.
#
# Uses the official filc.connected.link install.sh path with:
#   - Repository-pinned SHA-256 verification of install.sh before execution
#   - Pinned minisign public key verification (index.json + SHA256SUMS + tarballs)
#   - Channel PROVENANCE version check (aborts on mismatch)
#   - Dedicated CI User-Agent (filc-image-ci/nginx-<series>) so image builds do
#     not inflate public port download counters
#   - Runtime-only staging into the output root (omits Clang/LLVM, headers, .a)

set -euo pipefail

STAGE_ROOT="${1:?usage: install-filc-nginx.sh <stage-root>}"
NGINX_SERIES="${NGINX_SERIES:-1.30}"
NGINX_VERSION="${NGINX_VERSION:-1.30.9}"
FILC_CHANNEL="${FILC_CHANNEL:?FILC_CHANNEL is required}"
FILC_BASE_URL="${FILC_BASE_URL:-https://filc.connected.link}"
FILC_BASE_URL="${FILC_BASE_URL%/}"
FILC_GITHUB_RELEASE_URL="${FILC_GITHUB_RELEASE_URL:-}"
FILC_USER_AGENT="${FILC_USER_AGENT:-filc-image-ci/nginx-${NGINX_SERIES}}"

if [[ ! "$NGINX_SERIES" =~ ^[0-9]+\.[0-9]+$ ]]; then
  echo "error: invalid NGINX_SERIES: $NGINX_SERIES" >&2
  exit 1
fi
if [[ ! "$NGINX_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "error: invalid NGINX_VERSION: $NGINX_VERSION" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -n "${FILC_INSTALL_COMMON:-}" ]]; then
  COMMON_SH="$FILC_INSTALL_COMMON"
elif [[ -f "${SCRIPT_DIR}/install-filc-common.sh" ]]; then
  COMMON_SH="${SCRIPT_DIR}/install-filc-common.sh"
else
  COMMON_SH="${SCRIPT_DIR}/../install-filc-common.sh"
fi
# shellcheck source=../install-filc-common.sh
source "$COMMON_SH"

# 1. Fetch + SHA-256-verify install.sh, install pinned toolchain channel, verify PROVENANCE.
filc_init_installer
filc_install_toolchain

# 2. Install nginx port + transitive dependencies (pcre2, zlib, openssl) via signed channel index.
filc_install_port nginx

# 3. Verify installed nginx binary matches the expected version before staging.
SRC_PIZFIX="${FILC_ROOT}/pizfix"
if [[ ! -x "${SRC_PIZFIX}/sbin/nginx" ]]; then
  echo "error: missing ${SRC_PIZFIX}/sbin/nginx after port installation" >&2
  exit 1
fi
INSTALLED_VER="$("${SRC_PIZFIX}/sbin/nginx" -v 2>&1)"
echo "Installed binary reports: ${INSTALLED_VER}"
if ! printf '%s\n' "$INSTALLED_VER" | grep -Fq "nginx/${NGINX_VERSION}"; then
  echo "error: installed nginx version '${INSTALLED_VER}' != expected nginx/${NGINX_VERSION}" >&2
  exit 1
fi

# 4. Stage minimal runtime files (no Clang/LLVM compiler, headers, .a, manpages).
DST_ROOT="${STAGE_ROOT}/opt/filc/${FILC_CHANNEL}"
DST_PIZFIX="${DST_ROOT}/pizfix"

mkdir -p \
  "${DST_PIZFIX}/sbin" \
  "${DST_PIZFIX}/lib" \
  "${DST_PIZFIX}/etc/nginx-defaults" \
  "${DST_PIZFIX}/nginx/html-defaults"

filc_stage_toolchain_meta "$DST_ROOT"
filc_stage_shared_libs "$SRC_PIZFIX" "$DST_PIZFIX" ossl-modules engines-3

cp -a "${SRC_PIZFIX}/sbin/nginx" "${DST_PIZFIX}/sbin/nginx"

# Copy upstream nginx default config fragments (mime.types, fastcgi_params, ...) and welcome HTML.
if [[ -d "${SRC_PIZFIX}/etc/nginx" ]]; then
  cp -a "${SRC_PIZFIX}/etc/nginx/." "${DST_PIZFIX}/etc/nginx-defaults/"
fi
if [[ -d "${SRC_PIZFIX}/nginx/html" ]]; then
  cp -a "${SRC_PIZFIX}/nginx/html/." "${DST_PIZFIX}/nginx/html-defaults/"
fi

# Copy OpenSSL runtime config if present.
if [[ -d "${SRC_PIZFIX}/etc/ssl" ]]; then
  cp -a "${SRC_PIZFIX}/etc/ssl" "${DST_PIZFIX}/etc/"
fi

# 5. Stage port license texts & PACKAGE-NOTICE.txt and verify fail-closed.
filc_stage_and_verify_licenses "$SRC_PIZFIX" "$DST_PIZFIX" nginx 0
filc_write_image_licenses "$DST_ROOT" "Unofficial nginx ${NGINX_VERSION} container image built with filc-patches ${FILC_CHANNEL}"

echo "Staged minimal Fil-C nginx ${NGINX_VERSION} runtime into ${DST_ROOT}"

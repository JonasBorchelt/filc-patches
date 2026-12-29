#!/usr/bin/env bash
# Verified Fil-C runtime + PHP port installer for container image builds.
#
# Uses the official filc.connected.link install.sh path with:
#   - Repository-pinned SHA-256 verification of install.sh before execution
#   - Pinned minisign public key verification (index.json + SHA256SUMS + tarballs)
#   - Channel PROVENANCE version check (aborts on mismatch)
#   - Dedicated CI User-Agent (filc-image-ci/<version>) so image builds do not
#     inflate public port download counters
#   - Runtime-only staging into the output root (omits Clang/LLVM, headers, .a)

set -euo pipefail

STAGE_ROOT="${1:?usage: install-filc-php.sh <stage-root>}"
PHP_VERSION="${PHP_VERSION:?PHP_VERSION is required (e.g. 8.6)}"
FILC_CHANNEL="${FILC_CHANNEL:?FILC_CHANNEL is required}"
FILC_BASE_URL="${FILC_BASE_URL:-https://filc.connected.link}"
FILC_BASE_URL="${FILC_BASE_URL%/}"
FILC_GITHUB_RELEASE_URL="${FILC_GITHUB_RELEASE_URL:-}"
FILC_USER_AGENT="${FILC_USER_AGENT:-filc-image-ci/${PHP_VERSION}}"

if [[ ! "$PHP_VERSION" =~ ^[0-9]+\.[0-9]+$ ]]; then
  echo "error: invalid PHP_VERSION: $PHP_VERSION" >&2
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

# 2. Install PHP port + transitive dependencies via signed channel index.
PHP_PORT="php${PHP_VERSION}"
filc_install_port "$PHP_PORT"

# 3. Stage minimal runtime files (no Clang/LLVM compiler, headers, .a, manpages).
DST_ROOT="${STAGE_ROOT}/opt/filc/${FILC_CHANNEL}"
DST_PIZFIX="${DST_ROOT}/pizfix"
SRC_PIZFIX="${FILC_ROOT}/pizfix"

mkdir -p \
  "${DST_PIZFIX}/bin" \
  "${DST_PIZFIX}/sbin" \
  "${DST_PIZFIX}/lib" \
  "${DST_PIZFIX}/etc/php${PHP_VERSION}/conf.d" \
  "${DST_PIZFIX}/etc/php${PHP_VERSION}/php-fpm.d" \
  "${DST_PIZFIX}/var/php${PHP_VERSION}/run" \
  "${DST_PIZFIX}/var/php${PHP_VERSION}/log"

filc_stage_toolchain_meta "$DST_ROOT"
filc_stage_shared_libs "$SRC_PIZFIX" "$DST_PIZFIX" "php${PHP_VERSION}" ossl-modules engines-3 engines-1.1

# Copy PHP binaries.
for bin in "php${PHP_VERSION}" "php-cgi${PHP_VERSION}" "phpdbg${PHP_VERSION}"; do
  if [[ -e "${SRC_PIZFIX}/bin/${bin}" ]]; then
    cp -a "${SRC_PIZFIX}/bin/${bin}" "${DST_PIZFIX}/bin/"
  fi
done
if [[ -e "${SRC_PIZFIX}/sbin/php-fpm${PHP_VERSION}" ]]; then
  cp -a "${SRC_PIZFIX}/sbin/php-fpm${PHP_VERSION}" "${DST_PIZFIX}/sbin/"
fi
if [[ ! -x "${DST_PIZFIX}/bin/php${PHP_VERSION}" ]]; then
  echo "error: missing ${DST_PIZFIX}/bin/php${PHP_VERSION} after port installation" >&2
  exit 1
fi
if [[ ! -x "${DST_PIZFIX}/sbin/php-fpm${PHP_VERSION}" ]]; then
  echo "error: missing ${DST_PIZFIX}/sbin/php-fpm${PHP_VERSION} after port installation" >&2
  exit 1
fi

# Copy PHP etc/share trees if present.
if [[ -d "${SRC_PIZFIX}/etc/php${PHP_VERSION}" ]]; then
  cp -a "${SRC_PIZFIX}/etc/php${PHP_VERSION}/." "${DST_PIZFIX}/etc/php${PHP_VERSION}/"
fi
if [[ -d "${SRC_PIZFIX}/share/php${PHP_VERSION}" ]]; then
  mkdir -p "${DST_PIZFIX}/share"
  cp -a "${SRC_PIZFIX}/share/php${PHP_VERSION}" "${DST_PIZFIX}/share/"
fi
if [[ -d "${SRC_PIZFIX}/etc/ssl" ]]; then
  mkdir -p "${DST_PIZFIX}/etc"
  cp -a "${SRC_PIZFIX}/etc/ssl" "${DST_PIZFIX}/etc/"
fi
# Copy OpenSSL 1.1 runtime ssl/engines directories when installed for legacy PHP 5.6/7.x.
if [[ -d "${SRC_PIZFIX}/opt/openssl1.1/ssl" ]]; then
  mkdir -p "${DST_PIZFIX}/opt/openssl1.1"
  cp -a "${SRC_PIZFIX}/opt/openssl1.1/ssl" "${DST_PIZFIX}/opt/openssl1.1/"
fi
if [[ -d "${SRC_PIZFIX}/opt/openssl1.1/lib/engines-1.1" ]]; then
  mkdir -p "${DST_PIZFIX}/opt/openssl1.1/lib"
  cp -a "${SRC_PIZFIX}/opt/openssl1.1/lib/engines-1.1" "${DST_PIZFIX}/opt/openssl1.1/lib/"
fi

# 4. Stage port license texts & PACKAGE-NOTICE.txt and verify fail-closed (incl. LGPL-3.0 dual text).
filc_stage_and_verify_licenses "$SRC_PIZFIX" "$DST_PIZFIX" "$PHP_PORT" 1
filc_write_image_licenses \
  "$DST_ROOT" \
  "Unofficial PHP ${PHP_VERSION} container image built with filc-patches ${FILC_CHANNEL}" \
  "Corresponding source archives, build recipes, and patches (including LGPL/GPL
shared libraries such as gmp, libunistring, and libidn2):"

# Enable loadable OPcache extension on PHP 5.6-8.4 (PHP 8.5 and 8.6 have OPcache built-in).
# Use explicit .so suffix for uniform compatibility across PHP 5.6/7.0 (pre-7.2) and 7.3+.
if [[ -f "${DST_PIZFIX}/lib/php${PHP_VERSION}/extensions/opcache.so" ]]; then
  printf 'zend_extension=opcache.so\n' > "${DST_PIZFIX}/etc/php${PHP_VERSION}/conf.d/10-opcache.ini"
fi

echo "Staged minimal Fil-C PHP ${PHP_VERSION} runtime into ${DST_ROOT}"

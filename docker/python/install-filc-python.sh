#!/usr/bin/env bash
# Verified Fil-C runtime + Python port installer for container image builds.
#
# Uses the official filc.connected.link install.sh path with:
#   - Repository-pinned SHA-256 verification of install.sh before execution
#   - Pinned minisign public key verification (index.json + SHA256SUMS + tarballs)
#   - Channel PROVENANCE version check (aborts on mismatch)
#   - Dedicated CI User-Agent (filc-image-ci/python-<series>) so image builds do
#     not inflate public port download counters
#   - Runtime-only staging into the output root (omits Clang/LLVM, headers, .a)

set -euo pipefail

STAGE_ROOT="${1:?usage: install-filc-python.sh <stage-root>}"
PYTHON_SERIES="${PYTHON_SERIES:-3.12}"
PYTHON_VERSION="${PYTHON_VERSION:-3.12.16}"
FILC_CHANNEL="${FILC_CHANNEL:?FILC_CHANNEL is required}"
FILC_BASE_URL="${FILC_BASE_URL:-https://filc.connected.link}"
FILC_BASE_URL="${FILC_BASE_URL%/}"
FILC_GITHUB_RELEASE_URL="${FILC_GITHUB_RELEASE_URL:-}"
FILC_USER_AGENT="${FILC_USER_AGENT:-filc-image-ci/python-${PYTHON_SERIES}}"

if [[ ! "$PYTHON_SERIES" =~ ^[0-9]+\.[0-9]+$ ]]; then
  echo "error: invalid PYTHON_SERIES: $PYTHON_SERIES" >&2
  exit 1
fi
if [[ ! "$PYTHON_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "error: invalid PYTHON_VERSION: $PYTHON_VERSION" >&2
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

# 2. Install Python port + transitive dependencies via signed channel index.
filc_install_port python

# 3. Verify installed Python binary and pip before staging.
SRC_PIZFIX="${FILC_ROOT}/pizfix"
if [[ ! -x "${SRC_PIZFIX}/bin/python${PYTHON_SERIES}" ]]; then
  echo "error: missing ${SRC_PIZFIX}/bin/python${PYTHON_SERIES} after port installation" >&2
  exit 1
fi
INSTALLED_VER="$("${SRC_PIZFIX}/bin/python3" --version 2>&1)"
echo "Installed binary reports: ${INSTALLED_VER}"
if ! printf '%s\n' "$INSTALLED_VER" | grep -Fxq "Python ${PYTHON_VERSION}"; then
  echo "error: installed Python version '${INSTALLED_VER}' != expected Python ${PYTHON_VERSION}" >&2
  exit 1
fi
if [[ ! -x "${SRC_PIZFIX}/bin/pip3" ]]; then
  echo "Bootstrapping pip via ensurepip ..."
  "${SRC_PIZFIX}/bin/python3" -m ensurepip --default-pip
fi

# 4. Stage minimal runtime files (no Clang/LLVM compiler, headers, .a, manpages).
DST_ROOT="${STAGE_ROOT}/opt/filc/${FILC_CHANNEL}"
DST_PIZFIX="${DST_ROOT}/pizfix"

mkdir -p \
  "${DST_PIZFIX}/bin" \
  "${DST_PIZFIX}/lib"

filc_stage_toolchain_meta "$DST_ROOT"
filc_stage_shared_libs "$SRC_PIZFIX" "$DST_PIZFIX" "python${PYTHON_SERIES}" ossl-modules engines-3

# Omit static archives (e.g. libpython*.a inside config-*) from the slim runtime stage.
find "${DST_PIZFIX}/lib" -name '*.a' -delete

# Copy Python binaries and bundled CLI scripts.
for tool in "python${PYTHON_SERIES}" python3 "pip${PYTHON_SERIES}" pip3 "pydoc${PYTHON_SERIES}" pydoc3 "idle${PYTHON_SERIES}" idle3 2to3 "2to3-${PYTHON_SERIES}"; do
  if [[ -e "${SRC_PIZFIX}/bin/${tool}" ]]; then
    cp -a "${SRC_PIZFIX}/bin/${tool}" "${DST_PIZFIX}/bin/"
  fi
done

if [[ ! -x "${DST_PIZFIX}/bin/python3" ]]; then
  echo "error: missing ${DST_PIZFIX}/bin/python3 after staging" >&2
  exit 1
fi
if [[ ! -x "${DST_PIZFIX}/bin/pip3" ]]; then
  echo "error: missing ${DST_PIZFIX}/bin/pip3 after staging" >&2
  exit 1
fi

# Copy OpenSSL runtime config and terminfo (for ncurses/libedit REPL) if present.
if [[ -d "${SRC_PIZFIX}/etc/ssl" ]]; then
  mkdir -p "${DST_PIZFIX}/etc"
  cp -a "${SRC_PIZFIX}/etc/ssl" "${DST_PIZFIX}/etc/"
fi
if [[ -d "${SRC_PIZFIX}/share/terminfo" ]]; then
  mkdir -p "${DST_PIZFIX}/share"
  cp -a "${SRC_PIZFIX}/share/terminfo" "${DST_PIZFIX}/share/"
fi

# 5. Stage port license texts & PACKAGE-NOTICE.txt and verify fail-closed.
filc_stage_and_verify_licenses "$SRC_PIZFIX" "$DST_PIZFIX" python 0
filc_write_image_licenses "$DST_ROOT" "Unofficial Python ${PYTHON_VERSION} container image built with filc-patches ${FILC_CHANNEL}"

echo "Staged minimal Fil-C Python ${PYTHON_VERSION} runtime into ${DST_ROOT}"

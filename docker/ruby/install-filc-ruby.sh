#!/usr/bin/env bash
# Verified Fil-C runtime + Ruby port installer for container image builds.
#
# Uses the official filc.connected.link install.sh path with:
#   - Repository-pinned SHA-256 verification of install.sh before execution
#   - Pinned minisign public key verification (index.json + SHA256SUMS + tarballs)
#   - Channel PROVENANCE version check (aborts on mismatch)
#   - Dedicated CI User-Agent (filc-image-ci/ruby-<version>) so image builds do
#     not inflate public port download counters
#   - Runtime-only staging into the output root (omits Clang/LLVM, headers, .a)

set -euo pipefail

STAGE_ROOT="${1:?usage: install-filc-ruby.sh <stage-root>}"
RUBY_VERSION="${RUBY_VERSION:?RUBY_VERSION is required (e.g. 3.3, 3.4, 4.0)}"
FILC_CHANNEL="${FILC_CHANNEL:?FILC_CHANNEL is required}"
FILC_BASE_URL="${FILC_BASE_URL:-https://filc.connected.link}"
FILC_BASE_URL="${FILC_BASE_URL%/}"
FILC_GITHUB_RELEASE_URL="${FILC_GITHUB_RELEASE_URL:-}"
FILC_USER_AGENT="${FILC_USER_AGENT:-filc-image-ci/ruby-${RUBY_VERSION}}"

if [[ ! "$RUBY_VERSION" =~ ^[0-9]+\.[0-9]+$ ]]; then
  echo "error: invalid RUBY_VERSION: $RUBY_VERSION" >&2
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

# 2. Install Ruby port + transitive dependencies via signed channel index.
# Ruby 3.3 keeps the unversioned port name `ruby` (no suffix); newer series
# install side-by-side as `ruby3.4`, `ruby4.0`, etc. with matching binary suffix.
if [[ "$RUBY_VERSION" == "3.3" ]]; then
  RUBY_PORT="ruby"
  RUBY_BIN_SUFFIX=""
else
  RUBY_PORT="ruby${RUBY_VERSION}"
  RUBY_BIN_SUFFIX="${RUBY_VERSION}"
fi
filc_install_port "$RUBY_PORT"

# 3. Stage minimal runtime files (no Clang/LLVM compiler, headers, .a, manpages).
DST_ROOT="${STAGE_ROOT}/opt/filc/${FILC_CHANNEL}"
DST_PIZFIX="${DST_ROOT}/pizfix"
SRC_PIZFIX="${FILC_ROOT}/pizfix"

mkdir -p \
  "${DST_PIZFIX}/bin" \
  "${DST_PIZFIX}/lib"

filc_stage_toolchain_meta "$DST_ROOT"
filc_stage_shared_libs "$SRC_PIZFIX" "$DST_PIZFIX" ruby ossl-modules engines-3

# Copy Ruby binaries and standard binstubs (suffixed first, plus unsuffixed bundled-gem binstubs if present).
for tool in ruby gem bundle bundler irb rake rdoc ri erb rdbg rbs typeprof syntax_suggest; do
  if [[ -e "${SRC_PIZFIX}/bin/${tool}${RUBY_BIN_SUFFIX}" ]]; then
    cp -a "${SRC_PIZFIX}/bin/${tool}${RUBY_BIN_SUFFIX}" "${DST_PIZFIX}/bin/"
  elif [[ -n "${RUBY_BIN_SUFFIX}" && -e "${SRC_PIZFIX}/bin/${tool}" ]]; then
    cp -a "${SRC_PIZFIX}/bin/${tool}" "${DST_PIZFIX}/bin/"
  fi
done
if [[ ! -x "${DST_PIZFIX}/bin/ruby${RUBY_BIN_SUFFIX}" ]]; then
  echo "error: missing ${DST_PIZFIX}/bin/ruby${RUBY_BIN_SUFFIX} after port installation" >&2
  exit 1
fi
if [[ ! -x "${DST_PIZFIX}/bin/gem${RUBY_BIN_SUFFIX}" ]]; then
  echo "error: missing ${DST_PIZFIX}/bin/gem${RUBY_BIN_SUFFIX} after port installation" >&2
  exit 1
fi
# Provide both unversioned `ruby` and versioned `ruby<series>` inside pizfix/bin
# so suffixed and unsuffixed RubyGems/Bundler binstubs resolve cleanly.
if [[ -n "${RUBY_BIN_SUFFIX}" ]]; then
  ln -sfn "ruby${RUBY_BIN_SUFFIX}" "${DST_PIZFIX}/bin/ruby"
else
  ln -sfn "ruby" "${DST_PIZFIX}/bin/ruby${RUBY_VERSION}"
fi

# Copy OpenSSL runtime config and terminfo (for ncurses/reline/irb) if present.
if [[ -d "${SRC_PIZFIX}/etc/ssl" ]]; then
  mkdir -p "${DST_PIZFIX}/etc"
  cp -a "${SRC_PIZFIX}/etc/ssl" "${DST_PIZFIX}/etc/"
fi
if [[ -d "${SRC_PIZFIX}/share/terminfo" ]]; then
  mkdir -p "${DST_PIZFIX}/share"
  cp -a "${SRC_PIZFIX}/share/terminfo" "${DST_PIZFIX}/share/"
fi

# 4. Stage port license texts & PACKAGE-NOTICE.txt and verify fail-closed.
filc_stage_and_verify_licenses "$SRC_PIZFIX" "$DST_PIZFIX" "$RUBY_PORT" 0
filc_write_image_licenses "$DST_ROOT" "Unofficial Ruby ${RUBY_VERSION} container image built with filc-patches ${FILC_CHANNEL}"

echo "Staged minimal Fil-C Ruby ${RUBY_VERSION} runtime into ${DST_ROOT}"

#!/usr/bin/env bash
# Verified Fil-C runtime + nginx port installer for container image builds.
#
# Uses the official filc.connected.link install.sh path with:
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
if [[ ! "$FILC_CHANNEL" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[a-z0-9.]+)?$ ]]; then
  echo "error: invalid FILC_CHANNEL: $FILC_CHANNEL" >&2
  exit 1
fi

# Extract pinned minisign public key from repository pubkey file when provided.
if [[ -n "${FILC_PUBKEY_FILE:-}" && -f "${FILC_PUBKEY_FILE}" ]]; then
  PUBKEY_FROM_FILE="$(awk 'NR == 2 { print $1; exit }' "${FILC_PUBKEY_FILE}")"
  if [[ -n "$PUBKEY_FROM_FILE" ]]; then
    FILC_PORTS_PUBKEY="$PUBKEY_FROM_FILE"
  fi
fi
if [[ -z "${FILC_PORTS_PUBKEY:-}" ]]; then
  echo "error: FILC_PORTS_PUBKEY must not be empty" >&2
  exit 1
fi

TMP_WORK="$(mktemp -d)"
cleanup() {
  rm -rf "$TMP_WORK"
}
trap cleanup EXIT

# Force dedicated CI User-Agent across all curl calls (works both with
# FILC_USER_AGENT-aware install.sh and older versions via CURL_HOME/.curlrc).
export CURL_HOME="$TMP_WORK/curl"
mkdir -p "$CURL_HOME"
printf 'user-agent = "%s"\n' "$FILC_USER_AGENT" > "$CURL_HOME/.curlrc"

export FILC_ROOT="/opt/filc/${FILC_CHANNEL}"
export FILC_BASE_URL
export FILC_PORTS_PUBKEY
export FILC_USER_AGENT
if [[ -n "$FILC_GITHUB_RELEASE_URL" ]]; then
  export FILC_GITHUB_LATEST_URL="${FILC_GITHUB_RELEASE_URL%/}"
else
  unset FILC_GITHUB_LATEST_URL || true
fi

INSTALL_SH="$TMP_WORK/install.sh"
echo "Fetching installer from ${FILC_BASE_URL}/install.sh (UA=${FILC_USER_AGENT}) ..."
curl -fsSL "${FILC_BASE_URL}/install.sh" -o "$INSTALL_SH"

# 1. Install pinned Fil-C toolchain channel and verify PROVENANCE matches exactly.
echo "Installing Fil-C toolchain channel ${FILC_CHANNEL} into ${FILC_ROOT} ..."
bash "$INSTALL_SH"

if [[ ! -f "${FILC_ROOT}/PROVENANCE" ]]; then
  echo "error: missing ${FILC_ROOT}/PROVENANCE after toolchain installation" >&2
  exit 1
fi
ACTUAL_VERSION="$(awk -F= '$1 == "VERSION" { print $2; exit }' "${FILC_ROOT}/PROVENANCE" | tr -d '\r')"
if [[ "$ACTUAL_VERSION" != "$FILC_CHANNEL" ]]; then
  echo "error: toolchain PROVENANCE VERSION=${ACTUAL_VERSION} != expected FILC_CHANNEL=${FILC_CHANNEL}" >&2
  exit 1
fi

# 2. Install nginx port + transitive dependencies (pcre2, zlib, openssl) via signed channel index.
echo "Installing verified port nginx from ${FILC_BASE_URL}/ports/${FILC_CHANNEL} ..."
bash "$INSTALL_SH" nginx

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

for meta in PROVENANCE NOTICE; do
  if [[ -f "${FILC_ROOT}/${meta}" ]]; then
    cp -a "${FILC_ROOT}/${meta}" "${DST_ROOT}/${meta}"
  fi
done
if [[ -d "${FILC_ROOT}/LICENSES" ]]; then
  cp -a "${FILC_ROOT}/LICENSES" "${DST_ROOT}/LICENSES"
fi

# Copy Fil-C runtime and port shared libraries (skip static archives and CRT objects).
shopt -s nullglob
for lib in "${SRC_PIZFIX}/lib"/*.so "${SRC_PIZFIX}/lib"/*.so.*; do
  cp -a "$lib" "${DST_PIZFIX}/lib/"
done
for subdir in ossl-modules engines-3; do
  if [[ -d "${SRC_PIZFIX}/lib/${subdir}" ]]; then
    cp -a "${SRC_PIZFIX}/lib/${subdir}" "${DST_PIZFIX}/lib/"
  fi
done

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
if [[ ! -d "${SRC_PIZFIX}/share/licenses" ]]; then
  echo "error: missing ${SRC_PIZFIX}/share/licenses after port installation" >&2
  exit 1
fi
mkdir -p "${DST_PIZFIX}/share"
cp -a "${SRC_PIZFIX}/share/licenses" "${DST_PIZFIX}/share/"
if [[ ! -s "${DST_PIZFIX}/share/licenses/nginx/PACKAGE-NOTICE.txt" ]]; then
  echo "error: missing nginx PACKAGE-NOTICE.txt in staged image licenses" >&2
  exit 1
fi
for lic_dir in "${DST_PIZFIX}/share/licenses"/*; do
  [[ -d "$lic_dir" ]] || continue
  pkg_bn="$(basename "$lic_dir")"
  if [[ ! -s "${lic_dir}/PACKAGE-NOTICE.txt" ]]; then
    echo "error: missing PACKAGE-NOTICE.txt for staged port ${pkg_bn}" >&2
    exit 1
  fi
  up_cnt=0
  for f in "${lic_dir}"/*; do
    [[ -f "$f" && "$(basename "$f")" != "PACKAGE-NOTICE.txt" && -s "$f" ]] && up_cnt=$((up_cnt + 1))
  done
  if (( up_cnt == 0 )); then
    echo "error: no upstream license files found for staged port ${pkg_bn}" >&2
    exit 1
  fi
done

cat > "${DST_ROOT}/IMAGE-LICENSES.txt" <<EOF
Unofficial nginx ${NGINX_VERSION} container image built with filc-patches ${FILC_CHANNEL}
========================================================================

Bundled license texts in this image:
  - Toolchain licenses: /opt/filc/${FILC_CHANNEL}/LICENSES/
  - Toolchain notice:   /opt/filc/${FILC_CHANNEL}/NOTICE
  - Port licenses:      /opt/filc/${FILC_CHANNEL}/pizfix/share/licenses/<port>/

Corresponding source archives, build recipes, and patches:
  - Ports catalog:      https://filc.connected.link/ports
  - Channel artifacts:  https://filc.connected.link/ports/${FILC_CHANNEL}/x86_64-linux/
  - Distribution repo:  https://github.com/JonasBorchelt/filc-patches

Warranty & Build Distribution Disclaimer:
  These binaries are built from unmodified or patched upstream sources and are
  provided "AS IS", without warranty of any kind, express or implied, including
  merchantability and fitness for a particular purpose. To the maximum extent
  permitted by applicable law, the distributor of these builds is not liable for
  any damages arising from their use. All copyrights, trademarks, and license
  rights in the upstream software remain with their respective upstream authors.
  Unless required by applicable law or agreed to in writing, this image and all
  bundled components are distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
  CONDITIONS OF ANY KIND, either express or implied. See the bundled license
  files listed above for complete license terms and warranty disclaimers.
EOF

echo "Staged minimal Fil-C nginx ${NGINX_VERSION} runtime into ${DST_ROOT}"

#!/usr/bin/env bash
# Shared verified installer helpers for docker/{nginx,php,python,ruby}.
#
# Fetches ${FILC_BASE_URL}/install.sh and verifies its SHA-256 digest against
# the repository-pinned docker/install.sh.sha256 before executing it, then
# runs the toolchain and port installation steps and stages runtime metadata
# and fail-closed port license bundles.

FILC_COMMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FILC_INSTALL_SH_SHA256_FILE="${FILC_INSTALL_SH_SHA256_FILE:-${FILC_COMMON_DIR}/install.sh.sha256}"

filc_sha256_file() {
  local target="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$target" | awk '{ print $1 }'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$target" | awk '{ print $1 }'
  else
    echo "error: neither sha256sum nor shasum found in PATH" >&2
    exit 1
  fi
}

filc_read_pinned_install_sha256() {
  local pin_file="$1"
  if [[ -z "$pin_file" || ! -f "$pin_file" ]]; then
    echo "error: missing install.sh SHA-256 pin file: ${pin_file:-<unset>}" >&2
    exit 1
  fi

  local line count=0 entry=""
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    count=$((count + 1))
    entry="$line"
  done < "$pin_file"

  if (( count != 1 )); then
    echo "error: invalid install.sh SHA-256 pin file ${pin_file} (expected 1 entry, got ${count})" >&2
    exit 1
  fi

  if [[ ! "$entry" =~ ^([0-9a-f]{64})([[:space:]]+install\.sh)?$ ]]; then
    echo "error: malformed install.sh SHA-256 entry in ${pin_file}" >&2
    exit 1
  fi

  printf '%s\n' "${BASH_REMATCH[1]}"
}

filc_verify_install_sh() {
  local script_path="$1"
  local pin_file="$2"
  local expected_sha actual_sha

  expected_sha="$(filc_read_pinned_install_sha256 "$pin_file")"
  actual_sha="$(filc_sha256_file "$script_path")"

  if [[ "$actual_sha" != "$expected_sha" ]]; then
    echo "error: install.sh SHA-256 mismatch (actual=${actual_sha}, expected=${expected_sha}, pin=${pin_file}); if install.sh was intentionally updated and reviewed, update docker/install.sh.sha256" >&2
    exit 1
  fi
  echo "Verified install.sh SHA-256 (${actual_sha})"
}

filc_cleanup() {
  if [[ -n "${TMP_WORK:-}" && -d "${TMP_WORK}" ]]; then
    rm -rf "${TMP_WORK}"
  fi
}

filc_init_installer() {
  if [[ ! "$FILC_CHANNEL" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[a-z0-9.]+)?$ ]]; then
    echo "error: invalid FILC_CHANNEL: $FILC_CHANNEL" >&2
    exit 1
  fi

  # Extract pinned minisign public key from repository pubkey file when provided.
  if [[ -n "${FILC_PUBKEY_FILE:-}" && -f "${FILC_PUBKEY_FILE}" ]]; then
    local pubkey_from_file
    pubkey_from_file="$(awk 'NR == 2 { print $1; exit }' "${FILC_PUBKEY_FILE}")"
    if [[ -n "$pubkey_from_file" ]]; then
      FILC_PORTS_PUBKEY="$pubkey_from_file"
    fi
  fi
  if [[ -z "${FILC_PORTS_PUBKEY:-}" ]]; then
    echo "error: FILC_PORTS_PUBKEY must not be empty" >&2
    exit 1
  fi

  TMP_WORK="$(mktemp -d)"
  trap filc_cleanup EXIT

  # Force dedicated CI User-Agent across all curl calls (works both with
  # FILC_USER_AGENT-aware install.sh and older versions via CURL_HOME/.curlrc).
  export CURL_HOME="$TMP_WORK/curl"
  mkdir -p "$CURL_HOME"
  printf 'user-agent = "%s"\n' "$FILC_USER_AGENT" > "$CURL_HOME/.curlrc"

  export FILC_ROOT="${FILC_ROOT:-/opt/filc/${FILC_CHANNEL}}"
  export FILC_BASE_URL
  export FILC_PORTS_PUBKEY
  export FILC_USER_AGENT
  if [[ -n "${FILC_GITHUB_RELEASE_URL:-}" ]]; then
    export FILC_GITHUB_LATEST_URL="${FILC_GITHUB_RELEASE_URL%/}"
  else
    unset FILC_GITHUB_LATEST_URL || true
  fi

  INSTALL_SH="$TMP_WORK/install.sh"
  echo "Fetching installer from ${FILC_BASE_URL}/install.sh (UA=${FILC_USER_AGENT}) ..."
  curl -fsSL "${FILC_BASE_URL}/install.sh" -o "$INSTALL_SH"
  filc_verify_install_sh "$INSTALL_SH" "$FILC_INSTALL_SH_SHA256_FILE"
}

filc_install_toolchain() {
  echo "Installing Fil-C toolchain channel ${FILC_CHANNEL} into ${FILC_ROOT} ..."
  bash "$INSTALL_SH"

  if [[ ! -f "${FILC_ROOT}/PROVENANCE" ]]; then
    echo "error: missing ${FILC_ROOT}/PROVENANCE after toolchain installation" >&2
    exit 1
  fi
  local actual_version
  actual_version="$(awk -F= '$1 == "VERSION" { print $2; exit }' "${FILC_ROOT}/PROVENANCE" | tr -d '\r')"
  if [[ "$actual_version" != "$FILC_CHANNEL" ]]; then
    echo "error: toolchain PROVENANCE VERSION=${actual_version} != expected FILC_CHANNEL=${FILC_CHANNEL}" >&2
    exit 1
  fi
}

filc_install_port() {
  local port="$1"
  echo "Installing verified port ${port} from ${FILC_BASE_URL}/ports/${FILC_CHANNEL} ..."
  bash "$INSTALL_SH" "$port"
}

filc_stage_toolchain_meta() {
  local dst_root="$1"
  local meta
  for meta in PROVENANCE NOTICE; do
    if [[ -f "${FILC_ROOT}/${meta}" ]]; then
      cp -a "${FILC_ROOT}/${meta}" "${dst_root}/${meta}"
    fi
  done
  if [[ -d "${FILC_ROOT}/LICENSES" ]]; then
    cp -a "${FILC_ROOT}/LICENSES" "${dst_root}/LICENSES"
  fi
}

filc_stage_shared_libs() {
  local src_pizfix="$1"
  local dst_pizfix="$2"
  shift 2

  shopt -s nullglob
  local lib subdir
  for lib in "${src_pizfix}/lib"/*.so "${src_pizfix}/lib"/*.so.*; do
    cp -a "$lib" "${dst_pizfix}/lib/"
  done
  for subdir in "$@"; do
    if [[ -d "${src_pizfix}/lib/${subdir}" ]]; then
      cp -a "${src_pizfix}/lib/${subdir}" "${dst_pizfix}/lib/"
    fi
  done
}

filc_stage_and_verify_licenses() {
  local src_pizfix="$1"
  local dst_pizfix="$2"
  local primary_port="$3"
  local check_lgpl3="${4:-0}"

  if [[ ! -d "${src_pizfix}/share/licenses" ]]; then
    echo "error: missing ${src_pizfix}/share/licenses after port installation" >&2
    exit 1
  fi
  mkdir -p "${dst_pizfix}/share"
  cp -a "${src_pizfix}/share/licenses" "${dst_pizfix}/share/"
  if [[ ! -s "${dst_pizfix}/share/licenses/${primary_port}/PACKAGE-NOTICE.txt" ]]; then
    echo "error: missing ${primary_port} PACKAGE-NOTICE.txt in staged image licenses" >&2
    exit 1
  fi

  local lic_dir pkg_bn up_cnt f has_gpl3 has_lgpl3
  for lic_dir in "${dst_pizfix}/share/licenses"/*; do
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
    if [[ "$check_lgpl3" == "1" ]] && grep -Eq '^License:.*LGPL-3\.0' "${lic_dir}/PACKAGE-NOTICE.txt"; then
      has_gpl3=0
      has_lgpl3=0
      for f in "${lic_dir}"/*; do
        [[ -f "$f" && "$(basename "$f")" != "PACKAGE-NOTICE.txt" ]] || continue
        if grep -qi 'GNU LESSER GENERAL PUBLIC LICENSE' "$f" && grep -qi 'Version 3' "$f"; then
          has_lgpl3=1
        elif grep -qi 'GNU GENERAL PUBLIC LICENSE' "$f" && grep -qi 'Version 3' "$f"; then
          has_gpl3=1
        fi
      done
      if (( has_gpl3 == 0 || has_lgpl3 == 0 )); then
        echo "error: LGPL-3.0 port ${pkg_bn} missing GPL-3.0 and/or LGPL-3.0 text in ${lic_dir}" >&2
        exit 1
      fi
    fi
  done
}

filc_write_image_licenses() {
  local dst_root="$1"
  local title_line="$2"
  local source_heading="${3:-Corresponding source archives, build recipes, and patches:}"

  cat > "${dst_root}/IMAGE-LICENSES.txt" <<EOF
${title_line}
========================================================================

Bundled license texts in this image:
  - Toolchain licenses: /opt/filc/${FILC_CHANNEL}/LICENSES/
  - Toolchain notice:   /opt/filc/${FILC_CHANNEL}/NOTICE
  - Port licenses:      /opt/filc/${FILC_CHANNEL}/pizfix/share/licenses/<port>/

${source_heading}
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
}

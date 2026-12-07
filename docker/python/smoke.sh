#!/usr/bin/env bash
# Smoke-test and drop-in acceptance test for a built filc-python Docker image.
#
# Usage: docker/python/smoke.sh <image-ref> <python-series> <python-version> [variant]
# Example: docker/python/smoke.sh jonasborchelt/filc-python:3.12-slim 3.12 3.12.16 slim

set -euo pipefail

IMAGE="${1:?usage: smoke.sh <image-ref> <python-series> <python-version> [variant]}"
PYTHON_SERIES="${2:?usage: smoke.sh <image-ref> <python-series> <python-version> [variant]}"
PYTHON_VERSION="${3:?usage: smoke.sh <image-ref> <python-series> <python-version> [variant]}"
VARIANT="${4:-slim}"

echo "=== Smoke-testing ${IMAGE} (Python ${PYTHON_VERSION}, series=${PYTHON_SERIES}, variant=${VARIANT}) ==="

TMP_DIRS=()
DROPIN_TAGS=()
cleanup() {
  for tag in "${DROPIN_TAGS[@]:-}"; do
    docker rmi -f "$tag" >/dev/null 2>&1 || true
  done
  for dir in "${TMP_DIRS[@]:-}"; do
    rm -rf "$dir"
  done
}
trap cleanup EXIT

set -x

# 1. Verify official docker-library/python layout, symlinks, ENV, and runtime hygiene
docker run --rm "${IMAGE}" sh -eux -c '
  test -x /usr/local/bin/python
  test -x /usr/local/bin/python3
  test -x "/usr/local/bin/python'"${PYTHON_SERIES}"'"
  test -x /usr/local/bin/pip
  test -x /usr/local/bin/pip3
  test "$PYTHON_SERIES" = "'"${PYTHON_SERIES}"'"
  test "$PYTHON_VERSION" = "'"${PYTHON_VERSION}"'"
  test "$SSL_CERT_FILE" = "/etc/ssl/certs/ca-certificates.crt"
  test "$LANG" = "C.UTF-8"
  # Ensure no compiler toolchain or static archives leaked into the runtime stage
  test ! -e "/opt/filc/${FILC_CHANNEL}/build"
  test -z "$(find /opt/filc -name "*.a" 2>/dev/null)"
'

# 2. Verify Python and pip versions via all standard command names
for py in python python3 "python${PYTHON_SERIES}"; do
  PY_VER="$(docker run --rm "${IMAGE}" "$py" --version 2>&1)"
  echo "${py} --version: ${PY_VER}"
  printf '%s\n' "$PY_VER" | grep -Fxq "Python ${PYTHON_VERSION}"
done

for pip_cmd in pip pip3 "pip${PYTHON_SERIES}"; do
  PIP_VER="$(docker run --rm "${IMAGE}" "$pip_cmd" --version 2>&1)"
  echo "${pip_cmd} --version: ${PIP_VER}"
  printf '%s\n' "$PIP_VER" | grep -Fq "(python ${PYTHON_SERIES})"
done

# 3. Verify stdlib C extensions (ssl, sqlite3, ctypes, zlib, bz2, lzma, expat), threads, and subprocess
SCRIPT_OUT="$(docker run --rm -i "${IMAGE}" python3 - <<'EOF' 2>&1
import bz2
import ctypes
import gc
import hashlib
import json
import lzma
import os
import re
import sqlite3
import ssl
import subprocess
import sys
import threading
import xml.etree.ElementTree as ET
import zlib

expected_ver = os.environ["PYTHON_VERSION"]
actual_ver = ".".join(str(x) for x in sys.version_info[:3])
assert actual_ver == expected_ver, f"{actual_ver} != {expected_ver}"

prefix = os.path.realpath(f"/opt/filc/{os.environ['FILC_CHANNEL']}/pizfix")
assert os.path.realpath(sys.executable).startswith(prefix + "/"), sys.executable
assert os.path.realpath(zlib.__file__).startswith(prefix + "/"), zlib.__file__

assert hashlib.sha256(b"hello\n").hexdigest() == "5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03"
assert zlib.decompress(zlib.compress(b"filc-python-zlib")) == b"filc-python-zlib"
assert bz2.decompress(bz2.compress(b"filc-python-bz2")) == b"filc-python-bz2"
assert lzma.decompress(lzma.compress(b"filc-python-xz")) == b"filc-python-xz"
assert ET.fromstring("<root><x>42</x></root>").find("x").text == "42"
assert re.match(r"([a-z]+)-(\d+)", "filc-312").groups() == ("filc", "312")
assert json.loads(json.dumps({"ok": [1, 2, 3], "unicode": "hällo"}))["unicode"] == "hällo"

# sqlite3 in-memory CRUD
conn = sqlite3.connect(":memory:")
conn.execute("CREATE TABLE items (id INTEGER PRIMARY KEY, label TEXT NOT NULL)")
conn.execute("INSERT INTO items (label) VALUES (?)", ("filc-sqlite",))
assert conn.execute("SELECT label FROM items").fetchone() == ("filc-sqlite",)
conn.close()

# ssl context & OpenSSL metadata
assert hasattr(ssl, "OPENSSL_VERSION") and "OpenSSL" in ssl.OPENSSL_VERSION
ctx = ssl.create_default_context()
assert ctx.check_hostname is True

# ctypes
c_val = ctypes.c_int(42)
assert c_val.value == 42

# threading
out = []
t = threading.Thread(target=lambda: out.append(6 * 7))
t.start()
t.join()
assert out == [42]

# subprocess
sub = subprocess.run([sys.executable, "-c", "print('SUBPROC_OK')"], check=True, capture_output=True, text=True)
assert sub.stdout.strip() == "SUBPROC_OK"

gc.collect()
print("FILC_PYTHON_DOCKER_SMOKE_OK")
EOF
)"
echo "$SCRIPT_OUT"
printf '%s\n' "$SCRIPT_OUT" | grep -Fxq "FILC_PYTHON_DOCKER_SMOKE_OK"

# 4. Verify python3 -m venv creation, bundled pip inside venv, and offline pure-Python package install
VENV_OUT="$(docker run --rm --user nobody "${IMAGE}" sh -eux -c '
  tmp="$(mktemp -d)"
  trap "rm -rf \"$tmp\"" EXIT
  python3 -m venv "$tmp/venv"
  "$tmp/venv/bin/python" --version
  "$tmp/venv/bin/pip" --version

  # Build a minimal pure-Python wheel locally without network access and install it via pip
  mkdir -p "$tmp/pkg/filc_hello" "$tmp/wheels"
  cat > "$tmp/pkg/filc_hello/__init__.py" <<'\''PY'\''
def greet():
    return "FILC_VENV_PKG_OK"
PY
  "$tmp/venv/bin/python" - "$tmp" <<'\''PY'\''
import base64, hashlib, os, sys, zipfile

root = sys.argv[1]
whl = os.path.join(root, "wheels", "filc_hello-0.1.0-py3-none-any.whl")
files = {
    "filc_hello/__init__.py": open(os.path.join(root, "pkg/filc_hello/__init__.py"), "rb").read(),
    "filc_hello-0.1.0.dist-info/METADATA": b"Metadata-Version: 2.1\nName: filc-hello\nVersion: 0.1.0\n",
    "filc_hello-0.1.0.dist-info/WHEEL": b"Wheel-Version: 1.0\nGenerator: filc-smoke\nRoot-Is-Purelib: true\nTag: py3-none-any\n",
}
records = []
with zipfile.ZipFile(whl, "w") as zf:
    for name, data in files.items():
        zf.writestr(name, data)
        digest = base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=").decode("ascii")
        records.append(f"{name},sha256={digest},{len(data)}")
    records.append("filc_hello-0.1.0.dist-info/RECORD,,")
    zf.writestr("filc_hello-0.1.0.dist-info/RECORD", "\n".join(records) + "\n")
PY
  HOME="$tmp" "$tmp/venv/bin/pip" install --no-index --find-links "$tmp/wheels" --no-cache-dir filc-hello >/dev/null
  "$tmp/venv/bin/python" -c "import filc_hello; print(filc_hello.greet())"
' 2>&1)"
echo "$VENV_OUT"
printf '%s\n' "$VENV_OUT" | grep -Fxq "FILC_VENV_PKG_OK"

# 5. Drop-in acceptance test (downstream Dockerfile swapping only FROM)
TMP_CTX="$(mktemp -d)"
TMP_DIRS+=("$TMP_CTX")
DROPIN_TAG="filc-python-dropin-test:${PYTHON_SERIES}-${VARIANT}-$$"
DROPIN_TAGS+=("$DROPIN_TAG")
cat > "${TMP_CTX}/app.py" <<'EOF'
import ctypes, hashlib, json, os, sqlite3, ssl, sys

conn = sqlite3.connect(":memory:")
val = conn.execute("SELECT 21 * 2").fetchone()[0]
conn.close()
print(json.dumps({
    "python_version": ".".join(str(x) for x in sys.version_info[:3]),
    "sqlite": val,
    "ctypes": ctypes.c_int(7).value,
    "openssl": "OpenSSL" in ssl.OPENSSL_VERSION,
    "sha256": hashlib.sha256(b"hello\n").hexdigest(),
}))
EOF
cat > "${TMP_CTX}/Dockerfile" <<EOF
FROM ${IMAGE}
WORKDIR /usr/src/app
COPY app.py /usr/src/app/app.py
CMD ["python3", "/usr/src/app/app.py"]
EOF
docker build -q -t "$DROPIN_TAG" "$TMP_CTX" >/dev/null

DROPIN_OUT="$(docker run --rm "$DROPIN_TAG" 2>&1)"
echo "Drop-in app output: ${DROPIN_OUT}"
printf '%s\n' "$DROPIN_OUT" | grep -Fq "\"python_version\": \"${PYTHON_VERSION}\""
printf '%s\n' "$DROPIN_OUT" | grep -Fq '"sqlite": 42'
printf '%s\n' "$DROPIN_OUT" | grep -Fq '"ctypes": 7'
printf '%s\n' "$DROPIN_OUT" | grep -Fq '"openssl": true'
printf '%s\n' "$DROPIN_OUT" | grep -Fq '"sha256": "5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03"'

# Verify bundled toolchain & port licenses inside the image
docker run --rm --entrypoint /bin/sh "$IMAGE" -ceu '
  root="/opt/filc/${FILC_CHANNEL}"
  test -s "${root}/NOTICE"
  test -s "${root}/IMAGE-LICENSES.txt"
  test -d "${root}/LICENSES"
  test -s "${root}/pizfix/share/licenses/python/PACKAGE-NOTICE.txt"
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

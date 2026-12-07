# Unofficial Python built with Fil-C (`jonasborchelt/filc-python`)

**Unofficial Python built with Fil-C (memory-safe). Toolchain and ports: https://filc.connected.link**

Drop-in container image for memory-safe CPython compiled with [Fil-C](https://filc.connected.link) (hardware-independent C/C++ memory safety via capability pointers and garbage-collected runtime checks), modeled after the official Debian slim `python` Docker image so existing Dockerfiles only need to swap `FROM python:3.12-slim` for `FROM jonasborchelt/filc-python:3.12-slim`.

This is an unofficial Fil-C distribution and is not affiliated with or endorsed by the Python Software Foundation.

## Tags

| Series | Tags | Support |
|---|---|---|
| Python 3.12 | `3.12-slim`, `3.12`, `3.12.16-slim`, `3.12.16`, `3-slim`, `3`, `latest` | active |

## Drop-In Compatibility

- Official paths and defaults: `/usr/local/bin/python`, `/usr/local/bin/python3`, `/usr/local/bin/python3.12`, `/usr/local/bin/pip`, `/usr/local/bin/pip3`, `/usr/local/bin/pydoc`, `LANG=C.UTF-8`, `PYTHON_VERSION`, `SSL_CERT_FILE`, and default `CMD ["python3"]`.
- Standard library C extensions compiled with Fil-C: `ssl` (OpenSSL), `sqlite3` (SQLite), `ctypes` (`libffi`), `zlib`, `bz2`, `lzma` (`xz`), `xml.etree`/`pyexpat` (`expat`), `readline`/`curses` (`libedit`/`ncurses`), `hashlib`, `json`, `venv`, and bundled `ensurepip` / `pip`.
- Pure-Python packages install directly via `pip` and `python3 -m venv`. Packages with native C extensions require wheels compiled against the Fil-C toolchain and ABI rather than Debian glibc `gcc` (which is omitted from this slim runtime image).

## Usage

Run a one-liner or script:

```bash
docker run --rm jonasborchelt/filc-python:3.12-slim python3 --version
docker run --rm -v "$PWD:/app" -w /app jonasborchelt/filc-python:3.12-slim python3 app.py
```

Swap `FROM` in an existing Dockerfile:

```dockerfile
FROM jonasborchelt/filc-python:3.12-slim
WORKDIR /usr/src/app
COPY requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt
COPY . .
CMD ["python3", "app.py"]
```

## Supply-Chain Verification

During build, the builder stage downloads the Fil-C runtime and Python port packages from the pinned channel on `https://filc.connected.link` via `install.sh`, verifies the minisign signatures on `index.json` and `SHA256SUMS` against the pinned public key (`ports/ports-pubkey.pub`), and verifies the SHA-256 digest of every package archive before extracting. The final runtime stage contains only the Fil-C runtime libraries and Python runtime files (no compiler toolchain, static archives, or build tools).

## Attribution

Container layout and environment conventions (`/usr/local/bin/python`, `/usr/local/bin/python3`, `/usr/local/bin/pip`, `LANG=C.UTF-8`, `PYTHON_VERSION`, and `CMD ["python3"]`) follow the official [docker-library/python](https://github.com/docker-library/python) project (MIT License).

## Licenses, Source Availability & Warranty Notice

- **In-image licenses:** Verbatim toolchain and port license texts plus per-package `PACKAGE-NOTICE.txt` files are included inside the image under `/opt/filc/<channel>/LICENSES/`, `/opt/filc/<channel>/NOTICE`, `/opt/filc/<channel>/IMAGE-LICENSES.txt`, and `/opt/filc/<channel>/pizfix/share/licenses/<port>/`.
- **Corresponding sources & recipes:** Pinned upstream source archives, build scripts, and patch series are published alongside the signed port channel at [https://filc.connected.link/ports](https://filc.connected.link/ports) and in [https://github.com/JonasBorchelt/filc-patches](https://github.com/JonasBorchelt/filc-patches).
- **Warranty & build distribution disclaimer:** These binaries are built from unmodified or patched upstream sources and are provided "AS IS", without warranty of any kind, express or implied, including merchantability and fitness for a particular purpose. To the maximum extent permitted by applicable law, the distributor of these builds is not liable for any damages arising from their use. All copyrights, trademarks, and license rights in the upstream software remain with their respective upstream authors. Unless required by applicable law or agreed to in writing, this unofficial image and all bundled upstream components are distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the bundled license texts for complete terms.

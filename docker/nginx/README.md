# Unofficial nginx built with Fil-C (`jonasborchelt/filc-nginx`)

**Unofficial nginx built with Fil-C (memory-safe). Toolchain and ports: https://filc.connected.link**

Drop-in container image for memory-safe nginx compiled with [Fil-C](https://filc.connected.link) (hardware-independent C/C++ memory safety via capability pointers and garbage-collected runtime checks), modeled after the official Debian slim `nginx` Docker image so existing Dockerfiles only need to swap `FROM nginx:stable` for `FROM jonasborchelt/filc-nginx:1.30-slim`.

This is an unofficial Fil-C distribution and is not affiliated with or endorsed by F5 or the nginx project.

## Tags

| Series | Tags | Support |
|---|---|---|
| nginx 1.30 (stable) | `1.30-slim`, `1.30`, `1.30.8-slim`, `1.30.8`, `stable`, `latest` | active |

## Drop-In Compatibility

- Official paths and defaults: `/etc/nginx/nginx.conf`, `/etc/nginx/conf.d/default.conf`, `/etc/nginx/mime.types`, `/usr/share/nginx/html`, `/usr/sbin/nginx`, `/var/cache/nginx`, and `nginx` system user/group (UID/GID `101`).
- Container-friendly logging and signals: `/var/log/nginx/access.log` symlinks to `/dev/stdout`, `/var/log/nginx/error.log` symlinks to `/dev/stderr`, port `80` is exposed, and `STOPSIGNAL SIGQUIT` enables graceful worker shutdown.
- Official entrypoint behavior: `/docker-entrypoint.sh` executes scripts under `/docker-entrypoint.d/` (`*.envsh` sourced, `*.sh` executed), including `/docker-entrypoint.d/20-envsubst-on-templates.sh` for rendering `/etc/nginx/templates/*.template` into `/etc/nginx/conf.d/`.
- Compiled modules: HTTP SSL (`--with-http_ssl_module` against Fil-C OpenSSL), HTTP/2 (`--with-http_v2_module`), PCRE2 (`--with-pcre` against Fil-C PCRE2), gzip and gzip static (`--with-http_gzip_static_module` against Fil-C zlib), and thread pools (`--with-threads`).

## Usage

Run directly on port 8080:

```bash
docker run --rm -p 8080:80 jonasborchelt/filc-nginx:1.30-slim
```

Mount custom static content or configuration:

```bash
docker run --rm -p 8080:80 \
  -v "$PWD/html:/usr/share/nginx/html:ro" \
  -v "$PWD/default.conf:/etc/nginx/conf.d/default.conf:ro" \
  jonasborchelt/filc-nginx:1.30-slim
```

Swap `FROM` in an existing Dockerfile:

```dockerfile
FROM jonasborchelt/filc-nginx:1.30-slim
COPY dist/ /usr/share/nginx/html/
```

## Supply-Chain Verification

During build, the builder stage downloads the Fil-C runtime and nginx port packages (`nginx`, `pcre2`, `zlib`, `openssl`) from the pinned channel on `https://filc.connected.link` via `install.sh`, verifies the minisign signatures on `index.json` and `SHA256SUMS` against the pinned public key (`ports/ports-pubkey.pub`), and verifies the SHA-256 digest of every package archive before extracting. The final runtime stage contains only the Fil-C runtime libraries and nginx runtime files (no compiler toolchain, static archives, or build tools).

## Attribution

Container layout, `/docker-entrypoint.sh`, `/docker-entrypoint.d/20-envsubst-on-templates.sh`, `STOPSIGNAL SIGQUIT`, and default configuration conventions follow the official [nginxinc/docker-nginx](https://github.com/nginxinc/docker-nginx) project (BSD-2-Clause License).

## Licenses, Source Availability & Warranty Notice

- **In-image licenses:** Verbatim toolchain and port license texts plus per-package `PACKAGE-NOTICE.txt` files are included inside the image under `/opt/filc/<channel>/LICENSES/`, `/opt/filc/<channel>/NOTICE`, `/opt/filc/<channel>/IMAGE-LICENSES.txt`, and `/opt/filc/<channel>/pizfix/share/licenses/<port>/`.
- **Corresponding sources & recipes:** Pinned upstream source archives, build scripts, and patch series are published alongside the signed port channel at [https://filc.connected.link/ports](https://filc.connected.link/ports) and in [https://github.com/JonasBorchelt/filc-patches](https://github.com/JonasBorchelt/filc-patches).
- **Warranty & build distribution disclaimer:** These binaries are built from unmodified or patched upstream sources and are provided "AS IS", without warranty of any kind, express or implied, including merchantability and fitness for a particular purpose. To the maximum extent permitted by applicable law, the distributor of these builds is not liable for any damages arising from their use. All copyrights, trademarks, and license rights in the upstream software remain with their respective upstream authors. Unless required by applicable law or agreed to in writing, this unofficial image and all bundled upstream components are distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the bundled license texts for complete terms.

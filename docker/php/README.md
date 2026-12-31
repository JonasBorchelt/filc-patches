# Unofficial PHP built with Fil-C (`jonasborchelt/filc-php`)

**Unofficial PHP built with Fil-C (memory-safe). Toolchain and ports: https://filc.connected.link**

Drop-in container images for memory-safe PHP compiled with [Fil-C](https://filc.connected.link) (hardware-independent C/C++ memory safety via capability pointers and garbage-collected runtime checks), modeled after the official Debian `php` Docker images so existing Dockerfiles only need to swap `FROM php:8.x-...` for `FROM jonasborchelt/filc-php:8.x-...`.

## Tags

| Series | CLI tags | FPM tags | Support |
|---|---|---|---|
| PHP 8.6 | `8.6-cli`, `8.6`, `8.6.1-cli`, `8.6.1`, `latest` | `8.6-fpm`, `8.6.1-fpm` | active |
| PHP 8.5 | `8.5-cli`, `8.5`, `8.5.14-cli`, `8.5.14` | `8.5-fpm`, `8.5.14-fpm` | active |
| PHP 8.4 | `8.4-cli`, `8.4`, `8.4.29-cli`, `8.4.29` | `8.4-fpm`, `8.4.29-fpm` | active |
| PHP 8.3 | `8.3-cli`, `8.3`, `8.3.38-cli`, `8.3.38` | `8.3-fpm`, `8.3.38-fpm` | active |
| PHP 8.2 | `8.2-cli`, `8.2`, `8.2.37-cli`, `8.2.37` | `8.2-fpm`, `8.2.37-fpm` | active |
| PHP 7.4 (Freexian ELTS) | `7.4-cli`, `7.4`, `7.4.33-cli`, `7.4.33` | `7.4-fpm`, `7.4.33-fpm` | eol (Freexian ELTS, OpenSSL 1.1.1w) |
| PHP 7.3 (Freexian ELTS) | `7.3-cli`, `7.3`, `7.3.31-cli`, `7.3.31` | `7.3-fpm`, `7.3.31-fpm` | eol (Freexian ELTS, OpenSSL 1.1.1w) |
| PHP 7.0 (Freexian ELTS) | `7.0-cli`, `7.0`, `7.0.33-cli`, `7.0.33` | `7.0-fpm`, `7.0.33-fpm` | eol (Freexian ELTS, OpenSSL 1.1.1w) |
| PHP 5.6 (Freexian ELTS) | `5.6-cli`, `5.6`, `5.6.40-cli`, `5.6.40` | `5.6-fpm`, `5.6.40-fpm` | eol (Freexian ELTS, OpenSSL 1.1.1w, static pecl-jsonc) |

Legacy PHP 7.4, 7.3, 7.0, and 5.6 images are built from Freexian Extended LTS sources with backported CVE patches and OpenSSL 1.1.1w, labeled `support=eol`, and controlled by the workflow's `ENABLE_LEGACY_PHP` switch (`true` by default).

Legacy PHP 5.6, 7.0, and 7.3 `mysqlnd` builds do not include the `caching_sha2_password` authentication plugin introduced in PHP 7.4. Connecting those versions to MySQL 8.0+ requires accounts configured with `mysql_native_password` (note that MySQL 8.4 disables `mysql_native_password` by default unless explicitly enabled with `--mysql-native-password=ON`, whereas PHP 7.4 and 8.x support `caching_sha2_password` natively).

## Drop-In Compatibility

- Official paths and environment variables: `/usr/local/bin/php`, `/usr/local/sbin/php-fpm`, `PHP_INI_DIR=/usr/local/etc/php` with `php.ini-development`, `php.ini-production`, `conf.d/`, and `php-fpm.d/` (`www.conf`, `docker.conf`, `zz-docker.conf`).
- Official `docker-php-entrypoint`, `WORKDIR /var/www/html`, `STOPSIGNAL SIGQUIT`, `EXPOSE 9000`, and `www-data` worker user for FPM.
- Drop-in helper commands: `docker-php-ext-install`, `docker-php-ext-enable`, `docker-php-ext-configure`, and `docker-php-source`. Prebuilt Fil-C extensions are activated without invoking a C compiler; unavailable extensions exit with a clear Fil-C guidance message.
- Prebuilt loadable shared extensions ready for `docker-php-ext-enable` / `docker-php-ext-install`:
  - PHP 8.2–8.6: `mysqli`, `pdo_mysql`, `pgsql`, `pdo_pgsql`, `gmp`, `soap`, `gd` (PNG, JPEG, WebP, FreeType), and `zip` (external `libzip`)
  - PHP 7.0, 7.3, 7.4: `mysqli`, `pdo_mysql`, `soap`, `gd` (PNG, JPEG, WebP, FreeType), and `zip` (external `libzip`; plus `opcache` enabled by default)
  - PHP 5.6: `mysql`, `mysqli`, `pdo_mysql`, `soap`, `gd` (PNG, JPEG, FreeType), and `zip` (external `libzip`; plus `opcache` enabled by default)
- Built-in extensions across all series: `openssl`, `curl`, `sqlite3`, `pdo_sqlite`, `intl`, `mbstring`, `bcmath`, `calendar`, `exif`, `pcntl`, `sockets`, `zlib`, `bz2`, `json` (static `pecl-jsonc` on PHP 5.6), `mysqlnd`, `dom`, `simplexml`, `xmlwriter`, `iconv`, and `opcache` (plus `sodium` on PHP 7.3+ and 8.x).
- **Allocator and `memory_limit` behavior under Fil-C:** To preserve per-value Fil-C capability bounds instead of grouping PHP values into 2 MiB Zend chunks, all images default to a tracked system allocator (`USE_ZEND_ALLOC=0`, `USE_TRACKED_ALLOC=1`), so `memory_limit` and `memory_get_usage()` remain active across all PHP series:
  - **PHP 8.2–8.6:** Use PHP's built-in tracked system allocator by default (`USE_TRACKED_ALLOC=1`).
  - **Legacy PHP 5.6, 7.0, 7.3, and 7.4:** Track live allocation sizes in O(1) directly from Fil-C pointer capability bounds (`memory_limit`, `memory_get_usage()`, and `memory_get_peak_usage()` are active by default; set `USE_TRACKED_ALLOC=0` to opt out).
  - Container memory limits (for example `docker run --memory=512m` or Kubernetes `resources.limits.memory`) remain recommended as an outer process ceiling. Setting `USE_ZEND_ALLOC=1` switches back to Zend's 2 MiB chunk allocator at the cost of coarser capability bounds.

## Usage

Run a CLI script:

```bash
docker run --rm jonasborchelt/filc-php:8.6-cli php -v
docker run --rm -v "$PWD:/app" -w /app jonasborchelt/filc-php:8.6-cli php script.php
```

Run PHP-FPM on port `9000`:

```bash
docker run --rm -p 9000:9000 -v "$PWD:/var/www/html" jonasborchelt/filc-php:8.6-fpm
```

Swap `FROM` in an existing Dockerfile:

```dockerfile
FROM jonasborchelt/filc-php:8.6-fpm
RUN cp "$PHP_INI_DIR/php.ini-production" "$PHP_INI_DIR/php.ini" && \
    docker-php-ext-install pdo_mysql mysqli pdo_pgsql pgsql gmp soap intl bcmath opcache
COPY . /var/www/html
```

## Supply-Chain Verification

During build, the builder stage downloads the Fil-C runtime and PHP port packages from the pinned channel on `https://filc.connected.link` via `install.sh`, verifies the minisign signatures on `index.json` and `SHA256SUMS` against the pinned public key (`ports/ports-pubkey.pub`), and verifies the SHA-256 digest of every package archive before extracting. The final runtime stage contains only the Fil-C runtime libraries and PHP binaries (no compiler toolchain or build tools).

## Licenses, Source Availability & Warranty Notice

- **In-image licenses:** Verbatim toolchain and port license texts (including both GNU GPL-3.0 and GNU LGPL-3.0 texts for dynamically linked LGPL-3.0 libraries such as `gmp`, `libunistring`, and `libidn2`) plus per-package `PACKAGE-NOTICE.txt` files are included inside the image under `/opt/filc/<channel>/LICENSES/`, `/opt/filc/<channel>/NOTICE`, `/opt/filc/<channel>/IMAGE-LICENSES.txt`, and `/opt/filc/<channel>/pizfix/share/licenses/<port>/`.
- **Corresponding sources & recipes (GPL/LGPL):** Pinned upstream source archives (`src/`), build recipes and patches (`recipes/`), and full build scripts are published alongside the signed port channel at [https://filc.connected.link/ports](https://filc.connected.link/ports) and in [https://github.com/JonasBorchelt/filc-patches](https://github.com/JonasBorchelt/filc-patches).
- **Warranty & build distribution disclaimer:** These binaries are built from unmodified or patched upstream sources and are provided "AS IS", without warranty of any kind, express or implied, including merchantability and fitness for a particular purpose. To the maximum extent permitted by applicable law, the distributor of these builds is not liable for any damages arising from their use. All copyrights, trademarks, and license rights in the upstream software remain with their respective upstream authors. Unless required by applicable law or agreed to in writing, this unofficial image and all bundled upstream components are distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the bundled license texts for complete terms.

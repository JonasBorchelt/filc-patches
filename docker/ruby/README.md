# Unofficial Ruby built with Fil-C (`jonasborchelt/filc-ruby`)

**Unofficial Ruby built with Fil-C (memory-safe). Toolchain and ports: https://filc.connected.link**

Drop-in container images for memory-safe Ruby compiled with [Fil-C](https://filc.connected.link) (hardware-independent C/C++ memory safety via capability pointers and garbage-collected runtime checks), modeled after the official Debian slim `ruby` Docker images so existing Dockerfiles only need to swap `FROM ruby:3.x-slim` for `FROM jonasborchelt/filc-ruby:3.x-slim`.

## Tags

| Series | Tags | Support |
|---|---|---|
| Ruby 4.0 | `4.0-slim`, `4.0`, `4.0.10-slim`, `4.0.10`, `latest` | active |
| Ruby 3.4 | `3.4-slim`, `3.4`, `3.4.13-slim`, `3.4.13` | active |
| Ruby 3.3 | `3.3-slim`, `3.3`, `3.3.14-slim`, `3.3.14` | active |

## Drop-In Compatibility

- Official paths and environment variables: `/usr/local/bin/ruby`, `/usr/local/bin/gem`, `/usr/local/bin/bundle`, `/usr/local/bin/bundler`, `/usr/local/bin/irb`, `/usr/local/bin/rake`, `/usr/local/bin/rdoc`, `/usr/local/bin/ri`, `/usr/local/bin/erb`, `LANG=C.UTF-8`, `RUBY_MAJOR`, `RUBY_VERSION`, `GEM_HOME=/usr/local/bundle`, `BUNDLE_SILENCE_ROOT_WARNING=1`, `BUNDLE_APP_CONFIG=/usr/local/bundle`, and `PATH="$GEM_HOME/bin:..."`.
- Sticky-bit permissions (`chmod 1777 "$GEM_HOME"`) so non-root containers can install pure-Ruby gems into `/usr/local/bundle`.
- Default command `CMD ["irb"]` plus a lightweight `docker-ruby-entrypoint` that passes option-prefixed arguments (such as `-e` or `--version`) directly to `ruby`.
- No JIT (`YJIT`/`RJIT`/`ZJIT`) under Fil-C: the image runs the standard CRuby interpreter, identical to official Ruby without `--yjit`/`--zjit` (`defined?(RubyVM::YJIT)` and `defined?(RubyVM::ZJIT)` are `nil`, and passing `--yjit` or `--zjit` prints a standard warning rather than crashing).
- `ObjectSpace.each_object` and `ObjectSpace._id2ref` (for heap objects) raise a catchable `NotImplementedError` under Fil-C's concurrent GC and InvisiCaps; `ObjectSpace::WeakMap`, `ObjectSpace.define_finalizer`, `TracePoint`, `Kernel#set_trace_func`, `Coverage`, and the `debug` gem are supported.
- Built-in Fil-C compiled standard extensions and bundled C gems: `openssl`, `zlib`, `psych` (`libyaml`), `fiddle` (`libffi`), `bigdecimal`, `racc`, `json`, `digest`, `ripper`, `prism` (3.4/4.0), `socket`, `stringio`, `strscan`, `io/console`, `etc`, `pathname`, and more.
- Pure-Ruby gems install directly via `gem` and `bundle`. Native C-extension gems require compilation against the Fil-C toolchain and ABI rather than Debian's glibc `gcc` (which is omitted from this slim runtime image).

## Usage

Run a one-liner or script:

```bash
docker run --rm jonasborchelt/filc-ruby:4.0-slim ruby -v
docker run --rm -v "$PWD:/app" -w /app jonasborchelt/filc-ruby:3.4-slim ruby script.rb
```

Swap `FROM` in an existing Dockerfile:

```dockerfile
FROM jonasborchelt/filc-ruby:4.0-slim
WORKDIR /usr/src/app
COPY Gemfile Gemfile.lock ./
RUN bundle install
COPY . .
CMD ["ruby", "app.rb"]
```

## Supply-Chain Verification

During build, the builder stage downloads the Fil-C runtime and Ruby port packages from the pinned channel on `https://filc.connected.link` via `install.sh`, verifies the minisign signatures on `index.json` and `SHA256SUMS` against the pinned public key (`ports/ports-pubkey.pub`), and verifies the SHA-256 digest of every package archive before extracting. The final runtime stage contains only the Fil-C runtime libraries and Ruby runtime files (no compiler toolchain, static archives, or build tools).

## Attribution

Container environment conventions (`GEM_HOME=/usr/local/bundle`, `BUNDLE_SILENCE_ROOT_WARNING=1`, `BUNDLE_APP_CONFIG="$GEM_HOME"`, `chmod 1777 "$GEM_HOME"`, and `CMD ["irb"]`) follow the official [docker-library/ruby](https://github.com/docker-library/ruby) project (MIT License).

## Licenses, Source Availability & Warranty Notice

- **In-image licenses:** Verbatim toolchain and port license texts plus per-package `PACKAGE-NOTICE.txt` files are included inside the image under `/opt/filc/<channel>/LICENSES/`, `/opt/filc/<channel>/NOTICE`, `/opt/filc/<channel>/IMAGE-LICENSES.txt`, and `/opt/filc/<channel>/pizfix/share/licenses/<port>/`.
- **Corresponding sources & recipes:** Pinned upstream source archives, build scripts, and patch series are published alongside the signed port channel at [https://filc.connected.link/ports](https://filc.connected.link/ports) and in [https://github.com/JonasBorchelt/filc-patches](https://github.com/JonasBorchelt/filc-patches).
- **Warranty & build distribution disclaimer:** These binaries are built from unmodified or patched upstream sources and are provided "AS IS", without warranty of any kind, express or implied, including merchantability and fitness for a particular purpose. To the maximum extent permitted by applicable law, the distributor of these builds is not liable for any damages arising from their use. All copyrights, trademarks, and license rights in the upstream software remain with their respective upstream authors. Unless required by applicable law or agreed to in writing, this unofficial image and all bundled upstream components are distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the bundled license texts for complete terms.

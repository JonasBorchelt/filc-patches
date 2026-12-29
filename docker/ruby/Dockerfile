# syntax=docker/dockerfile:1.7
#
# Unofficial Ruby built with Fil-C (memory-safe).
# Container environment layout (GEM_HOME, BUNDLE_SILENCE_ROOT_WARNING,
# BUNDLE_APP_CONFIG, chmod 1777 on GEM_HOME, and default CMD ["irb"])
# follows the official docker-library/ruby conventions (MIT License,
# https://github.com/docker-library/ruby).

ARG DEBIAN_IMAGE=debian:trixie-slim

FROM ${DEBIAN_IMAGE} AS builder

ARG RUBY_VERSION=4.0
ARG FILC_CHANNEL
ARG FILC_BASE_URL=https://filc.connected.link
ARG FILC_GITHUB_RELEASE_URL=
ARG FILC_PORTS_PUBKEY=RWT2dYx3VZcu1VQHTUZVtNBb3pczC9wO94+zUWYQt2gE0+I8KuF3PGy/
ARG FILC_USER_AGENT=

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update -qq && \
    apt-get install -y -qq --no-install-recommends \
      bash ca-certificates coreutils curl linux-libc-dev mawk minisign patchelf tar xz-utils && \
    rm -rf /var/lib/apt/lists/*

COPY ports/ports-pubkey.pub /tmp/ports-pubkey.pub
COPY docker/install-filc-common.sh /tmp/install-filc-common.sh
COPY docker/install.sh.sha256 /tmp/install.sh.sha256
COPY docker/ruby/install-filc-ruby.sh /tmp/install-filc-ruby.sh

ARG FILC_DOWNLOAD_CACHE_BUST=
RUN : "${FILC_DOWNLOAD_CACHE_BUST}" && \
    chmod 0755 /tmp/install-filc-ruby.sh && \
    RUBY_VERSION="${RUBY_VERSION}" \
    FILC_CHANNEL="${FILC_CHANNEL}" \
    FILC_BASE_URL="${FILC_BASE_URL}" \
    FILC_GITHUB_RELEASE_URL="${FILC_GITHUB_RELEASE_URL}" \
    FILC_PORTS_PUBKEY="${FILC_PORTS_PUBKEY}" \
    FILC_PUBKEY_FILE="/tmp/ports-pubkey.pub" \
    FILC_INSTALL_COMMON="/tmp/install-filc-common.sh" \
    FILC_INSTALL_SH_SHA256_FILE="/tmp/install.sh.sha256" \
    FILC_USER_AGENT="${FILC_USER_AGENT:-filc-image-ci/ruby-${RUBY_VERSION}}" \
    /tmp/install-filc-ruby.sh /runtime && \
    rm -f /tmp/install-filc-ruby.sh /tmp/install-filc-common.sh /tmp/install.sh.sha256 /tmp/ports-pubkey.pub

FROM ${DEBIAN_IMAGE} AS base

ARG RUBY_VERSION=4.0
ARG RUBY_FULL_VERSION=4.0.10
ARG FILC_CHANNEL
ARG SUPPORT_TIER=active

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    FILC_CHANNEL="${FILC_CHANNEL}" \
    RUBY_MAJOR="${RUBY_VERSION}" \
    RUBY_SERIES="${RUBY_VERSION}" \
    RUBY_VERSION="${RUBY_FULL_VERSION}" \
    GEM_HOME="/usr/local/bundle" \
    BUNDLE_SILENCE_ROOT_WARNING=1 \
    SSL_CERT_FILE="/etc/ssl/certs/ca-certificates.crt" \
    SSL_CERT_DIR="/etc/ssl/certs"
ENV BUNDLE_APP_CONFIG="${GEM_HOME}" \
    PATH="${GEM_HOME}/bin:/usr/local/sbin:/usr/local/bin:/opt/filc/${FILC_CHANNEL}/pizfix/bin:/usr/sbin:/usr/bin:/sbin:/bin"

LABEL org.opencontainers.image.vendor="filc-patches" \
      org.opencontainers.image.source="https://github.com/JonasBorchelt/filc-patches" \
      org.opencontainers.image.url="https://filc.connected.link" \
      org.opencontainers.image.documentation="https://filc.connected.link" \
      org.opencontainers.image.description="Unofficial Ruby built with Fil-C (memory-safe). Licenses: /opt/filc/${FILC_CHANNEL}/pizfix/share/licenses; sources: https://filc.connected.link/ports" \
      org.opencontainers.image.licenses="(Ruby OR BSD-2-Clause) AND Apache-2.0 AND Apache-2.0 WITH LLVM-exception AND BSD-2-Clause AND BSD-3-Clause AND MIT AND MIT-open-group AND ISC AND Zlib" \
      org.opencontainers.image.version="${RUBY_FULL_VERSION}" \
      dev.filc.channel="${FILC_CHANNEL}" \
      dev.filc.licenses.path="/opt/filc/${FILC_CHANNEL}/pizfix/share/licenses" \
      dev.filc.sources.url="https://filc.connected.link/ports" \
      dev.filc.ruby.series="${RUBY_SERIES}" \
      support="${SUPPORT_TIER}"

RUN apt-get update -qq && \
    apt-get install -y -qq --no-install-recommends ca-certificates tzdata && \
    rm -rf /var/lib/apt/lists/* && \
    mkdir -p "${GEM_HOME}" && \
    chmod 1777 "${GEM_HOME}"

COPY --from=builder /runtime/opt/filc /opt/filc
COPY docker/ruby/docker-ruby-entrypoint /usr/local/bin/docker-ruby-entrypoint

RUN set -eu; \
    chmod 0755 /usr/local/bin/docker-ruby-entrypoint; \
    bin_dir="/opt/filc/${FILC_CHANNEL}/pizfix/bin"; \
    suffix=""; \
    if [ "${RUBY_SERIES}" != "3.3" ]; then \
      suffix="${RUBY_SERIES}"; \
    fi; \
    for tool in ruby gem bundle bundler irb rake rdoc ri erb rdbg rbs typeprof syntax_suggest; do \
      if [ -x "${bin_dir}/${tool}${suffix}" ]; then \
        ln -sfn "${bin_dir}/${tool}${suffix}" "/usr/local/bin/${tool}"; \
      elif [ -n "${suffix}" ] && [ -x "${bin_dir}/${tool}" ]; then \
        ln -sfn "${bin_dir}/${tool}" "/usr/local/bin/${tool}"; \
      fi; \
    done; \
    ln -sfn "${bin_dir}/ruby${suffix}" "/usr/local/bin/ruby${RUBY_SERIES}"; \
    test -x /usr/local/bin/ruby; \
    actual="$(/usr/local/bin/ruby --disable-gems -e 'print RUBY_VERSION')"; \
    if [ "$actual" != "${RUBY_FULL_VERSION}" ]; then \
      echo "error: expected ${RUBY_FULL_VERSION}, got $actual" >&2; \
      exit 1; \
    fi; \
    test -x "/usr/local/bin/ruby${RUBY_SERIES}"; \
    test -x /usr/local/bin/gem; \
    test -x /usr/local/bin/bundle; \
    test -x /usr/local/bin/irb; \
    test -x /usr/local/bin/rake

FROM base AS slim

LABEL org.opencontainers.image.title="Unofficial Ruby ${RUBY_SERIES} (slim) built with Fil-C"

ENTRYPOINT ["docker-ruby-entrypoint"]
CMD ["irb"]

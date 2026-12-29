# syntax=docker/dockerfile:1.7
#
# Unofficial Python built with Fil-C (memory-safe).
# Container environment layout (/usr/local/bin/python, /usr/local/bin/python3,
# /usr/local/bin/pip, /usr/local/bin/pip3, LANG=C.UTF-8, PYTHON_VERSION, and
# default CMD ["python3"]) follows the official docker-library/python
# conventions (MIT License, https://github.com/docker-library/python).

ARG DEBIAN_IMAGE=debian:trixie-slim

FROM ${DEBIAN_IMAGE} AS builder

ARG PYTHON_SERIES=3.12
ARG PYTHON_VERSION=3.12.16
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
COPY docker/python/install-filc-python.sh /tmp/install-filc-python.sh

ARG FILC_DOWNLOAD_CACHE_BUST=
RUN : "${FILC_DOWNLOAD_CACHE_BUST}" && \
    chmod 0755 /tmp/install-filc-python.sh && \
    PYTHON_SERIES="${PYTHON_SERIES}" \
    PYTHON_VERSION="${PYTHON_VERSION}" \
    FILC_CHANNEL="${FILC_CHANNEL}" \
    FILC_BASE_URL="${FILC_BASE_URL}" \
    FILC_GITHUB_RELEASE_URL="${FILC_GITHUB_RELEASE_URL}" \
    FILC_PORTS_PUBKEY="${FILC_PORTS_PUBKEY}" \
    FILC_PUBKEY_FILE="/tmp/ports-pubkey.pub" \
    FILC_INSTALL_COMMON="/tmp/install-filc-common.sh" \
    FILC_INSTALL_SH_SHA256_FILE="/tmp/install.sh.sha256" \
    FILC_USER_AGENT="${FILC_USER_AGENT:-filc-image-ci/python-${PYTHON_SERIES}}" \
    /tmp/install-filc-python.sh /runtime && \
    rm -f /tmp/install-filc-python.sh /tmp/install-filc-common.sh /tmp/install.sh.sha256 /tmp/ports-pubkey.pub

FROM ${DEBIAN_IMAGE} AS base

ARG PYTHON_SERIES=3.12
ARG PYTHON_VERSION=3.12.16
ARG FILC_CHANNEL
ARG SUPPORT_TIER=active

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    FILC_CHANNEL="${FILC_CHANNEL}" \
    PYTHON_SERIES="${PYTHON_SERIES}" \
    PYTHON_VERSION="${PYTHON_VERSION}" \
    SSL_CERT_FILE="/etc/ssl/certs/ca-certificates.crt" \
    SSL_CERT_DIR="/etc/ssl/certs" \
    PATH="/usr/local/sbin:/usr/local/bin:/opt/filc/${FILC_CHANNEL}/pizfix/bin:/usr/sbin:/usr/bin:/sbin:/bin"

LABEL org.opencontainers.image.vendor="filc-patches" \
      org.opencontainers.image.source="https://github.com/JonasBorchelt/filc-patches" \
      org.opencontainers.image.url="https://filc.connected.link" \
      org.opencontainers.image.documentation="https://filc.connected.link" \
      org.opencontainers.image.description="Unofficial Python built with Fil-C (memory-safe). Licenses: /opt/filc/${FILC_CHANNEL}/pizfix/share/licenses; sources: https://filc.connected.link/ports" \
      org.opencontainers.image.licenses="PSF-2.0 AND Apache-2.0 AND Apache-2.0 WITH LLVM-exception AND BSD-2-Clause AND BSD-3-Clause AND MIT AND MIT-open-group AND ISC AND Zlib AND bzip2-1.0.6 AND 0BSD AND blessing" \
      org.opencontainers.image.version="${PYTHON_VERSION}" \
      dev.filc.channel="${FILC_CHANNEL}" \
      dev.filc.licenses.path="/opt/filc/${FILC_CHANNEL}/pizfix/share/licenses" \
      dev.filc.sources.url="https://filc.connected.link/ports" \
      dev.filc.python.series="${PYTHON_SERIES}" \
      support="${SUPPORT_TIER}"

RUN apt-get update -qq && \
    apt-get install -y -qq --no-install-recommends ca-certificates tzdata && \
    rm -rf /var/lib/apt/lists/*

COPY --from=builder /runtime/opt/filc /opt/filc

RUN set -eu; \
    bin_dir="/opt/filc/${FILC_CHANNEL}/pizfix/bin"; \
    for tool in "python${PYTHON_SERIES}" python3 "pip${PYTHON_SERIES}" pip3 "pydoc${PYTHON_SERIES}" pydoc3 "idle${PYTHON_SERIES}" idle3 2to3 "2to3-${PYTHON_SERIES}"; do \
      if [ -x "${bin_dir}/${tool}" ]; then \
        ln -sfn "${bin_dir}/${tool}" "/usr/local/bin/${tool}"; \
      fi; \
    done; \
    ln -sfn python3 /usr/local/bin/python; \
    ln -sfn pip3 /usr/local/bin/pip; \
    if [ -x /usr/local/bin/pydoc3 ]; then \
      ln -sfn pydoc3 /usr/local/bin/pydoc; \
    fi; \
    if [ -x /usr/local/bin/idle3 ]; then \
      ln -sfn idle3 /usr/local/bin/idle; \
    fi; \
    test -x /usr/local/bin/python; \
    test -x /usr/local/bin/python3; \
    actual="$(/usr/local/bin/python3 -I -S -c 'import sys; print(sys.version.split()[0])')"; \
    if [ "$actual" != "${PYTHON_VERSION}" ]; then \
      echo "error: expected ${PYTHON_VERSION}, got $actual" >&2; \
      exit 1; \
    fi; \
    test -x "/usr/local/bin/python${PYTHON_SERIES}"; \
    test -x /usr/local/bin/pip; \
    test -x /usr/local/bin/pip3; \
    /usr/local/bin/python3 --version; \
    /usr/local/bin/pip3 --version

FROM base AS slim

LABEL org.opencontainers.image.title="Unofficial Python ${PYTHON_SERIES} (slim) built with Fil-C"

CMD ["python3"]

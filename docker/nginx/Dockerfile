# syntax=docker/dockerfile:1.7
#
# Unofficial nginx built with Fil-C (memory-safe).
# Container layout (/etc/nginx, /usr/share/nginx/html, stdout/stderr log
# symlinks, /docker-entrypoint.sh with /docker-entrypoint.d, STOPSIGNAL SIGQUIT,
# and default CMD ["nginx", "-g", "daemon off;"]) follows the official
# nginxinc/docker-nginx conventions (BSD-2-Clause License,
# https://github.com/nginxinc/docker-nginx).

ARG DEBIAN_IMAGE=debian:trixie-slim

FROM ${DEBIAN_IMAGE} AS builder

ARG NGINX_SERIES=1.30
ARG NGINX_VERSION=1.30.9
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
COPY docker/nginx/install-filc-nginx.sh /tmp/install-filc-nginx.sh

ARG FILC_DOWNLOAD_CACHE_BUST=
RUN : "${FILC_DOWNLOAD_CACHE_BUST}" && \
    chmod 0755 /tmp/install-filc-nginx.sh && \
    NGINX_SERIES="${NGINX_SERIES}" \
    NGINX_VERSION="${NGINX_VERSION}" \
    FILC_CHANNEL="${FILC_CHANNEL}" \
    FILC_BASE_URL="${FILC_BASE_URL}" \
    FILC_GITHUB_RELEASE_URL="${FILC_GITHUB_RELEASE_URL}" \
    FILC_PORTS_PUBKEY="${FILC_PORTS_PUBKEY}" \
    FILC_PUBKEY_FILE="/tmp/ports-pubkey.pub" \
    FILC_INSTALL_COMMON="/tmp/install-filc-common.sh" \
    FILC_INSTALL_SH_SHA256_FILE="/tmp/install.sh.sha256" \
    FILC_USER_AGENT="${FILC_USER_AGENT:-filc-image-ci/nginx-${NGINX_SERIES}}" \
    /tmp/install-filc-nginx.sh /runtime && \
    rm -f /tmp/install-filc-nginx.sh /tmp/install-filc-common.sh /tmp/install.sh.sha256 /tmp/ports-pubkey.pub

FROM ${DEBIAN_IMAGE} AS base

ARG NGINX_SERIES=1.30
ARG NGINX_VERSION=1.30.9
ARG FILC_CHANNEL
ARG SUPPORT_TIER=active

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    FILC_CHANNEL="${FILC_CHANNEL}" \
    NGINX_SERIES="${NGINX_SERIES}" \
    NGINX_VERSION="${NGINX_VERSION}" \
    SSL_CERT_FILE="/etc/ssl/certs/ca-certificates.crt" \
    SSL_CERT_DIR="/etc/ssl/certs" \
    PATH="/usr/local/sbin:/usr/local/bin:/opt/filc/${FILC_CHANNEL}/pizfix/sbin:/opt/filc/${FILC_CHANNEL}/pizfix/bin:/usr/sbin:/usr/bin:/sbin:/bin"

LABEL org.opencontainers.image.vendor="filc-patches" \
      org.opencontainers.image.source="https://github.com/JonasBorchelt/filc-patches" \
      org.opencontainers.image.url="https://filc.connected.link" \
      org.opencontainers.image.documentation="https://filc.connected.link" \
      org.opencontainers.image.description="Unofficial nginx built with Fil-C (memory-safe). Licenses: /opt/filc/${FILC_CHANNEL}/pizfix/share/licenses; sources: https://filc.connected.link/ports" \
      org.opencontainers.image.licenses="BSD-2-Clause AND BSD-3-Clause AND Apache-2.0 AND Apache-2.0 WITH LLVM-exception AND MIT AND Zlib" \
      org.opencontainers.image.version="${NGINX_VERSION}" \
      dev.filc.channel="${FILC_CHANNEL}" \
      dev.filc.licenses.path="/opt/filc/${FILC_CHANNEL}/pizfix/share/licenses" \
      dev.filc.sources.url="https://filc.connected.link/ports" \
      dev.filc.nginx.series="${NGINX_SERIES}" \
      support="${SUPPORT_TIER}"

RUN apt-get update -qq && \
    apt-get install -y -qq --no-install-recommends ca-certificates gettext-base tzdata && \
    rm -rf /var/lib/apt/lists/* && \
    groupadd --system --gid 101 nginx && \
    useradd --system --gid nginx --no-create-home --home /nonexistent \
      --comment "nginx user" --shell /bin/false --uid 101 nginx

COPY --from=builder /runtime/opt/filc /opt/filc
COPY docker/nginx/nginx.conf /etc/nginx/nginx.conf
COPY docker/nginx/default.conf /etc/nginx/conf.d/default.conf
COPY docker/nginx/docker-entrypoint.sh /docker-entrypoint.sh
COPY docker/nginx/20-envsubst-on-templates.sh /docker-entrypoint.d/20-envsubst-on-templates.sh

RUN set -eu; \
    pizfix="/opt/filc/${FILC_CHANNEL}/pizfix"; \
    chmod 0755 /docker-entrypoint.sh /docker-entrypoint.d/20-envsubst-on-templates.sh; \
    mkdir -p \
      /etc/nginx/conf.d \
      /usr/share/nginx/html \
      /var/cache/nginx/client_temp \
      /var/cache/nginx/proxy_temp \
      /var/cache/nginx/fastcgi_temp \
      /var/cache/nginx/uwsgi_temp \
      /var/cache/nginx/scgi_temp \
      /var/log/nginx \
      /run \
      "${pizfix}/etc" \
      "${pizfix}/var" \
      "${pizfix}/nginx"; \
    for cfg in mime.types fastcgi_params scgi_params uwsgi_params koi-utf koi-win win-utf; do \
      if [ -f "${pizfix}/etc/nginx-defaults/${cfg}" ]; then \
        cp -a "${pizfix}/etc/nginx-defaults/${cfg}" "/etc/nginx/${cfg}"; \
      fi; \
    done; \
    if [ -d "${pizfix}/nginx/html-defaults" ]; then \
      cp -a "${pizfix}/nginx/html-defaults/." /usr/share/nginx/html/; \
    fi; \
    rm -rf "${pizfix}/etc/nginx" "${pizfix}/etc/nginx-defaults" \
           "${pizfix}/var/log/nginx" "${pizfix}/var/run" \
           "${pizfix}/nginx/html" "${pizfix}/nginx/html-defaults"; \
    mkdir -p "${pizfix}/var/log"; \
    ln -sfn /etc/nginx "${pizfix}/etc/nginx"; \
    ln -sfn /var/log/nginx "${pizfix}/var/log/nginx"; \
    ln -sfn /run "${pizfix}/var/run"; \
    ln -sfn /usr/share/nginx/html "${pizfix}/nginx/html"; \
    ln -sf /dev/stdout /var/log/nginx/access.log; \
    ln -sf /dev/stderr /var/log/nginx/error.log; \
    ln -sfn "${pizfix}/sbin/nginx" /usr/sbin/nginx; \
    ln -sfn "${pizfix}/sbin/nginx" /usr/local/sbin/nginx; \
    for tmpdir in client_body_temp proxy_temp fastcgi_temp uwsgi_temp scgi_temp; do \
      mkdir -p "${pizfix}/nginx/${tmpdir}"; \
    done; \
    chown -R nginx:nginx /var/cache/nginx "${pizfix}/nginx"; \
    test -x /usr/sbin/nginx; \
    actual="$(/usr/sbin/nginx -v 2>&1)"; \
    if [ "$actual" != "nginx version: nginx/${NGINX_VERSION}" ]; then \
      echo "error: expected nginx version: nginx/${NGINX_VERSION}, got $actual" >&2; \
      exit 1; \
    fi; \
    test -f /etc/nginx/mime.types; \
    test -f /usr/share/nginx/html/index.html; \
    /usr/sbin/nginx -t

FROM base AS slim

LABEL org.opencontainers.image.title="Unofficial nginx ${NGINX_SERIES} (slim) built with Fil-C"

EXPOSE 80
STOPSIGNAL SIGQUIT

ENTRYPOINT ["/docker-entrypoint.sh"]
CMD ["nginx", "-g", "daemon off;"]

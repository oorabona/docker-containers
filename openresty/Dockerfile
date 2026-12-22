# Dockerfile - alpine (multi-stage)
# https://github.com/openresty/docker-openresty
#
# Multi-stage build: the `builder` stage compiles OpenSSL, PCRE2, OpenResty and
# LuaRocks into /usr/local; the final stage copies that tree onto a clean Alpine
# base with runtime-only packages. The build toolchain (.build-deps) and source
# trees never enter the published image — keeping it ~10x smaller than a
# single-stage build where a later `apk del`/`rm -rf` only whiteouts earlier layers.

ARG REMOTE_CR=ghcr.io/oorabona
ARG RESTY_IMAGE_TAG

# =====================================================================
# Builder stage — compile everything into /usr/local (discarded after build)
# =====================================================================
FROM ${REMOTE_CR}/library/alpine:${RESTY_IMAGE_TAG} AS builder

# Docker Build Arguments
ARG ENABLE_HTTP_PROXY_CONNECT="false"
ARG NGX_PROXY_CONNECT_VERSION
ARG UPSTREAM_VERSION
ARG ARTIFACT_URL
ARG RESTY_OPENSSL_VERSION
ARG RESTY_OPENSSL_PATCH_VERSION
ARG RESTY_OPENSSL_URL_BASE="https://www.openssl.org/source"
ARG RESTY_PCRE_VERSION
ARG RESTY_PCRE_SHA256
ARG RESTY_J
ARG RESTY_CONFIG_OPTIONS="\
    --with-compat \
    --with-file-aio \
    --with-http_addition_module \
    --with-http_auth_request_module \
    --with-http_dav_module \
    --with-http_flv_module \
    --with-http_geoip_module=dynamic \
    --with-http_gunzip_module \
    --with-http_gzip_static_module \
    --with-http_image_filter_module=dynamic \
    --with-http_mp4_module \
    --with-http_random_index_module \
    --with-http_realip_module \
    --with-http_secure_link_module \
    --with-http_slice_module \
    --with-http_ssl_module \
    --with-http_stub_status_module \
    --with-http_sub_module \
    --with-http_v2_module \
    --with-http_xslt_module=dynamic \
    --with-ipv6 \
    --with-mail \
    --with-mail_ssl_module \
    --with-md5-asm \
    --with-pcre-jit \
    --with-sha1-asm \
    --with-stream \
    --with-stream_ssl_module \
    --with-threads \
    "
ARG RESTY_CONFIG_OPTIONS_MORE="-j${RESTY_J}"
ARG RESTY_LUAJIT_OPTIONS="--with-luajit-xcflags='-DLUAJIT_NUMMODE=2 -DLUAJIT_ENABLE_LUA52COMPAT'"
ARG RESTY_ADD_PACKAGE_BUILDDEPS=""
ARG RESTY_ADD_PACKAGE_RUNDEPS=""

# These are not intended to be user-specified
ARG _RESTY_CONFIG_DEPS="--with-pcre \
    --with-cc-opt='-DNGX_LUA_ABORT_AT_PANIC -I/usr/local/openresty/pcre2/include -I/usr/local/openresty/openssl/include' \
    --with-ld-opt='-L/usr/local/openresty/pcre2/lib -L/usr/local/openresty/openssl/lib -Wl,-rpath,/usr/local/openresty/pcre2/lib:/usr/local/openresty/openssl/lib' \
    "

# For Luarocks
ARG LUAROCKS_VERSION

# Validate required build args
RUN : "${UPSTREAM_VERSION:?UPSTREAM_VERSION build-arg is required}" "${ARTIFACT_URL:?ARTIFACT_URL build-arg is required}" "${RESTY_OPENSSL_VERSION:?required}" "${RESTY_OPENSSL_PATCH_VERSION:?required}" "${RESTY_PCRE_VERSION:?required}" "${RESTY_PCRE_SHA256:?required}" "${RESTY_J:?required}" "${NGX_PROXY_CONNECT_VERSION:?required}" "${LUAROCKS_VERSION:?required}"

# STEP 1 - Bootstrap : download and build prerequisites
RUN set -ex \
    && apk add --no-cache --virtual .build-deps \
        build-base \
        ca-certificates \
        coreutils \
        curl \
        gd-dev \
        geoip-dev \
        libxslt-dev \
        linux-headers \
        make \
        perl-dev \
        readline-dev \
        zlib-dev \
        ${RESTY_ADD_PACKAGE_BUILDDEPS} \
    && apk add --no-cache \
        gd \
        geoip \
        libgcc \
        libxslt \
        zlib \
        ${RESTY_ADD_PACKAGE_RUNDEPS} \
    && update-ca-certificates \
    && cd /tmp \
    && curl -fSL --retry 3 --retry-delay 2 --retry-all-errors --connect-timeout 30 "${RESTY_OPENSSL_URL_BASE}/openssl-${RESTY_OPENSSL_VERSION}.tar.gz" -o openssl-${RESTY_OPENSSL_VERSION}.tar.gz \
    && tar xzf openssl-${RESTY_OPENSSL_VERSION}.tar.gz \
    && cd openssl-${RESTY_OPENSSL_VERSION} \
    && if [ $(echo ${RESTY_OPENSSL_VERSION} | cut -c 1-2) = "3." ] ; then \
        echo 'patching OpenSSL 3.x for OpenResty' \
        && curl -fSL --retry 3 --retry-delay 2 --retry-all-errors --connect-timeout 30 "https://raw.githubusercontent.com/openresty/openresty/master/patches/openssl-${RESTY_OPENSSL_PATCH_VERSION}-sess_set_get_cb_yield.patch" -o /tmp/openssl.patch \
        && test -s /tmp/openssl.patch \
        && patch -p1 < /tmp/openssl.patch ; \
    fi \
    && ./config \
      no-threads shared zlib -g \
      enable-ssl3 enable-ssl3-method \
      --prefix=/usr/local/openresty/openssl \
      --libdir=lib \
      -Wl,-rpath,/usr/local/openresty/openssl/lib \
    && make -j${RESTY_J} \
    && make -j${RESTY_J} install_sw \
    && cd /tmp \
    && curl -fSL --retry 3 --retry-delay 2 --retry-all-errors --connect-timeout 30 "https://github.com/PCRE2Project/pcre2/releases/download/pcre2-${RESTY_PCRE_VERSION}/pcre2-${RESTY_PCRE_VERSION}.tar.gz" -o pcre2-${RESTY_PCRE_VERSION}.tar.gz \
    && echo "${RESTY_PCRE_SHA256}  pcre2-${RESTY_PCRE_VERSION}.tar.gz" | shasum -a 256 --check \
    && tar xzf pcre2-${RESTY_PCRE_VERSION}.tar.gz \
    && cd /tmp/pcre2-${RESTY_PCRE_VERSION} \
    && CFLAGS="-g -O3" ./configure \
        --prefix=/usr/local/openresty/pcre2 \
        --libdir=/usr/local/openresty/pcre2/lib \
        --enable-jit \
        --enable-pcre2grep-jit \
        --disable-bsr-anycrlf \
        --disable-coverage \
        --disable-ebcdic \
        --disable-fuzz-support \
        --disable-jit-sealloc \
        --disable-never-backslash-C \
        --enable-newline-is-lf \
        --enable-pcre2-8 \
        --enable-pcre2grep-callout \
        --enable-pcre2grep-callout-fork \
        --disable-pcre2grep-libbz2 \
        --disable-pcre2grep-libz \
        --disable-pcre2test-libedit \
        --enable-percent-zt \
        --disable-rebuild-chartables \
        --enable-shared \
        --disable-static \
        --disable-silent-rules \
        --enable-unicode \
        --disable-valgrind \
    && CFLAGS="-g -O3" make -j${RESTY_J} \
    && CFLAGS="-g -O3" make -j${RESTY_J} install \
    && cd /tmp \
    && curl -fSL --retry 3 --retry-delay 2 --retry-all-errors --connect-timeout 30 "${ARTIFACT_URL}" -o openresty-${UPSTREAM_VERSION}.tar.gz \
    && tar xzf openresty-${UPSTREAM_VERSION}.tar.gz

# STEP 2 - Configure OpenResty
RUN if [ "$ENABLE_HTTP_PROXY_CONNECT" == "true" ]; then \
    cd /tmp \
    && curl -fSL --retry 3 --retry-delay 2 --retry-all-errors --connect-timeout 30 https://github.com/chobits/ngx_http_proxy_connect_module/archive/v${NGX_PROXY_CONNECT_VERSION}.tar.gz -o ngx_http_proxy_connect_module.tar.gz \
    && export RESTY_CONFIG_OPTIONS="--add-module=/tmp/ngx_http_proxy_connect_module-${NGX_PROXY_CONNECT_VERSION} ${RESTY_CONFIG_OPTIONS}" \
    && tar zxf ngx_http_proxy_connect_module.tar.gz; fi \
    && cd /tmp/openresty-${UPSTREAM_VERSION} \
    && eval ./configure ${_RESTY_CONFIG_DEPS} ${RESTY_CONFIG_OPTIONS} ${RESTY_CONFIG_OPTIONS_MORE} ${RESTY_LUAJIT_OPTIONS} \
    && if [ "$ENABLE_HTTP_PROXY_CONNECT" == "true" ]; then \
    cd build/nginx-* \
    && patch -p 1 < /tmp/ngx_http_proxy_connect_module-${NGX_PROXY_CONNECT_VERSION}/patch/proxy_connect_rewrite_1018.patch ; \
    fi

# STEP 3 - Build OpenResty and luarocks (installs into /usr/local)
RUN cd /tmp/openresty-${UPSTREAM_VERSION} \
    && make -j${RESTY_J} \
    && make -j${RESTY_J} install \
    && cd /tmp \
    && curl -fSL --retry 3 --retry-delay 2 --retry-all-errors --connect-timeout 30 https://luarocks.org/releases/luarocks-${LUAROCKS_VERSION}.tar.gz -o luarocks-${LUAROCKS_VERSION}.tar.gz \
    && tar zxf luarocks-${LUAROCKS_VERSION}.tar.gz \
    && cd /tmp/luarocks-${LUAROCKS_VERSION} \
    && export PATH=$PATH:/usr/local/openresty/luajit/bin:/usr/local/openresty/nginx/sbin:/usr/local/openresty/bin \
    && ./configure \
    && make -j${RESTY_J} \
    && make -j${RESTY_J} install

# =====================================================================
# Final stage — runtime-only image
# =====================================================================
FROM ${REMOTE_CR}/library/alpine:${RESTY_IMAGE_TAG}

# Re-declare the ARGs referenced by runtime metadata/labels and runtime deps.
# ARGs do not cross build stages, so the provenance LABELs below need their
# default values restated here (CI does not pass these — they are Dockerfile
# defaults) to keep the published labels identical to the single-stage image.
ARG RESTY_IMAGE_TAG
ARG UPSTREAM_VERSION
ARG RESTY_OPENSSL_VERSION
ARG RESTY_PCRE_VERSION
ARG RESTY_PCRE_SHA256
ARG RESTY_J
ARG RESTY_CONFIG_OPTIONS="\
    --with-compat \
    --with-file-aio \
    --with-http_addition_module \
    --with-http_auth_request_module \
    --with-http_dav_module \
    --with-http_flv_module \
    --with-http_geoip_module=dynamic \
    --with-http_gunzip_module \
    --with-http_gzip_static_module \
    --with-http_image_filter_module=dynamic \
    --with-http_mp4_module \
    --with-http_random_index_module \
    --with-http_realip_module \
    --with-http_secure_link_module \
    --with-http_slice_module \
    --with-http_ssl_module \
    --with-http_stub_status_module \
    --with-http_sub_module \
    --with-http_v2_module \
    --with-http_xslt_module=dynamic \
    --with-ipv6 \
    --with-mail \
    --with-mail_ssl_module \
    --with-md5-asm \
    --with-pcre-jit \
    --with-sha1-asm \
    --with-stream \
    --with-stream_ssl_module \
    --with-threads \
    "
ARG RESTY_CONFIG_OPTIONS_MORE="-j${RESTY_J}"
ARG RESTY_ADD_PACKAGE_BUILDDEPS=""
ARG RESTY_ADD_PACKAGE_RUNDEPS=""
ARG LUAROCKS_VERSION
ARG _RESTY_CONFIG_DEPS="--with-pcre \
    --with-cc-opt='-DNGX_LUA_ABORT_AT_PANIC -I/usr/local/openresty/pcre2/include -I/usr/local/openresty/openssl/include' \
    --with-ld-opt='-L/usr/local/openresty/pcre2/lib -L/usr/local/openresty/openssl/lib -Wl,-rpath,/usr/local/openresty/pcre2/lib:/usr/local/openresty/openssl/lib' \
    "

# Runtime dependencies. gd/geoip/libgcc/libxslt/zlib back the dynamic modules and
# the linked binaries; perl is required by the bundled `resty` CLI (a Perl script)
# — without it `resty` errors with "can't execute 'perl'". The HEALTHCHECK below
# uses busybox `wget` (already in the base), so no curl is needed at runtime.
RUN apk add --no-cache \
        gd \
        geoip \
        libgcc \
        libxslt \
        perl \
        zlib \
        ${RESTY_ADD_PACKAGE_RUNDEPS}

# Copy the compiled OpenResty + LuaRocks tree. On a fresh Alpine base /usr/local
# is empty, so this captures the entire build output (OpenResty under
# /usr/local/openresty AND LuaRocks under /usr/local/{bin,lib,share,etc}) and
# nothing else.
COPY --from=builder /usr/local /usr/local

# Recreate runtime dirs and log symlinks (these live outside /usr/local)
RUN mkdir -p /var/run/openresty \
    && ln -sf /dev/stdout /usr/local/openresty/nginx/logs/access.log \
    && ln -sf /dev/stderr /usr/local/openresty/nginx/logs/error.log

LABEL resty_image_base="alpine"
LABEL resty_image_tag="${RESTY_IMAGE_TAG}"
LABEL resty_version="${UPSTREAM_VERSION}"
LABEL resty_openssl_version="${RESTY_OPENSSL_VERSION}"
LABEL resty_pcre_version="${RESTY_PCRE_VERSION}"
LABEL resty_pcre_sha256="${RESTY_PCRE_SHA256}"
LABEL resty_config_options="${RESTY_CONFIG_OPTIONS}"
LABEL resty_config_options_more="${RESTY_CONFIG_OPTIONS_MORE}"
LABEL resty_config_deps="${_RESTY_CONFIG_DEPS}"
LABEL resty_add_package_builddeps="${RESTY_ADD_PACKAGE_BUILDDEPS}"
LABEL resty_add_package_rundeps="${RESTY_ADD_PACKAGE_RUNDEPS}"
LABEL luarocks_version="${LUAROCKS_VERSION}"

# Add additional binaries into PATH for convenience
ENV PATH=$PATH:/usr/local/openresty/luajit/bin:/usr/local/openresty/nginx/sbin:/usr/local/openresty/bin

# Run fully as a non-root user (nginx, uid 101) — master and workers alike.
# Because a non-root master cannot bind a privileged port, the stock config's
# default server is moved from :80 to :8080 (matching the upstream
# nginx-unprivileged image); no capability or sysctl is needed, so the image
# stays compatible with `cap_drop: ALL` and `no-new-privileges`. Operators who
# mount their own config must likewise listen on a port >= 1024.
RUN addgroup -g 101 -S nginx \
    && adduser -S -D -H -u 101 -h /var/cache/nginx -s /sbin/nologin -G nginx -g nginx nginx \
    && mkdir -p /var/cache/nginx /var/log/nginx \
    # nginx creates its scratch dirs under the prefix at startup; a non-root
    # master can't mkdir them in the root-owned prefix, so pre-create + chown.
    && mkdir -p /usr/local/openresty/nginx/client_body_temp \
               /usr/local/openresty/nginx/proxy_temp \
               /usr/local/openresty/nginx/fastcgi_temp \
               /usr/local/openresty/nginx/uwsgi_temp \
               /usr/local/openresty/nginx/scgi_temp \
    # conf.d is the documented drop-in dir for extra server blocks; create it so
    # the stock config's include (added below) has somewhere to look.
    && mkdir -p /usr/local/openresty/nginx/conf/conf.d \
    && chown -R nginx:nginx /var/cache/nginx /var/log/nginx /var/run/openresty \
    && chown -R nginx:nginx /usr/local/openresty/nginx/logs \
                            /usr/local/openresty/nginx/client_body_temp \
                            /usr/local/openresty/nginx/proxy_temp \
                            /usr/local/openresty/nginx/fastcgi_temp \
                            /usr/local/openresty/nginx/uwsgi_temp \
                            /usr/local/openresty/nginx/scgi_temp \
    # Move the stock default server off the privileged port so the bare image
    # serves as non-root out of the box, and point the pid at /var/run/openresty
    # instead of the prefix's logs/nginx.pid — /var/run/openresty is a natural
    # tmpfs mount point, so a read-only-rootfs deployment only has to tmpfs that
    # one dir (and the cache/temp dirs) for the pid to land somewhere writable.
    && sed -i \
        -e 's/listen[[:space:]]\{1,\}80;/listen       8080;/' \
        -e 's|^#\{0,1\}pid[[:space:]].*|pid /var/run/openresty/nginx.pid;|' \
        -e '/^http {/a\    include conf.d/*.conf;' \
        /usr/local/openresty/nginx/conf/nginx.conf \
    # Fail the build loudly if an upstream nginx.conf format change ever makes a
    # rewrite a no-op — otherwise the image would silently ship a non-root
    # server still trying to bind :80, or a pid in an unwritable path. The
    # negative assertion also catches any OTHER active privileged listener the
    # rewrite didn't cover (e.g. `listen [::]:80;`, `listen 443 ssl;`).
    && grep -qE '^[[:space:]]+listen[[:space:]]+8080;' /usr/local/openresty/nginx/conf/nginx.conf \
    && grep -qx 'pid /var/run/openresty/nginx.pid;' /usr/local/openresty/nginx/conf/nginx.conf \
    && grep -qF 'include conf.d/*.conf;' /usr/local/openresty/nginx/conf/nginx.conf \
    && ! grep -qE '^[[:space:]]*listen[[:space:]]+(\[::\]:)?(80|443)([[:space:];]|$)' \
        /usr/local/openresty/nginx/conf/nginx.conf

# Add healthcheck to verify OpenResty is responding. Uses busybox wget (present
# in the alpine base; curl is not installed at runtime) against `/` on the
# non-privileged :8080 the non-root default server now listens on, which the
# stock OpenResty config serves with 200 — `/nginx_status` is only available when
# the user adds a stub_status location (see README), so it can't be the default
# probe target.
HEALTHCHECK --interval=30s --timeout=10s --start-period=30s --retries=3 \
    # 127.0.0.1, not localhost: nginx listens on IPv4 here, while a runner's
    # /etc/hosts also maps localhost to ::1. Resolved that way the probe is
    # refused and the container never reports healthy — #988's readiness
    # timeout, which carried no cause until the harness printed the health record.
    CMD wget -q -O /dev/null http://127.0.0.1:8080/ || exit 1

LABEL org.opencontainers.image.title="OpenResty" \
      org.opencontainers.image.description="OpenResty (Nginx + Lua) with LuaRocks and custom modules" \
      org.opencontainers.image.source="https://github.com/oorabona/docker-containers" \
      org.opencontainers.image.vendor="oorabona" \
      org.opencontainers.image.licenses="MIT"

# 8080 = HTTP, 8443 = the conventional non-root HTTPS port (a non-root master
# can't bind 443 any more than 80). No cert is baked in, so TLS is opt-in:
# mount a cert and add a `listen 8443 ssl;` server to your config.
EXPOSE 8080 8443

# Drop to the unprivileged nginx user for the whole runtime (master included).
USER nginx

CMD ["/usr/local/openresty/bin/openresty", "-g", "daemon off;"]

# Use SIGQUIT instead of default SIGTERM to cleanly drain requests
# See https://github.com/openresty/docker-openresty/blob/master/README.md#tips--pitfalls
STOPSIGNAL SIGQUIT

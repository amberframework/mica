# Image for the H3-2 interop run under netem: Mica's QUIC interop server and
# two outside clients (curl with ngtcp2, a quic-go client) on one container's
# loopback, with packet loss from tc netem. Built for linux/arm64 (the Colima
# VM on m4-mini-01). Every input is pinned to an exact version and checked by
# hash:
#   base image        by @sha256 digest
#   Debian packages   exact versions from a fixed snapshot.debian.org date;
#                     apt checks each .deb against the signed Release files
#   Crystal, Go       release tarballs by sha256
#   nghttp3, ngtcp2,  release tarballs by sha256 (the same versions the H3-1
#   curl              macOS run used through Homebrew)
FROM debian:trixie@sha256:3cda3ca472ce45507a5109c6a3907093e24d9ae67d55954c9a07a45665dafba2

ARG DEBIAN_SNAPSHOT=20261205T000000Z
RUN test "$(dpkg --print-architecture)" = arm64 || { echo "this image pins arm64 toolchains only"; exit 1; } \
 && rm -f /etc/apt/sources.list.d/* \
 && printf '%s\n' \
    "deb [check-valid-until=no] http://snapshot.debian.org/archive/debian/${DEBIAN_SNAPSHOT} trixie main" \
    "deb [check-valid-until=no] http://snapshot.debian.org/archive/debian/${DEBIAN_SNAPSHOT} trixie-updates main" \
    "deb [check-valid-until=no] http://snapshot.debian.org/archive/debian-security/${DEBIAN_SNAPSHOT} trixie-security main" \
    > /etc/apt/sources.list \
 && apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    gcc=4:14.2.0-1 \
    g++=4:14.2.0-1 \
    make=4.4.1-2 \
    pkgconf=1.8.1-4 \
    openssl=3.5.10-1~deb13u1 \
    libssl-dev=3.5.10-1~deb13u1 \
    libpcre2-dev=10.46-1~deb13u3 \
    libevent-dev=2.1.13-stable-1~deb13u1 \
    zlib1g-dev=1:1.3.dfsg+really1.3.1-1+deb13u1 \
    libyaml-dev=0.2.5-2 \
    libgmp-dev=2:6.3.0+dfsg-3 \
    git=1:2.47.3-0+deb13u1 \
    ca-certificates=20250419+deb13u1 \
    wget=1.25.0-2 \
    xz-utils=5.8.1-1+deb13u2 \
    iproute2=6.15.0-1 \
 && rm -rf /var/lib/apt/lists/*

# Crystal: the official linux-aarch64 bundled release (compiler, shards, libgc).
ARG CRYSTAL_VERSION=1.21.0
ARG CRYSTAL_TARBALL=crystal-1.21.0-1-linux-aarch64-bundled.tar.gz
ARG CRYSTAL_SHA256=87e042842baad7a03014dba819fe74bd81ba221d2a84200984433bcfb691d133
RUN cd /tmp \
 && wget -q "https://github.com/crystal-lang/crystal/releases/download/${CRYSTAL_VERSION}/${CRYSTAL_TARBALL}" \
 && echo "${CRYSTAL_SHA256}  ${CRYSTAL_TARBALL}" | sha256sum -c - \
 && mkdir -p /opt/crystal && tar -xzf "${CRYSTAL_TARBALL}" -C /opt/crystal --strip-components=2 \
 && rm "${CRYSTAL_TARBALL}" \
 && /opt/crystal/bin/crystal --version

# Go: the go.dev/dl release tarball.
ARG GO_TARBALL=go1.27.4.linux-arm64.tar.gz
ARG GO_SHA256=3392582988a273a87ab5043ee1b2c9c17a2c3c00580bf9326c47a2e0aaaeac92
RUN cd /tmp \
 && wget -q "https://go.dev/dl/${GO_TARBALL}" \
 && echo "${GO_SHA256}  ${GO_TARBALL}" | sha256sum -c - \
 && tar -xzf "${GO_TARBALL}" -C /opt \
 && rm "${GO_TARBALL}" \
 && /opt/go/bin/go version

# curl with HTTP/3: nghttp3 and ngtcp2 (crypto through OpenSSL 3.5's QUIC API,
# libngtcp2_crypto_ossl), then curl, all into /opt/h3.
ARG NGHTTP3_VERSION=1.19.0
ARG NGHTTP3_SHA256=228e17f5cc3d4de7bfced9912bd09de30e7f45741cc47503cf88d3fa9209e155
ARG NGTCP2_VERSION=1.26.0
ARG NGTCP2_SHA256=7804aa0fa1c39942ba322a90805824c37231f7675b08d0c3cc4332858a7b085e
ARG CURL_VERSION=8.23.0
ARG CURL_TAG=curl-8_23_0
ARG CURL_SHA256=8dadd7d2536a314f982ad05a651b713f426bf7d02cc2c76cffb9796f2218e6c5
RUN mkdir -p /tmp/h3src && cd /tmp/h3src \
 && wget -q "https://github.com/ngtcp2/nghttp3/releases/download/v${NGHTTP3_VERSION}/nghttp3-${NGHTTP3_VERSION}.tar.xz" \
 && wget -q "https://github.com/ngtcp2/ngtcp2/releases/download/v${NGTCP2_VERSION}/ngtcp2-${NGTCP2_VERSION}.tar.xz" \
 && wget -q "https://github.com/curl/curl/releases/download/${CURL_TAG}/curl-${CURL_VERSION}.tar.xz" \
 && printf '%s\n' \
    "${NGHTTP3_SHA256}  nghttp3-${NGHTTP3_VERSION}.tar.xz" \
    "${NGTCP2_SHA256}  ngtcp2-${NGTCP2_VERSION}.tar.xz" \
    "${CURL_SHA256}  curl-${CURL_VERSION}.tar.xz" | sha256sum -c - \
 && for archive in *.tar.xz; do tar -xJf "$archive"; done \
 && export PKG_CONFIG_PATH=/opt/h3/lib/pkgconfig LDFLAGS="-Wl,-rpath,/opt/h3/lib" \
 && (cd "nghttp3-${NGHTTP3_VERSION}" && ./configure --prefix=/opt/h3 --enable-lib-only && make -j2 && make install) \
 && (cd "ngtcp2-${NGTCP2_VERSION}" && ./configure --prefix=/opt/h3 --enable-lib-only --with-openssl && make -j2 && make install) \
 && (cd "curl-${CURL_VERSION}" && ./configure --prefix=/opt/h3 --with-openssl --with-ngtcp2=/opt/h3 --with-nghttp3=/opt/h3 \
       --without-libpsl --disable-ldap --disable-docs --disable-manual && make -j2 && make install) \
 && cd / && rm -rf /tmp/h3src \
 && /opt/h3/bin/curl -V \
 && /opt/h3/bin/curl -V | grep -q 'ngtcp2/' && /opt/h3/bin/curl -V | grep -q 'HTTP3'

ENV PATH=/opt/h3/bin:/opt/go/bin:/opt/crystal/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    GOTOOLCHAIN=local \
    GOFLAGS=-mod=readonly
WORKDIR /work

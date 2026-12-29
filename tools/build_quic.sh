#!/bin/sh
# tools/build_quic.sh [DIR]: build the HTTP/3 libraries (nghttp3, ngtcp2
# with its GnuTLS backend) as static libraries into DIR (default
# build/quic). Needs a C/C++ compiler, make, pkg-config and GnuTLS's
# development files (apt install libgnutls28-dev). Tarballs are taken from
# vendor/ when present, else downloaded, and checked against pinned sha256.
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
B="${1:-$ROOT/build/quic}"
case "$B" in /*) ;; *) B="$(pwd)/$B" ;; esac
NGHTTP3=1.19.0
NGHTTP3_SHA=228e17f5cc3d4de7bfced9912bd09de30e7f45741cc47503cf88d3fa9209e155
NGTCP2=1.26.0
NGTCP2_SHA=7804aa0fa1c39942ba322a90805824c37231f7675b08d0c3cc4332858a7b085e
JOBS=$(nproc 2>/dev/null || echo 2)
unset MAKEFLAGS MFLAGS MAKELEVEL   # the makes below are given -j themselves
mkdir -p "$B/src" "$ROOT/vendor"
fetch() {   # name version sha url
    f="$ROOT/vendor/$1-$2.tar.xz"
    [ -f "$f" ] || curl -fL --retry 3 -o "$f" "$4"
    got=$(sha256sum "$f" | cut -d' ' -f1)
    [ "$got" = "$3" ] || { echo "checksum mismatch for $f: $got" >&2; exit 1; }
    rm -rf "$B/src/$1-$2"
    tar -C "$B/src" -xJf "$f"
}
fetch nghttp3 $NGHTTP3 $NGHTTP3_SHA https://github.com/ngtcp2/nghttp3/releases/download/v$NGHTTP3/nghttp3-$NGHTTP3.tar.xz
fetch ngtcp2 $NGTCP2 $NGTCP2_SHA https://github.com/ngtcp2/ngtcp2/releases/download/v$NGTCP2/ngtcp2-$NGTCP2.tar.xz
(cd "$B/src/nghttp3-$NGHTTP3" && ./configure --prefix="$B" --enable-lib-only --enable-static --disable-shared --with-pic >/dev/null && make -j"$JOBS" >/dev/null && make install >/dev/null)
(cd "$B/src/ngtcp2-$NGTCP2" && PKG_CONFIG_PATH="$B/lib/pkgconfig" ./configure --prefix="$B" --enable-lib-only --enable-static --disable-shared --with-pic --with-gnutls --without-openssl >/dev/null && make -j"$JOBS" >/dev/null && make install >/dev/null)
[ -f "$B/lib/libngtcp2_crypto_gnutls.a" ] || { echo "ngtcp2 was built without its GnuTLS backend (is libgnutls28-dev installed?)" >&2; exit 1; }
echo "HTTP/3 libraries in $B"

#!/bin/bash
# Downloads the pinned sources of qpdf, zlib, libjpeg-turbo and OpenSSL and checks them, into the folder
# where qpdf/build-qpdf-static.sh keeps its downloads and under its names: it downloads nothing that is
# there.
#
# Usage: get-qpdf-sources.sh
#   Run as root, after install-appletbuilder.sh copied QuickPDFApp to the user "builder".
# Environment: QPDF_VERSION, ZLIB_VERSION, JPEG_VERSION, OPENSSL_VERSION, and each one's _SHA256.

sources=/home/builder/QuickPDFApp/qpdf/sources
github=https://github.com
/bin/mkdir -p "$sources" || exit 1

get_source() { # <file name> <SHA-256> <URL>
    /usr/bin/curl --fail --location --proto '=https' --tlsv1.2 --silent --show-error --output "$sources/$1" "$3" || return 1
    local sum="$(/usr/bin/sha256sum "$sources/$1" | /usr/bin/cut -d ' ' -f 1)"
    if [ "$sum" != "$2" ]; then
        echo "::error::$1 has SHA-256 $sum, not the pinned $2"
        return 1
    fi
}

get_source "qpdf-$QPDF_VERSION.tar.gz" "$QPDF_SHA256" "$github/qpdf/qpdf/releases/download/v$QPDF_VERSION/qpdf-$QPDF_VERSION.tar.gz" || exit 1
get_source "zlib-$ZLIB_VERSION.tar.gz" "$ZLIB_SHA256" "$github/madler/zlib/releases/download/v$ZLIB_VERSION/zlib-$ZLIB_VERSION.tar.gz" || exit 1
get_source "libjpeg-turbo-$JPEG_VERSION.tar.gz" "$JPEG_SHA256" "$github/libjpeg-turbo/libjpeg-turbo/archive/refs/tags/$JPEG_VERSION.tar.gz" || exit 1
get_source "openssl-$OPENSSL_VERSION.tar.gz" "$OPENSSL_SHA256" "$github/openssl/openssl/releases/download/openssl-$OPENSSL_VERSION/openssl-$OPENSSL_VERSION.tar.gz" || exit 1
/bin/chown -R builder: "$sources" || exit 1

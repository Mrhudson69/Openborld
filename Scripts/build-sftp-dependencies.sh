#!/bin/bash
# Build static libraries for the app bundle using the app's deployment target.
set -euo pipefail

cd "$(dirname "$0")/.."
export MACOSX_DEPLOYMENT_TARGET=14.0
OPENSSL_VERSION=3.5.10
LIBSSH2_VERSION=1.11.1
ARCH="$(uname -m)"
PREFIX="$PWD/build/sftp-$ARCH-$MACOSX_DEPLOYMENT_TARGET-$LIBSSH2_VERSION-$OPENSSL_VERSION"

if [ ! -f "$PREFIX/.built" ]; then
  case "$ARCH" in
    arm64) OPENSSL_TARGET=darwin64-arm64-cc ;;
    x86_64) OPENSSL_TARGET=darwin64-x86_64-cc ;;
    *) echo "Unsupported macOS architecture $ARCH" >&2; exit 1 ;;
  esac

  WORK="$(mktemp -d)"
  trap 'rm -rf "$WORK"' EXIT
  cd "$WORK"
  JOBS="$(sysctl -n hw.logicalcpu)"
  export CC="$(xcrun --find clang)"
  export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"

  download() {
    local url="$1" sha256="$2" archive="${1##*/}"
    curl --fail --silent --show-error --location --retry 2 "$url" -o "$archive"
    printf '%s  %s\n' "$sha256" "$archive" | shasum -a 256 -c -
    tar -xzf "$archive"
  }

  {
    echo "▸ Building libssh2 and OpenSSL for macOS $MACOSX_DEPLOYMENT_TARGET ($ARCH)…"
    download "https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_VERSION/openssl-$OPENSSL_VERSION.tar.gz" \
      809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
    download "https://www.libssh2.org/download/libssh2-$LIBSSH2_VERSION.tar.gz" \
      d9ec76cbe34db98eec3539fe2c899d26b0c837cb3eb466a56b0f109cabf658f7

    (
      cd "openssl-$OPENSSL_VERSION"
      ./Configure "$OPENSSL_TARGET" --prefix="$PREFIX" --libdir=lib no-shared no-module no-tests
      make -s -j "$JOBS" install_dev
    )
    (
      cd "libssh2-$LIBSSH2_VERSION"
      PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig" ./configure --prefix="$PREFIX" \
        --disable-shared --with-crypto=openssl --with-libssl-prefix="$PREFIX" --without-libz
      make -s -C src -j "$JOBS"
      make -s -C src install
      make -s install-includeHEADERS install-pkgconfigDATA
    )
    mkdir -p "$PREFIX/licenses"
    cp "openssl-$OPENSSL_VERSION/LICENSE.txt" "$PREFIX/licenses/OpenSSL.txt"
    cp "libssh2-$LIBSSH2_VERSION/COPYING" "$PREFIX/licenses/libssh2.txt"
    touch "$PREFIX/.built"
  } >&2
fi

printf '%s\n' "$PREFIX"

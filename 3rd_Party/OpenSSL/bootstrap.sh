#!/bin/sh
set -o pipefail
set -o xtrace
set -e

CUR_DIR=$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )
TMP_DIR=${CUR_DIR}/openssl.tmp

mkdir ${TMP_DIR}
cd ${TMP_DIR}

VER="3.6.5"
TARBALL="openssl-${VER}.tar.gz"
SHA256="a2157c2830efdec3788939b00c9b0638306d3f0bbb76dc4832ee503bb397df98"

curl -fsSL -o "${TARBALL}" "https://github.com/openssl/openssl/releases/download/openssl-${VER}/${TARBALL}"
echo "${SHA256}  ${TARBALL}" | shasum -a 256 -c -
gunzip -c "${TARBALL}" | tar xopf -

# NB! No -fvisibility=hidden neither -flto passed, since OpenSSL3 is quite a snowflake...
CFLAGS="-mmacosx-version-min=14.0 -Os -ffile-prefix-map=${TMP_DIR}=/nc-build -isysroot $(xcrun --sdk macosx --show-sdk-path)"

cd "openssl-${VER}"
arch -arch arm64 ./config \
  --with-zlib-include="${CUR_DIR}/../z/include" \
  --with-zlib-lib="${CUR_DIR}/../z/lib" \
  --with-zstd-include="${CUR_DIR}/../zstd/include" \
  --with-zstd-lib="${CUR_DIR}/../zstd/lib" \
  --prefix=/nc-build/openssl \
  --openssldir=/etc/ssl \
  no-shared \
  zlib \
  enable-zstd \
  CFLAGS="${CFLAGS}"
NCPU=$(sysctl -n hw.ncpu)
make -j"${NCPU}"
make test HARNESS_JOBS="${NCPU}"
make install_sw DESTDIR="${TMP_DIR}/staged"

cd ..
cd ..
rm -rf ./include/
rm -rf ./lib/
mkdir include
mkdir lib

cp "${TMP_DIR}/staged/nc-build/openssl/lib/"*.a ./lib/
cp -R "${TMP_DIR}/staged/nc-build/openssl/include/"* ./include/

# Verify deployment target is macOS 14.0, legacy ciphers disabled, and arm64 ASM enabled.
test "$(otool -l ./lib/libcrypto.a | grep -c 'minos 14.0')" -ge 1
test "$(otool -l ./lib/libssl.a | grep -c 'minos 14.0')" -ge 1
test "$(nm -gU ./lib/libcrypto.a | grep -cE '_MD2$|_RC5_32_')" -eq 0
test "$(nm -gU ./lib/libcrypto.a | grep -ciE 'aesv8|armv8')" -ge 1

rm -rf ${TMP_DIR}

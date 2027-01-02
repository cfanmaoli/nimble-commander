#!/bin/sh
set -o pipefail
set -o xtrace
set -e

CUR_DIR=$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )
TMP_DIR=${CUR_DIR}/zlib-ng.tmp

rm -rf "${TMP_DIR}"
mkdir "${TMP_DIR}"
cd "${TMP_DIR}"

VER=2.3.3
COMMIT=12731092979c6d07f42da27da673a9f6c7b13586
git clone -b "${VER}" --single-branch --depth=1 https://github.com/zlib-ng/zlib-ng.git

cd zlib-ng
ACTUAL_COMMIT=$(git rev-parse HEAD)
if [ "${ACTUAL_COMMIT}" != "${COMMIT}" ]; then
  echo "Unexpected zlib-ng commit ${ACTUAL_COMMIT} (expected ${COMMIT})" >&2
  exit 1
fi

mkdir build && cd build
# Omit CMAKE_OSX_ARCHITECTURES so zlib-ng's detect-arch.cmake detects "aarch64" (not "arm64") and
# enables ARM64 NEON (adler32, chunkset, compare256, slide_hash) alongside ARMv8 CRC32.
cmake \
  -D CMAKE_BUILD_TYPE=Release \
  -D CMAKE_INSTALL_PREFIX=/usr/local \
  -D CMAKE_OSX_DEPLOYMENT_TARGET="14.0" \
  -D ZLIB_COMPAT=ON \
  -D BUILD_SHARED_LIBS=OFF \
  -D BUILD_TESTING=OFF \
  -D WITH_GTEST=OFF \
  -D WITH_BENCHMARKS=OFF \
  -D CMAKE_C_FLAGS="-arch arm64 -O3 -fvisibility=hidden -flto -ffile-prefix-map=${TMP_DIR}=/nc-build" \
  ..
make -j
make DESTDIR="${TMP_DIR}/installed" install

cd "${CUR_DIR}"
rm -rf ./include ./lib
mkdir -p ./include ./lib

cp "${TMP_DIR}/installed/usr/local/lib/libz.a" ./lib/libz.a
cp "${TMP_DIR}/installed/usr/local/include/zlib.h" ./include/zlib.h
cp "${TMP_DIR}/installed/usr/local/include/zconf.h" ./include/zconf.h
cp "${TMP_DIR}/installed/usr/local/include/zlib_name_mangling.h" ./include/zlib_name_mangling.h

rm -rf "${TMP_DIR}"
"${CUR_DIR}/../../Scripts/scrub_build_paths.py"

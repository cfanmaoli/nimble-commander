#!/bin/sh
set -o pipefail
set -o xtrace
set -e

CUR_DIR=$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )
TMP_DIR=${CUR_DIR}/libdeflate.tmp

rm -rf "${TMP_DIR}"
mkdir "${TMP_DIR}"
cd "${TMP_DIR}"

VER=v1.27
COMMIT=d168ceba9e89e6db03f463dfb0b05e1cf5dd2cf3
git clone -b "${VER}" --single-branch --depth=1 https://github.com/ebiggers/libdeflate.git

cd libdeflate
ACTUAL_COMMIT=$(git rev-parse HEAD)
if [ "${ACTUAL_COMMIT}" != "${COMMIT}" ]; then
  echo "Unexpected libdeflate commit ${ACTUAL_COMMIT} (expected ${COMMIT})" >&2
  exit 1
fi

# Keep static library symbols hidden to match the rest of 3rd_Party/*.
sed -i '' 's/__attribute__((visibility("default")))//' lib/lib_common.h

mkdir build && cd build
cmake \
  -D CMAKE_BUILD_TYPE=Release \
  -D CMAKE_INSTALL_PREFIX=/usr/local \
  -D CMAKE_OSX_ARCHITECTURES="arm64" \
  -D CMAKE_OSX_DEPLOYMENT_TARGET="14.0" \
  -D LIBDEFLATE_BUILD_SHARED_LIB=OFF \
  -D LIBDEFLATE_BUILD_GZIP=OFF \
  -D LIBDEFLATE_BUILD_TESTS=OFF \
  -D CMAKE_C_FLAGS="-O3 -fvisibility=hidden -flto -ffile-prefix-map=${TMP_DIR}=/nc-build" \
  ..
make -j
make DESTDIR="${TMP_DIR}/installed" install

cd "${CUR_DIR}"
rm -rf ./include ./lib
mkdir -p ./include ./lib

cp "${TMP_DIR}/installed/usr/local/include/libdeflate.h" ./include/libdeflate.h
cp "${TMP_DIR}/installed/usr/local/lib/libdeflate.a" ./lib/libdeflate.a

rm -rf "${TMP_DIR}"
"${CUR_DIR}/../../Scripts/scrub_build_paths.py"

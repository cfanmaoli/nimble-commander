#!/bin/sh
set -o pipefail
set -o xtrace
set -e

CUR_DIR=$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )
TMP_DIR=${CUR_DIR}/libz.tmp

mkdir ${TMP_DIR}
cd ${TMP_DIR} 

VER=1.4

curl -fsSL -o "zlib-${VER}.tar.gz" "https://zlib.net/zlib-${VER}.tar.gz"
echo "02dd159783677a749c04adbdd02b55b8a2bcc7e054f51b76b549199a916ad584  zlib-${VER}.tar.gz" | shasum -a 256 -c -
gunzip -c "zlib-${VER}.tar.gz" | tar xopf -

cd "zlib-${VER}"
mkdir build && cd build
cmake \
  -D CMAKE_BUILD_TYPE=Release \
  -D CMAKE_OSX_ARCHITECTURES="arm64" \
  -D CMAKE_C_FLAGS="-Os -fvisibility=hidden -flto -ffile-prefix-map=${TMP_DIR}=/nc-build" \
  -D CMAKE_OSX_DEPLOYMENT_TARGET="14.0" \
  ..
make -j zlibstatic

cd ../../..

rm -rf ./include/
rm -rf ./lib/
mkdir include
mkdir lib

cp ${TMP_DIR}/zlib-${VER}/build/libz.a ./lib/
cp ${TMP_DIR}/zlib-${VER}/build/zconf.h ./include/
cp ${TMP_DIR}/zlib-${VER}/zlib.h ./include/

rm -rf ${TMP_DIR} 

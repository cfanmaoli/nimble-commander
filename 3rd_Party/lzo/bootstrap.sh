#!/bin/sh
set -o pipefail
set -o xtrace
set -e

CUR_DIR=$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )
TMP_DIR=${CUR_DIR}/liblzo.tmp

mkdir ${TMP_DIR}
cd ${TMP_DIR} 

curl -fsSL -o lzo-2.10.tar.gz https://www.oberhumer.com/opensource/lzo/download/lzo-2.10.tar.gz
echo "c0f892943208266f9b6543b3ae308fab6284c5c90e627931446fb49b4221a072  lzo-2.10.tar.gz" | shasum -a 256 -c -
gunzip -c lzo-2.10.tar.gz | tar xopf -

cd lzo-2.10

patch -p1 < ../../CMakeLists.txt.patch

mkdir build && cd build
cmake \
  -D CMAKE_BUILD_TYPE=Release \
  -D CMAKE_OSX_ARCHITECTURES="arm64" \
  -D CMAKE_OSX_DEPLOYMENT_TARGET="14.0" \
  -D CMAKE_C_FLAGS="-Os -fvisibility=hidden -flto -ffile-prefix-map=${TMP_DIR}=/nc-build" \
  -D ENABLE_STATIC=ON \
  -D ENABLE_SHARED=OFF \
  ..
make -j

cd ../../..

rm -rf ./include/
rm -rf ./lib/
mkdir include
mkdir lib

cp ${TMP_DIR}/lzo-2.10/build/liblzo2.a ./lib/
cp -r ${TMP_DIR}/lzo-2.10/include/lzo ./include/

rm -rf ${TMP_DIR} 

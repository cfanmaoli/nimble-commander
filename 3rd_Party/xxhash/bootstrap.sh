#!/bin/sh
set -o pipefail
set -o xtrace
set -e

CUR_DIR=$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )
TMP_DIR=${CUR_DIR}/xxhash.tmp

rm -rf "${TMP_DIR}"
mkdir "${TMP_DIR}"
cd "${TMP_DIR}"

git clone -b v0.8.4 --single-branch --depth=1 https://github.com/Cyan4973/xxHash.git
cd xxHash

clang \
  -c \
  -std=c99 \
  -arch arm64 \
  -mmacosx-version-min=14.0 \
  -O3 \
  -flto \
  -fvisibility=hidden \
  -DNDEBUG \
  -ffile-prefix-map="${PWD}=/nc-build" \
  -I. \
  xxhash.c \
  -o xxhash.o

libtool -static -o libxxhash.a xxhash.o

cd "${CUR_DIR}"
rm -rf ./include ./lib
mkdir -p ./include ./lib
cp "${TMP_DIR}/xxHash/xxhash.h" ./include/xxhash.h
cp "${TMP_DIR}/xxHash/libxxhash.a" ./lib/libxxhash.a

rm -rf "${TMP_DIR}"

#!/bin/sh
set -o pipefail
set -o xtrace
set -e

CUR_DIR=$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )
TMP_DIR=${CUR_DIR}/yyjson.tmp

rm -rf "${TMP_DIR}"
mkdir "${TMP_DIR}"
cd "${TMP_DIR}"

git clone -b 0.13.0 --single-branch --depth=1 https://github.com/ibireme/yyjson.git
cd yyjson

clang \
  -c \
  -std=c99 \
  -arch arm64 \
  -mmacosx-version-min=14.0 \
  -Os \
  -flto \
  -fvisibility=hidden \
  -DNDEBUG \
  -ffile-prefix-map="${PWD}=/nc-build" \
  -Isrc \
  src/yyjson.c \
  -o yyjson.o

libtool -static -o libyyjson.a yyjson.o

cd "${CUR_DIR}"
rm -rf ./include ./lib
mkdir -p ./include ./lib
cp "${TMP_DIR}/yyjson/src/yyjson.h" ./include/yyjson.h
cp "${TMP_DIR}/yyjson/libyyjson.a" ./lib/libyyjson.a

rm -rf "${TMP_DIR}"

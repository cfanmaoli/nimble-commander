#!/bin/sh
set -o pipefail
set -o xtrace
set -e

CUR_DIR=$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )
TMP_DIR=${CUR_DIR}/xxhash.tmp

rm -rf "${TMP_DIR}"
mkdir "${TMP_DIR}"
cd "${TMP_DIR}"

VER=v0.8.4
COMMIT=c87183a77d67f7d37e3d2d1b7eaac5e7c695e4f0
git clone -b "${VER}" --single-branch --depth=1 https://github.com/Cyan4973/xxHash.git
cd xxHash
ACTUAL_COMMIT=$(git rev-parse HEAD)
if [ "${ACTUAL_COMMIT}" != "${COMMIT}" ]; then
  echo "Unexpected xxHash commit ${ACTUAL_COMMIT} (expected ${COMMIT})" >&2
  exit 1
fi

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
"${CUR_DIR}/../../Scripts/scrub_build_paths.py"

#!/bin/sh
set -o pipefail
set -o xtrace
set -e

VERSION="1.0.2"
ZIP_NAME="ghostty-vt-${VERSION}.xcframework.zip"
URL="https://release.files.ghostty.org/libghostty-vt/${VERSION}/${ZIP_NAME}"
EXPECTED_SHA256="15477209ce86ad1c944f217e925c84acf796ecc51aba7a935aaa1a7769890bd6"

CUR_DIR=$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )
TMP_DIR=${CUR_DIR}/libghostty-vt.tmp

rm -rf "${TMP_DIR}"
mkdir "${TMP_DIR}"
cd "${TMP_DIR}"

curl -fsSL -o "${ZIP_NAME}" "${URL}"
ACTUAL_SHA256=$(shasum -a 256 "${ZIP_NAME}" | awk '{print $1}')
if [ "${ACTUAL_SHA256}" != "${EXPECTED_SHA256}" ]; then
    echo "SHA256 mismatch: expected ${EXPECTED_SHA256}, got ${ACTUAL_SHA256}" >&2
    exit 1
fi

unzip -q "${ZIP_NAME}"

MACOS_SLICE="${TMP_DIR}/ghostty-vt.xcframework/macos-arm64_x86_64"

cd "${CUR_DIR}"
rm -rf ./include/ ./lib/
mkdir -p ./include ./lib

cp -R "${MACOS_SLICE}/Headers/ghostty" ./include/
lipo -thin arm64 "${MACOS_SLICE}/libghostty-vt.a" -output ./lib/libghostty-vt.a
strip -S ./lib/libghostty-vt.a

# Localize Zig's bundled ___ubsan_* handlers so they never shadow Clang's UBSAN runtime in UBSAN builds.
OBJ_TMP="${TMP_DIR}/objs"
mkdir -p "${OBJ_TMP}"
(
    cd "${OBJ_TMP}"
    ar x "${CUR_DIR}/lib/libghostty-vt.a"
    chmod 644 *.o
    for obj in *.o; do
        if nm -m "${obj}" | grep -q 'private external .*___ubsan_'; then
            ld -r -arch arm64 -unexported_symbol '___ubsan_*' "${obj}" -o "${obj}.localized"
            mv "${obj}.localized" "${obj}"
        fi
    done
    libtool -static -o "${CUR_DIR}/lib/libghostty-vt.a" *.o
)

# Verify deployment target matches macOS 13.0 and no ubsan symbols remain external
otool -l ./lib/libghostty-vt.a | grep -q "minos 13.0"
! nm -m ./lib/libghostty-vt.a | grep -q 'private external .*___ubsan_'

rm -rf "${TMP_DIR}"

exit 0

#!/bin/sh
set -o pipefail
set -o xtrace
set -e

CUR_DIR=$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )
ROOT_DIR=$( cd "${CUR_DIR}/../.." >/dev/null 2>&1 && pwd )
cd "${CUR_DIR}"

export MACOSX_DEPLOYMENT_TARGET=14.0
export RUSTFLAGS="--remap-path-prefix=${HOME}=/build-home --remap-path-prefix=${ROOT_DIR}=."

cargo test --release --locked
cargo build --release --locked

mkdir -p ./lib
cp ./target/release/libnc_ripgrep.a ./lib/libnc_ripgrep.a
strip -S ./lib/libnc_ripgrep.a

# Verify deployment target is macOS 14.0 and expected C ABI symbols are exported.
# Use grep -c instead of grep -q to avoid SIGPIPE under `set -o pipefail`.
test "$(otool -l ./lib/libnc_ripgrep.a | grep -c 'minos 14.0')" -ge 1
test "$(nm -gU ./lib/libnc_ripgrep.a | grep -c '_nc_rg_search_dir')" -ge 1
test "$(nm -gU ./lib/libnc_ripgrep.a | grep -c '_nc_rg_find_in_buffer')" -ge 1
test "$(nm -gU ./lib/libnc_ripgrep.a | grep -c '_nc_rg_find_all_in_buffer')" -ge 1
test "$(nm -gU ./lib/libnc_ripgrep.a | grep -c '_nc_rg_validate_regex')" -ge 1
test "$(nm -gU ./lib/libnc_ripgrep.a | grep -c '_nc_rg_regex_compile_full')" -ge 1
test "$(nm -gU ./lib/libnc_ripgrep.a | grep -c '_nc_rg_regex_compile$')" -ge 1
test "$(nm -gU ./lib/libnc_ripgrep.a | grep -c '_nc_rg_regex_find_all')" -ge 1
test "$(nm -gU ./lib/libnc_ripgrep.a | grep -c '_nc_rg_regex_is_match')" -ge 1
test "$(nm -gU ./lib/libnc_ripgrep.a | grep -c '_nc_rg_regex_free')" -ge 1

ls -lh ./lib/libnc_ripgrep.a

rm -rf ./target

exit 0

#!/usr/bin/env bash
# Usage: ./run_all_unit_tests.sh [Debug|Release|ASAN|UBSAN]
#   EMIT_COMPILE_DB=1              build the whole project and keep compile_commands.json for clang-tidy
#   RUN_LOCAL_INTEGRATION_TESTS=1  also run the integration tests, minus the [docker] cases
#   SAVE_LOG_TO=<path>             copy xcodebuild.log to <path> on exit (success or failure)
#   NC_XCODE_CACHE_PATH=<dir>      optional Xcode compiler cache directory, outside the build directory

set -e
set -o pipefail

if ! [ -x "$(command -v xcpretty)" ] ; then
    echo 'xcpretty is not found, aborting. (https://github.com/xcpretty/xcpretty)'
    exit -1
fi

# https://github.com/xcpretty/xcpretty/issues/48
export LC_CTYPE=en_US.UTF-8

# https://github.com/google/sanitizers/wiki/AddressSanitizerContainerOverflow#false-positives
export ASAN_OPTIONS=detect_container_overflow=0

# Determine the host architecture
HOST_ARCH=$(uname -m)

# Use the same project-relative paths from any starting directory.
SCRIPTS_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )"
cd "${SCRIPTS_DIR}"

# Allocate a directory for the build artifacts
BUILD_DIR="${SCRIPTS_DIR}/run_all_unit_tests.tmp"
mkdir "${BUILD_DIR}"

XCODEPROJ="../Source/NimbleCommander/NimbleCommander.xcodeproj"

LOG_FILE=${BUILD_DIR}/xcodebuild.log

if [ -n "${SAVE_LOG_TO:-}" ]; then
    save_log_on_exit() {
        if [ -f "${LOG_FILE}" ]; then
            mkdir -p "$(dirname "${SAVE_LOG_TO}")"
            cp "${LOG_FILE}" "${SAVE_LOG_TO}" || true
        fi
    }
    trap save_log_on_exit EXIT
fi

# Configuration to build the unit tests with
if [ -n "$1" ]; then
    CONFIGURATION="$1"
else
    CONFIGURATION="Debug"
fi

# The target is an umbrella that depends on all unit tests
TARGET="UnitTests"

echo Now building ${TARGET} - ${CONFIGURATION} - ${HOST_ARCH}

# Conditionally inject ASAN flag
asan_flags=""
if [ "$CONFIGURATION" == "ASAN" ]; then
    CONFIGURATION="Release"
    asan_flags="-enableAddressSanitizer YES"
fi

# Conditionally inject UBSAN flag
ubsan_flags=""
if [ "$CONFIGURATION" == "UBSAN" ]; then
    CONFIGURATION="Release"
    ubsan_flags="-enableUndefinedBehaviorSanitizer YES"
fi

# Optionally build the whole project instead of just the tests, and emit a compilation database, so
# that clang-tidy can reuse it instead of rebuilding everything itself.
BUILD_TARGET="${TARGET}"
if [ -n "${EMIT_COMPILE_DB:-}" ]; then
    BUILD_TARGET="All"
fi

# Optionally also run the integration test binaries, excluding the cases that need the Docker
# containers (tagged [docker]). The "All" scheme already builds them, so this costs no extra build.
if [ -n "${RUN_LOCAL_INTEGRATION_TESTS:-}" ]; then
    BUILD_TARGET="All"
fi

cache_settings=()
if [[ -n ${NC_XCODE_CACHE_PATH:-} ]]; then
    cache_settings=(
        COMPILATION_CACHE_ENABLE_CACHING=YES
        COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES
        COMPILATION_CACHE_LIMIT_SIZE=2G
        "COMPILATION_CACHE_CAS_PATH=${NC_XCODE_CACHE_PATH}"
    )
fi

# Build the xcodebuild execution command
XC="xcodebuild \
    -project ${XCODEPROJ} \
    -scheme ${BUILD_TARGET} \
    -configuration ${CONFIGURATION} \
    -destination "platform=macOS,arch=${HOST_ARCH}" \
    SYMROOT=${BUILD_DIR} \
    OBJROOT=${BUILD_DIR} \
    -parallelizeTargets \
    COMPILER_INDEX_STORE_ENABLE=NO \
    ${asan_flags} \
    ${ubsan_flags}"

# Same invocation, but always for the test umbrella - used to look up the produced binaries
XC_SETTINGS="xcodebuild \
    -project ${XCODEPROJ} \
    -scheme ${TARGET} \
    -configuration ${CONFIGURATION} \
    -destination "platform=macOS,arch=${HOST_ARCH}" \
    SYMROOT=${BUILD_DIR} \
    OBJROOT=${BUILD_DIR} \
    ${asan_flags} \
    ${ubsan_flags}"

# Extract the directories and the names of the built unit test binaries
DIRS="$($XC_SETTINGS -showBuildSettings 2>/dev/null | grep ' BUILT_PRODUCTS_DIR =' | sed -e 's/.*= *//')"
NAMES="$($XC_SETTINGS -showBuildSettings 2>/dev/null | grep ' FULL_PRODUCT_NAME =' | sed -e 's/.*= *//')"

# Fill dirs[]
dirs=()
while IFS= read -r d; do
    dirs+=("$d")
done <<< "$DIRS"

# Fill names[]
names=()
while IFS= read -r n; do
    names+=("$n")
done <<< "$NAMES"
    
# Sanity check: both arrays must have same length
if [[ ${#dirs[@]} -ne ${#names[@]} ]]; then
    echo "Mismatch: ${#dirs[@]} dirs vs ${#names[@]} names" >&2
    exit 1
fi

# Combine them to build full binary paths
binary_paths=()
for ((i=0; i<${#names[@]}; i++)); do
    binary_paths+=("${dirs[$i]}/${names[$i]}")
done

# Now actually build the unit tests.
# xcpretty only records compiler commands that end with the output object path.
# Keep the raw log, but remove Xcode's trailing cache flags from the formatter input.
formatter_args=()
if [ -n "${EMIT_COMPILE_DB:-}" ]; then
    formatter_args=(-r json-compilation-database --output "${BUILD_DIR}/compile_commands.json")
fi
${XC} "${cache_settings[@]}" build 2>&1 \
    | tee -a "${LOG_FILE}" \
    | sed -E '/^[[:space:]]*[^[:space:]]*\/clang .* -c /s/( -Xclang -fcas-backend| -mllvm -cas-friendly-debug-info)+$//' \
    | xcpretty "${formatter_args[@]}"

# Run the produced binaries
for path in "${binary_paths[@]}"; do
    echo Now Running ${path}
    ${path}
done

# Run the integration test binaries without the Docker-dependent cases
if [ -n "${RUN_LOCAL_INTEGRATION_TESTS:-}" ]; then
    XC_IT_SETTINGS="xcodebuild \
        -project ${XCODEPROJ} \
        -scheme IntegrationTests \
        -configuration ${CONFIGURATION} \
        -destination "platform=macOS,arch=${HOST_ARCH}" \
        SYMROOT=${BUILD_DIR} \
        OBJROOT=${BUILD_DIR} \
        ${asan_flags} \
        ${ubsan_flags}"
    IT_DIRS="$($XC_IT_SETTINGS -showBuildSettings 2>/dev/null | grep ' BUILT_PRODUCTS_DIR =' | sed -e 's/.*= *//')"
    IT_NAMES="$($XC_IT_SETTINGS -showBuildSettings 2>/dev/null | grep ' FULL_PRODUCT_NAME =' | sed -e 's/.*= *//')"
    it_dirs=()
    while IFS= read -r d; do
        it_dirs+=("$d")
    done <<< "$IT_DIRS"
    it_names=()
    while IFS= read -r n; do
        it_names+=("$n")
    done <<< "$IT_NAMES"
    if [[ ${#it_dirs[@]} -ne ${#it_names[@]} ]]; then
        echo "Mismatch: ${#it_dirs[@]} dirs vs ${#it_names[@]} names" >&2
        exit 1
    fi
    for ((i=0; i<${#it_names[@]}; i++)); do
        path="${it_dirs[$i]}/${it_names[$i]}"
        echo Now Running ${path} without the [docker] cases
        ${path} "~[docker]"
    done
fi

# Cleanup - keep the build directory when a compilation database was requested
if [ -z "${EMIT_COMPILE_DB:-}" ]; then
    rm -rf ${BUILD_DIR}
else
    echo "Compilation database: ${BUILD_DIR}/compile_commands.json"
fi

#!/bin/sh

set -e
set -o pipefail

if ! [ -x "$(command -v xcpretty)" ] ; then
    echo 'xcpretty is not found, aborting. (https://github.com/xcpretty/xcpretty)'
    exit -1
fi

if ! [ -x "$(command -v clang-tidy)" ] ; then
    echo 'clang-tidy is not found, aborting. Do brew install llvm.'
    exit -1
fi

if ! [ -x "$(command -v jq)" ] ; then
    echo 'jq is not found, aborting. Do brew install jq.'
    exit -1
fi

# https://github.com/xcpretty/xcpretty/issues/48
export LC_CTYPE=en_US.UTF-8

# Determine the host architecture
HOST_ARCH=$(uname -m)

# Tools from LLVM, wherever the installed LLVM keg lives (it may be a versioned one)
LLVM_BIN_DIR=$(dirname "$(command -v clang-tidy)")
RUNTIDY="${LLVM_BIN_DIR}/run-clang-tidy"
TIDY="${LLVM_BIN_DIR}/clang-tidy"
APPLY="${LLVM_BIN_DIR}/clang-apply-replacements"

# Get current directory
SCRIPTS_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )"
ROOT_DIR=$(cd "$SCRIPTS_DIR/.." && pwd)

# Usage: run_clang_tidy.sh [--check [--base <rev>]] [--use-db <dir>] [--files <list>]
check_mode=0
base_ref=""
use_db=""
files_list=""
while [ $# -gt 0 ]; do
    case "$1" in
        --check)
            echo "Dry run - only checking the clang-tidy rules"
            check_mode=1
            ;;
        --base)
            shift
            base_ref="$1"
            ;;
        --use-db)
            shift
            use_db="$1"
            ;;
        --files)
            shift
            files_list="$1"
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit -1
            ;;
    esac
    shift
done

if [ -n "$base_ref" ] && [ "$check_mode" -ne 1 ]; then
    echo "--base requires --check." >&2
    exit 1
fi

if [ -n "${use_db}" ]; then
    # Reuse the compilation database that run_all_unit_tests.sh has produced, instead of
    # rebuilding the whole project just to obtain one.
    BUILD_DIR="${use_db}"
    DB_DIR="${BUILD_DIR}"
    if ! [ -f "${DB_DIR}/compile_commands.json" ] ; then
        echo "No compile_commands.json found in ${DB_DIR}, aborting." >&2
        exit -1
    fi
    echo "Reusing the compilation database in ${DB_DIR}"
else
    # Allocate a dir for build artifacts
    BUILD_DIR="${SCRIPTS_DIR}/run_clang_tidy.tmp"
    DB_DIR="${SCRIPTS_DIR}"
    mkdir -p "${BUILD_DIR}"
    xattr -w com.apple.xcode.CreatedByBuildSystem true "${BUILD_DIR}"

    # A project to build
    XCODEPROJ="${ROOT_DIR}/Source/NimbleCommander/NimbleCommander.xcodeproj"

    echo Building the target "All"

    # Common invocation of xcodebuild
    XC="xcodebuild \
     -project ${XCODEPROJ} \
     -scheme All \
     -configuration Debug \
     -destination "platform=macOS,arch=${HOST_ARCH}" \
     SYMROOT=${BUILD_DIR} \
     OBJROOT=${BUILD_DIR} \
     -parallelizeTargets \
     ONLY_ACTIVE_ARCH=YES \
     COMPILER_INDEX_STORE_ENABLE=NO"

    # Clean everything first
    ${XC} clean

    # Build the target and capture the invocation command
    $XC build | xcpretty -r json-compilation-database --output "${DB_DIR}/compile_commands.json"
fi

if ! jq -e 'type == "array" and length > 0' "${DB_DIR}/compile_commands.json" > /dev/null; then
    echo "The compilation database contains no compiler commands, aborting." >&2
    exit 1
fi

# Remove the "-ivfsstatcache path" flags that clang-tidy doesn't understand
sed -i '' 's/-ivfsstatcache[^"]*\.sdkstatcache//g' "${DB_DIR}/compile_commands.json"

# Likewise for the indexing/ diagnostics options that some builds leave behind - clang-tidy parses
# the command line itself and rejects anything unknown.
python3 - "${DB_DIR}/compile_commands.json" <<'PYTHON'
import json
import os
import re
import sys

path = sys.argv[1]
unwanted = [
    r"-{1,2}index-store-path \S+",
    r"-{1,2}index-unit-output-path \S+",
    r"-{1,2}gen-cdb-fragment-path \S+",
]
with open(path) as file:
    database = json.load(file)
for entry in database:
    # Xcode can spell a worktree under /tmp with a different prefix than pwd.
    entry["file"] = os.path.realpath(os.path.join(entry["directory"], entry["file"]))
    command = entry["command"]
    for pattern in unwanted:
        command = re.sub(pattern, "", command)
    entry["command"] = re.sub(r"\s+", " ", command).strip()
with open(path, "w") as file:
    json.dump(database, file, indent=1)
PYTHON

# Extract all unique response files into an array, removing the '@' symbol
response_files=($(jq -r '.[].command' "${DB_DIR}/compile_commands.json" | grep -o '@[^ ]*' | sed 's/^@//' | sort | uniq))
# Process each response file
for file in "${response_files[@]}"; do
  # Tidy parses the original headers and does not need Apple's module or debug-module options.
  sed -i '' -E "s/'?-fmodules-cache-path=[^ ]+'?//g; s/'?-fmodules'?//g; s/'?-gmodules'?//g" "$file"
done

# Find all files ending with "-Swift.h" and search for "@import" statements
find "$BUILD_DIR" -type f -name '*-Swift.h' | while read file; do
  # Use sed to comment out the lines in place
  sed -i '' -E 's/^(@import [A-Za-z]+;)/\/\/ \1/' "$file"
done

# When checking a PR via --base without an explicit --files list, narrow to changed C/C++/ObjC++
# files automatically unless Source/.clang-tidy itself was modified.
if [ -n "${base_ref}" ] && [ -z "${files_list}" ]; then
    if git -C "${ROOT_DIR}" diff --name-only "${base_ref}" HEAD -- Source/.clang-tidy | grep -q .; then
        echo "Source/.clang-tidy changed since ${base_ref} - scanning full compilation database."
    else
        CHANGED_FILES_LIST="${BUILD_DIR}/changed-files.txt"
        git -C "${ROOT_DIR}" diff --name-only --diff-filter=ACMR "${base_ref}" HEAD -- Source | grep -E '\.(h|hh|hpp|hxx|c|cc|cpp|cxx|mm)$' > "${CHANGED_FILES_LIST}" || true
        if ! [ -s "${CHANGED_FILES_LIST}" ]; then
            echo "No changed C/C++/ObjC++ files since ${base_ref} - skipping clang-tidy."
            exit 0
        fi
        files_list="${CHANGED_FILES_LIST}"
    fi
fi

# Optionally narrow the analysis down to a list of files, e.g. the ones touched by a pull request
TIDY_DB_DIR="${DB_DIR}"
if [ -n "${files_list}" ]; then
    if ! [ -s "${files_list}" ] ; then
        echo "The file list ${files_list} is empty - nothing to check."
        exit 0
    fi
    FILTERED_DB_DIR="${BUILD_DIR}/filtered-compile-db"
    mkdir -p "${FILTERED_DB_DIR}"
    python3 - "${DB_DIR}/compile_commands.json" "${files_list}" "${ROOT_DIR}" "${FILTERED_DB_DIR}/compile_commands.json" "${base_ref}" <<'PYTHON'
import json
import os
import re
import sys

database_path, list_path, root, output_path, base_ref = sys.argv[1:]
with open(database_path) as file:
    database = json.load(file)
wanted = set()
with open(list_path) as file:
    for line in file:
        line = line.strip()
        if line:
            wanted.add(os.path.normpath(os.path.join(root, line)))

# Map each unity compilation unit (e.g. Source/Base/source/_Base.cpp) to the files it #includes,
# and also index TUs by their top-level Source/<Module> so header changes still trigger analysis.
include_re = re.compile(r'^\s*#\s*(?:include|import)\s+["<]([^">]+)[">]')
unity_includes = {}
module_tus = {}
source_root = os.path.normpath(os.path.join(root, "Source")) + os.sep

for entry in database:
    tu = os.path.normpath(entry["file"])
    if tu.startswith(source_root):
        mod = tu[len(source_root):].split(os.sep, 1)[0]
        module_tus.setdefault(mod, []).append(tu)
    if os.path.basename(tu).startswith("_") and os.path.isfile(tu):
        tu_dir = os.path.dirname(tu)
        included = set()
        try:
            with open(tu, encoding="utf-8", errors="ignore") as f:
                for line in f:
                    m = include_re.match(line)
                    if m:
                        inc = m.group(1)
                        included.add(os.path.normpath(os.path.join(tu_dir, inc)))
                        included.add(os.path.basename(inc))
        except OSError:
            pass
        unity_includes[tu] = included

resolved_tus = set()
for target in wanted:
    direct_hit = False
    for entry in database:
        tu = os.path.normpath(entry["file"])
        if tu == target:
            resolved_tus.add(tu)
            direct_hit = True
    if direct_hit:
        continue

    # Match unity TU that directly #includes this source file
    unity_hit = False
    target_base = os.path.basename(target)
    for tu, incs in unity_includes.items():
        if target in incs or (target_base in incs and os.path.dirname(tu) == os.path.dirname(target)):
            resolved_tus.add(tu)
            unity_hit = True
    if unity_hit:
        continue

    # Header or sub-file in a unity-built module: check the module's unity TUs (or matching subdir TUs)
    if target.startswith(source_root):
        mod = target[len(source_root):].split(os.sep, 1)[0]
        candidates = module_tus.get(mod, [])
        unity_candidates = [tu for tu in candidates if os.path.basename(tu).startswith("_")]
        if unity_candidates:
            resolved_tus.update(unity_candidates)
        elif target.endswith((".h", ".hpp")):
            # Fallback for non-unity modules when a header changes: pick TUs in the same directory
            tdir = os.path.dirname(target)
            dir_tus = [tu for tu in candidates if os.path.dirname(tu) == tdir]
            resolved_tus.update(dir_tus if dir_tus else candidates)

selected = [entry for entry in database if os.path.normpath(entry["file"]) in resolved_tus]
with open(output_path, "w") as file:
    json.dump(selected, file, indent=1)
print(f"Restricted the compilation database to {len(selected)} of {len(database)} entries (from {len(wanted)} changed file(s)).")
if wanted and not selected:
    if base_ref:
        print(f"WARNING: None of the {len(wanted)} changed file(s) mapped to any compilation unit in compile_commands.json - skipping clang-tidy.")
    else:
        print("ERROR: None of the requested files mapped to any compilation unit in compile_commands.json.", file=sys.stderr)
        sys.exit(2)
PYTHON
    TIDY_DB_DIR="${FILTERED_DB_DIR}"
fi

if [ "$(jq length "${TIDY_DB_DIR}/compile_commands.json")" = "0" ] ; then
    echo "No compilation units left to check."
    exit 0
fi

# Log file to capture the output of run-clang-tidy
LOG_FILE="${BUILD_DIR}/run-clang-tidy.log"

# Run clang-tidy in parallel via run-clang-tidy
if [ $check_mode -eq 1 ]; then
    echo "Running in check mode. No fixes will be applied."
    ${RUNTIDY} \
     -p ${TIDY_DB_DIR} \
     -config-file ${ROOT_DIR}/Source/.clang-tidy \
     -clang-tidy-binary ${TIDY} \
     -clang-apply-replacements-binary ${APPLY} \
     -j $(sysctl -n hw.activecpu) \
     -use-color 0 \
     "${ROOT_DIR}/Source/.*" 2>&1 | tee ${LOG_FILE}
else
    echo "Running in fix mode. Fixes will be applied."
    ${RUNTIDY} \
     -p ${TIDY_DB_DIR} \
     -config-file ${ROOT_DIR}/Source/.clang-tidy \
     -clang-tidy-binary ${TIDY} \
     -clang-apply-replacements-binary ${APPLY} \
     -j $(sysctl -n hw.activecpu) \
     -use-color 1 \
     -fix \
     -format \
     "${ROOT_DIR}/Source/.*" 2>&1 | tee ${LOG_FILE}
fi

# Always analyze the full compilation database in CI so included headers are checked.
# For a PR, block on warnings in files that it changes and keep all diagnostics in the log.
if [ $check_mode -eq 1 ]; then
    issues=0
    if [ -n "$base_ref" ]; then
        python3 - "$ROOT_DIR" "$base_ref" "$LOG_FILE" <<'PYTHON' || issues=$?
import os
import re
import subprocess
import sys

root, base, log_file = sys.argv[1:]
paths = subprocess.check_output(
    ["git", "-C", root, "diff", "--name-only", "--no-renames", "-z", base, "HEAD", "--", "Source"]
)
changed = {os.path.realpath(os.path.join(root, os.fsdecode(path))) for path in paths.split(b"\0") if path}
config_changed = os.path.join(root, "Source/.clang-tidy") in changed
warning = re.compile(r"^(/.+):\d+:\d+: warning:")
ignored = 0
failed = False
with open(log_file, encoding="utf-8", errors="replace") as log:
    for line in log:
        if "error:" in line:
            failed = True
        elif "warning:" in line:
            match = warning.match(line)
            if not config_changed and match and os.path.realpath(match[1]) not in changed:
                ignored += 1
            else:
                failed = True
print(f"clang-tidy reported {ignored} warnings outside the changed files.")
sys.exit(int(failed))
PYTHON
    elif grep -Eq "warning:|error:" "$LOG_FILE"; then
        issues=1
    fi
    if [ "$issues" -ne 0 ]; then
        echo "Clang-tidy check failed. Please run Scripts/run_clang_tidy.sh before submitting your code."
        exit 1
    else
        echo "Clang-tidy check passed."
        exit 0
    fi
fi

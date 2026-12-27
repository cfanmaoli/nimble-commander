#!/usr/bin/env bash
# Fast local pre-commit gate: checks formatting (clang-format) and static analysis (clang-tidy)
# on changed C/C++/ObjC++ files under Source/.
#
# Usage:
#   Scripts/precommit.sh                 # check staged, unstaged, and untracked Source/ files
#   Scripts/precommit.sh --base main     # check files changed since <ref>
#   Scripts/precommit.sh --fix           # format changed files in place, then run clang-tidy
#   Scripts/precommit.sh --format-only   # skip clang-tidy
set -euo pipefail

SCRIPTS_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )"
ROOT_DIR="$(cd "${SCRIPTS_DIR}/.." && pwd)"

if [ -d "${LLVM_DIR:-}" ]; then
    export PATH="${LLVM_DIR}/bin:${PATH}"
elif [ -d "$(brew --prefix llvm@23 2>/dev/null || echo /nonexistent)" ]; then
    export PATH="$(brew --prefix llvm@23)/bin:${PATH}"
fi
export PATH="${HOME}/.gem/ruby/2.6.0/bin:${PATH}"

base_ref=""
format_only=0
fix_format=0
while [ $# -gt 0 ]; do
    case "$1" in
        --base)
            shift
            base_ref="${1:-}"
            if [ -z "${base_ref}" ]; then
                echo "--base requires a git ref" >&2
                exit 1
            fi
            ;;
        --format-only) format_only=1 ;;
        --fix) fix_format=1 ;;
        -h|--help)
            sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 1
            ;;
    esac
    shift
done

tmp_list="$(mktemp)"
trap 'rm -f "${tmp_list}"' EXIT

cd "${ROOT_DIR}"
python3 "${SCRIPTS_DIR}/check_test_registration.py"
if [ -n "${base_ref}" ]; then
    git diff --name-only --diff-filter=ACMR "${base_ref}" -- Source
else
    {
        git diff --name-only --diff-filter=ACMR -- Source
        git diff --cached --name-only --diff-filter=ACMR -- Source
        git ls-files --others --exclude-standard -- Source
    }
fi | grep -E '\.(h|cpp|mm)$' | sort -u > "${tmp_list}" || true

if [ ! -s "${tmp_list}" ]; then
    echo "No changed C/C++/ObjC++ files under Source/."
    exit 0
fi

count="$(wc -l < "${tmp_list}" | tr -d ' ')"
echo "Checking ${count} changed file(s) under Source/..."

if ! command -v clang-format >/dev/null 2>&1; then
    echo "clang-format is not found. Install LLVM 23: brew install llvm@23" >&2
    exit 1
fi

format_failed=0
while IFS= read -r relpath; do
    [ -f "${relpath}" ] || continue
    if [ "${fix_format}" -eq 1 ]; then
        clang-format -i "${relpath}"
    else
        if ! clang-format --dry-run -Werror "${relpath}" >/dev/null 2>&1; then
            echo "Formatting error: ${relpath}" >&2
            format_failed=1
        fi
    fi
done < "${tmp_list}"

if [ "${format_failed}" -ne 0 ]; then
    echo "clang-format failed. Re-run with --fix or run Scripts/run_clang_format.sh." >&2
    exit 1
fi
echo "clang-format: OK"

if [ "${format_only}" -eq 1 ]; then
    exit 0
fi

if ! command -v clang-tidy >/dev/null 2>&1 || ! command -v run-clang-tidy >/dev/null 2>&1; then
    echo "clang-tidy/run-clang-tidy not found. Install LLVM 23 (brew install llvm@23) or pass --format-only." >&2
    exit 1
fi

if [ ! -f "${SCRIPTS_DIR}/run_all_unit_tests.tmp/compile_commands.json" ] && ! command -v xcpretty >/dev/null 2>&1; then
    echo "No compilation database found and xcpretty is not installed." >&2
    echo "Install xcpretty (gem install --user-install xcpretty) or pass --format-only." >&2
    exit 1
fi

"${SCRIPTS_DIR}/check_tidy_local.sh" --files "${tmp_list}"
echo "clang-tidy: OK"

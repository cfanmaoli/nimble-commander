# Helper Scripts

The `Scripts` directory contains development, CI, testing, and packaging utilities.

## Local Quality Gates
- **`precommit.sh [--format-only]`**: Runs `check_test_registration.py`, `clang-format` on changed C/C++/ObjC++ files under `Source/`, and (unless `--format-only` is given) incremental `clang-tidy` via `check_tidy_local.sh`.
- **`check_test_registration.py [--verbose]`**: Verifies every `*_UT` / `*_IT` / `*_Tests` file under `Source/` is compiled into an Xcode UT/IT target (directly or via unity `#include`).
- **`run_clang_format.sh [--check]`**: Formats (or verifies formatting of) all `.h`, `.cpp`, and `.mm` files under `Source/` using `Source/.clang-format`.
- **`run_clang_tidy.sh [--check] [--use-db <dir>] [--files <file>]`**: Runs `clang-tidy` against `Source/` using `Source/.clang-tidy`. Resolves unity-build TUs and headers when `--files` is supplied.
- **`check_tidy_local.sh`**: Convenience wrapper around `run_clang_tidy.sh` for changed files against a local compilation database.

## Testing
- **`run_all_unit_tests.sh [Debug|Release|ASAN|UBSAN]`**: Builds the `UnitTests` scheme and executes all unit test targets (plus local non-Docker integration tests when `RUN_LOCAL_INTEGRATION_TESTS=1`).
- **`run_all_integration_tests.sh`**: Builds and runs integration tests (including Docker-backed VFS tests).
- **`launch_app.sh <path/to/App.app> [args...]`**: Launches a `.app` bundle with a clean `env -i` environment (like Dock/Finder), avoiding leaking IDE/agent shell variables into apps opened via Open With.

## Packaging & Release
- **`build_release.sh`**: Builds and archives `NimbleCommander-NonMAS` (`Release`), verifies code signature and tag match, exports a signed `.app`, packages `.dmg` + `.dSYM.zip`, and optionally notarizes.
- **`build_nightly.sh`**: Same pipeline for rolling nightly builds.
- **`build_unsigned.sh`**: Builds an unsigned `Release` `.dmg` for CI / local testing.
- **`build_unsigned_and_run.sh`**: Builds and launches an unsigned `Debug` app.
- **`build_mas_archive.sh`**: Archives the `NimbleCommander-MAS` target.
- **`build_for_codeql.sh`**: Non-executing build entrypoint for CodeQL scanning.
- **`update_appcast.py`**: Updates `appcast.xml` with new release metadata and Sparkle EdDSA signature.
- **`scrub_build_paths.py`**: Rewrites local checkout paths in generated compilation databases.

## Prerequisites
- **Xcode** (matching `.github/workflows/build.yml`, currently Xcode 27.x / macOS 14.0+ deployment target)
- **xcpretty**: `gem install xcpretty`
- **clang-format & clang-tidy**: `brew install clang-format llvm` (`/opt/homebrew/opt/llvm/bin/`)
- **jq & create-dmg**: `brew install jq create-dmg`
- **Rust toolchain** (only needed when rebuilding `3rd_Party/nc-ripgrep/`): `rustup` / `cargo`

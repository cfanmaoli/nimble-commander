# Continuous integration

Everything is driven by a single workflow, [`.github/workflows/build.yml`](../.github/workflows/build.yml).
A push to `main` starts nothing - the maintainer triggers the gate by hand or via a local daily
`workflow_dispatch` automation at off-peak hours (avoiding GitHub Actions' multi-hour `schedule`
cron delays). Pull requests run `Debug` (with `clang-tidy` and local non-Docker integration tests)
and `ASAN` sequentially on 1 macOS runner, while `Release`, `UBSAN`, Docker integration tests, and
DMG packaging run via `workflow_dispatch`.

## What runs when

| Event | Jobs |
|---|---|
| `pull_request` | `clang-format` on Linux + `Debug` (unit tests, local non-Docker ITs, `clang-tidy`) and `ASAN` sequentially on 1 macOS runner, no packaging |
| `push` to `main` | nothing - run via `workflow_dispatch` (see below) |
| `workflow_dispatch` | `clang-format` on Linux + selected `configuration` (`Debug` default, `Release`, `ASAN`, `UBSAN`, or `all` sequentially via `max-parallel: 1`); optionally enable `run_integration_tests`, `build_dmg`, or `publish_nightly` |

The `preflight` job runs first on `ubuntu-latest` (a few seconds, no macOS runner) to resolve the
unit-test matrix (`Debug-ASAN` on PRs, or `Debug-Release` + `ASAN-UBSAN` when `configuration=all`
or `publish_nightly=true`).

Trigger a run from the Actions tab (*Build and Test* → *Run workflow*) or with
`gh workflow run build.yml --repo cfanmaoli/nimble-commander --ref main -f configuration=all -f run_integration_tests=true -f publish_nightly=true`.

A newer run on the same branch cancels the stale one (`concurrency`), and every job has a
`timeout-minutes` cap so a stuck build cannot hold a runner indefinitely.

## Jobs

- **clang-format** - runs `Scripts/run_clang_format.sh --check` with pinned `clang-format`
  `LLVM_VERSION` on `ubuntu-latest` (~30s, never waits for a macOS runner) before `unit-tests`
  starts.
- **unit-tests** - `Scripts/run_all_unit_tests.sh <configuration>` builds the `UnitTests` umbrella
  and runs every test binary (`Debug`, `Release`, `ASAN`, `UBSAN`).
  Full runs group the four configurations onto 2 sequential `macos-26` legs (`Debug-Release` and
  `ASAN-UBSAN`, serialized via `max-parallel: 1`) instead of requesting 4 macOS runners simultaneously,
  reducing runner-acquisition timeouts.
  The `Debug` configuration also builds the whole project (`All`) and keeps its compilation
  database so `clang-tidy` can reuse it without rebuilding everything a second time. Because the
  `All` build already produces the integration test binaries, the Debug step also runs them
  (`RUN_LOCAL_INTEGRATION_TESTS=1`) **minus the `[docker]` cases**, so copying, deletion, linking,
  archives and the terminal integration tests run on every gate, not only nightly.
  Same-repository PRs reuse Xcode's compiler cache (`COMPILATION_CACHE_ENABLE_CACHING=YES`) across
  runs sharing the same Xcode build and runner architecture, while still regenerating the
  compilation database and running every test. Check `hits / cacheable tasks` in the job log to see
  how much compilation was reused.
- **clang-tidy** (inside the Debug step) - `Scripts/run_clang_tidy.sh --check --use-db run_all_unit_tests.tmp`,
  reusing the compilation database that the Debug build has just produced.
- **integration-tests** - starts the docker/colima dependencies and runs
  `Scripts/run_all_integration_tests.sh` (all cases, including `[docker]`). Runs on
  `workflow_dispatch` when `run_integration_tests` or `publish_nightly` is enabled.
- **build-unsigned** - `Scripts/build_unsigned.sh`, producing the `nimble-commander-fork-unsigned` DMG.
  Runs on `workflow_dispatch` when `build_dmg` or `publish_nightly` is enabled (serialized after `integration-tests`).
- **publish-nightly** - runs on `workflow_dispatch` when `publish_nightly` is ticked:
  recreates the rolling [`nightly` pre-release](https://github.com/cfanmaoli/nimble-commander/releases/tag/nightly)
  with the freshly built DMG as `nimble-commander-fork-nightly.dmg` plus its `.sha256`, moves the
  `nightly` tag to the built commit, and writes the commit list since the previous nightly into the
  release notes. The DMG is unsigned and not notarised: the notes say so and point at System
  Settings → Privacy & Security and also give the `xattr -dr com.apple.quarantine` alternative
  together with the SHA256 that should be checked first, and they warn that Administrator Mode and
  its privileged helper don't work in an unsigned build.

There is no separate release workflow: a versioned release is packaged locally with
`Scripts/build_release.sh` - unsigned unless `NC_CODESIGN_IDENTITY` and `NC_NOTARY_PROFILE` are set -
and its DMG is attached to the release by hand (see [Release.md](Release.md) step 8).

## Running the same checks locally

Install the tools once:

```sh
brew install llvm@23 jq
gem install xcpretty
export PATH="$(brew --prefix)/opt/llvm@23/bin:$PATH"
```

Then:

```sh
# fast pre-commit check on changed Source/ files (clang-format + clang-tidy)
Scripts/precommit.sh
Scripts/precommit.sh --fix           # format changed files in place, then run clang-tidy
Scripts/precommit.sh --format-only   # formatting only

cd Scripts
./run_clang_format.sh --check

# clang-tidy exactly as CI runs it - builds the compilation database on the first run and
# reuses it afterwards, so a re-check after editing sources takes a few minutes
./check_tidy_local.sh

# the same, but only for the files touched by the branch
git diff --name-only origin/main...HEAD -- Source > /tmp/tidy-files.txt
./check_tidy_local.sh --files /tmp/tidy-files.txt

# unit tests, plus a compilation database for clang-tidy
EMIT_COMPILE_DB=1 ./run_all_unit_tests.sh Debug

# clang-tidy, reusing that database instead of rebuilding the project
./run_clang_tidy.sh --check --use-db run_all_unit_tests.tmp

# ... or only the files touched by a branch
git diff --name-only origin/main...HEAD -- Source > /tmp/tidy-files.txt
./run_clang_tidy.sh --check --use-db run_all_unit_tests.tmp --files /tmp/tidy-files.txt
```

Without `--use-db` the script builds the project itself first, which is handy when no database is
lying around yet.

## Test tags

| Tag | Meaning | How it runs |
|---|---|---|
| `[docker]` | needs the FTP/SFTP/WebDAV containers from `Source/VFS/tests/data/docker` | nightly `integration-tests` job; excluded (`~[docker]`) from the per-run gate and from `run_all_integration_tests.sh --no-docker` |
| `[.spotlight]` | depends on the host's Spotlight indexer (`Tags_UT`) | hidden - `UtilityUT "[spotlight]"` |
| `[.diskutil]` | mounts and renames a disk image (`NativeFSManager_UT`) | hidden - `UtilityUT "[diskutil]"` |
| `[.ui]` | compiles and launches a GUI application (`ExternalTools_IT`) | hidden - `PanelUT "[ui]"` |
| `[.legacy]` | the old multi-shell `ShellTask` scenario | hidden - `TermIT "[legacy]"` |

Hidden tests (a tag starting with `.`) are skipped unless named explicitly. They replace the former
`[!mayfail]` markers, which let a failing test pass silently while still costing its run time. Don't
add `[!mayfail]` back - fix the test, or hide it behind a descriptive tag and document it here.

Locally, the integration tests can run without Docker:

```sh
./run_all_integration_tests.sh --no-docker
# or as part of the unit test run, exactly like the CI gate
RUN_LOCAL_INTEGRATION_TESTS=1 ./run_all_unit_tests.sh Debug
```

## Tool versions

`XC_VERSION` and `LLVM_VERSION` live in the workflow's `env` block; the LLVM version is pinned on
purpose, since a newer `clang-format` can reformat untouched files and fail the check. Bump both
in one place when moving to a newer toolchain.

Homebrew downloads are cached between runs, and `brew update` is intentionally not called - it is
slow and it was the flakiest step of the old pipeline.

## The update feed

The non-MAS build checks for updates through Sparkle, which reads `SUFeedURL` from
`NimbleCommander-NonMAS-Info.plist`. It points at `appcast.xml` in the root of the `main` branch
of this repository, so the update check never reaches the upstream project.

The appcast is generated from our GitHub releases by `Scripts/update_appcast.py` and lists the
latest tagged stable release. The enclosure points at the DMG asset of that release, and the
archive is signed with the EdDSA key whose public half is `SUPublicEDKey` in the plist - the
private key lives outside the repository (see [Release.md](Release.md), step 9).

The CI build number is the number of commits: `build_unsigned.sh` stamps the packaged application
with `git rev-list --count HEAD` (which is why the job checks out with `fetch-depth: 0`). That keeps
the CI build numbers monotonic, so Sparkle compares them meaningfully against the appcast items.

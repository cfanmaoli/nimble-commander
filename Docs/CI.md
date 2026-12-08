# Continuous integration

Everything is driven by a single workflow, [`.github/workflows/build.yml`](../.github/workflows/build.yml).
A push to `main` starts nothing - the maintainer triggers the gate by hand when it is wanted.
Pull requests still run a **cheap gate only** - the Debug configuration with clang-format and
clang-tidy, roughly a tenth of a full run. The full matrix, the integration tests and the packaging
stay on the nightly schedule and on manual dispatches, because a run on every commit only burns the
shared macOS runner pool and starves the queue.

## What runs when

| Event | Jobs |
|---|---|
| `pull_request` | gate only: `clang-format` on Linux + Debug unit tests and `clang-tidy` on 1 macOS runner, no packaging |
| `push` to `main` | nothing - run the gate manually (see below) |
| `schedule` (nightly) | `clang-format` on Linux, all four test configurations grouped onto 2 macOS runners (`Debug-Release` with `clang-tidy`, plus `ASAN-UBSAN`), integration tests, DMG - **skipped when `main` has not moved since the last successful nightly, or when only documentation (`.md` files / `appcast.xml`) changed** |
| `workflow_dispatch` | `clang-format` on Linux + selected `configuration` (`Debug` default, `Release`, `ASAN`, `UBSAN`, or `all`); optionally enable `run_integration_tests`, `build_dmg`, or `publish_nightly` |

The `preflight` job runs first on `ubuntu-latest` (a few seconds, no macOS runner). For a scheduled
run it looks up the most recent **successful scheduled** run and compares its `head_sha` with the
current `github.sha`. If they are the same, the macOS jobs are skipped and the run ends after the
preflight. If they differ, it also asks the compare API for the changed files: when every changed
path is a `.md` file or `appcast.xml` (renames from or to a non-documentation path count as
code), the run is skipped as well. A diverged history (force push or rebase), a comparison error, an
empty file list or the 300-file cap of the compare API all fall back to running the full build, so a
real change is never skipped silently. A manual dispatch always proceeds - it is a deliberate action. A nightly that
failed or was cancelled is not counted as "last successful", so a broken night is retried on the
next day.

Trigger a run from the Actions tab (*Build and Test* → *Run workflow*) or with
`gh workflow run build.yml --ref main -f configuration=all -f run_integration_tests=true`.

The nightly cron runs at **00:23 UTC** (08:23 CST), off-peak for GitHub's macOS arm64 runner pool
and offset from `:00` to avoid top-of-the-hour scheduler congestion. Scheduled runs are also the
first thing affected by GitHub's Actions incidents, and a dropped night is not retried - if a
nightly is missing, trigger it by hand with `gh workflow run build.yml --repo
cfanmaoli/nimble-commander --ref main -f publish_nightly=true` and check `gh run list`.

A newer run on the same branch cancels the stale one (`concurrency`), and every job has a
`timeout-minutes` cap so a stuck build cannot hold a runner indefinitely.

## Jobs

- **clang-format** - runs `Scripts/run_clang_format.sh --check` with pinned `clang-format`
  `LLVM_VERSION` on `ubuntu-latest` (~30s, never waits for a macOS runner) before `unit-tests`
  starts.
- **unit-tests** - `Scripts/run_all_unit_tests.sh <configuration>` builds the `UnitTests` umbrella
  and runs every test binary (`Debug`, `Release`, `ASAN`, `UBSAN`).
  Full runs group the four configurations onto **2** `macos-26` runners (`Debug-Release` and
  `ASAN-UBSAN`, with `max-parallel: 2`) instead of requesting 4 macOS runners simultaneously,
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
  `Scripts/run_all_integration_tests.sh` (all cases, including `[docker]`). Runs on `schedule`, or on
  `workflow_dispatch` when `run_integration_tests` or `publish_nightly` is enabled.
- **build-unsigned** - `Scripts/build_unsigned.sh`, producing the `nimble-commander-fork-unsigned` DMG.
  Runs on `schedule`, or on `workflow_dispatch` when `build_dmg` or `publish_nightly` is enabled.
- **publish-nightly** - only on a scheduled run (or a manual dispatch with `publish_nightly` ticked):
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

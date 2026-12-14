# Working agreement for this repository

This checkout is used for **local development**. The maintainer decides when anything leaves the
machine.

## Never do these without explicit, prior approval from the maintainer

- `git push` to any remote (including the `fork` remote), force pushes, or pushing tags.
- Creating, moving, or deleting tags, branches on the remote, or releases (including the rolling
  `nightly` pre-release).
- Dispatching, re-running, cancelling, or otherwise touching GitHub Actions workflows
  (`gh workflow run`, `gh run rerun`, `gh run cancel`, ...).
- Any other change to GitHub state (settings, release assets, appcast feed, ...).

Ask first, describe the exact command and its effect, and wait for a clear "yes". A previous
approval does not extend to later actions.

## Always fine locally

Reading code and logs, editing sources, building, running the unit and integration tests, running
benchmarks and profiling, inspecting crash reports, installing the built app into /Applications.

## Testing and quality gates

- Write regression tests where they provide durable protection against real failure modes:
  - **Always test**: file-mutation and data-safety logic (`Operations`, `VFS`, `RoutedIO`),
    concurrency/deadlock/lifecycle races, non-trivial algorithms and data structures (`Panel`,
    `Viewer`, `Utility`, `Base`), and UI coordinate/state bugs reproducible directly against real
    AppKit controls.
  - **Skip tests (and do NOT export test-only helpers from headers)** for trivial threshold checks,
    single `if` guards, menu/action enablement predicates, confirmation dialogs, or timer/queue glue
    inside large ObjC controllers where unit testing only mirrors the implementation.
- Prefer condition variables, pipes, or bounded polls over fixed `sleep_for` delays in tests.
- Run `Scripts/precommit.sh` (or `Scripts/precommit.sh --format-only` if no compilation database is
  available) before committing C/C++/ObjC++ changes.

## When in doubt

Do less. Prepare the change locally, verify it, and then ask whether to publish it.

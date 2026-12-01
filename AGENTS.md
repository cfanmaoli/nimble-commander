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

- Every bug fix should include a regression test covering the fixed failure mode (or, if a test is
  impractical — e.g. pure AppKit drawing or OS-owned dialogs — briefly explain why).
- Prefer condition variables, pipes, or bounded polls over fixed `sleep_for` delays in tests.
- Run `Scripts/precommit.sh` (or `Scripts/precommit.sh --format-only` if no compilation database is
  available) before committing C/C++/ObjC++ changes.

## When in doubt

Do less. Prepare the change locally, verify it, and then ask whether to publish it.

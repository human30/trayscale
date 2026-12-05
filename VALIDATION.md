# Validation record — 2026-12-04

## Executed in the provided Linux environment

- `bash -n install.sh`: passed.
- `bash -n script/build_and_run.sh`: passed.
- `bash -n script/test.sh`: passed.
- `python3 -m py_compile tests/install_test.py`: passed.
- `python3 tests/install_test.py`: 13 tests passed.
- `git diff --cached --check`: passed.

Installer tests substitute macOS commands, socket type checks and API responses in a temporary copy. They do not modify the production installer or contact an actual daemon.

The executed installer scenarios cover root refusal, literal paths, compiler flags, socket fallback, signing failure before stopping the old app, graceful-stop failure, transactional rollback, backups, login opt-in/preservation/removal, local-build isolation, and build-only protection of a running target.

## Source review completed

- Tailscale API and CLI usage was checked against official v1.106.3 sources.
- Process execution, pipe draining, cancellation, bounded shutdown, stale callbacks, receive scheduling, retry backoff and installer ownership were cross-reviewed.
- Original attachment was left unchanged.

## Not executed here

- Swift compilation or `CoreTests.swift` execution: Swift compiler is unavailable.
- macOS SDK, AppKit, JXA, codesign and launchd integration.
- Actual file transfer, notifications, drag and drop, sleep/wake and login startup.

Use `bash script/test.sh` and `bash script/build_and_run.sh --verify` on the target Mac. The installer compiles and verifies the new bundle before it stops or replaces the installed app.

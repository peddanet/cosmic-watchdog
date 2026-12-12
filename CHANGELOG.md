# Changelog

## [Unreleased]

## [1.2.1] - 2026-12-12

### Changed

- The journal and kernel followers write a burst of lines that differ only in their time stamp and hex numbers once, followed by `(previous line repeated N more times)`. A cosmic-comp message repeated 20 times per second had flooded the log.
- `status` shows the last 15 lines of the watchdog itself and the last 15 event lines separately.

### Fixed

- README and the draft comment for bug #193 said that cosmic-session does not restart a stopped panel. It does, after a delay that grows with every restart (without upper bound before cosmic-session 1.12.0).

## [1.2.0] - 2026-12-12

First public release.

### Changed

- Installed as `~/.local/bin/cosmic-watchdog`; the service unit calls it there (was `~/scripts/cosmic-watchdog/cosmic-watchdog.sh`).
- `status` shows the daemon PID and counts fix-keys runs (`fix-keys today`).

### Added

- No automatic daemon start while `fix-keys` replaces the daemon (flag file in the runtime directory, at most 30 s).
- Warning in the log when more than one `cosmic-settings-daemon` runs.
- Process names, daemon pattern and environment sources can be set by environment variables (used by the tests).
- Tests (`tests/run-tests.sh`, 19 checks with fake session processes) and `tools/check.sh`.
- README, MIT license.

### Fixed

- Only processes of the current user are counted and stopped; the login screen runs its own COSMIC processes.
- The environment for a daemon start was searched also under names longer than 15 characters, which `pgrep -x` never matches.

## [1.1.0] - 2026-12-12 (not published)

### Added

- Automatic start of a missing `cosmic-settings-daemon` as transient systemd user unit with `Restart=on-failure`.
- `fix-keys` replaces the daemon itself; it no longer calls an external script and never stops `cosmic-panel`.
- Followers are restarted when they die.

### Fixed

- A `pkill -f cosmic-settings-daemon` in another script killed the journal follower (its grep pattern contained the literal name).
- `status` printed the marker count twice.

## [1.0.0] - 2026-12-12 (not published)

### Added

- Touchpad `ForceDisable` detection and reset to `None` with snapshot.
- Event log: kernel, user journal, udev, audio, PIDs of daemon and panel.
- `fix-keys` with marker and snapshot, systemd user service.

### Fixed (during development, before 1.0.0)

- The stop handler sent SIGTERM to its own process group and called itself again and again.

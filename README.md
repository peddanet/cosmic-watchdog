# cosmic-watchdog

Session watchdog for the COSMIC desktop (Pop!_OS 24.04). It works around two
problems seen on the author's machine and keeps a log that shows what happened
before each failure:

1. **Function keys stop working** (volume, brightness, on-screen display).
   They are handled by `cosmic-settings-daemon`. Upstream bug
   [pop-os/cosmic-settings-daemon#193](https://github.com/pop-os/cosmic-settings-daemon/issues/193)
   describes a daemon that misses the audio sinks; on the author's machine the
   daemon was also seen missing altogether.
2. **The touchpad is switched off**: COSMIC writes `ForceDisable` into
   `~/.config/cosmic/com.system76.CosmicComp/v1/input_touchpad_override`
   (see [pop-os/cosmic-epoch#2835](https://github.com/pop-os/cosmic-epoch/issues/2835)).

This is a stop-gap until the upstream bugs are fixed. Tested on one Framework
Laptop 13 (AMD) with Pop!_OS 24.04 and COSMIC, December 2026.

> **Note:** the watchdog restarts `cosmic-settings-daemon` and rewrites the
> touchpad override file. It never starts or stops `cosmic-panel`. Read the
> script before you install it.

## How it works

`cosmic-watchdog run` is started by a systemd user service and checks every
2 seconds:

| What | Detection | Action |
|---|---|---|
| Touchpad | override file says `ForceDisable` | snapshot of the system state, then write `None` (touchpad on again) |
| Function key daemon | no `cosmic-settings-daemon` of the current user for 3 checks while `cosmic-comp` runs | start it as a transient systemd user unit with `Restart=on-failure` and the environment of a running session process; at most once per minute; snapshot afterwards |
| Event log | kernel messages (USB, HID, input, suspend), COSMIC and audio messages of the user journal, udev add/remove, audio sink changes, PID changes of the daemon and the panel | one log line per event; a burst of lines that differ only in time stamp and hex numbers is written once plus a repeat count |

`cosmic-watchdog fix-keys` is meant for a keyboard shortcut. When the function
keys fail while the daemon still runs (the case of bug #193), press it: it
writes a marker and a snapshot, stops the daemon (exact match, current user
only) and starts it again as a supervised unit. The markers show afterwards
which events came before each failure.

Robustness details:

- The log followers are restarted when they die.
- Their command lines do not contain the literal process names, so a
  `pkill -f cosmic-settings-daemon` in another script does not kill them.
- Only processes of the current user are counted; the login screen runs its
  own COSMIC processes.
- No automatic start while `fix-keys` replaces the daemon.

## Working together with sni-watchdog

Each process has exactly one owner:

| Process | Owner |
|---|---|
| `cosmic-panel` and its applets | [sni-watchdog](https://github.com/peddanet/sni-watchdog) (starts a missing panel, removes duplicates) |
| `cosmic-settings-daemon` | cosmic-watchdog |

cosmic-watchdog only reads the panel PID for its log. Both tools run side by
side or alone. Do not use scripts that stop `cosmic-panel` (for example the
`pkill -x cosmic-panel` step of older workarounds for bug #193, or a
system-sleep hook that kills the panel after resume): `cosmic-session` restarts
an exited panel only after a delay that grows with every restart. Before
cosmic-session 1.12.0 that delay had no upper bound and was never reset, so the
panel could stay away for up to an hour (see the sni-watchdog README).

## Install (normal user, no sudo)

From a clone of this repository:

~~~bash
mkdir -p ~/.local/bin ~/.config/systemd/user && \
install -m 755 cosmic-watchdog.sh ~/.local/bin/cosmic-watchdog && \
install -m 644 systemd/cosmic-watchdog.service ~/.config/systemd/user/ && \
systemctl --user daemon-reload && \
systemctl --user enable --now cosmic-watchdog.service && \
systemctl --user status cosmic-watchdog.service --no-pager
~~~

No root rights are needed: the daemon, the touchpad file, the journal of the
user and the user units all belong to your login session. Kernel messages are
only logged if your user is in the group `adm` or `systemd-journal`
(`id -nG` shows it).

Keyboard shortcut: COSMIC Settings, Input devices, Keyboard, Keyboard
shortcuts, Custom shortcuts, add one with the command

~~~text
/home/USER/.local/bin/cosmic-watchdog fix-keys
~~~

(replace `USER`) and a free key combination, for example Super+Alt+F.
Shortcuts are handled by the compositor, so this works while the function keys
do not.

## Use

| Command | What it does |
|---|---|
| `cosmic-watchdog run` | the watchdog loop (started by the service) |
| `cosmic-watchdog fix-keys` | marker + snapshot, restart the function key daemon |
| `cosmic-watchdog snapshot` | write a snapshot now, print its path |
| `cosmic-watchdog status` | daemon PID, touchpad file, fix-keys runs today, last 15 watchdog lines and last 15 event lines |
| `cosmic-watchdog --version` | version |

## Files

| Path | Content |
|---|---|
| `~/.local/state/cosmic-watchdog/logs/YYYY-MM-DD.log` | event log, one file per day, kept 60 days |
| `~/.local/state/cosmic-watchdog/snapshots/` | one snapshot per event (processes, audio, input devices, journal excerpts) |

`$XDG_STATE_HOME` and `$XDG_CONFIG_HOME` are honoured.

## Settings

Environment variables, for example in a drop-in
`~/.config/systemd/user/cosmic-watchdog.service.d/override.conf`:

| Variable | Default | Meaning |
|---|---|---|
| `CW_POLL_SECONDS` | `2` | seconds between two checks |
| `CW_AUTOSTART_DAEMON` | `yes` | `no` = only log a missing daemon |
| `CW_AUTOSTART_AFTER` | `3` | checks without daemon before a start |
| `CW_AUTOSTART_PAUSE` | `60` | seconds between two automatic starts |
| `CW_LOG_KEEP_DAYS` | `60` | days a log file is kept |

~~~bash
mkdir -p ~/.config/systemd/user/cosmic-watchdog.service.d && \
printf '[Service]\nEnvironment=CW_AUTOSTART_DAEMON=no\n' \
  > ~/.config/systemd/user/cosmic-watchdog.service.d/override.conf && \
systemctl --user daemon-reload && \
systemctl --user restart cosmic-watchdog.service
~~~

## Remove

~~~bash
systemctl --user disable --now cosmic-watchdog.service && \
rm ~/.config/systemd/user/cosmic-watchdog.service ~/.local/bin/cosmic-watchdog && \
systemctl --user daemon-reload
~~~

The data directory is left in place; delete it yourself if you no longer need
it. A daemon started by the watchdog keeps running as a transient unit
`cw-csd-*` until the next logout.

## Development

`tools/check.sh` runs shellcheck over all shell files and then
`tests/run-tests.sh`. The tests never touch the real desktop: they use a
temporary HOME and runtime directory, fake session processes with other names
and fake `systemd-run`, `systemctl`, `journalctl`, `pactl`, `udevadm`, `wpctl`
and `notify-send`.

## License

MIT, see [LICENSE](LICENSE).

# Comment for pop-os/cosmic-settings-daemon#193 (draft)

Post only after the watchdog has run on the author's machine for some days.

---

Additional data point from Pop!_OS 24.04 (COSMIC, December 2026, Framework Laptop 13 AMD):

- The function keys fail not only after login but also in the middle of a session.
- In one case `cosmic-settings-daemon` was not running at all when the keys had stopped working.
- The workaround that restarts the daemon with `nohup` and then runs `pkill -x cosmic-panel` has two side effects today: the restarted daemon is not supervised (if it dies, nothing restarts it), and every stopped panel increases the restart delay of `cosmic-session` (before 1.12.0 without upper bound, up to an hour), so the desktop can stay without panel for a long time.

A stop-gap that restarts only the daemon, as a transient systemd user unit with `Restart=on-failure`, and logs the events before each failure: https://github.com/peddanet/cosmic-watchdog

I will add the event logs here once the cause is visible in them.

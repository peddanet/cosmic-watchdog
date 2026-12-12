# Comment for pop-os/cosmic-settings-daemon#193 (draft)

Post only after the watchdog has run on the author's machine for some days.

---

Additional data point from Pop!_OS 24.04 (COSMIC, December 2026, Framework Laptop 13 AMD):

- The function keys fail not only after login but also in the middle of a session.
- In one case `cosmic-settings-daemon` was not running at all when the keys had stopped working.
- The workaround that restarts the daemon with `nohup` and then runs `pkill -x cosmic-panel` has two side effects today: the restarted daemon is not supervised (if it dies, nothing restarts it), and `cosmic-session` no longer restarts a stopped panel, so the desktop stays without panel.

A stop-gap that restarts only the daemon, as a transient systemd user unit with `Restart=on-failure`, and logs the events before each failure: https://github.com/peddanet/cosmic-watchdog

I will add the event logs here once the cause is visible in them.

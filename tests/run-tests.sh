#!/usr/bin/env bash
# Tests for cosmic-watchdog.sh.
#
# The tests never touch the real desktop: they run the watchdog with its own
# HOME, XDG directories and runtime directory in a temporary folder, with fake
# session processes under different names (cwtest-comp, cwtest-panel,
# cwtest-csd) and fake systemd-run/systemctl/journalctl/pactl/udevadm/wpctl/
# notify-send in front of PATH. Every wait has a time limit. Only processes
# started by this script are stopped, by PID or process group.
#
# Run as normal user: tests/run-tests.sh   (exit 0 = all passed)
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/cosmic-watchdog.sh"
[[ "$(id -u)" -ne 0 ]] || { echo "✘ run-tests.sh: run as normal user" >&2; exit 2; }

T="$(mktemp -d)"
FAKE="$T/bin"
mkdir -p "$FAKE" "$T/home" "$T/run" "$T/state" "$T/config/cosmic/com.system76.CosmicComp/v1"
chmod 700 "$T/run"

export HOME="$T/home" XDG_RUNTIME_DIR="$T/run" XDG_STATE_HOME="$T/state" XDG_CONFIG_HOME="$T/config"
export PATH="$FAKE:$PATH"
export CW_POLL_SECONDS=1 CW_AUTOSTART_PAUSE=3 CW_AUTOSTART_AFTER=2
export CW_COMP_NAME=cwtest-comp CW_PANEL_NAME=cwtest-panel CW_ENV_SOURCES=cwtest-panel
export CW_DAEMON_BIN="$FAKE/cwtest-csd" CW_DAEMON_PATTERN='(^|/)cwtest-csd( |$)'
unset WAYLAND_DISPLAY DISPLAY

LOG_DIR="$XDG_STATE_HOME/cosmic-watchdog/logs"
TOUCHPAD="$XDG_CONFIG_HOME/cosmic/com.system76.CosmicComp/v1/input_touchpad_override"

# --- fakes -------------------------------------------------------------------
cat >"$FAKE/journalctl" <<'EOF'
#!/bin/bash
# user journal follower: a burst of 20 lines that differ only in time stamp and
# pointer, one other line, a burst of 5, then silence; kernel follower: silence
case " $* " in
    *"--user"*" -f "*)
        sleep 1
        for i in $(seq 1 20); do
            echo "2026-12-12T18:04:0$((i % 10))+01:00 host cosmic-comp[4819]: Failed to render texture 0x5950$((1000 + i))cafe, import for wrong devices"
        done
        echo "2026-12-12T18:04:10+01:00 host cosmic-comp[4819]: an other message"
        for i in $(seq 1 5); do
            echo "2026-12-12T18:04:1$i+01:00 host cosmic-panel[77]: burst two 0x$((2000 + i))beef"
        done
        exec sleep 600 ;;
    *" -f "*) exec sleep 600 ;;
    *) echo "fake journal line" ;;
esac
EOF
cat >"$FAKE/pactl" <<'EOF'
#!/bin/sh
case "$1" in subscribe) exec sleep 600 ;; *) echo "fake-sink" ;; esac
EOF
printf '#!/bin/sh\nexec sleep 600\n' >"$FAKE/udevadm"
printf '#!/bin/sh\necho "fake wpctl"\n' >"$FAKE/wpctl"
cat >"$FAKE/notify-send" <<'EOF'
#!/bin/sh
echo "$*" >>"$HOME/notify.calls"
EOF
printf '#!/bin/sh\nexit 0\n' >"$FAKE/systemctl"
cat >"$FAKE/systemd-run" <<'EOF'
#!/bin/bash
# records the call and starts the last argument; a waiting parent reaps it
echo "systemd-run $*" >>"$HOME/systemd-run.calls"
# the reaper gets the binary through the environment, so its own command line
# does not match the daemon pattern
CW_BIN="${*: -1}" setsid bash -c '"$CW_BIN" & wait' >/dev/null 2>&1 &
EOF
printf '#!/bin/bash\nwhile sleep 1; do :; done\n' >"$FAKE/cwtest-csd"
cp "$(command -v sleep)" "$FAKE/cwtest-comp"
cp "$(command -v sleep)" "$FAKE/cwtest-panel"
chmod +x "$FAKE"/*

PASSED=0; FAILED=0
pass() { PASSED=$((PASSED + 1)); printf '  ✔ PASS  %s\n' "$*"; }
fail() { FAILED=$((FAILED + 1)); printf '  ✘ FAIL  %s\n' "$*"; }

# wait_for SECONDS COMMAND... - poll every 0.2 s until COMMAND succeeds
wait_for() {
    local limit=$(( $1 * 5 )) i; shift
    for (( i = 0; i < limit; i++ )); do "$@" && return 0; sleep 0.2; done
    return 1
}
log_has() { grep -q -- "$1" "$LOG_DIR"/*.log 2>/dev/null; }
csd_pid() { pgrep -u "$(id -u)" -f "$CW_DAEMON_PATTERN" | paste -sd, -; }
has_csd() { [[ -n "$(csd_pid)" ]]; }

WPID=""; COMP=""; PANEL=""
cleanup() {
    [[ -n "$WPID" ]] && kill -TERM -- "-$WPID" 2>/dev/null
    [[ -n "$COMP" ]] && kill "$COMP" 2>/dev/null
    [[ -n "$PANEL" ]] && kill "$PANEL" 2>/dev/null
    local p; for p in $(csd_pid | tr , ' '); do kill "$p" 2>/dev/null; done
    sleep 0.5
    rm -rf "$T"
}
trap cleanup EXIT

echo "══ cosmic-watchdog tests ══"

# --- session and watchdog start -----------------------------------------------
"$FAKE/cwtest-comp" 600 & COMP=$!
WAYLAND_DISPLAY=wayland-test "$FAKE/cwtest-panel" 600 & PANEL=$!
setsid "$SCRIPT" run & WPID=$!

if wait_for 5 log_has "start cosmic-watchdog"; then pass "watchdog starts and logs"; else fail "watchdog start"; fi

if "$SCRIPT" run 2>/dev/null; then fail "second instance was not refused"; else pass "second instance refused (lock)"; fi

# --- follower command lines do not contain literal session process names ------
if pgrep -g "$WPID" -a | grep -qE 'cosmic-settings-daemon([^\[]|$)|cosmic-panel([^\[]|$)'; then
    fail "a follower command line contains a literal process name (pkill -f would hit it)"
else
    pass "follower command lines are safe against pkill -f"
fi

# --- repeated journal lines are written once plus a count --------------------------
if wait_for 8 log_has "burst two 0x"; then
    n_texture="$(grep -c 'Failed to render texture' "$LOG_DIR"/*.log)"
    if [[ "$n_texture" == 1 ]]; then pass "burst of 20 equal lines written once"; else fail "burst written $n_texture times"; fi
    if log_has "previous line repeated 19 more times"; then pass "repeat count 19 written"; else fail "repeat count 19 missing"; fi
    if log_has "an other message"; then pass "different line after a burst kept"; else fail "different line lost"; fi
    if wait_for 5 log_has "previous line repeated 4 more times"; then
        pass "repeat count written after 2 s of silence"
    else
        fail "repeat count after silence missing"
    fi
else
    fail "journal lines not logged"
fi

# --- daemon missing: automatic start with the session environment ------------
if wait_for 10 has_csd; then pass "missing daemon started automatically"; else fail "no automatic daemon start"; fi
if grep -q -- '--setenv=WAYLAND_DISPLAY=wayland-test' "$HOME/systemd-run.calls" 2>/dev/null; then
    pass "daemon gets WAYLAND_DISPLAY of a session process"
else
    fail "WAYLAND_DISPLAY not passed to systemd-run"
fi
if grep -q -- '--property=Restart=on-failure' "$HOME/systemd-run.calls" 2>/dev/null; then
    pass "daemon unit has Restart=on-failure"
else
    fail "Restart=on-failure missing"
fi

# --- daemon dies: started again after the pause ---------------------------------
old="$(csd_pid)"
kill "$old" 2>/dev/null
# shellcheck disable=SC2016  # expanded by the inner bash
if wait_for 12 bash -c 'p="$(pgrep -u "$(id -u)" -f "$CW_DAEMON_PATTERN" | head -n1)"; [[ -n "$p" && "$p" != "$1" ]]' _ "$old"; then
    pass "daemon started again after it died"
else
    fail "daemon not started again after it died"
fi

# --- touchpad ForceDisable is reset to None -------------------------------------
printf 'ForceDisable' >"$TOUCHPAD"
if wait_for 6 grep -qx 'None' "$TOUCHPAD"; then pass "touchpad ForceDisable reset to None"; else fail "touchpad not reset"; fi
# shellcheck disable=SC2016  # expanded by the inner bash
if wait_for 3 bash -c 'ls "$1"/*touchpad-forcedisable.txt >/dev/null 2>&1' _ "$XDG_STATE_HOME/cosmic-watchdog/snapshots"; then
    pass "snapshot written for ForceDisable"
else
    fail "no snapshot for ForceDisable"
fi

# --- fix-keys: marker, restart, notification -------------------------------------
before="$(csd_pid)"
if "$SCRIPT" fix-keys >/dev/null 2>&1; then pass "fix-keys exit code 0"; else fail "fix-keys exit code"; fi
after="$(csd_pid)"
if [[ -n "$after" && "$after" != "$before" ]]; then pass "fix-keys replaced the daemon ($before -> $after)"; else fail "fix-keys did not replace the daemon"; fi
if [[ "$after" != *,* ]]; then pass "exactly one daemon after fix-keys"; else fail "more than one daemon after fix-keys: $after"; fi
if log_has "\[MARKER\] function keys reported broken"; then pass "fix-keys marker logged"; else fail "fix-keys marker missing"; fi
if grep -q "Function key fix: done" "$HOME/notify.calls" 2>/dev/null; then pass "fix-keys desktop notice"; else fail "fix-keys notice missing"; fi

# --- no automatic start while fix-keys runs (flag file) -----------------------------
for p in $(csd_pid | tr , ' '); do kill "$p" 2>/dev/null; done
touch "$XDG_RUNTIME_DIR/cosmic-watchdog.fixing"
sleep 5
if has_csd; then fail "daemon started although fix-keys flag was set"; else pass "no automatic start while fix-keys runs"; fi
rm -f "$XDG_RUNTIME_DIR/cosmic-watchdog.fixing"
if wait_for 10 has_csd; then pass "automatic start resumes after fix-keys"; else fail "no automatic start after the flag was removed"; fi

# --- the panel is never touched ------------------------------------------------------
if kill -0 "$PANEL" 2>/dev/null; then pass "panel process untouched"; else fail "panel process was stopped"; fi

# --- status ---------------------------------------------------------------------------
if "$SCRIPT" status | grep -q '^--- last 15 watchdog lines'; then pass "status shows watchdog lines separately"; else fail "status sections missing"; fi
if "$SCRIPT" status | grep -q '^fix-keys today: 1$'; then pass "status counts fix-keys runs"; else fail "status fix-keys count"; fi

# --- stop: no process left in the watchdog's process group ----------------------------
kill -TERM "$WPID"
# shellcheck disable=SC2016  # expanded by the inner bash
if wait_for 5 bash -c '! pgrep -g "$1" >/dev/null' _ "$WPID"; then pass "stop leaves no process behind"; else fail "processes left after stop"; fi
WPID=""

echo "── result: $PASSED passed, $FAILED failed"
[[ "$FAILED" -eq 0 ]]

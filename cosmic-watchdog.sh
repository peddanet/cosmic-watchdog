#!/usr/bin/env bash
# cosmic-watchdog.sh - session watchdog for COSMIC on Pop!_OS 24.04
#
# Source: https://github.com/peddanet/cosmic-watchdog  (MIT license)
#
# Subcommand "run" (started by the systemd user service cosmic-watchdog.service):
#   1. Touchpad: polls COSMIC's touchpad override file. If it says "ForceDisable",
#      it takes a snapshot of the system state and resets the file to "None",
#      which turns the touchpad back on.
#   2. Function keys: if cosmic-settings-daemon is missing for AUTOSTART_AFTER
#      polls while cosmic-comp runs, it takes a snapshot and starts the daemon
#      again as a supervised transient systemd user unit (Restart=on-failure),
#      at most once per AUTOSTART_PAUSE seconds. cosmic-panel is never touched:
#      starting and stopping the panel is left to sni-watchdog (one owner per process).
#   3. Event log: kernel messages about input/USB/HID/suspend, COSMIC and audio
#      messages of the user journal, udev add/remove of input and USB devices,
#      audio sink/server changes (pactl subscribe), PID changes of
#      cosmic-settings-daemon and cosmic-panel. A follower that dies (for
#      example killed by "pkill -f") is restarted.
#
# Subcommand "fix-keys" (bind it to a COSMIC custom shortcut): writes a marker
# "function keys reported broken" plus a snapshot, stops cosmic-settings-daemon
# (exact match only) and starts it again as a supervised systemd user unit
# (workaround for pop-os/cosmic-settings-daemon#193). cosmic-panel is not touched.
#
# Run as NORMAL USER only: all watched processes and files belong to the user
# session; nothing here needs root.
#
# Logs:      ${XDG_STATE_HOME:-~/.local/state}/cosmic-watchdog/logs/YYYY-MM-DD.log
# Snapshots: ${XDG_STATE_HOME:-~/.local/state}/cosmic-watchdog/snapshots/

set -u
shopt -s extglob

VERSION="1.2.0"
NAME="cosmic-watchdog"

state_home="${XDG_STATE_HOME:-}"
[[ "$state_home" == /* ]] || state_home="$HOME/.local/state"
config_home="${XDG_CONFIG_HOME:-}"
[[ "$config_home" == /* ]] || config_home="$HOME/.config"

STATE_DIR="$state_home/$NAME"
LOG_DIR="$STATE_DIR/logs"
SNAP_DIR="$STATE_DIR/snapshots"
TOUCHPAD_FILE="$config_home/cosmic/com.system76.CosmicComp/v1/input_touchpad_override"
POLL_SECONDS="${CW_POLL_SECONDS:-2}"
LOG_KEEP_DAYS="${CW_LOG_KEEP_DAYS:-60}"
AUTOSTART="${CW_AUTOSTART_DAEMON:-yes}"
AUTOSTART_AFTER="${CW_AUTOSTART_AFTER:-3}"      # polls without daemon before a start
AUTOSTART_PAUSE="${CW_AUTOSTART_PAUSE:-60}"     # seconds between two automatic starts
DAEMON_BIN="${CW_DAEMON_BIN:-/usr/bin/cosmic-settings-daemon}"
DAEMON_PATTERN="${CW_DAEMON_PATTERN:-(^|/)cosmic-settings-daemon( |$)}"
COMP_NAME="${CW_COMP_NAME:-cosmic-comp}"
PANEL_NAME="${CW_PANEL_NAME:-cosmic-panel}"
# Processes whose environment is copied for a daemon start. pgrep -x compares
# at most 15 characters of the process name, so only names up to 15 characters.
ENV_SOURCES="${CW_ENV_SOURCES:-cosmic-panel cosmic-osd cosmic-bg cosmic-idle cosmic-launcher cosmic-files}"
UID_NOW="$(id -u)"
# set by fix-keys while it replaces the daemon; "run" does not start a daemon meanwhile
FIXING_FLAG="${XDG_RUNTIME_DIR:-/tmp}/$NAME.fixing"
# Session variables the daemon needs; copied from a running session process.
SESSION_VARS="WAYLAND_DISPLAY DISPLAY DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR XDG_CURRENT_DESKTOP XDG_SESSION_TYPE XDG_SESSION_DESKTOP XDG_SESSION_ID"

die() { printf '✘ %s: %s\n' "$NAME" "$*" >&2; exit 1; }

# log TAG MESSAGE - one plain-text line into today's log file (bash builtin time, no fork)
log() {
    local tag="$1"; shift
    local day stamp
    printf -v day '%(%F)T' -1
    printf -v stamp '%(%F %T)T' -1
    printf '%s [%s] %s\n' "$stamp" "$tag" "$*" >> "$LOG_DIR/$day.log"
}

# snapshot REASON - write the current state into one file, path in $SNAP_FILE
snapshot() {
    local reason="$1" stamp
    printf -v stamp '%(%F_%H-%M-%S)T' -1
    SNAP_FILE="$SNAP_DIR/${stamp}_${reason}.txt"
    {
        echo "=== $NAME $VERSION snapshot: $reason"
        echo "=== date";             date --iso-8601=seconds
        echo "=== kernel";           uname -r
        echo "=== cosmic processes"; pgrep -af 'cosmic-' || echo "(none)"
        echo "=== transient daemon units"; systemctl --user list-units --all --no-pager 'cw-csd-*' 2>&1 || true
        echo "=== touchpad override"; cat "$TOUCHPAD_FILE" 2>/dev/null || echo "(file missing)"; echo
        echo "=== default sink";     timeout 5 pactl get-default-sink 2>&1 || true
        echo "=== wpctl status";     timeout 5 wpctl status 2>&1 | head -n 80 || true
        echo "=== input devices";    grep -E '^(N|H):' /proc/bus/input/devices 2>&1 || true
        echo "=== kernel log (last 60)"; timeout 5 journalctl -k -n 60 --no-pager -o short-iso 2>&1 || true
        echo "=== user journal (last 100)"; timeout 5 journalctl --user -n 100 --no-pager -o short-iso 2>&1 || true
    } > "$SNAP_FILE" 2>&1
}

# log_lines TAG - read lines from stdin and log them; a burst of lines that
# differ only in their leading timestamp and in hex numbers (pointers) is
# written once, followed by "(previous line repeated N more times)" after
# 2 s of silence or when a different line arrives
log_lines() {
    local tag="$1" line key last_key="" repeats=0 rc
    while true; do
        if IFS= read -r -t 2 line; then
            key="${line#* }"
            key="${key//0x+([0-9a-fA-F])/0x}"
            if [[ -n "$last_key" && "$key" == "$last_key" ]]; then
                repeats=$((repeats + 1))
                continue
            fi
            (( repeats > 0 )) && log "$tag" "(previous line repeated $repeats more times)"
            repeats=0
            last_key="$key"
            log "$tag" "$line"
        else
            rc=$?
            if (( repeats > 0 )); then
                log "$tag" "(previous line repeated $repeats more times)"
                repeats=0
            fi
            last_key=""
            (( rc > 128 )) && continue   # timeout: keep reading
            break                        # end of input
        fi
    done
}

# --- followers --------------------------------------------------------------
# The grep patterns avoid the literal process names ("daemo[n]" instead of
# "daemon"), so "pkill -f cosmic-settings-daemon" in other scripts does not
# match and kill the follower.

follow_kernel() {
    journalctl -k -f -n 0 -o short-iso 2>&1 |
        grep --line-buffered -iE 'usb|xhci|ucsi|hid|i2c|input|touchpad|PM: |suspend|resume|insufficient permissions' |
        log_lines kernel
    log kernel "follower ended"
}

follow_session() {
    journalctl --user -f -n 0 -o short-iso 2>&1 |
        grep --line-buffered -iE 'cosmic-settings-daemo[n]|cosmic-com[p]|cosmic-pane[l]|wireplumbe[r]|pipewir[e]|cw-csd-' |
        log_lines session
    log session "follower ended"
}

follow_audio() {
    pactl subscribe 2>&1 |
        grep --line-buffered -E "on (sink|server|card) " |
        while IFS= read -r line; do
            if [[ "$line" == *"on server"* ]]; then
                log audio "$line; default sink: $(timeout 5 pactl get-default-sink 2>&1)"
            else
                log audio "$line"
            fi
        done
    log audio "follower ended"
}

follow_udev() {
    udevadm monitor --udev --subsystem-match=input --subsystem-match=usb --subsystem-match=hid 2>&1 |
        while IFS= read -r line; do log udev "$line"; done
    log udev "follower ended"
}

declare -A FOLLOWER_PID=()
declare -A FOLLOWER_START=()

start_follower() {
    local name="$1" now
    printf -v now '%(%s)T' -1
    "follow_$name" &
    FOLLOWER_PID[$name]=$!
    FOLLOWER_START[$name]=$now
}

# restart followers that died; at most once per 30 s each
check_followers() {
    local name now
    printf -v now '%(%s)T' -1
    for name in "${!FOLLOWER_PID[@]}"; do
        if ! kill -0 "${FOLLOWER_PID[$name]}" 2>/dev/null; then
            if (( now - FOLLOWER_START[$name] >= 30 )); then
                log watchdog "follower '$name' died - restarting"
                start_follower "$name"
            fi
        fi
    done
}

# --- cosmic-settings-daemon --------------------------------------------------

# only processes of the current user (the login screen runs its own session processes)
daemon_pids() { pgrep -u "$UID_NOW" -f "$DAEMON_PATTERN" | paste -sd, -; }

# session_env - print "--setenv=NAME=VALUE" lines taken from a running session process
session_env() {
    local name pid var line found=""
    for name in $ENV_SOURCES; do
        for pid in $(pgrep -u "$UID_NOW" -x "$name"); do
            if tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null | grep -q '^WAYLAND_DISPLAY='; then
                found="$pid"; break 2
            fi
        done
    done
    if [[ -n "$found" ]]; then
        for var in $SESSION_VARS; do
            line="$(tr '\0' '\n' < "/proc/$found/environ" 2>/dev/null | grep -m1 "^$var=")" || continue
            printf -- '--setenv=%s\n' "$line"
        done
        echo "#source=$name($found)"
        return 0
    fi
    # fallback: Wayland socket in the runtime directory, default bus address
    local rt="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" sock
    sock="$(find "$rt" -maxdepth 1 -type s -name 'wayland-*' -printf '%f\n' 2>/dev/null | sort | head -n1)"
    [[ -n "$sock" ]] || return 1
    printf -- '--setenv=WAYLAND_DISPLAY=%s\n' "$sock"
    printf -- '--setenv=XDG_RUNTIME_DIR=%s\n' "$rt"
    printf -- '--setenv=DBUS_SESSION_BUS_ADDRESS=unix:path=%s/bus\n' "$rt"
    printf -- '--setenv=XDG_CURRENT_DESKTOP=COSMIC\n'
    echo "#source=socket($sock)"
}

# start_daemon REASON - start cosmic-settings-daemon as a supervised transient user unit
start_daemon() {
    local reason="$1" envlines=() src unit stamp
    mapfile -t envlines < <(session_env) || true
    if (( ${#envlines[@]} == 0 )); then
        log daemon "cannot start ($reason): no session environment found"
        return 1
    fi
    src="${envlines[-1]#\#source=}"
    unset 'envlines[-1]'
    printf -v stamp '%(%Y%m%d-%H%M%S)T' -1
    unit="cw-csd-$stamp"
    if systemd-run --user --quiet --collect --unit="$unit" \
            --property=Restart=on-failure --property=RestartSec=2 \
            "${envlines[@]}" "$DAEMON_BIN"; then
        log daemon "started $DAEMON_BIN as unit $unit ($reason; environment from $src)"
        return 0
    fi
    log daemon "ERROR: systemd-run failed for $unit ($reason)"
    return 1
}

# stop_daemon - stop transient units of earlier starts, then remaining daemon processes (exact match)
stop_daemon() {
    local u
    for u in $(systemctl --user list-units --all --plain --no-legend 'cw-csd-*' 2>/dev/null | awk '{print $1}'); do
        systemctl --user stop "$u" 2>/dev/null && log daemon "stopped unit $u"
    done
    if [[ -n "$(daemon_pids)" ]]; then
        log daemon "terminating cosmic-settings-daemon pid $(daemon_pids)"
        pkill -TERM -u "$UID_NOW" -f "$DAEMON_PATTERN" 2>/dev/null || true
        local i
        for i in 1 2 3 4 5 6 7 8 9 10; do
            [[ -z "$(daemon_pids)" ]] && return 0
            sleep 0.5; : "$i"
        done
        log daemon "still running after 5 s - sending SIGKILL"
        pkill -KILL -u "$UID_NOW" -f "$DAEMON_PATTERN" 2>/dev/null || true
    fi
}

# wait_daemon - wait up to 10 s for a daemon PID; print it
wait_daemon() {
    local i p
    for i in $(seq 1 20); do
        p="$(daemon_pids)"
        [[ -n "$p" ]] && { echo "$p"; return 0; }
        sleep 0.5; : "$i"
    done
    return 1
}

# fixing_active NOW - true while fix-keys runs (flag file younger than 30 s)
fixing_active() {
    local mtime
    mtime="$(stat -c %Y "$FIXING_FLAG" 2>/dev/null)" || return 1
    (( $1 - mtime < 30 ))
}

cleanup_old_logs() {
    find "$LOG_DIR" -maxdepth 1 -type f -name '*.log' -mtime +"$LOG_KEEP_DAYS" -delete 2>/dev/null || true
}

cmd_run() {
    mkdir -p "$LOG_DIR" "$SNAP_DIR" || die "cannot create $STATE_DIR"
    [[ "$UID_NOW" -ne 0 ]] || die "run as normal user, not as root"

    local lock="${XDG_RUNTIME_DIR:-/tmp}/$NAME.lock"
    exec 9>"$lock" || die "cannot open lock $lock"
    flock -n 9 || die "already running (lock $lock)"

    trap 'trap - TERM INT; log watchdog "stopping"; kill 0 2>/dev/null; exit 0' TERM INT

    log watchdog "start $NAME $VERSION (pid $$, poll ${POLL_SECONDS}s, daemon autostart: $AUTOSTART)"
    cleanup_old_logs

    if ! id -nG | grep -qwE 'adm|systemd-journal'; then
        log watchdog "note: user is not in group adm/systemd-journal - kernel messages may be missing"
    fi
    start_follower kernel
    start_follower session
    if command -v pactl >/dev/null; then start_follower audio
    else log watchdog "note: pactl missing - audio events not logged"; fi
    if command -v udevadm >/dev/null; then start_follower udev
    else log watchdog "note: udevadm missing - device add/remove not logged"; fi

    local last_tp="" last_daemon="(start)" last_panel="(start)" tp daemon panel day last_day=""
    local missing=0 last_autostart=0 now
    while true; do
        printf -v now '%(%s)T' -1

        # touchpad override
        tp="$(cat "$TOUCHPAD_FILE" 2>/dev/null || echo '(missing)')"
        tp="${tp//[[:space:]]/}"
        if [[ "$tp" != "$last_tp" ]]; then
            log touchpad "override file: '${last_tp:-?}' -> '$tp'"
            last_tp="$tp"
        fi
        if [[ "$tp" == "ForceDisable" ]]; then
            snapshot touchpad-forcedisable
            log touchpad "ForceDisable found - snapshot $SNAP_FILE"
            if printf 'None' > "$TOUCHPAD_FILE"; then
                log touchpad "reset to None (touchpad on again)"
                last_tp="None"
            else
                log touchpad "ERROR: could not write $TOUCHPAD_FILE"
            fi
        fi

        # session processes that matter for the function keys
        daemon="$(daemon_pids)"
        panel="$(pgrep -u "$UID_NOW" -x "$PANEL_NAME" | paste -sd, -)"
        if [[ "$daemon" != "$last_daemon" ]]; then
            log process "cosmic-settings-daemon pid: '${last_daemon:-none}' -> '${daemon:-none}'"
            last_daemon="$daemon"
        fi
        if [[ "$panel" != "$last_panel" ]]; then
            log process "cosmic-panel pid: '${last_panel:-none}' -> '${panel:-none}'"
            last_panel="$panel"
        fi

        if [[ "$daemon" == *,* ]]; then
            log daemon "WARNING: more than one cosmic-settings-daemon runs: $daemon"
        fi

        # missing daemon: start it again (only inside a running COSMIC session,
        # not while fix-keys is replacing it)
        if fixing_active "$now"; then
            missing=0
        elif [[ -z "$daemon" ]] && pgrep -u "$UID_NOW" -x "$COMP_NAME" >/dev/null; then
            missing=$((missing + 1))
            if [[ "$AUTOSTART" == "yes" ]] && (( missing >= AUTOSTART_AFTER )) \
                    && (( now - last_autostart >= AUTOSTART_PAUSE )); then
                log daemon "cosmic-settings-daemon missing for $missing polls"
                start_daemon "missing" || true
                snapshot daemon-missing
                log daemon "snapshot $SNAP_FILE"
                last_autostart=$now
                missing=0
            fi
        else
            missing=0
        fi

        check_followers

        printf -v day '%(%F)T' -1
        if [[ "$day" != "$last_day" ]]; then cleanup_old_logs; last_day="$day"; fi

        sleep "$POLL_SECONDS"
    done
}

cmd_fix_keys() {
    mkdir -p "$LOG_DIR" "$SNAP_DIR" || die "cannot create $STATE_DIR"
    [[ "$UID_NOW" -ne 0 ]] || die "run as normal user, not as root"
    touch "$FIXING_FLAG"
    snapshot fix-keys
    log MARKER "function keys reported broken - daemon pid '$(daemon_pids)' - snapshot $SNAP_FILE"
    stop_daemon
    local rc=0 pid
    start_daemon "fix-keys" || rc=1
    if pid="$(wait_daemon)"; then
        log MARKER "cosmic-settings-daemon running again, pid $pid"
    else
        log MARKER "cosmic-settings-daemon did not start within 10 s"
        rc=1
    fi
    rm -f "$FIXING_FLAG"
    local result="done"
    [[ $rc -eq 0 ]] || result="FAILED, see log"
    command -v notify-send >/dev/null && notify-send "$NAME" "Function key fix: $result" 2>/dev/null
    return "$rc"
}

cmd_status() {
    local today markers
    printf -v today '%(%F)T' -1
    markers="$(grep -c '\[MARKER\] function keys reported broken' "$LOG_DIR/$today.log" 2>/dev/null)" || true
    echo "$NAME $VERSION"
    echo "log dir:       $LOG_DIR"
    echo "snapshots:     $(find "$SNAP_DIR" -maxdepth 1 -type f 2>/dev/null | wc -l)"
    echo "touchpad file: $(cat "$TOUCHPAD_FILE" 2>/dev/null || echo '(missing)')"
    echo "daemon pid:    $(daemon_pids)"
    echo "fix-keys today: ${markers:-0}"
    if [[ ! -f "$LOG_DIR/$today.log" ]]; then
        echo "(no log today)"
        return 0
    fi
    echo "--- last 15 watchdog lines of $LOG_DIR/$today.log"
    grep -E '^[^ ]+ [^ ]+ \[(watchdog|daemon|process|touchpad|MARKER)\]' "$LOG_DIR/$today.log" | tail -n 15
    echo "--- last 15 event lines (journal, kernel, udev, audio)"
    grep -E '^[^ ]+ [^ ]+ \[(session|kernel|udev|audio)\]' "$LOG_DIR/$today.log" | tail -n 15
}

case "${1:-}" in
    run)       cmd_run ;;
    fix-keys)  cmd_fix_keys ;;
    snapshot)  mkdir -p "$SNAP_DIR" && snapshot manual && echo "$SNAP_FILE" ;;
    status)    cmd_status ;;
    --version) echo "$NAME $VERSION" ;;
    *) echo "usage: $NAME run|fix-keys|snapshot|status|--version" >&2; exit 2 ;;
esac

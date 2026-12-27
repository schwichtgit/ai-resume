#!/bin/sh
# health-watchdog.sh -- start this site's containers when they are stopped.
#
# For hosts without systemd (the production router runs OpenWrt): podman has no
# daemon, so nothing starts "restart: always" containers after a reboot or a
# power cut. Run from cron, one line per site:
#
#   */5 * * * * AI_RESUME_DIR=/mnt/configs/ai-resume-frank AI_RESUME_PREFIX=frank-ai-resume /mnt/configs/ai-resume-frank/health-watchdog.sh
#
# It only ever runs "podman start" on containers that exist. It never creates,
# recreates, pulls, restarts or removes one: a missing or unhealthy container
# is logged and left alone.
#
# Pause:  touch "$AI_RESUME_DIR/.watchdog-paused"    (rm it to resume)
# Log:    syslog, tag ai-resume-watchdog; silent when all is well
# Exit:   0 all running, paused, or another run is active; 1 something is not
#         running; 2 bad configuration
#
# POSIX sh for busybox ash: no bashisms, no GNU options.

set -u

# cron's PATH is minimal.
PATH="${PATH:-/usr/bin:/bin}:/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/bin"
export PATH

PREFIX="${AI_RESUME_PREFIX:-}"
DIR="${AI_RESUME_DIR:-}"
CALL_TIMEOUT="${AI_RESUME_CALL_TIMEOUT:-15}"   # podman ps, one health check
START_TIMEOUT="${AI_RESUME_START_TIMEOUT:-30}" # podman start
SETTLE="${AI_RESUME_SETTLE:-15}"               # second look before acting
HEALTH_WAIT="${AI_RESUME_HEALTH_WAIT:-40}"     # memvid and api, each
RUN_DIR="${AI_RESUME_RUN_DIR:-/tmp}"           # tmpfs on OpenWrt

LOCK="$RUN_DIR/$PREFIX-watchdog.lock"
LAST="$RUN_DIR/$PREFIX-watchdog.last"

log() {
    if command -v logger >/dev/null 2>&1; then
        logger -t ai-resume-watchdog -p daemon.notice "$PREFIX: $*"
        [ ! -t 2 ] || echo "$PREFIX: $*" >&2
    else
        echo "ai-resume-watchdog: $PREFIX: $*" >&2
    fi
}

# Not every busybox has timeout(1). The watcher's output goes to /dev/null, or
# a caller's $(...) would wait for its sleep.
bounded() { # <seconds> <command...>
    b_secs="$1"
    shift
    "$@" &
    b_pid=$!
    (
        sleep "$b_secs"
        kill "$b_pid"
        sleep 3
        kill -9 "$b_pid"
    ) >/dev/null 2>&1 &
    b_watch=$!
    wait "$b_pid"
    b_rc=$?
    kill "$b_watch" 2>/dev/null
    wait "$b_watch" 2>/dev/null
    return "$b_rc"
}

# Uptime, not the clock: a router without a battery clock jumps at NTP sync.
now() {
    if [ -r /proc/uptime ]; then
        cut -d. -f1 /proc/uptime
    else
        date +%s
    fi
}

if [ -z "$PREFIX" ] || [ -z "$DIR" ]; then
    log "AI_RESUME_PREFIX and AI_RESUME_DIR must be set"
    exit 2
fi
if [ ! -d "$DIR" ]; then
    log "no such directory: $DIR"
    exit 2
fi
[ ! -e "$DIR/.watchdog-paused" ] || exit 0

# --- one run at a time ------------------------------------------------------

lock_is_held() {
    l_pid="$(cat "$LOCK/pid" 2>/dev/null)"
    if [ -z "$l_pid" ]; then
        sleep 1 # its owner may be about to write the pid
        l_pid="$(cat "$LOCK/pid" 2>/dev/null)"
    fi
    [ -n "$l_pid" ] || return 1
    kill -0 "$l_pid" 2>/dev/null || return 1
    # Alive, but after a reboot the number can belong to another program.
    [ ! -r "/proc/$l_pid/cmdline" ] || grep -q health-watchdog "/proc/$l_pid/cmdline"
}

unlock() {
    rm -f "$LOCK/pid"
    rmdir "$LOCK" 2>/dev/null
}

if ! mkdir "$LOCK" 2>/dev/null; then
    ! lock_is_held || exit 0
    unlock
    if ! mkdir "$LOCK" 2>/dev/null; then
        log "cannot create $LOCK"
        exit 1
    fi
fi
echo "$$" >"$LOCK/pid"
trap unlock EXIT
trap 'exit 1' HUP INT TERM

# --- containers -------------------------------------------------------------

LIST=""
read_list() {
    LIST="$(bounded "$CALL_TIMEOUT" podman ps -a --format '{{.Names}}|{{.State}}|{{.Status}}' 2>/dev/null)" && return 0
    log "podman ps failed or took longer than ${CALL_TIMEOUT}s"
    return 1
}

field() { # <name> <2 state | 3 status>; exact name, empty when missing
    printf '%s\n' "$LIST" | awk -F'|' -v n="$1" -v f="$2" '$1 == n { print $f; exit }'
}

startable() { # <state>
    case "$1" in
        exited | stopped | created | configured | initialized) return 0 ;;
        *) return 1 ;;
    esac
}

any_startable() {
    for a_c in $CONTAINERS; do
        ! startable "$(field "$a_c" 2)" || return 0
    done
    return 1
}

# podman schedules health checks with systemd timers, so without systemd the
# status never changes by itself: run the check here.
wait_healthy() { # <name>
    w_end=$(($(now) + HEALTH_WAIT))
    while :; do
        bounded "$CALL_TIMEOUT" podman healthcheck run "$1" >/dev/null 2>&1
        case $? in
            0 | 125) return 0 ;; # 125: no health check defined
        esac
        [ "$(now)" -lt "$w_end" ] || return 1
        sleep 2
    done
}

CONTAINERS="$PREFIX-memvid $PREFIX-api $PREFIX-frontend"
failed=0
notes=""

read_list || exit 1

# A deploy stops containers just before it removes them. Look twice.
if any_startable; then
    sleep "$SETTLE"
    [ ! -e "$DIR/.watchdog-paused" ] || exit 0
    read_list || exit 1
fi

for c in $CONTAINERS; do
    state="$(field "$c" 2)"
    if startable "$state"; then
        if out="$(bounded "$START_TIMEOUT" podman start "$c" 2>&1)"; then
            log "started $c (was $state)"
            case "$c" in
                *-frontend) ;;
                *) wait_healthy "$c" || log "$c is not healthy ${HEALTH_WAIT}s after its start" ;;
            esac
        else
            log "could not start $c (was $state): $(printf '%s\n' "$out" | tail -n 1)"
            failed=1
        fi
        continue
    fi
    case "$state" in
        running)
            case "$(field "$c" 3)" in
                *"(unhealthy)"*) notes="$notes $c is running but unhealthy, left alone;" ;;
            esac
            ;;
        "")
            notes="$notes $c does not exist, a deploy must create it;"
            failed=1
            ;;
        *)
            notes="$notes $c is $state, left alone;"
            failed=1
            ;;
    esac
done

# What stays wrong is logged once, not every five minutes.
if [ "$notes" != "$(cat "$LAST" 2>/dev/null)" ]; then
    if [ -n "$notes" ]; then
        log "${notes# }"
        printf '%s\n' "$notes" >"$LAST"
    else
        rm -f "$LAST"
    fi
fi

exit "$failed"

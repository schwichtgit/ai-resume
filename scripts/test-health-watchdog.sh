#!/bin/sh
# Tests for deployment/health-watchdog.sh with a fake podman and logger.
#
# Usage: scripts/test-health-watchdog.sh
#   WATCHDOG_SHELL="busybox ash" scripts/test-health-watchdog.sh
#
# POSIX sh, so that it also runs in a busybox container.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/deployment/health-watchdog.sh"
SHELL_CMD="${WATCHDOG_SHELL:-sh}"
T="$(mktemp -d)" || exit 1
trap 'rm -rf "${T:?}"' EXIT
mkdir "$T/bin"
fails=0
count=0
n=0

# One file per container: "<state>|<status>". Optional <name>.nostart,
# <name>.sick (failing health check), <name>.nocheck; ps.hang, ps.fail, and
# vanish (the containers are gone at the second look).
cat >"$T/bin/podman" <<'P'
#!/bin/sh
case "$1" in
    ps)
        [ ! -e "$FAKE/ps.hang" ] || exec sleep 60
        [ ! -e "$FAKE/ps.fail" ] || exit 125
        if [ ! -e "$FAKE/vanish" ] || ! grep -q '^ps' "$FAKE/calls"; then
            for f in "$FAKE"/*.c; do
                [ ! -e "$f" ] || echo "$(basename "$f" .c)|$(cat "$f")"
            done
        fi
        echo "$*" >>"$FAKE/calls"
        ;;
    start)
        echo "$*" >>"$FAKE/calls"
        if [ -e "$FAKE/$2.nostart" ]; then
            echo "Error: unable to start container $2: no address" >&2
            exit 125
        fi
        echo "running|Up 1 second (starting)" >"$FAKE/$2.c"
        ;;
    healthcheck)
        echo "$*" >>"$FAKE/calls"
        [ ! -e "$FAKE/$3.nocheck" ] || exit 125
        [ ! -e "$FAKE/$3.sick" ] || exit 1
        ;;
    *) exit 64 ;;
esac
P
cat >"$T/bin/logger" <<'P'
#!/bin/sh
shift 4
echo "$*" >>"$FAKE/log"
P
chmod +x "$T/bin/podman" "$T/bin/logger"

reset() { # a new directory per case
    n=$((n + 1))
    FAKE="$T/$n/state"
    SITE="$T/$n/site"
    RUN="$T/$n/run"
    export FAKE
    mkdir -p "$FAKE" "$SITE" "$RUN"
    : >"$FAKE/calls"
    : >"$FAKE/log"
}
put() { echo "$2" >"$FAKE/$1.c"; }
all() { # <prefix> <line>
    for s in memvid api frontend; do put "$1-$s" "$2"; done
}
run() { # [prefix]
    # shellcheck disable=SC2086  # SHELL_CMD may be two words
    PATH="$T/bin:$PATH" AI_RESUME_DIR="$SITE" AI_RESUME_PREFIX="${1-ai-resume}" \
        AI_RESUME_RUN_DIR="$RUN" AI_RESUME_SETTLE=0 AI_RESUME_HEALTH_WAIT=1 \
        AI_RESUME_CALL_TIMEOUT=2 $SHELL_CMD "$SCRIPT" 2>"$FAKE/err"
    rc=$?
}
check() { # <what> <expected> <actual>
    count=$((count + 1))
    if [ "$2" = "$3" ]; then
        echo "ok   $1"
    else
        echo "FAIL $1"
        echo "     expected: $2"
        echo "     actual:   $3"
        fails=$((fails + 1))
    fi
}
starts() { grep '^start ' "$FAKE/calls" | cut -d' ' -f2 | tr '\n' ' '; }
log_has() { if grep -qF "$1" "$FAKE/log"; then echo yes; else echo no; fi; }
UP="running|Up 2 hours (healthy)"
DOWN="exited|Exited (0) 2 days ago"
ALL="ai-resume-memvid ai-resume-api ai-resume-frontend "

reset
all ai-resume "$UP"
run
check "all running: exit" 0 "$rc"
check "all running: starts nothing" "" "$(starts)"
check "all running: silent" "" "$(cat "$FAKE/log" "$FAKE/err")"
check "all running: leaves no files" "" "$(ls -A "$RUN")"

reset
all ai-resume "$DOWN"
run
check "all exited: exit" 0 "$rc"
check "all exited: order" "$ALL" "$(starts)"
check "all exited: logged" 3 "$(grep -c 'ai-resume: started' "$FAKE/log")"
check "all exited: waits for memvid and api only" 2 "$(grep -c '^healthcheck' "$FAKE/calls")"

reset
all ai-resume "$UP"
all frank-ai-resume "$DOWN"
run
check "other site down: exit, not touched" "0 " "$rc $(starts)"
run frank-ai-resume
check "own site down: only its own" "frank-ai-resume-memvid frank-ai-resume-api frank-ai-resume-frontend " "$(starts)"

reset
all frank-ai-resume "$UP"
run
check "only longer names exist: seen as missing" yes "$(log_has 'ai-resume-memvid does not exist')"

reset
all ai-resume "$UP"
rm "$FAKE/ai-resume-api.c"
run
check "missing: exit, starts nothing" "1 " "$rc $(starts)"
run
check "missing: logged once in two runs" 1 "$(grep -c 'ai-resume-api does not exist' "$FAKE/log")"
put ai-resume-api "$UP"
run
check "missing, then back: exit" 0 "$rc"
check "missing, then back: record gone" "" "$(ls -A "$RUN")"

reset
all ai-resume "$DOWN"
: >"$FAKE/ai-resume-api.nostart"
run
check "start fails: exit" 1 "$rc"
check "start fails: reason logged" yes "$(log_has 'could not start ai-resume-api (was exited): Error: unable to start')"
check "start fails: the others are tried" "$ALL" "$(starts)"

reset
all ai-resume "$DOWN"
: >"$FAKE/ai-resume-memvid.sick"
run
check "not healthy after start: goes on" "$ALL" "$(starts)"
check "not healthy after start: logged" yes "$(log_has 'ai-resume-memvid is not healthy')"

reset
all ai-resume "$DOWN"
: >"$FAKE/ai-resume-memvid.nocheck"
run
check "no health check defined: no complaint" no "$(log_has 'not healthy')"

reset
all ai-resume "$UP"
put ai-resume-api "running|Up 2 hours (unhealthy)"
run
check "unhealthy: exit, not restarted" "0 " "$rc $(starts)"
check "unhealthy: logged" yes "$(log_has 'ai-resume-api is running but unhealthy')"

reset
all ai-resume "$UP"
put ai-resume-api "paused|Paused"
run
check "podman-paused: left alone" "1 " "$rc $(starts)"

reset
all ai-resume "$DOWN"
: >"$SITE/.watchdog-paused"
run
check "pause file: exit, podman not called" "0 " "$rc $(cat "$FAKE/calls")"

reset
all ai-resume "$DOWN"
: >"$FAKE/vanish"
run
check "deploy removes them meanwhile: starts nothing" "" "$(starts)"

reset
all ai-resume "$DOWN"
mkdir "$RUN/ai-resume-watchdog.lock"
sh -c 'sleep 20; : health-watchdog' &
holder=$!
echo "$holder" >"$RUN/ai-resume-watchdog.lock/pid"
run
check "lock held: exit, podman not called" "0 " "$rc $(cat "$FAKE/calls")"
check "lock held: kept" "$holder" "$(cat "$RUN/ai-resume-watchdog.lock/pid")"
kill "$holder" 2>/dev/null
wait "$holder" 2>/dev/null
run
check "stale lock, dead pid: runs" "$ALL" "$(starts)"
check "stale lock: released afterwards" "" "$(ls -A "$RUN")"

reset
all ai-resume "$DOWN"
mkdir "$RUN/ai-resume-watchdog.lock"
run
check "stale lock, no pid: runs" "$ALL" "$(starts)"

if [ -r /proc/self/cmdline ]; then
    reset
    all ai-resume "$DOWN"
    mkdir "$RUN/ai-resume-watchdog.lock"
    # By path: busybox runs a plain "sleep" in a fork that keeps this script's
    # command line.
    /bin/sh -c 'sleep 20; :' &
    other=$!
    sleep 1
    echo "$other" >"$RUN/ai-resume-watchdog.lock/pid"
    run
    check "stale lock, pid of another program: runs" "$ALL" "$(starts)"
    kill "$other" 2>/dev/null
    wait "$other" 2>/dev/null
fi

reset
: >"$FAKE/ps.fail"
run
check "podman ps fails: exit, logged" "1 yes" "$rc $(log_has 'podman ps failed')"

reset
: >"$FAKE/ps.hang"
before="$(date +%s)"
run
took=$(($(date +%s) - before))
check "podman hangs: exit, logged" "1 yes" "$rc $(log_has 'podman ps failed')"
check "podman hangs: bounded" yes "$([ "$took" -lt 10 ] && echo yes || echo "no, ${took}s")"

reset
run ""
check "no prefix: exit" 2 "$rc"

echo
echo "$((count - fails)) of $count passed ($SHELL_CMD)"
[ "$fails" = 0 ]

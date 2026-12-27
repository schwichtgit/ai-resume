#!/usr/bin/env bash
# shellcheck shell=bash
# cpf-toolchain-cli.sh -- the toolchain commands of pins.sh. Sourced by
# pins.sh after cpf-tools.sh; never executed directly. The stamp and the sync
# steps are described in cpf-toolchain.sh.
#
#   pins.sh status [--json]     0 current (or nothing to sync), 1 stale
#                               (prints what changed and the command),
#                               3 a sync is running
#   pins.sh ensure [--background]
#                               sync when stale: take the per-worktree
#                               lock, run the sync steps, then the full pin
#                               check, then write the stamp and record HEAD
#                               as synced.
#                               --background detaches and returns at once
#                               (log: <git dir>/cpf-toolchain.log).
#                               Inside Claude Code (CLAUDECODE=1) a sync
#                               never runs inline: it runs in the
#                               background and ensure waits for it at most
#                               CPF_TOOLCHAIN_ENSURE_WAIT seconds (100).
#                               A sync that is stopped (TERM, INT, HUP)
#                               stops its install, then gives up the lock.
#                               When a pin file changes while it runs, it
#                               writes no stamp and exits 1.
#   pins.sh wait [--max <s>]    wait for a running sync (default 600 s);
#                               then 0 current, 1 stale, 3 still running
#   pins.sh trigger new|switch|session
#                               for lib/cpf-trigger.sh, which has decided
#                               that HEAD is trusted and passes it as
#                               CPF_TC_HEAD; without it, or when HEAD is
#                               another commit by now, nothing happens.
#                               new, session: ensure when stale, in the
#                               background unless in a terminal. switch:
#                               a report; the sync with
#                               toolchain.sync_on_switch. Exits 0.

# shellcheck source=cpf-toolchain.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/cpf-toolchain.sh"

_cpf_tc_say() { printf 'cpf: %s\n' "$*"; }
# "<pid> <start>" of the sync's worker (_cpf_tc_run).
_CPF_TC_WORKER=""
CPF_TC_HEAD="${CPF_TC_HEAD:-}"

# Remove git's per-repository variables (a git hook sets GIT_DIR and
# friends, possibly relative) once the checkout root is known: every git
# and sync command below then works on CPF_TC_ROOT itself.
_cpf_tc_clear_git_env() {
    local v any=0
    # Usually there is none, and git need not be asked for its list.
    for v in ${!GIT_@}; do
        case "$v" in
            GIT_AUTHOR_* | GIT_COMMITTER_* | GIT_CONFIG_GLOBAL | GIT_CONFIG_SYSTEM | GIT_CONFIG_NOSYSTEM \
                | GIT_EDITOR | GIT_SEQUENCE_EDITOR | GIT_PAGER | GIT_ASKPASS | GIT_SSH | GIT_SSH_COMMAND | GIT_TERMINAL_PROMPT) ;;
            *) any=1 ;;
        esac
    done
    [[ "$any" -eq 1 ]] || return 0
    while IFS= read -r v; do
        [[ -n "$v" ]] && unset "$v"
    done < <(git rev-parse --local-env-vars 2>/dev/null || true)
    return 0
}

# The per-worktree lock (its files: see cpf-toolchain.sh). Taken with mkdir
# (atomic). A lock whose holder and installs are dead (or that has no pid
# after a minute) is taken over in place: the caller that creates
# "takeover.<dead pid>" inside it wins, re-reads the pid and token it saw,
# and only then writes its own; every other caller backs off. Sets
# CPF_TC_LOCK_TOKEN. Returns 1 when a live sync holds it.
_cpf_tc_write_owner() {
    local lock="$1" f
    CPF_TC_LOCK_TOKEN=$$.$RANDOM.$RANDOM
    printf '%s\n' "$CPF_TC_LOCK_TOKEN" >"$lock/token.$$" && mv -f "$lock/token.$$" "$lock/token" || return 1
    # The start time before the pid: a reader looks up start.<pid>.
    _cpf_tc_proc "$$" || true
    printf '%s\n' "$CPF_TC_PROC" >"$lock/start.$$" || return 1
    printf '%s\n' "$$" >"$lock/pid.$$" && mv -f "$lock/pid.$$" "$lock/pid" || return 1
    rm -f "$lock/work"
    for f in "$lock"/start.*; do
        [[ "$f" == "$lock/start.$$" ]] || rm -f "$f"
    done
    return 0
}

_cpf_tc_lock() {
    local lock seen="" seen_tok="" now="" now_tok="" claim
    lock="$(cpf_toolchain_lock_dir)"
    CPF_TC_LOCK_TOKEN=""
    if mkdir "$lock" 2>/dev/null; then
        _cpf_tc_write_owner "$lock" || { rm -rf "$lock"; return 1; }
        return 0
    fi
    cpf_toolchain_locked && return 1
    { IFS= read -r seen <"$lock/pid"; } 2>/dev/null || true
    { IFS= read -r seen_tok <"$lock/token"; } 2>/dev/null || true
    claim="$lock/takeover.${seen:-none}"
    # A claim left by a takeover that died before it finished.
    if [[ -d "$claim" && -n "$(find "$claim" -maxdepth 0 -mmin +1 2>/dev/null)" ]]; then
        rmdir "$claim" 2>/dev/null || true
    fi
    mkdir "$claim" 2>/dev/null || return 1
    # Still the lock that was found dead? (Not asked again: the claim made
    # the directory look new, which counts for a holder without start time.)
    { IFS= read -r now <"$lock/pid"; } 2>/dev/null || true
    { IFS= read -r now_tok <"$lock/token"; } 2>/dev/null || true
    if [[ "$now" != "$seen" || "$now_tok" != "$seen_tok" ]]; then
        rmdir "$claim" 2>/dev/null || true
        return 1
    fi
    _cpf_tc_write_owner "$lock" || return 1
    rm -rf "$lock"/takeover.* 2>/dev/null || true
    return 0
}

# Does this process still own the lock?
_cpf_tc_owns_lock() {
    local lock tok=""
    lock="$(cpf_toolchain_lock_dir)"
    [[ -n "${CPF_TC_LOCK_TOKEN:-}" && -f "$lock/token" ]] || return 1
    tok="$(<"$lock/token")"
    [[ "$tok" == "$CPF_TC_LOCK_TOKEN" ]]
}

# Renamed first: nobody sees a lock with half its files.
_cpf_tc_unlock() {
    local lock
    _cpf_tc_owns_lock || return 0
    lock="$(cpf_toolchain_lock_dir)"
    mv "$lock" "$lock.$CPF_TC_LOCK_TOKEN" 2>/dev/null || true
    rm -rf "$lock.$CPF_TC_LOCK_TOKEN"
    return 0
}

# --- the processes of a sync --------------------------------------------------

# Note a process that installs in the lock ("work").
_cpf_tc_note_work() { # <pid>
    local lock
    lock="$(cpf_toolchain_lock_dir)"
    _cpf_tc_owns_lock || return 1
    _cpf_tc_proc "$1" || return 0
    printf '%s %s\n' "$1" "$CPF_TC_PROC" >>"$lock/work"
}

# End the sync's worker and everything it started: TERM, and KILL for what
# is left after five seconds. A process is collected before its parent
# dies, and is checked to be the same one before the KILL.
_cpf_tc_stop_worker() {
    local lock roots="" seen=" " procs="" pid start i alive work=""
    lock="$(cpf_toolchain_lock_dir)"
    { IFS= read -r -d '' work <"$lock/work"; } 2>/dev/null || true
    work+=$'\n'"$_CPF_TC_WORKER"
    while read -r pid start; do
        [[ -n "$pid" ]] && _cpf_tc_holder_live "$lock" "$pid" "$start" && roots+=" $pid"
    done <<<"$work"
    for ((i = 0; i < 50; i++)); do
        # shellcheck disable=SC2086  # a list of pids
        for pid in $roots $(_cpf_descendants $roots); do
            [[ "$seen" == *" $pid "* ]] && continue
            seen+="$pid "
            _cpf_tc_proc "$pid" || continue
            procs+="$pid $CPF_TC_PROC"$'\n'
            kill -TERM "$pid" 2>/dev/null || true
        done
        alive=0
        while read -r pid start; do
            [[ -n "$pid" ]] || continue
            kill -0 "$pid" 2>/dev/null || continue
            # The worker is a zombie until it is waited for.
            _cpf_tc_proc "$pid" && [[ "$CPF_TC_PROC" == "$start" ]] && alive=1 && break
        done <<<"$procs"
        [[ "$alive" -eq 1 ]] || return 0
        sleep 0.1 2>/dev/null || sleep 1 2>/dev/null || break
    done
    while read -r pid start; do
        [[ -n "$pid" ]] && _cpf_tc_proc "$pid" && [[ "$CPF_TC_PROC" == "$start" ]] \
            && { kill -KILL "$pid" 2>/dev/null || true; }
    done <<<"$procs"
    return 0
}

_cpf_tc_interrupted() { # <signal> <exit status>
    trap '' TERM INT HUP
    echo "cpf: SIG$1: stopping the toolchain sync" >&2
    _cpf_tc_stop_worker
    _cpf_tc_unlock
    { printf 'done\n' >&9; } 2>/dev/null || true
    trap - "$1" EXIT
    kill -s "$1" "$$" 2>/dev/null || true
    exit "$2"
}

# Run the sync; the caller holds the lock, which is free afterwards. The
# work is done by a worker subshell while this process waits, because bash
# runs a trap only between commands, not during one. Three things keep an
# install from being left behind, or two from running at once:
#   TERM, INT, HUP   this process stops the worker and what it started
#   KILL             nothing can run here; the watcher, which reads a pipe
#                    only this process holds open, sees it close and stops
#                    the worker
#   both killed      the installs are noted in the lock, so it stays held
#                    until they end
_cpf_tc_run() { # <kind> [signals to handle]
    local kind="$1" sig rc=0
    shift
    for sig in "$@"; do
        case "$sig" in
            TERM) trap '_cpf_tc_interrupted TERM 143' TERM ;;
            INT) trap '_cpf_tc_interrupted INT 130' INT ;;
            HUP) trap '_cpf_tc_interrupted HUP 129' HUP ;;
        esac
    done
    (
        # Not killed by a signal to the whole group: it waits for its step
        # to end and starts no other.
        # shellcheck disable=SC2030  # read by this subshell
        _CPF_TC_STOP=0
        trap '_CPF_TC_STOP=1' "$@"
        rc=0
        _cpf_tc_sync "$kind" || rc=$?
        exit "$rc"
    ) &
    _CPF_TC_WORKER=$!
    _cpf_tc_proc "$_CPF_TC_WORKER" || true
    _CPF_TC_WORKER+=" $CPF_TC_PROC"
    exec 9> >(
        trap '' TERM INT HUP
        exec >/dev/null 2>&1
        IFS= read -r _ && exit 0
        # The lock stays as it is: with its processes dead it is free, and
        # another sync may already be taking it over.
        _cpf_tc_stop_worker
    )
    wait "${_CPF_TC_WORKER%% *}" || rc=$?
    # A worker that was itself killed leaves its step.
    [[ "$rc" -le 128 ]] || _cpf_tc_stop_worker
    _cpf_tc_unlock
    { printf 'done\n' >&9; } 2>/dev/null || true
    exec 9>&-
    trap - "$@"
    return "$rc"
}

# Run one command of a step in <dir>, stdin closed, and wait for it, also
# when a signal interrupts the wait. exec: the process is the program
# itself, not a shell that a signal ends while the program goes on.
_cpf_tc_exec() { # <dir> <command...>
    local dir="$1"
    shift
    (cd "$dir" && exec "$@") </dev/null &
    _cpf_tc_wait_step "$!"
}

# Wait for a step's process, noted in the lock.
_cpf_tc_wait_step() { # <pid>
    local pid="$1" rc=0
    _cpf_tc_note_work "$pid" || true
    while :; do
        rc=0
        wait "$pid" || rc=$?
        [[ "$rc" -gt 128 ]] || break
        kill -0 "$pid" 2>/dev/null || break
    done
    return "$rc"
}

# Run one sync step from the checkout root, stdin closed; for uv, in the
# project in <dir>.
_cpf_tc_run_step() { # <step> [dir]
    local step="$1" dir="${2:-.}" rc=0 errf
    echo "+ $(cpf_toolchain_step_cmd "$step" "$dir")"
    case "$step" in
        mise)
            if ! command -v mise >/dev/null 2>&1; then
                echo "cpf: skipped: mise is not installed (the mise config's tools come from PATH)" >&2
                return 0
            fi
            errf="$(mktemp "${TMPDIR:-/tmp}/cpf-tc.XXXXXX")" || return 1
            if [[ -n "$(cpf_mise_lock_file)" ]]; then
                _cpf_mise_run install --locked 2>"$errf" &
            else
                _cpf_mise_run install 2>"$errf" &
            fi
            _cpf_tc_wait_step "$!" || rc=$?
            cat "$errf" >&2
            if [[ "$rc" -ne 0 ]] && grep -qi 'not trusted' "$errf"; then
                echo "cpf: mise does not trust $(cpf_mise_config); run: mise trust $(cpf_mise_config)" >&2
            fi
            rm -f "$errf"
            # Later steps (npm ci) run under the pinned node.
            _CPF_MISE_PATH_DONE=0
            cpf_mise_path_prefix
            ;;
        npm)
            _cpf_tc_have npm "a ${CPF_TC_NODE_LOCK:-package-lock.json}" "install Node.js (https://nodejs.org/)" || return 1
            _cpf_tc_have node "a ${CPF_TC_NODE_LOCK:-package-lock.json}" "install Node.js (https://nodejs.org/)" || return 1
            _cpf_tc_exec "$CPF_TC_ROOT" npm ci --prefix "$CPF_TC_NODE_ROOT" || rc=$?
            ;;
        pnpm | yarn | bun)
            # The project's own manager, never npm in its place.
            _cpf_tc_have "$step" "a $CPF_TC_NODE_LOCK${CPF_TC_NODE_PM_SPEC:+ ($CPF_TC_NODE_PM_SPEC)}" \
                "install it (for example: corepack enable $step)" || return 1
            local args=(install --frozen-lockfile)
            if [[ "$step" == yarn ]] && _cpf_tc_yarn_berry; then
                args=(install --immutable)
            fi
            _cpf_tc_exec "$CPF_TC_ROOT/$CPF_TC_NODE_LOCKDIR" "$step" "${args[@]}" || rc=$?
            ;;
        uv)
            _cpf_tc_have uv "a uv.lock" "install it (https://docs.astral.sh/uv/)" || return 1
            # Of the shell that started this; uv warns that it is not .venv.
            unset VIRTUAL_ENV
            _cpf_tc_uv_flags "$dir"
            cpf_uv_python "$CPF_TC_ROOT/$dir"
            [[ "$CPF_UV_PYTHON_UNSURE" -eq 0 ]] || _CPF_TC_UNSURE=1
            [[ -z "$CPF_UV_PYTHON" ]] || echo "cpf: with the Python of the mise config: $CPF_UV_PYTHON"
            _cpf_tc_uv_env _cpf_tc_exec "$CPF_TC_ROOT/$dir" uv sync --frozen --inexact \
                ${CPF_TC_UV_FLAGS[@]+"${CPF_TC_UV_FLAGS[@]}"} || rc=$?
            if [[ "$rc" -ne 0 ]] && ! (cd "$CPF_TC_ROOT/$dir" && UV_PYTHON_DOWNLOADS=never uv python find) </dev/null >/dev/null 2>&1; then
                echo "cpf: uv finds no Python that $([[ "$dir" == . ]] || echo "$dir/")pyproject.toml or .python-version accepts; run: $([[ "$dir" == . ]] && echo "uv python install" || echo "(cd $(printf '%q' "$dir") && uv python install)")" >&2
            fi
            ;;
        custom) _cpf_tc_exec "$CPF_TC_ROOT" sh -c "$CPF_TC_SYNC_CMD" || rc=$? ;;
    esac
    if [[ "$rc" -ne 0 ]]; then
        echo "cpf: sync step failed (rc=$rc): $(cpf_toolchain_step_cmd "$step" "$dir")" >&2
    fi
    return "$rc"
}

# The pin files as they are now (CPF_TC_PINS), read anew.
_cpf_tc_reread() {
    _CPF_TC_INIT=0
    cpf_toolchain_init && _cpf_tc_state
}

# May the worker start another step? Not after a signal, without the lock,
# when the process that waits for it is gone, or, in an automatic sync, on
# another commit than the trusted one.
_cpf_tc_go_on() { # <kind>
    # shellcheck disable=SC2031
    [[ "${_CPF_TC_STOP:-0}" -eq 0 ]] || { echo "cpf: stopped" >&2; return 1; }
    _cpf_tc_owns_lock || { echo "cpf: lost the sync lock; stopping" >&2; return 1; }
    _cpf_tc_proc "$$" || { echo "cpf: pins.sh was killed; stopping" >&2; return 1; }
    [[ "$1" != auto || "$(_cpf_tc_head)" == "$CPF_TC_HEAD" ]] \
        || { echo "cpf: another commit was checked out; the automatic sync stops" >&2; return 1; }
}
_cpf_tc_head() { git -C "$CPF_TC_ROOT" rev-parse -q --verify HEAD 2>/dev/null || true; }

# The programs a step runs (npm, pnpm and yarn are run by node; uv looks for
# Python on PATH). A custom command can run any of them.
_cpf_tc_step_tools() { # <step>
    case "$1" in
        npm | pnpm | yarn) printf '%s\n' "$1" node ;;
        bun) printf 'bun\n' ;;
        uv) printf '%s\n' uv python3 python ;;
        custom) printf '%s\n' npm node pnpm yarn bun uv python3 python ;;
    esac
}

# Take mise's shims off PATH: they run what the configuration of the
# directory they are started in says, here that of the checkout. In their
# place come the directories of the tools the user has active everywhere
# (`mise bin-paths`, which installs nothing), asked for outside the checkout
# and only when a step would run one of the shims. What the project's own
# mise config pins comes first on PATH after its mise step.
# _CPF_TC_SHIMMED: the names of those tools.
_CPF_TC_SHIMMED=" "
_cpf_tc_no_shims() {
    local p s t dir newpath="" real="" put=0 IFS
    _CPF_TC_SHIMMED=" "
    [[ "$PATH:" == */mise/shims:* ]] || return 0
    while IFS= read -r t; do
        [[ "$(type -P "$t" 2>/dev/null)" != */mise/shims/* || "$_CPF_TC_SHIMMED" == *" $t "* ]] || _CPF_TC_SHIMMED+="$t "
    done < <(echo jq; for s in "${CPF_TC_STEPS[@]:-}"; do _cpf_tc_step_tools "$s"; done)
    if [[ "$_CPF_TC_SHIMMED" != " " ]] && command -v mise >/dev/null 2>&1; then
        dir="$(cd -P "${HOME:-/}" 2>/dev/null && pwd -P)" || dir=/
        [[ "$dir/" != "$(cd -P "$CPF_TC_ROOT" && pwd -P)"/* ]] || dir=/
        while IFS= read -r p; do
            [[ "$p" == /* && -d "$p" && "$p" != */mise/shims ]] || continue
            real="${real:+$real:}$p"
        done < <(cd "$dir" && mise bin-paths </dev/null 2>/dev/null)
    fi
    IFS=:
    for p in $PATH; do
        if [[ "$p" == */mise/shims ]]; then
            [[ "$put" -eq 0 && -n "$real" ]] || continue
            put=1
            p="$real"
        fi
        newpath="${newpath:+$newpath:}$p"
    done
    unset IFS
    PATH="$newpath"
    export PATH
}

# Is <tool> there for a step? If not, one line with the command to run.
_cpf_tc_have() { # <tool> <what needs it> <how to install it>
    local name="$1" how="$3"
    ! command -v "$1" >/dev/null 2>&1 || return 0
    if [[ "$_CPF_TC_SHIMMED" == *" $1 "* ]]; then
        [[ "$1" != npm ]] || name=node
        how="here it is only a mise shim, which a sync does not use, and mise has no version of it outside this project; run: mise use -g $name"
    fi
    echo "cpf: $1 is not installed, and there is $2; $how, then run the sync again" >&2
    return 1
}

# The sync itself, in the worker of _cpf_tc_run; pins.sh holds the lock.
# <kind> is manual (an explicit ensure) or auto (a trigger). CPF_TC_HEAD: the
# commit that was asked for. Returns 0 when the stamp was written.
_cpf_tc_sync() {
    local kind="${1:-manual}" step dir dirs out broken before me
    # bash 3.2 has no BASHPID.
    me="$(exec sh -c 'echo $PPID')"
    _cpf_tc_note_work "$me" || { echo "cpf: the sync lock is not ours; nothing done" >&2; return 1; }
    echo "cpf: toolchain sync ($kind) in $CPF_TC_ROOT ($(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || true))"
    # What the steps are about to install. The stamp is about this content,
    # not about what an editor or a branch switch makes of it meanwhile.
    _cpf_tc_reread || return 1
    before="$CPF_TC_PINS"
    _CPF_TC_UNSURE=0
    _cpf_tc_no_shims
    export CLAUDE_PROJECT_DIR="$CPF_TC_ROOT"
    # A mise config without mise: the one warning, and no mise step.
    cpf_mise_active || true
    for step in "${CPF_TC_STEPS[@]:-}"; do
        [[ -n "$step" ]] || continue
        dirs=(.)
        [[ "$step" != uv ]] || dirs=("${CPF_TC_UV_DIRS[@]}")
        for dir in "${dirs[@]}"; do
            _cpf_tc_go_on "$kind" || return 1
            _cpf_tc_run_step "$step" "$dir" || return 1
        done
    done
    _cpf_tc_go_on "$kind" || return 1
    echo "+ pins.sh report (full pin check)"
    out="$(bash "$CPF_RUNTIME_DIR/pins.sh" report --json 2>/dev/null)" || out=""
    if [[ -z "$out" ]]; then
        echo "cpf: the full pin check gave no report" >&2
        return 1
    fi
    # A linter with no pin and no copy anywhere (source "none") is broken
    # for the gate, but no sync step installs it. Counting it would leave
    # the checkout stale for good, with a command that cannot help: note
    # it and go on; the gate itself still fails on it and names the fix.
    out="$(jq '([.tools[] | select(.source == "none") | .tool]) as $absent
        | .absent = [.findings[] | select(.kind == "broken" and (.subject | IN($absent[])))]
        | .findings -= .absent' <<<"$out" 2>/dev/null)" || out=""
    jq -r '.absent[]? | "cpf: note: \(.subject): \(.message) (not something a sync installs). Fix: \(.fix)"' <<<"$out" 2>/dev/null || true
    broken="$(jq '[.findings[] | select(.kind == "broken")] | length' <<<"$out" 2>/dev/null || echo 1)"
    [[ "$broken" =~ ^[0-9]+$ ]] || broken=1
    if [[ "$broken" != 0 ]]; then
        echo "cpf: the full pin check found $broken broken pin(s):" >&2
        jq -r '.findings[] | select(.kind == "broken") | "  - \(.subject): \(.message) (fix: \(.fix))"' <<<"$out" >&2 2>/dev/null || true
        return 1
    fi
    # The installed state after the sync is what the stamp records, when it
    # is a sync of the pin files as they are.
    unset CPF_MISE_MISSING
    _cpf_tc_reread || return 1
    if [[ "$before" != "$CPF_TC_PINS" ]]; then
        out="$(_cpf_tc_changed_names "$before" "$CPF_TC_PINS" | awk 'NF && !seen[$0]++ { printf "%s%s", (n++ ? ", " : ""), $0 }')"
        echo "cpf: changed during the sync: $out; the old content was installed: no stamp written, run the sync again" >&2
        return 1
    fi
    if cpf_mise_config >/dev/null && command -v mise >/dev/null 2>&1; then
        _cpf_tc_mise_missing
        if [[ -n "$_CPF_TC_MISE_MISSING_LIST" ]]; then
            echo "cpf: mise tools are still not installed after the sync: $_CPF_TC_MISE_MISSING_LIST" >&2
            return 1
        fi
    fi
    _cpf_tc_go_on "$kind" || return 1
    cpf_toolchain_write_stamp false || return 1
    cpf_toolchain_add_synced "$CPF_TC_HEAD" || true
    echo "cpf: toolchain synced; stamp written"
    return 0
}

# Start the sync detached. The child takes the lock itself (a second
# child finds it held and exits) and answers in a per-spawn handshake file.
# Returns 0 started, 3 a sync already runs, 1 no child answered (a sandbox
# that refuses to detach).
_cpf_tc_spawn() {
    local kind="$1" log i id=$$.$RANDOM.$RANDOM hs got=""
    log="$(cpf_toolchain_log_file)"
    hs="$CPF_TC_GIT_DIR/cpf-toolchain.spawn.$id"
    rm -f "$hs"
    : >>"$log" 2>/dev/null || return 1
    if command -v setsid >/dev/null 2>&1; then
        CPF_TC_SPAWN_ID="$id" CPF_TC_SYNC_KIND="$kind" CPF_TC_HEAD="$CPF_TC_HEAD" CLAUDE_PROJECT_DIR="$CPF_TC_ROOT" \
            setsid bash "$CPF_RUNTIME_DIR/pins.sh" _sync </dev/null >>"$log" 2>&1 &
    else
        # A job of its own process group (set -m), so the end of the hook
        # or tool call that started it does not end it.
        (
            set -m
            CPF_TC_SPAWN_ID="$id" CPF_TC_SYNC_KIND="$kind" CPF_TC_HEAD="$CPF_TC_HEAD" CLAUDE_PROJECT_DIR="$CPF_TC_ROOT" \
                bash "$CPF_RUNTIME_DIR/pins.sh" _sync </dev/null >>"$log" 2>&1 &
        ) </dev/null >/dev/null 2>&1
    fi
    for ((i = 0; i < 50; i++)); do
        [[ -f "$hs" ]] && got="$(<"$hs")"
        [[ -n "$got" ]] && break
        sleep 0.1 2>/dev/null || sleep 1 2>/dev/null || break
    done
    rm -f "$hs"
    case "$got" in
        started) return 0 ;;
        busy) return 3 ;;
    esac
    return 1
}

# The detached child (pins.sh _sync).
_cpf_tc_child() {
    local kind="${CPF_TC_SYNC_KIND:-auto}" id="${CPF_TC_SPAWN_ID:-}" hs="" rc=0
    trap '' HUP
    cpf_toolchain_init || exit 1
    [[ -n "$id" ]] && hs="$CPF_TC_GIT_DIR/cpf-toolchain.spawn.$id"
    if ! _cpf_tc_lock; then
        [[ -n "$hs" ]] && printf 'busy\n' >"$hs"
        echo "cpf: a toolchain sync already runs; nothing done"
        return 0
    fi
    trap '_cpf_tc_unlock' EXIT
    [[ -n "$hs" ]] && printf 'started\n' >"$hs"
    echo "cpf: ---- toolchain sync ($kind), pid $$ ----"
    if [[ "$kind" == auto ]]; then
        # Another sync may just have ended.
        cpf_toolchain_status || rc=$?
        [[ "$rc" -eq 1 ]] || { echo "cpf: toolchain current; nothing done"; return 0; }
    fi
    _cpf_tc_run "$kind" TERM INT
}

_cpf_tc_log_tail() {
    local log
    log="$(cpf_toolchain_log_file)"
    [[ -s "$log" ]] || return 0
    echo "last lines of $log:"
    tail -n 15 "$log" | sed 's/^/  | /'
}

_cpf_tc_cmd_status() {
    local json=0 rc=0
    [[ "${1:-}" == --json ]] && json=1
    cpf_toolchain_status || rc=$?
    if [[ "$json" -eq 1 ]]; then
        local state=current
        [[ "$rc" -eq 1 ]] && state=stale
        [[ "$rc" -eq 3 ]] && state=syncing
        [[ "$rc" -eq 0 && "${#CPF_TC_STEPS[@]}" -eq 0 ]] && state=none
        jq -n --arg state "$state" --arg reason "$CPF_TC_REASON" --arg changed "$CPF_TC_CHANGED" \
            --arg steps "${CPF_TC_STEPS[*]:-}" \
            --arg command "$(cpf_toolchain_command ensure)" \
            --arg stamp "$(cpf_toolchain_stamp_file)" --arg log "$(cpf_toolchain_log_file)" \
            '{state: $state, reason: (if $reason == "" then null else $reason end),
              changed: ($changed | split(", ") | map(select(length > 0))),
              steps: ($steps | split(" ") | map(select(length > 0))),
              command: $command, stamp: $stamp, log: $log}'
        return "$rc"
    fi
    case "$rc" in
        0)
            if [[ "${#CPF_TC_STEPS[@]}" -eq 0 ]]; then
                echo "toolchain: nothing to sync"
            else
                echo "toolchain: current"
            fi
            ;;
        1)
            echo "toolchain: stale ($CPF_TC_REASON)"
            echo "  run: $(cpf_toolchain_command ensure)"
            ;;
        3)
            echo "toolchain: $CPF_TC_REASON; log: $(cpf_toolchain_log_file); lock: $(cpf_toolchain_lock_dir)"
            echo "  wait: $(cpf_toolchain_command wait)"
            ;;
    esac
    return "$rc"
}

# ensure [--background]; <kind> auto is a trigger's.
_cpf_tc_cmd_ensure() { # <manual|auto> [--background]
    local bg=0 explicit_bg=0 rc=0 a kind="$1"
    shift
    for a in "$@"; do
        case "$a" in
            --background) bg=1 ; explicit_bg=1 ;;
            *) echo "pins.sh ensure: unknown argument: $a" >&2 ; return 2 ;;
        esac
    done
    # Never install inline inside a Claude Code tool call: a timeout would
    # cut the install off halfway.
    [[ "${CLAUDECODE:-}" == 1 ]] && bg=1
    cpf_toolchain_status || rc=$?
    case "$rc" in
        0)
            # Somebody vouches for this commit, also when nothing is to do.
            [[ "${#CPF_TC_STEPS[@]}" -eq 0 ]] || cpf_toolchain_add_synced "$(_cpf_tc_head)" || true
            echo "cpf: toolchain current"
            return 0
            ;;
        3)
            _cpf_tc_say "toolchain $CPF_TC_REASON; log: $(cpf_toolchain_log_file); wait: $(cpf_toolchain_command wait)"
            return 3
            ;;
    esac
    [[ "$kind" == auto ]] || CPF_TC_HEAD="$(_cpf_tc_head)"
    if [[ "$bg" -eq 0 ]]; then
        if ! _cpf_tc_lock; then
            _cpf_tc_say "toolchain sync already running; wait: $(cpf_toolchain_command wait)"
            return 3
        fi
        rc=0
        _cpf_tc_run "$kind" TERM INT HUP || rc=$?
        if [[ "$rc" -ne 0 ]]; then
            _cpf_tc_say "toolchain sync failed; fix the step above, then run: $(cpf_toolchain_command ensure)"
            return 1
        fi
        return 0
    fi
    rc=0
    _cpf_tc_spawn "$kind" || rc=$?
    if [[ "$rc" -eq 3 ]]; then
        _cpf_tc_say "toolchain sync already running; wait: $(cpf_toolchain_command wait)"
        return 3
    elif [[ "$rc" -ne 0 ]]; then
        _cpf_tc_say "toolchain stale ($CPF_TC_REASON); a background sync cannot start here; run in a terminal: $(cpf_toolchain_command ensure)"
        return 1
    fi
    _cpf_tc_say "syncing the toolchain in the background ($CPF_TC_REASON); log: $(cpf_toolchain_log_file)"
    [[ "$explicit_bg" -eq 0 ]] || return 0
    # A manual ensure inside Claude Code: wait for the background sync.
    rc=0
    cpf_toolchain_wait "${CPF_TOOLCHAIN_ENSURE_WAIT:-100}" || rc=$?
    if [[ "$rc" -eq 3 ]]; then
        _cpf_tc_say "still syncing; wait: $(cpf_toolchain_command wait)"
        return 3
    fi
    rc=0
    cpf_toolchain_status || rc=$?
    if [[ "$rc" -eq 0 ]]; then
        _cpf_tc_say "toolchain synced"
        return 0
    fi
    _cpf_tc_say "toolchain sync failed ($CPF_TC_REASON)"
    _cpf_tc_log_tail
    return 1
}

_cpf_tc_cmd_wait() {
    local max=600 rc=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --max) max="${2:-600}" ; shift 2 ;;
            --max=*) max="${1#--max=}" ; shift ;;
            *) echo "pins.sh wait: unknown argument: $1" >&2 ; return 2 ;;
        esac
    done
    [[ "$max" =~ ^[0-9]+$ ]] || max=600
    cpf_toolchain_wait "$max" || rc=$?
    if [[ "$rc" -eq 3 ]]; then
        CPF_TC_REASON="sync in progress${CPF_TC_LOCK_PID:+ (pid $CPF_TC_LOCK_PID)}"
        echo "toolchain: $CPF_TC_REASON, still running after ${max}s; log: $(cpf_toolchain_log_file); lock: $(cpf_toolchain_lock_dir)"
        return 3
    fi
    rc=0
    cpf_toolchain_status || rc=$?
    if [[ "$rc" -eq 0 ]]; then
        echo "toolchain: current"
        return 0
    fi
    echo "toolchain: stale ($CPF_TC_REASON); run: $(cpf_toolchain_command ensure)"
    _cpf_tc_log_tail
    return 1
}

# --- triggers -------------------------------------------------------------------

_cpf_tc_cmd_trigger() { # <new|switch|session>
    local rc=0 bg=(--background)
    cpf_toolchain_init || return 0
    [[ -n "$CPF_TC_HEAD" && "$CPF_TC_HEAD" == "$(_cpf_tc_head)" ]] || return 0
    cpf_toolchain_status || rc=$?
    if [[ "$rc" -eq 3 && "$1" == session ]]; then
        _cpf_tc_say "toolchain sync running in the background; log: $(cpf_toolchain_log_file)"
    fi
    [[ "$rc" -eq 1 ]] || return 0
    if [[ "$1" == switch && "$CPF_TC_ON_SWITCH" != true ]]; then
        _cpf_tc_say "pin sources changed; toolchain stale ($CPF_TC_REASON); run: $(cpf_toolchain_command ensure)"
        return 0
    fi
    # Inline in a terminal (progress shown).
    [[ "$1" != session && -t 1 && -z "${CLAUDECODE:-}" ]] && bg=()
    _cpf_tc_cmd_ensure auto ${bg[@]+"${bg[@]}"}
}

cpf_toolchain_cli() {
    local mode="$1"
    shift
    _cpf_tc_clear_git_env
    case "$mode" in
        status) _cpf_tc_cmd_status "$@" ;;
        ensure) _cpf_tc_cmd_ensure manual "$@" ;;
        wait) _cpf_tc_cmd_wait "$@" ;;
        trigger) _cpf_tc_cmd_trigger "$@" || true ; return 0 ;;
        _sync) _cpf_tc_child ;;
    esac
}

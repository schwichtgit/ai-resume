#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2034  # CPF_MISE_* are outputs read by the sourcing script
# cpf-mise.sh -- optional mise support for the cpf checks runtime. Sourced
# by cpf-tools.sh; never executed directly.
#
# mise is optional. Nothing here calls mise unless the project root has a
# committed mise config (cpf_mise_configs):
#   no mise config          mise is never called; no output
#   config, no mise on PATH one stderr line per run, then tools resolve as
#                           without mise (pins.sh reports the tools that
#                           mise would have pinned as unpinned)
#   config, mise refuses    the config is not trusted, does not parse, needs
#                           a newer mise, or a mise command fails: the pins
#                           cannot be honored, so verify.sh fails at every
#                           boundary with mise's message (`mise trust
#                           <path>` for an untrusted config)
#
# When the project pins a tool with mise, the mise copy is used everywhere:
# the installed mise tool directories go first on PATH for the whole process
# (verify.sh at every boundary, the formatter hook), and
# cpf_mise_check_installs fails a run when a declared tool is not installed,
# or when mise resolves another version than the pin. The PATH copy is never
# a fallback for a declared tool.
#
# Pins are the committed project configs. mise.local.toml, mise.<env>.toml
# (MISE_ENV) and MISE_<TOOL>_VERSION are local or per-run: never a pin
# source, and on their own they do not make cpf call mise. mise does apply
# them, so one that changes the version of a tool the project pins fails the
# run, naming the override; tools only they declare are left alone. A tool
# whose declaration is restricted with `os` and that mise skips on this
# machine is not checked.
#
# mise is only asked where a tool is (`mise which`, `mise bin-paths`) and
# what is installed (`mise ls --current --json`; --local is removed in mise
# 2027.7.0). Nothing here runs `mise exec`, `mise install`, or `mise env`,
# so a gate never installs or downloads. Every call runs from the project
# root with stdin closed (a trust prompt cannot hang) and with:
#   MISE_IGNORED_CONFIG_PATHS  the user-wide configs (~/.config/mise,
#                              ~/.tool-versions), which would otherwise add
#                              tools and change versions
#   MISE_CEILING_PATHS         the parent of the project root, so a worktree
#                              nested in another checkout (.claude/worktrees/)
#                              does not read that checkout's mise.toml
# cpf sets no mise settings through mise.toml.

# Run state: "" (not yet looked at), off (no config), missing (config, no
# mise), on, untrusted, failed (mise refused in another way). CPF_MISE_ERROR
# says why for the last two.
_CPF_MISE_STATE=""
_CPF_MISE_CONFIG=""
_CPF_MISE_PATH_DONE=0
_CPF_MISE_DIRS=""
_CPF_MISE_UNRESOLVED=""
_CPF_MISE_WHICH_CACHE=""
_CPF_MISE_SEP=$'\x1f'
CPF_MISE_ERROR=""

# --- Config files ---------------------------------------------------------------

# Every committed mise config at the project root, highest precedence first,
# one project-relative path per line. The names and the order are what mise
# 2026.12 loads (`mise config ls`; https://mise.jdx.dev/configuration.html).
# conf.d fragments load alphabetically, folders after files, the last one
# wins; hidden ones are skipped. Reads files only.
cpf_mise_configs() {
    local f d dir
    for f in .mise.toml mise.toml mise/config.toml mise/conf.d \
        .mise/config.toml .mise/conf.d .config/mise.toml \
        .config/mise/mise.toml .config/mise/config.toml .config/mise/conf.d; do
        if [[ "$f" == */conf.d ]]; then
            dir="$CPF_PROJECT_ROOT/$f"
            [[ -d "$dir" ]] || continue
            for d in "$dir"/*/mise.toml; do
                if [[ -f "$d" ]]; then printf '%s\n' "${d#"$CPF_PROJECT_ROOT"/}"; fi
            done | LC_ALL=C sort -r
            for d in "$dir"/*.toml; do
                if [[ -f "$d" && "$d" != *.local.toml ]]; then
                    printf '%s\n' "${d#"$CPF_PROJECT_ROOT"/}"
                fi
            done | LC_ALL=C sort -r
        elif [[ -f "$CPF_PROJECT_ROOT/$f" ]]; then
            printf '%s\n' "$f"
        fi
    done
    return 0
}

# Path of the project's mise config, the highest-precedence one when there
# are several; returns 1 when there is none. Reads files only.
cpf_mise_config() {
    local all
    all="$(cpf_mise_configs)"
    [[ -n "$all" ]] || return 1
    printf '%s/%s\n' "$CPF_PROJECT_ROOT" "${all%%$'\n'*}"
}

# The lockfile mise uses for one project-relative config: mise.lock in the
# config's directory, for a conf.d fragment in the directory above conf.d.
# (.mise.toml also uses mise.lock; mise does not read a .mise.lock.) Empty
# when there is none.
_cpf_mise_lock_for() {
    local cfg="$1" dir=""
    if [[ "$cfg" == */conf.d/* ]]; then
        dir="${cfg%%/conf.d/*}/"
    elif [[ "$cfg" == */* ]]; then
        dir="${cfg%/*}/"
    fi
    if [[ -f "$CPF_PROJECT_ROOT/${dir}mise.lock" ]]; then
        printf '%s\n' "${dir}mise.lock"
    fi
    return 0
}

# Path of the first lockfile beside a project mise config, empty when there
# is none.
cpf_mise_lock_file() {
    local cfg lock
    while IFS= read -r cfg; do
        [[ -n "$cfg" ]] || continue
        lock="$(_cpf_mise_lock_for "$cfg")"
        if [[ -n "$lock" ]]; then
            printf '%s/%s\n' "$CPF_PROJECT_ROOT" "$lock"
            return 0
        fi
    done <<<"$(cpf_mise_configs)"
    return 0
}

# --- Run state --------------------------------------------------------------------

# Return 0 when the project has a mise config, mise is on PATH, and mise has
# not refused. The first call prints the "mise not found" line when the
# config exists but mise does not. Runs in the calling shell (not in $(...))
# so the state and the one-line warning are kept for the whole run.
cpf_mise_active() {
    if [[ -z "$_CPF_MISE_STATE" ]]; then
        if ! _CPF_MISE_CONFIG="$(cpf_mise_config)"; then
            _CPF_MISE_STATE=off
        elif command -v mise >/dev/null 2>&1; then
            _CPF_MISE_STATE=on
        else
            _CPF_MISE_STATE=missing
            echo "cpf: ${_CPF_MISE_CONFIG#"$CPF_PROJECT_ROOT"/} present but mise not found; tools from PATH" >&2
        fi
    fi
    [[ "$_CPF_MISE_STATE" == on ]]
}

# Return 0 when mise is installed but refused (CPF_MISE_ERROR says why):
# which tools the pins ask for is unknown, and no PATH copy may stand in.
cpf_mise_broken() {
    [[ "$_CPF_MISE_STATE" == untrusted || "$_CPF_MISE_STATE" == failed ]]
}

# Run mise from the project root with the isolation environment. stdout
# and stderr are the caller's; stdin is closed.
_cpf_mise_run() {
    local root parent cfg_home ignored
    root="$(cd -P "$CPF_PROJECT_ROOT" 2>/dev/null && pwd -P)" || return 1
    parent="$(dirname "$root")"
    ignored="$HOME/.config/mise:$HOME/.tool-versions"
    cfg_home="${XDG_CONFIG_HOME:-}"
    if [[ -n "$cfg_home" && "$cfg_home/mise" != "$HOME/.config/mise" ]]; then
        ignored="$cfg_home/mise:$ignored"
    fi
    # User-wide configs moved with mise's own variables.
    for cfg_home in "${MISE_CONFIG_DIR:-}" "${MISE_GLOBAL_CONFIG_FILE:-}"; do
        if [[ -n "$cfg_home" && ":$ignored:" != *":$cfg_home:"* ]]; then
            ignored="$cfg_home:$ignored"
        fi
    done
    (
        cd "$root" || exit 1
        # exec: a signal then reaches mise, not a shell that would die and
        # leave it running.
        export MISE_IGNORED_CONFIG_PATHS="$ignored" MISE_CEILING_PATHS="$parent"
        exec mise "$@" </dev/null
    )
}

# The line of mise's stderr that says what went wrong: the first ERROR
# line, else the first line that is not blank.
_cpf_mise_message() {
    awk '/ERROR/ { print; found = 1; exit }
         first == "" && NF { first = $0 }
         END { if (!found) print (first == "" ? "no output" : first) }' "$1" | cut -c1-240
}

# mise does not trust a config, as its output <text> says: the same.
cpf_mise_untrusted() { # <text>
    local path
    # mise names the file, which need not be the first config.
    path="$(awk 'match($0, /Config files in .* are not trusted/) {
        print substr($0, RSTART + 16, RLENGTH - 32); exit }' <<<"$1")"
    # shellcheck disable=SC2088  # a literal ~ in the message
    [[ "$path" != "~/"* ]] || path="$HOME/${path#"~/"}"
    [[ "$path" == /* ]] || path="${_CPF_MISE_CONFIG:-$(cpf_mise_config || printf '%s\n' "$CPF_PROJECT_ROOT")}"
    # The message is a command to paste.
    [[ "$path" =~ ^[A-Za-z0-9_./@%+=:,-]+$ ]] || path="'$path'"
    _CPF_MISE_STATE=untrusted
    CPF_MISE_ERROR="mise does not trust $path; run: mise trust $path"
}

# mise refused: set the state and CPF_MISE_ERROR. Args: command rc stderr-file.
_cpf_mise_refused() {
    local what="$1" rc="$2" errfile="$3"
    if grep -qi 'not trusted' "$errfile"; then
        cpf_mise_untrusted "$(<"$errfile")"
    else
        _CPF_MISE_STATE=failed
        CPF_MISE_ERROR="mise $what failed (rc=$rc): $(_cpf_mise_message "$errfile")"
    fi
    return 0
}

_cpf_mise_no_tmp() {
    _CPF_MISE_STATE=failed
    CPF_MISE_ERROR="mise $1 not run: cannot create a temporary file in ${TMPDIR:-/tmp}"
}

# Ask mise for the real path of <tool> (`mise which`: no shims, no
# install). Sets CPF_MISE_PATH and returns 0 only for an absolute path to
# an existing executable; anything else is "no answer" (returns 1), with
# CPF_MISE_WHICH_ERROR set when mise failed for another reason than not
# having the tool. Call it directly, not in $(...): answers are kept for the
# run.
cpf_mise_which() {
    local tool="$1" out="" errfile rc=0
    CPF_MISE_PATH=""
    CPF_MISE_WHICH_ERROR=""
    cpf_mise_active || return 1
    if [[ $'\n'"$_CPF_MISE_WHICH_CACHE" == *$'\n'"$tool$_CPF_MISE_SEP"* ]]; then
        out=$'\n'"$_CPF_MISE_WHICH_CACHE"
        out="${out#*$'\n'"$tool$_CPF_MISE_SEP"}"
        CPF_MISE_PATH="${out%%$'\n'*}"
        return 0
    fi
    errfile="$(mktemp "${_CPF_TMP:-${TMPDIR:-/tmp}}/cpf-mise.XXXXXX")" || {
        _cpf_mise_no_tmp "which $tool"
        return 1
    }
    out="$(_cpf_mise_run which "$tool" 2>"$errfile")" || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        if grep -qi 'not trusted' "$errfile"; then
            _cpf_mise_refused "which $tool" "$rc" "$errfile"
        elif ! grep -qi 'mise bin' "$errfile"; then
            CPF_MISE_WHICH_ERROR="$(_cpf_mise_message "$errfile")"
        fi
        rm -f "$errfile"
        return 1
    fi
    rm -f "$errfile"
    out="${out%%$'\n'*}"
    [[ "$out" == /* && -f "$out" && -x "$out" ]] || return 1
    # mise which returns the installed binary; a shim is never used, nor a
    # project directory the config adds to PATH. (mise's npm backend does
    # install into <data dir>/installs/<tool>/<v>/node_modules/.bin.)
    [[ "$out" != */shims/* ]] || return 1
    if _cpf_mise_in_project "$out"; then
        return 1
    fi
    CPF_MISE_PATH="$out"
    _CPF_MISE_WHICH_CACHE+="$tool$_CPF_MISE_SEP$out"$'\n'
    return 0
}

# Is an absolute path a node_modules/.bin entry of the project itself?
_cpf_mise_in_project() {
    local root
    root="$(cd -P "$CPF_PROJECT_ROOT" 2>/dev/null && pwd -P)" || root="$CPF_PROJECT_ROOT"
    case "$1" in
        "$root"/node_modules/.bin/* | "$root"/*/node_modules/.bin/*) ;;
        "$CPF_PROJECT_ROOT"/node_modules/.bin/* | "$CPF_PROJECT_ROOT"/*/node_modules/.bin/*) ;;
        *) return 1 ;;
    esac
    # A data dir inside the project (MISE_DATA_DIR) is still mise's.
    [[ "$1" != */installs/*/node_modules/.bin/* ]]
}

# Prepend the directories of the project's installed mise tools
# (`mise bin-paths`: no install) to PATH for the current process, once per
# run: every check then runs the mise copy of go, gofmt, cargo, node, npm,
# task, shfmt, ... No-op without a mise config (mise is not called) or
# without mise. Always returns 0; when mise refused, cpf_mise_broken is
# true and CPF_MISE_ERROR says why.
cpf_mise_path_setup() {
    [[ "$_CPF_MISE_PATH_DONE" -eq 0 ]] || return 0
    _CPF_MISE_PATH_DONE=1
    # Asked again (after a sync): forget an earlier refusal and its answers.
    if cpf_mise_broken; then
        _CPF_MISE_STATE=""
        CPF_MISE_ERROR=""
    fi
    _CPF_MISE_WHICH_CACHE=""
    _CPF_MISE_DIRS=""
    _CPF_MISE_UNRESOLVED=""
    cpf_mise_active || return 0
    local errfile out="" dir prefix="" rc=0
    errfile="$(mktemp "${_CPF_TMP:-${TMPDIR:-/tmp}}/cpf-mise.XXXXXX")" || {
        _cpf_mise_no_tmp bin-paths
        return 0
    }
    out="$(_cpf_mise_run bin-paths 2>"$errfile")" || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        _cpf_mise_refused bin-paths "$rc" "$errfile"
        rm -f "$errfile"
        return 0
    fi
    # A tool mise cannot resolve is a warning on stderr and rc 0.
    _CPF_MISE_UNRESOLVED="$(sed -n 's/.*Failed to resolve tool version list for //p' "$errfile" | cut -c1-240)"
    rm -f "$errfile"
    while IFS= read -r dir; do
        [[ "$dir" == /* && -d "$dir" ]] || continue
        [[ ":$prefix:" == *":$dir:"* ]] && continue
        prefix="${prefix:+$prefix:}$dir"
    done <<<"$out"
    if [[ -n "$prefix" ]]; then
        _CPF_MISE_DIRS="$prefix"
        PATH="$prefix:$PATH"
        export PATH
    fi
    return 0
}

# cpf_mise_path_setup, with one stderr line when mise refused. For callers
# without their own report: the formatter hook, the toolchain sync.
cpf_mise_path_prefix() {
    [[ "$_CPF_MISE_PATH_DONE" -eq 0 ]] || return 0
    cpf_mise_path_setup
    if cpf_mise_broken; then
        echo "cpf: $CPF_MISE_ERROR" >&2
    fi
    return 0
}

# May the PATH copy of <binary> run, given that <tool> (default: the same
# name) can be pinned with mise? Yes when the project does not declare the
# tool with mise, when mise is not installed, or when the copy is mise's
# own. No when mise refused, or has no install. Needs cpf_mise_path_setup.
cpf_mise_path_ok() {
    local bin="$1" tool="${2:-$1}" found
    cpf_mise_active || cpf_mise_broken || return 0
    cpf_mise_declares "$tool" || return 0
    if cpf_mise_broken; then
        return 1
    fi
    found="$(command -v "$bin" 2>/dev/null)" || return 1
    [[ ":$_CPF_MISE_DIRS:" == *":$(dirname "$found"):"* ]] && return 0
    # An `os` restriction can exclude this machine: then mise has no say.
    [[ "$CPF_MISE_DECLARED_OS" -eq 1 ]] && ! cpf_mise_which "$bin"
}

# --- What mise resolves -------------------------------------------------------------

# A config key names a tool by its last component, without extras:
# `"aqua:koalaman/shellcheck"`, `"npm:prettier"`, `"pipx:black[jupyter]"`.
# Sets _CPF_MISE_SHORT.
_cpf_mise_short() {
    _CPF_MISE_SHORT="${1%%\[*}"
    _CPF_MISE_SHORT="${_CPF_MISE_SHORT##*:}"
    _CPF_MISE_SHORT="${_CPF_MISE_SHORT##*/}"
}

# What decided a version. Sets _CPF_MISE_KIND: project (a committed
# config), override (mise.local.toml, mise.<env>.toml, an environment
# variable, a config outside the project), or other (.tool-versions,
# .nvmrc, ...: not a mise pin; cpf installs the shellcheck that
# .tool-versions pins itself).
_cpf_mise_kind() {
    local src="$1"
    _CPF_MISE_KIND=project
    case "$src" in
        "") ;;
        /* | '$'*) _CPF_MISE_KIND=override ;;
        *.local.toml) _CPF_MISE_KIND=override ;;
        */conf.d/*.toml) ;;
        *)
            case "${src##*/}" in
                mise.toml | .mise.toml | config.toml) ;;
                mise.*.toml | .mise.*.toml | config.*.toml) _CPF_MISE_KIND=override ;;
                *.toml) ;;
                *) _CPF_MISE_KIND=other ;;
            esac
            ;;
    esac
}

# Ask mise what it resolves for the project (one `mise ls`). Sets
#   CPF_MISE_ROWS        tool SEP version SEP installed SEP source lines
#                        (source: project-relative config, `$NAME` of an
#                        environment variable, or an absolute path)
#   CPF_MISE_MISSING     "<tool> <version> <source>" lines: declared by the
#                        project, not installed
#   CPF_MISE_DRIFT       tool SEP message lines: declared by the project, but
#                        mise resolves another version, or nothing
#   CPF_MISE_LIST_ERROR  set when mise failed: installs unknown, never "none
#                        missing"
cpf_mise_missing_installs() {
    CPF_MISE_MISSING=""
    CPF_MISE_DRIFT=""
    CPF_MISE_ROWS=""
    CPF_MISE_LIST_ERROR=""
    if ! cpf_mise_active; then
        if [[ "$_CPF_MISE_STATE" == failed ]]; then
            CPF_MISE_LIST_ERROR="$CPF_MISE_ERROR"
        fi
        return 0
    fi
    local errfile out="" root rc=0
    root="$(cd -P "$CPF_PROJECT_ROOT" 2>/dev/null && pwd -P)" || root="$CPF_PROJECT_ROOT"
    errfile="$(mktemp "${_CPF_TMP:-${TMPDIR:-/tmp}}/cpf-mise.XXXXXX")" || {
        _cpf_mise_no_tmp ls
        CPF_MISE_LIST_ERROR="$CPF_MISE_ERROR"
        return 0
    }
    out="$(_cpf_mise_run ls --current --json 2>"$errfile")" || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        _cpf_mise_refused "ls --current --json" "$rc" "$errfile"
        if [[ "$_CPF_MISE_STATE" == failed ]]; then
            CPF_MISE_LIST_ERROR="$CPF_MISE_ERROR"
        fi
        rm -f "$errfile"
        return 0
    fi
    rm -f "$errfile"
    # Empty output is not "no tools": mise prints {} for that.
    if [[ -z "$out" ]] || ! CPF_MISE_ROWS="$(jq -r --arg root "$root/" --arg sep "$_CPF_MISE_SEP" '
        if type == "object" then
          to_entries[] | .key as $t | (.value // [])[]
          | (if .source.type == "environment" then "$" + (.source.key // "MISE_ENV")
             else ((.source.path // "") | ltrimstr($root)) end) as $src
          | "\($t)\($sep)\(.version // .requested_version // "?")\($sep)\(.installed == true)\($sep)\($src)"
        else error("not an object") end' <<<"$out" 2>/dev/null)"; then
        CPF_MISE_ROWS=""
        _CPF_MISE_STATE=failed
        CPF_MISE_ERROR="mise ls --current --json gave output cpf cannot read; installs unknown"
        CPF_MISE_LIST_ERROR="$CPF_MISE_ERROR"
        return 0
    fi
    _cpf_mise_compare
    return 0
}

# Compare CPF_MISE_ROWS with what the project declares.
_cpf_mise_compare() {
    local tool version inst src key short found ok last_v last_src msg
    while IFS="$_CPF_MISE_SEP" read -r tool version inst src; do
        [[ -n "$tool" && "$inst" != true ]] || continue
        _cpf_mise_kind "$src"
        [[ "$_CPF_MISE_KIND" == other ]] && continue
        if [[ "$_CPF_MISE_KIND" == override ]]; then
            # Not the project's business, unless it stands in for a pin
            # with the same version; another version is drift, below.
            _cpf_mise_short "$tool"
            cpf_mise_pin "$_CPF_MISE_SHORT" || continue
            _cpf_mise_accepts "$version" override || continue
        fi
        [[ -n "$src" ]] || src="${_CPF_MISE_CONFIG#"$CPF_PROJECT_ROOT"/}"
        CPF_MISE_MISSING+="${CPF_MISE_MISSING:+$'\n'}$tool $version $src"
    done <<<"$CPF_MISE_ROWS"

    while IFS= read -r key; do
        [[ -n "$key" ]] || continue
        _cpf_mise_short "$key"
        short="$_CPF_MISE_SHORT"
        cpf_mise_pin "$short" || continue
        found=0 ok=0 last_v="" last_src=""
        while IFS="$_CPF_MISE_SEP" read -r tool version inst src; do
            [[ -n "$tool" ]] || continue
            _cpf_mise_short "$tool"
            [[ "$_CPF_MISE_SHORT" == "$short" ]] || continue
            found=1
            _cpf_mise_kind "$src"
            if _cpf_mise_accepts "$version" "$_CPF_MISE_KIND"; then
                ok=1
                break
            fi
            last_v="$version" last_src="$src"
        done <<<"$CPF_MISE_ROWS"
        [[ "$ok" -eq 1 ]] && continue
        if [[ "$found" -eq 1 ]]; then
            msg="${CPF_MISE_PIN_SOURCE:-$CPF_MISE_DECLARED_IN} pins ${CPF_MISE_PIN:-$CPF_MISE_DECLARED} but mise resolves $last_v"
            if [[ -n "$last_src" && "$last_src" != "$CPF_MISE_DECLARED_IN" ]]; then
                msg+=" (from $last_src)"
            fi
        else
            # Unlisted: excluded by its own `os` list is fine.
            [[ "$CPF_MISE_DECLARED_OS" -eq 1 ]] && continue
            msg="$CPF_MISE_DECLARED_IN declares it but mise does not resolve it here (check disable_tools and mise ls --current)"
            while IFS= read -r tool; do
                if [[ "$tool" == "$key: "* ]]; then
                    msg="$CPF_MISE_DECLARED_IN declares it but mise cannot resolve it: ${tool#"$key: "}"
                    break
                fi
            done <<<"$_CPF_MISE_UNRESOLVED"
        fi
        CPF_MISE_DRIFT+="${CPF_MISE_DRIFT:+$'\n'}$key$_CPF_MISE_SEP$msg"
    done <<<"$(cpf_mise_toml_tools)"
    return 0
}

# Does a resolved version honor the declaration cpf_mise_pin just read? An
# exact pin must match. A partial version ("22") can resolve to any 22.x;
# only an override can break it. Anything else (latest, lts, prefix:) is
# not compared.
_cpf_mise_accepts() {
    local v="$1" kind="$2"
    if [[ -n "$CPF_MISE_PIN" ]]; then
        # mise.toml and mise.lock disagreeing is pins.sh's finding.
        [[ "$v" == "$CPF_MISE_PIN" || "$v" == "$CPF_MISE_DECLARED" ]]
        return
    fi
    [[ "$kind" == override && "$CPF_MISE_DECLARED" =~ ^[0-9]+(\.[0-9]+)*$ ]] || return 0
    [[ "$v" == "$CPF_MISE_DECLARED" || "$v" == "$CPF_MISE_DECLARED".* ]]
}

# For verify.sh, in its toolchain gate: put the mise tools on PATH and
# compare what mise resolves with the pins. One FAIL line when mise refused
# (CPF_MISE_FATAL=1: nothing after this may run, the pinned tools are
# unknown), else one per declared tool that is not installed or resolves to
# another version. Sets CPF_MISE_FAILED (count), CPF_MISE_FAILED_TOOLS
# (short names), and _CPF_OUT (the lines, for the gate record). No output
# and no mise call without an active mise; always returns 0.
# <later>: do not report the missing installs, only set CPF_MISE_PENDING. The
# toolchain-stamp gate says "stale" for them, with the command that installs
# everything; cpf_mise_pending reports them when it did not.
CPF_MISE_PENDING=""
cpf_mise_check_installs() { # [later]
    CPF_MISE_PENDING=""
    CPF_MISE_FAILED=0
    CPF_MISE_FATAL=0
    CPF_MISE_FAILED_TOOLS=""
    _CPF_OUT=""
    cpf_mise_active || return 0
    cpf_mise_path_setup
    cpf_mise_broken || cpf_mise_missing_installs
    if cpf_mise_broken; then
        CPF_MISE_FATAL=1
        _cpf_mise_fail_line "$CPF_MISE_ERROR"
        return 0
    fi
    local tool msg
    CPF_MISE_PENDING="$CPF_MISE_MISSING"
    [[ "${1:-}" == later ]] || cpf_mise_pending
    while IFS="$_CPF_MISE_SEP" read -r tool msg; do
        [[ -n "$tool" ]] || continue
        _cpf_mise_fail_line "$tool: $msg" "$tool"
    done <<<"$CPF_MISE_DRIFT"
    return 0
}

# One FAIL line per tool in CPF_MISE_PENDING. Adds to CPF_MISE_FAILED.
cpf_mise_pending() {
    local tool version src
    while read -r tool version src; do
        [[ -n "$tool" ]] || continue
        _cpf_mise_fail_line "$tool $version is pinned in $src but not installed; run: mise install" "$tool"
    done <<<"$CPF_MISE_PENDING"
    CPF_MISE_PENDING=""
}

_cpf_mise_fail_line() { # <message> [tool]
    echo "  FAIL: $1" >&2
    _CPF_OUT+="  FAIL: $1"$'\n'
    CPF_MISE_FAILED=$((CPF_MISE_FAILED + 1))
    if [[ -n "${2:-}" ]]; then
        _cpf_mise_short "$2"
        CPF_MISE_FAILED_TOOLS+="$_CPF_MISE_SHORT"$'\n'
    fi
    return 0
}

# --- Pins declared in the mise configs (file reads only) ----------------------------

# Every tool the project's configs declare, highest precedence first, as
# file SEP key SEP version SEP os lines: `[tools]` keys, `[tools.<key>]`
# tables, and dotted keys. version is the raw value (the first of an array,
# `version` of a table); os is 1 when the declaration has an `os` list. Kept
# for the run in _CPF_MISE_DECLS.
_CPF_MISE_DECLS=""
_CPF_MISE_DECLS_FOR=""
_cpf_mise_decls() {
    [[ "$_CPF_MISE_DECLS_FOR" != "$CPF_PROJECT_ROOT" ]] || return 0
    local files=() f
    _CPF_MISE_DECLS=""
    _CPF_MISE_DECLS_FOR="$CPF_PROJECT_ROOT"
    while IFS= read -r f; do
        [[ -n "$f" ]] && files+=("$CPF_PROJECT_ROOT/$f")
    done <<<"$(cpf_mise_configs)"
    [[ "${#files[@]}" -gt 0 ]] || return 0
    _CPF_MISE_DECLS="$(awk -v sq="'" -v rootlen="$((${#CPF_PROJECT_ROOT} + 1))" '
        # Take one key off the front of S: quoted, or up to a dot, bracket,
        # equals sign or blank. Sets KEY and S; MORE is 1 when a dot (and so
        # another key) follows.
        function takekey(   q, i) {
            sub(/^[ \t]+/, "", S)
            q = substr(S, 1, 1)
            if (q == "\"" || q == sq) {
                i = index(substr(S, 2), q)
                KEY = substr(S, 2, i - 1)
                S = substr(S, i + 2)
            } else {
                match(S, /^[^].= \t]*/)
                KEY = substr(S, 1, RLENGTH)
                S = substr(S, RLENGTH + 1)
            }
            MORE = 0
            sub(/^[ \t]+/, "", S)
            if (substr(S, 1, 1) == ".") { MORE = 1; S = substr(S, 2) }
            return KEY
        }
        function firststr(s,   d, dl, q, ql) {
            d = match(s, /"[^"]*"/); dl = RLENGTH
            q = match(s, sq "[^" sq "]*" sq); ql = RLENGTH
            if (d > 0 && (q == 0 || d < q)) return substr(s, d + 1, dl - 2)
            if (q > 0) return substr(s, q + 1, ql - 2)
            return ""
        }
        # The version in a value or an array line: `version` of a table,
        # else the first string.
        function versionof(s) {
            if (match(s, /(^|[{, \t])version[ \t]*=/)) return firststr(substr(s, RSTART + RLENGTH))
            if (s ~ /^[ \t]*\{/) return ""
            return firststr(s)
        }
        function declare(k) {
            if (k == "" || (k in seen)) return
            seen[k] = 1
            ver[k] = ""
            order[++n] = k
        }
        function setver(k, v) { if (ver[k] == "" && v != "") ver[k] = v }
        function flush_file(   i, k) {
            for (i = 1; i <= n; i++) {
                k = order[i]
                print file "\037" k "\037" ver[k] "\037" ((k in osl) ? 1 : 0)
                delete seen[k]; delete ver[k]; delete osl[k]; delete order[i]
            }
            n = 0
        }
        FNR == 1 {
            flush_file()
            file = substr(FILENAME, rootlen + 1)
            depth = 0; inarr = 0; arrtool = ""; ml = ""
        }
        { sub(/\r$/, "") }
        ml != "" { if (index($0, ml)) ml = ""; next }
        inarr {
            if (arrtool != "" && $0 !~ /^[ \t]*#/) setver(arrtool, versionof($0))
            if ($0 ~ /\]/) inarr = 0
            next
        }
        /^[ \t]*(#|$)/ { next }
        /^[ \t]*\[/ {
            S = $0
            sub(/^[ \t]*\[+/, "", S)
            depth = 0
            do { path[++depth] = takekey() } while (MORE)
            if (depth >= 2 && path[1] == "tools") declare(path[2])
            next
        }
        /=/ {
            S = $0
            d = depth
            do { path[++d] = takekey() } while (MORE)
            if (substr(S, 1, 1) != "=") next
            val = substr(S, 2)
            sub(/^[ \t]+/, "", val)
            q = substr(val, 1, 3)
            if (q == "\"\"\"" || q == sq sq sq) {
                if (!index(substr(val, 4), q)) ml = q
                next
            }
            tool = ""
            if (path[1] == "tools" && d >= 2) {
                declare(path[2])
                if (d == 2) {
                    tool = path[2]
                    if (match(val, /^\{.*\}/)) val = substr(val, 1, RLENGTH)
                    if (val ~ /[{, \t]os[ \t]*=/) osl[tool] = 1
                    setver(tool, versionof(val))
                } else if (d == 3 && path[3] == "version") {
                    setver(path[2], firststr(val))
                } else if (d == 3 && path[3] == "os") {
                    osl[path[2]] = 1
                }
            }
            if (val ~ /^\[/ && val !~ /\]/) { inarr = 1; arrtool = tool }
        }
        END { flush_file() }
    ' "${files[@]}")" || _CPF_MISE_DECLS=""
    return 0
}

# Find the declaration of <tool>, by the last component of its key; the
# highest-precedence config wins. Sets CPF_MISE_DECLARED_IN (the config),
# CPF_MISE_DECLARED (the raw version) and CPF_MISE_DECLARED_OS; returns 1
# when no project config declares it.
cpf_mise_declares() {
    local file key version os short_was="${_CPF_MISE_SHORT:-}"
    CPF_MISE_DECLARED=""
    CPF_MISE_DECLARED_IN=""
    CPF_MISE_DECLARED_OS=0
    _cpf_mise_decls
    [[ -n "$_CPF_MISE_DECLS" ]] || return 1
    while IFS="$_CPF_MISE_SEP" read -r file key version os; do
        _cpf_mise_short "$key"
        if [[ "$_CPF_MISE_SHORT" == "$1" ]]; then
            CPF_MISE_DECLARED="$version"
            CPF_MISE_DECLARED_IN="$file"
            CPF_MISE_DECLARED_OS="$os"
            _CPF_MISE_SHORT="$short_was"
            return 0
        fi
    done <<<"$_CPF_MISE_DECLS"
    _CPF_MISE_SHORT="$short_was"
    return 1
}

# Every tool key the project's configs declare, as written (quotes
# removed), once each, one per line.
cpf_mise_toml_tools() {
    _cpf_mise_decls
    awk -F "$_CPF_MISE_SEP" 'NF > 1 && !seen[$2]++ { print $2 }' <<<"$_CPF_MISE_DECLS"
}

# Raw version the project's configs ask for. Empty when not declared.
cpf_mise_toml_version() {
    if cpf_mise_declares "$1"; then
        printf '%s\n' "$CPF_MISE_DECLARED"
    fi
    return 0
}

# Version locked for <tool> in the lockfile of the config that declares it
# (`[tools.<key>]` or `[[tools.<key>]]` with `version = "<v>"`, the first
# entry wins). Empty when not locked.
cpf_mise_lock_version() {
    local tool="$1" lock
    cpf_mise_declares "$tool" || return 0
    lock="$(_cpf_mise_lock_for "$CPF_MISE_DECLARED_IN")"
    [[ -n "$lock" ]] || return 0
    awk -v t="$tool" -v sq="'" '
        function keyname(k) {
            sub(/\[.*$/, "", k)
            sub(/.*:/, "", k)
            sub(/.*\//, "", k)
            return k
        }
        { sub(/\r$/, "") }
        /^[ \t]*\[/ {
            sect = $0
            sub(/^[ \t]*\[+[ \t]*/, "", sect)
            hit = 0
            if (sect ~ /^tools\./) {
                k = substr(sect, 7)
                q = substr(k, 1, 1)
                if (q == "\"" || q == sq) {
                    k = substr(k, 2)
                    rest = substr(k, index(k, q) + 1)
                    k = substr(k, 1, index(k, q) - 1)
                } else {
                    match(k, /^[^]. \t]*/)
                    rest = substr(k, RLENGTH + 1)
                    k = substr(k, 1, RLENGTH)
                }
                hit = (keyname(k) == t && rest !~ /^[ \t]*\./)
            }
            next
        }
        hit && /^[ \t]*version[ \t]*=/ {
            v = $0
            sub(/^[^=]*=[ \t]*/, "", v)
            gsub("[\"" sq "]", "", v)
            sub(/[ \t]+#.*$/, "", v)
            gsub(/[ \t]/, "", v)
            print v
            exit
        }
    ' "$CPF_PROJECT_ROOT/$lock"
}

# Return 0 if <v> is one exact version (X.Y.Z). "latest", "22", "3.x",
# and ranges are not pins.
cpf_mise_exact() {
    [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

# The version mise pins <tool> to: the locked version when the declaring
# config's lockfile locks one, else the config's when it is exact. Returns 1
# when no project config declares the tool. Sets CPF_MISE_PIN (empty when
# there is no exact version), CPF_MISE_PIN_SOURCE (mise.lock / mise.toml),
# CPF_MISE_LOCKED, CPF_MISE_LOCKED_IN, and what cpf_mise_declares sets.
cpf_mise_pin() {
    local tool="$1"
    CPF_MISE_PIN=""
    CPF_MISE_PIN_SOURCE=""
    CPF_MISE_LOCKED=""
    CPF_MISE_LOCKED_IN=""
    cpf_mise_declares "$tool" || return 1
    CPF_MISE_LOCKED_IN="$(_cpf_mise_lock_for "$CPF_MISE_DECLARED_IN")"
    if [[ -n "$CPF_MISE_LOCKED_IN" ]]; then
        CPF_MISE_LOCKED="$(cpf_mise_lock_version "$tool")"
    fi
    if cpf_mise_exact "$CPF_MISE_LOCKED"; then
        CPF_MISE_PIN="$CPF_MISE_LOCKED"
        CPF_MISE_PIN_SOURCE="$CPF_MISE_LOCKED_IN"
    elif cpf_mise_exact "$CPF_MISE_DECLARED"; then
        CPF_MISE_PIN="$CPF_MISE_DECLARED"
        CPF_MISE_PIN_SOURCE="$CPF_MISE_DECLARED_IN"
    fi
    return 0
}

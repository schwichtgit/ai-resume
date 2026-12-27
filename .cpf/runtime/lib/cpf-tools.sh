#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2034  # CPF_TOOL_* are outputs read by the sourcing script
# cpf-tools.sh -- tool resolution, glob matching, and policy file sets for
# the cpf checks runtime (.cpf/runtime/). Sourced by verify.sh and by the
# boundary shims; never executed directly.
#
# Path rules (the runtime runs in downstream projects, which have no
# plugin source tree):
#   - Project paths come from CPF_PROJECT_ROOT (set by the caller from
#     $CLAUDE_PROJECT_DIR, else cpf_find_project). Never derived from this
#     file's location.
#   - Runtime-internal paths come from this file's own directory.
#
# Tool resolution never silently uses a different version than the
# project pins. It only looks at files, so it stays cheap enough for every
# hook run; pins.sh compares running versions against the pins.
#   python tools  <svc>/.venv/bin/<tool>; else, when the nearest uv.lock
#                 lists the tool, the .venv beside that lock or `uv run
#                 --frozen`; otherwise unavailable (never $PATH).
#   node tools    <node root>/node_modules/.bin/<bin>, where the node root
#                 is policy "node": {"root": "<dir>"} (default: the project
#                 root, for monorepos whose tooling lives in e.g. frontend/).
#                 A workspace package without its own lockfile also uses the
#                 project root's node_modules. An installed version other
#                 than the exact one package.json declares is a broken pin.
#                 Else $PATH, reported as unpinned; otherwise unavailable.
#   ShellCheck    the version in <root>/.tool-versions, installed from the
#                 upstream release and checksum-verified; else shellcheck-py
#                 when <root>/uv.lock lists it (.venv, else uv run); else
#                 $PATH, reported as unpinned; otherwise unavailable.
# With a project mise config and mise on PATH (lib/cpf-mise.sh; without
# either, nothing below calls mise), a tool the config declares comes from
# mise or is a broken pin; $PATH is never tried for it:
#   python tools  `mise which <tool>` before .venv and uv.
#   node tools    node_modules when package.json declares the tool too, run
#                 with `mise which node`'s directory first on PATH; else
#                 `mise which <bin>`.
#   ShellCheck    `mise which shellcheck` (no cpf download).
# CPF_TOOL_SOURCE names where the tool came from. CPF_TOOL_PIN_ERROR is set
# when the project declares a pin that cannot be honored (pinned version
# not installable, locked package not installed); verify.sh fails on it at
# the ci boundary instead of running the fallback.

# CDPATH: with it set, cd prints the directory it goes to.
CPF_RUNTIME_LIB_DIR="$(CDPATH='' cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=lib/cpf-mise.sh
# shellcheck disable=SC1091
source "$CPF_RUNTIME_LIB_DIR/cpf-mise.sh"

# --- jq ---------------------------------------------------------------------

# Return 0 when jq runs, else 1 with the reason and what to do as
# CPF_JQ_PROBLEM. A shim of mise or asdf can be on PATH and fail on every call.
CPF_JQ_PROBLEM=""
cpf_jq_works() {
    local at err
    ! jq -n . >/dev/null 2>&1 || return 0
    if ! at="$(command -v jq 2>/dev/null)"; then
        CPF_JQ_PROBLEM="jq not found; checks cannot run. Install it (macOS: brew install jq; Debian, Ubuntu: apt-get install jq)"
        return 1
    fi
    err="$(jq -n . 2>&1 >/dev/null </dev/null || true)"
    if grep -qi 'not trusted' <<<"$err"; then
        cpf_mise_untrusted "$err"
        CPF_JQ_PROBLEM="$CPF_MISE_ERROR (jq comes from mise; checks cannot run without it)"
    elif grep -qiE 'no version is set|not currently active' <<<"$err"; then
        CPF_JQ_PROBLEM="jq does not run: $at is a version manager's shim, and no jq version is set here; checks cannot run."
        # A config that mise was told to ignore says nothing: no "not trusted".
        if [[ "$at" == */mise/shims/* ]] && cpf_mise_declares jq; then
            # Above the project (a commit hook starts at the top of the
            # repository) the shim does not see that config.
            if cpf_mise_which jq; then
                PATH="${CPF_MISE_PATH%/*}:$PATH"
                export PATH
                ! jq -n . >/dev/null 2>&1 || { CPF_JQ_PROBLEM="" && return 0; }
            fi
            if cpf_mise_broken; then
                CPF_JQ_PROBLEM="$CPF_MISE_ERROR (jq comes from mise; checks cannot run without it)"
            else
                CPF_JQ_PROBLEM+=" The project's mise config has jq, but mise does not use that config; review it, then run: cd $(printf '%q' "$CPF_PROJECT_ROOT") && mise trust $(printf '%q' "$(cpf_mise_config)") && mise install"
            fi
        else
            CPF_JQ_PROBLEM+=" Set one (for example: mise use -g jq) or install jq"
        fi
    else
        # The first line that is not blank.
        err="${err#"${err%%[![:space:]]*}"}"
        err="${err%%$'\n'*}"
        CPF_JQ_PROBLEM="jq does not run ($at)${err:+: ${err:0:240}}; checks cannot run (run /cpf:specforge doctor)"
    fi
    return 1
}

# --- Which project ----------------------------------------------------------

# _cpf_git_top <physical dir>: the top of the checkout that holds <dir>, as
# CPF_GIT_TOP (empty outside one), and the nearest directory from <dir> up to
# there with a .cpf/, as _CPF_NEAR (empty when there is none). Looks at the
# file system; git is asked only when there is no .git entry (GIT_DIR).
CPF_GIT_TOP=""
_CPF_NEAR=""
_cpf_git_top() {
    local dir="$1"
    CPF_GIT_TOP=""
    _CPF_NEAR=""
    while [[ -n "$dir" ]]; do
        [[ -n "$_CPF_NEAR" || ! -d "$dir/.cpf" ]] || _CPF_NEAR="$dir"
        if [[ -e "$dir/.git" ]]; then
            CPF_GIT_TOP="$dir"
            return 0
        fi
        dir="${dir%/*}"
    done
    CPF_GIT_TOP="$(git -C "$1" rev-parse --show-toplevel 2>/dev/null)" || CPF_GIT_TOP=""
    [[ -z "$CPF_GIT_TOP" ]] || CPF_GIT_TOP="$(CDPATH='' cd -P "$CPF_GIT_TOP" && pwd -P)"
    [[ -n "$CPF_GIT_TOP" && "$_CPF_NEAR/" == "$CPF_GIT_TOP"/* ]] || _CPF_NEAR=""
}

# Return 0 if the given pyproject.toml has the `[tool.<name>]` section.
cpf_pyproject_has_section() {
    local svc_dir="$1" section="$2"
    local pyproject="$svc_dir/pyproject.toml"
    # Without a process for most: a repository can hold hundreds of services.
    [[ -f "$pyproject" && "$(<"$pyproject")" == *"[tool.$section"* ]] || return 1
    grep -qE "^\[tool\.${section}(\..*)?\]" "$pyproject"
}

# Read the per-service opt-out list from `[tool.cpf.hooks] skip = [...]` in
# the given service's pyproject.toml, one tool name per line. awk only -- no
# Python or jq. Missing file or missing section => empty output.
cpf_pyproject_skip_list() {
    local pyproject="$1/pyproject.toml"
    [[ -f "$pyproject" ]] || return 0
    awk -v sq="'" '
        !in_list && /^[ \t]*\[/ { in_section = ($0 ~ /^[ \t]*\[tool\.cpf\.hooks\]/); next }
        in_section && !in_list && /^[ \t]*skip[ \t]*=/ { in_list = 1; first = 1; sub(/^[^=]*=/, "") }
        in_list {
            sub(/#.*$/, "")
            if ($0 ~ /\]/ || (first && $0 !~ /\[/)) in_list = 0
            first = 0
            n = split($0, parts, ",")
            for (i = 1; i <= n; i++) {
                gsub("[][ \t\r\"" sq "]", "", parts[i])
                if (parts[i] != "") print parts[i]
            }
        }
    ' "$pyproject"
}

# Return 0 for a directory (project-relative) whose projects are not this
# project's: dependencies, test fixtures, and what cpf and Claude Code keep.
# The built-in walk and the toolchain (cpf-toolchain.sh) leave them out.
cpf_foreign_dir() {
    case "/$1/" in
        */node_modules/* | */vendor/* | */testdata/* | */fixtures/* | */__fixtures__/*) return 0 ;;
        /.cpf/* | /.claude/*) return 0 ;;
    esac
    return 1
}

# Which configuration files a linter searches for in the parents of a file.
# _cpf_has_config <tool> <dir>: is there one in <dir>? The first is enough.
_cpf_has_config() {
    local tool="$1" at="$2" f rc
    case "$tool" in
        prettier)
            for f in "$at"/.prettierrc "$at"/.prettierrc.* "$at"/prettier.config.*; do
                [[ ! -f "$f" ]] || { _CPF_CONFIG="$f"; return 0; }
            done
            for f in "$at/package.json" "$at/package.yaml"; do
                if [[ -f "$f" ]] && grep -qE '^prettier[[:space:]]*:|"prettier"[[:space:]]*:' "$f"; then
                    # Not the version in the dependencies.
                    # Only jq's own "no" (1) is one: a jq that does not run
                    # must not make a config disappear.
                    rc=0
                    [[ "$f" == *.yaml ]] || jq -e 'has("prettier")' "$f" >/dev/null 2>&1 || rc=$?
                    if [[ "$rc" -ne 1 ]]; then
                        _CPF_CONFIG="$f"
                        return 0
                    fi
                fi
            done
            ;;
        shellcheck)
            for f in "$at/.shellcheckrc" "$at/shellcheckrc"; do
                [[ ! -f "$f" ]] || { _CPF_CONFIG="$f"; return 0; }
            done
            ;;
        ruff | black)
            if [[ "$tool" == ruff ]]; then
                for f in "$at/ruff.toml" "$at/.ruff.toml"; do
                    [[ ! -f "$f" ]] || { _CPF_CONFIG="$f"; return 0; }
                done
            fi
            ! cpf_pyproject_has_section "$at" "$tool" || { _CPF_CONFIG="$at/pyproject.toml"; return 0; }
            ;;
        eslint)
            for f in "$at"/.eslintrc "$at"/.eslintrc.*; do
                [[ ! -f "$f" ]] || { _CPF_CONFIG="$f"; return 0; }
            done
            ;;
        golangci)
            for f in "$at"/.golangci.{yml,yaml,toml,json}; do
                [[ ! -f "$f" ]] || { _CPF_CONFIG="$f"; return 0; }
            done
            ;;
        go) [[ ! -f "$at/go.work" ]] || { _CPF_CONFIG="$at/go.work"; return 0; } ;;
    esac
    return 1
}

# _cpf_config_outside <tool> <top>: is there one the tool would find above
# <top>, or its user-wide one? Sets _CPF_CONFIG.
_cpf_config_outside() {
    local tool="$1" dir="$2" f home="${HOME:-/nonexistent}" user
    user="${XDG_CONFIG_HOME:-$home/.config}"
    while [[ -n "$dir" ]]; do
        dir="${dir%/*}"
        ! _cpf_has_config "$tool" "$dir" || return 0
    done
    case "$tool" in
        shellcheck) set -- "$home/.shellcheckrc" "$user/shellcheckrc" ;;
        ruff) set -- "$user"/ruff/{ruff,.ruff,pyproject}.toml "$home/Library/Application Support/ruff"/{ruff,.ruff,pyproject}.toml ;;
        black) set -- "$user/black" ;;
        golangci) set -- "$home"/.golangci.{yml,yaml,toml,json} ;;
        *) set -- ;;
    esac
    for f in "$@"; do
        [[ ! -f "$f" ]] || { _CPF_CONFIG="$f"; return 0; }
    done
    return 1
}

# _cpf_neutral_args <tool> <dir> <top>: sets CPF_NEUTRAL to the arguments that
# make a tool use its defaults instead of a configuration outside <top>. ruff
# and black still take the oldest Python from the project's requires-python,
# which they otherwise read themselves.
CPF_NEUTRAL=()
_cpf_neutral_args() {
    local dir="$2" text re='requires-python[[:space:]]*=[[:space:]]*["'"'"'][^"'"'"']*(>=|==|~=)[[:space:]]*3\.([0-9]+)'
    CPF_NEUTRAL=()
    case "$1" in
        prettier) CPF_NEUTRAL=(--config /dev/null) ;;
        shellcheck) CPF_NEUTRAL=(--norc) ;;
        ruff) CPF_NEUTRAL=(--isolated) ;;
        black) CPF_NEUTRAL=(--config /dev/null) ;;
        *) return 0 ;;
    esac
    [[ "$1" == ruff || "$1" == black ]] || return 0
    while :; do
        if [[ -f "$dir/pyproject.toml" ]]; then
            text="$(<"$dir/pyproject.toml")"
            # Only versions every release of the tools takes: older ones as
            # the oldest, newer ones not at all.
            if [[ "$text" =~ $re && "${#BASH_REMATCH[2]}" -le 2 ]]; then
                text="$((10#${BASH_REMATCH[2]}))"
                [[ "$text" -ge 7 ]] || text=7
                [[ "$text" -gt 13 ]] || CPF_NEUTRAL+=(--target-version "py3$text")
            fi
            return 0
        fi
        [[ "$dir" == "$3"/* ]] || return 0
        dir="${dir%/*}"
    done
}

# cpf_neutral_config <tool> <file> <project>: CPF_NEUTRAL for a formatter, as
# in verify.sh: empty, unless no configuration between the file and the top of
# its repository applies to it (of the project, outside a repository) and one
# outside would.
cpf_neutral_config() {
    local tool="$1" dir at _CPF_CONFIG="" CPF_GIT_TOP="" _CPF_NEAR=""
    CPF_NEUTRAL=()
    dir="$(CDPATH='' cd -P "$(dirname -- "$2")" 2>/dev/null && pwd -P)" || return 0
    _cpf_git_top "$dir"
    [[ -n "$CPF_GIT_TOP" ]] || CPF_GIT_TOP="$(CDPATH='' cd -P "$3" && pwd -P)" || return 0
    at="$dir"
    while :; do
        ! _cpf_has_config "$tool" "$at" || return 0
        [[ "$at" == "$CPF_GIT_TOP"/* ]] || break
        at="${at%/*}"
    done
    ! _cpf_config_outside "$tool" "$CPF_GIT_TOP" || _cpf_neutral_args "$tool" "$dir" "$CPF_GIT_TOP"
}

# cpf_find_project [dir] [session] [script dir]: the one rule for which project a command
# or hook works on, for a <dir> (default: the current directory). A project
# is a directory with a .cpf/, at the top of the repository or below; one
# repository can hold several.
#   1. CLAUDE_PROJECT_DIR, when <dir> is inside it. In another worktree of
#      the same repository: the same directory there.
#   2. The nearest directory with a .cpf/, from <dir> up to the top of the
#      checkout.
#   3. <session> given (what to check at the end of a turn, not whose file
#      this is): the session's project all the same.
#   4. <script dir> given, a .cpf/runtime or .cpf/scripts in this checkout:
#      its project (`bash app/.cpf/runtime/pins.sh status` from above app/).
#   5. The top of the checkout; outside a repository, or in one that has
#      nothing to do with CLAUDE_PROJECT_DIR: CLAUDE_PROJECT_DIR, else <dir>.
cpf_find_project() {
    local dir="${1:-$PWD}" project="${CLAUDE_PROJECT_DIR:-}" dir_p top near
    local project_p project_top there res script=""
    dir_p="$(CDPATH='' cd -P "$dir" 2>/dev/null && pwd -P)" || dir_p=""
    [[ -z "$dir_p" ]] || _cpf_git_top "$dir_p"
    top="$CPF_GIT_TOP" near="$_CPF_NEAR"
    if [[ -n "$top" && -z "$near" ]]; then
        case "${3:-}" in
            */.cpf/runtime | */.cpf/scripts)
                script="$(CDPATH='' cd -P "${3%/.cpf/*}" 2>/dev/null && pwd -P)" || script=""
                [[ "$script/" == "$top"/* ]] || script=""
                ;;
            .cpf/runtime | .cpf/scripts) script="$dir_p" ;;
        esac
    fi
    if [[ -z "$dir_p" || -z "$top" ]]; then
        printf '%s\n' "${project:-$dir}"
        return 0
    elif [[ -z "$project" ]]; then
        printf '%s\n' "${near:-${script:-$top}}"
        return 0
    fi
    project_p="$(CDPATH='' cd -P "$project" 2>/dev/null && pwd -P)" || project_p=""
    CPF_GIT_TOP=""
    [[ -z "$project_p" ]] || _cpf_git_top "$project_p"
    project_top="$CPF_GIT_TOP"
    if [[ -z "$project_top" ]] || { [[ "$project_top" != "$top" ]] \
        && [[ "$(_cpf_git_common "$project_top")" != "$(_cpf_git_common "$top")" ]]; }; then
        printf '%s\n' "$project"
        return 0
    fi
    there="$top${project_p#"$project_top"}"
    if [[ -d "$there/.cpf" && "$dir_p/" == "$there"/* ]]; then
        res="$there"
    elif [[ -n "$near" ]]; then
        res="$near"
    elif [[ "${2:-}" == session && -d "$there/.cpf" ]]; then
        res="$there"
    else
        res="${script:-$top}"
    fi
    # The caller's spelling: edited paths and globs are compared with it.
    [[ "$res" != "$project_p" ]] || res="$project"
    printf '%s\n' "$res"
}
_cpf_git_common() {
    (CDPATH='' cd "$1" && unset GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE \
        && CDPATH='' cd -P "$(git rev-parse --git-common-dir)" && pwd -P) 2>/dev/null || true
}

# cpf_project_suffix <project root>: what tells the files that cpf keeps in
# the git dir for one project from another's, as CPF_PROJECT_SUFFIX: empty
# for a project at the top of the repository, "@<path>" below it, with "%"
# and "/" written as %25 and %2F. Sets CPF_PROJECT_SUB, the path itself.
CPF_PROJECT_SUB=""
CPF_PROJECT_SUFFIX=""
cpf_project_suffix() {
    local root="$1" s
    CPF_PROJECT_SUB=""
    CPF_PROJECT_SUFFIX=""
    # The usual case, without a process.
    [[ ! -e "$root/.git" ]] || return 0
    root="$(CDPATH='' cd -P "$root" 2>/dev/null && pwd -P)" || return 0
    _cpf_git_top "$root"
    [[ -n "$CPF_GIT_TOP" && "$root" == "$CPF_GIT_TOP"/* ]] || return 0
    CPF_PROJECT_SUB="${root#"$CPF_GIT_TOP"/}"
    s="${CPF_PROJECT_SUB//%/%25}"
    s="${s//\//%2F}"
    # File names end at 255 bytes.
    if [[ "${#s}" -gt 180 ]]; then
        s="%$(git hash-object --stdin <<<"$CPF_PROJECT_SUB")"
    fi
    CPF_PROJECT_SUFFIX="@$s"
}

# --- Processes --------------------------------------------------------------

# "<pid> <parent pid>" of every process: /proc, else ps.
_cpf_ps() {
    local f stat rest
    if [[ -r /proc/self/stat ]]; then
        for f in /proc/[0-9]*/stat; do
            stat=""
            { IFS= read -r -d '' stat <"$f"; } 2>/dev/null || true
            [[ -n "$stat" ]] || continue
            rest="${stat##*) }"
            rest="${rest#* }"
            printf '%s %s\n' "${stat%% *}" "${rest%% *}"
        done
    else
        ps -A -o pid= -o ppid= 2>/dev/null || true
    fi
}

# Every descendant of the given pids.
_cpf_descendants() {
    _cpf_ps | awk -v roots="$*" '
        { kids[$2] = kids[$2] " " $1 }
        END {
            n = split(roots, queue, " ")
            for (i = 1; i <= n; i++) seen[queue[i]] = 1
            for (i = 1; i <= n; i++) {
                k = split(kids[queue[i]], c, " ")
                for (j = 1; j <= k; j++)
                    if (!(c[j] in seen)) { seen[c[j]] = 1; queue[++n] = c[j]; print c[j] }
            }
        }'
}

# --- Glob matching ----------------------------------------------------------

# Match a path against one glob with bash `[[ == ]]` (`*` crosses `/`).
# `**/x` also matches top-level `x`, `dir/**/x` also `dir/x`; `dir/**` also
# matches `dir` itself.
cpf_glob_match() {
    local path="$1" glob="$2" pre
    [[ -z "$glob" ]] && return 1
    # shellcheck disable=SC2053  # intentional unquoted glob pattern
    if [[ $path == $glob ]]; then
        return 0
    fi
    # Each /**/ in turn as one slash.
    pre="$glob"
    while [[ "$pre" == */\*\*/* ]]; do
        pre="${pre%/\*\*/*}"
        ! cpf_glob_match "$path" "$pre/${glob#"$pre"/\*\*/}" || return 0
    done
    if [[ "$glob" == */\*\* ]]; then
        local trimmed="${glob%/\*\*}"
        # shellcheck disable=SC2053
        if [[ $path == $trimmed/* || $path == "$trimmed" ]]; then
            return 0
        fi
    fi
    if [[ "$glob" == \*\*/* ]]; then
        local rest="${glob#\*\*/}"
        # shellcheck disable=SC2053
        if [[ $path == $rest || $path == */$rest ]]; then
            return 0
        fi
    fi
    return 1
}

# Return 0 if the project-relative path matches any of the given globs.
# Tried as `<rel>` and as `./<rel>` so find-style excludes (`./.git/*`,
# `*/.venv/*`) work too. Never matched as an absolute path: that would
# also match the project's ancestors.
cpf_path_matches_any() {
    local rel="$1"
    shift
    local glob
    for glob in "$@"; do
        if cpf_glob_match "$rel" "$glob" || cpf_glob_match "./$rel" "$glob"; then
            return 0
        fi
    done
    return 1
}

# --- File sets ----------------------------------------------------------------

# Print (NUL-separated) project-relative candidate files: regular files
# only, never symlinks (the target is checked under its own name; prettier
# refuses a symlink) or submodules.
#   --staged   files the commit adds or changes, from the index (they may be
#              gone from disk). A rename counts as its new file.
#   --tracked  committed files only (ci: build artifacts and installed
#              dependencies such as node_modules/ are never in scope)
#   --changed  files that differ from HEAD (staged or not) and
#              untracked-not-ignored ones; without a commit, the default
#   --index    every file of the index: what the commit will contain
#   default    tracked plus untracked-not-ignored files in a git work tree,
#              else every regular file outside .git/
# Returns nonzero with git's message on stderr when git cannot read the
# checkout (corrupt index, dubious ownership): "no files" would pass with
# nothing checked. `find` is only for a project that is not in a git
# checkout. Paths are relative to CPF_PROJECT_ROOT also when that is a
# subdirectory of the repository.
# With CPF_CHANGES_FILE set, --staged and --changed also write everything that
# differs from HEAD there, deletions included: NUL-separated, first the
# project's path in the repository, then per entry a status letter (A, M, D,
# T) and the path from the top of the repository.
# A caller that asks several times stores one listing in a file and names it
# with cpf_use_candidates <file> <mode>.
CPF_CHANGES_FILE=""
CPF_CANDIDATES_FILE=""
CPF_CANDIDATES_MODE=""
cpf_use_candidates() {
    CPF_CANDIDATES_FILE="$1"
    CPF_CANDIDATES_MODE="$2"
}
cpf_candidate_files() {
    local mode="${1:-all}"
    if [[ -n "$CPF_CANDIDATES_FILE" && "$mode" == "$CPF_CANDIDATES_MODE" ]]; then
        cat "$CPF_CANDIDATES_FILE"
        return
    fi
    (
        set -o pipefail
        cd "$CPF_PROJECT_ROOT" || exit 1
        if ! err="$(git rev-parse --is-inside-work-tree --show-prefix 2>&1)"; then
            if [[ "$mode" == "--staged" ]] || _cpf_in_git_checkout; then
                printf '%s\n' "$err" >&2
                exit 1
            fi
            find . -type f -not -path './.git/*' -print0 2>/dev/null \
                | while IFS= read -r -d '' f; do printf '%s\0' "${f#./}"; done
            exit 0
        fi
        prefix="${err#*$'\n'}"
        [[ "$prefix" != "$err" ]] || prefix=""
        [[ -z "$CPF_CHANGES_FILE" ]] || printf '%s\0' "$prefix" >&3
        if [[ "$mode" == "--staged" ]]; then
            git -c diff.relative=false diff --cached --raw -z --no-abbrev --no-renames --no-ext-diff | _cpf_raw_diff_files "$prefix" index
            exit
        fi
        if [[ "$mode" == "--index" ]]; then
            git ls-files -s -z | while IFS= read -r -d '' f; do
                [[ "$f" != 100* ]] || printf '%s\0' "${f#*$'\t'}"
            done
            exit
        fi
        if [[ "$mode" == "--changed" ]]; then
            if git -c diff.relative=false diff HEAD --raw -z --no-abbrev --no-renames --no-ext-diff --ignore-submodules=all \
                | _cpf_raw_diff_files "$prefix"; then
                git ls-files -z --others --exclude-standard \
                    | while IFS= read -r -d '' f; do
                        [[ -z "$CPF_CHANGES_FILE" ]] || printf 'A%s\0' "$prefix$f" >&3
                        [[ -L "$f" || ! -f "$f" ]] || printf '%s\0' "$f"
                    done
                exit
            fi
            # No commit yet, or an error.
            ! git rev-parse -q --verify 'HEAD^{commit}' >/dev/null 2>&1 || exit 1
            mode="all"
        fi
        prev=""
        case "$mode" in
            --tracked) git ls-files -z --cached ;;
            *) git ls-files -z --cached --others --exclude-standard ;;
        esac \
            | while IFS= read -r -d '' f; do
                # An unmerged path is listed once per stage.
                [[ "$f" == "$prev" || -L "$f" || ! -f "$f" ]] && continue
                prev="$f"
                printf '%s\0' "$f"
            done
    ) 3>"${CPF_CHANGES_FILE:-/dev/null}"
}

# For cpf_candidate_files: read `git diff --raw -z`, print the regular files
# the project has after the change, and log every entry (CPF_CHANGES_FILE).
# An entry: ":<old mode> <new mode> <old sha> <new sha> <status>" NUL path NUL.
# <prefix> [index]. <prefix> is the project's path in the repository; changes
# outside the project are only logged. index: judge a file by its mode in the
# index, not by what is on disk.
_cpf_raw_diff_files() {
    local prefix="$1" meta f
    while IFS= read -r -d '' meta && IFS= read -r -d '' f; do
        [[ -z "$CPF_CHANGES_FILE" ]] || printf '%s%s\0' "${meta##* }" "$f" >&3
        [[ "$f" == "$prefix"* ]] || continue
        f="${f#"$prefix"}"
        case "${meta##* }" in [ACMT]) ;; *) continue ;; esac
        if [[ "${2:-}" == "index" ]]; then
            meta="${meta#* }"
            [[ "$meta" == 100* ]] || continue
        elif [[ -L "$f" || ! -f "$f" ]]; then
            continue
        fi
        printf '%s\0' "$f"
    done
    return 0
}

# Return 0 when the project is in a git checkout, readable or not.
_cpf_in_git_checkout() {
    [[ -n "${GIT_DIR:-}" ]] && return 0
    local dir
    dir="$(cd -P "$CPF_PROJECT_ROOT" 2>/dev/null && pwd -P)" || return 1
    while :; do
        [[ -e "$dir/.git" ]] && return 0
        [[ "$dir" == "/" || -z "$dir" ]] && return 1
        dir="${dir%/*}"
    done
}

# Print (NUL-separated) the files a tool checks: candidates filtered by the
# tool's include/exclude globs from .cpf/policy.json. When the policy has
# no section for the tool, the given default include globs apply (none =
# the tool is not managed and nothing is printed). For shellcheck without
# a policy, .cpf/shellcheck-excludes.txt supplies the excludes.
#   cpf_tool_files <tool> <mode> [default-include...]
# Returns 1 when the files cannot be listed (git's message is on stderr).
# cpf's own files and lockfiles are left out, see cpf_own_file and
# cpf_tool_skips_lockfile.
cpf_tool_files() {
    local tool="$1" mode="$2"
    shift 2
    local includes=() excludes=() g
    if [[ "${POLICY_LOADED:-0}" -eq 1 ]] && cpf_policy_has_section "$tool"; then
        while IFS= read -r g; do [[ -n "$g" ]] && includes+=("$g"); done \
            < <(cpf_policy_list "$tool" include)
        while IFS= read -r g; do [[ -n "$g" ]] && excludes+=("$g"); done \
            < <(cpf_policy_list "$tool" exclude)
        [[ "${#includes[@]}" -eq 0 ]] && includes=("$@")
    else
        includes=("$@")
        if [[ "$tool" == "shellcheck" && -f "$CPF_PROJECT_ROOT/.cpf/shellcheck-excludes.txt" ]]; then
            while IFS= read -r g || [[ -n "$g" ]]; do
                g="${g%$'\r'}"
                [[ -z "$g" || "$g" == \#* ]] && continue
                excludes+=("$g")
            done <"$CPF_PROJECT_ROOT/.cpf/shellcheck-excludes.txt"
        fi
    fi
    [[ "${#includes[@]}" -eq 0 ]] && return 0

    # `**/*.md` matches what `*.md` matches, because `*` crosses `/`. Such
    # globs are tried first and inline: with thousands of files a function
    # call per file and glob takes seconds.
    local suffixes=() others=()
    for g in "${includes[@]}"; do
        if [[ "$g" == \*\*/\** ]]; then
            suffixes+=("${g#\*\*/}")
        else
            others+=("$g")
        fi
    done

    # An empty record marks a failed listing: the exit status of a process
    # substitution is lost.
    local f hit
    while IFS= read -r -d '' f; do
        [[ -n "$f" ]] || return 1
        [[ "$f" == *.cpf/* ]] && cpf_own_file "$f" && continue
        hit=0
        if [[ "${#suffixes[@]}" -gt 0 ]]; then
            for g in "${suffixes[@]}"; do
                # shellcheck disable=SC2053  # intentional unquoted glob pattern
                if [[ $f == $g ]]; then
                    hit=1
                    break
                fi
            done
        fi
        if [[ "$hit" -eq 0 ]]; then
            [[ "${#others[@]}" -gt 0 ]] || continue
            cpf_path_matches_any "$f" "${others[@]}" || continue
        fi
        if [[ "${#excludes[@]}" -gt 0 ]] && cpf_path_matches_any "$f" "${excludes[@]}"; then
            continue
        fi
        cpf_tool_skips_lockfile "$tool" "$f" && continue
        printf '%s\0' "$f"
    done < <(cpf_candidate_files "$mode" || printf '\0')
}

# Return 0 for a file cpf owns in a project (project-relative path), of the
# project itself or of one below it: the runtime, the scripts, their baselines
# and the versions waiting for a merge. No check and no formatter touches
# them, whatever the policy says: the project cannot fix a finding there, and
# a formatted copy would count as edited. Upgrade and doctor report local
# edits. .cpf/policy.json and the rest of .cpf/ are the project's.
# Where .cpf/runtime is a link to the files (the repository cpf is developed
# in), they are the project's own source.
cpf_own_file() {
    local dir
    case "/$1" in
        */.cpf/runtime/* | */.cpf/scripts/* | */.cpf/upstream-cache/* | */.cpf/pending/*) ;;
        *) return 1 ;;
    esac
    [[ "$1" != .cpf/* ]] || return 0
    dir="/$1"
    dir="$CPF_PROJECT_ROOT${dir%%/.cpf/*}/.cpf/runtime"
    [[ ! "$CPF_PROJECT_ROOT/.cpf/runtime" -ef "$dir" ]]
}

# Return 0 for a lockfile a package manager writes, which <tool> must not
# check or format: its layout is the package manager's (pnpm-lock.yaml does
# not match prettier's style), and nobody can fix a finding in it. A project
# that names the file in the tool's include ("**/pnpm-lock.yaml", not only
# "**/*.yaml") keeps it in scope.
#   cpf_tool_skips_lockfile <tool> <path>
cpf_tool_skips_lockfile() {
    local name="${2##*/}" g
    case "$name" in
        package-lock.json | npm-shrinkwrap.json | pnpm-lock.yaml | yarn.lock | bun.lock) ;;
        *) return 1 ;;
    esac
    while IFS= read -r g; do
        [[ "${g##*/}" == "$name" ]] && return 1
    done < <(cpf_policy_list "$1" include)
    return 0
}

# Return 0 if .cpf/policy.json declares hooks.<tool>. The section names are
# read once per run.
_CPF_POLICY_SECTIONS=""
_CPF_POLICY_SECTIONS_OF=""
cpf_policy_has_section() {
    local file
    file="$(cpf_policy_file)"
    if [[ "$file" != "$_CPF_POLICY_SECTIONS_OF" ]]; then
        _CPF_POLICY_SECTIONS_OF="$file"
        _CPF_POLICY_SECTIONS="$(jq -r '.hooks | keys[]' "$file" 2>/dev/null)" || _CPF_POLICY_SECTIONS=""
    fi
    [[ $'\n'"$_CPF_POLICY_SECTIONS"$'\n' == *$'\n'"$1"$'\n'* ]]
}

# --- Tool resolution ------------------------------------------------------------

# Run a command that can take long (an environment or a download is made)
# without output. In the background: a signal then interrupts the wait.
_cpf_quietly() {
    "$@" </dev/null >/dev/null 2>&1 &
    wait "$!"
}

# The Python the environment of the uv project in <dir> has to be made with, as
# CPF_UV_PYTHON: that of the project's mise config, when it declares one. uv
# would take a Python of its own before any on PATH. Empty when mise has none
# to give, and when uv says that the project cannot use it (requires-python, a
# .python-version): uv's choice stands then. Needs cpf_mise_path_setup.
# CPF_UV_PYTHON_UNSURE=1: the config declares a Python, but without uv, or
# without an answer from mise (not installed, config not trusted), nobody can
# say which one .venv should have.
CPF_UV_PYTHON=""
CPF_UV_PYTHON_UNSURE=0
cpf_uv_python() {
    local found
    CPF_UV_PYTHON=""
    CPF_UV_PYTHON_UNSURE=0
    cpf_mise_declares python || return 0
    if ! command -v uv >/dev/null 2>&1 || ! cpf_mise_active || ! cpf_mise_which python; then
        CPF_UV_PYTHON_UNSURE=1
        return 0
    fi
    found="$(
        cd "$1" 2>/dev/null || exit 0
        unset VIRTUAL_ENV UV_PYTHON
        PATH="${CPF_MISE_PATH%/*}:$PATH" UV_PYTHON_DOWNLOADS=never \
            uv python find --system --python-preference only-system </dev/null 2>/dev/null
    )" || found=""
    [[ -z "$found" || ! "$found" -ef "$CPF_MISE_PATH" ]] || CPF_UV_PYTHON="$CPF_MISE_PATH"
}

# Resolve a pinned Python tool for a service directory. Sets CPF_TOOL_CMD.
# A tool the mise config declares comes from mise; when mise has no install
# of it, CPF_TOOL_PIN_ERROR is set and there is no other source.
#
# `uv run <tool>` runs a <tool> from $PATH when the environment has none, so
# uv is only used for a tool the lock lists, and only when the environment
# uv makes really has it: a tool in an extra or a group that uv does not
# install by default is in the lock but not in the environment.
cpf_python_tool() {
    local svc_dir="$1" tool="$2" lock_dir pkg="$2"
    CPF_TOOL_CMD=()
    CPF_TOOL_PIN_ERROR=""
    if _cpf_mise_tool "$tool"; then
        CPF_TOOL_CMD=("$CPF_MISE_PATH")
        return 0
    elif [[ -n "$CPF_TOOL_PIN_ERROR" ]]; then
        return 1
    fi
    if [[ -x "$svc_dir/.venv/bin/$tool" ]]; then
        CPF_TOOL_CMD=("$svc_dir/.venv/bin/$tool")
        return 0
    fi
    lock_dir="$(cpf_uv_lock_dir "$svc_dir")"
    [[ -n "$lock_dir" ]] || return 1
    # The shellcheck-py package installs `shellcheck`.
    [[ "$tool" != "shellcheck" ]] || pkg="shellcheck-py"
    [[ -n "$(cpf_uv_lock_version "$pkg" "$lock_dir/uv.lock")" ]] || return 1
    if [[ -x "$lock_dir/.venv/bin/$tool" ]]; then
        CPF_TOOL_CMD=("$lock_dir/.venv/bin/$tool")
        return 0
    fi
    command -v uv >/dev/null 2>&1 || return 1
    # uv makes the environment when there is none.
    local run=(uv run --frozen --project "$svc_dir")
    if [[ ! -e "$lock_dir/.venv" ]]; then
        cpf_uv_python "$lock_dir"
        [[ -z "$CPF_UV_PYTHON" ]] || run+=(--python "$CPF_UV_PYTHON")
    fi
    # shellcheck disable=SC2016  # expanded by the inner shell
    if _cpf_quietly "${run[@]}" sh -c '[ -x "$VIRTUAL_ENV/bin/$1" ]' sh "$tool"; then
        CPF_TOOL_CMD=("${run[@]}" "$tool")
        return 0
    fi
    return 1
}

# The nearest directory with a uv.lock, from <dir> up to the project root (a
# uv workspace has one lock, at its root). Empty when there is none.
cpf_uv_lock_dir() {
    local dir="${1%/}"
    while [[ ! -f "$dir/uv.lock" ]]; do
        [[ "$dir" == "$CPF_PROJECT_ROOT"/* ]] || return 0
        dir="${dir%/*}"
    done
    printf '%s\n' "$dir"
}

# Project-relative directory holding package.json, package-lock.json, and
# node_modules for the node linters: policy "node": {"root": "<dir>"},
# else ".". Absolute paths and ".." are ignored (the validator rejects them).
cpf_node_root() {
    local file="${CPF_POLICY_FILE:-$CPF_PROJECT_ROOT/.cpf/policy.json}" root=""
    if [[ -f "$file" ]]; then
        root="$(jq -r '.node.root // empty' "$file" 2>/dev/null || true)"
    fi
    root="${root%/}"
    if [[ -z "$root" || "$root" == /* || "$root" == *..* ]]; then
        root="."
    fi
    printf '%s\n' "$root"
}

# Version of <package> declared in the node root's package.json; empty when
# there is none. Returns 1 when package.json cannot be read (a merge
# conflict): that is not "not declared".
cpf_node_declared() {
    local pkg="$1" json
    json="$CPF_PROJECT_ROOT/$(cpf_node_root)/package.json"
    [[ -f "$json" ]] || return 0
    jq -rn --arg p "$pkg" 'input | .devDependencies[$p] // .dependencies[$p] // empty' "$json" 2>/dev/null
}

# The lockfile of the node root: npm, pnpm, yarn or bun, in the node root,
# else at the project root (the node root is then a workspace package).
# Sets CPF_NODE_LOCK (project-relative, empty when there is none) and
# CPF_NODE_LOCK_DIR (its directory; the node root without one).
cpf_node_lock() {
    local root dir f
    root="$(cpf_node_root)"
    CPF_NODE_LOCK=""
    CPF_NODE_LOCK_DIR="$root"
    for dir in "$root" .; do
        for f in package-lock.json npm-shrinkwrap.json pnpm-lock.yaml yarn.lock bun.lock bun.lockb; do
            if [[ -f "$CPF_PROJECT_ROOT/$dir/$f" ]]; then
                CPF_NODE_LOCK="${dir#.}"
                CPF_NODE_LOCK="${CPF_NODE_LOCK:+${CPF_NODE_LOCK#/}/}$f"
                CPF_NODE_LOCK_DIR="$dir"
                return 0
            fi
        done
    done
    return 0
}

# The command that installs what the lockfile of the node root says, for
# messages.
cpf_node_install_cmd() {
    cpf_node_lock
    _cpf_node_lock_cmd
}

# The same for the nearest lockfile from <dir> up, as ESLint and TypeScript are
# looked for. Nothing when there is none.
cpf_node_dir_install_cmd() { # <dir>
    local dir="$1" f
    while :; do
        for f in package-lock.json npm-shrinkwrap.json pnpm-lock.yaml yarn.lock bun.lock bun.lockb; do
            if [[ -f "$CPF_PROJECT_ROOT/$dir/$f" ]]; then
                CPF_NODE_LOCK="$dir/$f"
                CPF_NODE_LOCK_DIR="$dir"
                _cpf_node_lock_cmd
                return 0
            fi
        done
        [[ "$dir" != . ]] || return 0
        if [[ "$dir" == */* ]]; then dir="${dir%/*}"; else dir=.; fi
    done
}

# For the lockfile in CPF_NODE_LOCK.
_cpf_node_lock_cmd() {
    local dir="$CPF_NODE_LOCK_DIR" at=""
    [[ "$dir" == . ]] || at=" $dir"
    case "${CPF_NODE_LOCK##*/}" in
        package-lock.json | npm-shrinkwrap.json) printf 'npm ci --prefix %s\n' "$dir" ;;
        pnpm-lock.yaml) printf 'pnpm install --frozen-lockfile%s\n' "${at:+ --dir$at}" ;;
        yarn.lock)
            # Yarn 2+ writes __metadata into its lockfile and has another
            # flag; with Plug'n'Play it installs no node_modules.
            if ! grep -q '^__metadata:' "$CPF_PROJECT_ROOT/$CPF_NODE_LOCK"; then
                printf 'yarn%s install --frozen-lockfile\n' "${at:+ --cwd$at}"
            elif [[ -f "$CPF_PROJECT_ROOT/$dir/.pnp.cjs" ]]; then
                printf 'set nodeLinker: node-modules in .yarnrc.yml, then yarn%s install\n' "${at:+ --cwd$at}"
            else
                printf 'yarn%s install --immutable\n' "${at:+ --cwd$at}"
            fi
            ;;
        bun.lock | bun.lockb) printf 'bun install --frozen-lockfile%s\n' "${at:+ --cwd$at}" ;;
        *) printf 'npm install --prefix %s\n' "$dir" ;;
    esac
}

# Project-relative directory whose node_modules holds <path>: the node
# root, else the project root for a workspace package (hoisted installs).
# Empty when neither does.
cpf_node_modules_dir() {
    local path="$1" root
    root="$(cpf_node_root)"
    cpf_node_lock
    if [[ -e "$CPF_PROJECT_ROOT/$root/node_modules/$path" ]]; then
        printf '%s\n' "$root"
    elif [[ -n "$CPF_NODE_LOCK" && "$CPF_NODE_LOCK_DIR" == . \
        && -e "$CPF_PROJECT_ROOT/node_modules/$path" ]]; then
        printf '.\n'
    fi
    return 0
}

# Version of <package> installed in node_modules (a file read; the tool is
# not run). Empty when it is not installed or its package.json is unreadable.
cpf_node_installed() {
    local pkg="$1" dir
    dir="$(cpf_node_modules_dir "$pkg/package.json")"
    [[ -n "$dir" ]] || return 0
    jq -r '.version // empty' "$CPF_PROJECT_ROOT/$dir/node_modules/$pkg/package.json" 2>/dev/null || true
}

# Run a node CLI under mise's node when mise is active and has one: its
# `#!/usr/bin/env node` shebang would otherwise pick whatever node is on
# PATH. Sets CPF_TOOL_CMD; the PATH change applies to that command only.
# mise is asked once per run.
_CPF_MISE_NODE_DIR=""
_cpf_node_cmd() {
    local bin="$1"
    CPF_TOOL_CMD=("$bin")
    if [[ -z "$_CPF_MISE_NODE_DIR" ]]; then
        _CPF_MISE_NODE_DIR="-"
        if cpf_mise_which node; then
            _CPF_MISE_NODE_DIR="$(dirname "$CPF_MISE_PATH")"
        fi
    fi
    if [[ "$_CPF_MISE_NODE_DIR" != "-" ]]; then
        CPF_TOOL_CMD=(env "PATH=$_CPF_MISE_NODE_DIR:$PATH" "$bin")
    fi
}

# Resolve a node CLI. Sets CPF_TOOL_CMD, CPF_TOOL_PINNED (1/0),
# CPF_TOOL_SOURCE, and CPF_TOOL_PIN_ERROR.
cpf_node_tool() {
    local bin="$1" root pj declared="" in_mise=0 dir installed
    CPF_TOOL_CMD=()
    CPF_TOOL_PINNED=0
    CPF_TOOL_SOURCE=""
    CPF_TOOL_PIN_ERROR=""
    root="$(cpf_node_root)"
    pj="$root/package.json"
    if ! declared="$(cpf_node_declared "$bin")"; then
        CPF_TOOL_PIN_ERROR="cannot be resolved: $pj is not readable JSON"
        return 1
    fi
    # Sets the run's mise state (and prints its one warning) here, in
    # this shell.
    if cpf_mise_active || cpf_mise_broken; then
        cpf_mise_pin "$bin" && in_mise=1
    fi
    dir="$(cpf_node_modules_dir ".bin/$bin")"
    # Installed but declared only in the mise config: the mise copy.
    if [[ -n "$dir" && -x "$CPF_PROJECT_ROOT/$dir/node_modules/.bin/$bin" ]] \
        && [[ -n "$declared" || "$in_mise" -eq 0 ]]; then
        _cpf_node_cmd "$CPF_PROJECT_ROOT/$dir/node_modules/.bin/$bin"
        CPF_TOOL_SOURCE="${dir#.}/node_modules"
        CPF_TOOL_SOURCE="${CPF_TOOL_SOURCE#/}"
        # Installed but not declared (e.g. an unversioned CI fallback
        # install) is not a pin.
        if [[ -z "$declared" ]]; then
            CPF_TOOL_SOURCE="$CPF_TOOL_SOURCE, not in package.json"
            return 0
        fi
        CPF_TOOL_PINNED=1
        [[ "$declared" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 0
        installed="$(cpf_node_installed "$bin")"
        if [[ "$installed" != "$declared" ]]; then
            CPF_TOOL_PINNED=0
            CPF_TOOL_PIN_ERROR="$pj pins $bin $declared but ${installed:-an unknown version} is installed ($(cpf_node_install_cmd))"
        elif [[ "$in_mise" -eq 1 && -n "$CPF_MISE_PIN" && "$CPF_MISE_PIN" != "$declared" ]]; then
            CPF_TOOL_PINNED=0
            CPF_TOOL_PIN_ERROR="$pj pins $bin $declared but $CPF_MISE_PIN_SOURCE pins $CPF_MISE_PIN (keep one, or make both name the same version)"
        fi
        return 0
    fi
    if [[ -n "$declared" ]]; then
        CPF_TOOL_PIN_ERROR="$pj pins $bin $declared but it is not installed ($(cpf_node_install_cmd))"
    elif [[ "$in_mise" -eq 1 ]]; then
        if _cpf_mise_tool "$bin"; then
            _cpf_node_cmd "$CPF_MISE_PATH"
            CPF_TOOL_SOURCE="mise"
            [[ -n "$CPF_MISE_PIN" ]] && CPF_TOOL_PINNED=1
            return 0
        fi
    fi
    if command -v "$bin" >/dev/null 2>&1; then
        CPF_TOOL_CMD=("$bin")
        CPF_TOOL_SOURCE="PATH"
        return 0
    fi
    return 1
}

# Resolve a node CLI for a directory of the project (eslint, tsc), whose
# package can have its own: the nearest installed copy, from <dir> up to the
# project root (workspaces hoist to the root). A mise pin counts as it does in
# cpf_node_tool: the mise copy runs when no package.json on the way declares
# the package. Sets CPF_TOOL_CMD, CPF_TOOL_SOURCE and CPF_TOOL_PIN_ERROR;
# returns 1 when there is no copy.
#   cpf_node_dir_tool <dir> <bin> [package]
cpf_node_dir_tool() {
    local dir="$1" bin="$2" pkg="${3:-$2}" in_mise=0 declared="" found="" pj
    CPF_TOOL_CMD=()
    CPF_TOOL_SOURCE=""
    CPF_TOOL_PIN_ERROR=""
    if cpf_mise_active || cpf_mise_broken; then
        cpf_mise_pin "$pkg" && in_mise=1
    fi
    while :; do
        if [[ -z "$found" && -x "$CPF_PROJECT_ROOT/$dir/node_modules/.bin/$bin" ]]; then
            found="$CPF_PROJECT_ROOT/$dir/node_modules/.bin/$bin"
            CPF_TOOL_SOURCE="$dir/node_modules"
            [[ "$in_mise" -eq 1 ]] || break
        fi
        pj="$CPF_PROJECT_ROOT/$dir/package.json"
        if [[ "$in_mise" -eq 1 && -z "$declared" && -f "$pj" ]]; then
            declared="$(jq -r --arg p "$pkg" '.devDependencies[$p] // .dependencies[$p] // empty' "$pj" 2>/dev/null)" || declared=""
            if [[ -n "$declared" && -n "$CPF_MISE_PIN" && "$declared" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ \
                && "$declared" != "$CPF_MISE_PIN" ]]; then
                CPF_TOOL_PIN_ERROR="${dir#.}/package.json pins $pkg $declared but $CPF_MISE_PIN_SOURCE pins $CPF_MISE_PIN (keep one, or make both name the same version)"
                CPF_TOOL_PIN_ERROR="${CPF_TOOL_PIN_ERROR#/}"
                return 1
            fi
        fi
        [[ "$dir" != "." ]] || break
        if [[ "$dir" == */* ]]; then dir="${dir%/*}"; else dir="."; fi
    done
    if [[ -n "$found" && ( "$in_mise" -eq 0 || -n "$declared" ) ]]; then
        _cpf_node_cmd "$found"
        return 0
    fi
    CPF_TOOL_SOURCE=""
    [[ "$in_mise" -eq 1 && -z "$declared" ]] || return 1
    if _cpf_mise_tool "$pkg" "$bin"; then
        _cpf_node_cmd "$CPF_MISE_PATH"
        CPF_TOOL_SOURCE="mise"
        return 0
    fi
    # Excluded on this machine by its `os` list: the installed copy.
    if [[ -z "$CPF_TOOL_PIN_ERROR" && -n "$found" ]]; then
        _cpf_node_cmd "$found"
        return 0
    fi
    return 1
}

# The mise copy of a tool the project's mise config declares; <bin> is its
# program when that has another name. Returns 0 with
# CPF_MISE_PATH (and what cpf_mise_pin sets). Returns 1 otherwise: with
# CPF_TOOL_PIN_ERROR set when the declaration cannot be honored (not
# installed, or mise refused), without it when mise has no say: no config,
# no mise on this machine, not declared, or excluded here by its `os` list.
_cpf_mise_tool() { # <tool> [bin]
    local tool="$1" bin="${2:-$1}"
    cpf_mise_active || cpf_mise_broken || return 1
    cpf_mise_pin "$tool" || return 1
    if cpf_mise_which "$bin"; then
        return 0
    fi
    if cpf_mise_broken; then
        CPF_TOOL_PIN_ERROR="is pinned in $CPF_MISE_DECLARED_IN but $CPF_MISE_ERROR"
    elif [[ "$CPF_MISE_DECLARED_OS" -ne 1 ]]; then
        CPF_TOOL_PIN_ERROR="${CPF_MISE_PIN_SOURCE:-$CPF_MISE_DECLARED_IN} pins $tool ${CPF_MISE_PIN:-\"$CPF_MISE_DECLARED\"} but mise has no install of it (mise install)"
        if [[ -n "$CPF_MISE_WHICH_ERROR" ]]; then
            CPF_TOOL_PIN_ERROR+=": $CPF_MISE_WHICH_ERROR"
        fi
    fi
    return 1
}

# Version of <package> in a uv.lock (default: <root>/uv.lock), empty when it
# is not locked.
cpf_uv_lock_version() {
    local pkg="$1" lock="${2:-$CPF_PROJECT_ROOT/uv.lock}"
    [[ -f "$lock" ]] || return 0
    awk -v p="$pkg" '
        /^\[\[package\]\]/ { hit = 0; next }
        $1 == "name" && $3 == "\"" p "\"" { hit = 1; next }
        hit && $1 == "version" { gsub(/"/, "", $3); print $3; exit }
    ' "$lock"
}

# Resolve shellcheck. Sets CPF_TOOL_CMD, CPF_TOOL_PINNED (1/0),
# CPF_TOOL_SOURCE, and CPF_TOOL_PIN_ERROR.
cpf_shellcheck_tool() {
    CPF_TOOL_CMD=()
    CPF_TOOL_PINNED=0
    CPF_TOOL_SOURCE=""
    CPF_TOOL_PIN_ERROR=""
    # A shellcheck the mise config declares comes from mise (mise.lock
    # carries its checksums): no cpf download, no other pin source. Not
    # installed is a broken pin.
    if _cpf_mise_tool shellcheck; then
        CPF_TOOL_CMD=("$CPF_MISE_PATH")
        CPF_TOOL_SOURCE="mise"
        [[ -n "$CPF_MISE_PIN" ]] && CPF_TOOL_PINNED=1
        return 0
    elif [[ -n "$CPF_TOOL_PIN_ERROR" ]]; then
        if command -v shellcheck >/dev/null 2>&1; then
            CPF_TOOL_CMD=(shellcheck)
            CPF_TOOL_SOURCE="PATH"
            return 0
        fi
        return 1
    fi
    local bin err
    err="$(mktemp "${_CPF_TMP:-${TMPDIR:-/tmp}}/cpf-sc.XXXXXX")" || {
        CPF_TOOL_PIN_ERROR="cannot be resolved: no temporary file in ${TMPDIR:-/tmp}"
        return 1
    }
    # In the background, as _cpf_quietly: it may download.
    CPF_PROJECT_ROOT="$CPF_PROJECT_ROOT" \
        bash "$CPF_RUNTIME_LIB_DIR/cpf-shellcheck.sh" --print-path </dev/null >"$err.path" 2>"$err" &
    if wait "$!" && bin="$(<"$err.path")" && [[ -n "$bin" ]]; then
        rm -f "$err" "$err.path"
        CPF_TOOL_CMD=("$bin")
        CPF_TOOL_PINNED=1
        CPF_TOOL_SOURCE=".tool-versions"
        return 0
    fi
    # A .tool-versions pin that cannot be used (no checksum, failed
    # download) is a broken pin, not a reason to try other sources.
    local declared_tv=0
    if [[ -f "$CPF_PROJECT_ROOT/.tool-versions" ]] \
        && awk '$1 == "shellcheck" { found = 1 } END { exit !found }' "$CPF_PROJECT_ROOT/.tool-versions"; then
        declared_tv=1
        CPF_TOOL_PIN_ERROR="pinned in .tool-versions but unavailable: $(tail -n 1 "$err")"
    fi
    rm -f "$err" "$err.path"
    # The shellcheck-py wheel bundles the binary, so a uv.lock entry is
    # a real pin. Without that entry uv run would fall back to $PATH.
    local py
    py="$(cpf_uv_lock_version shellcheck-py)"
    if [[ "$declared_tv" -eq 0 && -n "$py" ]]; then
        if cpf_python_tool "$CPF_PROJECT_ROOT" shellcheck; then
            CPF_TOOL_PINNED=1
            CPF_TOOL_SOURCE="shellcheck-py (uv.lock)"
            return 0
        fi
        CPF_TOOL_PIN_ERROR="shellcheck-py $py is in uv.lock but neither .venv/bin/shellcheck nor uv is available"
    fi
    if command -v shellcheck >/dev/null 2>&1; then
        CPF_TOOL_CMD=(shellcheck)
        CPF_TOOL_SOURCE="PATH"
        return 0
    fi
    return 1
}

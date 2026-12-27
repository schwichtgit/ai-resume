#!/bin/bash
# shellcheck disable=SC2016  # "$0" and "$@" are text of the hooks
set -euo pipefail
unset CDPATH

# Install git hooks and make Claude Code hooks executable.
# This script resolves hook sources relative to its own location,
# so it works correctly when projected into any host project.
#
#   install-hooks.sh                       install (or refresh) the hooks
#   install-hooks.sh --check               change nothing; one line per
#                                          problem, exit 1 when there is one.
#                                          Doctor and the session hook use it
#   install-hooks.sh --trust-runtime-only  only record the runtime as trusted
#
# Hooks: pre-commit, commit-msg (the checks runtime), post-checkout,
# post-merge, post-rewrite (the pinned toolchain, .cpf/runtime/pins.sh).
#
# A project's own hooks keep working next to cpf's. What happens depends on
# who owns the hooks directory and on what a hook needs:
#   plain hooks, git-lfs,     moved to <hook>.cpf-chained; the cpf hook runs it
#   pre-commit (the Python    first with the same arguments and stdin, and
#   tool)                     fails when it fails
#   husky, lefthook           nothing is installed: they write their hooks anew
#                             (husky on every npm install, lefthook when its
#                             config changes), and husky's look at their own
#                             file name. The lines to add to the manager's
#                             config are printed; the config is committed, so
#                             they hold for every clone
#   hooks that look at their  the same: under another name they would do
#   own name ($0)             something else, or nothing
#   core.hooksPath in the     the project's own, committed files: missing ones
#   work tree                 are installed, others are not touched (what an
#                             earlier version chained there stays chained)
#   core.hooksPath outside    not touched: other repositories use them too
#   the repository
# The printed lines run .cpf/scripts/hooks/ of the checked-out branch, as the
# manager runs the rest of its config from there. An installed hook is a copy.
#
# What an earlier version chained although it cannot work under that name is
# moved back. A cpf hook (the "cpf-managed-hook" marker, or an older cpf
# pre-commit/commit-msg) is replaced, also when it is a symlink to
# .cpf/scripts/hooks/: git then runs a copy, not what the checked-out branch
# has. Re-running is idempotent.
#
# It also records the project's .cpf/runtime/ as trusted, in the shared git
# dir: cpf-runtime-trusted, for a project below the top of the repository
# cpf-runtime-trusted@<path> ("/" as %2F). The automatic toolchain triggers
# run a runtime only when the checked-out copy matches, and the installed
# hooks serve the projects recorded there. Next to it goes a copy of
# lib/cpf-trigger.sh, which decides whether they may run at all.
#
# The project: cpf_find_project in .cpf/runtime/lib/cpf-tools.sh.
# Exit status: 0 the hooks are in place, 1 an error (or a problem, with
# --check), 2 usage, 3 hooks do not run yet: lines have to be added by hand,
# or husky has not written its files (printed).

MODE=install
case "${1:-}" in
    --trust-runtime-only) MODE=trust ;;
    --check) MODE=check ;;
    "") ;;
    *)
        echo "usage: install-hooks.sh [--check | --trust-runtime-only]" >&2
        exit 2
        ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOKS_DIR="$SCRIPT_DIR/hooks"

TOP="$(git rev-parse --show-toplevel 2>/dev/null)" || { echo "Not in a git repository." >&2; exit 1; }
TOP="$(cd -P "$TOP" && pwd -P)"
PROJECT_ROOT="$TOP"
if [[ -f "$SCRIPT_DIR/../runtime/lib/cpf-tools.sh" ]]; then
    # shellcheck source=../runtime/lib/cpf-tools.sh
    # shellcheck disable=SC1091
    source "$SCRIPT_DIR/../runtime/lib/cpf-tools.sh"
    if declare -F cpf_find_project >/dev/null; then
        PROJECT_ROOT="$(cpf_find_project "$PWD" session "$SCRIPT_DIR")"
    fi
fi
PROJECT_P="$(cd -P "$PROJECT_ROOT" && pwd -P)"
SUB=""
[[ "$PROJECT_P" != "$TOP"/* ]] || SUB="${PROJECT_P#"$TOP"/}/"
COMMON="$(cd "$TOP" && git rev-parse --path-format=absolute --git-common-dir)"
COMMON="$(cd -P "$COMMON" && pwd -P)"

# Running this script is the explicit act (after init, upgrade, or a clone)
# that vets the runtime.
trust_runtime() {
    local record file="$COMMON/cpf-runtime-trusted" name="" lib="$SCRIPT_DIR/../runtime/lib/cpf-trigger.sh"
    if [[ -f "$lib" ]]; then
        # shellcheck source=../runtime/lib/cpf-trigger.sh
        # shellcheck disable=SC1091
        source "$lib"
        cp "$lib" "$COMMON/cpf-trigger.sh.tmp"
        mv -f "$COMMON/cpf-trigger.sh.tmp" "$COMMON/cpf-trigger.sh"
    fi
    if ! declare -F cpf_runtime_record >/dev/null || ! record="$(cpf_runtime_record "$PROJECT_ROOT")"; then
        echo "  Runtime trust: no .cpf/runtime/ here; nothing recorded."
        return 0
    fi
    if [[ -n "$SUB" ]]; then
        name="${SUB%/}"
        name="${name//%/%25}"
        name="${name//\//%2F}"
        if [[ "${#name}" -gt 180 ]]; then
            echo "  Runtime trust: the path $SUB is too long to record; no automatic toolchain sync for this project."
            return 0
        fi
        file="$file@$name"
    fi
    printf '%s' "$record" >"$COMMON/cpf-runtime-trusted.tmp"
    mv -f "$COMMON/cpf-runtime-trusted.tmp" "$file"
    echo "  Runtime trust: recorded $SUB.cpf/runtime/ ($(grep -c . <<<"$record") files) as trusted."
}

if [[ "$MODE" == trust ]]; then
    trust_runtime
    exit 0
fi

# `git rev-parse --git-path hooks` honors worktrees (where .git is a file)
# and core.hooksPath.
GIT_HOOKS_DIR="$(cd "$TOP" && git rev-parse --path-format=absolute --git-path hooks)"
if [[ -d "$GIT_HOOKS_DIR" ]]; then
    GIT_HOOKS_DIR="$(cd -P "$GIT_HOOKS_DIR" && pwd -P)"
fi

# Whose directory is it? Sets PLACE:
#   git      in the git dir
#   source   .cpf/scripts/hooks/ itself
#   husky9   <dir>/_, generated by husky 9; the project's hooks are in <dir>
#   husky    husky 5 to 8: core.hooksPath is the project's <dir>
#   tree     another directory in the work tree
#   outside  none of the repository's
PLACE=outside
OWN_DIR="$GIT_HOOKS_DIR"
case "$GIT_HOOKS_DIR/" in
    "$COMMON"/* | "$(cd "$TOP" && git rev-parse --absolute-git-dir)"/*) PLACE=git ;;
    "$TOP"/*) PLACE=tree ;;
esac
if [[ "$HOOKS_DIR" -ef "$GIT_HOOKS_DIR" ]]; then
    PLACE=source
elif [[ "${GIT_HOOKS_DIR##*/}" == _ && ( -f "$GIT_HOOKS_DIR/h" || ! -d "$GIT_HOOKS_DIR" ) ]]; then
    PLACE=husky9
    OWN_DIR="${GIT_HOOKS_DIR%/_}"
elif [[ "$PLACE" == tree && ( -f "$GIT_HOOKS_DIR/_/husky.sh" || "${GIT_HOOKS_DIR##*/}" == .husky ) ]]; then
    PLACE=husky
fi

# Return 0 when <file> is a cpf hook: the marker, or the opening comment
# of the pre-commit and commit-msg hooks cpf shipped before the marker.
is_cpf_hook() {
    local file="$1" head
    [[ -f "$file" ]] || return 1
    head="$(sed -n '1,8p' "$file" 2>/dev/null || true)"
    grep -q '^# cpf-managed-hook' <<<"$head" && return 0
    grep -q '^# Checks staged files for forbidden files, secrets, and lint issues' <<<"$head" && return 0
    grep -q '^# Git commit-msg hook' <<<"$head" && return 0
    return 1
}

# Return 0 when one of the files runs this project's cpf <hook>: its path,
# not the end of a longer one (another project's).
calls_cpf() { # <hook> <file...>
    local path="$SUB.cpf/scripts/hooks/$1" f text p rest before
    local start='(^|[^]A-Za-z0-9_./@%+,:~\-]|\$[A-Za-z_][A-Za-z0-9_]*/|[})]/)$'
    shift
    for f in "$@"; do
        [[ -f "$f" ]] || continue
        text="$(grep -vE '^[[:space:]]*(#|//)' "$f" 2>/dev/null)" || continue
        for p in "$path" "$(printf '%q' "$path")"; do
            rest="$text"
            while [[ "$rest" == *"$p"* ]]; do
                before="${rest%%"$p"*}"
                rest="${rest#*"$p"}"
                # "./", "$dir/", "$(...)/../" and the top of the repository
                # lead to this project; any other directory does not.
                while [[ "$before" == *./ ]]; do before="${before%./}"; before="${before%.}"; done
                before="${before%"$TOP/"}"
                [[ "$before" =~ $start && "$before" != *\\[[:space:]] ]] || continue
                return 0
            done
        done
    done
    return 1
}

# What kind of hook is <file>? Prints cpf, husky4, lefthook, pre-commit,
# named (it looks at its own file name), or plain.
kind_of() {
    local file="$1"
    if is_cpf_hook "$file"; then
        echo cpf
    elif grep -q 'dirname "\$0")/husky\.sh' "$file" 2>/dev/null; then
        echo husky4
    elif grep -q 'call_lefthook' "$file" 2>/dev/null; then
        echo lefthook
    elif grep -q 'generated by pre-commit' "$file" 2>/dev/null; then
        echo pre-commit
    elif sed -E 's/dirname (-- )?"?\$(0|\{0\})"?//g; s/dirname (-- )?"?\$\{?BASH_SOURCE(\[0\])?\}?"?//g' "$file" 2>/dev/null \
        | grep -E '\$0|\$\{0|BASH_SOURCE|argv|__file__|__FILE__|PROGRAM_NAME' >/dev/null; then
        echo named
    else
        echo plain
    fi
}

# The committed config files of a hook manager that exist.
manager_files() { # <husky4|lefthook>
    local f files=()
    case "$1" in
        husky4) files=("$TOP"/package.json "$TOP"/.huskyrc* "$TOP"/husky.config.*) ;;
        lefthook) files=("$TOP"/lefthook.* "$TOP"/.lefthook.* "$TOP"/.config/lefthook.* "$TOP"/lefthook-local.* "$TOP"/.lefthook-local.*) ;;
    esac
    for f in "${files[@]}"; do
        if [[ -f "$f" ]]; then printf '%s\n' "$f"; fi
    done
}
manager_calls_cpf() { # <manager> <hook>
    local f files=()
    while IFS= read -r f; do files+=("$f"); done < <(manager_files "$1")
    [[ "${#files[@]}" -gt 0 ]] && calls_cpf "$2" "${files[@]}"
}

# hook_state <hook>: does git run both cpf's hook and the project's own?
# Sets STATE:
#   active   yes
#   install  no cpf hook, and one can be installed (a plain hook is chained)
#   restore  a chained hook that does not work under its new name, or no
#            longer has to be chained
#   line     a line is missing in the manager's config or the hook (OWNER)
#   manager  the line is there, but husky has not written its files here
OWNER=""
hook_state() {
    local hook="$1" dst="$GIT_HOOKS_DIR/$1" chained="$GIT_HOOKS_DIR/$1.cpf-chained"
    local kind="" is_cpf=0
    STATE=active
    OWNER="$PLACE"
    if [[ "$PLACE" == source ]]; then
        [[ -x "$dst" ]] || STATE=install
        return 0
    fi
    if is_cpf_hook "$dst"; then is_cpf=1; fi
    if [[ "$PLACE" == husky9 ]]; then
        # Generated files: a cpf hook here is from an earlier version.
        if [[ "$is_cpf" -eq 1 || -e "$chained" ]]; then
            STATE=restore
        elif ! calls_cpf "$hook" "$OWN_DIR/$hook"; then
            STATE=line
        elif [[ ! -e "$dst" ]]; then
            STATE=manager
        fi
        return 0
    fi
    if [[ "$is_cpf" -eq 1 ]]; then
        [[ -e "$chained" ]] || { [[ -x "$dst" ]] || STATE=install; return 0; }
        kind="$(kind_of "$chained")"
        if [[ "$PLACE" == husky ]] || calls_cpf "$hook" "$chained"; then
            STATE=restore
        else
            case "$kind" in
                husky4 | named) STATE=restore ;;
                # Works chained, until lefthook writes its hooks again.
                lefthook) ! manager_calls_cpf lefthook "$hook" || STATE=restore ;;
                *) [[ -x "$dst" ]] || STATE=install ;;
            esac
        fi
        return 0
    fi
    if [[ ! -e "$dst" && ! -L "$dst" ]]; then
        case "$PLACE" in
            husky | outside) STATE=line ;;
            *) STATE=install ;;
        esac
        return 0
    fi
    # A file without the executable bit is one git does not run.
    if [[ -x "$dst" ]] && calls_cpf "$hook" "$dst"; then
        return 0
    fi
    kind="$(kind_of "$dst")"
    case "$kind" in
        husky4 | lefthook)
            OWNER="$kind"
            manager_calls_cpf "$kind" "$hook" || STATE=line
            ;;
        pre-commit)
            # `pre-commit install` keeps the hook it finds as <hook>.legacy
            # and runs it.
            if is_cpf_hook "$dst.legacy" && [[ -x "$dst.legacy" ]]; then return 0; fi
            STATE=install
            ;;
        *) STATE=install ;;
    esac
    case "$PLACE" in
        git) [[ "$kind" != named ]] || { OWNER=hook; STATE=line; } ;;
        *) [[ "$STATE" == active ]] || STATE=line ;;
    esac
    return 0
}

HOOKS=(pre-commit commit-msg post-checkout post-merge post-rewrite)

if [[ "$MODE" == check ]]; then
    # A project without cpf's git hooks has none to miss.
    [[ -d "$PROJECT_ROOT/.cpf/scripts/hooks" ]] || exit 0
    missing="" broken="" manager=""
    for hook in "${HOOKS[@]}"; do
        hook_state "$hook"
        case "$STATE" in
            install | line) missing+="${missing:+, }$hook" ;;
            restore) broken+="${broken:+, }$hook" ;;
            manager) manager+="${manager:+, }$hook" ;;
        esac
    done
    [[ -n "$missing$broken$manager" ]] || exit 0
    fix="run: bash .cpf/scripts/install-hooks.sh"
    [[ -z "$SUB" ]] || fix="run: (cd $(printf '%q' "$PROJECT_ROOT") && bash .cpf/scripts/install-hooks.sh)"
    [[ -z "$missing" ]] || echo "cpf's git hooks do not run (never installed, or replaced by a hook manager): $missing; $fix"
    [[ -z "$manager" ]] || echo "git hooks do not run in this checkout: husky has not written ${GIT_HOOKS_DIR#"$TOP"/}/ here; run: npm run prepare (or the project's husky command)"
    [[ -z "$broken" ]] || echo "the project's own git hooks do not run under cpf's, or have been replaced: $broken; $fix"
    exit 1
fi

echo "Installing hooks for: $PROJECT_ROOT"

install_copy() { # <hook> <destination>
    # A link (or hard link) to the source: cp refuses to copy a file onto
    # itself, and through another link it would change the target. Renamed
    # into place: a hook that is running keeps its own file.
    rm -f "$2.cpf-new"
    [[ ! -L "$2" ]] || rm -f "$2"
    cp "$HOOKS_DIR/$1" "$2.cpf-new"
    chmod +x "$2.cpf-new"
    mv -f "$2.cpf-new" "$2"
}

# "<owner> <hook>" per missing line. (Not named LINES: with a terminal, bash
# writes its height into that one.)
TO_ADD=()
NOT_RUN=0
for hook in "${HOOKS[@]}"; do
    dst="$GIT_HOOKS_DIR/$hook"
    chained="$dst.cpf-chained"
    if [[ ! -f "$HOOKS_DIR/$hook" ]]; then
        echo "  Skipped (not found): $HOOKS_DIR/$hook"
        continue
    fi
    note=""
    hook_state "$hook"
    if [[ "$STATE" == restore ]]; then
        if [[ -e "$chained" ]] && is_cpf_hook "$dst"; then
            mv -f "$chained" "$dst"
        elif [[ -e "$chained" ]]; then
            # The manager has written its own hook again.
            rm -f "$chained"
        else
            # Only husky 9: its generated file is gone.
            printf '#!/usr/bin/env sh\n. "$(dirname "$0")/h"' >"$dst"
        fi
        chmod +x "$dst" 2>/dev/null || true
        echo "  Restored: $hook (the project's own; it does not work under another name)"
        hook_state "$hook"
    fi
    if [[ "$STATE" == line ]]; then
        TO_ADD+=("$OWNER $hook")
        continue
    elif [[ "$STATE" == manager ]]; then
        NOT_RUN=1
        echo "  Not run: $hook (husky has not written ${GIT_HOOKS_DIR#"$TOP"/}/ here; run: npm run prepare, or the project's husky command)"
        continue
    fi
    if [[ "$PLACE" == source ]]; then
        # core.hooksPath names the source directory itself.
        chmod +x "$dst"
        echo "  Installed: $hook (in place)"
        continue
    fi
    if [[ "$STATE" == active ]] && ! is_cpf_hook "$dst"; then
        if is_cpf_hook "$dst.legacy" && [[ "$(kind_of "$dst")" == pre-commit ]]; then
            install_copy "$hook" "$dst.legacy"
            # What cpf chained before the tool was installed again.
            ! cmp -s "$dst" "$chained" || rm -f "$chained"
            echo "  Installed: $hook (as $hook.legacy, which pre-commit runs)"
        else
            echo "  Active: $hook (the project's own hooks run cpf's)"
        fi
        continue
    fi
    mkdir -p "$GIT_HOOKS_DIR"
    if [[ -e "$dst" || -L "$dst" ]] && ! is_cpf_hook "$dst"; then
        if [[ -e "$chained" ]] && ! cmp -s "$dst" "$chained"; then
            mv -f "$chained" "$chained.old"
            note=" (the previous $hook.cpf-chained is now $hook.cpf-chained.old)"
        fi
        # git did not run it without the executable bit; nor does cpf's.
        mv -f "$dst" "$chained"
        note=" and chained the existing $hook (kept as $hook.cpf-chained, runs first)$note"
    elif [[ -e "$chained" ]]; then
        note=" (chains $hook.cpf-chained)"
    fi
    # cpf's hook as <hook>.legacy would run a second time.
    if [[ -e "$chained" ]] && is_cpf_hook "$dst.legacy" && [[ "$(kind_of "$chained")" == pre-commit ]]; then
        rm -f "$dst.legacy"
    fi
    # An older cpf hook, or one the project has edited: nobody can tell here.
    # In the repository's own tree git has it.
    if [[ "$PLACE" != tree ]] && is_cpf_hook "$dst" && ! cmp -s "$HOOKS_DIR/$hook" "$dst"; then
        cp -p "$dst" "$dst.cpf-previous"
        note+=" (the one before is kept as $hook.cpf-previous)"
    fi
    install_copy "$hook" "$dst"
    if [[ "$PLACE" == tree ]]; then
        note+=" (in $GIT_HOOKS_DIR: commit it)"
    fi
    echo "  Installed: $hook$note"
done

trust_runtime

# Make Claude Code hooks executable
if [[ -d "$PROJECT_ROOT/.claude/hooks" ]]; then
    chmod +x "$PROJECT_ROOT"/.claude/hooks/*.sh 2>/dev/null || true
    echo "  Claude Code hooks made executable."
fi

if [[ "$NOT_RUN" -eq 1 ]]; then
    echo "NOT ACTIVE: git runs no hook named \"Not run\" above in this checkout until husky has written its files."
    [[ "${#TO_ADD[@]}" -gt 0 ]] || exit 3
elif [[ "${#TO_ADD[@]}" -eq 0 ]]; then
    echo "Done."
    exit 0
fi

# What to add, per hook. "|| exit" and "first": the hook's later commands
# must not hide a failure.
print_lines() {
    local entry owner hook cmd file last=""
    for entry in "${TO_ADD[@]}"; do
        owner="${entry%% *}"
        hook="${entry#* }"
        cmd="bash $(printf '%q' "$SUB.cpf/scripts/hooks/$hook")"
        if [[ "$owner" != "$last" ]]; then
            last="$owner"
            case "$owner" in
                husky9 | husky) echo "  husky manages this repository's hooks. Add to its hooks in ${OWN_DIR#"$TOP"/}/, each as the first command:" ;;
                husky4) echo "  husky 4 manages this repository's hooks. Add to \"husky\": {\"hooks\": {...}} in package.json (or .huskyrc); join it to an existing command with \" && \":" ;;
                lefthook) echo "  lefthook manages this repository's hooks. Add to lefthook.yml, under a hook that is already there only its commands:" ;;
                tree) echo "  core.hooksPath names the project's own hooks. Add to each, as the first command:" ;;
                hook) echo "  These hooks look at their own file name (\$0), so cpf cannot run them under another one. Add to each, as the first command:" ;;
                outside) echo "  core.hooksPath names $GIT_HOOKS_DIR, outside this repository. Add to the hooks there, as the first command, or unset core.hooksPath for this repository:" ;;
            esac
        fi
        case "$owner" in
            husky4)
                [[ "$hook" != commit-msg && "$hook" != post-* ]] || cmd+=" \$HUSKY_GIT_PARAMS"
                echo "    \"$hook\": \"$cmd\""
                ;;
            lefthook) printf '    %s:\n      commands:\n        cpf:\n          run: %s {0}\n' "$hook" "$cmd" ;;
            outside) echo "    $hook:  if [ -f $SUB.cpf/scripts/hooks/$hook ]; then $cmd \"\$@\" || exit; fi" ;;
            *)
                file="$OWN_DIR/$hook"
                if [[ -e "$file" ]]; then
                    echo "    ${file#"$TOP"/}:  $cmd \"\$@\" || exit"
                else
                    echo "    ${file#"$TOP"/} (a new file; make it executable):"
                    echo "        #!/bin/sh"
                    echo "        $cmd \"\$@\" || exit"
                fi
                ;;
        esac
    done
}
echo "NOT ACTIVE: cpf's checks do not run for the hooks below until these lines are added; nothing of the project's was changed."
print_lines
echo "Then run this script again to check."
exit 3

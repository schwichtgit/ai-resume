#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2034  # CPF_TC_* are outputs read by the sourcing script
# cpf-toolchain.sh -- is this checkout's installed toolchain the one its pins
# ask for? Sourced by pins.sh (status, ensure, wait, trigger) and verify.sh
# (the toolchain-stamp gate at the agent and git boundaries). Requires
# cpf-tools.sh (and so cpf-mise.sh) to be sourced first. Never executed
# directly.
#
# The installed state is the truth; the stamp is a cache over it.
#
# Sync steps (pins.sh ensure). Policy toolchain.sync_command (run with
# `sh -c` at the checkout root) replaces the defaults, which are those that
# apply:
#   mise    a mise.toml/.mise.toml: `mise install [--locked]` (--locked with
#           a mise.lock; skipped with a warning when mise is not on PATH)
#   npm     <node root>/package-lock.json: `npm ci --prefix <node root>`
#   pnpm    pnpm-lock.yaml: `pnpm install --frozen-lockfile`
#   yarn    yarn.lock: `yarn install --frozen-lockfile` (yarn 1) or
#           `yarn install --immutable` (yarn 2+)
#   bun     bun.lock or bun.lockb: `bun install --frozen-lockfile`
#           (package.json's packageManager field names the manager; the
#           lockfile at the node root, else at the checkout root for a
#           workspace. A missing manager fails the sync with its name;
#           there is no fallback to npm. Corepack may download it: that is
#           an install like any other, never run by a gate.)
#   uv      each uv.lock, at the root and below (_cpf_tc_uv_projects):
#           `uv sync --frozen --inexact` in its directory, with
#           --extra/--group for each extra or group that holds a linter or
#           test tool cpf runs, or that is installed already
#           (_cpf_tc_uv_flags). --inexact: nothing the project installed
#           another way is removed. With the Python of the mise config, if
#           it declares one the project can use (cpf_uv_python)
# A checkout with no step has nothing to sync and is always current.
#
# Each step depends only on its own inputs (go.sum and Cargo.lock belong to
# no default step; a custom command depends on all of them):
#   mise    every committed project config (cpf_mise_configs in
#           lib/cpf-mise.sh) with its mise.lock, .tool-versions, and the
#           local overrides mise applies (mise.local.toml, mise.<env>.toml,
#           config.local.toml)
#   npm, pnpm, yarn, bun: also the package.json of every workspace
#   npm     package.json, package-lock.json, npm-shrinkwrap.json, .npmrc
#           (node root and checkout root); marker
#           node_modules/.package-lock.json (content hash)
#   pnpm    package.json, pnpm-lock.yaml, pnpm-workspace.yaml, .pnpmfile.cjs,
#           .npmrc; markers node_modules/.modules.yaml and .pnpm/lock.yaml
#   yarn    package.json, yarn.lock, .yarnrc, .yarnrc.yml; markers
#           node_modules/.yarn-integrity (1), or .yarn/install-state.gz, the
#           mtime of node_modules and .pnp.cjs (2+)
#   bun     package.json, bun.lock(b), bunfig.toml, .npmrc; marker the
#           node_modules directory's mtime
#   uv      per uv project: uv.lock, pyproject.toml (also of workspace members
#           and local sources), .python-version(s), uv.toml; marker
#           .venv/pyvenv.cfg (content hash plus mtime and size)
# Only the lockfile of the node root is installed, here and in CI. ESLint,
# TypeScript and the tests of another package with a lockfile of its own run
# from its node_modules, which is the project's to install
# (toolchain.sync_command).
# One repository can hold several projects (cpf_find_project in
# cpf-tools.sh). Each has its own stamp, lock and log: for a project below
# the top of the repository the names below continue with its path
# ("cpf-toolchain@services%2Fapi.stamp"), and the path is part of its key.
#
# Stamp: $(git rev-parse --git-dir)/cpf-toolchain.stamp, per worktree, JSON:
#   {"schema": 2, "key": "<entries on one line>", "runtime_version": "...",
#    "written_at": "<UTC>", "adopted": false, "commit": "<HEAD>",
#    "steps": ["npm", ...], "entries": ["npm|src:package-lock.json=<hash>",
#    "npm|mark:node_modules/.package-lock.json=<hash>", "steps=npm", ...]}
# and "python": "unknown" when mise or uv gave no answer about the Python of the
# mise config: the uv environments are then checked again until they do.
# status: the cheap key (one `git hash-object` over the inputs and markers,
# a bash compare; no jq, no tool) equal to the stamp's means current. When
# a step's entries differ, an accurate check of that step decides:
#   npm     node_modules/.package-lock.json against package-lock.json (every
#           installed entry matches version and integrity, every
#           non-optional lock entry under node_modules/, links included, is
#           installed) and the dependency fields of package.json and of the
#           workspaces against the lock's entries for them (jq, files only)
#   pnpm    node_modules/.pnpm/lock.yaml (what pnpm installed) equals
#           pnpm-lock.yaml, and the manifests ask for what it holds
#   yarn 1  node_modules/.yarn-integrity holds the entries of yarn.lock and
#           what the manifests ask for
#   yarn 2+, the install record is not older than the lockfile, and the
#   bun     manifests ask for what the lockfile holds
#   (bun.lockb cannot be read: node_modules is newer than it and than
#   package.json)
#   So an edit of package.json that leaves the dependencies alone is not
#   stale, and a dependency that the lockfile lacks is.
#   uv      for each uv project whose entries differ, or every one when the
#           mise configs differ, the sync command with
#           --check and a .venv (an older uv without --check: the marker
#           exists and is newer than uv.lock and pyproject.toml)
#   mise    nothing the config declares is missing (`mise ls --missing`;
#           an untrusted config or a failed listing is no verdict, as in
#           the mise gate)
#   custom  none: a changed input is stale
# With a mise config, a stamp of another version of this runtime is not proof
# that the .venv has the Python of that config: uv is asked. Passing re-stamps. With no stamp yet the same checks adopt an install
# made another way ("adopted": true).
#
# Synced commits: $(git rev-parse --git-common-dir)/cpf-toolchain-synced,
# shared by every worktree: the HEAD of each sync that ran to its end, one per
# line. An automatic sync trusts these commits and their ancestors
# (lib/cpf-trigger.sh, which decides whether a trigger may sync at all). An
# adoption or a re-stamp is no sync: it adds nothing.
#
# Lock: $(git rev-parse --git-dir)/cpf-toolchain.lock, a directory:
#   pid          the pins.sh process that holds it
#   start.<pid>  when that process started: a pid the system has reused is
#                not the holder
#   work         "<pid> <start>" lines of the processes that install; while
#                one of them lives the lock is held, also when the holder
#                was killed (kill -9)
#   token        the holder's proof of ownership

_CPF_TC_INIT=0
CPF_TC_ROOT=""
CPF_TC_SUB=""
CPF_TC_SUFFIX=""
CPF_TC_GIT_DIR=""
CPF_TC_COMMON_DIR=""
CPF_TC_NODE_ROOT="."
CPF_TC_SYNC_CMD=""
CPF_TC_ON_SWITCH=false
CPF_TC_STEPS=()
CPF_TC_ENTRIES=""
CPF_TC_PINS=""
CPF_TC_CHANGED=""
CPF_TC_REASON=""
CPF_TC_LOCK_PID=""
CPF_TC_STALE_STEPS=""
# The uv projects, checkout-relative, "." for the root.
CPF_TC_UV_DIRS=()

# A file's content as _CPF_TC_TEXT, without a process: $(<file) is one, and
# the state check runs at every Stop. Returns 1 when there is no such file.
_CPF_TC_TEXT=""
_cpf_tc_read() {
    _CPF_TC_TEXT=""
    [[ -f "$1" ]] || return 1
    { IFS= read -r -d '' _CPF_TC_TEXT <"$1"; } 2>/dev/null || true
}

# Resolve the checkout, its git dirs, and the policy's toolchain settings.
# Returns 1 outside a git checkout.
cpf_toolchain_init() {
    [[ "$_CPF_TC_INIT" -eq 0 ]] || return 0
    local file out nr="" sw="" cmd="" text
    CPF_TC_ROOT="$CPF_PROJECT_ROOT"
    _cpf_tc_git_dirs || return 1
    file="${CPF_POLICY_FILE:-$CPF_TC_ROOT/.cpf/policy.json}"
    text=""
    ! _cpf_tc_read "$file" || text="$_CPF_TC_TEXT"
    # jq only when the policy has a key this reads (hot path: no process).
    if [[ "$text" == *'"toolchain"'* || "$text" == *'"node"'* ]]; then
        out="$(jq -j '[(.node.root // "" | tostring),
                      (.toolchain.sync_on_switch // false | tostring),
                      (.toolchain.sync_command // "" | tostring)] | join("\u001f")' \
            "$file" 2>/dev/null)" || out=""
        IFS=$'\x1f' read -r -d '' nr sw cmd <<<"$out" || true
        cmd="${cmd%$'\n'}"
    fi
    # Same rule as cpf_node_root (lib/cpf-tools.sh).
    nr="${nr%/}"
    if [[ -z "$nr" || "$nr" == /* || "$nr" == *..* ]]; then
        nr="."
    fi
    CPF_TC_NODE_ROOT="$nr"
    _CPF_TC_NP=""
    [[ "$nr" == . ]] || _CPF_TC_NP="$nr/"
    [[ "$sw" == true ]] && CPF_TC_ON_SWITCH=true
    CPF_TC_SYNC_CMD="$cmd"
    _cpf_tc_steps
    _CPF_TC_INIT=1
    return 0
}

# The checkout's git dir and common dir, and the project's place in it. Read
# from the .git entry (a directory, or a "gitdir:" file in a linked worktree)
# without running git on the hot path; anything unusual asks git.
_cpf_tc_git_dirs() {
    local top="$CPF_TC_ROOT" dotgit line gd common=""
    CPF_TC_GIT_DIR=""
    CPF_TC_COMMON_DIR=""
    cpf_project_suffix "$CPF_TC_ROOT"
    CPF_TC_SUB="$CPF_PROJECT_SUB"
    CPF_TC_SUFFIX="$CPF_PROJECT_SUFFIX"
    [[ -z "$CPF_TC_SUB" ]] || top="$CPF_GIT_TOP"
    dotgit="$top/.git"
    if [[ -d "$dotgit" && -f "$dotgit/HEAD" ]]; then
        CPF_TC_GIT_DIR="$dotgit"
        CPF_TC_COMMON_DIR="$dotgit"
        return 0
    fi
    if [[ -f "$dotgit" ]]; then
        IFS= read -r line <"$dotgit" || true
        gd="${line#gitdir: }"
        if [[ "$line" == "gitdir: "* && -n "$gd" ]]; then
            [[ "$gd" == /* ]] || gd="$top/$gd"
            if [[ -f "$gd/HEAD" ]]; then
                if [[ -f "$gd/commondir" ]]; then
                    IFS= read -r common <"$gd/commondir" || true
                    [[ -z "$common" || "$common" == /* ]] || common="$gd/$common"
                fi
                if [[ -n "$common" && -d "$common" ]]; then
                    CPF_TC_GIT_DIR="$gd"
                    CPF_TC_COMMON_DIR="$(cd -P "$common" && pwd -P)" || return 1
                    return 0
                elif [[ ! -f "$gd/commondir" ]]; then
                    CPF_TC_GIT_DIR="$gd"
                    CPF_TC_COMMON_DIR="$gd"
                    return 0
                fi
            fi
        fi
    fi
    local dirs
    dirs="$(git -C "$CPF_TC_ROOT" rev-parse --path-format=absolute --git-dir --git-common-dir 2>/dev/null)" || return 1
    CPF_TC_GIT_DIR="${dirs%%$'\n'*}"
    CPF_TC_COMMON_DIR="${dirs#*$'\n'}"
    [[ -n "$CPF_TC_GIT_DIR" && -n "$CPF_TC_COMMON_DIR" ]]
}

# <node root>/ and <lockdir>/ as path prefixes ("" for the checkout root).
_CPF_TC_NP=""
_CPF_TC_LP=""

_cpf_tc_steps() {
    CPF_TC_STEPS=()
    _cpf_tc_uv_projects
    if [[ -n "$CPF_TC_SYNC_CMD" ]]; then
        CPF_TC_STEPS=(custom)
        return 0
    fi
    # mise stays optional: no config, no step. The step follows the
    # config alone, so the stamp does not depend on
    # whether this PATH has mise; without mise the step is skipped at
    # sync time with one warning.
    if cpf_mise_config >/dev/null; then
        CPF_TC_STEPS+=(mise)
    fi
    _cpf_tc_node_manager
    [[ -n "$CPF_TC_NODE_PM" ]] && CPF_TC_STEPS+=("$CPF_TC_NODE_PM")
    [[ "${#CPF_TC_UV_DIRS[@]}" -gt 0 ]] && CPF_TC_STEPS+=(uv)
    return 0
}

# The node package manager step, if any. Sets CPF_TC_NODE_PM (npm, pnpm,
# yarn, bun, or empty), CPF_TC_NODE_LOCK (its lockfile, checkout-relative)
# and CPF_TC_NODE_LOCKDIR (the directory it installs in: the node root, or
# the checkout root for a workspace whose lockfile lives there).
# package.json's packageManager field names the manager; without it the
# lockfile does (package-lock.json, pnpm-lock.yaml, yarn.lock, bun.lock,
# bun.lockb). The step exists only when that manager's lockfile exists;
# a project with none of them has no node step. File reads only.
CPF_TC_NODE_PM=""
CPF_TC_NODE_LOCK=""
CPF_TC_NODE_LOCKDIR="."
CPF_TC_NODE_PM_SPEC=""
_cpf_tc_node_manager() {
    local np dir pj text pm="" f cand
    CPF_TC_NODE_PM=""
    CPF_TC_NODE_LOCK=""
    CPF_TC_NODE_LOCKDIR="."
    CPF_TC_NODE_PM_SPEC=""
    _CPF_TC_LP=""
    np="$_CPF_TC_NP"
    for dir in "$np" ""; do
        pj="$CPF_TC_ROOT/${dir}package.json"
        if [[ -z "$pm" ]] && _cpf_tc_read "$pj"; then
            text="$_CPF_TC_TEXT"
            if [[ "$text" =~ \"packageManager\"[[:space:]]*:[[:space:]]*\"(npm|pnpm|yarn|bun)@([^\"]*)\" ]]; then
                pm="${BASH_REMATCH[1]}"
                CPF_TC_NODE_PM_SPEC="${BASH_REMATCH[1]}@${BASH_REMATCH[2]}"
            fi
        fi
        [[ -z "$np" ]] && break
    done
    for dir in "$np" ""; do
        for f in package-lock.json pnpm-lock.yaml yarn.lock bun.lock bun.lockb; do
            case "$f" in
                package*) cand=npm ;;
                *) cand="${f%%[-.]*}" ;;
            esac
            [[ -z "$pm" || "$pm" == "$cand" ]] || continue
            # npm keeps its historic rule: package-lock.json at the node
            # root only.
            [[ "$cand" == npm && "$dir" != "$np" ]] && continue
            if [[ -f "$CPF_TC_ROOT/${dir}$f" ]]; then
                CPF_TC_NODE_PM="$cand"
                CPF_TC_NODE_LOCK="${dir}$f"
                CPF_TC_NODE_LOCKDIR="${dir%/}"
                CPF_TC_NODE_LOCKDIR="${CPF_TC_NODE_LOCKDIR:-.}"
                _CPF_TC_LP="$dir"
                return 0
            fi
        done
        [[ -z "$np" ]] && break
    done
    return 0
}

# yarn 2+ (berry): packageManager yarn@2+, a .yarnrc.yml, or a berry
# lockfile (__metadata).
_cpf_tc_yarn_berry() {
    local lp
    lp="$_CPF_TC_LP"
    [[ "$CPF_TC_NODE_PM_SPEC" =~ ^yarn@([2-9]|[1-9][0-9]) ]] && return 0
    [[ -f "$CPF_TC_ROOT/${lp}.yarnrc.yml" ]] && return 0
    grep -q '^__metadata:' "$CPF_TC_ROOT/${lp}yarn.lock" 2>/dev/null
}

# The command line of one step, for messages and the log; for uv, that of the
# project in <dir>.
cpf_toolchain_step_cmd() { # <step> [dir]
    case "$1" in
        mise)
            if [[ -n "$(cpf_mise_lock_file)" ]]; then
                printf 'mise install --locked\n'
            else
                printf 'mise install\n'
            fi
            ;;
        npm) printf 'npm ci --prefix %s\n' "$CPF_TC_NODE_ROOT" ;;
        pnpm) printf 'pnpm install --frozen-lockfile (in %s)\n' "$CPF_TC_NODE_LOCKDIR" ;;
        yarn)
            if _cpf_tc_yarn_berry; then
                printf 'yarn install --immutable (in %s)\n' "$CPF_TC_NODE_LOCKDIR"
            else
                printf 'yarn install --frozen-lockfile (in %s)\n' "$CPF_TC_NODE_LOCKDIR"
            fi
            ;;
        bun) printf 'bun install --frozen-lockfile (in %s)\n' "$CPF_TC_NODE_LOCKDIR" ;;
        uv)
            _cpf_tc_uv_flags "${2:-.}"
            printf 'uv sync --frozen --inexact%s%s\n' "${CPF_TC_UV_FLAGS[*]:+ ${CPF_TC_UV_FLAGS[*]}}" \
                "$([[ "${2:-.}" == . ]] || echo " (in $2)")"
            ;;
        custom) printf '%s\n' "$CPF_TC_SYNC_CMD" ;;
    esac
}

# Local and per-environment mise configs that exist (mise.local.toml,
# mise.<env>.toml, config.local.toml, conf.d/*.local.toml), and .miserc.toml,
# which selects the environments. Not pin sources (lib/cpf-mise.sh), but
# mise applies them: hashed so a change is noticed.
_cpf_tc_mise_overrides() {
    local f r="$CPF_TC_ROOT"
    for f in "$r"/mise.*.toml "$r"/.mise.*.toml "$r"/.config/mise.*.toml \
        "$r"/mise/config.*.toml "$r"/.mise/config.*.toml "$r"/.config/mise/config.*.toml \
        "$r"/mise/mise.*.toml "$r"/.config/mise/mise.*.toml \
        "$r"/mise/conf.d/*.local.toml "$r"/.mise/conf.d/*.local.toml \
        "$r"/.config/mise/conf.d/*.local.toml \
        "$r"/.miserc.toml "$r"/.config/miserc.toml "$r"/.config/mise/miserc.toml "$r"/mise/miserc.toml; do
        [[ -f "$f" ]] && printf '%s\n' "${f#"$r"/}"
    done
    return 0
}

# Inputs of one step, relative to the checkout root (candidates; callers
# keep those that exist).
_cpf_tc_step_sources() {
    local np
    np="$_CPF_TC_NP"
    case "$1" in
        mise)
            # Every committed project config (lib/cpf-mise.sh lists them)
            # and the mise.lock mise uses for it, then .tool-versions and
            # the local overrides.
            local cfg
            while IFS= read -r cfg; do
                [[ -n "$cfg" ]] || continue
                printf '%s\n' "$cfg"
                _cpf_mise_lock_for "$cfg"
            done < <(cpf_mise_configs)
            printf '%s\n' .tool-versions
            _cpf_tc_mise_overrides
            ;;
        npm)
            # npm reads an npm-shrinkwrap.json before package-lock.json.
            printf '%s\n' "${np}package.json" "${np}package-lock.json" "${np}npm-shrinkwrap.json" "${np}.npmrc"
            [[ -z "$np" ]] || printf '%s\n' .npmrc
            _cpf_tc_workspace_manifests "$np"
            ;;
        pnpm | yarn | bun)
            local lp
            lp="$_CPF_TC_LP"
            printf '%s\n' "${np}package.json" "${lp}package.json" "$CPF_TC_NODE_LOCK" \
                "${np}.npmrc" "${lp}.npmrc" .npmrc
            case "$1" in
                pnpm) printf '%s\n' "${lp}pnpm-workspace.yaml" "${lp}.pnpmfile.cjs" ;;
                yarn) printf '%s\n' "${lp}.yarnrc" "${lp}.yarnrc.yml" .yarnrc .yarnrc.yml ;;
                bun) printf '%s\n' "${lp}bunfig.toml" ;;
            esac
            _cpf_tc_workspace_manifests "$lp"
            ;;
        uv)
            local dir
            for dir in ${CPF_TC_UV_DIRS[@]+"${CPF_TC_UV_DIRS[@]}"}; do
                _cpf_tc_uv_sources "$dir"
            done
            ;;
        custom)
            _cpf_tc_step_sources mise
            _cpf_tc_step_sources npm
            local cpm
            for cpm in pnpm yarn bun; do
                [[ "$CPF_TC_NODE_PM" == "$cpm" ]] && _cpf_tc_step_sources "$cpm"
            done
            _cpf_tc_uv_sources .
            _cpf_tc_step_sources uv
            printf '%s\n' go.sum Cargo.lock
            ;;
    esac
}

# The package.json files of the workspaces of the package in <prefix>
# (checkout-relative, with its slash): package.json "workspaces" (npm, yarn,
# bun) or pnpm-workspace.yaml. Without either, two file tests; with one, git
# matches the globs. A negated glob is not applied: a file too many only costs
# a check. Kept for the run.
_CPF_TC_WS_KEY=""
_CPF_TC_WS=""
_cpf_tc_workspace_manifests() {
    local lp="$1" dir="$CPF_TC_ROOT/$1" text="" pat specs=()
    if [[ "$_CPF_TC_WS_KEY" != "$dir" ]]; then
        _CPF_TC_WS_KEY="$dir"
        _CPF_TC_WS=""
        ! _cpf_tc_read "${dir}package.json" || text="$_CPF_TC_TEXT"
        if [[ "$text" == *'"workspaces"'* || -f "${dir}pnpm-workspace.yaml" ]]; then
            while IFS= read -r pat; do
                pat="${pat#./}"
                pat="${pat%/}"
                [[ -n "$pat" && "$pat" != !* && "$pat" != /* && "$pat" != *..* ]] || continue
                specs+=(":(glob)$pat/package.json")
            done < <(_cpf_tc_workspace_globs "$dir")
            if [[ "${#specs[@]}" -gt 0 ]]; then
                _CPF_TC_WS="$(
                    unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_PREFIX GIT_COMMON_DIR
                    git -C "${dir:-.}" -c core.quotePath=false ls-files --cached --others --exclude-standard \
                        -- "${specs[@]}" 2>/dev/null | LC_ALL=C sort -u
                )" || _CPF_TC_WS=""
            fi
        fi
    fi
    [[ -n "$_CPF_TC_WS" ]] || return 0
    while IFS= read -r pat; do
        case "/$pat" in */node_modules/*) continue ;; esac
        printf '%s\n' "$lp$pat"
    done <<<"$_CPF_TC_WS"
}
_cpf_tc_workspace_globs() { # <directory with its slash>
    jq -r '.workspaces // empty | if type == "object" then .packages // [] else . end | .[]' \
        "$1package.json" 2>/dev/null || true
    [[ -f "$1pnpm-workspace.yaml" ]] || return 0
    awk -v sq="'" '
        /^packages:/ { on = 1; next }
        /^[^ \t#-]/ { on = 0 }
        on && /^[ \t]*-/ {
            sub(/^[ \t]*-[ \t]*/, ""); sub(/[ \t]+#.*$/, ""); gsub("[\"" sq "\r]", ""); print
        }' "$1pnpm-workspace.yaml"
}

# The uv projects of the checkout, as CPF_TC_UV_DIRS: the root, and every
# directory below it with a uv.lock in git's index, as the CI templates sync
# them. Not: what is not the project's own (cpf_foreign_dir), a project below
# another cpf project, whose toolchain it is part of, a workspace member with a
# lockfile that uv does not read, and one whose [tool.cpf.hooks] skip names
# every tool cpf would run from it. On the hot path: the number of processes
# does not depend on the number of projects.
_CPF_TC_UV_LOCAL=""
_cpf_tc_uv_projects() {
    local f dir up kind name dirs=() locks=() opted="" members=""
    CPF_TC_UV_DIRS=()
    _CPF_TC_UV_LOCAL=""
    [[ ! -f "$CPF_TC_ROOT/uv.lock" ]] || dirs=(.)
    while IFS= read -r -d '' f; do
        dir="${f%/uv.lock}"
        [[ "$dir" != *[[:cntrl:]]* && -f "$CPF_TC_ROOT/$f" && -f "$CPF_TC_ROOT/$dir/pyproject.toml" ]] || continue
        # An unmerged path is listed once per stage.
        [[ "${#dirs[@]}" -eq 0 || "${dirs[${#dirs[@]} - 1]}" != "$dir" ]] || continue
        ! cpf_foreign_dir "$dir" || continue
        up="$dir"
        while [[ ! -d "$CPF_TC_ROOT/$up/.cpf" ]]; do
            [[ "$up" == */* ]] || { dirs+=("$dir") && break; }
            up="${up%/*}"
        done
    done < <(
        # In a commit hook the index can be another file (GIT_INDEX_FILE).
        unset GIT_DIR GIT_WORK_TREE GIT_PREFIX GIT_COMMON_DIR
        exec git -C "$CPF_TC_ROOT" ls-files -z --cached -- '*/uv.lock' 2>/dev/null
    )
    [[ "${#dirs[@]}" -gt 0 ]] || return 0
    # What the manifests say: a workspace or a local source, an opt-out.
    for dir in "${dirs[@]}"; do
        _cpf_tc_read "$CPF_TC_ROOT/$dir/pyproject.toml" || continue
        f="$_CPF_TC_TEXT"
        # "./": awk takes a name with a "=" for an assignment.
        [[ "$f" != *workspace* && "$f" != *path* ]] || locks+=("./$dir/uv.lock")
        [[ "$f" != *tool.cpf.hooks* || "$dir" == . ]] || ! _cpf_tc_uv_opted_out "$dir" || opted+=$'\n'"$dir"$'\n'
    done
    # The members and local sources, as uv.lock names them.
    if [[ "${#locks[@]}" -gt 0 ]]; then
        while IFS=$'\x1f' read -r f kind name; do
            dir="${f#./}"
            dir="${dir%/uv.lock}"
            _cpf_tc_join "$dir" "$name" || continue
            _CPF_TC_UV_LOCAL+="$dir"$'\x1f'"$_CPF_TC_JOINED"$'\n'
            [[ "$kind" != member ]] || members+=$'\n'"$_CPF_TC_JOINED"$'\n'
        done < <(cd "$CPF_TC_ROOT" && awk '
            { sub(/\r$/, "") }
            FNR == 1 { split("", member); split("", seen); on = 0; list = 0 }
            /^\[/ { on = ($0 == "[manifest]"); list = 0; name = "" }
            on && /^members *=/ { list = 1 }
            list {
                s = $0
                while (match(s, /"[^"]*"/)) { member[substr(s, RSTART + 1, RLENGTH - 2)] = 1; s = substr(s, RSTART + RLENGTH) }
                if ($0 ~ /\]/) list = 0
                next
            }
            /^name *= *"/ { name = $0; sub(/^[^"]*"/, "", name); sub(/".*$/, "", name) }
            /^source *= *\{ *(editable|virtual|directory) *= *"/ {
                sub(/^[^"]*"/, ""); sub(/".*$/, "")
                if (!seen[$0]++) print FILENAME "\037" (name in member ? "member" : "source") "\037" $0
            }' "${locks[@]}")
    fi
    for dir in "${dirs[@]}"; do
        [[ "$opted$members" != *$'\n'"$dir"$'\n'* ]] || continue
        CPF_TC_UV_DIRS+=("$dir")
    done
    return 0
}

# _cpf_tc_join <dir> <path>: <path>, relative to <dir>, from the checkout root,
# as _CPF_TC_JOINED. Returns 1 for the directory itself and an absolute path.
_CPF_TC_JOINED=""
_cpf_tc_join() {
    local dir="$1" path="${2%/}"
    [[ -n "$path" && "$path" != . && "$path" != /* ]] || return 1
    [[ "$dir" != . ]] || dir=""
    while [[ "$path" == ../* || "$path" == .. || "$path" == ./* ]]; do
        if [[ "$path" == ./* ]]; then
            path="${path#./}"
            continue
        fi
        # Outside the checkout.
        [[ -n "$dir" ]] || break
        if [[ "$dir" == */* ]]; then dir="${dir%/*}"; else dir=""; fi
        path="${path#..}"
        path="${path#/}"
    done
    path="$dir${dir:+${path:+/}}$path"
    _CPF_TC_JOINED="${path:-.}"
}

# Return 0 when the uv project in <dir> opts out of every tool cpf would run
# from its uv.lock.
_cpf_tc_uv_opted_out() {
    local skip tool
    skip="$(cpf_pyproject_skip_list "$CPF_TC_ROOT/$1")"
    [[ -n "$skip" ]] || return 1
    for tool in ruff black mypy pytest; do
        [[ $'\n'"$skip"$'\n' == *$'\n'"$tool"$'\n'* ]] \
            || [[ -z "$(cpf_uv_lock_version "$tool" "$CPF_TC_ROOT/$1/uv.lock")" ]] || return 1
    done
}

# The inputs of the uv project in <dir>.
_cpf_tc_uv_sources() {
    local p="$1/" key=$'\n'"$1"$'\x1f' rest=$'\n'"$_CPF_TC_UV_LOCAL" line
    [[ "$1" != . ]] || p=""
    printf '%s\n' "${p}uv.lock" "${p}pyproject.toml" "${p}.python-version" "${p}.python-versions" "${p}uv.toml"
    while [[ "$rest" == *"$key"* ]]; do
        rest="${rest#*"$key"}"
        line="${rest%%$'\n'*}/pyproject.toml"
        rest=$'\n'"${rest#*$'\n'}"
        printf '%s\n' "${line#./}"
    done
    return 0
}

# Every input of the steps that apply (the git hooks diff these).
cpf_toolchain_sources() {
    local s
    for s in "${CPF_TC_STEPS[@]:-}"; do
        [[ -n "$s" ]] && _cpf_tc_step_sources "$s"
    done
    return 0
}

_cpf_tc_step_markers() {
    local lp
    lp="$_CPF_TC_LP"
    case "$1" in
        npm) printf '%snode_modules/.package-lock.json\n' "$_CPF_TC_NP" ;;
        pnpm) printf '%s\n' "${lp}node_modules/.modules.yaml" "${lp}node_modules/.pnpm/lock.yaml" ;;
        yarn)
            if _cpf_tc_yarn_berry; then
                # The record outlives what it is about.
                printf '%s\n' "${lp}.yarn/install-state.gz" "${lp}node_modules/" "${lp}.pnp.cjs"
            else
                printf '%s\n' "${lp}node_modules/.yarn-integrity"
            fi
            ;;
        # bun writes no install record cpf knows of: the node_modules
        # directory itself (its mtime) is the marker.
        bun) printf '%s\n' "${lp}node_modules/" ;;
        uv)
            local dir
            for dir in "${CPF_TC_UV_DIRS[@]}"; do
                dir="$dir/.venv/pyvenv.cfg"
                printf '%s\n' "${dir#./}"
            done
            ;;
    esac
}

cpf_toolchain_runtime_version() {
    ! _cpf_tc_read "$CPF_RUNTIME_DIR/VERSION" || { printf '%s\n' "${_CPF_TC_TEXT%$'\n'}" && return 0; }
    echo unknown
}

# Compute CPF_TC_ENTRIES (the stamp key) and CPF_TC_PINS (its part that is
# not about the installed state). One git hash-object over every file that exists.
_cpf_tc_state() {
    local files=() tags=() f s hashes="" h i=0 version steps missing="" seen venvs=() times=() v=0
    for s in "${CPF_TC_STEPS[@]:-}"; do
        [[ -n "$s" ]] || continue
        seen=$'\n'
        while IFS= read -r f; do
            [[ -n "$f" && -f "$CPF_TC_ROOT/$f" ]] || continue
            [[ "$seen" == *$'\n'"$f"$'\n'* ]] && continue
            seen+="$f"$'\n'
            files+=("$f")
            tags+=("$s|src")
        done < <(_cpf_tc_step_sources "$s")
        while IFS= read -r f; do
            [[ -n "$f" ]] || continue
            if [[ "$f" == */ ]]; then
                # A directory marker: its mtime (GNU stat, else BSD stat).
                if [[ -d "$CPF_TC_ROOT/$f" ]]; then
                    h="$(stat -c '%Y' "$CPF_TC_ROOT/$f" 2>/dev/null || stat -f '%m' "$CPF_TC_ROOT/$f" 2>/dev/null || echo present)"
                    missing+="$s|mark:$f=dir:$h"$'\n'
                else
                    missing+="$s|mark:$f=-"$'\n'
                fi
            elif [[ -f "$CPF_TC_ROOT/$f" ]]; then
                files+=("$f")
                tags+=("$s|mark")
                [[ "$s" != uv ]] || venvs+=("$f")
            else
                missing+="$s|mark:$f=-"$'\n'
            fi
        done < <(_cpf_tc_step_markers "$s")
    done
    if [[ "${#files[@]}" -gt 0 ]]; then
        hashes="$(git -C "$CPF_TC_ROOT" hash-object --no-filters -- "${files[@]}" 2>/dev/null)" || return 1
    fi
    # A recreated venv can have the same pyvenv.cfg: add mtime and size (GNU
    # stat, else BSD stat; content only without stat).
    if [[ "${#venvs[@]}" -gt 0 ]]; then
        while IFS= read -r h; do times+=("$h"); done < <(cd "$CPF_TC_ROOT" \
            && { stat -c '%Y.%s' "${venvs[@]}" 2>/dev/null || stat -f '%m.%z' "${venvs[@]}" 2>/dev/null; })
        [[ "${#times[@]}" -eq "${#venvs[@]}" ]] || times=()
    fi
    CPF_TC_ENTRIES=""
    CPF_TC_PINS=""
    while IFS= read -r h; do
        [[ -n "$h" ]] || continue
        f="${files[$i]}"
        if [[ "${tags[$i]}" == *"|src" ]]; then
            CPF_TC_ENTRIES+="${tags[$i]}:$f=$h"$'\n'
            CPF_TC_PINS+="${tags[$i]}:$f=$h"$'\n'
        else
            if [[ "${tags[$i]}" == "uv|mark" ]]; then
                h+=":${times[$v]:-}"
                v=$((v + 1))
            fi
            CPF_TC_ENTRIES+="${tags[$i]}:$f=$h"$'\n'
        fi
        i=$((i + 1))
    done <<<"$hashes"
    CPF_TC_ENTRIES+="$missing"
    steps="${CPF_TC_STEPS[*]:-}"
    version="$(cpf_toolchain_runtime_version)"
    CPF_TC_ENTRIES+="steps=$steps"$'\n'"node-root=$CPF_TC_NODE_ROOT"$'\n'"runtime=$version"$'\n'
    CPF_TC_PINS+="steps=$steps"$'\n'"node-root=$CPF_TC_NODE_ROOT"$'\n'
    if [[ -n "$CPF_TC_SUB" ]]; then
        CPF_TC_ENTRIES+="project=$CPF_TC_SUFFIX"$'\n'
        CPF_TC_PINS+="project=$CPF_TC_SUFFIX"$'\n'
    fi
    # sync_command can be several lines; hash it, never list it raw.
    if [[ -n "$CPF_TC_SYNC_CMD" ]]; then
        h="$(git hash-object --stdin <<<"$CPF_TC_SYNC_CMD" 2>/dev/null)" || return 1
        CPF_TC_ENTRIES+="sync-command=$h"$'\n'
        CPF_TC_PINS+="sync-command=$h"$'\n'
    fi
    return 0
}

cpf_toolchain_stamp_file() { printf '%s/cpf-toolchain%s.stamp\n' "$CPF_TC_GIT_DIR" "$CPF_TC_SUFFIX"; }
cpf_toolchain_lock_dir() { printf '%s/cpf-toolchain%s.lock\n' "$CPF_TC_GIT_DIR" "$CPF_TC_SUFFIX"; }
cpf_toolchain_log_file() { printf '%s/cpf-toolchain%s.log\n' "$CPF_TC_GIT_DIR" "$CPF_TC_SUFFIX"; }

# The command a user or Claude runs to sync: the project's runtime path
# when it is the one running, else this runtime's absolute path. Run from
# another directory it would find another project, or no file: then with a cd.
# CPF_TC_FROM: where the user's shell is, when a hook runs this.
cpf_toolchain_command() {
    local p="$CPF_RUNTIME_DIR/pins.sh" cmd
    if [[ -f "$CPF_TC_ROOT/.cpf/runtime/pins.sh" && "$CPF_TC_ROOT/.cpf/runtime/pins.sh" -ef "$p" ]]; then
        p=".cpf/runtime/pins.sh"
    fi
    cmd="bash $p ${1:-ensure}"
    if [[ ! "${CPF_TC_FROM:-.}" -ef "$CPF_TC_ROOT" ]]; then
        cmd="(cd $(printf '%q' "$CPF_TC_ROOT") && $cmd)"
    fi
    printf '%s\n' "$cmd"
}

# Is process <pid> alive (a zombie is not)? Sets CPF_TC_PROC to what tells
# it from a later process with the same pid: its start time. Linux (any
# userland; busybox ps has no lstart): /proc, no process started. Elsewhere
# ps, in a fixed locale and zone. Empty when it cannot be read (no ps, a
# sandbox that forbids it).
CPF_TC_PROC=""
_cpf_tc_proc() {
    local pid="$1" stat="" boot="" state a b c d e f
    CPF_TC_PROC=""
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    if [[ -r /proc/self/stat ]]; then
        { IFS= read -r -d '' stat <"/proc/$pid/stat"; } 2>/dev/null || true
        if [[ -n "$stat" ]]; then
            # "<pid> (<name>) <state> ..."; the name can hold anything.
            # The start time, in ticks since boot, is field 22.
            read -r state a a a a a a a a a a a a a a a a a a b c <<<"${stat##*) }" || true
            [[ "$state" != [ZXx] ]] || return 1
            { IFS= read -r boot </proc/sys/kernel/random/boot_id; } 2>/dev/null || true
            [[ "$b" =~ ^[0-9]+$ ]] && CPF_TC_PROC="$boot.$b"
            return 0
        fi
    else
        stat="$(LC_ALL=C TZ=UTC0 ps -o stat= -o lstart= -p "$pid" 2>/dev/null)" || stat=""
        read -r state b c d e f <<<"$stat" || true
        if [[ -n "$state" ]]; then
            [[ "$state" != Z* ]] || return 1
            [[ -n "$f" ]] && CPF_TC_PROC="${b}_${c}_${d}_${e}_${f}"
            return 0
        fi
    fi
    kill -0 "$pid" 2>/dev/null
}

# Is <pid>, recorded in <lock> with start time <start>, still that process?
# Without both start times (an older cpf's lock, no ps) a live pid counts
# for an hour after the lock last changed, no longer: it may be reused.
_cpf_tc_holder_live() { # <lock> <pid> <start>
    _cpf_tc_proc "$2" || return 1
    if [[ -n "$3" && -n "$CPF_TC_PROC" ]]; then
        # Not a bare return: called from a trap, bash 5 would then return
        # the status from before the trap.
        [[ "$3" == "$CPF_TC_PROC" ]] || return 1
        return 0
    fi
    [[ -z "$(find "$1" -maxdepth 0 -mmin +60 2>/dev/null)" ]]
}

# Return 0 when a live sync holds the lock (sets CPF_TC_LOCK_PID): the
# process that took it, or an install it left behind. A lock without a pid
# younger than a minute is being taken: held.
cpf_toolchain_locked() {
    local lock="$CPF_TC_GIT_DIR/cpf-toolchain$CPF_TC_SUFFIX.lock" pid="" start="" work=""
    CPF_TC_LOCK_PID=""
    [[ -d "$lock" ]] || return 1
    # The files can go away between a test and a read.
    { IFS= read -r pid <"$lock/pid"; } 2>/dev/null || true
    if [[ -z "$pid" ]]; then
        if [[ -n "$(find "$lock" -maxdepth 0 -mmin +1 2>/dev/null)" ]]; then
            return 1
        fi
        return 0
    fi
    { IFS= read -r start <"$lock/start.$pid"; } 2>/dev/null || true
    if _cpf_tc_holder_live "$lock" "$pid" "$start"; then
        CPF_TC_LOCK_PID="$pid"
        return 0
    fi
    { IFS= read -r -d '' work <"$lock/work"; } 2>/dev/null || true
    while read -r pid start; do
        [[ -n "$pid" ]] || continue
        if _cpf_tc_holder_live "$lock" "$pid" "$start"; then
            CPF_TC_LOCK_PID="$pid"
            return 0
        fi
    done <<<"$work"
    return 1
}

# Record <commit> as synced (see "Synced commits").
cpf_toolchain_add_synced() { # <commit>
    local file="$CPF_TC_COMMON_DIR/cpf-toolchain-synced"
    [[ -n "$1" ]] || return 0
    # Also when it was recorded before: the last ones count.
    [[ -f "$file" && "$(tail -n 1 "$file")" == "$1" ]] || printf '%s\n' "$1" >>"$file"
}

# Mise tools the config declares but has not installed, comma-joined.
# verify.sh has already asked (its mise gate set CPF_MISE_MISSING). Sets
# _CPF_TC_MISE_UNKNOWN when the answer is unknown (listing failed, config
# not trusted).
_cpf_tc_mise_missing() {
    _CPF_TC_MISE_UNKNOWN=""
    command -v mise >/dev/null 2>&1 || return 0
    if [[ "${CPF_MISE_MISSING+set}" != set ]]; then
        cpf_mise_missing_installs 2>/dev/null || true
    fi
    if [[ "$_CPF_MISE_STATE" == untrusted ]]; then
        _CPF_TC_MISE_UNKNOWN="mise does not trust $(cpf_mise_config); run: mise trust $(cpf_mise_config)"
    elif [[ -n "${CPF_MISE_LIST_ERROR:-}" ]]; then
        _CPF_TC_MISE_UNKNOWN="$CPF_MISE_LIST_ERROR"
    fi
    _CPF_TC_MISE_MISSING_LIST=""
    if [[ -n "${CPF_MISE_MISSING:-}" ]]; then
        _CPF_TC_MISE_MISSING_LIST="$(printf '%s\n' "$CPF_MISE_MISSING" | awk 'NF { printf "%s%s", (n++ ? ", " : ""), $1 } END { print "" }')"
    fi
    return 0
}

# Write the stamp for the current state. Args: adopted (true|false).
cpf_toolchain_write_stamp() {
    local adopted="${1:-false}" stamp version
    stamp="$(cpf_toolchain_stamp_file)"
    version="$(cat "$CPF_RUNTIME_DIR/VERSION" 2>/dev/null || echo unknown)"
    # The entries by stdin: an argument has a size limit.
    jq -Rs --arg version "$version" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo unknown)" \
        --argjson adopted "$adopted" --arg commit "$(git -C "$CPF_TC_ROOT" rev-parse -q --verify HEAD 2>/dev/null || true)" \
        --arg steps "${CPF_TC_STEPS[*]:-}" --argjson unsure "$_CPF_TC_UNSURE" \
        '(split("\n") | map(select(length > 0))) as $entries
        | {schema: 2, key: ($entries | join("|")), runtime_version: $version, written_at: $at, adopted: $adopted,
          commit: $commit,
          steps: ($steps | split(" ") | map(select(length > 0))),
          entries: $entries}
          + (if $unsure == 1 then {python: "unknown"} else {} end)' \
        <<<"$CPF_TC_ENTRIES" >"$stamp.tmp" 2>/dev/null && mv -f "$stamp.tmp" "$stamp"
}

# --- accurate checks of the installed state -----------------------------------

# The manifests of the package in <prefix> and its workspaces, relative to
# it.
_cpf_tc_manifests() { # <prefix>
    local f
    printf 'package.json\n'
    while IFS= read -r f; do
        [[ ! -f "$CPF_TC_ROOT/$f" ]] || printf '%s\n' "${f#"$1"}"
    done < <(_cpf_tc_workspace_manifests "$1")
}

# What those manifests ask for: "<directory> US <package> US <range>" lines,
# sorted. With <peers>, the peer dependencies too, as lines of their own. A
# package in several sections: optional wins, then dependencies (yarn 2+: dev).
_cpf_tc_declared() { # <prefix> [peers]
    local f files=() berry=""
    while IFS= read -r f; do files+=("$f"); done < <(_cpf_tc_manifests "$1")
    [[ "$CPF_TC_NODE_PM" != yarn ]] || ! _cpf_tc_yarn_berry || berry=1
    (
        set -o pipefail
        cd "$CPF_TC_ROOT/$1" && jq -r --arg peers "${2:-}" --arg berry "$berry" '
            (input_filename | rtrimstr("package.json") | rtrimstr("/")) as $d
            | (if $berry == "" then (.devDependencies // {}) + (.dependencies // {})
               else (.dependencies // {}) + (.devDependencies // {}) end) + (.optionalDependencies // {}),
              (if $peers == "" then {} else .peerDependencies // {} end)
            | to_entries[] | "\(if $d == "" then "." else $d end)\u001f\(.key)\u001f\(.value)"' \
            "${files[@]}" 2>/dev/null | LC_ALL=C sort -u
    )
}

# npm: the hidden lockfile npm writes into node_modules against the lock,
# and the dependency fields of package.json and the workspaces against the
# lock's entries for them.
_cpf_tc_npm_installed() {
    local np d hid
    np="$_CPF_TC_NP"
    d="$CPF_TC_ROOT/${np}"
    [[ -f "${d}package-lock.json" && -f "${d}package.json" ]] || return 1
    hid="${d}node_modules/.package-lock.json"
    # npm writes no node_modules (and no hidden lockfile) for a lock with
    # nothing to install: compare against an empty install then.
    if [[ ! -f "$hid" ]]; then
        hid="$(mktemp "${_CPF_TMP:-${TMPDIR:-/tmp}}/cpf-tc.XXXXXX")" || return 1
        printf '{"packages": {}}\n' >"$hid"
    fi
    local rc=0 f files=()
    while IFS= read -r f; do files+=("$f"); done < <(_cpf_tc_manifests "$np")
    (cd "$d" && jq -e -n --slurpfile lock "${d}package-lock.json" --slurpfile hid "$hid" '
        # npm drops a dependency that is an optional one too from the lock.
        def deps(o): {d: ((o.dependencies // {}) | with_entries(select(.key as $k | (o.optionalDependencies // {}) | has($k) | not))), dd: (o.devDependencies // {}),
                      od: (o.optionalDependencies // {}), pd: (o.peerDependencies // {})};
        def same(a; b; f): (a[f] == null or b[f] == null or a[f] == b[f]);
        ($lock[0].packages // {}) as $L | ($hid[0].packages // {}) as $H |
        ([inputs | {(input_filename | rtrimstr("package.json") | rtrimstr("/")): .}] | add) as $M |
        ([$M | to_entries[] | . as $m
          | select($m.key == "" or $L[$m.key] != null)
          | deps($m.value) == deps($L[$m.key] // {})] | all)
        # A workspace that npm would add to the lock.
        and ($M[""].workspaces as $w
             | (if ($w | type) == "object" then $w.packages else $w end) as $w
             | ($w | type) != "array" or any($w[]; startswith("!"))
               or ([$M | keys[] | $L[.] != null or . == ""] | all))
        and ([$H | to_entries[] | select(.key != "") | . as $e | $L[$e.key] as $l
              | $l != null and same($l; $e.value; "version") and same($l; $e.value; "integrity")
                and (($l.link == true) == ($e.value.link == true))] | all)
        and ([$L | to_entries[]
              | select(.key != "" and (.key | test("(^|/)node_modules/"))
                       and .value.optional != true
                       and .value.inBundle != true and .value.devOptional != true)
              | $H[.key] != null] | all)' "${files[@]}" >/dev/null 2>&1) || rc=$?
    [[ "$hid" == "${d}node_modules/.package-lock.json" ]] || rm -f "$hid"
    return "$rc"
}

# The extras and dependency groups a sync keeps, as CPF_TC_UV_FLAGS
# (--extra <e>, --group <g>): plain `uv sync` installs the default groups
# only. Those that hold a tool cpf runs, and those whose requirements are all
# installed already. Read from uv.lock and the .venv's *.dist-info names; uv
# is not run. None when the lock declares conflicts between them: which ones
# go together is the project's to say (toolchain.sync_command).
CPF_TC_UV_FLAGS=()
_cpf_tc_uv_flags() { # <dir>
    local d have="" flag at="$CPF_TC_ROOT/$1"
    CPF_TC_UV_FLAGS=()
    [[ -f "$at/uv.lock" ]] || return 0
    for d in "$at"/.venv/lib/python*/site-packages/*.dist-info; do
        [[ -d "$d" ]] || continue
        d="${d##*/}"
        have+="${d%%-*} "
    done
    while IFS= read -r flag; do
        [[ "$flag" =~ ^(extra|group)\ ([A-Za-z0-9][A-Za-z0-9._-]*)$ ]] || continue
        CPF_TC_UV_FLAGS+=("--${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}")
    done < <(awk -v have="$have" '
        BEGIN {
            n = split(tolower(have), h, " ")
            for (i = 1; i <= n; i++) { gsub(/[_.]+/, "-", h[i]); inst[h[i]] = 1 }
            n = split("ruff black mypy pytest shellcheck-py", h, " ")
            for (i = 1; i <= n; i++) tool[h[i]] = 1
        }
        function finish() {
            if (key != "" && (linter || (all && some))) out = out kind " " key "\n"
            key = ""
        }
        # The requirements on one line; one with a marker may not apply here.
        function reqs(s,   name, rest) {
            while (match(s, /\{ *name *= *"[^"]*"/)) {
                name = substr(s, RSTART, RLENGTH)
                rest = substr(s, RSTART + RLENGTH)
                sub(/^[^"]*"/, "", name)
                sub(/"$/, "", name)
                if (name in tool) linter = 1
                if (name in inst) some = 1
                else if (rest !~ /^[^}]*marker *=/) all = 0
                s = rest
            }
        }
        { sub(/\r$/, "") }
        /^conflicts *=/ { conflict = 1; exit }
        /^\[/ {
            finish(); kind = ""
            if ($0 == "[[package]]") root = 0
            else if ($0 == "[package.optional-dependencies]" && root) kind = "extra"
            else if ($0 == "[package.dev-dependencies]" && root) kind = "group"
            else if ($0 == "[manifest.dependency-groups]") kind = "group"
            next
        }
        kind == "" && /^source *= *\{ *(virtual|editable) *= *"\." *\}/ { root = 1; next }
        kind == "" { next }
        /^[^ \t].*= *\[/ {
            finish()
            key = $1; gsub(/"/, "", key)
            linter = 0; some = 0; all = 1
            reqs(substr($0, index($0, "[") + 1))
            next
        }
        key != "" { reqs($0) }
        END { finish(); if (!conflict) printf "%s", out }' "$at/uv.lock" 2>/dev/null)
    return 0
}

# cpf_toolchain_uv_flags <dir>: the same flags for the uv.lock in <dir>, on
# one line; nothing when there are none. The CI templates call this.
cpf_toolchain_uv_flags() {
    local CPF_TC_ROOT="$1"
    _cpf_tc_uv_flags . || return 0
    [[ "${#CPF_TC_UV_FLAGS[@]}" -eq 0 ]] || printf '%s\n' "${CPF_TC_UV_FLAGS[*]}"
}

# Run a command with the Python of CPF_UV_PYTHON for uv, if there is one.
_cpf_tc_uv_env() {
    if [[ -n "$CPF_UV_PYTHON" ]]; then
        UV_PYTHON="$CPF_UV_PYTHON" "$@"
    else
        "$@"
    fi
}

# uv: the sync command with --check (no changes made) and a .venv; without
# uv, or an older uv without --check (usage error), the marker rule. Extras
# and groups cpf does not know about are not a reason to call the
# environment stale (--inexact), and never removed by the sync.
# Without an answer about the Python of the mise config (CPF_UV_PYTHON_UNSURE)
# a stamp says that the question is open: _CPF_TC_UNSURE.
_CPF_TC_UNSURE=0
# Why an environment is stale, when it is there and only its Python is wrong.
CPF_TC_UV_WHY=""
_cpf_tc_uv_installed() { # <dir>
    local at="$CPF_TC_ROOT/$1" v="$CPF_TC_ROOT/$1/.venv/pyvenv.cfg" out rc=0
    [[ -f "$v" ]] || return 1
    # uv itself can come from the mise config.
    cpf_mise_path_setup
    cpf_uv_python "$at"
    [[ "$CPF_UV_PYTHON_UNSURE" -eq 0 ]] || _CPF_TC_UNSURE=1
    if command -v uv >/dev/null 2>&1; then
        _cpf_tc_uv_flags "$1"
        out="$(cd "$at" && export UV_PYTHON_DOWNLOADS=never && _cpf_tc_uv_env uv sync --frozen --inexact ${CPF_TC_UV_FLAGS[@]+"${CPF_TC_UV_FLAGS[@]}"} \
            --check </dev/null 2>&1)" || rc=$?
        if [[ "$rc" -eq 0 ]]; then
            # Another Python: "would replace", with status 0.
            if grep -qiE 'would (create|replace) ' <<<"$out"; then
                if [[ -n "$CPF_UV_PYTHON" ]]; then
                    v="$1/.venv"
                    CPF_TC_UV_WHY="${CPF_TC_UV_WHY:+${CPF_TC_UV_WHY%% not made with*}, }${v#./} not made with the Python of the mise config"
                fi
                return 1
            fi
            return 0
        fi
        # An older uv does not know --check; any other error (no Python to
        # check with, for example) is for the sync to show.
        [[ "$rc" -eq 2 && "$out" == *"unexpected argument"* ]] || return 1
    fi
    [[ "$v" -nt "$at/uv.lock" ]] || return 1
    if [[ -f "$at/pyproject.toml" ]]; then
        [[ "$v" -nt "$at/pyproject.toml" ]] || return 1
    fi
    return 0
}

# The uv projects that one of the changed files <names> (one per line; "*":
# all) is about: installed? Sets CPF_TC_UV_STALE to those that are not. uv is
# asked only when none lacks its .venv.
CPF_TC_UV_STALE=""
_cpf_tc_uv_all_installed() { # <names>
    local dir f check=() names=$'\n'"$1"$'\n'
    CPF_TC_UV_STALE=""
    CPF_TC_UV_WHY=""
    _CPF_TC_UNSURE=0
    for dir in "${CPF_TC_UV_DIRS[@]}"; do
        if [[ "$1" != "*" ]]; then
            f="$dir/.venv/pyvenv.cfg"
            if [[ "$names" != *$'\n'"${f#./}"$'\n'* ]]; then
                while IFS= read -r f; do
                    [[ "$names" != *$'\n'"$f"$'\n'* ]] || break
                done < <(_cpf_tc_uv_sources "$dir")
                [[ -n "$f" ]] || continue
            fi
        fi
        check+=("$dir")
        [[ -f "$CPF_TC_ROOT/$dir/.venv/pyvenv.cfg" ]] || CPF_TC_UV_STALE+="${CPF_TC_UV_STALE:+, }$dir"
    done
    [[ -z "$CPF_TC_UV_STALE" ]] || return 1
    for dir in ${check[@]+"${check[@]}"}; do
        _cpf_tc_uv_installed "$dir" || CPF_TC_UV_STALE+="${CPF_TC_UV_STALE:+, }$dir"
    done
    [[ -z "$CPF_TC_UV_STALE" ]]
}

# What a pnpm-lock.yaml was made for, in the form of _cpf_tc_declared:
# importers (lockfile 6 and later), or without them the top-level sections of
# a single project (6: specifier below the name, 5: a specifiers map).
_cpf_tc_pnpm_wanted() { # <lockfile>
    LC_ALL=C awk -v sq="'" '
        function unq(s,   q) {
            sub(/^[ ]+/, "", s); sub(/[ \r]+$/, "", s)
            q = substr(s, 1, 1)
            if (q == sq || q == "\"") {
                s = substr(s, 2, length(s) - 2)
                if (q == sq) gsub(sq sq, sq, s)
            }
            return s
        }
        function indent(s) { match(s, /^ */); return RLENGTH }
        /^[^ #]/ {
            top = $0; sub(/:.*$/, "", top); dir = "."; name = ""; base = 0
            deps = (top ~ /^(dependencies|devDependencies|optionalDependencies)$/)
            next
        }
        top == "importers" && /^  [^ ]/ { dir = $0; sub(/:[ \r]*(\{\})?[ \r]*$/, "", dir); dir = unq(dir); base = 4; deps = 0; next }
        top == "importers" && /^    [^ ]/ {
            s = $0; sub(/:.*$/, "", s); gsub(/ /, "", s)
            deps = (s ~ /^(dependencies|devDependencies|optionalDependencies)$/)
            spec = (s == "specifiers")
            next
        }
        # version 5: specifiers: {name: range}
        (top == "specifiers" && indent($0) == 2) || (top == "importers" && spec && indent($0) == 6) {
            i = match($0, /: /); s = substr($0, i + 2); n = substr($0, 1, i - 1)
            print dir "\037" unq(n) "\037" unq(s); next
        }
        deps && indent($0) == base + 2 && /:[ \r]*$/ { name = $0; sub(/:[ \r]*$/, "", name); name = unq(name); next }
        deps && name != "" && indent($0) == base + 4 && /^ *specifier: / {
            s = $0; sub(/^ *specifier: /, "", s); print dir "\037" name "\037" unq(s)
        }' "$1" | LC_ALL=C sort -u
}

# Do the manifests ask for what the lockfile was made for? <wanted> holds
# what the lockfile says, in the form of _cpf_tc_declared. Peer dependencies
# may be in it (pnpm). <names>: compare the packages only; the ranges in the
# lockfile are not those of the manifests (overrides).
_cpf_tc_manifests_match() { # <prefix> <wanted> [names]
    local declared peers cut=3
    declared="$(_cpf_tc_declared "$1")" || return 1
    peers="$(_cpf_tc_declared "$1" peers)" || return 1
    [[ -z "${3:-}" ]] || cut=2
    { printf '%s\n' "$declared"; printf '\n=\n'; printf '%s\n' "$peers"; printf '\n=\n'; printf '%s\n' "$2"; } \
        | LC_ALL=C awk -F '\037' -v cut="$cut" '
            $0 == "=" { part++; next }
            NF < 3 { next }
            {
                k = $1 FS $2
                if (cut == 3) k = k FS $3
                if (part == 0) want[k] = 1
                else if (part == 1) may[k] = 1
                else { have[k] = 1; dir[$1] = 1; if (!(k in want) && !(k in may)) bad = 1 }
            }
            END { for (k in want) if (!(k in have)) bad = 1; exit bad }'
}

# pnpm: the lockfile pnpm keeps of what it installed
# (node_modules/.pnpm/lock.yaml) equals pnpm-lock.yaml, the .modules.yaml
# marker exists, and the manifests ask for what the lockfile holds.
_cpf_tc_pnpm_installed() {
    local lp cur h
    lp="$_CPF_TC_LP"
    cur="$CPF_TC_ROOT/${lp}node_modules/.pnpm/lock.yaml"
    [[ -f "$CPF_TC_ROOT/${lp}node_modules/.modules.yaml" && -f "$cur" ]] || return 1
    h="$(git hash-object --no-filters -- "$cur" "$CPF_TC_ROOT/$CPF_TC_NODE_LOCK" 2>/dev/null)" || return 1
    [[ "${h%%$'\n'*}" == "${h#*$'\n'}" ]] || return 1
    # Overrides and a pnpmfile rewrite the ranges in the lockfile.
    local names=""
    ! grep -qE '^(overrides|pnpmfileChecksum|packageExtensionsChecksum):' "$cur" || names=1
    _cpf_tc_manifests_match "$lp" "$(_cpf_tc_pnpm_wanted "$cur")" "$names"
}

# yarn 1: .yarn-integrity lists the entries of the yarn.lock it installed and
# the "<package>@<range>" patterns the manifests asked for.
_cpf_tc_yarn1_installed() {
    local lp rec f
    lp="$_CPF_TC_LP"
    rec="$CPF_TC_ROOT/${lp}node_modules/.yarn-integrity"
    [[ -f "$rec" ]] || return 1
    [[ "$(jq -r '.lockfileEntries // {} | to_entries[] | "\(.key)\t\(.value)"' "$rec" 2>/dev/null | LC_ALL=C sort)" \
        == "$(LC_ALL=C awk '
            function flush(   i) { for (i = 1; i <= n; i++) print k[i] "\t" res; n = 0; res = "" }
            { sub(/\r$/, "") }
            /^#/ || /^$/ { next }
            /^[^ ].*:$/ {
                flush(); s = substr($0, 1, length($0) - 1); n = split(s, k, /, /)
                for (i = 1; i <= n; i++) gsub(/^"|"$/, "", k[i])
                next
            }
            /^  resolved / { res = $2; gsub(/^"|"$/, "", res) }
            END { flush() }' "$CPF_TC_ROOT/$CPF_TC_NODE_LOCK" | LC_ALL=C sort)" ]] || return 1
    _cpf_tc_manifests_match_patterns "$lp" "$(jq -r '.topLevelPatterns[]?' "$rec" 2>/dev/null)" "$(
        while IFS= read -r f; do
            [[ "$f" == package.json ]] || jq -r '"\(.name)@\(.version)"' "$CPF_TC_ROOT/$lp$f" 2>/dev/null || true
        done < <(_cpf_tc_manifests "$lp")
    )"
}
_cpf_tc_manifests_match_patterns() { # <prefix> <patterns> <name@version of the workspaces>
    local declared peers
    declared="$(_cpf_tc_declared "$1")" || return 1
    peers="$(_cpf_tc_declared "$1" peers)" || return 1
    { printf '%s\n' "$declared"; printf '\n=\n'; printf '%s\n' "$peers"; printf '\n=\n'; printf '%s\n' "$3"; printf '\n=\n'; printf '%s\n' "$2"; } \
        | LC_ALL=C awk -F '\037' '
            $0 == "=" { part++; next }
            $0 == "" { next }
            part == 2 { may[$0] = 1; next }
            part == 0 { want[$2 "@" $3] = 1; next }
            part == 1 { may[$2 "@" $3] = 1; next }
            { have[$0] = 1; if (!($0 in want) && !($0 in may) && $0 !~ /^workspace-aggregator-/) bad = 1 }
            END { for (k in want) if (!(k in have)) bad = 1; exit bad }'
}

# What a Yarn 2+ lockfile was made for: the dependencies of its workspace
# entries, ranges without the default "npm:".
_cpf_tc_berry_wanted() { # <lockfile>
    LC_ALL=C awk '
        function unq(s) { gsub(/^[ ]*"?|"?[ \r]*$/, "", s); return s }
        /^[^ ]/ { dir = ""; deps = 0; next }
        /^  resolution: / {
            s = unq(substr($0, 15)); i = index(s, "@workspace:")
            if (i > 0) dir = substr(s, i + 11)
            next
        }
        /^  [^ ]/ { deps = ($0 ~ /^  dependencies:/); next }
        deps && dir != "" && /^    [^ ]/ {
            i = match($0, /: /); n = unq(substr($0, 1, i - 1)); s = unq(substr($0, i + 2))
            sub(/^npm:/, "", s); print dir "\037" n "\037" s
        }' "$1" | LC_ALL=C sort -u
}

# The text lockfile of bun as JSON: it has trailing commas.
_cpf_tc_bun_json() { # <lockfile>
    LC_ALL=C awk '
        NR > 1 { if ($0 ~ /^[ \t]*[]}]/) sub(/,[ \t\r]*$/, "", held); print held }
        { held = $0 }
        END { print held }' "$1"
}

# yarn 2+, bun: the install record is not older than the lockfile (by more
# than two seconds: bun writes the lockfile last), and the manifests ask for what the lockfile
# holds. bun.lockb cannot be read: node_modules is newer than it and than
# package.json.
_cpf_tc_marker_installed() {
    local m mt lp wanted lock="$CPF_TC_ROOT/$CPF_TC_NODE_LOCK"
    lp="$_CPF_TC_LP"
    m="$(_cpf_tc_step_markers "$1" | head -n 1)"
    m="$CPF_TC_ROOT/${m%/}"
    [[ -e "$m" ]] || return 1
    if [[ "$m" -ot "$lock" ]]; then
        mt="$(stat -c '%Y' "$m" "$lock" 2>/dev/null || stat -f '%m' "$m" "$lock" 2>/dev/null)" || return 1
        [[ $((${mt#*$'\n'} - ${mt%%$'\n'*})) -le 2 ]] || return 1
    fi
    if [[ "$1" == yarn ]]; then
        wanted="$(_cpf_tc_berry_wanted "$lock")"
        # The record alone (committed by mistake) is no install.
        [[ -z "$wanted" || -d "$CPF_TC_ROOT/${lp}node_modules" || -f "$CPF_TC_ROOT/${lp}.pnp.cjs" ]] || return 1
        _cpf_tc_manifests_match "$lp" "$wanted" || {
            # The manifest may write the "npm:" that is the default.
            grep -q '"npm:' "$CPF_TC_ROOT/${lp}package.json" && _cpf_tc_manifests_match "$lp" "$wanted" names
        }
    elif [[ "$lock" == *.lockb ]]; then
        [[ "$m" -nt "$lock" && "$m" -nt "$CPF_TC_ROOT/${lp}package.json" ]]
    else
        wanted="$(_cpf_tc_bun_json "$lock" | jq -r '
            .workspaces // {} | to_entries[] | (if .key == "" then "." else .key end) as $d | .value
            | (.peerDependencies // {}) + (.devDependencies // {}) + (.dependencies // {}) + (.optionalDependencies // {})
            | to_entries[] | "\($d)\u001f\(.key)\u001f\(.value)"' 2>/dev/null)" || return 1
        _cpf_tc_manifests_match "$lp" "$wanted"
    fi
}

# One step's installed state. Returns 0 installed, 1 not. <names>: the files
# of the step that changed; "*" when that is not known.
_cpf_tc_step_installed() { # <step> <names>
    case "$1" in
        npm) _cpf_tc_npm_installed ;;
        pnpm) _cpf_tc_pnpm_installed ;;
        yarn)
            if _cpf_tc_yarn_berry; then _cpf_tc_marker_installed yarn; else _cpf_tc_yarn1_installed; fi
            ;;
        bun) _cpf_tc_marker_installed bun ;;
        uv) _cpf_tc_uv_all_installed "$2" ;;
        mise)
            # mise is optional: without it there is nothing to check.
            command -v mise >/dev/null 2>&1 || return 0
            _cpf_tc_mise_missing
            # An untrusted config or a failed listing gives no verdict here
            # (the mise gate in verify.sh and pins.sh report those).
            [[ -z "$_CPF_TC_MISE_MISSING_LIST" ]]
            ;;
        *) return 1 ;;
    esac
}

# Entries of one step ("<step>|..."), or the global ones ("=" lines).
_cpf_tc_block() { # <entries> <step|global>
    local line out=""
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        if [[ "$2" == global ]]; then
            [[ "$line" == *"|"* || "$line" == runtime=* ]] && continue
            out+="$line"$'\n'
        elif [[ "$line" == "$2|"* ]]; then
            out+="$line"$'\n'
        fi
    done <<<"$1"
    printf '%s' "$out"
}

# Names of the inputs and markers that differ between two entry blocks.
_cpf_tc_changed_names() { # <old> <new>
    local line name changed=""
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        [[ $'\n'"$1"$'\n' == *$'\n'"$line"$'\n'* ]] && continue
        name="${line%=*}"
        changed+="${name#*:}"$'\n'
    done <<<"$2"
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        [[ $'\n'"$2"$'\n' == *$'\n'"$line"$'\n'* ]] && continue
        name="${line%=*}"
        changed+="${name#*:}"$'\n'
    done <<<"$1"
    printf '%s' "$changed"
}

# Compare the installed state with the stamp.
# Returns 0 current (or nothing to sync), 1 stale, 3 sync in progress.
# Sets CPF_TC_REASON (one phrase), CPF_TC_CHANGED (names, ", "-joined),
# CPF_TC_STALE_STEPS. Re-stamps after a passing accurate check.
cpf_toolchain_status() {
    CPF_TC_REASON=""
    CPF_TC_CHANGED=""
    CPF_TC_STALE_STEPS=""
    cpf_toolchain_init || return 0
    # A sync that holds the lock, unless it is this process (the child
    # deciding again under its own lock).
    if cpf_toolchain_locked && [[ "$CPF_TC_LOCK_PID" != "$$" ]]; then
        CPF_TC_REASON="sync in progress${CPF_TC_LOCK_PID:+ (pid $CPF_TC_LOCK_PID)}"
        return 3
    fi
    [[ "${#CPF_TC_STEPS[@]}" -gt 0 ]] || return 0
    _cpf_tc_state || return 0
    local stamp text="" key="" old="" have_stamp=0 s step_old step_new
    local others="" has_mise=0 uv_all=0 changed_steps="" stale_steps="" names="" reasons="" known=1 what
    for s in "${CPF_TC_STEPS[@]}"; do
        [[ "$s" == mise ]] && has_mise=1
    done
    stamp="$CPF_TC_GIT_DIR/cpf-toolchain$CPF_TC_SUFFIX.stamp"
    if _cpf_tc_read "$stamp"; then
        have_stamp=1
        text="$_CPF_TC_TEXT"
        # The entries on one line, as the stamp holds them, compared with a
        # bash pattern: no jq on the hot path.
        while IFS= read -r s; do key+="|$s"; done <<<"${CPF_TC_ENTRIES%$'\n'}"
        key="${key#|}"
        if [[ "$text" == *"\"key\": \"$key\""* ]]; then
            # Current by the cheap key. mise installs are not in the key:
            # ask mise (verify.sh has the answer already).
            if [[ "$has_mise" -eq 1 ]] && command -v mise >/dev/null 2>&1; then
                _cpf_tc_mise_missing
                if [[ -n "$_CPF_TC_MISE_MISSING_LIST" ]]; then
                    CPF_TC_REASON="mise tools not installed: $_CPF_TC_MISE_MISSING_LIST"
                    CPF_TC_STALE_STEPS="mise"
                    return 1
                fi
            fi
            # Only an answer that is new counts. Without one the stamp holds: it
            # is the proof that this was synced.
            if [[ "$text" == *'"python": "unknown"'* && " ${CPF_TC_STEPS[*]} " == *" uv "* ]] \
                && command -v mise >/dev/null 2>&1; then
                if ! _cpf_tc_uv_all_installed "*" && [[ "$_CPF_TC_UNSURE" -eq 0 ]]; then
                    CPF_TC_REASON="${CPF_TC_UV_WHY:-uv not installed as pinned}"
                    CPF_TC_STALE_STEPS="uv"
                    return 1
                elif [[ "$_CPF_TC_UNSURE" -eq 0 ]]; then
                    cpf_toolchain_write_stamp "$([[ "$text" == *'"adopted": true'* ]] && echo true || echo false)" || true
                fi
            fi
            return 0
        fi
        old="$(jq -r 'if .schema == 2 then .entries[]? else empty end' "$stamp" 2>/dev/null)" || old=""
    fi
    # Which steps changed: their own entries, or all of them when a global
    # entry (steps, node root, sync command) or the stamp format changed.
    if [[ -z "$old" || "$(_cpf_tc_block "$old" global)" != "$(_cpf_tc_block "$CPF_TC_ENTRIES" global)" ]]; then
        changed_steps="${CPF_TC_STEPS[*]}"
        known=0
    else
        for s in "${CPF_TC_STEPS[@]}"; do
            step_old="$(_cpf_tc_block "$old" "$s")"
            step_new="$(_cpf_tc_block "$CPF_TC_ENTRIES" "$s")"
            if [[ "$step_old" != "$step_new" ]]; then
                changed_steps+="$s "
                names+="$(_cpf_tc_changed_names "$step_old" "$step_new")"$'\n'
            fi
        done
        if [[ "$has_mise" -eq 1 && " $changed_steps " != *" mise "* ]]; then
            # Unchanged inputs, but mise installs may still be missing.
            changed_steps+="mise "
        elif [[ "$has_mise" -eq 1 ]]; then
            uv_all=1
        fi
        # Another mise config can mean another Python, and up to
        # 0.1.0-alpha.15.rc.3 a stamp did not say that it was the right one.
        [[ "$has_mise" -eq 0 || $'\n'"$old"$'\n' == *$'\n'"runtime=$(cpf_toolchain_runtime_version)"$'\n'* ]] || uv_all=1
        [[ "$text" != *'"python": "unknown"'* ]] || uv_all=1
        if [[ "$uv_all" -eq 1 && " ${CPF_TC_STEPS[*]} " == *" uv "* && " $changed_steps " != *" uv "* ]]; then
            changed_steps+="uv "
        fi
    fi
    for s in $changed_steps; do
        what="*"
        [[ "$known" -eq 0 || "$s$uv_all" == uv1 ]] || what="$names"
        _cpf_tc_step_installed "$s" "$what" && continue
        stale_steps+="$s "
        if [[ "$s" == mise && -n "${_CPF_TC_MISE_MISSING_LIST:-}" ]]; then
            reasons+="${reasons:+; }mise tools not installed: $_CPF_TC_MISE_MISSING_LIST"
        elif [[ "$s" == uv && -n "$CPF_TC_UV_WHY" ]]; then
            reasons+="${reasons:+; }$CPF_TC_UV_WHY"
        else
            others+="${others:+, }$s"
        fi
    done
    [[ -z "$reasons" || -z "$others" ]] || reasons+="; $others not installed as pinned"
    if [[ -z "$stale_steps" ]]; then
        local adopted=false
        if [[ "$have_stamp" -eq 0 ]]; then
            adopted=true
        elif [[ "$text" == *'"adopted": true'* ]]; then
            adopted=true
        fi
        cpf_toolchain_write_stamp "$adopted" || true
        return 0
    fi
    CPF_TC_STALE_STEPS="${stale_steps% }"
    CPF_TC_CHANGED="$(printf '%s' "$names" | awk 'NF && !seen[$0]++ { printf "%s%s", (n++ ? ", " : ""), $0 } END { print "" }')"
    if [[ -n "$reasons" ]]; then
        CPF_TC_REASON="$reasons"
    elif [[ "$have_stamp" -eq 0 ]]; then
        CPF_TC_REASON="never synced in this checkout"
    elif [[ -n "$CPF_TC_CHANGED" ]]; then
        # An install record that is gone: nobody changed that file.
        local gone="" rest=""
        while IFS= read -r s; do
            [[ -n "$s" && ", $gone, $rest, " != *", $s, "* ]] || continue
            if [[ "$CPF_TC_ENTRIES" == *"|mark:$s=-"$'\n'* ]]; then
                gone+="${gone:+, }$s"
            else
                rest+="${rest:+, }$s"
            fi
        done <<<"$names"
        CPF_TC_REASON="${rest:+changed: $rest}${gone:+${rest:+; }not installed: $gone is missing}"
    else
        CPF_TC_REASON="$CPF_TC_STALE_STEPS not installed as pinned"
        if [[ -n "$CPF_TC_UV_STALE" && "$CPF_TC_UV_STALE" != . ]]; then
            CPF_TC_REASON="$CPF_TC_REASON (uv: $CPF_TC_UV_STALE)"
        fi
    fi
    return 1
}

# Wait while a sync holds the lock, at most <max> seconds. Returns 0 when
# no sync is running (any more), 3 on timeout.
cpf_toolchain_wait() {
    local max="${1:-600}" start=$SECONDS
    cpf_toolchain_init || return 0
    while cpf_toolchain_locked; do
        if [[ $((SECONDS - start)) -ge "$max" ]]; then
            return 3
        fi
        sleep 1 2>/dev/null || return 3
    done
    return 0
}

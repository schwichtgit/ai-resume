#!/bin/bash
# shellcheck shell=bash
# pins.sh -- pin compliance for the linters the cpf checks runtime runs.
#
#   pins.sh report [--json]   how each tool is pinned, and what is not;
#                             always exits 0
#   pins.sh check             the same report; exits 1 on any broken pin,
#                             and on unpinned findings when .cpf/policy.json
#                             sets "pins": {"severity": "error"}. The
#                             default, "warn", reports those and exits 0.
#
# Toolchain (lib/cpf-toolchain.sh, lib/cpf-toolchain-cli.sh): is the
# installed toolchain the one the pins ask for, per worktree?
#   pins.sh status [--json]   stamp compare in milliseconds: 0 current,
#                             1 stale (prints what changed and the
#                             command), 3 a sync is running
#   pins.sh ensure [--background]
#                             sync when stale (lock, sync steps, the full
#                             check below, stamp)
#   pins.sh wait [--max <s>]  wait for a running sync
#   pins.sh trigger <event>   for lib/cpf-trigger.sh (git and session
#                             hooks); exits 0
# Exit 2 is a usage error only.
#
# Findings have a kind:
#   broken    the project declares a pin that is not honored: the pinned
#             version cannot be installed or does not run, the lockfile and
#             package.json disagree, a locked package is not installed, or
#             two pins disagree. Or no copy is found at all of a linter the
#             policy turns on that has files in scope. verify.sh fails on
#             these at every boundary, so they always fail check.
#   unpinned  no pin is declared, or the declaration is not a pin (a range,
#             the npm shellcheck downloader), or the project's CI installs
#             a tool around the pins. Governed by pins.severity.
#
# cpf does not pin tools for a project. It reports what is and is not
# pinned, and how to pin it; each project chooses its pins. verify.sh
# resolves tools by location only, to stay cheap on every hook run. This
# script runs the tools and reads the lockfiles, so it runs once per CI
# pipeline, from doctor, and at the end of an upgrade.
#
# Tools: shellcheck (verify.sh checks **/*.sh by default), and prettier and
# markdownlint-cli2 when the policy has a section for them.
#
# Pins:
#   ShellCheck         `shellcheck X.Y.Z` in .tool-versions with a checksum
#                      (lib/cpf-shellcheck.sh), or shellcheck-py in uv.lock
#                      (its wheel bundles the binary)
#   prettier,          an exact version in package.json (dev)dependencies,
#   markdownlint-cli2  locked by package-lock.json, pnpm-lock.yaml,
#                      yarn.lock or bun.lock, and the same version installed
#                      in node_modules, all under the node root (policy
#                      "node": {"root": "<dir>"}, default the project root); a
#                      workspace package without its own lockfile uses the
#                      project root's
#   any of them        an exact version in a mise config's [tools]
#   (optional mise)    (`shellcheck`, `"aqua:koalaman/shellcheck"`,
#                      `"npm:prettier"`), or the version mise.lock locks, run
#                      through `mise which`
# Not pins: the npm `shellcheck` package (it downloads the latest release
# at install time), version ranges, mise "latest" or "22", $PATH,
# apt/brew/npm -g installs. Two pin sources that disagree are broken.
#
# mise is optional (lib/cpf-mise.sh): without a mise config nothing here
# calls mise. With a config but no mise on PATH, the tools mise would pin
# are reported as unpinned. With mise, every tool the project's configs
# declare is reported (linters and the toolchain: go, node, rust, task,
# python, ...) with its pin and the version mise resolves; a declared tool
# that is not installed, or that resolves to another version, is a broken
# pin. So is everything when mise refuses (config not trusted, a command
# fails): whether the pins are honored is then unknown.
#
# The project's CI files (of the platform in .specforge-ci-platform, or of
# every platform without that file) are scanned for installs that bypass the
# pins:
# linters installed by a system package manager, globally or without an
# exact version, actions that bundle their own linter, and setup actions
# without a version (they install the newest release). Lines marked
# `cpf: unpinned fallback` (cpf's own CI templates, which fall back only
# when a project has no pin) are reported only when the linter they install
# has no pin.
#
# The project: $CLAUDE_PROJECT_DIR, else the nearest directory with a .cpf/
# from the current one up to the top of the repository, else that top.
# status, ensure and wait, which people and Claude run in a shell, follow the
# shell into another worktree or project (cpf_find_project in
# lib/cpf-tools.sh, the rule of the plugin hooks too).
#
# Requires bash, jq, and awk. report and check never write to the project;
# status writes only the stamp in the git dir, and ensure runs the sync.

set -euo pipefail
# With CDPATH, cd prints the directory (into every "$(cd ... && pwd)").
unset CDPATH

MODE="${1:-}"
JSON=0
case "$MODE" in
    report | check) ;;
    status | ensure | wait | trigger | _sync) ;;
    *)
        echo "usage: pins.sh report [--json] | check | status [--json] | ensure [--background] | wait [--max <s>] | trigger <event> [args]" >&2
        exit 2
        ;;
esac
[[ "${2:-}" == "--json" ]] && JSON=1

CPF_RUNTIME_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=lib/cpf-tools.sh
# shellcheck disable=SC1091
source "$CPF_RUNTIME_DIR/lib/cpf-tools.sh"
case "$MODE" in
    status | ensure | wait) PROJECT_ROOT="$(cpf_find_project "$PWD" session "${BASH_SOURCE[0]%/*}")" ;;
    # The callers of the others have decided.
    *) PROJECT_ROOT="${CLAUDE_PROJECT_DIR:-$(cpf_find_project "$PWD" "" "${BASH_SOURCE[0]%/*}")}" ;;
esac
[[ -z "${CLAUDE_PROJECT_DIR:-}" ]] || export CLAUDE_PROJECT_DIR="$PROJECT_ROOT"
export CPF_PROJECT_ROOT="$PROJECT_ROOT"

if ! cpf_jq_works; then
    echo "pins.sh: $CPF_JQ_PROBLEM" >&2
    exit 2
fi

case "$MODE" in
    status | ensure | wait | trigger | _sync)
        # shellcheck source=lib/cpf-toolchain-cli.sh
        # shellcheck disable=SC1091
        source "$CPF_RUNTIME_DIR/lib/cpf-toolchain-cli.sh"
        shift
        cpf_toolchain_cli "$MODE" "$@"
        exit $?
        ;;
esac
POLICY_FILE="${CPF_POLICY_FILE:-$PROJECT_ROOT/.cpf/policy.json}"

SEVERITY="warn"
POLICY_LOADED=0
POLICY_ERROR=""
if [[ -f "$POLICY_FILE" ]]; then
    # An unreadable policy is a finding, not the defaults.
    if ! jq -en 'input | type == "object" and (.hooks | type == "object")' "$POLICY_FILE" >/dev/null 2>&1; then
        POLICY_ERROR="not a JSON object with \"hooks\"; which linters are on is unknown"
    else
        # The linters' file sets (cpf_tool_files) come from the policy.
        # shellcheck source=lib/cpf-policy.sh
        # shellcheck disable=SC1091
        source "$CPF_RUNTIME_DIR/lib/cpf-policy.sh"
        POLICY_LOADED=1
        SEVERITY="$(jq -r '.pins.severity // "warn" | tostring' "$POLICY_FILE" 2>/dev/null || echo "?")"
        case "$SEVERITY" in
            warn | error) ;;
            *)
                POLICY_ERROR="pins.severity must be warn or error (got \"$SEVERITY\")"
                SEVERITY=warn
                ;;
        esac
    fi
fi

# Rows use the ASCII unit separator: read with a whitespace IFS would
# merge empty fields.
SEP=$'\x1f'
# tool SEP status SEP source SEP pinned SEP running
TOOLS=""
# kind SEP subject SEP message SEP fix
FINDINGS=""

add_tool() {
    TOOLS+="$1$SEP$2$SEP$3$SEP$4$SEP$5"$'\n'
}

add_finding() { # <kind> <subject> <message> <fix>
    FINDINGS+="$1$SEP$2$SEP$3$SEP$4"$'\n'
}

# First X.Y.Z in a command's --version output.
run_version() {
    "$@" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true
}

policy_has() {
    [[ "$POLICY_LOADED" -eq 1 ]] \
        && jq -e --arg t "$1" '.hooks | has($t)' "$POLICY_FILE" >/dev/null 2>&1
}

# Does a linter have files in scope? Args as for cpf_tool_files. Yes when
# git cannot list them: unknown is not "nothing to check".
in_scope() {
    local tool="$1" f
    shift
    IFS= read -r -d '' f < <(cpf_tool_files "$tool" all "$@" 2>/dev/null || printf 'unknown\0')
}

# What mise resolves for the project, asked once. Sets the run's mise state
# (and prints its one warning) in this shell.
cpf_mise_path_setup
cpf_mise_missing_installs
MISE_CONFIG_NAME=""
MISE_CONFIG_PATH=""
if MISE_CONFIG_PATH="$(cpf_mise_config)"; then
    MISE_CONFIG_NAME="${MISE_CONFIG_PATH#"$PROJECT_ROOT"/}"
fi
MISE_WHY=""
MISE_FIX="run mise ls --current in the project root to see why"
case "$_CPF_MISE_STATE" in
    missing)
        MISE_WHY="mise is not installed"
        MISE_FIX="install mise (https://mise.jdx.dev) and run mise install"
        ;;
    untrusted) MISE_FIX="${CPF_MISE_ERROR#*; run: }" ;;
esac

# What to do about a pin mise does not honor.
mise_fix() {
    if cpf_mise_broken; then
        printf '%s\n' "$MISE_FIX"
    else
        echo "mise install"
    fi
}

# mise.toml and mise.lock must agree on <tool>; reads what cpf_mise_pin
# just set. Args: tool.
check_mise_lock() {
    local tool="$1" declared="$CPF_MISE_DECLARED" locked="$CPF_MISE_LOCKED"
    [[ "$declared" =~ ^[0-9]+(\.[0-9]+)*$ && -n "$locked" ]] || return 0
    if [[ "$locked" == "$declared" || "$locked" == "$declared".* ]]; then
        return 0
    fi
    add_finding broken "$tool" "$CPF_MISE_DECLARED_IN asks for $declared but $CPF_MISE_LOCKED_IN locks $locked" \
        "run mise install (it updates $CPF_MISE_LOCKED_IN), or set the same version in both"
}

# The mise pin of <tool> agrees with another pin source. Args: tool
# other-version other-label mise-pin mise-source.
check_mise_agrees() {
    local tool="$1" other="$2" label="$3" pin="$4" src="$5"
    [[ -n "$other" && -n "$pin" && "$other" != "$pin" ]] || return 0
    add_finding broken "$tool" "$label pins $other but $src pins $pin" \
        "keep one pin, or make both name the same version"
}

NODE_ROOT="$(cpf_node_root)"
# Display prefix for files under the node root ("" for the project root).
NODE_PREFIX="${NODE_ROOT#.}"
NODE_PREFIX="${NODE_PREFIX:+${NODE_PREFIX#/}/}"

# --- shellcheck ---------------------------------------------------------------

check_shellcheck() {
    local tv="" tv_bad=0 py="" pyv="" wrap expected running
    if [[ -f "$PROJECT_ROOT/.tool-versions" ]]; then
        tv="$(awk '$1 == "shellcheck" { sub(/\r$/, ""); print $2; exit }' "$PROJECT_ROOT/.tool-versions")"
        # Only X.Y.Z is a version (as in lib/cpf-shellcheck.sh, which
        # refuses anything else: the pin is then broken, below).
        if [[ -n "$tv" && ! "$tv" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            tv="" tv_bad=1
        fi
    fi
    py="$(cpf_uv_lock_version shellcheck-py)"
    # The shellcheck-py version 0.11.0.1 ships ShellCheck 0.11.0.
    [[ -n "$py" ]] && pyv="$(awk -F. '{ print $1 "." $2 "." $3 }' <<<"$py")"

    wrap="$(cpf_node_declared shellcheck)" || wrap=""
    if [[ -n "$wrap" ]]; then
        add_finding unpinned shellcheck \
            "${NODE_PREFIX}package.json depends on the npm shellcheck package ($wrap), which downloads the latest shellcheck release at install time; it pins nothing" \
            "remove it and pin shellcheck in .tool-versions or with shellcheck-py"
    fi
    if [[ -n "$tv" && -n "$pyv" && "$tv" != "$pyv" ]]; then
        add_finding broken shellcheck \
            ".tool-versions pins $tv but uv.lock has shellcheck-py $py" \
            "keep one pin, or make both name the same shellcheck version"
    fi
    local m_decl="" m_pin="" m_src="" m_in=""
    if cpf_mise_pin shellcheck; then
        m_decl="$CPF_MISE_DECLARED"
        m_pin="$CPF_MISE_PIN"
        m_src="$CPF_MISE_PIN_SOURCE"
        m_in="$CPF_MISE_DECLARED_IN"
        check_mise_lock shellcheck
        check_mise_agrees shellcheck "$tv" .tool-versions "$m_pin" "$m_src"
        check_mise_agrees shellcheck "$pyv" "uv.lock (shellcheck-py $py)" "$m_pin" "$m_src"
    fi

    if ! cpf_shellcheck_tool; then
        CPF_TOOL_SOURCE=none
    fi
    if [[ "$CPF_TOOL_SOURCE" == mise && "$CPF_TOOL_PINNED" -ne 1 ]]; then
        running="$(run_version "${CPF_TOOL_CMD[@]}")"
        add_tool shellcheck unpinned mise "" "${running:-unknown}"
        add_finding unpinned shellcheck "$m_in asks for \"$m_decl\", not one version" \
            "set shellcheck = \"<X.Y.Z>\" in $m_in [tools] and run mise install"
        return 0
    fi
    if [[ "$CPF_TOOL_PINNED" -eq 1 ]]; then
        running="$(run_version "${CPF_TOOL_CMD[@]}")"
        if [[ "$CPF_TOOL_SOURCE" == mise ]]; then
            expected="$m_pin"
            CPF_TOOL_SOURCE="mise ($m_src)"
        elif [[ "$CPF_TOOL_SOURCE" == .tool-versions ]]; then
            expected="$tv"
        else
            expected="$pyv"
        fi
        if [[ "$running" == "$expected" ]]; then
            add_tool shellcheck pinned "$CPF_TOOL_SOURCE" "$expected" "$running"
        else
            add_tool shellcheck broken "$CPF_TOOL_SOURCE" "$expected" "${running:-unknown}"
            add_finding broken shellcheck "pinned $expected ($CPF_TOOL_SOURCE) but ${running:-an unknown version} runs" \
                "reinstall the pinned version (mise install, bash .cpf/runtime/pins.sh ensure, or clear the cpf-dev-tools cache)"
        fi
        return 0
    fi

    running=""
    [[ "$CPF_TOOL_SOURCE" == PATH ]] && running="$(run_version shellcheck)"
    if [[ -n "$CPF_TOOL_PIN_ERROR" ]]; then
        # A shellcheck mise declares has no other source (CPF_TOOL_SOURCE is
        # then the PATH copy the gate refuses to run).
        if [[ -n "$m_in" ]] && { cpf_mise_active || cpf_mise_broken; } && [[ "$CPF_TOOL_PIN_ERROR" == *mise* ]]; then
            add_tool shellcheck broken "mise (${m_src:-$m_in})" "$m_pin" "${running:-none}"
            add_finding broken shellcheck "$CPF_TOOL_PIN_ERROR" "$(mise_fix)"
            return 0
        fi
        add_tool shellcheck broken "$CPF_TOOL_SOURCE" "${tv:-$pyv}" "${running:-none}"
        if [[ "$tv_bad" -eq 1 ]]; then
            add_finding broken shellcheck "$CPF_TOOL_PIN_ERROR" \
                "write one exact version: shellcheck <X.Y.Z>"
        elif [[ -n "$tv" ]]; then
            add_finding broken shellcheck "$CPF_TOOL_PIN_ERROR" \
                "make the pinned version installable: add its release checksums to .cpf/shellcheck-checksums (<version> <os>.<arch> <sha256>), or check that the release download works from here"
        else
            add_finding broken shellcheck "$CPF_TOOL_PIN_ERROR" \
                "create the environment (bash .cpf/runtime/pins.sh ensure) or set up uv in this job"
        fi
        return 0
    fi
    local fix="add \"shellcheck 0.12.0\" to .tool-versions (installed from the upstream release, checksum-verified), or add shellcheck-py==0.12.0.1 to the project's uv dependencies"
    if [[ "$CPF_TOOL_SOURCE" == none ]]; then
        # Without a policy section shellcheck still checks **/*.sh.
        in_scope shellcheck '**/*.sh' || return 0
        add_tool shellcheck broken none "" none
        if [[ -n "$m_decl" && -n "$MISE_WHY" ]]; then
            fix="$MISE_FIX; or $fix"
        else
            fix="$fix, or pin it with mise (optional)"
        fi
        add_finding broken shellcheck "no copy found, and it has files to check: the gate fails" \
            "$fix; or exclude the files in .cpf/policy.json (hooks.shellcheck.exclude)"
        return 0
    fi
    add_tool shellcheck unpinned "$CPF_TOOL_SOURCE" "" "${running:-none}"
    if [[ -n "$m_decl" && -n "$MISE_WHY" ]]; then
        add_finding unpinned shellcheck "$m_in declares shellcheck $m_decl but $MISE_WHY; runs from $CPF_TOOL_SOURCE" \
            "$MISE_FIX"
        return 0
    fi
    add_finding unpinned shellcheck "not pinned; runs from $CPF_TOOL_SOURCE" "$fix"
}

# --- node linters -------------------------------------------------------------

# The version the lockfile (cpf_node_lock) has for <package>: the locked
# version for npm; for pnpm, yarn and bun <declared> when the lockfile has
# that version. Empty when it does not lock it.
node_locked() {
    local pkg="$1" declared="$2" lock="$PROJECT_ROOT/$CPF_NODE_LOCK" re="${2//./\\.}"
    case "${CPF_NODE_LOCK##*/}" in
        package-lock.json | npm-shrinkwrap.json)
            # A workspace package's own copy, else the hoisted one.
            jq -r --arg p "$pkg" --arg w "$NODE_ROOT" '
                .packages["\($w)/node_modules/\($p)"].version // .packages["node_modules/\($p)"].version
                // .dependencies[$p].version // empty' "$lock" 2>/dev/null || true
            ;;
        pnpm-lock.yaml)
            if grep -qE "(^|[[:space:]/'\"])${pkg}[@/]$re([^0-9A-Za-z.-]|\$)" "$lock"; then echo "$declared"; fi
            ;;
        yarn.lock | bun.lock)
            if grep -qE "(^|[[:space:]\"])$pkg@(npm:)?$re([^0-9A-Za-z.-]|\$)" "$lock"; then echo "$declared"; fi
            ;;
        # Binary: its presence is all that can be read.
        bun.lockb) echo "$declared" ;;
    esac
    return 0
}

# The directories below the root whose package.json declares the most node
# linters, as NODE_ROOTS, when the policy names no node root and the root's own
# package.json declares none. Asked for a finding only, once.
NODE_ROOTS=()
NODE_ROOTS_KNOWN=0
find_node_roots() {
    local f dir pkg n best=1
    [[ "$NODE_ROOTS_KNOWN" -eq 0 ]] || return 0
    NODE_ROOTS_KNOWN=1
    [[ "$NODE_ROOT" == . ]] || return 0
    for pkg in prettier markdownlint-cli2; do
        [[ -z "$(cpf_node_declared "$pkg" || echo unreadable)" ]] || return 0
    done
    while IFS= read -r -d '' f; do
        dir="${f%/package.json}"
        [[ "$dir" != *[[:cntrl:]]* && -f "$PROJECT_ROOT/$f" ]] || continue
        ! cpf_foreign_dir "$dir" || continue
        n="$(jq -r '(.devDependencies // {}) + (.dependencies // {})
            | [has("prettier", "markdownlint-cli2") | select(.)] | length' "$PROJECT_ROOT/$f" 2>/dev/null)" || continue
        [[ "$n" =~ ^[0-9]+$ && "$n" -ge "$best" ]] || continue
        [[ "$n" -eq "$best" ]] || NODE_ROOTS=()
        best="$n"
        NODE_ROOTS+=("$dir")
    done < <(git -C "$PROJECT_ROOT" ls-files -z --cached --others --exclude-standard -- '*/package.json' 2>/dev/null)
}

check_node() { # <package> <policy hook>
    local pkg="$1" hook="$2" declared="" locked="" installed running pl pm="npm" ci
    local pj="${NODE_PREFIX}package.json"
    if ! declared="$(cpf_node_declared "$pkg")"; then
        add_tool "$pkg" broken "$pj" "" unknown
        add_finding broken "$pkg" "$pj is not readable JSON" "fix $pj (a merge conflict?)"
        return 0
    fi
    cpf_node_lock
    pl="$CPF_NODE_LOCK"
    case "${pl##*/}" in
        pnpm-lock.yaml) pm=pnpm ;;
        yarn.lock) pm=yarn ;;
        bun.lock*) pm=bun ;;
    esac
    ci="$(cpf_node_install_cmd)"
    installed="$(cpf_node_installed "$pkg")"
    local fix_add="add \"$pkg\": \"<X.Y.Z>\" (exact) to devDependencies in $pj, run $pm install, commit ${pl:-the lockfile}; for a monorepo whose tooling lives in a subdirectory, set \"node\": {\"root\": \"<dir>\"} in .cpf/policy.json"

    local m_decl="" m_pin="" m_src="" m_in=""
    if cpf_mise_pin "$pkg"; then
        m_decl="$CPF_MISE_DECLARED"
        m_pin="$CPF_MISE_PIN"
        m_src="$CPF_MISE_PIN_SOURCE"
        m_in="$CPF_MISE_DECLARED_IN"
        check_mise_lock "$pkg"
        if cpf_mise_exact "$declared"; then
            check_mise_agrees "$pkg" "$declared" "$pj" "$m_pin" "$m_src"
        fi
    fi

    if [[ -z "$declared" ]]; then
        # Pinned below the root: the policy only has to say where.
        find_node_roots
        if [[ "${#NODE_ROOTS[@]}" -eq 1 ]]; then
            fix_add="set \"node\": $(jq -nc --arg r "${NODE_ROOTS[0]}" '{root: $r}') in .cpf/policy.json (${NODE_ROOTS[0]}/package.json declares the node linters); or $fix_add"
        elif [[ "${#NODE_ROOTS[@]}" -gt 1 ]]; then
            fix_add="$fix_add (the node linters are declared in: $(printf '%s, ' "${NODE_ROOTS[@]}" | sed 's/, $//'))"
        fi
        running=""
        cpf_node_tool "$pkg" && running="$(run_version "${CPF_TOOL_CMD[@]}")"
        if [[ "$CPF_TOOL_SOURCE" == mise ]]; then
            if [[ "$CPF_TOOL_PINNED" -ne 1 ]]; then
                add_tool "$pkg" unpinned mise "" "${running:-unknown}"
                add_finding unpinned "$pkg" "$m_in asks for \"${m_decl:-?}\", not one version" \
                    "set an exact version for $pkg in $m_in [tools] and run mise install, or $fix_add"
            elif [[ "$running" == "$m_pin" ]]; then
                add_tool "$pkg" pinned "mise ($m_src)" "$m_pin" "$running"
            else
                add_tool "$pkg" broken "mise ($m_src)" "$m_pin" "${running:-unknown}"
                add_finding broken "$pkg" "pinned $m_pin (mise, $m_src) but ${running:-an unknown version} runs" "mise install"
            fi
            return 0
        fi
        if [[ -n "$CPF_TOOL_PIN_ERROR" ]]; then
            add_tool "$pkg" broken "mise (${m_src:-$m_in})" "$m_pin" "${installed:-${running:-none}}"
            add_finding broken "$pkg" "$CPF_TOOL_PIN_ERROR" "$(mise_fix)"
            return 0
        fi
        if [[ -z "$CPF_TOOL_SOURCE" ]]; then
            in_scope "$hook" || return 0
            add_tool "$pkg" broken none "" none
            local fix="$fix_add"
            if [[ -n "$m_decl" && -n "$MISE_WHY" ]]; then
                fix="$MISE_FIX; or $fix"
            else
                fix="$fix; or pin it with mise (optional)"
            fi
            add_finding broken "$pkg" "no copy found, and the policy turns it on (hooks.$hook) with files to check: the gate fails" \
                "$fix; or remove hooks.$hook from .cpf/policy.json"
            return 0
        fi
        add_tool "$pkg" unpinned "$CPF_TOOL_SOURCE" "" "${installed:-${running:-none}}"
        if [[ -n "$m_decl" && -n "$MISE_WHY" ]]; then
            add_finding unpinned "$pkg" "$m_in declares $pkg $m_decl but $MISE_WHY; runs from $CPF_TOOL_SOURCE" \
                "$MISE_FIX"
        else
            add_finding unpinned "$pkg" "not declared in $pj" "$fix_add"
        fi
        return 0
    fi
    if ! cpf_mise_exact "$declared"; then
        if [[ -z "$installed" ]]; then
            add_tool "$pkg" broken "$pj" "$declared" none
            add_finding broken "$pkg" "$pj declares $declared but it is not installed" "$ci; and to pin it, $fix_add"
            return 0
        fi
        add_tool "$pkg" unpinned "$pj" "$declared" "$installed"
        add_finding unpinned "$pkg" "$pj allows a range (\"$declared\"), not one version" "$fix_add"
        return 0
    fi
    [[ -n "$pl" ]] && locked="$(node_locked "$pkg" "$declared")"
    if [[ -z "$locked" ]]; then
        add_tool "$pkg" broken "$pj" "$declared" "${installed:-none}"
        if [[ -z "$pl" ]]; then
            add_finding broken "$pkg" "$pj pins $declared but there is no lockfile (package-lock.json, pnpm-lock.yaml, yarn.lock, bun.lock)" \
                "run npm install (or pnpm, yarn, bun install) and commit the lockfile"
        else
            add_finding broken "$pkg" "$pj pins $declared but $pl does not lock it" \
                "run $pm install and commit $pl"
        fi
        return 0
    fi
    if [[ "$locked" != "$declared" ]]; then
        add_tool "$pkg" broken "$pl" "$declared" "${installed:-none}"
        add_finding broken "$pkg" "$pj pins $declared, $pl has $locked" "run $pm install"
        return 0
    fi
    if [[ "$installed" == "$declared" ]]; then
        add_tool "$pkg" pinned "$pl" "$declared" "$installed"
    elif [[ -z "$installed" ]]; then
        add_tool "$pkg" broken "$pl" "$declared" none
        add_finding broken "$pkg" "pinned $declared but not installed" "$ci"
    else
        add_tool "$pkg" broken "$pl" "$declared" "$installed"
        add_finding broken "$pkg" "pinned $declared but $installed is installed" "$ci"
    fi
}

# --- CI files -----------------------------------------------------------------

# Does the pipeline include <file>, one of ci/gitlab/? It does when another
# GitLab file names it (or a pattern in that directory) outside a comment. A
# base that an upgrade replaced can stay there and runs nowhere. Without a
# .gitlab-ci.yml the pipeline is somewhere cpf does not know: yes.
ci_file_included() {
    local f
    [[ -f "$PROJECT_ROOT/.gitlab-ci.yml" ]] || return 0
    for f in "$PROJECT_ROOT"/.gitlab-ci.yml "$PROJECT_ROOT"/.gitlab-ci/*.yml "$PROJECT_ROOT"/ci/gitlab/*.yml; do
        [[ -f "$f" && ! "$f" -ef "$1" ]] || continue
        ! awk -v name="ci/gitlab/${1##*/}" '
            { sub(/^[ \t]*#.*$/, ""); sub(/[ \t]#.*$/, "") }
            index($0, name) || /ci\/gitlab\/[^ \t"]*\*/ || /(^|[\/" \t])\*\*/ { hit = 1; exit }
            END { exit !hit }' "$f" || return 0
    done
    return 1
}

scan_ci() {
    local files=() f platform=""
    # Files of a platform the project does not use run nowhere.
    if [[ -f "$PROJECT_ROOT/.specforge-ci-platform" ]]; then
        read -r platform <"$PROJECT_ROOT/.specforge-ci-platform" || true
        platform="${platform%$'\r'}"
    fi
    case "$platform" in github | gitlab | jenkins) ;; *) platform="" ;; esac
    for f in "$PROJECT_ROOT"/.gitlab-ci.yml "$PROJECT_ROOT"/.gitlab-ci/*.yml \
        "$PROJECT_ROOT"/.github/workflows/*.yml "$PROJECT_ROOT"/.github/workflows/*.yaml \
        "$PROJECT_ROOT"/.github/actions/*/action.yml "$PROJECT_ROOT"/.github/actions/*/action.yaml \
        "$PROJECT_ROOT"/ci/gitlab/*.yml "$PROJECT_ROOT"/Jenkinsfile; do
        [[ -f "$f" ]] || continue
        case "$platform:${f#"$PROJECT_ROOT"/}" in
            :ci/gitlab/* | gitlab:ci/gitlab/*) ! ci_file_included "$f" || files+=("$f") ;;
            :* | github:.github/* | gitlab:.gitlab-ci* | jenkins:Jenkinsfile) files+=("$f") ;;
        esac
    done
    [[ "${#files[@]}" -gt 0 ]] || return 0
    local rel line_no text why fix t
    while IFS=$'\t' read -r f line_no text; do
        rel="${f#"$PROJECT_ROOT"/}"
        why=""
        fix="remove it: the cpf runtime runs the pinned tools"
        if [[ "$text" == *"cpf: unpinned fallback"* ]]; then
            # cpf's own templates: the line runs only for a linter without
            # a pin.
            for t in shellcheck prettier markdownlint-cli2; do
                [[ "$text" == *"$t"* ]] && has_no_pin "$t" && why+="${why:+, }$t"
            done
            [[ -n "$why" ]] || continue
            add_finding unpinned "$rel:$line_no" "the template's fallback installs an unpinned $why" \
                "pin it (see its own finding); the step then installs the pinned version"
            continue
        fi
        if grep -qE '(apt-get|apt|apk|yum|dnf|brew|choco|snap|zypper)[[:space:]].*(install|add)' <<<"$text"; then
            why="installs a linter with a system package manager"
        elif grep -qE '(-g|--global)([[:space:]]|$)' <<<"$text"; then
            why="installs a linter globally"
        elif grep -qE '(prettier|markdownlint-cli2|shellcheck)@' <<<"$text" \
            && grep -vqE '@[0-9]+\.[0-9]+\.[0-9]+$' \
                <<<"$(grep -oE '(prettier|markdownlint-cli2|shellcheck)@[^[:space:]]*' <<<"$text")"; then
            why="installs a linter by version range"
        elif grep -qE '(npm|pnpm|yarn|bun)[[:space:]]+(install|i|add)[[:space:]]' <<<"$text" \
            && grep -qE '[[:space:]](prettier|markdownlint-cli2|shellcheck)([[:space:]]|$)' <<<"$text"; then
            why="installs a linter without a version"
        elif grep -qE 'uses:[[:space:]]*[^[:space:]]*(markdownlint|prettier|shellcheck)[^[:space:]]*@' <<<"$text"; then
            why="runs the action's own copy of the linter, not the pinned version"
            fix="remove it and run bash .cpf/runtime/verify.sh --boundary ci after the install step, as the cpf templates do"
        elif grep -qE 'shellcheck-py([[:space:]]|$|[<>~!])' <<<"$text"; then
            why="installs shellcheck-py without an exact version"
        elif grep -qE 'koalaman/shellcheck[^[:space:]]*(:latest|:stable)|koalaman/shellcheck(-alpine)?([[:space:]]|$)' <<<"$text"; then
            why="uses a shellcheck image without a version tag"
        fi
        if [[ -n "$why" ]]; then
            add_finding unpinned "$rel:$line_no" "$why: $(sed -E 's/^[[:space:]]+//' <<<"$text" | cut -c1-120)" \
                "$fix"
        fi
    done < <(awk '
        /^[ \t]*(#|\/\/)/ { next }
        /shellcheck|prettier|markdownlint/ { printf "%s\t%d\t%s\n", FILENAME, FNR, $0 }
    ' "${files[@]}")
    scan_setup_actions "${files[@]}"
}

# Has a linter no pin at all (a pin that is only not installed here is
# still one)? Reads its row.
has_no_pin() {
    local tool status source pinned running
    while IFS="$SEP" read -r tool status source pinned running; do
        [[ "$tool" == "$1" ]] || continue
        [[ "$status" == unpinned || ( "$status" == broken && -z "$pinned" ) ]]
        return
    done <<<"$TOOLS"
    return 1
}

# Setup actions that install the newest release when the step names no
# version (or "latest"). Not cpf's tools, but CI then runs another version
# than anywhere else. A step is a list item and the lines indented below it.
scan_setup_actions() {
    local f line_no action want
    while IFS=$'\t' read -r f line_no action want; do
        # setup-uv also takes the version from required-version.
        if [[ "$action" == astral-sh/setup-uv ]] \
            && grep -qsE '^[[:space:]]*required-version[[:space:]]*=' "$PROJECT_ROOT/uv.toml" "$PROJECT_ROOT/pyproject.toml"; then
            continue
        fi
        add_finding unpinned "${f#"$PROJECT_ROOT"/}:$line_no" "$action without a version installs the newest release" \
            "set ${want//|/ or } in the step's with:"
    done < <(awk '
        function indent(s) { match(s, /^ */); return RLENGTH }
        function finish(   re) {
            if (action != "") {
                re = "(^|[ {,\"])(" want ")\"?:[ \t]*[^ \t]"
                if (step !~ re || step ~ ("(^|[ {,\"])(" want ")\"?:[ \t]*[\"\047]?latest"))
                    printf "%s\t%d\t%s\t%s\n", file, at, action, want
            }
            action = ""; step = ""; open = 0
        }
        BEGIN {
            need["actions/setup-node"] = "node-version|node-version-file"
            need["astral-sh/setup-uv"] = "version|version-file"
            need["opentofu/setup-opentofu"] = "tofu_version|tofu_version_file"
            need["hashicorp/setup-terraform"] = "terraform_version"
            need["google-github-actions/setup-gcloud"] = "version"
        }
        FNR == 1 { finish(); file = FILENAME }
        { sub(/\r$/, "") }
        /^[ \t]*(#|$)/ { next }
        {
            line = $0
            sub(/[ \t]#.*$/, "", line)
            if (open && indent(line) <= base) finish()
            if (line ~ /^ *- /) {
                if (!open) { open = 1; base = indent(line) }
            }
            if (!open) next
            step = step "\n " line
            if (match(line, /uses:[ \t]*/)) {
                u = substr(line, RSTART + RLENGTH)
                gsub(/["\047]/, "", u)
                sub(/@.*$/, "", u)
                if (u in need) { action = u; want = need[u]; at = FNR }
            }
        }
        END { finish() }
    ' "$@")
}

# --- report -------------------------------------------------------------------

# --- mise toolchain --------------------------------------------------------------

# Every tool the mise configs declare beyond the linters above (go, node,
# rust, task, python, uv, shfmt, ...): verify.sh puts the mise copies first
# on PATH at every boundary, so each is reported with its pin and the
# version mise resolves (cpf_mise_missing_installs; no install). A declared
# tool that is not installed, or that resolves to another version than its
# pin, is broken. When mise refused, that is the finding, never "nothing
# missing". Without mise the tools are unpinned.
is_linter() {
    case "$1" in
        shellcheck) return 0 ;;
        prettier) policy_has prettier ;;
        markdownlint-cli2) policy_has markdownlint ;;
        *) return 1 ;;
    esac
}

# The version of a tool on PATH, "none" when it is not there. Only of tools
# known here: the config can name any program.
path_version() { # <tool>
    local cmd=("$1" --version) v
    case "$1" in
        go) cmd=(go version) ;;
        python) cmd=(python3 --version) ;;
        rust) cmd=(rustc --version) ;;
        node | npm | pnpm | yarn | bun | uv | task | jq | shfmt | ruff | black | mypy | pytest | golangci-lint | actionlint) ;;
        *) echo unknown ; return 0 ;;
    esac
    command -v "${cmd[0]}" >/dev/null 2>&1 || { echo none ; return 0; }
    v="$("${cmd[@]}" 2>/dev/null </dev/null | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n 1)" || v=""
    printf '%s\n' "${v:-unknown}"
}

check_mise_toolchain() {
    [[ -n "$MISE_CONFIG_PATH" ]] || return 0
    local key short decl pin src in_file tool version inst from msg v i
    if cpf_mise_broken; then
        add_finding broken mise "$CPF_MISE_ERROR" "$MISE_FIX"
    fi
    while IFS= read -r key; do
        [[ -n "$key" ]] || continue
        _cpf_mise_short "$key"
        short="$_CPF_MISE_SHORT"
        # The linters have their own rows above.
        is_linter "$short" && continue
        cpf_mise_pin "$short" || continue
        decl="$CPF_MISE_DECLARED"
        pin="$CPF_MISE_PIN"
        in_file="$CPF_MISE_DECLARED_IN"
        src="${CPF_MISE_PIN_SOURCE:-$in_file}"
        check_mise_lock "$key"
        if [[ -n "$MISE_WHY" ]]; then
            add_tool "$key" unpinned PATH "$pin" "$(path_version "$short")"
            add_finding unpinned "$key" "$in_file declares $key $decl but $MISE_WHY; runs from PATH" "$MISE_FIX"
            continue
        elif cpf_mise_broken; then
            add_tool "$key" broken "mise ($src)" "$pin" unknown
            continue
        fi
        # The entry that is the pin, else the last one listed.
        version="" inst=""
        while IFS="$SEP" read -r tool v i from; do
            [[ -n "$tool" ]] || continue
            version="$v" inst="$i"
            [[ -z "$pin" || "$version" == "$pin" ]] && break
        done <<<"$(mise_rows_of "$short")"
        msg="$(mise_drift_of "$key")"
        if [[ -n "$msg" ]]; then
            add_tool "$key" broken "mise ($src)" "${pin:-$decl}" "${version:-none}"
            add_finding broken "$key" "$msg" "remove the override, or run mise install"
        elif [[ -z "$version" ]]; then
            # Its own `os` list excludes this machine.
            add_tool "$key" excluded "mise ($src)" "$pin" none
        elif [[ "$inst" != true ]]; then
            add_tool "$key" broken "mise ($src)" "${pin:-$decl}" none
            add_finding broken "mise:$key" "$in_file pins $key $version but it is not installed" "mise install"
        elif [[ -z "$pin" ]]; then
            add_tool "$key" unpinned mise "" "$version"
            add_finding unpinned "$key" "$in_file asks for \"$decl\", not one version" \
                "set an exact version for $key in $in_file [tools] (or commit mise.lock) and run mise install"
        else
            add_tool "$key" pinned "mise ($src)" "$pin" "$version"
        fi
    done <<<"$(cpf_mise_toml_tools)"

    # Linters the mise config pins that mise does not honor, unless their
    # own check above already said so.
    while read -r tool version from; do
        [[ -n "$tool" ]] || continue
        _cpf_mise_short "$tool"
        is_linter "$_CPF_MISE_SHORT" || continue
        has_broken "$_CPF_MISE_SHORT" && continue
        add_finding broken "mise:$tool" "$from pins $tool $version but it is not installed" "mise install"
    done <<<"$CPF_MISE_MISSING"
    while IFS="$SEP" read -r tool msg; do
        [[ -n "$tool" ]] || continue
        _cpf_mise_short "$tool"
        is_linter "$_CPF_MISE_SHORT" || continue
        has_broken "$_CPF_MISE_SHORT" && continue
        add_finding broken "mise:$tool" "$msg" "remove the override, or run mise install"
    done <<<"$CPF_MISE_DRIFT"
    return 0
}

# Does <subject> have a broken finding already?
has_broken() {
    [[ $'\n'"$FINDINGS" == *$'\n'"broken$SEP$1$SEP"* ]]
}

# CPF_MISE_ROWS lines of one tool, by short name.
mise_rows_of() {
    local tool rest
    while IFS="$SEP" read -r tool rest; do
        _cpf_mise_short "$tool"
        [[ "$_CPF_MISE_SHORT" == "$1" ]] && printf '%s\n' "$tool$SEP$rest"
    done <<<"$CPF_MISE_ROWS"
    return 0
}

# CPF_MISE_DRIFT message of one key.
mise_drift_of() {
    local tool msg
    while IFS="$SEP" read -r tool msg; do
        [[ "$tool" == "$1" ]] && printf '%s\n' "$msg"
    done <<<"$CPF_MISE_DRIFT"
    return 0
}

if [[ -n "$POLICY_ERROR" ]]; then
    add_finding broken "${POLICY_FILE#"$PROJECT_ROOT"/}" "$POLICY_ERROR" \
        "fix the file; bash .cpf/runtime/lib/cpf-policy.sh validate names the errors"
fi
check_shellcheck
policy_has prettier && check_node prettier prettier
policy_has markdownlint && check_node markdownlint-cli2 markdownlint
check_mise_toolchain
scan_ci
MISE_STATUS="$_CPF_MISE_STATE"
# tool SEP version, for mise pins that are not installed.
MISE_PENDING="$(awk -v sep="$SEP" 'NF { print $1 sep $2 }' <<<"$CPF_MISE_MISSING")"

COUNT=0
BROKEN=0
if [[ -n "$FINDINGS" ]]; then
    COUNT="$(printf '%s' "$FINDINGS" | grep -c .)"
    BROKEN="$(printf '%s' "$FINDINGS" | grep -c "^broken$SEP" || true)"
fi

if [[ "$JSON" -eq 1 ]]; then
    jq -n --arg sev "$SEVERITY" --arg sep "$SEP" --arg root "$NODE_ROOT" \
        --arg tools "$TOOLS" --arg findings "$FINDINGS" \
        --arg mcfg "$MISE_CONFIG_NAME" --arg mstatus "$MISE_STATUS" --arg mpending "$MISE_PENDING" '
        def rows($s): $s | split("\n") | map(select(length > 0) | split($sep));
        {
          severity: $sev,
          node_root: $root,
          tools: [rows($tools)[] | {tool: .[0], status: .[1], source: .[2], pinned: .[3], running: .[4]}],
          findings: [rows($findings)[] | {kind: .[0], subject: .[1], message: .[2], fix: .[3]}],
          mise: {
            config: (if $mcfg == "" then null else $mcfg end),
            status: $mstatus,
            pending: [rows($mpending)[] | {tool: .[0], version: .[1]}]
          }
        }'
else
    echo "Pins (pins.severity: $SEVERITY; node root: $NODE_ROOT)"
    case "$MISE_STATUS" in
        on) echo "  mise: $MISE_CONFIG_NAME" ;;
        missing) echo "  mise: $MISE_CONFIG_NAME present, mise not installed" ;;
        untrusted | failed) echo "  mise: $MISE_CONFIG_NAME, $CPF_MISE_ERROR" ;;
    esac
    while IFS="$SEP" read -r tool status source pinned running; do
        [[ -n "$tool" ]] || continue
        printf '  %-18s %-9s %-26s pinned %-8s running %s\n' "$tool" "$status" \
            "$source" "${pinned:--}" "$running"
    done <<<"$TOOLS"
    if [[ "$COUNT" -gt 0 ]]; then
        echo ""
        echo "Findings ($COUNT; $BROKEN broken):"
        while IFS="$SEP" read -r kind subject message fix; do
            [[ -n "$subject" ]] || continue
            echo "  - [$kind] $subject: $message"
            echo "    fix: $fix"
        done <<<"$FINDINGS"
    fi
fi

if [[ "$MODE" == check && "$COUNT" -gt 0 ]]; then
    if [[ "$BROKEN" -gt 0 ]]; then
        echo "" >&2
        echo "pins: $BROKEN broken pin(s): a declared pin is not honored, or a linter has no copy" >&2
        exit 1
    fi
    if [[ "$SEVERITY" == error ]]; then
        echo "" >&2
        echo "pins: $COUNT unpinned finding(s); pins.severity is error" >&2
        exit 1
    fi
    [[ "$JSON" -eq 1 ]] || echo "" >&2
    echo "WARN: $COUNT unpinned finding(s); set \"pins\": {\"severity\": \"error\"} in .cpf/policy.json to enforce" >&2
fi
exit 0

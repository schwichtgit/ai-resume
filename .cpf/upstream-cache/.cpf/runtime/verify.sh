#!/bin/bash
# shellcheck shell=bash
# cpf checks runtime: the single implementation of cpf's quality checks.
# Every boundary calls this script; none re-implements a check.
#
#   verify.sh --boundary agent          Claude Code Stop hook (plugin shim)
#   verify.sh --boundary git [--staged] git pre-commit hook
#   verify.sh --boundary ci             CI templates (GitHub, GitLab, Jenkins)
#   ... [--report <file>]               also write the per-gate JSON record
#                                       there (default: the git dir's
#                                       cpf-verify-report.json, with
#                                       "@<path>" before .json for a project
#                                       below the top; env CPF_VERIFY_REPORT)
#
# What runs where:
#   static linters   prettier, markdownlint, shellcheck over the file sets
#                    in .cpf/policy.json (all boundaries; staged files only
#                    with --staged)
#   language lint    eslint, ruff check + format --check (or black),
#                    gofmt, go vet, YAML syntax: over the files that differ
#                    from HEAD (agent), the staged files (git), or every
#                    tracked file (ci)
#   project checks   verify-quality orchestrator: built-in walk (tests and
#                    type checks), `task`, or `custom` (agent)
#
# A linter runs from one place only, with the same file set, excludes and
# severity at every boundary: hooks.<tool>.severity in the policy, else
# hooks.verify-quality.severity, else error.
#
# At Stop and commit a linter checks its whole file set, as CI does, when
# something that decides its verdict differs from HEAD: its configuration, its
# part of .cpf/policy.json, or its pinned version (_cpf_config_changes).
#
# Only the built-in walk runs tests, type checks and Clippy: they need the
# whole project built, so they are not part of the git and ci boundaries. A
# project that wants them in CI runs them in a job of its own.
#
# With --staged every linter reads what the commit contains, not the
# working tree (_cpf_prepare_lint_root).
#
# Configuration files above the repository do not count, nor a linter's
# user-wide ones (~/.shellcheckrc): CI has neither, so they would give this
# machine another verdict. Files that no configuration in the repository
# covers are checked with the linter's defaults (_cpf_capture_linter). The same
# holds for a go.work that git ignores or that is above the repository.
#
# A check of a commit fetches nothing through git: no Git LFS content, no
# object that a partial clone lacks. Git LFS files are not linted at any
# boundary, since a checkout may hold only their pointers.
#
# Exit codes: 0 pass (possibly with warnings), 2 at least one check failed.
# A check that has files in scope but cannot run fails. So does a run that
# stops before it is finished (an internal error): at every boundary,
# nothing that was not checked may pass. That includes an environment that
# cannot run any check, one without a jq that runs.
#
# Paths: the project root is $CLAUDE_PROJECT_DIR, else the nearest directory
# with a .cpf/ from the current one up to the top of the repository, else that
# top (cpf_find_project in lib/cpf-tools.sh). Runtime files are found relative
# to this script, which may be a symlink or a copy.
#
# REMOVE AT v0.2.0 markers tag the legacy fallback (no .cpf/policy.json).

set -euo pipefail
# With CDPATH set, cd prints the directory it goes to.
unset CDPATH

BOUNDARY="agent"
STAGED_MODE="all"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --boundary)
            BOUNDARY="${2:-}"
            shift 2
            ;;
        --boundary=*)
            BOUNDARY="${1#--boundary=}"
            shift
            ;;
        --staged)
            STAGED_MODE="--staged"
            shift
            ;;
        --report)
            CPF_VERIFY_REPORT="${2:-}"
            shift 2
            ;;
        --report=*)
            CPF_VERIFY_REPORT="${1#--report=}"
            shift
            ;;
        *)
            echo "verify.sh: unknown argument: $1" >&2
            exit 2
            ;;
    esac
done
case "$BOUNDARY" in
    agent | git | ci) ;;
    *)
        echo "verify.sh: --boundary must be agent, git, or ci (got \"$BOUNDARY\")" >&2
        exit 2
        ;;
esac
# Which files the static linters see: staged (git --staged), committed
# only (ci), or tracked plus untracked-not-ignored (agent).
FILE_MODE="$STAGED_MODE"
if [[ "$BOUNDARY" == "ci" && "$STAGED_MODE" == "all" ]]; then
    FILE_MODE="--tracked"
fi

# Commands run in the background read the stdin they are given: it must exist.
{ : 3<&0; } 2>/dev/null || exec </dev/null

# From here on the run must reach _cpf_write_report, which marks it as
# finished. Any other way out (set -e, set -u, a signal) is an internal
# error and fails. The status the shell reports is not used: bash 3.2 gives
# 0 to an EXIT trap after an unbound variable.
_CPF_TMP=""
_CPF_FINISHED=0
_CPF_SIGNAL=""
_cpf_on_exit() {
    set +eu
    local rc=0 why
    # A second signal must not stop the clean-up.
    trap '' HUP INT TERM
    [[ -z "$_CPF_SIGNAL" ]] || _cpf_stop_children
    if [[ "$_CPF_FINISHED" -ne 1 ]]; then
        rc=2
        why="internal error"
        if [[ -n "$_CPF_SIGNAL" ]]; then
            why="interrupted (SIG$_CPF_SIGNAL)"
        fi
        why="$why${_CPF_GATE_TITLE:+ in the gate \"$_CPF_GATE_TITLE\"}: the checks did not finish, so the run fails"
        echo "cpf: $why" >&2
        FAILED=$((${FAILED:-0} + 1))
        if declare -F _cpf_write_report >/dev/null; then
            _CPF_GATE_LOG=""
            _CPF_OUT="$why"
            _cpf_gate_end
            _cpf_write_report
        fi
    elif [[ "$FAILED" -gt 0 ]]; then
        rc=2
    fi
    if [[ -n "$_CPF_TMP" ]]; then
        rm -rf "${_CPF_TMP:?}"
    fi
    exit "$rc"
}
# After a signal: end what the run has started, and everything that started:
# TERM, and KILL for what is left after two seconds. The commands run in the
# background (_cpf_capture_in), so the trap runs at once; Ctrl-C alone would
# not reach them.
_cpf_stop_children() {
    local pids i pid alive
    pids="$(_cpf_descendants "$$")"
    # shellcheck disable=SC2086  # a list of pids
    kill -TERM $pids 2>/dev/null
    for ((i = 0; i < 20; i++)); do
        alive=""
        for pid in $pids; do
            ! kill -0 "$pid" 2>/dev/null || alive+=" $pid"
        done
        [[ -n "$alive" ]] || return 0
        sleep 0.1 2>/dev/null || sleep 1
    done
    # shellcheck disable=SC2086
    kill -KILL $alive 2>/dev/null
}
trap '_cpf_on_exit' EXIT
trap '_CPF_SIGNAL=HUP; exit 2' HUP
trap '_CPF_SIGNAL=INT; exit 2' INT
trap '_CPF_SIGNAL=TERM; exit 2' TERM

CPF_RUNTIME_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=lib/cpf-tools.sh
# shellcheck disable=SC1091
source "$CPF_RUNTIME_DIR/lib/cpf-tools.sh"
PROJECT_ROOT="${CLAUDE_PROJECT_DIR:-$(cpf_find_project "$PWD" "" "${BASH_SOURCE[0]%/*}")}"
# Checks run from other directories: both paths must be absolute.
if [[ "$PROJECT_ROOT" != /* ]]; then
    PROJECT_ROOT="$(cd "$PROJECT_ROOT" && pwd)"
fi
if [[ -n "${GIT_INDEX_FILE:-}" && "$GIT_INDEX_FILE" != /* ]]; then
    GIT_INDEX_FILE="$PWD/$GIT_INDEX_FILE"
    export GIT_INDEX_FILE
fi
export CPF_PROJECT_ROOT="$PROJECT_ROOT"
# jq must run, not only exist: a version manager's shim without a version
# fails on every call, and an unread policy turns the linters off.
if ! cpf_jq_works; then
    echo "cpf: $CPF_JQ_PROBLEM" >&2
    _CPF_FINISHED=1
    FAILED=1
    exit 2
fi
# In a partial clone git would fetch an object it lacks.
[[ "$BOUNDARY" != "git" ]] || export GIT_NO_LAZY_FETCH=1

# ---------------------------------------------------------------------------
# Per-gate record (observability). Each top-level gate runs through
# _cpf_gate, which notes its verdict, duration, and the tool it resolved.
# The record is written as JSON at the end of the run; report.sh renders
# it for CI. In GitHub Actions and GitLab CI each gate's log is also a
# collapsible group. None of this may change the verdict: every step is
# guarded.
# ---------------------------------------------------------------------------
_CPF_GATES_JSONL=""
_CPF_RUN_START_MS=""

_cpf_now_ms() {
    if [[ -n "${EPOCHREALTIME:-}" ]]; then
        local t="${EPOCHREALTIME/[.,]/}"
        printf '%s\n' "${t:0:13}"
    else
        printf '%s000\n' "$(date +%s)"
    fi
}

_cpf_section_start() {
    local id="$1" title="$2"
    if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
        echo "::group::$title"
    elif [[ "${GITLAB_CI:-}" == "true" ]]; then
        printf '\033[0Ksection_start:%s:cpf_%s[collapsed=false]\r\033[0K%s\n' "$(date +%s)" "$id" "$title"
    fi
    return 0
}

_cpf_section_end() {
    local id="$1"
    if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
        echo "::endgroup::"
    elif [[ "${GITLAB_CI:-}" == "true" ]]; then
        printf '\033[0Ksection_end:%s:cpf_%s\r\033[0K\n' "$(date +%s)" "$id"
    fi
    return 0
}

# _cpf_gate_begin <id> <title> ... run the gate ... _cpf_gate_end
# The gate function is called directly between the two (not passed as an
# argument), so it runs in this shell and shellcheck can follow it.
_CPF_GATE_ID=""
_CPF_GATE_TITLE=""
_CPF_GATE_F0=0
_CPF_GATE_W0=0
_CPF_GATE_C0=0
_CPF_GATE_T0=0
_cpf_gate_begin() {
    _CPF_GATE_ID="$1"
    _CPF_GATE_TITLE="$2"
    _CPF_GATE_F0="$FAILED"
    _CPF_GATE_W0="$WARNINGS"
    _CPF_GATE_C0="$CHECKS_RUN"
    _CPF_GATE_T0="$(_cpf_now_ms)"
    CPF_TOOL_SOURCE=""
    CPF_TOOL_CMD=()
    CPF_GATE_FILES=""
    _CPF_OUT=""
    _CPF_GATE_LOG=""
    _cpf_section_start "$_CPF_GATE_ID" "$_CPF_GATE_TITLE"
}

# The tool a gate ran: CPF_TOOL_CMD[0], or for `env VAR=x ... <tool>` (the
# mise node wrapper) the first word after the assignments.
_cpf_gate_tool() {
    local w seen_env=0
    for w in "${CPF_TOOL_CMD[@]:-}"; do
        if [[ "$seen_env" -eq 0 && "$w" == "env" ]]; then
            seen_env=1
            continue
        fi
        [[ "$seen_env" -eq 1 && "$w" == *=* ]] && continue
        printf '%s\n' "$w"
        return 0
    done
}

_cpf_gate_end() {
    local t1 verdict tool detail=""
    [[ -n "$_CPF_GATE_ID" ]] || return 0
    _cpf_section_end "$_CPF_GATE_ID"
    t1="$(_cpf_now_ms)"
    if [[ "$FAILED" -gt "$_CPF_GATE_F0" ]]; then
        verdict="fail"
    elif [[ "$WARNINGS" -gt "$_CPF_GATE_W0" ]]; then
        verdict="warn"
    elif [[ "$CHECKS_RUN" -eq "$_CPF_GATE_C0" && -z "$CPF_GATE_FILES" ]]; then
        verdict="skipped"
    else
        verdict="pass"
    fi
    if [[ "$verdict" == "fail" || "$verdict" == "warn" ]]; then
        # What the gate's failing checks printed; the last output otherwise.
        detail="$(_cpf_tail 60 300 <<<"${_CPF_GATE_LOG:-${_CPF_OUT:-}}")" || detail=""
    fi
    # Which mise config, as pins.sh says it.
    tool="$(_cpf_gate_tool)"
    if [[ "${CPF_TOOL_SOURCE:-}" == mise ]] && cpf_mise_pin "${tool##*/}"; then
        CPF_TOOL_SOURCE="mise (${CPF_MISE_PIN_SOURCE:-$CPF_MISE_DECLARED_IN})"
    fi
    jq -nc --arg id "$_CPF_GATE_ID" --arg title "$_CPF_GATE_TITLE" --arg verdict "$verdict" \
        --argjson ms "$((t1 - _CPF_GATE_T0))" \
        --argjson failed "$((FAILED - _CPF_GATE_F0))" \
        --argjson warnings "$((WARNINGS - _CPF_GATE_W0))" \
        --argjson checks "$((CHECKS_RUN - _CPF_GATE_C0))" --arg files "${CPF_GATE_FILES:-}" \
        --arg tool "$tool" --arg source "${CPF_TOOL_SOURCE:-}" \
        --arg detail "$detail" \
        '{id: $id, title: $title, verdict: $verdict, duration_ms: $ms,
          failed: $failed, warnings: $warnings, checks: $checks,
          files: (if $files == "" then null else ($files | tonumber) end),
          tool: (if $tool == "" then null else $tool end),
          tool_source: (if $source == "" then null else $source end),
          detail: (if $detail == "" then null else $detail end)}' \
        >>"$_CPF_GATES_JSONL" 2>/dev/null || true
    _CPF_GATE_ID=""
    _CPF_GATE_TITLE=""
    return 0
}

_cpf_report_path() {
    if [[ -n "${CPF_VERIFY_REPORT:-}" ]]; then
        printf '%s\n' "$CPF_VERIFY_REPORT"
        return 0
    fi
    local gd
    gd="$(git -C "$PROJECT_ROOT" rev-parse --absolute-git-dir 2>/dev/null)" || return 1
    cpf_project_suffix "$PROJECT_ROOT"
    printf '%s/cpf-verify-report%s.json\n' "$gd" "$CPF_PROJECT_SUFFIX"
}

# Every run ends with this: it also marks the run as finished.
_cpf_write_report() {
    _CPF_FINISHED=1
    [[ -n "$_CPF_GATES_JSONL" && -f "$_CPF_GATES_JSONL" ]] || return 0
    local out end verdict="pass"
    out="$(_cpf_report_path)" || { rm -f "$_CPF_GATES_JSONL"; return 0; }
    end="$(_cpf_now_ms)"
    [[ "$WARNINGS" -gt 0 ]] && verdict="warn"
    [[ "$FAILED" -gt 0 ]] && verdict="fail"
    jq -s --arg boundary "$BOUNDARY" --arg verdict "$verdict" \
        --arg version "$(cat "$CPF_RUNTIME_DIR/VERSION" 2>/dev/null || echo unknown)" \
        --argjson ms "$((end - _CPF_RUN_START_MS))" \
        --argjson failed "$FAILED" --argjson warnings "$WARNINGS" \
        --argjson checks "$CHECKS_RUN" \
        '{schema: 1, boundary: $boundary, runtime_version: $version,
          verdict: $verdict, duration_ms: $ms, failed: $failed,
          warnings: $warnings, checks: $checks, gates: .}' \
        "$_CPF_GATES_JSONL" >"$out.tmp" 2>/dev/null || true
    if [[ -s "$out.tmp" ]]; then
        mv -f "$out.tmp" "$out" 2>/dev/null || true
    fi
    rm -f "$out.tmp" 2>/dev/null || true
    rm -f "$_CPF_GATES_JSONL"
    return 0
}

_CPF_RUN_START_MS="$(_cpf_now_ms)"
# Everything the run writes for itself: file lists, the staged tree, the
# gate records. Physical path: tools print it, and output maps it back.
if ! _CPF_TMP="$(mktemp -d "${TMPDIR:-/tmp}/cpf-verify.XXXXXX")"; then
    _CPF_TMP=""
    echo "cpf: cannot create a temporary directory in ${TMPDIR:-/tmp}" >&2
    exit 2
fi
_CPF_TMP="$(cd -P "$_CPF_TMP" && pwd -P)"
_CPF_GATES_JSONL="$_CPF_TMP/gates.jsonl"
: >"$_CPF_GATES_JSONL"
POLICY_LIB="$CPF_RUNTIME_DIR/lib/cpf-policy.sh"

# Per-run state shared between dispatchers and the legacy walker.
FAILED=0
WARNINGS=0
CHECKS_RUN=0


# Output of a tool shown under a FAIL/WARN/INTERNAL line: the last lines, and
# before them the first ones that look like an error (_cpf_excerpt); and the
# per-line character cap. Overridable for tests and noisy tools.
CPF_OUTPUT_TAIL_LINES="${CPF_OUTPUT_TAIL_LINES:-20}"
CPF_OUTPUT_ERROR_LINES="${CPF_OUTPUT_ERROR_LINES:-10}"
CPF_OUTPUT_LINE_CHARS="${CPF_OUTPUT_LINE_CHARS:-240}"

# _cpf_capture_in <dir> <command...>: run it from <dir> with stdout and stderr
# captured. Sets _CPF_RC and _CPF_OUT. The `|| _CPF_RC=$?` form keeps a
# failing tool from ending the run. The directory is an argument, instead of
# a `(cd dir && run_check ...)` by the caller, because that subshell would
# drop the FAILED and WARNINGS counts.
#
# The output goes to a file, not through $(...): a process the command leaves
# in the background (a server, a daemon) keeps the pipe open, and the gate
# would wait for as long as that process lives. A new file each time: such a
# process may still write to the old one.
_CPF_CAPTURES=0
_cpf_capture_in() {
    local dir="$1" out
    shift
    _CPF_CAPTURES=$((_CPF_CAPTURES + 1))
    out="$_CPF_TMP/out.$_CPF_CAPTURES"
    _CPF_RC=0
    # In the background, and waited for: a trap runs only between commands,
    # but interrupts a wait. <&0: a background command gets no stdin of its
    # own.
    (cd "$dir" && "$@") <&0 >"$out" 2>&1 &
    wait "$!" || _CPF_RC=$?
    _CPF_OUT="$(<"$out")"
}

# _cpf_tail <lines> <chars>: the last lines of stdin, each cut to <chars>
# bytes, with paths in the staged tree shown as project paths. A carriage
# return becomes a space: GitHub Actions reads it as a line end, so a file
# name holding one could start a line with a workflow command. LC_ALL=C:
# tool output may be invalid UTF-8, on which the BSD tools stop.
_cpf_tail() {
    LC_ALL=C tail -n "$1" | _cpf_map | LC_ALL=C cut -c "1-$2"
}
_cpf_map() {
    LC_ALL=C tr '\r' ' ' \
        | CPF_MAP_FROM="$_CPF_TMP/index" CPF_MAP_TO="$PROJECT_ROOT" LC_ALL=C awk '
            BEGIN { from = ENVIRON["CPF_MAP_FROM"]; to = ENVIRON["CPF_MAP_TO"]; n = length(from) }
            {
                line = $0
                out = ""
                while ((i = index(line, from)) > 0) {
                    out = out substr(line, 1, i - 1) to
                    line = substr(line, i + n)
                }
                print out line
            }'
}

# _cpf_excerpt <errors> <tail>: stdin when it has at most <errors> + <tail>
# lines. Else its first <errors> lines that look like an error, each with the
# line it is indented under (ESLint names the file there), and the last <tail>
# lines, with a line for each gap. The first error of a long run is often the
# only one that matters, and it is not at the end.
_cpf_excerpt() {
    LC_ALL=C awk -v max="$1" -v last="$2" '
        # 0 no, 1 a place in a file (a warning, perhaps), 2 an error.
        function kind(s) {
            gsub(/\033\[[0-9;]*[A-Za-z]/, "", s)
            s = tolower(s)
            gsub(/(^|[^0-9.])(0|no) (errors?|failures?|failed|problems?)/, "", s)
            # A test that passes, a package that is built: "error" is a name.
            if (s ~ /^test .* \.\.\. (ok|ignored)[ \t]*$/ \
                || s ~ /^[^ \t]+\.py::.* (passed|skipped|xfail)([ \t]+\[ *[0-9]+%\])?[ \t]*$/ \
                || s ~ /^[ \t]*(--- (pass|skip): |=== (run|pause|cont|name) |ok [0-9]+ )/ \
                || (s ~ /^[ \t]*(✓|✔|√) / && s !~ /(✗|✖|✕|×|✘|[1-9][0-9]* (failed|failures?|errors?))/) \
                || s ~ /^[ \t]*(compiling|checking|building|documenting|downloading|downloaded|fresh) [a-z0-9_-]+ v[0-9][^ \t:]*([ \t]+\([^)]*\))?[ \t]*$/) return 0
            if (s ~ /(^|[^a-z])(errors?|fail|failed|failure|failures|fatal|panic|exception|traceback|cannot|can.t|undefined|unresolved)([^a-z]|$)/ \
                || s ~ /[a-z](error|exception)([^a-z]|$)/) return 2
            if (s !~ /^[^ \t:]*[a-z][^ \t:]*:[0-9]+(:[0-9]+)?:/ && s !~ /^ *--> [^ ]+:[0-9]+/) return 0
            return s ~ /(warning|note|info|style|hint)/ ? 1 : 2
        }
        { line[NR % (last + 1)] = $0 }
        # Only lines that have left the tail count.
        NR > last { look(line[(NR - last) % (last + 1)], NR - last) }
        NR <= max + last { all = all $0 "\n" }
        function look(s, at,   k) {
            if (s !~ /^[ \t]/ && s != "") { head = s; headat = at }
            k = (n[2] < max || n[1] < max) ? kind(s) : 0
            if (!k || n[k] >= max) return
            n[k]++
            if (s ~ /^[ \t]/ && headat > shown[k]) keep(k, head, headat)
            keep(k, s, at)
        }
        function keep(k, s, at) {
            text[k] = text[k] gap(at - shown[k] - 1)
            text[k] = text[k] s "\n"
            shown[k] = at
        }
        function gap(left) { return left > 0 ? "[... " left " line(s)]\n" : "" }
        END {
            if (NR <= max + last) { printf "%s", all; exit }
            k = n[2] ? 2 : 1
            printf "%s%s", text[k], gap(NR - last - shown[k])
            for (i = NR - last + 1; i <= NR; i++) print line[i % (last + 1)]
        }'
}

# Keep the whole output of a check whose excerpt left something out, in the git
# dir: _CPF_TMP goes away with this run. One file per boundary, begun anew by
# the first such check of a run. Sets _CPF_KEPT to its path, empty when it
# cannot be written.
_CPF_KEPT=""
_CPF_KEPT_STARTED=0
_cpf_keep_output() {
    local gd
    if [[ "$_CPF_KEPT_STARTED" -eq 0 ]]; then
        _CPF_KEPT_STARTED=1
        gd="$(git -C "$PROJECT_ROOT" rev-parse --absolute-git-dir 2>/dev/null)" || return 0
        cpf_project_suffix "$PROJECT_ROOT"
        _CPF_KEPT="$gd/cpf-verify-output$CPF_PROJECT_SUFFIX.$BOUNDARY.log"
        { : >"$_CPF_KEPT"; } 2>/dev/null || _CPF_KEPT=""
    fi
    [[ -n "$_CPF_KEPT" ]] || return 0
    { printf '=== %s ===\n' "$_CPF_GATE_TITLE" && _cpf_map <<<"$_CPF_OUT" && echo; } 2>/dev/null >>"$_CPF_KEPT" || _CPF_KEPT=""
}

# Print a line of cpf's own that holds a file or directory name. The name
# may hold a newline or carriage return, and the text after it would start a
# line of the log: in GitHub Actions a workflow command.
_cpf_say() {
    printf '%s\n' "${1//[[:cntrl:]]/?}"
}

# Print an excerpt of the last captured output to stderr so the agent can see
# which file/rule/test failed, and keep it for the gate's record. No-op when
# the tool printed nothing. Never fails: callers count the result first and
# print second, so output that cannot be printed cannot lose a failure.
_cpf_emit_tail() {
    [[ -n "${_CPF_OUT:-}" ]] || return 0
    local text="" line
    text="$(_cpf_excerpt "$CPF_OUTPUT_ERROR_LINES" "$CPF_OUTPUT_TAIL_LINES" <<<"$_CPF_OUT" \
        | _cpf_tail $((CPF_OUTPUT_TAIL_LINES + 3 * CPF_OUTPUT_ERROR_LINES + 1)) "$CPF_OUTPUT_LINE_CHARS")" || true
    [[ -n "$text" ]] || return 0
    _CPF_GATE_LOG+="$text"$'\n'
    while IFS= read -r line; do
        printf '      | %s\n' "$line"
    done <<<"$text" >&2 || true
    # In CI the git dir goes away with the job.
    if [[ "$BOUNDARY" != "ci" && $'\n'"$text" == *$'\n[... '* ]]; then
        _cpf_keep_output || true
        [[ -z "$_CPF_KEPT" ]] || _cpf_say "      all of the output: $_CPF_KEPT" >&2 || true
    fi
    return 0
}

# Stop the run: nothing after this point can be checked. Args: one line,
# then the message of the tool that failed.
_cpf_abort() {
    FAILED=$((FAILED + 1))
    _cpf_say "  FAIL: $1" >&2
    _CPF_GATE_LOG="FAIL: $1"$'\n'
    _CPF_OUT="${2:-}"
    _cpf_emit_tail
    _cpf_gate_end
    _cpf_write_report
    echo "" >&2
    echo "Quality gate FAILED: the remaining checks did not run." >&2
    exit 2
}

# ---------------------------------------------------------------------------
# File sets and the tree the linters read.
# ---------------------------------------------------------------------------

# _cpf_load_files <tool> [default-include...]: the tool's files, as a
# NUL-separated list in the file _CPF_LIST. Sets _CPF_COUNT.
_cpf_load_files() {
    local tool="$1"
    shift
    _CPF_LIST="$_CPF_TMP/files.$tool"
    if [[ "$_CPF_WHOLE" != *$'\001'"$tool:"* ]]; then
        cpf_tool_files "$tool" "$FILE_MODE" "$@" >"$_CPF_LIST"
        _cpf_count_files "$_CPF_LIST"
        return 0
    fi
    local candidates="$CPF_CANDIDATES_FILE" f why
    _cpf_prepare_lint_root
    cpf_use_candidates "$_CPF_WHOLE_FILE" whole
    # Not every entry of the index is in the commit (git add -N).
    while IFS= read -r -d '' f; do
        [[ ! -f "$CPF_LINT_ROOT/$f" ]] || printf '%s\0' "$f"
    done < <(cpf_tool_files "$tool" whole "$@") >"$_CPF_LIST"
    cpf_use_candidates "$candidates" "$FILE_MODE"
    _cpf_count_files "$_CPF_LIST"
    why="${_CPF_WHOLE#*$'\001'"$tool:"}"
    [[ "$_CPF_COUNT" -eq 0 ]] || _cpf_say "  ${why%%$'\001'*} differs from HEAD: $tool checks all of its $_CPF_COUNT file(s)"
}

_cpf_count_files() {
    local f
    _CPF_COUNT=0
    while IFS= read -r -d '' f; do
        _CPF_COUNT=$((_CPF_COUNT + 1))
    done <"$1"
}

# The directory the linters run in. Without --staged: the project root.
#
# With --staged: a tree with the content of the commit. That is the project
# root itself when nothing on disk differs from the index (`git add -A`,
# `git commit -a`), else a copy of the whole index in the temp directory:
# `shellcheck -x`, go vet, and eslint read files besides the staged ones, so
# a copy of only those would give another verdict than CI. Ignored files
# (node_modules, .venv, generated code) are linked into the copy.
# Untracked files are not: a commit that needs one is broken without it.
#
# Call it in this shell, not in $(...): it sets CPF_LINT_ROOT once.
CPF_LINT_ROOT=""
_cpf_prepare_lint_root() {
    [[ -z "$CPF_LINT_ROOT" ]] || return 0
    if [[ "$STAGED_MODE" != "--staged" ]] || _cpf_index_is_on_disk; then
        CPF_LINT_ROOT="$PROJECT_ROOT"
        return 0
    fi
    local err="$_CPF_TMP/index.err" prefix
    if ! prefix="$(cd "$PROJECT_ROOT" && git rev-parse --show-prefix 2>"$err")" \
        || ! _cpf_export_index "$_CPF_TMP/index" "${prefix%/}" 2>"$err"; then
        _cpf_abort "cannot read the staged files from the git index" "$(cat "$err")"
    fi
    CPF_LINT_ROOT="$_CPF_TMP/index${prefix:+/${prefix%/}}"
}

# Return 0 when linting the working tree is linting the commit: every staged
# file is there, no tracked file differs from the index, and there is no
# untracked file.
_cpf_index_is_on_disk() {
    local f list="$_CPF_TMP/not-in-index"
    (
        cd "$PROJECT_ROOT" || exit 1
        export GIT_OPTIONAL_LOCKS=0
        git diff --name-only -z --no-renames --no-ext-diff --ignore-submodules=all --relative \
            && git ls-files -z --others --exclude-standard --directory --no-empty-directory
    ) >"$list" 2>/dev/null || return 1
    [[ ! -s "$list" ]] || return 1
    # git calls a path outside a sparse checkout unchanged: look for it.
    while IFS= read -r -d '' f; do
        [[ -f "$PROJECT_ROOT/$f" && ! -L "$PROJECT_ROOT/$f" ]] || return 1
    done <"${_CPF_WHOLE_FILE:-$CPF_CANDIDATES_FILE}"
    return 0
}

# git without the Git LFS filter, which would write or download the content
# of LFS files. Their pointers do for the copy: LFS files are not linted.
_cpf_git_no_lfs() {
    git -c filter.lfs.smudge= -c filter.lfs.process= -c filter.lfs.required=false "$@"
}

# _cpf_drop_lfs <list>: take the files that Git LFS holds out of the list.
# Reads the attributes files first: most repositories have no LFS.
_cpf_drop_lfs() {
    local list="$1" f text="" top="$PROJECT_ROOT" common cached=() files=() n=0
    cpf_project_suffix "$PROJECT_ROOT"
    [[ -z "$CPF_PROJECT_SUB" ]] || top="$CPF_GIT_TOP"
    for f in "$PROJECT_ROOT/.gitattributes" "$top/.gitattributes" "$top/.git/info/attributes"; do
        [[ ! -f "$f" ]] || text+="$(<"$f")"
    done
    if [[ "$text" != *filter=lfs* ]]; then
        common="$top/.git"
        [[ -d "$common" ]] || common="$(_cpf_git_common "$top")"
        # git-lfs has worked here: nested attributes files may name it.
        [[ -d "$common/lfs" ]] || return 0
    fi
    [[ "$STAGED_MODE" != "--staged" ]] || cached=(--cached)
    while IFS= read -r -d '' f; do files+=("$f"); done < <(
        cd "$PROJECT_ROOT" && git check-attr ${cached[@]+"${cached[@]}"} -z --stdin filter <"$list" 2>/dev/null \
            | while IFS= read -r -d '' f && IFS= read -r -d '' _ && IFS= read -r -d '' text; do
                if [[ "$text" == lfs ]]; then printf 'L\0'; else printf '%s\0' "F$f"; fi
            done
    )
    # git could not say: leave the list as it is.
    [[ "${#files[@]}" -gt 0 ]] || return 0
    for f in "${files[@]}"; do
        if [[ "$f" == L ]]; then n=$((n + 1)); else printf '%s\0' "${f#F}"; fi
    done >"$list.lfs"
    if [[ "$n" -gt 0 ]]; then
        mv -f "$list.lfs" "$list"
        echo "  $n Git LFS file(s) are not checked"
    fi
}

# _cpf_export_index <tree> <prefix>: write the index to <tree>. <prefix> is
# the project's directory in the repository (empty at its top level).
_cpf_export_index() {
    local tree="$1" dest="$1${2:+/$2}" f parent last="" batch=() missing="$_CPF_TMP/index.missing"
    mkdir -p "$dest" || return 1
    (cd "$PROJECT_ROOT" && _cpf_git_no_lfs checkout-index -a -q --prefix="$tree/") || return 1
    # `checkout-index -a` leaves out sparse-checkout paths; a staged one is
    # part of the commit all the same.
    while IFS= read -r -d '' f; do
        [[ -e "$dest/$f" ]] || printf '%s\0' "$f"
    done <"${_CPF_WHOLE_FILE:-$CPF_CANDIDATES_FILE}" >"$missing"
    if [[ -s "$missing" ]]; then
        # Newer git asks for the option; older git does not know it.
        (cd "$PROJECT_ROOT" && _cpf_git_no_lfs checkout-index -q -z --stdin --ignore-skip-worktree-bits \
            --prefix="$tree/" <"$missing") 2>/dev/null \
            || (cd "$PROJECT_ROOT" && _cpf_git_no_lfs checkout-index -z --stdin --prefix="$tree/" <"$missing") || return 1
    fi
    # `git add -N` entries are in the index, not in the commit.
    while IFS= read -r -d '' f; do
        rm -f "${dest:?}/${f:?}"
    done < <(cd "$PROJECT_ROOT" && git diff --name-only -z --no-ext-diff \
        --ignore-submodules=all --relative --diff-filter=A)
    # Submodules are not exported: use the checked-out ones.
    if [[ -f "$PROJECT_ROOT/.gitmodules" ]]; then
        while IFS= read -r f; do
            f="${f#* }"
            [[ -d "$PROJECT_ROOT/$f" ]] || continue
            rmdir "${dest:?}/${f:?}" 2>/dev/null || true
            if [[ ! -e "$dest/$f" ]]; then
                mkdir -p "$(dirname "$dest/$f")"
                ln -s "$PROJECT_ROOT/$f" "$dest/$f"
            fi
        done < <(git config -f "$PROJECT_ROOT/.gitmodules" --get-regexp '^submodule\..*\.path$' || true)
    fi
    # Ignored files, one ln per directory. A directory the commit does not
    # have (an untracked one holding node_modules) is left out.
    while IFS= read -r -d '' f; do
        f="${f%/}"
        parent="$dest"
        [[ "$f" == */* ]] && parent="$dest/${f%/*}"
        if [[ "$parent" != "$last" && "${#batch[@]}" -gt 0 ]]; then
            ln -s "${batch[@]}" "$last/" 2>/dev/null || true
            batch=()
        fi
        last="$parent"
        [[ -d "$parent" ]] && batch+=("$PROJECT_ROOT/$f")
    done < <(cd "$PROJECT_ROOT" && git ls-files -z --others --ignored --exclude-standard --directory)
    if [[ "${#batch[@]}" -gt 0 ]]; then
        ln -s "${batch[@]}" "$last/" 2>/dev/null || true
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Changes that decide a linter's verdict on files that did not change. A tool
# such a change concerns checks its whole file set. The whole set, not only
# the files below the changed config: configs extend and import each other.
# Of files that hold other things too (package.json, pyproject.toml,
# lockfiles, the policy) only the part that matters is compared; what is not
# known to be irrelevant counts. Not seen: a config that is imported under a
# name that does not contain the tool's.
# ---------------------------------------------------------------------------

# "\001<tool>:<path that changed>\001..."; empty when there is none. The
# whole set is in _CPF_WHOLE_FILE.
_CPF_WHOLE=""
_CPF_WHOLE_FILE=""
_cpf_whole() {
    local why="$1" tool sep=$'\001'
    shift
    for tool in "$@"; do
        [[ "$_CPF_WHOLE" != *"$sep$tool:"* ]] || continue
        _CPF_WHOLE="${_CPF_WHOLE:-$sep}$tool:$why$sep"
    done
}

# _cpf_config_changes: read CPF_CHANGES_FILE, set _CPF_WHOLE.
_cpf_config_changes() {
    local entry full rel prefix status
    _CPF_WHOLE=""
    _CPF_WHOLE_FILE=""
    {
        IFS= read -r -d '' prefix || return 0
        while IFS= read -r -d '' entry; do
            status="${entry:0:1}"
            full="${entry:1}"
            if [[ "$full" == "$prefix"* ]]; then
                rel="${full#"$prefix"}"
            elif [[ "$full" != */* || "$prefix" == "${full%/*}"/* ]]; then
                # Above the project, where the tools look too.
                rel="../${full##*/}"
            else
                continue
            fi
            _cpf_config_change "$status" "$rel" "$full"
        done
    } <"$CPF_CHANGES_FILE"
    CPF_CHANGES_FILE=""
    [[ -n "$_CPF_WHOLE" ]] || return 0
    if [[ "$FILE_MODE" == "--staged" ]]; then
        _CPF_WHOLE_FILE="$_CPF_TMP/whole"
        cpf_candidate_files --index >"$_CPF_WHOLE_FILE" 2>"$_CPF_TMP/whole.err" \
            || _cpf_abort "git cannot list the files of $PROJECT_ROOT" "$(cat "$_CPF_TMP/whole.err")"
        _cpf_drop_lfs "$_CPF_WHOLE_FILE" >/dev/null
    else
        _CPF_WHOLE_FILE="$_CPF_TMP/candidatesall"
    fi
}

# _cpf_config_change <status> <path> <path in the repository>
_cpf_config_change() {
    local status="$1" rel="$2" full="$3" tool
    case "$rel" in
        .cpf/runtime/*)
            _cpf_whole "$rel" shellcheck prettier markdownlint eslint ruff black go yaml
            return 0
            ;;
        .cpf/policy.json)
            _cpf_config_versions "$full" "$rel"
            for tool in shellcheck prettier markdownlint eslint ruff black go yaml; do
                _cpf_part_differs _cpf_policy_part "$tool" || continue
                case "$tool" in ruff | black) _cpf_whole "$rel" ruff black ;; *) _cpf_whole "$rel" "$tool" ;; esac
            done
            return 0
            ;;
        .cpf/shellcheck-*) _cpf_whole "$rel" shellcheck ;;
        mise.toml | .mise.toml | mise.lock | mise/* | .mise/* | .config/mise.toml | .config/mise/*)
            _cpf_whole "$rel" shellcheck prettier markdownlint eslint ruff black go
            ;;
        .tool-versions)
            _cpf_config_versions "$full" "$rel"
            ! _cpf_part_differs _cpf_tool_version_part shellcheck || _cpf_whole "$rel" shellcheck
            ;;
    esac
    case "${rel##*/}" in
        pyproject.toml)
            # A new or deleted one also changes which project owns a file.
            _cpf_config_versions "$full" "$rel"
            if [[ "$status" != M ]] || _cpf_part_differs _cpf_pyproject_part; then _cpf_whole "$rel" ruff black; fi
            ;;
        requirements*.txt)
            _cpf_config_versions "$full" "$rel"
            if [[ "$status" != M ]] || _cpf_part_differs awk '/ruff|black/'; then _cpf_whole "$rel" ruff black; fi
            ;;
        uv.lock)
            _cpf_config_versions "$full" "$rel"
            ! _cpf_part_differs _cpf_uv_part ruff black || _cpf_whole "$rel" ruff black
            ! _cpf_part_differs _cpf_uv_part shellcheck-py || _cpf_whole "$rel" shellcheck
            ;;
        *ruff*.toml) _cpf_whole "$rel" ruff black ;;
        package.json)
            _cpf_config_versions "$full" "$rel"
            if [[ "$status" != M ]] || _cpf_part_differs _cpf_package_part eslint; then _cpf_whole "$rel" eslint; fi
            ! _cpf_part_differs _cpf_package_part prettier || _cpf_whole "$rel" prettier
            ! _cpf_part_differs _cpf_package_part markdownlint || _cpf_whole "$rel" markdownlint
            ;;
        package-lock.json | npm-shrinkwrap.json | pnpm-lock.yaml | yarn.lock | bun.lock)
            _cpf_config_versions "$full" "$rel"
            ! _cpf_part_differs _cpf_lock_part "$(_cpf_eslint_packages)" || _cpf_whole "$rel" eslint
            ! _cpf_part_differs _cpf_lock_part prettier || _cpf_whole "$rel" prettier
            ! _cpf_part_differs _cpf_lock_part markdownlint || _cpf_whole "$rel" markdownlint
            ;;
        bun.lockb) _cpf_whole "$rel" eslint prettier markdownlint ;;
        .gitignore)
            _cpf_whole "$rel" prettier ruff black
            # ESLint reads it only when its config says so.
            ! (cd "$PROJECT_ROOT" && git grep -q gitignore -- '*eslint*') 2>/dev/null || _cpf_whole "$rel" eslint
            ;;
        .editorconfig | package.yaml) _cpf_whole "$rel" prettier ;;
        .shellcheckrc | shellcheckrc) _cpf_whole "$rel" shellcheck ;;
        .golangci.* | go.mod | go.sum | go.work | go.work.sum) _cpf_whole "$rel" go ;;
        # Its package, and those that import it, may need what it declared.
        *.go) [[ "$status" != D ]] || _cpf_whole "$rel" go ;;
        tsconfig*.json | jsconfig.json | .babelrc* | babel.config.*) _cpf_whole "$rel" eslint ;;
    esac
    # The tools' own configs, and what they are likely to import: a name or a
    # directory with the tool's name in it, but not a document or a script.
    case "${rel##*/}" in
        .eslint* | .prettier* | .markdownlint*) ;;
        *.js | *.cjs | *.mjs | *.ts | *.cts | *.mts | *.json | *.jsonc | *.json5 | *.yaml | *.yml | *.toml) ;;
        *) return 0 ;;
    esac
    case "$rel" in *eslint*) _cpf_whole "$rel" eslint ;; esac
    case "$rel" in *prettier*) _cpf_whole "$rel" prettier ;; esac
    case "$rel" in *markdownlint*) _cpf_whole "$rel" markdownlint ;; esac
    return 0
}

# The file at HEAD and as it is checked (the index for a commit), for
# _cpf_part_differs. One that does not exist is empty.
_cpf_config_versions() {
    (
        cd "$PROJECT_ROOT" || exit 0
        git show "HEAD:$1" >"$_CPF_TMP/config.old" 2>/dev/null || : >"$_CPF_TMP/config.old"
        if [[ "$FILE_MODE" == "--staged" ]]; then
            git show ":$1" 2>/dev/null
        else
            cat "$2" 2>/dev/null
        fi >"$_CPF_TMP/config.new"
    ) || true
}

# _cpf_part_differs <command...>: return 0 when what the command prints for
# the two versions differs. One it cannot read differs.
_cpf_part_differs() {
    local old new
    old="$("$@" <"$_CPF_TMP/config.old" 2>/dev/null)" || return 0
    new="$("$@" <"$_CPF_TMP/config.new" 2>/dev/null)" || return 0
    [[ "$old" != "$new" ]]
}

_cpf_policy_part() {
    jq -c --arg t "$1" '[.hooks[$t], (.hooks["verify-quality"] | {severity, on_missing_runner}), .node]'
}

# pyproject.toml without the tables ruff and black do not read. A line that
# names one of them, or the Python version they infer rules from, always counts.
_cpf_pyproject_part() {
    awk '
        /^[ \t]*\[/ {
            t = $0
            gsub(/[][ \t\r]|#.*$/, "", t)
            skip = (t ~ /^(project|project\.(urls|scripts|gui-scripts|entry-points.*)|build-system)$/ \
                || t ~ /^tool\.(pytest|mypy|coverage)($|\.)/)
        }
        !skip || /ruff|black|requires-python/'
}

_cpf_tool_version_part() {
    awk -v tool="$1" '$1 == tool'
}

_cpf_uv_part() {
    local lock="$_CPF_TMP/config.lock" pkg
    cat >"$lock"
    for pkg in "$@"; do printf '%s %s\n' "$pkg" "$(cpf_uv_lock_version "$pkg" "$lock")"; done
}

# package.json: for ESLint all but what says nothing about code, since rules
# read the dependencies; for the others their config, version and plugins.
_cpf_package_part() {
    if [[ "$1" == "eslint" ]]; then
        jq -cS 'del(.scripts, .version, .description, .keywords, .author, .contributors, .license,
            .repository, .homepage, .bugs, .funding, .prettier, .["lint-staged"], .["markdownlint-cli2"])'
    else
        jq -cS --arg t "$1" '
            (.prettier | if type == "string" then . else null end) as $shared
            | [ if $t == "prettier" then .prettier else .["markdownlint-cli2"] end,
                .overrides, .resolutions, .pnpm,
                ([.dependencies, .devDependencies, .optionalDependencies, .peerDependencies] | map(
                    (. // {}) | with_entries(select((.key | contains($t)) or ($t == "prettier" and .key == $shared))))) ]'
    fi
}

# The lines of a lockfile that name a package matching <regex>, and the two
# after each: npm and yarn 1 write the version below the name.
_cpf_lock_part() {
    awk -v names="$1" '$0 ~ names { n = 3 } n > 0 { print; n-- }'
}

# The packages an ESLint verdict may depend on, as a regex: by name, and what
# the ESLint configs import.
_cpf_eslint_packages() {
    local names
    names="$(cd "$PROJECT_ROOT" && git grep -hoE "(from|import|require\\() *['\"][^'\"./][^'\"]*" -- '*eslint*' 2>/dev/null \
        | sed "s/.*['\"]//" | grep -E '^[A-Za-z0-9@/_-]+$' | grep -vxE 'fs|path|url|module|process' \
        | sort -u | tr '\n' '|')" || true
    printf '%s' "${names}eslint|typescript|babel|globals|stylistic"
}

# _cpf_capture_files [--prefix <p>] <dir> <list> <command...>: run the
# command from <dir> (relative to CPF_LINT_ROOT) with the listed files as
# arguments, relative to <dir>. Sets _CPF_RC and _CPF_OUT. xargs splits a
# list that does not fit on one command line; any failing call fails.
_cpf_capture_files() {
    local prefix="" dir list f args="$_CPF_TMP/args"
    if [[ "$1" == "--prefix" ]]; then
        prefix="$2"
        shift 2
    fi
    dir="$1"
    list="$2"
    shift 2
    while IFS= read -r -d '' f; do
        [[ "$dir" == "." ]] || f="${f#"$dir"/}"
        # Not an option, not a negated pattern.
        [[ -z "$prefix" && "$f" == [-!]* ]] && f="./$f"
        printf '%s%s\0' "$prefix" "$f"
    done <"$list" >"$args"
    _cpf_capture_in "$CPF_LINT_ROOT/$dir" _cpf_in_tree_env xargs -0 "$@" <"$args"
}

# The top of the repository, physical; a project outside one is its own.
_CPF_REPO_TOP=""
_cpf_repo_top() {
    [[ -z "$_CPF_REPO_TOP" ]] || return 0
    _CPF_REPO_TOP="$(cd -P "$PROJECT_ROOT" && pwd -P)"
    [[ -e "$_CPF_REPO_TOP/.git" ]] || _cpf_git_top "$_CPF_REPO_TOP"
    [[ -z "$CPF_GIT_TOP" || "$_CPF_REPO_TOP" != "$CPF_GIT_TOP"/* ]] || _CPF_REPO_TOP="$CPF_GIT_TOP"
}

# _cpf_outside_config <tool>: is there a config the tool would find above the
# repository, or its user-wide one? Sets _CPF_OUTSIDE. Kept for the run.
_CPF_OUTSIDE_KNOWN=$'\001'
_cpf_outside_config() {
    local tool="$1" key=$'\001'"$1="
    if [[ "$_CPF_OUTSIDE_KNOWN" == *"$key"* ]]; then
        _CPF_OUTSIDE="${_CPF_OUTSIDE_KNOWN#*"$key"}"
        _CPF_OUTSIDE="${_CPF_OUTSIDE%%$'\001'*}"
        [[ -n "$_CPF_OUTSIDE" ]]
        return
    fi
    _CPF_CONFIG=""
    _cpf_repo_top
    _cpf_config_outside "$tool" "$_CPF_REPO_TOP" || true
    _CPF_OUTSIDE="$_CPF_CONFIG"
    _CPF_OUTSIDE_KNOWN+="$tool=$_CPF_OUTSIDE"$'\001'
    [[ -n "$_CPF_OUTSIDE" ]]
}

# _cpf_inside_config <tool> <directory in the linted tree>: is there one from
# there up to the top of the repository (or of the exported copy)?
_cpf_inside_config() {
    local tool="$1" dir="${2%/.}" top
    _cpf_repo_top
    top="$_CPF_REPO_TOP"
    if [[ "$CPF_LINT_ROOT" != "$PROJECT_ROOT" ]]; then
        top="$_CPF_TMP/index"
    elif [[ "$dir" != "$top" && "$dir" != "$top"/* ]]; then
        dir="$(cd -P "$dir" && pwd -P)"
    fi
    while :; do
        ! _cpf_has_config "$tool" "$dir" || return 0
        [[ "$dir" == "$top"/* ]] || return 1
        dir="${dir%/*}"
    done
}

# _cpf_capture_linter <tool> <dir> <list> <command...>: _cpf_capture_files.
# Where a configuration outside the repository would apply, the files that
# none inside covers run on their own, with the tool's defaults.
_cpf_capture_linter() {
    local tool="$1" dir="$2" list="$3" f at last="" inside=1 rc=0 out=""
    shift 3
    if ! _cpf_outside_config "$tool"; then
        _cpf_capture_files "$dir" "$list" "$@"
        return 0
    fi
    : >"$list.inside"
    : >"$list.outside"
    while IFS= read -r -d '' f; do
        at="."
        [[ "$f" != */* ]] || at="${f%/*}"
        if [[ "$at" != "$last" ]]; then
            last="$at"
            inside=0
            ! _cpf_inside_config "$tool" "$CPF_LINT_ROOT/$at" || inside=1
        fi
        if [[ "$inside" -eq 1 ]]; then
            printf '%s\0' "$f" >>"$list.inside"
        else
            printf '%s\0' "$f" >>"$list.outside"
        fi
    done <"$list"
    at="$CPF_LINT_ROOT/$dir"
    _cpf_neutral_args "$tool" "${at%/.}" "$CPF_LINT_ROOT"
    _CPF_RC=0
    _CPF_OUT=""
    if [[ -s "$list.inside" ]]; then
        _cpf_capture_files "$dir" "$list.inside" "$@"
        rc="$_CPF_RC"
        out="$_CPF_OUT"
    fi
    if [[ -s "$list.outside" ]]; then
        _cpf_capture_files "$dir" "$list.outside" "$@" "${CPF_NEUTRAL[@]}"
        [[ "$rc" -ne 0 ]] || rc="$_CPF_RC"
        out+="${out:+$'\n'}$_CPF_OUT"
    fi
    _CPF_RC="$rc"
    _CPF_OUT="$out"
}

# Environment for a tool that runs in the exported tree. git's variables
# (set in a hook) point at the real checkout. A mise shim refuses a config
# at a path it does not trust; the copy is as trusted as the original. Runs
# "$@"; for _cpf_capture_in, whose subshell the variables stay in.
_cpf_in_tree_env() {
    if [[ "$CPF_LINT_ROOT" != "$PROJECT_ROOT" ]]; then
        unset GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE GIT_PREFIX
        if cpf_mise_active; then
            export MISE_TRUSTED_CONFIG_PATHS="$CPF_LINT_ROOT${MISE_TRUSTED_CONFIG_PATHS:+:$MISE_TRUSTED_CONFIG_PATHS}"
        fi
    fi
    "$@"
}

# run_check [--in <dir>] <name> <command...>
run_check() {
    local dir="."
    if [[ "$1" == "--in" ]]; then
        dir="$2"
        shift 2
    fi
    local name="$1"
    shift
    _cpf_say "  [check] $name"
    _cpf_capture_in "$dir" "$@"
    CHECKS_RUN=$((CHECKS_RUN + 1))
    if [[ "$_CPF_RC" -eq 0 ]]; then
        echo "    PASS"
    else
        FAILED=$((FAILED + 1))
        _cpf_say "    FAIL: $name" >&2
        _cpf_emit_tail
    fi
}

# run_optional_check [--in <dir>] <name> <command...>
run_optional_check() {
    local dir="."
    if [[ "$1" == "--in" ]]; then
        dir="$2"
        shift 2
    fi
    local name="$1"
    shift
    _cpf_say "  [optional] $name"
    _cpf_capture_in "$dir" "$@"
    CHECKS_RUN=$((CHECKS_RUN + 1))
    if [[ "$_CPF_RC" -eq 0 ]]; then
        echo "    PASS"
    else
        WARNINGS=$((WARNINGS + 1))
        _cpf_say "    WARN: $name" >&2
        _cpf_emit_tail
    fi
}

# run_test_check [--in <dir>] <name> <command...>: a test run. Required
# (fails the gate) unless the policy opts in to test_failures = "warn".
CPF_TEST_FAILURES="fail"
run_test_check() {
    if [[ "$CPF_TEST_FAILURES" == "warn" ]]; then
        run_optional_check "$@"
    else
        run_check "$@"
    fi
}

# A language tool the project uses cannot be found, so a check cannot run.
# hooks.verify-quality.on_missing_runner decides: fail (the default), warn,
# or skip; every choice prints a line. --tests: the tool runs the tests, so
# test_failures = "warn" applies too. --fix <text>: how to run the check,
# when it is not by installing the tool. --run <command>: what installs the
# tool on this machine, when that is known.
CPF_ON_MISSING_RUNNER="fail"
# How a tool gets into the CI job, as <fix> of the caller. The GitHub
# workflow with the checks is cpf's own file: no step can be added there.
_cpf_ci_fix() {
    fix="the CI job installs what a lockfile lists (uv.lock, or that of package.json) and what a mise config pins: add the tool there"
    if [[ "${GITLAB_CI:-}" == "true" ]]; then
        fix="$fix, or install it in a step of your own before the checks (ci/gitlab/gitlab-ci-guide.md)"
    elif [[ -n "${JENKINS_URL:-}" ]]; then
        fix="$fix, or install it in a stage of your own before Lint (ci/jenkins/jenkinsfile-guide.md)"
    fi
}
_cpf_runner_missing() {
    local mode="$CPF_ON_MISSING_RUNNER" fix="install it"
    [[ "$BOUNDARY" != "ci" ]] || _cpf_ci_fix
    if [[ "$1" == "--tests" ]]; then
        shift
        [[ "$mode" == "fail" && "$CPF_TEST_FAILURES" == "warn" ]] && mode="warn"
    fi
    if [[ "$1" == "--fix" ]]; then
        fix="$2"
        shift 2
    elif [[ "$1" == "--run" ]]; then
        if [[ -z "$2" ]]; then
            :
        elif [[ "${GITHUB_ACTIONS:-}" == "true" || "${GITLAB_CI:-}" == "true" || -n "${JENKINS_URL:-}" ]]; then
            : # nobody can run it there
        elif [[ "$BOUNDARY" == "ci" ]]; then
            fix="$fix. On this machine, run: $2"
        else
            fix="run: $2"
        fi
        shift 2
    fi
    case "$mode" in
        skip)
            _cpf_say "  SKIP: $1" >&2
            ;;
        warn)
            WARNINGS=$((WARNINGS + 1))
            _CPF_GATE_LOG+="WARN: $1"$'\n'
            _cpf_say "  WARN: $1" >&2
            ;;
        *)
            FAILED=$((FAILED + 1))
            _CPF_GATE_LOG+="FAIL: $1"$'\n'
            _cpf_say "  FAIL: $1" >&2
            _cpf_say "    $fix, or set hooks.verify-quality.on_missing_runner in .cpf/policy.json to \"warn\" or \"skip\"" >&2
            ;;
    esac
}

# ---------------------------------------------------------------------------
# INFRA-025 helpers for the Python branch of the legacy walker. They do NOT
# carry the `# REMOVE AT v0.2.0` marker because the per-service runner contract
# is permanent; only the surrounding walker scaffolding is slated for removal.
# ---------------------------------------------------------------------------

# Return 0 when the service in <dir> opts out of <tool>.
_cpf_opted_out() {
    [[ -f "$1/pyproject.toml" && "$(<"$1/pyproject.toml")" == *tool.cpf.hooks* ]] || return 1
    grep -Fxq -- "$2" <<<"$(cpf_pyproject_skip_list "$1")"
}

# Resolve the runner for <tool> in <svc_dir>. Sets the global
# `_CPF_RUNNER_CMD` array to the argv prefix that should be invoked. Returns
# 0 if a runner was resolved, 1 if neither `.venv/bin/<tool>` exists nor a
# uv.lock lists the tool. NEVER falls back to bare `<tool>` from $PATH --
# that is the central contract of INFRA-025 (cpf_python_tool).
#
# The uv fallback passes `--frozen` so the hook never re-locks: `uv.lock` is
# read, never written.
resolve_python_runner() {
    local svc_dir="$1" tool="$2"
    _CPF_RUNNER_CMD=()
    if cpf_python_tool "$svc_dir" "$tool"; then
        _CPF_RUNNER_CMD=("${CPF_TOOL_CMD[@]}")
        return 0
    fi
    return 1
}

# INFRA-026: classify pytest exit codes in the Python branch of the legacy
# walker. Cannot reuse run_check because run_check collapses every nonzero
# exit into a FAIL increment, which collides with exit-code-5 SKIP/WARN
# semantics.
#
#   0         -> PASS        (CHECKS_RUN++)
#   1         -> FAIL        (stderr: "FAIL: Pytest (<rel_dir>)", FAILED++)
#   2|3|4|*   -> INTERNAL    (stderr: "INTERNAL: Pytest (<rel_dir>) rc=<N>",
#                            FAILED++; "any other" exit code also funnels
#                            here)
#   5         -> depends on $on_missing_tests:
#                 skip -> stderr "SKIP: no tests (<rel_dir>)", no counters
#                         other than CHECKS_RUN
#                 warn -> stderr "WARN: no tests (<rel_dir>)", WARNINGS++
#
# Usage:
#   run_pytest_classified <rel_dir> <on_missing_tests> <cmd...>
# where <cmd...> is the full argv (resolver prefix + . + --tb=no -q), run in
# <rel_dir>: pytest and the tests find their files from there.
run_pytest_classified() {
    local rel_dir="$1" on_missing_tests="$2"
    shift 2
    _cpf_say "  [check] Pytest ($rel_dir)"
    _cpf_capture_in "$PROJECT_ROOT/$rel_dir" "$@"
    local rc="$_CPF_RC"
    CHECKS_RUN=$((CHECKS_RUN + 1))
    case "$rc" in
        0)
            echo "    PASS"
            ;;
        1)
            if [[ "$CPF_TEST_FAILURES" == "warn" ]]; then
                WARNINGS=$((WARNINGS + 1))
                _cpf_say "    WARN: Pytest ($rel_dir) (test_failures = warn)" >&2
                _cpf_emit_tail
            else
                FAILED=$((FAILED + 1))
                _cpf_say "    FAIL: Pytest ($rel_dir)" >&2
                _cpf_emit_tail
            fi
            ;;
        5)
            case "$on_missing_tests" in
                warn)
                    _cpf_say "    WARN: no tests ($rel_dir)" >&2
                    WARNINGS=$((WARNINGS + 1))
                    ;;
                skip | *)
                    _cpf_say "    SKIP: no tests ($rel_dir)" >&2
                    ;;
            esac
            ;;
        *)
            FAILED=$((FAILED + 1))
            _cpf_say "    INTERNAL: Pytest ($rel_dir) rc=$rc" >&2
            _cpf_emit_tail
            ;;
    esac
}

# ---------------------------------------------------------------------------
# Built-in walk: the tests and type checks of the project at the root and of
# those in its direct subdirectories, each run in its own directory. Linters
# are not run here: run_language_lint does that at every boundary. The
# dispatcher calls it for `orchestrator = "none"` and for the ADR-006
# missing-policy fallback.
# REMOVE AT v0.2.0
# ---------------------------------------------------------------------------

# Return 0 when the walk takes the direct subdirectory <name>: it holds a
# project, and is neither dependencies or test fixtures (cpf_foreign_dir)
# nor ignored by git (build output). When git cannot
# say (no repository, a submodule), it is taken.
_cpf_walks_dir() {
    local manifest to top="$PROJECT_ROOT"
    ! cpf_foreign_dir "$1" || return 1
    if [[ -L "$PROJECT_ROOT/$1" ]]; then
        # A link that is ignored, or that leads out of the repository (nix
        # "result", bazel-out), is not the project's. git says nothing about
        # a file behind a link.
        ! git -C "$PROJECT_ROOT" check-ignore -q -- "$1" 2>/dev/null || return 1
        cpf_project_suffix "$PROJECT_ROOT"
        [[ -z "$CPF_PROJECT_SUB" ]] || top="$CPF_GIT_TOP"
        to="$(cd -P "$PROJECT_ROOT/$1" 2>/dev/null && pwd -P)" || return 1
        [[ "$to/" == "$(cd -P "$top" && pwd -P)"/* ]] || return 1
    fi
    for manifest in package.json pyproject.toml requirements.txt Cargo.toml go.mod; do
        [[ -f "$PROJECT_ROOT/$1/$manifest" ]] || continue
        git -C "$PROJECT_ROOT" check-ignore -q -- "$1/$manifest" 2>/dev/null || return 0
    done
    return 1
}

run_legacy_walk_and_detect() {
    # INFRA-026: resolve on_missing_tests once for the whole walk. The
    # fallback path (no policy loaded) defaults to skip so exit code 5
    # behaves the same as the documented schema default.
    local on_missing_tests="${ON_MISSING_TESTS:-skip}"
    if [[ "$POLICY_LOADED" -eq 1 ]]; then
        local policy_tests
        policy_tests="$(cpf_policy_get verify-quality on_missing_tests)"
        [[ -n "$policy_tests" ]] && on_missing_tests="$policy_tests"
    fi
    case "$on_missing_tests" in
        warn | skip) ;;
        *) on_missing_tests="skip" ;;
    esac

    local dir search_dirs=("$PROJECT_ROOT")

    # Also one level of subdirectories. Projects further down are not run
    # (a root test command often covers them); _cpf_report_unwalked names
    # the ones nothing covers.
    for dir in "$PROJECT_ROOT"/*/; do
        dir="${dir%/}"
        _cpf_walks_dir "${dir##*/}" && search_dirs+=("$dir")
    done

    local found_project=false

    for dir in "${search_dirs[@]}"; do
        [[ ! -d "$dir" ]] && continue
        local rel_dir="${dir#"$PROJECT_ROOT"/}"
        [[ "$rel_dir" == "$dir" ]] && rel_dir="."

        # Node.js
        if [[ -f "$dir/package.json" ]]; then
            found_project=true
            echo ""
            _cpf_say "Node.js project: $rel_dir"

            if ! jq -e -s 'length == 1 and (.[0] | type == "object")' "$dir/package.json" >/dev/null 2>&1; then
                run_check "package.json ($rel_dir)" jq -e -s 'length == 1 and (.[0] | type == "object")' "$dir/package.json"
                echo "    not valid JSON: no script of this package can run" >&2
            fi

            # Project-local installs only, never npx: npx can download a
            # package (an unrelated one, for `tsc`) when none is installed.
            if [[ -f "$dir/tsconfig.json" ]]; then
                if cpf_node_dir_tool "$rel_dir" tsc typescript; then
                    if [[ "${CPF_TOOL_CMD[0]}" != env ]] && ! command -v node >/dev/null 2>&1; then
                        _cpf_runner_missing --fix "install Node.js, or pin node with mise" \
                            "TypeScript ($rel_dir): node not found; types not checked"
                    else
                        run_check --in "$dir" "TypeScript ($rel_dir)" "${CPF_TOOL_CMD[@]}" --noEmit
                    fi
                elif [[ -n "$CPF_TOOL_PIN_ERROR" ]]; then
                    _cpf_pin_broken typescript "$CPF_TOOL_PIN_ERROR" || true
                elif jq -e '(.devDependencies // {}) + (.dependencies // {}) | has("typescript")' \
                    "$dir/package.json" >/dev/null 2>&1; then
                    _cpf_runner_missing --run "$(cpf_node_dir_install_cmd "$rel_dir")" \
                        "TypeScript ($rel_dir): typescript is in package.json but not installed; types not checked"
                elif [[ "$CPF_ON_MISSING_RUNNER" == skip ]]; then
                    _cpf_say "  SKIP: TypeScript ($rel_dir): tsconfig.json but typescript is not installed" >&2
                else
                    WARNINGS=$((WARNINGS + 1))
                    _cpf_say "  WARN: TypeScript ($rel_dir): tsconfig.json but typescript is not installed" >&2
                fi
            fi

            # `npm init` writes a placeholder test script that always fails
            # ("Error: no test specified"); that is no tests, not a failure.
            local npm_test
            npm_test="$(jq -r '.scripts.test // empty' "$dir/package.json" 2>/dev/null || true)"
            if [[ "$npm_test" == *"no test specified"* ]]; then
                _cpf_say "  SKIP: Tests ($rel_dir): package.json has the npm init placeholder test script"
            elif [[ -n "$npm_test" ]] && ! command -v npm >/dev/null 2>&1; then
                _cpf_runner_missing --tests "Tests ($rel_dir): npm not found; npm test did not run"
            elif [[ -n "$npm_test" ]]; then
                run_test_check --in "$dir" "Tests ($rel_dir)" npm test
            fi
        fi

        # Python (INFRA-025: per-service runner resolution; never falls back
        # to bare $PATH binaries). pytest is always attempted; mypy only if
        # its pyproject section is present. Per-service opt-out via
        # [tool.cpf.hooks] skip in the service's pyproject.toml runs BEFORE
        # resolver attempts.
        if [[ -f "$dir/pyproject.toml" || -f "$dir/requirements.txt" ]]; then
            found_project=true
            echo ""
            _cpf_say "Python project: $rel_dir"

            local svc_tools=("pytest")
            if cpf_pyproject_has_section "$dir" "mypy"; then
                svc_tools+=("mypy")
            fi

            local missing=() missing_configured=() resolved_any=0
            local svc_tool
            for svc_tool in "${svc_tools[@]}"; do
                # Per-service opt-out is applied first.
                if _cpf_opted_out "$dir" "$svc_tool"; then
                    echo "  SKIP: opted out ($svc_tool)" >&2
                    continue
                fi

                if ! resolve_python_runner "$dir" "$svc_tool"; then
                    missing+=("$svc_tool")
                    if _cpf_python_uses "$rel_dir" "$svc_tool"; then
                        missing_configured+=("$svc_tool")
                        _cpf_walked_add "$svc_tool" "$rel_dir"
                    fi
                    continue
                fi
                resolved_any=1
                _cpf_walked_add "$svc_tool" "$rel_dir"

                case "$svc_tool" in
                    pytest)
                        # INFRA-026: classifier below maps pytest exit codes
                        # explicitly (0 PASS, 1 FAIL, 2-4 INTERNAL FAIL, 5
                        # SKIP/WARN per on_missing_tests). Preserves the
                        # `--tb=no -q` flags INFRA-025 established.
                        run_pytest_classified "$rel_dir" "$on_missing_tests" \
                            "${_CPF_RUNNER_CMD[@]}" . --tb=no -q
                        ;;
                    mypy)
                        # mypy reads its config from the working directory.
                        run_check --in "$dir" "Mypy ($rel_dir)" "${_CPF_RUNNER_CMD[@]}" .
                        ;;
                esac
            done

            # A tool the project uses but that does not resolve is a check
            # that did not run.
            if [[ "${#missing_configured[@]}" -gt 0 ]]; then
                _cpf_python_missing "$rel_dir" "${missing_configured[@]}"
            elif [[ "${#missing[@]}" -gt 0 && "$resolved_any" -eq 0 ]]; then
                _cpf_say "  no tests or type checks are configured in $rel_dir (no pytest or mypy)"
            fi
        fi

        # Rust
        if [[ -f "$dir/Cargo.toml" ]]; then
            found_project=true
            echo ""
            _cpf_say "Rust project: $rel_dir"

            # Ensure cargo is on PATH (rustup default location)
            # Only when PATH has no cargo: a mise-pinned rust is already
            # first on PATH and must not be shadowed by rustup's copy.
            if [[ -d "$HOME/.cargo/bin" ]] && ! command -v cargo >/dev/null 2>&1; then
                export PATH="$HOME/.cargo/bin:$PATH"
            fi

            if command -v cargo >/dev/null 2>&1; then
                # In the project's directory: from another one, cargo skips
                # its .cargo/config.toml and rustup its rust-toolchain.toml.
                run_check --in "$dir" "Cargo check ($rel_dir)" cargo check
                run_check --in "$dir" "Clippy ($rel_dir)" cargo clippy -- -D warnings
                run_test_check --in "$dir" "Cargo test ($rel_dir)" cargo test
            else
                _cpf_runner_missing --tests "Rust ($rel_dir): cargo not found; cargo check, clippy and cargo test did not run"
            fi
        fi

        # Go
        if [[ -f "$dir/go.mod" ]]; then
            found_project=true
            echo ""
            _cpf_say "Go project: $rel_dir"

            # A module with no packages (one that only pins tools in its
            # go.mod) makes `go test ./...` fail with "matched no packages".
            # Only a successful, empty `go list` means that; when go list
            # itself fails (a broken go.mod, a failed download), that is
            # the finding. -vet=off: go vet is the language lint's.
            if ! command -v go >/dev/null 2>&1; then
                _cpf_runner_missing --tests "Go ($rel_dir): go not found; go test did not run"
                continue
            fi
            _cpf_go_work "$rel_dir"
            _cpf_capture_in "$dir" ${_CPF_GO_ENV[@]+"${_CPF_GO_ENV[@]}"} go list -f '{{.ImportPath}}' ./...
            if [[ "$_CPF_RC" -ne 0 ]]; then
                run_check --in "$dir" "go list ($rel_dir)" ${_CPF_GO_ENV[@]+"${_CPF_GO_ENV[@]}"} go list ./...
            elif ! grep -qvE '^(go: |$)' <<<"$_CPF_OUT"; then
                _cpf_say "  SKIP: no Go packages in $rel_dir (tools-only module)"
            else
                run_test_check --in "$dir" "go test ($rel_dir)" \
                    ${_CPF_GO_ENV[@]+"${_CPF_GO_ENV[@]}"} go test ./... -count=1 -vet=off
            fi
        fi
    done

    _cpf_report_unwalked
    if [[ "$found_project" == "false" ]]; then
        echo "No recognized project type found. Skipping quality checks."
    fi
}
# END run_legacy_walk_and_detect -- REMOVE AT v0.2.0

# What the walk ran (or reported as missing), as tool:directory.
_CPF_WALKED=$'\001'
_cpf_walked_add() {
    _CPF_WALKED+="$1:$2"$'\001'
}
_cpf_walked() {
    [[ "$_CPF_WALKED" == *$'\001'"$1:$2"$'\001'* ]]
}
# The same for a tool that descends: <dir> or a parent of it.
_cpf_walked_above() {
    local dir="$2"
    while ! _cpf_walked "$1" "$dir"; do
        [[ "$dir" == "." ]] && return 1
        if [[ "$dir" == */* ]]; then dir="${dir%/*}"; else dir="."; fi
    done
}

# Name the projects below the walked directories whose tests or type checks
# nothing ran. Left out: dependencies and test fixtures, a manifest with
# nothing to run, and what a walked root covers: npm/pnpm/yarn workspaces
# (the root's test script), Cargo workspace members, and Python tests (pytest
# collects below its directory). Go modules are always separate, also with a
# go.work.
_cpf_report_unwalked() {
    local f base dir seen=$'\001' names="" n=0
    while IFS= read -r -d '' f; do
        base="${f##*/}"
        case "$base" in
            package.json | pyproject.toml | requirements.txt | Cargo.toml | go.mod) ;;
            *) continue ;;
        esac
        [[ "$f" == */* ]] || continue
        dir="${f%/*}"
        ! cpf_foreign_dir "$dir" || continue
        # The walk takes the root's subdirectories, except hidden ones.
        [[ "$dir" == */* || "$dir" == .* ]] || continue
        [[ "$seen" == *$'\001'"$dir"$'\001'* ]] && continue
        _cpf_unwalked_project "$dir" "$base" || continue
        seen+="$dir"$'\001'
        n=$((n + 1))
        if [[ "$n" -le 5 ]]; then
            names+="${names:+, }$dir"
        fi
    done <"$CPF_CANDIDATES_FILE"
    [[ "$n" -gt 0 ]] || return 0
    [[ "$n" -le 5 ]] || names+=" and $((n - 5)) more"
    echo ""
    _cpf_runner_missing --tests \
        --fix "run them from a command of your own: hooks.verify-quality.orchestrator \"task\" or \"custom\"" \
        "$n nested project(s) not checked: $names (the built-in walk covers the root and its direct subdirectories)"
}

# Return 0 when the manifest <base> in <dir> has tests or type checks that
# the walk did not run.
_cpf_unwalked_project() {
    local dir="$1" base="$2" at="$PROJECT_ROOT/$1"
    case "$base" in
        package.json)
            [[ -f "$at/tsconfig.json" ]] || _cpf_has_test_script "$at/package.json" || return 1
            ! _cpf_in_node_workspace "$dir"
            ;;
        pyproject.toml | requirements.txt)
            { ! _cpf_opted_out "$at" pytest && _cpf_python_uses "$dir" pytest; } \
                || { ! _cpf_opted_out "$at" mypy && cpf_pyproject_has_section "$at" mypy; } || return 1
            ! _cpf_walked_above pytest "$dir"
            ;;
        Cargo.toml)
            ! _cpf_in_cargo_workspace "$dir"
            ;;
        go.mod)
            # A module without packages only pins tools.
            _cpf_owned_files
            [[ "$_CPF_GO_IN" == *$'\001'"$dir"$'\001'* ]]
            ;;
    esac
}

# Return 0 when package.json has a test script other than npm init's
# placeholder. A file jq cannot read counts: its tests are not known.
_cpf_has_test_script() {
    local script
    script="$(jq -r '.scripts.test // empty' "$1" 2>/dev/null)" || return 0
    [[ -n "$script" && "$script" != *"no test specified"* ]]
}

# Return 0 when a parent with a test script lists <dir> as a workspace:
# package.json "workspaces" (npm, yarn, bun) or pnpm-workspace.yaml.
_cpf_in_node_workspace() {
    local dir="$1" up="$1" at pattern member
    while [[ "$up" != "." ]]; do
        if [[ "$up" == */* ]]; then up="${up%/*}"; else up="."; fi
        at="$PROJECT_ROOT/$up"
        [[ -f "$at/package.json" ]] || continue
        _cpf_has_test_script "$at/package.json" || continue
        member=1
        while IFS= read -r pattern; do
            if [[ "$pattern" == !* ]]; then
                _cpf_workspace_match "$up" "$dir" "${pattern#!}" && member=1
            elif [[ -n "$pattern" ]]; then
                _cpf_workspace_match "$up" "$dir" "$pattern" && member=0
            fi
        done < <(
            jq -r '.workspaces // empty | if type == "object" then .packages // [] else . end | .[]' \
                "$at/package.json" 2>/dev/null
            if [[ -f "$at/pnpm-workspace.yaml" ]]; then
                awk -v sq="'" '
                    /^packages:/ { on = 1; next }
                    /^[^ \t#-]/ { on = 0 }
                    on && /^[ \t]*-/ {
                        sub(/^[ \t]*-[ \t]*/, ""); sub(/[ \t]+#.*$/, ""); gsub("[\"" sq "]", ""); print
                    }' "$at/pnpm-workspace.yaml"
            fi
        )
        [[ "$member" -eq 0 ]] && return 0
    done
    return 1
}

# _cpf_workspace_match <root> <dir> <glob>: a workspace glob, in which `*`
# stays within one path segment and `**` does not.
_cpf_workspace_match() {
    local rel="$2" glob="${3#./}" re="" c
    [[ "$1" == "." ]] || rel="${2#"$1"/}"
    glob="${glob%/}"
    while [[ -n "$glob" ]]; do
        case "$glob" in
            '**/'*) re+='(.*/)?' && glob="${glob#???}" ;;
            '**'*) re+='.*' && glob="${glob#??}" ;;
            '*'*) re+='[^/]*' && glob="${glob#?}" ;;
            '?'*) re+='[^/]' && glob="${glob#?}" ;;
            *)
                c="${glob:0:1}"
                [[ "$c" == [A-Za-z0-9_/@\ -] ]] || c="\\$c"
                re+="$c"
                glob="${glob#?}"
                ;;
        esac
    done
    [[ "$rel" =~ ^$re$ ]]
}

# Return 0 when `cargo test` in a parent workspace runs the package in <dir>
# too. cargo says which members that is: with a package at the workspace
# root, only that one. Without cargo the walk has already reported the root.
_cpf_in_cargo_workspace() {
    local up="$1" at dir
    while [[ "$up" != "." ]]; do
        if [[ "$up" == */* ]]; then up="${up%/*}"; else up="."; fi
        at="$PROJECT_ROOT/$up"
        [[ -f "$at/Cargo.toml" ]] || continue
        grep -qE '^[[:space:]]*\[workspace' "$at/Cargo.toml" || continue
        command -v cargo >/dev/null 2>&1 || return 0
        dir="$(cd -P "$PROJECT_ROOT/$1" && pwd -P)"
        jq -e --arg f "$dir/Cargo.toml" '
            (.workspace_default_members // .workspace_members) as $run
            | any(.packages[]; .manifest_path == $f and (.id as $id | $run | index($id) != null))' \
            <<<"$(cd "$at" && cargo metadata --no-deps --offline --format-version 1 2>/dev/null)" >/dev/null 2>&1
        return
    done
    return 1
}

# ---------------------------------------------------------------------------
# Task orchestrator: `task lint` and `task test`, both always invoked. A
# failing lint fails the gate; so does a failing test run, unless the policy
# sets test_failures = "warn" (CPF_TEST_FAILURES), as in the built-in walk.
# ---------------------------------------------------------------------------
run_task_orchestrator() {
    # Same as the legacy walk: rustup installs cargo in ~/.cargo/bin, which
    # the Claude Code Stop hook's PATH does not include.
    if [[ -d "$HOME/.cargo/bin" && ":$PATH:" != *":$HOME/.cargo/bin:"* ]] \
        && ! command -v cargo >/dev/null 2>&1; then
        export PATH="$HOME/.cargo/bin:$PATH"
    fi
    if ! command -v task >/dev/null 2>&1; then
        FAILED=$((FAILED + 1))
        _CPF_GATE_LOG+="FAIL: task binary not on PATH; task lint and task test did not run"$'\n'
        echo "  FAIL: task binary not on PATH; task lint and task test did not run" >&2
        echo "    install go-task (https://taskfile.dev/installation, or pin it with mise)," \
            "or set hooks.verify-quality.orchestrator in .cpf/policy.json" >&2
        return 0
    fi

    echo ""
    echo "Task orchestrator (cwd: $PROJECT_ROOT)"

    run_check --in "$PROJECT_ROOT" "task lint" task lint
    run_test_check --in "$PROJECT_ROOT" "task test" task test
}

# ---------------------------------------------------------------------------
# Custom orchestrator. Runs the user-supplied command via `sh -c`. Exit code
# is mapped through the hook's severity field per ADR-005:
#   severity=error   -> nonzero exit increments FAILED (blocks stop)
#   severity=warning -> nonzero exit increments WARNINGS
#   severity=info    -> nonzero exit logged but does not affect counters
# ---------------------------------------------------------------------------
run_custom_orchestrator() {
    local custom_command="$1" severity="$2"

    if [[ -z "$custom_command" ]]; then
        FAILED=$((FAILED + 1))
        echo "ERROR: orchestrator=custom but custom_command is empty" >&2
        return 0
    fi

    echo ""
    echo "Custom orchestrator (cwd: $PROJECT_ROOT, severity: $severity)"
    echo "  [check] $custom_command"

    _cpf_capture_in "$PROJECT_ROOT" sh -c "$custom_command"
    local rc="$_CPF_RC"
    CHECKS_RUN=$((CHECKS_RUN + 1))

    if [[ "$rc" -eq 0 ]]; then
        echo "    PASS"
        return 0
    fi

    case "$severity" in
        error)
            FAILED=$((FAILED + 1))
            echo "    FAIL: custom_command (rc=$rc)" >&2
            _cpf_emit_tail
            ;;
        warning)
            WARNINGS=$((WARNINGS + 1))
            echo "    WARN: custom_command (rc=$rc)" >&2
            _cpf_emit_tail
            ;;
        info)
            echo "    INFO: custom_command (rc=$rc)"
            ;;
        *)
            FAILED=$((FAILED + 1))
            echo "    FAIL: custom_command (rc=$rc, unknown severity \"$severity\")" >&2
            _cpf_emit_tail
            ;;
    esac
}


# ---------------------------------------------------------------------------
# Static linters. File sets come from .cpf/policy.json include/exclude
# (cpf_tool_files). prettier and markdownlint run only when the policy has a
# section for them; shellcheck runs on **/*.sh by default. Severities are in
# _cpf_tool_severity (error blocks, warning warns, info reports). Tools
# resolve to the project's pinned copies (see lib/cpf-tools.sh); an unpinned
# fallback is a warning (never a failure: pins.sh enforces pins in CI when
# the policy says so).
# No copy at all, with files in scope, is a failure (_cpf_tool_missing).
# ---------------------------------------------------------------------------

# A linter with files in scope has no copy to run: the check could not run,
# so the gate fails, at every boundary. Args: what is missing (tool and file
# count), then the ways out, one per line.
_cpf_tool_missing() {
    local line
    FAILED=$((FAILED + 1))
    _CPF_GATE_LOG+="FAIL: $1"$'\n'
    _cpf_say "  FAIL: $1" >&2
    shift
    for line in "$@"; do
        echo "    $line" >&2
    done
}

# The command that adds an exact dev dependency with the project's package
# manager (its lockfile names it), for messages.
_cpf_node_add_cmd() {
    local cmd="npm install --save-dev --save-exact"
    cpf_node_lock
    case "${CPF_NODE_LOCK##*/}" in
        pnpm-lock.yaml) cmd="pnpm add --save-dev --save-exact" ;;
        yarn.lock) cmd="yarn add --dev --exact" ;;
        bun.lock | bun.lockb) cmd="bun add --dev --exact" ;;
    esac
    if [[ "$CPF_NODE_LOCK_DIR" == "." ]]; then
        printf '%s %s\n' "$cmd" "$1"
    else
        printf '(cd %s && %s %s)\n' "$CPF_NODE_LOCK_DIR" "$cmd" "$1"
    fi
}

# _cpf_node_tool_missing <tool> <policy section> <file count>
_cpf_node_tool_missing() {
    _cpf_tool_missing "$1 not installed; $3 file(s) not checked" \
        "install and pin it: $(_cpf_node_add_cmd "$1") (or pin it with mise)" \
        "or turn it off: remove hooks.$2 from .cpf/policy.json. Pins: bash .cpf/runtime/pins.sh report"
}

_cpf_node_cannot_start() { # <tool>
    _cpf_tool_missing "$1 cannot start: $_CPF_START_ERROR; $_CPF_COUNT file(s) not checked" \
        "it is installed, but node does not run here: install Node.js, or pin node with mise"
}

# A tool ran from an unpinned source. Warns at every boundary; pins.sh
# does the version comparison and the enforcement.
_cpf_unpinned() {
    local tool="$1" why="$2"
    WARNINGS=$((WARNINGS + 1))
    _CPF_GATE_LOG+="WARN: $tool is not pinned ($why)"$'\n'
    echo "  WARN: $tool is not pinned ($why); see bash .cpf/runtime/pins.sh report" >&2
}

# A pin is declared but its install is missing or unusable (a fresh
# worktree without node_modules, a shellcheck version with no checksum).
# Fails at every boundary: an unpinned fallback could pass with another
# version, and skipping would pass with the files unchecked. Returns 1 so
# the caller stops.
_cpf_pin_broken() {
    local tool="$1" why="$2"
    if [[ -n "${CPF_MISE_REPORTED:-}" ]] && grep -qxF -- "$tool" <<<"$CPF_MISE_REPORTED"; then
        echo "  not checked: $tool failed in the toolchain gate above" >&2
        return 1
    fi
    FAILED=$((FAILED + 1))
    _CPF_GATE_LOG+="FAIL: $tool $why"$'\n'
    echo "  FAIL: $tool $why; files not checked with an unpinned fallback" >&2
    return 1
}

# After a linter (CPF_TOOL_CMD) failed in <dir>: could it start at all? A
# node_modules/.bin program without node, a script whose Python is gone or a
# shim without a version found nothing; it is a missing tool. Asked with
# --version, because xargs hides the exit status and the messages differ.
# Returns 0 with the message as _CPF_START_ERROR when it cannot start.
_CPF_START_ERROR=""
_cpf_cannot_start() { # <dir>
    local rc="$_CPF_RC" out="$_CPF_OUT" bad=1
    [[ "$rc" -ne 0 ]] || return 1
    _cpf_capture_in "$CPF_LINT_ROOT/$1" _cpf_in_tree_env "${CPF_TOOL_CMD[@]}" --version </dev/null
    if [[ "$_CPF_RC" -eq 126 || "$_CPF_RC" -eq 127 ]] \
        || { [[ "$_CPF_RC" -ne 0 ]] && grep -qi 'no version is set' <<<"$_CPF_OUT"; }; then
        bad=0
        _CPF_START_ERROR="$(awk 'NF { print substr($0, 1, 200); exit }' <<<"$_CPF_OUT")"
    fi
    _CPF_RC="$rc"
    _CPF_OUT="$out"
    return "$bad"
}

# Map a nonzero tool result through a severity. Args: label severity.
_cpf_report_failure() {
    local label="$1" severity="$2"
    case "$severity" in
        warning)
            WARNINGS=$((WARNINGS + 1))
            _cpf_say "  WARN: $label" >&2
            _cpf_emit_tail
            ;;
        info)
            _cpf_say "  INFO: $label"
            ;;
        error | *)
            FAILED=$((FAILED + 1))
            _cpf_say "  FAIL: $label" >&2
            _cpf_emit_tail
            ;;
    esac
}

# The tool's own section of the policy decides, else verify-quality's
# (SEVERITY), else error.
_cpf_tool_severity() {
    local sev=""
    if [[ "$POLICY_LOADED" -eq 1 ]]; then
        sev="$(cpf_policy_get "$1" severity)"
    fi
    printf '%s\n' "${sev:-${SEVERITY:-error}}"
}

# A linter the policy names has no file in scope. Say so: an over-broad
# exclude or a mistyped include would otherwise look like "nothing to check".
# Not for a commit or the changed files, where that is normal.
# Args: title, policy section.
_cpf_no_files() {
    [[ "$FILE_MODE" != "--staged" && "$FILE_MODE" != "--changed" ]] || return 0
    [[ "$POLICY_LOADED" -eq 1 ]] && cpf_policy_has_section "$2" || return 0
    echo ""
    echo "$1 (0 files; check include and exclude of hooks.$2 in .cpf/policy.json if unexpected)"
}

run_shellcheck_pass() {
    local have=1 sc_cmd=()
    cpf_shellcheck_tool || have=0
    local pin_error="$CPF_TOOL_PIN_ERROR" pinned="$CPF_TOOL_PINNED" source="$CPF_TOOL_SOURCE"
    [[ "$have" -eq 1 ]] && sc_cmd=("${CPF_TOOL_CMD[@]}")

    _cpf_load_files shellcheck '**/*.sh'

    # No shell files staged is normal for a commit; say nothing.
    if [[ "$_CPF_COUNT" -eq 0 && "$STAGED_MODE" == "--staged" ]]; then
        return 0
    fi
    echo ""
    if [[ "$_CPF_COUNT" -eq 0 ]]; then
        # Say so instead of skipping silently: an over-broad exclude
        # would otherwise look exactly like "nothing to check".
        echo "Shellcheck (0 files; check the shellcheck excludes in .cpf/policy.json if unexpected)"
        return 0
    fi

    echo "Shellcheck ($_CPF_COUNT file(s))"
    CPF_GATE_FILES="$_CPF_COUNT"
    if [[ -n "$pin_error" ]]; then
        _cpf_pin_broken shellcheck "$pin_error" || return 0
        [[ "$have" -eq 1 ]] || return 0
    elif [[ "$have" -eq 0 ]]; then
        _cpf_tool_missing "shellcheck not installed; $_CPF_COUNT file(s) not checked" \
            "install and pin it: a \"shellcheck <version>\" line in .tool-versions (cpf downloads it), shellcheck-py in uv.lock, or mise" \
            "or turn it off: exclude the files in hooks.shellcheck of .cpf/policy.json. Pins: bash .cpf/runtime/pins.sh report"
        return 0
    elif [[ "$pinned" -ne 1 ]]; then
        _cpf_unpinned shellcheck "using $source"
    fi
    CHECKS_RUN=$((CHECKS_RUN + 1))
    _cpf_prepare_lint_root
    _cpf_capture_linter shellcheck . "$_CPF_LIST" "${sc_cmd[@]}" -x -f gcc
    if [[ "$_CPF_RC" -eq 0 ]]; then
        echo "  PASS"
        return 0
    fi
    CPF_TOOL_CMD=("${sc_cmd[@]}")
    if _cpf_cannot_start .; then
        _cpf_tool_missing "shellcheck cannot start: $_CPF_START_ERROR; $_CPF_COUNT file(s) not checked" \
            "install it again. Pins: bash .cpf/runtime/pins.sh report"
        return 0
    fi
    _cpf_report_failure "shellcheck reported issues" "$(_cpf_tool_severity shellcheck)"
}

_CPF_PRETTIER_RAN=0
run_prettier_pass() {
    _cpf_load_files prettier
    if [[ "$_CPF_COUNT" -eq 0 ]]; then
        _cpf_no_files Prettier prettier
        return 0
    fi
    echo ""
    local have=1
    cpf_node_tool prettier || have=0
    echo "Prettier ($_CPF_COUNT file(s))"
    CPF_GATE_FILES="$_CPF_COUNT"
    if [[ -n "$CPF_TOOL_PIN_ERROR" ]]; then
        _cpf_pin_broken prettier "$CPF_TOOL_PIN_ERROR" || return 0
        [[ "$have" -eq 1 ]] || return 0
    elif [[ "$have" -eq 0 ]]; then
        _cpf_node_tool_missing prettier prettier "$_CPF_COUNT"
        return 0
    elif [[ "$CPF_TOOL_PINNED" -ne 1 ]]; then
        _cpf_unpinned prettier "using $CPF_TOOL_SOURCE"
    fi
    CHECKS_RUN=$((CHECKS_RUN + 1))
    _cpf_prepare_lint_root
    _cpf_capture_linter prettier . "$_CPF_LIST" "${CPF_TOOL_CMD[@]}" --check
    _CPF_PRETTIER_RAN=1
    if [[ "$_CPF_RC" -eq 0 ]]; then
        echo "  PASS"
        return 0
    fi
    if _cpf_cannot_start .; then
        _cpf_node_cannot_start prettier
        return 0
    fi
    _cpf_report_failure "prettier: files not formatted" "$(_cpf_tool_severity prettier)"
}

run_markdownlint_pass() {
    _cpf_load_files markdownlint
    if [[ "$_CPF_COUNT" -eq 0 ]]; then
        _cpf_no_files Markdownlint markdownlint
        return 0
    fi
    echo ""
    local have=1
    cpf_node_tool markdownlint-cli2 || have=0
    echo "Markdownlint ($_CPF_COUNT file(s))"
    CPF_GATE_FILES="$_CPF_COUNT"
    if [[ -n "$CPF_TOOL_PIN_ERROR" ]]; then
        _cpf_pin_broken markdownlint-cli2 "$CPF_TOOL_PIN_ERROR" || return 0
        [[ "$have" -eq 1 ]] || return 0
    elif [[ "$have" -eq 0 ]]; then
        _cpf_node_tool_missing markdownlint-cli2 markdownlint "$_CPF_COUNT"
        return 0
    elif [[ "$CPF_TOOL_PINNED" -ne 1 ]]; then
        _cpf_unpinned markdownlint-cli2 "using $CPF_TOOL_SOURCE"
    fi
    CHECKS_RUN=$((CHECKS_RUN + 1))
    _cpf_prepare_lint_root
    # A leading ':' makes markdownlint-cli2 treat each argument as a literal
    # path rather than a glob. --no-globs: the policy names the files, not a
    # "globs" list in the project's markdownlint config.
    _cpf_capture_files --prefix : . "$_CPF_LIST" "${CPF_TOOL_CMD[@]}" --no-globs
    if [[ "$_CPF_RC" -eq 0 ]]; then
        echo "  PASS"
        return 0
    fi
    if _cpf_cannot_start .; then
        _cpf_node_cannot_start markdownlint-cli2
        return 0
    fi
    _cpf_report_failure "markdownlint reported issues" "$(_cpf_tool_severity markdownlint)"
}

# ---------------------------------------------------------------------------
# Language lint (agent: the files that differ from HEAD, whatever the
# orchestrator; git: the staged files; ci: every tracked file), the same
# code for all. Each tool runs in the directory that owns the files: the
# nearest package.json or ESLint config (eslint), pyproject.toml or
# requirements.txt (ruff, black), or go.mod (go vet). File sets and severities
# can be narrowed in .cpf/policy.json with a section named eslint, ruff,
# black, go, or yaml; without one every file of the language is in scope. A
# tool the project does not use is not required (no ESLint config, no ruff);
# one it uses but that is not installed follows on_missing_runner.
# ---------------------------------------------------------------------------

# _cpf_owner <file> <marker...>: the nearest directory, from the file's up
# to the project root, that holds one of the markers. Sets _CPF_OWNER
# (relative, "." for the root; empty when there is none).
_CPF_OWNER=""
_CPF_OWNER_KEY=""
_cpf_owner() {
    local dir="${1%/*}" marker
    [[ "$dir" == "$1" ]] && dir="."
    shift
    [[ "$dir|$*" == "$_CPF_OWNER_KEY" ]] && return 0
    _CPF_OWNER_KEY="$dir|$*"
    while :; do
        for marker in "$@"; do
            if [[ -f "${CPF_LINT_ROOT:-$PROJECT_ROOT}/$dir/$marker" ]]; then
                _CPF_OWNER="$dir"
                return 0
            fi
        done
        if [[ "$dir" == "." ]]; then
            _CPF_OWNER=""
            return 0
        elif [[ "$dir" == */* ]]; then
            dir="${dir%/*}"
        else
            dir="."
        fi
    done
}

_CPF_ESLINTRC_WARNED=0

# _cpf_group_files <list> <marker...>: split the list by owner. Sets
# _CPF_GROUPS (the owners); the files of _CPF_GROUPS[i] are in the
# NUL-separated file $_CPF_TMP/group.<i>.
_CPF_GROUPS=()
_cpf_group_files() {
    local list="$1" f n=0 at=0 last="" sep=$'\001' seen=$'\001'
    shift
    _CPF_GROUPS=()
    while IFS= read -r -d '' f; do
        _cpf_owner "$f" "$@"
        if [[ "$n" -eq 0 || "$_CPF_OWNER" != "$last" ]]; then
            last="$_CPF_OWNER"
            if [[ "$seen" == *"$sep$last$sep"* ]]; then
                # Back in a group: with sorted files mostly one of the last.
                for ((at = n - 1; at > 0; at--)); do
                    [[ "${_CPF_GROUPS[at]}" != "$last" ]] || break
                done
            else
                at="$n"
                seen+="$last$sep"
                _CPF_GROUPS+=("$last")
                : >"$_CPF_TMP/group.$at"
                n=$((n + 1))
            fi
        fi
        printf '%s\0' "$f" >>"$_CPF_TMP/group.$at"
    done <"$list"
    return 0
}

# _cpf_eslint_config <dir>: find the ESLint config that applies in <dir>,
# there or in a parent up to the project root. Sets _CPF_ESLINT_DIR and
# _CPF_ESLINT_FLAT. Returns 1 when there is none: an eslint that is only
# installed as a dependency of something else is not used by the project.
_cpf_eslint_config() {
    local dir="$1" at f
    while :; do
        at="${CPF_LINT_ROOT:-$PROJECT_ROOT}/$dir"
        _CPF_ESLINT_DIR="$dir"
        for f in "$at"/eslint.config.{js,mjs,cjs,ts,mts,cts}; do
            _CPF_ESLINT_FLAT=1
            [[ -f "$f" ]] && return 0
        done
        _CPF_ESLINT_FLAT=0
        for f in "$at"/.eslintrc{,.js,.cjs,.yaml,.yml,.json}; do
            [[ -f "$f" ]] && return 0
        done
        if [[ -f "$at/package.json" ]] && grep -q '"eslintConfig"' "$at/package.json"; then
            return 0
        fi
        [[ "$dir" == "." ]] && return 1
        if [[ "$dir" == */* ]]; then dir="${dir%/*}"; else dir="."; fi
    done
}

# Verdict of one language linter run. Args: label, policy section; for a
# linter in CPF_TOOL_CMD also its directory and how to make it start.
_cpf_lint_result() {
    CHECKS_RUN=$((CHECKS_RUN + 1))
    if [[ "$_CPF_RC" -eq 0 ]]; then
        _cpf_say "  PASS: $1"
    elif [[ -n "${3:-}" ]] && _cpf_cannot_start "$3"; then
        _cpf_runner_missing --fix "$4" "$1: the linter cannot start: $_CPF_START_ERROR; files not checked"
    else
        _cpf_report_failure "$1" "$(_cpf_tool_severity "$2")"
    fi
}

_cpf_lint_eslint() {
    local i d rest="$_CPF_TMP/eslint.rest"
    _cpf_load_files eslint '**/*.js' '**/*.jsx' '**/*.ts' '**/*.tsx' \
        '**/*.mjs' '**/*.cjs' '**/*.mts' '**/*.cts'
    if [[ "$_CPF_COUNT" -eq 0 ]]; then
        _cpf_no_files ESLint eslint
        return 0
    fi
    _cpf_prepare_lint_root
    # From the package's directory, or that of a config below it: ESLint 9
    # looks for its config from the working directory up, not from the file.
    _cpf_group_files "$_CPF_LIST" package.json eslint.config.{js,mjs,cjs,ts,mts,cts}
    : >"$rest"
    for ((i = 0; i < ${#_CPF_GROUPS[@]}; i++)); do
        d="${_CPF_GROUPS[i]:-.}"
        if _cpf_eslint_config "$d"; then
            _cpf_eslint_group "$d" "$_CPF_TMP/group.$i"
        else
            cat "$_CPF_TMP/group.$i" >>"$rest"
        fi
    done
    [[ -s "$rest" ]] || return 0
    # No config at the package or above: an .eslintrc further down. (With one
    # above, the package's directory is right: eslint combines them.)
    _cpf_group_files "$rest" .eslintrc{,.js,.cjs,.yaml,.yml,.json}
    for ((i = 0; i < ${#_CPF_GROUPS[@]}; i++)); do
        d="${_CPF_GROUPS[i]}"
        if [[ -n "$d" ]] && _cpf_eslint_config "$d"; then
            _cpf_eslint_group "$d" "$_CPF_TMP/group.$i"
        fi
    done
}

# _cpf_eslint_group <dir> <list>: after _cpf_eslint_config <dir>.
_cpf_eslint_group() {
    local d="$1" list="$2" f
    if [[ "$_CPF_ESLINT_FLAT" -eq 0 ]]; then
        # An .eslintrc config describes .js files unless it says more;
        # these four are parsed as scripts and fail on `import`.
        while IFS= read -r -d '' f; do
            case "$f" in *.mjs | *.cjs | *.mts | *.cts) continue ;; esac
            printf '%s\0' "$f"
        done <"$list" >"$list.legacy"
        list="$list.legacy"
    fi
    _cpf_count_files "$list"
    [[ "$_CPF_COUNT" -gt 0 ]] || return 0
    if ! cpf_node_dir_tool "$d" eslint; then
        if [[ -n "$CPF_TOOL_PIN_ERROR" ]]; then
            _cpf_pin_broken eslint "$CPF_TOOL_PIN_ERROR" || true
        else
            _cpf_runner_missing --run "$(cpf_node_dir_install_cmd "$d")" \
                "ESLint ($d): configured but not installed; $_CPF_COUNT file(s) not checked"
        fi
        return 0
    fi
    if [[ "$_CPF_ESLINT_FLAT" -eq 0 && "$_CPF_ESLINTRC_WARNED" -eq 0 ]] && _cpf_outside_config eslint; then
        # No option of ESLint 8 stops its search for more .eslintrc files.
        _CPF_ESLINTRC_WARNED=1
        WARNINGS=$((WARNINGS + 1))
        _CPF_GATE_LOG+="WARN: ESLint also reads $_CPF_OUTSIDE"$'\n'
        _cpf_say "  WARN: ESLint also reads $_CPF_OUTSIDE, outside the repository, which CI does not have; set \"root\": true in the project's .eslintrc" >&2
    fi
    _cpf_capture_files "$d" "$list" "${CPF_TOOL_CMD[@]}" --quiet
    _cpf_lint_result "ESLint ($d)" eslint "$d" "install Node.js, or pin node with mise"
}

# What a pyproject.toml or requirements file says about tools: without
# comments, the [tool.cpf.hooks] table (an opt-out is not a use), and the
# project's name and description.
_cpf_python_config() {
    awk -v sq="'" -v txt="$([[ "$1" == *.txt ]] && echo 1)" '
        function uncomment(s,   i, c, q) {
            for (i = 1; i <= length(s); i++) {
                c = substr(s, i, 1)
                if (q != "") { if (c == q) q = "" }
                else if (c == "\"" || c == sq) q = c
                else if (c == "#") return substr(s, 1, i - 1)
            }
            return s
        }
        # In a requirement, "#egg=" is part of a URL.
        txt { sub(/(^|[ \t])#.*$/, ""); print; next }
        { $0 = uncomment($0) }
        /^[ \t]*\[.*\][ \t\r]*$/ { skip = ($0 ~ /^[ \t]*\[tool\.cpf\.hooks\]/) }
        skip || /^[ \t]*(name|description)[ \t]*=/ { next }
        { print }
    ' "$1"
}

# The projects that own a Python test file (_CPF_TESTS_IN) and the modules
# that own a Go file (_CPF_GO_IN), as "\001<dir>\001...". One pass over the
# files for the run, not one per project.
_CPF_OWNED_OF=""
_CPF_TESTS_IN=$'\001'
_CPF_GO_IN=$'\001'
_cpf_owned_files() {
    local f key="$CPF_CANDIDATES_FILE|${CPF_LINT_ROOT:-$PROJECT_ROOT}"
    [[ "$_CPF_OWNED_OF" != "$key" ]] || return 0
    _CPF_OWNED_OF="$key"
    _CPF_TESTS_IN=$'\001'
    _CPF_GO_IN=$'\001'
    while IFS= read -r -d '' f; do
        case "/$f" in
            *.go)
                _cpf_owner "$f" go.mod
                [[ "$_CPF_GO_IN" == *$'\001'"$_CPF_OWNER"$'\001'* ]] || _CPF_GO_IN+="$_CPF_OWNER"$'\001'
                ;;
            */__init__.py) ;;
            */test_*.py | *_test.py | */tests/*.py)
                _cpf_owner "$f" pyproject.toml requirements.txt
                [[ "$_CPF_TESTS_IN" == *$'\001'"$_CPF_OWNER"$'\001'* ]] || _CPF_TESTS_IN+="$_CPF_OWNER"$'\001'
                ;;
        esac
    done <"$CPF_CANDIDATES_FILE"
}

# _cpf_python_uses <dir> <tool>: does the project use the tool? Its config,
# its name in the project's dependencies or lock, or (pytest) test files.
_cpf_python_uses() {
    local dir="$1" tool="$2" at="${CPF_LINT_ROOT:-$PROJECT_ROOT}/$1" f
    for f in "$at/pyproject.toml" "$at"/requirements*.txt; do
        [[ -f "$f" && "$(<"$f")" == *"$tool"* ]] || continue
        # A dependency or a [tool.<name>] table, not a longer name.
        grep -qE "(^|[^A-Za-z0-9_.-]|tool\\.)$tool([^A-Za-z0-9_-]|\$)" <<<"$(_cpf_python_config "$f")" && return 0
    done
    _cpf_python_locked "$dir" "$tool" && return 0
    case "$tool" in
        ruff)
            [[ -f "$at/ruff.toml" || -f "$at/.ruff.toml" ]] && return 0
            ;;
        pytest)
            [[ -f "$at/pytest.ini" ]] && return 0
            _cpf_owned_files
            [[ "$_CPF_TESTS_IN" != *$'\001'"$dir"$'\001'* ]] || return 0
            ;;
    esac
    return 1
}

# Return 0 when the uv.lock of the project in <dir> lists <tool>.
_cpf_python_locked() {
    local lock_dir
    lock_dir="$(cpf_uv_lock_dir "$PROJECT_ROOT/$1")"
    [[ -n "$lock_dir" && -n "$(cpf_uv_lock_version "$2" "$lock_dir/uv.lock")" ]]
}

# Why a tool the project in <dir> uses was not found, for messages, as
# _CPF_WHY, and the command that installs it, as _CPF_RUN: uv's own, not
# "pins.sh ensure", which does nothing for a toolchain that is current and for
# the projects it leaves out.
_CPF_WHY=""
_CPF_RUN=""
_cpf_python_why() {
    local dir="$1" tool="$2" at lock="" env="" uv="" name="" kind key pkg
    lock="$(cpf_uv_lock_dir "$PROJECT_ROOT/$dir")"
    at="${lock:-$PROJECT_ROOT/$dir}"
    at="${at%/.}"
    name="${at#"$PROJECT_ROOT"}"
    name="${name#/}"
    env="${name:+$name/}.venv"
    command -v uv >/dev/null 2>&1 || uv="uv is not installed (https://docs.astral.sh/uv/)"
    if [[ -z "$lock" ]]; then
        if [[ -x "$at/.venv/bin/python" ]]; then
            _CPF_WHY="it is not installed in $env, and there is no uv.lock"
        else
            _CPF_WHY="there is no $env and no uv.lock"
        fi
        _CPF_RUN="uv add --dev $tool"
        if [[ ! -f "$at/pyproject.toml" ]]; then
            _CPF_RUN="python3 -m venv .venv && .venv/bin/pip install $tool"
            ! grep -qsE "^[[:space:]]*$tool([^A-Za-z0-9_-]|\$)" "$at/requirements.txt" \
                || _CPF_RUN="python3 -m venv .venv && .venv/bin/pip install -r requirements.txt"
            uv=""
        fi
    elif ! _cpf_python_locked "$dir" "$tool"; then
        _CPF_WHY="${name:+$name/}uv.lock does not list it"
        _CPF_RUN="uv add --dev $tool"
    else
        IFS=$'\x1f' read -r kind key pkg <<<"$(_cpf_uv_holder "$tool" "$lock/uv.lock")" || true
        _CPF_RUN="uv sync --frozen --inexact${pkg:+ --package $pkg}"
        cpf_uv_python "$lock"
        [[ -z "$CPF_UV_PYTHON" ]] || _CPF_RUN+=" --python $(printf '%q' "$CPF_UV_PYTHON")"
        [[ "$kind" != extra && "$kind" != group ]] || _CPF_RUN+=" --$kind $key"
        if [[ ! -e "$at/.venv" ]]; then
            _CPF_WHY="there is no $env (${name:+$name/}uv.lock lists it)"
        elif [[ "$kind" == extra || "$kind" == group ]]; then
            _CPF_WHY="${name:+$name/}uv.lock has it in the $kind \"$key\"${pkg:+ of $pkg}, which is not installed in $env"
        else
            _CPF_WHY="${name:+$name/}uv.lock lists it${pkg:+ for $pkg}, but it is not installed in $env"
        fi
    fi
    [[ -z "$uv" ]] || _CPF_WHY+="; $uv"
    if [[ -n "$name" ]]; then
        _CPF_RUN="(cd $(printf '%q' "$name") && $_CPF_RUN)"
    fi
}

# Where a uv.lock asks for <package>: "dep|extra|group US <its name> US
# <workspace member>", the member empty for the project itself. That project
# first; empty when only another package needs it.
_cpf_uv_holder() { # <package> <uv.lock>
    awk -v want="$1" '
        function look(s) {
            while (match(s, /\{ *name *= *"[^"]*"/)) {
                n = substr(s, RSTART, RLENGTH); s = substr(s, RSTART + RLENGTH)
                sub(/^[^"]*"/, "", n); sub(/"$/, "", n)
                if (n != want || kind == "") continue
                hit = kind "\037" (kind == "dep" ? "" : key) "\037"
                if (own == 1) { print hit; found = 1; exit }
                if (own == 2 && other == "") other = hit pkg
            }
        }
        { sub(/\r$/, "") }
        /^\[\[package\]\]/ { own = 0; pkg = ""; kind = ""; next }
        /^\[/ {
            kind = ""
            if ($0 == "[package.optional-dependencies]") kind = "extra"
            else if ($0 == "[package.dev-dependencies]") kind = "group"
            else if ($0 == "[manifest.dependency-groups]") { kind = "group"; own = 1 }
            next
        }
        pkg == "" && /^name *= *"/ { pkg = $0; sub(/^[^"]*"/, "", pkg); sub(/".*$/, "", pkg); next }
        /^source *= *\{ *(virtual|editable) *= *"/ { own = ($0 ~ /"\."/) ? 1 : 2; next }
        /^dependencies *= *\[/ { kind = "dep"; look($0); if ($0 ~ /\] *$/) kind = ""; next }
        kind == "dep" && /^\]/ { kind = ""; next }
        kind != "" && /^[^ \t{].*= *\[/ { key = $1; gsub(/"/, "", key) }
        kind != "" { look($0) }
        END { if (!found && other != "") print other }' "$2"
}

# Python tools a service uses that do not resolve. Args: dir, tools.
_cpf_python_missing() {
    local dir="$1" tool message
    shift
    for tool in "$@"; do
        _cpf_python_why "$dir" "$tool"
        message="no resolver for $dir: $tool not found: $_CPF_WHY; not run"
        if [[ "$tool" == "pytest" ]]; then
            _cpf_runner_missing --tests --run "$_CPF_RUN" "$message"
        else
            _cpf_runner_missing --run "$_CPF_RUN" "$message"
        fi
    done
}

# _cpf_python_linter <dir> <tool>: find the linter for the files of the
# project in <dir>: its own, else that of the nearest parent project that has
# one (one ruff at the root for several services, each with its own settings).
# A project with a uv.lock of its own says there what it uses. Returns 0 with
# CPF_TOOL_CMD, 1 when a project on the way uses the tool but none has a copy
# (or the pin is broken, CPF_TOOL_PIN_ERROR), 2 on an opt-out, 3 when nobody
# uses it.
_cpf_python_linter() {
    local d="$1" tool="$2" at none=3
    while :; do
        at="$CPF_LINT_ROOT/$d"
        if [[ "$d" == "." || -f "$at/pyproject.toml" || -f "$at/requirements.txt" ]]; then
            # An opt-out above does not speak for a service that uses it.
            ! _cpf_opted_out "$at" "$tool" || return "$((none == 1 ? 1 : 2))"
            if [[ "$d" == "." ]]; then
                cpf_python_tool "$PROJECT_ROOT" "$tool" && return 0
            else
                cpf_python_tool "$PROJECT_ROOT/$d" "$tool" && return 0
            fi
            [[ -z "${CPF_TOOL_PIN_ERROR:-}" ]] || return 1
            [[ "$none" -eq 1 ]] || ! _cpf_python_uses "$d" "$tool" || none=1
        fi
        [[ "$d" != "." && ! -f "$at/uv.lock" ]] || return "$none"
        if [[ "$d" == */* ]]; then d="${d%/*}"; else d="."; fi
    done
}

# _cpf_lint_python_tool <dir> <list> <label> <tool> <args...>. The linter is
# looked up once for ruff check and ruff format.
_CPF_LINTER_KEY=""
_CPF_LINTER_RC=0
_cpf_lint_python_tool() {
    local d="$1" list="$2" label="$3" tool="$4"
    shift 4
    if [[ "$tool|$d" != "$_CPF_LINTER_KEY" ]]; then
        _CPF_LINTER_KEY="$tool|$d"
        _CPF_LINTER_RC=0
        _cpf_python_linter "$d" "$tool" || _CPF_LINTER_RC=$?
    fi
    case "$_CPF_LINTER_RC" in
        0)
            _cpf_capture_linter "$tool" "$d" "$list" "${CPF_TOOL_CMD[@]}" "$@"
            if [[ "$tool" == "black" && "$_CPF_RC" -ne 0 ]]; then
                _cpf_black_walk "$d" "$list" "${CPF_TOOL_CMD[@]}" "$@"
            fi
            _cpf_lint_result "$label" "$tool" "$d" "make its environment again (uv sync --frozen)"
            ;;
        1)
            if [[ -n "${CPF_TOOL_PIN_ERROR:-}" ]]; then
                _cpf_pin_broken "$tool" "$CPF_TOOL_PIN_ERROR" || true
            else
                _cpf_count_files "$list"
                _cpf_python_why "$d" "$tool"
                _cpf_runner_missing --run "$_CPF_RUN" "$label: $tool not found: $_CPF_WHY; $_CPF_COUNT file(s) not checked"
            fi
            ;;
        2) _cpf_say "  SKIP: opted out ($tool, $d)" >&2 ;;
    esac
    return 0
}

# black checks a file named on its command line also when the project's own
# exclude or extend-exclude leaves it out. So when named files fail, ask again
# the way `black .` decides: let it walk the directory, with --include, a
# regex on "/<path below black's root>", naming the files. That root is the
# directory itself or any parent, so the path may start with any tail of the
# directory's path. --include replaces the project's own include setting, so
# that one is asked for and joined to it. Args: dir, list, command.
_cpf_black_walk() {
    local d="$1" list="$2" tail alts="" regex out="" rc=0 regexes="$_CPF_TMP/black.regex"
    local nl=$'\n' mark=$'\001' own="" bar=()
    shift 2
    own="$(_cpf_black_include "$d" "$@")" || own=""
    if _cpf_outside_config black && ! _cpf_inside_config black "$CPF_LINT_ROOT/$d"; then
        tail="$CPF_LINT_ROOT/$d"
        _cpf_neutral_args black "${tail%/.}" "$CPF_LINT_ROOT"
        bar=("${CPF_NEUTRAL[@]}")
    fi
    tail="$(cd "$PROJECT_ROOT" && git rev-parse --show-prefix 2>/dev/null)" || tail=""
    [[ "$d" == "." ]] || tail="$tail$d/"
    while [[ -n "$tail" ]]; do
        alts+="${alts:+|}$(_cpf_regex_escape <<<"$tail")"
        tail="${tail#*/}"
    done
    [[ -z "$alts" ]] || alts="($alts)?"
    # One regex per line, each short enough for a command line argument. A
    # newline in a file name is matched by "[^/]".
    while IFS= read -r -d '' regex; do
        [[ "$d" == "." ]] || regex="${regex#"$d"/}"
        printf '%s\n' "${regex//$nl/$mark}"
    done <"$list" | _cpf_regex_escape | LC_ALL=C awk '
        { gsub("\001", "[^/]") }
        length(all) + length($0) > 60000 { print all; all = "" }
        { all = all (all == "" ? "" : "|") $0 }
        END { print all }' >"$regexes"
    while IFS= read -r regex; do
        regex="^/$alts($regex)\$"
        # Both must match. A regex with newlines is a verbose one for black,
        # in which a comment ends with its line.
        [[ -z "$own" ]] || regex="^(?=${regex#^})[\\s\\S]*?(?:$own$nl)"
        [[ -z "$own" || "$own" == *$'\n'* ]] || regex="${regex%"$nl)"})"
        _cpf_capture_in "$CPF_LINT_ROOT/$d" _cpf_in_tree_env "$@" ${bar[@]+"${bar[@]}"} --include "$regex" .
        [[ "$_CPF_RC" -eq 0 ]] || rc="$_CPF_RC"
        out+="$_CPF_OUT"$'\n'
    done <"$regexes"
    _CPF_RC="$rc"
    _CPF_OUT="$out"
}
# The include setting of black's configuration for <dir>, read by black's own
# code under the interpreter of the black that runs; empty when there is none.
_cpf_black_include() { # <dir> <command...>
    local d="$1" py=() first=""
    shift
    if [[ "${1##*/}" == uv ]]; then
        # uv run --frozen --project <dir> black ...
        py=("$1" "$2" "$3" "$4" "$5" python)
    else
        IFS= read -r first <"$1" || true
        [[ "$first" == '#!/'* && "$first" != *' '* && "$first" == *python* ]] || first=""
        if [[ -n "$first" ]]; then
            py=("${first#\#!}")
        elif [[ -x "${1%/*}/python" ]]; then
            py=("${1%/*}/python")
        else
            return 0
        fi
    fi
    (cd "$CPF_LINT_ROOT/$d" && _cpf_in_tree_env "${py[@]}" -c '
from black.files import find_pyproject_toml, parse_pyproject_toml
path = find_pyproject_toml((".",))
value = parse_pyproject_toml(path).get("include") if path else None
print(value if isinstance(value, str) else "", end="")
') 2>/dev/null </dev/null
}
_cpf_regex_escape() {
    LC_ALL=C sed 's/[][\.^$*+?(){}|#& ~-]/\\&/g'
}

# Return 0 when black, not ruff, formats the project in <dir>: of the projects
# from there up, the nearest that configures one of them decides.
_cpf_uses_black() {
    local d="$1" at
    while :; do
        at="$CPF_LINT_ROOT/$d"
        cpf_pyproject_has_section "$at" black && return 0
        cpf_pyproject_has_section "$at" ruff && return 1
        [[ "$d" != "." && ! -f "$at/ruff.toml" && ! -f "$at/.ruff.toml" && ! -f "$at/uv.lock" ]] || return 1
        if [[ "$d" == */* ]]; then d="${d%/*}"; else d="."; fi
    done
}

# _cpf_group_python_files <policy section>: the Python files in scope, without
# those protoc generates, by project. Sets _CPF_GROUPS and _CPF_COUNT.
_cpf_group_python_files() {
    local f
    _cpf_load_files "$1" '**/*.py' '**/*.pyi'
    while IFS= read -r -d '' f; do
        case "$f" in *_pb2.py | *_pb2_grpc.py | *_pb2.pyi) continue ;; esac
        printf '%s\0' "$f"
    done <"$_CPF_LIST" >"$_CPF_TMP/python"
    _cpf_count_files "$_CPF_TMP/python"
    _CPF_GROUPS=()
    [[ "$_CPF_COUNT" -gt 0 ]] || return 0
    _cpf_prepare_lint_root
    _cpf_group_files "$_CPF_TMP/python" pyproject.toml requirements.txt
}

# Ruff takes each file's settings from the config nearest to the file, not from
# the working directory. So many projects that use the same copy (services
# below one environment) are checked in one run instead of two each. Adds the
# groups it has done to _CPF_BATCHED.
_CPF_BATCHED=" "
_cpf_batch_ruff() {
    local i d first="" n=0 lint="$_CPF_TMP/batch.lint" cmd=()
    _CPF_BATCHED=" "
    [[ "${#_CPF_GROUPS[@]}" -gt 8 ]] || return 0
    : >"$lint"
    for ((i = 0; i < ${#_CPF_GROUPS[@]}; i++)); do
        d="${_CPF_GROUPS[i]:-.}"
        _cpf_python_linter "$d" ruff || continue
        if [[ -z "$first" ]]; then
            first="${CPF_TOOL_CMD[*]}"
            cmd=("${CPF_TOOL_CMD[@]}")
        fi
        [[ "${CPF_TOOL_CMD[*]}" == "$first" ]] || continue
        # One that black formats keeps its own lines.
        ! _cpf_uses_black "$d" || continue
        cat "$_CPF_TMP/group.$i" >>"$lint"
        n=$((n + 1))
        _CPF_BATCHED+="$i "
    done
    _CPF_LINTER_KEY=""
    [[ "$n" -gt 0 ]] || return 0
    _cpf_capture_linter ruff . "$lint" "${cmd[@]}" check --force-exclude
    _cpf_lint_result "Ruff lint ($n projects)" ruff
    _cpf_capture_linter ruff . "$lint" "${cmd[@]}" format --check --force-exclude
    _cpf_lint_result "Ruff format ($n projects)" ruff
}

_cpf_lint_python() {
    local i d black_set=0
    # black checks ruff's files unless its own section names files.
    if [[ "$POLICY_LOADED" -eq 1 ]] && cpf_policy_has_section black \
        && [[ -n "$(cpf_policy_list black include)$(cpf_policy_list black exclude)" ]]; then
        black_set=1
    fi
    _cpf_group_python_files ruff
    [[ "$_CPF_COUNT" -gt 0 ]] || _cpf_no_files Ruff ruff
    _cpf_batch_ruff
    for ((i = 0; i < ${#_CPF_GROUPS[@]}; i++)); do
        [[ "$_CPF_BATCHED" != *" $i "* ]] || continue
        d="${_CPF_GROUPS[i]:-.}"
        # --force-exclude: the project's own excludes also hold for files
        # named on the command line, as they do for a directory.
        _cpf_lint_python_tool "$d" "$_CPF_TMP/group.$i" "Ruff lint ($d)" ruff check --force-exclude
        if ! _cpf_uses_black "$d"; then
            _cpf_lint_python_tool "$d" "$_CPF_TMP/group.$i" "Ruff format ($d)" ruff format --check --force-exclude
        elif [[ "$black_set" -eq 0 ]]; then
            _cpf_lint_python_tool "$d" "$_CPF_TMP/group.$i" "Black ($d)" black --check
        fi
    done
    [[ "$black_set" -eq 1 ]] || return 0
    _cpf_group_python_files black
    [[ "$_CPF_COUNT" -gt 0 ]] || _cpf_no_files Black black
    for ((i = 0; i < ${#_CPF_GROUPS[@]}; i++)); do
        d="${_CPF_GROUPS[i]:-.}"
        ! _cpf_uses_black "$d" || _cpf_lint_python_tool "$d" "$_CPF_TMP/group.$i" "Black ($d)" black --check
    done
}

# The Go files in scope, without what the go command itself ignores (vendor,
# testdata, names starting with _ or .): $_CPF_TMP/go. Sets _CPF_COUNT.
_cpf_load_go_files() {
    local f
    _cpf_load_files go '**/*.go'
    while IFS= read -r -d '' f; do
        case "/$f" in */vendor/* | */testdata/* | */_* | */.*) continue ;; esac
        printf '%s\0' "$f"
    done <"$_CPF_LIST" >"$_CPF_TMP/go"
    _cpf_count_files "$_CPF_TMP/go"
}

_cpf_lint_gofmt() {
    _cpf_load_go_files
    if [[ "$_CPF_COUNT" -eq 0 ]]; then
        _cpf_no_files Go go
        return 0
    fi
    if ! command -v gofmt >/dev/null 2>&1; then
        _cpf_runner_missing "gofmt not found; $_CPF_COUNT file(s) not checked"
        return 0
    fi
    _cpf_prepare_lint_root
    # -l prints the unformatted files and exits 0.
    _cpf_capture_files . "$_CPF_TMP/go" gofmt -l
    if [[ "$_CPF_RC" -eq 0 && -n "$_CPF_OUT" ]]; then
        _CPF_RC=1
    fi
    _cpf_lint_result "gofmt (fix with gofmt -w)" go
}

# Return 0 when the project uses golangci-lint for the module in <dir>: a
# config there or in a parent, or a pin in the mise config. One that only
# happens to be on PATH would give this machine another verdict than CI.
_cpf_uses_golangci() {
    local dir="$1" f
    while :; do
        for f in "${CPF_LINT_ROOT:-$PROJECT_ROOT}/$dir"/.golangci.{yml,yaml,toml,json}; do
            [[ -f "$f" ]] && return 0
        done
        [[ "$dir" == "." ]] && break
        if [[ "$dir" == */* ]]; then dir="${dir%/*}"; else dir="."; fi
    done
    cpf_mise_active && cpf_mise_declares golangci-lint
}

# _cpf_go_work <dir>: how go must run for the module in <dir>. Sets
# _CPF_GO_ENV to "env GOWORK=off" when no go.work of the repository applies: a
# file above the repository or one git ignores is not in CI, and in a module
# that its go.work does not list go finds no packages at all.
_CPF_GO_ENV=()
_cpf_go_work() {
    local dir root="${CPF_LINT_ROOT:-$PROJECT_ROOT}" work out
    _CPF_GO_ENV=(env GOWORK=off)
    command -v go >/dev/null 2>&1 || return 0
    # For _cpf_inside_config; the walk runs before the tree is prepared.
    local CPF_LINT_ROOT="$root"
    _cpf_inside_config go "$root/$1" || return 0
    work="$_CPF_CONFIG"
    # The same file in the checkout: ignored files are links in the copy.
    _cpf_repo_top
    [[ "$root" == "$PROJECT_ROOT" ]] || work="$_CPF_REPO_TOP${work#"$_CPF_TMP/index"}"
    ! git -C "${work%/*}" check-ignore -q -- "${work##*/}" 2>/dev/null || return 0
    dir="$(cd -P "$root/$1" && pwd -P)"
    if out="$(cd "$dir" && go list -m -f '{{.Dir}}' 2>/dev/null)"; then
        [[ $'\n'"$out"$'\n' == *$'\n'"$dir"$'\n'* ]] || return 0
    fi
    # In the workspace; or go.work is broken, which go vet then reports.
    _CPF_GO_ENV=()
}

# go vet, or golangci-lint where the project uses it, on the packages of
# the files in scope, per module.
_cpf_lint_go() {
    local i d f dir last pkgs="$_CPF_TMP/go.pkgs" at physical trim=() golangci conf unknown
    _cpf_lint_gofmt
    [[ "$_CPF_COUNT" -gt 0 ]] || return 0
    _cpf_prepare_lint_root
    # The staged tree has another path on every run; without its path in the
    # cache key, unchanged packages come from the build cache.
    [[ "$CPF_LINT_ROOT" == "$PROJECT_ROOT" ]] || trim=(-trimpath)
    _cpf_group_files "$_CPF_TMP/go" go.mod
    for ((i = 0; i < ${#_CPF_GROUPS[@]}; i++)); do
        d="${_CPF_GROUPS[i]}"
        # Files outside any module: nothing go vet can load.
        [[ -n "$d" ]] || continue
        _cpf_count_files "$_CPF_TMP/group.$i"
        golangci=0
        if _cpf_uses_golangci "$d"; then
            if command -v golangci-lint >/dev/null 2>&1; then
                golangci=1
            else
                _cpf_runner_missing "golangci-lint ($d): configured but not installed; $_CPF_COUNT file(s) not checked"
            fi
        fi
        if ! command -v go >/dev/null 2>&1; then
            _cpf_runner_missing "go vet ($d): go not found; $_CPF_COUNT file(s) not checked"
            continue
        fi
        # The package directories, relative to the module.
        last=""
        while IFS= read -r -d '' f; do
            [[ "$d" == "." ]] || f="${f#"$d"/}"
            if [[ "$f" == */* ]]; then dir="./${f%/*}"; else dir="."; fi
            [[ "$dir" == "$last" ]] || printf '%s\0' "$dir"
            last="$dir"
        done <"$_CPF_TMP/group.$i" >"$pkgs.dirs"
        # Leave out directories whose files are all excluded by build
        # constraints here: go vet fails on them when they are named. When
        # go list itself fails (a broken go.mod), or finds no package where
        # there are files, go vet reports it.
        _cpf_go_work "$d"
        at="$CPF_LINT_ROOT"
        [[ "$d" == "." ]] || at="$at/$d"
        physical="$(cd -P "$at" && pwd -P)"
        _cpf_capture_files "$d" "$pkgs.dirs" ${_CPF_GO_ENV[@]+"${_CPF_GO_ENV[@]}"} go list -e -f \
            '{{if or .GoFiles .CgoFiles .TestGoFiles .XTestGoFiles .InvalidGoFiles}}{{.Dir}}{{else if .IgnoredGoFiles}}{{else}}?{{.ImportPath}}{{end}}'
        unknown=0
        if [[ "$_CPF_RC" -eq 0 ]]; then
            while IFS= read -r f; do
                case "$f" in
                    '?'*) unknown=1 ;;
                    "$at" | "$physical") f="." ;;
                    "$at"/*) f="./${f#"$at"/}" ;;
                    "$physical"/*) f="./${f#"$physical"/}" ;;
                    *) continue ;;
                esac
                printf '%s\0' "$f"
            done <<<"$_CPF_OUT" >"$pkgs"
        fi
        [[ "$_CPF_RC" -eq 0 && "$unknown" -eq 0 ]] || cp "$pkgs.dirs" "$pkgs"
        if [[ ! -s "$pkgs" ]]; then
            _cpf_say "  SKIP: go vet ($d): build constraints exclude all $_CPF_COUNT file(s) here"
            continue
        fi
        if [[ "$golangci" -eq 1 ]]; then
            conf=()
            _cpf_inside_config golangci "$at" || conf=(--no-config)
            _cpf_capture_files "$d" "$pkgs" ${_CPF_GO_ENV[@]+"${_CPF_GO_ENV[@]}"} golangci-lint run ${conf[@]+"${conf[@]}"}
            _cpf_lint_result "golangci-lint ($d)" go
        else
            _cpf_capture_files "$d" "$pkgs" ${_CPF_GO_ENV[@]+"${_CPF_GO_ENV[@]}"} go vet ${trim[@]+"${trim[@]}"}
            _cpf_lint_result "go vet ($d)" go
        fi
    done
}

# A python with PyYAML: the project's .venv, that of a service with YAML
# files, else python3. Prints its command.
_cpf_yaml_python() {
    local py dirs=("$PROJECT_ROOT") d
    _cpf_group_files "$1" pyproject.toml
    for d in ${_CPF_GROUPS[@]+"${_CPF_GROUPS[@]}"}; do
        dirs+=("$PROJECT_ROOT/${d:-.}")
    done
    for d in "${dirs[@]}"; do
        py="$d/.venv/bin/python"
        if [[ -x "$py" ]] && "$py" -c "import yaml" >/dev/null 2>&1; then
            printf '%s\n' "$py"
            return 0
        fi
    done
    if command -v python3 >/dev/null 2>&1 && python3 -c "import yaml" >/dev/null 2>&1; then
        printf 'python3\n'
        return 0
    fi
    return 1
}

# Return 0 for a file in the templates/ directory of a Helm chart: it is a
# Go template, not YAML.
_cpf_is_helm_template() {
    local f="$1" chart="" rest="$1"
    while [[ "/$rest" == */templates/* ]]; do
        if [[ "$rest" == templates/* ]]; then
            chart="${f%"$rest"}"
            rest="${rest#templates/}"
        else
            chart="${f%"$rest"}${rest%%/templates/*}/"
            rest="${rest#*/templates/}"
        fi
        [[ -f "$CPF_LINT_ROOT/${chart}Chart.yaml" ]] && return 0
    done
    return 1
}

# YAML syntax, in every project. The events are read, not loaded: several
# documents in one file and application tags (GitLab's !reference) are valid.
_cpf_lint_yaml() {
    local f py list="$_CPF_TMP/yaml"
    _cpf_load_files yaml '**/*.yml' '**/*.yaml'
    if [[ "$_CPF_COUNT" -eq 0 ]]; then
        _cpf_no_files YAML yaml
        return 0
    fi
    _cpf_prepare_lint_root
    while IFS= read -r -d '' f; do
        _cpf_is_helm_template "$f" || printf '%s\0' "$f"
    done <"$_CPF_LIST" >"$list"
    _cpf_count_files "$list"
    [[ "$_CPF_COUNT" -gt 0 ]] || return 0
    if py="$(_cpf_yaml_python "$list")"; then
        _cpf_capture_files . "$list" "$py" -c '
import sys, yaml
loader = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(errors="backslashreplace")
bad = 0
for name in sys.argv[1:]:
    try:
        with open(name, "rb") as stream:
            for _ in yaml.parse(stream, Loader=loader):
                pass
    except (yaml.YAMLError, OSError) as e:
        bad = 1
        print("%s: %s" % (name, " ".join(str(e).split())))
sys.exit(bad)
'
        _cpf_lint_result "YAML syntax" yaml
        return 0
    fi
    # No python with PyYAML. prettier parses the files it checks.
    if [[ "$_CPF_PRETTIER_RAN" -eq 1 ]]; then
        _cpf_yaml_unparsed "$list" >"$list.rest"
        [[ -s "$list.rest" ]] || return 0
        # Without the project's ignore files. Status 1 is only a file that
        # is not formatted, 2 one that does not parse.
        cpf_node_tool prettier || true
        # shellcheck disable=SC2016  # expanded by the inner shell
        _cpf_capture_files . "$list.rest" sh -c '"$@"; rc=$?; [ "$rc" -ne 1 ] || rc=0; exit "$rc"' sh \
            "${CPF_TOOL_CMD[@]}" --check --with-node-modules --no-require-pragma --no-check-ignore-pragma \
            --ignore-path "$_CPF_TMP/no-ignore-file"
        _cpf_lint_result "YAML syntax" yaml
        return 0
    fi
    _cpf_tool_missing "YAML syntax: no python with PyYAML; $_CPF_COUNT YAML file(s) not checked" \
        "install it: pyyaml in the project's .venv (uv add --dev pyyaml), or python3 with PyYAML on PATH" \
        "or let prettier check them (hooks.prettier.include), or exclude them in a hooks.yaml section of .cpf/policy.json"
}

# Return 0 when prettier may pass over a file it is given without parsing it:
# a config with requirePragma or checkIgnorePragma, or one whose options are
# not known from reading it (JavaScript, a shared package).
_cpf_prettier_may_skip() {
    local f
    while IFS= read -r -d '' f; do
        case "${f##*/}" in
            package.json | package.yaml)
                ! grep -qE 'Pragma|^[[:space:]{]*"?prettier"?[[:space:]]*:[[:space:]]*"?[@A-Za-z.]' "$CPF_LINT_ROOT/$f" 2>/dev/null \
                    || return 0
                ;;
            .prettierrc | .prettierrc.json | .prettierrc.json5 | .prettierrc.yaml | .prettierrc.yml | .prettierrc.toml)
                # A string alone names a shared config.
                ! grep -qE "Pragma|^[[:space:]]*[\"'][^\"']*[\"'][[:space:]]*\$" "$CPF_LINT_ROOT/$f" 2>/dev/null || return 0
                ;;
            .prettierrc.* | prettier.config.*) return 0 ;;
        esac
    done < <(cd "$PROJECT_ROOT" && git ls-files -z --cached --others --exclude-standard -- \
        '*.prettierrc' '*.prettierrc.*' '*prettier.config.*' '*package.json' '*package.yaml' 2>/dev/null)
    return 1
}

# Print the files of <list> that the prettier pass has not parsed: not in its
# file set, passed over (see above), or left out by one of the ignore files it
# reads, which it does without a word. git knows the same patterns: ask it in
# an empty repository, where nothing else applies.
_cpf_yaml_unparsed() {
    local f
    if _cpf_prettier_may_skip; then
        cat "$1"
        return 0
    fi
    (
        unset GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE GIT_PREFIX
        for f in .prettierignore .gitignore; do
            [[ -s "$CPF_LINT_ROOT/$f" ]] || continue
            git init -q "$_CPF_TMP/ignore" >/dev/null 2>&1
            git -C "$_CPF_TMP/ignore" -c core.excludesFile="$CPF_LINT_ROOT/$f" \
                check-ignore -z --no-index --stdin <"$1" || [[ $? -eq 1 ]] || cat "$1"
        done
    ) >"$_CPF_TMP/yaml.ignored"
    # One pass over the three lists, a name per line (a newline in a name as
    # \001): no awk here can read NUL-separated records everywhere.
    for f in "$_CPF_TMP/files.prettier" "$_CPF_TMP/yaml.ignored" "$1"; do
        LC_ALL=C tr '\n\0' '\001\n' <"$f"
        printf '\002\n'
    done | LC_ALL=C awk '
        $0 == "\002" { part++; next }
        part == 0 { parsed[$0] = 1; next }
        part == 1 { ignored[$0] = 1; next }
        !($0 in parsed) || ($0 in ignored)' | LC_ALL=C tr '\n\001' '\0\n'
}

run_language_lint() {
    _cpf_count_files "$CPF_CANDIDATES_FILE"
    [[ "$_CPF_COUNT" -gt 0 || -n "$_CPF_WHOLE" ]] || return 0
    CPF_GATE_FILES="$_CPF_COUNT"
    echo ""
    if [[ "$STAGED_MODE" == "--staged" ]]; then
        echo "Staged files ($_CPF_COUNT)"
    elif [[ "$FILE_MODE" == "--changed" ]]; then
        echo "Language lint ($_CPF_COUNT changed file(s))"
    else
        echo "Language lint ($_CPF_COUNT file(s))"
    fi
    _cpf_lint_eslint
    _cpf_lint_python
    _cpf_lint_go
    _cpf_lint_yaml
}

# ---------------------------------------------------------------------------
# Run setup
# ---------------------------------------------------------------------------

# Stop when .cpf/policy.json exists but cannot be used. A wrong value or an
# unknown field only warns: a wrong value counts as the strict default, but a
# misspelled "include" can turn a linter off. A section without a severity is
# fine.
_cpf_check_policy_file() {
    local file="${CPF_POLICY_FILE:-$PROJECT_ROOT/.cpf/policy.json}" problem line
    [[ -e "$file" || -L "$file" ]] || return 0
    # bad_glob: unsupported braces in a glob, which would match nothing.
    # shellcheck source=lib/cpf-policy.sh
    # shellcheck disable=SC1091
    [[ ! -f "$POLICY_LIB" ]] || source "$POLICY_LIB" 2>/dev/null || true
    if ! problem="$(jq -r -s "${CPF_POLICY_BAD_GLOB:-def bad_glob: false;}"'
        if length != 1 then "not one JSON document"
        elif (.[0] | type) != "object" then "not a JSON object"
        elif (.[0].hooks | type) != "object" then "no \"hooks\" object at the top level"
        else
          .[0].hooks | to_entries[] | .key as $k | select($k | startswith("_") | not) | .value
          | if type != "object" then "hooks.\($k) is not an object"
            else
              ("include", "exclude") as $f | select(has($f))
              | if (.[$f] | type) != "array" or any(.[$f][]; type != "string")
                then "hooks.\($k).\($f) is not a list of strings"
                else .[$f][] | select(bad_glob)
                  | "hooks.\($k).\($f): unsupported braces in \"\(.)\" (use {a,b}; a range or an unclosed brace matches nothing)"
                end
            end
        end' "$file" 2>&1)" || [[ -n "$problem" ]]; then
        _cpf_gate_begin policy "Policy file"
        CHECKS_RUN=$((CHECKS_RUN + 1))
        _cpf_abort "$file cannot be used; fix it, no linter can be read from it" "$problem"
    fi
    declare -F cpf_validate_policy >/dev/null || return 0
    # Under pipefail the status is that of the validator, too.
    problem="$(cpf_validate_policy "$file" 2>&1 | grep '^  - ' | grep -v 'missing required field "severity"')" || true
    [[ -n "$problem" ]] || return 0
    _cpf_gate_begin policy "Policy file"
    CHECKS_RUN=$((CHECKS_RUN + 1))
    WARNINGS=$((WARNINGS + 1))
    _CPF_GATE_LOG="WARN: .cpf/policy.json has settings cpf does not know"$'\n'"$problem"$'\n'
    _cpf_say "  WARN: .cpf/policy.json has settings cpf does not know; they have no effect:" >&2
    while IFS= read -r line; do _cpf_say "  $line"; done <<<"$problem" >&2
    _cpf_gate_end
}

# Settings of the verify-quality section that hold at every boundary.
#   test_failures      a failing test run fails the gate; "warn" counts it as
#                      a warning. Lint and type checks are not affected.
#   on_missing_runner  see _cpf_runner_missing
_cpf_load_run_settings() {
    local value
    [[ "$POLICY_LOADED" -eq 1 ]] || return 0
    value="$(cpf_policy_get verify-quality test_failures)"
    [[ "$value" == "warn" ]] && CPF_TEST_FAILURES="warn"
    value="$(cpf_policy_get verify-quality on_missing_runner)"
    case "$value" in warn | skip) CPF_ON_MISSING_RUNNER="$value" ;; esac
    return 0
}

# List the files once for the run. When git cannot say, stop: every linter
# would see "no files" and pass.
_cpf_load_candidates() {
    local list="$_CPF_TMP/candidates$FILE_MODE"
    case "$FILE_MODE" in
        --staged | --changed)
            CPF_CHANGES_FILE="$_CPF_TMP/changes"
            : >"$CPF_CHANGES_FILE"
            ;;
    esac
    if ! cpf_candidate_files "$FILE_MODE" >"$list" 2>"$list.err"; then
        _cpf_gate_begin files "File list"
        CHECKS_RUN=$((CHECKS_RUN + 1))
        _cpf_abort "git cannot list the files of $PROJECT_ROOT" "$(cat "$list.err")"
    fi
    _cpf_drop_lfs "$list"
    cpf_use_candidates "$list" "$FILE_MODE"
    if [[ -n "$CPF_CHANGES_FILE" ]]; then
        _cpf_config_changes
        CPF_CHANGES_FILE=""
    fi
}

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------
echo "=== Quality Gate ($BOUNDARY) ==="

# Before anything reads the policy: a broken file reads as "no linter is
# turned on", which would pass with nothing checked.
_cpf_check_policy_file

# Tools the project pins with mise run as the mise copy in every check at
# every boundary: their directories go first on PATH, and a declared tool
# that is not installed, or that mise resolves to another version, fails the
# run (no PATH fallback). At the agent and git boundaries a missing install is
# the toolchain-stamp gate's to report: one line per cause. When mise refuses
# (config not trusted, a mise command fails) the pinned tools are unknown: the
# run stops here with one line, as it does on a stale toolchain. Without a mise
# config this calls nothing and prints nothing; without mise it warns once
# (lib/cpf-mise.sh).
CPF_MISE_FATAL=0
CPF_MISE_FAILED_TOOLS=""
CPF_MISE_PENDING=""
_cpf_stamp_gate=0
[[ "$BOUNDARY" == "ci" || ! -f "$CPF_RUNTIME_DIR/lib/cpf-toolchain.sh" ]] || _cpf_stamp_gate=1
if cpf_mise_active; then
    _cpf_gate_begin toolchain "Toolchain (mise)"
    cpf_mise_check_installs "$([[ "$_cpf_stamp_gate" -eq 0 ]] || echo later)"
    FAILED=$((FAILED + CPF_MISE_FAILED))
    CHECKS_RUN=$((CHECKS_RUN + 1))
    _cpf_gate_end
elif [[ "$_CPF_MISE_STATE" == missing ]]; then
    # cpf_mise_active has printed the line.
    _cpf_gate_begin toolchain "Toolchain (mise)"
    WARNINGS=$((WARNINGS + 1))
    _CPF_GATE_LOG="WARN: ${_CPF_MISE_CONFIG#"$PROJECT_ROOT"/} present but mise not found; tools from PATH"
    _cpf_gate_end
fi
if [[ "$CPF_MISE_FATAL" -eq 1 ]]; then
    _cpf_write_report
    echo "" >&2
    echo "Quality gate FAILED: the gates did not run without the tools mise pins." >&2
    exit 2
fi
# Tool names the toolchain gate already failed, so the linter passes report
# them once instead of failing a second time.
CPF_MISE_REPORTED="$CPF_MISE_FAILED_TOOLS"
# Staged files are linted in subshells: ask mise for ruff once, here.
if [[ "$BOUNDARY" == "git" ]] && cpf_mise_active && cpf_mise_declares ruff; then
    cpf_mise_which ruff || true
fi

# Toolchain stamp (lib/cpf-toolchain.sh): is the installed toolchain the
# one the pins ask for? A hash of a few small files, compared with the
# stamp the last sync wrote. Stale stops the run before the gates with one
# line naming the command; a sync running in the background is waited for
# (CPF_TOOLCHAIN_WAIT, default 120 s) and then checked again. The ci
# boundary installs fresh and ignores the stamp.
_cpf_toolchain_gate() {
    local rc=0 max="${CPF_TOOLCHAIN_WAIT:-120}" cmd
    [[ "$max" =~ ^[0-9]+$ ]] || max=120
    cpf_toolchain_status || rc=$?
    if [[ "$rc" -eq 3 ]]; then
        echo "  toolchain sync running; waiting up to ${max}s" >&2
        rc=0
        cpf_toolchain_wait "$max" || rc=$?
        if [[ "$rc" -eq 0 ]]; then
            # The sync may have installed what was missing.
            if [[ -n "$CPF_MISE_PENDING" ]]; then
                _CPF_MISE_PATH_DONE=0
                cpf_mise_check_installs later 2>/dev/null
                CPF_MISE_FAILED=0
                if [[ "$CPF_MISE_FATAL" -eq 1 ]]; then
                    echo "$_CPF_OUT" >&2
                    FAILED=$((FAILED + 1))
                    return 1
                fi
            fi
            cpf_toolchain_status || rc=$?
        fi
    fi
    CHECKS_RUN=$((CHECKS_RUN + 1))
    # Not part of a sync (toolchain.sync_command): said here.
    if [[ -n "$CPF_MISE_PENDING" && "$rc" -ne 3 && " $CPF_TC_STALE_STEPS " != *" mise "* ]]; then
        CPF_MISE_FAILED=0
        cpf_mise_pending
        FAILED=$((FAILED + CPF_MISE_FAILED))
        CPF_MISE_REPORTED="$CPF_MISE_FAILED_TOOLS"
    fi
    case "$rc" in
        0) return 0 ;;
        3)
            cmd="$(cpf_toolchain_command wait)"
            _CPF_OUT="  FAIL: toolchain sync still running after ${max}s; run: $cmd"
            ;;
        *)
            cmd="$(cpf_toolchain_command ensure)"
            _CPF_OUT="  FAIL: toolchain is stale ($CPF_TC_REASON); run: $cmd"
            ;;
    esac
    echo "$_CPF_OUT" >&2
    FAILED=$((FAILED + 1))
    return 1
}
if [[ "$_cpf_stamp_gate" -eq 1 ]]; then
    # shellcheck source=lib/cpf-toolchain.sh
    # shellcheck disable=SC1091
    source "$CPF_RUNTIME_DIR/lib/cpf-toolchain.sh"
    _cpf_gate_begin toolchain-stamp "Toolchain stamp"
    _cpf_tc_rc=0
    _cpf_toolchain_gate || _cpf_tc_rc=$?
    _cpf_gate_end
    if [[ "$_cpf_tc_rc" -ne 0 ]]; then
        _cpf_write_report
        echo "" >&2
        echo "Quality gate FAILED: the gates did not run on a stale toolchain." >&2
        exit 2
    fi
fi

ORCHESTRATOR=""
SEVERITY=""
CUSTOM_COMMAND=""
POLICY_LOADED=0

# ADR-006 fallback: missing or unloadable policy lib -> legacy walk.
# REMOVE AT v0.2.0 (along with the legacy walker above).
if [[ ! -f "$POLICY_LIB" ]]; then
    # REMOVE AT v0.2.0
    echo "cpf: policy loader not found, falling back to legacy walk" \
        "(REMOVE AT v0.2.0)" >&2
elif
    # shellcheck source=lib/cpf-policy.sh
    # shellcheck disable=SC1091
    ! source "$POLICY_LIB" 2>/dev/null
then
    # REMOVE AT v0.2.0
    echo "cpf: failed to source policy loader, falling back to legacy walk" \
        "(REMOVE AT v0.2.0)" >&2
else
    POLICY_FILE="$(cpf_policy_file)"
    if [[ ! -f "$POLICY_FILE" ]]; then
        # REMOVE AT v0.2.0
        echo "cpf: .cpf/policy.json missing, falling back to legacy walk" \
            "(REMOVE AT v0.2.0)" >&2
    else
        POLICY_LOADED=1
        ORCHESTRATOR="$(cpf_policy_get verify-quality orchestrator)"
        SEVERITY="$(cpf_policy_get verify-quality severity)"
        [[ "$ORCHESTRATOR" != "custom" ]] || CUSTOM_COMMAND="$(cpf_policy_get verify-quality custom_command)"
        : "${SEVERITY:=error}"
    fi
fi

_cpf_load_run_settings
_cpf_load_candidates

# Static linters run at every boundary, so a check that passes here passes
# at the next boundary too.
_cpf_gate_begin shellcheck "Shellcheck"
run_shellcheck_pass
_cpf_gate_end
_cpf_gate_begin prettier "Prettier"
run_prettier_pass
_cpf_gate_end
_cpf_gate_begin markdownlint "Markdownlint"
run_markdownlint_pass
_cpf_gate_end

if [[ "$BOUNDARY" == "git" ]]; then
    _cpf_gate_begin staged "Staged-file lint"
    run_language_lint
    _cpf_gate_end
elif [[ "$BOUNDARY" == "ci" ]]; then
    _cpf_gate_begin language "Language lint"
    run_language_lint
    _cpf_gate_end
fi

if [[ "$BOUNDARY" == "agent" ]]; then
    if [[ "$POLICY_LOADED" -eq 0 ]]; then
        # REMOVE AT v0.2.0
        _cpf_gate_begin project "Project checks"
        run_legacy_walk_and_detect
        _cpf_gate_end
    else
        case "${ORCHESTRATOR:-none}" in
            none | "")
                _cpf_gate_begin project "Project checks"
                run_legacy_walk_and_detect
                _cpf_gate_end
                ;;
            task)
                _cpf_gate_begin project "Project checks (task)"
                run_task_orchestrator
                _cpf_gate_end
                ;;
            custom)
                _cpf_gate_begin project "Project checks (custom)"
                run_custom_orchestrator "$CUSTOM_COMMAND" "$SEVERITY"
                _cpf_gate_end
                ;;
            *)
                FAILED=$((FAILED + 1))
                echo "ERROR: unknown verify-quality.orchestrator \"$ORCHESTRATOR\"" >&2
                ;;
        esac
    fi
    # Only what this change touches: the Stop hook runs after every turn,
    # and commit and CI check the same files again.
    if [[ "$STAGED_MODE" != "--staged" ]]; then
        FILE_MODE="--changed"
        _cpf_load_candidates
    fi
    _cpf_gate_begin language "Language lint"
    run_language_lint
    _cpf_gate_end
fi

_cpf_write_report

echo ""
echo "--- Summary ---"
echo "Checks run: $CHECKS_RUN"
echo "Failed: $FAILED"
echo "Warnings: $WARNINGS"

if [[ "$FAILED" -gt 0 ]]; then
    echo "" >&2
    echo "Quality gate FAILED. Fix issues before stopping." >&2
    exit 2
fi

if [[ "$WARNINGS" -gt 0 ]]; then
    echo ""
    echo "Quality gate passed with warnings."
fi

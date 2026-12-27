#!/bin/bash
# shellcheck shell=bash
# cpf checks runtime: render the per-gate record that verify.sh writes.
#
#   report.sh github [<report.json>]   Markdown for $GITHUB_STEP_SUMMARY
#   report.sh junit  [<report.json>]   JUnit XML (GitLab artifacts:reports:junit,
#                                      Jenkins junit step)
#   report.sh text   [<report.json>]   one line per gate
#
# The report defaults to the project's cpf-verify-report.json in the git
# dir, where verify.sh writes it unless given --report. A missing, truncated, or
# otherwise unusable report, or no jq to read it with, renders a notice that
# says so, never an empty report: github and text one line, junit one failing
# test case. It exits 0 all the same: rendering never decides a verdict.

set -euo pipefail

FORMAT="${1:-}"
REPORT="${2:-}"
if [[ -z "$REPORT" ]]; then
    gd="$(git rev-parse --absolute-git-dir 2>/dev/null || true)"
    # shellcheck source=lib/cpf-tools.sh
    # shellcheck disable=SC1091
    source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/cpf-tools.sh"
    cpf_project_suffix "${CLAUDE_PROJECT_DIR:-$(cpf_find_project "$PWD" "" "${BASH_SOURCE[0]%/*}")}"
    REPORT="${gd:+$gd/}cpf-verify-report$CPF_PROJECT_SUFFIX.json"
fi

case "$FORMAT" in
    github | junit | text) ;;
    *)
        echo "usage: report.sh github|junit|text [<report.json>]" >&2
        exit 2
        ;;
esac

# notice <reason>: what to render without a report. Needs no jq. The formats
# for a file say it in the job log as well.
notice() {
    local reason="$1" xml
    [[ "$FORMAT" == text ]] || echo "cpf report: $reason" >&2
    case "$FORMAT" in
        github) printf '### cpf checks\n\n%s\n' "$reason" ;;
        junit)
            xml="$(printf '%s' "$reason" | LC_ALL=C tr -d '\000-\010\013\014\016-\037' \
                | LC_ALL=C sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g')"
            cat <<XML
<?xml version="1.0" encoding="UTF-8"?>
<testsuites>
  <testsuite name="cpf checks" tests="1" failures="1">
    <testcase classname="cpf" name="cpf report"><failure message="$xml">$xml See the job log.</failure></testcase>
  </testsuite>
</testsuites>
XML
            ;;
        text) echo "cpf report: $reason" ;;
    esac
    exit 0
}

if ! command -v jq >/dev/null 2>&1; then
    notice "No usable report: this job has no jq, which the checks need. The job log says what to add."
fi

if [[ ! -s "$REPORT" ]]; then
    notice "No report found ($REPORT): verify.sh did not run, or did not get to write it."
fi

# One JSON object with a list of gate objects; verify.sh killed while
# writing (a timeout, a full disk) can leave less.
if ! jq -e -s 'length == 1 and (.[0] | type == "object"
        and (.boundary | type) == "string" and (.verdict | type) == "string"
        and (.gates | type) == "array" and ([.gates[] | type] | all(. == "object")))' \
    "$REPORT" >/dev/null 2>&1; then
    notice "No usable report ($REPORT is not a complete cpf report)."
fi

# Titles, tool names, and tool output are data. In Markdown they are
# escaped, and a detail gets a code fence longer than any run of backticks
# in it; in XML the characters XML 1.0 forbids are dropped. No format shows
# terminal escape sequences (colours, cursor moves, links): plain removes the
# whole sequence, not only its ESC character.
# shellcheck disable=SC2016  # jq
PLAIN='
          def plain: tostring
            | gsub("\u001b\\][^\u0007\u001b]*(\u0007|\u001b\\\\)?"; "")
            | gsub("(\u001b\\[|\u009b)[0-?]*[ -/]*[@-~]?"; "")
            | gsub("\u001b[ -/]*[0-~]?"; "");'
render() {
    case "$FORMAT" in
        github)
            jq -r "$PLAIN"'
          def line: plain | gsub("[\r\n]+"; " ");
          def html: line | gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;");
          def md: html | gsub("(?<c>[\\\\`*_|\\[\\]~])"; "\\\(.c)");
          def fence: ([scan("`+") | length] | max // 0) as $n
            | "`" * ([3, $n + 1] | max);
          def mark: {"pass": "pass", "fail": "**FAIL**", "warn": "warn",
                     "skipped": "skipped"}[.] // md;
          def secs: (. / 1000 * 10 | round / 10 | tostring) + " s";
          "### cpf checks (\(.boundary | md)): \(.verdict | mark)",
          "",
          "Runtime \(.runtime_version | md), \(.duration_ms | secs), \(.failed) failed, \(.warnings) warnings.",
          "",
          "| Gate | Result | Time | Files | Tool source |",
          "| --- | --- | --- | --- | --- |",
          (.gates[] | "| \(.title | md) | \(.verdict | mark) | \(.duration_ms | secs) | \(.files // "-" | md) | \(.tool_source // "-" | md) |"),
          (.gates[] | select(.detail != null) | (.detail | plain) as $d |
            "", "<details><summary>\(.title | html): \(.verdict | html)</summary>", "",
            "\($d | fence)text", $d, ($d | fence), "", "</details>")
        ' "$REPORT"
            ;;
        junit)
            jq -r "$PLAIN"'
          # XML 1.0 forbids most control characters, U+FFFE, and U+FFFF;
          # tool output can carry them, so drop them before escaping.
          def x: plain | gsub("[\u0000-\u0008\u000b\u000c\u000e-\u001f\ufffe\uffff]"; "") | @html;
          def secs: (. / 1000 | tostring);
          "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
          "<testsuites>",
          "  <testsuite name=\"\("cpf checks (" + .boundary + ")" | x)\"" +
            " tests=\"\(.gates | length)\"" +
            " failures=\"\([.gates[] | select(.verdict == "fail")] | length)\"" +
            " skipped=\"\([.gates[] | select(.verdict == "skipped")] | length)\"" +
            " time=\"\(.duration_ms | secs)\">",
          (.gates[] |
            "    <testcase classname=\"cpf\" name=\"\(.title | x)\" time=\"\(.duration_ms | secs)\">" +
            (if .verdict == "fail" then
               "<failure message=\"\(.failed) failed\">\((.detail // "") | x)</failure>"
             elif .verdict == "skipped" then "<skipped/>"
             elif .verdict == "warn" then "<system-out>\((.detail // "") | x)</system-out>"
             else "" end) +
            "</testcase>"),
          "  </testsuite>",
          "</testsuites>"
        ' "$REPORT"
            ;;
        text)
            jq -r "$PLAIN"'"cpf checks (\(.boundary)): \(.verdict)",
          (.gates[] | "  \(.verdict)\t\(.duration_ms) ms\t\(.title | plain)")' "$REPORT"
            ;;
    esac
}

# Rendered whole before it is printed: a field of the wrong type gives the
# notice, not half a table.
if ! out="$(render 2>/dev/null)"; then
    notice "No usable report ($REPORT has fields cpf cannot render)."
fi
printf '%s\n' "$out"

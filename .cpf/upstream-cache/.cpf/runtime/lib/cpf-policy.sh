#!/usr/bin/env bash
# cpf-policy.sh -- loader for .cpf/policy.json
#
# Usage (sourced):
#   source .cpf/runtime/lib/cpf-policy.sh
#   cpf_policy_get <hook> <field>    # scalar (empty string on missing)
#   cpf_policy_list <hook> <field>   # one line per array element
#   cpf_validate_policy [file]       # returns 0 on pass, nonzero on fail
#
# Missing hook, missing field, or missing policy file all yield empty output
# with exit 0 -- the loader is fail-open. Strict checks happen in
# cpf_validate_policy, which init and upgrade call before writing anything.
#
# Usage (executable CLI):
#   cpf-policy.sh get <hook> <field>
#   cpf-policy.sh list <hook> <field>
#   cpf-policy.sh validate [file]

# shellcheck disable=SC2034   # library file; vars are consumed by callers

cpf_policy_file() {
    if [[ -n "${CPF_POLICY_FILE:-}" ]]; then
        printf '%s\n' "$CPF_POLICY_FILE"
        return 0
    fi
    local project_dir top
    project_dir="${CLAUDE_PROJECT_DIR:-${CPF_PROJECT_ROOT:-}}"
    if [[ -z "$project_dir" ]]; then
        # The rule of cpf_find_project (cpf-tools.sh), which has set
        # CPF_PROJECT_ROOT in the runtime: this file also runs on its own.
        top="$(git rev-parse --show-toplevel 2>/dev/null || pwd -P)"
        project_dir="$(pwd -P)"
        while [[ ! -d "$project_dir/.cpf" && "$project_dir" == "$top"/* ]]; do
            project_dir="${project_dir%/*}"
        done
        [[ -d "$project_dir/.cpf" ]] || project_dir="$top"
    fi
    printf '%s\n' "$project_dir/.cpf/policy.json"
}

cpf_policy_get() {
    local hook="${1:-}" field="${2:-}"
    [[ -z "$hook" || -z "$field" ]] && return 0
    local file
    file="$(cpf_policy_file)"
    [[ -f "$file" ]] || return 0
    jq -r --arg h "$hook" --arg f "$field" '
        .hooks[$h][$f] // "" |
        if type == "array" or type == "object" then "" else tostring end
    ' "$file" 2>/dev/null || true
}

# Brace alternatives in a glob ("**/*.{json,yml}") are expanded here: neither
# bash `[[ == ]]` nor the generated ignore files know them. Groups may be
# nested; "{id}" without a comma and "\{" are literal. Ranges ("{1..3}") are
# not expanded: CPF_POLICY_BAD_GLOB finds them.
# shellcheck disable=SC2016  # jq code
_CPF_POLICY_BRACES='
    def braces:
        if index("{") == null then . else
            (capture("^(?<a>.*?)(?<!\\\\)\\{(?<m>[^{}]*,[^{}]*)(?<!\\\\)\\}(?<b>.*)$"; "s") // null) as $g
            | if $g == null then .
              else ($g.m | split(",")[]) as $m | ($g.a + $m + $g.b) | braces end
        end;
'
# What is left of an unsupported brace pattern after the expansion: a range,
# or alternatives whose braces do not match.
# shellcheck disable=SC2016  # jq code
CPF_POLICY_BAD_GLOB="$_CPF_POLICY_BRACES"'
    def bad_glob:
        [braces] | any(.[]; test("(?<!\\\\)\\{([^{}]*\\.\\.[^{}]*\\}|[^}]*,)"));
'

cpf_policy_list() {
    local hook="${1:-}" field="${2:-}"
    [[ -z "$hook" || -z "$field" ]] && return 0
    local file
    file="$(cpf_policy_file)"
    [[ -f "$file" ]] || return 0
    jq -r --arg h "$hook" --arg f "$field" "$_CPF_POLICY_BRACES"'
        (.hooks[$h][$f] // []) |
        if type == "array" then .[] | if type == "string" then braces else . end else empty end
    ' "$file" 2>/dev/null || true
}

cpf_validate_policy() {
    local file="${1:-}"
    if [[ -z "$file" ]]; then
        file="$(cpf_policy_file)"
    fi
    if [[ ! -f "$file" ]]; then
        echo "ERROR: policy file not found: $file" >&2
        return 2
    fi
    if ! jq empty "$file" >/dev/null 2>&1; then
        echo "ERROR: $file is not valid JSON" >&2
        return 3
    fi
    if ! jq -e '(type == "object") and has("hooks") and (.hooks | type == "object")' \
        "$file" >/dev/null 2>&1; then
        echo "ERROR: $file must be an object with a top-level \"hooks\" object" >&2
        return 4
    fi
    # The same rules as cpf-policy.schema.json (test-policy.sh compares
    # them key by key).
    local errors
    if ! errors="$(jq -r "$CPF_POLICY_BAD_GLOB"'
        # Value errors of one key, prefixed with its section.
        def enum($at; $k; $allowed):
            if has($k) and (.[$k] as $v | any($allowed[]; . == $v) | not)
            then "\($at): invalid \($k) \"\(.[$k])\" (allowed: \($allowed | join(", ")))"
            else empty end;
        def typed($at; $k; $want):
            if has($k) and (.[$k] | type) != $want
            then "\($at): \($k) must be a \($want)" else empty end;
        def strings($at; $k):
            if has($k) and ((.[$k] | type) != "array" or any(.[$k][]; type != "string"))
            then "\($at): \($k) must be an array of strings"
            elif has($k) then .[$k][] | select(bad_glob)
              | "\($at): \($k): unsupported braces in \"\(.)\" (use {a,b}; a range or an unclosed brace matches nothing)"
            else empty end;
        def known($at; $allowed):
            keys[] | . as $k | select(any($allowed[]; . == $k) | not)
            | "\($at): unknown field \"\($k)\"";
        def section($name; check):
            if has($name) | not then empty
            elif (.[$name] | type) != "object" then "\($name): must be an object"
            else .[$name] | check end;

        ( keys[] | select(. as $k | any("_comment", "$schema", "hooks", "pins", "node", "toolchain"; . == $k) | not)
          | "unknown top-level field \"\(.)\"" ),
        typed("policy"; "_comment"; "string"),
        typed("policy"; "$schema"; "string"),
        # A key that starts with "_" is a note, not a hook.
        ( .hooks | to_entries[] | select(.key | startswith("_") | not) | .key as $h | .value
          | if type != "object" then "\($h): must be an object" else
              known($h; ["include","exclude","orchestrator","severity","on_missing_runner",
                         "on_missing_tests","test_failures","custom_command"]),
              strings($h; "include"),
              strings($h; "exclude"),
              enum($h; "orchestrator"; ["none","task","custom"]),
              ( if has("severity") then enum($h; "severity"; ["error","warning","info"])
                else "\($h): missing required field \"severity\"" end ),
              enum($h; "on_missing_runner"; ["fail","warn","skip"]),
              enum($h; "on_missing_tests"; ["warn","skip"]),
              enum($h; "test_failures"; ["fail","warn"]),
              ( if has("custom_command") and (.custom_command | type) != "string"
                  then "\($h): \"custom_command\" must be a string"
                elif .orchestrator == "custom" and ((.custom_command // "") == "")
                  then "\($h): orchestrator \"custom\" requires non-empty \"custom_command\""
                else empty end )
            end ),
        section("pins";
            known("pins"; ["severity"]),
            enum("pins"; "severity"; ["warn","error"])),
        section("node";
            known("node"; ["root"]),
            ( if has("root") | not then empty
              elif (.root | type) != "string" or .root == "" then "node: root must be a non-empty string"
              elif .root | startswith("/") or contains("..")
                then "node: root must be a path inside the project, without \"..\" (\"\(.root)\")"
              else empty end )),
        section("toolchain";
            known("toolchain"; ["sync_command", "sync_on_switch"]),
            typed("toolchain"; "sync_command"; "string"),
            typed("toolchain"; "sync_on_switch"; "boolean"))
    ' "$file" 2>&1)"; then
        # A validator that cannot finish has not validated anything.
        errors="the policy could not be checked: $errors"
    fi

    if [[ -n "$errors" ]]; then
        echo "ERROR: policy validation failed in $file:" >&2
        printf '%s\n' "$errors" | sed 's/^/  - /' >&2
        return 5
    fi
    return 0
}

if [[ "${BASH_SOURCE[0]:-}" == "${0}" ]]; then
    case "${1:-}" in
        get)
            shift
            cpf_policy_get "$@"
            ;;
        list)
            shift
            cpf_policy_list "$@"
            ;;
        validate)
            shift
            cpf_validate_policy "$@"
            ;;
        *)
            cat >&2 <<'USAGE'
Usage: cpf-policy.sh <command> [args]
Commands:
  get <hook> <field>       Read scalar field from .cpf/policy.json
  list <hook> <field>      Read array field, one element per line
  validate [path]          Validate policy (default: resolved policy path)
USAGE
            exit 1
            ;;
    esac
fi

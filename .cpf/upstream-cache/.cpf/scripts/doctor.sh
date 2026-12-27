#!/usr/bin/env bash
set -euo pipefail

# specforge doctor -- validate local dev environment against tool requirements
# Usage: scripts/doctor.sh [--output=text|json] [--registry path] [--project-dir path]

OUTPUT_FORMAT="text"
REGISTRY_PATH=""
REGISTRY_MISSING=""
PROJECT_DIR=""

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --output=*)      OUTPUT_FORMAT="${1#--output=}" ;;
      --registry)      REGISTRY_PATH="$2"; shift ;;
      --registry=*)    REGISTRY_PATH="${1#--registry=}" ;;
      --project-dir)   PROJECT_DIR="$2"; shift ;;
      --project-dir=*) PROJECT_DIR="${1#--project-dir=}" ;;
      *) echo "Unknown argument: $1" >&2; exit 1 ;;
    esac
    shift
  done
  if [[ "$OUTPUT_FORMAT" != "text" && "$OUTPUT_FORMAT" != "json" ]]; then
    echo "Invalid output format: $OUTPUT_FORMAT (must be text or json)" >&2; exit 1
  fi
  if [[ -z "$PROJECT_DIR" ]]; then
    # The nearest directory with a .cpf/, up to the top of the repository, as
    # everywhere (cpf_find_project in .cpf/runtime/lib/cpf-tools.sh).
    local top
    top="$(git rev-parse --show-toplevel 2>/dev/null)" || top=""
    PROJECT_DIR="$(pwd -P)"
    while [[ -n "$top" && ! -d "$PROJECT_DIR/.cpf" && "$PROJECT_DIR" == "$top"/* ]]; do
      PROJECT_DIR="${PROJECT_DIR%/*}"
    done
    [[ -d "$PROJECT_DIR/.cpf" ]] || PROJECT_DIR="${top:-$PWD}"
  fi
  if [[ -z "$REGISTRY_PATH" ]]; then
    # INFRA-031: registry is no longer projected to the host; resolve
    # via cpf-resolve-asset.sh, which checks
    # .cpf/overrides/.specify/doctor-registry.json first and then
    # falls back to the bundled copy in the plugin install dir.
    # Without it the tools cannot be checked; the project still can.
    REGISTRY_PATH="$(resolve_registry_path "$PROJECT_DIR")" || missing_registry
  elif [[ "$REGISTRY_PATH" != /* ]]; then
    REGISTRY_PATH="$PROJECT_DIR/$REGISTRY_PATH"
  fi
}

# The list of tools comes with the plugin. Say why it is not there, as
# REGISTRY_MISSING.
missing_registry() {
  REGISTRY_PATH=""
  if [[ -n "${CLAUDE_PLUGIN_ROOT:-}" ]]; then
    REGISTRY_MISSING="no cpf plugin with a doctor-registry.json in CLAUDE_PLUGIN_ROOT ($CLAUDE_PLUGIN_ROOT)"
  elif ! command -v claude >/dev/null 2>&1; then
    REGISTRY_MISSING="the cpf plugin was not found: the claude command, which knows where it is, is not on PATH"
  elif ! _cpf_installed_plugin_root "$PROJECT_DIR" >/dev/null; then
    REGISTRY_MISSING="the cpf plugin is not enabled for this project (claude plugin list); enable it (/plugin in Claude Code)"
  else
    REGISTRY_MISSING="the cpf plugin enabled for this project has no doctor-registry.json; update or reinstall it"
  fi
  REGISTRY_MISSING+=", or pass --registry <doctor-registry.json>"
}

# installPath of the cpf plugin enabled for <project_dir>, from
# `claude plugin list --json` (run in that directory). Fails when the CLI
# is missing or no enabled cpf install is listed.
_cpf_installed_plugin_root() {
  local project_dir="$1" json
  command -v claude >/dev/null 2>&1 || return 1
  json="$(cd "$project_dir" && claude plugin list --json 2>/dev/null)" || return 1
  jq -r --arg p "$project_dir" '
    [.[]? | select((.id // "") | startswith("cpf@")) | select(.enabled == true)]
    | (map(select(.projectPath == $p and .scope == "local"))
       + map(select(.projectPath == $p and .scope == "project"))
       + map(select(.scope == "user")))
    | first | .installPath // empty' <<<"$json" 2>/dev/null | grep . || return 1
}

# Resolve the doctor-registry path via cpf-resolve-asset.sh.
# Echoes the absolute path on success; returns nonzero on failure.
# Honors CLAUDE_PROJECT_DIR for the override lookup (set explicitly
# so the resolver looks under the host's .cpf/overrides/, not under
# the script's invocation cwd).
resolve_registry_path() {
  local project_dir="$1"
  local plugin_root="${CLAUDE_PLUGIN_ROOT:-}"
  if [[ -z "$plugin_root" ]]; then
    # Run bare from a terminal, there is no CLAUDE_PLUGIN_ROOT. Ask the
    # Claude Code CLI which cpf install is enabled for this project:
    # project and local scope for this directory first, then user scope.
    plugin_root="$(_cpf_installed_plugin_root "$project_dir")" || return 1
  fi
  # CLAUDE_PLUGIN_ROOT is the install root; assets live in .claude-plugin/.
  if [[ -d "$plugin_root/.claude-plugin" ]]; then
    plugin_root="$plugin_root/.claude-plugin"
  fi
  local resolver="$plugin_root/lib/cpf-resolve-asset.sh"
  if [[ ! -f "$resolver" ]]; then
    return 1
  fi
  CLAUDE_PROJECT_DIR="$project_dir" bash "$resolver" .specify/doctor-registry.json 2>/dev/null
}

detect_platform() { uname -s | tr '[:upper:]' '[:lower:]'; }

_has_file() { [[ -n "$(find "$1" -maxdepth 2 "${@:2}" -print -quit 2>/dev/null)" ]]; }

detect_project_types() {
  local dir="$1" types=""
  _has_file "$dir" -name "package.json" && types="node"
  _has_file "$dir" \( -name "pyproject.toml" -o -name "setup.py" -o -name "requirements.txt" \) && types="$types python"
  _has_file "$dir" -name "Cargo.toml" && types="$types rust"
  _has_file "$dir" -name "go.mod" && types="$types go"
  _has_file "$dir" -name "Gemfile" && types="$types ruby"
  _has_file "$dir" \( -name "build.gradle" -o -name "build.gradle.kts" -o -name "pom.xml" \) && types="$types java"
  local sh_files
  sh_files="$(find "$dir" -maxdepth 2 -name "*.sh" ! -path "*/scripts/hooks/*" \
    ! -path "*/scripts/install-hooks.sh" -print -quit 2>/dev/null || true)"
  [[ -n "$sh_files" ]] && types="$types shell"
  echo "${types# }"
}

# Does pins.sh find a copy of <tool>? Sets TOOL_VERSION. Asked once, and only
# when a tool is not on PATH.
PINS_JSON=""
pins_tool() {
  local pins_sh="$PROJECT_DIR/.cpf/runtime/pins.sh"
  case "$1" in prettier | markdownlint-cli2 | shellcheck | ruff | shfmt | black) ;; *) return 1 ;; esac
  if [[ -z "$PINS_JSON" ]]; then
    PINS_JSON=null
    [[ ! -f "$pins_sh" ]] || PINS_JSON="$(CLAUDE_PROJECT_DIR="$PROJECT_DIR" bash "$pins_sh" report --json 2>/dev/null)" || PINS_JSON=null
  fi
  TOOL_VERSION="$(jq -r --arg t "$1" '.tools[]? | select(.tool == $t and .running != "none" and .running != "unknown" and .running != "")
    | "\(.running) (\(.source))"' <<<"${PINS_JSON:-null}" 2>/dev/null | head -n 1)" || TOOL_VERSION=""
  [[ -n "$TOOL_VERSION" ]]
}

# Sets globals: TOOL_STATUS, TOOL_VERSION, TOOL_INSTALL_HINT
check_tool() {
  local tool_json="$1" platform="$2" project_types_str="$3"
  local name tier version_flag
  name="$(echo "$tool_json" | jq -r '.name')"
  tier="$(echo "$tool_json" | jq -r '.tier')"
  version_flag="$(echo "$tool_json" | jq -r '.version_flag // empty')"
  local tool_ptypes
  tool_ptypes="$(echo "$tool_json" | jq -r '.project_types[]? // empty' 2>/dev/null)"
  # Skip non-required tools that don't match project types
  if [[ "$tier" != "required" && -n "$tool_ptypes" ]]; then
    local matched=false
    for pt in $tool_ptypes; do
      for dt in $project_types_str; do
        [[ "$pt" == "$dt" ]] && { matched=true; break 2; }
      done
    done
    if [[ "$matched" == "false" ]]; then
      TOOL_STATUS="skip"; TOOL_VERSION=""; TOOL_INSTALL_HINT=""; return
    fi
  fi
  # Try primary name, then aliases
  local found_cmd=""
  if command -v "$name" >/dev/null 2>&1; then
    found_cmd="$name"
  else
    local aliases
    aliases="$(echo "$tool_json" | jq -r '.aliases[]? // empty' 2>/dev/null)"
    for alias_cmd in $aliases; do
      command -v "$alias_cmd" >/dev/null 2>&1 && { found_cmd="$alias_cmd"; break; }
    done
  fi
  # A linter the project installs itself (node_modules, uv, mise, cpf's own
  # download) is not on PATH: pins.sh knows where the checks find it.
  if [[ -z "$found_cmd" ]] && pins_tool "$name"; then
    TOOL_STATUS="pass"; TOOL_INSTALL_HINT=""; return
  fi
  local install_hint
  install_hint="$(echo "$tool_json" | jq -r --arg p "$platform" '.install[$p] // .install["generic"] // empty')"
  if [[ -n "$found_cmd" ]]; then
    TOOL_VERSION=""
    [[ -n "$version_flag" ]] && TOOL_VERSION="$($found_cmd "$version_flag" 2>&1 | head -1 || true)"
    TOOL_STATUS="pass"; TOOL_INSTALL_HINT=""
  else
    TOOL_INSTALL_HINT="$install_hint"; TOOL_VERSION=""
    case "$tier" in
      required)    TOOL_STATUS="fail" ;;
      recommended) TOOL_STATUS="warn" ;;
      *)           TOOL_STATUS="info" ;;
    esac
  fi
}

# The project's own Claude Code Stop hook also runs `task lint`/`task test`
# while cpf's verify-quality uses the task orchestrator: both run on every
# stop, at the same time, and concurrent `npm ci` runs corrupt
# node_modules. Prints the offending hook command and returns 0 when found.
TASK_RUN_RE='(^|[;&|(`[:space:]])task[[:space:]]+(lint|test)([[:space:]]|$|[;&|)])'
detect_duplicate_task_stop_hook() {
  local project_dir="$1" f cmd script
  [[ "$(jq -r '.hooks["verify-quality"].orchestrator // empty' "$project_dir/.cpf/policy.json" 2>/dev/null)" == "task" ]] \
    || return 1
  for f in "$project_dir/.claude/settings.json" "$project_dir/.claude/settings.local.json"; do
    [[ -f "$f" ]] || continue
    while IFS= read -r cmd; do
      [[ -n "$cmd" ]] || continue
      if grep -qE "$TASK_RUN_RE" <<<"$cmd"; then
        printf '%s\n' "$cmd"
        return 0
      fi
      # Scripts the command runs, resolved against the project.
      while IFS= read -r script; do
        # Quoted replacement: bash 5.2+ expands an unquoted & in it.
        script=${script//\$\{CLAUDE_PROJECT_DIR\}/"$project_dir"}
        script=${script//\$CLAUDE_PROJECT_DIR/"$project_dir"}
        [[ "$script" == /* ]] || script="$project_dir/$script"
        if [[ -f "$script" ]] && grep -qE "$TASK_RUN_RE" "$script"; then
          printf '%s\n' "$cmd"
          return 0
        fi
      done < <(tr -d "\"'" <<<"$cmd" | grep -oE '[^[:space:]]+\.(sh|bash)' || true)
    done < <(jq -r '.hooks.Stop[]?.hooks[]?.command // empty' "$f" 2>/dev/null)
  done
  return 1
}

output_text() {
  local platform="$1" project_types_str="$2" results="$3"
  local passed="$4" warnings="$5" failures="$6" missing_required="$7"
  local policy_warn_msg="${8:-}"
  echo "specforge doctor"
  echo "================"
  echo ""
  echo "Platform: $platform"
  if [[ -n "$project_types_str" ]]; then
    echo "Project types: $(echo "$project_types_str" | tr ' ' ', ')"
  else
    echo "Project types: (none detected)"
  fi
  for tier_label in required recommended optional; do
    local tier_tools tier_count
    tier_tools="$(echo "$results" | jq -c --arg t "$tier_label" '[.[] | select(.tier == $t)]')"
    tier_count="$(echo "$tier_tools" | jq 'length')"
    [[ $tier_count -eq 0 ]] && continue
    local header
    header="$(echo "${tier_label:0:1}" | tr '[:lower:]' '[:upper:]')${tier_label:1}"
    echo ""
    echo "$header"
    local j=0
    while [[ $j -lt $tier_count ]]; do
      local t t_name t_status t_version t_hint label
      t="$(echo "$tier_tools" | jq -c ".[$j]")"
      t_name="$(echo "$t" | jq -r '.name')"
      t_status="$(echo "$t" | jq -r '.status')"
      t_version="$(echo "$t" | jq -r '.version // empty')"
      t_hint="$(echo "$t" | jq -r '.install_hint // empty')"
      case "$t_status" in
        pass) label="PASS" ;; warn) label="WARN" ;;
        fail) label="FAIL" ;; *)    label="INFO" ;;
      esac
      if [[ "$t_status" == "pass" ]]; then
        echo "  $label  $t_name $t_version"
      else
        echo "  $label  $t_name -- missing"
        [[ -n "$t_hint" ]] && echo "        Install: $t_hint"
      fi
      j=$((j + 1))
    done
  done
  if [[ -n "$policy_warn_msg" ]]; then
    echo ""
    echo "Checks"
    while IFS= read -r line; do
      echo "  $line"
    done <<<"$policy_warn_msg"
  fi
  echo ""
  echo "Summary: $passed passed, $warnings warning, $failures failure"
  if [[ $failures -eq 0 && -n "$REGISTRY_MISSING" ]]; then
    echo "Status: UNKNOWN (tools not checked)"
  elif [[ $failures -eq 0 ]]; then
    echo "Status: READY"
  else
    echo "Status: NOT READY (missing: $missing_required)"
  fi
}

output_json() {
  local platform="$1" project_types_str="$2" results="$3"
  local passed="$4" warnings="$5" failures="$6"
  local policy_present="${7:-true}"
  local ptypes_json="[]"
  [[ -n "$project_types_str" ]] && ptypes_json="$(echo "$project_types_str" | tr ' ' '\n' | jq -R . | jq -s .)"
  local ready_val="true"
  [[ $failures -gt 0 || -n "$REGISTRY_MISSING" ]] && ready_val="false"
  jq -n --arg platform "$platform" --argjson ptypes "$ptypes_json" \
    --argjson tools "$results" --argjson passed "$passed" \
    --argjson warnings "$warnings" --argjson failures "$failures" \
    --argjson ready "$ready_val" --argjson policy_present "$policy_present" \
    '{platform:$platform,project_types:$ptypes,tools:$tools,
      summary:{passed:$passed,warnings:$warnings,failures:$failures},
      checks:{policy_present:$policy_present},ready:$ready}'
}

main() {
  parse_args "$@"
  # Bootstrap jq check -- always plain text to stderr
  if ! command -v jq >/dev/null 2>&1; then
    echo "ERROR: jq is required but not installed." >&2
    echo "  macOS:  brew install jq" >&2
    echo "  Linux:  sudo apt-get install -y jq" >&2
    exit 1
  fi
  local platform project_types_str
  platform="$(detect_platform)"
  project_types_str="$(detect_project_types "$PROJECT_DIR")"
  local registry='{"tools": []}' tool_count
  if [[ -n "$REGISTRY_MISSING" ]]; then
    echo "WARN: tools not checked: $REGISTRY_MISSING" >&2
  elif [[ ! -f "$REGISTRY_PATH" ]]; then
    echo "Registry not found: $REGISTRY_PATH" >&2; exit 1
  else
    registry="$(cat "$REGISTRY_PATH")"
    [[ "$REGISTRY_PATH" != "$PROJECT_DIR/.cpf/overrides/"* ]] \
      || echo "note: the tools and install hints come from this project's .cpf/overrides/.specify/doctor-registry.json, which hides cpf's own list; compare the two after an upgrade" >&2
  fi
  tool_count="$(echo "$registry" | jq '.tools | length')"
  local results="[]" passed=0 warnings=0 failures=0 missing_required=""
  local i=0
  while [[ $i -lt $tool_count ]]; do
    local tool_json name tier
    tool_json="$(echo "$registry" | jq -c ".tools[$i]")"
    name="$(echo "$tool_json" | jq -r '.name')"
    tier="$(echo "$tool_json" | jq -r '.tier')"
    check_tool "$tool_json" "$platform" "$project_types_str"
    if [[ "$TOOL_STATUS" != "skip" ]]; then
      local entry
      entry="$(jq -n --arg name "$name" --arg tier "$tier" --arg status "$TOOL_STATUS" \
        --arg version "$TOOL_VERSION" --arg hint "$TOOL_INSTALL_HINT" \
        '{name:$name,tier:$tier,status:$status,
          version:(if $version=="" then null else $version end),
          install_hint:(if $hint=="" then null else $hint end)}')"
      results="$(echo "$results" | jq --argjson e "$entry" '. + [$e]')"
      case "$TOOL_STATUS" in
        pass) passed=$((passed + 1)) ;;
        warn) warnings=$((warnings + 1)) ;;
        fail) failures=$((failures + 1))
          [[ -n "$missing_required" ]] && missing_required="$missing_required, $name" || missing_required="$name" ;;
        *) ;;
      esac
    fi
    i=$((i + 1))
  done
  # Policy-presence check (INFRA-017). Hardcoded for now; a future
  # changepoint item generalizes this into a registry-driven file_checks
  # array. Suppressed when run inside the cpf source repo (plugin.json
  # name == cpf) so dogfood runs stay quiet.
  local policy_warn_msg="" policy_present="true" is_cpf_source_repo="false"
  if [[ -f "$PROJECT_DIR/.claude-plugin/plugin.json" ]]; then
    local plugin_name
    plugin_name="$(jq -r '.name // empty' "$PROJECT_DIR/.claude-plugin/plugin.json" 2>/dev/null || true)"
    [[ "$plugin_name" == "cpf" ]] && is_cpf_source_repo="true"
  fi
  if [[ "$is_cpf_source_repo" == "false" && ! -f "$PROJECT_DIR/.cpf/policy.json" ]]; then
    policy_warn_msg="WARN: .cpf/policy.json missing -- run /cpf:specforge init to bootstrap"
    policy_present="false"
    warnings=$((warnings + 1))
  fi
  local dup_hook="" duplicate_task_hook="false"
  if dup_hook="$(detect_duplicate_task_stop_hook "$PROJECT_DIR")"; then
    duplicate_task_hook="true"
    warnings=$((warnings + 1))
    local dup_msg="WARN: a project Stop hook also runs task lint/test ($dup_hook)"
    dup_msg+=$'\n'"  while .cpf/policy.json runs verify-quality with orchestrator task:"
    dup_msg+=$'\n'"  both run on every stop, and concurrent npm ci runs corrupt node_modules."
    dup_msg+=$'\n'"  Retire the project hook, or set hooks.verify-quality.orchestrator to none."
    policy_warn_msg="${policy_warn_msg:+$policy_warn_msg$'\n'}$dup_msg"
  fi
  # Does git run cpf's hooks and the project's own? A hook manager writes its
  # hooks anew on its next install.
  local installer="$PROJECT_DIR/.cpf/scripts/install-hooks.sh" hooks_note="" hooks_active="true"
  if [[ "$is_cpf_source_repo" == "false" && -f "$installer" ]] \
    && grep -q -e '--check' "$installer" && git -C "$PROJECT_DIR" rev-parse --git-dir >/dev/null 2>&1; then
    if ! hooks_note="$(cd "$PROJECT_DIR" && CLAUDE_PROJECT_DIR="$PROJECT_DIR" bash "$installer" --check 2>/dev/null)" \
      && [[ -n "$hooks_note" ]]; then
      hooks_active="false"
      warnings=$((warnings + 1))
      policy_warn_msg="${policy_warn_msg:+$policy_warn_msg$'\n'}WARN: ${hooks_note//$'\n'/$'\n'WARN: }"
    fi
  fi
  # Files that upgrade left as they are because the project has edited them:
  # "<sha256 of the version not taken>  <path>" lines. "review:<path>" is a
  # change the user has said no to: nothing waits there.
  local kept="" kept_json="[]" line
  if [[ -f "$PROJECT_DIR/.cpf/kept-files.txt" ]]; then
    kept="$(awk 'length($1) == 64 && NF > 1 && $2 !~ /^review:/ { sub(/^[^ ]+ +/, ""); sub(/\r$/, ""); print }' "$PROJECT_DIR/.cpf/kept-files.txt")"
  fi
  if [[ -n "$kept" ]]; then
    kept_json="$(jq -R . <<<"$kept" | jq -s .)"
    warnings=$((warnings + 1))
    line="WARN: files with your own changes are still on an older cpf version;"
    line+=$'\n'"  /cpf:specforge upgrade offers to merge the new one:"
    policy_warn_msg="${policy_warn_msg:+$policy_warn_msg$'\n'}$line"$'\n'"    ${kept//$'\n'/$'\n'    }"
  fi
  # Pin compliance (.cpf/runtime/pins.sh): reported, never a doctor failure.
  local pins_sh="$PROJECT_DIR/.cpf/runtime/pins.sh"
  if [[ "$OUTPUT_FORMAT" == "json" ]]; then
    local pins_json="null"
    if [[ -f "$pins_sh" ]]; then
      pins_json="$(CLAUDE_PROJECT_DIR="$PROJECT_DIR" bash "$pins_sh" report --json 2>/dev/null || echo null)"
    fi
    output_json "$platform" "$project_types_str" "$results" "$passed" "$warnings" "$failures" "$policy_present" \
      | jq --argjson p "${pins_json:-null}" --argjson d "$duplicate_task_hook" --argjson h "$hooks_active" --argjson k "$kept_json" \
        --arg r "$REGISTRY_MISSING" \
        '. + {pins: $p} | .checks.tools_not_checked = (if $r == "" then null else $r end) | .checks.duplicate_task_stop_hook = $d | .checks.git_hooks_active = $h | .checks.kept_files = $k'
  else
    output_text "$platform" "$project_types_str" "$results" "$passed" "$warnings" "$failures" "$missing_required" "$policy_warn_msg"
    if [[ -f "$pins_sh" ]]; then
      echo ""
      CLAUDE_PROJECT_DIR="$PROJECT_DIR" bash "$pins_sh" report 2>/dev/null || true
    fi
  fi
  [[ $failures -gt 0 || -n "$REGISTRY_MISSING" ]] && exit 1
  exit 0
}

main "$@"

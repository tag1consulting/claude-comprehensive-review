#!/usr/bin/env bash
#
# model-config.sh — Resolve and manage per-agent model overrides for the
# comprehensive-review skill.
#
# Usage:
#   model-config.sh resolve [--model <agent>=<model> ...]
#   model-config.sh list
#   model-config.sh set <agent> <model> [--user|--repo]     (default: --repo)
#   model-config.sh unset <agent> [--user|--repo]           (default: --repo)
#   model-config.sh validate [file]
#
# Config files (JSON, schema version 1):
#   User:  $HOME/.claude/comprehensive-review/models.json
#   Repo:  .claude/comprehensive-review/models.json  (relative to the current directory)
#   Shape: {"version": 1, "agents": {"security-reviewer": "sonnet"}}
#
# Precedence, lowest to highest: built-in table in SKILL.md < user file <
# repo file < --model flags. This script holds only the overrides. The built-in
# defaults stay in SKILL.md, which is the single source of truth for them.
#
# Output:
#   resolve prints one JSON object on stdout. It has one key for each overridden
#   agent: {"<agent>": {"model": "<model>", "source": "user|repo|flag"}}.
#   It prints "{}" when there are no overrides. resolve never fails a review:
#   a bad entry, a bad file or a missing jq gives a warning on stderr and the
#   bad part is ignored. set, unset and validate exit non-zero on bad input.

set -euo pipefail

# Keep these two lists in step with the model table in SKILL.md and with the
# "model" enum of the Agent tool. tests/orchestration_contracts.bats checks the
# agent list against SKILL.md.
ALLOWED_MODELS=(opus sonnet haiku fable)
ALLOWED_AGENTS=(
  pr-summarizer code-reviewer architecture-reviewer security-reviewer
  blind-hunter edge-case-hunter silent-failure-hunter pr-test-analyzer
  comment-analyzer type-design-analyzer adversarial-general issue-linker
)

USER_FILE="${HOME}/.claude/comprehensive-review/models.json"
REPO_FILE=".claude/comprehensive-review/models.json"

warn() { echo "WARNING: $*" >&2; }
die() { echo "Error: $*" >&2; exit 1; }

in_list() {
  local needle="$1" item
  shift
  for item in "$@"; do
    [[ "$item" == "$needle" ]] && return 0
  done
  return 1
}

usage() {
  sed -n '3,15p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
}

# Print the overrides of one config file as a JSON object, one key for each
# valid agent. Bad entries and bad files give a warning and are skipped.
layer_json() {
  local file="$1" source="$2" out="{}" agent model

  [[ -f "$file" ]] || { echo "{}"; return 0; }

  if ! jq -e 'type == "object" and (.agents | type == "object")' "$file" >/dev/null 2>&1; then
    warn "${file}: not valid JSON of the form {\"version\":1,\"agents\":{...}}. Ignoring this file."
    echo "{}"
    return 0
  fi
  if ! jq -e '(.version // 1) == 1' "$file" >/dev/null 2>&1; then
    warn "${file}: unsupported version (expected 1). Ignoring this file."
    echo "{}"
    return 0
  fi

  while IFS=$'\t' read -r agent model; do
    if ! in_list "$agent" "${ALLOWED_AGENTS[@]}"; then
      warn "${file}: unknown agent '${agent}'. Ignoring this entry."
      continue
    fi
    if ! in_list "$model" "${ALLOWED_MODELS[@]}"; then
      warn "${file}: invalid model '${model}' for '${agent}' (allowed: ${ALLOWED_MODELS[*]}). Ignoring this entry."
      continue
    fi
    out=$(jq -c --arg a "$agent" --arg m "$model" --arg s "$source" \
      '. + {($a): {model: $m, source: $s}}' <<<"$out")
  done < <(jq -r '.agents | to_entries[] | [(.key | if . == "" then "(empty)" else . end), (.value | tostring)] | @tsv' "$file")

  echo "$out"
}

cmd_resolve() {
  local merged flags="{}" spec agent model

  if ! command -v jq >/dev/null 2>&1; then
    warn "jq not installed. Model overrides ignored."
    echo "{}"
    return 0
  fi

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --model)
        [[ $# -ge 2 ]] || { warn "--model needs a value of the form <agent>=<model>. Ignoring."; shift; continue; }
        spec="$2"
        shift 2
        if [[ "$spec" != *=* ]]; then
          warn "--model '${spec}': expected <agent>=<model>. Ignoring this entry."
          continue
        fi
        agent="${spec%%=*}"
        model="${spec#*=}"
        if ! in_list "$agent" "${ALLOWED_AGENTS[@]}"; then
          warn "--model: unknown agent '${agent}'. Ignoring this entry."
          continue
        fi
        if ! in_list "$model" "${ALLOWED_MODELS[@]}"; then
          warn "--model: invalid model '${model}' for '${agent}' (allowed: ${ALLOWED_MODELS[*]}). Ignoring this entry."
          continue
        fi
        flags=$(jq -c --arg a "$agent" --arg m "$model" '. + {($a): {model: $m, source: "flag"}}' <<<"$flags")
        ;;
      *)
        warn "Unknown argument '$1' to resolve. Ignoring."
        shift
        ;;
    esac
  done

  # Later objects win on a key clash, so the order is user, repo, flag.
  merged=$(jq -cs 'add' <(layer_json "$USER_FILE" user) <(layer_json "$REPO_FILE" repo) <(echo "$flags"))
  echo "$merged"
}

cmd_list() {
  local resolved
  command -v jq >/dev/null 2>&1 || die "jq is required."
  resolved=$(cmd_resolve)
  if [[ "$resolved" == "{}" ]]; then
    echo "No model overrides set."
    return 0
  fi
  jq -r 'to_entries[] | "\(.key)\t\(.value.model)\t\(.value.source)"' <<<"$resolved" | sort
}

target_file() {
  case "${1:-}" in
    ""|--repo) echo "$REPO_FILE" ;;
    --user) echo "$USER_FILE" ;;
    *) die "unknown scope '$1' (use --user or --repo)." ;;
  esac
}

# Write JSON to a file through a temp file in the same directory, so a failed
# write never leaves a half-written config.
write_atomic() {
  local file="$1" content="$2" tmp
  mkdir -p "$(dirname "$file")"
  tmp=$(mktemp "$(dirname "$file")/.models.XXXXXX")
  if ! printf '%s\n' "$content" >"$tmp"; then
    rm -f "$tmp"
    die "could not write ${file}."
  fi
  mv "$tmp" "$file"
}

# Read a config file for set and unset. A missing file reads as an empty config.
# A file that exists but is not valid is an error: set and unset never
# overwrite a file they cannot understand.
read_for_edit() {
  local file="$1"
  if [[ ! -f "$file" ]]; then
    echo '{"version":1,"agents":{}}'
    return 0
  fi
  jq -e 'type == "object" and (.agents | type == "object")' "$file" >/dev/null 2>&1 \
    || die "${file} is not valid. Fix it or run '$0 validate ${file}'. Nothing was changed."
  jq -c '.version = 1' "$file"
}

cmd_set() {
  local agent="${1:-}" model="${2:-}" scope="${3:-}" file content
  [[ -n "$agent" && -n "$model" ]] || { usage; die "set needs <agent> and <model>."; }
  command -v jq >/dev/null 2>&1 || die "jq is required."
  in_list "$agent" "${ALLOWED_AGENTS[@]}" || die "unknown agent '${agent}'. Allowed: ${ALLOWED_AGENTS[*]}"
  in_list "$model" "${ALLOWED_MODELS[@]}" || die "invalid model '${model}'. Allowed: ${ALLOWED_MODELS[*]}"
  file=$(target_file "$scope")
  content=$(read_for_edit "$file")
  content=$(jq --arg a "$agent" --arg m "$model" '.agents[$a] = $m' <<<"$content")
  write_atomic "$file" "$content"
  echo "Set ${agent}=${model} in ${file}"
}

cmd_unset() {
  local agent="${1:-}" scope="${2:-}" file content
  [[ -n "$agent" ]] || { usage; die "unset needs <agent>."; }
  command -v jq >/dev/null 2>&1 || die "jq is required."
  in_list "$agent" "${ALLOWED_AGENTS[@]}" || die "unknown agent '${agent}'. Allowed: ${ALLOWED_AGENTS[*]}"
  file=$(target_file "$scope")
  if [[ ! -f "$file" ]]; then
    echo "Nothing to unset: ${file} does not exist."
    return 0
  fi
  content=$(read_for_edit "$file")
  if ! jq -e --arg a "$agent" '.agents | has($a)' <<<"$content" >/dev/null; then
    echo "Nothing to unset: ${agent} is not set in ${file}."
    return 0
  fi
  content=$(jq --arg a "$agent" 'del(.agents[$a])' <<<"$content")
  write_atomic "$file" "$content"
  echo "Unset ${agent} in ${file}"
}

# Strict check of one file. Prints each problem and returns the problem count.
check_file() {
  local file="$1" problems=0 agent model

  if ! jq -e 'type == "object" and (.agents | type == "object")' "$file" >/dev/null 2>&1; then
    echo "${file}: not valid JSON of the form {\"version\":1,\"agents\":{...}}" >&2
    return 1
  fi
  if ! jq -e '(.version // 1) == 1' "$file" >/dev/null 2>&1; then
    echo "${file}: unsupported version (expected 1)" >&2
    return 1
  fi
  while IFS=$'\t' read -r agent model; do
    if ! in_list "$agent" "${ALLOWED_AGENTS[@]}"; then
      echo "${file}: unknown agent '${agent}'" >&2
      problems=$((problems + 1))
    elif ! in_list "$model" "${ALLOWED_MODELS[@]}"; then
      echo "${file}: invalid model '${model}' for '${agent}' (allowed: ${ALLOWED_MODELS[*]})" >&2
      problems=$((problems + 1))
    fi
  done < <(jq -r '.agents | to_entries[] | [(.key | if . == "" then "(empty)" else . end), (.value | tostring)] | @tsv' "$file")
  [[ "$problems" -eq 0 ]]
}

cmd_validate() {
  local failed=0 file checked=0
  command -v jq >/dev/null 2>&1 || die "jq is required."
  if [[ $# -ge 1 ]]; then
    [[ -f "$1" ]] || die "${1} does not exist."
    check_file "$1" || failed=1
    checked=1
  else
    for file in "$USER_FILE" "$REPO_FILE"; do
      [[ -f "$file" ]] || continue
      checked=$((checked + 1))
      check_file "$file" || failed=1
    done
  fi
  if [[ "$failed" -ne 0 ]]; then
    return 1
  fi
  echo "OK: ${checked} file(s) checked."
}

main() {
  local sub="${1:-}"
  [[ $# -gt 0 ]] && shift
  case "$sub" in
    resolve) cmd_resolve "$@" ;;
    list) cmd_list "$@" ;;
    set) cmd_set "$@" ;;
    unset) cmd_unset "$@" ;;
    validate) cmd_validate "$@" ;;
    -h|--help|help) usage ;;
    *) usage; exit 2 ;;
  esac
}

main "$@"

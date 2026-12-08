#!/usr/bin/env bash
#
# model-config.sh — Resolve and manage per-agent model overrides for the
# comprehensive-review skill.
#
# Usage:
#   model-config.sh resolve [--model <agent>=<model> ...]
#   model-config.sh list
#   model-config.sh set <target> <model> [--user|--repo]    (default: --repo)
#   model-config.sh unset <target> [--user|--repo]          (default: --repo)
#   model-config.sh validate [file]
#
# <target> is an agent name, "--group <name>" (review or support) or "--default".
#
# Config files (JSON, schema version 1):
#   User:  $HOME/.claude/comprehensive-review/models.json
#   Repo:  <repo root>/.claude/comprehensive-review/models.json
#          (the root from "git rev-parse --show-toplevel", else the current directory)
#   Shape: {"version": 1, "default": "sonnet",
#           "groups": {"review": "fable", "support": "opus"},
#           "agents": {"security-reviewer": "opus"}}
#   All of "default", "groups" and "agents" are optional.
#   Groups: review = the 10 review agents, support = pr-summarizer and issue-linker.
#
# Precedence: the built-in table in SKILL.md is the lowest. For one agent, a
# more specific entry beats a less specific one, in any file: agent > group >
# default. So a repo "default" never replaces an entry for one agent in the user
# file. When two entries are equally specific, the later source wins: user file
# < repo file < --model flag. This script holds only the overrides. The built-in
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
# "model" enum of the Agent tool. tests/model_config.bats checks the
# agent list against SKILL.md.
ALLOWED_MODELS=(opus sonnet haiku fable)
ALLOWED_AGENTS=(
  pr-summarizer code-reviewer architecture-reviewer security-reviewer
  blind-hunter edge-case-hunter silent-failure-hunter pr-test-analyzer
  comment-analyzer type-design-analyzer adversarial-general issue-linker
)

# Groups for the "groups" key. Keep these in step with ALLOWED_AGENTS and with
# the roster in SKILL.md. tests/model_config.bats checks that
# the two groups together hold every agent exactly once.
ALLOWED_GROUPS=(review support)
GROUP_REVIEW=(
  code-reviewer architecture-reviewer security-reviewer blind-hunter
  edge-case-hunter silent-failure-hunter pr-test-analyzer comment-analyzer
  type-design-analyzer adversarial-general
)
GROUP_SUPPORT=(pr-summarizer issue-linker)

# Shape check shared by every command. "agents" and "groups" are optional,
# but when present each must be an object.
VALID_SHAPE='type == "object"
  and ((has("agents") | not) or (.agents | type == "object"))
  and ((has("groups") | not) or (.groups | type == "object"))'
SHAPE_HINT='{"version":1,"default":"<model>","groups":{...},"agents":{...}}'

# The repo file lives at the repo root, so it is found from any subdirectory.
# Outside a git repo the current directory stands in for the root. Step 4c of
# SKILL.md runs this script from the reviewer's own checkout, never from the
# worktree of a PR under review.
repo_root() { git rev-parse --show-toplevel 2>/dev/null || pwd; }

USER_FILE="${HOME}/.claude/comprehensive-review/models.json"
REPO_FILE="$(repo_root)/.claude/comprehensive-review/models.json"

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
  sed -n '3,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
}

# Print one TSV line for each entry of a config file: kind, key, model. The
# order is default, then groups, then agents, which is the order of precedence
# (later lines win). An empty key reads "(empty)" so that read keeps the columns.
file_entries() {
  jq -r '
    def k: if . == "" then "(empty)" else . end;
    ( if has("default") then ["default", "default", (.default | tostring)] else empty end ),
    ( (.groups // {}) | to_entries[] | ["group", (.key | k), (.value | tostring)] ),
    ( (.agents // {}) | to_entries[] | ["agent", (.key | k), (.value | tostring)] )
    | @tsv' "$1"
}

# Print the agents an entry applies to, one for each line. Returns 1 when the
# agent or group name is not known.
entry_agents() {
  local kind="$1" key="$2"
  case "$kind" in
    default) printf '%s\n' "${ALLOWED_AGENTS[@]}" ;;
    group)
      case "$key" in
        review) printf '%s\n' "${GROUP_REVIEW[@]}" ;;
        support) printf '%s\n' "${GROUP_SUPPORT[@]}" ;;
        *) return 1 ;;
      esac
      ;;
    *) in_list "$key" "${ALLOWED_AGENTS[@]}" && printf '%s\n' "$key" ;;
  esac
}

# The specificity of an entry: default 0, group 1, agent 2.
entry_rank() {
  case "$1" in
    default) echo 0 ;;
    group) echo 1 ;;
    *) echo 2 ;;
  esac
}

# The words that name an entry in a message.
entry_label() {
  if [[ "$1" == "group" ]]; then echo "group '$2'"; else echo "'$2'"; fi
}

# Print the overrides of one config file as a JSON object, one key for each
# agent: {"model", "source", "rank"}. The rank is the specificity of the entry
# (default 0, group 1, agent 2). The entries are applied in the order default,
# group, agent. Bad entries and bad files give a warning and are skipped.
layer_json() {
  local file="$1" source="$2" out="{}" kind key model targets merged_out

  [[ -f "$file" ]] || { echo "{}"; return 0; }

  if ! jq -e "$VALID_SHAPE" "$file" >/dev/null 2>&1; then
    warn "${file}: not valid JSON of the form ${SHAPE_HINT}. Ignoring this file."
    echo "{}"
    return 0
  fi
  if ! jq -e '(.version // 1) == 1' "$file" >/dev/null 2>&1; then
    warn "${file}: unsupported version (expected 1). Ignoring this file."
    echo "{}"
    return 0
  fi

  while IFS=$'\t' read -r kind key model; do
    if ! targets=$(entry_agents "$kind" "$key"); then
      warn "${file}: unknown ${kind} '${key}'. Ignoring this entry."
      continue
    fi
    if ! in_list "$model" "${ALLOWED_MODELS[@]}"; then
      warn "${file}: invalid model '${model}' for $(entry_label "$kind" "$key") (allowed: ${ALLOWED_MODELS[*]}). Ignoring this entry."
      continue
    fi
    if ! merged_out=$(jq -c --arg t "$targets" --arg m "$model" --arg s "$source" \
      --argjson r "$(entry_rank "$kind")" \
      '. + ([$t | split("\n")[] | select(length > 0) | {(.): {model: $m, source: $s, rank: $r}}] | add)' <<<"$out"); then
      warn "${file}: could not merge the entry for $(entry_label "$kind" "$key"). Ignoring this entry."
      continue
    fi
    out="$merged_out"
  done < <(file_entries "$file")

  echo "$out"
}

cmd_resolve() {
  local merged flags="{}" spec agent model user_layer repo_layer

  if ! command -v jq >/dev/null 2>&1; then
    warn "jq not installed. Model overrides ignored."
    echo "{}"
    return 0
  fi

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --model)
        if [[ $# -lt 2 ]]; then
          warn "--model needs a value of the form <agent>=<model>. Ignoring."
          shift
          continue
        fi
        if [[ "$2" == --* ]]; then
          warn "--model needs a value of the form <agent>=<model>, but the next argument is '$2'. Ignoring --model."
          shift
          continue
        fi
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
        flags=$(jq -c --arg a "$agent" --arg m "$model" '. + {($a): {model: $m, source: "flag", rank: 2}}' <<<"$flags")
        ;;
      *)
        warn "Unknown argument '$1' to resolve. Ignoring."
        shift
        ;;
    esac
  done

  # For each agent the most specific entry wins. On a tie in rank the later
  # object wins, so the order of the sources is user, repo, flag.
  # Each layer goes into a variable first. A failure inside a process
  # substitution would not reach this shell and would drop the layer silently.
  user_layer=$(layer_json "$USER_FILE" user) \
    || { warn "${USER_FILE}: could not be read. Ignoring this file."; user_layer="{}"; }
  repo_layer=$(layer_json "$REPO_FILE" repo) \
    || { warn "${REPO_FILE}: could not be read. Ignoring this file."; repo_layer="{}"; }
  merged=$(printf '%s\n%s\n%s\n' "$user_layer" "$repo_layer" "$flags" | jq -cs '
    reduce .[] as $layer ({};
      reduce ($layer | to_entries[]) as $e (.;
        if (has($e.key) | not) or $e.value.rank >= .[$e.key].rank
        then .[$e.key] = $e.value else . end))
    | map_values({model, source})')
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

# Read the target of set or unset from the arguments: an agent name,
# "--group <name>" or "--default". It sets TARGET_KIND, TARGET_KEY and
# TARGET_SHIFT (how many arguments the target used). An unknown name is an error.
parse_target() {
  TARGET_SHIFT=1
  case "${1:-}" in
    --default) TARGET_KIND=default TARGET_KEY=default ;;
    --group) TARGET_KIND=group TARGET_KEY="${2:-}" TARGET_SHIFT=2 ;;
    *) TARGET_KIND=agent TARGET_KEY="${1:-}" ;;
  esac
  [[ -n "$TARGET_KEY" ]] || return 1
  case "$TARGET_KIND" in
    group) in_list "$TARGET_KEY" "${ALLOWED_GROUPS[@]}" || die "unknown group '${TARGET_KEY}'. Allowed: ${ALLOWED_GROUPS[*]}" ;;
    agent) in_list "$TARGET_KEY" "${ALLOWED_AGENTS[@]}" || die "unknown agent '${TARGET_KEY}'. Allowed: ${ALLOWED_AGENTS[*]}" ;;
  esac
}

# Write JSON to a file through a temp file in the same directory, so a failed
# write never leaves a half-written config.
write_atomic() {
  local file="$1" content="$2" tmp mode
  mkdir -p "$(dirname "$file")"
  tmp=$(mktemp "$(dirname "$file")/.models.XXXXXX")
  if ! printf '%s\n' "$content" >"$tmp"; then
    rm -f "$tmp"
    die "could not write ${file}."
  fi
  # mktemp makes a file with mode 0600. Give the new file the mode of the file
  # it replaces, or the mode that the umask allows for a new file. The stat
  # option differs between GNU (-c %a) and BSD or macOS (-f %Lp). -L follows a
  # link. The mode is masked with 0664, so the new file is never world-writable
  # and never keeps an execute or setuid bit.
  mode=$(stat -L -c %a "$file" 2>/dev/null || stat -L -f %Lp "$file" 2>/dev/null || true)
  if [[ -n "$mode" ]]; then
    mode=$(printf '%o' $((0$mode & 0664)))
  else
    mode=$(printf '%o' $((0666 & ~$(umask))))
  fi
  chmod "$mode" "$tmp" 2>/dev/null || warn "could not set the mode of ${file}."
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
  [[ ! -L "$file" ]] \
    || die "${file} is a symbolic link. set and unset would replace it with a regular file and leave its target as it was. Edit the target by hand or remove the link. Nothing was changed."
  jq -e "($VALID_SHAPE) and ((.version // 1) == 1)" "$file" >/dev/null 2>&1 \
    || die "${file} is not valid or has an unsupported version (expected 1). Fix it or run '$0 validate ${file}'. Nothing was changed."
  jq -c '.version = 1' "$file"
}

# The jq path of the current target, for set and unset.
target_path() {
  case "$TARGET_KIND" in
    default) echo '.default' ;;
    group) echo '.groups[$k]' ;;
    *) echo '.agents[$k]' ;;
  esac
}

cmd_set() {
  local model scope file content path
  parse_target "$@" || { usage; die "set needs a target (an agent, --group <name> or --default) and a <model>."; }
  # parse_target returned 0, so the target and its name (if any) are present.
  [[ $# -gt "$TARGET_SHIFT" ]] || die "set needs a <model> after the target. Allowed: ${ALLOWED_MODELS[*]}"
  shift "$TARGET_SHIFT"
  model="$1" scope="${2:-}"
  command -v jq >/dev/null 2>&1 || die "jq is required."
  in_list "$model" "${ALLOWED_MODELS[@]}" || die "invalid model '${model}'. Allowed: ${ALLOWED_MODELS[*]}"
  file=$(target_file "$scope")
  content=$(read_for_edit "$file")
  path=$(target_path)
  content=$(jq --arg k "$TARGET_KEY" --arg m "$model" "${path} = \$m" <<<"$content")
  write_atomic "$file" "$content"
  echo "Set ${TARGET_KEY}=${model} in ${file}"
}

cmd_unset() {
  local scope file content path
  parse_target "$@" || { usage; die "unset needs a target (an agent, --group <name> or --default)."; }
  [[ $# -ge "$TARGET_SHIFT" ]] || die "unset needs a target (an agent, --group <name> or --default)."
  shift "$TARGET_SHIFT"
  scope="${1:-}"
  command -v jq >/dev/null 2>&1 || die "jq is required."
  file=$(target_file "$scope")
  if [[ ! -f "$file" ]]; then
    echo "Nothing to unset: ${file} does not exist."
    return 0
  fi
  content=$(read_for_edit "$file")
  path=$(target_path)
  if ! jq -e --arg k "$TARGET_KEY" "${path} != null" <<<"$content" >/dev/null; then
    echo "Nothing to unset: ${TARGET_KEY} is not set in ${file}."
    return 0
  fi
  content=$(jq --arg k "$TARGET_KEY" "del(${path})" <<<"$content")
  write_atomic "$file" "$content"
  echo "Unset ${TARGET_KEY} in ${file}"
}

# Strict check of one file. Prints each problem and returns the problem count.
check_file() {
  local file="$1" problems=0 kind key model

  if ! jq -e "$VALID_SHAPE" "$file" >/dev/null 2>&1; then
    echo "${file}: not valid JSON of the form ${SHAPE_HINT}" >&2
    return 1
  fi
  if ! jq -e '(.version // 1) == 1' "$file" >/dev/null 2>&1; then
    echo "${file}: unsupported version (expected 1)" >&2
    return 1
  fi
  while IFS=$'\t' read -r kind key model; do
    if ! entry_agents "$kind" "$key" >/dev/null; then
      echo "${file}: unknown ${kind} '${key}'" >&2
      problems=$((problems + 1))
    elif ! in_list "$model" "${ALLOWED_MODELS[@]}"; then
      echo "${file}: invalid model '${model}' for $(entry_label "$kind" "$key") (allowed: ${ALLOWED_MODELS[*]})" >&2
      problems=$((problems + 1))
    fi
  done < <(file_entries "$file")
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

#!/usr/bin/env bats
# Tests for model-config.sh (per-agent model overrides, issue #172).
# Each test runs in a temporary HOME and a temporary repo directory, so the
# real user config is never read or written.

bats_require_minimum_version 1.5.0

setup() {
  command -v jq >/dev/null 2>&1 || skip "jq not available"
  load test_helper
  SCRIPT="${SCRIPTS_DIR}/model-config.sh"
  WORK=$(mktemp -d)
  export HOME="$WORK/home"
  mkdir -p "$HOME" "$WORK/repo"
  cd "$WORK/repo"
  USER_FILE="$HOME/.claude/comprehensive-review/models.json"
  REPO_FILE="$WORK/repo/.claude/comprehensive-review/models.json"
}

teardown() {
  rm -rf "$WORK"
}

write_repo() {
  mkdir -p "$(dirname "$REPO_FILE")"
  printf '%s\n' "$1" >"$REPO_FILE"
}

write_user() {
  mkdir -p "$(dirname "$USER_FILE")"
  printf '%s\n' "$1" >"$USER_FILE"
}

@test "resolve: no config and no flags prints an empty object" {
  run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  [ "$output" = "{}" ]
  [ -z "$stderr" ]
}

@test "resolve: user file entry is reported with source user" {
  write_user '{"version":1,"agents":{"security-reviewer":"sonnet"}}'
  run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.["security-reviewer"] == {model: "sonnet", source: "user"}' >/dev/null
  echo "$output" | jq -e 'length == 1' >/dev/null
}

@test "resolve: repo file beats user file" {
  write_user '{"version":1,"agents":{"security-reviewer":"sonnet","blind-hunter":"haiku"}}'
  write_repo '{"version":1,"agents":{"security-reviewer":"opus"}}'
  run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.["security-reviewer"] == {model: "opus", source: "repo"}' >/dev/null
  echo "$output" | jq -e '.["blind-hunter"] == {model: "haiku", source: "user"}' >/dev/null
}

@test "resolve: --model flag beats repo and user files" {
  write_user '{"version":1,"agents":{"code-reviewer":"haiku"}}'
  write_repo '{"version":1,"agents":{"code-reviewer":"sonnet"}}'
  run --separate-stderr "$SCRIPT" resolve --model code-reviewer=fable
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.["code-reviewer"] == {model: "fable", source: "flag"}' >/dev/null
}

@test "resolve: a repeated --model for one agent keeps the last value" {
  run --separate-stderr "$SCRIPT" resolve --model code-reviewer=haiku --model code-reviewer=opus
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.["code-reviewer"].model == "opus"' >/dev/null
}

@test "resolve: all four allowed models are accepted" {
  run --separate-stderr "$SCRIPT" resolve --model pr-summarizer=opus --model code-reviewer=sonnet --model issue-linker=haiku --model blind-hunter=fable
  [ "$status" -eq 0 ]
  echo "$output" | jq -e 'length == 4' >/dev/null
  [ -z "$stderr" ]
}

@test "resolve: unknown agent in a file warns and is ignored" {
  write_repo '{"version":1,"agents":{"not-an-agent":"opus","code-reviewer":"haiku"}}'
  run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"unknown agent 'not-an-agent'"* ]]
  echo "$output" | jq -e 'length == 1 and .["code-reviewer"].model == "haiku"' >/dev/null
}

@test "resolve: invalid model in a file warns and is ignored" {
  write_repo '{"version":1,"agents":{"code-reviewer":"gpt-4"}}'
  run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"invalid model 'gpt-4' for 'code-reviewer'"* ]]
  [ "$output" = "{}" ]
}

@test "resolve: a non-string model value is ignored with a warning" {
  write_repo '{"version":1,"agents":{"code-reviewer":5}}'
  run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"invalid model"* ]]
  [ "$output" = "{}" ]
}

@test "resolve: an empty agent name is reported as (empty), not as the model" {
  write_repo '{"version":1,"agents":{"":"haiku","code-reviewer":"sonnet"}}'
  run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"unknown agent '(empty)'"* ]]
  [[ "$stderr" != *"unknown agent 'haiku'"* ]]
  echo "$output" | jq -e 'length == 1 and .["code-reviewer"].model == "sonnet"' >/dev/null
}

@test "resolve: an object or array model value gives a clean invalid-model warning" {
  write_repo '{"version":1,"agents":{"code-reviewer":{"a":"b"},"blind-hunter":["opus"],"issue-linker":"haiku"}}'
  run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"invalid model '{\"a\":\"b\"}' for 'code-reviewer'"* ]]
  [[ "$stderr" == *"invalid model '[\"opus\"]' for 'blind-hunter'"* ]]
  echo "$output" | jq -e 'length == 1 and .["issue-linker"].model == "haiku"' >/dev/null
}

@test "resolve: an agent name with a newline or tab does not disturb the other entries" {
  write_repo '{"version":1,"agents":{"a\nb":"opus","c\td":"opus","code-reviewer":"haiku"}}'
  run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"unknown agent 'a\\nb'"* ]]
  [[ "$stderr" == *"unknown agent 'c\\td'"* ]]
  echo "$output" | jq -e 'length == 1 and .["code-reviewer"].model == "haiku"' >/dev/null
}

@test "validate: an empty agent name is reported as (empty)" {
  write_repo '{"version":1,"agents":{"":"haiku"}}'
  run --separate-stderr "$SCRIPT" validate
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"unknown agent '(empty)'"* ]]
}

@test "resolve: bad flag entries warn and are ignored" {
  run --separate-stderr "$SCRIPT" resolve --model nope=opus --model code-reviewer=gpt --model junk
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"unknown agent 'nope'"* ]]
  [[ "$stderr" == *"invalid model 'gpt'"* ]]
  [[ "$stderr" == *"expected <agent>=<model>"* ]]
  [ "$output" = "{}" ]
}

@test "resolve: --model with no value warns and does not fail" {
  run --separate-stderr "$SCRIPT" resolve --model
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"--model needs a value"* ]]
  [ "$output" = "{}" ]
}

@test "resolve: malformed JSON file warns and is ignored, the other file still loads" {
  write_repo '{bad'
  write_user '{"version":1,"agents":{"blind-hunter":"haiku"}}'
  run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"models.json: not valid JSON"* ]]
  echo "$output" | jq -e 'length == 1 and .["blind-hunter"].source == "user"' >/dev/null
}

@test "resolve: unsupported version warns and ignores the file" {
  write_repo '{"version":2,"agents":{"code-reviewer":"haiku"}}'
  run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"unsupported version"* ]]
  [ "$output" = "{}" ]
}

@test "resolve: a file with no version field is accepted as version 1" {
  write_repo '{"agents":{"code-reviewer":"haiku"}}'
  run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.["code-reviewer"].model == "haiku"' >/dev/null
}

@test "resolve: jq missing warns on stderr, prints {} and exits 0" {
  PATH="$(path_without jq)" run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"jq not installed"* ]]
  [ "$output" = "{}" ]
}

@test "set: creates the repo file by default with version 1" {
  run "$SCRIPT" set security-reviewer haiku
  [ "$status" -eq 0 ]
  jq -e '.version == 1 and .agents["security-reviewer"] == "haiku"' "$REPO_FILE" >/dev/null
  [ ! -e "$USER_FILE" ]
}

@test "set --user writes the user file" {
  run "$SCRIPT" set blind-hunter fable --user
  [ "$status" -eq 0 ]
  jq -e '.agents["blind-hunter"] == "fable"' "$USER_FILE" >/dev/null
  [ ! -e "$REPO_FILE" ]
}

@test "set: keeps other entries and replaces an existing one" {
  write_repo '{"version":1,"agents":{"code-reviewer":"haiku","blind-hunter":"sonnet"}}'
  run "$SCRIPT" set code-reviewer opus
  [ "$status" -eq 0 ]
  jq -e '.agents == {"code-reviewer":"opus","blind-hunter":"sonnet"}' "$REPO_FILE" >/dev/null
}

@test "set: rejects an unknown agent and writes nothing" {
  run --separate-stderr "$SCRIPT" set foo opus
  [ "$status" -ne 0 ]
  [[ "$stderr" == *"unknown agent 'foo'"* ]]
  [ ! -e "$REPO_FILE" ]
}

@test "set: rejects an invalid model and writes nothing" {
  run --separate-stderr "$SCRIPT" set code-reviewer gpt
  [ "$status" -ne 0 ]
  [[ "$stderr" == *"invalid model 'gpt'"* ]]
  [ ! -e "$REPO_FILE" ]
}

@test "set: rejects an unknown scope" {
  run --separate-stderr "$SCRIPT" set code-reviewer opus --global
  [ "$status" -ne 0 ]
  [[ "$stderr" == *"unknown scope"* ]]
}

@test "set: refuses to overwrite a file that is not valid JSON" {
  write_repo '{bad'
  run --separate-stderr "$SCRIPT" set code-reviewer opus
  [ "$status" -ne 0 ]
  [[ "$stderr" == *"Nothing was changed"* ]]
  [ "$(cat "$REPO_FILE")" = "{bad" ]
}

@test "set: leaves no temp file behind" {
  run "$SCRIPT" set code-reviewer opus
  [ "$status" -eq 0 ]
  [ -z "$(find "$(dirname "$REPO_FILE")" -name '.models.*')" ]
}

@test "unset: removes one entry and keeps the rest" {
  write_repo '{"version":1,"agents":{"code-reviewer":"haiku","blind-hunter":"sonnet"}}'
  run "$SCRIPT" unset code-reviewer
  [ "$status" -eq 0 ]
  jq -e '.agents == {"blind-hunter":"sonnet"}' "$REPO_FILE" >/dev/null
}

@test "unset: an agent that is not set reports nothing to unset" {
  write_repo '{"version":1,"agents":{"blind-hunter":"sonnet"}}'
  run "$SCRIPT" unset code-reviewer
  [ "$status" -eq 0 ]
  [[ "$output" == *"Nothing to unset"* ]]
  jq -e '.agents == {"blind-hunter":"sonnet"}' "$REPO_FILE" >/dev/null
}

@test "unset: a missing file reports nothing to unset and creates no file" {
  run "$SCRIPT" unset code-reviewer --user
  [ "$status" -eq 0 ]
  [[ "$output" == *"Nothing to unset"* ]]
  [ ! -e "$USER_FILE" ]
}

@test "unset: rejects an unknown agent" {
  run --separate-stderr "$SCRIPT" unset foo
  [ "$status" -ne 0 ]
  [[ "$stderr" == *"unknown agent 'foo'"* ]]
}

@test "list: prints agent, model and source, sorted" {
  write_user '{"version":1,"agents":{"blind-hunter":"haiku"}}'
  write_repo '{"version":1,"agents":{"architecture-reviewer":"sonnet"}}'
  run --separate-stderr "$SCRIPT" list
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = $'architecture-reviewer\tsonnet\trepo' ]
  [ "${lines[1]}" = $'blind-hunter\thaiku\tuser' ]
}

@test "list: with no overrides says so" {
  run "$SCRIPT" list
  [ "$status" -eq 0 ]
  [ "$output" = "No model overrides set." ]
}

@test "validate: passes when no config files exist" {
  run "$SCRIPT" validate
  [ "$status" -eq 0 ]
  [[ "$output" == "OK: 0 file(s) checked."* ]]
}

@test "validate: passes on valid user and repo files" {
  write_user '{"version":1,"agents":{"blind-hunter":"haiku"}}'
  write_repo '{"version":1,"agents":{"code-reviewer":"opus"}}'
  run "$SCRIPT" validate
  [ "$status" -eq 0 ]
  [[ "$output" == "OK: 2 file(s) checked."* ]]
}

@test "validate: fails on an unknown agent and on an invalid model" {
  write_repo '{"version":1,"agents":{"x":"opus","code-reviewer":"gpt"}}'
  run --separate-stderr "$SCRIPT" validate
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"unknown agent 'x'"* ]]
  [[ "$stderr" == *"invalid model 'gpt'"* ]]
}

@test "validate: fails on malformed JSON" {
  write_repo '{bad'
  run --separate-stderr "$SCRIPT" validate
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"not valid JSON"* ]]
}

@test "validate <file>: checks the named file and fails when it is missing" {
  run --separate-stderr "$SCRIPT" validate "$WORK/missing.json"
  [ "$status" -ne 0 ]
  [[ "$stderr" == *"does not exist"* ]]
}

# --- Repo root (the repo file is found from any subdirectory) ---

@test "resolve: the repo file is found from a subdirectory of the repo" {
  git init -q "$WORK/repo"
  write_repo '{"version":1,"agents":{"blind-hunter":"haiku"}}'
  mkdir -p "$WORK/repo/sub/deeper"
  cd "$WORK/repo/sub/deeper"
  run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.["blind-hunter"] == {model: "haiku", source: "repo"}' >/dev/null
}

@test "set: from a subdirectory of the repo it writes the file at the repo root" {
  git init -q "$WORK/repo"
  mkdir -p "$WORK/repo/sub"
  cd "$WORK/repo/sub"
  run --separate-stderr "$SCRIPT" set blind-hunter haiku
  [ "$status" -eq 0 ]
  [ -f "$REPO_FILE" ]
  [ ! -e "$WORK/repo/sub/.claude" ]
  jq -e '.agents["blind-hunter"] == "haiku"' "$REPO_FILE" >/dev/null
}

@test "resolve: outside a git repo the repo file is read from the current directory" {
  write_repo '{"version":1,"agents":{"blind-hunter":"haiku"}}'
  run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.["blind-hunter"].source == "repo"' >/dev/null
}

# --- default and groups ---

@test "resolve: default covers all 12 agents" {
  write_repo '{"version":1,"default":"sonnet"}'
  run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  [ -z "$stderr" ]
  echo "$output" | jq -e 'length == 12 and all(.[]; . == {model: "sonnet", source: "repo"})' >/dev/null
}

@test "resolve: the groups hold every agent exactly once (10 review, 2 support)" {
  write_user '{"version":1,"groups":{"review":"fable","support":"opus"}}'
  run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  [ -z "$stderr" ]
  echo "$output" | jq -e 'length == 12' >/dev/null
  echo "$output" | jq -e '[.[] | select(.model == "fable")] | length == 10' >/dev/null
  echo "$output" | jq -e '[.[] | select(.model == "opus")] | length == 2' >/dev/null
  echo "$output" | jq -e '.["pr-summarizer"].model == "opus" and .["issue-linker"].model == "opus"' >/dev/null
  echo "$output" | jq -e '.["adversarial-general"].model == "fable" and .["code-reviewer"].model == "fable"' >/dev/null
}

@test "resolve: in one file an agent beats a group and a group beats default" {
  write_repo '{"version":1,"default":"haiku","groups":{"review":"sonnet"},"agents":{"security-reviewer":"opus"}}'
  run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.["security-reviewer"].model == "opus"' >/dev/null
  echo "$output" | jq -e '.["blind-hunter"].model == "sonnet"' >/dev/null
  echo "$output" | jq -e '.["issue-linker"].model == "haiku"' >/dev/null
}

@test "resolve: a repo default does not replace a user entry for one agent" {
  write_user '{"version":1,"agents":{"security-reviewer":"opus"}}'
  write_repo '{"version":1,"default":"haiku"}'
  run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.["security-reviewer"] == {model: "opus", source: "user"}' >/dev/null
  echo "$output" | jq -e '.["blind-hunter"] == {model: "haiku", source: "repo"}' >/dev/null
  echo "$output" | jq -e 'length == 12' >/dev/null
}

@test "resolve: a repo default does not replace a user group, and fills the agents the group does not cover" {
  write_user '{"version":1,"groups":{"review":"fable"}}'
  write_repo '{"version":1,"default":"sonnet"}'
  run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.["code-reviewer"] == {model: "fable", source: "user"}' >/dev/null
  echo "$output" | jq -e '.["pr-summarizer"] == {model: "sonnet", source: "repo"}' >/dev/null
}

@test "resolve: a repo group does not replace a user entry for one agent" {
  write_user '{"version":1,"agents":{"security-reviewer":"opus"}}'
  write_repo '{"version":1,"groups":{"review":"haiku"}}'
  run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.["security-reviewer"] == {model: "opus", source: "user"}' >/dev/null
  echo "$output" | jq -e '.["blind-hunter"] == {model: "haiku", source: "repo"}' >/dev/null
}

@test "resolve: a repo group beats a user default, and a repo entry for one agent beats a user group" {
  write_user '{"version":1,"default":"sonnet","groups":{"review":"fable"}}'
  write_repo '{"version":1,"groups":{"support":"haiku"},"agents":{"code-reviewer":"opus"}}'
  run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.["issue-linker"] == {model: "haiku", source: "repo"}' >/dev/null
  echo "$output" | jq -e '.["code-reviewer"] == {model: "opus", source: "repo"}' >/dev/null
  echo "$output" | jq -e '.["blind-hunter"] == {model: "fable", source: "user"}' >/dev/null
}

@test "resolve: equally specific entries go to the later source (repo group beats user group)" {
  write_user '{"version":1,"default":"haiku","groups":{"review":"fable"}}'
  write_repo '{"version":1,"default":"sonnet","groups":{"review":"opus"}}'
  run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.["blind-hunter"] == {model: "opus", source: "repo"}' >/dev/null
  echo "$output" | jq -e '.["issue-linker"] == {model: "sonnet", source: "repo"}' >/dev/null
}

@test "resolve: the --model flag beats a repo default and a repo group" {
  write_repo '{"version":1,"default":"haiku","groups":{"review":"sonnet"}}'
  run --separate-stderr "$SCRIPT" resolve --model code-reviewer=opus
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.["code-reviewer"] == {model: "opus", source: "flag"}' >/dev/null
  echo "$output" | jq -e '.["blind-hunter"] == {model: "sonnet", source: "repo"}' >/dev/null
}

@test "resolve: an unknown group and a bad default model warn, the other entries still apply" {
  write_repo '{"version":1,"default":"gpt","groups":{"nope":"opus","support":"haiku"},"agents":{"blind-hunter":"sonnet"}}'
  run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"unknown group 'nope'"* ]]
  [[ "$stderr" == *"invalid model 'gpt' for 'default'"* ]]
  echo "$output" | jq -e 'length == 3' >/dev/null
  echo "$output" | jq -e '.["pr-summarizer"].model == "haiku" and .["blind-hunter"].model == "sonnet"' >/dev/null
}

@test "resolve: a bad model for a group names the group" {
  write_repo '{"version":1,"groups":{"review":"gpt"}}'
  run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"invalid model 'gpt' for group 'review'"* ]]
  [ "$output" = "{}" ]
}

@test "resolve: groups must be an object" {
  write_repo '{"version":1,"groups":["review"]}'
  run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"not valid JSON"* ]]
  [ "$output" = "{}" ]
}

@test "set and unset: --default and --group write and remove the right keys" {
  run --separate-stderr "$SCRIPT" set --default sonnet
  [ "$status" -eq 0 ]
  run --separate-stderr "$SCRIPT" set --group review fable --repo
  [ "$status" -eq 0 ]
  jq -e '.default == "sonnet" and .groups.review == "fable" and .version == 1' "$REPO_FILE" >/dev/null
  run --separate-stderr "$SCRIPT" unset --group review
  [ "$status" -eq 0 ]
  jq -e '.default == "sonnet" and (.groups | has("review") | not)' "$REPO_FILE" >/dev/null
  run --separate-stderr "$SCRIPT" unset --default
  [ "$status" -eq 0 ]
  jq -e 'has("default") | not' "$REPO_FILE" >/dev/null
  run --separate-stderr "$SCRIPT" unset --default
  [ "$status" -eq 0 ]
  [[ "$output" == *"Nothing to unset"* ]]
}

@test "set: --group with an unknown group, or with no name, exits 1 and writes nothing" {
  run --separate-stderr "$SCRIPT" set --group nope opus
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"unknown group 'nope'"* ]]
  run --separate-stderr "$SCRIPT" set --group
  [ "$status" -eq 1 ]
  run --separate-stderr "$SCRIPT" set --default
  [ "$status" -eq 1 ]
  run --separate-stderr "$SCRIPT" set --default gpt
  [ "$status" -eq 1 ]
  [ ! -e "$REPO_FILE" ]
}

@test "validate: flags an unknown group and a bad default model" {
  write_repo '{"version":1,"default":"gpt","groups":{"nope":"opus"}}'
  run --separate-stderr "$SCRIPT" validate
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"unknown group 'nope'"* ]]
  [[ "$stderr" == *"invalid model 'gpt' for 'default'"* ]]
}

@test "validate: a file with only default and groups is valid" {
  write_repo '{"version":1,"default":"sonnet","groups":{"review":"fable"}}'
  run --separate-stderr "$SCRIPT" validate
  [ "$status" -eq 0 ]
}

@test "the two groups together hold every allowed agent exactly once" {
  want=$(sed -n '/^ALLOWED_AGENTS=(/,/^)/p' "$SCRIPT" | grep -v -E 'ALLOWED_AGENTS|^\)' | tr -s ' ' '\n' | grep -v '^$' | sort)
  review=$(sed -n '/^GROUP_REVIEW=(/,/^)/p' "$SCRIPT" | grep -v -E 'GROUP_REVIEW|^\)')
  support=$(grep -E '^GROUP_SUPPORT=\(' "$SCRIPT" | sed -E 's/.*\((.*)\).*/\1/')
  got=$(printf '%s\n%s\n' "$review" "$support" | tr -s ' ' '\n' | grep -v '^$' | sort)
  [ -n "$want" ]
  [ -n "$review" ]
  [ -n "$support" ]
  [ "$want" = "$got" ]
}

@test "set and unset: a file with an unsupported version is refused and left unchanged" {
  write_repo '{"version":2,"agents":{"code-reviewer":"opus"}}'
  before=$(cat "$REPO_FILE")
  run --separate-stderr "$SCRIPT" set blind-hunter haiku
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"unsupported version"* ]]
  [ "$(cat "$REPO_FILE")" = "$before" ]
  run --separate-stderr "$SCRIPT" unset code-reviewer
  [ "$status" -eq 1 ]
  [ "$(cat "$REPO_FILE")" = "$before" ]
}

@test "set: a target with no model names the missing model" {
  run --separate-stderr "$SCRIPT" set --default
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"set needs a <model> after the target"* ]]
  run --separate-stderr "$SCRIPT" set --group
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"set needs a target"* ]]
  run --separate-stderr "$SCRIPT" set --group review
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"set needs a <model> after the target"* ]]
  run --separate-stderr "$SCRIPT" set blind-hunter
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"set needs a <model> after the target"* ]]
  [ ! -e "$REPO_FILE" ]
}

@test "set --default <model> --user: the scope follows the target" {
  run --separate-stderr "$SCRIPT" set --default opus --user
  [ "$status" -eq 0 ]
  jq -e '.default == "opus"' "$USER_FILE" >/dev/null
  [ ! -e "$REPO_FILE" ]
}

@test "resolve: a --model whose value is another flag warns once and the next pair still applies" {
  run --separate-stderr "$SCRIPT" resolve --model --model code-reviewer=haiku
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"--model needs a value"* ]]
  [[ "$stderr" != *"Unknown argument"* ]]
  echo "$output" | jq -e '.["code-reviewer"] == {model: "haiku", source: "flag"}' >/dev/null
}

@test "set: a file that is replaced keeps its mode" {
  write_repo '{"version":1,"agents":{}}'
  chmod 640 "$REPO_FILE"
  run --separate-stderr "$SCRIPT" set code-reviewer haiku
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$REPO_FILE" 2>/dev/null || stat -f %Lp "$REPO_FILE")" = "640" ]
  run --separate-stderr "$SCRIPT" unset code-reviewer
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$REPO_FILE" 2>/dev/null || stat -f %Lp "$REPO_FILE")" = "640" ]
}

@test "set: a new file gets the mode that the umask allows" {
  umask 022
  run --separate-stderr "$SCRIPT" set code-reviewer haiku
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$REPO_FILE" 2>/dev/null || stat -f %Lp "$REPO_FILE")" = "644" ]
}

@test "resolve: a failed jq merge names the entry and does not drop the other entries" {
  write_repo '{"version":1,"agents":{"code-reviewer":"haiku"}}'
  real_jq=$(command -v jq)
  mkdir -p "$WORK/shim"
  # The shim fails only for the merge call of layer_json (it passes --argjson).
  printf '#!/usr/bin/env bash\nfor a in "$@"; do [[ "$a" == "--argjson" ]] && { echo boom >&2; exit 5; }; done\nexec %s "$@"\n' "$real_jq" >"$WORK/shim/jq"
  chmod +x "$WORK/shim/jq"
  PATH="$WORK/shim:$PATH" run --separate-stderr "$SCRIPT" resolve --model blind-hunter=sonnet
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"could not merge the entry for 'code-reviewer'"* ]]
  echo "$output" | jq -e '.["blind-hunter"] == {model: "sonnet", source: "flag"} and (has("code-reviewer") | not)' >/dev/null
}

@test "resolve: a --model followed by an unknown flag names that flag" {
  run --separate-stderr "$SCRIPT" resolve --model --x=haiku
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"the next argument is '--x=haiku'"* ]]
  [ "$output" = "{}" ]
}

@test "set: a symbolic link is refused, and the link and its target stay as they were" {
  mkdir -p "$WORK/dot" "$(dirname "$REPO_FILE")"
  printf '%s\n' '{"version":1,"agents":{}}' >"$WORK/dot/models.json"
  chmod 600 "$WORK/dot/models.json"
  ln -s "$WORK/dot/models.json" "$REPO_FILE"
  before=$(cat "$WORK/dot/models.json")
  run --separate-stderr "$SCRIPT" set code-reviewer haiku
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"symbolic link"* ]]
  [ -L "$REPO_FILE" ]
  [ "$(cat "$WORK/dot/models.json")" = "$before" ]
  run --separate-stderr "$SCRIPT" unset code-reviewer
  [ "$status" -eq 1 ]
  [ -L "$REPO_FILE" ]
}

@test "resolve: a symbolic link to a valid file is still read" {
  mkdir -p "$WORK/dot" "$(dirname "$REPO_FILE")"
  printf '%s\n' '{"version":1,"agents":{"blind-hunter":"haiku"}}' >"$WORK/dot/models.json"
  ln -s "$WORK/dot/models.json" "$REPO_FILE"
  run --separate-stderr "$SCRIPT" resolve
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.["blind-hunter"].model == "haiku"' >/dev/null
}

@test "set: a replaced file is never left world-writable, even when it was" {
  write_repo '{"version":1,"agents":{}}'
  chmod 666 "$REPO_FILE"
  run --separate-stderr "$SCRIPT" set code-reviewer haiku
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$REPO_FILE" 2>/dev/null || stat -f %Lp "$REPO_FILE")" = "664" ]
}

@test "usage: an unknown subcommand exits 2" {
  run --separate-stderr "$SCRIPT" bogus
  [ "$status" -eq 2 ]
}

@test "the allowed agent list matches the agents named in SKILL.md" {
  skill="${BATS_TEST_DIRNAME}/../skills/comprehensive-review/SKILL.md"
  want=$(grep -oE '^\| [a-z-]+ \| `(comprehensive-review|pr-review-toolkit):[a-z-]+`' "$skill" | grep -oE ':[a-z-]+`' | tr -d ':`' | sort)
  got=$(sed -n '/^ALLOWED_AGENTS=(/,/^)/p' "$SCRIPT" | grep -v -E 'ALLOWED_AGENTS|^\)' | tr -s ' ' '\n' | grep -v '^$' | sort)
  [ -n "$want" ]
  [ "$want" = "$got" ]
}

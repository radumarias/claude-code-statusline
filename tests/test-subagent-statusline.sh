#!/usr/bin/env bash
# Test suite for subagent-statusline-command.sh.
#
# Pipes JSON task envelopes through the subagent script and asserts on the
# emitted JSON lines (one per task). Tests cover status glyphs, token-count
# formatting, name truncation, edge cases (missing fields, empty tasks, bad
# JSON), and the install.sh subagentStatusLine merge.
#
# Run:  ./tests/test-subagent-statusline.sh   (or via ../run-tests.sh)
# Exit: 0 if every assertion passes, 1 otherwise.
#
# Requires: bash 4.2+, jq. No build, no cargo.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
SCRIPT="$ROOT/subagent-statusline-command.sh"
INSTALL="$ROOT/install.sh"

command -v jq >/dev/null || { echo "FATAL: jq is required to run these tests" >&2; exit 2; }
[ -r "$SCRIPT" ]         || { echo "FATAL: $SCRIPT not found" >&2; exit 2; }

# ── Tiny assert harness ──────────────────────────────────────────────
PASS=0; FAIL=0
FAILED_NAMES=()

_ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
_bad() { FAIL=$((FAIL+1)); FAILED_NAMES+=("$1"); printf '  FAIL %s\n' "$1"; }

assert_eq() {
  if [ "$2" = "$3" ]; then _ok "$1"
  else _bad "$1"; printf '         expected: [%s]\n         actual:   [%s]\n' "$2" "$3"; fi
}
assert_contains() {
  if [[ "$2" == *"$3"* ]]; then _ok "$1"
  else _bad "$1"; printf '         missing substring: [%s]\n         in:                [%s]\n' "$3" "$2"; fi
}
assert_not_contains() {
  if [[ "$2" != *"$3"* ]]; then _ok "$1"
  else _bad "$1"; printf '         unexpected substring: [%s]\n         in:                   [%s]\n' "$3" "$2"; fi
}
assert_true() {
  local name="$1"; shift
  if "$@" >/dev/null 2>&1; then _ok "$name"; else _bad "$name"; fi
}

# ── Helpers ──────────────────────────────────────────────────────────
# Strip SGR escapes so content assertions read as visible text.
strip_sgr() { sed $'s/\033\\[[0-9;]*m//g'; }

# Run the subagent script with a JSON string as stdin.
# Returns the raw stdout (may be multi-line for multiple tasks).
run_subagent() { printf '%s' "$1" | bash "$SCRIPT"; }

# Run and strip ANSI from the complete output.
run_plain() { run_subagent "$1" | strip_sgr; }

# Extract a field from the first output JSON line via jq.
first_field() { run_subagent "$1" | head -1 | jq -r "$2" 2>/dev/null; }

# ── Basic output structure ────────────────────────────────────────────
echo "== output structure: valid JSON lines with id and content =="

single='{"columns":80,"tasks":[{"id":"t1","name":"do-work","status":"running","tokenCount":500}]}'
assert_true "single task outputs valid JSON" bash -c "printf '%s' '$single' | bash '$SCRIPT' | jq -e . >/dev/null"
assert_eq   "single task id field"   "t1"      "$(first_field "$single" '.id')"
assert_true "single task content non-empty" \
  bash -c "printf '%s' '$single' | bash '$SCRIPT' | head -1 | jq -r '.content' | grep -q ."

# Two tasks -> two lines.
two='{"columns":80,"tasks":[{"id":"t1","name":"task-one","status":"running"},{"id":"t2","name":"task-two","status":"completed"}]}'
assert_eq "two tasks produce two lines" "2" \
  "$(run_subagent "$two" | wc -l | tr -d ' ')"

# Each line must be independently valid JSON.
assert_true "each output line is valid JSON" \
  bash -c "printf '%s' '$two' | bash '$SCRIPT' | while IFS= read -r ln; do printf '%s' \"\$ln\" | jq -e . >/dev/null || exit 1; done"

echo "== status glyph color-coding =="
env_run='{"columns":80,"tasks":[{"id":"t1","name":"work","status":"running"}]}'
env_done='{"columns":80,"tasks":[{"id":"t1","name":"work","status":"completed"}]}'
env_fail='{"columns":80,"tasks":[{"id":"t1","name":"work","status":"failed"}]}'
env_pause='{"columns":80,"tasks":[{"id":"t1","name":"work","status":"paused"}]}'
env_other='{"columns":80,"tasks":[{"id":"t1","name":"work","status":"unknown"}]}'

# Green (92) for running.
assert_contains "running: green color code"    "$(run_subagent "$env_run")"   "[92m"
# Dim (2m) for completed.
assert_contains "completed: dim code"          "$(run_subagent "$env_done")"  "[2m"
# Bright red (91) for failed.
assert_contains "failed: red color code"       "$(run_subagent "$env_fail")"  "[91m"
# Yellow (93) for paused.
assert_contains "paused: yellow color code"    "$(run_subagent "$env_pause")" "[93m"
# Dim grey (90) for unknown.
assert_contains "unknown: dim-grey color code" "$(run_subagent "$env_other")" "[90m"

echo "== status glyph visible chars =="
assert_contains "running glyph is circle"    "$(run_plain "$env_run")"   "●"
assert_contains "completed glyph is check"   "$(run_plain "$env_done")"  "✓"
assert_contains "failed glyph is cross"      "$(run_plain "$env_fail")"  "✗"
assert_contains "paused glyph is pause icon" "$(run_plain "$env_pause")" "⏸"
assert_contains "unknown glyph is dot"       "$(run_plain "$env_other")" "·"

echo "== task label rendering =="
lbl='{"columns":80,"tasks":[{"id":"t1","label":"my-label","name":"my-name","status":"running"}]}'
no_lbl='{"columns":80,"tasks":[{"id":"t1","name":"my-name","status":"running"}]}'
no_nm='{"columns":80,"tasks":[{"id":"t1","status":"running"}]}'

assert_contains "label preferred over name"     "$(run_plain "$lbl")"    "my-label"
assert_not_contains "name hidden when label set" "$(run_plain "$lbl")"   "my-name"
assert_contains "name used when no label"        "$(run_plain "$no_lbl")" "my-name"
assert_contains "fallback to 'task' when no label or name" "$(run_plain "$no_nm")" "task"

echo "== token count formatting =="
tok0='{"columns":80,"tasks":[{"id":"t1","name":"t","status":"running","tokenCount":0}]}'
tok999='{"columns":80,"tasks":[{"id":"t1","name":"t","status":"running","tokenCount":999}]}'
tok1k='{"columns":80,"tasks":[{"id":"t1","name":"t","status":"running","tokenCount":1000}]}'
tok15k='{"columns":80,"tasks":[{"id":"t1","name":"t","status":"running","tokenCount":1500}]}'
tok1m='{"columns":80,"tasks":[{"id":"t1","name":"t","status":"running","tokenCount":1000000}]}'
tok25m='{"columns":80,"tasks":[{"id":"t1","name":"t","status":"running","tokenCount":2500000}]}'
tok_null='{"columns":80,"tasks":[{"id":"t1","name":"t","status":"running"}]}'
tok_str='{"columns":80,"tasks":[{"id":"t1","name":"t","status":"running","tokenCount":"abc"}]}'

assert_not_contains "zero tokenCount suppressed"    "$(run_plain "$tok0")"    "k"
assert_contains     "999 displayed raw (no suffix)" "$(run_plain "$tok999")"  "999"
assert_not_contains "999 has no k suffix"           "$(run_plain "$tok999")"  "k"
assert_contains     "1000 displayed as 1k"          "$(run_plain "$tok1k")"   "1k"
assert_contains     "1500 displayed as 1.5k"        "$(run_plain "$tok15k")"  "1.5k"
assert_contains     "1M displayed as 1M"            "$(run_plain "$tok1m")"   "1M"
assert_contains     "2.5M displayed as 2.5M"        "$(run_plain "$tok25m")"  "2.5M"
assert_not_contains "absent tokenCount: no segment" "$(run_plain "$tok_null")" "k"
assert_not_contains "string tokenCount: no segment" "$(run_plain "$tok_str")" "k"
# Token count uses cyan (96).
assert_contains "token count colored cyan (96)" "$(run_subagent "$tok15k")" "[96m"

echo "== columns / name truncation =="
long_name='{"columns":80,"tasks":[{"id":"t1","name":"this-is-a-very-long-task-name-that-exceeds-forty-characters","status":"running"}]}'
narrow='{"columns":20,"tasks":[{"id":"t1","name":"longname","status":"running"}]}'

content_long="$(run_plain "$long_name" | head -1 | jq -r '.content' | strip_sgr)"
assert_true "long name truncated to <=40 chars" \
  bash -c '[ ${#1} -le 44 ]' _ "$content_long"

# Narrow terminal: name truncated to cols-12, capped at 8 minimum.
narrow_content="$(run_plain "$narrow" | head -1 | jq -r '.content')"
assert_contains "narrow terminal still shows something" "$narrow_content" "lon"

echo "== edge cases =="
# Empty tasks array -> no output lines.
empty='{"columns":80,"tasks":[]}'
assert_eq "empty tasks: no output" "" "$(run_subagent "$empty")"

# Missing tasks key -> no output lines.
no_tasks='{"columns":80}'
assert_eq "missing tasks key: no output" "" "$(run_subagent "$no_tasks")"

# Task without id is silently skipped.
no_id='{"columns":80,"tasks":[{"name":"unnamed","status":"running"}]}'
assert_eq "task without id is skipped" "" "$(run_subagent "$no_id")"

# Task with empty-string id is skipped.
empty_id='{"columns":80,"tasks":[{"id":"","name":"t","status":"running"}]}'
assert_eq "task with empty id is skipped" "" "$(run_subagent "$empty_id")"

# Missing status -> grey dot (default), no crash.
no_status='{"columns":80,"tasks":[{"id":"t1","name":"t"}]}'
no_status_out="$(run_subagent "$no_status")"
assert_true "missing status: valid JSON output" \
  bash -c "printf '%s' '$no_status_out' | jq -e . >/dev/null"
assert_eq   "missing status: id preserved" "t1" \
  "$(printf '%s' "$no_status_out" | jq -r '.id')"

echo "== malformed input: no crash, no stderr, exit 0 =="
for bad_in in "" "not-json" "null" "42" '"string"'; do
  exit_code=0
  err_out=""
  err_out="$(printf '%s' "$bad_in" | bash "$SCRIPT" 2>&1 >/dev/null)" || exit_code=$?
  assert_eq  "malformed '$bad_in' exits 0"         "0"  "$exit_code"
  assert_eq  "malformed '$bad_in' no stderr"        ""   "$err_out"
done

echo "== install.sh subagentStatusLine merge sanity (isolated; never touches ~/.claude) =="
if [ -r "$INSTALL" ]; then
  merge_tmp="$(mktemp -d)"
  settings="$merge_tmp/settings.json"
  printf '%s' '{"theme":"dark","statusLine":{"type":"command","command":"OLD"}}' > "$settings"

  # Reproduce install.sh subagent merge in isolation.
  sub_blk=$(jq -n --arg cmd "bash ~/.claude/subagent-statusline-command.sh" \
    '{type:"command", command:$cmd}')
  tmpf=$(mktemp)
  jq --argjson sl "$sub_blk" '.subagentStatusLine = $sl' "$settings" > "$tmpf" \
    && mv "$tmpf" "$settings"

  assert_eq "merge preserves unrelated key (theme)"      "dark" "$(jq -r '.theme' "$settings")"
  assert_eq "merge preserves statusLine"                  "OLD"  "$(jq -r '.statusLine.command' "$settings")"
  assert_eq "merge adds subagentStatusLine type"         "command" "$(jq -r '.subagentStatusLine.type' "$settings")"
  assert_eq "merge adds subagentStatusLine command" \
    "bash ~/.claude/subagent-statusline-command.sh" \
    "$(jq -r '.subagentStatusLine.command' "$settings")"
  assert_true "merged settings is valid JSON" jq -e . "$settings"
  rm -rf "$merge_tmp"
else
  _bad "install.sh present"; printf '         %s not found\n' "$INSTALL"
fi

# ── Summary ──────────────────────────────────────────────────────────
echo
echo "──────────────────────────────────────────"
printf 'RESULT: %d passed, %d failed\n' "$PASS" "$FAIL"
if [ "$FAIL" -ne 0 ]; then
  printf 'Failed: %s\n' "${FAILED_NAMES[*]}"
  exit 1
fi
exit 0

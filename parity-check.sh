#!/usr/bin/env bash
# Verify the native binary (native/) renders byte-identically to the bash
# script across a battery of envelopes. Builds the binary if needed.
# Exits non-zero on any mismatch.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SH="$HERE/statusline-command.sh"
# Override with BIN=<path> to check a different artifact (e.g. the musl build).
BIN="${BIN:-$HERE/native/target/release/claude-statusline}"

command -v jq >/dev/null   || { echo "need jq"; exit 1; }
command -v cargo >/dev/null || { echo "need cargo"; exit 1; }
if [ ! -x "$BIN" ]; then
  # Build to match $BIN. A BIN like .../target/<triple>/release/claude-statusline
  # implies a cross-target build (e.g. the musl artifact); derive --target from the
  # path so the documented `BIN=…/x86_64-unknown-linux-musl/… ./parity-check.sh`
  # workflow builds the right thing instead of the default host/glibc binary.
  tgt=""
  case "$BIN" in
    */target/*/release/*) triple="${BIN#*/target/}"; tgt="--target ${triple%%/release/*}" ;;
  esac
  ( cd "$HERE" && cargo build --release --manifest-path native/Cargo.toml $tgt >/dev/null )
fi
[ -x "$BIN" ] || { echo "error: $BIN not found after build" >&2; exit 1; }

# Guardrail: the native binary must be statically linked — having no dynamic
# linker at startup is its core performance property. Fail loudly if a build ever
# regresses to dynamic linking (e.g. crt-static lost / built from the wrong CWD).
if command -v file >/dev/null && file -b "$BIN" | grep -qi 'dynamically linked'; then
  echo "FAIL: $BIN is dynamically linked (expected statically linked)." >&2
  echo "  Fix: build from the repo root so .cargo/config.toml (+crt-static) applies." >&2
  exit 1
fi

now=$(date +%s); pass=0; fail=0
# Default-path cases: CLAUDE_STATUSLINE_FIELDS explicitly empty so both front-ends
# take the hardcoded path (immune to an inherited env var).
check() { # <label> <json>
  local a b
  a=$(printf '%s' "$2" | CLAUDE_STATUSLINE_THROTTLE=0 CLAUDE_STATUSLINE_FIELDS= bash "$SH")
  b=$(printf '%s' "$2" | CLAUDE_STATUSLINE_FIELDS= "$BIN")
  if [ "$a" = "$b" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "MISMATCH: $1"
    echo "  script: [$(printf '%s' "$a" | cat -v)]"
    echo "  binary: [$(printf '%s' "$b" | cat -v)]"
  fi
}
# Template-engine cases: same template through both front-ends.
checkt() { # <label> <template> <json>
  local a b
  a=$(printf '%s' "$3" | CLAUDE_STATUSLINE_THROTTLE=0 CLAUDE_STATUSLINE_FIELDS="$2" bash "$SH")
  b=$(printf '%s' "$3" | CLAUDE_STATUSLINE_FIELDS="$2" "$BIN")
  if [ "$a" = "$b" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "MISMATCH(tpl): $1"
    echo "  script: [$(printf '%s' "$a" | cat -v)]"
    echo "  binary: [$(printf '%s' "$b" | cat -v)]"
  fi
}

check "full"        '{"model":{"display_name":"Claude Opus 4.8"},"workspace":{"current_dir":"/home/me/proj"},"context_window":{"used_percentage":42},"cost":{"total_cost_usd":11.55,"total_duration_ms":4560000},"rate_limits":{"five_hour":{"used_percentage":85,"resets_at":'"$((now+5400))"'},"seven_day":{"used_percentage":10}},"effort":{"level":"high"}}'
check "week-reset"  '{"model":{"display_name":"Opus"},"rate_limits":{"seven_day":{"used_percentage":10,"resets_at":'"$((now+300000))"'}}}'
check "minimal"     '{"model":{"display_name":"Sonnet"},"context_window":{"used_percentage":3}}'
check "empty"       '{}'
check "no-effort"   '{"model":{"display_name":"Claude Haiku 4.5"},"workspace":{"current_dir":"/a/b/c"},"context_window":{"used_percentage":50}}'
check "sonnet"      '{"model":{"display_name":"Opus"},"context_window":{"used_percentage":7},"rate_limits":{"five_hour":{"used_percentage":31,"resets_at":'"$((now+200))"'},"seven_day":{"used_percentage":10},"seven_day_sonnet":{"used_percentage":0}}}'
check "ctx0"        '{"model":{"display_name":"Opus"},"context_window":{"used_percentage":0}}'
check "ctx100"      '{"model":{"display_name":"Opus"},"context_window":{"used_percentage":100}}'
check "pct-float"   '{"model":{"display_name":"Opus"},"context_window":{"used_percentage":42.9},"cost":{"total_cost_usd":0.08,"total_duration_ms":7000}}'
check "reset-past"  '{"model":{"display_name":"Opus"},"rate_limits":{"five_hour":{"used_percentage":20,"resets_at":'"$((now-100))"'}}}'
check "reset-min"   '{"model":{"display_name":"Opus"},"rate_limits":{"five_hour":{"used_percentage":20,"resets_at":'"$((now+90))"'}}}'
check "dur-hr"      '{"model":{"display_name":"Opus"},"cost":{"total_duration_ms":7380000}}'
check "unknown-mdl" '{"model":{"display_name":"GPT-Foo Bar"},"context_window":{"used_percentage":12}}'
check "nested-cw"   '{"model":{"display_name":"Opus"},"context_window":{"current_usage":{"input_tokens":5},"used_percentage":63},"rate_limits":{"five_hour":{"used_percentage":77,"resets_at":'"$((now+3700))"'}}}'
check "no-model"    '{"context_window":{"used_percentage":5}}'

# ── Template engine: the same custom templates must render identically ──
_full='{"model":{"display_name":"Claude Opus 4.8"},"workspace":{"current_dir":"/home/me/proj"},"context_window":{"used_percentage":42},"cost":{"total_cost_usd":11.55,"total_duration_ms":4560000},"rate_limits":{"five_hour":{"used_percentage":85,"resets_at":'"$((now+5400))"'},"seven_day":{"used_percentage":10,"resets_at":'"$((now+300000))"'}},"effort":{"level":"high"}}'
checkt "tpl-min"      '{json.model.display_name:short} {json.cost.total_cost_usd:usd}' "$_full"
checkt "tpl-colors"   '{red}{json.effort.level}{reset} {fg256:208}x{reset} {rgb:1,2,3}y{reset} {#abcdef}z{reset} {bg_blue}b{reset} {bold}o{reset}' "$_full"
checkt "tpl-bars"     '{json.context_window.used_percentage:bar} {json.rate_limits.five_hour.used_percentage:bar} {json.rate_limits.seven_day.used_percentage:pct}' "$_full"
checkt "tpl-sep-on"   'a {sep} b' '{}'
checkt "tpl-sep-off"  '{json.nope.field} {sep} b' '{}'
checkt "tpl-collapse" 'a {json.nope.field} b' '{}'
checkt "tpl-group"    'x{?json.context_window.used_percentage} ctx {json.context_window.used_percentage:bar}{/}{?json.nope.x} hidden{/} y' "$_full"
checkt "tpl-rawfield" '+{json.cost.total_lines_added}/-{json.cost.total_lines_removed}' '{"cost":{"total_lines_added":156,"total_lines_removed":23}}'
checkt "tpl-multiline" '{json.model.display_name:short}\n{json.effort.level}' "$_full"
checkt "tpl-escapes"  '\e[1mA\e[0m \033[2mB\033[0m \x1b[3mC\x1b[0m ❤' '{}'
checkt "tpl-countdown" '{json.rate_limits.five_hour.resets_at:countdown}{json.rate_limits.seven_day.resets_at:countdown}' "$_full"
# The default template, forced through the engine (trailing space dodges the
# exact-match short-circuit), must still match between front-ends.
_dt=$(sed -n "s/^DEFAULT_TEMPLATE='\(.*\)'\$/\1/p" "$SH")
checkt "tpl-default"  "$_dt " "$_full"

echo "PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ]

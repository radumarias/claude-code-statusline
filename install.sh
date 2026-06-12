#!/usr/bin/env bash
# Installer for the Claude Code status line.
#
# What it does:
#   1. Installs the bash script to ~/.claude/statusline-command.sh (always —
#      it's the portable default and the fallback).
#   2. With --native (or NATIVE=1): also builds the Rust binary and points
#      Claude Code at it instead (faster + less RAM; see README "Native fast
#      path"). Requires cargo; falls back to the script if it's missing.
#   3. Merges the `statusLine` block into ~/.claude/settings.json (creating it
#      if missing, backing it up first, preserving every other key).
#
# Safe to re-run. Requires: bash 4.2+, jq. --native also needs cargo.
#
# Usage:
#   ./install.sh                      # script, idle refresh 60s
#   ./install.sh --native             # build + use the native binary
#   ./install.sh --subagent           # also install the subagent status line
#   REFRESH_INTERVAL=300 ./install.sh
set -euo pipefail

REFRESH_INTERVAL="${REFRESH_INTERVAL:-60}"
NATIVE="${NATIVE:-0}"
SUBAGENT="${SUBAGENT:-0}"
# Flags are order-independent: --native and/or --subagent.
for arg in "$@"; do
  case "$arg" in
    --native)   NATIVE=1;;
    --subagent) SUBAGENT=1;;
  esac
done

CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_SRC="$HERE/statusline-command.sh"
SCRIPT_DST="$CLAUDE_DIR/statusline-command.sh"
SUBAGENT_SRC="$HERE/subagent-statusline-command.sh"
SUBAGENT_DST="$CLAUDE_DIR/subagent-statusline-command.sh"
BIN_DST="$CLAUDE_DIR/claude-statusline"
SETTINGS="$CLAUDE_DIR/settings.json"

command -v jq >/dev/null || { echo "error: jq is required (install it first)." >&2; exit 1; }
[ -f "$SCRIPT_SRC" ] || { echo "error: $SCRIPT_SRC not found." >&2; exit 1; }
mkdir -p "$CLAUDE_DIR"

echo "→ installing script to $SCRIPT_DST"
cp "$SCRIPT_SRC" "$SCRIPT_DST"
chmod +x "$SCRIPT_DST"

# Opt-in: the subagent status line styles each row of the agent panel to match
# the main line. It is always a bash script (no native mirror yet) and only
# installed/merged when requested with --subagent (or SUBAGENT=1).
if [ "$SUBAGENT" = 1 ]; then
  [ -f "$SUBAGENT_SRC" ] || { echo "error: $SUBAGENT_SRC not found." >&2; exit 1; }
  echo "→ installing subagent script to $SUBAGENT_DST"
  cp "$SUBAGENT_SRC" "$SUBAGENT_DST"
  chmod +x "$SUBAGENT_DST"
fi

# Default: Claude Code runs the script.
command_str="bash ~/.claude/statusline-command.sh"

if [ "$NATIVE" = 1 ]; then
  if command -v cargo >/dev/null; then
    # Prefer the musl static target when it's installed AND the host is x86_64-Linux:
    # ~2.5x smaller binary and far fewer startup relocations than static glibc →
    # measurably faster spawn. The host check matters because the musl target can be
    # installed on a non-x86_64-Linux box (any dev who once cross-built for Linux) —
    # without it, macOS aborts the build mid-install and aarch64-Linux silently
    # installs an x86_64 ELF that fails with "exec format error" at runtime.
    # Falls back to the host target (e.g. macOS, aarch64-Linux, or a box without the
    # musl target), which is still statically linked on Linux. Add the target with:
    #   rustup target add x86_64-unknown-linux-musl
    target_flag=""
    bin_path="$HERE/native/target/release/claude-statusline"
    if [ "$(uname -sm)" = "Linux x86_64" ] && rustup target list --installed 2>/dev/null | grep -qx x86_64-unknown-linux-musl; then
      target_flag="--target x86_64-unknown-linux-musl"
      bin_path="$HERE/native/target/x86_64-unknown-linux-musl/release/claude-statusline"
      echo "→ building native binary (musl static target)…"
    else
      echo "→ building native binary (host target)…"
    fi
    # Run from the repo root so .cargo/config.toml (static linking) is found.
    ( cd "$HERE" && cargo build --release --manifest-path native/Cargo.toml $target_flag )
    cp "$bin_path" "$BIN_DST"
    chmod +x "$BIN_DST"
    # Guardrail: the native path's whole point is no dynamic linker at startup.
    # Warn loudly if a build regressed to dynamic linking (e.g. crt-static was lost
    # because the build didn't run from the repo root, so .cargo/config.toml was
    # not picked up). See parity-check.sh for the hard (CI) version of this check.
    if command -v file >/dev/null && file -b "$BIN_DST" | grep -qi 'dynamically linked'; then
      echo "! WARNING: native binary is DYNAMICALLY linked (expected static) — startup will be slower." >&2
      echo "  Check .cargo/config.toml (-C target-feature=+crt-static) and build from the repo root." >&2
    fi
    # Use an ABSOLUTE path (no leading '~') so Claude Code can execve the binary
    # directly instead of routing it through a shell. The kernel does not expand
    # '~', so a '~'-prefixed command is not execve-able and forces a /bin/sh
    # wrapper (~0.7–0.9 ms of bash startup — far larger than the binary itself).
    command_str="$BIN_DST"
    echo "→ installed native binary to $BIN_DST"
  else
    echo "! cargo not found — skipping native build, using the bash script." >&2
  fi
fi

block=$(jq -n --arg cmd "$command_str" --argjson ri "$REFRESH_INTERVAL" \
  '{type:"command", command:$cmd, refreshInterval:$ri}')

# The subagent line (when --subagent) gets its own command block. It is always
# the bash script (no native binary yet) and takes no refreshInterval — Claude
# Code refreshes it alongside the agent panel. When not requested, $sub_block is
# `null` and the jq merge below leaves any existing key untouched.
if [ "$SUBAGENT" = 1 ]; then
  sub_block=$(jq -n '{type:"command", command:"bash ~/.claude/subagent-statusline-command.sh"}')
else
  sub_block=null
fi

# The status line only gets stdin, so its config travels in the settings.json
# top-level `env` block (Claude Code injects it into the command's environment —
# works for the bare native binary too, with no shell wrapper). Write the layout
# template (the default, which the user/Claude can then edit) plus the two tuning
# vars at their defaults so they're visible. Source DEFAULT_TEMPLATE from the
# installed script so there's a single source of truth. jq --arg handles all the
# JSON escaping of the ESC/·/↻ bytes.
DEFAULT_TEMPLATE=$(sed -n "s/^DEFAULT_TEMPLATE='\(.*\)'\$/\1/p" "$SCRIPT_SRC")
THR="${CLAUDE_STATUSLINE_THROTTLE:-2}"
CTX="${CLAUDE_STATUSLINE_CTX_MAX:-1000000}"
[ -n "$DEFAULT_TEMPLATE" ] || { echo "error: could not read DEFAULT_TEMPLATE from $SCRIPT_SRC." >&2; exit 1; }

if [ -f "$SETTINGS" ]; then
  cp "$SETTINGS" "$SETTINGS.bak.$(date +%s)"
  echo "→ backed up existing settings.json"
  tmp=$(mktemp)
  jq --argjson sl "$block" --argjson sub "$sub_block" --arg tpl "$DEFAULT_TEMPLATE" --arg thr "$THR" --arg ctx "$CTX" \
     '.statusLine = $sl
      | (if $sub != null then .subagentStatusLine = $sub else . end)
      | .env = ((.env // {}) + {
          CLAUDE_STATUSLINE_TEMPLATE: $tpl,
          CLAUDE_STATUSLINE_THROTTLE: $thr,
          CLAUDE_STATUSLINE_CTX_MAX: $ctx
        })' "$SETTINGS" > "$tmp" && mv "$tmp" "$SETTINGS"
else
  echo "→ creating $SETTINGS"
  jq -n --argjson sl "$block" --argjson sub "$sub_block" --arg tpl "$DEFAULT_TEMPLATE" --arg thr "$THR" --arg ctx "$CTX" \
     '{statusLine: $sl}
      + (if $sub != null then {subagentStatusLine: $sub} else {} end)
      + {env: {
         CLAUDE_STATUSLINE_TEMPLATE: $tpl,
         CLAUDE_STATUSLINE_THROTTLE: $thr,
         CLAUDE_STATUSLINE_CTX_MAX: $ctx
       }}' > "$SETTINGS"
fi

echo "✓ done — Claude Code will use: $command_str"
[ "$SUBAGENT" = 1 ] && echo "  Subagent status line enabled: bash ~/.claude/subagent-statusline-command.sh"
echo "  Layout template written to settings.json env.CLAUDE_STATUSLINE_TEMPLATE (edit it, or ask Claude — see TEMPLATES.md)."
echo "  Restart Claude Code (or just interact) to see it."

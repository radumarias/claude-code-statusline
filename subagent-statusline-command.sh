#!/usr/bin/env bash
# Claude Code subagent status line -- one JSON row per visible task.
#
# stdin:  the subagentStatusLine JSON hook input:
#           {"columns": 120, "tasks": [...], ...}
#         Each task carries: id, name, type, status, description,
#         label, startTime, tokenCount, tokenSamples, cwd.
#
# stdout: one compact JSON line per overridden task row:
#           {"id":"<task-id>","content":"<ANSI-colored row body>"}
#         Omitting a task's line keeps Claude Code's default rendering.
#         An empty "content" string hides that row.
#
# Performance: one jq call handles all tasks; bash adds zero extra forks.
# The status dot is color-coded (green=running, dim=completed, red=failed,
# yellow=paused) and the token count uses a compact K/M suffix.
#
# Install: ./install.sh --subagent   (adds the subagentStatusLine block to
# settings.json; see README.md). Requires jq and bash 4.2+.

set -u
export LC_NUMERIC=C

# Read the whole JSON envelope from stdin with the `read` builtin (no fork).
# `-d ''` reads until NUL -- i.e. the entire stdin -- and returns non-zero at
# EOF, hence `|| true`. Same pattern as statusline-command.sh.
IFS= read -rd '' input || true

# One jq pass: read every task, emit a styled JSON row per task.
# The ESC byte is passed as --arg E so no literal control characters appear in
# the source. jq encodes ESC as  in the output JSON string, which
# JSON parsers decode back to the ESC byte; the terminal renders it as ANSI.
# Status dot encoding: green=running, dim=completed, red=failed, yellow=paused.
jq -c --arg E $'\033' '
  $E as $E |
  ($E + "[0m")  as $R  |   # reset
  ($E + "[97m") as $W  |   # bright white  -- task label
  ($E + "[90m") as $D  |   # dim grey      -- secondary / unknown state
  ($E + "[92m") as $G  |   # bright green  -- running
  ($E + "[91m") as $RE |   # bright red    -- failed / error
  ($E + "[93m") as $Y  |   # yellow        -- paused
  ($E + "[96m") as $C  |   # cyan          -- token count
  ($E + "[2m")  as $DM |   # dim           -- completed

  # Compact token count: 1500 -> "1.5k", 2000000 -> "2.0M".
  def tok_fmt:
    if . >= 1000000 then ((. / 100000 | floor) / 10 | tostring) + "M"
    elif . >= 1000  then ((. / 100    | floor) / 10 | tostring) + "k"
    else tostring
    end;

  # Status string -> colored glyph string.
  def status_glyph:
    if   . == "running"                    then $G  + "●" + $R
    elif . == "completed" or . == "done"   then $DM + "✓" + $R
    elif . == "failed"    or . == "error"  then $RE + "✗" + $R
    elif . == "paused"                     then $Y  + "⏸" + $R
    else                                        $D  + "·" + $R
    end;

  # Usable columns (floor at 20 so we always have room for something).
  (.columns // 80 | if . < 20 then 20 else . end) as $cols |

  # Max visible chars for the name: leave ~12 cols for the status glyph +
  # spaces + token field; cap at 40 even on wide terminals for readability.
  ([$cols - 12, 40] | min | floor | if . < 8 then 8 else . end) as $maxnm |

  # Iterate tasks; tasks without an id cannot produce a valid override row.
  (.tasks // [])[] |
  select(.id != null and .id != "") |

  (.status // "" | status_glyph) as $dot |
  ((.label // .name // "task") | .[0:$maxnm]) as $nm |

  # Token count segment (omitted when tokenCount is absent, zero, or non-numeric).
  (if (.tokenCount | type) == "number" and .tokenCount > 0
   then " " + $C + (.tokenCount | tok_fmt) + $R
   else ""
   end) as $tok |

  {id: .id, content: ($dot + " " + $W + $nm + $R + $tok)}
' <<<"$input" 2>/dev/null

#!/usr/bin/env bash
# Claude Code SUBAGENT status line — one styled row per visible subagent.
#
# This is the companion to statusline-command.sh (the MAIN status line). Claude
# Code renders the agent panel below the prompt; with `subagentStatusLine` set in
# settings.json it pipes ALL visible subagent rows here as a single JSON object
# and we print one override line per row. See:
#   https://code.claude.com/docs/en/statusline#subagent-status-lines
#
# stdin contract (differs from the main line — hence a SEPARATE script):
#   a single JSON object with the base hook fields plus
#     .columns      usable row width
#     .tasks[]      one per visible subagent, each with:
#                   id, name, type, status, description, label,
#                   startTime, tokenCount, tokenSamples, cwd
#
# stdout contract: one JSON line per row you want to OVERRIDE, of the form
#     {"id":"<task id>","content":"<row body>"}
#   - omit a task's id   ⇒ keep its default rendering
#   - empty content      ⇒ hide that row
#   - content is rendered as-is, including ANSI colors / OSC 8 hyperlinks
#
# Default row, e.g. (● is a status-colored dot, bar is a token-usage gradient):
#   ● refactor-auth █████ 48.2k · migrate the login flow to the new client
#
# Performance: like the main line this runs per refresh tick, so it keeps the
# hot-path discipline — exactly ONE external program (jq), no per-row forks (the
# whole thing is one jq program), and every numeric is type-guarded inside jq
# (no bash arithmetic on untrusted fields). Runs under `set -u`.
#
# The native (native/) mirror of this line is a separate follow-up; only the
# bash front-end exists today.

set -u

# Pin the numeric locale (defense-in-depth, matching statusline-command.sh) so
# any locale-sensitive number formatting can't drift. jq itself is locale-stable.
export LC_NUMERIC=C

# Read the whole JSON envelope with the `read` builtin (no fork), same as the
# main line. `-d ''` reads to EOF and returns non-zero there, hence `|| true`.
IFS= read -rd '' input || true
# Nothing on stdin ⇒ nothing to override (every row keeps its default).
[ -z "$input" ] && exit 0

# One jq program does everything: parse .tasks[], size each row to .columns, and
# emit a compact `{"id","content"}` object per row. Styling mirrors the main
# line — a green→red gradient bar (BAR_GRAD / width 5), bright-white labels,
# dim-grey separators — so subagent rows look of a piece with statusline-command.sh.
#   - $grad : the 11-step green→red xterm-256 gradient (same table as the main line)
#   - $barw : bar width (5, matching render_bar's default)
# The token bar is scaled to the BUSIEST visible subagent (relative usage), so a
# coordinator fanning out work can compare consumers at a glance with no config.
jq -c \
  --argjson grad '[46,82,118,154,190,226,220,214,208,202,196]' \
  --argjson barw 5 '
  # SGR escape: esc("90") -> "[90m". jq encodes the ESC byte as  in
  # the JSON output; Claude Code decodes it back and renders the color.
  def esc($c): "[" + ($c|tostring) + "m";
  def reset: esc("0");
  # jq returns null for `"x" * 0`; guard so a 0-length run is "" not null.
  def rep($s; $n): if $n <= 0 then "" else $s * $n end;
  # Coerce a maybe-missing/maybe-non-number field to a non-negative number
  # (mirrors the bash line guarding every numeric with a regex before
  # arithmetic). Negatives are clamped to 0 so a bogus count can not render as
  # "-5000" or skew the busiest-subagent scaling.
  def num($v): if ($v|type) == "number" and $v >= 0 then $v else 0 end;
  # Collapse newlines/tabs so a multi-line name/description can not break the
  # one-row-per-line stdout contract.
  def clean($v): ($v // "" | tostring | gsub("[\n\r\t]"; " "));
  # Compact token count: 48234 -> "48.2k", 1500000 -> "1.5M", 920 -> "920".
  def fmttok($n):
    if   $n >= 1000000 then (((($n/100000)|floor)/10)|tostring) + "M"
    elif $n >= 1000    then (((($n/100)|floor)/10)|tostring) + "k"
    else ($n|floor|tostring) end;
  # Status -> SGR color (green done, red failed, cyan running, yellow pending,
  # grey otherwise). Matched loosely so it tracks whatever vocabulary Claude
  # Code uses for task status.
  def statuscolor($s):
    if   ($s|test("complete|done|success|finish"; "i")) then 92
    elif ($s|test("fail|error|cancel"; "i"))            then 91
    elif ($s|test("run|active|progress|work"; "i"))     then 96
    elif ($s|test("pend|queue|wait"; "i"))              then 93
    else 90 end;
  # Gradient bar (glyphs only — the token count is shown alongside): rounded
  # fill, gradient color keyed to pct/10, dim-green empty dots. Same math/glyphs
  # as the main line render_bar.
  def bar($pct):
    (if $pct > 100 then 100 elif $pct < 0 then 0 else $pct end) as $p
    | (((($p*$barw)+50)/100)|floor) as $f0
    | (if $f0 > $barw then $barw else $f0 end) as $f
    | ((($p/10)|floor) | if . > 10 then 10 else . end) as $gi
    | esc("38;5;" + ($grad[$gi]|tostring)) + rep("█"; $f)
      + esc("32") + rep("░"; ($barw - $f)) + reset;

  # Guard .columns too: a non-number (or missing) falls back to 80 rather than
  # erroring out the whole program (which would drop every row override).
  (if (.columns|type) == "number" then .columns else 80 end) as $cols
  | ([.tasks[]? | num(.tokenCount)] | max // 0) as $tokmax
  | .tasks[]?
  # No id ⇒ we can not address the row, so leave it at its default rendering.
  | select(.id != null and (.id|type) == "string")
  | num(.tokenCount) as $tok
  | clean(.name // .type // "task") as $name
  | clean(.description) as $desc
  | (.status // "" | tostring) as $st
  | fmttok($tok) as $toks
  # Clamp the name to its share of the row so the chrome (dot+bar+toks) can not
  # overflow `columns` on a narrow panel: fixed width sans name/desc is
  # "● "(2) + " "(1) + bar(5) + " "(1) + toks = 9 + len(toks). Truncate with an
  # ellipsis; in the degenerate sub-1 case keep a single char so the dot+bar still
  # read. The description budget below then derives from the (clamped) name.
  | (($cols - 9 - ($toks|length)) as $nbud
     | if   $nbud < 1               then $name[0:1]
       elif ($name|length) > $nbud  then $name[0:($nbud-1)] + "…"
       else $name end) as $name
  | (if $tokmax > 0 then ($tok * 100 / $tokmax) else 0 end) as $pct
  | (esc(statuscolor($st)) + "●" + reset) as $dot
  | (esc("97") + $name + reset) as $nm
  | (esc("97") + $toks + reset) as $tk
  # Visible width of everything except the description: "● " + name + " " +
  # bar(5) + " " + toks + " · " = name + toks + 12. Give the rest to the
  # description, truncating with an ellipsis (or dropping it if there is no room).
  | ($cols - (($name|length) + ($toks|length) + 12)) as $budget
  | (if   ($desc|length) == 0 or $budget < 1 then ""
     elif ($desc|length) > $budget
       then " " + esc("90") + "· " + ($desc[0:($budget-1)]) + "…" + reset
       else " " + esc("90") + "· " + $desc + reset end) as $dseg
  | { id: .id, content: ($dot + " " + $nm + " " + bar($pct) + " " + $tk + $dseg) }
' <<<"$input" 2>/dev/null || true   # malformed input ⇒ no output ⇒ every row keeps its default

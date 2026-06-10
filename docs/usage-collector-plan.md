# Implementation plan: background usage collector + `usage.*` template namespace

Status: **proposal** — nothing in this document is implemented yet.

## Motivation

[Token Vampire](https://gabrielmoraru.com/my-delphi-code/token-vampire/) showed there is
real demand for token analytics Claude Code's status-line envelope doesn't provide:
per-model token/cost breakdowns, burn-rate projections, token-type splits, cache warmth,
and cross-session totals. It gets all of that **offline** by reading the session
transcripts under `~/.claude/` — no API exists for subscription-quota data, and none is
needed.

This plan adds the same capability to this status line, with two hard constraints:

1. **The default install pays nothing.** The hardcoded path stays byte-identical and
   never reads, checks, or spawns anything new.
2. **The hot path never blocks on collection.** Heavy work (JSONL scanning, jq
   aggregation) runs in a detached background process; the status line only ever reads a
   small pre-computed snapshot file with builtins.

This is the "cache expensive operations" pattern from CLAUDE.md, *not* the rejected
daemon-as-render-front-end (that lost on socket round-trip; this collector never sits
between Claude Code and the rendered line).

## Architecture

```
~/.claude/projects/**/*.jsonl          (source of truth, read-only, incremental)
        │
        ▼  every REFRESH s, detached, off the hot path
usage-collector.sh  ──────────────►  ~/.cache/claude-statusline/usage   (one flat line)
        ▲                                         │
        │ spawn-on-stale (only when               │ builtin `read`, no fork
        │ template references usage.*)            ▼
statusline-command.sh / native binary  ──►  rendered segments
```

### Data source

Each `assistant` entry in the transcript JSONL carries `message.model` and
`message.usage` (`input_tokens`, `output_tokens`, `cache_creation_input_tokens`,
`cache_read_input_tokens`). The script already parses this shape for the legacy ctx
fallback, so the schema is known-good. Entries can repeat across lines; dedup by
`requestId` + message `id`.

The envelope's official `rate_limits` percentages remain the headline numbers (they come
from real rate-limit data; Token Vampire has to *estimate* a ceiling). Transcript-derived
numbers are the breakdown layer underneath, and the 5h window is anchored to the
envelope's `resets_at`, not guessed.

### Snapshot file format

`~/.cache/claude-statusline/usage` — **one line**, fields joined with ASCII Unit
Separator (0x1f), same convention as the jq extraction:

```
<written_epoch> US <schema_version> US <per-model tokens/cost…> US <type split> US <burn samples> US <cache warmth> …
```

- Field 1 is the write timestamp so staleness is checked with `printf '%(%s)T'` + an
  integer compare — **no `stat` fork**.
- Field 2 is a schema version; a mismatched version renders as if the file were absent.
- Written atomically (`tmp` + `mv`) so the reader never sees a torn line.
- Small and flat by design: the native binary parses it without any JSON code paths.

## Phases

### Phase 1 — collector (`usage-collector.sh`)

New top-level script, bash + jq. Runs **off** the hot path, so the one-fork rule does not
apply to it.

- **Incremental scan**: keep per-file byte offsets (+ inode, to detect rotation) in a
  state file under `~/.cache/claude-statusline/`; each pass parses only lines appended
  since the previous pass. Cold first run scans everything once; steady-state passes are
  proportional to recent chat activity.
- **Aggregates produced**:
  - per-model totals (tokens by type, estimated cost from a per-model pricing table) —
    the cross-model breakdown, including a computed Sonnet-only weekly figure the
    envelope doesn't carry;
  - token-type split (input / output / cache-create / cache-read) and cache-read ratio;
  - cache warmth: seconds since last cache-creation event vs the 5-min / 1-h tiers;
  - rolling 5h and 7-day sums, window anchored to the envelope's `resets_at` (read from
    the throttle's cached envelope snapshot);
  - burn-rate sample ring (timestamp, used_percentage) → time-to-cap extrapolation;
  - per-project totals.
- **Locking**: `mkdir`-based lock so overlapping spawns exit immediately instead of
  double-scanning.
- Exits after one pass — it is a one-shot job, not a resident daemon. Nothing runs while
  Claude Code is idle.

### Phase 2 — script front-end (`statusline-command.sh`)

- Template-dispatch only: if (and only if) the active `CLAUDE_STATUSLINE_TEMPLATE`
  references the `usage.*` namespace:
  - builtin-`read` the snapshot file; compare its embedded timestamp to now;
  - if stale beyond `CLAUDE_STATUSLINE_USAGE_REFRESH` (default 60 s), spawn the collector
    detached (`setsid usage-collector.sh &`, stdio to /dev/null) and render the previous
    snapshot immediately — one extra fork per refresh interval, never per call;
  - if the file is missing/torn/old-schema, `usage.*` fields render empty (a dim stale
    marker once data exists but ages out), never an error — same guard discipline as
    every other field under `set -u`.
- New template fields (engine formats, documented in TEMPLATES.md):
  `{usage.model.<name>.tokens}`, `{usage.model.<name>.cost}`, `{usage.types.*}`,
  `{usage.cache.warmth}`, `{usage.burn.rate}`, `{usage.burn.eta}`,
  `{usage.week.sonnet_pct}`, `{usage.project.tokens}` — all usable inside `{?…}{/}`
  conditional groups so absent data collapses cleanly.
- **The hardcoded path and `DEFAULT_TEMPLATE` do not change.** No new fields in the jq
  array, no new reads, no staleness check for default installs.

### Phase 3 — native parity (`native/`)

- `main.rs`: when the template references `usage.*`, read the snapshot file and pass its
  contents into `render` as a parameter — `render` stays pure (no clock, no I/O inside),
  so the exact-output batteries stay deterministic.
- `lib.rs`: parse the flat 0x1f line (no JSON involved — zero new crates, keep the
  no-dev-dependencies rule), implement the same formats/staleness semantics as the bash
  engine.
- `parity-check.sh`: add snapshot-file fixtures (fresh, stale, torn, absent, old-schema)
  and custom-template cases exercising `usage.*`; script vs binary must stay
  byte-identical across all of them.

### Phase 4 — install + docs

- `install.sh`: copy `usage-collector.sh` alongside the status-line script; no service,
  no timer, no settings change — the feature activates only when a user's template
  references `usage.*`. Optional appendix in docs for a systemd user timer / launchd
  agent for users who prefer a fixed cadence over spawn-on-stale.
- `TEMPLATES.md`: document the namespace, the refresh env var, and staleness behavior.
- `EXTENDING.md`: document the snapshot schema + how to add an aggregate.

### Phase 5 — tests

- Bash (`tests/`): collector unit tests against fixture JSONL trees (dedup, incremental
  offsets, rotation, malformed lines), snapshot read/staleness/torn-file behavior.
- Native: unit tests for the snapshot parser; extend `template_battery.rs` with `usage.*`
  templates against fixture snapshots (fixed `now`).
- `./run-tests.sh` + `./parity-check.sh` green; `./bench.sh` before/after on the
  **default** template must show no regression (this is the headline guarantee).

## Performance impact (the contract)

| Path | Impact |
|---|---|
| Default install | **None.** No new code executes; hardcoded path byte-identical. |
| Template with `usage.*` | One builtin file read + integer compare per call (µs); one detached fork per refresh interval (~1/60 s), not per call. |
| Native with `usage.*` | One small-file read in `main.rs`; sub-noise vs the 0.4 ms spawn. |
| Collector | Background, detached, one-shot; incremental after the first cold scan. Slowness degrades to *stale data*, never to render latency. |

## Risks / open questions

- **Transcript schema is undocumented** and can change between Claude Code versions —
  every field is regex-guarded; a format change degrades to empty segments.
- **Cost figures are estimates** (pricing table × tokens; subscription "cost" is
  notional). Label them accordingly; keep the envelope's official percentages primary.
- **Pricing table maintenance**: ship per-model defaults, allow override via env/file.
- Large transcript backlogs make the *first* collector pass slow (seconds) — acceptable:
  it runs detached and the line renders without it until the snapshot lands.
- Per-model bucket naming (`opus`/`sonnet`/`haiku` family matching vs full model ids) —
  proposal: match family substrings case-insensitively, like the existing `__sonnet__`
  scan.

## Sequencing

Phases land in order; Phase 1+2 (bash, script-only) ship value on their own. Phase 3 must
land before the feature is documented as stable, since both front-ends must render
identically. Suggested first slice if splitting further: cross-model tokens/cost only,
then burn rate, then cache warmth/per-project.

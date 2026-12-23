# Reimagine fork changes

This document lists **user-facing deltas** in `Openisland-Reimagine` relative to upstream [Open Island](https://github.com/Octane0411/open-vibe-island).

## Grok Bot weekly usage (1.1.6-reimagine.51)

- GB reads both legacy and keyed weekly records, so a newer reading can replace a stale 100% even before the scheduled reset.
- GB displays whole percentages and checks local changes every minute. The network fallback remains hourly or manual.


## Eight usage meters (1.1.6-reimagine.50)

- The left group now shows C, G, GB and M. Muse replaces the WorkBuddy chip. GB prefers the local weekly usage cache.
- The right group shows Gemini (GF/GW) and shared Claude and GPT (CF/CW) usage for the five-hour and weekly windows.
- The Antigravity CLI supplies hourly readings. Clicking one meter refreshes the whole group. A weekly block can disable a five-hour reading independently.
- The downloadable app requires macOS 14 or later on Apple silicon. Earlier layouts are documented below for reference.

## Transparent overlay click-through (1.1.6-reimagine.37)

- The collapsed island now contracts its native status-bar window to the
  visible pill after the close animation. It no longer leaves a large,
  transparent rectangle over apps underneath.
- An opened island captures mouse input only while the pointer is inside its
  visible surface; transparent margins pass through at the window level.
- Local and global mouse-down events are distinguished so outside clicks are
  neither lost nor reposted twice.
- The deterministic harness rejects collapsed overlay windows taller than 90
  points, preventing this regression from shipping again.

## Usage chips (notch header; reset-window fix in 1.1.6-reimagine.36)

| Chip | Source | Primary number | Notes |
|------|--------|----------------|-------|
| **C** | Codex local usage (rollout / existing Open Island path) | Used **%** of window | Reset days as `(N)` under the number |
| **G** | Grok CLI billing log `~/.grok/logs/unified.jsonl` | Used **%** | Poll ~15s + log watch; overall SuperGrok pool |
| **GB** | Live Cursor `GetSandUsageStatus` (Grok Bot weekly included %). SuperGrok `GrokChat` slice is fallback only | Used **%** | Independent Bot week (not grok.com Chat 1%); cache `~/Library/Application Support/OpenIsland/grokbot-chat-usage.json` |
| **W** | WorkBuddy accessibility UI | **Points remaining** (whole number) | No reset-day row; startup/click refresh plus a 10-minute background poll |

Layout notes:

- Titles: C / G / GB / W
- **O** (GitHub Copilot credits) is removed from the island header. The OpenCode loader remains in source for rollback.
- Vertical chip: letter → metric → `(resetDays)`
- No trailing `%` on the chip (hover / help still explains %)
- Notch-aware leading inset so the leading digit is not clipped by the island corner
- For multi-window providers such as Codex, the number still shows the highest-used
  window while `(resetDays)` follows the longest cycle (normally the weekly window).

## Grok completion freshness (1.1.6-reimagine.36)

- A completed Grok turn only returns to Running after a different user prompt is
  observed (or an ended process is genuinely recovered); an incomplete tail read
  alone cannot reopen it.
- Late `summary.json` title/digest generation refreshes text without rewriting the
  turn's completion time, so an hours-old task cannot become the newest task again.

## Build / package

Same packaging entry as upstream:

```bash
./scripts/package-app.sh
```

See [BUILDING.md](./BUILDING.md).

## Historical requirements for the C/G/GB/W layout

| Chip | Needs on the user machine |
|------|---------------------------|
| C | Codex usage data (as upstream) |
| G | Grok CLI writing billing lines to `~/.grok/logs/unified.jsonl` |
| GB | Cursor (or Grok Bot) signed in locally so `state.vscdb` has a live `cursorAuth/accessToken`. SuperGrok `grok login` is Chat-slice fallback only |
| W | WorkBuddy running and Open Island granted macOS Accessibility access |

## Releases (prebuilt)

Prebuilt macOS app zips are published under GitHub **Releases** (not inside the source tree):

- Asset pattern: `Open.Island.zip`
- Signing: stable Reimagine self-signed identity; Apple Developer ID remains an optional paid upgrade
- Source of truth for code remains the `main` branch (GPL-3.0)

### Single Latest package policy (hard)

**Reimagine** policy **2026-08-04**: this repo keeps **only one** GitHub Release with a prebuilt install zip — always the current good build (Latest).

| Do | Don't |
|----|--------|
| Publish/replace **one** Latest prebuilt after a verified fix | Leave multiple installable zips as “which one do I download?” |
| Delete previous prebuilt Release(s) after the new Latest is published | Keep known-buggy install packages as Latest or as tempting parallel downloads |
| Point docs at `releases/latest` only | Re-ask each time whether to keep old packages |

Source history remains in `main` git; only the **downloadable .app.zip surface** is single-slot.

### GB chip replaces O (1.1.6-reimagine.34 / .35)

| Chip | Change |
|------|--------|
| **O** | Removed from the island header (GitHub Copilot credits). Loader kept in source. |
| **GB** | New chip immediately right of **G**. **1.1.6-reimagine.35:** live Grok Bot weekly included % from Cursor Sand `GetSandUsageStatus` (example: 7.9% → chip `8`). SuperGrok `productUsage.GrokChat` is fallback only — that Chat slice stays near 1% of the shared pool and is not Grok Bot. |

### Usage loader fixes (1.1.6-grok1.21 / 1.1.6-grok1.22)

| Chip | Issue | Fix |
|------|--------|-----|
| **C** | Stale Codex % from `~/.codex/sessions` only | Also scan `archived_sessions`; pick newest rate_limits **event** time |
| **G** | After weekly reset, last log line can keep high % until CLI re-fetches | Period rollover → 0% used; multi `unified.jsonl*` candidates |
| **G** | Mid-period usage reset omits `creditUsagePercent`; island stayed at 100% | Missing/null percent on a newer billing fetch = **0%** (1.1.6-grok1.27) |
| **O** | Sept 1 Copilot reset may keep `credits_used` (e.g. 2981) while only `quota_reset_date` moves | Stale timestamp / reset-date-advanced-but-credits-unchanged → **0** (1.1.6-grok1.28) |
| **C** | Live RPC down after window end left JSONL at 100% | Window `resetsAt` in the past → **0%** |
| **O** | Live `gh` fail + old cache after monthly reset can freeze credits | `period_reset` zero + 7-day offline cache max |

Codex usage now also prefers the read-only `account/rateLimits/read` snapshot
from the already-running local app-server connection. This closes the remaining
early-reset gap where the server starts a new window before any fresh rollout
`token_count` line exists; JSONL scanning remains the offline fallback.

### Sessions auto-popup fix (1.1.6-grok1.23)

| Issue | Root cause | Fix |
|-------|------------|-----|
| SESSIONS panel drops unprompted when Grok finishes | Completion cards **bypassed** `suppressFrontmostNotifications` ("前台会话不弹出通知") by design for "Grok L1 done signal" | Completions now honor the same suppress path as permission/question |
| Full SESSIONS list appears and **stays** open | New Grok session discovery called `notchOpen(reason: .click)` — click-opened lists do not auto-collapse on mouse leave | No longer auto-open the list on new session; notch still updates counts; open manually via click/hover |

### Codex session Done while still running (1.1.6-grok1.24)

| Issue | Root cause | Fix |
|-------|------------|-----|
| C chip **100%** while Codex is mid-turn → Island shows **Done** | `token_count` with `used_percent >= 100` + “Thinking.” auto-`markRateLimitReached` | Only complete on explicit `rate_limit_reached_type` or terminal quota copy; **C 100% is quota only** |
| After false Done, later tools never show Running | `isCompleted` blocked tool/thinking reopen | Soft “Rate limit reached.” may resume on tool / non-terminal assistant activity; hard `task_complete` still does not reopen |

## Non-goals of this fork publish

- No bundled API keys, tokens, or personal config
- Prebuilt `.app` is only on **Releases**, never required to exercise GPL rights (source ZIP always available)
- Not a claim of sole authorship of Open Island — this is a GPL-3.0 **derivative**

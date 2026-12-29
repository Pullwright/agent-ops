# Project review — agent-ops

**Date:** 2026-12-29 · **Reviewer:** the project-review skill · **Revision reviewed:**
`eea2b0ef` (`main`)

On its eighth review, agent-ops continues to mature in most dimensions — a growing, CI-gated
test suite, a thorough data-handling inventory, broad required CI gating — but two long-flagged,
fully-scoped, High-severity gaps remain unfixed: a Vercel-credential redaction gap (`#1752`),
unchanged across **four consecutive review rounds** spanning three months with zero PRs ever
opened, and an unbounded `state-sync.sh` push/fetch wedge risk — the exact mechanism behind a
real 7-hour fleet-wide outage — unchanged across **eight consecutive rounds**, with this review
additionally finding a previously untracked sibling gap in `do_fetch()`. The persistence of
both despite repeated, specific, small-effort flagging is itself this round's headline finding:
closing R-01/R-03 (the code) and R-02 (why they keep slipping) is the single most important
thing to act on.

## Contents

| Document | What it contains |
|---|---|
| [Summary](01-summary.md) | What the project is, its overall health, headline strengths and risks, and this review's scope and method. |
| [Findings](02-findings.md) | All findings by dimension: 45 substantive (4 high, 18 medium, 23 low), plus 4 newly resolved this round and 3 informational findings excluded from the tally. |
| [Recommendations](03-recommendations.md) | 30 prioritised recommendations, each mapped to the finding(s) it addresses and to a tracking GitHub issue. |
| [Improvement prompts](04-improvement-prompts.md) | One self-contained, ready-to-paste AI-agent prompt per recommendation, in priority order. |
| [Tech debt filed](https://github.com/Pullwright/agent-ops/issues?q=label%3Apw%3A%3Atype%3Atech-debt) | 10 new issues filed this round (`#3270`–`#3279`), covering findings with no prior tracking issue; every other finding is tracked by a pre-existing issue named in `03-recommendations.md`'s "Tracked as" column (see `02-findings.md`'s closing note). No frozen `tech-debt/` register item was found already resolved by this round's sampling. |

## Scope note

This review was conducted against a fresh clone of `main`, treating the 2026-11-10 review
(revision `e2bae5e5`, 83 commits earlier) as a verified baseline: every prior finding was
re-verified with fresh evidence — code re-read at current line numbers, every cited GitHub
issue/PR re-checked against its *live* current state — rather than assumed carried forward. The
13 checklist dimensions were delegated to four parallel subagents, each tasked with
re-verifying every prior finding *and* hunting for new findings from the intervening commits
and from deeper sampling, followed by this review's own consolidation, cross-dimension
deduplication, and independent firsthand spot-checks of the two highest-priority claims (the
Vercel-secret gap and the `do_push` unbounded-step gap) before delegation. See
[Summary § Scope and method](01-summary.md#scope-and-method) for exactly what was read in full,
what was sampled, and what could not be run in this environment (notably: the Dockerized test
suite, and live fleet/node access).

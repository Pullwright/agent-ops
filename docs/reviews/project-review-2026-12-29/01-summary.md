# Summary

## What this project is

Pullwright/agent-ops is operations tooling for the Poetic autonomous-agent pipelines: an
unattended system, driven by cron, that selects, implements, and reviews routine engineering
work in target GitHub repositories, raising mergeable pull requests for a single human
maintainer to approve. The same repository hosts a repository-review cycle (the pipeline that
produced this report), a Pipeline Monitor that reports on both daily, and a local/fleet
dashboard. It is written almost entirely in Bash (524 `.sh` files; the three top-level cycle
scripts alone total nearly 6,000 lines) orchestrating `gh`, `git`, `jq`, and LLM provider CLIs,
with a 318 KB schema-driven `config.json`, 393 Markdown files (including an unusually rigorous
as-built specification discipline under `docs/spec/`), and — new this window — a Starlight
documentation site published to GitHub Pages. Its sole maintainer operates it self-reviewed,
by design, with no succession plan, a fact the project documents candidly rather than hides.

## Overall assessment

This is the eighth round of this review series, and the picture it finds is a project that is
genuinely maturing in most dimensions — a growing, CI-gated test suite (281 → 300 files this
window), continued hardening of fleet-coordination logic, a well-documented data-handling
inventory, broad CI gating — while two specific, long-flagged gaps remain stubbornly unfixed
despite being fully scoped and small. A High-severity Vercel-credential redaction gap
(`#1752`) has now been reconfirmed unchanged across **four consecutive review rounds** spanning
over three months, with zero PRs ever opened against a two-line fix the issue's own comment
already specifies. A High-severity unbounded `do_push`/`do_fetch` wedge risk in
`scripts/state-sync.sh` — the exact mechanism behind a real, documented 7-hour fleet-wide
outage — has now been reconfirmed across **eight consecutive rounds**, and this review's own
direct reading additionally found a previously untracked sibling gap in `do_fetch()` sharing
the identical lock. The persistence of both, despite being repeatedly flagged, fully scoped,
and (for the Vercel gap) trivial in size, is itself the headline finding of this round: whatever
mechanism should convert a correctly-scoped, high-priority item into a landed fix is not doing
so reliably, and that gap could easily be stalling other items this review did not happen to
sample. Closing R-01/R-03 (the code) and R-02 (the process question of why they keep slipping)
is the single most important thing to act on this round.

Beyond those two, the backlog itself continues to grow (approximately 688 open issues, up from
609 seven weeks ago, ~75% tagged `pw::type:tech-debt`) even as the architectural mitigation the
owner was waiting on (`#2437`, issue-priority ranking) has now shipped — worth the owner's
attention to decide whether the 2026-10-16 "don't manage by volume" decision still holds. The
project's own god-function decomposition backlog is not converging either: two previously
tracked functions held roughly flat this window, but only because their growth relocated to
untracked siblings (`compute_skip_lists`, now 909 of 1,998 lines in its file) that a prior
round's own meta-issue promised to file and never did — this review files both gaps now.

## Headline strengths

- A CI-gated, 300-file Bash test suite (up from 281) that genuinely blocks a merge on either
  architecture, with the riskiest paths (redaction, claim-key sanitisation, approval logic) each
  carrying dedicated, behaviour-asserting coverage [F-TEST].
- A thorough, specific `docs/DATA-HANDLING.md` inventory of what the pipeline reads, sends to
  model providers, stores, and for how long — well above what a project this size typically
  documents [F-DATA].
- Broad, required CI gating (shellcheck, the in-image test suite on two architectures, docs/spec
  consistency checks, commit-format, CodeQL) with `merge_group:` triggers on every required
  check, and Dependabot live across three ecosystems with nine merged bump PRs this window
  [F-CI, F-DEPS].
- Structured, secrets-free logging with a real envelope/FIELDS contract and 22 pager invariants,
  including fresh ones added this window for new failure classes [F-OPS].
- The as-built specification discipline itself: a behaviour change and its governing spec edit
  are required to land in the same PR, a rigor most projects of this size do not attempt
  [F-DOC, F-GOV].

## Headline risks

- A fully-scoped, trivial, High-severity credential-redaction gap has gone unfixed for four
  consecutive review rounds (3+ months) with zero PRs ever opened [F-SEC-01, F-SEC-04].
- The exact mechanism behind a real, documented 7-hour fleet-wide outage remains unbounded in
  `do_push`, eight consecutive rounds running, and this review found an untracked sibling gap in
  `do_fetch` sharing the same lock [F-OPS-01, F-OPS-02].
- The open-issue backlog keeps growing (~688, ~75% tech-debt) even past the point
  (`#2437` landing) the owner's own prior decision was contingent on [F-GOV-01].
- The god-function/flat-top-level-body decomposition backlog is not converging — growth has
  relocated into previously untracked functions rather than shrinking [F-ARCH-01, F-CODE-03].
- A newly introduced dependency surface (the Starlight docs site's npm tree) ships with 13 known
  vulnerabilities and no scheduled Dependabot version-update coverage, and its one live security
  fix has sat green and unreviewed for six days [F-SEC-02, F-DEPS-02].

## Scope and method

This review treats the 2026-11-10 round (revision `e2bae5e5`) as its verified baseline: every
one of that round's 20 open recommendations was re-verified against current code at current
line numbers and against the live state of every GitHub issue/PR it named, rather than assumed
carried forward. New findings were hunted from the 83 commits landed in the intervening seven
weeks and from deeper/rotated sampling. Two of the highest-priority re-verifications (the
Vercel-secret gap and the `do_push` unbounded-step gap) were independently confirmed firsthand
by the lead reviewer before the dimension work was delegated, specifically so that the dimension
agents could extend rather than re-derive that evidence.

The thirteen checklist dimensions were delegated to four parallel subagents, grouped
ARCH+CODE+DEPS, SEC+DATA+TEST, TOOL+CI+PERF, and UX+DOC+GOV+OPS, each re-verifying its group's
prior findings and hunting new ones, followed by this review's own consolidation, severity
rating, and cross-dimension deduplication (notably the `site/` npm-dependency gap, found
independently by both the SEC and DEPS groups from different angles, and the Actions SHA-pinning
gap, found by both TOOL and CI).

**Not run this round:** the Dockerized test suite (`./scripts/run-tests.sh`, which requires a
`docker run` of a built image) — consistent with every prior round in this series, and outside
a docs-only review PR's own CI budget. Whether the 300 current test files pass in the image was
confirmed from CI's own required-check configuration (the suite is a required status check on
the branch ruleset), not from an independent local run. Live fleet/node access was also out of
scope, as in every prior round — this cost the review one concrete piece of evidence: the
CHANGELOG-roll automation's own `changelog-roll.log` (R-09) lives only on a fleet node and could
not be read to determine why the roll has produced zero PRs in 95 days.

**Not independently re-audited this round:** the frozen `tech-debt/` per-item register (221
items, 36 still open) was not exhaustively re-checked item-by-item for incidental resolution —
consistent with the prior round's own practice, and no item in it surfaced as resolved by this
round's sampling either.

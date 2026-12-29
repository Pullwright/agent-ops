# Findings

All findings below were either carried forward from the 2026-11-10 baseline review and
re-verified with fresh evidence against current code and live GitHub state, or newly found
this round from the 83 intervening commits and deeper/rotated sampling. A finding marked
**RESOLVED this round** is retained for continuity but excluded from the severity tally below;
purely informational or watch-only findings (no severity, or explicitly "no action needed") are
also excluded. A **Status** line on each substantive finding states how many consecutive review
rounds (where known) have found it unchanged, or what changed since the last round.

| Severity | Count (substantive) |
|---|---|
| Critical | 0 |
| High | 4 |
| Medium | 18 |
| Low | 23 |

## Architecture and design (ARCH)

**Strengths:** the three cycle entrypoints still share config/logging/stage-launch machinery
(`lib/config-access.sh`, `run_model_stage`, `stage_prompt_text`); `lib/model-id.sh` remains
clean new architecture (16 functions, largest 68 lines, only 1 touching commit this window) —
not a hot-spot. The new host-facts Kubernetes driver (`lib/host-facts-kubernetes.sh`, 181
lines, 8 small single-purpose functions, every jq filter honouring the "null, never fabricated"
contract) is a good example of the pattern this project does well when it starts fresh. The
cross-tool seam between the host-facts writer (`scripts/collect-host-facts.sh` /
`scripts/publish-dashboard.sh`, which nests a node's host-facts record under a `host` key —
confirmed at `scripts/publish-dashboard.sh:3082` and `:3109`, both `--argjson host
"$self_host_facts_json"` / `"$peer_host_facts_json"`) and its reader
(`lib/pager-invariants.sh:494` `pager_eval_viewer_probe_unanimous`, which reads
`.host.viewer_probe`) agrees, and the reader's own comment (`lib/pager-invariants.sh:477-482`)
explicitly documents and guards against the exact bare-`.viewer_probe` mistake the tracking
issue's own prose uses — a rare case of a seam being defended against a known-likely error by
name.

### F-ARCH-01 — Stage-orchestration god-flow pattern: all four tracked instances unchanged or worse · **Medium**

**Evidence:** re-measured fresh against current `HEAD` (line numbers shift after 83 commits, so
re-derived rather than trusted from the prior round):
- `agent-cycle.sh` grew from 2,513 to 2,748 total lines (+9.3%) since the 2026-11-10 baseline.
  Of that, only 658 lines sit inside the file's 15 named functions (`set_manage_action`,
  `stage_budget_overrides`, `cleanup`, `acquire_lock`, etc.) — the remaining ~2,090 lines (76%
  of the file) are still sequential, un-functioned top-level flow. `agent-ops#1253` confirmed
  `OPEN`, `updatedAt 2026-11-22` (no new comment beyond the original filing — `comments: 1`).
- `monitor-cycle.sh` grew from 1,411 to 1,549 lines (+9.8%). Its 17 named functions account for
  only 262 lines; ~1,287 lines (83% of the file) remain flat top-level body — a *higher*
  proportion than the 62% the 2026-11-10 review measured, and higher in absolute terms too
  (1,287 vs. ~809). `#1756` confirmed `OPEN`, `updatedAt 2026-11-27`, `comments: 1`.
- `lib/enabler.sh`'s `maybe_run_enabler()` is now `lib/enabler.sh:1623`-`2674`, 1,052 lines — up
  from ~1,041 at the 2026-11-10 review (+1.1%, a sharp slowdown from the prior window's +16%).
  `#1254` confirmed `OPEN`, `updatedAt 2026-11-22`, `comments: 1`.
- `lib/approver.sh`'s `run_approver_stage()` is now `lib/approver.sh:730`-`1254`, 525 lines —
  *down* slightly from ~538 at the 2026-11-10 review (-2.4%), despite the file gaining a net 316
  lines this window (`git diff --stat e2bae5e5..HEAD -- lib/approver.sh`: +316/-35) — the growth
  landed in new sibling functions (e.g. `_approver_restale_sweep_repo`, 242 lines), not inside
  the god-function itself. `#1255` confirmed `OPEN`, `updatedAt 2026-11-22`, `comments: 1`.
- `#1996` (the meta-tracker for the original `#771` split's actual goal — lint-shell.sh's union
  budget) confirmed `OPEN`, `updatedAt 2026-11-28`.

No PR referencing any of `#1253`, `#1254`, `#1255`, `#1756`, or `#1996` exists
(`gh pr list --search "decompose enabler approver"` / `"maybe_run_enabler OR run_approver_stage"`
— only unrelated fix/feat PRs touching the same files turn up, none decomposing anything).

A second, previously unflagged failure mode in the same backlog: `#1756`'s own filing comment
(2026-09-21) prescribed four catch-up actions — file issues for `run_standdown_checks`,
`compute_skip_lists` (`lib/candidate-gather.sh`), and `monitor-cycle.sh`'s undecomposed regions,
plus close the stale `#1256`. Only two of the four were ever done: `run_standdown_checks` got
its issue (`#2699`) and was decomposed (PR #2707, closing both #2699 and the stale #1256).
`compute_skip_lists` and monitor-cycle.sh's own dedicated issue were never filed — no issue
titled for either exists (`gh issue list --search "compute_skip_lists"` and `"monitor-cycle
decomposed"` both return nothing matching). Meanwhile `compute_skip_lists` itself grew from 786
of 1,433 lines (when `#1756` was filed, citing it) to **909 of 1,998 lines now** (+15.6% in the
function, +39.4% in the file) — the fifth-largest function in the repository by current
measurement, entirely untracked.

**Impact:** `run_approver_stage`'s own near-flat line count this window could read as progress,
but it isn't decomposition — it's the function holding steady while its file absorbs unrelated
growth elsewhere. The other three tracked instances are still growing or unchanged, and the
meta-issue meant to catch new instances as they appear has itself only half-executed its own
four-point action list, letting a fifth large, untracked function (`compute_skip_lists`) grow
15% in the dark. The pattern isn't converging on any axis: the entrypoints, the two named god
functions, and the backlog-tracking process itself are all static or slipping.

**Direction:** addressed by R-13 (existing `#1254`, `#1255`, `#1756`, `#1253`, `#1996`) — still
unexecuted. A fresh, narrowly-scoped addition: file the two missing issues `#1756` itself
promised (`compute_skip_lists`, monitor-cycle.sh) before the backlog grows a sixth untracked
instance.

**Status:** Reconfirmed, unchanged — 4th consecutive round this exact issue set (`#1253`,
`#1254`, `#1255`, `#1756`, `#1996`) has been found open with no decomposition PR, per the
2026-09-21/2026-10-27/2026-11-10/2026-12-29 series. `compute_skip_lists`'s growth-while-untracked
is new evidence this round, not previously reported as its own item.

### F-ARCH-02 — `lib/coordinator-phase.sh`/`lib/gather-phase.sh`: decomposition relocates bulk without reducing per-function complexity · **Low**

**Evidence:** `lib/coordinator-phase.sh:43`'s `run_coordinator_through_finishing_phase()` is now
`:43`-`888`, 846 lines (file total 1,944) — up from ~717 lines (file 1,828) at the 2026-11-10
review, +18% in two windows running. `lib/gather-phase.sh:34`'s `run_gather_phase()` is now
`:34`-`671`, 638 lines — essentially the entire 671-line file (95%), up from ~610/644 (+4.6%),
holding the same whole-file-is-one-function shape it held at both prior reviews.

**Impact:** unchanged from the prior two rounds — a reader judging "is the god-flow problem
solved" from `agent-cycle.sh`'s own line count alone would still be misled; the pattern persists
one `source` away in both extracted files, and `coordinator-phase.sh`'s instance is now growing
faster (not slower) than `agent-cycle.sh` itself.

**Direction:** folds into `#1996`'s scope (decompose into named sub-steps, not further
file-splitting) — no new issue needed. Addressed by R-13.

**Status:** Reconfirmed, unchanged — 3rd consecutive round (2026-10-27, 2026-11-10, 2026-12-29).

### F-ARCH-03 — Cross-tool seam test coverage for `viewer_probe` tests only the reader's own fixture, not the writer's actual output shape · **Low** (informational)

**Evidence:** `test/pager-invariants.test.sh:413-440` exercises `pager_eval_viewer_probe_unanimous`
against hand-constructed fixtures (`$fleet_vp_all_failing`, `$fleet_vp_one_ok`, etc.) that
already assume the `.host.viewer_probe` nesting is correct — none of them is generated by
actually running `scripts/collect-host-facts.sh` and `scripts/publish-dashboard.sh`'s own
per-node JSON assembly. The nesting is independently confirmed correct by this review's own
reading of both sides (see Strengths above), so there is no live defect — but a future change to
either side's shape (e.g. `publish-dashboard.sh` renaming the `host` key, or
`collect-host-facts.sh` moving `viewer_probe` under a different parent) would not be caught by
this test, only by a live pager misfire.

**Impact:** low today — the seam is correct and unusually well-commented against the one known
historical mistake (the bare `.viewer_probe` reading, per `#2779`/`#2528`'s own issue text) — but
the test suite's defense is purely textual (the comment), not mechanical.

**Direction:** no urgent action; worth folding into whichever future test-coverage pass touches
`pager-invariants.sh`, by deriving at least one fixture from a real `publish-dashboard.sh`
row-assembly call rather than a synthetic literal.

**Status:** New this round.

## Code quality and maintainability (CODE)

**Strengths:** zero TODO/FIXME/HACK markers anywhere in `lib/`/`scripts/`/the three entrypoints
(confirmed again this round, `grep -rn "TODO\|FIXME\|HACK"` → 0 hits). `lib/model-id.sh` stays a
model of the house style: 16 functions, largest 68 lines, heavily commented. New modules sampled
fresh this round (`lib/host-facts-kubernetes.sh`, `scripts/collect-viewer-probe.sh`) hold the
same discipline: small single-purpose jq-wrapping functions, explicit fallback behaviour
documented inline, override hooks (`HOST_FACTS_K8S_CURL_CMD`) following the established
`*_CURL_CMD` naming precedent from `lib/image-drift.sh`/`lib/host-facts-compose.sh` rather than
inventing a new one.

### F-CODE-01 — `cfg()`/`expand_home()` duplication widens further; scope still undercounted even after last round's correction · **Low**

**Evidence:** re-counted fresh against current `HEAD` rather than trusting either round's prior
count:
- `cfg()` is independently defined (`^cfg() {`) in **15** files outside `lib/config-access.sh`
  itself: the 14 the 2026-11-10 review already found (`lib/claim.sh`,
  `scripts/sweep-orphan-branches.sh`, `scripts/sweep-closed-issues.sh`, `scripts/node-health.sh`,
  `scripts/release-pending-reservations.sh`, `scripts/sweep-human-visibility.sh`,
  `scripts/publish-dashboard.sh`, `scripts/constraint.sh`, `scripts/pickup-metrics.sh`,
  `scripts/item-lifecycle.sh`, `scripts/rotate-logs.sh`, `scripts/state-sync.sh`,
  `scripts/node-time-state.sh`, `scripts/doctor.sh`) plus one more that round's own
  `scripts/*.sh`-scoped grep could not have found: `deploy/docker/render-crontab.sh:132` — a
  file that predates the 2026-11-10 baseline untouched (`git log --diff-filter=A` shows it
  landed via `#60`, long before any review in this series), i.e. not new growth, a further scope
  correction.
- `expand_home()` is independently defined in **22** files outside the canonical one: the 20 the
  2026-11-10 review found, plus `deploy/docker/entrypoint.sh:?` and
  `deploy/docker/watchtower-pre-update.sh:?` — both also pre-existing (`#43`, `#89`
  respectively), likewise missed by a `scripts/`-only grep rather than newly added.
- Only **6** non-test files source `lib/config-access.sh` at all: the three entrypoints plus
  `scripts/collect-host-facts.sh` and `scripts/collect-viewer-probe.sh` (new this window) — one
  more than the 2026-11-10 review's count of 4, but still a small fraction of the ~37 files that
  need either helper.

Live state: `agent-ops#1755` confirmed `OPEN`, `updatedAt 2026-11-27`, `comments: 1` (no new
activity beyond the original filing).

**Impact:** unchanged in kind — `lib/config-access.sh`'s stated purpose holds for 6 files and is
reinvented independently in roughly 37 others, 7 of which (per the 2026-11-10 review's own
spot-check, unchanged this window) already diverge in stderr-suppression behaviour from the
canonical version. The true count is wider than even last round's own "scope correction"
stated, because that correction's own grep was still confined to `scripts/*.sh` and missed
`deploy/docker/*.sh`.

**Direction:** still addressed by R-17/`#1755` in principle; this round's correction is: widen
the issue's own scope note to also cover `deploy/docker/`, not just `lib/`/`scripts/`, so the
next person who works it does not reinvent a `scripts/`-only grep and undercount a third time.
No new issue filed, per the dedup-first rule.

**Status:** Partially addressed — the 2026-11-10 round widened the known scope from 2 files to
~15/~20; this round finds the real count is ~15/~22 once `deploy/docker/` is included, i.e. the
widening itself was still incomplete. No file has actually been migrated to source the canonical
helpers in either window.

### F-CODE-02 — Paginated-`gh`-fetch idiom: still no shared helper, and the duplication has grown past even the most recent live count · **Low**

**Evidence:** `grep -n "gh_paginated_fetch" --include=*.sh -r .` → zero matches; `lib/github-limit.sh`
(729 lines) still has no such function — only the unrelated rate-limit-retry `gh()` wrapper at
line 696. A fresh, broader grep for the underlying idiom (`api.*--paginate`, not just the
narrower comments/reviews/timeline shape `#1919` names) finds **76** matches across **34**
distinct files — up from the 13 files `#1919`'s own body cites and the "7+ call sites" the
2026-11-10 review's narrower grep found. The broader count includes files outside `#1919`'s
named set: `lib/gh-shim.sh`, `lib/labels.sh`, `lib/agent-supersession.sh`,
`scripts/gather-red-heads.sh`, `scripts/mine-merge-history.sh`,
`scripts/detect-classifier-escapes.sh`, `scripts/gather-findings.sh`,
`scripts/publish-tech-debt-archive.sh`, and more.

Live state: `agent-ops#1919` confirmed `OPEN`, `updatedAt 2026-11-28`, `comments: 1`. Its own
body already documents that two commits (`79e6353`, `40dcb65`) each added *another* instance in
this window, explicitly citing the existing idiom rather than extracting a helper — the issue's
own evidence shows the gap actively growing, not just sitting idle.

**Impact:** unchanged from the prior two rounds in kind, worse in scope: a correctness fix to
the pagination-aggregation approach (e.g. a change to how `gh api --paginate`'s per-page `--jq`
re-invocation is handled) must now be manually propagated to dozens of call sites, and two new
ones were added via copy-paste in just this window with an explicit comment acknowledging the
pattern rather than fixing it.

**Direction:** unchanged, addressed by R-20/`#1919`. Given the gap is demonstrably still
growing by copy-paste, worth flagging to the issue itself that its own "13+" estimate is now
materially stale (76 matches across 34 files for the broader idiom).

**Status:** Reconfirmed, unchanged — 3rd consecutive round (2026-09-28 original filing,
2026-11-10, 2026-12-29), with evidence the gap widened again in the intervening window.

### F-CODE-03 — `compute_skip_lists` and `gather_ordered_repos` are now among the repository's five largest functions, neither previously measured by this series · **Low**

**Evidence:** a fresh repo-wide function-length scan (`awk` over every top-level `name() { ...
}` block in `lib/*.sh` and `scripts/*.sh`) ranks, after the two R-13-tracked functions:
`lib/candidate-gather.sh:47269`'s `compute_skip_lists` at 909 lines and
`lib/candidate-gather.sh:46429`'s `gather_ordered_repos` at 839 lines — the file's own total is
1,998 lines, so these two functions alone account for 87% of it. `gather_ordered_repos` predates
this review series (from the original `#771` split, `aaa32f4c`); `compute_skip_lists` was 786
lines when `#1756` cited it in 2026-09-21 and is 909 now (+15.6%). Neither has shrunk or been
touched by a decomposition PR in the 83-commit window (`git log --oneline e2bae5e5..HEAD --
lib/candidate-gather.sh` shows only behavioural fixes: `a192377f`, `9524c1e7`-adjacent work, no
refactor commit).

**Impact:** `lib/candidate-gather.sh` is the same god-function-fills-its-file shape as
`lib/gather-phase.sh` (F-ARCH-02) and the two R-13-named functions, just not yet tracked by any
issue — see F-ARCH-01's note that `#1756`'s own prescribed follow-up to file this issue was
never completed.

**Direction:** file the issue `#1756` already asked for (see F-ARCH-01); fold into the same R-13
decomposition campaign once that lands, using the same `_standdown_*`/`_approver_*` naming
precedent.

**Status:** New this round (the function and its growth are not new, but this is the first time
this review series has measured and reported it as a tracked-size candidate in its own right).

### F-CODE-04 — Large CI/ops scripts: growth has resumed after last round's flattening · **Low**

**Evidence:** `scripts/publish-dashboard.sh` 4,754→4,823 lines this window (+1.5%, vs. +0.06%
the prior window) — modest acceleration, not yet concerning. `scripts/doctor.sh` 3,200→3,300
lines (+3.1%, vs. +1.3% the prior window) — a clearer re-acceleration. Both remain well short of
the growth rates the 2026-10-27 review originally flagged (+18.9%/+12.2%), so this is a mild
reversal of last round's "materially improved" framing, not a return to crisis.

**Impact:** consistent with F-CODE-02 — `publish-dashboard.sh`'s own `gh api --paginate` call
sites (part of the 76-match count above) remain one of the concrete places a shared helper would
shrink the file; the resumed growth makes that extraction marginally more valuable than it was
last round.

**Direction:** no new action; R-20's helper extraction (still not done) remains the mechanism
that would help here.

**Status:** Reconfirmed, unchanged in direction; growth rate ticked back up slightly this
window after one window of flattening.

### F-CODE-05 — `shellcheck disable` density concentrated in five files, dominated by a legitimate pattern · **Low** (informational)

**Evidence:** 261 `shellcheck disable` comments across 88 files in `lib/`+`scripts/`+the three
entrypoints. The top five by count: `lib/stage-run.sh` (18), `lib/cycle-state.sh` (15),
`lib/limit-detect.sh` (10), `lib/landing.sh` (10), `lib/candidate-gather.sh` (10) — the same file
already flagged in F-CODE-03 for its undecomposed functions, suggesting size and disable-density
correlate here as a rough complexity proxy, consistent with the checklist's intent in treating
disable-density as a complexity signal.

**Impact:** low — a spot sample of ~10 disables across these files (not exhaustively audited)
found each one annotated with the specific reason (e.g. "read by scripts/gather-merge-conflicts.sh
and lib/void-guard.sh, which source this file" at `lib/dependabot-bump.sh:18`), not a bare
blanket suppression. No evidence of disable-as-silence-the-linter misuse in the sample.

**Direction:** no action needed; noted as a complexity signal worth re-checking if any of the
five files' disable counts climbs sharply between rounds.

**Status:** New this round (not previously measured by this series).

## Security (SEC)

**Strengths:** `redact_add_literal`'s escaping bug (#1741) is fixed and has dedicated regression coverage (`test/redact.test.sh`); no untrusted issue/PR title or body text is spliced into a shell command string anywhere sampled (`lib/approver.sh` and peers pass titles through `jq --arg`, never string-built `bash -c`/`eval`); the dashboard's only `innerHTML`-assigning sink (`el()`'s `html` attribute) has zero live callers; CodeQL, shellcheck, commit-format and the `Build and test` matrix are all required status checks on the branch ruleset; `SECURITY.md` exists and is accurate.

### F-SEC-01 — `VERCEL_TOKEN`/`VERCEL_AUTOMATION_BYPASS_SECRET` still reach HTTP headers with no `redact_add_literal` registration · **High**

**Evidence:** `grep -rn "redact_add_literal" lib/ scripts/` returns calls only at `scripts/state-sync.sh:207` and `scripts/publish-dashboard.sh:335`, both for `notify_webhook_url`. `scripts/preview-deploy.sh:281` still does `-H "Authorization: Bearer $VERCEL_TOKEN"`, and line 306 reads `bypass="${VERCEL_AUTOMATION_BYPASS_SECRET:-}"` into a header shortly after — neither value is ever passed through `redact_add_literal` anywhere in the repo. `agent-ops#1752` (filed 2026-09-21, fully scoped by its own Refiner comment) remains **OPEN**, `updatedAt 2026-11-27`, one comment, no PR ever opened.

**Impact:** a live Vercel bearer token or bypass secret reaching a cycle transcript, diagnostic log, or (with `state_repo` configured) the pushed state-mirror would be stored in cleartext rather than masked — the one thing `lib/redact.sh` exists to prevent for every other runtime secret of this shape. Rate this on the credential-exposure harm it enables (leaking a live external credential past this project's own boundary), not discounted for the project's size.

**Direction:** call `redact_add_literal "$VERCEL_TOKEN"` and `redact_add_literal "$VERCEL_AUTOMATION_BYPASS_SECRET"` at `scripts/preview-deploy.sh`'s read sites, mirroring the `notify_webhook_url` pattern.

**Status:** Reconfirmed, unchanged — **4th consecutive review round** (2026-09-21, 2026-10-27, 2026-11-10, now 2026-12-29), identical code each time, no PR ever opened.

### F-SEC-02 — `site/package-lock.json`'s doc-site build tooling carries 13 known vulnerabilities (4 high), with no Dependabot coverage · **Medium**

**Evidence:** `cd site && npm audit` reports 13 vulnerabilities (9 moderate, 4 high): `astro`, `@astrojs/starlight`/`@astrojs/mdx` (moderate, via astro), `css-select` (**high**, via `css-what`/`domutils`), `css-what` (moderate, CSS-injection/ReDoS, GHSA-4x64-245j-54h4), `postcss-selector-parser` (moderate, ReDoS), `semver` (moderate, ReDoS) — several with `fixAvailable` (some `isSemVerMajor: true`). `.github/dependabot.yml` configures only `github-actions`, `docker-compose`, and `docker` (under `/deploy/docker`) — no `npm` ecosystem entry for `/site` at all.

**Impact:** build-time-only exposure (GitHub Pages docs site via `docs-site.yml`), lower practical risk than a runtime dependency of the same severity, but nothing in CI or Dependabot will ever flag a regression or newly-disclosed advisory here, unlike every other ecosystem in the repo.

**Direction:** add an `npm`/`/site` entry to `.github/dependabot.yml`; run `npm audit fix` for the non-breaking fixes and evaluate the major Astro/Starlight bump separately.

**Status:** New this round.

### F-SEC-03 — `san()` (`lib/claim-key.sh:17`) still has no explicit rejection of a bare `..` path segment · **Low**

**Evidence:** Code unchanged: `san() { local s="$1"; printf '%s' "${s//\//__}"; }`. Only two callers exist (`lib/claim.sh`, `scripts/sweep-orphan-branches.sh`, confirmed via repo-wide grep — no new caller since last round), both still append a suffix before use. `test/claim-key.test.sh` (new, confirms dedup — neither caller redefines `san()`) pins every real-caller shape but has no case for a bare `.`/`..` or a `../`-containing input. `agent-ops#1172` remains **OPEN**, `updatedAt 2026-11-20`.

**Impact:** low today (unexploitable by any live caller), but the property is unproven by test and would be silently inherited by any future caller that drops the suffix-appending habit.

**Direction:** add an explicit `.`/`..` rejection inside `san()` itself, plus regression tests for a bare `.`, bare `..`, and a `../`-containing pre-substitution input, per `#1172`'s acceptance criteria.

**Status:** Reconfirmed, unchanged — **4th consecutive review round** (2026-09-21, 2026-10-27, 2026-11-10, now 2026-12-29).

### F-SEC-04 — Four consecutive unchanged rounds on an already-scoped, two-line, High-severity fix is itself a process failure · **High** (process finding)

**Evidence:** F-SEC-01 (`#1752`) has been reported with working fix instructions already in its own issue comment, across four review rounds spanning 3+ months, with zero PRs opened. The fix is two `redact_add_literal` calls following a pattern already landed twice in the same file family — not a scoping disagreement, not blocked on a dependency.

**Impact:** indicates whatever mechanism is supposed to convert a correctly-scoped, High-severity, small-effort finding into a landed fix is not doing so for this item — worth the maintainer's attention independent of the Vercel gap itself, since the same selection/priority gap could be silently stalling other scoped High items.

**Direction:** land F-SEC-01's fix; separately, check why `#1752` has gone four rounds unpicked despite being fully actionable.

**Status:** New this round (a finding about the *pattern*, distinct from F-SEC-01's finding about the *code*).

### F-SEC-05 — `#2813` (backgrounded-wait-guard hook-ownership hardening) now closed · **RESOLVED this round**

**Evidence:** `gh issue view 2813` → `"state":"CLOSED"`, `updatedAt 2026-11-11`. The 2026-11-10 review's F-SEC-10 had flagged this open despite five prior autonomous "already implemented" re-confirmations; it closed shortly after that review, consistent with `.github/workflows/build-image.yml` lines ~460-466 already asserting root ownership/non-writability (PR #2812).

**Impact:** none remaining — always a bookkeeping gap, not a code defect.

**Direction:** none needed.

**Status:** RESOLVED this round.

## Testing and quality assurance (TEST)

**Strengths:** the suite grew from 281 to 300 `test/*.test.sh` files (≈130K lines) over the 7-week window, with no real network calls detected in any sampled file; CI genuinely gates on it — `.github/workflows/build-image.yml`'s "Build and test (linux/amd64)" and "(linux/arm64)" jobs run the full in-image `test/` suite and both are **required status checks** on the branch ruleset (confirmed via `gh api repos/Pullwright/agent-ops/rulesets/18857310`), so a PR cannot merge with a failing suite on either architecture; the riskiest paths sampled (redaction, claim-key sanitisation, approver verdict title-handling) all have dedicated, behaviour-asserting test files.

**Scope limitation:** per this round's instructions, the Dockerized suite itself was **not run** this round — the "CI genuinely gates on it" claim above is from reading the workflow definition and ruleset, not from executing the suite locally. Whether the 300 files currently pass in the image was not independently re-verified this round.

### F-TEST-01 — `#1757`'s own acceptance criteria for `lib/redact.sh` coverage are only half-met · **Medium**

**Evidence:** `test/redact.test.sh` exists (107 lines) but covers only `redact_add_literal`'s placeholder-escaping bug (`#1741`) — five assertions on `&`/`\`/`#`-containing placeholders plus the empty-value no-op. None of the six fixed shape rules in `REDACT_SED_ARGS` (`lib/redact.sh:20-26`: `gh[pousr]_…`, `github_pat_…`, `sk-(ant-|proj-)?…`, `Bearer …`/`token …`, the two home-path rules) is exercised against a matching example, and `redact_add_literal`'s newline no-op (`lib/redact.sh:68-72`) has no test — both explicitly named in `#1757`'s in-scope item 1. Item 2 of `#1757` *was* done: `test/publish-dashboard.test.sh:4203-4248` now has both the webhook-literal masked-case and newline-no-op assertions against the dashboard's published output.

**Impact:** the mechanism F-SEC-01 would extend (`redact_add_literal`) and the shape rules every other secret currently relies on remain unpinned at the unit level — a future refactor of `REDACT_SED_ARGS` or the newline guard could silently break shape-based redaction with no test catching it.

**Direction:** add the shape-rule and newline-no-op cases to `test/redact.test.sh` itself, per `#1757`'s item 1 (the dashboard-level item 2 is already done).

**Status:** Partially addressed — new test file landed, but only the narrower escaping-bug half of `#1757`'s scope; the originally-cited shape-rule/newline gap (F-TEST-04 at 2026-11-10) remains open.

### F-TEST-02 — No coverage-measurement tooling exists for the Bash test suite · **Medium**

**Evidence:** `agent-ops#2695` remains **OPEN**, `updatedAt 2026-12-01`, title now reads "No quantitative test-coverage floor exists, and the explicit hand-off to re-file this as its own item was itself dropped" — no PR against it. No `kcov`/`bashcov` integration or `--coverage` flag exists in `scripts/run-tests.sh`.

**Impact:** test investment (300 files, ~130K lines) is real but unmeasured — there is no mechanical way to know whether a risky new code path (e.g. a new `lib/pager-invariants.sh` invariant) actually got test coverage versus merely "a test file exists somewhere nearby."

**Direction:** execute the kcov/bashcov evaluation `#2695` already scopes against the Docker-based test harness; add a `--coverage` flag and an initial (generous) ratchet floor.

**Status:** Reconfirmed, unchanged.

### F-TEST-03 — The known-flaky `run_window 20` launcher-window assertion is still unfixed, now relocated by an unrelated refactor · **Low**

**Evidence:** `agent-ops#1205` remains **OPEN**, `updatedAt 2026-11-21`, with a fully-scoped one-line fix (`run_window 20` → `run_window 30`, mirroring the sibling fix already landed in `state-sync.test.sh` per `#1722`) sitting in its own comment thread, unapplied. Commit `392e64f2` ("test(publish-dashboard): split launcher cadence tests out of publish-dashboard.test.sh", #3082) moved the assertion out of `test/publish-dashboard.test.sh:1548` into the new `test/publish-dashboard-launcher-ticks.test.sh:121`, still calling `run_window 20` unchanged — the split did not apply the known fix even though it touched the exact line.

**Impact:** low — a known, intermittent CI flake, not a correctness gap — but notable that a commit that directly relocated this code was an opportunity to apply the already-proven fix and didn't.

**Direction:** apply `#1205`'s already-specified `run_window 20` → `30` change at the assertion's new location, `test/publish-dashboard-launcher-ticks.test.sh:121`.

**Status:** Reconfirmed, unchanged — code relocated but not fixed; this is the 3rd+ consecutive round.

### F-TEST-04 — `#1036` (stale issue describing already-fixed pagination work) is now closed with resolution evidence · **RESOLVED this round**

**Evidence:** `gh issue view 1036` → `"state":"CLOSED"`, `updatedAt 2026-12-23`. Its closing comment (2026-12-23, `pullwright-author`) cites the actual fix — `scripts/gather-source-state.sh` reading the open-issue digest via `api_json_paged` (paginated), landed by PR #1165 (merged 2026-09-05) — and names the regression test (`test/gather-source-state.test.sh`, a 1500-issue fixture spanning all pages). This matches exactly what the 2026-11-10 review's F-TEST-06 asked the maintainer to do.

**Impact:** none remaining; this was a bookkeeping gap, not a code defect — the underlying pagination fix has been on `main` since 2026-09-05.

**Direction:** none needed.

**Status:** RESOLVED this round.

### F-TEST-05 — Fixed-duration-sleep test pattern continues to grow in `state-sync.test.sh` · **Low** (watch-only)

**Evidence:** `test/stage-boundary.test.sh` still has 23 `sleep` calls (flat). `test/state-sync.test.sh` now has 27 `sleep` calls, up from 23 at the 2026-11-10 baseline (which was itself up from 18 at the prior baseline) — continued growth tracking ongoing state-sync/hooks feature work.

**Impact:** low individually, but a test suite that checks process-table/timing state via real sleeps rather than a deterministic signal is inherently more flake-prone as it grows, and this file is the single fastest-growing instance of the pattern across two consecutive review windows.

**Direction:** no immediate action required; when F-TEST-03's fix pattern (or any more general fix) is eventually generalized, state-sync.test.sh's sleep count is the best candidate to fold in given its growth rate.

**Status:** Reconfirmed, unchanged — continued growth trend, not a new defect.

## Dependencies and supply chain (DEPS)

**Strengths:** Dependabot still covers all three ecosystems that admit it via
`.github/dependabot.yml` (`github-actions`, `docker-compose`, `docker`, all weekly,
`open-pull-requests-limit: 5`), and is demonstrably live this window: 9 Dependabot PRs merged
(`#2804`, `#2961`-`#2965`, `#3057`, `#3058`) plus one currently open and green
(`#3155`, tailscale sidecar bump, created 2026-12-21). No Python dependency manifest exists
anywhere in the repo (`find . -iname "requirements*.txt" -o -iname "Pipfile" -o -iname
"pyproject.toml"` → nothing) — `python3` is an apt-installed interpreter with no pip packages,
so the dependency surface is narrower than a typical polyglot project. The project's own
licence (`LICENCE`: MIT, explicitly provisional pending a future move to FSL-1.1-ALv2) is
compatible with the `site/` npm toolchain's licence mix, which a full scan of
`site/package-lock.json` (424 packages) found to be overwhelmingly permissive (355 MIT, 16
Apache-2.0, 9 BSD-2-Clause, 8 ISC, 3 BSD-3-Clause, 2 CC0-1.0, 1 0BSD) with a minority
weak-copyleft tail (12 MPL-2.0, 10 LGPL-3.0-or-later, several `Apache-2.0 AND
LGPL-3.0-or-later`); all of these are build-time-only devDependencies of a static-site
generator (nothing from `site/` ships inside the `agent-ops` Docker image — see
`.dockerignore`/`scripts/is-docs-only.sh`), so none of them is linked into or distributed with
the project's own MIT-licensed code, and none raises a live compatibility conflict.

### F-DEPS-01 — The toolchain drift detector correctly files but the fleet does not merge the fix, and drift has now compounded across all four pins · **Medium** (escalated from informational)

**Evidence:** `scripts/check-docker-toolchain-drift.sh` and its workflow
(`.github/workflows/docker-toolchain-drift.yml`, daily at 04:41 UTC) are confirmed still working
exactly as designed — by design, it only ever files/updates an issue, never a PR (`#2708`'s own
decide-tactical decision, re-confirmed unchanged in the script's header comment). The 2026-11-10
review rated this purely informational ("a reasoned, documented design choice, not a gap") on
the strength of five bump commits that window, each closing a drift issue within 1-9 days.

That pattern has broken down since: the current drift issue, `agent-ops#2946` ("Docker
toolchain pins have drifted from upstream"), was filed 2026-11-14 and is still **OPEN** 45 days
later, `updatedAt 2026-12-28` (the most recent scheduled run). It carries **44 comments** — one
per daily re-run, each re-stating the same unaddressed drift rather than a human/pipeline fix
landing. The drift itself has compounded across all four pins, not just the one first reported:
the issue's own latest comment (run `52306484894`) reports:
- `SUPERCRONIC_VERSION`: pinned `v0.2.51`, upstream `v0.2.52`
- `SHELLCHECK_VERSION`: pinned `v0.11.0`, upstream `v0.12.0`
- `CLAUDE_CODE_VERSION`: pinned `2.1.322`, upstream `2.1.358` (36 patch releases behind)
- `GROK_BUILD_VERSION`: pinned `1.0.77`, upstream `1.0.116` (39 releases behind)

Confirmed against `deploy/docker/Dockerfile:40,48,55,59` — all four pins match exactly what the
issue reports as stale. Only one bump commit landed in the entire 83-commit window
(`33269e06`, `CLAUDE_CODE_VERSION` to `2.1.322`, 2026-10-?? — itself now already superseded by
36 releases), and it predates `#2946`'s filing.

**Impact:** the detection half of this mechanism works exactly as designed and intended by
`#2708`'s decision — this is not a code defect. But the *consequence* of that design choice (an
issue that nothing ever closes without a human/pipeline picking it up as ordinary implementer
work) has now manifested concretely: a toolchain pin carrying the pipeline's own CLI
(`CLAUDE_CODE_VERSION`, "the dependency with the deepest reach on a node" per the Dockerfile's
own comment) has gone unbumped for 45+ days and 36 releases, missing however many of those
releases' own fixes. This is bounded by the project's own scope (a self-hosted pin, not a
third-party-facing exposure), so it is rated on ordinary maturity grounds, not the
dangerous-defect exception.

**Direction:** `#2708`'s "file an issue, let ordinary selection pick it up" design assumed the
backlog's normal throughput would clear it in days, as it did five times running at the prior
review. That assumption no longer holds for this issue. Worth a narrowly-scoped follow-up:
either tighten `#2708`'s own policy (e.g. escalate a drift issue open past some multiple of the
daily schedule into a higher-priority label) or simply treat `#2946` as overdue implementer work
now, independent of any policy change.

**Status:** Partially addressed — re-classified from the prior round's "informational, no
severity" (the design choice itself is still sound and unchanged) to a substantive Medium
finding, because this round's evidence (45 days open, 44 unresolved daily comments, drift
compounding across all four pins) shows the *downstream* assumption the design relied on has
broken, which is new evidence not available at the 2026-11-10 review.

### F-DEPS-02 — The Starlight docs site's own npm dependencies have no scheduled version-update coverage; a live two-CVE security fix has sat open, green, and unreviewed for 6 days · **Medium**

**Evidence:** `.github/dependabot.yml` has exactly three `updates` entries
(`github-actions`, `docker-compose`, `docker`) — no `npm`/`npm_and_yarn` entry for `/site`,
confirmed by re-reading the file byte-for-byte (`cat -A`) and its full git history (3 commits,
none adding an npm entry). Despite this, Dependabot-authored PRs for `/site`'s npm dependencies
do appear: PR `#2933` (merged 2026-11-14, routine `astro` 7.4.2→7.4.12 patch bump) and PR
`#3186` (opened 2026-12-23, still **OPEN**), both titled in Dependabot's "npm_and_yarn group"
convention. `#3186`'s own body is explicit that it is a **security** fix: it bumps `parse5`
7.3.0→8.1.1 and `postcss-selector-parser` (transitive dependencies of `astro`/`starlight`,
neither listed directly in `site/package.json`), citing `CVE-2026-133245` and `CVE-2026-133244`
in parse5's own release notes ("nineteen security-relevant issues... everyone who runs parse5 on
untrusted input should update").

`#3186` is fully green (`gh pr view 3186 --json statusCheckRollup` → 17/17 checks `SUCCESS`,
2 `SKIPPED` deploy-only jobs) with **zero reviews and zero comments**, sitting unmerged 6 days
as of this review.

Because no `npm` ecosystem is configured for version updates, these PRs can only be explained by
GitHub's independent Dependabot security-alert mechanism (which fires for any ecosystem with a
detected manifest/lockfile, regardless of `dependabot.yml`'s own version-update config) — `#2933`
not citing a CVE in its own body is consistent with Dependabot occasionally bundling a routine
companion bump alongside a security-triggered PR. Either way, the operative fact is unchanged:
routine npm staleness (a major-version lag, a patch release with no CVE) for `site/`'s four
direct dependencies (`@astrojs/starlight`, `astro`, `starlight-links-validator`,
`starlight-llms-txt`) has no scheduled check at all — only a reported vulnerability triggers a
PR.

**Impact:** `parse5` here is a *build-time* HTML parser processing this project's own trusted
markdown/doc content, not attacker-controlled input, so the two CVEs' real-world exploitability
in this specific usage is low — correctly not escalated past the project's own maturity under
the dangerous-defect test, since the harm here *is* bounded by this project's own scope (a
build pipeline over first-party content). The more durable issue is structural: `site/` is a
dependency surface introduced this review window (`93f8815d`) with no routine update schedule,
unlike every other ecosystem Dependabot already covers — and even the one security-relevant fix
that did surface sat fully green and unreviewed for a week, the same "ready fix, no review
attention" pattern this series has flagged before in other dimensions (F-SEC-09, the prior
round's `#2946`-adjacent finding).

**Direction:** add an `npm`/`directory: "/site"` entry to `.github/dependabot.yml`, matching the
weekly cadence and `open-pull-requests-limit: 5` already used for the other three ecosystems;
separately, merge `#3186` (it is green and trivial).

**Status:** New this round — `site/` and its npm dependency surface did not exist at the
2026-11-10 baseline review.

### F-DEPS-03 — RESOLVED, reconfirmed

`.github/dependabot.yml`'s `docker` ecosystem entry for `/deploy/docker` (closing the prior
`F-DEPS-05`) remains in place and demonstrably live (the tailscale-sidecar bump chain above).
No regression found.

## Tooling and developer experience (TOOL)

**Strengths:** The test runner has a Docker-free `--list` fast path, and the contributor guide names the environment traps (host `jq` 1.6 vs 1.7, host `shellcheck` 0.8 vs CI's 0.11.0, `docker exec` vs `docker run`). `scripts/is-docs-only.sh` predicts whether a branch builds an image or runs the suite. The docs site builds locally with one documented command.

### F-TOOL-01 — No `.editorconfig`, `.shellcheckrc`, Makefile, or editor config · **Low**

**Evidence:** `find . -iname ".editorconfig" -not -path "./.git/*"` returns nothing. `ls -a` shows no `.editorconfig`, `.shellcheckrc`, `Makefile`, `.devcontainer/` or `.vscode/`. `agent-ops#1758` is `OPEN`, last updated 2026-11-27.

**Impact:** Indentation, final-newline and line-ending conventions across about 100 Bash scripts, 18 workflows and `site/` rest on reviewer memory. The shellcheck version split in `docs/guides/contributing/README.md` is the kind of drift a checked-in `.shellcheckrc` would narrow.

**Direction:** Land R-16 (`#1758`): a standard `.editorconfig` and a `.shellcheckrc` mirroring `scripts/lint-shell.sh`.

**Status:** Reconfirmed, unchanged — present in the 2026-10-27 and 2026-11-10 rounds and this one (at least the 3rd consecutive round).

### F-TOOL-02 — Actions `uses:` lines are mostly still mutable tags · **Medium**

**Evidence:** See F-CI-03. 5 of 32 `uses:` lines are SHA-pinned, all in `.github/workflows/docs-site.yml`; the other 27 use tags (`actions/checkout@v7`, `docker/build-push-action@v7`, `github/codeql-action/analyze@v4`, and so on). `agent-ops#1918` is `OPEN`, last updated 2026-11-28.

**Impact:** A re-tagged upstream action still runs in jobs that hold `packages: write` (GHCR publish in `build-image.yml`). The docs-site workflow shows the SHA form already works here, so the remaining cost is mechanical.

**Direction:** Land R-07 (`#1918`), as in F-CI-03.

**Status:** Partially addressed — 5 of 32 SHA-pinned (previously 0 of 27), all from the new docs-site workflow; the build, test and publish lines are unchanged.

### F-TOOL-03 — Contributor setup spans several documents with no prerequisites list · **Low**

**Evidence:** `CONTRIBUTING.md` is nine lines of pointers. The guide's "Development environment setup" section covers the test runner and docs tooling but lists no prerequisites (Docker, `jq`, `gh`, Node 24, `shellcheck`). The hook opt-in `git config core.hooksPath .githooks` appears only in `AGENTS.md:136` and `.githooks/check-commit-format.sh:8`. `site/` is built with `cd site && npm ci && npm run build`, but nothing pins Node locally (no `site/.nvmrc`, no `engines` in `site/package.json`), while `.github/workflows/docs-site.yml:59` pins Node 24. `sync-docs.mjs` refuses a shallow clone, so the documented build fails for anyone who used `--depth 1`.

**Impact:** A newcomer's first session goes to discovering that the suite needs Docker, that hooks are inactive until configured, and that the site build needs full history. None of these failures names its own cause.

**Direction:** Add a prerequisites-and-first-run checklist to the contributor guide, and add `site/.nvmrc` containing `24`.

**Status:** New this round.

## CI/CD and release engineering (CI)

**Strengths:** Gating is broad: shellcheck plus `lint-shell.sh`, the test suite run inside the built image, toolchain and crontab verification, docs checks, closing-keyword, commit-format, and `merge_group:` triggers on every required check. Trivy scanning landed report-only (F-CI-09 from the prior round, still resolved). The docs-site build fails on a broken internal link, and Pages deployments are serialised (`845db06a`). Rollback is documented via SHA-tagged images (`docs/guides/operating/install-a-node.md:122`).

### F-CI-01 — `toc` is still not a required status check; `spec` now is (R-03) · **Medium**

**Evidence:** `gh api repos/Pullwright/agent-ops/rulesets/18857310` lists required contexts including `spec` and `docs`, but not `toc`. The ruleset's `updated_at` is 2026-11-10T19:38:07Z, the same minute window as `#2578` closing at 19:39:07Z. `.github/workflows/toc.yml:22` already has `merge_group:`. `agent-ops#2117` is still `OPEN` (last updated 2026-11-29), but its title's premise (no `merge_group:` trigger) is now false.

**Impact:** A PR with a stale table of contents can still merge.

**Direction:** Add `toc` to ruleset `18857310`'s required contexts, then retitle or close `#2117`.

**Status:** Partially addressed — the `spec` half is RESOLVED (verified live via the API, which this sandbox could query); the `toc` half is open. The prior round's "spec absent" reading was accurate at its own read time, and the ruleset changed the same day.

### F-CI-02 — Dashboard issue listing still displays only 30 rows (R-04) · **Low**

**Evidence:** `scripts/publish-dashboard.sh:3437`: `gh_call api "repos/$slug/issues?state=open&per_page=30"`, with no `--paginate`. A separate search call at `:3465` supplies the true total, which flows to `issues_total` (`:3534`) and is shown as "N open issues" in `dashboard/index.html:3173`. Live: `search/issues?q=repo:Pullwright/agent-ops+type:issue+state:open` returns `total_count` 688. `agent-ops#1171` is `OPEN`, last updated 2026-11-20. The sibling `api_json_paged` helper exists at `scripts/gather-source-state.sh:119`.

**Impact:** The count is now correct, but the Priority rows and bands cover only the first 30 issues by creation order, about 658 issues short.

**Direction:** Paginate per `#1171`'s spec, or document an explicit row cap and render the "N of M" indicator.

**Status:** Partially addressed — the total is now correct; the row list remains capped at 30.

### F-CI-03 — Actions pinning to commit SHAs (R-07) · **Medium**

**Evidence:** 18 workflow files; 17 contain `uses:`, totalling 32 lines. Five are SHA-pinned, all in `.github/workflows/docs-site.yml` (`actions/checkout`, `setup-node`, `configure-pages`, `upload-pages-artifact`, `deploy-pages`). The other 27 are tag-pinned, and `.github/dependabot.yml:3` already covers the `github-actions` ecosystem, so it would maintain SHA pins. `agent-ops#1918` is `OPEN`, last updated 2026-11-28.

**Impact:** Unchanged in substance. Pins are mutable and the highest-privilege jobs (GHCR publish, Pages deploy) use them.

**Direction:** Convert the remaining 27 lines as `uses: owner/action@<sha> # vN`, with Dependabot keeping them current.

**Status:** Partially addressed — 5 of 32 (previously 0 of 27).

### F-CI-04 — Reviewer stage still cannot read a failing CI log (R-08) · **Medium**

**Evidence:** `grep -n "gh run view\|--log" prompts/reviewer.md` returns nothing. `prompts/implementer.md:308` still carries the only route. `agent-ops#1496` is `OPEN`, two comments, last updated 2026-11-23.

**Impact:** Every CI flake costs a full re-run and an empty commit, and the Reviewer cannot diagnose a failure it is judging.

**Direction:** Mirror the implementer's `gh run view --log` route into `prompts/reviewer.md`, after confirming the Reviewer's credentials cover it.

**Status:** Reconfirmed, unchanged — at least the 3rd consecutive round.

### F-CI-05 — The scheduled CHANGELOG roll has still produced no PR (R-09) · **Medium**

**Evidence:** `gh api "search/issues?q=repo:Pullwright/agent-ops+head:changelog-roll" --jq .total_count` returns `0`. No merged or open PR has a `changelog-roll` head; the changelog-related PRs are `#1824` and `#1842`, both merged in September. `CHANGELOG.md` contains no `<!-- changelog:assembled-through sha=… -->` marker, so the migration commit `MIGRATION_SHA` (`scripts/roll-changelog.sh:105`) never reached `main`, and `grep -c "^## \[" CHANGELOG.md` returns 1. `agent-ops#1846` is `OPEN` (last updated 2026-11-27) and `#1848` is `OPEN` (last updated 2026-09-24). The roll is scheduled by the node crontab (`deploy/docker/crontab.tmpl:160`), not by Actions. The roll's first run would produce a diff and open a PR, so zero PRs means it is not running, is failing before the PR step, or its cron line is absent. Its `changelog-roll.log` lives on a fleet node that this sandbox cannot reach.

**Impact:** The changelog discipline in `AGENTS.md` ("release pull request, or the scheduled roll") has no working path, and `CHANGELOG.md` has never been rolled.

**Direction:** On a fleet node, check that the `changelog-roll` cron line is installed and read `changelog-roll.log` for the last scheduled run. That step needs node access the review does not have.

**Status:** Reconfirmed, unchanged — 0 PRs, both sub-bugs open; at least the 3rd consecutive round. Node-side status could not be verified from here.

### F-CI-06 — No secret-scanning gate in CI; CodeQL covers only Actions · **Low**

**Evidence:** `grep -rli "gitleaks\|trufflehog\|secret-scan\|detect-secrets" .github .githooks scripts` returns nothing. `.github/workflows/codeql.yml:38` analyses only `actions`, and Bash is not a CodeQL language. The install guide has operators place a GitHub PAT in `.env`.

**Impact:** A token accidentally committed to a file would be caught only by GitHub's own push protection, which could not be verified from here.

**Direction:** Add a gitleaks (or equivalent) job as a required check, or confirm and document push protection. Owner/admin check needed for the push-protection setting.

**Status:** New this round.

### F-CI-07 — Base and sidecar images are not digest-pinned · **Low**

**Evidence:** `deploy/docker/Dockerfile:25`: `FROM ubuntu:24.04`. `deploy/docker/compose.yaml:1131`: `containrrr/watchtower:1.7.1`. `compose.yaml:825`: `tailscale/tailscale:v1.106.4`. `compose.yaml:187`: `${AGENT_OPS_IMAGE:-ghcr.io/pullwright/agent-ops:latest}`. `docker-toolchain-drift.yml` checks only the four hand-pinned `ARG` versions.

**Impact:** Rebuilds of the same commit can yield different images as upstream tags move. Watchtower updates the scheduler's container, so an unpinned sidecar sits on the update path.

**Direction:** Pin `FROM` and the sidecars by digest, and let the existing `docker` Dependabot ecosystem (`/deploy/docker`) update the digests.

**Status:** New this round.

### F-CI-08 — Node-image pipeline runs about an hour per change · **Low**

**Evidence:** `gh run list --branch main --workflow "Build the node image"` (3 recent runs; 2 completed successfully, 1 still in progress) has a median wall time of about 55 minutes. The build-and-test job's `timeout-minutes` is 90 (`.github/workflows/build-image.yml:273`). The contributor guide says the suite takes about 20 minutes. Sample size is three, so treat this as indicative.

**Impact:** Any PR touching image-delivered paths waits roughly an hour for its merge-queue check, and the queue serialises behind it.

**Direction:** Pull per-job durations with `gh run view <id> --json jobs` and see which step dominates before changing anything.

**Status:** New this round (indicative only).

## Performance and scalability (PERF)

**Strengths:** The prior round's F-PERF-01 to -03 remain resolved. The #2429 series removed some union reads: the no-op tick builds no union, and the crash-loop reader uses a declared-type prefilter (`de4ecc90`, `#3222`). Fleet reads use stat-before-read cache keys, and probes are timeout-bounded.

### F-PERF-01 — A local dashboard tick still makes about eight full passes over the fleet-log union (R-10) · **Medium**

**Evidence:** `scripts/publish-dashboard.sh:1201`: `read_events "$raw_events_jsonl" > "$events_jsonl"` parses the whole union every tick. The cycle-id scan (`:1362`, `:1396`) and the per-node readers enumerated in `#2434`'s body still read the whole union. The #2429 work reduced the crash-loop and no-op paths only. `agent-ops#2434` is `OPEN`, one comment, last updated 2026-12-01, with no linked PR. Its body records 124 MB (2026-10-16), growing 3 to 4.7 MB per day.

**Impact:** Local-tick cost grows with the fleet's total history on the common-case tick, which is most ticks.

**Direction:** Execute one of `#2434`'s three documented candidates (recency-suffix reads with whole-union fallback, bounding the per-cycle summary, or an incremental parse cache).

**Status:** Partially addressed — the #2429 series reduced some passes; the roughly eight-pass residue and `#2434` are unchanged.

### F-PERF-02 — Never-rotated fleet logs and Claude transcripts grow without bound on node disks · **Medium**

**Evidence:** `scripts/rotate-logs.sh:62-63` and `:93-94` say `log.jsonl`, `review-log.jsonl`, `monitor-log.jsonl` and `revert-rate.jsonl` are never rotated. `docs/reference/configuration.md:42` documents `analytics_retained_days` with default `0`, and states that nothing yet enforces an expiry against it. `agent-ops#1928` (Claude transcript directory grows 1.3 to 1.4 GB per VM node in six weeks, on the `claude-config` volume) is `OPEN`. `#1930` (the pressure valve cannot shed these) and `#1935` (the valve judges against the raw floor, not the effective threshold) are `OPEN`. `#614` (D21 analytics retention) is `OPEN`. `#1930` records that `poetic-vm-1` already filled its disk on 2026-09-28.

**Impact:** A node's disk fills on a timeline of months, and the pressure valve that should protect it cannot reach the largest store.

**Direction:** Decide D21 retention and enforce `analytics_retained_days`, bound the transcript volume, and fix the valve's threshold, as the specs on `#1928`, `#1930` and `#1935` describe.

**Status:** New this round as a consolidated finding; the constituent issues are open and were filed before this round.

### F-PERF-03 — `LANE_CLOSURE_CACHE` (`#3191`) is not present on HEAD · **Low**

**Evidence:** `grep -rn "CLOSURE_CACHE\|lane_closure"` across the tree (excluding `docs/`) returns nothing. `agent-ops#3191` (filed 2026-12-23) describes the cache as inert because every caller runs it in a subshell. Its likely home is `agent-ops#3190` (`feat(limit): close a credit-mix lane...`), which is `OPEN`.

**Impact:** Not a defect on this HEAD. If `#3190` merges with the cache as described, the per-launch ledger fold would run on every launch rather than once per cycle.

**Direction:** Re-check when `#3190` merges, and fix the subshell invocation before it does.

**Status:** Watch item — not reproducible on HEAD.

## Usability and accessibility (UX)

**Strengths:** the cycle entry points and main operator scripts print thorough usage and exit 0 on `--help`. The dashboard has real keyboard support (`dashboard/index.html:355-371`: tabindex, Enter/Space, Escape closes TOC and PR card, labelled buttons).

### F-UX-01 — `publish-dashboard.sh --help` is silently swallowed and runs a full publish · **Medium**

**Evidence:** `scripts/publish-dashboard.sh:204-208` `*) shift ;;` catch-all unchanged. Live: `--help` ran a publish until killed at 20 s (exit 124), no usage. `#1753` OPEN.

**Impact:** an operator asking for help triggers the publisher (GitHub reads, state and dashboard writes) with no warning.

**Direction:** add `-h|--help) usage; exit 0`; make the catch-all exit 64 with a message (R-05, `#1753`).

**Status:** Reconfirmed, unchanged — carried in six prior rounds since 2026-08-23; this is the seventh.

### F-UX-02 — `monitor-cycle.sh` has no `-h`/`--help` · **Low**

**Evidence:** `monitor-cycle.sh:164`. Live: exit 64, "unknown argument: --help", no usage.

**Impact:** the failure is loud and the exit code correct, but the tool cannot describe its own flags.

**Direction:** add a `-h|--help` case with usage, matching `agent-cycle.sh` (R-05, `#1753`).

**Status:** Reconfirmed, unchanged — present in 2026-08-23, 09-28, 10-27, 11-10 records and this round.

### F-UX-03 — `check-docs.sh` has no `--help`; `doctor.sh --help` writes usage to stderr · **Low**

**Evidence:** `scripts/check-docs.sh:71-79`: `--help` falls to `usage`, printing one line to stderr and exiting 2. `scripts/doctor.sh:169` exits 0 on `--help`, but the usage goes to stderr; `doctor.sh --help 2>/dev/null` prints nothing. This corrects the prior round, which called `check-docs.sh --help` clean.

**Impact:** `doctor.sh --help | less` captures nothing; `check-docs.sh --help` reads as an error.

**Direction:** send doctor usage to stdout; give check-docs a `-h|--help` case printing its header description, exit 0.

**Status:** New this round.

### F-UX-04 — Dashboard table rows override native semantics with `role="button"` · **Low**

**Evidence:** `dashboard/index.html:355-371` `makeActivatable()` sets `role="button"` and `tabindex="0"`, applied to `<tr class="clickable">` at about lines 2851-2857 and 3023. Column headers are `th` elements.

**Impact:** screen readers announce each data row as one button, losing row-to-header association for the cycles and other row tables. Keyboard operation works. Source-only; not checked in a browser.

**Direction:** put tabindex and activation on an inner control in the first cell with `aria-expanded`; leave the `<tr>` with its native role.

**Status:** New this round.

## Documentation (DOC)

**Strengths:** `README.md` links all resolve; its Starlight URL matches `site/astro.config.mjs`. All 145 distinct backtick file paths in `docs/README.md` exist. The contributing guide's test procedure matches `run-tests.sh --help`. The Starlight site uses `starlight-links-validator` and a SHA-pinned workflow. The site build itself was not run (no `node_modules`); this is config-only verification.

### F-DOC-01 — The documentation map has no hyperlinks; its 179 file references are not clickable on the public site · **Medium**

**Evidence:** `docs/README.md` has zero `](` links and 179 backtick paths (e.g., line 196). `site/scripts/sync-docs.mjs:175-176` publishes it as `/map/`; `rewriteLinks` (line 254) rewrites only real links, so code spans stay inert. The README calls the site "navigable".

**Impact:** the designated entry point cannot be followed on the public site, and the link validator cannot check its paths, so a renamed file leaves a dead reference the build misses.

**Direction:** convert the path spans to relative Markdown links; have `check-docs.sh` fail a backtick path in the map that does not exist.

**Status:** New this round.

### F-DOC-02 — Spec-split rename-during-split is unreverted and has no mechanical guard (R-12) · **Medium**

**Evidence:** commit `9235549` (PR `#2665`, merged 2026-10-25) split `the-script-09.md`; the pre-split `the-script-10.md` content now sits in `the-script-12.md` (`git show 9235549^:…/the-script-10.md` header `part 10 of 11; 60–69`; current `-12.md` header `part 12 of 14`; the first diff hunk differs only in that header). `-10` and `-11` hold other content. The rule at `docs/guides/contributing/README.md:247` ("Never rename or renumber existing files when splitting") is violated. `#2694` OPEN (updated 2026-12-01). Neither `check-docs.sh` nor `spec.sh` detects a removed pre-existing path; `spec.sh check` passes.

**Impact:** a concurrent edit made against old numbering would silently land in the wrong content.

**Direction:** revert the two moves; add the base/head path-removal check from `#2694`.

**Status:** Reconfirmed, unchanged — third consecutive round (first 2026-10-27).

### F-DOC-03 — `docs/README.md`'s "permanent guard" claim (F-DOC-06 / R-03) · **Medium (prior)**

**Evidence:** `docs/README.md:511` claims `spec.sh check` is the permanent guard. Ruleset `18857310`'s required checks now include `spec` (live `gh api`); `#2578` is CLOSED. `toc` (`#2117`, OPEN) is still not required, but no doc claims it is.

**Impact:** none; the sentence is accurate.

**Direction:** none.

**Status:** RESOLVED this round (the `spec` half of R-03). Excluded from the severity tally.

### F-DOC-04 — `#2326` is open though its size-budget condition no longer exists (R-19) · **Low**

**Evidence:** `#2326` OPEN, updated 2026-11-30. `the-script-08.md` is 89,412 bytes (budget 100,000, `scripts/check-docs.sh:90`) with no ratchet row. The prior round attributed the fix to `#2665`, which split `-09`, not `-08`.

**Impact:** a stale open issue that misleads backlog triage.

**Direction:** the maintainer closes it with a note (closing is outside this review's mandate).

**Status:** Partially addressed — condition resolved, issue open; prior attribution corrected.

### F-DOC-05 — Memory-cgroup acceptance variable is documented only in the node runbook and specs · **Low**

**Evidence:** `AGENT_OPS_MEMORY_CGROUP_ACCEPTED` appears in `deploy/docker/README.md`, `lib/memory.sh:525-569`, `scripts/doctor.sh:1308-1348` and the specs; no match in `docs/guides/operating/*.md` or `docs/reference/configuration.md`. Doctor's warnings name it, which helps.

**Impact:** an owner decision to accept an unbounded cgroup is discoverable only by someone who knows to open the node runbook.

**Direction:** add a paragraph to `docs/guides/operating/configure.md` or `diagnose-by-symptom.md` linking the runbook section.

**Status:** New this round.

## Governance and project health (GOV)

**Strengths:** `CODEOWNERS`, `CONTRIBUTING.md`, `SECURITY.md` and `LICENCE` are present and consistent. The provisional-MIT note matches `docs/ROADMAP.md` D5, so no inconsistency. Ruleset `18857310` is active. `docs/STANDING-DECISIONS.md` is maintained. `#2437` shipped. Bus factor is unchanged and documented in `AGENTS.md`; not restated here.

### F-GOV-01 — Backlog keeps growing; owner visibility needs a current figure (R-11) · **Medium**

**Evidence:** search total and a paged `gh issue list --limit 2000` both give **688** open issues, of which **514** carry `pw::type:tech-debt` (74.7%). At 2026-11-10 it was 609 and 469. `docs/STANDING-DECISIONS.md`'s latest dated entry is 2026-10-17; none revisits the 2026-10-16 volume decision. `#2437` ("feat(priority): Priority and Issue Dependencies rank the backlog") was BLOCKED at the prior review and is now MERGED (`de05b0b1`, 2026-11-16).

**Impact:** the blocker is cleared. The open question is now whether the 2026-10-16 decision stands now that Priority ranking is live, and the backlog is trending up.

**Direction:** no code remedy, visibility only. Give the owner the 688/514 figures and ask whether to revisit the 2026-10-16 decision now that `#2437` is live.

**Status:** Partially addressed — `#2437` merged; the visibility item carries forward, third consecutive round (first 2026-10-27).

### F-GOV-02 — Issue and PR staleness is substantial and not surfaced in any report · **Low**

**Evidence:** of 688 open issues, median age 85 days; 247 created before 2026-09-30; 24 not updated since before 2026-09-30. Open PRs: 11, of which 3 drafts and 2 untouched 30+ days.

**Impact:** the decision in F-GOV-01 is made against a backlog where about a third of items are over 90 days old, and no standing report shows that.

**Direction:** no code change; an owner decision on the 24 untouched items, optionally recorded in `STANDING-DECISIONS.md`.

**Status:** New this round.

## Observability and operations (OPS)

**Strengths:** logging is structured. `lib/log-event.sh` defines one envelope and FIELDS contract, guards appends with `flock`, and records a non-object payload rather than crashing. `lib/pager-invariants.sh` has 22 evaluators, including `pager_eval_node_stale` and the new `pager_eval_memory_cgroup`. Returning state-sync push failures are logged as `state-sync-push-failed` with a step name. Outbound `curl` in `preview-deploy.sh` has `--max-time 30`; `gh_call` in `publish-dashboard.sh` has `GH_TIMEOUT=15`. Redaction is covered under the DATA dimension, not re-audited here.

### F-OPS-01 — `do_push()` is unbounded outside its one deadline-wrapped step (R-02) · **High**

**Evidence:** `scripts/state-sync.sh` `do_push()` (starts 1084). Only the redaction loop is deadline-wrapped: `mirror_run_with_deadline "$push_deadline_seconds" redact_mirror_files` at line 1329, and `mirror_run_with_deadline` has exactly one caller in the repo. Unbounded after `mirror_lock` (1088): `git … fetch --depth 1 origin` (1109); `rsync -a --delete` (1115); `rsync -a --delete --delete-excluded` (1137); `mirror_write push push --force` (1358). Cron calls it with no outer `timeout` (`deploy/docker/crontab:136-137`). The lock is a `flock` released only at process exit (`state-sync.sh:644-670`), so a hung holder blocks all later runs; the "may be wedged" text is only a log line.

Issues (live): `#1679` (the 7-hour wedge) CLOSED via `#1698`, which bounded the redaction loop only. `#1701` OPEN (updated 2026-11-27), naming exactly this gap. `#1604` OPEN (updated 2026-11-23).

**Impact:** the documented 7-hour fleet-wide failure class can recur from any of the four unbounded steps. A hung step holds the lock, so every later run reads "another state-sync holds the mirror" and the node stops publishing. Detection is only `node-stale`; a hang emits no `state-sync-push-failed` event, because events are written only when a step returns. Rated High, as the prior round did. The dangerous-defect rule was considered and does not change the rating: the blast radius is this project's own fleet availability.

**Direction:** wrap fetch, both rsyncs and the final push in `mirror_run_with_deadline` against `push_deadline_seconds`; add a bounded retry on network steps (R-02; `#1701` and `#1604` together).

**Status:** Reconfirmed, unchanged — eighth consecutive round (first 2026-08-23).

### F-OPS-02 — `do_fetch()`'s `ls-remote` and `fetch` also run unbounded while holding `mirror_lock` · **High**

**Evidence:** `do_fetch()` (line 1362) takes `mirror_lock` at 1365. The `git ls-remote --heads origin` probe (about line 1378) and `git fetch --depth 1 origin` (line 1397) run under that lock with no deadline or git timeout. Fetch-mode `flock -w` bounds only the wait for the lock, not how long it is held (`state-sync.sh:649`). Commits `96584cb` and `597c180` bounded only the pre-lock wait.

**Impact:** the same class and blast radius as F-OPS-01, on the read side. A stalled `ls-remote` or `fetch` holds the lock, which also blocks that node's push, so it stops publishing and peers see it as stale. No documented fetch-side wedge was found, so the rating rests on the code path and the shared lock, not on observed harm. One change to the deadline helper fixes both.

**Direction:** run `ls-remote` and `fetch` under `mirror_run_with_deadline` in the same change as F-OPS-01.

**Status:** New this round.

### F-OPS-03 — No retry on transient DNS/proxy failure; failed fetch is silent (R-02 remainder; F-OPS-05) · **Low**

**Evidence:** `#1604` OPEN (updated 2026-11-23). In `do_push()`, the fetch at line 1109 sits in `if git … fetch … 2>/dev/null; then … fi` with no `else`, so a failed fetch is discarded with no `say` or event; the push continues from the local base.

**Impact:** a transient DNS or proxy failure leaves no trace in `state-sync.log` or `log.jsonl`, and nothing retries. The node goes quiet until the next run.

**Direction:** log `state-sync-push-failed` when the fetch fails; add the bounded retry from `#1604`, sequenced with F-OPS-01.

**Status:** Reconfirmed, unchanged — third consecutive round (first 2026-10-27).

### F-OPS-04 — No operator runbook entry for "node has stopped publishing" (prior F-OPS-03) · **Low**

**Evidence:** `docs/guides/operating/diagnose-by-symptom.md` has seven sections; none covers a stale heartbeat or a state-sync lock. `grep -n 'state-sync\|mirror' docs/guides/operating/*.md` returns nothing. `deploy/docker/README.md` has a symptom table (about lines 975-976) with no state-sync entry. No incident index exists.

**Impact:** the condition `pager_eval_node_stale` detects has no operator diagnosis or recovery path in the guides; the paged person must work out the lock from source.

**Direction:** add a "node has stopped publishing" entry: the `state-sync` log lines, how to see who holds `mirror.lock`, and when a stale lock is safe to remove.

**Status:** Reconfirmed, unchanged — present in 2026-08-23, 09-21, 09-28, 10-27, 11-10 records and this round.

## Data handling and privacy (DATA)

**Strengths:** `docs/DATA-HANDLING.md` gives a genuinely thorough inventory (what's read, what's sent to which model provider, what's stored, four retention knobs with precise rotation semantics, and an explicit egress allowlist) — this is well above what a project this size typically documents; no private-repository or security-advisory data is ever read (confirmed: no `security-advisories` API call anywhere in `lib/`/`scripts/`); `deploy/docker/.env.example` and `.env.poetic-tier.example` contain only placeholders/benign resource numbers, no live values.

### F-DATA-01 — Test fixtures still carry the maintainer's real GitHub usernames and timezone, count unchanged (slightly grown) · **Low**

**Evidence:** `grep -rl "warwickallen\|Warwick-Allen" test/*.sh | wc -l` → **33** (baseline at 2026-11-10 was 32), plus `test/fixtures/dashboard-data/merge-autonomy-kill.json` (`"by": "warwickallen pid 42"`, `"actor": "warwickallen"`) — 34 files total carrying the real identity strings. `test/fixtures/weekly-limit.txt` is unchanged: `You've hit your weekly limit · resets Jul 17, 4am (Pacific/Auckland)`, the maintainer's real timezone. `agent-ops#1174` remains **OPEN**, `updatedAt 2026-11-20`, fully scoped (placeholder pair preserving the "agent's own account" vs "human's second account" distinction already specified).

**Impact:** low — test fixtures, not shipped defaults or live secrets, and the usernames are already the maintainer's own public, legitimate GitHub identity (also used in `CODEOWNERS`). Still, new tests continue to be written against the same real-identity pattern rather than a placeholder, so the count is trending up, not down.

**Direction:** execute `#1174`'s already-specified placeholder swap; until then, new test authors should be steered toward the placeholder pair rather than copying the existing pattern.

**Status:** Reconfirmed, unchanged — grew from 32 to 33/34 files since 2026-11-10.

### F-DATA-02 — `docs/DATA-HANDLING.md`'s "Redaction for screenshots" paragraph still overclaims blanket safety · **Medium**

**Evidence:** The paragraph is unchanged: *"The dashboard includes redaction logic to obscure home paths and token-shaped strings when saving a screenshot, so operational data can be safely shared for debugging without leaking credentials."* This does not distinguish the dashboard-screenshot redaction pass from the separate, narrower state-mirror push pass, and makes a blanket "without leaking credentials" claim that F-SEC-01 directly contradicts: `VERCEL_TOKEN`/`VERCEL_AUTOMATION_BYPASS_SECRET` are confirmed unmasked by either pass.

**Impact:** an operator reading this doc would reasonably conclude a shared screenshot or mirror push cannot leak a credential — that is currently false for at least two named secrets, and the doc gives no way for a reader to know which secrets are actually covered (the six fixed shapes plus whatever has been explicitly registered) versus not.

**Direction:** rewrite the paragraph to name the actual coverage boundary — fixed shapes in `lib/redact.sh` plus explicitly `redact_add_literal`-registered values only — and to distinguish the two call sites' scope, per `#1752`'s own Refiner comment (item 3 of its in-scope list).

**Status:** Reconfirmed, unchanged — byte-identical to the 2026-11-10 baseline; this is the 3rd+ round this exact paragraph has been flagged.


# Recommendations

Ordered by severity first (High before Medium before Low), then by effort within a severity
band (quick wins before long campaigns at equal severity). Every recommendation carried forward
from the 2026-11-10 review has been re-verified with fresh evidence and renumbered for this
round; one marked `(new)` in `02-findings.md` is new to this round. Four of the prior round's 20
recommendations (R-03's `spec` half, R-19's `#1036`/`#2813` half, and the standalone resolutions
behind F-SEC-05/F-TEST-04/F-DOC-03) are fully executed and dropped from this round's active
list. The **Tracked as** column names the GitHub issue(s) carrying the work forward — most
already existed before this review; ten are newly filed this round (`#3270`–`#3279`).

| ID | Recommendation | Severity | Effort | Addresses | Tracked as |
|---|---|---|---|---|---|
| R-01 | Close the Vercel-secret redaction gap | High | Small | F-SEC-01, F-DATA-02, F-TEST-01 | agent-ops#1752, #1757 (existing) |
| R-02 | Check why a fully-scoped High-severity fix has gone four rounds unpicked | High | Small | F-SEC-04 | none — process observation |
| R-03 | Bound `do_push` and `do_fetch` fully; add a bounded DNS-failure retry | High | Medium | F-OPS-01, F-OPS-02, F-OPS-03 | agent-ops#1701, #1604, #3272 (new) |
| R-04 | Add `toc` to the required-status-check ruleset | Medium | Small | F-CI-01 | agent-ops#2117 (existing) |
| R-05 | Cover `site/`'s npm dependencies with Dependabot; merge the pending security fix | Medium | Small | F-SEC-02, F-DEPS-02 | agent-ops#2640 (existing), PR #3186 |
| R-06 | Decide how to handle an overdue toolchain-drift issue | Medium | Small | F-DEPS-01 | agent-ops#2946, #2708 (existing) |
| R-07 | SHA-pin the remaining Actions `uses:` lines | Medium | Medium | F-TOOL-02, F-CI-03 | agent-ops#1918 (existing) |
| R-08 | Grant the Reviewer stage CI-log read access | Medium | Medium | F-CI-04 | agent-ops#1496 (existing) |
| R-09 | Diagnose the stalled CHANGELOG-roll automation before applying its two known sub-fixes | Medium | Medium | F-CI-05 | agent-ops#1846, #1848 (existing) |
| R-10 | Execute one of `#2434`'s dashboard local-tick fixes | Medium | Medium | F-PERF-01 | agent-ops#2434 (existing) |
| R-11 | Decide and enforce a log/transcript retention policy (D21) | Medium | Large | F-PERF-02 | agent-ops#1928, #1930, #1935, #614 (existing) |
| R-12 | Re-file/execute the test-coverage-tooling decision | Medium | Small | F-TEST-02 | agent-ops#2695 (existing) |
| R-13 | Give the owner current backlog-growth numbers; revisit the 2026-10-16 volume decision now `#2437` is live | Medium | Small | F-GOV-01, F-GOV-02 | STANDING-DECISIONS 2026-10-16, #2437 (existing) |
| R-14 | Fix the spec-split rename regression; add a mechanical guard | Medium | Small | F-DOC-02 | agent-ops#2694 (existing) |
| R-15 | Add hyperlinks to the documentation map | Medium | Medium | F-DOC-01 | agent-ops#3275 (new) |
| R-16 | Fix the three remaining `--help`/usage gaps | Medium | Small | F-UX-01, F-UX-02, F-UX-03 | agent-ops#1753 (existing), #3276 (new) |
| R-17 | Decompose the next three god-functions/flat-bodies | Medium | Large | F-ARCH-01, F-ARCH-02, F-CODE-03 | agent-ops#1254, #1255, #1756, #1253, #1996 (existing), #3270, #3271 (new) |
| R-18 | Harden `san()` against a bare `..` path segment | Low | Small | F-SEC-03 | agent-ops#1172 (existing) |
| R-19 | Clean up fixture identity hygiene | Low | Small | F-DATA-01 | agent-ops#1174 (existing) |
| R-20 | Add `.editorconfig` and `.shellcheckrc` | Low | Small | F-TOOL-01 | agent-ops#1758 (existing) |
| R-21 | Widen the `cfg()`/`expand_home()` dedup scope | Low | Medium | F-CODE-01 | agent-ops#1755 (existing — scope correction) |
| R-22 | Extract a shared paginated-fetch helper | Low | Medium | F-CODE-02, F-CI-02 (partial), F-CODE-04 (remainder context) | agent-ops#1919 (existing) |
| R-23 | Apply the already-proven flaky-test fix at its new location | Low | Small | F-TEST-03 | agent-ops#1205 (existing) |
| R-24 | Close stale issues describing already-resolved work | Low | Small | F-DOC-04 | agent-ops#2326 (existing — flag for maintainer) |
| R-25 | Add a contributor prerequisites checklist; pin `site/`'s Node version | Low | Small | F-TOOL-03 | agent-ops#3279 (new) |
| R-26 | Fix dashboard table-row ARIA semantics | Low | Small | F-UX-04 | agent-ops#3277 (new) |
| R-27 | Add a secret-scanning CI gate; confirm push protection | Low | Medium | F-CI-06 | agent-ops#3273 (new) |
| R-28 | Digest-pin the base image and Compose sidecars | Low | Small | F-CI-07 | agent-ops#3274 (new) |
| R-29 | Investigate the ~1-hour node-image build time | Low | Small | F-CI-08 | none — investigation only |
| R-30 | Add an operator runbook entry for a stopped-publishing node; document `AGENT_OPS_MEMORY_CGROUP_ACCEPTED` in the operating guides | Low | Small | F-OPS-04, F-DOC-05 | agent-ops#3278 (new) |

## R-01 — Close the Vercel-secret redaction gap

**Severity:** High · **Effort:** Small · **Addresses:** F-SEC-01, F-DATA-02, F-TEST-01

**Current state:** `agent-ops#1752` (filed 2026-09-21, fully scoped by its own Refiner comment)
remains open with no PR, 99 days stale. `scripts/preview-deploy.sh` still reads `VERCEL_TOKEN`
and `VERCEL_AUTOMATION_BYPASS_SECRET` directly into HTTP headers with neither ever passed
through `redact_add_literal` — the project's own mechanism, already used twice elsewhere for
`notify_webhook_url`. `#1757`'s own acceptance criteria are only half-met: the dashboard-level
assertions landed (`test/publish-dashboard.test.sh`), but `test/redact.test.sh` still exercises
only the placeholder-escaping bug, none of `lib/redact.sh`'s six shape rules or the newline
no-op. `docs/DATA-HANDLING.md`'s screenshot-redaction paragraph still makes a blanket
"without leaking credentials" claim this gap directly contradicts. Four consecutive review
rounds (2026-09-21, 2026-10-27, 2026-11-10, now 2026-12-29) have found the code unchanged.

**Intended end state:** `redact_add_literal` is called for both `VERCEL_TOKEN` and
`VERCEL_AUTOMATION_BYPASS_SECRET` at their `scripts/preview-deploy.sh` read sites; `lib/redact.sh`'s
shape-based rules and `redact_add_literal`'s newline no-op gain dedicated test coverage in
`test/redact.test.sh`; `docs/DATA-HANDLING.md`'s screenshot-redaction paragraph is corrected to
name its actual coverage boundary and to distinguish the two call sites' scope.

**Approach:** register the two literals via `redact_add_literal` where they are read into shell
variables in `scripts/preview-deploy.sh`, mirroring the `notify_webhook_url` pattern; add the
missing shape-rule and newline-no-op cases to `test/redact.test.sh`; rewrite the one
`docs/DATA-HANDLING.md` paragraph.

## R-02 — Check why a fully-scoped High-severity fix has gone four rounds unpicked

**Severity:** High · **Effort:** Small · **Addresses:** F-SEC-04

**Current state:** `#1752` (R-01) has carried working fix instructions in its own issue comment
across four review rounds spanning over three months, with zero PRs ever opened — not a
scoping disagreement, not blocked on a dependency, just never selected. This is a finding about
the *pattern*, not the code: whatever mechanism is supposed to convert a correctly-scoped,
High-severity, small-effort finding into a landed fix is not doing so for this item, and the
same gap could be silently stalling other scoped High items this review has not sampled.

**Intended end state:** no code change is prescribed by this recommendation — either `#1752`
gets picked up and R-01 lands (closing this finding as a side effect), or the owner identifies
why four rounds of flagging a trivial, fully-scoped fix have not resulted in a PR and adjusts
whatever selection/priority signal is failing to surface it.

**Approach:** no implementation approach — this is a visibility/triage recommendation.

### Default: land R-01's fix directly, and separately ask why `#1752` went unpicked for four rounds

**Owner decision: yes** — whether a selection/priority mechanism needs adjustment is a
product/process judgement reserved for the owner (requirement 36a); a pipeline stage cannot
decide to change its own selection criteria.

## R-03 — Bound `do_push` and `do_fetch` fully; add a bounded DNS-failure retry

**Severity:** High · **Effort:** Medium · **Addresses:** F-OPS-01, F-OPS-02, F-OPS-03

**Current state:** `scripts/state-sync.sh`'s `do_push()` wraps only its `redact_mirror_files`
step in a deadline (`mirror_run_with_deadline`); the `git fetch`, both `rsync` passes, and the
final mirror push all remain unbounded after `mirror_lock` is taken — the same mechanism behind
a documented real 7-hour fleet-wide wedge (`#1679`). This review additionally found `do_fetch()`'s
own `ls-remote` probe and `fetch` call run unbounded under the identical shared lock (filed new
this round as `#3272`) — a previously untracked sibling of the same gap. A related issue
(`#1604`) describes a push silently ending with no retry on a transient DNS/proxy error. Eighth
consecutive review round (first flagged 2026-08-23) finding `do_push`'s own gap unchanged.

**Intended end state:** every network/filesystem step inside both `do_push()` and `do_fetch()`
after the mirror lock runs under its own deadline via `mirror_run_with_deadline`; a transient
DNS/proxy failure triggers a bounded retry and logs `state-sync-push-failed` rather than failing
silently.

**Approach:** wrap `do_push`'s `git fetch`, both `rsync` calls, and the final `mirror_write push`
in `mirror_run_with_deadline`, budgeting each against the remaining time in
`push_deadline_seconds`; wrap `do_fetch`'s `ls-remote` and `fetch` the same way, in the same
change since both functions share the lock; add a bounded retry (2-3 attempts, short backoff)
around the network calls specifically.

## R-04 — Add `toc` to the required-status-check ruleset

**Severity:** Medium · **Effort:** Small · **Addresses:** F-CI-01

**Current state:** branch ruleset `18857310` now requires `spec` (added 2026-11-10, same day
`#2578` closed) but still omits `toc`, despite the `toc` workflow running on every PR with a
`merge_group:` trigger already wired. `agent-ops#2117` remains open; its own title's premise
(no `merge_group:` trigger) is now stale and should be corrected or closed when this lands.

**Intended end state:** `toc` appears in the ruleset's required-status-checks list alongside
`spec`, so a PR with a stale table of contents cannot merge.

**Approach:** a repository-settings ruleset edit (Settings → Rules → the `main` ruleset → add
`toc` to required status checks).

### Default: add `toc` to the ruleset exactly as `#2117` already asks

**Owner decision: yes** — editing branch-protection ruleset settings is an account/settings
change under the owner-only boundary (requirement 36a); no pipeline identity holds the
permission to make this edit itself.

## R-05 — Cover `site/`'s npm dependencies with Dependabot; merge the pending security fix

**Severity:** Medium · **Effort:** Small · **Addresses:** F-SEC-02, F-DEPS-02

**Current state:** `.github/dependabot.yml` has no `npm`/`/site` entry despite `site/` existing
since this window's new Starlight docs site (`93f8815d`); `agent-ops#2640` already asks for this
(filed 2026-10-28, on the PR that introduced `site/`). `npm audit` against
`site/package-lock.json` currently reports 13 vulnerabilities (4 high), several with
`fixAvailable`. A live, green, two-CVE security-fix PR (`#3186`, bumping `parse5` and
`postcss-selector-parser`) has sat unmerged and unreviewed for 6 days despite 17/17 required
checks passing. The underlying exposure is low in practice (a build-time HTML parser over this
project's own trusted content, not attacker-controlled input), so this is rated on ordinary
maturity grounds, not the dangerous-defect exception — but the structural gap (no scheduled
update stream for an entire ecosystem) is real.

**Intended end state:** `.github/dependabot.yml` gains an `npm`/`directory: "/site"` entry
matching the weekly cadence and `open-pull-requests-limit: 5` the other two ecosystems already
use; `#3186` is merged; the remaining non-breaking `npm audit` fixes are applied.

**Approach:** add the Dependabot entry per `#2640`'s own body (it already proposes grouped
updates for the fast-moving Astro line); merge `#3186` (trivial, already green); run
`npm audit fix` for the rest, evaluating any major-version bump separately.

## R-06 — Decide how to handle an overdue toolchain-drift issue

**Severity:** Medium · **Effort:** Small · **Addresses:** F-DEPS-01

**Current state:** the toolchain-drift detector (`#2708`'s design: file/update an issue, never
a PR) is working exactly as designed, and worked well at the prior review (five bump commits,
each closing a drift issue within 1-9 days). That assumption has broken down for the current
instance: `agent-ops#2946` (filed 2026-11-14) is still open 45 days later with 44 unresolved
daily re-run comments, and drift has compounded across all four pins — the pipeline's own CLI
tool (`CLAUDE_CODE_VERSION`) is now 36 releases behind. This is bounded by the project's own
scope (a self-hosted pin, not a third-party-facing exposure), so it is rated on ordinary
maturity grounds.

**Intended end state:** either `#2946` is picked up as ordinary implementer work and the pins
are bumped, or `#2708`'s policy itself is tightened (e.g. escalating a drift issue open past
some multiple of the daily schedule) so this does not recur silently for 45+ days again.

**Approach:** two candidates, not mutually exclusive: (a) treat `#2946` as overdue work now,
independent of any policy change; (b) revisit `#2708`'s "file and wait" design now that it has
demonstrably failed to clear once.

### Default: bump the pins now via `#2946` (a); separately raise whether `#2708`'s policy needs a stuck-issue escalation (b)

**Owner decision: yes** — whether to change `#2708`'s own design policy is a process/architecture
decision reserved for the owner (requirement 36a); bumping the pins themselves is ordinary
implementer work and does not require owner sign-off.

## R-07 — SHA-pin the remaining Actions `uses:` lines

**Severity:** Medium · **Effort:** Medium · **Addresses:** F-TOOL-02, F-CI-03

**Current state:** 5 of 32 `uses:` lines across the repository's 18 workflow files are now
SHA-pinned (all in the new `docs-site.yml`, proving the approach already works here); the other
27 — including the GHCR-publish and build/test jobs, the highest-privilege workflows — remain
tag-pinned. `agent-ops#1918` (existing) tracks this; Dependabot's `github-actions` ecosystem
entry already exists and would maintain SHA pins once applied.

**Intended end state:** every `uses:` line is pinned to a commit SHA (`uses: owner/action@<sha> #
vN`), with Dependabot keeping the pins current.

**Approach:** convert the remaining 27 lines following the pattern `docs-site.yml` already
demonstrates; confirm Dependabot's existing config picks up SHA-pinned actions correctly (it
should, unchanged from the prior round's own confirmation).

## R-08 — Grant the Reviewer stage CI-log read access

**Severity:** Medium · **Effort:** Medium · **Addresses:** F-CI-04

**Current state:** `prompts/implementer.md` documents a `gh run view --log` route for reading a
failing CI log; `prompts/reviewer.md` still has no equivalent, unchanged for at least the third
consecutive round. `agent-ops#1496` (existing, two comments) remains open.

**Intended end state:** the Reviewer stage's prompt documents the same `gh run view --log`
extraction route, and, where its credentials allow, can re-run a failed job.

**Approach:** mirror `prompts/implementer.md`'s existing CI-log route into
`prompts/reviewer.md`; confirm the Reviewer's GitHub identity already has the permissions
needed before assuming new credentials are required.

## R-09 — Diagnose the stalled CHANGELOG-roll automation before applying its two known sub-fixes

**Severity:** Medium · **Effort:** Medium · **Addresses:** F-CI-05

**Current state:** the scheduled roll (merged via PR #1842, 2026-09-25) has produced zero PRs in
the 95 days since — no PR has ever had a `changelog-roll` head — despite two known, still-open
sub-bugs (`#1846`, `#1848`). `CHANGELOG.md` carries no assembly marker, consistent with the roll
never having run successfully even once. The roll runs from a node's own crontab, not GitHub
Actions, so its logs are not reachable from this review's environment.

**Intended end state:** the roll either produces its first PR, or the specific reason it never
fires at all is identified and fixed — not just the two known sub-bugs applied in isolation
while the larger question (does it run at all?) stays unanswered.

**Approach:** on a fleet node, check the `changelog-roll` cron line is installed and read
`changelog-roll.log` for the last scheduled run's outcome, before (or alongside) applying
`#1846`/`#1848`'s fixes.

### Default: trace the end-to-end run history on a node first, then land `#1846`/`#1848`

Fixing the two known sub-bugs without first confirming the roll actually *runs* risks declaring
victory on symptoms while the root cause (zero observed PRs across 95 days) remains unexplained.
This step needs node access this review's environment does not have.

## R-10 — Execute one of `#2434`'s dashboard local-tick fixes

**Severity:** Medium · **Effort:** Medium · **Addresses:** F-PERF-01

**Current state:** the dashboard publisher's local (non-GitHub) tick still makes roughly eight
full passes over the fleet-log union every tick; the `#2429` series reduced the crash-loop and
no-op-tick paths specifically, but the common-case tick's cost still grows with the fleet's
total log history (124 MB+, growing 3-4.7 MB/day per `#2434`'s own body). `#2434` already
documents three candidate fixes, open with no PR.

**Intended end state:** the local tick's cost stops growing linearly with the installation's
total log history.

**Approach:** execute one of `#2434`'s three already-documented candidates (recency-suffix
reads with whole-union fallback, bounding the per-cycle summary to consumed cycles, or an
incremental parse cache) — this recommendation does not re-scope the fix; execution is what's
outstanding.

## R-11 — Decide and enforce a log/transcript retention policy (D21)

**Severity:** Medium · **Effort:** Large · **Addresses:** F-PERF-02

**Current state:** `log.jsonl`, `review-log.jsonl`, `monitor-log.jsonl`, and `revert-rate.jsonl`
are never rotated (`scripts/rotate-logs.sh`'s own comments say so); `analytics_retained_days`
defaults to `0` and nothing yet enforces an expiry against it (D21, `#614`, open). Separately,
the Claude Code transcript directory grows 1.3-1.4 GB per node every six weeks (`#1928`, open),
the disk-pressure valve cannot shed it (`#1930`, open, and `poetic-vm-1` already filled its disk
once on 2026-09-28), and the valve judges against the wrong threshold (`#1935`, open). All four
constituent issues pre-date this review and are already individually filed; this finding
consolidates them into one picture.

**Intended end state:** D21's retention decision is made and `analytics_retained_days` is
enforced; the transcript volume is bounded; the pressure valve's threshold bug is fixed so it
can actually reach the largest store on a node.

**Approach:** this is a four-issue campaign (`#1928`, `#1930`, `#1935`, `#614`) rather than a
single fix; the retention policy decision (D21) is the precondition the other three depend on.

### Default: decide D21's retention window first, then fix the valve threshold and bound the transcript volume against it

**Owner decision: yes** — setting a retention policy for the installation's own logs and
transcripts is an architecture/product decision reserved for the owner (requirement 36a); the
mechanical enforcement once decided is ordinary implementer work.

## R-12 — Re-file/execute the test-coverage-tooling decision

**Severity:** Medium · **Effort:** Small · **Addresses:** F-TEST-02

**Current state:** no coverage-measurement tooling exists; `agent-ops#2695` remains open with no
PR, its own title now noting that an explicit hand-off to re-file this as its own item was
itself dropped.

**Intended end state:** a tracked decision on whether to adopt `kcov`/`bashcov`/equivalent for
`scripts/run-tests.sh`, and if so, a `--coverage` flag and an initial (even generous) floor.

**Approach:** evaluate `kcov` against the Docker-based Bash test harness; if viable, add
`--coverage` and a ratcheted floor matching this repo's existing
`scripts/docs-size-ratchet.tsv`-style pattern.

## R-13 — Give the owner current backlog-growth numbers; revisit the 2026-10-16 volume decision now `#2437` is live

**Severity:** Medium · **Effort:** Small · **Addresses:** F-GOV-01, F-GOV-02

**Current state:** the open-issue backlog is now approximately 688 (up from 609 at the prior
review), ~515 of which (about 75%) carry `pw::type:tech-debt`. The owner's 2026-10-16 decision
(`STANDING-DECISIONS.md`) not to manage this by volume was made while its stated architectural
mitigation, `#2437` ("Priority and Issue Dependencies rank the backlog"), was still `BLOCKED`;
`#2437` has since merged (2026-11-16). Separately, median open-issue age is about 85 days, with
roughly a third of the backlog over 90 days old and at least 24 issues untouched for 90+ days —
none of this is surfaced in any standing report.

**Intended end state:** no code change is prescribed. The end state is that the owner has
current, accurate numbers (backlog size, tech-debt share, age distribution) to judge whether the
2026-10-16 decision still holds now that its stated precondition (`#2437`) has shipped.

**Approach:** no implementation approach — this is a visibility recommendation.

### Default: no action beyond this review's own numbers; ask the owner whether `#2437`'s landing changes the 2026-10-16 decision

**Owner decision: yes** — whether the current backlog-growth trajectory remains acceptable, and
whether `#2437`'s landing changes the earlier volume decision, are product/roadmap judgement
calls reserved for the owner (requirement 36a), not something a pipeline stage decides.

## R-14 — Fix the spec-split rename regression; add a mechanical guard

**Severity:** Medium · **Effort:** Small · **Addresses:** F-DOC-02

**Current state:** commit `9235549` (PR #2665, merged 2026-10-25) renamed a pre-existing spec
file during a documentation-spec split, violating the convention banning exactly that
(`docs/guides/contributing/README.md`). The rename has never been reverted; this is the third
consecutive review round finding it unchanged. `agent-ops#2694` (existing) already carries a
fully-scoped implementation approach from its own Refiner comment. Neither `check-docs.sh` nor
`spec.sh check` detects a removed pre-existing path during a split.

**Intended end state:** the renamed file is restored to its original name with its original
content, with the split's new content instead occupying the next unused number; a mechanical
check fails a documentation-only spec-split commit that removes a pre-existing path from a spec
directory.

**Approach:** revert the rename; add a check comparing the spec directory's file list
before/after a split commit, modelled on `scripts/check-closing-keyword.sh`'s base-ref/head-ref
diff approach, per `#2694`'s own comment.

## R-15 — Add hyperlinks to the documentation map

**Severity:** Medium · **Effort:** Medium · **Addresses:** F-DOC-01

**Current state:** `docs/README.md` — the repository's designated, "navigable" documentation
entry point — has 179 backtick-quoted file paths and zero real Markdown links. The published
Starlight site's `rewriteLinks` step only rewrites genuine links, so the map's paths stay inert
on the public site, and `starlight-links-validator` cannot check them. Newly filed this round:
`agent-ops#3275`.

**Intended end state:** the 179 paths become relative Markdown links, clickable on the published
site and checked by the existing link validator; optionally, `scripts/check-docs.sh` also fails
on a backtick-style path in this file that does not resolve, independent of the site build.

**Approach:** mechanical conversion of backtick paths to `[text](relative/path)` links across the
file; verify the Starlight build's link validator passes afterward.

## R-16 — Fix the three remaining `--help`/usage gaps

**Severity:** Medium · **Effort:** Small · **Addresses:** F-UX-01, F-UX-02, F-UX-03

**Current state:** `scripts/publish-dashboard.sh --help` is still silently swallowed by a bare
`*) shift ;;` catch-all and runs a full publish instead (confirmed live this round: killed at
20s mid-publish) — the seventh consecutive round finding this unchanged. `monitor-cycle.sh` still
has no `-h`/`--help` case at all. New this round: `scripts/check-docs.sh` has no `--help` case
either (falls through to a one-line stderr usage and exit 2), and `scripts/doctor.sh --help`
writes its usage to stderr rather than stdout. All fully scoped in `agent-ops#1753` (the first
two) and the newly filed `#3276` (the latter two).

**Intended end state:** `publish-dashboard.sh --help`, `monitor-cycle.sh --help`, and
`check-docs.sh --help` all print usage and exit 0 without side effects; `doctor.sh --help`'s
usage goes to stdout.

**Approach:** add an explicit `-h|--help)` case to each script's flag-parsing loop, matching the
usage-text pattern `agent-cycle.sh`/`review-cycle.sh` already use; change `doctor.sh`'s usage
print target to stdout; make `publish-dashboard.sh`'s catch-all exit non-zero with a message
instead of silently running.

## R-17 — Decompose the next three god-functions/flat-bodies

**Severity:** Medium · **Effort:** Large · **Addresses:** F-ARCH-01, F-ARCH-02, F-CODE-03

**Current state:** `lib/enabler.sh`'s `maybe_run_enabler` and `lib/approver.sh`'s
`run_approver_stage` (tracked `#1254`/`#1255`) are unchanged or have merely relocated their
growth into sibling functions, not shrunk. `agent-cycle.sh` and `monitor-cycle.sh` remain flat,
un-functioned top-level bodies, now a *higher* proportion of each file than at the prior review
(`#1253`, `#1756`). `#1756`'s own 2026-09-21 follow-up list promised two further issue filings —
for `compute_skip_lists`/`gather_ordered_repos` (`lib/candidate-gather.sh`, now 87% of that
file) and for monitor-cycle.sh's own decomposition — that were never done; this review files
both this round (`#3270`, `#3271`). `lib/coordinator-phase.sh` and `lib/gather-phase.sh` hold
the identical whole-file-is-one-function shape as at the prior two reviews (F-ARCH-02).

**Intended end state:** `maybe_run_enabler`, `run_approver_stage`, `compute_skip_lists`/
`gather_ordered_repos`, and monitor-cycle.sh's top-level flow are each decomposed into named
sub-steps, following the `_standdown_*` (PR #2707) and `_approver_*`-naming precedent already
established.

**Approach:** split each target into a family of smaller, independently testable named helper
functions, one target at a time; `coordinator-phase.sh`/`gather-phase.sh` are lower priority
(same shape, not newly escalating) and can follow once the four above land.

## R-18 — Harden `san()` against a bare `..` path segment

**Severity:** Low · **Effort:** Small · **Addresses:** F-SEC-03

**Current state:** `lib/claim-key.sh:17`'s `san()` has no explicit rejection of a bare `..`;
every current caller (two, unchanged) happens to make this unexploitable by appending a suffix.
Fourth consecutive round unchanged. Tracked: `agent-ops#1172` (existing).

**Intended end state:** `san()` explicitly rejects a bare `.`/`..` result regardless of caller
behaviour, with regression tests for a bare `.`, bare `..`, and a `../`-containing input.

**Approach:** add an explicit check inside `san()` itself rather than relying on every caller's
incidental suffix-appending to stay safe.

## R-19 — Clean up fixture identity hygiene

**Severity:** Low · **Effort:** Small · **Addresses:** F-DATA-01

**Current state:** 33-34 test fixtures now reference the maintainer's real GitHub usernames
and/or real timezone (up from 32), including a fixture that landed this window still using the
same real-identity pattern. Tracked: `agent-ops#1174` (existing), fully scoped with a placeholder
pair already specified.

**Intended end state:** fixtures use placeholder identities instead of the maintainer's real
handles; new tests stop extending the pattern.

**Approach:** execute `#1174`'s already-specified placeholder swap across the affected files.

## R-20 — Add `.editorconfig` and `.shellcheckrc`

**Severity:** Low · **Effort:** Small · **Addresses:** F-TOOL-01

**Current state:** neither file exists. Tracked: `agent-ops#1758` (existing), at least the third
consecutive round unchanged.

**Intended end state:** a committed `.editorconfig` matching the project's actual formatting
conventions, and a `.shellcheckrc` mirroring `scripts/lint-shell.sh`'s own rule set, narrowing
the host/CI shellcheck-version split the contributing guide already documents as a trap.

**Approach:** add a standard `.editorconfig` covering `.sh`, `.md`, `.json`, `.yml`; add a
`.shellcheckrc` matching the CI linter's configuration.

## R-21 — Widen the `cfg()`/`expand_home()` dedup scope

**Severity:** Low · **Effort:** Medium · **Addresses:** F-CODE-01

**Current state:** `cfg()` is independently redefined in 15 files, `expand_home()` in 22 — wider
than even the 2026-11-10 review's own "scope correction" (that round's grep missed
`deploy/docker/*.sh`, which predates this review series and was not new growth). Only 6 files
source the canonical `lib/config-access.sh`. Tracked: `agent-ops#1755` (existing — the scope
note on the issue itself should be widened again, not re-filed).

**Intended end state:** every file that needs `cfg()`/`expand_home()` sources
`lib/config-access.sh` instead of redefining them locally, including the `deploy/docker/` files
this round's count newly includes.

**Approach:** remove the local definitions across all ~15/~22 affected files; `source
lib/config-access.sh` in each instead, verifying no caller silently relies on a stderr-suppression
difference between its local copy and the canonical version.

## R-22 — Extract a shared paginated-fetch helper

**Severity:** Low · **Effort:** Medium · **Addresses:** F-CODE-02, F-CI-02 (partial), F-CODE-04 (remainder context)

**Current state:** no `gh_paginated_fetch` function exists in `lib/github-limit.sh`; a broader
grep for the `gh api ... --paginate` idiom now finds 76 matches across 34 files (up from the
13-file estimate `#1919` itself cites), with two new copy-pasted instances landed this very
window per the issue's own evidence. `scripts/publish-dashboard.sh`'s own 30-row-capped issue
fetch (F-CI-02) is one concrete site this helper would fix; the file's resumed growth rate
(F-CODE-04) makes the extraction marginally more valuable than at the prior review. Tracked:
`agent-ops#1919` (existing).

**Intended end state:** a single `gh_paginated_fetch` helper in `lib/github-limit.sh`, with
call sites (including `publish-dashboard.sh`'s open-issues fetch) migrated to it one at a time.

**Approach:** write `gh_paginated_fetch(endpoint, jq_filter)` matching the existing idiom's
behaviour exactly; migrate call sites incrementally, each with test coverage confirming
identical output before and after; flag to `#1919` itself that its "13+ files" estimate is now
stale (76 matches/34 files).

## R-23 — Apply the already-proven flaky-test fix at its new location

**Severity:** Low · **Effort:** Small · **Addresses:** F-TEST-03

**Current state:** the known-flaky `run_window 20` assertion was relocated by commit `392e64f2`
(#3082) from `test/publish-dashboard.test.sh:1548` to the new
`test/publish-dashboard-launcher-ticks.test.sh:121`, unchanged — the refactor that touched this
exact line did not apply the already-proven fix (`run_window 20` → `30`, per `#1722`'s sibling
fix in `state-sync.test.sh`). Tracked: `agent-ops#1205` (existing).

**Intended end state:** the assertion tolerates the same timing slack its sibling fix already
established as acceptable, at its current location.

**Approach:** apply the identical one-line change at
`test/publish-dashboard-launcher-ticks.test.sh:121`.

## R-24 — Close stale issues describing already-resolved work

**Severity:** Low · **Effort:** Small · **Addresses:** F-DOC-04

**Current state:** `#2326` remains open though the documentation-size-budget condition it
describes no longer exists (`the-script-08.md` is 89,412 of a 100,000-byte budget, no ratchet
row) — the prior round's own attribution of its fix to `#2665` was itself incorrect (`#2665`
split a different file, `-09` not `-08`). Three siblings this review separately confirmed closed
with real resolution evidence this round (`#1036`, `#2813`) or whose claim is resolved by the
RESOLVED findings in `02-findings.md` (`#2326`'s own condition, distinct from the issue's open
state).

**Intended end state:** `#2326` is closed with a note identifying that its condition no longer
holds and correcting the prior mis-attribution.

**Approach:** this review flags it for the maintainer; closing an issue is outside this review's
own mandate to action directly.

### Default: close `#2326` with a note correcting the `#2665` mis-attribution

**Owner decision: yes** — closing a GitHub issue is a repository-management action; this
review's own mandate (per its operating instructions) is to file and update, not to close
issues on the maintainer's behalf.

## R-25 — Add a contributor prerequisites checklist; pin `site/`'s Node version

**Severity:** Low · **Effort:** Small · **Addresses:** F-TOOL-03

**Current state:** `CONTRIBUTING.md` is nine lines of pointers with no up-front prerequisites
list (Docker, `jq`, `gh`, Node, `shellcheck`); the `.githooks` opt-in is documented only in
`AGENTS.md` and a hook script's own header; `site/` has no pinned local Node version though CI
pins Node 24; `site/scripts/sync-docs.mjs` refuses a shallow clone with no explanatory message.
Newly filed this round: `agent-ops#3279`.

**Intended end state:** a single prerequisites-and-first-run checklist in the contributing
guide; `site/.nvmrc` containing `24`.

**Approach:** add the checklist (tools, hooks opt-in, shallow-clone caveat) to the contributing
guide; add `site/.nvmrc`.

## R-26 — Fix dashboard table-row ARIA semantics

**Severity:** Low · **Effort:** Small · **Addresses:** F-UX-04

**Current state:** `dashboard/index.html`'s `makeActivatable()` sets `role="button"` on
clickable `<tr>` elements, overriding native table-row semantics; keyboard activation works, but
a screen reader announces each row as a single button, losing row-to-column-header association.
Distinct from `#1394` (aria-label text not reflecting expand state). Newly filed this round:
`agent-ops#3277`.

**Intended end state:** clickable rows keep their native `<tr>` role; activation/`tabindex`
moves to an inner control in the row's first cell.

**Approach:** move `tabindex` and the click/keyboard handler to an inner element (e.g. with
`aria-expanded`) inside the first cell, leaving the `<tr>`'s role untouched.

## R-27 — Add a secret-scanning CI gate; confirm push protection

**Severity:** Low · **Effort:** Medium · **Addresses:** F-CI-06

**Current state:** no gitleaks/trufflehog/detect-secrets-style job exists anywhere in CI;
CodeQL analyses only the `actions` language and does not cover Bash. The install guide has
operators place a live GitHub PAT in `.env` on each node. Newly filed this round:
`agent-ops#3273`.

**Intended end state:** a secret-scanning job runs as a required CI check; GitHub push
protection's enabled/disabled state for this repository is confirmed and documented.

**Approach:** add a gitleaks (or equivalent) job; separately, check the repository's push
protection setting.

### Default: add the gitleaks job directly; ask the owner to confirm push protection is on

**Owner decision: yes** — checking/enabling GitHub push protection is an account/settings action
under the owner-only boundary (requirement 36a); adding a CI job is ordinary implementer work
and does not need owner sign-off.

## R-28 — Digest-pin the base image and Compose sidecars

**Severity:** Low · **Effort:** Small · **Addresses:** F-CI-07

**Current state:** `deploy/docker/Dockerfile`'s `FROM ubuntu:24.04` and `compose.yaml`'s
`watchtower`/`tailscale` sidecar images are all tag-pinned, not digest-pinned; the toolchain
drift detector covers only the four hand-pinned `ARG` versions, not the base image or sidecars.
Newly filed this round: `agent-ops#3274`.

**Intended end state:** the base image and both sidecars are pinned by digest; the existing
`docker` Dependabot ecosystem entry (`/deploy/docker`) keeps the digests current.

**Approach:** pin `FROM` and the sidecar `image:` lines by digest; confirm Dependabot's existing
`docker` ecosystem entry picks up digest-pinned references correctly.

## R-29 — Investigate the ~1-hour node-image build time

**Severity:** Low · **Effort:** Small · **Addresses:** F-CI-08

**Current state:** a small sample (3 runs) of the "Build the node image" workflow shows a
median wall time of about 55 minutes against a 90-minute job timeout; the contributing guide
states the test suite itself takes about 20 minutes, implying other steps dominate. Indicative
only — not yet a confirmed bottleneck.

**Intended end state:** the per-job/per-step duration breakdown is known, so any future
optimisation targets the step that actually dominates rather than guessing.

**Approach:** pull per-job durations with `gh run view <id> --json jobs` across a larger sample
before deciding whether any change is warranted.

## R-30 — Add an operator runbook entry for a stopped-publishing node; document `AGENT_OPS_MEMORY_CGROUP_ACCEPTED` in the operating guides

**Severity:** Low · **Effort:** Small · **Addresses:** F-OPS-04, F-DOC-05

**Current state:** `docs/guides/operating/diagnose-by-symptom.md` has no entry for a stale
heartbeat or a held `mirror.lock`, despite `pager_eval_node_stale` detecting exactly this
condition — unchanged across five-plus prior review rounds. Separately,
`AGENT_OPS_MEMORY_CGROUP_ACCEPTED` is documented only in the node runbook and the specs, not in
the operating guides a new operator would normally start from. Newly filed this round (the
memory-cgroup half): `agent-ops#3278`.

**Intended end state:** the operating guides carry a "node has stopped publishing" diagnosis
entry (how to see who holds `mirror.lock`, when it's safe to clear) and a short paragraph on
`AGENT_OPS_MEMORY_CGROUP_ACCEPTED` linking to the runbook's fuller treatment.

**Approach:** add both as short additions to `docs/guides/operating/diagnose-by-symptom.md` and
`configure.md` respectively; no code change required.

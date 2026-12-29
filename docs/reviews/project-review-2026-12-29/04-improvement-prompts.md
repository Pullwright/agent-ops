# Improvement prompts

One prompt per recommendation, in the same priority order as `03-recommendations.md`
(severity first, quick wins before long campaigns at equal severity). Each prompt below is
self-contained: it can be pasted into a fresh AI agent session with no other context from this
review, and names its own evidence, acceptance criteria and verification commands.

Seven recommendations — R-02, R-04, R-06, R-11, R-13, R-24, R-27 — carry a `**Owner decision:
yes**` line in `03-recommendations.md`: a repository-settings change, a process/policy choice,
or a repository-management action (closing an issue) that this project's own conventions
(`AGENTS.md`, requirement 36a) reserve for the human maintainer. Their prompts below are written
as fact-gathering-and-ask prompts, not "implement this" prompts. Two of the seven — R-02 and
R-13 — have no code remedy at all (their own `Approach` text says so explicitly); their prompts
contain no implementation step. The other five bundle a decision-request with whatever
ordinary-implementer-work sub-part doesn't need the owner's sign-off (e.g. R-06 bumps the stale
pins directly but only asks about the policy question; R-27 adds the CI job directly but only
asks about push protection).

**Dependencies and sequencing:** none of the 30 recommendations is a hard prerequisite of
another — most are independent and can be worked in any order. Two pairs are worth sequencing
deliberately to avoid one PR's diff being invalidated by another's, because they touch the same
function bodies in the same large files, not because either blocks the other:

- **R-17** (decompose `compute_skip_lists`/`gather_ordered_repos` in `lib/candidate-gather.sh`)
  and **R-22** (extract a shared paginated-fetch helper, migrated incrementally) both touch
  `lib/candidate-gather.sh`: the `gh api --paginate` call sites R-22 would migrate sit at lines
  562 and 652, inside `gather_ordered_repos` (lines 250–1089), one of R-17's four decomposition
  targets. Land R-22's migration in this file *before* R-17's decomposition touches
  `gather_ordered_repos`, so the decomposition starts from the already-migrated call site rather
  than needing to be redone around a later mechanical edit.
- **R-03** (bound `do_push`/`do_fetch` in `scripts/state-sync.sh`) and **R-21** (widen the
  `cfg()`/`expand_home()` dedup to source `lib/config-access.sh`, which touches
  `scripts/state-sync.sh` among ~15/22 files) both edit `scripts/state-sync.sh`, in different
  functions. Low conflict risk, but land R-03 first if both are in flight at once, since it is
  the higher-severity fix and smaller in diff size.

Every repository convention referenced below ("fresh dedicated clone", "squash-merge PR title as
commit message", "`./scripts/run-tests.sh` inside Docker", "`scripts/lint-shell.sh` gates every
`.sh` file", "a `## Changelog` section or `None.`") is explained in full in `AGENTS.md` at the
repository root; each prompt states only the one clause relevant to it.

## Prompt for R-01 — Close the Vercel-secret redaction gap

**Bundles:** R-01 only · **Run after:** no prerequisites

```text
You are working in the Pullwright/agent-ops repository: a large, almost
entirely Bash, unattended CI/CD automation pipeline. It has a redaction
mechanism, lib/redact.sh, whose job is to keep runtime secrets out of
cycle transcripts, diagnostic logs, and a state-mirror repository the
pipeline pushes to. `redact_add_literal VALUE [PLACEHOLDER]` is the hook a
caller uses to register one runtime-supplied secret that has no fixed
shape a regex can catch (e.g. a bearer token embedded in a webhook URL's
path); it is additive to a fixed set of shape-based sed rules
(REDACT_SED_ARGS) already in lib/redact.sh.

The problem: scripts/preview-deploy.sh reads two live secrets into shell
variables and puts them straight into HTTP headers without ever
registering them with redact_add_literal:
- line 281: `-H "Authorization: Bearer $VERCEL_TOKEN"` inside the
  build_log() function (VERCEL_TOKEN itself is read at line 272).
- line 306: `bypass="${VERCEL_AUTOMATION_BYPASS_SECRET:-}"`.
Grep the whole repo for `redact_add_literal` and confirm this yourself:
the only two calls that exist are at scripts/state-sync.sh:207 and
scripts/publish-dashboard.sh:335, both registering `notify_webhook_url`
— the exact pattern you need to mirror, not invent. Read
scripts/state-sync.sh's surrounding comment at line ~200 for how that
call site explains itself; your two new calls should explain themselves
the same way.

Separately, test/redact.test.sh (107 lines) currently exercises only
redact_add_literal's placeholder-escaping bug (issue #1741) — none of
lib/redact.sh's six REDACT_SED_ARGS shape rules (lib/redact.sh lines
20-26: the two home-path rules, `gh[pousr]_…`, `github_pat_…`,
`sk-(ant-|proj-)?…`, `Bearer …`/`token …`) has a test exercising a
matching example, and redact_add_literal's newline no-op (it silently
does nothing when VALUE contains a newline, because a single sed `-e`
rule cannot span one) has no test either.

Finally, docs/DATA-HANDLING.md has a "Redaction for screenshots"
paragraph claiming blanket safety — "obscure home paths and token-shaped
strings when saving a screenshot... without leaking credentials" — which
this exact gap contradicts (a Vercel token is a "token-shaped string" by
no visible rule, and the two screenshot/mirror-push redaction passes have
different coverage).

Your task, in one PR:
1. Call `redact_add_literal "$VERCEL_TOKEN"` and
   `redact_add_literal "$VERCEL_AUTOMATION_BYPASS_SECRET"` at
   scripts/preview-deploy.sh's read sites, each with a short comment
   naming what it protects, matching the notify_webhook_url precedent's
   style.
2. Add test cases to test/redact.test.sh covering: each of the six
   REDACT_SED_ARGS shape rules against one matching example and one
   non-matching near-miss; redact_add_literal's newline no-op (assert the
   value passes through unmasked when it contains \n, matching the
   documented behaviour — do not "fix" the no-op, it is deliberate).
3. Rewrite docs/DATA-HANDLING.md's screenshot-redaction paragraph to name
   its actual coverage boundary: the fixed REDACT_SED_ARGS shapes, plus
   whatever has been explicitly registered via redact_add_literal — and
   nothing else — and to distinguish the dashboard-screenshot pass from
   the state-mirror push pass if their coverage differs.

Constraints: do not touch REDACT_SED_ARGS itself (the shape rules are
out of scope — only coverage and tests are). Do not change
redact_add_literal's newline behaviour; it is intentional (one bad value
must not corrupt every other caller's shape rule). Follow the existing
comment style in lib/redact.sh and scripts/state-sync.sh — this
codebase comments the "why", not just the "what".

Verification: run `./test/redact.test.sh` directly (no Docker needed,
per its own header) and confirm every new assertion passes; then run the
full suite via `./scripts/run-tests.sh redact` and
`./scripts/run-tests.sh preview-deploy` (this runs inside a throwaway
Docker container built from the repo's image — do not use `docker exec`
into a live node or trust host results, both are known to diverge from
CI, per AGENTS.md's Tests section). Run `./scripts/lint-shell.sh` and
confirm no new shellcheck findings.

Work cost-consciously, but do not discount this task's own capability
tier: this is a High-severity, security-critical fix (a live external
credential currently reaches logs/transcripts/mirror unmasked) that has
sat fully scoped and unlanded for four consecutive review rounds over
three months — do the code change itself, and review it before
submitting, at a high-capability model tier. You may delegate writing
the additional test/redact.test.sh cases to a mid- or low-cost tier
once the two redact_add_literal call sites exist, since "write a test
for this specified sed rule" is mechanical, well-specified work — but
verify that delegated output actually exercises the rule (a sed pattern
test that doesn't feed it a matching string proves nothing) before
including it.

Deliverable: a PR from a fresh dedicated clone of origin/main (never an
existing checkout), Conventional Commit title (e.g. `fix(redact): mask
Vercel secrets and cover redact.sh's shape rules`), and a `## Changelog`
section with a `### Fixed` entry — this is a fix-type PR touching
security behaviour, so the Changelog section is mandatory, not optional.
Reference agent-ops#1752 and #1757 in the PR body with a closing keyword
if your environment permits it; otherwise name them without a closing
keyword.
```

## Prompt for R-02 — Check why a fully-scoped High-severity fix has gone four rounds unpicked

**Bundles:** R-02 only · **Run after:** no prerequisites

```text
You are investigating a process question in the Pullwright/agent-ops
repository, a large, almost entirely Bash, unattended CI/CD automation
pipeline that runs its own implementation work through an autonomous
agent pipeline (described in AGENTS.md and docs/spec/implementation/).
This is NOT a code-implementation task. Do not write any code and do not
open a pull request.

The fact pattern: GitHub issue agent-ops#1752 describes a two-line,
fully-scoped, High-severity fix (register two Vercel secrets with
scripts/preview-deploy.sh's redaction hook — see the separate R-01
prompt, which already covers landing that code fix; do not duplicate it
here). #1752 has carried working fix instructions in its own issue
comment across four consecutive review rounds spanning more than three
months (filed 2026-09-21; reconfirmed unchanged 2026-10-27, 2026-11-10,
2026-12-29), with zero pull requests ever opened against it. This is not
a scoping disagreement and not blocked on a dependency — it was simply
never selected by whatever mechanism turns a backlog item into
implementer work.

Your task is to gather facts that help the repository's human maintainer
answer: why did a correctly-scoped, small-effort, High-severity item go
unpicked for four rounds, and could the same gap be silently stalling
other scoped High-severity items this review did not happen to sample?
Concretely:
1. Read docs/spec/implementation/README.md and the requirements it
   points to for how the implementation pipeline selects which backlog
   item to work next (priority signals, labels, any scoring mechanism).
   Also check docs/STANDING-DECISIONS.md for any standing decision about
   backlog selection.
2. Using `gh issue view 1752 --json comments,labels,updatedAt` (or
   equivalent), confirm the comment history: is there any sign it was
   ever considered and explicitly deferred, versus never surfaced to a
   selection step at all?
3. Sample a handful of other open, High-severity-labelled issues (if a
   severity/priority label scheme exists — check `gh label list`) with
   similarly small scope, and check whether they show the same pattern
   (long-open, no PR, no explicit deferral) or not. A sample of 3-5 is
   enough; this is indicative, not exhaustive.
4. Write up what you found: the selection mechanism as documented, what
   #1752's own history shows, and whether the sampled comparison issues
   corroborate a broader pattern or suggest #1752 is an outlier.

Do not propose or make any change to the selection/priority mechanism
yourself — whether such a mechanism needs adjustment is a product/process
judgement reserved for the repository's maintainer (per AGENTS.md's
owner-only boundary, requirement 36a); a pipeline stage cannot decide to
change its own selection criteria. Present your findings and end with an
explicit question for the maintainer, not a recommendation to act on
unilaterally.

Work cost-consciously: this is read-only investigation (issue/doc
reading, a handful of `gh` queries) with a short synthesis at the end —
suited to a low- or mid-cost model tier throughout; there is nothing
here warranting a high-capability tier, since no code decision is being
made. If your environment supports subagents, a cheap tier can gather
the raw `gh` output and doc excerpts; do the synthesis and the framing
of the final question yourself.

Deliverable: a short written report (not a PR) addressed to the
maintainer, structured as: what the selection mechanism is documented to
do, what #1752's own history shows, what the comparison sample shows,
and the open question. If you have a channel for raising this with the
maintainer directly (an issue comment, a review-channel note), use it;
otherwise return the report as your final response.
```

## Prompt for R-03 — Bound `do_push` and `do_fetch` fully; add a bounded DNS-failure retry

**Bundles:** R-03 only · **Run after:** no prerequisites

```text
You are working in the Pullwright/agent-ops repository: a large, almost
entirely Bash, unattended CI/CD automation pipeline. Nodes in its fleet
exchange state through a private git "mirror" repository;
scripts/state-sync.sh's do_push() and do_fetch() functions, both guarded
by a single flock-based mirror_lock (released only at process exit), are
how a node pushes/pulls that state. lib/mirror-lock.sh's
`mirror_run_with_deadline SECONDS CMD [ARGS...]` runs CMD as a background
job of the current shell and kills its whole process tree (returning
124) if it is still running past SECONDS — the one mechanism in this
codebase that bounds a step run under the lock.

The problem, read scripts/state-sync.sh yourself to confirm the current
line numbers before editing (an 83-commit window has likely shifted
them since this review's own read):
- do_push() (starts at line 1084) wraps only one step —
  `redact_mirror_files`, via `mirror_run_with_deadline
  "$push_deadline_seconds" redact_mirror_files "$mirror"` at line 1329
  — in a deadline. Everything else after mirror_lock is taken at line
  1088 runs unbounded: the `git -C "$mirror" fetch --quiet --depth 1
  origin "$state_branch"` around line 1109, two separate `rsync -a
  --delete` passes (one for everything but cycles, one
  `--delete-excluded` pass for cycles, around lines 1115 and 1137), and
  the final `mirror_write push push --quiet --force origin
  "HEAD:refs/heads/$state_branch"` at line 1358. This is the exact
  mechanism behind a documented real 7-hour fleet-wide wedge (issue
  #1679, closed by #1698 — which bounded only the redaction loop, the
  one step already fixed).
- do_fetch() (starts at line 1362) takes the same mirror_lock at line
  1365, then runs `git -C "$mirror" ls-remote --heads origin
  'refs/heads/nodes/*'` around line 1379 and `git -C "$mirror" fetch
  --quiet --prune --depth 1 origin '+refs/heads/nodes/*:...'` around
  line 1397 — both unbounded, under the identical shared lock. A stalled
  probe or fetch here blocks that node's own later push the same way a
  stalled push blocks everyone else's (filed new this round as
  agent-ops#3272).
- Separately, in do_push(), the fetch at line ~1109 runs as `if git ...
  fetch ... 2>/dev/null; then ... fi` with no `else`: a failed fetch is
  silently discarded with no `say` call and no log-event, and the push
  continues from the local base with nothing recording that it happened
  (issue #1604).

Your task, in one PR (land do_push and do_fetch together, since both
share the lock and the fix is the same mechanism applied twice):
1. Wrap do_push's remaining three unbounded steps (the fetch, both
   rsync calls, and the final `mirror_write push`) in
   `mirror_run_with_deadline`, each budgeted against the time remaining
   in `push_deadline_seconds` (read how `push_deadline_seconds` is
   computed/consumed elsewhere in the file before deciding how to split
   a single budget across four sequential steps — do not give each step
   the full budget independently, since that could multiply the worst
   case by 4).
2. Wrap do_fetch's `ls-remote` probe and `fetch` call the same way, in
   this same PR.
3. On a fetch failure in do_push (the `if ... fetch ...; then ... fi`
   with no `else`), add an `else` branch that calls whatever this file's
   existing `state_sync_push_failed` helper is (see its use around line
   1331-1336 for the calling convention) with a step name like
   `fetch-failed`, so the failure is visible in state-sync.log and
   log.jsonl instead of silent.
4. Add a bounded retry (2-3 attempts, short backoff — a few seconds,
   not minutes, since this already runs under a time-bounded lock)
   specifically around the network calls (fetch, ls-remote), not around
   the local rsync/push steps, to survive a transient DNS/proxy failure
   per #1604.

Constraints: do not change mirror_lock's own locking semantics or
mirror_run_with_deadline's kill-tree behaviour — build on both as they
exist. Do not remove or weaken the existing redact_mirror_files deadline
wrapping. Preserve every existing log-event name callers currently rely
on (grep for `state-sync-push-failed` across lib/pager-invariants.sh and
test files before renaming anything). Match this file's existing
comment style (it explains "why", with issue numbers, not just "what").

Verification: run `./scripts/run-tests.sh state-sync` inside the Docker
image (never `docker exec` into a live node — both the host's tools and
a live node's /app copy are known to diverge from what CI actually
tests, per AGENTS.md's Tests section) and confirm all existing
state-sync tests still pass. Add new test coverage in
test/state-sync.test.sh for: a deadline firing on each of the newly
wrapped steps (simulate a step that outlives its budget and confirm the
function returns 124/fails cleanly and releases the lock), and the new
retry logic (simulate 1-2 transient failures followed by success, and
confirm it does NOT retry past the configured attempt count). Run
`./scripts/lint-shell.sh` and confirm no new findings.

Work cost-consciously, but reserve a high-capability model tier for the
fix itself and its review: this is a High-severity reliability fix
touching a shared-lock mechanism with a documented history of a real
7-hour fleet-wide outage, and a wrong retry/deadline-budget split could
introduce a new wedge rather than removing one — do not delegate the
actual deadline-wrapping and budget-splitting logic to a low-cost tier.
You may delegate writing the new regression tests (once the behaviour
to assert is pinned down) to a mid- or low-cost tier, since "write a
test asserting this already-specified timeout/retry behaviour" is
well-specified, mechanical work — but review that delegated test
actually exercises a timeout/retry path (not just the happy path)
before including it.

Note on sequencing: this PR and any R-21 work (widening the cfg()/
expand_home() dedup, which also touches scripts/state-sync.sh in
different functions) both edit this file. If both are in flight, land
this one first — it is the higher-severity fix and the smaller diff.

Deliverable: a PR from a fresh dedicated clone of origin/main,
Conventional Commit title (e.g. `fix(state-sync): bound do_push/
do_fetch fully and retry transient fetch failures`), and a `## Changelog`
section with a `### Fixed` entry (this is a fix-type PR). Reference
agent-ops#1701, #1604, and #3272 in the PR body.
```

## Prompt for R-04 — Add `toc` to the required-status-check ruleset

**Bundles:** R-04 only · **Run after:** no prerequisites

```text
You are working with the Pullwright/agent-ops repository: a large,
almost entirely Bash, unattended CI/CD automation pipeline hosted on
GitHub. This is a fact-gathering-and-ask task, not an implementation
task — editing a repository's branch-protection ruleset is an
account/settings action that this project's own conventions
(AGENTS.md, requirement 36a) reserve for the human maintainer; no
pipeline or agent identity in this project holds the permission to make
that edit itself, and you should not attempt it even if your own
credentials happen to allow a settings API call.

The fact pattern: run `gh api repos/Pullwright/agent-ops/rulesets/18857310`
and confirm for yourself what required status checks are currently
configured. As of this review, the ruleset requires `spec` (added
2026-11-10) but not `toc`, even though `.github/workflows/toc.yml`
already runs on every PR and already carries a `merge_group:` trigger
(check line ~22 of that file) — the one precondition a required check
needs. agent-ops#2117 is the open issue asking for this; re-read its
title and body with `gh issue view 2117` — this review found its
stated premise (that `toc` lacks a `merge_group:` trigger) is now stale,
since the workflow already has one.

Your task:
1. Confirm the current ruleset state and the toc.yml trigger yourself
   (do not trust this prompt's claims without checking — both may have
   changed since this review was written).
2. Confirm #2117's current state and whether its premise is still stale.
3. Write up exactly what one-line change is needed (adding `toc` to
   ruleset 18857310's required-status-checks list, via Settings → Rules
   → the `main` ruleset → required status checks, or the equivalent
   `gh api` PATCH payload for the maintainer's own reference) and ask
   the maintainer to make it.
4. Note, as a secondary observation (not an action you take), that once
   the ruleset change lands, #2117's own title should be corrected or
   the issue closed, since its stated premise is stale — but do not
   edit or close the issue yourself unless the maintainer asks you to
   as a separate, explicit step.

Do not open a pull request for this recommendation — there is no code
change; the only action is a settings edit reserved for the maintainer.

Work cost-consciously: this is a handful of read-only `gh api`/`gh
issue view` calls plus a short write-up — suited to a low-cost model
tier throughout.

Deliverable: a short written report (not a PR) stating the current
ruleset contents, the toc.yml trigger confirmation, and the exact
one-line settings change needed, addressed to the maintainer as a
request for them to make the edit.
```

## Prompt for R-05 — Cover `site/`'s npm dependencies with Dependabot; merge the pending security fix

**Bundles:** R-05 only · **Run after:** no prerequisites

```text
You are working in the Pullwright/agent-ops repository: a large, almost
entirely Bash, unattended CI/CD automation pipeline that also ships a
Starlight-based documentation site under site/. The repository's
.github/dependabot.yml currently configures three ecosystems
(github-actions, docker-compose, docker under /deploy/docker), each
weekly with open-pull-requests-limit: 5 — but has no entry for site/'s
npm dependencies, even though site/ has existed since this review
window's new docs site landed (commit 93f8815d). agent-ops#2640 already
asks for this, filed on the PR that introduced site/.

Separately, `cd site && npm audit` currently reports 13 vulnerabilities
(9 moderate, 4 high) in site/package-lock.json, several with
fixAvailable; and PR #3186 (bumping parse5 and postcss-selector-parser
for two named CVEs) has sat open, fully green (17/17 required checks
passing per `gh pr view 3186 --json statusCheckRollup`), with zero
reviews and zero comments, for several days as of this review. Confirm
#3186's current state yourself with `gh pr view 3186` before merging it
— it may have already merged or gone stale since this review was
written.

Your task:
1. Add an `npm` ecosystem entry to .github/dependabot.yml for
   `directory: "/site"`, matching the weekly `schedule.interval` and
   `open-pull-requests-limit: 5` the other three ecosystems already use.
   Follow #2640's own body for any additional detail it specifies (e.g.
   grouped updates for the fast-moving Astro line) if still applicable.
2. If PR #3186 is still open and green, merge it (it is a trivial,
   already-reviewed-by-CI security bump — do not re-litigate its
   content, just confirm the checks are still green before merging).
3. Run `cd site && npm audit fix` for the remaining non-breaking fixes.
   For any fix requiring a major-version bump (`isSemVerMajor: true` in
   npm audit's own output), do not apply it in this PR — note it
   separately instead (a major Astro/Starlight bump is a larger,
   separately-reviewable change).

Constraints: this is a build-time-only dependency surface (a static-site
generator over this project's own trusted markdown content, not
attacker-controlled input) — do not treat this as urgent/dangerous-defect
severity; it is ordinary dependency hygiene. Do not touch
site/package.json's direct dependency versions beyond what `npm audit
fix` applies automatically. Confirm the docs site still builds after
the audit fix (`cd site && npm ci && npm run build`) before considering
the change complete.

Verification: after the dependabot.yml edit, there is no local way to
simulate Dependabot's own config validation — have the PR's CI run
confirm the YAML is well-formed (GitHub validates dependabot.yml on
push; check for a Dependabot-related check or error in the PR). After
`npm audit fix`, re-run `cd site && npm audit` and confirm the
remaining count only includes the deferred major-version items; run
`cd site && npm run build` and confirm it completes without error.

Work cost-consciously: this whole task is ordinary, low-ambiguity
dependency maintenance — suited to a mid-cost tier throughout, with the
dependabot.yml edit and the `npm audit fix` run each mechanical enough
to delegate to a low-cost tier if your environment supports subagents;
verify the docs-site build still succeeds before integrating either
piece.

Deliverable: a PR from a fresh dedicated clone of origin/main,
Conventional Commit title (e.g. `build(deps): add Dependabot coverage
for site/'s npm dependencies`), and a `## Changelog` section — this PR's
title type will likely be `build` or `fix`; include the section with a
`### Added` (Dependabot coverage) and/or `### Fixed` (the npm audit
fixes) entry as applicable. Reference agent-ops#2640 in the PR body.
Note PR #3186's merge separately if you merge it as part of this work
(it may be more appropriate as a separate, smaller merge rather than
bundled into this PR's diff — use your judgement on whether merging it
standalone first, then opening this PR, keeps the history clearer).
```

## Prompt for R-06 — Decide how to handle an overdue toolchain-drift issue

**Bundles:** R-06 only · **Run after:** no prerequisites

```text
You are working in the Pullwright/agent-ops repository: a large, almost
entirely Bash, unattended CI/CD automation pipeline. It runs a daily
toolchain-drift detector (scripts/check-docker-toolchain-drift.sh, via
.github/workflows/docker-toolchain-drift.yml at 04:41 UTC) that, by a
deliberate design decision (issue #2708), only ever files or updates an
issue when a pinned toolchain version drifts from upstream — it never
opens a PR itself. That design worked well historically (five bump
commits at the prior review, each closing a drift issue within 1-9
days), but has broken down for the current instance: agent-ops#2946
("Docker toolchain pins have drifted from upstream") was filed
2026-11-14 and, as of this review, had been open 45 days with 44 daily
re-run comments, each simply re-stating the unaddressed drift.

Confirm the current drift yourself before bumping anything — run `gh
issue view 2946` for its latest comment, and check
deploy/docker/Dockerfile's four `ARG` lines directly (as of this
review: `ARG SUPERCRONIC_VERSION=v0.2.51`, `ARG
SHELLCHECK_VERSION=v0.11.0`, `ARG CLAUDE_CODE_VERSION=2.1.322`, `ARG
GROK_BUILD_VERSION=1.0.77`, around Dockerfile lines 40, 48, 55, 59) —
#2946's own latest comment names the current upstream versions for each,
and those have likely moved further since this review was written.

This task has two parts with different ownership:

Part A — ordinary implementer work, do this yourself:
Bump all four Dockerfile ARG pins to whatever #2946's latest comment (or
your own fresh check of each project's latest release) says is current
upstream. For SUPERCRONIC_VERSION and SHELLCHECK_VERSION specifically,
also update the matching SHA1SUM/SHA256 checksum ARGs
(SUPERCRONIC_SHA1SUM_AMD64/ARM64, SHELLCHECK_SHA256_AMD64/ARM64) to match
the new release's published checksums — do not bump a version pin
without also updating its checksum, since the Dockerfile verifies the
download against it. For CLAUDE_CODE_VERSION, read the comment directly
above its ARG line first: it is pinned deliberately (it is "the
dependency with the deepest reach on a node") and the comment says to
"bump deliberately, in its own PR" — consider bumping it in a separate,
smaller PR from the other three rather than bundling all four, so a bad
CLAUDE_CODE_VERSION release is easy to revert independently.

Part B — a policy question for the maintainer, do NOT decide this
yourself:
#2708's original design assumed normal backlog throughput would clear a
drift issue within days, as it did five times running. That assumption
has now demonstrably failed once (45+ days, 44 comments, drift
compounding across all four pins). Present this evidence to the
maintainer and ask whether #2708's "file an issue, let ordinary
selection pick it up" policy should be tightened — e.g. escalating a
drift issue that stays open past some multiple of its daily re-run
schedule into a higher-priority label. Whether to change that policy is
a process/architecture decision reserved for the maintainer (AGENTS.md,
requirement 36a); do not change #2708's design or the detector script's
behaviour yourself.

Verification for Part A: after bumping, run `./scripts/run-tests.sh
toolchain` if a dedicated test exists (check `test/` for one matching
the drift detector or Dockerfile), and build the image locally if your
environment permits it (`docker build -f deploy/docker/Dockerfile
deploy/docker`) to confirm the new checksums actually verify against
the new binaries before submitting — a wrong checksum fails the build
immediately, which is the point of having it.

Work cost-consciously: Part A (bumping four already-identified version
strings and their checksums) is mechanical, well-specified work suited
to a low-cost tier — delegate it if your environment supports
subagents, but verify the checksum actually matches the new binary
(do not accept a delegated checksum update without checking it against
the upstream release's own published hash). Part B is a short written
analysis, suited to a low- or mid-cost tier; do not use a high-capability
tier for either part — neither is ambiguous or security-critical.

Deliverable: for Part A, a PR (or two, if you split CLAUDE_CODE_VERSION
out) from a fresh dedicated clone of origin/main, Conventional Commit
title (e.g. `chore(docker): bump toolchain pins to current upstream`),
closing agent-ops#2946 with a real closing keyword, and a `## Changelog`
section — this is a `chore`-type PR, so the section may read `None.`
unless you judge the version bumps notable to an operator. For Part B, a
short written note (not a PR) presenting the evidence and the explicit
policy question, addressed to the maintainer — reference agent-ops#2708
and #2946.
```

## Prompt for R-07 — SHA-pin the remaining Actions `uses:` lines

**Bundles:** R-07 only · **Run after:** no prerequisites

```text
You are working in the Pullwright/agent-ops repository: a large, almost
entirely Bash, unattended CI/CD automation pipeline with 18 GitHub
Actions workflow files under .github/workflows/. Across those files, 32
total `uses:` lines reference third-party or first-party Actions. As of
this review, 5 of the 32 are pinned to a commit SHA rather than a
mutable tag — all five in .github/workflows/docs-site.yml (actions/
checkout, actions/setup-node, actions/configure-pages, actions/
upload-pages-artifact, actions/deploy-pages). The other 27 — including
the workflows that build/test the project's own Docker image and
publish it to GHCR, the highest-privilege jobs in this repository (they
hold packages: write) — remain tag-pinned (e.g. `actions/checkout@v7`).
agent-ops#1918 tracks this. .github/dependabot.yml already has a
github-actions ecosystem entry (see its first `updates:` block), which
keeps SHA-pinned actions current automatically once pinned, so this is a
one-time conversion, not an ongoing maintenance burden.

Your task: convert each of the remaining 27 `uses:` lines to the
`uses: owner/action@<full-40-char-sha> # vN` form, following exactly
the pattern docs-site.yml already demonstrates — read that file first
and match its comment style precisely (the `# vN` comment after the SHA
is what makes a human-readable diff possible when Dependabot later bumps
it). For each action, resolve its current tag to the commit SHA it
actually points to (e.g. `gh api repos/actions/checkout/git/refs/tags/v7`
or by cloning the action's repo and checking out the tag) — do not guess
or reuse a SHA from memory; an Actions pin to the wrong commit is a
silent supply-chain risk, the opposite of what this fix is for.

Constraints: do not change which version/tag of any action is in use —
this task pins the currently-used tag's own commit, it does not upgrade
anything. Do not touch the 5 already-pinned lines in docs-site.yml. Do
not remove the human-readable `# vN` comment GitHub/Dependabot relies on
to know which tag a SHA corresponds to.

Verification: after pinning, every workflow file must still be valid
YAML and every job must still run — the safest check is to open the PR
and watch the full required-check matrix run (build/test on both
architectures, shellcheck, commit-format, etc.) rather than trying to
simulate Actions execution locally. Before opening the PR, run `yamllint
.github/workflows/*.yml` or equivalent if available, and spot-check at
least 3 of the 27 converted SHAs against the tag they replace by
fetching both independently and confirming they match (e.g. `git
ls-remote --tags https://github.com/<owner>/<action> <tag>` compared
against the SHA you wrote).

Work cost-consciously: resolving each tag to its SHA and writing the
line in the established format is mechanical, well-specified work
across many files — suited to a low-cost tier for the bulk of the 27
conversions, delegated in batches if your environment supports
subagents. Reserve your own (mid- or high-capability) review for: the
workflows that hold packages: write or any other elevated permission
(the GHCR-publish and build/test jobs specifically) — double-check those
SHAs yourself rather than trusting a delegated pass unverified, since a
wrong pin there is the highest-consequence mistake this task could make.

Deliverable: a PR from a fresh dedicated clone of origin/main,
Conventional Commit title (e.g. `ci: pin remaining Actions uses: lines
to commit SHAs`), and a `## Changelog` section reading `None.` (this is
a `ci`-type PR with no operator-visible behaviour change — unless you
judge the supply-chain hardening itself notable enough for a `###
Security` bullet, which is a reasonable call to make given the
GHCR-publish exposure). Reference agent-ops#1918 in the PR body.
```

## Prompt for R-08 — Grant the Reviewer stage CI-log read access

**Bundles:** R-08 only · **Run after:** no prerequisites

```text
You are working in the Pullwright/agent-ops repository: a large, almost
entirely Bash, unattended CI/CD automation pipeline that runs a
multi-stage autonomous agent cycle. Each stage's behaviour is documented
in a prompt file under prompts/ (e.g. prompts/implementer.md,
prompts/reviewer.md). prompts/implementer.md already documents a route
for reading a failing CI run's log directly — grep it for `gh run view`
and `--log` to find the exact passage and its surrounding guidance (e.g.
how it chooses which run/job to inspect). prompts/reviewer.md has no
equivalent passage at all: grep it for the same strings and confirm they
return nothing. agent-ops#1496 (open, two comments) tracks this gap.

Your task: add the same `gh run view --log` extraction route to
prompts/reviewer.md, mirroring prompts/implementer.md's existing
passage closely enough that a reader of both prompt files recognizes it
as the same documented capability, adapted only where the Reviewer
stage's own context differs (e.g. if the Reviewer is judging a PR it did
not author, the guidance on which run to inspect may need to say "the
PR's own head commit's latest run" rather than something specific to an
author's own branch).

Before writing the addition, confirm whether the Reviewer stage's
existing GitHub credentials already cover `gh run view --log` (it is a
read-only action against a repository the credential can presumably
already read) — check docs/spec/review/README.md and any
permissions/scopes documentation for the Reviewer stage's GitHub
identity. If the credentials already suffice, say so in your PR
description and do not ask for any new grant. If they do not (e.g. the
Reviewer's token is scoped more narrowly than the Implementer's), note
exactly what additional scope is needed and flag that as a separate,
owner-only credential change rather than assuming you can grant it
yourself.

Constraints: do not change prompts/implementer.md itself except to read
it as a reference. Do not invent a new CI-log access mechanism — this
task's job is to extend an existing, working mechanism to a second
stage, not design a new one. Keep the added passage's tone and
formatting consistent with the rest of prompts/reviewer.md.

Verification: there is no automated test for prompt-file content in
this repository (these are plain-text instructions fed to an LLM stage,
not executable code) — verify by reading the new passage against
prompts/implementer.md's side-by-side and confirming they describe the
same capability consistently. If `./scripts/check-docs.sh` or a similar
checker covers prompts/ for anything (line length, generated-region
markers), run it and confirm no new violations.

Work cost-consciously: this is a short, well-specified documentation
edit — mirroring one existing passage into a second file — suited to a
low-cost tier for the bulk of the writing; use your own judgement (a
slightly higher tier) only for the one open question (does the
Reviewer's credential already cover this) if answering it requires
reading unfamiliar permissions documentation.

Deliverable: a PR from a fresh dedicated clone of origin/main,
Conventional Commit title (e.g. `docs(reviewer): document the gh run
view --log CI-log route`), and a `## Changelog` section reading `None.`
(a `docs`-type PR, not one of the three types that require the section).
Reference agent-ops#1496 in the PR body.
```

## Prompt for R-09 — Diagnose the stalled CHANGELOG-roll automation before applying its two known sub-fixes

**Bundles:** R-09 only · **Run after:** no prerequisites

```text
You are working in the Pullwright/agent-ops repository: a large, almost
entirely Bash, unattended CI/CD automation pipeline. It has a scheduled
"CHANGELOG roll" (scripts/roll-changelog.sh, merged via PR #1842,
2026-09-25) meant to assemble CHANGELOG.md periodically and open a PR
with a `changelog-roll` head branch. As of this review, it has produced
zero such PRs in the 95 days since it merged: `gh api
"search/issues?q=repo:Pullwright/agent-ops+head:changelog-roll"
--jq .total_count` returns 0, and CHANGELOG.md has no
`<!-- changelog:assembled-through sha=… -->` marker, meaning the
migration commit scripts/roll-changelog.sh:105 refers to
(`MIGRATION_SHA`) has never reached main. Two specific sub-bugs are
already filed and scoped: agent-ops#1846 and #1848, both open.

Critically: the roll is scheduled via a node's own crontab (see
deploy/docker/crontab.tmpl line ~160 for the cron line), not GitHub
Actions — so its own run log (changelog-roll.log) lives on a fleet node,
not in this repository's git history or GitHub Actions logs. This
review's own environment could not reach that node and could not
determine whether the roll's cron line is even installed, whether it has
ever actually fired, or whether it fires and fails before reaching the
PR-open step.

Your first action: check whether YOUR OWN environment has access to a
fleet node (SSH, a node-health dashboard, or equivalent) that can read
deploy/docker/crontab (the rendered crontab, not the .tmpl source) and
changelog-roll.log. If you do not have such access, say so explicitly
and do not guess at what the log would show. In that case, do the
following instead of a full diagnosis:
1. Read scripts/roll-changelog.sh end to end and #1846/#1848's own
   bodies, and assess from the code alone whether either sub-bug could,
   on its own, explain a *complete* zero-PRs-in-95-days outcome (as
   opposed to merely degrading an otherwise-working roll). If either
   sub-bug sits early enough in the script's control flow to abort
   every run before it reaches the diff/PR-open step, say so explicitly
   — that would mean fixing it is sufficient without node access, not
   just a symptom patch.
2. Apply #1846 and #1848's fixes only if your assessment in step 1
   concludes they are consistent with being the sole root cause, or if
   you clearly flag in your PR description that the root cause (does
   the cron line exist, does the roll ever run at all) remains
   unconfirmed and this PR is a partial fix pending that confirmation.
   Do not present "I applied the two known sub-fixes" as if it resolves
   the finding when the deeper question (does the automation run at
   all) is still open — that would risk declaring victory on symptoms,
   which is exactly what this recommendation warns against.

If you DO have node access: check the crontab for the changelog-roll
line's presence, and read changelog-roll.log for the last scheduled
run's actual outcome (did it run, did it fail, where). Then apply
#1846/#1848's fixes with that evidence in hand, and confirm in your PR
description what the log showed.

Constraints: do not modify the crontab template's scheduling cadence
itself without separate instruction — this task is about making the
existing schedule actually produce a PR, not changing when it runs.

Verification: run `./scripts/run-tests.sh roll-changelog` or the
equivalent test file for scripts/roll-changelog.sh inside Docker (per
AGENTS.md's Tests section — host tools and docker exec both diverge
from CI) and confirm it passes. If you can access a node, after
deploying the fix, confirm within one schedule cycle that a
`changelog-roll`-headed PR actually appears (`gh pr list --head
changelog-roll` or the search query above returning a non-zero count).

Work cost-consciously: the diagnosis-before-fixing judgement call (is
this a complete explanation or a partial one) is the ambiguous,
higher-stakes part of this task and deserves a mid- or high-capability
tier; applying the two already-scoped sub-fixes once you've made that
call is comparatively mechanical and can run at a lower tier if your
environment supports subagents — but you, not a delegate, should make
the root-cause-sufficiency judgement in step 1.

Deliverable: a PR from a fresh dedicated clone of origin/main,
Conventional Commit title (e.g. `fix(changelog): fix the roll's #1846/
#1848 bugs` — or, if you determine they are insufficient, scope the
title to what you actually fixed), and a `## Changelog` section with a
`### Fixed` entry (this is a fix-type PR). State explicitly in the PR
body whether you had node access, what you found if so, and whether the
zero-PRs root cause is now confirmed resolved or still open. Reference
agent-ops#1846 and #1848 with closing keywords only if your fix actually
addresses each one's own described bug.
```

## Prompt for R-10 — Execute one of `#2434`'s dashboard local-tick fixes

**Bundles:** R-10 only · **Run after:** no prerequisites

```text
You are working in the Pullwright/agent-ops repository: a large, almost
entirely Bash, unattended CI/CD automation pipeline with a monitoring
dashboard built by scripts/publish-dashboard.sh. Its local (non-GitHub)
tick — the common case, run far more often than the full-publish tick —
still makes roughly eight full passes over the fleet's entire log union
every time it runs. Confirm this yourself: scripts/publish-dashboard.sh
line ~1201 (`read_events "$raw_events_jsonl" > "$events_jsonl"`) parses
the whole union every tick, and the cycle-id scan (around lines 1362 and
1396) and the per-node readers named in #2434's own body each read the
whole union again. An earlier fix series (#2429) reduced the crash-loop
and no-op-tick paths specifically, but not this common-case tick. The
fleet's total log history is 124 MB+ as of #2434's filing and grows
3-4.7 MB/day, so this tick's cost grows linearly with total installation
history, not with anything bounded.

agent-ops#2434 already documents three candidate fixes in its own body
— read it in full (`gh issue view 2434`) before starting:
1. Recency-suffix reads with a whole-union fallback (read only the tail
   of the log that's likely to contain anything new; fall back to a
   full read only when the suffix doesn't cover what's needed).
2. Bounding the per-cycle summary to consumed cycles only (rather than
   re-summarizing every cycle in history every tick).
3. An incremental parse cache (remember what was already parsed and
   only parse what's new since the last tick).

Your task: pick ONE of these three candidates — #2434's own body should
give you enough detail to judge which fits the current code structure
best; if it doesn't, read the surrounding read_events/cycle-id-scan code
yourself and make the call. Do not implement all three, and do not
invent a fourth approach — this recommendation's own scope is "execute
one of the three already-documented candidates", not "re-scope the
fix". State which one you chose and why in your PR description.

Constraints: the fix must reduce the local tick's cost without changing
its observable output — the dashboard must render identically for any
given log state before and after. Do not touch the full-publish
(GitHub) tick's own logic, which is out of scope here. Preserve
whatever cache-invalidation safety property the chosen approach needs
(e.g. if you choose the incremental parse cache, it must correctly
detect and fully re-parse when a log file is rotated or truncated
underneath it, not silently serve stale data).

Verification: run `./scripts/run-tests.sh publish-dashboard` inside
Docker and confirm all existing dashboard tests pass unchanged — this is
the surest proof the fix is output-preserving, since the existing suite
already asserts dashboard content against fixture data. Add a new test
case that specifically exercises your chosen optimization's edge case
(e.g. a tick immediately after a prior tick with no new events, a tick
after a log rotation, or whatever the candidate you picked is most
likely to get wrong). If you can construct a synthetic large log
fixture, time the local tick before and after your change and note the
improvement in your PR description — this is optional but strengthens
the case that the fix actually addresses the growth concern.

Work cost-consciously: choosing which of the three candidates fits best,
and getting its cache-invalidation/correctness edge case right, is the
part of this task that benefits from a mid- or high-capability tier —
this is architectural judgement, not mechanical work. Delegate writing
the new edge-case test (once you've specified exactly what behaviour it
must assert) to a lower-cost tier if your environment supports
subagents.

Deliverable: a PR from a fresh dedicated clone of origin/main,
Conventional Commit title (e.g. `perf(dashboard): bound local-tick cost
against the fleet log union`), and a `## Changelog` section with a
`### Changed` entry (this is a `perf`-type PR, one of the three types
requiring the section). Reference agent-ops#2434 with a closing keyword.
```

## Prompt for R-11 — Decide and enforce a log/transcript retention policy (D21)

**Bundles:** R-11 only · **Run after:** no prerequisites

```text
You are working with the Pullwright/agent-ops repository: a large,
almost entirely Bash, unattended CI/CD automation pipeline that runs on
a fleet of long-lived nodes. This is primarily a fact-gathering-and-ask
task, not an implementation task — setting a retention policy for this
installation's own logs and agent transcripts is an architecture/product
decision this project's conventions (AGENTS.md, requirement 36a) reserve
for the human maintainer, referred to in this project's own docs as
decision "D21".

The fact pattern, confirm each item yourself before presenting it:
- scripts/rotate-logs.sh's own comments (around lines 62-63 and 93-94)
  state that log.jsonl, review-log.jsonl, monitor-log.jsonl, and
  revert-rate.jsonl are never rotated.
- docs/reference/configuration.md documents a config key
  `analytics_retained_days` (around line 42) with a default of 0, and
  states that nothing currently enforces an expiry against it.
- agent-ops#614 is the open issue for deciding D21 itself.
- agent-ops#1928 (open) reports the Claude Code transcript directory
  growing 1.3-1.4 GB per node every six weeks.
- agent-ops#1930 (open) reports that the disk-pressure valve meant to
  shed storage under pressure cannot reach this transcript directory at
  all — and that a node (poetic-vm-1) already filled its disk once, on
  2026-09-28, as a result.
- agent-ops#1935 (open) reports that the pressure valve judges against
  the wrong threshold even where it can act.
- Re-run `gh issue view` on each of the four to get their current state
  and any comments added since this review — they may have moved.

Your task:
1. Gather current numbers: re-confirm the growth rates above are still
   accurate (or get fresher ones if the issues have updated comments),
   and compute or estimate how many weeks/months a representative node's
   disk would take to fill at the current rate, given whatever disk size
   this project's node-provisioning docs specify (check
   docs/guides/operating/install-a-node.md or similar for a typical
   node's disk size).
2. Lay out the retention-policy options as concretely as you can: what
   would `analytics_retained_days` need to be set to for the four
   never-rotated log files to stop growing unbounded, and what
   transcript-retention window would keep the Claude Code transcript
   directory from being the thing that fills the disk between now and
   whatever cadence the fleet is actually monitored at.
3. Present this to the maintainer as a decision request: what retention
   window should D21 set? Do not propose a specific number as the
   answer yourself and do not implement any enforcement code in this
   task — the decision itself, not just its mechanical enforcement, is
   what's reserved. (Once the maintainer decides a specific window, the
   mechanical work — enforcing analytics_retained_days in
   rotate-logs.sh, fixing the pressure valve's threshold per #1935, and
   bounding the transcript volume per #1928/#1930 against the decided
   window — is ordinary implementer work for a separate follow-up task,
   not something to attempt here without the number to implement
   against.)

Work cost-consciously: gathering the growth-rate and disk-size numbers
is mechanical, well-specified work suited to a low-cost tier; use a
mid-cost tier for laying out the options clearly, since presenting a
decision well (so the maintainer can actually decide quickly) takes some
judgement, but this is not ambiguous or security-critical work on its
own — reserve a high-capability tier only if you end up also drafting
the enforcement design as a secondary appendix to this report (useful,
but not the primary deliverable).

Deliverable: a written report (not a PR) presenting the current growth
numbers, the retention-window options and their consequences, and an
explicit decision request for D21, addressed to the maintainer.
Reference agent-ops#614, #1928, #1930, and #1935.
```

## Prompt for R-12 — Re-file/execute the test-coverage-tooling decision

**Bundles:** R-12 only · **Run after:** no prerequisites

```text
You are working in the Pullwright/agent-ops repository: a large, almost
entirely Bash, unattended CI/CD automation pipeline with a sizeable test
suite (around 300 files under test/, roughly 130K lines, run via
./scripts/run-tests.sh inside a Docker container). No
coverage-measurement tooling exists for this suite at all — confirm
this yourself: there is no kcov/bashcov integration and no `--coverage`
flag in scripts/run-tests.sh. agent-ops#2695 is the open issue tracking
this; its own title notes that an earlier hand-off to re-file it as its
own item was itself dropped, so re-read its full comment history with
`gh issue view 2695` before starting, in case any evaluation work
already happened that this review missed.

Your task:
1. Evaluate `kcov` (and, if `kcov` proves unworkable, `bashcov` as a
   fallback) against this project's actual Docker-based Bash test
   harness. Concretely: can either tool run inside the same container
   image scripts/run-tests.sh already builds and uses, without
   requiring host-level instrumentation that would reintroduce exactly
   the host-vs-container divergence AGENTS.md's Tests section warns
   about? Try it against a handful of test files first, not the whole
   suite, to get a fast answer.
2. If viable, add a `--coverage` flag to scripts/run-tests.sh that runs
   the suite (or a representative subset, if running the full suite
   under instrumentation is prohibitively slow) under the chosen tool
   and reports a coverage percentage.
3. Add an initial coverage floor — deliberately generous, since this is
   a starting point, not a target — following this repository's
   existing ratchet-file pattern: look at scripts/docs-size-ratchet.tsv
   (used by scripts/check-docs.sh) for the established shape of a
   ratcheted floor that can only tighten over time, not loosen, and
   mirror that mechanism rather than inventing a new one.
4. If, after evaluation, neither tool proves viable in this harness
   (e.g. both require something the Docker image structurally can't
   provide), do not force a bad fit — instead, write up why, and leave
   #2695 open with that evaluation recorded as a comment, rather than
   landing a flag that doesn't actually measure anything meaningful.

Constraints: do not change scripts/run-tests.sh's existing behaviour
when `--coverage` is not passed — this must be purely additive. Do not
make coverage instrumentation part of the default/CI-required run; it
should be an opt-in flag until the maintainer decides whether to make it
a required check (that decision is separate from this task).

Verification: run `./scripts/run-tests.sh --coverage` (or whatever flag
name you choose — `--coverage` is this prompt's suggestion, not a fixed
requirement) and confirm it produces a coverage number without breaking
the normal (non-coverage) run. Run the normal `./scripts/run-tests.sh`
afterward and confirm it is unaffected. Run `./scripts/lint-shell.sh`
and confirm no new shellcheck findings in the modified script.

Work cost-consciously: the tool evaluation (does kcov/bashcov actually
work in this Docker harness) is the one genuinely ambiguous part of this
task and deserves a mid- or high-capability tier, since getting it wrong
could mean landing an instrumentation flag that silently reports
meaningless numbers; once a tool is confirmed viable, wiring the flag
and ratchet file mechanically is well-specified work suited to a
lower-cost tier.

Deliverable: a PR from a fresh dedicated clone of origin/main,
Conventional Commit title (e.g. `test(run-tests): add a --coverage flag
and an initial coverage floor`), and a `## Changelog` section — if this
PR's title type is `test` or `feat`, judge whether an operator/
contributor would notice the new flag (likely yes, since it's a new
capability for anyone running the suite) and include a `### Added`
entry accordingly; if you conclude it's not notable, write `None.`
explicitly. Reference agent-ops#2695 with a closing keyword, or leave it
open with an evaluation comment if no tool proved viable.
```

## Prompt for R-13 — Give the owner current backlog-growth numbers; revisit the 2026-10-16 volume decision now `#2437` is live

**Bundles:** R-13 only · **Run after:** no prerequisites

```text
You are working with the Pullwright/agent-ops repository: a large,
almost entirely Bash, unattended CI/CD automation pipeline with its own
GitHub issue backlog. This is purely a fact-gathering-and-ask task — it
has no code remedy at all, per this recommendation's own scoping, and
your task is to produce a report and a question, nothing else. Do not
open a pull request and do not change any code, configuration, or
documentation file.

Background: on 2026-10-16, the maintainer decided (recorded in
docs/STANDING-DECISIONS.md) not to manage the open-issue backlog by
volume, while its own stated architectural mitigation — agent-ops#2437
("Priority and Issue Dependencies rank the backlog") — was still
BLOCKED. #2437 has since merged (commit de05b0b1, 2026-11-16). The
backlog itself has kept growing: as of this review, approximately 688
open issues, of which about 515 (≈75%) carry the `pw::type:tech-debt`
label, up from 609/469 at the prior review round. Median open-issue age
is about 85 days, with roughly a third of the backlog over 90 days old
and at least 24 issues untouched for 90+ days — none of this is
currently surfaced in any standing report.

Your task:
1. Get current numbers yourself, don't reuse the ones above verbatim —
   they are already stale by the time you run this. Use `gh issue list
   --search "is:open" --limit 2000` or
   `gh api "search/issues?q=repo:Pullwright/agent-ops+type:issue+state:open"
   --jq .total_count` for the total; a second query filtered by
   `label:pw::type:tech-debt` for the tech-debt share; and compute
   median age and a 90-day-stale count from the `createdAt`/`updatedAt`
   fields of a full issue list pull.
2. Confirm #2437's merge status and read docs/STANDING-DECISIONS.md's
   2026-10-16 entry in full, to present its original reasoning
   accurately.
3. Write up: the current backlog size and tech-debt share, the age
   distribution, confirmation that #2437 (the stated precondition) has
   shipped, and an explicit question for the maintainer — does the
   2026-10-16 decision still hold now that its own precondition is live,
   given the backlog's continued growth?

Do not recommend a specific answer yourself (e.g. "the backlog should
now be actively triaged") — whether the current growth trajectory is
acceptable, and whether #2437's landing changes the earlier decision,
are product/roadmap judgement calls reserved for the maintainer
(AGENTS.md, requirement 36a).

Work cost-consciously: this is a handful of `gh` queries plus
arithmetic on their output and a short write-up — suited to a low-cost
tier throughout; there is no code-level ambiguity or security
consideration here that would warrant a higher tier.

Deliverable: a short written report (not a PR), presenting the current
figures and the explicit question, addressed to the maintainer.
Reference agent-ops#2437 and the 2026-10-16 entry in
docs/STANDING-DECISIONS.md.
```

## Prompt for R-14 — Fix the spec-split rename regression; add a mechanical guard

**Bundles:** R-14 only · **Run after:** no prerequisites

```text
You are working in the Pullwright/agent-ops repository: a large, almost
entirely Bash, unattended CI/CD automation pipeline with an as-built
specification system under docs/spec/, split across numbered files
(e.g. docs/spec/implementation/requirements/the-script-NN.md).
docs/guides/contributing/README.md (around line 247) states a rule:
"never rename or renumber existing files when splitting" a spec
document into more files — new content must occupy the next unused
number, and every pre-existing file must keep its name.

Commit 9235549 (PR #2665, merged 2026-10-25) violated this rule while
splitting the-script-09.md: it moved the pre-existing the-script-10.md's
content into the-script-12.md instead of leaving the-script-10.md where
it was. Confirm this yourself: `git show 9235549^:<path-to>the-script-10.md`
should show a header reading "part 10 of 11" with content that, apart
from the header's own "part N of M" numbering, matches the current
the-script-12.md's content ("part 12 of 14"). This has sat unreverted
for three consecutive review rounds. Neither `scripts/check-docs.sh` nor
`scripts/spec.sh check` currently detects a removed pre-existing path
during a split — confirm this too: run `scripts/spec.sh check` against
the current tree and note that it passes despite the regression.
agent-ops#2694 is the tracking issue, with a fully-scoped implementation
approach already in its own Refiner comment — read `gh issue view 2694`
in full before starting; it may already specify exact file moves and
commands you should follow rather than re-deriving them yourself.

Your task, in one PR:
1. Revert the rename: restore the pre-9235549 the-script-10.md content
   back to a file literally named the-script-10.md (not -12), and move
   whatever split-introduced content currently lives in the slot it
   displaced to the next unused number in the sequence instead — read
   #2694's comment for the exact target numbering it already worked
   out, since re-deriving which file goes where from scratch risks
   getting the sequence wrong a second time.
2. Add a mechanical guard that fails a documentation-only spec-split
   commit which removes a pre-existing path from a spec directory.
   Model this on scripts/check-closing-keyword.sh's own approach: it
   diffs a base ref against a head ref to detect a specific structural
   violation (read that script in full for the diffing technique it
   uses — likely a `git diff --name-status <base>...<head>` filtered for
   deletions/renames under the spec directory). Wire the new check into
   whatever existing check-docs.sh/spec.sh invocation point makes sense,
   so it runs as part of the same CI gate those already run under.

Constraints: do not change any spec content beyond what reverting the
rename requires — do not "improve" the-script-10/-12's actual prose
while you're in there. The new guard must only fire on a genuine
pre-existing-path removal within a spec directory, not on every rename
anywhere in the repo (a spec file split is a specific, narrow pattern —
match it narrowly to avoid false positives on unrelated doc reorganizing
work).

Verification: run `scripts/spec.sh check` and confirm it still passes
after the revert (the content is back in its right place, so it should).
Run the new guard against this exact historical commit (9235549) in a
scratch test, or write a test fixture replicating its shape, and confirm
the guard would have caught it — this is the proof the guard actually
works, not just that it exists. Run `./scripts/check-docs.sh` and
`./scripts/lint-shell.sh` and confirm no new findings.

Work cost-consciously: reverting the specific file move, once #2694's
comment specifies the exact target, is mechanical and suited to a
low-cost tier; designing the new guard's diff logic (deciding exactly
what git-diff shape distinguishes "legitimate split" from "pre-existing
path removed") deserves a mid-cost tier, since getting the detection
logic wrong either misses the exact regression it's meant to catch or
false-positives on ordinary doc work.

Deliverable: a PR from a fresh dedicated clone of origin/main,
Conventional Commit title (e.g. `fix(spec): restore the-script-10's
original name and guard against future spec-split renames`), and a
`## Changelog` section with a `### Fixed` entry (this is a fix-type
PR). Reference agent-ops#2694 with a closing keyword.
```

## Prompt for R-15 — Add hyperlinks to the documentation map

**Bundles:** R-15 only · **Run after:** no prerequisites

```text
You are working in the Pullwright/agent-ops repository: a large, almost
entirely Bash, unattended CI/CD automation pipeline with a documentation
map at docs/README.md, which the project's own docs describe as the
"navigable" entry point to all documentation. As of this review, it
contains 179 distinct backtick-quoted file paths (e.g. `` `docs/guides/
foo.md` ``) and zero real Markdown links (`grep -c '](' docs/README.md`
returns 0). Confirm the current count yourself — it may have changed
since this review was written. The repository publishes a Starlight
docs site from site/; its `rewriteLinks` build step
(site/scripts/sync-docs.mjs, around line 254) only rewrites genuine
Markdown links to work on the published site, so these 179 backtick
paths stay inert (unclickable) there, and starlight-links-validator (the
site's own dead-link checker) cannot validate a path it never sees as a
link in the first place.

Your task: convert all 179 backtick-quoted file-path references in
docs/README.md into real relative Markdown links —
`` `docs/guides/foo.md` `` becomes `[docs/guides/foo.md](guides/foo.md)`
(or whatever relative path correctly resolves from docs/README.md's own
location to the target file — compute this per reference, don't assume
a single fixed prefix works for every path in the file, since some
references point outside docs/ entirely). Do this for every one of the
179 references — this is a mechanical, exhaustive conversion, not a
sample.

Optionally (do this if time/budget allows, but it's secondary to the
link conversion above): add a check to scripts/check-docs.sh that fails
when a backtick-style path appearing in docs/README.md does not resolve
to a real file, independent of the Starlight build's own link
validator — this gives a faster, build-independent signal for a renamed
file that breaks the map.

Constraints: do not change any of docs/README.md's prose or reorganize
its structure — this task only changes backtick spans into links,
nothing else about the file's content. Every link's visible text should
remain the same path string a reader currently sees (don't shorten or
rephrase link text) so the diff is reviewable as "these became links",
not "this also got rewritten".

Verification: after the conversion, build the Starlight site locally
(`cd site && npm ci && npm run build`) and confirm starlight-links-
validator reports no broken links among the newly-added ones (a broken
link here means you computed a relative path wrong). Spot-check at
least 10 of the 179 converted links by following them from a locally
served build, not just by eyeballing the Markdown syntax. If you added
the optional check-docs.sh addition, run `./scripts/check-docs.sh` and
confirm it passes against the current (now-linked) file, then confirm
it fails if you temporarily rename a referenced file (revert the rename
before committing).

Work cost-consciously: this is a bulk mechanical conversion across many
repeated instances of the same pattern — the whole link-conversion part
of this task suits a low-cost tier, and is a good candidate to delegate
in batches (e.g. 30-40 paths at a time) if your environment supports
subagents, since each conversion is independently checkable (does the
relative path resolve). Verify a sample of any delegated batch's output
against the live file tree before accepting it — a plausible-looking but
wrong relative path is the most likely failure mode here. The optional
check-docs.sh addition deserves slightly more care (mid-cost) since it's
new executable logic, not a text transform.

Deliverable: a PR from a fresh dedicated clone of origin/main,
Conventional Commit title (e.g. `docs(readme): link the documentation
map's 179 file references`), and a `## Changelog` section — judge
whether a documentation reader/contributor would notice this (the map
becoming clickable on the public site) and include a `### Changed`
entry if so, or `None.` if you judge it too minor. Reference
agent-ops#3275 in the PR body.
```

## Prompt for R-16 — Fix the three remaining `--help`/usage gaps

**Bundles:** R-16 only · **Run after:** no prerequisites

```text
You are working in the Pullwright/agent-ops repository: a large, almost
entirely Bash, unattended CI/CD automation pipeline whose operator
scripts are expected to handle `--help` safely (print usage, exit 0, no
side effects) — this is already the convention in agent-cycle.sh and
review-cycle.sh; your job is to bring four more scripts in line with it.
Confirm each item below against the current code before fixing it, since
line numbers may have shifted:

1. scripts/publish-dashboard.sh's argument-parsing loop (around lines
   203-209) has a bare `*) shift ;;` catch-all with no `-h|--help` case
   at all — `--help` silently falls through and the script runs a FULL
   PUBLISH (GitHub reads, state writes, dashboard writes). This review
   confirmed it live: `--help` ran for 20+ seconds before being killed,
   with no usage ever printed. This is the seventh consecutive review
   round finding this unchanged (first flagged 2026-08-23).
2. monitor-cycle.sh's argument-parsing loop (around line 164) has no
   `-h`/`--help` case; it currently exits 64 with "unknown argument:
   --help" — the failure is loud and the exit code is at least
   defensibly non-zero, but it never explains its own flags.
3. scripts/check-docs.sh (around lines 71-79) has no `--help` case
   either; `--help` falls through to its `usage()` function, which
   prints one line to stderr and exits 2 — reads as an error, not help.
4. scripts/doctor.sh already has a `-h|--help) usage; exit 0 ;;` case
   (confirm around line 169), which is correct in form — but its
   `usage()` function (defined with `cat >&2 <<'USAGE'`, around line
   131) sends its output to stderr, not stdout, so
   `doctor.sh --help | less` or `doctor.sh --help > out.txt` captures
   nothing even though the exit code is 0.

Your task, in one PR (all four are small, related fixes to the same
"--help behaves correctly" property — bundle them):
1. In scripts/publish-dashboard.sh, add an explicit
   `-h|--help) usage; exit 0 ;;` case before the catch-all, using
   whatever usage-text pattern agent-cycle.sh/review-cycle.sh already
   establish (read one of those for the house style). Separately,
   change the bare `*) shift ;;` catch-all so an unrecognized flag exits
   non-zero with a message, rather than being silently shifted away and
   ignored — this is a second, related fix to the same loop (an unknown
   flag should not silently do nothing, by the same logic that it
   should not silently publish).
2. In monitor-cycle.sh, add a `-h|--help` case with real usage text,
   matching agent-cycle.sh's own help output in structure/tone.
3. In scripts/check-docs.sh, add a `-h|--help` case that prints the
   script's own header-comment description (it already has one at the
   top of the file — reuse its wording rather than writing new prose)
   and exits 0.
4. In scripts/doctor.sh, change usage()'s `cat >&2` to `cat` (stdout),
   so `--help`'s output is capturable and pipeable like every other
   script's.

Constraints: do not change any of these scripts' actual flag-handling
behaviour beyond adding/fixing `--help` and (for publish-dashboard.sh
only) the catch-all's exit behaviour. Do not change doctor.sh's
non-`--help` stderr usage behaviour if any other code path intentionally
writes to stderr (only the `--help` path's destination is in scope).

Verification: for each script, run `<script> --help` directly and
confirm: usage prints, to stdout (pipe it through `| cat` or redirect to
a file and confirm non-empty), and the process exits 0 with no other
side effect (for publish-dashboard.sh specifically, confirm no GitHub
API call or file write happens — run it with network access disabled or
watch for any state-directory write). Run
`scripts/publish-dashboard.sh --bogus-flag` and confirm it now exits
non-zero with a message rather than silently continuing. Run the full
suite via `./scripts/run-tests.sh` for each affected script's test file
and confirm nothing regresses; run `./scripts/lint-shell.sh`.

Work cost-consciously: this whole task is mechanical, well-specified
work — adding a documented flag-handling pattern to four files — and
suits a low-cost tier throughout, including delegation to subagents in
parallel (one per file) if your environment supports it, since each
fix is independently verifiable by just running `<script> --help`.

Deliverable: a PR from a fresh dedicated clone of origin/main,
Conventional Commit title (e.g. `fix(cli): add --help handling to
publish-dashboard.sh, monitor-cycle.sh, and check-docs.sh; fix doctor.sh's
usage stream`), and a `## Changelog` section with a `### Fixed` entry
(this is a fix-type PR). Reference agent-ops#1753 and #3276 with closing
keywords.
```

## Prompt for R-17 — Decompose the next three god-functions/flat-bodies

**Bundles:** R-17 only · **Run after:** no prerequisites

```text
You are working in the Pullwright/agent-ops repository: a large, almost
entirely Bash, unattended CI/CD automation pipeline. Several of its
largest files hold the bulk of their logic in one oversized function or
as an entirely flat, un-functioned top-level script body — a pattern
this review series has tracked across multiple rounds as it keeps
growing rather than shrinking. There is an established precedent for
how to fix this in this codebase: PR #2707 decomposed
`run_standdown_checks` into a family of `_standdown_*`-prefixed helper
functions, and lib/approver.sh already has `_approver_*`-prefixed
helpers (e.g. `_approver_restale_sweep_repo`) from earlier work. Follow
that exact naming precedent — a short, consistent prefix per target,
not a new convention per function.

Four targets, confirm current line counts/ranges yourself before
starting since 83+ commits may have shifted them further since this
review measured them:
1. `lib/enabler.sh`'s `maybe_run_enabler()` — roughly 1,052 lines as of
   this review (issue #1254).
2. `lib/approver.sh`'s `run_approver_stage()` — roughly 525 lines
   (issue #1255).
3. `lib/candidate-gather.sh`'s `compute_skip_lists()` (currently
   starting at line 1090) and `gather_ordered_repos()` (currently
   starting at line 250) — 909 and 839 lines respectively, together 87%
   of the file's 1,998 total lines. Neither has ever had a decomposition
   PR; file the issue #1756 itself already promised for this (titled
   something like "decompose compute_skip_lists/gather_ordered_repos")
   if it still doesn't exist — check with `gh issue list --search
   "compute_skip_lists"` first — before or alongside doing the work,
   since this review found that promised filing was never done (new
   issues #3270/#3271 may already cover this; check their bodies).
4. monitor-cycle.sh's top-level flow — about 1,287 of its 1,549 lines
   (83%) sit outside any named function (issue #1756).

Your task: decompose each target into a family of smaller,
independently testable named helper functions, one target at a time (do
not attempt all four in a single giant PR — land each as its own PR, so
a review of one isn't blocked on the other three, and so a problem found
in one doesn't force reverting all four). For each: identify the
natural sub-steps the god-function/flat-body already implicitly performs
(read the existing comments — this codebase comments liberally, so the
sub-step boundaries are often already marked by a comment block), name
each as a `_<target-prefix>_<step>` function following the
`_standdown_*`/`_approver_*` precedent, and move the corresponding code
into it with the minimum behavioural change needed to call it instead.
`lib/coordinator-phase.sh` and `lib/gather-phase.sh` hold the same
whole-file-is-one-function shape but are explicitly lower priority (not
newly escalating, same shape as before) — do not start those unless
instructed separately; they can follow once these four land.

Constraints: this is a refactor, not a rewrite — do not change any
target's observable behaviour. Do not reorder operations in a way that
could change a side effect's timing (e.g. a log line, a file write, an
early-exit condition) even if the reorder looks harmless; preserve
execution order exactly, only introduce function boundaries around
existing sequences. Keep each new helper focused on one coherent
sub-step — resist the temptation to leave a "misc remainder" catch-all
function, which just relocates the god-function problem one level down
(this is exactly the failure mode F-ARCH-01 found in `run_approver_stage`'s
own history: growth relocated into sibling functions rather than
actually shrinking).

Verification: for each target, run the full existing test suite for its
file via `./scripts/run-tests.sh <name>` inside Docker before and after,
and confirm identical pass/fail results — any behavioural difference
means the decomposition broke something. Where the existing suite's
coverage of the target function is thin, add new test cases for at
least the newly-named helpers' individual sub-behaviours (this
decomposition is a natural opportunity to also improve testability,
since the whole point of named sub-functions is that they become
independently testable — take it). Run `./scripts/lint-shell.sh` after
each PR.

Note on sequencing: lib/candidate-gather.sh is also touched by R-22
(extracting a shared gh-paginated-fetch helper), whose migration targets
include two `gh api --paginate` call sites inside `gather_ordered_repos`
(lines 562 and 652). If R-22's migration work is also in flight, land it
in this file first, so this decomposition starts from the already-
migrated call site rather than needing to be redone around a later
mechanical edit.

Work cost-consciously, but recognize this is cross-cutting, large-effort,
design-level work: reserve a high-capability tier for deciding each
target's actual sub-step boundaries and function names — getting this
wrong (e.g. cutting a boundary through a sequence that has a hidden
ordering dependency) is exactly the kind of mistake a lower-capability
tier is more likely to make silently. Once the boundaries and signatures
are decided, mechanically moving code into the new function bodies, and
writing tests for the newly-named helpers, can be delegated to a mid- or
low-cost tier — verify each delegated piece against the before/after
test-suite comparison above before integrating it.

Deliverable: one PR per target (four PRs total, or three if the
candidate-gather.sh pair lands together since they're in the same file
and issue), each from a fresh dedicated clone of origin/main,
Conventional Commit title (e.g. `refactor(enabler): decompose
maybe_run_enabler into named sub-steps`), and a `## Changelog` section
reading `None.` for each (pure refactors with no behavioural change are
not notable to an operator) unless you judge otherwise. Close the
relevant issue (#1254, #1255, the candidate-gather.sh issue, or #1756's
monitor-cycle.sh portion) with a real closing keyword in each PR.
```

## Prompt for R-18 — Harden `san()` against a bare `..` path segment

**Bundles:** R-18 only · **Run after:** no prerequisites

```text
You are working in the Pullwright/agent-ops repository: a large, almost
entirely Bash, unattended CI/CD automation pipeline. lib/claim-key.sh
defines one function, `san()` (line 17): `san() { local s="$1"; printf
'%s' "${s//\//__}"; }` — it turns a slug or branch name that may contain
`/` into a safe single path segment by replacing every `/` with `__`,
used to build a path like `claims/<repo>/<key>.json` in a state
repository. It has exactly two callers today — lib/claim.sh and
scripts/sweep-orphan-branches.sh (confirm with `grep -rn 'san ' lib/
scripts/` that no third caller has appeared) — and both happen to append
a suffix to `san()`'s output before using it, which incidentally makes a
bare `.` or `..` input unexploitable today. But `san()` itself has no
explicit rejection of a bare `.`/`..` result, so this safety property is
accidental (an artifact of every current caller's own habit) rather than
guaranteed by the function itself. A future caller that drops the
suffix-appending habit would silently inherit an unsafe `san()`.
agent-ops#1172 tracks this with already-specified acceptance criteria.

Your task: add an explicit check inside `san()` itself — not in its
callers — that rejects (or otherwise safely handles; read #1172's own
acceptance criteria for which behaviour it specifies: reject with an
error, or substitute a safe placeholder) a result that is exactly `.`,
exactly `..`, or that contains `../` as a path-traversal component after
the `/`→`__` substitution is applied. Follow #1172's own spec exactly
rather than inventing your own rejection semantics — read `gh issue view
1172` for the precise acceptance criteria before writing the check.

Constraints: do not change san()'s existing `/`→`__` substitution
behaviour for any input that isn't the specific `.`/`..`/`../` case
you're guarding against — every current caller's existing inputs must
produce identical output to before. Do not add a dependency on any
external tool; this is a 1-3 line pure-Bash check added to an
already-tiny function.

Verification: add regression tests to test/claim-key.test.sh (which
already exists and pins the two real callers' shapes) for exactly three
new cases: a bare `.` input, a bare `..` input, and an input containing
`../` as a component — confirm each is rejected/handled per #1172's
spec. Run the existing test/claim-key.test.sh cases too and confirm they
still pass unchanged (the two real callers' shapes must be unaffected).
Run `./scripts/run-tests.sh claim-key` inside Docker and
`./scripts/lint-shell.sh`.

Work cost-consciously: this entire task — a small, well-specified,
already-scoped hardening of a five-line function plus three new test
cases — suits a low-cost model tier from end to end; there is no
ambiguity here (the fix and its test cases are fully specified by
#1172) and no reason to spend a higher tier on it.

Deliverable: a PR from a fresh dedicated clone of origin/main,
Conventional Commit title (e.g. `fix(claim-key): reject a bare .. in
san()`), and a `## Changelog` section — judge this one carefully: it is
a Low-severity hardening fix with no currently-exploitable path (every
real caller is already safe), so `### Security` with a note, or `None.`
if you judge it too minor to be operator-notable, are both defensible;
pick one and say why. Reference agent-ops#1172 with a closing keyword.
```

## Prompt for R-19 — Clean up fixture identity hygiene

**Bundles:** R-19 only · **Run after:** no prerequisites

```text
You are working in the Pullwright/agent-ops repository: a large, almost
entirely Bash, unattended CI/CD automation pipeline whose test suite
lives under test/. As of this review, 33-34 test fixture files reference
the project maintainer's real GitHub usernames (`warwickallen`,
`Warwick-Allen`) and/or the maintainer's real timezone
(`Pacific/Auckland`, in test/fixtures/weekly-limit.txt's "You've hit
your weekly limit · resets Jul 17, 4am (Pacific/Auckland)" string).
Confirm the current count yourself: `grep -rl "warwickallen\|Warwick-Allen"
test/*.sh test/fixtures/**/*.* 2>/dev/null | wc -l` — it has grown by one
or two files each review round, including fixtures that landed within
this review's own window, meaning new tests keep extending the same
real-identity pattern rather than a placeholder. agent-ops#1172... — no,
the tracking issue for this one is agent-ops#1174, which is fully scoped
with a specific placeholder pair already chosen, distinguishing "the
agent's own account" from "the human's second account" (the two real
identities these fixtures currently conflate). Read `gh issue view 1174`
in full for the exact placeholder strings to use — do not invent your
own placeholder pair.

Your task: replace every occurrence of the maintainer's real GitHub
usernames and the real timezone string across all affected test files
and fixtures with #1174's already-specified placeholder pair, preserving
each occurrence's role (if a given occurrence represents "the agent's
own account" in the fixture's scenario, replace it with the placeholder
#1174 designates for that role; if it represents "the human's second
account", use the other placeholder) — do not blanket-replace every
occurrence with a single placeholder if #1174 specifies two distinct
ones for two distinct roles.

Constraints: do not change any test's actual assertions or logic —
this is a pure find-and-replace of identity strings, and every test
must still pass with identical behaviour afterward (the placeholder
pair should be interchangeable with the real identities for whatever
property each test is actually checking). Do not touch
CODEOWNERS or any other non-test file that legitimately references the
maintainer's real, public GitHub identity — this task is scoped to
test/ fixtures only, not the maintainer's actual public identity
information used appropriately elsewhere in the repo.

Verification: run `./scripts/run-tests.sh` for every affected test file
(or the full suite, if the affected files are numerous enough that
listing them individually is error-prone) inside Docker, and confirm
100% pass, identical to before the substitution. Re-run the grep above
after your change and confirm it returns 0 for test/ (the real identity
strings should no longer appear anywhere under test/).

Work cost-consciously: this whole task is a mechanical, well-specified
find-and-replace across many files using one already-chosen placeholder
pair — suited to a low-cost tier end to end, and a good candidate for
batch delegation (split the 33-34 files across a few subagents) if your
environment supports it, since each file's correctness is independently
checkable by re-running its own test.

Deliverable: a PR from a fresh dedicated clone of origin/main,
Conventional Commit title (e.g. `test: replace real maintainer identity
strings in fixtures with placeholders`), and a `## Changelog` section
reading `None.` (a `test`-type PR with no operator-visible behaviour
change). Reference agent-ops#1174 with a closing keyword.
```

## Prompt for R-20 — Add `.editorconfig` and `.shellcheckrc`

**Bundles:** R-20 only · **Run after:** no prerequisites

```text
You are working in the Pullwright/agent-ops repository: a large, almost
entirely Bash, unattended CI/CD automation pipeline with about 100 Bash
scripts, 18 GitHub Actions workflow files, and a Starlight docs site
under site/. Neither a `.editorconfig` nor a `.shellcheckrc` file exists
anywhere in the repository (confirm with `find . -iname ".editorconfig"
-o -iname ".shellcheckrc" -not -path "./.git/*"`). The contributing
guide (docs/guides/contributing/README.md) already documents a known
trap: the host's locally-installed shellcheck version and CI's own
pinned version (currently v0.11.0, per deploy/docker/Dockerfile's
SHELLCHECK_VERSION ARG) disagree on some checks. agent-ops#1758 tracks
adding both files; it has been open at least three consecutive review
rounds.

Your task:
1. Add a `.editorconfig` at the repository root covering `.sh`, `.md`,
   `.json`, and `.yml`/`.yaml` files, matching this project's actual
   existing conventions — do not guess at indentation/line-ending
   style; derive it from the files themselves (e.g. check a sample of
   `.sh` files for tab-vs-space indentation and trailing-newline
   convention, check `.json` files like config.schema.json for their
   actual indent width) so the file documents what this codebase
   already does, not an arbitrary standard.
2. Add a `.shellcheckrc` at the repository root that mirrors
   scripts/lint-shell.sh's own rule configuration — read that script in
   full first to see exactly which shellcheck options/excludes/severity
   it currently passes on the command line (e.g. any `-e`/`--exclude`,
   `-S`/`--severity`, or `-x`/`--external-sources` flags), and encode
   the same configuration in `.shellcheckrc` form so a contributor
   running bare `shellcheck` locally (without scripts/lint-shell.sh's
   own flags) sees the same results CI does. This is specifically meant
   to narrow the host/CI shellcheck-version split the contributing guide
   already flags as a trap — the .shellcheckrc can standardize *options*
   even though it can't pin the shellcheck *version* itself.

Constraints: do not change scripts/lint-shell.sh's own invocation — the
new .shellcheckrc should make a bare `shellcheck` call converge toward
lint-shell.sh's behavior, not replace or duplicate lint-shell.sh's own
logic. Do not introduce any new editorconfig rule that would require
reformatting existing files to comply — this file documents current
convention, it does not change it; if any existing file would newly
"violate" the .editorconfig you write, loosen that one rule rather than
reformatting the repository as a side effect of this task.

Verification: after adding .shellcheckrc, run bare `shellcheck
lib/*.sh scripts/*.sh` (without lint-shell.sh's own flags) on a sample
of files and confirm the result set is now closer to (ideally identical
to) what `./scripts/lint-shell.sh` reports for the same files. Open a
sample of files covered by the new .editorconfig in an editor that
respects it (or use the `editorconfig-checker` CLI tool if available)
and confirm no unexpected reformatting is suggested for already-
committed files.

Work cost-consciously: this whole task — deriving existing conventions
from the codebase and encoding them into two small configuration files
— is mechanical, well-specified work suited to a low-cost tier end to
end.

Deliverable: a PR from a fresh dedicated clone of origin/main,
Conventional Commit title (e.g. `chore: add .editorconfig and
.shellcheckrc`), and a `## Changelog` section reading `None.` (a
`chore`-type PR). Reference agent-ops#1758 with a closing keyword.
```

## Prompt for R-21 — Widen the `cfg()`/`expand_home()` dedup scope

**Bundles:** R-21 only · **Run after:** no prerequisites

```text
You are working in the Pullwright/agent-ops repository: a large, almost
entirely Bash, unattended CI/CD automation pipeline with a canonical
config-access module, lib/config-access.sh, defining `cfg()` and
`expand_home()`. As of this review, `cfg()` is independently redefined
(not sourced from the canonical module) in 15 other files, and
`expand_home()` in 22 other files — confirm current counts yourself with
`grep -rl '^cfg() {' --include=*.sh . | grep -v lib/config-access.sh`
and the equivalent for `expand_home()`. Only 6 non-test files actually
source lib/config-access.sh: the three cycle entrypoints plus
scripts/collect-host-facts.sh and scripts/collect-viewer-probe.sh. A
prior review round's "scope correction" already widened the known file
list from 2 to ~15/~20, but that correction's own grep was confined to
`scripts/*.sh` and missed `deploy/docker/*.sh` entirely — this review
found three more pre-existing (not newly-added) redefinitions there:
deploy/docker/render-crontab.sh (cfg()), and deploy/docker/entrypoint.sh
and deploy/docker/watchtower-pre-update.sh (expand_home()).
agent-ops#1755 tracks this; its own scope note should be widened again
to explicitly include deploy/docker/, not re-filed as a new issue (this
review's dedup-first rule: an issue already covering this gets its scope
corrected, not duplicated).

Your task: for every file that independently redefines `cfg()` and/or
`expand_home()` instead of sourcing lib/config-access.sh — re-derive the
current full list yourself with the grep commands above rather than
trusting this prompt's counts, since they may have shifted — remove the
local definition and add `source "$(dirname
"${BASH_SOURCE[0]}")/../lib/config-access.sh"` (or whatever relative
path correctly resolves from each file's own location; compute this per
file, since scripts/ and deploy/docker/ sit at different depths) in its
place.

Before removing any local definition, check whether that file's own
version differs in behaviour from the canonical one — a prior review
round's spot-check found 7 files (unchanged as of this review) whose
local `cfg()`/`expand_home()` diverge in stderr-suppression behaviour
(e.g. a local copy that redirects a jq error to /dev/null where the
canonical version lets it surface, or vice versa). For any file where
you find such a divergence, do NOT silently switch it to the canonical
behaviour as a side effect of this migration — that is a behavioural
change hiding inside a refactor. Instead, either: (a) confirm the
divergence doesn't actually matter for that caller's real usage (e.g.
the suppressed error path is never reachable there) and migrate it,
noting this in your PR description, or (b) leave that specific file's
local definition in place for now and list it explicitly in your PR
description as a follow-up requiring its own behavioural decision.

Constraints: do this incrementally if the full ~15/~22-file migration is
large enough to risk one unreviewable PR — multiple smaller PRs, each
migrating a batch of files with no behavioural divergence, are
preferable to one giant PR. Do not touch lib/config-access.sh's own
`cfg()`/`expand_home()` implementations in this task.

Verification: after each file's migration, run that file's own test
(if one exists) via `./scripts/run-tests.sh <name>` inside Docker and
confirm no regression. Run the full suite at the end of each PR. Run
`./scripts/lint-shell.sh` and confirm no new findings (a `source` of a
relative path that doesn't resolve correctly in every invocation context
is exactly the kind of thing shellcheck or a live test run would catch).

Note on sequencing: this task and R-03 (bounding do_push/do_fetch) both
touch scripts/state-sync.sh, in different functions. If both are being
worked at once, let R-03 land first — it's the higher-severity fix.

Work cost-consciously: the mechanical part (removing a local definition,
adding a correctly-pathed `source` line) suits a low-cost tier and is a
good candidate for batch delegation across the file list; reserve your
own (mid-cost) judgement for the stderr-suppression-divergence check on
each file before migrating it — that's the one place a wrong call
quietly changes behaviour rather than just refactoring it.

Deliverable: one or more PRs from a fresh dedicated clone of
origin/main, Conventional Commit title (e.g. `refactor(config): source
the canonical cfg()/expand_home() in <N> files`), and a `## Changelog`
section reading `None.` per PR unless a behavioural divergence was
deliberately resolved as part of a migration, in which case note it
under `### Fixed`. Reference agent-ops#1755, and widen its own scope
note (via an issue comment) to explicitly include deploy/docker/ if that
hasn't already been done.
```

## Prompt for R-22 — Extract a shared paginated-fetch helper

**Bundles:** R-22 only · **Run after:** no prerequisites

```text
You are working in the Pullwright/agent-ops repository: a large, almost
entirely Bash, unattended CI/CD automation pipeline that makes heavy use
of `gh api ... --paginate` to read GitHub issue/PR/timeline data across
multiple pages. No shared helper for this idiom exists —
lib/github-limit.sh (729 lines) has a rate-limit-retry `gh()` wrapper
(around line 696) but no paginated-fetch function; confirm with `grep -n
"gh_paginated_fetch" --include=*.sh -r .` returning nothing. A broad
grep for the underlying idiom (`api.*--paginate`) finds roughly 76
matches across roughly 34 distinct files as of this review — re-run this
yourself, since two new copy-pasted instances landed in just the window
this review covered, meaning the count is actively growing, not static.
agent-ops#1919 is the tracking issue; its own body cites a stale "13+
files" estimate — flag in your PR that the real count is now much
higher, so whoever next reads #1919 doesn't undercount a third time, the
same mistake this review found happened with a different dedup issue
(#1755/R-21).

One concrete, named site this would fix: scripts/publish-dashboard.sh's
open-issues fetch (around line 3437: `gh_call api
"repos/$slug/issues?state=open&per_page=30"`, with no `--paginate` at
all — capped at 30 rows while the repository has hundreds of open
issues, tracked separately as F-CI-02/agent-ops#1171).

Your task:
1. Write a `gh_paginated_fetch(endpoint, jq_filter)` function in
   lib/github-limit.sh that matches the existing `gh api ... --paginate
   --jq '...'` idiom's behaviour exactly — read at least 4-5 of the 76
   existing call sites first to confirm what "exactly" means here (do
   they all pass `--jq` the same way per page, or do some aggregate
   differently?) before assuming one function signature covers every
   site; if the idiom varies in a way one function can't cleanly cover,
   say so in your PR and scope the helper to the common case plus a
   clearly-named escape hatch for the rest, rather than forcing every
   site into a signature that doesn't fit.
2. Migrate call sites to the new helper incrementally, one or a small
   batch at a time, each with test coverage confirming identical output
   before and after the migration — do not attempt all 34 files in one
   PR. Prioritize scripts/publish-dashboard.sh's open-issues fetch
   first, since it is the one concrete site this review names and ties
   to a separate finding (F-CI-02) — migrating it to
   `gh_paginated_fetch` is a natural first step toward actually fixing
   the 30-row cap (full pagination is issue #1171's own scope; this
   task's job is only to make the call site use the shared helper, not
   necessarily to also remove the cap in the same PR unless you judge
   it trivial to do both together).

Constraints: `gh_paginated_fetch`'s behaviour must be a drop-in
replacement at each migrated call site — same output shape, same error
handling — this is a dedup refactor, not a behavioural change (except at
the one site above, where you may also fix the pagination cap if
convenient). Do not migrate a call site whose existing behaviour you
can't first pin down with a test, since "did the migration preserve
behaviour" is only provable against a test that already captured the
old behaviour.

Verification: for each migrated call site, run its file's own test via
`./scripts/run-tests.sh <name>` inside Docker before and after the
migration and confirm identical results; add a new test asserting
`gh_paginated_fetch` itself against a fixture spanning multiple pages
(mirror the multi-page fixture pattern scripts/gather-source-state.sh's
own `api_json_paged` sibling helper and its test already use, if one
exists — check test/gather-source-state.test.sh for that pattern before
inventing a new fixture shape). Run `./scripts/lint-shell.sh`.

Note on sequencing: this task's migration touches
lib/candidate-gather.sh at two call sites (lines 562 and 652, inside
`gather_ordered_repos`), which R-17 also decomposes. If R-17's work on
lib/candidate-gather.sh is also in flight, land this migration in that
file first, so R-17's decomposition starts from the already-migrated
call site.

Work cost-consciously: designing `gh_paginated_fetch`'s signature so it
actually covers the idiom's real variation (not just the first call
site you happen to read) is the one part of this task that benefits
from a mid- or high-capability tier; the incremental, one-call-site-at-
a-time migration, once the helper exists, is mechanical and well-suited
to delegation to a low-cost tier in small batches, each independently
verified against its own before/after test.

Deliverable: one PR for the helper itself plus an initial migration
batch (publish-dashboard.sh's call site at minimum), and further PRs for
subsequent batches, each from a fresh dedicated clone of origin/main,
Conventional Commit title (e.g. `refactor(github-limit): add
gh_paginated_fetch and migrate publish-dashboard.sh's open-issues
fetch`), and a `## Changelog` section reading `None.` per PR for the
pure-refactor batches, or a `### Fixed` entry if you also lift the
30-row cap at the publish-dashboard.sh site. Reference agent-ops#1919 in
every PR, and add a comment to #1919 itself noting its "13+ files"
estimate is stale (cite the ~76/34 figure you re-confirm).
```

## Prompt for R-23 — Apply the already-proven flaky-test fix at its new location

**Bundles:** R-23 only · **Run after:** no prerequisites

```text
You are working in the Pullwright/agent-ops repository: a large, almost
entirely Bash, unattended CI/CD automation pipeline. A known-flaky test
assertion using `run_window 20` (a timing-tolerance helper call) has
already had its fix proven elsewhere in this codebase: issue #1722's
sibling fix in test/state-sync.test.sh already changed an identical
`run_window 20` call to `run_window 30` to absorb timing slack, and that
fix has been stable since. A separate, still-open issue, agent-ops#1205,
asks for the identical one-line change at a second location —
originally test/publish-dashboard.test.sh:1548. Commit 392e64f2 (PR
#3082, "split launcher cadence tests out of publish-dashboard.test.sh")
relocated that exact assertion into a new file,
test/publish-dashboard-launcher-ticks.test.sh, without applying the
already-known fix even though the commit touched that precise line.
Confirm the assertion's current location and exact line yourself —
`grep -n "run_window 20"
test/publish-dashboard-launcher-ticks.test.sh` — since further
refactors may have moved it again since this review.

Your task: change that one `run_window 20` call to `run_window 30` at
its current location in test/publish-dashboard-launcher-ticks.test.sh,
identical to the fix already proven in test/state-sync.test.sh per
#1722. Do not change any other assertion in the file, and do not
otherwise modify the test's logic — this is a one-line timing-tolerance
widening, nothing else.

Constraints: do not increase the tolerance beyond 30 (match the proven
sibling fix's value exactly, rather than picking a new number) — the
point of reusing #1722's exact fix is that it's already demonstrated
stable, not that "more tolerance is better".

Verification: run the specific test file repeatedly —
`./scripts/run-tests.sh publish-dashboard-launcher-ticks` inside Docker,
ideally several times in a row (this is a flaky test, so one green run
doesn't prove the fix; if your environment allows a quick loop, run it
5-10 times and confirm no flake) — before and after the change, to
confirm the change actually reduces observed flakiness rather than just
changing a number with no effect. Run `./scripts/lint-shell.sh`.

Work cost-consciously: this entire task is a one-line, already-proven
change with a known-good target value — it suits a low-cost model tier
completely; there is nothing here warranting any deliberation beyond
locating the current line and applying the identical fix #1722 already
validated.

Deliverable: a PR from a fresh dedicated clone of origin/main,
Conventional Commit title (e.g. `test(publish-dashboard): widen
run_window tolerance in the launcher-ticks test`), and a `## Changelog`
section reading `None.` (a `test`-type PR, not one of the three types
requiring the section). Reference agent-ops#1205 with a closing keyword.
```

## Prompt for R-24 — Close stale issues describing already-resolved work

**Bundles:** R-24 only · **Run after:** no prerequisites

```text
You are working with the Pullwright/agent-ops repository: a large,
almost entirely Bash, unattended CI/CD automation pipeline with a
GitHub issue backlog. This is a fact-gathering-and-draft task, not a
task where you take the closing action yourself — closing a GitHub issue
is a repository-management action; per this project's own review
conventions, drafting the evidence and a ready-to-post closing comment
is the right scope here, with the actual close (or authorization to
close it) left to the maintainer, unless you are told separately and
explicitly that you have the authority to close issues on this
repository directly.

The fact pattern: agent-ops#2326 describes a documentation-size-budget
condition that this review found no longer holds. Confirm it yourself:
`scripts/check-docs.sh`'s own budget check (around line 90) enforces a
100,000-byte limit per spec file; the-script-08.md (the file #2326
names) is currently 89,412 bytes, under budget, with no ratchet-file row
needed. A prior review round had attributed this file's fix to PR #2665
— but #2665 actually split a different file, the-script-09.md, not -08
— so that attribution was itself wrong; confirm by reading #2665's own
diff (`gh pr view 2665 --json files`) and checking which numbered file
it actually touched.

Your task:
1. Re-confirm both facts above against the current repository state
   (the byte count may have moved again, and you should verify the
   #2665 misattribution yourself rather than trusting this prompt).
2. Draft a closing comment for #2326 that states: the size-budget
   condition it originally described no longer holds (current byte
   count vs. the 100,000-byte budget), and that the prior attribution
   of its fix to #2665 was incorrect (name what #2665 actually did
   instead).
3. Present this draft to the maintainer, along with the evidence, and
   ask them to review and close the issue (or to tell you explicitly
   that you may close it yourself, if that's within your actual
   permissions for this task).

Do not post the comment or close the issue without that confirmation,
unless your task instructions for this specific run already grant you
that authority explicitly — in the default case, treat this as
gather-and-ask, matching how this recommendation's own review scoped
it.

Work cost-consciously: this is a couple of `gh` lookups, a byte-count
check, and drafting one short comment — suited to a low-cost tier
throughout.

Deliverable: a short written report (not a PR) with the confirmed
current byte count, the corrected attribution, and the drafted closing
comment text, addressed to the maintainer for review. Reference
agent-ops#2326 and #2665.
```

## Prompt for R-25 — Add a contributor prerequisites checklist; pin `site/`'s Node version

**Bundles:** R-25 only · **Run after:** no prerequisites

```text
You are working in the Pullwright/agent-ops repository: a large, almost
entirely Bash, unattended CI/CD automation pipeline with a Starlight
docs site under site/. CONTRIBUTING.md is currently nine lines of
pointers to other documents, with no up-front prerequisites list.
Confirm the current gaps yourself: the `.githooks` opt-in
(`git config core.hooksPath .githooks`) is documented only in
AGENTS.md (around line 136) and a hook script's own header comment, not
in any contributor-facing checklist; site/ has no pinned local Node
version (no site/.nvmrc, no `engines` field in site/package.json) even
though .github/workflows/docs-site.yml (around line 59) pins Node 24 for
CI; and site/scripts/sync-docs.mjs refuses to run against a shallow
clone, with no message explaining why, so a contributor who cloned with
`--depth 1` (the default for some git GUI tools and quick clones) hits
an unexplained failure trying to build the docs site locally.
agent-ops#3279 tracks this, filed new this review round — read its body
for any additional detail it specifies.

Your task:
1. Add a prerequisites-and-first-run checklist to the contributing
   guide. Decide whether this belongs in CONTRIBUTING.md itself (keeping
   it a single on-ramp) or in
   docs/guides/contributing/README.md (the "comprehensive" guide
   CONTRIBUTING.md already points to) — read both files first; this
   project's documentation conventions favor exactly one place being
   authoritative for a given topic rather than duplicating content, so
   pick the one that's the more natural home and have the other point to
   it if needed, rather than writing the checklist twice. The checklist
   should cover at minimum: Docker, `jq`, `gh`, Node (and which version),
   `shellcheck` — what each is needed for and how a contributor confirms
   they have it — the `.githooks` opt-in command and what it does, and
   the shallow-clone caveat for building the docs site (a one-line note:
   "the docs site build needs full git history; clone without --depth 1,
   or run `git fetch --unshallow` in an existing shallow clone").
2. Add site/.nvmrc containing `24`, matching the version
   .github/workflows/docs-site.yml already pins for CI.

Constraints: do not duplicate the full contributing guide's content into
CONTRIBUTING.md — the nine-line pointer file's existing role (a fast
on-ramp to the fuller guide) should stay intact; the new checklist is an
addition, not a replacement for that structure. Do not change
site/scripts/sync-docs.mjs's actual shallow-clone refusal behaviour —
this task documents the existing behaviour, it doesn't change it (though
if you find the refusal's own error message is easy to improve with a
one-line addition explaining why, that's a reasonable bonus but
secondary to the documentation task).

Verification: after adding site/.nvmrc, run `cd site && nvm use` (or
confirm manually that the file contains exactly `24`) and confirm it
doesn't conflict with anything site/package.json declares. Read the new
checklist yourself as if you were a contributor who has never set up
this repository, and confirm each item is actionable (names the command
to run or the thing to check, not just the tool's name). If
./scripts/check-docs.sh covers CONTRIBUTING.md or the contributing guide
for any convention (size budget, TOC), run it and confirm no new
violation.

Work cost-consciously: this whole task — writing a factual checklist
from already-known gaps and adding one small pinning file — is
mechanical, well-specified documentation work suited to a low-cost tier
end to end.

Deliverable: a PR from a fresh dedicated clone of origin/main,
Conventional Commit title (e.g. `docs(contributing): add a prerequisites
checklist; pin site/'s Node version`), and a `## Changelog` section
reading `None.` (a `docs`-type PR). Reference agent-ops#3279 with a
closing keyword.
```

## Prompt for R-26 — Fix dashboard table-row ARIA semantics

**Bundles:** R-26 only · **Run after:** no prerequisites

```text
You are working in the Pullwright/agent-ops repository: a large, almost
entirely Bash, unattended CI/CD automation pipeline with a monitoring
dashboard, a single static page at dashboard/index.html. Its
`makeActivatable(elm, activate)` helper (around line 358) sets
`role="button"` and `tabindex="0"` on an element and wires up click/
keyboard activation; it's applied to `<tr class="clickable">` elements
for at least three widgets on the page (cycle rows, void-item rows,
fleet-node cards — e.g. around lines 2851-2857 for the cycle rows, and
again around line 3023 for another widget; confirm current line numbers
yourself, they will have shifted). Overriding a `<tr>`'s native role with
`role="button"` means a screen reader announces the row as one generic
button rather than as a table row — losing the row's association with
its column headers (`<th>` elements in the same table), even though
keyboard activation (Enter/Space) already works correctly. This is
distinct from a separate, already-tracked issue (#1394, about aria-label
text not reflecting expand/collapse state) — do not conflate the two;
this task is purely about the role/semantics issue, not the label text.
agent-ops#3277 tracks this, filed new this review round.

Your task: for every `<tr>` currently made activatable via
`makeActivatable`, move the `tabindex` and the click/keyboard activation
handling onto an inner element inside the row's first `<td>` instead of
the `<tr>` itself, and leave the `<tr>` with its native, un-overridden
table-row role. The inner control should carry whatever `aria-expanded`
state is appropriate (the row's current expand/collapse state, true/
false) so a screen reader announces both the control's own role
(whatever you give it — a button role on the inner control is
appropriate, since that element genuinely is a toggle) and the state
change when it's activated. You will likely need to either modify
`makeActivatable` itself to accept "the element to make activatable" and
"the element whose content changes" as two separate parameters (if it
doesn't already cleanly separate them), or write a small variant for
this specific row-widget case — read the function's current signature
and all three current call sites before deciding which approach keeps
the code cleanest.

Constraints: keyboard operation (Enter/Space triggering the same
expand/collapse behaviour) must keep working identically after this
change — this is an ARIA-semantics fix, not a functional change to what
happens when a row is activated. Do not change the row's visual
appearance or the first cell's visible content, only its semantic
role/tabindex/aria attributes and which element carries them. Apply the
fix consistently across all current `makeActivatable`-on-`<tr>` call
sites, not just the first one you find — re-grep for every usage before
declaring this done.

Verification: this review found the issue from reading the source only,
not from testing in a live browser — you should go further: open
dashboard/index.html in a browser (or load it via whatever local-serving
mechanism this project's dev docs describe, if any) and manually confirm
with the browser's own accessibility inspector (e.g. Chrome DevTools'
Accessibility pane) that each affected row now reports as a table row
with an inner, separately-focusable activatable control, and that
Tab/Enter/Space still navigate and activate as before. If the dashboard
has any existing browser-based or snapshot test (check test/ for a
dashboard HTML/DOM test), run it and confirm no regression; if none
exists, note that in your PR description rather than claiming coverage
that doesn't exist.

Work cost-consciously: this is a small, self-contained frontend change
to one file — suited to a mid-cost tier for the actual DOM/ARIA
restructuring (getting the aria-expanded wiring and the inner-vs-outer
element split right benefits from a bit more care than purely mechanical
work), with manual verification being something you should do yourself
rather than delegate, since this specific defect was never checked in a
real browser before and that's the gap this fix needs to close.

Deliverable: a PR from a fresh dedicated clone of origin/main,
Conventional Commit title (e.g. `fix(dashboard): move clickable-row
activation off the <tr> role`), and a `## Changelog` section with a
`### Fixed` entry (accessibility fixes are operator/user-notable; this
is a fix-type PR regardless). Reference agent-ops#3277 with a closing
keyword, and note #1394 in the PR body as a related-but-distinct issue
you did not address.
```

## Prompt for R-27 — Add a secret-scanning CI gate; confirm push protection

**Bundles:** R-27 only · **Run after:** no prerequisites

```text
You are working in the Pullwright/agent-ops repository: a large, almost
entirely Bash, unattended CI/CD automation pipeline. As of this review,
no secret-scanning job (gitleaks, trufflehog, detect-secrets, or
equivalent) exists anywhere in CI — confirm with `grep -rli
"gitleaks\|trufflehog\|secret-scan\|detect-secrets" .github .githooks
scripts`, expecting no hits. CodeQL (`.github/workflows/codeql.yml`,
around line 38) analyses only the `actions` language; Bash is not a
CodeQL-supported language, so it provides no coverage here. The
installation guide has operators place a live GitHub PAT into a local
`.env` file on each fleet node. agent-ops#3273 tracks this, filed new
this review round.

This task has two parts with different ownership:

Part A — ordinary implementer work, do this yourself:
Add a secret-scanning job (gitleaks is a reasonable default choice —
it's widely used, has an official GitHub Action, and needs no paid
service — but pick whichever tool best fits this repository's existing
CI patterns if you have a good reason to prefer another) as a new,
required status check in the appropriate workflow file(s) under
.github/workflows/. Configure it to scan the full repository history on
a schedule and the diff on every PR (most gitleaks-action configurations
support both modes) so it catches both a newly-introduced secret and
one already sitting in history. Follow this repository's existing
SHA-pinning convention for any new third-party Action `uses:` line you
add (see R-07's prompt and .github/workflows/docs-site.yml for the
pattern) rather than introducing a new mutable-tag reference into a
freshly-hardened area.

Part B — a settings question for the maintainer, do NOT act on this
yourself:
GitHub's push protection (a platform feature that blocks a push
containing a recognizable secret pattern, separate from and complementary
to a CI-time scan) cannot be confirmed enabled or disabled from a
checkout — it's a repository or organization setting. Check whether your
own environment's credentials can read this (`gh api
repos/Pullwright/agent-ops --jq
.security_and_analysis.secret_scanning_push_protection` is one way, if
your token has admin/settings read access); if you can read it, report
what it shows. If you cannot, say so explicitly rather than guessing,
and ask the maintainer to confirm and document the current setting.
Enabling or disabling this setting, if it turns out to need changing, is
an account/settings action reserved for the maintainer (AGENTS.md,
requirement 36a) — do not attempt to change it yourself even if your
credentials happen to permit it.

Constraints for Part A: the new job must become a required status check
alongside the existing ones (shellcheck, the build/test matrix,
commit-format, etc.) — adding it as a required check needs the same
ruleset-editing permission R-04's prompt discusses, which this project
reserves for the maintainer; add the workflow job itself and ask the
maintainer to add it to the required-checks list, rather than assuming
you can edit the ruleset. Make sure the scan doesn't choke on this
repository's test fixtures, some of which deliberately contain
token-shaped strings for redaction testing (see lib/redact.sh and
test/redact.test.sh) — these are not real secrets, but a naive scanner
may flag them; configure an allowlist/exclusion for known fixture paths
rather than disabling the scan's sensitivity broadly.

Verification for Part A: open the PR and confirm the new job actually
runs and reports a result (not just that the YAML parses); deliberately
introduce a fixture commit with an obviously-fake-but-pattern-matching
secret in a scratch branch (never in the real PR) to confirm the job
would actually catch something, then confirm your allowlist correctly
excludes the real test fixtures without excluding everything.

Work cost-consciously: adding a well-known CI job following an
established pattern (gitleaks-action or equivalent, SHA-pinned per
existing convention) is mechanical, well-specified work suited to a
low- or mid-cost tier; the one judgement call (tuning the fixture
allowlist narrowly enough to still catch a real secret) deserves a
slightly closer look before merging. Part B is a short settings check
and a question, suited to a low-cost tier.

Deliverable: for Part A, a PR from a fresh dedicated clone of
origin/main, Conventional Commit title (e.g. `ci: add a gitleaks
secret-scanning job`), and a `## Changelog` section with a `### Added`
entry (this is a `ci`-type PR, not one of the three mandatory types, but
a new security gate is worth noting for an operator regardless — include
it). Reference agent-ops#3273 in the PR body, and ask the maintainer
separately to add the new check to the required-status-checks ruleset
(the same owner-only action R-04's prompt covers). For Part B, a short
written note (not a PR) with the push-protection setting's current
state (or a note that you could not read it) addressed to the
maintainer.
```

## Prompt for R-28 — Digest-pin the base image and Compose sidecars

**Bundles:** R-28 only · **Run after:** no prerequisites

```text
You are working in the Pullwright/agent-ops repository: a large, almost
entirely Bash, unattended CI/CD automation pipeline deployed via Docker.
deploy/docker/Dockerfile's base image (`FROM ubuntu:24.04`, around line
25) and deploy/docker/compose.yaml's two sidecar images
(`containrrr/watchtower:1.7.1` around line 1131, and
`tailscale/tailscale:v1.106.4` around line 825) are all pinned to a
mutable tag, not an immutable digest — confirm current lines/tags
yourself, since both the base-image tag and the sidecar versions may
have moved since this review. The existing toolchain-drift detector
(scripts/check-docker-toolchain-drift.sh, see R-06's prompt) only
checks the four hand-pinned ARG versions in the Dockerfile (supercronic,
shellcheck, Claude Code, Grok Build) — it does not cover the base image
or either sidecar, so a rebuild of the same commit at a different time
can silently produce a different actual image. agent-ops#3274 tracks
this, filed new this review round.

Your task: convert each of the three image references to the
`image@sha256:<digest>` (or `FROM ubuntu:24.04@sha256:<digest>` for the
Dockerfile) form, resolving each tag to its current digest yourself
(e.g. `docker pull ubuntu:24.04 && docker inspect --format='{{index
.RepoDigests 0}}' ubuntu:24.04`, or the equivalent registry API call if
you don't have Docker available locally) rather than guessing or reusing
a digest from memory — a wrong digest pin breaks every subsequent build
immediately, which is at least a fail-safe failure mode, but still worth
getting right the first time. Keep a human-readable comment noting the
tag the digest corresponds to, following whatever comment convention
this Dockerfile/compose.yaml already uses for its other pins (read the
existing ARG comments in the Dockerfile for the house style).

Constraints: do not change which version of any image is in use — this
pins the currently-deployed tag's own digest, it does not upgrade
anything. The existing `docker` Dependabot ecosystem entry
(.github/dependabot.yml, `directory: "/deploy/docker"`) is what keeps a
digest-pinned reference current going forward — do not add any new
update mechanism; just confirm (see Verification below) that Dependabot
correctly handles a digest-pinned Dockerfile/compose reference, since
that's a precondition for this fix not becoming a second kind of drift
(a digest that's pinned but never updated).

Verification: after pinning, build the image locally if your
environment permits it (`docker build -f deploy/docker/Dockerfile
deploy/docker`) and confirm it succeeds against the new digest. For
compose.yaml, run `docker compose -f deploy/docker/compose.yaml config`
(or equivalent) and confirm it parses correctly with the digest-pinned
image references. Check Dependabot's own documentation or existing
digest-pinned PRs in this repository's history (if any docker-ecosystem
PR has touched a digest before) to confirm it handles this format; if
you can't find prior evidence either way, note that as an open question
in your PR rather than asserting it works.

Work cost-consciously: resolving three image tags to their current
digests and updating the references is mechanical, well-specified work
suited to a low-cost tier throughout; there's no design judgement here
beyond getting the digest resolution right, which is a verification
step, not a capability-tier concern.

Deliverable: a PR from a fresh dedicated clone of origin/main,
Conventional Commit title (e.g. `build(docker): digest-pin the base
image and compose sidecars`), and a `## Changelog` section reading
`None.` (a `build`-type PR with no operator-visible behaviour change,
unless you judge the supply-chain hardening itself worth a `###
Security` note). Reference agent-ops#3274 with a closing keyword.
```

## Prompt for R-29 — Investigate the ~1-hour node-image build time

**Bundles:** R-29 only · **Run after:** no prerequisites

```text
You are working with the Pullwright/agent-ops repository: a large,
almost entirely Bash, unattended CI/CD automation pipeline whose
"Build the node image" GitHub Actions workflow builds and tests the
project's Docker image. As of this review, a small sample (3 runs) of
that workflow showed a median wall time of about 55 minutes against a
90-minute `timeout-minutes` on the build-and-test job
(.github/workflows/build-image.yml, around line 273), while the
contributing guide states the test suite itself takes about 20 minutes
— implying other steps (the image build itself, pushing to GHCR, or
something else) dominate the remaining ~35 minutes. This is explicitly
indicative only, from a sample of 3 — your job is to get a real
breakdown, not to optimize anything yet.

Your task: pull per-job and per-step durations for a larger sample of
recent runs of this workflow — `gh run list --workflow "Build the node
image" --branch main --limit 20` to get a list of recent run IDs, then
`gh run view <id> --json jobs` for each (or as many as you can
efficiently pull) to get per-job timing, and drill into per-step timing
within the job that dominates if the per-job view doesn't already break
it down finely enough (the GitHub Actions UI/API usually exposes
per-step start/end timestamps within a job's log metadata — check `gh
api repos/Pullwright/agent-ops/actions/runs/<run_id>/jobs --jq
'.jobs[].steps'` for per-step timing if `gh run view` doesn't give you
enough detail).

Identify which step(s) actually dominate the ~55-minute median: is it
the image build itself (installing packages, downloading/verifying the
four pinned toolchain binaries), running the ~130K-line test suite
inside the built image, or pushing the multi-arch image to GHCR? Report
the breakdown with enough precision (per-step median across your
sample, not just one run's numbers) that a future optimization effort
would know where to look, rather than guessing.

Constraints: this is investigation only — do not make any change to the
workflow, the Dockerfile, or the test suite as part of this task. If
your breakdown clearly points to an obvious, low-risk improvement (e.g.
a layer-caching opportunity that's trivially safe), you may note it as a
suggestion in your report, but do not implement it here — implementing a
build-time optimization based on this investigation's findings is
appropriately a separate, later task once the breakdown is known and
can be reviewed on its own.

Verification: there's nothing to "run" here beyond the `gh` queries
themselves — the verification is that your reported breakdown is
reproducible: show your actual per-run numbers (not just an average)
across however many runs you sampled, so the maintainer can see the
spread, not just a point estimate from 3 runs as this review did.

Work cost-consciously: this is read-only data-gathering (gh api/gh run
view calls) plus straightforward arithmetic and a short write-up —
suited to a low-cost tier throughout; there is no code change and no
ambiguous judgement call here beyond correctly reading the API's own
output.

Deliverable: a short written report (not a PR) with the per-job/per-step
duration breakdown across your sample, which step(s) dominate, and (if
you have one) a brief, non-binding suggestion for where future
optimization effort would be best spent. No GitHub issue reference is
needed since this recommendation has none beyond its own finding
(F-CI-08).
```

## Prompt for R-30 — Add an operator runbook entry for a stopped-publishing node; document `AGENT_OPS_MEMORY_CGROUP_ACCEPTED` in the operating guides

**Bundles:** R-30 only · **Run after:** no prerequisites

```text
You are working in the Pullwright/agent-ops repository: a large, almost
entirely Bash, unattended CI/CD automation pipeline whose operator-facing
documentation lives under docs/guides/operating/. Two separate, unrelated
documentation gaps, bundled here only because both are small operating-guide
additions addressed by the same recommendation:

1. docs/guides/operating/diagnose-by-symptom.md has seven symptom
   sections as of this review, none of which covers a stale heartbeat or
   a held `mirror.lock` — confirm with `grep -n 'state-sync\|mirror'
   docs/guides/operating/*.md`, expecting no hits. Yet
   lib/pager-invariants.sh's `pager_eval_node_stale` evaluator exists
   specifically to detect this condition (a node whose heartbeat has
   gone stale, most often because `scripts/state-sync.sh`'s
   `mirror_lock` is held by a hung process — see R-03's prompt for the
   underlying mechanism). This gap has been unchanged across five-plus
   prior review rounds (first flagged 2026-08-23).
2. `AGENT_OPS_MEMORY_CGROUP_ACCEPTED` (an operator-set environment
   variable accepting an unbounded memory cgroup on a node) is currently
   documented only in deploy/docker/README.md (the node runbook),
   lib/memory.sh (around lines 525-569), and scripts/doctor.sh (around
   lines 1308-1348, where doctor's own warnings name it, which helps
   partially) — but nowhere in docs/guides/operating/*.md or
   docs/reference/configuration.md, the documents a new operator would
   normally start from. agent-ops#3278 tracks the memory-cgroup half,
   filed new this review round; the node-has-stopped-publishing half has
   no separate issue — fold it into the same PR this recommendation
   covers.

Your task:
1. Add a new symptom entry to
   docs/guides/operating/diagnose-by-symptom.md for "node has stopped
   publishing" / a stale heartbeat: read lib/pager-invariants.sh's
   `pager_eval_node_stale` and scripts/state-sync.sh's locking code
   (mirror_lock, around line 1088, and the holder-marker mechanism in
   lib/mirror-lock.sh) to accurately describe how an operator would see
   this (what the pager/dashboard shows), how to find out who holds
   `mirror.lock` on the affected node, and when it is actually safe to
   clear a stale lock by hand versus when doing so risks data loss
   (e.g. if the holding process might still be legitimately running,
   just slowly). Match the style and depth of the guide's existing
   seven symptom entries.
2. Add a short paragraph to docs/guides/operating/configure.md (or
   diagnose-by-symptom.md, whichever better fits that document's
   existing structure — check both first) explaining what
   `AGENT_OPS_MEMORY_CGROUP_ACCEPTED` is, when an operator would need to
   set it, and linking to deploy/docker/README.md's fuller treatment
   rather than duplicating it.

Constraints: no code change is required for this recommendation — both
additions are documentation only. Do not restate the full technical
detail already in deploy/docker/README.md or lib/mirror-lock.sh's own
comments; link to them for the deep detail and keep the operating-guide
entries focused on what an operator facing the symptom actually needs to
do next.

Verification: run `./scripts/check-docs.sh` and confirm the edited
files still pass the documentation-size budget and any TOC-generation
check (if either file has a `<!-- toc:start -->` region, do not
hand-edit it — add your new heading and then run
`./scripts/render-toc.sh` to regenerate it, per AGENTS.md's Generated
regions section). Read both new additions once more as if you were an
on-call operator who just got paged, and confirm each gives a concrete
next action, not just a description of the symptom.

Work cost-consciously: this whole task is well-specified documentation
work grounded in code you can read directly — suited to a low- or
mid-cost tier throughout, with a slightly closer read of the
locking/safety judgement in item 1 (when is it actually safe to clear a
stale lock) warranting a touch more care than purely mechanical writing.

Deliverable: a PR from a fresh dedicated clone of origin/main,
Conventional Commit title (e.g. `docs(operating): add a stopped-
publishing-node symptom entry and document AGENT_OPS_MEMORY_CGROUP_ACCEPTED`),
and a `## Changelog` section reading `None.` (a `docs`-type PR).
Reference agent-ops#3278 with a closing keyword.
```

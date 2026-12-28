#!/usr/bin/env bash
#
# test/merge-conflicts.test.sh — regression test for the candidate rule of
# scripts/gather-merge-conflicts.sh (requirement 3g) and the back-pressure
# narrowing it shares with review-feedback and abandoned-drafts (requirement 2.2a).
#
# The rule decides which of *our own* ready PRs are conflicted and safe to rebase,
# and it has two dangerous directions:
#   - too eager, and it force-pushes a rebase onto a PR that does not really
#     conflict (mergeability is computed asynchronously, so a PR whose base just
#     moved reads `UNKNOWN` for a beat), or onto a human's branch;
#   - too shy, and a genuinely conflicted PR a human is waiting to merge sits
#     forever occupying a back-pressure slot while every cycle looks healthy.
# The `CONFLICTING`-not-`UNKNOWN` gate and the non-draft/ours-by-branch filters are
# what hold the line; they are asserted here as jq over the same shapes the GitHub
# API returns. Keep this in step with the filters in the script.
#
# The `bot` half of the rule (requirement 3s, issue #250 — Dependabot's own
# conflicted PRs, `rebase_requested` and `superseded_by`) is exercised for real,
# through MERGE_CONFLICTS_GH, further down: unlike the ours-by-label filter
# above, its logic (lib/dependabot-bump.sh, comment-marker scanning) is enough
# to be worth invoking the actual script against a stub rather than
# re-replicating it in jq a second time.
#
# Further down still: agent-cycle.sh's own `gather_merge_conflicts` wrapper,
# lifted straight out of the script (as test/stage-salvage.test.sh already
# does for its own functions), pinning that its nudge-failure fallback drops a
# never-nudged bot candidate exactly as scripts/nudge-dependabot-rebase.sh
# itself would — the third leg of requirement 3s's defence in depth, alongside
# the write-side drop and prompts/coordinator.md's explicit fourth case.
#
# Run directly:
#
#   ./test/merge-conflicts.test.sh
#
# Exit status is 0 iff every assertion passed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# shellcheck source=lib/handoff.sh
. "$SCRIPT_DIR/lib/handoff.sh"

failures=0

# Every real invocation of the script below that reaches `emit()` now tries a
# dry-run merge (issue #1805), which means a real `git clone` unless pointed
# elsewhere. Pinned here, for the whole file, to a local path that does not
# exist: the clone fails fast, locally, with no network involved — the same
# "a test that reaches the network passes only when the runner happens to be
# online" bug lib/repo-clone.sh's own header names test/review-claim.test.sh
# hitting in CI. The dedicated `conflicted_paths` block further down
# overrides this with a real local fixture repository for the one assertion
# that needs an actual dry-run answer.
export MERGE_CONFLICTS_CLONE_URL="$SCRIPT_DIR/no-such-fixture-repo.git"

assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    printf 'ok   - %s\n' "$desc"
  else
    printf 'FAIL - %s\n     expected: %s\n     actual:   %s\n' "$desc" "$expected" "$actual"
    failures=$(( failures + 1 ))
  fi
}

# --- The candidate filter: which ready PRs are ours to rebase? ---

# The shape `gh pr list --json number,title,headRefName,headRefOid,baseRefName,isDraft,mergeable,updatedAt,url,body`
# returns (the `--label` filter is applied by gh, so every row here already
# carries pr_label). One of each kind we must accept or reject. A PR is a
# candidate when it is open, *not* a draft, `mergeable` is exactly `CONFLICTING`,
# and its head is on a branch we own.
prs='[
  {"number": 90, "isDraft": false, "mergeable": "CONFLICTING", "headRefName": "agent/td1-fix"},
  {"number": 91, "isDraft": true,  "mergeable": "CONFLICTING", "headRefName": "agent/td2-fix"},
  {"number": 92, "isDraft": false, "mergeable": "MERGEABLE",   "headRefName": "agent/td3-fix"},
  {"number": 93, "isDraft": false, "mergeable": "UNKNOWN",     "headRefName": "agent/td4-fix"},
  {"number": 94, "isDraft": false, "mergeable": "CONFLICTING", "headRefName": "feature/a-humans-branch"},
  {"number": 95, "isDraft": false, "mergeable": "CONFLICTING", "headRefName": "td/TD26072001"}
]'

candidate_filter() {
  jq -c '[.[] | select(.isDraft | not)
              | select(.mergeable == "CONFLICTING")
              | select(.headRefName | startswith("agent/"))
              | .number]' <<<"$prs"
}

assert_eq "only open, non-draft, CONFLICTING, ours-by-branch PRs are candidates" \
  "[90]" "$(candidate_filter)"

# Each exclusion, named, so a future edit that drops one fails loudly:
# - #91 draft: a draft is the Implementer's own claim marker; a draft's conflict
#   is abandoned-drafts' to resolve once the draft goes stale, never here.
# - #92 mergeable: no conflict — nothing to do. Rebasing it would be churn.
# - #93 UNKNOWN: mergeability is computed asynchronously, so a PR whose base just
#   moved reads UNKNOWN for a beat. Treating that as a conflict would send the
#   Implementer to rebase a PR that may not conflict. This is the assertion that
#   keeps the feature from acting on a guess.
# - #94 human branch: only branches under agent/ are ours; the Landing Gate
#   reserves the rest — force-pushing a rebase onto a human's PR would breach it.
# - #95 the retired tech-debt td/ claim namespace (#882): tech-debt now claims
#   agent/<ref> like every other source, so a td/ branch is nobody's claim
#   this script recognises.
assert_eq "a draft PR is never a merge-conflicts candidate" \
  "0" "$(jq '[.[] | select(.number == 91) | select(.isDraft | not)] | length' <<<"$prs")"
assert_eq "a mergeable PR is never a merge-conflicts candidate" \
  "0" "$(jq '[.[] | select(.number == 92) | select(.mergeable == "CONFLICTING")] | length' <<<"$prs")"
assert_eq "an UNKNOWN-mergeability PR is not a candidate — never rebase on a guess" \
  "0" "$(jq '[.[] | select(.number == 93) | select(.mergeable == "CONFLICTING")] | length' <<<"$prs")"
assert_eq "a human's own branch is never ours to rebase" \
  "0" "$(jq '[.[] | select(.number == 94) | select(.headRefName | startswith("agent/"))] | length' <<<"$prs")"
assert_eq "a retired td/ claim branch no longer counts as ours" \
  "0" "$(jq '[.[] | select(.number == 95) | select(.headRefName | startswith("agent/"))] | length' <<<"$prs")"

# --- The ref: scoped to the head SHA ---
#
# `pr-<n>-conflict-<head-sha[:12]>`, not `pr-<n>-conflict`. An item recorded
# blocked (requirement 34) stays blocked until something clears it, so a bare
# `pr-90-conflict` that an Implementer once failed to resolve would still be
# blocked after fresh commits landed — and the new, possibly-resolvable state
# would never be looked at again. Scoping to the head means each distinct
# conflicted state is its own item that no older block covers, while a resolution
# (which moves the head) retires the ref and a conflict re-detected at the same
# head keeps it. Same reasoning as abandoned-drafts' per-head refs.
ref_of() { jq -r '"pr-\(.number)-conflict-\(.head_sha[0:12])"' <<<"$1"; }
assert_eq "the ref pins to the PR number and the head SHA's first 12 chars" \
  "pr-90-conflict-1a2b3c4d5e6f" \
  "$(ref_of '{"number": 90, "head_sha": "1a2b3c4d5e6f7a8b9c0d"}')"
assert_eq "a new head after a resolution yields a different ref, so an old block cannot cover it" \
  "pr-90-conflict-ffffffffffff" \
  "$(ref_of '{"number": 90, "head_sha": "ffffffffffffaaaa1111"}')"

# --- Back-pressure narrowing (requirement 2.2a) ---
#
# When back-pressure trips, the cycle narrows to the four *finishing* sources
# rather than standing down, so a gate full of stalled work can still be cleared.
# Tested here rather than live because reaching the branch needs
# max_open_agent_prs exceeded *and* a finishing candidate waiting at the same
# moment — the exact state nobody wants to be discovering the behaviour of. The
# filter itself is lib/handoff.sh's handoff_narrow_repos_to_finishing_sources,
# sourced above — kept in one definition (issue #431) rather than hand-copied
# here; this fixture's own `sources` lists only carry three of the four, so
# `dequeued` is exercised in its own test instead.
ordered='[
  {"slug": "o/one", "sources": ["security", "review-feedback", "merge-conflicts", "abandoned-drafts", "tech-debt"], "review_feedback": [], "merge_conflicts": [{"ref": "pr-90-conflict-1a2b3c4d5e6f"}], "abandoned_drafts": []},
  {"slug": "o/two", "sources": ["security", "review-feedback", "merge-conflicts", "abandoned-drafts", "issues"], "review_feedback": [], "merge_conflicts": [], "abandoned_drafts": []}
]'
restrict() { handoff_narrow_repos_to_finishing_sources "$ordered"; }

assert_eq "restriction leaves only the finishing sources present in this fixture selectable" \
  '["review-feedback","merge-conflicts","abandoned-drafts"] ["review-feedback","merge-conflicts","abandoned-drafts"]' \
  "$(restrict | jq -r '[.[] | (.sources | tojson)] | join(" ")')"
assert_eq "security and fresh sources are narrowed away — a full gate means finish, don't start" \
  "0" "$(restrict | jq '[.[].sources[] | select(. == "security" or . == "tech-debt" or . == "issues")] | length')"

# The count that decides stand-down vs restrict: all four finishing sources,
# across all repos. This fixture's own repos carry no `dequeued` entries, so
# `.dequeued[]?` contributes nothing here — it is exercised in its own test —
# but the expression itself matches agent-cycle.sh's `finishing_waiting` count.
assert_eq "finishing candidates count review-feedback, merge-conflicts, dequeued AND abandoned-drafts across all repos" \
  "1" "$(jq '[.[].review_feedback[]?, .[].merge_conflicts[]?, .[].dequeued[]?, .[].abandoned_drafts[]?] | length' <<<"$ordered")"
assert_eq "with nothing waiting to finish, the count is 0 and the cycle stands down as before" \
  "0" "$(jq '[.[] | .review_feedback = [] | .merge_conflicts = [] | .dequeued = [] | .abandoned_drafts = []] | [.[].review_feedback[]?, .[].merge_conflicts[]?, .[].dequeued[]?, .[].abandoned_drafts[]?] | length' <<<"$ordered")"

# --- Dependabot candidates: exercised through the real script via a stub gh ---
#
# requirement 3s (issue #250): a Dependabot-authored, open, non-draft,
# CONFLICTING PR is a candidate regardless of label or branch prefix — it is
# never ours by either signal — and carries `bot: true` plus two fields the
# `ours` candidates above never carry: `rebase_requested` (a marker comment
# already on the PR, scoped to this exact head) and `superseded_by` (a newer
# open Dependabot PR bumping the same dependency).
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

cat > "$tmp_dir/gh" <<'STUB'
#!/usr/bin/env bash
d="$(dirname "$0")"
printf '%s\n' "$*" >> "$d/calls.log"
if [[ "$1 $2" == "pr list" ]]; then
  for a in "$@"; do
    if [[ "$a" == "--label" ]]; then cat "$d/ours.json"; exit 0; fi
    if [[ "$a" == "--author" ]]; then cat "$d/dependabot.json"; exit 0; fi
  done
fi
# The non-Dependabot half of the `superseded` shape (issue #2939): every
# extra read `agent_pr_tracking_issue`/`agent_pr_closing_merged_pr`/
# `agent_pr_has_human_activity`/`agent_pr_files_subset` make for a non-bot
# "ours" candidate whose branch is shaped `agent/<n>`. None of these fire for
# a fixture whose branch is not shaped that way (every earlier fixture in
# this file), so adding them here changes nothing for those.
if [[ "$1 $2" == "api graphql" ]]; then
  query=""
  jqfilter="" prev=""
  for a in "$@"; do
    [[ "$a" == query=* ]] && query="${a#query=}"
    [[ "$prev" == "--jq" ]] && jqfilter="$a"
    prev="$a"
  done
  if [[ "$query" == *closedByPullRequestsReferences* ]]; then
    [[ -f "$d/closing-pr-response.json" ]] || exit 1
    jq -c "$jqfilter" "$d/closing-pr-response.json" 2>/dev/null
    exit 0
  fi
  if [[ "$query" == *"reviews(last:100)"* ]]; then
    [[ -f "$d/reviews-response.json" ]] || exit 1
    jq -c "$jqfilter" "$d/reviews-response.json" 2>/dev/null
    exit 0
  fi
  exit 1
fi
if [[ "$2" == */issues/*/comments ]]; then
  n="${2%/comments}"; n="${n##*/issues/}"
  f="$d/comments-$n.json"
  [[ -f "$f" ]] || exit 1
  cat "$f"
  exit 0
fi
if [[ "$2" == */issues/* && "$2" != */issues/*/* ]]; then
  n="${2##*/issues/}"
  f="$d/issue-$n-state"
  [[ -f "$f" ]] || exit 1
  cat "$f"
  exit 0
fi
if [[ "$2" == */pulls/*/files ]]; then
  n="${2%/files}"; n="${n##*/pulls/}"
  f="$d/agent-files-$n"
  [[ -f "$f" ]] || exit 1
  cat "$f"
  exit 0
fi
exit 1
STUB
chmod +x "$tmp_dir/gh"

printf '[]\n' > "$tmp_dir/ours.json"

# One conflicted bot PR, never nudged yet, and a newer open bump of the same
# dependency (no comments at all — the `--label` call above never fetches
# `comments`, so `ours` candidates are unaffected either way).
cat > "$tmp_dir/dependabot.json" <<'JSON'
[
  {"number": 129, "title": "chore(deps-dev): Bump eslint from 9.39.5 to 10.8.0",
   "headRefName": "dependabot/npm_and_yarn/eslint-10.8.0", "baseRefName": "main",
   "headRefOid": "c96c8ef9d31a8928b39d963f1de3b92dbea256c4",
   "isDraft": false, "mergeable": "CONFLICTING", "updatedAt": "2026-08-03T00:48:14Z",
   "url": "https://github.com/o/r/pull/129", "body": "Bumps eslint from 9.39.5 to 10.8.0.",
   "comments": []},
  {"number": 135, "title": "chore(deps-dev): Bump eslint from 9.39.5 to 10.9.0",
   "headRefName": "dependabot/npm_and_yarn/eslint-10.9.0", "baseRefName": "main",
   "headRefOid": "deadbeefcafebabe0000000000000000000000",
   "isDraft": false, "mergeable": "MERGEABLE", "updatedAt": "2026-08-05T00:00:00Z",
   "url": "https://github.com/o/r/pull/135", "body": "Bumps eslint from 9.39.5 to 10.9.0.",
   "comments": []},
  {"number": 170, "title": "chore(ci): bump codeql-action",
   "headRefName": "dependabot/github_actions/github/codeql-action-4.37.3", "baseRefName": "main",
   "headRefOid": "1111111111111111111111111111111111111",
   "isDraft": false, "mergeable": "UNKNOWN", "updatedAt": "2026-08-01T00:00:00Z",
   "url": "https://github.com/o/r/pull/170", "body": "", "comments": []}
]
JSON

out="$(MERGE_CONFLICTS_GH="$tmp_dir/gh" "$SCRIPT_DIR/scripts/gather-merge-conflicts.sh" o/r autonomous-agent agent/ 2>/dev/null)"
assert_eq "only the CONFLICTING bot PR is a candidate (#135 MERGEABLE, #170 UNKNOWN are not)" \
  "1" "$(jq 'length' <<<"$out")"
assert_eq "  ... marked as a bot candidate" "true" "$(jq -r '.[0].bot' <<<"$out")"
assert_eq "  ... never yet asked to rebase (no marker comment)" \
  "false" "$(jq -r '.[0].rebase_requested' <<<"$out")"
assert_eq "  ... superseded by #135, the newer open bump of the same dependency" \
  "135" "$(jq -r '.[0].superseded_by' <<<"$out")"
assert_eq "  ... and mints the distinct superseded ref shape, not -conflict- (TD-PPagop-26081304)" \
  "pr-129-superseded-c96c8ef9d31a" "$(jq -r '.[0].ref' <<<"$out")"
assert_contains_json() {
  local desc="$1" needle="$2" haystack="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    printf 'ok   - %s\n' "$desc"
  else
    printf 'FAIL - %s\n     expected to contain: %s\n     actual:             %s\n' \
      "$desc" "$needle" "$haystack"
    failures=$(( failures + 1 ))
  fi
}
assert_contains_json "  ... the pre-formatted evidence cites this PR's own number, not #135's, as 'PR #N'" \
  "PR #129" "$(jq -r '.[0].superseded_evidence' <<<"$out")"
assert_eq "  ... and never writes '#135' with a PR/pull-request prefix (would fail void-guard corroboration)" \
  "0" "$(jq -r '.[0].superseded_evidence' <<<"$out" | grep -ciE '(pr|pull request)[[:space:]]*#135' || true)"
assert_eq "  ... and never writes #135's URL either (issue #300: the guard now resolves URL citations live too)" \
  "0" "$(jq -r '.[0].superseded_evidence' <<<"$out" | grep -c 'https://github.com/o/r/pull/135' || true)"
assert_contains_json "  ... naming #135 by its branch name instead, which the guard's extractors do not match" \
  "dependabot/npm_and_yarn/eslint-10.9.0" "$(jq -r '.[0].superseded_evidence' <<<"$out")"

# --- A branch_prefix carrying a double quote (issue #1006) ---
#
# Before the fix, the prefix was spliced straight into the jq program text, so
# a `"` in it broke the program's syntax and the `2>/dev/null || echo '[]'`
# guard turned that into a silent [] — indistinguishable from "nothing
# conflicted". Passed as --arg data instead, the same value is just a string
# to match against, not program text.
cat > "$tmp_dir/ours.json" <<'JSON'
[
  {"number": 210, "title": "fix: conflicting change under a quoted prefix", "headRefName": "agent/\"td-quoted",
   "baseRefName": "main", "headRefOid": "1111111111111111111111111111111111ffff",
   "isDraft": false, "mergeable": "CONFLICTING", "updatedAt": "2026-08-14T00:00:00Z",
   "url": "https://github.com/o/r/pull/210", "body": "conflict test"}
]
JSON
printf '[]\n' > "$tmp_dir/dependabot.json"

out="$(MERGE_CONFLICTS_GH="$tmp_dir/gh" "$SCRIPT_DIR/scripts/gather-merge-conflicts.sh" o/r autonomous-agent 'agent/"' 2>/dev/null)"
assert_eq "a double quote in branch_prefix does not break the jq program into a silent []" \
  "1" "$(jq 'length' <<<"$out")"
assert_eq "  ... and still finds the matching PR rather than swallowing it" \
  "210" "$(jq -r '.[0].number' <<<"$out")"

# Restore the fixtures the next section (the cap/truncation test) still relies
# on — this block borrowed ours.json/dependabot.json for its own candidate.
printf '[]\n' > "$tmp_dir/ours.json"
cat > "$tmp_dir/dependabot.json" <<'JSON'
[
  {"number": 129, "title": "chore(deps-dev): Bump eslint from 9.39.5 to 10.8.0",
   "headRefName": "dependabot/npm_and_yarn/eslint-10.8.0", "baseRefName": "main",
   "headRefOid": "c96c8ef9d31a8928b39d963f1de3b92dbea256c4",
   "isDraft": false, "mergeable": "CONFLICTING", "updatedAt": "2026-08-03T00:48:14Z",
   "url": "https://github.com/o/r/pull/129", "body": "Bumps eslint from 9.39.5 to 10.8.0.",
   "comments": []},
  {"number": 135, "title": "chore(deps-dev): Bump eslint from 9.39.5 to 10.9.0",
   "headRefName": "dependabot/npm_and_yarn/eslint-10.9.0", "baseRefName": "main",
   "headRefOid": "deadbeefcafebabe0000000000000000000000",
   "isDraft": false, "mergeable": "MERGEABLE", "updatedAt": "2026-08-05T00:00:00Z",
   "url": "https://github.com/o/r/pull/135", "body": "Bumps eslint from 9.39.5 to 10.9.0.",
   "comments": []},
  {"number": 170, "title": "chore(ci): bump codeql-action",
   "headRefName": "dependabot/github_actions/github/codeql-action-4.37.3", "baseRefName": "main",
   "headRefOid": "1111111111111111111111111111111111111",
   "isDraft": false, "mergeable": "UNKNOWN", "updatedAt": "2026-08-01T00:00:00Z",
   "url": "https://github.com/o/r/pull/170", "body": "", "comments": []}
]
JSON

# --- The listings state their cap and notice truncation (PR #352) ---
#
# Both `gh pr list` calls must ask for GITHUB_PR_LIST_LIMIT slots rather than
# inheriting `gh`'s undeclared default of 30: lib/void-guard.sh's supersession
# corroboration re-reads the same set at the same stated cap, and the two
# reads must not page differently. The stub records its argv for this. With
# the cap forced down to the fixture's own size, the Dependabot listing reads
# as truncated — said on stderr, while the run still completes and the
# supersession (whose newer bump is inside the cap, so genuinely seen) is
# still minted: truncation is cost, not damage.
: > "$tmp_dir/calls.log"
err_file="$tmp_dir/stderr.txt"
out="$(MERGE_CONFLICTS_GH="$tmp_dir/gh" GITHUB_PR_LIST_LIMIT=3 \
  "$SCRIPT_DIR/scripts/gather-merge-conflicts.sh" o/r autonomous-agent agent/ 2>"$err_file")"
assert_eq "both listings state the cap instead of inheriting gh's default of 30" \
  "2" "$(grep -c -- '--limit 3 ' "$tmp_dir/calls.log" || true)"
assert_contains_json "a Dependabot listing at the cap is said out loud, not trusted silently" \
  "came back at its 3-item cap" "$(cat "$err_file")"
assert_eq "  ... while the candidate, whose newer bump was genuinely seen, is still minted superseded" \
  "pr-129-superseded-c96c8ef9d31a" "$(jq -r '.[0].ref' <<<"$out")"

# --- A marker comment scoped to the current head makes it rebase_requested ---
cat > "$tmp_dir/dependabot.json" <<'JSON'
[
  {"number": 129, "title": "chore(deps-dev): Bump eslint from 9.39.5 to 10.8.0",
   "headRefName": "dependabot/npm_and_yarn/eslint-10.8.0", "baseRefName": "main",
   "headRefOid": "c96c8ef9d31a8928b39d963f1de3b92dbea256c4",
   "isDraft": false, "mergeable": "CONFLICTING", "updatedAt": "2026-08-03T00:48:14Z",
   "url": "https://github.com/o/r/pull/129", "body": "Bumps eslint from 9.39.5 to 10.8.0.",
   "comments": [{"body": "@dependabot rebase\n\n<!-- agent-ops:dependabot-rebase-requested head=c96c8ef9d31a -->"}]}
]
JSON
out="$(MERGE_CONFLICTS_GH="$tmp_dir/gh" "$SCRIPT_DIR/scripts/gather-merge-conflicts.sh" o/r autonomous-agent agent/ 2>/dev/null)"
assert_eq "a marker comment scoped to the current head sets rebase_requested" \
  "true" "$(jq -r '.[0].rebase_requested' <<<"$out")"
assert_eq "  ... and with no competing bump this time, it is not superseded" \
  "null" "$(jq -r '.[0].superseded_by' <<<"$out")"
assert_eq "  ... and mints the ordinary -conflict- ref shape, not -superseded-" \
  "pr-129-conflict-c96c8ef9d31a" "$(jq -r '.[0].ref' <<<"$out")"

# --- A marker scoped to a DIFFERENT (stale) head does not count ---
cat > "$tmp_dir/dependabot.json" <<'JSON'
[
  {"number": 129, "title": "chore(deps-dev): Bump eslint from 9.39.5 to 10.8.0",
   "headRefName": "dependabot/npm_and_yarn/eslint-10.8.0", "baseRefName": "main",
   "headRefOid": "c96c8ef9d31a8928b39d963f1de3b92dbea256c4",
   "isDraft": false, "mergeable": "CONFLICTING", "updatedAt": "2026-08-03T00:48:14Z",
   "url": "https://github.com/o/r/pull/129", "body": "Bumps eslint from 9.39.5 to 10.8.0.",
   "comments": [{"body": "@dependabot rebase\n\n<!-- agent-ops:dependabot-rebase-requested head=000000000000 -->"}]}
]
JSON
out="$(MERGE_CONFLICTS_GH="$tmp_dir/gh" "$SCRIPT_DIR/scripts/gather-merge-conflicts.sh" o/r autonomous-agent agent/ 2>/dev/null)"
assert_eq "a marker scoped to a stale head does not satisfy rebase_requested for the current one" \
  "false" "$(jq -r '.[0].rebase_requested' <<<"$out")"

# --- conflicted_paths: a dry-run merge against a real local fixture
#     repository (issue #1805) ---
#
# The dry run (`mc_conflicted_paths` in the script) is exercised for real
# here, against an actual local git repository — no stub, no network —
# proving the whole path end to end: the blobless bare clone, the
# per-candidate fetch of base and head, and `git merge-tree --write-tree
# --name-only`'s own output parsed into a JSON array. `MERGE_CONFLICTS_CLONE_URL`
# names a local path, keeping this hermetic exactly as every other fixture
# in this file already is (the file-wide default set above points at a path
# that does not exist, so every *other* candidate's dry run degrades to
# `null` without ever touching the network).
fixture_src="$tmp_dir/fixture-src"
git init -q -b main "$fixture_src"
git -C "$fixture_src" config user.email test@example.com
git -C "$fixture_src" config user.name test
printf 'base\n' > "$fixture_src/CHANGELOG.md"
git -C "$fixture_src" add CHANGELOG.md
git -C "$fixture_src" commit -q -m base
git -C "$fixture_src" checkout -q -b agent/conflicting-feature
printf 'base\nfeature change\n' > "$fixture_src/CHANGELOG.md"
git -C "$fixture_src" commit -q -am feature
git -C "$fixture_src" checkout -q main
printf 'base\nmain change\n' > "$fixture_src/CHANGELOG.md"
git -C "$fixture_src" commit -q -am main-change
git clone -q --bare "$fixture_src" "$tmp_dir/fixture-src.git"

cat > "$tmp_dir/ours.json" <<'JSON'
[
  {"number": 200, "title": "fix: conflicting change", "headRefName": "agent/conflicting-feature",
   "baseRefName": "main", "headRefOid": "000000000000000000000000000000000000ff",
   "isDraft": false, "mergeable": "CONFLICTING", "updatedAt": "2026-08-14T00:00:00Z",
   "url": "https://github.com/o/r/pull/200", "body": "conflict test"}
]
JSON
printf '[]\n' > "$tmp_dir/dependabot.json"

out="$(MERGE_CONFLICTS_GH="$tmp_dir/gh" MERGE_CONFLICTS_CLONE_URL="$tmp_dir/fixture-src.git" \
  "$SCRIPT_DIR/scripts/gather-merge-conflicts.sh" o/r autonomous-agent agent/ 2>/dev/null)"
assert_eq "a real dry-run merge against a fixture repository finds the conflicting file" \
  '["CHANGELOG.md"]' "$(jq -c '.[0].conflicted_paths' <<<"$out")"

out_no_clone="$(MERGE_CONFLICTS_GH="$tmp_dir/gh" MERGE_CONFLICTS_CLONE_URL="$SCRIPT_DIR/no-such-fixture-repo.git" \
  "$SCRIPT_DIR/scripts/gather-merge-conflicts.sh" o/r autonomous-agent agent/ 2>/dev/null)"
assert_eq "conflicted_paths is null, never [], when the dry run cannot be computed" \
  "null" "$(jq -c '.[0].conflicted_paths' <<<"$out_no_clone")"

# --- clone-once reuse and cleanup across multiple candidates in one run
#     (review on PR #1819, issue #1805) ---
#
# mc_conflicted_paths used to be called only from inside a `$(…)` command
# substitution, which bash always runs in its own subshell — so
# mc_ensure_bare_clone's assignments to mc_bare_dir/mc_bare_ready/
# mc_clone_attempted never reached the parent shell. Every candidate reran
# the clone from scratch, and the EXIT trap's mc_bare_dir stayed empty
# forever, leaking each clone's temp directory. A single-candidate run (the
# block above) cannot catch either defect — one candidate reclones "for the
# first time" whether or not reuse works, and the temp directory would look
# cleaned up by coincidence if the trap simply never removed anything wrong
# in a directory nobody checked. This block adds a second candidate and
# actually inspects the clone count and the temp directory afterwards.
git -C "$fixture_src" checkout -q -b agent/conflicting-feature-2 main~1
printf 'base\nfeature change 2\n' > "$fixture_src/CHANGELOG.md"
git -C "$fixture_src" commit -q -am feature-2
git -C "$fixture_src" checkout -q main
rm -rf "$tmp_dir/fixture-src.git"
git clone -q --bare "$fixture_src" "$tmp_dir/fixture-src.git"

cat > "$tmp_dir/ours.json" <<'JSON'
[
  {"number": 200, "title": "fix: conflicting change", "headRefName": "agent/conflicting-feature",
   "baseRefName": "main", "headRefOid": "000000000000000000000000000000000000ff",
   "isDraft": false, "mergeable": "CONFLICTING", "updatedAt": "2026-08-14T00:00:00Z",
   "url": "https://github.com/o/r/pull/200", "body": "conflict test"},
  {"number": 201, "title": "fix: another conflicting change", "headRefName": "agent/conflicting-feature-2",
   "baseRefName": "main", "headRefOid": "0000000000000000000000000000000000fefe",
   "isDraft": false, "mergeable": "CONFLICTING", "updatedAt": "2026-08-15T00:00:00Z",
   "url": "https://github.com/o/r/pull/201", "body": "conflict test 2"}
]
JSON

cat > "$tmp_dir/git-logger" <<'STUB'
#!/usr/bin/env bash
d="$(dirname "$0")"
printf '%s\n' "$*" >> "$d/git-calls.log"
exec git "$@"
STUB
chmod +x "$tmp_dir/git-logger"

out_two="$(MERGE_CONFLICTS_GH="$tmp_dir/gh" MERGE_CONFLICTS_GIT="$tmp_dir/git-logger" \
  MERGE_CONFLICTS_CLONE_URL="$tmp_dir/fixture-src.git" \
  "$SCRIPT_DIR/scripts/gather-merge-conflicts.sh" o/r autonomous-agent agent/ 2>/dev/null)"

assert_eq "two candidates in one run still both get a computed conflicted_paths" \
  "2" "$(jq 'length' <<<"$out_two")"
assert_eq "  ... the first" '["CHANGELOG.md"]' "$(jq -c '.[0].conflicted_paths' <<<"$out_two")"
assert_eq "  ... and the second" '["CHANGELOG.md"]' "$(jq -c '.[1].conflicted_paths' <<<"$out_two")"
assert_eq "exactly one bare clone is made across two candidates in the same run, not one per candidate" \
  "1" "$(grep -c '^clone ' "$tmp_dir/git-calls.log")"

leaked="no"
while IFS= read -r clone_dir; do
  [[ -n "$clone_dir" && -d "$clone_dir" ]] && leaked="yes"
done < <(grep '^clone ' "$tmp_dir/git-calls.log" | awk '{print $NF}')
assert_eq "every bare clone's temp directory is removed when the script exits, not leaked" \
  "no" "$leaked"

# --- The non-Dependabot half of the `superseded` shape (issue #2939): a
#     conflicting agent PR of ours whose tracking issue was closed by a
#     different, already-merged PR that already touches every file it still
#     conflicts on, with nobody reviewing it. A fixture that reproduces
#     poetic-fiddle #546 (branch agent/541, lost the race) and #545 (merged,
#     closing #541). ---
cat > "$tmp_dir/ours.json" <<'JSON'
[
  {"number": 546, "title": "fix: advisory bump", "headRefName": "agent/541",
   "baseRefName": "main", "headRefOid": "02afa30b9041000000000000000000000000000",
   "isDraft": false, "mergeable": "CONFLICTING", "updatedAt": "2026-10-27T02:28:05Z",
   "url": "https://github.com/o/r/pull/546", "body": "advisory fix"}
]
JSON
printf '[]\n' > "$tmp_dir/dependabot.json"
printf 'closed' > "$tmp_dir/issue-541-state"
jq -nc '{data: {repository: {issue: {closedByPullRequestsReferences:
  {nodes: [{number: 545, merged: true, headRefName: "agent/544"}]}}}}}' \
  > "$tmp_dir/closing-pr-response.json"
jq -nc '{data: {repository: {pullRequest: {author: {login: ""},
  reviews: {nodes: []}, reviewRequests: {nodes: []}}}}}' \
  > "$tmp_dir/reviews-response.json"
printf '[[]]' > "$tmp_dir/comments-546.json"
printf 'package.json\npackage-lock.json\n' > "$tmp_dir/agent-files-546"
printf 'package.json\npackage-lock.json\nCHANGELOG.md\n' > "$tmp_dir/agent-files-545"

out_superseded="$(MERGE_CONFLICTS_GH="$tmp_dir/gh" \
  "$SCRIPT_DIR/scripts/gather-merge-conflicts.sh" o/r autonomous-agent agent/ 2>/dev/null)"
assert_eq "a conflicting agent PR superseded by a merged sibling mints the superseded ref, not conflict" \
  "pr-546-superseded-02afa30b9041" "$(jq -r '.[0].ref' <<<"$out_superseded")"
assert_eq "  ... and carries superseded_by naming the winning PR" \
  "545" "$(jq -r '.[0].superseded_by' <<<"$out_superseded")"
assert_contains_json "  ... with pre-formatted evidence citing this PR's own number" \
  "PR #546" "$(jq -r '.[0].superseded_evidence' <<<"$out_superseded")"
assert_eq "  ... and never writing '#545' with a PR/pull-request prefix (would fail void-guard corroboration)" \
  "0" "$(jq -r '.[0].superseded_evidence' <<<"$out_superseded" | grep -ciE '(pr|pull request)[[:space:]]*#545' || true)"
assert_contains_json "  ... naming the winner by its branch instead" \
  "agent/544" "$(jq -r '.[0].superseded_evidence' <<<"$out_superseded")"
assert_eq "  ... carries bot: false" "false" "$(jq -r '.[0].bot' <<<"$out_superseded")"

# A human review on the pull request — #546 was in fact APPROVED — keeps it
# the ordinary conflict shape: a human's own attention is never overridden.
jq -nc '{data: {repository: {pullRequest: {author: {login: ""},
  reviews: {nodes: [{author: {login: "a-human", __typename: "User"},
                      state: "APPROVED", submittedAt: "2026-10-27T02:28:05Z"}]},
  reviewRequests: {nodes: []}}}}}' > "$tmp_dir/reviews-response.json"
out_reviewed="$(MERGE_CONFLICTS_GH="$tmp_dir/gh" \
  "$SCRIPT_DIR/scripts/gather-merge-conflicts.sh" o/r autonomous-agent agent/ 2>/dev/null)"
assert_eq "a pull request carrying a human review stays the ordinary conflict shape" \
  "pr-546-conflict-02afa30b9041" "$(jq -r '.[0].ref' <<<"$out_reviewed")"
assert_eq "  ... superseded_by is null" "null" "$(jq -r '.[0].superseded_by' <<<"$out_reviewed")"
jq -nc '{data: {repository: {pullRequest: {author: {login: ""},
  reviews: {nodes: []}, reviewRequests: {nodes: []}}}}}' \
  > "$tmp_dir/reviews-response.json"

# A remaining file the winning sibling does not touch also keeps it the
# ordinary conflict shape: "addresses the remaining diff" is a mechanical,
# checked claim, not an assumption.
printf 'package.json\npackage-lock.json\nsrc/only-in-546.js\n' > "$tmp_dir/agent-files-546"
out_uncovered="$(MERGE_CONFLICTS_GH="$tmp_dir/gh" \
  "$SCRIPT_DIR/scripts/gather-merge-conflicts.sh" o/r autonomous-agent agent/ 2>/dev/null)"
assert_eq "a remaining file the winner does not touch also stays the ordinary conflict shape" \
  "pr-546-conflict-02afa30b9041" "$(jq -r '.[0].ref' <<<"$out_uncovered")"
printf 'package.json\npackage-lock.json\n' > "$tmp_dir/agent-files-546"

# A branch not shaped `agent/<n>` (a security finding, a review
# recommendation) names no tracking issue, so the extra reads never even run.
cat > "$tmp_dir/ours.json" <<'JSON'
[
  {"number": 548, "title": "fix: an alert", "headRefName": "agent/dependabot-alert-9",
   "baseRefName": "main", "headRefOid": "aaaaaaaaaaaa000000000000000000000000000",
   "isDraft": false, "mergeable": "CONFLICTING", "updatedAt": "2026-10-27T02:28:05Z",
   "url": "https://github.com/o/r/pull/548", "body": "alert fix"}
]
JSON
out_non_issue="$(MERGE_CONFLICTS_GH="$tmp_dir/gh" \
  "$SCRIPT_DIR/scripts/gather-merge-conflicts.sh" o/r autonomous-agent agent/ 2>/dev/null)"
assert_eq "a branch minted for a non-issue source is never offered as superseded" \
  "pr-548-conflict-aaaaaaaaaaaa" "$(jq -r '.[0].ref' <<<"$out_non_issue")"

rm -rf "$tmp_dir"
trap - EXIT

# --- The gatherer itself fails safe ---

assert_eq "an unknown repo yields [] and exit 0, never a broken cycle" "[]" \
  "$("$SCRIPT_DIR/scripts/gather-merge-conflicts.sh" "Poetic-Poems/does-not-exist" autonomous-agent 'agent/' 2>/dev/null)"
assert_eq "  ... and exits 0" "0" "$?"

# --- agent-cycle.sh's gather_merge_conflicts: the nudge-failure fallback still
#     drops a never-nudged bot candidate (requirement 3s) ---
#
# When nudge-dependabot-rebase.sh itself fails to produce a usable result,
# gather_merge_conflicts falls back to the gatherer's own array rather than
# losing every candidate in the repo over one broken write step. That fallback
# must apply the same drop the nudge step itself would have: a `bot: true`,
# `rebase_requested: false`, no-`superseded_by` entry is never selectable, and
# letting one through here would land it in prompts/coordinator.md's
# ordinary-case catch-all, which force-pushes onto a branch Dependabot owns.
lift_bash_fn() {
  awk -v name="$2" '
    $0 == name "() {" { on = 1 }
    on               { print }
    on && /^\}$/      { exit }
  ' "$1"
}
gather_fn="$(lift_bash_fn "$SCRIPT_DIR/lib/candidate-select.sh" gather_merge_conflicts)"
if [[ -z "$gather_fn" ]]; then
  echo "FAIL - could not lift gather_merge_conflicts from agent-cycle.sh"
  failures=$(( failures + 1 ))
else
  fallback_tmp="$(mktemp -d)"
  mkdir -p "$fallback_tmp/scripts" "$fallback_tmp/cycle"

  cat > "$fallback_tmp/scripts/gather-merge-conflicts.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s' '[
  {"ref": "pr-129-conflict-aaa", "number": 129, "bot": true, "rebase_requested": false, "superseded_by": null},
  {"ref": "pr-57-conflict-bbb", "number": 57, "bot": false}
]'
STUB
  chmod +x "$fallback_tmp/scripts/gather-merge-conflicts.sh"

  # The nudge step fails outright — the exact condition the fallback exists for.
  cat > "$fallback_tmp/scripts/nudge-dependabot-rebase.sh" <<'STUB'
#!/usr/bin/env bash
cat > /dev/null
exit 1
STUB
  chmod +x "$fallback_tmp/scripts/nudge-dependabot-rebase.sh"

  log_capture="$fallback_tmp/log_event.calls"
  out="$(bash -c "
    $gather_fn
    SCRIPT_DIR='$fallback_tmp'
    cycle_dir='$fallback_tmp/cycle'
    pr_label=autonomous-agent
    branch_prefix=agent/
    cycle_id=test-cycle
    node_name=test-node
    DRY_RUN=0
    log_event() { printf '%s\t%s\n' \"\$1\" \"\${2:-}\" >> '$log_capture'; }
    gather_merge_conflicts o/r
  ")"

  assert_eq "the fallback drops the never-nudged bot candidate, keeping the ordinary one" \
    '["pr-57-conflict-bbb"]' "$(jq -c '[.[].ref]' <<<"$out")"
  assert_eq "  ... and the fingerprint file on disk reflects the same filtered array" \
    '["pr-57-conflict-bbb"]' "$(jq -c '[.[].ref]' "$fallback_tmp/cycle/merge-conflicts-o_r.json")"
  assert_eq "  ... and a wholly-broken nudge step is logged as a warning, not silent" \
    "1" "$(grep -c '^warning	' "$log_capture" || true)"

  rm -rf "$fallback_tmp"
fi

# --- ...and that fallback's own filter degrades rather than aborting the
#     cycle when the gatherer's output is array-shaped but its elements are
#     not objects (requirement 3s) ---
#
# `out` is only validated as `type == "array"` before the nudge step runs;
# `.bot` on a non-object element is a `jq` error, which a bare assignment
# under `set -euo pipefail` (agent-cycle.sh's own mode) would let abort the
# whole cycle. This can only be reached on the already-broken-nudge-step path
# above, so it is exercised the same way, with the gatherer stub returning a
# malformed array instead.
if [[ -z "$gather_fn" ]]; then
  echo "FAIL - could not lift gather_merge_conflicts from agent-cycle.sh"
  failures=$(( failures + 1 ))
else
  malformed_tmp="$(mktemp -d)"
  mkdir -p "$malformed_tmp/scripts" "$malformed_tmp/cycle"

  cat > "$malformed_tmp/scripts/gather-merge-conflicts.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s' '["not-an-object"]'
STUB
  chmod +x "$malformed_tmp/scripts/gather-merge-conflicts.sh"

  cat > "$malformed_tmp/scripts/nudge-dependabot-rebase.sh" <<'STUB'
#!/usr/bin/env bash
cat > /dev/null
exit 1
STUB
  chmod +x "$malformed_tmp/scripts/nudge-dependabot-rebase.sh"

  log_capture="$malformed_tmp/log_event.calls"
  out="$(bash -c "
    set -euo pipefail
    $gather_fn
    SCRIPT_DIR='$malformed_tmp'
    cycle_dir='$malformed_tmp/cycle'
    pr_label=autonomous-agent
    branch_prefix=agent/
    cycle_id=test-cycle
    node_name=test-node
    DRY_RUN=0
    log_event() { printf '%s\t%s\n' \"\$1\" \"\${2:-}\" >> '$log_capture'; }
    gather_merge_conflicts o/r
  ")"
  exit_status=$?

  assert_eq "a malformed-but-array gatherer output does not abort the cycle" "0" "$exit_status"
  assert_eq "  ... and yields [] rather than a half-filtered guess" "[]" "$out"
  assert_eq "  ... and the fingerprint file on disk agrees" \
    "[]" "$(jq -c '.' "$malformed_tmp/cycle/merge-conflicts-o_r.json")"
  assert_eq "  ... and both the broken-nudge-step and the filter failure are logged" \
    "2" "$(grep -c '^warning	' "$log_capture" || true)"

  rm -rf "$malformed_tmp"
fi

# --- A pull-request body past MAX_ARG_STRLEN does not kill the candidate fold
# (requirement 4g, TD-PPagop-26081401) ---
#
# emit()'s per-candidate append used to deliver $cand to jq as `--argjson c`,
# an argv entry capped at 131072 bytes. Nothing bounds a PR body, so a
# CONFLICTING PR with an oversized body used to die the whole gather under
# `set -e` at `execve`, losing this repo's entire merge_conflicts band. The
# fix moves the append to stdin, which has no such cap: this PR proves a
# 150000-byte body candidate still comes out the other end.
big_tmp="$(mktemp -d)"

cat > "$big_tmp/gh" <<'STUB'
#!/usr/bin/env bash
d="$(dirname "$0")"
if [[ "$1 $2" == "pr list" ]]; then
  for a in "$@"; do
    if [[ "$a" == "--label" ]]; then cat "$d/ours.json"; exit 0; fi
    if [[ "$a" == "--author" ]]; then printf '[]\n'; exit 0; fi
  done
fi
exit 1
STUB
chmod +x "$big_tmp/gh"

printf 'x%.0s' $(seq 1 150000) > "$big_tmp/body.txt"
jq -nc --rawfile body "$big_tmp/body.txt" '[{
  "number": 210, "title": "fix: something", "headRefName": "agent/big-body",
  "baseRefName": "main", "headRefOid": "0123456789abcdef0123456789abcdef01234567",
  "isDraft": false, "mergeable": "CONFLICTING", "updatedAt": "2026-08-14T00:00:00Z",
  "url": "https://github.com/o/r/pull/210", "body": $body
}]' > "$big_tmp/ours.json"

out="$(MERGE_CONFLICTS_GH="$big_tmp/gh" "$SCRIPT_DIR/scripts/gather-merge-conflicts.sh" o/r autonomous-agent agent/ 2>/dev/null)"
exit_status=$?
assert_eq "an oversized PR body (150000 bytes, past MAX_ARG_STRLEN) does not abort the gather" \
  "0" "$exit_status"
assert_eq "  ... the oversized candidate is still folded into the output" \
  "1" "$(jq 'length' <<<"$out" 2>/dev/null || echo 0)"
assert_eq "  ... carrying its full, untruncated body" \
  "150000" "$(jq -r '.[0].body | length' <<<"$out" 2>/dev/null || echo 0)"

rm -rf "$big_tmp"

# --- Neither converted site drops a candidate silently --------------------------
# Both sites fail open per candidate, which is right: this gather losing one
# conflicted pull request beats it losing every other one alongside. Failing
# open *silently* is not — this is the band whose whole job is visibility, and
# a candidate that leaves it with no stderr, no event and nothing in the output
# cannot be told from a candidate that was never there. The reference
# conversion named in TD-PPagop-26081401's own record,
# scripts/gather-tech-debt.sh's `|| degrade "array assembly failed at …"`,
# keeps its converted append loud for exactly that reason.
#
# A source-level pin because emit()'s two jq calls have no reachable failure
# left to provoke from outside: what they read is jq's own output either way,
# so the argv cap this item removed was how they failed. Read the function
# rather than the behaviour — a reintroduced `2>/dev/null` fails here.
emit_body="$(awk '/^emit\(\) \{/ { on = 1 } on { print } on && /^\}$/ { exit }' \
  "$SCRIPT_DIR/scripts/gather-merge-conflicts.sh")"
# shellcheck disable=SC2016  # source text to search for, not an expansion.
{
  emit_probe='input as $pr'
  emit_warn_build='warn "candidate assembly failed for pr #$number"'
  emit_warn_fold='warn "array assembly failed at pr #$number"'
}
assert_eq "emit() was found in the source" "1" \
  "$(( $(grep -cF "$emit_probe" <<<"$emit_body") > 0 ))"
# Scoped to the two converted jq call sites themselves — the candidate build
# and the array fold — rather than the whole of emit(): issue #2939 added
# ordinary `gh api` lookups (the agent-PR supersession checks) elsewhere in
# this function, which fail open with `2>/dev/null` exactly like every other
# optional GitHub read in this codebase; that is unrelated to whether these
# two jq calls still surface their own stderr.
cand_block="$(awk '/cand="\$\(jq -nc/ { on = 1 } on { print } on && /warn "candidate assembly failed/ { exit }' \
  <<<"$emit_body")"
fold_block="$(awk '/docs="\$\(printf/ { on = 1 } on { print } on && /warn "array assembly failed/ { exit }' \
  <<<"$emit_body")"
assert_eq "the candidate-build jq call suppresses no stderr" "0" \
  "$(grep -cF '2>/dev/null' <<<"$cand_block")"
assert_eq "the array-fold jq call suppresses no stderr" "0" \
  "$(grep -cF '2>/dev/null' <<<"$fold_block")"
assert_eq "the candidate build names the pull request it could not assemble" "1" \
  "$(grep -cF "$emit_warn_build" <<<"$emit_body")"
assert_eq "and so does the fold" "1" \
  "$(grep -cF "$emit_warn_fold" <<<"$emit_body")"

printf '\n'
if (( failures > 0 )); then
  printf '%d assertion(s) failed\n' "$failures"
  exit 1
fi
printf 'all assertions passed\n'

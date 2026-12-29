#!/usr/bin/env bash
#
# test/cycle-state.test.sh — self-contained regression test for
# lib/cycle-state.sh, plus (requirement 3u, issue #320) the agent-cycle.sh
# functions that read this file's `blocked_items`/`void_items` output to
# decide what the Co-Ordinator is allowed to see, since that decision is what
# requirement 18a's mandatory re-check depends on and belongs alongside it.
#
# Covers the two defects that let a stale work order (review-2026-07-11-R-01,
# "Add a licence" — already done on main) be re-selected nine times, each time
# paying for a full Implementer run that correctly reported `blocked` and was
# then forgotten:
#
#   1. read_pr_url_breadcrumb returned non-zero when no PR had been opened,
#      which under `set -e` aborted the cycle at its call site — before the
#      blocked verdict could be logged at all.
#   2. attempt-failed events carried no `item`, so the blocked extract (which
#      keys on repo+item) could never match the item that had failed.
#
# No test framework is used (none exists elsewhere in this repo); this is a
# plain bash script with hand-rolled assertions. Run it directly:
#
#   ./test/cycle-state.test.sh
#
# Exit status is 0 iff every assertion passed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# The logic on its own terms, with no stage boundary: in the node image a
# read would otherwise be the stage user's, which cannot enter this test's own
# directory (test/stage-boundary.test.sh reads across the boundary).
export STAGE_BOUNDARY_GROUP="agent-ops-no-such-group"
# shellcheck source=lib/cycle-state.sh
. "$SCRIPT_DIR/lib/cycle-state.sh"
# shellcheck source=lib/work-gone.sh
. "$SCRIPT_DIR/lib/work-gone.sh"
# shellcheck source=lib/void-liveness.sh
. "$SCRIPT_DIR/lib/void-liveness.sh"

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

failures=0

assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    printf 'ok   - %s\n' "$desc"
  else
    printf 'FAIL - %s\n     expected: %s\n     actual:   %s\n' "$desc" "$expected" "$actual"
    failures=$(( failures + 1 ))
  fi
}

# --- read_pr_url_breadcrumb ---

clone_dir="$tmp_dir/clone"
mkdir -p "$clone_dir/.git"

# The regression: absent breadcrumb must not be a failure. Asserted through the
# real call-site shape under `set -e`, in a subshell, because the bug was in the
# interaction between the two — the function alone looked fine.
(
  set -euo pipefail
  . "$SCRIPT_DIR/lib/cycle-state.sh"
  url=""
  [[ -z "$url" ]] && url="$(read_pr_url_breadcrumb "$clone_dir")"
  exit 0
) >/dev/null 2>&1
assert_eq "absent breadcrumb does not abort its caller under set -e" "0" "$?"

assert_eq "absent breadcrumb reads as empty" "" "$(read_pr_url_breadcrumb "$clone_dir")"

printf '  https://github.com/o/r/pull/7  \n' > "$clone_dir/.git/agent-ops-pr-url"
assert_eq "present breadcrumb is read and trimmed" \
  "https://github.com/o/r/pull/7" "$(read_pr_url_breadcrumb "$clone_dir")"

# --- item_event_fields ---

assert_eq "attempt-failed carries the item it failed on" \
  '{"stage":"implementer","detail":"blocked on an unmerged dep","repo":"o/r","item":"review-2026-07-11-R-01"}' \
  "$(item_event_fields "implementer" "blocked on an unmerged dep" "o/r" "review-2026-07-11-R-01")"

assert_eq "extra fields are merged in" \
  '{"stage":"implementer","detail":"dep unmerged","repo":"o/r","item":"R-01","unblock_condition":"refresh the review"}' \
  "$(item_event_fields "implementer" "dep unmerged" "o/r" "R-01" '{"unblock_condition":"refresh the review"}')"

# A stage that fails before anything is selected blames no item.
assert_eq "repo/item omitted when there is no selection" \
  '{"stage":"coordinator","detail":"unparseable final message"}' \
  "$(item_event_fields "coordinator" "unparseable final message" "" "")"

# --- blocked_items ---

log="$tmp_dir/log.jsonl"

assert_eq "missing log yields no blocked items" "[]" "$(blocked_items "$tmp_dir/nonexistent.jsonl")"

: > "$log"
assert_eq "empty log yields no blocked items" "[]" "$(blocked_items "$log")"

cat > "$log" <<'EOF'
{"ts":"2026-07-16T08:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"R-01","detail":"already done on main"}
{"ts":"2026-07-16T09:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"R-02","detail":"premise wrong"}
{"ts":"2026-07-16T10:00:00Z","event":"unblocked","item":"R-02"}
{"ts":"2026-07-16T11:00:00Z","event":"attempt-failed","stage":"coordinator","detail":"unparseable final message"}
EOF

assert_eq "an item's latest attempt-failed blocks it" \
  "R-01" "$(blocked_items "$log" | jq -r '.[].item')"

assert_eq "a later unblocked event clears the item" \
  "0" "$(blocked_items "$log" | jq '[.[] | select(.item == "R-02")] | length')"

assert_eq "an itemless failure blocks nothing" \
  "1" "$(blocked_items "$log" | jq 'length')"

assert_eq "the blocking detail is carried through for the Co-Ordinator to judge" \
  "already done on main" "$(blocked_items "$log" | jq -r '.[].detail')"

# Ordering is by timestamp, not by file order: a re-blocked item stays blocked
# even if its unblocked event happens to appear later in the file.
cat > "$log" <<'EOF'
{"ts":"2026-07-16T10:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"R-03","detail":"still wrong"}
{"ts":"2026-07-16T09:00:00Z","event":"unblocked","item":"R-03"}
EOF
assert_eq "latest event wins regardless of file order" \
  "R-03" "$(blocked_items "$log" | jq -r '.[].item')"

# An item id is only unique within its repo: both repos carry a
# dependabot-alert-1, and blocking one must not starve the other.
cat > "$log" <<'EOF'
{"ts":"2026-07-16T10:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/a","item":"dependabot-alert-1","detail":"a"}
{"ts":"2026-07-16T10:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/b","item":"dependabot-alert-1","detail":"b"}
{"ts":"2026-07-16T11:00:00Z","event":"unblocked","repo":"o/b","item":"dependabot-alert-1"}
EOF
assert_eq "a repo-scoped unblock clears only that repo's item" \
  "o/a" "$(blocked_items "$log" | jq -r '.[].repo')"

# The Co-Ordinator reports unblocked as a bare item id, and a human may append
# one by hand — neither carries a repo, so it has to clear the item anywhere.
cat > "$log" <<'EOF'
{"ts":"2026-07-16T10:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/a","item":"dependabot-alert-1","detail":"a"}
{"ts":"2026-07-16T10:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/b","item":"dependabot-alert-1","detail":"b"}
{"ts":"2026-07-16T11:00:00Z","event":"unblocked","item":"dependabot-alert-1"}
EOF
assert_eq "a repo-less unblock clears the item in every repo" \
  "0" "$(blocked_items "$log" | jq 'length')"

# --- blocked_items: usage-limit-expiring self-expiry (agent-ops#2993) --------
#
# `handle_stage_failure` tags a usage/quota-limit refusal that never reached a
# head with `kind: "usage-limit-expiring"` and its own parsed `resume_at`. No
# `unblocked` event ever answers one of these — the block must clear itself
# the moment that time passes, with no Co-Ordinator or Enabler involved.

past="$(date -u -d '2026-07-01T00:00:00Z' +%Y-%m-%dT%H:%M:%SZ)"
future="$(date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)"

cat > "$log" <<EOF
{"ts":"2026-07-16T08:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"TD1","detail":"implementer was refused by the API before it could run: api_error_429","kind":"usage-limit-expiring","resume_at":"$past"}
EOF
assert_eq "a usage-limit-expiring block past its own resume_at is not reported as blocked" \
  "0" "$(blocked_items "$log" | jq 'length')"

cat > "$log" <<EOF
{"ts":"2026-07-16T08:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"TD2","detail":"implementer was refused by the API before it could run: api_error_429","kind":"usage-limit-expiring","resume_at":"$future"}
EOF
assert_eq "a usage-limit-expiring block still short of its resume_at stays blocked" \
  "TD2" "$(blocked_items "$log" | jq -r '.[].item')"

cat > "$log" <<'EOF'
{"ts":"2026-07-16T08:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"TD3","detail":"implementer was refused by the API before it could run: api_error_429","kind":"usage-limit-expiring","resume_at":"not-a-timestamp"}
EOF
assert_eq "a usage-limit-expiring block whose resume_at fails to parse fails closed, staying blocked" \
  "TD3" "$(blocked_items "$log" | jq -r '.[].item')"

# A *minute-precision* resume_at is not that case, and must not be read as
# one. `limit_decide` (lib/limit-detect.sh) scans a stated reset with its
# seconds optional — `[0-9]{2}:[0-9]{2}(:[0-9]{2})?Z` — and
# `limit_sanitize_resume_at` passes that match through unchanged, because its
# own gate is `date -u -d`, which parses it happily. jq's `fromdateiso8601`
# does not, so this reader widens the form itself: left unwidened, a limit
# message stating its reset to the minute records a block nothing automatic
# can ever clear (requirement 34q's second half keeps it from the Enabler too).
past_minute="2026-07-01T00:00Z"
future_minute="$(date -u -d '+1 hour' +%Y-%m-%dT%H:%MZ)"

cat > "$log" <<EOF
{"ts":"2026-07-16T08:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"TD3a","detail":"implementer was refused by the API before it could run: api_error_429","kind":"usage-limit-expiring","resume_at":"$past_minute"}
EOF
assert_eq "a minute-precision resume_at already past expires the block like any other" \
  "0" "$(blocked_items "$log" | jq 'length')"

cat > "$log" <<EOF
{"ts":"2026-07-16T08:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"TD3b","detail":"implementer was refused by the API before it could run: api_error_429","kind":"usage-limit-expiring","resume_at":"$future_minute"}
EOF
assert_eq "a minute-precision resume_at still in the future keeps the block" \
  "TD3b" "$(blocked_items "$log" | jq -r '.[].item')"

# An ordinary block (no kind, or a different one) is unaffected — it keeps
# outstanding until an explicit unblocked event, exactly as before.
cat > "$log" <<EOF
{"ts":"2026-07-16T08:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"TD4","detail":"needs a human decision","resume_at":"$past"}
EOF
assert_eq "resume_at on a block with no usage-limit-expiring kind is inert" \
  "TD4" "$(blocked_items "$log" | jq -r '.[].item')"

# --- blocked_items/void_items/open_blocked_items: the slug-rename alias map
# --- (issue #2064, extended to LATEST_UNRESOLVED_JQ by #2359) ---
#
# A repository rename splits one item's identity across two slugs: the block
# is recorded under the slug the repo had at the time, but the Co-Ordinator
# or Enabler always clears it under the slug the repo is configured under
# now. Without resolving both sides of the match through
# `config_repo_slug_aliases`' map first, the clear can never find the block
# it is meant to answer.
aliases='{"o/old":"o/r"}'

cat > "$log" <<'EOF'
{"ts":"2026-07-16T08:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/old","item":"42","detail":"needs repo secrets"}
{"ts":"2026-07-16T09:00:00Z","event":"unblocked","repo":"o/r","item":"42"}
EOF
assert_eq "with no aliases map, a clear under the current slug does not reach a block under the old one" \
  "42" "$(blocked_items "$log" | jq -r '.[].item')"
assert_eq "resolved through the alias map, the same clear does reach it" \
  "0" "$(blocked_items "$log" "$aliases" | jq 'length')"

# The mirror: a block recorded under the current slug, cleared under the old
# one (the shape a hand-appended `unblocked` might carry if a human copied an
# old issue link).
cat > "$log" <<'EOF'
{"ts":"2026-07-16T08:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"43","detail":"needs repo secrets"}
{"ts":"2026-07-16T09:00:00Z","event":"unblocked","repo":"o/old","item":"43"}
EOF
assert_eq "...and the mirror: a block under the current slug is cleared by a clear under the old one" \
  "0" "$(blocked_items "$log" "$aliases" | jq 'length')"

# void_items shares LATEST_UNRESOLVED_JQ, so the same resolution applies to
# item-void/unvoided.
cat > "$log" <<'EOF'
{"ts":"2026-07-16T08:00:00Z","event":"item-void","stage":"enabler","repo":"o/old","item":"44","detail":"already done","evidence":"abc123"}
{"ts":"2026-07-16T09:00:00Z","event":"unvoided","repo":"o/r","item":"44"}
EOF
assert_eq "with no aliases map, an unvoided under the current slug does not reach a void under the old one" \
  "44" "$(void_items "$log" | jq -r '.[].item')"
assert_eq "resolved through the alias map, the same unvoided does reach it" \
  "0" "$(void_items "$log" "$aliases" | jq 'length')"

# open_blocked_items (requirement 34h) threads the same map into both of its
# nested extracts.
cat > "$log" <<'EOF'
{"ts":"2026-07-16T08:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/old","item":"45","detail":"needs repo secrets"}
{"ts":"2026-07-16T09:00:00Z","event":"unblocked","repo":"o/r","item":"45"}
EOF
assert_eq "open_blocked_items resolves the same alias map" \
  "0" "$(open_blocked_items "$log" "$aliases" | jq 'length')"

# open_blocked_items' own void-wins subtraction (requirement 34h,
# OPEN_BLOCKED_JQ) is a second match the alias map has to reach, independent
# of the one above: that case cleared the block itself via `unblocked`, so
# `open_blocked_items` saw nothing left to subtract void from. Here the block
# stands unblocked, and only an `item-void` logged across the rename retires
# it — a void recorded under the repo's current slug against a block under
# the slug it had before (agent-ops#2388).
cat > "$log" <<'EOF'
{"ts":"2026-07-16T08:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/old","item":"47","detail":"needs repo secrets"}
{"ts":"2026-07-16T09:00:00Z","event":"item-void","stage":"enabler","repo":"o/r","item":"47","detail":"already done"}
EOF
assert_eq "with no aliases map, an item-void under the current slug does not retire a block under the old one" \
  "47" "$(open_blocked_items "$log" | jq -r '.[].item')"
assert_eq "resolved through the alias map, the void wins and retires it" \
  "0" "$(open_blocked_items "$log" "$aliases" | jq 'length')"

# The mirror: a block recorded under the current slug, voided under the old
# one.
cat > "$log" <<'EOF'
{"ts":"2026-07-16T08:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"48","detail":"needs repo secrets"}
{"ts":"2026-07-16T09:00:00Z","event":"item-void","stage":"enabler","repo":"o/old","item":"48","detail":"already done"}
EOF
assert_eq "...and the mirror: a block under the current slug is retired by a void under the old one" \
  "0" "$(open_blocked_items "$log" "$aliases" | jq 'length')"

# An argument that is not a JSON object degrades to {} — a caller's own
# malformed config must cost it the alias resolution, never the fold itself.
cat > "$log" <<'EOF'
{"ts":"2026-07-16T08:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/old","item":"46","detail":"needs repo secrets"}
{"ts":"2026-07-16T09:00:00Z","event":"unblocked","repo":"o/r","item":"46"}
EOF
assert_eq "a malformed aliases argument degrades to no resolution, not a crash" \
  "46" "$(blocked_items "$log" 'not json' | jq -r '.[].item')"

# --- blocked_items/void_items: the emitted entry's own .repo is canonicalized
# --- too, not just the set/clear match (agent-ops#2548) ---
#
# #2359 resolved both sides of the set/clear match through the alias map, but
# left the emitted entry carrying the *raw* repo the originating event was
# logged under. A cross-extract join — `refiner_candidate_items`'s
# `is_blocked`/`is_void`, `exclude_blocked_or_void_items` — compares that
# field directly against a repo's current configured slug with no
# `canon_repo` of its own, so an entry still carrying the old slug could
# never be found that way, even though `blocked_items`/`void_items`
# themselves already resolved the rename correctly for their own set/clear
# match.
cat > "$log" <<'EOF'
{"ts":"2026-07-16T08:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/old","item":"54","detail":"needs repo secrets"}
EOF
assert_eq "with no aliases map, the block's own repo is carried verbatim" \
  "o/old" "$(blocked_items "$log" | jq -r '.[0].repo')"
assert_eq "resolved through the alias map, the block's own repo reads as the current slug" \
  "o/r" "$(blocked_items "$log" "$aliases" | jq -r '.[0].repo')"

cat > "$log" <<'EOF'
{"ts":"2026-07-16T08:00:00Z","event":"item-void","stage":"enabler","repo":"o/old","item":"55","detail":"already done"}
EOF
assert_eq "with no aliases map, the void's own repo is carried verbatim" \
  "o/old" "$(void_items "$log" | jq -r '.[0].repo')"
assert_eq "resolved through the alias map, the void's own repo reads as the current slug" \
  "o/r" "$(void_items "$log" "$aliases" | jq -r '.[0].repo')"

# An entry with no `repo` at all (the hand-appended form requirement 34/34c
# allows) must keep no `repo` key rather than gain one of `""` once
# canonicalization is conditional on it — `coordinator_blocked_view`'s own
# `has("repo")` projection (lib/candidate-select.sh) must see the same
# absence it always has, aliases map or not.
cat > "$log" <<'EOF'
{"ts":"2026-07-16T08:00:00Z","event":"attempt-failed","stage":"implementer","item":"56","detail":"hand-appended, no repo"}
EOF
assert_eq "a repo-less block keeps no repo key at all, with no aliases map" \
  "false" "$(blocked_items "$log" | jq -r '.[0] | has("repo")')"
assert_eq "  ... nor with one" \
  "false" "$(blocked_items "$log" "$aliases" | jq -r '.[0] | has("repo")')"

cat > "$log" <<'EOF'
{"ts":"2026-07-16T08:00:00Z","event":"item-void","stage":"enabler","item":"57","detail":"hand-appended, no repo"}
EOF
assert_eq "a repo-less void keeps no repo key at all, with no aliases map" \
  "false" "$(void_items "$log" | jq -r '.[0] | has("repo")')"
assert_eq "  ... nor with one" \
  "false" "$(void_items "$log" "$aliases" | jq -r '.[0] | has("repo")')"

# --- void_object_closed_items/decision_vetoes_processed_items: the emitted
# --- entry's own .repo is canonicalized too (agent-ops#2548) ---
#
# Both consumers in lib/candidate-gather.sh/lib/decision-veto.sh intersect
# this output's `repo` against another already-canonical set (`void_json`,
# a configured repo's own `slug`) on a plain string match, so an entry still
# carrying the raw, pre-rename slug would never be recognized as the same
# pair, and the sweep it backs would re-act on it forever.
cat > "$log" <<'EOF'
{"ts":"2026-07-16T08:00:00Z","event":"void-object-closed","stage":"enabler","repo":"o/old","item":"58"}
EOF
assert_eq "with no aliases map, the closed-void entry's own repo is carried verbatim" \
  "o/old" "$(void_object_closed_items "$log" | jq -r '.[0].repo')"
assert_eq "resolved through the alias map, the closed-void entry's own repo reads as the current slug" \
  "o/r" "$(void_object_closed_items "$log" "$aliases" | jq -r '.[0].repo')"

cat > "$log" <<'EOF'
{"ts":"2026-07-16T08:00:00Z","event":"decision-vetoed","stage":"enabler","repo":"o/old","issue_number":59}
EOF
assert_eq "with no aliases map, the vetoed-decision entry's own repo is carried verbatim" \
  "o/old" "$(decision_vetoes_processed_items "$log" | jq -r '.[0].repo')"
assert_eq "resolved through the alias map, the vetoed-decision entry's own repo reads as the current slug" \
  "o/r" "$(decision_vetoes_processed_items "$log" "$aliases" | jq -r '.[0].repo')"
assert_eq "  ... and its item is still the log issue's own number, not the original item's ref" \
  "59" "$(decision_vetoes_processed_items "$log" "$aliases" | jq -r '.[0].item')"

# --- blocked_items: recheck_clean_ts (requirement 18a, TD-PPagop-26072801) ---

cat > "$log" <<'EOF'
{"ts":"2026-07-28T08:00:00Z","event":"attempt-failed","stage":"coordinator","repo":"o/r","item":"52","detail":"waiting on maintainer"}
EOF
assert_eq "a block with no recheck-clean event carries no recheck_clean_ts" \
  "null" "$(blocked_items "$log" | jq -r '.[0].recheck_clean_ts // "null"')"

cat > "$log" <<'EOF'
{"ts":"2026-07-28T08:00:00Z","event":"attempt-failed","stage":"coordinator","repo":"o/r","item":"52","detail":"waiting on maintainer"}
{"ts":"2026-07-29T09:00:00Z","event":"recheck-clean","item":"52"}
EOF
assert_eq "a recheck-clean event is folded into the block as recheck_clean_ts" \
  "2026-07-29T09:00:00Z" "$(blocked_items "$log" | jq -r '.[0].recheck_clean_ts')"
assert_eq "recheck-clean does not clear the block" \
  "1" "$(blocked_items "$log" | jq 'length')"

# The newest recheck-clean wins, exactly as the newest attempt-failed does.
cat > "$log" <<'EOF'
{"ts":"2026-07-28T08:00:00Z","event":"attempt-failed","stage":"coordinator","repo":"o/r","item":"52","detail":"waiting on maintainer"}
{"ts":"2026-07-29T09:00:00Z","event":"recheck-clean","item":"52"}
{"ts":"2026-07-30T10:00:00Z","event":"recheck-clean","item":"52"}
EOF
assert_eq "the newest recheck-clean ts is the one carried" \
  "2026-07-30T10:00:00Z" "$(blocked_items "$log" | jq -r '.[0].recheck_clean_ts')"

# A repo-less event — older logs, or a report the Script accepted as a bare
# id — is the tolerated fallback (requirement 33): it folds into every
# same-numbered item across repos, leaning on the emitting Co-Ordinator
# having re-read all of them.
cat > "$log" <<'EOF'
{"ts":"2026-07-28T08:00:00Z","event":"attempt-failed","stage":"coordinator","repo":"o/a","item":"52","detail":"a"}
{"ts":"2026-07-28T08:00:00Z","event":"attempt-failed","stage":"coordinator","repo":"o/b","item":"52","detail":"b"}
{"ts":"2026-07-29T09:00:00Z","event":"recheck-clean","item":"52"}
EOF
assert_eq "a repo-less recheck-clean folds into every repo's same-numbered item" \
  "2" "$(blocked_items "$log" | jq '[.[] | select(.recheck_clean_ts == "2026-07-29T09:00:00Z")] | length')"

# The canonical shape (requirements 20 and 33): a repo-scoped recheck-clean
# folds into that repo's item alone, so a marker can only suppress the one
# issue its Co-Ordinator actually read.
cat > "$log" <<'EOF'
{"ts":"2026-07-28T08:00:00Z","event":"attempt-failed","stage":"coordinator","repo":"o/a","item":"52","detail":"a"}
{"ts":"2026-07-28T08:00:00Z","event":"attempt-failed","stage":"coordinator","repo":"o/b","item":"52","detail":"b"}
{"ts":"2026-07-29T09:00:00Z","event":"recheck-clean","repo":"o/a","item":"52"}
EOF
assert_eq "a repo-scoped recheck-clean folds into only that repo's item" \
  "o/a" "$(blocked_items "$log" | jq -r '[.[] | select(.recheck_clean_ts != null)][0].repo')"

# BLOCKED_ITEMS_JQ's recheck-clean join resolves through the same slug-rename
# alias map (agent-ops#2388): a block recorded under the repo's old slug is
# still covered by a recheck-clean logged under the slug it has now.
cat > "$log" <<'EOF'
{"ts":"2026-07-28T08:00:00Z","event":"attempt-failed","stage":"coordinator","repo":"o/old","item":"53","detail":"waiting on maintainer"}
{"ts":"2026-07-29T09:00:00Z","event":"recheck-clean","repo":"o/r","item":"53"}
EOF
assert_eq "with no aliases map, a recheck-clean under the current slug does not reach a block under the old one" \
  "null" "$(blocked_items "$log" | jq -r '.[0].recheck_clean_ts // "null"')"
assert_eq "resolved through the alias map, the same recheck-clean does reach it" \
  "2026-07-29T09:00:00Z" "$(blocked_items "$log" "$aliases" | jq -r '.[0].recheck_clean_ts')"

# --- requirement 18a: the mandatory re-check loop, end to end (check 7a, ---
# --- TD-PPagop-26080102) ---
#
# The fold above proves `blocked_items` carries `ts` and `recheck_clean_ts`
# correctly; this section proves the two-timestamp comparison those fields
# exist for — prompts/coordinator.md's "A blocked issue with fresh evidence
# must be re-read" — round-trips exactly as check 7 round-trips the general
# blocked case. The comparison itself is the Co-Ordinator's own judgement,
# not shell code, so `needs_mandatory_reread` below is not production logic:
# it mirrors the documented rule verbatim so the real data `blocked_items`
# computes can be checked against it.
needs_mandatory_reread() {
  local updated_at="$1" block_json="$2"
  jq -n --arg u "$updated_at" --argjson b "$block_json" \
    '(([$b.ts] + (if $b.recheck_clean_ts then [$b.recheck_clean_ts] else [] end)) | max) as $threshold
     | $u > $threshold'
}

cat > "$log" <<'EOF'
{"ts":"2026-07-28T08:00:00Z","event":"attempt-failed","stage":"coordinator","repo":"o/r","item":"52","detail":"waiting on maintainer"}
EOF
block="$(blocked_items "$log" | jq -c '.[0]')"

# Half 1: a comment landing after the block's own `ts` forces the re-read.
assert_eq "half 1: an issue updated after the block's ts is due a mandatory re-read" \
  "true" "$(needs_mandatory_reread "2026-07-29T10:00:00Z" "$block")"
assert_eq "an issue quiet since the block needs no re-read" \
  "false" "$(needs_mandatory_reread "2026-07-28T07:00:00Z" "$block")"

# The Co-Ordinator re-read the thread found above, judged the blocker still
# holds, and reported `recheck_clean` — the Script logs it, and the next
# cycle's `blocked_items` folds it in.
cat >> "$log" <<'EOF'
{"ts":"2026-07-29T10:30:00Z","event":"recheck-clean","repo":"o/r","item":"52"}
EOF
block="$(blocked_items "$log" | jq -c '.[0]')"

# Half 2: the same, unchanged `updated_at` that demanded a re-read a moment
# ago no longer does, now that the marker covers it — the thread said
# nothing new, so it must not be paid for twice.
assert_eq "half 2: a recheck-clean confirming the still-quiet thread suppresses the next re-read" \
  "false" "$(needs_mandatory_reread "2026-07-29T10:00:00Z" "$block")"

# And the marker's suppression is not permanent: a further comment past the
# recheck-clean makes the re-read mandatory again.
assert_eq "the thread moving again past the recheck-clean makes the re-read mandatory once more" \
  "true" "$(needs_mandatory_reread "2026-07-30T00:00:00Z" "$block")"

# --- void_items (requirement 34c) ---

assert_eq "missing log yields no void items" "[]" "$(void_items "$tmp_dir/nonexistent.jsonl")"

: > "$log"
assert_eq "empty log yields no void items" "[]" "$(void_items "$log")"

# The production sequence this state exists to stop, replayed exactly: the
# Implementer finds R-02 already done; the next Co-Ordinator sees the work is
# done and reports it unblocked. Under the old single-state design that freed
# R-02 for reselection every cycle, forever. `unblocked` must not touch a void.
cat > "$log" <<'EOF'
{"ts":"2026-07-16T09:03:10Z","event":"item-void","stage":"implementer","repo":"o/poetic","item":"review-2026-07-11-R-02","detail":"already implemented on main","evidence":"e0ac584"}
{"ts":"2026-07-16T09:12:21Z","event":"unblocked","item":"review-2026-07-11-R-02"}
EOF
assert_eq "an unblocked event cannot clear a void item" \
  "review-2026-07-11-R-02" "$(void_items "$log" | jq -r '.[].item')"
assert_eq "a void item is not also reported as blocked" \
  "0" "$(blocked_items "$log" | jq 'length')"
assert_eq "the void evidence is carried through" \
  "e0ac584" "$(void_items "$log" | jq -r '.[].evidence')"

# Only a human, appending unvoided by hand, may reopen one.
cat > "$log" <<'EOF'
{"ts":"2026-07-16T09:03:10Z","event":"item-void","stage":"implementer","repo":"o/poetic","item":"R-02","detail":"already done"}
{"ts":"2026-07-17T09:00:00Z","event":"unvoided","item":"R-02"}
EOF
assert_eq "a later unvoided event reopens the item" "0" "$(void_items "$log" | jq 'length')"

# Re-voiding after an unvoid: the human reopened it, the Implementer looked
# again and still found no work. Latest event wins, as for blocked.
cat > "$log" <<'EOF'
{"ts":"2026-07-16T09:03:10Z","event":"item-void","stage":"implementer","repo":"o/poetic","item":"R-02","detail":"already done"}
{"ts":"2026-07-17T09:00:00Z","event":"unvoided","item":"R-02"}
{"ts":"2026-07-18T09:00:00Z","event":"item-void","stage":"implementer","repo":"o/poetic","item":"R-02","detail":"still nothing to do"}
EOF
assert_eq "an item can be voided again after being unvoided" \
  "still nothing to do" "$(void_items "$log" | jq -r '.[].detail')"

# The two states are independent channels over the same log.
cat > "$log" <<'EOF'
{"ts":"2026-07-16T08:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"R-01","detail":"dep unmerged"}
{"ts":"2026-07-16T09:00:00Z","event":"item-void","stage":"implementer","repo":"o/r","item":"R-02","detail":"already done"}
EOF
assert_eq "blocked and void are separate lists: blocked" "R-01" "$(blocked_items "$log" | jq -r '.[].item')"
assert_eq "blocked and void are separate lists: void" "R-02" "$(void_items "$log" | jq -r '.[].item')"

# An itemless void pins nothing, exactly as an itemless failure blocks nothing.
cat > "$log" <<'EOF'
{"ts":"2026-07-16T09:00:00Z","event":"item-void","stage":"coordinator","detail":"no item named"}
EOF
assert_eq "an itemless void voids nothing" "0" "$(void_items "$log" | jq 'length')"

# A void must not be killed by a malformed line elsewhere in the log, or one
# truncated append would silently reopen every void item.
cat > "$log" <<'EOF'
{"ts":"2026-07-16T09:00:00Z","event":"item-void","stage":"implementer","repo":"o/r","item":"R-02","detail":"already done"}
{"ts":"2026-07-16T09:01:00Z","event":"cycle-e
EOF
assert_eq "a malformed trailing line does not strand void items" \
  "R-02" "$(void_items "$log" | jq -r '.[].item')"

# One jq process per reader (`_log_fold`, agent-ops#1649) gathers only the
# event types the reader declares, and still parses each line on its own, so
# the torn line above is dropped rather than fatal. A parsed record that is
# not an object is gathered too and aborts the fold exactly as it did when
# every line was slurped, from a file and from stdin alike.
cat > "$log" <<'EOF'
{"ts":"2026-07-16T09:00:00Z","event":"item-void","stage":"implementer","repo":"o/r","item":"R-02","detail":"already done"}
{"ts":"2026-07-16T09:00:30Z","event":"wake-poll","repo":"o/r","item":"R-02"}
EOF
assert_eq "an undeclared event type is never gathered" "R-02" "$(void_items "$log" | jq -r '.[].item')"
assert_eq "  ... from stdin either" "R-02" "$(void_items - < "$log" | jq -r '.[].item')"
printf '7\n' >> "$log"
assert_eq "a non-object record aborts the fold, as the whole-array read did" "[]" "$(void_items "$log")"
assert_eq "  ... from stdin too" "[]" "$(void_items - < "$log")"

# --- void_refusal_streaks / void_refusal_escalation_candidates / -------------
# --- void_refusal_escalated_since (requirement 34p, issue #2789) -------------
#
# The exact shape issue #2789 reports: a void verdict void_guard_reason
# refuses is recorded blocked with a detail carrying the literal "void
# refused (" prefix every refusal site writes (lib/coordinator-phase.sh,
# lib/candidate-select.sh, lib/enabler.sh).

assert_eq "missing log yields no void-refusal streaks" "[]" "$(void_refusal_streaks "$tmp_dir/nonexistent.jsonl")"

: > "$log"
assert_eq "empty log yields no void-refusal streaks" "[]" "$(void_refusal_streaks "$log")"

# A single void-refusal is still the ordinary case every other block already
# handles — acceptance criterion 2: unaffected, not an escalation candidate.
cat > "$log" <<'EOF'
{"ts":"2026-10-30T00:00:00Z","event":"attempt-failed","stage":"implementer","repo":"Poetic-Poems/poetic","item":"297","detail":"void refused (not corroborated: ...). The Implementer's stated reason was: already done"}
EOF
assert_eq "a single void-refusal streaks at 1" \
  "1" "$(void_refusal_streaks "$log" | jq -r '.[0].count')"
assert_eq "a single void-refusal is still an ordinary blocked item" \
  "297" "$(blocked_items "$log" | jq -r '.[].item')"
assert_eq "...and is not yet an escalation candidate at threshold 2" \
  "[]" "$(void_refusal_escalation_candidates 2 "$log")"

# Acceptance criterion 1: two consecutive void-refusals, nothing clearing the
# block in between, is an escalation candidate.
cat > "$log" <<'EOF'
{"ts":"2026-10-30T00:00:00Z","event":"attempt-failed","stage":"implementer","repo":"Poetic-Poems/poetic","item":"297","detail":"void refused (not corroborated: ...). The Implementer's stated reason was: already done"}
{"ts":"2026-11-01T19:25:18Z","event":"attempt-failed","stage":"implementer","repo":"Poetic-Poems/poetic","item":"297","detail":"void refused (not corroborated: ...). The Implementer's stated reason was: already done"}
EOF
assert_eq "two consecutive void-refusals streak at 2" \
  "2" "$(void_refusal_streaks "$log" | jq -r '.[0].count')"
assert_eq "...the run's own first_ts is the first failure's" \
  "2026-10-30T00:00:00Z" "$(void_refusal_streaks "$log" | jq -r '.[0].first_ts')"
assert_eq "...and is an escalation candidate at threshold 2" \
  "297" "$(void_refusal_escalation_candidates 2 "$log" | jq -r '.[0].item')"
assert_eq "...but not yet at threshold 3" \
  "[]" "$(void_refusal_escalation_candidates 3 "$log")"

# An intervening unblocked breaks the run: the next failure starts a fresh
# count of 1, not 2 — a different run, not a continuation.
cat > "$log" <<'EOF'
{"ts":"2026-10-30T00:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"5","detail":"void refused (x). reason"}
{"ts":"2026-10-31T00:00:00Z","event":"unblocked","repo":"o/r","item":"5"}
{"ts":"2026-11-01T00:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"5","detail":"void refused (x). reason"}
EOF
assert_eq "an intervening unblocked breaks the run" \
  "1" "$(void_refusal_streaks "$log" | jq -r '.[0].count')"
assert_eq "...so the run's first_ts is the post-unblock failure's" \
  "2026-11-01T00:00:00Z" "$(void_refusal_streaks "$log" | jq -r '.[0].first_ts')"

# An intervening item-void breaks the run the identical way.
cat > "$log" <<'EOF'
{"ts":"2026-10-30T00:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"5","detail":"void refused (x). reason"}
{"ts":"2026-10-31T00:00:00Z","event":"item-void","repo":"o/r","item":"5","detail":"a human corroborated it directly"}
{"ts":"2026-11-01T00:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"5","detail":"void refused (x). reason"}
EOF
assert_eq "an intervening item-void breaks the run too" \
  "1" "$(void_refusal_streaks "$log" | jq -r '.[0].count')"

# A repo-less clearing event breaks the run in every repo, the same rule
# LATEST_UNRESOLVED_JQ already applies to blocked/void — and the only rule
# under which requirement 34p's own escape hatch works at all: the
# Co-Ordinator's own `unblocked` report carries a bare item id and no repo
# (`log_unblocked_items`, lib/candidate-select.sh), and so does a human's
# hand-appended one (requirements 34, 34c).
cat > "$log" <<'EOF'
{"ts":"2026-10-30T00:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"5","detail":"void refused (x). reason"}
{"ts":"2026-10-31T00:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"5","detail":"void refused (x). reason"}
{"ts":"2026-11-01T00:00:00Z","event":"unblocked","item":"5"}
EOF
assert_eq "a repo-less unblocked breaks the repo-scoped run it was written to clear" \
  "[]" "$(void_refusal_streaks "$log")"
assert_eq "...so the item is no longer an escalation candidate" \
  "[]" "$(void_refusal_escalation_candidates 2 "$log")"

cat > "$log" <<'EOF'
{"ts":"2026-10-30T00:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"5","detail":"void refused (x). reason"}
{"ts":"2026-10-31T00:00:00Z","event":"item-void","item":"5","detail":"a human corroborated it by hand"}
{"ts":"2026-11-01T00:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"5","detail":"void refused (x). reason"}
EOF
assert_eq "a repo-less item-void breaks it the identical way, and a later failure starts a fresh run" \
  "1" "$(void_refusal_streaks "$log" | jq -r '.[0].count')"
assert_eq "...whose first_ts is the post-clear failure's" \
  "2026-11-01T00:00:00Z" "$(void_refusal_streaks "$log" | jq -r '.[0].first_ts')"

# A clear that predates every failure in the log clears nothing: the run
# after it is a run, not a suppressed one.
cat > "$log" <<'EOF'
{"ts":"2026-10-29T00:00:00Z","event":"unblocked","item":"5"}
{"ts":"2026-10-30T00:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"5","detail":"void refused (x). reason"}
{"ts":"2026-10-31T00:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"5","detail":"void refused (x). reason"}
EOF
assert_eq "a clear predating every failure suppresses no run" \
  "2" "$(void_refusal_escalation_candidates 2 "$log" | jq -r '.[0].count')"

# An ordinary (non-void-refusal) attempt-failed never joins a run: a red
# check or an unmerged dependency must keep its ordinary re-check, unaffected
# by this circuit breaker.
cat > "$log" <<'EOF'
{"ts":"2026-10-30T00:00:00Z","event":"attempt-failed","stage":"coordinator","repo":"o/r","item":"6","detail":"dependency unmerged"}
{"ts":"2026-11-01T00:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"6","detail":"void refused (x). reason"}
EOF
assert_eq "an ordinary failure does not join a void-refusal run" \
  "1" "$(void_refusal_streaks "$log" | jq -r '.[0].count')"

# An item id is only unique within its repo, the same discipline blocked_items
# already observes above.
cat > "$log" <<'EOF'
{"ts":"2026-10-30T00:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/a","item":"9","detail":"void refused (x). reason"}
{"ts":"2026-11-01T00:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/a","item":"9","detail":"void refused (x). reason"}
{"ts":"2026-10-30T00:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/b","item":"9","detail":"void refused (x). reason"}
EOF
assert_eq "a repo+item pair counts independently of the same id in another repo" \
  "1" "$(void_refusal_escalation_candidates 2 "$log" | jq 'length')"
assert_eq "...naming the right repo" \
  "o/a" "$(void_refusal_escalation_candidates 2 "$log" | jq -r '.[0].repo')"

# The slug-rename alias map (issue #2064/#2359), the same convention
# blocked_items/void_items already observe above.
cat > "$log" <<'EOF'
{"ts":"2026-10-30T00:00:00Z","event":"attempt-failed","stage":"implementer","repo":"old/slug","item":"9","detail":"void refused (x). reason"}
{"ts":"2026-11-01T00:00:00Z","event":"attempt-failed","stage":"implementer","repo":"new/slug","item":"9","detail":"void refused (x). reason"}
EOF
assert_eq "an aliased repo-rename joins the same run" \
  "2" "$(void_refusal_streaks "$log" '{"old/slug":"new/slug"}' | jq -r '.[0].count')"
assert_eq "...and is reported under the current slug" \
  "new/slug" "$(void_refusal_streaks "$log" '{"old/slug":"new/slug"}' | jq -r '.[0].repo')"

assert_eq "a threshold of 0 is the off switch" "[]" \
  "$(void_refusal_escalation_candidates 0 "$log")"
assert_eq "a non-numeric threshold is also the off switch" "[]" \
  "$(void_refusal_escalation_candidates not-a-number "$log")"

# --- compute_band_eligibility's own enabler_assignee gate (issue #2806) ---
# `void_refusal_escalated_json` is computed inside `compute_band_eligibility`
# (lib/eligibility.sh) behind the identical
# `[[ -n "$enabler_assignee" && -s "$union_log" ]]` gate agent-cycle.sh's
# 1b-v escalation filer already uses, so exclusion and the escalation issue
# that is meant to end it stay paired: with no enabler_assignee configured,
# a run already at threshold is offered for the ordinary re-check instead of
# being excluded from every band with no human ever asked about it.
cat > "$log" <<'EOF'
{"ts":"2026-10-30T00:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/a","item":"297","detail":"void refused (x). reason"}
{"ts":"2026-11-01T00:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/a","item":"297","detail":"void refused (x). reason"}
EOF
# The oversized write-back fixtures below (requirement 4g, issue #2876) are
# built here, outside the subshell, so the subshell that actually exercises
# `compute_band_eligibility` is the one and only place in this file that
# sources lib/candidate-select.sh and lib/eligibility.sh together — sourcing
# that pair from two separate `(...)` groups in the same file is what made
# `shellcheck -x` misattribute the *earlier* group's own globals as
# subshell-local (SC2030) once a second group existed to confuse it with.
#
# Before the fix, both the `tech_debt`/`issues` (and every sibling band's)
# write-back delivered the filtered band to `jq` via `--argjson` — an argv
# argument, capped at MAX_ARG_STRLEN (131072 bytes). A filtered band past that
# cap failed `jq` silently (`execve`'s own "Argument list too long"), and the
# `|| printf '%s' "$ordered_repos_json"` fallback then kept the *unfiltered*
# aggregate with nothing logged — so a void, a stale-blocked, or a
# 34p-escalated item survived straight back into the band this cycle's
# Co-Ordinator or Enabler could select from. Builds one `tech_debt` filler
# array and one `issues` filler array, each large enough on its own that the
# *filtered* result (not just the input) is still past the cap, then proves a
# void entry, a blocked-without-fresh-evidence entry, and a 34p-escalated
# entry are all absent afterwards — every one of the three exclusion shapes
# `exclude_blocked_or_void_items`/`exclude_blocked_or_void_issues` apply, for
# both bands the scope of #2876 names.
#
# Built in one jq invocation apiece, with the filler range generated inline
# rather than assembled via --argjson: a 2000-entry filler array is itself
# already past MAX_ARG_STRLEN, so passing it through argv to build on top of
# it would hit the identical silent failure this fixture exists to catch,
# only one step earlier, in the test's own setup.
big_td_fixture="$(jq -nc '
  [range(2000) | {ref: ("td-filler-" + (. | tostring)), title: ("filler " + ("x" * 80))}]
  + [{ref: "void-me-td"}, {ref: "escalated-me-td"}]')"
big_iss_fixture="$(jq -nc '
  [range(2000) | {ref: ("iss-filler-" + (. | tostring)), title: ("filler " + ("x" * 80)),
                  updated_at: "2026-01-01T00:00:00Z"}]
  + [{ref: "void-me-iss", updated_at: "2026-01-01T00:00:00Z"},
     {ref: "blocked-me-iss", updated_at: "2025-12-01T00:00:00Z"},
     {ref: "escalated-me-iss", updated_at: "2026-01-01T00:00:00Z"}]')"
iss_blocked='[{"repo":"o/a","item":"blocked-me-iss","ts":"2026-01-02T00:00:00Z"}]'
td_void='[{"item":"void-me-td"}]'
iss_void='[{"item":"void-me-iss"}]'

cat > "$tmp_dir/escalated-refusals-log.jsonl" <<'EOF'
{"ts":"2026-10-30T00:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/a","item":"escalated-me-td","detail":"void refused (x). reason"}
{"ts":"2026-10-31T00:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/a","item":"escalated-me-td","detail":"void refused (x). reason"}
{"ts":"2026-10-30T00:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/a","item":"escalated-me-iss","detail":"void refused (x). reason"}
{"ts":"2026-10-31T00:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/a","item":"escalated-me-iss","detail":"void refused (x). reason"}
EOF

cve_void='[{"item":"52"}]'
cve_escalated='[{"repo":"o/r","item":"53"}]'

(
  # shellcheck source=lib/candidate-select.sh
  . "$SCRIPT_DIR/lib/candidate-select.sh"
  # shellcheck source=lib/eligibility.sh
  . "$SCRIPT_DIR/lib/eligibility.sh"
  # shellcheck disable=SC2317
  guard_warn() { :; }

  # shellcheck disable=SC2034  # read by compute_band_eligibility, eval'd below
  union_log="$log" repo_slug_aliases_json='{}' blocked_json='[]' void_json='[]'

  # shellcheck disable=SC2034
  ordered_repos_json='[{"slug":"o/a","tech_debt":[{"ref":"297"}],"issues":[]}]'
  enabler_assignee=""
  compute_band_eligibility
  printf '%s' "$ordered_repos_json" > "$tmp_dir/band-eligibility-unset.json"

  # shellcheck disable=SC2034
  ordered_repos_json='[{"slug":"o/a","tech_debt":[{"ref":"297"}],"issues":[]}]'
  enabler_assignee="maintainer"
  compute_band_eligibility
  printf '%s' "$ordered_repos_json" > "$tmp_dir/band-eligibility-set.json"

  # --- compute_band_eligibility's write-back survives a filtered band past
  # --- MAX_ARG_STRLEN (requirement 4g, issue #2876), continued ------------
  # The fixtures really do exceed the cap even after filtering (not just
  # before) — the fact the old `--argjson` delivery actually tripped over,
  # and the reason a filtered-but-still-small band would never have caught
  # this.
  jq -ne --arg n "$(exclude_blocked_or_void_items "$big_td_fixture" "o/a" '[]' "$td_void" | wc -c)" \
    '($n | tonumber) > 131072' > "$tmp_dir/band-write-back-td-oversized.flag" 2>/dev/null \
    || printf 'false' > "$tmp_dir/band-write-back-td-oversized.flag"
  jq -ne --arg n "$(exclude_blocked_or_void_issues "$big_iss_fixture" "o/a" "$iss_blocked" "$iss_void" | wc -c)" \
    '($n | tonumber) > 131072' > "$tmp_dir/band-write-back-iss-oversized.flag" 2>/dev/null \
    || printf 'false' > "$tmp_dir/band-write-back-iss-oversized.flag"

  # shellcheck disable=SC2317
  guard_warn() { printf '%s\t%s\n' "$1" "$2" >> "$tmp_dir/band-write-back-guard-warn.log"; }
  union_log="$tmp_dir/escalated-refusals-log.jsonl"
  blocked_json="$iss_blocked" void_json="$(jq -nc --argjson a "$td_void" --argjson b "$iss_void" '$a + $b')"
  enabler_assignee="maintainer"

  # $big_td_fixture/$big_iss_fixture on stdin, not --argjson, for the same
  # reason their own construction above avoided it.
  ordered_repos_json="$(jq -nc \
    'input as $td | input as $iss | [{slug: "o/a", tech_debt: $td, issues: $iss}]' \
    <<<"$(printf '%s\n' "$big_td_fixture" "$big_iss_fixture")")"
  : > "$tmp_dir/band-write-back-guard-warn.log"
  compute_band_eligibility
  printf '%s' "$ordered_repos_json" > "$tmp_dir/band-write-back-oversized.json"

  # --- a write-back failure survives the caller, not just the statement ---
  # (agent-ops#2985 review, PR #2985). Before the fix, `[[ -n "$x_write" ]]
  # && ordered_repos_json="$x_write"` was the final statement of
  # apply_blocked_void_band_exclusions (the issues loop's `iss_write`) and of
  # compute_band_eligibility's own `refiner_model` branch (the decision_band
  # loop's `db_write`) — so a write-back failure there returned 1 out of the
  # *function*, not just the `&&`, and under agent-cycle.sh's
  # `set -euo pipefail` that would have aborted the whole cycle. Each case
  # below forces the exact write-back jq program to fail (never the real
  # MAX_ARG_STRLEN fixtures above — that failure mode is covered; this one
  # needs a failure the old code could not already have survived some other
  # way) inside a nested `set -e` subshell standing in for agent-cycle.sh's
  # own, then asserts: the forced failure is logged, the prior aggregate for
  # that band is kept unchanged, and the subshell itself exits 0 — proof the
  # caller survived, not just that the loop iteration did.
  wb_force_fail_pattern=''
  # shellcheck disable=SC2317  # invoked indirectly via the jq() override below
  jq_force_fail() {
    if [[ -n "$wb_force_fail_pattern" && "$*" == *"$wb_force_fail_pattern"* ]]; then
      return 1
    fi
    command jq "$@"
  }
  # shellcheck disable=SC2317
  jq() { jq_force_fail "$@"; }
  # shellcheck disable=SC2317
  guard_warn() { printf '%s\t%s\n' "$1" "$2" >> "$tmp_dir/band-write-back-forced-fail-guard-warn.log"; }
  : > "$tmp_dir/band-write-back-forced-fail-guard-warn.log"

  # issues band: iss_write, apply_blocked_void_band_exclusions's own tail.
  # shellcheck disable=SC2016  # the literal jq program text, matched verbatim
  wb_force_fail_pattern='input as $repos | input as $iss | $repos | map(if .slug == $r then .issues = $iss else . end)'
  (
    set -e
    ordered_repos_json='[{"slug":"o/wb","issues":[{"ref":"keep-me"}]}]'
    blocked_json='[]' void_json='[]' void_refusal_escalated_json='[]'
    apply_blocked_void_band_exclusions
    printf '%s' "$ordered_repos_json" > "$tmp_dir/band-write-back-forced-fail-iss.json"
  )
  printf '%s' "$?" > "$tmp_dir/band-write-back-forced-fail-iss.rc"

  # eligibility_band: eb_write — not itself at a function tail (the issues
  # loop follows it), but fixed identically so the three sites do not differ
  # by accident of position; still asserted here so a future reordering
  # cannot silently undo that.
  # shellcheck disable=SC2016  # the literal jq program text, matched verbatim
  wb_force_fail_pattern='input as $repos | input as $v | $repos | map(if .slug == $r then .[$f] = $v else . end)'
  (
    set -e
    ordered_repos_json='[{"slug":"o/wb","tech_debt":[{"ref":"keep-me"}]}]'
    blocked_json='[]' void_json='[]' void_refusal_escalated_json='[]'
    apply_blocked_void_band_exclusions
    printf '%s' "$ordered_repos_json" > "$tmp_dir/band-write-back-forced-fail-eb.json"
  )
  printf '%s' "$?" > "$tmp_dir/band-write-back-forced-fail-eb.rc"

  # decision_band: db_write, compute_band_eligibility's own refiner_model
  # tail. Populating `tech_debt` (not, say, `findings`) matters here: the
  # decision_band for-loop walks a fixed band order ending in `tech_debt`,
  # and a `while` loop that iterates zero times (an unpopulated band) exits
  # 0 regardless of what an earlier band's iteration left behind — so a
  # failure on any band but the list's last would be silently diluted by
  # every subsequent empty band resetting the for-loop's own exit status
  # back to 0 before the function ends, hiding the exact regression this
  # case exists to catch.
  (
    set -e
    ordered_repos_json='[{"slug":"o/wb","tech_debt":[{"ref":"keep-me"}]}]'
    blocked_json='[]' void_json='[]' void_refusal_escalated_json='[]'
    refinement_policy_json='[]' refiner_model="some-model" enabler_assignee=""
    compute_band_eligibility
    printf '%s' "$ordered_repos_json" > "$tmp_dir/band-write-back-forced-fail-db.json"
  )
  printf '%s' "$?" > "$tmp_dir/band-write-back-forced-fail-db.rc"
  unset -f jq

  # --- candidate_void_or_escalated (requirement 4g's selection-side
  # --- backstop, issue #2876): refuses a composed candidate still in the
  # --- void or 34p set, whatever let it reach selection -------------------
  candidate_void_or_escalated "o/r" "52" "$cve_void" "$cve_escalated" \
    && printf 'true' > "$tmp_dir/cve-void-fleet-wide.flag" \
    || printf 'false' > "$tmp_dir/cve-void-fleet-wide.flag"
  candidate_void_or_escalated "o/r" "53" "$cve_void" "$cve_escalated" \
    && printf 'true' > "$tmp_dir/cve-escalated-repo-scoped.flag" \
    || printf 'false' > "$tmp_dir/cve-escalated-repo-scoped.flag"
  candidate_void_or_escalated "o/other" "53" "$cve_void" "$cve_escalated" \
    && printf 'true' > "$tmp_dir/cve-escalated-other-repo.flag" \
    || printf 'false' > "$tmp_dir/cve-escalated-other-repo.flag"
  candidate_void_or_escalated "o/r" "54" "$cve_void" "$cve_escalated" \
    && printf 'true' > "$tmp_dir/cve-neither.flag" \
    || printf 'false' > "$tmp_dir/cve-neither.flag"
  candidate_void_or_escalated "o/r" "54" 'not json' 'also not json' \
    && printf 'true' > "$tmp_dir/cve-malformed.flag" \
    || printf 'false' > "$tmp_dir/cve-malformed.flag"
)
assert_eq "with no enabler_assignee configured, a run at threshold is not excluded from a band" \
  '["297"]' "$(jq -c '[.[] | select(.slug == "o/a") | .tech_debt[].ref]' "$tmp_dir/band-eligibility-unset.json")"
assert_eq "...but with enabler_assignee configured, the identical run is excluded" \
  '[]' "$(jq -c '[.[] | select(.slug == "o/a") | .tech_debt[].ref]' "$tmp_dir/band-eligibility-set.json")"

assert_eq "the tech_debt fixture's filtered result is still past MAX_ARG_STRLEN" "true" \
  "$(cat "$tmp_dir/band-write-back-td-oversized.flag")"
assert_eq "the issues fixture's filtered result is still past MAX_ARG_STRLEN" "true" \
  "$(cat "$tmp_dir/band-write-back-iss-oversized.flag")"
assert_eq "no write-back failure was logged for the oversized fixtures" "" \
  "$(cat "$tmp_dir/band-write-back-guard-warn.log" 2>/dev/null)"
assert_eq "the oversized tech_debt band keeps every filler entry" "2000" \
  "$(jq '[.[] | select(.slug == "o/a") | .tech_debt[] | select(.ref | startswith("td-filler-"))] | length' \
     "$tmp_dir/band-write-back-oversized.json")"
assert_eq "...and drops the void entry" "false" \
  "$(jq '[.[] | select(.slug == "o/a") | .tech_debt[].ref] | any(. == "void-me-td")' \
     "$tmp_dir/band-write-back-oversized.json")"
assert_eq "...and drops the 34p-escalated entry" "false" \
  "$(jq '[.[] | select(.slug == "o/a") | .tech_debt[].ref] | any(. == "escalated-me-td")' \
     "$tmp_dir/band-write-back-oversized.json")"
assert_eq "the oversized issues band keeps every filler entry" "2000" \
  "$(jq '[.[] | select(.slug == "o/a") | .issues[] | select(.ref | startswith("iss-filler-"))] | length' \
     "$tmp_dir/band-write-back-oversized.json")"
assert_eq "...and drops the void entry" "false" \
  "$(jq '[.[] | select(.slug == "o/a") | .issues[].ref] | any(. == "void-me-iss")' \
     "$tmp_dir/band-write-back-oversized.json")"
assert_eq "...and drops the blocked entry with no fresh evidence" "false" \
  "$(jq '[.[] | select(.slug == "o/a") | .issues[].ref] | any(. == "blocked-me-iss")' \
     "$tmp_dir/band-write-back-oversized.json")"
assert_eq "...and drops the 34p-escalated entry" "false" \
  "$(jq '[.[] | select(.slug == "o/a") | .issues[].ref] | any(. == "escalated-me-iss")' \
     "$tmp_dir/band-write-back-oversized.json")"

assert_eq "a forced iss_write failure is logged" "iss_write:o/wb" \
  "$(cut -f1 "$tmp_dir/band-write-back-forced-fail-guard-warn.log" | grep '^iss_write:' | head -1)"
assert_eq "...keeps the unchanged prior issues aggregate" '["keep-me"]' \
  "$(jq -c '[.[] | select(.slug == "o/wb") | .issues[].ref]' "$tmp_dir/band-write-back-forced-fail-iss.json")"
assert_eq "...and the caller survives under set -e" "0" \
  "$(cat "$tmp_dir/band-write-back-forced-fail-iss.rc")"

assert_eq "a forced eb_write failure is logged" "eb_write:o/wb:tech_debt" \
  "$(cut -f1 "$tmp_dir/band-write-back-forced-fail-guard-warn.log" | grep '^eb_write:' | head -1)"
assert_eq "...keeps the unchanged prior tech_debt aggregate" '["keep-me"]' \
  "$(jq -c '[.[] | select(.slug == "o/wb") | .tech_debt[].ref]' "$tmp_dir/band-write-back-forced-fail-eb.json")"
assert_eq "...and the caller survives under set -e" "0" \
  "$(cat "$tmp_dir/band-write-back-forced-fail-eb.rc")"

assert_eq "a forced db_write failure is logged" "db_write:o/wb:tech_debt" \
  "$(cut -f1 "$tmp_dir/band-write-back-forced-fail-guard-warn.log" | grep '^db_write:' | head -1)"
assert_eq "...keeps the unchanged prior tech_debt aggregate" '["keep-me"]' \
  "$(jq -c '[.[] | select(.slug == "o/wb") | .tech_debt[].ref]' "$tmp_dir/band-write-back-forced-fail-db.json")"
assert_eq "...and the caller survives under set -e" "0" \
  "$(cat "$tmp_dir/band-write-back-forced-fail-db.rc")"

assert_eq "a void item (fleet-wide entry) is refused" "true" "$(cat "$tmp_dir/cve-void-fleet-wide.flag")"
assert_eq "a 34p-escalated item (repo-scoped entry) is refused" "true" \
  "$(cat "$tmp_dir/cve-escalated-repo-scoped.flag")"
assert_eq "an escalated entry scoped to another repo must not match" "false" \
  "$(cat "$tmp_dir/cve-escalated-other-repo.flag")"
assert_eq "an item in neither set is not refused" "false" "$(cat "$tmp_dir/cve-neither.flag")"
assert_eq "malformed void/escalated input fails open (not refused)" "false" \
  "$(cat "$tmp_dir/cve-malformed.flag")"

# --- …and the claim loop's wiring of it (requirement 17a) ------------------
# Pinned against the library source, the way test/refinement-traceability.
# test.sh pins requirement 17f's own counter: driving the whole claim loop
# here would need a live GitHub and a won claim, and what matters is the one
# thing a reader cannot see from `candidate_void_or_escalated` alone — that
# its refusals are counted apart from the pre-claimed ones, so the stand-down
# ladder names them. Folding them into `claim_skips` instead made a cycle
# that refused its own void work report `pre-claimed`, which
# `node_time_state_for_cause` translates to `peer-claimed` — a peer holding
# an item no peer had ever seen, and the opposite of the signal the band
# write-back's own failure is supposed to raise.
coordinator_phase_lib="$SCRIPT_DIR/lib/coordinator-phase.sh"
cve_loop_src="$(sed -n '/^  if candidate_void_or_escalated /,/^  fi$/p' "$coordinator_phase_lib")"
assert_eq "the claim loop counts a void/escalated refusal as void_skips, not claim_skips" "yes" \
  "$(# shellcheck disable=SC2016  # the literal source text is what is being matched
     [[ "$cve_loop_src" == *'void_skips=$(( void_skips + 1 ))'* \
       && "$cve_loop_src" != *'claim_skips=$(( claim_skips + 1 ))'* ]] && echo yes || echo no)"
assert_eq "...and logs the refusal under its own claim-skipped cause" "yes" \
  "$([[ "$cve_loop_src" == *'cause: "void-or-escalated"'* ]] && echo yes || echo no)"
assert_eq "a void/escalated stand-down has its own cause, never pre-claimed" "yes" \
  "$(grep -q 'standdown_cause="void-or-escalated"' "$coordinator_phase_lib" && echo yes || echo no)"
assert_eq "...decided by void_skips alone, ahead of the pre-claimed rung" "yes" \
  "$(sed -n '/claim_attempts == 0 \&\& void_skips > 0/,/claim_attempts == 0 \&\& claim_skips > 0/p' \
       "$coordinator_phase_lib" | grep -q 'standdown_cause="void-or-escalated"' && echo yes || echo no)"
assert_eq "...and the count reaches the stand-down event for a reader" "yes" \
  "$(# shellcheck disable=SC2016  # a literal jq variable reference, not a shell one
     grep -q 'void_skips: \$vs' "$coordinator_phase_lib" && echo yes || echo no)"
# The cause is an alias, not a nineteenth code — that it translates onto an
# existing canonical token is pinned in test/node-time-state.test.sh, beside
# the other three aliases.

# --- void_refusal_escalated_since (the escalation filer's own dedup) ---
cat > "$log" <<'EOF'
{"ts":"2026-11-02T06:00:00Z","event":"void-refusal-escalated","repo":"Poetic-Poems/poetic","item":"297"}
EOF
assert_eq "a run already escalated at or after its own first_ts dedups" \
  "0" "$(void_refusal_escalated_since "2026-10-30T00:00:00Z" "Poetic-Poems/poetic" "297" < "$log"; echo $?)"
assert_eq "a fresh run (first_ts after the old escalation) does not dedup" \
  "1" "$(void_refusal_escalated_since "2026-11-03T00:00:00Z" "Poetic-Poems/poetic" "297" < "$log"; echo $?)"
assert_eq "a different item is never matched by another item's escalation" \
  "1" "$(void_refusal_escalated_since "2026-10-30T00:00:00Z" "Poetic-Poems/poetic" "298" < "$log"; echo $?)"

# --- void_refusal_escalate (requirement 34p's action, lib/enabler.sh) --------
# Lifted the same way the exclude_blocked_or_void_* functions are below: a
# change to the real function is what this exercises. `create_escalation_
# issue` and `log_event` are stubbed so no network call is made and the
# escalation's own effect (what it logs, what body it composes) is what gets
# asserted.
extract_enabler_function() {  # extract_enabler_function <name>
  awk -v fn="$1" '
    $0 ~ ("^" fn "\\(\\) \\{") { on = 1 }
    on                          { print }
    on && /^}$/                 { exit }
  ' "$SCRIPT_DIR/lib/enabler.sh"
}
vre_fn_src="$(extract_enabler_function void_refusal_escalate)"
if [[ "$vre_fn_src" != *"void_refusal_escalate()"* ]]; then
  printf 'FAIL - could not extract void_refusal_escalate from lib/enabler.sh (renamed or moved?)\n'
  exit 1
fi

(
  # shellcheck disable=SC2034  # Read by the eval'd void_refusal_escalate below.
  cycle_dir="$tmp_dir/cycle"
  mkdir -p "$cycle_dir"
  # shellcheck disable=SC2034  # Read by the eval'd void_refusal_escalate below.
  union_log="$tmp_dir/nonexistent-union.jsonl"
  # shellcheck disable=SC2034  # Read by the eval'd void_refusal_escalate below.
  enabler_escalation_label="enabler-escalation"
  # shellcheck disable=SC2034  # Read by the eval'd void_refusal_escalate below.
  enabler_assignee="maintainer"
  # shellcheck disable=SC2317,SC2329  # invoked only by the real void_refusal_escalate, eval'd below.
  create_escalation_issue() {  # stub: record its own args, fabricate a result
    printf '%s\n' "$*" > "$tmp_dir/create_escalation_issue.argv"
    cat "$5" > "$tmp_dir/create_escalation_issue.body" 2>/dev/null || true
    printf '42\thttps://github.com/Poetic-Poems/poetic/issues/42'
  }
  # shellcheck disable=SC2317,SC2329  # invoked only by the real void_refusal_escalate, eval'd below.
  log_event() {  # stub: record what got logged
    printf '%s\t%s\n' "$1" "$2" >> "$tmp_dir/log_event.jsonl"
  }
  eval "$vre_fn_src"
  : > "$tmp_dir/log_event.jsonl"
  void_refusal_escalate '{"repo":"Poetic-Poems/poetic","item":"297","count":2,"first_ts":"2026-10-30T00:00:00Z","last_ts":"2026-11-01T19:25:18Z","detail":"void refused (not corroborated). The Implementer'"'"'s stated reason was: already done"}'
  exit 0
) >/dev/null 2>&1
assert_eq "void_refusal_escalate files via create_escalation_issue, labelled" \
  "1" "$(grep -c "enabler-escalation" "$tmp_dir/create_escalation_issue.argv" 2>/dev/null || echo 0)"
# shellcheck disable=SC2016  # The backtick is literal Markdown in the escalation body, not an expansion.
assert_eq "...naming the item ref in the body footer" \
  "1" "$(grep -c 'Item: `void-refusal:Poetic-Poems/poetic#297`' "$tmp_dir/create_escalation_issue.body" 2>/dev/null || echo 0)"
assert_eq "...quoting the most recent refusal's own detail" \
  "1" "$(grep -qF "not corroborated). The Implementer's stated reason was: already done" "$tmp_dir/create_escalation_issue.body" 2>/dev/null && echo 1 || echo 0)"
assert_eq "...naming the gotcha" \
  "1" "$(grep -c "Done-ness inferred from one channel" "$tmp_dir/create_escalation_issue.body" 2>/dev/null || echo 0)"
assert_eq "...and logs void-refusal-escalated with the issue it created" \
  "1" "$(grep -c 'void-refusal-escalated.*"issue_number":42' "$tmp_dir/log_event.jsonl" 2>/dev/null || echo 0)"
# A `---` directly under a paragraph line is a setext H2 underline in GFM, not
# a thematic break (setext takes precedence) — the line before it must be
# blank so the footer rule renders as a rule, not an oversized heading.
assert_eq "...and the footer rule is preceded by a blank line, not a setext heading" \
  "" \
  "$(sed -n "$(($(grep -n '^---$' "$tmp_dir/create_escalation_issue.body" | head -1 | cut -d: -f1) - 1))p" "$tmp_dir/create_escalation_issue.body" 2>/dev/null)"

# A run already escalated (its own first_ts covered by a void-refusal-escalated
# event on $union_log) costs no create_escalation_issue call at all.
(
  # shellcheck disable=SC2034  # Read by the eval'd void_refusal_escalate below.
  cycle_dir="$tmp_dir/cycle2"
  mkdir -p "$cycle_dir"
  union_log="$tmp_dir/already-escalated.jsonl"
  printf '{"ts":"2026-11-02T00:00:00Z","event":"void-refusal-escalated","repo":"Poetic-Poems/poetic","item":"297"}\n' > "$union_log"
  # shellcheck disable=SC2034  # Read by the eval'd void_refusal_escalate below, on the path this dedup never reaches.
  enabler_escalation_label="enabler-escalation"
  # shellcheck disable=SC2034  # Read by the eval'd void_refusal_escalate below, on the path this dedup never reaches.
  enabler_assignee="maintainer"
  # shellcheck disable=SC2317,SC2329  # invoked only by the real void_refusal_escalate, eval'd below — never reached once the dedup short-circuits.
  create_escalation_issue() { printf 'CALLED' > "$tmp_dir/create_escalation_issue.called"; printf '1\thttps://x'; }
  # shellcheck disable=SC2317,SC2329  # invoked only by the real void_refusal_escalate, eval'd below.
  log_event() { :; }
  eval "$vre_fn_src"
  rm -f "$tmp_dir/create_escalation_issue.called"
  void_refusal_escalate '{"repo":"Poetic-Poems/poetic","item":"297","count":2,"first_ts":"2026-10-30T00:00:00Z","last_ts":"2026-11-01T19:25:18Z","detail":"void refused (x)"}'
  exit 0
) >/dev/null 2>&1
assert_eq "an already-escalated run never calls create_escalation_issue again" \
  "0" "$([[ -f "$tmp_dir/create_escalation_issue.called" ]] && echo 1 || echo 0)"

# A project-review ref (issue #2938) gets a body that does not ask for a
# close, since a review ref is not a GitHub object — it asks for a
# hand-appended item-void instead, and the rest of the body (the item-ref
# footer, the quoted detail, the gotcha) is unchanged.
(
  # shellcheck disable=SC2034  # Read by the eval'd void_refusal_escalate below.
  cycle_dir="$tmp_dir/cycle3"
  mkdir -p "$cycle_dir"
  # shellcheck disable=SC2034  # Read by the eval'd void_refusal_escalate below.
  union_log="$tmp_dir/nonexistent-union2.jsonl"
  # shellcheck disable=SC2034  # Read by the eval'd void_refusal_escalate below.
  enabler_escalation_label="enabler-escalation"
  # shellcheck disable=SC2034  # Read by the eval'd void_refusal_escalate below.
  enabler_assignee="maintainer"
  # shellcheck disable=SC2317,SC2329  # invoked only by the real void_refusal_escalate, eval'd below.
  create_escalation_issue() {
    cat "$5" > "$tmp_dir/create_escalation_issue.review-body" 2>/dev/null || true
    printf '43\thttps://github.com/Poetic-Poems/poetic/issues/43'
  }
  # shellcheck disable=SC2317,SC2329  # invoked only by the real void_refusal_escalate, eval'd below.
  log_event() { :; }
  eval "$vre_fn_src"
  void_refusal_escalate '{"repo":"Poetic-Poems/poetic","item":"review-2026-10-21-R-05","count":6,"first_ts":"2026-10-21T13:36:15Z","last_ts":"2026-10-22T00:00:00Z","detail":"void refused (not corroborated). already done"}'
  exit 0
) >/dev/null 2>&1
assert_eq "a review-ref escalation's body never asks for a close" \
  "0" "$(grep -c "close it directly" "$tmp_dir/create_escalation_issue.review-body" 2>/dev/null)"
assert_eq "...and asks for a hand-appended item-void instead" \
  "1" "$(grep -c "append an \`item-void\` event" "$tmp_dir/create_escalation_issue.review-body" 2>/dev/null || echo 0)"
# shellcheck disable=SC2016  # The backtick is literal Markdown in the escalation body, not an expansion.
assert_eq "...still naming the item ref in the body footer" \
  "1" "$(grep -c 'Item: `void-refusal:Poetic-Poems/poetic#review-2026-10-21-R-05`' "$tmp_dir/create_escalation_issue.review-body" 2>/dev/null || echo 0)"
assert_eq "...still naming the gotcha" \
  "1" "$(grep -c "Done-ness inferred from one channel" "$tmp_dir/create_escalation_issue.review-body" 2>/dev/null || echo 0)"
assert_eq "...and the footer rule is preceded by a blank line, not a setext heading" \
  "" \
  "$(sed -n "$(($(grep -n '^---$' "$tmp_dir/create_escalation_issue.review-body" | head -1 | cut -d: -f1) - 1))p" "$tmp_dir/create_escalation_issue.review-body" 2>/dev/null)"

# --- void_refusal_escalation_fileable (requirement 34p's filing gate, lib/enabler.sh, issue #2938) ---
# Lifted and eval'd the same way void_refusal_escalate is above — the real
# function (plus `void_review_plan_actioned`, already sourced at the top of
# this file) is what each case below exercises.
vrf_fn_src="$(extract_enabler_function void_refusal_escalation_fileable)"
if [[ "$vrf_fn_src" != *"void_refusal_escalation_fileable()"* ]]; then
  printf 'FAIL - could not extract void_refusal_escalation_fileable from lib/enabler.sh (renamed or moved?)\n'
  exit 1
fi
eval "$vrf_fn_src"

assert_eq "an item already void on the log is dropped from the fileable set" \
  '[]' \
  "$(void_refusal_escalation_fileable \
      '[{"repo":"Poetic-Poems/poetic","item":"review-2026-10-21-R-05","count":6}]' \
      '[{"repo":"Poetic-Poems/poetic","item":"review-2026-10-21-R-05","ts":"2026-10-21T05:21:24Z"}]' \
      '{}')"

assert_eq "a repo-less void entry drops the candidate in every repo (requirement 34c)" \
  '[]' \
  "$(void_refusal_escalation_fileable \
      '[{"repo":"Poetic-Poems/poetic-fiddle","item":"review-2026-08-08-R-02","count":3}]' \
      '[{"item":"review-2026-08-08-R-02","ts":"2026-09-29T00:00:00Z"}]' \
      '{}')"

assert_eq "a review ref whose folder has been superseded is dropped, even with no void entry at all" \
  '[]' \
  "$(void_refusal_escalation_fileable \
      '[{"repo":"Poetic-Poems/poetic","item":"review-2026-09-21-R-01","count":2}]' \
      '[]' \
      '{"Poetic-Poems/poetic":"2026-10-28"}')"

assert_eq "a review ref whose folder is still current, with no void, is kept" \
  '[{"repo":"Poetic-Poems/poetic","item":"review-2026-10-28-R-01","count":2}]' \
  "$(void_refusal_escalation_fileable \
      '[{"repo":"Poetic-Poems/poetic","item":"review-2026-10-28-R-01","count":2}]' \
      '[]' \
      '{"Poetic-Poems/poetic":"2026-10-28"}')"

assert_eq "a plain issue number with no void entry is kept (unchanged behaviour)" \
  '[{"repo":"Poetic-Poems/poetic","item":"297","count":2}]' \
  "$(void_refusal_escalation_fileable \
      '[{"repo":"Poetic-Poems/poetic","item":"297","count":2}]' \
      '[]' \
      '{}')"

# Replays the shape of issue #2938's own motivating incident: nine
# already-void review refs across two repos, each with a fresh void-refusal
# run that reached the escalation threshold. The requirement 34p exclusion
# (void_refusal_escalation_candidates, unchanged above) still covers every
# one of them; the fileable set files none.
nine_candidates='[
  {"repo":"Poetic-Poems/poetic","item":"review-2026-09-21-R-01","count":2},
  {"repo":"Poetic-Poems/poetic","item":"review-2026-09-21-R-02","count":2},
  {"repo":"Poetic-Poems/poetic","item":"review-2026-09-21-R-03","count":2},
  {"repo":"Poetic-Poems/poetic","item":"review-2026-09-21-R-04","count":2},
  {"repo":"Poetic-Poems/poetic","item":"review-2026-10-21-R-05","count":6},
  {"repo":"Poetic-Poems/poetic","item":"review-2026-09-21-R-06","count":2},
  {"repo":"Poetic-Poems/poetic","item":"review-2026-09-21-R-07","count":2},
  {"repo":"Poetic-Poems/poetic-fiddle","item":"review-2026-08-08-R-02","count":3},
  {"repo":"Poetic-Poems/poetic-fiddle","item":"review-2026-09-28-R-01","count":2}
]'
nine_void='[
  {"repo":"Poetic-Poems/poetic","item":"review-2026-09-21-R-01","ts":"2026-10-20T00:00:00Z"},
  {"repo":"Poetic-Poems/poetic","item":"review-2026-09-21-R-02","ts":"2026-10-20T00:00:00Z"},
  {"repo":"Poetic-Poems/poetic","item":"review-2026-09-21-R-03","ts":"2026-10-20T00:00:00Z"},
  {"repo":"Poetic-Poems/poetic","item":"review-2026-09-21-R-04","ts":"2026-10-20T00:00:00Z"},
  {"repo":"Poetic-Poems/poetic","item":"review-2026-10-21-R-05","ts":"2026-10-21T05:21:24Z"},
  {"repo":"Poetic-Poems/poetic","item":"review-2026-09-21-R-06","ts":"2026-10-20T00:00:00Z"},
  {"repo":"Poetic-Poems/poetic","item":"review-2026-09-21-R-07","ts":"2026-10-20T00:00:00Z"},
  {"repo":"Poetic-Poems/poetic-fiddle","item":"review-2026-08-08-R-02","ts":"2026-09-20T00:00:00Z"},
  {"repo":"Poetic-Poems/poetic-fiddle","item":"review-2026-09-28-R-01","ts":"2026-10-20T00:00:00Z"}
]'
assert_eq "all nine already-void refs are dropped from the fileable set" \
  "0" "$(void_refusal_escalation_fileable "$nine_candidates" "$nine_void" '{}' | jq 'length')"

# ...and the same nine, replayed off a union log rather than as a hand-written
# fixture, so both halves of the item's own first acceptance criterion are
# asserted against the real readers: each ref carries an accepted `item-void`
# and then a fresh run of void-refused `attempt-failed` events that reaches
# the threshold — exactly the shape cycle 20261103T212216Z-poetic-2-1752
# filed nine escalations from. `void_refusal_escalation_candidates` must
# still name every one (the requirement 34p exclusion the Co-Ordinator and
# the Enabler both read is deliberately not narrowed), while the filing gate
# computed from `void_items`'s own reading of that same log files none.
: > "$log"
while IFS= read -r nine_entry; do
  [[ -n "$nine_entry" ]] || continue
  nine_repo="$(jq -r '.repo' <<<"$nine_entry")"
  nine_item="$(jq -r '.item' <<<"$nine_entry")"
  {
    jq -cn --arg r "$nine_repo" --arg i "$nine_item" \
      '{ts:"2026-10-21T05:21:24Z",event:"item-void",stage:"enabler",repo:$r,item:$i,detail:"already done",evidence:"abc123"}'
    jq -cn --arg r "$nine_repo" --arg i "$nine_item" \
      '{ts:"2026-11-03T13:36:15Z",event:"attempt-failed",stage:"implementer",repo:$r,item:$i,detail:"void refused (not corroborated: ...). already done"}'
    jq -cn --arg r "$nine_repo" --arg i "$nine_item" \
      '{ts:"2026-11-03T21:22:16Z",event:"attempt-failed",stage:"implementer",repo:$r,item:$i,detail:"void refused (not corroborated: ...). already done"}'
  } >> "$log"
done < <(jq -c '.[]' <<<"$nine_candidates")
assert_eq "the requirement 34p exclusion still covers all nine refs" \
  "9" "$(void_refusal_escalation_candidates 2 "$log" | jq 'length')"
assert_eq "...while the filing gate, read off the same log, files none of them" \
  "0" "$(void_refusal_escalation_fileable \
          "$(void_refusal_escalation_candidates 2 "$log")" \
          "$(void_items "$log")" '{}' | jq 'length')"

# --- void_refusal_review_current_map (requirement 34p's filing gate's own
# live read, lib/enabler.sh, issue #2938) ---
# `_repo_order_default_branch`, `config_repository_review_repos` and
# `gather_review_current` are stubbed so no network call is made — the
# function's own plumbing (which repos it asks, what it does with the
# answer) is what gets asserted, not any one of theirs.
vrcm_fn_src="$(extract_enabler_function void_refusal_review_current_map)"
if [[ "$vrcm_fn_src" != *"void_refusal_review_current_map()"* ]]; then
  printf 'FAIL - could not extract void_refusal_review_current_map from lib/enabler.sh (renamed or moved?)\n'
  exit 1
fi
(
  # shellcheck disable=SC2034  # Read by the eval'd void_refusal_review_current_map below.
  DEFAULTED_CONFIG='{}'
  # shellcheck disable=SC2034  # Read by the eval'd void_refusal_review_current_map below.
  REPORT_DIRECTORY_DEFAULT="reports/%Y-%m-%d"
  # shellcheck disable=SC2317,SC2329  # invoked only by the real void_refusal_review_current_map, eval'd below.
  _repo_order_default_branch() { printf '%s\n' "$*" >> "$tmp_dir/vrcm.repos"; printf 'main\t2026-01-01T00:00:00Z'; }
  # shellcheck disable=SC2317,SC2329  # invoked only by the real void_refusal_review_current_map, eval'd below.
  config_repository_review_repos() { printf '[]'; }
  # shellcheck disable=SC2317,SC2329  # invoked only by the real void_refusal_review_current_map, eval'd below.
  gather_review_current() { printf '{"ok":true,"date":"2026-10-28"}'; }
  eval "$vrcm_fn_src"
  : > "$tmp_dir/vrcm.repos"
  void_refusal_review_current_map \
    '[{"repo":"Poetic-Poems/poetic","item":"review-2026-09-21-R-01","count":2},{"repo":"Poetic-Poems/poetic","item":"297","count":2}]' \
    > "$tmp_dir/vrcm.out"
  exit 0
) >/dev/null 2>&1
assert_eq "only the repo with a review-ref candidate is asked for its default branch" \
  "1" "$(sort -u "$tmp_dir/vrcm.repos" 2>/dev/null | wc -l | tr -d ' ')"
assert_eq "...and the map carries that repo's own current date" \
  '{"Poetic-Poems/poetic":"2026-10-28"}' "$(cat "$tmp_dir/vrcm.out" 2>/dev/null)"

# --- void_object_closed_items (requirement 34k) ---

assert_eq "missing log yields no closed-void items" "[]" \
  "$(void_object_closed_items "$tmp_dir/nonexistent.jsonl")"

: > "$log"
assert_eq "empty log yields no closed-void items" "[]" "$(void_object_closed_items "$log")"

cat > "$log" <<'EOF'
{"ts":"2026-08-08T09:00:00Z","event":"void-object-closed","repo":"o/r","item":"198","kind":"issue","closed_by":"sweep"}
EOF
assert_eq "a closed void item is recorded" \
  '[{"repo":"o/r","item":"198","number":null}]' "$(void_object_closed_items "$log")"

# A `pr-<n>-…` void carries the closed pull request's own number alongside
# its item ref (agent-ops#2929) — the one key a finishing-source void's own
# item string never shares with the claim branch it retires.
cat > "$log" <<'EOF'
{"ts":"2026-08-08T09:00:00Z","event":"void-object-closed","repo":"o/r","item":"pr-2913-abandoned-12c058202df8","kind":"pull-request","number":2913,"closed_by":"sweep"}
EOF
assert_eq "a pull-request void carries its own number" \
  '[{"repo":"o/r","item":"pr-2913-abandoned-12c058202df8","number":2913}]' \
  "$(void_object_closed_items "$log")"

# Once actioned, an item stays actioned even if it recurs — there is no
# clearing event for this fact, unlike item-void/unvoided.
cat > "$log" <<'EOF'
{"ts":"2026-08-08T09:00:00Z","event":"void-object-closed","repo":"o/r","item":"198","kind":"issue","closed_by":"sweep"}
{"ts":"2026-08-08T10:00:00Z","event":"void-object-closed","repo":"o/r","item":"198","kind":"issue","closed_by":"already"}
EOF
assert_eq "a repeated closure still yields exactly one entry" \
  "1" "$(void_object_closed_items "$log" | jq 'length')"

# An itemless or repoless line pins nothing, exactly as for the other states.
cat > "$log" <<'EOF'
{"ts":"2026-08-08T09:00:00Z","event":"void-object-closed","item":"198","kind":"issue"}
EOF
assert_eq "a repoless closure record is dropped" "0" "$(void_object_closed_items "$log" | jq 'length')"

# --- pending_decision_acts (requirement 36f) ---
# The set `run_pending_decision_acts` sweeps: `decide-with-veto` decisions
# whose act is owed but not yet performed. Keyed on the log issue's own
# number, exactly as `decision_vetoes_processed_items` above is, and for the
# same reason — one item can carry more than one decision over time.

assert_eq "missing log yields no pending acts" "[]" \
  "$(pending_decision_acts "$tmp_dir/nonexistent.jsonl")"

: > "$log"
assert_eq "empty log yields no pending acts" "[]" "$(pending_decision_acts "$log")"

cat > "$log" <<'EOF'
{"ts":"2026-09-01T09:00:00Z","event":"decision-taken","repo":"o/r","item":"pr-9-abandoned-aaa","decision":"close it","rationale":"unwanted","issue_number":601,"issue_url":"https://github.com/o/r/issues/601","act":{"kind":"corroborate-void"},"act_after":"2026-09-02T09:00:00Z"}
EOF
assert_eq "a decision carrying an act is pending" "1" "$(pending_decision_acts "$log" | jq 'length')"
assert_eq "...carrying everything the act needs, off the event alone" \
  '{"repo":"o/r","item":"pr-9-abandoned-aaa","issue_number":601,"act":{"kind":"corroborate-void"},"act_after":"2026-09-02T09:00:00Z","decision":"close it"}' \
  "$(pending_decision_acts "$log" \
     | jq -c '.[0] | {repo, item, issue_number, act, act_after, decision}')"

# The three shapes that are not a pending act, each for its own reason: no
# act at all (the ordinary decision, every rung), no window to wait out, and
# no log issue — which `lib/enabler.sh` refuses to record in the first place,
# since an act nobody could veto is the one thing the rung must never take.
cat > "$log" <<'EOF'
{"ts":"2026-09-01T09:00:00Z","event":"decision-taken","repo":"o/r","item":"TD1","decision":"accept","rationale":"r","issue_number":602,"issue_url":"u"}
{"ts":"2026-09-01T09:00:00Z","event":"decision-taken","repo":"o/r","item":"pr-8-review-1","decision":"d","rationale":"r","issue_number":603,"issue_url":"u","act":{"kind":"corroborate-void"}}
{"ts":"2026-09-01T09:00:00Z","event":"decision-taken","repo":"o/r","item":"pr-7-abandoned-bbb","decision":"d","rationale":"r","act":{"kind":"corroborate-void"},"act_after":"2026-09-02T09:00:00Z"}
EOF
assert_eq "an actless decision, an act with no window and an act with no log issue are all excluded" \
  "0" "$(pending_decision_acts "$log" | jq 'length')"

# Retirement: either outcome of `decision-acted`, or a veto, and the act is
# gone from the set — keyed on the log issue, never on the item.
cat > "$log" <<'EOF'
{"ts":"2026-09-01T09:00:00Z","event":"decision-taken","repo":"o/r","item":"pr-9-abandoned-aaa","decision":"d","rationale":"r","issue_number":604,"issue_url":"u","act":{"kind":"corroborate-void"},"act_after":"2026-09-02T09:00:00Z"}
{"ts":"2026-09-03T09:00:00Z","event":"decision-acted","repo":"o/r","item":"pr-9-abandoned-aaa","issue_number":604,"outcome":"performed"}
EOF
assert_eq "an act already performed is retired" "0" "$(pending_decision_acts "$log" | jq 'length')"

cat > "$log" <<'EOF'
{"ts":"2026-09-01T09:00:00Z","event":"decision-taken","repo":"o/r","item":"pr-9-abandoned-aaa","decision":"d","rationale":"r","issue_number":605,"issue_url":"u","act":{"kind":"corroborate-void"},"act_after":"2026-09-02T09:00:00Z"}
{"ts":"2026-09-03T09:00:00Z","event":"decision-acted","repo":"o/r","item":"pr-9-abandoned-aaa","issue_number":605,"outcome":"cancelled"}
EOF
assert_eq "a cancelled act is retired the same way" "0" "$(pending_decision_acts "$log" | jq 'length')"

cat > "$log" <<'EOF'
{"ts":"2026-09-01T09:00:00Z","event":"decision-taken","repo":"o/r","item":"pr-9-abandoned-aaa","decision":"d","rationale":"r","issue_number":606,"issue_url":"u","act":{"kind":"corroborate-void"},"act_after":"2026-09-02T09:00:00Z"}
{"ts":"2026-09-03T09:00:00Z","event":"decision-vetoed","repo":"o/r","item":"pr-9-abandoned-aaa","issue_number":606,"by":"warwickallen"}
EOF
assert_eq "a vetoed decision's act is retired" "0" "$(pending_decision_acts "$log" | jq 'length')"

# A second decision on the same item, under its own log issue, is its own
# pending act — the retirement of the first must not silence it.
cat > "$log" <<'EOF'
{"ts":"2026-09-01T09:00:00Z","event":"decision-taken","repo":"o/r","item":"pr-9-abandoned-aaa","decision":"first","rationale":"r","issue_number":607,"issue_url":"u","act":{"kind":"corroborate-void"},"act_after":"2026-09-02T09:00:00Z"}
{"ts":"2026-09-03T09:00:00Z","event":"decision-acted","repo":"o/r","item":"pr-9-abandoned-aaa","issue_number":607,"outcome":"performed"}
{"ts":"2026-09-04T09:00:00Z","event":"decision-taken","repo":"o/r","item":"pr-9-abandoned-aaa","decision":"second","rationale":"r","issue_number":608,"issue_url":"u","act":{"kind":"corroborate-void"},"act_after":"2026-09-05T09:00:00Z"}
EOF
assert_eq "a later decision under a fresh log issue is its own pending act" "second" \
  "$(pending_decision_acts "$log" | jq -r '.[0].decision // ""')"

# --- retire_void_items (requirement 34n) ---
# A fixed NOW_EPOCH throughout, never `date +%s`: the test must not depend on
# when it happens to run. 2026-08-13T00:00:00Z; the boundary case sits exactly
# 30 days before it (2026-07-14T00:00:00Z), the "old" case 35 days before, and
# the "young" case 10 days before.
now_epoch=1786579200
actioned_one='[{"repo":"o/r","item":"1"}]'

void_all='[
  {"ts":"2026-07-09T00:00:00Z","repo":"o/r","item":"1","detail":"actioned and old"},
  {"ts":"2026-07-14T00:00:00Z","repo":"o/r","item":"boundary","detail":"actioned, exactly 30d old"},
  {"ts":"2026-08-03T00:00:00Z","repo":"o/r","item":"2","detail":"actioned but young"},
  {"ts":"2026-07-09T00:00:00Z","repo":"o/r","item":"3","detail":"old but not actioned"},
  {"repo":"o/r","item":"4","detail":"no ts at all, actioned would be irrelevant"},
  {"ts":"not-a-date","repo":"o/r","item":"5","detail":"unparseable ts"},
  {"ts":"2026-07-09T00:00:00Z","item":"6","detail":"repoless, hand-appended, old"}
]'
actioned_all=$(jq -nc '[{"repo":"o/r","item":"1"},{"repo":"o/r","item":"boundary"},
  {"repo":"o/r","item":"2"},{"repo":"o/r","item":"4"},{"repo":"o/r","item":"5"},
  {"repo":"o/r","item":"6"}]')

assert_eq "actioned and old (30d default): the two matching entries retire, five remain" \
  "5" "$(retire_void_items "$void_all" "$actioned_all" 30 "$now_epoch" | jq 'length')"
assert_eq "exactly the threshold age retires (>=, not >)" \
  "0" "$(retire_void_items "$void_all" "$actioned_all" 30 "$now_epoch" | jq '[.[] | select(.item == "boundary")] | length')"
assert_eq "actioned but younger than the threshold is kept" \
  "1" "$(retire_void_items "$void_all" "$actioned_all" 30 "$now_epoch" | jq '[.[] | select(.item == "2")] | length')"
assert_eq "old but not in the actioned set is kept" \
  "1" "$(retire_void_items "$void_all" "$actioned_one" 30 "$now_epoch" | jq '[.[] | select(.item == "3")] | length')"
assert_eq "no ts at all is kept even when actioned and the threshold is low" \
  "1" "$(retire_void_items "$void_all" "$actioned_all" 1 "$now_epoch" | jq '[.[] | select(.item == "4")] | length')"
assert_eq "an unparseable ts is kept even when actioned" \
  "1" "$(retire_void_items "$void_all" "$actioned_all" 30 "$now_epoch" | jq '[.[] | select(.item == "5")] | length')"
assert_eq "a repoless (hand-appended) void never matches an actioned pair, and is kept" \
  "1" "$(retire_void_items "$void_all" "$actioned_all" 30 "$now_epoch" | jq '[.[] | select(.item == "6")] | length')"

assert_eq "void_retire_after_days 0 disables retirement outright" \
  "$(jq -c . <<<"$void_all")" "$(retire_void_items "$void_all" "$actioned_all" 0 "$now_epoch" | jq -c .)"
assert_eq "a non-numeric threshold degrades to disabled, not an error" \
  "$(jq -c . <<<"$void_all")" "$(retire_void_items "$void_all" "$actioned_all" "banana" "$now_epoch" | jq -c .)"

assert_eq "an empty actioned set retires nothing" \
  "$(jq -c . <<<"$void_all")" "$(retire_void_items "$void_all" "[]" 30 "$now_epoch" | jq -c .)"

assert_eq "malformed void_json is returned verbatim rather than raising" \
  "not valid json" "$(retire_void_items "not valid json" "$actioned_all" 30 "$now_epoch")"
assert_eq "malformed actioned_json fails safe to no retirement" \
  "$(jq -c . <<<"$void_all")" "$(retire_void_items "$void_all" "not valid json" 30 "$now_epoch" | jq -c .)"

# --- issue #2393: the slug-rename alias map ---
#
# ACTIONED_JSON is built from live GitHub reads and register rows, which
# always name a repo's *current* configured slug (lib/candidate-gather.sh's
# two call sites). A void entry recorded under the slug the repo had before
# a rename — "o/old" here — would otherwise never match, and so never
# retire, modeled directly on the alias-map regression in
# test/enabler-eligibility.test.sh.
void_aliased_repo='[{"ts":"2026-07-09T00:00:00Z","repo":"o/old","item":"1","detail":"actioned and old, under the pre-rename slug"}]'
actioned_renamed='[{"repo":"o/r","item":"1"}]'

assert_eq "with no aliases map, a void under the old slug is never retired (today's bug, preserved)" \
  "1" "$(retire_void_items "$void_aliased_repo" "$actioned_renamed" 30 "$now_epoch" | jq 'length')"
assert_eq "resolved through the alias map, the same void retires" \
  "0" "$(retire_void_items "$void_aliased_repo" "$actioned_renamed" 30 "$now_epoch" '{"o/old":"o/r"}' | jq 'length')"
assert_eq "...and an actioned pair under a different current slug still does not match through the map" \
  "1" "$(retire_void_items "$void_aliased_repo" '[{"repo":"z/w","item":"1"}]' 30 "$now_epoch" '{"o/old":"o/r"}' | jq 'length')"
assert_eq "an omitted aliases_json argument leaves existing assertions passing unchanged" \
  "5" "$(retire_void_items "$void_all" "$actioned_all" 30 "$now_epoch" | jq 'length')"
assert_eq "malformed aliases_json degrades to no canonicalization rather than erroring" \
  "1" "$(retire_void_items "$void_aliased_repo" "$actioned_renamed" 30 "$now_epoch" "not valid json" | jq 'length')"

# The shared void/blocked pairing (LATEST_UNRESOLVED_JQ) is what every
# internal reader — open_blocked_items, and (via ENABLER_ELIGIBLE_JQ and
# REFINEMENTS_MAP_JQ) enabler_eligible_items and refinements_map — recomputes
# straight off the raw log, with no retirement arguments anywhere in their
# signatures. Retirement is exclusively a property of the extract a caller
# builds by calling retire_void_items on void_items' own output; it is not a
# second definition of void, so an item retired from one cycle's delivered
# extract still cannot resurface as blocked.
cat > "$log" <<'EOF'
{"ts":"2026-06-01T00:00:00Z","event":"item-void","stage":"implementer","repo":"o/r","item":"7","detail":"already done"}
EOF
assert_eq "a void old enough to retire is still void, not blocked, on the raw log" \
  "0" "$(open_blocked_items "$log" | jq 'length')"
assert_eq "…and still the one entry void_items reports, unretired" \
  "7" "$(void_items "$log" | jq -r '.[].item')"

# --- void_retired_items + subtract_retired_voids (requirement 34n's memory) ---
# `void-retired` is a fact like `void-object-closed`, with one addition: the
# latest ts per pair is kept, because the subtraction is ts-ordered — an item
# voided afresh *after* its old verdict retired must re-enter the extract.
cat > "$log" <<'EOF'
{"ts":"2026-08-01T00:00:00Z","event":"void-retired","repo":"o/r","item":"1","void_ts":"2026-06-01T00:00:00Z","by":"object-closed"}
{"ts":"2026-08-05T00:00:00Z","event":"void-retired","repo":"o/r","item":"1","void_ts":"2026-06-01T00:00:00Z","by":"object-closed"}
{"ts":"2026-08-01T00:00:00Z","event":"void-retired","repo":"o/r","item":"2","void_ts":"2026-05-01T00:00:00Z","by":"register-resolved"}
{"ts":"2026-08-01T00:00:00Z","event":"void-retired","repo":"o/other","item":"1","void_ts":"2026-05-01T00:00:00Z","by":"object-closed"}
{"ts":"2026-08-01T00:00:00Z","event":"void-retired","item":"repoless"}
{"ts":"2026-08-01T00:00:00Z","event":"void-retired","repo":"o/r"}
{"ts":"2026-08-01T00:00:00Z","event":"item-void","repo":"o/r","item":"unrelated","detail":"not a retirement"}
EOF
assert_eq "void_retired_items: one record per pair, repoless and itemless dropped" \
  "3" "$(void_retired_items "$log" | jq 'length')"
assert_eq "void_retired_items: the latest ts per pair wins" \
  "2026-08-05T00:00:00Z" \
  "$(void_retired_items "$log" | jq -r '.[] | select(.repo == "o/r" and .item == "1") | .ts')"
assert_eq "void_retired_items: a missing or empty log is an empty set" \
  "[]" "$(void_retired_items /nonexistent/log.jsonl)"

retired_one='[{"repo":"o/r","item":"1","ts":"2026-08-01T00:00:00Z"}]'
void_masked='[{"ts":"2026-06-01T00:00:00Z","repo":"o/r","item":"1","detail":"voided before retirement"}]'
void_revoided='[{"ts":"2026-08-10T00:00:00Z","repo":"o/r","item":"1","detail":"voided afresh after retirement"}]'
void_other_repo='[{"ts":"2026-06-01T00:00:00Z","repo":"o/else","item":"1","detail":"same id, different repo"}]'

assert_eq "subtract_retired_voids: a pair retired after its void ts is dropped" \
  "0" "$(subtract_retired_voids "$void_masked" "$retired_one" | jq 'length')"
assert_eq "subtract_retired_voids: a fresh item-void after the retirement is kept" \
  "1" "$(subtract_retired_voids "$void_revoided" "$retired_one" | jq 'length')"
assert_eq "subtract_retired_voids: the match is repo-scoped, same-id other-repo voids are kept" \
  "1" "$(subtract_retired_voids "$void_other_repo" "$retired_one" | jq 'length')"
assert_eq "subtract_retired_voids: an empty retired set subtracts nothing" \
  "$(jq -c . <<<"$void_masked")" "$(subtract_retired_voids "$void_masked" "[]" | jq -c .)"
assert_eq "subtract_retired_voids: malformed void_json is returned verbatim rather than raising" \
  "not valid json" "$(subtract_retired_voids "not valid json" "$retired_one")"
assert_eq "subtract_retired_voids: a malformed retired set fails safe to no subtraction" \
  "$(jq -c . <<<"$void_masked")" "$(subtract_retired_voids "$void_masked" "not valid json" | jq -c .)"

# --- issue #2393: the slug-rename alias map (for symmetry with retire_void_items) ---
#
# `subtract_retired_voids` self-heals in practice, since a `void-retired`
# event records the entry's own repo — but it has the identical raw-match
# shape, so it gains the same canonicalization for symmetry rather than
# diverging from `retire_void_items`'s new contract.
void_masked_aliased='[{"ts":"2026-06-01T00:00:00Z","repo":"o/old","item":"1","detail":"voided before retirement, under the pre-rename slug"}]'
retired_renamed='[{"repo":"o/r","item":"1","ts":"2026-08-01T00:00:00Z"}]'

assert_eq "with no aliases map, a void under the old slug is kept" \
  "1" "$(subtract_retired_voids "$void_masked_aliased" "$retired_renamed" | jq 'length')"
assert_eq "resolved through the alias map, the retirement drops it" \
  "0" "$(subtract_retired_voids "$void_masked_aliased" "$retired_renamed" '{"o/old":"o/r"}' | jq 'length')"
assert_eq "an omitted aliases_json argument leaves existing assertions passing unchanged" \
  "0" "$(subtract_retired_voids "$void_masked" "$retired_one" | jq 'length')"
assert_eq "malformed aliases_json degrades to no canonicalization rather than erroring" \
  "1" "$(subtract_retired_voids "$void_masked_aliased" "$retired_renamed" "not valid json" | jq 'length')"

# Round-trip on one log: the raw void definition never learns about
# retirement — void_items still reports the entry (the dashboard's view, and
# what keeps requirement 34c intact) — while the extract a caller builds by
# subtracting the recorded set no longer carries it, until a fresh verdict
# post-dates the retirement and re-enters on its own terms.
cat > "$log" <<'EOF'
{"ts":"2026-06-01T00:00:00Z","event":"item-void","stage":"implementer","repo":"o/r","item":"8","detail":"already done"}
{"ts":"2026-07-01T00:00:00Z","event":"void-retired","repo":"o/r","item":"8","void_ts":"2026-06-01T00:00:00Z","by":"object-closed"}
EOF
assert_eq "round-trip: void_items still reports a retired item, unretired" \
  "8" "$(void_items "$log" | jq -r '.[].item')"
assert_eq "round-trip: the recorded subtraction removes it from the extract" \
  "0" "$(subtract_retired_voids "$(void_items "$log")" "$(void_retired_items "$log")" | jq 'length')"
cat >> "$log" <<'EOF'
{"ts":"2026-07-15T00:00:00Z","event":"item-void","stage":"enabler","repo":"o/r","item":"8","detail":"voided again after the object was reopened"}
EOF
assert_eq "round-trip: a fresh verdict after the retirement re-enters the extract" \
  "1" "$(subtract_retired_voids "$(void_items "$log")" "$(void_retired_items "$log")" | jq 'length')"

# --- void_liveness_actioned (requirement 34n's liveness rule, --------------
# --- TD-PPagop-26081303) ----------------------------------------------------
#
# The five shapes the cycle already gathers as structured data each cycle:
# an alert ref, a failed-run ref, a merge-conflict
# ref (the addendum's `pr-<n>-conflict-<head-sha>` — "merge-conflict-
# resolved" below), a dequeued ref (TD-PPagop-26081409's own
# `pr-<n>-dequeued-<head-sha>`) and a human-visibility ref (agent-ops#646's
# own `human-visibility-<hash>`).
# Each is tested for both halves of the rule: liveness (an
# id still present in this cycle's own gather is never actioned, however old)
# and the gather's own success (an id absent from a gather that did not
# succeed decides nothing either).
void_shapes='[
  {"repo":"o/r","item":"dependabot-alert-1","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/r","item":"dependabot-alert-2","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/r","item":"code-scanning-alert-9","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/r","item":"failed-run-ci","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/r","item":"failed-run-sync-framework","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/r","item":"pr-12-conflict-1a2b3c4d5e6f","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/r","item":"pr-13-conflict-9f8e7d6c5b4a","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/r","item":"pr-14-superseded-1234567890ab","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/r","item":"pr-15-superseded-abcdef123456","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/r","item":"pr-16-dequeued-fedcba098765","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/r","item":"pr-17-dequeued-0011223344ff","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/r","item":"human-visibility-cccccccccccc","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/r","item":"human-visibility-dddddddddddd","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/other","item":"dependabot-alert-1","ts":"2026-07-01T00:00:00Z"},
  {"item":"dependabot-alert-1","ts":"2026-07-01T00:00:00Z"}
]'
gather_map='{
  "o/r": {
    "alert": {"ok": true, "ids": ["dependabot-alert-1"]},
    "failed-run": {"ok": false, "ids": []},
    "merge-conflict": {"ok": true, "ids": ["pr-12-conflict-1a2b3c4d5e6f", "pr-14-superseded-1234567890ab"]},
    "dequeued": {"ok": true, "ids": ["pr-16-dequeued-fedcba098765"]},
    "human-visibility": {"ok": true, "ids": ["human-visibility-cccccccccccc"]}
  }
}'
liveness_out="$(void_liveness_actioned "$void_shapes" "$gather_map")"

assert_eq "alert: still present in this cycle's gather is never actioned" \
  "0" "$(jq '[.[] | select(.item == "dependabot-alert-1")] | length' <<<"$liveness_out")"
assert_eq "alert: absent from a successful gather is actioned" \
  "liveness-alert" "$(jq -r '.[] | select(.item == "dependabot-alert-2") | .by' <<<"$liveness_out")"
assert_eq "alert: the code-scanning shape is recognised too" \
  "liveness-alert" "$(jq -r '.[] | select(.item == "code-scanning-alert-9") | .by' <<<"$liveness_out")"
assert_eq "failed-run: absent but the gather did not succeed decides nothing" \
  "0" "$(jq '[.[] | select(.item == "failed-run-ci")] | length' <<<"$liveness_out")"
assert_eq "  ... neither failed-run entry is actioned while ok is false" \
  "0" "$(jq '[.[] | select(.item == "failed-run-sync-framework")] | length' <<<"$liveness_out")"

# The failed-run shape's own liveness half, which the map above can only test
# for `ok: false`: the same two ids against a succeeded gather that still
# names one of the two workflows.
liveness_fr_out="$(void_liveness_actioned "$void_shapes" '{
  "o/r": {"failed-run": {"ok": true, "ids": ["failed-run-ci"]}}
}')"
assert_eq "failed-run: a workflow still failing this cycle is never actioned" \
  "0" "$(jq '[.[] | select(.item == "failed-run-ci")] | length' <<<"$liveness_fr_out")"
assert_eq "failed-run: one absent from a succeeded gather is actioned" \
  "liveness-failed-run" \
  "$(jq -r '.[] | select(.item == "failed-run-sync-framework") | .by' <<<"$liveness_fr_out")"
assert_eq "  ... and a shape the partial map says nothing about decides nothing" \
  "0" "$(jq '[.[] | select(.item == "dependabot-alert-2")] | length' <<<"$liveness_fr_out")"

assert_eq "merge-conflict-resolved: a conflict still reported by this cycle's gather is kept" \
  "0" "$(jq '[.[] | select(.item == "pr-12-conflict-1a2b3c4d5e6f")] | length' <<<"$liveness_out")"
assert_eq "merge-conflict-resolved: a conflict no longer reported is actioned" \
  "liveness-merge-conflict" \
  "$(jq -r '.[] | select(.item == "pr-13-conflict-9f8e7d6c5b4a") | .by' <<<"$liveness_out")"
# The broadened regex (TD-PPagop-26081304) covers the sibling `-superseded-`
# shape identically — same source, same gather, same rule.
assert_eq "merge-conflict-resolved: a superseded bump still reported this cycle is kept" \
  "0" "$(jq '[.[] | select(.item == "pr-14-superseded-1234567890ab")] | length' <<<"$liveness_out")"
assert_eq "merge-conflict-resolved: a superseded bump no longer reported is actioned" \
  "liveness-merge-conflict" \
  "$(jq -r '.[] | select(.item == "pr-15-superseded-abcdef123456") | .by' <<<"$liveness_out")"

# The `dequeued` shape (TD-PPagop-26081409): identical liveness rule, its own
# gather key.
assert_eq "dequeued: a dequeue still reported by this cycle's gather is kept" \
  "0" "$(jq '[.[] | select(.item == "pr-16-dequeued-fedcba098765")] | length' <<<"$liveness_out")"
assert_eq "dequeued: a dequeue no longer reported (fixed, or re-queued) is actioned" \
  "liveness-dequeued" \
  "$(jq -r '.[] | select(.item == "pr-17-dequeued-0011223344ff") | .by' <<<"$liveness_out")"
# The `human-visibility` shape (agent-ops#646): identical liveness rule, its
# own gather key. Its ref is a digest of the violation set, so "no longer
# yielded" covers a set that changed as well as one that emptied — either way
# the old ref is never offered again.
assert_eq "human-visibility: a ref this cycle's gather still yields is kept" \
  "0" "$(jq '[.[] | select(.item == "human-visibility-cccccccccccc")] | length' <<<"$liveness_out")"
assert_eq "human-visibility: a ref no longer yielded (set cleared, or changed) is actioned" \
  "liveness-human-visibility" \
  "$(jq -r '.[] | select(.item == "human-visibility-dddddddddddd") | .by' <<<"$liveness_out")"
assert_eq "human-visibility: absent from a gather that did not succeed decides nothing" \
  "0" "$(void_liveness_actioned "$void_shapes" '{
    "o/r": {"human-visibility": {"ok": false, "ids": []}}
  }' | jq '[.[] | select(.item == "human-visibility-dddddddddddd")] | length')"

assert_eq "a same-id void in a different repo, absent from GATHER_JSON, decides nothing" \
  "0" "$(jq '[.[] | select(.repo == "o/other")] | length' <<<"$liveness_out")"
assert_eq "a repo-less (hand-appended) void matches no shape's repo lookup" \
  "0" "$(jq '[.[] | select(.repo == "")] | length' <<<"$liveness_out")"

assert_eq "an id shaped like nothing this rule knows decides nothing" \
  "0" "$(void_liveness_actioned '[{"repo":"o/r","item":"TD26070101","ts":"2026-07-01T00:00:00Z"}]' "$gather_map" | jq 'length')"
assert_eq "an empty GATHER_JSON actions nothing" \
  "0" "$(void_liveness_actioned "$void_shapes" '{}' | jq 'length')"
assert_eq "malformed VOID_JSON fails safe to []" \
  "[]" "$(void_liveness_actioned "not valid json" "$gather_map")"
assert_eq "malformed GATHER_JSON fails safe to []" \
  "[]" "$(void_liveness_actioned "$void_shapes" "not valid json")"

# The age half of requirement 34n's rule is `retire_void_items` itself
# (already covered above); this pins that a liveness verdict feeds it exactly
# like any other actioned pair — young stays, old-and-actioned retires — and
# that a prior `void-retired` record still masks it via
# `subtract_retired_voids`, the same interaction the round-trip block above
# proves for the register-resolved path.
liveness_now_epoch=1786579200
liveness_void='[
  {"ts":"2026-07-01T00:00:00Z","repo":"o/r","item":"dependabot-alert-101","detail":"actioned and old"},
  {"ts":"2026-08-10T00:00:00Z","repo":"o/r","item":"dependabot-alert-102","detail":"actioned but young"}
]'
liveness_gather='{"o/r":{"alert":{"ok":true,"ids":[]},"failed-run":{"ok":true,"ids":[]},"merge-conflict":{"ok":true,"ids":[]}}}'
liveness_actioned="$(void_liveness_actioned "$liveness_void" "$liveness_gather")"
assert_eq "liveness feeding retire_void_items: actioned and old retires" \
  "0" "$(retire_void_items "$liveness_void" "$liveness_actioned" 30 "$liveness_now_epoch" \
         | jq '[.[] | select(.item == "dependabot-alert-101")] | length')"
assert_eq "liveness feeding retire_void_items: actioned but young is kept" \
  "1" "$(retire_void_items "$liveness_void" "$liveness_actioned" 30 "$liveness_now_epoch" \
         | jq '[.[] | select(.item == "dependabot-alert-102")] | length')"

cat > "$log" <<'EOF'
{"ts":"2026-06-01T00:00:00Z","event":"item-void","stage":"coordinator","repo":"o/r","item":"dependabot-alert-101","detail":"already closed"}
{"ts":"2026-08-01T00:00:00Z","event":"void-retired","repo":"o/r","item":"dependabot-alert-101","void_ts":"2026-06-01T00:00:00Z","by":"liveness-alert"}
EOF
assert_eq "a prior void-retired record masks a liveness-retired id from the extract" \
  "0" "$(subtract_retired_voids "$(void_items "$log")" "$(void_retired_items "$log")" | jq 'length')"

# --- void_review_plan_actioned (requirement 34n's on-demand-reader rule, ---
# --- TD-PPagop-26081303) -----------------------------------------------------
#
# The two shapes the cycle does not pre-fetch: a project-review ref and an
# implementation-plan task id, actioned by the same on-demand readers
# requirement 34i already uses for the blocked set (a merged pull request, a
# checked task-list box).
review_plan_void='[
  {"repo":"o/r","item":"review-2026-07-11-R-02","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/r","item":"review-2026-07-11-R-03","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/r","item":"W10-breach-handling","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/r","item":"W10-still-open","ts":"2026-07-01T00:00:00Z"}
]'
review_status='{"o/r":{"review-2026-07-11-R-02":"merged"}}'
plan_status='{"o/r":{"W10-breach-handling":"done","W10-still-open":"open"}}'
rp_out="$(void_review_plan_actioned "$review_plan_void" "$review_status" "$plan_status")"

assert_eq "a review ref named by a merged pull request is actioned" \
  "review-merged" "$(jq -r '.[] | select(.item == "review-2026-07-11-R-02") | .by' <<<"$rp_out")"
assert_eq "a review ref with no merged pull request is kept" \
  "0" "$(jq '[.[] | select(.item == "review-2026-07-11-R-03")] | length' <<<"$rp_out")"
assert_eq "a plan task whose checkbox reads done is actioned" \
  "plan-task-done" "$(jq -r '.[] | select(.item == "W10-breach-handling") | .by' <<<"$rp_out")"
assert_eq "a plan task whose checkbox reads open is kept" \
  "0" "$(jq '[.[] | select(.item == "W10-still-open")] | length' <<<"$rp_out")"
assert_eq "malformed VOID_JSON fails safe to []" \
  "[]" "$(void_review_plan_actioned "not valid json" "$review_status" "$plan_status")"
assert_eq "malformed status maps fail safe to []" \
  "[]" "$(void_review_plan_actioned "$review_plan_void" "not valid json" "not valid json")"

rp_now_epoch=1786579200
rp_void='[{"ts":"2026-07-01T00:00:00Z","repo":"o/r","item":"review-2026-07-11-R-02","detail":"actioned and old"}]'
rp_actioned="$(void_review_plan_actioned "$rp_void" "$review_status" "$plan_status")"
assert_eq "review-plan liveness feeding retire_void_items: actioned and old retires" \
  "0" "$(retire_void_items "$rp_void" "$rp_actioned" 30 "$rp_now_epoch" | jq 'length')"

# --- void_review_plan_actioned's fourth input, REVIEW_CURRENT_JSON ---------
# --- (requirement 34n's review-superseded signal, TD-PPagop-26082309) ------
#
# The residue review-merged can never reach: a voided review ref is voided
# precisely because no Implementer ran, so no merged pull request ever named
# it. A repo's current review folder date (from `scripts/gather-project-
# review.sh --current-date`) supplies the fact that reaches it instead.
rs_void='[
  {"repo":"o/r","item":"review-2026-07-11-R-02","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/r","item":"review-2026-08-10-R-01","ts":"2026-08-01T00:00:00Z"},
  {"repo":"o/r","item":"review-2026-07-11-R-03","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/absent","item":"review-2026-07-11-R-01","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/nofolder","item":"review-2026-07-11-R-01","ts":"2026-07-01T00:00:00Z"}
]'
rs_current='{"o/r":"2026-08-10","o/nofolder":""}'
rs_out="$(void_review_plan_actioned "$rs_void" "{}" "{}" "$rs_current")"

assert_eq "a ref whose date matches the current folder is not actioned" \
  "0" "$(jq '[.[] | select(.item == "review-2026-08-10-R-01")] | length' <<<"$rs_out")"
assert_eq "a ref whose date is older than the current folder is actioned as review-superseded" \
  "review-superseded" "$(jq -r '.[] | select(.item == "review-2026-07-11-R-02") | .by' <<<"$rs_out")"
assert_eq "  ... every old ref in that repo, not just one" \
  "review-superseded" "$(jq -r '.[] | select(.item == "review-2026-07-11-R-03") | .by' <<<"$rs_out")"
assert_eq "a repo absent from REVIEW_CURRENT_JSON actions nothing, even for an old ref" \
  "0" "$(jq '[.[] | select(.item == "review-2026-07-11-R-01" and .repo == "o/absent")] | length' <<<"$rs_out")"
assert_eq "an empty-string date actions every review ref in that repo" \
  "review-superseded" "$(jq -r '.[] | select(.item == "review-2026-07-11-R-01" and .repo == "o/nofolder") | .by' <<<"$rs_out")"

rs_merged_void='[{"repo":"o/r","item":"review-2026-07-11-R-02","ts":"2026-07-01T00:00:00Z"}]'
rs_merged_out="$(void_review_plan_actioned "$rs_merged_void" '{"o/r":{"review-2026-07-11-R-02":"merged"}}' "{}" "$rs_current")"
assert_eq "review-merged still wins over review-superseded for a merged ref" \
  "review-merged" "$(jq -r '.[0].by' <<<"$rs_merged_out")"

assert_eq "a malformed fourth input still yields []" \
  "[]" "$(void_review_plan_actioned "$rs_void" "{}" "{}" "not valid json")"

# --- void_config_actioned (requirement 34n's config signal, PR #340 review) ---
#
# The residue liveness cannot reach, because liveness needs the source's own
# successful gather and an ungathered source never writes one: a repo that
# dropped the source that mints a shape, and a repo the config no longer names
# at all.
cfg_void='[
  {"repo":"o/kept","item":"dependabot-alert-1","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/kept","item":"code-scanning-alert-2","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/kept","item":"pr-13-conflict-9f8e7d6c5b4a","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/kept","item":"pr-16-dequeued-fedcba098765","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/kept","item":"human-visibility-cccccccccccc","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/kept","item":"failed-run-ci","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/kept","item":"review-2026-07-11-R-02","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/kept","item":"TD-PPagop-26081303","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/kept","item":"W10-breach-handling","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/kept","item":"42","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/kept","item":"pr-7-stale","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/gone","item":"99","ts":"2026-07-01T00:00:00Z"},
  {"repo":"o/gone","item":"dependabot-alert-1","ts":"2026-07-01T00:00:00Z"},
  {"item":"dependabot-alert-1","ts":"2026-07-01T00:00:00Z"}
]'
# Every mapped source still listed: nothing here is the config's business.
cfg_all='[{"slug":"o/kept","sources":["security","code-quality","merge-conflicts","dequeued","failed-runs","project-review","tech-debt","implementation-plan","issues:high","review-feedback","abandoned-drafts","human-visibility"]},{"slug":"o/gone","sources":["security"]}]'
assert_eq "a repo still listing every mapped source actions nothing" \
  "0" "$(void_config_actioned "$cfg_void" "$cfg_all" | jq '[.[] | select(.repo == "o/kept")] | length')"

# The same repo with every mapped source dropped, `issues:high` and the two
# unmapped finishing sources left behind. `human-visibility` moved out of this
# list when it became mapped (agent-ops#646): it mints exactly one id shape of
# its own, so it belongs with the dropped sources being asserted on below
# rather than among the ones no verdict can be read off.
cfg_stripped='[{"slug":"o/kept","sources":["issues:high","review-feedback","abandoned-drafts"]}]'
cfg_out="$(void_config_actioned "$cfg_void" "$cfg_stripped")"
# Scoped to o/kept: the same fixture's o/gone entries are repo-dropped, which
# is the next block's subject and would otherwise answer these assertions.
by_item() { jq -r --arg i "$2" '.[] | select(.repo == "o/kept" and .item == $i) | .by' <<<"$1"; }

assert_eq "alert: both security and code-quality gone is source-dropped" \
  "source-dropped" "$(by_item "$cfg_out" dependabot-alert-1)"
assert_eq "  ... and the code-scanning half of that shape too" \
  "source-dropped" "$(by_item "$cfg_out" code-scanning-alert-2)"
assert_eq "merge-conflict: source gone is source-dropped" \
  "source-dropped" "$(by_item "$cfg_out" pr-13-conflict-9f8e7d6c5b4a)"
assert_eq "dequeued: source gone is source-dropped" \
  "source-dropped" "$(by_item "$cfg_out" pr-16-dequeued-fedcba098765)"
assert_eq "human-visibility: source gone is source-dropped" \
  "source-dropped" "$(by_item "$cfg_out" human-visibility-cccccccccccc)"
assert_eq "failed-run: source gone is source-dropped" \
  "source-dropped" "$(by_item "$cfg_out" failed-run-ci)"
assert_eq "project-review: source gone is source-dropped" \
  "source-dropped" "$(by_item "$cfg_out" review-2026-07-11-R-02)"
assert_eq "tech-debt: source gone is source-dropped" \
  "source-dropped" "$(by_item "$cfg_out" TD-PPagop-26081303)"
assert_eq "implementation-plan: source gone is source-dropped" \
  "source-dropped" "$(by_item "$cfg_out" W10-breach-handling)"
assert_eq "a bare issue number names no single source, so it is never source-dropped" \
  "0" "$(jq '[.[] | select(.item == "42")] | length' <<<"$cfg_out")"
assert_eq "  ... nor is a non-conflict pr-<n>- shape, offered by two sources" \
  "0" "$(jq '[.[] | select(.item == "pr-7-stale")] | length' <<<"$cfg_out")"
assert_eq "a repo-less (hand-appended) void is left for a human" \
  "0" "$(jq '[.[] | select(has("repo") | not)] | length' <<<"$cfg_out")"

# The alert shape is the one served by two sources: either alone keeps it live.
assert_eq "alert: code-quality alone still keeps the shape live" \
  "0" "$(void_config_actioned '[{"repo":"o/r","item":"dependabot-alert-1"}]' \
         '[{"slug":"o/r","sources":["code-quality"]}]' | jq 'length')"
assert_eq "alert: security alone still keeps the shape live" \
  "0" "$(void_config_actioned '[{"repo":"o/r","item":"dependabot-alert-1"}]' \
         '[{"slug":"o/r","sources":["security"]}]' | jq 'length')"

# A repo the config no longer names: every shape goes, including the two no
# `source-dropped` verdict can be read off.
cfg_gone_out="$(void_config_actioned "$cfg_void" '[{"slug":"o/kept","sources":["security"]}]')"
assert_eq "a repo absent from the config is repo-dropped, bare issue number and all" \
  "repo-dropped" "$(jq -r '.[] | select(.repo == "o/gone" and .item == "99") | .by' <<<"$cfg_gone_out")"
assert_eq "  ... for every shape it carries" \
  "2" "$(jq '[.[] | select(.repo == "o/gone")] | length' <<<"$cfg_gone_out")"

# The failure this rule must never have: reading an empty or unreadable repo
# array as "every repo has been dropped" and retiring the whole extract.
assert_eq "an empty repo array decides nothing" \
  "0" "$(void_config_actioned "$cfg_void" '[]' | jq 'length')"
assert_eq "a repo array of the wrong type decides nothing" \
  "0" "$(void_config_actioned "$cfg_void" '{}' | jq 'length')"
assert_eq "a repo array whose entries name no slug decides nothing" \
  "0" "$(void_config_actioned "$cfg_void" '[{"sources":["security"]}]' | jq 'length')"
assert_eq "malformed REPOS_JSON fails safe to []" \
  "[]" "$(void_config_actioned "$cfg_void" "not valid json")"
assert_eq "malformed VOID_JSON fails safe to []" \
  "[]" "$(void_config_actioned "not valid json" "$cfg_stripped")"

# A void recorded under a repo's old name (issue #2455): the repo's
# `previous_slugs` must be resolved before either the repo-dropped or the
# source-dropped lookup, or a void under the old slug is retired as
# repo-dropped forever even though the repo is still configured — under its
# current slug — with the exact source that mints this shape. This is the
# reproduction from the issue body, in miniature.
cfg_alias_repos='[{"slug":"Pullwright/agent-ops","previous_slugs":["Poetic-Poems/agent-ops"],"sources":["human-visibility"]}]'
cfg_alias_void='[{"repo":"Poetic-Poems/agent-ops","item":"human-visibility-0fcb26686dfd","ts":"2026-07-01T00:00:00Z"}]'
assert_eq "a void under a configured previous_slugs alias is not repo-dropped" \
  "0" "$(void_config_actioned "$cfg_alias_void" "$cfg_alias_repos" | jq 'length')"

cfg_current_void='[{"repo":"Pullwright/agent-ops","item":"human-visibility-0fcb26686dfd","ts":"2026-07-01T00:00:00Z"}]'
assert_eq "  ... and the same item under the repo's current slug is still left alone" \
  "0" "$(void_config_actioned "$cfg_current_void" "$cfg_alias_repos" | jq 'length')"

cfg_unaliased_void='[{"repo":"o/never-configured","item":"human-visibility-0fcb26686dfd","ts":"2026-07-01T00:00:00Z"}]'
assert_eq "  ... but a genuinely unconfigured slug is still repo-dropped (regression guard)" \
  "repo-dropped" "$(void_config_actioned "$cfg_unaliased_void" "$cfg_alias_repos" | jq -r '.[0].by')"

# The source-dropped branch needs the identical resolution: the alias must
# resolve to the repo's current sources list, not an absent entry for the old
# slug (which would read as "no sources at all" and mint source-dropped for
# every mapped shape regardless of what is actually still configured).
cfg_alias_repos_dropped='[{"slug":"Pullwright/agent-ops","previous_slugs":["Poetic-Poems/agent-ops"],"sources":["issues:high"]}]'
assert_eq "source-dropped is reached through the alias too, when the source really is gone" \
  "source-dropped" "$(void_config_actioned "$cfg_alias_void" "$cfg_alias_repos_dropped" | jq -r '.[0].by')"

# The age half, as for every other signal: liveness is not the age test.
cfg_now_epoch=1786579200
cfg_age_void='[
  {"ts":"2026-07-01T00:00:00Z","repo":"o/kept","item":"dependabot-alert-201","detail":"actioned and old"},
  {"ts":"2026-08-10T00:00:00Z","repo":"o/kept","item":"dependabot-alert-202","detail":"actioned but young"}
]'
cfg_age_actioned="$(void_config_actioned "$cfg_age_void" "$cfg_stripped")"
assert_eq "config signal feeding retire_void_items: actioned and old retires" \
  "0" "$(retire_void_items "$cfg_age_void" "$cfg_age_actioned" 30 "$cfg_now_epoch" \
         | jq '[.[] | select(.item == "dependabot-alert-201")] | length')"
assert_eq "config signal feeding retire_void_items: actioned but young is kept" \
  "1" "$(retire_void_items "$cfg_age_void" "$cfg_age_actioned" 30 "$cfg_now_epoch" \
         | jq '[.[] | select(.item == "dependabot-alert-202")] | length')"

# --- open_blocked_items (requirement 34h) ---
# Where the two states meet, void wins. The shape is not exotic: `item-void`
# clears no block, so every `void` verdict the Enabler reaches leaves the
# `attempt-failed` before it standing, and an item finished with stays in the
# blocked set for as long as the log remembers it. The dashboard listed fifteen
# such items as blocked, one of them a fortnight after the pipeline had closed
# the book on it.

assert_eq "missing log yields no open blocked items" "[]" \
  "$(open_blocked_items "$tmp_dir/nonexistent.jsonl")"

: > "$log"
assert_eq "empty log yields no open blocked items" "[]" "$(open_blocked_items "$log")"

cat > "$log" <<'EOF'
{"ts":"2026-07-16T08:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"R-01","detail":"dep unmerged"}
{"ts":"2026-07-16T09:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"R-02","detail":"dep unmerged"}
{"ts":"2026-07-18T09:00:00Z","event":"item-void","repo":"o/r","item":"R-02","detail":"already done","evidence":"e0ac584"}
EOF
assert_eq "a blocked item a later void covers is not open" \
  "R-01" "$(open_blocked_items "$log" | jq -r '.[].item')"
# The raw rule is untouched: the Co-Ordinator is handed both lists and
# requirement 34c means it to see the item under the state that binds it.
assert_eq "blocked_items still reports the raw requirement 34 set" \
  "2" "$(blocked_items "$log" | jq 'length')"
assert_eq "and the void item is still void" \
  "R-02" "$(void_items "$log" | jq -r '.[].item')"

# Order is not the rule — the mark is. A void recorded *before* the block still
# covers it, because void is terminal until a human says otherwise; only an
# `unvoided` reopens the item, and then the block underneath it stands again.
cat > "$log" <<'EOF'
{"ts":"2026-07-16T08:00:00Z","event":"item-void","repo":"o/r","item":"R-03","detail":"already done"}
{"ts":"2026-07-17T08:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"R-03","detail":"dep unmerged"}
EOF
assert_eq "a void older than the block still covers it" "0" \
  "$(open_blocked_items "$log" | jq 'length')"

cat > "$log" <<'EOF'
{"ts":"2026-07-16T08:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"R-03","detail":"dep unmerged"}
{"ts":"2026-07-17T08:00:00Z","event":"item-void","repo":"o/r","item":"R-03","detail":"already done"}
{"ts":"2026-07-18T08:00:00Z","event":"unvoided","item":"R-03"}
EOF
assert_eq "a human's unvoided returns the item to the blocked list" \
  "R-03" "$(open_blocked_items "$log" | jq -r '.[].item')"

# Requirement 34's matching rule, not a stricter one: either half of the void
# pair may be hand-appended by a human, who has no repo to hand.
cat > "$log" <<'EOF'
{"ts":"2026-07-16T08:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/a","item":"R-04","detail":"dep unmerged"}
{"ts":"2026-07-16T08:00:01Z","event":"attempt-failed","stage":"implementer","repo":"o/b","item":"R-04","detail":"dep unmerged"}
{"ts":"2026-07-17T08:00:00Z","event":"item-void","item":"R-04","detail":"already done"}
EOF
assert_eq "a repo-less void covers the item in every repo" "0" \
  "$(open_blocked_items "$log" | jq 'length')"

cat > "$log" <<'EOF'
{"ts":"2026-07-16T08:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/a","item":"R-05","detail":"dep unmerged"}
{"ts":"2026-07-16T08:00:01Z","event":"attempt-failed","stage":"implementer","repo":"o/b","item":"R-05","detail":"dep unmerged"}
{"ts":"2026-07-17T08:00:00Z","event":"item-void","repo":"o/a","item":"R-05","detail":"already done"}
EOF
assert_eq "a repo-scoped void covers only that repo's item" \
  "o/b" "$(open_blocked_items "$log" | jq -r '.[].repo')"

# The entry is `blocked_items`' entry, unchanged — the Publisher's projection
# and requirement 18a's marker both read fields off it.
cat > "$log" <<'EOF'
{"ts":"2026-07-16T08:00:00Z","event":"attempt-failed","stage":"coordinator","repo":"o/r","item":"41","detail":"needs specifying","kind":"needs-refinement"}
{"ts":"2026-07-17T08:00:00Z","event":"recheck-clean","repo":"o/r","item":"41"}
EOF
assert_eq "an open block keeps its kind" \
  "needs-refinement" "$(open_blocked_items "$log" | jq -r '.[0].kind')"
assert_eq "and its recheck_clean_ts" \
  "2026-07-17T08:00:00Z" "$(open_blocked_items "$log" | jq -r '.[0].recheck_clean_ts')"

# Same tolerance as every other extract: the caller runs under `set -e`, and a
# torn append must not empty the panel that says the pipeline is stuck.
cat > "$log" <<'EOF'
{"ts":"2026-07-16T08:00:00Z","event":"attempt-failed","stage":"implementer","repo":"o/r","item":"R-06","detail":"dep unmerged"}
{"ts":"2026-07-16T09:01:00Z","event":"cycle-e
EOF
assert_eq "a malformed trailing line does not strand open blocked items" \
  "R-06" "$(open_blocked_items "$log" | jq -r '.[].item')"
assert_eq "stdin reads the same as a file" \
  "R-06" "$(open_blocked_items - < "$log" | jq -r '.[].item')"

# --- reviewer_complexity (requirement 8a) ---
# The reviewer tier follows the highest valid grade offered by the summary and
# the PR's labels; garbage degrades to nothing; no grade at all falls back on
# the Co-Ordinator's trivial classification.

assert_eq "summary grade alone is used" \
  "medium" "$(reviewer_complexity "medium" 0)"
assert_eq "label high outranks summary medium (raise-never-lower holds at the decision point)" \
  "high" "$(reviewer_complexity "medium" 0 "high")"
assert_eq "summary high outranks label medium" \
  "high" "$(reviewer_complexity "high" 0 "medium")"
assert_eq "label low does not drag a medium summary down" \
  "medium" "$(reviewer_complexity "medium" 0 "low")"
assert_eq "several labels: the highest wins" \
  "high" "$(reviewer_complexity "" 0 "low" "high" "medium")"
assert_eq "an unknown grade contributes nothing" \
  "low" "$(reviewer_complexity "urgent" 0 "low")"
assert_eq "all-garbage grades fall back to the default tier" \
  "medium" "$(reviewer_complexity "banana" 0 "urgent")"
assert_eq "no grade at all: non-trivial work order defaults to medium" \
  "medium" "$(reviewer_complexity "" 0)"
assert_eq "no grade at all: trivial work order is low by classification" \
  "low" "$(reviewer_complexity "" 1)"
assert_eq "a real grade outranks the trivial fallback" \
  "high" "$(reviewer_complexity "high" 1)"

# --- exclude_blocked_or_void_items / exclude_blocked_or_void_issues / -----------
# --- coordinator_blocked_view, extended to every pre-fetched band -------------
# --- (requirement 3u, issue #320) ----------------------------------------------
#
# Lifted whole out of agent-cycle.sh, the same way
# test/tech-debt-eligibility.test.sh lifts exclude_blocked_or_void_items — a
# change to the real functions is what these assertions exercise, not a
# reimplementation that could drift from them.

extract_function() {  # extract_function <name>
  awk -v fn="$1" '
    $0 ~ ("^" fn "\\(\\) \\{") { on = 1 }
    on                          { print }
    on && /^}$/                 { exit }
  ' "$SCRIPT_DIR/lib/candidate-select.sh"
}

for fn in exclude_blocked_or_void_items exclude_blocked_or_void_issues exclude_decision_pending_items coordinator_blocked_view coordinator_refinements_view; do
  fn_src="$(extract_function "$fn")"
  if [[ "$fn_src" != *"$fn()"* ]]; then
    printf 'FAIL - could not extract %s from agent-cycle.sh (renamed or moved?)\n' "$fn"
    exit 1
  fi
  eval "$fn_src"
done

# --- exclude_blocked_or_void_items applies to every band, not just tech-debt ---
# The function itself is unchanged by requirement 3u — only its call sites
# grew, from `tech_debt` alone to every pre-fetched band but `issues`. Proven
# here against a `findings`-shaped array (a Dependabot alert ref), not a
# tech-debt one, so a future reader can see the exclusion was never
# tech-debt-specific.
finding_cands='[{"ref":"dependabot-alert-1"},{"ref":"dependabot-alert-2"},{"ref":"code-scanning-alert-4"}]'
finding_blocked='[{"repo":"org/a","item":"dependabot-alert-1","ts":"2026-08-01T00:00:00Z"}]'
finding_void='[{"repo":"org/a","item":"dependabot-alert-2","ts":"2026-08-01T00:00:00Z"}]'
out="$(exclude_blocked_or_void_items "$finding_cands" "org/a" "$finding_blocked" "$finding_void")"
assert_eq "a blocked finding is dropped, the same as a blocked tech-debt item" \
  '["code-scanning-alert-4"]' "$(jq -c 'map(.ref)' <<<"$out")"
out="$(exclude_blocked_or_void_items "$finding_cands" "org/b" "$finding_blocked" "$finding_void")"
assert_eq "the same block/void does not reach a different repo's findings" \
  "3" "$(jq 'length' <<<"$out")"

# --- exclude_blocked_or_void_items: a 5th, escalated argument (requirement ---
# --- 34p, issue #2789) drops unconditionally, the same as void -------------
finding_escalated='[{"repo":"org/a","item":"code-scanning-alert-4","ts":"2026-11-02T00:00:00Z"}]'
out="$(exclude_blocked_or_void_items "$finding_cands" "org/a" "$finding_blocked" "$finding_void" "$finding_escalated")"
assert_eq "an escalated item is dropped alongside the blocked/void ones" \
  "0" "$(jq 'length' <<<"$out")"
out="$(exclude_blocked_or_void_items "$finding_cands" "org/b" "$finding_blocked" "$finding_void" "$finding_escalated")"
assert_eq "...but not for a different repo" \
  "3" "$(jq 'length' <<<"$out")"
assert_eq "an omitted 5th argument excludes nothing new (unchanged for existing callers)" \
  '["code-scanning-alert-4"]' \
  "$(jq -c 'map(.ref)' <<<"$(exclude_blocked_or_void_items "$finding_cands" "org/a" "$finding_blocked" "$finding_void")")"
assert_eq "malformed escalated degrades to excluding nothing new" \
  '["code-scanning-alert-4"]' \
  "$(jq -c 'map(.ref)' <<<"$(exclude_blocked_or_void_items "$finding_cands" "org/a" "$finding_blocked" "$finding_void" 'not json')")"

# --- exclude_decision_pending_items: a pending decision withholds the item ---
# --- from Co-Ordinator ranking entirely, but only where some actor — a    ---
# --- Refiner engagement — can later lift it (requirement 36d,            ---
# --- agent-ops#1057, as narrowed by the Reviewer's and the Enabler's own ---
# --- finding on PR #2047) ---
decision_cands='[{"ref":"TD1","source":"tech-debt"},{"ref":"TD2","source":"tech-debt"}]'
decisions_for_a='{"org/a":{"TD1":{"ts":"2026-09-01T00:00:00Z","decision":"use option B"}}}'
td_required='{"tech-debt":"required"}'
out="$(exclude_decision_pending_items "$decision_cands" "org/a" "$decisions_for_a" "$td_required")"
assert_eq "an item with a pending decision, from a non-exempt source, is withheld" \
  '["TD2"]' "$(jq -c 'map(.ref)' <<<"$out")"
out="$(exclude_decision_pending_items "$decision_cands" "org/b" "$decisions_for_a" "$td_required")"
assert_eq "the same decision does not reach a different repo's band" \
  "2" "$(jq 'length' <<<"$out")"
assert_eq "an item with no pending decision is unaffected" \
  '["TD1","TD2"]' "$(jq -c 'map(.ref)' <<<"$(exclude_decision_pending_items "$decision_cands" "org/a" '{}' "$td_required")")"
assert_eq "malformed decisions degrades to unfiltered" "$decision_cands" \
  "$(exclude_decision_pending_items "$decision_cands" "org/a" 'not json' "$td_required")"
assert_eq "malformed policy degrades to unfiltered" "$decision_cands" \
  "$(exclude_decision_pending_items "$decision_cands" "org/a" "$decisions_for_a" 'not json')"
assert_eq "a candidate with no ref is dropped, not crashed on" "0" \
  "$(jq 'length' <<<"$(exclude_decision_pending_items '[{"title":"no ref","source":"tech-debt"}]' "org/a" "$decisions_for_a" "$td_required")")"

# The reachability gate itself (agent-ops#1057, the second round, PR #2047):
# a decision-pending item whose own source resolves `refinement_policy`-exempt
# is kept despite the pending decision — such an item is never a Refiner
# candidate either (`refiner_candidate_items`'s own `exempt($source)` check),
# so withholding it here too would leave no actor able to ever supersede the
# decision, making the withholding permanent rather than one cycle wide.
mc_cands='[{"ref":"pr-1-conflict-abc","source":"merge-conflicts"}]'
mc_decisions='{"org/a":{"pr-1-conflict-abc":{"ts":"2026-09-01T00:00:00Z","decision":"rebase"}}}'
assert_eq "an exempt-source item with a pending decision is kept, not withheld" \
  '["pr-1-conflict-abc"]' \
  "$(jq -c 'map(.ref)' <<<"$(exclude_decision_pending_items "$mc_cands" "org/a" "$mc_decisions" '{}')")"
assert_eq "...also kept when the policy object names other sources but not this one" \
  '["pr-1-conflict-abc"]' \
  "$(jq -c 'map(.ref)' <<<"$(exclude_decision_pending_items "$mc_cands" "org/a" "$mc_decisions" "$td_required")")"
assert_eq "...but withheld once this source's own policy is no longer exempt" \
  "0" "$(jq 'length' <<<"$(exclude_decision_pending_items "$mc_cands" "org/a" "$mc_decisions" '{"merge-conflicts":"preferred"}')")"

# `issues` never calls this (the band pin below), because its decision
# travels as a live-reread comment thread (requirement 18a) rather than
# through decisions_json — but the function itself applies the same
# exclusion regardless of what band shape is handed to it, proven here
# against an issue-shaped `ref` so a future reader can see the restriction to
# non-issue bands is the call site's choice, not a limitation of the function.
iss_decision_cands='[{"ref":"210","source":"issues"},{"ref":"211","source":"issues"}]'
iss_decisions='{"org/a":{"210":{"ts":"2026-09-01T00:00:00Z","decision":"use option B"}}}'
assert_eq "the function itself does not special-case an issue-shaped ref" \
  '["211"]' "$(jq -c 'map(.ref)' <<<"$(exclude_decision_pending_items "$iss_decision_cands" "org/a" "$iss_decisions" '{"issues":"required"}')")"

decision_band_list="$(sed -n 's/^for decision_band in \(.*\); do$/\1/p' "$SCRIPT_DIR/lib/eligibility.sh")"
assert_eq "every pre-fetched band but issues reaches exclude_decision_pending_items" \
  "findings review_feedback abandoned_drafts merge_conflicts dequeued red_heads landing_refusals human_visibility tech_debt" \
  "$decision_band_list"

# --- exclude_blocked_or_void_issues: void is dropped unconditionally ----------
iss_cands='[{"ref":"52","updated_at":"2026-08-01T00:00:00Z"},{"ref":"53","updated_at":"2026-08-01T00:00:00Z"}]'
iss_void='[{"repo":"org/a","item":"53","ts":"2026-07-01T00:00:00Z"}]'
out="$(exclude_blocked_or_void_issues "$iss_cands" "org/a" '[]' "$iss_void")"
assert_eq "a void issue is dropped, exactly like every other band" \
  '["52"]' "$(jq -c 'map(.ref)' <<<"$out")"

# --- exclude_blocked_or_void_issues: only a *stale* block is dropped ----------
# The threshold is requirement 18a's own comparison, already pinned above by
# `needs_mandatory_reread` against the same `blocked_items` output — asserted
# here to *agree* with that mirror on identical fixtures, rather than
# reimplemented as a second, driftable definition of "stale".
cat > "$log" <<'EOF'
{"ts":"2026-07-28T08:00:00Z","event":"attempt-failed","stage":"coordinator","repo":"o/r","item":"52","detail":"waiting on maintainer"}
{"ts":"2026-07-29T10:30:00Z","event":"recheck-clean","repo":"o/r","item":"52"}
EOF
block_52="$(blocked_items "$log" | jq -c '.[0]')"
blocked_52="$(jq -c '[.]' <<<"$block_52")"

stale_cands='[{"ref":"52","updated_at":"2026-07-29T10:00:00Z"}]'
fresh_cands='[{"ref":"52","updated_at":"2026-07-30T00:00:00Z"}]'

assert_eq "a stale blocked issue (per needs_mandatory_reread) is dropped" \
  "false" "$(needs_mandatory_reread "2026-07-29T10:00:00Z" "$block_52")"
assert_eq "  ... and exclude_blocked_or_void_issues drops it too" \
  "0" "$(jq 'length' <<<"$(exclude_blocked_or_void_issues "$stale_cands" "o/r" "$blocked_52" '[]')")"

assert_eq "a fresh blocked issue (per needs_mandatory_reread) is due a re-read" \
  "true" "$(needs_mandatory_reread "2026-07-30T00:00:00Z" "$block_52")"
assert_eq "  ... and exclude_blocked_or_void_issues keeps it, for that re-read" \
  '["52"]' "$(jq -c 'map(.ref)' <<<"$(exclude_blocked_or_void_issues "$fresh_cands" "o/r" "$blocked_52" '[]')")"

# --- exclude_blocked_or_void_issues: an escalated issue gets none of ----------
# --- requirement 18a's live-re-read allowance (requirement 34p, issue #2789) --
# A `fresh_cands` entry (thread moved since the block, ordinarily due a
# re-read) is dropped outright once it is also escalated — the whole point of
# the circuit breaker is that this item's own history is what proves a fresh
# thread will never settle it, so it must not get the allowance back.
iss_escalated='[{"repo":"o/r","item":"52","ts":"2026-11-02T00:00:00Z"}]'
assert_eq "an escalated issue is dropped even though its thread moved" \
  "0" "$(jq 'length' <<<"$(exclude_blocked_or_void_issues "$fresh_cands" "o/r" "$blocked_52" '[]' "$iss_escalated")")"
assert_eq "...but not for a different repo" \
  '["52"]' "$(jq -c 'map(.ref)' <<<"$(exclude_blocked_or_void_issues "$fresh_cands" "o/other" "$blocked_52" '[]' "$iss_escalated")")"
assert_eq "an omitted escalated argument changes nothing for existing callers" \
  '["52"]' "$(jq -c 'map(.ref)' <<<"$(exclude_blocked_or_void_issues "$fresh_cands" "o/r" "$blocked_52" '[]')")"

# --- exclude_blocked_or_void_issues: the general fail-safe terms --------------
assert_eq "the block/void does not apply to a different repo's issues" \
  "1" "$(jq 'length' <<<"$(exclude_blocked_or_void_issues "$stale_cands" "o/other" "$blocked_52" '[]')")"
assert_eq "malformed blocked/void degrades to unfiltered" "$stale_cands" \
  "$(exclude_blocked_or_void_issues "$stale_cands" "o/r" 'not json' 'also not json')"
assert_eq "an issue candidate with no ref is dropped, not crashed on" "0" \
  "$(jq 'length' <<<"$(exclude_blocked_or_void_issues '[{"title":"no ref"}]' "o/r" '[]' '[]')")"

# The void extract past MAX_ARG_STRLEN, delivered on stdin (requirement 4g) —
# the same pin as test/tech-debt-eligibility.test.sh's own oversized-void case,
# proving this new function shares that call's stdin-only delivery rather than
# reintroducing an `--argjson` that would fail open past the cap.
BIG_VOID="$(jq -nc --argjson keep "$iss_void" '
  [range(1300) | {repo: "Poetic-Poems/filler", item: ("R-fill-" + tostring),
                  ts: "2026-07-01T00:00:00Z", detail: ("pad " + ("x" * 80)),
                  event: "item-void"}] + $keep')"
assert_eq "the oversized void fixture really is past MAX_ARG_STRLEN" "1" \
  "$(( $(printf '%s' "$BIG_VOID" | wc -c) > 131072 ))"
assert_eq "a void extract past the argv cap still drops the void issue" \
  '["52"]' "$(jq -c 'map(.ref)' <<<"$(exclude_blocked_or_void_issues "$iss_cands" "org/a" '[]' "$BIG_VOID")")"

# --- coordinator_blocked_view: the Co-Ordinator's own copy is trimmed ---------
rich_blocked='[{"repo":"o/r","item":"52","ts":"2026-08-01T00:00:00Z","detail":"waiting","stage":"coordinator","cycle":"c1","event":"attempt-failed","unblock_condition":"merge #9","recheck_clean_ts":"2026-08-02T00:00:00Z"},{"item":"53","ts":"2026-08-01T00:00:00Z","detail":"d"}]'
out="$(coordinator_blocked_view "$rich_blocked")"
assert_eq "the trimmed view keeps repo/item/ts/detail/recheck_clean_ts" \
  '{"item":"52","ts":"2026-08-01T00:00:00Z","detail":"waiting","repo":"o/r","recheck_clean_ts":"2026-08-02T00:00:00Z"}' \
  "$(jq -c '.[0]' <<<"$out")"
assert_eq "  ... and drops stage/cycle/event/unblock_condition" \
  "false" "$(jq '.[0] | has("stage") or has("cycle") or has("event") or has("unblock_condition")' <<<"$out")"
assert_eq "an entry with no repo/recheck_clean_ts carries neither key" \
  '{"item":"53","ts":"2026-08-01T00:00:00Z","detail":"d"}' "$(jq -c '.[1]' <<<"$out")"
assert_eq "malformed input degrades to the untrimmed array" "not an array" \
  "$(coordinator_blocked_view "not an array")"

# --- coordinator_blocked_view: `detail` is one line, and the list is scoped to
# --- the repositories the cycle engages (agent-ops#1379) ------------------------
long_line="$(head -c 260 /dev/zero | tr '\0' 'L')"
wordy_blocked="$(jq -nc --arg l "$long_line" '[
  {"repo":"o/r","item":"52","ts":"t","detail":("first line of the reason\nsecond line the model never needs\nthird")},
  {"repo":"o/r","item":"53","ts":"t","detail":$l},
  {"repo":"o/r","item":"54","ts":"t","detail":("exactly two hundred bytes " * 8 | .[0:200])},
  {"repo":"o/r","item":"55","ts":"t","detail":null},
  {"repo":"o/r","item":"56","ts":"t"},
  {"repo":"o/gone","item":"57","ts":"t","detail":"a repo the cycle does not engage"},
  {"item":"58","ts":"t","detail":"a fleet-wide block naming no repo"}]')"
out="$(coordinator_blocked_view "$wordy_blocked")"
assert_eq "a multi-line detail keeps its first line only" \
  "first line of the reason" "$(jq -r '.[0].detail' <<<"$out")"
assert_eq "a long line is cut to 200 bytes and marked" \
  "$(head -c 200 <<<"$long_line")…" "$(jq -r '.[1].detail' <<<"$out")"
assert_eq "a line of exactly 200 bytes is kept whole and unmarked" \
  "200 false" "$(jq -r '.[2].detail | "\(utf8bytelength) \(endswith("…"))"' <<<"$out")"
assert_eq "a null detail stays null rather than becoming a string" "null" "$(jq -c '.[3].detail' <<<"$out")"
assert_eq "an entry with no detail at all still carries the key, as before" "null" "$(jq -c '.[4].detail' <<<"$out")"
assert_eq "with no repo array the list is not scoped" "7" "$(jq 'length' <<<"$out")"
scoped="$(coordinator_blocked_view "$wordy_blocked" '[{"slug":"o/r","issues":[]},{"slug":"o/other"}]')"
assert_eq "given the cycle's repo array, only engaged repos' blocks and fleet-wide ones survive" \
  '["52","53","54","55","56","58"]' "$(jq -c '[.[].item]' <<<"$scoped")"
assert_eq "a repo array that will not parse scopes nothing rather than everything" "7" \
  "$(jq 'length' <<<"$(coordinator_blocked_view "$wordy_blocked" 'not json')")"
assert_eq "an empty repo array — a cycle engaging nothing — keeps only fleet-wide blocks" \
  '["58"]' "$(jq -c '[.[].item]' <<<"$(coordinator_blocked_view "$wordy_blocked" '[]')")"

# --- coordinator_blocked_view: a blocked entry already void or 34p- ----------
# --- escalated is dropped too (issue #2937) ----------------------------------
# A project-review/failed-runs/implementation-plan ref carries no pre-fetched
# band of its own for `exclude_blocked_or_void_items`'s own two passes to have
# excluded it from — `blocked` was the one channel still able to hand the
# Co-Ordinator a stale reference to an item the fleet had already accepted
# void, every cycle after the acceptance, forever.
cbv_blocked='[{"repo":"o/r","item":"review-2026-09-21-R-05","ts":"t","detail":"stale"},{"repo":"o/r","item":"53","ts":"t","detail":"still open"},{"repo":"o/r","item":"59","ts":"t","detail":"34p-escalated"},{"item":"58","ts":"t","detail":"a fleet-wide block naming no repo"}]'
cbv_void='[{"repo":"o/r","item":"review-2026-09-21-R-05"}]'
cbv_escalated='[{"repo":"o/r","item":"59"}]'
out="$(coordinator_blocked_view "$cbv_blocked" '[{"slug":"o/r"}]' "$cbv_void" "$cbv_escalated")"
assert_eq "a blocked entry matching the void extract, or the escalated one, is dropped — the rest kept" \
  '["53","58"]' "$(jq -c '[.[].item]' <<<"$out")"
assert_eq "an entry matching a different repo's void is kept" "true" \
  "$(jq -c '[.[].item] | any(. == "53")' <<<"$(coordinator_blocked_view "$cbv_blocked" '[{"slug":"o/r"}]' '[{"repo":"o/other","item":"53"}]' '[]')")"
assert_eq "a repo-less void entry matches every repo, including a candidate's specific one" \
  "false" "$(jq -c '[.[].item] | any(. == "53")' <<<"$(coordinator_blocked_view "$cbv_blocked" '[{"slug":"o/r"}]' '[{"item":"53"}]' '[]')")"
assert_eq "omitting void/escalated entirely (every pre-existing caller) is unaffected" \
  '["review-2026-09-21-R-05","53","59","58"]' \
  "$(jq -c '[.[].item]' <<<"$(coordinator_blocked_view "$cbv_blocked" '[{"slug":"o/r"}]')")"
assert_eq "malformed void/escalated fails open — nothing is dropped on their account" \
  '["review-2026-09-21-R-05","53","59","58"]' \
  "$(jq -c '[.[].item]' <<<"$(coordinator_blocked_view "$cbv_blocked" '[{"slug":"o/r"}]' 'not json' 'also not json')")"

# --- the generic pass covers every pre-fetched band but `issues` -------------
# The band list is inline shell, not a function, so this is the one assertion
# that can hold it to the repo entry it filters. `human_visibility` is the band
# that makes the point: it is assigned into the entry well after the repo loop
# (requirement 38e's read-back), so it is easy to add a band in one place and
# not the other — and a band left off this list keeps handing the Co-Ordinator
# blocked and void candidates it no longer has any `void` list to check them
# against (requirement 3u). `issues` is absent by design: it has its own,
# narrower pass through exclude_blocked_or_void_issues.
band_list="$(sed -n 's/^for eligibility_band in \(.*\); do$/\1/p' "$SCRIPT_DIR/lib/eligibility.sh")"
assert_eq "every pre-fetched band but issues reaches exclude_blocked_or_void_items" \
  "findings review_feedback abandoned_drafts merge_conflicts dequeued red_heads landing_refusals human_visibility tech_debt" \
  "$band_list"

# --- coord_repo_input itself: no `void` key, and a trimmed `blocked` --------
# The build is lifted verbatim out of lib/coordinator-phase.sh (agent-
# cycle.sh's own body until issue #1958), the same way the three
# functions above are: what a repository's own Co-Ordinator engagement is
# handed is the claim requirement 3u makes, and it is made by this block
# rather than by any of them. Issue #587 split the single fleet-wide
# `coordinator_input` into one `coord_repo_input` per repository; this lifts
# the per-repo build directly rather than the `for` loop around it —
# `coord_repo_slug`/`coord_repo_only_json` are set as stand-ins for what the
# loop would otherwise have just computed, the same substitution the old
# fleet-wide test made for `ordered_repos_json`.
ci_src="$(awk '
  /^  coord_repo_blocked_json="\$\(jq -c --arg r "\$coord_repo_slug" \\$/ { on = 1 }
  on                                                                     { print }
  on && /coord_repo_claimed_json"\)"\)"$/                                { exit }
' "$SCRIPT_DIR/lib/coordinator-phase.sh")"
if [[ "$ci_src" != *coord_repo_input=* ]]; then
  printf 'FAIL - could not extract the coord_repo_input build from lib/coordinator-phase.sh\n'
  exit 1
fi
# All are consumed by the eval'd block, which shellcheck cannot see into —
# as is `coord_repo_input`, which that block is what assigns.
# shellcheck disable=SC2034
{
  coordinator_blocked_json="$(coordinator_blocked_view "$rich_blocked")"
  coord_repo_slug="o/r"
  coord_repo_only_json='[{"slug":"o/r"}]'
  refinements_json='{}'
  claimed_json='[]'
  implementer_model_default="claude-sonnet-5"
  implementer_model_trivial="claude-haiku-4-5-20251001"
  pr_label="autonomous-agent"
  candidates_max=3
  refinement_policy_json='{}'
}
eval "$ci_src"
# shellcheck disable=SC2154
assert_eq "a repository's own Co-Ordinator input carries no void key at all" \
  "false" "$(jq 'has("void")' <<<"$coord_repo_input")"
assert_eq "  ... and its blocked entries are the trimmed view, this repo's own plus any fleet-wide one" \
  '{"item":"52","ts":"2026-08-01T00:00:00Z","detail":"waiting","repo":"o/r","recheck_clean_ts":"2026-08-02T00:00:00Z"}' \
  "$(jq -c '.blocked[0]' <<<"$coord_repo_input")"
assert_eq "  ... with no stage/cycle/event/unblock_condition surviving" \
  "false" \
  "$(jq '.blocked | any(has("stage") or has("cycle") or has("event") or has("unblock_condition"))' \
     <<<"$coord_repo_input")"

# --- latest_issues_excluded (requirement 33, review decisions on -------------
# --- agent-ops#452 concerns 1 and 3) ------------------------------------------
#
# test/issues-excluded-wiring.test.sh already drives this function indirectly,
# through agent-cycle.sh's on-change comparison; this pins the extractor
# itself, the seam that comparison depends on. Lines are produced by the real
# `log_event` (agent-cycle.sh), lifted whole the same way
# test/log-event.test.sh does, rather than hand-written — a payload-shape
# change in `log_event` would otherwise silently degrade on-change logging to
# always-log without any test here noticing.

# The one-liner case (`log_event() { log_event_append …; }`, issue #967) closes
# on its own opening line; a multi-line body closes on a `}` back at column 0.
cycle_log_event_src="$(awk '
  /^log_event\(\) \{/ { on = 1; opener = 1 }
  on {
    print
    if ($0 == "}" || (opener && $0 ~ /;[[:space:]]*\}[[:space:]]*$/)) exit
    opener = 0
  }
' "$SCRIPT_DIR/agent-cycle.sh")"
if [[ "$cycle_log_event_src" != *'log_event_append'* ]]; then
  printf 'FAIL - could not extract log_event from agent-cycle.sh (renamed or moved?)\n'
  exit 1
fi

# emit_issues_excluded <log-file> <ts> <repo> <excluded-json> — append one
# real issues-excluded event, via the real log_event (and the real
# lib/log-event.sh it wraps), with a caller-chosen timestamp so ordering can
# be asserted independently of file order.
emit_issues_excluded() {
  local log="$1" ts="$2" repo="$3" excluded="$4"
  (
    set -euo pipefail
    # shellcheck source=lib/log-event.sh
    . "$SCRIPT_DIR/lib/log-event.sh"
    # shellcheck disable=SC2034  # read by the eval'd log_event body.
    cycle_id="test-cycle" node_name="test-node" log_file="$log"
    eval "$cycle_log_event_src"
    log_event "issues-excluded" "$(jq -nc --arg r "$repo" --argjson ex "$excluded" \
      '{repo: $r, count: ($ex | length), excluded: $ex}')"
    # log_event stamps its own `ts`; overwrite it with the caller's, the
    # same way the file-order tests above need a controlled timestamp rather
    # than whatever real time the write happened to land on.
    sed -i "\$s/\"ts\":\"[^\"]*\"/\"ts\":\"$ts\"/" "$log"
  )
}

issues_excluded_log="$tmp_dir/issues-excluded-log.jsonl"

: > "$issues_excluded_log"
assert_eq "missing log yields an empty map" "{}" \
  "$(latest_issues_excluded "$tmp_dir/nonexistent.jsonl")"
assert_eq "empty log yields an empty map" "{}" \
  "$(latest_issues_excluded "$issues_excluded_log")"

emit_issues_excluded "$issues_excluded_log" "2026-08-15T10:00:00Z" "o/r" \
  '[{"number":125,"reason":"assigned"}]'
assert_eq "a single event's excluded array is read back for its repo" \
  '[{"number":125,"reason":"assigned"}]' \
  "$(latest_issues_excluded "$issues_excluded_log" | jq -c '.["o/r"]')"

# Latest-per-repo wins by ts, regardless of file order — the same convention
# blocked_items' own "latest event wins regardless of file order" case above
# asserts for that extractor.
: > "$issues_excluded_log"
emit_issues_excluded "$issues_excluded_log" "2026-08-15T10:00:00Z" "o/order" \
  '[{"number":1,"reason":"assigned"}]'
emit_issues_excluded "$issues_excluded_log" "2026-08-14T09:00:00Z" "o/order" \
  '[{"number":2,"reason":"blocked-label"}]'
assert_eq "the latest ts wins regardless of file order" \
  '[{"number":1,"reason":"assigned"}]' \
  "$(latest_issues_excluded "$issues_excluded_log" | jq -c '.["o/order"]')"

# An event logged without an excluded field (should not arise from the real
# caller, but the extractor must not crash on it) reads as [].
: > "$issues_excluded_log"
printf '{"ts":"2026-08-15T10:00:00Z","event":"issues-excluded","repo":"o/bare"}\n' \
  >> "$issues_excluded_log"
assert_eq "an event without excluded reads as an empty array" "[]" \
  "$(latest_issues_excluded "$issues_excluded_log" | jq -c '.["o/bare"]')"

# A repo-less event (should not arise from the real caller either) is
# ignored rather than corrupting the map under a blank key.
: > "$issues_excluded_log"
printf '{"ts":"2026-08-15T10:00:00Z","event":"issues-excluded","excluded":[{"number":1,"reason":"assigned"}]}\n' \
  >> "$issues_excluded_log"
assert_eq "a repo-less event is ignored" "{}" \
  "$(latest_issues_excluded "$issues_excluded_log")"

# A second repo is tracked independently of the first.
: > "$issues_excluded_log"
emit_issues_excluded "$issues_excluded_log" "2026-08-15T10:00:00Z" "o/a" \
  '[{"number":1,"reason":"assigned"}]'
emit_issues_excluded "$issues_excluded_log" "2026-08-15T10:00:00Z" "o/b" \
  '[{"number":2,"reason":"blocked-label"}]'
assert_eq "two repos are tracked independently" "2" \
  "$(latest_issues_excluded "$issues_excluded_log" | jq 'length')"
assert_eq "  ... o/a's own entry" '[{"number":1,"reason":"assigned"}]' \
  "$(latest_issues_excluded "$issues_excluded_log" | jq -c '.["o/a"]')"
assert_eq "  ... o/b's own entry" '[{"number":2,"reason":"blocked-label"}]' \
  "$(latest_issues_excluded "$issues_excluded_log" | jq -c '.["o/b"]')"

# --- draft_obsolete_flags (issue #413, WI-10) -----------------------------
flags_log="$tmp_dir/draft-obsolete-flags-log.jsonl"

assert_eq "missing log yields no flags" "[]" "$(draft_obsolete_flags "$tmp_dir/nonexistent.jsonl")"
: > "$flags_log"
assert_eq "empty log yields no flags" "[]" "$(draft_obsolete_flags "$flags_log")"

printf '{"ts":"2026-08-14T06:00:00Z","cycle":"c1","node":"node-2","event":"draft-obsolete-flagged","repo":"o/r","item":"pr-92-abandoned-abc123","pr":92,"evidence":{"ref":"main","path":"X.md","expect":"present"}}\n' \
  >> "$flags_log"
assert_eq "a well-formed flag is carried through in full" \
  '{"repo":"o/r","item":"pr-92-abandoned-abc123","pr":92,"evidence":{"ref":"main","path":"X.md","expect":"present"},"cycle":"c1","node":"node-2","ts":"2026-08-14T06:00:00Z"}' \
  "$(draft_obsolete_flags "$flags_log" | jq -c '.[0]')"

# A flag is a fact, not a state — every occurrence is kept, unlike
# blocked_items/void_items' latest-wins pairing, since nothing ever retracts
# one (see the function's own comment).
printf '{"ts":"2026-08-15T09:00:00Z","cycle":"c2","node":"node-1","event":"draft-obsolete-flagged","repo":"o/r","item":"pr-92-abandoned-abc123","pr":92,"evidence":{"ref":"main","path":"X.md","expect":"present"}}\n' \
  >> "$flags_log"
assert_eq "a second flag for the same item is kept alongside the first, not overwriting it" \
  "2" "$(draft_obsolete_flags "$flags_log" | jq 'length')"

# An event missing repo or item is dropped, same discipline as
# first_seen_known_items above.
: > "$flags_log"
printf '{"ts":"2026-08-14T06:00:00Z","event":"draft-obsolete-flagged","item":"pr-92-abandoned-abc123"}\n' \
  >> "$flags_log"
printf '{"ts":"2026-08-14T06:00:00Z","event":"draft-obsolete-flagged","repo":"o/r"}\n' \
  >> "$flags_log"
assert_eq "an event with no repo or no item is dropped" "0" "$(draft_obsolete_flags "$flags_log" | jq 'length')"

# An event of any other type is not mistaken for a flag.
: > "$flags_log"
printf '{"ts":"2026-08-14T06:00:00Z","event":"item-void","repo":"o/r","item":"pr-92-abandoned-abc123"}\n' \
  >> "$flags_log"
assert_eq "an unrelated event type is ignored" "0" "$(draft_obsolete_flags "$flags_log" | jq 'length')"

printf '\n'
if (( failures > 0 )); then
  printf '%d assertion(s) failed\n' "$failures"
  exit 1
fi
printf 'all assertions passed\n'

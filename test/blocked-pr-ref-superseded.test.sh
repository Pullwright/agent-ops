#!/usr/bin/env bash
#
# test/blocked-pr-ref-superseded.test.sh — regression test for issue #2853:
# a blocked `pr-<n>-conflict-<head-sha>`/`-superseded-`/`-dequeued-`/
# `-redhead-`/`-abandoned-` ref that a fresh push has superseded must retire
# from the open-blocked set outright, not merely from this cycle's
# Enabler-eligible one.
#
# Before this fix, `lib/eligibility.sh`'s `stale_enabler_refs_json` filter
# (requirement 35e) only ever narrowed the Enabler's own eligible set for one
# cycle — the underlying `attempt-failed` block itself was never cleared, so
# a PR that kept getting rebased or re-pushed (the merge-conflict gather's
# own head-SHA scoping means each push mints a fresh ref rather than
# reusing the old one) minted a brand-new blocked entry every time while the
# old ones sat in `open_blocked_items` forever — the shape PR #2437
# accumulated 7+ of in the issue's own evidence. This is the "Superseded
# SHA-scoped PR-ref blocks retire outright" block added to
# `compute_enabler_eligible_set` (lib/eligibility.sh) to close that gap: it
# writes a real `unblocked` event (`by: "superseded"`) for every blocked item
# of those five shapes absent from this cycle's own live gather, the same
# test `stale_enabler_refs_json` already performs, just applied to the raw
# open-blocked set rather than to the threshold-gated Enabler-eligible one.
#
# The block is lifted verbatim out of lib/eligibility.sh, the way
# test/void-retire-wiring.test.sh and test/pr-claim-exclusion.test.sh lift
# theirs, so these assertions are about the shipped code rather than a copy
# of its logic — and `open_blocked_items` (lib/cycle-state.sh) is run for
# real afterwards, against a real log file the extracted block actually
# wrote to, so the test proves the full round trip: detect superseded ->
# log `unblocked` -> `open_blocked_items` no longer reports it.
#
# No test framework is used (none exists elsewhere in this repo). Run
# directly:
#
#   ./test/blocked-pr-ref-superseded.test.sh
#
# Exit status is 0 iff every assertion passed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# shellcheck source=lib/log-event.sh
. "$SCRIPT_DIR/lib/log-event.sh"
# shellcheck source=lib/cycle-state.sh
. "$SCRIPT_DIR/lib/cycle-state.sh"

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

extract_block() {
  local start_re="$1" end_re="$2" file="$3"
  BLOCK_START_RE="$start_re" BLOCK_END_RE="$end_re" awk '
    $0 ~ ENVIRON["BLOCK_START_RE"] { on = 1 }
    on                             { print }
    on && $0 ~ ENVIRON["BLOCK_END_RE"] { exit }
  ' "$file"
}

superseded_block="$(extract_block \
  '^# --- Superseded SHA-scoped PR-ref blocks retire outright \(issue #2853\) ---$' \
  '^fi$' "$SCRIPT_DIR/lib/eligibility.sh")"
if [[ -z "$superseded_block" ]] || [[ "$superseded_block" != *"blocked_pr_ref_superseded_json"* ]]; then
  echo "FAIL - could not extract the superseded-block-retirement block from lib/eligibility.sh — has it moved or been reworded?" >&2
  exit 1
fi

# The regex this block tests against is named (`PR_REF_LIVENESS_RE`)
# precisely so it is shared with `stale_enabler_refs_json` rather than
# re-derived — read here off the shipped file rather than duplicated, so a
# future change to the shape still exercises the real value.
PR_REF_LIVENESS_RE="$(awk -F"'" '/^PR_REF_LIVENESS_RE=/ { print $2; exit }' "$SCRIPT_DIR/lib/eligibility.sh")"
if [[ -z "$PR_REF_LIVENESS_RE" ]]; then
  echo "FAIL - could not read PR_REF_LIVENESS_RE out of lib/eligibility.sh" >&2
  exit 1
fi

# run_superseded_block <log-file> <blocked-json> <live-pr-refs-json> [dry-run]
#                      [fresh-slugs-json]
# Writes attempt-failed events for every item named in BLOCKED_JSON into
# LOG_FILE (and a union_log starting identical to it — the shape a real
# cycle's union_log already has by the time compute_band_eligibility runs),
# then evals the real block with a real `log_event` (log_event_append,
# genuinely appending, not a test double that only records call text) so the
# assertions below read `open_blocked_items` back off what the block itself
# wrote.
#
# FRESH-SLUGS-JSON is `fresh_gather_slugs_json` — the repos whose bands this
# cycle actually read (requirement 48). It defaults to every slug BLOCKED_JSON
# names, the "every repo was gathered fresh" case, so each assertion below
# that is about the liveness test itself is not silently also testing the
# freshness gate; the gate has its own cases at the end.
run_superseded_block() {
  local log="$1" blocked="$2" live="$3" dry="${4:-0}"
  # `${5-…}`, not `${5:-…}`: an explicitly empty argument is the
  # never-derived-snapshot case the fail-open assertion below exercises, and
  # must not be replaced by the default the way an omitted one is.
  local fresh="${5-$(jq -c '[.[] | .repo // ""] | unique' <<<"$blocked")}"
  local union="$tmp_dir/union-$$_$RANDOM.jsonl"
  : > "$log"
  # A fixed, long-past `ts` — never `log_event_append`'s own "now" — so the
  # `unblocked` event the block below writes (necessarily stamped at the
  # real current time) is unambiguously later: `LATEST_UNRESOLVED_JQ`'s own
  # clearing test is `.ts > $e.ts`, strict, and two events minted in the same
  # wall-clock second (as two `log_event_append` calls moments apart in a
  # test would otherwise be) would tie and leave the block standing for a
  # reason that has nothing to do with the block under test.
  while IFS=$'\t' read -r r i; do
    [[ -n "$i" ]] || continue
    jq -nc --arg r "$r" --arg i "$i" \
      '{ts: "2020-01-01T00:00:00Z", cycle: "test-cycle", node: "test-node",
        event: "attempt-failed", repo: $r, item: $i, detail: "test"}' >> "$log"
  done < <(jq -r '.[] | [(.repo // ""), .item] | @tsv' <<<"$blocked" 2>/dev/null)
  cp "$log" "$union"

  # shellcheck disable=SC2034  # read by the eval'd block below.
  log_file="$log" union_log="$union" DRY_RUN="$dry" \
    blocked_json="$blocked" live_pr_refs_json="$live" \
    fresh_gather_slugs_json="$fresh"
  # shellcheck disable=SC2317,SC2329
  guard_warn() { :; }
  # shellcheck disable=SC2317,SC2329
  log_event() { log_event_append "$log_file" cycle "test-cycle" "test-node" "$@"; }
  eval "$superseded_block"

  open_blocked_items "$union"
}

# --- PR #2437's own shape: several superseded refs plus one current one -------
blocked='[
  {"repo": "o/r", "item": "pr-2437-conflict-aaaaaaaaaaaa", "ts": "2026-11-01T00:00:00Z"},
  {"repo": "o/r", "item": "pr-2437-conflict-bbbbbbbbbbbb", "ts": "2026-11-02T00:00:00Z"},
  {"repo": "o/r", "item": "pr-2437-abandoned-cccccccccccc", "ts": "2026-11-03T00:00:00Z"},
  {"repo": "o/r", "item": "pr-2437-conflict-dddddddddddd", "ts": "2026-11-04T00:00:00Z"},
  {"repo": "o/r", "item": "TD999", "ts": "2026-11-01T00:00:00Z"}
]'
live='["o/r#pr-2437-conflict-dddddddddddd"]'
open_after="$(run_superseded_block "$tmp_dir/log1.jsonl" "$blocked" "$live")"

assert_eq "a superseded conflict ref no longer appears in open_blocked_items" "0" \
  "$(jq '[.[] | select(.item == "pr-2437-conflict-aaaaaaaaaaaa")] | length' <<<"$open_after")"
assert_eq "  ... neither does a second superseded conflict ref for the same PR" "0" \
  "$(jq '[.[] | select(.item == "pr-2437-conflict-bbbbbbbbbbbb")] | length' <<<"$open_after")"
assert_eq "  ... nor a superseded abandoned-draft ref for the same PR" "0" \
  "$(jq '[.[] | select(.item == "pr-2437-abandoned-cccccccccccc")] | length' <<<"$open_after")"
assert_eq "the current ref (still in this cycle's own live gather) stays blocked" "1" \
  "$(jq '[.[] | select(.item == "pr-2437-conflict-dddddddddddd")] | length' <<<"$open_after")"
assert_eq "an unrelated blocked item kind (tech-debt) is untouched" "1" \
  "$(jq '[.[] | select(.item == "TD999")] | length' <<<"$open_after")"

# --- The retirement is a real, durable `unblocked` event, not an in-memory --
# --- filter, and is attributed so it reads distinctly from every other -----
# --- clearance reason this pipeline already writes -------------------------
log_superseded_events="$(grep -c '"event":"unblocked"' "$tmp_dir/log1.jsonl" 2>/dev/null || echo 0)"
assert_eq "three unblocked events are written (one per superseded ref)" "3" "$log_superseded_events"
assert_eq "each is attributed by: \"superseded\"" "3" \
  "$(jq -s '[.[] | select(.event == "unblocked" and .by == "superseded")] | length' "$tmp_dir/log1.jsonl")"

# --- The superseded shape family: conflict/superseded/dequeued/redhead/ ----
# --- abandoned all retire the same way -------------------------------------
family_blocked='[
  {"repo": "o/r", "item": "pr-9-superseded-111111111111", "ts": "2026-11-01T00:00:00Z"},
  {"repo": "o/r", "item": "pr-9-dequeued-222222222222", "ts": "2026-11-01T00:00:00Z"},
  {"repo": "o/r", "item": "pr-9-redhead-333333333333", "ts": "2026-11-01T00:00:00Z"}
]'
family_after="$(run_superseded_block "$tmp_dir/log2.jsonl" "$family_blocked" '[]')"
assert_eq "an absent-from-the-live-gather superseded ref retires" "0" \
  "$(jq 'length' <<<"$family_after")"

# --- A ref still in this cycle's own gather is not touched even when it ----
# --- is the only blocked item (no other shape to mask the survival) --------
live_only_blocked='[{"repo": "o/r", "item": "pr-40-conflict-444444444444", "ts": "2026-11-01T00:00:00Z"}]'
live_only_after="$(run_superseded_block "$tmp_dir/log3.jsonl" "$live_only_blocked" \
  '["o/r#pr-40-conflict-444444444444"]')"
assert_eq "a live ref is never retired" "1" "$(jq 'length' <<<"$live_only_after")"

# --- Fail-open degradation: never retiring is the safe direction -----------
# A jq failure deriving the live set (never simply "nothing is live", which
# is the genuine, meaningful empty-array case asserted below) must leave
# every block standing rather than mark the whole fleet superseded.
failed_live_after="$(run_superseded_block "$tmp_dir/log4.jsonl" "$blocked" "")"
assert_eq "an empty (never-derived) live set leaves every block standing" "5" \
  "$(jq 'length' <<<"$failed_live_after")"

# A PR fully resolved — no longer conflicted, abandoned, dequeued or red at
# all — supersedes its blocked ref exactly as a moved head does: absent from
# the live set either way, genuinely `[]` rather than a failed derivation.
resolved_after="$(run_superseded_block "$tmp_dir/log5.jsonl" "$blocked" '[]')"
assert_eq "a resolved PR's now-stale refs are dropped too" "1" \
  "$(jq 'length' <<<"$resolved_after")"
assert_eq "  ... leaving only the unrelated tech-debt item" "TD999" \
  "$(jq -r '.[0].item' <<<"$resolved_after")"

# --- --dry-run makes no durable write -----------------------------------
dry_after="$(run_superseded_block "$tmp_dir/log6.jsonl" "$blocked" "$live" 1)"
assert_eq "--dry-run leaves every block standing (no event is written)" "5" \
  "$(jq 'length' <<<"$dry_after")"

# --- Requirement 48's freshness gate: "unknown decides nothing" ------------
# Under requirement 48 exactly one repo per node per cycle is gathered fresh;
# the rest replay `expensive_gather_cache_load`'s capture, and one with no
# valid cache to replay contributes *empty* PR bands — identical, in
# `live_pr_refs_json`, to a repo whose every PR really has been resolved.
# Retiring on that would clear every SHA-scoped PR-ref block the repo holds
# while each of its PRs is still conflicted at exactly the head SHA named, and
# no later gather re-mints the block (it re-mints only the ref), so the cost
# is a whole rediscovery engagement. The retirement is therefore scoped to the
# slugs this cycle genuinely read.
unread_after="$(run_superseded_block "$tmp_dir/log7.jsonl" "$blocked" '[]' 0 '[]')"
assert_eq "a repo whose bands were not read this cycle retires nothing" "5" \
  "$(jq 'length' <<<"$unread_after")"
assert_eq "  ... and writes no unblocked event at all" "0" \
  "$(grep -c '"event":"unblocked"' "$tmp_dir/log7.jsonl" 2>/dev/null || true)"

# The gate is per-repo, not all-or-nothing: a fresh repo's superseded refs
# retire in the same pass that leaves an unread repo's standing.
mixed_blocked='[
  {"repo": "o/fresh", "item": "pr-1-conflict-aaaaaaaaaaaa", "ts": "2026-11-01T00:00:00Z"},
  {"repo": "o/cached", "item": "pr-2-conflict-bbbbbbbbbbbb", "ts": "2026-11-01T00:00:00Z"}
]'
mixed_after="$(run_superseded_block "$tmp_dir/log8.jsonl" "$mixed_blocked" '[]' 0 '["o/fresh"]')"
assert_eq "the gathered repo's superseded ref still retires" "0" \
  "$(jq '[.[] | select(.repo == "o/fresh")] | length' <<<"$mixed_after")"
assert_eq "  ... while the un-gathered repo's ref is left standing" "1" \
  "$(jq '[.[] | select(.repo == "o/cached")] | length' <<<"$mixed_after")"

# Fail-open on the freshness snapshot itself, the same direction the live-set
# derivation takes: a jq failure deriving it must retire nothing, never treat
# every repo as gathered.
unfresh_failed_after="$(run_superseded_block "$tmp_dir/log9.jsonl" "$blocked" "$live" 0 "")"
assert_eq "an empty (never-derived) freshness snapshot leaves every block standing" "5" \
  "$(jq 'length' <<<"$unfresh_failed_after")"

if (( failures > 0 )); then
  printf '%d assertion(s) failed\n' "$failures"
  exit 1
fi
printf 'All assertions passed.\n'

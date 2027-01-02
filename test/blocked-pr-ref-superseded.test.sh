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
#                      [gather-ok-json]
# Writes attempt-failed events for every item named in BLOCKED_JSON into
# LOG_FILE (and a union_log starting identical to it — the shape a real
# cycle's union_log already has by the time compute_band_eligibility runs),
# then evals the real block with a real `log_event` (log_event_append,
# genuinely appending, not a test double that only records call text) so the
# assertions below read `open_blocked_items` back off what the block itself
# wrote.
#
# GATHER-OK-JSON is `pr_ref_gather_ok_json` — the `<slug>|<shape>` pairs whose
# own gather succeeded this cycle, which `lib/eligibility.sh` builds by reading
# each gather's `$cycle_dir/<source>-<safe>.ok` marker. It defaults to every
# pair BLOCKED_JSON names, the "every gather succeeded" case, so each
# assertion below that is about the liveness test itself is not silently also
# testing the gather gate; the gate has its own cases at the end.
run_superseded_block() {
  local log="$1" blocked="$2" live="$3" dry="${4:-0}"
  # `${5-…}`, not `${5:-…}`: an explicitly empty argument is the
  # no-marker-at-all case the assertions below exercise, and must not be
  # replaced by the default the way an omitted one is.
  local gather_ok="${5-$(jq -c '[.[] | (.repo // "") + "|" + ((.item | split("-"))[-2] // "")] | unique' <<<"$blocked")}"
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
    blocked_json="$blocked" live_pr_refs_raw_json="$live" \
    pr_ref_gather_ok_json="$gather_ok"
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
# This case turns entirely on the gather markers (supplied by the helper's
# default here): `[]` means "resolved" only because every gather reported in
# and still returned nothing. Strip those markers and the identical input is
# the rate-limited-read case asserted further down, where nothing may retire.
resolved_after="$(run_superseded_block "$tmp_dir/log5.jsonl" "$blocked" '[]')"
assert_eq "a resolved PR's now-stale refs are dropped too" "1" \
  "$(jq 'length' <<<"$resolved_after")"
assert_eq "  ... leaving only the unrelated tech-debt item" "TD999" \
  "$(jq -r '.[0].item' <<<"$resolved_after")"

# --- --dry-run makes no durable write -----------------------------------
dry_after="$(run_superseded_block "$tmp_dir/log6.jsonl" "$blocked" "$live" 1)"
assert_eq "--dry-run leaves every block standing (no event is written)" "5" \
  "$(jq 'length' <<<"$dry_after")"

# --- "Unknown is not gone": the gather-succeeded precondition --------------
# A PR band is `[]` indistinguishably when nothing is in that state, when the
# `gh` read failed, when the source is not configured, and when the repo was
# narrowed out by `--repo` or requirement 48's own gather rotation. Retiring
# on the bare absence would, after one rate-limited read, durably unblock
# every still-genuinely-conflicted ref in the log — and no later gather
# re-mints the *block* (it re-mints only the ref), so the cost is a whole
# rediscovery engagement on the very item the block existed to stop being
# selected. So the retirement reads each gather's own
# `$cycle_dir/<source>-<safe>.ok` marker, the same evidence
# `void_liveness_actioned` gates the void side of these shapes on, under the
# same rule: a repo+shape with no marker decides nothing.
unread_after="$(run_superseded_block "$tmp_dir/log7.jsonl" "$blocked" '[]' 0 '[]')"
assert_eq "no gather reported in: every block stands, none retires" "5" \
  "$(jq 'length' <<<"$unread_after")"
assert_eq "  ... and no unblocked event is written at all" "0" \
  "$(grep -c '"event":"unblocked"' "$tmp_dir/log7.jsonl" 2>/dev/null || true)"

# The gate is per repo, not all-or-nothing — one repo's failed read must not
# strand another's retirement, nor vice versa. (This is also the `--repo`
# path: a repo narrowed out of `ordered_repos_json` mints no marker, so its
# blocks are left undecided rather than retired.)
mixed_blocked='[
  {"repo": "o/gathered", "item": "pr-1-conflict-aaaaaaaaaaaa", "ts": "2026-11-01T00:00:00Z"},
  {"repo": "o/failed", "item": "pr-2-conflict-bbbbbbbbbbbb", "ts": "2026-11-01T00:00:00Z"}
]'
mixed_after="$(run_superseded_block "$tmp_dir/log8.jsonl" "$mixed_blocked" '[]' 0 \
  '["o/gathered|conflict"]')"
assert_eq "the repo whose gather succeeded still retires its superseded ref" "0" \
  "$(jq '[.[] | select(.repo == "o/gathered")] | length' <<<"$mixed_after")"
assert_eq "  ... while the repo whose read failed keeps its block" "1" \
  "$(jq '[.[] | select(.repo == "o/failed")] | length' <<<"$mixed_after")"

# And per *shape*, not merely per repo: each of the five has its own gather,
# and a `dequeued` read failing says nothing about the `conflict` one that
# succeeded in the same repo on the same cycle.
shape_blocked='[
  {"repo": "o/r", "item": "pr-3-conflict-cccccccccccc", "ts": "2026-11-01T00:00:00Z"},
  {"repo": "o/r", "item": "pr-3-dequeued-dddddddddddd", "ts": "2026-11-01T00:00:00Z"},
  {"repo": "o/r", "item": "pr-3-abandoned-eeeeeeeeeeee", "ts": "2026-11-01T00:00:00Z"}
]'
shape_after="$(run_superseded_block "$tmp_dir/log9.jsonl" "$shape_blocked" '[]' 0 \
  '["o/r|conflict", "o/r|abandoned"]')"
assert_eq "the shapes whose gathers reported in retire" "0" \
  "$(jq '[.[] | select((.item | test("conflict|abandoned")))] | length' <<<"$shape_after")"
assert_eq "  ... and the one whose gather did not is left standing" "1" \
  "$(jq '[.[] | select((.item | test("dequeued")))] | length' <<<"$shape_after")"

# `conflict` and `superseded` are both minted by gather-merge-conflicts.sh, so
# its single marker licenses the pair — the same pairing
# `VOID_LIVENESS_MERGE_CONFLICT_RE` already makes on the void side.
pair_blocked='[
  {"repo": "o/r", "item": "pr-4-conflict-ffffffffffff", "ts": "2026-11-01T00:00:00Z"},
  {"repo": "o/r", "item": "pr-4-superseded-999999999999", "ts": "2026-11-01T00:00:00Z"}
]'
pair_after="$(run_superseded_block "$tmp_dir/log10.jsonl" "$pair_blocked" '[]' 0 \
  '["o/r|conflict", "o/r|superseded"]')"
assert_eq "one merge-conflicts marker retires both of its shapes" "0" \
  "$(jq 'length' <<<"$pair_after")"

# --- The raw-gather snapshot, not `ordered_repos_json`'s post-claim- -------
# --- exclusion bands, is what the retirement tests liveness against --------
# (PR #3312's own review round). `exclude_claimed_prs` (lib/candidate-
# gather.sh) drops a candidate another node holds the PR-keyed claim on from
# `ordered_repos_json`'s `merge_conflicts`/`dequeued`/`red_heads`/
# `abandoned_drafts` bands before this function ever sees them — so a ref
# that is genuinely still alive, merely claimed elsewhere this cycle, reads
# exactly like a superseded one to anything testing liveness off those bands.
# This lifts the *combined* gather-ok/retirement block — both loops,
# starting above `pr_ref_gather_ok_json` and ending at the retirement's own
# closing `fi` — rather than just the inner block `run_superseded_block`
# exercises above, because the defect is in how `live_pr_refs_raw_json` itself
# gets built from `$cycle_dir`'s raw per-gather files, not in how the
# retirement consumes it once built.
full_block="$(extract_block \
  '^# --- Which repo\+shape pairs this cycle.s gathers can actually speak for, ---$' \
  '^fi$' "$SCRIPT_DIR/lib/eligibility.sh")"
if [[ -z "$full_block" ]] || [[ "$full_block" != *"pr_ref_gather_ok_json"* ]] \
   || [[ "$full_block" != *"live_pr_refs_raw_json"* ]]; then
  echo "FAIL - could not extract the combined gather-ok/retirement block from lib/eligibility.sh — has it moved or been reworded?" >&2
  exit 1
fi

# run_full_retirement_block <log-file> <blocked-json> <ordered-repos-json> <raw-merge-conflicts-json>
# ORDERED-REPOS-JSON stands in for the post-`exclude_claimed_prs` bands a real
# cycle hands `compute_band_eligibility`; RAW-MERGE-CONFLICTS-JSON is written
# to this invocation's own `$cycle_dir/merge-conflicts-o_r.json`, standing in
# for `gather_merge_conflicts`'s own pre-exclusion output (lib/candidate-
# select.sh) — the two are free to disagree, which is exactly the claim-
# exclusion scenario under test.
run_full_retirement_block() {
  local log="$1" blocked="$2" ordered="$3" raw_mc="$4"
  local cdir union
  cdir="$tmp_dir/full-cycle-$$_$RANDOM"
  mkdir -p "$cdir"
  union="$tmp_dir/union-full-$$_$RANDOM.jsonl"
  : > "$log"
  while IFS=$'\t' read -r r i; do
    [[ -n "$i" ]] || continue
    jq -nc --arg r "$r" --arg i "$i" \
      '{ts: "2020-01-01T00:00:00Z", cycle: "test-cycle", node: "test-node",
        event: "attempt-failed", repo: $r, item: $i, detail: "test"}' >> "$log"
  done < <(jq -r '.[] | [(.repo // ""), .item] | @tsv' <<<"$blocked" 2>/dev/null)
  cp "$log" "$union"

  : > "$cdir/merge-conflicts-o_r.ok"
  printf '%s' "$raw_mc" > "$cdir/merge-conflicts-o_r.json"

  # shellcheck disable=SC2034  # read by the eval'd block below.
  log_file="$log" union_log="$union" DRY_RUN=0 \
    blocked_json="$blocked" ordered_repos_json="$ordered" cycle_dir="$cdir"
  # shellcheck disable=SC2317,SC2329
  guard_warn() { :; }
  # shellcheck disable=SC2317,SC2329
  log_event() { log_event_append "$log_file" cycle "test-cycle" "test-node" "$@"; }
  eval "$full_block"

  open_blocked_items "$union"
}

claim_blocked='[{"repo": "o/r", "item": "pr-2437-conflict-dddddddddddd", "ts": "2026-11-04T00:00:00Z"}]'
# `ordered_repos_json` carries an *empty* merge_conflicts band for o/r — the
# shape `exclude_claimed_prs` leaves behind once a peer node's Co-Ordinator
# takes the PR-keyed claim on PR #2437 (lib/coordinator-phase.sh) — while the
# raw gather file still shows the identical ref alive, because the gather
# itself never stopped seeing it.
claimed_after="$(run_full_retirement_block "$tmp_dir/log11.jsonl" "$claim_blocked" \
  '[{"slug": "o/r", "merge_conflicts": [], "dequeued": [], "red_heads": [], "abandoned_drafts": []}]' \
  '[{"ref": "pr-2437-conflict-dddddddddddd", "number": 2437}]')"
assert_eq "a ref only missing from ordered_repos_json because a peer claimed its PR stays blocked" "1" \
  "$(jq '[.[] | select(.item == "pr-2437-conflict-dddddddddddd")] | length' <<<"$claimed_after")"

# The contrasting, genuine case: nothing claimed it and the raw gather itself
# no longer reports the ref either — retirement must still fire, proving the
# fix does not simply stop retiring anything.
genuinely_gone_after="$(run_full_retirement_block "$tmp_dir/log12.jsonl" "$claim_blocked" \
  '[{"slug": "o/r", "merge_conflicts": [], "dequeued": [], "red_heads": [], "abandoned_drafts": []}]' \
  '[]')"
assert_eq "  ... but a ref the raw gather itself no longer reports still retires" "0" \
  "$(jq 'length' <<<"$genuinely_gone_after")"

# --- The marker the gate needs: gather_abandoned_drafts mints one too -------
# `abandoned-drafts` is the one shape of the five whose gather minted no
# `.ok` marker, and #2853's own headline evidence (PR #2437) is half
# abandoned-draft refs — so without this the gate above could never license
# that shape. Lifted and driven with stubs the same way
# test/merge-conflicts.test.sh exercises `gather_merge_conflicts`' own
# fallback, since the marker's whole contract is about what the real script
# leaves on stderr.
lift_bash_fn() {
  awk -v name="$2" '
    $0 == name "() {" { on = 1 }
    on               { print }
    on && /^\}$/      { exit }
  ' "$1"
}
ad_fn="$(lift_bash_fn "$SCRIPT_DIR/lib/candidate-select.sh" gather_abandoned_drafts)"
if [[ -z "$ad_fn" ]]; then
  echo "FAIL - could not lift gather_abandoned_drafts from lib/candidate-select.sh"
  failures=$(( failures + 1 ))
else
  # A clean read: valid array, nothing on stderr.
  ad_tmp="$tmp_dir/ad-ok"
  mkdir -p "$ad_tmp/scripts" "$ad_tmp/cycle"
  cat > "$ad_tmp/scripts/gather-abandoned-drafts.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s' '[{"ref": "pr-80-abandoned-aaaaaaaaaaaa", "number": 80}]'
STUB
  chmod +x "$ad_tmp/scripts/gather-abandoned-drafts.sh"
  bash -c "
    $ad_fn
    SCRIPT_DIR='$ad_tmp'
    cycle_dir='$ad_tmp/cycle'
    pr_label=autonomous-agent
    branch_prefix=agent/
    abandoned_draft_after_hours=6
    gather_abandoned_drafts o/r
  " >/dev/null
  assert_eq "a clean abandoned-drafts read mints its .ok marker" "yes" \
    "$([[ -f "$ad_tmp/cycle/abandoned-drafts-o_r.ok" ]] && echo yes || echo no)"

  # A read that could not look: the script still exits 0 and still prints an
  # array (its own can't-look contract), so stderr is the only signal — and it
  # must withhold the marker, or the gate above licenses a retirement over a
  # band that is empty because `gh` failed.
  ad_tmp2="$tmp_dir/ad-err"
  mkdir -p "$ad_tmp2/scripts" "$ad_tmp2/cycle"
  cat > "$ad_tmp2/scripts/gather-abandoned-drafts.sh" <<'STUB'
#!/usr/bin/env bash
echo "gh: API rate limit exceeded" >&2
printf '%s' '[]'
exit 0
STUB
  chmod +x "$ad_tmp2/scripts/gather-abandoned-drafts.sh"
  ad_out2="$(bash -c "
    $ad_fn
    SCRIPT_DIR='$ad_tmp2'
    cycle_dir='$ad_tmp2/cycle'
    pr_label=autonomous-agent
    branch_prefix=agent/
    abandoned_draft_after_hours=6
    gather_abandoned_drafts o/r
  ")"
  assert_eq "  ... while a read that wrote to stderr mints none" "no" \
    "$([[ -f "$ad_tmp2/cycle/abandoned-drafts-o_r.ok" ]] && echo yes || echo no)"
  assert_eq "  ... and still returns the empty array to the caller as before" "[]" "$ad_out2"
fi

if (( failures > 0 )); then
  printf '%d assertion(s) failed\n' "$failures"
  exit 1
fi
printf 'All assertions passed.\n'

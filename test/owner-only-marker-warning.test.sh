#!/usr/bin/env bash
#
# test/owner-only-marker-warning.test.sh — regression test for agent-ops#3229:
# six consecutive Refiner engagements on agent-ops#3179 each declined
# `needs-refinement` on the strength of a filer's own prose hedge
# ("explicitly reserves … for the maintainer"), reading it as requirement
# 36a's condition 9 — a choice the item's author *reserved* — even though
# #3179 carried neither of requirement 39d's two markers (the
# `pw::owner-decision` label, or an `Owner decision: yes` line). Requirement
# 36a's own "Markers, not prose" reading is explicit that only the two
# markers reserve a choice; a filer's hedge never does.
#
# `owner_only_reservation_claim` and `owner_only_marker_gap_detail`
# (`lib/candidate-select.sh`) are the mechanical half of the fix: the Script
# itself checks a `stage: "refiner"` decline that reads this way against the
# item's own live labels and gathered thread text, and logs a `warning` —
# never a refusal — when neither marker is actually present. Both functions,
# and `record_needs_refinement_block` itself, are lifted verbatim out of
# `lib/candidate-select.sh` with awk and eval'd, the same technique
# test/dependency-block-refusal.test.sh and test/refiner-verdicts.test.sh use,
# so the behaviour under test is the genuine recording path, not a paraphrase
# of it.
#
# `gh` is stubbed through REFINEMENT_GH, the same shape as
# test/dependency-block-refusal.test.sh. No test framework is used (none
# exists elsewhere in this repo). Run it directly:
#
#   ./test/owner-only-marker-warning.test.sh
#
# Exit status is 0 iff every assertion passed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# shellcheck source=lib/cycle-state.sh
. "$SCRIPT_DIR/lib/cycle-state.sh"
# shellcheck source=lib/void-guard.sh
. "$SCRIPT_DIR/lib/void-guard.sh"
# shellcheck source=lib/dependency-gate.sh
. "$SCRIPT_DIR/lib/dependency-gate.sh"
# shellcheck source=lib/coordinator-input.sh
. "$SCRIPT_DIR/lib/coordinator-input.sh"
# shellcheck source=lib/refinement.sh
. "$SCRIPT_DIR/lib/refinement.sh"
# shellcheck source=lib/label-marker.sh
. "$SCRIPT_DIR/lib/label-marker.sh"
# shellcheck source=lib/pipeline-marker.sh
. "$SCRIPT_DIR/lib/pipeline-marker.sh"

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

assert_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    printf 'ok   - %s\n' "$desc"
  else
    printf 'FAIL - %s\n     expected to contain: %s\n     actual:             %s\n' \
      "$desc" "$needle" "$haystack"
    failures=$(( failures + 1 ))
  fi
}

assert_not_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    printf 'ok   - %s\n' "$desc"
  else
    printf 'FAIL - %s\n     expected NOT to contain: %s\n     actual:                 %s\n' \
      "$desc" "$needle" "$haystack"
    failures=$(( failures + 1 ))
  fi
}

# --- Lift the functions under test verbatim ----------------------------------
extract_fn() {
  local start_pat="$1" file="$2"
  awk -v start="$start_pat" '
    $0 == start { on = 1 }
    on          { print }
    on && /^}$/ { exit }
  ' "$file"
}

owner_only_reservation_claim_fn="$(extract_fn 'owner_only_reservation_claim() {' "$SCRIPT_DIR/lib/candidate-select.sh")"
if [[ -z "$owner_only_reservation_claim_fn" ]]; then
  printf 'FAIL - owner_only_reservation_claim could not be found in lib/candidate-select.sh (renamed or moved?)\n'
  exit 1
fi
eval "$owner_only_reservation_claim_fn"

owner_only_marker_gap_detail_fn="$(extract_fn 'owner_only_marker_gap_detail() {' "$SCRIPT_DIR/lib/candidate-select.sh")"
if [[ "$owner_only_marker_gap_detail_fn" != *"owner_only_reservation_claim"* ]]; then
  printf 'FAIL - owner_only_marker_gap_detail could not be found, or no longer calls owner_only_reservation_claim\n'
  exit 1
fi
eval "$owner_only_marker_gap_detail_fn"

record_needs_refinement_block_fn="$(extract_fn 'record_needs_refinement_block() {' "$SCRIPT_DIR/lib/candidate-select.sh")"
if [[ "$record_needs_refinement_block_fn" != *"attempt-failed"* ]]; then
  printf 'FAIL - record_needs_refinement_block could not be found in lib/candidate-select.sh (renamed or moved?)\n'
  exit 1
fi
if [[ "$record_needs_refinement_block_fn" != *"owner_only_marker_gap_detail"* ]]; then
  printf 'FAIL - record_needs_refinement_block no longer calls owner_only_marker_gap_detail (agent-ops#3229 fix removed?)\n'
  exit 1
fi
# shellcheck disable=SC2317,SC2329  # invoked only by the eval'd record_needs_refinement_block
rework_refinement_bounce_back_fields() { :; }
eval "$record_needs_refinement_block_fn"

# --- Unit coverage of owner_only_reservation_claim ---------------------------
if owner_only_reservation_claim "the item explicitly reserves this scope decision for the maintainer"; then
  printf 'ok   - (unit) "reserves ... for the maintainer" reads as a condition-9 claim\n'
else
  printf 'FAIL - (unit) "reserves ... for the maintainer" should read as a condition-9 claim\n'
  failures=$(( failures + 1 ))
fi
if owner_only_reservation_claim "an owner-only call under requirement 36a, condition 9, not something a Refiner may guess at, with no marker in sight"; then
  printf 'ok   - (unit) an explicit "condition 9" + "marker" citation reads as a condition-9 claim\n'
else
  printf 'FAIL - (unit) an explicit "condition 9"+"marker" citation should read as a condition-9 claim\n'
  failures=$(( failures + 1 ))
fi
if owner_only_reservation_claim "this needs a GitHub App credential nobody has configured yet"; then
  printf 'FAIL - (unit) an ordinary credential decline should NOT read as a condition-9 reservation claim\n'
  failures=$(( failures + 1 ))
else
  printf 'ok   - (unit) an ordinary credential decline is left alone\n'
fi

# --- Lift record_needs_refinement_block and the gh stub ----------------------
cat >"$tmp_dir/gh" <<'STUB'
#!/usr/bin/env bash
d="$(dirname "$0")"
if [[ "$1" == "issue" && "$2" == "view" ]]; then
  cat "$d/issue-labels" 2>/dev/null
  exit 0
fi
exit 1
STUB
chmod +x "$tmp_dir/gh"
export REFINEMENT_GH="$tmp_dir/gh"

# --- Fixed globals every call needs -------------------------------------------
# shellcheck disable=SC2034
needs_refinement_label="needs-refinement"
# shellcheck disable=SC2034
enabler_assignee="tester"
# shellcheck disable=SC2034
refined_label=""
# shellcheck disable=SC2034
refinements_json="{}"
# A dry run skips every label write (requirement 12), which is irrelevant to
# this fix: `owner_only_marker_gap_detail` is a read-only check and runs
# unconditionally, so DRY_RUN=1 isolates it from the unrelated label-write
# noise `test/dependency-block-refusal.test.sh` already covers.
# shellcheck disable=SC2034
DRY_RUN=1
# shellcheck disable=SC2034  # read by the eval'd record_needs_refinement_block
blocked_json="[]"

events_log=""
# shellcheck disable=SC2317,SC2329  # called only from the eval'd record_needs_refinement_block
log_event() { events_log+="$1 $2"$'\n'; }

run_block() {  # run_block ENTRY STAGE -> rc on stdout as "rc N", then the event log
  local entry="$1" stage="$2" rc
  events_log=""
  record_needs_refinement_block "$entry" "$stage"
  rc=$?
  printf 'rc %s\n' "$rc"
  printf '%s' "$events_log"
}

# ==============================================================================
# (a) The agent-ops#3179 incident shape: a Refiner decline quoting the item's
# own prose hedge as a condition-9 reservation, for an item that carries
# neither marker. Recorded as an ordinary block (never refused) but with an
# extra `warning` naming the gap.
# ==============================================================================
: > "$tmp_dir/issue-labels"
# shellcheck disable=SC2034  # read by the eval'd record_needs_refinement_block
issues_by_repo_json='{"o/r":{"3179":{"body":"Please pick an approach.","comments":[]}}}'
entry_3179='{"repo":"o/r","item":"3179","source":"tech-debt",
             "reason":"the item explicitly reserves this scope decision for the maintainer",
             "missing":"an owner-only call under requirement 36a, not something a Refiner may guess",
             "evidence":"the issue body calls this an architecture decision for a human"}'
out="$(run_block "$entry_3179" "refiner")"

assert_eq "(a) the #3179-shaped entry is still recorded, never refused" "rc 0" "$(grep -m1 '^rc ' <<<"$out")"
assert_eq "(a) exactly one attempt-failed event is written" "1" "$(grep -cE '^attempt-failed ' <<<"$out")"
warning_line="$(grep -E '^warning ' <<<"$out" | head -n1)"
assert_contains "(a) a warning names the Refiner, the item, and condition 9" \
  "Refiner needs_refinement entry for o/r 3179" "$warning_line"
assert_contains "(a) the warning names the missing markers" \
  "neither the pw::owner-decision label nor an" "$warning_line"

# ==============================================================================
# (b) The identical reservation claim, but the issue actually carries the
# pw::owner-decision label: no warning, the marker genuinely exists.
# ==============================================================================
printf 'pw::owner-decision\n' > "$tmp_dir/issue-labels"
out="$(run_block "$entry_3179" "refiner")"
assert_eq "(b) rc 0 with the label present" "rc 0" "$(grep -m1 '^rc ' <<<"$out")"
assert_eq "(b) no warning is logged once the label is actually there" "0" "$(grep -cE '^warning ' <<<"$out")"

# ==============================================================================
# (c) The identical reservation claim, no label, but the gathered thread body
# carries the literal `Owner decision: yes` line: no warning either.
# ==============================================================================
: > "$tmp_dir/issue-labels"
# shellcheck disable=SC2034
issues_by_repo_json='{"o/r":{"3179":{"body":"## Default: not stated\nOwner decision: yes","comments":[]}}}'
out="$(run_block "$entry_3179" "refiner")"
assert_eq "(c) rc 0 with the body line present" "rc 0" "$(grep -m1 '^rc ' <<<"$out")"
assert_eq "(c) no warning is logged once the body line is actually there" "0" "$(grep -cE '^warning ' <<<"$out")"

# ==============================================================================
# (d) The same bare reservation claim and missing markers, but reported by
# the Co-Ordinator rather than the Refiner: this check is scoped to
# `stage == "refiner"` — the only reporter the #3179 incident was ever
# observed from — so no warning fires here either.
# ==============================================================================
: > "$tmp_dir/issue-labels"
# shellcheck disable=SC2034
issues_by_repo_json='{"o/r":{"3179":{"body":"Please pick an approach.","comments":[]}}}'
out="$(run_block "$entry_3179" "coordinator")"
assert_eq "(d) rc 0 for the Co-Ordinator's own report" "rc 0" "$(grep -m1 '^rc ' <<<"$out")"
assert_eq "(d) no condition-9 warning fires outside stage == refiner" "0" "$(grep -cE '^warning ' <<<"$out")"

# ==============================================================================
# (e) A genuine, unrelated decline (no reservation language at all) from the
# Refiner: the judgement half survives untouched, no warning.
# ==============================================================================
entry_genuine='{"repo":"o/r","item":"3179","source":"tech-debt",
                "reason":"no acceptance criteria stated",
                "missing":"what counts as done here","evidence":"the issue body names none"}'
out="$(run_block "$entry_genuine" "refiner")"
assert_eq "(e) rc 0 for a genuine under-specification decline" "rc 0" "$(grep -m1 '^rc ' <<<"$out")"
assert_eq "(e) no warning for a decline that never claims a reservation" "0" "$(grep -cE '^warning ' <<<"$out")"

# ==============================================================================
# (f) The live label read itself fails (REFINEMENT_GH errors out): "unknown is
# never gone" — no warning is manufactured from a read that proved nothing.
# ==============================================================================
cat >"$tmp_dir/gh-broken" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB
chmod +x "$tmp_dir/gh-broken"
export REFINEMENT_GH="$tmp_dir/gh-broken"
out="$(run_block "$entry_3179" "refiner")"
assert_eq "(f) rc 0 even when the live label read fails" "rc 0" "$(grep -m1 '^rc ' <<<"$out")"
assert_not_contains "(f) no warning is logged from an unreadable label list" \
  "pw::owner-decision" "$out"

# ==============================================================================
# (g) An item absent from issues_by_repo_json altogether — the dominant case,
# not an edge one: requirement 48 gathers exactly one repository fresh per
# cycle, so every other configured repo's `issues_by_repo_json` entry is
# simply never populated that cycle (agent-ops#3233 review). An item
# genuinely holding an empty thread is otherwise indistinguishable from one
# this cycle never gathered at all, so an absent key must not read as "no
# match found" the way an actually-gathered empty thread would — mirrors
# test/dependency-block-refusal.test.sh case (c). Restore the working `gh`
# stub first: if the presence guard did not fire, the empty label file below
# would make the live label check succeed too, and the warning would (wrongly)
# still fire — this is what actually exercises the guard, not a side effect
# of the broken stub from (f).
# ==============================================================================
export REFINEMENT_GH="$tmp_dir/gh"
: > "$tmp_dir/issue-labels"
# shellcheck disable=SC2034
issues_by_repo_json='{}'
out="$(run_block "$entry_3179" "refiner")"
assert_eq "(g) the #3179-shaped entry is still recorded as an ordinary block when ungathered" \
  "rc 0" "$(grep -m1 '^rc ' <<<"$out")"
assert_eq "(g) no warning is manufactured for an item absent from issues_by_repo_json" \
  "0" "$(grep -cE '^warning ' <<<"$out")"

echo
if (( failures == 0 )); then
  echo "All owner-only-marker-warning assertions passed."
  exit 0
else
  echo "$failures owner-only-marker-warning assertion(s) FAILED."
  exit 1
fi

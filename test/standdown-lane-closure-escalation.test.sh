#!/usr/bin/env bash
#
# test/standdown-lane-closure-escalation.test.sh — regression test for
# issue #2243's immediate owner-page: `_standdown_lane_closure_escalation`
# in lib/standdown.sh. The acceptance criterion this guards: "the escalation
# of `limit_escalate_after_hours` does not fire while a sibling lane is
# open; balance-floor, balance-stale and exhaustion each page the owner at
# once regardless."
#
# `lane_closure` (lib/limit-detect.sh) is stubbed rather than built from a
# real fleet union and config — its own ledger arithmetic is
# test/limit-detect.test.sh's job; this file is about whether the shipped
# standdown block *acts* on a closure the right way (files immediately,
# whatever the sibling lane's own state, de-duplicated by cause, gated by
# --dry-run and by crash_loop_repo/enabler_assignee being set) — the same
# division of labour test/standdown-credential-preflight.test.sh draws
# around its own stubbed `run_model_stage`.
#
# The block is lifted verbatim out of lib/standdown.sh (the same `extract`
# idiom test/standdown-credential-preflight.test.sh already uses), so these
# assertions are about the shipped code, not a copy of its logic.
#
# No test framework is used (none exists elsewhere in this repo). Run
# directly: ./test/standdown-lane-closure-escalation.test.sh — exit 0 iff
# all passed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STANDDOWN="$SCRIPT_DIR/lib/standdown.sh"

failures=0
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    printf 'ok   - %s\n' "$desc"
  else
    printf 'FAIL - %s\n     expected: %s\n     actual:   %s\n' "$desc" "$expected" "$actual"
    failures=$(( failures + 1 ))
  fi
}

extract() {  # <function name>
  awk -v fn="^$1\\(\\) \\{" '$0 ~ fn { on = 1 } on { print } on && /^\}$/ { exit }' "$STANDDOWN"
}

lc_block="$(extract _standdown_lane_closure_escalation | sed '1d;$d')"
if [[ -z "$lc_block" ]]; then
  echo "FAIL - could not extract _standdown_lane_closure_escalation from lib/standdown.sh — has it moved?" >&2
  exit 1
fi
if ! grep -q 'create_escalation_issue' <<<"$lc_block"; then
  echo "FAIL - extracted block does not call create_escalation_issue — the anchors matched the wrong text" >&2
  exit 1
fi

# run_block API_CLOSURE SUB_CLOSURE DRY_RUN STATE_REPO EVENT_FILE ESCALATION_FILE
# API_CLOSURE/SUB_CLOSURE are the exact JSON the stubbed `lane_closure` hands
# back for anthropic/api and anthropic/subscription respectively — never a
# real fold over a union, which is test/limit-detect.test.sh's own job.
run_block() {
  # shellcheck disable=SC2034  # state_repo is read from $lc_block via eval in the subshell below, invisible to a static reader
  local api_closure="$1" sub_closure="$2" dry_run="$3" state_repo="$4"
  local event_file="$5" escalation_file="$6"
  : > "$event_file"; : > "$escalation_file"
  (
    set -euo pipefail
    # shellcheck disable=SC2034  # consumed by $lc_block below, invisible to a static reader
    DRY_RUN="$dry_run"
    # shellcheck disable=SC2034
    state_dir="$tmp_dir"
    # shellcheck disable=SC2034
    union_log="/dev/null"
    # shellcheck disable=SC2034
    crash_loop_repo="acme/agent-ops"
    # shellcheck disable=SC2034
    enabler_assignee="ops-bot"
    # shellcheck disable=SC2034
    enabler_escalation_label="autonomous-agent-escalation"
    # shellcheck disable=SC2034
    cycle_dir="$tmp_dir"
    # shellcheck disable=SC2034
    node_name="test-node"
    # shellcheck disable=SC2034
    cycle_id="20260101T000000Z-test-node-1"
    # shellcheck disable=SC2034
    coordinator_model="claude-sonnet-5"
    # shellcheck disable=SC2034  # consumed by $lc_block below, invisible to a static reader
    declare -A MODEL_PROVIDER=()

    # shellcheck disable=SC2317,SC2329  # called from $lc_block via eval
    lane_closure() {
      case "$2" in
        api) printf '%s' "$API_CLOSURE" ;;
        subscription) printf '%s' "$SUB_CLOSURE" ;;
      esac
    }
    export API_CLOSURE="$api_closure" SUB_CLOSURE="$sub_closure"

    # shellcheck disable=SC2317,SC2329  # called from $lc_block via eval
    create_escalation_issue() {
      { printf 'repo=%s\nitem=%s\nlabel=%s\ntitle=%s\n' "$1" "$2" "$3" "$4"
        echo "---body---"
        cat "$5" 2>/dev/null
        echo "---end---"
      } >> "$ESCALATION_FILE"
      printf '99\thttps://github.com/acme/agent-ops/issues/99'
    }
    export ESCALATION_FILE="$escalation_file"

    # shellcheck disable=SC2317,SC2329  # called from $lc_block via eval
    log_event() { printf '%s\t%s\n' "$1" "${2:-{\}}" >> "$EVENT_FILE"; }
    export EVENT_FILE="$event_file"

    eval "$lc_block"
  )
  printf '%s' "$?"
}

open='{"state":"open"}'
balance_floor='{"state":"closed","cause":"balance-floor"}'
balance_stale='{"state":"closed","cause":"balance-stale"}'
exhausted='{"state":"closed","cause":"exhausted","resume_at":"2099-01-01T00:00:00Z","reset_known":false}'
usage_limit='{"state":"closed","cause":"usage-limit","resume_at":"2099-01-01T00:00:00Z","reset_known":false}'
spend_cap='{"state":"closed","cause":"spend-cap","resume_at":"2099-01-01T00:00:00Z","reset_known":true}'

# --- balance-floor pages at once, with the sibling (subscription) open ----
evt="$tmp_dir/evt-floor"; esc="$tmp_dir/esc-floor"
rc="$(run_block "$balance_floor" "$open" 0 "acme/agent-ops" "$evt" "$esc")"
assert_eq "a balance-floor closure exits the check cleanly (never a stand-down)" "0" "$rc"
assert_eq "…and files exactly one escalation, sibling open or not" \
  "1" "$(grep -c '^---end---' "$esc" 2>/dev/null)"
assert_eq "…naming the (provider, lane, cause) item ref" \
  "yes" "$(if grep -q '^item=lane-closure:anthropic/api:balance-floor$' "$esc"; then echo yes; else echo no; fi)"
assert_eq "…filed in crash_loop_repo, never a target repository" \
  "yes" "$(if grep -q '^repo=acme/agent-ops$' "$esc"; then echo yes; else echo no; fi)"
assert_eq "…and logs lane-closure-escalated naming the cause" \
  "balance-floor" "$(jq -r '.cause' <<<"$(grep -m1 '^lane-closure-escalated' "$evt" | cut -f2-)" 2>/dev/null)"

# --- balance-stale pages at once, same sibling-open shape ------------------
evt2="$tmp_dir/evt-stale"; esc2="$tmp_dir/esc-stale"
run_block "$balance_stale" "$open" 0 "acme/agent-ops" "$evt2" "$esc2" >/dev/null
assert_eq "a balance-stale closure files its own escalation too" \
  "1" "$(grep -c '^---end---' "$esc2" 2>/dev/null)"
assert_eq "…naming cause balance-stale" \
  "yes" "$(if grep -q '^item=lane-closure:anthropic/api:balance-stale$' "$esc2"; then echo yes; else echo no; fi)"

# --- exhaustion pages at once, even with BOTH lanes closed -----------------
# The case the "open sibling or not" wording exists for: an exhaustion that
# closes the whole provider must not wait for 2.1c's own aged escalation —
# it pages the moment this check runs, before 2.1 (_standdown_usage_limit_
# cooldown, which runs after this check in run_standdown_checks) ever gets
# a chance to exit the cycle on it.
evt3="$tmp_dir/evt-exhausted"; esc3="$tmp_dir/esc-exhausted"
rc3="$(run_block "$exhausted" "$exhausted" 0 "acme/agent-ops" "$evt3" "$esc3")"
assert_eq "exhaustion on both lanes still exits the check cleanly" "0" "$rc3"
assert_eq "…and files one escalation per lane (two total)" \
  "2" "$(grep -c '^---end---' "$esc3" 2>/dev/null)"
assert_eq "…naming the api lane" \
  "yes" "$(if grep -q '^item=lane-closure:anthropic/api:exhausted$' "$esc3"; then echo yes; else echo no; fi)"
assert_eq "…and the subscription lane" \
  "yes" "$(if grep -q '^item=lane-closure:anthropic/subscription:exhausted$' "$esc3"; then echo yes; else echo no; fi)"

# --- usage-limit and spend-cap are NOT this check's business --------------
# They clear on their own (a probe, or the window rolling) and are either
# unowned by a human at all (usage-limit, 2.1's own aged 2.1c path) or
# clear automatically (spend-cap) — paging for either here would be a
# second, redundant escalation for a cause this check does not own.
evt4="$tmp_dir/evt-ordinary"; esc4="$tmp_dir/esc-ordinary"
run_block "$usage_limit" "$spend_cap" 0 "acme/agent-ops" "$evt4" "$esc4" >/dev/null
assert_eq "an ordinary usage-limit/spend-cap closure files no escalation at all" \
  "0" "$(grep -c '^---end---' "$esc4" 2>/dev/null)"

# --- both lanes open: nothing to do -----------------------------------------
evt5="$tmp_dir/evt-open"; esc5="$tmp_dir/esc-open"
run_block "$open" "$open" 0 "acme/agent-ops" "$evt5" "$esc5" >/dev/null
assert_eq "both lanes open files no escalation" \
  "0" "$(grep -c '^---end---' "$esc5" 2>/dev/null)"

# --- --dry-run never files, whatever is closed ------------------------------
evt6="$tmp_dir/evt-dry"; esc6="$tmp_dir/esc-dry"
run_block "$balance_floor" "$open" 1 "acme/agent-ops" "$evt6" "$esc6" >/dev/null
assert_eq "--dry-run files no escalation even for a balance-floor closure" \
  "0" "$(grep -c '^---end---' "$esc6" 2>/dev/null)"

# --- no fleet to ask: never calls lane_closure at all -----------------------
# Mirrors stage_lane_frozen's own "nothing to check" default: with no
# state_repo there is no fleet-scoped frozen-record check to run, and the
# ledger alone does not need one — but this check as a whole still declines
# cleanly rather than guessing.
evt7="$tmp_dir/evt-norepo"; esc7="$tmp_dir/esc-norepo"
run_block "$balance_floor" "$open" 0 "" "$evt7" "$esc7" >/dev/null
assert_eq "no state_repo at all files no escalation" \
  "0" "$(grep -c '^---end---' "$esc7" 2>/dev/null)"

echo
if (( failures == 0 )); then
  echo "All standdown-lane-closure-escalation assertions passed."
  exit 0
else
  echo "$failures standdown-lane-closure-escalation assertion(s) FAILED."
  exit 1
fi

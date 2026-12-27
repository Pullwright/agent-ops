#!/usr/bin/env bash
#
# test/subscription-login-expiry-wiring.test.sh — regression test for
# agent-cycle.sh's subscription-login-expiry escalation block (agent-
# ops#2943): not whether `subscription_login_expiry_parse`/
# `subscription_login_expiry_escalated_for` compute correctly in isolation
# (test/subscription-login-expiry.test.sh covers that) but whether the cycle
# actually acts on `.doctor-status.json`'s `subscription_login_expiry`
# field — escalating once, and only once per login, without ever standing
# the cycle down for it. Mirrors test/token-expiry-wiring.test.sh's own
# structure for the sibling check (requirement 2.7a).
#
# The block is lifted verbatim out of agent-cycle.sh, the way
# test/token-expiry-wiring.test.sh lifts its own, so the assertions are about
# the shipped code rather than a copy of its logic.
# `subscription_login_expiry_escalated_for` itself is sourced for real
# (lib/subscription-login-expiry.sh) rather than stubbed, so the dedup
# assertions exercise the real dedup, not a test double's guess at it.
#
# No test framework is used (none exists elsewhere in this repo). Run
# directly: ./test/subscription-login-expiry-wiring.test.sh — exit 0 iff all
# passed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AGENT_CYCLE="$SCRIPT_DIR/agent-cycle.sh"
# shellcheck source=lib/subscription-login-expiry.sh
. "$SCRIPT_DIR/lib/subscription-login-expiry.sh"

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

extract_block() {
  local start_re="$1" end_re="$2" file="$3"
  BLOCK_START_RE="$start_re" BLOCK_END_RE="$end_re" awk '
    $0 ~ ENVIRON["BLOCK_START_RE"] { on = 1 }
    on                             { print }
    on && $0 ~ ENVIRON["BLOCK_END_RE"] { exit }
  ' "$file"
}

sle_block="$(extract_block '^# 1d\. Subscription-login-expiry escalation' '^run_standdown_checks$' "$AGENT_CYCLE")"
if [[ -z "$sle_block" ]]; then
  echo "FAIL - could not extract the subscription-login-expiry escalation block from agent-cycle.sh — has it moved?" >&2
  exit 1
fi
if ! grep -q 'subscription_login_expiry_escalated_for' <<<"$sle_block"; then
  echo "FAIL - extracted block does not call subscription_login_expiry_escalated_for — the anchors matched the wrong text" >&2
  exit 1
fi

# run_block STATE_DIR UNION_LOG ESCALATION_FILE EVENT_FILE — writes every
# create_escalation_issue call (argv, one per line, plus its body file's
# content) to ESCALATION_FILE and every log_event call to EVENT_FILE, and
# prints the block's own exit status followed by "FELL THROUGH" (always
# expected here — this block never stands the cycle down).
run_block() {
  # shellcheck disable=SC2034  # state_dir/union_log are read by $sle_block via eval in the subshell below, invisible to a static reader
  local state_dir="$1" union_log="$2" escalation_file="$3" event_file="$4"
  : > "$escalation_file"
  : > "$event_file"
  (
    set -euo pipefail
    # shellcheck disable=SC2034  # consumed by $sle_block below, invisible to a static reader
    DRY_RUN=0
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

    # shellcheck disable=SC2317,SC2329  # called from $sle_block via eval, invisible to a static reader
    create_escalation_issue() {
      { printf 'repo=%s\nitem=%s\nlabel=%s\ntitle=%s\n' "$1" "$2" "$3" "$4"
        echo "---body---"
        cat "$5" 2>/dev/null
        echo "---end---"
      } >> "$ESCALATION_FILE"
      printf '99\thttps://github.com/acme/agent-ops/issues/99'
    }
    export ESCALATION_FILE="$escalation_file"

    # shellcheck disable=SC2317,SC2329  # called from $sle_block via eval, invisible to a static reader
    log_event() {
      printf '%s\t%s\n' "$1" "${2:-{\}}" >> "$EVENT_FILE"
    }
    export EVENT_FILE="$event_file"

    # shellcheck disable=SC2317,SC2329  # called from $sle_block via eval, invisible to a static reader
    run_standdown_checks() { :; }

    # The real cycle reads this once, ahead of 1c, and both 1c and 1d share
    # it (agent-cycle.sh line ~2609) — reproduced here since the extracted
    # block starts after that shared read.
    # shellcheck disable=SC2034  # consumed by $sle_block via eval, invisible to a static reader
    doctor_status_json="$(jq -c '.' "$state_dir/.doctor-status.json" 2>/dev/null || echo null)"

    eval "$sle_block"
    printf 'FELL THROUGH\n' >> "$EVENT_FILE"
  )
  printf '%s' "$?"
}

write_status() {  # <state_dir> <days_remaining-or-empty> <expires_at>
  mkdir -p "$1"
  if [[ -n "$2" ]]; then
    jq -nc --argjson d "$2" --arg e "$3" \
      '{timestamp:"2026-11-14T00:00:00Z",verdict:"ok",fails:[],warns:[],skips:0,
        subscription_login_expiry:{expires_at:$e,days_remaining:$d}}' > "$1/.doctor-status.json"
  else
    jq -nc '{timestamp:"2026-11-14T00:00:00Z",verdict:"ok",fails:[],warns:[],skips:0,subscription_login_expiry:null}' \
      > "$1/.doctor-status.json"
  fi
}

# --- Under threshold: the incident this exists for ---

sd="$tmp_dir/state-under"
ul="$tmp_dir/union-under.jsonl"
: > "$ul"
write_status "$sd" 3 "2026-12-12T02:14:07Z"

esc_file="$tmp_dir/under-escalations"
evt_file="$tmp_dir/under-events"
block_rc="$(run_block "$sd" "$ul" "$esc_file" "$evt_file")"

assert_eq "a login under threshold never stands the cycle down (falls through)" \
  "yes" "$(if grep -q 'FELL THROUGH' "$evt_file"; then echo yes; else echo no; fi)"
assert_eq "…and the block itself exits cleanly" "0" "$block_rc"
assert_eq "exactly one escalation is filed" "1" "$(grep -c '^---end---' "$esc_file" 2>/dev/null)"
assert_eq "…filed in crash_loop_repo, not a target repository" \
  "yes" "$(if grep -q '^repo=acme/agent-ops$' "$esc_file"; then echo yes; else echo no; fi)"
assert_eq "…the item ref names the node and the expiry" \
  "yes" "$(if grep -q '^item=subscription-login-expiry:test-node:2026-12-12T02:14:07Z$' "$esc_file"; then echo yes; else echo no; fi)"
assert_eq "…labelled for a human scanning open issues" \
  "yes" "$(if grep -q '^label=autonomous-agent-escalation$' "$esc_file"; then echo yes; else echo no; fi)"
assert_eq "…and the body names the days remaining" \
  "yes" "$(if grep -q 'days remaining: \*\*3\*\*' "$esc_file"; then echo yes; else echo no; fi)"
assert_eq "…and the body states no restart is needed" \
  "yes" "$(if grep -q 'no restart needed' "$esc_file"; then echo yes; else echo no; fi)"
sle_event="$(grep '^subscription-login-expiry-escalated' "$evt_file" || true)"
assert_eq "a subscription-login-expiry-escalated event was logged" \
  "yes" "$(if [[ -n "$sle_event" ]]; then echo yes; else echo no; fi)"
assert_eq "…naming the exact expiry timestamp" \
  "yes" "$(if [[ "$sle_event" == *'"expires_at":"2026-12-12T02:14:07Z"'* ]]; then echo yes; else echo no; fi)"

# --- A second cycle over the same expiry: the dedup this exists for ---

esc_file2="$tmp_dir/under-escalations-2"
evt_file2="$tmp_dir/under-events-2"
awk -F'\t' '$1=="subscription-login-expiry-escalated"{print "{\"node\":\"test-node\",\"event\":\"subscription-login-expiry-escalated\"," substr($2,2)}' "$evt_file" > "$ul"
run_block "$sd" "$ul" "$esc_file2" "$evt_file2" > /dev/null
assert_eq "a second cycle over the same still-under-threshold login escalates nothing further" \
  "0" "$(grep -c '^---end---' "$esc_file2" 2>/dev/null)"
assert_eq "…and logs no second subscription-login-expiry-escalated event" \
  "0" "$(grep -c '^subscription-login-expiry-escalated' "$evt_file2" 2>/dev/null)"
assert_eq "…and still falls through cleanly" \
  "yes" "$(if grep -q 'FELL THROUGH' "$evt_file2"; then echo yes; else echo no; fi)"

# --- A renewed login (a new expires_at) escalates again despite the old dedup ---

sd_renewed="$tmp_dir/state-renewed"
write_status "$sd_renewed" 2 "2027-01-09T00:00:00Z"
esc_file3="$tmp_dir/renewed-escalations"
evt_file3="$tmp_dir/renewed-events"
run_block "$sd_renewed" "$ul" "$esc_file3" "$evt_file3" > /dev/null
assert_eq "a renewed login (a new expires_at) is not shadowed by the old escalation" \
  "1" "$(grep -c '^---end---' "$esc_file3" 2>/dev/null)"

# --- At or above threshold: nothing to escalate ---

sd_ok="$tmp_dir/state-ok"
write_status "$sd_ok" 27 "2026-12-11T21:20:02Z"
esc_file4="$tmp_dir/ok-escalations"
evt_file4="$tmp_dir/ok-events"
run_block "$sd_ok" "$tmp_dir/empty-union.jsonl" "$esc_file4" "$evt_file4" > /dev/null
assert_eq "a login well above threshold escalates nothing" \
  "0" "$(grep -c '^---end---' "$esc_file4" 2>/dev/null)"
assert_eq "…and falls through" \
  "yes" "$(if grep -q 'FELL THROUGH' "$evt_file4"; then echo yes; else echo no; fi)"

# --- No subscription_login_expiry recorded yet (the API lane only, or a
#     node whose doctor.sh has not run) ---

sd_none="$tmp_dir/state-none"
write_status "$sd_none" "" ""
esc_file5="$tmp_dir/none-escalations"
evt_file5="$tmp_dir/none-events"
run_block "$sd_none" "$tmp_dir/empty-union2.jsonl" "$esc_file5" "$evt_file5" > /dev/null
assert_eq "no recorded subscription_login_expiry escalates nothing" \
  "0" "$(grep -c '^---end---' "$esc_file5" 2>/dev/null)"
assert_eq "…and falls through" \
  "yes" "$(if grep -q 'FELL THROUGH' "$evt_file5"; then echo yes; else echo no; fi)"

# --- No .doctor-status.json at all (a fresh node) ---

sd_missing="$tmp_dir/state-missing"
mkdir -p "$sd_missing"
esc_file6="$tmp_dir/missing-escalations"
evt_file6="$tmp_dir/missing-events"
run_block "$sd_missing" "$tmp_dir/empty-union3.jsonl" "$esc_file6" "$evt_file6" > /dev/null
assert_eq "a missing .doctor-status.json escalates nothing" \
  "0" "$(grep -c '^---end---' "$esc_file6" 2>/dev/null)"
assert_eq "…and falls through" \
  "yes" "$(if grep -q 'FELL THROUGH' "$evt_file6"; then echo yes; else echo no; fi)"

echo
if (( failures == 0 )); then
  echo "All subscription-login-expiry-wiring assertions passed."
  exit 0
else
  echo "$failures subscription-login-expiry-wiring assertion(s) FAILED."
  exit 1
fi

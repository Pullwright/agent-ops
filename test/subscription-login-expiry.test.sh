#!/usr/bin/env bash
#
# test/subscription-login-expiry.test.sh — regression test for
# lib/subscription-login-expiry.sh: the Claude subscription-login expiry
# warning (agent-ops#2943). Pure-function coverage only;
# test/doctor-subscription-login-expiry.test.sh covers the uid-crossing read
# and the artefact write, and test/subscription-login-expiry-wiring.test.sh
# covers agent-cycle.sh's escalation.
#
# Three directions matter here:
#
#   - `subscription_login_expiry_parse` must read both the epoch-millisecond
#     and the ISO-8601 shape the raw field might carry, and must floor a
#     same-day deadline at 0 days, never 1 and never negative — the same
#     rule `token_expiry_parse` (lib/token-expiry.sh) follows and for the
#     same reason.
#   - `subscription_login_expiry_escalated_for` must dedup on the exact
#     `expires_at` rather than merely "was a subscription-login-expiry-
#     escalated event ever logged" — a renewed login (a new expiry) must be
#     able to escalate again even though the event name repeats.
#   - `subscription_login_expiry_read` never lets the credential file's own
#     secrets (`accessToken`/`refreshToken`) reach this process, even when
#     the file carries them alongside the one field this function reads.
#
# Run directly: ./test/subscription-login-expiry.test.sh — exit 0 iff all
# passed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STAGE_BOUNDARY_GROUP="agent-ops-no-such-group"
export STAGE_BOUNDARY_GROUP
# shellcheck source=lib/stage-boundary.sh
. "$SCRIPT_DIR/lib/stage-boundary.sh"
# shellcheck source=lib/subscription-login-expiry.sh
. "$SCRIPT_DIR/lib/subscription-login-expiry.sh"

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

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

# --- subscription_login_expiry_parse ---

now_epoch="$(date -u -d '2026-11-14 00:00:00 UTC' +%s)"

# epoch milliseconds (>= 12 digits)
ms="$(( $(date -u -d '2026-12-12 00:00:00 UTC' +%s) * 1000 ))"
out="$(subscription_login_expiry_parse "$ms" "$now_epoch")"
assert_eq "epoch milliseconds parses to expires_at" "2026-12-12T00:00:00Z" "$(cut -f1 <<<"$out")"
assert_eq "…and the day count" "28" "$(cut -f2 <<<"$out")"

# ISO-8601 instant
out="$(subscription_login_expiry_parse "2026-12-12T00:00:00Z" "$now_epoch")"
assert_eq "an ISO-8601 instant parses identically" "2026-12-12T00:00:00Z" "$(cut -f1 <<<"$out")"
assert_eq "…and the same day count" "28" "$(cut -f2 <<<"$out")"

out="$(subscription_login_expiry_parse "$(( $(date -u -d '2026-11-17 12:00:00 UTC' +%s) * 1000 ))" "$now_epoch")"
assert_eq "six hours short of a full day floors to 0 days, never rounds up to 1" "3" "$(cut -f2 <<<"$out")"

out="$(subscription_login_expiry_parse "$(( $(date -u -d '2026-11-14 06:00:00 UTC' +%s) * 1000 ))" "$now_epoch")"
assert_eq "six hours out floors to 0 days, never rounds up to 1" "0" "$(cut -f2 <<<"$out")"

out="$(subscription_login_expiry_parse "$(( $(date -u -d '2026-11-01 00:00:00 UTC' +%s) * 1000 ))" "$now_epoch")"
assert_eq "a login already past its own deadline floors at 0, never negative" "0" "$(cut -f2 <<<"$out")"

if subscription_login_expiry_parse '' "$now_epoch" >/dev/null 2>&1; then
  assert_eq "an empty value is refused" "refused" "accepted"
else
  assert_eq "an empty value is refused" "refused" "refused"
fi

if subscription_login_expiry_parse 'not a date' "$now_epoch" >/dev/null 2>&1; then
  assert_eq "an unparseable value is refused, not read as some fallback date" "refused" "accepted"
else
  assert_eq "an unparseable value is refused, not read as some fallback date" "refused" "refused"
fi

# --- subscription_login_expiry_escalated_for ---

union_log="$tmp_dir/union.jsonl"
cat > "$union_log" <<'EOF'
{"ts":"2026-11-14T10:00:00Z","node":"poetic-1","event":"subscription-login-expiry-escalated","expires_at":"2026-12-12T02:14:07Z","days_remaining":6}
{"ts":"2026-11-14T10:05:00Z","node":"poetic-2","event":"subscription-login-expiry-escalated","expires_at":"2026-12-12T23:26:09Z","days_remaining":6}
EOF

if subscription_login_expiry_escalated_for "poetic-1" "2026-12-12T02:14:07Z" < "$union_log"; then
  assert_eq "an exact node+expiry match is found" "found" "found"
else
  assert_eq "an exact node+expiry match is found" "found" "missing"
fi

if subscription_login_expiry_escalated_for "poetic-1" "2027-01-09T00:00:00Z" < "$union_log"; then
  assert_eq "a renewed login (a new expires_at) is not shadowed by the old escalation" "not-found" "found"
else
  assert_eq "a renewed login (a new expires_at) is not shadowed by the old escalation" "not-found" "not-found"
fi

if subscription_login_expiry_escalated_for "poetic-3" "2026-12-12T02:14:07Z" < "$union_log"; then
  assert_eq "a different node's identical expiry does not cross-match" "not-found" "found"
else
  assert_eq "a different node's identical expiry does not cross-match" "not-found" "not-found"
fi

# --- subscription_login_expiry_read never leaks a secret ---
#
# stage_boundary_present is false in this environment (STAGE_BOUNDARY_GROUP
# names a group that does not exist), so stage_boundary_capture runs the jq
# filter directly as this user — the same degrade every stage-boundary
# function uses off the real image, exercising the real filter rather than a
# stand-in for it.

creds_dir="$tmp_dir/claude-config"
mkdir -p "$creds_dir"
cat > "$creds_dir/.credentials.json" <<'EOF'
{
  "claudeAiOauth": {
    "accessToken": "sk-ant-oat-SECRET-DO-NOT-LEAK",
    "refreshToken": "sk-ant-ort-SECRET-DO-NOT-LEAK",
    "refreshTokenExpiresAt": 1797024002000
  }
}
EOF
CLAUDE_CONFIG_DIR="$creds_dir"
raw="$(subscription_login_expiry_read)"
assert_eq "the field is read back" "1797024002000" "$raw"
assert_eq "no secret token substring ever crosses into this process's own output" \
  "clean" "$(if [[ "$raw" == *SECRET* ]]; then echo leaked; else echo clean; fi)"

# Absent file: nothing extracted, not a crash.
CLAUDE_CONFIG_DIR="$tmp_dir/no-such-dir"
raw_absent="$(subscription_login_expiry_read)"
assert_eq "an absent credential file reads as nothing, never a fabricated deadline" "" "$raw_absent"

# A file present but carrying no such field.
mkdir -p "$tmp_dir/no-field"
echo '{}' > "$tmp_dir/no-field/.credentials.json"
CLAUDE_CONFIG_DIR="$tmp_dir/no-field"
raw_nofield="$(subscription_login_expiry_read)"
assert_eq "a credential file with no such field reads as nothing" "" "$raw_nofield"

echo
if (( failures == 0 )); then
  echo "All subscription-login-expiry assertions passed."
  exit 0
else
  echo "$failures subscription-login-expiry assertion(s) FAILED."
  exit 1
fi

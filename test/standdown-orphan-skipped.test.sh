#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2016
# SC2034: sweep_slug/sweep_action are read only by the extracted `case` block
# below, `eval`-defined rather than sourced, so shellcheck cannot see the
# use — the same false positive test/standdown-sweep-join-key.test.sh's own
# header disables for the same reason.
# SC2016: the fixed grep pattern locating that block's own `case` line is
# jq/bash source text, deliberately single-quoted so nothing in it expands.
#
# test/standdown-orphan-skipped.test.sh — regression test for the
# `skipped` action `scripts/sweep-orphan-branches.sh` emits for an ordinary
# human decline (issue #1162): `lib/standdown.sh`'s own consumer of that
# sweep's output must log it as a distinguishable event
# (`orphan-branch-skipped`) rather than silently dropping it, which is what
# PR #2979's own review round found happening before this test existed —
# the sweep printed the action but no `case` arm (and no default) read it.
#
# The `case` block is lifted verbatim, the same technique
# test/standdown-sweep-join-key.test.sh uses, so the assertions are about
# the shipped code rather than a copy of its logic. Anchored on
# `recovered) log_event "orphan-branch-recovered"`, the arm unique to the
# orphan-branch sweep's own block — `lib/standdown.sh` has more than one
# `case "$(jq -r '.action // ""')" in` block reading a variable named
# `sweep_action`.
#
# No test framework is used (none exists elsewhere in this repo). Run
# directly:
#
#   ./test/standdown-orphan-skipped.test.sh
#
# Exit status is 0 iff every assertion passed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STANDDOWN="$SCRIPT_DIR/lib/standdown.sh"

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

arm_line="$(grep -n 'recovered) log_event "orphan-branch-recovered"' "$STANDDOWN" | head -1 | cut -d: -f1)"
case_line="$(head -n "$arm_line" "$STANDDOWN" | grep -n '^      case "\$(jq -r' | tail -1 | cut -d: -f1)"
esac_line="$(tail -n "+$arm_line" "$STANDDOWN" | grep -n '^      esac$' | head -1 | cut -d: -f1)"
esac_line="$(( arm_line + esac_line - 1 ))"
block="$(sed -n "${case_line},${esac_line}p" "$STANDDOWN")"
if [[ -z "$block" || "$block" != *"orphan-branch-recovered"* || "$block" != *"orphan-branch-released"* ]]; then
  echo "FAIL - could not extract the orphan-branch sweep case block from lib/standdown.sh — has it moved?" >&2
  exit 1
fi

events_file="$(mktemp)"
trap 'rm -f "$events_file"' EXIT
log_event() { printf '%s\t%s\n' "$1" "$2" >> "$events_file"; }
event_of() { grep -m1 "^$1"$'\t' "$events_file" | cut -f2- || true; }

run_it() {  # <sweep_action_json>
  : > "$events_file"
  ( sweep_slug="acme/widgets" sweep_action="$1"
    eval "$block" )
}

run_it '{"action":"skipped","branch":"agent/declined-pr","reason":"declined"}'
assert_eq "a skipped action logs orphan-branch-skipped, not silently dropped" \
  '{"repo":"acme/widgets","branch":"agent/declined-pr","reason":"declined"}' \
  "$(event_of orphan-branch-skipped)"

run_it '{"action":"recovered","branch":"agent/moved","pr_url":"https://github.com/acme/widgets/pull/9","ahead_by":2}'
assert_eq "a recovered action still logs orphan-branch-recovered unchanged" \
  '{"repo":"acme/widgets","branch":"agent/moved","pr_url":"https://github.com/acme/widgets/pull/9","ahead_by":2}' \
  "$(event_of orphan-branch-recovered)"

if (( failures > 0 )); then
  echo "$failures failure(s)"
  exit 1
fi
echo "all tests passed"

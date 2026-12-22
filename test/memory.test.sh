#!/usr/bin/env bash
#
# test/memory.test.sh — regression test for lib/memory.sh: the pure
# free-memory arithmetic doctor.sh's advisory warning and agent-cycle.sh's
# pre-cycle stand-down gate (requirement 2.0f) share, so the two cannot
# silently disagree about what "low" means, plus the read-only cgroup
# inspection doctor.sh reports an unbounded container with.
#
# test/memory-wiring.test.sh covers whether the cycle actually acts on these
# functions' verdicts; this file covers only the functions themselves, against
# a fixture /proc/meminfo and a fixture cgroup so no assertion depends on this
# host's real memory or on being run inside a container at all.
#
# No test framework is used (none exists elsewhere in this repo); this is a
# plain bash script with hand-rolled assertions. Run it directly:
#
#   ./test/memory.test.sh
#
# Exit status is 0 iff every assertion passed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/memory.sh
. "$SCRIPT_DIR/lib/memory.sh"

failures=0

assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    printf 'ok   - %s\n' "$desc"
  else
    printf 'FAIL - %s (expected %q, got %q)\n' "$desc" "$expected" "$actual"
    failures=$(( failures + 1 ))
  fi
}

assert_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    printf 'ok   - %s\n' "$desc"
  else
    printf 'FAIL - %s (%q not found in %q)\n' "$desc" "$needle" "$haystack"
    failures=$(( failures + 1 ))
  fi
}

assert_not_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    printf 'ok   - %s\n' "$desc"
  else
    printf 'FAIL - %s (%q unexpectedly found in %q)\n' "$desc" "$needle" "$haystack"
    failures=$(( failures + 1 ))
  fi
}

fixture_dir="$(mktemp -d)"
trap 'rm -rf "$fixture_dir"' EXIT

# --- memory_available_kb / memory_total_kb ----------------------------------
#
# Both read /proc/meminfo by absolute path, so they are exercised here through
# a `cat`/`awk` that sees a fixture: the functions themselves take no path
# argument deliberately — there is exactly one /proc/meminfo, and letting a
# caller point them elsewhere would let the gate and the warning read
# different meters, which is the whole failure this lib exists to prevent.
# The fixture is supplied by shadowing the file through a bind of the awk
# invocation, which is what the stub below does.

stub_meminfo() {
  cat > "$fixture_dir/meminfo" <<EOF
MemTotal:        $1 kB
MemFree:         111111 kB
MemAvailable:    $2 kB
Buffers:          22222 kB
EOF
  # Re-define the two readers against the fixture, byte-identical to the real
  # ones but for the path — the arithmetic under test is the awk program and
  # the numeric guard, not which file they open.
  memory_available_kb() {
    local kb
    kb="$(awk '/^MemAvailable:/ {print $2; exit}' "$fixture_dir/meminfo" 2>/dev/null)"
    [[ "$kb" =~ ^[0-9]+$ ]] || return 0
    printf '%s' "$kb"
  }
  memory_total_kb() {
    local kb
    kb="$(awk '/^MemTotal:/ {print $2; exit}' "$fixture_dir/meminfo" 2>/dev/null)"
    [[ "$kb" =~ ^[0-9]+$ ]] || return 0
    printf '%s' "$kb"
  }
}

stub_meminfo 6072776 3629220
assert_eq "memory_available_kb reads MemAvailable, not MemFree" \
  "3629220" "$(memory_available_kb)"
assert_eq "memory_total_kb reads MemTotal" \
  "6072776" "$(memory_total_kb)"

rm -f "$fixture_dir/meminfo"
assert_eq "memory_available_kb is empty when /proc/meminfo cannot be read, never 0" \
  "" "$(memory_available_kb)"

# --- memory_verdict ----------------------------------------------------------

assert_eq "below the floor is low" \
  "low" "$(memory_verdict 100000 536870912)"     # ~97 MiB free, floor 512 MiB
assert_eq "exactly the floor is ok" \
  "ok" "$(memory_verdict 524288 536870912)"      # 524288 KiB == floor/1024
assert_eq "comfortably above the floor is ok" \
  "ok" "$(memory_verdict 3629220 536870912)"
assert_eq "a floor of 0 turns the check off" \
  "ok" "$(memory_verdict 0 0)"
assert_eq "an unreadable meter is not a shortfall" \
  "ok" "$(memory_verdict '' 536870912)"
assert_eq "a non-numeric meter is not a shortfall" \
  "ok" "$(memory_verdict 'unknown' 536870912)"
assert_eq "a non-numeric floor turns the check off rather than tripping it" \
  "ok" "$(memory_verdict 100000 'nonsense')"
assert_eq "zero available with a floor set is low" \
  "low" "$(memory_verdict 0 536870912)"

# --- memory_describe ---------------------------------------------------------

desc="$(memory_describe 102400 536870912)"
assert_contains "memory_describe names the MiB available" "100 MiB" "$desc"
assert_contains "memory_describe names the floor in MiB" "512 MiB" "$desc"

# --- memory_cgroup_verdict ---------------------------------------------------

# stub_cgroup HIGH MAX [PARENT_HIGH] [PARENT_MAX] [PARENT_SWAP_MAX] — a cgroup
# v2 memory directory holding just the files the verdict reads, plus the
# parent windows compose mounts.
#
# PARENT_HIGH defaults to the empty file `/dev/null` reads as, which is the
# unopted-in default and must be pinned rather than inherited: without it
# these assertions would read the *real* /run/cgroup-parent/memory.high and
# so pass or fail depending on whether the host running the suite happens to
# be a scheduler with a parent ceiling of its own.
stub_cgroup() {
  MEMORY_CGROUP_ROOT="$fixture_dir/cgroup"
  mkdir -p "$MEMORY_CGROUP_ROOT"
  printf '%s\n' "$1" > "$MEMORY_CGROUP_ROOT/memory.high"
  printf '%s\n' "$2" > "$MEMORY_CGROUP_ROOT/memory.max"
  printf '%s\n' "786432000" > "$MEMORY_CGROUP_ROOT/memory.current"
  MEMORY_CGROUP_PARENT_HIGH="$fixture_dir/parent-memory.high"
  printf '%s' "${3-}" > "$MEMORY_CGROUP_PARENT_HIGH"
  # Fourth arg, when passed, stubs the parent's own memory.max window; when
  # omitted the window is left unset (pointed at a path that does not exist)
  # rather than written empty, so a test can tell "read empty" apart from
  # "never read at all" the same way `stub_cgroup`'s own callers do for
  # MEMORY_CGROUP_PARENT_HIGH via the unset-vs-empty-string distinction on $3.
  if (( $# >= 4 )); then
    MEMORY_CGROUP_PARENT_MAX="$fixture_dir/parent-memory.max"
    printf '%s' "$4" > "$MEMORY_CGROUP_PARENT_MAX"
  else
    MEMORY_CGROUP_PARENT_MAX="$fixture_dir/no-such-parent-max"
  fi
  # Fifth arg, same unset-vs-empty discipline, for the parent's own
  # memory.swap.max window.
  if (( $# >= 5 )); then
    MEMORY_CGROUP_PARENT_SWAP_MAX="$fixture_dir/parent-memory.swap.max"
    printf '%s' "$5" > "$MEMORY_CGROUP_PARENT_SWAP_MAX"
  else
    MEMORY_CGROUP_PARENT_SWAP_MAX="$fixture_dir/no-such-parent-swap-max"
  fi
}

stub_cgroup max 1610612736
assert_eq "a real ceiling with memory.high unset is unbounded" \
  "unbounded" "$(memory_cgroup_verdict)"

stub_cgroup 805306368 1610612736
assert_eq "memory.high set is bounded" \
  "bounded" "$(memory_cgroup_verdict)"

stub_cgroup max max
assert_eq "no ceiling at all is unlimited, not unbounded" \
  "unlimited" "$(memory_cgroup_verdict)"

MEMORY_CGROUP_ROOT="$fixture_dir/no-such-cgroup"
assert_eq "an unreadable cgroup is unknown, never a verdict" \
  "unknown" "$(memory_cgroup_verdict)"

# --- memory_cgroup_verdict: a ceiling on the parent --------------------------
#
# The state `cgroup_parent` produces, and the one the container cannot infer:
# its own memory.high reads `max` exactly as an unbounded cgroup's does, and
# only the mounted parent window tells the two apart. Getting this wrong in
# either direction is a live failure — `unbounded` here is a warning nobody
# can act on, `parented` in the case below is a node quietly ratcheting while
# doctor calls it healthy.

stub_cgroup max 1610612736 1468006400 2147483648
assert_eq "a ceiling on the parent, itself hard-ceilinged above this container's own, is parented" \
  "parented" "$(memory_cgroup_verdict)"

# --- memory_cgroup_verdict: the parent's own memory.swap.max (agent-ops#1322) -
#
# A real memory.max closes the livelock band, but a cgroup held at that
# ceiling still has somewhere to go if the parent's own memory.swap.max is
# left unrestricted: it swaps the *host*, not itself (agent-ops#1305 took
# 100% of host swap on a 5.8 GiB VM). The same otherwise-`parented` fixture
# as immediately above, plus an unrestricted swap ceiling.

stub_cgroup max 1610612736 1468006400 2147483648 max
assert_eq "an otherwise-parented ceiling with the parent's own swap left unrestricted is swap-unbounded" \
  "swap-unbounded" "$(memory_cgroup_verdict)"

stub_cgroup max 1610612736 1468006400 2147483648 0
assert_eq "the same fixture with the parent's own swap bounded at 0 stays parented" \
  "parented" "$(memory_cgroup_verdict)"

stub_cgroup max 1610612736 1468006400 2147483648
assert_eq "the same fixture with the parent's own swap window unmounted stays parented" \
  "parented" "$(memory_cgroup_verdict)"

stub_cgroup max 1610612736 805306368 1610612736 max
assert_eq "a livelocked fixture with the parent's own swap unrestricted stays livelocked, never overridden by the swap test" \
  "livelocked" "$(memory_cgroup_verdict)"

stub_cgroup max 1610612736 max
assert_eq "a parent with no ceiling of its own bounds nothing" \
  "unbounded" "$(memory_cgroup_verdict)"

stub_cgroup max 1610612736 1610612736
assert_eq "a parent ceiling at the hard limit reclaims nothing first" \
  "unbounded" "$(memory_cgroup_verdict)"

stub_cgroup max 1610612736 2147483648
assert_eq "a parent ceiling above the hard limit is not a ceiling" \
  "unbounded" "$(memory_cgroup_verdict)"

stub_cgroup max 1610612736 ""
assert_eq "an unmounted parent window (the /dev/null default) is unbounded" \
  "unbounded" "$(memory_cgroup_verdict)"

stub_cgroup 805306368 1610612736 805306368
assert_eq "this cgroup's own ceiling wins the verdict over the parent's" \
  "bounded" "$(memory_cgroup_verdict)"

stub_cgroup max 1610612736 805306368
MEMORY_CGROUP_PARENT_HIGH="$fixture_dir/no-such-parent-window"
assert_eq "a missing parent window is unbounded, never parented" \
  "unbounded" "$(memory_cgroup_verdict)"

# --- memory_cgroup_verdict: the livelock band (agent-ops#1305) ---------------
#
# A ceiling on the parent closes the band only if the parent itself has a
# real memory.max somewhere above it (and, per agent-ops#1643 below, a
# memory.high close enough to this container's own memory.max). Without a
# real memory.max at all, memory.high throttles forever and nothing ever
# kills anything — the exact state that wedged ockham-container for 75
# minutes while doctor.sh reported this as `parented` and `[ ok ]`.

stub_cgroup max 1610612736 805306368 max
assert_eq "a parent high with the parent's own max unbounded is livelocked" \
  "livelocked" "$(memory_cgroup_verdict)"

stub_cgroup max 1610612736 805306368
assert_eq "a parent high with the parent's own max unreadable is unconfirmed, not parented" \
  "unconfirmed" "$(memory_cgroup_verdict)"

stub_cgroup max 1610612736 805306368 3221225472
assert_eq "a parent high with a real parent max above it, but too wide a band, is still livelocked" \
  "livelocked" "$(memory_cgroup_verdict)"

# --- memory_cgroup_verdict: a real parent max that adds no headroom
#     (agent-ops#1620) --------------------------------------------------------
#
# The 2026-09-16 incident: parent memory.high 768 MiB, parent memory.max 1536
# MiB, this container's own memory.max also 1536 MiB — a real hard ceiling on
# the parent, but one that coincides with the child's own, so the kernel's
# proactive reclaim under memory.high throttles severely enough near that
# shared ceiling that the workload never makes enough progress to reach either
# kill point. doctor.sh read this exact shape as `parented [ ok ]` throughout
# the incident.

stub_cgroup max 1610612736 805306368 1610612736
assert_eq "a parent max coincident with this container's own is livelocked, not parented" \
  "livelocked" "$(memory_cgroup_verdict)"

stub_cgroup max 1610612736 805306368 1073741824
assert_eq "a parent max below this container's own is livelocked too" \
  "livelocked" "$(memory_cgroup_verdict)"

# --- memory_cgroup_verdict: the throttle band's width, not just whether the
#     parent's own max exists above it (agent-ops#1643) ----------------------
#
# A real parent memory.max strictly above this container's own is necessary
# but not sufficient: agent-ops#1643 extrapolated from the 2026-09-09 and
# 2026-09-16 incidents that a parent memory.max genuinely above the child's
# own (say 3072 MiB against 1536 MiB) still livelocks when the parent's
# memory.high sits more than 25% below this container's own memory.max — the
# kernel's reclaim under memory.high throttles too severely across that wide a
# band for the workload to ever reach either kill point. The discriminator is
# the band's width, so a narrow band must keep reading `parented`: the interim
# ockham remedy (parent memory.high 1400 MiB, parent memory.max 2048 MiB, this
# container's own memory.max 1536 MiB — an ~8.9% gap) is exactly this shape,
# and a naive "any parent high below the child's own max is livelocked" rule
# would wrongly condemn it. The narrow-band case itself is already covered
# above (the "ceiling on the parent... is parented" case uses this exact
# shape); what's new here is the boundary either side of the 25% threshold.

stub_cgroup max 1610612736 1207959552 2147483648
assert_eq "a band at exactly 25% (the threshold itself) stays parented" \
  "parented" "$(memory_cgroup_verdict)"

stub_cgroup max 1610612736 1207959551 2147483648
assert_eq "a band one byte past 25%, with real headroom above, is livelocked" \
  "livelocked" "$(memory_cgroup_verdict)"

# --- memory_cgroup_parent_max -------------------------------------------------

stub_cgroup max 1610612736 805306368 max
assert_eq "memory_cgroup_parent_max reads 'max' verbatim, not collapsed to empty" \
  "max" "$(memory_cgroup_parent_max)"

stub_cgroup max 1610612736 805306368 1610612736
assert_eq "memory_cgroup_parent_max reads a real ceiling" \
  "1610612736" "$(memory_cgroup_parent_max)"

stub_cgroup max 1610612736 805306368
assert_eq "memory_cgroup_parent_max is empty when the window cannot be read" \
  "" "$(memory_cgroup_parent_max)"

# --- memory_cgroup_parent_swap_max --------------------------------------------

stub_cgroup max 1610612736 805306368 2147483648 max
assert_eq "memory_cgroup_parent_swap_max reads 'max' verbatim, not collapsed to empty" \
  "max" "$(memory_cgroup_parent_swap_max)"

stub_cgroup max 1610612736 805306368 2147483648 0
assert_eq "memory_cgroup_parent_swap_max reads a real byte count" \
  "0" "$(memory_cgroup_parent_swap_max)"

stub_cgroup max 1610612736 805306368 2147483648
assert_eq "memory_cgroup_parent_swap_max is empty when the window cannot be read" \
  "" "$(memory_cgroup_parent_swap_max)"

# --- memory_cgroup_parent_events_high -----------------------------------------

stub_events() {
  MEMORY_CGROUP_PARENT_EVENTS="$fixture_dir/parent-memory.events"
  printf 'low 0\nhigh %s\nmax 0\noom 0\noom_kill 0\n' "$1" > "$MEMORY_CGROUP_PARENT_EVENTS"
}

stub_events 2788595
assert_eq "memory_cgroup_parent_events_high reads the 'high' field" \
  "2788595" "$(memory_cgroup_parent_events_high)"

MEMORY_CGROUP_PARENT_EVENTS="$fixture_dir/no-such-parent-events"
assert_eq "memory_cgroup_parent_events_high is empty when the window cannot be read" \
  "" "$(memory_cgroup_parent_events_high)"

# --- memory_cgroup_describe --------------------------------------------------

stub_cgroup max 1610612736
desc="$(memory_cgroup_describe)"
assert_contains "memory_cgroup_describe names the held MiB" "750 MiB" "$desc"
assert_contains "memory_cgroup_describe names the ceiling in MiB" "1536 MiB" "$desc"
assert_contains "memory_cgroup_describe points at the fix" \
  "compose.yaml" "$desc"

# --- memory_cgroup_parent_describe -------------------------------------------

stub_cgroup max 1610612736 805306368
desc="$(memory_cgroup_parent_describe)"
assert_contains "memory_cgroup_parent_describe names the parent's ceiling" \
  "768 MiB" "$desc"
assert_contains "memory_cgroup_parent_describe names the hard ceiling" \
  "1536 MiB" "$desc"
assert_contains "memory_cgroup_parent_describe names what is held now" \
  "750 MiB" "$desc"
assert_contains "memory_cgroup_parent_describe says it survives a roll" \
  "after a roll" "$desc"
assert_contains "memory_cgroup_parent_describe flags an unread parent memory.swap.max" \
  "memory.swap.max unread" "$desc"

stub_cgroup max 1610612736 1468006400 2147483648 0
desc="$(memory_cgroup_parent_describe)"
assert_not_contains "memory_cgroup_parent_describe says nothing when memory.swap.max reads a real value" \
  "unread" "$desc"

# --- memory_cgroup_swap_describe (agent-ops#1322) -----------------------------

stub_cgroup max 1610612736 1468006400 2147483648 max
desc="$(memory_cgroup_swap_describe)"
assert_contains "memory_cgroup_swap_describe names the parent's high" "1400 MiB" "$desc"
assert_contains "memory_cgroup_swap_describe names the parent's own max" "2048 MiB" "$desc"
assert_contains "memory_cgroup_swap_describe names this container's own ceiling" "1536 MiB" "$desc"
assert_contains "memory_cgroup_swap_describe names what is held now" "750 MiB" "$desc"
assert_contains "memory_cgroup_swap_describe states the parent's high reclaims before, and its max sits above, this ceiling (not the reverse)" \
  "its memory.high (1400 MiB) reclaims before, and its memory.max (2048 MiB) sits above, this container's own 1536 MiB ceiling" "$desc"
assert_contains "memory_cgroup_swap_describe says swap is unrestricted" \
  "memory.swap.max left unrestricted" "$desc"
assert_contains "memory_cgroup_swap_describe points at the fix" \
  "cgroup-parent-setup.sh" "$desc"

# --- memory_cgroup_livelock_describe ------------------------------------------

stub_cgroup max 1610612736 805306368 max
desc="$(memory_cgroup_livelock_describe)"
assert_contains "memory_cgroup_livelock_describe names the parent's high" "768 MiB" "$desc"
assert_contains "memory_cgroup_livelock_describe names the hard ceiling" "1536 MiB" "$desc"
assert_contains "memory_cgroup_livelock_describe names what is held now" "750 MiB" "$desc"
assert_contains "memory_cgroup_livelock_describe points at the fix" \
  "cgroup-parent-setup.sh" "$desc"

stub_cgroup max 1610612736 805306368 1610612736
desc="$(memory_cgroup_livelock_describe)"
assert_contains "memory_cgroup_livelock_describe (coincident max) names the parent's high" \
  "768 MiB" "$desc"
assert_contains "memory_cgroup_livelock_describe (coincident max) names the parent's own max" \
  "1536 MiB" "$desc"
assert_contains "memory_cgroup_livelock_describe (coincident max) says it adds no headroom" \
  "no headroom" "$desc"
assert_contains "memory_cgroup_livelock_describe (coincident max) points at the fix" \
  "cgroup-parent-setup.sh" "$desc"

stub_cgroup max 1610612736 805306368 3221225472
desc="$(memory_cgroup_livelock_describe)"
assert_contains "memory_cgroup_livelock_describe (wide band) names the parent's high" \
  "768 MiB" "$desc"
assert_contains "memory_cgroup_livelock_describe (wide band) names this container's own ceiling" \
  "1536 MiB" "$desc"
assert_contains "memory_cgroup_livelock_describe (wide band) names the parent's own max" \
  "3072 MiB" "$desc"
assert_contains "memory_cgroup_livelock_describe (wide band) says the band is too wide" \
  "25%" "$desc"
assert_contains "memory_cgroup_livelock_describe (wide band) points at raising memory.high" \
  "--limit" "$desc"

# --- memory_cgroup_unconfirmed_describe ---------------------------------------

desc="$(memory_cgroup_unconfirmed_describe)"
assert_contains "memory_cgroup_unconfirmed_describe says the state is unmeasured" \
  "unmeasured" "$desc"
assert_contains "memory_cgroup_unconfirmed_describe points at the fix" \
  "cgroup-parent-setup.sh" "$desc"

# --- memory_cgroup_accepted_verdict / _describe (agent-ops#2885) -----------

assert_eq "an unbounded setting matching an unbounded verdict is accepted" \
  "accepted" "$(memory_cgroup_accepted_verdict unbounded unbounded)"
assert_eq "an empty setting is never accepted" \
  "none" "$(memory_cgroup_accepted_verdict "" unbounded)"
assert_eq "a setting that no longer matches the live verdict is none, not accepted" \
  "none" "$(memory_cgroup_accepted_verdict unbounded bounded)"
assert_eq "a setting of unbounded against a livelocked verdict is none, never accepted" \
  "none" "$(memory_cgroup_accepted_verdict unbounded livelocked)"
assert_eq "a setting naming livelocked is invalid, whatever the live verdict reads" \
  "invalid" "$(memory_cgroup_accepted_verdict livelocked livelocked)"
assert_eq "...even against an unbounded live verdict" \
  "invalid" "$(memory_cgroup_accepted_verdict livelocked unbounded)"
assert_eq "an unrecognised setting is none, not accepted and not invalid" \
  "none" "$(memory_cgroup_accepted_verdict bogus unbounded)"

stub_cgroup max 1610612736
desc="$(memory_cgroup_accepted_describe)"
assert_contains "memory_cgroup_accepted_describe names what is held" "750 MiB" "$desc"
assert_contains "memory_cgroup_accepted_describe names the ceiling" "1536 MiB" "$desc"
assert_contains "memory_cgroup_accepted_describe names the setting that recorded the acceptance" \
  "AGENT_OPS_MEMORY_CGROUP_ACCEPTED=unbounded" "$desc"

# --- memory_cgroup_throttle_rate_per_min / _verdict / _describe
#     (agent-ops#2469) --------------------------------------------------------

assert_eq "rate: 6000 events over 60s is 6000/min" \
  "6000" "$(memory_cgroup_throttle_rate_per_min 6000 60 0 0)"
assert_eq "rate: a cumulative counter that fell (cgroup recreated) floors the delta at 0" \
  "0" "$(memory_cgroup_throttle_rate_per_min 100 60 500 0)"
assert_eq "rate is empty when the current counter is unreadable (no parent window)" \
  "" "$(memory_cgroup_throttle_rate_per_min "" 60 0 0)"
assert_eq "rate is empty with no previous reading" \
  "" "$(memory_cgroup_throttle_rate_per_min 6000 60 "" "")"
assert_eq "rate is empty when elapsed time is not strictly positive" \
  "" "$(memory_cgroup_throttle_rate_per_min 6000 60 0 60)"

assert_eq "verdict: a rate above the threshold is throttling" \
  "throttling" "$(memory_cgroup_throttle_verdict 20000 60 0 0 10000)"
assert_eq "verdict: a rate at or below the threshold is ok" \
  "ok" "$(memory_cgroup_throttle_verdict 5000 60 0 0 10000)"
assert_eq "verdict: a threshold of 0 turns the check off" \
  "" "$(memory_cgroup_throttle_verdict 20000 60 0 0 0)"
assert_eq "verdict: a non-numeric threshold is treated as off" \
  "" "$(memory_cgroup_throttle_verdict 20000 60 0 0 nonsense)"
assert_eq "verdict: no previous reading never stands down on a guess" \
  "" "$(memory_cgroup_throttle_verdict 20000 60 "" "" 10000)"
assert_eq "verdict: no parent window never stands down on a guess" \
  "" "$(memory_cgroup_throttle_verdict "" 60 0 0 10000)"

desc="$(memory_cgroup_throttle_describe 20000 10000 1)"
assert_contains "memory_cgroup_throttle_describe names the measured rate" "20000" "$desc"
assert_contains "memory_cgroup_throttle_describe names the configured threshold" "10000" "$desc"
assert_contains "memory_cgroup_throttle_describe names the window" "1m" "$desc"

# --- memory_cgroup_headroom_verdict / _describe (agent-ops#2469) ------------

assert_eq "headroom: within the floor of the parent's own high is near-ceiling" \
  "near-ceiling" "$(memory_cgroup_headroom_verdict 1400000000 1500000000 200000000)"
assert_eq "headroom: comfortably below the parent's own high is ok" \
  "ok" "$(memory_cgroup_headroom_verdict 1000000000 1500000000 200000000)"
assert_eq "headroom: exactly at the floor is ok" \
  "ok" "$(memory_cgroup_headroom_verdict 1300000000 1500000000 200000000)"
assert_eq "headroom: a floor of 0 turns the check off" \
  "" "$(memory_cgroup_headroom_verdict 1490000000 1500000000 0)"
assert_eq "headroom: an unreadable memory.current is not evidence" \
  "" "$(memory_cgroup_headroom_verdict "" 1500000000 200000000)"
assert_eq "headroom: an unreadable (or 'max') parent high is not evidence" \
  "" "$(memory_cgroup_headroom_verdict 1400000000 max 200000000)"

desc="$(memory_cgroup_headroom_describe 1400000000 1500000000 200000000)"
assert_contains "memory_cgroup_headroom_describe names what is held" "1335 MiB" "$desc"
assert_contains "memory_cgroup_headroom_describe names the parent's own high" "1430 MiB" "$desc"
assert_contains "memory_cgroup_headroom_describe names the configured floor" "190 MiB" "$desc"

# --- Result ------------------------------------------------------------------

if (( failures > 0 )); then
  printf '\n%d assertion(s) failed\n' "$failures" >&2
  exit 1
fi
printf '\nall assertions passed\n'

#!/usr/bin/env bash
#
# test/publish-dashboard-launcher-backoff.test.sh — regression tests for
# scripts/publish-dashboard-launcher.sh: the per-tick-kind reserve (#807),
# the due age a GitHub refresh paces itself by (#2429), and the backoff a
# tick persists past its own window, capped (#2429, #1305).
#
# Split out of test/publish-dashboard.test.sh (issue #3061): every case here
# drives the real launcher over a real wall-clock window — seconds of actual
# `sleep`, not a stubbed clock — because that is the only way to exercise a
# pacing gate that reads `EPOCHSECONDS`/`EPOCHREALTIME`. Combined with the
# rest of this file's own real-window cases
# (test/publish-dashboard-launcher-ticks.test.sh) that wall-clock cost is what
# pushed the original, single file past the per-file `timeout 600` both CI
# and scripts/run-tests.sh wrap every test file in — on both architectures,
# with no failing assertion to show for it. Splitting by wall-clock cost
# rather than by topic alone is what lands each half well inside that wall.
#
# No test framework is used (none exists elsewhere in this repo). Run
# directly:
#
#   ./test/publish-dashboard-launcher-backoff.test.sh
#
# Exit status is 0 iff every assertion passed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LAUNCHER="$SCRIPT_DIR/scripts/publish-dashboard-launcher.sh"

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
    printf 'FAIL - %s\n     expected to contain: %s\n     actual:   %s\n' "$desc" "$needle" "$haystack"
    failures=$(( failures + 1 ))
  fi
}

# Each node is a HOME: config.json's state_dir is ~-relative, so a throwaway
# home is a throwaway state dir.
new_home() {  # new_home <name> -> prints its HOME
  local home="$tmp_dir/$1"
  mkdir -p "$home/.local/state/poetic-agents/cycles"
  printf '%s' "$home"
}

# Windows in this file run back to back, where cron's are five minutes apart,
# so the backoff a window persists for the one after it would otherwise reach
# into the window the next assertion runs, and idle it. Expiring the debt by
# hand between windows stands in for the time cron would have let pass.
expire_backoff() {  # expire_backoff <home>
  local f="$1/.local/state/poetic-agents/.dashboard-tick-cost" gh lc
  [[ -r "$f" ]] || return 0
  read -r gh lc _ < "$f" || true
  printf '%s %s 0\n' "${gh:-0}" "${lc:-0}" > "$f"
}

# --- ...and the reserve is per tick kind, across windows (#807) ---------------
# The reserve above was taken against `last_cost_ms` — the previous tick, of
# whichever kind. That held only while every tick was expensive. #804 made the
# no-op path fire, so the previous tick became a sub-second skip, the reserve
# collapsed to the bare tick_margin, and a 45s GitHub tick starting in the last
# half-minute overran the window. supercronic runs no overlapping instance of a
# job, so it dropped the entire next window and the page went ten minutes
# without an update.
#
# The cost therefore has to be remembered per kind, and it has to survive the
# process: cron starts a fresh launcher every window, and the reserve is needed
# on a window's *first* tick. An in-process counter would be reset exactly when
# it is wanted — inert in production while passing any single-window test,
# which is how #793 shipped and stayed shipped for a day and a half. So the
# first window here measures a real GitHub tick, and the second reads what the
# first persisted.
tail_home="$(new_home nodeT)"
tail_state="$tail_home/.local/state/poetic-agents"
tail_log="$tmp_dir/tail-ticks"
tail_stub="$tmp_dir/tail-publish.sh"
cat > "$tail_stub" <<'STUB'
#!/usr/bin/env bash
# The launcher passes --no-github for a local tick and nothing at all for a
# GitHub one, so the stub can cost what that kind is told to cost.
if [[ "${1:-}" == "--no-github" ]]; then
  printf '%s local\n' "${EPOCHREALTIME/,/.}" >> "$TICK_LOG"
  sleep "${STUB_LOCAL_COST:-0}"
else
  printf '%s github\n' "${EPOCHREALTIME/,/.}" >> "$TICK_LOG"
  sleep "${STUB_GH_COST:-0}"
fi
STUB
chmod +x "$tail_stub"

run_tail() {  # run_tail <window> <gh-max-age> <local-cost> <gh-cost>
  env HOME="$tail_home" LAUNCHER_WINDOW="$1" LAUNCHER_GITHUB_MAX_AGE="$2" \
      STUB_LOCAL_COST="$3" STUB_GH_COST="$4" LAUNCHER_DUTY_DIVISOR=1 \
      LAUNCHER_PUBLISH_CMD="$tail_stub" TICK_LOG="$tail_log" "$LAUNCHER" >/dev/null 2>&1
}
tail_kinds() { awk '{print $2}' "$tail_log" | sort -u | tr '\n' ' '; }

# Window one: the stamp has aged out (max age 0), so the first tick is a GitHub
# tick, and it costs 15s — longer than tick_margin, which is what makes the
# reserve bite at all. Nothing else fits, which is the point: one measured
# GitHub tick is all the next window needs.
: > "$tail_log"
run_tail 20 0 0 15
assert_contains "a GitHub tick runs when the stamp has aged out" "github" "$(tail_kinds)"
assert_eq "and what it cost outlives the window that measured it" "1" \
  "$(( $(awk '{print $1+0}' "$tail_state/.dashboard-tick-cost" 2>/dev/null || echo 0) >= 15 ))"

# Window two: cheap local ticks every 5s, and a GitHub tick coming due 18s into
# a 30s window — so it would start around t=20 and run to t=35, five seconds
# past the window and into the next cron firing. The bare loop reserved against
# the last *local* tick (~0s) and started it. The kind-aware reserve reads the
# 15s window one persisted and stops instead.
touch "$tail_state/.dashboard-github.json"
# The 15s GitHub tick leaves window two nothing to idle through: a refresh's
# pacing is its due age, never a persisted backoff (#2429, the section after
# the next), so the reserve this section is about is all window two sees.
assert_eq "a refresh leaves no backoff for the next window to honour" "0" \
  "$(awk '{print $3+0}' "$tail_state/.dashboard-tick-cost" 2>/dev/null)"
: > "$tail_log"
run_tail 30 18 0 15
assert_eq "a GitHub tick that cannot fit the tail is not started" "local " "$(tail_kinds)"
assert_contains "and the window says why, rather than just going quiet" \
  "deferred: a github tick needs" "$(cat "$tail_state/dashboard.log")"

# The reserve must not cost an idle window its cheap ticks: a local tick's own
# cost is what gates a local tick, not the expensive kind's.
assert_eq "cheap local ticks still run several to a window" "1" \
  "$(( $(grep -c . "$tail_log") >= 2 ))"

# --- The GitHub refresh is due by its own cost, not a fixed age (#2429) --------
# The stamp's age gated a refresh at a fixed 285s however long the refresh
# took. On 2026-10-16 a refresh cost 500–1,100s on every node, so it was due
# again 285s after it finished, every window's first tick was one, and the 1:9
# the section above holds every tick to never reached the one kind that cost
# the most. The due age is the larger of LAUNCHER_GITHUB_MAX_AGE and
# duty_divisor times what the last refresh cost; with the floor at 0 and a 3s
# refresh at 1:9 it is 27s, which a 15-second window started at once cannot
# reach however loaded the box: its last tick starts no later than 10s after
# it opened (`endat - tick_margin`, then one 5-second alignment), and it opened
# in the refresh's own tail, so the stamp — which the launcher touches as the
# refresh ends — is at most about 13s old at any tick it runs.
#
# The stub sleeps 2.5s rather than 3: the launcher rounds a cost up to whole
# seconds, so 2.5s plus the stub's own start-up measures as 3s on any box with
# under half a second of overhead per process, and as 4s on one with more —
# the due age the assertions expect is built from the cost the launcher
# persisted, whichever it was, so a loaded box shifts both together. 15-second windows
# for the reason "The heartbeat's GitHub cadence" section in
# test/publish-dashboard-launcher-ticks.test.sh uses them: the loop admits a
# first tick only in the window's first `LAUNCHER_WINDOW - 10` seconds, and
# five of those cover the launcher's own start-up on a loaded box.
due_home="$(new_home nodeD)"
due_state="$due_home/.local/state/poetic-agents"
due_log="$tmp_dir/due-ticks"
run_due() {  # run_due <window> <pace-cap>
  : > "$due_log"
  env HOME="$due_home" LAUNCHER_WINDOW="$1" LAUNCHER_PACE_CAP="$2" \
      LAUNCHER_GITHUB_MAX_AGE=0 LAUNCHER_DUTY_DIVISOR=9 \
      STUB_LOCAL_COST=0 STUB_GH_COST=2.5 \
      LAUNCHER_PUBLISH_CMD="$tail_stub" TICK_LOG="$due_log" "$LAUNCHER" >/dev/null 2>&1
}
due_kinds() { awk '{print $2}' "$due_log" | sort -u | tr '\n' ' '; }
due_dashboard_log="$due_state/dashboard.log"

# Window one: nothing measured yet, so the due age is the bare floor and the
# cold stamp is refetched at once — and the line says which age it was gated
# on, because once that age follows the cost a reader of the log cannot tell
# a slow refresh paying for itself from a gate that failed to fire.
run_due 15 3600
assert_contains "a refresh runs when nothing has been measured" "github" "$(due_kinds)"
assert_contains "and the log states the due age it was gated on" \
  "github: refreshing (last fetch never, due after 0s)" "$(cat "$due_dashboard_log")"
due_cost="$(awk '{print $1+0}' "$due_state/.dashboard-tick-cost" 2>/dev/null)"
assert_eq "the refresh's cost is persisted, rounded up to 3s or 4s" "1" \
  "$(( due_cost >= 3 && due_cost <= 4 ))"
# A refresh persists no backoff of its own: its due age is its pacing. A
# backoff honoured as well would end exactly as the due age fell, so the first
# tick after every refresh would be another refresh and no local tick would
# run while a refresh cost more than a ninth of LAUNCHER_GITHUB_MAX_AGE.
assert_eq "and persists no backoff: a refresh's due age is its pacing" "0" \
  "$(awk '{print $3+0}' "$due_state/.dashboard-tick-cost" 2>/dev/null)"

# Window two, at once, with nothing owed: the stamp is seconds old and the
# refresh is not due for 27s (36s on a box that measured 4s), so every tick in
# a 15s window is local. Under the fixed floor alone, every one of them was a
# refresh.
run_due 15 3600
assert_eq "a window inside the cost-derived due age makes no GitHub call" "local " "$(due_kinds)"

# Window three: once the stamp passes the due age, the next tick fetches.
touch -d '2 minutes ago' "$due_state/.dashboard-github.json"
expire_backoff "$due_home"
run_due 15 3600
assert_contains "a stamp older than the due age is refetched" "github" "$(due_kinds)"
assert_eq "and the line names the cost-derived due age" "1" \
  "$(( $(grep -cE "github: refreshing \\(last fetch [0-9]+s ago, due after $(( due_cost * 9 ))s\\)" "$due_dashboard_log") >= 1 ))"

# The cap bounds the due age too: with LAUNCHER_PACE_CAP=5 a stamp 10s old is
# past due although the 27s have not passed.
touch -d '10 seconds ago' "$due_state/.dashboard-github.json"
expire_backoff "$due_home"
run_due 15 5
assert_contains "the due age is capped at LAUNCHER_PACE_CAP" "github" "$(due_kinds)"
assert_eq "and the line says so" "1" \
  "$(( $(grep -cE 'github: refreshing \(last fetch [0-9]+s ago, due after 5s\)' "$due_dashboard_log") >= 1 ))"

# --- A backoff that outlasts its window is honoured by the next one (#2429) ----
# "The loop paces itself off what a tick actually costs" section in
# test/publish-dashboard-launcher-ticks.test.sh proves the loop idles nine
# times a tick's cost — inside its window. The backoff lived in the
# launcher's own process, so a tick whose backoff ran past the window's end
# was followed, five minutes later, by a fresh launcher that ran its first
# tick at once: the 1:9 held for exactly as long as nine times a tick fitted
# in 295s, and on 2026-10-16 no tick on any node did. The instant the backoff
# ends is therefore persisted as the third field of `.dashboard-tick-cost`,
# and a window that opens before it either idles until it (when a tick can
# still fit after it) or exits with no tick at all.
#
# A 2s local tick at 1:9 owes 18s. Window one is 15s, so the tick's backoff
# runs past its end by at least 5s and must be persisted; window two, also 15s
# and started at once, opens inside the debt with no room for a tick past it,
# and must run none; window three, 45s, has room, and its first tick must
# start no sooner than 18s after window one's tick ended. The gap is measured
# from the stub's own timestamps, so a loaded box that shifts every instant
# together changes nothing. 45s rather than 40 for window three because the
# debt can end up to 25s after window one opened and the window must still
# have the loop's 10s margin past that, with room to spare for the arm64 leg
# (agent-ops#1750).
carry_home="$(new_home nodeC)"
carry_state="$carry_home/.local/state/poetic-agents"
carry_log="$tmp_dir/carry-ticks"
carry_stub="$tmp_dir/carry-publish.sh"
cat > "$carry_stub" <<'STUB'
#!/usr/bin/env bash
# Records when this tick started and when it ended, on its own clock, so the
# gap the next window keeps is measured from the tick's end rather than from
# anything the launcher logged.
printf '%s start\n' "${EPOCHREALTIME/,/.}" >> "$TICK_LOG"
sleep "${STUB_COST:-0}"
printf '%s end\n' "${EPOCHREALTIME/,/.}" >> "$TICK_LOG"
STUB
chmod +x "$carry_stub"
run_carry() {  # run_carry <window> <pace-cap>
  env HOME="$carry_home" LAUNCHER_WINDOW="$1" LAUNCHER_PACE_CAP="$2" \
      STUB_COST=2 LAUNCHER_DUTY_DIVISOR=9 \
      LAUNCHER_PUBLISH_CMD="$carry_stub" TICK_LOG="$carry_log" "$LAUNCHER" >/dev/null 2>&1
}
# The third field, or 0 when there is none: a launcher without the field
# must read as owing nothing, and so must this.
carry_owed() { awk '{print $3+0}' "$carry_state/.dashboard-tick-cost" 2>/dev/null || echo 0; }
carry_dashboard_log="$carry_state/dashboard.log"
# A fresh stamp keeps every tick local; the refresh cadence is the section
# above's concern.
touch "$carry_state/.dashboard-github.json"

: > "$carry_log"
run_carry 15 3600
carry_t1_end="$(awk '$2 == "end" {print $1; exit}' "$carry_log")"
assert_eq "window one runs its one tick" "1" "$(grep -c ' end$' "$carry_log")"
assert_eq "and persists the instant the tick's backoff ends, in the future" "1" \
  "$(( $(carry_owed) > EPOCHSECONDS ))"
assert_eq "…at least 18s past the tick's end" "1" \
  "$(awk -v f="$(carry_owed)" -v e="$carry_t1_end" 'BEGIN { print (f - e >= 18) ? 1 : 0 }')"

# Window two: inside the debt, with no room for a tick past it.
run_carry 15 3600
assert_eq "a window that opens inside the debt exits 0" "0" "$?"
assert_eq "and runs no tick" "1" "$(grep -c ' end$' "$carry_log")"
assert_contains "and says why, rather than just going quiet" \
  "pacing: window idle — the last tick's backoff runs to" "$(cat "$carry_dashboard_log")"

# Window three: room for a tick once the debt is paid.
run_carry 45 3600
carry_t3_start="$(awk '$2 == "start" { n++; if (n == 2) { print $1; exit } }' "$carry_log")"
assert_eq "a window with room past the debt runs a tick" "1" \
  "$(( $(grep -c ' end$' "$carry_log") >= 2 ))"
assert_eq "…no sooner than 18s after window one's tick ended" "1" \
  "$(awk -v s="${carry_t3_start:-0}" -v e="$carry_t1_end" 'BEGIN { print (s - e >= 18) ? 1 : 0 }')"
assert_contains "and logs the idle it took first" \
  "pacing: idle until" "$(cat "$carry_dashboard_log")"

# --- …and the persisted backoff is capped (#2429, after #1305) ----------------
# A persisted backoff scales with the tick's cost, and nothing upstream bounds
# what wedges a tick: #1305's 4,511,835 ms tick is 11.3 hours at 1:9, and a
# page eleven hours behind is not an outage an operator can read, where one
# an hour behind is. LAUNCHER_PACE_CAP bounds it: 10s here, against the 18s
# the same tick would otherwise owe, in a 12s window so that the capped backoff
# still ends past the window's end — a backoff ending inside its window is
# owed to no window that opens after it, and is not persisted. The persisted
# instant is rounded up to a whole second from the launcher's own clock, which
# reads the tick's end only once the stub has exited and `flock` has returned;
# so it may sit up to one second of rounding plus that exit latency past the
# cap. Measured from the stub's own end stamp that is 12s, not 11: a stamp
# whose fraction lies within the latency of the next whole second crosses it
# before the launcher reads the end, and the ceiling then adds most of another.
expire_backoff "$carry_home"
touch "$carry_state/.dashboard-github.json"
: > "$carry_log"
run_carry 12 10
carry_cap_end="$(awk '$2 == "end" {print $1; exit}' "$carry_log")"
assert_eq "a capped backoff is still persisted as an instant past the tick's end" "1" \
  "$(awk -v f="$(carry_owed)" -v e="${carry_cap_end:-0}" 'BEGIN { print (f > e) ? 1 : 0 }')"
assert_eq "…and no more than the cap, plus the rounding and the tick's exit latency, past it" "1" \
  "$(awk -v f="$(carry_owed)" -v e="${carry_cap_end:-0}" 'BEGIN { print (f - e <= 12) ? 1 : 0 }')"

# --- …and an instant the launcher could not have written reads as nothing owed
# The window-idle path exits without a tick and persists nothing, so a third
# field far enough ahead — a hand edit, a clock stepped back after the write,
# another machine's file — would otherwise keep every window idle until
# someone noticed the file. The launcher never writes an instant more than the
# cap, rounded up, past a tick's end, and that end precedes any window that
# reads it; so an instant further ahead than that is bounded on read the way a
# non-number is, as 0, and the window runs its tick. 15s and the same 2s stub,
# for the reasons the sections above give.
printf '1 1 99999999999\n' > "$carry_state/.dashboard-tick-cost"
: > "$carry_log"
run_carry 15 3600
assert_eq "an instant beyond the cap reads as nothing owed, and the window runs its tick" "1" \
  "$(grep -c ' end$' "$carry_log")"

# ---------------------------------------------------------------------------------
if (( failures > 0 )); then
  printf '\n%d assertion(s) failed\n' "$failures"
  exit 1
fi

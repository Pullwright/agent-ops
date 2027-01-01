#!/usr/bin/env bash
#
# test/publish-dashboard-launcher-ticks.test.sh — regression tests for
# scripts/publish-dashboard-launcher.sh: the GitHub-fetch cadence gate, the
# NUL-hole log repair the launcher runs at the top of every window, and the
# loop's own tick-pacing (#799).
#
# Split out of test/publish-dashboard.test.sh (issue #3061): every case here
# drives the real launcher over a real wall-clock window — seconds of actual
# `sleep`, not a stubbed clock — because that is the only way to exercise a
# cadence or pacing gate that reads `EPOCHSECONDS`/`EPOCHREALTIME`. Combined
# with the rest of this file's own real-window cases
# (test/publish-dashboard-launcher-backoff.test.sh) that wall-clock cost is
# what pushed the original, single file past the per-file `timeout 600` both
# CI and scripts/run-tests.sh wrap every test file in — on both architectures,
# with no failing assertion to show for it. Splitting by wall-clock cost
# rather than by topic alone is what lands each half well inside that wall.
#
# No test framework is used (none exists elsewhere in this repo). Run
# directly:
#
#   ./test/publish-dashboard-launcher-ticks.test.sh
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

assert_lacks() {
  local desc="$1" needle="$2" haystack="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    printf 'ok   - %s\n' "$desc"
  else
    printf 'FAIL - %s\n     expected NOT to contain: %s\n' "$desc" "$needle"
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

# --- The heartbeat's GitHub cadence -----------------------------------------------
# The gate deciding which tick fetches from GitHub is the one thing on this page
# that leaves no evidence when it breaks: a skipped fetch is designed to render
# exactly like a fresh one (it carries the last fetch forward), so a gate that
# never fires shows up only as a PR list that is quietly half an hour old. Its
# predecessor, `EPOCHSECONDS % 300 < 5`, could not fire at all under a `*/5` cron
# entry, and nothing noticed for as long as it was deployed. Hence a test of the
# cadence itself, driven through a stub Publisher (LAUNCHER_PUBLISH_CMD) so that
# asserting on a GitHub tick costs no network call.
l="$(new_home nodeL)"
gh_stamp="$l/.local/state/poetic-agents/.dashboard-github.json"
tick_log="$tmp_dir/ticks"
stub="$tmp_dir/stub-publish.sh"
cat > "$stub" <<'STUB'
#!/usr/bin/env bash
# Stands in for the Publisher: records this tick's mode and, on a GitHub tick,
# writes the fetch stamp where publish-dashboard.sh writes it.
if [[ "${1:-}" == "--no-github" ]]; then
  printf 'local\n' >> "$TICK_LOG"
else
  printf 'github\n' >> "$TICK_LOG"
  printf '{}' > "$GH_STAMP"
fi
STUB
chmod +x "$stub"

run_window() {  # run_window <window-seconds> -> "<github-ticks> <total-ticks>"
  : > "$tick_log"
  env HOME="$l" LAUNCHER_WINDOW="$1" LAUNCHER_PUBLISH_CMD="$stub" \
      TICK_LOG="$tick_log" GH_STAMP="$gh_stamp" "$LAUNCHER" >/dev/null 2>&1
  printf '%s %s' "$(grep -c '^github$' "$tick_log")" "$(grep -c . "$tick_log")"
}

# Cold — no stamp at all. A 20-second window runs at least two ticks whatever
# second it starts on, which pins down both halves of the gate: it fires, and
# having fired it stops.
read -r gh_ticks all_ticks <<<"$(run_window 20)"
assert_eq "a cold window fetches from GitHub exactly once" "1" "$gh_ticks"
assert_eq "and keeps publishing locally after that fetch" "1" "$(( all_ticks >= 2 ))"
assert_contains "the GitHub tick is logged" "github: refreshing" \
  "$(cat "$l/.local/state/poetic-agents/dashboard.log")"

# Warm — the stamp the run above left behind is seconds old, so no tick in the
# window that follows may spend an API call.
read -r gh_ticks all_ticks <<<"$(run_window 15)"
assert_eq "a window following a fresh fetch makes no GitHub call" "0" "$gh_ticks"
assert_eq "and still publishes locally" "1" "$(( all_ticks >= 1 ))"

# Aged — once the stamp passes LAUNCHER_GITHUB_MAX_AGE the next tick fetches,
# wherever in the five-minute window that tick happens to fall. This is the
# property the modulo gate could not provide: it needed the window to contain a
# 300-second boundary, and a window opened by cron never does.
touch -d '10 minutes ago' "$gh_stamp"
read -r gh_ticks all_ticks <<<"$(run_window 15)"
assert_eq "a stale stamp is refetched on the next tick" "1" "$gh_ticks"

# A publish that dies before it can stamp the file must not put every following
# tick back into GitHub mode: the launcher stamps the attempt itself.
touch -d '10 minutes ago' "$gh_stamp"
crash_stub="$tmp_dir/crash-publish.sh"
cat > "$crash_stub" <<'STUB'
#!/usr/bin/env bash
# A Publisher that dies before it reaches its own stamp write.
if [[ "${1:-}" == "--no-github" ]]; then printf 'local\n' >> "$TICK_LOG"
else printf 'github\n' >> "$TICK_LOG"; fi
exit 1
STUB
chmod +x "$crash_stub"
: > "$tick_log"
env HOME="$l" LAUNCHER_WINDOW=20 LAUNCHER_PUBLISH_CMD="$crash_stub" \
    TICK_LOG="$tick_log" GH_STAMP="$gh_stamp" "$LAUNCHER" >/dev/null 2>&1
assert_eq "a publish that never stamps still only gets one GitHub tick a window" \
  "1" "$(grep -c '^github$' "$tick_log")"

# --- A log holed by an unclean stop --------------------------------------------
# A container killed mid-append leaves NULs where the last writes should be.
# One NUL makes the whole file binary to grep, which then stops
# printing matches for everything around it — so the damage is not the lost
# lines but every later read of the 8 MB that survived.
launcher_log="$l/.local/state/poetic-agents/dashboard.log"
{ printf 'before the hole\n'; printf '\0\0\0\0\0\0\0\0'; printf 'after the hole\n'; } > "$launcher_log"
env HOME="$l" LAUNCHER_WINDOW=15 LAUNCHER_PUBLISH_CMD="$stub" \
    TICK_LOG="$tick_log" GH_STAMP="$gh_stamp" "$LAUNCHER" >/dev/null 2>&1
repaired="$(cat "$launcher_log")"
assert_eq "the hole is gone" "0" "$(tr -cd '\0' < "$launcher_log" | wc -c)"
assert_contains "the lines around it survive (before)" "before the hole" "$repaired"
assert_contains "and after"                            "after the hole"  "$repaired"
assert_contains "the loss is recorded, not closed over" "dropped 8 NUL byte(s)" "$repaired"

# An intact log must be left exactly as it is — no rewrite, no marker.
printf 'nothing wrong here\n' > "$launcher_log"
env HOME="$l" LAUNCHER_WINDOW=15 LAUNCHER_PUBLISH_CMD="$stub" \
    TICK_LOG="$tick_log" GH_STAMP="$gh_stamp" "$LAUNCHER" >/dev/null 2>&1
assert_lacks "an intact log gets no repair marker" "repaired: dropped" "$(cat "$launcher_log")"
assert_contains "and keeps what it had" "nothing wrong here" "$(cat "$launcher_log")"

# --- The same repair, generalised to state_dir's three JSONL logs (#794) ------
# `dashboard.log` is plain text; these are `.jsonl`, so a repair record there
# must itself be a JSON line — the same NUL run appended as a plain sentence
# would be exactly what every `fromjson? // empty` reader silently drops,
# reproducing the failure this exists to close.
jsonl_dir="$l/.local/state/poetic-agents"
for name in log.jsonl review-log.jsonl revert-rate.jsonl; do
  target="$jsonl_dir/$name"
  { printf '{"ts":"2026-08-08T16:36:00Z","event":"before"}\n'; printf '\0\0\0\0\0'; \
    printf '{"ts":"2026-08-08T16:37:00Z","event":"after"}\n'; } > "$target"
done
env HOME="$l" LAUNCHER_WINDOW=15 LAUNCHER_PUBLISH_CMD="$stub" NODE_NAME=launcher-test-node \
    TICK_LOG="$tick_log" GH_STAMP="$gh_stamp" "$LAUNCHER" >/dev/null 2>&1
for name in log.jsonl review-log.jsonl revert-rate.jsonl; do
  target="$jsonl_dir/$name"
  assert_eq "$name: the hole is gone" "0" "$(tr -cd '\0' < "$target" | wc -c)"
  assert_eq "$name: every line, including the repair record, is valid JSON" \
    "3" "$(jq -s 'length' < "$target" 2>/dev/null)"
  record="$(tail -n1 "$target")"
  assert_eq "$name: the repair record is a JSON log-repaired event" "log-repaired" \
    "$(jq -r '.event' <<<"$record")"
  assert_eq "$name: the repair record counts the dropped bytes" "5" \
    "$(jq -r '.dropped_nul_bytes' <<<"$record")"
  assert_eq "$name: the repair record names this node" "launcher-test-node" \
    "$(jq -r '.node' <<<"$record")"
  assert_contains "$name: the lines around the hole survive" '"event":"before"' "$(cat "$target")"
  assert_contains "$name: and after" '"event":"after"' "$(cat "$target")"
done

# An intact JSONL log is left exactly as it is too.
: > "$tick_log"
for name in log.jsonl review-log.jsonl revert-rate.jsonl; do
  printf '{"ts":"2026-08-08T16:36:00Z","event":"fine"}\n' > "$jsonl_dir/$name"
done
env HOME="$l" LAUNCHER_WINDOW=15 LAUNCHER_PUBLISH_CMD="$stub" NODE_NAME=launcher-test-node \
    TICK_LOG="$tick_log" GH_STAMP="$gh_stamp" "$LAUNCHER" >/dev/null 2>&1
for name in log.jsonl review-log.jsonl revert-rate.jsonl; do
  assert_eq "$name: an intact JSONL log gets no repair record appended" "1" \
    "$(jq -s 'length' < "$jsonl_dir/$name")"
done

# --- log.jsonl waits while the implementation cycle holds its lock (#2037) ----
# A running cycle copies its own new events into its union snapshot by line
# number — `tail -n "+$(( log_lines_before + 1 ))"`, with `log_lines_before`
# from `wc -l` — so a repair that dropped K damaged lines under it and appended
# one record would move every later line up by K-1, and the snapshot would
# silently lose that many of the cycle's events. While `lock.json` names a live
# pid in this container, the launcher leaves `log.jsonl` for a later window;
# `review-log.jsonl`, which nothing reads by offset, is repaired as usual.
for name in log.jsonl review-log.jsonl; do
  printf '%s\n' '{"ts":"2026-09-16T20:30:00Z","event":"before"}' \
    '{"ts":"2026-09-16T20:31:00Z","event":"x","core":{"limit":5000,{"ts":"2026-09-16T20:32:00Z","event":"y"}' \
    '{"ts":"2026-09-16T20:33:00Z","event":"z","core":{"limit":5000,{"ts":"2026-09-16T20:34:00Z","event":"w","d":{' \
    > "$jsonl_dir/$name"
done
offset_log_before="$(cat "$jsonl_dir/log.jsonl")"
sleep 300 &
cycle_pid=$!
jq -nc --argjson pid "$cycle_pid" --arg host "$HOSTNAME" \
  '{pid: $pid, started_at: "2026-09-16T20:00:00Z", host: $host}' > "$jsonl_dir/lock.json"
env HOME="$l" LAUNCHER_WINDOW=1 LAUNCHER_PUBLISH_CMD="$stub" NODE_NAME=launcher-test-node \
    TICK_LOG="$tick_log" GH_STAMP="$gh_stamp" "$LAUNCHER" >/dev/null 2>&1
assert_eq "log.jsonl is not rewritten while the cycle holds its lock" \
  "$offset_log_before" "$(cat "$jsonl_dir/log.jsonl")"
assert_eq "  ... while review-log.jsonl, which nothing reads by offset, is repaired" "1" \
  "$(grep -c '"event":"log-repaired"' "$jsonl_dir/review-log.jsonl")"
kill "$cycle_pid" 2>/dev/null
wait "$cycle_pid" 2>/dev/null
env HOME="$l" LAUNCHER_WINDOW=1 LAUNCHER_PUBLISH_CMD="$stub" NODE_NAME=launcher-test-node \
    TICK_LOG="$tick_log" GH_STAMP="$gh_stamp" "$LAUNCHER" >/dev/null 2>&1
assert_eq "once the lock's pid has gone, log.jsonl is repaired too" "1" \
  "$(grep -c '"event":"log-repaired"' "$jsonl_dir/log.jsonl")"
rm -f "$jsonl_dir/lock.json"

# --- The loop paces itself off what a tick actually costs (#799) ----------------
# The loop used to sleep to the next 5-second boundary and no further, whatever
# the tick before it had cost, on the assumption a tick fits in five seconds.
# Nothing measured a tick, so nothing noticed when that stopped being true: a
# publish reached 20-22s on every node and the window ran rebuilds back to back,
# ~11 per window and roughly 78% of a core, with the page byte-identical each
# time on an idle node. The three assertions below are the three halves of the
# fix that can each break on their own — the backoff exists, it does *not* cost
# an idle node its cadence, and the window stops rather than starting a tick it
# cannot fit.
#
# A stub Publisher of known cost (LAUNCHER_PUBLISH_CMD) drives all three, and
# each asserts on the *gaps between ticks* rather than on a tick count, so a
# slow or loaded CI box shifts every timestamp together and changes nothing.
pace_home="$(new_home nodeP)"
pace_log="$tmp_dir/pace-ticks"
pace_stub="$tmp_dir/pace-publish.sh"
cat > "$pace_stub" <<'STUB'
#!/usr/bin/env bash
# Records when this tick started, then costs exactly what it is told to.
printf '%s\n' "${EPOCHREALTIME/,/.}" >> "$TICK_LOG"
sleep "${STUB_COST:-0}"
STUB
chmod +x "$pace_stub"

run_paced() {  # run_paced <window> <cost-seconds> <divisor>
  : > "$pace_log"
  # Each call is a window on its own: what the previous call's last tick still
  # owed past its window (#2429) is expired, as cron's five-minute gap would.
  expire_backoff "$pace_home"
  env HOME="$pace_home" LAUNCHER_WINDOW="$1" STUB_COST="$2" LAUNCHER_DUTY_DIVISOR="$3" \
      LAUNCHER_PUBLISH_CMD="$pace_stub" TICK_LOG="$pace_log" "$LAUNCHER" >/dev/null 2>&1
}
# The smallest gap between consecutive ticks, in whole seconds, or -1 for a run
# that produced fewer than two ticks (which every caller below asserts on
# separately, so "no gaps" can never masquerade as "a big gap").
min_gap() {
  awk 'NR > 1 { d = $1 - p; if (m == "" || d < m) m = d } { p = $1 }
       END { print (m == "" ? -1 : int(m)) }' "$pace_log"
}

# Cheap ticks must keep the cadence they had. This is the half of the fix that a
# plain "sleep longer" would break: the hand-applied mitigation this replaces
# (LAUNCHER_WINDOW=15 on all four production nodes) bought its CPU back by
# making the page five minutes stale even when a tick cost 0.4s.
#
# 40 seconds, not 20, for the same reason the next block below is 40 rather
# than 30: every iteration pays a mandatory alignment sleep of up to 5s (the
# loop's own `sleep $(( 5 - EPOCHSECONDS % 5 ))`, landing each tick on a
# 5-second boundary) *before* the reserve that guards the second tick is
# checked. Two of those in a row — one for tick one, one for tick two — can
# cost 10s of wall clock on their own, worst case, before either tick's
# measured cost or its backoff enters into it at all. Against a 20-second
# window that collapses straight into the 10s `tick_margin` reserve
# `lib`/`scripts/publish-dashboard-launcher.sh` holds back for a tick that
# might not fit, and the second tick is deferred rather than started — this
# raced and lost on CI's arm64 leg (agent-ops#1750) the same way the block
# below did on #1383. Widening the window leaves the pair's own worst case
# with room to spare while still measuring the same near-zero cost and
# near-zero backoff.
run_paced 40 0 9
assert_eq "a window of cheap ticks still runs several" "1" "$(( $(grep -c . "$pace_log") >= 2 ))"
assert_eq "and they stay on the 5-second cadence" "1" "$(( $(min_gap) <= 6 ))"

# An expensive tick earns a backoff proportional to what it cost: 1s at 1:9 owes
# at least 9 seconds of idle before the next tick may start.
#
# 40 seconds, not 30, because a 30-second window cannot always fit the second
# tick this asserts on — it raced, and lost on CI's arm64 leg during the review
# of agent-ops#1383. The arithmetic: the loop admits a tick only while
# `EPOCHSECONDS < endat - tick_margin` and re-checks `endat - reserve_s` (both
# `startat + 20` at this window size, `tick_margin` and the unmeasured
# `local_cost_s` floor being 10 apiece). Tick one starts on the first 5-second
# boundary, so anywhere in `startat + 1..5`; it costs ~1.05s and earns
# ~9.45s of backoff; and the boundary alignment at the top of iteration two
# adds another 1..5s. That puts tick two's start anywhere in
# `startat + 12.5..20.5` — and the top of that range is past the bound, for no
# reason to do with how loaded the box is. Widening the window moves the bound
# to `startat + 30` and leaves the same range 10 seconds of headroom, without
# touching the backoff being measured: `min_gap` below still reads the ~10.5s
# gap the 1:9 duty ratio produces, because the clamp that could shorten it
# (`max_next_tick_ms`) is looser here, not tighter.
run_paced 40 1 9
assert_eq "an expensive tick is followed by a real backoff" "1" "$(( $(grep -c . "$pace_log") >= 2 ))"
assert_eq "and the backoff is proportional to its cost" "1" "$(( $(min_gap) >= 9 ))"
assert_contains "the cost and the backoff are logged, not left to top" "pacing: tick cost" \
  "$(cat "$pace_home/.local/state/poetic-agents/dashboard.log")"

# The window's tail is reserved for a tick the size of the last one, not for the
# 5-second tick this loop was written around. With a 6s publish and 10s of
# margin, a 20-second window has room for exactly one: the bare loop would have
# started a second at t=14 and handed a 6-second overrun to the next cron firing.
run_paced 20 6 1
assert_eq "a tick the window cannot fit is not started" "1" "$(grep -c . "$pace_log")"

# The computed backoff itself is capped to what the window has left, never to
# whatever last_cost_ms * duty_divisor comes to unclamped (agent-ops#1305). A
# node livelocked by a memory cgroup's throttling measured a 4,511,835 ms
# tick, which this loop turned into a logged "next tick in 40606s" (11.3
# hours) — harmless there only because the window's own `endat` guard broke
# the loop first, and worth clamping regardless, since that guard is a
# coincidence of this incident's numbers, not a property the backoff itself
# ever had to respect before. A one-second tick at a deliberately inflated
# 1:50 duty divisor reproduces the same shape without waiting for the real
# defect or a five-minute window.
#
# dashboard.log accumulates across every run_paced call above (only pace_log,
# the tick-timestamp file, is truncated per call), so reading the assertion's
# own line needs both a deterministic read and a deterministic write
# (agent-ops#1323):
#
#   - read: grep only the lines this call appends — backoff_log_lines_before,
#     taken before the call, the same wc -l/tail -n "+…" convention
#     lib/candidate-gather.sh uses for a union log — so a "next tick in …s"
#     line left by the 40s/1:9 run above (the one assert_contains checks
#     two blocks up) can never be mistaken for this call's own.
#   - write: 30 seconds, not 20. The clamp ceiling here is
#     (window - tick_margin) measured from tick_end_ms, which includes the
#     loop's own 1-5s alignment sleep plus this tick's 1s cost — so at a
#     20-second window the clamped backoff swings in roughly 4-8s on the
#     alignment sleep alone, landing under the launcher's 5000ms log
#     threshold whenever that sleep lands at 4-5s, and this call logs no
#     "next tick in …s" line at all on that fraction of runs. A 30-second
#     window raises the clamp ceiling by 10s, clearing the threshold for the
#     full 1-5s alignment range every time, while the 1:50 duty divisor still
#     guarantees the same single-tick shape the first assertion below checks
#     for — the clamp, never the raw figure, is what admits only one tick,
#     and widening the window only loosens the clamp's ceiling, not the
#     reason it fires.
backoff_log_lines_before="$(wc -l < "$pace_home/.local/state/poetic-agents/dashboard.log" 2>/dev/null || echo 0)"
run_paced 30 1 50
assert_eq "a hugely inflated backoff still starts only the one tick the window can fit" \
  "1" "$(grep -c . "$pace_log")"
new_backoff_lines="$(tail -n "+$(( backoff_log_lines_before + 1 ))" \
  "$pace_home/.local/state/poetic-agents/dashboard.log" 2>/dev/null)"
assert_eq "…and this run actually logged its own pacing line" "1" \
  "$(( $(grep -coE 'next tick in [0-9]+s' <<<"$new_backoff_lines") > 0 ))"
logged_backoff_s="$(grep -oE 'next tick in [0-9]+s' <<<"$new_backoff_lines" | tail -n1 | grep -oE '[0-9]+')"
assert_eq "…and the logged backoff never claims more seconds than the window itself has" \
  "1" "$(( logged_backoff_s <= 30 ))"

# ---------------------------------------------------------------------------------
if (( failures > 0 )); then
  printf '\n%d assertion(s) failed\n' "$failures"
  exit 1
fi

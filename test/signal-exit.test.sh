#!/usr/bin/env bash
#
# test/signal-exit.test.sh — a signal leaves a record, a released claim, and no
# orphaned model (implementation spec requirement 9c / acceptance check 4a;
# review spec R7a).
#
# What this guards: the kills that reach a cycle script are real and routine —
# a peer taking over a stale lock TERMs the whole process group, an operator
# stops a container, a `--once` run is interrupted at the terminal. Before the
# handler under test existed, any of them ended bash between one statement and
# the next: no `attempt-failed`, no claim release, no `cycle-end` — and the
# stage's own process group, which `set -m` detaches precisely so the timeout
# can kill it whole, kept a model running for a cycle that was already dead.
# Every stale-lock takeover in the July logs left exactly that nothing behind.
#
# The machinery is lifted out of each script rather than restated here, so this
# cannot pass against a copy the script has since moved on from; the extraction
# asserts it found something for the same reason. The signalled process is a
# real second process assembled from the lifted parts plus recording stubs —
# signal semantics are the one thing a same-process eval cannot exercise.
# `claude` is a stub that records its pid and sleeps; no network, no model, no
# cost.
#
# Run directly: ./test/signal-exit.test.sh — exit 0 iff all passed.
#
# shellcheck disable=SC2016
# This file's whole business is assembling scripts whose `$`-expressions must
# reach the assembled file unexpanded; every single-quoted block below is
# deliberate.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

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
    printf 'FAIL - %s\n     expected to contain: %s\n     actual:   %s\n' \
      "$desc" "$needle" "$haystack"
    failures=$(( failures + 1 ))
  fi
}

assert_not_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    printf 'ok   - %s\n' "$desc"
  else
    printf 'FAIL - %s\n     expected NOT to contain: %s\n     actual:   %s\n' \
      "$desc" "$needle" "$haystack"
    failures=$(( failures + 1 ))
  fi
}

# --- The stub -------------------------------------------------------------------
# Stands in for the Claude CLI: records the pid a later liveness probe will ask
# about, then sleeps far past every timeout in play.
mkdir -p "$tmp_dir/bin"
cat >"$tmp_dir/bin/claude" <<'STUB'
#!/usr/bin/env bash
echo "$BASHPID" > "$STUB_CAPTURE/claude.pid"
sleep 60
STUB
chmod +x "$tmp_dir/bin/claude"
export PATH="$tmp_dir/bin:$PATH"

# --- Extraction -----------------------------------------------------------------
# The signal block runs from the module-level `stage_pid=""` initialiser to the
# last trap line; the stage runner comes from the library both scripts source.
extract_signal_block() {
  awk '
    /^stage_pid=""$/     { on = 1 }
    on                   { print }
    on && /^trap .on_signal HUP/ { exit }
  ' "$1"
}

# The stage runner is a library both cycle scripts source (requirement 4d), so
# it is taken whole rather than carved out of a script: `run_model_stage`
# calls its neighbours in that file, and a lift of the function alone would
# assemble a script that could not run it. lib/stage-boundary.sh goes ahead of
# it, since the library it sources would not be found beside the assembled
# script. Since issue #2133, lib/stage-run.sh itself also sources
# lib/substrate-claude-code.sh (the Claude adapter — the launch argv and
# prompt delivery this test's own sanity check below looks for moved there),
# so it is lifted too — and so, since issue #2134, is
# lib/substrate-grok-build.sh, the second adapter lib/stage-run.sh sources the
# same way, and, since issue #2244, is lib/lane.sh (lane_effective_open,
# `stage_lane_draw`'s own open/closed rule), and, since issue #3034, is
# lib/credit-refusal.sh (`credit_refusal_should_skip`, the model-scoped
# usage-credit stand-down `run_model_stage` consults before every launch);
# `assemble_and_signal`
# additionally drops a real copy of each of the four beside the assembled
# script, because the embedded
# `. "$(dirname "${BASH_SOURCE[0]}")/<name>.sh"` lines resolve
# against the assembled script's own path at runtime, not against this
# repository's lib/.
stage_runner_lib() {
  cat "$SCRIPT_DIR/lib/stage-boundary.sh" "$SCRIPT_DIR/lib/stage-run.sh" \
    "$SCRIPT_DIR/lib/substrate-claude-code.sh" "$SCRIPT_DIR/lib/substrate-grok-build.sh" \
    "$SCRIPT_DIR/lib/lane.sh" "$SCRIPT_DIR/lib/credit-refusal.sh"
}

# assemble_and_signal NAME CAPTURE_DIR PRELUDE MAINLINE SIGNAL_BLOCK STAGE_FN
# Build a runnable script from the lifted parts plus recording stubs, start it,
# TERM it once the readiness marker appears, and reap it. Prints the exit
# status; the recorded calls are in CAPTURE_DIR/calls.log.
assemble_and_signal() {
  local name="$1" capture="$2" prelude="$3" mainline="$4" signal_block="$5" stage_fn="$6"
  local mini="$capture/mini.sh" pid waited

  {
    printf '#!/usr/bin/env bash\nset -euo pipefail\n'
    printf 'CAPTURE=%q\n' "$capture"
    printf 'export STUB_CAPTURE=%q\n' "$capture"
    # The EXIT trap stands in for cleanup: what matters is that the handler
    # exits *through* it, carrying 128+n.
    printf 'record() { printf '\''%%s\n'\'' "$*" >> "$CAPTURE/calls.log"; }\n'
    printf 'trap '\''record "cycle-end $?"'\'' EXIT\n'
    printf '%s\n' "$prelude"
    printf '%s\n' "$signal_block"
    printf '%s\n' "$stage_fn"
    printf '%s\n' "$mainline"
  } > "$mini"
  chmod +x "$mini"
  cp "$SCRIPT_DIR/lib/substrate-claude-code.sh" "$capture/substrate-claude-code.sh"
  cp "$SCRIPT_DIR/lib/substrate-grok-build.sh" "$capture/substrate-grok-build.sh"
  cp "$SCRIPT_DIR/lib/lane.sh" "$capture/lane.sh"
  cp "$SCRIPT_DIR/lib/credit-refusal.sh" "$capture/credit-refusal.sh"

  "$mini" &
  pid=$!

  waited=0
  while [[ ! -f "$capture/ready" ]] && (( waited < 100 )); do
    sleep 0.1
    waited=$(( waited + 1 ))
  done
  if [[ ! -f "$capture/ready" ]]; then
    printf 'FAIL - %s: the assembled script never became ready\n' "$name" >&2
    kill -KILL "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    echo "unready"
    return
  fi

  kill -TERM "$pid" 2>/dev/null
  wait "$pid"
  echo "$?"
}

# The stubs every assembled script shares. read_pr_url_breadcrumb honours
# FAKE_PR_URL so one prelude serves both the no-pr and have-pr cases.
common_prelude='
log_attempt_failed() { record "attempt-failed stage=$1 detail=$2 extra=$3"; }
log_event() { record "event $1 $2"; }
release_claim() { record "release-claim $1"; }
release_review_claim() { record "release-review-claim $1 $2 $3 $4"; }
read_pr_url_breadcrumb() { printf "%s\n" "${FAKE_PR_URL:-}"; }
clone_dir="${FAKE_CLONE_DIR:-}"
selected_repo=""
selected_item=""
claim_active=1
'

# --- agent-cycle.sh: a TERM mid-stage -------------------------------------------
signal_block="$(extract_signal_block "$SCRIPT_DIR/agent-cycle.sh")"
stage_fn="$(stage_runner_lib)"

if [[ "$signal_block" != *"on_signal"* || "$stage_fn" != *"--dangerously-skip-permissions"* ]]; then
  printf 'FAIL - the signal machinery could not be found in agent-cycle.sh (renamed or moved?)\n'
  exit 1
fi
assert_contains "the lifted block arms all three traps" "on_signal INT" "$signal_block"
assert_contains "and the lifted stage runner advertises its pid" 'stage_pid="$pid"' "$stage_fn"

mid_stage_mainline='
touch "$CAPTURE/ready.pre"
( while [[ ! -f "$CAPTURE/claude.pid" ]]; do sleep 0.1; done; touch "$CAPTURE/ready" ) &
run_model_stage implementer 60 test-model "a prompt" "$CAPTURE/out" "$CAPTURE" || true
record "stage-returned"
'

capture="$tmp_dir/agent-mid-stage"
mkdir -p "$capture"
rc="$(FAKE_PR_URL="" FAKE_CLONE_DIR="" assemble_and_signal "agent-cycle mid-stage" \
  "$capture" "$common_prelude" "$mid_stage_mainline" "$signal_block" "$stage_fn")"
calls="$(cat "$capture/calls.log" 2>/dev/null)"

assert_eq "agent-cycle: a TERM mid-stage exits 143 through the EXIT trap" "143" "$rc"
assert_contains "agent-cycle: and the death is recorded against the stage in flight" \
  "attempt-failed stage=implementer detail=implementer terminated by SIGTERM" "$calls"
assert_contains "agent-cycle: the claim is released no-pr when no PR is known" \
  "release-claim no-pr" "$calls"
assert_contains "agent-cycle: cycle-end still carries the truthful code" \
  "cycle-end 143" "$calls"
assert_not_contains "agent-cycle: the stage never returned on its own" \
  "stage-returned" "$calls"

stub_pid="$(cat "$capture/claude.pid" 2>/dev/null)"
stage_dead=alive
if [[ -n "$stub_pid" ]]; then
  # The handler KILLs the stage's group; give the kernel a moment to reap.
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    kill -0 "$stub_pid" 2>/dev/null || { stage_dead=dead; break; }
    sleep 0.2
  done
fi
assert_eq "agent-cycle: the stub model's own process group is dead, not orphaned" \
  "dead" "$stage_dead"

# --- agent-cycle.sh: the breadcrumb names a PR ----------------------------------
capture="$tmp_dir/agent-breadcrumb"
mkdir -p "$capture"
rc="$(FAKE_PR_URL="https://github.com/example/repo/pull/1" FAKE_CLONE_DIR="$capture" \
  assemble_and_signal "agent-cycle breadcrumb" \
  "$capture" "$common_prelude" "$mid_stage_mainline" "$signal_block" "$stage_fn")"
calls="$(cat "$capture/calls.log" 2>/dev/null)"

assert_eq "agent-cycle: a TERM with a breadcrumb still exits 143" "143" "$rc"
assert_contains "agent-cycle: the recorded event carries the PR the breadcrumb names" \
  "pull/1" "$calls"
assert_contains "agent-cycle: and the claim is released have-pr" \
  "release-claim have-pr" "$calls"

# --- agent-cycle.sh: no stage in flight -----------------------------------------
idle_mainline='
touch "$CAPTURE/ready"
sleep 20 &
wait $! || true
record "slept-through"
'

capture="$tmp_dir/agent-idle"
mkdir -p "$capture"
rc="$(FAKE_PR_URL="" FAKE_CLONE_DIR="" assemble_and_signal "agent-cycle idle" \
  "$capture" "$common_prelude" "$idle_mainline" "$signal_block" "$stage_fn")"
calls="$(cat "$capture/calls.log" 2>/dev/null)"

assert_eq "agent-cycle: a TERM between stages exits 143" "143" "$rc"
assert_contains "agent-cycle: and blames the cycle, not a stage that had already ended" \
  "attempt-failed stage=cycle detail=cycle terminated by SIGTERM" "$calls"

# --- review-cycle.sh: a TERM mid-review -----------------------------------------
review_signal_block="$(extract_signal_block "$SCRIPT_DIR/review-cycle.sh")"
# The same library, deliberately: the two pipelines run one stage runner, and
# a review-side copy of this fixture would be testing something the review
# pipeline no longer has.
review_stage_fn="$stage_fn"

if [[ "$review_signal_block" != *"on_signal"* ]]; then
  printf 'FAIL - the signal machinery could not be found in review-cycle.sh (renamed or moved?)\n'
  exit 1
fi

review_mainline='
signal_claim_slug="Poetic-Poems/example"
signal_claim_branch="review/2026-01-01"
signal_claim_safe="Poetic-Poems_example"
touch "$CAPTURE/ready.pre"
( while [[ ! -f "$CAPTURE/claude.pid" ]]; do sleep 0.1; done; touch "$CAPTURE/ready" ) &
run_model_stage reviewer 60 test-model "a prompt" "$CAPTURE/out" "$CAPTURE" || true
record "stage-returned"
'

capture="$tmp_dir/review-mid-stage"
mkdir -p "$capture"
rc="$(FAKE_PR_URL="" FAKE_CLONE_DIR="" assemble_and_signal "review-cycle mid-stage" \
  "$capture" "$common_prelude" "$review_mainline" "$review_signal_block" "$review_stage_fn")"
calls="$(cat "$capture/calls.log" 2>/dev/null)"

assert_eq "review-cycle: a TERM mid-review exits 143 through the EXIT trap" "143" "$rc"
assert_contains "review-cycle: the record names the repo and the stage in flight" \
  "terminated by SIGTERM" "$calls"
assert_contains "review-cycle: and the review claim is released no-pr" \
  "release-review-claim Poetic-Poems/example review/2026-01-01 Poetic-Poems_example no-pr" \
  "$calls"

# --- agent-cycle.sh: the requirement-1 takeover grace ---------------------------
# A live stale holder is TERMed and the taker proceeds as soon as the holder
# exits — polled, not slept — then takes the lock over.
acquire_fn="$(awk '
  /^acquire_lock\(\) \{$/ { on = 1 }
  on                      { print }
  on && /^\}$/            { exit }
' "$SCRIPT_DIR/agent-cycle.sh")"

if [[ "$acquire_fn" != *"grace_waited"* ]]; then
  printf 'FAIL - the takeover grace could not be found in acquire_lock (renamed or moved?)\n'
  failures=$(( failures + 1 ))
else
  capture="$tmp_dir/takeover"
  mkdir -p "$capture"

  # The stale holder: its own process group (setsid), a TERM handler that
  # records and exits — the shape of a cycle whose requirement-9c handler
  # works. Its lock is 5 hours old against a 4-hour staleness bound.
  setsid bash -c '
    trap "printf \"holder-got-term\n\" >> \"$1/calls.log\"; exit 0" TERM
    sleep 300 &
    wait $!
  ' holder "$capture" &
  holder_pid=$!
  sleep 0.3

  jq -n --argjson pid "$holder_pid" \
    --arg started_at "$(date -u -d '5 hours ago' +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg host "${HOSTNAME:-}" \
    '{pid: $pid, started_at: $started_at, host: $host}' > "$capture/lock.json"

  started_epoch="$(date +%s)"
  (
    set -euo pipefail
    # The next three variables and the stub are consumed by the eval'd
    # acquire_lock, which shellcheck cannot see into.
    # shellcheck disable=SC2034
    lock_file="$capture/lock.json"
    # Since requirement 4f this is a derived figure in seconds, computed from
    # the backstops in force before the lock is taken, rather than a config
    # key in hours. Four hours, as it was.
    # shellcheck disable=SC2034
    lock_stale_after_sec=14400
    lock_acquired=0
    # shellcheck disable=SC2317,SC2329
    log_event() { printf 'event %s %s\n' "$1" "$2" >> "$capture/calls.log"; }
    eval "$acquire_fn"
    # This block's subject is a holder that is live and *not* a zombie: a
    # stale age is what must drive the takeover here, so the zombie branch
    # `acquire_lock` consults ahead of it has to answer "no" deliberately.
    # Without this stub that call is an undefined command, and its 127 only
    # happens to read as "not a zombie" — the assertions below would pass
    # over a `pid_is_zombie: command not found` on stderr, and would keep
    # passing if the real function's verdict stopped being consulted at all.
    # shellcheck disable=SC2317,SC2329
    pid_is_zombie() { return 1; }
    acquire_lock
    printf 'lock-acquired %s\n' "$lock_acquired" >> "$capture/calls.log"
  )
  takeover_rc=$?
  elapsed=$(( $(date +%s) - started_epoch ))

  calls="$(cat "$capture/calls.log" 2>/dev/null)"
  assert_eq "takeover: acquire_lock over a live stale holder succeeds" "0" "$takeover_rc"
  assert_contains "takeover: the holder was TERMed, not KILLed outright" \
    "holder-got-term" "$calls"
  assert_contains "takeover: and the takeover was logged as a warning" \
    "stale lock from pid $holder_pid" "$calls"
  assert_contains "takeover: the lock was taken" "lock-acquired 1" "$calls"
  grace_verdict="within"
  (( elapsed >= 15 )) && grace_verdict="slept out the grace"
  assert_eq "takeover: a holder that exits promptly is not waited out (${elapsed}s)" \
    "within" "$grace_verdict"

  kill -KILL "$holder_pid" 2>/dev/null
  wait "$holder_pid" 2>/dev/null
fi

# --- agent-cycle.sh: a zombie lock holder is detected -------------------------
# `kill -0` succeeds for a zombie exactly as it does for a live process, so
# `pid_is_zombie` is what agent-ops#3081's fix relies on to tell them apart.
# Checked here against a real, if briefly manufactured, zombie: bash itself
# normally reaps a background child before any script could observe it as
# one, so the manufacturing trick below execs the parent into `sleep` right
# after forking, leaving nothing of it left to call wait().
zombie_fn="$(awk '
  /^pid_is_zombie\(\) \{$/ { on = 1 }
  on                       { print }
  on && /^\}$/             { exit }
' "$SCRIPT_DIR/agent-cycle.sh")"

if [[ "$zombie_fn" != *"/proc/"*"/stat"* ]]; then
  printf 'FAIL - pid_is_zombie could not be found in agent-cycle.sh (renamed or moved?)\n'
  failures=$(( failures + 1 ))
elif [[ "$acquire_fn" != *"pid_is_zombie"* ]]; then
  printf 'FAIL - acquire_lock no longer calls pid_is_zombie (renamed or moved?)\n'
  failures=$(( failures + 1 ))
else
  capture="$tmp_dir/zombie-detect"
  mkdir -p "$capture"
  bash -c '
    sleep 0.2 &
    echo "$!" > "'"$capture"'/child.pid"
    exec sleep 30
  ' &
  zombie_parent=$!

  for _ in $(seq 1 50); do
    [[ -s "$capture/child.pid" ]] && break
    sleep 0.1
  done
  zombie_pid="$(cat "$capture/child.pid" 2>/dev/null || true)"

  zombie_state=""
  if [[ "$zombie_pid" =~ ^[0-9]+$ ]]; then
    for _ in $(seq 1 50); do
      zombie_state="$(awk -F'[()]' '{print $3}' "/proc/$zombie_pid/stat" 2>/dev/null \
        | awk '{print $1}')"
      [[ "$zombie_state" == "Z" ]] && break
      sleep 0.1
    done
  fi

  if [[ "$zombie_state" != "Z" ]]; then
    printf 'FAIL - could not manufacture a zombie process to test pid_is_zombie against\n'
    failures=$(( failures + 1 ))
  else
    (
      eval "$zombie_fn"
      pid_is_zombie "$$"; rc_self=$?
      pid_is_zombie "$zombie_pid"; rc_zombie=$?
      printf 'self: %s\n' "$rc_self"
      printf 'zombie: %s\n' "$rc_zombie"
    ) > "$capture/results.log" 2>&1
    results="$(cat "$capture/results.log" 2>/dev/null)"
    assert_contains "pid_is_zombie: a live, ordinary process is not a zombie" \
      "self: 1" "$results"
    assert_contains "pid_is_zombie: a process left unreaped by its parent is one" \
      "zombie: 0" "$results"
  fi

  kill -KILL "$zombie_parent" 2>/dev/null
  wait "$zombie_parent" 2>/dev/null
fi

# --- agent-cycle.sh: acquire_lock takes a zombie holder over on sight ---------
# Stubbed rather than built from a real zombie — unlike the detector check
# above, what this exercises is `acquire_lock`'s own branch, not
# `pid_is_zombie`'s parsing, matching the Refiner's own suggested approach
# (agent-ops#3081 acceptance criterion 2).
capture="$tmp_dir/zombie-takeover"
mkdir -p "$capture"

# A holder that is very much alive and nowhere near stale — the point is
# that only the (stubbed) zombie signal should trigger the takeover here,
# never the age.
setsid bash -c '
  trap "printf \"holder-got-term\n\" >> \"$1/calls.log\"; exit 0" TERM
  sleep 300 &
  wait $!
' holder "$capture" &
holder_pid=$!
sleep 0.3
# Read while the holder is still there, for the cleanup below: this block's
# whole subject is a takeover that does *not* end the holder's process group,
# so unlike the stale-takeover block above, nothing in the code under test
# will reap the holder's own `sleep` — this test has to, and it cannot ask for
# the pgid once the holder itself is gone.
holder_pgid="$(ps -o pgid= -p "$holder_pid" 2>/dev/null | tr -d ' ')"

jq -n --argjson pid "$holder_pid" \
  --arg started_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --arg host "${HOSTNAME:-}" \
  '{pid: $pid, started_at: $started_at, host: $host}' > "$capture/lock.json"

started_epoch="$(date +%s)"
(
  set -euo pipefail
  # shellcheck disable=SC2034
  lock_file="$capture/lock.json"
  # shellcheck disable=SC2034
  lock_stale_after_sec=14400
  lock_acquired=0
  # shellcheck disable=SC2317,SC2329
  log_event() { printf 'event %s %s\n' "$1" "$2" >> "$capture/calls.log"; }
  eval "$acquire_fn"
  # Stub: simulate the holder being a zombie regardless of its real state,
  # so this exercises acquire_lock's branch without depending on a real
  # zombie's timing.
  # shellcheck disable=SC2317,SC2329
  pid_is_zombie() { return 0; }
  acquire_lock
  printf 'lock-acquired %s\n' "$lock_acquired" >> "$capture/calls.log"
)
zombie_takeover_rc=$?
elapsed=$(( $(date +%s) - started_epoch ))

calls="$(cat "$capture/calls.log" 2>/dev/null)"
assert_eq "zombie takeover: acquire_lock over a (stubbed) zombie holder succeeds" \
  "0" "$zombie_takeover_rc"
assert_eq "zombie takeover: the holder is never signalled (a zombie cannot act on TERM)" \
  "" "$(grep -o 'holder-got-term' <<<"$calls" || true)"
assert_contains "zombie takeover: logged as a zombie takeover, not a stale-age one" \
  "zombie lock holder pid $holder_pid" "$calls"
assert_eq "zombie takeover: never logged as cycle-skipped" \
  "" "$(grep -o 'cycle-skipped' <<<"$calls" || true)"
assert_contains "zombie takeover: the lock was taken" "lock-acquired 1" "$calls"
grace_verdict="within"
(( elapsed >= 15 )) && grace_verdict="waited out the age-based grace"
assert_eq "zombie takeover: not waited out even though the holder is far from stale (${elapsed}s)" \
  "within" "$grace_verdict"

# The whole group, not just the holder: KILL cannot be trapped, so killing the
# holder alone leaves the `sleep 300` it backgrounded running, orphaned and
# still holding the stdout it inherited from this script. That keeps this
# file's own output pipe open for the remaining five minutes after the last
# assertion — a test run that has finished but cannot be read as finished.
kill -KILL "$holder_pid" 2>/dev/null
if [[ -n "$holder_pgid" ]]; then
  kill -KILL -- "-$holder_pgid" 2>/dev/null || true
fi
wait "$holder_pid" 2>/dev/null

# --- agent-cycle.sh: the fast path never counts a zombie as fresh ------------
# This is the path that actually produced agent-ops#3081's 46 skipped
# cycles: `skip_cycle_if_lock_fresh` runs, and can exit the whole cycle,
# before the derivation `acquire_lock`'s own zombie check depends on ever
# runs. If this fast path kept calling a zombie holder "fresh", the fix
# above would never be reached until the full, multi-hour staleness window
# elapsed — the 46-skips-and-climbing shape the issue reports.
skip_fresh_fn="$(awk '
  /^skip_cycle_if_lock_fresh\(\) \{$/ { on = 1 }
  on                                  { print }
  on && /^\}$/                        { exit }
' "$SCRIPT_DIR/agent-cycle.sh")"

if [[ "$skip_fresh_fn" != *"pid_is_zombie"* ]]; then
  printf 'FAIL - skip_cycle_if_lock_fresh no longer calls pid_is_zombie (renamed or moved?)\n'
  failures=$(( failures + 1 ))
else
  capture="$tmp_dir/zombie-skip-fresh"
  mkdir -p "$capture/cycle"
  jq -n --argjson pid "$$" \
    --arg started_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg host "${HOSTNAME:-}" \
    '{pid: $pid, started_at: $started_at, host: $host}' > "$capture/lock.json"

  (
    set -uo pipefail
    # shellcheck disable=SC2034
    lock_file="$capture/lock.json"
    # shellcheck disable=SC2034
    state_dir="$capture"
    # shellcheck disable=SC2034
    lock_stale_after_sec=14400
    # shellcheck disable=SC2034
    cycle_dir="$capture/cycle"
    # shellcheck disable=SC2317,SC2329
    log_event() { printf 'event %s %s\n' "$1" "$2" >> "$capture/calls.log"; }
    # shellcheck disable=SC2317,SC2329
    suppress_node_state_transitions() { :; }
    eval "$skip_fresh_fn"
    # shellcheck disable=SC2317,SC2329
    pid_is_zombie() { return 0; }
    skip_cycle_if_lock_fresh
    printf 'fell-through\n' >> "$capture/calls.log"
  )

  calls="$(cat "$capture/calls.log" 2>/dev/null)"
  assert_contains "skip_cycle_if_lock_fresh: falls through rather than treating a zombie as fresh" \
    "fell-through" "$calls"
  assert_eq "skip_cycle_if_lock_fresh: never logs cycle-skipped for a (stubbed) zombie holder" \
    "" "$(grep -o 'cycle-skipped' <<<"$calls" || true)"
fi

printf '\n'
if (( failures )); then
  printf '%d assertion(s) failed\n' "$failures"
  exit 1
fi
printf 'all assertions passed\n'

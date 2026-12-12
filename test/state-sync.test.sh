#!/usr/bin/env bash
#
# test/state-sync.test.sh — regression test for scripts/state-sync.sh under
# the multi-active fleet model (per-node branches, no lease).
#
# Eight things here are worth a test rather than a careful reading:
#
#   what replicates   the exclude list is the difference between a fleet that
#                     shares its memory and one that shares its locks.
#   where it goes     each node writes its own `nodes/<NODE_NAME>` branch and
#                     never anyone else's — the property that made a lease
#                     unnecessary for state.
#   what is kept      the push bounds the node's own cycles/ and reviews/ to
#                     state_local_cycles_retained — the local record must stay
#                     longer than the mirror's, and the newest must survive.
#   what comes back   a fetch materialises every peer, whole, and prunes a
#                     peer whose branch is gone — half a peer or a ghost peer
#                     both poison the union readers.
#   what is trusted   a mirror whose object store has quietly corrupted, or
#                     whose own gc has failed and given up (a `gc.log`), is
#                     discarded and rebuilt rather than kept and published
#                     from — the property that makes an unclean shutdown a
#                     one-tick blip instead of a four-day silent outage
#                     (#604) — and the store is configured so that the
#                     snapshots every amend orphans are pruned at once
#                     instead of piling up for a month behind a reflog
#                     until a gc the scheduler's memory ceiling kills.
#   what unblocks it  an `index.lock` a dead git left in the mirror is cleared
#                     once it is older than a push interval and no git is
#                     alive in there, a live one never is, and a push that
#                     fails names its step and git's line in log.jsonl
#                     rather than exiting in silence (#1377).
#   what never leaves  everything replicated is redacted first (lib/redact.sh,
#   raw                agent-ops#966) — a token or a home path that reaches a
#                     published file must not survive the commit this push
#                     makes to a repository that is never rotated.
#   what unwedges it   a redaction that fails on one file warns and moves on
#                     rather than abandoning the loop mid-stream (the shape
#                     that deadlocked a whole push against `find`'s own
#                     process substitution for almost seven hours, holding
#                     the mirror lock throughout), a step that still runs
#                     long past a push interval is killed and the lock
#                     released regardless of cause, and the losing side of a
#                     lock contention says how long the current hold has run
#                     rather than reporting every wait as equally ordinary
#                     (agent-ops#1679).
#
# No network and no GitHub: the remote is a local bare repository
# (STATE_SYNC_REMOTE). No test framework is used (none exists elsewhere in
# this repo). Run directly:
#
#   ./test/state-sync.test.sh
#
# Exit status is 0 iff every assertion passed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SYNC="$SCRIPT_DIR/scripts/state-sync.sh"

# shellcheck source=lib/fleet.sh
. "$SCRIPT_DIR/lib/fleet.sh"
# shellcheck source=lib/config-schema.sh
. "$SCRIPT_DIR/lib/config-schema.sh"
# shellcheck source=lib/mirror-integrity.sh
. "$SCRIPT_DIR/lib/mirror-integrity.sh"
# shellcheck source=lib/mirror-lock.sh
. "$SCRIPT_DIR/lib/mirror-lock.sh"

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

# This suite runs inside the node image, where the real `/.dockerenv`
# exists — and scripts/state-sync.sh refuses a push under that sentinel
# unless AGENT_OPS_SCHEDULER_RUN is set (agent-ops#2421, agent-ops#2449).
# Every case below is about push behaviour rather than about that refusal,
# so the sentinel points at a path that does not exist, and the refusal's
# own cases below override it per invocation. Same seam, and the same
# reason for reaching for it, as test/claim.test.sh,
# test/compose-drift.test.sh and test/cgroup-parent-setup.test.sh: a test
# that needs to answer "am I in a container?" for itself must not be
# answered by the container it is running in.
export STATE_SYNC_CONTAINER_SENTINEL="$tmp_dir/absent-container-sentinel"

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

# --- The stand-in remote ------------------------------------------------------
remote="$tmp_dir/remote.git"
git init --quiet --bare --initial-branch=main "$remote"

# --- A node ------------------------------------------------------------------
# Each node is a HOME: config.json's state_dir and workspace_root are
# ~-relative, so a throwaway home is a throwaway node.
# cycles_retained (requirement 1d) is no longer a literal in config.json — it
# derives from schedule.cycle_interval_minutes — so the effective value this
# test asserts against has to be resolved the same way scripts/state-sync.sh
# itself resolves it, not read off the raw file.
cycles_retained="$(config_defaults "$SCRIPT_DIR/config.json" "$SCRIPT_DIR/config.schema.json" | jq -r '.cycles_retained')"

new_node() {  # new_node <name> -> prints its HOME
  local home="$tmp_dir/$1"
  mkdir -p "$home/.local/state/poetic-agents/cycles" \
           "$home/.local/state/poetic-agents/reviews" \
           "$home/.cache/poetic-agents/workspaces"
  printf '%s' "$home"
}

sync_as() {  # sync_as <home> <role> <mode> [env assignments…]
  local home="$1" role="$2" mode="$3"; shift 3
  # A `push` now also prunes derived files under disk pressure
  # (agent-ops#1678), reading state_dir's real free space and
  # min_free_workspace_bytes' real 2 GiB default unless overridden — every
  # push below except the disk-pressure cases themselves needs to behave
  # exactly as it did before that prune existed, regardless of how much
  # space this container actually has free, so the floor defaults off here;
  # a later `STATE_SYNC_MIN_FREE_WORKSPACE_BYTES=…` in "$@" still wins, `env`
  # sets same-named operands in the order given.
  env HOME="$home" AGENT_OPS_ROLE="$role" NODE_NAME="$(basename "$home")" \
    STATE_SYNC_REMOTE="$remote" STATE_SYNC_MIN_FREE_WORKSPACE_BYTES=0 "$@" \
    "$SYNC" "$mode" 2>&1
}

# ==============================================================================
# push — each node its own branch
# ==============================================================================
active_home="$(new_node active-node)"
state="$active_home/.local/state/poetic-agents"

printf '{"ts":"2026-07-20T00:00:00Z","event":"cycle-start"}\n' > "$state/log.jsonl"
printf '{"ts":"2026-07-20T00:00:00Z","event":"review-start"}\n' > "$state/review-log.jsonl"
printf '{"ts":"2026-08-21T02:00:00Z","node":"active-node","event":"revert-rate","repo":"o/r"}\n' > "$state/revert-rate.jsonl"
printf '{"reason":"testing"}\n' > "$state/disabled.json"
# A token and a home path planted here and in the transcript below, for the
# redaction check (agent-ops#966): state-sync.sh commits both, unrotated, to
# the private state-mirror repository, so a token that reaches either from a
# verbose git/curl error or a stray `set -x` must not survive the push.
printf 'cron says hello, token ghp_1234567890abcdefXYZ1234 in /home/fixturenode/secret\n' \
  > "$state/cron.log"
mkdir -p "$state/cycles/20260720T010000Z-1" "$state/reviews/20260720T020000Z-1"
printf '{"result":"token ghp_1234567890abcdefXYZ1234 in /home/fixturenode/secret"}\n' \
  > "$state/cycles/20260720T010000Z-1/coordinator.out"
# The stage event stream beside it (requirement 4d). It is the one thing in a
# cycle directory that must not replicate: `.out` is one JSON object, a stream
# is every message and every tool result, and the branch is a rolling commit
# holding `cycles_retained` of them.
printf '{"type":"system"}\n' > "$state/cycles/20260720T010000Z-1/coordinator.stream.jsonl"
printf '{"type":"system"}\n' > "$state/reviews/20260720T020000Z-1/reviewer.stream.jsonl"
# The fleet-log snapshot beside them (agent-ops#763). Same class and a sharper
# case of it: the union of every node's log.jsonl as this cycle saw it, so
# publishing it would send a peer a derivative of the logs it is already being
# sent — one copy per retained cycle, each the whole fleet's history to that
# point.
printf '{"type":"union"}\n' > "$state/cycles/20260720T010000Z-1/.fleet-log.jsonl"
printf '{"type":"union"}\n' > "$state/reviews/20260720T020000Z-1/.fleet-log.jsonl"
# Every directory here carries a file, because git stores no empty ones: a
# cycle that stood down before its first stage leaves an empty directory, and
# that directory does not replicate. Its log.jsonl entry does, which is what
# the union readers actually consume.
printf 'review\n' > "$state/reviews/20260720T020000Z-1/review.out"

# The things that must stay behind, one per reason in the exclude list.
printf '{"pid":999}\n' > "$state/lock.json"
printf '{"pid":998}\n' > "$state/review-lock.json"
# The per-log lock a NUL repair and a locked append into one of state_dir's
# JSONL logs take against each other (lib/fleet.sh's fleet_repair_log,
# lib/log-event.sh's log_event_append, agent-ops#1196): a lock file on the
# same reasoning as the two above, and one that exists on every node whether
# or not a repair ever had anything to do, since the redirection that opens it
# is what creates it. One per log, so the exclusion is a glob — these four
# stand in for it, including one whose log this fixture does not carry, while
# the logs above must still travel.
: > "$state/.log.jsonl.lock"
: > "$state/.review-log.jsonl.lock"
: > "$state/.monitor-log.jsonl.lock"
: > "$state/.revert-rate.jsonl.lock"
# This node's own instruction to its own watchtower hook (agent-ops#1096): a
# copy on a peer would tell that peer's hook to allow a roll nothing about
# that peer actually earned, on the same reasoning as the locks above.
printf '{"until":"2026-08-30T10:00:00Z"}\n' > "$state/roll-pending.json"
printf 'server noise\n' > "$state/dashboard.log"
printf '{}\n' > "$state/.dashboard-github.json"
printf '{"ok":false}\n' > "$state/.image-drift-cache.json"
# This node's own read-back of the lock_stale_after_sec its last cycle derived
# (agent-cycle.sh, requirement 1, agent-ops#2321) — local on the identical
# reasoning as the image-drift cache above: a memoisation of this node's own
# computation, which every peer derives for itself.
printf '14400\n' > "$state/.lock-stale-after-sec-cache"
# This node's own read-back of what the shared state holds for its own branch
# (agent-ops#602) — local to this node on the identical reasoning as the
# image-drift cache above; no peer ever needs this node's own answer to "am I
# fresh".
printf '{"ts":"2026-07-20T00:00:00Z"}\n' > "$state/.state-sync-published.json"
# The expensive-gather cache (lib/expensive-gather-cache.sh, requirement 48,
# agent-ops#1086): local to this node, like the caches above —
# expensive_gather_pick_repo keys on cache-file mtime, and a copy restored
# from the fleet state branch would carry a checkout-fresh mtime.
mkdir -p "$state/expensive-gather"
printf '{"findings":[]}\n' > "$state/expensive-gather/o_r.json"
# The wake-poll cache (scripts/wake-poll.sh, requirement 54, issue #613):
# this node's own stored ETags, local on the same reasoning as
# expensive-gather/ above — no peer reads another node's copy.
mkdir -p "$state/wake-poll/o_r"
printf 'W/"deadbeef"\n' > "$state/wake-poll/o_r/issues.etag"
# The viewer-probe sidecar's own intermediate (scripts/collect-viewer-probe.sh,
# owner decision #1358, agent-ops#1339): this node's own viewer-vantage probe,
# local on the same reasoning as expensive-gather/ above — it reaches the
# fleet folded into host-facts/<node>.json instead.
mkdir -p "$state/viewer-probe"
printf '{"node":"active-node","viewer_probe":{}}\n' > "$state/viewer-probe/active-node.json"
# The hourly unattended doctor pass's own artefacts (agent-ops#543): local to
# this node, like the caches above, so neither file should replicate. Its
# *verdict* is folded into the heartbeat (agent-ops#1278) and, as of
# agent-ops#1397, so are its failing checks — bounded. This fixture therefore
# carries more fails than that bound and one longer than the truncation, which
# is what the heartbeat assertions further down read.
printf 'doctor noise\n' > "$state/doctor.log"
jq -nc --arg long "$(printf 'x%.0s' $(seq 1 260))" '
  {timestamp: "2026-07-20T00:05:00Z",
   verdict: "fail",
   fails: ["first failing check", $long, "third failing check", "fourth failing check"],
   warns: ["a warning no peer reads"],
   skips: 2,
   memory_cgroup: "unbounded",
   token_expiry: "2026-12-01"}' > "$state/.doctor-status.json"
# The per-stage health snapshot (lib/stage-health.sh, agent-ops#662): local to
# this node as a raw file, on the same reasoning as the doctor status cache
# above — but unlike it, its content is meant to reach peers, folded into the
# heartbeat below rather than replicated verbatim.
printf '{"computed_at":"2026-07-20T00:00:00Z","threshold":3,"idle_after_hours":48,"stages":{"coordinator":{"verdict":"failing","consecutive_failures":5,"last_success":null,"last_detail":"boom"}}}\n' \
  > "$state/.stage-health.json"
# Its review-pipeline sibling (agent-ops#996, docs/spec/review/requirements.md
# R19): a file of its own, on the identical reasoning, folded into the
# heartbeat as `review_stage_health` rather than `stage_health` — the two
# pipelines' own verdicts must never be conflated on a node running both.
printf '{"computed_at":"2026-07-20T00:00:00Z","threshold":3,"idle_after_hours":48,"stages":{"project-reviewer":{"verdict":"failing","consecutive_failures":4,"last_success":null,"last_detail":"reviewer exited 1"}}}\n' \
  > "$state/.review-stage-health.json"
# The compose reconciler's own verdict (lib/compose-reconcile.sh, requirement
# 2.5a): written by a *different container* into this shared volume, and
# local to this node as a raw file for the same reason .stage-health.json
# above is — it answers for one host's deployment file. Its content reaches
# peers folded into the heartbeat below.
printf '{"status":"refused","at":"2026-07-20T00:00:00Z","reason":"the merged compose.yaml requires NODE_NAME"}\n' \
  > "$state/.compose-reconcile.json"
# The daily revert-rate publishing pass's own text output (agent-ops#579):
# local to this node, like doctor.log above — its structured sibling,
# revert-rate.jsonl (set up above, beside log.jsonl), is fleet-wide data and
# must replicate instead.
printf 'revert-rate noise\n' > "$state/revert-rate.log"
# The cumulative-since-baseline pass's own settled-aggregate cache
# (TD-PPagop-26082204): this node's memoisation of what it has already
# mined, not a fact about the fleet, so it stays local like
# .doctor-status.json above.
printf '{"o/r":{"settled_aggregate":{"count":1,"post_merge":{"reverts":0,"follow_up_fixes":0}},"settled_until":"2026-08-21T00:00:00Z","baseline_since":"2026-08-15T00:00:00Z"}}\n' \
  > "$state/revert-rate-cumulative-state.json"
# The daily tech-debt archive publishing pass's own text output (agent-
# ops#878): local to this node, like doctor.log above — unlike revert-
# rate.log it has no structured sibling at all, since what it publishes
# lands in the state repository's own tech-debt-archive/ tree directly.
printf 'tech-debt-archive noise\n' > "$state/tech-debt-archive.log"
# The wake poller's own text output (scripts/wake-poll.sh, requirement 54,
# issue #613): local to this node, like the publish logs above, and the
# fastest-growing of them — a line every schedule.wake_poll_minutes. Its one
# structured record, the wake-poll-triggered event, goes to log.jsonl, which
# does replicate.
printf 'wake-poll: nothing changed — no wake\n' > "$state/wake-poll.log"
# The gh transport shim's own state (lib/gh-shim.sh, requirement 2.0e,
# agent-ops#1084): the stored response bodies are this node's own cache, on
# the same reasoning as the caches above, and the largest and fastest-churning
# thing under state_dir. The ledger and budget.json beside them are fleet-wide
# telemetry and must replicate.
mkdir -p "$state/gh-shim/http-cache"
printf '{"identity":"abc","path":"repos/o/r","etag":"e","fetched_at":1,"body":"{}"}\n' \
  > "$state/gh-shim/http-cache/deadbeef.json"
printf '{"ts":"2026-07-20T01:00:00Z","method":"GET","path":"repos/o/r","status":200,"cache":"miss","resource":"core","used":7}\n' \
  > "$state/gh-shim/ledger.ndjson"
printf '{"abc":{"core":{"limit":5000,"used":7,"remaining":4993,"reset":1893456000}}}\n' \
  > "$state/gh-shim/budget.json"
printf '' > "$state/gh-shim/ledger.ndjson.lock"
mkdir -p "$state/dashboard"
printf '<html>\n' > "$state/dashboard/index.html"
# scripts/node-health.sh's own caches (requirements 57/58a, issue #608):
# local to this node on the same reasoning as .image-drift-cache.json and
# labels-ensured/ above — neither answers for anything a peer would read.
printf '{"ok":true}\n' > "$state/.node-health-ratelimit-cache.json"
printf '' > "$state/.node-alive"

out="$(sync_as "$active_home" active push)"
assert_eq "push exits 0" "0" "$?"
assert_contains "push names the node's branch" "nodes/active-node" "$out"

pushed="$tmp_dir/pushed"
git clone --quiet --branch nodes/active-node "$remote" "$pushed"
assert_eq "the log replicates" "1" "$(test -f "$pushed/log.jsonl" && echo 1 || echo 0)"
assert_eq "the review log replicates" "1" "$(test -f "$pushed/review-log.jsonl" && echo 1 || echo 0)"
assert_eq "the revert-rate log replicates" "1" "$(test -f "$pushed/revert-rate.jsonl" && echo 1 || echo 0)"
assert_eq "the switch replicates" "1" "$(test -f "$pushed/disabled.json" && echo 1 || echo 0)"
assert_eq "cycle transcripts replicate" "1" \
  "$(test -f "$pushed/cycles/20260720T010000Z-1/coordinator.out" && echo 1 || echo 0)"
assert_eq "reviews replicate" "1" "$(test -d "$pushed/reviews/20260720T020000Z-1" && echo 1 || echo 0)"
assert_eq "the cron log replicates" "1" "$(test -f "$pushed/cron.log" && echo 1 || echo 0)"

assert_eq "the lock does not replicate" "0" "$(test -e "$pushed/lock.json" && echo 1 || echo 0)"
assert_eq "the review lock does not replicate" "0" "$(test -e "$pushed/review-lock.json" && echo 1 || echo 0)"
# The JSONL logs' own per-log locks (agent-ops#1196), one assertion for the
# glob that excludes all of them — the logs they guard replicate above.
assert_eq "the JSONL logs' own locks do not replicate" "0" \
  "$(find "$pushed" -maxdepth 1 -name '.*.jsonl.lock' | wc -l)"
assert_eq "the roll-pending marker does not replicate" "0" "$(test -e "$pushed/roll-pending.json" && echo 1 || echo 0)"
assert_eq "the dashboard log does not replicate" "0" "$(test -e "$pushed/dashboard.log" && echo 1 || echo 0)"
assert_eq "the GitHub cache does not replicate" "0" "$(test -e "$pushed/.dashboard-github.json" && echo 1 || echo 0)"
assert_eq "the image-drift cache does not replicate" "0" "$(test -e "$pushed/.image-drift-cache.json" && echo 1 || echo 0)"
assert_eq "the derived lock-staleness cache does not replicate" "0" \
  "$(test -e "$pushed/.lock-stale-after-sec-cache" && echo 1 || echo 0)"
assert_eq "the publication cache does not replicate" "0" "$(test -e "$pushed/.state-sync-published.json" && echo 1 || echo 0)"
assert_eq "the expensive-gather cache does not replicate" "0" "$(test -e "$pushed/expensive-gather" && echo 1 || echo 0)"
assert_eq "the wake-poll cache does not replicate" "0" "$(test -e "$pushed/wake-poll" && echo 1 || echo 0)"
assert_eq "the viewer-probe intermediate does not replicate" "0" "$(test -e "$pushed/viewer-probe" && echo 1 || echo 0)"
assert_eq "the doctor log does not replicate" "0" "$(test -e "$pushed/doctor.log" && echo 1 || echo 0)"
assert_eq "the doctor status cache does not replicate" "0" "$(test -e "$pushed/.doctor-status.json" && echo 1 || echo 0)"
assert_eq "the stage-health cache does not replicate as a raw file" "0" "$(test -e "$pushed/.stage-health.json" && echo 1 || echo 0)"
assert_eq "the review pipeline's own stage-health cache does not replicate as a raw file" "0" "$(test -e "$pushed/.review-stage-health.json" && echo 1 || echo 0)"
assert_eq "the compose-reconcile verdict does not replicate as a raw file" "0" "$(test -e "$pushed/.compose-reconcile.json" && echo 1 || echo 0)"
assert_eq "the revert-rate publish log does not replicate" "0" "$(test -e "$pushed/revert-rate.log" && echo 1 || echo 0)"
assert_eq "the revert-rate cumulative-state cache does not replicate" "0" \
  "$(test -e "$pushed/revert-rate-cumulative-state.json" && echo 1 || echo 0)"
assert_eq "the tech-debt archive publish log does not replicate" "0" "$(test -e "$pushed/tech-debt-archive.log" && echo 1 || echo 0)"
assert_eq "the node-health rate-limit cache does not replicate" "0" "$(test -e "$pushed/.node-health-ratelimit-cache.json" && echo 1 || echo 0)"
assert_eq "the node-health liveness marker does not replicate" "0" "$(test -e "$pushed/.node-alive" && echo 1 || echo 0)"
assert_eq "the wake-poll log does not replicate" "0" "$(test -e "$pushed/wake-poll.log" && echo 1 || echo 0)"
assert_eq "the generated dashboard does not replicate" "0" "$(test -e "$pushed/dashboard" && echo 1 || echo 0)"
assert_eq "the gh shim's HTTP cache does not replicate" "0" \
  "$(test -e "$pushed/gh-shim/http-cache" && echo 1 || echo 0)"
assert_eq "…nor its lock files" "0" \
  "$(test -e "$pushed/gh-shim/ledger.ndjson.lock" && echo 1 || echo 0)"
assert_eq "…but its ledger does, being fleet-wide telemetry" "1" \
  "$(test -f "$pushed/gh-shim/ledger.ndjson" && echo 1 || echo 0)"
assert_eq "…and so does its budget reading of the shared bucket" "1" \
  "$(test -f "$pushed/gh-shim/budget.json" && echo 1 || echo 0)"
# Both transfers are covered: the cycle directories go through their own rsync
# with its own filter, so an exclusion that held only for the general transfer
# would let every cycle's stream through anyway.
assert_eq "a cycle's stage stream does not replicate" "0" \
  "$(test -e "$pushed/cycles/20260720T010000Z-1/coordinator.stream.jsonl" && echo 1 || echo 0)"
assert_eq "nor does a review's" "0" \
  "$(test -e "$pushed/reviews/20260720T020000Z-1/reviewer.stream.jsonl" && echo 1 || echo 0)"
assert_eq "a cycle's fleet-log snapshot does not replicate" "0" \
  "$(test -e "$pushed/cycles/20260720T010000Z-1/.fleet-log.jsonl" && echo 1 || echo 0)"
assert_eq "nor does a review's" "0" \
  "$(test -e "$pushed/reviews/20260720T020000Z-1/.fleet-log.jsonl" && echo 1 || echo 0)"
# The record itself is untouched by either exclusion — what a peer reads of a
# cycle is still there.
assert_eq "the record survives both exclusions" "1" \
  "$(test -f "$pushed/cycles/20260720T010000Z-1/coordinator.out" && echo 1 || echo 0)"

# Redaction (agent-ops#966): the token and home path planted in cron.log and
# the cycle transcript above must not reach the commit this push makes to
# the state-mirror repository — the same defence-in-depth pass
# publish-dashboard.sh already applies to its own (lower-risk) payload.
pushed_cron="$(cat "$pushed/cron.log")"
assert_contains "the cron log's token is redacted" "[REDACTED-TOKEN]" "$pushed_cron"
assert_lacks "no raw token survives in the cron log" "ghp_1234567890abcdefXYZ1234" "$pushed_cron"
assert_lacks "no home path survives in the cron log" "/home/fixturenode" "$pushed_cron"
pushed_transcript="$(cat "$pushed/cycles/20260720T010000Z-1/coordinator.out")"
assert_contains "a cycle transcript's token is redacted too" "[REDACTED-TOKEN]" "$pushed_transcript"
assert_lacks "no raw token survives in the transcript" "ghp_1234567890abcdefXYZ1234" "$pushed_transcript"
assert_eq "the redacted transcript is still valid JSON" "0" \
  "$(jq -e . >/dev/null 2>&1 <<<"$pushed_transcript"; echo $?)"

assert_contains "the commit names the node" "state: active-node" \
  "$(git -C "$pushed" log -1 --format=%s)"

hb="$(cat "$pushed/heartbeat.json" 2>/dev/null || echo '{}')"
assert_eq "the heartbeat names the node" "active-node" "$(jq -r '.node' <<<"$hb")"
assert_eq "the heartbeat records the role" "active" "$(jq -r '.role' <<<"$hb")"
assert_eq "the heartbeat records the newest cycle" "20260720T010000Z-1" "$(jq -r '.last_cycle' <<<"$hb")"

# --- The heartbeat carries the node-scoped switch (issue #379) ---------------
# The node's own state_dir/disabled.json above ({"reason":"testing"}, no
# other fields) is exactly the switch this node's cycles gate on, so the same
# read (lib/toggle.sh's toggle_switch_summary) that feeds `--status` and the
# dashboard's page-top banner feeds the heartbeat's `switch` field too — one
# implementation, so a peer's card cannot disagree with what that node itself
# would report (requirement 34a).
assert_eq "the heartbeat reports the node's own switch as disabled" "true" \
  "$(jq -r '.switch.disabled' <<<"$hb")"
assert_eq "carrying the reason from disabled.json" "testing" \
  "$(jq -r '.switch.reason' <<<"$hb")"

# --- The heartbeat carries an image-drift verdict slot (#155) -----------------
# lib/image-drift.sh's own suite (test/image-drift.test.sh) covers what the
# verdict says; what belongs here is only that state-sync.sh asks for one at
# all. This suite runs from a plain checkout (source "checkout", not "image"
# — SCRIPT_DIR names this repository's own working tree, which ships no
# build-info.json), so the verdict is null by lib/image-drift.sh's own rule
# for a node not running a CI-stamped image — the key existing, not its
# value, is the wiring this asserts.
assert_eq "the heartbeat carries an image-drift slot" "true" "$(jq 'has("image")' <<<"$hb")"

# --- The heartbeat carries the per-stage health verdict (agent-ops#662) -------
# Unlike image/compose above, this is a verbatim read of `.stage-health.json`
# — lib/stage-health.sh's own suite covers what the verdict says, so what
# belongs here is only that the fixture written above (the file excluded from
# raw replication two assertions up) reaches the heartbeat unchanged.
assert_eq "the heartbeat carries the stage-health verdict computed this cycle" "failing" \
  "$(jq -r '.stage_health.stages.coordinator.verdict' <<<"$hb")"
assert_eq "with its consecutive-failure count intact" "5" \
  "$(jq -r '.stage_health.stages.coordinator.consecutive_failures' <<<"$hb")"
assert_eq "the heartbeat carries the review pipeline's own verdict as a field of its own (agent-ops#996)" "failing" \
  "$(jq -r '.review_stage_health.stages."project-reviewer".verdict' <<<"$hb")"
assert_eq "  ... with its own consecutive-failure count, never conflated with stage_health's" "4" \
  "$(jq -r '.review_stage_health.stages."project-reviewer".consecutive_failures' <<<"$hb")"

# --- The heartbeat carries the doctor verdict (agent-ops#1278) and, bounded,
#     the checks that failed (agent-ops#1397) --------------------------------
# The verdict alone is what lib/pager.sh's `verdict-unanimous` invariant fires
# on; with nothing but the verdict it could say only that every node was
# unhappy, which cost a hand search of four nodes' `.doctor-status.json` to
# learn they were all failing the same check (#1398). The checks now travel
# with it — bounded, which is the whole reason the array stayed local before:
# the whole fleet re-fetches this file every schedule.state_sync_fetch_minutes,
# and unbounded diagnostic prose there is a cost with no ceiling.
assert_eq "the heartbeat carries the doctor verdict" "fail" \
  "$(jq -r '.doctor.verdict' <<<"$hb")"
assert_eq "and the time the pass was computed" "2026-07-20T00:05:00Z" \
  "$(jq -r '.doctor.timestamp' <<<"$hb")"
assert_eq "and names the check that failed, not merely that one did" "first failing check" \
  "$(jq -r '.doctor.fails[0]' <<<"$hb")"
assert_eq "at most three of them, however many the node reported" "3" \
  "$(jq -r '.doctor.fails | length' <<<"$hb")"
assert_eq "  ... so the fourth does not travel" "0" \
  "$(jq -r '[.doctor.fails[] | select(. == "fourth failing check")] | length' <<<"$hb")"
assert_eq "each truncated, so one node's prose cannot grow the shared file without bound" "200" \
  "$(jq -r '.doctor.fails[1] | length' <<<"$hb")"
assert_eq "warns stay local — no reader off this node" "false" \
  "$(jq -r '.doctor | has("warns")' <<<"$hb")"
assert_eq "and so does token_expiry, which only the node holding the credential can act on" "false" \
  "$(jq -r '.doctor | has("token_expiry")' <<<"$hb")"
assert_eq "but memory_cgroup does travel (agent-ops#2698): lib/pager-invariants.sh's memory-cgroup invariant reads it fleet-wide" "unbounded" \
  "$(jq -r '.doctor.memory_cgroup' <<<"$hb")"
assert_eq "...and memory_cgroup_accepted travels alongside it, defaulting to false when the status file carries none (agent-ops#2885)" "false" \
  "$(jq -r '.doctor.memory_cgroup_accepted' <<<"$hb")"

# --- The heartbeat carries a mirror-rebuild verdict slot (#604) ---------------
# lib/mirror-integrity.sh's own behaviour (a corrupted mirror is discarded
# and rebuilt) is covered by its dedicated section below; what belongs here
# is only that a mirror which has never had to rebuild reports `null`, not
# that the key is simply missing.
assert_eq "the heartbeat carries a mirror-rebuild slot" "true" "$(jq 'has("mirror")' <<<"$hb")"
assert_eq "unset until this node has actually rebuilt its mirror" "null" "$(jq -c '.mirror' <<<"$hb")"

# --- The heartbeat carries the compose-drift verdict (#131) and the updater
# --- verdict (agent-ops#603), from a single push ------------------------------
# Two independent heartbeat fields, assembled by do_push from unrelated
# inputs (compose-drift's forced fixture paths, the updater ledger keyed by
# $HOSTNAME) with no interaction between them — so both fixtures are staged
# before one push, and one clone answers for both, rather than paying for a
# second real push-and-clone that would only be exercising the first push's
# own amend-not-accumulate behaviour a second time (already covered below).
#
# Compose: end to end, a node whose compose.yaml has drifted publishes that
# fact with its next push. The check's paths are forced to fixtures, because
# this suite runs both on developer hosts and inside the CI image, and the
# defaults would answer for whichever environment it happens to be in.
#
# Updater: lib/updater-health.sh's own suite (test/updater-health.test.sh)
# covers what the verdict says; what belongs here is that a ledger
# deploy/docker/watchtower-pre-update.sh wrote reaches the heartbeat, keyed by
# the container's own $HOSTNAME rather than NODE_NAME — the two need not
# match — and that the raw ledger itself does not replicate. Two entries, not
# one (agent-ops#1071): `updater_status` now reads liveness first, off the
# ledger's own newest entry, so a single entry old enough to prove "stuck" is
# also old enough to read null outright — the fixture needs a poll recent
# enough to stay live *and* a first allow old enough to be stuck, the same
# shape a container watchtower is still polling actually writes. Both entries
# also carry `started` (agent-ops#1072), matching this test process's own
# reading of PID 1's start time (field 22 of /proc/1/stat, the same field the
# hook stamps) — `updater_status` inside the pushed subshell reads the same
# value back (no sixth argument passed here, exactly as state-sync.sh's own
# call site never passes one), so the fixture is read as genuinely this
# container's own unbroken run, never a foreign generation's.
drift_image="$tmp_dir/drift-image.yaml"
drift_host="$tmp_dir/drift-host.yaml"
printf 'services:\n  scheduler:\n    image: ghcr.io/example/agent-ops:latest\n' > "$drift_image"
printf 'services:\n  scheduler:\n    image: ghcr.io/example/agent-ops:pinned\n' > "$drift_host"
own_started="$(awk '{ sub(/^.*\) /, ""); print $20 }' /proc/1/stat)"
mkdir -p "$state/updater-ledger"
{
  printf '{"ts":"%s","verdict":"allow","started":%s}\n' \
    "$(date -u -d '40 minutes ago' +%Y-%m-%dT%H:%M:%SZ)" "$own_started"
  printf '{"ts":"%s","verdict":"allow","started":%s}\n' \
    "$(date -u -d '5 minutes ago' +%Y-%m-%dT%H:%M:%SZ)" "$own_started"
} > "$state/updater-ledger/updater-host.jsonl"
sync_as "$active_home" active push \
  COMPOSE_DRIFT_HOST="$drift_host" COMPOSE_DRIFT_IMAGE="$drift_image" \
  HOSTNAME=updater-host >/dev/null
assert_eq "the drift- and updater-carrying push exits 0" "0" "$?"
drift_pushed="$tmp_dir/pushed-drift"
git clone --quiet --branch nodes/active-node "$remote" "$drift_pushed"
assert_eq "a drifted compose.yaml is published in the heartbeat" "drifted" \
  "$(jq -r '.compose.status' "$drift_pushed/heartbeat.json" 2>/dev/null)"
assert_eq "with the count of differing lines" "2" \
  "$(jq -r '.compose.diff_lines' "$drift_pushed/heartbeat.json" 2>/dev/null)"

# --- The heartbeat carries the reconciler's verdict beside it (2.5a) ---------
# Verbatim, like `.stage-health.json` above and for a stronger version of the
# same reason: the file is another *container's* finished verdict, and
# state-sync.sh holds neither the Docker socket nor the project directory it
# was reached through, so it could not re-derive it even if it wanted to.
# lib/compose-reconcile.sh's own suite covers what the verdict says.
assert_eq "the reconciler's verdict travels beside the drift verdict it acts on" "refused" \
  "$(jq -r '.compose_reconcile.status' "$drift_pushed/heartbeat.json" 2>/dev/null)"
assert_eq "with the reason it recorded intact" "the merged compose.yaml requires NODE_NAME" \
  "$(jq -r '.compose_reconcile.reason' "$drift_pushed/heartbeat.json" 2>/dev/null)"

assert_eq "a container that never rolled after an allow is published as stuck" "stuck" \
  "$(jq -r '.updater.status' "$drift_pushed/heartbeat.json" 2>/dev/null)"
assert_eq "the raw ledger does not replicate" "0" \
  "$(test -e "$drift_pushed/updater-ledger" && echo 1 || echo 0)"

# --- A second push amends rather than accumulating history ---
printf '{"ts":"2026-07-20T01:00:00Z","event":"cycle-end"}\n' >> "$state/log.jsonl"
sync_as "$active_home" active push >/dev/null
assert_eq "the amending push exits 0" "0" "$?"
assert_eq "history stays a single rolling commit" "1" \
  "$(git -C "$remote" rev-list --count nodes/active-node)"

# --- A standby pushes too (its heartbeat is the point) ---
standby_home="$(new_node standby-node)"
sb_state="$standby_home/.local/state/poetic-agents"
printf '{"ts":"2026-07-21T00:00:00Z","event":"cycle-start"}\n' > "$sb_state/log.jsonl"
out="$(sync_as "$standby_home" standby push)"
assert_eq "a standby push exits 0" "0" "$?"
assert_eq "a standby publishes its own branch" "1" \
  "$(git -C "$remote" rev-parse --verify --quiet refs/heads/nodes/standby-node >/dev/null && echo 1 || echo 0)"
assert_eq "…and never touches a peer's" "1" \
  "$(git -C "$remote" rev-list --count nodes/active-node)"
sb_pushed="$tmp_dir/pushed-standby"
git clone --quiet --branch nodes/standby-node "$remote" "$sb_pushed"
assert_eq "a node with no .stage-health.json yet publishes a null stage_health, not a guess" "null" \
  "$(jq -c '.stage_health' "$sb_pushed/heartbeat.json")"
assert_eq "  ... and the same for .review-stage-health.json, a null review_stage_health" "null" \
  "$(jq -c '.review_stage_health' "$sb_pushed/heartbeat.json")"
assert_eq "a node with no reconciler publishes a null compose_reconcile, not a guess" "null" \
  "$(jq -c '.compose_reconcile' "$sb_pushed/heartbeat.json")"
assert_eq "a node with no updater-ledger/ yet publishes a null updater, not a guess" "null" \
  "$(jq -c '.updater' "$sb_pushed/heartbeat.json")"
assert_eq "a standby's heartbeat says so" "standby" "$(jq -r '.role' "$sb_pushed/heartbeat.json")"

# --- The published role is normalised, and silence is published as silence --
# The heartbeat's `role` is the fleet's record of what this node is running
# as, and lib/pager-invariants.sh's firing-missed acts on it: it exempts a
# standby, because requirement 2.4 leaves a standby's scheduler no trace in
# the union log to be judged by. So the value has to mean here exactly what
# it means to the guard (`ROLE=Active` runs unattended cycles, so it must
# not read as a standby to a peer — agent-ops#1686), and an undeclared role
# has to publish as `unknown` rather than as the guard's fail-closed
# `standby`, which would be a claim about the node that nobody made.
raw_role_home="$(new_node raw-role-node)"
sync_as "$raw_role_home" "  Active
" push >/dev/null
raw_role_pushed="$tmp_dir/pushed-raw-role"
git clone --quiet --branch nodes/raw-role-node "$remote" "$raw_role_pushed"
assert_eq "a capitalised, padded role publishes as the normalised one" "active" \
  "$(jq -r '.role' "$raw_role_pushed/heartbeat.json")"

no_role_home="$(new_node no-role-node)"
sync_as "$no_role_home" "" push >/dev/null
no_role_pushed="$tmp_dir/pushed-no-role"
git clone --quiet --branch nodes/no-role-node "$remote" "$no_role_pushed"
assert_eq "a push with no role in its environment publishes unknown, not standby" "unknown" \
  "$(jq -r '.role' "$no_role_pushed/heartbeat.json")"

# --- Mirror retention ---
# One more cycle directory than the configured retention, so the oldest must
# fall out of the mirror while staying on the node that made it.
i=0
while (( i < cycles_retained + 1 )); do
  d="$(printf '%s/cycles/20260101T%06dZ-%d' "$state" "$i" "$i")"
  mkdir -p "$d"
  printf 'filler\n' > "$d/coordinator.out"
  i=$(( i + 1 ))
done
sync_as "$active_home" active push >/dev/null
assert_eq "the retention push exits 0" "0" "$?"
rm -rf "$pushed"; git clone --quiet --branch nodes/active-node "$remote" "$pushed"
assert_eq "the mirror keeps cycles_retained cycles" "$cycles_retained" \
  "$(find "$pushed/cycles" -mindepth 1 -maxdepth 1 -type d | wc -l)"
assert_eq "the oldest cycle is pruned from the mirror" "0" \
  "$(test -e "$pushed/cycles/20260101T000000Z-0" && echo 1 || echo 0)"
assert_eq "the newest cycle survives the prune" "1" \
  "$(test -e "$pushed/cycles/20260720T010000Z-1" && echo 1 || echo 0)"
assert_eq "the node keeps its own history" "1" \
  "$(test -e "$state/cycles/20260101T000000Z-0" && echo 1 || echo 0)"

# --- Local retention ---
# The push also bounds the node's own state_dir (state_local_cycles_retained,
# overridden small here): newest kept, oldest deleted, reviews included — and
# the prune runs before any mirroring, so it happens on every push.
lr_home="$(new_node local-retention-node)"
lr_state="$lr_home/.local/state/poetic-agents"
printf 'log\n' > "$lr_state/log.jsonl"
i=0
while (( i < 5 )); do
  d="$(printf '%s/cycles/20260201T%06dZ-%d' "$lr_state" "$i" "$i")"
  mkdir -p "$d"; printf 'filler\n' > "$d/coordinator.out"
  r="$(printf '%s/reviews/20260201T%06dZ-%d' "$lr_state" "$i" "$i")"
  mkdir -p "$r"; printf 'filler\n' > "$r/review.out"
  i=$(( i + 1 ))
done
out="$(sync_as "$lr_home" active push STATE_SYNC_LOCAL_RETAINED=3)"
assert_eq "the local-retention push exits 0" "0" "$?"
assert_contains "a push reports the local prune" "pruned 2 cycles record(s)" "$out"
assert_eq "local cycles are pruned to the cap" "3" \
  "$(find "$lr_state/cycles" -mindepth 1 -maxdepth 1 -type d | wc -l)"
assert_eq "the oldest local cycle is deleted" "0" \
  "$(test -e "$lr_state/cycles/20260201T000000Z-0" && echo 1 || echo 0)"
assert_eq "the newest local cycle survives" "1" \
  "$(test -e "$lr_state/cycles/20260201T000004Z-4" && echo 1 || echo 0)"
assert_eq "local reviews are pruned to the cap" "3" \
  "$(find "$lr_state/reviews" -mindepth 1 -maxdepth 1 -type d | wc -l)"
# The analytics retention policy (requirement 2.6d): a push that prunes
# cycles/ and reviews/ never reaches log.jsonl, which this fixture seeded
# with content of its own above.
assert_eq "log.jsonl is untouched by the local prune" "log" \
  "$(cat "$lr_state/log.jsonl")"

# A stale directory reappearing below the retention cut is pruned by the next
# push.
mkdir -p "$lr_state/cycles/20250101T000000Z-9"
printf 'stale\n' > "$lr_state/cycles/20250101T000000Z-9/coordinator.out"
out="$(sync_as "$lr_home" active push STATE_SYNC_LOCAL_RETAINED=3)"
assert_eq "the reappearing-stale-dir push exits 0" "0" "$?"
assert_contains "a later push prunes a reappearing stale dir" "pruned 1 cycles record(s)" "$out"
assert_eq "the stale directory is gone" "0" \
  "$(test -e "$lr_state/cycles/20250101T000000Z-9" && echo 1 || echo 0)"

# --- Local retention of the derived files -------------------------------------
# A second, much tighter bound (state_local_streams_retained), on the derived
# files alone: they are megabytes where the records holding them are kilobytes,
# so they go early and the records stay. What this asserts is precisely that
# separation — the record survives them.
#
# Both files in the class are exercised, not just the stream: `.fleet-log.jsonl`
# was absent from this prune until agent-ops#763 and so fell through to the
# record retention, a thousand deep, which is the whole of the bug.
sr_home="$(new_node stream-retention-node)"
sr_state="$sr_home/.local/state/poetic-agents"
# A real event rather than filler: this node's branch survives to the union
# read below, and a line with no `ts` would sort ahead of every dated one.
printf '{"ts":"2026-07-22T00:00:00Z","event":"cycle-start"}\n' > "$sr_state/log.jsonl"
i=0
while (( i < 4 )); do
  d="$(printf '%s/cycles/20260301T%06dZ-%d' "$sr_state" "$i" "$i")"
  mkdir -p "$d"
  printf 'filler\n' > "$d/coordinator.out"
  printf '{"type":"system"}\n' > "$d/coordinator.stream.jsonl"
  printf '{"type":"union"}\n' > "$d/.fleet-log.jsonl"
  r="$(printf '%s/reviews/20260301T%06dZ-%d' "$sr_state" "$i" "$i")"
  mkdir -p "$r"
  printf 'filler\n' > "$r/review.out"
  printf '{"type":"system"}\n' > "$r/reviewer.stream.jsonl"
  printf '{"type":"union"}\n' > "$r/.fleet-log.jsonl"
  i=$(( i + 1 ))
done
out="$(sync_as "$sr_home" active push STATE_SYNC_LOCAL_RETAINED=10 STATE_SYNC_STREAMS_RETAINED=2)"
assert_eq "the derived-retention push exits 0" "0" "$?"
# Four files across the two doomed cycle directories: a stream and a snapshot
# each. The count is the assertion that the snapshot is in the class at all.
assert_contains "a push reports the derived prune" "pruned 4 derived file(s) from cycles" "$out"
assert_eq "the oldest cycle's stream is deleted" "0" \
  "$(test -e "$sr_state/cycles/20260301T000000Z-0/coordinator.stream.jsonl" && echo 1 || echo 0)"
assert_eq "…and its fleet-log snapshot with it" "0" \
  "$(test -e "$sr_state/cycles/20260301T000000Z-0/.fleet-log.jsonl" && echo 1 || echo 0)"
assert_eq "…while the record it belonged to is untouched" "1" \
  "$(test -f "$sr_state/cycles/20260301T000000Z-0/coordinator.out" && echo 1 || echo 0)"
assert_eq "the newest cycles keep their streams" "1" \
  "$(test -f "$sr_state/cycles/20260301T000003Z-3/coordinator.stream.jsonl" && echo 1 || echo 0)"
assert_eq "…and their snapshots — the running cycle still reads its own" "1" \
  "$(test -f "$sr_state/cycles/20260301T000003Z-3/.fleet-log.jsonl" && echo 1 || echo 0)"
assert_eq "reviews are bounded the same way" "0" \
  "$(test -e "$sr_state/reviews/20260301T000000Z-0/reviewer.stream.jsonl" && echo 1 || echo 0)"
assert_eq "…snapshots included" "0" \
  "$(test -e "$sr_state/reviews/20260301T000000Z-0/.fleet-log.jsonl" && echo 1 || echo 0)"
assert_eq "…and keep their own records too" "1" \
  "$(test -f "$sr_state/reviews/20260301T000000Z-0/review.out" && echo 1 || echo 0)"
assert_eq "no cycle directory is removed by the derived prune" "4" \
  "$(find "$sr_state/cycles" -mindepth 1 -maxdepth 1 -type d | wc -l)"

# --- The record a live lock names is spared (agent-ops#1826) ------------------
# A configured count can fall below the derivation, and the newest N
# directories need not include the one still being written: a cycle that
# runs for hours is overtaken by every directory a later tick leaves. The
# push therefore spares whatever `lock.json` and `review-lock.json` name, by
# the pid suffix every record name carries — and only while that pid is
# alive, since a stale lock protects nothing. The live holder here is this
# test process; the dead one is a pid above any pid_max.
lv_home="$(new_node live-record-node)"
lv_state="$lv_home/.local/state/poetic-agents"
printf '{"ts":"2026-07-22T00:00:00Z","event":"cycle-start"}\n' > "$lv_state/log.jsonl"
lv_live="$lv_state/cycles/20260301T000000Z-live-record-node-$$"
lv_dead="$lv_state/cycles/20260301T000001Z-live-record-node-2147483646"
lv_new="$lv_state/cycles/20260301T000002Z-live-record-node-77"
lv_rlive="$lv_state/reviews/20260301T000000Z-live-record-node-$$"
lv_rnew="$lv_state/reviews/20260301T000001Z-live-record-node-78"
lv_populate() {
  local d
  for d in "$lv_live" "$lv_dead" "$lv_new" "$lv_rlive" "$lv_rnew"; do
    mkdir -p "$d"
    printf '{"type":"system"}\n' > "$d/coordinator.stream.jsonl"
    printf '{"type":"union"}\n' > "$d/.fleet-log.jsonl"
  done
}
# First with lock.json naming a pid no process has and no review lock at
# all: nothing is live, so the count of 1 keeps the newest of each and
# strips the rest — including the record the dead lock names.
lv_populate
jq -nc '{pid: 2147483646, started_at: "2026-03-01T00:00:00Z"}' > "$lv_state/lock.json"
out="$(sync_as "$lv_home" active push STATE_SYNC_LOCAL_RETAINED=10 STATE_SYNC_STREAMS_RETAINED=1)"
assert_eq "the dead-lock push exits 0" "0" "$?"
assert_eq "a lock.json naming a pid that is gone protects nothing: the record it names is pruned" "0" \
  "$(test -e "$lv_dead/coordinator.stream.jsonl" && echo 1 || echo 0)"
assert_eq "…and so is the record this test's own pid names, with no live lock naming it" "0" \
  "$(test -e "$lv_live/coordinator.stream.jsonl" && echo 1 || echo 0)"
assert_eq "…while the newest cycle keeps its stream, as the count says" "1" \
  "$(test -f "$lv_new/coordinator.stream.jsonl" && echo 1 || echo 0)"
# Then with both locks naming this live process: its two records — the
# oldest of each tree, far outside a count of 1 — keep their derived files,
# and only the dead-pid record is pruned.
lv_populate
jq -nc --argjson p "$$" '{pid: $p, started_at: "2026-03-01T00:00:00Z"}' > "$lv_state/lock.json"
jq -nc --argjson p "$$" '{pid: $p, started_at: "2026-03-01T00:00:00Z"}' > "$lv_state/review-lock.json"
out="$(sync_as "$lv_home" active push STATE_SYNC_LOCAL_RETAINED=10 STATE_SYNC_STREAMS_RETAINED=1)"
assert_eq "the live-lock push exits 0" "0" "$?"
assert_eq "the oldest cycle, named by lock.json's live pid, keeps its stream although the count is 1" "1" \
  "$(test -f "$lv_live/coordinator.stream.jsonl" && echo 1 || echo 0)"
assert_eq "…and its snapshot" "1" \
  "$(test -f "$lv_live/.fleet-log.jsonl" && echo 1 || echo 0)"
assert_eq "the record named by a pid no process has is pruned as usual" "0" \
  "$(test -e "$lv_dead/coordinator.stream.jsonl" && echo 1 || echo 0)"
assert_eq "the newest cycle keeps its stream too" "1" \
  "$(test -f "$lv_new/coordinator.stream.jsonl" && echo 1 || echo 0)"
assert_eq "the review named by review-lock.json's live pid is spared the same way" "1" \
  "$(test -f "$lv_rlive/coordinator.stream.jsonl" && echo 1 || echo 0)"
assert_contains "the push reports only the dead record's two files" "pruned 2 derived file(s) from cycles" "$out"
assert_lacks "…and nothing from reviews, where the only candidate is the live one" "derived file(s) from reviews" "$out"

# --- STATE_SYNC_STREAMS_RETAINED is checked before it reaches arithmetic ------
# (agent-ops#1826) An operator sets this one from `.env`. A value bash
# arithmetic cannot read used to end every push — `auto` is an unbound
# variable under `set -u`, failing before the pressure valve and the
# heartbeat — or to collapse the count to 1 (`08`, `20.5`, `2d`), stripping
# every record but the newest. Either is now ignored with a warning and the
# configured key governs: the shipped derivation, far above four cycles, so
# nothing is pruned and the push completes.
sv_home="$(new_node streams-validation-node)"
sv_state="$sv_home/.local/state/poetic-agents"
printf '{"ts":"2026-07-22T00:00:00Z","event":"cycle-start"}\n' > "$sv_state/log.jsonl"
i=0
while (( i < 4 )); do
  d="$(printf '%s/cycles/20260301T%06dZ-%d' "$sv_state" "$i" "$i")"
  mkdir -p "$d"
  printf '{"type":"system"}\n' > "$d/coordinator.stream.jsonl"
  i=$(( i + 1 ))
done
out="$(sync_as "$sv_home" active push STATE_SYNC_LOCAL_RETAINED=10 STATE_SYNC_STREAMS_RETAINED=auto)"
assert_eq "a word in STATE_SYNC_STREAMS_RETAINED no longer ends the push" "0" "$?"
assert_contains "…it is reported" \
  "WARNING: STATE_SYNC_STREAMS_RETAINED='auto' is not a positive integer — ignoring it; state_local_streams_retained (" "$out"
assert_eq "…and the configured count governs, so the oldest stream is still there" "1" \
  "$(test -f "$sv_state/cycles/20260301T000000Z-0/coordinator.stream.jsonl" && echo 1 || echo 0)"
out="$(sync_as "$sv_home" active push STATE_SYNC_LOCAL_RETAINED=10 STATE_SYNC_STREAMS_RETAINED=08)"
assert_eq "a leading zero (08) is refused rather than read as a broken octal" "0" "$?"
assert_contains "…and reported" "STATE_SYNC_STREAMS_RETAINED='08' is not a positive integer" "$out"
assert_eq "…leaving every stream in place rather than collapsing the count to 1" "1" \
  "$(test -f "$sv_state/cycles/20260301T000000Z-0/coordinator.stream.jsonl" && echo 1 || echo 0)"
out="$(sync_as "$sv_home" active push STATE_SYNC_LOCAL_RETAINED=10 STATE_SYNC_STREAMS_RETAINED=2)"
assert_eq "a positive integer still applies as before" "0" "$?"
assert_lacks "…without a warning" "not a positive integer" "$out"
assert_eq "…pruning to the newest two" "0" \
  "$(test -e "$sv_state/cycles/20260301T000001Z-1/coordinator.stream.jsonl" && echo 1 || echo 0)"

# --- Disk-pressure prune of the derived files (agent-ops#1678) ----------------
# The count-based retention above is sized by the schedule, never by free
# space (requirement 1d) — on 2026-09-18 that let 200 retained fleet-log
# snapshots at 45 MB apiece fill the host before either node ever pruned one
# of them. `min_free_workspace_bytes` is state-sync's own backstop:
# once `state_dir` reads below it, `push` strips derived files further than
# `state_local_streams_retained` would alone, oldest cycle first, stopping the
# moment it reads clear again (or at the newest cycle, whichever comes
# first). Two nodes, same four-cycle fixture, differing only in the free-KB
# figure `STATE_SYNC_FREE_KB` injects: one node never crosses the floor and
# is pruned exactly as the count-only case above; the other starts below it
# and is stripped down past the count to the newest cycle alone — the "more
# than the newest cycle's derived files present" case the acceptance
# criteria ask for.
dp_setup() {  # dp_setup <home> -> populates 4 cycle/review dirs with derived files
  local home="$1" state i d r
  state="$home/.local/state/poetic-agents"
  printf '{"ts":"2026-07-22T00:00:00Z","event":"cycle-start"}\n' > "$state/log.jsonl"
  i=0
  while (( i < 4 )); do
    d="$(printf '%s/cycles/20260401T%06dZ-%d' "$state" "$i" "$i")"
    mkdir -p "$d"
    printf 'filler\n' > "$d/coordinator.out"
    printf '{"type":"system"}\n' > "$d/coordinator.stream.jsonl"
    printf '{"type":"union"}\n' > "$d/.fleet-log.jsonl"
    r="$(printf '%s/reviews/20260401T%06dZ-%d' "$state" "$i" "$i")"
    mkdir -p "$r"
    printf 'filler\n' > "$r/review.out"
    printf '{"type":"system"}\n' > "$r/reviewer.stream.jsonl"
    printf '{"type":"union"}\n' > "$r/.fleet-log.jsonl"
    i=$(( i + 1 ))
  done
}

# Both the floor and the free-KB reading are test doubles here
# (STATE_SYNC_MIN_FREE_WORKSPACE_BYTES, STATE_SYNC_FREE_KB) — neither is a
# real df read nor config.json's own shipped 2 GiB default, so the "low"/"ok"
# cases below are exact regardless of what either happens to be configured.
#
# Comfortably clear of the floor, so this case exercises the count-based
# prune (streams_retained=3, cycle 0 only) with the pressure check present
# but never tripping.
dp_ok_home="$(new_node disk-pressure-ok-node)"
dp_ok_state="$dp_ok_home/.local/state/poetic-agents"
dp_setup "$dp_ok_home"
out="$(sync_as "$dp_ok_home" active push STATE_SYNC_LOCAL_RETAINED=10 \
  STATE_SYNC_STREAMS_RETAINED=3 STATE_SYNC_MIN_FREE_WORKSPACE_BYTES=1000000 \
  STATE_SYNC_FREE_KB=1000000)"
assert_eq "the clear-of-the-floor push exits 0" "0" "$?"
assert_contains "the ordinary count-based prune still runs" "pruned 2 derived file(s) from cycles" "$out"
assert_lacks "…and the pressure prune never engages" "under disk pressure" "$out"
assert_eq "cycles 1-3 keep their streams when the floor is never crossed" "1" \
  "$(test -f "$dp_ok_state/cycles/20260401T000001Z-1/coordinator.stream.jsonl" && echo 1 || echo 0)"

# Below the floor throughout — STATE_SYNC_FREE_KB is a fixed test double, not
# a real meter that falls as files come off — so the pressure loop runs to
# its other stop condition, the newest-cycle floor, rather than to recovery.
dp_low_home="$(new_node disk-pressure-low-node)"
dp_low_state="$dp_low_home/.local/state/poetic-agents"
dp_setup "$dp_low_home"
out="$(sync_as "$dp_low_home" active push STATE_SYNC_LOCAL_RETAINED=10 \
  STATE_SYNC_STREAMS_RETAINED=3 STATE_SYNC_MIN_FREE_WORKSPACE_BYTES=1000000 \
  STATE_SYNC_FREE_KB=1)"
assert_eq "the below-the-floor push exits 0" "0" "$?"
assert_contains "the ordinary count-based prune still runs first" "pruned 2 derived file(s) from cycles" "$out"
assert_contains "the pressure prune strips past what the count alone kept" \
  "pruned 4 derived file(s) from cycles under disk pressure" "$out"
assert_contains "…reviews are pruned under pressure the same way" \
  "pruned 4 derived file(s) from reviews under disk pressure" "$out"
assert_eq "cycle 1's derived files are gone under pressure, though the count alone would have kept them" "0" \
  "$(test -e "$dp_low_state/cycles/20260401T000001Z-1/coordinator.stream.jsonl" && echo 1 || echo 0)"
assert_eq "cycle 2's derived files are gone under pressure too" "0" \
  "$(test -e "$dp_low_state/cycles/20260401T000002Z-2/.fleet-log.jsonl" && echo 1 || echo 0)"
assert_eq "only the newest cycle keeps its derived files under sustained pressure" "1" \
  "$(test -f "$dp_low_state/cycles/20260401T000003Z-3/coordinator.stream.jsonl" && echo 1 || echo 0)"
assert_eq "…its fleet-log snapshot too — the running cycle's own gates still read it" "1" \
  "$(test -f "$dp_low_state/cycles/20260401T000003Z-3/.fleet-log.jsonl" && echo 1 || echo 0)"
assert_eq "no cycle directory itself is removed by the pressure prune, only the derived files inside them" "4" \
  "$(find "$dp_low_state/cycles" -mindepth 1 -maxdepth 1 -type d | wc -l)"
assert_eq "…and every record's own output survives" "1" \
  "$(test -f "$dp_low_state/cycles/20260401T000001Z-1/coordinator.out" && echo 1 || echo 0)"

# A `0` floor is "off", the same as 2.0c's own pre-clone gate (disk_space_
# verdict's own contract): zero free KB injected alongside it must still
# prune nothing beyond the ordinary count-based retention.
dp_off_home="$(new_node disk-pressure-off-node)"
dp_off_state="$dp_off_home/.local/state/poetic-agents"
dp_setup "$dp_off_home"
out="$(sync_as "$dp_off_home" active push STATE_SYNC_LOCAL_RETAINED=10 \
  STATE_SYNC_STREAMS_RETAINED=3 STATE_SYNC_MIN_FREE_WORKSPACE_BYTES=0 \
  STATE_SYNC_FREE_KB=0)"
assert_eq "the floor-off push still exits 0" "0" "$?"
assert_contains "…and still runs the ordinary count-based prune" "pruned 2 derived file(s) from cycles" "$out"
assert_lacks "…with the pressure prune off regardless of free-KB" "under disk pressure" "$out"
assert_eq "cycles 1-3 keep their streams with the floor off" "1" \
  "$(test -f "$dp_off_state/cycles/20260401T000001Z-1/coordinator.stream.jsonl" && echo 1 || echo 0)"

# A non-numeric min_free_workspace_bytes read from config.json itself — a
# hand-edited "2GiB" rather than a schema-valid number — must not crash the
# `(( min_free_workspace_bytes > 0 ))` arithmetic test in
# prune_derived_under_pressure under `set -e` (agent-ops#1729). The read at
# scripts/state-sync.sh:141 normalises a non-numeric value to 0, the same
# "floor off" disk_space_verdict already tolerates, so this behaves exactly
# like the floor-off case above. Only config.json (not the
# STATE_SYNC_MIN_FREE_WORKSPACE_BYTES override, already exercised above) can
# carry a non-numeric value at all, so this mutates the real, shared
# config.json for the one call and restores it immediately after.
dp_nonnumeric_home="$(new_node disk-pressure-nonnumeric-node)"
dp_nonnumeric_state="$dp_nonnumeric_home/.local/state/poetic-agents"
dp_setup "$dp_nonnumeric_home"
config_backup="$tmp_dir/config.json.bak"
cp "$SCRIPT_DIR/config.json" "$config_backup"
jq '.min_free_workspace_bytes = "2GiB"' "$config_backup" > "$SCRIPT_DIR/config.json"
out="$(env HOME="$dp_nonnumeric_home" AGENT_OPS_ROLE=active \
  NODE_NAME="$(basename "$dp_nonnumeric_home")" STATE_SYNC_REMOTE="$remote" \
  STATE_SYNC_LOCAL_RETAINED=10 STATE_SYNC_STREAMS_RETAINED=3 \
  STATE_SYNC_MIN_FREE_WORKSPACE_BYTES= STATE_SYNC_FREE_KB=1 "$SYNC" push 2>&1)"
rc=$?
cp "$config_backup" "$SCRIPT_DIR/config.json"
assert_eq "a non-numeric config-sourced floor doesn't crash the push" "0" "$rc"
assert_lacks "…with no arithmetic error reaching stderr" "value too great for base" "$out"
assert_contains "…and the ordinary count-based prune still runs" "pruned 2 derived file(s) from cycles" "$out"
assert_lacks "…with the pressure prune treated as off (non-numeric floor -> 0)" "under disk pressure" "$out"
assert_eq "cycles 1-3 keep their streams with a non-numeric floor" "1" \
  "$(test -f "$dp_nonnumeric_state/cycles/20260401T000001Z-1/coordinator.stream.jsonl" && echo 1 || echo 0)"

# A derived file already in the mirror from before its exclusion existed is
# deleted from it, not merely left behind: `--delete-excluded` is what makes
# the rules retroactive, and without it every node's branch would keep whatever
# it had published up to the day this landed. For `.fleet-log.jsonl` that is
# not a hypothetical tail: at agent-ops#763 every copy on every branch predated
# the rule, so the retroactive half is the entire reclamation.
git clone --quiet --branch nodes/active-node "$remote" "$tmp_dir/legacy"
mkdir -p "$tmp_dir/legacy/cycles/20260720T010000Z-1"
printf '{"type":"system"}\n' > "$tmp_dir/legacy/cycles/20260720T010000Z-1/legacy.stream.jsonl"
printf '{"type":"union"}\n' > "$tmp_dir/legacy/cycles/20260720T010000Z-1/.fleet-log.jsonl"
git -C "$tmp_dir/legacy" add -A >/dev/null 2>&1
git -C "$tmp_dir/legacy" commit --quiet -m "state: derived files published before the exclusions" >/dev/null 2>&1
git -C "$tmp_dir/legacy" push --quiet origin HEAD:nodes/active-node >/dev/null 2>&1
sync_as "$active_home" active push >/dev/null
assert_eq "the legacy-derived push exits 0" "0" "$?"
rm -rf "$tmp_dir/pushed-again"
git clone --quiet --branch nodes/active-node "$remote" "$tmp_dir/pushed-again"
assert_eq "a stream already in the mirror is deleted from it" "0" \
  "$(test -e "$tmp_dir/pushed-again/cycles/20260720T010000Z-1/legacy.stream.jsonl" && echo 1 || echo 0)"
assert_eq "a snapshot already in the mirror is deleted from it" "0" \
  "$(test -e "$tmp_dir/pushed-again/cycles/20260720T010000Z-1/.fleet-log.jsonl" && echo 1 || echo 0)"

# ==============================================================================
# refusal — no push without a scheduler marker inside a container
# (agent-ops#2421, agent-ops#2449)
# ==============================================================================
# A fake sentinel rather than the real /.dockerenv: this test must pass
# identically whether or not the host running it is itself a container.
refuse_sentinel="$tmp_dir/fake-dockerenv"
: > "$refuse_sentinel"
refuse_remote="$tmp_dir/refuse-remote.git"
git init --quiet --bare "$refuse_remote"
refuse_home="$(new_node refuse-node)"
refuse_out="$(env -u AGENT_OPS_SCHEDULER_RUN -u NODE_NAME HOME="$refuse_home" AGENT_OPS_ROLE=active \
  STATE_SYNC_REMOTE="$refuse_remote" STATE_SYNC_CONTAINER_SENTINEL="$refuse_sentinel" \
  "$SYNC" push 2>&1)"
assert_eq "a push with no scheduler marker inside a container refuses" "1" "$?"
assert_contains "...with a warning naming the scheduler" "not invoked by the scheduler" "$refuse_out"
assert_eq "...and publishes no branch at all, not even under the hostname" "" \
  "$(git -C "$refuse_remote" for-each-ref --format='%(refname)' refs/heads 2>/dev/null)"
assert_eq "...and never starts the mirror that a real push would have built" "0" \
  "$(test -e "$refuse_home/.cache/poetic-agents/workspaces/.agent-ops-state" && echo 1 || echo 0)"

# The neighbouring shape agent-ops#2449 closes: a `docker exec` into a live
# node container inherits NODE_NAME from compose.yaml, so the refusal must
# not key on NODE_NAME at all — it still fires with NODE_NAME set, exactly
# as that live container's own exec session would see it, so long as the
# scheduler's own marker is absent.
live_out="$(env -u AGENT_OPS_SCHEDULER_RUN HOME="$refuse_home" AGENT_OPS_ROLE=active \
  NODE_NAME=poetic-2 STATE_SYNC_REMOTE="$refuse_remote" \
  STATE_SYNC_CONTAINER_SENTINEL="$refuse_sentinel" \
  "$SYNC" push 2>&1)"
assert_eq "a push with NODE_NAME set but no scheduler marker inside a container still refuses" "1" "$?"
assert_contains "...with the same warning" "not invoked by the scheduler" "$live_out"
assert_eq "...and still publishes no branch at all" "" \
  "$(git -C "$refuse_remote" for-each-ref --format='%(refname)' refs/heads 2>/dev/null)"

# Inside a container, the real scheduler's own marker is what unblocks the
# push — not NODE_NAME, which the live-container shape above shows is no
# longer part of the condition at all.
scheduler_home="$(new_node scheduler-node)"
env AGENT_OPS_SCHEDULER_RUN=1 HOME="$scheduler_home" AGENT_OPS_ROLE=active \
  NODE_NAME=poetic-2 STATE_SYNC_REMOTE="$refuse_remote" \
  STATE_SYNC_CONTAINER_SENTINEL="$refuse_sentinel" \
  "$SYNC" push >/dev/null 2>&1
assert_eq "inside a container, a push with the scheduler marker set wins" "0" "$?"
assert_contains "...and publishes the node's own branch" "refs/heads/nodes/poetic-2" \
  "$(git -C "$refuse_remote" for-each-ref --format='%(refname)' refs/heads 2>/dev/null)"

# ==============================================================================
# mirror integrity — a corrupted mirror is discarded and rebuilt, never
# repaired or silently trusted (#604)
# ==============================================================================
# The fault this reproduces: an unclean shutdown leaves a loose object
# truncated to zero bytes (the field evidence behind #604 — ockham-container
# from 2026-08-08, ockham-2 on 2026-08-24, four empty objects each time), and
# `mirror_init` used to treat `.git/` existing as the whole check.
mi_home="$(new_node mirror-integrity-node)"
mi_state="$mi_home/.local/state/poetic-agents"
mi_mirror="$mi_home/.cache/poetic-agents/workspaces/.agent-ops-state"
printf '{"ts":"2026-08-25T00:00:00Z","event":"cycle-start"}\n' > "$mi_state/log.jsonl"

find_head_object() {  # find_head_object <mirror-dir> -> path of the loose
  # object holding the mirror's own HEAD commit — always reachable, unlike
  # an arbitrary loose object, some of which are amend-orphaned history that
  # `git fsck --connectivity-only` never walks.
  local mirror="$1" sha
  sha="$(git -C "$mirror" rev-parse HEAD 2>/dev/null)" || return 1
  printf '%s/.git/objects/%s/%s\n' "$mirror" "${sha:0:2}" "${sha:2}"
}

truncate_object() {  # truncate_object <path> — git writes loose objects
  # read-only, so the write needs its own permission first.
  chmod u+w "$1" && : > "$1"
}

# A brand-new mirror's first-ever init has nothing to have failed, so it must
# never be reported as a rebuild — otherwise every node's first-ever push
# would report self-healing that never happened.
out="$(sync_as "$mi_home" active push)"
assert_eq "the first-ever push on a fresh mirror exits 0" "0" "$?"
mi_pushed_1="$tmp_dir/mi-pushed-1"
git clone --quiet --branch nodes/mirror-integrity-node "$remote" "$mi_pushed_1"
assert_eq "a fresh mirror's first push reports no rebuild" "null" \
  "$(jq -c '.mirror' "$mi_pushed_1/heartbeat.json" 2>/dev/null)"

# Truncate a loose object the way the unclean shutdown did.
corrupt_1="$(find_head_object "$mi_mirror")"
assert_eq "the HEAD commit is a loose object to corrupt" "1" "$([[ -f "$corrupt_1" ]] && echo 1 || echo 0)"
truncate_object "$corrupt_1"
assert_eq "the mirror now fails its own connectivity check" "1" \
  "$(git -C "$mi_mirror" fsck --connectivity-only >/dev/null 2>&1 && echo 0 || echo 1)"

# New content, so the next push has to actually reach the remote with the
# right content — not merely that the check fired.
printf '{"ts":"2026-08-25T00:05:00Z","event":"cycle-end"}\n' >> "$mi_state/log.jsonl"
out="$(sync_as "$mi_home" active push)"
assert_eq "the push over a corrupted mirror still exits 0" "0" "$?"
assert_contains "it reports discarding and rebuilding the mirror" \
  "failed its integrity check" "$out"

mi_pushed_2="$tmp_dir/mi-pushed-2"
git clone --quiet --branch nodes/mirror-integrity-node "$remote" "$mi_pushed_2"
assert_eq "the rebuilt push publishes the node's current log content" "1" \
  "$(grep -c 'cycle-end' "$mi_pushed_2/log.jsonl")"
assert_eq "the heartbeat records the rebuild" "rebuilt" \
  "$(jq -r '.mirror.status' "$mi_pushed_2/heartbeat.json" 2>/dev/null)"
assert_eq "as the first rebuild this node has ever needed" "1" \
  "$(jq -r '.mirror.count' "$mi_pushed_2/heartbeat.json" 2>/dev/null)"
assert_eq "the branch is still a single rolling commit after the rebuild" "1" \
  "$(git -C "$mi_pushed_2" rev-list --count nodes/mirror-integrity-node)"

# A second, independent corruption is a *repeat* rebuild, and the record
# under state_dir — which outlives the mirror it describes — is what makes
# that a visible fact rather than one more indistinguishable line.
corrupt_2="$(find_head_object "$mi_mirror")"
assert_eq "the HEAD commit is a loose object a second time" "1" "$([[ -f "$corrupt_2" ]] && echo 1 || echo 0)"
truncate_object "$corrupt_2"
out="$(sync_as "$mi_home" active push)"
assert_eq "the second corrupted push exits 0" "0" "$?"
mi_pushed_3="$tmp_dir/mi-pushed-3"
git clone --quiet --branch nodes/mirror-integrity-node "$remote" "$mi_pushed_3"
assert_eq "a repeat rebuild bumps the count rather than reading like the first" "2" \
  "$(jq -r '.mirror.count' "$mi_pushed_3/heartbeat.json" 2>/dev/null)"

# `mirror_init` sits ahead of both do_push and do_fetch (requirement 2.5), so
# a fetch hitting the same corrupted mirror must rebuild it too — proven here
# by a third corruption discovered through `fetch` instead of `push`, with
# the following push (which is what actually reads the durable record) then
# showing the count has moved again.
corrupt_3="$(find_head_object "$mi_mirror")"
assert_eq "the HEAD commit is a loose object a third time" "1" "$([[ -f "$corrupt_3" ]] && echo 1 || echo 0)"
truncate_object "$corrupt_3"
out="$(sync_as "$mi_home" active fetch)"
assert_eq "a fetch over a corrupted mirror still exits 0" "0" "$?"
assert_contains "the fetch itself reports discarding and rebuilding the mirror" \
  "failed its integrity check" "$out"
out="$(sync_as "$mi_home" active push)"
assert_eq "the push after the fetch-triggered rebuild exits 0" "0" "$?"
mi_pushed_4="$tmp_dir/mi-pushed-4"
git clone --quiet --branch nodes/mirror-integrity-node "$remote" "$mi_pushed_4"
assert_eq "a rebuild triggered by fetch counts the same as one triggered by push" "3" \
  "$(jq -r '.mirror.count' "$mi_pushed_4/heartbeat.json" 2>/dev/null)"

# A non-empty gc.log is a failed check in its own right — #604's second
# clause. It is git's record that its last gc failed and will not be retried,
# and on 2026-09-14/15 both workstation mirrors carried one (a `pack-objects`
# the kernel had OOM-killed) over a store fsck called clean: 24,000–27,000
# valid loose objects that nothing would ever pack again.
printf 'error: pack-objects died of signal 9\nfatal: failed to run repack\n' \
  > "$mi_mirror/.git/gc.log"
assert_eq "the mirror with a gc.log still passes fsck (the objects are valid)" "0" \
  "$(git -C "$mi_mirror" fsck --connectivity-only >/dev/null 2>&1 && echo 0 || echo 1)"
out="$(sync_as "$mi_home" active push)"
assert_eq "a push over a mirror carrying a gc.log exits 0" "0" "$?"
assert_contains "a non-empty gc.log fails the integrity check on its own" \
  "failed its integrity check" "$out"
assert_eq "the rebuilt mirror carries no gc.log" "0" \
  "$(test -e "$mi_mirror/.git/gc.log" && echo 1 || echo 0)"
mi_pushed_5="$tmp_dir/mi-pushed-5"
git clone --quiet --branch nodes/mirror-integrity-node "$remote" "$mi_pushed_5"
assert_eq "a gc.log rebuild is recorded like a corruption rebuild" "4" \
  "$(jq -r '.mirror.count' "$mi_pushed_5/heartbeat.json" 2>/dev/null)"

# ==============================================================================
# mirror object store — bounded by configuration, so the mirror's own gc is
# never again the thing that fails (2026-09-15; lib/mirror-integrity.sh's
# header has the mechanism)
# ==============================================================================
# Every push amends one rolling commit and force-pushes it, orphaning the
# previous snapshot. Left to git's defaults the reflog kept every orphan for
# thirty days and `gc --auto` then handed the month's pile to a `pack-objects`
# with one thread per CPU, inside a 1536m scheduler — which the kernel killed,
# leaving a gc.log that stopped every later gc. The remedy is configuration
# `mirror_init` applies on every run, so the assertions here are on the
# mirror the section above has been pushing through.
while read -r key value; do
  [[ -n "$key" ]] || continue
  assert_eq "mirror_init sets $key" "$value" \
    "$(git -C "$mi_mirror" config --local --get "$key" 2>/dev/null)"
done < <(mirror_store_config)
assert_eq "the mirror keeps no reflog files" "0" \
  "$(test -e "$mi_mirror/.git/logs" && echo 1 || echo 0)"

# A mirror that predates the configuration carries reflog files, and with
# core.logAllRefUpdates=false git still appends to any that exist — which is
# exactly how a hand compaction on 2026-09-15 left the pile regrowing. So
# the files themselves must go, not merely be expired.
mkdir -p "$mi_mirror/.git/logs/refs/heads"
printf '0000000000000000000000000000000000000000 %s x <x> 0 +0000\tstale\n' \
  "$(git -C "$mi_mirror" rev-parse HEAD)" > "$mi_mirror/.git/logs/HEAD"
out="$(sync_as "$mi_home" active push)"
assert_eq "a push over a mirror with old reflog files exits 0" "0" "$?"
assert_eq "…and removes them" "0" \
  "$(test -e "$mi_mirror/.git/logs" && echo 1 || echo 0)"

# The bound itself. `gc --auto`'s loose-object trigger estimates the count
# from the `objects/17/` bucket alone (one object there stands for 256), so
# it is forced here by planting two blobs whose ids begin with `17` — the
# contents below were found by search and are asserted before use — with the
# threshold lowered to 1 through git's environment-config channel, which
# reaches every git process state-sync.sh runs without touching the mirror's
# own config. The estimate needs *more than* threshold/256 objects in the
# bucket, hence two. The shape this pins is the one lib/mirror-integrity.sh's
# header describes: the gc a loose trigger runs is incremental and, because
# the mirror's remote-tracking ref still names the snapshot the amend has
# just superseded, packs that one snapshot; the push after it consolidates
# (gc.autoPackLimit 1) and drops what the push before made garbage. So the
# store settles at one pack holding the current snapshot and at most the one
# before it — never a reflog's month of them.
gc_home="$(new_node gc-bound-node)"
gc_state="$gc_home/.local/state/poetic-agents"
gc_mirror="$gc_home/.cache/poetic-agents/workspaces/.agent-ops-state"
gc_env=(GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=gc.auto GIT_CONFIG_VALUE_0=1)
gc_loose()       { git -C "$gc_mirror" count-objects -v | awk '/^count:/{print $2}'; }
gc_packs()       { git -C "$gc_mirror" count-objects -v | awk '/^packs:/{print $2}'; }
gc_in_pack()     { git -C "$gc_mirror" count-objects -v | awk '/^in-pack:/{print $2}'; }
gc_unreachable() { git -C "$gc_mirror" fsck --unreachable --no-progress 2>/dev/null | grep -c '^unreachable' || true; }
# Two pushes with changing content first, each amend orphaning the snapshot
# before it, and no gc yet — nothing has landed in the sampled bucket.
printf '{"ts":"2026-09-15T00:00:00Z","event":"cycle-start"}\n' > "$gc_state/log.jsonl"
out="$(sync_as "$gc_home" active push "${gc_env[@]}")"
assert_eq "the first push on the gc-bound node exits 0" "0" "$?"
gc_first="$(git -C "$gc_mirror" rev-parse HEAD)"
printf '{"ts":"2026-09-15T00:05:00Z","event":"cycle-end"}\n' >> "$gc_state/log.jsonl"
out="$(sync_as "$gc_home" active push "${gc_env[@]}")"
assert_eq "the second push exits 0" "0" "$?"
assert_eq "before any gc the orphaned snapshot's objects are still loose" "1" "$(( $(gc_loose) > 0 ))"
assert_eq "…and no reflog holds them reachable" "1" "$(( $(gc_unreachable) > 0 ))"
# The third push plants the bucket, so the commit that amends in this
# content triggers the gc — over a store now holding two orphaned snapshots.
printf 'seed-553' > "$gc_state/bucket-a"
printf 'seed-1537' > "$gc_state/bucket-b"
assert_eq "the two planted blobs hash into git's sampled bucket" "17 17" \
  "$(for f in bucket-a bucket-b; do git hash-object "$gc_state/$f" | cut -c1-2; done | tr '\n' ' ' | sed 's/ $//')"
printf '{"ts":"2026-09-15T00:10:00Z","event":"cycle-start"}\n' >> "$gc_state/log.jsonl"
gc_before_third="$(git -C "$gc_mirror" rev-parse HEAD)"
out="$(sync_as "$gc_home" active push "${gc_env[@]}")"
assert_eq "the third push exits 0" "0" "$?"
assert_eq "the gc it triggered ran in the foreground: no loose object is left" "0" "$(gc_loose)"
assert_eq "…into one pack" "1" "$(gc_packs)"
assert_eq "…the first snapshot, orphaned two pushes ago, pruned outright rather than kept for two weeks" "1" \
  "$(git -C "$gc_mirror" cat-file -e "$gc_first" 2>/dev/null && echo 0 || echo 1)"
assert_eq "…and only the snapshot this very push superseded still packed" "" \
  "$(comm -23 <(git -C "$gc_mirror" fsck --unreachable --no-progress 2>/dev/null | awk '{print $3}' | sort) \
              <(git -C "$gc_mirror" rev-list --objects "$gc_before_third" | awk '{print $1}' | sort))"
assert_eq "…with no gc.log written, so the next auto-gc is not declined" "0" \
  "$(test -e "$gc_mirror/.git/gc.log" && echo 1 || echo 0)"
# A fourth push with new content, no trigger: its predecessor becomes garbage
# in the pack. A fifth forces another incremental gc (a second pack); the
# sixth is what consolidates — the depth-1 fetch that opens it runs its own
# auto-maintenance, finds the pack count over the limit and repacks with
# `-a`, before the amend writes the sixth snapshot — and what remains is one
# pack of the fifth snapshot and the ones it reaches, the sixth snapshot
# loose until the next incremental gc, and no garbage older than the fifth.
printf '{"ts":"2026-09-15T00:15:00Z","event":"cycle-end"}\n' >> "$gc_state/log.jsonl"
out="$(sync_as "$gc_home" active push "${gc_env[@]}")"
assert_eq "the fourth push exits 0" "0" "$?"
printf 'seed-1691' > "$gc_state/bucket-c"
printf 'seed-2166' > "$gc_state/bucket-d"
assert_eq "the second planted pair hashes into the bucket too" "17 17" \
  "$(for f in bucket-c bucket-d; do git hash-object "$gc_state/$f" | cut -c1-2; done | tr '\n' ' ' | sed 's/ $//')"
printf '{"ts":"2026-09-15T00:20:00Z","event":"cycle-start"}\n' >> "$gc_state/log.jsonl"
out="$(sync_as "$gc_home" active push "${gc_env[@]}")"
assert_eq "the fifth push exits 0" "0" "$?"
assert_eq "the second incremental gc leaves a second pack" "2" "$(gc_packs)"
printf '{"ts":"2026-09-15T00:25:00Z","event":"cycle-end"}\n' >> "$gc_state/log.jsonl"
gc_before_sixth="$(git -C "$gc_mirror" rev-parse HEAD)"
out="$(sync_as "$gc_home" active push "${gc_env[@]}")"
assert_eq "the sixth push exits 0" "0" "$?"
assert_eq "the push after an incremental gc consolidates to one pack" "1" "$(gc_packs)"
assert_eq "…every loose object being the current snapshot's own, none of it garbage" "" \
  "$(comm -23 <(find "$gc_mirror/.git/objects" -type f -path '*/??/*' | sed -E 's#.*/objects/(..)/(.*)#\1\2#' | sort) \
              <(git -C "$gc_mirror" rev-list --objects HEAD | awk '{print $1}' | sort))"
assert_eq "…holding the current snapshot and at most the one before it" "1" \
  "$(( $(gc_in_pack) <= $(git -C "$gc_mirror" rev-list --objects --all | wc -l) \
                        + $(git -C "$gc_mirror" rev-list --objects "$gc_before_sixth" | wc -l) ))"
assert_eq "…every unreachable object belonging to that one superseded snapshot" "" \
  "$(comm -23 <(git -C "$gc_mirror" fsck --unreachable --no-progress 2>/dev/null | awk '{print $3}' | sort) \
              <(git -C "$gc_mirror" rev-list --objects "$gc_before_sixth" | awk '{print $1}' | sort))"
assert_eq "…and still no gc.log" "0" "$(test -e "$gc_mirror/.git/gc.log" && echo 1 || echo 0)"
gc_pushed="$tmp_dir/gc-pushed"
git clone --quiet --branch nodes/gc-bound-node "$remote" "$gc_pushed"
assert_eq "the branch is still one rolling commit" "1" \
  "$(git -C "$gc_pushed" rev-list --count nodes/gc-bound-node)"
assert_eq "…carrying the node's current log content" "6" \
  "$(grep -c . "$gc_pushed/log.jsonl")"
assert_eq "…and nothing reported a rebuild — this was a gc, not a discard" "null" \
  "$(jq -c '.mirror' "$gc_pushed/heartbeat.json" 2>/dev/null)"

# ==============================================================================
# the mirror's own index.lock — an orphan is cleared, a live one is not, and
# a push that fails says so (agent-ops#1377)
# ==============================================================================
# The fault this reproduces: a git that died mid-write left `.git/index.lock`
# behind, and every later push failed at the first index write while its own
# progress lines kept printing — 27 hours on poetic-1 (2026-09-09 to -11),
# three days on poetic-2 (2026-09-13 to -15), and nothing on either node
# named it.
il_home="$(new_node index-lock-node)"
il_state="$il_home/.local/state/poetic-agents"
il_mirror="$il_home/.cache/poetic-agents/workspaces/.agent-ops-state"
il_push_s="$(config_defaults "$SCRIPT_DIR/config.json" "$SCRIPT_DIR/config.schema.json" \
  | jq -r '.schedule.state_sync_push_minutes * 60 | floor')"
printf '{"ts":"2026-09-13T01:40:00Z","event":"cycle-start"}\n' > "$il_state/log.jsonl"
out="$(sync_as "$il_home" active push)"
assert_eq "the index-lock node's first push exits 0" "0" "$?"

# A fresh lock — younger than one push interval — may belong to a live git,
# and is left alone. The push then fails at the write that needs it, and
# that failure is now a named event rather than a silent non-zero exit.
: > "$il_mirror/.git/index.lock"
printf '{"ts":"2026-09-13T01:45:00Z","event":"cycle-end"}\n' >> "$il_state/log.jsonl"
out="$(sync_as "$il_home" active push)"
assert_eq "a push over a fresh index.lock exits non-zero" "1" "$?"
assert_contains "…and says it left the young lock alone" \
  "within one push interval — leaving it" "$out"
assert_contains "…and names the step and git's own fatal line" \
  "push failed at reset — fatal:" "$out"
assert_eq "…and logs a state-sync-push-failed event with that line" "1" \
  "$(jq -c 'select(.event == "state-sync-push-failed" and .step == "reset" and (.detail | startswith("fatal:")))' \
       "$il_state/log.jsonl" | wc -l)"
assert_eq "the fresh lock is still there" "1" "$(test -e "$il_mirror/.git/index.lock" && echo 1 || echo 0)"

# An old lock with a git process working in the mirror is a live lock,
# whatever its age: never removed. The process here is a sleeper wearing
# git's name with the mirror as its working directory — the two facts
# `mirror_git_busy` reads — since a real git cannot be made to hold the
# index lock for the length of a test.
touch -d "@$(( $(date +%s) - il_push_s * 3 ))" "$il_mirror/.git/index.lock"
( cd "$il_mirror" && exec -a git sleep 60 ) &
il_sleeper=$!
sleep 0.2
out="$(sync_as "$il_home" active push)"
assert_eq "a push over an old lock with a git process in the mirror exits non-zero" "1" "$?"
assert_contains "…and says why the lock was left" \
  "a git process is working in the mirror — leaving it" "$out"
assert_eq "the lock a live process may hold is never removed" "1" \
  "$(test -e "$il_mirror/.git/index.lock" && echo 1 || echo 0)"
kill "$il_sleeper" 2>/dev/null; wait "$il_sleeper" 2>/dev/null

# The same old lock with no git process alive is the orphan: cleared, logged
# with its age, and the push completes with the node's current content.
out="$(sync_as "$il_home" active push)"
assert_eq "a push over an orphaned index.lock exits 0" "0" "$?"
assert_contains "…and reports clearing it" "cleared an orphaned index.lock" "$out"
assert_eq "…the lock is gone" "0" "$(test -e "$il_mirror/.git/index.lock" && echo 1 || echo 0)"
assert_eq "…a state-sync-lock-cleared event carries an age past one push interval" "1" \
  "$(jq -c --argjson p "$il_push_s" 'select(.event == "state-sync-lock-cleared" and .age_s > $p)' \
       "$il_state/log.jsonl" | wc -l)"
assert_eq "…the event names the node" "index-lock-node" \
  "$(jq -r 'select(.event == "state-sync-lock-cleared") | .node' "$il_state/log.jsonl" | tail -1)"
assert_eq "…with a null cycle, since no cycle wrote it" "null" \
  "$(jq -c 'select(.event == "state-sync-lock-cleared") | .cycle' "$il_state/log.jsonl" | tail -1)"
il_pushed="$tmp_dir/il-pushed"
git clone --quiet --branch nodes/index-lock-node "$remote" "$il_pushed"
assert_eq "…and the branch carries the content the failed pushes could not publish" "1" \
  "$(grep -c 'cycle-end' "$il_pushed/log.jsonl")"
assert_eq "…including both events, which replicate like any other" "2" \
  "$(jq -r 'select(.event == "state-sync-push-failed" or .event == "state-sync-lock-cleared") | .event' \
       "$il_pushed/log.jsonl" | sort -u | wc -l)"

# ==============================================================================
# fetch — an orphaned shallow.lock does not wedge it either (agent-ops#2265)
# ==============================================================================
# The fault this reproduces: both of this script's fetches take `--depth 1`,
# which holds `.git/shallow.lock` rather than `index.lock`, and nothing
# cleared it — a killed fetch wedged ockham-2's peer view for twelve hours on
# 2026-10-08, and for days on two later occurrences, because `do_fetch` never
# called the (then index.lock-only) clearer at all.
sl_home="$(new_node shallow-lock-node)"
sl_state="$sl_home/.local/state/poetic-agents"
sl_mirror="$sl_home/.cache/poetic-agents/workspaces/.agent-ops-state"
printf '{"ts":"2026-11-11T19:40:00Z","event":"cycle-start"}\n' > "$sl_state/log.jsonl"
out="$(sync_as "$sl_home" active push)"
assert_eq "the shallow-lock node's first push exits 0" "0" "$?"

# A fresh shallow.lock — younger than one push interval — may belong to a
# live fetch, and is left alone: the real fetch then fails at the write
# that needs it, exactly like a fresh index.lock does for a push.
: > "$sl_mirror/.git/shallow.lock"
out="$(sync_as "$sl_home" active fetch)"
assert_eq "a fetch over a fresh shallow.lock exits non-zero" "1" "$?"
assert_contains "…and says it left the young lock alone" \
  "the mirror's shallow.lock is" "$out"
assert_contains "…within one push interval" \
  "within one push interval — leaving it" "$out"
assert_eq "the fresh lock is still there" "1" \
  "$(test -e "$sl_mirror/.git/shallow.lock" && echo 1 || echo 0)"

# An old shallow.lock with a git process working in the mirror is a live
# lock, whatever its age: never removed, and the fetch fails the same way.
touch -d "@$(( $(date +%s) - il_push_s * 3 ))" "$sl_mirror/.git/shallow.lock"
( cd "$sl_mirror" && exec -a git sleep 60 ) &
sl_sleeper=$!
sleep 0.2
out="$(sync_as "$sl_home" active fetch)"
assert_eq "a fetch over an old shallow.lock with a git process in the mirror exits non-zero" "1" "$?"
assert_contains "…and says why the lock was left" \
  "a git process is working in the mirror — leaving it" "$out"
assert_eq "the lock a live process may hold is never removed" "1" \
  "$(test -e "$sl_mirror/.git/shallow.lock" && echo 1 || echo 0)"
kill "$sl_sleeper" 2>/dev/null; wait "$sl_sleeper" 2>/dev/null

# The same old lock with no git process alive is the orphan: cleared, the
# fetch then succeeds, and the event names the file it cleared.
out="$(sync_as "$sl_home" active fetch)"
assert_eq "a fetch over an orphaned shallow.lock exits 0" "0" "$?"
assert_contains "…and reports clearing it" "cleared an orphaned shallow.lock" "$out"
assert_eq "…the lock is gone" "0" \
  "$(test -e "$sl_mirror/.git/shallow.lock" && echo 1 || echo 0)"
assert_eq "…a state-sync-lock-cleared event names the file" "1" \
  "$(jq -c 'select(.event == "state-sync-lock-cleared" and .file == "shallow.lock")' \
       "$sl_state/log.jsonl" | wc -l)"
assert_eq "…carrying an age past one push interval" "1" \
  "$(jq -c --argjson p "$il_push_s" \
       'select(.event == "state-sync-lock-cleared" and .file == "shallow.lock" and .age_s > $p)' \
       "$sl_state/log.jsonl" | wc -l)"
sl_peers_dir="$(fleet_peers_dir "$sl_home/.cache/poetic-agents/workspaces")"
assert_eq "…and the fetch that followed actually completed, materialising peers" "1" \
  "$(test -d "$sl_peers_dir" && echo 1 || echo 0)"

# ==============================================================================
# fetch — peers materialised whole, pruned when gone
# ==============================================================================
out="$(sync_as "$standby_home" standby fetch)"
assert_eq "fetch exits 0" "0" "$?"
sb_peers="$(fleet_peers_dir "$standby_home/.cache/poetic-agents/workspaces")"
assert_eq "a fetch materialises the peer's log" "1" \
  "$(test -f "$sb_peers/active-node/log.jsonl" && echo 1 || echo 0)"
assert_eq "…and the peer's heartbeat" "active-node" \
  "$(jq -r '.node' "$sb_peers/active-node/heartbeat.json" 2>/dev/null)"
assert_eq "a fetch does not include the node itself" "0" \
  "$(test -e "$sb_peers/standby-node" && echo 1 || echo 0)"
assert_eq "a fetch leaves the node's own state alone" "1" \
  "$(grep -c '2026-07-21' "$sb_state/log.jsonl")"
assert_eq "peers do not carry locks" "0" \
  "$(test -e "$sb_peers/active-node/lock.json" && echo 1 || echo 0)"

# The other direction: the active node holds the standby.
sync_as "$active_home" active fetch >/dev/null
assert_eq "the active node's fetch exits 0" "0" "$?"
a_peers="$(fleet_peers_dir "$active_home/.cache/poetic-agents/workspaces")"
assert_eq "the active node holds its peers too" "1" \
  "$(test -f "$a_peers/standby-node/log.jsonl" && echo 1 || echo 0)"

# ==============================================================================
# fetch — the outbound answer for self (agent-ops#602)
# ==============================================================================
# The fetch above already brought this node's own branch down alongside every
# peer's (`+refs/heads/nodes/*`), so reading it back costs no extra network
# round trip: a node's own freshness must be read from what the shared state
# holds for it, never from its own clock — the read that went missing on
# 2026-08-08.
published_file="$active_home/.local/state/poetic-agents/.state-sync-published.json"
assert_eq "a fetch writes this node's own publication cache" "1" \
  "$(test -f "$published_file" && echo 1 || echo 0)"
remote_hb_ts="$(git -C "$remote" show nodes/active-node:heartbeat.json 2>/dev/null | jq -r '.ts')"
assert_eq "…carrying the ts the remote branch's own heartbeat holds" "$remote_hb_ts" \
  "$(jq -r '.ts' "$published_file" 2>/dev/null)"

# A branch with no heartbeat.json at all (unreachable in practice — every push
# writes one, but the read-back must not crash on it) falls back to the ref's
# own committer date rather than leaving the cache empty. A dedicated remote
# and mirror, never the shared one above: this fixture's own log.jsonl is not
# valid JSON, and letting it leak into the shared remote would poison the
# union read further down in this file for every peer of it.
no_hb_remote="$tmp_dir/no-heartbeat-remote.git"
git init --quiet --bare --initial-branch=main "$no_hb_remote"
worktree="$tmp_dir/no-hb-worktree"
git init --quiet "$worktree"
printf 'no heartbeat here\n' > "$worktree/log.jsonl"
git -C "$worktree" add -A
git -C "$worktree" -c user.name=test -c user.email=test@test \
  commit --quiet -m "state: no-heartbeat-node (no heartbeat.json)"
git -C "$worktree" push --quiet "$no_hb_remote" "HEAD:refs/heads/nodes/no-heartbeat-node"
committer_epoch="$(git -C "$worktree" log -1 --format=%ct)"
no_hb_home="$(new_node no-heartbeat-node)"
env HOME="$no_hb_home" AGENT_OPS_ROLE=standby NODE_NAME=no-heartbeat-node \
  STATE_SYNC_REMOTE="$no_hb_remote" "$SYNC" fetch >/dev/null
assert_eq "the no-heartbeat fetch exits 0" "0" "$?"
no_hb_published="$no_hb_home/.local/state/poetic-agents/.state-sync-published.json"
assert_eq "a branch with no heartbeat.json still writes a publication cache" "1" \
  "$(test -f "$no_hb_published" && echo 1 || echo 0)"
assert_eq "…falling back to the ref's own committer date" "$committer_epoch" \
  "$(date -u -d "$(jq -r '.ts' "$no_hb_published" 2>/dev/null)" +%s 2>/dev/null)"

# A deleted branch is a decommissioned node: its peer copy goes on the next
# fetch.
git -C "$remote" update-ref -d refs/heads/nodes/local-retention-node
sync_as "$standby_home" standby fetch >/dev/null
assert_eq "the branch-pruning fetch exits 0" "0" "$?"
assert_eq "a vanished branch prunes its peer copy" "0" \
  "$(test -e "$sb_peers/local-retention-node" && echo 1 || echo 0)"

# ==============================================================================
# fetch — a real failure is distinguished from the bootstrap no-op (#693)
# ==============================================================================
# A successful fetch marks the peers directory fresh.
marker="$sb_peers/.last-fetch.json"
assert_eq "a successful fetch marks the peers fresh" "true" \
  "$(jq -r '.ok' "$marker" 2>/dev/null)"
# Written whole and renamed into place, so a reader never catches it empty —
# and the write-side temporary is not left behind for one to find.
assert_eq "the marker leaves no half-written temporary behind" "0" \
  "$(test -e "$marker.tmp" && echo 1 || echo 0)"

# The genuine bootstrap case: a state repository with no node branches at all
# (a fresh bare repo, never pushed to) stays a silent no-op — exit 0, no
# marker written, because no fetch has ever actually run against real peer
# data.
bootstrap_remote="$tmp_dir/bootstrap-remote.git"
git init --quiet --bare --initial-branch=main "$bootstrap_remote"
bootstrap_home="$(new_node bootstrap-node)"
bootstrap_peers="$(fleet_peers_dir "$bootstrap_home/.cache/poetic-agents/workspaces")"
out="$(env HOME="$bootstrap_home" AGENT_OPS_ROLE=standby NODE_NAME=bootstrap-node \
  STATE_SYNC_REMOTE="$bootstrap_remote" "$SYNC" fetch 2>&1)"
assert_eq "the bootstrap fetch exits 0" "0" "$?"
assert_contains "the bootstrap fetch names itself as such" \
  "no node branches yet" "$out"
assert_eq "the bootstrap fetch writes no marker" "0" \
  "$(test -e "$bootstrap_peers/.last-fetch.json" && echo 1 || echo 0)"

# A real failure — modelled here as an unreachable remote, standing in for
# dead credentials or a network outage — is not the bootstrap case: it logs
# git's stderr, exits non-zero so the scheduler surfaces it, and marks the
# peers directory stale rather than leaving it silently looking fresh.
unreachable_home="$(new_node unreachable-node)"
unreachable_peers="$(fleet_peers_dir "$unreachable_home/.cache/poetic-agents/workspaces")"
out="$(env HOME="$unreachable_home" AGENT_OPS_ROLE=standby NODE_NAME=unreachable-node \
  STATE_SYNC_REMOTE="$tmp_dir/does-not-exist.git" "$SYNC" fetch 2>&1)"
status=$?
assert_eq "a real fetch failure exits non-zero" "1" "$status"
assert_contains "a real fetch failure is logged, not swallowed" \
  "could not reach the state repository" "$out"
assert_eq "a real fetch failure marks the peers stale" "false" \
  "$(jq -r '.ok' "$unreachable_peers/.last-fetch.json" 2>/dev/null)"

# A peer directory that was fresh and then starts failing is marked stale in
# place — a reader must see the flip, not a directory that still looks fresh
# from the last successful fetch.
was_fresh_home="$active_home"
was_fresh_peers="$a_peers"
sync_as "$was_fresh_home" active fetch >/dev/null
assert_eq "was fresh before the failure" "true" \
  "$(jq -r '.ok' "$was_fresh_peers/.last-fetch.json" 2>/dev/null)"
env HOME="$was_fresh_home" AGENT_OPS_ROLE=active NODE_NAME="$(basename "$was_fresh_home")" \
  STATE_SYNC_REMOTE="$tmp_dir/does-not-exist.git" "$SYNC" fetch >/dev/null 2>&1
assert_eq "a previously fresh peers directory flips to stale on failure" "false" \
  "$(jq -r '.ok' "$was_fresh_peers/.last-fetch.json" 2>/dev/null)"

# ==============================================================================
# the union read (lib/fleet.sh)
# ==============================================================================
union="$(fleet_logs "$sb_state" "$sb_peers" log.jsonl)"
assert_contains "the union carries the node's own events" '2026-07-21' "$union"
assert_contains "the union carries the peer's events" '2026-07-20' "$union"
assert_eq "the union is time-ordered" "1" \
  "$([[ "$(printf '%s\n' "$union" | head -1)" == *2026-07-20T00:00:00Z* ]] && echo 1 || echo 0)"

# ==============================================================================
# the union read takes a damaged line apart before its sort (#2037)
# ==============================================================================
# A peer copy not yet repaired at its source can carry a spliced line — the
# head of a record cut off part-way with the whole of a later record on the
# same line — or a NUL run, and `cat` joins a peer file that lacks its final
# newline onto the next one. Sorted whole, a spliced line sits at its head's
# timestamp, and a record recovered from it afterwards sat there too, ahead
# of older records: the stand-down then read the freeze's start from the
# recovered hit, a day late, and the governing hit from the older one.
# `fleet_logs` splits each damaged line before the sort, so every record sits
# at its own place, and none of this reaches a reader.
dl_root="$tmp_dir/damaged-union"
dl_state="$dl_root/state"
dl_peers="$dl_root/peers"
mkdir -p "$dl_state" "$dl_peers/peer-a" "$dl_peers/peer-b"
dl_nested='{"ts":"2026-09-14T00:00:00Z","node":"self","event":"landing-audit-record","record":{"ts":"2026-09-13T00:00:00Z","event":"inner"}}'
printf '%s\n' "$dl_nested" \
  '{"ts":"2026-09-17T00:00:00Z","node":"self","event":"limit-hit","resume_at":"2099-01-17T00:00:00Z"}' \
  > "$dl_state/log.jsonl"
# peer-a: a spliced line whose head is older than the node's hit and whose
# recovered record is newer, then a whole record that lacks its newline.
{ printf '%s\n' '{"ts":"2026-09-16T00:00:00Z","node":"peer-a","event":"github-budget","core":{"limit":5000,{"ts":"2026-09-18T00:00:00Z","node":"peer-a","event":"limit-hit","resume_at":"2099-01-18T00:00:00Z"}'
  printf '%s' '{"ts":"2026-09-19T00:00:00Z","node":"peer-a","event":"A"}'; } > "$dl_peers/peer-a/log.jsonl"
# peer-b: its first record, which `cat` joins onto peer-a's last, then a
# record a NUL run cut short, then the record the run ran into.
{ printf '%s\n' '{"ts":"2026-09-15T00:00:00Z","node":"peer-b","event":"B"}'
  printf '%s' '{"ts":"2026-09-20T00:00:00Z","node":"peer-b","event":"cut'
  printf '\0%.0s' $(seq 12)
  printf '%s\n' '{"ts":"2026-09-21T00:00:00Z","node":"peer-b","event":"C"}'; } > "$dl_peers/peer-b/log.jsonl"
dl_tmp="$tmp_dir/damaged-union-tmp"
mkdir -p "$dl_tmp"
dl_union="$(TMPDIR="$dl_tmp" fleet_logs "$dl_state" "$dl_peers" log.jsonl "$dl_root/damage")"; rc=$?
assert_eq "a damaged union still builds" "0" "$rc"
assert_eq "every record a damaged line held sits at its own timestamp's place" \
  "2026-09-14 2026-09-15 2026-09-17 2026-09-18 2026-09-19 2026-09-21" \
  "$(jq -rR 'fromjson? | .ts[:10]' <<<"$dl_union" | tr '\n' ' ' | sed 's/ $//')"
assert_eq "  ... and every line of the union parses, with no NUL byte left" "6 0" \
  "$(jq -cR 'fromjson? // empty' <<<"$dl_union" | wc -l) $(printf '%s' "$dl_union" | tr -cd '\0' | wc -c)"
assert_eq "  ... a record that carries a nested record passes unchanged, byte for byte" "1" \
  "$(grep -cxF "$dl_nested" <<<"$dl_union")"
assert_eq "  ... a whole record that lost only its newline keeps its place, and so does the one it ran into" \
  "A B" "$(jq -rR 'fromjson? | select(.event == "A" or .event == "B") | .event' <<<"$dl_union" | sort | tr '\n' ' ' | sed 's/ $//')"
assert_eq "  ... and the damaged lines it took apart or dropped are counted for a reader that wants them" \
  "3" "$(cat "$dl_root/damage" 2>/dev/null)"
assert_eq "  ... and the candidate file it set them aside in is gone" "" "$(ls -A "$dl_tmp")"
# shellcheck source=lib/limit-detect.sh
. "$SCRIPT_DIR/lib/limit-detect.sh"
assert_eq "the freeze's start read from that union is the first hit, not the recovered later one" \
  "2026-09-17T00:00:00Z" "$(limit_standdown_since <<<"$dl_union")"
assert_eq "  ... and the governing hit is the later one" \
  "2099-01-18T00:00:00Z" "$(limit_union_record <<<"$dl_union" | jq -r '.resume_at')"

# A union that could not be built is not a union that holds nothing: a stage
# after the gather that fails — the sort that the memory cgroup kills or a
# full disk stops, or the `tr`, `awk` or candidate `jq` before it — makes
# `fleet_logs` fail, so a caller can report it rather than read "no limit in
# force" off an empty snapshot. The candidate file goes either way.
for dl_tool in sort awk jq tr; do
  dl_shim="$tmp_dir/failing-$dl_tool"
  mkdir -p "$dl_shim"
  printf '#!/bin/sh\necho "%s: write failed: No space left on device" >&2\nexit 2\n' "$dl_tool" > "$dl_shim/$dl_tool"
  chmod +x "$dl_shim/$dl_tool"
  PATH="$dl_shim:$PATH" TMPDIR="$dl_tmp" fleet_logs "$dl_state" "$dl_peers" log.jsonl >/dev/null 2>&1; rc=$?
  assert_eq "the union build fails when its $dl_tool fails" "nonzero" \
    "$( (( rc != 0 )) && echo nonzero || echo zero)"
  assert_eq "  ... and leaves no candidate file behind" "" "$(ls -A "$dl_tmp")"
done
assert_eq "a clean union builds, with nothing counted as damaged" "0 0" \
  "$(fleet_logs "$sb_state" "$sb_peers" log.jsonl "$dl_root/clean-damage" >/dev/null; echo "$? $(cat "$dl_root/clean-damage")")"

# ==============================================================================
# fleet_logs_healthy — the gate requirement 38b's live reconciliation reads
# before drawing a negative from the union (agent-ops#816 review)
# ==============================================================================
union_log_file="$tmp_dir/union-healthy.jsonl"
printf '%s\n' "$union" > "$union_log_file"
empty_union_log_file="$tmp_dir/union-empty.jsonl"
: > "$empty_union_log_file"

assert_eq "a populated union with a fresh (ok:true) peers marker reads healthy" "0" \
  "$(fleet_logs_healthy "$sb_state" "$sb_peers" "$union_log_file" >/dev/null 2>&1; echo $?)"
assert_eq "an empty union reads unhealthy regardless of the peers marker" "1" \
  "$(fleet_logs_healthy "$sb_state" "$sb_peers" "$empty_union_log_file" >/dev/null 2>&1; echo $?)"
assert_eq "a populated union behind a stale (ok:false) peers marker reads unhealthy" "1" \
  "$(fleet_logs_healthy "$sb_state" "$unreachable_peers" "$union_log_file" >/dev/null 2>&1; echo $?)"
no_marker_peers="$tmp_dir/no-marker-peers"
mkdir -p "$no_marker_peers"
assert_eq "a populated union with a peers directory never fetched (no marker at all) reads healthy" "0" \
  "$(fleet_logs_healthy "$sb_state" "$no_marker_peers" "$union_log_file" >/dev/null 2>&1; echo $?)"

# ==============================================================================
# fleet_mark_peers — the marker schema and its transition rule (#990, owner
# decision at escalation #1065): a last-successful-fetch time a failure
# carries forward rather than overwrites, and a marker that stops moving once
# an outage sets in.
# ==============================================================================
mark_dir="$tmp_dir/mark-peers"
mkdir -p "$mark_dir"
marker_file="$mark_dir/.last-fetch.json"

fleet_mark_peers "$mark_dir" true
assert_eq "a success writes ok:true" "true" "$(jq -r '.ok' "$marker_file")"
assert_eq "  ... with ts and last_ok_ts equal" "1" \
  "$([[ "$(jq -r '.ts' "$marker_file")" == "$(jq -r '.last_ok_ts' "$marker_file")" ]] && echo 1 || echo 0)"

first_success_ts="$(jq -r '.ts' "$marker_file")"
sleep 1
fleet_mark_peers "$mark_dir" false
assert_eq "the first failure after a success writes ok:false" "false" "$(jq -r '.ok' "$marker_file")"
assert_eq "  ... carrying last_ok_ts forward unchanged from the previous marker" "$first_success_ts" \
  "$(jq -r '.last_ok_ts' "$marker_file")"
assert_eq "  ... with a new ts" "1" \
  "$([[ "$(jq -r '.ts' "$marker_file")" != "$first_success_ts" ]] && echo 1 || echo 0)"

before_mtime="$(stat -c %Y "$marker_file")"
before_bytes="$(cat "$marker_file")"
sleep 1
fleet_mark_peers "$mark_dir" false
after_mtime="$(stat -c %Y "$marker_file")"
after_bytes="$(cat "$marker_file")"
assert_eq "a second consecutive failure leaves the marker file byte-identical" "1" \
  "$([[ "$before_bytes" == "$after_bytes" ]] && echo 1 || echo 0)"
assert_eq "  ... and mtime-unchanged — its mtime feeds local_state_fingerprint, so a needless move here would rebuild the dashboard once per failed fetch attempt" "1" \
  "$([[ "$before_mtime" == "$after_mtime" ]] && echo 1 || echo 0)"

sleep 1
fleet_mark_peers "$mark_dir" true
assert_eq "a success after a run of failures restores ok:true" "true" "$(jq -r '.ok' "$marker_file")"
assert_eq "  ... with ts = last_ok_ts = now" "1" \
  "$([[ "$(jq -r '.ts' "$marker_file")" == "$(jq -r '.last_ok_ts' "$marker_file")" ]] && echo 1 || echo 0)"

mark_no_marker_dir="$tmp_dir/mark-no-marker"
mkdir -p "$mark_no_marker_dir"
fleet_mark_peers "$mark_no_marker_dir" false
assert_eq "a failure with no marker present writes ok:false" "false" \
  "$(jq -r '.ok' "$mark_no_marker_dir/.last-fetch.json")"
assert_eq "  ... and last_ok_ts:null, since there is no prior success to carry forward" "null" \
  "$(jq -r '.last_ok_ts' "$mark_no_marker_dir/.last-fetch.json")"

mark_legacy_dir="$tmp_dir/mark-legacy"
mkdir -p "$mark_legacy_dir"
legacy_ts="2026-01-01T00:00:00Z"
printf '{"ok":true,"ts":"%s"}' "$legacy_ts" > "$mark_legacy_dir/.last-fetch.json"
fleet_mark_peers "$mark_legacy_dir" false
assert_eq "a legacy {ok:true,ts} marker with no last_ok_ts field yields last_ok_ts = that marker's own ts on failure" \
  "$legacy_ts" "$(jq -r '.last_ok_ts' "$mark_legacy_dir/.last-fetch.json")"

# The "unreadable marker → rewrite" branch, exercised the way its only caller
# actually reaches it: scripts/state-sync.sh runs `set -euo pipefail` and
# calls fleet_mark_peers bare, so a `x="$(jq …)"` that fails over a truncated
# marker aborts the whole fetch at the read rather than falling through — the
# marker then stays corrupt for every subsequent failure, and the caller's own
# `return 1` and the warning after it never run. A plain call from this
# script's own `set -uo pipefail` would not catch that, so the subshell below
# reproduces the caller's flags and its bare-call position deliberately.
mark_corrupt_dir="$tmp_dir/mark-corrupt"
mkdir -p "$mark_corrupt_dir"
printf '{"ok":true,"ts":"2026-01-0' > "$mark_corrupt_dir/.last-fetch.json"
corrupt_rc=0
( set -euo pipefail; . "$SCRIPT_DIR/lib/fleet.sh"; fleet_mark_peers "$mark_corrupt_dir" false ) \
  >/dev/null 2>&1 || corrupt_rc=$?
assert_eq "a failure over a truncated marker does not abort a set -e caller" "0" "$corrupt_rc"
assert_eq "  ... and rewrites it, an unreadable marker reading the same as an absent one" "false" \
  "$(jq -r '.ok' "$mark_corrupt_dir/.last-fetch.json")"
assert_eq "  ... with last_ok_ts:null, nothing readable having survived to carry forward" "null" \
  "$(jq -r '.last_ok_ts' "$mark_corrupt_dir/.last-fetch.json")"

# ==============================================================================
# fleet_peers_stale — the one staleness predicate (#990), shared by
# fleet_logs_healthy below and the dashboard's fleet-strip badge
# ==============================================================================
stale_dir_false="$tmp_dir/stale-ok-false"
mkdir -p "$stale_dir_false"
printf '{"ok":false,"ts":"%s","last_ok_ts":null}' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  > "$stale_dir_false/.last-fetch.json"
assert_eq "ok:false reads stale regardless of ts" "0" \
  "$(fleet_peers_stale "$stale_dir_false" >/dev/null 2>&1; echo $?)"

stale_dir_fresh="$tmp_dir/stale-ok-true-fresh"
mkdir -p "$stale_dir_fresh"
fresh_ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
printf '{"ok":true,"ts":"%s","last_ok_ts":"%s"}' "$fresh_ts" "$fresh_ts" > "$stale_dir_fresh/.last-fetch.json"
assert_eq "ok:true with a fresh ts reads not stale" "1" \
  "$(fleet_peers_stale "$stale_dir_fresh" >/dev/null 2>&1; echo $?)"

stale_dir_old="$tmp_dir/stale-ok-true-old"
mkdir -p "$stale_dir_old"
old_ts="$(date -u -d '-30 minutes' +%Y-%m-%dT%H:%M:%SZ)"
printf '{"ok":true,"ts":"%s","last_ok_ts":"%s"}' "$old_ts" "$old_ts" > "$stale_dir_old/.last-fetch.json"
assert_eq "ok:true with a ts older than 3 fetch intervals reads stale — a dead fetch cron that never logged a failure" "0" \
  "$(fleet_peers_stale "$stale_dir_old" >/dev/null 2>&1; echo $?)"

stale_dir_none="$tmp_dir/stale-no-marker"
mkdir -p "$stale_dir_none"
assert_eq "no marker at all reads not stale — the bootstrap case, caught by the union's own emptiness instead" "1" \
  "$(fleet_peers_stale "$stale_dir_none" >/dev/null 2>&1; echo $?)"

stale_dir_corrupt="$tmp_dir/stale-corrupt"
mkdir -p "$stale_dir_corrupt"
printf '{"ok":true,"ts":"2026-01-0' > "$stale_dir_corrupt/.last-fetch.json"
assert_eq "a marker that will not parse reads stale, rather than aborting a set -e caller at the read" "0" \
  "$( ( set -euo pipefail; . "$SCRIPT_DIR/lib/fleet.sh"; fleet_peers_stale "$stale_dir_corrupt" ) >/dev/null 2>&1; echo $?)"

stale_dir_cap="$tmp_dir/stale-cap"
mkdir -p "$stale_dir_cap"
# 35 minutes (2100s) sits between the 1800s LABEL_OWN_GRACE_SECONDS cap and
# the 3600s an uncapped 3*20 fetch-minute threshold would otherwise allow —
# stale only because the cap applies.
cap_ts="$(date -u -d '-35 minutes' +%Y-%m-%dT%H:%M:%SZ)"
printf '{"ok":true,"ts":"%s","last_ok_ts":"%s"}' "$cap_ts" "$cap_ts" > "$stale_dir_cap/.last-fetch.json"
assert_eq "the threshold is capped at LABEL_OWN_GRACE_SECONDS even for a longer configured fetch interval (#1053)" "0" \
  "$(fleet_peers_stale "$stale_dir_cap" 20 >/dev/null 2>&1; echo $?)"

sleep 2
assert_eq "FLEET_PEERS_STALE_SECONDS overrides the computed threshold downward" "0" \
  "$(FLEET_PEERS_STALE_SECONDS=1 fleet_peers_stale "$stale_dir_fresh" >/dev/null 2>&1; echo $?)"
assert_eq "  ... and upward" "1" \
  "$(FLEET_PEERS_STALE_SECONDS=3600 fleet_peers_stale "$stale_dir_old" >/dev/null 2>&1; echo $?)"

assert_eq "a populated union behind an ok:true marker whose ts has gone stale reads unhealthy too (#990)" "1" \
  "$(fleet_logs_healthy "$sb_state" "$stale_dir_old" "$union_log_file" >/dev/null 2>&1; echo $?)"
assert_eq "  ... and fleet_logs_healthy's own optional fetch_minutes argument narrows the threshold the same way" "1" \
  "$(fleet_logs_healthy "$sb_state" "$stale_dir_cap" "$union_log_file" 20 >/dev/null 2>&1; echo $?)"

# ==============================================================================
# fleet_repair_log — NUL-run repair for the JSONL logs and dashboard.log alike
# (agent-ops#794): a container killed mid-append leaves NUL bytes where the
# last writes should be, which makes the whole file binary to grep/jq. The
# repair clears them — for a `.jsonl` target, along with whatever record the
# run left too truncated to parse, since the bytes alone gone still leaves a
# join no reader can read — and records what was dropped, in a shape each
# target format can actually still read: a JSON line for `.jsonl`, so no
# `fromjson? // empty` reader silently swallows the record of its own repair,
# and a plain-text line otherwise (the pre-existing dashboard.log behaviour).
# ==============================================================================
repair_text="$tmp_dir/repair-plain.log"
{ printf 'before the hole\n'; printf '\0\0\0\0\0\0\0\0'; printf 'after the hole\n'; } > "$repair_text"
fleet_repair_log "$repair_text" "repair-node"
repaired_text="$(cat "$repair_text")"
assert_eq "plain-text target: the hole is gone" "0" \
  "$(tr -cd '\0' < "$repair_text" | wc -c)"
assert_contains "plain-text target: the lines around it survive (before)" \
  "before the hole" "$repaired_text"
assert_contains "plain-text target: and after" "after the hole" "$repaired_text"
assert_contains "plain-text target: the loss is recorded as a sentence, not JSON" \
  "repaired: dropped 8 NUL byte(s)" "$repaired_text"

repair_jsonl="$tmp_dir/repair-log.jsonl"
{ printf '{"ts":"2026-08-08T16:36:00Z","event":"before"}\n'; printf '\0\0\0\0\0'; \
  printf '{"ts":"2026-08-08T16:37:00Z","event":"after"}\n'; } > "$repair_jsonl"
fleet_repair_log "$repair_jsonl" "repair-node"
assert_eq "jsonl target: the hole is gone" "0" \
  "$(tr -cd '\0' < "$repair_jsonl" | wc -c)"
assert_eq "jsonl target: every line, including the repair record, is valid JSON" \
  "3" "$(jq -s 'length' < "$repair_jsonl" 2>/dev/null)"
repair_record="$(tail -n1 "$repair_jsonl")"
assert_eq "jsonl target: the repair record itself parses as JSON" "1" \
  "$(if jq -e . >/dev/null 2>&1 <<<"$repair_record"; then echo 1; else echo 0; fi)"
assert_eq "jsonl target: the repair record names the event" "log-repaired" \
  "$(jq -r '.event' <<<"$repair_record")"
assert_eq "jsonl target: the repair record counts the dropped bytes" "5" \
  "$(jq -r '.dropped_nul_bytes' <<<"$repair_record")"
assert_eq "jsonl target: the repair record names the node" "repair-node" \
  "$(jq -r '.node' <<<"$repair_record")"
assert_eq "jsonl target: the repair record carries a ts" "true" \
  "$(jq -r '(.ts | length) > 0' <<<"$repair_record")"
assert_contains "jsonl target: the lines around the hole survive" \
  '"event":"before"' "$(cat "$repair_jsonl")"
assert_contains "jsonl target: and after" '"event":"after"' "$(cat "$repair_jsonl")"
assert_eq "jsonl target: a hole that cost no whole record counts none dropped" "0" \
  "$(jq -r '.dropped_lines' <<<"$repair_record")"

# The shape agent-ops#794 was actually opened on: the run falls *inside* a
# record, taking the newline that ended it with it. Removing the NUL bytes
# alone would splice the truncated head onto the whole of the next record, on
# one line — `jq -s` refuses that join exactly as it refused the NULs, which is
# the abort the issue's own acceptance criterion names. The stump is
# unrecoverable, so it goes and is counted; the intact record it ran into is
# not, so it stays.
mid_record="$tmp_dir/repair-mid-record.jsonl"
{ printf '{"ts":"2026-08-08T16:00:00Z","cycle":"20260808T160000Z-node-a","event":"cycle-start"'
  printf '\0%.0s' $(seq 60)
  printf '{"ts":"2026-08-08T16:36:00Z","event":"cycle-end"}\n'
  printf '{"ts":"2026-08-08T17:00:00Z","event":"later"}\n'; } > "$mid_record"
assert_eq "jsonl target, run mid-record: jq -s refuses the file before repair" "refused" \
  "$(if jq -s 'length' < "$mid_record" >/dev/null 2>&1; then echo read; else echo refused; fi)"
fleet_repair_log "$mid_record" "repair-node"
assert_eq "  ... and reads it whole afterwards" "3" \
  "$(jq -s 'length' < "$mid_record" 2>/dev/null)"
assert_eq "  ... the truncated head of the damaged record is gone" "0" \
  "$(grep -c 'cycle-start' "$mid_record")"
assert_eq "  ... the intact record the run ran into is kept, not dropped with it" "1" \
  "$(jq -s '[.[] | select(.event == "cycle-end")] | length' < "$mid_record")"
assert_eq "  ... and the record after it" "1" \
  "$(jq -s '[.[] | select(.event == "later")] | length' < "$mid_record")"
assert_eq "  ... the repair record counts the line that went" "1" \
  "$(jq -r '.dropped_lines' <<<"$(tail -n1 "$mid_record")")"
assert_eq "  ... alongside the bytes" "60" \
  "$(jq -r '.dropped_nul_bytes' <<<"$(tail -n1 "$mid_record")")"

# The commonest shape of all: the writes still in flight were the file's own
# tail, so what survives ends mid-record with no closing newline. The repair
# record has to start a line of its own — appended to the stump instead, the
# one line whose job is to say something was lost would itself be the line no
# reader can parse.
tail_lost="$tmp_dir/repair-tail-lost.jsonl"
{ printf '{"ts":"2026-08-08T16:36:00Z","event":"intact"}\n'
  printf '{"ts":"2026-08-08T16:37:00Z","event":"tru'
  printf '\0%.0s' $(seq 40); } > "$tail_lost"
fleet_repair_log "$tail_lost" "repair-node"
assert_eq "jsonl target, tail lost: jq -s reads the repaired file whole" "2" \
  "$(jq -s 'length' < "$tail_lost" 2>/dev/null)"
assert_eq "  ... the repair record is a line of its own, not appended to the stump" \
  "log-repaired" "$(jq -r '.event' <<<"$(tail -n1 "$tail_lost")")"
assert_eq "  ... and the intact record before it survives" "1" \
  "$(jq -s '[.[] | select(.event == "intact")] | length' < "$tail_lost")"

# An intact target of either format is left exactly as it is: no rewrite, no
# repair record — repairing what was never holed would be its own false
# report.
intact_text="$tmp_dir/intact.log"
printf 'nothing wrong here\n' > "$intact_text"
fleet_repair_log "$intact_text" "repair-node"
assert_eq "an intact plain-text target gets no repair marker" "0" \
  "$(grep -c 'repaired: dropped' "$intact_text")"
intact_jsonl="$tmp_dir/intact.jsonl"
printf '{"ts":"2026-08-08T16:36:00Z","event":"fine"}\n' > "$intact_jsonl"
fleet_repair_log "$intact_jsonl" "repair-node"
assert_eq "an intact jsonl target gets no repair record" "1" \
  "$(jq -s 'length' < "$intact_jsonl")"
assert_eq "and no log-repaired event appears" "0" \
  "$(jq -s '[.[] | select(.event == "log-repaired")] | length' < "$intact_jsonl")"

# The splice with no NUL run at all (#2037): a write cut short by a full disk
# leaves the head of a record with no newline, and the next append completes
# the line with a whole later record. Both VM nodes' own logs carried 15 and
# 18 such lines, replicated into every peer copy, and nothing repaired them
# because the file held no NUL byte. The stump goes; the record it ran into is
# split out and kept in the stump's place.
spliced_jsonl="$tmp_dir/repair-spliced.jsonl"
{ printf '{"ts":"2026-09-16T20:30:00Z","event":"before"}\n'
  printf '{"ts":"2026-09-16T20:33:17Z","event":"github-budget","core":{"limit":5000,'
  printf '{"ts":"2026-09-16T20:38:12Z","event":"wake-poll","detail":"— recovered"}\n'
  printf '{"ts":"2026-09-16T20:40:00Z","event":"after"}\n'; } > "$spliced_jsonl"
assert_eq "jsonl target, spliced line: jq -s refuses the file before repair" "refused" \
  "$(if jq -s 'length' < "$spliced_jsonl" >/dev/null 2>&1; then echo read; else echo refused; fi)"
fleet_repair_log "$spliced_jsonl" "repair-node"
assert_eq "  ... and reads it whole afterwards: three records and the repair record" "4" \
  "$(jq -s 'length' < "$spliced_jsonl" 2>/dev/null)"
assert_eq "  ... the truncated head is gone" "0" "$(grep -c 'github-budget' "$spliced_jsonl")"
assert_eq "  ... the record it ran into is recovered whole, in its place" \
  '{"ts":"2026-09-16T20:38:12Z","event":"wake-poll","detail":"— recovered"}' \
  "$(sed -n 2p "$spliced_jsonl")"
assert_eq "  ... and the records either side are untouched" \
  "before after" "$(jq -rs '[.[0].event, .[2].event] | join(" ")' < "$spliced_jsonl")"
spliced_record="$(tail -n1 "$spliced_jsonl")"
assert_eq "  ... the repair record names the event" "log-repaired" "$(jq -r '.event' <<<"$spliced_record")"
assert_eq "  ... says no NUL byte was involved" "0" "$(jq -r '.dropped_nul_bytes' <<<"$spliced_record")"
assert_eq "  ... counts the damaged line it dropped" "1" "$(jq -r '.dropped_lines' <<<"$spliced_record")"
assert_eq "  ... and the record it recovered from it" "1" "$(jq -r '.recovered_records' <<<"$spliced_record")"
assert_eq "  ... and names the node" "repair-node" "$(jq -r '.node' <<<"$spliced_record")"
fleet_repair_log "$spliced_jsonl" "repair-node"
assert_eq "  ... a second call finds nothing to do and adds no second record" "1" \
  "$(jq -s '[.[] | select(.event == "log-repaired")] | length' < "$spliced_jsonl")"

# A damaged line with no intact record to split out, and a line that is not a
# record at all, are both dropped — and counted, honestly, as nothing
# recovered.
unrecoverable_jsonl="$tmp_dir/repair-unrecoverable.jsonl"
{ printf '{"ts":"2026-09-16T20:30:00Z","event":"before"}\n'
  printf '{"ts":"2026-09-16T20:33:17Z","event":"x","d":{"ts":"2026-09-16T20:33:18Z","event":"tru\n'
  printf 'plain text where a record belongs\n'
  printf '{"ts":"2026-09-16T20:40:00Z","event":"after"}\n'; } > "$unrecoverable_jsonl"
fleet_repair_log "$unrecoverable_jsonl" "repair-node"
assert_eq "jsonl target, nothing recoverable: both damaged lines go" "before after log-repaired" \
  "$(jq -rs 'map(.event) | join(" ")' < "$unrecoverable_jsonl" 2>/dev/null)"
assert_eq "  ... counted as dropped" "2" "$(jq -r '.dropped_lines' <<<"$(tail -n1 "$unrecoverable_jsonl")")"
assert_eq "  ... with none recovered" "0" "$(jq -r '.recovered_records' <<<"$(tail -n1 "$unrecoverable_jsonl")")"

# A record that legitimately carries another record — the pre-check's own
# false positive, `landing-audit-record`'s shape — parses, so it is never
# touched and no repair is recorded.
nested_jsonl="$tmp_dir/repair-nested.jsonl"
printf '{"ts":"2026-09-16T20:30:00Z","event":"landing-audit-record","record":{"ts":"2026-09-16T20:29:00Z","event":"inner"}}\n' \
  > "$nested_jsonl"
nested_before="$(cat "$nested_jsonl")"
fleet_repair_log "$nested_jsonl" "repair-node"
assert_eq "a record carrying a nested record is left exactly as it is" "$nested_before" "$(cat "$nested_jsonl")"

# A file whose last byte is not a newline may have an append still being
# written into its final line, so that one line is left out of the repair and
# copied back byte for byte, unterminated, after the repair record — the next
# append completes it. Nothing else waits on it: a stump no append ever
# completes (a writer that has stopped) must not block every other repair in
# the file.
inflight_jsonl="$tmp_dir/repair-inflight.jsonl"
inflight_stump='{"ts":"2026-09-16T20:40:00Z","event":"in-fli'
{ printf '{"ts":"2026-09-16T20:30:00Z","event":"before"}\n'
  printf '{"ts":"2026-09-16T20:33:17Z","event":"x","core":{"limit":5000,{"ts":"2026-09-16T20:38:12Z","event":"y"}\n'
  printf '%s' "$inflight_stump"; } > "$inflight_jsonl"
fleet_repair_log "$inflight_jsonl" "repair-node"
assert_eq "a spliced line before an unterminated last line is still repaired" \
  '{"ts":"2026-09-16T20:38:12Z","event":"y"}' "$(sed -n 2p "$inflight_jsonl")"
assert_eq "  ... the unterminated last line is kept, byte for byte" "$inflight_stump" "$(tail -n1 "$inflight_jsonl")"
assert_eq "  ... still with no newline after it, so the next append completes it" "1" \
  "$([[ -n "$(tail -c1 "$inflight_jsonl")" ]] && echo 1 || echo 0)"
assert_eq "  ... and the repair record comes just before it" "log-repaired" \
  "$(tail -n2 "$inflight_jsonl" | head -n1 | jq -r '.event')"
assert_eq "  ... counting the spliced line, not the stump" "1 1" \
  "$(tail -n2 "$inflight_jsonl" | head -n1 | jq -r '"\(.dropped_lines) \(.recovered_records)"')"
inflight_after="$(cat "$inflight_jsonl")"
fleet_repair_log "$inflight_jsonl" "repair-node"
assert_eq "  ... and an unterminated line alone is no reason to rewrite the file" \
  "$inflight_after" "$(cat "$inflight_jsonl")"

# A whole record that lost only its newline, run into the next: a write cut
# just before its newline leaves one. Both records parse on their own, so both
# are kept, in their place; only the line is counted as damaged.
headlost_jsonl="$tmp_dir/repair-head-lost.jsonl"
printf '%s\n' '{"ts":"2026-09-16T20:30:00Z","event":"before"}' \
  '{"ts":"2026-09-16T20:31:00Z","event":"A"}{"ts":"2026-09-16T20:32:00Z","event":"B"}' \
  '{"ts":"2026-09-16T20:40:00Z","event":"after"}' > "$headlost_jsonl"
fleet_repair_log "$headlost_jsonl" "repair-node"
assert_eq "a record that lost only its newline is kept, with the one it ran into" \
  "before A B after log-repaired" "$(jq -rs 'map(.event) | join(" ")' < "$headlost_jsonl" 2>/dev/null)"
assert_eq "  ... one damaged line, two records recovered" "1 2" \
  "$(tail -n1 "$headlost_jsonl" | jq -r '"\(.dropped_lines) \(.recovered_records)"')"

# A file holding a NUL run and, elsewhere, a splice with no NUL byte in it —
# the disk-pressure periods that leave one leave the other. Every line of the
# NUL path's split goes through the same recovery, so the splice's intact
# record is recovered there too rather than dropped with its stump.
nulsplice_jsonl="$tmp_dir/repair-nul-and-splice.jsonl"
{ printf '%s\n' '{"ts":"2026-09-16T20:30:00Z","event":"before"}'
  printf '%s\n' '{"ts":"2026-09-16T20:31:00Z","event":"x","core":{"limit":5000,{"ts":"2026-09-16T20:32:00Z","event":"spliced-in"}'
  printf '%s' '{"ts":"2026-09-16T20:33:00Z","event":"cut'
  printf '\0%.0s' $(seq 9)
  printf '%s\n' '{"ts":"2026-09-16T20:40:00Z","event":"after"}'; } > "$nulsplice_jsonl"
fleet_repair_log "$nulsplice_jsonl" "repair-node"
assert_eq "a NUL run and a splice in one file: the splice's record is recovered too" \
  "before spliced-in after log-repaired" "$(jq -rs 'map(.event) | join(" ")' < "$nulsplice_jsonl" 2>/dev/null)"
assert_eq "  ... with the bytes, both damaged lines and the one record counted" "9 2 1" \
  "$(tail -n1 "$nulsplice_jsonl" | jq -r '"\(.dropped_nul_bytes) \(.dropped_lines) \(.recovered_records)"')"

# Every step of the repair is guarded. A caller may run it under `set -e`, and
# a step that fails — here the `awk` that counts the plan, as a full disk
# would make it — must leave the file as it was and end the repair, never the
# caller.
guarded_jsonl="$tmp_dir/repair-guarded.jsonl"
printf '%s\n' '{"ts":"2026-09-16T20:30:00Z","event":"before"}' \
  '{"ts":"2026-09-16T20:31:00Z","event":"x","core":{"limit":5000,{"ts":"2026-09-16T20:32:00Z","event":"y"}' \
  > "$guarded_jsonl"
guarded_before="$(cat "$guarded_jsonl")"
counts_awk_dir="$tmp_dir/counts-awk-fails"
mkdir -p "$counts_awk_dir"
real_awk="$(command -v awk)"
cat > "$counts_awk_dir/awk" <<SHIM
#!/usr/bin/env bash
# Fails only the call that counts the repair plan, whose program ends by
# printing its two totals; every other call is the real awk.
for a in "\$@"; do
  [[ "\$a" == *"r + 0 }"* ]] && { echo "awk: write failure: No space left on device" >&2; exit 2; }
done
exec "$real_awk" "\$@"
SHIM
chmod +x "$counts_awk_dir/awk"
assert_eq "a failing step ends the repair, not a caller running under set -e" "survived" \
  "$( ( set -e; PATH="$counts_awk_dir:$PATH" fleet_repair_log "$guarded_jsonl" "repair-node"; echo survived ) 2>/dev/null)"
assert_eq "  ... the file is left as it was" "$guarded_before" "$(cat "$guarded_jsonl")"
assert_eq "  ... and no working copy is left beside it" "" \
  "$(find "$tmp_dir" -maxdepth 1 -name 'repair-guarded.jsonl.*')"

# The swap refuses to replace a file that has grown since the repair read it:
# an append that landed meanwhile went to the file the rename would discard
# (#1196). The file stays as it is, the copy is removed, and the next call
# retries.
swap_target="$tmp_dir/swap-target.jsonl"
swap_copy="$tmp_dir/swap-target.jsonl.repair.test"
printf '{"ts":"2026-09-16T20:30:00Z","event":"original"}\n' > "$swap_target"
swap_size="$(stat -c %s "$swap_target")"
printf '{"ts":"2026-09-16T20:31:00Z","event":"appended-meanwhile"}\n' >> "$swap_target"
printf '{"ts":"2026-09-16T20:30:00Z","event":"repaired"}\n' > "$swap_copy"
fleet_repair_swap "$swap_target" "$swap_copy" "$swap_size"
assert_eq "a file that grew during the repair keeps its append" "1" \
  "$(grep -c 'appended-meanwhile' "$swap_target")"
assert_eq "  ... and the repaired copy is discarded" "0" "$(test -e "$swap_copy" && echo 1 || echo 0)"
printf '{"ts":"2026-09-16T20:30:00Z","event":"repaired"}\n' > "$swap_copy"
fleet_repair_swap "$swap_target" "$swap_copy" "$(stat -c %s "$swap_target")"
assert_eq "a file that has not changed size is replaced by its repaired copy" "repaired" \
  "$(jq -r '.event' < "$swap_target")"

# A concurrent append during the repair's read-write-rename window is
# preserved, not lost (#1196): `fleet_repair_log` and `log_event_append`
# (lib/log-event.sh) take the same `flock` on `.{basename}.lock`, so one
# waits out the other rather than racing it. `awk` is PATH-shimmed to sleep
# on every call `fleet_repair_jsonl` makes, holding the repair's lock open
# for long enough that a concurrent `log_event_append` against the same path
# — launched a moment after the repair starts, so it reliably loses the race
# for the lock — is still queued behind it when the repair finishes.
# shellcheck source=lib/log-event.sh
. "$SCRIPT_DIR/lib/log-event.sh"
conc_jsonl="$tmp_dir/repair-concurrent.jsonl"
{ printf '{"ts":"2026-09-16T20:30:00Z","event":"before"}\n'
  printf '\0%.0s' $(seq 5)
  printf '{"ts":"2026-09-16T20:31:00Z","event":"after"}\n'; } > "$conc_jsonl"
real_awk="$(command -v awk)"
slow_awk_dir="$tmp_dir/slow-awk"
mkdir -p "$slow_awk_dir"
cat > "$slow_awk_dir/awk" <<SHIM
#!/usr/bin/env bash
sleep 0.4
exec "$real_awk" "\$@"
SHIM
chmod +x "$slow_awk_dir/awk"
( PATH="$slow_awk_dir:$PATH" fleet_repair_log "$conc_jsonl" "repair-node" ) &
repair_pid=$!
sleep 0.1
log_event_append "$conc_jsonl" cycle "conc-cycle" "conc-node" "concurrent-append"
wait "$repair_pid"
assert_eq "the repair still completes with the concurrent writer present" "before after log-repaired concurrent-append" \
  "$(jq -rs 'map(.event) | join(" ")' < "$conc_jsonl" 2>/dev/null)"
assert_eq "  ... the concurrent append landed after the repair's own rename, not before it" \
  "concurrent-append" "$(jq -r '.event' <<<"$(tail -n1 "$conc_jsonl")")"
assert_eq "  ... and no lock file is left where a snapshot of the directory would see it as a stray working copy" \
  "" "$(find "$tmp_dir" -maxdepth 1 -name 'repair-concurrent.jsonl.*')"

# ==============================================================================
# node identity in pipeline events (requirement 33, offline path)
# ==============================================================================
# The management switch logs through the same log_event as every pipeline
# event, with no model call and no GitHub write — the cheapest offline proof
# that events carry the node's name.
# TOGGLE_GH is pinned to /bin/false so the fleet-flag writes that --disable
# and --enable now attempt (requirement 2.3a) go to a stub that fails like an
# unreachable state repo — never to the real one — and the local switch keeps
# working regardless, which is exactly the degraded mode being asserted here.
# DASHBOARD_GH_CMD is pinned the same way: both actions end in
# lib/manage.sh's refresh_dashboard, which shells out to the real
# publish-dashboard.sh — unstubbed, that script reads this repository's own
# (real) config.json and makes real `gh` calls against every configured repo,
# which is no part of what this section asserts and, unlike the fleet-flag
# stub above, was costing minutes rather than milliseconds. Stubbed, its `gh`
# calls fail immediately like the offline path they are standing in for, and
# refresh_dashboard already swallows the failure (`|| true`) exactly as it
# does for a real node with no network.
cycle_home="$(new_node cycle-node)"
env HOME="$cycle_home" AGENT_OPS_ROLE=standby NODE_NAME=cycle-node \
  STATE_SYNC_REMOTE="$remote" TOGGLE_GH=/bin/false DASHBOARD_GH_CMD=/bin/false \
  "$SCRIPT_DIR/agent-cycle.sh" --disable "state-sync test" >/dev/null 2>&1
assert_contains "switch events carry the node's name" '"node":"cycle-node"' \
  "$(cat "$cycle_home/.local/state/poetic-agents/log.jsonl" 2>/dev/null)"
env HOME="$cycle_home" AGENT_OPS_ROLE=standby NODE_NAME=cycle-node \
  STATE_SYNC_REMOTE="$remote" TOGGLE_GH=/bin/false DASHBOARD_GH_CMD=/bin/false \
  "$SCRIPT_DIR/agent-cycle.sh" --enable >/dev/null 2>&1
assert_contains "the enable is logged too" '"event":"enabled"' \
  "$(cat "$cycle_home/.local/state/poetic-agents/log.jsonl" 2>/dev/null)"

# ==============================================================================
# push — a large cycles/ directory does not kill the push (#806)
# ==============================================================================
# `do_push` took the newest cycle id with `find … | sort -r | head -n 1`.
# `head` closes the pipe the moment it has its one line; `sort`, which cannot
# emit anything until it has read every name, is still writing, takes SIGPIPE
# and exits 141. In a command substitution in the current shell, under
# `set -euo pipefail`, that becomes the push's own status and `-e` aborts it —
# after the mirror lock and the fetch, before the commit, and without one line
# in state-sync.log to say so.
#
# It is a race against the pipe buffer: when sort's whole output fits before
# head exits, nothing is signalled. On the live nodes (1000 cycles, ~32-40 KB
# of names) it fired in 16-17 of every 30 runs — which is exactly why it went
# a month unattributed. So this test does not reproduce the race, it removes
# it: enough names to put sort's output well past any pipe buffer, so the old
# code fails every time and the assertion means something.
big_home="$(new_node big-cycles-node)"
big_state="$big_home/.local/state/poetic-agents"
printf '{"ts":"2026-07-20T00:00:00Z","event":"cycle-start"}\n' > "$big_state/log.jsonl"
# ~600 names of ~250 bytes is ~150 KB, more than twice a default 64 KB pipe
# buffer. The directories are deliberately left empty: git stores no empty
# directory, so none of this reaches the commit and the test stays quick — what
# matters is the length of the name list `sort` must write, not any payload.
big_pad="$(printf 'x%.0s' $(seq 1 230))"
for i in $(seq -w 1 600); do
  mkdir -p "$big_state/cycles/20260720T0100${i}Z-$big_pad"
done
big_out="$(sync_as "$big_home" active push STATE_SYNC_LOCAL_RETAINED=600)"
big_rc=$?
assert_eq "a push over a large cycles/ survives the newest-cycle scan" "0" "$big_rc"
assert_contains "and reports what it pushed, rather than dying silently" \
  "state-sync(push): pushed" "$big_out"

# ==============================================================================
# a wedged step is killed and the lock it holds is released (agent-ops#1679)
# ==============================================================================
# The fault this reproduces: on 2026-09-18 a push on ockham-2 wedged inside
# the redaction loop for almost seven hours, holding `mirror_lock` the whole
# time. "another state-sync holds the mirror" is documented as self-clearing
# (an ordinary slow fetch), so nothing distinguished the wedge from a slow
# push, and the node read as dead for the whole seven hours.

# --- mirror_run_with_deadline / mirror_kill_tree, in isolation -----------------
# A step that would run to completion well inside the deadline is untouched:
# its own exit status passes through, and it is not made to wait for the
# deadline to elapse.
dl_start="$(date +%s)"
mirror_run_with_deadline 5 bash -c 'exit 3'
dl_rc=$?
dl_elapsed=$(( $(date +%s) - dl_start ))
assert_eq "a step that finishes well inside the deadline keeps its own exit code" "3" "$dl_rc"
assert_eq "…and returns immediately, not after waiting out the deadline" "1" \
  "$(( dl_elapsed < 3 ? 1 : 0 ))"

# The simulated wedge: a step that would otherwise run far longer than the
# deadline is killed, and the deadline itself — not the step's own runtime —
# is what bounds how long the caller waits.
dl_start="$(date +%s)"
mirror_run_with_deadline 1 sleep 30
dl_rc=$?
dl_elapsed=$(( $(date +%s) - dl_start ))
assert_eq "a step wedged past its deadline is reported as 124, the same code timeout(1) uses" \
  "124" "$dl_rc"
assert_eq "…and the caller is freed at the deadline, not after the full 30s" "1" \
  "$(( dl_elapsed < 10 ? 1 : 0 ))"
sleep 0.3
assert_eq "…and the wedged process itself is actually gone, not merely abandoned" \
  "0" "$(pgrep -f 'sleep 30' | wc -l)"

# A step that forks its own children (the redaction loop's own shape: a shell
# with `find` as a live child) has all of them killed, not just the shell —
# the same /proc walk scripts/state-sync.sh's own `mirror_git_busy` already
# reads, generalised here to any process tree.
dl_start="$(date +%s)"
mirror_run_with_deadline 1 bash -c 'sleep 30 & wait'
dl_rc=$?
dl_elapsed=$(( $(date +%s) - dl_start ))
assert_eq "a wedged shell with its own child is also reported as 124" "124" "$dl_rc"
assert_eq "…freed at the deadline" "1" "$(( dl_elapsed < 10 ? 1 : 0 ))"
sleep 0.3
assert_eq "…and the grandchild sleep is gone too, not left as an orphan" \
  "0" "$(pgrep -f 'sleep 30' | wc -l)"

# --- the lock holder marker, in isolation ---------------------------------------
ml_dir="$tmp_dir/mirror-lock-unit"
mkdir -p "$ml_dir"
ml_mirror="$ml_dir/.agent-ops-state"
assert_eq "no marker yet reads as no age to report" "" "$(mirror_lock_holder_age_s "$ml_mirror")"
mirror_lock_mark_started "$ml_mirror" push
assert_eq "a marker just written reads back as this process' own pid" \
  "$$" "$(jq -r '.pid' "$(mirror_lock_holder_marker "$ml_mirror")")"
ml_age="$(mirror_lock_holder_age_s "$ml_mirror")"
assert_eq "…and an age of (about) zero" "1" "$(( ml_age <= 1 ? 1 : 0 ))"
mirror_lock_clear_started "$ml_mirror"
assert_eq "clearing it removes the marker" "0" \
  "$(test -e "$(mirror_lock_holder_marker "$ml_mirror")" && echo 1 || echo 0)"
assert_eq "…so age reads back to nothing again" "" "$(mirror_lock_holder_age_s "$ml_mirror")"

# mirror_lock_probe, the read-only side lib/manage.sh's --status calls: no
# lock file at all reads as free, same as a genuinely uncontended one.
assert_eq "a mirror with no lock file yet probes as not held" \
  '{"held":false}' "$(mirror_lock_probe "$ml_mirror")"

# …and, once genuinely held, the marker's own stamped mode (agent-ops#1715)
# passes through — push and fetch each read back as themselves, and a marker
# with no readable mode omits the key rather than fabricating one, the same
# degrade-quietly shape age_s already has.
flock "$ml_mirror.lock" sleep 5 &
ml_probe_parent=$!
sleep 0.2
ml_probe_child="$(pgrep -P "$ml_probe_parent" | head -1)"

mirror_lock_mark_started "$ml_mirror" push
assert_eq "a push-held marker probes with mode:push" "push" \
  "$(mirror_lock_probe "$ml_mirror" | jq -r '.mode // empty')"

mirror_lock_mark_started "$ml_mirror" fetch
assert_eq "a fetch-held marker probes with mode:fetch" "fetch" \
  "$(mirror_lock_probe "$ml_mirror" | jq -r '.mode // empty')"

jq -nc --arg started "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson pid "$$" \
  '{started: $started, pid: $pid}' > "$(mirror_lock_holder_marker "$ml_mirror")"
assert_eq "a marker with no mode field omits mode, never fabricating one" "" \
  "$(mirror_lock_probe "$ml_mirror" | jq -r '.mode // empty')"

kill "$ml_probe_parent" "$ml_probe_child" 2>/dev/null; wait "$ml_probe_parent" 2>/dev/null
mirror_lock_clear_started "$ml_mirror"

# --- the losing side of a real contention names the holder's own age -----------
# `il_sleeper`'s own trick (above) fakes a live process; here the lock itself
# has to be genuinely held, so a real `flock` does it — backgrounded directly
# at the top level, never through a `$(...)` command substitution, which bash
# would tear the job down along with once that subshell exits.
#
# Fetch now waits out an ordinary hold (agent-ops#2745) rather than giving up
# on the first attempt, so these two cases pin `STATE_SYNC_FETCH_LOCK_WAIT_SECONDS`
# to 1 — short against the real 5s hold below — to keep exercising the give-up
# path and its reporting; the wait itself is pinned separately further down.
wl_home="$(new_node wedge-loser-node)"
wl_state="$wl_home/.local/state/poetic-agents"
wl_mirror="$wl_home/.cache/poetic-agents/workspaces/.agent-ops-state"
printf '{"ts":"2026-09-18T14:00:00Z","event":"cycle-start"}\n' > "$wl_state/log.jsonl"
out="$(sync_as "$wl_home" active push)"
assert_eq "the wedge-loser node's first push exits 0" "0" "$?"

wl_push_s="$(config_defaults "$SCRIPT_DIR/config.json" "$SCRIPT_DIR/config.schema.json" \
  | jq -r '.schedule.state_sync_push_minutes * 60 | floor')"
jq -nc --arg started "$(date -u -d "@$(( $(date +%s) - wl_push_s * 3 ))" +%Y-%m-%dT%H:%M:%SZ)" \
  '{started: $started, mode: "push", pid: 1}' > "$wl_mirror.lock.holder"
flock "$wl_mirror.lock" sleep 5 &
wl_holder_parent=$!
sleep 0.2
wl_holder_child="$(pgrep -P "$wl_holder_parent" | head -1)"

out="$(sync_as "$wl_home" active fetch STATE_SYNC_FETCH_LOCK_WAIT_SECONDS=1)"
assert_eq "a fetch that gives up against a genuinely held lock still exits 0 — this stays self-clearing" "0" "$?"
assert_contains "…but now names the holder's own age" \
  "another state-sync holds the mirror — holding for" "$out"
assert_contains "…past one push interval, said explicitly" \
  "longer than one push interval — may be wedged" "$out"

kill "$wl_holder_parent" "$wl_holder_child" 2>/dev/null; wait "$wl_holder_parent" 2>/dev/null

# A young hold, by contrast, is reported as an age but never called a wedge —
# an ordinary push in progress is not the fault this line exists to name.
jq -nc --arg started "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{started: $started, mode: "push", pid: 1}' > "$wl_mirror.lock.holder"
flock "$wl_mirror.lock" sleep 5 &
wl_holder_parent=$!
sleep 0.2
wl_holder_child="$(pgrep -P "$wl_holder_parent" | head -1)"
out="$(sync_as "$wl_home" active fetch STATE_SYNC_FETCH_LOCK_WAIT_SECONDS=1)"
assert_contains "a young hold still reports its age" \
  "another state-sync holds the mirror — holding for" "$out"
assert_lacks "…but is never called a wedge" "may be wedged" "$out"
kill "$wl_holder_parent" "$wl_holder_child" 2>/dev/null; wait "$wl_holder_parent" 2>/dev/null

# --- fetch waits out an ordinary hold instead of skipping its interval --------
# agent-ops#2745: poetic-1/poetic-2 lost `pager-evaluation-skipped`/
# `peer-view-stale` cycles to exactly this shape — a fetch that loses the
# race against a push gave up instantly rather than waiting the push out,
# even though the push (the other, genuine racer `mirror_lock`'s own header
# already reasons about) finishes within one push interval in the ordinary
# case. A fetch whose wait budget comfortably outlasts the hold must now
# succeed — proven by the complete absence of the give-up message, not by
# any success wording of its own, since the no-peers-yet bootstrap path and
# the ordinary "holding N peer(s)" path are both legitimate successful exits.
jq -nc --arg started "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{started: $started, mode: "push", pid: 1}' > "$wl_mirror.lock.holder"
flock "$wl_mirror.lock" sleep 2 &
wl_holder_parent=$!
sleep 0.2
wl_holder_child="$(pgrep -P "$wl_holder_parent" | head -1)"
out="$(sync_as "$wl_home" active fetch STATE_SYNC_FETCH_LOCK_WAIT_SECONDS=10)"
assert_eq "a fetch that waits out an ordinary hold exits 0" "0" "$?"
assert_lacks "…never reporting the lock as contended at all" \
  "another state-sync holds the mirror" "$out"
kill "$wl_holder_parent" "$wl_holder_child" 2>/dev/null; wait "$wl_holder_parent" 2>/dev/null

# --- the default lock wait is clamped to the fetch interval (agent-ops#2748) --
# Deriving the default purely from push_interval_seconds (above) is short
# enough to fit inside fetch's own cadence only while the push interval is
# already the shorter of the two — true of the shipped 5/7-minute split, but
# the schema does not require it: `state_sync_push_minutes` and
# `state_sync_fetch_minutes` are independent `integer, 1..59` keys. That the
# clamp is therefore a no-op at the shipped cadence is a property of
# config.json rather than of this code, so it is stated here rather than
# asserted — a routine change to either key must not fail a test, least of
# all one covering the very push >= fetch configurations this clamp exists
# to make safe.
#
# At a configuration where the push interval is the *longer* of the two, the
# unclamped default (push_interval_seconds, 120s here) would let a fetch wait
# past its own 60s interval — exactly the pile-up agent-ops#2748 describes.
# Proven end to end, with no `STATE_SYNC_FETCH_LOCK_WAIT_SECONDS` override:
# the hold below (90s) outlasts the clamped 60s default but not the
# unclamped 120s one, so a fetch giving up within that window is the clamp
# actually firing, not a coincidence of a short hold.
cl_config="$tmp_dir/clamp-config.json"
jq '.schedule.state_sync_push_minutes = 2 | .schedule.state_sync_fetch_minutes = 1' \
  "$SCRIPT_DIR/config.json" > "$cl_config"

cl_home="$(new_node clamp-node)"
cl_state="$cl_home/.local/state/poetic-agents"
cl_mirror="$cl_home/.cache/poetic-agents/workspaces/.agent-ops-state"
printf '{"ts":"2026-10-30T00:00:00Z","event":"cycle-start"}\n' > "$cl_state/log.jsonl"
out="$(sync_as "$cl_home" active push AGENT_OPS_CONFIG="$cl_config")"
assert_eq "the clamp node's first push exits 0" "0" "$?"

jq -nc --arg started "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{started: $started, mode: "push", pid: 1}' > "$cl_mirror.lock.holder"
flock "$cl_mirror.lock" sleep 90 &
cl_holder_parent=$!
sleep 0.2
cl_holder_child="$(pgrep -P "$cl_holder_parent" | head -1)"
cl_start="$(date +%s)"
out="$(sync_as "$cl_home" active fetch AGENT_OPS_CONFIG="$cl_config")"
cl_rc=$?
cl_elapsed=$(( $(date +%s) - cl_start ))
kill "$cl_holder_parent" "$cl_holder_child" 2>/dev/null; wait "$cl_holder_parent" 2>/dev/null
assert_eq "a fetch giving up against a hold outlasting both intervals still exits 0 — self-clearing" \
  "0" "$cl_rc"
assert_contains "…reporting the contention" \
  "another state-sync holds the mirror — holding for" "$out"
assert_eq "…giving up around the 60s fetch interval, not the longer 120s push interval" "1" \
  "$(( cl_elapsed >= 45 && cl_elapsed < 100 ? 1 : 0 ))"

# --- a single file's redaction failing does not wedge the whole push -----------
# The root cause #1679 traced the incident to: a file `redact_file` cannot
# rewrite used to abort the whole loop under `set -e`, abandoning `find`'s
# process substitution before EOF and deadlocking the run against its own
# unread pipe. A failed redaction is now a warning and a cascade — drop,
# then empty, then abandon the push (the owner's ruling, agent-ops#1703) —
# never a plain skip that lets the file through as it stands.
rc_home="$(new_node redact-failure-node)"
rc_state="$rc_home/.local/state/poetic-agents"
printf '{"ts":"2026-07-20T00:00:00Z","event":"cycle-start"}\n' > "$rc_state/log.jsonl"
printf 'a token ghp_1234567890abcdefXYZ1234 that must still be redacted\n' \
  > "$rc_state/cron.log"
# `sed -i` rewrites a file by creating a new temp file beside it and renaming
# over the original, so it is the *directory's* write permission that has to
# be denied, not the file's own — the file still has to be plainly readable
# for rsync to mirror it there in the first place. `rm -f` needs that same
# directory permission, so it fails here too; truncating the file in place
# needs only the file's own write permission, which rsync carried over as
# 644, so this is the scenario that lands on the "emptied" step, not the
# "dropped" or "abandoned" ones.
mkdir -p "$rc_state/protected"
printf 'this one cannot be rewritten\n' > "$rc_state/protected/unwritable.log"
chmod 555 "$rc_state/protected"
rc_out="$(sync_as "$rc_home" active push)"
rc_rc=$?
chmod 755 "$rc_state/protected"
assert_eq "a push with one unredactable file still succeeds overall" "0" "$rc_rc"
assert_contains "…warning about the one file it could not redact" \
  "WARNING: could not redact" "$rc_out"
assert_lacks "…never committing it unredacted" "committing it unredacted" "$rc_out"
assert_contains "…emptied it instead, since only the directory was unwritable" \
  "emptied it rather than committed unredacted" "$rc_out"
rc_pushed="$tmp_dir/rc-pushed"
git clone --quiet --branch nodes/redact-failure-node "$remote" "$rc_pushed"
assert_eq "…and every other file still got redacted normally" "1" \
  "$(grep -c 'REDACTED-TOKEN' "$rc_pushed/cron.log")"
assert_eq "…the unwritable file reached the branch empty, not unredacted" "0" \
  "$(stat -c%s "$rc_pushed/protected/unwritable.log")"
# rsync's -a carried the source directory's own 555 into the mirror too; put
# back so the whole-tmp_dir cleanup trap at the bottom of this file can
# actually remove it.
chmod -R u+w "$rc_home"

# --- a file redaction fails on but removal succeeds on is dropped -------------
# The cascade's first step, and the one the ruling is named for. It cannot be
# staged with permissions the way the two scenarios either side of it are:
# every permission that stops `sed -i` renaming its temp file over the
# original stops `rm` unlinking it too, so a directory-denial always lands on
# "emptied" instead. Its real triggers are a full disk and a file removed
# between `find`'s stat and `sed -i`'s open — the failure comes from `sed`
# itself while the directory stays perfectly writable. A shim on PATH is the
# staged equivalent: it fails exactly this one file's rewrite and execs the
# real `sed` for every other call, this script's own `sed -n` slices included.
rd_home="$(new_node redact-drop-node)"
rd_state="$rd_home/.local/state/poetic-agents"
rd_bin="$tmp_dir/redact-drop-bin"
mkdir -p "$rd_bin"
cat > "$rd_bin/sed" <<SHIM
#!/usr/bin/env bash
for arg in "\$@"; do
  [[ "\$arg" == *doomed.log ]] && exit 1
done
exec "$(command -v sed)" "\$@"
SHIM
chmod +x "$rd_bin/sed"
printf '{"ts":"2026-07-20T00:00:00Z","event":"cycle-start"}\n' > "$rd_state/log.jsonl"
printf 'a token ghp_1234567890abcdefXYZ1234 that must still be redacted\n' \
  > "$rd_state/cron.log"
printf 'a token ghp_1234567890abcdefXYZ1234 nothing can rewrite\n' \
  > "$rd_state/doomed.log"
rd_out="$(sync_as "$rd_home" active push PATH="$rd_bin:$PATH")"
rd_rc=$?
assert_eq "a push whose redaction fails on one removable file still succeeds" "0" \
  "$rd_rc"
assert_contains "…warning that the file was dropped, not committed unredacted" \
  "dropped from this push rather than committed unredacted" "$rd_out"
rd_pushed="$tmp_dir/rd-pushed"
git clone --quiet --branch nodes/redact-drop-node "$remote" "$rd_pushed"
assert_eq "…the file it could not redact is absent from the branch entirely" "0" \
  "$(test -e "$rd_pushed/doomed.log" && echo 1 || echo 0)"
assert_eq "…and every other file still got redacted normally" "1" \
  "$(grep -c 'REDACTED-TOKEN' "$rd_pushed/cron.log")"

# --- a file that resists redaction, removal AND truncation abandons the push ---
# The cascade's last resort: a file `redact_file` cannot rewrite, `rm -f`
# cannot remove, and truncation cannot empty either. Deny write on the file
# itself, not just its directory, so `: > "$f"` fails the same way `rm -f`
# and `sed -i` already do above.
rc2_home="$(new_node redact-stuck-node)"
rc2_state="$rc2_home/.local/state/poetic-agents"
rc2_mirror="$rc2_home/.cache/poetic-agents/workspaces/.agent-ops-state"
printf '{"ts":"2026-07-20T00:00:00Z","event":"cycle-start"}\n' > "$rc2_state/log.jsonl"
mkdir -p "$rc2_state/stuck"
printf 'this one cannot be redacted, dropped or emptied\n' \
  > "$rc2_state/stuck/wedged.log"
chmod 444 "$rc2_state/stuck/wedged.log"
chmod 555 "$rc2_state/stuck"
rc2_out="$(sync_as "$rc2_home" active push)"
rc2_rc=$?
chmod 755 "$rc2_state/stuck"
chmod 644 "$rc2_state/stuck/wedged.log"
assert_eq "a file that resists drop and truncation both abandons the push" "1" \
  "$rc2_rc"
assert_contains "…warning naming the file as unresolvable, not just unredacted" \
  "could not redact, drop or empty" "$rc2_out"
assert_contains "…logged as a push failure at the redaction loop" \
  "push failed at redaction-loop" "$rc2_out"
assert_eq "…as a state-sync-push-failed event naming that step" "1" \
  "$(jq -c 'select(.event == "state-sync-push-failed" and .step == "redaction-loop")' \
       "$rc2_state/log.jsonl" | wc -l)"
assert_eq "…and the mirror lock's own holder marker is gone, not left behind" "0" \
  "$(test -e "$rc2_mirror.lock.holder" && echo 1 || echo 0)"
assert_eq "…with no branch ever pushed for this node" "0" \
  "$(git ls-remote "$remote" "nodes/redact-stuck-node" | wc -l)"
chmod -R u+w "$rc2_home"

# --- a configured notify-webhook URL is masked too (agent-ops#1721) -----------
# A bearer secret carried in a webhook URL's own *path*
# (`https://hooks.slack.com/services/T…/B…/…`) has no shape any of
# REDACT_SED_ARGS' fixed rules match, so state-sync.sh registers the
# configured value itself (redact_add_literal) before its own redaction pass
# runs — shape (a) from the issue, not a generic webhook-URL pattern (shape
# (b), which the issue explicitly rejected as chasing an open-ended provider
# list). `notify_webhook_url` is not overridable via env the way
# STATE_SYNC_REMOTE etc. are above (CONFIG_FILE resolves relative to
# state-sync.sh's own location with no override flag), so this runs against
# a full copy of the checkout whose own config.json this test controls —
# the same pattern test/publish-dashboard.test.sh's own overrides-app case
# uses for the same reason.
wh_app="$tmp_dir/webhook-app"
mkdir -p "$wh_app"
tar -C "$SCRIPT_DIR" --exclude=.git -cf - . | tar -C "$wh_app" -xf -
jq '.notify_webhook_url = "https://hooks.slack.com/services/T000/B000/xxxxxxxxxxxxxxxxxxxxxxxx"' \
  "$SCRIPT_DIR/config.json" > "$wh_app/config.json"

wh_home="$(new_node webhook-node)"
wh_state="$wh_home/.local/state/poetic-agents"
printf '{"ts":"2026-07-20T00:00:00Z","event":"cycle-start"}\n' > "$wh_state/log.jsonl"
printf 'posting to https://hooks.slack.com/services/T000/B000/xxxxxxxxxxxxxxxxxxxxxxxx failed: 403\n' \
  > "$wh_state/cron.log"
# An unrelated URL of similar shape, planted alongside it: proof this is
# shape (a) — the one configured value — and not shape (b), a generic
# webhook-URL pattern that would also catch a host this node never configured.
printf 'an unrelated URL of similar shape: https://example.test/services/T111/B111/yyyyyyyyyyyyyyyyyyyyyyyy stays put\n' \
  >> "$wh_state/cron.log"

env HOME="$wh_home" AGENT_OPS_ROLE=active NODE_NAME="$(basename "$wh_home")" \
  STATE_SYNC_REMOTE="$remote" "$wh_app/scripts/state-sync.sh" push >/dev/null 2>&1
assert_eq "a push with a configured notify_webhook_url still succeeds" "0" "$?"

wh_pushed="$tmp_dir/webhook-pushed"
git clone --quiet --branch nodes/webhook-node "$remote" "$wh_pushed"
wh_pushed_cron="$(cat "$wh_pushed/cron.log")"
assert_contains "the configured webhook URL is masked" "[REDACTED-WEBHOOK]" "$wh_pushed_cron"
assert_lacks "no raw webhook URL survives" \
  "hooks.slack.com/services/T000/B000/xxxxxxxxxxxxxxxxxxxxxxxx" "$wh_pushed_cron"
assert_contains "…while an unrelated URL of similar shape is left untouched" \
  "https://example.test/services/T111/B111/yyyyyyyyyyyyyyyyyyyyyyyy" "$wh_pushed_cron"

# With the value unset, behaviour is unchanged: no new rule, no regression to
# the existing shape-based redaction (acceptance criterion 3).
wh2_home="$(new_node webhook-unset-node)"
wh2_state="$wh2_home/.local/state/poetic-agents"
printf '{"ts":"2026-07-20T00:00:00Z","event":"cycle-start"}\n' > "$wh2_state/log.jsonl"
printf 'a token ghp_1234567890abcdefXYZ1234 in /home/fixturenode2/secret, no webhook configured\n' \
  > "$wh2_state/cron.log"
wh2_rc="$(sync_as "$wh2_home" active push >/dev/null 2>&1; echo $?)"
assert_eq "a push with no notify_webhook_url configured still succeeds" "0" "$wh2_rc"
wh2_pushed="$tmp_dir/webhook-unset-pushed"
git clone --quiet --branch nodes/webhook-unset-node "$remote" "$wh2_pushed"
wh2_pushed_cron="$(cat "$wh2_pushed/cron.log")"
assert_contains "…and the existing shape-based redaction still applies" \
  "[REDACTED-TOKEN]" "$wh2_pushed_cron"
assert_lacks "…with no [REDACTED-WEBHOOK] rule spuriously firing" \
  "[REDACTED-WEBHOOK]" "$wh2_pushed_cron"

# NOTIFY_WEBHOOK_URL (issue #991) is this credential's actual expected
# source once an installation treats it as a real secret: an operator keeps
# it in .env, never in the tracked config.json, so the redaction it needs
# has to be exercised through that same environment variable, not only
# through config.json's own key above.
wh3_home="$(new_node webhook-env-node)"
wh3_state="$wh3_home/.local/state/poetic-agents"
printf '{"ts":"2026-07-20T00:00:00Z","event":"cycle-start"}\n' > "$wh3_state/log.jsonl"
printf 'posting to https://hooks.slack.com/services/T222/B222/zzzzzzzzzzzzzzzzzzzzzzzz failed: 403\n' \
  > "$wh3_state/cron.log"
sync_as "$wh3_home" active push NOTIFY_WEBHOOK_URL=https://hooks.slack.com/services/T222/B222/zzzzzzzzzzzzzzzzzzzzzzzz >/dev/null
wh3_rc=$?
assert_eq "a push with NOTIFY_WEBHOOK_URL set still succeeds" "0" "$wh3_rc"
wh3_pushed="$tmp_dir/webhook-env-pushed"
git clone --quiet --branch nodes/webhook-env-node "$remote" "$wh3_pushed"
assert_contains "…and NOTIFY_WEBHOOK_URL's own value is masked the same way" \
  "[REDACTED-WEBHOOK]" "$(cat "$wh3_pushed/cron.log")"

# A newline embedded in the configured value cannot poison the shared rule
# set (PR #1727 review): _redact_escape_literal escapes every ERE
# metacharacter and `#`, but not an embedded newline, and a single
# `-e "s#PATTERN#…#g"` sed argument cannot span one — before
# redact_add_literal refused it, one such value broke REDACT_SED_ARGS
# wholesale, disabling even the fixed token-shape rules for every other file
# the same push still had to redact. A JSON `\n` escape in config.json's
# notify_webhook_url survives `cfg` intact, so this is reachable through the
# tracked config, not just an unvalidated environment variable.
nl_app="$tmp_dir/webhook-newline-app"
mkdir -p "$nl_app"
tar -C "$SCRIPT_DIR" --exclude=.git -cf - . | tar -C "$nl_app" -xf -
jq --arg url "$(printf 'https://hooks.slack.com/services/T333/B333/aaa\nbbb')" \
  '.notify_webhook_url = $url' "$SCRIPT_DIR/config.json" > "$nl_app/config.json"

nl_home="$(new_node webhook-newline-node)"
nl_state="$nl_home/.local/state/poetic-agents"
printf '{"ts":"2026-07-20T00:00:00Z","event":"cycle-start"}\n' > "$nl_state/log.jsonl"
printf 'a token ghp_1234567890abcdefXYZ1234 that must still be redacted\n' \
  > "$nl_state/cron.log"
# The same host/path snippet the configured (refused) value carries — proof
# criterion 3's "left unmasked" holds: with the value never registered,
# nothing here should ever become [REDACTED-WEBHOOK].
printf 'posting to https://hooks.slack.com/services/T333/B333/aaa failed too\n' \
  >> "$nl_state/cron.log"
nl_out="$(env HOME="$nl_home" AGENT_OPS_ROLE=active NODE_NAME="$(basename "$nl_home")" \
  STATE_SYNC_REMOTE="$remote" "$nl_app/scripts/state-sync.sh" push 2>&1)"
assert_eq "a push with a newline-embedded config notify_webhook_url still succeeds" "0" "$?"
assert_contains "…and it says so on stderr (agent-ops#1730)" \
  "state-sync: notify_webhook_url contains a newline" "$nl_out"
nl_pushed="$tmp_dir/webhook-newline-pushed"
git clone --quiet --branch nodes/webhook-newline-node "$remote" "$nl_pushed"
nl_pushed_cron="$(cat "$nl_pushed/cron.log")"
assert_contains "…and the existing shape-based token redaction is not poisoned by it" \
  "[REDACTED-TOKEN]" "$nl_pushed_cron"
assert_contains "…while the refused value itself is left unmasked, as documented" \
  "https://hooks.slack.com/services/T333/B333/aaa" "$nl_pushed_cron"
assert_lacks "…never registering a [REDACTED-WEBHOOK] rule for it" \
  "[REDACTED-WEBHOOK]" "$nl_pushed_cron"

# Same gap, reached through NOTIFY_WEBHOOK_URL instead: notify_webhook_url_env_or_empty's
# `^https://` check only anchors the start, so an embedded newline passes it too.
nl2_home="$(new_node webhook-newline-env-node)"
nl2_state="$nl2_home/.local/state/poetic-agents"
printf '{"ts":"2026-07-20T00:00:00Z","event":"cycle-start"}\n' > "$nl2_state/log.jsonl"
printf 'a token ghp_1234567890abcdefXYZ1234 that must still be redacted\n' \
  > "$nl2_state/cron.log"
printf 'posting to https://hooks.slack.com/services/T444/B444/ccc failed too\n' \
  >> "$nl2_state/cron.log"
nl2_out="$(sync_as "$nl2_home" active push \
  "NOTIFY_WEBHOOK_URL=$(printf 'https://hooks.slack.com/services/T444/B444/ccc\nddd')")"
nl2_rc=$?
assert_eq "a push with a newline-embedded NOTIFY_WEBHOOK_URL still succeeds" "0" "$nl2_rc"
assert_contains "…and it says so on stderr (agent-ops#1730)" \
  "state-sync: notify_webhook_url contains a newline" "$nl2_out"
nl2_pushed="$tmp_dir/webhook-newline-env-pushed"
git clone --quiet --branch nodes/webhook-newline-env-node "$remote" "$nl2_pushed"
nl2_pushed_cron="$(cat "$nl2_pushed/cron.log")"
assert_contains "…and the existing shape-based token redaction is not poisoned by it either" \
  "[REDACTED-TOKEN]" "$nl2_pushed_cron"
assert_contains "…while the refused value itself is left unmasked, as documented" \
  "https://hooks.slack.com/services/T444/B444/ccc" "$nl2_pushed_cron"
assert_lacks "…never registering a [REDACTED-WEBHOOK] rule for it" \
  "[REDACTED-WEBHOOK]" "$nl2_pushed_cron"

# --- the deadline itself: a step that runs long is killed and the lock freed ---
# Not a reproduction of the exact race above (which needed a real file
# `redact_file` cannot rewrite, above) — a generically slow redaction pass,
# thousands of trivial files, each costing its own `sed -i` process spawn, is
# a real, deterministic way to make the same loop legitimately take longer
# than a short deadline, which is exactly the safety net regardless of cause
# this deadline exists to be.
dd_home="$(new_node deadline-node)"
dd_state="$dd_home/.local/state/poetic-agents"
dd_mirror="$dd_home/.cache/poetic-agents/workspaces/.agent-ops-state"
printf '{"ts":"2026-07-20T00:00:00Z","event":"cycle-start"}\n' > "$dd_state/log.jsonl"
mkdir -p "$dd_state/wedge"
touch "$dd_state"/wedge/file_{00001..08000}
dd_start="$(date +%s)"
dd_out="$(sync_as "$dd_home" active push STATE_SYNC_PUSH_DEADLINE_SECONDS=2)"
dd_rc=$?
dd_elapsed=$(( $(date +%s) - dd_start ))
assert_eq "a push whose redaction pass runs long exits non-zero" "1" "$dd_rc"
assert_eq "…well inside the deadline it was killed at, not after the full pass" "1" \
  "$(( dd_elapsed < 15 ? 1 : 0 ))"
assert_contains "…naming the deadline as the step that failed" \
  "push failed at redaction-loop-deadline" "$dd_out"
assert_eq "…logged as a state-sync-push-failed event naming the same step" "1" \
  "$(jq -c 'select(.event == "state-sync-push-failed" and .step == "redaction-loop-deadline")' \
       "$dd_state/log.jsonl" | wc -l)"
assert_eq "…and the mirror lock's own holder marker is gone, not left behind" "0" \
  "$(test -e "$dd_mirror.lock.holder" && echo 1 || echo 0)"
# The killed push's own rsync had already staged the 8000 files into the
# mirror before the redaction pass wedged; removing the source directory lets
# the next push's `rsync --delete` clear them out again rather than redacting
# the same slow pile a second time — what this asserts is that the lock is
# free, not that a second giant redaction also finishes in 2s.
rm -rf "$dd_state/wedge"
dd_out2="$(sync_as "$dd_home" active push STATE_SYNC_PUSH_DEADLINE_SECONDS=2)"
assert_eq "…so the very next push is not still shut out by the dead one's lock" "0" "$?"
assert_contains "…and actually completes" "state-sync(push): pushed" "$dd_out2"

printf '\n%s\n' "----------------------------------------"
if (( failures == 0 )); then
  printf 'All assertions passed.\n'
  exit 0
fi
printf '%d assertion(s) failed.\n' "$failures"
exit 1

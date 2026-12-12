#!/usr/bin/env bash
#
# state-sync.sh — publish each node's pipeline memory as its own branch of a
# private GitHub repository, and mirror every peer's back for union reads.
#
# The pipelines' memory lives in state_dir: what has been tried, what is
# blocked, what each cycle cost. Under the multi-active fleet every node is a
# writer, so there is no one state to adopt and no lease to arbitrate who may
# write it — work is arbitrated per item by the claims of requirement 17a
# (lib/claim.sh), and state is per node:
#
#   state-sync.sh push    publish this node's state_dir as the rolling branch
#                         `nodes/<NODE_NAME>` — every node, every few minutes
#                         and at the end of every cycle; contention-free,
#                         because no two nodes share a branch
#   state-sync.sh fetch   materialise every peer's branch under the peers
#                         directory (lib/fleet.sh), where the union readers —
#                         blocked/void extraction, the no-op fingerprint, the
#                         usage-limit cooldown, the fleet dashboard — find
#                         them as ordinary local files
#
# Every mode is a silent no-op when `state_repo` is unset in config.json, so a
# lone node behaves exactly as it did before the fleet existed.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# AGENT_OPS_CONFIG is the test seam, exactly as it is for review-cycle.sh and
# monitor-cycle.sh: cron and the container invoke this bare and get the
# config beside the script.
CONFIG_FILE="${AGENT_OPS_CONFIG:-$SCRIPT_DIR/config.json}"
SCHEMA_FILE="$SCRIPT_DIR/config.schema.json"

# shellcheck source=lib/scratch.sh
. "$SCRIPT_DIR/lib/scratch.sh"
# This run's scratch directory (lib/scratch.sh, requirement 2.5), entered
# before any other library is sourced so that every `mktemp` of this run lies
# inside it; the mirror lock's own EXIT trap below releases it as well.
SCRATCH_DIR=""
trap scratch_release EXIT
scratch_enter state-sync || exit 1

# shellcheck source=lib/config-schema.sh
. "$SCRIPT_DIR/lib/config-schema.sh"
# shellcheck source=lib/fleet.sh
. "$SCRIPT_DIR/lib/fleet.sh"
# shellcheck source=lib/version.sh
. "$SCRIPT_DIR/lib/version.sh"
# shellcheck source=lib/compose-drift.sh
. "$SCRIPT_DIR/lib/compose-drift.sh"
# shellcheck source=lib/image-drift.sh
. "$SCRIPT_DIR/lib/image-drift.sh"
# shellcheck source=lib/updater-health.sh
. "$SCRIPT_DIR/lib/updater-health.sh"
# shellcheck source=lib/toggle.sh
. "$SCRIPT_DIR/lib/toggle.sh"
# shellcheck source=lib/drain.sh
. "$SCRIPT_DIR/lib/drain.sh"
# shellcheck source=lib/mirror-integrity.sh
. "$SCRIPT_DIR/lib/mirror-integrity.sh"
# shellcheck source=lib/mirror-lock.sh
. "$SCRIPT_DIR/lib/mirror-lock.sh"
# shellcheck source=lib/resource-usage.sh
. "$SCRIPT_DIR/lib/resource-usage.sh"
# shellcheck source=lib/redact.sh
. "$SCRIPT_DIR/lib/redact.sh"
# shellcheck source=lib/log-event.sh
. "$SCRIPT_DIR/lib/log-event.sh"
# shellcheck source=lib/disk-space.sh
. "$SCRIPT_DIR/lib/disk-space.sh"
# shellcheck source=lib/role.sh
# `role_declared` alone, for the heartbeat's own `role` field: one
# normalisation of AGENT_OPS_ROLE, shared with the guard that acts on it
# (requirement 2.4), so a peer reading this heartbeat and this node reading
# its own environment reach the same verdict about the same value.
. "$SCRIPT_DIR/lib/role.sh"
# shellcheck source=lib/notify.sh
# `notify_resolve_webhook_url` alone, to resolve the configured notify
# webhook the same way agent-cycle.sh, scripts/publish-dashboard.sh and
# scripts/doctor.sh do (issue #1279), so the value registered for redaction
# below (agent-ops#1721) is the one this node would actually POST to.
. "$SCRIPT_DIR/lib/notify.sh"

usage() {
  cat <<'EOF'
usage: state-sync.sh push|fetch

Publish this node's state_dir as its own branch (`nodes/<NODE_NAME>`) of the
private repository named by `state_repo` in config.json, and mirror the other
nodes' branches back for union reads.

  push      Mirror state_dir into the node's own rolling branch, stamped with
            a heartbeat ({node, role, ts, last_cycle}). Every node pushes —
            an active node publishes its cycles, a standby its liveness.
  fetch     Refresh the local copy of every peer's branch into the peers
            directory (see lib/fleet.sh). Prunes a peer whose branch is gone.

Exit codes: 0 done or nothing to do · 1 failure.

Environment:
  NODE_NAME             this node's name — the branch and heartbeat carry it
                        (defaults to the hostname).
  AGENT_OPS_ROLE        recorded in the heartbeat, normalised by lib/role.sh
                        (`unknown` when unset); gates neither mode.
  STATE_SYNC_REMOTE     override the remote URL (tests point it at a bare repo).
  STATE_SYNC_MIRROR     override the local mirror checkout's location.
  STATE_SYNC_LOCAL_RETAINED
                        override `state_local_cycles_retained` (tests use a
                        small value).
  STATE_SYNC_STREAMS_RETAINED
                        override `state_local_streams_retained` (likewise) —
                        and, forwarded by deploy/docker/compose.yaml from a
                        node's .env, the per-node operator lever for a host
                        whose disk cannot hold the derived count
                        (agent-ops#1826). A positive decimal integer; any
                        other value is ignored with a WARNING and the
                        configured key governs. Like every prune below it
                        acts only where `state_repo` is set, because `push`
                        is what prunes (agent-ops#1936).
  STATE_SYNC_PUSH_DEADLINE_SECONDS
                        override the redaction loop's deadline, normally one
                        push interval (tests use a small value).
  STATE_SYNC_FETCH_LOCK_WAIT_SECONDS
                        override how long `fetch` waits for a held mirror
                        lock before giving up, normally the shorter of one
                        push interval and one fetch interval (tests use a
                        small value).
  STATE_SYNC_MIN_FREE_WORKSPACE_BYTES
                        override `min_free_workspace_bytes` (tests only).
  STATE_SYNC_FREE_KB    override the free-space reading `push` takes of
                        state_dir's filesystem for the disk-pressure prune
                        below (tests only — a real push always reads it via
                        lib/disk-space.sh).
EOF
}

MODE=""
case "${1:-}" in
  push|fetch) MODE="$1"; shift ;;
  -h|--help) usage; exit 0 ;;
  "") usage >&2; exit 64 ;;
  *) echo "state-sync: unknown mode: $1" >&2; usage >&2; exit 64 ;;
esac
if [[ $# -gt 0 ]]; then
  echo "state-sync: unexpected argument: $1" >&2
  exit 64
fi

say() { printf '%s state-sync(%s): %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$MODE" "$*"; }

expand_home() {
  local p="$1"
  [[ "$p" == "~"* ]] && p="$HOME${p:1}"
  printf '%s\n' "$p"
}
# config_defaults (issue #197) is the only place a default is written: every
# key config.schema.json declares a `default` for reads as fully populated
# below, with no `// literal` of its own to drift from the schema's.
DEFAULTED_CONFIG="$(config_defaults "$CONFIG_FILE" "$SCHEMA_FILE")"
cfg() { jq -r "$1" <<<"$DEFAULTED_CONFIG"; }

state_repo="$(cfg '.state_repo')"
# Unconfigured is not a failure: it is a single-node operation, which is what
# this one was until the fleet existed.
[[ -n "$state_repo" ]] || exit 0

state_dir="$(expand_home "$(cfg '.state_dir')")"
workspace_root="$(expand_home "$(cfg '.workspace_root')")"
cycles_retained="$(cfg '.cycles_retained')"
local_retained="${STATE_SYNC_LOCAL_RETAINED:-$(cfg '.state_local_cycles_retained')}"
# The one of these overrides an operator sets from `.env` (agent-ops#1826),
# so the one checked before it reaches bash arithmetic: `(( retained >= 1 ))`
# on a word such as `auto` fails as an unbound variable under `set -u` and
# ends every push before the pressure valve and the heartbeat, a malformed
# number (`20.5`, `08`, `2d`, `20# note`) collapses the count to 1, and a
# leading zero is read as octal. A value that is not a positive decimal
# integer is ignored, with a warning, in favour of the configured key — the
# fall-back agent-cycle.sh already gives a malformed NOTIFY_WEBHOOK_URL.
# `scripts/doctor.sh` reports the same verdict ahead of any push.
streams_retained="$(cfg '.state_local_streams_retained')"
if [[ -n "${STATE_SYNC_STREAMS_RETAINED:-}" ]]; then
  if [[ "$STATE_SYNC_STREAMS_RETAINED" =~ ^[1-9][0-9]{0,8}$ ]]; then
    streams_retained=$(( 10#$STATE_SYNC_STREAMS_RETAINED ))
  else
    say "WARNING: STATE_SYNC_STREAMS_RETAINED='$STATE_SYNC_STREAMS_RETAINED' is not a positive integer — ignoring it; state_local_streams_retained ($streams_retained) governs"
  fi
fi
min_free_workspace_bytes="${STATE_SYNC_MIN_FREE_WORKSPACE_BYTES:-$(cfg_int '.min_free_workspace_bytes')}"
[[ "$min_free_workspace_bytes" =~ ^[0-9]+$ ]] || min_free_workspace_bytes=0

# A bearer secret carried in a webhook URL's own path (agent-ops#1721) — none
# of REDACT_SED_ARGS' shape rules match it — registered once, before any
# redaction pass below runs, so it is masked in whatever this push commits
# exactly as a token or a home path already is. A no-op when unset. Resolved
# the same way agent-cycle.sh and scripts/publish-dashboard.sh do, including
# NOTIFY_WEBHOOK_URL's non-public, per-node source (issue #991).
notify_webhook_url_env="$(notify_webhook_url_env_or_empty "${NOTIFY_WEBHOOK_URL:-}")"
notify_webhook_url="$(notify_resolve_webhook_url "$(cfg '.notify_webhook_url')" \
  "$(cfg '.escalation_webhook_url')" "$notify_webhook_url_env")"
# agent-ops#1730: redact_add_literal (below) silently no-ops on a
# newline-bearing value — correctly, since a single sed rule cannot span one
# — but that leaves the value unredacted with nothing operator-visible
# saying so.
if [[ -n "$notify_webhook_url" && "$notify_webhook_url" == *$'\n'* ]]; then
  echo "state-sync: notify_webhook_url contains a newline — leaving it unmasked this push; the existing token-shape redaction still applies" >&2
fi
redact_add_literal "$notify_webhook_url"
# Minutes → seconds: lib/updater-health.sh's own contract takes a threshold
# in seconds, never a config key of its own (agent-ops#603, following
# image_behind_grace_hours' shape — the judgement lives one layer up from
# the library, not baked into it). Converted in jq rather than `$(( ))`
# because the schema types the key `number`, so a node may legitimately
# configure `7.5` — which bash arithmetic cannot evaluate at all, and this
# script runs under `set -e`, so the node would stop publishing a heartbeat
# entirely over a legal config value.
updater_stuck_after_seconds="$(cfg '.updater_stuck_after_minutes * 60 | floor')"
# The bound on a legitimate defer streak: past the longer of the two lock
# staleness windows, watchtower-pre-update.sh's own held_by() would no longer
# honour either lock, so a defer streak that has outlived both is no longer
# "a cycle in flight" — it is the same "stuck" fault an unresolved allow is.
# Mirrors the hook's own simple `// 4`/`// 6` defaults (config.json read
# directly there, not the derived value acquire_lock uses) rather than
# re-deriving them, since this is bounding the same hook's own behaviour.
updater_defer_stuck_after_seconds="$(cfg \
  '([.lock_stale_after // 4, .repository_review.lock_stale_after // 6] | max) * 3600 | floor')"

# One push interval in seconds (agent-ops#1377): the age past which an
# `index.lock` in the mirror can no longer belong to a live git — this script
# is the only writer of that index, and it runs once per interval. The same
# jq conversion as above, for the same `set -e` reason.
push_interval_seconds="$(cfg '.schedule.state_sync_push_minutes * 60 | floor')"

# One fetch interval in seconds, for the same reason as push_interval_seconds
# above: the bound a fetch's own lock wait (below) must never outlast
# (agent-ops#2748).
fetch_interval_seconds="$(cfg '.schedule.state_sync_fetch_minutes * 60 | floor')"

# How long a fetch waits for a held mirror lock before giving up
# (agent-ops#2745): unlike two pushes racing the same operation — where
# `mirror_lock`'s own header reasons that the loser has nothing to add that
# the winner will not, so giving up immediately is correct — a fetch that
# loses the race has something nothing else supplies: the refreshed peer
# view is its own, and the winning push's "nothing to add" does not apply.
# Fetch runs every `schedule.state_sync_fetch_minutes` (7 by default) with
# no retry of its own, so one lost race it gives up on instantly already
# costs a whole fetch interval — measured on poetic-1/poetic-2 as the
# dominant cause of `pager-evaluation-skipped`/`peer-view-stale`: ordinary
# push holds observed there run from roughly 100s to a little over 200s,
# comfortably inside one push interval, so waiting that long lets fetch
# ride out the same ordinary holds `mirror_lock` already calls routine
# rather than skipping its own interval over them. The default is clamped to
# `fetch_interval_seconds` too (agent-ops#2748): deriving the wait from
# `push_interval_seconds` alone is only ever short enough on its own at
# configurations where the push interval is already shorter than the fetch
# interval — true of the shipped 5/7 split, but not of every
# `schedule.state_sync_push_minutes`/`state_sync_fetch_minutes` pair the
# schema allows, and without this clamp a longer push interval lets waiting
# fetches pile up faster than cron starts new ones.
# `STATE_SYNC_FETCH_LOCK_WAIT_SECONDS` overrides the whole computation for
# tests, the same way `STATE_SYNC_PUSH_DEADLINE_SECONDS` below does.
fetch_lock_wait_seconds="${STATE_SYNC_FETCH_LOCK_WAIT_SECONDS:-$(( push_interval_seconds < fetch_interval_seconds ? push_interval_seconds : fetch_interval_seconds ))}"

# The redaction loop's own deadline (agent-ops#1679): the same one push
# interval used above — long enough to cover an ordinary push (measured in
# the low seconds even at hundreds of megabytes; three consecutive pushes
# completed inside single-digit minutes of each other on ockham-2 the day
# this wedged), short enough that a wedge inside it still releases the
# mirror lock within the gap between two scheduled pushes rather than
# holding it indefinitely. `STATE_SYNC_PUSH_DEADLINE_SECONDS` overrides it
# for tests, the same way `STATE_SYNC_LOCAL_RETAINED`/`STATE_SYNC_STREAMS_RETAINED`
# already do.
push_deadline_seconds="${STATE_SYNC_PUSH_DEADLINE_SECONDS:-$push_interval_seconds}"

node_name="${NODE_NAME:-$(hostname)}"
node_name="${node_name//[^A-Za-z0-9._-]/-}"
state_branch="nodes/$node_name"
remote_url="${STATE_SYNC_REMOTE:-https://github.com/$state_repo.git}"
mirror="${STATE_SYNC_MIRROR:-$workspace_root/.agent-ops-state}"
# A push recorded under a name nobody chose — the container's own hostname,
# meaningless to every peer reading it back — must never land in shared
# state (agent-ops#2421: a test run directly inside a node container with no
# NODE_NAME set published its throwaway state as a new fleet node, which
# paged forever). Keying the refusal on NODE_NAME alone missed the
# neighbouring shape where a `docker exec` into a *live* node container
# inherits NODE_NAME from compose.yaml, sailing through unrefused while
# pushing a test's throwaway state over the real node's own branch
# (agent-ops#2449). The refusal therefore keys on AGENT_OPS_SCHEDULER_RUN,
# set by exactly two things, both of them the scheduler itself: each cycle
# entry point's own top (agent-cycle.sh, review-cycle.sh, monitor-cycle.sh)
# exports it before any code path that can reach a push, and supercronic's
# crontab sets it for every job it fires (deploy/docker/crontab.tmpl's
# environment block) — which this script's own `push` line needs, being a
# scheduled job in its own right that passes through none of the three.
# What never sets it is a *container's* declared environment — not
# compose.yaml, not a test harness's `docker run -e …` — which is the whole
# point: a `docker exec` session inherits that environment, NODE_NAME
# included, but never a crontab's, so a bare invocation inside the image
# still carries no marker whatever NODE_NAME it inherited.
# STATE_SYNC_CONTAINER_SENTINEL
# overrides the sentinel path for the test suite, the same seam
# lib/compose-drift.sh and scripts/cgroup-parent-setup.sh use for the same
# question. Fetch is unaffected: it only reads node_name to exclude this
# node's own branch from the peers it materialises, never to publish one.
refuse_fallback_node_name() {
  local sentinel="${STATE_SYNC_CONTAINER_SENTINEL:-/.dockerenv}"
  if [[ -e "$sentinel" && -z "${AGENT_OPS_SCHEDULER_RUN:-}" ]]; then
    say "WARNING: refusing to push — not invoked by the scheduler inside the node image; publishing under the hostname ($node_name) would create a fleet node nobody configured"
    return 1
  fi
  return 0
}
peers_dir="$(fleet_peers_dir "$workspace_root")"

# --- What is memory and what is merely local ---------------------------------
# Excluded from the branch in both directions:
#
#   the locks       a copied lock.json is a lock no process holds; peers read
#                   logs, never locks. `roll-pending.json` (agent-ops#1096)
#                   travels the same way and for the same reason: it is this
#                   node's own instruction to its own watchtower hook to
#                   allow an update despite its own lock, for a window only
#                   this node's own cycle boundary can have earned — a copy on
#                   a peer would tell that peer's hook to allow a roll nothing
#                   about that peer actually asked for.
#   this script's   `state-sync.log` is where a node records its own
#   own log          replication; replicating it would be a node describing
#                   another node's description of itself.
#   the dashboard   `dashboard/` is generated from the state beside it, and the
#                   logs and caches beside it (`dashboard.log`,
#                   `dashboard-server.log`, `.dashboard-github.json`,
#                   `.dashboard-claims.json`, `.dashboard-tick-cost`) are one
#                   node's rendering machinery. Each node republishes its own
#                   page from the union it fetches; copying the pixels would
#                   be copying a derivative of what we are already copying.
#   the image-drift `.image-drift-cache.json` is this node's own last read of
#   cache            the registry (lib/image-drift.sh) — a peer's copy of it
#                   would answer for a registry query nobody there ran, not
#                   for that peer.
#   the publication `.state-sync-published.json` (agent-ops#602) is this
#   cache            node's own read-back of what the shared state holds for
#                   its own branch — a peer's copy of it would answer for a
#                   fetch nobody there ran, on the identical reasoning as
#                   the image-drift cache above. Unlike `.stage-health.json`
#                   below, no peer ever needs this node's own answer to "am
#                   I fresh" — a peer already judges this node by this
#                   node's `heartbeat.json` `ts`, which a failed push simply
#                   never advances — so nothing folds it into the heartbeat
#                   either; it exists purely for this node's own dashboard
#                   and doctor.sh to read back its own published state
#                   instead of trusting its own clock.
#   the stage-      `.stage-health.json` (lib/stage-health.sh, agent-ops#662)
#   health snapshot  is excluded as a raw file for the same reason
#                   `.doctor-status.json` is — a peer's copy of the file
#                   itself would answer for a computation nobody there ran —
#                   but this verdict does need to reach peers, which is the
#                   whole point of #662: a fleet dashboard that can only see
#                   this node's own stages is no better than `--status` run
#                   locally. So its *content* travels a different way, the
#                   same one `compose`/`image`/`switch` already use below:
#                   folded into `heartbeat.json`, this node's own verdict
#                   about itself, published like any other fact only this
#                   node can state. `.doctor-status.json`'s own *verdict*
#                   travels the identical way as of agent-ops#1278:
#                   lib/pager.sh's `verdict-unanimous` invariant is the first
#                   reader anywhere that needs a peer's doctor verdict, not
#                   only this node's own. As of agent-ops#1397 a *bounded*
#                   `fails` travels with it — the first three entries, each
#                   truncated — because a verdict with no failing check named
#                   sent someone node-hunting for `.doctor-status.json` by
#                   hand to learn what every node was already saying (#1398).
#                   Bounded is the whole point, and the reason the array did
#                   not travel before: unbounded diagnostic prose in a file
#                   the whole fleet re-fetches every
#                   `schedule.state_sync_fetch_minutes` is a cost with no
#                   ceiling, whereas three truncated lines are the smallest
#                   thing that names the check. `warns`/`skips` stay local —
#                   nothing off-node reads them — and so does `token_expiry`,
#                   because a credential's expiry date has no reader off the
#                   node that holds the credential.
#   the review       `.review-stage-health.json` (agent-ops#996,
#   pipeline's own    `docs/spec/review/requirements.md` R19) is `.stage-health.
#   stage-health      json`'s sibling for the review pipeline's own
#   snapshot          `project-reviewer` stage, excluded as a raw file for the
#                   identical reason — a peer's copy would answer for a
#                   computation nobody there ran — with its verdict folded
#                   into `heartbeat.json` as `review_stage_health` instead.
#   the stage       `*.stream.jsonl` is a stage's whole event stream, every
#   streams          message and every tool result (lib/stage-run.sh). It is
#                   local forensics and, while the stage runs, its liveness
#                   signal — neither of which is a fact about this node that
#                   a peer needs. The size is what makes it a hard exclusion
#                   rather than a preference: a stage's `.out` is one JSON
#                   object, but its stream runs to megabytes, and the mirror
#                   holds `cycles_retained` cycles across four branches with
#                   the whole history in git. What a peer reads — the result
#                   envelope — is published as `<stage>.out` exactly as
#                   before.
#   the fleet-log   `.fleet-log.jsonl` is the union of every node's
#   snapshot         `log.jsonl` as one cycle saw it, materialised into that
#                   cycle's own directory (`fleet_logs`, lib/fleet.sh) and
#                   read only by the cycle that wrote it. Publishing it would
#                   send a peer a derivative of the very logs it is already
#                   being sent — and one copy of it per retained cycle,
#                   `cycles_retained` of them, each the size of the whole
#                   fleet's history to that point (agent-ops#763).
#   .git            the mirror's own repository, which lives at the same root.
#
# Everything else — log.jsonl, review-log.jsonl, revert-rate.jsonl, cycles/,
# reviews/, disabled.json, the cron logs — is the node's contribution to the
# fleet's memory and is published.
#
# The two per-cycle exclusions — the stage streams and the fleet-log snapshot
# — have to be stated twice, once here and once in the cycles filter file
# below, because the cycle directories are transferred by a second rsync whose
# `--filter` rules these `--exclude`s do not reach. The comment is here rather
# than there so the two do not drift.
EXCLUDES=(
  --exclude=.git
  --exclude=lock.json
  --exclude=review-lock.json
  # monitor-lock.json (monitor-cycle.sh, agent-ops#1284): a lock file is
  # meaningful only in the PID namespace that minted it, exactly as the two
  # above are. `monitor-log.jsonl` is deliberately absent from this list —
  # the fleet unions it to decide whose turn the daily monitor run is and
  # when the last report was written, so it must travel, the same as
  # `review-log.jsonl`.
  --exclude=monitor-lock.json
  # .<basename>.jsonl.lock (lib/fleet.sh's fleet_repair_log,
  # lib/log-event.sh's log_event_append, agent-ops#1196): the lock a repair
  # and a locked append into one of `state_dir`'s JSONL logs take against each
  # other, one per log, created by the redirection that opens it — so it
  # exists on every node whether or not a repair ever had anything to do. A
  # lock file, meaningful only in the namespace that minted it, on exactly the
  # reasoning the three above carry: peers read logs, never locks. Globbed
  # rather than enumerated because the name is derived from each log's own
  # basename, so a JSONL log added later is covered without a second edit
  # here; the logs themselves (`log.jsonl`, `review-log.jsonl`,
  # `monitor-log.jsonl`, `revert-rate.jsonl`) are deliberately absent from
  # this list, since the fleet unions every one of them.
  --exclude=/.*.jsonl.lock
  # .lock-stale-after-sec-cache (agent-cycle.sh, requirement 1,
  # agent-ops#2321): this node's own read-back of the `lock_stale_after_sec`
  # its last cycle derived, so the pre-lock freshness check can see the real
  # threshold before the derivation that produces it has run again. A
  # memoisation of this node's own computation, read by nobody else — local
  # on the same reasoning as .image-drift-cache.json below, and unlike the
  # verdicts there, it has nothing to fold into the heartbeat either: a peer
  # derives the same number for itself every cycle it runs.
  --exclude=.lock-stale-after-sec-cache
  --exclude=roll-pending.json
  --exclude=dashboard.lck
  --exclude=dashboard.log
  --exclude=dashboard-server.log
  --exclude=state-sync.log
  # doctor.log and its structured sibling (scripts/doctor.sh --unattended,
  # agent-ops#543): the hourly pass is local to this node the same way
  # dashboard.log and .image-drift-cache.json below are — nothing reads
  # either file itself from a peer, so neither travels as a raw file. Its
  # own verdict does now reach peers (agent-ops#1278), the same way
  # .stage-health.json's does: folded into heartbeat.json, not published as
  # this file.
  --exclude=doctor.log
  --exclude=.doctor-status.json
  --exclude=.stage-health.json
  --exclude=.review-stage-health.json
  # .compose-reconcile.json (lib/compose-reconcile.sh, the `reconciler`
  # service): this node's own record of what its compose reconciler last did
  # to its own compose.yaml — a fact about one host's deployment file, which
  # on a peer would answer for a file that is not there. Local on the same
  # reasoning as .stage-health.json above, and like it, its *verdict* does
  # reach peers: folded into heartbeat.json's `compose_reconcile` below,
  # beside the `compose` drift verdict it acts on.
  --exclude=.compose-reconcile.json
  # compose-apply.log (the same library): what the sibling container that runs
  # an apply printed, kept on the node because on the apply that replaces the
  # reconciler itself there is nowhere else for it to go — the client capturing
  # it dies with that container. It is one host's Compose output about one
  # host's deployment file, so a peer holding it would be holding a diagnosis
  # of a machine it cannot see; the *fact* of a failed apply already travels,
  # in the `compose-reconcile-deferred` event and the verdict's own `detail`.
  --exclude=compose-apply.log
  # revert-rate.log (scripts/publish-revert-rate.sh, agent-ops#579): the
  # daily pass's own text output, local to this node on the same reasoning
  # as doctor.log above. Its structured sibling, revert-rate.jsonl, is
  # deliberately absent from this list — every node's own rows are the
  # fleet-wide data the revert-rate dashboard panel unions, the same as
  # log.jsonl, so it must travel.
  --exclude=revert-rate.log
  # revert-rate-cumulative-state.json (TD-PPagop-26082204): this node's own
  # memoisation of the cumulative-since-baseline pass's settled aggregate —
  # a cache of what this node has already mined, not a fact about the fleet
  # a peer would read, so it stays local on the same reasoning as
  # .doctor-status.json above.
  --exclude=revert-rate-cumulative-state.json
  # tech-debt-archive.log (scripts/publish-tech-debt-archive.sh, agent-
  # ops#878): the daily pass's own text output, local to this node on the
  # same reasoning as doctor.log above — unlike revert-rate.log, it has no
  # structured sibling at all, since what it publishes lands in the state
  # repository's own `tech-debt-archive/` tree directly, not in a local
  # file this replication would otherwise need to carry.
  --exclude=tech-debt-archive.log
  # wake-poll.log (scripts/wake-poll.sh, requirement 54, issue #613): the
  # wake poller's own text output, local to this node on the same reasoning
  # as doctor.log above — and the fastest-growing of them, a line every
  # schedule.wake_poll_minutes. Its one structured record, the
  # `wake-poll-triggered` event, is written to log.jsonl, which does travel,
  # so a peer reading the union still sees every wake this node decided on.
  --exclude=wake-poll.log
  # resource-usage.log (scripts/collect-resource-usage.sh, requirement 55,
  # D14, issue #606): the sampler's own text output, local to this node on
  # the same reasoning as doctor.log above. Its structured samples
  # (.resource-samples.jsonl, excluded further up) and the derived report
  # folded into heartbeat.json's `resources` field are what actually
  # travel.
  --exclude=resource-usage.log
  --exclude=.dashboard-github.json
  --exclude=.dashboard-tick-cost
  --exclude=.dashboard-payload
  --exclude=/.dashboard-cycle-cache/
  --exclude=/.dashboard-cyclerows-cache/
  --exclude=.dashboard-claims.json
  --exclude=.image-drift-cache.json
  --exclude=.state-sync-published.json
  # .mirror-rebuild-state.json (lib/mirror-integrity.sh, agent-ops#604): this
  # node's own durable record of whether/when it last discarded and rebuilt
  # its state-sync mirror — memoisation like .image-drift-cache.json above,
  # published to peers only as the heartbeat's `mirror` verdict below, never
  # as this raw file.
  --exclude=.mirror-rebuild-state.json
  # labels-ensured/ (lib/labels.sh's _labels_stamped, agent-ops#687):
  # per-(repo, role) rate-limit stamp files, local to this node on the same
  # reasoning as .image-drift-cache.json above — no peer reads another
  # node's stamps, and a stamp restored from the fleet state branch would
  # carry a checkout-fresh mtime, silently deferring that node's next ensure
  # of every repository by a full interval.
  --exclude=labels-ensured/
  # expensive-gather/ (lib/expensive-gather-cache.sh, requirement 48,
  # agent-ops#1086): this node's own cache of each configured repository's
  # last expensively-gathered bands, local to this node on the same
  # reasoning as labels-ensured/ above — no peer reads another node's cache,
  # and expensive_gather_pick_repo keys entirely on cache-file mtime, so a
  # cache restored from the fleet state branch would carry a checkout-fresh
  # mtime, making every repository look freshly read and deferring this
  # node's next real gather of each one by a full rotation while it keeps
  # serving the restored (arbitrarily stale) snapshots.
  --exclude=/expensive-gather/
  # updater-ledger/ (deploy/docker/watchtower-pre-update.sh,
  # lib/updater-health.sh, agent-ops#603): this node's own record of its
  # pre-update hook's invocations, keyed by container — a peer's copy of it
  # would answer for invocations against nobody's containers there, on the
  # same reasoning as .image-drift-cache.json above. Its *verdict* does reach
  # peers, folded into the heartbeat's own `updater` field below, exactly as
  # `stage_health`'s raw file is excepted the same way one entry up.
  --exclude=/updater-ledger/
  # gh-shim/http-cache/ (lib/gh-shim.sh, requirement 2.0e, agent-ops#1084):
  # this node's own stored HTTP response bodies, keyed by the exact argv that
  # fetched them — the largest thing under state_dir by some distance (one
  # entry per distinct `gh api` GET this node has made, each holding a whole
  # response), and the fastest-churning, since every fresh read rewrites one.
  # Local to this node on the same reasoning as .image-drift-cache.json
  # above: it answers for reads nobody on the peer made. The ledger and
  # budget.json beside it are deliberately absent from this list — the
  # ledger is fleet-wide telemetry scripts/github-budget-report.sh unions
  # across nodes, and budget.json is a reading of the shared bucket, so both
  # must travel. The lock files are this node's own, like lock.json above.
  --exclude=/gh-shim/http-cache/
  --exclude=/gh-shim/*.lock
  # wake-poll/ (scripts/wake-poll.sh, requirement 54, issue #613): this
  # node's own stored ETags, one per (repo, endpoint) it polls — local to
  # this node on the same reasoning as labels-ensured/ above: no peer reads
  # another node's copy, each node polls and wakes independently, and the
  # cadence is cheap enough (a `304` costs nothing against the rate-limit
  # budget) that there is nothing here worth the replication.
  --exclude=/wake-poll/
  --exclude=*.stream.jsonl
  --exclude=.fleet-log.jsonl
  --exclude=/dashboard/
  # .node-health-ratelimit-cache.json (scripts/node-health.sh, requirement
  # 58, issue #608): this node's own cached `/rate_limit` read for its
  # readiness check — a peer's copy would answer for a forge budget nobody
  # on that peer read, on the same reasoning as .image-drift-cache.json
  # above. Never published as a verdict either, unlike that file's own
  # image drift: readiness is answered live, on demand, never folded into
  # the heartbeat.
  --exclude=.node-health-ratelimit-cache.json
  # .node-alive (deploy/docker/crontab.tmpl, requirement 57, issue #608):
  # the liveness marker a dedicated crontab line touches every minute — a
  # peer's copy would carry a checkout-fresh mtime and answer for *its*
  # replication lag, not for whether that peer's own supercronic is still
  # firing jobs, on the same reasoning labels-ensured/ above gives for a
  # mtime-keyed local marker.
  --exclude=.node-alive
  # .resource-samples.jsonl / .resource-usage-state.json / .resource-usage.lock
  # (scripts/collect-resource-usage.sh, requirement 55, D14, issue #606):
  # this node's own raw CPU/memory/network/disk samples and the small
  # last-cumulative-reading cache they are derived from — a peer's copy
  # would answer for a container that is not there, on the same reasoning
  # as .image-drift-cache.json above. The *derived* report reaches peers
  # instead, folded into heartbeat.json's `resources` field below
  # (scripts/resource-budget-report.sh, a summary never a series), exactly
  # as `stage_health`'s raw file is excepted the same way further up.
  --exclude=.resource-samples.jsonl
  --exclude=.resource-usage-state.json
  --exclude=.resource-usage.lock
  # viewer-probe/ (scripts/collect-viewer-probe.sh, the `viewer-probe`
  # sidecar, owner decision #1358): this node's own intermediate — the
  # viewer-vantage probe taken from inside its own tailscale sidecar's
  # namespace, on its way into host-facts/<node>.json. It reaches the fleet
  # folded into that file (lib/host-facts.sh's host_facts_viewer_probe_fold_json),
  # so it must not also travel as a raw file, on the same reasoning
  # .stage-health.json and .doctor-status.json are excluded above.
  --exclude=/viewer-probe/
)

require() {
  local bin="$1"
  if ! command -v "$bin" >/dev/null 2>&1; then
    say "WARNING: $bin is not on PATH — skipping"
    exit 0
  fi
}

# One state-sync per mirror at a time: the every-few-minutes cron push and the
# end-of-cycle push are the same operation racing on the same checkout, and
# the loser of that race has nothing to add that the winner will not — so a
# push gives up the instant it finds the lock held, the next one along five
# minutes later.
#
# A fetch losing the same race is a different shape (agent-ops#2745): the
# winning push never does a fetch's own work, so a fetch that gives up
# instantly skips its entire interval for nothing a peer will ever see
# published elsewhere. Fetch therefore waits up to `fetch_lock_wait_seconds`
# for the lock rather than failing on the first attempt — long enough to
# ride out an ordinary push, short enough to still give up within its own
# interval against a genuinely wedged holder.
#
# "another state-sync holds the mirror" is only genuinely self-clearing for
# an ordinary slow fetch — a push wedged inside the redaction loop looks
# identical from here otherwise (agent-ops#1679), so the losing side names
# the current holder's own age (lib/mirror-lock.sh's marker, written only by
# the process that actually won the flock) and says so explicitly once that
# age passes one push interval, rather than reporting every contention as
# equally ordinary.
mirror_lock() {
  mkdir -p "$(dirname "$mirror")"
  exec 9>"$mirror.lock"
  local acquired=1
  if [[ "$MODE" == "fetch" ]]; then
    flock -w "$fetch_lock_wait_seconds" 9 || acquired=0
  else
    flock -n 9 || acquired=0
  fi
  if (( ! acquired )); then
    local holder_age
    holder_age="$(mirror_lock_holder_age_s "$mirror")"
    if [[ -n "$holder_age" ]] && (( holder_age > push_interval_seconds )); then
      say "another state-sync holds the mirror — holding for ${holder_age}s, longer than one push interval — may be wedged"
    elif [[ -n "$holder_age" ]]; then
      say "another state-sync holds the mirror — holding for ${holder_age}s — nothing to do"
    else
      say "another state-sync holds the mirror — nothing to do"
    fi
    exit 0
  fi
  mirror_lock_mark_started "$mirror" "$MODE"
  trap 'mirror_lock_clear_started "$mirror"; scratch_release' EXIT
}

# --- The mirror's own git lock files (agent-ops#1377, #2265) ------------------
# `$mirror.lock` above serialises this script's runs; `.git/index.lock` is
# git's, taken by every command that writes the index and left behind by one
# that died mid-write — a container stopped under it, a git the kernel
# OOM-killed. Nothing ever examined it, so on poetic-1 (2026-09-09 to -11, 27
# hours) and poetic-2 (2026-09-13 to -15, three days) every push failed at
# the first index write with `fatal: Unable to create '…/.git/index.lock':
# File exists`, while the push step's own progress lines kept printing, the
# node kept cycling, `--status` read every stage `ok`, and the only node-side
# voice was the doctor's hourly publication check (#602), into a file nothing
# surfaced.
#
# A lock is cleared when three things hold: it exists; it is older than one
# push interval (`schedule.state_sync_push_minutes` — the interval this very
# script runs on, and a live git holds a lock for seconds, so one older than
# the gap between two pushes belongs to a process that is not coming back);
# and no git process is working in the mirror right now. That last is read
# from /proc rather than inferred from the flock, because a git run by hand
# inside the container, or a gc that detached, is not a state-sync run and
# holds no `$mirror.lock`. Where /proc cannot be read the answer is "busy"
# and the lock stays: an orphan that persists is the failure `mirror_write`
# below now names, whereas a live lock removed is a corrupted index.
mirror_git_busy() {
  local p cmd cwd
  [[ -d /proc/self ]] || return 0
  for p in /proc/[0-9]*; do
    [[ "${p#/proc/}" == "$$" ]] && continue
    cmd="$(tr '\0' ' ' < "$p/cmdline" 2>/dev/null)" || continue
    [[ "$cmd" == git\ * || "$cmd" == */git\ * ]] || continue
    cwd="$(readlink "$p/cwd" 2>/dev/null)" || cwd=""
    if [[ "$cwd" == "$mirror" || "$cwd" == "$mirror/"* || "$cmd" == *"$mirror"* ]]; then
      return 0
    fi
  done
  return 1
}

# mirror_clear_stale_locks: the same orphan-clearing `mirror_git_busy` above
# describes, generalised from `.git/index.lock` alone (agent-ops#1377) to
# every lock file a killed git can leave in the mirror. A `fetch --depth 1`
# — both of this script's fetches take `.git/shallow.lock`, not
# `index.lock` — left behind by a killed fetch wedged `ockham-2`'s peer view
# for twelve hours on 2026-10-08, three weeks unnoticed from 2026-10-17, and
# a fourth day from 2026-11-11 to -14 when watchtower's SIGTERM landed on a
# fetch mid-write (agent-ops#2265): nothing cleared `shallow.lock`, and
# `do_fetch` never called the index-lock clearer at all. The same orphan
# also defeats the mirror's own auto-gc (`fatal: failed to run repack`),
# which can hold `.git/packed-refs.lock` or a `.lock` under `.git/refs/` —
# so this runs before every git write in the mirror, from `do_push` and
# `do_fetch` alike, rather than only ahead of a fetch.
mirror_clear_stale_locks() {
  local lock relname now mtime age
  now="$(date +%s)"
  while IFS= read -r -d '' lock; do
    [[ -e "$lock" ]] || continue
    relname="${lock#"$mirror"/.git/}"
    mtime="$(stat -c %Y "$lock" 2>/dev/null)" || mtime="$now"
    age=$(( now - mtime ))
    if (( age <= push_interval_seconds )); then
      say "the mirror's $relname is ${age}s old, within one push interval — leaving it"
      continue
    fi
    if mirror_git_busy; then
      say "WARNING: the mirror's $relname is ${age}s old but a git process is working in the mirror — leaving it"
      continue
    fi
    rm -f "$lock"
    say "WARNING: cleared an orphaned $relname from the mirror (${age}s old, no git process alive)"
    # Into log.jsonl, which replicates, rather than only this script's own
    # log: the event is a fact about this node's publication the fleet
    # should see.
    log_event_append "$state_dir/log.jsonl" cycle "" "$node_name" state-sync-lock-cleared \
      "$(jq -nc --arg file "$relname" --argjson age "$age" '{file: $file, age_s: $age}')"
  done < <(find "$mirror/.git" -maxdepth 1 -name '*.lock' -print0 2>/dev/null; \
           find "$mirror/.git/refs" -name '*.lock' -print0 2>/dev/null)
  return 0
}

# state_sync_push_failed STEP DETAIL
# The `state-sync-push-failed` event: said, and logged to log.jsonl (which
# replicates, rather than only this script's own log — the event is a fact
# about this node's publication the fleet should see) so a push that did not
# push is a failure a human or the doctor can actually find, and supercronic's
# exit-status line stays true. One place both `mirror_write` below and the
# redaction loop's own deadline (agent-ops#1679) build this event, so the two
# cannot drift into different shapes for what is, from log.jsonl's own
# reader's side, the identical fact: a named step didn't finish.
state_sync_push_failed() {
  local step="$1" detail="$2"
  say "WARNING: push failed at $step — $detail"
  log_event_append "$state_dir/log.jsonl" cycle "" "$node_name" state-sync-push-failed \
    "$(jq -nc --arg step "$step" --arg detail "${detail:0:500}" '{step: $step, detail: $detail}')"
}

# mirror_write STEP GIT-ARGS…
# One of the push's writing git commands, run against the mirror. Under
# `set -e` a failure here used to end the run with git's own stderr as the
# only trace — in cron.log, not in any log the fleet reads — and nothing
# named the step, so the "pruned N derived file(s)" lines that print before
# it read as a push that worked (#1377). Now the first `fatal:`/`error:` line
# is said and logged as a `state-sync-push-failed` event, and the run still
# ends non-zero: a push that did not push is a failure, and supercronic's
# exit-status line stays true. git's full stderr is passed through either
# way, so a warning on a successful command (a stale `gc.log` being
# reprinted, say) is not swallowed.
mirror_write() {
  local step="$1" out first; shift
  if out="$(git -C "$mirror" "$@" 2>&1)"; then
    [[ -z "$out" ]] || printf '%s\n' "$out" >&2
    return 0
  fi
  [[ -z "$out" ]] || printf '%s\n' "$out" >&2
  first="$(grep -m1 -E '^(fatal|error):' <<<"$out" || true)"
  [[ -n "$first" ]] || first="$(head -n 1 <<<"$out")"
  [[ -n "$first" ]] || first="git $step exited non-zero with no message"
  state_sync_push_failed "$step" "$first"
  return 1
}

mirror_init() {
  local fresh=0
  if [[ ! -d "$mirror/.git" ]]; then
    fresh=1
    rm -rf "$mirror"
    mkdir -p "$mirror"
    git -C "$mirror" init --quiet
    git -C "$mirror" remote add origin "$remote_url"
  fi
  git -C "$mirror" remote set-url origin "$remote_url"

  # A mirror that already existed has to prove it still deserves the trust a
  # bare directory check used to hand it for free (lib/mirror-integrity.sh):
  # its objects reachable and parseable, and no `gc.log` saying its own
  # garbage collection has failed and given up. A mirror this call just
  # created has nothing to have failed yet, so the check — and any rebuild
  # it might otherwise log — never runs against a fresh init: that
  # first-ever push must stay silent, not report self-healing that never
  # happened.
  if (( ! fresh )) && ! mirror_integrity_ok "$mirror"; then
    say "WARNING: mirror failed its integrity check — discarding and rebuilding from source"
    rm -rf "$mirror"
    mkdir -p "$mirror"
    git -C "$mirror" init --quiet
    git -C "$mirror" remote add origin "$remote_url"
    mirror_record_rebuild "$state_dir"
  fi

  # Whichever of the three paths above the mirror took — kept, created or
  # rebuilt — its object store is bounded by configuration before anything
  # commits into it (lib/mirror-integrity.sh's header has the mechanism):
  # the amend-and-force-push below orphans a whole snapshot every push, and
  # left to git's defaults those snapshots were kept a month by the reflog
  # and then handed, gigabytes at a time, to a `gc --auto` the scheduler's
  # memory ceiling killed. Applied every run rather than only on init, so a
  # mirror that predates this reaches the same state on its next push.
  mirror_configure_store "$mirror"
}

# Newest-first list of the cycle directories worth keeping. Their names are
# UTC timestamps, so lexical order is chronological order.
#
# `sed -n '1,Np'` rather than `head -n N`, and the same at every other site
# that slices a sorted stream: `head` closes the pipe the instant it has its N
# lines, and `sort` — which cannot emit anything before it has read every name
# — is still writing. That is a SIGPIPE, and `pipefail` promotes it to 141 for
# the whole pipeline. `sed` without `q` reads its input to the end, so no
# writer upstream is ever signalled.
#
# This particular site never killed anything, but only by accident of its
# caller: `done < <(kept_cycles)` is a process substitution, and bash discards
# a process substitution's status. The identical shape at `node_meta`'s
# `last_cycle` below sat in a command substitution under `set -euo pipefail`
# instead, and killed roughly half of every node's state pushes for a month
# (#806). Depending on the caller's shape to stay safe is not a property worth
# keeping, so both were rewritten the same way.
kept_cycles() {
  [[ -d "$state_dir/cycles" ]] || return 0
  # Matching prune_local's floor: a nonsense retention value must not turn
  # into `sed -n '1,0p'`, which is an error rather than an empty list.
  local retained="$cycles_retained"
  (( retained >= 1 )) || retained=1
  find "$state_dir/cycles" -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null \
    | sort -r | sed -n "1,${retained}p"
}

# The node's own history is bounded too (TD26072004): without this, a
# long-lived active node accretes one cycle directory an hour forever.
# Newest-first, so the cycle being recorded right now is always kept; the
# floor of 1 keeps a nonsense retention value from deleting it.
prune_local() {
  local dir="$1" retained="$2" doomed pruned=0
  [[ -d "$dir" ]] || return 0
  (( retained >= 1 )) || retained=1
  while IFS= read -r doomed; do
    [[ -n "$doomed" ]] || continue
    rm -rf -- "${dir:?}/$doomed"
    pruned=$(( pruned + 1 ))
  done < <(find "$dir" -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null \
             | sort -r | tail -n "+$(( retained + 1 ))")
  (( pruned > 0 )) && say "pruned $pruned $(basename "$dir") record(s), keeping the newest $retained"
  return 0
}

# record_is_live NAME
# True (exit 0) when the record directory NAME was written by this node's
# running implementation cycle or review run: `lock.json` and
# `review-lock.json` name their holders' pids, a record's name ends in the pid
# that wrote it (`<ts>-<node>-<pid>`, agent-cycle.sh and review-cycle.sh), and
# the two derived-file prunes below spare such a record whatever their count
# says (agent-ops#1826). The lock files are read once per run, not once per
# record. A lock naming a dead pid — a stale lock the next cycle takes over —
# protects nothing: nothing is reading that record any more. `kill -0` is
# meaningful because every writer of these locks runs in this container,
# which is the PID namespace the recorded pid belongs to (the lock's own
# `host` stamp, requirement 1).
live_record_pids=()
live_record_pids_read=0
record_is_live() {
  local name="$1" pid f
  if (( ! live_record_pids_read )); then
    live_record_pids_read=1
    for f in "$state_dir/lock.json" "$state_dir/review-lock.json"; do
      [[ -f "$f" ]] || continue
      pid="$(jq -r '.pid // empty' "$f" 2>/dev/null || true)"
      [[ "$pid" =~ ^[0-9]+$ ]] || continue
      kill -0 "$pid" 2>/dev/null || continue
      live_record_pids+=( "$pid" )
    done
  fi
  for pid in "${live_record_pids[@]}"; do
    [[ "$name" == *"-$pid" ]] && return 0
  done
  return 1
}

# A record directory's *derived* files are bounded far more tightly than the
# record that holds them, and separately from it, because they are a different
# order of size: a cycle directory without them is a handful of kilobytes of
# JSON, while one 47-turn Reviewer stream alone can be megabytes and the
# fleet-log snapshot beside it is the whole fleet's history to that moment.
# Keeping `state_local_cycles_retained` cycles' worth of those would
# trade the node's whole disk for forensics nobody reads past the day of the
# incident, so they go early and the records they belong to stay.
#
# Two files qualify, and the rule is the property they share rather than
# either name: large, purely derived, and read only by the cycle that wrote
# them.
#
#   `*.stream.jsonl`    a stage's whole event stream (lib/stage-run.sh).
#   `.fleet-log.jsonl`  the union of every node's log as that cycle saw it
#                       (`fleet_logs`, lib/fleet.sh).
#
# The second was missing here until agent-ops#763, so it fell through to
# `prune_local` and was kept a thousand deep — 17 GB across one host's two
# nodes and their peer mirrors, growing about a gigabyte a day. Anything
# added to a record directory later that shares those three properties
# belongs in this list too; the disk is the only thing that reports its
# absence, and only once it is already gone.
#
# The cycle or review that wrote a snapshot removes it in its own cleanup
# once the Enabler and the Refiner have read it (agent-ops#1826): it is the
# whole fleet's history to that moment, tens of megabytes and growing with
# that history, and a count of them is a bound on how many are kept, never
# on how large they are. What this prune meets is therefore the snapshot of
# a run that died before its cleanup ran — a KILL, a container stop — which
# is exactly the file this list exists for.
#
# Newest-first with a floor of 1, exactly as `prune_local`, and the record a
# live `lock.json` or `review-lock.json` names is spared whatever the count
# says (`record_is_live`): the cycle running right now must never lose the
# stream its own watchdog is reading, nor the snapshot its own gates are
# still reading back, and being the newest record is no guarantee of that
# once a configured count can fall below the derivation (agent-ops#1826) —
# a cycle that runs for hours is overtaken by every directory a later tick
# leaves behind, one per firing on a node disabled while it runs.
prune_derived() {
  local dir="$1" retained="$2" doomed pruned=0
  [[ -d "$dir" ]] || return 0
  (( retained >= 1 )) || retained=1
  while IFS= read -r doomed; do
    [[ -n "$doomed" ]] || continue
    record_is_live "$doomed" && continue
    while IFS= read -r -d '' f; do
      rm -f -- "$f"
      pruned=$(( pruned + 1 ))
    done < <(find "${dir:?}/$doomed" -maxdepth 1 -type f \
                  \( -name '*.stream.jsonl' -o -name '.fleet-log.jsonl' \) \
                  -print0 2>/dev/null)
  done < <(find "$dir" -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null \
             | sort -r | tail -n "+$(( retained + 1 ))")
  (( pruned > 0 )) && say "pruned $pruned derived file(s) from $(basename "$dir"), keeping those of the newest $retained"
  return 0
}

# redact_mirror_files MIRROR
# do_push's own redaction pass (agent-ops#966), its own function so it can
# run as a background job under `mirror_run_with_deadline` (agent-ops#1679) —
# a plain `while … done < <(find …)` inline in `do_push` cannot be
# backgrounded and killed as a unit the way a function call can.
#
# A single file's redaction failing here — permission denied, the file
# vanished between `find`'s stat and `sed -i`'s open, disk full mid-rewrite —
# used to end the whole loop under `set -e`: the loop was `do_push`'s own
# top-level code, not a condition, so `errexit` unwound the run the instant
# `redact_file` returned non-zero, abandoning the read side of `find`'s
# process substitution before it reached EOF. Bash does not close that
# pipe's read end when a loop exits early — only the shell's own exit does —
# so `find`, part-way through mirroring 339 MB of state on ockham-2 on
# 2026-09-18, blocked writing into a pipe nothing was reading any more, and
# the shell's own `set -e` exit blocked in turn waiting to reap it before it
# could close that pipe and free it: an unwind and an unconsumed process
# substitution deadlocking each other, the seven-hour wedge agent-ops#1679
# reports (the exact trigger — which file, which error — was not recovered
# from the incident; this closes the general hazard the loop's own shape
# creates, whatever specific error trips it). A failed redaction no longer
# unwinds the run where it happens, but nor does it let the file through as
# it stands
# (agent-ops#1703, the owner's ruling on agent-ops#1698's own open question):
# a `redact_file` failure now cascades — `rm -f` the file out of the mirror
# first, since a skipped file costs this node one push interval of its own
# visibility while a secret-shaped string committed to a never-rotated
# repository costs it forever (agent-ops#966). Where the mirror copy sits
# under a directory `sed -i`'s own write-a-temp-file-and-rename could not
# write into either — the removal `rm -f` needs is the same directory
# permission — truncating the file in place is tried next, since that needs
# only the file's own write permission, which `rsync -a` carried over
# unchanged and unrelated to its directory's. Only a file that resists
# every one of these — content survives redaction, removal and truncation
# alike — abandons the push by returning non-zero, which the caller already
# turns into a `state_sync_push_failed` event exactly as a deadline timeout
# does (below): nothing this pass could not rewrite ever reaches the branch
# with its content intact. That last step leaves `find` mid-stream, which
# looks like the shape of the wedge above but is not its mechanism: that one
# was an `errexit` unwind blocked waiting to reap `find` before it could
# close the pipe, whereas a plain `return` lets the shell carry on and this
# function's own subshell — the caller runs it as a background job — exit
# immediately behind it, closing the read end so `find` dies on the broken
# pipe instead of blocking on it. The caller's own deadline still stands
# behind all of this as the safety net regardless of cause.
redact_mirror_files() {
  local mirror="$1" f
  while IFS= read -r -d '' f; do
    redact_file "$f" && continue
    rm -f -- "$f" 2>/dev/null || true
    if [[ ! -e "$f" ]]; then
      say "WARNING: could not redact $f — dropped from this push rather than committed unredacted"
      continue
    fi
    { : > "$f"; } 2>/dev/null || true
    if [[ ! -s "$f" ]]; then
      say "WARNING: could not redact or remove $f — emptied it rather than committed unredacted"
      continue
    fi
    say "WARNING: could not redact, drop or empty $f — abandoning this push"
    return 1
  done < <(find "$mirror" -mindepth 1 -type f -not -path "$mirror/.git/*" -print0)
}

# `prune_derived` above bounds the derived files by a *count*
# (`state_local_streams_retained`) that is sized by the schedule alone, never
# by free space (requirement 1d) — a configured value or
# STATE_SYNC_STREAMS_RETAINED caps it (agent-ops#1826), but a count chosen for
# one disk says nothing about another — so a busy fleet can still grow
# past whatever free space is actually left, exactly as it did on 2026-09-18
# (agent-ops#1678): 200 retained fleet-log snapshots at 45 MB apiece filled
# the host and stood both nodes down for disk before either ever pruned a
# byte of them. `state_local_streams_retained`'s own count is unchanged by
# this function and stays the operator's lever for the *ordinary* case;
# this is the backstop for the case that count cannot see, because a snapshot
# is read only by the cycle that wrote it (the header above) — every one of
# them but the newest already exists purely for after-the-fact diagnosis, so
# deleting older ones under disk pressure costs a live node nothing.
#
# Reads free space through the same functions as the pre-clone stand-down
# (requirement 2.0c, `lib/disk-space.sh`), and against `min_free_workspace_bytes`
# itself — the floor, not the effective threshold that gate derives over it
# from `workspace_headroom_factor` and the largest recorded clone
# (`disk_space_effective_min_bytes`), which needs a union log this push does
# not build. Where the two part company the gate stands cycles down while
# this valve still reads `ok` (agent-ops#1935). Of `state_dir`, not
# `workspace_root`: `state_dir` is where the files this prunes actually live,
# and on this installation the two share one filesystem in any case (the
# 2026-09-18 incident's own host-usage table). A `0` floor (the check
# disabled) makes `disk_space_verdict` return `ok` unconditionally, so this
# is a no-op wherever 2.0c's own gate is a no-op too.
#
# Oldest-first, mirroring `prune_derived`'s own newest-first bias in reverse:
# under pressure the newest cycle's derived files are what a live watchdog or
# gate might still be reading, so they are the last thing this gives up —
# and the record a live lock names is never given up at all, exactly as in
# `prune_derived` — and free space is re-read after every cycle's files come
# off so a node that recovers stops as soon as it is back over the floor
# rather than stripping further than the moment required.
prune_derived_under_pressure() {
  local dir="$1" doomed pruned=0 free_kb
  [[ -d "$dir" ]] || return 0
  (( min_free_workspace_bytes > 0 )) || return 0
  free_kb="${STATE_SYNC_FREE_KB:-$(disk_space_free_kb "$state_dir")}"
  [[ "$(disk_space_verdict "$free_kb" "$min_free_workspace_bytes")" == "low" ]] || return 0
  while IFS= read -r doomed; do
    [[ -n "$doomed" ]] || continue
    record_is_live "$doomed" && continue
    free_kb="${STATE_SYNC_FREE_KB:-$(disk_space_free_kb "$state_dir")}"
    [[ "$(disk_space_verdict "$free_kb" "$min_free_workspace_bytes")" == "low" ]] || break
    while IFS= read -r -d '' f; do
      rm -f -- "$f"
      pruned=$(( pruned + 1 ))
    done < <(find "${dir:?}/$doomed" -maxdepth 1 -type f \
                  \( -name '*.stream.jsonl' -o -name '.fleet-log.jsonl' \) \
                  -print0 2>/dev/null)
  done < <(find "$dir" -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null | sort | head -n -1)
  (( pruned > 0 )) && say "pruned $pruned derived file(s) from $(basename "$dir") under disk pressure (state_dir below min_free_workspace_bytes), oldest cycles first"
  return 0
}

do_push() {
  refuse_fallback_node_name || return 1
  require rsync
  require git
  mirror_lock
  mirror_init
  mirror_clear_stale_locks

  # Bound this node's own history before mirroring any of it: the local cap
  # (`state_local_cycles_retained`) sits deliberately far above the mirror's
  # (`cycles_retained`), so everything the mirror wants is always still here
  # and the machine stays the longer record of the two.
  prune_local "$state_dir/cycles"  "$local_retained"
  prune_local "$state_dir/reviews" "$local_retained"
  prune_derived "$state_dir/cycles"  "$streams_retained"
  prune_derived "$state_dir/reviews" "$streams_retained"

  # The count-based prune above still leaves whatever it retained; if that is
  # more than the host can spare, strip further before this push (or anything
  # after it) tries to write into a full disk.
  prune_derived_under_pressure "$state_dir/cycles"
  prune_derived_under_pressure "$state_dir/reviews"

  # Start from the branch's current tip when there is one — the amend below
  # keeps history a single rolling commit per node.
  if git -C "$mirror" fetch --quiet --depth 1 origin "$state_branch" 2>/dev/null; then
    mirror_write reset reset --quiet --hard FETCH_HEAD
    mirror_write clean clean -qfd
  fi

  # Everything but the cycle directories, which need a filter of their own.
  rsync -a --delete "${EXCLUDES[@]}" --exclude=/cycles/ --exclude=/heartbeat.json \
    "$state_dir/" "$mirror/"

  # The cycles, newest `cycles_retained` only. `--delete-excluded` is what
  # prunes: a cycle that falls out of the keep list is excluded from the
  # transfer *and* deleted from the mirror.
  local filter_file
  filter_file="$(mktemp)"
  # shellcheck disable=SC2064  # expand the path now, while it is still set
  trap "rm -f '$filter_file'" RETURN
  # First rule wins in an rsync filter, so the derived per-cycle files are
  # excluded ahead of the per-cycle includes that would otherwise carry them.
  # With `--delete-excluded` below, this also removes any copy a node
  # published before these rules existed — which for `.fleet-log.jsonl` is
  # every copy on every branch at the time of agent-ops#763.
  printf -- '- *.stream.jsonl\n' >> "$filter_file"
  printf -- '- .fleet-log.jsonl\n' >> "$filter_file"
  while IFS= read -r c; do
    [[ -n "$c" ]] && printf -- '+ /%s/\n' "$c" >> "$filter_file"
  done < <(kept_cycles)
  printf -- '- /*\n' >> "$filter_file"
  mkdir -p "$mirror/cycles"
  rsync -a --delete --delete-excluded --filter="merge $filter_file" \
    "$state_dir/cycles/" "$mirror/cycles/"

  # The heartbeat is why every push moves the branch: it is what lets the
  # fleet dashboard tell a quiet node from a dead one — on a standby (which
  # has no cycles to publish) it is the entire point of the push.
  #
  # It also carries the node's version (lib/version.sh), for the same reason it
  # carries the role: a peer publishes no container and no checkout, so what
  # code it is running is knowable to the rest of the fleet only if it says so
  # itself. Since a roll defers while a cycle is in flight, nodes are routinely
  # on different images, and a dashboard that could not tell them apart could
  # not answer whether a fix had reached the node that needed it.
  #
  # And the compose-drift verdict (lib/compose-drift.sh), on the same
  # reasoning one layer down: the node's compose.yaml lives on its host,
  # where no image roll can update it and nothing but that node can read it
  # (issue #131). The node is the only party that can say whether its own
  # deployment file has fallen behind, so it says so here.
  #
  # And the image-drift verdict (lib/image-drift.sh), for the gap #155
  # writes up: a fleet that is uniformly stale looks identical to a healthy
  # one when nodes are only ever compared with each other, so the verdict
  # against the registry — the one party that actually knows what "newest"
  # means — travels here too. Its cache file lives beside the state this
  # push already reads and is excluded above like the other local caches;
  # sharing it with scripts/publish-dashboard.sh's own reads means the two
  # never pay for the same registry query twice inside its TTL.
  #
  # And the node-scoped switch (lib/toggle.sh's `toggle_switch_summary`,
  # issue #379). Unlike compose.yaml, `disabled.json` itself does replicate
  # in the push below — but a record is not a verdict: whether it is still in
  # force is decided against a clock, and a reader working that out from the
  # replicated file would be a second implementation of the switch, free to
  # disagree with what this node's own `--status` says (requirement 34a). So
  # what travels is the verdict this node reached, through the same call the
  # dashboard's page-top banner reads. The fleet-wide switch needs none of
  # this: it is a flag every node fetches for itself
  # (`fleet/disabled.json`).
  #
  # And the per-stage health verdict (lib/stage-health.sh, agent-ops#662), on
  # the identical shape: `agent-cycle.sh`'s own cleanup already computed and
  # persisted it to `.stage-health.json` this cycle, so what is read here is
  # that finished verdict, not a second computation over this node's log —
  # the file is `null` on a node that has not completed a cycle since
  # upgrading, which the dashboard already renders as no data rather than as
  # healthy.
  #
  # And the review pipeline's own symmetric verdict (agent-ops#996,
  # `docs/spec/review/requirements.md` R19), read from `.review-stage-health.json`
  # exactly as `stage_health` is read from `.stage-health.json` just above —
  # `review-cycle.sh`'s own cleanup writes it, over `review-log.jsonl` rather
  # than `log.jsonl`, so it travels as its own `review_stage_health` field
  # rather than merged into `stage_health`: a node running only the
  # implementation pipeline (or only the review pipeline) carries one of the
  # two as `null`, which is the true state of that node's own stages, not an
  # artefact of folding two pipelines' verdicts into one field.
  #
  # And the mirror-rebuild verdict (lib/mirror-integrity.sh's
  # `mirror_rebuild_verdict`, issue #604): `null` until `mirror_init` above
  # has ever had to discard and rebuild this checkout, else
  # {status:"rebuilt", count, last_rebuilt_at}. A corrupt mirror silently
  # self-healing on every tick would hide a disk that is quietly damaging it
  # on a schedule; publishing the verdict, and bumping `count` on every
  # further rebuild rather than reading the same as the first, is what makes
  # a repeat visible instead of indistinguishable noise.
  #
  # And the updater verdict (lib/updater-health.sh, agent-ops#603):
  # `deploy/docker/watchtower-pre-update.sh` keys its ledger by `$HOSTNAME` —
  # the container's own identity, the same one it stamps into `lock.json`
  # (`host: $host` above `held_by`'s foreign-lock branch) — never by
  # `node_name`, which is `NODE_NAME` or a bare `hostname` fallback and may
  # name the same node under a friendlier string than the container Docker
  # actually created. Reading the ledger under `node_name` here would ask
  # for a file the hook never wrote, and read every node as "not applicable"
  # for ever. `null` until this node has ever been polled by the hook, or —
  # on a fresh roll — for the short window before the replacement's own
  # first poll lands (agent-ops#603, "at least these states" is deliberate:
  # a container that has just been told to go ahead is not yet either
  # rolled or stuck).
  # Newest cycle id. Sliced in bash rather than piped into `head -n 1`, for
  # the reason kept_cycles sets out — and this is the site where it mattered:
  # a command substitution in the current shell, under `set -euo pipefail`, so
  # `sort`'s SIGPIPE became the push's own exit status. `do_push` died here,
  # after taking the mirror lock and fetching but before committing anything,
  # writing not one line to state-sync.log. Measured at 17 of 30 runs on
  # `ockham-container` and 16 of 30 on `ockham-2`: a node replicated its state
  # every 11-20 minutes against the `*/5` the cron entry asks for, and the
  # only evidence anywhere was supercronic's `exit status 141` (#806).
  local last_cycle version_json cycles_newest_first
  cycles_newest_first="$(find "$state_dir/cycles" -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null \
    | sort -r)"
  last_cycle="${cycles_newest_first%%$'\n'*}"
  version_json="$(agent_ops_version "$SCRIPT_DIR")"
  # The switch, plus a drain's own cached progress alongside it (requirement
  # 2.9) — the same drain-state.json a cycle wrote and publish-dashboard.sh
  # reads, so the heartbeat and the dashboard never disagree about how much a
  # drain has left. Omitted outside drain mode, and when the cache's own
  # disabled_at no longer matches the live record's (a stale count from a
  # drain that has since ended or been extended).
  heartbeat_switch_json="$(toggle_switch_summary "$state_dir")"
  if [[ "$(jq -r '.mode' <<<"$heartbeat_switch_json")" == "drain" ]]; then
    heartbeat_drain_cached="$(drain_read_state "$state_dir")"
    if [[ "$heartbeat_drain_cached" != "null" ]] \
       && [[ "$(jq -r '.disabled_at // ""' <<<"$heartbeat_drain_cached")" == "$(jq -r '.since // ""' <<<"$heartbeat_switch_json")" ]]; then
      heartbeat_switch_json="$(jq -c --argjson d "$heartbeat_drain_cached" '. + {drain: $d}' <<<"$heartbeat_switch_json")"
    fi
  fi
  # Resource-budget report (requirement 55, D14, issue #606): this node's
  # own scripts/resource-budget-report.sh, over resources.report_window_hours
  # — the compact per-container/per-volume {latest, median/growth, p95}
  # summary scripts/collect-resource-usage.sh's local samples derive into,
  # never the raw samples themselves (excluded above). `null` rather than
  # an error on a report that could not be read: a node that has not run
  # the collector yet (or has neither container this feature measures) is
  # simply absent from the fleet's resource picture, the same "no evidence
  # is not evidence" degradation the doctor/updater fields above already
  # hold for a record that has not been written yet.
  heartbeat_resources_window_hours="$(cfg_int '.resources.report_window_hours // 24')"
  [[ "$heartbeat_resources_window_hours" =~ ^[0-9]+$ ]] || heartbeat_resources_window_hours=24
  heartbeat_resources_samples=""
  if [[ -r "$state_dir/.resource-samples.jsonl" ]]; then
    heartbeat_resources_samples="$(cat "$state_dir/.resource-samples.jsonl")"
  fi
  heartbeat_resources_window_start="$(jq -nr --argjson secs "$(( heartbeat_resources_window_hours * 3600 ))" \
    '(now - $secs) | todateiso8601' 2>/dev/null)"
  heartbeat_resources_json="$(resource_budget_report "$heartbeat_resources_samples" "$heartbeat_resources_window_start" 2>/dev/null || echo null)"
  # The heartbeat's `role` is the fleet's own record of what this node is
  # running as, and other nodes act on it: `firing-missed`
  # (lib/pager-invariants.sh) exempts a node whose role says `standby`,
  # because a standby's scheduler leaves nothing in the union log to judge.
  # So it is published normalised (`lib/role.sh`, which is the same
  # normalisation requirement 2.4's guard applies before deciding whether to
  # cycle — `ROLE=Active` runs cycles, so it must not read as a standby
  # here), and an undeclared role is published as `unknown` rather than as
  # the guard's fail-closed `standby`: every scheduled process on a node is
  # handed the variable by Compose, so an empty value means a hand run,
  # which knows nothing about the role and should claim nothing.
  heartbeat_role="$(role_declared)"
  jq -nc \
    --arg node "$node_name" \
    --arg role "${heartbeat_role:-unknown}" \
    --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg lc "${last_cycle:-}" \
    --argjson version "$version_json" \
    --argjson compose "$(compose_drift_status)" \
    --argjson image "$(image_drift_status "$version_json" "$state_dir/.image-drift-cache.json")" \
    --argjson switch "$heartbeat_switch_json" \
    --argjson stage_health "$(jq -c '.' "$state_dir/.stage-health.json" 2>/dev/null || echo null)" \
    --argjson review_stage_health "$(jq -c '.' "$state_dir/.review-stage-health.json" 2>/dev/null || echo null)" \
    --argjson compose_reconcile "$(jq -c '.' "$state_dir/.compose-reconcile.json" 2>/dev/null || echo null)" \
    --argjson mirror_rebuild "$(mirror_rebuild_verdict "$state_dir")" \
    --argjson updater "$(updater_status "$state_dir/updater-ledger" "$updater_stuck_after_seconds" \
      "$updater_defer_stuck_after_seconds" "${HOSTNAME:-}" "${AGENT_OPS_SERVICE:-}" || echo null)" \
    --argjson doctor "$(jq -c '{timestamp, verdict,
                                fails: ([(.fails // [])[] | .[0:200]] | .[0:3]),
                                memory_cgroup: (.memory_cgroup // null),
                                memory_cgroup_accepted: (.memory_cgroup_accepted // false)}' \
                          "$state_dir/.doctor-status.json" 2>/dev/null || echo null)" \
    --argjson resources "$heartbeat_resources_json" \
    '{node: $node, role: $role, ts: $ts, last_cycle: $lc, version: $version,
      compose: $compose, compose_reconcile: $compose_reconcile,
      image: $image, switch: $switch,
      stage_health: $stage_health, review_stage_health: $review_stage_health,
      mirror: $mirror_rebuild, updater: $updater,
      doctor: $doctor, resources: $resources}' > "$mirror/heartbeat.json"

  # Redact before committing (agent-ops#966): nothing above stops a token or
  # a home path that reaches a stage's stdout/stderr — a verbose git/curl
  # error, a stray `set -x`, a future bug — from ending up in log.jsonl,
  # review-log.jsonl, a cron log, or a cycle/review transcript, and unlike
  # the dashboard's own payload (lib/redact.sh, scripts/publish-dashboard.sh)
  # nothing was ever applied to what this push commits to the state
  # repository, which keeps it indefinitely and is never rotated. Every
  # ordinary file just staged by the two rsyncs above, and the heartbeat just
  # written, gets the identical pattern set in place; `.git` is excluded
  # because it is the mirror's own object store, not published content.
  #
  # Bounded by a deadline (agent-ops#1679): this loop is exactly where a push
  # wedged for almost seven hours on ockham-2 on 2026-09-18, holding
  # `mirror_lock` the whole time while every fetch read "another state-sync
  # holds the mirror" as if it were an ordinary slow one — indistinguishable,
  # on a standby node whose only publication is its liveness, from a dead
  # node. `mirror_run_with_deadline` (lib/mirror-lock.sh) runs
  # `redact_mirror_files` as a background job of this process and kills its
  # whole tree if it is still running past `push_deadline_seconds` — one push
  # interval by default — so a wedge here releases the lock on its own within
  # that bound rather than holding it for however long it takes a human to
  # notice. This stands regardless of cause: `redact_mirror_files`'s own
  # header names the specific defect this incident's own wedge traced to and
  # fixes it, but the deadline is the safety net for any other cause too.
  local redact_rc=0
  mirror_run_with_deadline "$push_deadline_seconds" redact_mirror_files "$mirror" || redact_rc=$?
  if (( redact_rc == 124 )); then
    state_sync_push_failed "redaction-loop-deadline" \
      "the redaction loop did not finish within ${push_deadline_seconds}s — killed, abandoning this push"
    return 1
  elif (( redact_rc != 0 )); then
    state_sync_push_failed "redaction-loop" "redact_mirror_files exited $redact_rc"
    return 1
  fi

  # One rolling commit per node, amended and force-pushed. The state files
  # carry their own history — log.jsonl is append-only and every cycle keeps
  # its own directory — so a commit per push would be a second, redundant
  # history whose only lasting effect would be a repository that grows
  # without bound. A mid-cycle push is fine now: peers consume logs and the
  # dashboard tolerates a torn transcript for one tick, and nobody adopts
  # this state wholesale any more.
  mirror_write add add -A
  local msg
  msg="state: $node_name $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  local commit=(
    -c "user.name=${GIT_USER_NAME:-agent-ops}"
    -c "user.email=${GIT_USER_EMAIL:-agent-ops@localhost}"
    commit --quiet -m "$msg")
  if git -C "$mirror" rev-parse --verify --quiet HEAD >/dev/null; then
    mirror_write commit "${commit[@]}" --amend
  else
    mirror_write commit "${commit[@]}"
  fi
  mirror_write push push --quiet --force origin "HEAD:refs/heads/$state_branch"
  say "pushed $(du -sh "$mirror" 2>/dev/null | cut -f1) of state as $state_branch"
}

do_fetch() {
  require git
  require tar
  mirror_lock
  mirror_init
  mirror_clear_stale_locks

  # Probe before fetching: the bootstrap case (no node branches published
  # yet) and a real failure (bad credentials, network outage, a corrupt
  # mirror) used to fail the plain `git fetch` below the same way, with
  # stderr discarded — so a dead credential and an empty state repository
  # were indistinguishable, and both silently reported success (#693).
  # `git ls-remote`'s own exit status tells them apart: non-zero is a real
  # failure; a zero exit with empty output is the genuine bootstrap case.
  local err_file ls_out
  err_file="$(mktemp)"
  # shellcheck disable=SC2064  # expand the path now, while it is still set
  trap "rm -f '$err_file'" RETURN
  if ! ls_out="$(git -C "$mirror" ls-remote --heads origin 'refs/heads/nodes/*' 2>"$err_file")"; then
    say "WARNING: could not reach the state repository to fetch peers — $(cat "$err_file")"
    fleet_mark_peers "$peers_dir" false
    return 1
  fi
  if [[ -z "$ls_out" ]]; then
    say "the state repository has no node branches yet — nothing to fetch"
    return 0
  fi

  # All the nodes' branches at once, pruning the tracking refs of nodes whose
  # branch has been deleted — a decommissioned machine leaves the fleet by
  # having its branch removed. The probe above already confirmed branches
  # exist and the remote is reachable, so a failure here is a second, later
  # real failure (a network blip between the two calls) rather than the
  # bootstrap case, and is reported the same way as the probe's own.
  : > "$err_file"
  if ! git -C "$mirror" fetch --quiet --prune --depth 1 origin \
      '+refs/heads/nodes/*:refs/remotes/origin/nodes/*' 2>"$err_file"; then
    say "WARNING: fetch failed — $(cat "$err_file")"
    fleet_mark_peers "$peers_dir" false
    return 1
  fi

  # The outbound answer for self (agent-ops#602, requirement 2.5): the fetch
  # above already brought down this node's own branch along with every
  # peer's (`+refs/heads/nodes/*`), so reading it back costs no extra
  # network round trip (D14). What the *remote* holds is the only fact
  # worth trusting — a node cannot self-certify freshness from its own
  # clock, which is exactly what read fresh for four days on 2026-08-08
  # while `state-sync.sh push` was failing the whole time. Written only on
  # a fetch that reaches this far (a real failure above already
  # `return`ed): a fetch that fails leaves the previous cache in place, and
  # its age against the local clock grows into staleness on its own — the
  # same property a frozen or missing cache needs for `scripts/doctor.sh`
  # and `scripts/publish-dashboard.sh` (`lib/fleet.sh`'s
  # `fleet_publication_status`) to read a broken push off it.
  local self_ref="refs/remotes/origin/nodes/$node_name" self_ts="" published_file
  if git -C "$mirror" rev-parse --verify --quiet "$self_ref" >/dev/null; then
    self_ts="$(git -C "$mirror" archive "$self_ref" -- heartbeat.json 2>/dev/null \
      | tar -xO 2>/dev/null | jq -r '.ts // empty' 2>/dev/null || true)"
    # A branch with no heartbeat.json to read (unreachable in practice — every
    # push writes one) falls back to the ref's own committer date, which is at
    # least as old as whatever this branch's tip actually records.
    if [[ -z "$self_ts" ]]; then
      self_ts="$(git -C "$mirror" log -1 --format=%cI "$self_ref" 2>/dev/null || true)"
    fi
    if [[ -n "$self_ts" ]]; then
      published_file="$state_dir/.state-sync-published.json"
      mkdir -p "$state_dir"
      jq -nc --arg ts "$self_ts" '{ts: $ts}' > "$published_file.tmp.$$" \
        && mv -f "$published_file.tmp.$$" "$published_file"
    fi
  fi

  mkdir -p "$peers_dir"
  local peers=() name tmp
  while IFS= read -r name; do
    [[ -n "$name" && "$name" != "$node_name" ]] || continue
    peers+=("$name")
    tmp="$peers_dir/.tmp.$name"
    rm -rf "$tmp"
    mkdir -p "$tmp"
    # Materialised whole and swapped in, so a union reader never sees half a
    # peer.
    if git -C "$mirror" archive "origin/nodes/$name" 2>/dev/null | tar -x -C "$tmp" 2>/dev/null; then
      rm -rf "${peers_dir:?}/${name:?}"
      mv "$tmp" "$peers_dir/$name"
    else
      rm -rf "$tmp"
      say "WARNING: could not materialise peer $name"
    fi
  done < <(git -C "$mirror" for-each-ref 'refs/remotes/origin/nodes' \
             --format='%(refname)' | sed 's#^refs/remotes/origin/nodes/##')

  # A peer directory whose branch is gone is a machine that has left the
  # fleet; keeping its copy would keep resurrecting its opinions.
  local existing found p
  while IFS= read -r existing; do
    [[ -n "$existing" ]] || continue
    [[ "$existing" == .tmp.* ]] && { rm -rf "${peers_dir:?}/$existing"; continue; }
    found=0
    for p in ${peers[@]+"${peers[@]}"}; do
      [[ "$p" == "$existing" ]] && { found=1; break; }
    done
    (( found )) || rm -rf "${peers_dir:?}/$existing"
  done < <(find "$peers_dir" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null)

  say "holding ${#peers[@]} peer(s)"
  fleet_mark_peers "$peers_dir" true
  return 0
}

case "$MODE" in
  push) do_push ;;
  fetch) do_fetch ;;
esac

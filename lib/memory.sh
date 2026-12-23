#!/usr/bin/env bash
#
# lib/memory.sh — free host memory, and this container's own memory cgroup,
# read and judged one way everywhere: `scripts/doctor.sh`'s advisory warnings
# and `agent-cycle.sh`'s pre-cycle stand-down gate (requirement 2.0f) share
# this rather than each doing its own `/proc/meminfo` arithmetic, so the two
# can no longer silently disagree about what "low" means. It is the memory
# counterpart of `lib/disk-space.sh`, deliberately the same shape.
#
# Requirement 2.0f reads the **host's** `MemAvailable` on purpose (see "Why
# this exists" below) — which is exactly why it cannot see a node whose
# *parent* cgroup is throttling it under `memory.high` while the host itself
# has gigabytes free (agent-ops#2469): `lib/standdown.sh`'s own `_memory_
# throttle_check` is the sibling stand-down this file also feeds,
# `memory_cgroup_throttle_rate_per_min`/`_verdict`/`_describe` and
# `memory_cgroup_headroom_verdict`/`_describe` below are its arithmetic, and
# `scripts/doctor.sh`'s "throttling right now" warning reads the same rate
# function against the same `max_cgroup_throttle_per_minute` threshold, so
# the two cannot silently disagree about what "throttling" means either.
#
# ## Why this exists
#
# Requirement 2.0c stands a cycle down when `workspace_root` is short of
# disk. Nothing did the same for memory, and on the ockham WSL2 host that is
# the half that keeps biting: the VM is capped at 6 GiB, two nodes' cycles
# overlap for most of every hour, and a cycle that starts into a host with no
# headroom pushes the VM into a Windows-backed swap file, whereupon the whole
# machine stalls. A stand-down costs one cycle; a freeze costs the host, and
# takes the state mirrors' git objects with it (#604).
#
# ## What can be read from inside a container, and what cannot
#
# Two facts this file rests on, both verified on the ockham node 2026-09-04:
#
#   1. `/proc/meminfo` is **not** namespaced. A container reads its host's
#      (here, the WSL2 VM's) real MemTotal and MemAvailable, which is exactly
#      what a gate protecting the host needs — the cgroup's own accounting
#      would describe only this container and miss the peer node, the editor
#      and everything else sharing the machine.
#
#   2. A container can read, but not write, its own cgroup v2 files. So this
#      file can *report* that `memory.high` is unset while `memory.current`
#      sits near `memory.max` — the state in which nothing reclaims until the
#      hard limit — but it cannot fix it. Docker exposes no `memory.high`
#      setting at all, and its `--memory-swap` is silently inert wherever
#      `docker info` reports "No swap limit support" (which is a false
#      negative on this kernel: the cgroup accepts the write, Docker's own
#      cgroup-v1 probe simply fails to detect it). The remedy is therefore an
#      operator recipe, documented in `deploy/docker/compose.yaml`, and what
#      this file contributes is the detection that tells an operator to run
#      it.
#
# ## What this file deliberately does not do
#
# Release page cache. `posix_fadvise(POSIX_FADV_DONTNEED)` does work
# unprivileged from inside the container and drops clean, unmapped cache
# immediately (measured: 307 MiB in one call), but it earns almost nothing
# here: a cycle already deletes its clone, and deleting a file frees its
# cache anyway, so the only trees that survive a cycle are the state
# directory and the peer mirrors — which a `memory.high` that is actually set
# keeps trimmed continuously. Measured on a live node with `memory.high` in
# force, fadvising every file under `workspace_root`, `state_dir`, the Claude
# configuration and `/app` released **zero** bytes: what remained was mapped
# executables and libraries, which `DONTNEED` cannot evict. A cycle-end
# release pass would therefore be code that runs every cycle to do nothing.

# memory_available_kb
# MemAvailable from /proc/meminfo, in KiB (that file's own unit), or empty if
# it cannot be read. Never prints `0` for "unreadable": a caller must be able
# to tell "definitely short" from "no idea", the same distinction
# `disk_space_free_kb` and `github_limit_verdict`'s `unknown` already draw.
#
# MemAvailable, not MemFree: the kernel's own estimate of what a new
# allocation can have without swapping, which counts reclaimable page cache
# as available. MemFree would read a host whose cache is doing its job as
# critically short and stand down every cycle on a healthy machine.
memory_available_kb() {
  local kb
  kb="$(awk '/^MemAvailable:/ {print $2; exit}' /proc/meminfo 2>/dev/null)"
  [[ "$kb" =~ ^[0-9]+$ ]] || return 0
  printf '%s' "$kb"
}

# memory_total_kb
# MemTotal from /proc/meminfo, in KiB, or empty when unreadable. Reported
# alongside the shortfall so a reader can tell a small host from a busy one.
memory_total_kb() {
  local kb
  kb="$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null)"
  [[ "$kb" =~ ^[0-9]+$ ]] || return 0
  printf '%s' "$kb"
}

# memory_verdict FREE_KB MIN_BYTES
# "low" when FREE_KB (KiB) is below MIN_BYTES (bytes — the config unit) once
# converted to the same one; "ok" otherwise, including when MIN_BYTES is `0`
# (the floor is off) or FREE_KB is empty/unreadable. An unreadable meter is no
# evidence of an exhausted host — standing down on it would invent a failure
# mode a missing /proc never had, the same reasoning requirement 2.0's
# `unknown` and 2.0c's own gate already rest on.
memory_verdict() {
  local free_kb="${1:-}" min_bytes="${2:-0}" min_kb
  [[ "$min_bytes" =~ ^[0-9]+$ ]] || min_bytes=0
  (( min_bytes > 0 )) || { printf 'ok'; return 0; }
  [[ "$free_kb" =~ ^[0-9]+$ ]] || { printf 'ok'; return 0; }
  min_kb=$(( min_bytes / 1024 ))
  if (( free_kb < min_kb )); then
    printf 'low'
  else
    printf 'ok'
  fi
}

# memory_describe FREE_KB MIN_BYTES
# The one-line explanation both the stand-down event and doctor.sh's warning
# use, so the two can never describe the same shortfall differently.
memory_describe() {
  local free_kb="${1:-0}" min_bytes="${2:-0}" min_mib
  [[ "$free_kb" =~ ^[0-9]+$ ]] || free_kb=0
  [[ "$min_bytes" =~ ^[0-9]+$ ]] || min_bytes=0
  min_mib=$(( min_bytes / 1024 / 1024 ))
  printf 'the host has only %d MiB of memory available, below the %d MiB this cycle needs — a cycle runs a model stage that this host must hold alongside every other node sharing it' \
    $(( free_kb / 1024 )) "$min_mib"
}

# --- This container's own memory cgroup -------------------------------------
#
# Read-only, and advisory only. Everything below degrades to empty or
# `unknown` off cgroup v2 (a cgroup v1 host, a non-container checkout, a
# kernel without these files), because a doctor pass that cannot read a knob
# must say so rather than assert a verdict it did not measure.

# MEMORY_CGROUP_ROOT is the container's own cgroup directory. Overridable so
# the tests can point it at a fixture rather than the live one.
: "${MEMORY_CGROUP_ROOT:=/sys/fs/cgroup}"

# MEMORY_CGROUP_PARENT_HIGH is a read-only window onto the *parent* cgroup's
# `memory.high` — the one number a container cannot otherwise learn about
# itself.
#
# Under `cgroup_parent` (deploy/docker/compose.yaml) the ceiling that governs
# this container is set on an ancestor, because an ancestor is the only place
# it can be set that a container recreation does not wipe. The kernel does not
# expose an effective, hierarchy-wide `memory.high` anywhere, and a cgroup
# namespace makes the container's own cgroup the root of what it can see, so
# ancestors are invisible from in here: measured on the poetic node
# 2026-09-08, a container held to 64 MiB by its parent read its own
# `memory.high` as `max` and its own `memory.events` `high` as `0` while the
# parent counted 250 reclaim events. The only trace in the child was
# `pgscan`/`pgsteal`, which rise under ordinary host pressure too and so
# cannot distinguish a configured ceiling from a busy machine.
#
# Hence one file, bind-mounted read-only, rather than an inference. It reads
# empty when the variable is unset, because compose mounts `/dev/null` there
# — the same no-op-mount idiom the Approver key uses in that file — so the
# default is provably "no parent ceiling" rather than a guess. The mount
# cannot go stale beneath us: a cgroup cannot be removed while a process lives
# in it, so this container's own existence pins the parent it points at.
: "${MEMORY_CGROUP_PARENT_HIGH:=/run/cgroup-parent/memory.high}"

# MEMORY_CGROUP_PARENT_MAX and MEMORY_CGROUP_PARENT_EVENTS are the same kind
# of read-only window, onto the parent's `memory.max` and `memory.events`
# respectively. `memory.max` is what tells `parented` (a hard ceiling exists
# somewhere) apart from `livelocked` (it does not, so `memory.high`'s
# throttling never disengages — agent-ops#1305: `memory.current` sat above the
# parent's `memory.high` and below both `memory.max`s, so neither cgroup's OOM
# killer ever fired and every allocating task parked in `D` state for 75
# minutes). `memory.events` is what lets a rising `high` counter be reported
# before that wedge, rather than only after — the child's own copy cannot
# substitute (see `memory_cgroup_parent_high` above), so this is the parent's.
: "${MEMORY_CGROUP_PARENT_MAX:=/run/cgroup-parent/memory.max}"
: "${MEMORY_CGROUP_PARENT_EVENTS:=/run/cgroup-parent/memory.events}"

# MEMORY_CGROUP_PARENT_SWAP_MAX is the same kind of read-only window, onto the
# parent's `memory.swap.max`. A real `memory.max` closes the livelock band
# (see `memory_cgroup_verdict` below), but a cgroup held at that ceiling still
# has somewhere to go if `memory.swap.max` is left unrestricted: it swaps the
# *host* rather than being reclaimed or killed — agent-ops#1305 took 100% of
# host swap on a 5.8 GiB WSL2 VM. `scripts/cgroup-parent-setup.sh --swap`
# defaults to `0`; this window is how a container can tell whether that has
# actually been run.
: "${MEMORY_CGROUP_PARENT_SWAP_MAX:=/run/cgroup-parent/memory.swap.max}"

# memory_cgroup_field FIELD
# One cgroup memory file's contents (`memory.current`, `memory.high`,
# `memory.max`, ...), or empty when it cannot be read.
memory_cgroup_field() {
  local field="${1:-}" value
  [[ -n "$field" ]] || return 0
  value="$(cat "$MEMORY_CGROUP_ROOT/$field" 2>/dev/null)" || return 0
  [[ -n "$value" ]] || return 0
  printf '%s' "$value"
}

# memory_cgroup_stat KEY
# One field of `memory.stat` (`anon`, `file`, ...), or empty when unreadable.
memory_cgroup_stat() {
  local key="${1:-}" value
  [[ -n "$key" ]] || return 0
  value="$(awk -v k="$key" '$1 == k {print $2; exit}' \
    "$MEMORY_CGROUP_ROOT/memory.stat" 2>/dev/null)" || return 0
  [[ "$value" =~ ^[0-9]+$ ]] || return 0
  printf '%s' "$value"
}

# memory_cgroup_parent_high
# The parent cgroup's `memory.high` in bytes, or empty when there is no parent
# window, when it reads `max` (a parent with no ceiling bounds nothing), or
# when it is unreadable. Empty means "no parent ceiling known", never "no
# ceiling" — the same refusal to assert an unmeasured verdict as
# `memory_available_kb`'s.
memory_cgroup_parent_high() {
  local value
  value="$(cat "$MEMORY_CGROUP_PARENT_HIGH" 2>/dev/null)" || return 0
  [[ "$value" =~ ^[0-9]+$ ]] || return 0
  printf '%s' "$value"
}

# memory_cgroup_parent_max
# The parent cgroup's `memory.max` verbatim — `max`, a byte count, or empty
# when the window cannot be read (an un-migrated compose.yaml with nothing
# mounted there, or the /dev/null default). Unlike `memory_cgroup_parent_high`,
# `max` is deliberately **not** collapsed to empty here: a real hard ceiling
# and "no ceiling and this container cannot tell" are exactly the two states
# `memory_cgroup_verdict` must distinguish for the livelock band, and folding
# them together would silently re-report a livelocked node as merely
# unmeasured, or an unmeasured one as livelocked.
memory_cgroup_parent_max() {
  local value
  value="$(cat "$MEMORY_CGROUP_PARENT_MAX" 2>/dev/null)" || return 0
  [[ -n "$value" ]] || return 0
  printf '%s' "$value"
}

# memory_cgroup_parent_swap_max
# The parent cgroup's `memory.swap.max` verbatim — `max`, a byte count, or
# empty when the window cannot be read (an un-migrated compose.yaml with
# nothing mounted there, or the /dev/null default). Mirrors
# `memory_cgroup_parent_max` exactly, including the unset-vs-`max`
# distinction: a parent with unrestricted swap and a parent whose window this
# container cannot read are not the same state, and folding them together
# would silently call an unmeasured node swap-unbounded, or a genuinely
# unrestricted one merely unmeasured.
memory_cgroup_parent_swap_max() {
  local value
  value="$(cat "$MEMORY_CGROUP_PARENT_SWAP_MAX" 2>/dev/null)" || return 0
  [[ -n "$value" ]] || return 0
  printf '%s' "$value"
}

# memory_cgroup_parent_events_high
# The parent cgroup's `memory.events` `high` field — the running count of
# times the kernel has throttled this hierarchy under `memory.high` — or empty
# when the window cannot be read. Cumulative since the parent cgroup was
# created, so a caller compares a delta between two samples, never the
# absolute value: agent-ops#1305 measured 2,788,595 of these, climbing at
# ~96/second, on a node `doctor.sh` was reporting `[ ok ]`.
memory_cgroup_parent_events_high() {
  local value
  value="$(awk '$1 == "high" {print $2; exit}' "$MEMORY_CGROUP_PARENT_EVENTS" 2>/dev/null)" || return 0
  [[ "$value" =~ ^[0-9]+$ ]] || return 0
  printf '%s' "$value"
}

# memory_cgroup_verdict
# Whether anything will reclaim this container's memory before it reaches its
# hard ceiling:
#
#   unbounded  `memory.max` is a real ceiling but `memory.high` is `max` here
#              and on the parent, so nothing throttles or reclaims until the
#              hard limit. The cgroup ratchets: page cache accumulates to the
#              ceiling and is given back only under pressure, which on a
#              memory-capped VM means the whole host is already in trouble.
#   bounded    `memory.high` is set on this cgroup — the kernel reclaims
#              proactively. This is what the one-shot operator recipe leaves
#              behind, and it lasts until the container is next recreated.
#   parented   this cgroup's own `memory.high` is `max`, but an ancestor
#              carries a real `memory.high` **and** the parent's own
#              `memory.max` is a real hard ceiling **strictly above** this
#              cgroup's own **and** the parent's `memory.high` sits no more
#              than ~25% below this cgroup's own `memory.max` — so the
#              parent's ceiling actually adds headroom the kernel can reclaim
#              into, and the throttle band between the parent's `memory.high`
#              and this cgroup's own `memory.max` is narrow enough for the
#              workload to cross it **and** the parent's own
#              `memory.swap.max` is not left unrestricted — and unlike
#              `bounded` it survives a roll, because the ceiling does not
#              live on the container. Distinguished from `bounded` rather
#              than folded into it because the two differ in exactly the
#              property this check exists to report: whether the node will
#              still be bounded tomorrow.
#   swap-unbounded the same shape as `parented` — a real, sufficiently
#              headroomed parent `memory.high`/`memory.max` — except the
#              parent's own `memory.swap.max` reads exactly `max`. A hard
#              ceiling that reclaims or kills before it is only half the fix:
#              a cgroup held at that ceiling still has somewhere to go if
#              swap is unrestricted, and it goes there by swapping the
#              *host*, not itself — agent-ops#1305 took 100% of host swap on
#              a 5.8 GiB VM. Warns rather than `[ ok ]`, since an operator
#              reading `[ ok ]` here is exactly the gap this verdict exists
#              to close. A swap window this container cannot read (an
#              un-migrated `compose.yaml`) stays `parented`, not
#              `swap-unbounded` — see `memory_cgroup_parent_describe` for how
#              that unmeasured state is still surfaced.
#   livelocked the parent carries a real `memory.high` below this cgroup's own
#              `memory.max`, and either the parent's own `memory.max` adds no
#              usable headroom, or it does but the band it opens is too wide
#              for the workload to cross:
#                - the parent's own `memory.max` is `max` (no hard ceiling
#                  anywhere), or a real number that is no higher than this
#                  cgroup's own `memory.max` (a hard ceiling exists, but
#                  coincides with or sits below the child's own, so it adds no
#                  kill point beyond one this cgroup already has on its own);
#                - or the parent's own `memory.max` **is** a real ceiling
#                  strictly above this cgroup's own, but the parent's
#                  `memory.high` sits more than ~25% below this cgroup's own
#                  `memory.max` — the kernel's reclaim under `memory.high`
#                  throttles severely enough across that wide a band that the
#                  workload never makes enough progress to reach either kill
#                  point, so a headroom-adding ceiling still livelocks in
#                  practice (agent-ops#1643).
#              Either way `memory.high` throttles the whole hierarchy without
#              ever disengaging in practice. agent-ops#1305: 2,788,595
#              throttle events and a node wedged in `D` state for 75 minutes,
#              with `memory.high` `max` on the parent. agent-ops#1620: the
#              same band reached with a *real* parent `memory.max` (1536 MiB)
#              coincident with the child's own. agent-ops#1643 extrapolated
#              from both incidents: the band is reachable whatever the
#              parent's `memory.max` is, so a parent `memory.max` (say 3072
#              MiB) strictly above the child's own (1536 MiB) is not itself
#              proof against livelock — it still livelocks if the parent's
#              `memory.high` (say 768 MiB) sits far enough below the child's
#              own `memory.max` — the live discriminator is the throttle
#              band's *width*, not merely whether the parent's `memory.max`
#              exists above it. A narrow band (parent `memory.high` 1400 MiB,
#              parent `memory.max` 2048 MiB, this cgroup's own `memory.max`
#              1536 MiB — under a 10% gap) keeps reading `parented`, which is
#              what the 25% threshold is tuned to preserve.
#   unconfirmed the parent carries a real `memory.high` below this cgroup's
#              own `memory.max`, but the parent's own `memory.max` cannot be
#              read — an un-migrated compose.yaml, or a node that has not
#              re-run `cgroup-parent-setup.sh` since it started mounting that
#              window — so whether the livelock band above is actually closed
#              is unmeasured, not confirmed. Never reported as `parented`: a
#              guess given as `[ ok ]` is exactly what left agent-ops#1305's
#              node wedged while `doctor.sh` called it healthy.
#   unlimited  no `memory.max` either; nothing to say, and nothing to fix.
#   unknown    the files cannot be read (not cgroup v2, or not a container).
memory_cgroup_verdict() {
  local high max parent_high parent_max
  high="$(memory_cgroup_field memory.high)"
  max="$(memory_cgroup_field memory.max)"
  [[ -n "$high" && -n "$max" ]] || { printf 'unknown'; return 0; }
  parent_high="$(memory_cgroup_parent_high)"
  if [[ "$max" == "max" ]]; then
    printf 'unlimited'
  elif [[ "$high" != "max" ]]; then
    printf 'bounded'
  elif [[ -n "$parent_high" ]] && (( parent_high < max )); then
    # Only below the hard ceiling. A parent set at or above `memory.max`
    # reclaims nothing before the kill and is `unbounded` in every sense that
    # matters — and this branch is the one that must not be given away on an
    # unchecked number, since `parented`/`livelocked` are the only two here
    # that can read `[ ok ]`/warn without also being `unbounded`'s own plain
    # warning. `bounded` needs no equivalent guard: it warns either way.
    parent_max="$(memory_cgroup_parent_max)"
    if [[ -z "$parent_max" ]]; then
      printf 'unconfirmed'
    elif [[ "$parent_max" == "max" ]]; then
      printf 'livelocked'
    elif [[ "$parent_max" =~ ^[0-9]+$ ]] && (( parent_max <= max )); then
      # A real hard ceiling exists on the parent, but it coincides with or
      # sits below this cgroup's own memory.max, so it is not a ceiling this
      # cgroup can reach before its own kill point — the parent adds no
      # headroom, and the same throttle-forever band applies (agent-ops#1620).
      printf 'livelocked'
    elif (( parent_high * 4 < max * 3 )); then
      # The parent's own memory.max does add headroom above this cgroup's
      # own, but the band between the parent's memory.high and this cgroup's
      # own memory.max is still too wide for the workload to cross: the
      # kernel's reclaim under memory.high throttles severely enough across
      # more than a ~25% gap that the workload never makes enough progress to
      # reach either kill point, exactly as if no headroom-adding ceiling
      # existed at all (agent-ops#1643). Integer form of parent_high <
      # 0.75 * max, to avoid floating point.
      printf 'livelocked'
    elif [[ "$(memory_cgroup_parent_swap_max)" == "max" ]]; then
      # The hierarchy's hard ceiling closes the livelock band, but a cgroup
      # held at it still swaps the host rather than being reclaimed or killed
      # if the parent's own memory.swap.max is left unrestricted
      # (agent-ops#1305's 100%-of-host-swap incident). A window this
      # container cannot read is not evidence of this — see
      # memory_cgroup_parent_swap_max's own header — so only the literal
      # string `max` reads swap-unbounded; anything else, including empty,
      # falls through to parented.
      printf 'swap-unbounded'
    else
      printf 'parented'
    fi
  else
    printf 'unbounded'
  fi
}

# memory_cgroup_describe
# The one-line explanation doctor.sh's `unbounded` warning uses. Names the
# measured figures rather than only the verdict, so the warning carries its
# own evidence.
memory_cgroup_describe() {
  local current max
  current="$(memory_cgroup_field memory.current)"
  max="$(memory_cgroup_field memory.max)"
  [[ "$current" =~ ^[0-9]+$ ]] || current=0
  [[ "$max" =~ ^[0-9]+$ ]] || max=0
  printf 'this container holds %d MiB of memory that never gets freed up as usage grows, against a %d MiB ceiling — once that ceiling is reached the container is killed outright, instead of memory being freed beforehand; see deploy/docker/compose.yaml to fix this' \
    $(( current / 1048576 )) $(( max / 1048576 ))
}

# memory_cgroup_parent_describe
# The `parented` counterpart of `memory_cgroup_describe`: the same measured
# shape, reporting the ancestor's ceiling rather than this cgroup's absent one,
# so the ok line carries its evidence exactly as the warning does. Appends a
# short suffix when the parent's own memory.swap.max cannot be read (an
# un-migrated compose.yaml, or a node not yet re-run through
# cgroup-parent-setup.sh) — still `[ ok ]`, since an unread window is not
# evidence of anything, but worth naming as unmeasured rather than silently
# reading identically to a parent whose swap really is bounded.
memory_cgroup_parent_describe() {
  local current max parent_high parent_swap_max suffix=''
  current="$(memory_cgroup_field memory.current)"
  max="$(memory_cgroup_field memory.max)"
  parent_high="$(memory_cgroup_parent_high)"
  parent_swap_max="$(memory_cgroup_parent_swap_max)"
  [[ "$current" =~ ^[0-9]+$ ]] || current=0
  [[ "$max" =~ ^[0-9]+$ ]] || max=0
  [[ "$parent_high" =~ ^[0-9]+$ ]] || parent_high=0
  [[ -z "$parent_swap_max" ]] && suffix=' (parent memory.swap.max unread)'
  printf 'memory.high is set to %d MiB on this container'"'"'s parent cgroup, so the kernel reclaims before the %d MiB hard ceiling and keeps doing so after a roll; holding %d MiB now%s' \
    $(( parent_high / 1048576 )) $(( max / 1048576 )) $(( current / 1048576 )) "$suffix"
}

# memory_cgroup_livelock_describe
# The `livelocked` counterpart of memory_cgroup_describe: a real memory.high
# on the parent with no hard ceiling that actually adds headroom above this
# container's own, so throttling engages and never disengages — measured on
# agent-ops#1305 at ~96 events/second for 75 minutes before the node's
# D-state processes could no longer make progress at all, with the parent's
# own memory.max left at `max`. agent-ops#1620 measured the same band with a
# *real* parent memory.max (1536 MiB) coincident with the child's own.
# agent-ops#1643 extrapolated from both incidents to a parent memory.max
# strictly above the child's own (say 3072 MiB against 1536 MiB) whose
# memory.high still sits too far below the child's own memory.max (say 768
# MiB, more than 25% below) to disengage — distinguished below because the
# fix differs in each case: an unbounded parent needs a memory.max at all, a
# coincident (or lower) one needs a higher one, and one that already clears
# the child's own ceiling needs its memory.high raised instead.
memory_cgroup_livelock_describe() {
  local current max parent_high parent_max
  current="$(memory_cgroup_field memory.current)"
  max="$(memory_cgroup_field memory.max)"
  parent_high="$(memory_cgroup_parent_high)"
  parent_max="$(memory_cgroup_parent_max)"
  [[ "$current" =~ ^[0-9]+$ ]] || current=0
  [[ "$max" =~ ^[0-9]+$ ]] || max=0
  [[ "$parent_high" =~ ^[0-9]+$ ]] || parent_high=0
  if [[ "$parent_max" == "max" ]]; then
    printf 'this container'"'"'s parent cgroup has memory.high set to %d MiB but its own memory.max left unbounded, so nothing ever reclaims below the %d MiB ceiling this container relies on and nothing kills above it either — holding %d MiB now; re-run scripts/cgroup-parent-setup.sh to give the parent a memory.max' \
      $(( parent_high / 1048576 )) $(( max / 1048576 )) $(( current / 1048576 ))
  elif [[ "$parent_max" =~ ^[0-9]+$ ]] && (( parent_max > max )); then
    # A real ceiling above this cgroup's own does exist, but the band between
    # the parent's memory.high and this cgroup's own memory.max is too wide
    # (>~25%) for the workload to cross — raising the parent's memory.high
    # closes this gap; raising its memory.max further would not, since the
    # ceiling already clears this cgroup's own (agent-ops#1643).
    printf 'this container'"'"'s parent cgroup has memory.high set to %d MiB, more than 25%% below this container'"'"'s own %d MiB ceiling — its own memory.max (%d MiB) does add headroom above that, but the kernel'"'"'s reclaim under memory.high throttles too severely across that wide a band for the workload to ever reach either kill point — holding %d MiB now; re-run scripts/cgroup-parent-setup.sh with a --limit closer to this container'"'"'s own memory_bytes' \
      $(( parent_high / 1048576 )) $(( max / 1048576 )) $(( parent_max / 1048576 )) $(( current / 1048576 ))
  else
    local parent_max_mib=0
    [[ "$parent_max" =~ ^[0-9]+$ ]] && parent_max_mib=$(( parent_max / 1048576 ))
    printf 'this container'"'"'s parent cgroup has memory.high set to %d MiB, and its own memory.max (%d MiB) is no higher than this container'"'"'s own %d MiB ceiling, so it adds no headroom to reclaim into before either kill point — holding %d MiB now; re-run scripts/cgroup-parent-setup.sh with a --max above this container'"'"'s own memory_bytes' \
      $(( parent_high / 1048576 )) "$parent_max_mib" $(( max / 1048576 )) $(( current / 1048576 ))
  fi
}

# memory_cgroup_swap_describe
# The `swap-unbounded` counterpart of memory_cgroup_parent_describe: the
# parent's memory.high/memory.max already close the livelock band — the
# figures memory_cgroup_parent_describe would otherwise report as ok — but
# its memory.swap.max is left unrestricted, so a cgroup held at that ceiling
# swaps the host rather than being reclaimed or killed (agent-ops#1305: 100%
# of host swap on a 5.8 GiB VM).
memory_cgroup_swap_describe() {
  local current max parent_high parent_max parent_max_mib=0
  current="$(memory_cgroup_field memory.current)"
  max="$(memory_cgroup_field memory.max)"
  parent_high="$(memory_cgroup_parent_high)"
  parent_max="$(memory_cgroup_parent_max)"
  [[ "$current" =~ ^[0-9]+$ ]] || current=0
  [[ "$max" =~ ^[0-9]+$ ]] || max=0
  [[ "$parent_high" =~ ^[0-9]+$ ]] || parent_high=0
  [[ "$parent_max" =~ ^[0-9]+$ ]] && parent_max_mib=$(( parent_max / 1048576 ))
  printf 'this container'"'"'s parent cgroup has memory.swap.max left unrestricted, even though its memory.high (%d MiB) reclaims before, and its memory.max (%d MiB) sits above, this container'"'"'s own %d MiB ceiling — a cgroup held at that ceiling swaps the host rather than being reclaimed or killed, which took 100%% of host swap on a 5.8 GiB VM (agent-ops#1305); holding %d MiB now, re-run scripts/cgroup-parent-setup.sh with a --swap of 0' \
    $(( parent_high / 1048576 )) "$parent_max_mib" $(( max / 1048576 )) $(( current / 1048576 ))
}

# memory_cgroup_unconfirmed_describe
# The parent carries a real memory.high below this cgroup's own memory.max,
# but the parent's own memory.max cannot be read from in here, so whether the
# livelock band above is closed is unmeasured rather than confirmed — every
# node deployed before this window was mounted lands here until it re-runs
# cgroup-parent-setup.sh and picks up the new compose.yaml mounts.
memory_cgroup_unconfirmed_describe() {
  printf 'this container'"'"'s parent cgroup has a memory.high ceiling, but its memory.max cannot be read from in here, so whether a hard ceiling would ever reclaim it is unmeasured, not confirmed ok — mount the parent'"'"'s memory.max (see deploy/docker/compose.yaml) and re-run scripts/cgroup-parent-setup.sh'
}

# --- Owner acceptance of an unbounded verdict (agent-ops#2885) --------------
#
# #2861 is a standing owner decision to keep the VM nodes' cgroups unbounded:
# their parent slices carry `MemoryHigh=infinity`, chosen because the
# measured fleet's unbounded VM nodes had its lowest inactivity-kill rate.
# Without a way to record that decision, `pager_eval_memory_cgroup`
# (lib/pager-invariants.sh) pages on a state the owner has already chosen to
# keep, forever, since nothing short of changing the cgroup itself clears it.
#
# `AGENT_OPS_MEMORY_CGROUP_ACCEPTED` (`.env`, named in `deploy/docker/
# compose.yaml`'s `x-agent-ops-env` allowlist like every other variable that
# reaches this container) is where that acceptance is recorded. No pipeline
# stage writes `.env` — `lib/compose-reconcile.sh`'s own header is explicit
# that it never touches the file — so accepting an unbounded cgroup stays an
# owner act, never one this code can perform on its own behalf.

# memory_cgroup_accepted_verdict SETTING VERDICT
# Whether SETTING (AGENT_OPS_MEMORY_CGROUP_ACCEPTED, verbatim) covers the live
# VERDICT (memory_cgroup_verdict's own output):
#
#   accepted  SETTING equals VERDICT and VERDICT is `unbounded` — the one
#             trade-off #2861 accepted. Judged fresh on every call: a node
#             whose verdict later changes (a roll that lands a real ceiling,
#             say) is no longer accepted merely because a stale setting still
#             names its old reading.
#   invalid   SETTING is `livelocked`, whatever VERDICT reads. A livelock is a
#             wedge, not a trade-off (agent-ops#1305/#1620/#1643) — nothing
#             reclaims or kills before the workload stalls — so it is never
#             honoured, and the caller must warn about the setting itself
#             rather than silently ignore it.
#   none      SETTING is empty, or names anything else (including a verdict
#             that no longer matches).
memory_cgroup_accepted_verdict() {
  local setting="${1:-}" verdict="${2:-}"
  if [[ "$setting" == "livelocked" ]]; then
    printf 'invalid'
  elif [[ -n "$setting" && "$setting" == "$verdict" && "$verdict" == "unbounded" ]]; then
    printf 'accepted'
  else
    printf 'none'
  fi
}

# memory_cgroup_accepted_describe
# The ok line doctor.sh's advisory uses in place of the unbounded warning once
# memory_cgroup_accepted_verdict reads `accepted`, naming the acceptance so a
# reader sees a decision rather than a quietly suppressed warning.
memory_cgroup_accepted_describe() {
  local current max
  current="$(memory_cgroup_field memory.current)"
  max="$(memory_cgroup_field memory.max)"
  [[ "$current" =~ ^[0-9]+$ ]] || current=0
  [[ "$max" =~ ^[0-9]+$ ]] || max=0
  printf 'this container holds %d MiB of memory that never gets freed up as usage grows, against a %d MiB ceiling — AGENT_OPS_MEMORY_CGROUP_ACCEPTED=unbounded records that the owner has accepted this trade-off (agent-ops#2861)' \
    $(( current / 1048576 )) $(( max / 1048576 ))
}

# --- The parent-cgroup throttle rate (agent-ops#2469) -----------------------
#
# `memory_cgroup_verdict` above answers "is anything bounded, and will it
# ever disengage" from the shape of the ceilings alone — it says nothing
# about whether the parent is throttling *right now*. A node can sit
# `parented`, with every ceiling correctly shaped, and still spend minutes at
# a stretch parked under `memory.high`'s reclaim if the workload simply asks
# for more than the ceiling allows: `doctor.sh` has warned on a bare
# `memory.events` `high` delta since before this file's own stand-down
# existed, but nothing stood a cycle down on it, and nothing distinguished a
# brief, harmless reclaim pass from the sustained band that stalls a model
# stage until the inactivity watchdog kills it (one measured firing,
# `ockham-2`, 2026-09-15T18:45Z; `kill_reason: inactivity` is itself the
# downstream cost, agent-ops#2382/#1634).
#
# The counter is cumulative since the parent cgroup was created (the same
# property `memory_cgroup_parent_events_high`'s own header already states),
# so every reader here compares two samples rather than one absolute value.

# memory_cgroup_throttle_rate_per_min CURRENT_HIGH CURRENT_TS PREV_HIGH PREV_TS
# The parent's own `memory.events` `high` counter's rise, in events per
# minute, between two readings (CURRENT_TS/PREV_TS are Unix epoch seconds) —
# or empty, never `0`, when there is no evidence to compute a rate from:
# CURRENT_HIGH unreadable (no parent window at all — the VM nodes' own
# `/dev/null` default), PREV_HIGH/PREV_TS unreadable (no previous reading —
# a fresh node, or a gate-owned state file not yet written), or an elapsed
# time that is not strictly positive (clock skew, or two readings taken in
# the same second). A counter that reads *lower* than the previous sample —
# the parent cgroup was recreated under it, which resets `memory.events` to
# zero — is floored to a delta of `0` rather than read as a negative rate:
# the recreation itself is not evidence of throttling, and nothing here
# tries to make it one.
memory_cgroup_throttle_rate_per_min() {
  local current_high="${1:-}" current_ts="${2:-}" prev_high="${3:-}" prev_ts="${4:-}"
  [[ "$current_high" =~ ^[0-9]+$ ]] || { printf ''; return 0; }
  [[ "$prev_high" =~ ^[0-9]+$ && "$prev_ts" =~ ^[0-9]+$ && "$current_ts" =~ ^[0-9]+$ ]] \
    || { printf ''; return 0; }
  local elapsed=$(( current_ts - prev_ts ))
  (( elapsed > 0 )) || { printf ''; return 0; }
  local delta=$(( current_high - prev_high ))
  (( delta < 0 )) && delta=0
  printf '%d' $(( delta * 60 / elapsed ))
}

# memory_cgroup_throttle_verdict CURRENT_HIGH CURRENT_TS PREV_HIGH PREV_TS MAX_PER_MIN
# "throttling" when the rate `memory_cgroup_throttle_rate_per_min` computes
# over the same four readings exceeds MAX_PER_MIN; "ok" when it does not.
# Empty — never a verdict standing anything down on a guess, the same "no
# evidence is not evidence" reasoning `memory_verdict` and `disk_space_
# verdict` already rest on — whenever the rate itself is empty, or MAX_PER_MIN
# is `0`/unset/non-numeric (the off switch).
memory_cgroup_throttle_verdict() {
  local current_high="${1:-}" current_ts="${2:-}" prev_high="${3:-}" prev_ts="${4:-}" \
    max_per_min="${5:-0}" rate
  [[ "$max_per_min" =~ ^[0-9]+$ ]] || max_per_min=0
  (( max_per_min > 0 )) || { printf ''; return 0; }
  rate="$(memory_cgroup_throttle_rate_per_min "$current_high" "$current_ts" "$prev_high" "$prev_ts")"
  [[ "$rate" =~ ^[0-9]+$ ]] || { printf ''; return 0; }
  if (( rate > max_per_min )); then
    printf 'throttling'
  else
    printf 'ok'
  fi
}

# memory_cgroup_throttle_describe RATE MAX_PER_MIN ELAPSED_MIN
# The one-line reason both the `memory-throttled` stand-down event and
# `doctor.sh`'s own warning use, naming the measured rate against the
# configured threshold and the window it was measured over, plus this
# cgroup's own `memory.current` against the parent's `memory.high` — the two
# figures that answer "how close is this to the band that wedged
# ockham-container for 75 minutes" (agent-ops#1305) without a reader having
# to go compute them by hand.
memory_cgroup_throttle_describe() {
  local rate="${1:-0}" max_per_min="${2:-0}" elapsed_min="${3:-0}" current parent_high
  [[ "$rate" =~ ^[0-9]+$ ]] || rate=0
  [[ "$max_per_min" =~ ^[0-9]+$ ]] || max_per_min=0
  [[ "$elapsed_min" =~ ^[0-9]+$ ]] || elapsed_min=0
  current="$(memory_cgroup_field memory.current)"
  parent_high="$(memory_cgroup_parent_high)"
  [[ "$current" =~ ^[0-9]+$ ]] || current=0
  [[ "$parent_high" =~ ^[0-9]+$ ]] || parent_high=0
  printf 'the parent cgroup'"'"'s memory.events high rose at %d/min over the last %dm, above the %d/min this node allows (max_cgroup_throttle_per_minute) — holding %d MiB against the parent'"'"'s %d MiB memory.high' \
    "$rate" "$elapsed_min" "$max_per_min" $(( current / 1048576 )) $(( parent_high / 1048576 ))
}

# memory_cgroup_headroom_verdict CURRENT_BYTES PARENT_HIGH_BYTES MIN_HEADROOM_BYTES
# "near-ceiling" when the gap between the parent's own `memory.high` and this
# cgroup's own `memory.current` is below MIN_HEADROOM_BYTES; "ok" when it is
# not. Empty under the same "no evidence" rule `memory_cgroup_throttle_
# verdict` follows: MIN_HEADROOM_BYTES `0`/unset/non-numeric (the off
# switch, and this check's own default), or either reading unavailable —
# PARENT_HIGH_BYTES empty or `max` (no parent ceiling to measure a gap
# against) or CURRENT_BYTES unreadable. Measured on 2026-10-16: the rate
# above separated a genuine wedge from ordinary noise more cleanly than the
# level did, because `memory.current` keeps falling back under the line
# between samples even while the node is throttling — this is the secondary
# signal for an installation where that is not true of its own workload.
memory_cgroup_headroom_verdict() {
  local current="${1:-}" parent_high="${2:-}" min_headroom="${3:-0}" headroom
  [[ "$min_headroom" =~ ^[0-9]+$ ]] || min_headroom=0
  (( min_headroom > 0 )) || { printf ''; return 0; }
  [[ "$current" =~ ^[0-9]+$ && "$parent_high" =~ ^[0-9]+$ ]] || { printf ''; return 0; }
  headroom=$(( parent_high - current ))
  if (( headroom < min_headroom )); then
    printf 'near-ceiling'
  else
    printf 'ok'
  fi
}

# memory_cgroup_headroom_describe CURRENT_BYTES PARENT_HIGH_BYTES MIN_HEADROOM_BYTES
# The one-line reason the `memory-throttled` stand-down event uses when it is
# `memory_cgroup_headroom_verdict`, rather than the rate, that tripped —
# naming what is held, the parent's own ceiling, and the configured floor so
# a reader never has to subtract the three by hand.
memory_cgroup_headroom_describe() {
  local current="${1:-0}" parent_high="${2:-0}" min_headroom="${3:-0}"
  [[ "$current" =~ ^[0-9]+$ ]] || current=0
  [[ "$parent_high" =~ ^[0-9]+$ ]] || parent_high=0
  [[ "$min_headroom" =~ ^[0-9]+$ ]] || min_headroom=0
  printf 'this container holds %d MiB, within %d MiB of the parent cgroup'"'"'s %d MiB memory.high (the %d MiB min_cgroup_headroom_bytes floor)' \
    $(( current / 1048576 )) $(( (parent_high - current) / 1048576 )) $(( parent_high / 1048576 )) $(( min_headroom / 1048576 ))
}

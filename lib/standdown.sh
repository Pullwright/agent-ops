#!/usr/bin/env bash
# shellcheck disable=SC2154,SC2034  # this file's functions read and write the cycle's own globals — assigned by agent-cycle.sh, which sources every lib/*.sh file into one process (#771) — never locally; each function's own header names which ones.
#
# lib/standdown.sh — the stand-down reason ladder (requirement 2): every
# check a cycle runs, in order, before it commits to doing any work this
# round — the GitHub API budget and credential check, the fleet-wide
# usage-limit cooldown and its own probe, the per-cycle claim GC and orphan/
# closing-keyword/human-visibility/landing-retry/classifier-escape sweeps,
# and back-pressure across every configured repository.
#
# Split out of agent-cycle.sh (#771) as the "stand-down reason ladder" seam
# docs/spec/implementation/README.md's requirements name. Sourced by
# agent-cycle.sh only, and called exactly once, in place, from where this
# text used to sit: every variable it reads (`github_min_core_budget`,
# `crash_loop_repo`, `enabler_assignee`, `union_log`, …) is already set by
# the spine ahead of it, and every variable it sets (`backpressure_tripped`,
# `open_composition`, `adjusted_open_count`, `counted_prs_json`, …) is read
# by the spine after it returns — deliberately not `local`, so this call is
# indistinguishable, to the rest of the cycle, from the inline block it
# replaces. `exit 0` inside it ends the cycle exactly as it did inline: nothing
# here runs inside a subshell.
#
# The ladder is one `_standdown_*` function per band, in file order below;
# `run_standdown_checks` sits at the foot of the file and calls them in that
# order. Everything the paragraph above says holds of each band individually —
# each reads and writes the spine's globals directly, declares nothing `local`,
# and is called as a plain function rather than a subshell.
#
# Defensive fallback for lib/stage-run.sh's stage_model_resolve_into and
# lib/model-id.sh's model_key_is_set (issue #2247): several of this file's
# own tests source this file alone and stub run_model_stage directly,
# never lib/model-id.sh or lib/stage-run.sh (the same gap lib/metering.sh's
# own MODEL_PROVIDER guard already documents for exactly this reason). A
# plain, never-a-set pass-through here is behaviourally identical to the
# real functions for every configuration those tests exercise, since none
# of them configures a weighted set, and is never reached in production
# (agent-cycle.sh sources both real implementations well before this file).
declare -F model_key_is_set >/dev/null 2>&1 || model_key_is_set() { return 1; }
declare -F stage_model_resolve_into >/dev/null 2>&1 || stage_model_resolve_into() {
  STAGE_MODEL_SET_EXTRA_JSON='{}'
  printf -v "$1" '%s' "$2"
}

_standdown_forge_auth_identity() {
# --- 1.9 Forge authoring identity (D18 decision 1, agent-ops#607; the
# on-demand credential seam, agent-ops#1021). Nothing here resolves or
# exports a credential any more — that now happens per call, on demand,
# through the seam (lib/gh-shim.sh's `gh` transport shim and, for plain
# `git`, deploy/docker/entrypoint.sh's credential-helper wiring), which is
# what lets a cycle outlive a forge authoring App installation token's ~1 h
# lifetime without presenting a stale one. This step only logs which path a
# call made right now would take — `forge_auth_effective_gh_token`'s
# TOKEN is diagnostic only (lib/forge-auth.sh) — so that 2.0b's credential
# probe two steps later, whose own `gh` call goes through the same seam, and
# any operator reading the log, can see which identity this cycle actually
# authors under.
IFS=$'\t' read -r forge_auth_source _ < <(forge_auth_effective_gh_token)
log_event "forge-auth" "$(jq -nc --arg s "$forge_auth_source" '{source: $s}')"
if [[ "$forge_auth_source" == "gh-token-degraded" ]]; then
  log_event "warning" "$(jq -nc \
    --arg d "the forge authoring App credential (PULLWRIGHT_AUTHOR_APP_ID/_INSTALLATION_ID(S)/_PRIVATE_KEY_PATH) is configured but no token could be minted against this node's *default* installation — so every call the seam cannot attribute to a repository owner degrades to its fallback (PW_GH_DEGRADE_TOKEN, or GH_TOKEN), exactly as a node with none of them configured. Either the mint failed, or PULLWRIGHT_AUTHOR_INSTALLATION_ID is unset and only the per-owner map is configured" \
    '{detail: $d}')"
fi
}

_standdown_github_api_budget() {
# --- 2. Stand-down checks ---
# 2.0 GitHub API budget (requirement 2.0). First of the stand-down checks
# because it is the cheapest one: two points — one metered `GET /meta` for its
# `x-ratelimit-*` headers and one GraphQL `rateLimit` query — against the
# thousands every check below it can spend, the usage-limit probe most of all.
# Not the free `GET /rate_limit`: read cold, its body is an empty window, not
# a reading, and this gate answered `ok` from it through 95 refusals
# (agent-ops#1087; lib/github-limit.sh's header has the measurement).
#
# What this prevents is not the failed `gh` call. It is the cycle of
# 2026-08-12T20:52Z, which read a rate-limited GitHub as a quiet one: every
# gatherer degraded to `[]`, the Co-Ordinator engaged on that digest and chose
# an item, the claim was taken, and the cycle then died at the clone with
# `GraphQL: API rate limit already exceeded`. All of that is downstream of a
# question GitHub would have answered for free before the first token was
# spent.
#
# `unknown` — the meter itself unreadable — is deliberately not a stand-down.
# It is no evidence about the budget, and a node that cannot reach
# `/rate_limit` could not have run a cycle anyway; the failure it does have
# will be reported by whatever call meets it. Standing down here would invent
# a way for a network blip to look like an exhausted account.
# The reading is recorded first (requirement 2.0d) — whether or not a floor is
# set, since the record is what D25's "measured to bind" trigger reads — and
# the verdict judges that same reading rather than paying for a second one.
github_budget_record cycle-start
if (( github_min_core_budget > 0 || github_min_graphql_budget > 0 )); then
  IFS=$'\t' read -r gh_budget_verdict gh_budget_resource gh_budget_remaining gh_budget_reset_at \
    < <(github_limit_verdict "$GITHUB_BUDGET_LAST_SNAPSHOT" \
          "$github_min_core_budget" "$github_min_graphql_budget")
  if [[ "$gh_budget_verdict" == "exhausted" ]]; then
    if [[ "$gh_budget_resource" == "core" ]]; then
      gh_budget_floor="$github_min_core_budget"
    else
      gh_budget_floor="$github_min_graphql_budget"
    fi
    log_event "stand-down" "$(jq -nc --arg r "$(github_limit_describe \
      "$gh_budget_resource" "$gh_budget_remaining" "$gh_budget_floor" "$gh_budget_reset_at")" \
      --arg res "$gh_budget_resource" --arg rem "$gh_budget_remaining" \
      --arg until "$gh_budget_reset_at" \
      '{reason: $r, github_resource: $res, github_remaining: $rem, resume_at: $until, cause: "github-budget"}')"
    set_node_state_terminal externally-blocked github-budget
    exit 0
  fi
fi
}

_standdown_github_credential_check() {
# 2.0b GitHub credential check (requirement 2.0b, agent-ops#691). The same
# free `/rate_limit` call classifies a 401, and a missing token, apart from
# every other failure: either GitHub read the request and rejected the
# credentials outright, or `gh` had no credentials to send in the first
# place — both permanent, unlike 2.0's `exhausted` or 2.1's cooldown below,
# since no wait and no retry clears an expired, revoked or absent token.
# Checked here, ahead of the Co-Ordinator (step 4), because that stage is
# what a dead token wastes: on 2026-08-22 a node whose fine-grained PAT had
# expired ran a full Co-Ordinator engagement every cycle for ~3 hours ($1.05
# across five cycles) before a human noticed, every claim failing with
# `cause: "unreachable"` and the cycle reporting "this is an outage, not
# contention" — the one classification that sends nobody looking at the
# token. TD-PPagop-26082306 is the same fault in a different shape: a token
# unset or dropped from the environment failed the probe's stderr match too,
# so it also read as `unreachable` rather than `unauthorized`.
#
# Deliberately unconditional, unlike 2.0: a dead token is worth catching
# even on a node that has turned `github_min_core_budget` /
# `github_min_graphql_budget` off, and the call costs nothing either way
# (same free `/rate_limit` endpoint).
#
# Not routed through `escalation_autonomy` (D18, agent-ops#627): that ladder
# decides whether one specific kind of escalation — an Enabler
# refinement-disagreement (requirement 36b) — is adjudicated once before
# reaching a human. Its `adjudicate-first` path is itself a model engagement
# against GitHub, which a dead token defeats exactly as it defeats the
# Co-Ordinator; routing through it here would reintroduce the spend this
# check exists to avoid. This follows 1c's and 2.7's own precedent instead —
# an operational fact about the node, not a per-item disagreement — and
# escalates unconditionally through the same `create_escalation_issue`,
# deduplicated the same way (an open issue already naming this node's item
# ref is found, not re-filed).
IFS=$'\t' read -r gh_auth_verdict gh_auth_detail < <(github_auth_probe)
if [[ "$gh_auth_verdict" == "unauthorized" ]]; then
  # `github_auth_probe` folds two permanent faults into one verdict (2.0b's
  # own header above): a token GitHub rejected outright, and no token to send
  # at all. `detail`'s leading "no token present" (the probe's own literal
  # wording, TD-PPagop-26082306) is the only thing that tells them apart here
  # — without this branch every missing-token stand-down and escalation would
  # keep claiming a nonexistent "(HTTP 401)" and tell a human to replace a
  # token that was never set.
  if [[ "$gh_auth_detail" == "no token present"* ]]; then
    gh_auth_reason="GitHub authentication failed — no GH_TOKEN/GITHUB_TOKEN is set and gh has no stored credentials"
    auth_heading="This node has no GitHub credentials"
    auth_detail_label="detail"
    auth_title="GitHub credentials missing on node $node_name"
    auth_remedy="Nothing clears this automatically — set \`GH_TOKEN\` on this node and the next cycle proceeds normally."
    auth_warning_detail="GitHub credentials missing but the escalation issue could not be filed — will retry next cycle"
  else
    gh_auth_reason="GitHub authentication failed (HTTP 401) — GH_TOKEN is invalid or expired"
    auth_heading="GitHub rejected this node's credentials"
    auth_detail_label="GitHub's own response"
    auth_title="GitHub credentials rejected on node $node_name (HTTP 401)"
    auth_remedy="Nothing clears this automatically — replace \`GH_TOKEN\` on this node and the next cycle proceeds normally."
    auth_warning_detail="GitHub credentials rejected (401) but the escalation issue could not be filed — will retry next cycle"
  fi
  if ! (( DRY_RUN )) && [[ -n "$crash_loop_repo" && -n "$enabler_assignee" ]]; then
    auth_body="$cycle_dir/auth-failure-issue.md"
    # shellcheck disable=SC2016  # the backticks are the issue body's Markdown, not expansions
    {
      printf '## %s\n\n' "$auth_heading"
      printf -- '- node: `%s`\n- cycle: `%s`\n- %s:\n\n```\n%s\n```\n\n' \
        "$node_name" "$cycle_id" "$auth_detail_label" "$gh_auth_detail"
      printf '%s\n\n' "$auth_remedy"
      printf -- '---\nItem: `auth-failure:%s` · raised by the Script · cycle `%s` · node `%s`\n' \
        "$node_name" "$cycle_id" "$node_name"
    } > "$auth_body"
    if auth_created="$(create_escalation_issue "$crash_loop_repo" "auth-failure:$node_name" \
         "$enabler_escalation_label" \
         "$auth_title" \
         "$auth_body")" && [[ -n "$auth_created" ]]; then
      log_event "auth-failure-escalated" "$(jq -nc \
        --argjson n "${auth_created%%$'\t'*}" --arg u "${auth_created#*$'\t'}" \
        '{issue_number: $n, issue_url: $u}')"
    else
      log_event "warning" "$(jq -nc \
        --arg d "$auth_warning_detail" \
        '{detail: $d}')"
    fi
  fi
  log_event "stand-down" "$(jq -nc --arg r "$gh_auth_reason" --arg d "$gh_auth_detail" \
    '{reason: $r, cause: "unauthorized", detail: $d}')"
  set_node_state_terminal externally-blocked unauthorized
  exit 0
fi
}

_standdown_disk_space() {
# 2.0c Free disk space (requirement 2.0c, agent-ops#756; both directories,
# agent-ops#992). Free, like 2.0 and 2.0b: `df -Pk` costs nothing and touches
# no network, so it runs ahead of every check below that can spend.
# `scripts/doctor.sh` has read state_dir's and workspace_root's free space and
# warned below a fixed 2 GiB since before this check existed, but a warning
# only a human reads by hand does nothing for the cycle that writes into
# whatever room is actually left. On the ockham laptop that ran short, a write
# truncated mid-flight left zero-length git objects in both nodes' state
# mirrors, permanently disabling `git gc` (#604) — that is state_dir — and
# left 4.2 GB of orphaned clones behind it (#605) — that is workspace_root —
# starting work the host cannot finish is what made both possible, and this
# stands the cycle down before it tries, on either directory.
#
# `min_free_workspace_bytes` set to `0` turns the check off, for both
# directories, regardless of any footprint ever recorded — the same "0 is the
# off switch, unconditionally" convention `github_min_core_budget`/
# `github_min_graphql_budget` use. Otherwise the threshold this gate actually
# reads is not `min_free_workspace_bytes` itself but
# `disk_space_effective_min_bytes`'s derivation over it (agent-ops#904, the
# residual of #756): `max(min_free_workspace_bytes, workspace_headroom_factor
# × the largest clone-footprint this fleet has ever recorded)`, read back
# from `union_log` — already a local, already-fetched read by the time this
# runs, so deriving the threshold costs no network call of its own.
# `min_free_workspace_bytes` is the floor *under* that derivation, never a
# ceiling; with no footprint recorded (a fleet's first cycle, or a union log
# this node cannot read) the floor alone governs. `lib/disk-space.sh` is the
# one place free space is read and judged, so doctor.sh's own advisory
# warning and this gate cannot silently disagree about what "low" means, nor
# about which directories that covers, nor about which bound governed.
# Where state_dir and workspace_root share a filesystem — the common case, one
# home directory holding both — `disk_space_same_filesystem` collapses this to
# the one `df` reading requirement 2.0c always took; a split deployment (the
# shipped `deploy/docker/compose.yaml` mounts them as two separate volumes)
# takes one reading per directory instead.
#
# An unreadable `df` is not a stand-down, the same "no evidence" reasoning
# 2.0's own `unknown` rests on, for either directory: `disk_space_verdict`
# reads it as `ok`.
if (( min_free_workspace_bytes > 0 )); then
  disk_footprint_line=""
  [[ -s "$union_log" ]] && disk_footprint_line="$(disk_space_largest_footprint < "$union_log")"
  if [[ "$disk_footprint_line" == *$'\t'* ]]; then
    disk_footprint_bytes="${disk_footprint_line%%$'\t'*}"
    disk_footprint_repo="${disk_footprint_line#*$'\t'}"
  else
    disk_footprint_bytes=""
    disk_footprint_repo=""
  fi
  disk_effective_min_bytes="$(disk_space_effective_min_bytes \
    "$min_free_workspace_bytes" "$workspace_headroom_factor" "$disk_footprint_bytes")"
  disk_governed_by="$(disk_space_governed_by "$min_free_workspace_bytes" "$disk_effective_min_bytes")"
  disk_standdown_path=""
  disk_standdown_free_kb=""
  if disk_space_same_filesystem "$state_dir" "$workspace_root"; then
    disk_free_kb="$(disk_space_free_kb "$workspace_root")"
    if [[ "$(disk_space_verdict "$disk_free_kb" "$disk_effective_min_bytes")" == "low" ]]; then
      disk_standdown_path="$workspace_root"
      disk_standdown_free_kb="$disk_free_kb"
    fi
  else
    disk_state_dir_free_kb="$(disk_space_free_kb "$state_dir")"
    disk_workspace_free_kb="$(disk_space_free_kb "$workspace_root")"
    disk_state_dir_low="false"
    disk_workspace_low="false"
    [[ "$(disk_space_verdict "$disk_state_dir_free_kb" "$disk_effective_min_bytes")" == "low" ]] \
      && disk_state_dir_low="true"
    [[ "$(disk_space_verdict "$disk_workspace_free_kb" "$disk_effective_min_bytes")" == "low" ]] \
      && disk_workspace_low="true"
    if [[ "$disk_state_dir_low" == "true" && "$disk_workspace_low" == "true" ]]; then
      # Both short: name the one with less free space.
      if (( disk_state_dir_free_kb <= disk_workspace_free_kb )); then
        disk_standdown_path="$state_dir"
        disk_standdown_free_kb="$disk_state_dir_free_kb"
      else
        disk_standdown_path="$workspace_root"
        disk_standdown_free_kb="$disk_workspace_free_kb"
      fi
    elif [[ "$disk_state_dir_low" == "true" ]]; then
      disk_standdown_path="$state_dir"
      disk_standdown_free_kb="$disk_state_dir_free_kb"
    elif [[ "$disk_workspace_low" == "true" ]]; then
      disk_standdown_path="$workspace_root"
      disk_standdown_free_kb="$disk_workspace_free_kb"
    fi
  fi
  if [[ -n "$disk_standdown_path" ]]; then
    if [[ "$disk_standdown_free_kb" =~ ^[0-9]+$ ]] && (( disk_standdown_free_kb == 0 )); then
      disk_standdown_cause="disk-full"
    else
      disk_standdown_cause="disk-low"
    fi
    log_event "stand-down" "$(jq -nc \
      --arg r "$(disk_space_describe "$disk_standdown_path" "$disk_standdown_free_kb" \
        "$disk_effective_min_bytes" "$disk_governed_by" "$disk_footprint_repo" \
        "$disk_footprint_bytes" "$workspace_headroom_factor")" \
      --arg cause "$disk_standdown_cause" --arg path "$disk_standdown_path" --arg free_kb "$disk_standdown_free_kb" \
      --arg governed_by "$disk_governed_by" --argjson min_bytes "$disk_effective_min_bytes" \
      --arg repo "$disk_footprint_repo" --arg footprint_bytes "$disk_footprint_bytes" \
      '{reason: $r, cause: $cause, path: $path, free_kb: $free_kb,
         governed_by: $governed_by, min_bytes: $min_bytes}
       + (if $governed_by == "derived" then {repo: $repo, footprint_bytes: ($footprint_bytes | tonumber)} else {} end)')"
    set_node_state_terminal externally-blocked "$disk_standdown_cause"
    exit 0
  fi
fi
}

_standdown_host_memory() {
# 2.0f Free host memory (requirement 2.0f). Free, and for the same reason as
# 2.0c immediately above: reading `/proc/meminfo` touches no network and costs
# nothing, so it runs ahead of every check below that can spend. 2.0c stands a
# cycle down when the host is short of disk; nothing did the same for memory,
# and on the ockham WSL2 host that is the half that keeps biting. The VM is
# capped at 6 GiB, both nodes' cycles overlap for most of every hour, and a
# cycle that starts into a host with no headroom pushes the VM into a
# Windows-backed swap file — whereupon the machine stalls, and a git write
# truncated by the stall leaves the zero-length objects that permanently
# disabled `git gc` (#604). A stand-down costs one cycle; the freeze costs the
# host.
#
# MemAvailable, not MemFree, and the host's rather than this cgroup's — see
# lib/memory.sh's header for why each is the right meter. `lib/memory.sh` is
# the one place free memory is read and judged, so doctor.sh's own advisory
# warning and this gate cannot silently disagree about what "low" means.
#
# An unreadable `/proc/meminfo` is not a stand-down, the same "no evidence"
# reasoning 2.0's `unknown` and 2.0c's own gate rest on: `memory_verdict`
# reads it as `ok`.
if (( min_free_memory_bytes > 0 )); then
  memory_free_kb="$(memory_available_kb)"
  if [[ "$(memory_verdict "$memory_free_kb" "$min_free_memory_bytes")" == "low" ]]; then
    log_event "stand-down" "$(jq -nc \
      --arg r "$(memory_describe "$memory_free_kb" "$min_free_memory_bytes")" \
      --arg cause "memory-low" --arg free_kb "$memory_free_kb" \
      --arg total_kb "$(memory_total_kb)" \
      '{reason: $r, cause: $cause, free_kb: $free_kb, total_kb: $total_kb}')"
    set_node_state_terminal externally-blocked memory-low
    exit 0
  fi
fi
}

_standdown_cgroup_memory_throttle() {
# 2.0i Parent-cgroup memory throttle (requirement 2.0i, agent-ops#2469). Free,
# and for the same reason as 2.0c/2.0f immediately above: every value this
# reads is already bind-mounted read-only (the three MEMORY_CGROUP_PARENT_*
# windows 2.0f's own header documents) or sitting in this node's own
# state_dir, no network call of its own. 2.0f protects against the *host's*
# own exhaustion; this protects against the failure 2.0f cannot see at all —
# a node whose *parent* cgroup is throttling it under memory.high while the
# host itself has gigabytes free. `doctor.sh` has warned on this for a long
# time ("it is throttling right now") and nothing ever acted on the warning;
# meanwhile `kill_reason: inactivity` ends a disproportionate share of this
# node's own stages whenever the parent is in this band (agent-ops#2382,
# #1634 name what that kill costs).
#
# `memory_throttle_check` (below, defined at file scope so the function
# exists whether or not this call is ever reached) is called a second time,
# verbatim, immediately before the Co-Ordinator engages (agent-cycle.sh's own
# spine) — this slot alone is stale by the time a model stage actually
# starts, since the gather phase between here and there routinely takes
# longer than the interval a throttle band can open and close in.
memory_throttle_check
}

_standdown_host_budget() {
# 2.0g Host budget (requirement 2.0g, agent-ops#757). Free, and for the same
# reason as 2.0c/2.0f immediately above: this reads a file already sitting in
# this node's own state_dir, no network and no docker socket of its own (the
# runtime deliberately holds neither, agent-ops#603), so it runs in the same
# band as the other two. 2.0c and 2.0f each protect the host against *this*
# node's own next cycle; neither says anything about the *other* containers
# sharing the same host — the two-Compose-projects-per-host layout
# deploy/docker/compose.yaml's own D14 comment already names, where each
# project sizes its ceilings as though it owned the whole machine. Nothing
# bounded the sum of those ceilings until this check: measured on ockham
# 2026-08-24, six containers each believed they could take the whole 7.457 GiB
# VM, and the host froze repeatedly.
#
# `host_budget_enforce` off (the default) turns this whole check into a
# no-op: the host-facts collector (scripts/collect-host-facts.sh,
# agent-ops#1283) already publishes the sum and its headroom in every
# record regardless, so the figures are visible before anything binds on
# them without this gate refusing a single cycle — "an operator who
# knowingly overcommits a development box should be able to say so once"
# (the issue's own words) is exactly what leaving this off does.
if [[ "$host_budget_enforce" == "true" ]]; then
  # `|| true` is load-bearing, not decoration: agent-cycle.sh sources this
  # file under `set -euo pipefail` and calls `run_standdown_checks` bare, so
  # a `cat` that fails on a record this node has not published yet would
  # abort the whole cycle with 1 here instead of falling through — the
  # opposite of the "no evidence, no stand-down" this block exists to hold
  # to. 2.0c/2.0f have no such hazard only because `disk_space_free_kb`/
  # `memory_available_kb` swallow their own unreadable meter and return 0.
  host_budget_record="$(cat "$state_dir/host-facts/$node_name.json" 2>/dev/null || true)"
  # No fabricated verdict from a record that does not exist yet (a fresh
  # node whose collector has not completed a first pass), does not parse, or
  # predates this feature / carries no compose driver's `budget` section (a
  # Kubernetes node, out of scope — see the issue's own "Why Kubernetes does
  # not close this") — the same "no evidence, no stand-down" reasoning 2.0c's
  # unreadable `df` and 2.0f's unreadable `/proc/meminfo` already rest on.
  if [[ -n "$host_budget_record" ]] && jq -e . >/dev/null 2>&1 <<<"$host_budget_record"; then
    host_budget_summary="$(jq -c '.budget // empty' <<<"$host_budget_record" 2>/dev/null)"
    if [[ -n "$host_budget_summary" && "$host_budget_summary" != "null" ]]; then
      host_budget_mem_declared="$(jq -r '.mem_declared_bytes // 0' <<<"$host_budget_summary")"
      host_budget_mem_total="$(jq -r '.mem_total_bytes // empty' <<<"$host_budget_summary")"
      host_budget_cpu_declared="$(jq -r '.cpu_declared_nanos // 0' <<<"$host_budget_summary")"
      host_budget_cpu_count="$(jq -r '.cpu_count // empty' <<<"$host_budget_summary")"
      host_budget_mem_verdict="$(host_budget_mem_verdict "$host_budget_mem_declared" "$host_budget_mem_total" "$host_budget_reserved_memory_bytes")"
      host_budget_cpu_verdict="$(host_budget_cpu_verdict "$host_budget_cpu_declared" "$host_budget_cpu_count" "$host_budget_reserved_cpus")"
      if [[ "$host_budget_mem_verdict" == "over" || "$host_budget_cpu_verdict" == "over" ]]; then
        log_event "stand-down" "$(jq -nc \
          --arg r "$(host_budget_describe "$host_budget_summary" "$host_budget_reserved_memory_bytes" "$host_budget_reserved_cpus")" \
          --arg cause "host-overcommit" --argjson budget "$host_budget_summary" \
          --arg mem_verdict "$host_budget_mem_verdict" --arg cpu_verdict "$host_budget_cpu_verdict" \
          '{reason: $r, cause: $cause, budget: $budget, mem_verdict: $mem_verdict, cpu_verdict: $cpu_verdict}')"
        set_node_state_terminal externally-blocked host-overcommit
        exit 0
      fi
    fi
  fi
fi
}

_standdown_model_credential_check() {
# 2.0h Model credential check (requirement 2.0h, agent-ops#2308). The model
# path has no equivalent of 2.0b above: the first thing that exercises
# ANTHROPIC_API_KEY (or a subscription login) is the Co-Ordinator itself,
# after the GitHub gather, so a refused credential crash-loops every stage
# that follows it. On 2026-10-10 the owner replaced every node's key with one
# minted without a workspace scope, and for eleven hours all four nodes ran
# the Co-Ordinator's full gather, every cycle, before a human traced the
# refusal by hand reading `api_message` off the log (issues #2297/#2298/
# #2299, the crash-loop ladder those nodes' stand-downs filed, all pointed at
# `.out` files inside a container rather than at the API's own words already
# sitting on the event).
#
# It sits here, last of the 2.0 band, rather than beside the 2.0b check it
# otherwise mirrors, because it is the first check that spends: 2.0c, 2.0f
# and 2.0g each run "ahead of every check below that can spend" — their own
# words — and this one writes a probe transcript and its own state file into
# the very `state_dir` 2.0c exists to guard, whose exhaustion left
# zero-length git objects in two nodes' mirrors (#604). Catching a refused
# credential one check earlier buys nothing; starting a spend into a host
# 2.0c would have stood down costs exactly what that band exists to prevent.
#
# One minimal invocation of the trivial model, through the same
# `run_model_stage` 1b's own usage-limit probe below already uses, judged by
# `stage_api_refusal_class` and `stage_api_refusal` together: a `refused`
# verdict whose own token names the credential — `authentication_failed`,
# `workspace_scope_refused`, or a 4xx `api_error_<status>` — stands the cycle
# down exactly as 2.0b's GitHub check does above, with
# `stage_api_refusal_message` (already truncated to 600 bytes) as the reason,
# so the log and the escalation both quote the API's own words rather than a
# bare token. A `transient` verdict (a 5xx, an overload) changes nothing:
# that is 2.1's business, not this check's, the same distinction
# `stage_api_refusal_class` exists to draw (agent-ops#1073). Nor does a
# `refused` verdict carrying any other token: that is a deterministic fault
# in something other than the credential, and 2.7's own crash-loop ladder is
# what reads it.
#
# Gated, unlike 2.0b: a free `/rate_limit` call costs nothing, but this one
# spends a fraction of a cent, so it runs only on the first cycle after this
# container started, or on any cycle whose own last probe here was itself
# refused or inconclusive — a `transient` 5xx/overload, or a crashed or
# timed-out launch, neither of which answered anything about the
# credential — so a healthy node pays this once per container lifetime, and
# an unhealthy or merely-not-yet-answered one keeps being caught cheaply
# rather than crash-looping again until its next restart (agent-ops#2554: an
# inconclusive first probe after a container start used to close this gate
# for the container's whole remaining lifetime, since the state write below
# already recorded that case as an empty, not `"refused"`, verdict).
# "First cycle after this container started" is read
# from `_updater_health_own_started` (lib/updater-health.sh) — this
# container's own PID 1 start time, the same reading
# `deploy/docker/watchtower-pre-update.sh`'s own roll ledger uses, and for
# the same reason: this node's hostname alone survives a watchtower roll
# (agent-ops#1072), so only the kernel's own process-start clock tells a
# fresh boot from a restart-in-place — cached in this node's own `state_dir`
# alongside the last probe's own verdict, so a cycle before the first-ever
# reading (state file absent, or the reading itself unavailable) always
# probes rather than silently comparing two empty strings as unchanged.
# `--dry-run` never probes, the same reasoning 1b's own gate rests on below: a
# cycle that promises to change nothing must not write a fresh escalation.
if ! (( DRY_RUN )); then
  cred_state_file="$state_dir/.credential-preflight.json"
  cred_container_started="$(_updater_health_own_started)"
  cred_prev_started=""
  cred_prev_verdict=""
  if [[ -s "$cred_state_file" ]]; then
    IFS=$'\t' read -r cred_prev_started cred_prev_verdict < <(jq -r \
      '(.container_started // "") + "\t" + (.verdict // "")' \
      "$cred_state_file" 2>/dev/null || printf '\t\n')
  fi
  if [[ ! -s "$cred_state_file" \
        || -z "$cred_container_started" \
        || "$cred_prev_started" != "$cred_container_started" \
        || -z "$cred_prev_verdict" \
        || "$cred_prev_verdict" == "refused" ]]; then
    cred_probe_out="$cycle_dir/credential-probe.out"
    cred_probe_rc=0
    # Drawn once, before the lane (issue #2247), into its own local rather
    # than overwriting `implementer_model_trivial` itself: that global is
    # read by several other files across this same cycle, which want the
    # configured value (or set handle), not whichever member this one probe
    # happened to draw.
    local cred_probe_model
    stage_model_resolve_into cred_probe_model "$implementer_model_trivial" "${cycle_id:-}:credential-probe"
    # 30 s, not 1b's 180 s: a single-word trivial-model reply needs nowhere
    # near that long, and since #2567 this probe can re-run every cycle of a
    # boot that keeps coming back inconclusive — unlike 1b's, which runs at
    # most once per freeze — so its timeout is also the worst-case per-cycle
    # latency a crashed or hung launch costs (agent-ops#2573).
    run_model_stage credential-probe 30 "$cred_probe_model" \
      "Reply with the single word: ok" "$cred_probe_out" "$cycle_dir" || cred_probe_rc=$?
    cred_probe_ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    # The probe's own spend, joined into the fleet-wide ledger like every
    # other launch through run_model_stage (issue #2239, D30), the same way
    # 1b's own limit-probe stage-end does fifty lines below: it never had a
    # stage-start, but it is still a real invocation that spent real tokens,
    # and without this event that spend would be invisible to log.jsonl even
    # though the cost scan always saw it in the transcript itself.
    # `lib/stage-health.sh`'s own stage list does not name
    # "credential-probe", so this carries no verdict risk for it.
    log_event "stage-end" "$(jq -nc --argjson rc "$cred_probe_rc" --arg kr "$stage_kill_reason" \
      --argjson m "$(metering_fields "$cred_probe_model" "$cred_probe_out" "$stage_gaps_json" "$stage_lane_json")" \
      '{stage: "credential-probe", exit_code: $rc} + (if $kr == "" then {} else {kill_reason: $kr} end) + $m')"
    cred_class="$(stage_api_refusal_class "$cred_probe_out")"
    cred_token="$(stage_api_refusal "$cred_probe_out")"
    # Both halves, exactly as the requirement states them: a `refused` class
    # *and* a token naming the credential itself. The class alone is too
    # broad — `stage_api_refusal_class`'s default arm deliberately grades
    # every unrecognised deterministic refusal `refused`, `credit_exhausted`
    # among them (`lib/substrate-grok-build.sh` synthesises that one for a
    # billing lapse), and standing a node down as `credential-refused` over
    # an exhausted balance would send the next reader at the key rather than
    # the account. The same gate `crash_loop_escalate`'s own credential hint
    # and `scripts/doctor.sh`'s unattended pass apply, so all three readers
    # name a credential fault by the same rule.
    if [[ "$cred_class" == "refused" ]] \
       && [[ "$cred_token" == "authentication_failed" \
             || "$cred_token" == "workspace_scope_refused" \
             || "$cred_token" =~ ^api_error_4[0-9][0-9]$ ]]; then
      cred_message="$(stage_api_refusal_message "$cred_probe_out")"
      jq -nc --arg s "$cred_container_started" '{container_started: $s, verdict: "refused"}' \
        > "$cred_state_file" 2>/dev/null || true
      cred_reason="The model credential was refused by the API — $cred_message"
      if [[ -n "$crash_loop_repo" && -n "$enabler_assignee" ]]; then
        cred_body="$cycle_dir/credential-refused-issue.md"
        # shellcheck disable=SC2016  # the backticks are the issue body's Markdown, not expansions
        {
          printf '## This node'"'"'s model credential was refused\n\n'
          printf -- '- node: `%s`\n- cycle: `%s`\n- the API'"'"'s own response:\n\n```\n%s\n```\n\n' \
            "$node_name" "$cycle_id" "$cred_message"
          printf 'Nothing clears this automatically — replace or remove `ANTHROPIC_API_KEY` in `.env` (then `docker compose up -d` to pick it up), or complete the subscription login (`docker compose exec scheduler claude`; no restart needed). Either way, the credential preflight re-probes on its own every cycle until it clears.\n\n'
          printf -- '---\nItem: `credential-refused:%s` · raised by the Script · cycle `%s` · node `%s`\n' \
            "$node_name" "$cycle_id" "$node_name"
        } > "$cred_body"
        if cred_created="$(create_escalation_issue "$crash_loop_repo" "credential-refused:$node_name" \
             "$enabler_escalation_label" \
             "Model credential rejected on node $node_name" \
             "$cred_body")" && [[ -n "$cred_created" ]]; then
          log_event "credential-refused-escalated" "$(jq -nc \
            --argjson n "${cred_created%%$'\t'*}" --arg u "${cred_created#*$'\t'}" \
            '{issue_number: $n, issue_url: $u}')"
        else
          log_event "warning" "$(jq -nc \
            --arg d "model credential refused but the escalation issue could not be filed — will retry next cycle" \
            '{detail: $d}')"
        fi
      fi
      log_event "stand-down" "$(jq -nc --arg r "$cred_reason" --arg d "$cred_message" --arg t "$cred_token" \
        '{reason: $r, cause: "credential-refused", detail: $d, token: $t}')"
      set_node_state_terminal externally-blocked credential-refused
      exit 0
    fi
    # Retirement, the credential-refused analogue of `crash_loop_retire_
    # resolved` (lib/enabler.sh) — but per node rather than fleet-wide, since
    # this escalation is filed per node and only that node's own probe can
    # speak to whether it has cleared (agent-ops#2311 is not a hazard here: a
    # staggered fleet recovery just means each node retires its own
    # escalation on its own probe, never a peer's). `cred_class` empty (not
    # `refused`, and not `transient` — a 5xx or an overload answers nothing
    # about the credential) alongside `cred_probe_rc == 0` is what tells a
    # genuine clean reply from both a credential refusal *and* a probe that
    # never produced a considered answer at all (a crashed or timed-out
    # launch, whose empty output also reads as `cred_class == ""`).
    #
    # The state write below only ever advances `cred_prev_verdict` to `"ok"`
    # on a genuine clean reply — never unconditionally, as it did before
    # #2511. Mirroring the filing side's own ordering (requirement-2.0h
    # above, "will retry next cycle"): a transient 5xx or a crashed probe
    # right after a `refused` verdict leaves the state untouched, so
    # `cred_prev_verdict` is still `"refused"` on the next probe and a later
    # genuinely clean reply still satisfies the comparison below rather than
    # having already been clobbered to a clean-looking value (case (c)). And
    # when the clean reply *is* the one that should retire a `refused`
    # verdict, the state only advances to `"ok"` if the retirement itself
    # actually succeeded — a failed lookup or a failed `gh issue close`
    # (cases (a)/(b)) leaves `cred_prev_verdict` at `"refused"` so the next
    # cycle retries the close instead of forfeiting it for the container's
    # whole remaining lifetime.
    #
    # The default itself must not survive a boot-id change unless it is
    # `"refused"` (agent-ops#2554, review round 2): an `"ok"` verdict answers
    # only for the boot that earned it, so carrying it onto a new boot's own
    # inconclusive first probe would close that new boot's gate on a
    # verdict it never itself confirmed — exactly the restart case this
    # paragraph's own reasoning above does not cover. `"refused"` is kept
    # across the boot change regardless, because that is the one verdict an
    # open escalation is still waiting on; losing it to a reset would leave
    # the escalation's eventual retirement unreachable.
    if [[ "$cred_prev_started" == "$cred_container_started" \
          || "$cred_prev_verdict" == "refused" ]]; then
      cred_new_verdict="$cred_prev_verdict"
    else
      cred_new_verdict=""
    fi
    if (( cred_probe_rc == 0 )) && [[ -z "$cred_class" ]]; then
      if [[ "$cred_prev_verdict" == "refused" ]] && [[ -n "$crash_loop_repo" ]]; then
        if credential_refused_retire_resolved "$crash_loop_repo" "$node_name" "$cycle_id" "$cred_probe_ts"; then
          cred_new_verdict="ok"
        else
          cred_new_verdict="refused"
        fi
      else
        cred_new_verdict="ok"
      fi
    fi
    jq -nc --arg s "$cred_container_started" --arg v "$cred_new_verdict" \
      '{container_started: $s, verdict: $v}' > "$cred_state_file" 2>/dev/null || true
  fi
fi
}

# credential_preflight_reopen (agent-ops#2943)
# Forces the 0h preflight above to re-probe on the next cycle, rather than
# trusting a now-stale "ok" verdict for the rest of this container's
# lifetime: a login that lapses mid-lifetime is first met by a stage's own
# attempt, not by the preflight's own probe, so the gate above
# (`cred_prev_verdict == "refused"` among its disjuncts) never reopens on its
# own until the next container restart. `handle_stage_failure`
# (lib/stage-attempt.sh) calls this the moment any stage's own attempt is
# refused `authentication_failed` — never on `workspace_scope_refused` or a
# 4xx, which are not what expires on their own with time the way a login
# does, and not this function's call to make; the Refiner scoped this item to
# `authentication_failed` alone.
#
# Writes `.credential-preflight.json` with verdict "refused" against this
# container's own current `container_started` reading — the identical shape
# the probe above writes on its own refused reply — so the next cycle's gate
# condition re-probes unconditionally, the same route a probe-detected
# refusal already takes. Best-effort, like every other state write in this
# file: a failed write costs at most one further stage repeating the same
# refusal before the next container restart reopens the gate anyway.
credential_preflight_reopen() {
  [[ -n "${state_dir:-}" ]] || return 0
  local cred_state_file="$state_dir/.credential-preflight.json" started
  started="$(_updater_health_own_started)"
  jq -nc --arg s "$started" '{container_started: $s, verdict: "refused"}' \
    > "$cred_state_file" 2>/dev/null || true
}

# limit_probe_model_for PROVIDER
# A bare, already-resolved model id on PROVIDER to spend requirement 2.1b's
# probe against (issue #2135) — the frozen provider's own adapter, since a
# probe on `implementer_model_trivial` proves nothing about whether a *different*
# provider's limit has lifted. Every model this cycle might launch is already
# resolved by the time `run_standdown_checks` runs (agent-cycle.sh's own
# `resolve_model_id_into` calls, ahead of this file's one call site), so this
# just scans them, cheapest-tier-shaped ones first, and returns the first
# whose own `MODEL_PROVIDER` entry matches — `implementer_model_trivial`
# itself first, so the single-provider install (every install before this
# issue) probes exactly the model it always has. A candidate that is itself a
# weighted-set handle (`lib/model-id.sh`'s `model_key_is_set`, issue #2247) is
# checked via `model_key_qualified_ids` instead of `MODEL_PROVIDER` — that
# table is keyed by bare model ids, never by a config key's own name, so a
# handle can only ever miss or coincidentally hit it — and when one or more
# of the set's own members resolve to PROVIDER, the first such member (by
# the set's own declared order, never a weighted draw) is returned: this is
# a single diagnostic probe spending one invocation, not a real launch under
# `stage_model_draw_into`'s weighted-by-lane contract, so determinism is
# correct here (agent-ops#2711). A set with no member on PROVIDER falls
# through to the next candidate exactly as a bare-id miss does. Always
# prints something: no configured model resolving to PROVIDER cannot happen
# for a provider this system itself just froze (some model's own launch is
# what proved it frozen), so rather than give the 2.1b call site below a
# third "could not even try" outcome to handle, the one truly impossible
# case falls back to `implementer_model_trivial` itself — the same model
# every install before this issue always probed with, which answers nothing
# new about PROVIDER but costs no more than the probe this replaces ever
# did.
limit_probe_model_for() {
  local provider="$1" m
  for m in "$implementer_model_trivial" "$implementer_model_default" \
           "$coordinator_model" "$reviewer_model_default" "$reviewer_model_complex" \
           "$enabler_model" "$refiner_model" \
           "$approver_model_default" "$approver_model_complex" "$approver_model_critical"; do
    [[ -n "$m" ]] || continue
    if model_key_is_set "$m"; then
      local set_qid
      set_qid="$(model_key_qualified_ids "" "$m" | jq -r --arg p "$provider/" \
        'map(select(startswith($p))) | .[0] // ""')"
      if [[ -n "$set_qid" ]]; then
        printf '%s' "${set_qid#*/}"
        return 0
      fi
      continue
    fi
    if [[ "${MODEL_PROVIDER[$m]:-anthropic}" == "$provider" ]]; then
      printf '%s' "$m"
      return 0
    fi
  done
  printf '%s' "$implementer_model_trivial"
}

# limit_lane_managed PROVIDER
# True (exit 0) iff lane management is actually running for PROVIDER on this
# node (issue #2242): its substrate declares a `substrate_<name>_lane_present`
# at all (`claude-code` today; xai's Grok Build does not — #2246), at least
# one of its two credentials is present (`stage_lane_any_present`'s own
# contract — with neither, `run_model_stage` launches unmanaged and
# `stage_lane` is left empty), and this process sourced the lane machinery in
# the first place (lib/lane.sh, lib/model-id.sh — this file's own tests
# source neither, the same gap its header's `model_key_is_set`/
# `stage_model_resolve_into` fallbacks already document). False is "this
# provider's launches carry no lane", which is exactly the shape every
# pre-#2242 record has.
limit_lane_managed() {
  local provider="$1" substrate fn
  declare -F lane_effective_open >/dev/null 2>&1 || return 1
  # `declare -p`, not a `${...:-}` default: reading one key of an associative
  # array this process never declared makes bash take it for an indexed one
  # and evaluate the key arithmetically, which under `set -u` is an unbound-
  # variable error rather than the empty default it looks like.
  declare -p PROVIDER_SUBSTRATE >/dev/null 2>&1 || return 1
  declare -p PROVIDER_LANES >/dev/null 2>&1 || return 1
  substrate="${PROVIDER_SUBSTRATE[$provider]:-claude-code}"
  fn="substrate_${substrate//-/_}_lane_present"
  declare -F "$fn" >/dev/null 2>&1 || return 1
  "$fn" api && return 0
  "$fn" subscription
}

# limit_probe_lane PROVIDER RECORD
# The lane requirement 2.1b's own probe must be *forced* onto (issue #2242),
# printed bare, or nothing at all where this provider's launches carry no
# lane. 2.1b probes exactly the lane this check has just judged frozen, and
# `stage_lane_draw` refuses to draw a frozen lane by design — so a probe left
# to the ordinary draw is refused `no-open-lane` and never launches, which
# would silently retire 2.1b itself. The split path below forces its lane
# literally, one probe per lane; the combined path asks this instead, since
# its one record may name no lane at all.
#
# RECORD's own `lane` when it names one (the lending above gives the combined
# path the frozen lane's own record); otherwise the lane a launch would have
# drawn had nothing been frozen — `api` first, matching `lane_effective_open`'s
# own precedence and `stage_lane_draw`'s default weighting. Nothing, where
# `limit_lane_managed` is false: `run_model_stage` then launches unmanaged
# exactly as it did before this issue, which is the right answer for a
# substrate with no lanes (xai) and for a node holding neither credential.
limit_probe_lane() {
  local provider="$1" rec="$2" lane
  lane="$(jq -r '.lane // empty' <<<"$rec" 2>/dev/null || true)"
  [[ -z "$lane" ]] || { printf '%s' "$lane"; return 0; }
  limit_lane_managed "$provider" || return 0
  limit_lane_configured_open "$provider" api && { printf 'api'; return 0; }
  limit_lane_configured_open "$provider" subscription && { printf 'subscription'; return 0; }
  return 0
}

# limit_lane_configured_open PROVIDER LANE
# True (exit 0) iff LANE is open for PROVIDER on this node by credential
# presence and `lanes` configuration alone (issue #2242) — exactly
# `stage_lane_draw`'s own openness test (lib/stage-run.sh) *minus* its
# `stage_lane_frozen` exclusion, which is the very thing 2.1's gate below is
# deciding rather than reading. One predicate, `lane_effective_open`
# (lib/lane.sh), shared with the draw and with `--status`, so the gate can
# never think a lane is available to fall through to that the next launch
# would refuse to draw (requirement 34a's own reason for that file existing).
#
# Permissive — open — in every case `limit_lane_managed` above calls false:
# each of those is a provider whose hits name no lane, so both lanes resolve
# to the same lane-wildcard bucket and the combined path below handles it as
# the single record it is — the caller's own guard never fires, and behaviour
# is identical to before this issue.
limit_lane_configured_open() {
  local provider="$1" lane="$2" substrate fn lanes_json present_api=0 present_sub=0
  limit_lane_managed "$provider" || return 0
  substrate="${PROVIDER_SUBSTRATE[$provider]:-claude-code}"
  fn="substrate_${substrate//-/_}_lane_present"
  "$fn" api && present_api=1
  "$fn" subscription && present_sub=1
  lanes_json="${PROVIDER_LANES[$provider]:-${STAGE_LANE_DEFAULT_JSON:-}}"
  [[ -n "$lanes_json" ]] || lanes_json="${STAGE_LANE_DEFAULT_JSON:-}"
  [[ -n "$lanes_json" ]] || return 0
  lane_effective_open "$lanes_json" "$lane" "$present_api" "$present_sub"
}

# _standdown_lane_closure_escalation — issue #2243's immediate owner-page: a
# lane closed for a cause only the owner can clear — a balance floor, a
# stale balance, or the provider's own credit exhaustion — pages at once,
# whether or not its sibling lane is open, rather than waiting on 2.1c's own
# aged escalation below, which never fires at all unless *every* lane of the
# provider has no open lane left. Run ahead of 2.1
# (`_standdown_usage_limit_cooldown`) in `run_standdown_checks`, deliberately:
# that check exits the cycle outright the moment every lane of
# `check_provider` is closed, and an exhaustion that closes both lanes at
# once must still page immediately rather than being silently absorbed into
# 2.1c's aged mechanism (or, worse, never reaching it at all because the
# cycle has already exited).
#
# Scoped to `check_provider` alone — the Co-Ordinator's own resolved
# provider — the same deliberate narrowing 2.1 itself takes ("the
# Implementer... re-check covers their own provider conservatively"): a
# provider this cycle's Co-Ordinator never resolves to still gets its ledger
# folded the first time anything of its own calls `lane_closure`
# (`stage_lane_frozen`, at that stage's own launch), just not proactively
# here. Never exits the cycle itself — filing an issue is a side effect, not
# a stand-down — so it always falls through to whatever runs next.
#
# De-duplicated by `create_escalation_issue`'s own open-issue guard
# (`escalation_dedup_match`), keyed on `lane-closure:<provider>/<lane>:
# <cause>` — stable, not time-stamped like 2.1c's own `since`-keyed ref,
# because a ledger closure carries no event-log history of when it first
# began the way a `limit-hit` does: it is a live fact, recomputed fresh every
# cycle from config and the union, not an accumulating record. One open
# issue per (provider, lane, cause) is enough to stop re-filing while the
# owner has not yet acted; once they close it, a closure that recurs later
# files a fresh one.
_standdown_lane_closure_escalation() {
  declare -F lane_closure >/dev/null 2>&1 || return 0
  [[ -n "${state_repo:-}" ]] || return 0
  (( DRY_RUN )) && return 0
  [[ -n "${crash_loop_repo:-}" && -n "${enabler_assignee:-}" ]] || return 0
  local lc_provider="${MODEL_PROVIDER[${coordinator_model:-}]:-anthropic}" lc_lane lc_closure lc_cause
  for lc_lane in api subscription; do
    lc_closure="$(lane_closure "$lc_provider" "$lc_lane" "$state_repo" "${state_dir:-}" "${union_log:-}" 2>/dev/null)" \
      || continue
    [[ "$(jq -r '.state // "open"' <<<"${lc_closure:-{\}}" 2>/dev/null)" == "closed" ]] || continue
    lc_cause="$(jq -r '.cause // ""' <<<"$lc_closure" 2>/dev/null)"
    case "$lc_cause" in
      balance-floor|balance-stale|exhausted) ;;
      *) continue ;;
    esac
    local lc_item="lane-closure:${lc_provider}/${lc_lane}:${lc_cause}"
    local lc_body="$cycle_dir/lane-closure-${lc_lane}-${lc_cause}.md"
    # shellcheck disable=SC2016  # the backticks are the issue body's Markdown, not expansions
    {
      printf '## %s/%s is closed (%s) and needs an owner act to clear\n\n' "$lc_provider" "$lc_lane" "$lc_cause"
      case "$lc_cause" in
        balance-floor)
          printf 'The estimated remaining balance (the declared `balance_usd` minus the lane'\''s own spend since `balance_as_of`) has reached `balance_floor_usd`. It clears only when the operator restates the balance — a config change, or `agent-cycle.sh --mix %s.balance_usd=<n>`.\n\n' "$lc_lane" ;;
        balance-stale)
          printf 'The declared balance is older than `analytics_retained_days` lets this node trust, so the lane closed rather than compute a remaining figure that might understate real spend. Restating the balance (a config change, or `agent-cycle.sh --mix %s.balance_usd=<n>`) clears it.\n\n' "$lc_lane" ;;
        exhausted)
          printf 'The provider refused a request against this lane for lack of credit. It clears on its own the moment a probe (requirement 2.1b) sees the account answer again — a top-up is what makes that happen.\n\n' ;;
      esac
      printf '```json\n%s\n```\n\n' "$lc_closure"
      printf -- '---\nItem: `%s` · raised by the Script · cycle `%s` · node `%s`\n' "$lc_item" "${cycle_id:-}" "${node_name:-}"
    } > "$lc_body"
    if lc_created="$(create_escalation_issue "$crash_loop_repo" "$lc_item" "$enabler_escalation_label" \
         "Credit mix: ${lc_provider}/${lc_lane} is closed (${lc_cause}) and needs an owner act to clear" "$lc_body")" \
       && [[ -n "$lc_created" ]]; then
      log_event "lane-closure-escalated" "$(jq -nc --arg p "$lc_provider" --arg l "$lc_lane" --arg c "$lc_cause" \
        --argjson n "${lc_created%%$'\t'*}" --arg u "${lc_created#*$'\t'}" \
        '{provider: $p, lane: $l, cause: $c, issue_number: $n, issue_url: $u}')"
    fi
  done
  return 0
}

_standdown_usage_limit_cooldown() {
# 2.1 Usage-limit cooldown, scoped to the (provider, lane) that hit it (issue
# #2135, scoped one level finer to the lane by issue #2242): every node
# shares one account per provider *and* per lane within it (the credential
# path — "api" or "subscription", lib/lane.sh), so a limit any node hits on
# one lane sends that provider's stages to its *other* lane until the
# reset — the actual fallthrough is `lib/stage-run.sh`'s own
# `stage_lane_draw`, which this check never calls into — and the provider as
# a whole stands down only once *every* lane of it is frozen. This check
# gates the Co-Ordinator, the very next stage, so it is scoped to the
# Co-Ordinator's own resolved provider; the Implementer launch
# (lib/coordinator-phase.sh 5d), whose provider is chosen per item, carries
# its own scoped check beside it. The Reviewer launch carries none yet —
# agent-ops#2661.
#
# Two carriers of the same signal per lane, and the later resume wins: the
# log union is as fresh as the last state-sync fetch, while fleet/limit.json
# is read live — it is what lets a limit one node hit a minute ago stop this
# cycle now, not a fetch interval from now. Either carrier can be retired
# early — automatically by the probe of 2.1b below when the resume time is
# this system's own guess, or by hand with `--clear-limit
# [<provider>[/<lane>]]` (2.1) — and both retirements work the same way: the
# union's reduction honours a `limit-cleared` event, and the flag is deleted
# outright when it governs this same (provider, lane) key.
#
# Both records are carried whole rather than reduced to a timestamp, so the
# logged reason can say whether `resume_at` is a stated reset or this system's
# own guess. Reporting a guess as a deadline is what let a stale stand-down
# outlive the limit that caused it and go unquestioned.
#
# The union is read once per lane, by `limit_union_state_for_lane`
# (lib/limit-detect.sh), for everything this check needs from it, narrowed to
# $check_provider and that lane: the governing hit, and the freeze's start and
# escalation memory for the escalation below — already folding in both
# wildcard buckets (every record naming no provider, from before issue #2133,
# and every record naming no lane, from before issue #2242), so a pre-#2135
# or pre-#2242 record still governs. The read skips a line that does not
# parse, so it fails only when it could not read at all (jq killed, say).
# That is reported rather than taken for "no limit in force" (#2037), and a
# union the snapshot could not build (`union_build_ok`, reported there) is
# treated exactly the same way without being read: the flag carrier decides
# on its own, as it does when the union simply holds no live hit, and
# `union_state_ok` tells the escalation that the union's answers are unknown
# rather than empty. `api` and `subscription` are read independently and
# compared as whole JSON records rather than folded together: when they are
# byte-identical (every hit before this issue named no lane at all, so both
# resolve to the same lane-wildcard bucket; so does a provider whose
# substrate manages no lanes at all, e.g. xai today), this check and 2.1b's
# probe below collapse to exactly the single-record form #2135 shipped,
# spending one probe, not two, for a provider this issue changes nothing
# about in practice.
check_provider="${MODEL_PROVIDER[$coordinator_model]:-anthropic}"
union_state_ok=1
(( union_build_ok )) || union_state_ok=0

union_state_api='{"record":null,"since":null,"escalated":[]}'
union_state_sub='{"record":null,"since":null,"escalated":[]}'
if (( union_state_ok )) && [[ -s "$union_log" ]]; then
  union_state_api="$(limit_union_state_for_lane "${check_provider:-anthropic}" api < "$union_log" 2>&1)" \
    || { guard_warn "cycle:union_record:api" "$union_state_api"; union_state_api=""; union_state_ok=0; }
  union_state_sub="$(limit_union_state_for_lane "${check_provider:-anthropic}" subscription < "$union_log" 2>&1)" \
    || { guard_warn "cycle:union_record:subscription" "$union_state_sub"; union_state_sub=""; union_state_ok=0; }
fi
[[ -n "$union_state_api" ]] || union_state_api='{"record":null,"since":null,"escalated":[]}'
[[ -n "$union_state_sub" ]] || union_state_sub='{"record":null,"since":null,"escalated":[]}'

union_record_api=""
union_record_sub=""
if (( union_state_ok )); then
  union_record_api="$(jq -c '.record // empty' <<<"$union_state_api" 2>&1)" \
    || { guard_warn "cycle:union_record:api" "$union_record_api"; union_record_api=""; union_state_ok=0; }
  union_record_sub="$(jq -c '.record // empty' <<<"$union_state_sub" 2>&1)" \
    || { guard_warn "cycle:union_record:subscription" "$union_record_sub"; union_record_sub=""; union_state_ok=0; }
fi
limit_flag_raw="$(fleet_flag_fetch "$state_repo" "$state_dir" limit)"
governing_api="$(limit_later_record "$union_record_api" \
  "$(limit_flag_record_for "$limit_flag_raw" "${check_provider:-anthropic}" api)")"
governing_sub="$(limit_later_record "$union_record_sub" \
  "$(limit_flag_record_for "$limit_flag_raw" "${check_provider:-anthropic}" subscription)")"
[[ -n "$governing_api" ]] || governing_api='{}'
[[ -n "$governing_sub" ]] || governing_sub='{}'
resume_at_api="$(jq -r '.resume_at // empty' <<<"$governing_api" 2>/dev/null || true)"
resume_at_sub="$(jq -r '.resume_at // empty' <<<"$governing_sub" 2>/dev/null || true)"
resume_epoch_api=0
resume_epoch_sub=0
now_epoch="$(date +%s)"
if [[ -n "$resume_at_api" ]]; then
  # TD-PPagop-26081407: `governing_api` is fleet state read across nodes
  # above (test 1); epoch 0 reads as "already expired" (test 2) -- the gate
  # this feeds decides whether the whole fleet stands down for an active
  # limit.
  resume_epoch_api="$(date -d "$resume_at_api" +%s 2>&1)" \
    || { guard_warn "cycle:resume_epoch:api" "$resume_epoch_api"; resume_epoch_api=0; }
fi
if [[ -n "$resume_at_sub" ]]; then
  resume_epoch_sub="$(date -d "$resume_at_sub" +%s 2>&1)" \
    || { guard_warn "cycle:resume_epoch:subscription" "$resume_epoch_sub"; resume_epoch_sub=0; }
fi
limit_frozen_api=0; (( resume_epoch_api > now_epoch )) && limit_frozen_api=1
limit_frozen_sub=0; (( resume_epoch_sub > now_epoch )) && limit_frozen_sub=1

# "Every lane of it is frozen" counts only the lanes this node could actually
# fall through to (issue #2242). A lane whose credential is absent, or which
# this provider's own `lanes` config closes, is no fallthrough for the frozen
# lane's stages — `stage_lane_draw` will not draw it either — so a provider
# whose *only* open lane freezes has no open lane left and must stand down
# now, exactly as it did before this issue scoped the record to a lane.
# Without this, the gate below reads a closed or absent sibling as merely
# "not frozen" and never fires: every launch is then refused by
# `run_model_stage`'s own `no-open-lane` path, which names config.json rather
# than the live limit, and 2.1b's probe, requirement 2's freeze escalation
# and the `externally-blocked usage-limit` node state are all skipped for a
# limit that is genuinely in force. That is the common shape, not an edge:
# `lane_effective_open`'s own default (`enabled` unset, every provider whose
# config.json names no `lanes` block) opens `subscription` only when `api` is
# *absent*, so an unconfigured provider has exactly one open lane.
#
# Expressed by lending the frozen lane's own record to its unopen sibling, so
# the single-record combined path below handles it as the one record it is:
# one probe, one escalation read, one stand-down reason, byte-identical to
# the way a provider with no lane split at all is handled. Guarded on the
# other lane being genuinely frozen, so two lanes shut by configuration
# alone stays what it already was — the pre-existing `no-open-lane` case,
# which owes no usage-limit stand-down and must not invent one.
if (( limit_frozen_api )) && ! (( limit_frozen_sub )) \
   && ! limit_lane_configured_open "${check_provider:-anthropic}" subscription; then
  governing_sub="$governing_api"; resume_at_sub="$resume_at_api"
  union_state_sub="$union_state_api"; limit_frozen_sub=1
elif (( limit_frozen_sub )) && ! (( limit_frozen_api )) \
   && ! limit_lane_configured_open "${check_provider:-anthropic}" api; then
  governing_api="$governing_sub"; resume_at_api="$resume_at_sub"
  union_state_api="$union_state_sub"; limit_frozen_api=1
fi

# A provider stands down only once every lane of it is frozen — one open
# lane is exactly what lets a stage fall through instead (`stage_lane_draw`).
# `governing_api`/`governing_sub` byte-identical (the common no-lane-split
# case above) collapses this whole check onto the single combined path
# below, so a provider this issue does not actually split never pays for two
# probes or two escalation reads.
if (( limit_frozen_api && limit_frozen_sub )) && [[ "$governing_api" == "$governing_sub" ]]; then
  governing="$governing_api"; resume_at="$resume_at_api"; union_state="$union_state_api"
  governing_class="$(jq -r '.class // "other"' <<<"$governing" 2>&1)" \
    || { guard_warn "cycle:governing_class" "$governing_class"; governing_class=other; }
  governing_known="$(limit_reset_known "$governing")"
  # Absent means auto: every record this system writes is a detector's, and
  # says so; `manual` only ever enters by an operator's hand. The distinction
  # is load-bearing in both directions (requirement 2; #244) — an automatic
  # stand-down may be probed and cleared early, a manual one must never be.
  governing_kind="$(jq -r '.kind // "auto"' <<<"$governing" 2>&1)" \
    || { guard_warn "cycle:governing_kind" "$governing_kind"; governing_kind=auto; }
  standing=1
  probe_note=""
  # 2.1b The estimated stand-down probes its own exit. When `reset_known` is
  # false, `resume_at` is this system's invented time and carries no
  # information about the limit — and the observed spend-cap message is
  # emitted equally when a 5-hour session window meets an exhausted cap,
  # which clears at the session rollover, most of a day before the invented
  # time (it did, on 2026-07-28: both hits cleared within the hour; the fleet
  # would have slept 24). So instead of sleeping on a guess, spend one
  # minimal invocation of the cheapest model asking the only authority there
  # is. The economics run the right way round on both sides: a limited
  # account answers the probe with the limit message at no token cost, and an
  # unlimited one answers for a fraction of a cent, once — the first clear
  # verdict retires the stand-down for the whole fleet, and the gate stops
  # firing. A *stated* reset is never probed: the message named the time, and
  # asking earlier is the one spend that buys nothing. Nor does --dry-run
  # probe: a cycle that promises to change nothing must not write
  # `limit-cleared`, and a probe whose verdict it would have to ignore is
  # pure cost. And a *manual* record is never probed at all: it is an
  # operator's decision, not a detector's inference, and no probe verdict is
  # evidence about whether the human still means it (#244).
  if [[ "$governing_kind" != "manual" && "$governing_known" != "true" ]] && ! (( DRY_RUN )); then
    probe_out="$cycle_dir/limit-probe.out"
    probe_rc=0
    # The frozen provider's own adapter (issue #2135): a reply from
    # $implementer_model_trivial proves nothing about an xai-provider freeze
    # if that model itself resolves to anthropic. limit_probe_model_for scans
    # every model this cycle resolved for the first on $check_provider,
    # $implementer_model_trivial itself first — so a single-provider install
    # probes exactly the model it always has (its own header explains why it
    # always prints something rather than ever requiring a "no model to
    # probe with" branch here).
    probe_model="$(limit_probe_model_for "${check_provider:-anthropic}")"
    # Drawn once, before the lane (issue #2247) — see the identical comment
    # on the credential probe above. limit_probe_model_for above never
    # returns a weighted-set handle (its own header explains why), so this
    # is a pass-through here, kept only for parity with every other
    # probe/launch call site in this file.
    local limit_probe_model
    stage_model_resolve_into limit_probe_model "$probe_model" "${cycle_id:-}:limit-probe"
    # Forced, never drawn (issue #2242): this probe's whole job is to ask the
    # lane that has just been judged frozen, and `stage_lane_draw` excludes a
    # frozen lane by design — so an undrawn probe is refused `no-open-lane`,
    # answers `inconclusive` over an empty transcript, and 2.1b quietly stops
    # working for every record that names no lane. `limit_probe_lane` prints
    # nothing where this provider's launches carry no lane at all, which is an
    # unmanaged launch exactly as before this issue. The split path below
    # forces its two lanes literally, for the same reason.
    probe_lane="$(limit_probe_lane "${check_provider:-anthropic}" "$governing")"
    run_model_stage limit-probe 180 "$limit_probe_model" \
      "Reply with the single word: ok" "$probe_out" "$cycle_dir" 0 "" "$probe_lane" || probe_rc=$?
    # The probe's own spend, joined into the fleet-wide ledger like every
    # other launch through run_model_stage (issue #2239, D30) — it never had
    # a stage-start, like 2.0h's own credential probe above, which requirement
    # 33 names beside it, but it is still a real invocation that spent real
    # tokens, and until this event existed that spend was invisible to
    # log.jsonl even though the cost scan always saw it in the transcript
    # itself. `lib/stage-health.sh`'s own stage list does not name
    # "limit-probe", so this carries no verdict risk for it.
    log_event "stage-end" "$(jq -nc --argjson rc "$probe_rc" --arg kr "$stage_kill_reason" \
      --argjson m "$(metering_fields "$limit_probe_model" "$probe_out" "$stage_gaps_json" "$stage_lane_json")" \
      '{stage: "limit-probe", exit_code: $rc} + (if $kr == "" then {} else {kill_reason: $kr} end) + $m')"
    probe_verdict="$(limit_probe_verdict "$(cat "$probe_out" 2>/dev/null || true)" \
      "$(cat "$probe_out.stderr" 2>/dev/null || true)" "${check_provider:-anthropic}")"
    case "$probe_verdict" in
      clear)
        # The same two carriers --clear-limit retires, for the same reason it
        # retires both: the stand-down lifts only when the later of the two
        # says so. The `limit-cleared` event outranks every earlier hit in
        # the union's reduction, for this provider alone; the flag is deleted
        # outright — not narrowed to this provider — because
        # fleet_limit_publish is extend-only and delete is the one write that
        # legitimately moves a resume earlier, and the flag holds only one
        # provider's own record at a time in any case (limit_flag_record_for's
        # own header).
        log_event "limit-cleared" "$(jq -nc --arg w "$resume_at" \
          --arg by "auto-probe@$node_name" --arg n "$node_name" --arg p "${check_provider:-anthropic}" \
          '{was: $w, reason: "probe answered: the limit behind this estimated stand-down is gone", by: $by, actor: $n, kind: "auto", provider: $p}')"
        notify_post_cycle "fleet-standdown-end" "standdown:usage-limit:${check_provider:-anthropic}" \
          "Usage-limit cooldown lifted (${check_provider:-anthropic})" "" "" \
          "probe answered: the limit behind this estimated stand-down (resume was $resume_at) is gone"
        # node-state (docs/reference/flow-schema.md, D21): the block just
        # lifted and this cycle continues past this point — an immediate
        # transition, not a terminal one (this call does not exit).
        log_node_state_transition overhead
        if [[ -n "$state_repo" ]]; then
          # >/dev/null: fleet_flag_delete now prints which of "deleted"/
          # "absent" it was (issue #426); this site only reads the return
          # code, and the raw word must not leak into the cycle's own stdout.
          # Deletes the whole flag — never scoped to $check_provider — since
          # the probe that just cleared is the one governing *this* provider;
          # a different provider's own record, if the flag happened to be
          # carrying one, was already superseded the moment this one hit
          # (fleet_limit_publish's own single-slot trade).
          fleet_flag_delete "$state_repo" "$state_dir" limit >/dev/null || log_event "warning" \
            '{"detail": "could not clear fleet/limit.json after a clear probe — peers reading it live stand down until their own probes answer"}'
        fi
        standing=0
        ;;
      limited)
        # The probe just observed the limit live, which is worth recording
        # for two reasons: the Enabler must not be engaged from the exit trap
        # moments after a limit was re-confirmed (requirement 35's guards),
        # and the probe's transcript may state what the original message did
        # not — a parseable reset upgrades `reset_known` to true and stops
        # the probing until a time that is finally real. stage_provider was
        # set by run_model_stage's own launch of $probe_model above, so
        # detect_and_log_limit_hit records this hit under $check_provider.
        detect_and_log_limit_hit "$probe_out" || true
        probe_note=" (probe: still limited)"
        ;;
      *)
        probe_note=" (probe: inconclusive)"
        ;;
    esac
  fi
  if (( standing )); then
    if [[ "$governing_kind" == "manual" ]]; then
      # An operator's stand-down explains itself and is honoured as written:
      # no probe ran above, nothing here clears it, and it ends at its own
      # resume_at or when the human runs --clear-limit (#244).
      governing_actor="$(jq -r '.actor // .node // "?"' <<<"$governing" 2>&1)" \
        || { guard_warn "cycle:governing_actor" "$governing_actor"; governing_actor='?'; }
      standdown_reason="manual stand-down (${check_provider:-anthropic}) until $resume_at, set by $governing_actor — never probed or auto-cleared; 'agent-cycle.sh --clear-limit ${check_provider:-anthropic}' lifts it early"
    else
      standdown_reason="usage-limit cooldown (${check_provider:-anthropic}) $(limit_describe "$resume_at" \
        "$governing_class" "$governing_known")$probe_note"
      # #244: a long-running *automatic* freeze for one provider is put in
      # front of a human — the operator did not choose it, so nobody is
      # watching it — while a manual stand-down never pages the person who
      # set it. Aged from the start of the current freeze (`since`, from the
      # union read above, already scoped to $check_provider), not from its
      # latest extension, and raised once per freeze per provider:
      # the `limit-freeze-escalated` events in the union (`escalated`) are the
      # memory, and create_escalation_issue's open-issue guard catches the
      # cross-node race the union has not yet carried.
      #
      # When the union could not be built or read, whether this freeze was
      # already escalated cannot be told, so nothing is filed this cycle and
      # a `warning` says so; the next cycle tries again. Filing anyway would
      # rest on the open-issue guard alone, which a closed escalation passes.
      #
      # When the union was read but holds no live hit — the stand-down rests
      # on fleet/limit.json alone — the freeze is aged from the governing
      # record's own `ts` instead, which is the flag record's time: when
      # `fleet_limit_publish` (lib/toggle.sh) last wrote it, and since it
      # rewrites `ts` on every extension, the latest extension rather than
      # the freeze's start. That time is the escalation's key and its
      # `since`. A record with no usable `ts` is reported, and the age test
      # skipped, rather than fed to GNU `date -d ""`, which answers midnight
      # today with status 0 — a freeze that would always read under a day
      # old (#2037).
      if (( limit_escalate_after_hours > 0 )) && ! (( DRY_RUN )) \
         && [[ -n "$crash_loop_repo" && -n "$enabler_assignee" ]]; then
        freeze_since=""
        freeze_basis="union"
        if ! (( union_state_ok )); then
          log_event "warning" "$(jq -nc \
            --arg d "automatic usage-limit freeze: the fleet log union could not be built or read this cycle, so whether this freeze was already escalated cannot be told; the escalation is not filed this cycle, and the next cycle tries again" \
            '{detail: $d}')"
        else
          freeze_since="$(jq -r '.since // empty' <<<"$union_state" 2>&1)" \
            || { guard_warn "freeze_since" "$freeze_since"; freeze_since=""; union_state_ok=0; }
          if (( union_state_ok )) && [[ -z "$freeze_since" ]]; then
            freeze_basis="flag"
            freeze_since="$(jq -r 'if (.ts | type) == "string" and .ts != "" then .ts
                else error("fleet/limit.json governs this freeze but records no ts, so its age cannot be told; the age test is skipped this cycle") end' \
                <<<"$governing" 2>&1)" \
              || { guard_warn "freeze_since:flag" "$freeze_since"; freeze_since=""; }
          fi
        fi
        if [[ -n "$freeze_since" ]]; then
          freeze_epoch="$(date -d "$freeze_since" +%s 2>&1)" \
            || { guard_warn "freeze_epoch" "$freeze_epoch"; freeze_epoch=0; }
          freeze_done="$(jq -r --arg s "$freeze_since" \
              'if ([.escalated[] | select(. == $s)] | length) > 0 then "escalated" else "" end' <<<"$union_state" 2>&1)" \
            || { guard_warn "freeze_done" "$freeze_done"; freeze_done="unknown"; }
          if [[ -z "$freeze_done" ]] && (( freeze_epoch > 0 )) \
             && (( now_epoch - freeze_epoch >= limit_escalate_after_hours * 3600 )); then
            freeze_body="$cycle_dir/limit-freeze-issue.md"
            if [[ "$freeze_basis" == "flag" ]]; then
              freeze_since_note="$freeze_since, the time fleet/limit.json was last written (it is rewritten on every extension, so this is the latest extension; the fleet log union holds no limit-hit for this freeze)"
            else
              freeze_since_note="$freeze_since"
            fi
            # shellcheck disable=SC2016  # the backticks are the issue body's Markdown, not expansions
            {
              printf '## The fleet has been standing down %s automatically since %s\n\n' "${check_provider:-anthropic}" "$freeze_since_note"
              printf 'Every cycle since then has stood down on an automatic usage-limit record for `%s`, and the freeze has now outlived `limit_escalate_after_hours` (%s h). The governing record:\n\n' "${check_provider:-anthropic}" "$limit_escalate_after_hours"
              printf '```json\n%s\n```\n\n' "$governing"
              printf 'If the limit is real, nothing is needed — the stand-down ends at its own resume time, and each cycle keeps probing an estimated one. If it has lapsed or was misread, `agent-cycle.sh --clear-limit %s <reason>` lifts it for this provider.\n\n' "${check_provider:-anthropic}"
              printf -- '---\nItem: `usage-limit-freeze:%s:%s` · raised by the Script · cycle `%s` · node `%s`\n' \
                "${check_provider:-anthropic}" "$freeze_since" "$cycle_id" "$node_name"
            } > "$freeze_body"
            if freeze_created="$(create_escalation_issue "$crash_loop_repo" \
                 "usage-limit-freeze:${check_provider:-anthropic}:$freeze_since" "$enabler_escalation_label" \
                 "Usage-limit freeze (${check_provider:-anthropic}): the fleet has stood down automatically since $freeze_since" \
                 "$freeze_body")" && [[ -n "$freeze_created" ]]; then
              log_event "limit-freeze-escalated" "$(jq -nc \
                --argjson n "${freeze_created%%$'\t'*}" --arg u "${freeze_created#*$'\t'}" \
                --arg s "$freeze_since" --arg b "$freeze_basis" --arg p "${check_provider:-anthropic}" \
                '{issue_number: $n, issue_url: $u, since: $s, since_basis: $b, provider: $p}')"
            else
              log_event "warning" "$(jq -nc \
                --arg d "automatic usage-limit freeze since $freeze_since exceeds ${limit_escalate_after_hours}h but the escalation issue could not be filed — will retry next cycle" \
                '{detail: $d}')"
            fi
          fi
        fi
      fi
    fi
    log_event "stand-down" "$(jq -nc --arg r "$standdown_reason" --arg p "${check_provider:-anthropic}" \
      '{reason: $r, cause: "usage-limit", provider: $p}')"
    notify_post_cycle "fleet-standdown-begin" "standdown:usage-limit:${check_provider:-anthropic}" \
      "Usage-limit cooldown in effect (${check_provider:-anthropic})" "" "" "$standdown_reason"
    set_node_state_terminal externally-blocked usage-limit
    exit 0
  fi
elif (( limit_frozen_api && limit_frozen_sub )); then
  # Both lanes are frozen under genuinely different records (issue #2242) —
  # the combined path above only ever handles the case where `api` and
  # `subscription` resolve to the identical record (no lane split in
  # practice). Each lane is judged, and probed, independently: a lane that
  # is itself a `kind: manual` closure, or already carries a stated reset,
  # is never probed, exactly as the combined path's own 2.1b reasoning
  # above; an estimated automatic freeze on either lane spends its own
  # minimal probe, so a provider with both lanes genuinely frozen can spend
  # up to two probes in the one cycle that first notices — the same
  # economics as the combined path's one, doubled only for the case that
  # actually needs two answers.
  governing_known_api="$(limit_reset_known "$governing_api")"
  governing_known_sub="$(limit_reset_known "$governing_sub")"
  governing_kind_api="$(jq -r '.kind // "auto"' <<<"$governing_api" 2>&1)" \
    || { guard_warn "cycle:governing_kind:api" "$governing_kind_api"; governing_kind_api=auto; }
  governing_kind_sub="$(jq -r '.kind // "auto"' <<<"$governing_sub" 2>&1)" \
    || { guard_warn "cycle:governing_kind:subscription" "$governing_kind_sub"; governing_kind_sub=auto; }
  probe_note_api=""
  probe_note_sub=""

  if [[ "$governing_kind_api" != "manual" && "$governing_known_api" != "true" ]] && ! (( DRY_RUN )); then
    probe_out="$cycle_dir/limit-probe-api.out"
    probe_rc=0
    probe_model="$(limit_probe_model_for "${check_provider:-anthropic}")"
    local limit_probe_model
    stage_model_resolve_into limit_probe_model "$probe_model" "${cycle_id:-}:limit-probe:api"
    run_model_stage limit-probe 180 "$limit_probe_model" \
      "Reply with the single word: ok" "$probe_out" "$cycle_dir" 0 "" api || probe_rc=$?
    log_event "stage-end" "$(jq -nc --argjson rc "$probe_rc" --arg kr "$stage_kill_reason" \
      --argjson m "$(metering_fields "$limit_probe_model" "$probe_out" "$stage_gaps_json" "$stage_lane_json")" \
      '{stage: "limit-probe", exit_code: $rc} + (if $kr == "" then {} else {kill_reason: $kr} end) + $m')"
    probe_verdict="$(limit_probe_verdict "$(cat "$probe_out" 2>/dev/null || true)" \
      "$(cat "$probe_out.stderr" 2>/dev/null || true)" "${check_provider:-anthropic}")"
    case "$probe_verdict" in
      clear)
        log_event "limit-cleared" "$(jq -nc --arg w "$resume_at_api" \
          --arg by "auto-probe@$node_name" --arg n "$node_name" --arg p "${check_provider:-anthropic}" \
          '{was: $w, reason: "probe answered: the limit behind this estimated stand-down is gone", by: $by, actor: $n, kind: "auto", provider: $p, lane: "api"}')"
        notify_post_cycle "fleet-standdown-end" "standdown:usage-limit:${check_provider:-anthropic}:api" \
          "Usage-limit cooldown lifted (${check_provider:-anthropic}/api)" "" "" \
          "probe answered: the limit behind this estimated stand-down (resume was $resume_at_api) is gone"
        # Only the flag's own (provider, api) key is deleted outright when it
        # is the flag's *current* occupant, by strict equality — never
        # limit_flag_record_for's own wildcard-tolerant match, which would
        # delete a wildcard record this clear says nothing about. The
        # single-slot flag may instead be carrying the subscription lane's
        # own record right now (fleet_limit_publish's own per-key
        # extend-only trade), which this clear must not disturb.
        if [[ -n "$state_repo" ]]; then
          flag_now_api="$(fleet_flag_fetch "$state_repo" "$state_dir" limit)"
          if [[ "$(jq -r '.provider // empty' <<<"$flag_now_api" 2>/dev/null || true)" == "${check_provider:-anthropic}" ]] \
             && [[ "$(jq -r '.lane // empty' <<<"$flag_now_api" 2>/dev/null || true)" == "api" ]]; then
            fleet_flag_delete "$state_repo" "$state_dir" limit >/dev/null || log_event "warning" \
              '{"detail": "could not clear fleet/limit.json after a clear probe — peers reading it live stand down until their own probes answer"}'
          fi
        fi
        limit_frozen_api=0
        ;;
      limited) detect_and_log_limit_hit "$probe_out" || true; probe_note_api=" (probe: still limited)" ;;
      *) probe_note_api=" (probe: inconclusive)" ;;
    esac
  fi

  if [[ "$governing_kind_sub" != "manual" && "$governing_known_sub" != "true" ]] && ! (( DRY_RUN )); then
    probe_out="$cycle_dir/limit-probe-subscription.out"
    probe_rc=0
    probe_model="$(limit_probe_model_for "${check_provider:-anthropic}")"
    local limit_probe_model
    stage_model_resolve_into limit_probe_model "$probe_model" "${cycle_id:-}:limit-probe:subscription"
    run_model_stage limit-probe 180 "$limit_probe_model" \
      "Reply with the single word: ok" "$probe_out" "$cycle_dir" 0 "" subscription || probe_rc=$?
    log_event "stage-end" "$(jq -nc --argjson rc "$probe_rc" --arg kr "$stage_kill_reason" \
      --argjson m "$(metering_fields "$limit_probe_model" "$probe_out" "$stage_gaps_json" "$stage_lane_json")" \
      '{stage: "limit-probe", exit_code: $rc} + (if $kr == "" then {} else {kill_reason: $kr} end) + $m')"
    probe_verdict="$(limit_probe_verdict "$(cat "$probe_out" 2>/dev/null || true)" \
      "$(cat "$probe_out.stderr" 2>/dev/null || true)" "${check_provider:-anthropic}")"
    case "$probe_verdict" in
      clear)
        log_event "limit-cleared" "$(jq -nc --arg w "$resume_at_sub" \
          --arg by "auto-probe@$node_name" --arg n "$node_name" --arg p "${check_provider:-anthropic}" \
          '{was: $w, reason: "probe answered: the limit behind this estimated stand-down is gone", by: $by, actor: $n, kind: "auto", provider: $p, lane: "subscription"}')"
        notify_post_cycle "fleet-standdown-end" "standdown:usage-limit:${check_provider:-anthropic}:subscription" \
          "Usage-limit cooldown lifted (${check_provider:-anthropic}/subscription)" "" "" \
          "probe answered: the limit behind this estimated stand-down (resume was $resume_at_sub) is gone"
        if [[ -n "$state_repo" ]]; then
          flag_now_sub="$(fleet_flag_fetch "$state_repo" "$state_dir" limit)"
          if [[ "$(jq -r '.provider // empty' <<<"$flag_now_sub" 2>/dev/null || true)" == "${check_provider:-anthropic}" ]] \
             && [[ "$(jq -r '.lane // empty' <<<"$flag_now_sub" 2>/dev/null || true)" == "subscription" ]]; then
            fleet_flag_delete "$state_repo" "$state_dir" limit >/dev/null || log_event "warning" \
              '{"detail": "could not clear fleet/limit.json after a clear probe — peers reading it live stand down until their own probes answer"}'
          fi
        fi
        limit_frozen_sub=0
        ;;
      limited) detect_and_log_limit_hit "$probe_out" || true; probe_note_sub=" (probe: still limited)" ;;
      *) probe_note_sub=" (probe: inconclusive)" ;;
    esac
  fi

  if (( limit_frozen_api && limit_frozen_sub )); then
    # Still fully frozen after probing either lane that needed it: the
    # provider as a whole stands down, naming both lanes and their own
    # resumes (issue #2242's own "the escalation names the lanes and their
    # resumes" — stated here too, since the stand-down reason is the same
    # sentence a human reads first).
    lane_reason_api="api $(if [[ "$governing_kind_api" == "manual" ]]; then
      governing_actor_api="$(jq -r '.actor // .node // "?"' <<<"$governing_api" 2>&1)" \
        || { guard_warn "cycle:governing_actor:api" "$governing_actor_api"; governing_actor_api='?'; }
      printf 'manual, set by %s, until %s' "$governing_actor_api" "$resume_at_api"
    else
      printf '%s%s' "$(limit_describe "$resume_at_api" \
        "$(jq -r '.class // "other"' <<<"$governing_api" 2>/dev/null || echo other)" "$governing_known_api")" \
        "$probe_note_api"
    fi)"
    lane_reason_sub="subscription $(if [[ "$governing_kind_sub" == "manual" ]]; then
      governing_actor_sub="$(jq -r '.actor // .node // "?"' <<<"$governing_sub" 2>&1)" \
        || { guard_warn "cycle:governing_actor:subscription" "$governing_actor_sub"; governing_actor_sub='?'; }
      printf 'manual, set by %s, until %s' "$governing_actor_sub" "$resume_at_sub"
    else
      printf '%s%s' "$(limit_describe "$resume_at_sub" \
        "$(jq -r '.class // "other"' <<<"$governing_sub" 2>/dev/null || echo other)" "$governing_known_sub")" \
        "$probe_note_sub"
    fi)"
    standdown_reason="usage-limit cooldown (${check_provider:-anthropic}): every lane is frozen — $lane_reason_api; $lane_reason_sub"

    # The escalation (requirement 2; #244) ages from the LATER of its
    # automatic lanes' own freeze starts — the moment the provider genuinely
    # had no open lane left, not the moment either lane individually froze.
    # Anchoring on the earlier one instead would escalate a lane that has
    # been frozen beside an open sibling for days the instant the sibling
    # also froze, even a second ago — exactly the "share shift, not an
    # outage" case issue #2242's own body says must not page: "fires while
    # the provider has had no open lane for that long" is the LATER lane's
    # own age, since before it froze too the earlier one's freeze was never
    # a full outage. A manual closure never pages the operator who set it,
    # on either lane, so a provider frozen by one manual and one automatic
    # lane still escalates on the automatic lane's own age alone; a provider
    # frozen by two manual closures never escalates at all.
    if (( limit_escalate_after_hours > 0 )) && ! (( DRY_RUN )) \
       && [[ -n "$crash_loop_repo" && -n "$enabler_assignee" ]] \
       && { [[ "$governing_kind_api" != "manual" ]] || [[ "$governing_kind_sub" != "manual" ]]; }; then
      if ! (( union_state_ok )); then
        log_event "warning" "$(jq -nc \
          --arg d "automatic usage-limit freeze: the fleet log union could not be built or read this cycle, so whether this freeze was already escalated cannot be told; the escalation is not filed this cycle, and the next cycle tries again" \
          '{detail: $d}')"
      else
        freeze_since=""
        freeze_basis="union"
        freeze_lanes=""
        if [[ "$governing_kind_api" != "manual" ]]; then
          freeze_since_api="$(jq -r '.since // empty' <<<"$union_state_api" 2>&1)" \
            || { guard_warn "freeze_since:api" "$freeze_since_api"; freeze_since_api=""; union_state_ok=0; }
          [[ -n "$freeze_since_api" ]] || freeze_since_api="$(jq -r 'if (.ts | type) == "string" and .ts != "" then .ts else empty end' \
            <<<"$governing_api" 2>/dev/null || true)"
          [[ -n "$freeze_since_api" ]] && { freeze_since="$freeze_since_api"; freeze_lanes="api"; }
        fi
        if [[ "$governing_kind_sub" != "manual" ]]; then
          freeze_since_sub="$(jq -r '.since // empty' <<<"$union_state_sub" 2>&1)" \
            || { guard_warn "freeze_since:subscription" "$freeze_since_sub"; freeze_since_sub=""; union_state_ok=0; }
          [[ -n "$freeze_since_sub" ]] || freeze_since_sub="$(jq -r 'if (.ts | type) == "string" and .ts != "" then .ts else empty end' \
            <<<"$governing_sub" 2>/dev/null || true)"
          if [[ -n "$freeze_since_sub" ]] \
             && { [[ -z "$freeze_since" ]] || [[ "$freeze_since_sub" > "$freeze_since" ]]; }; then
            freeze_since="$freeze_since_sub"
            freeze_lanes="${freeze_lanes:+$freeze_lanes, }subscription"
          elif [[ -n "$freeze_since_sub" ]]; then
            freeze_lanes="${freeze_lanes:+$freeze_lanes, }subscription"
          fi
        fi
        if (( union_state_ok )) && [[ -n "$freeze_since" ]]; then
          freeze_epoch="$(date -d "$freeze_since" +%s 2>&1)" \
            || { guard_warn "freeze_epoch" "$freeze_epoch"; freeze_epoch=0; }
          freeze_done="$(jq -r --arg s "$freeze_since" \
              'if ([.escalated[] | select(. == $s)] | length) > 0 then "escalated" else "" end' <<<"$union_state_api" 2>&1)" \
            || { guard_warn "freeze_done" "$freeze_done"; freeze_done="unknown"; }
          if [[ -z "$freeze_done" ]] && (( freeze_epoch > 0 )) \
             && (( now_epoch - freeze_epoch >= limit_escalate_after_hours * 3600 )); then
            freeze_body="$cycle_dir/limit-freeze-issue.md"
            # shellcheck disable=SC2016  # the backticks are the issue body's Markdown, not expansions
            {
              printf '## The fleet has been standing down %s automatically since %s\n\n' "${check_provider:-anthropic}" "$freeze_since"
              printf 'Every lane of `%s` has been frozen — no open lane for a stage of this provider to fall through to — since %s, and the freeze has now outlived `limit_escalate_after_hours` (%s h). The automatic lane(s) ageing this freeze: %s.\n\n' \
                "${check_provider:-anthropic}" "$freeze_since" "$limit_escalate_after_hours" "$freeze_lanes"
              printf 'api: `%s` until %s\nsubscription: `%s` until %s\n\n' \
                "$governing_api" "$resume_at_api" "$governing_sub" "$resume_at_sub"
              printf 'If either limit is real, nothing is needed — each lane'\''s own stand-down ends at its own resume time, and each cycle keeps probing an estimated one. If one has lapsed or was misread, `agent-cycle.sh --clear-limit %s/<lane> <reason>` lifts it for that lane alone.\n\n' \
                "${check_provider:-anthropic}"
              printf -- '---\nItem: `usage-limit-freeze:%s:%s` · raised by the Script · cycle `%s` · node `%s`\n' \
                "${check_provider:-anthropic}" "$freeze_since" "$cycle_id" "$node_name"
            } > "$freeze_body"
            if freeze_created="$(create_escalation_issue "$crash_loop_repo" \
                 "usage-limit-freeze:${check_provider:-anthropic}:$freeze_since" "$enabler_escalation_label" \
                 "Usage-limit freeze (${check_provider:-anthropic}): the fleet has stood down automatically since $freeze_since" \
                 "$freeze_body")" && [[ -n "$freeze_created" ]]; then
              log_event "limit-freeze-escalated" "$(jq -nc \
                --argjson n "${freeze_created%%$'\t'*}" --arg u "${freeze_created#*$'\t'}" \
                --arg s "$freeze_since" --arg b "$freeze_basis" --arg p "${check_provider:-anthropic}" \
                --arg l "$freeze_lanes" \
                '{issue_number: $n, issue_url: $u, since: $s, since_basis: $b, provider: $p, lanes: $l}')"
            else
              log_event "warning" "$(jq -nc \
                --arg d "automatic usage-limit freeze since $freeze_since exceeds ${limit_escalate_after_hours}h but the escalation issue could not be filed — will retry next cycle" \
                '{detail: $d}')"
            fi
          fi
        fi
      fi
    fi

    log_event "stand-down" "$(jq -nc --arg r "$standdown_reason" --arg p "${check_provider:-anthropic}" \
      '{reason: $r, cause: "usage-limit", provider: $p}')"
    notify_post_cycle "fleet-standdown-begin" "standdown:usage-limit:${check_provider:-anthropic}" \
      "Usage-limit cooldown in effect (${check_provider:-anthropic})" "" "" "$standdown_reason"
    set_node_state_terminal externally-blocked usage-limit
    exit 0
  else
    # A probe cleared one lane: the node-state block just lifted (the other
    # lane's own stage launches now fall through to it) and this cycle
    # continues past this point — an immediate transition, not a terminal
    # one (no exit here).
    log_node_state_transition overhead
  fi
fi
}

_standdown_claim_gc() {
# 2.1a Claim GC — sweep registry entries older than claim_ttl_hours (17a).
# Every node runs it, because it needs no coordination: a registry delete is
# sha-guarded, and a claim branch is deleted only if it is unmoved AND has no
# PR, so the worst race outcome is a no-op. Runs before 2.2 so the count
# there does not include entries this sweep just retired. Skipped on
# --dry-run: a cycle that promises to change nothing must not delete refs.
if ! (( DRY_RUN )); then
  "$SCRIPT_DIR/lib/claim.sh" gc >>"$cycle_dir/claim.log" 2>&1 || true
fi
}

_standdown_orphan_branch_sweep() {
# 2.1b Orphan-branch sweep (requirement 17b) — the state the gc above leaves
# behind on purpose. Retiring a moved branch's registry entry while keeping
# its ref is right for the work (pushed commits are never deleted) and wrong
# for the item: with no PR, nothing ever finds those commits again, every
# later claim 422s against the live ref, and the Co-Ordinator's exclusion
# reads it as "claimed, skip" — the item is wedged and nothing has said so.
# The sweep turns each provable orphan back into a state the pipeline already
# handles: a draft PR the abandoned-drafts source recovers, or (for a ref
# with nothing on it) no ref at all — or, for a branch a human has already
# declined (issue #1162), leaves the ref in place and says so (`skipped`)
# rather than wedging the item silently. Every node runs it, like the gc and for
# the same reason: GitHub rejects a second PR for the same head and a second
# ref delete is a no-op, so the worst race outcome is a warning. Fleet-wide
# like the gc, regardless of --repo. Skipped on --dry-run: the sweep opens
# PRs and deletes refs.
if ! (( DRY_RUN )); then
  while IFS= read -r sweep_slug; do
    [[ -n "$sweep_slug" ]] || continue
    while IFS= read -r sweep_action; do
      [[ -n "$sweep_action" ]] || continue
      case "$(jq -r '.action // ""' <<<"$sweep_action" 2>/dev/null || true)" in
        recovered) log_event "orphan-branch-recovered" \
          "$(jq -c --arg r "$sweep_slug" '{repo: $r} + del(.action)' <<<"$sweep_action")" ;;
        released)  log_event "orphan-branch-released" \
          "$(jq -c --arg r "$sweep_slug" '{repo: $r} + del(.action)' <<<"$sweep_action")" ;;
        skipped)   log_event "orphan-branch-skipped" \
          "$(jq -c --arg r "$sweep_slug" '{repo: $r} + del(.action)' <<<"$sweep_action")" ;;
        deferred|warning) log_event "warning" "$(jq -c --arg r "$sweep_slug" \
          '{detail: ("orphan-branch sweep (" + $r + "): " + (del(.repo) | tostring))}' \
          <<<"$sweep_action")" ;;
      esac
    done < <(timeout 120 "$SCRIPT_DIR/scripts/sweep-orphan-branches.sh" "$sweep_slug" "$union_log" \
               2>>"$cycle_dir/orphan-sweep.err" || true)
  done < <(jq -r '.repos[].slug' "$CONFIG_FILE" 2>/dev/null || true)
fi
}

_standdown_closing_keyword_sweep() {
# 2.1c Post-merge closing-keyword sweep (requirement 17c) — the backstop for
# requirement 25a's CI check: a merged, `pr_label`-labelled pull request that
# named an issue (the `agent-ops:closes-issue` marker, requirement 23b) but
# never carried a real closing keyword leaves that issue open forever, to be
# re-selected and re-voided by every cycle that reaches it (issue #240; PR
# #206's "Implements #198" kept #198 open three days after its own fix
# merged). Cheap and bounded — scripts/sweep-closed-issues.sh examines only
# the most recently updated merged PRs per repo — and idempotent by
# construction: it only ever acts on an issue GitHub itself still reports
# open. Fleet-wide like 2.1a/2.1b, regardless of --repo. Skipped on
# --dry-run: the sweep closes issues.
#
# The same sweep also retires any open `pr-<n>-approver-adjudication`
# escalation issue (requirement 8c) it finds merged — `approver-escalation-
# retired` below, `cause: "merged"` — the other half of requirement 8c's own
# `land`-path retirement in `lib/approver.sh`, for a pull request that merged
# some other way (agent-ops#1215).
if ! (( DRY_RUN )); then
  while IFS= read -r sweep_slug; do
    [[ -n "$sweep_slug" ]] || continue
    while IFS= read -r sweep_action; do
      [[ -n "$sweep_action" ]] || continue
      case "$(jq -r '.action // ""' <<<"$sweep_action" 2>/dev/null || true)" in
        closed) log_event "issue-closed-post-merge" \
          "$(jq -c --arg r "$sweep_slug" '{repo: $r, item: (.issue | tostring)} + del(.action)' <<<"$sweep_action")" ;;
        merge-observed) log_event "merge-observed" \
          "$(jq -c --arg r "$sweep_slug" '{repo: $r, stage: "sweep-closed-issues"} + del(.action)' <<<"$sweep_action")" ;;
        approver-escalation-retired) log_event "approver-escalation-retired" \
          "$(jq -c --arg r "$sweep_slug" '{repo: $r} + del(.action)' <<<"$sweep_action")" ;;
        deferred|warning) log_event "warning" "$(jq -c --arg r "$sweep_slug" \
          '{detail: ("closed-issue sweep (" + $r + "): " + (del(.repo) | tostring))}' \
          <<<"$sweep_action")" ;;
      esac
    done < <(timeout 120 "$SCRIPT_DIR/scripts/sweep-closed-issues.sh" "$sweep_slug" "$node_name" "$cycle_id" "$state_dir" \
               2>>"$cycle_dir/closed-issue-sweep.err" || true)
  done < <(jq -r '.repos[].slug' "$CONFIG_FILE" 2>/dev/null || true)
fi
}

_standdown_human_visibility_sweep() {
# 2.1d Human-visibility sweep (requirement 38) — the periodic half of the same
# guarantee requirement 38a keeps at the moment of handoff: every open, ready
# pull request this system raised gets a live review request whether or not
# any stage touched it this cycle, and an approved, mergeable, green one idle
# past `human_nudge_idle_hours` gets one nudge comment. Fleet-wide like the
# sweeps above and for the same reason — a review request or a comment either
# lands or it does not, so two nodes sweeping at once cost nothing but a
# redundant read. Skipped on --dry-run: the sweep requests reviews and posts
# comments.
#
# Its actions get their own event names rather than borrowing `pr-ready`, for
# the same reason 2.1b's do: the Publisher's outcome ladder reads `pr-ready` as
# "this cycle got a pull request to ready" and ranks it above every other
# reading, so a sweep that re-asked for a review on some other repo's
# long-since-ready pull request would rewrite the outcome of a cycle that stood
# down or selected nothing.
#
# Its `warning` events are appended into `union_log` the moment the sweep
# finishes (below), the same technique requirement 34j's own reconciliation
# uses to see its own cycle's freshly-logged events: `human_visibility_json`,
# computed later this cycle from `union_log` (requirement 38e), must see a
# violation this very sweep just found, not only one a previous cycle logged —
# otherwise the human-visibility hygiene pass a few hundred lines below would
# never catch what its own cycle's sweep just discovered, and the violation
# would sit one full cycle behind its own detection for no reason.
if ! (( DRY_RUN )); then
  log_lines_before="$(wc -l < "$log_file" 2>&1)" \
    || { guard_warn "log_lines_before" "$log_lines_before"; log_lines_before=0; }
  while IFS= read -r sweep_slug; do
    [[ -n "$sweep_slug" ]] || continue
    while IFS= read -r sweep_action; do
      [[ -n "$sweep_action" ]] || continue
      case "$(jq -r '.action // ""' <<<"$sweep_action" 2>/dev/null || true)" in
        human-review-requested) log_event "human-review-requested" \
          "$(jq -c --arg r "$sweep_slug" '{repo: $r} + del(.action)' <<<"$sweep_action")" ;;
        nudged) log_event "human-nudged" "$(jq -c --arg r "$sweep_slug" \
          '{repo: $r} + del(.action)' <<<"$sweep_action")" ;;
        dequeue-notice) log_event "human-dequeue-notice" "$(jq -c --arg r "$sweep_slug" \
          '{repo: $r} + del(.action)' <<<"$sweep_action")" ;;
        warning) log_event "warning" "$(jq -c --arg r "$sweep_slug" \
          '{detail: ("human-visibility sweep (" + $r + "): " + (del(.action) | tostring))}' \
          <<<"$sweep_action")" ;;
      esac
    done < <(timeout 120 "$SCRIPT_DIR/scripts/sweep-human-visibility.sh" "$sweep_slug" "$cycle_id" "$node_name" "$union_log" \
               2>>"$cycle_dir/human-visibility-sweep.err" || true)
  done < <(jq -r '.repos[].slug' "$CONFIG_FILE" 2>/dev/null || true)
  tail -n "+$(( log_lines_before + 1 ))" "$log_file" >> "$union_log" 2>/dev/null || true
fi

# Approver restale sweep (requirement 46, agent-ops#682) — a pull request the
# Approver refused whose own review has since gone stale (the Implementer
# answered it and pushed, but the cycle that pushed never lived long enough
# to reach its own Reviewer-then-Approver continuation) otherwise sits behind
# GitHub's own `requested_reviewers`, which silently no-ops for the
# Approver's Bot identity and so can never itself clear it — see
# `_approver_restale_sweep_repo`'s own header for the full candidate rule.
# Fleet-wide regardless of `--repo`, same as every sweep in this section: any
# repository at `merge_autonomy` above `human` may have one. Run before the
# landing-retry sweep below on purpose — a pull request this sweep freshly
# re-approves becomes exactly the standing-`APPROVED` candidate that sweep's
# own precondition looks for, so a genuine fix can clear both gaps in the one
# cycle that finds it rather than waiting a further cycle for the second.
# Skipped on `--dry-run`: it can post a review, dismiss one, or escalate.
if ! (( DRY_RUN )); then
  if restale_login="$(approver_token_identity_login "")" && [[ -n "$restale_login" ]]; then
    while IFS= read -r restale_slug; do
      [[ -n "$restale_slug" ]] || continue
      _approver_restale_sweep_repo "$restale_slug" "$restale_login"
    done < <(jq -r '.repos[].slug' "$CONFIG_FILE" 2>/dev/null || true)
  fi
fi
}

_standdown_landing_retry_sweep() {
# 2.1e Landing-retry sweep (TD-PPagop-26081701) — the tracked gap "## The
# Landing Gate" and requirement 8d gate 5 both name: a pull request the
# arming step already approved once, but could not land for a reason that
# can change without the pull request itself changing (the merge budget
# resetting, the kill switch or a per-repo freeze lifting, a
# `merge_autonomy`/`merge_autonomy_routine_sources` config change, a
# transient unreadable, a red required check going green), otherwise sits
# there until a human merges it by hand — forever, for the fail-closed
# unreadables. `_landing_retry_sweep_repo` (below) re-enters
# `_landing_stage_attempt`'s own seven gates verbatim for each candidate (RETRY
# set), rather than a second copy of them. Fleet-wide like the sweeps above,
# regardless of --repo: any repository at `agent-merges-routine` or above may
# have a stranded, Approver-approved pull request waiting. Skipped on
# --dry-run: it can land a pull request. `approver_token_identity_login` is
# asked once, fleet-wide (the Approver App's own login does not vary by
# repository), rather than once per repository as `_landing_stage_attempt`'s
# own gate 4 already does per pull request — an unreadable login here means
# nothing in the sweep can confirm a standing review, so the whole sweep is
# skipped for the cycle rather than every repository paying for the same
# unreadable credential.
if ! (( DRY_RUN )); then
  if retry_login="$(approver_token_identity_login "")" && [[ -n "$retry_login" ]]; then
    while IFS= read -r sweep_slug; do
      [[ -n "$sweep_slug" ]] || continue
      _landing_retry_sweep_repo "$sweep_slug" "$retry_login"
    done < <(jq -r '.repos[].slug' "$CONFIG_FILE" 2>/dev/null || true)
  fi
fi
}

_standdown_classifier_escape_audit() {
# 2.1f Classifier-escape audit (D18 Stage 2 exit criterion "zero classifier
# escapes"; agent-ops#572) — nothing above re-checks the *outcome* of a
# landing, only the decision that produced it: `scripts/detect-classifier-
# escapes.sh` is the independent, read-only audit, deliberately reimplementing
# `lib/landing.sh`'s protected-path list and never calling `landing_eligible`
# (its own header explains why), rather than being sourced or trusted the
# way `_landing_retry_sweep_repo` above reuses the real gates verbatim — an
# audit that shared the code it exists to check could not catch a bug in
# that shared code. Same sweep shape as `scripts/sweep-human-visibility.sh`
# (above): stdout is one JSON object per newly-audited pull request, this
# loop is what actually appends anything to the log — a standalone script
# never may, per requirement 33's single-writer rule. Fleet-wide regardless
# of `--repo`, and safe on `--dry-run`: it never arms or lands anything,
# only reads GitHub's own merged-PR record and the fleet log. Run every
# cycle rather than gated on `merge_autonomy`: idempotent against its own
# prior findings (LOG_FILE) for any pull request this repository has already
# produced a `classifier-escape`/`landing-audit`/`landing-audit-skip` event
# for, regardless of who merged it — a repository sitting below
# `agent-merges-routine`, where a merge under the Approver identity is rare
# or never happens, still pays the one `repos/SLUG/pulls/N` read each such
# pull request needs to learn who merged it, but only once: that fact is
# recorded (as `outcome: "not-approver"`, logged below as
# `landing-audit-skip`) exactly like an audited landing is, so it is never
# paid again on a later cycle. `timeout 120` bounds what a single cycle
# spends on this either way, and while a repository with a large backlog of
# never-yet-recorded pull requests may need several cycles to work through
# it, each cycle's budget goes further than the last rather than being
# pinned at a permanent frontier — see the script's own "Idempotency"
# section for what oldest-first candidate order buys and for the size of
# that backlog on this repository as of 2026-08-22. The same
# unreadable-login skip the retry sweep above uses applies here too — with
# no Approver identity to test `merged_by` against, nothing below could
# tell an autonomous landing apart from a human's own merge.
if escape_login="$(approver_token_identity_login "")" && [[ -n "$escape_login" ]]; then
  while IFS= read -r escape_slug; do
    [[ -n "$escape_slug" ]] || continue
    escape_log_lines_before="$(wc -l < "$log_file" 2>&1)" \
      || { guard_warn "escape_log_lines_before" "$escape_log_lines_before"; escape_log_lines_before=0; }
    while IFS= read -r escape_action; do
      [[ -n "$escape_action" ]] || continue
      case "$(jq -r '.outcome // ""' <<<"$escape_action" 2>/dev/null || true)" in
        escape) log_event "classifier-escape" "$(jq -c 'del(.outcome)' <<<"$escape_action")" ;;
        clean|unverifiable) log_event "landing-audit" "$(jq -c '.' <<<"$escape_action")" ;;
        not-approver) log_event "landing-audit-skip" "$(jq -c '.' <<<"$escape_action")" ;;
      esac
    done < <(timeout 120 "$SCRIPT_DIR/scripts/detect-classifier-escapes.sh" \
               "$escape_slug" "$escape_login" "$union_log" --config "$CONFIG_FILE" \
               2>>"$cycle_dir/classifier-escape-audit.err" || true)
    tail -n "+$(( escape_log_lines_before + 1 ))" "$log_file" >> "$union_log" 2>/dev/null || true
  done < <(jq -r '.repos[].slug' "$CONFIG_FILE" 2>/dev/null || true)
fi
}

_standdown_reservation_release_retry_sweep() {
# 2.1g Reservation-release retry sweep (TD-PPagop-26082427) — the durable
# backstop for a `_techdebt_unfile` (lib/tech-debt-file.sh) DELETE that could
# not land: rather than leaving an abandoned `td/<id>`/`td-record/<id>`
# reservation branch orphaned for good, that failure now writes a marker
# under `reservation-releases/` in the state repository, and this is the
# pass that retries it. One invocation, not a per-repo loop: every marker
# already names its own target repository, so a single pass covers
# whichever repositories have anything pending regardless of `--repo` or
# which repos this node is configured against — the same shape
# `lib/claim.sh gc` already uses for its own state-repo-wide sweep. Every
# node may run it concurrently: a second delete of an already-gone branch is
# a no-op and a second clear of an already-cleared marker is a 404 this
# script already treats as nothing to report. Skipped on --dry-run: it
# deletes refs and state-repo markers.
if ! (( DRY_RUN )); then
  while IFS= read -r pending_action; do
    [[ -n "$pending_action" ]] || continue
    case "$(jq -r '.action // ""' <<<"$pending_action" 2>/dev/null || true)" in
      released|absent) log_event "reservation-release-retried" \
        "$(jq -c 'del(.action) + {outcome: .action}' <<<"$pending_action")" ;;
      warning) log_event "warning" "$(jq -c \
        '{detail: ("reservation-release retry: " + (.repo // "") + " " + (.branch // "") + ": " + (.detail // ""))}' \
        <<<"$pending_action")" ;;
      reservation-release-stuck) log_event "reservation-release-stuck" \
        "$(jq -c 'del(.action)' <<<"$pending_action")" ;;
    esac
  done < <(timeout 120 "$SCRIPT_DIR/scripts/release-pending-reservations.sh" \
             2>>"$cycle_dir/reservation-release-sweep.err" || true)
fi
}

_standdown_backpressure() {
# 2.2 Back-pressure — across ALL configured repos, regardless of --repo.
#
# The stand-down is *deferred* rather than taken here (requirement 2.2a). Back-
# pressure throttles starting new work, and until the sources are gathered we do
# not know whether the only candidate is review-feedback — which finishes work
# already parked in whichever queue requirement 2.2's merge_autonomy-aware
# exclusion currently holds it in (a human's, below agent-merges-routine; see
# D18 WI-6 below) instead of adding to it. Standing down here would
# deadlock the pipeline exactly when it is most stuck: max_open_agent_prs PRs
# all waiting on the agent, and the one source that could clear them never
# reached. The cost of deferring is the handful of `gh` calls in step 3.
#
# A ready PR only counts toward the trip when the pipeline itself has a next
# action on it — `reviewDecision == CHANGES_REQUESTED`, the same "whose turn
# is it" rule requirement 3c's review-feedback candidate filter uses
# (scripts/gather-review-feedback.sh), so the two definitions cannot disagree.
# A ready PR that is approved, or awaiting a first or re-review with nothing
# currently `CHANGES_REQUESTED`-blocking it, is sitting in a human's queue only
# below agent-merges-routine (D18 WI-6, the level-aware loop below) — the
# pipeline cannot shrink that queue by declining to open new work, so counting
# it against the cap only back-pressures the fleet for a queue it has no lever
# to drain (agent-ops#246). At agent-merges-routine and above there is no such
# queue for it to sit in, and it counts like any other ready PR (see
# `backpressure_autonomous_rank` below).
#
# The count is taken in four parts — ready PRs awaiting a human (only below
# agent-merges-routine; see D18 WI-6 below), ready PRs awaiting the pipeline,
# draft PRs, live claims — because the trip decision needs only the
# human-queue-excluded sum, but the logged reason states the full split: a
# human-queue PR could fill the raw total without ever counting against the
# cap, at levels where such a queue exists; a pipeline-turn ready PR is that
# queue answered (or, at agent-merges-routine and above, simply the next
# ready PR) and now the agent's to act on; a draft is work in flight (the
# Implementer's own claim marker, requirement 23); an unraised claim is a
# registry entry whose PR does not yet exist. Which of them filled the gate
# is what a cap-tuning decision needs to know. Recording it here costs
# nothing; reconstructing it later means cycle-record archaeology.
#
# The listing's page size is stated (`GITHUB_PR_LIST_LIMIT`, lib/github-limit.sh)
# rather than left to `gh`'s undeclared default of 30, and a response that came
# back at it is treated as a trip. This is the one place in the pipeline where
# a truncated listing is actively dangerous: `gh` gives no signal that it
# capped, so the counts below would simply be low, and low counts open a gate
# whose whole purpose is to stay shut. Note that the raw listing is not bounded
# by `max_open_agent_prs` — a pull request sitting in whichever queue
# requirement 2.2's merge_autonomy-aware exclusion currently parks it in still
# carries `pr_label` and is deliberately excluded from the sum — so a repo can
# genuinely hold more open labelled PRs than the cap, and the cap is no
# guarantee the page was big enough.
#
# Live claims count toward the cap too: a claim is work in flight that has
# not yet surfaced as a PR, and N nodes counting only PRs would collectively
# overshoot by the work each other had claimed but not yet raised. Still
# approximate — two nodes can pass this check simultaneously — with a stated
# bound of max_open_agent_prs + (nodes - 1), transient.
#
# "Not yet surfaced as a PR" is the whole of it, and it is why each repo's
# claims are counted *here*, inside the same iteration as its own PR listing,
# rather than in a second loop of their own: `claim.sh count` is told which of
# this repo's pull requests the sum above already holds, and drops any claim
# that merely names one of them. Two claim shapes name a PR. The PR-keyed
# `pr-<n>` exclusion entry (issue #238) is held past its PR's own raising
# (issue #360) and `claim.sh` drops it unconditionally; the item claim beside
# it carries the `pr-<n>-<kind>-<scope>` ref the four finishing sources use,
# and until now it was counted — a claimed abandoned draft was its own draft
# PR *plus* its own claim, two against a cap it occupies once. Only the PRs
# actually inside the sum are passed, so a conflicted or dequeued PR that the
# rule above leaves out of the sum keeps counting through its claim, which is
# then the only record of it in flight.
ready_count=0
human_queue_count=0
draft_count=0
claim_count=0
listing_truncated=0
# Per-repo set of PR numbers this count already holds — its drafts and its
# CHANGES_REQUESTED-ready PRs, the same rule `counted_prs` below applies one
# repo at a time. An object keyed by slug, each value a JSON array of PR
# numbers. Requirement 2.2a's decision site reads this back to tell which of
# a repo's merge-conflict/dequeued candidates (gathered later, in step 3, so
# they cannot be folded in above) this count already counted and which it did
# not.
counted_prs_json='{}'
# The rank a repo's effective merge_autonomy level must reach before an
# otherwise-eligible ready pull request stops excluding from this loop's
# human-queue count (D18 WI-6, requirement 2.2's own level-aware paragraph)
# — loop-invariant, so it is resolved once rather than once per repo.
backpressure_autonomous_rank="$(merge_autonomy_rank agent-merges-routine)"
while IFS= read -r slug; do
  # D18 WI-6 (requirement 2.2's own level-aware paragraph): above
  # agent-merges-routine there is no human queue for an *otherwise-eligible*
  # ready pull request to sit in, so nothing is excluded from this repo's
  # count below for one the pipeline could actually land. Read once per
  # repo, against the effective level (never the configured one —
  # merge_autonomy_effective_level is the one function every reader of this
  # key must go through), so a fleet-wide kill switch or a merge-budget
  # freeze (requirement 2.3c) un-excludes those pull requests again by the
  # next cycle's process — this read is advisory, not an acting site, so it
  # is memoised for this process's whole run like every other advisory read
  # (requirement 2.3a, issue #513).
  slug_level="$(merge_autonomy_effective_level "$DEFAULTED_CONFIG" "$slug" "$state_repo" "$state_dir")"
  slug_level_rank="$(merge_autonomy_rank "$slug_level" 2>/dev/null)" || slug_level_rank=0
  prs_json="$(gh pr list -R "$slug" --state open --label "$pr_label" \
    --limit "$GITHUB_PR_LIST_LIMIT" --json number,isDraft,reviewDecision,headRefName,labels 2>/dev/null)" || prs_json=''
  [[ -n "$prs_json" ]] || prs_json='[]'
  counts="$(jq -r '[([.[] | select(.isDraft | not)] | length),
           ([.[] | select(.isDraft | not) | select(.reviewDecision != "CHANGES_REQUESTED")] | length),
           ([.[] | select(.isDraft)] | length),
           length] | @tsv' <<<"$prs_json" 2>/dev/null)" || counts=''
  IFS=$'\t' read -r n_ready n_human n_draft n_total <<<"$counts"
  [[ "$n_ready" =~ ^[0-9]+$ ]] || n_ready=0
  [[ "$n_human" =~ ^[0-9]+$ ]] || n_human=0
  [[ "$n_draft" =~ ^[0-9]+$ ]] || n_draft=0
  [[ "$n_total" =~ ^[0-9]+$ ]] || n_total=0
  # D18 WI-6, requirement 2.2's own "otherwise-eligible" qualifier: above
  # agent-merges-routine there is no human queue for a ready pull request the
  # pipeline could actually land — but one it is barred from landing, by
  # complexity or by source, still has no other actor to move it, so it
  # stays in the human queue exactly as it would below this level. Only a
  # non-CHANGES_REQUESTED one is asked about: a CHANGES_REQUESTED pull
  # request is pipeline-owed at every level whatever its grade or source
  # (`gather-review-feedback.sh` re-engages it, and that path consults
  # neither), so narrowing it into the human queue would make this level
  # hold *fewer* pull requests against the cap than the same repository does
  # at `human` — the one direction requirement 2.2 rules out. Restricting
  # the candidates keeps `n_human` a subset of the un-narrowed rule's own
  # answer rather than a different set. `landing_eligible`
  # itself is not called here: its protected-path gate is a live changed-file
  # read this decision has no need of (a protected path does not stop a
  # human from landing it, only the pipeline from doing so automatically),
  # so `landing_routine_eligible` (lib/landing.sh) — the same
  # _landing_routine_complexity/_landing_routine_sources primitives
  # `landing_eligible` itself reads — answers this alone, at no extra
  # network cost. SOURCE has no field on GitHub at all (a pull request's
  # source is fixed at claim time; `landing_retry_source_map`'s own header,
  # lib/union-log-scan.sh), so it is read back from one pass over the fleet's
  # union log — built once for this repository, below, shared across every
  # candidate rather than re-parsed per candidate (#1050), and lazily, only
  # when this repository has a candidate to spend it on, so a repository with
  # none reads the log no more often than it did before the map existed — the
  # same map the 2.1e landing-retry sweep now builds too, on the same terms
  # (`_landing_retry_sweep_repo`); a
  # candidate whose source cannot be resolved this way counts toward the
  # cap rather than being excluded from it (fail-closed — of the two ways
  # to be wrong here, opening work past a full cap is the one that is not
  # recoverable next cycle), with a warning naming the repository and the
  # pull request so an operator can see why it was not narrowed.
  ineligible_prs_json='[]'
  if (( slug_level_rank >= backpressure_autonomous_rank )); then
    backpressure_candidates="$(jq -c '.[] | select(.isDraft | not)
      | select(.reviewDecision != "CHANGES_REQUESTED")' <<<"$prs_json" 2>/dev/null)"
    cand_source_map='{}'
    if [[ -n "$backpressure_candidates" ]]; then
      cand_source_map="$(landing_retry_source_map "$slug" "$union_log")"
    fi
    while IFS= read -r cand; do
      [[ -n "$cand" ]] || continue
      cand_number="$(jq -r '.number' <<<"$cand")"
      cand_branch="$(jq -r '.headRefName' <<<"$cand")"
      cand_complexity="$(jq -r '((.labels // []) | map(.name)
        | map(select(startswith("complexity:"))) | first // "" | sub("^complexity:";""))' <<<"$cand")"
      cand_source="$(jq -r --arg b "$cand_branch" '.[$b].source // empty' <<<"$cand_source_map" 2>/dev/null)"
      if [[ -z "$cand_source" ]]; then
        log_event "warning" "$(jq -nc --arg r "$slug" --argjson n "$cand_number" \
          --arg d "back-pressure: $slug#$cand_number's originating source could not be resolved from the fleet log, so it is counted toward the cap rather than excluded from it (fail-closed)" \
          '{repo: $r, pr_number: $n, detail: $d}')"
        continue
      fi
      cand_elig="$(landing_routine_eligible "$DEFAULTED_CONFIG" "$slug" "$cand_complexity" "$cand_source")"
      if [[ "$cand_elig" != "eligible" ]]; then
        appended="$(jq -c --argjson n "$cand_number" '. + [$n]' <<<"$ineligible_prs_json" 2>/dev/null)"
        [[ -n "$appended" ]] && ineligible_prs_json="$appended"
      fi
    done <<<"$backpressure_candidates"
    [[ -n "$ineligible_prs_json" ]] || ineligible_prs_json='[]'
    n_human="$(jq 'length' <<<"$ineligible_prs_json" 2>/dev/null)" || n_human=0
    [[ "$n_human" =~ ^[0-9]+$ ]] || n_human=0
  fi
  if github_pr_list_truncated "$n_total"; then
    listing_truncated=1
    log_event "warning" "$(jq -nc --arg r "$slug" --arg l "$GITHUB_PR_LIST_LIMIT" --arg d \
      "back-pressure: $slug's open labelled pull requests came back at the ${GITHUB_PR_LIST_LIMIT}-item listing cap, so the count below is a floor, not a total; treating back-pressure as tripped rather than counting a truncated page" \
      '{repo: $r, limit: $l, detail: $d}')"
  fi
  ready_count=$(( ready_count + n_ready ))
  human_queue_count=$(( human_queue_count + n_human ))
  draft_count=$(( draft_count + n_draft ))
  # The pull requests this repo just contributed to the trip: its drafts, and
  # its ready ones the pipeline still owes a change — at agent-merges-routine
  # or above, every ready one `ineligible_prs_json` above did not just carve
  # out into the human queue (the same predicate `n_human` was built from,
  # so the two can never disagree about the same pull request), which leaves
  # its CHANGES_REQUESTED ones in the set here exactly as the branch below
  # keeps them, since the loop above never offers them as candidates.
  # Bounded by
  # GITHUB_PR_LIST_LIMIT, so it may ride argv (requirement 4g). An unreadable
  # listing leaves it empty, which counts every claim — the fail-closed
  # reading, matching the zeroed counts above.
  if (( slug_level_rank >= backpressure_autonomous_rank )); then
    counted_prs_array="$(jq -c --argjson ineligible "$ineligible_prs_json" \
      '[.[] | select(.isDraft or (([.number] - $ineligible) | length > 0)) | .number]' \
      <<<"$prs_json" 2>/dev/null)" || counted_prs_array='[]'
  else
    counted_prs_array="$(jq -c '[.[] | select(.isDraft or .reviewDecision == "CHANGES_REQUESTED") | .number]' \
      <<<"$prs_json" 2>/dev/null)" || counted_prs_array='[]'
  fi
  [[ -n "$counted_prs_array" ]] || counted_prs_array='[]'
  counted_prs="$(jq -r 'join(",")' <<<"$counted_prs_array" 2>/dev/null)" || counted_prs=''
  counted_prs_json="$(jq -c --arg s "$slug" --argjson ns "$counted_prs_array" \
    '. + {($s): $ns}' <<<"$counted_prs_json" 2>/dev/null)" || counted_prs_json='{}'
  n="$("$SCRIPT_DIR/lib/claim.sh" count "$slug" "$counted_prs" 2>&1)" \
    || { guard_warn "claim-count:$slug" "$n"; n=0; }
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  claim_count=$(( claim_count + n ))
done < <(jq -r '.[].slug' <<<"$all_repos_json")

pipeline_ready_count=$(( ready_count - human_queue_count ))
raw_open_count=$(( ready_count + draft_count + claim_count ))
adjusted_open_count=$(( pipeline_ready_count + draft_count + claim_count ))
open_composition="$pipeline_ready_count pipeline-owed + $draft_count draft + $claim_count unraised claim(s) — plus $human_queue_count waiting on human ($raw_open_count raw)"

backpressure_tripped=0
if (( adjusted_open_count >= max_open_agent_prs )); then
  backpressure_tripped=1
fi
# A truncated listing trips the gate on its own, whatever the visible sum came
# to: the counts are a floor and the real total is unknown, and of the two ways
# to be wrong — deferring a cycle that could have run, or opening work past a
# cap that was already full — only the first is recoverable next cycle.
if (( listing_truncated )); then
  backpressure_tripped=1
  open_composition="$open_composition — at least one repo's listing was truncated, so these are floors"
fi
}

# run_standdown_checks — the ladder's orchestrator: one call per band, in the
# order a cycle runs them. That order is this file's order, not its numbering's
# — 2.0c, 2.0f, 2.0i, 2.0g, 2.0h is the sequence the checks actually run in,
# the free and cheap ones ahead of every check that can spend, so the list
# below reads down the file rather than up the requirement ladder. Reordering
# it is a behavioural change, not a tidy-up.
#
# Each band is a plain function call, never a subshell, so an `exit 0` inside
# one ends the whole cycle where it stands and nothing below it here runs; and
# each sets the spine's own globals in place, so the ones the spine reads after
# this returns (`backpressure_tripped`, `open_composition`, … — the file header
# names them) are already set by the time it does.
run_standdown_checks() {
  _standdown_forge_auth_identity
  _standdown_github_api_budget
  _standdown_github_credential_check
  _standdown_disk_space
  _standdown_host_memory
  _standdown_cgroup_memory_throttle
  _standdown_host_budget
  _standdown_model_credential_check
  _standdown_lane_closure_escalation
  _standdown_usage_limit_cooldown
  _standdown_claim_gc
  _standdown_orphan_branch_sweep
  _standdown_closing_keyword_sweep
  _standdown_human_visibility_sweep
  _standdown_landing_retry_sweep
  _standdown_classifier_escape_audit
  _standdown_reservation_release_retry_sweep
  _standdown_backpressure
}

# memory_throttle_check — requirement 2.0i (agent-ops#2469). Defined at file
# scope, unlike every check above, because it is called from two places:
# once from 2.0i's own slot inside run_standdown_checks, in the cheap
# pre-flight band every other check in this file runs in, and again from
# agent-cycle.sh's own spine immediately before the Co-Ordinator engages — a
# median of 28 to 38 minutes later on the measured fleet (the pre-stage
# sweeps), long enough for a throttle band that opened after the first
# reading to matter before a model stage ever starts. A nested function
# inside run_standdown_checks would not exist yet if an earlier check in that
# ladder exits first, so the second call site could not reach it; this one
# is defined the moment lib/standdown.sh is sourced, before either call site
# can run.
#
# Reads every value through lib/memory.sh's own cgroup functions, never its
# own `/proc` or `/sys` paths, so this and `scripts/doctor.sh`'s advisory
# warning can never silently disagree about what "throttling" means. The
# previous reading lives in its own gate-owned file,
# `$state_dir/.memory-cgroup-throttle-state`, deliberately separate from
# doctor's own `.doctor-memory-events-high` (that file's own header) so
# neither reader's sampling interval moves the other's baseline.
#
# Exits the whole process with 0 when either signal trips — the rate
# (`max_cgroup_throttle_per_minute`) or, if configured on, the level
# (`min_cgroup_headroom_bytes`) — exactly like every other check in this
# ladder; returns normally (falls through to whatever the caller does next)
# otherwise. Off entirely when both thresholds are `0`.
memory_throttle_check() {
  (( max_cgroup_throttle_per_minute > 0 || min_cgroup_headroom_bytes > 0 )) || return 0

  local mt_state_file="$state_dir/.memory-cgroup-throttle-state"
  local mt_prev_ts="" mt_prev_high="" mt_prev_consecutive=0
  if [[ -s "$mt_state_file" ]]; then
    IFS=$'\t' read -r mt_prev_ts mt_prev_high mt_prev_consecutive < "$mt_state_file" 2>/dev/null || true
  fi
  [[ "$mt_prev_consecutive" =~ ^[0-9]+$ ]] || mt_prev_consecutive=0

  local mt_current_high mt_current_ts mt_current_mem mt_parent_high
  mt_current_high="$(memory_cgroup_parent_events_high)"
  mt_current_ts="$(date -u +%s)"
  mt_current_mem="$(memory_cgroup_field memory.current)"
  mt_parent_high="$(memory_cgroup_parent_high)"

  local mt_rate="" mt_elapsed_min=0
  if [[ "$mt_prev_ts" =~ ^[0-9]+$ ]]; then
    mt_elapsed_min=$(( (mt_current_ts - mt_prev_ts) / 60 ))
  fi
  mt_rate="$(memory_cgroup_throttle_rate_per_min "$mt_current_high" "$mt_current_ts" "$mt_prev_high" "$mt_prev_ts")"

  local mt_throttle_verdict="" mt_headroom_verdict=""
  if (( max_cgroup_throttle_per_minute > 0 )); then
    mt_throttle_verdict="$(memory_cgroup_throttle_verdict "$mt_current_high" "$mt_current_ts" \
      "$mt_prev_high" "$mt_prev_ts" "$max_cgroup_throttle_per_minute")"
  fi
  if (( min_cgroup_headroom_bytes > 0 )); then
    mt_headroom_verdict="$(memory_cgroup_headroom_verdict "$mt_current_mem" "$mt_parent_high" \
      "$min_cgroup_headroom_bytes")"
  fi

  # The reading is persisted whenever there is one to persist, regardless of
  # verdict — next cycle's delta needs it either way — but the consecutive
  # count only ever moves on positive evidence (a real "throttling" or a real
  # "ok"): a verdict of "" (no parent window, or this is the first reading)
  # is not evidence either way, so the count is left exactly where it was,
  # the same "silence must never retire an alarm" reasoning lib/crash-loop.sh
  # already rests on for its own escalation retirement. "There is one to
  # persist" is judged below by either verdict, not by the events reading
  # alone (agent-ops#2655): with `min_cgroup_headroom_bytes > 0`, a reachable
  # memory.current/memory.high pair reaches a real headroom verdict even when
  # the parent's memory.events window is unreadable, and that verdict's
  # effect on the consecutive count — reset or retirement included — still
  # has to land in the state file or it is lost the moment this process exits.
  local mt_triggered=0 mt_cleared=0 mt_new_consecutive="$mt_prev_consecutive" mt_reason=""
  if [[ "$mt_throttle_verdict" == "throttling" || "$mt_headroom_verdict" == "near-ceiling" ]]; then
    mt_triggered=1
    mt_new_consecutive=$(( mt_prev_consecutive + 1 ))
  elif [[ "$mt_throttle_verdict" == "ok" || "$mt_headroom_verdict" == "ok" ]]; then
    mt_cleared=1
    mt_new_consecutive=0
  fi

  # The retirement runs here, *before* the state write below, rather than
  # after it: that write is what decides whether a failed close can ever be
  # retried. The `mt_prev_consecutive >= memory_throttle_escalate_after`
  # test is the only thing that ever brings this node back to the close, and
  # a count already persisted as `0` can never satisfy it again — so a close
  # that failed would be forfeited for the container's whole remaining
  # lifetime, the exact regression agent-ops#2511 fixed for 0h. Keeping the
  # previous count whenever a retirement that was *owed* was not confirmed
  # *done* is what makes `memory_throttle_retire_resolved`'s own "will retry
  # next cycle" true: the three windows it returns non-zero for (the lookup
  # erroring, a payload jq cannot parse, the close itself failing) and the
  # two paths that never attempt it at all (`--dry-run`, no
  # `crash_loop_repo`) all leave the count where a later clean reading can
  # still reach the close. 0h's own caller guards its `cred_prev_verdict`
  # write the same way, for the same reason.
  #
  # Gated on `mt_cleared` — a real `ok` — and never on a merely empty
  # verdict: an unreadable parent window is the very condition an open
  # escalation here is about, not evidence that it has cleared, and retiring
  # on silence is exactly what the consecutive count's own "silence must
  # never retire an alarm" rule above already refuses to do. A clean reading
  # that never reached the threshold has nothing open to retire, so the
  # overwhelmingly common healthy path pays no `gh issue list` call at all.
  if (( mt_cleared )) && (( memory_throttle_escalate_after > 0 )) \
     && (( mt_prev_consecutive >= memory_throttle_escalate_after )); then
    if ! (( DRY_RUN )) && [[ -n "$crash_loop_repo" ]]; then
      memory_throttle_retire_resolved "$crash_loop_repo" "$node_name" "$cycle_id" \
        || mt_new_consecutive="$mt_prev_consecutive"
    else
      mt_new_consecutive="$mt_prev_consecutive"
    fi
  fi

  if [[ -n "$mt_current_high" || -n "$mt_throttle_verdict" || -n "$mt_headroom_verdict" ]]; then
    local mt_state_tmp="$mt_state_file.tmp.$$"
    # `IFS=$'\t' read` below treats tab as IFS whitespace, so an empty
    # middle field written as two adjacent tabs collapses on read: the
    # consecutive count shifts left into mt_prev_high and mt_prev_consecutive
    # falls back to 0 (agent-ops#2667 review). A non-numeric sentinel keeps
    # the field non-empty on disk while still reading as "no previous
    # reading" to memory_cgroup_throttle_rate_per_min's own numeric check.
    if printf '%s\t%s\t%s\n' "$mt_current_ts" "${mt_current_high:--}" "$mt_new_consecutive" \
         > "$mt_state_tmp" 2>/dev/null; then
      mv -f "$mt_state_tmp" "$mt_state_file" 2>/dev/null || rm -f "$mt_state_tmp" 2>/dev/null
    else
      rm -f "$mt_state_tmp" 2>/dev/null || true
    fi
  fi

  if (( mt_triggered )); then
    if [[ "$mt_throttle_verdict" == "throttling" ]]; then
      mt_reason="$(memory_cgroup_throttle_describe "$mt_rate" "$max_cgroup_throttle_per_minute" "$mt_elapsed_min")"
    else
      mt_reason="$(memory_cgroup_headroom_describe "$mt_current_mem" "$mt_parent_high" "$min_cgroup_headroom_bytes")"
    fi
    log_event "stand-down" "$(jq -nc --arg r "$mt_reason" --arg cause "memory-throttled" \
      --arg rate "$mt_rate" --argjson consecutive "$mt_new_consecutive" \
      '{reason: $r, cause: $cause} + (if $rate == "" then {} else {rate_per_min: $rate} end) + {consecutive: $consecutive}')"
    set_node_state_terminal externally-blocked memory-throttled
    if (( memory_throttle_escalate_after > 0 )) && (( mt_new_consecutive >= memory_throttle_escalate_after )) \
       && ! (( DRY_RUN )) && [[ -n "$crash_loop_repo" && -n "$enabler_assignee" ]]; then
      _memory_throttle_escalate "$mt_new_consecutive" "$mt_reason"
    fi
    exit 0
  fi
}

# _memory_throttle_escalate CONSECUTIVE REASON
# Files (or finds the already-open) `memory-throttled:<node>` escalation
# issue once `memory_throttle_check` has stood this node down
# `memory_throttle_escalate_after` consecutive times — a sustained band that,
# unlike a transient resource dip, will not clear on its own: the remedy is
# an operator re-running `scripts/cgroup-parent-setup.sh` with a wider
# ceiling (agent-ops#1639), not waiting. `create_escalation_issue`'s own
# open-issue search is what makes this safe to call every cycle the
# threshold is still met — an open issue already naming this item ref is
# found, not re-filed.
_memory_throttle_escalate() {
  local consecutive="$1" reason="$2"
  local item_ref="memory-throttled:$node_name"
  local body="$cycle_dir/memory-throttle-issue.md"
  # shellcheck disable=SC2016  # the backticks are the issue body's Markdown, not expansions
  {
    printf '## Node %s'"'"'s parent cgroup has throttled it for %s consecutive cycles\n\n' \
      "$node_name" "$consecutive"
    printf -- '- node: `%s`\n- cycle: `%s`\n- reason: %s\n\n' "$node_name" "$cycle_id" "$reason"
    printf 'This will not clear on its own — re-run `scripts/cgroup-parent-setup.sh` on this node with a `--max`/`--limit` above the container'"'"'s own ceiling (agent-ops#1639), and the next cycle proceeds normally.\n\n'
    printf -- '---\nItem: `%s` · raised by the Script · cycle `%s` · node `%s`\n' \
      "$item_ref" "$cycle_id" "$node_name"
  } > "$body"
  local created
  if created="$(create_escalation_issue "$crash_loop_repo" "$item_ref" "$enabler_escalation_label" \
       "Parent-cgroup memory throttle on node $node_name" "$body")" && [[ -n "$created" ]]; then
    log_event "memory-throttle-escalated" "$(jq -nc \
      --argjson n "${created%%$'\t'*}" --arg u "${created#*$'\t'}" --argjson c "$consecutive" \
      '{issue_number: $n, issue_url: $u, consecutive: $c}')"
  else
    log_event "warning" "$(jq -nc \
      --arg d "node $node_name has throttled for $consecutive consecutive cycles but the escalation issue could not be filed — will retry next cycle" \
      '{detail: $d}')"
  fi
}

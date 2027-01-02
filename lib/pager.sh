#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2016
# SC2034: PAGER_EVAL_REPO/PAGER_EVAL_ESCALATION_LABEL/PAGER_REMEDY_REPO,
# agent-ops#1282's PAGER_EVAL_CYCLE_INTERVAL_MINUTES/PAGER_EVAL_NODE_STALE_
# AFTER_MINUTES/PAGER_EVAL_UPDATER_STUCK_AFTER_MINUTES/PAGER_EVAL_DASHBOARD_
# FETCH_SECONDS/PAGER_EVAL_REVIEW_UNION_LOG_FILE, and agent-ops#1281's
# PAGER_EVAL_IDLE_CYCLES/PAGER_EVAL_REPAIR_RATE_PERCENT/PAGER_EVAL_ESCALATION_
# BURST/PAGER_REMEDY_LOG_FILE/PAGER_REMEDY_UNION_LOG_FILE/PAGER_REMEDY_NODE/
# PAGER_REMEDY_CYCLE, and agent-ops#1280's PAGER_EVAL_REPOS_JSON/PAGER_EVAL_
# PR_LABEL/PAGER_EVAL_APPROVER_UNREVIEWED_ENGAGE_AFTER_HOURS/PAGER_EVAL_
# LANDING_ARMED_WITHIN_DAYS, and agent-ops#3047's PAGER_EVAL_VOID_RETIREMENT_
# STALL_HOURS, and agent-ops#3004's PAGER_REMEDY_REPO_SCOPE,
# are set here for a dynamically-invoked EVAL_FN/
# remedy function to read (see this file's own header) — real, load-bearing
# reads this tool cannot see across an indirect call by name.
# SC2016: every backtick inside a single-quoted printf format string below is
# literal — deliberate Markdown code-span syntax for the issue body it
# builds, never a shell expansion shellcheck's heuristic mistakes it for.
#
# lib/pager.sh — fleet-level invariant evaluation, filing and auto-close
# (issue #1278, D21 follow-on to #608's Phase 2 health item).
#
# A registry of named **invariants** — each a pure function over facts every
# node already holds fleet-wide (the union fleet log, every peer's heartbeat,
# this node's own doctor verdict) — evaluated where those facts already
# converge: scripts/publish-dashboard.sh's own WITH_GITHUB tick of the
# Publisher's `*/5` pass (requirement 51 in docs/IMPLEMENTATION-PIPELINE-
# SPEC.md, requirement 20 in docs/spec/dashboard/README.md's Publisher section).
# Exactly one node evaluates a given invariant in a given five-minute window
# — a claim on `<key>__<window>` through lib/claim.sh, the same pseudo-slug
# pattern the Enabler's own `claims/enabler/` uses (see lib/claim.sh's own
# header).
#
# Sourced, never executed: no shell options are set here, matching every
# other lib/*.sh (the caller — scripts/publish-dashboard.sh — owns those).
# Deliberately independent of lib/enabler.sh: the Enabler's own
# `create_escalation_issue`/`create_decision_log_issue` read cycle-scoped
# globals (`cycle_dir`, `enabler_assignee`, `escalation_webhook_url`,
# `node_name`, `cycle_id`) that only exist inside agent-cycle.sh's own
# per-item cycle. The Publisher has no cycle and no item — this file mirrors
# those two functions' behaviour (the same dedup search, the same
# retry-without-label, the same webhook fallback) rather than reaching into
# a stage it does not run as.
#
# `pager_file`/`pager_close` post to the installation's notify channel
# (lib/notify.sh, issue #1279) through `notify_post` — never called directly,
# always behind an `if declare -F notify_post`, so this file stays sourceable
# standalone (test/pager.test.sh does exactly that) whether or not
# lib/notify.sh is alongside it. scripts/publish-dashboard.sh sources both.
# An `if` and not a `&&` list, because the guard has to leave the calling
# function's own exit status alone: a `&&` whose left-hand side fails carries
# that 1 out as the function's result, and a caller running under `set -e`
# then dies on the one path this guard exists to make harmless.
#
# An invariant's lifecycle is event-sourced over the union log, exactly the
# transition-only convention lib/crash-loop.sh's `crash_loop_escalate`/
# `crash_loop_retire_resolved` and lib/decision-veto.sh already settled: a
# firing invariant re-evaluated every five minutes writes nothing new.
# Three transition events:
#
#   pager-candidate {key, first_seen}          firing seen for the first time
#   pager-candidate-cleared {key}               a candidate stopped firing
#                                                 before `pager_min_firing_
#                                                 minutes` elapsed — never
#                                                 announced, so nothing to
#                                                 retract, just a reset to
#                                                 "clear"
#   pager-fired {key, first_seen, evidence, …}  hysteresis elapsed; filed
#   pager-cleared {key, cleared_at, evidence}    the fact cleared; closed
#
# A fifth, non-transition event — `pager-evaluation-skipped {reason,
# last_ok_ts}` — marks a whole evaluation pass this node made no transition
# on at all, because its own view of the fleet was untrustworthy at the time
# (agent-ops#2266): see `pager_evaluate`'s own header. It carries no `key`
# and is never read by `pager_state_for`/`pager_last_event` — a skip is a
# fact about this node's evaluation, not about any invariant's own state.
#
# One key, `pager-eval-frozen` (owner-only), is the sole exception to "every
# registered key skips": `pager_evaluate`'s own peer-view-stale branch drives
# it directly through the ordinary four transition events above
# (`_pager_evaluate_frozen_guard`, agent-ops#2918), never through
# `pager_register`/`PAGER_KEYS` — a key reached only from inside the branch
# that skips the `PAGER_KEYS` loop entirely can never sit in that loop. It
# catches the peers marker's own `last_ok_ts` having gone frozen for 2×
# `node_stale_after_minutes`, the same doubling `node-stale` uses, directly —
# rather than leaving it to `node-stale` to notice, up to ~15h later, that
# the node behind the frozen marker has gone fully dark for publication too.
#
# `pager_state_for`/`pager_last_event` derive the current state from these
# four event names for a key — no state file, no cache: any node can
# evaluate any invariant in any window and agree with every other node about
# what has already happened, on the same terms `token_expiry_escalated_for`
# (lib/token-expiry.sh) already does for a single-shot escalation.
# `pager_state_for` is precedence-based, not purely newest-event
# (agent-ops#1864): once a key's newest `pager-fired` postdates its newest
# `pager-cleared` (or there is no `pager-cleared` at all), the state stays
# `fired` regardless of any `pager-candidate`/`pager-candidate-cleared` event
# with a later `ts` — a node evaluating from its own lagging union-log view
# can still write one of those after a peer's already-filed `pager-fired`,
# and such an event must not mask the fire and strand the page open forever.
# Those four are all a state read ever looks at, so
# `pager_evaluate` reads them off one extract of the union
# (`pager_events_extract`, made once before its loop) rather than parsing
# the whole union twice per key (agent-ops#2429). An invariant's own
# evaluation is bounded the same way: a registration declares the event
# types its EVAL_FN reads (`pager_declare_events`, `PAGER_EVAL_EVENTS`), and
# `_pager_evaluate_one` hands EVAL_FN the union reduced to those types
# (`union_prefilter`, lib/union-stream.sh) rather than the whole of it.
#
# Remedy classes (the issue's own "Remedy by class"): every firing invariant
# that reaches the hysteresis threshold gets ONE issue per key, in
# `pager_repo`, carrying the fixed `pw::pager` label (lib/labels.sh's
# `escalation` role catalogue) — deduped on the key exactly as
# `create_escalation_issue` dedupes on an item reference, so a second
# evaluation of an already-firing invariant files nothing. What differs by
# class:
#
#   pipeline-act   REMEDY_ARG names a shell function, `REMEDY_ARG KEY
#                  EVIDENCE`, called before filing. It performs the fix
#                  directly (never asks) and prints one line describing what
#                  it did, embedded in the issue body under "## Remedy
#                  taken". The issue itself is filed unassigned — a record,
#                  not a request.
#   config-lever   REMEDY_ARG is prose. The pw::pager issue is filed
#                  unassigned as the tracking record, and a second, separate
#                  `pw::decision` issue is filed via the same
#                  filed-closed-immediately convention
#                  `create_decision_log_issue` (lib/enabler.sh) uses — the
#                  decide-tactical seam's own durable record, complete with
#                  the veto window a human reopening it gives (#937).
#   owner-only     REMEDY_ARG is prose (what the owner must decide). The
#                  pw::pager issue is assigned to PAGER_ASSIGNEE — the load-
#                  bearing half, exactly as for an ordinary Enabler
#                  escalation: assignment is what excludes it from the
#                  `issues` work source (requirement 16.4).
#
# Configuration is read by the caller and handed in as explicit parameters —
# this file has no config_defaults call of its own, so it stays testable
# against a plain fixture with no config.json on disk at all.

# --- The registry ------------------------------------------------------------
declare -gA PAGER_EVAL_FN=()
declare -gA PAGER_EVAL_EVENTS=()
declare -gA PAGER_REMEDY_CLASS=()
declare -gA PAGER_REMEDY_ARG=()
declare -gA PAGER_MIN_FIRING_MINUTES_OVERRIDE=()
declare -ga PAGER_KEYS=()

# pager_register KEY EVAL_FN REMEDY_CLASS REMEDY_ARG [MIN_FIRING_MINUTES_OVERRIDE]
# KEY must match ^[A-Za-z0-9-]+$, enforced here rather than left to the
# reader on the other end: lib/pager-invariants.sh's `_pager_page_key`
# extracts a filed page's own key back out of its `ref: pager:<key>` footer
# with that exact character class, so a key outside it would register and
# file pages fine but extract truncated, never matching this registry again
# (agent-ops#2600).
# EVAL_FN is a shell function, `EVAL_FN FLEET_NODES_JSON UNION_LOG_FILE`,
# called with the union log as EVAL_FN's own stdin is *not* used — it takes
# the path so a pure jq reader can `-R -n` it directly without this framework
# forking a second copy of a potentially large stream through a pipe.
# UNION_LOG_FILE is the union reduced to the event types the key declares
# (`pager_declare_events` below), or the whole union for a key with no
# declaration (a key declared with no types gets an empty file). EVAL_FN
# must print exactly one line, `{"firing": bool,
# "evidence": "…"}` (evidence non-empty only when firing), plus an optional
# `"nodes": [...]` naming which fleet nodes the evidence is about — the
# dashboard's own node card badge (docs/spec/dashboard/README.md) reads it to
# know which card to mark, rather than parsing EVIDENCE's own prose. Nothing
# else, ever — a raising invariant must never abort the evaluation of every
# invariant registered after it. REMEDY_CLASS is one of pipeline-act,
# config-lever, owner-only; REMEDY_ARG's meaning depends on it (see this
# file's header). Re-registering an existing KEY replaces its entry — the
# last registration wins, which lets a caller (or a test) override a built-in
# invariant's eval function without needing a separate unregister. The
# replacement is the whole entry, the key's event declaration included: a
# declaration describes the EVAL_FN it was made with, and a new EVAL_FN
# reads whatever it reads, so it starts undeclared and sees the whole union
# until `pager_declare_events` says otherwise.
#
# MIN_FIRING_MINUTES_OVERRIDE, when non-empty, replaces `pager_evaluate`'s own
# MIN_FIRING_MINUTES for this key alone — agent-ops#1282's `node-stale`, whose
# fact (a publication age already past `2 × node_stale_after_minutes`) is
# itself slow-forming, needs a filing wait measured in hours
# (`pager_stale_file_after_minutes`) rather than the framework's own
# blip-sized default. Every other registered key is unaffected: an empty
# override (the default, and every call site before agent-ops#1282) falls
# through to `pager_evaluate`'s own parameter exactly as before.
pager_register() {
  local key="$1" eval_fn="$2" remedy_class="$3" remedy_arg="${4:-}" \
        min_firing_override="${5:-}"
  case "$remedy_class" in
    pipeline-act|config-lever|owner-only) ;;
    *) printf 'pager_register: unknown remedy class: %s\n' "$remedy_class" >&2; return 1 ;;
  esac
  [[ -n "$key" && -n "$eval_fn" ]] || { printf 'pager_register: key and eval_fn are required\n' >&2; return 1; }
  [[ "$key" =~ ^[A-Za-z0-9-]+$ ]] \
    || { printf 'pager_register: key %q must match ^[A-Za-z0-9-]+$ — lib/pager-invariants.sh'\''s _pager_page_key extracts a page'\''s own key from its "ref: pager:<key>" footer with that exact character class, and a key outside it would register but extract truncated, never matching this registry again (agent-ops#2600)\n' "$key" >&2
       return 1; }
  PAGER_MIN_FIRING_MINUTES_OVERRIDE["$key"]="$min_firing_override"
  local k seen=0
  for k in "${PAGER_KEYS[@]}"; do [[ "$k" == "$key" ]] && { seen=1; break; }; done
  (( seen )) || PAGER_KEYS+=("$key")
  PAGER_EVAL_FN["$key"]="$eval_fn"
  PAGER_REMEDY_CLASS["$key"]="$remedy_class"
  PAGER_REMEDY_ARG["$key"]="$remedy_arg"
  unset 'PAGER_EVAL_EVENTS[$key]'
}

# pager_declare_events KEY [EVENT...]
# Declare the event types KEY's EVAL_FN reads from UNION_LOG_FILE, so that
# `_pager_evaluate_one` hands it the union reduced to those types
# (`union_prefilter`) rather than the whole 124 MB of it (agent-ops#2429).
# A companion call rather than a sixth `pager_register` argument, because
# the one distinction the design turns on — a key declared with *no* types,
# whose EVAL_FN reads nothing from the union (`verdict-unanimous` reads the
# heartbeats, `page-outlived-item` reads GitHub, `review-pipeline-failing`
# reads the review union through PAGER_EVAL_REVIEW_UNION_LOG_FILE) and so
# gets an empty file, against a key with no declaration at all, which gets
# the whole union as before — is exactly the one a trailing positional
# argument cannot carry: an omitted sixth argument and an empty sixth
# argument both read as "", and telling them apart by `$#` would hide the
# load-bearing fact in an arity count. Here the call itself is the
# declaration, and its word list sits beside the key it describes, as every
# other reader's declaration sits beside its program (lib/union-stream.sh's
# own header). Called after `pager_register`, which clears any earlier
# declaration for the key (see its header); a key that is not registered is
# refused, since a declaration describes an EVAL_FN.
#
# A type missed here makes the invariant silently see none of that type,
# which is the quiet-zero failure `test/union-stream.test.sh` exists to
# catch: it checks every built-in EVAL_FN's program against this
# declaration — the function's own body, plus the bodies of the helpers it
# reads through, which the test's `pager_program_of` appends by hand because
# the checker cannot follow a call — and `test/pager-invariants.test.sh`
# checks that each built-in's verdict over the reduced union equals its
# verdict over the whole fixture, the second net for a type neither body
# shows.
pager_declare_events() {
  local key="$1"
  shift
  [[ -n "$key" && -n "${PAGER_EVAL_FN[$key]:-}" ]] \
    || { printf 'pager_declare_events: %s is not a registered key\n' "${key:-(empty)}" >&2; return 1; }
  PAGER_EVAL_EVENTS["$key"]="$*"
}

# pager_registered_keys — one registered key per line, in registration order.
pager_registered_keys() {
  local k
  for k in "${PAGER_KEYS[@]}"; do printf '%s\n' "$k"; done
}

# Keys driven directly from inside a branch of `pager_evaluate` itself
# (`_pager_evaluate_frozen_guard`'s own header) rather than through
# `pager_register`/`PAGER_KEYS` — a key reached only from a branch that
# skips the `PAGER_KEYS` loop entirely can never sit in that loop, so it can
# never appear in `pager_registered_keys` above either. Named here, once,
# so `lib/pager-invariants.sh`'s orphaned-key check
# (`pager_eval_page_outlived_item`/`pager_remedy_page_outlived_item`) can
# tell "never registered because it is driven directly" apart from "was
# registered once, then renamed or retired out from under an open page"
# (agent-ops#2575) — without this list, a directly-driven key's own page is
# indistinguishable from the latter and gets retired within one evaluation
# pass of ever being filed (agent-ops#2918, caught in review on PR #2924).
declare -ga PAGER_DIRECT_KEYS=("pager-eval-frozen")

# pager_direct_keys — one directly-driven key per line (see PAGER_DIRECT_KEYS
# above).
pager_direct_keys() {
  local k
  for k in "${PAGER_DIRECT_KEYS[@]}"; do printf '%s\n' "$k"; done
}

# --- Event log helpers ---------------------------------------------------------
# pager_log_event LOG_FILE NODE CYCLE EVENT FIELDS_JSON
# The same envelope agent-cycle.sh's own log_event writes — {ts, cycle, node,
# event} + FIELDS_JSON — appended to LOG_FILE. `|| true`: recording a pager
# transition is never worth failing a publish tick over.
pager_log_event() {
  local log_file="$1" node="$2" cycle="$3" event="$4" fields="${5:-{\}}"
  local ts
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  jq -nc --arg ts "$ts" --arg cycle "$cycle" --arg node "$node" --arg event "$event" \
    --argjson fields "$fields" '{ts: $ts, cycle: $cycle, node: $node, event: $event} + $fields' \
    >> "$log_file" 2>/dev/null || true
}

# pager_events_extract < union.jsonl > pager-events.jsonl
# The pager's own four transition events, as compact JSON lines, out of a raw
# fleet union: everything `pager_last_event` and `pager_state_for` can ever
# read, and nothing else. A byte-level `grep -F` prefilter keeps the lines
# that carry `"event":"pager-` and one `jq` parses only those — on the 124 MB
# union of 2026-10-16 that is 2,480 lines of 422,628, and the whole extract
# costs well under a second where one `jq` pass over the union costs five to
# thirteen (agent-ops#2429). The prefilter is exact, not a heuristic: every
# pager record is written by `pager_log_event`'s `jq -nc`, compact, so each
# carries that substring verbatim; a record of another type that merely
# carries it in a nested object passes the prefilter and is dropped by the
# `select` (a string field cannot carry it, since JSON escapes the quotes
# inside a string); a spliced or damaged line fails `fromjson?` and is dropped, the
# same tolerance every union reader has. `grep` exits 1 on a union with no
# pager event at all, which is an empty extract and not a failure (the
# `|| [[ $? -eq 1 ]]`); `-a` keeps a stray NUL from turning the whole stream
# into one "binary file matches" line; `LC_ALL=C`, as `fleet_logs` itself
# reads.
pager_events_extract() {
  { LC_ALL=C grep -a -F '"event":"pager-' || [[ $? -eq 1 ]]; } \
    | jq -c -R 'fromjson? // empty | objects
                | select(.event == "pager-candidate" or .event == "pager-candidate-cleared"
                         or .event == "pager-fired" or .event == "pager-cleared")' 2>/dev/null
}

# pager_last_event KEY < union.jsonl
# The most recent (by ts) pager-candidate/pager-candidate-cleared/pager-fired/
# pager-cleared event for KEY, or nothing.
pager_last_event() {
  local key="$1"
  jq -c -R -n --arg k "$key" '
    [ inputs | select(length > 0) | (fromjson? // empty)
      | select(.event == "pager-candidate" or .event == "pager-candidate-cleared"
               or .event == "pager-fired" or .event == "pager-cleared")
      | select((.key // "") == $k) ]
    | sort_by(.ts) | last // empty
  ' 2>/dev/null || true
}

# pager_last_fired_event KEY < union.jsonl
# The most recent (by ts) pager-fired event for KEY alone — the same fired
# lookup `pager_state_for` already does internally to decide precedence,
# exposed so a caller that needs to know which node produced a `fired`
# state can read it directly rather than falling back to `pager_last_event`,
# whose newest event can be a later, inert pager-candidate/pager-candidate-
# cleared from a different, lagging node once the key is already fired
# (agent-ops#3216 review) — the same gate/payload divergence agent-ops#3217
# tracks for the dashboard's own, read-only sibling of this lookup.
pager_last_fired_event() {
  local key="$1"
  jq -c -R -n --arg k "$key" '
    [ inputs | select(length > 0) | (fromjson? // empty)
      | select(.event == "pager-fired")
      | select((.key // "") == $k) ]
    | sort_by(.ts) | last // empty
  ' 2>/dev/null || true
}

# pager_state_for KEY < union.jsonl -> clear|candidate|fired
# Precedence-based, not purely newest-event (agent-ops#1864): once a key's
# newest pager-fired postdates its newest pager-cleared (or there is no
# pager-cleared at all), the state is fired regardless of any pager-
# candidate/pager-candidate-cleared event with a later ts — a node
# evaluating from its own lagging union view can still write one of those
# after a peer's already-filed pager-fired, and it must stay inert rather
# than mask the fire and strand the page open. Reads stdin in one jq pass,
# the same single-read contract pager_last_event's own callers rely on.
pager_state_for() {
  local key="$1" result
  result="$(jq -r -R -n --arg k "$key" '
    [ inputs | select(length > 0) | (fromjson? // empty)
      | select(.event == "pager-candidate" or .event == "pager-candidate-cleared"
               or .event == "pager-fired" or .event == "pager-cleared")
      | select((.key // "") == $k) ] as $evs
    | ($evs | map(select(.event == "pager-fired")) | sort_by(.ts) | last) as $fired
    | ($evs | map(select(.event == "pager-cleared")) | sort_by(.ts) | last) as $cleared
    | if ($fired != null) and ($cleared == null or $fired.ts > $cleared.ts) then
        "fired"
      else
        ($evs | sort_by(.ts) | last) as $last
        | if $last == null then "clear"
          elif $last.event == "pager-candidate" then "candidate"
          else "clear"
          end
      end
  ' 2>/dev/null)"
  printf '%s' "${result:-clear}"
}

# --- Issue primitives (mirror lib/enabler.sh's create_escalation_issue /
# create_decision_log_issue; see this file's header for why they are not
# reused directly) --------------------------------------------------------------

# _pager_gh -> which `gh` to call. PAGER_GH is the test seam, matching
# lib/claim.sh's CLAIM_GH and lib/labels.sh's LABELS_GH.
_pager_gh() { printf '%s' "${PAGER_GH:-gh}"; }

# The dedup search and the create-with-retry `_pager_create_issue` makes are
# lib/issue-file.sh's, shared with every other filer; sourced relative to
# this file, so this file stays sourceable alone (its own header), and
# guarded, so a caller that sourced lib/issue-file.sh first is left alone.
if ! declare -F issue_create_with_retry >/dev/null 2>&1; then
  # shellcheck source=lib/issue-file.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/issue-file.sh"
fi
# `union_prefilter`, which `_pager_evaluate_one` reduces each key's input
# with, is lib/union-stream.sh's; sourced and guarded on the same terms as
# lib/issue-file.sh above, so this file stays sourceable alone and a caller
# that sourced lib/union-stream.sh first (scripts/publish-dashboard.sh) is
# left alone.
if ! declare -F union_prefilter >/dev/null 2>&1; then
  # shellcheck source=lib/union-stream.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/union-stream.sh"
fi
# `pager_file` links a fired page's own kind to its catalogue entry (issue
# #2098) through `reason_code_url`; guarded and sourced on the same terms as
# the two libraries above, so this file stays sourceable alone.
if ! declare -F reason_code_url >/dev/null 2>&1; then
  # shellcheck source=lib/reason-url.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/reason-url.sh"
fi

# _pager_webhook_notify URL REPO ITEM TITLE BODY_FILE NODE CYCLE
# Best-effort fallback, parameterised twin of lib/enabler.sh's
# escalation_webhook_notify. A no-op when URL is empty.
_pager_webhook_notify() {
  local url="$1" repo="$2" item="$3" title="$4" body_file="$5" node="$6" cycle="$7"
  [[ -n "$url" ]] || return 0
  local detail payload
  detail="$(cat "$body_file" 2>/dev/null || true)"
  payload="$(jq -nc --arg reason "$title" --arg detail "$detail" --arg repo "$repo" \
    --arg item "$item" --arg node "$node" --arg cycle "$cycle" \
    '{reason: $reason, detail: $detail, repo: $repo, item: $item, node: $node, cycle: $cycle}' 2>/dev/null)" \
    || return 0
  curl -fsS --max-time 10 -X POST -H 'Content-Type: application/json' \
    --data-binary "$payload" "$url" >/dev/null 2>&1 || true
  return 0
}

# _pager_ensure_label_role REPO ROLE
# Ensure ROLE's label catalogue exists in REPO — lib/enabler.sh's
# create_escalation_issue does exactly this, through the same
# labels_reconcile_role, for exactly the reason it states: an escalation
# repository "is often not one the cycle otherwise touches (`crash_loop_repo`
# by construction is not), so its label has nowhere else to be ensured".
# `pager_repo` falls back to `crash_loop_repo`, so by that same construction
# nothing else would ever create `pw::pager`.
#
# Here the label is load-bearing rather than cosmetic, which is why this is
# not merely a nicety: both _pager_create_issue's own dedup and
# _pager_close_issue find a page by its label, so an issue filed by the
# retry-without-label path below would be re-filed on every later fire and
# never auto-closed when the fact clears — the page would outlive its own
# invariant on the owner's open list, the one outcome requirement 51 exists
# to prevent.
#
# Guarded by `declare -F` and a ROLE that may be empty, so this file stays
# sourceable on its own against a plain fixture with no lib/labels.sh and no
# config.json (see this file's header). A caller that has not sourced
# lib/labels.sh gets the previous behaviour exactly.
_pager_ensure_label_role() {
  local repo="$1" role="${2:-}"
  [[ -n "$repo" && -n "$role" ]] || return 0
  declare -F labels_reconcile_role >/dev/null 2>&1 || return 0
  labels_reconcile_role "${CONFIG_FILE:-}" "${SCHEMA_FILE:-}" "$repo" "$role" >/dev/null 2>&1 || true
  return 0
}

# _pager_refresh_issue_evidence REPO NUMBER NEW_TITLE
# A dedup hit in `_pager_create_issue` reuses an existing open issue without
# revisiting anything about it — the header above already says so for its
# PRIORITY band, and until this function existed the same was true of the
# issue's own title/body: a fire whose evidence has materially changed (a
# bigger repo set, a different refusal-class histogram) left the issue
# showing whatever evidence first created it (agent-ops#3004). Best-effort,
# like every other `gh` call in this file: a fetch or write that fails here
# must not fail the fire it is only annotating.
_pager_refresh_issue_evidence() {
  local repo="$1" number="$2" new_title="$3" gh cur_title
  gh="$(_pager_gh)"
  cur_title="$("$gh" issue view "$number" -R "$repo" --json title --jq '.title' 2>/dev/null || true)"
  [[ -n "$cur_title" && "$cur_title" != "$new_title" ]] || return 0
  "$gh" issue edit "$number" -R "$repo" --title "$new_title" >/dev/null 2>&1 || true
  "$gh" issue comment "$number" -R "$repo" --body "$(printf \
    'Updated evidence as of %s:\n\n%s' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$new_title")" \
    >/dev/null 2>&1 || true
  return 0
}

# _pager_search_term ITEM -> the `--search` query to find a page carrying
# ITEM's own `ref:` footer. GitHub's issue search parses `<word>:<word>` as a
# qualifier and, for an unrecognised one, simply drops it — which is why
# `pager:<key>` has always behaved as a plain search for `<key>` — but a query
# carrying a *second* colon (`pager:<key>:<repo-scope>`, agent-ops#3004's
# repo-scoped reference) matches nothing at all, however many of its own
# tokens a body in fact contains. Searched whole, a repo-scoped reference
# therefore finds no page ever, and every re-fire files a duplicate. So the
# search is narrowed only to the bare `<prefix>:<key>` the colon grammar
# tolerates, and the full reference stays the *verify* needle —
# `issue_find_by_body`'s own SEARCH/NEEDLE split (lib/issue-file.sh), which
# exists for exactly this: the search is an index hint, the needle is the
# answer.
_pager_search_term() {
  local item="$1" rest
  [[ "$item" == *:*:* ]] || { printf '%s' "$item"; return 0; }
  rest="${item#*:}"
  printf '%s:%s' "${item%%:*}" "${rest%%:*}"
}

# _pager_create_issue REPO ITEM LABEL TITLE BODY_FILE ASSIGNEE [ENSURE_ROLE] \
#                      [PRIORITY]
# Prints "<number>\t<url>"; prints nothing and returns 1 on failure. ASSIGNEE
# empty files unassigned (config-lever's tracking issue and pipeline-act's
# both do). Dedup: an open issue carrying LABEL whose body already contains
# ITEM is reused (`issue_find_by_body`, lib/issue-file.sh), on the same
# body-contains-item-ref convention every other escalation dedup in this
# codebase already uses. A search that fails is not "none": the page may
# already be open, and filing on it would file it twice, so this window
# files nothing and returns 1 — the caller falls to its webhook and logs no
# `pager-fired`, and the candidate is evaluated again at the next window. A
# dedup hit still refreshes the existing issue's evidence via
# `_pager_refresh_issue_evidence` above, so TITLE's own freshness is never
# silently lost to the reuse.
# ENSURE_ROLE, when given, is the lib/labels.sh catalogue role that owns
# LABEL, ensured in REPO on the create path only (see
# _pager_ensure_label_role); omitted, nothing is ensured and
# `issue_create_with_retry`'s retry without the label is the only safety net.
# PRIORITY (agent-ops#2422, requirement 1), one of Urgent/High/Medium/Low,
# applies through `issue_priority_apply`'s own ratchet on the create path
# only — a page firing for a dedup hit does not revisit the existing issue's
# own band, on the same terms lib/tech-debt-file.sh's own filers already
# follow. `issue_priority_apply` (lib/issue-priority.sh) is sourced lazily,
# right before this uses it, rather than at this file's own top level: that
# file's source-time `mktemp -d` has nowhere of its own to land before
# scripts/publish-dashboard.sh's `scratch_enter` repoints $TMPDIR into its
# scoped working set, so sourcing it merely by loading this file — never
# actually filing anything, the common case for a caller that only reads
# pager state — left a stray directory outside that working set for the
# whole of a publish (agent-ops#2422 fallout, caught by this repository's own
# TMPDIR census in test/publish-dashboard.test.sh). Deferred to exactly the
# branch that calls it, the one path where a cache directory is unavoidable.
_pager_create_issue() {
  local repo="$1" item="$2" label="$3" title="$4" body_file="$5" assignee="${6:-}" \
        ensure_role="${7:-}" priority="${8:-}"
  local ISSUE_FILE_GH=("$(_pager_gh)") existing rc=0 result number
  existing="$(issue_find_by_body "$repo" "$(_pager_search_term "$item")" "$item" open "$label" 200)" || rc=$?
  if (( rc == 0 )); then
    number="${existing%%$'\t'*}"
    _pager_refresh_issue_evidence "$repo" "$number" "$title"
    printf '%s' "$existing"
    return 0
  fi
  (( rc == 1 )) || return 1
  # Only on the path that actually creates — costs nothing on the dedup path
  # above, which is the common one.
  _pager_ensure_label_role "$repo" "$ensure_role"
  result="$(issue_create_with_retry "$repo" "$title" "$body_file" "$label" "$assignee")" || return 1
  [[ -n "$result" ]] || return 1
  number="${result%%$'\t'*}"
  case "$priority" in
    Urgent | High | Medium | Low)
      if ! declare -F issue_priority_apply >/dev/null 2>&1; then
        # shellcheck source=lib/issue-priority.sh
        . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/issue-priority.sh"
      fi
      issue_priority_apply "$repo" "$number" "$priority" >/dev/null 2>&1 || true
      ;;
  esac
  printf '%s' "$result"
}

# _pager_create_decision_log_issue REPO ITEM LABEL TITLE BODY_FILE REASON_KEY
# Parameterised twin of lib/enabler.sh's create_decision_log_issue: dedup
# across all states (a decision log is filed closed and stays closed until a
# human vetoes it by reopening), narrowed by REASON_KEY exactly as that
# function's own header explains (a fresh reason_key needs a fresh issue,
# never the previous decision's own closed record).
_pager_create_decision_log_issue() {
  local repo="$1" item="$2" label="$3" title="$4" body_file="$5" reason_key="${6:-}"
  local gh existing raw url number
  gh="$(_pager_gh)"
  existing="$("$gh" issue list -R "$repo" --label "$label" --state all \
                --search "$(_pager_search_term "$item")" --limit 200 \
                --json number,url,body 2>/dev/null \
              | jq -r --arg it "$item" --arg rk "$reason_key" \
                  'map(select(((.body // "") | contains($it))
                             and (($rk == "") or ((.body // "") | contains("reason_key=" + $rk)))))
                   | first
                   | if . == null then empty else "\(.number)\t\(.url)" end' 2>/dev/null || true)"
  if [[ -n "$existing" ]]; then
    printf '%s' "$existing"
    return 0
  fi
  # `pw::decision` is load-bearing twice over: this function's own dedup finds
  # a prior decision by it, and scripts/sweep-decision-vetoes.sh is what reads
  # it across every configured repository to notice a human's reopen-as-veto
  # (#937). Unlike _pager_create_issue there is no retry-without-label here —
  # a decision record nobody can sweep for a veto is worse than none — so the
  # ensure is what makes the create succeed at all in a repository that has
  # never carried the label.
  _pager_ensure_label_role "$repo" escalation
  raw="$("$gh" issue create -R "$repo" --title "$title" --body-file "$body_file" \
           --label "$label" 2>/dev/null || true)"
  url="$(grep -oE 'https://github\.com/[A-Za-z0-9_./-]+/issues/[0-9]+' <<<"$raw" | tail -n1 || true)"
  [[ -n "$url" ]] || return 1
  number="${url##*/}"
  [[ "$number" =~ ^[0-9]+$ ]] || return 1
  "$gh" issue close "$number" -R "$repo" >/dev/null 2>&1 || true
  printf '%s\t%s' "$number" "$url"
}

# _pager_close_issue REPO LABEL ITEM COMMENT
# The auto-close-on-clear primitive, the pattern lib/approver.sh's
# `approver_escalation_retire` established (#1215): find the open issue
# carrying LABEL whose body names ITEM — never one a human has reopened
# (`stateReason == "reopened"` wins, always) — and close it with a one-line
# comment naming what cleared it. Prints "<number>\t<url>" on an actual
# close; nothing (not an error) when there is no open issue to close, since
# "already closed, nothing to do" is not a failure.
_pager_close_issue() {
  local repo="$1" label="$2" item="$3" comment="$4"
  local gh found number url
  gh="$(_pager_gh)"
  found="$("$gh" issue list -R "$repo" --label "$label" --state open --search "$item" --limit 200 \
             --json number,url,body,stateReason 2>/dev/null \
           | jq -r --arg it "$item" \
               'map(select(((.body // "") | contains($it)) and (.stateReason != "reopened"))) | first
                | if . == null then empty else "\(.number)\t\(.url)" end' 2>/dev/null || true)"
  [[ -n "$found" ]] || return 0
  number="${found%%$'\t'*}"; url="${found#*$'\t'}"
  "$gh" issue close "$number" -R "$repo" --comment "$comment" >/dev/null 2>&1 \
    && printf '%s\t%s' "$number" "$url"
  return 0
}

# --- Fire / close ----------------------------------------------------------------

# pager_file KEY REMEDY_CLASS REMEDY_ARG EVIDENCE FIRST_SEEN PAGER_REPO \
#            LABEL ASSIGNEE WEBHOOK_URL LOG_FILE NODE CYCLE [NODES_JSON] \
#            [NOTIFY_EVENTS_JSON] [NOTIFY_MIN_INTERVAL] [UNION_LOG_FILE] \
#            [REPO_SCOPE]
# Performs the remedy (pipeline-act) and/or files the pw::pager tracking
# issue (config-lever, owner-only; pipeline-act files one too, unassigned,
# recording what it did), then logs pager-fired — and, on the installation's
# notify channel (lib/notify.sh, issue #1279), posts `pager-fired`. A failed
# filing logs nothing — the invariant stays "candidate" and the next window's
# evaluation tries again, exactly as crash_loop_escalate's own
# dedup-then-retry does.
#
# REPO_SCOPE, appended last (agent-ops#3004, the same append-only convention
# VOID_RETIREMENT_STALL_HOURS already follows in _pager_evaluate_one's own
# header), is a `+`-joined sorted list of the repo(s) this particular fire's
# EVIDENCE names — EVAL_FN's own verdict `repos` field, threaded through by
# `_pager_evaluate_one` below. Folded into the dedup item reference
# (`pager:$key:$repo_scope` rather than the bare `pager:$key`) so a fire
# naming a disjoint repo set opens its own tracking issue instead of reusing
# whichever one the bare key already has open for an unrelated repo — the
# cross-repo reuse agent-ops#3004 reported against `landing-never-armed`.
# Empty (the default: an EVAL_FN that names no `repos`) leaves the item
# exactly as before. Also exported to the remedy as PAGER_REMEDY_REPO_SCOPE,
# the same documented-exception convention PAGER_REMEDY_REPO already uses, so
# a repo-scoped pipeline-act remedy (`pager_remedy_landing_never_armed`) can
# fold it into its own dedup item the same way.
#
# PAGER_REPO empty is not a failure and must not be treated as one: it is an
# installation that has configured no repository to file into, which
# requirement 51 states still gets the transition on its dashboard ("nothing
# is filed or assigned" — not "nothing happens"). This is the whole reason
# `pager_enabled` exists as a boolean rather than reusing `pager_repo` empty
# as the off switch the way `crash_loop_repo` does, so the transition has to
# actually be logged: an early return here would leave the key `candidate`
# for ever, never firing on the dashboard and never able to clear, and would
# make that documented distinction between the two keys purely notional.
pager_file() {
  local key="$1" remedy_class="$2" remedy_arg="$3" evidence="$4" first_seen="$5" \
        pager_repo="$6" label="$7" assignee="$8" webhook_url="$9" log_file="${10}" \
        node="${11}" cycle="${12}" nodes_json="${13:-[]}" \
        notify_events_json="${14:-null}" notify_min_interval="${15:-600}" \
        union_log_file="${16:-}" repo_scope="${17:-}"
  local item="pager:$key" body_file remedy_note="" created number="" url="" fields logged=0
  [[ -n "$repo_scope" ]] && item="pager:$key:$repo_scope"
  body_file="$(mktemp)"
  if [[ "$remedy_class" == "pipeline-act" && -n "$remedy_arg" ]]; then
    # Same unexported-variable handoff _pager_evaluate_one uses for EVAL_FN:
    # a remedy function is a plain bash function, called via command
    # substitution, so it sees these without needing `export`.
    PAGER_REMEDY_REPO="$pager_repo"
    PAGER_REMEDY_REPO_SCOPE="$repo_scope"
    remedy_note="$("$remedy_arg" "$key" "$evidence" 2>/dev/null || true)"
  fi
  {
    printf '## What fired\n\n%s\n\n' "$evidence"
    printf -- '- first seen: `%s`\n\n' "$first_seen"
    case "$remedy_class" in
      pipeline-act)
        printf '## Remedy taken\n\n%s\n\n' "${remedy_note:-(the automatic remedy could not run — see cron.log)}"
        ;;
      config-lever)
        printf '## Remedy\n\n%s\n\nA `pw::decision` record is filed separately under `escalation_autonomy: decide-tactical`.\n\n' "$remedy_arg"
        ;;
      owner-only)
        printf '## What the owner needs to decide\n\n%s\n\n' "$remedy_arg"
        ;;
    esac
    printf -- '---\nFiled automatically by lib/pager.sh (issue #1278).\nref: %s\nSee %s for what this kind of page means and what to do about it.\n' \
      "$item" "$(reason_code_url "$key")"
  } > "$body_file"
  local file_assignee=""
  [[ "$remedy_class" == "owner-only" ]] && file_assignee="$assignee"
  if [[ -z "$pager_repo" ]]; then
    logged=1  # nothing to file into; the transition is still the fact
  # `High` (agent-ops#2422, requirement 1's shared guide: "a defect that
  # pages... ranks above wording, comment drift or tidying"): every page here
  # is a fired monitoring invariant, never routine, whatever its remedy class.
  elif created="$(_pager_create_issue "$pager_repo" "$item" "$label" "Pager: $key ($evidence)" \
        "$body_file" "$file_assignee" escalation High)" && [[ -n "$created" ]]; then
    number="${created%%$'\t'*}"; url="${created#*$'\t'}"
    logged=1
  else
    _pager_webhook_notify "$webhook_url" "$pager_repo" "$item" "Pager: $key" "$body_file" "$node" "$cycle"
  fi
  if (( logged )); then
    # `issue_number`/`issue_url` are null rather than absent on the no-repo
    # path, so the dashboard's own reader (which already defaults both) and a
    # human reading the union log see "fired, nothing filed" rather than a
    # record that looks truncated.
    fields="$(jq -nc --arg k "$key" --arg fs "$first_seen" --arg e "$evidence" \
      --arg n "$number" --arg u "$url" --arg rc "$remedy_class" --argjson nodes "$nodes_json" \
      '{key: $k, first_seen: $fs, evidence: $e,
        issue_number: (if $n == "" then null else ($n | tonumber) end),
        issue_url: (if $u == "" then null else $u end),
        remedy_class: $rc, nodes: $nodes}')"
    pager_log_event "$log_file" "$node" "$cycle" "pager-fired" "$fields"
    # Guarded by `declare -F`, the same seam `_pager_ensure_label_role` uses
    # for lib/labels.sh: this file must stay sourceable standalone (test/
    # pager.test.sh does exactly that), without lib/notify.sh alongside it.
    # An `if`, not a `&&` list: a failed `declare -F` is the ordinary
    # standalone case, and as the left-hand side of a `&&` it would make this
    # function's own exit status 1 — which `set -e` at a caller reads as a
    # failure, killing the very process the guard exists to keep working.
    if declare -F notify_post >/dev/null 2>&1; then
      notify_post "pager-fired" "$key" \
        "Pager: $key" "$url" "$pager_repo" "$evidence" "$webhook_url" \
        "$notify_events_json" "$notify_min_interval" "${union_log_file:-$log_file}" \
        "$log_file" "$node" "$cycle"
    fi
  fi
  if [[ "$remedy_class" == "config-lever" && -n "$pager_repo" ]]; then
    local dec_body dec_created
    dec_body="$(mktemp)"
    {
      printf '## Tactical decision: %s\n\n%s\n\n%s\n\n' "$key" "$evidence" "$remedy_arg"
      printf 'Reopening this issue vetoes the decision (#937).\n\n'
      printf -- '---\nref: %s\nreason_key=pager-%s\n' "$item" "$key"
    } > "$dec_body"
    dec_created="$(_pager_create_decision_log_issue "$pager_repo" "$item" "pw::decision" \
      "Pager decision: $key" "$dec_body" "pager-$key" 2>/dev/null || true)"
    rm -f "$dec_body"
    [[ -n "$dec_created" ]] || _pager_webhook_notify "$webhook_url" "$pager_repo" "$item" \
      "Pager decision: $key" "$body_file" "$node" "$cycle"
  fi
  rm -f "$body_file"
}

# pager_close KEY EVIDENCE PAGER_REPO LABEL LOG_FILE NODE CYCLE [WEBHOOK_URL] \
#             [NOTIFY_EVENTS_JSON] [NOTIFY_MIN_INTERVAL] [UNION_LOG_FILE]
# The fact behind KEY has cleared: close its pw::pager tracking issue with a
# one-line comment, log pager-cleared regardless of whether an issue was
# actually found to close (a webhook-only filing, or one a human already
# closed by hand, must still let the key return to "clear" — the log is the
# durable half of this framework's own state machine; the issue is a mirror
# of it, not the other way round), and post `pager-cleared` on the
# installation's notify channel (lib/notify.sh, issue #1279).
pager_close() {
  local key="$1" evidence="$2" pager_repo="$3" label="$4" log_file="$5" node="$6" cycle="$7" \
        webhook_url="${8:-}" notify_events_json="${9:-null}" notify_min_interval="${10:-600}" \
        union_log_file="${11:-}"
  local item="pager:$key" comment fields cleared_at
  cleared_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  comment="This invariant's fact has cleared. Retiring this page.

---
Retired automatically by lib/pager.sh (issue #1278)."
  if [[ -n "$pager_repo" ]]; then
    _pager_close_issue "$pager_repo" "$label" "$item" "$comment" >/dev/null 2>&1 || true
  fi
  fields="$(jq -nc --arg k "$key" --arg ca "$cleared_at" --arg e "$evidence" \
    '{key: $k, cleared_at: $ca, evidence: $e}')"
  pager_log_event "$log_file" "$node" "$cycle" "pager-cleared" "$fields"
  # An `if`, not a `&&` list — see `pager_file`'s own guard above. This one
  # is the function's last command, so a `&&` whose left-hand side failed
  # would make `pager_close` itself return 1 on every standalone source.
  if declare -F notify_post >/dev/null 2>&1; then
    notify_post "pager-cleared" "$key" \
      "Pager: $key" "" "$pager_repo" "$evidence" "$webhook_url" \
      "$notify_events_json" "$notify_min_interval" "${union_log_file:-$log_file}" \
      "$log_file" "$node" "$cycle"
  fi
}

# --- Evaluation --------------------------------------------------------------

# _pager_evaluate_one KEY CLAIM_SCRIPT PAGER_REPO LABEL ESCALATION_LABEL \
#                     ASSIGNEE WEBHOOK_URL MIN_FIRING_MINUTES LOG_FILE \
#                     UNION_LOG_FILE FLEET_NODES_JSON NODE CYCLE \
#                     [CYCLE_INTERVAL_MINUTES] [NODE_STALE_AFTER_MINUTES] \
#                     [UPDATER_STUCK_AFTER_MINUTES] [DASHBOARD_FETCH_SECONDS] \
#                     [REVIEW_UNION_LOG_FILE] [IDLE_CYCLES] \
#                     [REPAIR_RATE_PERCENT] [ESCALATION_BURST] [REPOS_JSON] \
#                     [PR_LABEL] [APPROVER_UNREVIEWED_ENGAGE_AFTER_HOURS] \
#                     [LANDING_ARMED_WITHIN_DAYS] [NOTIFY_EVENTS_JSON] \
#                     [NOTIFY_MIN_INTERVAL] [[PEERS_STALE/PEERS_LAST_OK_TS,
#                     consumed by pager_evaluate itself before this call]] \
#                     [VOID_RETIREMENT_STALL_HOURS] [APPROVER_LIVENESS_STALE_DAYS]
# The five trailing parameters through REVIEW_UNION_LOG_FILE exist for
# agent-ops#1282's peer-vantage invariants; the three after them
# (IDLE_CYCLES/REPAIR_RATE_PERCENT/ESCALATION_BURST) are agent-ops#1281's own
# selection/ledger thresholds; the four after those
# (REPOS_JSON/PR_LABEL/APPROVER_UNREVIEWED_ENGAGE_AFTER_HOURS/LANDING_ARMED_
# WITHIN_DAYS) are agent-ops#1280's own landing/approval class; the two after
# those are agent-ops#1279's notify channel (lib/notify.sh), threaded through
# to `pager_file`/`pager_close` below — see PAGER_EVAL_CYCLE_INTERVAL_MINUTES
# and its siblings, set just below, and this file's own header for why they
# travel as plain variables rather than through EVAL_FN's two-argument
# contract. VOID_RETIREMENT_STALL_HOURS, appended after those (agent-ops#3047,
# following the same append-only convention every cohort since #1282 has
# used rather than inserting in the middle, which would shift every
# positional argument after it at every call site), is void-retirement-
# stalled's own threshold. APPROVER_LIVENESS_STALE_DAYS, appended last on the
# identical convention (issue #3138 rule 5), is approver-liveness-stale's own
# staleness window. Every call site before #1282, and every existing
# test, omits these trailing parameters; an omitted trailing bash positional
# parameter reads as empty, which every EVAL_FN that reads one treats as
# "nothing configured — never fire", and which `notify_post` treats as "no
# notify channel configured" the same way.
_pager_evaluate_one() {
  local key="$1" claim_script="$2" pager_repo="$3" label="$4" \
        escalation_label="$5" assignee="$6" webhook_url="$7" min_firing_minutes="$8" \
        log_file="$9" union_log_file="${10}" fleet_nodes_json="${11}" node="${12}" cycle="${13}" \
        cycle_interval_minutes="${14:-}" node_stale_after_minutes="${15:-}" \
        updater_stuck_after_minutes="${16:-}" dashboard_fetch_seconds="${17:-}" \
        review_union_log_file="${18:-}" idle_cycles="${19:-}" \
        repair_rate_percent="${20:-}" escalation_burst="${21:-}" \
        repos_json="${22:-}" pr_label="${23:-}" \
        approver_unreviewed_engage_after_hours="${24:-}" landing_armed_within_days="${25:-}" \
        notify_events_json="${26:-null}" notify_min_interval="${27:-600}" \
        void_retirement_stall_hours="${30:-}" approver_liveness_stale_days="${31:-}"
  local eval_fn remedy_class remedy_arg window claim_key claim_rc
  eval_fn="${PAGER_EVAL_FN[$key]}"
  remedy_class="${PAGER_REMEDY_CLASS[$key]}"
  remedy_arg="${PAGER_REMEDY_ARG[$key]}"
  [[ -n "$eval_fn" ]] || return 0

  window="$(( $(date -u +%s) / 300 ))"
  claim_key="${key}__${window}"
  CLAIM_GH="$(_pager_gh)" CLAIM_NODE="$node" CLAIM_CYCLE="$cycle" \
    CLAIM_ITEM="$key" CLAIM_SOURCE="pager" \
    "$claim_script" claim file pager "$claim_key" >/dev/null 2>&1
  claim_rc=$?
  # 0 won, 3 lost (a peer already has this window), 1 error (fail closed —
  # never evaluate on the strength of an unreachable claim, the same rule
  # lib/claim.sh's own header states for every caller).
  (( claim_rc == 0 )) || return 0

  local verdict firing evidence state
  # A handful of built-in invariants (page-outlived-item) need to read
  # GitHub directly — the fact they evaluate (an issue's own item having
  # gone terminal) is not anything any node's heartbeat or union log
  # replicates. Set as plain (unexported) shell variables rather than
  # threaded through EVAL_FN's own two-arg contract, so an ordinary pure
  # invariant's signature stays exactly `EVAL_FN FLEET_NODES_JSON
  # UNION_LOG_FILE` and only the exceptions need to know these exist — a
  # bash function called via command substitution inherits its caller's
  # whole variable set regardless of export, the same reason CLAIM_*
  # elsewhere in this codebase needs no `export` either.
  PAGER_EVAL_REPO="$pager_repo"
  PAGER_EVAL_ESCALATION_LABEL="$escalation_label"
  # agent-ops#1282's five peer-vantage invariants: none of these thresholds
  # (or, for review-pipeline-failing, the review-log union path) is a fact
  # any heartbeat or the implementation union log carries, so — the same
  # documented exception as PAGER_EVAL_REPO above — each travels as a plain
  # variable rather than a third EVAL_FN argument every other invariant
  # would then have to ignore.
  PAGER_EVAL_CYCLE_INTERVAL_MINUTES="$cycle_interval_minutes"
  PAGER_EVAL_NODE_STALE_AFTER_MINUTES="$node_stale_after_minutes"
  PAGER_EVAL_UPDATER_STUCK_AFTER_MINUTES="$updater_stuck_after_minutes"
  PAGER_EVAL_DASHBOARD_FETCH_SECONDS="$dashboard_fetch_seconds"
  PAGER_EVAL_REVIEW_UNION_LOG_FILE="$review_union_log_file"
  # agent-ops#1281's own three: idle-with-demand's cycle-count window,
  # work-order-repaired-rate's percentage threshold, escalation-burst's own
  # 24h count threshold — the identical documented-exception pattern above,
  # one plain variable per threshold `pager_evaluate` cannot derive from
  # either of EVAL_FN's own two arguments.
  PAGER_EVAL_IDLE_CYCLES="$idle_cycles"
  PAGER_EVAL_REPAIR_RATE_PERCENT="$repair_rate_percent"
  PAGER_EVAL_ESCALATION_BURST="$escalation_burst"
  # agent-ops#1280's own four: landing-never-armed's configured-repo/merge_
  # autonomy list (also pr-unreviewed's own repo list) and days-since-armed
  # window, pr-unreviewed's pr_label and approver_unreviewed_engage_after_
  # hours cutoff — the identical documented-exception pattern above.
  PAGER_EVAL_REPOS_JSON="$repos_json"
  PAGER_EVAL_PR_LABEL="$pr_label"
  PAGER_EVAL_APPROVER_UNREVIEWED_ENGAGE_AFTER_HOURS="$approver_unreviewed_engage_after_hours"
  PAGER_EVAL_LANDING_ARMED_WITHIN_DAYS="$landing_armed_within_days"
  # agent-ops#3047's own: void-retirement-stalled's trailing-window
  # threshold, the identical documented-exception pattern above.
  PAGER_EVAL_VOID_RETIREMENT_STALL_HOURS="$void_retirement_stall_hours"
  # Issue #3138 rule 5's own: approver-liveness-stale's staleness window,
  # appended last on the same append-only convention VOID_RETIREMENT_STALL_
  # HOURS above already follows, rather than inserted among the #1280
  # cohort above it.
  PAGER_EVAL_APPROVER_LIVENESS_STALE_DAYS="$approver_liveness_stale_days"
  # A pipeline-act remedy that needs to log its own union-log event (rather
  # than merely call `gh` directly, the way verdict-unanimous/page-outlived-
  # item's remedies do) has no other way to reach LOG_FILE/NODE/CYCLE: REMEDY_ARG's
  # own contract (`pager_file`'s header) is `REMEDY_ARG KEY EVIDENCE`, nothing
  # else. Set here, not only in `pager_file`, so a remedy needing the union
  # log itself (to re-derive candidates rather than parse EVIDENCE's own
  # prose — the same `_pager_open_page_issues` discipline every remedy here
  # already follows) has it too.
  PAGER_REMEDY_LOG_FILE="$log_file"
  PAGER_REMEDY_UNION_LOG_FILE="$union_log_file"
  PAGER_REMEDY_NODE="$node"
  PAGER_REMEDY_CYCLE="$cycle"
  # EVAL_FN's UNION_LOG_FILE is the union reduced to the event types the
  # key declares (`pager_declare_events`): one `grep -F` pass over the
  # 124 MB union keeps a few per cent of it, and the invariant's own `jq`
  # parses that rather than the whole (agent-ops#2429). The reduction is
  # exact for every reader that drops what it does not declare, which every
  # EVAL_FN here does (`union_prefilter`'s own header has the argument). A
  # key with no declaration reads the whole union, as every key did before;
  # a key declared with no types reads an empty file, because its EVAL_FN
  # reads nothing from the union at all. The file is made under TMPDIR, on
  # the same terms as `pager_evaluate`'s extract — inside the Publisher's
  # working set — and removed once EVAL_FN has returned; a file that cannot
  # be made, or a prefilter that fails, leaves the whole union in place. The
  # remedy variables above keep the whole union: a remedy re-derives its
  # candidates from it, and may read types its EVAL_FN does not.
  local eval_input_file="" eval_union_log_file="$union_log_file"
  if [[ -v "PAGER_EVAL_EVENTS[$key]" ]]; then
    eval_input_file="$(mktemp "${TMPDIR:-/tmp}/pager-input.XXXXXX" 2>/dev/null)" \
      || eval_input_file=""
    if [[ -n "$eval_input_file" ]]; then
      # shellcheck disable=SC2086  # a word list by design.
      if union_prefilter "$union_log_file" ${PAGER_EVAL_EVENTS[$key]} > "$eval_input_file" 2>/dev/null; then
        eval_union_log_file="$eval_input_file"
      else
        rm -f "$eval_input_file"; eval_input_file=""
      fi
    fi
  fi
  verdict="$("$eval_fn" "$fleet_nodes_json" "$eval_union_log_file" 2>/dev/null)"
  [[ -z "$eval_input_file" ]] || rm -f "$eval_input_file"
  firing="$(jq -r '.firing // false' <<<"$verdict" 2>/dev/null)"
  evidence="$(jq -r '.evidence // ""' <<<"$verdict" 2>/dev/null)"
  [[ "$firing" == "true" ]] || firing="false"
  # The two state reads (here and in the candidate branch below) read the
  # extract of the pager's own events `pager_evaluate` made before its loop
  # — PAGER_EVAL_PAGER_EVENTS_FILE, a plain variable on the same documented-
  # exception terms as every PAGER_EVAL_* above, set by the caller this time
  # rather than for a callee; see `pager_evaluate` for why one extract serves
  # every key exactly. The remedy variables above keep the whole union: what
  # they read is not the pager's own events, and EVAL_FN's own input is the
  # key's declared reduction, made just above. An empty variable (no extract
  # could be made) falls back to the whole union.
  local state_events_file="${PAGER_EVAL_PAGER_EVENTS_FILE:-$union_log_file}"
  state="$(pager_state_for "$key" < "$state_events_file")"

  case "${state}:${firing}" in
    clear:true)
      pager_log_event "$log_file" "$node" "$cycle" "pager-candidate" \
        "$(jq -nc --arg k "$key" --arg fs "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{key: $k, first_seen: $fs}')"
      ;;
    candidate:true)
      local cand first_seen first_seen_epoch age_min nodes_json key_min_firing_minutes
      cand="$(pager_last_event "$key" < "$state_events_file")"
      first_seen="$(jq -r '.first_seen // empty' <<<"$cand" 2>/dev/null)"
      [[ -n "$first_seen" ]] || first_seen="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      first_seen_epoch="$(date -u -d "$first_seen" +%s 2>/dev/null || date -u +%s)"
      age_min=$(( ( $(date -u +%s) - first_seen_epoch ) / 60 ))
      key_min_firing_minutes="${PAGER_MIN_FIRING_MINUTES_OVERRIDE[$key]:-}"
      [[ -n "$key_min_firing_minutes" ]] || key_min_firing_minutes="$min_firing_minutes"
      if (( age_min >= key_min_firing_minutes )); then
        local repo_scope
        nodes_json="$(jq -c '.nodes // []' <<<"$verdict" 2>/dev/null)"
        [[ -n "$nodes_json" ]] || nodes_json='[]'
        # agent-ops#3004: an EVAL_FN that names the repo(s) its evidence is
        # scoped to (a `repos` array on its verdict, opt-in — see pager_file's
        # own REPO_SCOPE paragraph) gets that set folded into the dedup item,
        # so a fire naming a disjoint repo set never reuses another repo's
        # open tracking issue. An EVAL_FN that names none (the default) gets
        # the bare, unscoped key exactly as before.
        repo_scope="$(jq -r '(.repos // []) | map(select(. != "")) | unique | sort | join("+")' \
          <<<"$verdict" 2>/dev/null)"
        pager_file "$key" "$remedy_class" "$remedy_arg" "$evidence" "$first_seen" \
          "$pager_repo" "$label" "$assignee" "$webhook_url" "$log_file" "$node" "$cycle" "$nodes_json" \
          "$notify_events_json" "$notify_min_interval" "$union_log_file" "$repo_scope"
      fi
      ;;
    candidate:false)
      pager_log_event "$log_file" "$node" "$cycle" "pager-candidate-cleared" \
        "$(jq -nc --arg k "$key" '{key: $k}')"
      ;;
    fired:false)
      pager_close "$key" "$evidence" "$pager_repo" "$label" "$log_file" "$node" "$cycle" \
        "$webhook_url" "$notify_events_json" "$notify_min_interval" "$union_log_file"
      ;;
    *) ;;  # fired:true, clear:false — transition-only, nothing new to write
  esac
}

# _pager_evaluate_frozen_guard LOG_FILE NODE CYCLE PAGER_REPO LABEL ASSIGNEE \
#                               WEBHOOK_URL MIN_FIRING_MINUTES \
#                               NODE_STALE_AFTER_MINUTES PEERS_LAST_OK_TS \
#                               [NOTIFY_EVENTS_JSON] [NOTIFY_MIN_INTERVAL] \
#                               [UNION_LOG_FILE]
# `pager-eval-frozen` (owner-only), driven directly rather than through
# `pager_register`/`PAGER_KEYS` (agent-ops#2918): called only from inside
# `pager_evaluate`'s own peer-view-stale early return, the one branch that
# skips the `PAGER_KEYS` loop entirely, so a key reached from here can never
# sit in that loop the normal way every other key does. Catches the peers
# marker's own `last_ok_ts` frozen for 2× NODE_STALE_AFTER_MINUTES — the same
# doubling `pager_eval_node_stale` already uses for its own threshold —
# directly, rather than leaving it to `node-stale` to notice, up to ~15h
# later, that the node behind the frozen marker has gone fully dark for
# publication too (the issue's own #2918 incident: both facts traced back to
# the same stalled peers-view refresh on one host).
#
# An empty or non-numeric NODE_STALE_AFTER_MINUTES, or an empty
# PEERS_LAST_OK_TS (every call site before this one) makes no transition at
# all — `pager_evaluate`'s own `pager-evaluation-skipped` log line is the
# only thing this evaluation pass records, exactly as before this guard
# existed. Otherwise this is the ordinary candidate→fired hysteresis every
# other key gets (`pager_state_for`/`pager_last_event` against UNION_LOG_FILE
# — no separate extract exists here, since the early return this is called
# from runs before `pager_evaluate` ever makes one), firing after
# MIN_FIRING_MINUTES and calling `pager_file` directly once it does, and
# resetting `candidate` back to `clear` with `pager-candidate-cleared` the
# moment `last_ok_ts` is no longer overdue before it ever fired — the same
# `candidate:false` reset `_pager_evaluate_one` gives every registered key,
# so a `candidate` left over from an incident that cleared on its own never
# lends its stale `first_seen` to a later, unrelated freeze. Closing a
# `fired` key again is `pager_evaluate`'s own job, on its ordinary,
# non-skipped path, since this guard is never called there.
_pager_evaluate_frozen_guard() {
  local log_file="$1" node="$2" cycle="$3" pager_repo="$4" label="$5" assignee="$6" \
        webhook_url="$7" min_firing_minutes="$8" node_stale_after_minutes="$9" \
        peers_last_ok_ts="${10}" notify_events_json="${11:-null}" \
        notify_min_interval="${12:-600}" union_log_file="${13:-}"
  [[ "$node_stale_after_minutes" =~ ^[0-9]+([.][0-9]+)?$ ]] || return 0
  [[ -n "$peers_last_ok_ts" ]] || return 0
  local last_ok_epoch
  last_ok_epoch="$(date -u -d "$peers_last_ok_ts" +%s 2>/dev/null)"
  [[ -n "$last_ok_epoch" ]] || return 0
  local age_min=$(( ( $(date -u +%s) - last_ok_epoch ) / 60 ))
  local overdue="false"
  jq -ne --argjson a "$age_min" --argjson t "$node_stale_after_minutes" \
    '$a >= (2 * $t)' >/dev/null 2>&1 && overdue="true"
  local key="pager-eval-frozen" state
  state="$(pager_state_for "$key" < "$union_log_file")"
  case "${state}:${overdue}" in
    clear:true)
      pager_log_event "$log_file" "$node" "$cycle" "pager-candidate" \
        "$(jq -nc --arg k "$key" --arg fs "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{key: $k, first_seen: $fs}')"
      ;;
    candidate:true)
      local cand first_seen first_seen_epoch cand_age_min evidence remedy_arg
      cand="$(pager_last_event "$key" < "$union_log_file")"
      first_seen="$(jq -r '.first_seen // empty' <<<"$cand" 2>/dev/null)"
      [[ -n "$first_seen" ]] || first_seen="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      first_seen_epoch="$(date -u -d "$first_seen" +%s 2>/dev/null || date -u +%s)"
      cand_age_min=$(( ( $(date -u +%s) - first_seen_epoch ) / 60 ))
      (( cand_age_min >= min_firing_minutes )) || return 0
      evidence="this node's own peers-directory freshness marker's last_ok_ts has not advanced in over ${age_min}m — past 2x node_stale_after_minutes"
      remedy_arg="This node's own pager evaluation has been skipped continuously because its peers-directory freshness marker's \`last_ok_ts\` has not advanced in over ${age_min}m. Confirm directly whether \`state-sync.sh fetch\` is still running and succeeding on this node's host, and check the collector/reconciler container logs on that host around the time \`last_ok_ts\` stopped advancing (agent-ops#2918)."
      pager_file "$key" "owner-only" "$remedy_arg" "$evidence" "$first_seen" \
        "$pager_repo" "$label" "$assignee" "$webhook_url" "$log_file" "$node" "$cycle" '[]' \
        "$notify_events_json" "$notify_min_interval" "$union_log_file"
      ;;
    candidate:false)
      pager_log_event "$log_file" "$node" "$cycle" "pager-candidate-cleared" \
        "$(jq -nc --arg k "$key" '{key: $k}')"
      ;;
    *) ;;  # clear:false, fired:true/false — nothing new to write here
  esac
}

# pager_evaluate CLAIM_SCRIPT PAGER_REPO LABEL ESCALATION_LABEL ASSIGNEE \
#                WEBHOOK_URL MIN_FIRING_MINUTES LOG_FILE UNION_LOG_FILE \
#                FLEET_NODES_JSON NODE CYCLE [CYCLE_INTERVAL_MINUTES] \
#                [NODE_STALE_AFTER_MINUTES] [UPDATER_STUCK_AFTER_MINUTES] \
#                [DASHBOARD_FETCH_SECONDS] [REVIEW_UNION_LOG_FILE] \
#                [IDLE_CYCLES] [REPAIR_RATE_PERCENT] [ESCALATION_BURST] \
#                [REPOS_JSON] [PR_LABEL] \
#                [APPROVER_UNREVIEWED_ENGAGE_AFTER_HOURS] \
#                [LANDING_ARMED_WITHIN_DAYS] [NOTIFY_EVENTS_JSON] \
#                [NOTIFY_MIN_INTERVAL] [PEERS_STALE] [PEERS_LAST_OK_TS] \
#                [VOID_RETIREMENT_STALL_HOURS] [APPROVER_LIVENESS_STALE_DAYS]
# The fourteen trailing, optional parameters through NOTIFY_MIN_INTERVAL are
# agent-ops#1282's, agent-ops#1281's, agent-ops#1280's and agent-ops#1279's
# own — see _pager_evaluate_one's own header for why they exist and why
# omitting them (every call site before #1282) is safe.
# VOID_RETIREMENT_STALL_HOURS and APPROVER_LIVENESS_STALE_DAYS, each appended
# last in turn rather than inserted among the above (agent-ops#3047, issue
# #3138 rule 5 respectively), are void-retirement-stalled's and
# approver-liveness-stale's own thresholds: this function never names either
# itself, only forwards them to `_pager_evaluate_one` via `"$@"` below,
# exactly as it already does for every parameter it does not otherwise need
# — see that function's own header for why each is set as its own
# PAGER_EVAL_* variable rather than passed through EVAL_FN's
# two-argument contract.
#
# PEERS_STALE/PEERS_LAST_OK_TS are agent-ops#2266's own: this node's own
# `fleet_peers_stale` verdict and its peers marker's own `last_ok_ts`
# (`lib/fleet.sh`), computed once by the caller before this call — this file
# has no config reader and no business re-deriving a predicate its caller
# already has in hand. `PEERS_STALE == "true"` makes NO transition at all
# this pass, for any *registered* key: every invariant here reads
# `FLEET_NODES_JSON` either directly (`node-stale`, `updater-stuck`) or
# through the union this node fetched from its peers, and a node whose own
# peers directory is stale cannot tell "my peer went dark" from "my own
# fetch did" (agent-ops#2507's own node-stale page, fired and legitimately
# cleared by two different nodes' honest but fetch-poisoned views of each
# other, is the incident that named this). One unregistered key,
# `pager-eval-frozen`, is the sole exception — `_pager_evaluate_frozen_guard`,
# called from inside this same branch (agent-ops#2918), catches the frozen
# marker itself; see its own header for why driving it from here, rather
# than through `PAGER_KEYS`, is the only place it can be driven from at all.
# Omitted PEERS_STALE (every call site before #2266) reads as `false` —
# `pager_evaluate` behaves exactly as it always has when the caller has no
# peers marker to report, matching `_pager_evaluate_one`'s own omission
# convention for every trailing parameter above it; an omitted or empty
# NODE_STALE_AFTER_MINUTES/PEERS_LAST_OK_TS (every call site before #2918)
# likewise leaves `_pager_evaluate_frozen_guard` a no-op.
# Evaluates every registered invariant once, in registration order. One bad
# EVAL_FN or one lost claim never stops the rest — each invariant's own
# failure is contained to itself, the same isolation crash_loop_verdict's own
# `2>/dev/null || true` gives a torn union-log line.
#
# The pager's own events are extracted from UNION_LOG_FILE once, before the
# loop (`pager_events_extract`), and every key's two state reads in
# `_pager_evaluate_one` read that extract in place of the whole union: with
# the eighteen built-in keys those reads were up to thirty-six `jq` passes
# over the 124 MB union per GitHub tick (agent-ops#2429). One extract before
# the loop is exact, not merely close: a key reads its own state before it
# appends its own transition, is evaluated once per call, and no key reads
# another's events, so nothing the loop appends is ever something a later
# key needs to see. The file is made under TMPDIR on `fleet_logs`' own
# convention — inside the Publisher's working set, which `scratch_enter`
# points TMPDIR at, so the removal below is belt and braces there — and its
# path travels to `_pager_evaluate_one` as a plain variable, the documented
# exception every PAGER_EVAL_* already uses. A file that cannot be made, or
# an extract that fails, leaves the variable empty and the state reads fall
# back to the whole union.
pager_evaluate() {
  local key union_log_file="${9:-}" pager_events_file \
        log_file="${8:-}" node="${11:-}" cycle="${12:-}" \
        pager_repo="${2:-}" label="${3:-}" assignee="${5:-}" webhook_url="${6:-}" \
        min_firing_minutes="${7:-}" node_stale_after_minutes="${14:-}" \
        notify_events_json="${25:-null}" notify_min_interval="${26:-600}" \
        peers_stale="${27:-}" peers_last_ok_ts="${28:-}"
  if [[ "$peers_stale" == "true" ]]; then
    pager_log_event "$log_file" "$node" "$cycle" "pager-evaluation-skipped" \
      "$(jq -nc --arg r "peer-view-stale" --arg lo "$peers_last_ok_ts" \
          '{reason: $r, last_ok_ts: (if $lo == "" then null else $lo end)}' 2>/dev/null)"
    _pager_evaluate_frozen_guard "$log_file" "$node" "$cycle" "$pager_repo" "$label" \
      "$assignee" "$webhook_url" "$min_firing_minutes" "$node_stale_after_minutes" \
      "$peers_last_ok_ts" "$notify_events_json" "$notify_min_interval" "$union_log_file"
    return 0
  fi
  pager_events_file="$(mktemp "${TMPDIR:-/tmp}/pager-events.XXXXXX" 2>/dev/null)" \
    || pager_events_file=""
  if [[ -n "$pager_events_file" ]]; then
    pager_events_extract < "$union_log_file" > "$pager_events_file" 2>/dev/null \
      || { rm -f "$pager_events_file"; pager_events_file=""; }
  fi
  PAGER_EVAL_PAGER_EVENTS_FILE="$pager_events_file"
  for key in "${PAGER_KEYS[@]}"; do
    _pager_evaluate_one "$key" "$@" || true
  done
  # `pager-eval-frozen` is never in PAGER_KEYS (it is unregistered — see
  # `_pager_evaluate_frozen_guard`'s own header), so the loop above never
  # transitions it: these are its own `fired:false`/`candidate:false`
  # transitions, by hand, the moment evaluation reaches this ordinary,
  # non-skipped path — the peers view that was frozen is fresh again. A
  # `candidate` left standing (the guard's own hysteresis had not yet
  # reached MIN_FIRING_MINUTES when `last_ok_ts` caught up) resets to
  # `clear` rather than lingering as the latest event for the key: left
  # alone, its `first_seen` would otherwise be handed to an unrelated, later
  # freeze incident as that incident's own start time.
  #
  # The key itself carries no node dimension (agent-ops#2924 review): the
  # fact it tracks — THIS node's own peers marker having frozen — is
  # node-local even though the key's state lives in the fleet-wide union, so
  # the last event recorded for it has to be checked against this node's own
  # identity before either transition runs here. Without this, a different,
  # healthy node reaching this same ordinary path reads the frozen node's own
  # `pager-fired` out of the union and closes it with "the peers view is
  # fresh again" — true of the healthy node evaluating, not of the node the
  # page is actually about — suppressing the owner-only alert for the rest
  # of the freeze (agent-ops#2918). Only the node that itself produced the
  # last transition ever closes or clears it; a frozen peer's own page is
  # left alone here and can only be closed by that peer's own recovery.
  #
  # Which event counts as "the last transition" depends on the state, not on
  # recency alone (agent-ops#3216 review): once `pager_state_for` reads
  # `fired` — because the newest pager-fired postdates the newest
  # pager-cleared, regardless of any later candidate event (its own
  # precedence rule, agent-ops#1864) — the owning node is whoever wrote that
  # fired event, never the writer of a later, inert pager-candidate/pager-
  # candidate-cleared from a different, lagging peer. Reading the owner off
  # `pager_last_event` instead let exactly that later, inert event's node
  # stand in for the fire's own, so a lagging peer's own recovery (which
  # legitimately writes pager-candidate-cleared once its view catches up,
  # but after a node it never owned had already fired) satisfied this node
  # check and closed the still-frozen owner's page out from under it.
  local frozen_state frozen_owner_event frozen_last_node
  frozen_state="$(pager_state_for "pager-eval-frozen" < "${pager_events_file:-$union_log_file}")"
  if [[ "$frozen_state" == "fired" ]]; then
    frozen_owner_event="$(pager_last_fired_event "pager-eval-frozen" < "${pager_events_file:-$union_log_file}")"
  else
    frozen_owner_event="$(pager_last_event "pager-eval-frozen" < "${pager_events_file:-$union_log_file}")"
  fi
  frozen_last_node="$(jq -r '.node // ""' <<<"$frozen_owner_event" 2>/dev/null)"
  if [[ "$frozen_last_node" == "$node" ]]; then
    if [[ "$frozen_state" == "fired" ]]; then
      pager_close "pager-eval-frozen" "the peers view is fresh again" "$pager_repo" "$label" \
        "$log_file" "$node" "$cycle" "$webhook_url" "$notify_events_json" "$notify_min_interval" \
        "$union_log_file"
    elif [[ "$frozen_state" == "candidate" ]]; then
      pager_log_event "$log_file" "$node" "$cycle" "pager-candidate-cleared" \
        "$(jq -nc --arg k "pager-eval-frozen" '{key: $k}')"
    fi
  fi
  PAGER_EVAL_PAGER_EVENTS_FILE=""
  [[ -z "$pager_events_file" ]] || rm -f "$pager_events_file"
  return 0
}

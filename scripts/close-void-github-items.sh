#!/usr/bin/env bash
#
# scripts/close-void-github-items.sh — act on a corroborated void by closing
# the GitHub object it names, instead of leaving a tombstone only this
# pipeline's own log can see (requirement 34k).
#
# A void (requirement 34c) already stops the item being selected again — but
# nothing before this closed the *object* the void is about, so an obsolete
# draft pull request or a superseded issue stayed open, visible to every
# human and every other tool that reads GitHub rather than this pipeline's
# log, and kept being re-derived void by cycle after cycle (issue #240:
# poetic-fiddle #190/#214 were re-derived void on 7+ separate cycles, never
# closed). This closes it, with the void's own reason and evidence as the
# comment, the moment the void exists — and never touches it again
# (`void-object-closed`, logged by the caller from this script's output, is
# how a later cycle knows not to re-check an item this already settled, even
# if a human reopens the object directly rather than through the
# `unvoid_label` this pipeline actually watches). When a pull request being
# closed this way already carries the human-applied `obsolete` label — the
# corroboration lib/void-guard.sh's `void_finishing_pr_reason` accepts in
# place of an empty diff for the `-abandoned-`/`-review-` shapes
# (TD-PPagop-26081308) — the close comment names it, re-checked live here
# rather than trusted from the void's own claim, so the close is auditable
# from the comment alone.
#
# Only the two id shapes that name a GitHub object at all (`lib/work-gone.sh`'s
# own definitions, reused rather than re-derived — requirement 34a):
#   a bare issue number       closes the issue, iff GitHub still reports it open
#   `pr-<n>-…`                closes the pull request, iff still open —
#                             *except* `pr-<n>-conflict-<head-sha>`,
#                             `pr-<n>-dequeued-<head-sha>` and
#                             `pr-<n>-redhead-<head-sha>`: those shapes say
#                             the *conflict* (the dequeue, or the required
#                             check) is gone, not the
#                             pull request, which stays a live PR of
#                             ours (requirement 34k). Closing it on this void
#                             would discard live work — it did, for real, to
#                             pull request #264 — so these three shapes are left
#                             alone exactly like a non-GitHub-object void
#                             (TD-PPagop-26080901, extended to `dequeued` by
#                             TD-PPagop-26081409 and to `redhead` by issue
#                             #3048). Its sibling shape,
#                             `pr-<n>-superseded-<head-sha>` (a Dependabot bump
#                             a newer open bump has made moot, requirement 3s;
#                             or an agent PR of ours a different, already-
#                             merged pull request has made moot, requirement
#                             3ab), makes the opposite claim — the pull request
#                             itself is moot, not merely its conflict — so it
#                             is *not* excluded: it closes through the ordinary
#                             `pr-<n>-…` branch above like any other pull
#                             request void (TD-PPagop-26081304). No logic in
#                             this file distinguishes these shapes; the
#                             exclusion below matches `-conflict-`,
#                             `-dequeued-` and `-redhead-` alone.
# Every other void shape (a tech-debt register id, a review ref, a plan task
# id) names something that is not a GitHub object to close and is left alone
# here entirely.
#
# One further writer is eligible without passing that guard:
# `stage: "decision"`, the `item-void` requirement 36f's `corroborate-void`
# act writes (`run_pending_decision_acts`, lib/decision-veto.sh). Its
# corroboration is the one an open draft that still changes files can never
# get from an API call — a decision taken under the delegate mandate, filed
# as a closed `pw::decision` issue, and left un-reopened for the whole of
# `decision_veto_window_hours`. That is the same judgement the human-applied
# `obsolete` label carries, made by the pipeline under a mandate the owner
# switched on, with the lever in front of the act rather than behind it.
#
# And only a void whose writer's verdict passes requirement 34d's
# corroboration guard — every stage, now that issue #243 made
# `void_guard_reason` the one path all three (`coordinator`, `enabler`,
# `implementer`) write `item-void` through. Before #243 the Implementer's and
# the Enabler's voids were the model's own unexamined claim — issue #240
# scoped this action to a void that "survives corroboration (WI-7)", and
# until #243 corroborated those two writers, acting on them would have let an
# unexamined "already done" close a live issue. The gate was on corroboration,
# not on the stage name, so once every writer earned it the gate simply opened
# to all three — a stage this script has never heard of (a future writer that
# does not go through the guard) still stops here, unrecognised.
#
# Usage: close-void-github-items.sh <owner/repo> <node-name> <cycle-id>
# Stdin: a JSON array of this repo's void candidates, each
#   {"item": "198", "detail": "…", "evidence": "…", "stage": "coordinator"}
# (the shape `void_items` in lib/cycle-state.sh already produces, filtered by
# the caller to this repo and to items requirement 34k's exclusion set —
# `void_object_closed_items` — has not already processed). `evidence` is
# usually a string, but may instead be the structured `{ref, path, expect,
# pattern}` object lib/void-guard.sh's corroboration accepts; this script
# renders that object as fenced JSON text in the close comment rather than
# requiring it be a string.
#
# Output: one JSON object per action on stdout —
#   {"action":"closed","item":"198","kind":"issue","closed_by":"sweep"}
#   {"action":"closed","item":"pr-205-abandoned-…","kind":"pull-request","number":205,"closed_by":"already"}
#   {"action":"warning","item":"198","detail":…}
#   {"action":"ineligible","item":"pr-264-conflict-…","reason":"not-a-closable-shape"}
#   {"action":"deferred","remaining":N}
# `closed_by: "already"` means the object was found already closed (by a
# human, or some other route) — still reported, so the caller logs
# `void-object-closed` and this item is never checked again. `ineligible`
# names a candidate this script will never action on any cycle (an
# unrecognised `stage`, or one of the shapes the pull-request case excludes);
# the caller logs nothing for it, and it exists so that every candidate
# produces exactly one line of output or is counted in `deferred` — see
# `skip`'s own definition below. The caller logs every action it recognises;
# this script logs nothing itself. Exit 0 unless the arguments are unusable.
#
# Environment: SWEEP_GH overrides `gh` (tests stub it).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Rate-limit-aware `gh`: sourcing this wraps every `gh` call below so a
# refusal GitHub will lift in seconds is waited out rather than degrading
# this source to nothing. See lib/github-limit.sh.
# shellcheck source=lib/github-limit.sh
. "$SCRIPT_DIR/lib/github-limit.sh"
GH="${SWEEP_GH:-gh}"

# shellcheck source=lib/pipeline-marker.sh
. "$SCRIPT_DIR/lib/pipeline-marker.sh"
# shellcheck source=lib/work-gone.sh
. "$SCRIPT_DIR/lib/work-gone.sh"

slug="${1:-}"
node_name="${2:-}"
cycle_id="${3:-}"
if [[ -z "$slug" || -z "$node_name" || -z "$cycle_id" ]]; then
  echo "usage: close-void-github-items.sh <owner/repo> <node-name> <cycle-id>" >&2
  exit 64
fi

candidates_json="$(cat)"
jq -e 'type == "array"' <<<"$candidates_json" >/dev/null 2>&1 || candidates_json='[]'

# The per-run action cap, for the same reason every other sweep here caps
# itself: a backlog surfaces a few per cycle, never as a flood of closes.
max_actions=3
actions=0
deferred=0

warn() { jq -nc --arg i "$1" --arg d "$2" '{action: "warning", item: $i, detail: $d}'; }

# skip ITEM REASON — report a candidate this script will never action, on any
# cycle. Not a `warning` (nothing is wrong) and not `deferred` (there is no
# later pass that would do it — see the `-conflict-` exclusion's own comment
# below for why counting one as deferred would report `remaining: N` for items
# nothing will ever do, every cycle forever). The caller logs nothing for it,
# exactly as before this action existed; what it buys is that every candidate
# handed to this script now produces exactly one line of output or is counted
# as `deferred`, so the caller can tell "the sweep considered these and will
# never act on them" from "nothing came back at all" — the distinction
# agent-ops#3047's own zero-actions `warning` is built on, and which an
# invisible skip would have made it misreport as a stall on every cycle.
skip() { jq -nc --arg i "$1" --arg r "$2" '{action: "ineligible", item: $i, reason: $r}'; }

close_comment() {  # close_comment REASON EVIDENCE OBSOLETE_LABELLED EVIDENCE_STRUCTURED
  local reason="$1" evidence="$2" obsolete_labelled="${3:-false}" evidence_structured="${4:-false}"
  printf '%s\n\n' "$(pipeline_comment_header script "$node_name")"
  printf 'This pipeline recorded this as void — there is no work here, because:\n\n'
  printf '%s\n' "$reason"
  if [[ -n "$evidence" && "$evidence" != "$reason" ]]; then
    if [[ "$evidence_structured" == "true" ]]; then
      # A structured `{ref, path, expect, pattern}` claim is JSON text; GitHub
      # would otherwise render characters common in a `pattern` (`*`, `_`,
      # backticks) as Markdown emphasis or HTML instead of literal evidence.
      # A fenced block shows it exactly as evaluated.
      # shellcheck disable=SC2016  # the backticks are literal Markdown, not command substitution
      printf '\n```json\n%s\n```\n' "$evidence"
    else
      printf '\n%s\n' "$evidence"
    fi
  fi
  if [[ "$obsolete_labelled" == "true" ]]; then
    # shellcheck disable=SC2016  # the backticks are literal Markdown, not command substitution
    printf '\nThis pull request also carries the human-applied `obsolete` label — the mark that lets the pipeline close a draft even while it still changes files (TD-PPagop-26081308).\n'
  fi
  printf '\nClosing it so it stops being re-derived void by every cycle that reaches it.\n\n'
  printf '%s' "$(pipeline_comment_marker "$cycle_id" script)"
}

while IFS= read -r candidate; do
  # Each candidate is decoded from its own compact-JSON line, never
  # flattened through `@tsv`: `@tsv` refuses to serialise an array or object
  # field at all, and before issue #3105 streaming every candidate through
  # one `.[] | @tsv` expression meant one such field aborted jq's generator
  # for the whole array, with everything sorted after the bad one silently
  # lost. Decoding each field with its own jq call, one candidate at a time,
  # means a field that fails to decode only loses that candidate, never the
  # ones after it (issue #1882).
  [[ -n "$candidate" ]] || continue
  # A candidate that is not an object at all (a bare string or number, the
  # array holding anything other than the documented shape) fails `.item`
  # outright rather than falling through to the `// ""` default — jq errors
  # indexing a non-object, it does not treat the index as absent. Reported as
  # a `warning` carrying jq's own error text, exactly as any other decode
  # failure is, so one malformed candidate is visible and dropped rather than
  # silently disappearing with nothing to show the caller it was ever there.
  if ! item="$(jq -r '.item // ""' <<<"$candidate" 2>&1)"; then
    item_guess="$(jq -r '.item // "unknown"' <<<"$candidate" 2>/dev/null || echo "unknown")"
    [[ -n "$item_guess" && "$item_guess" != "null" ]] || item_guess="unknown"
    warn "$item_guess" "could not decode candidate: $item"
    continue
  fi
  [[ -n "$item" ]] || continue
  stage="$(jq -r '.stage // "-"' <<<"$candidate" 2>/dev/null)" || stage="-"

  # The corroboration gate (see header): every stage's voids pass requirement
  # 34d's guard (issue #243), so all three writers are eligible here, and so
  # is `decision` — requirement 36f's delegate-mandate act, whose
  # corroboration is the decision, its unpulled veto lever and its elapsed
  # window rather than the guard (requirement 34d's second Script-side
  # writer). Anything else — a stageless entry, or a stage this script does
  # not recognise — is skipped before the action cap: an ineligible item must
  # not eat a slot, nor count as deferred work that a later pass could do.
  # It is still *reported*, as `ineligible` (agent-ops#3047) — see `skip`'s own
  # definition above for why a skip this script will repeat on every cycle has
  # to be visible to its caller even though nothing is logged for it.
  case "$stage" in
    coordinator|enabler|implementer|decision) ;;
    *) skip "$item" "unrecognised-stage"; continue ;;
  esac

  # A `pr-<n>-conflict-…`, `pr-<n>-dequeued-…`, `pr-<n>-redhead-…` or
  # `pr-<n>-landing-refusal-…`
  # void names the pull request only to say the *conflict* (the dequeue, the
  # required check, or
  # the comment-reconciliation refusal) on it resolved — the PR itself is not
  # the work that is gone, and closing it here would discard a live PR of ours
  # (requirement 34k, TD-PPagop-26080901, extended to `dequeued` by
  # TD-PPagop-26081409, to `landing-refusal` by issue #979's own requirement
  # 53, and to `redhead` by issue #3048: this shape's ref is scoped to a head
  # SHA exactly as
  # `-conflict-`/`-dequeued-` are, so it makes the
  # identical claim). Left unprocessed, exactly like a
  # void shape that names no GitHub object at all — and skipped here, before
  # the action cap, for the same reason the stage gate above is: this script
  # will never action these shapes on any cycle, so they must not eat a slot,
  # nor count as deferred work a later pass could do. Counting it would report
  # `remaining: N` for items nothing will ever do, every cycle forever, since
  # a shape this never closes never earns the `void-object-closed` that would
  # retire it (requirement 34n). This exclusion matches `-conflict-`,
  # `-dequeued-`, `-redhead-` and `-landing-refusal-` alone — their sibling shape
  # `pr-<n>-superseded-…` makes the opposite claim (the pull request itself is
  # moot) and falls through to the ordinary `pr-<n>-…` close branch below
  # (TD-PPagop-26081304). Reported as `ineligible` rather than passed over in
  # silence, for the reason `skip`'s own definition above gives.
  if grep -qE '^pr-[0-9]+-(conflict|dequeued|redhead|landing-refusal)-' <<<"$item"; then
    skip "$item" "not-a-closable-shape"
    continue
  fi

  if (( actions >= max_actions )); then
    deferred=$(( deferred + 1 ))
    continue
  fi

  # `detail` normally carries prose, and `evidence` either prose or the
  # structured `{ref, path, expect, pattern}` object lib/void-guard.sh
  # accepts — `tojson` renders either field as JSON text instead of
  # aborting when it is an array, an object, or anything else non-string.
  # `evidence_structured` records whether `evidence` needed that rendering,
  # so the close comment below can fence it rather than let GitHub read a
  # `pattern`'s own characters (`*`, `_`, backticks) as Markdown.
  detail="$(jq -r '(.detail // "") | if type == "string" then . else tojson end' <<<"$candidate" 2>/dev/null)" || detail=""
  evidence_structured="$(jq -r '(.evidence // "") | if type == "string" then "false" else "true" end' <<<"$candidate" 2>/dev/null)" || evidence_structured="false"
  evidence="$(jq -r '(.evidence // "") | if type == "string" then . else tojson end' <<<"$candidate" 2>/dev/null)" || evidence=""

  # bash's `[[ =~ ]]` is POSIX ERE and cannot compile WORK_GONE_PR_RE's named
  # group (it is written for jq's Oniguruma engine); `grep -P` understands the
  # same syntax bash cannot, so the shape test below reuses the constants
  # verbatim rather than keeping a second, bash-flavoured copy of either.
  if grep -qE "$WORK_GONE_ISSUE_RE" <<<"$item"; then
    state="$("$GH" api "repos/$slug/issues/$item" --jq '.state' 2>/dev/null)" || state=""
    if [[ -z "$state" ]]; then
      warn "$item" "could not read issue #$item — leaving it alone"
      continue
    fi
    if [[ "$state" != "open" ]]; then
      jq -nc --arg i "$item" '{action: "closed", item: $i, kind: "issue", closed_by: "already"}'
      actions=$(( actions + 1 ))
      continue
    fi
    if "$GH" issue close "$item" -R "$slug" \
        --comment "$(close_comment "$detail" "$evidence" "false" "$evidence_structured")" >/dev/null 2>&1; then
      jq -nc --arg i "$item" '{action: "closed", item: $i, kind: "issue", closed_by: "sweep"}'
      actions=$(( actions + 1 ))
    else
      warn "$item" "could not close issue #$item"
    fi

  elif grep -qP "$WORK_GONE_PR_RE" <<<"$item"; then
    n="$(grep -oE '^pr-[0-9]+' <<<"$item" | grep -oE '[0-9]+')"
    if [[ -z "$n" ]]; then
      warn "$item" "could not extract a pull request number from this item id"
      continue
    fi
    # One fetch answers both `state` and whether the pull request already
    # carries the human-applied `obsolete` label — named in the close comment
    # below when present, so it must be read live rather than trusted from
    # the void's own `evidence` text.
    pr_json="$("$GH" api "repos/$slug/pulls/$n" 2>/dev/null)" || pr_json=""
    if [[ -z "$pr_json" ]]; then
      warn "$item" "could not read pull request #$n — leaving it alone"
      continue
    fi
    state="$(jq -r '.state // ""' <<<"$pr_json" 2>/dev/null || true)"
    obsolete_labelled="$(jq -r \
      '[(.labels // [])[].name // "" | ascii_downcase] | index("obsolete") != null' \
      <<<"$pr_json" 2>/dev/null || echo false)"
    if [[ "$state" != "open" ]]; then
      jq -nc --arg i "$item" --argjson n "$n" \
        '{action: "closed", item: $i, kind: "pull-request", number: $n, closed_by: "already"}'
      actions=$(( actions + 1 ))
      continue
    fi
    if "$GH" pr close "$n" -R "$slug" \
        --comment "$(close_comment "$detail" "$evidence" "$obsolete_labelled" "$evidence_structured")" >/dev/null 2>&1; then
      jq -nc --arg i "$item" --argjson n "$n" \
        '{action: "closed", item: $i, kind: "pull-request", number: $n, closed_by: "sweep"}'
      actions=$(( actions + 1 ))
    else
      warn "$item" "could not close pull request #$n"
    fi

  else
    # Every other shape — a register id, a review ref, a plan task id — names
    # something that is not a pull request or issue to close here: out of scope
    # for this script, never processed and never marked closed, so a later,
    # purpose-built reader can still act on it. The caller filters to the two
    # closable shapes before this script ever sees a candidate, so reaching
    # here means its own `jq test` and this file's `grep` disagreed about one;
    # reported as `ineligible` rather than passed over in silence, so that
    # disagreement surfaces instead of reading as a stalled sweep.
    skip "$item" "unrecognised-shape"
  fi
done < <(jq -c '.[]' <<<"$candidates_json" 2>/dev/null || true)

if (( deferred > 0 )); then
  jq -nc --argjson n "$deferred" '{action: "deferred", remaining: $n}'
fi

exit 0

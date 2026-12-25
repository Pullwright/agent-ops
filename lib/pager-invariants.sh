#!/usr/bin/env bash
#
# lib/pager-invariants.sh — the built-in invariants lib/pager.sh's framework
# ships with. Issue #1278 shipped the first two, chosen to exercise every
# branch of the framework itself:
#
#   verdict-unanimous    a pipeline-act invariant, pure over fleet_nodes_json
#                        alone (stage_health/updater/doctor already travel in
#                        every heartbeat — doctor's own verdict was folded in
#                        by this same change, scripts/state-sync.sh).
#   page-outlived-item   a pipeline-act invariant that reads GitHub directly
#                        (via PAGER_EVAL_REPO/PAGER_EVAL_ESCALATION_LABEL,
#                        lib/pager.sh's own documented exception to "pure
#                        over replicated facts") — an escalation issue's own
#                        terminal state is not a fact any heartbeat or union
#                        log carries.
#
# Issue #1282 (part 3c of #1126's findings) adds five more — fleet liveness
# from a *peer's* vantage, the class where every signal a node emitted was
# one it also consumed, so only another node evaluating it can catch the
# gap. All five are owner-only: none has an automatic fix a pipeline could
# perform on its own behalf, unlike verdict-unanimous's tech-debt filing.
#
#   firing-missed          a *cycling* node — fresh heartbeat, published
#                          role not a standby's (`pager_row_cycling`
#                          below) — whose newest `cycle-start` *or
#                          `cycle-skipped`* (the implementation union log
#                          — either one proves the scheduler fired) is
#                          older than 2× `schedule.cycle_interval_minutes`
#                          while it holds no lock — caught purely from the
#                          union log, since `lock.json` is never published
#                          (scripts/state-sync.sh excludes it) and
#                          `schedule.cycle_interval_minutes` is fleet-wide
#                          config, identical on every node that reads it,
#                          including the evaluating node itself. A standby
#                          is exempt, not merely allowed a longer window:
#                          requirement 2.4 makes its ticks leave no trace
#                          in the union log at all, so there is nothing
#                          there to judge it by in either direction
#                          (agent-ops#1686), which also leaves its own
#                          stopped scheduler invisible until it is
#                          promoted — agent-ops#1788's gap, not one
#                          node-stale covers, since a heartbeat is pushed
#                          from a crontab line of its own. Filing waits
#                          one interval plus a margin so that a promotion
#                          — whose first tick is by definition not in the
#                          log yet — never files a page of its own.
#   node-stale             a node's publication age past 2×
#                          `node_stale_after_minutes` — files only after
#                          `pager_stale_file_after_minutes` (default 180),
#                          a per-key override of the framework's own
#                          `pager_min_firing_minutes` hysteresis
#                          (lib/pager.sh's `PAGER_MIN_FIRING_MINUTES_
#                          OVERRIDE`), because a node gone dark deserves a
#                          faster page than paperwork.
#   updater-stuck          `updater.status == "stuck"` for over 2×
#                          `updater_stuck_after_minutes` on any live node
#                          — every node runs its own updater, standby
#                          included, and one whose image has stopped
#                          rolling cannot safely be promoted
#                          — `.updater.seconds` already carries the
#                          streak's own elapsed time (lib/updater-health.sh),
#                          so no new bookkeeping is needed to test it.
#   review-pipeline-failing  `review-log.jsonl`'s streak of failed
#                          `project-reviewer` *attempts*, per node, at or
#                          above 3 (the same threshold
#                          lib/stage-health.sh's own
#                          `stage_health_verdicts` uses, not schema-backed
#                          for the identical reason that file states: this
#                          class has not yet seen a real incident to tune
#                          it against) with no completed review between —
#                          an attempt, joined on the per-repository `cycle`
#                          id, not a whole run and not a bare event (see
#                          the function's own header). The fleet-vantage reader
#                          of the same fact `docs/spec/review/requirements.md`
#                          R19 publishes per node as `review_stage_health`
#                          (agent-ops#996): R19 states the verdict, this
#                          files a page on it.
#   dashboard-unreadable   a node's `data.js` took longer than
#                          `pager_dashboard_fetch_seconds` to fetch, or
#                          failed to parse, from a *viewer's* vantage — a
#                          fact no node can observe about itself. Reads a
#                          `dashboard_fetch: {seconds, parsed}` field this
#                          issue defines as the contract #1283's own
#                          viewer-vantage probe is expected to fold into
#                          `fleet_nodes_json` the same way `doctor` was
#                          folded in for verdict-unanimous (#1278); until
#                          #1283 lands and populates it, every row's
#                          `dashboard_fetch` is absent and this invariant
#                          never fires — never a false negative from a
#                          producer that does not exist yet, on the same
#                          null-until-populated convention `doctor`/
#                          `updater`/`stage_health` already use for a peer
#                          row built from a heartbeat that predates the
#                          check.
#
# firing-missed, node-stale, updater-stuck and dashboard-unreadable read
# fleet_nodes_json/the union log exactly as verdict-unanimous does, plus one
# more documented exception each — a threshold `pager_evaluate` cannot derive
# from either argument (PAGER_EVAL_CYCLE_INTERVAL_MINUTES and its siblings,
# lib/pager.sh's own header) — on the identical "plain variable, not a third
# EVAL_FN argument" pattern PAGER_EVAL_REPO already established.
# review-pipeline-failing needs a second union log review-log.jsonl is
# fleet-replicated too (scripts/state-sync.sh does not exclude it), so its
# own union travels the same way, via PAGER_EVAL_REVIEW_UNION_LOG_FILE.
#
# Issue #1281 (part 3b of #1126's findings) adds seven more — the selection
# and ledger invariants: the class that wedged or starved the fleet in
# August and September, this time read from the Co-Ordinator's own
# selection/fit machinery (idle-with-demand, coordinator-fit-ladder-pinned,
# work-order-repaired-rate) and from the block/escalation ledger
# (blocked-label-orphaned, claim-unreconciled, escalation-burst,
# digest-truncated):
#
#   idle-with-demand        an active node whose last `pager_idle_cycles`
#                           *cycles* — each one's own last `node-state`
#                           event, since `node-state` is emitted several
#                           times per cycle (lib/node-time-state.sh, D21) —
#                           all end `idle-with-demand` with a cause
#                           other than `back-pressure` (a deliberate
#                           throttle, not a symptom) — the D21 state
#                           vocabulary already excludes every externally-
#                           blocking cause (usage-limit, disk/memory,
#                           unauthorized, a fleet/kill-switch's own `down`)
#                           on its own terms, so no separate stand-down
#                           reclassification is needed here. owner-only:
#                           the evidence embeds the node's own most recent
#                           `none-selected.reason` and `coordinator-input-
#                           fitted` detail, the two facts a diagnosis
#                           starts from, but there is no fix a pipeline
#                           could perform on the owner's behalf.
#   coordinator-fit-ladder-pinned  `coordinator-input-fitted` pinned in the
#                           ladder's own entry-dropping segment — rung 11 or
#                           tighter, the first of the 10 entry caps that
#                           follow lib/coordinator-input.sh's 10 prose tiers
#                           (the first entry cap, which #1281's own evidence
#                           sat at when it was rung 9 of an 8-tier ladder) —
#                           with `entries_dropped > 0` in every fitted
#                           cycle a node logged in the trailing 24h.
#                           owner-only: raising `coordinator_prompt_max_
#                           bytes` or shrinking the backlog is an owner's
#                           call, not a pipeline fix.
#   work-order-repaired-rate  more than `pager_repair_rate_percent` of a
#                           day's `selection` events also logged a
#                           `work-order-repaired` (agent-ops#821's own
#                           signature: a work order composed from trimmed
#                           input). owner-only; retire once agent-ops#769's
#                           part (b) lands and agent-ops#1156 removes the
#                           gate this rate reads.
#   blocked-label-orphaned  a live `blocked:needs-refinement`/`blocked`
#                           label with no open block behind it — either
#                           lib/refinement.sh's own `own-label-action`
#                           history shows an `add` with no later `remove`
#                           (`refinement_blocked_label_stale`, pure over
#                           the union log), or a live GitHub read finds one
#                           history cannot prove ours
#                           (`refinement_blocked_label_orphaned`, requirement
#                           38b, agent-ops#816). pipeline-act: the remedy
#                           calls the identical `refinement_label_remove`/
#                           `label_own_action_fields` requirement 38b's own
#                           release path already uses — never a
#                           reimplementation — so a removal that succeeds
#                           clears on the invariant's own next evaluation,
#                           and only a removal that keeps failing stays
#                           filed.
#   claim-unreconciled      an `enabler-examined` event whose `outcome` is
#                           the Enabler's own escalate verdict
#                           (`lib/enabler.sh`'s `outcome="$verdict"`, never
#                           reassigned on that path) in the trailing 24h
#                           with no `escalated` or `tech-debt-filed` event
#                           for the same repo, item
#                           and cycle — agent-ops#815's own signature (#640
#                           sat blocked five days on a claim an
#                           adjudication pass had cancelled) recurring by a
#                           different route (a crash between the two, or an
#                           engagement that never reached its own
#                           reconciliation call). pipeline-act: the remedy
#                           re-checks live and, if still unreconciled,
#                           posts one correction comment naming what could
#                           not be confirmed.
#   escalation-burst        more than `pager_escalation_burst` `escalated`
#                           events fleet-wide in the trailing 24h, or the
#                           same re-flag reason (the triggering
#                           `attempt-failed`'s own `detail`/
#                           `unblock_condition`, fingerprinted with
#                           `escalation_autonomy_decide_reason_key`,
#                           lib/escalation-autonomy.sh — requirement 36d's
#                           own per-reason bound, reused rather than
#                           duplicated) paged the same item twice inside
#                           that same window. owner-only: the evidence
#                           carries the reason histogram.
#   digest-truncated        a repo's most recent `source-state-digest`
#                           event (lib/candidate-gather.sh, logged
#                           alongside `gather_source_state`'s own already-
#                           fetched counts — no extra `gh` call on that
#                           cheap per-cycle path) still claiming `ok: true`
#                           while undercounting a live total this
#                           invariant fetches itself, once per evaluation
#                           rather than once per node per cycle — the
#                           agent-ops#1165 signature (requirement 34i read
#                           absence-from-digest as "closed" and
#                           false-cleared every block past the newest
#                           hundred) recurring. pipeline-act: the remedy
#                           logs a `digest-truncation-veto` for the
#                           affected repo, which `lib/candidate-gather.sh`
#                           checks before trusting that repo's digest —
#                           "refuse to act on absence for that cycle" — then
#                           files, a durable record if it keeps recurring.
#
# Issue #1280 (part 3a of #1126's findings) adds three more — landing and
# approval: the class that lets a pull request sit ready, or a whole
# repository stop landing, with nothing any existing invariant reads
# catching it, because the facts live in the Landing Gate's own refusal path
# and the Approver's own unreviewed-trigger memory rather than a node's
# liveness or the Co-Ordinator's own selection machinery.
#
#   landing-never-armed     a repository configured at merge_autonomy
#                           agent-merges-routine or above with zero
#                           landing-armed events despite landing-refused
#                           activity in the trailing
#                           pager_landing_armed_within_days (default 7)
#                           window. Caught: #718 — agent-ops sat at
#                           agent-merges-routine from 2026-08-18 with 115
#                           landing-refused and zero armings for six days,
#                           because landing_protected_paths_hit's `gh api …
#                           -F` POSTed and 404'd on every call. Configured
#                           level only, never the live effective level (a
#                           per-repository merge-budget-freeze read this
#                           invariant declines to pay for on every
#                           evaluation, the same approximation the
#                           back-pressure card already makes, D18 WI-6) —
#                           and gated on landing-refused activity in the
#                           same window, so a repository with nothing ready
#                           to land never fires. pipeline-act: files
#                           tech-debt against lib/landing.sh's refusal path,
#                           with the window's own refusal-class histogram as
#                           evidence.
#   landing-refused-unknown  landing-refused events of class `unknown`
#                           (lib/landing.sh's own `unknown:<reason>`
#                           vocabulary — landing_eligible/landing_protected_
#                           path_controls_ok's fail-closed answer when a
#                           live GitHub read could not even be attempted,
#                           never a deterministic ineligible) make up at
#                           least half of a trailing-24h window's
#                           landing-refused events, with at least five.
#                           Caught: the same #718 incident (72 of 115). 5 and
#                           one-half are fixed, un-schema-backed constants —
#                           lib/pager-invariants.sh's own review-pipeline-
#                           failing precedent, this class not yet having seen
#                           a second incident to tune them against.
#                           pipeline-act: files tech-debt.
#   pr-unreviewed           a ready, non-draft, pr_label pull request with no
#                           standing review at all (GitHub's own
#                           reviewDecision, read once per candidate
#                           repository's own `gh pr list` — a superset of
#                           "no standing *App* review" specific enough in
#                           practice, since a third party reviewing an
#                           autonomous pipeline's own draft ahead of the
#                           Approver is not the ordinary case this invariant
#                           needs to rule out), no approver-verdict, no
#                           warning naming it and no engagement that ever
#                           reached a verdict — never merely stale, the
#                           total silence (or never-finished attempt) that
#                           is requirement 46's own unreviewed trigger (#890)
#                           never having run for this pull request even
#                           once, or never having finished when it did, and
#                           still true once
#                           this invariant's own remedy has logged an
#                           approver-unreviewed-engaged event for the pull
#                           request: that event is the remedy's own write
#                           (`result: "unavailable-no-engage"`), never a
#                           real review, so it does not disqualify the
#                           candidate (#1351). An approver-unreviewed-engaged
#                           event still disqualifies when it is a real
#                           engagement that reached a verdict (`result:
#                           "posted"` or `"unposted"`) — the same split
#                           agent-ops#988's own restale-sweep guard
#                           (lib/approver.sh:2146) uses to stop re-engaging a
#                           pull request whose verdict could not be posted,
#                           so this invariant never re-admits a candidate
#                           that guard is deliberately holding. Caught: PR #1059,
#                           stranded when the kill-switch read failed closed
#                           with no log line (#1081) — exactly the silent
#                           skip this invariant is built to notice from
#                           outside the sweep that skipped. createdAt older
#                           than approver_unreviewed_engage_after_hours,
#                           requirement 46's own cutoff, reused rather than
#                           duplicated. pipeline-act: the remedy logs the
#                           identical approver-unreviewed-engaged event
#                           requirement 46's own sweep would (`result:
#                           "unavailable-no-engage"`, truthful — this
#                           framework has no clone or model credential to
#                           even attempt a real engagement) for every
#                           candidate found — which starts
#                           the escalate clock `_approver_restale_sweep_repo`
#                           reads (`approver_unreviewed_prior_engagement`)
#                           for a pull request that clock had never started
#                           for at all, so the very next ordinary sweep (any
#                           node, its own next cycle) either posts a real
#                           review or — once
#                           approver_restale_escalate_after_hours passes from
#                           this logged engagement — escalates to
#                           enabler_assignee itself. "Enqueue the
#                           re-engagement, and file if a second window
#                           passes" (the issue's own remedy text): the
#                           logged engagement is the enqueue, the ordinary
#                           sweep's own escalation is the second window, and
#                           this invariant's own pw::pager issue, filed
#                           alongside on the ordinary hysteresis terms every
#                           pipeline-act remedy files under, is never the
#                           only place this is visible.
#   approver-liveness-stale issue #3138 rule 5: a ready, non-draft, pr_label
#                           pull request whose own most recent Approver
#                           engagement (approver-verdict,
#                           approver-unreviewed-engaged or
#                           approver-restale-unposted-engaged, for its own
#                           pr_url) is older than
#                           approver_liveness_stale_days, *while* at least
#                           one of those same event types has landed for a
#                           *different* pr_url inside that same window —
#                           proof the Approver mechanism is alive, so this
#                           pull request's own staleness is not merely "the
#                           whole fleet is down" (already this invariant's
#                           own reason never to fire: no proof of liveness
#                           elsewhere, no page). Complementary to
#                           pr-unreviewed immediately above, never
#                           overlapping with it: a pull request with no
#                           engagement at all is pr-unreviewed's own #1081
#                           signature, not this one, which requires a prior
#                           touch to have gone stale. Caught (replayed):
#                           agent-ops#3137/#3034's own six pull requests
#                           (#2979, #2980, #2981, #2982, #2985, #3016),
#                           stuck re-escalating every cycle on
#                           `first_engaged_at` from 2026-11-19 while
#                           pr-unreviewed's own old `approver-unreviewed-
#                           engaged` event kept it from ever firing.
#                           pipeline-act: the remedy logs the same
#                           synthetic approver-unreviewed-engaged event
#                           pr-unreviewed's own remedy does, restarting the
#                           per-pull-request clock the ordinary sweep reads.
#
# All four read the union log and the forge alone — never a clone, never a
# host — on the compatibility the issue's own acceptance names for the
# orchestrated-container target.
#
# Sourced after lib/pager.sh; registration itself is a separate call
# (`pager_register_builtin_invariants`), not top-level code, so a test can
# source this file and register only what it means to exercise.

# --- Shared row predicates ---------------------------------------------------
#
# Two different questions get asked of a fleet row, and this file spelled both
# of them `.stale | not` until agent-ops#1686:
#
#   live       the node is publishing — its heartbeat is fresh. The question
#              every invariant over a *published* fact wants: verdict-
#              unanimous's stage_health and doctor verdicts, updater-stuck's
#              own streak. Those are collected on every node whatever its
#              role, so a standby's answer counts exactly as much as an
#              active node's.
#   cycling    the node is one the fleet expects to be *running cycles*: live,
#              and its published role is not a standby's. The question every
#              invariant over the union log's record of cycles wants —
#              firing-missed, idle-with-demand — because requirement 2.4
#              stops a standby's tick before the log, so its newest cycle
#              event is whatever it left behind before it was demoted and
#              only ever grows older.
#
# `PAGER_JQ_ROW_PREDICATES` is prepended to the jq programs that need the
# second, so one definition serves them both rather than a copy each. The
# dashboard's own reading (`dashboard/index.html`, `n.role === "active" &&
# !n.stale`) is a third, in another language; what keeps the two honest is
# that scripts/state-sync.sh and scripts/publish-dashboard.sh now publish the
# role already normalised, so a strict comparison is a sound one.
#
# The role is compared normalised here too — lowercased, whitespace stripped,
# lib/role.sh's own rule — because requirement 2.4's guard compares that way:
# `AGENT_OPS_ROLE=Active` runs unattended cycles, so it must not read as a
# standby here. A node running an image older than that normalisation can
# still publish a raw `Active`, and this is what covers it.
#
# A row whose role is absent or `unknown` counts as cycling. The exemption
# needs positive evidence that a node is standing by; no evidence means what
# it meant before agent-ops#1686 was fixed — judge the node on its cycles.
# `unknown` is what publish-dashboard.sh writes for a peer whose heartbeat
# carries no role at all, and what both publishers write for a process that
# was handed no role; neither is a node saying it is a standby.
PAGER_JQ_ROW_PREDICATES='
def pager_role_normalised: (.role // "" | ascii_downcase | gsub("\\s"; ""));
def pager_row_live: (.stale | not);
def pager_row_cycling:
  pager_row_live
  and (pager_role_normalised | . == "active" or . == "" or . == "unknown");
'

# pager_eval_verdict_unanimous FLEET_NODES_JSON UNION_LOG_FILE
# Fires when every *live* node (`pager_row_live`; fewer than two live nodes
# can never be "unanimous" about anything) reports the identical failing
# verdict at once — the #1071 signature: all four nodes read `updater stuck`
# because the *reader's* rule was wrong, not because every node had
# independently failed the same way at the same instant.
#
# Live, not cycling: stage_health, updater and doctor verdicts are collected
# on a standby exactly as they are on an active node, so a standby's
# agreement is evidence like any other. `$active` below is this invariant's
# own older word for the same test, kept because its evidence line uses it.
#
# Checks, in order,
# the first hit wins: a stage_health stage failing on every active node, the
# updater stuck on every active node, the doctor verdict `fail` on every
# active node.
#
# The doctor branch also names the checks (agent-ops#1397): the `fails`
# entries common to *every* active node, at most two of them, from the
# bounded array scripts/state-sync.sh folds into each heartbeat. The
# intersection is the right set for a unanimity invariant — what all of them
# say is what the suspect reader said — and it is what turns this evidence
# from "every node's doctor is unhappy" into the name of the check to go and
# read, which #1398 could not do and cost a hand search of four nodes.
# Absent (an older peer, still publishing `{timestamp, verdict}` alone) or
# disjoint (nodes failing genuinely different checks) both yield no clause
# rather than a wrong one, and the `stage_health`/`updater` branches, which
# carry no `detail`, keep their evidence byte-identical.
pager_eval_verdict_unanimous() {
  local fleet_nodes_json="$1"
  jq -c -n --argjson nodes "$fleet_nodes_json" "$PAGER_JQ_ROW_PREDICATES"'
    ($nodes | map(select(pager_row_live))) as $active
    | if ($active | length) < 2 then {firing: false}
      else
        ( [$active[] | (.stage_health.stages // {}) | keys[]] | unique ) as $stages
        | ( [ $stages[] as $s
              | ($active | map(.stage_health.stages[$s].verdict? // null)) as $verdicts
              | select(($verdicts | length) == ($active | length))
              | select(all($verdicts[]; . == "failing"))
              | {kind: "stage_health[\($s)]", nodes: [$active[].node]}
            ] | first) as $stage_hit
        | ( if ($active | all(.updater.status? == "stuck"))
            then {kind: "updater.status=stuck", nodes: [$active[].node]} else null end ) as $updater_hit
        | ( if ($active | all(.doctor.verdict? == "fail"))
            then {kind: "doctor.verdict=fail", nodes: [$active[].node],
                  detail: ( [$active[] | (.doctor.fails // [])]
                            | if (length > 0) and (all(.[]; length > 0))
                              then reduce .[1:][] as $f (.[0]; . - (. - $f))
                              else [] end
                            | .[0:2] )}
            else null end ) as $doctor_hit
        | ($stage_hit // $updater_hit // $doctor_hit) as $hit
        | if $hit == null then {firing: false}
          else
            ( ($hit.detail // [])
              | if length == 0 then ""
                else " — failing on every one of them: " + (map("“\(.)”") | join("; "))
                end ) as $detail
            | {firing: true,
               evidence: "\($hit.kind) on every active node (\($hit.nodes | join(", ")))\($detail) — the #1071 signature: a uniform fleet-wide failure is almost always the reader being wrong, not every node failing alike at once"}
          end
      end
  ' 2>/dev/null || printf '{"firing":false}'
}

# pager_remedy_verdict_unanimous KEY EVIDENCE
# Pipeline act: files a `pw::type:tech-debt` issue against the reader — this
# pipeline's own repository, since the code that computed the uniform verdict
# (lib/stage-health.sh, lib/updater-health.sh, scripts/doctor.sh) lives here,
# never in a target repo. Reads PAGER_REMEDY_REPO, set by lib/pager.sh's own
# pager_file immediately before calling this.
pager_remedy_verdict_unanimous() {
  local key="$1" evidence="$2" repo="${PAGER_REMEDY_REPO:-}"
  [[ -n "$repo" ]] || { printf 'no pager_repo configured — could not file the tech-debt issue'; return 1; }
  local item="pager-reader:$key" body_file created number
  body_file="$(mktemp)"
  {
    printf 'A fleet-wide invariant fired: every active node reported the same failing verdict at once.\n\n'
    printf '%s\n\n' "$evidence"
    printf 'This is the #1071 signature — a uniform failure across the whole fleet is almost always the *reader* (a bad rule, a bad threshold) rather than every node independently failing the same way at the same instant. Find and fix the rule the evidence above names.\n\n'
    printf -- '---\nFiled automatically by lib/pager.sh (issue #1278).\nref: %s\n' "$item"
  } > "$body_file"
  # No ENSURE_ROLE (lib/pager.sh's 7th parameter): `pw::type:tech-debt` lives
  # in the `target` catalogue, and ensuring that whole role here would mint a
  # dozen unrelated pipeline labels (`refined`, `complexity:*`, `blocked`, …)
  # in a repository that is only ever the *reader's* — often, but not
  # necessarily, also a target repo. The retry-without-label path is the
  # safety net instead: unlike `pw::pager`, nothing later finds this issue by
  # its label — the tech-debt register is the human's own filter, and this
  # function's dedup narrows on the body's `ref:` line regardless.
  if created="$(_pager_create_issue "$repo" "$item" "pw::type:tech-debt" \
        "Pager: $key fired ($evidence)" "$body_file" "")" && [[ -n "$created" ]]; then
    number="${created%%$'\t'*}"
    rm -f "$body_file"
    printf 'filed %s#%s (pw::type:tech-debt)' "$repo" "$number"
    return 0
  fi
  rm -f "$body_file"
  return 1
}

# pager_eval_viewer_probe_unanimous FLEET_NODES_JSON UNION_LOG_FILE
# The #1071 signature again, this time for the viewer-vantage probe
# (docs/reference/host-facts-schema.md's `viewer_probe`) rather than for a
# stage_health/updater/doctor verdict: issues #2779/#2528 both describe every
# node's probe of every target failing identically for weeks with nothing
# paging on it, because nothing compared one node's "every target is down"
# against its peers'.
#
# Reads fleet_nodes_json alone, like `pager_eval_verdict_unanimous` itself.
# A fleet row's host-facts record sits under the row's own `host` key
# (scripts/publish-dashboard.sh), and `viewer_probe` is a top-level sibling
# field of that record (sibling to the record's own, differently-shaped
# `host` sub-object of disk/mem facts) — so the field this invariant reads is
# `.host.viewer_probe`, never the bare `.viewer_probe` this invariant's own
# issue text abbreviates it as.
#
# Fires iff every live node (`pager_row_live`; fewer than two live nodes can
# never be unanimous, same floor as verdict-unanimous) has a non-null,
# non-empty `viewer_probe` object whose every entry reads `.ok == false`. A
# node whose `.host` is null (the collector hasn't run, or hasn't replicated
# here yet) or whose `viewer_probe` object is empty does not count as "all
# failing" by vacuous truth — exactly as `pager_eval_verdict_unanimous`
# treats an absent `.doctor`/`.stage_health` as no evidence rather than as a
# hit, a node with no viewer_probe data simply fails this node's own
# all-false test, which is enough to keep the fleet-wide `all` from firing
# without singling that node out as a special case.
pager_eval_viewer_probe_unanimous() {
  local fleet_nodes_json="$1"
  jq -c -n --argjson nodes "$fleet_nodes_json" "$PAGER_JQ_ROW_PREDICATES"'
    ($nodes | map(select(pager_row_live))) as $active
    | if ($active | length) < 2 then {firing: false}
      else
        ( $active | map(
            (.host.viewer_probe // {}) as $vp
            | ($vp | length) > 0 and ($vp | all(.[]; .ok == false))
          ) ) as $node_all_failing
        | if ($node_all_failing | length > 0 and all(.[]; . == true))
          then {firing: true,
                evidence: "viewer_probe.ok=false on every target probed by every active node (\($active | map(.node) | join(", "))) — the #1071 signature: a uniform fleet-wide failure is almost always the reader being wrong, not every node failing alike at once"}
          else {firing: false}
          end
      end
  ' 2>/dev/null || printf '{"firing":false}'
}

# _pager_open_page_issues -> number\turl\tbody(TSV, newlines squashed to spaces)
# per open issue carrying PAGER_EVAL_ESCALATION_LABEL or pw::pager in
# PAGER_EVAL_REPO. Shared by the eval and remedy functions below so both walk
# the identical listing rather than risking two reads disagreeing.
#
# One listing per label, merged and deduped on the issue number, because the
# relation wanted here is a union and `gh issue list`'s own is an
# intersection: `--label "a,b"` splits on the comma and filters for issues
# carrying *every* name given. No page ever carries both of these labels — an
# Enabler escalation is not a pager page and vice versa — so a single
# comma-joined listing is empty in every real case, which would leave this
# invariant permanently `firing: false`.
#
# `--limit 200` rather than `gh`'s undeclared default of 30, on
# lib/tech-debt-file.sh's own TECHDEBT_DEDUP_LIST_LIMIT reasoning: a
# truncated listing is indistinguishable from a complete one, and the
# listing is newest-first, so the page most likely to have outlived its item
# is exactly the oldest one the cap would hide.
_pager_open_page_issues() {
  local repo="${PAGER_EVAL_REPO:-}" label="${PAGER_EVAL_ESCALATION_LABEL:-enabler-escalation}" gh l
  [[ -n "$repo" ]] || return 0
  gh="${PAGER_GH:-gh}"
  { for l in "$label" "pw::pager"; do
      [[ -n "$l" ]] || continue
      "$gh" issue list -R "$repo" --label "$l" --state open --limit 200 \
        --json number,url,body 2>/dev/null
    done
  } | jq -sr 'add // [] | unique_by(.number) | .[]
              | [.number, .url, (.body // "" | gsub("\n"; " "))] | @tsv' 2>/dev/null
}

# _pager_outlived_ref BODY -> "kind\treference" (kind: pr|issue) for the
# page's own item. Every Enabler escalation's body carries a footer line —
# `Item: `<ref>` · repo `<slug>`` (prompts/enabler.md) — naming the item the
# page is about, and that footer is read first: when present, it settles
# kind and reference on its own, regardless of what other `/pull/` or
# `/issues/` URLs the body's own prose also links. Without this, a page
# whose body merely cites, in passing, the pull request that surfaced it
# was read as being *about* that pull request and retired the moment it
# merged (agent-ops#2482: agent-ops#2452 was closed as outlived 28 minutes
# after filing, on exactly this confusion, while its own item — #2441 —
# was still open).
#
# Only a page with no such footer falls back to scanning the body for the
# first URL — issue URLs checked before pull-request ones, so a prose
# mention of a pull request still cannot outrank a real issue link.
_pager_outlived_ref() {
  local body="$1" item repo kind ref
  if [[ "$body" =~ Item:\ \`([^\`]+)\`[[:space:]]+·[[:space:]]+repo[[:space:]]+\`([^\`]+)\` ]]; then
    item="${BASH_REMATCH[1]}" repo="${BASH_REMATCH[2]}"
    if [[ "$item" =~ ^[0-9]+$ && -n "$repo" ]]; then
      kind="$(_pager_footer_item_kind "$repo" "$item")"
      if [[ "$kind" == "pr" ]]; then
        printf 'pr\thttps://github.com/%s/pull/%s' "$repo" "$item"
      else
        printf 'issue\thttps://github.com/%s/issues/%s' "$repo" "$item"
      fi
      return 0
    fi
  fi
  ref="$(grep -oE 'https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/issues/[0-9]+' <<<"$body" | head -n1)"
  if [[ -n "$ref" ]]; then printf 'issue\t%s' "$ref"; return 0; fi
  ref="$(grep -oE 'https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/pull/[0-9]+' <<<"$body" | head -n1)"
  [[ -n "$ref" ]] && printf 'pr\t%s' "$ref"
  return 0
}

# _pager_footer_item_kind REPO NUM -> "pr" or "issue", read from the shared
# issues/pulls numbering space's own REST "pull_request" signal
# (lib/issue-prefetch.sh's `issue_deterministic_ok` reads the identical key
# the other way round, to exclude a pull request from an issue listing). A
# lookup that fails — network, scope, a deleted item — defaults to "issue":
# the resulting `gh issue view` call on an actual pull-request number fails
# closed with no state, never a false "outlived" (the same fail-safe
# direction `lib/issue-prefetch.sh`'s own `issue_blocked_by_ref` takes).
_pager_footer_item_kind() {
  local repo="$1" num="$2" kind
  kind="$("${PAGER_GH:-gh}" api "repos/$repo/issues/$num" \
    --jq 'if has("pull_request") then "pr" else "issue" end' 2>/dev/null)"
  [[ "$kind" == "pr" ]] && printf 'pr' || printf 'issue'
}

# _pager_page_key BODY -> the pager invariant key an open `pw::pager` page's
# own `ref: pager:<key>` footer line names (pager_file's own format, lib/
# pager.sh), or empty for a page that carries no such line — an Enabler
# escalation page's own footer (`Item: `<ref>` · repo `<slug>``) names an
# item, not an invariant key, and has none.
_pager_page_key() {
  local body="$1"
  [[ "$body" =~ ref:\ pager:([A-Za-z0-9-]+) ]] && printf '%s' "${BASH_REMATCH[1]}"
  return 0
}

# pager_eval_page_outlived_item FLEET_NODES_JSON UNION_LOG_FILE
# Fires when any open enabler-escalation/pw::pager page is outlived for
# either of two reasons:
#
#   - the page's own item — the PR or issue its body links — has already
#     gone terminal (merged, closed). Deliberately not a pure union-log
#     reader: an issue's live GitHub state is the fact in question, so this
#     reads PAGER_EVAL_REPO/PAGER_EVAL_ESCALATION_LABEL/PAGER_GH directly
#     (lib/pager.sh's documented exception).
#   - the page's own `ref: pager:<key>` footer names a key that no longer
#     exists in the current invariant registry (`pager_registered_keys`,
#     lib/pager.sh) and is not one of `pager_direct_keys`'s own
#     directly-driven keys either — a key renamed or retired out from under
#     an open page, which `lib/pager.sh`'s key-equality clear logic can
#     never match with a `pager-cleared` event again (agent-ops#2575:
#     `fit-ladder-pinned` was renamed to `coordinator-fit-ladder-pinned`,
#     leaving #2372 permanently un-clearable). A directly-driven key
#     (`pager-eval-frozen`) never sits in `PAGER_KEYS` by design — it is
#     filed from inside the one branch of `pager_evaluate` that skips that
#     loop entirely — so without this second list its own page reads
#     identically to a genuinely orphaned one and is retired within one
#     evaluation pass of ever being filed (agent-ops#2918). Checked first
#     and exclusively — a page filed under a dead key is retired on that
#     basis alone, without also running the item-concluded check below,
#     since the two are independent reasons and an orphaned-key page is
#     outlived regardless of what its own item did.
pager_eval_page_outlived_item() {
  local n _url body kind ref state key registered_keys outlived=() orphaned=()
  registered_keys="$(pager_registered_keys; pager_direct_keys)"
  while IFS=$'\t' read -r n _url body; do
    [[ -n "$n" ]] || continue
    key="$(_pager_page_key "$body")"
    if [[ -n "$key" ]] && ! grep -qxF "$key" <<<"$registered_keys"; then
      orphaned+=("#$n")
      continue
    fi
    IFS=$'\t' read -r kind ref <<<"$(_pager_outlived_ref "$body")"
    [[ -n "$ref" ]] || continue
    if [[ "$kind" == "pr" ]]; then
      state="$("${PAGER_GH:-gh}" pr view "$ref" --json state --jq '.state' 2>/dev/null)"
      [[ "$state" == "MERGED" || "$state" == "CLOSED" ]] && outlived+=("#$n")
    else
      state="$("${PAGER_GH:-gh}" issue view "$ref" --json state --jq '.state' 2>/dev/null)"
      [[ "$state" == "CLOSED" ]] && outlived+=("#$n")
    fi
  done < <(_pager_open_page_issues)
  if (( ${#outlived[@]} == 0 && ${#orphaned[@]} == 0 )); then
    printf '{"firing":false}'
    return 0
  fi
  local evidence="" joined
  if (( ${#outlived[@]} > 0 )); then
    joined="$(IFS=', '; printf '%s' "${outlived[*]}")"
    evidence="${#outlived[@]} page(s) whose own item already concluded: $joined"
  fi
  if (( ${#orphaned[@]} > 0 )); then
    joined="$(IFS=', '; printf '%s' "${orphaned[*]}")"
    [[ -n "$evidence" ]] && evidence+="; "
    evidence+="${#orphaned[@]} page(s) filed under a key no longer registered: $joined"
  fi
  jq -c -n --arg ev "$evidence" '{firing: true, evidence: $ev}'
}

# pager_remedy_page_outlived_item KEY EVIDENCE
# Pipeline act: close every outlived page found — the generalisation of
# #1215's approver_escalation_retire from the adjudication page to every
# page this framework or the Enabler files. Re-walks the listing (one more
# `gh issue list`) rather than parsing EVIDENCE's own prose, so a wording
# change to the evidence string can never desync the two. A page whose own
# `ref: pager:<key>` footer names a key neither in `pager_registered_keys`
# nor in `pager_direct_keys` (lib/pager.sh) is closed on that basis alone
# (agent-ops#2575), with a comment naming the dead key rather than an item
# state; every other page — including one filed under a directly-driven key
# such as `pager-eval-frozen`, which is never in `PAGER_KEYS` by design
# (agent-ops#2918) — is checked the original way, against its own item's
# live GitHub state.
pager_remedy_page_outlived_item() {
  local n _url body kind ref state key registered_keys closed=0 comment gh
  gh="${PAGER_GH:-gh}"
  registered_keys="$(pager_registered_keys; pager_direct_keys)"
  while IFS=$'\t' read -r n _url body; do
    [[ -n "$n" ]] || continue
    key="$(_pager_page_key "$body")"
    if [[ -n "$key" ]] && ! grep -qxF "$key" <<<"$registered_keys"; then
      comment="This page was filed under the invariant key \`$key\`, which no longer exists in the current invariant registry. Retiring — a renamed or retired invariant can never fire this page's own clearing event.

---
Retired automatically by lib/pager.sh (issue #1278)."
      "$gh" issue close "$n" -R "${PAGER_EVAL_REPO:-}" --comment "$comment" >/dev/null 2>&1 \
        && closed=$(( closed + 1 ))
      continue
    fi
    IFS=$'\t' read -r kind ref <<<"$(_pager_outlived_ref "$body")"
    [[ -n "$ref" ]] || continue
    if [[ "$kind" == "pr" ]]; then
      state="$("$gh" pr view "$ref" --json state --jq '.state' 2>/dev/null)"
      [[ "$state" == "MERGED" || "$state" == "CLOSED" ]] || continue
    else
      state="$("$gh" issue view "$ref" --json state --jq '.state' 2>/dev/null)"
      [[ "$state" == "CLOSED" ]] || continue
    fi
    comment="This page's own item ($ref) is $state. Retiring — the item this page was raised for has already concluded.

---
Retired automatically by lib/pager.sh (issue #1278)."
    "$gh" issue close "$n" -R "${PAGER_EVAL_REPO:-}" --comment "$comment" >/dev/null 2>&1 \
      && closed=$(( closed + 1 ))
  done < <(_pager_open_page_issues)
  printf 'closed %d outlived page(s)' "$closed"
  return 0
}

# --- agent-ops#1282: fleet liveness from a peer's vantage --------------------

# pager_eval_firing_missed FLEET_NODES_JSON UNION_LOG_FILE
# Fires when an *active* node's newest evidence of its scheduler firing — a
# `cycle-start` or a `cycle-skipped` (agent-cycle.sh's own `acquire_lock`
# logs `cycle-skipped` only when it found the lock held by another live
# pid, which is proof the scheduler ticked on schedule and deferred
# correctly, not proof of anything missing) — is older than 2×
# PAGER_EVAL_CYCLE_INTERVAL_MINUTES while it holds no lock — the signature
# of supercronic dropping a firing outright (agent-ops#1287 records the gap
# from the inside: no `cycle-start`, no `cycle-skipped`, nothing in
# `log.jsonl` at all) as distinct from a cycle that is simply still running,
# or a long cycle whose scheduler keeps ticking (and skipping) around it.
#
# The nodes judged are the *cycling* ones — `pager_row_cycling` above, a
# fresh heartbeat and a published role that is not a standby's — not the
# merely live ones, which is what this read until agent-ops#1686. A standby
# is exempt outright rather than given a wider window, because requirement
# 2.4 stops its tick before the lock, the log and the cycle directory: it
# writes neither a `cycle-start` nor a `cycle-skipped`, so the newest cycle
# event the union log holds for it is whatever it left behind before it was
# demoted, and that age only grows. Any finite multiple of the interval
# therefore pages on a perfectly healthy standby in the end — ockham-2 sat
# at 7,970 minutes when #1768 fired, against the 150 minutes a 10× window
# would have allowed it.
#
# What the exemption costs, stated because the alternative was weighed and
# not taken: a standby whose scheduler has quietly stopped is invisible
# here until it is promoted. node-stale is not the detector for it —
# that reads the heartbeat, which state-sync.sh pushes from its own crontab
# line, so a node that has lost its `agent-cycle.sh` line alone (agent-
# ops#1287's own signature) keeps publishing and looks healthy. Closing
# that gap means giving a standby tick one trace to be judged by rather
# than widening a window that measures nothing, which moves requirement
# 2.4's own ordering; it is filed as agent-ops#1788.
#
# Promotion is the edge a published role alone cannot see. The moment a
# node's role turns `active` its newest cycle event is as old as its
# demotion, so this invariant fires at once — correctly, in that the node
# is not cycling, and uselessly, because its first tick has not come round
# yet. Nothing is *filed* on that: `pager_register_builtin_invariants`
# registers this key with a filing window of one whole scheduling interval
# plus a margin for replication (`MIN_FIRING_MINUTES_OVERRIDE`,
# lib/pager.sh), so the promoted node's first `cycle-start` clears the
# candidate before any page is written, while a node that really is
# dropping firings stays firing across the window and is filed exactly as
# it always was.
#
# Demotion, symmetrically, clears an open page: an operator who demotes a
# broken node to stop the noise gets its page closed as cleared rather than
# left open, because the fleet has stopped expecting cycles from it. The
# evidence stays in the closed issue, and agent-ops#1788 is what would let
# the fault keep being noticed after the demotion.
# `lock.json` itself is never published (scripts/state-sync.sh excludes
# it), so "holds no lock" is derived purely from the union log: grouping a
# node's own cycle-start/cycle-end/cycle-skipped events by the `cycle` id
# they share, any group whose `cycle-start` has no matching `cycle-end` is
# evidence the lock is held — whatever the node's newest *event* happens to
# be, so a chained continuation's own start/skip/end becoming the node's
# newest events never hides an older cycle that still holds the lock (agent-
# ops#1412: a second cycle chaining in while a first one is still running
# writes exactly that shape, and the first cycle's own unmatched
# `cycle-start` is what proves the lock is still held once the newest-event
# reading is dropped). A lock-contention `cycle-skipped` — one whose own
# `detail` names a pid holding the lock (`acquire_lock`'s own log format) —
# is not lock evidence: its own holder logs a `cycle-start` first, so while
# that start is unmatched the skip changes nothing, and once the holder has
# ended the skip only claims a lock nobody holds — in every band the clause
# could apply it was either redundant or actively suppressive, delaying a
# genuine missed-firing page by up to `lock_stale_sec` (agent-ops#2441). That
# same `detail` test still excludes a lock-contention tick from the
# cycle-duration histogram below, which is a separate question from whether
# the lock is held. Unmatched-start evidence is trusted only while it is
# younger than `lock_stale_sec` below (four hours by default, the same default
# `lock_stale_after` documents elsewhere for how long a legitimate cycle may
# hold the lock): a container recreation leaves its last `cycle-start`
# permanently unmatched, and nothing will ever write that cycle an end, so
# trusting an unmatched start indefinitely would read a stale orphan as a
# lock held forever and silence a genuine missed firing on exactly the node
# this invariant exists to catch (agent-ops#1412's own 2026-10-15 follow-up,
# which found such an orphan on three fleet nodes). Staleness itself
# is measured from the newer of the node's last `cycle-start` and last
# `cycle-skipped` — not from `cycle-start` alone — so a cycle that outlasts
# 2× the interval while its scheduler keeps ticking (and correctly skipping,
# because the earlier cycle still holds the lock) never crosses the age
# threshold either; only silence on both counts does. Evidence embeds each
# firing node's age and its own recent cycle-duration histogram (up to the
# last 5 completed cycles, matched by the `cycle` id every cycle-start/
# cycle-end pair shares, excluding any cycle whose own group also carries a
# lock-contention `cycle-skipped` — one whose `detail` names the pid holding
# the lock: such a tick's start/skip/end triple completes in about a second,
# and counting it alongside real cycles would read as a run of near-zero-
# minute entries — the all-zero histogram agent-ops#1412 found paging two
# mid-cycle nodes on 2026-10-15. The narrower `detail` test, rather than
# "any `cycle-skipped` in the group", is what keeps the real long cycles in:
# requirement 11a's overrun-slot skips (`reason: "overlap"`, agent-ops#1287)
# are logged by the long cycle itself, before its own `cycle-end` and so
# under its own `cycle` id, which means a group-wide exclusion would drop
# every cycle that outran a schedule slot — precisely the durations this
# histogram exists to show) — "file, with the
# node's cycle-duration histogram" (#1282's own acceptance). A firing node
# whose own last `cycle-start` is unmatched but too old to trust (past the
# bound above) has that attempt's own age named in the evidence alongside
# the histogram, rather than silently dropped.
pager_eval_firing_missed() {
  local fleet_nodes_json="$1" union_log_file="$2"
  local interval_min="${PAGER_EVAL_CYCLE_INTERVAL_MINUTES:-}"
  [[ "$interval_min" =~ ^[0-9]+([.][0-9]+)?$ ]] || { printf '{"firing":false}'; return 0; }
  [[ -f "$union_log_file" ]] || { printf '{"firing":false}'; return 0; }
  # Override, for tests only: production never sets this, so every real
  # evaluation uses the four-hour default the header above documents.
  local lock_stale_sec="${PAGER_EVAL_LOCK_STALE_AFTER_SECONDS:-}"
  [[ "$lock_stale_sec" =~ ^[0-9]+$ ]] || lock_stale_sec=14400
  jq -c -R -n --argjson nodes "$fleet_nodes_json" --argjson interval "$interval_min" \
    --argjson now "$(date -u +%s)" --argjson lock_stale_sec "$lock_stale_sec" \
    "$PAGER_JQ_ROW_PREDICATES"'
    ($nodes | map(select(pager_row_cycling)) | map(.node)) as $active
    | [ inputs | select(length > 0) | (fromjson? // empty)
        | select(.event == "cycle-start" or .event == "cycle-end" or .event == "cycle-skipped")
        | select((.node // "") as $n | $active | index($n) != null) ] as $events
    | ( [ $active[] as $n
          | ($events | map(select(.node == $n)) | sort_by(.ts)) as $node_events
          | ($node_events | map(select(.event == "cycle-start"))) as $starts
          | if ($starts | length) == 0 then empty
            else
              ($node_events | map(select(.event == "cycle-start" or .event == "cycle-skipped"))
                 | last) as $last_activity
              | ($last_activity.ts | fromdateiso8601) as $start_epoch
              | (($now - $start_epoch) / 60) as $age_min
              | ($node_events | map(select(.event == "cycle-end")) | map(.cycle)) as $ended_cycles
              | ($starts | map(select((.cycle as $c | $ended_cycles | index($c)) | not))) as $unmatched_starts
              | ( [ $unmatched_starts[].ts ] | map($now - (. | fromdateiso8601)) ) as $lock_evidence_ages
              | ( ($lock_evidence_ages | length) > 0
                  and ($lock_evidence_ages | min) < $lock_stale_sec ) as $lock_held
              | if ($lock_held | not) and ($age_min > (2 * $interval)) then
                  ( ($node_events | group_by(.cycle)
                     | map(select((map(.event) | index("cycle-start"))
                                  and (map(.event) | index("cycle-end"))
                                  and ((map(select(.event == "cycle-skipped"
                                                   and ((.detail // "")
                                                        | test("^lock held by pid [0-9]+"))))
                                        | length) == 0)))
                     | map({s: (map(select(.event == "cycle-start")) | .[0].ts),
                            e: (map(select(.event == "cycle-end")) | .[0].ts)})
                     | map((((.e | fromdateiso8601) - (.s | fromdateiso8601)) / 60) | floor)
                     | .[-5:]) as $durations
                  | ( $unmatched_starts | sort_by(.ts) | last ) as $stuck_start
                  | ( if $stuck_start == null then null
                      else (($now - ($stuck_start.ts | fromdateiso8601)) / 60 | floor) end
                    ) as $running_age_min
                  | {node: $n, age_min: ($age_min | floor), durations: $durations,
                     running_age_min: $running_age_min} )
                else empty end
            end
        ] ) as $hits
    | if ($hits | length) == 0 then {firing: false}
      else {firing: true, nodes: ($hits | map(.node)),
            evidence: ("newest cycle-start or cycle-skipped older than 2× schedule.cycle_interval_minutes ("
              + ($interval | tostring) + "m) while the heartbeat is fresh and no lock is held, on "
              + (($hits | map("\(.node) (\(.age_min)m since last cycle-start/cycle-skipped; "
                  + (if .running_age_min != null then
                       "an unmatched cycle-start left running \(.running_age_min)m with no cycle-end logged; "
                     else "" end)
                  + "recent cycle durations in minutes: "
                  + (if (.durations | length) == 0 then "none recorded"
                     else (.durations | map(tostring) | join(", ")) end) + ")")) | join("; ")))}
      end
  ' < "$union_log_file" 2>/dev/null || printf '{"firing":false}'
}

# pager_eval_node_stale FLEET_NODES_JSON UNION_LOG_FILE
# Fires when any node's `heartbeat_age_s` (lib/fleet.sh's
# `fleet_publication_status`, already carried by every row, self included —
# requirement 2.5) exceeds 2× PAGER_EVAL_NODE_STALE_AFTER_MINUTES: past the
# dashboard's own `.stale` badge (1×) and into "the 2026-08-08 both-laptop-
# nodes signature", four days nobody was looking at a page nobody had.
# Files only after `pager_stale_file_after_minutes`
# (`pager_register_builtin_invariants`'s own registration below), a per-key
# override of the framework's ordinary `pager_min_firing_minutes` hysteresis.
pager_eval_node_stale() {
  local fleet_nodes_json="$1" _union_log_file="$2"
  local threshold_min="${PAGER_EVAL_NODE_STALE_AFTER_MINUTES:-}"
  [[ "$threshold_min" =~ ^[0-9]+([.][0-9]+)?$ ]] || { printf '{"firing":false}'; return 0; }
  jq -c -n --argjson nodes "$fleet_nodes_json" --argjson threshold_min "$threshold_min" '
    (2 * $threshold_min * 60) as $threshold_s
    | ($nodes | map(select((.heartbeat_age_s // 0) > $threshold_s))) as $hits
    | if ($hits | length) == 0 then {firing: false}
      else {firing: true, nodes: ($hits | map(.node)),
            evidence: ("publication age past 2× node_stale_after_minutes on "
              + (($hits | map("\(.node) (\((( .heartbeat_age_s // 0) / 60) | floor)m)"))
                 | join(", ")))}
      end
  ' 2>/dev/null || printf '{"firing":false}'
}

# pager_eval_updater_stuck FLEET_NODES_JSON UNION_LOG_FILE
# Fires when any *live* node's `.updater.status == "stuck"` for more than
# 2× PAGER_EVAL_UPDATER_STUCK_AFTER_MINUTES — live, not cycling: the updater
# is what keeps a node's image current, it runs from its own crontab line
# whatever the node's role, and a standby whose image has stopped rolling is
# a standby that cannot safely be promoted. The header said "active" until
# agent-ops#1686 while the code said `.stale | not`; the code was right.
# `.updater.seconds`
# (lib/updater-health.sh's `updater_status`) already carries the streak's
# own elapsed time, recomputed fresh on every heartbeat write, so this reads
# it directly rather than re-deriving an age from the union log the way
# firing-missed has to for a fact (a lock) that is never published at all.
pager_eval_updater_stuck() {
  local fleet_nodes_json="$1" _union_log_file="$2"
  local threshold_min="${PAGER_EVAL_UPDATER_STUCK_AFTER_MINUTES:-}"
  [[ "$threshold_min" =~ ^[0-9]+([.][0-9]+)?$ ]] || { printf '{"firing":false}'; return 0; }
  jq -c -n --argjson nodes "$fleet_nodes_json" --argjson threshold_min "$threshold_min" \
    "$PAGER_JQ_ROW_PREDICATES"'
    (2 * $threshold_min * 60) as $threshold_s
    | ($nodes | map(select(pager_row_live))
       | map(select((.updater.status? == "stuck")
                    and ((.updater.seconds? // 0) > $threshold_s)))) as $hits
    | if ($hits | length) == 0 then {firing: false}
      else {firing: true, nodes: ($hits | map(.node)),
            evidence: ("updater.status=stuck for over 2× updater_stuck_after_minutes on "
              + (($hits | map("\(.node) (\((( .updater.seconds // 0) / 60) | floor)m)"))
                 | join(", ")))}
      end
  ' 2>/dev/null || printf '{"firing":false}'
}

# pager_eval_review_pipeline_failing FLEET_NODES_JSON UNION_LOG_FILE
# Fires when any node's streak of failed `project-reviewer` attempts
# (review-log.jsonl, fleet-replicated like log.jsonl — scripts/state-sync.sh
# does not exclude it) reaches 3 with no successful attempt between. 3
# mirrors lib/stage-health.sh's own un-schema-backed `THRESHOLD` default for
# the identical reason that file states: this class has not yet seen a real
# incident to tune the number against. The fleet-vantage reader of the same
# fact `docs/spec/review/requirements.md` R19's own `project-reviewer` verdict
# (agent-ops#996) carries in the heartbeat: R19 computes and publishes a
# node's verdict for a human or the dashboard to look at, this invariant
# reduces the fleet's own replicated `review-log.jsonl` union and *files a
# page* when no one is looking. Reads
# PAGER_EVAL_REVIEW_UNION_LOG_FILE (lib/pager.sh's own documented exception
# — see this file's header) rather than either of its own two arguments,
# since review-log.jsonl's union is not the implementation union log.
#
# An *attempt*, joined on the fine-grained `cycle` field ("<review
# id>:<repo slug>") review-cycle.sh stamps on every `review-stage-end` and
# `review-attempt-failed` it writes for the `project-reviewer` stage — never
# the bare `review` id every event on the stream also carries, which can
# cover several repositories in one while-loop invocation. Grouping by the
# bare id (agent-ops#3035) marked an *entire* multi-repo run failed the
# moment any one repository in it failed, discarding that another
# repository's own `review-stage-end` in the same run genuinely succeeded —
# the real defect behind issue #3031 staying open long after the pipeline
# had recovered: a run that reviewed one repository successfully and lost
# another to a rate-limit kill kept extending the streak a clean repository
# attempt should have reset. `lib/stage-health.sh`'s own `stage_health_verdicts`
# already does this per-repo join correctly for the node-local, per-node
# verdict agent-ops#996 publishes; this invariant mirrors the same join
# fleet-wide rather than depending on it directly, since that reader takes
# one node's own stream, never the fleet union. So, per `cycle`:
#
#   a `review-stage-end` whose own `exit_code` is non-zero, or whose cycle    streak + 1
#     has a matching `review-attempt-failed` (`stage_failure: true`)
#   a `review-stage-end` with neither                                        streak → 0
#   no `review-stage-end` at all for this stage (stand-down, skip, nothing   unchanged
#     due, or a failure outside the `project-reviewer` stage such as a
#     clone that never reached it)
#
# The third line is the whole point of the join: an attempt that never
# reached the `project-reviewer` stage, or a cycle that stood down with
# nothing due, says nothing about whether the pipeline works, so it must
# neither raise the alarm nor silence one — the very indistinguishability
# agent-ops#996 names, refused here rather than answered: this invariant
# declines to guess, and R19's own heartbeat verdict is what answers the
# question positively.
#
# A usage-limit kill (`kill_reason: "rate-limit"`) counts toward the streak
# like any other failed attempt, exactly as `stage_health_verdicts` counts
# it for the per-node verdict this invariant is the fleet-vantage reader of:
# the two readers agree because neither excludes it. Whether such a kill
# *should* count — and if not, how, given that the `limit-hit`/
# `limit-cleared` events that would delimit a stand-down window are written
# to `log.jsonl` and never to this stream (`review-cycle.sh`'s
# `log_shared_limit_hit`, R16's first shared exception) — is agent-ops#3095.
pager_eval_review_pipeline_failing() {
  local _fleet_nodes_json="$1" _union_log_file="$2"
  local review_union_file="${PAGER_EVAL_REVIEW_UNION_LOG_FILE:-}"
  local threshold=3
  [[ -n "$review_union_file" && -f "$review_union_file" ]] || { printf '{"firing":false}'; return 0; }
  jq -c -R -n --argjson threshold "$threshold" '
    [ inputs | select(length > 0) | (fromjson? // empty)
      | select(.event == "review-attempt-failed" or .event == "review-stage-end") ] as $events
    | ([ $events[] | .node // "unknown" ] | unique) as $nodes
    | ( [ $nodes[] as $n
          | ($events | map(select((.node // "unknown") == $n))) as $node_events
          | ( $node_events
              | map(select(.event == "review-stage-end" and (.stage // "") == "project-reviewer"))
              | sort_by(.ts) ) as $ends
          | ( $node_events
              | map(select(.event == "review-attempt-failed" and (.stage // "") == "project-reviewer"
                            and (.stage_failure == true) and ((.cycle // "") != "")))) as $fails
          | ( $ends | map(
              . as $e
              | ($e.cycle // "") as $end_cycle
              | ($fails | map(select($end_cycle != "" and (.cycle // "") == $end_cycle)) | last) as $match
              | { ts: $e.ts,
                  is_failure: (($e.exit_code // 1) != 0 or ($match != null)) }
            )) as $attempts
          | (reduce $attempts[] as $a (0; if $a.is_failure then . + 1 else 0 end)) as $streak
          | select($streak >= $threshold)
          | {node: $n, streak: $streak} ] ) as $hits
    | if ($hits | length) == 0 then {firing: false}
      else {firing: true, nodes: ($hits | map(.node)),
            evidence: ("failed project-reviewer attempts at/above " + ($threshold | tostring)
              + " consecutively, with no completed review between (the fleet-vantage reader of the project-reviewer verdict agent-ops#996 publishes per node), on "
              + (($hits | map("\(.node) (\(.streak) attempts)")) | join(", ")))}
      end
  ' < "$review_union_file" 2>/dev/null || printf '{"firing":false}'
}

# pager_eval_dashboard_unreadable FLEET_NODES_JSON UNION_LOG_FILE
# Fires when any row's `dashboard_fetch` object — `{seconds, parsed}`, the
# contract #1283's own viewer-vantage probe is expected to fold into
# `fleet_nodes_json` (this file's own header) — names a fetch slower than
# PAGER_EVAL_DASHBOARD_FETCH_SECONDS or one that failed to parse. A row with
# no `dashboard_fetch` at all (every row, until #1283 lands) never
# contributes a hit, on the same null-until-populated convention `doctor`/
# `updater`/`stage_health` already use.
pager_eval_dashboard_unreadable() {
  local fleet_nodes_json="$1" _union_log_file="$2"
  local threshold_s="${PAGER_EVAL_DASHBOARD_FETCH_SECONDS:-}"
  [[ "$threshold_s" =~ ^[0-9]+([.][0-9]+)?$ ]] || { printf '{"firing":false}'; return 0; }
  jq -c -n --argjson nodes "$fleet_nodes_json" --argjson threshold_s "$threshold_s" '
    ($nodes | map(select(.dashboard_fetch != null))
     | map(select((.dashboard_fetch.parsed? == false)
                  or ((.dashboard_fetch.seconds? // 0) > $threshold_s)))) as $hits
    | if ($hits | length) == 0 then {firing: false}
      else {firing: true, nodes: ($hits | map(.node)),
            evidence: ("data.js unreadable from a viewer'"'"'s vantage (#1283) on "
              + (($hits | map(
                   if (.dashboard_fetch.parsed? == false) then "\(.node) (failed to parse)"
                   else "\(.node) (\(.dashboard_fetch.seconds)s fetch)" end))
                 | join(", ")))}
      end
  ' 2>/dev/null || printf '{"firing":false}'
}

# pager_eval_memory_cgroup FLEET_NODES_JSON UNION_LOG_FILE
# Fires when any *live* node's own hourly doctor pass reports
# `doctor.memory_cgroup` (scripts/state-sync.sh, lib/memory.sh's
# `memory_cgroup_verdict`) as `unbounded` or `livelocked` — the two readings
# that mean nothing reclaims this container's memory before its hard
# ceiling, whatever state-sync.sh happened to be classifying them as inside
# scripts/doctor.sh's own advisory `warn`. Live, not cycling, the same
# precedent updater-stuck sets: every node's own doctor pass runs from its
# crontab whatever its role, and a standby left unbounded still holds memory
# a healthy standby would not.
#
# agent-ops#1569/#1579 is the fact this invariant exists to give a paging
# path: a memory-cgroup verdict visible on the dashboard had none, so the
# gap it was raised against took five autonomous investigations escalating
# to the owner, over roughly nine days, before a human was paged directly —
# the designed blocked-item fallback working, but far slower than firing on
# the verdict itself would have. Classified owner-only: the fix is a
# host-side cgroup configuration change — setting `memory.high` on the
# node's own parent cgroup, exactly what #1579 did — never something this
# pipeline can perform on its own behalf.
#
# `bounded`/`parented`/`swap-unbounded`/`unconfirmed`/`unlimited`/absent never
# fire this: `bounded` and `unlimited` are already reclaimed or uncapped,
# `parented` and `swap-unbounded` both close the livelock band the same way
# (the parent's own `memory.high`/`memory.max` add headroom the kernel can
# reclaim into) and `swap-unbounded`'s own gap — the parent's `memory.swap.max`
# left unrestricted — warns via `doctor.sh` but is not a wedge the way a
# livelock is, and `unconfirmed` is a measurement gap, not a known-bad
# configuration — the issue this invariant answers names only
# `unbounded`/`livelocked`.
#
# An `unbounded` node whose heartbeat carries `doctor.memory_cgroup_accepted:
# true` is exempt (agent-ops#2885): `doctor.sh`'s own `memory_cgroup_accepted_
# verdict` (lib/memory.sh) only ever sets that flag once the owner has
# recorded acceptance of `unbounded` via AGENT_OPS_MEMORY_CGROUP_ACCEPTED (a
# setting no pipeline stage can write) *and* the node's live verdict still
# reads `unbounded` — so a node whose verdict changes is judged afresh, never
# grandfathered in under a stale flag. `livelocked` is never exempt, whatever
# the flag says: a livelock is a wedge, not a trade-off, and `memory_cgroup_
# accepted_verdict` never reports `accepted` for it.
pager_eval_memory_cgroup() {
  local fleet_nodes_json="$1" _union_log_file="$2"
  jq -c -n --argjson nodes "$fleet_nodes_json" "$PAGER_JQ_ROW_PREDICATES"'
    ($nodes | map(select(pager_row_live))
     | map(select((.doctor.memory_cgroup? // "") as $v
                   | ($v == "livelocked")
                     or ($v == "unbounded" and ((.doctor.memory_cgroup_accepted? // false) != true))))) as $hits
    | if ($hits | length) == 0 then {firing: false}
      else {firing: true, nodes: ($hits | map(.node)),
            evidence: ("doctor.memory_cgroup reports "
              + (($hits | map("\(.node) (\(.doctor.memory_cgroup))")) | join(", "))
              + " — the container cgroup is not reclaimed before its hard ceiling (agent-ops#1569/#1579'"'"'s own class)")}
      end
  ' 2>/dev/null || printf '{"firing":false}'
}

# --- agent-ops#1281: selection and ledger -----------------------------------

# pager_eval_idle_with_demand FLEET_NODES_JSON UNION_LOG_FILE
# Fires when a *cycling* node's (`pager_row_cycling`) last PAGER_EVAL_IDLE_CYCLES
# *cycles* all ended in state `idle-with-demand` (lib/node-time-state.sh,
# D21) with a cause other than `back-pressure` — a deliberate throttle, not a
# symptom, and the one `idle-with-demand` cause the issue's own exclusion
# list names that the D21 state vocabulary does not already separate out on
# its own (every other named exclusion — usage-limit, disk/memory,
# unauthorized, a fleet/kill-switch's own `down` — already logs a *different*
# `node-state` state: `externally-blocked` or `down`). Fewer than
# PAGER_EVAL_IDLE_CYCLES cycles for a node decides nothing — "last N cycles"
# cannot be confirmed from an incomplete window, the same direction every
# other "unknown decides nothing" guard in this codebase takes.
#
# *Cycling*, not merely live, for the reason firing-missed is
# (agent-ops#1686): a node demoted to standby keeps publishing a fresh
# heartbeat while requirement 2.4 stops its ticks, so the window this reads
# is frozen at whatever its last cycles before the demotion happened to be.
# A fleet that demoted a node mid-streak would otherwise page on that streak
# for as long as the node stood by, and unlike firing-missed's own version
# of the fault it needs no passage of time to become wrong: there are no
# further cycles to break the streak, ever.
#
# One cycle, not one event, and the distinction is the whole invariant:
# `node-state` is emitted many times per cycle — `overhead` unconditionally
# at the top of every cycle that takes the lock (agent-cycle.sh), and one
# transition per `stage-start` (`producing` for the Implementer and the
# Reviewer, `overhead` for every other actor) — so a run of
# PAGER_EVAL_IDLE_CYCLES *consecutive events* all reading `idle-with-demand`
# is a shape no cycling node can produce, and an invariant testing for one
# would simply never fire. How a cycle *ended* is that cycle's own last
# `node-state` event: `finalize_node_state_for_cycle`
# (lib/node-time-state.sh) logs it once, at the very end of `cleanup`, after
# the Enabler's and the Refiner's own transitions have had their chance to
# add real overhead to the same timeline. So the events are grouped by the
# `cycle` id every one of them carries, each cycle contributes its own last
# event, and the window is applied to those. A tick that skipped
# (`cycle-skipped`, whose `suppress_node_state_transitions` logs no
# `node-state` at all) contributes nothing either way, which is the answer
# this invariant wants: a tick that deferred to a cycle already running is
# not a cycle that ended idle.
pager_eval_idle_with_demand() {
  local fleet_nodes_json="$1" union_log_file="$2"
  local n="${PAGER_EVAL_IDLE_CYCLES:-}"
  if ! [[ "$n" =~ ^[0-9]+$ ]] || (( n <= 0 )); then printf '{"firing":false}'; return 0; fi
  [[ -f "$union_log_file" ]] || { printf '{"firing":false}'; return 0; }
  jq -c -R -n --argjson nodes "$fleet_nodes_json" --argjson n "$n" \
    "$PAGER_JQ_ROW_PREDICATES"'
    ($nodes | map(select(pager_row_cycling)) | map(.node)) as $active
    | [ inputs | select(length > 0) | (fromjson? // empty) ] as $all
    | ($all | map(select(.event == "node-state"))) as $ns_all
    | ($all | map(select(.event == "none-selected"))) as $none_selected
    | ($all | map(select(.event == "coordinator-input-fitted"))) as $fitted
    | ( [ $active[] as $node
          | ($ns_all | map(select(.node == $node))
             | group_by(.cycle // "") | map(sort_by(.ts) | last)
             | sort_by(.ts)) as $node_ns
          | if ($node_ns | length) < $n then empty
            else
              ($node_ns[-$n:]) as $window
              | if ($window | all(.state == "idle-with-demand" and ((.cause // "") != "back-pressure")))
                then
                  ($window | map(.cause // "unknown") | unique) as $causes
                  | (($none_selected | map(select(.node == $node)) | sort_by(.ts) | last) // {}) as $ns
                  | (($fitted | map(select(.node == $node)) | sort_by(.ts) | last) // {}) as $fit
                  | {node: $node, causes: $causes,
                     reason: ($ns.reason // ""), fit: ($fit.detail // "")}
                else empty end
            end
        ] ) as $hits
    | if ($hits | length) == 0 then {firing: false}
      else {firing: true, nodes: ($hits | map(.node)),
            evidence: ("last " + ($n | tostring) + " cycles ended idle-with-demand (excluding back-pressure) on "
              + (($hits | map("\(.node) (causes: \(.causes | join(", "))"
                  + (if .reason != "" then "; none-selected reason: \(.reason)" else "" end)
                  + (if .fit != "" then "; fit report: \(.fit)" else "" end)
                  + ")")) | join("; ")))}
      end
  ' < "$union_log_file" 2>/dev/null || printf '{"firing":false}'
}

# pager_eval_fit_ladder_pinned FLEET_NODES_JSON UNION_LOG_FILE
# Fires when a node's `coordinator-input-fitted` events (agent-cycle.sh,
# lib/coordinator-input.sh) in the trailing 24h have *all* run out of prose
# to shed and started dropping whole entries — rung 11 or tighter (the first
# of the 10 entry-cap rungs that follow the 10 prose tiers:
# `COORDINATOR_INPUT_TIERS` + 1, a fixed constant of the ladder rather than a
# field either array carries) with `entries_dropped > 0` — a node whose
# eligible backlog has outgrown `coordinator_prompt_max_bytes` on every
# fitted cycle for a full day, not merely a one-off spike. A node with no
# fitted cycle at all in the window contributes nothing (never fires on
# silence).
#
# The entry-dropping segment, not its last notch: #1281's own evidence for
# this invariant is `poetic-1` sitting at the *loosest* entry cap — 64 per
# band per repo, rung 9 of the eight-tier ladder of the day — dropping 48–68
# entries in 149 of the 150 fitted cycles from 2026-09-04, so a test for the
# last notch alone would miss the very incident (#1128, #1136) this invariant
# is built from. The two clauses are close to one clause by construction:
# `coordinator_apply_rung`'s own `cap($max; …)` is a no-op while `$emax` is
# null, which is every prose rung, so `entries_dropped > 0` is unreachable
# above the first entry cap anyway — the rung floor says the same thing in
# the ladder's own vocabulary rather than leaving it implied by a derived
# count. agent-ops#1379 added two prose tiers (`0:0:300`, `0:0:0`) beneath
# `0:0:1000`, which moved the first entry cap from rung 9 to rung 11; the
# floor moved with it.
pager_eval_fit_ladder_pinned() {
  local _fleet_nodes_json="$1" union_log_file="$2"
  local entry_cap_rung=11
  [[ -f "$union_log_file" ]] || { printf '{"firing":false}'; return 0; }
  jq -c -R -n --argjson floor "$entry_cap_rung" --argjson now "$(date -u +%s)" '
    86400 as $window_s
    | [ inputs | select(length > 0) | (fromjson? // empty)
        | select(.event == "coordinator-input-fitted")
        | select((try (.ts | fromdateiso8601) catch null) != null)
        | select(($now - (.ts | fromdateiso8601)) <= $window_s) ] as $recent
    | ([$recent[] | .node] | unique) as $nodes
    | ( [ $nodes[] as $n
          | ($recent | map(select(.node == $n))) as $node_events
          | select(($node_events | length) > 0)
          | select($node_events | all(((.rung // 0) >= $floor) and ((.entries_dropped // 0) > 0)))
          | {node: $n, count: ($node_events | length),
             rung_min: ($node_events | map(.rung) | min),
             rung_max: ($node_events | map(.rung) | max),
             dropped_min: ($node_events | map(.entries_dropped) | min),
             dropped_max: ($node_events | map(.entries_dropped) | max)}
        ] ) as $hits
    | if ($hits | length) == 0 then {firing: false}
      else {firing: true, nodes: ($hits | map(.node)),
            evidence: ("coordinator-input-fitted pinned in the ladder'"'"'s entry-dropping segment (rung "
              + ($floor | tostring)
              + " or tighter) with entries dropped on every fitted cycle in the trailing 24h on "
              + (($hits | map("\(.node) (\(.count) cycle(s) at rung \(.rung_min)-\(.rung_max), "
                  + "\(.dropped_min)-\(.dropped_max) entries dropped)"))
                 | join("; ")))}
      end
  ' < "$union_log_file" 2>/dev/null || printf '{"firing":false}'
}

# pager_eval_work_order_repaired_rate FLEET_NODES_JSON UNION_LOG_FILE
# Fires when the fleet-wide count of `work-order-repaired` events
# (agent-cycle.sh, agent-ops#821 — a work order composed from trimmed input)
# in the trailing 24h exceeds PAGER_EVAL_REPAIR_RATE_PERCENT percent of that
# same window's `selection` count. A window with zero selections decides
# nothing (no rate is defined against an empty denominator).
pager_eval_work_order_repaired_rate() {
  local _fleet_nodes_json="$1" union_log_file="$2"
  local pct="${PAGER_EVAL_REPAIR_RATE_PERCENT:-}"
  [[ "$pct" =~ ^[0-9]+([.][0-9]+)?$ ]] || { printf '{"firing":false}'; return 0; }
  [[ -f "$union_log_file" ]] || { printf '{"firing":false}'; return 0; }
  jq -c -R -n --argjson pct "$pct" --argjson now "$(date -u +%s)" '
    86400 as $window_s
    | [ inputs | select(length > 0) | (fromjson? // empty)
        | select(.event == "selection" or .event == "work-order-repaired")
        | select((try (.ts | fromdateiso8601) catch null) != null)
        | select(($now - (.ts | fromdateiso8601)) <= $window_s) ] as $recent
    | ([$recent[] | select(.event == "selection")] | length) as $selections
    | ([$recent[] | select(.event == "work-order-repaired")] | length) as $repaired
    | if $selections == 0 then {firing: false}
      else
        (($repaired * 100.0) / $selections) as $rate
        | if $rate > $pct
          then {firing: true,
                evidence: ("\($repaired) work-order-repaired event(s) out of \($selections) selection(s) in the trailing 24h ("
                  + (($rate * 10 | round) / 10 | tostring) + "%), above pager_repair_rate_percent (" + ($pct | tostring) + "%)")}
          else {firing: false}
          end
      end
  ' < "$union_log_file" 2>/dev/null || printf '{"firing":false}'
}

# _pager_blocked_label_candidate_repos UNION_LOG_FILE -> one repo per line
# The bounded candidate set for blocked-label-orphaned's own live reads: every
# repo this pipeline's own history shows it has ever applied the
# `needs-refinement` block kind, or a `blocked`/`blocked:<reason>` label, to
# — never an arbitrary configured-repo list, so this invariant costs one `gh`
# call per repo this history actually names, not per repo ever configured.
_pager_blocked_label_candidate_repos() {
  local union_log_file="$1"
  [[ -f "$union_log_file" ]] || return 0
  jq -r -R '
    (fromjson? // empty)
    | select((.event == "attempt-failed" and (.kind // "") == "needs-refinement")
             or (.event == "own-label-action"
                 and ((.label // "") == "blocked" or ((.label // "") | startswith("blocked:")))))
    | (.repo // empty)
  ' "$union_log_file" 2>/dev/null | sort -u
}

# _pager_blocked_label_candidates UNION_LOG_FILE -> "<repo>\t<item>\t<label>"
# per line. Shared by the eval and remedy functions below, mirroring
# `_pager_open_page_issues`'s own "one shared listing" discipline: both the
# history-only half (`refinement_blocked_label_stale`, pure over the union
# log) and the live-read half (`refinement_blocked_label_orphaned`,
# requirement 38b, agent-ops#816) that candidate-gather.sh's own
# reconciliation sweep already uses — never a reimplementation. Requires
# lib/refinement.sh and lib/cycle-state.sh (`blocked_items`) to already be
# sourced by the caller; a caller that has not (this file's own tests) simply
# sees this print nothing, exactly the "no candidates" answer an untouched
# repository would also give.
#
# Every other `blocked_items`/`void_items` caller in `lib/candidate-gather.sh`
# resolves a repo's `previous_slugs` to its current slug
# (`config_repo_slug_aliases`) before matching or writing; this function is
# the one place that read `.repo` straight off historic union-log events with
# no such resolution (agent-ops#2466), so a pre-rename event kept naming a
# repo's old slug forever — both in the live `gh` read and write below (the
# latter of which a repo-transfer redirect serves for a read but not for a
# write) and in `refinement_blocked_label_stale`'s own pairing (#2140's
# `lib/refinement.sh` half), which grouped a label's `add`/`remove` history by
# whatever `.repo` each own-label-action event recorded, raw, so an `add`
# logged pre-rename and a `remove` logged post-rename never paired and the
# hit survived every removal. Both functions now take the same aliases map
# this function already computes and resolve their own pairing with it
# (`refinement_blocked_label_stale`'s own doc comment), so the slugs each
# prints are already canonical — no post-hoc remap needed here any more.
# `config_repo_slug_aliases` is read from `PAGER_EVAL_REPOS_JSON`
# (empty/unset resolves to `{}`, same as every repo resolving to itself —
# today's behaviour, unchanged), the same global `pager_eval_landing_never_
# armed` already reads; a caller that has not sourced lib/config-schema.sh
# (that function unavailable) skips resolution the same way, rather than
# failing.
_pager_blocked_label_candidates() {
  local union_log_file="$1" repo canon_repo open_blocked reason_label live_json gh \
    aliases_json stale_hits
  # Resolution collapses two slugs onto one, so the `sort -u` the candidate
  # list already carries no longer holds once it is applied: a renamed repo
  # whose history names both its old and its current slug — the whole case
  # this resolution exists for, `Pullwright/agent-ops` itself among them —
  # yields that one repo twice. Both iterations then read the same live
  # listing and emit the same hits, which doubles every `gh` call this
  # function's own header budgets at one per repo, doubles the count the
  # evidence string reports, and makes the remedy write the same removal
  # twice and log two `own-label-action remove` events for the one action.
  local -A seen_canon_repos=()
  declare -F blocked_items >/dev/null 2>&1 || return 0
  declare -F refinement_blocked_label_stale >/dev/null 2>&1 || return 0
  declare -F refinement_blocked_label_orphaned >/dev/null 2>&1 || return 0
  declare -F refinement_blocked_reason_label >/dev/null 2>&1 || return 0
  gh="${PAGER_GH:-gh}"
  aliases_json='{}'
  if declare -F config_repo_slug_aliases >/dev/null 2>&1; then
    aliases_json="$(config_repo_slug_aliases "${PAGER_EVAL_REPOS_JSON:-[]}" 2>/dev/null)"
    jq -e 'type == "object"' <<<"$aliases_json" >/dev/null 2>&1 || aliases_json='{}'
  fi
  open_blocked="$(blocked_items "$union_log_file" "$aliases_json")"
  stale_hits="$(refinement_blocked_label_stale "$open_blocked" "$union_log_file" "$aliases_json")"
  if [[ -n "$stale_hits" ]]; then
    # `refinement_blocked_label_stale` groups by the canonical repo now, so
    # a label added under both a repo's old and its current slug already
    # lands in one group and prints once — this is a safety-net dedup of
    # the final lines, not the pairing fix itself, kept for the same reason
    # the live-read loop below de-duplicates on `canon_repo` too.
    awk '!_pager_seen[$0]++' <<<"$stale_hits"
  fi
  reason_label="$(refinement_blocked_reason_label "${REFINEMENT_BLOCK_KIND:-needs-refinement}")"
  [[ -n "$reason_label" ]] || return 0
  while IFS= read -r repo; do
    [[ -n "$repo" ]] || continue
    canon_repo="$(jq -r --arg r "$repo" '.[$r] // $r' <<<"$aliases_json" 2>/dev/null)"
    [[ -n "$canon_repo" ]] || canon_repo="$repo"
    [[ -z "${seen_canon_repos[$canon_repo]:-}" ]] || continue
    seen_canon_repos[$canon_repo]=1
    live_json="$("$gh" issue list -R "$canon_repo" --label "$reason_label" --state open --limit 200 \
        --json number,labels 2>/dev/null \
      | jq -c '[.[] | {number: .number, labels: [.labels[].name]}]' 2>/dev/null)"
    [[ -n "$live_json" ]] || live_json='[]'
    refinement_blocked_label_orphaned "$open_blocked" "$live_json" "$canon_repo" "$union_log_file" '[]' "$aliases_json"
  done < <(_pager_blocked_label_candidate_repos "$union_log_file")
}

# pager_eval_blocked_label_orphaned FLEET_NODES_JSON UNION_LOG_FILE
# Fires when `_pager_blocked_label_candidates` finds at least one
# `blocked:<reason>`/`blocked` label still live with no open block behind it
# (agent-ops#816's own signature: twelve issues unselectable for five days
# after being unblocked).
pager_eval_blocked_label_orphaned() {
  local _fleet_nodes_json="$1" union_log_file="$2"
  [[ -f "$union_log_file" ]] || { printf '{"firing":false}'; return 0; }
  local hits
  hits="$(_pager_blocked_label_candidates "$union_log_file")"
  [[ -n "$hits" ]] || { printf '{"firing":false}'; return 0; }
  jq -Rsc '
    (split("\n") | map(select(length > 0) | split("\t"))
     | map({repo: .[0], item: .[1], label: .[2]})) as $rows
    | {firing: true,
       evidence: ("\($rows | length) orphaned blocked-label issue(s) with no open block behind them: "
         + ($rows | map("\(.repo)#\(.item) (\(.label))") | join(", ")))}
  ' <<<"$hits" 2>/dev/null || printf '{"firing":false}'
}

# pager_remedy_blocked_label_orphaned KEY EVIDENCE
# Pipeline act: re-derive the same candidate set (never parse EVIDENCE's own
# prose, on `pager_remedy_page_outlived_item`'s own terms) and call
# `refinement_label_remove` — requirement 38b's own release path, the
# identical function candidate-gather.sh's sweep already uses — for each,
# logging `own-label-action` on success via `label_own_action_fields`. A
# removal that succeeds clears on this invariant's own next evaluation (the
# label is gone); only a removal that keeps failing stays filed, which is
# what "the invariant files only if the removal fails" means in a framework
# that always records a pipeline-act attempt (lib/pager.sh's own header).
#
# A failure logs `label-remove-failed` (via `label_remove_failure_fields`)
# carrying `gh`'s own exit code and stderr text for that removal, captured
# through `refinement_label_remove`'s optional `STDERR_VAR` (agent-ops#2232)
# — confirmed empirically against a real issue, "already absent from the
# issue" already exits 0 there (an ordinary idempotent retry, counted as
# `removed`, never `failed`), so a logged failure here already means the
# label is missing from the repository itself, or some other `gh` error, not
# the stale/racing-read confusion that originally filed this item.
pager_remedy_blocked_label_orphaned() {
  local _key="$1" _evidence="$2"
  local union_log_file="${PAGER_REMEDY_UNION_LOG_FILE:-}" log_file="${PAGER_REMEDY_LOG_FILE:-}" \
        node="${PAGER_REMEDY_NODE:-}" cycle="${PAGER_REMEDY_CYCLE:-}"
  declare -F refinement_label_remove >/dev/null 2>&1 || { printf 'refinement_label_remove is not available'; return 1; }
  [[ -n "$union_log_file" ]] || { printf 'no PAGER_REMEDY_UNION_LOG_FILE — nothing to re-derive'; return 1; }
  local hits removed=0 failed=0 repo item label
  hits="$(_pager_blocked_label_candidates "$union_log_file")"
  while IFS=$'\t' read -r repo item label; do
    [[ -n "$repo" && -n "$item" && -n "$label" ]] || continue
    local remove_stderr="" remove_rc
    if refinement_label_remove "$repo" "$item" "$label" remove_stderr; then
      removed=$(( removed + 1 ))
      if declare -F label_own_action_fields >/dev/null 2>&1 && [[ -n "$log_file" ]]; then
        pager_log_event "$log_file" "$node" "$cycle" "own-label-action" \
          "$(label_own_action_fields "$repo" "$item" "$label" "remove")"
      fi
    else
      remove_rc=$?
      failed=$(( failed + 1 ))
      if declare -F label_remove_failure_fields >/dev/null 2>&1 && [[ -n "$log_file" ]]; then
        pager_log_event "$log_file" "$node" "$cycle" "label-remove-failed" \
          "$(label_remove_failure_fields "$repo" "$item" "$label" "$remove_rc" "$remove_stderr")"
      fi
    fi
  done <<<"$hits"
  printf 'removed %d orphaned label(s); %d removal(s) failed' "$removed" "$failed"
}

# pager_eval_claim_unreconciled FLEET_NODES_JSON UNION_LOG_FILE
# Fires when an `enabler-examined` event whose `outcome` is the Enabler's own
# escalate verdict (lib/enabler.sh: `outcome="$verdict"`, never reassigned on
# the path that actually files) carries no `escalated`/`tech-debt-filed`
# event for the same repo, item and cycle — agent-ops#815's own signature
# (#640 sat blocked five days on a claim an adjudication pass had cancelled)
# recurring by a different route.
#
# The claims are windowed to the trailing 24h, on the same terms every other
# invariant in this class is (`coordinator-fit-ladder-pinned`, `work-order-repaired-rate`,
# `escalation-burst`), and for a reason particular to a ledger reader: the
# union log is never rotated (scripts/rotate-logs.sh leaves `log.jsonl`
# alone), so an unwindowed reading would fire on the original #815 incident
# itself — still in this fleet's own history — and, worse, could never
# *clear*: a fact derived from immutable history stays true for ever, the
# `pw::pager` issue never closes, and the remedy's correction comment lands
# on items resolved months ago. `escalated`/`tech-debt-filed` stay
# unwindowed: they are only ever matched within the claim's own cycle, so a
# reconciliation is always within seconds of the claim it answers.
pager_eval_claim_unreconciled() {
  local _fleet_nodes_json="$1" union_log_file="$2"
  [[ -f "$union_log_file" ]] || { printf '{"firing":false}'; return 0; }
  jq -c -R -n --argjson now "$(date -u +%s)" '
    86400 as $window_s
    | [ inputs | select(length > 0) | (fromjson? // empty) ] as $all
    | ($all | map(select(.event == "enabler-examined" and (.outcome // "") == "escalate"))
       | map(select((try (.ts | fromdateiso8601) catch null) != null))
       | map(select(($now - (.ts | fromdateiso8601)) <= $window_s))) as $claims
    | ($all | map(select(.event == "escalated" or .event == "tech-debt-filed"))) as $resolved
    | ( [ $claims[]
          | . as $c
          | select(($resolved | map(select(.cycle == $c.cycle and (.repo // "") == ($c.repo // "")
                                           and ((.item // "") | tostring) == (($c.item // "") | tostring)))
                    | length) == 0)
          | {repo: $c.repo, item: $c.item, cycle: $c.cycle}
        ] ) as $hits
    | if ($hits | length) == 0 then {firing: false}
      else {firing: true,
            evidence: ("\($hits | length) enabler escalation claim(s) with no matching escalated/tech-debt-filed event in the same cycle: "
              + ($hits | map("\(.repo)#\(.item) (cycle \(.cycle))") | join(", ")))}
      end
  ' < "$union_log_file" 2>/dev/null || printf '{"firing":false}'
}

# pager_remedy_claim_unreconciled KEY EVIDENCE
# Pipeline act: re-check live (never parse EVIDENCE's own prose) and, for
# every claim still unreconciled, post one correction comment on the item's
# own thread naming what could not be confirmed — the agent-ops#815 pattern
# (`escalation_thread_reconcile`), mirrored rather than called directly:
# that function reads cycle-scoped globals (`node_name`/`cycle_id`/
# `cycle_dir`) lib/pager.sh's own header documents as unavailable to the
# Publisher's process. The re-check applies the identical trailing-24h window
# its own EVAL_FN does — a remedy reading a wider history than the invariant
# that fired would comment on items the fire was never about.
pager_remedy_claim_unreconciled() {
  local _key="$1" _evidence="$2"
  local union_log_file="${PAGER_REMEDY_UNION_LOG_FILE:-}" node="${PAGER_REMEDY_NODE:-}" \
        cycle="${PAGER_REMEDY_CYCLE:-}" gh
  gh="${PAGER_GH:-gh}"
  [[ -n "$union_log_file" && -f "$union_log_file" ]] || { printf 'no union log available — nothing corrected'; return 1; }
  if ! declare -F pipeline_comment_header >/dev/null 2>&1 || ! declare -F pipeline_comment_marker >/dev/null 2>&1; then
    printf 'lib/pipeline-marker.sh is not available'; return 1
  fi
  local hits posted=0 repo item body
  hits="$(jq -r -R -n --argjson now "$(date -u +%s)" '
    86400 as $window_s
    | [ inputs | select(length > 0) | (fromjson? // empty) ] as $all
    | ($all | map(select(.event == "enabler-examined" and (.outcome // "") == "escalate"))
       | map(select((try (.ts | fromdateiso8601) catch null) != null))
       | map(select(($now - (.ts | fromdateiso8601)) <= $window_s))) as $claims
    | ($all | map(select(.event == "escalated" or .event == "tech-debt-filed"))) as $resolved
    | ( [ $claims[] | . as $c
          | select(($resolved | map(select(.cycle == $c.cycle and (.repo // "") == ($c.repo // "")
                                           and ((.item // "") | tostring) == (($c.item // "") | tostring)))
                    | length) == 0)
          | {repo: $c.repo, item: $c.item} ]
      | unique
      | .[] | "\(.repo)\t\(.item)" )
  ' < "$union_log_file" 2>/dev/null || true)"
  [[ -n "$hits" ]] || { printf 'no unreconciled claim found on re-check — nothing to correct'; return 0; }
  while IFS=$'\t' read -r repo item; do
    [[ -n "$repo" && -n "$item" ]] || continue
    body="$(pipeline_comment_header script "$node")

This pipeline previously indicated it was escalating this item, but no \`escalated\` or tech-debt record was ever confirmed for that engagement — an adjudication or decide-tactical pass may have overridden the original verdict, or the engagement did not complete. A later cycle will re-examine this item.

$(pipeline_comment_marker "$cycle" script)"
    "$gh" issue comment "$item" -R "$repo" --body "$body" >/dev/null 2>&1 \
      && posted=$(( posted + 1 ))
  done <<<"$hits"
  printf 'posted %d correction comment(s)' "$posted"
}

# pager_eval_gather_claimed_degraded FLEET_NODES_JSON UNION_LOG_FILE
# Fires when a `guard-degraded` event (agent-cycle.sh's `guard_warn`: `{ts,
# cycle, node, event:"guard-degraded", site, detail, n, final?}`, site/detail
# top-level, never nested) names a `gather_claimed:<repo>` site whose `detail`
# carries jq's own `startswith() requires string inputs` text, within the
# trailing 24h — agent-ops#2277's own signature, restated by the Monitor
# across two reports (the `monitor_promote_after` threshold) before being
# promoted to this deterministic invariant.
#
# Windowed on the same terms `pager_eval_escalation_burst` documents at
# length: the union log is never rotated, so an unwindowed reading would keep
# firing on this exact incident long after it clears. This signature is
# deterministic rather than a statistical burst, so no tunable threshold
# gates it — one matching event in the window is enough to fire.
pager_eval_gather_claimed_degraded() {
  local _fleet_nodes_json="$1" union_log_file="$2"
  [[ -f "$union_log_file" ]] || { printf '{"firing":false}'; return 0; }
  jq -c -R -n --argjson now "$(date -u +%s)" '
    86400 as $w
    | [ inputs | select(length > 0) | (fromjson? // empty)
        | select(.event == "guard-degraded")
        | select(((.site // "") | startswith("gather_claimed:")))
        | select(((.detail // "") | contains("startswith() requires string inputs")))
        | select((try (.ts | fromdateiso8601) catch null) != null)
        | select(($now - (.ts | fromdateiso8601)) <= $w) ] as $hits
    | if ($hits | length) == 0 then {firing: false}
      else
        ( [ $hits[] | (.site // "") | ltrimstr("gather_claimed:") ] | unique ) as $repos
        | {firing: true,
           evidence: ("\($hits | length) guard-degraded gather_claimed event(s) in the trailing 24h (jq startswith() type error) — repo(s): "
             + ($repos | join(", ")))}
      end
  ' < "$union_log_file" 2>/dev/null || printf '{"firing":false}'
}

# pager_remedy_gather_claimed_degraded KEY EVIDENCE
# Pipeline act: model directly on `pager_remedy_verdict_unanimous` — the root
# cause lives in this pipeline's own shared claim-gathering code
# (lib/claim.sh's `do_branches()`, lib/candidate-select.sh's
# `gather_claimed()`), never in a target repo, so the issue is filed against
# PAGER_REMEDY_REPO (this reader's own repo), the same as `verdict-unanimous`,
# not against whichever repo the evidence names. Reuses `_pager_create_issue`
# for its dedup, keyed on this item's own `ref:` line, so repeated firings of
# the same incident never spam duplicates.
pager_remedy_gather_claimed_degraded() {
  local key="$1" evidence="$2" repo="${PAGER_REMEDY_REPO:-}"
  [[ -n "$repo" ]] || { printf 'no pager_repo configured — could not file the tech-debt issue'; return 1; }
  local item="pager-reader:$key" body_file created number
  body_file="$(mktemp)"
  {
    printf 'A fleet-wide invariant fired: gather_claimed'"'"'s jq filter crashes with a startswith() type error.\n\n'
    printf '%s\n\n' "$evidence"
    printf '%s\n\n' "lib/claim.sh's do_branches() runs \`gh api --paginate --slurp ... --jq\`: that combination applies the jq filter per page, then slurps each page's own filtered result into one outer array — so the return value is an array of per-page arrays (e.g. [[]] for a repo with zero matching branches), never the flat array of branch-name strings the function's own comment promises. lib/candidate-select.sh's gather_claimed() then iterates \$br[] assuming each element is a branch-name string and calls startswith() on it directly, which throws on the non-string per-page sub-array — unconditionally once branch_prefix is non-empty, independent of whether the repo holds any real claim branches."
    printf '%s\n\n' "Fix either do_branches() (flatten its result before returning) or gather_claimed()'s consumption of \$br (make it type-safe)."
    printf -- '---\nFiled automatically by lib/pager.sh (issue #2277).\nref: %s\n' "$item"
  } > "$body_file"
  if created="$(_pager_create_issue "$repo" "$item" "pw::type:tech-debt" \
        "Pager: gather-claimed-degraded fired ($evidence)" "$body_file" "")" && [[ -n "$created" ]]; then
    number="${created%%$'\t'*}"
    rm -f "$body_file"
    printf 'filed %s#%s (pw::type:tech-debt)' "$repo" "$number"
    return 0
  fi
  rm -f "$body_file"
  return 1
}

# pager_eval_escalation_burst FLEET_NODES_JSON UNION_LOG_FILE
# Fires when the fleet-wide count of `escalated` events in the trailing 24h
# exceeds PAGER_EVAL_ESCALATION_BURST, or the same re-flag reason (the
# triggering `attempt-failed`'s own `detail`/`unblock_condition`,
# fingerprinted with `escalation_autonomy_decide_reason_key` — requirement
# 36d's own per-reason bound, reused rather than duplicated) paged the same
# item twice in that same trailing 24h.
#
# Both halves are windowed, the re-flag half included, for the reason
# `pager_eval_claim_unreconciled` above states at length: the union log is
# never rotated, so an unwindowed re-flag count would fire on the 2026-08-28
# burst (#933–#938) still sitting in this fleet's own history and could never
# clear afterwards. The window also bounds the loop below, which forks two
# `jq`s and a `sha256sum` per escalation it has to fingerprint — a per-
# evaluation cost that would otherwise grow with the whole log, on a path
# that runs every five minutes. The `attempt-failed` half stays unwindowed:
# it is only ever read to look up the reason behind an escalation already
# inside the window, and the re-flag it names can be a little older than the
# page it caused.
pager_eval_escalation_burst() {
  local _fleet_nodes_json="$1" union_log_file="$2"
  local burst="${PAGER_EVAL_ESCALATION_BURST:-}"
  if ! [[ "$burst" =~ ^[0-9]+$ ]] || (( burst <= 0 )); then printf '{"firing":false}'; return 0; fi
  [[ -f "$union_log_file" ]] || { printf '{"firing":false}'; return 0; }
  local now count pairs
  now="$(date -u +%s)"
  count="$(jq -R -n --argjson now "$now" '
    86400 as $w
    | [ inputs | select(length > 0) | (fromjson? // empty)
        | select(.event == "escalated")
        | select((try (.ts | fromdateiso8601) catch null) != null)
        | select(($now - (.ts | fromdateiso8601)) <= $w) ] | length
  ' < "$union_log_file" 2>/dev/null)"
  [[ "$count" =~ ^[0-9]+$ ]] || count=0

  local reflag_desc=""
  if declare -F escalation_autonomy_decide_reason_key >/dev/null 2>&1; then
    pairs="$(jq -c -R -n --argjson now "$now" '
      86400 as $w
      | [ inputs | select(length > 0) | (fromjson? // empty) ] as $all
      | ($all | map(select(.event == "attempt-failed"))) as $attempts
      | ($all | map(select(.event == "escalated"))
         | map(select((try (.ts | fromdateiso8601) catch null) != null))
         | map(select(($now - (.ts | fromdateiso8601)) <= $w))) as $escalated
      | [ $escalated[] | . as $e
          | ($attempts | map(select((.repo // "") == ($e.repo // "")
                                    and ((.item // "") | tostring) == (($e.item // "") | tostring)
                                    and .ts <= $e.ts))
             | sort_by(.ts) | last) as $a
          | select($a != null)
          | {repo: $e.repo, item: $e.item, detail: ($a.detail // ""), unblock_condition: ($a.unblock_condition // "")} ]
    ' < "$union_log_file" 2>/dev/null || true)"
    [[ -n "$pairs" ]] || pairs='[]'
    local -A reflag_count=()
    local row repo item rk k
    while IFS= read -r row; do
      [[ -n "$row" ]] || continue
      repo="$(jq -r '.repo' <<<"$row" 2>/dev/null)"
      item="$(jq -r '.item' <<<"$row" 2>/dev/null)"
      rk="$(escalation_autonomy_decide_reason_key "$row")"
      [[ -n "$repo" && -n "$item" && -n "$rk" ]] || continue
      k="$repo|$item|$rk"
      reflag_count["$k"]=$(( ${reflag_count[$k]:-0} + 1 ))
    done < <(jq -c '.[]' <<<"$pairs" 2>/dev/null)
    for k in "${!reflag_count[@]}"; do
      if (( reflag_count[$k] >= 2 )); then
        reflag_desc+="${reflag_desc:+; }${k%%|*}#$(printf '%s' "$k" | cut -d'|' -f2) reflagged ${reflag_count[$k]}x"
      fi
    done
  fi

  if (( count > burst )) || [[ -n "$reflag_desc" ]]; then
    local ev="$count escalated event(s) in the trailing 24h (pager_escalation_burst: $burst)"
    [[ -n "$reflag_desc" ]] && ev="$ev; repeat re-flags: $reflag_desc"
    jq -nc --arg e "$ev" '{firing: true, evidence: $e}'
  else
    printf '{"firing":false}'
  fi
}

# pager_eval_digest_truncated FLEET_NODES_JSON UNION_LOG_FILE
# Fires when the most recent `source-state-digest` event (lib/candidate-
# gather.sh, logged alongside `gather_source_state`'s own already-fetched
# counts) for some repo, still claiming `ok: true`, undercounts a live total
# this invariant fetches itself via GitHub's search API — cheaply, once per
# evaluation window rather than once per node per cycle the way gather-
# source-state.sh's own already-paginated fetch runs. The agent-ops#1165
# signature (requirement 34i read absence-from-digest as "closed" and
# false-cleared blocks past the newest hundred) recurring.
#
# The live query is bound to the matched digest row's own `ts` (a
# `created:<=<ts>` qualifier, GitHub search's date-range syntax) rather than
# an unbounded "right now" total: every `log_event` write already carries a
# `ts`, and without this bound a repo that creates issues/PRs quickly enough
# — this pipeline's own traffic, several per cycle — under-reads its own
# "live" total against a digest that is merely a few minutes old, which is
# drift, not truncation (agent-ops#1348).
pager_eval_digest_truncated() {
  local _fleet_nodes_json="$1" union_log_file="$2"
  [[ -f "$union_log_file" ]] || { printf '{"firing":false}'; return 0; }
  local gh latest
  gh="${PAGER_GH:-gh}"
  latest="$(jq -c -R -n '
    [ inputs | select(length > 0) | (fromjson? // empty)
      | select(.event == "source-state-digest" and (.ok // false) == true and (.repo // "") != "") ]
    | group_by(.repo) | map(sort_by(.ts) | last)
  ' < "$union_log_file" 2>/dev/null)"
  [[ -n "$latest" && "$latest" != "null" ]] || { printf '{"firing":false}'; return 0; }
  local row repo digest_issues digest_prs live_issues live_prs ts created_qualifier
  local hits=()
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    repo="$(jq -r '.repo' <<<"$row")"
    digest_issues="$(jq -r '.issues_count // 0' <<<"$row")"
    digest_prs="$(jq -r '.open_prs_count // 0' <<<"$row")"
    ts="$(jq -r '.ts // empty' <<<"$row")"
    [[ -n "$repo" ]] || continue
    created_qualifier=""
    [[ -n "$ts" ]] && created_qualifier="+created:<=$ts"
    live_issues="$("$gh" api "search/issues?q=repo:$repo+type:issue+state:open${created_qualifier}" --jq '.total_count' 2>/dev/null)"
    live_prs="$("$gh" api "search/issues?q=repo:$repo+type:pr+state:open${created_qualifier}" --jq '.total_count' 2>/dev/null)"
    [[ "$live_issues" =~ ^[0-9]+$ ]] || live_issues=""
    [[ "$live_prs" =~ ^[0-9]+$ ]] || live_prs=""
    if { [[ -n "$live_issues" ]] && (( live_issues > digest_issues )); } \
       || { [[ -n "$live_prs" ]] && (( live_prs > digest_prs )); }; then
      hits+=("$repo (digest issues=$digest_issues/live=${live_issues:-?}, digest open_prs=$digest_prs/live=${live_prs:-?})")
    fi
  done < <(jq -c '.[]' <<<"$latest" 2>/dev/null)
  if (( ${#hits[@]} > 0 )); then
    local joined
    joined="$(IFS='; '; printf '%s' "${hits[*]}")"
    jq -nc --arg ev "source-state digest undercounts a live paginated total (the #1165 signature): $joined" \
      '{firing: true, evidence: $ev}'
  else
    printf '{"firing":false}'
  fi
}

# pager_remedy_digest_truncated KEY EVIDENCE
# Pipeline act: log a `digest-truncation-veto` for each affected repo (parsed
# from EVIDENCE's own repo tokens — the live counts themselves are not
# re-derived here, since the veto is unconditional for the cycle regardless
# of the exact numbers) — lib/candidate-gather.sh checks for this event
# before trusting that repo's digest, refusing to act on its absence for the
# vetoed cycle, exactly as the issue's own remedy class states — then files,
# a durable record if the veto keeps recurring.
pager_remedy_digest_truncated() {
  local _key="$1" evidence="$2"
  local log_file="${PAGER_REMEDY_LOG_FILE:-}" node="${PAGER_REMEDY_NODE:-}" cycle="${PAGER_REMEDY_CYCLE:-}"
  [[ -n "$log_file" ]] || { printf 'no PAGER_REMEDY_LOG_FILE — could not veto this cycle'\''s clearances'; return 1; }
  local repos repo vetoed=0
  repos="$(grep -oE '[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+ \(digest' <<<"$evidence" 2>/dev/null \
    | sed 's/ (digest.*//' | sort -u)"
  while IFS= read -r repo; do
    [[ -n "$repo" ]] || continue
    pager_log_event "$log_file" "$node" "$cycle" "digest-truncation-veto" \
      "$(jq -nc --arg r "$repo" '{repo: $r}')"
    vetoed=$(( vetoed + 1 ))
  done <<<"$repos"
  printf 'vetoed this cycle'\''s work-gone clearances for %d repo(s) pending a healthy digest' "$vetoed"
}

# --- agent-ops#1280: landing and approval -----------------------------------

# pager_eval_landing_never_armed FLEET_NODES_JSON UNION_LOG_FILE
# Fires when a repository PAGER_EVAL_REPOS_JSON names at merge_autonomy
# agent-merges-routine or above logged at least one *countable*
# landing-refused event in the trailing PAGER_EVAL_LANDING_ARMED_WITHIN_DAYS
# (default 7) window but no landing-armed event in that same window — most
# often the #718 signature (see the evidence note below): refusals and zero
# armings because the refusal path itself (landing_protected_paths_hit's
# `gh api … -F`) was silently failing closed on every attempt. The
# landing-refused gate (never "no landing-armed event" alone) is deliberate:
# a repository with nothing ready to land in the window is not this
# incident, and would otherwise fire on every quiet repository configured at
# this level, forever. merge_autonomy here is the *configured* level
# (PAGER_EVAL_REPOS_JSON's own `merge_autonomy`, this file's header), never
# the live effective one — a per-repository merge-budget-freeze read this
# invariant declines to pay for on every evaluation, the same approximation
# `scripts/publish-dashboard.sh`'s own back-pressure card already makes
# (D18 WI-6) for an identical reason.
#
# "Countable" (issue #1992, amending both #718's own original diagnosis and
# #1352 item 2's broader proposal) discounts exactly one thing: a
# `protected-path-cooloff` refusal (lib/landing.sh gate 4.5) whose own
# cool-off window — `approved_at` plus `landing_cool_off_hours`, both
# embedded in the refusal's own `reason` text and parsed back out here, the
# same arithmetic `_landing_notice_eligible_at` already does — had not yet
# elapsed as of that refusal's own `ts`, never this evaluation's own `now`:
# the window is fixed the moment the refusal is logged, so judging it against
# whatever "now" happens to be when some later evaluation runs would make
# every merged-early cool-off look stuck once enough wall-clock time passes,
# which is exactly the 2026-10-15 amendment's own false-positive ("fires
# merely because the owner merged first") this arithmetic exists to silence.
# A repository whose every in-window refusal was logged while its own
# cool-off was still open is the Landing Gate waiting exactly as configured,
# not a failure; one carrying a refusal whose own `ts` postdates its stated
# window — the gate persisting past the cool-off's end — or that carries any
# other class alongside it, still fires — that is no longer "waiting", it is
# stuck. No other class is special-cased: a blanket exclusion of whole
# classes (`ineligible`/`autonomy-level`/`kill-switch`, as #1352 and an
# earlier draft of this fix both proposed) was rejected because it would also
# have hidden two real failures — a non-critical-tier gate 4.5 refusal
# (`protected-path-tier`) that never clears, and a `tier: empty` read gap
# that stops self-correcting — not merely this incident's own false
# positives.
#
# Evidence embeds each repository's own refusal-class histogram, grouped on
# each `landing-refused` event's own `class` field (never a `reason` parse —
# TD-PPagop-26082502's own defect, see `_LANDING_REFUSAL_CLASSES`'s header).
# The "(the #718 signature)" attribution is included only when that
# histogram actually names class `unknown` — #718 was a live GitHub read
# failing closed, a fact only that class asserts, and naming it
# unconditionally on a histogram made entirely of deterministic classes puts
# a false diagnosis into the remedy's own tech-debt issue (the #1352
# complaint, fixed here mechanically rather than narrated).
#
# The verdict's own `repos` field (agent-ops#3004) names exactly the $hits
# repos below, sorted — `_pager_evaluate_one`'s opt-in convention (see
# `pager_file`'s own REPO_SCOPE paragraph) for folding a repo-scoped
# invariant's firing repo(s) into its dedup item, so a fire naming a
# disjoint repo set never reuses another repo's already-open tracking issue.
pager_eval_landing_never_armed() {
  local _fleet_nodes_json="$1" union_log_file="$2"
  local repos_json="${PAGER_EVAL_REPOS_JSON:-}" days="${PAGER_EVAL_LANDING_ARMED_WITHIN_DAYS:-}"
  [[ "$days" =~ ^[0-9]+([.][0-9]+)?$ ]] || { printf '{"firing":false}'; return 0; }
  if [[ -z "$repos_json" ]] || ! jq -e 'type == "array"' <<<"$repos_json" >/dev/null 2>&1; then
    printf '{"firing":false}'; return 0
  fi
  [[ -f "$union_log_file" ]] || { printf '{"firing":false}'; return 0; }
  jq -c -R -n --argjson repos "$repos_json" --argjson days "$days" --argjson now "$(date -u +%s)" '
    def cooloff_elapsed($ev):
      ($ev.reason // "") as $r
      | if ($r | test("cool-off has [0-9.]+h remaining \\(approved [^,]+, landing_cool_off_hours=[0-9.]+\\)")) then
          ($r | capture("cool-off has [0-9.]+h remaining \\(approved (?<at>[^,]+), landing_cool_off_hours=(?<hrs>[0-9.]+)\\)")) as $m
          | ((try ($m.at | fromdateiso8601) catch null)) as $a
          | ((try ($ev.ts | fromdateiso8601) catch null)) as $evts
          | if $a == null or $evts == null then true
            else (($a + (($m.hrs | tonumber) * 3600)) <= $evts)
            end
        else true
        end;
    def is_countable($ev):
      if ($ev.class // "") == "protected-path-cooloff" then cooloff_elapsed($ev) else true end;
    (86400 * $days) as $window_s
    | [ inputs | select(length > 0) | (fromjson? // empty)
        | select(.event == "landing-armed" or .event == "landing-refused")
        | select((.repo // "") != "")
        | select((try (.ts | fromdateiso8601) catch null) != null)
        | select(($now - (.ts | fromdateiso8601)) <= $window_s) ] as $recent
    | ($recent | map(select(.event == "landing-armed"))) as $armed
    | ($recent | map(select(.event == "landing-refused"))) as $refused
    | ($repos | map(select((.merge_autonomy // "human") as $l
                    | ["agent-merges-routine", "agent-merges-all"] | index($l) != null))) as $eligible
    | ( [ $eligible[] as $r
          | ($r.slug) as $slug
          | ($refused | map(select(.repo == $slug))) as $repo_refused
          | ($repo_refused | map(select(is_countable(.)))) as $countable
          | select(($countable | length) > 0)
          | select(($armed | map(select(.repo == $slug)) | length) == 0)
          | ($repo_refused | group_by(.class // "unclassified")
             | map({class: (.[0].class // "unclassified"), count: length})
             | sort_by(-.count)) as $hist
          | {repo: $slug, refused: ($repo_refused | length),
             has_unknown: ($hist | any(.class == "unknown")),
             histogram: ($hist | map("\(.class): \(.count)") | join(", "))}
        ] ) as $hits
    | if ($hits | length) == 0 then {firing: false}
      else {firing: true, nodes: [], repos: ($hits | map(.repo) | sort),
            evidence: ("at merge_autonomy agent-merges-routine or above with zero landing-armed events in the trailing "
              + ($days | tostring) + " day(s) despite landing-refused activity"
              + (if ($hits | any(.has_unknown)) then " (the #718 signature)" else "" end) + ", on "
              + (($hits | map("\(.repo) (\(.refused) refusal(s); refusal-class histogram: \(.histogram))")) | join("; ")))}
      end
  ' < "$union_log_file" 2>/dev/null || printf '{"firing":false}'
}

# pager_remedy_landing_never_armed KEY EVIDENCE
# Pipeline act: files a `pw::type:tech-debt` issue against this pipeline's
# own repository (PAGER_REMEDY_REPO) — the reader (lib/landing.sh) lives
# here, never in a target repo, the identical reasoning
# pager_remedy_verdict_unanimous already states — naming the refusal-class
# histogram EVIDENCE already carries.
#
# The "#718 signature" diagnosis is only written when EVIDENCE itself
# already carries the "(the #718 signature)" attribution
# `pager_eval_landing_never_armed` conditioned on class `unknown` being
# present (issue #1992) — re-read from EVIDENCE rather than re-derived from
# the histogram a second time, so the two functions can never disagree about
# which firing earns the diagnosis. A fire made entirely of deterministic
# classes (a cool-off that outlasted its own window, a tier that never
# reached `critical`, …) gets the histogram and nothing more: a human still
# has everything needed to start from the right gate, without a false claim
# about which one actually failed.
#
# KEY's own item reference folds in PAGER_REMEDY_REPO_SCOPE (agent-ops#3004,
# `pager_file`'s own REPO_SCOPE paragraph) exactly as `pager_file`'s own
# `item` does, for the identical reason: without it, a later fire naming a
# disjoint repo set would dedup onto whichever repository's tech-debt issue
# this function already has open for KEY, rather than filing its own.
pager_remedy_landing_never_armed() {
  local key="$1" evidence="$2" repo="${PAGER_REMEDY_REPO:-}" repo_scope="${PAGER_REMEDY_REPO_SCOPE:-}"
  [[ -n "$repo" ]] || { printf 'no pager_repo configured — could not file the tech-debt issue'; return 1; }
  local item="pager-reader:$key" body_file created number
  [[ -n "$repo_scope" ]] && item="pager-reader:$key:$repo_scope"
  body_file="$(mktemp)"
  {
    printf 'A fleet-wide invariant fired: a repository configured at merge_autonomy agent-merges-routine or above armed no landing in pager_landing_armed_within_days despite refusal activity.\n\n'
    printf '%s\n\n' "$evidence"
    if [[ "$evidence" == *"(the #718 signature)"* ]]; then
      printf 'This is the #718 signature — a gate inside _landing_stage_attempt (most often landing_protected_paths_hit) failing closed on every attempt, refusing every landing regardless of merit. The refusal-class histogram above names which gate to start from.\n\n'
    fi
    printf -- '---\nFiled automatically by lib/pager.sh (issue #1280).\nref: %s\n' "$item"
  } > "$body_file"
  if created="$(_pager_create_issue "$repo" "$item" "pw::type:tech-debt" \
        "Pager: landing-never-armed fired ($evidence)" "$body_file" "")" && [[ -n "$created" ]]; then
    number="${created%%$'\t'*}"
    rm -f "$body_file"
    printf 'filed %s#%s (pw::type:tech-debt)' "$repo" "$number"
    return 0
  fi
  rm -f "$body_file"
  return 1
}

# pager_eval_landing_refused_unknown FLEET_NODES_JSON UNION_LOG_FILE
# Fires when landing-refused events of class `unknown` (each event's own
# `class` field — never a `reason` parse, TD-PPagop-26082502's own defect,
# see `_LANDING_REFUSAL_CLASSES`'s header — the fail-closed answer
# landing_eligible/landing_protected_path_controls_ok give when a live
# GitHub read could not even be attempted, never a deterministic ineligible)
# make up at least half of a trailing-24h window's landing-refused events,
# fleet-wide, with at least five. Caught: the #718 incident (72 of 115). The
# fraction and the floor are fixed, un-schema-backed constants —
# `pager_eval_review_pipeline_failing`'s own precedent (this file's header),
# for the identical reason it states: this class has not yet seen a second
# incident to tune them against.
pager_eval_landing_refused_unknown() {
  local _fleet_nodes_json="$1" union_log_file="$2"
  local min_events=5
  [[ -f "$union_log_file" ]] || { printf '{"firing":false}'; return 0; }
  jq -c -R -n --argjson now "$(date -u +%s)" --argjson min "$min_events" '
    86400 as $window_s
    | [ inputs | select(length > 0) | (fromjson? // empty)
        | select(.event == "landing-refused")
        | select((try (.ts | fromdateiso8601) catch null) != null)
        | select(($now - (.ts | fromdateiso8601)) <= $window_s) ] as $refusals
    | ($refusals | length) as $total
    | ($refusals | map(select((.class // "") == "unknown")) | length) as $unknown
    | if $total == 0 then {firing: false}
      elif ($unknown >= $min) and (($unknown * 2) >= $total)
      then {firing: true,
            evidence: ("\($unknown) of \($total) landing-refused event(s) fleet-wide in the trailing 24h are class \"unknown\" ("
              + (( ($unknown * 1000.0 / $total | round) / 10 ) | tostring) + "%) — at or above half, with at least \($min) events (the #718 signature)")}
      else {firing: false}
      end
  ' < "$union_log_file" 2>/dev/null || printf '{"firing":false}'
}

# pager_remedy_landing_refused_unknown KEY EVIDENCE
# Pipeline act: files a `pw::type:tech-debt` issue against this pipeline's
# own repository, on the identical terms pager_remedy_landing_never_armed
# already uses — the two invariants share one root cause class, and often
# fire together for the same incident.
pager_remedy_landing_refused_unknown() {
  local key="$1" evidence="$2" repo="${PAGER_REMEDY_REPO:-}"
  [[ -n "$repo" ]] || { printf 'no pager_repo configured — could not file the tech-debt issue'; return 1; }
  local item="pager-reader:$key" body_file created number
  body_file="$(mktemp)"
  {
    printf 'A fleet-wide invariant fired: at least half of a trailing 24h'\''s landing-refused events are class "unknown".\n\n'
    printf '%s\n\n' "$evidence"
    printf 'A refusal class of "unknown" (lib/landing.sh'\''s own vocabulary) means a live GitHub read the Landing Gate needed could not even be attempted — never a deterministic ineligible verdict. This is the #718 signature: a gate inside _landing_stage_attempt (most often landing_protected_paths_hit) failing closed on every attempt. Check the fleet log'\''s own landing-refused reasons for the affected repository(ies) directly.\n\n'
    printf -- '---\nFiled automatically by lib/pager.sh (issue #1280).\nref: %s\n' "$item"
  } > "$body_file"
  if created="$(_pager_create_issue "$repo" "$item" "pw::type:tech-debt" \
        "Pager: landing-refused-unknown fired ($evidence)" "$body_file" "")" && [[ -n "$created" ]]; then
    number="${created%%$'\t'*}"
    rm -f "$body_file"
    printf 'filed %s#%s (pw::type:tech-debt)' "$repo" "$number"
    return 0
  fi
  rm -f "$body_file"
  return 1
}

# _pager_ready_pr_candidates REPOS_JSON PR_LABEL CUTOFF_HOURS [CONFIG_KEY] ->
# one "<repo>\t<number>\t<url>\t<head>" line per open, non-draft, PR_LABEL
# pull request, in every repo REPOS_JSON names, whose own `createdAt` is
# older than CUTOFF_HOURS and whose `reviewDecision` names no terminal
# review at all (empty or `REVIEW_REQUIRED`) — a superset of "no standing
# *App* review" specific enough in practice, since a third party reviewing
# an autonomous pipeline's own pull request ahead of the Approver is not the
# ordinary case this invariant needs to rule out, and reading it straight off
# the one `gh pr list` call every candidate repository needs anyway costs no
# further per-pull-request API call the way a live per-pull-request read
# (`landing_approver_standing_review_at`, which additionally needs the
# Approver App's own login) would. CONFIG_KEY, defaulted to the generic
# parameter name below, names the actual config.schema.json key CUTOFF_HOURS
# was read from, so an empty-cutoff warning (below) points a human at the
# setting to fix rather than at this function's own local parameter name.
_pager_ready_pr_candidates() {
  local repos_json="$1" pr_label="$2" cutoff_hours="$3" config_key="${4:-cutoff_hours}"
  local gh cutoff repo open
  gh="${PAGER_GH:-gh}"
  cutoff="$(jq -n -r --arg h "$cutoff_hours" \
    '(now - ($h|tonumber)*3600) | strftime("%Y-%m-%dT%H:%M:%SZ")' 2>/dev/null || true)"
  if [[ -z "$cutoff" ]]; then
    # PAGER_REMEDY_LOG_FILE/NODE/CYCLE: the same documented-exception plain
    # variables `_pager_evaluate_one` sets before calling EVAL_FN (lib/pager.sh's
    # own header) — the only way this eval-path helper can reach a log file at
    # all. Empty when sourced outside that call (e.g. by the test suite calling
    # this directly): `pager_log_event`'s own `>> "$log_file" 2>/dev/null || true`
    # then silently writes nothing rather than failing.
    pager_log_event "${PAGER_REMEDY_LOG_FILE:-}" "${PAGER_REMEDY_NODE:-}" "${PAGER_REMEDY_CYCLE:-}" "warning" \
      "$(jq -nc --arg k "$config_key" --arg v "$cutoff_hours" --arg fn "_pager_ready_pr_candidates" \
        --arg d "empty cutoff computed from $config_key=$cutoff_hours in _pager_ready_pr_candidates — the pr-unreviewed pager invariant is skipped this evaluation" \
        '{detail: $d, key: $k, value: $v, fn: $fn}')"
    return 0
  fi
  while IFS= read -r repo; do
    [[ -n "$repo" ]] || continue
    open="$("$gh" pr list -R "$repo" --state open --label "$pr_label" \
      --json number,url,isDraft,reviewDecision,createdAt,headRefOid --limit 200 2>/dev/null || true)"
    jq -e 'type == "array"' <<<"$open" >/dev/null 2>&1 || continue
    jq -r --arg cutoff "$cutoff" --arg repo "$repo" '
      .[] | select(.isDraft | not)
      | select(((.reviewDecision // "") == "") or ((.reviewDecision // "") == "REVIEW_REQUIRED"))
      | select((.createdAt // "") != "" and .createdAt < $cutoff)
      | [$repo, (.number | tostring), .url, (.headRefOid // "")] | @tsv
    ' <<<"$open" 2>/dev/null
  done < <(jq -r '.[].slug' <<<"$repos_json" 2>/dev/null)
}

# _pager_pr_unreviewed_candidates REPOS_JSON PR_LABEL CUTOFF_HOURS
#                                  UNION_LOG_FILE -> the same TSV shape as
# _pager_ready_pr_candidates, narrowed to the pull requests requirement 46's
# own unreviewed trigger (agent-ops#890) has never had a real review event
# for: no approver-verdict, no warning naming it, and no
# approver-unreviewed-engaged event that reached a verdict (`result:
# "posted"` or `"unposted"`) anywhere in UNION_LOG_FILE. Never merely
# stale — total silence or a never-finished attempt, the #1081 signature (a
# sweep that returned before it ever reached its own unreviewed-trigger
# loop, logging nothing at all about why).
#
# Deliberately NOT disqualifying: an approver-unreviewed-engaged event whose
# `result` is anything else (`unavailable-no-engage`, `unavailable-killed`,
# `unavailable-clone`, …) — an attempt that never reached a verdict,
# including pager_remedy_pr_unreviewed's own write (below, always
# `unavailable-no-engage`), never a real review. Excluding on that event
# regardless of result made this invariant circular against the #1081
# incident it exists to catch, since the remedy's own first run then erased
# the pull request from every later evaluation's candidate set regardless
# of whether anyone had actually reviewed it, auto-retiring the page while
# the pull request stayed exactly as stranded (#1351). The framework's own
# fired:true transition-only no-op (lib/pager.sh's pager_evaluate) is what
# then keeps a continuing candidate from re-filing a second issue or
# re-running the remedy every cycle — no bespoke exclusion needed here for
# that.
#
# Disqualifying on `posted`/`unposted` (and not on anything else) mirrors
# agent-ops#988's own restale-sweep guard (lib/approver.sh:2146,
# `[[ "$last_result" != "posted" && "$last_result" != "unposted" ]] ||
# continue`): a pull request whose real engagement reached a verdict it
# could not post (`unposted`) is one that guard is deliberately holding
# from re-engagement, so it must not become a pr-unreviewed candidate
# either — the pager's own remedy logging a fresh, unrelated
# `unavailable-no-engage` event for it would otherwise flip
# `approver_unreviewed_prior_engagement`'s reported `last_result` and
# silently lift that hold.
#
# Shared by the eval and remedy functions below, the same "one listing,
# never re-derived twice" discipline every other invariant here follows.
_pager_pr_unreviewed_candidates() {
  local repos_json="$1" pr_label="$2" cutoff_hours="$3" union_log_file="$4"
  [[ -n "$repos_json" && -n "$pr_label" ]] || return 0
  if [[ ! "$cutoff_hours" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    pager_log_event "${PAGER_REMEDY_LOG_FILE:-}" "${PAGER_REMEDY_NODE:-}" "${PAGER_REMEDY_CYCLE:-}" "warning" \
      "$(jq -nc --arg k "approver_unreviewed_engage_after_hours" --arg v "$cutoff_hours" \
        --arg fn "_pager_pr_unreviewed_candidates" \
        --arg d "schema-illegal cutoff approver_unreviewed_engage_after_hours=$cutoff_hours in _pager_pr_unreviewed_candidates — the pr-unreviewed pager invariant is skipped this evaluation" \
        '{detail: $d, key: $k, value: $v, fn: $fn}')"
    return 0
  fi
  local raw touched='[]'
  raw="$(_pager_ready_pr_candidates "$repos_json" "$pr_label" "$cutoff_hours" \
    "approver_unreviewed_engage_after_hours")"
  [[ -n "$raw" ]] || return 0
  if [[ -f "$union_log_file" ]]; then
    touched="$(jq -c -R -n '
      [ inputs | select(length > 0) | (fromjson? // empty)
        | select(.event == "approver-verdict" or .event == "warning"
            or (.event == "approver-unreviewed-engaged"
                and (.result == "posted" or .result == "unposted")))
        | (.pr_url // empty) | select(. != "") ] | unique
    ' < "$union_log_file" 2>/dev/null)"
    [[ -n "$touched" ]] || touched='[]'
  fi
  jq -R -r --argjson touched "$touched" '
    (split("\t")) as $f
    | select(($f | length) == 4)
    | select(($touched | index($f[2])) == null)
    | $f | @tsv
  ' <<<"$raw" 2>/dev/null
}

# pager_eval_pr_unreviewed FLEET_NODES_JSON UNION_LOG_FILE
# Fires when at least one ready, non-draft, PAGER_EVAL_PR_LABEL pull request,
# older than PAGER_EVAL_APPROVER_UNREVIEWED_ENGAGE_AFTER_HOURS (requirement
# 46's own cutoff, reused rather than duplicated), carries no standing
# review, no approver-verdict, no Approver warning and no engagement that
# ever reached a verdict — requirement 46's own unreviewed trigger never
# having run for it even once, or never having finished when it did (an
# engagement killed mid-flight, or one that could not clone, logs an
# `approver-unreviewed-engaged` event but reaches no verdict, so the pull
# request is as unreviewed as one the trigger never touched). Caught: PR #1059,
# stranded when the kill-switch read failed closed with no log line (#1081)
# — exactly the silent skip this invariant is built to notice from outside
# the sweep that skipped. Keeps firing even after the remedy below has
# logged its own approver-unreviewed-engaged event for the pull request —
# that event is not a real review, so it must not clear the page while the
# pull request stays genuinely unreviewed (#1351); the framework's own
# fired:true no-op is what keeps this from re-filing or re-remedying every
# cycle once it has. Clears only once a standing review, an approver-verdict,
# a warning, or a real engagement that reached a verdict (`result: "posted"`
# or `"unposted"`) actually lands for it.
pager_eval_pr_unreviewed() {
  local _fleet_nodes_json="$1" union_log_file="$2"
  local repos_json="${PAGER_EVAL_REPOS_JSON:-}" pr_label="${PAGER_EVAL_PR_LABEL:-}" \
        hours="${PAGER_EVAL_APPROVER_UNREVIEWED_ENGAGE_AFTER_HOURS:-}"
  local hits
  hits="$(_pager_pr_unreviewed_candidates "$repos_json" "$pr_label" "$hours" "$union_log_file")"
  [[ -n "$hits" ]] || { printf '{"firing":false}'; return 0; }
  jq -Rsc '
    (split("\n") | map(select(length > 0) | split("\t")) | map({repo: .[0], number: .[1]})) as $rows
    | {firing: true, nodes: [],
       evidence: ("\($rows | length) ready pull request(s) with no standing review, no approver-verdict, no Approver warning and no engagement that ever reached a verdict — requirement 46'\''s own unreviewed trigger (agent-ops#890) never ran for them, or never finished when it did (the #1081 signature): "
         + ($rows | map("\(.repo)#\(.number)") | join(", ")))}
  ' <<<"$hits" 2>/dev/null || printf '{"firing":false}'
}

# pager_remedy_pr_unreviewed KEY EVIDENCE
# Pipeline act: re-derives the same candidate set (never parses EVIDENCE's
# own prose, `pager_remedy_page_outlived_item`'s own terms) and, for each,
# logs the identical `approver-unreviewed-engaged` event requirement 46's own
# sweep would (`result: "unavailable-no-engage"` — truthful, since this
# framework has no clone or model credential with which to even attempt a
# real engagement, let alone post a review, the same host-independence this
# issue's own compatibility note requires; agent-ops#3019 split the sweep's
# own single `unavailable` into three, of which this is the one that always
# applies here — this framework's own engagement never starts, so it is
# never the `unavailable-killed` a model process actually running could be).
# Logging it is the "enqueue" the issue's own remedy text asks for: it starts
# the escalate clock `_approver_restale_sweep_repo` reads
# (`approver_unreviewed_prior_engagement`) for a pull request that clock had
# never started for at all, so the very next ordinary sweep — any node, its
# own next cycle, needing no signal from here to run — either posts a real
# review or, once `approver_restale_escalate_after_hours` passes from this
# logged engagement, escalates to `enabler_assignee` itself: the "file if a
# second window passes" half of the issue's own remedy text, performed by
# the sweep this remedy hands the baton to rather than reimplemented here.
# This write does NOT remove the pull request from a later evaluation's own
# candidate set (#1351) — _pager_pr_unreviewed_candidates disqualifies on a
# real review signal (approver-verdict/warning) or on a real engagement
# that reached a verdict (`result: "posted"`/`"unposted"`), never on this
# remedy's own `unavailable-no-engage` write, so the page this remedy was
# run for stays fired until one of those actually lands.
pager_remedy_pr_unreviewed() {
  local _key="$1" _evidence="$2"
  local repos_json="${PAGER_EVAL_REPOS_JSON:-}" pr_label="${PAGER_EVAL_PR_LABEL:-}" \
        hours="${PAGER_EVAL_APPROVER_UNREVIEWED_ENGAGE_AFTER_HOURS:-}" \
        union_log_file="${PAGER_REMEDY_UNION_LOG_FILE:-}" log_file="${PAGER_REMEDY_LOG_FILE:-}" \
        node="${PAGER_REMEDY_NODE:-}" cycle="${PAGER_REMEDY_CYCLE:-}"
  [[ -n "$log_file" ]] || { printf 'no PAGER_REMEDY_LOG_FILE — nothing to enqueue'; return 1; }
  local hits repo number url head engaged=0
  hits="$(_pager_pr_unreviewed_candidates "$repos_json" "$pr_label" "$hours" "$union_log_file")"
  while IFS=$'\t' read -r repo number url head; do
    [[ -n "$url" ]] || continue
    pager_log_event "$log_file" "$node" "$cycle" "approver-unreviewed-engaged" \
      "$(jq -nc --arg u "$url" --arg r "$repo" --arg h "$head" \
        '{pr_url: $u, repo: $r, head: $h, result: "unavailable-no-engage"}')"
    engaged=$(( engaged + 1 ))
  done <<<"$hits"
  printf 'enqueued %d ready pull request(s) into requirement 46'\''s own retry/escalate memory (approver-unreviewed-engaged, result: unavailable-no-engage)' "$engaged"
}

# --- Issue #3138 rule 5: approver-liveness-stale -----------------------------

# _pager_approver_liveness_stale_candidates REPOS_JSON PR_LABEL STALE_DAYS
#                                            UNION_LOG_FILE -> "<repo>\t
# <number>\t<url>\t<last_touch_ts>" lines, one per ready, non-draft, PR_LABEL
# pull request whose own most recent Approver engagement is older than
# STALE_DAYS, *while* some other pull request's own engagement landed inside
# that same window — the liveness proof this invariant exists to require
# (see the module header above for why). "Most recent Approver engagement"
# is the latest of `approver-verdict`, `approver-unreviewed-engaged` or
# `approver-restale-unposted-engaged` logged anywhere in UNION_LOG_FILE for
# the pull request's own `pr_url`; a pull request with none at all is
# pr-unreviewed's own candidate, not this one (`select($last != ""`) below),
# so the two invariants never double-fire on the same silence. Never fires
# at all when nothing shows Approver activity inside the window for *any*
# pull request — the recoverable reading of "the whole mechanism looks dark"
# is "say nothing new", since every other invariant already owns that
# broader class (a credits refusal, a node gone stale); this one exists
# only for the pull request a demonstrably live Approver still missed.
_pager_approver_liveness_stale_candidates() {
  local repos_json="$1" pr_label="$2" stale_days="$3" union_log_file="$4"
  [[ -n "$repos_json" && -n "$pr_label" ]] || return 0
  [[ -f "$union_log_file" ]] || return 0
  if [[ ! "$stale_days" =~ ^[0-9]+([.][0-9]+)?$ ]] || ! awk -v d="$stale_days" 'BEGIN{exit !(d>0)}' 2>/dev/null; then
    pager_log_event "${PAGER_REMEDY_LOG_FILE:-}" "${PAGER_REMEDY_NODE:-}" "${PAGER_REMEDY_CYCLE:-}" "warning" \
      "$(jq -nc --arg k "pager_approver_liveness_stale_days" --arg v "$stale_days" \
        --arg fn "_pager_approver_liveness_stale_candidates" \
        --arg d "schema-illegal or non-positive pager_approver_liveness_stale_days=$stale_days in _pager_approver_liveness_stale_candidates — the approver-liveness-stale pager invariant is skipped this evaluation" \
        '{detail: $d, key: $k, value: $v, fn: $fn}')"
    return 0
  fi
  local raw stale_cutoff last_touch recent_activity
  raw="$(_pager_ready_pr_candidates "$repos_json" "$pr_label" 0 "pager_approver_liveness_stale_days")"
  [[ -n "$raw" ]] || return 0
  stale_cutoff="$(jq -n -r --arg d "$stale_days" \
    '(now - ($d|tonumber)*86400) | strftime("%Y-%m-%dT%H:%M:%SZ")' 2>/dev/null || true)"
  [[ -n "$stale_cutoff" ]] || return 0
  last_touch="$(jq -c -R -n '
    [ inputs | select(length > 0) | (fromjson? // empty)
      | select(.event == "approver-verdict" or .event == "approver-unreviewed-engaged"
               or .event == "approver-restale-unposted-engaged")
      | select((.pr_url // "") != "" and (.ts // "") != "")
      | {pr_url: .pr_url, ts} ]
    | group_by(.pr_url) | map({pr_url: .[0].pr_url, last_ts: (map(.ts) | max)})
  ' < "$union_log_file" 2>/dev/null)"
  [[ -n "$last_touch" ]] || last_touch='[]'
  recent_activity="$(jq -r --arg c "$stale_cutoff" '[.[] | select(.last_ts >= $c)] | length' \
    <<<"$last_touch" 2>/dev/null || echo 0)"
  [[ "$recent_activity" =~ ^[0-9]+$ ]] && (( recent_activity > 0 )) || return 0
  jq -R -r --argjson touch "$last_touch" --arg cutoff "$stale_cutoff" '
    (split("\t")) as $f
    | select(($f | length) == 4)
    | ($f[2]) as $url
    | (($touch | map(select(.pr_url == $url)) | first | .last_ts) // "") as $last
    | select($last != "" and $last < $cutoff)
    | [$f[0], $f[1], $f[2], $f[3], $last] | @tsv
  ' <<<"$raw" 2>/dev/null
}

# pager_eval_approver_liveness_stale FLEET_NODES_JSON UNION_LOG_FILE
# Issue #3138 rule 5: fires when at least one ready, non-draft,
# PAGER_EVAL_PR_LABEL pull request's own most recent Approver engagement is
# older than PAGER_EVAL_APPROVER_LIVENESS_STALE_DAYS while the Approver
# demonstrably engaged some *other* pull request inside that same window —
# the gap neither requirement 46's own escalation clocks (rule 1/3's own
# fix, lib/approver.sh) nor pr-unreviewed above would catch on their own:
# a stuck pull request re-escalating every cycle on a frozen first-
# engagement timestamp still carries an old approver-unreviewed-engaged
# event, which is exactly what kept pr-unreviewed from ever firing for
# agent-ops#3137/#3034's own six (#2979, #2980, #2981, #2982, #2985,
# #3016) between 2026-12-06 (the credits outage's own fix, #3036) and
# 2026-12-19 (a human sweep's own by-hand release).
pager_eval_approver_liveness_stale() {
  local _fleet_nodes_json="$1" union_log_file="$2"
  local repos_json="${PAGER_EVAL_REPOS_JSON:-}" pr_label="${PAGER_EVAL_PR_LABEL:-}" \
        days="${PAGER_EVAL_APPROVER_LIVENESS_STALE_DAYS:-}"
  local hits
  hits="$(_pager_approver_liveness_stale_candidates "$repos_json" "$pr_label" "$days" "$union_log_file")"
  [[ -n "$hits" ]] || { printf '{"firing":false}'; return 0; }
  jq -Rsc '
    (split("\n") | map(select(length > 0) | split("\t")) | map({repo: .[0], number: .[1], last: .[4]})) as $rows
    | {firing: true, nodes: [],
       evidence: ("\($rows | length) ready pull request(s) with no Approver engagement for the configured window while the Approver engaged other targets in it (issue #3138 rule 5): "
         + ($rows | map("\(.repo)#\(.number) (last touched \(.last))") | join(", ")))}
  ' <<<"$hits" 2>/dev/null || printf '{"firing":false}'
}

# pager_remedy_approver_liveness_stale KEY EVIDENCE
# Pipeline act: the identical remedy pr-unreviewed's own `pager_remedy_pr_
# unreviewed` applies — re-derive the same candidates and log a synthetic
# `approver-unreviewed-engaged` event (`result: "unavailable-no-engage"`)
# for each, restarting the per-pull-request clock
# `approver_unreviewed_prior_engagement`/`approver_unreviewed_verdict_prior_
# engagement` read. The ordinary sweep (any node, its own next cycle) then
# either posts a real review or, once a verdict-reaching engagement of its
# own ages past `approver_restale_escalate_after_hours` (rule 1), escalates
# for real — this never escalates or posts anything itself.
pager_remedy_approver_liveness_stale() {
  local _key="$1" _evidence="$2"
  local repos_json="${PAGER_EVAL_REPOS_JSON:-}" pr_label="${PAGER_EVAL_PR_LABEL:-}" \
        days="${PAGER_EVAL_APPROVER_LIVENESS_STALE_DAYS:-}" \
        union_log_file="${PAGER_REMEDY_UNION_LOG_FILE:-}" log_file="${PAGER_REMEDY_LOG_FILE:-}" \
        node="${PAGER_REMEDY_NODE:-}" cycle="${PAGER_REMEDY_CYCLE:-}"
  [[ -n "$log_file" ]] || { printf 'no PAGER_REMEDY_LOG_FILE — nothing to enqueue'; return 1; }
  local hits repo number url head engaged=0
  hits="$(_pager_approver_liveness_stale_candidates "$repos_json" "$pr_label" "$days" "$union_log_file")"
  # The fifth field (the stale last-touch timestamp) is evidence for the
  # eval function's own verdict, not something this remedy needs — read and
  # discarded along with anything else a future field would add, the same
  # "ignore the rest" `read` already does for any line with more fields than
  # names.
  while IFS=$'\t' read -r repo number url head _; do
    [[ -n "$url" ]] || continue
    pager_log_event "$log_file" "$node" "$cycle" "approver-unreviewed-engaged" \
      "$(jq -nc --arg u "$url" --arg r "$repo" --arg h "$head" \
        '{pr_url: $u, repo: $r, head: $h, result: "unavailable-no-engage"}')"
    engaged=$(( engaged + 1 ))
  done <<<"$hits"
  printf 'enqueued %d stale pull request(s) into requirement 46'\''s own retry/escalate memory (approver-unreviewed-engaged, result: unavailable-no-engage)' "$engaged"
}

# --- agent-ops#1641/#1647: void-extract retirement --------------------------

# pager_eval_void_extract_nearing_arg_max_cap FLEET_NODES_JSON UNION_LOG_FILE
# Fires when lib/candidate-gather.sh's own void-extract-size `warning` (its
# `detail` containing "the 131072-byte MAX_ARG_STRLEN cap", under either the
# "approaching" or "exceeded" wording the warning escalates between as the
# extract's size changes)
# appears anywhere in the trailing 24h — the same signature agent-ops#1641
# found only because a human happened to read sampled log lines, twice,
# after the retirement path requirements 34k/34n describe had already
# run. A single occurrence is enough to file: that warning already embeds
# its own safety margin (it fires once the extract passes 100,000 of the
# 131,072-byte MAX_ARG_STRLEN cap), so waiting for a second one before
# paging is exactly the "wait for confirmation" delay that let the
# 2026-08-12 fleet-wide livelock reach every node before anyone noticed. The
# 24h trailing window, not "ever", is what lets this clear on its own once
# retirement genuinely catches the extract back up: the warning only logs
# while the condition holds, so there is no later event to read as
# "cleared", and ageing the last sighting out of the window is the same
# technique escalation-burst and landing-never-armed already use for exactly
# that reason.
#
# Reports the matched warning's own `detail` as evidence verbatim — it
# already names the byte/entry counts and points at void_retire_after_days
# and requirements 34k/34n, so no further parsing is needed — and the
# logging node, if any, as `nodes` for the dashboard's own node-card badge.
# Registered `owner-only` (agent-ops#1647's own direction): confirming
# whether `retire_void_items`'s callers are actually actioning retirable
# entries, or choosing between lowering `void_retire_after_days` and
# raising this warning's own byte margin, is a human/Enabler judgement call
# this pipeline cannot make for itself (agent-ops#1641's own audit).
pager_eval_void_extract_nearing_arg_max_cap() {
  local _fleet_nodes_json="$1" union_log_file="$2"
  [[ -f "$union_log_file" ]] || { printf '{"firing":false}'; return 0; }
  jq -c -R -n --argjson now "$(date -u +%s)" '
    86400 as $w
    | [ inputs | select(length > 0) | (fromjson? // empty)
        | select(.event == "warning"
                 and ((.detail // "") | contains("the 131072-byte MAX_ARG_STRLEN cap")))
        | select((try (.ts | fromdateiso8601) catch null) != null)
        | select(($now - (.ts | fromdateiso8601)) <= $w) ] as $hits
    | if ($hits | length) == 0 then {firing: false}
      else
        ($hits | sort_by(.ts) | last) as $latest
        | {firing: true, evidence: $latest.detail,
           nodes: (if ($latest.node // "") == "" then [] else [$latest.node] end)}
      end
  ' < "$union_log_file" 2>/dev/null || printf '{"firing":false}'
}

# pager_eval_void_retirement_stalled FLEET_NODES_JSON UNION_LOG_FILE
# Fires when the void extract's own size warning (the same signature
# `pager_eval_void_extract_nearing_arg_max_cap` above reads, within the
# identical 24h recency window — "is the symptom currently visible") is
# present, *and* no `void-retired` event has been logged fleet-wide for
# PAGER_EVAL_VOID_RETIREMENT_STALL_HOURS (agent-ops#3047). The size invariant
# above watches the symptom alone, and cannot tell "retirement is losing the
# accrual race" from "retirement has stopped dead" — both read identically as
# a large, warning extract. This watches the mechanism instead: while the
# extract is large enough to warn about, a working retirement sweep should
# still be producing `void-retired` events periodically (it runs every cycle,
# per repo, over whatever unretired residue the extract carries), so a long
# silence from it is itself diagnostic, not merely slow progress. This is
# exactly the gap that let the act-on-void sweep's 2026-10-12 stall go
# unnoticed for roughly eight weeks: every component reported success
# throughout (the sweep script exited 0, the caller's `|| true` discarded
# it — lib/candidate-gather.sh's own act-on-void block, right beside this
# invariant's sibling `warning` added for the same issue), and `void-retired`
# fell silent while the extract's own warning kept firing unchanged.
#
# No void-retired event *ever* recorded (the fleet's whole history carries
# none) counts as stalled the same as one merely too old to be within the
# window — both leave this invariant with nothing to call "recent" — so a
# fresh fleet whose extract is already large from its very first cycle is not
# exempted by having no history to compare against.
#
# PAGER_EVAL_VOID_RETIREMENT_STALL_HOURS unset, empty, non-numeric or zero
# means "not configured" and never fires, the same convention every other
# PAGER_EVAL_* threshold here uses. Registered `owner-only` (the same
# reasoning as `void-extract-nearing-arg-max-cap`, which this invariant is a
# companion to, not a replacement for — both are registered side by side):
# whether `close-void-github-items.sh` itself is broken, timing out, or
# simply has nothing actionable this cycle is a human/Enabler judgement call,
# not one this invariant tries to make — it only says "the mechanism has gone
# quiet while the symptom it should be fixing is still visible".
#
# Both event types are selected inside the stream comprehension rather than
# collected first and filtered after, the same shape every sibling invariant
# here uses: the union this reads is measured in hundreds of megabytes
# (`pager_evaluate`'s own header), and jq holds a decoded object far larger
# than the line it came from, so an unfiltered `[ inputs ]` would materialise
# the whole fleet's history once per GitHub tick.
pager_eval_void_retirement_stalled() {
  local _fleet_nodes_json="$1" union_log_file="$2"
  local stall_hours="${PAGER_EVAL_VOID_RETIREMENT_STALL_HOURS:-}"
  [[ "$stall_hours" =~ ^[0-9]+([.][0-9]+)?$ ]] || { printf '{"firing":false}'; return 0; }
  awk -v h="$stall_hours" 'BEGIN { exit !(h > 0) }' 2>/dev/null \
    || { printf '{"firing":false}'; return 0; }
  [[ -f "$union_log_file" ]] || { printf '{"firing":false}'; return 0; }
  local stall_seconds
  stall_seconds="$(awk -v h="$stall_hours" 'BEGIN { printf "%d", h * 3600 }')"
  jq -c -R -n --argjson now "$(date -u +%s)" --argjson stall "$stall_seconds" \
    --argjson stall_hours "$stall_hours" '
    86400 as $size_w
    | [ inputs | select(length > 0) | (fromjson? // empty)
        | select(.event == "void-retired"
                 or (.event == "warning"
                     and ((.detail // "") | contains("the 131072-byte MAX_ARG_STRLEN cap"))))
        | select((try (.ts | fromdateiso8601) catch null) != null) ] as $all
    | ($all | map(select(.event == "warning"))
       | map(select(($now - (.ts | fromdateiso8601)) <= $size_w))) as $size_hits
    | ($all | map(select(.event == "void-retired"))) as $retired
    | if ($size_hits | length) == 0 then {firing: false}
      else
        ($size_hits | sort_by(.ts) | last) as $latest_size
        | (if ($retired | length) == 0 then null
           else ($retired | sort_by(.ts) | last | .ts | fromdateiso8601) end) as $latest_retired_ts
        | (if $latest_retired_ts == null then null else ($now - $latest_retired_ts) end) as $age
        | if ($age == null) or ($age > $stall) then
            {firing: true,
             evidence: ("no void-retired event fleet-wide for over " + ($stall_hours | tostring)
                        + "h (pager_void_retirement_stall_hours) while the void extract'\''s own size warning is active: "
                        + $latest_size.detail
                        + (if $age == null then "; no void-retired event has ever been logged"
                           else "; the last one was " + (($age / 3600) | floor | tostring) + "h ago" end)),
             nodes: (if ($latest_size.node // "") == "" then [] else [$latest_size.node] end)}
          else {firing: false}
          end
      end
  ' < "$union_log_file" 2>/dev/null || printf '{"firing":false}'
}

# pager_register_builtin_invariants [STALE_FILE_AFTER_MINUTES] \
#                                    [CYCLE_INTERVAL_MINUTES]
# Register every built-in invariant above with lib/pager.sh's own registry.
# Not top-level code (see this file's header). STALE_FILE_AFTER_MINUTES —
# `pager_stale_file_after_minutes` (config.schema.json), default 180 when
# omitted — is node-stale's own per-key override of the framework's ordinary
# `pager_min_firing_minutes` hysteresis (lib/pager.sh's `pager_register`,
# fifth argument): the fact behind node-stale is itself already slow-forming
# (a publication age past 2× node_stale_after_minutes), so filing waits far
# longer than the framework's own blip-sized default before opening a
# tracking issue.
#
# CYCLE_INTERVAL_MINUTES — `schedule.cycle_interval_minutes`, omitted by a
# caller that only wants the list of registered keys — sets firing-missed's
# own override the same way, and for the opposite reason: its fact forms
# *instantly* at a moment when it means nothing. A node promoted from
# standby to active has a newest cycle event as old as its demotion, so the
# invariant fires the instant the promotion is published, and keeps firing
# until the node's first tick comes round — up to one whole interval away,
# plus the time a peer needs to see that tick (state-sync fetches every 7
# minutes). Filing waits that out: one interval plus fifteen minutes, so the
# first `cycle-start` clears the candidate before any page is written, while
# a scheduler that has genuinely dropped a firing keeps the fact true across
# the window and is filed as before (agent-ops#1686's own second edge — the
# exemption fixes the standby that never cycles, this fixes the standby that
# has just been told to). Omitted, or not a number, falls through to the
# framework's own `pager_min_firing_minutes` exactly as before.
#
# Each registration is followed by its declaration of the event types its
# EVAL_FN reads from UNION_LOG_FILE (`pager_declare_events`, lib/pager.sh),
# which is what `_pager_evaluate_one` reduces the union to before the
# evaluation runs (agent-ops#2429). A key declared with no types reads
# nothing from the union (it reads the heartbeats, GitHub, or the review
# union through PAGER_EVAL_REVIEW_UNION_LOG_FILE instead) and gets an empty
# file. The
# declaration names every type the EVAL_FN's own program reads and every
# type a helper it calls reads. `test/union-stream.test.sh` checks the
# declaration against the program text, and because its checker cannot
# follow a call, its `pager_program_of` appends the named helpers' bodies
# (and the two jq definitions they read through) to that text by hand — so
# a helper added to an invariant later must be added there too, and each
# is listed in the comment beside its declaration — while
# `test/pager-invariants.test.sh`'s whole-fixture-against-reduced-fixture
# comparison is the second net, which catches a type neither body shows. A
# type missed in the declaration makes the invariant silently see nothing
# of it.
pager_register_builtin_invariants() {
  local stale_file_after_minutes="${1:-180}" cycle_interval_minutes="${2:-}"
  local firing_missed_file_after=""
  if [[ "$cycle_interval_minutes" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    # Rounded up: the window is a floor to clear a promotion, not a budget.
    firing_missed_file_after="$(awk -v i="$cycle_interval_minutes" \
      'BEGIN { v = i + 15; printf "%d", (v == int(v) ? v : int(v) + 1) }')"
  fi
  # Reads fleet_nodes_json alone.
  pager_register verdict-unanimous pager_eval_verdict_unanimous \
    pipeline-act pager_remedy_verdict_unanimous
  pager_declare_events verdict-unanimous
  # Reads fleet_nodes_json alone, same remedy as verdict-unanimous — both
  # file a pw::type:tech-debt issue against the reader, and the remedy
  # function is already generic over KEY/EVIDENCE.
  pager_register viewer-probe-unanimous pager_eval_viewer_probe_unanimous \
    pipeline-act pager_remedy_verdict_unanimous
  pager_declare_events viewer-probe-unanimous
  # Reads GitHub alone (PAGER_EVAL_REPO, lib/pager.sh's documented exception).
  pager_register page-outlived-item pager_eval_page_outlived_item \
    pipeline-act pager_remedy_page_outlived_item
  pager_declare_events page-outlived-item
  pager_register firing-missed pager_eval_firing_missed owner-only \
    "A node the fleet expects to be cycling appears to have had a firing dropped outright (the union log carries neither a cycle-start nor a cycle-skipped recent enough, and no cycle-start of its own is left unmatched by a cycle-end within the four-hour bound) rather than merely still running a long cycle — a cycle-skipped would itself have proved the scheduler ticked and deferred to a held lock. Check the node's own cron/supercronic logs and crontab directly — on Kubernetes, check for a concurrencyPolicy: Forbid skip. The evidence above carries this node's own recent cycle-duration histogram. A node whose published role is a standby's is never named here: requirement 2.4 stops its ticks before the log, so there is nothing in the union log to judge it by in either direction, and a standby whose scheduler has stopped is invisible until it is promoted (agent-ops#1788). If this page names a node you have just promoted, its first cycle will clear it; if it names one you then demote, the page is closed as cleared, because the fleet has stopped expecting cycles from it." \
    "$firing_missed_file_after"
  pager_declare_events firing-missed cycle-start cycle-end cycle-skipped
  # node-stale, updater-stuck, dashboard-unreadable and memory-cgroup read
  # fleet_nodes_json alone; review-pipeline-failing reads the review union
  # through PAGER_EVAL_REVIEW_UNION_LOG_FILE and ignores UNION_LOG_FILE.
  pager_register node-stale pager_eval_node_stale owner-only \
    "This node has not confirmed a publication into the shared state for over twice node_stale_after_minutes. Confirm directly whether the node (container/host) is still running, and check its own state-sync push logs. If instead the node has left the fleet for good — decommissioned, renamed, or a stray hostname that should never have published (agent-ops#2421) — delete its \`nodes/<node>\` branch on the state repository: fleet membership is any \`nodes/*\` branch, so this page cannot clear on its own until that branch is gone. Once agent-ops#1279's notification channel lands, this class of page reaches it automatically (notify_events' own default includes \"pager\") — today it is filed only." \
    "$stale_file_after_minutes"
  pager_declare_events node-stale
  pager_register updater-stuck pager_eval_updater_stuck owner-only \
    "A container this node's own updater told to roll has been \"stuck\" for over twice updater_stuck_after_minutes. Check watchtower / the deploy pipeline on this node directly — this may be agent-ops#603's container-name collision, or, on Kubernetes, an ImagePullBackOff or a rollout stuck past progressDeadlineSeconds."
  pager_declare_events updater-stuck
  pager_register review-pipeline-failing pager_eval_review_pipeline_failing owner-only \
    "The repository-review pipeline (review-cycle.sh) has failed its last several attempts on this node with no successful review-end between. Start with that node's own project-reviewer verdict (agent-ops#996): the dashboard's Review stage health panel, or the review_stage_health field of its heartbeat, which carries the consecutive-failure count and the last attempt's own detail. Then check review-log.jsonl and the Reviewer stage's own logs on this node directly."
  pager_declare_events review-pipeline-failing
  pager_register dashboard-unreadable pager_eval_dashboard_unreadable owner-only \
    "A viewer fetching this node's data.js (agent-ops#1283's own probe) found it slower than pager_dashboard_fetch_seconds or unparseable — a fact this node cannot observe about itself. Check network/tailnet conditions to this node and the size of its data.js directly."
  pager_declare_events dashboard-unreadable
  pager_register memory-cgroup pager_eval_memory_cgroup owner-only \
    "A live node's own hourly doctor pass reports its container cgroup as unbounded or livelocked, and — for an unbounded reading — the owner has not recorded acceptance of it (AGENT_OPS_MEMORY_CGROUP_ACCEPTED, agent-ops#2885): nothing reclaims this container's memory before its hard ceiling (agent-ops#1569/#1579's own class). Set memory.high on the node's own parent cgroup directly (see deploy/docker/compose.yaml for the recipe that survives a roll), or, if this node's unbounded cgroup is a deliberate choice (agent-ops#2861's own case), record that acceptance in .env instead — this is a host-configuration fix either way, never one this pipeline can perform on its own behalf."
  pager_declare_events memory-cgroup
  # agent-ops#1281: the selection and ledger class.
  pager_register idle-with-demand pager_eval_idle_with_demand owner-only \
    "A node's own selection/stand-down history shows real demand going unclaimed for several cycles running (agent-ops#1128/#1163/#1165's own class of fleet-wide stand-down and starvation). The evidence above carries this node's own most recent none-selected reason and coordinator-input-fitted detail — the two facts a diagnosis starts from. Check the Co-Ordinator's own verdicts and eligibility gates on this node directly."
  pager_declare_events idle-with-demand node-state none-selected coordinator-input-fitted
  pager_register coordinator-fit-ladder-pinned pager_eval_fit_ladder_pinned owner-only \
    "The coordinator input ladder (lib/coordinator-input.sh) has bottomed out at its own tightest rung and is still shedding backlog entries on every fitted cycle for a full day — the eligible backlog has outgrown coordinator_prompt_max_bytes. Either raise the byte budget or reduce the backlog (close stale issues, tighten a repo's own sources) directly."
  pager_declare_events coordinator-fit-ladder-pinned coordinator-input-fitted
  pager_register work-order-repaired-rate pager_eval_work_order_repaired_rate owner-only \
    "More than pager_repair_rate_percent of a day's selections needed a work-order-repaired repair (agent-ops#821's own signature: a work order composed from trimmed input). Check the fit report and the trimmed candidates' own sizes directly. Retire this invariant once agent-ops#769's part (b) lands and agent-ops#1156 removes the gate this rate reads."
  pager_declare_events work-order-repaired-rate selection work-order-repaired
  # blocked-label-orphaned reads through helpers, whose bodies
  # test/union-stream.test.sh's `pager_program_of` appends to the program it
  # checks (a helper added here must be added there too): `blocked_items`
  # (lib/cycle-state.sh, BLOCKED_ITEMS_EVENTS: attempt-failed, unblocked,
  # recheck-clean), `refinement_blocked_label_stale` (lib/refinement.sh:
  # own-label-action), `_pager_blocked_label_candidate_repos` (attempt-failed,
  # own-label-action) and `refinement_blocked_label_orphaned`
  # (lib/refinement.sh's `latest_attempt_failed`: attempt-failed).
  # `blocked_items`'s own fold keeps a non-object line so a torn log aborts
  # it, but here that abort surfaces only as an empty answer, and no line the
  # pipelines' `jq -nc` writers or `fleet_logs`' splicing produce parses to a
  # non-object, so the reduction is safe (lib/union-stream.sh's caveat).
  pager_register blocked-label-orphaned pager_eval_blocked_label_orphaned \
    pipeline-act pager_remedy_blocked_label_orphaned
  pager_declare_events blocked-label-orphaned attempt-failed unblocked recheck-clean own-label-action
  pager_register claim-unreconciled pager_eval_claim_unreconciled \
    pipeline-act pager_remedy_claim_unreconciled
  pager_declare_events claim-unreconciled enabler-examined escalated tech-debt-filed
  pager_register gather-claimed-degraded pager_eval_gather_claimed_degraded \
    pipeline-act pager_remedy_gather_claimed_degraded
  pager_declare_events gather-claimed-degraded guard-degraded
  pager_register escalation-burst pager_eval_escalation_burst owner-only \
    "More than pager_escalation_burst escalations were filed fleet-wide in the trailing 24h, or the same re-flag reason paged the same item twice (agent-ops#933's own signature: a mechanical burst from a handful of unfixed bugs). The evidence above carries the reason histogram — start from whichever reason recurs most."
  pager_declare_events escalation-burst escalated attempt-failed
  pager_register digest-truncated pager_eval_digest_truncated \
    pipeline-act pager_remedy_digest_truncated
  pager_declare_events digest-truncated source-state-digest
  # agent-ops#1280: the landing and approval class.
  pager_register landing-never-armed pager_eval_landing_never_armed \
    pipeline-act pager_remedy_landing_never_armed
  pager_declare_events landing-never-armed landing-armed landing-refused
  pager_register landing-refused-unknown pager_eval_landing_refused_unknown \
    pipeline-act pager_remedy_landing_refused_unknown
  pager_declare_events landing-refused-unknown landing-refused
  # pr-unreviewed reads through `_pager_pr_unreviewed_candidates`, whose body
  # test/union-stream.test.sh's `pager_program_of` appends to the program it
  # checks: approver-verdict, approver-unreviewed-engaged, warning.
  # approver-unreviewed-engaged is read again (#1351's own fix, narrowed by
  # review) only to tell a real engagement that reached a verdict (`result:
  # "posted"`/`"unposted"`) apart from this invariant's own remedy writing
  # (always `unavailable-no-engage`, never disqualifying) — never to treat
  # the remedy's own write as a review.
  pager_register pr-unreviewed pager_eval_pr_unreviewed \
    pipeline-act pager_remedy_pr_unreviewed
  pager_declare_events pr-unreviewed approver-verdict approver-unreviewed-engaged warning
  # Issue #3138 rule 5: approver-liveness-stale, complementary to
  # pr-unreviewed immediately above — see both invariants' own headers.
  pager_register approver-liveness-stale pager_eval_approver_liveness_stale \
    pipeline-act pager_remedy_approver_liveness_stale
  pager_declare_events approver-liveness-stale approver-verdict approver-unreviewed-engaged \
    approver-restale-unposted-engaged
  pager_register void-extract-nearing-arg-max-cap pager_eval_void_extract_nearing_arg_max_cap \
    owner-only \
    "The void extract is nearing or past the 131072-byte MAX_ARG_STRLEN cap even after this cycle's own retirement ran (requirement 34n) — the shape of fault that took the whole fleet offline on 2026-08-12. agent-ops#1641's own audit confirmed the retirement wiring itself is sound (test/void-retire-wiring.test.sh, test/cycle-state.test.sh both green): this is an accrual-vs-retirement-rate problem, not a wiring one, so the remaining choice is between two options with different operator-visible effects: (a) lowering void_retire_after_days, which shortens how long a retired-but-still-referenced id stays covered by dedup against being re-voided; or (b) raising this warning's own byte safety margin, which only changes when the warning fires, not retention. Decide between them; do not pick one by default. Re-check requirements 34k/34n and retire_void_items (lib/cycle-state.sh) directly if the audit's conclusion no longer holds by the time this pages."
  pager_declare_events void-extract-nearing-arg-max-cap warning
  # Reads PAGER_EVAL_VOID_RETIREMENT_STALL_HOURS alone (agent-ops#1281's own
  # documented-exception pattern, reused for #3047) — not one of this
  # function's own two threshold parameters above, since the fact it
  # evaluates is a trailing-window count, not a filing-hysteresis override.
  pager_register void-retirement-stalled pager_eval_void_retirement_stalled \
    owner-only \
    "The act-on-void sweep (requirement 34k, scripts/close-void-github-items.sh, lib/candidate-gather.sh's own call site) appears to have gone quiet: no void-retired event has been logged fleet-wide for pager_void_retirement_stall_hours despite the void extract's own size warning (void-extract-nearing-arg-max-cap, registered just above) being active in the same trailing 24h — agent-ops#3047's own signature, where the sweep's last void-object-closed/void-retired event was roughly eight weeks old and every component still reported success (the sweep script exited 0, and the caller's own \`|| true\` discarded its status). This invariant watches the mechanism the size warning cannot distinguish from: a retirement sweep that is merely losing the accrual race still produces void-retired events periodically, so a sustained silence from it — while the symptom it exists to relieve stays visible — is itself the fault to chase. Check this cycle's own void-close-sweep.err log and the per-repo zero-actions warning lib/candidate-gather.sh logs when the sweep is handed candidates but takes no action, then close-void-github-items.sh directly."
  pager_declare_events void-retirement-stalled warning void-retired
}

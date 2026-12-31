## Acceptance checks

### Acceptance checks — continued (part 3 of 10; items 7g–25c)

7g. <a id="impl-ac-7g"></a>**A candidate's refinement is made to trace back to it, and one that
   cannot be is skipped rather than claimed (requirement 17f, agent-ops#626,
   agent-ops#767).**
   The repair half is proven alongside the check: a work order missing its
   refinement comment is repaired and then passes the check it had just
   failed, with the comment landing verbatim in `context` and everything the
   order already said left intact; a recorded `spec` absent from `context` is
   repaired the same way; a `comment_url` naming a *different* issue is never
   repaired and spends no `gh` call proving it; a compliant work order is not
   touched at all; and an unreadable refinement leaves the candidate exactly
   as it was. The claim loop is asserted to attempt the repair before
   skipping, and to count an unrescued fault separately from both the
   pre-claimed skips and the race losses, so a traceability stand-down can
   never again be reported as `raced`. `test/finish-then-continue.test.sh`
   passes, against the real stand-down block lifted out of `agent-cycle.sh`:
   a cycle whose every candidate is untraceable stands down with
   `cause: "untraceable"`, its own `trace_faults` count, and never chains;
   a genuine race loss alongside one or more untraceable faults still reads
   `raced` and chains like any other raced stand-down.
   `test/refinement-traceability.test.sh` passes, against
   `refinement_traceability_fault` (and the `_traceability_normalize` helper
   it calls) lifted verbatim from `lib/candidate-select.sh`:
   a
   candidate whose recorded `spec` is absent from its own `context`, or
   whose recorded `comment_url` names a different issue than the candidate's
   own `item`, is faulted with no `gh` call at all; a candidate whose
   `comment_url`'s own issue number matches but whose actual comment body
   (fetched live) is present in neither `context` nor `acceptance` — the
   #571/#529 shape — is faulted after exactly one `gh` call; a candidate
   carrying its own comment or spec, normalized, in either field, passes,
   including one whose paste reflowed a line or collapsed whitespace
   (TD-PPagop-26082307), while one whose text is genuinely different still
   faults; an item with no `refinements` entry, or one recorded under a
   different repo, is not checked and costs no `gh` call; a malformed
   `refinements` document fails open rather than faulting the candidate; and
   an unreachable GitHub now faults the candidate (`untraceable`, same as a
   mismatch) rather than passing it, with the failed read reported through
   `guard_warn` rather than swallowed. A `comment_url` in the REST API form
   (`.../issues/comments/<n>`) is now checked rather than silently waved
   through — `refinement_comment_url_id`'s two recognised shapes
   (TD-PPagop-26082603), pinned with both a passing and a faulting comment
   under that shape — and a `comment_url` matching neither known shape now
   faults (no `gh` call, no `guard_warn` — the same terms the structural,
   wrong-issue check already uses) rather than the pre-fix "no fault having
   tested nothing at all". The same test pins the scoping: a
   candidate `fallback_select_candidate` itself picks for a spec-refined item
   does not satisfy the normalized check, and the claim loop's own call site
   guards the check with `selected_by_fallback` so that candidate is never
   faulted.
7h. <a id="impl-ac-7h"></a>**Retired (requirement 65, agent-ops#1156, resolving TD-PPagop-26090604).**
   This check existed to verify a trimmed candidate's `acceptance` against
   the item's own live text — `item_live_text`, `item_text_fault` and
   `item_text_supply` in `lib/candidate-select.sh`, exercised by
   `test/item-text-fabrication.test.sh`. Requirement 17h (agent-ops#769) made
   every `issues`/`tech-debt` candidate's `context`/`acceptance` a Script
   composition from a live read, which removed the condition — a model's
   paste of a possibly-trimmed extract — this check existed to catch; once
   nothing reaching the claim loop from either source could still be that,
   agent-ops#1156 removed the checked functions and retired
   `test/item-text-fabrication.test.sh` with them. There is nothing left
   here to verify. See requirement 65's as-built note for the history.
7i. <a id="impl-ac-7i"></a>**The Script re-applies `pr_label` to a raised pull request the
   Implementer left unlabelled (requirement 17a, agent-ops#2074/#2403).**
   `test/pr-label-ensure.test.sh` passes, against `pr_label_ensure`
   (`lib/labels.sh`) and a stubbed `gh`: a pull request that already carries
   the label prints `present`, exit 0, and no `--add-label` call is ever
   made; one that does not prints `added`, exit 0, with exactly one
   `--add-label` call naming the right repo, number and label; an unreadable
   label list still attempts the add best-effort, and an `--add-label` GitHub
   itself refuses (most often because the label was never created in this
   repository), both printing `failed`, exit 1, never a hard error; and an
   empty argument prints `failed` without spending a `gh` call at all.
   `test/pr-label-ensure-wiring.test.sh` passes, against the block lifted
   verbatim from `lib/coordinator-phase.sh` immediately after `pr-raised`:
   `pr_label_ensure` is called with the repo, the pull request's own number
   parsed from its URL, and `pr_label`; an `added` verdict logs a `warning`
   naming the pull request and the label; a `present` verdict logs nothing;
   a `failed` verdict logs a `warning` too, never aborting the cycle a pull
   request has already been raised in.
8. <a id="impl-ac-8"></a>**A no-op Implementer is recorded.** Drive one cycle in which the
   Implementer reports `blocked` without opening a PR: the cycle must exit 0
   having logged an `attempt-failed` carrying that item and the stage's own
   reason — not die part-way, and not log nothing. Under `errexit` this is
   where a helper returning "not found" as a non-zero status silently kills
   the run (requirement 9).
8e. <a id="impl-ac-8e"></a>**A stage that leaves a bare fence or a resumable session is recovered,
   not discarded (requirement 9e).** `test/extract-json-result.test.sh`
   passes: a verdict fenced ``` … ``` with no `json` info string, or with a
   different one, parses on the fenced-block fallback exactly as a
   `json`-tagged fence always did, both bash copies and the dashboard's jq
   port agreeing. `test/stage-salvage.test.sh` passes, against a `claude`
   stub that answers differently depending on whether `--resume` is present
   in its argv: `stage_salvage_result` given an `.out` file whose
   `session_id` is set and whose `result` does not parse resumes that session
   and returns the resume's own parsed verdict when the resume's final
   message does parse, logging `salvage` with `outcome: "recovered"`; returns
   nothing and logs `outcome: "failed"` when the resume's message still does
   not parse; and — given an `.out` file with no `session_id` at all —
   attempts no resume, calls `claude` not once, and logs no `salvage` event,
   since there was nothing to spend a resume on.
8a. <a id="impl-ac-8a"></a>**A void survives an agent trying to clear it.** Append an `item-void` for
   an item, then an `unblocked` for the same item, then run a cycle: the item
   must still be void and absent from the Co-Ordinator's candidates. This is
   the check that would have caught requirement 9b being collapsed into one
   state, and it fails loudly on a system that looks entirely healthy — the
   log fills with confident, correct-looking events and the same item is
   worked forever. Assert the negative too: `unvoided` *does* clear it, or you
   have built a state no human can escape.
8c. <a id="impl-ac-8c"></a>**A void must be earned (requirement 34d).** `test/void-guard.test.sh`
   passes: an entry with no `evidence` — and `null`, `""`, whitespace, `{}` and
   `[]` all count as none — is refused before any API call; an entry whose
   `evidence` is shaped `{ref, path, expect, pattern}` is fetched and tested —
   refused when the fetch fails, or the presence/absence or pattern does not
   hold, or the entry names no repo to resolve against. Assert too that a
   `present` claim is refused when `path` resolves to a directory rather than
   a file, and when an asserted `pattern` — even an explicitly empty one — is
   itself uninformative because it matches empty content (`.*`, `^` and `""`
   all do), stubbing a directory listing and each such pattern against a real
   file to show both would otherwise have passed (issue #2940). Assert that
   an `absent` claim rests on `404 Not Found` and on nothing else: stub a rate
   limit and an unresolvable `ref`, both of which fail the fetch exactly as a
   real absence does, and both must be refused. That is the difference between
   a checked citation and a fetch nobody looked at the answer of. Assert the
   closed-list rule itself (issue #413, WI-10): an entry whose `evidence` is
   prose fitting neither the structured shape nor a PR/commit citation, on an
   item whose id names no pull request to finish, is refused naming what was
   missing — not accepted on being merely non-empty, the fall-through
   TD26072114's void (below) walked through and issue #243 left open. Assert
   every one of the three checkable forms remains independently sufficient
   where it applies — the structured shape resolving, a citation
   corroborating, a finishing-source item's own live state — and that any one
   of them present-and-failing still refuses the void outright even when
   another form was not attempted. An entry
   whose repo+item matches a gathered candidate whose PR still changes files is
   refused naming that PR; a PR the API will not answer for is refused as
   uncorroborated; and an evidenced entry with an empty PR diff, or with no PR
   to check at all, is allowed. Assert the citation test directly: an entry
   citing a real, fetchable PR whose body and branch name neither one mentions
   the voided item is refused as a fabricated citation; the identical entry
   citing the pull request that genuinely implements the item is allowed; and
   the same shape holds for a cited commit — refused when it is not an
   ancestor of the default branch, or when it is but neither its message nor
   any pull request associated with it names the item, and allowed when one of
   those does. Assert the URL forms resolve identically: a
   `https://github.com/<owner>/<repo>/pull/<n>` or `.../commit/<sha>` citation
   is checked the same way as its bare-form equivalent, and — the case a bare
   citation cannot express — a URL naming a *different* repository from the
   entry's own `repo` is resolved against the URL's own `owner/repo`, not the
   entry's, so a PR number that would match in the wrong repository is not
   corroboration. Assert the review-ref resolver (issue #2030): a
   `review-<date>-R-<nn>` item citing a pull request whose body and branch
   name only the recommendation's own designated tech-debt id — never the
   review ref itself — is allowed once that id is resolved off a
   recommendations-file fixture; the identical citation is still refused when
   the cited pull request names neither id; and the item falls through to the
   ordinary refusal, rather than erroring, when the recommendations file
   cannot be fetched at all. Assert the finishing sources are not caught by it: an item
   `pr-<n>-abandoned-…`, `pr-<n>-review-…`, `pr-<n>-conflict-…`,
   `pr-<n>-superseded-…`, `pr-<n>-dequeued-…` or `pr-<n>-redhead-…`
   citing pull request `<n>` in the entry's own repo is
   corroborated by fetching that PR's own live state, while the same item
   citing a *different* pull request is still refused by the ordinary
   body/branch test. Assert every live state `void_finishing_pr_reason`
   decides between, and that the item's own shape selects which reading it
   gets: a merged PR is allowed and a closed-but-unmerged PR is allowed,
   whatever the shape; a PR the API will not answer for is refused as
   unreadable. For the two closing shapes (`-abandoned-`, `-review-`, and any
   id of no recognised shape), an open PR with an empty diff against its base
   is allowed and one with a non-empty diff is refused, naming the file count
   still outstanding — *unless* the PR carries the human-applied `obsolete`
   label, which allows it outright, with the file count never even fetched;
   assert this for both `-abandoned-` and `-review-`, that an id of no
   recognised shape gets no such reading (the strict diff test only), and that
   a labelled `-conflict-`/`-superseded-` PR is unaffected — the label
   corroborates only the two shapes 34k closes on the diff claim. Assert the
   machine alternative to that label (issue #413, WI-10, design doc §5.5): at
   `merge_autonomy_level` `agent-merges-all`, with the current void's own
   evidence the structured shape and resolving, a `draft-obsolete-flagged`
   event naming this repo and item, at least 24 hours old and from a
   different cycle, whose own evidence is *also* the structured shape and
   resolves, corroborates in place of the label — and is refused if any one
   of those conditions fails: below `agent-merges-all`; the current void's own
   evidence not structured; the flag younger than 24 hours; the flag from the
   same cycle; the flag's own evidence not structured or not resolving; or the
   flag naming a different repo or item. For
   `-conflict-`, an open PR is allowed whatever its
   diff unless `mergeable` is `false`, so assert all three readings of that
   field: `true` allowed, `null` allowed (not yet computed is not
   definitively conflicting), `false` refused naming the conflict rather than
   the diff — including when `user.login` is `dependabot[bot]`, which buys
   this shape nothing since TD-PPagop-26081304 moved that excuse to
   `-superseded-`. For `-dequeued-` (requirement 3z, TD-PPagop-26081409),
   which 34k likewise closes nothing for, assert the two-part live re-check
   and both of its ambiguous-accepts directions: an open PR still at the head
   SHA the item's own id embeds whose `merge_queue_probe` still reports
   `queued: false` is refused naming the dequeue rather than the diff; the
   same PR corroborates once the probe reports it re-queued, once its current
   head has moved past the SHA the id names (asserted without the probe
   answering at all, so the head check alone decides it), and when the probe
   cannot answer — the same asymmetry `-conflict-`'s `null` mergeable gets.
   For `-redhead-` (requirement 3aa, issue #3048), which 34k likewise closes
   nothing for, assert the identical two-part live re-check, substituting a
   live `gh pr checks --required` read for the merge-queue probe: an open PR
   still at the head SHA the item's own id embeds whose required checks still
   report a `fail`/`cancel` bucket is refused naming the check rather than the
   diff; the same PR corroborates once the checks read green, once its
   current head has moved past the SHA the id names (asserted without the
   checks read even being attempted, so the head check alone decides it), and
   when the checks read cannot answer — the same asymmetry `-dequeued-`'s own
   probe failure gets.
   For `-superseded-` (requirement 3s, TD-PPagop-26081304), a
   Dependabot-authored open PR is corroborated only when **both**, re-derived
   live, hold: assert all four combinations — `user.login` is
   `dependabot[bot]` and `dependabot_newer_open_pr` (re-run against a stubbed
   currently-open Dependabot PR list) still names a strictly-newer open bump
   of the same family is allowed; no such newer bump is open now is refused
   naming the missing bump; the PR's own `mergeable` field is irrelevant to
   this shape, so assert a still-open, still-superseded PR is allowed
   whether `mergeable` reads `true`, `false` or `null`. An author other than
   `dependabot[bot]` does **not** refuse outright — assert it falls through
   to the agent-PR half of this shape instead (requirement 3ab, issue
   #2939), `test/agent-supersession.test.sh`'s own province for each atomic
   check and `test/void-guard.test.sh`'s for the composed live re-check: a
   fixture that reproduces poetic-fiddle #546 (the losing PR, branch
   `agent/541`) and #545 (the merged PR that closed #541) is corroborated —
   tracking issue closed, a different merged PR named as the closer, no
   human review or comment, and that PR's files a superset of the losing
   PR's own; a human review of *any* standing (not only `CHANGES_REQUESTED`
   — assert this with an `APPROVED` review, #546's own actual state) refuses
   naming the human activity; a remaining file the closing PR does not touch
   refuses naming the file count still outstanding; an open tracking issue
   refuses even when `closedByPullRequestsReferences` already names a
   closer; and a branch not shaped `agent/<n>` refuses before any live read
   runs at all, naming the branch. Assert the id shortcut is
   slug-gated: the same item citing number `<n>` by a URL naming
   a *different* repository is fetched — refused when the fetch fails, and
   refused when the fetched body and branch name no item — and an entry
   naming no `repo` at all whose URL citation's fetched body does name the
   item is allowed, corroborated by the live test it fell through to rather
   than by the number. Assert it runs with `repos: []` exactly
   as the Enabler's and the Implementer's calls do, and with `repos`
   populated exactly as the Co-Ordinator's own call is — the candidate
   carrying the synthetic id in `ref` and its `item` as the gatherers leave
   it, so that both call shapes reach the same finishing-source verdict, in
   both directions: the live-state fetch needs no candidate list, and the
   candidate test can never match one of these items. Assert the shape split
   end to end on the case that separates them: a `-conflict-` void of a pull
   request that is open, mergeable again and still carrying its full diff is
   recorded, while an `-abandoned-` void of a pull request in that same state
   is refused. Then drive it end to end: a
   Co-Ordinator returning a `voided` entry the guard refuses must produce an
   `attempt-failed` for that item and **no** `item-void`, and the next cycle
   must list the item as blocked rather than void. The negative matters as
   much — assert a well-formed void is still recorded, or the guard has
   quietly abolished a feature requirement 18 depends on to avoid full
   Implementer runs. `test/enabler-verdicts.test.sh` passes: driving
   `maybe_run_enabler` itself with an unevidenced `void` verdict produces the
   same `attempt-failed`, plus an `enabler-examined` event whose `outcome` is
   `void-refused` — the Enabler's own guarded path, not only the
   Co-Ordinator's. Assert `flag_obsolete` too: a `still-blocked` verdict
   carrying it, a `pr_url` and structured, resolving `evidence` produces
   exactly one `draft-obsolete-flagged` event naming the repo, item and the
   pull request number read out of `pr_url`, and never an `item-void`; the
   same verdict with prose evidence, or with no `pr_url` on the item, produces
   no `draft-obsolete-flagged` event and a `warning` naming which precondition
   failed.
8d. <a id="impl-ac-8d"></a>**A `pr-ready` event means the pull request is not a draft (requirement
   31a).** `test/handoff.test.sh` passes: a non-draft PR reports `already`
   without calling `gh pr ready`; a draft is flipped and reports `flipped`; a
   flip that exits 0 and changes nothing reports `failed`; and a PR whose state
   cannot be read reports `failed` rather than being assumed handed off. Then
   drive a cycle whose Reviewer answers `{"status": "ready"}` on a PR it left as
   a draft: the cycle must log a `warning`, take the PR out of draft itself, and
   log `pr-ready` with `handoff: "script"`. Assert against GitHub, not against
   the log — the whole defect was a log that agreed with a Reviewer nobody had
   checked.
8d-i. <a id="impl-ac-8d-i"></a>**A handed-off pull request is in somebody's review queue (requirement
   31b).** `test/handoff.test.sh` passes for `confirm_review_requested`: a PR
   nobody is blocking reports `none` and asks for nothing; a blocking reviewer
   with no request pending is re-requested and reported `requested`; one already
   pending reports `already` without posting again; a reviewer whose
   changes-requested is followed by a `COMMENTED` review is still asked, and one
   whose is followed by an `APPROVED` is not; a bot is never asked; a POST that
   exits 0 and changes nothing reports `failed`; and an API that will not answer
   reports `failed` rather than an assumed `none`. Then drive a cycle on a
   `review-feedback` item end to end: the `pr-ready` event must carry
   `review_requested` and the reviewer's login, and GitHub — not the log — must
   show the review pending. Assert the negative too, because it is the whole
   point of the requirement's bound: `reviewDecision` must still read
   `CHANGES_REQUESTED` and the PR must still be un-mergeable afterwards. A
   re-request that cleared the block would have moved the landing gate, not
   rung it.
8d-ii. <a id="impl-ac-8d-ii"></a>**A `ready` verdict is confirmed against GitHub, not trusted, before any
   handoff mechanism runs (requirement 31c).** `test/review-gate.test.sh`
   passes: every required check passing is `clean`; a failing required check
   and a pull request reporting no required checks are both `dirty`, never a
   vacuous pass — the second once requirement 63's own pair of signals has
   been asked and did not confirm a repository configuring no CI at all; a
   required-check list that could not be read at all is
   `unknown` rather than folded into `dirty` — but still exits non-zero,
   refusing the handoff exactly like `dirty` does (TD-PPagop-26081305). Those
   last two are asserted against the shapes `gh` itself produces, both of them
   an empty stdout and a non-zero exit told apart only by the diagnosis on
   stderr, with `gh`'s own wording in the stub for each (`no required checks
   reported on the '<branch>' branch` against a transport failure's) — a stub
   that answered the no-required-checks case with `[]` would assert a shape no
   `gh` emits and let the trap it exists for be filed as a degraded node.
   Requirement 63's own branch is asserted on both of those no-required-checks
   shapes: with `actions/workflows` reporting `total_count == 0` *and* no
   commit statuses on the head commit, each is `clean` and exits 0; with
   workflows configured, or with no workflows but a commit status still posted
   to the head commit, each stays `dirty` naming the trap — one signal alone
   never infers "no CI configured", since either half on its own is a
   repository that does run checks. `test/review-gate-wiring.test.sh` passes
   for the `unblock_condition` requirement 63 also constrains: a `dirty` gate
   whose own reason names a security-severity code-scanning alert earns the
   alert-clearing wording, and never the required-checks wording, which would
   name nothing an alert-caused refusal can act on. An
   open code-scanning alert
   with a security severity on the pull request's branch is `dirty` unless the
   same alert number is already open on the default branch, in which case it
   is `clean`; an alert with no security severity never gates; the pull
   request's alerts are read on `refs/pull/<n>/merge` and never on
   `refs/pull/<n>/head` (asserted on the ref the stubbed `gh` is actually
   asked for, because the head ref answers with an empty list and a 200 — a
   silent `clean` that leaves every other assertion here passing); an empty
   alert list is `clean` only when an analysis exists for the merge ref — with
   none, or with the existence read itself failing, it is `unknown` naming
   why, and the existence check is not spent at all when alerts are in hand
   (asserted on the endpoints the stub is actually asked for); and an alerts
   API that cannot be asked at all is `unknown` too, but exits 0 — a dirty
   verdict from either check always wins over an `unknown` from the other, and
   an unreadable required-check list, being the one that must still block,
   wins over an unreadable alerts read when both are unknown at once. Then
   drive a cycle whose Reviewer answers `{"status": "ready"}` against a
   stubbed `gh` reporting a failing required check: the cycle must record the
   same outcome as a Reviewer `blocked` verdict (requirement 32a) — an
   `attempt-failed` naming what the gate found — and must never call `gh pr
   ready` at all. Assert the two `unknown` paths separately, since they behave
   oppositely: the same cycle with the alerts read failing but required checks
   clean must still complete the handoff, with a `warning` logged rather than
   a block, so a token missing one permission cannot silently freeze every
   pull request's handoff fleet-wide; the same cycle with the required-checks
   read itself failing must instead record an `attempt-failed` exactly as the
   `dirty` case does, plus a separate node-level `warning` naming the node and
   what could not be read, and the `attempt-failed`'s `unblock_condition` must
   say to retry once a node can read GitHub again — never the required-checks-
   specific wording a genuine failure earns, which would send an Enabler
   looking for a defect that is not there.

   The same file also passes for `review_gate_unknown_streak_verdict`
   (TD-PPagop-26081404): one occurrence, and two, both print nothing — the
   threshold is not reached yet; a third *consecutive* occurrence for the same
   node prints one object naming that node, `gate: "required-checks"` and
   `count: 3`; a different node's own run stays a separate count, asserted
   both ways — the first node's run still escalates when interleaved with a
   second node's, and the second node's own count is its own, not the
   interleaved total; and a successful read (`{ok: true}`) resets a node's
   streak, seeding the next run at one rather than continuing the old one.
   For `review_gate_degraded_since`, the run's own escalation is found by its
   `first_ts`; a new run's `first_ts` matches nothing and escalates afresh;
   another node's escalation never suppresses this node's own; and an empty
   `first_ts` or stream answers not-escalated — a spurious repeat is the
   right failure mode for an alarm, a silent swallow is not.

   What `agent-cycle.sh` then *does* with each verdict is asserted separately,
   by `test/review-gate-wiring.test.sh`, against the ready-gate block lifted
   verbatim from the script — every one of the four verdicts leaves the same
   word on stdout as at least one other, so the consequence is where they are
   actually distinguishable: `dirty` records the handback naming the fault and
   ends the cycle, its bookkeeping event following `review_gate_verdict`'s
   exit status rather than the word (`{ok: false}` on exit 2, the alerts
   check outranking an unreadable required-check list, so that combination
   cannot falsely reset the streak); the blocking `unknown` ends it too but
   logs the node-level
   `warning` first and hands back the retry `unblock_condition` rather than
   the required-checks one — unless `review_gate_unknown_streak_verdict`
   (stubbed here, covered by its own test above) reports this node's streak
   has crossed the threshold, in which case the block logs one
   `review-gate-checks-degraded` event naming the count instead of the
   per-item `warning`, and only for a streak not already escalated
   (`review_gate_degraded_since`, stubbed likewise): an already-escalated
   run logs neither the repeat nor the warning, keeping the escalation one
   event per streak, while the handback is unchanged throughout; the
   non-blocking
   `unknown` and `clean` both carry on into the rest of the handoff, recording
   only the `review-gate-checks-read` bookkeeping event the streak verdict
   needs against the item. The last of those is what pins the exit status as
   the discriminator: a block that read the word alone would stall every pull
   request on a node whose token cannot see code-scanning alerts.
8d-iii. <a id="impl-ac-8d-iii"></a>**A standing human comment is reconciled — implemented or explicitly
   contested — before a draft pull request is flipped ready, and a refusal
   survives past the round it was made in (requirement 31c, agent-ops#533,
   agent-ops#539).** `test/reconciliation-gate.test.sh` passes: no human
   comment since the anchor, or every one cited by a `<!-- agent-ops:
   reconciles comment=<id> -->` line in some comment carrying the pipeline
   marker, is `clean`; a comment from a Bot account, one performed via a
   GitHub App, or one carrying the
   pipeline marker itself, never counts as human; an uncited human comment is
   `dirty`, naming its `#issuecomment-<id>` permalink, and a partially-cited
   pair of comments names only
   the uncited one; a comment posted before the pull request's most recent
   `ready_for_review` timeline event does not count, even when an earlier
   such event exists — the maximum, not any member; with no `ready_for_review`
   event at all (a first round), the pull request's own creation time is the
   anchor instead; and the timeline, the creation-time fallback or the
   comment list each failing to read is `unknown`, never `dirty`, and exits 0
   so a caller warns rather than blocks. An empty URL is `dirty`, a bug in the
   caller. Replay PR #512's own event ordering — the human's comment, the
   draft flip, then a *later* `ready_for_review` standing in for the
   Reviewer's own step-7 flip: bounded by a round-start argument earlier than
   that flip the verdict must be `dirty` and must name the human's comment,
   while the same fixture read unbounded is `clean`, which is the whole
   reason the bound exists; the same must hold one layer down, where the
   in-round flip is the *first* `ready_for_review` event and the bounded read
   must fall back to the creation time; and where no flip happened inside the
   round, the bounded and unbounded reads must agree.

   The suite also replays PR #512's ordering across **two** consecutive
   rounds, the case the Approver review that named this defect found nothing
   in the original diff exercised: round one (bounded before the Reviewer's
   own flip and before the `convert_to_draft` a revert of it would later add)
   is `dirty`, naming the human's comment, exactly as the single-round case
   above; round two, bounded past both that flip *and* a `convert_to_draft`
   event standing in for `confirm_pr_draft`'s own revert of it, must stay
   `dirty` and must still name the same comment — not read as `clean` because
   the reverted flip is again "the most recent `ready_for_review` event at or
   before the bound." This is the anchor's own undone-event exclusion: a
   `ready_for_review` event with a `convert_to_draft` event after it, at or
   before the bound, is skipped, and the search continues past it (to an
   earlier surviving flip, or to the pull request's own creation time when
   none survives) exactly as it would if that flip had never happened.
   `test/handoff.test.sh` passes `handoff_complete_review`'s own
   composition: a dirty reconciliation gate refuses the flip with `safe:
   false` even when the review gate and the closing-keyword gate are both
   clean, calls `confirm_pr_draft` and carries its word — `reverted`,
   `already-draft`, or `failed` — in the JSON's own `revert` field, an
   unknown reconciliation verdict passes through to the flip attempt exactly
   as the other two gates' own `unknown`s do without ever calling
   `confirm_pr_draft`, and the round-start bound reaches `reconciliation_gate`
   as its second argument. `confirm_pr_draft` itself is tested the same way
   `confirm_pr_ready` is, mirrored: a draft pull request reports
   `already-draft` without attempting an undo; a ready one is reverted, and
   GitHub's own re-read — not the undo call's exit status — is what confirms
   it; an undo that changes nothing, an unreadable pull request, and a
   confirming read that fails mid-attempt are all `failed`; an empty URL is
   `failed` without asking GitHub at all; and the real call-site shape
   (`x="$(confirm_pr_draft …)" || true` under `set -euo pipefail`) does not
   abort the caller. Then drive a cycle whose
   Reviewer answers `{"status": "ready"}` against a pull request carrying an
   unreconciled human comment: the cycle must record the same outcome as a
   Reviewer `blocked` verdict (requirement 32a) — an `attempt-failed` naming
   the unreconciled comment — and must never reach the flip and re-request
   that follow the gate
   (`test/review-gate-wiring.test.sh`); a `revert` of `failed` must additionally
   log a `warning` naming that the pull request could not be converted back
   to draft, distinct from the handback itself, while `reverted` and
   `already-draft` earn no such warning; assert the same refusal, and the
   same distinct `failed`-revert warning, on the
   Enabler's `complete_handoff` recovery path (`test/enabler-verdicts.test.sh`)
   so the gate — and its revert-on-refusal — bind both callers of
   `handoff_complete_review`, not the Reviewer's alone (requirement 34a).
   Both call sites must be pinned to
   forward the round-start bound: it is a trailing positional argument, so
   dropping it silently disarms the gate rather than failing.
69. <a id="impl-ac-69"></a>**A pull request nobody could hand off reaches the Enabler, not the human
   (requirement 32a).** Drive a cycle whose Reviewer answers `blocked`: the
   cycle must log an `attempt-failed` for the item carrying the PR's `pr_url`,
   so that the next cycle lists it blocked and, after
   `enabler_after_coordinator_cycles`, eligible — with the `pr_url` present
   in the Enabler's runtime input. Assert the PR is *not* commented on with
   anything telling a human it is theirs, and that a bare `stage-end` is no
   longer the only record: that shape named no item, pinned no state, and is what
   let a finished draft sit unseen. Then assert requirement 32b's other end: an
   Enabler `unblocked` verdict carrying `complete_handoff: true`, on an item whose
   block `stage` is `"reviewer"` and whose `handoff_complete_review` gate is
   clean, takes the PR out of draft and logs `pr-ready` with `handoff: "enabler"`;
   the same verdict on an item with no `pr_url` is ignored without error; on an
   item whose block `stage` is anything else (`"implementer"`, `"coordinator"`,
   absent) is refused with a `warning` and no `pr-ready`, `handoff_complete_review`
   never called at all (agent-ops#440, PR #433); and on an item whose `stage` is
   `"reviewer"` but whose gate is `dirty` or whose required checks are unreadable
   is refused with a `warning` naming the gate's own finding, again with no
   `pr-ready`. For the unreadable-checks case, also drive this node's own
   streak past `review_gate_unknown_streak_after` (TD-PPagop-26081603) and
   assert the same escalation requirement 8d pins for the Reviewer's own
   handoff: one `review-gate-checks-degraded` event naming the count, in
   place of a second per-item `warning`, with `complete_handoff` still
   recorded as `"failed"` on the `enabler-examined` event.
8e-i. <a id="impl-ac-8e-i"></a>**A stage that says nothing still names its pull request (requirement
   9).** `test/handoff.test.sh` passes its `pr_url_for_branch` assertions: an
   open PR on the claimed branch is found and its URL returned; a branch with
   no open PR yields nothing; an unreachable API yields nothing rather than a
   non-zero return, which under `errexit` would kill the cycle ahead of the
   failure it is describing; and an empty repo or branch asks GitHub nothing at
   all. Then drive an Implementer that exits 0 having pushed a draft PR,
   written no `.git/agent-ops-pr-url` breadcrumb, printed no URL and ended with
   prose instead of a JSON object: the `attempt-failed` must still carry that
   PR's `pr_url`, the PR must still receive the stage-failure comment, and the
   claim must be released as `have-pr` rather than `no-pr`. Assert the URL came
   from the branch and not from the stage — that is the whole point, and a test
   whose Implementer helpfully left a breadcrumb passes without exercising
   anything.
8e-ii. <a id="impl-ac-8e-ii"></a>**A subject pull request that merges mid-stage is a completion, not an
   attempt-failed (requirements 31d/32c, agent-ops#916, agent-ops#1063).**
   Drive a cycle whose `$impl_pr_url` is confirmed merged by `pr_merge_state`
   before the Reviewer's own stage-failure exit and its ready/blocked branch
   are read — when the Reviewer's own verdict is `"status": "ready"` (never
   noticed), when it is `"status": "blocked"` naming the merge (noticed), and
   when the Reviewer stage produced no parseable verdict at all (a crash, a
   timeout, an unparseable final message): in every case the cycle must log
   `merge-observed` for the item, never `pr-ready`, `attempt-failed` or an
   Approver engagement, and must release the PR-keyed claim
   (`test/reviewer-merge-observed-wiring.test.sh`, extracting the dispatch
   block out of `lib/coordinator-phase.sh` the same way
   `test/human-reviewer-handoff-wiring.test.sh` extracts its own). Assert that
   the no-parseable-verdict case alone still takes the usage-limit read the
   stage-failure exit would have taken (`detect_and_log_limit_hit` against the
   stage's own output file), and that a verdict which parsed takes it neither
   there nor on the fall-through, where `handle_stage_failure` owns it — one
   read per ending, never two and never none. Assert the
   same for the Reviewer's own stage-start advisory read: a merged
   `$impl_pr_url` skips the Reviewer stage entirely (no `stage-start`/
   `stage-end` for `reviewer`), reaching the same `merge-observed` completion
   at zero stage cost. Assert `file_debt`/`file_issue` on the Reviewer's own
   verdict are filed under the ordinary pipeline login (no `TOKEN`) exactly as
   the Enabler's own use of the two fields already is, and against the cycle's
   own clone of the target repository rather than its state directory
   (component 23d's `GIT_DIR`, which a state directory fails outright)
   (`test/merge-observed.test.sh`), and are silently absent at the stage-start
   call site, where no verdict exists yet to carry them. Assert the fall-through: a Reviewer
   claiming a merge `pr_merge_state` does not confirm (`merge_state` `open` or
   `failed`) is handled exactly as an ordinary `"status": "blocked"` verdict
   always has been (requirement 32a) — this is a model error, not a
   completion; and that an unreadable `pr_merge_state` on an otherwise-`ready`
   verdict refuses the handoff (a `log_reviewer_handback`, never a silent
   pass-through).
8e-iii. <a id="impl-ac-8e-iii"></a>**`pr_merge_state` (requirement 31d) is fail-closed, the same
   convention `confirm_pr_ready` already keeps.** `test/pr-merge-state.test.sh`
   passes: a `state: "MERGED"` reply reports `merged` with the merge commit's
   `oid` when GitHub supplies one and an empty second field when it does not;
   a `state: "OPEN"` or `state: "CLOSED"` reply reports `open`; an unreachable
   API, a reply with no recognisable `state` field, and an empty PR URL all
   report `failed` and exit non-zero — never `open`, since a caller that read
   an unreadable pull request as still open would run the very handoff a
   genuine merge invalidates.
8e-iiiA. <a id="impl-ac-8e-iiia"></a>**A `merge-conflicts` work order carries `base` from both producers
   (requirement 31e, agent-ops#1806).** `test/coordinator-merge-fallback.test.sh`
   passes: the deterministic fallback's `mc_cands` composition carries the
   gathered entry's own `base` onto both an ordinary and a takeover
   candidate, exactly as `dq_cands` already carries a `dequeued` entry's
   `base`. `prompts/coordinator.md`'s "For a `merge-conflicts` entry"
   instruction names `"base"` alongside `"pr_url"`/`"pr_number"`/
   `"conflicted_paths"` as a field the work order must carry from the entry.
   Without both, requirement 31e's own capture guard (an absent `base`
   skipping the capture) is always live, and `rebase_only` never fires on a
   real cycle regardless of how correct `rebase_only_push` itself is.
8e-iv. <a id="impl-ac-8e-iv"></a>**A `merge-conflicts` item's rebase-only push skips the Reviewer
   engagement, and only the engagement, for the cycle that just ran the
   Implementer (requirement 31e, agent-ops#1806).**
   `test/rebase-only-wiring.test.sh` extracts both
   dispatch blocks out of `agent-cycle.sh` the same way
   `test/reviewer-merge-observed-wiring.test.sh` extracts its own, and pins:
   the pre-capture block (step 6b) records the pre-push head and base SHAs
   only for a `merge-conflicts` work order that does not carry `"takeover":
   true` and whose own `base` resolves to a real ref, and leaves both empty
   for a takeover, for any other source, or for an unresolvable base; the
   stage-start advisory block, given a stubbed `rebase_only_push` reporting
   the pre-push and post-push diffs identical, reports `rebase_only` true,
   reads both heads from the forge rather than the clone's own `HEAD`, and
   runs no `git` in the clone at all; the
   same block reports false — without calling `rebase_only_push` at all —
   when the post-push head equals the pre-push one, since no push happened;
   the same block, with `rebase_only_push` reporting the diffs different,
   reports false; and with no pre-capture at all (not a `merge-conflicts`
   item), it reports false without calling `rebase_only_push` even once.
   The engagement block pins the consequence: a true `rebase_only` logs
   `reviewer-carried-forward` (naming `pr_url`/`old_head`/`new_head` and
   `rebase_only: true`), never calls `run_model_stage` or
   `stage_budget_apply`, and leaves a synthesised `status: "ready"` verdict
   for the handoff path below — so the Approver engagement and the arming
   step still run; a false one runs the engagement and logs a `stage-end`
   instead. `test/rebase-only.test.sh` pins
   `rebase_only_push`/`diff_patch_id` themselves — see requirement 46a's own
   acceptance check.
8e-v. <a id="impl-ac-8e-v"></a>**The Implementer's own stage-start pays the same advisory merge check
   before it runs, for the five finishing sources whose work order already
   names a subject pull request (requirement 31f, agent-ops#1062).**
   `test/implementer-merge-observed-wiring.test.sh` extracts the step 6c
   dispatch block out of `lib/coordinator-phase.sh` the same way
   `test/reviewer-merge-observed-wiring.test.sh` extracts its own, and pins:
   a `review-feedback`, `merge-conflicts` (without `"takeover": true`),
   `dequeued`, `landing-refusals` or `abandoned-drafts` work order whose
   `pr_url` is confirmed merged by `pr_merge_state` never reaches
   `stage_budget_apply`/`run_model_stage` for `implementer` at all, logs
   `merge-observed` with `stage: "implementer-stage-start"` and an empty
   verdict, and releases both the item-keyed and the PR-keyed claim; a
   `merge-conflicts` work order carrying `"takeover": true`, or any source
   outside `preflight_existing_branch_source`'s own five, never even calls
   `pr_merge_state`, since its `pr_url` (where present at all) does not name
   a subject this stage can retire; and an `open` or unreadable
   (`failed`) `pr_merge_state` result runs the Implementer stage exactly as
   an item with no pre-existing pull request would.
8f. <a id="impl-ac-8f"></a>**A human can reopen a void from where they actually are (requirement
   34f).** `test/unvoid-label.test.sh` passes: a request clears a void recorded
   before the label; a void recorded after it, or at the same instant, stands; a
   second cycle over the same label clears nothing; and a request cannot reach
   another repo's identically-named item, while a void carrying no repo is
   clearable from any. Then drive it end to end: apply the label to a pull
   request naming a voided item and run a cycle — the item must be absent from
   the Co-Ordinator's `void` list *in that same cycle*, not the next, and the
   label must still be on the pull request afterwards. Assert the negatives,
   which are the whole risk: run two further cycles and confirm no second
   `unvoided` event is written, then record a fresh void on the same item and
   confirm the still-present label does not clear it. A label that keeps
   clearing is a permanent exemption, and its only symptom is an item that never
   stays void.
8b. <a id="impl-ac-8b"></a>**The two states are visible apart, and so is "waiting on you".** A human
   looking at the monitor can tell "waiting on something" from "there is nothing
   to do here" without reading the log. If both render as one list, the operator
   cannot tell an item needing their help from one needing nothing, which is how
   a stuck pipeline and a healthy one come to look identical. Within the blocked
   list, an item with an open escalation (requirement 36a) is distinguishable
   from one the pipeline is still working on itself — the dashboard's blocked
   table carries the issue link, or the Enabler's last verdict where there is no
   open issue (`docs/spec/dashboard/README.md`). Otherwise the one row on the page that
   is addressed *to the reader* looks exactly like the rows that are not.
8g. <a id="impl-ac-8g"></a>**An item in both states reads as void, everywhere (requirement 34h).**
   `test/cycle-state.test.sh` passes: `open_blocked_items` drops a blocked item
   that a later `item-void` covers, keeps one whose void was itself cleared by
   an `unvoided`, honours a repo-less void across every repo, and returns the
   entry otherwise untouched — while `blocked_items` beside it still reports
   the raw, un-subtracted requirement 34 set, for `open_blocked_items`'s own
   composition and the dashboard's blocked table (requirement 34a); the
   Co-Ordinator reads neither of these two directly, only the narrower,
   separately void-subtracted `coordinator_blocked_view` (requirement 3u,
   issue #2937). Then assert it
   through the Publisher: `test/publish-dashboard.test.sh` passes with a log
   carrying a blocked-and-void item, which must appear in `data.js`'s `void[]`
   and **not** in its `blocked[]`. Assert the double negative too — an ordinary
   block beside it is still listed — because a subtraction that over-reaches
   empties the one panel that says the pipeline is stuck, and an empty panel and
   a healthy pipeline look identical.
8h. <a id="impl-ac-8h"></a>**A block outlives its impediment, never its work (requirement 34i).**
   `test/work-gone.test.sh` passes, and every assertion in it is made in both
   directions, because the two ways this can be wrong are not alike. Too eager
   clears a block out from under real work and costs a full cycle an hour until
   somebody notices: so a closed issue, a merged pull request, a `resolved` or
   `not-debt` register item, a project-review recommendation named by a merged
   pull request or whose every own tracking id is itself closed or resolved
   (`"tracked-closed"`, a distinct status from `"merged"`, asserted for every
   text shape a recommendation's tracking field can take — a single bare
   `#NNN`, several "and"-joined, one backtick-quoted register id, two
   backtick-quoted register ids on one line (which clears only once both of
   them resolve and not while either is still open), and the field read from
   a Severity/Effort/Addresses-joined `**Issue:** #NNN` label rather than a
   trailing "Tech-debt item(s): …" sentence (issue #2936) — and never a code
   span sitting earlier in the same sentence or paragraph as that label), and
   an implementation-plan task checked off in its document
   each clear their block, while an **open** issue, an **open** pull request, an
   **open** register item, a recommendation no merged pull request names and
   whose tracking id(s) are not every one confirmed closed or resolved —
   among them a line whose only reference is an `owner/repo#NNN` one, which
   names another repository's issue and is never resolved against this
   repo's own open-issue digest even when the number coincides — and an
   **unchecked** (or ambiguous) plan task each do not, and every unreadable
   shape — a repo missing from the digest, a digest carrying `ok: false`, an id
   no item file claims by `id` or `legacy-id`, an id two of them claim, a
   register/review/plan read that failed, an `--issues-file` digest that is
   not an array or is not parseable at all — clears nothing at all. Too shy is
   the silent failure this requirement exists to end: so assert the legacy id
   (`TD26072401`) resolving through the renamed file that carries it, and assert
   that the classes still left to the Enabler stay blocked — above all a
   `dependabot-alert-N`, whose source degrades to `[]` on an API error and would
   otherwise read as "every alert is fixed", and a `human-visibility-<hash>`
   item, which has no completion signal at all. `scripts/gather-register-status.sh`,
   `scripts/gather-review-status.sh` and `scripts/gather-plan-status.sh` each run
   for real against a stubbed `gh` in that file, so what is asserted is the
   shipped scripts rather than a copy of their logic.
8h-i. <a id="impl-ac-8h-i"></a>**A `needs-refinement` block clears the moment its own specification
   exists, whoever wrote it (requirement 34o).** `test/needs-refinement.test.sh`
   passes: `refinement_block_refined_cleared`, given the open `needs-refinement`
   blocks and a `refinements_map`-shaped repo→item→`{ts}` map, returns the full
   block entry for an item whose refinement `ts` postdates the block's own
   (block-then-refine ordering), returns nothing for one whose refinement
   predates it (refine-then-block — a genuine re-block, left alone) or that
   carries no refinement at all, and ignores a block of any `kind` other than
   `needs-refinement`. Both orderings again over a real log, through the two
   extracts the pre-extract window actually hands it rather than a map written
   by hand: `refinements_map` keeps the `item-refined` an older block is
   waiting on and drops the one a fresher re-block postdates (the `ts`
   comparison in `REFINEMENTS_MAP_JQ`, without which this clearance would have
   no entry to compare against and would silently never fire),
   `open_blocked_items` plus that map clears the block-then-refine item and
   only it, carrying the block's own three label fields out for release, and
   appending the `unblocked` the call site writes takes that item out of the
   extract the Co-Ordinator is handed while leaving the re-blocked one in —
   with nothing left for the next cycle's own sweep to clear. Then the real
   `release_refinement_label`
   (`lib/candidate-select.sh`, lifted the same way `record_needs_refinement_block`
   is elsewhere in this suite), called with an explicit third `BLOCKED_JSON`
   argument rather than the cycle's own global, removes exactly the
   `needs_refinement_label`/`blocked`/`blocked:needs-refinement` labels that
   argument's matching entry names, against a stubbed `gh` — proving the
   pre-extract-window call site (`lib/candidate-gather.sh`, requirement 34o)
   does not depend on the global `blocked_json` existing yet, which it does
   not at that point in the cycle. Assert the negative too: called with no
   third argument and no global `blocked_json` set, no label removal call
   reaches `gh` at all.
8h-ii. <a id="impl-ac-8h-ii"></a>**A usage-limit refusal's own block expires on a clock, with no
   `unblocked` event and no Enabler engagement (requirement 34q).**
   `test/cycle-state.test.sh`'s own section passes: `blocked_items` reports a
   `kind: "usage-limit-expiring"` block whose `resume_at` is still in the
   future, drops one whose `resume_at` has passed with no `unblocked` event
   anywhere in the log, fails closed (keeps the block) when `resume_at` does
   not parse, and leaves a block of any other `kind` (or none) untouched by
   its own `resume_at` field. It also treats a *minute-precision* `resume_at`
   — the form `limit_decide`'s own seconds-optional scan admits and
   `limit_sanitize_resume_at` passes through unchanged — as the time it
   states rather than as a malformed value, expiring the block when that time
   is past and keeping it when it is not.
   `test/enabler-eligibility.test.sh` passes the
   other half: such a block stays ineligible after ten coordinator cycles —
   well past the ordinary `threshold` boundary requirement 35a's own section
   of that file asserts a *different* block crosses at three — and once its
   `resume_at` has passed it is not merely ineligible but not blocked at all,
   so it never reaches the eligibility rule to begin with; while a block of
   the same `kind` whose `resume_at` no widening rescues keeps the ordinary
   `threshold` reason after those same ten cycles, since a clock that cannot
   clear it must not cost it the escalation path as well.
   `test/stage-attempt-usage-limit-block.test.sh` passes the producing half:
   `handle_stage_failure` tags exactly this shape — and only this shape, never
   a refusal of any other kind, and never a refusal the stage ran into
   mid-run — with `kind`/`resume_at`, carrying the reset time on that field
   rather than inside `detail` (the one requirement 2.7's crash-loop ladder
   groups on), and the pull request comment it posts for the case names the
   reset time and says plainly that no Enabler engagement is needed, in place
   of the ordinary wording.
8i. <a id="impl-ac-8i"></a>**A structured dependency is held and released without a model ever
   re-reading it (requirement 34j).** `test/dependency-gate.test.sh` passes:
   `dependency_refs` parses a same-repo `#195`, a cross-repo
   `owner/repo#42`, several references on one comma-separated line, and
   references spread across the body and more than one comment, is
   case-insensitive on the keyword, tolerates a leading list marker, ignores
   a bare number with no `#`, and returns `[]` for text with no `Blocked-by:`
   line at all; `dependency_clearances` clears a blocked issue present in the
   reshaped `issues` map with a `Blocked-by:` line still in its thread, and
   clears nothing for a blocked issue absent from that map, present but with
   no `Blocked-by:` line, of a shape other than a bare issue number, or whose
   own `kind` is `"needs-refinement"` even with a resolved reference still in
   its thread (agent-ops#3219) — an ordinary block with the identical thread
   still clears. Then
   the #196–#199-shaped scenario, end to end against a stubbed `gh`: an issue
   whose body reads `Blocked-by: #195` while #195 is open is absent from
   `scripts/gather-issues.sh`'s candidates and present in its `excluded`
   report as `blocked-by: #195` (requirement 3j); the same issue, already
   recorded
   `attempt-failed`, stays in the open blocked set that cycle. Flip #195 to
   closed and run both again — the issue reappears in `gather-issues.sh`'s
   candidates, leaves its `excluded` report,
   *and* `dependency_clearances` produces its release — asserting
   both halves clear within the one cycle the dependency resolved in, and
   that neither ever spent an Enabler engagement or a Co-Ordinator judgement
   doing it.

   **The native half** (requirement 34j's own "GitHub's own native Issue
   Dependencies feature", agent-ops#2422) is asserted in the same file
   against a stubbed `gh`: `dependency_native_blocked_by` reads the
   `dependencies/blocked_by` endpoint and shapes what it names,
   `dependency_native_open_ref` reports an open blocker and nothing once that
   blocker closes, ignores an already-closed one, displays a
   cross-repository blocker `owner/repo#n`, and prints `[]`/nothing for a
   malformed slug or number; and `issue_blocked_by_ref` falls through to the
   native check only when the thread's own `Blocked-by:` references are
   absent or all resolved, a text reference deciding the block where both
   exist. **That the live native read is made only where there is one to
   make** is asserted on the stub's own call log, not on a verdict (an issue
   with no dependency is kept whether the read came back empty or was never
   made): `test/issues-prefetch.test.sh` and `test/gather-tech-debt.test.sh`
   each drive their own gatherer over a fixture whose listing walk reports
   one issue with no native dependency, one with an open native dependency,
   and — in the `issues` case — one whose summary the walk could not supply
   at all, and assert that exactly the latter two were read live, that the
   banded-zero issue survives unread, and that the dependent one is held out
   naming its native reference. Asserted in both files because each gatherer
   holds its own copy of the two lines that apply the pre-filter.
8i-i. <a id="impl-ac-8i-i"></a>**A `needs_refinement` report re-asserting a resolved dependency is
   refused, never recorded (requirement 16's dependency third; requirement
   34e; agent-ops#566).** `test/dependency-gate.test.sh` passes:
   `dependency_refusal_reason` refuses an entry only when all three hold — its
   `source` is (or defaults to) `"issues"`, its item's own thread (read from the
   `issues_by_repo_json`-shaped map handed in) names at least one `Blocked-by:`
   reference, and its own `reason`/`missing`/`evidence` names that same
   reference by number (a genuine `#410` token or the cross-repo slug verbatim,
   never a mere substring of a different number) — and passes every entry
   short of one of the three: a non-`issues` source, an item this cycle's map
   does not carry or whose thread names no dependency at all, and a report
   naming no reference the thread's own resolved list carries (a genuine
   under-specification or a question/discussion decline). Then, driving
   `record_needs_refinement_block` itself — lifted verbatim from
   `lib/candidate-select.sh`, the same technique
   `test/refiner-verdicts.test.sh` uses —
   `test/dependency-block-refusal.test.sh` passes: a report shaped like the
   agent-ops#566 incident (an issue present in `issues_by_repo_json`, `evidence`
   quoting its thread's own stale `Blocked-by:` line) is refused with a
   `warning` naming the resolved reference, applies no label, makes no
   assignment, and writes no `attempt-failed` at all — while the identical
   report on an item absent from `issues_by_repo_json`, and a genuine
   under-specification report on an item present in it, are both recorded
   exactly as requirement 34e already describes, proving the refusal is scoped
   to the false dependency claim and leaves the judgement half untouched.
8i-j. <a id="impl-ac-8i-j"></a>**A Refiner `needs-refinement` decline that misreads a filer's prose
   hedge as requirement 36a's condition 9 earns a warning, never a refusal
   (requirement 39d; agent-ops#3229).** `test/owner-only-marker-warning.test.sh`
   passes: `owner_only_reservation_claim` reads an entry's own
   `reason`/`missing`/`evidence` as a condition-9 reservation claim only on the
   boundary's own vocabulary for that condition — "reserve"/"reserved"/
   "reserves"/"reservation", or an explicit "condition 9"/"36a" citation
   beside the word "marker" — and leaves an ordinary owner-only decline (a
   credential, a budget call) alone. Then, driving `record_needs_refinement_block`
   itself — lifted verbatim from `lib/candidate-select.sh`, the same technique
   `test/dependency-block-refusal.test.sh` uses — a `stage: "refiner"` entry
   shaped like the agent-ops#3179 incident (a reservation-flavoured decline for
   an item whose live labels and gathered thread body carry neither the
   `pw::owner-decision` label nor an `Owner decision: yes` line) is still
   recorded as an ordinary block — one `attempt-failed`, `rc 0` — but earns an
   additional `warning` naming the gap; the identical entry is recorded with no
   such warning once either marker is actually present (the label live, or the
   line in the gathered body), once reported by `stage: "coordinator"` instead
   of `"refiner"`, once the decline carries no reservation language at all,
   once the live label read itself fails, and once the item's own key is
   absent from `issues_by_repo_json` altogether (requirement 48 gathers one
   repository fresh per cycle, so every other repo's entry is simply never
   populated that cycle) — "unknown is never gone" extended to this check, on
   the same terms `dependency_refusal_reason` already takes for its own
   refusal above.
8j. <a id="impl-ac-8j"></a>**A corroborated void closes the GitHub object it names, exactly once
   (requirement 34k).** `test/close-void-github-items.test.sh` passes against
   a stubbed `gh`: an open issue or an open, obsolete pull request named by a
   void from any of the three writers — Co-Ordinator, Enabler, Implementer,
   all corroborated by requirement 34d (issue #243) — is closed with a
   comment carrying the void's own evidence; a void carrying no `stage` at
   all is left entirely alone with no API call made, the fail-closed default
   for an entry no writer this script recognises corroborated; an object
   already closed is reported (`closed_by: "already"`) rather than touched
   again; a shape naming no GitHub object (a register id) is left entirely
   alone; a `pr-<n>-conflict-<head-sha>` void — the merge-conflicts shape,
   which names a pull request but is not about closing it (TD-PPagop-26080901)
   — is left entirely alone too, with no API call made, exactly like the
   register id, and is excluded before the action cap, so it neither spends a
   slot nor appears in the deferred count; a `pr-<n>-dequeued-<head-sha>` void
   (requirement 3z, TD-PPagop-26081409) is left alone on the same terms, with
   no `gh` call made, so assert that shape too; a `pr-<n>-redhead-<head-sha>`
   void (requirement 3aa, issue #3048) is left alone on the identical terms,
   so assert that shape too; their sibling shape
   `pr-<n>-superseded-<head-sha>` (TD-PPagop-26081304) carries no such
   exclusion and closes through the ordinary pull-request branch, so assert
   it *does* make the `gh` call and is reported `closed`; a void carrying no
   reason still reaches the comment with its evidence intact; a pull request
   carrying the human-applied `obsolete` label is closed with a comment that
   names the label (TD-PPagop-26081308), its presence re-checked live
   off the same fetch that reads its `state` rather than trusted from the
   void's own claim, while one without the label gets the ordinary comment
   with no such mention; and the per-call action cap defers rather than
   floods.
   `test/cycle-state.test.sh`'s `void_object_closed_items` section passes:
   once a `void-object-closed` event exists for an item, it is excluded from
   every later pass — asserted by driving the same item through the extract
   twice and confirming the second call still yields the recorded set, the
   fact that stops the sweep re-closing an object a human has since reopened
   by hand rather than through `unvoid_label`.
36f. <a id="impl-ac-36f"></a>**The delegate mandate reaches exactly three things, and its act waits out
   the veto window (requirement 36f).**
   `test/escalation-autonomy.test.sh` passes:
   `escalation_autonomy_configured_level` resolves `decide-with-veto` from
   the top-level key and from a `repos[]` override, on the same precedence
   every other level uses. `test/enabler-verdicts.test.sh` passes, driving
   `maybe_run_enabler` itself: at `decide-with-veto` the decide pass runs at
   all (the rung is a superset of `decide-tactical`, not a fourth branch
   nobody wired), and is handed `delegate` as its mandate while
   `decide-tactical` is handed `tactical`; a `decide` verdict carrying an
   `act` at `decide-with-veto` logs one `decision-taken` carrying that `act`
   and an `act_after`, files the decision-log issue, and logs **no**
   `unblocked`, the `enabler-examined` outcome reading `decision-pending`;
   the same verdict carrying no act unblocks the item immediately, exactly
   as at `decide-tactical`; the same verdict carrying an act at
   `decide-tactical` is escalated instead, the escalation body's
   `## Adjudication attempted` section naming the act; and a pending act
   whose decision-log issue could not be filed is abandoned rather than
   recorded — no `decision-taken` at all, a `warning` naming the missing
   lever, and the ordinary escalation filed in its place. Both directions
   matter for the same reason requirement 36f states them: an act nobody
   could veto is the one thing this rung must never take, and a pure
   acceptance that waited would be a window in front of nothing.
   `test/decision-veto-sweep.test.sh` passes, driving
   `run_pending_decision_acts` against a stubbed `gh` and a real
   `pending_decision_acts`: before `act_after` nothing happens and nothing is
   logged; after it, with the log issue still `CLOSED`, exactly one
   `item-void` carrying `stage: "decision"` is written, followed by
   `decision-acted` (`outcome: "performed"`) and `unblocked`; a log issue
   read back `OPEN` performs nothing and logs nothing, and one whose state
   cannot be read at all performs nothing and logs a `warning` — the two
   directions of "the act is irreversible, the window is not"; a window of
   `0` acts on the very next cycle; a `decision-acted` already on the log
   retires the act so it is never performed twice; and a veto the sweep
   records for a log issue still carrying a pending act logs
   `decision-acted` with `outcome: "cancelled"`, so the cancellation is on
   the record rather than merely absent from the pending set.
   `test/refile.test.sh` passes against a stubbed `gh`, under `set -euo
   pipefail` (reach (c)): `refile_paths_normalise` refuses an empty list,
   more than the cap, and any path with a leading `/` or `-`, a `.` or `..`
   segment, an empty segment, a trailing `/`, a space or a newline (one bad
   path, never two good ones), accepts a leading `.`, and de-duplicates the
   rest; `refile_path_state` asks for the `object` media type and reads a
   success as present, an `HTTP 404` as absent and anything else — a
   network failure, a rate limit — as unknown; `refile_paths_verify` holds
   only when every path is absent where the item was filed and present in
   the pipeline's repository, returning 1 and naming the first path and
   repository that fail, and 3 for an unknown in either direction;
   `refile_act_check` refuses a pull-request void shape and a register id,
   an unconfigured pipeline repository, and the item's own repository as
   the target, resolves `pager_repo` ahead of `crash_loop_repo`, and passes
   the 3 through; `refile_perform` files the copy with the original's
   title, its body less every `Blocked-by:` line and with every bare `#n`
   qualified (an already qualified reference and a URL fragment left
   alone), the `agent-ops:refiled-from` marker and `pw::type:tech-debt`
   where the original carried it (retrying unlabelled once), closes the
   original as not planned with a comment naming the copy and the decision
   and saying both halves reverse by hand, reuses a copy already carrying
   the marker rather than filing twice, does not read an original it was
   handed, returns the wait code on an unreadable original, a failed marker
   search (open or closed original), a failed create and a failed close
   (naming the copy it did file), the refuse code on an original already
   closed with no marked copy, and the performed code — printing the copy,
   with no filing and no close — on an original already closed whose marked
   copy exists; and `refile_act` reads the original before any contents
   read, refuses a bad shape with no read at all, refuses a closed original
   after one read and one search, waits on an unreadable path and on an
   unreadable original, and refuses a path that exists where the item was
   filed. `test/issue-file.test.sh` passes for the two halves every filer
   shares: `issue_find_by_body` finds the first issue whose body carries the
   needle, honours state, label and limit, and returns 1 on a listing with
   no match and 2 on a listing that failed or is not an array;
   `issue_create_with_retry` files once with the label last, carries an
   assignee, retries a failed labelled create once unlabelled, and returns 1
   when both fail or when no issue URL with a numeric number comes back; and
   a caller's local `ISSUE_FILE_GH`/`ISSUE_FILE_ERRLOG` route every call and
   its stderr. `test/enabler-verdicts.test.sh`'s decide gate, run under
   `set -e`, passes for reach (c): a `refile-to-pipeline-repo` act
   survives, normalised, only when every named path reads 404 where the
   item was filed and a success in the pipeline's repository, with
   `pipeline_repo` in the pass's runtime input; it is refused — the
   escalation naming the path and the repository — when a path exists where
   the item was filed, is absent from the pipeline's repository or cannot be
   read at all, when the item is not an issue number, when the act names no
   paths, at `decide-tactical`, and when no pipeline repository is
   configured or it is the item's own. `test/decision-veto-sweep.test.sh`,
   its sweep run under `set -e`, passes for reach (c): a due
   `refile-to-pipeline-repo` act reads the original, re-checks its paths,
   files the copy, closes the original and logs `decision-acted` (`outcome:
   "performed"`, `refiled.url`, the act's own `paths`) and `unblocked`,
   writing no `item-void`; a re-check that establishes the fact false
   retires it as `refused` with the path in `reason`, a `warning`, one
   comment on the decision-log issue and no filing; an original already
   closed with no marked copy is `refused` the same way, with no contents
   read made; an original already closed whose marked copy exists is
   `performed`, naming that copy, with no filing and no close; a path that
   cannot be read, a failed marker search and a create that fails each
   leave the act pending — a `warning` and no `decision-acted` — and the
   next cycle performs it; a copy already carrying the marker is reused, so
   only the close is made; and an act still owed three veto windows after
   it fell due is `refused`, naming how long it waited, after the lever read
   alone, with the bound following the configured window.
   `test/close-void-github-items.test.sh` passes its `stage: "decision"`
   case: such a void closes its pull request through the ordinary
   `pr-<n>-…` branch, exactly as an `enabler` one does, while an
   unrecognised stage is still skipped before the action cap.
8l. <a id="impl-ac-8l"></a>**A closing keyword is enforced, not requested (requirements 23b, 25a,
   17c).** `test/check-closing-keyword.test.sh` passes: called with only a
   body and a branch — no repo slug or pull request number, which the
   record-flip half below needs and the marker/keyword half does not — a PR
   body with no `agent-ops:closes-issue` marker and no `agent/<N>` head
   branch always passes; a marker with no matching closing keyword for the
   same number fails, naming it; an `agent/<N>` head branch with no marker
   for `N` fails naming the marker, and with no keyword for `N` fails naming
   the number — presence is demanded by the branch anchor, not requested of
   the prompt — while a non-numeric agent branch (`agent/td…`,
   `agent/register-hygiene-…`) and a `td/` branch demand nothing; a keyword
   for the *wrong* number does not satisfy a marker (`Closes #199` does not
   satisfy `item=198`); every recognised keyword form (`Closes`/`Fixes`/
   `Resolves`, past tense, a colon, case-insensitive, Markdown emphasis
   around it) passes, in each of the three issue-reference spellings GitHub
   honours (`#198`, `GH-198`, `owner/repo#198` for any `owner/repo`); a word
   merely ending in a keyword ("unclosed #198", "discloses #77", and the
   same near-misses in the other two spellings) does not; and multiple
   markers on one body are checked independently — one satisfied marker
   never excuses another. Given a repo slug and pull request number (a
   stubbed `gh`, issue #1363), the same suite passes for the tech-debt
   record-flip half: an issue with no "Filed as" line, or one carrying it
   but not `pw::type:tech-debt`-labelled, passes exactly as without the two
   extra arguments; a "Filed as" line whose record path falls outside the
   register's own ID charset matches nothing and demands nothing (issue
   #1764), asserted on the shape that distinguishes the narrowed capture
   from the ``[^`]+`` it replaced — the query injected *before* the extension
   (`tech-debt/TD-1?x=y.md`), which the old pattern captured whole, with a
   `files.json` supplied so that capture reached a real "does not touch that
   file" failure rather than a warn-and-skip on an unstubbed `gh` call; the
   suffix shape (`tech-debt/TD-1.md?x=y`) is asserted alongside it for the
   form the issue names, but pins nothing on its own, neither pattern ever
   having matched a segment not ending in `.md`; a "Filed as"-line issue
   whose named record file's diff
   adds `status: resolved` — or `status: not-debt`, the register's other
   terminal state (issue #1437) — passes; the same issue whose diff never
   touches that file fails naming that, and one whose diff touches it
   without adding a terminal `status:` line (left as it was, or flipped to
   the non-terminal `in-progress`) fails naming *that* — each asserted on
   its own message, never on the record path both carry; both of those
   failing shapes instead pass when the base-branch copy of the record
   already carries a terminal `status:` (issue #1493), while the untouched
   one still fails when that copy reads `status: open` — so the lapse is the
   base's own terminal state and not a general amnesty, but only for a pure
   append: given a terminal base copy, a patch that also carries a `-`
   deletion line against the record, or a `+status:` line setting a
   non-terminal value (a de-flip such as `+status: in-progress`), still
   fails naming the record-flip message even though the base is terminal,
   while a pure-append patch (`+` lines only, no non-terminal `+status:`)
   passes, and an untouched record (an empty patch) passes on the base's
   terminal status alone (issue #1795) — and the
   `still-open-body-quotes-resolved` fixture fails too where that copy's
   frontmatter reads `status: open` but its *body*, after the closing
   `---`, quotes another record's `status: resolved` line at column 0
   inside a fenced block, so the frontmatter bounding is asserted and not
   just the terminal state (issue #1764) — the `contents`
   fixture newline-wrapping its base64 as that API really does, and the
   touched-but-unflipped fixture omitting `.base.ref` so the `.base.sha`
   fallback is exercised alongside it; a markerless bare closing keyword on a branch
   that is neither `agent/<N>` nor otherwise anchored — the exact shape the
   marker/keyword half's first clause above passes unconditionally — is
   still pulled into this half once a repo slug and pull request number are
   given (issue #1438): an unflipped record fails it the same way the
   marker/branch-anchored path does, and a correctly flipped record passes;
   the same word-of-its-own guard that keeps "unclosed"/"discloses" from
   satisfying a keyword governs this half too, so a body containing only a
   keyword lookalike ("discloses #240", "an unfixed #240 note") demands no
   record flip at all, in every spelling; a markerless `Fixes GH-240` and a
   markerless `Fixes owner/repo#240` naming the repo slug passed in — matched
   case-insensitively — are each harvested into this half exactly as the bare
   `#240` is, while `Fixes otherowner/otherrepo#240` is not, the fixtures
   holding an unflipped record throughout so that harvesting and not
   harvesting are told apart by the verdict (issue #1460); a repo slug
   carrying digits of its own (`acme/widgets2`) contributes none of them as an
   issue number; neither a failed `gh issue view` nor a failed
   changed-files read (an unreadable issue, a token without access, a
   transient outage) ever fails the check itself, while an unreadable base
   branch leaves the ordinary failure standing instead — every fixture that
   supplies no `pr.json`/`contents.json` asserting the pre-#1493 verdict
   unchanged; and, against the same
   unflipped-record fixture, a keyword written inside a fenced code block, an
   inline code span (the PR #1396 shape), or a line beginning with `>` demands
   no record flip at all, while an ordinary unquoted keyword outside all
   three still does (issue #1463) — proving the stripping neither
   under-reaches (a real close still caught) nor over-reaches (the #1438
   regression case does not return).
   Given that same repo slug and pull request number, the suite also passes
   for the `td-record` block check (issue #2645): a tech-debt issue with no
   `td-record` block in the body at all fails, naming the issue and that
   none was found; one with its fields out of order (`filed:` before
   `title:`, `issue:` itself still first and so still identifiable as this
   issue's own), one missing a field (only four of the five present), and
   one with an empty quoted field value, each fail naming the block as
   malformed; a block naming a different issue number is indistinguishable
   from no block at all and fails the same way an absent one does; a
   well-formed block passes even when the issue carries no "Filed as" line
   at all, proving the two checks are independent; a PR closing a
   non-`pw::type:tech-debt` issue is asked for no block at all; and two
   tech-debt issues closed by one PR are checked independently — one
   carrying a well-formed block and the other none still fails, naming only
   the one missing it. A block whose `title:`, `summary:` and `resolution:`
   values carry escaped quotes of their own — `63ffc5a`'s own block
   verbatim, whose `resolution:` quotes a shell snippet — passes, pinning
   the one thing the empty-value case above must not also reject: a quote
   *inside* a value is prose, not malformedness. None of these fixtures
   supplies `files.json`, `pr.json`, or `contents.json`, proving the check
   makes no `gh` call of its own.
   `test/sweep-closed-issues.test.sh` passes against a stubbed
   `gh`: a merged, marker-carrying pull request whose issue is still open is
   closed with the merge cited as evidence; a merged, markerless pull
   request whose head branch is `agent/<N>` closes issue `N` the same way,
   the branch cited as the anchor instead of the marker; an issue GitHub
   already closed (or a PR with neither marker nor numeric agent branch) is
   left untouched, with no extra API call made for the unnamed case; an
   issue GitHub reports `state_reason: "reopened"` is left alone and the
   skip reported, so a human's re-open is never undone on the hour; and the
   per-call action cap defers rather than floods. On the PR #2812/#2801/#2813
   shape (agent-ops#2851) — one marker-derived target already closed plus a
   second, still-open issue named only by the pull request's own
   `closingIssuesReferences` — both are checked independently and the second
   is closed, citing `closingIssuesReferences` rather than the marker as its
   evidence, while the first is never reclosed. On the PR #2425/#2393 shape
   (agent-ops#2851) — a qualifying merged pull request absent from the
   "most recently updated" window — the persistent, ascending-by-creation
   cursor listing still finds and closes it, saves its own cursor past it,
   and a second pass queries past that saved cursor rather than from the
   start and closes the next stray batch along. On a cursor batch where the
   shared `max_actions` budget is already spent by the time a cursor-sourced
   pull request is reached (agent-ops#2869) — the batch's own close deferred,
   not performed — the cursor is not advanced past it; a later pass, with the
   cursor still at its prior position, finds and closes the same pull
   request's issue, and only then does the cursor advance past it. On a
   cursor-sourced pull request whose named issue 404s on every read
   (agent-ops#2891) — three consecutive passes blocked at the same pull
   request, the cursor held each time and the stall counter incrementing,
   neither skipped nor advanced — the fourth pass skip-lists that pull
   request with a warning distinguishable from the ordinary per-run one, and
   only then does the cursor advance past it, the issue left exactly as
   unclosed as before; a stall that instead resolves on its second pass (the
   close succeeds) clears the counter rather than reaching the threshold, and
   a different pull request blocking the very next pass resets the counter to
   1 rather than accumulating across unrelated pull requests.
8m. <a id="impl-ac-8m"></a>**The closing-keyword and changelog-section checks block, not just
   report (requirements 25a and 25c).** The one piece of requirements 25a
   and 25c that no file in this repository carries is the repo setting that
   makes a red check a blocked merge, so
   `scripts/doctor.sh` verifies it against GitHub directly, in its GitHub
   section: it resolves this checkout's own slug (`lib/version.sh`'s
   `agent_ops_version`), reads `gh api repos/<slug>/rulesets`, and for every
   active branch ruleset whose `conditions.ref_name.include` names
   `~DEFAULT_BRANCH` (the active `default` ruleset targeting the default
   branch), warns — once per context, in one pass — unless its
   `required_status_checks` carries an entry with `context: closing-keyword`
   and another with `context: changelog-section`, each with
   `integration_id: 15368` — the GitHub Actions app every other required
   context is pinned to. A missing entry
   warns that the check reports without blocking, the exact gap PR #256's
   review caught by hand; an entry present without the `integration_id` pin
   warns that any GitHub App reporting a check of that name could satisfy
   it; no active branch ruleset targeting the default branch at all warns
   the same way. The check is read-only, warn-level (the pipeline still
   runs without it) and runs on every `doctor.sh` invocation, so a ruleset
   drifting back to report-only surfaces on the next run rather than only
   when a human reads the repo settings by hand (TD-PPagop-26080802).
8n. <a id="impl-ac-8n"></a>**A claimed item's gone work is caught before the Implementer runs, not
   inside it (requirement 34m).** `test/preflight.test.sh` passes:
   `preflight_done_reason` returns the same reason `work_gone_clearances`
   would give the same item as a blocked entry — a closed issue, a finishing
   source's closed-or-merged pull request, a register row read `resolved` —
   and returns nothing for one still open, for a repo the digest never
   sampled, and for a register-shaped ref pre-flight never fetched a register
   row for (no currently-live source claims one, so the Script always passes
   an empty register map; passing none must decide nothing rather than assume
   open).
   An ordinary issues/tech-debt item whose own claim branch already carries an
   open pull request in the pre-claim digest is reported by
   `preflight_defer_reason` — a defer, never part of `preflight_done_reason`'s
   void-feeding answer — and a finishing source's own `pr-<n>-…`-shaped item
   never asks that question at all; it
   is already answered by the check above. `preflight_branch_merged_reason`
   reads `identical`/`behind` from a stubbed `gh api compare` as already
   merged, `diverged`/`ahead` as still live, and an unreadable or failed
   comparison as deciding nothing; `preflight_existing_branch_source` is true
   for exactly `review-feedback`, `merge-conflicts`, `dequeued`,
   `landing-refusals` and `abandoned-drafts`,
   false for every other source (including one that merely contains one of
   those names as a substring). `preflight_review_feedback_reason` (issue
   #1360), against a stubbed `gh api pulls/<n>/reviews`, reads the item's own
   review id as still blocking when it is the standing `CHANGES_REQUESTED`
   the recomputed blocking-review rule names, and as no longer blocking
   (voided) both when that same reviewer's later review is `APPROVED` and
   when a different reviewer's later `CHANGES_REQUESTED` has taken its
   place; it decides nothing for an item not shaped `pr-<n>-review-<id>`, and
   nothing for an unreadable reviews read, without calling `gh` at all for
   the former. `preflight_abandoned_draft_reason` (agent-ops#2840), against a
   stubbed `gh api pulls/<n>`, reads a `.draft` of `false` as already done
   (the item's own claim marker gone), `true` as still live, and an
   unreadable read or a missing `slug`/`pr_number` as deciding nothing
   without calling `gh` at all for the latter.
8o. <a id="impl-ac-8o"></a>**A void that is both actioned and old drops out of the extract; every
   other one does not (requirement 34n).** `test/cycle-state.test.sh`'s
   `retire_void_items` section passes: an entry whose `{repo, item}` is in
   the actioned set and whose `ts` is at least `void_retire_after_days` old
   is dropped; the same entry with a younger `ts` is kept; an old entry
   *not* in the actioned set is kept; an entry with no parseable `ts` is kept
   regardless of the actioned set; `void_retire_after_days` of `0` returns
   every entry unchanged, including old, actioned ones; and malformed input
   (either JSON argument) returns the original `void_json` verbatim rather
   than raising. The recorded half holds too: `void_retired_items` returns
   one `{repo, item, ts}` per pair — the latest `ts` — dropping repoless and
   itemless events, and `subtract_retired_voids` drops exactly the entries
   whose recorded retirement post-dates the void's own `ts` (an item voided
   afresh after its retirement stays in the extract), returning its input
   verbatim when either argument is malformed, while `void_items` over the
   same log still reports the retired entry — the raw set the dashboard and
   requirement 34c read. `test/cycle-state.test.sh`'s `open_blocked_items`,
   `enabler_eligible_items` and `refinements_map` sections keep asserting
   against the *raw*, unretired void/blocked pairing (`LATEST_UNRESOLVED_JQ`)
   with no retirement arguments in sight, pinning that retirement is a
   property of the extract a caller requests, never of the shared
   blocked/void definition those three read directly off the log.
8p. <a id="impl-ac-8p"></a>**The closing-keyword gate applies to every target repository, not only
   the one carrying the workflow (requirement 25a, TD-PPagop-26080803).**
   `test/closing-keyword-gate.test.sh` passes against a stubbed `gh`:
   `closing_keyword_gate` reads a pull request's body and head branch and
   reports the checker's own verdict as `clean` or `dirty<TAB>reason` — a
   body with no marker on a non-numeric branch is clean, a marker with a
   real closing keyword is clean, prose describing intent without a keyword
   is dirty naming the issue (the regression the underlying checker exists
   for), and an `agent/<N>` branch with no marker is dirty naming the
   missing marker. The two-fault case (no marker *and* no keyword) reports
   both faults, on one line and free of the `::error::` workflow-command
   prefix, since every caller parses the verdict with a single `read`.
   Separately, the cases where the question could not be put report
   `unknown` and exit 0, so a caller warns rather than stalling the item: an
   unreadable pull request, an answer carrying no head branch (which must
   never read as clean — an empty body on an empty branch is the shape of a
   *passing* pull request), and a checker that cannot be run. An empty URL
   remains `dirty`, and none of these is a crash.

   What `agent-cycle.sh` then *does* with each verdict is asserted separately,
   by `test/closing-keyword-wiring.test.sh`, against the two blocks lifted
   verbatim from the script: a `dirty` verdict at the Implementer-side call
   carries on into the Reviewer stage holding the fault (never recording the
   item `attempt-failed`, the refusal this gate deliberately does not make)
   and that fault reaches the Reviewer as a `## Script findings` section of
   its prompt; an `unknown` one warns and hands the Reviewer nothing; a clean
   one does neither, and leaves the prompt byte-for-byte as it was before the
   section existed.
66. <a id="impl-ac-66"></a>**The ready-gate backstop catches a required context with no check run at
   all, and leaves every pre-existing shape alone (issue #1543).**
   `test/review-gate.test.sh` passes, against the same stubbed `gh` its other
   assertions already use, extended to stub
   `repos/<slug>/rules/branches/<base>`: a base branch given alongside an
   all-`pass` check-runs list whose contexts cover every one the ruleset
   names is still `clean`; the same all-`pass` list with the ruleset naming
   one context absent from it is `dirty`, naming the missing context; a
   genuinely failing required check still wins its own `dirty` reason over
   the backstop when both are true at once; the empty-list trap and the
   unreadable-list `unknown` are byte-for-byte unchanged by a base branch
   being passed alongside them; a ruleset this cannot read (an `ERROR` stub,
   the same convention `review_gate_security_alerts`'s own stub uses) skips
   the backstop and reports `clean` rather than blocking; and omitting the
   base branch entirely — every caller that predates this — skips the
   backstop exactly the same way. `review_gate_verdict`'s own existing
   assertions are unchanged, since `handoff_complete_review` and
   `landing_arm` already pass their own `default_branch` through unmodified.
56. <a id="impl-ac-56"></a>**The deterministic pre-flight finds a deleted or edited-away required
   check's producing job, and escalates it (issue #1543).**
   `test/required-check-preflight.test.sh` passes, against a stubbed `gh`:
   `_required_check_preflight_job_ids` extracts every top-level job id from a
   workflow's literal YAML text and nothing from one with no `jobs:` key at
   all; `required_check_preflight_findings` finds the PR #1503 precedent
   itself — a wholly deleted workflow file whose one job is a required
   context — and finds the same fact when the file is merely *modified* to
   drop the job, comparing each side's own commit; a rename that keeps every
   job finds nothing, reading the rename's own `previous_filename` for the
   old side; a file outside `.github/workflows/` is never inspected; a
   dropped job that was never a required context finds nothing; and an
   unreadable ruleset, changed-file list, or base commit each find nothing
   rather than blocking, the same non-blocking convention requirement 66's
   own backstop applies. The finding path exits 0 — asserted both captured
   and uncaptured, with a required context deliberately sorting *after* the
   removed job id, the arrangement under which the loops' own last `grep`
   would otherwise be what the function returned, and the arrangement
   agent-ops's own ruleset is. `required_check_preflight_escalate` — stubbing
   `create_escalation_issue` exactly as `test/crash-loop-escalate.test.sh`
   already does — files exactly one escalation per call, carrying
   `enabler_escalation_label`, a title naming the missing context(s), the
   base branch and the pull request, and a body naming the context, the file
   that used to produce it, the `required_status_checks` rule as the ask, and
   issue #1543 itself; no findings at all calls `create_escalation_issue`
   not once.
25b. <a id="impl-ac-25b"></a>**The tech-debt close-guard finds exactly what requirement 25b's
   evidence rules say it should, posts once per close, and never fails its
   own run (issue #877).** `test/tech-debt-close-guard.test.sh` passes,
   against a stubbed `gh`: an issue not carrying `pw::type:tech-debt` is
   skipped without a single `gh` call; a `completed` close (or an empty
   `state_reason`, GitHub's own default) with a linked closing pull request —
   `closedByPullRequestsReferences`, merged or still open — needs nothing
   further, and the same holds for a linked closing commit
   (`timelineItems`'s `ClosedEvent.closer`); a `completed` close with neither
   kind of link but a comment already on the issue needs nothing further
   either; a `completed` close with none of the three draws exactly one
   comment naming what is missing; a `not_planned` close needs only a
   comment, drawing its own guard comment when none is present; a
   `duplicate` close follows that same comment rule without asking GitHub
   about a closing pull request at all, and its comment names the duplicate
   rather than reporting a completed close, while a `state_reason` this
   script has never heard of is named verbatim under the `completed` rule;
   the stubbed `gh` refuses `--slurp` alongside `--jq` exactly as the real
   binary does (issue #1116), so a comment read that regressed to that
   pairing fails here rather than silently reading every issue as
   comment-less; the guard's
   own past comment on the same issue is excluded when counting "a comment
   already present", so an issue whose only comment is an earlier guard
   comment is still judged unguarded; a comment already carrying this
   close's own `<!-- agent-ops:td-close-guard closed_at=… -->` marker is
   never posted twice, while the same marker naming a *different*
   `closed_at` (an earlier close of the same issue) does not excuse a fresh
   one; a comment-post failure is reported as a warning and the run still
   exits 0; and malformed arguments exit 2 without calling `gh` at all. Every
   path through the script exits 0 except that last usage failure — asserted
   directly, since a red run here must mean the guard could not operate, not
   that a close was irregular.
25c. <a id="impl-ac-25c"></a>**A changelog section is enforced, not requested (requirement 25c,
   D27).** `test/check-changelog-section.test.sh` passes: with no
   `## Changelog` section, a `chore`, `docs`, `refactor` or Dependabot
   `build(deps)`/`chore(deps)` title passes and a `feat`, `fix` or `perf`
   title, or any type carrying `!`, fails naming what is owed, an empty
   title skipping the rule; a section of one or more categories with
   bullets passes, as do `None.`, `None` and `None.` followed by a reason,
   asterisk bullets, indented continuations and nested bullets, CRLF line
   endings, a section that ends at the next level-one or level-two heading,
   HTML comments inside it, and a fenced block (a `td-record`, or an example
   of the heading itself) anywhere in the description; and it fails, each
   with a `::error::` line, on an owing title whose only `## Changelog`
   heading is empty or holds nothing but a comment — the template's
   untouched state, which a non-owing title passes, the shipped template
   file itself being asserted both ways — a lower-case heading holding an
   unknown category (proving the heading is detected case-insensitively), an unknown or mis-cased
   category, a category with no bullet, a duplicated category, loose prose
   or a deeper heading under a category, an indented line before any
   bullet, prose or a bullet as the first line, `Nonetheless` mistaken for
   `None`, `None` alongside a category or a bullet, two section headings
   with content (a comment-only heading beside a real one passes), and a
   fenced example standing in for a real section on a `fix` title.
   A fault on the section's first line reports once, without a cascade;
   distinct faults each report on their own line. No arguments at all is a
   usage error (exit 2). Separately, `test/doctor.test.sh`'s ruleset cases
   (acceptance check 8m) cover the `changelog-section` context beside
   `closing-keyword`.

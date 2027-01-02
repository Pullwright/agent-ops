## Requirements

### Logging and state — requirements, continued (part 2 of 2; 34i–34r: A block whose work is gone is cleared without asking anyone…)

34i. <a id="impl-34i"></a>**A block whose work is gone is cleared without asking anyone.** The
    common way a block ends is not that the impediment lifts — it is that
    somebody finishes the work: the issue is closed, the pull request merged,
    the register entry flipped to `resolved`. None of that emits an event, and
    both readers requirement 34 relies on are blind to it in the same place. The
    Co-Ordinator never revisits the item, because a finished item is offered by
    no source and so never reaches its candidates; the Enabler does, but only
    after `enabler_recheck_hours`, and it pays a full engagement to learn what
    one read of state the cycle already holds would have said. Until then the
    item is reported as blocked, and the count an operator reads at a glance
    says the pipeline is stuck on work that is done.

    So, in the same pre-extract window as requirements 34f and 34g, and against
    the *open* blocked set (34h — a void item needs no unblocking), the Script
    answers one question per item class and logs `unblocked` with
    `by: "work-gone"` and a `detail` naming the fact that decided it:

    - **an issue** (a bare number) — the number is not in that repo's open-issue
      digest (requirement 3b — paged to completion, precisely because this
      test reads absence as closed);
    - **a pull request** (`pr-<n>-abandoned-…`, `-conflict-…`, `-superseded-…`,
      `-review-…` — `WORK_GONE_PR_RE` reads the number off any `pr-<n>-…` shape,
      which is what keeps this rule indifferent to which source minted it) —
      the number is not in that repo's open-PR digest;
    - **a register item** (`TD<date><nn>` or `TD-<scope>-<date><nn>`) — the
      item's own file on the default branch says `status: resolved` or
      `status: not-debt`, read by `scripts/gather-register-status.sh` for the
      blocked ids and no others, so a fleet with no blocked register items pays
      nothing and the read is bounded by the backlog rather than the register.
      It sits above the no-op skip of requirement 3b, like the rest of this
      window, so an item that stays *genuinely* blocked does cost a listing and
      a file read every cycle. Deciding whether to reconcile only after deciding
      whether to run is the cycle-late failure 34f and 34g are placed here to
      avoid, and two reads is a small price beside the Enabler engagements that
      item is already earning;
    - **a project-review recommendation** (`review-<date>-R-NN`) — either of
      two signals, both read by `scripts/gather-review-status.sh` for the
      blocked refs and no others: a *merged* pull request on the default
      branch names that ref, against the repo's 100 most-recently-closed
      pull requests (this is the same test requirement 16 already applies
      when deciding whether to offer the recommendation as a candidate at
      all — the review folder is a point-in-time record no stage ever edits
      to say a recommendation is done (requirement 25), so the merged PR's
      own text naming the ref, put there by the Implementer that closed the
      recommendation out, is the one fact anywhere that answers "is this
      done?"); or every tracking id the recommendation's own "Tech-debt
      item(s): …" line names (one bare `#NNN`, several "and"-joined, or
      every backtick-quoted register id the line carries, so a line naming
      two of them is answered only once both are; a bare id counts only
      standalone, an `owner/repo#NNN`-prefixed reference naming another
      repository's issue rather than one of this repo's) is itself already
      closed or resolved — satisfied by owner action outside this pipeline
      entirely (closing the named issue(s) by hand, or flipping a register
      file's frontmatter directly), which never produces a pull request
      naming the ref, so the first signal alone would leave such a
      recommendation blocked forever. The second signal is decided only
      from digests this same cycle already holds for the repo — its
      open-issue digest (requirement 3b) for a bare id, the register read
      just above for a register id — never a fresh fetch per tracking id,
      so it follows the same "unknown is not gone" rule as every other
      class here: an id absent from, or unresolvable in, either digest
      leaves the *whole* recommendation blocked, and so does a digest that
      cannot be read as the shape it should be — a malformed or non-array
      open-issue digest answers nothing about an id, which is a different
      fact from a digest read cleanly and found not to carry it.
      `work_gone_clearances` reads the two signals as distinct status
      strings (`"merged"`, `"tracked-closed"`) in the same map, each with
      its own `detail` wording;
    - **an implementation-plan task** (e.g. `W10-breach-handling`) — the
      task's own checkbox, in the repo's `implementation_plan_path` document
      on the default branch, is checked (`- [x]`), read by
      `scripts/gather-plan-status.sh` for the blocked ids and no others. This
      is certain only when exactly one task-list line in the document names
      the id as a whole word; two such lines, or none, decide nothing.

    Four properties make this safe enough to run unattended:

    - **Unknown is never gone.** A repo missing from the digest, a digest
      carrying `ok: false`, an id no register file claims by `id` or
      `legacy-id`, a review ref no merged pull request's title or body names
      and whose own tracking id(s) are not every one confirmed closed or
      resolved in the open-issue/register digests already in hand, a
      plan id no task-list line names (or that two of them do), all decide
      nothing and leave the item blocked. The failure is a delayed clearance,
      which costs a cycle; the other direction clears a block out from under
      work that is still real, which costs a cycle an hour until someone
      notices.
    - **A renamed repo's digest is still found.** For the issue and
      pull-request classes above only, the block's `repo` is resolved through
      `config_repo_slug_aliases`' `{old_slug: current_slug}` map (built from
      every configured repo's own `previous_slugs`, agent-ops#2064) before the
      digest lookup, since SOURCE_STATES_JSON is always keyed by a repo's
      *current* configured `slug` — without this, a block recorded under a
      slug the repository no longer has would read exactly like "a repo
      missing from the digest" above, forever rather than merely until the
      recheck window. BLOCKED_JSON's own `.repo` already arrives canonical by
      the time it reaches this function — `open_blocked_items` resolves it
      through the same map before emitting it (agent-ops#2548) — so this is
      a second, harmless application to an already-canonical value, not the
      one that does the work of surviving the rename; the aggregate's own
      canonicalization is. The register/review/plan status maps are
      looked up by the block's own `repo` unresolved, since each is already
      keyed by whatever repo its own blocked-id grouping was given, not by
      this digest.
    - **The findings sources are excluded, and that is not an oversight.**
      `gather-findings.sh` degrades to `[]` on an API error by design
      (requirement 3), because a Co-Ordinator that sees no findings declines and
      the two agree. Read as a clearing signal the same `[]` says "every alert
      is fixed", so one 403 would clear every alert block on the fleet. A
      human-visibility
      item (`human-visibility-<hash>` — requirement 38e) is excluded for the
      plainer reason that it has no completion signal to read at all —
      GitHub's own live pull-request state *is* the item,
      and its own re-derivation is what
      `gather-human-visibility-hygiene.sh` itself repairs. It remains the
      Enabler's, exactly as before.
    - **It clears, it never voids.** The event is `unblocked`, which requirement
      34 calls the safe direction — a wrongly cleared item becomes a candidate
      again, is offered by no source, and nothing happens. A void is terminal
      (34c) and must be corroborated (34d), and neither is what a deterministic
      tidy-up has earned.

    The rule has one implementation, `work_gone_clearances` in
    `lib/work-gone.sh`, which is pure: it decides from the blocked set, the
    digests and the three side-channel status maps (register, review, plan) it
    is handed, and reads nothing itself.
34j. <a id="impl-34j"></a>**A structured dependency is held, and released, by code — never by a
    model re-reading prose.** `Blocked-by: #195` (same repo) or
    `Blocked-by: owner/repo#195` (a repo this pipeline also walks), one or
    more comma- or whitespace-separated references on their own line in a
    GitHub issue's body or any comment in its thread, names a specific item
    whose live open/closed state — not a narrative account of it — decides
    the block. This exists because prose did not survive being re-judged: a
    note like "hold until #195 is merged" is only ever a description of a
    moment, and the moment it describes can pass without the note changing.
    Four issues (#196–#199) recorded exactly that — the initial re-check
    correctly cleared them within 43 minutes of #195 actually merging, and
    the same stale sentence then re-blocked more than one of them again,
    each false block costing a full Enabler engagement to undo, because the
    only reader of the note was a Co-Ordinator asked to re-examine it
    (requirement 18a) from nothing but the paragraph itself. A reference is
    immune to this by construction: nothing here ever trusts what a
    `Blocked-by:` line asserts happened, only what re-checking the number it
    names says *now* — so a stale line naming an already-closed item is
    inert, not wrong, and never needs to be edited out for the mechanism to
    stay correct (contrast the Enabler's own remedy below, which is about
    the next dependency, not this one).

    Two deterministic mechanisms apply it, both reusing data the cycle
    already holds and asking no model anything:

    - **Holding.** `scripts/gather-issues.sh` drops a candidate whose thread
      names a `Blocked-by:` reference that is not closed — checked live,
      per reference, the moment its whole thread is in hand — the same way
      it already drops an assigned or `blocked`-labelled issue (requirement
      3j). An item newly declaring a dependency therefore never reaches the
      Co-Ordinator and never earns an `attempt-failed`: the dependency holds
      it before the pipeline's own notion of "blocked" is ever written, at
      zero cost beyond the one `gh` read per reference the candidate would
      otherwise have spent a full evaluation on anyway. That holding is as
      recent as the band it filtered only for the `Blocked-by:` reference
      itself: requirement 48 runs this gatherer for one repository per cycle
      per node, so a dependency that a repository's thread gained *after*
      its last turn does not hold its candidate out of that node's digest
      until the repository's next turn comes round — resolving it needs the
      whole thread and a live per-reference check, the expensive work
      requirement 48 exists to skip on a replayed repository's off cycles.
      An assignment or a `blocked` label gained in that same window does not
      wait that long: 3j's own assigned/`blocked`-label drops are re-applied
      to a replayed band too, every cycle, from `gather_source_state`'s own
      already-sampled labels and assignee (`issue_state_reapply`,
      lib/candidate-select.sh), which costs no further GitHub read
      (agent-ops#1095).
    - **Releasing.** Against the *open* blocked set (34h), in the same
      pre-extract window as 34f, 34g and 34i, the Script reshapes this
      cycle's own freshly gathered `issues` *and* `tech_debt` candidates
      (agent-ops#2604) to a single `repo → item → thread` map, keyed by each
      candidate's own number, and clears any blocked issue or tech-debt item
      found there whose thread still carries a `Blocked-by:` line: presence
      in that map, on its own, already proves gather-issues.sh's or
      gather-tech-debt.sh's holding check found every reference resolved
      this same cycle, so the release asks no second question of GitHub —
      it reads the holding check's own verdict rather than re-deriving one.
      The two bands are concatenated before keying, `tech_debt` last — they
      partition a repo's open issues by the `pw::type:tech-debt` label
      (gather-issues.sh excludes it, gather-tech-debt.sh keeps only it), so
      a number legitimately appearing in both never happens; the ordering
      only decides which entry would win if that partition were ever
      violated, not a case this reshape expects to hit. An item excluded
      from this cycle's candidates for *any* reason — a reference still
      open, an assignment, the `blocked` label, or simply a repo this cycle
      did not walk — is absent from the map and decides nothing, the same
      "unknown is never gone" rule requirement 34i's clearances observe. A
      repository whose `issues`/`tech_debt` band requirement 48 replayed
      from this node's expensive-gather cache rather than reading fresh
      counts as one this cycle did not walk, and is narrowed out of the map
      before the reshape: its bands carry the holding check's verdict from
      whenever its own last turn was, which is not the proof this release
      reads. A blocked entry whose own `kind` is `"needs-refinement"`
      (requirement 34e) is never released this way, whatever its thread
      still carries (agent-ops#3219): that block's premise is "nobody has
      specified what done means for this item", a question a resolved
      dependency never answers, unlike an ordinary block's "waiting on this
      dependency" — clearing one on a stale `Blocked-by:` line it merely
      predates only re-exposed it to the identical Refiner verdict on no new
      facts, repeatedly. Logged `unblocked` with `by: "dependency-resolved"`
      and a `detail` naming the reference(s) that resolved.

    The rule has one implementation, `dependency_clearances` in
    `lib/dependency-gate.sh`, alongside the parser, `dependency_refs`, that
    both mechanisms share.

    **GitHub's own native Issue Dependencies feature (agent-ops#2422) is
    honoured the same way, as a second signal alongside the `Blocked-by:`
    text convention — never a replacement for it.** `dependency_native_open_ref`
    (`lib/dependency-gate.sh`) reads the REST `issues/<n>/dependencies/blocked_by`
    endpoint live, and reports the first still-open issue it names (same- or
    cross-repository, displayed the same `#195`/`owner/repo#195` way a text
    reference is) — or nothing, when it names none, or every one it names is
    already closed. A read that fails names nothing, so nothing is held:
    `dependency_native_blocked_by` prints `[]` rather than assume a block on
    an API hiccup, the same direction an unreadable *thread* takes for the
    text convention. A dependency the payload does name but gives no `state`
    for counts as still-open instead — the fail-safe direction an
    unverifiable `Blocked-by:` reference already
    takes. `issue_blocked_by_ref` (`lib/issue-prefetch.sh`), the one call site
    both gatherers' holding check already made, tries the text convention
    first and falls through to the native check only when the thread names no
    still-open `Blocked-by:` reference — none at all, or every one it names
    already closed — so an open text reference, where both conventions name
    one, decides the block exactly as it already did. Holding
    applies identically either way: a candidate naming an open native
    dependency never reaches the Co-Ordinator, on the same terms as 3j/3t's
    own text-based drop above.

    **The live native read is made only for an issue that has a native
    dependency to read.** The endpoint answers about one issue at a time and
    both gatherers' candidate loops are uncapped, so a read per candidate
    would cost one REST call for every candidate the holding check does not
    drop — the one-call-per-surviving-candidate shape requirement 3j's own
    GraphQL listing walk (agent-ops#1085) exists to have removed. GitHub
    reports each issue's own dependency counts on that same listing page, at
    no further call, page or rate-limit point: `issue_prefetch_open_issues`
    carries them through as `issue_dependencies_summary`, and
    `issue_prefetch_native_dep_skip_set` (`lib/issue-prefetch.sh`) names the
    issues whose counts say there is nothing to find, which each gatherer
    skips the native read for by passing `issue_blocked_by_ref` the empty
    number it already reads as "check the text convention alone". The
    pre-filter is stated as what may be skipped, so every way of not knowing
    — a summary absent, null or non-numeric, an issue the array does not
    describe, the computation itself failing — falls back to making the read,
    and no change in what GitHub returns can quietly switch native blocking
    off.

    **Releasing is not symmetric with holding.** This requirement's own
    release mechanism reshapes a cycle's freshly gathered `issues` and
    `tech_debt` candidates into a `repo → item → thread` map and reads a
    `Blocked-by:` *line* out of that thread, so an item whose dependency was
    declared natively only — no text line anywhere in its thread — yields no
    clearance, and therefore no `unblocked` event. The gatherer-level hold is
    unaffected either way: an item merely dropped by the holding check above,
    never recorded blocked, reappears as a candidate the moment the native
    dependency closes, because nothing persisted that drop. A block that did
    reach the log stays there until an Enabler engagement clears it: the one
    re-fetch outside the gatherer — requirement 35g's own live re-check of a
    stale-gather candidate (`lib/eligibility.sh`) — reads the native
    dependency through the same `issue_blocked_by_ref`, but only ever to
    *hold* the item out of Enabler eligibility, never to release a block.
    Recorded as tech debt in
    agent-ops#2459 rather than fixed here; the Implementer is instructed to
    record a dependency both ways (`prompts/implementer.md`), so an item this
    pipeline blocks itself carries the text line the release reads.

    This binds to GitHub issues only, for the same reason requirement 18a
    does: they are the one blocked-item shape with a thread the cycle
    already reads whole — a tech-debt item is one of these, being simply a
    GitHub issue carrying `pw::type:tech-debt` (D15 as revised). It does not
    need requirement 3b's fingerprint extended to cover it: a same-repo
    reference's state is already part of that repo's `issues` digest (open
    issues) or claim signal (open PRs), and a cross-repo reference needs its
    own repo configured and walked for the same reason 34i's register/
    review/plan reads do — so the reference resolving always changes the
    `issues` array gather-issues.sh hands the Co-Ordinator, or the
    `tech_debt` array gather-tech-debt.sh does for a tech-debt item (either
    way, a previously excluded candidate now appears), which requirement 3b
    already fingerprints verbatim, waking the fleet within the hour without
    a dedicated projection.

    A model's part in this is deliberately narrow. Nothing here edits an
    issue's body — an agent rewriting a human's own text is a cost this
    convention does not need paid, since a stale reference is inert rather
    than misleading. The Enabler, examining a blocked or refinement-class
    item and recognising an unstructured dependency note it cannot itself
    act on, may post one comment naming the structured form the pipeline
    can read (requirement 36's existing "one concise comment" power,
    spending nothing new); the comment becomes part of the thread this
    convention already reads, so a human — or the Co-Ordinator, next time it
    is asked to select this item — can adopt it verbatim.
34k. <a id="impl-34k"></a>**Act on void: close the GitHub object a void names.** A void
    (requirement 34c) already stops the item being selected again, but
    nothing before this touched the *object* it is about — an obsolete draft
    pull request or a superseded issue stayed open on GitHub, visible to
    every human and to every tool that reads the repository rather than this
    pipeline's own log, and kept being re-derived void by cycle after cycle
    with nothing ever said to it (issue #240; poetic-fiddle #190/#214 were
    re-derived void on 7+ separate cycles and never closed). Void tombstones
    are private state, and the world they describe was never corrected.

    So, in the same pre-extract window as 34f/34g/34i, against `void_json`
    (the full void set — an already-void item needs no unblocking, but it
    still names an object that may need closing), the Script asks
    `scripts/close-void-github-items.sh` to close it, for the two id shapes
    that name a GitHub object at all (the same shapes requirement 34i's own
    work-gone rule reads, from the one definition in `lib/work-gone.sh`):

    - **an issue** (a bare number) — closed, with a comment carrying the
      void's own `detail` (the reason) and `evidence`, iff GitHub still
      reports it open;
    - **a pull request** (`pr-<n>-abandoned-…`, `-review-…`, `-superseded-…`)
      — closed the same way, iff still open.

    **The `-conflict-`, `-dequeued-`, `-redhead-` and `-landing-refusal-`
    shapes are excluded from the pull-request case
    above.** `pr-<n>-conflict-<head-sha>` names the pull request only to say
    the *conflict* on it resolved — the void is about the conflict, not about
    the pull request, which stays a live, ready PR of ours the moment the
    shape is voided. Closing it here would discard exactly the work
    requirement 34's `merge-conflicts` source exists to protect, and did, for
    real: pull request #264 — the first raising of the branch that became
    #273, carrying a human `CHANGES_REQUESTED` review round — was closed
    unmerged when the unrelated item `pr-264-conflict-…` was voided after its
    conflict resolved, and both the PR and the review round were lost
    (TD-PPagop-26080901). `pr-<n>-dequeued-<head-sha>` (requirement 3z) makes
    the identical shape of claim about a dequeue rather than a conflict — the
    pull request stays live and ready, waiting on the human's own re-queue —
    so it is excluded on the same reasoning (TD-PPagop-26081409).
    `pr-<n>-redhead-<head-sha>` (requirement 3aa, issue #3048) makes the
    identical shape of claim about a required check rather than a conflict or
    a dequeue — the pull request stays live and ready, waiting on nothing but
    a fix to the failing check — so it is excluded on the same reasoning.
    `pr-<n>-landing-refusal-<ids>` (requirement 53, issue #979) makes the
    identical shape of claim about a comment-reconciliation refusal instead —
    the pull request stays live and ready, waiting on nothing but the answer
    a landing-refusals Implementer round already gave it — scoped to the
    unreconciled comment ids exactly as `-conflict-`/`-dequeued-`/`-redhead-`
    are scoped to a head SHA, so it is excluded on the same reasoning. So a
    void of any of the four shapes closes nothing: it is left
    exactly like a void shape that names no GitHub object at all, below. The
    exclusion is decided before the per-call action cap, exactly as the
    `stage` gate below is: these shapes are never actionable on any cycle, so
    they must neither consume one of the three slots nor be counted in the
    overflow the cap reports — a deferred count naming work nothing will ever
    do would have the Script log that warning every cycle in perpetuity,
    since a shape this never closes never earns the `void-object-closed`
    that would retire it under requirement 34n. It is nonetheless
    *reported* — an `ineligible` action naming the item and why
    (`not-a-closable-shape`, or `unrecognised-stage` for the gate below) —
    which the Script logs nothing for, exactly as it logged nothing for a
    silent skip. What the report buys is that every candidate handed to the
    sweep produces either one line of output or one count in the deferred
    overflow, which is the property requirement 51's own zero-actions
    `warning` rests on: without it, a repo whose unretired residue is
    entirely these never-actionable shapes — the ordinary steady state, for
    as long as 34n has not retired them — is indistinguishable from a sweep
    that has stopped producing anything at all, and would raise that warning
    on every cycle for weeks (agent-ops#3047, PR #3053 review).

    **`pr-<n>-superseded-<head-sha>` is not excluded.** A Dependabot bump a
    newer open bump has made moot (requirement 3s) mints this sibling shape
    instead of `-conflict-`, and its void makes the opposite claim — the pull
    request itself is moot, not merely its conflict — so closing it discards
    nothing (TD-PPagop-26081304). It closes through the ordinary
    pull-request branch above, with requirement 34d's own live corroboration
    (author still Dependabot, a newer open bump of the same family still
    open) standing in the same place #264's empty-diff test does for
    `-abandoned-`/`-review-`. Distinguishing the two shapes at the id, rather
    than reading the void's reason, is what lets this close resume without
    re-admitting the `-conflict-` shape #264 cost this pipeline: the two
    claims never share an id again.

    **Which obsolete pull requests this can actually reach.** The close above
    fires on a *corroborated* void, and requirement 34d corroborates the two
    closing shapes strictly for this reason: a `pr-<n>-abandoned-…` or
    `pr-<n>-review-…` void whose pull request is still open, still changes
    files against its base, and does not carry the human-applied `obsolete`
    label is refused, so an open draft that is obsolete rather than
    already-landed reaches this close only once a human has said so. Absent
    the label, it is escalated to a human instead — the Enabler adjudicates
    through the same guard, refuses it for the same reason, and raises the
    issue. That is the deliberate trade #264 bought: "this draft is no longer
    wanted" is a judgement no API call corroborates on its own, and a
    pipeline that closes live branches on an uncorroborated judgement
    destroys work. The `obsolete` label (TD-PPagop-26081308) is the
    corroborable form of that judgement — applied only by a human, never by a
    pipeline stage — so the leading example above, the obsolete draft that
    stayed open, is reachable by this close once the human who knows it is
    unwanted says so on the pull request itself, alongside the cases the API
    can confirm outright: the pull request already closed, or its diff
    already empty against the base. The close comment names the label whenever
    the closed pull request carries it (`scripts/close-void-github-items.sh`)
    — its presence re-checked live, presence being all the sweep can know —
    so the action stays auditable from the comment alone. And because the
    prohibition on a stage applying the label is only as strong as the names
    the config may take, `scripts/doctor.sh` fails a config that gives any
    configurable label key the name `obsolete`, case-insensitively as the
    guard reads it: `pr_label` alone is projected onto every draft the
    Implementer raises, so one configured name would hand this close every
    live draft at once — the same key-level guard the issue-side label keys
    already carry against `blocked`.

    Every other void shape — a tech-debt register id, a project-review ref,
    an implementation-plan task id — names something that is not a GitHub
    object to close, and requirement 34k does nothing with it; a register id
    is instead requirement 34n's own register-status signal's concern,
    below.

    **Only a corroborated void — the three stage writers, and the delegate
    mandate's own act.** `void_json` holds the unresolved `item-void` events
    of all three stage writers (Co-Ordinator, Enabler, Implementer), and
    requirement 34d's guard corroborates every one of them before it is
    logged (issue #243), so each is eligible here. `stage: "decision"` — the
    void requirement 36f's `corroborate-void` act writes — is eligible too,
    on its own corroboration rather than the guard's: a decision taken under
    the delegate mandate, filed as a closed `pw::decision` issue, and left
    un-reopened for the whole of `decision_veto_window_hours`. That is what
    this close was always waiting for on a `pr-<n>-abandoned-…` or
    `pr-<n>-review-…` draft that still changes files — the judgement, not the
    machinery — so nothing else here changes to admit it: the one-shot rule,
    the action cap, the `-conflict-`/`-dequeued-` exclusion and a human's
    plain re-open each apply to it exactly as to any other corroborated void.
    `void_json` also holds the Script's own pre-flight voids (requirement
    34m), and the `stage` gate below excludes them: a pre-flight void closes
    no GitHub object, so a finishing-source item it voids leaves its pull
    request open for a human, or for a later corroborated void, to close. Each candidate still carries its event's `stage`, and
    `close-void-github-items.sh` still gates on it — an uncorroborated
    `item-void` must never reach this point, but if one somehow did (a future
    writer that bypassed the guard, a malformed or stageless entry), the gate
    is what stops it closing a live issue on an unexamined claim. An
    ineligible void is left exactly as a register id is — unprocessed and
    unmarked, so nothing stops a later pass acting on it once it is
    corroborated. The one-shot rule immediately below is the second,
    independent bound — recovery rather than precondition — and a human's
    plain re-open wins permanently.

    **Acted on at most once, ever — deliberately not tied to the void
    clearing.** `void_object_closed_items` (`lib/cycle-state.sh`) is the set
    of `{repo, item}` pairs a `void-object-closed` event already names; the
    Script excludes them from every future pass, regardless of what happens
    to the object afterwards. This is not the same safety margin as 34d's
    corroboration — it exists because closing is an action with a visible,
    somewhat blunt side effect (a comment on someone's issue), and a human
    who simply reopens the object, without going through the sanctioned
    `unvoid_label` route (34f) that actually clears the void, must not have
    it closed on them again next cycle. `unvoid_label` remains the only way
    to make the *void* itself go away; this only ever runs once regardless.

    Bounded and idempotent: three actions per repo per cycle (the overflow
    reported, never silent, same as every other sweep here), and a `gh` read
    before every close means the worst outcome of two nodes racing is both
    finding nothing left to do. Skipped on `--dry-run`.
34m. <a id="impl-34m"></a>**A freshly claimed item gets the same gone-work check, before the
    Implementer runs, not inside it.** 34i clears a *blocked* item's void
    without asking anyone, from digests the cycle already gathered; a
    candidate this cycle just won the claim on has never been blocked, but
    the question — is this item's work already done? — is identical, and
    just as often the answer (TD-PPpfid-26072801: merged and register-flipped
    15 minutes before the review window this fixed opened, then re-selected
    and re-implemented 21 hours later — a full Implementer engagement to
    learn what one `gh` read already sitting in the cycle's own gathered
    state would have said). So, immediately after the claim loop of
    requirement 17a wins and before the workspace clone, the Script runs
    `lib/preflight.sh`'s `preflight_done_reason` against the winning
    candidate alone: `source_states_json` (requirement 3, gathered for every
    repo the cycle walked, well before the claim) answers it for an `issues`
    item (closed) and for a finishing source's item (its pull request closed
    or merged). A register-shaped ref would additionally cost one fresh
    `gather-register-status.sh` read, scoped to the one item, because a
    freshly claimed item was never a member of the blocked set
    `register_status_json` is otherwise scoped to — but no currently-live
    source claims a register-shaped ref (the `tech-debt` band moved to
    `pw::type:tech-debt`-labelled issues, agent-ops#875), so the Script passes
    an empty register map for every source; `gather-register-status.sh` and
    the register map parameter it feeds remain for a repository that has not
    migrated off register-shaped refs, and for `register_status_json`'s own
    blocked-set pass (requirement 34i). Every other source is left
    to the Implementer, exactly as before — this is the three done-signals
    34i already reads deterministically, reused, not a new one invented for
    the occasion.

    One more done-signal runs alongside `preflight_done_reason`, cheap
    enough to cost no clone of its own: **the claimed branch is already
    merged into `default_branch`**
    (`lib/preflight.sh`'s `preflight_branch_merged_reason`): one live
    `gh api repos/<slug>/compare/<default_branch>...<branch>` call —
    `identical` or `behind` means every commit on the branch is already an
    ancestor of `default_branch`, so the draft's work landed some other way
    while it sat. Run only for `review-feedback`, `merge-conflicts`,
    `dequeued`, `landing-refusals` and
    `abandoned-drafts` — the five sources whose branch and pull request
    predate the claim (`lib/preflight.sh`'s
    `preflight_existing_branch_source`) — and never for an ordinary
    `issues`/`tech-debt` claim, whose branch the Script has just created at
    `default_branch`'s own head: comparing it against that same head the
    moment the claim is won would always read `identical` and void every
    ordinary claim on its first tick. Under squash-merge — the configured
    repositories' merge mode — a merged branch reads `diverged`, so this
    signal actually catches only a true merge, a fast-forward, or a branch
    carrying nothing of its own; the narrowing is false-negative-only (a
    missed hit costs an Implementer engagement that discovers the same
    thing, never a wrong void).

    A third done-signal runs alongside the other two, scoped narrower still:
    **the claimed item's own blocking review has already been superseded**
    (`lib/preflight.sh`'s `preflight_review_feedback_reason`, issue #1360).
    `work_gone_clearances`'s PR-shaped clearance answers "is the pull
    request itself closed or merged?" for every `pr-<n>-…` shape alike, a
    `review-feedback` item's `pr-<n>-review-<id>` included — but a review
    round can be answered, and the same reviewer's `CHANGES_REQUESTED`
    superseded by their own later `APPROVED`, with the pull request staying
    open throughout, so that clearance never fires for it. Run only for
    `review-feedback`, the one source whose item names a specific review:
    one live `gh api repos/<slug>/pulls/<n>/reviews` call, recomputing
    "the review currently blocking" via `lib/handoff.sh`'s `handoff_latest_
    positions` — the same call `scripts/gather-review-feedback.sh` makes when
    deciding whether to offer the candidate at all (requirement 34a's one
    shared definition — the same standing-position-per-reviewer rule,
    deliberately called without a bot filter here too, since a bot
    reviewer's own `APPROVED` is exactly the signal that answers its
    `CHANGES_REQUESTED` in the first place) — a hit is the ref's own review
    id no longer matching that recomputed blocking review, whether because
    it now stands answered or because a newer round from another reviewer
    has taken its place. This exists because the Script's own gather can go
    stale between when a round is answered and when the item is dispatched:
    requirement 48's `expensive-gather` cache reads `review_feedback` fresh
    for only one configured repository per cycle, per node, and every other
    repository/node replays its own last-cached raw gather unverified —
    `work_gone_clearances` and requirement 34j's dependency reconciliation
    both already narrow to the repos a cycle read fresh for exactly this
    reason, but a `review-feedback` item is never a member of the *blocked*
    set either narrowing operates over, so neither one ever saw it. This one
    live call, paid once per claim, closes that gap at the point closest to
    the engagement it would otherwise waste, regardless of which cache or
    race produced the stale ref.

    A fourth done-signal runs alongside the other three, scoped to
    `abandoned-drafts` alone: **the claimed item's own pull request has
    stopped being a draft** (`lib/preflight.sh`'s
    `preflight_abandoned_draft_reason`, agent-ops#2840). `scripts/gather-
    abandoned-drafts.sh`'s own definition of a candidate is "open and is a
    draft — a draft is precisely the Implementer's own claim marker", so a
    live `isDraft: false` read is, on its own, the complete and correct
    signal that the candidate has moved past "abandoned", whether because
    some other node already finished it, a human already un-drafted it, or
    it merged and reopened under another ref. `prompts/coordinator.md`'s own
    instruction to read a non-fresh candidate live before selecting it is a
    *prompted* safeguard for the same fact, not a Script-enforced one, and
    this deterministic check is the backstop for exactly the gap a prompted
    instruction leaves open: PR #2838 was selected twice at a head already
    open, non-draft and CI-green, each selection costing a full Implementer
    engagement to rediscover that fact. One live `gh api repos/<slug>/
    pulls/<n>` call, reading `.draft`, using the `pr_number` the claimed
    candidate already carries (requirement 3v's `pr_number_for_candidate`) —
    run only for `abandoned-drafts`, the one source whose claim marker is
    specifically "is a draft".

    A hit from any of the four done-signals logs `item-void` (stage
    `preflight`) with the reason `work_gone_clearances`,
    `preflight_branch_merged_reason`, `preflight_review_feedback_reason` or
    `preflight_abandoned_draft_reason`
    gives, releases the claim (requirement 17a's release rules) and ends the
    cycle — no Implementer engagement spent. None needs a corroboration
    guard of its own (requirement 34d exists to catch a model's fabricated
    citation, and there is no model in this path to fabricate one): the
    evidence is read directly off `gh`/the register file/the cycle's own
    pre-claim digest, the same ground truth requirement 34d's guard checks a
    citation against. The first three are safe to make terminal for the
    same reason the 34i signals are: each fact, once true, stays true — the
    staleness of a pre-claim digest can only delay such a fact's arrival,
    never assert one that later becomes false.

    `preflight_abandoned_draft_reason` is the exception: draft status is
    reversible in this system's own vocabulary (`convert_to_draft`, modelled
    by `lib/reconciliation-gate.sh`'s own anchor logic and performed by the
    decision-veto sweep itself, `lib/decision-veto.sh`), so a pull request
    this signal voided for leaving draft can later be converted back to
    draft at the same head, with no new commits, and re-abandoned. Because
    `scripts/gather-abandoned-drafts.sh` scopes its candidate ref to the
    head SHA alone (`pr-<n>-abandoned-<head-sha>`; see that script's own
    "Why the ref is scoped to the head SHA" section), the re-abandoned pull
    request re-mints the identical ref by design, and the terminal void
    (requirement 34h) suppresses it — indefinitely, because
    `scripts/close-void-github-items.sh`'s stage gate actions only `stage`
    values `coordinator`, `enabler`, `implementer` and `decision`, never
    `preflight`, so this void never closes the pull request itself and
    requirement 34n's retirement criterion (actioned *and* old) never fires
    for it. Recovery is a human's hand-appended `unvoided` label
    (requirement 34c), or any new commit landing on the branch, which moves
    the head SHA and lets the next gather mint a fresh, unvoided ref
    instead of the suppressed one. The signal still voids rather than
    defers (`preflight_defer_reason`, below): the defer path would re-pay
    this same live read and re-release the claim every cycle the stale ref
    is reoffered, whereas this void is paid once — once a new commit moves
    the head, the next fresh gather does not re-mint the voided ref at all,
    so nothing is lost by leaving the narrower re-draft-at-the-same-head
    edge to the slower, human-mediated recovery routes above. Either way
    this fails safe: the consequence is a stalled, recoverable draft
    candidate left void longer than necessary, never live work silently
    discarded.

    **An open pull request already carrying the just-claimed branch defers
    the claim instead of voiding it** (`preflight_defer_reason`, agent-ops
    #279) — checked for every item whose id is not a finishing source's own
    `pr-<n>-…` shape (that shape is already answered by
    `work_gone_clearances`), read from the same pre-claim digest's
    `open_prs[].h`. It is the one pre-flight fact that can become false
    again — the pull request it names may close unmerged tomorrow — and its
    usual cause is narrower still: the digest is sampled before the
    Co-Ordinator engagement, and a branch claim is create-only (requirement
    17a), so winning the claim proves the ref did not exist at claim time
    and the digest's pull request is very likely already gone. A void is
    terminal (requirement 34h: never re-selected, never re-examined, cleared
    only by a human) — voiding on a reversible, probably-stale fact would
    retire live items silently, with nothing to prompt the human who alone
    could unvoid them. So a hit logs a `warning` naming the repo, item and
    reason, releases the claim, and ends the cycle: the item is free again
    the next cycle, judged against a fresh digest. The check is nearly
    unreachable by construction (the create-only claim excludes a live PR's
    branch, and `scripts/sweep-orphan-branches.sh` refuses to delete a ref
    with an open pull request) and is kept as defence in depth: it is cheap,
    pure, and the state it names — however it arose — is one this cycle must
    not spend an Implementer on either way.
34n. <a id="impl-34n"></a>**A void that is both actioned and old retires from the extract.**
    Requirement 34c's only exit from void is a human's hand-appended
    `unvoided` — deliberately, since nothing else may reason its way out of a
    terminal state — so the *set* nothing ever leaves grows by one entry for
    every item ever voided, forever. On 2026-08-12 it reached 122 entries and
    133,615 bytes, past `MAX_ARG_STRLEN` (131,072 bytes): every node's cycle
    died at `execve` with `Argument list too long`, before the Co-Ordinator
    ever ran, for roughly two hours across the fleet (issue #309). Requirement
    4g's stdin-only delivery is what stops that failure recurring; this is
    what stops the growth that caused it, by retiring an entry once holding
    onto it no longer buys anything.

    An entry retires once it is both:

    - **actioned** — one of seven signals, one per class of void shape, none
      of them a model's judgement:

      - an issue or pull request GitHub itself reports closed
        (`void_object_closed_items`, the set requirement 34k's sweep already
        maintains) — the bare-issue shape and the non-`-conflict-`
        `pr-<n>-…` shapes 34k's sweep itself acts on;
      - a tech-debt register row whose own file on the default branch says
        `status: resolved` or `status: not-debt` — requirement 34i's own
        "the work is gone" statuses, read for the still-unretired void
        register ids (a `TD<date><nn>`/`TD-<scope>-<date><nn>` shape) by a
        further `scripts/gather-register-status.sh` call per repo, alongside
        the one requirement 34i already makes for that repo's blocked ones;
      - **liveness**, for the five shapes the cycle already gathers as
        structured data each cycle (TD-PPagop-26081303, extended by
        TD-PPagop-26081409 and agent-ops#646): a
        `dependabot-alert-<n>`/`code-scanning-alert-<n>`, a `human-visibility-<hash>`, either
        merge-conflicts shape
        (`pr-<n>-conflict-<head-sha>`, which 34k deliberately excludes from its
        own close, and `pr-<n>-superseded-<head-sha>`, which it closes — both
        come from the same gather, so the same absent-from-it test decides
        both, redundantly for the second, which also earns a
        `void-object-closed` once that close lands), a
        `pr-<n>-dequeued-<head-sha>` (requirement 3z, excluded from 34k's own
        close for the same reason the conflict shape is), or a
        `failed-run-<…>` is actioned once its id is (a) absent from this
        cycle's own gather for its source, decided only when that source's
        gather succeeded this cycle, and (b) nothing else — liveness is not
        itself the age test, which the second half of this rule still
        applies uniformly. Age-only retirement for these five shapes was
        considered and rejected: a void whose id is *still being gathered* —
        a still-open alert, a workflow still failing, a PR still conflicted or dequeued — is doing live
        suppression work every cycle, and retiring it on age alone would
        re-expose the item to be rediscovered void all over again, the exact
        rediscovery churn requirement 34k exists to stop. "This cycle's own
        gather" is, for the first four, the same array the Co-Ordinator's
        runtime input already carries for that repo — read from the tee
        files `gather_findings`/
        `gather_merge_conflicts`/`gather_dequeued`/
        `gather_human_visibility_hygiene` already write during the
        repo walk, before
        claim exclusion narrows them (a claimed alert is still an open one),
        so this costs no further `gh` call; "that source's gather succeeded"
        is a `.ok` marker each of those four functions writes *only*
        alongside its tee file — never on its own, since a marker with no
        array beside it reads downstream as "gathered, found nothing", the
        one sentence it exists to stop the cycle saying — and only when that
        read also succeeded: gather-findings.sh's own exit code for the alert
        shape, stderr emptiness for the other two, which never signal failure
        via exit code by design (see their own headers). The
        merge-conflicts shape is the one whose id is minted per occurrence
        rather than per object — a fresh `<head-sha>` mints a fresh id, so no
        two ever coalesce — which makes it the fastest-growing member of
        this class; it needs nothing beyond the ordinary liveness rule, since
        `scripts/gather-merge-conflicts.sh` re-gathers the source on that
        repository's own turn (requirement 48 — every cycle before it, one
        cycle in `repositories` since) and stops yielding the id the moment
        the conflict resolves. The narrowing costs a rotation, never a wrong
        answer: a cycle that replays the band writes no
        `merge-conflicts-<repo>.ok` marker, and the liveness pass reads an
        absent marker as "unsampled", so the void is held to that
        repository's next turn rather than retired on a stale array.

        The `human-visibility-<hash>` shape (agent-ops#646) joins on the same
        rule and needs one thing none of the others do. Its ref is a digest
        of the surviving violations' own `pr_url|detail` pairs, so — unlike
        every `pr-<n>-…` shape — a
        violation set that merely *changes* mints a different ref rather than
        dropping this one, and the void of the superseded ref is dead weight
        from that moment on; the absent-from-this-cycle's-gather test is
        exactly right for it. What differs is the walk. The human-visibility
        band is built only for repos the union-log reduction found a live
        violation for, so a repo whose violations have all cleared — the
        precise state in which its void residue *should* retire — was walked
        by nobody, left no `.ok` marker, and was read as ungathered for ever.
        So the walk additionally covers any repo carrying unretired void
        residue of this shape, bounded the same way requirement 34n's own
        `failed-run` fetch is (usually no repos at all) and free where it
        applies: with no violations handed to it,
        `scripts/gather-human-visibility-hygiene.sh` re-verifies nothing,
        makes no `gh` call, and prints the `[]` that is the definite answer
        the rule was missing. Its marker condition is that printed array
        itself — every failure path in that script leaves stdout empty or
        unparseable — and an unreadable reduction walks no repo at all, since
        `[]` handed to the gatherer on evidence we never read would be the
        one way a marker could assert an emptiness nothing established.
        `failed-run-<…>` is the one shape not read straight off a tee file:
        `scripts/gather-source-state.sh`'s own `workflows` digest names each
        still-failing workflow by id, not by the basename the item id is
        minted from (requirement 19), so `scripts/gather-workflow-basenames.sh`
        maps id to basename, called once per repo that still carries
        unretired `failed-run-` void residue (usually none) — bounded the
        same way the register-status read is;
      - a *merged* pull request, for a project-review ref
        (`review-<date>-R-NN`), or a checked task-list box, for an
        implementation-plan task id — the same on-demand readers requirement
        34i already calls for the blocked set
        (`scripts/gather-review-status.sh`, `scripts/gather-plan-status.sh`),
        called here for the void residue of those two shapes instead, since
        neither is pre-fetched as structured data at all;
      - a project-review ref whose review folder is no longer the
        repository's current one (`by: "review-superseded"`,
        TD-PPagop-26082309) — the residue `review-merged` can never reach,
        because a `review-<date>-R-NN` ref is voided precisely when the work
        was found already done and so no Implementer ran, which means no
        merged pull request ever named it: the signal above is defined for
        exactly the population that never gets voided. A recommendation
        lives in a point-in-time review document, and
        `scripts/gather-project-review.sh` (and the Co-Ordinator's own live
        read) only ever reads the *latest* review folder under the
        repository's own resolved `report_directory` (requirement 3k), so a
        ref minted by a
        superseded folder is never offered again by anything and retiring
        its void costs nothing — the same reasoning `void_config_actioned`'s
        `source-dropped` rule already rests on. `scripts/gather-project-
        review.sh --current-date` reads only that directory's own listing
        (never the recommendation/prompt files) and reports the current folder's own
        date, one call per repo already walked for review-shaped void
        residue: `{"ok": true, "date": "2026-08-10"}` when a folder resolves,
        `{"ok": true, "date": ""}` when the listing succeeds and offers none
        at all (including a clean 404 on that directory's own static prefix —
        a definite
        fact), or `{"ok": false}` for any other failure, which decides
        nothing, the same "unknown is not gone" rule every liveness shape
        above observes. A ref's own embedded date (the `YYYY-MM-DD` between
        `review-` and `-R-`) that disagrees with the repo's current folder's
        date is actioned; one that agrees is not, and a repo the
        `--current-date` read could not resolve actions no ref in it either;
        and
      - **the configuration itself**, for the residue none of the five above
        can reach (`void_config_actioned`, decided on PR #340's review,
        2026-08-13). Liveness decides nothing without the source's own
        successful gather, and a source is gathered only for a repo whose
        `sources` still list it — so a repo that drops `merge-conflicts` (or
        `security`) freezes every void of that shape
        it had already minted, and a repo dropped from `repos` altogether
        freezes every shape but the closed-object one. Before either test,
        the void's own `repo` is resolved through `config_repo_slug_aliases`'
        `{old_slug: current_slug}` map (built from every configured repo's
        own `previous_slugs`, agent-ops#2064), the same resolution
        requirement 34i's digest lookup above makes — without it, a void
        recorded under a slug its repository has since been renamed away
        from reads as `repo-dropped` forever, even though the repository is
        still configured, under its current slug (agent-ops#2455). An entry
        is actioned when the resolved repo is absent from the configured
        repo set (`by:
        "repo-dropped"`, any shape — nothing in a repo the config does not
        name can be offered by any source), or when its item is shaped like a
        source's own id and that source is absent from the resolved repo's
        `sources`
        (`by: "source-dropped"`); the emitted entry still names the void's
        own unresolved `repo`, since that is what identifies it among
        `VOID_JSON`'s own pairs downstream. The shape -> source map is the inverse of
        the repo walk's own gating, one entry per shape — the alert shape
        alone has two, `security` and `code-quality`, because
        `scripts/gather-findings.sh` serves both and either alone keeps its
        voids live. The `source-dropped` half is deliberately confined to the
        shapes whose id *form* names the source that mints them: a bare issue
        number or a `pr-<n>-…` shaped neither `-conflict-` nor `-superseded-`
        is offered by several sources
        (`issues:<band>`, `review-feedback`, `abandoned-drafts`), so no
        inverse exists and no verdict can be read
        off the id — those keep the closed-object signal they already had.
        `human-visibility` was listed among them until agent-ops#646 and is
        not one: it mints exactly one id shape, its own
        `human-visibility-<hash>` ref, so the inverse is as well defined for
        it as for the other mapped shapes and it carries a `source-dropped`
        verdict like them.

        This is **not** a weakening of requirement 34i's "unknown is not
        gone". That rule is about a *failed read*, which is indistinguishable
        from absence; a source missing from `sources` is a definite fact the
        cycle reads locally for free, and the two were conflated only because
        a missing `.ok` marker meant both "the gather failed" and "the gather
        never ran". What a void buys is suppression of a candidate the
        Co-Ordinator would otherwise be offered; an ungathered source offers
        nothing, so the void buys nothing. Nor does the rediscovery-churn
        objection that killed age-only retirement reach it: churn needs the
        item to be re-offered, which needs a human to re-add the source or
        the repo, at which point one rediscovery pass is the correct
        behaviour of a newly-enabled source and is bounded by what is still
        live at that moment. The array read is `all_repos_json`, the
        **unnarrowed** one straight off `cfg_json '.repos'`, and that is
        load-bearing twice over: `repos_json` carries `--repo`'s own filter,
        under which every other repo would read as dropped, and
        `ordered_repos_json`'s `sources` are rewritten by back-pressure
        (requirement 2.2a) down to the four finishing sources, which would
        mint a spurious `source-dropped` for `security`
        on every back-pressured cycle. A `repos` array
        that is empty or unreadable decides nothing rather than retiring the
        whole extract at once. The decision is config-derived and so is only
        as fleet-consistent as the config: a node running a stale image can
        retire on a repo a newer config still names, which costs the same
        bounded rediscovery a wrong retirement always costs, never a
        clearance;

      `lib/void-liveness.sh`'s `void_liveness_actioned` (the four
      structured-gather shapes), `void_review_plan_actioned` (the
      on-demand-reader shapes, plus the review-superseded signal alongside
      them) and `void_config_actioned` (the config residue) are the three
      pure functions this cycle folds into the actioned set alongside
      `void_object_closed_items` and the register-status read, all five
      concatenated before `retire_void_items` ever sees them. A void naming
      no repo (the hand-appended form requirement 34c allows) matches none of
      the seven signals — the config rule skips an empty repo explicitly, and
      `void_review_plan_actioned`'s fourth input skips a repo absent from
      its own map — so it is left, as it always was, for a human to
      retract. Both sides of the `{repo, item}` match resolve through
      `config_repo_slug_aliases`' `{old_slug: current_slug}` map first
      (`retire_void_items`'s own `aliases_json`, the same way requirement
      34's own set/clear match already does, agent-ops#2359, extended here
      by agent-ops#2393), since every actioned pair the seven signals above
      build is drawn from a live read or register row and so always names a
      repo's current slug: without it, a void entry logged under a slug the
      repository had before a rename could never match an actioned pair
      naming the renamed slug, and would carry in the extract forever; and
    - **old** — its `item-void` event's own `ts` is at least
      `void_retire_after_days` old (default 30; `0` disables retirement
      outright).

    A retirement, once decided, is **recorded**: a `void-retired` event per
    entry — `{repo, item, void_ts, by}`, `by` naming the actioned signal
    (`object-closed`, `register-resolved`, `liveness-<shape>`,
    `review-merged`, `review-superseded`, `plan-task-done`, `source-dropped`
    or `repo-dropped`) — a fact rather than a state,
    exactly as requirement 34k's `void-object-closed` is: nothing clears it.
    The next cycle reads the recorded set back (`void_retired_items`,
    `lib/cycle-state.sh`) and subtracts it from the extract
    (`subtract_retired_voids`) the moment `void_items` has produced it —
    before the 34k sweep, the register-status read, and this requirement's own
    evidence-gathering. `subtract_retired_voids` resolves the same alias map
    on both sides of its own `{repo, item}` match (its own `aliases_json`,
    agent-ops#2393) for symmetry with `retire_void_items` above, though in
    practice it self-heals without one: a `void-retired` event always
    records the entry's own repo, set at the moment of retirement rather
    than read back from a possibly-renamed slug. Two bounds follow that
    re-deciding retirement from scratch each cycle would not give: the
    per-cycle GitHub cost is proportional to the *unretired residue*, never
    to every void ever filed — an id whose retirement is on the log is
    never asked about again — and the extract stays bounded even on a
    cycle whose register read fails, because the subtraction needs nothing
    but the log. The subtraction is ts-ordered
    like every clearing rule here: a `void-retired` event masks only an
    `item-void` older than itself, so an item voided afresh after its
    retirement re-enters the extract on the new verdict's own terms. On
    `--dry-run` nothing is recorded — the mark is durable state, like the
    34k sweep it mirrors — while the in-memory narrowing still applies, so a
    dry run sees the extract a real cycle would.

    `retire_void_items` (`lib/cycle-state.sh`) is the one implementation,
    called once, immediately after the register-status read
    and before anything downstream reads `void_json`: the Script reassigns
    `void_json` to its answer rather than introducing a second name, so the
    Refiner's candidate filter, the no-op fingerprint and the Co-Ordinator's
    own input all see the bounded set with nothing to remember. Every earlier
    reader this same cycle — the 34k sweep and the register-status read,
    both running against the extract with recorded retirements already
    subtracted, and `unvoid_clearances_json`, which reads `void_items`
    directly and so still reaches a retired-but-void item — needs nothing
    from the narrower set this call produces: 34k's own closed-object gate
    already skips a closed item on its own account, and the register-status
    read has nothing left to do once a row already reads `resolved`/`not-debt`, which
    is a precondition retirement itself requires. (Narrowing before the
    register-status read is
    also what stops a repo whose void register ids have all retired paying a
    register fetch every cycle forever.)

    **This changes what one cycle hands somebody, never what counts as
    void.** Requirement 34c is untouched, and so is every internal reader
    that recomputes void straight off the log instead of calling
    `void_items` — `open_blocked_items` (34h), `enabler_eligible_items`
    (35a), `refinements_map` (3h), and the monitoring dashboard's own void
    table — each its own copy of the shared `LATEST_UNRESOLVED_JQ` rule
    (requirement 34a), unbounded and unaffected. A retired item therefore
    never resurfaces as blocked (open_blocked_items still subtracts it from
    the raw, ever-growing void set) and the dashboard's void count is
    unchanged; only the payload this one cycle goes on to hand the
    Co-Ordinator, the Refiner and the no-op fingerprint shrinks. A retired
    entry's only remaining trace is the `item-void` event itself, still on
    the log forever, and the closed GitHub object or resolved register row
    the retirement rule required before it would act — which is also why a
    human reopening that object later behaves exactly as intended even
    without the `unvoid_label` route of requirement 34f: 34f's own rule binds
    a clearance to "void recorded *before* the label", and a retired void
    has nothing left in the extract for a label to clear — the reopened
    object simply becomes a fresh, ordinary candidate the next time a source
    gathers it, the same outcome a genuine `unvoided` would have produced.

    Fails safe in the direction requirement 34d already established for void
    itself: `void_retire_after_days` of `0`, or unset, disables retirement
    and every entry stays — and takes the register read with it, so an
    installation that has switched retirement off pays nothing for the
    evidence retirement would have needed; an `item-void` event with no
    parseable `ts`, or a malformed `void_json`/actioned set of any kind, is
    never retired. `0` also stops the recorded subtraction: the
    `void-retired` facts stay on the log but stop masking, so the extract
    returns to the full raw set while retirement is off — an operator's kill
    switch if retirement ever misbehaves — and resumes masking, with nothing
    re-queried, when it is switched back on. The
    failure mode this leaves is one more cycle carrying an entry that was
    ready to go — never a void quietly reopened.

    As defence in depth alongside requirement 4g's stdin delivery — which is
    what actually keeps this from reaching `MAX_ARG_STRLEN` again, since
    retirement only bounds the steady state and stdin removed the argv limit
    entirely — the Script logs a `warning` naming the byte size and entry
    count whenever `void_json` is still over 100,000 bytes after retirement:
    a live signal that retirement itself has fallen behind (a burst of new
    voids, `void_retire_after_days` set too high, or 34k failing to
    action items), well before any cap could bite.
34o. <a id="impl-34o"></a>**A refined specification is exactly what a `needs-refinement` block was
    waiting for, and clears it deterministically, whoever originally recorded
    it (agent-ops#2477).** The common way a refinement block ends is that
    somebody writes the missing specification — a human comment on the
    issue's thread, the Enabler's own `unblocked` verdict (requirement 36b),
    or, now that the item is a candidate again, a fresh Refiner pass. Until
    the Enabler next examines it (requirement 35a's threshold) or a human
    notices, the item is reported as blocked even though its specification
    already exists.

    The clearance cannot live in the Refiner's own `refined` verdict path,
    which is where the block's own answer is written and so the obvious place
    to look for it. `blocked_json` — this cycle's snapshot of the open blocks,
    taken before the Refiner runs — is also `refiner_candidate_items`' own
    exclusion set (requirement 39a), so every item that path processes is, by
    construction, *absent* from the one snapshot a check there could consult:
    the condition is unsatisfiable, and only a reader of the open blocked set
    itself can see the block the refinement has just answered.

    So, in the same pre-extract window as requirements 34f, 34g and 34i, and
    against the *open* `needs-refinement` blocks only (34h — a void item
    needs no unblocking, and a block of any other kind has no refinement to
    answer it), the Script compares each block's own `ts` against
    `refinements_map`'s entry for the same repo+item (requirement 3h,
    `lib/cycle-state.sh`) — the latest non-phantom `item-refined`, already
    resolved through `repo_slug_aliases_json` and already skipping a
    `comment_url` that names no real comment (TD-PPagop-26082819) — and logs
    `unblocked` with `by: "refined"` for every block whose refinement
    postdates it, releasing the block's `needs_refinement_label`/`blocked`/
    `blocked:needs-refinement` labels (requirement 38b) through
    `release_refinement_label`, the same call the Co-Ordinator's own
    `unblocked` (requirement 18) and the Enabler's clearances (requirement
    36b) make. A block
    whose refinement predates it (a genuine re-block after the specification
    was found wanting) is left alone, as is a block with no refinement at
    all — the same "unknown is not gone" discipline requirement 34i's own
    clearances observe, applied here to "unrefined is not cleared."

    This is not a second pass at the same disagreement, so
    `refinement_second_pass_refused`'s thrash guard (requirement 36b) never
    sees it: that guard governs a fresh `unblocked` *verdict* asked of the
    Enabler, never this deterministic sweep, which reads a fact already on
    the log rather than asking anyone to re-decide anything.

34p. <a id="impl-34p"></a>**A void `void_guard_reason` refuses twice in a row, with nothing clearing
    it in between, is escalated once and then left alone (issue #2789).**
    A refused void is recorded `blocked` (requirement 32a) so it gets the
    ordinary re-check every other block does — on the theory that the
    refusal was itself mistaken, or that corroborating evidence will
    eventually appear. Neither is true of an item whose underlying work
    landed by a route that can never again produce a checkable citation — a
    direct commit predating a required-PR policy, work folded into an
    unrelated pull request, a GitHub settings act — so the re-check reaches
    the identical "already done" verdict forever, and `void_guard_reason`
    refuses it for the identical reason forever: the "Done-ness inferred
    from one channel" gotcha (`docs/spec/implementation/gotchas.md`), live
    because nothing ever proves the refusal wrong. `Poetic-Poems/poetic#297`
    paid for this three times before anything noticed the shape rather than
    the individual attempt.

    This is a circuit breaker on top of `void_guard_reason`'s own
    corroboration bar, never a change to it — loosening what counts as
    corroboration is a trust-boundary decision for a human, not something a
    tech-debt item settles on its own authority.

    **Detection.** `void_refusal_streaks` (`lib/cycle-state.sh`) walks the
    log for the most recent run of consecutive `attempt-failed` events
    whose `detail` carries the literal `void refused (` prefix every refusal
    site writes (`lib/coordinator-phase.sh`'s Implementer-sourced refusal,
    `lib/candidate-select.sh`'s Co-Ordinator-sourced one, `lib/enabler.sh`'s
    Enabler-sourced one), for one repo+item, with no `unblocked` or
    `item-void` event breaking the run — the identical set/clear discipline
    requirement 34a's `_latest_unresolved` already applies to
    `blocked`/`void`, extended here to count a run's length rather than only
    its latest member. An ordinary block (a red check, an unmerged
    dependency) never joins a run: only a `detail` carrying that literal
    prefix does, so every other block keeps its ordinary re-check untouched.
    A clearing event that names no repo breaks the run in *every* repo —
    requirement 34a's own over-clearing rule, applied here for the reason it
    exists there: the Co-Ordinator's own `unblocked` report carries a bare
    item id and no repo (requirement 18), and so does a human's hand-appended
    `unblocked`/`item-void` (requirements 34, 34c), so matching a clear
    against a run's repo alone would leave this requirement's own escape
    hatch (below) unreachable. `void_refusal_escalation_candidates THRESHOLD`
    narrows that to the runs whose own count has reached THRESHOLD — fixed at
    2, "before paying for a 3rd wasted engagement": a run of one is still the
    ordinary case.

    **Exclusion.** An item whose run has reached the threshold is dropped
    from both actors' eligible sets — never returned by a later re-check,
    including requirement 18a's own mandatory live re-read for a GitHub
    issue, since this item's own repeated history is exactly what proves a
    fresh thread will never settle it — but only when `enabler_assignee` is
    configured (issue #2806). The exclusion and the escalation below share
    the one gate the escalation filer already needed
    (`[[ -n "$enabler_assignee" && -s "$union_log" ]]`), so an
    Enabler-less installation — one with nowhere to send the escalation this
    circuit breaker depends on to end the exclusion — never excludes an item
    with no human ever asked about it; such an item instead gets the
    ordinary re-check every other block gets, exactly as if this requirement
    did not exist. With `enabler_assignee` configured, the exclusion applies
    unconditionally, as below:

    - `exclude_blocked_or_void_items` and `exclude_blocked_or_void_issues`
      (`lib/candidate-select.sh`) each take a fifth, optional `escalated`
      array (default `[]`, so every existing caller is unaffected) and drop
      a matching candidate the identical way they already drop a `void` one
      — unconditionally, before `exclude_blocked_or_void_issues`'s own
      block-is-stale/block-is-fresh test ever runs. `coordinator_eligible_
      items` takes the same array as a third argument and excludes it from
      the `issues` band's own eligible count the identical way it already
      excludes `blocked`, so a verdict is never asked to account for an item
      neither function ever offered.
    - `compute_enabler_eligible_set` (`lib/eligibility.sh`) drops the
      identical set from `enabler_eligible_json` after its existing
      stale-ref and open-`Blocked-by:` passes, logging
      `enabler-void-refusal-escalated-skipped` — without this, an item every
      Co-Ordinator band already excludes would still reach the Enabler on
      requirement 35a's own schedule, and a fresh Enabler engagement
      re-deriving "already done" and being refused by the identical
      corroboration bar is the same wasted engagement this requirement
      exists to stop paying for, just paid by the more expensive stage
      instead of the cheaper one.

    Both the Co-Ordinator's and the Enabler's exclusion read the identical
    `void_refusal_escalation_candidates 2` computation
    (`lib/eligibility.sh`'s `compute_band_eligibility`, and independently
    `agent-cycle.sh`'s own pre-gather-phase block below, over the same
    `$union_log` snapshot) — a deterministic function of the log, so
    computing it twice in one cycle never disagrees with itself.

    **Escalation.** `agent-cycle.sh` runs this detection early in the cycle
    — before `run_gather_phase`, the same reason the requirement 2.7 crash-
    loop block above it does: a cycle that stands down or no-ops inside the
    gather phase must not skip the one escalation that would have stopped
    it no-opping on a stale verdict forever. For every candidate the filing
    gate below still accepts, `void_refusal_escalate` (`lib/enabler.sh`)
    files one escalation issue in the item's own repository — never a
    fleet-wide "home" repository, since this is a fact about one item, not
    about the fleet's health — through `create_escalation_issue`, the same
    dedup-guarded filer every other escalation route in this codebase uses,
    never a second, independent `gh issue create` call. The body quotes the
    most recent refusal's own words and names the "Done-ness inferred from
    one channel" gotcha; what it asks the human to do depends on the item's
    own shape (see the filing gate below). Filing is idempotent two ways:
    `void_refusal_escalated_since` (`lib/cycle-state.sh`) checks this
    cycle's own `$union_log` for a `void-refusal-escalated` event keyed on
    the run's own `first_ts`, so an already-escalated run costs no `gh` call
    at all; `create_escalation_issue`'s own open-issue dedup is the second,
    live layer for the gap between a peer's filing and its own event
    reaching this node's log. A run that recurs long after its escalation
    issue closed gets a fresh `first_ts` and so escalates afresh, rather
    than reading as already handled forever.

    **Filing gate.** The exclusion above stays exactly as wide as the raw
    candidate set — `lib/eligibility.sh`'s own exclusion still covers every
    candidate `void_refusal_escalation_candidates` names — but not every one
    of those candidates is worth costing a human a read, which is what
    `void_refusal_escalation_fileable` (`lib/enabler.sh`) narrows a *copy*
    of that set to, right before the filing loop above runs (issue #2938).
    It drops two shapes, neither of which anything is still waiting on:

    - a candidate `void_items` (`lib/cycle-state.sh`) already carries as an
      accepted, unresolved void — including one requirement 34n has since
      retired from the GitHub-closing sweep's own extract, since retirement
      only stops that sweep re-asking about an id, it never clears the
      underlying `item-void`/`unvoided` pair. Without this, a *fresh* run of
      void-refused failures starting only after the item was already
      accepted void reads identically to a genuine repeat to the streak
      detector alone (issue #2937's own symptom), and escalates a second
      time for a question already settled.
    - a project-review ref (`review-<date>-R-NN`) whose own embedded date no
      longer matches its repo's current review folder, resolved live by
      `void_refusal_review_current_map` (`lib/enabler.sh`, calling
      `scripts/gather-project-review.sh --current-date` through the same
      `gather_review_current` wrapper `lib/candidate-select.sh` uses
      elsewhere) and compared through `void_review_plan_actioned`'s own
      "review-superseded" rule (`lib/void-liveness.sh`) — never a second
      copy of that date-embedding/comparison logic. Nothing will ever offer
      a superseded ref again (`scripts/gather-project-review.sh` always
      reads only the newest folder), so there is nothing left at stake.

    A candidate the gate still files for gets a body worded for its own
    shape: an ordinary GitHub-object item (a bare issue number, a `pr-<n>-…`
    finishing-source ref) is asked to close the item directly if the
    repeated "already done" reading is right, or say why it is not, exactly
    as before. A project-review ref is asked instead to append an
    `item-void` event to the fleet log by hand (requirement 34c) if the
    reading is right, or say why it is not — a review ref is never a GitHub
    object, so there is nothing for a close keyword to resolve. Either
    answer retires the escalation the identical way.

    **What ends the exclusion.** Nothing automatic — by design, the same
    "only a human clears a void" asymmetry requirement 34c already states
    for the state this circuit breaker sits on top of. A human closing the
    item directly resolves it outright (the item, and so the escalation's
    own premise, is gone). A human who instead appends `unblocked` or
    `item-void` by hand — the same hand-appended convention every other
    clearing event in this file already allows — breaks the run exactly as
    an automatic one would, and the item is eligible again from the next
    cycle on; nothing about this requirement makes that path harder to use
    than it already was for an ordinary block.
34q. <a id="impl-34q"></a>**A usage-limit refusal's own block expires on a clock, not on anyone
    noticing (agent-ops#2993).** `handle_stage_failure` (requirement 4i)
    writes one `attempt-failed` shape — `kind: "usage-limit-expiring"` and a
    `resume_at` field — for a refusal the stage never reached a head on
    (`stage_reached_a_head == 0`: the API declined the request outright,
    before any work ran) that is specifically a usage/quota limit, not any
    other `refused` reason (`prompt_too_long`, `credit_exhausted`,
    `authentication_failed`, …): `detect_and_log_limit_hit`
    (`lib/candidate-select.sh`) already runs on every such refusal to raise
    the fleet-wide stand-down (requirement 2.1), and a call that actually
    matched and logged one — as opposed to finding nothing to classify as a
    limit — also sets `limit_hit_resume_at` to the time it parsed or
    estimated, for `handle_stage_failure` to read back immediately and carry
    onto its own event. `resume_at` travels as its own field rather than
    folded into `detail`, because `detail` is what requirement 2.7's
    crash-loop ladder groups consecutive failures on, and a stated reset
    time is exactly the kind of moving part that would turn one recurring
    condition into a new "distinct" failure every time it recurred. A
    mid-run refusal (`stage_reached_a_head != 0` — a wall-clock timeout, an
    inactivity or rate-limit kill) is untouched: that shape is requirement
    4i's own, unchanged by this one.

    This condition needs no judgement, from a Co-Ordinator re-check or an
    Enabler engagement alike: the account that refused the stage answers
    again on its own, at a time the refusal already named or estimated. So
    the block must not outlive that time waiting for something to notice,
    and must not reach the Enabler at all in the meantime:

    - **Requirement 34's blocked set expires it, with no `unblocked` event
      ever written.** `blocked_items`/`BLOCKED_ITEMS_JQ`
      (`lib/cycle-state.sh`) drop an entry carrying this `kind` outright the
      moment its own `resume_at` is at or before the current time — read at
      evaluation time, against jq's own wall clock, the same gate
      `limit_sanitize_resume_at`'s `resume_at > now` already applies to this
      value elsewhere. The item simply stops being reported as blocked,
      exactly as if a human or the Co-Ordinator had appended `unblocked` —
      except nothing did, because nothing needed to confirm what the clock
      alone already answers. Reading that time is the one place in this
      repository that parses a `resume_at` with jq rather than `date -d`, and
      so the one place that must widen by hand what `date -d` widens for
      free: `limit_decide`'s own scan matches a stated reset with its seconds
      optional and `limit_sanitize_resume_at` passes that match through
      unchanged, so a minute-precision `resume_at` is normalised to whole
      seconds before parsing rather than read as malformed. A `resume_at` no
      such widening rescues is treated as still in the future — fails closed,
      keeping the block — rather than dropped: the one case a malformed
      record must not read as license to release a block that may still be
      live.
    - **Requirement 35a's eligibility never offers one of these blocks to
      the Enabler, independent of the clock above.** Any such entry
      `enabler_eligible_items` sees at all has — by the previous bullet — not
      yet passed its own `resume_at`, so it is excluded regardless of how
      many coordinator cycles have elapsed since it was recorded. Relying on
      the first bullet alone would still let the ordinary `threshold` reason
      fire while the window is still open (a usage limit can run for hours,
      long enough for several coordinator cycles to pass), spending the
      Enabler on precisely the condition this requirement exists to stop
      spending it on.

      That exclusion is gated on the same `resume_at` reading as a time,
      because that premise is what the whole bullet rests on. A block whose
      `resume_at` no widening rescues is one the first bullet can never
      expire either, so excluding it here as well would leave nothing
      automatic able to clear it at all — permanently blocked, in silence,
      where an ordinary block of the same age would at least have reached the
      Enabler on the `threshold` reason. Failing closed on the clock must not
      also mean failing closed on the escalation path, so such a block falls
      through to the ordinary eligibility rules instead.

    The PR comment `handle_stage_failure` posts for this shape (when a pull
    request already exists to comment on) says so plainly — naming the
    reset time and that no Enabler engagement is needed — rather than the
    ordinary "the pipeline's Enabler will re-examine it" wording every other
    block gets, since that wording would otherwise read as a promise this
    shape never keeps.
34r. <a id="impl-34r"></a>**A blocked SHA-scoped merge-conflict/superseded/dequeued/red-head/
    abandoned-draft ref absent from this cycle's own gather is unblocked
    outright, not merely excluded from this cycle's Enabler eligibility
    (issue #2853).** Requirement 35e's own filter only narrows
    `enabler_eligible_items`'s output for the cycle it runs in, and only once
    an entry is old enough to have reached eligibility at all — the
    underlying `attempt-failed` block itself is never cleared, so a ref this
    shape names that is superseded (a fresh push, a requeue, outright
    resolution) before it ever reaches eligibility sits in `open_blocked_items`
    — the Co-Ordinator's own skip list, and the dashboard's Blocked table —
    until some later cycle's recheck happens to catch up with it, which for a
    PR kept being rebased or re-pushed may never come: a single pull request
    (#2437) accumulated seven such refs this way, each counted separately
    toward the fit ladder's own narrowing (requirement 3b's sibling pressure,
    tracked at issue #2577) on every cycle, with no path back out of the
    blocked set.

    `compute_enabler_eligible_set` (`lib/eligibility.sh`) tests this
    durably against `live_pr_refs_raw_json`, a snapshot built from each
    gather's own raw, pre-claim-exclusion output file
    (`<cycle-dir>/<source>-<safe>.json`, the same file each gather's own
    `.ok` marker sits beside) — deliberately *not* the
    `live_pr_refs_json` snapshot requirement 35e's own filter reads, which is
    read off `ordered_repos_json`'s bands after `exclude_claimed_prs`
    (`lib/candidate-gather.sh`) has already dropped any PR another node
    holds the PR-keyed claim on. Requirement 35e's filter can afford that:
    mistaking a claimed-but-live ref for a stale one only costs it one
    cycle of Enabler eligibility. This retirement cannot, because it writes
    a durable `unblocked` — reading the post-exclusion snapshot here would
    retire a block on a ref that is neither superseded nor stale, merely
    claimed elsewhere this cycle, every cycle a peer node holds that claim.
    Every entry of `blocked_json` — the raw, unthresholded open-blocked set
    requirement 34 defines, not `enabler_eligible_json` — whose `item`
    matches `pr-<n>-conflict-<sha>`, `pr-<n>-superseded-<sha>`, `pr-<n>-dequeued-<sha>`,
    `pr-<n>-redhead-<sha>` or `pr-<n>-abandoned-<sha>` and is absent from that
    snapshot is cleared with a genuine `unblocked` event, `by: "superseded"`,
    rather than merely dropped from one cycle's candidate list. Clearing the
    block outright, rather than only the Enabler's view of it, reaches every
    reader of `open_blocked_items` at once — the Co-Ordinator's skip list,
    the Blocked table, a later eligibility pass — instead of leaving each to
    independently rediscover the same staleness requirement 35e's test
    already decided.

    Gated, however, per repository **and per shape**, on that gather having
    actually succeeded this cycle. Absence from the snapshot is not by itself
    evidence of anything: a band is `[]` indistinguishably when nothing is in
    that state, when the `gh` read failed, when the source is not configured,
    and when the repository was narrowed out by `--repo` or by requirement
    48's own gather rotation. Requirement 35e's filter can afford not to tell
    those apart, because mistaking a live ref for a stale one costs it one
    cycle of Enabler eligibility and the next cycle re-decides from nothing;
    this retirement cannot, because a later gather re-mints the superseded
    *ref* into its band but never the *block*, so a wrong clearance is paid
    for with a whole rediscovery engagement on the very item the block
    existed to stop being selected, plus the loss of requirement 35a's clock
    and any `void_refusal_streaks` run that item had accumulated.

    So `pr_ref_gather_ok_json` (`lib/eligibility.sh`) reads each gather's own
    `<cycle-dir>/<source>-<safe>.ok` marker — written only where that gather
    produced a valid array *and* said nothing on stderr, which is what
    distinguishes "empty because there is nothing" from "empty because it
    could not look" — and a blocked ref is retired only where its own
    repository and shape is among them: `conflict` and `superseded` both from
    `merge-conflicts-<safe>.ok` (one marker licences the pair, since
    `scripts/gather-merge-conflicts.sh` mints both, exactly as
    `VOID_LIVENESS_MERGE_CONFLICT_RE` already pairs them), `dequeued` from
    `dequeued-<safe>.ok`, `redhead` from `red-heads-<safe>.ok`, `abandoned`
    from `abandoned-drafts-<safe>.ok`. **A repository and shape with no
    marker decides nothing** — the same `ok: true` gate
    `void_liveness_actioned` (`lib/void-liveness.sh`) applies to the void side
    of these same five shapes, and the same "unknown is not gone" rule
    requirement 34i's own clearances observe. A ref whose gather did not
    report in is left standing until a cycle whose gather does.

    `gather_abandoned_drafts` (`lib/candidate-select.sh`) mints
    `abandoned-drafts-<safe>.ok` on the same terms its merge-conflicts
    sibling does, which is what lets the `abandoned` shape be licensed at all
    — it is the one shape of the five whose gather wrote no marker, and
    #2853's own headline evidence is half `pr-<n>-abandoned-<sha>` refs.

    Skipped entirely under `--dry-run`, the same as every other durable event
    a dry run must not leave behind. The fail-open direction requirement 35e's
    own filter takes for an identical read failure — deciding nothing rather
    than wrongly retiring — does not yet hold here the same way: this
    retirement licenses a repo+shape off `pr_ref_gather_ok_json`'s marker
    alone, so a `.ok` minted without a readable sibling
    `<cycle-dir>/<source>-<safe>.json` would still license the shape while
    `live_pr_refs_raw_json` silently kept its prior value for it, rather than
    the retirement itself checking that the read succeeded. Not reachable
    today, because every writer of `.ok` validates that same array before
    minting the marker — tracked as a latent gap at issue #3322, not a live
    one.

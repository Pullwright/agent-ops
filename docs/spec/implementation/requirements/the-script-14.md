## Requirements

### The Script — requirements, continued (part 14 of 14; 3ab–3ab: Agent-PR supersession, the non-Dependabot half of the `superseded` shape…)

3ab. <a id="impl-3ab"></a>**Agent-PR supersession, the non-Dependabot half of the `superseded`
   shape (issue #2939).** Requirement 3g's `merge_conflicts` array carries
   `superseded_by` and `superseded_evidence` on every entry, not only
   Dependabot's own (requirement 3s): for a non-bot "ours" candidate whose
   head branch is shaped `agent/<n>` (the bare-issue-number claim shape an
   `issues` or `tech-debt` work order's branch always is), `gather-merge-
   conflicts.sh` checks, live, whether issue `<n>` is `closed`, whether a
   *different*, already-merged pull request closed it
   (`agent_pr_closing_merged_pr`, GitHub's own `closedByPullRequestsReferences`,
   `lib/agent-supersession.sh`), whether nobody has reviewed or commented on
   this candidate as a human (`agent_pr_has_human_activity` — a check
   excluding this pipeline's own writes, which land under the same account a
   human also comments under, by `lib/pipeline-marker.sh`'s invisible
   marker), and whether every file this candidate's own diff still touches is
   also touched by that closing pull request's own diff
   (`agent_pr_files_subset`) — the mechanical reading of "already addresses
   the remaining diff". When all hold, `superseded_by` carries the closing
   pull request's own number and `superseded_evidence` is pre-formatted
   exactly as the Dependabot half's own text is: it names this candidate's
   own number as "PR #N" and the pull request that superseded it only by its
   branch — never as "PR #M" or by its URL, both of which
   `lib/void-guard.sh`'s corroboration would fetch live and refuse, since a
   different pull request never carries this item's id. The minted `ref`
   becomes `pr-<n>-superseded-<head-sha>` instead of `pr-<n>-conflict-
   <head-sha>` on the identical terms requirement 3s's own Dependabot
   detection already gives that shape. Absent any one of them — the branch is
   not shaped `agent/<n>`, the issue is open, no different
   merged pull request closed it, a human has reviewed or commented, or the
   candidate's own diff still changes a file the closing pull request does
   not — the candidate keeps the ordinary `-conflict-` shape, exactly as a
   non-bot candidate always has. `lib/void-guard.sh`'s `void_finishing_pr_
   reason` re-derives every one of them live, at void time, never trusting
   this cycle's own read (requirement 34d) — see that requirement's own
   `pr-<n>-superseded-…` bullet. The Co-Ordinator's own treatment of a
   superseded entry of ours is the Dependabot half's unchanged — void it,
   never select it (`prompts/coordinator.md`, "Merge conflicts").

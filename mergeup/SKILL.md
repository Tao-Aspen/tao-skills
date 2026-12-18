---
name: mergeup
description: "Merge the latest main through the whole stacked-PR dependency chain up to the current branch. Walks GitHub PR bases with the gh CLI (current branch -> PR base -> ... -> main), resolving CI-managed reliant/<source>/__seq__/<n> snapshot branches back to their source branches so full reliant sequences are recovered, then merges each parent into its child from the bottom up, delegating EF migration collisions to the reconcile skill's remove-merge-readd flow. Use whenever the user says: mergeup, merge up, update my stack, update stacked PRs, merge main through the chain, bring my PR chain up to date with main, propagate main through my branches, update this branch and its base branches with main, or update a reliant branch chain."
---

# Merge Up the Stacked-PR Chain

## What it does

Given the current branch, the script asks GitHub (via `gh`) for the branch's
open PR and its base, then that base branch's PR and its base, and so on until
it reaches a landing branch (`main` or `release/*`). If PR A targets branch B
and B's PR targets main, the chain is `main -> B -> A`. It then merges from the
bottom up: latest `origin/main` into B, then B into A, so the current branch
ends up containing the latest main with every intermediate PR updated along the
way.

## Reliant branches

Stacked PRs in this repo do not target their parent work branch directly. The
`sync-reliant-branches` workflow publishes a synthetic, CI-managed snapshot of
the parent's tip at `reliant/<parent>/__seq__/<n>` and retargets the child PR
onto that snapshot (see `scripts/dependent-prs/shared/branchHelpers.js`). A
five-deep stack therefore looks like this on GitHub:

```
PR #1552  tao/pro-5893  ->  main
PR #1593  tao/pro-5911  ->  reliant/tao/pro-5893/__seq__/10
PR #1608  tao/pro-5920  ->  reliant/tao/pro-5911/__seq__/3
PR #1622  tao/pro-5912  ->  reliant/tao/pro-5920/__seq__/1
PR #1632  tao/pro-5913  ->  reliant/tao/pro-5912/__seq__/1
```

Reliant branches never have a PR of their own, so a naive base walk stops dead
at the first one. Instead, whenever a base is a reliant branch the script
resolves it to its source branch - `reliant/<source>/__seq__/<n>` and the flat
`reliant/<source>` form both yield `<source>`, matching
`getDependencyBaseBranch` - and keeps walking that branch's PR. The chain above
resolves to:

```
main -> tao/pro-5893 -> tao/pro-5911 -> tao/pro-5920 -> tao/pro-5912 -> tao/pro-5913
```

Snapshots are never checked out, merged into, or pushed: they are force-updated
and garbage-collected by CI, so merging into one would be discarded and would
leave the real branches without main. Only real work branches are merged, and
`sync-reliant-branches` then republishes each snapshot and retargets the child
PRs on its own. Because merges run bottom-up, a parent is always pushed before
its child, so CI has the new snapshot ready by the time the child lands; until
that workflow finishes the PR diffs still compare against the old snapshots.

If the current branch is itself a reliant snapshot, the script warns and merges
up its source branch instead.

For each link it first checks whether BOTH sides added EF migrations since
their merge base. If so, a plain merge would break EF's snapshot ordering and
trip the EF-GUARD hooks, so the link is reconciled with
the bundled `merge-and-reapply-migration.sh` (the same flow as the
`ef-migration-merge` skill): remove the child's migration(s) with
`dotnet ef migrations remove`, merge the parent, then re-add a single
migration with `dotnet ef migrations add`. Otherwise it runs a plain
`git merge`.

Git hooks and EF guards are never bypassed: plain merges, merge-conflict
commits, and every `git push` run with hooks active. The only hook-disabled
commits are the internal intermediate commits inside the reconcile flow, which
is how the canonical `merge-and-reapply-migration.sh` works by design; the
final pushed state always passes the guards on its own.

## How to run

Requires: clean working tree, current branch checked out (the top of the
stack), `gh` authenticated, and `dotnet ef` available if migrations collide.

```bash
bash ${CLAUDE_SKILL_DIR}/mergeup.sh --dry-run

bash ${CLAUDE_SKILL_DIR}/mergeup.sh
```

Run it autonomously; it prompts for nothing. Options:

- `--no-push` - merge locally but do not push the updated branches to origin.
- `--dry-run` - print the discovered chain and the planned action per link.
- `--continue` - resume after conflicts were resolved (see below).

Env overrides (EF-GUARD defaults): `MIGRATIONS_DIR`,
`EF_MIGRATIONS_OUTPUT_DIR`, `EF_PROJECT`, `EF_STARTUP_PROJECT`, `EF_CONTEXT`.

## Conflict protocol (what Claude must do on exit code 2)

The script is autonomous except for merge conflicts. When it exits with code
2 it has saved its position in `.git/mergeup.state` and left the conflicted
merge in progress on the affected branch. Then:

1. Read the script output to see which branch and which files conflict
   (`git status`, `git diff`).
2. Resolve every conflict on its merits, then `git add` the resolved files
   and commit the merge with `git commit --no-edit`. Hooks stay ON for this
   commit. Exception: if the output says the link was being *reconciled* (the
   child's migration was already removed) and EF-GUARD blocks this
   intermediate merge commit, commit it with
   `git -c core.hooksPath=/dev/null commit --no-edit`, exactly as the
   canonical reconcile script does for its internal commits.
3. Run `bash ${CLAUDE_SKILL_DIR}/mergeup.sh --continue`. If the stop
   happened mid-reconciliation, the script re-adds the removed migration via
   `dotnet ef migrations add` automatically before moving on.
4. Repeat until the script exits 0.

Never resolve a conflict by discarding one side wholesale, never use
`git push --no-verify`, and never hand-edit migration `Designer.cs` files or
the `ApplicationDbContextModelSnapshot.cs`.

## Guarantees and safety

- Each branch is fast-forwarded to its origin counterpart before merging; if
  local and origin diverged the script stops instead of guessing.
- A link whose parent is already merged is skipped (safe to re-run anytime).
- Reconciled links get a `backup/migration-reapply-<sha>` tag from the
  underlying script and are auto-restored if reconciliation fails outright.
- Every push runs the pre-push EF guards; nothing is force-pushed.
- Reconciled migrations are regenerated from the entity-model diff only, so
  hand-written `migrationBuilder.Sql(...)` data SQL is not reproduced; the
  script warns when a regenerated body comes out empty. Restore such SQL by
  hand before pushing.

## Limitations

- Branches without an open PR are assumed to sit directly on main (with a
  warning), since there is no PR metadata to walk further.
- If a resolved base branch no longer exists on origin or locally (its PR was
  already merged, but the child has not been retargeted yet), it is dropped
  from the chain and the default branch becomes the root, with a warning.
- The chain is capped at 20 branches and cycles in PR bases abort the run.
- Leftover local `reliant/*` branches are harmless but stale; CI force-updates
  and deletes the remote snapshots, so delete local copies rather than working
  on them.

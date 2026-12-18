---
name: ef-migration-merge
description: "Merge a base/parent branch that added a new EF migration into the current child branch (which has its own migration) without breaking EF's snapshot history or tripping the EF-GUARD hooks. Use whenever merging one AspenAI branch into another fails the migration guard, or the user says: merge with migrations, reconcile migrations, EF migration conflict on merge, update branch with a migration, merge base into child branch that both have migrations, migration ordering/snapshot conflict, 'remove and re-add my migration on top'. Performs the EF-recommended remove-merge-readd dance automatically using only the built-in dotnet ef tooling."
---

# EF Migration Merge Reconciler

## Problem this solves

EF Core requires migrations to be **created in chronological order**. Every
migration ships a `Designer.cs` snapshot of the model *at that point*, and the
single `ApplicationDbContextModelSnapshot.cs` reflects the cumulative model in
creation order. When a **parent branch** adds migration `B` and a **child
branch** independently adds migration `C` (with an earlier-but-now-out-of-order
timestamp), a plain `git merge` interleaves them and the snapshot chain no
longer matches the on-disk order. The repo's `scripts/EF-GUARD` pre-commit and
pre-push hooks detect this ("both target and source changed EF migrations") and
**block the merge**.

The fix is the EF-recommended sequence: **remove** the child migration, **merge**
the parent branch with its migrations, then **re-add** the child migration on
top so it gets a fresh, correctly-ordered timestamp, Designer, and snapshot.

## Design constraints (what makes this implementation specific)

1. **Exactly one migration relative to the parent when done.** If the branch
   added several migrations, they are all removed and **collapsed into a single**
   re-added migration capturing their combined model delta.
2. **Only the built-in `dotnet ef` tooling adds/removes migrations.** The script
   never hand-edits migration files, never hand-writes SQL, and never edits the
   ModelSnapshot directly. Removal uses `dotnet ef migrations remove` (EF reverts
   the snapshot itself); re-add uses `dotnet ef migrations add` (EF regenerates
   the Designer + snapshot + body from the entity-model diff).

## When to use

- A `git merge <parent>` into the current branch is blocked by the EF guard
  because both branches added migrations.
- The user asks to merge a parent/base branch into a child branch and both have
  pending migrations.
- You see "Local merge blocked because both target and source changed EF
  migrations" or "Migration collision detected".

If only one side (or neither) added a migration the tool detects that and tells
you a plain `git merge` is safe.

## How to run

The current branch must be the **child** (the one keeping its migration on top),
the working tree must be clean, and `dotnet ef` must be installed. Fetch first so
the parent ref is current.

```bash
# Recommended: inspect the plan first
bash ${CLAUDE_SKILL_DIR}/reconcile-migration-merge.sh <parent-ref> --dry-run

# Then run it
bash ${CLAUDE_SKILL_DIR}/reconcile-migration-merge.sh <parent-ref>
```

`<parent-ref>` is the branch to merge in; it **defaults to `main`** and falls back
to `origin/<ref>` if the local name is missing. This wrapper forwards to the
canonical implementation bundled next to it, `merge-and-reapply-migration.sh`.

Options:
- `--name <Name>` — name for the re-added migration (default: the newest
  migration this branch added, without its timestamp).
- `--dry-run` — analyze and print the plan only; change nothing.
- `--no-commit` — do everything but leave the re-added migration **staged** for
  review instead of committing it.
- `--yes`/`-y` — skip the confirmation prompt (for non-interactive use).

## What it does (and guarantees)

1. **Undo** — removes every migration this branch added on top of the merge-base,
   one at a time, via `dotnet ef migrations remove`; EF reverts the ModelSnapshot.
   Verifies the remaining migration set equals the merge-base set, then commits
   the removal.
2. **Merge** — `git merge <parent-ref>`. Conflict-free on EF artifacts, because
   the child side no longer carries a competing migration or snapshot edit.
   Non-migration (real code) conflicts are handed back to you to resolve.
3. **Reapply** — re-adds a **single** migration via `dotnet ef migrations add`,
   which regenerates a correctly-ordered Designer + ModelSnapshot from the merged
   entity model, then commits it.
4. Verifies ordering (re-added migration sorts last), warns if the regenerated
   body is empty, and runs `dotnet ef migrations has-pending-model-changes` (the
   same probe EF-GUARD uses).

Because the child migration is removed in a commit **before** the merge commit,
the EF-GUARD collision checks see no net-new feature migration and **pass
naturally** — the branch can be pushed normally afterward. Internal commits/merge
run with hooks disabled; the final state passes the guards on its own.

Safety: it tags `backup/migration-reapply-<sha>` before touching anything and, on
any failure, aborts the merge and `git reset --hard`s back to that tag.

## Consequences of the "dotnet-tooling-only" constraint

- **`migrations remove` touches the local DB.** It tries a plain remove first
  (works if the migration isn't applied locally, or the DB is unreachable and EF
  proceeds with a warning). If EF refuses because the migration is applied to the
  local DB, it retries with `--force`, which runs the migration's `Down` against
  the local dev DB — harmless, since the app reseeds on every run.
- **Model-only regeneration.** The re-added migration is derived purely from the
  entity-model diff. Any hand-written data SQL in the original migration (a bare
  `migrationBuilder.Sql(...)` not backed by a model change) will **not** be
  reproduced, and the migration may even come out empty. The script warns loudly
  and flags an empty body rather than silently shipping it — restore such SQL by
  hand if needed before pushing.

## Limitations

- If the parent merge hits conflicts in **non-migration** code, the tool stops
  and hands those back to you — resolve them by hand (this is real code, not an
  EF artifact), then re-add the migration with the printed `dotnet ef migrations
  add` command.

## After it finishes

Push normally: `git push origin <current-branch>`. The reported backup tag can be
deleted once you're satisfied: `git tag -d backup/migration-reapply-<sha>`.

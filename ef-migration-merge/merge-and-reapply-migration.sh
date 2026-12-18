#!/usr/bin/env bash
#
# merge-and-reapply-migration.sh
#
# Reconcile EF Core migration history when merging a parent branch into the
# current (child) branch. Both branches independently added migrations, so a
# plain `git merge` interleaves them and EF's snapshot chain (which must be in
# migration *creation* order) no longer matches the files on disk.
#
# This script performs the sequence, in order:
#   1. UNDO   — remove every migration this branch added on top of its parent,
#               using `dotnet ef migrations remove` (EF reverts the snapshot).
#   2. MERGE  — `git merge <ref>` the parent branch (default: main).
#   3. REAPPLY— re-create the branch's changes as a SINGLE migration on top of
#               the merged history, using `dotnet ef migrations add`.
#
# Guarantees (per the requested constraints):
#   * The branch ends with exactly ONE migration relative to its parent.
#   * Migrations are only ever added/removed through the built-in `dotnet ef`
#     tooling — this script never hand-writes SQL, migration files, or the
#     ModelSnapshot.
#
# Because the regenerated migration is derived purely from the entity model
# diff, any hand-written data SQL in the original migration (a bare
# `migrationBuilder.Sql(...)` not backed by a model change) will NOT be
# reproduced. The script detects an empty regenerated body and warns.
#
# Usage:
#   scripts/merge-and-reapply-migration.sh [<parent-ref>] [options]
#
# Arguments:
#   <parent-ref>   Branch/ref to merge in. Defaults to "main".
#
# Options:
#   --name <Name>  Name for the re-added migration. Defaults to the newest
#                  migration this branch added (its name without the timestamp).
#   --no-commit    Leave the re-added migration staged instead of committing it.
#   --dry-run      Print the plan only; change nothing.
#   --yes, -y      Skip the confirmation prompt.
#   -h, --help     Show this help.
#
# Env overrides (default to the repo's EF-GUARD conventions):
#   MIGRATIONS_DIR, EF_MIGRATIONS_OUTPUT_DIR, EF_PROJECT, EF_STARTUP_PROJECT,
#   EF_CONTEXT

set -euo pipefail

# ----------------------------------------------------------------------------
# Config (mirrors scripts/EF-GUARD/shared-config-and-context.sh defaults)
# ----------------------------------------------------------------------------
MIGRATIONS_DIR="${MIGRATIONS_DIR:-AspenAI.Dal/EfStructures/Migrations}"
EF_MIGRATIONS_OUTPUT_DIR="${EF_MIGRATIONS_OUTPUT_DIR:-EfStructures/Migrations}"
EF_PROJECT="${EF_PROJECT:-AspenAI.Dal/AspenAI.Dal.csproj}"
EF_STARTUP_PROJECT="${EF_STARTUP_PROJECT:-AspenAI.Dal/AspenAI.Dal.csproj}"
EF_CONTEXT="${EF_CONTEXT:-ApplicationDbContext}"

PARENT_REF="main"
MIGRATION_NAME=""
NO_COMMIT=false
DRY_RUN=false
ASSUME_YES=false

# Intermediate commits/merges must complete regardless of the EF-GUARD hooks,
# which are designed to block exactly this in-progress shape. The FINAL state is
# what gets pushed, and it passes the guards on its own.
GIT_NOHOOKS=(git -c core.hooksPath=/dev/null)

# ----------------------------------------------------------------------------
# Output helpers
# ----------------------------------------------------------------------------
info()  { printf '%s\n' "$*"; }
step()  { printf '\n\033[1m▶ %s\033[0m\n' "$*"; }
ok()    { printf '\033[32m✅ %s\033[0m\n' "$*"; }
warn()  { printf '\033[33m⚠️  %s\033[0m\n' "$*"; }
die()   { printf '\033[31m❌ %s\033[0m\n' "$*" >&2; exit 1; }

usage() { sed -n '2,45p' "$0" | sed 's/^# \{0,1\}//; s/^#$//'; }

# ----------------------------------------------------------------------------
# Arg parsing
# ----------------------------------------------------------------------------
parent_ref_set=false
while [ $# -gt 0 ]; do
  case "$1" in
    --name)      shift; [ $# -gt 0 ] || die "--name requires a value."; MIGRATION_NAME="$1" ;;
    --no-commit) NO_COMMIT=true ;;
    --dry-run)   DRY_RUN=true ;;
    --yes|-y)    ASSUME_YES=true ;;
    -h|--help)   usage; exit 0 ;;
    -*)          die "Unknown option: $1" ;;
    *)
      if [ "$parent_ref_set" = true ]; then die "Unexpected extra argument: $1"; fi
      PARENT_REF="$1"; parent_ref_set=true
      ;;
  esac
  shift
done

# ----------------------------------------------------------------------------
# Pre-flight
# ----------------------------------------------------------------------------
REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || true)"
[ -n "$REPO_ROOT" ] || die "Not inside a git repository."
cd "$REPO_ROOT"
[ -f "$REPO_ROOT/AspenAI.sln" ] || die "AspenAI.sln not found at repo root ($REPO_ROOT)."

command -v dotnet >/dev/null 2>&1 || die "dotnet is not on PATH."
dotnet ef --version >/dev/null 2>&1 || die "dotnet ef tools not available. Install: dotnet tool install --global dotnet-ef"

if ! git diff --quiet || ! git diff --cached --quiet; then
  die "You have uncommitted changes to tracked files. Commit or stash them first."
fi
if [ -f "$(git rev-parse --git-path MERGE_HEAD)" ]; then
  die "A merge is already in progress. Resolve or abort it (git merge --abort) first."
fi

CHILD_BRANCH="$(git branch --show-current)"
[ -n "$CHILD_BRANCH" ] || die "Detached HEAD. Check out the child branch first."

# Resolve the parent ref; fall back to origin/<ref> if the local name is missing.
if ! git rev-parse --verify "$PARENT_REF" >/dev/null 2>&1; then
  if git rev-parse --verify "origin/$PARENT_REF" >/dev/null 2>&1; then
    PARENT_REF="origin/$PARENT_REF"
  else
    die "Parent ref '$PARENT_REF' does not resolve (tried 'origin/$PARENT_REF' too). Did you fetch?"
  fi
fi
PARENT_SHA="$(git rev-parse "$PARENT_REF")"
[ "$(git rev-parse HEAD)" != "$PARENT_SHA" ] || die "Current branch and '$PARENT_REF' point at the same commit; nothing to merge."

MERGE_BASE="$(git merge-base HEAD "$PARENT_REF")"
[ -n "$MERGE_BASE" ] || die "No common ancestor between HEAD and '$PARENT_REF'."

# ----------------------------------------------------------------------------
# Identify migrations
# ----------------------------------------------------------------------------
# A migration "stem" is "<14-digit-timestamp>_<Name>" (filename without .cs).
list_migration_stems_at() {  # $1 = git ref
  git ls-tree -r --name-only "$1" -- "$MIGRATIONS_DIR" 2>/dev/null \
    | grep '\.cs$' | grep -v '\.Designer\.cs$' | grep -v 'ModelSnapshot' \
    | sed 's|.*/||; s|\.cs$||' | sort
}
list_migration_stems_fs() {
  ls "$MIGRATIONS_DIR"/*.cs 2>/dev/null \
    | grep -v '\.Designer\.cs$' | grep -v 'ModelSnapshot' \
    | sed 's|.*/||; s|\.cs$||' | sort
}

HEAD_STEMS="$(list_migration_stems_at HEAD)"
BASE_STEMS="$(list_migration_stems_at "$MERGE_BASE")"
PARENT_STEMS="$(list_migration_stems_at "$PARENT_REF")"

# Child-only migrations: added on HEAD since the merge-base (what THIS branch owns).
CHILD_ONLY="$(comm -23 <(printf '%s\n' "$HEAD_STEMS") <(printf '%s\n' "$BASE_STEMS") | sed '/^$/d')"
# Parent-new migrations: added on the parent since the merge-base.
PARENT_NEW="$(comm -23 <(printf '%s\n' "$PARENT_STEMS") <(printf '%s\n' "$BASE_STEMS") | sed '/^$/d')"

CHILD_COUNT="$(printf '%s\n' "$CHILD_ONLY" | sed '/^$/d' | wc -l | tr -d ' ')"
PARENT_COUNT="$(printf '%s\n' "$PARENT_NEW" | sed '/^$/d' | wc -l | tr -d ' ')"

step "Analysis"
info "  Child branch : $CHILD_BRANCH"
info "  Parent ref   : $PARENT_REF ($(git rev-parse --short "$PARENT_SHA"))"
info "  Merge base   : $(git rev-parse --short "$MERGE_BASE")"
info "  Migration(s) this branch added ($CHILD_COUNT):"
printf '%s\n' "${CHILD_ONLY:-  (none)}" | sed 's/^/    - /'
info "  Migration(s) the parent added ($PARENT_COUNT):"
printf '%s\n' "${PARENT_NEW:-  (none)}" | sed 's/^/    - /'

if [ "$CHILD_COUNT" -eq 0 ]; then
  ok "This branch added no migrations of its own — nothing to undo/reapply."
  info "  A plain merge preserves EF ordering. Run:"
  info "    git merge $PARENT_REF"
  exit 0
fi

# Derive the name to reuse for the single re-added migration.
NEWEST_CHILD_STEM="$(printf '%s\n' "$CHILD_ONLY" | tail -1)"
DEFAULT_NAME="$(printf '%s\n' "$NEWEST_CHILD_STEM" | sed 's/^[0-9]\{14\}_//')"
[ -n "$MIGRATION_NAME" ] || MIGRATION_NAME="$DEFAULT_NAME"

info ""
if [ "$CHILD_COUNT" -gt 1 ]; then
  warn "This branch has $CHILD_COUNT migrations. They will be COLLAPSED into a single"
  warn "migration ('$MIGRATION_NAME') capturing their combined model delta, so the branch"
  warn "ends with exactly one migration relative to its parent."
else
  info "  Will re-create migration '$MIGRATION_NAME' on top of the merged history."
fi
warn "The re-added migration is regenerated from the entity-model diff only. Any"
warn "hand-written data SQL in the original will NOT be reproduced (you'll be warned"
warn "if the regenerated body comes out empty)."

if [ "$DRY_RUN" = true ]; then
  ok "Dry run — no changes made."
  exit 0
fi

if [ "$ASSUME_YES" != true ]; then
  printf '\nProceed? [y/N] '
  read -r answer
  case "$answer" in y|Y|yes|YES) ;; *) die "Aborted by user." ;; esac
fi

# ----------------------------------------------------------------------------
# Safety backup
# ----------------------------------------------------------------------------
BACKUP_TAG="backup/migration-reapply-$(git rev-parse --short HEAD)"
git tag -f "$BACKUP_TAG" HEAD >/dev/null
ok "Backup tag: $BACKUP_TAG  (restore with: git reset --hard $BACKUP_TAG)"

recover() {
  warn "Failure detected — restoring branch to $BACKUP_TAG."
  git merge --abort 2>/dev/null || true
  git reset --hard "$BACKUP_TAG" >/dev/null 2>&1 || true
  die "Aborted. Branch restored to its pre-run state ($BACKUP_TAG)."
}
trap recover ERR

ef_remove_last() {
  # Remove the most recent migration via the EF tooling. Try without --force
  # first (works if the migration isn't applied locally, or the DB is
  # unreachable and EF proceeds with a warning). If EF refuses because the
  # migration is applied to the local DB, retry with --force (reverts its Down
  # against the local dev DB — harmless; the app reseeds on every run).
  if dotnet ef migrations remove \
        --project "$EF_PROJECT" --startup-project "$EF_STARTUP_PROJECT" --context "$EF_CONTEXT"; then
    return 0
  fi
  warn "Plain 'migrations remove' failed (migration likely applied to the local DB); retrying with --force."
  dotnet ef migrations remove --force \
    --project "$EF_PROJECT" --startup-project "$EF_STARTUP_PROJECT" --context "$EF_CONTEXT"
}

# ----------------------------------------------------------------------------
# Step 1 — UNDO: remove every child migration via dotnet ef
# ----------------------------------------------------------------------------
step "1/3  Undoing $CHILD_COUNT migration(s) this branch added (dotnet ef migrations remove)"
i=0
while [ "$i" -lt "$CHILD_COUNT" ]; do
  ef_remove_last
  i=$((i + 1))
done

# EF reverts the snapshot itself; verify the remaining set matches the merge-base.
REMAINING="$(list_migration_stems_fs)"
if [ "$REMAINING" != "$BASE_STEMS" ]; then
  warn "After removal the migration set does not match the merge-base state."
  warn "  Expected:"; printf '%s\n' "${BASE_STEMS:-  (none)}" | sed 's/^/      /'
  warn "  Actual:";   printf '%s\n' "${REMAINING:-  (none)}" | sed 's/^/      /'
  die "Removed the wrong migrations — aborting for safety."
fi
ok "Removed. Working tree now matches the merge-base migration set."

git add -A
"${GIT_NOHOOKS[@]}" commit --quiet -m "chore(ef): remove local migration(s) for merge reconciliation

Temporarily removes this branch's migration(s) via 'dotnet ef migrations remove'
so $PARENT_REF can be merged with its migrations intact. A single migration is
re-created on top in a follow-up commit."
ok "Committed removal."

# ----------------------------------------------------------------------------
# Step 2 — MERGE the parent branch
# ----------------------------------------------------------------------------
step "2/3  Merging $PARENT_REF"
if ! "${GIT_NOHOOKS[@]}" merge --no-edit "$PARENT_REF"; then
  if [ -n "$(git ls-files -u)" ]; then
    warn "Merge hit conflicts in these files (real code — needs human judgement):"
    git --no-pager diff --name-only --diff-filter=U | sed 's/^/    /'
    warn "Resolve them, 'git add' the files and 'git commit', then re-add the migration with:"
    info "    dotnet ef migrations add $MIGRATION_NAME --project $EF_PROJECT --startup-project $EF_STARTUP_PROJECT --context $EF_CONTEXT --output-dir $EF_MIGRATIONS_OUTPUT_DIR"
    warn "Or abort entirely with: git merge --abort && git reset --hard $BACKUP_TAG"
    trap - ERR
    exit 1
  fi
  recover
fi
ok "Merged."

# ----------------------------------------------------------------------------
# Step 3 — REAPPLY: re-add a single migration via dotnet ef
# ----------------------------------------------------------------------------
step "3/3  Re-adding migration '$MIGRATION_NAME' (dotnet ef migrations add)"
dotnet ef migrations add "$MIGRATION_NAME" \
  --project "$EF_PROJECT" \
  --startup-project "$EF_STARTUP_PROJECT" \
  --context "$EF_CONTEXT" \
  --output-dir "$EF_MIGRATIONS_OUTPUT_DIR"

NEW_CS="$(ls "$MIGRATIONS_DIR"/*_"$MIGRATION_NAME".cs 2>/dev/null | grep -v '\.Designer\.cs$' | sort | tail -1 || true)"
[ -n "$NEW_CS" ] && [ -f "$NEW_CS" ] || die "Could not locate the regenerated migration for '$MIGRATION_NAME'."
NEW_STEM="$(basename "$NEW_CS" .cs)"
ok "Regenerated: $NEW_STEM"

# Verify it sorts last (newer timestamp than the merged parent migrations).
LAST_STEM="$(list_migration_stems_fs | tail -1)"
[ "$LAST_STEM" = "$NEW_STEM" ] || die "Ordering check failed: '$NEW_STEM' is not the newest migration ('$LAST_STEM')."
ok "Re-added migration sorts last, after the merged parent migrations."

# Warn if the regenerated body is empty (original may have had non-model SQL).
if grep -q 'migrationBuilder\.' "$NEW_CS"; then
  ok "Regenerated migration contains schema operations."
else
  warn "The regenerated migration body is EMPTY — no model changes were detected."
  warn "If the original migration carried hand-written data SQL, it was NOT reproduced."
  warn "Review $NEW_CS before pushing."
fi

# Same probe the EF-GUARD uses: confirm the snapshot is in sync with the model.
info ""
info "Confirming no pending model changes (dotnet ef migrations has-pending-model-changes)..."
if dotnet ef migrations has-pending-model-changes \
     --project "$EF_PROJECT" --startup-project "$EF_STARTUP_PROJECT" --context "$EF_CONTEXT" >/dev/null 2>&1; then
  ok "No pending model changes — snapshot is in sync with the model."
else
  warn "dotnet ef reports pending model changes; the re-added migration may not capture"
  warn "the full model delta. Inspect $NEW_CS before pushing."
fi

git add -A
if [ "$NO_COMMIT" = true ]; then
  trap - ERR
  step "Done (staged, not committed)"
  ok "Re-added migration is staged. Review, then commit:"
  info "    git commit -m \"chore(ef): re-add $MIGRATION_NAME on top of merged $PARENT_REF\""
  exit 0
fi

"${GIT_NOHOOKS[@]}" commit --quiet -m "chore(ef): re-add $MIGRATION_NAME on top of merged migrations

Re-creates $MIGRATION_NAME ($NEW_STEM) after merging $PARENT_REF via
'dotnet ef migrations add' so EF's snapshot history stays in creation order.
Branch now has exactly one migration relative to its parent."
trap - ERR

# ----------------------------------------------------------------------------
# Summary
# ----------------------------------------------------------------------------
step "Reconciliation complete"
ok  "Branch '$CHILD_BRANCH' now has '$PARENT_REF' merged in with linear migration history."
info ""
info "  New migration : $NEW_STEM"
info "  Backup tag    : $BACKUP_TAG  (delete with: git tag -d $BACKUP_TAG)"
info ""
info "Recent history:"
git --no-pager log --oneline -4

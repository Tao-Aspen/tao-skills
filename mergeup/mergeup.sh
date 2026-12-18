#!/usr/bin/env bash

set -euo pipefail

MIGRATIONS_DIR="${MIGRATIONS_DIR:-AspenAI.Dal/EfStructures/Migrations}"
EF_MIGRATIONS_OUTPUT_DIR="${EF_MIGRATIONS_OUTPUT_DIR:-EfStructures/Migrations}"
EF_PROJECT="${EF_PROJECT:-AspenAI.Dal/AspenAI.Dal.csproj}"
EF_STARTUP_PROJECT="${EF_STARTUP_PROJECT:-AspenAI.Dal/AspenAI.Dal.csproj}"
EF_CONTEXT="${EF_CONTEXT:-ApplicationDbContext}"

MAX_CHAIN_DEPTH=20
MAX_RELIANT_NESTING=5
RELIANT_PREFIX="reliant/"
RELIANT_SEQUENCE_SEGMENT="/__seq__/"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELF="bash $SCRIPT_DIR/mergeup.sh"

CONTINUE=false
NO_PUSH=false
DRY_RUN=false
CHAIN=""
INDEX=1
START_BRANCH=""
DEFAULT_BASE="main"
CHAIN_ROOT=""
HAD_RELIANT_BASES=false
PENDING_READD=""
CHAIN_ARR=()

info()  { printf '%s\n' "$*"; }
step()  { printf '\n\033[1m> %s\033[0m\n' "$*"; }
ok()    { printf '\033[32mOK  %s\033[0m\n' "$*"; }
warn()  { printf '\033[33mWARN %s\033[0m\n' "$*"; }
die()   { printf '\033[31mFAIL %s\033[0m\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
mergeup.sh - merge the latest default branch through the stacked-PR chain.

Uses the GitHub CLI to walk the PR dependency chain beneath the current
branch (current -> PR base -> ... -> main), then merges each parent into its
child from the bottom up so the current branch ends up containing the latest
main. If PR A has base B which has base main, this merges main into B, then B
into A.

CI-managed 'reliant/<source>/__seq__/<n>' branches are synthetic snapshots of
their source branch, so they never have a PR of their own. Whenever a PR base
is a reliant branch, the walk resolves it to its source branch and keeps
following that branch's PR, which is how a full reliant sequence
(main -> A -> B -> C -> ...) is recovered from GitHub. Reliant branches are
never checked out, merged into, or pushed; CI refreshes them and retargets the
PR bases after the real branches are pushed.

Links where BOTH parent and child added EF migrations are reconciled with
merge-and-reapply-migration.sh (remove child migration -> merge ->
re-add via dotnet ef). All other merges, commits, and pushes run with git
hooks and EF guards fully active.

Usage:
  mergeup.sh [--no-push] [--dry-run]
  mergeup.sh --continue

Options:
  --continue   Resume after resolving merge conflicts (state: .git/mergeup.state).
  --no-push    Do not push branches to origin after merging.
  --dry-run    Print the discovered chain and planned merges, change nothing.
  -h, --help   Show this help.

Exit codes:
  0  chain fully merged up to the current branch
  2  stopped on a blocked merge: resolve, commit, then run with --continue

Env overrides:
  MIGRATIONS_DIR, EF_MIGRATIONS_OUTPUT_DIR, EF_PROJECT, EF_STARTUP_PROJECT,
  EF_CONTEXT
EOF
}

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --continue) CONTINUE=true ;;
      --no-push)  NO_PUSH=true ;;
      --dry-run)  DRY_RUN=true ;;
      -h|--help)  usage; exit 0 ;;
      *)          die "Unknown argument: $1" ;;
    esac
    shift
  done
  if [ "$CONTINUE" = true ] && [ "$DRY_RUN" = true ]; then
    die "--dry-run cannot be combined with --continue."
  fi
}

save_state() {
  {
    printf "CHAIN='%s'\n" "$CHAIN"
    printf "INDEX='%s'\n" "$INDEX"
    printf "START_BRANCH='%s'\n" "$START_BRANCH"
    printf "DEFAULT_BASE='%s'\n" "$DEFAULT_BASE"
    printf "CHAIN_ROOT='%s'\n" "$CHAIN_ROOT"
    printf "HAD_RELIANT_BASES='%s'\n" "$HAD_RELIANT_BASES"
    printf "NO_PUSH='%s'\n" "$NO_PUSH"
    printf "PENDING_READD='%s'\n" "$PENDING_READD"
  } > "$STATE_FILE"
}

load_state() {
  [ -f "$STATE_FILE" ] || die "No mergeup state found at $STATE_FILE. Run without --continue to start fresh."
  . "$STATE_FILE"
  read -r -a CHAIN_ARR <<< "$CHAIN"
  [ -n "$CHAIN_ROOT" ] || CHAIN_ROOT="$DEFAULT_BASE"
}

require_clean_tree() {
  if ! git diff --quiet || ! git diff --cached --quiet; then
    die "Uncommitted changes to tracked files. Commit or stash them first."
  fi
}

merge_in_progress() {
  [ -f "$(git rev-parse --git-path MERGE_HEAD)" ]
}

list_migration_stems_at() {
  git ls-tree -r --name-only "$1" -- "$MIGRATIONS_DIR" 2>/dev/null \
    | grep '\.cs$' | grep -v '\.Designer\.cs$' | grep -v 'ModelSnapshot' \
    | sed 's|.*/||; s|\.cs$||' | sort || true
}

list_migration_stems_fs() {
  ls "$MIGRATIONS_DIR"/*.cs 2>/dev/null \
    | grep -v '\.Designer\.cs$' | grep -v 'ModelSnapshot' \
    | sed 's|.*/||; s|\.cs$||' | sort || true
}

stems_added_since() {
  comm -23 <(printf '%s\n' "$1") <(printf '%s\n' "$2") | sed '/^$/d'
}

count_lines() {
  printf '%s\n' "$1" | sed '/^$/d' | wc -l | tr -d ' '
}

analyze_link() {
  local child_ref="$1" parent_ref="$2" base child_stems base_stems parent_stems
  base="$(git merge-base "$child_ref" "$parent_ref")"
  child_stems="$(list_migration_stems_at "$child_ref")"
  base_stems="$(list_migration_stems_at "$base")"
  parent_stems="$(list_migration_stems_at "$parent_ref")"
  CHILD_NEW="$(stems_added_since "$child_stems" "$base_stems")"
  PARENT_NEW="$(stems_added_since "$parent_stems" "$base_stems")"
}

is_reliant_branch() {
  case "$1" in "$RELIANT_PREFIX"*) return 0 ;; *) return 1 ;; esac
}

is_landing_branch() {
  case "$1" in "$DEFAULT_BASE"|main|release/*) return 0 ;; *) return 1 ;; esac
}

reliant_source_branch() {
  local remainder="${1#"$RELIANT_PREFIX"}"
  case "$remainder" in
    *"$RELIANT_SEQUENCE_SEGMENT"*) printf '%s' "${remainder%"$RELIANT_SEQUENCE_SEGMENT"*}" ;;
    *)                             printf '%s' "$remainder" ;;
  esac
}

resolve_dependency_branch() {
  local branch="$1" nesting=0
  while is_reliant_branch "$branch"; do
    branch="$(reliant_source_branch "$branch")"
    [ -n "$branch" ] || die "Could not resolve a source branch from reliant branch '$1'."
    nesting=$((nesting + 1))
    [ "$nesting" -le "$MAX_RELIANT_NESTING" ] \
      || die "Reliant branch '$1' nests more than $MAX_RELIANT_NESTING levels deep; resolve its base manually."
  done
  printf '%s' "$branch"
}

resolve_ref() {
  if git rev-parse --verify --quiet "refs/heads/$1" >/dev/null; then
    printf '%s' "$1"
  elif git rev-parse --verify --quiet "refs/remotes/origin/$1" >/dev/null; then
    printf 'origin/%s' "$1"
  else
    return 1
  fi
}

pr_base_line_for_branch() {
  gh pr list --head "$1" --state open --limit 1 \
    --json number,baseRefName --jq '.[] | "\(.number) \(.baseRefName)"' 2>/dev/null | head -1 || true
}

discover_chain() {
  step "Discovering PR dependency chain from '$START_BRANCH'"
  local branch="$START_BRANCH" chain="" visited=" " depth=0 line number raw_base base
  while :; do
    case "$visited" in *" $branch "*) die "Cycle detected in the PR base chain at '$branch'." ;; esac
    visited="$visited$branch "
    chain="$branch $chain"
    depth=$((depth + 1))
    [ "$depth" -le "$MAX_CHAIN_DEPTH" ] || die "PR chain is deeper than $MAX_CHAIN_DEPTH branches; refusing to continue."
    line="$(pr_base_line_for_branch "$branch")"
    if [ -z "$line" ]; then
      warn "No open PR found for '$branch'; assuming its base is '$DEFAULT_BASE'."
      raw_base="$DEFAULT_BASE"
    else
      number="${line%% *}"
      raw_base="${line#* }"
      info "  PR #$number: '$branch' targets '$raw_base'"
    fi
    base="$(resolve_dependency_branch "$raw_base")"
    if [ "$base" != "$raw_base" ]; then
      HAD_RELIANT_BASES=true
      info "    '$raw_base' is a CI-managed snapshot of '$base'; following '$base'."
    fi
    if [ "$base" = "$branch" ]; then
      die "'$branch' targets a reliant snapshot of itself ('$raw_base'); fix the PR base, then re-run."
    fi
    if is_landing_branch "$base"; then
      chain="$base $chain"
      CHAIN_ROOT="$base"
      break
    fi
    if ! resolve_ref "$base" >/dev/null; then
      warn "Base branch '$base' exists neither locally nor on origin (its PR was probably already merged)."
      warn "Treating '$DEFAULT_BASE' as the root of the chain instead."
      chain="$DEFAULT_BASE $chain"
      CHAIN_ROOT="$DEFAULT_BASE"
      break
    fi
    branch="$base"
  done
  CHAIN="${chain% }"
  read -r -a CHAIN_ARR <<< "$CHAIN"
  info ""
  info "  Merge order: $(printf '%s' "$CHAIN" | sed 's/ / -> /g')"
}

checkout_branch_synced() {
  local br="$1"
  if ! git show-ref --verify --quiet "refs/heads/$br"; then
    git rev-parse --verify --quiet "refs/remotes/origin/$br" >/dev/null \
      || die "Branch '$br' exists neither locally nor on origin."
    git checkout --quiet --track "origin/$br"
    ok "Checked out '$br' from origin."
    return 0
  fi
  git checkout --quiet "$br"
  if git rev-parse --verify --quiet "refs/remotes/origin/$br" >/dev/null; then
    local local_sha remote_sha
    local_sha="$(git rev-parse "refs/heads/$br")"
    remote_sha="$(git rev-parse "refs/remotes/origin/$br")"
    if [ "$local_sha" != "$remote_sha" ]; then
      if git merge-base --is-ancestor "refs/heads/$br" "refs/remotes/origin/$br"; then
        git merge --ff-only --quiet "origin/$br"
        ok "Fast-forwarded '$br' to origin/$br."
      elif git merge-base --is-ancestor "refs/remotes/origin/$br" "refs/heads/$br"; then
        info "Local '$br' is ahead of origin/$br; keeping local."
      else
        die "Local '$br' and origin/$br have diverged. Reconcile them manually, then re-run."
      fi
    fi
  fi
}

push_branch() {
  local br="$1"
  if [ "$NO_PUSH" = true ]; then
    info "Skipping push of '$br' (--no-push)."
    return 0
  fi
  if git rev-parse --verify --quiet "refs/remotes/origin/$br" >/dev/null \
     && [ "$(git rev-parse "refs/heads/$br")" = "$(git rev-parse "refs/remotes/origin/$br")" ]; then
    info "'$br' already matches origin; nothing to push."
    return 0
  fi
  info "Pushing '$br' (pre-push hooks and EF guards active)..."
  git push origin "$br"
  ok "Pushed '$br'."
}

stop_for_conflicts() {
  save_state
  info ""
  warn "mergeup stopped. Resolve the situation above, commit the merge, then resume with:"
  info "    $SELF --continue"
  if [ -n "$PENDING_READD" ]; then
    info "The removed migration '$PENDING_READD' will be re-added automatically on --continue."
  fi
  exit 2
}

run_plain_merge() {
  local parent_ref="$1" child="$2"
  if git merge --no-edit "$parent_ref"; then
    ok "Merged '$parent_ref' into '$child'."
    return 0
  fi
  PENDING_READD=""
  if [ -n "$(git ls-files -u)" ]; then
    warn "Merge of '$parent_ref' into '$child' hit conflicts:"
    git --no-pager diff --name-only --diff-filter=U | sed 's/^/    /'
    info "Resolve them, then: git add <files> && git commit --no-edit"
  else
    warn "Merge of '$parent_ref' into '$child' was blocked before committing (possibly by a git hook)."
    warn "Inspect the output above, then finish the merge or abort it (git merge --abort)."
  fi
  stop_for_conflicts
}

run_reconcile() {
  local parent_ref="$1" child="$2" readd_name
  readd_name="$(printf '%s\n' "$CHILD_NEW" | tail -1 | sed 's/^[0-9]\{14\}_//')"
  info "Both '$parent_ref' and '$child' added EF migrations:"
  printf '%s\n' "$PARENT_NEW" | sed "s/^/    parent: /"
  printf '%s\n' "$CHILD_NEW" | sed "s/^/    child:  /"
  info "Reconciling via merge-and-reapply-migration.sh (remove -> merge -> re-add)."
  if bash "$SCRIPT_DIR/merge-and-reapply-migration.sh" "$parent_ref" --yes; then
    ok "Reconciled '$parent_ref' into '$child' with linear migration history."
    return 0
  fi
  if merge_in_progress; then
    PENDING_READD="$readd_name"
    warn "Reconciliation stopped on merge conflicts in '$child' (its migration is already removed)."
    stop_for_conflicts
  fi
  die "Migration reconciliation failed for '$child'; the branch was restored from its backup tag."
}

process_link() {
  local parent_ref="$1" child="$2"
  step "Link: '$parent_ref' -> '$child'"
  if is_reliant_branch "$child"; then
    die "Refusing to merge into '$child': reliant/* branches are CI-managed snapshots, not work branches."
  fi
  checkout_branch_synced "$child"
  save_state
  if git merge-base --is-ancestor "$parent_ref" HEAD; then
    ok "'$child' already contains '$parent_ref'."
    push_branch "$child"
    return 0
  fi
  analyze_link HEAD "$parent_ref"
  if [ "$(count_lines "$CHILD_NEW")" -gt 0 ] && [ "$(count_lines "$PARENT_NEW")" -gt 0 ]; then
    run_reconcile "$parent_ref" "$child"
  else
    run_plain_merge "$parent_ref" "$child"
  fi
  push_branch "$child"
}

parent_ref_for() {
  local parent="$1"
  if is_landing_branch "$parent" && git rev-parse --verify --quiet "refs/remotes/origin/$parent" >/dev/null; then
    printf 'origin/%s' "$parent"
  else
    printf '%s' "$parent"
  fi
}

run_chain() {
  local n="${#CHAIN_ARR[@]}"
  while [ "$INDEX" -lt "$n" ]; do
    process_link "$(parent_ref_for "${CHAIN_ARR[$((INDEX - 1))]}")" "${CHAIN_ARR[$INDEX]}"
    INDEX=$((INDEX + 1))
    save_state
  done
}

plan_chain() {
  step "Plan (dry run; later links are estimated against current refs)"
  local n="${#CHAIN_ARR[@]}" i=1 parent_ref child child_ref
  while [ "$i" -lt "$n" ]; do
    parent_ref="$(parent_ref_for "${CHAIN_ARR[$((i - 1))]}")"
    child="${CHAIN_ARR[$i]}"
    if ! child_ref="$(resolve_ref "$child")"; then
      warn "  $parent_ref -> $child : branch not found locally or on origin"
      i=$((i + 1))
      continue
    fi
    if git merge-base --is-ancestor "$parent_ref" "$child_ref"; then
      info "  $parent_ref -> $child : already up to date"
    else
      analyze_link "$child_ref" "$parent_ref"
      if [ "$(count_lines "$CHILD_NEW")" -gt 0 ] && [ "$(count_lines "$PARENT_NEW")" -gt 0 ]; then
        info "  $parent_ref -> $child : EF migration collision, reconcile via merge-and-reapply-migration.sh"
      else
        info "  $parent_ref -> $child : plain git merge"
      fi
    fi
    i=$((i + 1))
  done
  ok "Dry run complete; nothing was changed."
}

reapply_pending_migration() {
  local child="$1" new_cs new_stem last_stem
  step "Re-adding migration '$PENDING_READD' on '$child' (dotnet ef migrations add)"
  command -v dotnet >/dev/null 2>&1 || die "dotnet is not on PATH."
  dotnet ef migrations add "$PENDING_READD" \
    --project "$EF_PROJECT" \
    --startup-project "$EF_STARTUP_PROJECT" \
    --context "$EF_CONTEXT" \
    --output-dir "$EF_MIGRATIONS_OUTPUT_DIR"
  new_cs="$(ls "$MIGRATIONS_DIR"/*_"$PENDING_READD".cs 2>/dev/null | grep -v '\.Designer\.cs$' | sort | tail -1 || true)"
  [ -n "$new_cs" ] && [ -f "$new_cs" ] || die "Could not locate the regenerated migration for '$PENDING_READD'."
  new_stem="$(basename "$new_cs" .cs)"
  last_stem="$(list_migration_stems_fs | tail -1)"
  [ "$last_stem" = "$new_stem" ] || die "Ordering check failed: '$new_stem' is not the newest migration ('$last_stem')."
  if grep -q 'migrationBuilder\.' "$new_cs"; then
    ok "Regenerated migration contains schema operations."
  else
    warn "The regenerated migration body is EMPTY. If the original carried hand-written data SQL,"
    warn "it was NOT reproduced. Review $new_cs before pushing."
  fi
  git add -A
  git -c core.hooksPath=/dev/null commit --quiet -m "chore(ef): re-add $PENDING_READD on top of merged migrations

Re-creates $PENDING_READD ($new_stem) after a conflicted merge was resolved,
via 'dotnet ef migrations add', so EF's snapshot history stays in creation
order."
  ok "Re-added and committed '$new_stem'."
  if dotnet ef migrations has-pending-model-changes \
       --project "$EF_PROJECT" --startup-project "$EF_STARTUP_PROJECT" --context "$EF_CONTEXT" >/dev/null 2>&1; then
    ok "No pending model changes; snapshot is in sync with the model."
  else
    warn "dotnet ef reports pending model changes; inspect $new_cs before pushing."
  fi
}

fresh_run() {
  [ ! -f "$STATE_FILE" ] || die "Found leftover state at $STATE_FILE. Resume with --continue or delete it to start fresh."
  command -v gh >/dev/null 2>&1 || die "The GitHub CLI (gh) is not on PATH."
  gh auth status >/dev/null 2>&1 || die "gh is not authenticated. Run: gh auth login"
  require_clean_tree
  ! merge_in_progress || die "A merge is already in progress. Resolve or abort it first."
  START_BRANCH="$(git branch --show-current)"
  [ -n "$START_BRANCH" ] || die "Detached HEAD. Check out the branch to merge up to first."
  DEFAULT_BASE="$(gh repo view --json defaultBranchRef --jq .defaultBranchRef.name 2>/dev/null || printf 'main')"
  [ -n "$DEFAULT_BASE" ] || DEFAULT_BASE="main"
  if is_landing_branch "$START_BRANCH"; then
    die "Already on '$START_BRANCH'; nothing to merge up."
  fi
  step "Fetching origin"
  git fetch origin --prune --quiet
  ok "Fetched."
  if is_reliant_branch "$START_BRANCH"; then
    local source_branch
    source_branch="$(resolve_dependency_branch "$START_BRANCH")"
    warn "'$START_BRANCH' is a CI-managed reliant snapshot rather than a work branch."
    warn "Merging up its source branch '$source_branch' instead; CI refreshes the snapshot after the push."
    resolve_ref "$source_branch" >/dev/null \
      || die "Source branch '$source_branch' exists neither locally nor on origin."
    START_BRANCH="$source_branch"
    HAD_RELIANT_BASES=true
  fi
  discover_chain
  if [ "$DRY_RUN" = true ]; then
    plan_chain
    exit 0
  fi
  INDEX=1
  save_state
  run_chain
}

resume_run() {
  load_state
  step "Resuming mergeup on link $INDEX of $(( ${#CHAIN_ARR[@]} - 1 )): '${CHAIN_ARR[$((INDEX - 1))]}' -> '${CHAIN_ARR[$INDEX]}'"
  local child="${CHAIN_ARR[$INDEX]}"
  [ "$(git branch --show-current)" = "$child" ] || die "Expected to be on '$child' but the current branch is '$(git branch --show-current)'."
  ! merge_in_progress || die "The merge is still in progress. Resolve the conflicts and commit it first."
  require_clean_tree
  if [ -n "$PENDING_READD" ]; then
    reapply_pending_migration "$child"
    PENDING_READD=""
    save_state
  fi
  run_chain
}

finish_run() {
  rm -f "$STATE_FILE"
  if [ "$(git branch --show-current)" != "$START_BRANCH" ]; then
    git checkout --quiet "$START_BRANCH"
  fi
  step "mergeup complete"
  ok "'$START_BRANCH' now contains the latest '$CHAIN_ROOT' through the whole chain: $(printf '%s' "$CHAIN" | sed 's/ / -> /g')"
  if [ "$HAD_RELIANT_BASES" = true ] && [ "$NO_PUSH" != true ]; then
    info ""
    info "This stack uses reliant branches. The pushes above trigger sync-reliant-branches,"
    info "which republishes each 'reliant/<source>/__seq__/<n>' snapshot and retargets the"
    info "child PRs onto it. Until that workflow finishes, the PR diffs still compare against"
    info "the previous snapshots."
  fi
}

main() {
  parse_args "$@"
  REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || true)"
  [ -n "$REPO_ROOT" ] || die "Not inside a git repository."
  cd "$REPO_ROOT"
  STATE_FILE="$(git rev-parse --git-path mergeup.state)"
  if [ "$CONTINUE" = true ]; then
    resume_run
  else
    fresh_run
  fi
  finish_run
}

main "$@"

#!/usr/bin/env bash
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

parse_pr_url "${1:-}"
locate_repo

remove_worktree
rm -f "$diff_file"

if [[ -n "$repo_dir" ]]; then
  git -C "$repo_dir" for-each-ref --format='delete %(refname)' "$review_refs_prefix/" \
    | git -C "$repo_dir" update-ref --stdin
fi

for dir in "$review_root" "$(dirname "$review_root")" "$reviews_root"; do
  rmdir "$dir" 2>/dev/null || break
done

jq -n --arg worktree "$worktree" --arg diff_file "$diff_file" --arg repo_dir "$repo_dir" \
  '{removed: true, worktree: $worktree, diff_file: $diff_file, repo_dir: $repo_dir}'

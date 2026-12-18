#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$script_dir/lib.sh"

parse_pr_url "${1:-}"
locate_repo

if [[ -z "$repo_dir" ]]; then
  repo_dir="$clone_dir"
  mkdir -p "$(dirname "$repo_dir")"
  gh repo clone "$owner/$repo" "$repo_dir" -- --filter=blob:none --no-checkout --quiet >&2
  remote="origin"
fi

pr_json=$(gh pr view "$canonical_url" --json number,title,state,isDraft,author,baseRefName,headRefName,headRefOid,isCrossRepository,additions,deletions,changedFiles,body)
base_ref=$(jq -r '.baseRefName' <<<"$pr_json")

git -C "$repo_dir" fetch --quiet --no-tags "$remote" \
  "+refs/pull/$number/head:$head_ref" \
  "+refs/heads/$base_ref:$base_tracking_ref" >&2

head_sha=$(git -C "$repo_dir" rev-parse "$head_ref")
base_sha=$(git -C "$repo_dir" rev-parse "$base_tracking_ref")
merge_base=$(git -C "$repo_dir" merge-base "$base_sha" "$head_sha")

mkdir -p "$review_root"
remove_worktree
git -C "$repo_dir" worktree add --detach --quiet "$worktree" "$head_sha" >&2

git -C "$worktree" -c core.quotePath=false diff --find-renames "$merge_base" "$head_sha" >"$diff_file"

jq -n \
  --arg url "$canonical_url" \
  --arg owner "$owner" \
  --arg repo "$repo" \
  --argjson number "$number" \
  --arg repo_dir "$repo_dir" \
  --arg remote "$remote" \
  --arg worktree "$worktree" \
  --arg diff_file "$diff_file" \
  --arg head_sha "$head_sha" \
  --arg base_sha "$base_sha" \
  --arg merge_base "$merge_base" \
  --arg cleanup "bash $script_dir/cleanup_worktree.sh \"$canonical_url\"" \
  --argjson pr "$pr_json" \
  '{url: $url, owner: $owner, repo: $repo, number: $number, repo_dir: $repo_dir, remote: $remote,
    worktree: $worktree, diff_file: $diff_file, head_sha: $head_sha, base_sha: $base_sha,
    merge_base: $merge_base, head_matches_github: ($head_sha == $pr.headRefOid),
    cleanup: $cleanup,
    pr: ($pr | del(.body)), body: $pr.body}'

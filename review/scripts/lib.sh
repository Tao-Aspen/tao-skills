parse_pr_url() {
  local url="$1"
  if [[ ! "$url" =~ ^https?://(www\.)?github\.com/([^/]+)/([^/]+)/pull/([0-9]+) ]]; then
    echo "error: expected a GitHub pull request URL like https://github.com/owner/repo/pull/123, got: '$url'" >&2
    return 1
  fi
  owner="${BASH_REMATCH[2]}"
  repo="${BASH_REMATCH[3]}"
  number="${BASH_REMATCH[4]}"
  canonical_url="https://github.com/$owner/$repo/pull/$number"

  reviews_root="$HOME/.claude/review-worktrees"
  review_root="$reviews_root/$owner/$repo"
  worktree="$review_root/pr-$number"
  diff_file="$review_root/pr-$number.diff"
  review_refs_prefix="refs/review/pr-$number"
  head_ref="$review_refs_prefix/head"
  base_tracking_ref="$review_refs_prefix/base"
  clone_dir="$HOME/.claude/review-clones/$owner/$repo"
}

find_remote() {
  git -C "$1" remote -v 2>/dev/null | awk -v target="$owner/$repo" '
    $3 == "(fetch)" {
      u = $2
      sub(/\.git$/, "", u)
      sub(/\/$/, "", u)
      sub(/.*github\.com[:\/]/, "", u)
      if (tolower(u) == tolower(target)) { print $1; exit }
    }'
}

locate_repo() {
  repo_dir=""
  remote=""
  local candidates=() top dir found
  if top=$(git rev-parse --show-toplevel 2>/dev/null); then
    candidates+=("$top")
  fi
  candidates+=("$HOME/repos/$repo" "$clone_dir")

  for dir in "${candidates[@]}"; do
    [[ -d "$dir" ]] || continue
    found=$(find_remote "$dir")
    if [[ -n "$found" ]]; then
      repo_dir="$dir"
      remote="$found"
      return 0
    fi
  done
}

remove_worktree() {
  if [[ -n "$repo_dir" ]]; then
    git -C "$repo_dir" worktree remove --force "$worktree" >/dev/null 2>&1 || true
  fi
  rm -rf "$worktree"
  if [[ -n "$repo_dir" ]]; then
    git -C "$repo_dir" worktree prune
  fi
}

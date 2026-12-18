# tao-skills

Claude Code skills for working through our process.

| Skill | Invoke | What it does |
|---|---|---|
| `implement` | `/implement ENG-1234 [ENG-1200]` | Implements a Linear issue end to end: picks the base branch, creates the issue branch, commits, pushes, and opens a draft PR through `draft-pr` |
| `draft-pr` | `/draft-pr [ENG-1200]` | Opens a GitHub draft PR from the PR template, the Linear issue and the diff, then adds a pre-filled Definition of Done checklist to the Linear issue |
| `review` | `/review https://github.com/<owner>/<repo>/pull/<n>` | Read-only review of someone else's PR in a temporary worktree; prints Problems, Suggestions and Nitpicks anchored to commentable lines |
| `mergeup` | `/mergeup` | Merges the latest `main` through a stack of dependent PRs, bottom up, handling `reliant/...` snapshot branches and EF migration collisions |
| `ef-migration-merge` | `/ef-migration-merge [parent-branch]` | Merges a parent branch into the current branch when both added EF migrations, by removing, merging, and re-adding the migration with `dotnet ef` |

## Install

Copy the skill folders you want into your personal skills folder, so they work in every project:

```bash
mkdir -p ~/.claude/skills
cp -R implement draft-pr review mergeup ef-migration-merge ~/.claude/skills/
```

Or copy them into a repo's `.claude/skills/` folder to scope them to that repo. Then start a new Claude Code session.

Every skill calls its own scripts through `${CLAUDE_SKILL_DIR}`, so they work from either location. This needs a recent Claude Code version.

The AspenAI repo already ships `mergeup` and `ef-migration-merge` in its own `.claude/skills/`. Inside that repo you don't need to install those two.

## Prerequisites

| Skill | Needs |
|---|---|
| all | `git`, and the GitHub CLI `gh` signed in (`gh auth login`) |
| `draft-pr` | Node.js 18+, and a Linear API key in `LINEAR_API_KEY`. The Linear MCP server is optional. The DoD checklist comes from the AspenAI Linear workspace's DoD template, so the key must belong to that workspace |
| `implement` | Everything `draft-pr` needs, plus `draft-pr` installed next to it, and the Linear MCP server (falls back to `LINEAR_API_KEY` when it is unavailable) |
| `review` | Python 3 |
| `mergeup`, `ef-migration-merge` | Run from an AspenAI checkout (the scripts check for `AspenAI.sln`), a clean working tree, the .NET SDK and the `dotnet-ef` tool (`dotnet tool install --global dotnet-ef`) |

Set the Linear key in your shell profile:

```bash
export LINEAR_API_KEY=lin_api_...
```

Check that it works:

```bash
node ~/.claude/skills/draft-pr/scripts/linear-dod.mjs get-issue ENG-1234
```

## Notes

- `implement` only runs when you type `/implement`. Claude won't start it on its own. I would strongly advise against using this skill unless the PR is trivial to verify. Use the process otherwise!
- `review` never posts comments, approves, pushes or commits. It always removes its worktree.
- `mergeup` stops on a merge conflict. Resolve the conflict, commit it, then tell Claude to continue; it runs `mergeup.sh --continue`.
- `mergeup` and `ef-migration-merge` each bundle their own copy of `merge-and-reapply-migration.sh`, taken from AspenAI's `scripts/` folder. If the repo's copy changes, refresh both copies.
- Examples in the skills use branch names like `tao/pro-5893`. Those are only examples; the skills read your own branch names.

# Installing the `draft-pr` skill

This is a Claude Code **personal skill** that ports the Pi `draft-pr` prompt +
`linear-dod` extension. It creates a GitHub draft PR for the current branch and
attaches a pre-filled Definition of Done checklist to the linked Linear issue.

## Contents

```
draft-pr/
├── SKILL.md              # orchestration (ported from draft-pr.md)
└── scripts/
    └── linear-dod.mjs    # DoD tool (ported from linear-dod/index.ts)
```

## Requirements

- **Node.js 18+** (uses global `fetch`; you have v26).
- **GitHub CLI** `gh`, authenticated (`gh auth login`).
- **Linear API key** — one of:
  - env var `LINEAR_API_KEY`, or
  - existing `~/.pi/agent/extensions/linear/credentials.json` (the script reads the
    first workspace's `apiKey`, same as the Pi extension).
- Optional: the Linear MCP server, for the `get_issue` step in Step 1. The script has
  a `get-issue` fallback so MCP is not required.

## Install (personal skill — available in every project)

```bash
cp -R draft-pr ~/.claude/skills/draft-pr
chmod +x ~/.claude/skills/draft-pr/scripts/linear-dod.mjs
```

That's it. Claude Code auto-discovers skills in `~/.claude/skills/`. Start (or
restart) a session and it will be available.

### Alternative: project-scoped skill (checked into a repo)

```bash
cp -R draft-pr <your-repo>/.claude/skills/draft-pr
```

## Usage

In any session inside a git repo with a Linear-tracked branch:

```
/draft-pr
```

or, to base the PR on another issue's branch:

```
/draft-pr PRO-5730
```

You can also just say "create a draft PR for this branch" — the description triggers it.

## Verify the script independently

```bash
node ~/.claude/skills/draft-pr/scripts/linear-dod.mjs get-issue PRO-1234
```

If that prints the issue's title/description, the Linear API key is wired up correctly.

## Notes / differences from the Pi version

- The Pi `linear_dod` tool is the `dod` subcommand of `linear-dod.mjs`; it reads its
  arguments as a JSON payload on stdin.
- The Pi `create_draft_pr` tool is replaced by writing the body to a temp file and
  calling `gh pr create --body-file`.
- DoD behaviour matches Pi exactly: prune optional sections, check every item, render
  the DoD to markdown, and append it to the issue's `description` after a `---`
  separator. The script never writes `descriptionData` (an internal Linear field).

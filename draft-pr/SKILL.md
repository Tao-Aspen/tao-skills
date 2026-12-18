---
name: draft-pr
description: >
  Create a GitHub draft PR for the current branch: fill out the PR template from the
  linked Linear issue and the diff, then attach and pre-fill the Definition of Done
  checklist on the Linear issue. Use when the user says "draft pr", "/draft-pr",
  "open a draft PR", "create a draft PR for this branch/issue", or after finishing
  work on a Linear-tracked branch. Optional argument: a base Linear issue ID whose
  branch the PR should target (defaults to main).
argument-hint: "[base-linear-issue-id]"
---

# draft-pr

Create a GitHub draft PR for the current branch. The optional argument is a Linear
issue ID (e.g. `PRO-5730`) whose branch will be used as the PR base. If not provided,
base defaults to `main`.

The DoD step uses the bundled script `${CLAUDE_SKILL_DIR}/scripts/linear-dod.mjs`.
It reads the Linear API key from `LINEAR_API_KEY` if set, otherwise from
`~/.pi/agent/extensions/linear/credentials.json`.

## Step 1 - Gather context

Run these commands:

```bash
# Current branch
git branch --show-current

# Remote branches (to find base branch if an issue arg was given)
git branch -r | grep -i "<arg>" | head -5

# Commit log against base (use 'main' if no arg)
git log --oneline <base>..<current-branch>

# Diff stat only first (to understand scope) - committed changes only
git diff --stat <base>..HEAD
```

Extract the Linear issue ID from the current branch name
(e.g. `tao/pro-5727-some-feature` -> `PRO-5727`). Fetch that issue with the Linear MCP
`get_issue` tool to get its **title** and **description** (problem + goal). If the
Linear MCP is unavailable, run:

```bash
node ${CLAUDE_SKILL_DIR}/scripts/linear-dod.mjs get-issue PRO-5727
```

If a base issue arg was provided, also fetch that Linear issue to find its branch name
(look in the issue's branch field or infer from the issue ID pattern used in remote
branches). Set that as the PR base instead of `main`.

## Step 2 - Read the diff

```bash
git diff <base>..HEAD -- . ':(exclude)*.lock' ':(exclude)package-lock.json'
```

Parse the diff to understand what actually changed. Keep notes extremely brief - one
short phrase per change, no filler.

## Step 3 - Determine PR title

Use the Linear issue title as the PR title. Clean it up:
- Prefix with the issue ID: `[PRO-XXXX] <Title>`
- Title case, trim any trailing punctuation
- Keep it short

## Step 4 - Build the PR body

Fill in **only** the Problem, Goal, and Changes sections of the template below.
**Leave everything from `### Testing` onward completely untouched** (keep the
placeholder text as-is).

Rules:
- **Problem**: Copy verbatim from the Linear issue description's problem statement (or
  the issue description itself if it's short). Do not paraphrase.
- **Goal**: Copy verbatim from the Linear issue goal. Do not paraphrase.
- **Changes**: A short, high-level conceptual list - 3-6 words per bullet describing
  *what* changed at the feature/concept level. No file names, no `[Area]` labels, no
  filler. Think "Added retry logic for API calls" not "[ServiceX.cs]: Added retry".

Template:
```
### Problem
<copied from Linear>

### Goal
<copied from Linear>

### Changes
- Brief conceptual description of what changed
- Another high-level change (omit if only one)

### Testing
_(Briefly mention how this was tested: unit tests, manual verification, etc.)_

### Additional Notes / Discoveries
_(Optional: Any context, dependencies, or considerations that reviewers should be aware of.)_

### Screenshots/Logs (if applicable)
_(Only if relevant: UI changes, API responses, logs.)_
```

## Step 5 - Create the draft PR

Write the body to a temp file so nothing needs shell escaping, then create the PR from
it:

```bash
BODY_FILE=$(mktemp)
cat > "$BODY_FILE" <<'PR_BODY'
<filled body>
PR_BODY
gh pr create --draft --base "<base-branch>" --title "[PRO-XXXX] Clean Title Here" --body-file "$BODY_FILE"
rm -f "$BODY_FILE"
```

`gh pr create` prints the PR URL as the last line. Report it.

## Step 6 - Add Definition of Done to the Linear issue

Run the bundled script with a JSON payload on stdin. You must provide three arguments
based on your analysis of the diff from Step 2:

```bash
node ${CLAUDE_SKILL_DIR}/scripts/linear-dod.mjs dod <<'DOD'
{"issueId":"PRO-XXXX","sectionsToKeep":["Frontend Changes"],"itemsToCheck":["human-friendly PR name","clear PR description","saved the PR as a draft"]}
DOD
```

### `sectionsToKeep`

List which optional DOD sections to keep. Only include sections the diff has evidence
for:

| Section name | Keep if... |
|---|---|
| `Update Incident Details` | This is a bug fix / incident |
| `Frontend Changes` | Any `.tsx`/`.ts`/`.css` files in `AspenAI.Portal.Frontend` changed |
| `Repository / DAL Changes` | Any `Repo.cs` or `AspenAI.Dal` files changed |
| `Controller / Action Methods` | Any `Controller.cs` files changed |
| `Logging expectations` | Diff touches `appMonitor` / `LogAndEmail` / `LogWarning` |
| `Database Changes` | Any EF migration or entity files changed |
| `Azure Tables` | Any Azure Table entity or accessor files changed |
| `Prompt Changes` | Any `AspenAI.Bot.Prompts` files changed |
| `Key Vault / Settings` | Any `appsettings` or options class files changed |
| `Cloud Resources` | Any infrastructure/cloud config changed |
| `Code Comments` | Diff meaningfully adds/removes `//` or `///` comments |
| `Cancellation Tokens` | Methods accepting `CancellationToken` were added or changed |
| `Set Up QA Handoff` | Large UI change or explicitly relevant |

### `itemsToCheck`

Substring patterns for items to check off. At minimum always include:
- `human-friendly PR name` - this skill created it
- `clear PR description` - this skill wrote it
- `saved the PR as a draft` - this skill created it as draft

Also check off any other items you can **confirm from the diff**. Be conservative -
only check items with clear evidence. Examples:
- If repo methods use `_NoTracking` correctly -> `_NoTracking`
- If migrations are squashed -> `squashed all migrations`
- If `ConfigureAwait(false)` is used -> `ConfigureAwait(false)`

Report the PR URL and the DoD summary the script prints.

---
name: implement
description: >
  Implement a Linear issue end to end: fetch the issue, resolve the correct base branch
  (main or a parent/blocking issue's branch for stacked work), create and check out the
  issue's branch, implement it with small plain commits, push, open a draft PR via the
  draft-pr skill, and finish with a summary of changes and decisions that deviate from
  or expand on the issue. Optional second argument: a Linear issue ID whose branch is
  forced as the base. Use when the user says "/implement ENG-1234" or "implement
  issue 1234".
argument-hint: "<linear-issue-id> [base-linear-issue-id]"
disable-model-invocation: true
---

# implement

Implement the Linear issue given as the first argument (e.g. `ENG-1502`) from a clean
branch to a draft PR.

The optional second argument (e.g. `ENG-1500`) is the `BASE_ISSUE`: its branch becomes
the base branch, skipping base branch inference in Step 2.

If either argument is a bare number (e.g. `1502`), take the team prefix from the user's
recent branches (`git branch -r --sort=-committerdate | grep -oiE '/[a-z]+-[0-9]+' | head`)
and uppercase it. If no first argument is given or the prefix is ambiguous, ask the user.

Keep a running **decision log** from Step 1 onward: every place where the implementation
deviates from, interprets, or expands on the issue description. It feeds the final
summary in Step 7.

## Step 1 - Gather the issue

Fetch in parallel with the Linear MCP:

- `get_issue` with `includeRelations: true` (title, description, `gitBranchName`,
  `parentId`, project, status, attachments, documents, relations)
- `list_comments` for the issue (comments often hold clarifications or plan changes)

Then fetch, also in parallel:

- the `BASE_ISSUE`, with `gitBranchName` and status, if a second argument was given
- the parent issue, if `parentId` is set
- every `blockedBy` issue, with `gitBranchName` and status
- every `relatedTo` issue in the same project, with `gitBranchName` and status
- any linked Linear documents (`get_document`) that look like a spec or plan

If the Linear MCP is unavailable, fall back to
`node ${CLAUDE_SKILL_DIR}/scripts/linear-dod.mjs get-issue <ISSUE-ID>`.

Print the issue title, status, and a two-line summary of what it asks for.

## Step 2 - Determine the base branch

Run `git fetch origin --prune` first.

**Forced base**: if a `BASE_ISSUE` was given as the second argument, its `gitBranchName`
is the base branch. Confirm the branch exists on `origin` or locally; if it does not, stop
and tell the user rather than falling back to inference. If it is already merged into
`origin/main`, still use it but note that in the decision log. Skip the rest of this step
except for printing the result.

**Inferred base**: otherwise, gather the open PRs:

```bash
gh pr list --state open --limit 100 --json number,headRefName,baseRefName,title
```

Collect candidate base branches from the issues fetched in Step 1. A candidate is a
related issue whose `gitBranchName` exists on `origin` and is **not yet merged** into
`origin/main` (`git merge-base --is-ancestor origin/<branch> origin/main` fails). Rank
them:

1. A `blockedBy` issue's branch - the strongest signal this work stacks on it.
2. The parent issue's branch.
3. A `relatedTo` issue in the same project whose branch has an open PR, or which the
   description or comments explicitly say this work builds on.

Decide:

- **No candidates**: base is `main`.
- **Exactly one rank-1 or rank-2 candidate**: use it.
- **Several candidates, or only rank-3 candidates**: pick the most likely one (prefer the
  branch at the tip of an open stack, i.e. one no other candidate's PR is based on) and
  confirm with `AskUserQuestion`, listing `main` as an option.

Record the resolved base branch and, when it is not `main`, the Linear issue ID that owns
it (the `BASE_ISSUE`). Print both.

## Step 3 - Create and check out the branch

Branch name is the issue's `gitBranchName` from Linear, verbatim.

1. Run `git status --porcelain`. If the working tree has uncommitted changes, stop and ask
   the user whether to stash them, carry them onto the new branch, or abort. Never discard
   them.
2. If the branch already exists locally or on `origin`, check it out (tracking `origin` if
   remote only) and tell the user you are continuing existing work. Review its existing
   commits against the base before writing anything new.
3. Otherwise create it from the up-to-date base:

```bash
git switch -c <gitBranchName> origin/<base>
```

Use the local base branch instead of `origin/<base>` only when the base exists locally and
is ahead of its remote.

## Step 4 - Plan

Write a short internal plan: the concrete changes, the order you will make them, and the
tests that prove them. Break it into logical units that will each become one commit.

Ask the user with `AskUserQuestion` only when the issue is genuinely ambiguous in a way
that changes the design and neither the code nor the issue resolves it. For anything
with a sensible default, choose it and add it to the decision log.

Stay inside the issue's scope. If you find an adjacent bug or needed refactor, add it to
the decision log as a follow-up instead of fixing it, unless the issue cannot be completed
without it.

## Step 5 - Implement, committing as you go

For each logical unit:

1. Make the change following the repo conventions.
2. Add or update tests for it.
3. Build the affected projects and run the relevant test projects. Respect any test
   projects the conventions say never to run.
4. Commit only once the unit builds and its tests pass.

Commit rules:

- Plain, simple, lowercase sentence describing the change, matching the repo's recent
  history, e.g. `carry the voicemail message to the bot at call start`
- No prefixes (`feat:`, `[ENG-123]`), no body unless truly needed, no co-author or agent
  trailers
- Stage files explicitly by path; never commit unrelated local changes, secrets, or
  local-only config such as `appsettings.Local.json`
- One logical change per commit; never amend or rewrite commits that came from the base

If a build or test failure cannot be resolved, stop, report the failure with its output,
and do not continue to the PR.

When all units are done, run the full build and the test projects covering every touched
project once more.

## Step 6 - Push and draft the PR

```bash
git push -u origin <gitBranchName>
```

Then invoke the `draft-pr` skill with the Skill tool, passing `BASE_ISSUE` as `args` when
the base is not `main` and no args otherwise. Follow that skill to completion, including
the Linear Definition of Done step.

## Step 7 - Summary

End with this report, and nothing after it:

```
## ENG-XXXX: <issue title>

Branch: <branch> -> <base>
PR: <url>

### Changes
- <conceptual change, one line each>

### Decisions
- <deviation, interpretation, or expansion beyond the issue, and why>

### Follow-ups
- <out-of-scope items noticed, if any>
```

`Changes` are concept level, not file lists. `Decisions` comes from the decision log and
must cover every place the result differs from or goes beyond the issue description,
including the base branch choice when it was not obvious. Write `None` under a section
with nothing to report.

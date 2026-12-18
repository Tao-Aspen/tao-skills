---
name: review
description: "Review someone's GitHub pull request from its URL. Checks out the PR head in a temporary git worktree (removed automatically once the report is printed), reviews the change against the repo's own conventions, validates that every reported problem can actually happen in production, and prints Problems, Suggestions and Nitpicks, each anchored to the exact file and line where the comment should be left on GitHub. Use when the user runs /review <github-pr-url>, or asks to review a PR, look over a pull request, or find issues in a PR and gives a github.com/.../pull/N link. Read-only: never posts comments, approves, pushes or commits."
argument-hint: <github-pr-url>
---

# PR Review

Review the pull request at: `$ARGUMENTS`

The output is a terminal report the user will turn into GitHub review comments. Its value depends on two things: every **Problem** must be real in production, and every finding must point at a line GitHub will actually let them comment on. Treat both as hard requirements, not best effort.

## Ground rules

- **Read-only.** Never post comments, submit reviews, approve, push, commit, or touch the user's current checkout. All reading, building and experimenting happens in the review worktree.
- **Do not stop to ask** unless the URL is missing or invalid. If `$ARGUMENTS` does not contain a `github.com/<owner>/<repo>/pull/<n>` URL, ask for one and stop.
- **Scope is the PR diff.** Issues in untouched code only count if the PR makes them newly reachable or worse. Severe pre-existing issues may go in a short "Pre-existing" note, never in Problems.
- **Always clean up.** Once Step 1 has created the worktree, the review must end with Step 8, even if it stops early or fails partway.

## Step 1 - Set up the worktree

Run:

```bash
bash ${CLAUDE_SKILL_DIR}/scripts/setup_worktree.sh "<pr-url>"
```

It finds a local clone of the repo (current repo, then `~/repos/<repo>`, otherwise a partial clone under `~/.claude/review-clones/`), fetches `refs/pull/<n>/head` and the base branch, creates a fresh detached worktree at `~/.claude/review-worktrees/<owner>/<repo>/pr-<n>` (replacing any previous one for the same PR), writes the PR diff (`merge-base...head`, the same diff GitHub shows) to `diff_file`, and prints JSON with `worktree`, `diff_file`, `head_sha`, `merge_base`, `pr` metadata, `body`, and a `cleanup` command that removes the worktree, the diff file and the fetched review refs.

If `head_matches_github` is false, the PR was pushed to mid-setup: re-run the script once.

From here on, **every file read, grep, build and test runs inside `worktree`**, never the user's checkout. Use absolute paths into the worktree.

Then run:

```bash
python3 ${CLAUDE_SKILL_DIR}/scripts/commentable_lines.py "<diff_file>"
```

This lists, per file, which lines GitHub allows inline comments on (RIGHT side = new file line numbers for added and context lines; LEFT side = old line numbers for deleted lines). Keep it for Step 6.

## Step 2 - Gather context (in parallel)

- **Intent:** the PR title and body from the JSON. If the body, title or head branch references a ticket (Linear `ABC-123`, `Closes #45`, Jira, etc.) and a matching tool is available (Linear MCP, `gh issue view`), read it. Note acceptance criteria.
- **Existing discussion:** `gh api repos/<owner>/<repo>/pulls/<n>/comments --paginate` and `gh pr view <url> --json reviews,comments`. You will skip findings someone already raised.
- **Repo conventions,** read from the worktree when present: `AGENTS.md`, `CLAUDE.md`, `.claude/CLAUDE.md`, `CONTRIBUTING.md`, `.agent/DOD.md`, `memory.md`, plus any nested `AGENTS.md` / `CLAUDE.md` in directories the diff touches. These define what counts as a convention violation and which commands are safe to run (for example, test suites you must never run).
- **Diff overview:** `git -C <worktree> diff --stat <merge_base> <head_sha>` and the full `diff_file`.

## Step 3 - Understand the change

Before hunting for issues, be able to explain what the PR does and why. For each changed file, read the **whole file** at head, not just the hunks. Follow the change outward: callers of changed methods, implementations of changed interfaces, DI/service registration, configuration and settings classes, schema/migrations, serialized contracts (API DTOs, queue messages, stored JSON), and tests. Use `git -C <worktree> show <merge_base>:<path>` to compare against the old version when behavior changed subtly.

For large PRs spanning several unrelated areas, you may split this step and Step 4 across parallel `general-purpose` subagents, one per area. Give each the worktree path, the file list for its area, the convention file paths, and the category list below, and ask for candidate findings with file:line and reasoning. Validation (Step 5) stays with you.

## Step 4 - Find candidate findings

Look across these categories, weighted by what the PR touches:

- **Correctness:** wrong logic, off-by-one, inverted conditions, wrong variable, missed branches, broken edge cases (empty, null, zero, max, duplicate, unicode, time zones, DST).
- **Concurrency and lifecycle:** races, shared mutable state, async void, missing awaits, deadlocks, ordering assumptions, disposal, cancellation not honored or swallowed, retries that duplicate side effects.
- **Error handling:** exceptions that escape where they should not, swallowed exceptions that hide failures, partial writes without rollback, misleading logs.
- **Data and compatibility:** migrations or schema changes that break old code during rollout, renamed or removed fields/enum values, changed API or message contracts, null handling for new columns.
- **Security and privacy:** missing auth or tenant scoping, injection, secrets or PII in logs, unvalidated input crossing a trust boundary.
- **Performance:** N+1 queries, unbounded loads, work inside hot loops, missing pagination, blocking calls on async paths.
- **Tests:** new behavior without coverage, tests that do not assert what their name claims, tests that pass for the wrong reason.
- **Design and maintainability:** duplicated logic, leaky layering, unclear naming, dead code, overcomplication.
- **Repo conventions:** anything the convention files from Step 2 require.

Classify each candidate:

- **Problem** - can cause incorrect behavior, an outage, data loss or corruption, a security or privacy issue, or a rollout break **in production**. Must survive Step 5.
- **Suggestion** - a worthwhile improvement that is not a production defect: robustness, design, test gaps, performance that is not yet a problem, clearer structure.
- **Nitpick** - naming, style, formatting, typos, minor readability, and convention violations with no runtime impact.

## Step 5 - Validate every Problem against production reality

A Problem is only reported if you can show how it happens in production. For each candidate Problem, build this trace with evidence (file:line) for every link:

1. **Entry point:** the real production trigger that reaches the code: an HTTP endpoint, webhook, scheduled job, queue/event consumer, background service, or UI action. Confirm it is wired up: routing, DI registration, middleware and auth, and that it is enabled in **production** configuration (production appsettings, env files, feature flags), not just Local/Development.
2. **Preconditions:** the inputs, data, timing or state needed, and proof they are attainable. Actively look for what would prevent them: upstream validation, model binding, type constraints, DB constraints (non-null, unique, FK), enum ranges, callers that already guard, single-threaded or scoped execution that rules out a race, retries or catches that neutralize the failure.
3. **Failure:** exactly what goes wrong (exception and where it surfaces, wrong value persisted, message lost, user-visible effect) and why nothing downstream absorbs it.
4. **Attribution:** the PR introduces it or makes it reachable. If it already happened before the PR, it is not a Problem for this review.
5. **Proof when cheap:** if a throwaway unit test, script, or build in the worktree can demonstrate it, do it. A compile error confirmed by building is proof. Follow the repo's rules about which tests and commands are safe; never run suites the conventions forbid. Never commit these experiments.

Then get an independent check. In a **single message**, launch one `general-purpose` subagent per surviving Problem so they run in parallel. Give each: the worktree path, the PR diff file path, the file:line, the claimed failure, and your trace. Instruct it to **try to refute the claim**: find a guard, an unreachable path, a wrong assumption about types, data, config or call order, or evidence it predates the PR. It must reply with `CONFIRMED`, `REFUTED`, or `UNCERTAIN`, citing file:line evidence, and must not edit anything outside scratch experiments.

- `CONFIRMED`: keep it.
- `REFUTED`: check the evidence yourself; if it holds, drop the Problem and list it under "Considered and dropped".
- `UNCERTAIN`: resolve it yourself. If you still cannot show a concrete production trigger, either drop it or downgrade it to a Suggestion phrased as a question to the author ("Can `x` be null here when ...? If so ...").

For Suggestions and Nitpicks, verify the premise only: the code really says what you claim, any API or helper you recommend really exists in this codebase or framework version, and any cited convention really appears in the repo's convention files or is consistent with surrounding code.

## Step 6 - Anchor every finding to a commentable line

GitHub only accepts inline comments on lines inside the PR's diff hunks. For each finding:

- Pick the **most specific line**: the line containing the bug, not the method signature or the top of the file, unless that is where the issue is.
- Use **RIGHT** side (new file line numbers at head) for added or unchanged context lines. Use **LEFT** side (old line numbers) only when commenting on removed code.
- Use a **range** (`path:start-end`) only when the issue genuinely spans lines; both ends must be in the same hunk.
- Confirm the line content with `sed -n '<line>p' <worktree>/<path>` (or `git show <merge_base>:<path>` for LEFT) so the number matches the code you are quoting.
- Verify all anchors in one call:

  ```bash
  python3 ${CLAUDE_SKILL_DIR}/scripts/commentable_lines.py "<diff_file>" --pr-url "<pr-url>" --check "path/to/File.cs:120" "other/file.ts:40-44" "removed/Thing.cs:88:LEFT"
  ```

  It returns `ok`, the line kinds, and a direct link to that line in the PR's Files tab.
- If the real problem lives outside the diff (for example, a caller that the change breaks), anchor the comment on the changed line that causes it and name the other location in the comment body. If nothing in the diff fits, put it under "General comments" instead of inventing an anchor.

Drop or merge any finding that duplicates an existing review comment. If an existing comment is unresolved and you have materially new evidence, keep it and note "Also raised by <reviewer>".

## Step 7 - Report

Print the report to the terminal in this structure. Paths are repo-relative, exactly as GitHub shows them. Number findings so the user can refer to them (P1, S1, N1).

```
================================================================
PR #<n>: <title>
<url>
<head-branch> -> <base-branch>   head <sha7>   <files> files, +<additions>/-<deletions>
================================================================

Summary: <2-4 sentences: what the PR does, how well it does it, and whether anything should block merge.>

## Problems (<count>)

### P1. <short title>
- Comment on: `<path>` line <line> (<RIGHT|LEFT>)   <link>
- Code: `<exact line content>`
- What goes wrong: <concise explanation>
- How it happens in production: <entry point> -> <path through the code> -> <failure>, with why the preconditions are reachable
- Validation: <guards ruled out, config checked, proof run>; verifier: CONFIRMED
- Fix: <concrete suggestion, short code snippet if it helps>
- Comment to leave:
  > <ready-to-paste comment written to the PR author>

## Suggestions (<count>)

### S1. <short title>
- Comment on: `<path>` line <line> (<side>)   <link>
- Code: `<exact line content>`
- Why: <reasoning>
- Comment to leave:
  > <ready-to-paste comment>

## Nitpicks (<count>)

- N1. `<path>` line <line> (<side>) <link>
  > <ready-to-paste comment, prefixed with "nit:">

## General comments
- <findings that cannot be anchored to a diff line, with ready-to-paste text>

## Considered and dropped
- <candidate problem> - <one line on why it cannot happen in production, citing the guard or file:line>

## Already raised by others
- <finding> - <reviewer>
================================================================
```

Omit empty sections except Problems, Suggestions and Nitpicks (write "None" there). Order findings within each section by importance.

Write comment text the way a sharp, friendly senior engineer would: direct, specific, short, addressed to the author, explaining the consequence rather than just the rule, and phrased as a question when you are inferring intent.

## Step 8 - Remove the worktree

After the report is printed and every subagent has returned, run the `cleanup` command from the Step 1 JSON:

```bash
bash ${CLAUDE_SKILL_DIR}/scripts/cleanup_worktree.sh "<pr-url>"
```

It force-removes the worktree (discarding any scratch experiments), deletes the diff file and the `refs/review/pr-<n>/*` refs, and prunes empty review directories. Do not mention it in the report. For follow-up questions that need the code, re-run Step 1 to recreate the worktree at the latest head, then run Step 8 again when done.

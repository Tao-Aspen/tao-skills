#!/usr/bin/env node
import { readFileSync } from "node:fs";
import { join } from "node:path";

const DOD_TEMPLATE_ID = "0b86b45c-4e25-4112-a43f-2004f17d48a5";

function getLinearApiKey() {
  if (process.env.LINEAR_API_KEY) return process.env.LINEAR_API_KEY;
  const credsPath = join(
    process.env.HOME || "~",
    ".pi/agent/extensions/linear/credentials.json"
  );
  try {
    const creds = JSON.parse(readFileSync(credsPath, "utf8"));
    const workspaces = creds.workspaces ?? {};
    const first = Object.values(workspaces)[0];
    if (first?.apiKey) return first.apiKey;
  } catch {}
  throw new Error(
    "No Linear API key found. Set the LINEAR_API_KEY env var or configure ~/.pi/agent/extensions/linear/credentials.json"
  );
}

async function linearGql(query, variables) {
  const res = await fetch("https://api.linear.app/graphql", {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      Authorization: getLinearApiKey(),
    },
    body: JSON.stringify({ query, variables }),
  });
  const json = await res.json();
  if (json.errors?.length) {
    throw new Error(
      `Linear API error: ${json.errors.map((e) => e.message).join(", ")}`
    );
  }
  return json.data;
}

function extractText(node) {
  if (node.text) return node.text;
  return (node.content ?? []).map(extractText).join("");
}

function textNodeToMarkdown(node) {
  let text = node.text ?? "";
  const marks = node.marks ?? [];
  if (marks.some((m) => m.type === "code")) text = `\`${text}\``;
  if (marks.some((m) => m.type === "strong")) text = `**${text}**`;
  if (marks.some((m) => m.type === "em")) text = `_${text}_`;
  return text;
}

function dodToMarkdown(node, depth = 0) {
  switch (node.type) {
    case "doc":
      return (node.content ?? []).map((n) => dodToMarkdown(n, depth)).join("\n");
    case "horizontal_rule":
      return "---\n";
    case "heading": {
      const level = node.attrs?.level ?? 3;
      const text = (node.content ?? []).map(textNodeToMarkdown).join("");
      return `${"#".repeat(level)} ${text}\n`;
    }
    case "paragraph": {
      const text = (node.content ?? []).map(textNodeToMarkdown).join("");
      return text ? `${text}\n` : "\n";
    }
    case "collapsible_section":
      return (node.content ?? []).map((n) => dodToMarkdown(n, depth)).join("");
    case "collapsible_heading": {
      const text = extractText(node).trim();
      return text ? `**${text}**\n` : "";
    }
    case "todo_list":
      return (node.content ?? []).map((n) => dodToMarkdown(n, depth + 1)).join("");
    case "todo_item": {
      const checked = node.attrs?.done ? "x" : " ";
      const indent = "  ".repeat(Math.max(0, depth - 1));
      const paragraphs = (node.content ?? []).filter((n) => n.type !== "todo_list");
      const nested = (node.content ?? []).filter((n) => n.type === "todo_list");
      const text = paragraphs
        .map((p) => (p.content ?? []).map(textNodeToMarkdown).join(""))
        .join("")
        .trim();
      return `${indent}- [${checked}] ${text}\n${nested.map((n) => dodToMarkdown(n, depth + 1)).join("")}`;
    }
    case "bullet_list":
      return (node.content ?? []).map((n) => dodToMarkdown(n, depth)).join("");
    case "list_item":
      return `- ${extractText(node).trim()}\n`;
    default:
      return (node.content ?? []).map((n) => dodToMarkdown(n, depth)).join("");
  }
}

function getSectionHeading(section) {
  const heading = section.content?.find(
    (n) => n.type === "collapsible_heading"
  );
  return heading ? extractText(heading).trim() : "";
}

function checkAllItems(node) {
  if (node.type === "todo_item" && node.attrs) {
    node.attrs.done = true;
  }
  for (const child of node.content ?? []) {
    checkAllItems(child);
  }
}

function checkOffItems(node, patterns) {
  if (node.type === "todo_item" && node.attrs && node.attrs.done === false) {
    const text = extractText(node).toLowerCase();
    if (patterns.some((p) => text.includes(p.toLowerCase()))) {
      node.attrs.done = true;
    }
  }
  for (const child of node.content ?? []) {
    checkOffItems(child, patterns);
  }
}

function findOptionalBoundary(content) {
  return content.findIndex(
    (n) =>
      n.type === "heading" &&
      extractText(n).toLowerCase().includes("specific") &&
      extractText(n).toLowerCase().includes("optional")
  );
}

async function getIssue(issueId) {
  const data = await linearGql(
    `query($id: String!) { issue(id: $id) { id identifier title description } }`,
    { id: issueId }
  );
  if (!data.issue) throw new Error(`Issue ${issueId} not found.`);
  return data.issue;
}

async function applyDod({ issueId, sectionsToKeep, itemsToCheck }) {
  const tmplData = await linearGql(
    `{ template(id: "${DOD_TEMPLATE_ID}") { templateData } }`
  );
  const templateData = JSON.parse(tmplData.template.templateData);
  const dodDoc = structuredClone(templateData.descriptionData);

  if (!dodDoc?.content?.length) {
    throw new Error("DOD template has no content.");
  }

  const boundary = findOptionalBoundary(dodDoc.content);
  if (boundary !== -1) {
    const keepLower = sectionsToKeep.map((s) => s.toLowerCase());
    dodDoc.content = dodDoc.content.filter((node, i) => {
      if (i < boundary) return true;
      if (i === boundary) return keepLower.length > 0;
      if (node.type === "collapsible_section") {
        const heading = getSectionHeading(node).toLowerCase();
        return keepLower.some(
          (k) => heading.includes(k) || k.includes(heading)
        );
      }
      return keepLower.length > 0;
    });
  }

  checkAllItems(dodDoc);
  if (itemsToCheck.length > 0) {
    checkOffItems(dodDoc, itemsToCheck);
  }

  const issueData = await linearGql(
    `query($id: String!) { issue(id: $id) { id description } }`,
    { id: issueId }
  );
  const issue = issueData.issue;
  if (!issue) throw new Error(`Issue ${issueId} not found.`);

  const dodMarkdown = dodToMarkdown(dodDoc);
  const existingDescription = issue.description ?? "";
  const updatedDescription = existingDescription
    ? `${existingDescription}\n\n---\n\n${dodMarkdown}`
    : dodMarkdown;

  await linearGql(
    `mutation($id: String!, $description: String!) {
      issueUpdate(id: $id, input: { description: $description }) {
        success
      }
    }`,
    { id: issue.id, description: updatedDescription }
  );

  const keptSections =
    sectionsToKeep.length > 0
      ? sectionsToKeep.join(", ")
      : "none (required sections only)";
  return `DOD added to ${issueId}.\n- Optional sections kept: ${keptSections}\n- Items checked off: ${itemsToCheck.length} pattern(s) applied`;
}

function readStdin() {
  return new Promise((resolve) => {
    let data = "";
    if (process.stdin.isTTY) return resolve("");
    process.stdin.setEncoding("utf8");
    process.stdin.on("data", (c) => (data += c));
    process.stdin.on("end", () => resolve(data));
  });
}

async function main() {
  const cmd = process.argv[2];

  if (cmd === "get-issue") {
    const issueId = process.argv[3];
    if (!issueId) throw new Error("Usage: linear-dod.mjs get-issue <issueId>");
    const issue = await getIssue(issueId);
    console.log(JSON.stringify(issue, null, 2));
    return;
  }

  if (cmd === "dod") {
    const raw = (await readStdin()).trim();
    if (!raw) {
      throw new Error(
        'Pipe a JSON payload on stdin: {"issueId":"PRO-1234","sectionsToKeep":[],"itemsToCheck":[]}'
      );
    }
    const payload = JSON.parse(raw);
    const args = {
      issueId: payload.issueId,
      sectionsToKeep: payload.sectionsToKeep ?? [],
      itemsToCheck: payload.itemsToCheck ?? [],
    };
    if (!args.issueId) throw new Error("payload.issueId is required");
    const summary = await applyDod(args);
    console.log(summary);
    return;
  }

  console.error(
    [
      "Usage:",
      "  linear-dod.mjs get-issue <issueId>",
      "  echo '<json>' | linear-dod.mjs dod",
      "",
      'dod JSON payload: {"issueId":"PRO-1234","sectionsToKeep":["Frontend Changes"],"itemsToCheck":["human-friendly PR name"]}',
    ].join("\n")
  );
  process.exit(1);
}

main().catch((err) => {
  console.error(`Error: ${err.message}`);
  process.exit(1);
});

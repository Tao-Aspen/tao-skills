import argparse
import hashlib
import json
import re
import sys

HUNK_HEADER = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")


def strip_prefix(path):
    if path == "/dev/null":
        return None
    if path.startswith(("a/", "b/")):
        return path[2:]
    return path


def parse_diff(text):
    files = {}
    current = None
    old_path = None
    old_line = new_line = old_left = new_left = 0

    for raw in text.splitlines():
        in_hunk = current is not None and (old_left > 0 or new_left > 0)

        if in_hunk and raw[:1] in (" ", "+", "-", ""):
            marker = raw[:1] or " "
            if marker == " ":
                current["right"][new_line] = "context"
                current["left"][old_line] = "context"
                old_line += 1
                new_line += 1
                old_left -= 1
                new_left -= 1
            elif marker == "+":
                current["right"][new_line] = "added"
                new_line += 1
                new_left -= 1
            else:
                current["left"][old_line] = "deleted"
                old_line += 1
                old_left -= 1
            continue

        if raw.startswith("\\"):
            continue
        if raw.startswith("diff --git "):
            current = None
            old_path = None
            continue
        if raw.startswith("--- "):
            old_path = strip_prefix(raw[4:])
            continue
        if raw.startswith("+++ "):
            new_path = strip_prefix(raw[4:])
            path = new_path or old_path
            status = "deleted" if new_path is None else "added" if old_path is None else "modified"
            if old_path and new_path and old_path != new_path:
                status = "renamed"
            current = files.setdefault(path, {"path": path, "old_path": old_path, "status": status, "right": {}, "left": {}})
            continue

        match = HUNK_HEADER.match(raw)
        if match and current is not None:
            old_line = int(match.group(1))
            old_left = int(match.group(2) or 1)
            new_line = int(match.group(3))
            new_left = int(match.group(4) or 1)

    return files


def to_ranges(lines):
    ranges = []
    for line in sorted(lines):
        if ranges and line == ranges[-1][1] + 1:
            ranges[-1][1] = line
        else:
            ranges.append([line, line])
    return ", ".join(f"{a}" if a == b else f"{a}-{b}" for a, b in ranges) or "-"


def anchor_link(pr_url, path, side, start, end):
    digest = hashlib.sha256(path.encode()).hexdigest()
    letter = "R" if side == "RIGHT" else "L"
    suffix = f"{letter}{start}" if start == end else f"{letter}{start}-{letter}{end}"
    return f"{pr_url}/files#diff-{digest}{suffix}"


def check(files, spec, pr_url):
    side = "RIGHT"
    location = spec
    if spec.upper().endswith((":LEFT", ":RIGHT")):
        location, side = spec.rsplit(":", 1)
        side = side.upper()
    path, _, line_part = location.rpartition(":")
    start_text, _, end_text = line_part.partition("-")
    start = int(start_text)
    end = int(end_text or start_text)

    result = {"spec": spec, "path": path, "side": side, "start_line": start, "line": end}
    entry = files.get(path)
    if entry is None:
        result.update(ok=False, reason="file is not part of the PR diff")
        return result

    lines = entry["right" if side == "RIGHT" else "left"]
    missing = [n for n in range(start, end + 1) if n not in lines]
    if missing:
        result.update(ok=False, reason=f"lines not inside a diff hunk on the {side} side: {to_ranges(missing)}")
        return result

    result.update(ok=True, kinds=sorted({lines[n] for n in range(start, end + 1)}))
    if pr_url:
        result["link"] = anchor_link(pr_url.rstrip("/"), path, side, start, end)
    return result


def main():
    parser = argparse.ArgumentParser(description="List or verify GitHub-commentable lines in a PR diff.")
    parser.add_argument("diff_file")
    parser.add_argument("--pr-url")
    parser.add_argument("--check", nargs="+", metavar="PATH:LINE[-END][:LEFT|:RIGHT]")
    args = parser.parse_args()

    with open(args.diff_file, encoding="utf-8", errors="replace") as handle:
        files = parse_diff(handle.read())

    if args.check:
        results = [check(files, spec, args.pr_url) for spec in args.check]
        json.dump(results, sys.stdout, indent=2)
        print()
        sys.exit(0 if all(r["ok"] for r in results) else 1)

    for entry in files.values():
        added = [n for n, kind in entry["right"].items() if kind == "added"]
        deleted = [n for n, kind in entry["left"].items() if kind == "deleted"]
        rename = f" (from {entry['old_path']})" if entry["status"] == "renamed" else ""
        print(f"{entry['path']} [{entry['status']}]{rename}")
        print(f"  RIGHT commentable: {to_ranges(entry['right'])}")
        print(f"  RIGHT added:       {to_ranges(added)}")
        print(f"  LEFT deleted:      {to_ranges(deleted)}")


if __name__ == "__main__":
    main()

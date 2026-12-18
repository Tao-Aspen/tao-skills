#!/usr/bin/env bash
#
# reconcile-migration-merge.sh — thin wrapper.
#
# The canonical implementation lives next to this file in merge-and-reapply-migration.sh.
# It performs the EF migration reconciliation entirely through the built-in
# `dotnet ef` tooling (remove → merge → re-add a single migration) and never
# hand-writes SQL, migration files, or the ModelSnapshot.
#
# This wrapper is kept so the ef-migration-merge skill has a stable entry point;
# all arguments are forwarded unchanged.
#
# Usage (see the target script for full options):
#   reconcile-migration-merge.sh [<parent-ref>] [--name <Name>] [--no-commit] [--dry-run] [--yes]

set -euo pipefail

REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || true)"
[ -n "$REPO_ROOT" ] || { printf '%s\n' "Not inside a git repository." >&2; exit 1; }

TARGET="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/merge-and-reapply-migration.sh"
[ -f "$TARGET" ] || { printf '%s\n' "Missing $TARGET" >&2; exit 1; }

exec bash "$TARGET" "$@"

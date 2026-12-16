#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(git rev-parse --show-toplevel)"
cd "$REPO_ROOT"

STAGED_SWIFT=$(git diff --cached --name-only --diff-filter=ACMR -- 'Wisimi/**/*.swift' 'WisimiTests/**/*.swift' 'Packages/WisimiCore/Sources/**/*.swift' 'Packages/WisimiCore/Tests/**/*.swift' 'Wisimi/*.swift' 'WisimiTests/*.swift' 2>/dev/null || true)
STAGED_PY=$(git diff --cached --name-only --diff-filter=ACMR -- 'scripts/*.py' 2>/dev/null || true)
STAGED_WORKFLOWS=$(git diff --cached --name-only --diff-filter=ACMR -- '.github/workflows/*.yml' 2>/dev/null || true)

if [ -z "$STAGED_SWIFT" ] && [ -z "$STAGED_PY" ] && [ -z "$STAGED_WORKFLOWS" ]; then
  exit 0
fi

if [ -n "$STAGED_SWIFT" ]; then
  if ! command -v swiftformat >/dev/null 2>&1 || ! command -v swiftlint >/dev/null 2>&1; then
    echo "Missing swiftformat or swiftlint. Run: brew install swiftlint swiftformat" >&2
    exit 1
  fi

  FILES=()
  while IFS= read -r file; do
    [ -n "$file" ] && FILES+=("$file")
  done <<< "$STAGED_SWIFT"

  swiftformat "${FILES[@]}" --lint
  swiftlint lint --strict --quiet -- "${FILES[@]}"
  python3 scripts/check-diff-guardrails.py --staged
fi

if [ -n "$STAGED_PY" ] || [ -n "$STAGED_WORKFLOWS" ]; then
  python3 -m unittest discover -s scripts -p "test_*.py"
fi

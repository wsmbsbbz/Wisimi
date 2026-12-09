#!/usr/bin/env bash
set -euo pipefail

if [ "${SKIP_PRE_PUSH:-0}" = "1" ]; then
  echo "Skipping pre-push checks (SKIP_PRE_PUSH=1)."
  exit 0
fi

REPO_ROOT="$(git rev-parse --show-toplevel)"
cd "$REPO_ROOT"

make lint
make test

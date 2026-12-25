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

if [ "${PRE_PUSH_APP_TESTS:-auto}" = "0" ]; then
  echo "Skipping local Wisimi.app coverage checks (PRE_PUSH_APP_TESTS=0)."
  exit 0
fi

APP_TEST_PATH_REGEX='^(Wisimi/|WisimiTests/|Wisimi\.xcodeproj/|Packages/WisimiCore/|scripts/check-coverage\.py$|scripts/run-app-tests\.py$|Makefile$)'
ZERO_SHA="0000000000000000000000000000000000000000"

should_run_app_tests=0
if [ "${PRE_PUSH_APP_TESTS:-auto}" = "1" ]; then
  should_run_app_tests=1
else
  saw_ref=0
  saw_non_delete=0
  if [ ! -t 0 ]; then
    while read -r _local_ref local_sha _remote_ref remote_sha; do
      [ -z "${local_sha:-}" ] && continue
      saw_ref=1
      if [ "$local_sha" = "$ZERO_SHA" ]; then
        continue
      fi
      saw_non_delete=1
      if [ "$remote_sha" = "$ZERO_SHA" ]; then
        if git rev-parse --verify origin/main >/dev/null 2>&1; then
          changed="$(git diff --name-only "origin/main...${local_sha}")" || { should_run_app_tests=1; break; }
        else
          should_run_app_tests=1
          break
        fi
      else
        changed="$(git diff --name-only "${remote_sha}..${local_sha}")" || { should_run_app_tests=1; break; }
      fi
      if printf '%s\n' "$changed" | grep -E "$APP_TEST_PATH_REGEX" >/dev/null; then
        should_run_app_tests=1
        break
      fi
    done
  fi
  if [ "$saw_ref" -eq 0 ] && git rev-parse --verify origin/main >/dev/null 2>&1; then
    changed="$(git diff --name-only origin/main...HEAD)" || should_run_app_tests=1
    if [ "$should_run_app_tests" -eq 0 ] && printf '%s\n' "$changed" | grep -E "$APP_TEST_PATH_REGEX" >/dev/null; then
      should_run_app_tests=1
    fi
  elif [ "$saw_ref" -eq 1 ] && [ "$saw_non_delete" -eq 0 ]; then
    should_run_app_tests=0
  fi
fi

if [ "$should_run_app_tests" -eq 1 ]; then
  echo "Running local Wisimi.app tests and REQUIRED_APP_MODULES coverage gate..."
  make test-app-local
fi

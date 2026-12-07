#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HOOK_PATH="$REPO_ROOT/.git/hooks/pre-commit"

cat <<'HOOK' > "$HOOK_PATH"
#!/usr/bin/env bash
set -euo pipefail

STAGED_SWIFT=$(git diff --cached --name-only --diff-filter=ACMR -- 'Wisimi/**/*.swift' 'WisimiTests/**/*.swift' 'Packages/WisimiCore/Sources/**/*.swift' 'Packages/WisimiCore/Tests/**/*.swift' 'Wisimi/*.swift' 'WisimiTests/*.swift' 2>/dev/null || true)
if [ -z "$STAGED_SWIFT" ]; then
  exit 0
fi

if ! command -v swiftformat >/dev/null 2>&1 || ! command -v swiftlint >/dev/null 2>&1; then
  echo "Missing swiftformat or swiftlint. Run: brew install swiftlint swiftformat" >&2
  exit 1
fi

FILES=()
while IFS= read -r file; do
  [ -n "$file" ] && FILES+=("$file")
done <<< "$STAGED_SWIFT"

swiftformat "${FILES[@]}" --lint
swiftlint lint --quiet -- "${FILES[@]}"
python3 scripts/check-diff-guardrails.py --staged
HOOK

chmod +x "$HOOK_PATH"
echo "Installed pre-commit hook at $HOOK_PATH"

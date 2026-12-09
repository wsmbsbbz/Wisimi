#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HOOKS_DIR="$REPO_ROOT/.git/hooks"

for cmd in swiftlint swiftformat python3; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Missing required tool: $cmd" >&2
    echo "Install missing tools (e.g. brew install swiftlint swiftformat) and retry." >&2
    exit 1
  fi
done

chmod +x "$REPO_ROOT/scripts/hooks/pre-commit.sh" "$REPO_ROOT/scripts/hooks/pre-push.sh"

install_wrapper() {
  local name="$1"
  local target="$HOOKS_DIR/$name"
  cat <<HOOK > "$target"
#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT="\$(git rev-parse --show-toplevel)"
exec "\$REPO_ROOT/scripts/hooks/$name.sh" "\$@"
HOOK
  chmod +x "$target"
  echo "Installed $name hook at $target"
}

install_wrapper "pre-commit"
install_wrapper "pre-push"

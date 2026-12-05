#!/usr/bin/env bash
# A package whose lib/ changed since BASE says so in its CHANGELOG.md.
#   tool/changelog_gate.sh [BASE]     # default: where this branch left main
set -euo pipefail
cd "$(dirname "$0")/.."
base=${1:-$(git merge-base HEAD origin/main 2>/dev/null || echo HEAD)}
changed=$( { git diff --name-only "$base"; git ls-files --others --exclude-standard; } | sort -u)
for changelog in packages/*/CHANGELOG.md; do
  pkg=$(dirname "$changelog")
  if grep -q "^$pkg/lib/" <<<"$changed" && ! grep -qx "$changelog" <<<"$changed"; then
    echo "$pkg/lib changed but $changelog did not" >&2
    exit 1
  fi
done

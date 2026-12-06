#!/usr/bin/env bash
# A package whose lib/ changed since BASE says so in its CHANGELOG.md, and the
# newest section of every changelog is well-formed.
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
  # The newest section is well-formed: a blank line before each heading, no
  # entry above the first subsection.
  awk -v f="$changelog" '
    NR > 1 && /^##? [0-9]+\./ { exit }
    NR > 1 && /^#/ && prev != "" { print f ":" NR ": no blank line before the heading"; bad = 1 }
    /^### / { sections = 1 }
    /^- / && !sections && !loose { loose = NR }
    { prev = $0 }
    END { if (sections && loose) { print f ":" loose ": entry above the section headings"; bad = 1 } exit bad }
  ' "$changelog" >&2
done

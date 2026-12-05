#!/usr/bin/env bash
# Every gate CI runs, locally. A change is done when this exits 0.
#   tool/check.sh                      # all packages
#   tool/check.sh datum_sqlite         # some packages, plus the repo-wide gates
#   BASE=origin/main tool/check.sh     # ref the changelog gate compares against
set -euo pipefail
cd "$(dirname "$0")/.."
all=(datum datum_test datum_sqlite datum_hive datum_generator datum_docs)
pkgs=("$@")
if [ $# -eq 0 ]; then pkgs=("${all[@]}"); fi

for p in "${pkgs[@]}"; do
  echo "== $p: analyze, test"
  case $p in
    datum) scope="lib test benchmark" ;;                              # the example app is a separate package
    datum_docs) scope="lib test tool/snippet_check.dart tool/snippet_scaffold.dart" ;; # tool/.snippets_gen is generated
    *) scope="" ;;
  esac
  # shellcheck disable=SC2086
  (cd "packages/$p" && dart analyze --fatal-infos --fatal-warnings $scope && dart test)
done

# The site build fails on a server-only import in client code and on a page that does not render.
if [[ " ${pkgs[*]} " == *" datum_docs "* ]] && command -v jaspr >/dev/null; then
  echo "== datum_docs: build"
  port=$((20000 + RANDOM % 20000))
  (cd packages/datum_docs && jaspr build --port "$port" >/dev/null)
  # A dart wrapper (puro, fvm) can leave the generation server running.
  lsof -ti "tcp:$port" 2>/dev/null | xargs kill 2>/dev/null || true
fi

echo "== cognitive complexity"
tool/complexity.sh

echo "== changelog"
tool/changelog_gate.sh ${BASE:+"$BASE"}

# Duplication may not grow: ceilings are today's share of duplicated lines.
if command -v deslop >/dev/null; then
  echo "== duplication"
  for entry in datum:11.5 datum_test:6.1 datum_hive:48.7 datum_sqlite:4.2 datum_generator:10.6; do
    out=$(mktemp -d)
    deslop "packages/${entry%%:*}/lib" --fail-over "${entry##*:}" --no-incremental --nohtml --nojson --output "$out/report" >/dev/null 2>&1 ||
      { echo "duplication in packages/${entry%%:*}/lib rose above ${entry##*:}%: run deslop packages/${entry%%:*}/lib" >&2; exit 1; }
    rm -rf "$out"
  done
fi
echo "all gates passed"

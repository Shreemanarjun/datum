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

coverage=$(mktemp -d)
for p in "${pkgs[@]}"; do
  echo "== $p: analyze, test"
  case $p in
    datum) scope="lib test benchmark" ;;                              # the example app is a separate package
    datum_docs) scope="lib test tool/snippet_check.dart tool/snippet_scaffold.dart" ;; # tool/.snippets_gen is generated
    *) scope="" ;;
  esac
  # The engine's lines are counted over its own tests and the kit's.
  case $p in
    datum | datum_test) measure="--coverage-path=$coverage/$p.lcov --coverage-package=^datum\$" ;;
    *) measure="" ;;
  esac
  # shellcheck disable=SC2086
  (cd "packages/$p" && dart analyze --fatal-infos --fatal-warnings $scope && dart test $measure)
  # CI checks the format of datum's hand-written sources.
  if [ "$p" = datum ]; then
    # shellcheck disable=SC2046
    (cd packages/datum && dart format --output=none --set-exit-if-changed $(find lib test benchmark -name '*.dart' ! -name '*.g.dart') >/dev/null) ||
      { echo "packages/datum is not formatted: run dart format there" >&2; exit 1; }
  fi
done

if [ -f "$coverage/datum.lcov" ] && [ -f "$coverage/datum_test.lcov" ]; then
  echo "== coverage"
  tool/coverage_gate.sh "$coverage"/*.lcov
fi
rm -rf "${coverage:?}"

# The site build fails on a server-only import in client code and on a page that does not render.
if [[ " ${pkgs[*]} " == *" datum_docs "* ]] && command -v jaspr >/dev/null; then
  echo "== datum_docs: build"
  port=$((20000 + RANDOM % 20000))
  build() { (cd packages/datum_docs && jaspr build --port "$port" >/dev/null); }
  # A file deleted from a dependency breaks an incremental build: build clean.
  build || { rm -rf packages/datum_docs/.dart_tool/build && build; }
  # A dart wrapper (puro, fvm) can leave the generation server running.
  lsof -ti "tcp:$port" 2>/dev/null | xargs kill 2>/dev/null || true
fi

echo "== cognitive complexity"
tool/complexity.sh

echo "== changelog"
tool/changelog_gate.sh ${BASE:+"$BASE"}

# Duplication may not grow: ceilings are today's share of duplicated lines.
# datum_sqlite: the worker-isolate adapter is one forward per LocalAdapter method.
if command -v deslop >/dev/null; then
  echo "== duplication"
  for entry in datum:11.5 datum_test:6.1 datum_hive:46.6 datum_sqlite:10.1 datum_generator:10.6; do
    out=$(mktemp -d)
    deslop "packages/${entry%%:*}/lib" --fail-over "${entry##*:}" --no-incremental --nohtml --nojson --output "$out/report" >/dev/null 2>&1 ||
      { echo "duplication in packages/${entry%%:*}/lib rose above ${entry##*:}%: run deslop packages/${entry%%:*}/lib" >&2; exit 1; }
    rm -rf "$out"
  done
fi
echo "all gates passed"

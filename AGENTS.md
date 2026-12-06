# Datum

`tool/check.sh` runs every gate CI runs: analysis, tests, complexity, changelog, duplication, docs build. A change is done when it exits 0. `tool/check.sh <package>` checks one package.

Behaviour every store must share is tested once, in the `datum_test` conformance kit, not per adapter.

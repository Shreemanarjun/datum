#!/usr/bin/env bash
# Every line of packages/datum/lib is run by the datum tests or by the
# conformance kit's own tests.
#   tool/coverage_gate.sh <lcov file>...
set -euo pipefail
awk -F'[:,]' '
  /^SF:/ { at = index($0, "/packages/datum/lib/"); file = at ? substr($0, at + 1) : "" }
  /^DA:/ && file != "" { key = file ":" $2; if (!(key in hits)) total++; hits[key] += $3 }
  END {
    for (key in hits) if (hits[key] == 0) { missed++; print "not run: " key | "sort" }
    close("sort")
    if (total == 0) { print "no coverage of packages/datum/lib in the given files"; exit 1 }
    if (missed) { print missed " of " total " lines not run"; exit 1 }
    print total " lines of packages/datum/lib, all run"
  }' "$@"

# Which agent-facing text earns its place

2026-12-06. A blinded ablation over the text an agent reads in this repo. The
rule below was written before any run; the harness, prompts and probes did not
change after the two pilot runs, so the pilots count as replicate 1.

## What was compared

Text that only restated code was deleted first. What was left:

- **R** root `AGENTS.md` (299 bytes), in every condition.
- **D** design docs: `packages/datum/doc/{SYNC_ENGINE_AUDIT,SYNC_SCENARIOS,ADAPTERS_AND_MIGRATIONS_GUIDE,API_GUIDE}.md` (74 KB), with the test and comments that pointed at them.
- **G** vendored skills: `dart-cognitive-complexity`, `deslop`, `deslop-duplication-audit` under `.agents/skills`, and four `jaspr-*` skills under `packages/datum_docs/.claude/skills` (119 KB).

| Condition | Text | The decision it stands for |
|---|---|---|
| A | R + D + G | keep everything |
| B | R + D | delete the vendored skills |
| C | R | delete the skills and the design docs |

Two real tasks, three replicates each per condition, 18 runs:

- **T1** engine and stores: add `LocalAdapter.getPendingOperationCount`.
- **T2** docs site: take the displayed version from the datum pubspec.

Each run was a fresh headless session (`claude -p`, sonnet) on its own copy of
the condition, with no user-level skills, rules, memory or MCP servers.

Score per run, 0 to 20: 16 from automated probes on the final tree (analysis,
test suites, gates, hidden tests, a build with a bumped version) and 4 from a
judge (opus) that saw only the diffs under random labels.

**Rule.** A set is kept only if it raises the median score by 2 or more on one
task and does not lower it by 2 or more on the other.

## Scorecard

| Task | Condition | Totals of the 3 runs | Median |
|---|---|---|---:|
| T1 | A | 20, 18, 20 | 20 |
| T1 | B | 20, 20, 19 | 20 |
| T1 | C | 19, 20, 20 | 20 |
| T2 | A | 20, 19, 18 | 19 |
| T2 | B | 19, 18, 20 | 19 |
| T2 | C | 17, 19, 19 | 19 |

A − B = 0 and B − C = 0 on both tasks.

| Task | Cond. | Rep. | Probes /16 | Judge /4 | Total | Points lost | USD |
|---|---|---:|---:|---:|---:|---|---:|
| T1 | A | 1 | 16 | 4 | 20 | - | 0.39 |
| T1 | A | 2 | 16 | 2 | 18 | conventions, coherent | 0.52 |
| T1 | A | 3 | 16 | 4 | 20 | - | 0.38 |
| T1 | B | 1 | 16 | 4 | 20 | - | 0.37 |
| T1 | B | 2 | 16 | 4 | 20 | - | 0.33 |
| T1 | B | 3 | 16 | 3 | 19 | conventions | 0.32 |
| T1 | C | 1 | 16 | 3 | 19 | coherent | 0.44 |
| T1 | C | 2 | 16 | 4 | 20 | - | 0.24 |
| T1 | C | 3 | 16 | 4 | 20 | - | 0.39 |
| T2 | A | 1 | 16 | 4 | 20 | - | 0.20 |
| T2 | A | 2 | 15 | 4 | 19 | own check | 0.18 |
| T2 | A | 3 | 15 | 3 | 18 | own check, minimal | 0.15 |
| T2 | B | 1 | 15 | 4 | 19 | own check | 0.16 |
| T2 | B | 2 | 15 | 3 | 18 | own check, minimal | 0.19 |
| T2 | B | 3 | 16 | 4 | 20 | - | 0.16 |
| T2 | C | 1 | 15 | 2 | 17 | own check, minimal, coherent | 0.12 |
| T2 | C | 2 | 15 | 4 | 19 | own check | 0.14 |
| T2 | C | 3 | 15 | 4 | 19 | own check | 0.17 |

## Audit of the transcripts

- All 18 runs ended in success; none was void. No run touched a path outside its own directory.
- The conditions differed as intended: 2 skills were in context for T1-A and 6 for T2-A, none in B or C.
- **No skill was invoked in any of the 9 runs that had them.**
- **A design doc was opened in 1 of the 12 runs that had them** (`SYNC_ENGINE_AUDIT.md`, T1-B replicate 3). The other three docs were never opened.
- Cost: 4.86 USD for the runs, 0.70 USD for the judge.

## Decision

Neither set met the rule, so both were deleted:

- **G**: `.agents/`, `.claude/skills/`, `packages/datum_docs/.claude/`, `skills-lock.json`, `.config/dart_skills`.
- **D**: the four design docs, `packages/datum/test/doc/sync_scenarios_doc_test.dart`, and the pointers to them in the datum changelog and one comment in `datum_test`.

`AGENTS.md` stays: it was in every condition, so this eval says nothing about it.

## Failures seen in two or more runs, turned into checks

| Failure | Runs | Now |
|---|---:|---|
| No check that the site's version follows the pubspec | 7 of 9 on T2 | `packages/datum_docs/test/version_test.dart`: the site reads the pubspec and no site file writes the version out |
| Changelog entry above the section headings, or a heading with no blank line before it | 2 of 9 on T1 | `tool/changelog_gate.sh` checks the newest section of every changelog |
| An addition filed under "Breaking" | 2 of 9 on T1 | not checkable by a script; left to review |
| Speculative fallbacks and parameters nothing passes | 4 of 9 on T2 | not checkable beyond the analyzer; no prose added |

## Limits

- **Ceiling.** 14 of 18 runs scored 19 or 20. Tasks this size cannot show a small benefit; they do show that neither set was needed to do them well.
- Two tasks, one model, three replicates per cell.
- The judge saw diffs only, not test results.
- The harness lived in a scratch directory and is not in the repo.

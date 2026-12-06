## 2.0.0

- The heap check measures the engine only: `LocalSyncServer` kept the answer to every keyed write, and now keeps the last 256. The check has two minutes on a slow disk.
- Migration conformance queues a hard delete by name: the engine's default delete is now a tombstone.
- The event-loop budgets of the resource suite scale with how fast the machine decodes a 2,000-operation queue: a slower CI runner no longer fails them by its own slowness.
- `PagedInMemoryRemoteAdapter`, and `runRemoteAdapterConformanceTests` checks that a `PagedReadCapable` adapter's pages add up to `readAll`.
- `runSyncConformanceMatrix`: the sync-stack suite for one local adapter against four remotes (in-memory, in-memory that guards writes, HTTP by timestamp, HTTP by cursor).
- Sync-stack suite additions: the conflict matrix (16 situations x 4 resolver policies x both directions, three devices), overlapping uploads, scoped syncs, lost acknowledgements, expired sessions (401), rejected writes (403), `Retry-After`, `push(expectedVersion:)`, clock skew, backoff, `includeDeletes`.
- `runLargeQueueConformanceTests`: 20,000 operations queued offline upload in one sync.
- `runScaleBenchSuite` / `runScaleMemoryGuardTest`: 50,000 rows, time and resident memory. The suite takes `--rows 1000000` and `--only <case>`, adds a first pull into an empty store, `saveMany` and an upload of rows written offline, and reports the longest event-loop stall.
- Local adapter conformance checks `getPendingOperationCount` per user; `InMemoryRemoteAdapter.readAll` decodes with pauses.
- `runConvergenceFuzzTests(resolver:, direction:)`.
- `runInterleavingExhaustiveTests`: two devices and one row through every order of up to 4 edits, deletes and syncs, for three resolver policies, both sync directions and both in-memory remotes.
- `runKeyNamingConformanceTests` + `SnakeKeyedEntity`: snake_case keys, timestamp precision, soft deletes, device-only fields (a fixed schema needs a `note` column).
- `runResourceConformanceTests`; migration conformance checks the migration history.
- Resource suite: a 2,000-row pull, a sync after one write to a 5,000-row store, an upload of 2,000 operations, 500 live changes and the first sync of a 20,000-row store each hold the event loop for less than 16 ms (`uploadStall:` for a store that reads its queue slower), and a sync of a store that has synced reads no rows.
- `GuardedInMemoryRemoteAdapter`, with `patchAllIfUnchanged`: a failing batch leaves injected faults to the per-row retry.
- `HttpRemoteAdapter` parses big responses without holding a frame.
- `withLongestStall`: the longest time the event loop went without running a 1 ms timer.
- `HttpRemoteAdapter(liveChanges: true)`: a change feed over server-sent events, with reconnect. It sends `Idempotency-Key` and reports HTTP status codes.
- `LocalSyncServer`: change feed with faults (`severFeeds()`, `dropNextFeedEvents`, `duplicateNextFeedEvents`, `swapNextFeedEvents`, `feedLatency`), `loseNextWriteAnswers`, `replayedWrites`, `failRetryAfterSeconds`; `modifiedSince` filters by its own received-at time.
- `bench()` / `runBenchSuite()` / `BenchStats`; `s.device(deltaSyncOverlap:)`.
- `runMigrationConformanceTests(upgradeLocal:)`: operations queued before an app update are migrated and upload in the new shape; a failed migration restores them.
- `LocalSyncServer.clockOffset` and `GET /time`; `HttpRemoteAdapter.remoteNow()`.

## 1.1.0

- Initial release.
- `runWatchConformanceTests` — certifies the reactive watch contract on any
  local adapter: a current snapshot for EVERY listener (including a second
  concurrent one), `includeInitialData: false`, re-emission on every write,
  query-scoped and by-id watching (deletion surfaces as null), and
  user-scoped emissions.
- The local-adapter kit now certifies **cross-user id independence**: two
  users owning the same entity id must not clobber each other through
  create/update/patch/delete (the InMemory/Hive/SQLite adapters previously
  disagreed on this contract).
- `runTypedQueryConformanceTests` — certifies typed queries (`DatumFieldSpec` through `DatumQueryBuilder`) as a supported default on any local adapter: for the full operator matrix (comparisons, membership, between, string operators, null checks, composites, ordering, pagination) the typed path, the string path, and a reference evaluation must return identical results.
- `runAutoMigrationConformanceTests` — certifies the `DatumSchema` auto-migration contract against any local adapter: legacy-store reconciliation (rename-with-hint keeps values, adds backfill defaults), kept-vs-dropped undeclared columns, and fingerprint run-once across a simulated relaunch.
- `runSyncStackConformanceTests` — the full engine behavior matrix (push/pull round-trips, two-device convergence, offline queue replay, LWW conflict resolution with winner push-back, soft-delete propagation, stale-write protection, user isolation, no-op cycles, batch pushes, metadata beacons, incremental pulls) over ANY local/remote adapter pair: passing it certifies the pair as a compatible sync stack.
- `TestConnectivityChecker` — flippable connectivity for offline/replay scenarios.
- `CursorHttpRemoteAdapter` — reference implementation of cursor-based incremental pull (`CursorSyncCapable`) against the server's `/changes` feed.
- `LocalSyncServer` gained a cursor **change feed** (`GET /changes?cursor=`) and periodic chaos knobs (`failEveryNth`, `dropEveryNth`, `corruptEveryNth`, `jitter`) alongside the one-shot faults.
- `runChaosConformanceTests` + five stock `ChaosProfile`s (flaky3G, unstableSocket, proxyCorruption, captivePortal, offlineWindows) — certifies eventual convergence, drained queues, and zero loss/duplication once faults clear, with provable per-profile fault counts.
- `runCrashRecoveryConformanceTests` — persistent-storage contract: queued ops survive a crash and deliver exactly once after reopen; mid-sync severed-socket crashes recover; schema version/metadata/last-result survive.
- `runConvergenceFuzzTests` — seeded multi-device randomized workloads (create/update/soft-delete, random sync interleavings) asserting fleet-wide convergence after quiescence, in both full-pull and cursor-feed modes; failure messages carry the seed for reproduction. **The fuzz found and drove the fix for two real engine bugs** (equal-version concurrent-edit detection and the LWW tie-break split-brain).
- `runMigrationConformanceTests` — the standard migration chain over map-based or SQL executors: stamping, fail-fast on invalid chains, mid-chain rollback, resume, and relaunch run-once semantics.
- `measureAdapterPerformance` / `runAdapterPerformanceTests` — self-verifying ops/sec report per CRUD phase with optional thresholds (report-only by default).
- `runLocalAdapterConformanceTests` — 25-test behavioral contract for `LocalAdapter` implementations (CRUD, user scoping, queries, pending operations, sync state, migration raw-data fidelity, storage size, capability checks for watch/transaction/pagination).
- `runRemoteAdapterConformanceTests` — 10-test contract for `RemoteAdapter` implementations, including the `DeltaSyncCapable.readSince` watermark contract.
- `ConformanceEntity` — the standard entity adapters are certified against.
- `LocalSyncServer` — real `dart:io` HTTP sync server with fault injection (latency, failure codes, offline windows, severed sockets, version conflicts, response corruption).
- `HttpRemoteAdapter` — reference REST adapter with production-grade error mapping and incremental pull.

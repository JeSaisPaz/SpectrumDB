# SpectrumDB — Performance & Honesty Audit (Spec)

**Date:** 2026-08-24
**Source:** user-reported complaints (a) through (f) against SpectrumDB as shipped on `main`.

This spec records what each complaint claims, what the code actually does
(verified, with file:line), and the remedy we commit to. The companion plan is
`docs/superpowers/plans/2026-08-24-performance-honesty-audit.md`.

Posture: five of the six complaints are correct as stated, one is correct but
has a hard physical limit we cannot engineer away, and all six have a
documentation component. Where we cannot fix the behaviour, we fix the claim.
We do not ship marketing the code does not honour.

---

## (a) "Your server will never freeze" is false for SQLite

**Claim.** `driver_sqlite.lua:60` calls `sql.Query(final_sql)` synchronously on
the main thread. The tick budget is only checked *after* each query returns
(`scheduler.lua:209`). A single 40 ms query blocks for 40 ms before the budget
is ever consulted. Time-slicing caps how many queries are chained per tick, not
how long one query takes.

**Verified.** Correct in every particular.

**Remedy.** Three parts, because there is no single fix:

1. **Predictive budgeting.** Record a per-fingerprint EWMA of observed
   durations. Before dispatching a task, if `elapsed + estimate > budget` and at
   least one query already ran this tick, requeue the task at the head of its
   queue and yield. A known-heavy query then gets a whole fresh tick instead of
   landing on top of 4.9 ms already spent. This bounds the *overshoot*, not the
   query itself.
2. **`Model:findEach` — chunked reads.** Keyset pagination (`pk > lastPk ORDER
   BY pk ASC LIMIT chunkSize`), one chunk per tick at low priority. This is the
   actual answer to "one big SELECT blocks the thread": a 50 000-row scan
   becomes 250 bounded queries. It requires the caller to opt in, which we
   document loudly.
3. **Honest claim.** README and wiki stop saying "never freeze". They state what
   time-slicing does (bounds queries per tick; bounds overshoot to one query's
   cost) and what it cannot do (preempt a running SQLite query), per driver.

**Non-goal.** Preempting an in-flight `sql.Query`. GMod's `sql` library is
synchronous, single-connection, and offers no interrupt handle.

---

## (b) The global transaction lock serialises the whole server

**Claim.** `scheduler.lua:40` + `transaction.lua:56`: while a transaction is
active, every non-transaction query from every addon on every table is pushed
to `deferredQueue`. The lock is instance-global, not per-table. An economy
transaction spanning 2–3 ticks stalls inventory, logging and levelling.

**Verified.** Correct. Two things the complaint did not catch, both found while
verifying it:

- The pooled MySQL drivers round-robin every query across pool slots
  (`driver_mysqloo.lua:89-112`, `driver_tmysql4.lua:31-53`) with no session
  affinity. A transaction's `BEGIN`, its writes, and its `COMMIT` therefore land
  on **different connections**. The global lock is currently the only reason
  MySQL transactions appear to work at all, and they still do not isolate
  correctly. This is a correctness bug, not a performance one.
- Nothing bounds how long a transaction may hold the lock. An addon that forgets
  to call `commit()` stalls the entire database until map change.

**Remedy.**

1. Tag every scheduled task with its table footprint and write/read nature at
   enqueue time (`meta.tables`, `meta.isWrite`).
2. Replace the boolean global lock with a locked-table set. Deferral rule:
   - task belongs to the active transaction → run;
   - task footprint unknown (`rawQuery`) → defer (conservative, unchanged);
   - task touches a locked table → defer;
   - task is a write and the driver has no concurrent sessions (SQLite) →
     defer, because on one connection a stray write is swallowed by the open
     transaction and rolled back with it;
   - otherwise → run.
3. Pin a transaction to one pool slot on the MySQL drivers (`opts.session`),
   release it on COMMIT/ROLLBACK. This fixes the isolation bug and is what makes
   rule 2's last clause safe.
4. `TransactionTimeout` watchdog (default 5 s): force ROLLBACK, release the
   lock, fail the transaction's pending tasks, log an error with the traceback.

**Honest limitation.** On SQLite, non-transaction *writes* still queue behind a
transaction. One connection, one write context — that is SQLite, not
SpectrumDB. Reads on unrelated tables do get through, which is the bulk of the
traffic the complaint describes.

---

## (c) Cache invalidation is O(n) per write

**Claim.** `cache.lua:18-48` scans every key in the store with a prefix compare
on every write. Under a large cache and write-heavy load the cache becomes the
lag source. No per-model index.

**Verified.** Correct. Worse: the store is unbounded, so the scan cost grows
without limit for the life of the server.

**Remedy.** Per-model, per-key-type index sets (`index[model].query`,
`index[model].id`), so invalidation touches only the keys of the model being
written. Bounded store with FIFO eviction (`CacheMaxEntries`, default 5000) so
neither the store nor the scan can grow without limit.

---

## (d) The cache serves stale data

**Claim.** 5 s default TTL (`cache.lua:63`). Between a cached read and the
post-write invalidation there is a window where an addon acts on stale rows.

**Verified.** Correct, and there is a sharper race than the one described: a
read that is *in flight* when a write lands gets its pre-write result written
into the cache *after* the write's invalidation ran, so the stale value then
persists for a further full TTL. The wiki also documents the dedupe window as
50 ms (`wiki/Concepts-Execution-Engine.md:26`) when the code default is 5 s.

**Remedy.**

1. Generation fencing: bump a per-model generation when a write is *enqueued*;
   `dedupeAndCache` captures the generation at read start and refuses to cache a
   result whose model changed generation meanwhile. Listeners still get their
   data; it just does not poison the cache. This closes the in-flight race.
2. Per-query opt-out `args.cache = false` for callers that need read-your-write.
3. Documentation: state the staleness window honestly, correct the 50 ms figure,
   and state that the cache is per-process — on a multi-server MySQL deployment
   another server's write is invisible until TTL expiry.

---

## (e) SQLite does not use native prepared statements

**Claim.** README says all queries are bound using native prepared statements
(`database:prepare()`). `driver_sqlite.lua:26-42` interpolates with
`string.gsub` + `sql.SQLStr`. Safe against injection, but not a prepared
statement. Native prepares exist only on MySQL (`driver_mysqloo.lua:133`).

**Verified.** Correct. GMod's `sql` library exposes no prepare API, so this
cannot be fixed in code — only in the claim.

**Remedy.** A machine-readable `driver.capabilities` table (`nativePrepared`,
`concurrentSessions`, `blocksMainThread`), exposed as `db:capabilities()`, plus
a rewritten README/wiki claim that is per-driver. A test asserts the README no
longer contains the blanket claims, so the docs cannot silently drift back.

**Also verified while here:** the tmysql4 driver calls `conn:Prepare(...)`
(`driver_tmysql4.lua:111`). That API is not part of the tmysql4 module's
documented surface. The plan requires this to be verified against the module
actually shipped before `nativePrepared = true` is asserted for it, and to fall
back to the escaped-`Query` path if it is absent.

---

## (f) Lua orchestration costs more than raw `sql.Query`

**Claim.** Per query: validate → build SQL → allocate task → `timer.Simple(0)`
→ dequeue → driver callback → cache set/invalidate → addon callback. For a
single isolated query, SpectrumDB is slower than calling `sql.Query` directly.
The win only appears under burst + dedupe.

**Verified.** Correct, and it is the right trade — but three avoidable costs sit
on that path:

- `string.upper(task.sql)` on the **entire** SQL string on every dispatch, only
  to detect `BEGIN`/`COMMIT`/`ROLLBACK` (`scheduler.lua:166`).
- Cache keys built by repeated `..` in a loop (`model.lua:426`, `430`, `501`,
  `504`) — quadratic garbage in the number of bindings.
- A dead `queryCompleted` local, assigned in both driver callbacks and never
  read (`scheduler.lua:163`, `179`, `195`).

**Remedy.** Fix those three, add a benchmark harness that measures real
per-query overhead against raw `sql.Query`, and publish the measured number in
the README next to an explicit "do not use SpectrumDB for one query every 10
seconds" guidance line. The claim becomes a number, not an adjective.

---

## Out of scope

- Rewriting the SQLite driver to run off-thread (no such API in GLua).
- Cross-server cache coherency (pub/sub invalidation) for MySQL deployments.
  Documented as a known limitation instead.
- Changing the public model API beyond the additions listed above; every
  existing call signature keeps working.

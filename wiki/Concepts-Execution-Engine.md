---
title: The Execution Engine
description: Understand how SpectrumDB processes queries without blocking the main thread.
tags: [concepts, architecture]
---

# Concepts: The Execution Engine

Unlike traditional Garry's Mod database abstractions (e.g., standard `mysqloo` wrappers), SpectrumDB is not just an API wrapper. It features a robust **Intent-Driven Execution Engine** built directly into the core. 

## The Problem with GMod Databases

In standard Garry's Mod development:
1. **SQLite is Synchronous**: Queries block the main thread. If an addon executes a heavy `SELECT` inside a `Think` or `PlayerTick` hook, the server frame rate drops significantly.
2. **Duplicated Load**: Multiple addons often fetch the same data (e.g., fetching a player's rank or money independently). This multiplies the database load unnecessarily.
3. **Queue Starvation**: While `mysqloo` is asynchronous, flooding it with hundreds of queries simultaneously can saturate the thread pool, causing massive callback latency spikes.

## How SpectrumDB Solves This

SpectrumDB introduces two core systems to solve these problems: the **Deduplicating Cache** and the **Time-Sliced Scheduler**.

### 1. The Deduplicating Cache (Intent Layer)

When you call `User:findUnique({ where = { id = 1 } })`, SpectrumDB generates an *Intent Hash* based on the exact query parameters.

- **In-flight Deduplication**: If another addon requests the exact same query while the first one is still executing, SpectrumDB **does not execute a second SQL query**. It tethers the second callback to the first; when the database responds, both callbacks fire with the same data table.
- **Result Caching**: A completed read is cached for `CacheTTL` seconds (**default 5 seconds**, not 50 ms) and only when `enableCache` is set on the instance.
- **Cache Invalidation**: When you execute a write operation (`update`, `create`, `delete`), SpectrumDB invalidates the cached results associated with that model — every cached query for the model, plus the specific row when the write targeted one.
- **Staleness window**: Between a cached read and the write that invalidates it, callers can act on data up to `CacheTTL` old. A read that is already in flight when a write lands is delivered to its caller but is *not* cached, so a stale row cannot outlive the write that invalidated it. If you need read-your-write on a specific query, pass `cache = false`.
- **The cache is per-process**: On a MySQL deployment with several game servers, a write on server A is invisible to server B's cache until the TTL expires. Set `CacheTTL` low, or leave `enableCache` off, for data shared across servers.
- **The cache is bounded**: at most `CacheMaxEntries` live entries (default 5000). Past that, the oldest entries are evicted first.

### 2. The Time-Sliced Scheduler

All queries leaving the ORM are sent to the **Scheduler**. The Scheduler manages the execution queue based on a strict `SysTime()` budget.

- **Tick Budgeting**: By default, the Scheduler is allowed to process database tasks for up to **5 milliseconds** per server tick. If the queue is massive, it executes what it can within 5ms and pauses, pushing the remainder to the next frame. This guarantees your server will never freeze during a database spike.
- **Priority System** (lower number wins, matching `scheduler.lua`):
  - *Priority 0*: Transactions and atomic commits.
  - *Priority 1*: Everything else by default — reads, inserts, updates, deletes.
  - *Priority 2*: Opt-in background work, via `priority = 2` on a query (high-volume logging, `findEach` chunks).
- **Starvation Prevention**: If a task in the priority 1 or 2 queues has waited more than 200ms (`MaxWaitTime`), it is promoted and dispatched immediately so it cannot be starved by a stream of higher-priority work.

## Transaction Locks

Transactions (`db:transaction()`) are highly privileged in the Execution Engine. 

When a transaction begins, the Scheduler locks itself to that specific `txKey`. Any standard queries originating from outside the transaction are deferred and forced to wait. This ensures absolute atomicity and isolation, preventing race conditions even if the transaction spans multiple server ticks!

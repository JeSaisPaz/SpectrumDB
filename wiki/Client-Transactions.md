---
title: Transactions
description: Ensure data integrity with atomic transactions.
tags: [transactions, reference]
---

# Transactions

Transactions allow you to execute multiple operations atomically. If any operation within the transaction fails, all previous operations within the block are rolled back. 

This is critical in Garry's Mod when handling economy systems or item transfers. If a server crashes midway through a trade, you don't want money to vanish!

## Interactive Transactions

You can initialize an interactive transaction using `db:transaction()`.
SpectrumDB will pass an isolated transaction object (`tx`) and commit/rollback closures to your function.

```lua
db:transaction(function(tx, commit, rollback)
    
    -- Step 1: Deduct money from Player A
    tx.User:update({
        where = { steamid = "STEAM_0:1:111" },
        data = { points = { increment = -500 } }
    }, function()
        
        -- Step 2: Add money to Player B
        tx.User:update({
            where = { steamid = "STEAM_0:1:222" },
            data = { points = { increment = 500 } }
        }, function()
            
            -- Both operations succeeded, commit it to disk!
            commit()
            
        end, rollback) -- If Step 2 fails, trigger the rollback
        
    end, rollback) -- If Step 1 fails, trigger the rollback
    
end, function()
    print("Trade completed successfully!")
end, function(err)
    print("Trade failed! Rolling back changes: " .. err.message)
end)
```

> [!WARNING]
> **Use the `tx` object:** You MUST use the injected `tx.ModelName` (e.g., `tx.User`) instead of the global `User` object inside the transaction block. This ensures SpectrumDB's Execution Engine locks the queue and treats the query with highest priority.

## Isolation and Deadlocks

When a transaction is running, SpectrumDB's Execution Scheduler **holds a lock**
and defers anything that would conflict with it until the transaction completes
(via `commit` or `rollback`). How wide that lock is depends on whether you
declared a write-set — see the next section.

Calling `db:transaction()` synchronously from inside another transaction's own
function is rejected with `SPECTRUM_NESTED_TRANSACTION_ERROR`: the outer
transaction cannot finish until its function returns, so queueing the inner one
would deadlock. A transaction started while an *unrelated* one is already
running is not nesting — it is queued and starts as soon as the first one
finishes.

## What a transaction blocks

A transaction holds a lock for as long as it is open. Declare the tables it
writes and the lock covers only those:

```lua
db:transaction({ tables = { "Wallet", "Ledger" } }, function(tx, commit, rollback)
    -- ...
    commit()
end)
```

With a declared write-set:

- reads on other tables run normally while the transaction is open;
- reads on `Wallet` or `Ledger` wait for it;
- writes on other tables wait too **on SQLite**, because GLua's `sql` library
  has one connection and a stray write would be captured by the open
  transaction and rolled back with it. On MySQL (mysqloo/tmysql4) the
  transaction gets its own pool connection, so unrelated writes proceed.

Without a declared write-set, `db:transaction(func, ...)` keeps the
conservative behaviour: every other query in the instance waits.

`db:capabilities().concurrentSessions` tells you which side of that line the
active driver is on.

> [!WARNING]
> `db:rawQuery` statements carry no table information, so SpectrumDB cannot
> prove they are independent and defers them whenever any transaction is open.

## Transaction timeout

A transaction that has not committed or rolled back within `TransactionTimeout`
seconds (default `5`) is rolled back for you. Its pending statements fail with
`SPECTRUM_TRANSACTION_TIMEOUT`, its `onError` callback fires, and everything it
was blocking resumes. The server log records the traceback of the call that
opened it, so you can find the addon that forgot to call `commit()`.

Set `TransactionTimeout = 0` in the instance config to disable the watchdog.

> [!WARNING]
> Statements that already completed inside the rolled-back transaction have
> already called their own `onSuccess`. Their database effects are gone, but the
> addon that wrote them believes they succeeded. Keep transaction bodies short
> and commit promptly.

## Declare every table you write

When you declare a write-set, it is enforced. Writing to a table you did not
declare fails that statement with `SPECTRUM_VALIDATION_ERROR` and rolls the
whole transaction back:

```lua
db:transaction({ tables = { "Wallet" } }, function(tx, commit, rollback)
    tx.Wallet:update({ where = { id = 1 }, data = { balance = 10 } })  -- fine
    tx.Crate:create({ data = { item = "hat" } })                        -- refused, aborts the transaction
end)
```

This is deliberate. An undeclared write leaves its table unlocked while holding
uncommitted rows, so another addon could read data that is about to disappear.
Declaring the table is the fix, not catching the error.

Statements sent through the raw `tx:execute("...", ...)` proxy carry no table
information, so they cannot be checked. They are trusted — if you use the raw
proxy inside a transaction, the write-set you declared is your responsibility.

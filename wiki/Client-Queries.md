---
title: Client Queries (CRUD)
description: Reference guide for reading, creating, updating, and deleting data.
tags: [crud, queries, reference]
---

# Client Queries (CRUD)

SpectrumDB models provide a robust API for interacting with data. The API is heavily inspired by modern web ORMs, allowing you to manipulate records through strictly typed Lua tables.

## 1. Reading Data

### `findUnique`
Retrieves a single record.

```lua
User:findUnique({
    where = { steamid = "STEAM_0:1:123" }
}, function(user)
    print(user.name)
end)
```

### `findMany`
Retrieves multiple records matching a set of criteria.

```lua
User:findMany({
    where = { 
        is_vip = true,
        points = { gte = 100 }
    },
    orderBy = { points = "DESC" },
    limit = 10,
    offset = 0
}, function(users)
    PrintTable(users)
end)
```

### Advanced Filtering Operators
SpectrumDB supports complex conditional operations inside the `where` block.

| Operator | SQL Equivalent | Example Usage |
|---|---|---|
| `equals` | `=` | `{ name = { equals = "Garry" } }` |
| `not` | `!=` | `{ name = { not = "Garry" } }` |
| `in` | `IN (...)` | `{ id = { in = {1, 2, 3} } }` |
| `lt` | `<` | `{ points = { lt = 50 } }` |
| `lte` | `<=` | `{ points = { lte = 50 } }` |
| `gt` | `>` | `{ points = { gt = 100 } }` |
| `gte` | `>=` | `{ points = { gte = 100 } }` |
| `contains` | `LIKE '%X%'` | `{ name = { contains = "Admin" } }` |

## 2. Writing Data

### `create`
Inserts a new record. Required fields must be provided in the `data` block.

```lua
User:create({
    data = {
        steamid = "STEAM_0:1:123",
        name = "Garry",
        points = 50
    }
}, function(user)
    print("Assigned ID: " .. user.id)
end)
```

### `update`
Modifies an existing record.

```lua
User:update({
    where = { steamid = "STEAM_0:1:123" },
    data = {
        name = "Garry (Admin)",
        is_vip = true
    }
})
```

#### Atomic Updates
You can instruct the database to perform math operations internally, which prevents race conditions if two addons try to update points simultaneously.

```lua
User:update({
    where = { id = 1 },
    data = {
        points = { increment = 10 } -- Subtract using negative numbers! e.g., -10
    }
})
```

### `upsert`
A combination of Create and Update. If the record matching the `where` filter is found, the `update` data is applied. If it is not found, the `create` data is inserted.

```lua
User:upsert({
    where = { steamid = "STEAM_0:1:123" },
    create = { steamid = "STEAM_0:1:123", name = "Garry", points = 10 },
    update = { points = { increment = 10 } }
})
```

### `delete`
Removes a record from the database.

```lua
User:delete({
    where = { id = 1 }
})
```

## Escaping the ORM: `rawQuery`

Sometimes you need to perform analytics or an advanced aggregation that isn't supported by standard CRUD operations. You can execute raw SQL directly through the driver.

```lua
db.driver:rawQuery("SELECT COUNT(*) as total FROM User WHERE points > ?", { 100 }, function(results)
    print("Users with >100 points: " .. results[1].total)
end)
```

> [!WARNING]
> `rawQuery` escapes and binds values through the active driver, so it is safe against injection -- natively prepared on mysqloo, escaped and interpolated on SQLite. It bypasses the deduplication cache entirely, and because SpectrumDB cannot know which tables a raw statement touches, it is also deferred conservatively whenever any transaction is open. Use it sparingly.

## Bypassing the cache for a single query

`findUnique` and `findMany` accept `cache = false`. The query then always goes
to the database, and its result is not written to the cache. Use it when you
must observe your own write immediately.

```lua
Wallet:findUnique({ where = { steamid = id }, cache = false }, function(row)
    -- reflects every write that completed before this call
end)
```

Queries with `include` and queries inside a transaction already bypass the
cache; you do not need the flag for those.

## Reading a large table without stalling the server

`findMany` issues one statement. On SQLite that statement runs synchronously on
the main thread, and the scheduler cannot interrupt it — a scan over 50 000 rows
freezes the frame for as long as SQLite needs. `findEach` splits the same read
into bounded chunks, one per tick:

```lua
Player:findEach({ chunkSize = 500 }, function(rows)
    for _, row in ipairs(rows) do
        -- called once per chunk, on separate ticks
    end
end, function(total)
    print("visited " .. total .. " rows")
end)
```

- Pagination uses the primary key, so `where` may not filter on it.
- Chunks run at priority 2 (low) by default, so gameplay queries go first.
- Chunk results are never cached; a scan would evict everything useful.
- `chunkSize` defaults to the instance's `ChunkSize` config, itself defaulting
  to 200.

> [!WARNING]
> A scan spanning several seconds is a **best-effort read**, not a snapshot.
> Writes landing mid-scan are visible to later chunks but not earlier ones, and
> a row whose primary key changes during the scan can be visited twice or not at
> all. If you need a consistent view, read inside a transaction instead — and
> accept the lock that comes with it.

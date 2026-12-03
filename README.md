# Quote Analytics: A Beginner's Guide to ClickHouse

A small project that explains ClickHouse by building something real.

## What this project is

We built a small API that returns random quotes from Dostoevsky and Nietzsche. Every time someone asks for a quote, the server does two things at once:

1. It records the event in PostgreSQL.
2. It records the same event in ClickHouse.

Later, we ask "which quotes were served the most?" and answer it using ClickHouse. We also cross-check the same answer in PostgreSQL, so you can see the difference between the two databases.

This project exists to teach ClickHouse. Every design choice is explained below, including why we made it.

## Why two databases at all?

PostgreSQL and ClickHouse are built for different jobs.

- **PostgreSQL** is row-oriented. It is designed for everyday application work: storing users, orders and quotes, and looking up one row at a time quickly. It guarantees correctness and uniqueness. It is excellent at "give me the quote with id 5" or "update this user's email". It is the source of truth.
- **ClickHouse** is column-oriented. It is designed for analytics: scanning millions of rows and computing counts, averages and sums. It is excellent at "how many times was each quote served today?". It is poor at "update this one row", because it does not really update rows. It appends data and merges it in the background.

The rule we followed:

> PostgreSQL owns the data (operational truth, one row at a time).
> ClickHouse analyzes the data (analytics, millions of rows at a time).

That is why we write each event to both. PostgreSQL is the record of what happened. ClickHouse is a copy shaped so that analytics queries are fast.

## Architecture

```
A user (or our load script) calls GET /quote on the FastAPI server
        |
        v
The server picks a random quote from PostgreSQL
        |
        v
The server writes one event row into PostgreSQL.quote_events
        |
        v
The server writes the same event row into ClickHouse.quote_events
        |
        v
The server returns the quote to the user
```

Separately:

```
A user calls GET /stats on the FastAPI server
        |
        v
The server reads pre-aggregated counts from ClickHouse.quote_counts
        |
        v
The server returns the top quotes as JSON
```

Writes go to both databases, but analytics reads come from ClickHouse only. PostgreSQL is never asked to compute "top quotes" in production. We only queried it in this project to prove the two databases agree.

## Files in this project

| File | Purpose |
|------|---------|
| `docker-compose.yml` | Starts one PostgreSQL and one ClickHouse container, with named volumes so data survives restarts. |
| `app.py` | The FastAPI server. `GET /quote` picks a quote, writes the event to both databases and returns it. `GET /stats` reads top-quote analytics from ClickHouse. |
| `simulate_users.py` | A load generator that pretends to be many users calling `GET /quote` concurrently. |
| `requirements.txt` | Python packages for the server and load script. |
| `.env` | Configuration: database addresses, usernames and passwords. Kept out of the code so nothing is hard-coded. |

## Part 1: Starting the databases (`docker-compose.yml`)

**What we did.** We wrote a `docker-compose.yml` that starts PostgreSQL 17 and ClickHouse in separate containers, with passwords, a database name and named volumes.

**Why.**

- Docker means we install nothing on the host. Everything is contained.
- Named volumes mean data survives `docker compose down`. Without them, every restart would wipe all events, which is useless for an analytics project.
- We set real usernames and passwords (`app` / `analytics`) instead of the default password-less ClickHouse user, because that is how real systems work.

**Why two ClickHouse ports are exposed.**

- Port `8123` is the HTTP interface. Our Python server talks to ClickHouse over HTTP, so this port matters most.
- Port `9000` is the native protocol, used by `clickhouse-client`. We exposed both so we can use either.

**How to start.**

```bash
docker compose up -d
docker compose ps    # check both are running
```

## Part 2: Designing the schemas

This is where the real ClickHouse learning happens. The PostgreSQL and ClickHouse tables look different on purpose, and every difference has a reason.

### PostgreSQL schema

```
quotes
    quote_id    INTEGER PRIMARY KEY
    author      TEXT
    text        TEXT

quote_events
    id          BIGSERIAL PRIMARY KEY
    quote_id    INTEGER
    author      TEXT
    served_at   TIMESTAMPTZ DEFAULT now()
    client_ip   TEXT
    user_agent  TEXT

plus indexes on quote_id and served_at
```

This is a normal relational schema: one row per event, a unique primary key, and indexes for lookups. It is perfect for "show me the last 50 events" or "find the event with id 123". It is the operational record.

The `quotes` table lives only in PostgreSQL. It is the source of truth for which quotes exist. ClickHouse has no `quotes` table, because it does not own that data. It is only the analytics engine.

### ClickHouse schema

```sql
quote_events
    quote_id    UInt32
    author      LowCardinality(String)
    quote_text  String
    served_at   DateTime
    client_ip   String
    ENGINE = MergeTree()
    PARTITION BY toYYYYMM(served_at)
    ORDER BY (author, served_at)

quote_counts
    quote_id      UInt32
    author        LowCardinality(String)
    quote_text    String
    served_count  UInt64
    ENGINE = SummingMergeTree()
    ORDER BY (quote_id)
```

### Why this shape, line by line

#### `ENGINE = MergeTree()`

This is ClickHouse's main storage engine for analytics. When you insert data, ClickHouse writes it to disk as a sorted "data part". In the background it continuously merges small parts into bigger ones, hence the name. Queries are fast because data is sorted and stored by column.

#### `ORDER BY (author, served_at)`

This is the most important design decision in the project, so read it twice.

In PostgreSQL, the primary key means "this row is unique". In ClickHouse, `ORDER BY` means something different: it defines the physical sort order of the data on disk. ClickHouse builds a small sparse index from this order, which lets it skip large chunks of data during a query.

We chose `(author, served_at)` because our analytics almost always filter or group by author and then by time. With author first, ClickHouse can jump straight to one author's rows and skip the other's.

> **The rule:** order by the columns you query by, not by the column that is unique. If you put a random unique id first, the index is useless for analytics.

ClickHouse does not enforce uniqueness. Duplicate rows are allowed. That is fine for event data. Deduplicating is expensive and usually the wrong move at scale.

#### `PARTITION BY toYYYYMM(served_at)`

This splits data into separate physical directories, one per month. Two benefits:

1. Deleting old data becomes instant. You drop a whole partition instead of scanning rows. We proved this by dropping a bad partition containing the year 1970.
2. Queries that filter by month only read that month's partition.

Warning: do not over-partition. Partitioning by day creates too many parts and hurts performance. Monthly is a safe default for events.

#### `LowCardinality(String)` for `author`

We only have two authors. `LowCardinality` tells ClickHouse the column has very few distinct values, so it stores them as small dictionary-encoded integers instead of full strings. The column is smaller on disk and faster to group by. If a column has millions of distinct values, use plain `String`.

#### `DateTime` instead of `TIMESTAMPTZ`

ClickHouse stores `DateTime` as epoch seconds, with no per-row timezone. For analytics this is fine. Be aware that a `DateTime` column defaults to `1970-01-01` (the Unix epoch), **not** to "now". We hit this exact bug and fixed it by always sending the timestamp from the application. It is a very common beginner trap.

### Why ClickHouse has no `quotes` table

ClickHouse is analytics-only in this project and does not own the quote catalog. Instead, we copied the author and quote text into every event row. This is called **denormalization**, and it is the normal ClickHouse pattern.

ClickHouse joins are expensive and usually unnecessary. By storing author and `quote_text` on each event, our "top quotes" query needs one table and zero joins. In PostgreSQL you would join `quote_events` to `quotes`. In ClickHouse you store what you need to group and filter by, right on the row. This is the mental shift from relational to analytical design.

## Part 3: The materialized view and `quote_counts`

**What we did.** We created a materialized view called `quote_counts_mv` that writes into `quote_counts` every time a new row is inserted into `quote_events`.

**Why.** Without it, every "top quotes" query would scan every event and count them. That is fine for 750 rows and terrible for 750 million. A materialized view moves the counting from query time to insert time. You do a little extra work on each write, and every read becomes instant.

### A ClickHouse materialized view is not a Postgres one

In PostgreSQL, a materialized view is a saved snapshot you refresh manually. In ClickHouse, it is a **trigger**. It runs its `SELECT` on each newly inserted block of data and writes the result into a target table. It only sees new inserts. It does **not** backfill old data. We had to manually backfill the existing 13 events once, and that is expected behavior.

### Why `SummingMergeTree`

`SummingMergeTree` is built for exactly this pattern. When ClickHouse merges data parts in the background, rows with the same `ORDER BY` key get their numeric columns summed automatically. Each insert adds `(quote_id, count=1)`, and merges collapse them into `(quote_id, count=N)`. We never call `count()` at query time. We just read the pre-summed numbers.

### A gotcha

Because sums happen at merge time, you may briefly see duplicate `quote_id` rows before a merge runs. The fix is to always query with `sum(served_count) ... GROUP BY quote_id`. That collapses duplicates safely whether or not a merge has happened.

## Part 4: The application (`app.py`)

We built two endpoints with FastAPI.

**`GET /quote`**

1. Pick a random quote from PostgreSQL.
2. Insert an event row into PostgreSQL.
3. Insert the same event row into ClickHouse.
4. Return the quote as JSON.

**`GET /stats`**

Read pre-aggregated counts from ClickHouse `quote_counts` and return the top quotes as JSON, ordered by how many times they were served.

### Why the write order matters

We write to PostgreSQL before ClickHouse. PostgreSQL is the source of truth. If the ClickHouse insert fails, the event is still recorded in PostgreSQL. In a real system you would also buffer or retry the ClickHouse write so a slow analytics database never slows the user's request. We noted this as a next step.

### Why connections open once at startup

`app.py` opens a PostgreSQL connection pool and a ClickHouse client once, when the server starts. Opening a new connection for every request is the number one beginner performance mistake. Reusing connections is the biggest easy win.

### Why we send `served_at` explicitly

As mentioned, ClickHouse defaults a `DateTime` column to `1970-01-01`, not now. Our first version omitted `served_at` and every event got the year 1970. We fixed it by sending the current UTC time from Python. The application decides the event time.

### ClickHouse inserts are batched per call

`clickhouse-connect` inserts the list of rows you give it in one call. Here we insert one row per request, which is fine for a demo. In production, collect many events and insert them together. ClickHouse creates one data part per insert, and one-row inserts create a flood of tiny parts that the background has to merge.

> **The rule:** insert in batches of thousands of rows, not one at a time.

We demonstrated the concept by loading all 12 quotes in a single `INSERT` statement.

## Part 5: The load generator (`simulate_users.py`)

**What we did.** A Python script sends hundreds of HTTP requests to `GET /quote` concurrently, using an async HTTP client with a limited number in flight.

**Why.** With 12 quotes and a few manual calls, you cannot see anything interesting. With 500+ events you get clear top quotes and real counts, and the materialized view has real work to do.

**Why concurrency is limited.** We cap in-flight requests (for example, 20). Sending 500 at once would overwhelm the server and behave like a denial-of-service attack. Limiting concurrency is what a real load test does.

## Part 6: What we learned from operating the system

These lessons came from things that went wrong or looked surprising. They are the most valuable part, because real production teams deal with them.

### Lesson 1: The 1970 bug

We inserted events without a timestamp. ClickHouse stored `1970-01-01` for all of them, and the data landed in a partition called `197001` instead of the current month. `DateTime` columns default to the epoch, not now, so the application must always send the timestamp. We fixed it by sending the time from Python.

### Lesson 2: Materialized views do not self-heal

We deleted 3 bad rows from `quote_events` in ClickHouse. The materialized view did not notice, so `quote_counts` still counted those events. The raw count was 750 but the aggregated total was 753. A materialized view is an insert trigger, not a live mirror of the source. If you delete or change source data afterwards, the aggregated table goes stale. The fix was to truncate `quote_counts` and rebuild it from the current events.

### Lesson 3: Dual write is not automatic consistency

We fixed ClickHouse but forgot that PostgreSQL still had the extra rows, so the two databases drifted apart. Writing to two databases gives you two copies, not guaranteed agreement. In production you solve this with an idempotency key on every event, a retryable write path, and a scheduled reconciliation job that compares both sides and repairs drift. Here we fixed it by hand, which is exactly what you should not do in production.

### Lesson 4: Parts and merges are visible

We inspected ClickHouse's system tables and saw the physical data parts on disk, then watched them merge into fewer, larger parts. We saw that dropping a partition is instant, and that each column is stored separately. The `LowCardinality` author column compresses much better than the quote text column. This is the columnar storage advantage made visible.

## Part 7: How to run everything from scratch

1. Start the databases:

   ```bash
   docker compose up -d
   ```

2. Create the Python environment:

   ```bash
   python -m venv .venv
   source .venv/bin/activate
   pip install -r requirements.txt
   ```

3. (If you wiped the data volumes) recreate the schema and seed data:
   - PostgreSQL: create `quotes`, insert the 12 quotes, create `quote_events`.
   - ClickHouse: create `quote_events` (MergeTree), create `quote_counts` (SummingMergeTree), create the materialized view `quote_counts_mv`, then run the one-time backfill `INSERT INTO quote_counts SELECT ... FROM quote_events`.

4. Start the API:

   ```bash
   uvicorn app:app --reload --port 8000
   ```

5. Generate traffic:

   ```bash
   python simulate_users.py
   ```

6. Use it:

   ```bash
   curl http://localhost:8000/quote
   curl "http://localhost:8000/stats?limit=5"
   ```

7. Check the data:

   ```bash
   # PostgreSQL count
   docker compose exec postgres psql -U app -d appdb \
     -c "SELECT count(*) FROM quote_events;"

   # ClickHouse raw count
   docker compose exec clickhouse clickhouse-client \
     --user app --password change-this-password --database analytics \
     --query "SELECT count() FROM quote_events"

   # ClickHouse materialized total
   docker compose exec clickhouse clickhouse-client \
     --user app --password change-this-password --database analytics \
     --query "SELECT sum(served_count) FROM quote_counts"
   ```

   All three numbers should match.

## Part 8: ClickHouse terms in plain English

| Term | Meaning |
|------|---------|
| MergeTree | ClickHouse's main table engine. Data is written in sorted parts and merged in the background. Optimized for analytics. |
| Data part | A chunk of sorted data on disk. Every insert creates one. Too many small parts is a problem. |
| Partition | A physically separate group of parts, defined by `PARTITION BY`. We partition by month. Dropping a partition is instant. |
| ORDER BY | Defines the physical sort order and the sparse index. Order by the columns you filter and group by. It is not a uniqueness constraint. |
| LowCardinality | An encoding for columns with few distinct values. Smaller on disk, faster to group by. |
| Materialized view | An insert trigger. Runs a `SELECT` on each new block and writes the result to a target table. Does not backfill and does not self-heal. |
| SummingMergeTree | Sums numeric columns for rows with the same key during merges. Perfect for pre-aggregated counters. |
| `system.parts`, `system.merges` | ClickHouse metadata tables. Query them to see parts on disk and merges in progress. |

## What to build next, in order of value

1. Add an idempotency key to each event, so retried requests do not double-count.
2. Batch the ClickHouse writes through a queue, so analytics writes never slow the user's request.
3. Add a reconciliation job that compares PostgreSQL and ClickHouse counts and alerts on drift.
4. Build a dashboard (Grafana or Metabase) on ClickHouse showing top quotes per author over time. This is the real-world consumer of everything above.
5. Add a TTL on `quote_events` so old raw events expire automatically, while the pre-aggregated `quote_counts` keeps the long-term totals.

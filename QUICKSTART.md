# Quick Start

Copy and paste these commands in order.

## 0. Prerequisites

- Docker
- Python 3.11+
- `make` (Linux/macOS)

On Windows, run the commands inside a WSL2 terminal.

## 1. Start PostgreSQL and ClickHouse

```bash
make up
```

## 2. Create the Python environment

This installs dependencies and creates `.env`.

```bash
make first-run
```

## 3. Load the schema and seed data

Run this once, on a fresh database.

### PostgreSQL: create tables and insert the 12 quotes

```bash
docker compose exec -T postgres psql -U app -d appdb <<'SQL'
CREATE TABLE IF NOT EXISTS quotes (
    quote_id  INTEGER PRIMARY KEY,
    author    TEXT NOT NULL,
    text      TEXT NOT NULL
);

INSERT INTO quotes (quote_id, author, text) VALUES
(1,  'Dostoevsky', 'The mystery of human existence lies not in just staying alive, but in finding something to live for.'),
(2,  'Dostoevsky', 'Pain and suffering are always inevitable for a large intelligence and a deep heart.'),
(3,  'Dostoevsky', 'Man is a creature who can get used to anything.'),
(4,  'Dostoevsky', 'The soul is healed by being with children.'),
(5,  'Dostoevsky', 'To love someone means to see them as God intended them.'),
(6,  'Dostoevsky', 'If you want to overcome the whole world, overcome yourself.'),
(7,  'Nietzsche', 'He who has a why to live can bear almost any how.'),
(8,  'Nietzsche', 'That which does not kill us makes us stronger.'),
(9,  'Nietzsche', 'Without music, life would be a mistake.'),
(10, 'Nietzsche', 'You must have chaos within you to give birth to a dancing star.'),
(11, 'Nietzsche', 'In heaven, all the interesting people are missing.'),
(12, 'Nietzsche', 'The individual has always had to struggle to keep from being overwhelmed by the tribe.')
ON CONFLICT (quote_id) DO NOTHING;

CREATE TABLE IF NOT EXISTS quote_events (
    id         BIGSERIAL PRIMARY KEY,
    quote_id   INTEGER      NOT NULL,
    author     TEXT         NOT NULL,
    served_at  TIMESTAMPTZ  NOT NULL DEFAULT now(),
    client_ip  TEXT,
    user_agent TEXT
);
CREATE INDEX IF NOT EXISTS idx_quote_events_quote_id  ON quote_events (quote_id);
CREATE INDEX IF NOT EXISTS idx_quote_events_served_at ON quote_events (served_at);
SQL
```

### ClickHouse: create the event table, the aggregate table, and the materialized view

```bash
docker compose exec -T clickhouse clickhouse-client \
    --user app --password change-this-password --database analytics --multiquery <<'SQL'
CREATE TABLE IF NOT EXISTS quote_events
(
    quote_id   UInt32,
    author     LowCardinality(String),
    quote_text String,
    served_at  DateTime,
    client_ip  String
)
ENGINE = MergeTree()
PARTITION BY toYYYYMM(served_at)
ORDER BY (author, served_at);

CREATE TABLE IF NOT EXISTS quote_counts
(
    quote_id     UInt32,
    author       LowCardinality(String),
    quote_text   String,
    served_count UInt64
)
ENGINE = SummingMergeTree()
ORDER BY (quote_id);

CREATE MATERIALIZED VIEW IF NOT EXISTS quote_counts_mv
TO quote_counts
AS
SELECT quote_id,
       any(author)     AS author,
       any(quote_text) AS quote_text,
       count()         AS served_count
FROM quote_events
GROUP BY quote_id;
SQL
```

## 4. Start the API

Leave this terminal running.

```bash
make run
```

## 5. Generate traffic and view analytics

In a **second** terminal:

```bash
make load
make stats
make counts
```

## Expected result

- `GET /quote` returns a random quote.
- `GET /stats` returns the top served quotes.
- `make counts` shows Postgres == ClickHouse raw == ClickHouse MV total.

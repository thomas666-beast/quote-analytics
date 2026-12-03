from contextlib import asynccontextmanager
from datetime import datetime, timezone

import asyncpg
import clickhouse_connect
from fastapi import FastAPI, Request
from pydantic_settings import BaseSettings


class Settings(BaseSettings):
    postgres_dsn: str
    clickhouse_host: str
    clickhouse_port: int
    clickhouse_user: str
    clickhouse_password: str
    clickhouse_db: str

    class Config:
        env_file = ".env"


settings = Settings()


@asynccontextmanager
async def lifespan(app: FastAPI):
    # --- startup: open both connections once ---
    app.state.pg = await asyncpg.create_pool(settings.postgres_dsn, min_size=1, max_size=5)
    app.state.ch = clickhouse_connect.get_client(
        host=settings.clickhouse_host,
        port=settings.clickhouse_port,
        username=settings.clickhouse_user,
        password=settings.clickhouse_password,
        database=settings.clickhouse_db,
    )
    yield
    # --- shutdown ---
    await app.state.pg.close()
    app.state.ch.close()


app = FastAPI(lifespan=lifespan)


@app.get("/quote")
async def get_quote(request: Request):
    pg = request.app.state.pg
    ch = request.app.state.ch
    client_ip = request.client.host if request.client else "unknown"

    # 1. pick a random quote from Postgres (source of truth)
    async with pg.acquire() as conn:
        row = await conn.fetchrow(
            "SELECT quote_id, author, text FROM quotes ORDER BY random() LIMIT 1"
        )
        # 2. write the event to Postgres
        await conn.execute(
            """INSERT INTO quote_events (quote_id, author, client_ip)
               VALUES ($1, $2, $3)""",
            row["quote_id"], row["author"], client_ip,
        )

    # 3. write the event to ClickHouse (analytics sink, denormalized)
    #    send served_at explicitly as naive UTC — clickhouse-connect requires it
    served_at = datetime.now(timezone.utc).replace(tzinfo=None)
    ch.insert(
        "quote_events",
        [[row["quote_id"], row["author"], row["text"], served_at, client_ip]],
        column_names=["quote_id", "author", "quote_text", "served_at", "client_ip"],
    )

    # 4. return the quote
    return {
        "quote_id": row["quote_id"],
        "author": row["author"],
        "text": row["text"],
    }

@app.get("/stats")
async def stats(request: Request, limit: int = 10):
    ch = request.app.state.ch
    result = ch.query(
        """
        SELECT
            quote_id,
            any(author)               AS author,
            any(quote_text)           AS quote_text,
            sum(served_count)         AS served_count
        FROM quote_counts
        GROUP BY quote_id
        ORDER BY served_count DESC
        LIMIT %(limit)s
        """,
        parameters={"limit": limit},
    )
    rows = result.named_results()
    return {"top_quotes": rows}

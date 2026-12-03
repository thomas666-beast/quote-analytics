import asyncio
import time

import httpx

API_URL = "http://localhost:8000/quote"
TOTAL_REQUESTS = 500      # how many quotes to request in total
CONCURRENCY = 20          # how many requests in flight at once


async def fetch_one(client: httpx.AsyncClient, sem: asyncio.Semaphore) -> bool:
    async with sem:
        try:
            r = await client.get(API_URL, timeout=10)
            return r.status_code == 200
        except Exception:
            return False


async def main():
    sem = asyncio.Semaphore(CONCURRENCY)
    start = time.perf_counter()

    async with httpx.AsyncClient() as client:
        tasks = [fetch_one(client, sem) for _ in range(TOTAL_REQUESTS)]
        results = await asyncio.gather(*tasks)

    elapsed = time.perf_counter() - start
    ok = sum(results)
    print(f"Sent {TOTAL_REQUESTS} requests, {ok} succeeded, {TOTAL_REQUESTS - ok} failed")
    print(f"Elapsed: {elapsed:.2f}s  ({TOTAL_REQUESTS / elapsed:.1f} req/s)")


if __name__ == "__main__":
    asyncio.run(main())

# How much of a database's time could S2 take over?

Measured on the PC, 2026-12-23. No hardware was built or changed for this.

[docs/valkey-plan.md](valkey-plan.md) ended with this question. In Valkey, S2 (the walker
that keeps a hash table itself, `docs/structured-memory.md` step 9) could take over only
7–19% of the time. A hash join looks up millions of keys in one go, so it should suit S2
better. The gate, set before measuring: the part S2 itself takes over is **at least 40%**.

## Answer

**In queries that do little but join, yes. In a standard set of analytical queries, no:**
12.9% with 5 GB of raw data and 15.7% with 10 GB. S2 as it stands could make the whole set
at most 1.13–1.19× as fast, and 1.08–1.12× if it did its part three times as fast. It is
not built into a database.

## What was measured

- **DuckDB 2.0.1**, the official program for Linux, unchanged (MIT licence). It keeps the
  table of a join as 8-byte entries that point to rows, tries many keys in one loop, asks
  for huge pages for that table (seen in use), and skips many lookups with bitmaps and
  Bloom filters.
- **TPC-H**: the 22 queries of the standard, data made by DuckDB's own extension. This is
  not an audited TPC result.
- **Pure joins**: 30 million keys looked up in 10 million rows, 64-bit scattered keys, made
  for this test as the best case for S2.
- **Method** (`tools/duckdb-sample.py`): each query runs again and again with its data in
  memory, the unchanged program is sampled 4,000 times a second for each thread, and the
  samples are sorted by function.

What counts for S2: computing the hash, reading the table, following equal keys, filling
the table. Comparing the key is counted apart. It is also what brings the row into the
CPU's cache, so if S2 compared the keys the CPU would still wait for the row when it copies
the columns. That is the mistake the first gate for Valkey made. The table below leaves
the comparison out ("sure").

## Results

Shares of all threads' time; the total weights each query by its time.

| Queries | Threads | Sure for S2 | With comparing keys | Limit (S2 takes no time) | S2 3× as fast | Limit with GROUP BY too |
| --- | --- | --- | --- | --- | --- | --- |
| Pure joins | 1 | 54.5% | 73.3% | 2.20× | 1.57× | 2.20× |
| Pure joins | 8 | 57.9% | 73.7% | 2.37× | 1.63× | 2.37× |
| TPC-H, 5 GB | 1 | 12.9% | 15.6% | 1.15× | 1.09× | 1.39× |
| TPC-H, 5 GB | 8 | 11.7% | 13.4% | 1.13× | 1.08× | 1.22× |
| TPC-H, 10 GB | 1 | 15.7% | 18.6% | 1.19× | 1.12× | 1.45× |

Single queries differ widely (one thread, 5 GB and 10 GB):

| Query | Sure for S2 | Limit |
| --- | --- | --- |
| Q9 | 47%, 48% | 1.90×, 1.94× |
| Q21 | 37%, 42% | 1.59×, 1.73× |
| Q22 | 25%, 27% | 1.33×, 1.36× |
| Q20 | 22%, 22% | 1.29×, 1.28× |
| Q5 | 12%, 20% | 1.14×, 1.25× |
| the other 17 | 0–18% | 1.00–1.22× |

## What we read from it

- **Real programs already avoid most of the work S2 is good at.** Between the pure joins
  and TPC-H lies DuckDB's own work: filters drop rows before the join, and bitmaps answer
  many lookups without touching the table (up to 32% of a query's time, in Q17).
- **More than half of the time is not a table at all:** unpacking compressed columns,
  comparing, adding up, strings.
- **Grouping is a hash table too.** With 10 GB it takes as much time as S2's whole part
  (15.4%), most of it in one query (Q18, 60%). S2 has no command for "find or add this key,
  then add to its sum". With one, the limit would be 1.22–1.45×.
- **The share grows with the data** (12.9% to 15.7% from 5 to 10 GB), because more of the
  tables fall outside the caches. Larger sizes do not fit this PC's memory.
- Together with Valkey: **searching a table is a small part of two mature programs.**
- **Also bringing the row found into the CPU's cache would help little here.** Comparing
  the key and copying the columns take 31% of the pure joins, but only 4% of TPC-H (one
  thread). In Valkey the same idea raised the limits to 1.5–1.7×.

## How far to trust it

- **A second measure:** the share DuckDB's own profiler gives to its join operators, next
  to the join's parts by sampling. Pure joins: 89–93% by sampling, 93–98% by the profiler.
  TPC-H by query: Q9 59% and 68%, Q21 51% and 48%, Q5 34% and 38%, Q3 31% and 22%. They do
  not measure the same thing: the profiler books the bitmaps under the scan, and general
  functions (copying, strings) under the join that calls them. The largest gaps are where
  the bitmaps weigh most (Q19 23% and 0%, Q17 32% and 13%). All are in the results file.
- **Repeats:** the one-thread runs were made twice (sure part 13.3% and 12.9% for TPC-H,
  56.0% and 54.5% for the pure joins).
- Gathering and building also hold a little work of GROUP BY; comparing keys does too.
- **Limits:** one PC (Core Ultra 7 255H) under WSL2; not the board. S2 handles 32-bit keys
  and values today, DuckDB's are 64-bit. The three times is an assumption, not a
  measurement of S2 against this CPU. DuckDB does not prefetch in its lookup loop, so
  better software could shrink S2's part further; that was not tried. Energy was not
  measured.

## Again

`tools/duckdb-get.sh` (33 MB of downloads, 5 GB of disk), then one at a time with the PC
idle, about a minute each:

```
python3 tools/duckdb-sample.py joins 1
python3 tools/duckdb-sample.py tpch5 1
python3 tools/duckdb-sample.py tpch5 8
python3 tools/duckdb-sample.py tpch10 1
```

Raw output: `results/hashjoin-share.txt`.

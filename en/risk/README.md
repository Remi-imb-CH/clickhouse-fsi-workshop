# Market risk on ClickHouse: a workshop for teams who know in-memory cubes

A hands-on track for engineers and consultants who have built market-risk analytics on an in-memory OLAP cube (ActivePivot / Atoti Server) and want to see how the same workload is modelled, computed and served on ClickHouse.

The workload is the classic "VaR-ES cube": a risk engine produces one **PnL vector** per trade and as-of date (the PnL of the trade under each historical scenario), and Value-at-Risk and Expected Shortfall are read from the vectors **after** they have been summed to the level the user looks at.

Everything is fictional and generated in SQL inside your own ClickHouse service: nothing to download, and the same figures for every attendee.

## What is in the data

| | |
|---|---|
| Bank | "Atlas CIB", 2 legal entities (Paris, London) |
| Hierarchy | legal entity > business line (5) > desk (40) > book (200) |
| Scenarios | 260 historical scenarios per as-of date, with a simulated stress week |
| PnL vectors | `Array(Float64)`, in trade currency (EUR, USD, GBP, JPY, CHF) |
| Three end-of-day runs | 3 × 300,000 trades, sent as JSON messages through bronze, silver and gold: 234 million scenario PnLs |
| One day at full scope | 10,000,000 trades loaded in bulk: 2.6 billion scenario PnLs, about 13 GB on disk |
| Intraday | 5,000 messages every 10 seconds, with the bank KPIs recomputed on each one |

The shapes are those of a production VaR-ES platform. Two things are simplified: each trade has one risk factor, and its PnL is linear in that factor.

## The pipeline

```
risk engine ──JSON──> BRONZE risk.bronze_messages      the message as received
                         │  materialized view: parse, validate
                         ├──> risk.rejected_messages    with the reason
                         v
                      SILVER risk.trade_pnl             one typed row per trade, pnl Array(Float64)
                         │  materialized view: sumForEachState
                         v
                      GOLD   risk.book_pnl              one summed vector per book and currency
                         │  views and functions
                         v
                      KPIs   risk.book_vector, risk.desk_report, risk.kpi_history
```

Both materialized views run inside the INSERT: when an INSERT into bronze returns, the KPIs already include it.

## The files

Run them in order in the SQL console of a ClickHouse Cloud service (or any recent ClickHouse).

| File | Time | What it shows |
|---|---|---|
| `00_setup.sql` | run as is | Reference data, dictionaries, risk functions, the generators |
| `01_bronze_silver_gold.sql` | 15 min | The three layers and the two materialized views; 900,000 messages; rejects; the first KPIs from gold |
| `02_storage_and_vectors.sql` | 5 min | What vectors cost on disk, partitions per as-of date, primary key. Optional: dictionaries, array functions |
| `03_var_es_at_any_level.sql` | 20 min | VaR and ES at any level with `sumForEach`, sub-totals, diversification, incremental and component VaR, scenario drill-down, window functions (day-over-day, ranking) |
| `04_scale.sql` | 15 min | 10 million trades in one statement; the same questions from silver and from gold, measured from the query log |
| `05_realtime_whatif_adjustments.sql` | 20 min | Live KPIs on a 10-second feed, reversal rows, atomic re-run of a day, what-if at query time, sign-off adjustments |
| `06_serving_and_security.sql` | 10 min | Limits, a parameterized view as semantic layer, `ASOF JOIN` for the limit in force on a date, row policies |
| `07_agent.md` | optional | A ClickHouse agent on top of the views, and an app built from one prompt |

**Two-hour session:** 85 minutes of hands-on (the times above) and 35 minutes of slides. Steps marked `(optional)` and `07_agent.md` are for afterwards. Start the 10-million-trade `INSERT` of `04_scale.sql` as soon as part 4 begins: it runs for a few minutes.

Every file ends with a "your turn" step (questions, with the solutions below them) and a checkpoint query that prints `OK` for each thing that should be true.

## Coming from an in-memory cube

| In-memory cube (ActivePivot / Atoti Server) | ClickHouse | Part |
|---|---|---|
| Datastore store, in memory | `MergeTree` table, on disk or object storage | 1, 2 |
| Reference between stores | Dictionary and `dictGet`, or a join | 2 |
| Vector field | `Array(Float64)` column | 1 |
| Slicing hierarchy on the as-of date | `PARTITION BY as_of_date` and a filter | 2 |
| Parent-child hierarchy | Hierarchical dictionary: `dictGetHierarchy`, `dictIsIn` | 2 |
| Native measure: vector sum | `sumForEach(pnl)` | 3 |
| Post-processor (VaR, ES) | SQL function over the summed vector: `risk_var`, `risk_es` | 3 |
| Leaf-level operation (FX conversion) | Expression applied to each row before the sum | 3 |
| Analysis hierarchy on the scenario | `ARRAY JOIN` on the vector | 3 |
| Bitmap / leaf aggregate provider | Incremental materialized view into `AggregatingMergeTree` (gold) | 1, 4 |
| Transaction, new version | Atomic `INSERT`; atomic `REPLACE PARTITION` for a re-run | 5 |
| Branch, what-if | Computed at query time on gold; no branches | 5 |
| Sign-off adjustment | One more row in an adjustments table, merged in a view | 5 |
| Named measures, entitlements | Views, parameterized views, SQL functions; row policies | 6 |

## What ClickHouse does not give you out of the box

Worth saying plainly in any study:

- **No branches.** There is no copy-on-write version of the data to edit. What-if is done by overlaying simulation rows at query time (part 5), which covers scaling, reclassification and candidate trades, but is a different design.
- **No push-based continuous queries.** Summaries are kept up to date at insert time; a client asks again to see the new value.
- **No MDX.** Clients speak SQL. Excel pivot tables over MDX/XMLA need another layer.
- **Aggregates are append-only sums.** Removing or amending a trade is a reversal row or a partition swap (part 5), not an in-place update.
- **No built-in sign-off or limits workflow.** The data model is a few tables (parts 5 and 6); the workflow UI is to be built or bought.

## Keeping an Atoti front end on top of ClickHouse

Atoti Server can query external databases through DirectQuery, and ClickHouse is one of the supported databases, with native handling of vectors through the `Array` type. Its documentation lists what to respect on the ClickHouse side: only plain `MergeTree` tables (and their Replicated or Shared variants), a flat model with few joins, integer join keys, and no native time travel. Branches are not available through DirectQuery.

The silver table of this workshop (`risk.trade_pnl`) follows those constraints on purpose: a plain `MergeTree`, flat, with an integer `book_id`. This workshop does not test DirectQuery itself.

Sources: [DirectQuery on ClickHouse](https://docs.activeviam.com/engine/java-sdk/6.2/directquery/databases/clickhouse), [Vectors in DirectQuery](https://docs.activeviam.com/engine/java-sdk/6.2/directquery/directquery-vectors), [Data versioning](https://docs.activeviam.com/concepts/versions/versions.md).

## Scale

The large day is 10 million trades: 2.6 billion scenario PnLs and about 13 GB. On a small service, set `n = 2000000` in `04_scale.sql`. To go further, raise it: the generator is linear.

## Conventions used

- VaR 99%: rank `floor((1 - 0.99) × 260) + 1`, the 3rd worst scenario. ES 97.5%: the mean of the `floor(0.025 × 260)` = 6 worst. Both are one-line SQL functions in `00_setup.sql`.
- Measures are positive numbers for losses, in EUR unless stated.
- Vectors are `Float64` from end to end.

## When you are done

```sql
SYSTEM STOP VIEW risk.intraday_feed;
SYSTEM STOP VIEW risk.kpi_snapshot;
DROP DATABASE risk;   -- removes everything created by this track
```

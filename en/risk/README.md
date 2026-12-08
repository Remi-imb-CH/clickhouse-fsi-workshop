# Market risk on ClickHouse: a workshop for teams who know in-memory cubes

Version française : [fr/risk/README.md](../../fr/risk/README.md).

A hands-on track for engineers and consultants who have built market-risk analytics on an in-memory OLAP cube (ActivePivot / Atoti Server) and want to see how the same workload is modelled, computed and served on ClickHouse.

The workload is the classic "VaR-ES cube": a risk engine produces, for every position and as-of date, its sensitivities and a **PnL vector** (the PnL of the position under each historical scenario). Value-at-Risk and Expected Shortfall are read from the vectors **after** they have been summed to the level the user looks at.

Everything is generated in SQL inside your own ClickHouse service: nothing to download, and the same figures for every attendee.

## What is in the data

| | |
|---|---|
| Bank | "Atlas CIB", 5 legal entities |
| Hierarchy | legal entity (5), business line (4) > desk (20) > book (100), stored in each row |
| Other attributes | 5,000 counterparties, 10 currencies, instrument, asset class, FRTB risk class, 500 risk factors |
| Scalar measures | `notional_usd`, `mtm_usd`, `delta_usd`, `vega_usd`, `curvature_usd` |
| PnL vectors | `Array(Float32)`, 250 historical 1-day scenarios in USD, with a simulated stress week |
| Volume | 5 business dates × 2,000,000 positions = 10 million rows, 2.5 billion scenario PnLs, about 5 GiB on disk |
| Bronze path | 3 × 100,000 JSON messages through bronze, silver and gold; then 2,000 messages every 10 seconds |
| Changes | 250,000 amendments and cancellations as row versions; one re-run of a date |

Orders of magnitude at full scope: 8.7 trillion USD of notional, a bank VaR 99% of about 52 to 57 million USD per date, and a diversification benefit of about one third between the 20 desks.

PnL vectors are built from the sensitivities: `delta × shock + curvature × (shock² − typical²) + vega × vol shock`, plus a part specific to the trade. Risk factors of a class move together and all classes share a market component, so vectors are correlated. Two things are simplified: each position has one risk factor, and its PnL is this delta-vega-curvature approximation, not a full revaluation.

## One row, in plain words

One row of `cib_risk.market_risk_positions` is one position: one trade of the bank, as valued on one date.

| | Columns | What it says |
|---|---|---|
| Where | `legal_entity`, `business_line`, `desk`, `book`, `counterparty_id` | who holds the trade, and with whom |
| What | `instrument`, `currency`, `asset_class`, `risk_factor_class` | the kind of contract, and what moves its value most |
| How big | `notional_usd`, `mtm_usd` | the size of the contract, and what it is worth today |
| How it reacts | `delta_usd`, `vega_usd`, `curvature_usd` | gain or loss for +1% on the market, for +1 point of volatility, and the non-linear part |
| What if | `pnl_vector` (250 numbers) | gain or loss if the market moved tomorrow as it did on each of the last 250 business days |

VaR 99% is read from the vectors: sum the vectors of the positions of a desk (or a book, or the bank), then take the 3rd worst of the 250 days. ES 97.5% is the average of the 6 worst.

## The pipeline

```
risk engine ──JSON──> BRONZE cib_risk.position_messages        the message as received
                         │  materialized view: parse, validate
                         ├──> cib_risk.rejected_messages        with the reason
                         v
                      SILVER cib_risk.market_risk_positions     one row per position, ReplacingMergeTree
                         │  materialized view: sumForEachState, minus the cancelled versions
                         v
                      GOLD   cib_risk.book_risk_agg             one summed vector per book and risk class
                         │  views
                         v
                      KPIs   cib_risk.book_risk, cib_risk.desk_report, cib_risk.kpi_history
```

Both materialized views run inside the INSERT: when an INSERT into bronze returns, the KPIs already include it.

## The files

Run them in order in the SQL console of a ClickHouse Cloud service (or any recent ClickHouse).

| File | Time | What it shows |
|---|---|---|
| `00_setup.sql` | run as is | Scenarios, risk factors, the booking hierarchy, the measures, the generators |
| `01_bronze_silver_gold.sql` | 15 min | The three layers and the two materialized views; 300,000 messages; rejects; the first KPIs from gold |
| `02_storage_and_vectors.sql` | 5 min | What the columns cost on disk, partitions per as-of date, the sorting key. Optional: array functions |
| `03_var_es_at_any_level.sql` | 20 min | VaR and ES at any level with `sumForEach`, sub-totals, diversification, incremental and component VaR, scenario drill-down, window functions. Optional: sensitivities by risk class |
| `04_scale.sql` | 15 min | 10 million positions in one statement; the same questions from silver and from gold, measured from the query log |
| `05_realtime_whatif_adjustments.sql` | 20 min | Live KPIs on a 10-second feed, 250,000 amendments with `ReplacingMergeTree` and `FINAL`, what-if at query time. Optional: re-run of a date, sign-off adjustments |
| `06_serving_and_security.sql` | 10 min | Limits, a parameterized view as semantic layer, `ASOF JOIN` for the limit in force on a date, row policies |
| `07_agent.md` | optional | A ClickHouse agent on top of the views, and an app built from one prompt |

**Two-hour session:** 85 minutes of hands-on (the times above) and 35 minutes of slides. Steps marked `(optional)` and `07_agent.md` are for afterwards. Start the bulk `INSERT` of `04_scale.sql` as soon as part 4 begins: it runs for a few minutes.

Every file ends with a "your turn" step (questions, with the solutions below them) and a checkpoint query that prints `OK` for each thing that should be true.

## Amendments: what to know

Silver is a `ReplacingMergeTree(version_ts, is_deleted)`: the latest version of a trade wins, and `FINAL` reads it. Gold is a running sum maintained at insert time, so it cannot know by itself that a new row replaces an old one. Every change therefore arrives as a before image (the old version again, with `is_deleted = 1`, which gold subtracts) and, for an amendment, an after image (which gold adds). The checkpoint of part 5 is the reconciliation: gold must equal silver read with `FINAL`.

Two details that matter:

- `as_of_date` is in the sorting key as well as in the partition key. `FINAL` compares sorting keys across partitions, so without it the same trade on two dates would be treated as two versions of one row.
- A trade that moves to another book changes its sorting key. The before image, sent with the old book, takes the old row out.

## Coming from an in-memory cube

| In-memory cube (ActivePivot / Atoti Server) | ClickHouse | Part |
|---|---|---|
| Datastore store, in memory | `ReplacingMergeTree` table, on disk or object storage | 1, 2 |
| Vector field | `Array(Float32)` column | 1 |
| Hierarchies and levels | `LowCardinality` columns, `GROUP BY`, `WITH ROLLUP` | 2, 3 |
| Slicing hierarchy on the as-of date | `PARTITION BY as_of_date` and a filter | 2 |
| Native measure: vector sum | `sumForEach(pnl_vector)` | 3 |
| Post-processor (VaR, ES) | SQL over the summed vector: `risk_var`, `risk_es` | 3 |
| Analysis hierarchy on the scenario | `ARRAY JOIN` on the vector | 3 |
| Bitmap / leaf aggregate provider | Incremental materialized view into `AggregatingMergeTree` (gold) | 1, 4 |
| Transaction, new version of a trade | Atomic `INSERT` of row versions, read with `FINAL` | 5 |
| Reload of a date | Atomic `REPLACE PARTITION` | 5 |
| Branch, what-if | Computed at query time on gold; no branches | 5 |
| Sign-off adjustment | One more row in an adjustments table, merged in a view | 5 |
| Named measures, entitlements | Views, parameterized views; row policies | 6 |

## What ClickHouse does not give you out of the box

Worth saying plainly in any study:

- **No branches.** There is no copy-on-write version of the data to edit. What-if is done by overlaying simulation rows at query time (part 5), which covers scaling and candidate trades, but is a different design.
- **No push-based continuous queries.** Summaries are kept up to date at insert time; a client asks again to see the new value.
- **No MDX.** Clients speak SQL. Excel pivot tables over MDX/XMLA need another layer.
- **Aggregates are running sums.** Amending a trade needs a before image and an after image, or a partition swap (part 5); the pre-aggregate is not updated in place.
- **No built-in sign-off or limits workflow.** The data model is a few tables (parts 5 and 6); the workflow UI is to be built or bought.

## Keeping an Atoti front end on top of ClickHouse

Atoti Server can query external databases through DirectQuery, and ClickHouse is one of the supported databases, with native handling of vectors through the `Array` type. Its documentation lists what to respect on the ClickHouse side: only plain `MergeTree` tables (and their Replicated or Shared variants), a flat model with few joins, integer join keys, and no native time travel. Branches are not available through DirectQuery.

The silver table of this workshop is flat, but it is a `ReplacingMergeTree`, which that documentation does not list: a DirectQuery setup would need a plain `MergeTree` table of current positions next to it. This workshop does not test DirectQuery.

Sources: [DirectQuery on ClickHouse](https://docs.activeviam.com/engine/java-sdk/6.2/directquery/databases/clickhouse), [Vectors in DirectQuery](https://docs.activeviam.com/engine/java-sdk/6.2/directquery/directquery-vectors), [Data versioning](https://docs.activeviam.com/concepts/versions/versions.md).

## Scale

The full scope is 10 million positions: 2.5 billion scenario PnLs and about 5 GiB, roughly 500 bytes per position. To go to 100 million rows and more, add as-of dates or raise the number of trades per date in `04_scale.sql`: the generator and the storage are linear. For 1,000 scenarios instead of 250, see the comment above `cib_risk.generate_positions` in `00_setup.sql`.

## Conventions used

- VaR 99%: rank `floor((1 - 0.99) × 250) + 1`, the 3rd worst scenario. ES 97.5%: the mean of the `floor(0.025 × 250)` = 6 worst. Both are one-line SQL functions in `00_setup.sql`.
- Measures are positive numbers for losses, in USD.
- Vectors are stored as `Float32` and summed in double precision.
- Delta, vega and curvature are the kind of inputs the FRTB standardised approach starts from. The workshop aggregates them; it does not compute a capital charge.

## When you are done

```sql
SYSTEM STOP VIEW cib_risk.intraday_feed;
SYSTEM STOP VIEW cib_risk.kpi_snapshot;
DROP DATABASE cib_risk;   -- removes everything created by this track
```

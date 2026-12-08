-- =====================================================================
--  MARKET RISK ON CLICKHOUSE · 5/6 · Real time: live KPIs, amendments, re-runs, what-if
-- =====================================================================
--  Run query by query. About 20 minutes. Steps 4 and 6 are optional.
--
--  What a risk platform must absorb during the day, and how each is done here:
--    - new trades: messages into bronze; silver and gold follow inside the INSERT
--    - amendments and cancellations: new versions of a row (ReplacingMergeTree), read with FINAL
--    - a late re-run of a whole date: an atomic swap of a partition
--    - a what-if: computed at query time, on top of gold. ClickHouse has no branches
--    - an adjustment: one more row, with its author and its reason


-- STEP 1 · Real time: 2,000 messages every 10 seconds, through bronze, silver and gold
--  A refreshable materialized view plays the role of the risk engine: every 10 seconds it sends
--  2,000 freshly priced trades for 2026-12-04, as JSON messages into bronze.
CREATE MATERIALIZED VIEW IF NOT EXISTS cib_risk.intraday_feed
REFRESH EVERY 10 SECOND APPEND TO cib_risk.position_messages AS
SELECT received_at, payload
FROM cib_risk.generate_messages(as_of = '2026-12-04', first_trade = 50000000 + (toUnixTimestamp(now()) % 1000000) * 2000, trades = 2000);

SYSTEM WAIT VIEW cib_risk.intraday_feed;

--  The KPIs of the bank, live. Run this query several times, a few seconds apart.
SELECT
    now()                                                     AS asked_at,
    sum(trades)                                               AS live_trades,
    live_trades - 2000000                                     AS intraday_trades,
    round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 3)    AS var_99_m_usd,
    round(risk_es(sumForEach(pnl_vector), 0.975) / 1e6, 3)    AS es_975_m_usd,
    round(sum(delta_usd) / 1e6, 2)                            AS net_delta_m_usd
FROM cib_risk.book_risk
WHERE as_of_date = '2026-12-04';
-- What to look for: the trade count grows by 2,000 every 10 seconds and the measures move, while
-- the query still reads a few hundred rows. Nothing is recomputed from the 2 million positions.

--  How fresh is each layer? The age of the last message, and where it is now.
SELECT
    (SELECT max(received_at) FROM cib_risk.position_messages)                                                      AS last_message_received,
    dateDiff('second', last_message_received, now())                                                               AS seconds_ago,
    (SELECT count() FROM cib_risk.position_messages WHERE JSONExtractUInt(payload, 'trade_id') >= 50000000)        AS bronze_intraday,
    (SELECT count() FROM cib_risk.market_risk_positions WHERE as_of_date = '2026-12-04' AND trade_id >= 50000000)  AS silver_intraday,
    (SELECT sum(trades) FROM cib_risk.book_risk WHERE as_of_date = '2026-12-04') - 2000000                         AS gold_intraday;
-- What to look for: the three counts are equal (run it again if a batch landed in between).
-- A message is in the KPIs as soon as it is received.

--  A KPI history: every 10 seconds, the KPIs of the bank are written to a small table.
CREATE OR REPLACE TABLE cib_risk.kpi_history
(
    ts          DateTime  COMMENT 'When the KPIs were computed',
    trades      Int64     COMMENT 'Live trades of the 2026-12-04 run at that time',
    var_99_usd  Float64   COMMENT '99% 1-day VaR of the bank, in USD',
    es_975_usd  Float64   COMMENT '97.5% Expected Shortfall of the bank, in USD',
    delta_usd   Float64   COMMENT 'Net delta of the bank, in USD per 1%'
)
ENGINE = MergeTree ORDER BY ts
COMMENT 'GOLD · Intraday history of the bank KPIs for 2026-12-04, one row every 10 seconds.';

CREATE MATERIALIZED VIEW IF NOT EXISTS cib_risk.kpi_snapshot
REFRESH EVERY 10 SECOND APPEND TO cib_risk.kpi_history AS
SELECT now() AS ts, sum(trades) AS trades,
       risk_var(sumForEach(pnl_vector), 0.99) AS var_99_usd, risk_es(sumForEach(pnl_vector), 0.975) AS es_975_usd,
       sum(delta_usd) AS delta_usd
FROM cib_risk.book_risk
WHERE as_of_date = '2026-12-04';

SYSTEM WAIT VIEW cib_risk.kpi_snapshot;

--  The history with window functions: what each snapshot added, and a one-minute average.
--  (Wait half a minute first, so that the history has a few rows.)
SELECT
    ts,
    trades - lagInFrame(trades, 1, trades) OVER (ORDER BY ts)                                    AS new_trades,
    round(var_99_usd / 1e6, 3)                                                                   AS var_99_m,
    round((var_99_usd - lagInFrame(var_99_usd, 1, var_99_usd) OVER (ORDER BY ts)) / 1e3, 1)      AS move_k_usd,
    round(avg(var_99_usd) OVER (ORDER BY ts ROWS BETWEEN 5 PRECEDING AND CURRENT ROW) / 1e6, 3)  AS avg_last_minute_m
FROM cib_risk.kpi_history
ORDER BY ts DESC
LIMIT 10;
-- What to look for: one more row every 10 seconds, 2,000 new trades per row, and the move of the
-- bank VaR they caused. This is the curve a dashboard draws.


-- STEP 2 · Amendments and cancellations: 250,000 of them
--  Silver is a ReplacingMergeTree: for one trade (one sorting key) the row with the highest
--  version_ts wins, and a winning row with is_deleted = 1 means the trade is cancelled.
--  Gold is a running sum, so it must be told what to take out. Every change therefore arrives as
--      the OLD version again, with is_deleted = 1   ->  gold subtracts it
--      the NEW version (for an amendment)           ->  gold adds it
--  This is what a change-data-capture stream delivers: a before image and an after image.
--  The changes are booked on 2026-12-03, so that the figures hold still while you compare
--  (the live feed only touches 2026-12-04).
SELECT count() AS live_positions, round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 3) AS var_99_m_usd
FROM cib_risk.market_risk_positions FINAL
WHERE as_of_date = '2026-12-03';

--  One trade in eight is touched: 200,000 are resized by +15%, 50,000 are cancelled.
INSERT INTO cib_risk.market_risk_positions
--  the before images: 250,000 rows that take the old versions out
SELECT * REPLACE (now64(3) AS version_ts, 1 AS is_deleted)
FROM (SELECT * FROM cib_risk.market_risk_positions FINAL WHERE as_of_date = '2026-12-03' AND trade_id <= 2000000 AND trade_id % 8 = 3)
UNION ALL
--  the after images: 200,000 amended trades, one millisecond later
SELECT * REPLACE (round(notional_usd * 1.15, -3) AS notional_usd, round(delta_usd * 1.15, 2) AS delta_usd,
                  round(vega_usd * 1.15, 2) AS vega_usd, round(curvature_usd * 1.15, 2) AS curvature_usd,
                  arrayMap(x -> toFloat32(round(x * 1.15)), pnl_vector) AS pnl_vector,
                  now64(3) + INTERVAL 1 MILLISECOND AS version_ts)
FROM cib_risk.market_risk_positions FINAL
WHERE as_of_date = '2026-12-03' AND trade_id <= 2000000 AND trade_id % 8 = 3 AND trade_id % 40 != 3;

--  What silver holds now: the old versions are still there until the parts merge.
SELECT is_deleted, count() AS rows_stored, uniqExact(trade_id) AS trades
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-03'
GROUP BY is_deleted
ORDER BY is_deleted;

--  FINAL keeps the latest version of each trade and drops the cancelled ones. Gold needs no FINAL.
SELECT
    'silver, with FINAL' AS source, count() AS live_positions,
    round(sum(notional_usd) / 1e9, 1) AS notional_bn_usd, round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 3) AS var_99_m_usd
FROM cib_risk.market_risk_positions FINAL
WHERE as_of_date = '2026-12-03'
UNION ALL
SELECT 'gold', sum(trades), round(sum(notional_usd) / 1e9, 1), round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 3)
FROM cib_risk.book_risk
WHERE as_of_date = '2026-12-03'
UNION ALL
SELECT 'silver, without FINAL (wrong)', count(), round(sum(notional_usd) / 1e9, 1), round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 3)
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-03';
-- What to look for: 1,950,000 live positions and the same VaR from silver with FINAL and from
-- gold. Without FINAL, silver counts every version: at position level, always read with FINAL.
-- Two things to keep in mind:
--   - the before image is what keeps gold right. A new version sent alone would be added on top
--     of the old one in gold. The checkpoint of this file is the reconciliation to schedule.
--   - a trade that moves to another book changes its sorting key, so the two versions are not
--     the same row for ReplacingMergeTree. The before image, sent with the OLD book, handles it.


-- STEP 3 · One trade, end to end
--  The versions of one amended trade, then what FINAL returns.
SELECT trade_id, book, version_ts, is_deleted, notional_usd, round(delta_usd) AS delta_usd
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-03' AND trade_id = 11
ORDER BY version_ts;

SELECT trade_id, book, version_ts, is_deleted, notional_usd, round(delta_usd) AS delta_usd
FROM cib_risk.market_risk_positions FINAL
WHERE as_of_date = '2026-12-03' AND trade_id = 11;


-- STEP 4 · (optional) Re-running a whole date: an atomic partition swap
--  The risk engine re-runs 2026-11-30. The new run is prepared in staging tables for silver and
--  gold, then swapped in. Readers see the old run, then the new one, never a mix.
CREATE OR REPLACE TABLE cib_risk.positions_staging AS cib_risk.market_risk_positions;
CREATE OR REPLACE TABLE cib_risk.book_risk_staging AS cib_risk.book_risk_agg;

--  The new run: the same trades plus 20,000 late bookings.
INSERT INTO cib_risk.positions_staging
SELECT * FROM cib_risk.generate_positions(as_of = '2026-11-30', first_trade = 1, trades = 2020000);

INSERT INTO cib_risk.book_risk_staging
SELECT as_of_date, legal_entity, business_line, desk, book, risk_factor_class,
       count(), sum(notional_usd), sum(mtm_usd), sum(delta_usd), sum(vega_usd), sum(curvature_usd), sumForEachState(pnl_vector)
FROM cib_risk.positions_staging
GROUP BY as_of_date, legal_entity, business_line, desk, book, risk_factor_class;

ALTER TABLE cib_risk.market_risk_positions REPLACE PARTITION '2026-11-30' FROM cib_risk.positions_staging;
ALTER TABLE cib_risk.book_risk_agg         REPLACE PARTITION '2026-11-30' FROM cib_risk.book_risk_staging;

SELECT sum(trades) AS trades, round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 3) AS var_99_m_usd
FROM cib_risk.book_risk
WHERE as_of_date = '2026-11-30';
-- What to look for: 2,020,000 trades. The swap itself takes milliseconds: it moves files.
-- The same two statements rebuild gold from silver FINAL if the two ever disagree.


-- STEP 5 · What-if, at query time
--  A simulation is a set of rows: a scaling factor per desk. Nothing is copied or modified.
CREATE OR REPLACE TABLE cib_risk.whatif
(
    simulation  String                  COMMENT 'Name of the simulation',
    desk        LowCardinality(String)  COMMENT 'Desk whose PnL vectors are scaled',
    scale       Float64                 COMMENT 'Multiplier applied to the vectors of the desk: 0 removes it, 1 leaves it unchanged',
    author      String                  COMMENT 'Who created the simulation',
    created_at  DateTime DEFAULT now()  COMMENT 'When it was created'
)
ENGINE = MergeTree ORDER BY (simulation, desk)
COMMENT 'What-if simulations: per simulation, a scaling factor for some desks.';

INSERT INTO cib_risk.whatif (simulation, desk, scale, author) VALUES
    ('Halve Cash Equities', 'Cash Equities', 0.5, 'workshop'),
    ('Exit Delta One', 'Delta One', 0, 'workshop'),
    ('Double G10 FX', 'G10 FX', 2, 'workshop');

--  The base case and the three simulations, side by side, in one query.
SELECT
    simulation,
    round(risk_var(sumForEach(arrayMap(x -> x * ifNull(scale, 1), pnl_vector)), 0.99) / 1e6, 2)  AS var_99_m_usd,
    round(risk_es(sumForEach(arrayMap(x -> x * ifNull(scale, 1), pnl_vector)), 0.975) / 1e6, 2)  AS es_975_m_usd
FROM
(
    SELECT s.simulation AS simulation, b.desk AS desk, b.pnl_vector AS pnl_vector
    FROM (SELECT desk, pnl_vector FROM cib_risk.book_risk WHERE as_of_date = '2026-12-03') AS b
    CROSS JOIN (SELECT DISTINCT simulation FROM cib_risk.whatif UNION ALL SELECT '(base)') AS s
) AS cells
LEFT JOIN cib_risk.whatif AS w ON w.simulation = cells.simulation AND w.desk = cells.desk
GROUP BY simulation
ORDER BY simulation
SETTINGS join_use_nulls = 1;
-- What to look for: four states of the bank computed from 4 x 500 gold vectors. A hundred
-- simulations would be 50,000 vectors: still a small query.
-- join_use_nulls = 1 makes an unmatched LEFT JOIN return NULL (the SQL standard) instead of 0.

--  Pre-trade check: what does one candidate trade add to the bank VaR?
WITH
    (SELECT sumForEach(pnl_vector) FROM cib_risk.book_risk WHERE as_of_date = '2026-12-03')  AS bank_v,
    (SELECT (arrayMap(x -> 200 * x, pnl_vector), instrument, 200 * notional_usd)
     FROM cib_risk.generate_positions(as_of = '2026-12-03', first_trade = 90000001, trades = 1)) AS candidate
SELECT
    candidate.2                                                                         AS instrument,
    round(candidate.3 / 1e9, 2)                                                         AS notional_bn_usd,
    round(risk_var(bank_v, 0.99) / 1e6, 3)                                              AS bank_var_m,
    round(risk_var(candidate.1, 0.99) / 1e6, 3)                                         AS candidate_standalone_m,
    round(risk_var(arrayMap((b, c) -> b + c, bank_v, candidate.1), 0.99) / 1e6, 3)      AS bank_var_with_trade_m,
    round(bank_var_with_trade_m - bank_var_m, 3)                                        AS incremental_m;


-- STEP 6 · (optional) Sign-off adjustments: one more row, with an author
CREATE OR REPLACE TABLE cib_risk.adjustment
(
    as_of_date         Date                    COMMENT 'As-of date the adjustment applies to',
    book               LowCardinality(String)  COMMENT 'Book the adjustment applies to',
    risk_factor_class  LowCardinality(String)  COMMENT 'FRTB risk class the adjustment applies to',
    reason             String                  COMMENT 'Why the adjustment was made',
    author             String                  COMMENT 'Who made it',
    created_at         DateTime DEFAULT now()  COMMENT 'When it was made',
    pnl_vector         Array(Float32)          COMMENT 'Add-on PnL vector in USD, 250 scenarios'
)
ENGINE = MergeTree ORDER BY (as_of_date, book)
COMMENT 'Sign-off adjustments: add-on PnL vectors, one row per adjustment. Never updated, only added.';

--  A model reserve on one book: 3 million USD more loss in each of the five stress scenarios.
INSERT INTO cib_risk.adjustment (as_of_date, book, risk_factor_class, reason, author, pnl_vector)
SELECT '2026-12-03', 'G10 FX London', 'FX', 'Model reserve: stress week under-estimated on FX forwards', 'risk.control',
       arrayMap(s -> toFloat32(if(dictGet('cib_risk.dict_scenario', 'stress', toUInt16(s + risk_off('2026-12-03'))) = 1, -3000000, 0)), range(1, 251));

--  The signed-off view: the engine output plus the adjustments, with the hierarchy of the book.
CREATE OR REPLACE VIEW cib_risk.book_risk_signed AS
SELECT as_of_date, legal_entity, business_line, desk, book, risk_factor_class, pnl_vector
FROM cib_risk.book_risk
UNION ALL
SELECT a.as_of_date, b.legal_entity, b.business_line, b.desk, a.book, a.risk_factor_class, a.pnl_vector
FROM cib_risk.adjustment AS a
INNER JOIN cib_risk.book_ref AS b ON b.book = a.book;

SELECT
    'G10 FX' AS desk,
    (SELECT round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2) FROM cib_risk.book_risk
      WHERE as_of_date = '2026-12-03' AND desk = 'G10 FX')        AS var_engine_m,
    (SELECT round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2) FROM cib_risk.book_risk_signed
      WHERE as_of_date = '2026-12-03' AND desk = 'G10 FX')        AS var_signed_off_m;

SELECT as_of_date, book, reason, author, created_at
FROM cib_risk.adjustment;
-- What to look for: the adjusted VaR is higher, the engine output is untouched, and the audit
-- trail is a plain table.


-- STEP 7 · Your turn
--  a) Add a simulation of your own to cib_risk.whatif (for example: remove the desk 'Energy')
--     and run the what-if query of step 5 again.
--  b) Cancel trade 12 on 2026-12-03, then check it with and without FINAL.
--  c) How much did the bank VaR of 2026-12-04 move in the last two minutes?
--
--  Solutions:
--  a) INSERT INTO cib_risk.whatif (simulation, desk, scale, author) VALUES ('Exit Energy', 'Energy', 0, 'me');
--  b) INSERT INTO cib_risk.market_risk_positions
--     SELECT * REPLACE (now64(3) AS version_ts, 1 AS is_deleted)
--     FROM cib_risk.market_risk_positions FINAL WHERE as_of_date = '2026-12-03' AND trade_id = 12;
--     SELECT count() FROM cib_risk.market_risk_positions       WHERE as_of_date = '2026-12-03' AND trade_id = 12;   -- 2 versions
--     SELECT count() FROM cib_risk.market_risk_positions FINAL WHERE as_of_date = '2026-12-03' AND trade_id = 12;   -- 0: cancelled
--  c) SELECT round((argMax(var_99_usd, ts) - argMin(var_99_usd, ts)) / 1e6, 3) AS move_m_usd, count() AS snapshots
--     FROM cib_risk.kpi_history WHERE ts > now() - INTERVAL 2 MINUTE;


-- CHECKPOINT 5/6
--  The reconciliation: gold must equal silver read with FINAL.
SELECT
    (SELECT count() FROM cib_risk.market_risk_positions WHERE as_of_date = '2026-12-04' AND trade_id >= 50000000) > 0 ? 'OK' : 'KO' AS intraday_trades_arrived,
    (SELECT count() FROM cib_risk.market_risk_positions FINAL WHERE as_of_date = '2026-12-03')
      = (SELECT sum(trades) FROM cib_risk.book_risk WHERE as_of_date = '2026-12-03') ? 'OK' : 'KO'                                AS gold_equals_silver_final,
    abs((SELECT risk_var(sumForEach(pnl_vector), 0.99) FROM cib_risk.market_risk_positions FINAL WHERE as_of_date = '2026-12-03')
      - (SELECT risk_var(sumForEach(pnl_vector), 0.99) FROM cib_risk.book_risk WHERE as_of_date = '2026-12-03')) < 1 ? 'OK' : 'KO' AS same_var,
    (SELECT count() FROM cib_risk.whatif) >= 3 ? 'OK' : 'KO'                                                                       AS simulations_stored;

-- =====================================================================
--  MARKET RISK ON CLICKHOUSE · 3/5 · Pre-aggregation and scale
-- =====================================================================
--  Run query by query. About 20 minutes.
--
--  In 2/5 every query summed the trade vectors on the fly: the equivalent of a just-in-time
--  aggregate provider. A cube usually adds bitmap or leaf providers, which keep partially
--  aggregated values and are updated at each transaction.
--  The ClickHouse equivalent is an incremental materialized view writing into an
--  AggregatingMergeTree table: one summed vector per book and currency, updated at each INSERT.
--
--  Each comparison below is tagged with log_comment; the last step reads the query log and
--  prints durations and rows read side by side.


-- STEP 1 · The pre-aggregated table: one vector per as-of date, book and currency
--  pnl holds an aggregation STATE: the running element-wise sum of the vectors inserted so far.
--  The currency stays in the key, so the FX conversion can still be applied after the fact.
CREATE OR REPLACE TABLE risk.book_pnl
(
    as_of_date  Date                                       COMMENT 'As-of date',
    book_id     UInt16                                     COMMENT 'Book',
    ccy         LowCardinality(String)                     COMMENT 'Currency of the summed vector',
    trades      SimpleAggregateFunction(sum, UInt64)       COMMENT 'Number of trades summed',
    pnl         AggregateFunction(sumForEach, Array(Float64)) COMMENT 'State of the element-wise sum of the PnL vectors. Read with sumForEachMerge(pnl)'
)
ENGINE = AggregatingMergeTree
PARTITION BY as_of_date
ORDER BY (book_id, ccy)
COMMENT 'PnL vectors pre-aggregated per book and currency. Maintained by risk.mv_book_pnl at insert time.';

--  The materialized view: runs on every block inserted into risk.trade_pnl.
CREATE MATERIALIZED VIEW IF NOT EXISTS risk.mv_book_pnl TO risk.book_pnl AS
SELECT as_of_date, book_id, ccy, count() AS trades, sumForEachState(pnl) AS pnl
FROM risk.trade_pnl
GROUP BY as_of_date, book_id, ccy;

--  A materialized view only sees what is inserted after its creation. The three days already
--  loaded are backfilled once, with the same SELECT:
INSERT INTO risk.book_pnl
SELECT as_of_date, book_id, ccy, count() AS trades, sumForEachState(pnl) AS pnl
FROM risk.trade_pnl
GROUP BY as_of_date, book_id, ccy;


-- STEP 2 · A bigger day: 2 million trades, 520 million scenario PnLs
--  On 2026-12-04 the scope of the platform grows from 300,000 to 2,000,000 trades (think of the
--  other regions joining). One INSERT: the trade table and the pre-aggregated table are both fed by it.
INSERT INTO risk.trade_pnl SELECT * FROM risk.generate_trades(as_of = '2026-12-04', start = 0, n = 2000000);

SELECT *
FROM
(
    SELECT 'risk.trade_pnl' AS table_name, as_of_date, count() AS vectors, sum(length(pnl)) AS scenario_pnls
    FROM risk.trade_pnl GROUP BY as_of_date
    UNION ALL
    SELECT 'risk.book_pnl' AS table_name, as_of_date, uniqExact(book_id, ccy) AS vectors, vectors * 260 AS scenario_pnls
    FROM risk.book_pnl GROUP BY as_of_date
)
ORDER BY table_name DESC, as_of_date;
-- What to look for: for 2026-12-04, 2,000,000 vectors on one side, 1,000 on the other (200 books × 5
-- currencies). The pre-aggregated table may hold a few more physical rows until its parts merge:
-- queries always go through sumForEachMerge, which gives the same result before and after the merge.


-- STEP 3 · A view that hides the plumbing: one EUR vector per book
--  Merge the states, convert each currency, sum the five currencies of a book.
CREATE OR REPLACE VIEW risk.book_vector AS
SELECT as_of_date, book_id, sum(trades) AS trades, sumForEach(v_eur) AS pnl_eur
FROM
(
    SELECT as_of_date, book_id, ccy, sum(trades) AS trades,
           risk_convert(sumForEachMerge(pnl), as_of_date, ccy, 'EUR') AS v_eur
    FROM risk.book_pnl
    GROUP BY as_of_date, book_id, ccy
)
GROUP BY as_of_date, book_id;

SELECT book_id, dictGet('risk.dict_book', 'book', book_id) AS book, trades, round(risk_var(pnl_eur, 0.99) / 1e6, 2) AS var_99_m_eur
FROM risk.book_vector
WHERE as_of_date = '2026-12-04'
ORDER BY var_99_m_eur DESC
LIMIT 5;


-- STEP 4 · Same question, two paths
--  a) The bank VaR and ES from the trades (just in time) ...
SELECT
    round(risk_var(sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')), 0.99) / 1e6, 2)  AS var_99_m_eur,
    round(risk_es(sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')), 0.975) / 1e6, 2)  AS es_975_m_eur
FROM risk.trade_pnl
WHERE as_of_date = '2026-12-04'
SETTINGS log_comment = 'risk|1 bank VaR|before';

--     ... and from the pre-aggregated vectors.
SELECT
    round(risk_var(sumForEach(pnl_eur), 0.99) / 1e6, 2)  AS var_99_m_eur,
    round(risk_es(sumForEach(pnl_eur), 0.975) / 1e6, 2)  AS es_975_m_eur
FROM risk.book_vector
WHERE as_of_date = '2026-12-04'
SETTINGS log_comment = 'risk|1 bank VaR|after';
-- What to look for: the same two numbers, to the cent. 2,000,000 rows read against about 1,000.

--  b) The whole hierarchy with sub-totals, from the trades ...
SELECT
    dictGet('risk.dict_book', 'legal_entity', book_id)   AS legal_entity,
    dictGet('risk.dict_book', 'business_line', book_id)  AS business_line,
    dictGet('risk.dict_book', 'desk', book_id)           AS desk,
    round(risk_var(sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')), 0.99) / 1e6, 2) AS var_99_m_eur
FROM risk.trade_pnl
WHERE as_of_date = '2026-12-04'
GROUP BY legal_entity, business_line, desk WITH ROLLUP
ORDER BY legal_entity, business_line, desk
LIMIT 12
SETTINGS log_comment = 'risk|2 hierarchy with sub-totals|before';

--     ... and from the pre-aggregated vectors.
SELECT
    dictGet('risk.dict_book', 'legal_entity', book_id)   AS legal_entity,
    dictGet('risk.dict_book', 'business_line', book_id)  AS business_line,
    dictGet('risk.dict_book', 'desk', book_id)           AS desk,
    round(risk_var(sumForEach(pnl_eur), 0.99) / 1e6, 2)  AS var_99_m_eur
FROM risk.book_vector
WHERE as_of_date = '2026-12-04'
GROUP BY legal_entity, business_line, desk WITH ROLLUP
ORDER BY legal_entity, business_line, desk
LIMIT 12
SETTINGS log_comment = 'risk|2 hierarchy with sub-totals|after';

--  c) Four as-of dates at once, per business line, from the trades ...
SELECT
    dictGet('risk.dict_book', 'business_line', book_id) AS business_line,
    as_of_date,
    round(risk_var(sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')), 0.99) / 1e6, 2) AS var_99_m_eur
FROM risk.trade_pnl
GROUP BY business_line, as_of_date
ORDER BY business_line, as_of_date
LIMIT 8
SETTINGS log_comment = 'risk|3 four as-of dates|before';

--     ... and from the pre-aggregated vectors.
SELECT
    dictGet('risk.dict_book', 'business_line', book_id) AS business_line,
    as_of_date,
    round(risk_var(sumForEach(pnl_eur), 0.99) / 1e6, 2) AS var_99_m_eur
FROM risk.book_vector
GROUP BY business_line, as_of_date
ORDER BY business_line, as_of_date
LIMIT 8
SETTINGS log_comment = 'risk|3 four as-of dates|after';


-- STEP 5 · What the pre-aggregated table cannot answer
--  It knows books and currencies. A question on another attribute goes back to the trades:
--  that is the just-in-time path, and it stays available.
--  VaR by instrument type, on one replica ...
SELECT instrument, count() AS trades,
       round(risk_var(sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')), 0.99) / 1e6, 2) AS var_99_m_eur
FROM risk.trade_pnl
WHERE as_of_date = '2026-12-04'
GROUP BY instrument
ORDER BY var_99_m_eur DESC
LIMIT 5
SETTINGS log_comment = 'risk|4 trade-level scan, parallel replicas|before';

--  ... and the same scan spread over all the replicas of the service.
SELECT instrument, count() AS trades,
       round(risk_var(sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')), 0.99) / 1e6, 2) AS var_99_m_eur
FROM risk.trade_pnl
WHERE as_of_date = '2026-12-04'
GROUP BY instrument
ORDER BY var_99_m_eur DESC
LIMIT 5
SETTINGS enable_parallel_replicas = 1, log_comment = 'risk|4 trade-level scan, parallel replicas|after';
-- What to look for: same result. With 3 replicas the scan is shared; with one replica nothing
-- changes. If instrument became a frequent axis, a second materialized view keyed by
-- (book_id, ccy, instrument) would serve it: the equivalent of adding a partial aggregate provider.


-- STEP 6 · Drill-down still reads only what it needs
--  From the pre-aggregated desk level down to the trades of one book: the primary key does the work.
SELECT trade_id, instrument, ccy, round(risk_var(risk_convert(pnl, as_of_date, ccy, 'EUR'), 0.99)) AS standalone_var_eur
FROM risk.trade_pnl
WHERE as_of_date = '2026-12-04' AND book_id = 17
ORDER BY standalone_var_eur DESC
LIMIT 5
SETTINGS log_comment = 'risk|5 drill-down to one book|after';


-- STEP 7 · The scoreboard
--  The query log is written every few seconds: if a line is missing, wait 10 seconds and run again.
SELECT
    lever,
    argMaxIf(query_duration_ms, event_time, phase = 'before')                    AS before_ms,
    argMaxIf(query_duration_ms, event_time, phase = 'after')                     AS after_ms,
    formatReadableQuantity(argMaxIf(read_rows, event_time, phase = 'before'))    AS rows_read_before,
    formatReadableQuantity(argMaxIf(read_rows, event_time, phase = 'after'))     AS rows_read_after,
    formatReadableSize(argMaxIf(read_bytes, event_time, phase = 'before'))       AS bytes_read_before,
    formatReadableSize(argMaxIf(read_bytes, event_time, phase = 'after'))        AS bytes_read_after
FROM
(
    SELECT splitByChar('|', log_comment)[2] AS lever, splitByChar('|', log_comment)[3] AS phase,
           event_time, query_duration_ms, read_rows, read_bytes
    FROM clusterAllReplicas('default', system.query_log)
    WHERE type = 'QueryFinish' AND is_initial_query
      AND log_comment LIKE 'risk|%'
      AND event_time > now() - INTERVAL 1 HOUR
)
GROUP BY lever
ORDER BY lever;
-- What to look for: levers 1 to 3 read about a thousand rows instead of millions. Lever 4 reads the
-- same rows with more compute. Lever 5 has no "before": it reads one book out of 200.


-- CHECKPOINT 3/5
SELECT
    (SELECT count() FROM risk.trade_pnl WHERE as_of_date = '2026-12-04') = 2000000 ? 'OK' : 'KO'  AS big_day_loaded,
    (SELECT sum(trades) FROM risk.book_vector) = (SELECT count() FROM risk.trade_pnl) ? 'OK' : 'KO' AS same_trade_count,
    abs((SELECT risk_var(sumForEach(pnl_eur), 0.99) FROM risk.book_vector WHERE as_of_date = '2026-12-03')
      - (SELECT risk_var(sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')), 0.99) FROM risk.trade_pnl WHERE as_of_date = '2026-12-03')) < 1 ? 'OK' : 'KO' AS same_var;

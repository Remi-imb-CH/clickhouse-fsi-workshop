-- =====================================================================
--  MARKET RISK ON CLICKHOUSE · 4/6 · Scale: 5 million positions, 1.25 billion scenario PnLs
-- =====================================================================
--  Run query by query. About 15 minutes. Step 4 is optional.
--
--  So far: 100,000 positions per date on three dates. Here the full scope is loaded: 1 million
--  positions per date on five business dates, 5 million rows. Then the same questions are asked
--  from silver (all the positions) and from gold (the summed vectors). Each comparison is tagged
--  with log_comment; the last step reads the query log and prints durations and rows read.


-- STEP 1 · The full scope: 5 dates x 1 million positions
--  At this size the engine hands the data over in columns (the bulk path), straight into silver.
--  Gold follows through the same materialized view. One INSERT per as-of date: run them one
--  after the other, each takes well under a minute. In total 4.7 million rows and 1.2 billion
--  scenario PnLs are computed, sorted, compressed and written (the first 100,000 trades of the
--  first three dates are already there).
--  max_block_size keeps the memory of the generator small: it builds 8,192 vectors at a time.
--  To go to 100 million rows and more: add as-of dates, or raise the number of trades per date.
--  The cost is linear: about 500 bytes per position.
INSERT INTO cib_risk.market_risk_positions
SELECT untuple(p) FROM (SELECT gen_position(number + 100001, toDate('2026-11-30')) AS p FROM numbers_mt(900000))
SETTINGS max_block_size = 8192;

INSERT INTO cib_risk.market_risk_positions
SELECT untuple(p) FROM (SELECT gen_position(number + 100001, toDate('2026-12-01')) AS p FROM numbers_mt(900000))
SETTINGS max_block_size = 8192;

INSERT INTO cib_risk.market_risk_positions
SELECT untuple(p) FROM (SELECT gen_position(number + 100001, toDate('2026-12-02')) AS p FROM numbers_mt(900000))
SETTINGS max_block_size = 8192;

INSERT INTO cib_risk.market_risk_positions
SELECT untuple(p) FROM (SELECT gen_position(number + 1, toDate('2026-12-03')) AS p FROM numbers_mt(1000000))
SETTINGS max_block_size = 8192;

INSERT INTO cib_risk.market_risk_positions
SELECT untuple(p) FROM (SELECT gen_position(number + 1, toDate('2026-12-04')) AS p FROM numbers_mt(1000000))
SETTINGS max_block_size = 8192;

SELECT *
FROM
(
    SELECT 'silver' AS layer, as_of_date, count() AS vectors, sum(length(pnl_vector)) AS scenario_pnls
    FROM cib_risk.market_risk_positions GROUP BY as_of_date
    UNION ALL
    SELECT 'gold' AS layer, as_of_date, count() AS vectors, vectors * 250 AS scenario_pnls
    FROM cib_risk.book_risk GROUP BY as_of_date
)
ORDER BY layer DESC, as_of_date;
-- What to look for: per date, 1,000,000 vectors in silver and 500 in gold (100 books x 5 risk
-- classes). Gold may hold a few more physical rows until its parts merge: queries go through
-- sumForEachMerge, which gives the same result before and after the merge.

--  The bank at full scope, per date, from gold:
SELECT
    as_of_date,
    sum(trades)                                                     AS trades,
    round(sum(notional_usd) / 1e12, 2)                              AS notional_trillion_usd,
    round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2)          AS var_99_m_usd,
    round(risk_es(sumForEach(pnl_vector), 0.975) / 1e6, 2)          AS es_975_m_usd
FROM cib_risk.book_risk
GROUP BY as_of_date
ORDER BY as_of_date;


-- STEP 2 · Same question, from silver and from gold
--  a) The bank VaR and ES from silver: 1 million vectors are summed ...
SELECT
    round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2)  AS var_99_m_usd,
    round(risk_es(sumForEach(pnl_vector), 0.975) / 1e6, 2)  AS es_975_m_usd
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-04'
SETTINGS log_comment = 'risk|1 bank VaR, one date|before';

--     ... and from gold.
SELECT
    round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2)  AS var_99_m_usd,
    round(risk_es(sumForEach(pnl_vector), 0.975) / 1e6, 2)  AS es_975_m_usd
FROM cib_risk.book_risk
WHERE as_of_date = '2026-12-04'
SETTINGS log_comment = 'risk|1 bank VaR, one date|after';
-- What to look for: the same two numbers. 1,000,000 rows read against about 500.

--  b) The whole hierarchy with sub-totals, from silver ...
SELECT legal_entity, business_line, desk, round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2) AS var_99_m_usd
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-04'
GROUP BY legal_entity, business_line, desk WITH ROLLUP
ORDER BY legal_entity, business_line, desk
LIMIT 12
SETTINGS log_comment = 'risk|2 hierarchy with sub-totals|before';

--     ... and from gold.
SELECT legal_entity, business_line, desk, round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2) AS var_99_m_usd
FROM cib_risk.book_risk
WHERE as_of_date = '2026-12-04'
GROUP BY legal_entity, business_line, desk WITH ROLLUP
ORDER BY legal_entity, business_line, desk
LIMIT 12
SETTINGS log_comment = 'risk|2 hierarchy with sub-totals|after';

--  c) Five as-of dates per risk class, from silver: all 5 million vectors ...
SELECT risk_factor_class, as_of_date, round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2) AS var_99_m_usd
FROM cib_risk.market_risk_positions
GROUP BY risk_factor_class, as_of_date
ORDER BY risk_factor_class, as_of_date
LIMIT 10
SETTINGS log_comment = 'risk|3 five dates by risk class|before';

--     ... and from gold.
SELECT risk_factor_class, as_of_date, round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2) AS var_99_m_usd
FROM cib_risk.book_risk
GROUP BY risk_factor_class, as_of_date
ORDER BY risk_factor_class, as_of_date
LIMIT 10
SETTINGS log_comment = 'risk|3 five dates by risk class|after';


-- STEP 3 · What gold cannot answer
--  Gold knows the hierarchy and the risk class. A question on another attribute goes back to
--  silver, which stays available: 250 million values are scanned for one date.
--  VaR by instrument type, on one replica ...
SELECT instrument, count() AS positions, round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2) AS var_99_m_usd
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-04'
GROUP BY instrument
ORDER BY var_99_m_usd DESC
LIMIT 5
SETTINGS log_comment = 'risk|4 position-level scan, parallel replicas|before';

--  ... and the same scan spread over all the replicas of the service.
SELECT instrument, count() AS positions, round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2) AS var_99_m_usd
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-04'
GROUP BY instrument
ORDER BY var_99_m_usd DESC
LIMIT 5
SETTINGS enable_parallel_replicas = 1, log_comment = 'risk|4 position-level scan, parallel replicas|after';
-- What to look for: same result. With 3 replicas the scan is shared; with one replica nothing
-- changes. If instrument or counterparty became a frequent axis, a second materialized view
-- keyed by that column would serve it.


-- STEP 4 · (optional) Drill-down still reads only what it needs
--  From a desk in gold down to the positions of one book in silver: the sorting key does the work.
SELECT trade_id, instrument, counterparty_id, round(notional_usd / 1e6, 1) AS notional_m_usd, round(risk_var(pnl_vector, 0.99)) AS standalone_var_usd
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-04' AND legal_entity = 'Atlas CIB UK Ltd' AND business_line = 'Rates'
  AND desk = 'G10 Swaps' AND book = 'G10 Swaps London'
ORDER BY standalone_var_usd DESC
LIMIT 5
SETTINGS log_comment = 'risk|5 drill-down to one book|after';


-- STEP 5 · The scoreboard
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
-- What to look for: levers 1 to 3 read a few hundred or thousand rows instead of millions.
-- Lever 4 reads the same rows with more compute. Lever 5 has no "before": it reads one book.


-- STEP 6 · Your turn
--  a) The five desks with the largest VaR on 2026-12-04, from gold.
--  b) The same question from silver. Compare the duration and the rows read.
--  c) How much disk does silver use for the five dates, and how many bytes per position?
--
--  Solutions:
--  a) SELECT desk, round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2) AS var_99_m
--     FROM cib_risk.book_risk WHERE as_of_date = '2026-12-04' GROUP BY desk ORDER BY var_99_m DESC LIMIT 5;
--  b) SELECT desk, round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2) AS var_99_m
--     FROM cib_risk.market_risk_positions WHERE as_of_date = '2026-12-04' GROUP BY desk ORDER BY var_99_m DESC LIMIT 5;
--  c) SELECT formatReadableSize(sum(bytes_on_disk)) AS on_disk, round(sum(bytes_on_disk) / sum(rows)) AS bytes_per_position
--     FROM system.parts WHERE database = 'cib_risk' AND table = 'market_risk_positions' AND active;


-- CHECKPOINT 4/6
SELECT
    (SELECT count() FROM cib_risk.market_risk_positions) = 5000000 ? 'OK' : 'KO'                                 AS five_million_loaded,
    (SELECT sum(trades) FROM cib_risk.book_risk) = (SELECT count() FROM cib_risk.market_risk_positions) ? 'OK' : 'KO' AS same_trade_count,
    abs((SELECT risk_var(sumForEach(pnl_vector), 0.99) FROM cib_risk.book_risk WHERE as_of_date = '2026-12-02')
      - (SELECT risk_var(sumForEach(pnl_vector), 0.99) FROM cib_risk.market_risk_positions WHERE as_of_date = '2026-12-02')) < 1 ? 'OK' : 'KO' AS same_var;

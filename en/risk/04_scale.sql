-- =====================================================================
--  MARKET RISK ON CLICKHOUSE · 4/6 · Scale: 10 million trades, 2.6 billion scenario PnLs
-- =====================================================================
--  Run query by query. About 15 minutes. Step 4 is optional.
--
--  So far: 900,000 trades. Here one as-of date receives 10 million trades in one statement,
--  then the same questions are asked from silver (all the trades) and from gold (the summed
--  vectors). Each comparison is tagged with log_comment; the last step reads the query log and
--  prints durations and rows read side by side.


-- STEP 1 · A day at full scope: 10 million trades, 2.6 billion scenario PnLs
--  On 2026-12-04 the whole group is loaded: 10 million trades instead of 300,000. At this size the
--  engine hands the data over in columns (the bulk path) straight into silver; gold follows through
--  the same materialized view. One INSERT, a few minutes: about 13 GB are computed, sorted,
--  compressed and written. On a small service, use n = 2000000.
--  While it runs, open a second tab and run:  SELECT count() FROM risk.trade_pnl WHERE as_of_date = '2026-12-04';
INSERT INTO risk.trade_pnl SELECT * FROM risk.generate_trades(as_of = '2026-12-04', start = 0, n = 10000000);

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
-- What to look for: for 2026-12-04, 10,000,000 vectors on one side, 1,000 on the other (200 books × 5
-- currencies). The pre-aggregated table may hold a few more physical rows until its parts merge:
-- queries always go through sumForEachMerge, which gives the same result before and after the merge.


SELECT book_id, dictGet('risk.dict_book', 'book', book_id) AS book, trades, round(risk_var(pnl_eur, 0.99) / 1e6, 2) AS var_99_m_eur
FROM risk.book_vector
WHERE as_of_date = '2026-12-04'
ORDER BY var_99_m_eur DESC
LIMIT 5;


-- STEP 2 · Same question, from silver and from gold
--  a) The bank VaR and ES from silver: 10 million vectors are converted and summed ...
SELECT
    round(risk_var(sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')), 0.99) / 1e6, 2)  AS var_99_m_eur,
    round(risk_es(sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')), 0.975) / 1e6, 2)  AS es_975_m_eur
FROM risk.trade_pnl
WHERE as_of_date = '2026-12-04'
SETTINGS log_comment = 'risk|1 bank VaR|before';

--     ... and from gold.
SELECT
    round(risk_var(sumForEach(pnl_eur), 0.99) / 1e6, 2)  AS var_99_m_eur,
    round(risk_es(sumForEach(pnl_eur), 0.975) / 1e6, 2)  AS es_975_m_eur
FROM risk.book_vector
WHERE as_of_date = '2026-12-04'
SETTINGS log_comment = 'risk|1 bank VaR|after';
-- What to look for: the same two numbers, to the cent. 10,000,000 rows read against about 1,000.

--  b) The whole hierarchy with sub-totals, from silver ...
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

--     ... and from gold.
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

--  c) Four as-of dates at once, per business line, from silver ...
SELECT
    dictGet('risk.dict_book', 'business_line', book_id) AS business_line,
    as_of_date,
    round(risk_var(sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')), 0.99) / 1e6, 2) AS var_99_m_eur
FROM risk.trade_pnl
GROUP BY business_line, as_of_date
ORDER BY business_line, as_of_date
LIMIT 8
SETTINGS log_comment = 'risk|3 four as-of dates|before';

--     ... and from gold.
SELECT
    dictGet('risk.dict_book', 'business_line', book_id) AS business_line,
    as_of_date,
    round(risk_var(sumForEach(pnl_eur), 0.99) / 1e6, 2) AS var_99_m_eur
FROM risk.book_vector
GROUP BY business_line, as_of_date
ORDER BY business_line, as_of_date
LIMIT 8
SETTINGS log_comment = 'risk|3 four as-of dates|after';


-- STEP 3 · What gold cannot answer
--  Gold knows books and currencies. A question on another attribute goes back to silver,
--  which stays available: 2.6 billion values are scanned.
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
-- (book_id, ccy, instrument) would serve it.


-- STEP 4 · (optional) Drill-down still reads only what it needs
--  From a desk in gold down to the trades of one book in silver: the primary key does the work.
SELECT trade_id, instrument, ccy, round(risk_var(risk_convert(pnl, as_of_date, ccy, 'EUR'), 0.99)) AS standalone_var_eur
FROM risk.trade_pnl
WHERE as_of_date = '2026-12-04' AND book_id = 17
ORDER BY standalone_var_eur DESC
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
-- What to look for: levers 1 to 3 read about a thousand rows instead of millions. Lever 4 reads the
-- same rows with more compute. Lever 5 has no "before": it reads one book out of 200.


-- STEP 6 · Your turn
--  a) The five desks with the largest VaR on 2026-12-04, from gold. How many rows were read?
--  b) The same question from silver. Compare the duration and the rows read.
--  c) How much disk does the 2026-12-04 partition of silver use, and how many bytes per scenario PnL?
--
--  Solutions:
--  a) SELECT dictGet('risk.dict_book', 'desk', book_id) AS desk, round(risk_var(sumForEach(pnl_eur), 0.99) / 1e6, 2) AS var_99_m
--     FROM risk.book_vector WHERE as_of_date = '2026-12-04' GROUP BY desk ORDER BY var_99_m DESC LIMIT 5;
--  b) SELECT dictGet('risk.dict_book', 'desk', book_id) AS desk,
--            round(risk_var(sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')), 0.99) / 1e6, 2) AS var_99_m
--     FROM risk.trade_pnl WHERE as_of_date = '2026-12-04' GROUP BY desk ORDER BY var_99_m DESC LIMIT 5;
--  c) SELECT formatReadableSize(sum(bytes_on_disk)), round(sum(bytes_on_disk) / (sum(rows) * 260), 2)
--     FROM system.parts WHERE database = 'risk' AND table = 'trade_pnl' AND active AND partition = '2026-12-04';


-- CHECKPOINT 4/6
SELECT
    (SELECT count() FROM risk.trade_pnl WHERE as_of_date = '2026-12-04') = 10000000 ? 'OK' : 'KO' AS big_day_loaded,
    (SELECT sum(trades) FROM risk.book_vector) = (SELECT count() FROM risk.trade_pnl) ? 'OK' : 'KO' AS same_trade_count,
    abs((SELECT risk_var(sumForEach(pnl_eur), 0.99) FROM risk.book_vector WHERE as_of_date = '2026-12-03')
      - (SELECT risk_var(sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')), 0.99) FROM risk.trade_pnl WHERE as_of_date = '2026-12-03')) < 1 ? 'OK' : 'KO' AS same_var;

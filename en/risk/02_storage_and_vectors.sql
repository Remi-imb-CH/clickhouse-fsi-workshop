-- =====================================================================
--  MARKET RISK ON CLICKHOUSE · 2/6 · Silver up close: what vectors cost, how they are found
-- =====================================================================
--  Run query by query (Cmd/Ctrl + Enter). About 5 minutes for steps 1 to 4. Steps 5 and 6 are optional.
--
--  The silver table of 1/6 holds 300,000 positions. This file looks at how they are stored:
--  what they cost on disk, and how one as-of date, one desk or one book is found.


-- STEP 1 · What is in silver
SELECT as_of_date, count() AS positions, sum(length(pnl_vector)) AS scenario_pnls,
       uniqExact(book) AS books, uniqExact(counterparty_id) AS counterparties, round(sum(notional_usd) / 1e9) AS notional_bn_usd
FROM cib_risk.market_risk_positions
GROUP BY as_of_date
ORDER BY as_of_date;


-- STEP 2 · What the columns cost on disk
SELECT
    name                                                                AS column,
    type,
    formatReadableSize(data_compressed_bytes)                           AS on_disk,
    formatReadableSize(data_uncompressed_bytes)                         AS raw,
    round(data_uncompressed_bytes / data_compressed_bytes, 1)           AS ratio
FROM system.columns
WHERE database = 'cib_risk' AND table = 'market_risk_positions'
ORDER BY data_compressed_bytes DESC;

SELECT round(sum(data_compressed_bytes) / (SELECT sum(length(pnl_vector)) FROM cib_risk.market_risk_positions), 2) AS bytes_per_scenario_pnl
FROM system.columns
WHERE database = 'cib_risk' AND table = 'market_risk_positions' AND name = 'pnl_vector';
-- What to look for: the vector column is almost all of the table. Scenario PnLs are close to
-- random numbers, so they compress little: Float32 instead of Float64 is what halves the cost.
-- The hierarchy columns cost close to nothing: they are sorted, and LowCardinality stores each
-- name once.


-- STEP 3 · Partitions: the as-of date
SELECT partition, sum(rows) AS rows, count() AS parts, formatReadableSize(sum(bytes_on_disk)) AS on_disk
FROM system.parts
WHERE database = 'cib_risk' AND table = 'market_risk_positions' AND active
GROUP BY partition
ORDER BY partition;
-- What to look for: one partition per as-of date. A date is loaded, replaced or dropped as a
-- whole, and a query on one date never opens the others.


-- STEP 4 · The sorting key: one book out of 100
--  The key is the as-of date, then the hierarchy: a filter on its first levels reads a small range.
SELECT count() AS positions, round(sum(notional_usd) / 1e9, 2) AS notional_bn_usd
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-02' AND legal_entity = 'Atlas CIB UK Ltd' AND business_line = 'Rates'
  AND desk = 'G10 Swaps' AND book = 'G10 Swaps London';

EXPLAIN indexes = 1
SELECT count()
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-02' AND legal_entity = 'Atlas CIB UK Ltd' AND business_line = 'Rates'
  AND desk = 'G10 Swaps' AND book = 'G10 Swaps London';
-- What to look for: under "Indexes", the partition filter keeps 1 partition out of 3, and the
-- primary key keeps a few granules out of the total.

--  A filter on the desk alone does not start at the first key column. It is still served:
SELECT count() AS positions
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-02' AND desk = 'G10 Swaps';


-- STEP 5 · (optional) Columns are read independently
--  This query never opens the vector column: it reads two small columns.
SELECT instrument, count() AS positions, round(sum(abs(delta_usd)) / 1e6, 1) AS gross_delta_m_usd
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-02'
GROUP BY instrument
ORDER BY positions DESC
LIMIT 5;


-- STEP 6 · (optional) A first look at vectors
--  Array functions work on the whole vector of a position.
SELECT
    trade_id, instrument, risk_factor_class,
    round(delta_usd)                                    AS delta_usd,
    length(pnl_vector)                                  AS scenarios,
    round(arrayMin(pnl_vector))                         AS worst_pnl,
    indexOf(pnl_vector, arrayMin(pnl_vector))           AS worst_scenario,
    dictGet('cib_risk.dict_scenario', 'scenario_date', toUInt16(worst_scenario + risk_off(as_of_date))) AS worst_date,
    round(risk_var(pnl_vector, 0.99))                   AS var_99_usd
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-02' AND book = 'G10 Swaps London'
ORDER BY var_99_usd DESC
LIMIT 5;


-- STEP 7 · Your turn
--  a) How many bytes does one position cost on disk, all columns included?
--  b) Which legal entity holds the largest notional on 2026-12-02?
--
--  Solutions:
--  a) SELECT round(sum(bytes_on_disk) / sum(rows)) AS bytes_per_position
--     FROM system.parts WHERE database = 'cib_risk' AND table = 'market_risk_positions' AND active;
--  b) SELECT legal_entity, round(sum(notional_usd) / 1e9) AS notional_bn_usd
--     FROM cib_risk.market_risk_positions WHERE as_of_date = '2026-12-02' GROUP BY legal_entity ORDER BY notional_bn_usd DESC;


-- CHECKPOINT 2/6
SELECT
    (SELECT count() FROM cib_risk.market_risk_positions) >= 300000 ? 'OK' : 'KO'                                             AS positions_300k,
    (SELECT uniqExact(partition) FROM system.parts WHERE database = 'cib_risk' AND table = 'market_risk_positions' AND active) >= 3 ? 'OK' : 'KO' AS partitions_3,
    (SELECT min(length(pnl_vector)) = 250 AND max(length(pnl_vector)) = 250 FROM cib_risk.market_risk_positions) ? 'OK' : 'KO' AS vectors_250;

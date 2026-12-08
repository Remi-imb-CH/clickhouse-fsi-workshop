-- =====================================================================
--  MARKET RISK ON CLICKHOUSE · 1/5 · The fact table: one row per trade, one vector per row
-- =====================================================================
--  Run query by query (Cmd/Ctrl + Enter). About 15 minutes.
--
--  Coming from an in-memory cube, this file answers three questions:
--    - where do the PnL vectors live, and what do they cost on disk?
--    - what replaces the datastore references (book, risk factor, FX)?
--    - what replaces the "as-of date" slicing and the daily reload?


-- STEP 1 · The fact table
--  One row per trade and as-of date. The 260 scenario PnLs are ONE column of type Array(Float64):
--  a vector, in double precision, exactly as the risk engine produced it.
--  The table is a plain MergeTree. Three decisions matter:
--    PARTITION BY as_of_date   one partition per day: a day is loaded, replaced or dropped as a whole
--    ORDER BY (book_id, ...)   the rows of a book are next to each other on disk
--    book_id only              desk, business line and legal entity are NOT stored in the facts
CREATE OR REPLACE TABLE risk.trade_pnl
(
    as_of_date       Date                    COMMENT 'As-of (cob) date of the risk run',
    book_id          UInt16                  COMMENT 'Book of the trade. Levels above the book come from risk.dict_book',
    trade_id         UInt64                  COMMENT 'Trade identifier',
    counterparty_id  UInt32                  COMMENT 'Counterparty of the trade',
    instrument       LowCardinality(String)  COMMENT 'Instrument type',
    ccy              LowCardinality(String)  COMMENT 'Currency of the PnL vector',
    rf_id            UInt32                  COMMENT 'Main risk factor of the trade, see risk.dict_risk_factor',
    delta            Float64                 COMMENT 'Sensitivity to the risk factor, in trade currency',
    pnl              Array(Float64)          COMMENT 'PnL vector in trade currency: 260 scenarios, oldest first' CODEC(ZSTD(1))
)
ENGINE = MergeTree
PARTITION BY as_of_date
ORDER BY (book_id, trade_id)
COMMENT 'Trade-level PnL vectors for historical VaR and ES. One row per trade and as-of date.';


-- STEP 2 · Load three as-of dates: 3 × 300,000 trades = 234 million scenario PnLs
--  Each INSERT computes the vectors, sorts the rows by book, compresses and writes them.
INSERT INTO risk.trade_pnl SELECT * FROM risk.generate_trades(as_of = '2026-12-01', start = 0, n = 300000);
INSERT INTO risk.trade_pnl SELECT * FROM risk.generate_trades(as_of = '2026-12-02', start = 0, n = 300000);
INSERT INTO risk.trade_pnl SELECT * FROM risk.generate_trades(as_of = '2026-12-03', start = 0, n = 300000);

SELECT as_of_date, count() AS trades, sum(length(pnl)) AS scenario_pnls, uniqExact(book_id) AS books
FROM risk.trade_pnl
GROUP BY as_of_date
ORDER BY as_of_date;
-- What to look for: 300,000 trades and 78,000,000 scenario PnLs per day, 200 books.


-- STEP 3 · What the vectors cost on disk
SELECT
    name                                                   AS column,
    type,
    formatReadableSize(sum(data_compressed_bytes))         AS on_disk,
    formatReadableSize(sum(data_uncompressed_bytes))       AS raw,
    round(sum(data_uncompressed_bytes) / sum(data_compressed_bytes), 1) AS ratio
FROM clusterAllReplicas('default', system.columns)
WHERE database = 'risk' AND table = 'trade_pnl'
GROUP BY name, type
ORDER BY sum(data_compressed_bytes) DESC;

SELECT round(sum(data_compressed_bytes) / (SELECT sum(length(pnl)) FROM risk.trade_pnl), 2) AS bytes_per_scenario_pnl
FROM clusterAllReplicas('default', system.columns)
WHERE database = 'risk' AND table = 'trade_pnl';
-- What to look for: the vector column is almost all of the table. Scenario PnLs are close to random
-- numbers, so they compress far less than the attributes: expect several bytes per value.
-- The difference with an in-memory cube is WHERE these bytes live: here on disk or object storage,
-- read on demand. Memory is used by the queries, not by the data at rest.
-- Note: clusterAllReplicas counts every replica once. On a 3-replica service the storage is shared:
-- divide the sizes by the number of replicas.


-- STEP 4 · Partitions: the as-of date
SELECT partition, sum(rows) AS rows, count() AS parts, formatReadableSize(sum(bytes_on_disk)) AS on_disk
FROM system.parts
WHERE database = 'risk' AND table = 'trade_pnl' AND active
GROUP BY partition
ORDER BY partition;
-- What to look for: one partition per as-of date. A query with as_of_date = '2026-12-03' does not open
-- the other days. Re-running a day is an atomic swap (ALTER TABLE ... REPLACE PARTITION, used in 4/5),
-- and an old day is removed with ALTER TABLE ... DROP PARTITION, without rewriting anything.


-- STEP 5 · The primary key: one book out of 200
--  a) Everything about one book: ClickHouse reads only the granules of that book.
SELECT count() AS trades, round(sum(arraySum(pnl)) / 1e6, 2) AS sum_of_all_pnls_m
FROM risk.trade_pnl
WHERE as_of_date = '2026-12-03' AND book_id = 17;

EXPLAIN indexes = 1
SELECT count() FROM risk.trade_pnl WHERE as_of_date = '2026-12-03' AND book_id = 17;
-- What to look for: under "Partition", 1 part group kept out of 3; under "PrimaryKey", a handful of
-- granules kept. The index has one entry per 8,192 rows and always fits in memory.

--  b) The same question on a column that is not in the key: every row of the day is read.
SELECT count() AS trades
FROM risk.trade_pnl
WHERE as_of_date = '2026-12-03' AND counterparty_id = 42;
-- What to look for: 300,000 rows read. It is still fast, because only the counterparty_id column is
-- read, not the vectors. The ORDER BY is chosen for the most frequent filter: here the book.


-- STEP 6 · Columns are read independently
--  a) Attributes only: the vectors are not touched.
SELECT instrument, count() AS trades, round(sum(abs(delta)) / 1e6, 1) AS gross_delta_m
FROM risk.trade_pnl
WHERE as_of_date = '2026-12-03'
GROUP BY instrument
ORDER BY trades DESC
LIMIT 5;

--  b) With the vectors: 78 million values are read and added up.
SELECT round(arraySum(sumForEach(pnl)) / 1e6, 2) AS sum_of_all_pnls_m
FROM risk.trade_pnl
WHERE as_of_date = '2026-12-03';
-- What to look for: compare "rows read" and "bytes read" of a) and b) in the query statistics.


-- STEP 7 · References without joins: dictionaries
--  In the datastore, the trade store references the book store, the risk factor catalogue, the FX
--  rates. Here these small tables are loaded in memory as dictionaries and read with dictGet.
SELECT
    trade_id,
    dictGet('risk.dict_book', 'book', book_id)              AS book,
    dictGet('risk.dict_book', 'desk', book_id)              AS desk,
    dictGet('risk.dict_book', 'business_line', book_id)     AS business_line,
    dictGet('risk.dict_risk_factor', 'name', rf_id)         AS risk_factor,
    ccy,
    round(risk_fx(as_of_date, ccy, 'EUR'), 4)               AS fx_to_eur,
    delta
FROM risk.trade_pnl
WHERE as_of_date = '2026-12-03' AND book_id = 17
ORDER BY abs(delta) DESC
LIMIT 5;

--  The hierarchy also exists as a parent-child tree. The path of a book up to the bank:
SELECT arrayMap(n -> dictGet('risk.dict_book_tree', 'name', n), dictGetHierarchy('risk.dict_book_tree', toUInt64(17))) AS path_of_book_17;

--  All the books under one node, whatever its level (here a business line of the Paris entity):
SELECT count() AS books_under_rates_paris
FROM risk.book
WHERE dictIsIn('risk.dict_book_tree', toUInt64(book_id),
               (SELECT node_id FROM risk.book_node WHERE name = 'Rates · Atlas CIB Paris'));
-- What to look for: the facts never change when the hierarchy changes. Moving a book to another desk
-- is one row in risk.book; the dictionary reloads on its own (LIFETIME), and every query follows.


-- STEP 8 · A first look at vectors
--  One trade: its vector, its worst scenario, and the date of that scenario.
SELECT
    trade_id,
    length(pnl)                                    AS scenarios,
    round(arrayMin(pnl))                           AS worst_pnl,
    indexOf(pnl, arrayMin(pnl))                    AS worst_scenario,
    dictGet('risk.dict_scenario', 'scenario_date', toUInt16(worst_scenario + risk_off(as_of_date))) AS worst_date,
    round(risk_var(pnl, 0.99))                     AS var_99
FROM risk.trade_pnl
WHERE as_of_date = '2026-12-03' AND book_id = 17
ORDER BY var_99 DESC
LIMIT 5;
-- What to look for: array functions work on the vector of each row. The measures of the bank are
-- computed in 2/5 on vectors that have first been SUMMED across trades.


-- CHECKPOINT 1/5
SELECT
    (SELECT count() FROM risk.trade_pnl) = 900000 ? 'OK' : 'KO'                                        AS trades_900k,
    (SELECT uniqExact(partition) FROM system.parts WHERE database = 'risk' AND table = 'trade_pnl' AND active) = 3 ? 'OK' : 'KO' AS partitions_3,
    (SELECT min(length(pnl)) = 260 AND max(length(pnl)) = 260 FROM risk.trade_pnl) ? 'OK' : 'KO'       AS vectors_260;

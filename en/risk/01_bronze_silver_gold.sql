-- =====================================================================
--  MARKET RISK ON CLICKHOUSE · 1/6 · The pipeline: bronze, silver, gold
-- =====================================================================
--  Run query by query (Cmd/Ctrl + Enter). About 15 minutes.
--
--  The risk engine sends one JSON message per trade, with its PnL vector. Three layers:
--    BRONZE  risk.bronze_messages   the message as received, untouched
--    SILVER  risk.trade_pnl         one typed row per trade, the vector as Array(Float64)
--    GOLD    risk.book_pnl          one summed vector per book and currency: what KPIs read
--  Two materialized views link them. They run inside the INSERT: when the INSERT into bronze
--  returns, silver and gold are already up to date. There is no job and no scheduler.


-- STEP 1 · Bronze: the message as received
CREATE OR REPLACE TABLE risk.bronze_messages
(
    received_at  DateTime                COMMENT 'When the message was received',
    run_id       LowCardinality(String)  COMMENT 'Run of the risk engine that produced the message',
    payload      String                  COMMENT 'The JSON message, as received' CODEC(ZSTD(3))
)
ENGINE = MergeTree
ORDER BY (run_id, received_at)
TTL received_at + INTERVAL 30 DAY
COMMENT 'BRONZE · Raw messages of the risk engine, one per trade. Kept 30 days, so that silver can be rebuilt.';

--  What one message looks like:
SELECT substring(payload, 1, 260) AS start_of_one_message, length(payload) AS bytes
FROM risk.generate_messages(as_of = '2026-12-03', run = 'EOD-2026-12-03', start = 0, n = 1);


-- STEP 2 · Silver: one typed row per trade
--  The 260 scenario PnLs are ONE column of type Array(Float64): a vector, in double precision.
--    PARTITION BY as_of_date   one partition per day: a day is loaded, replaced or dropped as a whole
--    ORDER BY (book_id, ...)   the trades of a book are next to each other on disk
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
COMMENT 'SILVER · Trade-level PnL vectors for historical VaR and ES. One row per trade and as-of date.';

--  Messages that cannot be used go to a table of their own, with the reason.
CREATE OR REPLACE TABLE risk.rejected_messages
(
    received_at  DateTime  COMMENT 'When the message was received',
    run_id       LowCardinality(String) COMMENT 'Run of the risk engine',
    reason       String    COMMENT 'Why the message was rejected',
    payload      String    COMMENT 'The message, as received'
)
ENGINE = MergeTree ORDER BY received_at
COMMENT 'Messages rejected between bronze and silver, with the reason.';

--  Bronze -> silver: parse the JSON once into a typed tuple, keep the valid messages.
CREATE MATERIALIZED VIEW IF NOT EXISTS risk.mv_bronze_to_silver TO risk.trade_pnl AS
SELECT
    m.asOfDate AS as_of_date, m.bookId AS book_id, m.tradeId AS trade_id, m.counterpartyId AS counterparty_id,
    m.instrument AS instrument, m.currency AS ccy, m.riskFactorId AS rf_id, m.delta AS delta, m.pnl AS pnl
FROM
(
    SELECT JSONExtract(payload, 'Tuple(asOfDate Date, tradeId UInt64, bookId UInt16, counterpartyId UInt32, instrument String, currency String, riskFactorId UInt32, delta Float64, pnl Array(Float64))') AS m
    FROM risk.bronze_messages
)
WHERE length(m.pnl) = 260 AND dictHas('risk.dict_book', m.bookId);

--  Bronze -> rejects: the other messages.
CREATE MATERIALIZED VIEW IF NOT EXISTS risk.mv_bronze_to_rejects TO risk.rejected_messages AS
SELECT
    received_at, run_id,
    multiIf(NOT isValidJSON(payload), 'not valid JSON',
            length(m.pnl) != 260, concat('vector of ', toString(length(m.pnl)), ' scenarios instead of 260'),
            'unknown book ' || toString(m.bookId)) AS reason,
    payload
FROM
(
    SELECT received_at, run_id, payload,
           JSONExtract(payload, 'Tuple(bookId UInt16, pnl Array(Float64))') AS m
    FROM risk.bronze_messages
)
WHERE length(m.pnl) != 260 OR NOT dictHas('risk.dict_book', m.bookId);


-- STEP 3 · Gold: one summed vector per as-of date, book and currency
--  pnl holds an aggregation STATE: the running element-wise sum of the vectors inserted so far.
--  The currency stays in the key, so the FX conversion can still be applied afterwards.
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
COMMENT 'GOLD · PnL vectors pre-aggregated per book and currency. Maintained by risk.mv_silver_to_gold at insert time.';

--  Silver -> gold: runs on every block inserted into silver, whoever inserts it.
CREATE MATERIALIZED VIEW IF NOT EXISTS risk.mv_silver_to_gold TO risk.book_pnl AS
SELECT as_of_date, book_id, ccy, count() AS trades, sumForEachState(pnl) AS pnl
FROM risk.trade_pnl
GROUP BY as_of_date, book_id, ccy;

--  A view that hides the plumbing from the clients: one EUR vector per book.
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


-- STEP 4 · Send the first end-of-day run: 300,000 messages
--  One INSERT into bronze. Parsing, validation and the vector sums happen inside it.
INSERT INTO risk.bronze_messages
SELECT * FROM risk.generate_messages(as_of = '2026-12-01', run = 'EOD-2026-12-01', start = 0, n = 300000);

--  The three layers, right after the INSERT returned:
SELECT '1 · bronze · messages'      AS layer, count() AS rows, formatReadableSize(sum(length(payload))) AS detail FROM risk.bronze_messages
UNION ALL
SELECT '2 · silver · trade vectors' AS layer, count() AS rows, formatReadableQuantity(sum(length(pnl))) || ' scenario PnLs' AS detail FROM risk.trade_pnl
UNION ALL
SELECT '3 · gold · book vectors'    AS layer, uniqExact(as_of_date, book_id, ccy) AS rows, toString(sum(trades)) || ' trades summed' AS detail FROM risk.book_pnl
ORDER BY layer;
-- What to look for: 300,000 messages, 300,000 trade vectors (78 million scenario PnLs), and 1,000
-- book vectors that already contain the 300,000 trades. Nothing was scheduled.


-- STEP 5 · The first KPIs, from gold
--  VaR is not additive: the vectors are summed first, then the measure is taken (more in 3/6).
SELECT
    sum(trades)                                            AS trades,
    round(risk_var(sumForEach(pnl_eur), 0.99) / 1e6, 2)    AS var_99_m_eur,
    round(risk_es(sumForEach(pnl_eur), 0.975) / 1e6, 2)    AS es_975_m_eur
FROM risk.book_vector
WHERE as_of_date = '2026-12-01';

SELECT
    dictGet('risk.dict_book', 'business_line', book_id)    AS business_line,
    sum(trades)                                            AS trades,
    round(risk_var(sumForEach(pnl_eur), 0.99) / 1e6, 2)    AS var_99_m_eur
FROM risk.book_vector
WHERE as_of_date = '2026-12-01'
GROUP BY business_line
ORDER BY var_99_m_eur DESC;
-- What to look for: the query statistics. About a thousand rows are read to answer for 300,000 trades.


-- STEP 6 · Send the next two days, and watch the layers fill
--  Tip: run the "three layers" query of step 4 in a second tab while these run.
INSERT INTO risk.bronze_messages
SELECT * FROM risk.generate_messages(as_of = '2026-12-02', run = 'EOD-2026-12-02', start = 0, n = 300000);

INSERT INTO risk.bronze_messages
SELECT * FROM risk.generate_messages(as_of = '2026-12-03', run = 'EOD-2026-12-03', start = 0, n = 300000);

SELECT as_of_date, sum(trades) AS trades, round(risk_var(sumForEach(pnl_eur), 0.99) / 1e6, 2) AS var_99_m_eur
FROM risk.book_vector
GROUP BY as_of_date
ORDER BY as_of_date;


-- STEP 7 · Break it: send messages that should not pass
--  A vector with 259 scenarios, a book that does not exist, and a message that is not JSON.
INSERT INTO risk.bronze_messages
SELECT now(), 'TEST', replaceOne(risk_message(99000001, '2026-12-03'), '"pnl":[', '"pnl":[0,0,')    -- 262 scenarios
UNION ALL
SELECT now(), 'TEST', replaceRegexpOne(risk_message(99000002, '2026-12-03'), '"bookId":[0-9]+', '"bookId":999')
UNION ALL
SELECT now(), 'TEST', 'this is not a JSON message';

SELECT reason, substring(payload, 1, 70) AS start_of_payload
FROM risk.rejected_messages
ORDER BY reason;

SELECT count() AS silver_rows_for_the_test_trades
FROM risk.trade_pnl
WHERE as_of_date = '2026-12-03' AND trade_id IN (99000001, 99000002);
-- What to look for: three rejects, each with its reason, and nothing in silver. Bronze kept the
-- three messages: after a fix, silver can be rebuilt from bronze with an INSERT ... SELECT.


-- STEP 8 · Your turn
--  a) How many messages did each run send, and how many megabytes of JSON?
--     Hint: GROUP BY run_id on risk.bronze_messages, sum(length(payload)).
--  b) What is the 97.5% ES of the Paris entity on 2026-12-02?
--     Hint: risk.book_vector, filter on dictGet('risk.dict_book', 'legal_entity', book_id).
--  c) Send one broken message of your own (for example a vector of 10 scenarios) and find
--     the reason it was rejected for.
--
--  Solutions:
--  a) SELECT run_id, count(), formatReadableSize(sum(length(payload))) FROM risk.bronze_messages GROUP BY run_id ORDER BY run_id;
--  b) SELECT round(risk_es(sumForEach(pnl_eur), 0.975) / 1e6, 2) FROM risk.book_vector
--     WHERE as_of_date = '2026-12-02' AND dictGet('risk.dict_book', 'legal_entity', book_id) = 'Atlas CIB Paris';
--  c) INSERT INTO risk.bronze_messages SELECT now(), 'TEST', '{"asOfDate":"2026-12-03","tradeId":99000003,"bookId":17,"pnl":[1,2,3,4,5,6,7,8,9,10]}';
--     SELECT reason FROM risk.rejected_messages ORDER BY received_at DESC LIMIT 1;


-- CHECKPOINT 1/6
SELECT
    (SELECT count() FROM risk.bronze_messages WHERE run_id LIKE 'EOD%') = 900000 ? 'OK' : 'KO'   AS bronze_900k,
    (SELECT count() FROM risk.trade_pnl) = 900000 ? 'OK' : 'KO'                                 AS silver_900k,
    (SELECT sum(trades) FROM risk.book_vector) = 900000 ? 'OK' : 'KO'                           AS gold_900k,
    (SELECT count() FROM risk.rejected_messages) >= 3 ? 'OK' : 'KO'                             AS rejects_recorded;

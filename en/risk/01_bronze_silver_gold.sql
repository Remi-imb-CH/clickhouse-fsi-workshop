-- =====================================================================
--  MARKET RISK ON CLICKHOUSE · 1/6 · The pipeline: bronze, silver, gold
-- =====================================================================
--  Run query by query (Cmd/Ctrl + Enter). About 15 minutes.
--
--  The risk engine publishes one JSON message per position, with its sensitivities and its PnL
--  vector. Three layers:
--    BRONZE  cib_risk.position_messages      the message as received, untouched
--    SILVER  cib_risk.market_risk_positions  one typed row per position, the vector as Array(Float32)
--    GOLD    cib_risk.book_risk_agg          one summed vector per book and risk class: what KPIs read
--  Two materialized views link them. They run inside the INSERT: when the INSERT into bronze
--  returns, silver and gold are already up to date. There is no job and no scheduler.


-- STEP 1 · Bronze: the message as received
CREATE OR REPLACE TABLE cib_risk.position_messages
(
    received_at  DateTime64(3)  COMMENT 'When the message was received',
    payload      String         COMMENT 'The JSON message, as received' CODEC(ZSTD(3))
)
ENGINE = MergeTree
ORDER BY received_at
TTL toDateTime(received_at) + INTERVAL 30 DAY
COMMENT 'BRONZE · Raw messages of the risk engine, one per position. Kept 30 days, so that silver can be rebuilt.';

--  What one message looks like:
SELECT substring(payload, 1, 420) AS start_of_one_message, length(payload) AS bytes
FROM cib_risk.generate_messages(as_of = '2026-11-30', first_trade = 1, trades = 1);


-- STEP 2 · Silver: one typed row per position
--  The hierarchy is stored in the row (LowCardinality columns): no join at query time.
--  The 250 scenario PnLs are ONE column of type Array(Float32).
--    PARTITION BY as_of_date     one partition per day: a day is loaded, replaced or dropped as a whole
--    ORDER BY (date, hierarchy)  the positions of a desk or a book are next to each other on disk
--    ReplacingMergeTree          the row with the highest version_ts wins for a given sorting key;
--                                a row with is_deleted = 1 cancels the trade. Part 5 uses it.
--                                as_of_date is in the key as well as in the partition: FINAL compares
--                                sorting keys, so the same trade on two dates must be two keys.
CREATE OR REPLACE TABLE cib_risk.market_risk_positions
(
    as_of_date         Date                    COMMENT 'As-of (close of business) date of the risk run',
    legal_entity       LowCardinality(String)  COMMENT 'Booking legal entity, 5 in total',
    business_line      LowCardinality(String)  COMMENT 'Equities, Rates, FX & Commodities or Credit',
    desk               LowCardinality(String)  COMMENT 'Trading desk, 20 in total',
    book               LowCardinality(String)  COMMENT 'Book, 100 in total: one desk in one legal entity',
    counterparty_id    LowCardinality(String)  COMMENT 'Counterparty, 5,000 in total',
    trade_id           UInt64                  COMMENT 'Trade identifier',
    asset_class        LowCardinality(String)  COMMENT 'Equity, Rates, FX, Commodity or Credit',
    instrument         LowCardinality(String)  COMMENT 'Instrument type',
    currency           LowCardinality(String)  COMMENT 'Trade currency, 10 in total. All amounts below are in USD',
    risk_factor_class  LowCardinality(String)  COMMENT 'FRTB risk class of the main risk factor: GIRR, CSR, EQ, FX or COMM',
    risk_factor_id     UInt16                  COMMENT 'Main risk factor, see cib_risk.risk_factor',
    notional_usd       Float64                 COMMENT 'Notional in USD',
    mtm_usd            Float64                 COMMENT 'Mark-to-market in USD',
    delta_usd          Float64                 COMMENT 'PnL in USD for a +1% move of the risk factor',
    vega_usd           Float64                 COMMENT 'PnL in USD for +1 point of implied volatility',
    curvature_usd      Float64                 COMMENT 'PnL in USD of a 1% move that delta does not explain',
    pnl_vector         Array(Float32)          COMMENT 'PnL in USD under each of the 250 historical 1-day scenarios, oldest first' CODEC(ZSTD(1)),
    version_ts         DateTime64(3)           COMMENT 'Version of the row: the latest one wins',
    is_deleted         UInt8                   COMMENT '1 if this version cancels the trade'
)
ENGINE = ReplacingMergeTree(version_ts, is_deleted)
PARTITION BY as_of_date
ORDER BY (as_of_date, legal_entity, business_line, desk, book, counterparty_id, trade_id)
COMMENT 'SILVER · Position-level sensitivities and PnL vectors. One current row per trade and as-of date; read with FINAL to ignore replaced versions.';

--  Messages that cannot be used go to a table of their own, with the reason.
CREATE OR REPLACE TABLE cib_risk.rejected_messages
(
    received_at  DateTime64(3)  COMMENT 'When the message was received',
    reason       String         COMMENT 'Why the message was rejected',
    payload      String         COMMENT 'The message, as received'
)
ENGINE = MergeTree ORDER BY received_at
COMMENT 'Messages rejected between bronze and silver, with the reason.';

--  Bronze -> silver: parse the JSON once into a typed tuple, keep the valid messages.
CREATE MATERIALIZED VIEW IF NOT EXISTS cib_risk.mv_bronze_to_silver TO cib_risk.market_risk_positions AS
SELECT
    m.as_of_date AS as_of_date, m.legal_entity AS legal_entity, m.business_line AS business_line, m.desk AS desk, m.book AS book,
    m.counterparty_id AS counterparty_id, m.trade_id AS trade_id, m.asset_class AS asset_class, m.instrument AS instrument,
    m.currency AS currency, m.risk_factor_class AS risk_factor_class, m.risk_factor_id AS risk_factor_id,
    m.notional_usd AS notional_usd, m.mtm_usd AS mtm_usd, m.delta_usd AS delta_usd, m.vega_usd AS vega_usd,
    m.curvature_usd AS curvature_usd, m.pnl_vector AS pnl_vector,
    received_at AS version_ts, m.is_deleted AS is_deleted
FROM
(
    SELECT received_at,
           JSONExtract(payload, 'Tuple(as_of_date Date, legal_entity String, business_line String, desk String, book String, counterparty_id String, trade_id UInt64, asset_class String, instrument String, currency String, risk_factor_class String, risk_factor_id UInt16, notional_usd Float64, mtm_usd Float64, delta_usd Float64, vega_usd Float64, curvature_usd Float64, pnl_vector Array(Float32), is_deleted UInt8)') AS m
    FROM cib_risk.position_messages
)
WHERE length(m.pnl_vector) = 250 AND m.book IN (SELECT book FROM cib_risk.book_ref);

--  Bronze -> rejects: the other messages.
CREATE MATERIALIZED VIEW IF NOT EXISTS cib_risk.mv_bronze_to_rejects TO cib_risk.rejected_messages AS
SELECT
    received_at,
    multiIf(NOT isValidJSON(payload), 'not valid JSON',
            length(m.pnl_vector) != 250, concat('vector of ', toString(length(m.pnl_vector)), ' scenarios instead of 250'),
            concat('unknown book: ', m.book)) AS reason,
    payload
FROM
(
    SELECT received_at, payload, JSONExtract(payload, 'Tuple(book String, pnl_vector Array(Float32))') AS m
    FROM cib_risk.position_messages
)
WHERE length(m.pnl_vector) != 250 OR m.book NOT IN (SELECT book FROM cib_risk.book_ref);


-- STEP 3 · Gold: one summed vector per as-of date, book and risk class
--  pnl holds an aggregation STATE: the running element-wise sum of the vectors inserted so far.
--  The sensitivities are plain running sums.
CREATE OR REPLACE TABLE cib_risk.book_risk_agg
(
    as_of_date         Date                                       COMMENT 'As-of date',
    legal_entity       LowCardinality(String)                     COMMENT 'Booking legal entity',
    business_line      LowCardinality(String)                     COMMENT 'Business line',
    desk               LowCardinality(String)                     COMMENT 'Trading desk',
    book               LowCardinality(String)                     COMMENT 'Book',
    risk_factor_class  LowCardinality(String)                     COMMENT 'FRTB risk class',
    trades             SimpleAggregateFunction(sum, Int64)        COMMENT 'Number of live trades',
    notional_usd       SimpleAggregateFunction(sum, Float64)      COMMENT 'Sum of notionals in USD',
    mtm_usd            SimpleAggregateFunction(sum, Float64)      COMMENT 'Sum of mark-to-market in USD',
    delta_usd          SimpleAggregateFunction(sum, Float64)      COMMENT 'Sum of deltas in USD',
    vega_usd           SimpleAggregateFunction(sum, Float64)      COMMENT 'Sum of vegas in USD',
    curvature_usd      SimpleAggregateFunction(sum, Float64)      COMMENT 'Sum of curvatures in USD',
    pnl                AggregateFunction(sumForEach, Array(Float32)) COMMENT 'State of the element-wise sum of the PnL vectors. Read with sumForEachMerge(pnl)'
)
ENGINE = AggregatingMergeTree
PARTITION BY as_of_date
ORDER BY (legal_entity, business_line, desk, book, risk_factor_class)
COMMENT 'GOLD · Sensitivities and PnL vectors pre-aggregated per book and risk class. Maintained by cib_risk.mv_silver_to_gold at insert time.';

--  Silver -> gold: runs on every block inserted into silver, whoever inserts it.
--  Gold is a running sum, so a version with is_deleted = 1 is SUBTRACTED. Part 5 comes back to this.
CREATE MATERIALIZED VIEW IF NOT EXISTS cib_risk.mv_silver_to_gold TO cib_risk.book_risk_agg AS
SELECT
    as_of_date, legal_entity, business_line, desk, book, risk_factor_class,
    sum(if(is_deleted = 1, -1, 1))                                                   AS trades,
    sum(if(is_deleted = 1, -1, 1) * notional_usd)                                    AS notional_usd,
    sum(if(is_deleted = 1, -1, 1) * mtm_usd)                                         AS mtm_usd,
    sum(if(is_deleted = 1, -1, 1) * delta_usd)                                       AS delta_usd,
    sum(if(is_deleted = 1, -1, 1) * vega_usd)                                        AS vega_usd,
    sum(if(is_deleted = 1, -1, 1) * curvature_usd)                                   AS curvature_usd,
    sumForEachState(if(is_deleted = 1, arrayMap(x -> -x, pnl_vector), pnl_vector))   AS pnl
FROM cib_risk.market_risk_positions
GROUP BY as_of_date, legal_entity, business_line, desk, book, risk_factor_class;

--  A view that hides the plumbing from the clients: one finished vector per book and risk class.
CREATE OR REPLACE VIEW cib_risk.book_risk AS
SELECT
    as_of_date, legal_entity, business_line, desk, book, risk_factor_class,
    sum(trades)             AS trades,
    sum(notional_usd)       AS notional_usd,
    sum(mtm_usd)            AS mtm_usd,
    sum(delta_usd)          AS delta_usd,
    sum(vega_usd)           AS vega_usd,
    sum(curvature_usd)      AS curvature_usd,
    sumForEachMerge(pnl)    AS pnl_vector
FROM cib_risk.book_risk_agg
GROUP BY as_of_date, legal_entity, business_line, desk, book, risk_factor_class;


-- STEP 4 · Send a first run: 100,000 messages for 2026-11-30
--  Only bronze is written to. Silver and gold are filled by the two views, inside this INSERT.
INSERT INTO cib_risk.position_messages
SELECT * FROM cib_risk.generate_messages(as_of = '2026-11-30', first_trade = 1, trades = 100000);

SELECT *
FROM
(
    SELECT '1 · bronze · messages' AS layer, count() AS rows, formatReadableSize(sum(length(payload))) AS detail FROM cib_risk.position_messages
    UNION ALL
    SELECT '2 · silver · positions', count(), concat(formatReadableQuantity(sum(length(pnl_vector))), ' scenario PnLs') FROM cib_risk.market_risk_positions
    UNION ALL
    SELECT '3 · gold · book vectors', count(), concat(toString(sum(trades)), ' trades summed') FROM cib_risk.book_risk_agg
)
ORDER BY layer;
-- What to look for: 100,000 messages, 100,000 positions, and a few hundred gold rows that
-- account for the 100,000 trades.


-- STEP 5 · The first KPIs, from gold
--  VaR is not additive: sum the vectors of the cell first, then read the measure.
SELECT
    sum(trades)                                                         AS trades,
    round(sum(notional_usd) / 1e9, 1)                                   AS notional_bn_usd,
    round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2)              AS var_99_m_usd,
    round(risk_es(sumForEach(pnl_vector), 0.975) / 1e6, 2)              AS es_975_m_usd
FROM cib_risk.book_risk
WHERE as_of_date = '2026-11-30';

SELECT
    business_line,
    sum(trades)                                                         AS trades,
    round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2)              AS var_99_m_usd,
    round(sum(delta_usd) / 1e6, 2)                                      AS net_delta_m_usd
FROM cib_risk.book_risk
WHERE as_of_date = '2026-11-30'
GROUP BY business_line
ORDER BY var_99_m_usd DESC;
-- What to look for: both queries read a few hundred rows, not 100,000.


-- STEP 6 · Send the next two days, and watch the layers fill
INSERT INTO cib_risk.position_messages
SELECT * FROM cib_risk.generate_messages(as_of = '2026-12-01', first_trade = 1, trades = 100000);

INSERT INTO cib_risk.position_messages
SELECT * FROM cib_risk.generate_messages(as_of = '2026-12-02', first_trade = 1, trades = 100000);

SELECT as_of_date, sum(trades) AS trades, round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2) AS var_99_m_usd
FROM cib_risk.book_risk
GROUP BY as_of_date
ORDER BY as_of_date;


-- STEP 7 · Break it: send messages that should not pass
INSERT INTO cib_risk.position_messages (received_at, payload)
SELECT now64(3), 'this is not a JSON message'
UNION ALL
SELECT now64(3), replaceOne(payload, '"book":"', '"book":"Unknown ')
FROM cib_risk.generate_messages(as_of = '2026-12-02', first_trade = 9000001, trades = 1)
UNION ALL
SELECT now64(3), replaceOne(payload, '"pnl_vector":[', '"pnl_vector":[0,0,')
FROM cib_risk.generate_messages(as_of = '2026-12-02', first_trade = 9000002, trades = 1);

SELECT reason, substring(payload, 1, 70) AS start_of_payload
FROM cib_risk.rejected_messages
ORDER BY reason;

SELECT count() AS silver_rows_for_the_test_trades
FROM cib_risk.market_risk_positions
WHERE trade_id BETWEEN 9000001 AND 9000002;
-- What to look for: three rejects with their reason, nothing in silver, and bronze still holds
-- the three messages as they came.


-- STEP 8 · Your turn
--  a) How many positions does each legal entity hold on 2026-12-02? (from gold)
--  b) The 99% VaR of each desk of the Rates business line on 2026-12-01, largest first.
--  c) Which trade was rejected for the length of its vector? Read its trade_id from the payload.
--
--  Solutions:
--  a) SELECT legal_entity, sum(trades) AS trades FROM cib_risk.book_risk
--     WHERE as_of_date = '2026-12-02' GROUP BY legal_entity ORDER BY trades DESC;
--  b) SELECT desk, round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2) AS var_99_m_usd FROM cib_risk.book_risk
--     WHERE as_of_date = '2026-12-01' AND business_line = 'Rates' GROUP BY desk ORDER BY var_99_m_usd DESC;
--  c) SELECT JSONExtractUInt(payload, 'trade_id') AS trade_id, reason FROM cib_risk.rejected_messages
--     WHERE reason LIKE 'vector%';


-- CHECKPOINT 1/6
SELECT
    (SELECT count() FROM cib_risk.position_messages) >= 300003 ? 'OK' : 'KO'                                AS bronze_300k,
    (SELECT count() FROM cib_risk.market_risk_positions WHERE trade_id <= 100000) = 300000 ? 'OK' : 'KO'    AS silver_300k,
    (SELECT sum(trades) FROM cib_risk.book_risk_agg WHERE as_of_date <= '2026-12-01') = 200000 ? 'OK' : 'KO' AS gold_follows,
    (SELECT count() FROM cib_risk.rejected_messages) >= 3 ? 'OK' : 'KO'                                     AS rejects_recorded;

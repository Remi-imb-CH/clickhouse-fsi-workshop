-- =====================================================================
--  MARKET RISK ON CLICKHOUSE · 4/5 · Intraday updates, re-runs, what-if and adjustments
-- =====================================================================
--  Run query by query. About 20 minutes.
--
--  A cube handles change with transactions and branches: every commit creates a new version
--  (MVCC), and a what-if runs in a branch that leaves the master untouched.
--  ClickHouse has no branches. Change is handled with four simpler tools:
--    - inserts are atomic, and the materialized view keeps the summed vectors up to date
--    - a re-run replaces a whole partition in one atomic step
--    - a what-if is computed at query time, on top of the pre-aggregated vectors
--    - an adjustment is one more row, with its author and its reason


-- STEP 1 · Intraday: new trades every 10 seconds
--  A refreshable materialized view plays the role of the risk engine: every 10 seconds it
--  appends 2,000 freshly priced trades to the 2026-12-04 run. Each insert also goes through
--  risk.mv_book_pnl, so the pre-aggregated vectors move with it.
CREATE MATERIALIZED VIEW IF NOT EXISTS risk.intraday_feed
REFRESH EVERY 10 SECOND APPEND TO risk.trade_pnl AS
SELECT
    toDate('2026-12-04')                              AS as_of_date,
    risk_book(trade_id)                               AS book_id,
    30000000 + (toUnixTimestamp(now()) % 1000000) * 2000 + number AS trade_id,
    toUInt32(1 + cityHash64(trade_id, 'cpty') % 3000) AS counterparty_id,
    risk_instrument(trade_id)                         AS instrument,
    risk_ccy(trade_id)                                AS ccy,
    risk_rf(trade_id)                                 AS rf_id,
    risk_delta(trade_id, as_of_date)                  AS delta,
    risk_pnl_vector(trade_id, as_of_date, delta)      AS pnl
FROM numbers(2000);

SYSTEM WAIT VIEW risk.intraday_feed;

--  Run this query several times, a few seconds apart.
SELECT
    now()                                                 AS asked_at,
    sum(trades)                                           AS trades_in_run,
    trades_in_run - 2000000                               AS intraday_trades,
    round(risk_var(sumForEach(pnl_eur), 0.99) / 1e6, 3)   AS var_99_m_eur,
    round(risk_es(sumForEach(pnl_eur), 0.975) / 1e6, 3)   AS es_975_m_eur
FROM risk.book_vector
WHERE as_of_date = '2026-12-04';
-- What to look for: the trade count grows by 2,000 every 10 seconds and the measures move, while
-- the query still reads about a thousand rows. Nothing is recomputed from the 2 million trades.

--  The desks that moved the most since the start of the day (intraday trades have ids above 30,000,000):
SELECT
    dictGet('risk.dict_book', 'desk', book_id) AS desk,
    count()                                    AS intraday_trades,
    round(risk_var(sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')), 0.99) / 1e6, 2) AS var_of_intraday_trades_m
FROM risk.trade_pnl
WHERE as_of_date = '2026-12-04' AND trade_id >= 30000000
GROUP BY desk
ORDER BY var_of_intraday_trades_m DESC
LIMIT 5;


-- STEP 2 · Cancelling one trade: a reversal row
--  The pre-aggregated table is a running sum. A trade is taken out by inserting its opposite:
--  the same row with the vector negated. The detail table keeps both rows, which is an audit trail.
--  (To amend a trade, insert the reversal and the new version in the same INSERT.)
INSERT INTO risk.trade_pnl
SELECT as_of_date, book_id, trade_id, counterparty_id, instrument, ccy, rf_id, -delta, arrayMap(x -> -x, pnl)
FROM risk.trade_pnl
WHERE as_of_date = '2026-12-04' AND book_id = risk_book(10000042) AND trade_id = 10000042;

SELECT trade_id, count() AS rows_in_detail, round(arraySum(sumForEach(pnl)), 2) AS net_of_all_scenarios
FROM risk.trade_pnl
WHERE as_of_date = '2026-12-04' AND book_id = risk_book(10000042) AND trade_id = 10000042
GROUP BY trade_id;
-- What to look for: two rows, and a net vector of zero. The summed vector of the book no longer
-- contains the trade. The trade count of the book counts rows: if you need a net count, add a
-- sign column (+1 / -1) to the table and sum it.


-- STEP 3 · Re-running a whole day: an atomic partition swap
--  The risk engine re-runs 2026-12-03 (here: the same 300,000 trades plus 5,000 late bookings).
--  The new run is prepared in staging tables, then swapped in. Readers see the old run, then the
--  new one, never a mix.
CREATE OR REPLACE TABLE risk.trade_pnl_staging AS risk.trade_pnl;
CREATE OR REPLACE TABLE risk.book_pnl_staging  AS risk.book_pnl;

INSERT INTO risk.trade_pnl_staging SELECT * FROM risk.generate_trades(as_of = '2026-12-03', start = 0, n = 305000);

INSERT INTO risk.book_pnl_staging
SELECT as_of_date, book_id, ccy, count() AS trades, sumForEachState(pnl) AS pnl
FROM risk.trade_pnl_staging
GROUP BY as_of_date, book_id, ccy;

--  Before the swap:
SELECT sum(trades) AS trades, round(risk_var(sumForEach(pnl_eur), 0.99) / 1e6, 3) AS var_99_m_eur
FROM risk.book_vector WHERE as_of_date = '2026-12-03';

ALTER TABLE risk.trade_pnl REPLACE PARTITION '2026-12-03' FROM risk.trade_pnl_staging;
ALTER TABLE risk.book_pnl  REPLACE PARTITION '2026-12-03' FROM risk.book_pnl_staging;

--  After the swap:
SELECT sum(trades) AS trades, round(risk_var(sumForEach(pnl_eur), 0.99) / 1e6, 3) AS var_99_m_eur
FROM risk.book_vector WHERE as_of_date = '2026-12-03';
-- What to look for: 300,000 trades before, 305,000 after. REPLACE PARTITION does not copy the
-- data: it attaches the files of the staging partition. The materialized view is not involved,
-- which is why the pre-aggregated partition is swapped too.


-- STEP 4 · What-if, at query time
--  Simulations are rows in a small table: a simulation scales the vectors of some books.
--  0 removes a book, 0.5 halves it, 2 doubles it. The master data is never modified.
CREATE OR REPLACE TABLE risk.whatif
(
    simulation  String   COMMENT 'Name of the simulation',
    book_id     UInt16   COMMENT 'Book whose PnL vector is scaled',
    scale       Float64  COMMENT 'Multiplier applied to the vector of the book: 0 removes it, 1 leaves it unchanged',
    author      String   COMMENT 'Who created the simulation',
    created_at  DateTime DEFAULT now() COMMENT 'When it was created'
)
ENGINE = MergeTree ORDER BY (simulation, book_id)
COMMENT 'What-if simulations: per simulation, a scaling factor for some books.';

INSERT INTO risk.whatif (simulation, book_id, scale, author)
SELECT 'Halve Energy Paris', book_id, 0.5, 'workshop' FROM risk.book WHERE desk = 'Energy Paris'
UNION ALL
SELECT 'Exit Commodities London', book_id, 0, 'workshop' FROM risk.book WHERE business_line = 'Commodities' AND legal_entity = 'Atlas CIB London'
UNION ALL
SELECT 'Double EUR Swaps Paris', book_id, 2, 'workshop' FROM risk.book WHERE desk = 'EUR Swaps Paris';

--  The base case and the three simulations, side by side, in one query.
SELECT
    simulation,
    round(risk_var(sumForEach(arrayMap(x -> x * ifNull(scale, 1), pnl_eur)), 0.99) / 1e6, 2)  AS var_99_m_eur,
    round(risk_es(sumForEach(arrayMap(x -> x * ifNull(scale, 1), pnl_eur)), 0.975) / 1e6, 2)  AS es_975_m_eur
FROM
(
    SELECT s.simulation AS simulation, b.book_id AS book_id, b.pnl_eur AS pnl_eur
    FROM (SELECT book_id, pnl_eur FROM risk.book_vector WHERE as_of_date = '2026-12-03') AS b
    CROSS JOIN (SELECT DISTINCT simulation FROM risk.whatif UNION ALL SELECT '(base)') AS s
) AS cells
LEFT JOIN risk.whatif AS w ON w.simulation = cells.simulation AND w.book_id = cells.book_id
GROUP BY simulation
ORDER BY simulation
SETTINGS join_use_nulls = 1;
-- What to look for: four scenarios of the bank computed from 4 × 200 book vectors. A hundred
-- simulations would be 20,000 vectors: still a small query.
-- join_use_nulls = 1 makes an unmatched LEFT JOIN return NULL (the SQL standard) instead of 0.

--  Reclassification: what if book 17 moved from FX Forwards Paris to G10 Spot Paris?
--  The hierarchy is an expression, so the what-if is an expression too.
SELECT
    d.desk      AS desk,
    round(risk_var(sumForEachIf(pnl_eur, desk_base = d.desk), 0.99) / 1e6, 2)   AS var_base_m,
    round(risk_var(sumForEachIf(pnl_eur, desk_whatif = d.desk), 0.99) / 1e6, 2) AS var_whatif_m
FROM
(
    SELECT pnl_eur,
           dictGet('risk.dict_book', 'desk', book_id)              AS desk_base,
           if(book_id = 17, 'G10 Spot Paris', desk_base)           AS desk_whatif
    FROM risk.book_vector
    WHERE as_of_date = '2026-12-03'
) AS v
CROSS JOIN (SELECT arrayJoin(['FX Forwards Paris', 'G10 Spot Paris']) AS desk) AS d
GROUP BY desk
ORDER BY desk;

--  Pre-trade check: what does one candidate trade add to the bank VaR?
WITH
    (SELECT sumForEach(pnl_eur) FROM risk.book_vector WHERE as_of_date = '2026-12-03') AS bank,
    (SELECT risk_convert(arrayMap(x -> x * 200, pnl), as_of_date, ccy, 'EUR')
     FROM risk.generate_trades(as_of = '2026-12-03', start = 90000000, n = 1))       AS candidate
SELECT
    round(risk_var(bank, 0.99) / 1e6, 3)                                             AS bank_var_m,
    round(risk_var(candidate, 0.99) / 1e6, 3)                                        AS candidate_standalone_m,
    round(risk_var(arrayMap((b, c) -> b + c, bank, candidate), 0.99) / 1e6, 3)       AS bank_var_with_trade_m,
    round(bank_var_with_trade_m - bank_var_m, 3)                                     AS incremental_m;
-- What to look for: the candidate has a VaR of its own, yet the bank VaR goes down with it: it
-- hedges the existing positions. This answer needs the bank vector, not the bank VaR.


-- STEP 5 · Sign-off adjustments: one more row, with an author
--  Risk control adds a reserve to a book before signing off the day: here, book 17 loses
--  3 million EUR more in each of the five scenarios of the stress week.
CREATE OR REPLACE TABLE risk.adjustment
(
    as_of_date  Date            COMMENT 'As-of date the adjustment applies to',
    book_id     UInt16          COMMENT 'Book the adjustment applies to',
    reason      String          COMMENT 'Why the adjustment was made',
    author      String          COMMENT 'Who made it',
    created_at  DateTime DEFAULT now() COMMENT 'When it was made',
    pnl_eur     Array(Float64)  COMMENT 'Add-on PnL vector in EUR, 260 scenarios'
)
ENGINE = MergeTree ORDER BY (as_of_date, book_id)
COMMENT 'Sign-off adjustments: add-on PnL vectors, one row per adjustment. Never updated, only added.';

INSERT INTO risk.adjustment (as_of_date, book_id, reason, author, pnl_eur)
SELECT '2026-12-03', 17, 'Model reserve: stress week under-estimated on FX forwards', 'risk.control',
       arrayMap(s -> if(dictGet('risk.dict_scenario', 'stress', toUInt16(s + risk_off('2026-12-03'))) = 1, -3000000., 0.), range(1, 261));

--  The signed-off view of the vectors: the engine output plus the adjustments.
CREATE OR REPLACE VIEW risk.book_vector_signed AS
SELECT as_of_date, book_id, sumForEach(pnl_eur) AS pnl_eur
FROM
(
    SELECT as_of_date, book_id, pnl_eur FROM risk.book_vector
    UNION ALL
    SELECT as_of_date, book_id, pnl_eur FROM risk.adjustment
)
GROUP BY as_of_date, book_id;

SELECT
    'FX Forwards Paris' AS desk,
    (SELECT round(risk_var(sumForEach(pnl_eur), 0.99) / 1e6, 2) FROM risk.book_vector
      WHERE as_of_date = '2026-12-03' AND dictGet('risk.dict_book', 'desk', book_id) = 'FX Forwards Paris') AS var_engine_m,
    (SELECT round(risk_var(sumForEach(pnl_eur), 0.99) / 1e6, 2) FROM risk.book_vector_signed
      WHERE as_of_date = '2026-12-03' AND dictGet('risk.dict_book', 'desk', book_id) = 'FX Forwards Paris') AS var_signed_off_m;

SELECT as_of_date, dictGet('risk.dict_book', 'book', book_id) AS book, reason, author, created_at
FROM risk.adjustment
ORDER BY created_at;
-- What to look for: the adjusted VaR is higher, the engine output is untouched, and the audit
-- trail is a plain table.


-- CHECKPOINT 4/5
SELECT
    (SELECT sum(trades) FROM risk.book_vector WHERE as_of_date = '2026-12-03') = 305000 ? 'OK' : 'KO'   AS rerun_swapped,
    (SELECT sum(trades) FROM risk.book_vector WHERE as_of_date = '2026-12-04') > 2000000 ? 'OK' : 'KO'  AS intraday_trades_arrived,
    (SELECT count() FROM risk.whatif) > 0 ? 'OK' : 'KO'                                                  AS simulations_stored,
    (SELECT count() FROM risk.adjustment) = 1 ? 'OK' : 'KO'                                              AS adjustment_stored;

--  The intraday feed keeps running for 5/5. When you are done with the workshop:
--  SYSTEM STOP VIEW risk.intraday_feed;

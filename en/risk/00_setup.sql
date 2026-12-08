-- =====================================================================
--  MARKET RISK ON CLICKHOUSE · 0/6 · Setup: reference data and generators
-- =====================================================================
--  Run this file as is (Cmd/Ctrl + Shift + Enter runs everything). About 10 seconds.
--
--  The scenario: a fictional investment bank, "Atlas CIB". Its risk engine produces, for every
--  trade and every as-of date, a PnL VECTOR: the profit or loss of the trade under each of
--  260 historical scenarios (one year of business days). Value-at-Risk and Expected Shortfall
--  are read from these vectors after they have been summed up to the level the user looks at.
--  This is the "VaR-ES cube" of an in-memory OLAP engine, built here with tables and SQL.
--
--  Nothing is downloaded: every row is generated in SQL, and the generation is deterministic,
--  so every attendee gets the same figures.
--
--  Everything in this file is fictional: the bank, the books, the trades and the scenarios.

CREATE DATABASE IF NOT EXISTS risk;

-- ---------------------------------------------------------------------
--  1 · Small helpers
-- ---------------------------------------------------------------------
--  A standard normal draw from a 64-bit hash (sum of four 16-bit uniforms, rescaled).
CREATE OR REPLACE FUNCTION risk_norm AS (h) ->
    ((bitAnd(h, 65535) + bitAnd(bitShiftRight(h, 16), 65535) + bitAnd(bitShiftRight(h, 32), 65535) + bitShiftRight(h, 48)) / 65536. - 2.) * 1.7320508;

--  A uniform draw in [0, 1) from a 64-bit hash.
CREATE OR REPLACE FUNCTION risk_unif AS (h) -> (h % 1000000) / 1000000.;

--  The scenario window rolls by one business day per as-of date. Offset of an as-of date:
--  2026-12-01 -> 0, 2026-12-02 -> 1, 2026-12-03 -> 2, 2026-12-04 -> 3.
CREATE OR REPLACE FUNCTION risk_off AS (d) -> toUInt16(dateDiff('day', toDate('2026-12-01'), toDate(d)));


-- ---------------------------------------------------------------------
--  2 · Scenarios: 263 business days ending 2026-12-03 (260 per as-of date, rolling)
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE risk.scenario
(
    abs_idx        UInt16 COMMENT 'Position of the scenario in the full history, 1 = oldest',
    scenario_date  Date   COMMENT 'Business day whose market moves are replayed',
    stress         UInt8  COMMENT '1 for the five days of the simulated stress week'
)
ENGINE = MergeTree ORDER BY abs_idx
COMMENT 'Historical scenarios. For an as-of date with offset o, scenario s of a PnL vector is abs_idx = s + o.';

INSERT INTO risk.scenario
SELECT toUInt16(rn) AS abs_idx, d AS scenario_date, toUInt8(rn BETWEEN 150 AND 154) AS stress
FROM
(
    SELECT d, row_number() OVER (ORDER BY d) AS rn
    FROM (SELECT toDate('2026-12-03') - number AS d FROM numbers(400) WHERE toDayOfWeek(d) <= 5 ORDER BY d DESC LIMIT 263)
);

CREATE OR REPLACE DICTIONARY risk.dict_scenario
(
    abs_idx UInt16, scenario_date Date, stress UInt8
)
PRIMARY KEY abs_idx
SOURCE(CLICKHOUSE(DATABASE 'risk' TABLE 'scenario'))
LAYOUT(FLAT()) LIFETIME(0);


-- ---------------------------------------------------------------------
--  3 · Risk factors and their scenario shocks
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE risk.risk_factor
(
    rf_id       UInt32                  COMMENT 'Risk factor id: risk class index * 100 + 1..100',
    risk_class  LowCardinality(String)  COMMENT 'Rates, FX, Equities, Credit or Commodities',
    name        String                  COMMENT 'Readable name, for example Rates curve 017 5Y',
    tenor       LowCardinality(String)  COMMENT 'Tenor bucket of the risk factor',
    shocks      Array(Float64)          COMMENT 'One shock per scenario of the full history (263 values)'
)
ENGINE = MergeTree ORDER BY rf_id
COMMENT 'Risk factor catalogue with the simulated market move of each factor under each scenario.';

INSERT INTO risk.risk_factor
WITH
    ['Rates', 'FX', 'Equities', 'Credit', 'Commodities'] AS classes,
    [0.8, 1.0, 1.6, 1.2, 1.8]                             AS vols,
    ['1M', '3M', '6M', '1Y', '2Y', '5Y', '10Y', '30Y']    AS tenors
SELECT
    toUInt32(c * 100 + k)                                                     AS rf_id,
    classes[c + 1]                                                            AS risk_class,
    concat(classes[c + 1], ' factor ', leftPad(toString(k), 3, '0'), ' ', tenors[k % 8 + 1]) AS name,
    tenors[k % 8 + 1]                                                         AS tenor,
    arrayMap(a -> round(vols[c + 1] * if(a BETWEEN 150 AND 154, 3., 1.)       -- the stress week: moves three times larger
                        * (  0.5 * risk_norm(cityHash64('class', c, a))      -- move common to the risk class
                           + 0.3 * risk_norm(cityHash64('market', a))        -- move common to the whole market
                           + 0.8 * risk_norm(cityHash64('factor', c, k, a))) -- move specific to the factor
                       , 6),
             range(1, 264))                                                   AS shocks
FROM (SELECT number AS c FROM numbers(5)) AS cl
CROSS JOIN (SELECT number + 1 AS k FROM numbers(100)) AS f;

CREATE OR REPLACE DICTIONARY risk.dict_risk_factor
(
    rf_id UInt32, risk_class String, name String, tenor String, shocks Array(Float64)
)
PRIMARY KEY rf_id
SOURCE(CLICKHOUSE(DATABASE 'risk' TABLE 'risk_factor'))
LAYOUT(HASHED()) LIFETIME(0);


-- ---------------------------------------------------------------------
--  4 · The book hierarchy: legal entity > business line > desk > book
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE risk.book
(
    book_id        UInt16                  COMMENT 'Book id, 1 to 200',
    book           String                  COMMENT 'Book name',
    desk           LowCardinality(String)  COMMENT 'Trading desk, 40 in total',
    business_line  LowCardinality(String)  COMMENT 'Rates, FX, Equities, Credit or Commodities',
    legal_entity   LowCardinality(String)  COMMENT 'Atlas CIB Paris or Atlas CIB London',
    class_idx      UInt8                   COMMENT 'Index of the business line, 0 to 4'
)
ENGINE = MergeTree ORDER BY book_id
COMMENT 'Booking hierarchy, one row per book. Facts carry only book_id: the levels above come from here.';

INSERT INTO risk.book
WITH
    ['Rates', 'FX', 'Equities', 'Credit', 'Commodities'] AS lines,
    [['EUR Swaps', 'Inflation', 'Govies', 'Rates Options'],
     ['G10 Spot', 'FX Options', 'EM FX', 'FX Forwards'],
     ['Cash Equities', 'Equity Derivatives', 'Delta One', 'Convertibles'],
     ['IG Credit', 'High Yield', 'CDS', 'Securitisation'],
     ['Energy', 'Metals', 'Agri', 'Commodity Index']]      AS desks,
    (number % 5)             AS c,
    (intDiv(number, 5) % 4)  AS k,
    if(number < 120, 'Paris', 'London') AS city
SELECT
    toUInt16(number + 1)                                             AS book_id,
    concat(desks[c + 1][k + 1], ' ', city, ' #', toString(intDiv(number % 120, 20) + 1)) AS book,
    concat(desks[c + 1][k + 1], ' ', city)                           AS desk,
    lines[c + 1]                                                     AS business_line,
    concat('Atlas CIB ', city)                                       AS legal_entity,
    toUInt8(c)                                                       AS class_idx
FROM numbers(200);

CREATE OR REPLACE DICTIONARY risk.dict_book
(
    book_id UInt16, book String, desk String, business_line String, legal_entity String, class_idx UInt8
)
PRIMARY KEY book_id
SOURCE(CLICKHOUSE(DATABASE 'risk' TABLE 'book'))
LAYOUT(FLAT()) LIFETIME(MIN 300 MAX 600);

--  The same hierarchy as a parent-child tree, for dictGetHierarchy / dictIsIn.
CREATE OR REPLACE TABLE risk.book_node
(
    node_id    UInt64  COMMENT 'Books keep their book_id; desks, business lines and entities get ids above 1000',
    parent_id  UInt64  COMMENT 'Parent node, 0 for the root',
    name       String  COMMENT 'Name of the node',
    level      LowCardinality(String) COMMENT 'Bank, Legal entity, Business line, Desk or Book'
)
ENGINE = MergeTree ORDER BY node_id
COMMENT 'Parent-child form of the booking hierarchy.';

INSERT INTO risk.book_node
WITH
    toUInt64(legal_entity LIKE '%London')                                      AS e,
    8001 + e                                                                    AS entity_node,
    5000 + class_idx * 10 + e                                                   AS line_node,
    2000 + class_idx * 100 + (intDiv(book_id - 1, 5) % 4) * 10 + e              AS desk_node
SELECT 9000 AS node_id, 0 AS parent_id, 'Atlas CIB' AS name, 'Bank' AS level
UNION ALL SELECT DISTINCT entity_node, 9000, legal_entity, 'Legal entity' FROM risk.book
UNION ALL SELECT DISTINCT line_node, entity_node, concat(business_line, ' · ', legal_entity), 'Business line' FROM risk.book
UNION ALL SELECT DISTINCT desk_node, line_node, desk, 'Desk' FROM risk.book
UNION ALL SELECT toUInt64(book_id), desk_node, book, 'Book' FROM risk.book;

CREATE OR REPLACE DICTIONARY risk.dict_book_tree
(
    node_id UInt64, parent_id UInt64 HIERARCHICAL, name String, level String
)
PRIMARY KEY node_id
SOURCE(CLICKHOUSE(DATABASE 'risk' TABLE 'book_node'))
LAYOUT(HASHED()) LIFETIME(MIN 300 MAX 600);


-- ---------------------------------------------------------------------
--  5 · FX rates and VaR limits
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE risk.fx_rate
(
    as_of_date   Date                    COMMENT 'As-of date of the rate',
    ccy          LowCardinality(String)  COMMENT 'Currency',
    rate_to_eur  Float64                 COMMENT 'Value of one unit of the currency in EUR'
)
ENGINE = MergeTree ORDER BY (as_of_date, ccy)
COMMENT 'End-of-day FX rates, one row per as-of date and currency.';

INSERT INTO risk.fx_rate
SELECT d, c.1, if(c.1 = 'EUR', 1., round(c.2 * (1 + 0.002 * risk_norm(cityHash64(d, c.1))), 6))
FROM (SELECT toDate('2026-12-01') + number AS d FROM numbers(4)) AS dd
CROSS JOIN (SELECT arrayJoin([('EUR', 1.), ('USD', 0.92), ('GBP', 1.17), ('JPY', 0.0061), ('CHF', 1.05)]) AS c) AS cc;

CREATE OR REPLACE DICTIONARY risk.dict_fx
(
    as_of_date Date, ccy String, rate_to_eur Float64
)
PRIMARY KEY as_of_date, ccy
SOURCE(CLICKHOUSE(DATABASE 'risk' TABLE 'fx_rate'))
LAYOUT(COMPLEX_KEY_HASHED()) LIFETIME(MIN 300 MAX 600);

--  Conversion rate between two currencies on an as-of date.
CREATE OR REPLACE FUNCTION risk_fx AS (d, from_ccy, to_ccy) ->
    dictGet('risk.dict_fx', 'rate_to_eur', (toDate(d), from_ccy)) / dictGet('risk.dict_fx', 'rate_to_eur', (toDate(d), to_ccy));


-- ---------------------------------------------------------------------
--  6 · Risk measures, written once
-- ---------------------------------------------------------------------
--  Historical VaR: the loss at the given confidence level, as a positive number.
--  Convention used here: rank = floor((1 - confidence) * N) + 1 on the sorted vector
--  (99% on 260 scenarios = the 3rd worst). Change the convention here, once.
CREATE OR REPLACE FUNCTION risk_var AS (v, conf) ->
    -(arraySort(v)[toUInt32(floor((1 - conf) * length(v))) + 1]);

--  Expected Shortfall: the average of the worst floor((1 - confidence) * N) scenarios
--  (97.5% on 260 scenarios = the 6 worst), as a positive number.
CREATE OR REPLACE FUNCTION risk_es AS (v, conf) ->
    -arrayAvg(arraySlice(arraySort(v), 1, toUInt32(floor((1 - conf) * length(v)))));

--  Position (1 to N) of the scenario that gives the VaR.
CREATE OR REPLACE FUNCTION risk_var_scenario AS (v, conf) ->
    arraySort((i, x) -> x, arrayEnumerate(v), v)[toUInt32(floor((1 - conf) * length(v))) + 1];

--  A PnL vector converted to another currency (a leaf-level operation: one rate per row).
CREATE OR REPLACE FUNCTION risk_convert AS (v, d, from_ccy, to_ccy) ->
    arrayMap(x -> x * risk_fx(d, from_ccy, to_ccy), v);


-- ---------------------------------------------------------------------
--  7 · The trade generator
-- ---------------------------------------------------------------------
--  Every attribute of a trade is a function of its id, so the same trade always looks the same.
CREATE OR REPLACE FUNCTION risk_book AS (t) -> toUInt16(1 + floor(200 * pow(risk_unif(cityHash64(t, 'book')), 1.5)));
--  Four trades out of five carry the risk class of their desk; the others carry another one
--  (an equity desk holds FX risk, a credit desk holds rates risk, and so on).
CREATE OR REPLACE FUNCTION risk_rf   AS (t) -> toUInt32(if(cityHash64(t, 'cross') % 5 = 0, cityHash64(t, 'class') % 5, (risk_book(t) - 1) % 5) * 100 + 1 + cityHash64(t, 'rf') % 100);
CREATE OR REPLACE FUNCTION risk_ccy  AS (t) -> ['EUR', 'EUR', 'EUR', 'EUR', 'EUR', 'EUR', 'EUR', 'EUR', 'EUR', 'USD', 'USD', 'USD', 'USD', 'USD', 'USD', 'GBP', 'GBP', 'JPY', 'JPY', 'CHF'][cityHash64(t, 'ccy') % 20 + 1];
CREATE OR REPLACE FUNCTION risk_instrument AS (t) ->
    [['IRS', 'Swaption', 'Bond', 'Cap/Floor'], ['FX Spot', 'FX Forward', 'FX Option', 'NDF'], ['Equity', 'Equity Option', 'TRS', 'Equity Future'],
     ['Corporate Bond', 'CDS', 'CLN', 'Index CDS'], ['Commodity Swap', 'Commodity Future', 'Commodity Option', 'Commodity Forward']][(risk_book(t) - 1) % 5 + 1][cityHash64(t, 'inst') % 4 + 1];
--  Sensitivity of the trade to its risk factor (PnL in trade currency for a shock of 1), drifting a little day after day.
--  Each group of books leans slightly long or short (51% / 49%), so desks carry a direction and partly offset each other.
CREATE OR REPLACE FUNCTION risk_delta AS (t, d) ->
    round(if(cityHash64(t, 'side') % 100 < 50 + if(cityHash64(intDiv(risk_book(t) - 1, 5) % 40, 'desk bias') % 2 = 0, 1, -1), 1, -1) * exp(7.0 + 1.2 * risk_norm(cityHash64(t, 'size'))) * (1 + 0.03 * risk_norm(cityHash64(t, toDate(d)))), 2);
--  The PnL vector: for each scenario, delta * (shock of the risk factor + a part specific to the trade).
CREATE OR REPLACE FUNCTION risk_pnl_vector AS (t, d, delta) ->
    arrayMap((sh, a) -> round(delta * (sh + 0.5 * risk_norm(cityHash64(t, a))), 2),
             arraySlice(dictGet('risk.dict_risk_factor', 'shocks', risk_rf(t)), risk_off(d) + 1, 260),
             range(risk_off(d) + 1, risk_off(d) + 261));

--  n trades for one as-of date, starting at trade id 10,000,000 + start, already in columns
--  (the bulk path, used for the large day).
CREATE OR REPLACE VIEW risk.generate_trades AS
SELECT
    toDate({as_of:String})                       AS as_of_date,
    risk_book(trade_id)                          AS book_id,
    10000000 + number                            AS trade_id,
    toUInt32(1 + cityHash64(trade_id, 'cpty') % 3000) AS counterparty_id,
    risk_instrument(trade_id)                    AS instrument,
    risk_ccy(trade_id)                           AS ccy,
    risk_rf(trade_id)                            AS rf_id,
    risk_delta(trade_id, as_of_date)             AS delta,
    risk_pnl_vector(trade_id, as_of_date, delta) AS pnl
FROM numbers_mt({start:UInt64}, {n:UInt64})
SETTINGS max_block_size = 8192;


--  The same trade as the risk engine sends it: one JSON message per trade.
CREATE OR REPLACE FUNCTION risk_message AS (t, d) ->
    concat('{"asOfDate":"', toString(toDate(d)), '","tradeId":', toString(t), ',"bookId":', toString(risk_book(t)),
           ',"counterpartyId":', toString(1 + cityHash64(t, 'cpty') % 3000), ',"instrument":"', risk_instrument(t),
           '","currency":"', risk_ccy(t), '","riskFactorId":', toString(risk_rf(t)), ',"delta":', toString(risk_delta(t, d)),
           ',"pnl":', toJSONString(risk_pnl_vector(t, d, risk_delta(t, d))), '}');

--  n engine messages for one as-of date (the streaming path, used for bronze).
CREATE OR REPLACE VIEW risk.generate_messages AS
SELECT
    now()                                                  AS received_at,
    {run:String}                                           AS run_id,
    risk_message(10000000 + number, {as_of:String})        AS payload
FROM numbers({start:UInt64}, {n:UInt64})
SETTINGS max_block_size = 8192;


-- ---------------------------------------------------------------------
--  CHECKPOINT 0/6
-- ---------------------------------------------------------------------
SELECT
    (SELECT count() FROM risk.scenario)     = 263 ? 'OK' : 'KO' AS scenarios_263,
    (SELECT count() FROM risk.risk_factor)  = 500 ? 'OK' : 'KO' AS risk_factors_500,
    (SELECT count() FROM risk.book)         = 200 ? 'OK' : 'KO' AS books_200,
    (SELECT uniqExact(desk) FROM risk.book) = 40  ? 'OK' : 'KO' AS desks_40,
    (SELECT length(pnl) FROM risk.generate_trades(as_of = '2026-12-03', start = 0, n = 1)) = 260 ? 'OK' : 'KO' AS vector_260,
    (SELECT isValidJSON(payload) FROM risk.generate_messages(as_of = '2026-12-03', run = 'TEST', start = 0, n = 1)) ? 'OK' : 'KO' AS message_is_json;

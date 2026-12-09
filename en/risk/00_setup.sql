-- =====================================================================
--  MARKET RISK ON CLICKHOUSE · 0/6 · Setup: reference data and generators
-- =====================================================================
--  Run this file as is (Cmd/Ctrl + Shift + Enter runs everything). About 10 seconds.
--
--  The scenario: an investment bank, "Atlas CIB". For every position and every as-of date its
--  risk engine delivers
--    - sensitivities: delta, vega, curvature (the inputs of sensitivity-based measures)
--    - a PnL VECTOR: the profit or loss of the position under each of 250 historical 1-day
--      scenarios. Value-at-Risk and Expected Shortfall are read from these vectors after they
--      have been summed up to the level the user looks at.
--  This is the "VaR-ES cube" of an in-memory OLAP engine, built here with tables and SQL.
--
--  Nothing is downloaded: every row is generated in SQL from hashes of the trade id, so the
--  generation is deterministic and every attendee gets the same figures.
--  The file has no query parameters: if the console asks for one, the wrong file is open.

CREATE DATABASE IF NOT EXISTS cib_risk;

-- ---------------------------------------------------------------------
--  1 · Small helpers and the risk measures
-- ---------------------------------------------------------------------
--  A standard normal draw from a 64-bit hash (sum of four 16-bit uniforms, rescaled).
CREATE OR REPLACE FUNCTION risk_norm AS (h) ->
    ((bitAnd(h, 65535) + bitAnd(bitShiftRight(h, 16), 65535) + bitAnd(bitShiftRight(h, 32), 65535) + bitShiftRight(h, 48)) / 65536. - 2.) * 1.7320508;

--  A uniform draw in [0, 1) from a 64-bit hash.
CREATE OR REPLACE FUNCTION risk_unif AS (h) -> (h % 1000000) / 1000000.;

--  The scenario window rolls by one business day per as-of date. Offset of an as-of date:
--  2026-11-30 -> 0, 2026-12-01 -> 1, ... 2026-12-04 -> 4.
CREATE OR REPLACE FUNCTION risk_off AS (d) -> toUInt16(dateDiff('day', toDate('2026-11-30'), toDate(d)));

--  Historical VaR: the loss at the given confidence level, as a positive number.
--  Rank = floor((1 - confidence) * N) + 1 on the sorted vector (99% on 250 scenarios = the 3rd worst).
CREATE OR REPLACE FUNCTION risk_var AS (v, conf) ->
    -(arraySort(v)[toUInt32(floor((1 - conf) * length(v))) + 1]);

--  Expected Shortfall: the mean of the worst floor((1 - confidence) * N) scenarios, as a positive number.
CREATE OR REPLACE FUNCTION risk_es AS (v, conf) ->
    -arrayAvg(arraySlice(arraySort(v), 1, toUInt32(floor((1 - conf) * length(v)))));

--  Position (1 to 250) of the scenario that gives the VaR.
CREATE OR REPLACE FUNCTION risk_var_scenario AS (v, conf) ->
    arraySort((i, x) -> x, arrayEnumerate(v), v)[toUInt32(floor((1 - conf) * length(v))) + 1];


-- ---------------------------------------------------------------------
--  2 · Scenarios: 254 business days ending 2026-12-03 (250 per as-of date, rolling)
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE cib_risk.scenario
(
    abs_idx        UInt16 COMMENT 'Position of the scenario in the full history, 1 = oldest',
    scenario_date  Date   COMMENT 'Business day whose market moves are replayed',
    stress         UInt8  COMMENT '1 for the five days of the simulated stress week'
)
ENGINE = MergeTree ORDER BY abs_idx
COMMENT 'Historical scenarios. For an as-of date with offset o (0 for 2026-11-30), scenario s of a PnL vector is abs_idx = s + o.';

INSERT INTO cib_risk.scenario
SELECT toUInt16(rn) AS abs_idx, d AS scenario_date, toUInt8(rn BETWEEN 150 AND 154) AS stress
FROM
(
    SELECT d, row_number() OVER (ORDER BY d) AS rn
    FROM (SELECT toDate('2026-12-03') - number AS d FROM numbers(400) WHERE toDayOfWeek(d) <= 5 ORDER BY d DESC LIMIT 254)
);

CREATE OR REPLACE DICTIONARY cib_risk.dict_scenario
(
    abs_idx UInt16, scenario_date Date, stress UInt8
)
PRIMARY KEY abs_idx
SOURCE(CLICKHOUSE(DATABASE 'cib_risk' TABLE 'scenario'))
LAYOUT(FLAT()) LIFETIME(0);


-- ---------------------------------------------------------------------
--  3 · Risk factors and their scenario shocks
-- ---------------------------------------------------------------------
--  500 risk factors in the five risk classes of FRTB. A shock is a 1-day move in percent.
--  Factors of a class move together (a class component), all classes share a market component,
--  and implied volatility moves against the market. This is what makes PnL vectors correlated.
CREATE OR REPLACE TABLE cib_risk.risk_factor
(
    risk_factor_id     UInt16                  COMMENT 'Risk factor id: risk class index * 100 + 1..100',
    risk_factor_class  LowCardinality(String)  COMMENT 'FRTB risk class: GIRR, CSR, EQ, FX or COMM',
    name               String                  COMMENT 'Readable name, for example GIRR curve 017 5Y',
    tenor              LowCardinality(String)  COMMENT 'Tenor bucket of the risk factor',
    daily_vol_pct      Float32                 COMMENT 'Typical 1-day move of the factor, in percent',
    shocks             Array(Float32)          COMMENT '1-day move in percent under each scenario of the full history (254 values)',
    vol_shocks         Array(Float32)          COMMENT 'Move of implied volatility, in vol points, under each scenario (254 values)'
)
ENGINE = MergeTree ORDER BY risk_factor_id
COMMENT 'Risk factor catalogue with the simulated market move of each factor under each scenario.';

INSERT INTO cib_risk.risk_factor
WITH
    ['GIRR', 'CSR', 'EQ', 'FX', 'COMM']                   AS classes,
    ['curve', 'spread', 'equity', 'pair', 'commodity']    AS kinds,
    [0.5, 0.9, 1.3, 0.6, 1.7]                             AS vols,
    ['1M', '3M', '6M', '1Y', '2Y', '5Y', '10Y', '30Y']    AS tenors
SELECT
    toUInt16(c * 100 + k)                                                                   AS risk_factor_id,
    classes[c + 1]                                                                          AS risk_factor_class,
    concat(classes[c + 1], ' ', kinds[c + 1], ' ', leftPad(toString(k), 3, '0'), ' ', tenors[k % 8 + 1]) AS name,
    tenors[k % 8 + 1]                                                                       AS tenor,
    vols[c + 1]                                                                             AS daily_vol_pct,
    arrayMap(a -> toFloat32(round(vols[c + 1]
                        * (  0.60 * risk_norm(cityHash64('class', c, a))                    -- move common to the risk class
                           + 0.45 * if(a BETWEEN 150 AND 154,                               -- move common to the whole market;
                                       -1.5 - abs(risk_norm(cityHash64('market', a))),      --   the stress week is a sell-off
                                       risk_norm(cityHash64('market', a)))
                           + 0.66 * risk_norm(cityHash64('factor', c, k, a)))               -- move specific to the factor
                       , 4)),
             range(1, 255))                                                                 AS shocks,
    arrayMap(a -> toFloat32(round(- 0.7 * if(a BETWEEN 150 AND 154,                         -- volatility rises when the market falls
                                             -1.5 - abs(risk_norm(cityHash64('market', a))),
                                             risk_norm(cityHash64('market', a)))
                                  + 0.7 * risk_norm(cityHash64('vol', c, a))
                       , 4)),
             range(1, 255))                                                                 AS vol_shocks
FROM (SELECT number AS c FROM numbers(5)) AS cl
CROSS JOIN (SELECT number + 1 AS k FROM numbers(100)) AS f;

CREATE OR REPLACE DICTIONARY cib_risk.dict_risk_factor
(
    risk_factor_id UInt16, risk_factor_class String, name String, tenor String, daily_vol_pct Float32,
    shocks Array(Float32), vol_shocks Array(Float32)
)
PRIMARY KEY risk_factor_id
SOURCE(CLICKHOUSE(DATABASE 'cib_risk' TABLE 'risk_factor'))
LAYOUT(FLAT()) LIFETIME(0);


-- ---------------------------------------------------------------------
--  4 · The booking hierarchy: legal entity > business line > desk > book
-- ---------------------------------------------------------------------
--  4 business lines x 5 desks = 20 desks. Each desk has one book per legal entity: 100 books.
--  A book belongs to one desk and one legal entity, a desk to one business line.
CREATE OR REPLACE TABLE cib_risk.book_ref
(
    book_idx       UInt16                  COMMENT 'Book index, 0 to 99: line * 25 + desk * 5 + entity',
    book           LowCardinality(String)  COMMENT 'Book name: desk and city of the legal entity',
    desk           LowCardinality(String)  COMMENT 'Trading desk, 20 in total',
    business_line  LowCardinality(String)  COMMENT 'Equities, Rates, FX & Commodities or Credit',
    legal_entity   LowCardinality(String)  COMMENT 'Booking legal entity, 5 in total',
    asset_class    LowCardinality(String)  COMMENT 'Equity, Rates, FX, Commodity or Credit',
    class_idx      UInt8                   COMMENT 'Main FRTB risk class of the desk: 0 GIRR, 1 CSR, 2 EQ, 3 FX, 4 COMM',
    instruments    Array(String)           COMMENT 'Instrument types traded by the desk; the last one is an option',
    direction      Int8                    COMMENT '+1 if the desk is structurally long its main risk class, -1 if short'
)
ENGINE = MergeTree ORDER BY book_idx
COMMENT 'Booking hierarchy, one row per book. Used by the generators and by the validation of incoming messages.';

INSERT INTO cib_risk.book_ref
WITH
    ['Equities', 'Rates', 'FX & Commodities', 'Credit'] AS lines,
    [['Cash Equities', 'Equity Derivatives', 'Delta One', 'Convertibles', 'Structured Equity'],
     ['G10 Swaps', 'Govies', 'Rates Options', 'Inflation', 'Short-Term Rates'],
     ['G10 FX', 'FX Options', 'EM FX', 'Energy', 'Metals'],
     ['IG Credit', 'High Yield', 'CDS Index', 'Securitised Products', 'EM Credit']] AS desks,
    [[['Equity', 'Equity Swap', 'Equity Option'], ['Equity Future', 'Variance Swap', 'Equity Option'], ['Equity Swap', 'Equity Future', 'Index Option'], ['Convertible Bond', 'Equity', 'Equity Option'], ['Structured Note', 'Equity Swap', 'Equity Option']],
     [['IRS', 'OIS', 'Swaption'], ['Government Bond', 'Bond Future', 'Bond Option'], ['IRS', 'Cap/Floor', 'Swaption'], ['Inflation Swap', 'Inflation Bond', 'Inflation Option'], ['FRA', 'OIS', 'STIR Option']],
     [['FX Spot', 'FX Forward', 'FX Option'], ['FX Forward', 'FX Swap', 'FX Option'], ['NDF', 'FX Forward', 'FX Option'], ['Commodity Future', 'Commodity Swap', 'Commodity Option'], ['Commodity Future', 'Commodity Swap', 'Commodity Option']],
     [['Corporate Bond', 'CDS', 'Bond Option'], ['Corporate Bond', 'Loan', 'CDS Option'], ['Index CDS', 'CDS', 'Index CDS Option'], ['ABS', 'CLO', 'CDS Option'], ['Sovereign Bond', 'CDS', 'CDS Option']]] AS instr,
    [[2, 2, 2, 2, 2], [0, 0, 0, 0, 0], [3, 3, 3, 4, 4], [1, 1, 1, 1, 1]]                 AS class_of,
    ['Atlas CIB SA', 'Atlas CIB UK Ltd', 'Atlas Securities LLC', 'Atlas CIB Asia Ltd', 'Atlas Bank AG'] AS entities,
    ['Paris', 'London', 'New York', 'Hong Kong', 'Frankfurt']                            AS cities,
    intDiv(number, 25)      AS l,
    intDiv(number, 5) % 5   AS k,
    number % 5              AS e
SELECT
    toUInt16(number)                                  AS book_idx,
    concat(desks[l + 1][k + 1], ' ', cities[e + 1])   AS book,
    desks[l + 1][k + 1]                               AS desk,
    lines[l + 1]                                      AS business_line,
    entities[e + 1]                                   AS legal_entity,
    ['Rates', 'Credit', 'Equity', 'FX', 'Commodity'][class_of[l + 1][k + 1] + 1] AS asset_class,
    toUInt8(class_of[l + 1][k + 1])                   AS class_idx,
    instr[l + 1][k + 1]                               AS instruments,
    toInt8(if(cityHash64('direction', l, k) % 5 = 0, -1, 1)) AS direction
FROM numbers(100);

CREATE OR REPLACE DICTIONARY cib_risk.dict_book
(
    book_idx UInt16, book String, desk String, business_line String, legal_entity String,
    asset_class String, class_idx UInt8, instruments Array(String), direction Int8
)
PRIMARY KEY book_idx
SOURCE(CLICKHOUSE(DATABASE 'cib_risk' TABLE 'book_ref'))
LAYOUT(FLAT()) LIFETIME(0);


-- ---------------------------------------------------------------------
--  5 · The generators
-- ---------------------------------------------------------------------
--  One position per trade and as-of date. Everything is a hash of the trade id, so a trade keeps
--  its book, counterparty and risk factor from one as-of date to the next; only its market
--  value and its sensitivities drift.
--    - the hierarchy is skewed: Equities and FX & Commodities carry more trades than Credit
--    - notional: log-normal, median about 2 million USD
--    - delta: PnL in USD for a +1% move of the risk factor; vega: for +1 vol point;
--      curvature: PnL of a 1% move that delta does not explain, net of the time decay of a
--      typical day. Options only for the last two.
--    - PnL vector: delta x shock + curvature x (shock^2 - typical^2) + vega x vol shock + a part specific to
--      the trade, under each of the 250 scenarios. To run 1,000 scenarios, generate 1,004
--      shocks in section 3 and replace 250 by 1000 below.
--  The generators are plain SQL functions of the trade id (t) and the as-of date (d).

--  The book of a trade: business line, then desk, then legal entity, each with its own weights.
CREATE OR REPLACE FUNCTION gen_book AS (t) ->
    toUInt16(  25 * multiIf(risk_unif(cityHash64(t, 'line')) < 0.34, 0, risk_unif(cityHash64(t, 'line')) < 0.60, 1, risk_unif(cityHash64(t, 'line')) < 0.86, 2, 3)
             +  5 * multiIf(risk_unif(cityHash64(t, 'desk')) < 0.32, 0, risk_unif(cityHash64(t, 'desk')) < 0.57, 1, risk_unif(cityHash64(t, 'desk')) < 0.77, 2, risk_unif(cityHash64(t, 'desk')) < 0.91, 3, 4)
             +      multiIf(risk_unif(cityHash64(t, 'entity')) < 0.38, 0, risk_unif(cityHash64(t, 'entity')) < 0.64, 1, risk_unif(cityHash64(t, 'entity')) < 0.82, 2, risk_unif(cityHash64(t, 'entity')) < 0.93, 3, 4));

--  Its risk class: four trades in five carry the main risk class of their desk, the fifth another one.
CREATE OR REPLACE FUNCTION gen_class AS (t) ->
    if(cityHash64(t, 'cross') % 5 = 0, toUInt8(cityHash64(t, 'class') % 5), dictGet('cib_risk.dict_book', 'class_idx', gen_book(t)));

--  Its risk factor, inside the risk class (some factors are traded more than others).
CREATE OR REPLACE FUNCTION gen_factor AS (t) ->
    toUInt16(gen_class(t) * 100 + 1 + toUInt16(100 * pow(risk_unif(cityHash64(t, 'factor')), 1.5)));

--  Its instrument: 1 or 2 are linear instruments of the desk, 3 is an option.
CREATE OR REPLACE FUNCTION gen_instrument AS (t) ->
    multiIf(risk_unif(cityHash64(t, 'instrument')) < 0.45, 1, risk_unif(cityHash64(t, 'instrument')) < 0.72, 2, 3);

CREATE OR REPLACE FUNCTION gen_notional AS (t) ->
    round(exp(14.7 + 1.1 * risk_norm(cityHash64(t, 'size'))), -3);

--  Delta. A desk leans one way on its main risk class: 56% of its trades go in its direction.
--  The trade drifts a little every day, and its book is built up or cut back.
CREATE OR REPLACE FUNCTION gen_delta AS (t, d) ->
    round(  if(cityHash64(t, 'side') % 100 < 50 + 6 * dictGet('cib_risk.dict_book', 'direction', gen_book(t))
                                                    * (gen_class(t) = dictGet('cib_risk.dict_book', 'class_idx', gen_book(t))), 1, -1)
          * gen_notional(t) * 0.01 * (0.0012 + 0.011 * risk_unif(cityHash64(t, 'delta')))
          * (1 + 0.03 * risk_norm(cityHash64(t, d, 'drift')))
          * (1 + 0.10 * risk_norm(cityHash64(gen_book(t), d, 'book drift'))), 2);

CREATE OR REPLACE FUNCTION gen_vega AS (t) ->
    round((gen_instrument(t) = 3) * gen_notional(t) * 0.0001 * risk_norm(cityHash64(t, 'vega')), 2);

CREATE OR REPLACE FUNCTION gen_curvature AS (t, d) ->
    round((gen_instrument(t) = 3) * abs(gen_delta(t, d)) * 0.12 * if(cityHash64(t, 'gamma') % 3 = 0, -1, 1), 2);

--  The PnL vector: the sensitivities applied to the shocks of the risk factor, scenario by scenario.
CREATE OR REPLACE FUNCTION gen_pnl_vector AS (t, d) ->
    arrayMap((m, v, a) -> toFloat32(round(  gen_delta(t, d) * m
                                          + gen_curvature(t, d) * (m * m - pow(dictGet('cib_risk.dict_risk_factor', 'daily_vol_pct', gen_factor(t)), 2))
                                          + gen_vega(t) * v
                                          + 0.4 * abs(gen_delta(t, d)) * dictGet('cib_risk.dict_risk_factor', 'daily_vol_pct', gen_factor(t)) * risk_norm(cityHash64(t, a)))),
             arraySlice(dictGet('cib_risk.dict_risk_factor', 'shocks', gen_factor(t)), 1 + risk_off(d), 250),
             arraySlice(dictGet('cib_risk.dict_risk_factor', 'vol_shocks', gen_factor(t)), 1 + risk_off(d), 250),
             range(1 + risk_off(d), 251 + risk_off(d)));

--  One position: a named tuple with the columns of cib_risk.market_risk_positions, in order.
--      INSERT INTO ... SELECT untuple(gen_position(number + 1, toDate('2026-11-30'))) FROM numbers_mt(100000)
CREATE OR REPLACE FUNCTION gen_position AS (t, d) ->
    CAST(tuple(
        d,
        dictGet('cib_risk.dict_book', 'legal_entity', gen_book(t)),
        dictGet('cib_risk.dict_book', 'business_line', gen_book(t)),
        dictGet('cib_risk.dict_book', 'desk', gen_book(t)),
        dictGet('cib_risk.dict_book', 'book', gen_book(t)),
        concat('CP', leftPad(toString(1 + toUInt32(5000 * pow(risk_unif(cityHash64(t, 'cpty')), 2))), 5, '0')),
        toUInt32(t),
        dictGet('cib_risk.dict_book', 'asset_class', gen_book(t)),
        dictGet('cib_risk.dict_book', 'instruments', gen_book(t))[gen_instrument(t)],
        ['USD', 'EUR', 'GBP', 'JPY', 'CHF', 'CAD', 'AUD', 'HKD', 'SGD', 'CNH'][1 + toUInt8(10 * pow(risk_unif(cityHash64(t, 'ccy')), 2.4))],
        ['GIRR', 'CSR', 'EQ', 'FX', 'COMM'][gen_class(t) + 1],
        gen_factor(t),
        gen_notional(t),
        round(gen_notional(t) * 0.02 * risk_norm(cityHash64(t, d, 'mtm')), 2),
        gen_delta(t, d),
        gen_vega(t),
        gen_curvature(t, d),
        gen_pnl_vector(t, d),
        toDateTime64(d, 3) + INTERVAL 18 HOUR,
        toUInt8(0)),
    'Tuple(as_of_date Date, legal_entity String, business_line String, desk String, book String, counterparty_id String, trade_id UInt32, asset_class String, instrument String, currency String, risk_factor_class String, risk_factor_id UInt16, notional_usd Float64, mtm_usd Float64, delta_usd Float64, vega_usd Float64, curvature_usd Float64, pnl_vector Array(Float32), version_ts DateTime64(3), is_deleted UInt8)');

--  The same position as a JSON message, the way a risk engine publishes it (the streaming path).
CREATE OR REPLACE FUNCTION gen_message AS (t, d) -> toJSONString(gen_position(t, d));


-- ---------------------------------------------------------------------
--  CHECKPOINT 0/6
-- ---------------------------------------------------------------------
SELECT
    (SELECT count() FROM cib_risk.scenario) = 254 ? 'OK' : 'KO'                                      AS scenarios_254,
    (SELECT count() FROM cib_risk.risk_factor) = 500 ? 'OK' : 'KO'                                   AS risk_factors_500,
    (SELECT uniqExact(book) = 100 AND uniqExact(desk) = 20 FROM cib_risk.book_ref) ? 'OK' : 'KO'     AS books_100_desks_20,
    (SELECT length(gen_position(1, toDate('2026-12-04')).pnl_vector)) = 250 ? 'OK' : 'KO'             AS vectors_250,
    (SELECT isValidJSON(gen_message(1, toDate('2026-12-04')))) ? 'OK' : 'KO'                        AS messages_are_json;

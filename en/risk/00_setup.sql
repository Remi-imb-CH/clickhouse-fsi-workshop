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
--
--  Nothing is downloaded: every row is generated in SQL from hashes of the trade id, so the
--  generation is deterministic and every attendee gets the same figures.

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

--  The full history holds 254 business days ending 2026-12-03, numbered 1 (oldest) to 254.
--  Scenario s of a PnL vector for an as-of date with offset o is number s + o of the history.
--  The business day of a scenario of the history, and whether it is in the simulated stress week:
CREATE OR REPLACE FUNCTION risk_scenario_date AS (i) ->
    toDate('2026-12-03') - toUInt16((254 - i) + 2 * intDiv((254 - i) + 1, 5));
CREATE OR REPLACE FUNCTION risk_is_stress AS (i) -> toUInt8(i BETWEEN 150 AND 154);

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
SELECT toUInt16(number + 1), risk_scenario_date(number + 1), risk_is_stress(number + 1)
FROM numbers(254);


-- ---------------------------------------------------------------------
--  3 · Risk factors and their scenario shocks
-- ---------------------------------------------------------------------
--  500 risk factors in the five risk classes of FRTB: class c (0 GIRR, 1 CSR, 2 EQ, 3 FX, 4 COMM)
--  and number k (1 to 100) give the risk factor id c * 100 + k.
--  A shock is the 1-day move of a factor, in percent, on day i of the history. Factors of a
--  class move together (a class component), all classes share a market component, and implied
--  volatility moves against the market. This is what makes PnL vectors correlated.

--  The market component: the stress week is a sell-off.
CREATE OR REPLACE FUNCTION risk_market_move AS (i) ->
    if(i BETWEEN 150 AND 154, -1.5 - abs(risk_norm(cityHash64('market', toUInt8(i)))), risk_norm(cityHash64('market', toUInt8(i))));

--  Typical 1-day move of a factor of class c, in percent.
CREATE OR REPLACE FUNCTION risk_daily_vol AS (c) -> [0.5, 0.9, 1.3, 0.6, 1.7][c + 1];

--  The shock of factor (c, k) on day i: class component + market component + its own part.
CREATE OR REPLACE FUNCTION risk_shock AS (c, k, i) ->
    toFloat32(round(risk_daily_vol(c) * (  0.60 * risk_norm(cityHash64('class', toUInt64(c), toUInt8(i)))
                                         + 0.45 * risk_market_move(i)
                                         + 0.66 * risk_norm(cityHash64('factor', toUInt64(c), toUInt64(k), toUInt8(i)))), 4));

--  The move of implied volatility for class c on day i, in vol points.
CREATE OR REPLACE FUNCTION risk_vol_shock AS (c, i) ->
    toFloat32(round(-0.7 * risk_market_move(i) + 0.7 * risk_norm(cityHash64('vol', toUInt64(c), toUInt8(i))), 4));

CREATE OR REPLACE TABLE cib_risk.risk_factor
(
    risk_factor_id     UInt16                  COMMENT 'Risk factor id: risk class index * 100 + 1..100',
    risk_factor_class  LowCardinality(String)  COMMENT 'FRTB risk class: GIRR, CSR, EQ, FX or COMM',
    name               String                  COMMENT 'Readable name, for example GIRR curve 017 5Y',
    tenor              LowCardinality(String)  COMMENT 'Tenor bucket of the risk factor',
    daily_vol_pct      Float32                 COMMENT 'Typical 1-day move of the factor, in percent',
    shocks             Array(Float32)          COMMENT '1-day move in percent on each day of the full history (254 values)'
)
ENGINE = MergeTree ORDER BY risk_factor_id
COMMENT 'Risk factor catalogue with the simulated market move of each factor on each day of the scenario history.';

INSERT INTO cib_risk.risk_factor
WITH
    ['GIRR', 'CSR', 'EQ', 'FX', 'COMM']                   AS classes,
    ['curve', 'spread', 'equity', 'pair', 'commodity']    AS kinds,
    ['1M', '3M', '6M', '1Y', '2Y', '5Y', '10Y', '30Y']    AS tenors
SELECT
    toUInt16(c * 100 + k),
    classes[c + 1],
    concat(classes[c + 1], ' ', kinds[c + 1], ' ', leftPad(toString(k), 3, '0'), ' ', tenors[k % 8 + 1]),
    tenors[k % 8 + 1],
    risk_daily_vol(c),
    arrayMap(i -> risk_shock(c, k, i), range(1, 255))
FROM (SELECT number AS c FROM numbers(5)) AS cl
CROSS JOIN (SELECT number + 1 AS k FROM numbers(100)) AS f;


-- ---------------------------------------------------------------------
--  4 · The booking hierarchy: legal entity > business line > desk > book
-- ---------------------------------------------------------------------
--  4 business lines x 5 desks = 20 desks. Each desk has one book per legal entity: 100 books.
--  A book belongs to one desk and one legal entity, a desk to one business line.
--  A book has an index b from 0 to 99: line * 25 + desk * 5 + entity. The functions below give
--  its attributes; the generators and the table cib_risk.book_ref both use them.
CREATE OR REPLACE FUNCTION book_line AS (b) ->
    ['Equities', 'Rates', 'FX & Commodities', 'Credit'][intDiv(b, 25) + 1];

CREATE OR REPLACE FUNCTION book_desk AS (b) ->
    ['Cash Equities', 'Equity Derivatives', 'Delta One', 'Convertibles', 'Structured Equity',
     'G10 Swaps', 'Govies', 'Rates Options', 'Inflation', 'Short-Term Rates',
     'G10 FX', 'FX Options', 'EM FX', 'Energy', 'Metals',
     'IG Credit', 'High Yield', 'CDS Index', 'Securitised Products', 'EM Credit'][intDiv(b, 5) + 1];

CREATE OR REPLACE FUNCTION book_entity AS (b) ->
    ['Atlas CIB SA', 'Atlas CIB UK Ltd', 'Atlas Securities LLC', 'Atlas CIB Asia Ltd', 'Atlas Bank AG'][b % 5 + 1];

CREATE OR REPLACE FUNCTION book_name AS (b) ->
    concat(book_desk(b), ' ', ['Paris', 'London', 'New York', 'Hong Kong', 'Frankfurt'][b % 5 + 1]);

--  Main FRTB risk class of the desk: 0 GIRR, 1 CSR, 2 EQ, 3 FX, 4 COMM.
CREATE OR REPLACE FUNCTION book_class AS (b) ->
    [2, 2, 2, 2, 2,  0, 0, 0, 0, 0,  3, 3, 3, 4, 4,  1, 1, 1, 1, 1][intDiv(b, 5) + 1];

--  The three instrument types of the desk; the last one is an option.
CREATE OR REPLACE FUNCTION book_instruments AS (b) ->
    [['Equity', 'Equity Swap', 'Equity Option'], ['Equity Future', 'Variance Swap', 'Equity Option'], ['Equity Swap', 'Equity Future', 'Index Option'], ['Convertible Bond', 'Equity', 'Equity Option'], ['Structured Note', 'Equity Swap', 'Equity Option'],
     ['IRS', 'OIS', 'Swaption'], ['Government Bond', 'Bond Future', 'Bond Option'], ['IRS', 'Cap/Floor', 'Swaption'], ['Inflation Swap', 'Inflation Bond', 'Inflation Option'], ['FRA', 'OIS', 'STIR Option'],
     ['FX Spot', 'FX Forward', 'FX Option'], ['FX Forward', 'FX Swap', 'FX Option'], ['NDF', 'FX Forward', 'FX Option'], ['Commodity Future', 'Commodity Swap', 'Commodity Option'], ['Commodity Future', 'Commodity Swap', 'Commodity Option'],
     ['Corporate Bond', 'CDS', 'Bond Option'], ['Corporate Bond', 'Loan', 'CDS Option'], ['Index CDS', 'CDS', 'Index CDS Option'], ['ABS', 'CLO', 'CDS Option'], ['Sovereign Bond', 'CDS', 'CDS Option']][intDiv(b, 5) + 1];

--  +1 if the desk is structurally long its main risk class, -1 if short (one desk in five).
CREATE OR REPLACE FUNCTION book_direction AS (b) ->
    if(cityHash64('direction', toUInt64(intDiv(b, 25)), toUInt8(intDiv(b, 5) % 5)) % 5 = 0, -1, 1);

CREATE OR REPLACE TABLE cib_risk.book_ref
(
    book_idx       UInt16                  COMMENT 'Book index, 0 to 99: line * 25 + desk * 5 + entity',
    book           LowCardinality(String)  COMMENT 'Book name: desk and city of the legal entity',
    desk           LowCardinality(String)  COMMENT 'Trading desk, 20 in total',
    business_line  LowCardinality(String)  COMMENT 'Equities, Rates, FX & Commodities or Credit',
    legal_entity   LowCardinality(String)  COMMENT 'Booking legal entity, 5 in total',
    asset_class    LowCardinality(String)  COMMENT 'Equity, Rates, FX, Commodity or Credit',
    instruments    Array(String)           COMMENT 'Instrument types traded by the desk; the last one is an option'
)
ENGINE = MergeTree ORDER BY book_idx
COMMENT 'Booking hierarchy, one row per book. Used to validate incoming messages and to attach adjustments to the hierarchy.';

INSERT INTO cib_risk.book_ref
SELECT
    toUInt16(number), book_name(number), book_desk(number), book_line(number), book_entity(number),
    ['Rates', 'Credit', 'Equity', 'FX', 'Commodity'][book_class(number) + 1],
    book_instruments(number)
FROM numbers(100);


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
--      the trade, under each of the 250 scenarios. To run 1,000 scenarios, use 1,004
--      days of history (the 254 of sections 1 and 2) and replace 250 by 1000 below.
--  The generators are plain SQL functions of the trade id (t) and the as-of date (d).

--  The book of a trade: business line, then desk, then legal entity, each with its own weights.
CREATE OR REPLACE FUNCTION gen_book AS (t) ->
    toUInt16(  25 * multiIf(risk_unif(cityHash64(t, 'line')) < 0.34, 0, risk_unif(cityHash64(t, 'line')) < 0.60, 1, risk_unif(cityHash64(t, 'line')) < 0.86, 2, 3)
             +  5 * multiIf(risk_unif(cityHash64(t, 'desk')) < 0.32, 0, risk_unif(cityHash64(t, 'desk')) < 0.57, 1, risk_unif(cityHash64(t, 'desk')) < 0.77, 2, risk_unif(cityHash64(t, 'desk')) < 0.91, 3, 4)
             +      multiIf(risk_unif(cityHash64(t, 'entity')) < 0.38, 0, risk_unif(cityHash64(t, 'entity')) < 0.64, 1, risk_unif(cityHash64(t, 'entity')) < 0.82, 2, risk_unif(cityHash64(t, 'entity')) < 0.93, 3, 4));

--  Its risk class: four trades in five carry the main risk class of their desk, the fifth another one.
CREATE OR REPLACE FUNCTION gen_class AS (t) ->
    if(cityHash64(t, 'cross') % 5 = 0, toUInt8(cityHash64(t, 'class') % 5), book_class(gen_book(t)));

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
    round(  if(cityHash64(t, 'side') % 100 < 50 + 6 * book_direction(gen_book(t))
                                                    * (gen_class(t) = book_class(gen_book(t))), 1, -1)
          * gen_notional(t) * 0.01 * (0.0012 + 0.011 * risk_unif(cityHash64(t, 'delta')))
          * (1 + 0.03 * risk_norm(cityHash64(t, d, 'drift')))
          * (1 + 0.10 * risk_norm(cityHash64(gen_book(t), d, 'book drift'))), 2);

CREATE OR REPLACE FUNCTION gen_vega AS (t) ->
    round((gen_instrument(t) = 3) * gen_notional(t) * 0.0001 * risk_norm(cityHash64(t, 'vega')), 2);

CREATE OR REPLACE FUNCTION gen_curvature AS (t, d) ->
    round((gen_instrument(t) = 3) * abs(gen_delta(t, d)) * 0.12 * if(cityHash64(t, 'gamma') % 3 = 0, -1, 1), 2);

--  The PnL vector: the sensitivities applied to the shocks of the risk factor, scenario by scenario.
CREATE OR REPLACE FUNCTION gen_pnl_vector AS (t, d) ->
    arrayMap(i -> toFloat32(round(  gen_delta(t, d) * risk_shock(gen_class(t), gen_factor(t) - gen_class(t) * 100, i)
                                  + gen_curvature(t, d) * (pow(risk_shock(gen_class(t), gen_factor(t) - gen_class(t) * 100, i), 2) - pow(risk_daily_vol(gen_class(t)), 2))
                                  + gen_vega(t) * risk_vol_shock(gen_class(t), i)
                                  + 0.4 * abs(gen_delta(t, d)) * risk_daily_vol(gen_class(t)) * risk_norm(cityHash64(t, i)))),
             range(1 + risk_off(d), 251 + risk_off(d)));

--  One position: a named tuple with the columns of cib_risk.market_risk_positions, in order.
--      INSERT INTO ... SELECT untuple(p) FROM (SELECT gen_position(number + 1, toDate('2026-11-30')) AS p FROM numbers_mt(100000))
CREATE OR REPLACE FUNCTION gen_position AS (t, d) ->
    CAST(tuple(
        d,
        book_entity(gen_book(t)),
        book_line(gen_book(t)),
        book_desk(gen_book(t)),
        book_name(gen_book(t)),
        concat('CP', leftPad(toString(1 + toUInt32(5000 * pow(risk_unif(cityHash64(t, 'cpty')), 2))), 5, '0')),
        toUInt32(t),
        ['Rates', 'Credit', 'Equity', 'FX', 'Commodity'][book_class(gen_book(t)) + 1],
        book_instruments(gen_book(t))[gen_instrument(t)],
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

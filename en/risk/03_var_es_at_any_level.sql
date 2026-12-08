-- =====================================================================
--  MARKET RISK ON CLICKHOUSE · 3/6 · VaR and ES at any level, in SQL
-- =====================================================================
--  Run query by query. About 20 minutes. Step 9 is optional.
--
--  The KPIs of 1/6 came from gold. This file goes back to silver, the trade level, to show that
--  ANY level can be asked on the fly. A VaR at a given level is always two steps:
--      1. GROUP BY the levels of the view, sumForEach(pnl)   -> one summed vector per cell
--      2. risk_var(vector, 0.99)                             -> one number per cell
--  VaR is not additive, so step 2 always comes AFTER step 1. Everything in this file is a
--  variation on these two steps.
--
--  All measures are in EUR. Vectors are stored in trade currency, so the conversion is a
--  leaf-level operation: risk_convert multiplies each vector by its own FX rate before the sum.


-- STEP 1 · The bank: one vector, two numbers
SELECT
    sum(trades)                               AS trades,
    round(risk_var(sumForEach(v), 0.99) / 1e6, 2)   AS var_99_m_eur,
    round(risk_es(sumForEach(v), 0.975) / 1e6, 2)   AS es_975_m_eur
FROM
(
    SELECT count() AS trades, sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')) AS v
    FROM risk.trade_pnl
    WHERE as_of_date = '2026-12-03'
    GROUP BY ccy
);
-- What to look for: 300,000 vectors converted and summed, then one sort of 260 values.
-- The inner query keeps one vector per currency: this is exactly what gold stores.

--  The same thing written in one level, for the rest of the file:
SELECT
    round(risk_var(sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')), 0.99) / 1e6, 2)  AS var_99_m_eur,
    round(risk_es(sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')), 0.975) / 1e6, 2)  AS es_975_m_eur
FROM risk.trade_pnl
WHERE as_of_date = '2026-12-03';


-- STEP 2 · Any level of the hierarchy: GROUP BY
--  The levels come from the book dictionary. WITH ROLLUP adds the sub-totals and the grand total,
--  each one computed from its own summed vector (not by adding the VaRs below it).
SELECT
    dictGet('risk.dict_book', 'legal_entity', book_id)   AS legal_entity,
    dictGet('risk.dict_book', 'business_line', book_id)  AS business_line,
    count()                                              AS trades,
    round(risk_var(sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')), 0.99) / 1e6, 2)  AS var_99_m_eur,
    round(risk_es(sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')), 0.975) / 1e6, 2)  AS es_975_m_eur
FROM risk.trade_pnl
WHERE as_of_date = '2026-12-03'
GROUP BY legal_entity, business_line WITH ROLLUP
ORDER BY legal_entity, business_line;
-- What to look for: the rows with an empty business_line are the totals per legal entity, the row
-- with both empty is the bank. Add up the five business lines of Paris: the sum is larger than the
-- Paris total. The difference is the diversification benefit.

--  Diversification, measured: sum of the desk VaRs against the VaR of the bank.
SELECT
    round(sum(desk_var) / 1e6, 2)                         AS sum_of_desk_vars_m,
    round(risk_var(sumForEach(v), 0.99) / 1e6, 2)         AS bank_var_m,
    round(100 * (1 - bank_var_m / sum_of_desk_vars_m), 1) AS diversification_pct
FROM
(
    SELECT dictGet('risk.dict_book', 'desk', book_id) AS desk,
           sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')) AS v,
           risk_var(v, 0.99) AS desk_var
    FROM risk.trade_pnl
    WHERE as_of_date = '2026-12-03'
    GROUP BY desk
);


-- STEP 3 · Slice and dice on any attribute
--  Any column or dictionary attribute can be a level: there is no cube schema to redeploy.
--  VaR by instrument type and currency, for one business line:
SELECT
    instrument,
    ccy,
    count() AS trades,
    round(risk_var(sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')), 0.99) / 1e6, 2) AS var_99_m_eur
FROM risk.trade_pnl
WHERE as_of_date = '2026-12-03'
  AND dictGet('risk.dict_book', 'business_line', book_id) = 'Rates'
GROUP BY instrument, ccy
ORDER BY var_99_m_eur DESC
LIMIT 10;

--  VaR by risk class, across all desks. A desk mostly carries the risk class of its business
--  line, but not only: the risk class comes from the risk factor of each trade.
SELECT
    dictGet('risk.dict_risk_factor', 'risk_class', rf_id) AS risk_class,
    count() AS trades,
    uniqExact(dictGet('risk.dict_book', 'business_line', book_id)) AS business_lines_involved,
    round(risk_var(sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')), 0.99) / 1e6, 2) AS var_99_m_eur
FROM risk.trade_pnl
WHERE as_of_date = '2026-12-03'
GROUP BY risk_class
ORDER BY var_99_m_eur DESC;

--  Top 10 counterparties by standalone VaR (3,000 counterparties, 3,000 summed vectors):
SELECT
    counterparty_id,
    count() AS trades,
    round(risk_var(sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')), 0.99) / 1e6, 3) AS var_99_m_eur
FROM risk.trade_pnl
WHERE as_of_date = '2026-12-03'
GROUP BY counterparty_id
ORDER BY var_99_m_eur DESC
LIMIT 10;


-- STEP 4 · Incremental VaR: what does each business line add to the bank?
--  Incremental VaR of X = VaR(bank) - VaR(bank without X). The vector of "the bank without X" is
--  the bank vector minus the vector of X: no second pass over the trades.
WITH
    bank AS (SELECT sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')) AS v FROM risk.trade_pnl WHERE as_of_date = '2026-12-03')
SELECT
    business_line,
    round(risk_var(v, 0.99) / 1e6, 2)                                                    AS standalone_var_m,
    round((risk_var(bank_v, 0.99) - risk_var(arrayMap((b, x) -> b - x, bank_v, v), 0.99)) / 1e6, 2) AS incremental_var_m
FROM
(
    SELECT dictGet('risk.dict_book', 'business_line', book_id) AS business_line,
           sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')) AS v
    FROM risk.trade_pnl
    WHERE as_of_date = '2026-12-03'
    GROUP BY business_line
) AS lines
CROSS JOIN (SELECT v AS bank_v FROM bank) AS b
ORDER BY incremental_var_m DESC;
-- What to look for: a business line can have a large standalone VaR and a small incremental VaR
-- when it offsets the rest of the bank.


-- STEP 5 · Component VaR: an additive breakdown
--  Component VaR of X = the PnL of X in the scenario that gives the VaR of the bank.
--  The components add up exactly to the bank VaR.
WITH
    (SELECT risk_var_scenario(sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')), 0.99)
     FROM risk.trade_pnl WHERE as_of_date = '2026-12-03') AS var_scenario
SELECT
    dictGet('risk.dict_book', 'business_line', book_id)  AS business_line,
    var_scenario,
    dictGet('risk.dict_scenario', 'scenario_date', toUInt16(var_scenario + risk_off('2026-12-03'))) AS scenario_date,
    round(-sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR'))[var_scenario] / 1e6, 2) AS component_var_m
FROM risk.trade_pnl
WHERE as_of_date = '2026-12-03'
GROUP BY business_line WITH TOTALS
ORDER BY component_var_m DESC;
-- What to look for: the TOTALS row equals the bank VaR of step 1.


-- STEP 6 · Open the vector: the worst scenarios of the bank
--  The vector is unfolded with ARRAY JOIN: one row per scenario, joined to the scenario calendar.
SELECT
    scenario,
    dictGet('risk.dict_scenario', 'scenario_date', toUInt16(scenario + risk_off('2026-12-03'))) AS scenario_date,
    dictGet('risk.dict_scenario', 'stress', toUInt16(scenario + risk_off('2026-12-03')))        AS stress_week,
    round(pnl_eur / 1e6, 2) AS bank_pnl_m_eur
FROM
(
    SELECT sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')) AS v
    FROM risk.trade_pnl
    WHERE as_of_date = '2026-12-03'
)
ARRAY JOIN v AS pnl_eur, arrayEnumerate(v) AS scenario
ORDER BY pnl_eur
LIMIT 8;
-- What to look for: days of the simulated stress week (end of June, start of July 2026) are among
-- the worst scenarios.

--  The same worst scenarios, broken down by business line (a pivot: one column per line).
SELECT
    scenario,
    dictGet('risk.dict_scenario', 'scenario_date', toUInt16(scenario + risk_off('2026-12-03'))) AS scenario_date,
    round(sum(pnl_eur) / 1e6, 2)                                   AS bank,
    round(sumIf(pnl_eur, business_line = 'Rates') / 1e6, 2)        AS rates,
    round(sumIf(pnl_eur, business_line = 'FX') / 1e6, 2)           AS fx,
    round(sumIf(pnl_eur, business_line = 'Equities') / 1e6, 2)     AS equities,
    round(sumIf(pnl_eur, business_line = 'Credit') / 1e6, 2)       AS credit,
    round(sumIf(pnl_eur, business_line = 'Commodities') / 1e6, 2)  AS commodities
FROM
(
    SELECT dictGet('risk.dict_book', 'business_line', book_id) AS business_line,
           sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')) AS v
    FROM risk.trade_pnl
    WHERE as_of_date = '2026-12-03'
    GROUP BY business_line
)
ARRAY JOIN v AS pnl_eur, arrayEnumerate(v) AS scenario
GROUP BY scenario
ORDER BY bank
LIMIT 5;


-- STEP 7 · Drill down to the trades
--  Which trades of one book lose the most in the VaR scenario of that book?
--  The filter on book_id uses the primary key: only that book is read.
WITH
    (SELECT risk_var_scenario(sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')), 0.99)
     FROM risk.trade_pnl WHERE as_of_date = '2026-12-03' AND book_id = 17) AS var_scenario
SELECT
    trade_id,
    instrument,
    dictGet('risk.dict_risk_factor', 'name', rf_id) AS risk_factor,
    ccy,
    round(risk_convert(pnl, as_of_date, ccy, 'EUR')[var_scenario]) AS pnl_in_var_scenario_eur
FROM risk.trade_pnl
WHERE as_of_date = '2026-12-03' AND book_id = 17
ORDER BY pnl_in_var_scenario_eur
LIMIT 10;


-- STEP 8 · Across dates and across desks: window functions
--  A window function reads the other rows of the result without collapsing them.
--  a) Day-over-day. lagInFrame gives the value of the previous as-of date of the same business line.
SELECT
    business_line,
    as_of_date,
    round(var_99 / 1e6, 2)                                                                              AS var_99_m,
    round((var_99 - lagInFrame(var_99) OVER (PARTITION BY business_line ORDER BY as_of_date)) / 1e6, 2) AS change_m
FROM
(
    SELECT dictGet('risk.dict_book', 'business_line', book_id) AS business_line,
           as_of_date,
           risk_var(sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')), 0.99) AS var_99
    FROM risk.trade_pnl
    GROUP BY business_line, as_of_date
)
ORDER BY business_line, as_of_date;
-- What to look for: three days are compared in one query. The first day of each line has no
-- previous day: its change is the VaR itself.

--  b) Ranking and concentration. Each desk inside its business line: its rank, its share of the
--     desk VaRs of the line, and the running share from the largest desk down.
SELECT
    business_line,
    desk,
    round(var_99 / 1e6, 2)                                                           AS var_99_m,
    rank() OVER (PARTITION BY business_line ORDER BY var_99 DESC)                    AS rank_in_line,
    round(100 * var_99 / sum(var_99) OVER (PARTITION BY business_line), 1)           AS pct_of_line,
    round(100 * sum(var_99) OVER (PARTITION BY business_line ORDER BY var_99 DESC
                                  ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)
              / sum(var_99) OVER (PARTITION BY business_line), 1)                    AS running_pct
FROM
(
    SELECT dictGet('risk.dict_book', 'business_line', book_id) AS business_line,
           dictGet('risk.dict_book', 'desk', book_id)          AS desk,
           risk_var(sumForEach(pnl_eur), 0.99)                 AS var_99
    FROM risk.book_vector
    WHERE as_of_date = '2026-12-03'
    GROUP BY business_line, desk
)
ORDER BY business_line, rank_in_line;
-- What to look for: the VaR of each desk is computed first, by the GROUP BY; the window functions
-- then compare the 40 result rows. The shares are shares of the sum of the desk VaRs, not of the
-- VaR of the line: VaR is not additive.


-- STEP 9 · (optional) Sensitivities: a delta ladder by tenor
--  The same table carries the delta of each trade. A ladder is a pivot on the tenor of the risk factor.
SELECT
    dictGet('risk.dict_book', 'desk', book_id) AS desk,
    round(sumIf(delta_eur, tenor IN ('1M', '3M', '6M')) / 1e6, 2)  AS up_to_6m,
    round(sumIf(delta_eur, tenor = '1Y') / 1e6, 2)                 AS t_1y,
    round(sumIf(delta_eur, tenor = '2Y') / 1e6, 2)                 AS t_2y,
    round(sumIf(delta_eur, tenor = '5Y') / 1e6, 2)                 AS t_5y,
    round(sumIf(delta_eur, tenor = '10Y') / 1e6, 2)                AS t_10y,
    round(sumIf(delta_eur, tenor = '30Y') / 1e6, 2)                AS t_30y,
    round(sum(delta_eur) / 1e6, 2)                                 AS total_m_eur
FROM
(
    SELECT book_id,
           dictGet('risk.dict_risk_factor', 'tenor', rf_id) AS tenor,
           delta * risk_fx(as_of_date, ccy, 'EUR')          AS delta_eur
    FROM risk.trade_pnl
    WHERE as_of_date = '2026-12-03'
      AND dictGet('risk.dict_book', 'business_line', book_id) = 'Rates'
)
GROUP BY desk
ORDER BY desk;
-- What to look for: this query never touches the vector column.


-- STEP 10 · Your turn
--  a) The 99% VaR of each desk of the London entity on 2026-12-02, largest first.
--  b) The three books with the largest 97.5% ES on 2026-12-03, with their desk.
--  c) The date of the worst scenario of the Equities business line on 2026-12-03, and its loss.
--  d) The VaR of the bank at 99% for the three as-of dates, in USD.
--  e) The three desks whose 99% VaR moved the most between 2026-12-02 and 2026-12-03.
--
--  Solutions:
--  a) SELECT dictGet('risk.dict_book', 'desk', book_id) AS desk,
--            round(risk_var(sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')), 0.99) / 1e6, 2) AS var_99_m
--     FROM risk.trade_pnl
--     WHERE as_of_date = '2026-12-02' AND dictGet('risk.dict_book', 'legal_entity', book_id) = 'Atlas CIB London'
--     GROUP BY desk ORDER BY var_99_m DESC;
--  b) SELECT dictGet('risk.dict_book', 'book', book_id) AS book, dictGet('risk.dict_book', 'desk', book_id) AS desk,
--            round(risk_es(sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')), 0.975) / 1e6, 2) AS es_m
--     FROM risk.trade_pnl WHERE as_of_date = '2026-12-03' GROUP BY book_id ORDER BY es_m DESC LIMIT 3;
--  c) WITH (SELECT sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')) FROM risk.trade_pnl
--           WHERE as_of_date = '2026-12-03' AND dictGet('risk.dict_book', 'business_line', book_id) = 'Equities') AS v
--     SELECT dictGet('risk.dict_scenario', 'scenario_date', toUInt16(indexOf(v, arrayMin(v)) + risk_off('2026-12-03'))) AS worst_date,
--            round(arrayMin(v) / 1e6, 2) AS pnl_m_eur;
--  d) SELECT as_of_date, round(risk_var(sumForEach(risk_convert(pnl, as_of_date, ccy, 'USD')), 0.99) / 1e6, 2) AS var_99_m_usd
--     FROM risk.trade_pnl GROUP BY as_of_date ORDER BY as_of_date;
--  e) SELECT desk, round(var_99 / 1e6, 2) AS var_99_m,
--            round((var_99 - lagInFrame(var_99) OVER (PARTITION BY desk ORDER BY as_of_date)) / 1e6, 2) AS change_m
--     FROM (SELECT dictGet('risk.dict_book', 'desk', book_id) AS desk, as_of_date, risk_var(sumForEach(pnl_eur), 0.99) AS var_99
--           FROM risk.book_vector WHERE as_of_date IN ('2026-12-02', '2026-12-03') GROUP BY desk, as_of_date)
--     ORDER BY as_of_date DESC, abs(change_m) DESC LIMIT 3;


-- CHECKPOINT 3/6
--  The components add up to the bank VaR, and the bank VaR is below the sum of the desk VaRs.
WITH
    (SELECT sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')) FROM risk.trade_pnl WHERE as_of_date = '2026-12-03') AS bank_v
SELECT
    abs(sum(component) - risk_var(bank_v, 0.99)) < 1 ? 'OK' : 'KO'   AS components_add_up,
    risk_var(bank_v, 0.99) < sum(desk_var) ? 'OK' : 'KO'             AS diversification,
    risk_es(bank_v, 0.975) > 0 ? 'OK' : 'KO'                         AS es_positive
FROM
(
    SELECT -sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR'))[risk_var_scenario(bank_v, 0.99)] AS component,
           risk_var(sumForEach(risk_convert(pnl, as_of_date, ccy, 'EUR')), 0.99) AS desk_var
    FROM risk.trade_pnl
    WHERE as_of_date = '2026-12-03'
    GROUP BY dictGet('risk.dict_book', 'desk', book_id)
);

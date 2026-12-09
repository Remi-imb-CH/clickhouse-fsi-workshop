-- =====================================================================
--  MARKET RISK ON CLICKHOUSE · 3/6 · VaR and ES at any level, in SQL
-- =====================================================================
--  Run query by query. About 20 minutes. Step 9 is optional.
--
--  The KPIs of 1/6 came from gold. This file goes back to silver, the position level, to show
--  that ANY level can be asked on the fly. A VaR at a given level is always two steps:
--      1. GROUP BY the levels of the view, sumForEach(pnl_vector)  -> one summed vector per cell
--      2. risk_var(vector, 0.99)                                   -> one number per cell
--  VaR is not additive, so step 2 always comes AFTER step 1. Everything in this file is a
--  variation on these two steps. Scope: the 100,000 positions per date loaded in 1/6.


-- STEP 1 · The bank: one vector, two numbers
SELECT
    count()                                                         AS positions,
    round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2)          AS var_99_m_usd,
    round(risk_es(sumForEach(pnl_vector), 0.975) / 1e6, 2)          AS es_975_m_usd
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-02';
-- What to look for: 100,000 vectors of 250 values are summed, then sorted once.
-- VaR 99% is the 3rd worst of 250 scenarios, ES 97.5% the mean of the 6 worst.


-- STEP 2 · Any level of the hierarchy, with sub-totals
SELECT
    legal_entity,
    business_line,
    count()                                                         AS positions,
    round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2)          AS var_99_m_usd,
    round(risk_es(sumForEach(pnl_vector), 0.975) / 1e6, 2)          AS es_975_m_usd
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-02'
GROUP BY legal_entity, business_line WITH ROLLUP
ORDER BY legal_entity, business_line;
-- What to look for: the rows with an empty business line are the sub-totals of a legal entity,
-- the first row is the bank. Each sub-total is computed from its own summed vector: it is
-- lower than the sum of the rows below it.

--  The diversification benefit, measured: sum of the 20 desk VaRs against the VaR of the bank.
SELECT
    round(sum(desk_var) / 1e6, 2)                                           AS sum_of_desk_vars_m,
    round(risk_var(sumForEach(desk_vector), 0.99) / 1e6, 2)                 AS bank_var_m,
    round(100 * (1 - risk_var(sumForEach(desk_vector), 0.99) / sum(desk_var)), 1) AS diversification_pct
FROM
(
    SELECT desk, sumForEach(pnl_vector) AS desk_vector, risk_var(desk_vector, 0.99) AS desk_var
    FROM cib_risk.market_risk_positions
    WHERE as_of_date = '2026-12-02'
    GROUP BY desk
);


-- STEP 3 · Slice and dice on any attribute
--  Any column can be a level: nothing was declared in advance.
SELECT risk_factor_class, count() AS positions, uniqExact(business_line) AS business_lines,
       round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2) AS var_99_m_usd
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-02'
GROUP BY risk_factor_class
ORDER BY var_99_m_usd DESC;

SELECT instrument, currency, count() AS positions, round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 3) AS var_99_m_usd
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-02' AND business_line = 'Rates'
GROUP BY instrument, currency
ORDER BY var_99_m_usd DESC
LIMIT 10;

--  The 10 counterparties with the largest standalone VaR, out of 5,000:
SELECT counterparty_id, count() AS positions, round(sum(notional_usd) / 1e9, 2) AS notional_bn_usd,
       round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 3) AS var_99_m_usd
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-02'
GROUP BY counterparty_id
ORDER BY var_99_m_usd DESC
LIMIT 10;
-- What to look for: the risk class cuts across the business lines (one position in five carries
-- a risk class other than the main one of its desk).


-- STEP 4 · Incremental VaR: what does each business line add to the bank?
--  VaR(bank) - VaR(bank without the line): arithmetic on two vectors.
WITH
    (SELECT sumForEach(pnl_vector) FROM cib_risk.market_risk_positions WHERE as_of_date = '2026-12-02') AS bank_v
SELECT
    business_line,
    round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2)                                                           AS standalone_var_m,
    round((risk_var(bank_v, 0.99) - risk_var(arrayMap((b, x) -> b - x, bank_v, sumForEach(pnl_vector)), 0.99)) / 1e6, 2) AS incremental_var_m
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-02'
GROUP BY business_line
ORDER BY incremental_var_m DESC;


-- STEP 5 · Component VaR: an additive breakdown
--  The PnL of each business line in the scenario that gives the VaR of the bank.
WITH
    (SELECT sumForEach(pnl_vector) FROM cib_risk.market_risk_positions WHERE as_of_date = '2026-12-02') AS bank_v,
    risk_var_scenario(bank_v, 0.99) AS s
SELECT
    business_line,
    s                                                                                              AS var_scenario,
    risk_scenario_date(s + risk_off('2026-12-02'))                                                 AS scenario_date,
    round(-sumForEach(pnl_vector)[s] / 1e6, 2)                                                     AS component_var_m
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-02'
GROUP BY business_line WITH TOTALS
ORDER BY component_var_m DESC;
-- What to look for: the components add up to the VaR of the bank (the totals row).


-- STEP 6 · Open the vector: the worst scenarios of the bank
--  ARRAY JOIN turns the vector into rows: one row per scenario.
SELECT
    scenario,
    risk_scenario_date(scenario + risk_off('2026-12-02'))  AS scenario_date,
    risk_is_stress(scenario + risk_off('2026-12-02'))      AS stress_week,
    round(pnl / 1e6, 2)                                                                              AS bank_pnl_m_usd
FROM
(
    SELECT sumForEach(pnl_vector) AS v
    FROM cib_risk.market_risk_positions
    WHERE as_of_date = '2026-12-02'
)
ARRAY JOIN v AS pnl, arrayEnumerate(v) AS scenario
ORDER BY pnl
LIMIT 8;

--  The same scenarios, pivoted by business line:
SELECT
    scenario,
    risk_scenario_date(scenario + risk_off('2026-12-02'))  AS scenario_date,
    round(sum(pnl) / 1e6, 2)                                           AS bank,
    round(sumIf(pnl, business_line = 'Equities') / 1e6, 2)             AS equities,
    round(sumIf(pnl, business_line = 'Rates') / 1e6, 2)                AS rates,
    round(sumIf(pnl, business_line = 'FX & Commodities') / 1e6, 2)     AS fx_commodities,
    round(sumIf(pnl, business_line = 'Credit') / 1e6, 2)               AS credit
FROM
(
    SELECT business_line, sumForEach(pnl_vector) AS v
    FROM cib_risk.market_risk_positions
    WHERE as_of_date = '2026-12-02'
    GROUP BY business_line
)
ARRAY JOIN v AS pnl, arrayEnumerate(v) AS scenario
GROUP BY scenario
ORDER BY bank
LIMIT 5;


-- STEP 7 · Drill down to the trades
--  The positions of one book that lose the most in the scenario that gives the VaR of the book.
WITH
    (SELECT risk_var_scenario(sumForEach(pnl_vector), 0.99) FROM cib_risk.market_risk_positions
      WHERE as_of_date = '2026-12-02' AND book = 'Cash Equities Paris') AS s
SELECT p.trade_id, p.instrument, p.counterparty_id, p.currency,
       f.name                  AS risk_factor,
       round(p.delta_usd)      AS delta_usd,
       round(p.pnl_vector[s])  AS pnl_in_var_scenario_usd
FROM cib_risk.market_risk_positions AS p
INNER JOIN cib_risk.risk_factor AS f ON f.risk_factor_id = p.risk_factor_id
WHERE p.as_of_date = '2026-12-02' AND p.book = 'Cash Equities Paris'
ORDER BY pnl_in_var_scenario_usd
LIMIT 10;
-- What to look for: the name of the risk factor comes from a join with the small catalogue table.


-- STEP 8 · Across dates and across desks: window functions
--  A window function reads the other rows of the result without collapsing them.
--  a) Day-over-day. lagInFrame gives the value of the previous as-of date of the same business line.
SELECT
    business_line,
    as_of_date,
    round(var_99 / 1e6, 3)                                                                              AS var_99_m,
    round((var_99 - lagInFrame(var_99) OVER (PARTITION BY business_line ORDER BY as_of_date)) / 1e3, 1) AS change_k_usd
FROM
(
    SELECT business_line, as_of_date, risk_var(sumForEach(pnl_vector), 0.99) AS var_99
    FROM cib_risk.market_risk_positions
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
    SELECT business_line, desk, risk_var(sumForEach(pnl_vector), 0.99) AS var_99
    FROM cib_risk.book_risk
    WHERE as_of_date = '2026-12-02'
    GROUP BY business_line, desk
)
ORDER BY business_line, rank_in_line;
-- What to look for: the VaR of each desk is computed first, by the GROUP BY; the window functions
-- then compare the 20 result rows. The shares are shares of the sum of the desk VaRs, not of the
-- VaR of the line: VaR is not additive.


-- STEP 9 · (optional) Sensitivities: delta, vega and curvature by risk class
--  The scalar measures are additive: plain sums. These are the inputs of sensitivity-based
--  measures such as the FRTB standardised approach (risk weights and correlations come on top).
SELECT
    risk_factor_class,
    count()                                    AS positions,
    round(sum(delta_usd) / 1e6, 2)             AS net_delta_m_usd,
    round(sum(abs(delta_usd)) / 1e6, 1)        AS gross_delta_m_usd,
    round(sum(vega_usd) / 1e6, 2)              AS net_vega_m_usd,
    round(sum(curvature_usd) / 1e6, 2)         AS net_curvature_m_usd
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-02'
GROUP BY risk_factor_class WITH TOTALS
ORDER BY gross_delta_m_usd DESC;

--  A delta ladder by tenor for the Rates business line: a pivot on the tenor of the risk factor.
SELECT
    desk,
    round(sumIf(delta_usd, tenor IN ('1M', '3M', '6M')) / 1e3)  AS up_to_6m,
    round(sumIf(delta_usd, tenor = '1Y') / 1e3)                 AS t_1y,
    round(sumIf(delta_usd, tenor = '2Y') / 1e3)                 AS t_2y,
    round(sumIf(delta_usd, tenor = '5Y') / 1e3)                 AS t_5y,
    round(sumIf(delta_usd, tenor = '10Y') / 1e3)                AS t_10y,
    round(sumIf(delta_usd, tenor = '30Y') / 1e3)                AS t_30y,
    round(sum(delta_usd) / 1e3)                                 AS total_k_usd
FROM
(
    SELECT p.desk AS desk, p.delta_usd AS delta_usd, f.tenor AS tenor
    FROM cib_risk.market_risk_positions AS p
    INNER JOIN cib_risk.risk_factor AS f ON f.risk_factor_id = p.risk_factor_id
    WHERE p.as_of_date = '2026-12-02' AND p.business_line = 'Rates' AND p.risk_factor_class = 'GIRR'
)
GROUP BY desk
ORDER BY desk;
-- What to look for: these queries never touch the vector column.


-- STEP 10 · Your turn
--  a) The 99% VaR of each desk of the legal entity 'Atlas CIB UK Ltd' on 2026-12-01, largest first.
--  b) The three books with the largest 97.5% ES on 2026-12-02.
--  c) The date of the worst scenario of the Equities business line on 2026-12-02, and its loss.
--  d) The three desks whose 99% VaR moved the most between 2026-12-01 and 2026-12-02.
--
--  Solutions:
--  a) SELECT desk, round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2) AS var_99_m
--     FROM cib_risk.market_risk_positions
--     WHERE as_of_date = '2026-12-01' AND legal_entity = 'Atlas CIB UK Ltd'
--     GROUP BY desk ORDER BY var_99_m DESC;
--  b) SELECT book, round(risk_es(sumForEach(pnl_vector), 0.975) / 1e6, 2) AS es_m
--     FROM cib_risk.market_risk_positions WHERE as_of_date = '2026-12-02' GROUP BY book ORDER BY es_m DESC LIMIT 3;
--  c) WITH (SELECT sumForEach(pnl_vector) FROM cib_risk.market_risk_positions
--           WHERE as_of_date = '2026-12-02' AND business_line = 'Equities') AS v
--     SELECT risk_scenario_date(indexOf(v, arrayMin(v)) + risk_off('2026-12-02')) AS worst_date,
--            round(arrayMin(v) / 1e6, 2) AS pnl_m_usd;
--  d) SELECT desk, round(var_99 / 1e6, 3) AS var_99_m,
--            round((var_99 - lagInFrame(var_99) OVER (PARTITION BY desk ORDER BY as_of_date)) / 1e3, 1) AS change_k_usd
--     FROM (SELECT desk, as_of_date, risk_var(sumForEach(pnl_vector), 0.99) AS var_99
--           FROM cib_risk.book_risk WHERE as_of_date IN ('2026-12-01', '2026-12-02') GROUP BY desk, as_of_date)
--     ORDER BY as_of_date DESC, abs(change_k_usd) DESC LIMIT 3;


-- CHECKPOINT 3/6
--  The components add up to the bank VaR, and the bank VaR is below the sum of the desk VaRs.
WITH
    (SELECT sumForEach(pnl_vector) FROM cib_risk.market_risk_positions WHERE as_of_date = '2026-12-02') AS bank_v
SELECT
    abs(sum(component) - risk_var(bank_v, 0.99)) < 1 ? 'OK' : 'KO'   AS components_add_up,
    risk_var(bank_v, 0.99) < sum(desk_var) ? 'OK' : 'KO'             AS diversification,
    risk_es(bank_v, 0.975) > 0 ? 'OK' : 'KO'                         AS es_positive
FROM
(
    SELECT -sumForEach(pnl_vector)[risk_var_scenario(bank_v, 0.99)] AS component,
           risk_var(sumForEach(pnl_vector), 0.99) AS desk_var
    FROM cib_risk.market_risk_positions
    WHERE as_of_date = '2026-12-02'
    GROUP BY desk
);

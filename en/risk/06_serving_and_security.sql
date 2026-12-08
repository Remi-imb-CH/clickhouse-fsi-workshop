-- =====================================================================
--  MARKET RISK ON CLICKHOUSE · 6/6 · Serving: a semantic layer, limits, entitlements
-- =====================================================================
--  Run query by query. About 10 minutes. 07_agent.md is the optional follow-up.
--
--  Clients should not have to know how a measure is computed. The contract is a small set of
--  views and functions: clients call them, and the definition of a measure lives in one place.


-- STEP 1 · VaR limits per desk
CREATE OR REPLACE TABLE risk.var_limit
(
    desk           String   COMMENT 'Trading desk',
    limit_eur      Float64  COMMENT '99% 1-day VaR limit of the desk, in EUR',
    valid_from     Date     COMMENT 'First as-of date the limit applies to'
)
ENGINE = MergeTree ORDER BY (desk, valid_from)
COMMENT 'VaR limits per desk. A new row each time a limit is revised: valid_from is the first as-of date it applies to.';

--  Two versions of the limits, some tight and some loose, rounded to 50,000 EUR: a first set
--  valid from 2026-12-01, then a revision valid from 2026-12-04, when the scope grew.
INSERT INTO risk.var_limit
SELECT desk, round(v * (0.92 + 0.45 * risk_unif(cityHash64(desk))) / 5e4) * 5e4, as_of_date
FROM
(
    SELECT dictGet('risk.dict_book', 'desk', book_id) AS desk, as_of_date, risk_var(sumForEach(pnl_eur), 0.99) AS v
    FROM risk.book_vector
    WHERE as_of_date IN ('2026-12-01', '2026-12-04')
    GROUP BY desk, as_of_date
);

--  The dictionary serves the limit currently in force: the latest version of each desk.
CREATE OR REPLACE DICTIONARY risk.dict_var_limit
(
    desk String, limit_eur Float64
)
PRIMARY KEY desk
SOURCE(CLICKHOUSE(QUERY 'SELECT desk, argMax(limit_eur, valid_from) AS limit_eur FROM risk.var_limit GROUP BY desk'))
LAYOUT(COMPLEX_KEY_HASHED()) LIFETIME(MIN 60 MAX 120);


-- STEP 2 · A parameterized view: the desk report
--  The as-of date and the confidence level are parameters of the view.
CREATE OR REPLACE VIEW risk.desk_report AS
SELECT
    dictGet('risk.dict_book', 'legal_entity', book_id)   AS legal_entity,
    dictGet('risk.dict_book', 'business_line', book_id)  AS business_line,
    dictGet('risk.dict_book', 'desk', book_id)           AS desk,
    sum(trades)                                          AS trades,
    round(risk_var(sumForEach(pnl_eur), {confidence:Float64}))  AS var_eur,
    round(risk_es(sumForEach(pnl_eur), 0.975))           AS es_975_eur,
    dictGet('risk.dict_var_limit', 'limit_eur', tuple(desk))    AS limit_eur,
    round(100 * var_eur / limit_eur, 1)                  AS limit_used_pct
FROM risk.book_vector
WHERE as_of_date = {as_of:Date}
GROUP BY legal_entity, business_line, desk;

--  The desks closest to their limit, right now. The intraday feed is still running:
--  run it twice and the figures move.
SELECT desk, trades, round(var_eur / 1e6, 2) AS var_99_m, round(limit_eur / 1e6, 2) AS limit_m, limit_used_pct,
       if(limit_used_pct >= 100, 'BREACH', if(limit_used_pct >= 90, 'WARNING', 'ok')) AS status
FROM risk.desk_report(as_of = '2026-12-04', confidence = 0.99)
ORDER BY limit_used_pct DESC
LIMIT 10;

--  The same view at another confidence level and another date:
SELECT business_line, round(sum(var_eur) / 1e6, 2) AS sum_of_desk_var_95_m
FROM risk.desk_report(as_of = '2026-12-03', confidence = 0.95)
GROUP BY business_line
ORDER BY business_line;


-- STEP 3 · ASOF JOIN: the limit in force on each as-of date
--  A limit has no row for every date, only one per revision. ASOF JOIN matches each desk and
--  as-of date with the closest limit at or before that date.
SELECT
    v.as_of_date,
    v.desk,
    round(v.var_99 / 1e6, 2)            AS var_99_m,
    round(l.limit_eur / 1e6, 2)         AS limit_m,
    l.valid_from                        AS limit_valid_from,
    round(100 * v.var_99 / l.limit_eur) AS limit_used_pct
FROM
(
    SELECT as_of_date, dictGet('risk.dict_book', 'desk', book_id) AS desk, risk_var(sumForEach(pnl_eur), 0.99) AS var_99
    FROM risk.book_vector
    GROUP BY as_of_date, desk
) AS v
ASOF LEFT JOIN risk.var_limit AS l ON l.desk = v.desk AND l.valid_from <= v.as_of_date
WHERE v.desk IN ('EUR Swaps Paris', 'Energy London')
ORDER BY v.desk, v.as_of_date;
-- What to look for: the first three dates use the limit of 2026-12-01, the last one the revision
-- of 2026-12-04. The equality (desk) comes first, the inequality (valid_from <= as_of_date) picks
-- the row. The same join aligns trades with the last FX fixing or the last market data snapshot.


-- STEP 4 · Entitlements: row policies
--  A user of the London entity must only see the London books. The rule is attached to the
--  tables, so it applies to every query, every view and every tool.
--  (Creating roles needs an administrator. On a service where you cannot, read this step.)
CREATE ROLE IF NOT EXISTS risk_london;
GRANT SELECT ON risk.* TO risk_london;
GRANT dictGet ON risk.* TO risk_london;

CREATE ROW POLICY IF NOT EXISTS london_trades ON risk.trade_pnl
    USING dictGet('risk.dict_book', 'legal_entity', book_id) = 'Atlas CIB London' TO risk_london;
CREATE ROW POLICY IF NOT EXISTS london_books ON risk.book_pnl
    USING dictGet('risk.dict_book', 'legal_entity', book_id) = 'Atlas CIB London' TO risk_london;

SELECT name, short_name, table, select_filter, apply_to_list
FROM system.row_policies
WHERE database = 'risk';
-- What to look for: two policies. A user with the role risk_london who asks for the bank VaR gets
-- the VaR of the London entity: the filter is applied before the vectors are summed.
-- Other users are not affected only if they have a policy of their own: once a table has a row
-- policy, a user without any matching policy sees no rows. Add a policy USING 1 for the other roles.


-- STEP 5 · What the agent will read: the comments
SELECT name AS table_name, comment
FROM system.tables
WHERE database = 'risk' AND name IN ('trade_pnl', 'book_pnl', 'book', 'scenario', 'adjustment', 'whatif', 'var_limit')
ORDER BY name;

SELECT name AS column_name, type, comment
FROM system.columns
WHERE database = 'risk' AND table = 'book_pnl'
ORDER BY position;


-- STEP 6 · Your turn
--  a) Which business line has the most desks above 90% of their limit on 2026-12-04?
--  b) Raise the limit of the most breached desk by 20%, reload the dictionary, and run the
--     report again: is the desk still in breach?
--
--  Solutions:
--  a) SELECT business_line, countIf(limit_used_pct >= 90) AS desks_above_90
--     FROM risk.desk_report(as_of = '2026-12-04', confidence = 0.99) GROUP BY business_line ORDER BY desks_above_90 DESC;
--  b) ALTER TABLE risk.var_limit UPDATE limit_eur = limit_eur * 1.2 WHERE desk = 'EM FX Paris' AND valid_from = '2026-12-04';
--     SYSTEM RELOAD DICTIONARY risk.dict_var_limit;


-- CHECKPOINT 6/6
SELECT
    (SELECT count() FROM risk.var_limit) = 80 ? 'OK' : 'KO'                                                AS limits_80,
    (SELECT count() FROM risk.desk_report(as_of = '2026-12-04', confidence = 0.99)) = 40 ? 'OK' : 'KO'      AS desk_report_40,
    (SELECT countIf(limit_used_pct >= 100) > 0 FROM risk.desk_report(as_of = '2026-12-04', confidence = 0.99)) ? 'OK' : 'KO' AS some_breaches;

--  When you are done with the workshop:
--  SYSTEM STOP VIEW risk.intraday_feed;
--  SYSTEM STOP VIEW risk.kpi_snapshot;

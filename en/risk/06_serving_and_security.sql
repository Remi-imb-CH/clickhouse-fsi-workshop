-- =====================================================================
--  MARKET RISK ON CLICKHOUSE · 6/6 · Serving: a semantic layer, limits, entitlements
-- =====================================================================
--  Run query by query. About 10 minutes. 07_agent.md is the optional follow-up.
--
--  Clients should not have to know how a measure is computed. The contract is a small set of
--  views: clients call them, and the definition of a measure lives in one place.


-- STEP 1 · VaR limits per desk, with their history
CREATE OR REPLACE TABLE cib_risk.var_limit
(
    desk           LowCardinality(String)  COMMENT 'Trading desk',
    limit_usd      Float64                 COMMENT '99% 1-day VaR limit of the desk, in USD',
    valid_from     Date                    COMMENT 'First as-of date the limit applies to'
)
ENGINE = MergeTree ORDER BY (desk, valid_from)
COMMENT 'VaR limits per desk. A new row each time a limit is revised: valid_from is the first as-of date it applies to.';

--  Two versions: limits set on 2026-11-30, some tight and some loose, rounded to 100,000 USD;
--  then a limit review that cuts every limit by 10% from 2026-12-03.
INSERT INTO cib_risk.var_limit
SELECT desk, round(v * (0.95 + 0.45 * risk_unif(cityHash64(desk))) * cut / 1e5) * 1e5, valid_from
FROM
(
    SELECT desk, risk_var(sumForEach(pnl_vector), 0.99) AS v
    FROM cib_risk.book_risk
    WHERE as_of_date = '2026-12-01'
    GROUP BY desk
) AS d
CROSS JOIN (SELECT arrayJoin([(toDate('2026-11-30'), 1.), (toDate('2026-12-03'), 0.9)]) AS r, r.1 AS valid_from, r.2 AS cut) AS versions;


-- STEP 2 · A view as the contract: the desk report
--  One row per as-of date and desk, with the measures and the limit. Clients filter on the date.
CREATE OR REPLACE VIEW cib_risk.desk_report AS
SELECT
    v.as_of_date                                    AS as_of_date,
    v.business_line                                 AS business_line,
    v.desk                                          AS desk,
    v.trades                                        AS trades,
    v.notional_usd                                  AS notional_usd,
    v.delta_usd                                     AS delta_usd,
    v.var_99_usd                                    AS var_99_usd,
    v.es_975_usd                                    AS es_975_usd,
    l.limit_usd                                     AS limit_usd,
    round(100 * v.var_99_usd / l.limit_usd, 1)      AS limit_used_pct
FROM
(
    SELECT as_of_date, business_line, desk,
           sum(trades)                                    AS trades,
           round(sum(notional_usd))                       AS notional_usd,
           round(sum(delta_usd))                          AS delta_usd,
           round(risk_var(sumForEach(pnl_vector), 0.99))  AS var_99_usd,
           round(risk_es(sumForEach(pnl_vector), 0.975))  AS es_975_usd
    FROM cib_risk.book_risk
    GROUP BY as_of_date, business_line, desk
) AS v
--  the limit currently in force: the latest version of each desk
INNER JOIN (SELECT desk, argMax(limit_usd, valid_from) AS limit_usd FROM cib_risk.var_limit GROUP BY desk) AS l ON l.desk = v.desk;

--  The desks closest to their limit, right now. The intraday feed is still running:
--  run it twice and the figures move.
SELECT desk, trades, round(var_99_usd / 1e6, 2) AS var_99_m, round(limit_usd / 1e6, 2) AS limit_m, limit_used_pct,
       if(limit_used_pct >= 100, 'BREACH', if(limit_used_pct >= 90, 'WARNING', 'ok')) AS status
FROM cib_risk.desk_report
WHERE as_of_date = '2026-12-04'
ORDER BY limit_used_pct DESC
LIMIT 10;

--  The same view for another date, rolled up by business line:
SELECT business_line, sum(trades) AS trades, round(sum(delta_usd) / 1e6, 2) AS net_delta_m_usd, countIf(limit_used_pct >= 100) AS desks_in_breach
FROM cib_risk.desk_report
WHERE as_of_date = '2026-12-03'
GROUP BY business_line
ORDER BY business_line;
-- What to look for: the filter on the date is pushed into the view: only that date is read.


-- STEP 3 · ASOF JOIN: the limit in force on each as-of date
--  A limit has no row for every date, only one per revision. ASOF JOIN matches each desk and
--  as-of date with the closest limit at or before that date.
SELECT
    v.as_of_date,
    v.desk,
    round(v.var_99 / 1e6, 2)            AS var_99_m,
    round(l.limit_usd / 1e6, 2)         AS limit_m,
    l.valid_from                        AS limit_valid_from,
    round(100 * v.var_99 / l.limit_usd) AS limit_used_pct
FROM
(
    SELECT as_of_date, desk, risk_var(sumForEach(pnl_vector), 0.99) AS var_99
    FROM cib_risk.book_risk
    GROUP BY as_of_date, desk
) AS v
ASOF LEFT JOIN cib_risk.var_limit AS l ON l.desk = v.desk AND l.valid_from <= v.as_of_date
WHERE v.desk IN ('Cash Equities', 'G10 FX')
ORDER BY v.desk, v.as_of_date;
-- What to look for: the first three dates use the limit of 2026-11-30, the last two the revision
-- of 2026-12-03. The equality (desk) comes first, the inequality (valid_from <= as_of_date) picks
-- the row. The same join aligns trades with the last FX fixing or the last market data snapshot.


-- STEP 4 · Entitlements: row policies
--  A user of the UK entity must only see the UK books. The rule is attached to the tables, so
--  it applies to every query, every view and every tool.
--  (Creating roles needs an administrator. On a service where you cannot, read this step.)
CREATE ROLE IF NOT EXISTS risk_uk;
GRANT SELECT ON cib_risk.* TO risk_uk;

CREATE ROW POLICY IF NOT EXISTS uk_positions ON cib_risk.market_risk_positions
    USING legal_entity = 'Atlas CIB UK Ltd' TO risk_uk;
CREATE ROW POLICY IF NOT EXISTS uk_books ON cib_risk.book_risk_agg
    USING legal_entity = 'Atlas CIB UK Ltd' TO risk_uk;

SELECT name, short_name, table, select_filter, apply_to_list
FROM system.row_policies
WHERE database = 'cib_risk';
-- What to look for: two policies. A user with the role risk_uk who asks for the bank VaR gets
-- the VaR of the UK entity: the filter is applied before the vectors are summed.
-- Once a table has a row policy, a user without any matching policy sees no rows: add a policy
-- USING 1 for the other roles.


-- STEP 5 · What a SQL client or an agent will read: the comments
SELECT name AS table_name, comment
FROM system.tables
WHERE database = 'cib_risk' AND name IN ('market_risk_positions', 'book_risk_agg', 'book_ref', 'scenario', 'adjustment', 'whatif', 'var_limit')
ORDER BY name;

SELECT name AS column_name, type, comment
FROM system.columns
WHERE database = 'cib_risk' AND table = 'market_risk_positions'
ORDER BY position;


-- STEP 6 · Your turn
--  a) Which business line has the most desks above 90% of their limit on 2026-12-04?
--  b) Raise the limit of the most used desk by 20% from 2026-12-04 (a new version of its limit),
--     and run the report again: is the desk still above its limit?
--
--  Solutions:
--  a) SELECT business_line, countIf(limit_used_pct >= 90) AS desks_above_90
--     FROM cib_risk.desk_report WHERE as_of_date = '2026-12-04' GROUP BY business_line ORDER BY desks_above_90 DESC;
--  b) INSERT INTO cib_risk.var_limit
--     SELECT desk, limit_usd * 1.2, toDate('2026-12-04') FROM cib_risk.var_limit
--     WHERE desk = '<the desk>' AND valid_from = '2026-12-03';


-- CHECKPOINT 6/6
SELECT
    (SELECT count() FROM cib_risk.var_limit) >= 40 ? 'OK' : 'KO'                                                    AS limits_40,
    (SELECT count() FROM cib_risk.desk_report WHERE as_of_date = '2026-12-04') = 20 ? 'OK' : 'KO'                   AS desk_report_20,
    (SELECT countIf(limit_used_pct >= 90) > 0 FROM cib_risk.desk_report WHERE as_of_date = '2026-12-04') ? 'OK' : 'KO' AS some_desks_near_limit;

--  When you are done with the workshop:
--  SYSTEM STOP VIEW cib_risk.intraday_feed;
--  SYSTEM STOP VIEW cib_risk.kpi_snapshot;

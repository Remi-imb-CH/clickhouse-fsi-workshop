-- =====================================================================
--  RISQUE DE MARCHÉ SUR CLICKHOUSE · 6/6 · Exposition : une couche sémantique, des limites, des habilitations
-- =====================================================================
--  Exécuter requête par requête. Environ 10 minutes. 07_agent.md est la suite optionnelle.
--
--  Les clients n'ont pas à savoir comment une mesure est calculée. Le contrat est un petit ensemble de
--  vues : les clients les appellent, et la définition d'une mesure vit à un seul endroit.


-- ÉTAPE 1 · Des limites de VaR par desk, avec leur historique
CREATE OR REPLACE TABLE cib_risk.var_limit
(
    desk           LowCardinality(String)  COMMENT 'Trading desk',
    limit_usd      Float64                 COMMENT '99% 1-day VaR limit of the desk, in USD',
    valid_from     Date                    COMMENT 'First as-of date the limit applies to'
)
ENGINE = MergeTree ORDER BY (desk, valid_from)
COMMENT 'VaR limits per desk. A new row each time a limit is revised: valid_from is the first as-of date it applies to.';

--  Deux versions : des limites fixées au 2026-11-30, certaines serrées et d'autres larges, arrondies à 100 000 USD ;
--  puis une revue des limites qui les réduit toutes de 10 % à partir du 2026-12-03.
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


-- ÉTAPE 2 · Une vue comme contrat : le rapport par desk
--  Une ligne par date d'arrêté et par desk, avec les mesures et la limite. Les clients filtrent sur la date.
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
--  la limite en vigueur : la dernière version de chaque desk
INNER JOIN (SELECT desk, argMax(limit_usd, valid_from) AS limit_usd FROM cib_risk.var_limit GROUP BY desk) AS l ON l.desk = v.desk;

--  Les desks les plus proches de leur limite, maintenant. Le flux intraday tourne toujours :
--  lancer deux fois et les chiffres bougent.
SELECT desk, trades, round(var_99_usd / 1e6, 2) AS var_99_m, round(limit_usd / 1e6, 2) AS limit_m, limit_used_pct,
       if(limit_used_pct >= 100, 'BREACH', if(limit_used_pct >= 90, 'WARNING', 'ok')) AS status
FROM cib_risk.desk_report
WHERE as_of_date = '2026-12-04'
ORDER BY limit_used_pct DESC
LIMIT 10;

--  La même vue pour une autre date, regroupée par business line :
SELECT business_line, sum(trades) AS trades, round(sum(delta_usd) / 1e6, 2) AS net_delta_m_usd, countIf(limit_used_pct >= 100) AS desks_in_breach
FROM cib_risk.desk_report
WHERE as_of_date = '2026-12-03'
GROUP BY business_line
ORDER BY business_line;
-- À observer : le filtre sur la date est poussé dans la vue : seule cette date est lue.


-- ÉTAPE 3 · ASOF JOIN : la limite en vigueur à chaque date d'arrêté
--  Une limite n'a pas une ligne par date, seulement une par révision. ASOF JOIN associe chaque desk et
--  date d'arrêté à la limite la plus proche à cette date ou avant.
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
-- À observer : les trois premières dates utilisent la limite du 2026-11-30, les deux dernières la révision
-- du 2026-12-03. L'égalité (desk) vient d'abord, l'inégalité (valid_from <= as_of_date) choisit
-- la ligne. La même jointure aligne des trades sur le dernier fixing FX ou le dernier snapshot de marché.


-- ÉTAPE 4 · Habilitations : les row policies
--  Un utilisateur de l'entité UK ne doit voir que les books UK. La règle est attachée aux tables, donc
--  elle s'applique à toute requête, toute vue et tout outil.
--  (Créer des rôles demande un administrateur. Sur un service où ce n'est pas possible, lire cette étape.)
CREATE ROLE IF NOT EXISTS risk_uk;
GRANT SELECT ON cib_risk.* TO risk_uk;

CREATE ROW POLICY IF NOT EXISTS uk_positions ON cib_risk.market_risk_positions
    USING legal_entity = 'Atlas CIB UK Ltd' TO risk_uk;
CREATE ROW POLICY IF NOT EXISTS uk_books ON cib_risk.book_risk_agg
    USING legal_entity = 'Atlas CIB UK Ltd' TO risk_uk;

SELECT name, short_name, table, select_filter, apply_to_list
FROM system.row_policies
WHERE database = 'cib_risk';
-- À observer : deux policies. Un utilisateur avec le rôle risk_uk qui demande la VaR de la banque obtient
-- la VaR de l'entité UK : le filtre est appliqué avant la somme des vecteurs.
-- Dès qu'une table a une row policy, un utilisateur sans policy correspondante ne voit aucune ligne : ajouter
-- une policy USING 1 pour les autres rôles.


-- ÉTAPE 5 · Ce que lira un client SQL ou un agent : les commentaires
SELECT name AS table_name, comment
FROM system.tables
WHERE database = 'cib_risk' AND name IN ('market_risk_positions', 'book_risk_agg', 'book_ref', 'scenario', 'adjustment', 'whatif', 'var_limit')
ORDER BY name;

SELECT name AS column_name, type, comment
FROM system.columns
WHERE database = 'cib_risk' AND table = 'market_risk_positions'
ORDER BY position;


-- ÉTAPE 6 · À vous
--  a) Quelle business line a le plus de desks au-dessus de 90 % de leur limite au 2026-12-04 ?
--  b) Augmenter de 20 % la limite du desk le plus consommé à partir du 2026-12-04 (une nouvelle version de sa limite),
--     et relancer le rapport : le desk est-il toujours au-dessus de sa limite ?
--
--  Solutions :
--  a) SELECT business_line, countIf(limit_used_pct >= 90) AS desks_above_90
--     FROM cib_risk.desk_report WHERE as_of_date = '2026-12-04' GROUP BY business_line ORDER BY desks_above_90 DESC;
--  b) INSERT INTO cib_risk.var_limit
--     SELECT desk, limit_usd * 1.2, toDate('2026-12-04') FROM cib_risk.var_limit
--     WHERE desk = '<the desk>' AND valid_from = '2026-12-03';


-- POINT DE CONTRÔLE 6/6
SELECT
    (SELECT count() FROM cib_risk.var_limit) >= 40 ? 'OK' : 'KO'                                                    AS limits_40,
    (SELECT count() FROM cib_risk.desk_report WHERE as_of_date = '2026-12-04') = 20 ? 'OK' : 'KO'                   AS desk_report_20,
    (SELECT countIf(limit_used_pct >= 90) > 0 FROM cib_risk.desk_report WHERE as_of_date = '2026-12-04') ? 'OK' : 'KO' AS some_desks_near_limit;

--  Quand le workshop est terminé :
--  SYSTEM STOP VIEW cib_risk.intraday_feed;
--  SYSTEM STOP VIEW cib_risk.kpi_snapshot;

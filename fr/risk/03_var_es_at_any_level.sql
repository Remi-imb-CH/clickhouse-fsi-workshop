-- =====================================================================
--  RISQUE DE MARCHÉ SUR CLICKHOUSE · 3/6 · VaR et ES à tout niveau, en SQL
-- =====================================================================
--  Exécuter requête par requête. Environ 20 minutes. L'étape 9 est optionnelle.
--
--  Les KPIs de 1/6 venaient de gold. Ce fichier revient à silver, le niveau position, pour montrer
--  que N'IMPORTE QUEL niveau peut être demandé à la volée. Une VaR à un niveau donné, c'est toujours deux étapes :
--      1. GROUP BY sur les niveaux de la vue, sumForEach(pnl_vector) -> un vecteur sommé par cellule
--      2. risk_var(vecteur, 0.99)                                    -> un nombre par cellule
--  La VaR n'est pas additive, donc l'étape 2 vient toujours APRÈS l'étape 1. Tout ce fichier est une
--  variation sur ces deux étapes. Périmètre : les 100 000 positions par date chargées en 1/6.


-- ÉTAPE 1 · La banque : un vecteur, deux nombres
SELECT
    count()                                                         AS positions,
    round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2)          AS var_99_m_usd,
    round(risk_es(sumForEach(pnl_vector), 0.975) / 1e6, 2)          AS es_975_m_usd
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-02';
-- À observer : 100 000 vecteurs de 250 valeurs sont sommés, puis triés une fois.
-- La VaR 99 % est le 3e pire des 250 scénarios, l'ES 97,5 % la moyenne des 6 pires.


-- ÉTAPE 2 · Tout niveau de la hiérarchie, avec sous-totaux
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
-- À observer : les lignes sans business line sont les sous-totaux d'une entité légale,
-- la première ligne est la banque. Chaque sous-total est calculé sur son propre vecteur sommé : il est
-- inférieur à la somme des lignes en dessous.

--  Le bénéfice de diversification, mesuré : somme des 20 VaR de desk face à la VaR de la banque.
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


-- ÉTAPE 3 · Découper selon n'importe quel attribut
--  Toute colonne peut être un niveau : rien n'a été déclaré à l'avance.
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

--  Les 10 contreparties à la plus grande VaR isolée, sur 5 000 :
SELECT counterparty_id, count() AS positions, round(sum(notional_usd) / 1e9, 2) AS notional_bn_usd,
       round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 3) AS var_99_m_usd
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-02'
GROUP BY counterparty_id
ORDER BY var_99_m_usd DESC
LIMIT 10;
-- À observer : la classe de risque traverse les business lines (une position sur cinq porte
-- une classe de risque autre que la principale de son desk).


-- ÉTAPE 4 · VaR incrémentale : qu'ajoute chaque business line à la banque ?
--  VaR(banque) - VaR(banque sans la ligne) : de l'arithmétique sur deux vecteurs.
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


-- ÉTAPE 5 · VaR composante : une décomposition additive
--  Le PnL de chaque business line dans le scénario qui donne la VaR de la banque.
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
-- À observer : les composantes se somment à la VaR de la banque (la ligne des totaux).


-- ÉTAPE 6 · Ouvrir le vecteur : les pires scénarios de la banque
--  ARRAY JOIN transforme le vecteur en lignes : une ligne par scénario.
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

--  Les mêmes scénarios, pivotés par business line :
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


-- ÉTAPE 7 · Descendre jusqu'aux trades
--  Les positions d'un book qui perdent le plus dans le scénario qui donne la VaR du book.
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
-- À observer : le nom du facteur de risque vient d'une jointure avec la petite table de référence.


-- ÉTAPE 8 · Entre les dates et entre les desks : les window functions
--  Une window function lit les autres lignes du résultat sans les regrouper.
--  a) Jour sur jour. lagInFrame donne la valeur de la date d'arrêté précédente de la même business line.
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
-- À observer : trois jours sont comparés dans une requête. Le premier jour de chaque ligne n'a pas
-- de jour précédent : sa variation est la VaR elle-même.

--  b) Classement et concentration. Chaque desk dans sa business line : son rang, sa part dans les
--     VaR de desk de la ligne, et la part cumulée en partant du plus gros desk.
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
-- À observer : la VaR de chaque desk est d'abord calculée par le GROUP BY ; les window functions
-- comparent ensuite les 20 lignes du résultat. Les parts sont des parts de la somme des VaR de desk, pas de la
-- VaR de la ligne : la VaR n'est pas additive.


-- ÉTAPE 9 · (optionnel) Sensibilités : delta, vega et curvature par classe de risque
--  Les mesures scalaires sont additives : de simples sommes. Ce sont les entrées des mesures fondées
--  sur les sensibilités, comme l'approche standard FRTB (pondérations et corrélations viennent par-dessus).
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

--  Une échelle de delta par maturité pour la business line Rates : un pivot sur la maturité du facteur de risque.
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
-- À observer : ces requêtes ne touchent jamais la colonne vecteur.


-- ÉTAPE 10 · À vous
--  a) La VaR 99 % de chaque desk de l'entité légale 'Atlas CIB UK Ltd' au 2026-12-01, la plus grande d'abord.
--  b) Les trois books à la plus grande ES 97,5 % au 2026-12-02.
--  c) La date du pire scénario de la business line Equities au 2026-12-02, et sa perte.
--  d) Les trois desks dont la VaR 99 % a le plus bougé entre le 2026-12-01 et le 2026-12-02.
--
--  Solutions :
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


-- POINT DE CONTRÔLE 3/6
--  Les composantes se somment à la VaR de la banque, et celle-ci est inférieure à la somme des VaR de desk.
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

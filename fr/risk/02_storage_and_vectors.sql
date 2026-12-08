-- =====================================================================
--  RISQUE DE MARCHÉ SUR CLICKHOUSE · 2/6 · Silver de près : ce que coûtent les vecteurs, comment on les retrouve
-- =====================================================================
--  Exécuter requête par requête (Cmd/Ctrl + Entrée). Environ 5 minutes pour les étapes 1 à 4. Les étapes 5 et 6 sont optionnelles.
--
--  La table silver de 1/6 contient 300 000 positions. Ce fichier regarde comment elles sont stockées :
--  ce qu'elles coûtent sur disque, et comment on retrouve une date, un desk ou un book.


-- ÉTAPE 1 · Ce que contient silver
SELECT as_of_date, count() AS positions, sum(length(pnl_vector)) AS scenario_pnls,
       uniqExact(book) AS books, uniqExact(counterparty_id) AS counterparties, round(sum(notional_usd) / 1e9) AS notional_bn_usd
FROM cib_risk.market_risk_positions
GROUP BY as_of_date
ORDER BY as_of_date;


-- ÉTAPE 2 · Ce que coûtent les colonnes sur disque
SELECT
    name                                                                AS column,
    type,
    formatReadableSize(data_compressed_bytes)                           AS on_disk,
    formatReadableSize(data_uncompressed_bytes)                         AS raw,
    round(data_uncompressed_bytes / data_compressed_bytes, 1)           AS ratio
FROM system.columns
WHERE database = 'cib_risk' AND table = 'market_risk_positions'
ORDER BY data_compressed_bytes DESC;

SELECT round(sum(data_compressed_bytes) / (SELECT sum(length(pnl_vector)) FROM cib_risk.market_risk_positions), 2) AS bytes_per_scenario_pnl
FROM system.columns
WHERE database = 'cib_risk' AND table = 'market_risk_positions' AND name = 'pnl_vector';
-- À observer : la colonne vecteur pèse presque toute la table. Les PnL de scénario sont proches de
-- nombres aléatoires, donc se compressent peu : c'est Float32 au lieu de Float64 qui divise le coût par deux.
-- Les colonnes de hiérarchie ne coûtent presque rien : elles sont triées, et LowCardinality stocke chaque
-- nom une seule fois.


-- ÉTAPE 3 · Partitions : la date d'arrêté
SELECT partition, sum(rows) AS rows, count() AS parts, formatReadableSize(sum(bytes_on_disk)) AS on_disk
FROM system.parts
WHERE database = 'cib_risk' AND table = 'market_risk_positions' AND active
GROUP BY partition
ORDER BY partition;
-- À observer : une partition par date d'arrêté. Une date se charge, se remplace ou se supprime d'un
-- bloc, et une requête sur une date n'ouvre jamais les autres.


-- ÉTAPE 4 · La clé de tri : un book sur 100
--  La clé est la date d'arrêté, puis la hiérarchie : un filtre sur ses premiers niveaux lit une petite plage.
SELECT count() AS positions, round(sum(notional_usd) / 1e9, 2) AS notional_bn_usd
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-02' AND legal_entity = 'Atlas CIB UK Ltd' AND business_line = 'Rates'
  AND desk = 'G10 Swaps' AND book = 'G10 Swaps London';

EXPLAIN indexes = 1
SELECT count()
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-02' AND legal_entity = 'Atlas CIB UK Ltd' AND business_line = 'Rates'
  AND desk = 'G10 Swaps' AND book = 'G10 Swaps London';
-- À observer : sous "Indexes", le filtre de partition garde 1 partition sur 3, et la
-- clé primaire garde quelques granules sur le total.

--  Un filtre sur le desk seul ne commence pas à la première colonne de la clé. Il est servi quand même :
SELECT count() AS positions
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-02' AND desk = 'G10 Swaps';


-- ÉTAPE 5 · (optionnel) Les colonnes sont lues indépendamment
--  Cette requête n'ouvre jamais la colonne vecteur : elle lit deux petites colonnes.
SELECT instrument, count() AS positions, round(sum(abs(delta_usd)) / 1e6, 1) AS gross_delta_m_usd
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-02'
GROUP BY instrument
ORDER BY positions DESC
LIMIT 5;


-- ÉTAPE 6 · (optionnel) Un premier regard sur les vecteurs
--  Les fonctions de tableaux travaillent sur tout le vecteur d'une position.
SELECT
    trade_id, instrument, risk_factor_class,
    round(delta_usd)                                    AS delta_usd,
    length(pnl_vector)                                  AS scenarios,
    round(arrayMin(pnl_vector))                         AS worst_pnl,
    indexOf(pnl_vector, arrayMin(pnl_vector))           AS worst_scenario,
    dictGet('cib_risk.dict_scenario', 'scenario_date', toUInt16(worst_scenario + risk_off(as_of_date))) AS worst_date,
    round(risk_var(pnl_vector, 0.99))                   AS var_99_usd
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-02' AND book = 'G10 Swaps London'
ORDER BY var_99_usd DESC
LIMIT 5;


-- ÉTAPE 7 · À vous
--  a) Combien d'octets coûte une position sur disque, toutes colonnes comprises ?
--  b) Quelle entité légale porte le plus gros notionnel au 2026-12-02 ?
--
--  Solutions :
--  a) SELECT round(sum(bytes_on_disk) / sum(rows)) AS bytes_per_position
--     FROM system.parts WHERE database = 'cib_risk' AND table = 'market_risk_positions' AND active;
--  b) SELECT legal_entity, round(sum(notional_usd) / 1e9) AS notional_bn_usd
--     FROM cib_risk.market_risk_positions WHERE as_of_date = '2026-12-02' GROUP BY legal_entity ORDER BY notional_bn_usd DESC;


-- POINT DE CONTRÔLE 2/6
SELECT
    (SELECT count() FROM cib_risk.market_risk_positions) >= 300000 ? 'OK' : 'KO'                                             AS positions_300k,
    (SELECT uniqExact(partition) FROM system.parts WHERE database = 'cib_risk' AND table = 'market_risk_positions' AND active) >= 3 ? 'OK' : 'KO' AS partitions_3,
    (SELECT min(length(pnl_vector)) = 250 AND max(length(pnl_vector)) = 250 FROM cib_risk.market_risk_positions) ? 'OK' : 'KO' AS vectors_250;

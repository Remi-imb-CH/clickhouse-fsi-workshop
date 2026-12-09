-- =====================================================================
--  RISQUE DE MARCHÉ SUR CLICKHOUSE · 4/6 · Volume : 5 millions de positions, 1,25 milliard de PnL de scénario
-- =====================================================================
--  Exécuter requête par requête. Environ 15 minutes. L'étape 4 est optionnelle.
--
--  Jusqu'ici : 100 000 positions par date sur trois dates. Ici on charge le périmètre complet : 1 million
--  de positions par date sur cinq dates ouvrées, 5 millions de lignes. Puis les mêmes questions sont posées
--  depuis silver (toutes les positions) et depuis gold (les vecteurs sommés). Chaque comparaison est marquée
--  avec log_comment ; la dernière étape lit le query log et affiche les durées et les lignes lues.


-- ÉTAPE 1 · Le périmètre complet : 5 dates x 1 million de positions
--  À cette taille le moteur livre les données en colonnes (le chemin bulk), directement dans silver.
--  Gold suit par la même vue matérialisée. Un INSERT par date d'arrêté : les lancer l'un
--  après l'autre, chacun prend bien moins d'une minute. Au total 4,7 millions de lignes et 1,2 milliard
--  de PnL de scénario sont calculés, triés, compressés et écrits (les 100 000 premiers trades des
--  trois premières dates sont déjà là).
--  max_block_size limite la mémoire du générateur : il construit 8 192 vecteurs à la fois.
--  Pour aller à 100 millions de lignes et plus : ajouter des dates, ou augmenter le nombre de trades par date.
--  Le coût est linéaire : environ 500 octets par position.
INSERT INTO cib_risk.market_risk_positions
SELECT untuple(p) FROM (SELECT gen_position(number + 100001, toDate('2026-11-30')) AS p FROM numbers_mt(900000))
SETTINGS max_block_size = 8192;

INSERT INTO cib_risk.market_risk_positions
SELECT untuple(p) FROM (SELECT gen_position(number + 100001, toDate('2026-12-01')) AS p FROM numbers_mt(900000))
SETTINGS max_block_size = 8192;

INSERT INTO cib_risk.market_risk_positions
SELECT untuple(p) FROM (SELECT gen_position(number + 100001, toDate('2026-12-02')) AS p FROM numbers_mt(900000))
SETTINGS max_block_size = 8192;

INSERT INTO cib_risk.market_risk_positions
SELECT untuple(p) FROM (SELECT gen_position(number + 1, toDate('2026-12-03')) AS p FROM numbers_mt(1000000))
SETTINGS max_block_size = 8192;

INSERT INTO cib_risk.market_risk_positions
SELECT untuple(p) FROM (SELECT gen_position(number + 1, toDate('2026-12-04')) AS p FROM numbers_mt(1000000))
SETTINGS max_block_size = 8192;

SELECT *
FROM
(
    SELECT 'silver' AS layer, as_of_date, count() AS vectors, sum(length(pnl_vector)) AS scenario_pnls
    FROM cib_risk.market_risk_positions GROUP BY as_of_date
    UNION ALL
    SELECT 'gold' AS layer, as_of_date, count() AS vectors, vectors * 250 AS scenario_pnls
    FROM cib_risk.book_risk GROUP BY as_of_date
)
ORDER BY layer DESC, as_of_date;
-- À observer : par date, 1 000 000 vecteurs dans silver et 500 dans gold (100 books x 5 classes
-- de risque). Gold peut contenir quelques lignes physiques de plus avant la fusion de ses parts : les requêtes
-- passent par sumForEachMerge, qui donne le même résultat avant et après la fusion.

--  La banque sur le périmètre complet, par date, depuis gold :
SELECT
    as_of_date,
    sum(trades)                                                     AS trades,
    round(sum(notional_usd) / 1e12, 2)                              AS notional_trillion_usd,
    round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2)          AS var_99_m_usd,
    round(risk_es(sumForEach(pnl_vector), 0.975) / 1e6, 2)          AS es_975_m_usd
FROM cib_risk.book_risk
GROUP BY as_of_date
ORDER BY as_of_date;


-- ÉTAPE 2 · La même question, depuis silver et depuis gold
--  a) La VaR et l'ES de la banque depuis silver : 1 million de vecteurs sont sommés ...
SELECT
    round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2)  AS var_99_m_usd,
    round(risk_es(sumForEach(pnl_vector), 0.975) / 1e6, 2)  AS es_975_m_usd
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-04'
SETTINGS log_comment = 'risk|1 bank VaR, one date|before';

--     ... et depuis gold.
SELECT
    round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2)  AS var_99_m_usd,
    round(risk_es(sumForEach(pnl_vector), 0.975) / 1e6, 2)  AS es_975_m_usd
FROM cib_risk.book_risk
WHERE as_of_date = '2026-12-04'
SETTINGS log_comment = 'risk|1 bank VaR, one date|after';
-- À observer : les deux mêmes nombres. 1 000 000 lignes lues contre environ 500.

--  b) Toute la hiérarchie avec sous-totaux, depuis silver ...
SELECT legal_entity, business_line, desk, round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2) AS var_99_m_usd
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-04'
GROUP BY legal_entity, business_line, desk WITH ROLLUP
ORDER BY legal_entity, business_line, desk
LIMIT 12
SETTINGS log_comment = 'risk|2 hierarchy with sub-totals|before';

--     ... et depuis gold.
SELECT legal_entity, business_line, desk, round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2) AS var_99_m_usd
FROM cib_risk.book_risk
WHERE as_of_date = '2026-12-04'
GROUP BY legal_entity, business_line, desk WITH ROLLUP
ORDER BY legal_entity, business_line, desk
LIMIT 12
SETTINGS log_comment = 'risk|2 hierarchy with sub-totals|after';

--  c) Cinq dates d'arrêté par classe de risque, depuis silver : les 5 millions de vecteurs ...
SELECT risk_factor_class, as_of_date, round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2) AS var_99_m_usd
FROM cib_risk.market_risk_positions
GROUP BY risk_factor_class, as_of_date
ORDER BY risk_factor_class, as_of_date
LIMIT 10
SETTINGS log_comment = 'risk|3 five dates by risk class|before';

--     ... et depuis gold.
SELECT risk_factor_class, as_of_date, round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2) AS var_99_m_usd
FROM cib_risk.book_risk
GROUP BY risk_factor_class, as_of_date
ORDER BY risk_factor_class, as_of_date
LIMIT 10
SETTINGS log_comment = 'risk|3 five dates by risk class|after';


-- ÉTAPE 3 · Ce à quoi gold ne peut pas répondre
--  Gold connaît la hiérarchie et la classe de risque. Une question sur un autre attribut retourne à
--  silver, qui reste disponible : 250 millions de valeurs sont parcourues pour une date.
--  VaR par type d'instrument, sur un réplica ...
SELECT instrument, count() AS positions, round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2) AS var_99_m_usd
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-04'
GROUP BY instrument
ORDER BY var_99_m_usd DESC
LIMIT 5
SETTINGS log_comment = 'risk|4 position-level scan, parallel replicas|before';

--  ... et le même scan réparti sur tous les réplicas du service.
SELECT instrument, count() AS positions, round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2) AS var_99_m_usd
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-04'
GROUP BY instrument
ORDER BY var_99_m_usd DESC
LIMIT 5
SETTINGS enable_parallel_replicas = 1, log_comment = 'risk|4 position-level scan, parallel replicas|after';
-- À observer : même résultat. Avec 3 réplicas le scan est partagé ; avec un seul réplica rien
-- ne change. Si l'instrument ou la contrepartie devenait un axe fréquent, une seconde vue matérialisée
-- sur cette colonne le servirait.


-- ÉTAPE 4 · (optionnel) Le drill-down ne lit toujours que le nécessaire
--  D'un desk dans gold jusqu'aux positions d'un book dans silver : la clé de tri fait le travail.
SELECT trade_id, instrument, counterparty_id, round(notional_usd / 1e6, 1) AS notional_m_usd, round(risk_var(pnl_vector, 0.99)) AS standalone_var_usd
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-04' AND legal_entity = 'Atlas CIB UK Ltd' AND business_line = 'Rates'
  AND desk = 'G10 Swaps' AND book = 'G10 Swaps London'
ORDER BY standalone_var_usd DESC
LIMIT 5
SETTINGS log_comment = 'risk|5 drill-down to one book|after';


-- ÉTAPE 5 · Le tableau des temps
--  Le query log est écrit toutes les quelques secondes : s'il manque une ligne, attendre 10 secondes et relancer.
SELECT
    lever,
    argMaxIf(query_duration_ms, event_time, phase = 'before')                    AS before_ms,
    argMaxIf(query_duration_ms, event_time, phase = 'after')                     AS after_ms,
    formatReadableQuantity(argMaxIf(read_rows, event_time, phase = 'before'))    AS rows_read_before,
    formatReadableQuantity(argMaxIf(read_rows, event_time, phase = 'after'))     AS rows_read_after,
    formatReadableSize(argMaxIf(read_bytes, event_time, phase = 'before'))       AS bytes_read_before,
    formatReadableSize(argMaxIf(read_bytes, event_time, phase = 'after'))        AS bytes_read_after
FROM
(
    SELECT splitByChar('|', log_comment)[2] AS lever, splitByChar('|', log_comment)[3] AS phase,
           event_time, query_duration_ms, read_rows, read_bytes
    FROM clusterAllReplicas('default', system.query_log)
    WHERE type = 'QueryFinish' AND is_initial_query
      AND log_comment LIKE 'risk|%'
      AND event_time > now() - INTERVAL 1 HOUR
)
GROUP BY lever
ORDER BY lever;
-- À observer : les leviers 1 à 3 lisent quelques centaines ou milliers de lignes au lieu de millions.
-- Le levier 4 lit les mêmes lignes avec plus de calcul. Le levier 5 n'a pas d'"avant" : il lit un book.


-- ÉTAPE 6 · À vous
--  a) Les cinq desks à la plus grande VaR au 2026-12-04, depuis gold.
--  b) La même question depuis silver. Comparer la durée et les lignes lues.
--  c) Combien de disque silver utilise-t-il pour les cinq dates, et combien d'octets par position ?
--
--  Solutions :
--  a) SELECT desk, round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2) AS var_99_m
--     FROM cib_risk.book_risk WHERE as_of_date = '2026-12-04' GROUP BY desk ORDER BY var_99_m DESC LIMIT 5;
--  b) SELECT desk, round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2) AS var_99_m
--     FROM cib_risk.market_risk_positions WHERE as_of_date = '2026-12-04' GROUP BY desk ORDER BY var_99_m DESC LIMIT 5;
--  c) SELECT formatReadableSize(sum(bytes_on_disk)) AS on_disk, round(sum(bytes_on_disk) / sum(rows)) AS bytes_per_position
--     FROM system.parts WHERE database = 'cib_risk' AND table = 'market_risk_positions' AND active;


-- POINT DE CONTRÔLE 4/6
SELECT
    (SELECT count() FROM cib_risk.market_risk_positions) = 5000000 ? 'OK' : 'KO'                                 AS five_million_loaded,
    (SELECT sum(trades) FROM cib_risk.book_risk) = (SELECT count() FROM cib_risk.market_risk_positions) ? 'OK' : 'KO' AS same_trade_count,
    abs((SELECT risk_var(sumForEach(pnl_vector), 0.99) FROM cib_risk.book_risk WHERE as_of_date = '2026-12-02')
      - (SELECT risk_var(sumForEach(pnl_vector), 0.99) FROM cib_risk.market_risk_positions WHERE as_of_date = '2026-12-02')) < 1 ? 'OK' : 'KO' AS same_var;

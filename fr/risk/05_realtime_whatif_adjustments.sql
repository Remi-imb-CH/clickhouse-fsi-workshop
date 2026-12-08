-- =====================================================================
--  RISQUE DE MARCHÉ SUR CLICKHOUSE · 5/6 · Temps réel : KPIs live, amendements, re-runs, what-if
-- =====================================================================
--  Exécuter requête par requête. Environ 20 minutes. Les étapes 4 et 6 sont optionnelles.
--
--  Ce qu'une plateforme de risque doit absorber dans la journée, et comment chaque cas est traité ici :
--    - nouveaux trades : des messages dans bronze ; silver et gold suivent dans l'INSERT
--    - amendements et annulations : de nouvelles versions d'une ligne (ReplacingMergeTree), lues avec FINAL
--    - le re-run tardif d'une date entière : un échange atomique de partition
--    - un what-if : calculé au moment de la requête, au-dessus de gold. ClickHouse n'a pas de branches
--    - un ajustement : une ligne de plus, avec son auteur et son motif


-- ÉTAPE 1 · Temps réel : 2 000 messages toutes les 10 secondes, à travers bronze, silver et gold
--  Une vue matérialisée rafraîchissable joue le rôle du moteur de risque : toutes les 10 secondes elle envoie
--  2 000 trades fraîchement valorisés pour le 2026-12-04, en messages JSON dans bronze.
CREATE MATERIALIZED VIEW IF NOT EXISTS cib_risk.intraday_feed
REFRESH EVERY 10 SECOND APPEND TO cib_risk.position_messages AS
SELECT received_at, payload
FROM cib_risk.generate_messages(as_of = '2026-12-04', first_trade = 50000000 + (toUnixTimestamp(now()) % 1000000) * 2000, trades = 2000);

SYSTEM WAIT VIEW cib_risk.intraday_feed;

--  Les KPIs de la banque, en direct. Lancer cette requête plusieurs fois, à quelques secondes d'écart.
SELECT
    now()                                                     AS asked_at,
    sum(trades)                                               AS live_trades,
    live_trades - 2000000                                     AS intraday_trades,
    round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 3)    AS var_99_m_usd,
    round(risk_es(sumForEach(pnl_vector), 0.975) / 1e6, 3)    AS es_975_m_usd,
    round(sum(delta_usd) / 1e6, 2)                            AS net_delta_m_usd
FROM cib_risk.book_risk
WHERE as_of_date = '2026-12-04';
-- À observer : le nombre de trades augmente de 2 000 toutes les 10 secondes et les mesures bougent, alors que
-- la requête lit toujours quelques centaines de lignes. Rien n'est recalculé à partir des 2 millions de positions.

--  Quelle est la fraîcheur de chaque couche ? L'âge du dernier message, et où il en est.
SELECT
    (SELECT max(received_at) FROM cib_risk.position_messages)                                                      AS last_message_received,
    dateDiff('second', last_message_received, now())                                                               AS seconds_ago,
    (SELECT count() FROM cib_risk.position_messages WHERE JSONExtractUInt(payload, 'trade_id') >= 50000000)        AS bronze_intraday,
    (SELECT count() FROM cib_risk.market_risk_positions WHERE as_of_date = '2026-12-04' AND trade_id >= 50000000)  AS silver_intraday,
    (SELECT sum(trades) FROM cib_risk.book_risk WHERE as_of_date = '2026-12-04') - 2000000                         AS gold_intraday;
-- À observer : les trois comptes sont égaux (relancer si un lot est arrivé entre-temps).
-- Un message est dans les KPIs dès sa réception.

--  Un historique des KPIs : toutes les 10 secondes, les KPIs de la banque sont écrits dans une petite table.
CREATE OR REPLACE TABLE cib_risk.kpi_history
(
    ts          DateTime  COMMENT 'When the KPIs were computed',
    trades      Int64     COMMENT 'Live trades of the 2026-12-04 run at that time',
    var_99_usd  Float64   COMMENT '99% 1-day VaR of the bank, in USD',
    es_975_usd  Float64   COMMENT '97.5% Expected Shortfall of the bank, in USD',
    delta_usd   Float64   COMMENT 'Net delta of the bank, in USD per 1%'
)
ENGINE = MergeTree ORDER BY ts
COMMENT 'GOLD · Intraday history of the bank KPIs for 2026-12-04, one row every 10 seconds.';

CREATE MATERIALIZED VIEW IF NOT EXISTS cib_risk.kpi_snapshot
REFRESH EVERY 10 SECOND APPEND TO cib_risk.kpi_history AS
SELECT now() AS ts, sum(trades) AS trades,
       risk_var(sumForEach(pnl_vector), 0.99) AS var_99_usd, risk_es(sumForEach(pnl_vector), 0.975) AS es_975_usd,
       sum(delta_usd) AS delta_usd
FROM cib_risk.book_risk
WHERE as_of_date = '2026-12-04';

SYSTEM WAIT VIEW cib_risk.kpi_snapshot;

--  L'historique avec des window functions : ce que chaque snapshot a ajouté, et une moyenne sur une minute.
--  (Attendre d'abord une demi-minute, pour que l'historique ait quelques lignes.)
SELECT
    ts,
    trades - lagInFrame(trades, 1, trades) OVER (ORDER BY ts)                                    AS new_trades,
    round(var_99_usd / 1e6, 3)                                                                   AS var_99_m,
    round((var_99_usd - lagInFrame(var_99_usd, 1, var_99_usd) OVER (ORDER BY ts)) / 1e3, 1)      AS move_k_usd,
    round(avg(var_99_usd) OVER (ORDER BY ts ROWS BETWEEN 5 PRECEDING AND CURRENT ROW) / 1e6, 3)  AS avg_last_minute_m
FROM cib_risk.kpi_history
ORDER BY ts DESC
LIMIT 10;
-- À observer : une ligne de plus toutes les 10 secondes, 2 000 nouveaux trades par ligne, et la variation de
-- VaR de la banque qu'ils ont causée. C'est la courbe que trace un dashboard.


-- ÉTAPE 2 · Amendements et annulations : 250 000 d'un coup
--  Silver est un ReplacingMergeTree : pour un trade (une clé de tri) la ligne au version_ts le plus
--  élevé l'emporte, et une ligne gagnante avec is_deleted = 1 signifie que le trade est annulé.
--  Gold est une somme courante, il faut donc lui dire quoi retirer. Chaque changement arrive ainsi comme
--      l'ANCIENNE version à nouveau, avec is_deleted = 1  ->  gold la soustrait
--      la NOUVELLE version (pour un amendement)           ->  gold l'ajoute
--  C'est ce que livre un flux de change-data-capture : une image avant et une image après.
--  Les changements sont passés sur le 2026-12-03, pour que les chiffres ne bougent pas pendant la comparaison
--  (le flux live ne touche que le 2026-12-04).
SELECT count() AS live_positions, round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 3) AS var_99_m_usd
FROM cib_risk.market_risk_positions FINAL
WHERE as_of_date = '2026-12-03';

--  Un trade sur huit est touché : 200 000 sont augmentés de 15 %, 50 000 sont annulés.
INSERT INTO cib_risk.market_risk_positions
--  les images avant : 250 000 lignes qui retirent les anciennes versions
SELECT * REPLACE (now64(3) AS version_ts, 1 AS is_deleted)
FROM (SELECT * FROM cib_risk.market_risk_positions FINAL WHERE as_of_date = '2026-12-03' AND trade_id <= 2000000 AND trade_id % 8 = 3)
UNION ALL
--  les images après : 200 000 trades amendés, une milliseconde plus tard
SELECT * REPLACE (round(notional_usd * 1.15, -3) AS notional_usd, round(delta_usd * 1.15, 2) AS delta_usd,
                  round(vega_usd * 1.15, 2) AS vega_usd, round(curvature_usd * 1.15, 2) AS curvature_usd,
                  arrayMap(x -> toFloat32(round(x * 1.15)), pnl_vector) AS pnl_vector,
                  now64(3) + INTERVAL 1 MILLISECOND AS version_ts)
FROM cib_risk.market_risk_positions FINAL
WHERE as_of_date = '2026-12-03' AND trade_id <= 2000000 AND trade_id % 8 = 3 AND trade_id % 40 != 3;

--  Ce que contient silver maintenant : les anciennes versions sont encore là jusqu'à la fusion des parts.
SELECT is_deleted, count() AS rows_stored, uniqExact(trade_id) AS trades
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-03'
GROUP BY is_deleted
ORDER BY is_deleted;

--  FINAL garde la dernière version de chaque trade et écarte les annulés. Gold n'a pas besoin de FINAL.
SELECT
    'silver, with FINAL' AS source, count() AS live_positions,
    round(sum(notional_usd) / 1e9, 1) AS notional_bn_usd, round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 3) AS var_99_m_usd
FROM cib_risk.market_risk_positions FINAL
WHERE as_of_date = '2026-12-03'
UNION ALL
SELECT 'gold', sum(trades), round(sum(notional_usd) / 1e9, 1), round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 3)
FROM cib_risk.book_risk
WHERE as_of_date = '2026-12-03'
UNION ALL
SELECT 'silver, without FINAL (wrong)', count(), round(sum(notional_usd) / 1e9, 1), round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 3)
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-03';
-- À observer : 1 950 000 positions vivantes et la même VaR depuis silver avec FINAL et depuis
-- gold. Sans FINAL, silver compte toutes les versions : au niveau position, toujours lire avec FINAL.
-- Deux choses à garder en tête :
--   - c'est l'image avant qui garde gold juste. Une nouvelle version envoyée seule s'ajouterait à
--     l'ancienne dans gold. Le point de contrôle de ce fichier est la réconciliation à planifier.
--   - un trade qui change de book change de clé de tri, donc les deux versions ne sont pas
--     la même ligne pour ReplacingMergeTree. L'image avant, envoyée avec l'ANCIEN book, règle le cas.


-- ÉTAPE 3 · Un trade, de bout en bout
--  Les versions d'un trade amendé, puis ce que renvoie FINAL.
SELECT trade_id, book, version_ts, is_deleted, notional_usd, round(delta_usd) AS delta_usd
FROM cib_risk.market_risk_positions
WHERE as_of_date = '2026-12-03' AND trade_id = 11
ORDER BY version_ts;

SELECT trade_id, book, version_ts, is_deleted, notional_usd, round(delta_usd) AS delta_usd
FROM cib_risk.market_risk_positions FINAL
WHERE as_of_date = '2026-12-03' AND trade_id = 11;


-- ÉTAPE 4 · (optionnel) Rejouer une date entière : un échange atomique de partition
--  Le moteur de risque rejoue le 2026-11-30. Le nouveau run est préparé dans des tables de staging pour
--  silver et gold, puis échangé. Les lecteurs voient l'ancien run, puis le nouveau, jamais un mélange.
CREATE OR REPLACE TABLE cib_risk.positions_staging AS cib_risk.market_risk_positions;
CREATE OR REPLACE TABLE cib_risk.book_risk_staging AS cib_risk.book_risk_agg;

--  Le nouveau run : les mêmes trades plus 20 000 bookings tardifs.
INSERT INTO cib_risk.positions_staging
SELECT * FROM cib_risk.generate_positions(as_of = '2026-11-30', first_trade = 1, trades = 2020000);

INSERT INTO cib_risk.book_risk_staging
SELECT as_of_date, legal_entity, business_line, desk, book, risk_factor_class,
       count(), sum(notional_usd), sum(mtm_usd), sum(delta_usd), sum(vega_usd), sum(curvature_usd), sumForEachState(pnl_vector)
FROM cib_risk.positions_staging
GROUP BY as_of_date, legal_entity, business_line, desk, book, risk_factor_class;

ALTER TABLE cib_risk.market_risk_positions REPLACE PARTITION '2026-11-30' FROM cib_risk.positions_staging;
ALTER TABLE cib_risk.book_risk_agg         REPLACE PARTITION '2026-11-30' FROM cib_risk.book_risk_staging;

SELECT sum(trades) AS trades, round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 3) AS var_99_m_usd
FROM cib_risk.book_risk
WHERE as_of_date = '2026-11-30';
-- À observer : 2 020 000 trades. L'échange lui-même prend quelques millisecondes : il déplace des fichiers.
-- Les deux mêmes instructions reconstruisent gold depuis silver FINAL si les deux divergent un jour.


-- ÉTAPE 5 · What-if, au moment de la requête
--  Une simulation est un ensemble de lignes : un facteur d'échelle par desk. Rien n'est copié ni modifié.
CREATE OR REPLACE TABLE cib_risk.whatif
(
    simulation  String                  COMMENT 'Name of the simulation',
    desk        LowCardinality(String)  COMMENT 'Desk whose PnL vectors are scaled',
    scale       Float64                 COMMENT 'Multiplier applied to the vectors of the desk: 0 removes it, 1 leaves it unchanged',
    author      String                  COMMENT 'Who created the simulation',
    created_at  DateTime DEFAULT now()  COMMENT 'When it was created'
)
ENGINE = MergeTree ORDER BY (simulation, desk)
COMMENT 'What-if simulations: per simulation, a scaling factor for some desks.';

INSERT INTO cib_risk.whatif (simulation, desk, scale, author) VALUES
    ('Halve Cash Equities', 'Cash Equities', 0.5, 'workshop'),
    ('Exit Delta One', 'Delta One', 0, 'workshop'),
    ('Double G10 FX', 'G10 FX', 2, 'workshop');

--  Le cas de base et les trois simulations, côte à côte, dans une requête.
SELECT
    simulation,
    round(risk_var(sumForEach(arrayMap(x -> x * ifNull(scale, 1), pnl_vector)), 0.99) / 1e6, 2)  AS var_99_m_usd,
    round(risk_es(sumForEach(arrayMap(x -> x * ifNull(scale, 1), pnl_vector)), 0.975) / 1e6, 2)  AS es_975_m_usd
FROM
(
    SELECT s.simulation AS simulation, b.desk AS desk, b.pnl_vector AS pnl_vector
    FROM (SELECT desk, pnl_vector FROM cib_risk.book_risk WHERE as_of_date = '2026-12-03') AS b
    CROSS JOIN (SELECT DISTINCT simulation FROM cib_risk.whatif UNION ALL SELECT '(base)') AS s
) AS cells
LEFT JOIN cib_risk.whatif AS w ON w.simulation = cells.simulation AND w.desk = cells.desk
GROUP BY simulation
ORDER BY simulation
SETTINGS join_use_nulls = 1;
-- À observer : quatre états de la banque calculés à partir de 4 x 500 vecteurs gold. Cent
-- simulations feraient 50 000 vecteurs : toujours une petite requête.
-- join_use_nulls = 1 fait renvoyer NULL (le standard SQL) au lieu de 0 à un LEFT JOIN sans correspondance.

--  Contrôle pré-trade : qu'ajoute un trade candidat à la VaR de la banque ?
WITH
    (SELECT sumForEach(pnl_vector) FROM cib_risk.book_risk WHERE as_of_date = '2026-12-03')  AS bank_v,
    (SELECT (arrayMap(x -> 200 * x, pnl_vector), instrument, 200 * notional_usd)
     FROM cib_risk.generate_positions(as_of = '2026-12-03', first_trade = 90000001, trades = 1)) AS candidate
SELECT
    candidate.2                                                                         AS instrument,
    round(candidate.3 / 1e9, 2)                                                         AS notional_bn_usd,
    round(risk_var(bank_v, 0.99) / 1e6, 3)                                              AS bank_var_m,
    round(risk_var(candidate.1, 0.99) / 1e6, 3)                                         AS candidate_standalone_m,
    round(risk_var(arrayMap((b, c) -> b + c, bank_v, candidate.1), 0.99) / 1e6, 3)      AS bank_var_with_trade_m,
    round(bank_var_with_trade_m - bank_var_m, 3)                                        AS incremental_m;


-- ÉTAPE 6 · (optionnel) Ajustements de sign-off : une ligne de plus, avec un auteur
CREATE OR REPLACE TABLE cib_risk.adjustment
(
    as_of_date         Date                    COMMENT 'As-of date the adjustment applies to',
    book               LowCardinality(String)  COMMENT 'Book the adjustment applies to',
    risk_factor_class  LowCardinality(String)  COMMENT 'FRTB risk class the adjustment applies to',
    reason             String                  COMMENT 'Why the adjustment was made',
    author             String                  COMMENT 'Who made it',
    created_at         DateTime DEFAULT now()  COMMENT 'When it was made',
    pnl_vector         Array(Float32)          COMMENT 'Add-on PnL vector in USD, 250 scenarios'
)
ENGINE = MergeTree ORDER BY (as_of_date, book)
COMMENT 'Sign-off adjustments: add-on PnL vectors, one row per adjustment. Never updated, only added.';

--  Une réserve de modèle sur un book : 3 millions USD de perte en plus dans chacun des cinq scénarios de stress.
INSERT INTO cib_risk.adjustment (as_of_date, book, risk_factor_class, reason, author, pnl_vector)
SELECT '2026-12-03', 'G10 FX London', 'FX', 'Model reserve: stress week under-estimated on FX forwards', 'risk.control',
       arrayMap(s -> toFloat32(if(dictGet('cib_risk.dict_scenario', 'stress', toUInt16(s + risk_off('2026-12-03'))) = 1, -3000000, 0)), range(1, 251));

--  La vue validée : la sortie du moteur plus les ajustements, avec la hiérarchie du book.
CREATE OR REPLACE VIEW cib_risk.book_risk_signed AS
SELECT as_of_date, legal_entity, business_line, desk, book, risk_factor_class, pnl_vector
FROM cib_risk.book_risk
UNION ALL
SELECT a.as_of_date, b.legal_entity, b.business_line, b.desk, a.book, a.risk_factor_class, a.pnl_vector
FROM cib_risk.adjustment AS a
INNER JOIN cib_risk.book_ref AS b ON b.book = a.book;

SELECT
    'G10 FX' AS desk,
    (SELECT round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2) FROM cib_risk.book_risk
      WHERE as_of_date = '2026-12-03' AND desk = 'G10 FX')        AS var_engine_m,
    (SELECT round(risk_var(sumForEach(pnl_vector), 0.99) / 1e6, 2) FROM cib_risk.book_risk_signed
      WHERE as_of_date = '2026-12-03' AND desk = 'G10 FX')        AS var_signed_off_m;

SELECT as_of_date, book, reason, author, created_at
FROM cib_risk.adjustment;
-- À observer : la VaR ajustée est plus haute, la sortie du moteur est intacte, et la piste
-- d'audit est une simple table.


-- ÉTAPE 7 · À vous
--  a) Ajouter une simulation de votre choix dans cib_risk.whatif (par exemple : retirer le desk 'Energy')
--     et relancer la requête de what-if de l'étape 5.
--  b) Annuler le trade 12 au 2026-12-03, puis le vérifier avec et sans FINAL.
--  c) De combien la VaR de la banque du 2026-12-04 a-t-elle bougé sur les deux dernières minutes ?
--
--  Solutions :
--  a) INSERT INTO cib_risk.whatif (simulation, desk, scale, author) VALUES ('Exit Energy', 'Energy', 0, 'me');
--  b) INSERT INTO cib_risk.market_risk_positions
--     SELECT * REPLACE (now64(3) AS version_ts, 1 AS is_deleted)
--     FROM cib_risk.market_risk_positions FINAL WHERE as_of_date = '2026-12-03' AND trade_id = 12;
--     SELECT count() FROM cib_risk.market_risk_positions       WHERE as_of_date = '2026-12-03' AND trade_id = 12;   -- 2 versions
--     SELECT count() FROM cib_risk.market_risk_positions FINAL WHERE as_of_date = '2026-12-03' AND trade_id = 12;   -- 0: cancelled
--  c) SELECT round((argMax(var_99_usd, ts) - argMin(var_99_usd, ts)) / 1e6, 3) AS move_m_usd, count() AS snapshots
--     FROM cib_risk.kpi_history WHERE ts > now() - INTERVAL 2 MINUTE;


-- POINT DE CONTRÔLE 5/6
--  La réconciliation : gold doit être égal à silver lu avec FINAL.
SELECT
    (SELECT count() FROM cib_risk.market_risk_positions WHERE as_of_date = '2026-12-04' AND trade_id >= 50000000) > 0 ? 'OK' : 'KO' AS intraday_trades_arrived,
    (SELECT count() FROM cib_risk.market_risk_positions FINAL WHERE as_of_date = '2026-12-03')
      = (SELECT sum(trades) FROM cib_risk.book_risk WHERE as_of_date = '2026-12-03') ? 'OK' : 'KO'                                AS gold_equals_silver_final,
    abs((SELECT risk_var(sumForEach(pnl_vector), 0.99) FROM cib_risk.market_risk_positions FINAL WHERE as_of_date = '2026-12-03')
      - (SELECT risk_var(sumForEach(pnl_vector), 0.99) FROM cib_risk.book_risk WHERE as_of_date = '2026-12-03')) < 1 ? 'OK' : 'KO' AS same_var,
    (SELECT count() FROM cib_risk.whatif) >= 3 ? 'OK' : 'KO'                                                                       AS simulations_stored;

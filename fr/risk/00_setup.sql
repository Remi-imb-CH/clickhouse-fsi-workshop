-- =====================================================================
--  RISQUE DE MARCHÉ SUR CLICKHOUSE · 0/6 · Setup : données de référence et générateurs
-- =====================================================================
--  Exécuter ce fichier tel quel (Cmd/Ctrl + Maj + Entrée exécute tout). Environ 10 secondes.
--
--  Le scénario : une banque d'investissement, "Atlas CIB". Pour chaque position et chaque date
--  d'arrêté, son moteur de risque livre
--    - des sensibilités : delta, vega, curvature (les entrées des mesures fondées sur les sensibilités)
--    - un VECTEUR DE PNL : le gain ou la perte de la position dans chacun de 250 scénarios
--      historiques à 1 jour. La Value-at-Risk et l'Expected Shortfall se lisent sur ces vecteurs
--      une fois sommés au niveau que l'utilisateur regarde.
--  C'est le "cube VaR-ES" d'un moteur OLAP en mémoire, construit ici avec des tables et du SQL.
--
--  Rien n'est téléchargé : chaque ligne est générée en SQL à partir de hash de l'identifiant du
--  trade, donc la génération est déterministe et chaque participant obtient les mêmes chiffres.

CREATE DATABASE IF NOT EXISTS cib_risk;

-- ---------------------------------------------------------------------
--  1 · Petites fonctions utilitaires et mesures de risque
-- ---------------------------------------------------------------------
--  Un tirage normal centré réduit à partir d'un hash 64 bits (somme de quatre uniformes 16 bits, remise à l'échelle).
CREATE OR REPLACE FUNCTION risk_norm AS (h) ->
    ((bitAnd(h, 65535) + bitAnd(bitShiftRight(h, 16), 65535) + bitAnd(bitShiftRight(h, 32), 65535) + bitShiftRight(h, 48)) / 65536. - 2.) * 1.7320508;

--  Un tirage uniforme dans [0, 1) à partir d'un hash 64 bits.
CREATE OR REPLACE FUNCTION risk_unif AS (h) -> (h % 1000000) / 1000000.;

--  La fenêtre de scénarios glisse d'un jour ouvré par date d'arrêté. Décalage d'une date d'arrêté :
--  2026-11-30 -> 0, 2026-12-01 -> 1, ... 2026-12-04 -> 4.
CREATE OR REPLACE FUNCTION risk_off AS (d) -> toUInt16(dateDiff('day', toDate('2026-11-30'), toDate(d)));

--  VaR historique : la perte au niveau de confiance donné, en nombre positif.
--  Rang = floor((1 - confiance) * N) + 1 sur le vecteur trié (99 % sur 250 scénarios = le 3e pire).
CREATE OR REPLACE FUNCTION risk_var AS (v, conf) ->
    -(arraySort(v)[toUInt32(floor((1 - conf) * length(v))) + 1]);

--  Expected Shortfall : la moyenne des floor((1 - confiance) * N) pires scénarios, en nombre positif.
CREATE OR REPLACE FUNCTION risk_es AS (v, conf) ->
    -arrayAvg(arraySlice(arraySort(v), 1, toUInt32(floor((1 - conf) * length(v)))));

--  Position (1 à 250) du scénario qui donne la VaR.
CREATE OR REPLACE FUNCTION risk_var_scenario AS (v, conf) ->
    arraySort((i, x) -> x, arrayEnumerate(v), v)[toUInt32(floor((1 - conf) * length(v))) + 1];


-- ---------------------------------------------------------------------
--  2 · Scénarios : 254 jours ouvrés jusqu'au 2026-12-03 (250 par date d'arrêté, glissants)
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
SELECT toUInt16(rn) AS abs_idx, d AS scenario_date, toUInt8(rn BETWEEN 150 AND 154) AS stress
FROM
(
    SELECT d, row_number() OVER (ORDER BY d) AS rn
    FROM (SELECT toDate('2026-12-03') - number AS d FROM numbers(400) WHERE toDayOfWeek(d) <= 5 ORDER BY d DESC LIMIT 254)
);

CREATE OR REPLACE DICTIONARY cib_risk.dict_scenario
(
    abs_idx UInt16, scenario_date Date, stress UInt8
)
PRIMARY KEY abs_idx
SOURCE(CLICKHOUSE(DATABASE 'cib_risk' TABLE 'scenario'))
LAYOUT(FLAT()) LIFETIME(0);


-- ---------------------------------------------------------------------
--  3 · Facteurs de risque et leurs chocs par scénario
-- ---------------------------------------------------------------------
--  500 facteurs de risque dans les cinq classes de risque FRTB. Un choc est une variation à 1 jour, en pourcent.
--  Les facteurs d'une classe bougent ensemble (composante de classe), toutes les classes partagent une
--  composante de marché, et la volatilité implicite bouge contre le marché. C'est ce qui corrèle les vecteurs.
CREATE OR REPLACE TABLE cib_risk.risk_factor
(
    risk_factor_id     UInt16                  COMMENT 'Risk factor id: risk class index * 100 + 1..100',
    risk_factor_class  LowCardinality(String)  COMMENT 'FRTB risk class: GIRR, CSR, EQ, FX or COMM',
    name               String                  COMMENT 'Readable name, for example GIRR curve 017 5Y',
    tenor              LowCardinality(String)  COMMENT 'Tenor bucket of the risk factor',
    daily_vol_pct      Float32                 COMMENT 'Typical 1-day move of the factor, in percent',
    shocks             Array(Float32)          COMMENT '1-day move in percent under each scenario of the full history (254 values)',
    vol_shocks         Array(Float32)          COMMENT 'Move of implied volatility, in vol points, under each scenario (254 values)'
)
ENGINE = MergeTree ORDER BY risk_factor_id
COMMENT 'Risk factor catalogue with the simulated market move of each factor under each scenario.';

INSERT INTO cib_risk.risk_factor
WITH
    ['GIRR', 'CSR', 'EQ', 'FX', 'COMM']                   AS classes,
    ['curve', 'spread', 'equity', 'pair', 'commodity']    AS kinds,
    [0.5, 0.9, 1.3, 0.6, 1.7]                             AS vols,
    ['1M', '3M', '6M', '1Y', '2Y', '5Y', '10Y', '30Y']    AS tenors
SELECT
    toUInt16(c * 100 + k)                                                                   AS risk_factor_id,
    classes[c + 1]                                                                          AS risk_factor_class,
    concat(classes[c + 1], ' ', kinds[c + 1], ' ', leftPad(toString(k), 3, '0'), ' ', tenors[k % 8 + 1]) AS name,
    tenors[k % 8 + 1]                                                                       AS tenor,
    vols[c + 1]                                                                             AS daily_vol_pct,
    arrayMap(a -> toFloat32(round(vols[c + 1]
                        * (  0.60 * risk_norm(cityHash64('class', c, a))                    -- mouvement commun à la classe de risque
                           + 0.45 * if(a BETWEEN 150 AND 154,                               -- mouvement commun à tout le marché ;
                                       -1.5 - abs(risk_norm(cityHash64('market', a))),      --   la semaine de stress est une baisse générale
                                       risk_norm(cityHash64('market', a)))
                           + 0.66 * risk_norm(cityHash64('factor', c, k, a)))               -- mouvement propre au facteur
                       , 4)),
             range(1, 255))                                                                 AS shocks,
    arrayMap(a -> toFloat32(round(- 0.7 * if(a BETWEEN 150 AND 154,                         -- la volatilité monte quand le marché baisse
                                             -1.5 - abs(risk_norm(cityHash64('market', a))),
                                             risk_norm(cityHash64('market', a)))
                                  + 0.7 * risk_norm(cityHash64('vol', c, a))
                       , 4)),
             range(1, 255))                                                                 AS vol_shocks
FROM (SELECT number AS c FROM numbers(5)) AS cl
CROSS JOIN (SELECT number + 1 AS k FROM numbers(100)) AS f;

CREATE OR REPLACE DICTIONARY cib_risk.dict_risk_factor
(
    risk_factor_id UInt16, risk_factor_class String, name String, tenor String, daily_vol_pct Float32,
    shocks Array(Float32), vol_shocks Array(Float32)
)
PRIMARY KEY risk_factor_id
SOURCE(CLICKHOUSE(DATABASE 'cib_risk' TABLE 'risk_factor'))
LAYOUT(FLAT()) LIFETIME(0);


-- ---------------------------------------------------------------------
--  4 · La hiérarchie de booking : entité légale > business line > desk > book
-- ---------------------------------------------------------------------
--  4 business lines x 5 desks = 20 desks. Chaque desk a un book par entité légale : 100 books.
--  Un book appartient à un desk et à une entité légale, un desk à une business line.
CREATE OR REPLACE TABLE cib_risk.book_ref
(
    book_idx       UInt16                  COMMENT 'Book index, 0 to 99: line * 25 + desk * 5 + entity',
    book           LowCardinality(String)  COMMENT 'Book name: desk and city of the legal entity',
    desk           LowCardinality(String)  COMMENT 'Trading desk, 20 in total',
    business_line  LowCardinality(String)  COMMENT 'Equities, Rates, FX & Commodities or Credit',
    legal_entity   LowCardinality(String)  COMMENT 'Booking legal entity, 5 in total',
    asset_class    LowCardinality(String)  COMMENT 'Equity, Rates, FX, Commodity or Credit',
    class_idx      UInt8                   COMMENT 'Main FRTB risk class of the desk: 0 GIRR, 1 CSR, 2 EQ, 3 FX, 4 COMM',
    instruments    Array(String)           COMMENT 'Instrument types traded by the desk; the last one is an option',
    direction      Int8                    COMMENT '+1 if the desk is structurally long its main risk class, -1 if short'
)
ENGINE = MergeTree ORDER BY book_idx
COMMENT 'Booking hierarchy, one row per book. Used by the generators and by the validation of incoming messages.';

INSERT INTO cib_risk.book_ref
WITH
    ['Equities', 'Rates', 'FX & Commodities', 'Credit'] AS lines,
    [['Cash Equities', 'Equity Derivatives', 'Delta One', 'Convertibles', 'Structured Equity'],
     ['G10 Swaps', 'Govies', 'Rates Options', 'Inflation', 'Short-Term Rates'],
     ['G10 FX', 'FX Options', 'EM FX', 'Energy', 'Metals'],
     ['IG Credit', 'High Yield', 'CDS Index', 'Securitised Products', 'EM Credit']] AS desks,
    [[['Equity', 'Equity Swap', 'Equity Option'], ['Equity Future', 'Variance Swap', 'Equity Option'], ['Equity Swap', 'Equity Future', 'Index Option'], ['Convertible Bond', 'Equity', 'Equity Option'], ['Structured Note', 'Equity Swap', 'Equity Option']],
     [['IRS', 'OIS', 'Swaption'], ['Government Bond', 'Bond Future', 'Bond Option'], ['IRS', 'Cap/Floor', 'Swaption'], ['Inflation Swap', 'Inflation Bond', 'Inflation Option'], ['FRA', 'OIS', 'STIR Option']],
     [['FX Spot', 'FX Forward', 'FX Option'], ['FX Forward', 'FX Swap', 'FX Option'], ['NDF', 'FX Forward', 'FX Option'], ['Commodity Future', 'Commodity Swap', 'Commodity Option'], ['Commodity Future', 'Commodity Swap', 'Commodity Option']],
     [['Corporate Bond', 'CDS', 'Bond Option'], ['Corporate Bond', 'Loan', 'CDS Option'], ['Index CDS', 'CDS', 'Index CDS Option'], ['ABS', 'CLO', 'CDS Option'], ['Sovereign Bond', 'CDS', 'CDS Option']]] AS instr,
    [[2, 2, 2, 2, 2], [0, 0, 0, 0, 0], [3, 3, 3, 4, 4], [1, 1, 1, 1, 1]]                 AS class_of,
    ['Atlas CIB SA', 'Atlas CIB UK Ltd', 'Atlas Securities LLC', 'Atlas CIB Asia Ltd', 'Atlas Bank AG'] AS entities,
    ['Paris', 'London', 'New York', 'Hong Kong', 'Frankfurt']                            AS cities,
    intDiv(number, 25)      AS l,
    intDiv(number, 5) % 5   AS k,
    number % 5              AS e
SELECT
    toUInt16(number)                                  AS book_idx,
    concat(desks[l + 1][k + 1], ' ', cities[e + 1])   AS book,
    desks[l + 1][k + 1]                               AS desk,
    lines[l + 1]                                      AS business_line,
    entities[e + 1]                                   AS legal_entity,
    ['Rates', 'Credit', 'Equity', 'FX', 'Commodity'][class_of[l + 1][k + 1] + 1] AS asset_class,
    toUInt8(class_of[l + 1][k + 1])                   AS class_idx,
    instr[l + 1][k + 1]                               AS instruments,
    toInt8(if(cityHash64('direction', l, k) % 5 = 0, -1, 1)) AS direction
FROM numbers(100);

CREATE OR REPLACE DICTIONARY cib_risk.dict_book
(
    book_idx UInt16, book String, desk String, business_line String, legal_entity String,
    asset_class String, class_idx UInt8, instruments Array(String), direction Int8
)
PRIMARY KEY book_idx
SOURCE(CLICKHOUSE(DATABASE 'cib_risk' TABLE 'book_ref'))
LAYOUT(FLAT()) LIFETIME(0);


-- ---------------------------------------------------------------------
--  5 · Les générateurs
-- ---------------------------------------------------------------------
--  Une position par trade et date d'arrêté. Tout est un hash de l'identifiant du trade, donc un trade
--  garde son book, sa contrepartie et son facteur de risque d'une date à l'autre ; seules sa valeur
--  de marché et ses sensibilités dérivent.
--    - la hiérarchie est déséquilibrée : Equities et FX & Commodities portent plus de trades que Credit
--    - notionnel : log-normal, médiane d'environ 2 millions USD
--    - delta : PnL en USD pour +1 % sur le facteur de risque ; vega : pour +1 point de volatilité ;
--      curvature : PnL d'un mouvement de 1 % que le delta n'explique pas, net de l'érosion d'une
--      journée type. Options uniquement pour les deux derniers.
--    - vecteur de PnL : delta x choc + curvature x (choc^2 - typique^2) + vega x choc de vol + une part propre
--      au trade, dans chacun des 250 scénarios. Pour 1 000 scénarios, générer 1 004 chocs en
--      section 3 et remplacer 250 par 1000 ci-dessous.
CREATE OR REPLACE VIEW cib_risk.generate_positions AS
WITH
    {first_trade:UInt64} + number                                                  AS t,
    toDate({as_of:String})                                                         AS d,
    risk_off(d)                                                                    AS o,
    risk_unif(cityHash64(t, 'line'))                                               AS u_line,
    risk_unif(cityHash64(t, 'desk'))                                               AS u_desk,
    risk_unif(cityHash64(t, 'entity'))                                             AS u_entity,
    toUInt16(  25 * multiIf(u_line < 0.34, 0, u_line < 0.60, 1, u_line < 0.86, 2, 3)
             +  5 * multiIf(u_desk < 0.32, 0, u_desk < 0.57, 1, u_desk < 0.77, 2, u_desk < 0.91, 3, 4)
             +      multiIf(u_entity < 0.38, 0, u_entity < 0.64, 1, u_entity < 0.82, 2, u_entity < 0.93, 3, 4)) AS b,
    dictGet('cib_risk.dict_book', 'class_idx', b)                                  AS main_class,
    dictGet('cib_risk.dict_book', 'instruments', b)                                AS instrs,
    risk_unif(cityHash64(t, 'instrument'))                                         AS u_instr,
    multiIf(u_instr < 0.45, 1, u_instr < 0.72, 2, 3)                               AS i_instr,
    i_instr = 3                                                                    AS is_option,
    --  quatre trades sur cinq portent la classe de risque principale de leur desk, le cinquième une autre
    if(cityHash64(t, 'cross') % 5 = 0, toUInt8(cityHash64(t, 'class') % 5), main_class) AS c,
    toUInt16(c * 100 + 1 + toUInt16(100 * pow(risk_unif(cityHash64(t, 'factor')), 1.5))) AS rf,
    dictGet('cib_risk.dict_risk_factor', 'daily_vol_pct', rf)                      AS vol,
    round(exp(14.7 + 1.1 * risk_norm(cityHash64(t, 'size'))), -3)                  AS notional,
    --  un desk penche d'un côté sur sa classe principale : 56 % de ses trades vont dans son sens
    if(cityHash64(t, 'side') % 100 < 50 + 6 * dictGet('cib_risk.dict_book', 'direction', b) * (c = main_class), 1, -1) AS side,
    round(side * notional * 0.01 * (0.0012 + 0.011 * risk_unif(cityHash64(t, 'delta')))
          * (1 + 0.03 * risk_norm(cityHash64(t, d, 'drift')))                       -- le trade dérive un peu chaque jour
          * (1 + 0.10 * risk_norm(cityHash64(b, d, 'book drift'))), 2)             -- et son book est renforcé ou allégé
                                                                                   AS delta,
    round(is_option * notional * 0.0001 * risk_norm(cityHash64(t, 'vega')), 2)     AS vega,
    round(is_option * abs(delta) * 0.12 * if(cityHash64(t, 'gamma') % 3 = 0, -1, 1), 2) AS curvature,
    0.4 * abs(delta) * vol                                                         AS specific
SELECT
    d                                                                              AS as_of_date,
    dictGet('cib_risk.dict_book', 'legal_entity', b)                               AS legal_entity,
    dictGet('cib_risk.dict_book', 'business_line', b)                              AS business_line,
    dictGet('cib_risk.dict_book', 'desk', b)                                       AS desk,
    dictGet('cib_risk.dict_book', 'book', b)                                       AS book,
    concat('CP', leftPad(toString(1 + toUInt32(5000 * pow(risk_unif(cityHash64(t, 'cpty')), 2))), 5, '0')) AS counterparty_id,
    t                                                                              AS trade_id,
    dictGet('cib_risk.dict_book', 'asset_class', b)                                AS asset_class,
    instrs[i_instr]                                                                AS instrument,
    ['USD', 'EUR', 'GBP', 'JPY', 'CHF', 'CAD', 'AUD', 'HKD', 'SGD', 'CNH']
        [1 + toUInt8(10 * pow(risk_unif(cityHash64(t, 'ccy')), 2.4))]              AS currency,
    ['GIRR', 'CSR', 'EQ', 'FX', 'COMM'][c + 1]                                     AS risk_factor_class,
    rf                                                                             AS risk_factor_id,
    notional                                                                       AS notional_usd,
    round(notional * 0.02 * risk_norm(cityHash64(t, d, 'mtm')), 2)                 AS mtm_usd,
    delta                                                                          AS delta_usd,
    vega                                                                           AS vega_usd,
    curvature                                                                      AS curvature_usd,
    arrayMap((m, v, a) -> toFloat32(round(delta * m + curvature * (m * m - vol * vol) + vega * v + specific * risk_norm(cityHash64(t, a)))),
             arraySlice(dictGet('cib_risk.dict_risk_factor', 'shocks', rf), 1 + o, 250),
             arraySlice(dictGet('cib_risk.dict_risk_factor', 'vol_shocks', rf), 1 + o, 250),
             range(1 + o, 251 + o))                                                AS pnl_vector,
    toDateTime64(d, 3) + INTERVAL 18 HOUR                                          AS version_ts,
    toUInt8(0)                                                                     AS is_deleted
FROM numbers_mt({trades:UInt64})
SETTINGS max_block_size = 8192;

--  Les mêmes positions en messages JSON, comme un moteur de risque les publie (le chemin streaming).
CREATE OR REPLACE VIEW cib_risk.generate_messages AS
SELECT
    now64(3)  AS received_at,
    formatRowNoNewline('JSONEachRow', as_of_date, legal_entity, business_line, desk, book, counterparty_id, trade_id,
              asset_class, instrument, currency, risk_factor_class, risk_factor_id,
              notional_usd, mtm_usd, delta_usd, vega_usd, curvature_usd, pnl_vector, is_deleted) AS payload
FROM cib_risk.generate_positions(as_of = {as_of:String}, first_trade = {first_trade:UInt64}, trades = {trades:UInt64});


-- ---------------------------------------------------------------------
--  POINT DE CONTRÔLE 0/6
-- ---------------------------------------------------------------------
SELECT
    (SELECT count() FROM cib_risk.scenario) = 254 ? 'OK' : 'KO'                                      AS scenarios_254,
    (SELECT count() FROM cib_risk.risk_factor) = 500 ? 'OK' : 'KO'                                   AS risk_factors_500,
    (SELECT uniqExact(book) = 100 AND uniqExact(desk) = 20 FROM cib_risk.book_ref) ? 'OK' : 'KO'     AS books_100_desks_20,
    (SELECT length(pnl_vector) FROM cib_risk.generate_positions(as_of = '2026-12-04', first_trade = 1, trades = 1)) = 250 ? 'OK' : 'KO' AS vectors_250,
    (SELECT isValidJSON(payload) FROM cib_risk.generate_messages(as_of = '2026-12-04', first_trade = 1, trades = 1)) ? 'OK' : 'KO'      AS messages_are_json;

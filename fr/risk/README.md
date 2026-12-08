# Risque de marché sur ClickHouse : un workshop pour ceux qui connaissent les cubes en mémoire

English version: [en/risk/README.md](../../en/risk/README.md).

Un parcours hands-on pour les ingénieurs et consultants qui ont construit de l'analytique de risque de marché sur un cube OLAP en mémoire (ActivePivot / Atoti Server) et veulent voir comment le même cas d'usage se modélise, se calcule et s'expose sur ClickHouse.

Le cas d'usage est le classique « cube VaR-ES » : un moteur de risque produit, pour chaque position et chaque date d'arrêté, ses sensibilités et un **vecteur de PnL** (le PnL de la position dans chaque scénario historique). La Value-at-Risk et l'Expected Shortfall se lisent sur les vecteurs **après** les avoir sommés au niveau que l'utilisateur regarde.

Tout est généré en SQL dans votre propre service ClickHouse : rien à télécharger, et les mêmes chiffres pour tous les participants.

Le code SQL est identique à la version anglaise ; seuls les commentaires sont traduits. Les noms de tables, de colonnes et les libellés renvoyés par les requêtes restent en anglais.

## Ce qu'il y a dans les données

| | |
|---|---|
| Banque | « Atlas CIB », 5 entités légales |
| Hiérarchie | entité légale (5), business line (4) > desk (20) > book (100), stockée dans chaque ligne |
| Autres attributs | 5 000 contreparties, 10 devises, instrument, classe d'actifs, classe de risque FRTB, 500 facteurs de risque |
| Mesures scalaires | `notional_usd`, `mtm_usd`, `delta_usd`, `vega_usd`, `curvature_usd` |
| Vecteurs de PnL | `Array(Float32)`, 250 scénarios historiques à 1 jour en USD, avec une semaine de stress simulée |
| Volume | 5 dates ouvrées × 2 000 000 positions = 10 millions de lignes, 2,5 milliards de PnL de scénario, environ 5 Gio sur disque |
| Chemin bronze | 3 × 100 000 messages JSON à travers bronze, silver et gold ; puis 2 000 messages toutes les 10 secondes |
| Changements | 250 000 amendements et annulations en versions de ligne ; un re-run d'une date |

Ordres de grandeur sur le périmètre complet : 8 700 milliards USD de notionnel, une VaR 99 % de la banque d'environ 52 à 57 millions USD selon la date, et un bénéfice de diversification d'environ un tiers entre les 20 desks.

Les vecteurs de PnL sont construits à partir des sensibilités : `delta × choc + curvature × (choc² − typique²) + vega × choc de vol`, plus une part propre au trade. Les facteurs de risque d'une classe bougent ensemble et toutes les classes partagent une composante de marché, donc les vecteurs sont corrélés. Deux simplifications : chaque position a un seul facteur de risque, et son PnL est cette approximation delta-vega-curvature, pas une réévaluation complète.

## Une ligne, en clair

Une ligne de `cib_risk.market_risk_positions` est une position : un trade de la banque, valorisé à une date.

| | Colonnes | Ce que ça dit |
|---|---|---|
| Où | `legal_entity`, `business_line`, `desk`, `book`, `counterparty_id` | qui porte le trade, et face à qui |
| Quoi | `instrument`, `currency`, `asset_class`, `risk_factor_class` | le type de contrat, et ce qui fait le plus bouger sa valeur |
| Taille | `notional_usd`, `mtm_usd` | la taille du contrat, et ce qu'il vaut aujourd'hui |
| Réaction | `delta_usd`, `vega_usd`, `curvature_usd` | gain ou perte pour +1 % de marché, pour +1 point de volatilité, et la part non linéaire |
| Et si | `pnl_vector` (250 nombres) | gain ou perte si le marché bougeait demain comme il l'a fait chacun des 250 derniers jours ouvrés |

La VaR 99 % se lit sur les vecteurs : sommer les vecteurs des positions d'un desk (ou d'un book, ou de la banque), puis prendre le 3e pire des 250 jours. L'ES 97,5 % est la moyenne des 6 pires.

## Le pipeline

```
moteur de risque ──JSON──> BRONZE cib_risk.position_messages        le message tel que reçu
                              │  vue matérialisée : parse, valide
                              ├──> cib_risk.rejected_messages        avec le motif
                              v
                           SILVER cib_risk.market_risk_positions     une ligne par position, ReplacingMergeTree
                              │  vue matérialisée : sumForEachState, moins les versions annulées
                              v
                           GOLD   cib_risk.book_risk_agg             un vecteur sommé par book et classe de risque
                              │  vues
                              v
                           KPIs   cib_risk.book_risk, cib_risk.desk_report, cib_risk.kpi_history
```

Les deux vues matérialisées s'exécutent dans l'INSERT : quand un INSERT dans bronze rend la main, les KPIs l'incluent déjà.

## Les fichiers

À exécuter dans l'ordre dans la console SQL d'un service ClickHouse Cloud (ou de tout ClickHouse récent).

| Fichier | Durée | Ce qu'il montre |
|---|---|---|
| `00_setup.sql` | tel quel | Scénarios, facteurs de risque, hiérarchie de booking, mesures, générateurs |
| `01_bronze_silver_gold.sql` | 15 min | Les trois couches et les deux vues matérialisées ; 300 000 messages ; les rejets ; les premiers KPIs depuis gold |
| `02_storage_and_vectors.sql` | 5 min | Ce que coûtent les colonnes sur disque, les partitions par date d'arrêté, la clé de tri. Optionnel : fonctions de tableaux |
| `03_var_es_at_any_level.sql` | 20 min | VaR et ES à tout niveau avec `sumForEach`, sous-totaux, diversification, VaR incrémentale et composante, ouverture des scénarios, window functions. Optionnel : sensibilités par classe de risque |
| `04_scale.sql` | 15 min | 10 millions de positions en une instruction ; les mêmes questions depuis silver et depuis gold, mesurées dans le query log |
| `05_realtime_whatif_adjustments.sql` | 20 min | KPIs live sur un flux de 10 secondes, 250 000 amendements avec `ReplacingMergeTree` et `FINAL`, what-if à la requête. Optionnel : re-run d'une date, ajustements de sign-off |
| `06_serving_and_security.sql` | 10 min | Limites, une vue paramétrée comme couche sémantique, `ASOF JOIN` pour la limite en vigueur à une date, row policies |
| `07_agent.md` | optionnel | Un agent ClickHouse au-dessus des vues, et une application construite à partir d'un prompt |

**Session de deux heures :** 85 minutes de hands-on (les durées ci-dessus) et 35 minutes de slides. Les étapes marquées `(optionnel)` et `07_agent.md` sont pour après. Lancer l'`INSERT` en masse de `04_scale.sql` dès le début de la partie 4 : il tourne quelques minutes.

Chaque fichier se termine par une étape « à vous » (des questions, avec les solutions en dessous) et une requête de contrôle qui affiche `OK` pour chaque chose qui doit être vraie.

## Amendements : ce qu'il faut savoir

Silver est un `ReplacingMergeTree(version_ts, is_deleted)` : la dernière version d'un trade l'emporte, et `FINAL` la lit. Gold est une somme courante maintenue à l'insertion, il ne peut donc pas savoir seul qu'une nouvelle ligne en remplace une ancienne. Chaque changement arrive ainsi comme une image avant (l'ancienne version à nouveau, avec `is_deleted = 1`, que gold soustrait) et, pour un amendement, une image après (que gold ajoute). Le point de contrôle de la partie 5 est la réconciliation : gold doit être égal à silver lu avec `FINAL`.

Deux détails qui comptent :

- `as_of_date` est dans la clé de tri en plus de la clé de partition. `FINAL` compare les clés de tri entre partitions : sans lui, le même trade à deux dates serait traité comme deux versions d'une même ligne.
- Un trade qui change de book change de clé de tri. L'image avant, envoyée avec l'ancien book, retire l'ancienne ligne.

## En venant d'un cube en mémoire

| Cube en mémoire (ActivePivot / Atoti Server) | ClickHouse | Partie |
|---|---|---|
| Store du datastore, en mémoire | Table `ReplacingMergeTree`, sur disque ou stockage objet | 1, 2 |
| Champ vecteur | Colonne `Array(Float32)` | 1 |
| Hiérarchies et niveaux | Colonnes `LowCardinality`, `GROUP BY`, `WITH ROLLUP` | 2, 3 |
| Hiérarchie de slicing sur la date d'arrêté | `PARTITION BY as_of_date` et un filtre | 2 |
| Mesure native : somme de vecteurs | `sumForEach(pnl_vector)` | 3 |
| Post-processeur (VaR, ES) | SQL sur le vecteur sommé : `risk_var`, `risk_es` | 3 |
| Hiérarchie d'analyse sur le scénario | `ARRAY JOIN` sur le vecteur | 3 |
| Aggregate provider bitmap / leaf | Vue matérialisée incrémentale vers `AggregatingMergeTree` (gold) | 1, 4 |
| Transaction, nouvelle version d'un trade | `INSERT` atomique de versions de ligne, lues avec `FINAL` | 5 |
| Rechargement d'une date | `REPLACE PARTITION` atomique | 5 |
| Branche, what-if | Calculé à la requête sur gold ; pas de branches | 5 |
| Ajustement de sign-off | Une ligne de plus dans une table d'ajustements, fusionnée par une vue | 5 |
| Mesures nommées, habilitations | Vues, vues paramétrées ; row policies | 6 |

## Ce que ClickHouse ne fournit pas d'emblée

À dire clairement dans toute étude :

- **Pas de branches.** Il n'y a pas de version copy-on-write des données à modifier. Le what-if se fait en superposant des lignes de simulation au moment de la requête (partie 5), ce qui couvre les facteurs d'échelle et les trades candidats, mais c'est un autre design.
- **Pas de requêtes continues poussées.** Les agrégats sont tenus à jour à l'insertion ; un client réinterroge pour voir la nouvelle valeur.
- **Pas de MDX.** Les clients parlent SQL. Les tableaux croisés Excel via MDX/XMLA demandent une autre couche.
- **Les agrégats sont des sommes courantes.** Amender un trade demande une image avant et une image après, ou un échange de partition (partie 5) ; le pré-agrégat n'est pas mis à jour en place.
- **Pas de workflow intégré de sign-off ou de limites.** Le modèle de données tient en quelques tables (parties 5 et 6) ; l'interface de workflow est à construire ou à acheter.

## Garder un front Atoti au-dessus de ClickHouse

Atoti Server peut interroger des bases externes via DirectQuery, et ClickHouse fait partie des bases supportées, avec une gestion native des vecteurs par le type `Array`. Sa documentation liste ce qu'il faut respecter côté ClickHouse : uniquement des tables `MergeTree` simples (et leurs variantes Replicated ou Shared), un modèle à plat avec peu de jointures, des clés de jointure entières, et pas de time travel natif. Les branches ne sont pas disponibles en DirectQuery.

La table silver de ce workshop est à plat, mais c'est un `ReplacingMergeTree`, que cette documentation ne liste pas : une mise en place DirectQuery demanderait à côté une table `MergeTree` simple des positions courantes. Ce workshop ne teste pas DirectQuery.

Sources : [DirectQuery sur ClickHouse](https://docs.activeviam.com/engine/java-sdk/6.2/directquery/databases/clickhouse), [Vecteurs en DirectQuery](https://docs.activeviam.com/engine/java-sdk/6.2/directquery/directquery-vectors), [Versionnement des données](https://docs.activeviam.com/concepts/versions/versions.md).

## Volume

Le périmètre complet fait 10 millions de positions : 2,5 milliards de PnL de scénario et environ 5 Gio, soit à peu près 500 octets par position. Pour aller à 100 millions de lignes et plus, ajouter des dates d'arrêté ou augmenter le nombre de trades par date dans `04_scale.sql` : le générateur et le stockage sont linéaires. Pour 1 000 scénarios au lieu de 250, voir le commentaire au-dessus de `cib_risk.generate_positions` dans `00_setup.sql`.

## Conventions utilisées

- VaR 99 % : rang `floor((1 - 0.99) × 250) + 1`, le 3e pire scénario. ES 97,5 % : la moyenne des `floor(0.025 × 250)` = 6 pires. Les deux sont des fonctions SQL d'une ligne dans `00_setup.sql`.
- Les mesures sont des nombres positifs pour des pertes, en USD.
- Les vecteurs sont stockés en `Float32` et sommés en double précision.
- Delta, vega et curvature sont le type d'entrées dont part l'approche standard FRTB. Le workshop les agrège ; il ne calcule pas de charge en capital.

## Quand c'est terminé

```sql
SYSTEM STOP VIEW cib_risk.intraday_feed;
SYSTEM STOP VIEW cib_risk.kpi_snapshot;
DROP DATABASE cib_risk;   -- supprime tout ce que ce parcours a créé
```

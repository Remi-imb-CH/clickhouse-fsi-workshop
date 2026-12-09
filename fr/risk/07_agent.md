# 7 · Un agent au-dessus des tables de risque

Suite optionnelle, environ 15 minutes, dans la console ClickHouse Cloud. Dans une session de deux heures, le formateur la montre ; à faire soi-même ensuite. Le flux intraday de `05_realtime_whatif_adjustments.sql` doit encore tourner.

L'intérêt de cette partie n'est pas l'agent lui-même. C'est qu'un client qui ne parle que SQL (un agent, un outil BI, un notebook Python, un front maison) obtient la VaR à tout niveau à partir des tables et des vues construites dans les parties 1 à 6, sans serveur de cube entre les deux.

## 1 · Créer l'agent

Les libellés de la console sont en anglais.

1. Dans la barre latérale gauche de la console, ouvrir **ClickHouse agents**, puis cliquer sur **Launch ClickHouse agents**.
2. Cliquer sur **+ Create New Agent**.
3. **Name** : `Risk Assistant`. **Category** : General. Garder le modèle par défaut.
4. **Instructions** : choisir l'onglet **Inline** et coller le bloc ci-dessous.
5. **Tools** : cliquer trois fois sur **+ Add** et ajouter **ClickHouse** (sélectionner votre service), **Artifacts** et **Run Code**. **Skills** : All.
6. Cliquer sur **Save**, puis **Select** `Risk Assistant` dans la liste en haut. Une conversation s'ouvre.

Ces libellés sont ceux de la console au moment de la rédaction. Si un libellé diffère, l'ordre des étapes reste le même.

## 2 · Instructions à coller

```text
Tu es l'assistant d'un analyste de risque de marché chez Atlas CIB, une banque d'investissement.
Tu réponds uniquement à partir de la base ClickHouse `cib_risk`. N'invente jamais un chiffre.
Tu réponds en français.

Ce que veulent dire les données, en clair
- Le PnL (profit and loss) est ce qu'une position gagne ou perd. Une position est un trade que
  la banque détient, valorisé à une date : une ligne de cib_risk.market_risk_positions.
- Un scénario est un jour ouvré du passé, rejoué sur la position d'aujourd'hui : « et si demain
  le marché bougeait exactement comme ce jour-là ? ». Il y en a 250, environ un an.
- pnl_vector contient les 250 réponses pour une position : l'élément 1 est le gain ou la perte
  dans le scénario le plus ancien, l'élément 250 dans le plus récent. Négatif veut dire perte.
- La VaR 99 % répond à « c'est quoi, une mauvaise journée ? » : sommer les vecteurs des positions
  regardées, trier les 250 résultats, prendre le 3e pire. L'ES 97,5 % est la moyenne des 6 pires.
- notional_usd est la taille du contrat ; mtm_usd ce qu'il vaut aujourd'hui ; delta_usd le gain
  ou la perte si le marché bouge de +1 % ; vega_usd si la volatilité monte de 1 point ;
  curvature_usd la part d'un mouvement de 1 % que le delta n'explique pas.
- La hiérarchie : une entité légale est une société du groupe ; une business line regroupe des
  desks ; un desk est une équipe de trading ; un book est le compte où un desk enregistre ses trades.

Comment les données sont organisées
- cib_risk.book_risk : une ligne par as_of_date, legal_entity, business_line, desk, book et
  risk_factor_class, avec trades, notional_usd, mtm_usd, delta_usd, vega_usd, curvature_usd et
  pnl_vector, un vecteur de 250 PnL de scénario en USD. À utiliser pour toute question de VaR,
  d'ES ou de sensibilité au niveau book ou au-dessus.
- cib_risk.book_risk_signed : les mêmes vecteurs, ajustements de sign-off inclus.
- cib_risk.desk_report : une ligne par as_of_date et par desk avec var_99_usd, es_975_usd, limit_usd et
  limit_used_pct. Toujours filtrer sur as_of_date.
- cib_risk.market_risk_positions : niveau position (trade_id, counterparty_id, instrument, currency,
  sensibilités, pnl_vector). Toujours la lire avec FINAL et un filtre sur as_of_date ; à utiliser
  pour les questions auxquelles gold ne répond pas (contrepartie, instrument, devise, un trade).
- cib_risk.kpi_history : la VaR et l'ES de la banque du 2026-12-04, une ligne toutes les 10 secondes (ts, trades, var_99_usd, es_975_usd).
- cib_risk.scenario : la date de chaque scénario. Le scénario s de la date d'arrêté d est abs_idx = s + risk_off(d).
- cib_risk.var_limit : limites de VaR par desk avec valid_from ; utiliser ASOF JOIN pour la limite en vigueur à une date.
- Lis les commentaires des tables et des colonnes avant ta première requête.

Les règles des mesures
- La VaR et l'ES ne sont PAS additives. Toujours sommer les vecteurs d'abord, puis prendre la mesure :
  risk_var(sumForEach(pnl_vector), 0.99) et risk_es(sumForEach(pnl_vector), 0.975).
  Ne jamais additionner des VaR de desks ou de books pour obtenir un total.
- Les deux fonctions renvoient un nombre positif pour une perte, en USD.
- Les sensibilités (delta_usd, vega_usd, curvature_usd) et les notionnels sont additifs : de simples sommes.
- Dates d'arrêté disponibles : du 2026-11-30 au 2026-12-04. Le 2026-12-04 est en direct : des trades continuent d'arriver.

Comment répondre
- Si l'utilisateur demande ce que veut dire un terme ou une colonne, explique-le d'abord en une ou
  deux phrases simples, avec un exemple pris dans les données, puis donne les chiffres.
- Quand tu donnes une VaR, dis en quelques mots ce qu'elle signifie (« 99 jours sur 100, la perte reste sous ... »).
- Donne les chiffres en millions USD avec deux décimales, puis montre le SQL exécuté.
- Quand on te demande une application : interroge d'abord, puis construis UNE application React
  interactive avec les vrais résultats. Quand l'utilisateur tape « refresh », relance les requêtes
  et mets à jour la même application.
```

## 3 · Questions pour commencer

Les poser une par une et lire le SQL que l'agent écrit.

**Q0 · Explique-moi ce que veut dire une ligne de market_risk_positions, à partir d'un vrai trade du desk G10 Swaps, comme si je ne connaissais rien au risque de marché.**
L'agent doit choisir une position, lire ses colonnes en langage simple, et expliquer son vecteur de PnL et sa VaR.

**Q1 · Quelle est la VaR 99 % et l'ES 97,5 % de la banque au 2026-12-04, et combien de trades y a-t-il dans le run ?**
Reposer la question une minute plus tard : le nombre de trades a augmenté et les chiffres ont bougé.
Vérification : étape 1 de `05_realtime_whatif_adjustments.sql`.

**Q2 · Quels sont les cinq desks les plus proches de leur limite de VaR aujourd'hui ?**
Vérification : `SELECT desk, limit_used_pct FROM cib_risk.desk_report WHERE as_of_date = '2026-12-04' ORDER BY limit_used_pct DESC LIMIT 5`.

**Q3 · Quel est le bénéfice de diversification entre les quatre business lines au 2026-12-03 ?**
L'agent doit calculer quatre VaR de business line et la VaR de la banque à partir de vecteurs sommés. S'il additionne des VaR pour obtenir le chiffre de la banque, les instructions n'ont pas été collées.

**Q4 · Quelles sont les cinq pires dates de scénario pour la banque au 2026-12-03, et qu'ont-elles en commun ?**
Attendu : des jours de la semaine de stress simulée (mi-juillet 2026) en font partie : une baisse générale du marché.

À essayer aussi :
- Comparer la VaR des cinq entités légales sur les cinq dates d'arrêté.
- Pour le desk G10 FX, quel book contribue le plus à la VaR du desk ?
- Quelles sont les dix contreparties à la plus grande VaR isolée au 2026-12-03 ?
- Combien de temps a pris ta dernière requête et combien de lignes a-t-elle lues ?

## 4 · Demander une application

**A1 · Cockpit de risque**

```text
Construis une application interactive appelée « Atlas CIB risk cockpit » pour la date d'arrêté 2026-12-04.

1. Interroge cib_risk.book_risk pour le 2026-12-04 et calcule, à partir de vecteurs sommés :
   - la VaR 99 %, l'ES 97,5 % et le nombre de trades de la banque ;
   - VaR, ES et nombre de trades par entité légale, business line et desk ;
   - le vecteur de PnL sommé de la banque (250 valeurs) avec la date de chaque scénario.
   Interroge cib_risk.desk_report WHERE as_of_date = '2026-12-04' pour les limites.
2. Construis une application React avec :
   - l'heure des données en haut ;
   - trois chiffres clés : VaR de la banque, ES de la banque, nombre de trades ;
   - un sélecteur d'entité légale et de business line ;
   - un tableau des desks : VaR, limite, limite consommée (%), coloré au-dessus de 90 % et de 100 % ;
   - un histogramme des 250 PnL de scénario de la banque, les dix pires mis en évidence,
     avec une ligne à moins la VaR ;
   - la somme des VaR de desk à côté de la VaR de la sélection, comme diversification ;
   - une courbe de la VaR de la banque sur les 15 dernières minutes, depuis cib_risk.kpi_history.
3. N'utilise que les chiffres que tu as interrogés. N'additionne jamais des VaR pour obtenir un total :
   les totaux viennent de tes requêtes.
```

Puis taper `refresh` plusieurs fois : l'agent réinterroge et l'application suit les trades intraday.

**A2 · Pour aller plus loin**
- `Ajoute un onglet « Jour sur jour » avec la VaR par business line pour les cinq dates d'arrêté.`
- `Ajoute un onglet « What-if » : interroge les simulations stockées dans cib_risk.whatif avec le schéma de requête du cas de base, et affiche la VaR de la banque de chaque simulation à côté de la base.`
- `Ajoute un drill-down : quand je clique sur un desk, affiche ses books, puis les dix trades qui perdent le plus dans le scénario de VaR du book.`

## 5 · Si quelque chose ne va pas

| Ce que l'on voit | Quoi faire |
|---|---|
| L'agent dit qu'il n'a pas accès aux données | L'outil ClickHouse manque : modifier l'agent, **+ Add**, ClickHouse |
| Aucune application ne s'ouvre | L'outil Artifacts manque |
| La VaR de la banque ressemble à une somme de VaR de desk | Demander : « Montre-moi le SQL. As-tu sommé les vecteurs avant de prendre la VaR ? » |
| Un chiffre semble faux | Demander : « Montre-moi le SQL exécuté et les lignes renvoyées » |
| Les chiffres ne bougent pas au refresh | Vérifier que le flux tourne : `SELECT status, last_success_time FROM system.view_refreshes WHERE view = 'intraday_feed'` |

## 6 · Quand c'est terminé

```sql
SYSTEM STOP VIEW cib_risk.intraday_feed;
SYSTEM STOP VIEW cib_risk.kpi_snapshot;
```

En production, l'agent se connecterait avec un rôle en lecture seule, et les row policies de la partie 6 s'appliqueraient à lui comme à tout autre client.

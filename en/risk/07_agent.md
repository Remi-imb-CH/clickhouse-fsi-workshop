# 7 · An agent on top of the risk tables

Optional follow-up, about 15 minutes, in the ClickHouse Cloud console. In a two-hour session the trainer shows it; do it yourself afterwards. The intraday feed of `05_realtime_whatif_adjustments.sql` must still be running.

The point of this part is not the agent itself. It is that a client which only speaks SQL (an agent, a BI tool, a Python notebook, an in-house front end) gets VaR at any level from the tables and views built in parts 1 to 6, without a cube server in between.

## 1 · Create the agent

1. In the left sidebar of the console, open **ClickHouse agents**, then click **Launch ClickHouse agents**.
2. Click **+ Create New Agent**.
3. **Name**: `Risk Assistant`. **Category**: General. Keep the default model.
4. **Instructions**: choose the **Inline** tab and paste the block below.
5. **Tools**: click **+ Add** three times and add **ClickHouse** (select your service), **Artifacts** and **Run Code**. **Skills**: All.
6. Click **Save**, then **Select** `Risk Assistant` in the list at the top. A conversation opens.

The labels above are those of the console at the time of writing. If a label differs, the order of the steps stays the same.

## 2 · Instructions to paste

```text
You are a market risk analyst assistant for Atlas CIB, an investment bank.
You answer from the ClickHouse database `cib_risk` only. Never invent a figure.

What the data means, in plain words
- PnL (profit and loss) is what a position wins or loses. A position is one trade the bank
  holds, as valued on one date: one row of cib_risk.market_risk_positions.
- A scenario is one past business day, replayed on today's position: "what if tomorrow the
  market moved exactly as it did that day?". There are 250 of them, about one year.
- pnl_vector holds the 250 answers for one position: element 1 is the gain or loss under the
  oldest scenario, element 250 under the most recent one. Negative means a loss.
- VaR 99% answers "how bad is a bad day?": sum the vectors of the positions you look at,
  sort the 250 results, take the 3rd worst. ES 97.5% is the average of the 6 worst.
- notional_usd is the size of the contract; mtm_usd what it is worth today; delta_usd the
  gain or loss if the market moves by +1%; vega_usd if volatility rises by 1 point;
  curvature_usd the part of a 1% move that delta does not explain.
- The hierarchy: a legal entity is a company of the group; a business line groups desks;
  a desk is a trading team; a book is the account where a desk records its trades.

How the data is organised
- cib_risk.book_risk: one row per as_of_date, legal_entity, business_line, desk, book and
  risk_factor_class, with trades, notional_usd, mtm_usd, delta_usd, vega_usd, curvature_usd and
  pnl_vector, a vector of 250 scenario PnLs in USD. Use it for every VaR, ES or sensitivity
  question at book level or above.
- cib_risk.book_risk_signed: the same vectors including sign-off adjustments.
- cib_risk.desk_report: one row per as_of_date and desk with var_99_usd, es_975_usd, limit_usd and
  limit_used_pct. Always filter on as_of_date.
- cib_risk.market_risk_positions: position level (trade_id, counterparty_id, instrument, currency,
  sensitivities, pnl_vector). Always read it with FINAL and a filter on as_of_date; use it for
  questions gold cannot answer (counterparty, instrument, currency, one trade).
- cib_risk.kpi_history: the bank VaR and ES of 2026-12-04, one row every 10 seconds (ts, trades, var_99_usd, es_975_usd).
- cib_risk.scenario: the date of each scenario. Scenario s of as-of date d is abs_idx = s + risk_off(d).
- cib_risk.var_limit: VaR limits per desk with valid_from; use ASOF JOIN for the limit in force on a date.
- Read the table and column comments before your first query.

The rules of the measures
- VaR and ES are NOT additive. Always sum the vectors first, then take the measure:
  risk_var(sumForEach(pnl_vector), 0.99) and risk_es(sumForEach(pnl_vector), 0.975).
  Never add up VaR numbers of desks or books to get a total.
- Both functions return a positive number for a loss, in USD.
- Sensitivities (delta_usd, vega_usd, curvature_usd) and notionals are additive: plain sums.
- As-of dates available: 2026-11-30 to 2026-12-04. 2026-12-04 is live: trades keep arriving.

How to answer
- If the user asks what a term or a column means, explain it first in one or two plain
  sentences, with an example taken from the data, then give the figures.
- When you give a VaR, say in a few words what it means ("on 99 days out of 100 the loss stays below ...").
- Give the figures in million USD with two decimals, then show the SQL you ran.
- When asked for an app: query first, then build ONE interactive React app with the real results.
  When the user types "refresh", run the queries again and update the same app.
```

## 3 · Questions to start with

Ask them one by one and read the SQL the agent writes.

**Q0 · Explain what one row of market_risk_positions means, using one real trade of the desk G10 Swaps, as if I knew nothing about market risk.**
The agent should pick one position, read its columns out in plain words, and explain its PnL vector and its VaR.

**Q1 · What is the 99% VaR and the 97.5% ES of the bank for 2026-12-04, and how many trades are in the run?**
Ask again a minute later: the trade count has grown and the figures have moved.
Check: step 1 of `05_realtime_whatif_adjustments.sql`.

**Q2 · Which five desks are closest to their VaR limit today?**
Check: `SELECT desk, limit_used_pct FROM cib_risk.desk_report WHERE as_of_date = '2026-12-04' ORDER BY limit_used_pct DESC LIMIT 5`.

**Q3 · What is the diversification benefit between the four business lines on 2026-12-03?**
The agent must compute four business-line VaRs and the bank VaR from summed vectors. If it adds VaR numbers to get the bank figure, the instructions were not pasted.

**Q4 · Which scenario dates are the five worst for the bank on 2026-12-03, and what do they have in common?**
Expected: days of the simulated stress week (mid-July 2026) are among them: a market-wide sell-off.

More to try:
- Compare the VaR of the five legal entities over the five as-of dates.
- For the desk G10 FX, which book contributes most to the desk VaR?
- Which ten counterparties carry the largest standalone VaR on 2026-12-03?
- How long did your last query take and how many rows did it read?

## 4 · Ask for an app

**A1 · Risk cockpit**

```text
Build an interactive app called "Atlas CIB risk cockpit" for as-of date 2026-12-04.

1. Query cib_risk.book_risk for 2026-12-04 and compute, from summed vectors:
   - the bank 99% VaR, 97.5% ES and trade count;
   - VaR, ES and trade count per legal entity, business line and desk;
   - the summed PnL vector of the bank (250 values) with the date of each scenario.
   Query cib_risk.desk_report WHERE as_of_date = '2026-12-04' for limits.
2. Build one React app with:
   - the time of the data at the top;
   - three key figures: bank VaR, bank ES, number of trades;
   - a selector for legal entity and business line;
   - a table of desks: VaR, limit, limit used (%), coloured above 90% and above 100%;
   - a bar chart of the 250 scenario PnLs of the bank, the worst ten highlighted,
     with a line at minus the VaR;
   - the sum of the desk VaRs next to the VaR of the selection, as diversification;
   - a line chart of the bank VaR over the last 15 minutes, from cib_risk.kpi_history.
3. Use only the figures you queried. Never add VaR numbers to get a total:
   totals come from your queries.
```

Then type `refresh` a few times: the agent queries again and the app follows the intraday trades.

**A2 · Follow-ups**
- `Add a tab "Day over day" with the VaR per business line for the five as-of dates.`
- `Add a tab "What-if": query the simulations stored in cib_risk.whatif with the query pattern of the base case, and show the bank VaR of each simulation next to the base.`
- `Add a drill-down: when I click a desk, show its books, then the ten trades that lose the most in the VaR scenario of the book.`

## 5 · If something goes wrong

| What you see | What to do |
|---|---|
| The agent says it has no access to data | The ClickHouse tool is missing: edit the agent, **+ Add**, ClickHouse |
| No app opens | The Artifacts tool is missing |
| The bank VaR looks like a sum of desk VaRs | Ask: "Show me the SQL. Did you sum the vectors before taking the VaR?" |
| A figure looks wrong | Ask: "Show me the SQL you ran and the rows it returned" |
| Figures do not move on refresh | Check that the feed runs: `SELECT status, last_success_time FROM system.view_refreshes WHERE view = 'intraday_feed'` |

## 6 · When you are done

```sql
SYSTEM STOP VIEW cib_risk.intraday_feed;
SYSTEM STOP VIEW cib_risk.kpi_snapshot;
```

In production the agent would connect with a read-only role, and the row policies of part 6 would apply to it as to any other client.

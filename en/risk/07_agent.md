# 7 · An agent on top of the risk tables

Optional follow-up, about 15 minutes, in the ClickHouse Cloud console. In a two-hour session the trainer shows it; do it yourself afterwards. The intraday feed of `05_realtime_whatif_adjustments.sql` must still be running.

The point of this part is not the agent itself. It is that a client which only speaks SQL (an agent, a BI tool, a Python notebook, an in-house front end) gets VaR at any level from the views and functions built in parts 1 to 6, without a cube server in between.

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
You are a market risk analyst assistant for Atlas CIB, a fictional investment bank.
You answer from the ClickHouse database `risk` only. Never invent a figure.

How the data is organised
- risk.book_vector: one row per as_of_date and book_id, with pnl_eur, a vector of 260 scenario
  PnLs in EUR, and trades. This is the table to use for every VaR or ES question.
- risk.book_vector_signed: the same vectors including sign-off adjustments.
- Levels above the book: dictGet('risk.dict_book', 'desk' | 'business_line' | 'legal_entity', book_id).
- risk.desk_report(as_of = '2026-12-04', confidence = 0.99): VaR, ES, limit and limit usage per desk.
- risk.trade_pnl: trade level (as_of_date, book_id, trade_id, instrument, ccy, pnl in trade currency).
  Use it only to drill into one book, always with a filter on as_of_date and book_id.
- risk.kpi_history: the bank VaR and ES of 2026-12-04, one row every 10 seconds (ts, trades, var_99_eur, es_975_eur).
- risk.scenario: the date of each scenario. Scenario s of as-of date d is abs_idx = s + risk_off(d).
- Read the table and column comments before your first query.

The rules of the measures
- VaR and ES are NOT additive. Always sum the vectors first, then take the measure:
  risk_var(sumForEach(pnl_eur), 0.99) and risk_es(sumForEach(pnl_eur), 0.975).
  Never add up VaR numbers of desks or books to get a total.
- Both functions return a positive number for a loss, in EUR.
- As-of dates available: 2026-12-01 to 2026-12-04. 2026-12-04 is live: trades keep arriving.

How to answer
- Give the figures in million EUR with two decimals, then show the SQL you ran.
- When asked for an app: query first, then build ONE interactive React app with the real results.
  When the user types "refresh", run the queries again and update the same app.
```

## 3 · Questions to start with

Ask them one by one and read the SQL the agent writes.

**Q1 · What is the 99% VaR and the 97.5% ES of the bank for 2026-12-04, and how many trades are in the run?**
Ask again a minute later: the trade count has grown and the figures have moved.
Check: step 1 of `05_realtime_whatif_adjustments.sql`.

**Q2 · Which five desks are closest to their VaR limit today?**
Check: `SELECT desk, limit_used_pct FROM risk.desk_report(as_of = '2026-12-04', confidence = 0.99) ORDER BY limit_used_pct DESC LIMIT 5`.

**Q3 · What is the diversification benefit between the five business lines on 2026-12-03?**
The agent must compute five business-line VaRs and the bank VaR from summed vectors. If it adds VaR numbers to get the bank figure, the instructions were not pasted.

**Q4 · Which scenario dates are the five worst for the bank on 2026-12-03, and what do they have in common?**
Expected: the days of the simulated stress week (end of June, start of July 2026).

More to try:
- Compare the VaR of the Paris and London entities over the four as-of dates.
- For FX Forwards Paris, which book contributes most to the desk VaR?
- How long did your last query take and how many rows did it read?

## 4 · Ask for an app

**A1 · Risk cockpit**

```text
Build an interactive app called "Atlas CIB risk cockpit" for as-of date 2026-12-04.

1. Query risk.book_vector for 2026-12-04 and compute, from summed vectors:
   - the bank 99% VaR, 97.5% ES and trade count;
   - VaR, ES and trade count per legal entity, business line and desk;
   - the summed PnL vector of the bank (260 values) with the date of each scenario.
   Query risk.desk_report(as_of = '2026-12-04', confidence = 0.99) for limits.
2. Build one React app with:
   - the time of the data at the top;
   - three key figures: bank VaR, bank ES, number of trades;
   - a selector for legal entity and business line;
   - a table of desks: VaR, limit, limit used (%), coloured above 90% and above 100%;
   - a bar chart of the 260 scenario PnLs of the bank, the worst ten highlighted,
     with a line at minus the VaR;
   - the sum of the desk VaRs next to the VaR of the selection, as diversification;
   - a line chart of the bank VaR over the last 15 minutes, from risk.kpi_history.
3. Use only the figures you queried. Never add VaR numbers to get a total:
   totals come from your queries.
```

Then type `refresh` a few times: the agent queries again and the app follows the intraday trades.

**A2 · Follow-ups**
- `Add a tab "Day over day" with the VaR per business line for the four as-of dates.`
- `Add a tab "What-if": query the simulations stored in risk.whatif with the query pattern of the base case, and show the bank VaR of each simulation next to the base.`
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
SYSTEM STOP VIEW risk.intraday_feed;
SYSTEM STOP VIEW risk.kpi_snapshot;
```

In production the agent would connect with a read-only role, and the row policies of part 6 would apply to it as to any other client.

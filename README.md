# Team 51 — NBA Contract Valuation Engine

An interactive NBA front-office analytics platform and hybrid AI advisor built for General Managers. It combines historical player performance (2020–2026), forward aging curves (**Aging v4.1**), fair-market contract modeling (**Team 51 v10**), **2023 CBA** salary-cap rules, and a **Hybrid SQL + RAG GM Advisor** inside a single dark-theme R Shiny dashboard backed by a local DuckDB 2.0 star-schema warehouse.

---

## Core Functions (Dashboard Breakdown)

### 1. Roster Management
*High-level view of any team's 2026–27 roster, contract decisions, and multi-year payroll health.*
* **Active Roster & Decision Table:** Lists every player under contract with jersey number, position, player archetype, age, 2026–27 salary, % of cap, v10 verdict (`Undervalued`, `Fair`, `Overvalued`, `CBA-set`, or `Not enough minutes`), remaining overpay, and recommended front-office action.
* **2026–27 Cap Hit vs. Aprons:** Visualizes current payroll against the 2026–27 Salary Cap (`$165.0M`), Luxury Tax (`$200.4M`), 1st Apron (`$209.0M`), and 2nd Apron (`$221.7M`), with an optional toggle to zoom the axis to the `$148.5M` salary floor.
* **Front-Office Portfolio Summary:** Summarizes win context, rebuilding status (`<= 30` wins), total committed vs. fair value remaining, estimated luxury tax exposure, and roster action mix.
* **Multi-Year Cap Outlook (2026–27 to 2031–32):** Plots committed payroll against 5%/yr projected cap and apron lines. Hovering over any bar or dashed threshold line displays exact margins to the closest/next cap line.

### 2. Valuation Engine
*Deep-dive contract evaluation and live "what-if" salary simulator for individual players.*
* **Player Search & Profile Card:** Search any player league-wide (or filter by team) to view active salary, decision point, v10 verdict, lean badges, final call, and active caution flags (such as max-contract ceiling, defense-first, or missed-season flags).
* **Expected Salary (v10 Fair Value):** Shows modeled annual fair value, 80% prediction range, CBA max tier by Years of Service (`25% / 30% / 35%`), remaining overpay, estimated tax cost, and total dollars at stake.
* **Live Salary Slider (`$0.1M` steps):** Simulate custom contract offers (clamped to each player's CBA max) and watch three live visuals update simultaneously:
  * **Cap Hit Chart:** Toggle between **Team Cap Impact** (stacked player vs. rest-of-team payroll against 5%/yr projected thresholds) and **Pay vs. Fair Value** (simulated salary against the v10 80% fair-value band), with interactive hover tooltips.
  * **Expected Outcomes:** Displays the canonical v10 call at baseline salary (or a live simulated Year-1 verdict when the slider moves), probability bars derived from the v10 uncertainty band, and a real-time 2026–27 apron impact alert.
  * **2026–27 Tax Bracket Meter:** Vertical gauge showing how the simulated offer moves the team across Cap, Tax, 1st Apron, and 2nd Apron zones.
* **Similar Players:** Five clickable archetype comparables showing multi-year contract totals, remaining length, and similarity score—click any card to jump directly to that player.

### 3. Trade Insights
*Two-team, multi-player trade simulator checking on-court wins, contract surplus, roster fit, and CBA legality.*
* **Headline & Before vs. After Scorecard:** Compares projected 2026–27 wins (`proj_vorp * 2.7`), 3-year contract-window wins, net v10 contract value delta, payroll, cap status, and 1.5x illustrative luxury tax bills for both teams.
* **Players in the Deal & Fit Warnings:** Displays per-player salaries, fair value, projected wins, verdict badges, and automated front-office alerts (contender vs. rebuilder timeline mismatches, apron crossings, overvalued contract intake, or losing a team's only player in an archetype).
* **Multi-Year Payroll Comparison (2026–27 to 2031–32):** Faceted Before vs. After line charts with hover tooltips snapping to each season and projected threshold line.
* **2026–27 Three-Tier CBA Trade Rules Check:** Validates deals against indexed 2023 CBA salary-matching rules (`<= $8.85M` → `200% + $0.25M`; `$8.85M–$35.38M` → `Out + $9.10M`; `> $35.38M` → `125% + $0.25M`), flags 1st-apron hard-cap triggers from expanded matching, enforces strict `100%` matching over the 1st apron, and checks 2nd-apron salary-aggregation limits.

### 4. History
*Seamless bridge between historical NBA performance/payroll (2020–2026) and forward projections (2027–2032).*
* **Player Mode:** Plots historical actuals directly into forward projections—including **VORP** (with 80% aging band) and **BPM** from Aging v4.1, **Salary ($M)** and **Cap Hit (% of cap)** into v10 fair value, plus historical **Win Shares**, **Usage %**, and **True Shooting %**.
* **Team Mode:** Plots actual historical payroll (2020–2026) alongside committed future payroll (2027–2032) against historical and projected cap, tax, and apron lines.
* **Interactive Hover Tooltips:** Hovering any season displays exact historical box-score/cap context or forward projection ranges.

### 5. GM Advisor (Hybrid SQL + RAG Assistant)
*Natural-language front-office analyst that pairs exact warehouse calculations with cited methodology and CBA rules.*
* **Hybrid Architecture:** Uses read-only **DuckDB SQL** (`get_player_profile` and `query_nba_warehouse`) for exact numbers and **ChromaDB vector search** over `docs/` reference PDFs plus intact player, team, and archetype cards for model definitions and 2023 CBA clauses.
* **One-Click Dashboard Handoffs:** Click **Ask GM Advisor about player** (Valuation Engine) or **Ask GM Advisor about this trade** (Trade Insights) to automatically send the current screen's context into the chat.
* **Quick Front-Office Prompts:** Six pre-built sidebar prompts covering single-player deep dives, top-5 dollars at stake, a CLE–NYK apron trade audit, Haliburton's missed-season forecast, waived dead-money + CBA stretch rules, and v10 vs. 2023 CBA tax tiers.
* **Transparent Audit Trail & Spend Guard:** Every reply includes an expandable **View Audit Trail** drawer showing the exact SQL queries executed, row counts, retrieved sources with similarity scores, and session token/cost usage (default session cap `$0.50`).

---

## System Architecture & Pipeline Flow

```text
[1] Source Data              data/cleaned/ (6 CSVs) + data/jersey_numbers.csv
                              ├─► 5 CSVs feed both Modeling [2] & Warehouse ETL [3]
                              └─► team_tax_status.csv & jersey_numbers.csv feed Warehouse ETL [3] directly
[2] Modeling Layer           src/models/team51_aging.py + Team51_Connected_Pipeline_v10.ipynb
                              └─► exports CSVs to data/model_outputs/ and data/model_outputs/backtests/
[3] Warehouse ETL            src/warehouse/build_star_schema.py + load_jerseys.py
                              └─► builds data/nba_contracts.duckdb (5 dims, 5 core facts + bridge/backtest, 3–4 semantic views)
[4] Hybrid RAG Sidecar       src/rag/build_vector_index.py ─► data/chroma_db/
                             src/rag/advisor_agent.py + api_server.py (Starlette + Uvicorn on :8000)
[5] Interactive Frontend     app/app.R (R Shiny + bslib + ggplot2 + httr2 on :3838)
                             orchestrated on Windows via build_pipeline.ps1 & run_demo.ps1
```

| Layer | Technology | Role |
| :--- | :--- | :--- |
| **Modeling Pipeline** | Python (`scikit-learn`, `pandas`, `nbconvert`) | Aging v4.1 projections, v10 fair-pay models, conformal bands, and decision engine |
| **Canonical Warehouse** | DuckDB 2.0 (`data/nba_contracts.duckdb`) | Single source of truth (star schema + semantic views) read directly by R and Python |
| **AI Sidecar & Vector Store** | Starlette + Uvicorn (`src/rag/api_server.py`) + LlamaIndex + ChromaDB + OpenAI | Hybrid SQL + semantic retrieval serving `/health`, `/ask`, `/reset`, and `/usage` |
| **Interactive Frontend** | R Shiny (`app/app.R`) + `bslib` + `ggplot2` + `DT` | 5-tab dark-theme UI with client-side 60fps JS hover tooltips |

---

## Project Structure

```text
MSDS498/
├── app/
│   ├── app.R                      # Main 5-tab R Shiny application
│   ├── setup_r.R                  # One-time R package installer / duckdb >= 2.0.0 upgrader
│   └── fetch_jerseys.R            # Optional hoopR script to refresh data/jersey_numbers.csv
├── data/
│   ├── cleaned/                   # Source cleaned contract, salary, payroll, and cap CSVs
│   ├── model_outputs/             # Canonical v10 CSVs (player_recommendations, contract_year_values, team_summary)
│   │   ├── backtests/             # v8/v9/v10 backtest & diagnostic CSVs (incl. v10_decision_backtest.csv)
│   │   └── figures/               # Charts generated when running the v10 notebook
│   ├── jersey_numbers.csv         # Committed player jersey lookup (used by load_jerseys.py)
│   ├── nba_contracts.duckdb       # Built locally by build_star_schema.py (git-ignored)
│   └── chroma_db/                 # Built locally by build_vector_index.py (git-ignored)
├── docs/
│   ├── Connected Model v10 Methods and Results.pdf
│   └── CBA_2023_Front_Office_Reference.pdf
├── logs/
│   └── rag_usage.jsonl            # Token and cost audit log for GM Advisor queries (git-ignored)
├── src/
│   ├── models/
│   │   ├── team51_aging.py                         # Importable Aging v4.1 module
│   │   └── Team51_Connected_Pipeline_v10.ipynb     # Full connected v10 modeling & export notebook
│   ├── warehouse/
│   │   ├── build_star_schema.py   # Builds & QA-validates DuckDB star schema
│   │   └── load_jerseys.py        # Loads data/jersey_numbers.csv into dim_player_jerseys
│   └── rag/
│       ├── build_vector_index.py  # Embeds docs/ + DuckDB scouting cards into ChromaDB
│       ├── advisor_agent.py       # Hybrid SQL + RAG agent, CLI chat, and --eval suite
│       └── api_server.py          # Local Starlette/Uvicorn HTTP sidecar (port 8000)
├── .env.example                   # Template environment file (copy to .env)
├── .env                           # Local API key & overrides (create during setup; never commit)
├── build_pipeline.ps1             # One-command Windows fresh-install & pipeline builder
├── run_demo.ps1                   # One-command Windows launcher (RAG Sidecar + Shiny UI)
├── requirements.txt               # Pinned Python dependencies (runtime + notebook execution)
├── MSDS498.Rproj                  # RStudio project file
└── README.md
```

---

## Fresh Install & Onboarding (Windows)

> **Important:** Clone or extract `MSDS498` to a local folder **outside OneDrive** (e.g., `C:\Projects\MSDS498`) so cloud syncing does not lock DuckDB or ChromaDB files.

### 1. Prerequisites
* **Python 3.11** (recommended for prebuilt Windows wheels matching `requirements.txt`)
* **R 4.6+** (required for prebuilt `duckdb >= 2.0.0` CRAN Windows binaries)
* **RStudio 2026.04+** *(optional)*
* An **OpenAI API key** *(required for `build_vector_index.py` and the GM Advisor tab; all four analytical tabs work offline)*

### 2. Configure `.env`
Open PowerShell in the `MSDS498` root folder, copy the template, and add your OpenAI key:
```powershell
Copy-Item .env.example .env
notepad .env
```
Replace `OPENAI_API_KEY=sk-your-openai-api-key-here` with your real key (optional defaults: `OPENAI_MODEL=gpt-6-luna`, `OPENAI_EMBED_MODEL=text-embedding-3-small`, `OPENAI_REASONING_EFFORT=medium`, `MAX_SESSION_COST_USD=0.50`).

### 3. Build the Full Stack (One Command)
Allow local PowerShell scripts for the current session and run `build_pipeline.ps1`:
```powershell
Unblock-File -Path .\build_pipeline.ps1, .\run_demo.ps1
Set-ExecutionPolicy -Scope Process -ExecutionPolicy RemoteSigned

# Fast build (creates .venv, installs Python & R deps, builds DuckDB, loads jerseys, embeds ChromaDB)
.\build_pipeline.ps1
```

**Optional `build_pipeline.ps1` switches:**
* **`.\build_pipeline.ps1 -RunNotebook`** — Full end-to-end rebuild from `data/cleaned/`, executing `Team51_Connected_Pipeline_v10.ipynb` headlessly before building DuckDB (Section 9 diagnostic charts are skipped by default for speed).
* **`.\build_pipeline.ps1 -FetchJerseys`** — Also installs `hoopR`/`readr` and re-scrapes live 2025–26 rosters into `data/jersey_numbers.csv` (aborts safely without overwriting if NBA Stats rate-limits).
* **`.\build_pipeline.ps1 -SkipVectorIndex`** — Builds `.venv`, DuckDB, jerseys, and R packages without calling OpenAI (use this if you only want the four offline analytical tabs; launch directly with **Option B — Terminal 2** below, since `run_demo.ps1` requires `.env` and `data/chroma_db/`).

### 4. Launch the Application
**Option A — One-command launcher (recommended):**
```powershell
.\run_demo.ps1
```
`run_demo.ps1` runs preflight checks on `.venv`, `.env`, `nba_contracts.duckdb`, `chroma_db/`, and ports `8000`/`3838`, starts the Starlette/Uvicorn RAG sidecar, waits for `/health`, and opens the R Shiny dashboard at `http://127.0.0.1:3838`. Press `Ctrl+C` in PowerShell to stop both processes cleanly.

**Option B — Two-terminal manual launch:**
* **Terminal 1 (RAG Sidecar):**
  ```powershell
  .\.venv\Scripts\python.exe -m uvicorn src.rag.api_server:app --host 127.0.0.1 --port 8000
  ```
* **Terminal 2 (R Shiny App — run this alone for offline `-SkipVectorIndex` launches):**
  ```powershell
  & "C:\Program Files\R\R-4.6.2\bin\x64\Rscript.exe" --vanilla -e "shiny::runApp('app/app.R', host = '127.0.0.1', port = 3838, launch.browser = TRUE)"
  ```

---

## Running Individual Pipeline Stages *(Optional)*

Always stop `run_demo.ps1` (and close RStudio sessions using `nba_contracts.duckdb`) before rebuilding DuckDB or ChromaDB so Windows does not hold a file lock.

### Re-run the v10 Modeling Notebook Headlessly
```powershell
# Default: runs all modeling, backtests, and exports (skips Section 9 diagnostic charts)
.\.venv\Scripts\python.exe -m jupyter nbconvert --to notebook --execute `
    --ExecutePreprocessor.timeout=-1 `
    src\models\Team51_Connected_Pipeline_v10.ipynb `
    --output-dir "$env:TEMP"

# Include Section 9 diagnostic charts (writes PNGs to data/model_outputs/figures/figures_section9/)
$env:NBA_RUN_SECTION_9 = "1"
.\.venv\Scripts\python.exe -m jupyter nbconvert --to notebook --execute `
    --ExecutePreprocessor.timeout=-1 `
    src\models\Team51_Connected_Pipeline_v10.ipynb `
    --output-dir "$env:TEMP"
Remove-Item Env:NBA_RUN_SECTION_9
```

### Rebuild Warehouse, Jerseys, or Vector Index Individually
```powershell
# 1. Rebuild DuckDB star schema + run automated QA assertions
.\.venv\Scripts\python.exe src\warehouse\build_star_schema.py

# 2. Reload jersey numbers into dim_player_jerseys
.\.venv\Scripts\python.exe src\warehouse\load_jerseys.py

# 3. Rebuild ChromaDB vector index (required after changing PDFs in docs/ or rebuilding DuckDB)
.\.venv\Scripts\python.exe src\rag\build_vector_index.py
```

### Test the GM Advisor via CLI
```powershell
# Run the 6-question golden evaluation suite (aligned with the 6 Shiny quick prompts)
.\.venv\Scripts\python.exe src\rag\advisor_agent.py --eval

# Interactive terminal chat
.\.venv\Scripts\python.exe src\rag\advisor_agent.py
```

---

## Notes & Troubleshooting
* **DuckDB write lock on Windows:** If `build_star_schema.py` or `load_jerseys.py` reports a `PermissionError`, stop `run_demo.ps1` and any open R/Python processes connected to `data/nba_contracts.duckdb`, then re-run.
* **R `duckdb` version error:** `data/nba_contracts.duckdb` requires R `duckdb >= 2.0.0`. `app/setup_r.R` automatically upgrades older versions, provided R 4.6+ is installed.
* **macOS / Linux teammates:** `build_pipeline.ps1` and `run_demo.ps1` are Windows PowerShell scripts, and `requirements.txt` includes Windows-only `pywinpty==3.1.2`. On macOS/Linux, remove `pywinpty` from `requirements.txt`, create `.venv` with `python3.11 -m venv .venv`, and run the individual Python/R commands listed above.
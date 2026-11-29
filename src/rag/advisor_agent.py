"""
advisor_agent.py — Team 51 Hybrid Front-Office NBA Contract Advisor (gpt-6-luna, medium effort default)

Compatible with requirements.txt:
  llama-index-core==0.14.25, llama-index-llms-openai==0.9.0,
  llama-index-embeddings-openai==0.7.0, llama-index-vector-stores-chroma==0.6.0,
  llama-index-workflows==2.26.1, chromadb==1.5.9, duckdb==2.0.0, openai==2.54.0, tiktoken==0.14.0

Features:
  - Read-only DuckDB 2.0 Star Schema SQL queries + deterministic single-player profile tool
    (returns 2026-27 overview, year-by-year contract trajectory, and full 6-year aging forecast)
  - Persistent ChromaDB vector retrieval (PDF methodology, CBA aprons, archetypes, scouting cards)
  - SafeOpenAIResponses wrapper (strips temperature/top_p when reasoning_effort != 'none')
  - Exact token/cost tracking, max_cost_guard, runaway tool-call cap, and JSONL usage logging

Usage:
    python src/rag/advisor_agent.py                     # Interactive CLI chat (gpt-6-luna, effort=medium)
    python src/rag/advisor_agent.py --eval              # Run 6-question golden evaluation suite
    python src/rag/advisor_agent.py --effort low        # Lower reasoning effort for faster/cheaper runs
    python src/rag/advisor_agent.py --max-cost 0.25     # Override session spend cap ($USD)
"""

from __future__ import annotations

import argparse
import asyncio
import concurrent.futures
import json
import os
import re
import unicodedata
import warnings
from dataclasses import asdict, dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

import chromadb
import duckdb
import tiktoken
from dotenv import load_dotenv
from llama_index.core import Settings, VectorStoreIndex
from llama_index.core.agent.workflow import FunctionAgent
from llama_index.core.instrumentation import get_dispatcher
from llama_index.core.instrumentation.event_handlers import BaseEventHandler
from llama_index.core.instrumentation.events.base import BaseEvent
from llama_index.core.tools import FunctionTool
from llama_index.core.vector_stores import MetadataFilter, MetadataFilters
from llama_index.core.workflow import Context
from llama_index.embeddings.openai import OpenAIEmbedding
from llama_index.llms.openai import OpenAIResponses
from llama_index.vector_stores.chroma import ChromaVectorStore
from pydantic import PrivateAttr

# Silence harmless llama-index-workflows Context memory serialization warning
warnings.filterwarnings(
    "ignore",
    message="Skipping serialization of known unserializable key: memory",
)


COLLECTION_NAME = "team51_nba_knowledge"
DEFAULT_MODEL = "gpt-6-luna"
DEFAULT_EMBED_MODEL = "text-embedding-3-small"
DEFAULT_REASONING_EFFORT = "medium"
MIN_SIMILARITY_SCORE = 0.45

FORBIDDEN_SQL = re.compile(
    r"\b(DROP|DELETE|INSERT|UPDATE|ALTER|CREATE|TRUNCATE|ATTACH|DETACH|COPY|PRAGMA|EXPORT|IMPORT|LOAD|INSTALL|CALL|SET)\b"
    r"|\b(read_csv|read_csv_auto|read_parquet|read_json|read_json_auto|read_text|read_blob|glob|duckdb_secrets)\s*\(",
    re.IGNORECASE,
)
SQL_TOKEN_RE = re.compile(r"'(?:''|[^'])*'|/\*.*?\*/|--[^\n]*", re.DOTALL)

# Standard USD pricing per 1M tokens: (input_rate, output_rate)
MODEL_PRICING_PER_1M: dict[str, tuple[float, float]] = {
    "gpt-6-luna": (0.10, 0.50),
    "gpt-6.1-terra": (1.00, 5.00),
    "gpt-6.1-sol": (2.00, 10.00),
    "gpt-6.2-sol": (2.00, 10.00),
    "gpt-6-sol": (2.00, 10.00),
    "gpt-6-astra": (10.00, 50.00),
    "gpt-4.1-mini": (0.40, 1.60),
    "gpt-4.1": (2.00, 8.00),
}
EMBED_PRICING_PER_1M: dict[str, float] = {
    "text-embedding-3-small": 0.02,
    "text-embedding-3-large": 0.13,
}

SYSTEM_PROMPT = """You are Team 51's Front-Office NBA Contract Advisor for NBA General Managers.
You have access to a verified DuckDB 2.0 Star Schema warehouse and a ChromaDB knowledge base containing Team 51's NBA 2023 CBA Front-Office Reference Guide, the Connected Model v10 Methods & Results report, and player/team/archetype cards.

=== STRICT GROUNDING RULES ===
1. NEVER invent, estimate, or recall salaries, cap percentages, VORP projections, payroll totals, or recommendations from pretraining memory. Always call a tool first.
2. For any single-player evaluation, call `get_player_profile` first. It already returns the player's 2026-27 overview, year-by-year contract trajectory, AND full 6-year aging forecast (2026-27 through 2031-32), so do NOT run redundant follow-up SQL for a single player's aging curve. Also call `search_methodology_and_docs(..., doc_type="methodology")` if the player carries flags (`defense-first`, `missed 2025-26`, `max deal`, `outside training experience range`) or if the user asks *why* the model scored them that way. Reserve `doc_type="all"` (or `"player_card"` / `"team_card"` / `"archetype_card"`) for fuzzy scouting lookups when you have not already pulled the player or team from DuckDB.
3. For rankings, filters, team comparisons, historical stats, or backtest lookups, write DuckDB SQL using `query_nba_warehouse`.
4. Whenever reporting a player's valuation, ALWAYS include:
   - Decision point (e.g., Expiring, Mid-contract, Extension window, Team/Player option 2027-28, CBA-set pay)
   - Committed pay vs. fair value AND the 80% uncertainty range (e.g., `overpay_M_best` to `overpay_M_worst` or `next_deal_fair_lo` to `next_deal_fair_hi`)
   - Verdict, any `lean` ("monitor, not act"), and `final_call` (plus team apron / rebuilding modifier context)
   - Every active model flag in `flags` (and explain its practical GM implication)
5. Note key Team 51 caveats when relevant: box-score models explain roughly 2/3 of salary variance and systematically understate defense-first players; luxury tax figures are a lower bound (signed contracts only); seasons are labeled by end year (`2027` = 2026-27, `2026` = 2025-26).

=== DUCKDB WAREHOUSE SCHEMA REFERENCE ===
- `vw_gm_player_overview` (456 active 2026-27 players):
  player_id, player_name, player_name_ascii, team (3-letter abbr e.g. LAL, OKC, SAC), team_full_name, conference, division,
  archetype, age_now, experience, contract_type, years_remaining, final_season_label, option_2028, decision_point, is_rfa,
  pay_2026_27_pct_cap, fair_2026_27_pct_cap, fair_2027_28_pct_cap, next_deal_fair_pct_cap, next_deal_fair_lo, next_deal_fair_hi,
  commit_total_M, fair_total_M, overpay_M (+ = overpaid, - = surplus/underpaid), overpay_M_best, overpay_M_worst,
  tax_cost_M, stake_M, verdict_basis, verdict, lean, call, team_status, rebuilding, team_note, final_call, flags,
  vorp_2026 (NULL if missed all 2025-26), vorp_last_healthy, proj_vorp_2026_27, vorp_2026_27_low, vorp_2026_27_high,
  proj_bpm_2026_27, proj_games_2026_27, missed_or_lt500_2026, missed_all_2026
  * Metric distinction: `overpay_M` is salary gap only; `stake_M` is total dollars at stake (`overpay_M + tax_cost_M` for remaining contracts, or 3-year gap for next deals). When asked for "dollars at stake", ALWAYS order by and report `stake_M` (while also showing `overpay_M` and `tax_cost_M`).
- `vw_contract_trajectory` (1,106 active contract-years 2027-2032, dead money excluded):
  player_id, player_name, player_name_ascii, team, team_full_name, season_label, season_id, option_type, not_fully_guaranteed,
  commit_M, commit_pct_cap, fair_M, fair_pct_cap, fair_lo_pct_cap, fair_hi_pct_cap,
  overpay_M, overpay_M_best, overpay_M_worst, tax_cost_M, cap_M, payroll_M,
  pricing_stat_season_id, age_in_stat_season, pricing_proj_vorp, pricing_vorp_low, pricing_vorp_high,
  pricing_proj_bpm, pricing_proj_games, pricing_proj_mpg, vorp_last_healthy, vorp_delta_vs_baseline, missed_2026
- `vw_team_cap_outlook` (30 teams x seasons 2020-2032):
  team, team_full_name, conference, division, season_label, season_id, is_future, payroll_M,
  salary_cap_M, tax_line_M, first_apron_M, second_apron_M, over_tax_line_M, over_first_apron_M, over_second_apron_M,
  tax_status ('Under tax', 'Taxpayer', 'Over 1st apron', 'Over 2nd apron'), cap_status_detail, wins_context, rebuilding,
  committed_remaining_M, fair_remaining_M, overpay_remaining_M, tax_cost_M,
  lean_overvalued, lean_undervalued, trade_candidates, extend_or_resign, let_walk_or_decline
- `fact_player_season` (3,494 historical rows 2020-2026; join dim_player on player_id, dim_archetype on archetype_id):
  player_id, season_id, team_id, archetype_id, pos, age, experience, g, mp, meets_500_mp,
  usg, ast, orb, drb, stl, blk, tov, par3, ftr, ts, ws, ws48, bpm, vorp, onoff_clipped, onoff_2yr_avg,
  salary_M, cap_pct_points, contract_type, pg_pts_per_g, pg_trb_per_g, pg_ast_per_g, pg_fg3_pct, team_wins, team_losses
- `fact_aging_projections` (3,036 rows: 506 players x stat seasons 2027-2032; join dim_player on player_id, dim_season on season_id):
  player_id, season_id, origin_season_id, years_ahead, proj_age, proj_vorp, vorp_low, vorp_high,
  proj_bpm, proj_games, proj_mpg, vorp_2026, vorp_last_healthy, vorp_delta_vs_baseline, missed_or_lt500_2026, missed_all_2026
- `fact_contract_valuations` (1,119 rows; use ONLY when asked about dead money / waived salaries via `is_dead_money = TRUE`):
  player_id, team_id, season_id, salary, commit_M, commit_pct_cap, option_type, not_fully_guaranteed, guaranteed_total,
  is_dead_money, fair_pct_cap, fair_lo_pct_cap, fair_hi_pct_cap, fair_M, overpay_M, overpay_M_best, overpay_M_worst,
  tax_cost_M, cap_M, payroll_M, missed_2026 (join dim_player on player_id, dim_team on team_id, dim_season on season_id)
- `vw_decision_backtest` (232 rows: 116 contracts signed 2022-2024 under aging vs stage1 sources; use for backtest examples)
- `dim_season` (season_id 2020-2032 cap, tax_line, first_apron, second_apron)

SQL Tip: Match players with `player_name_ascii ILIKE '%name%'`. Match teams with 3-letter codes (`team IN ('SAC', 'MEM')`) or `team_full_name ILIKE '%Sacramento%'`. Filter 2026-27 team outlook with `season_id = 2027`. For DuckDB 2.0 list lambdas, use `lambda x: ...` (not `x -> ...`).
"""


# ---------------------------------------------------------------------------
# GPT-6 Safe Responses Wrapper (Prevents HTTP 400 on temperature / top_p)
# ---------------------------------------------------------------------------

class SafeOpenAIResponses(OpenAIResponses):
    """
    OpenAI GPT-6 reasoning models reject `temperature` and `top_p` whenever
    reasoning.effort != 'none'. Strip those sampling keys defensively on all
    reasoning-enabled requests so llama-index-llms-openai==0.9.0 never hits HTTP 400.
    """

    def _get_model_kwargs(self, **kwargs: Any) -> dict[str, Any]:
        model_kwargs = super()._get_model_kwargs(**kwargs)
        effort = (self.reasoning_options or {}).get("effort")
        if self.model.startswith(("gpt-6", "gpt-5", "o")) and effort != "none":
            model_kwargs.pop("temperature", None)
            model_kwargs.pop("top_p", None)
        return model_kwargs


# ---------------------------------------------------------------------------
# Cost Guard & Token Usage Instrumentation
# ---------------------------------------------------------------------------

class BudgetExceededError(RuntimeError):
    """Raised when cumulative session cost hits max_session_cost_usd."""


@dataclass
class UsageMetrics:
    model: str
    turn_input_tokens: int = 0
    turn_cached_tokens: int = 0
    turn_output_tokens: int = 0
    turn_embed_tokens: int = 0
    turn_llm_calls: int = 0
    turn_cost_usd: float = 0.0
    session_input_tokens: int = 0
    session_output_tokens: int = 0
    session_embed_tokens: int = 0
    session_cost_usd: float = 0.0
    max_session_cost_usd: float = 0.50
    budget_remaining_usd: float = 0.50
    warning: str | None = None

    def format_line(self) -> str:
        cache_note = f" ({self.turn_cached_tokens:,} cached)" if self.turn_cached_tokens else ""
        line = (
            f"Tokens: {self.turn_input_tokens:,} in{cache_note} / {self.turn_output_tokens:,} out / "
            f"{self.turn_embed_tokens:,} emb ({self.turn_llm_calls} LLM call(s)) | "
            f"Turn: ${self.turn_cost_usd:.5f} | "
            f"Session: ${self.session_cost_usd:.5f} / ${self.max_session_cost_usd:.2f}"
        )
        return f"{line}  [!] {self.warning}" if self.warning else line


def _get_field(obj: Any, name: str, default: Any = None) -> Any:
    if obj is None:
        return default
    if isinstance(obj, dict):
        return obj.get(name, default)
    return getattr(obj, name, default)


class SessionUsageTracker:
    """Tracks per-turn and cumulative session token counts, USD spend, and budget guardrails."""

    def __init__(
        self,
        model_name: str,
        embed_model_name: str,
        max_session_cost_usd: float = 0.50,
        usage_log_path: Path | None = Path("logs/rag_usage.jsonl"),
    ) -> None:
        self.model_name = model_name
        self.embed_model_name = embed_model_name
        self.max_session_cost_usd = float(max_session_cost_usd)
        self.usage_log_path = usage_log_path
        self._enc = tiktoken.get_encoding("o200k_base")

        # Conservative uncached pricing so local guard trips at or before actual invoice
        self.in_rate, self.out_rate = MODEL_PRICING_PER_1M.get(model_name, (2.00, 10.00))
        self.emb_rate = EMBED_PRICING_PER_1M.get(embed_model_name, 0.02)

        self.session_input = 0
        self.session_output = 0
        self.session_embed = 0
        self.session_cost = 0.0
        self.reset_turn()

    def reset_turn(self) -> None:
        self.turn_input = 0
        self.turn_cached = 0
        self.turn_output = 0
        self.turn_embed = 0
        self.turn_llm_calls = 0

    def _calc_cost(self, in_tok: int, out_tok: int, emb_tok: int) -> float:
        return (
            in_tok * self.in_rate
            + out_tok * self.out_rate
            + emb_tok * self.emb_rate
        ) / 1_000_000.0

    def record_llm_usage(self, response: Any, fallback_prompt: str = "") -> None:
        raw = _get_field(response, "raw")
        usage = _get_field(raw, "usage")

        in_tok = _get_field(usage, "input_tokens")
        if in_tok is None:
            in_tok = _get_field(usage, "prompt_tokens")

        out_tok = _get_field(usage, "output_tokens")
        if out_tok is None:
            out_tok = _get_field(usage, "completion_tokens")

        details = _get_field(usage, "input_tokens_details") or _get_field(usage, "prompt_tokens_details")
        cached_tok = int(_get_field(details, "cached_tokens", 0) or 0)

        if in_tok is None:
            in_tok = len(self._enc.encode(fallback_prompt)) if fallback_prompt else 0
        if out_tok is None:
            out_text = str(_get_field(response, "text") or _get_field(_get_field(response, "message"), "content") or "")
            out_tok = len(self._enc.encode(out_text)) if out_text else 0

        in_tok, out_tok = int(in_tok), int(out_tok)
        self.turn_input += in_tok
        self.turn_cached += cached_tok
        self.turn_output += out_tok
        self.turn_llm_calls += 1

        self.session_input += in_tok
        self.session_output += out_tok
        self.session_cost += self._calc_cost(in_tok, out_tok, 0)

    def record_embedding_chunks(self, chunks: list[str]) -> None:
        emb_tok = sum(len(self._enc.encode(str(c))) for c in chunks if c)
        self.turn_embed += emb_tok
        self.session_embed += emb_tok
        self.session_cost += self._calc_cost(0, 0, emb_tok)

    def check_budget(self) -> None:
        if self.session_cost >= self.max_session_cost_usd:
            raise BudgetExceededError(
                f"Session cost guard tripped: ${self.session_cost:.4f} reached/exceeded "
                f"max_session_cost_usd=${self.max_session_cost_usd:.2f}. "
                f"Increase --max-cost / MAX_SESSION_COST_USD or start a new session."
            )

    def snapshot(self) -> UsageMetrics:
        turn_cost = self._calc_cost(self.turn_input, self.turn_output, self.turn_embed)
        remaining = max(0.0, self.max_session_cost_usd - self.session_cost)
        warn = None
        if self.session_cost >= self.max_session_cost_usd:
            warn = "Session budget cap reached; next turn will be blocked."
        elif self.session_cost >= 0.80 * self.max_session_cost_usd:
            warn = f"Approaching budget cap (${remaining:.4f} remaining)."

        return UsageMetrics(
            model=self.model_name,
            turn_input_tokens=self.turn_input,
            turn_cached_tokens=self.turn_cached,
            turn_output_tokens=self.turn_output,
            turn_embed_tokens=self.turn_embed,
            turn_llm_calls=self.turn_llm_calls,
            turn_cost_usd=turn_cost,
            session_input_tokens=self.session_input,
            session_output_tokens=self.session_output,
            session_embed_tokens=self.session_embed,
            session_cost_usd=self.session_cost,
            max_session_cost_usd=self.max_session_cost_usd,
            budget_remaining_usd=remaining,
            warning=warn,
        )

    def log_turn(self, question: str, metrics: UsageMetrics) -> None:
        if self.usage_log_path is None:
            return
        try:
            self.usage_log_path.parent.mkdir(parents=True, exist_ok=True)
            entry = {
                "timestamp_utc": datetime.now(timezone.utc).isoformat(timespec="seconds"),
                "question_preview": question[:120],
                **asdict(metrics),
            }
            with self.usage_log_path.open("a", encoding="utf-8") as fh:
                fh.write(json.dumps(entry) + "\n")
        except Exception:
            pass


class LlamaIndexUsageHandler(BaseEventHandler):
    """Bridges LlamaIndex instrumentation events to SessionUsageTracker."""

    _tracker: SessionUsageTracker = PrivateAttr()

    def __init__(self, tracker: SessionUsageTracker) -> None:
        super().__init__()
        self._tracker = tracker

    @classmethod
    def class_name(cls) -> str:
        return "Team51LlamaIndexUsageHandler"

    def handle(self, event: BaseEvent, **kwargs: Any) -> Any:
        name = event.class_name()
        if name in {"LLMChatEndEvent", "LLMCompletionEndEvent"}:
            resp = getattr(event, "response", None)
            if resp is not None:
                fallback = str(getattr(event, "prompt", "") or getattr(event, "messages", ""))
                self._tracker.record_llm_usage(resp, fallback_prompt=fallback)
        elif name == "EmbeddingEndEvent":
            chunks = getattr(event, "chunks", None) or []
            if chunks:
                self._tracker.record_embedding_chunks(chunks)


# ---------------------------------------------------------------------------
# Helpers & Result Container
# ---------------------------------------------------------------------------

def _to_ascii(text: str) -> str:
    repl = text.replace("Đ", "D").replace("đ", "d").replace("Ł", "L").replace("ł", "l")
    return unicodedata.normalize("NFKD", repl).encode("ascii", "ignore").decode("ascii").strip()


def _run_coro_sync(coro: Any) -> Any:
    """Run an async coroutine cleanly whether or not an event loop is active (CLI & async sidecar safe)."""
    try:
        asyncio.get_running_loop()
    except RuntimeError:
        return asyncio.run(coro)
    with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
        return pool.submit(asyncio.run, coro).result()


@dataclass
class AdvisorResult:
    answer: str
    sql_queries: list[dict[str, object]] = field(default_factory=list)
    retrieved_sources: list[dict[str, object]] = field(default_factory=list)
    usage: UsageMetrics | None = None


# ---------------------------------------------------------------------------
# Main Advisor Class
# ---------------------------------------------------------------------------

class GMContractAdvisor:
    """Stateful Hybrid RAG Front-Office Advisor backed by DuckDB 2.0 + ChromaDB + OpenAI."""

    def __init__(
        self,
        db_path: Path = Path("data/nba_contracts.duckdb"),
        chroma_dir: Path = Path("data/chroma_db"),
        model_name: str | None = None,
        embed_model_name: str | None = None,
        reasoning_effort: str = DEFAULT_REASONING_EFFORT,
        max_session_cost_usd: float | None = None,
        max_turn_tool_calls: int = 8,
        usage_log_path: Path | None = None,
    ) -> None:
        load_dotenv()
        if not os.getenv("OPENAI_API_KEY"):
            raise EnvironmentError("OPENAI_API_KEY is not set. Add it to your .env file.")

        # Pin o200k_base so tiktoken==0.14.0 never raises KeyError on gpt-6* model names
        Settings.tokenizer = tiktoken.get_encoding("o200k_base").encode

        self.db_path = Path(db_path)
        self.chroma_dir = Path(chroma_dir)
        self.model_name = model_name or (os.getenv("OPENAI_MODEL") or "").strip() or DEFAULT_MODEL
        self.embed_model_name = embed_model_name or (os.getenv("OPENAI_EMBED_MODEL") or "").strip() or DEFAULT_EMBED_MODEL
        self.reasoning_effort = reasoning_effort
        self.max_turn_tool_calls = int(max_turn_tool_calls)

        cap_env = (os.getenv("MAX_SESSION_COST_USD") or "").strip() or "0.50"
        budget_cap = float(max_session_cost_usd if max_session_cost_usd is not None else cap_env)

        log_env = (os.getenv("USAGE_LOG_PATH") or "logs/rag_usage.jsonl").strip()
        resolved_log = usage_log_path if usage_log_path is not None else (Path(log_env) if log_env else None)

        if not self.db_path.exists():
            raise FileNotFoundError(f"DuckDB file not found: '{self.db_path.resolve()}'. Run build_star_schema.py first.")
        if not self.chroma_dir.exists():
            raise FileNotFoundError(f"ChromaDB directory not found: '{self.chroma_dir.resolve()}'. Run build_vector_index.py first.")

        # Attach deduplicated token/cost handler to LlamaIndex root dispatcher
        self.usage_tracker = SessionUsageTracker(
            model_name=self.model_name,
            embed_model_name=self.embed_model_name,
            max_session_cost_usd=budget_cap,
            usage_log_path=resolved_log,
        )
        dispatcher = get_dispatcher()
        dispatcher.event_handlers = [
            h for h in dispatcher.event_handlers if not isinstance(h, LlamaIndexUsageHandler)
        ]
        dispatcher.add_event_handler(LlamaIndexUsageHandler(self.usage_tracker))

        # Per-turn audit logs & tool counter
        self._turn_sql: list[dict[str, object]] = []
        self._turn_sources: list[dict[str, object]] = []
        self._turn_tool_calls: int = 0

        # Load persisted ChromaDB index
        chroma_client = chromadb.PersistentClient(path=str(self.chroma_dir))
        collection = chroma_client.get_collection(COLLECTION_NAME)
        vector_store = ChromaVectorStore(chroma_collection=collection)
        embed_model = OpenAIEmbedding(model=self.embed_model_name)
        self.vector_index = VectorStoreIndex.from_vector_store(
            vector_store=vector_store,
            embed_model=embed_model,
        )

        # GPT-6 safe Responses API client (strips temperature/top_p when reasoning != 'none')
        llm_kwargs: dict[str, object] = {"model": self.model_name}
        if self.reasoning_effort and self.model_name.startswith(("gpt-6", "gpt-5", "o")):
            llm_kwargs["reasoning_options"] = {"effort": self.reasoning_effort}
        self.llm = SafeOpenAIResponses(**llm_kwargs)

        self.tools = [
            FunctionTool.from_defaults(fn=self._get_player_profile, name="get_player_profile"),
            FunctionTool.from_defaults(fn=self._query_nba_warehouse, name="query_nba_warehouse"),
            FunctionTool.from_defaults(fn=self._search_methodology_and_docs, name="search_methodology_and_docs"),
        ]
        con_check = duckdb.connect(str(self.db_path), read_only=True)
        try:
            has_backtest_view = con_check.execute("""
                SELECT COUNT(*) FROM information_schema.tables
                WHERE table_name = 'vw_decision_backtest'
            """).fetchone()[0] > 0
        finally:
            con_check.close()

        effective_prompt = SYSTEM_PROMPT
        if not has_backtest_view:
            effective_prompt = "\n".join(
                line for line in SYSTEM_PROMPT.splitlines()
                if "`vw_decision_backtest`" not in line
            )

        self.agent = FunctionAgent(
            tools=self.tools,
            llm=self.llm,
            system_prompt=effective_prompt,
        )
        self.ctx = Context(self.agent)

    def _guard_tool_execution(self) -> str | None:
        """Stop mid-turn runaway loops or budget overruns cleanly."""
        if self.usage_tracker.session_cost >= self.usage_tracker.max_session_cost_usd:
            return (
                "BUDGET GUARD STOP: Session cost cap reached. "
                "Stop calling tools and concisely summarize using the data already retrieved."
            )
        self._turn_tool_calls += 1
        if self._turn_tool_calls > self.max_turn_tool_calls:
            return (
                f"TOOL LIMIT REACHED ({self.max_turn_tool_calls} calls): "
                "Stop calling tools and synthesize the best answer from already retrieved data."
            )
        return None

    # -----------------------------------------------------------------------
    # Tool 1: Deterministic Single-Player Overview + Contract + 6-Yr Aging
    # -----------------------------------------------------------------------
    def _get_player_profile(self, player_name: str) -> str:
        """
        Look up an active 2026-27 NBA player's complete contract recommendation, 80% fair-value
        range, team apron status, flags, year-by-year contract trajectory (dead money excluded),
        AND full 6-year aging forecast (2026-27 through 2031-32 with 80% VORP bands).
        Handles accents automatically (e.g., 'Nikola Jokic' matches 'Nikola Jokić').
        """
        guard_msg = self._guard_tool_execution()
        if guard_msg:
            return guard_msg

        clean_name = _to_ascii(player_name)
        sql_overview = """
            SELECT * FROM vw_gm_player_overview
            WHERE player_name_ascii ILIKE ?
            ORDER BY stake_M DESC NULLS LAST
            LIMIT 5
        """
        con = duckdb.connect(
            str(self.db_path),
            read_only=True,
            config={"enable_external_access": "false"},
        )
        try:
            ov = con.execute(sql_overview, [f"%{clean_name}%"]).df()
            if ov.empty:
                hist = con.execute(
                    """
                    SELECT p.player_name, f.season_id, f.team_id, f.age, f.g, f.mp, f.vorp, f.bpm, f.salary_M
                    FROM fact_player_season f
                    JOIN dim_player p USING (player_id)
                    WHERE p.player_name_ascii ILIKE ?
                    ORDER BY f.season_id DESC
                    LIMIT 5
                    """,
                    [f"%{clean_name}%"],
                ).df()
                self._turn_sql.append({
                    "tool": "get_player_profile",
                    "sql": f"Lookup '{clean_name}' (historical fallback)",
                    "rows": len(hist),
                })
                if hist.empty:
                    return f"No player matching '{player_name}' found in active 2026-27 contracts or 2020-26 history."
                return "No active 2026-27 contract found. Historical seasons:\n" + hist.to_string(index=False)

            pids = ov["player_id"].tolist()
            placeholders = ", ".join(["?"] * len(pids))

            traj = con.execute(
                f"""
                SELECT player_name, team, season_label, option_type, commit_M, commit_pct_cap,
                       fair_M, fair_pct_cap, fair_lo_pct_cap, fair_hi_pct_cap,
                       overpay_M, overpay_M_best, overpay_M_worst, tax_cost_M,
                       pricing_stat_season_id, pricing_proj_vorp, pricing_vorp_low, pricing_vorp_high
                FROM vw_contract_trajectory
                WHERE player_id IN ({placeholders})
                ORDER BY player_name, season_id
                """,
                pids,
            ).df()

            aging = con.execute(
                f"""
                SELECT p.player_name, s.season_label, a.season_id, a.proj_age,
                       a.proj_vorp, a.vorp_low, a.vorp_high, a.proj_bpm, a.proj_games, a.proj_mpg,
                       a.vorp_2026, a.vorp_last_healthy, a.vorp_delta_vs_baseline,
                       a.missed_or_lt500_2026, a.missed_all_2026
                FROM fact_aging_projections a
                JOIN dim_player p USING (player_id)
                JOIN dim_season s USING (season_id)
                WHERE a.player_id IN ({placeholders})
                ORDER BY p.player_name, a.season_id
                """,
                pids,
            ).df()

            self._turn_sql.append({
                "tool": "get_player_profile",
                "sql": (
                    f"vw_gm_player_overview + vw_contract_trajectory + fact_aging_projections "
                    f"WHERE player_name_ascii ILIKE '%{clean_name}%'"
                ),
                "rows": len(ov) + len(traj) + len(aging),
            })
        finally:
            con.close()

        return (
            "=== 2026-27 PLAYER OVERVIEW & RECOMMENDATION ===\n"
            + ov.to_string(index=False)
            + "\n\n=== YEAR-BY-YEAR CONTRACT TRAJECTORY (DEAD MONEY EXCLUDED) ===\n"
            + (traj.to_string(index=False) if not traj.empty else "No active contract-years beyond 2026.")
            + "\n\n=== 6-YEAR AGING FORECAST (2026-27 TO 2031-32) ===\n"
            + (aging.to_string(index=False) if not aging.empty else "No aging projections available (incoming rookie or no qualifying minutes).")
        )

    # -----------------------------------------------------------------------
    # Tool 2: Read-Only DuckDB Text-to-SQL
    # -----------------------------------------------------------------------
    def _query_nba_warehouse(self, sql: str, max_rows: int = 35) -> str:
        """
        Execute a read-only DuckDB SQL query (SELECT or WITH only) against Team 51's Star Schema
        and return tabular results. Use for rankings, filters, team payroll/apron summaries,
        multi-player comparisons, historical stats, and 2022-24 decision backtests.
        """
        guard_msg = self._guard_tool_execution()
        if guard_msg:
            return guard_msg

        max_rows = max(1, min(int(max_rows), 100))

        cleaned = sql.strip().rstrip(";")
        # Strip single-quoted string literals and SQL comments before checking syntax guardrails
        unquoted = SQL_TOKEN_RE.sub(
            lambda m: "''" if m.group(0).startswith("'") else " ",
            cleaned,
        ).strip().rstrip(";").strip()
        if not re.match(r"^(SELECT|WITH)\b", unquoted, re.IGNORECASE):
            return "SQL Error: Only SELECT or WITH read-only queries are permitted."
        if ";" in unquoted:
            return "SQL Error: Multiple SQL statements are not permitted."
        if FORBIDDEN_SQL.search(unquoted):
            return "SQL Error: Query contains a forbidden write, system, or file-read keyword."

        con = duckdb.connect(
            str(self.db_path),
            read_only=True,
            config={"enable_external_access": "false"},
        )
        try:
            df = con.execute(cleaned).df()
        except Exception as exc:
            self._turn_sql.append({"tool": "query_nba_warehouse", "sql": cleaned, "rows": 0, "error": str(exc)})
            return f"DuckDB SQL Error: {exc}. Fix the SQL syntax/column names and retry."
        finally:
            con.close()

        total_rows = len(df)
        self._turn_sql.append({"tool": "query_nba_warehouse", "sql": cleaned, "rows": total_rows})

        if total_rows == 0:
            return "Query succeeded but returned 0 rows. Check filters (e.g., use player_name_ascii ILIKE '%...%' or 3-letter team codes)."

        truncated_note = ""
        if total_rows > max_rows:
            df = df.head(max_rows)
            truncated_note = f"\n(Showing first {max_rows} of {total_rows} rows.)"

        return df.to_string(index=False) + truncated_note

    # -----------------------------------------------------------------------
    # Tool 3: Filtered Semantic Retrieval over PDFs & Scouting Cards
    # -----------------------------------------------------------------------
    def _search_methodology_and_docs(
        self,
        query: str,
        doc_type: str = "all",
        top_k: int = 5,
    ) -> str:
        """
        Search Team 51's vector knowledge base for modeling methodology, 2023 CBA apron rules,
        7 play-style archetype definitions, v10 decision rules, backtest hit rates, model limitations
        (e.g., defense-first bias, rookie overpays, career-year regression), or fuzzy player/team scouting.

        Args:
            query: Natural-language search query.
            doc_type: Optional filter — one of 'all', 'methodology', 'player_card', 'team_card', 'archetype_card'.
                Prefer 'methodology' for model rules, flags, caveats, or CBA questions so unrelated player cards do not pad results.
            top_k: Number of passages to retrieve (default 5, max 10).
        """
        guard_msg = self._guard_tool_execution()
        if guard_msg:
            return guard_msg

        k = max(1, min(int(top_k), 10))
        valid_types = {"methodology", "player_card", "team_card", "archetype_card"}
        filters = None
        if doc_type in valid_types:
            filters = MetadataFilters(filters=[MetadataFilter(key="doc_type", value=doc_type)])

        retriever = self.vector_index.as_retriever(similarity_top_k=k, filters=filters)
        hits = retriever.retrieve(query)
        if hits:
            filtered = [h for h in hits if float(h.score or 0.0) >= MIN_SIMILARITY_SCORE]
            hits = filtered if filtered else hits[:1]

        formatted: list[str] = []
        for idx, hit in enumerate(hits, start=1):
            meta = hit.node.metadata or {}
            title = meta.get("title", "Unknown Source")
            source_file = meta.get("source_file", "unknown")
            score = round(float(hit.score or 0.0), 3)
            self._turn_sources.append({
                "title": title,
                "source_file": source_file,
                "doc_type": meta.get("doc_type", "unknown"),
                "score": score,
            })
            formatted.append(f"[{idx}] {title} (source={source_file}, score={score})\n{hit.node.get_content()}")

        return "\n\n---\n\n".join(formatted) if formatted else "No relevant documents retrieved."

    # -----------------------------------------------------------------------
    # Public Conversation Interface (CLI & Sidecar Ready)
    # -----------------------------------------------------------------------
    async def ask_async(self, question: str) -> AdvisorResult:
        self.usage_tracker.check_budget()
        self.usage_tracker.reset_turn()
        self._turn_sql = []
        self._turn_sources = []
        self._turn_tool_calls = 0

        response = await self.agent.run(user_msg=question, ctx=self.ctx)
        metrics = self.usage_tracker.snapshot()
        self.usage_tracker.log_turn(question, metrics)

        return AdvisorResult(
            answer=str(response),
            sql_queries=list(self._turn_sql),
            retrieved_sources=list(self._turn_sources),
            usage=metrics,
        )

    def ask(self, question: str) -> AdvisorResult:
        return _run_coro_sync(self.ask_async(question))

    def reset_memory(self) -> None:
        """Clear multi-turn conversation history (session spend total is preserved)."""
        self.ctx = Context(self.agent)


# ---------------------------------------------------------------------------
# Golden Smoke Test Suite & Interactive CLI (Aligned with app/app.R Quick Prompts)
# ---------------------------------------------------------------------------

GOLDEN_QUESTIONS = [
    # 1. Single-player evaluation (app.R: qp_selected — default player Evan Mobley, CLE)
    "Evaluate Evan Mobley's contract for Cleveland Cavaliers, including his 80% fair-value range, aging trajectory, and any model flags or caveats.",
    # 2. Top 5 mid-contract stake + flags & defensive caveats (app.R: qp_top5)
    "Which 5 mid-contract players have the highest dollars at stake for overpay in 2026-27+, what active model flags do they carry, and how should a GM interpret those flags alongside any v10 defensive-value caveats?",
    # 3. Proposed CLE-NYK trade + 2023 CBA aprons/matching + v10 value (app.R: qp_teams)
    "Evaluate a proposed 2026-27 trade where Cleveland sends Evan Mobley to New York for OG Anunoby. Check both teams' before-and-after 2026-27 payrolls against the luxury tax and aprons, explain which 2023 CBA salary-matching and apron rules apply, and summarize the v10 contract value impact.",
    # 4. Missed-season player trajectory & v4.1 aging risk (app.R: qp_haliburton)
    "Should Indiana be worried about Tyrese Haliburton's contract given he missed the 2025-26 season? Show his 2026-27+ committed salary vs. v10 fair value (with 80% range), his v4.1 aging forecast, and how Team 51 handles missed-season players.",
    # 5. Dead money audit + 2023 CBA stretch provision (app.R: qp_deadmoney)
    "Which teams still carry dead money on waived players in 2026-27 or later, how much total dead money is on each team's books, and how does the 2023 CBA stretch provision spread remaining protected salary after a waiver?",
    # 6. v10 decision engine verdicts/leans & 1.5x tax vs. 2023 CBA progressive brackets (app.R: qp_rules)
    "How does Team 51's v10 decision engine determine verdicts and 70% leans, and how does v10's 1.5x flat luxury tax estimate differ from the actual progressive tax brackets under the 2023 CBA starting in 2025-26?",
]


def run_eval(advisor: GMContractAdvisor) -> None:
    print(
        f"=== Running 6-Question Golden Evaluation "
        f"(model={advisor.model_name}, effort={advisor.reasoning_effort}, "
        f"cap=${advisor.usage_tracker.max_session_cost_usd:.2f}) ===\n"
    )
    for i, q in enumerate(GOLDEN_QUESTIONS, start=1):
        advisor.reset_memory()
        print(f"Q{i}: {q}")
        try:
            res = advisor.ask(q)
        except BudgetExceededError as exc:
            print(f"\n[STOPPED] {exc}\n")
            break
        print(f"\nAnswer:\n{res.answer}\n")
        print(f"  [Audit] SQL calls: {len(res.sql_queries)} | Vector hits: {len(res.retrieved_sources)}")
        for s in res.sql_queries:
            print(f"    SQL ({s['rows']} rows): {str(s['sql'])[:140].replace(chr(10), ' ')}")
        for src in res.retrieved_sources[:3]:
            print(f"    DOC ({src['score']}): {src['title']}")
        if res.usage:
            print(f"  [Usage] {res.usage.format_line()}")
        print("-" * 80)

    final_u = advisor.usage_tracker.snapshot()
    print(
        f"\n=== Eval Spend Summary ===\n"
        f"Total Input: {final_u.session_input_tokens:,} | Total Output: {final_u.session_output_tokens:,} | "
        f"Total Embed: {final_u.session_embed_tokens:,} | Total Est. Cost: ${final_u.session_cost_usd:.5f}"
    )


def run_cli(advisor: GMContractAdvisor) -> None:
    print(
        f"Team 51 NBA Contract Advisor ready "
        f"(model={advisor.model_name}, effort={advisor.reasoning_effort}, "
        f"session cap=${advisor.usage_tracker.max_session_cost_usd:.2f}). "
        f"Type 'usage', 'reset', or 'exit'.\n"
    )
    while True:
        q = input("GM > ").strip()
        if not q:
            continue
        if q.lower() in {"exit", "quit", "q"}:
            break
        if q.lower() == "reset":
            advisor.reset_memory()
            print("Conversation memory cleared (session spend total kept).\n")
            continue
        if q.lower() == "usage":
            print(advisor.usage_tracker.snapshot().format_line() + "\n")
            continue

        try:
            res = advisor.ask(q)
        except BudgetExceededError as exc:
            print(f"\n[Budget Guard] {exc}\n")
            continue

        print(f"\nAdvisor:\n{res.answer}\n")
        if res.sql_queries or res.retrieved_sources:
            print(f"[Audit: {len(res.sql_queries)} SQL call(s), {len(res.retrieved_sources)} doc hit(s)]")
            for s in res.sql_queries:
                print(f"  SQL ({s['rows']} rows): {str(s['sql']).replace(chr(10), ' ')}")
            for src in res.retrieved_sources[:3]:
                print(f"  DOC ({src['score']}): {src['title']}")
        if res.usage:
            print(f"[Usage] {res.usage.format_line()}\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Team 51 Hybrid RAG Front-Office Advisor")
    parser.add_argument("--eval", action="store_true", help="Run the 6-question golden evaluation suite")
    parser.add_argument("--model", type=str, default=None, help="Override OPENAI_MODEL (default: gpt-6-luna)")
    parser.add_argument(
        "--effort",
        type=str,
        default=DEFAULT_REASONING_EFFORT,
        choices=["none", "low", "medium", "high"],
        help="Reasoning effort (default: medium)",
    )
    parser.add_argument("--max-cost", type=float, default=None, help="Override MAX_SESSION_COST_USD from .env")
    args = parser.parse_args()

    advisor = GMContractAdvisor(
        model_name=args.model,
        reasoning_effort=args.effort,
        max_session_cost_usd=args.max_cost,
    )
    if args.eval:
        run_eval(advisor)
    else:
        run_cli(advisor)
"""
api_server.py — Local HTTP Sidecar for Team 51's Hybrid RAG GM Advisor

Uses Starlette 1.x + Uvicorn (already installed in .venv) so R Shiny can query
GMContractAdvisor over localhost without in-process R/Python DLL conflicts.

Run from project root (path\to\MSDS498):
    uvicorn src.rag.api_server:app --host 127.0.0.1 --port 8000
"""

from __future__ import annotations

import asyncio
import os
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from dataclasses import asdict
from pathlib import Path
from typing import TypedDict

from dotenv import load_dotenv
from starlette.applications import Starlette
from starlette.middleware import Middleware
from starlette.middleware.cors import CORSMiddleware
from starlette.requests import Request
from starlette.responses import JSONResponse
from starlette.routing import Route

from src.rag.advisor_agent import (
    BudgetExceededError,
    DEFAULT_MODEL,
    DEFAULT_REASONING_EFFORT,
    GMContractAdvisor,
)


class AppState(TypedDict):
    advisor: GMContractAdvisor
    lock: asyncio.Lock


@asynccontextmanager
async def lifespan(app: Starlette) -> AsyncIterator[AppState]:
    load_dotenv()
    project_root = Path(__file__).resolve().parents[2]
    db_path = Path(os.getenv("NBA_DB_PATH", str(project_root / "data" / "nba_contracts.duckdb")))
    chroma_dir = Path(os.getenv("NBA_CHROMA_DIR", str(project_root / "data" / "chroma_db")))
    effort = (os.getenv("OPENAI_REASONING_EFFORT") or "").strip() or DEFAULT_REASONING_EFFORT
    model = (os.getenv("OPENAI_MODEL") or "").strip() or DEFAULT_MODEL

    advisor = GMContractAdvisor(
        db_path=db_path,
        chroma_dir=chroma_dir,
        model_name=model,
        reasoning_effort=effort,
    )
    print(
        f"[Team 51 RAG Sidecar] Ready | model={advisor.model_name} | "
        f"effort={advisor.reasoning_effort} | cap=${advisor.usage_tracker.max_session_cost_usd:.2f}"
    )
    yield {"advisor": advisor, "lock": asyncio.Lock()}


async def health(request: Request) -> JSONResponse:
    advisor: GMContractAdvisor = request.state.advisor
    snap = advisor.usage_tracker.snapshot()
    return JSONResponse({
        "status": "ok",
        "model": advisor.model_name,
        "effort": advisor.reasoning_effort,
        "usage_line": snap.format_line(),
        "session_cost_usd": round(snap.session_cost_usd, 5),
        "max_session_cost_usd": snap.max_session_cost_usd,
    })


async def ask(request: Request) -> JSONResponse:
    advisor: GMContractAdvisor = request.state.advisor
    lock: asyncio.Lock = request.state.lock

    try:
        body = await request.json()
    except Exception:
        return JSONResponse({"error": "Invalid JSON body."}, status_code=400)
    if not isinstance(body, dict):
        return JSONResponse({"error": "JSON body must be an object."}, status_code=400)

    question = str(body.get("question", "")).strip()
    if not question:
        return JSONResponse({"error": "Missing non-empty 'question' field."}, status_code=400)

    async with lock:
        if body.get("reset", False):
            advisor.reset_memory()
        try:
            res = await advisor.ask_async(question)
            return JSONResponse({
                "answer": res.answer,
                "sql_queries": res.sql_queries,
                "retrieved_sources": res.retrieved_sources,
                "usage": asdict(res.usage) if res.usage else None,
                "usage_line": res.usage.format_line() if res.usage else "",
            })
        except BudgetExceededError as exc:
            return JSONResponse({"error": str(exc)}, status_code=429)
        except Exception as exc:
            return JSONResponse({"error": f"RAG Advisor error: {exc}"}, status_code=500)


async def reset(request: Request) -> JSONResponse:
    advisor: GMContractAdvisor = request.state.advisor
    lock: asyncio.Lock = request.state.lock
    async with lock:
        advisor.reset_memory()
        snap = advisor.usage_tracker.snapshot()
    return JSONResponse({"status": "reset", "usage_line": snap.format_line()})


async def usage(request: Request) -> JSONResponse:
    advisor: GMContractAdvisor = request.state.advisor
    snap = advisor.usage_tracker.snapshot()
    return JSONResponse({**asdict(snap), "usage_line": snap.format_line()})


app = Starlette(
    lifespan=lifespan,
    routes=[
        Route("/health", health, methods=["GET"]),
        Route("/ask", ask, methods=["POST"]),
        Route("/reset", reset, methods=["POST"]),
        Route("/usage", usage, methods=["GET"]),
    ],
    middleware=[
        Middleware(
            CORSMiddleware,
            allow_origins=[
                "http://127.0.0.1:3838",
                "http://localhost:3838",
                "http://127.0.0.1",
                "http://localhost",
            ],
            allow_methods=["GET", "POST", "OPTIONS"],
            allow_headers=["*"],
        )
    ],
)
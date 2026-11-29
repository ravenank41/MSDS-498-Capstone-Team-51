"""
build_vector_index.py — Team 51 Hybrid RAG Vector Store Builder (OpenAI + ChromaDB)

Compatible with requirements.txt:
  llama-index-core==0.14.25, llama-index-embeddings-openai==0.7.0,
  llama-index-vector-stores-chroma==0.6.0, chromadb==1.5.9,
  duckdb==2.0.0, pandas==3.1.0, tiktoken==0.14.0

Indexes:
  1. PDF methodology and CBA rules docs in docs/ (chunked with page metadata)
  2. 456 active 2026-27 player scouting cards from DuckDB vw_gm_player_overview (intact nodes)
  3. 30 team cap-outlook cards from DuckDB vw_team_cap_outlook (intact nodes)
  4. 7 modeled archetype definitions from DuckDB dim_archetype (intact nodes)

Usage:
    python src/rag/build_vector_index.py
"""

from __future__ import annotations

import argparse
import os
from pathlib import Path

import chromadb
import duckdb
import numpy as np
import pandas as pd
import tiktoken
from dotenv import load_dotenv
from llama_index.core import Document, Settings, StorageContext, VectorStoreIndex
from llama_index.core.node_parser import SentenceSplitter
from llama_index.core.schema import BaseNode, MetadataMode, TextNode
from llama_index.embeddings.openai import OpenAIEmbedding
from llama_index.vector_stores.chroma import ChromaVectorStore


COLLECTION_NAME = "team51_nba_knowledge"


# ---------------------------------------------------------------------------
# Nullable DuckDB / Pandas 3.1 Formatting Helpers
# ---------------------------------------------------------------------------

def is_true(val: object) -> bool:
    """Safely evaluate nullable DuckDB/pandas 3.1 booleans (pd.NA / None -> False)."""
    if val is None or pd.isna(val):
        return False
    return bool(val)


def fmt_val(val: object, suffix: str = "", prefix: str = "", default: str = "N/A") -> str:
    if val is None or pd.isna(val) or str(val).strip() == "":
        return default
    if isinstance(val, (bool, np.bool_)):
        return str(bool(val))
    if isinstance(val, (int, float, np.number)):
        num = float(val)
        if num < 0 and prefix:
            return f"-{prefix}{abs(num):g}{suffix}"
        return f"{prefix}{num:g}{suffix}"
    return f"{prefix}{val}{suffix}"


def fmt_int(val: object, default: str = "0") -> str:
    if val is None or pd.isna(val):
        return default
    return str(int(val))


def safe_meta(val: object, default: str = "Unknown") -> str:
    """Prevent pd.NA/None from serializing as '<NA>' or 'None' in ChromaDB metadata."""
    if val is None or pd.isna(val) or str(val).strip() == "":
        return default
    return str(val).strip()


# ---------------------------------------------------------------------------
# Node Builders
# ---------------------------------------------------------------------------

def load_doc_nodes(docs_dir: Path, chunk_size: int = 700, chunk_overlap: int = 100) -> list[BaseNode]:
    """Read all PDF (via pypdf) and .md/.txt docs in docs/ and split into metadata-tagged nodes."""
    pdf_paths = sorted(docs_dir.glob("*.pdf"))
    text_paths = sorted(list(docs_dir.glob("*.md")) + list(docs_dir.glob("*.txt")))

    if not pdf_paths and not text_paths:
        raise FileNotFoundError(f"No .pdf, .md, or .txt files found in '{docs_dir.resolve()}'.")

    docs: list[Document] = []

    if pdf_paths:
        try:
            from pypdf import PdfReader
        except ImportError as exc:
            raise ImportError(
                "PDF files found in docs/, but 'pypdf' is not installed in this venv. "
                "Install it with: pip install pypdf"
            ) from exc

        for pdf_path in pdf_paths:
            reader = PdfReader(str(pdf_path))
            for page_num, page in enumerate(reader.pages, start=1):
                text = (page.extract_text() or "").strip()
                if not text:
                    continue
                docs.append(
                    Document(
                        text=text,
                        metadata={
                            "doc_type": "methodology",
                            "source_file": pdf_path.name,
                            "page_number": page_num,
                            "title": f"{pdf_path.stem} (p. {page_num})",
                        },
                        excluded_embed_metadata_keys=["doc_type", "source_file", "page_number"],
                        excluded_llm_metadata_keys=["doc_type"],
                    )
                )

    for txt_path in text_paths:
        text = txt_path.read_text(encoding="utf-8").strip()
        if not text:
            continue
        docs.append(
            Document(
                text=text,
                metadata={
                    "doc_type": "methodology",
                    "source_file": txt_path.name,
                    "page_number": 1,
                    "title": txt_path.stem,
                },
                excluded_embed_metadata_keys=["doc_type", "source_file", "page_number"],
                excluded_llm_metadata_keys=["doc_type"],
            )
        )

    splitter = SentenceSplitter(chunk_size=chunk_size, chunk_overlap=chunk_overlap)
    nodes = splitter.get_nodes_from_documents(docs)
    print(
        f"  Docs loaded: {len(pdf_paths)} PDF(s), {len(text_paths)} text/md file(s), "
        f"{len(docs)} pages/docs -> {len(nodes)} chunks"
    )
    return nodes


def build_player_card_nodes(con: duckdb.DuckDBPyConnection) -> list[TextNode]:
    """Generate 1 intact TextNode per active 2026-27 contract player from vw_gm_player_overview."""
    df = con.execute("SELECT * FROM vw_gm_player_overview ORDER BY player_name_ascii").df()
    nodes: list[TextNode] = []

    for _, r in df.iterrows():
        option_txt = f"2027-28 Option: {r['option_2028']}" if pd.notna(r["option_2028"]) else "No 2027-28 option"
        lean_txt = f" ({r['lean']})" if pd.notna(r["lean"]) else ""
        rfa_txt = " [Restricted Free Agent next summer]" if is_true(r["is_rfa"]) else ""
        note_txt = f" | Team Modifier Note: {r['team_note']}" if pd.notna(r["team_note"]) else ""
        flags_txt = safe_meta(r["flags"], default="None")

        if is_true(r["missed_all_2026"]):
            vorp_baseline = f"Missed all of 2025-26 (last healthy 2024-25 VORP: {fmt_val(r['vorp_last_healthy'])})"
        elif is_true(r["missed_or_lt500_2026"]):
            vorp_baseline = (
                f"Played <500 min in 2025-26 (2025-26 VORP: {fmt_val(r['vorp_2026'])}; "
                f"projected from 2024-25 healthy baseline VORP: {fmt_val(r['vorp_last_healthy'])})"
            )
        elif pd.isna(r["proj_vorp_2026_27"]):
            vorp_baseline = "No 2025-26 NBA minutes / unprojected (incoming rookie or inactive)"
        else:
            vorp_baseline = f"2025-26 VORP: {fmt_val(r['vorp_2026'])}"

        text = (
            f"Player Scouting & Contract Card: {safe_meta(r['player_name'])} ({safe_meta(r['player_name_ascii'])}) — "
            f"{safe_meta(r['team_full_name'])} ({safe_meta(r['team'])}, {safe_meta(r['conference'])} Conference).\n"
            f"Profile: Archetype={safe_meta(r['archetype'])} | Age={fmt_val(r['age_now'])} | "
            f"Experience={fmt_val(r['experience'])} yrs | Contract Type={safe_meta(r['contract_type'])}.\n"
            f"Contract Status: {fmt_val(r['years_remaining'])} yrs remaining through {safe_meta(r['final_season_label'])} | "
            f"Decision Point={safe_meta(r['decision_point'])}{rfa_txt} | {option_txt}.\n"
            f"Valuation (% of Cap): 2026-27 Pay={fmt_val(r['pay_2026_27_pct_cap'], '%')} vs. "
            f"Fair 2026-27={fmt_val(r['fair_2026_27_pct_cap'], '%')} | Fair 2027-28={fmt_val(r['fair_2027_28_pct_cap'], '%')} | "
            f"Next-Deal Fair Avg={fmt_val(r['next_deal_fair_pct_cap'], '%')} "
            f"(80% range: {fmt_val(r['next_deal_fair_lo'], '%')}–{fmt_val(r['next_deal_fair_hi'], '%')}).\n"
            f"Dollars & Tax ($M): Committed Total={fmt_val(r['commit_total_M'], 'M', '$')} vs. "
            f"Fair Total={fmt_val(r['fair_total_M'], 'M', '$')} | Overpay={fmt_val(r['overpay_M'], 'M', '$')} "
            f"(80% range: {fmt_val(r['overpay_M_best'], 'M', '$')} best-case to "
            f"{fmt_val(r['overpay_M_worst'], 'M', '$')} worst-case) | "
            f"Est. Luxury Tax Cost (lower bound)={fmt_val(r['tax_cost_M'], 'M', '$')} | "
            f"Dollars at Stake={fmt_val(r['stake_M'], 'M', '$')}.\n"
            f"Aging Trajectory: {vorp_baseline} | 2026-27 Projected VORP={fmt_val(r['proj_vorp_2026_27'])} "
            f"(80% range: {fmt_val(r['vorp_2026_27_low'])} to {fmt_val(r['vorp_2026_27_high'])}) | "
            f"Projected BPM={fmt_val(r['proj_bpm_2026_27'])} | Projected Games={fmt_val(r['proj_games_2026_27'])}.\n"
            f"Decision Engine Call: Basis={safe_meta(r['verdict_basis'])} | Verdict={safe_meta(r['verdict'])}{lean_txt} | "
            f"Base Call={safe_meta(r['call'])} | Final Call={safe_meta(r['final_call'])}.\n"
            f"Team Context: {safe_meta(r['team_status'])} | Rebuilding={is_true(r['rebuilding'])}{note_txt}.\n"
            f"Model Flags & Caveats: {flags_txt}."
        )

        nodes.append(
            TextNode(
                text=text,
                id_=f"player_card_{safe_meta(r['player_id'])}",
                metadata={
                    "doc_type": "player_card",
                    "source_file": "nba_contracts.duckdb:vw_gm_player_overview",
                    "title": f"Player Card: {safe_meta(r['player_name'])} ({safe_meta(r['team'])})",
                    "player_id": safe_meta(r["player_id"]),
                    "player_name_ascii": safe_meta(r["player_name_ascii"]),
                    "team": safe_meta(r["team"]),
                    "archetype": safe_meta(r["archetype"]),
                    "decision_point": safe_meta(r["decision_point"]),
                    "verdict": safe_meta(r["verdict"]),
                    "final_call": safe_meta(r["final_call"]),
                },
                excluded_embed_metadata_keys=[
                    "doc_type", "source_file", "player_id", "player_name_ascii",
                    "team", "archetype", "decision_point", "verdict", "final_call",
                ],
                excluded_llm_metadata_keys=["doc_type", "player_id"],
            )
        )

    print(f"  Player cards built: {len(nodes)}")
    return nodes


def build_team_card_nodes(con: duckdb.DuckDBPyConnection) -> list[TextNode]:
    """Generate 1 intact TextNode per NBA team combining 2026-27 cap summary & key players."""
    teams_df = con.execute("""
        SELECT * FROM vw_team_cap_outlook
        WHERE season_id = 2027
        ORDER BY team
    """).df()

    future_df = con.execute("""
        SELECT team, season_label, payroll_M, tax_status
        FROM vw_team_cap_outlook
        WHERE season_id BETWEEN 2027 AND 2032
        ORDER BY team, season_id
    """).df()

    roster_df = con.execute("""
        SELECT team, player_name, final_call, verdict, lean, stake_M, flags
        FROM vw_gm_player_overview
        ORDER BY team, stake_M DESC NULLS LAST
    """).df()

    nodes: list[TextNode] = []
    for _, t in teams_df.iterrows():
        code = safe_meta(t["team"])
        rebuilding_flag = is_true(t["rebuilding"])

        fut_lines = [
            f"{safe_meta(r['season_label'])}: {fmt_val(r['payroll_M'], 'M', '$')} ({safe_meta(r['tax_status'])})"
            for _, r in future_df[future_df["team"] == code].iterrows()
        ]

        t_roster = roster_df[roster_df["team"] == code].dropna(subset=["stake_M"])
        top_over = t_roster[t_roster["stake_M"] > 0].head(3)
        top_under = t_roster[t_roster["stake_M"] < 0].tail(3).iloc[::-1]

        over_str = ", ".join(
            f"{safe_meta(r['player_name'])} ({safe_meta(r['final_call'])}, +${float(r['stake_M']):.1f}M)"
            for _, r in top_over.iterrows()
        ) or "None"
        under_str = ", ".join(
            f"{safe_meta(r['player_name'])} ({safe_meta(r['final_call'])}, -${abs(float(r['stake_M'])):.1f}M)"
            for _, r in top_under.iterrows()
        ) or "None"

        text = (
            f"Team Cap & Roster Outlook Card: {safe_meta(t['team_full_name'])} ({code}, "
            f"{safe_meta(t['conference'])} — {safe_meta(t['division'])}).\n"
            f"2026-27 Cap Position: Payroll={fmt_val(t['payroll_M'], 'M', '$')} | Status={safe_meta(t['tax_status'])} | "
            f"vs. Tax Line={fmt_val(t['over_tax_line_M'], 'M', '$')} | "
            f"vs. 1st Apron={fmt_val(t['over_first_apron_M'], 'M', '$')} | "
            f"vs. 2nd Apron={fmt_val(t['over_second_apron_M'], 'M', '$')}.\n"
            f"Competitive Context: 2025-26 Wins={fmt_val(t['wins_context'])} | "
            f"Rebuilding (<=30 wins)={rebuilding_flag}.\n"
            f"Remaining Contract Portfolio: Committed={fmt_val(t['committed_remaining_M'], 'M', '$')} vs. "
            f"Fair={fmt_val(t['fair_remaining_M'], 'M', '$')} | "
            f"Net Overpay={fmt_val(t['overpay_remaining_M'], 'M', '$')} | "
            f"Est. Luxury Tax Exposure={fmt_val(t['tax_cost_M'], 'M', '$')}.\n"
            f"Action Mix: Trade Candidates={fmt_int(t['trade_candidates'])} | "
            f"Extend/Re-sign Priorities={fmt_int(t['extend_or_resign'])} | "
            f"Let Walk/Decline={fmt_int(t['let_walk_or_decline'])} | "
            f"Leans (Over/Under)={fmt_int(t['lean_overvalued'])}/{fmt_int(t['lean_undervalued'])}.\n"
            f"Multi-Year Committed Payroll: {'; '.join(fut_lines)}.\n"
            f"Highest Overpay Risk Players: {over_str}.\n"
            f"Highest Surplus Value Players: {under_str}."
        )

        nodes.append(
            TextNode(
                text=text,
                id_=f"team_card_{code}",
                metadata={
                    "doc_type": "team_card",
                    "source_file": "nba_contracts.duckdb:vw_team_cap_outlook",
                    "title": f"Team Outlook: {safe_meta(t['team_full_name'])} ({code})",
                    "team": code,
                    "conference": safe_meta(t["conference"]),
                    "tax_status": safe_meta(t["tax_status"]),
                    "rebuilding": str(rebuilding_flag),
                },
                excluded_embed_metadata_keys=[
                    "doc_type", "source_file", "team", "conference", "tax_status", "rebuilding",
                ],
                excluded_llm_metadata_keys=["doc_type"],
            )
        )

    print(f"  Team cards built: {len(nodes)}")
    return nodes


def build_archetype_nodes(con: duckdb.DuckDBPyConnection) -> list[TextNode]:
    """Generate 1 intact TextNode per modeled play-style archetype from dim_archetype."""
    df = con.execute("""
        SELECT * FROM dim_archetype
        WHERE is_modeled_archetype = TRUE
        ORDER BY archetype_name
    """).df()
    nodes: list[TextNode] = []

    for _, r in df.iterrows():
        prem = r["pay_vs_curve_pct"]
        prem_txt = f"{float(prem):+.1f}% of cap vs. league production curve" if pd.notna(prem) else "N/A"
        arch_name = safe_meta(r["archetype_name"])
        text = (
            f"NBA Play-Style Archetype: {arch_name}.\n"
            f"Defining Traits: {safe_meta(r['defining_traits'], default='N/A')}\n"
            f"Market Pricing Premium (2025-26): {prem_txt}."
        )
        nodes.append(
            TextNode(
                text=text,
                id_=f"archetype_card_{fmt_int(r['archetype_id'])}",
                metadata={
                    "doc_type": "archetype_card",
                    "source_file": "nba_contracts.duckdb:dim_archetype",
                    "title": f"Archetype: {arch_name}",
                    "archetype": arch_name,
                },
                excluded_embed_metadata_keys=["doc_type", "source_file", "archetype"],
                excluded_llm_metadata_keys=["doc_type"],
            )
        )

    print(f"  Archetype cards built: {len(nodes)}")
    return nodes


# ---------------------------------------------------------------------------
# Main Index Build
# ---------------------------------------------------------------------------

def build_index(db_path: Path, docs_dir: Path, chroma_dir: Path, embed_model_name: str) -> None:
    if not os.getenv("OPENAI_API_KEY"):
        raise EnvironmentError("OPENAI_API_KEY is not set. Add it to your .env file before running.")

    # Pin o200k_base so tiktoken==0.14.0 never fails on gpt-6* token counting
    Settings.tokenizer = tiktoken.get_encoding("o200k_base").encode

    print("1/3 Reading docs/ and DuckDB Star Schema...")
    doc_nodes = load_doc_nodes(docs_dir)

    con = duckdb.connect(str(db_path), read_only=True)
    try:
        player_nodes = build_player_card_nodes(con)
        team_nodes = build_team_card_nodes(con)
        archetype_nodes = build_archetype_nodes(con)
    finally:
        con.close()

    all_nodes: list[BaseNode] = doc_nodes + player_nodes + team_nodes + archetype_nodes
    print(f"Total nodes to embed: {len(all_nodes)}")

    print(f"2/3 Pre-computing embeddings with OpenAI '{embed_model_name}' (existing ChromaDB untouched until complete)...")
    embed_model = OpenAIEmbedding(model=embed_model_name)
    texts = [node.get_content(metadata_mode=MetadataMode.EMBED) for node in all_nodes]
    embeddings = embed_model.get_text_embedding_batch(texts, show_progress=True)
    for node, emb in zip(all_nodes, embeddings):
        node.embedding = emb

    print(f"    Persisting {len(all_nodes)} embedded nodes to ChromaDB at '{chroma_dir.resolve()}'...")
    chroma_dir.mkdir(parents=True, exist_ok=True)
    chroma_client = chromadb.PersistentClient(path=str(chroma_dir))

    # Recreate collection only after all OpenAI embeddings have succeeded
    try:
        chroma_client.delete_collection(COLLECTION_NAME)
    except Exception:
        pass
    collection = chroma_client.create_collection(COLLECTION_NAME)

    vector_store = ChromaVectorStore(chroma_collection=collection)
    storage_context = StorageContext.from_defaults(vector_store=vector_store)

    index = VectorStoreIndex(
        nodes=all_nodes,
        storage_context=storage_context,
        embed_model=embed_model,
        show_progress=False,
    )

    print("3/3 Running retrieval smoke test...")
    retriever = index.as_retriever(similarity_top_k=3)
    hits = retriever.retrieve("Why are defensive bigs like Rudy Gobert and Evan Mobley flagged as overvalued?")
    for i, hit in enumerate(hits, start=1):
        print(f"  Hit {i} (score={hit.score:.3f}) -> {hit.node.metadata.get('title')}")

    print(f"\nSuccess: Persisted {collection.count()} embedded vectors to '{chroma_dir.resolve()}'.")


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Build Team 51 ChromaDB Vector Store (OpenAI Embeddings)")
    parser.add_argument("--db-path", type=Path, default=Path("data/nba_contracts.duckdb"))
    parser.add_argument("--docs-dir", type=Path, default=Path("docs"))
    parser.add_argument("--chroma-dir", type=Path, default=Path("data/chroma_db"))
    parser.add_argument(
        "--embed-model",
        type=str,
        default=os.getenv("OPENAI_EMBED_MODEL", "text-embedding-3-small"),
    )
    return parser.parse_args()


if __name__ == "__main__":
    load_dotenv()
    args = parse_args()
    build_index(
        db_path=args.db_path,
        docs_dir=args.docs_dir,
        chroma_dir=args.chroma_dir,
        embed_model_name=args.embed_model,
    )
"""
load_jerseys.py — Ingest data/jersey_numbers.csv into DuckDB (dim_player_jerseys)

Normalizes player names (ASCII + punctuation/suffix stripping) with team tie-breaking
so international accents and Jr./Sr./P.J. formatting differences match cleanly.

Usage (stop R Shiny & RAG sidecar first so DuckDB can acquire a write lock):
    python src/warehouse/load_jerseys.py
"""

from __future__ import annotations

import argparse
import re
import unicodedata
from pathlib import Path

import duckdb
import pandas as pd

SUFFIX_RE = re.compile(r"\b(jr|sr|ii|iii|iv|v)\b$")


def norm_name(text: object, strip_suffix: bool = False) -> str:
    if pd.isna(text) or text is None:
        return ""
    s = str(text).replace("Đ", "D").replace("đ", "d").replace("Ł", "L").replace("ł", "l")
    s = unicodedata.normalize("NFKD", s).encode("ascii", "ignore").decode("ascii")
    s = re.sub(r"[^a-z0-9\s]", "", s.lower())
    s = re.sub(r"\s+", " ", s).strip()
    if strip_suffix:
        s = SUFFIX_RE.sub("", s).strip()
    return s


def load_jerseys(db_path: Path, csv_path: Path) -> None:
    if not db_path.exists():
        raise FileNotFoundError(f"DuckDB file not found: {db_path.resolve()}")
    if not csv_path.exists():
        raise FileNotFoundError(
            f"Jersey CSV not found: {csv_path.resolve()}. Run app/fetch_jerseys.R first."
        )

    raw = pd.read_csv(csv_path, dtype=str)
    jcol = next((c for c in ("jersey", "num", "number", "NUM") if c in raw.columns), None)
    pcol = next((c for c in ("player", "PLAYER") if c in raw.columns), None)
    tcol = next((c for c in ("team", "abbr", "TEAM") if c in raw.columns), None)
    if not jcol or not pcol:
        raise ValueError(f"Expected player & jersey columns in {csv_path.name}; found {list(raw.columns)}")

    jdf = pd.DataFrame({
        "player_raw": raw[pcol].fillna("").str.strip(),
        "jersey_number": raw[jcol].fillna("").str.strip(),
        "team": raw[tcol].fillna("").str.strip().str.upper() if tcol else "",
    })
    jdf = jdf[(jdf["player_raw"] != "") & (jdf["jersey_number"] != "")].copy()
    jdf["name_norm"] = jdf["player_raw"].map(norm_name)
    jdf["name_base"] = jdf["player_raw"].map(lambda x: norm_name(x, strip_suffix=True))

    # Lookup maps from highest to lowest specificity
    by_name_team = dict(zip(zip(jdf["name_norm"], jdf["team"]), jdf["jersey_number"]))
    by_name = dict(zip(jdf["name_norm"], jdf["jersey_number"]))
    unique_base = jdf.drop_duplicates("name_base", keep=False)
    by_base = dict(zip(unique_base["name_base"], unique_base["jersey_number"]))

    con = duckdb.connect(str(db_path), read_only=False)
    try:
        players = con.execute("""
            SELECT p.player_id, p.player_name, p.player_name_ascii, v.team
            FROM dim_player p
            LEFT JOIN vw_gm_player_overview v USING (player_id)
        """).df()

        matched: list[tuple[str, str]] = []
        unmatched_active: list[str] = []

        for _, r in players.iterrows():
            raw_nm = r["player_name_ascii"] if pd.notna(r["player_name_ascii"]) else r["player_name"]
            nm = norm_name(raw_nm)
            base = norm_name(raw_nm, strip_suffix=True)
            tm = str(r["team"]).strip().upper() if pd.notna(r["team"]) else ""

            num = by_name_team.get((nm, tm)) or by_name.get(nm) or by_base.get(base)
            if num:
                matched.append((str(r["player_id"]), str(num)))
            elif tm:
                unmatched_active.append(f"{r['player_name']} ({tm})")

        out_df = pd.DataFrame(matched, columns=["player_id", "jersey_number"]).drop_duplicates("player_id")
        if out_df.empty:
            raise RuntimeError(
                f"0 players matched from '{csv_path.name}'. "
                "Aborting without overwriting dim_player_jerseys."
            )

        con.register("jerseys_stage", out_df)
        con.execute("""
            CREATE OR REPLACE TABLE dim_player_jerseys AS
            SELECT
                CAST(player_id AS VARCHAR) AS player_id,
                CAST(jersey_number AS VARCHAR) AS jersey_number
            FROM jerseys_stage
        """)
        con.unregister("jerseys_stage")

        active_matched = con.execute("""
            SELECT COUNT(*) FROM vw_gm_player_overview v
            JOIN dim_player_jerseys j USING (player_id)
        """).fetchone()[0]
        total_active = con.execute(
            "SELECT COUNT(*) FROM vw_gm_player_overview"
        ).fetchone()[0]
    finally:
        con.close()

    print(
        f"Loaded {len(out_df)} jersey records into dim_player_jerseys "
        f"({active_matched}/{total_active} active 2026-27 players matched)."
    )
    if unmatched_active:
        preview = ", ".join(unmatched_active[:10])
        suffix = f" ... (+{len(unmatched_active) - 10} more)" if len(unmatched_active) > 10 else ""
        print(f"Unmatched active players ({len(unmatched_active)}): {preview}{suffix}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Load jersey_numbers.csv into nba_contracts.duckdb")
    parser.add_argument("--db-path", type=Path, default=Path("data/nba_contracts.duckdb"))
    parser.add_argument("--csv-path", type=Path, default=Path("data/jersey_numbers.csv"))
    args = parser.parse_args()
    load_jerseys(args.db_path, args.csv_path)
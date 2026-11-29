"""
build_star_schema.py — Team 51 NBA Contract Valuation Warehouse (DuckDB)

Aligned with "Connected Model v10: Methods and Results".
Builds 4 Dimension tables, 5 Core Fact tables (+ bridge_missed_2026_pricing and
optional fact_decision_backtest), and 3 Pre-Joined Semantic Views (+ optional
vw_decision_backtest) in DuckDB.

Usage:
    python src/warehouse/build_star_schema.py
    python src/warehouse/build_star_schema.py --data-dir data/cleaned --model-dir data/model_outputs --db-path data/nba_contracts.duckdb
"""

from __future__ import annotations

import argparse
import sys
import unicodedata
from pathlib import Path

import duckdb
import numpy as np
import pandas as pd


# ---------------------------------------------------------------------------
# 1. Static Domain Metadata (Basketball-Reference Codes & Archetype Traits)
# ---------------------------------------------------------------------------

NBA_TEAMS: list[tuple[str, str, str, str, bool]] = [
    ("ATL", "Atlanta Hawks", "Eastern", "Southeast", False),
    ("BOS", "Boston Celtics", "Eastern", "Atlantic", False),
    ("BRK", "Brooklyn Nets", "Eastern", "Atlantic", False),
    ("CHI", "Chicago Bulls", "Eastern", "Central", False),
    ("CHO", "Charlotte Hornets", "Eastern", "Southeast", False),
    ("CLE", "Cleveland Cavaliers", "Eastern", "Central", False),
    ("DAL", "Dallas Mavericks", "Western", "Southwest", False),
    ("DEN", "Denver Nuggets", "Western", "Northwest", False),
    ("DET", "Detroit Pistons", "Eastern", "Central", False),
    ("GSW", "Golden State Warriors", "Western", "Pacific", False),
    ("HOU", "Houston Rockets", "Western", "Southwest", False),
    ("IND", "Indiana Pacers", "Eastern", "Central", False),
    ("LAC", "Los Angeles Clippers", "Western", "Pacific", False),
    ("LAL", "Los Angeles Lakers", "Western", "Pacific", False),
    ("MEM", "Memphis Grizzlies", "Western", "Southwest", False),
    ("MIA", "Miami Heat", "Eastern", "Southeast", False),
    ("MIL", "Milwaukee Bucks", "Eastern", "Central", False),
    ("MIN", "Minnesota Timberwolves", "Western", "Northwest", False),
    ("NOP", "New Orleans Pelicans", "Western", "Southwest", False),
    ("NYK", "New York Knicks", "Eastern", "Atlantic", False),
    ("OKC", "Oklahoma City Thunder", "Western", "Northwest", False),
    ("ORL", "Orlando Magic", "Eastern", "Southeast", False),
    ("PHI", "Philadelphia 76ers", "Eastern", "Atlantic", False),
    ("PHO", "Phoenix Suns", "Western", "Pacific", False),
    ("POR", "Portland Trail Blazers", "Western", "Northwest", False),
    ("SAC", "Sacramento Kings", "Western", "Pacific", False),
    ("SAS", "San Antonio Spurs", "Western", "Southwest", False),
    ("TOR", "Toronto Raptors", "Eastern", "Atlantic", False),
    ("UTA", "Utah Jazz", "Western", "Northwest", False),
    ("WAS", "Washington Wizards", "Eastern", "Southeast", False),
    ("2TM", "Multiple Teams (2 Teams)", "Multi-Team", "Multi-Team", True),
    ("3TM", "Multiple Teams (3 Teams)", "Multi-Team", "Multi-Team", True),
    ("4TM", "Multiple Teams (4 Teams)", "Multi-Team", "Multi-Team", True),
]

ARCHETYPE_META: dict[str, dict[str, object]] = {
    "Primary Creators": {
        "pay_vs_curve_pct": 5.1,
        "defining_traits": "Dominant usage, high assist volume, and high overall value metrics (BPM/VORP); central offensive hub.",
        "is_modeled_archetype": True,
    },
    "Scoring Wings": {
        "pay_vs_curve_pct": 0.6,
        "defining_traits": "Mid-to-high usage scoring with moderate efficiency and lower rebounding/playmaking than primary creators.",
        "is_modeled_archetype": True,
    },
    "3-and-D Shooters": {
        "pay_vs_curve_pct": -2.2,
        "defining_traits": "Highest three-point attempt rate, lowest usage; specialized floor spacing with reliable perimeter defense.",
        "is_modeled_archetype": True,
    },
    "Backup Playmakers": {
        "pay_vs_curve_pct": -2.8,
        "defining_traits": "High assist percentage relative to lower overall usage; specialize in initiating second-unit offense.",
        "is_modeled_archetype": True,
    },
    "Traditional Bigs": {
        "pay_vs_curve_pct": -3.1,
        "defining_traits": "Classic interior play with high True Shooting, offensive rebounding, and block rates; minimal three-point volume.",
        "is_modeled_archetype": True,
    },
    "Versatile Forwards": {
        "pay_vs_curve_pct": -3.1,
        "defining_traits": "Balanced footprint across defensive rebounding, blocks, scoring, and defense bridging positional gaps.",
        "is_modeled_archetype": True,
    },
    "Point-of-Attack Defenders": {
        "pay_vs_curve_pct": -3.4,
        "defining_traits": "High steal rates and perimeter defensive disruption with minimal offensive initiation roles.",
        "is_modeled_archetype": True,
    },
    "Under 500 min (no archetype)": {
        "pay_vs_curve_pct": None,
        "defining_traits": "Player logged fewer than 500 minutes in the season and was excluded from style clustering.",
        "is_modeled_archetype": False,
    },
    "No NBA stats last season": {
        "pay_vs_curve_pct": None,
        "defining_traits": "Active contract with no 2025-26 NBA minutes (incoming rookies or players who missed the full season).",
        "is_modeled_archetype": False,
    },
}

# Verified 3-tier 80% VORP band half-widths calibrated from aging_projections_v4_long.csv
DEFAULT_VORP_BANDS: list[tuple[int, str, float, float]] = [
    (1, "low", 0.724, 0.716), (1, "mid", 1.184, 1.274), (1, "star", 2.307, 2.147),
    (2, "low", 0.861, 0.853), (2, "mid", 1.410, 1.517), (2, "star", 2.746, 2.555),
    (3, "low", 0.900, 0.890), (3, "mid", 1.472, 1.584), (3, "star", 2.868, 2.668),
    (4, "low", 1.030, 1.020), (4, "mid", 1.686, 1.814), (4, "star", 3.284, 3.055),
    (5, "low", 1.152, 1.140), (5, "mid", 1.885, 2.028), (5, "star", 3.671, 3.416),
]


# ---------------------------------------------------------------------------
# 2. Helper Functions
# ---------------------------------------------------------------------------

def to_ascii(name: object) -> str | None:
    """Transliterate accented/diacritic player names (e.g., Nikola Jokić -> Nikola Jokic)."""
    if pd.isna(name):
        return None
    repl = (
        str(name)
        .replace("Đ", "D")
        .replace("đ", "d")
        .replace("Ł", "L")
        .replace("ł", "l")
    )
    return unicodedata.normalize("NFKD", repl).encode("ascii", "ignore").decode("ascii").strip()


def resolve_file(filename: str, search_dirs: list[Path], required: bool = True) -> Path | None:
    """Locate an input file across candidate directories."""
    for d in search_dirs:
        candidate = d / filename
        if candidate.exists():
            return candidate.resolve()
    if required:
        searched = ", ".join(str(d.resolve()) for d in search_dirs)
        raise FileNotFoundError(f"Required file '{filename}' not found in: {searched}")
    return None


def csv_sql(path: Path) -> str:
    """Return a DuckDB read_csv_auto() clause handling R ('NA') and pandas ('') nulls cleanly."""
    escaped = path.as_posix().replace("'", "''")
    return f"read_csv_auto('{escaped}', nullstr=['NA', 'NaN', 'NULL', ''], sample_size=-1)"


def add_v10_defense_features(psm: pd.DataFrame) -> pd.DataFrame:
    """
    Replicate v10 Section 10.3 on/off defense features:
      - onoff:  pbp_plus_minus_net clipped to [-20, 20]
      - onoff2: 2-season minutes-weighted average of onoff (kept in Stage 2: +0.045 pp CV gain)
    """
    d = psm[["player_id", "season", "mp", "pbp_plus_minus_net"]].copy()
    d["onoff"] = d["pbp_plus_minus_net"].clip(-20, 20)
    prev = (
        d[["player_id", "season", "onoff", "mp"]]
        .assign(season=lambda x: x["season"] + 1)
        .rename(columns={"onoff": "onoff_prev", "mp": "mp_prev"})
    )
    d = d.merge(prev, on=["player_id", "season"], how="left")
    w0 = d["mp"].fillna(0)
    w1 = d["mp_prev"].fillna(0)
    d["onoff2"] = np.where(
        w1 > 0,
        (d["onoff"] * w0 + d["onoff_prev"].fillna(0) * w1) / (w0 + w1).replace(0, np.nan),
        d["onoff"],
    )
    return d[["player_id", "season", "onoff", "onoff2"]]


def build_dim_player_df(psm: pd.DataFrame, ccm: pd.DataFrame) -> pd.DataFrame:
    """Create unified dim_player from the union of historical stats and 2026-27 active contracts."""
    psm_latest = (
        psm[["player_id", "season", "player", "draft_year", "round", "pick", "first_season", "drafted", "team"]]
        .sort_values("season")
        .groupby("player_id", as_index=False)
        .last()
        .drop(columns=["season"])
    )
    ccm_sub = ccm[[
        "player_id", "player", "draft_year", "round", "pick",
        "first_season", "drafted", "team", "age_now", "signed_summer_before_current",
        "summer_event", "summer_signing_date",
    ]]

    merged = psm_latest.merge(ccm_sub, on="player_id", how="outer", suffixes=("_psm", "_ccm"))

    out = pd.DataFrame({
        "player_id": merged["player_id"],
        "player_name": merged["player_ccm"].combine_first(merged["player_psm"]),
        "draft_year": merged["draft_year_ccm"].combine_first(merged["draft_year_psm"]),
        "draft_round": merged["round_ccm"].combine_first(merged["round_psm"]),
        "draft_pick": merged["pick_ccm"].combine_first(merged["pick_psm"]),
        "first_season": merged["first_season_ccm"].combine_first(merged["first_season_psm"]),
        "is_drafted": merged["drafted_ccm"].combine_first(merged["drafted_psm"]).astype("boolean"),
        "current_team_id": merged["team_ccm"],
        "last_stat_team_id": merged["team_psm"],
        "is_active_2026_27": merged["team_ccm"].notna(),
        "age_now": merged["age_now"],
        "signed_summer_before_current": merged["signed_summer_before_current"].astype("boolean"),
        "summer_event": merged["summer_event"],
        "summer_signing_date": merged["summer_signing_date"],
    })
    out["player_name_ascii"] = out["player_name"].map(to_ascii)

    cols = ["player_id", "player_name", "player_name_ascii"] + [
        c for c in out.columns if c not in ("player_id", "player_name", "player_name_ascii")
    ]
    return out[cols].sort_values("player_id").reset_index(drop=True)


def build_aging_projections_df(
    psm: pd.DataFrame,
    ccl: pd.DataFrame,
    aging_module_dir: Path,
    band_ref_csv: Path | None,
) -> tuple[pd.DataFrame, pd.DataFrame]:
    """
    Generate v4.1 aging projections through 2032 (H=6) mirroring v10 Section 10.5's exact split:
      - Group A (370 players): >=500 min in 2026 -> projected from origin=2026
      - Group B (32 players):  <500 min or absent in 2026, >=500 min in 2025, active contract -> projected from origin=2025 (matches v10 missed_2026=True)
      - Group C (104 players): remaining <500 min 2026 players -> projected from origin=2026 (low_minutes=True)
    Also attaches 3-tier 80% VORP intervals, the vorp_last_healthy baseline fix, and a 32-row
    h=1 (season_id=2026) bridge table so vw_contract_trajectory populates 2026-27 pricing stats
    for missed_2026 players without altering fact_aging_projections's 3,036 rows.
    """
    if str(aging_module_dir) not in sys.path:
        sys.path.insert(0, str(aging_module_dir))
    import team51_aging as aging

    aging.init(psm)
    last_s = int(aging.LAST)  # 2026
    last_contract_season = int(ccl["season"].max())  # 2032
    horizon = max(5, last_contract_season - last_s)  # 6 (2027..2032)
    eng = aging.fit(last_s)

    # Group A: >=500 min in 2026
    base26_500 = psm[(psm["season"] == last_s) & (psm["mp"] >= 500)]
    ag_a = aging.project(eng, base26_500, horizon).assign(
        missed_or_lt500_2026=False,
        missed_all_2026=False,
    )

    # Group B: 32 active-contract players who missed all or played <500 min in 2026 (with >=500 min in 2025)
    contracted = set(ccl["player_id"])
    played_any_26 = set(psm[psm["season"] == last_s]["player_id"])
    base25 = psm[
        (psm["season"] == last_s - 1)
        & (psm["mp"] >= 500)
        & (~psm["player_id"].isin(base26_500["player_id"]))
        & (psm["player_id"].isin(contracted))
    ]
    ag_b_all = aging.project(eng, base25, horizon + 1)
    ag_b = ag_b_all.query("h >= 2").copy()
    ag_b["missed_or_lt500_2026"] = True
    ag_b["missed_all_2026"] = ~ag_b["player_id"].isin(played_any_26)

    # Group C: remaining <500 min 2026 players (keeps all 506 players covered)
    covered = set(base26_500["player_id"]) | set(base25["player_id"])
    base26_rest = psm[(psm["season"] == last_s) & (~psm["player_id"].isin(covered))]
    ag_c = aging.project(eng, base26_rest, horizon).assign(
        missed_or_lt500_2026=False,
        missed_all_2026=False,
    )

    fwd = pd.concat([ag_a, ag_b, ag_c], ignore_index=True)
    fwd["season"] = fwd["origin"] + fwd["h"]
    fwd["years_ahead"] = fwd["season"] - last_s

    # 3-tier 80% VORP band half-widths (from archived CSV if available, else verified defaults)
    if band_ref_csv is not None and band_ref_csv.exists():
        ref = pd.read_csv(band_ref_csv)
        ref["lo_dist"] = ref["proj_vorp"] - ref["vorp_low"]
        ref["hi_dist"] = ref["vorp_high"] - ref["proj_vorp"]
        ref["vorp_tier"] = pd.cut(ref["proj_vorp"], [-99, 1.0, 3.0, 99], labels=["low", "mid", "star"])
        bands = (
            ref.groupby(["years_ahead", "vorp_tier"], observed=True)[["lo_dist", "hi_dist"]]
            .median()
            .reset_index()
        )
    else:
        bands = pd.DataFrame(DEFAULT_VORP_BANDS, columns=["years_ahead", "vorp_tier", "lo_dist", "hi_dist"])

    # Widen horizons beyond calibrated max (e.g., h=6 for 2032) by sqrt(h / max_h) per v10 PDF p. 4
    max_cal_h = int(bands["years_ahead"].max())
    if horizon > max_cal_h:
        extra = []
        base_h = bands[bands["years_ahead"] == max_cal_h].copy()
        for h in range(max_cal_h + 1, horizon + 1):
            bh = base_h.copy()
            bh["years_ahead"] = h
            scale = np.sqrt(h / max_cal_h)
            bh["lo_dist"] *= scale
            bh["hi_dist"] *= scale
            extra.append(bh)
        bands = pd.concat([bands] + extra, ignore_index=True)

    fwd["vorp_tier"] = pd.cut(fwd["proj"], [-99, 1.0, 3.0, 99], labels=["low", "mid", "star"])
    fwd = fwd.merge(bands, on=["years_ahead", "vorp_tier"], how="left")
    fwd["vorp_low"] = (fwd["proj"] - fwd["lo_dist"]).round(3)
    fwd["vorp_high"] = (fwd["proj"] + fwd["hi_dist"]).round(3)

    # vorp_2026 strictly from season == 2026 (stays NULL for missed_all_2026 players — never 0.0)
    base_last = psm[psm["season"] == last_s][["player_id", "vorp", "mp"]].rename(columns={"vorp": "vorp_2026"})
    base_last["low_minutes"] = base_last["mp"] < 500
    fwd = fwd.merge(base_last[["player_id", "vorp_2026", "low_minutes"]], on="player_id", how="left")
    fwd["low_minutes"] = fwd["low_minutes"].fillna(True).astype(bool)

    # vorp_last_healthy from the projection origin season (2026 for Group A/C; 2025 for Group B)
    origin_vorp = psm[["player_id", "season", "vorp"]].rename(
        columns={"season": "origin", "vorp": "vorp_last_healthy"}
    )
    fwd = fwd.merge(origin_vorp, on=["player_id", "origin"], how="left")

    out = pd.DataFrame({
        "player_id": fwd["player_id"],
        "season_id": fwd["season"].astype(int),
        "origin_season_id": fwd["origin"].astype(int),
        "years_ahead": fwd["years_ahead"].astype(int),
        "proj_age": (fwd["age"] + fwd["h"]).astype(int),
        "proj_vorp": fwd["proj"].round(3),
        "vorp_low": fwd["vorp_low"],
        "vorp_high": fwd["vorp_high"],
        "proj_bpm": fwd["proj_bpm"].round(3),
        "proj_games": fwd["proj_games"].round(1),
        "proj_mpg": fwd["proj_mpg"].round(1),
        "vorp_2026": fwd["vorp_2026"],  # NULL if missed_all_2026 = TRUE
        "vorp_last_healthy": fwd["vorp_last_healthy"],
        "vorp_delta_vs_baseline": (fwd["proj"] - fwd["vorp_last_healthy"]).round(3),
        "missed_or_lt500_2026": fwd["missed_or_lt500_2026"].astype(bool),
        "missed_all_2026": fwd["missed_all_2026"].astype(bool),
        "low_minutes": fwd["low_minutes"],
    })

    # 32-row h=1 (season_id=2026) bridge for missed_2026 players' 2026-27 pricing stats
    ag_b1 = ag_b_all.query("h == 1").copy()
    ag_b1["season_id"] = (ag_b1["origin"] + ag_b1["h"]).astype(int)  # 2026
    ag_b1["years_ahead"] = 1
    ag_b1["vorp_tier"] = pd.cut(ag_b1["proj"], [-99, 1.0, 3.0, 99], labels=["low", "mid", "star"])
    ag_b1 = ag_b1.merge(bands, on=["years_ahead", "vorp_tier"], how="left")
    ag_b1 = ag_b1.merge(origin_vorp, on=["player_id", "origin"], how="left")

    missed_2026_bridge = pd.DataFrame({
        "player_id": ag_b1["player_id"],
        "season_id": ag_b1["season_id"],
        "proj_age": (ag_b1["age"] + ag_b1["h"]).astype(int),
        "proj_vorp": ag_b1["proj"].round(3),
        "vorp_low": (ag_b1["proj"] - ag_b1["lo_dist"]).round(3),
        "vorp_high": (ag_b1["proj"] + ag_b1["hi_dist"]).round(3),
        "proj_bpm": ag_b1["proj_bpm"].round(3),
        "proj_games": ag_b1["proj_games"].round(1),
        "proj_mpg": ag_b1["proj_mpg"].round(1),
        "vorp_last_healthy": ag_b1["vorp_last_healthy"],
        "vorp_delta_vs_baseline": (ag_b1["proj"] - ag_b1["vorp_last_healthy"]).round(3),
    }).sort_values("player_id").reset_index(drop=True)

    return out.sort_values(["player_id", "season_id"]).reset_index(drop=True), missed_2026_bridge


# ---------------------------------------------------------------------------
# 3. Main Warehouse Build
# ---------------------------------------------------------------------------

def build_warehouse(
    data_dir: Path,
    model_dir: Path,
    db_path: Path,
    cap_growth: float = 0.05,
) -> None:
    cleaned_dirs = list(dict.fromkeys([data_dir, Path(".")]))
    model_dirs = list(dict.fromkeys([model_dir, Path("src/models"), Path(".")]))
    backtest_dirs = list(dict.fromkeys([model_dir / "backtests", model_dir, Path("src/models"), Path(".")]))
    archive_dirs = list(dict.fromkeys([data_dir.parent / "archive", model_dir, data_dir]))
    model_code_dirs = list(dict.fromkeys([Path("src/models"), data_dir, Path(".")]))

    # Resolve required cleaned inputs
    psm_path = resolve_file("player_season_master.csv", cleaned_dirs)
    ccm_path = resolve_file("current_contracts_master.csv", cleaned_dirs)
    ccl_path = resolve_file("contracts_current_long.csv", cleaned_dirs)
    tts_path = resolve_file("team_tax_status.csv", cleaned_dirs)
    ftp_path = resolve_file("future_team_payroll.csv", cleaned_dirs)
    cap_path = resolve_file("cap_thresholds.csv", cleaned_dirs)
    aging_py_path = resolve_file("team51_aging.py", model_code_dirs)

    # Resolve canonical v10 core outputs
    rec_path = resolve_file("player_recommendations.csv", model_dirs)
    cyo_path = resolve_file("contract_year_values.csv", model_dirs)
    tsum_path = resolve_file("team_summary.csv", model_dirs)

    # Optional files
    band_ref_path = resolve_file("aging_projections_v4_long.csv", archive_dirs, required=False)
    dbt_path = resolve_file("v10_decision_backtest.csv", backtest_dirs, required=False)

    print("Loading source tables...")
    psm = pd.read_csv(psm_path)
    dups = psm.duplicated(["player_id", "season"], keep=False).sum()
    if dups:
        print(f"  Deduplicating {dups} player_season_master rows on (player_id, season) by max mp...")
        psm = (
            psm.sort_values("mp", ascending=False)
            .drop_duplicates(["player_id", "season"], keep="first")
            .sort_values(["player_id", "season"])
            .reset_index(drop=True)
        )
    ccm = pd.read_csv(ccm_path)
    ccl = pd.read_csv(ccl_path)
    cap_df = pd.read_csv(cap_path)
    extra_cap_years = max(0, int(ccl["season"].max()) - int(cap_df["season"].max()))

    dim_player_df = build_dim_player_df(psm, ccm)
    dim_team_df = pd.DataFrame(
        NBA_TEAMS,
        columns=["team_id", "team_full_name", "conference", "division", "is_multi_team"],
    )

    all_archetypes = sorted(set(psm["archetype"].dropna()) | set(ccm["archetype"].dropna()))
    dim_archetype_df = pd.DataFrame([
        {
            "archetype_id": idx,
            "archetype_name": arch,
            "pay_vs_curve_pct": ARCHETYPE_META.get(arch, {}).get("pay_vs_curve_pct"),
            "defining_traits": ARCHETYPE_META.get(arch, {}).get("defining_traits"),
            "is_modeled_archetype": ARCHETYPE_META.get(arch, {}).get("is_modeled_archetype", False),
        }
        for idx, arch in enumerate(all_archetypes, start=1)
    ])

    def_df = add_v10_defense_features(psm)
    print("Running team51_aging.py (v4.1) forward projections through 2032 (aligned with v10 32-player missed_2026 logic)...")
    aging_df, missed_2026_bridge_df = build_aging_projections_df(
        psm, ccl, aging_py_path.parent, band_ref_path
    )

    db_path.parent.mkdir(parents=True, exist_ok=True)

    # Preserve existing dim_player_jerseys (if previously loaded) before building fresh temp DB
    existing_jerseys_df: pd.DataFrame | None = None
    if db_path.exists():
        old_con = duckdb.connect(str(db_path), read_only=True)
        try:
            has_j = old_con.execute("""
                SELECT COUNT(*) FROM information_schema.tables
                WHERE table_name = 'dim_player_jerseys'
            """).fetchone()[0] > 0
            if has_j:
                existing_jerseys_df = old_con.execute("SELECT * FROM dim_player_jerseys").df()
        finally:
            old_con.close()

    tmp_db_path = db_path.with_suffix(".tmp.duckdb")
    if tmp_db_path.exists():
        tmp_db_path.unlink()

    con = duckdb.connect(str(tmp_db_path))
    try:
        con.register("psm_df", psm)
        con.register("dim_player_df", dim_player_df)
        con.register("dim_team_df", dim_team_df)
        con.register("dim_archetype_df", dim_archetype_df)
        con.register("def_df", def_df)
        con.register("aging_df", aging_df)
        con.register("missed_2026_bridge_df", missed_2026_bridge_df)

        # -------------------------------------------------------------------
        # Dimension Tables (4)
        # -------------------------------------------------------------------
        print("Building Dimension tables...")

        con.execute(f"""
        CREATE OR REPLACE TABLE dim_season AS
        WITH base AS (
            SELECT
                CAST(season AS INTEGER) AS season_id,
                CAST(cap AS DOUBLE) AS salary_cap,
                CAST(tax_line AS DOUBLE) AS tax_line,
                CAST(first_apron AS DOUBLE) AS first_apron,
                CAST(second_apron AS DOUBLE) AS second_apron,
                FALSE AS is_projected_cap
            FROM {csv_sql(cap_path)}
        ),
        last_row AS (
            SELECT * FROM base ORDER BY season_id DESC LIMIT 1
        ),
        future_yrs AS (
            SELECT
                l.season_id + n AS season_id,
                ROUND(l.salary_cap * POWER(1.0 + {cap_growth}, n)) AS salary_cap,
                ROUND(l.tax_line * POWER(1.0 + {cap_growth}, n)) AS tax_line,
                ROUND(l.first_apron * POWER(1.0 + {cap_growth}, n)) AS first_apron,
                ROUND(l.second_apron * POWER(1.0 + {cap_growth}, n)) AS second_apron,
                TRUE AS is_projected_cap
            FROM last_row l, range(1, {extra_cap_years + 1}) t(n)
        )
        SELECT
            season_id,
            CONCAT(CAST(season_id - 1 AS VARCHAR), '-', RIGHT(CAST(season_id AS VARCHAR), 2)) AS season_label,
            salary_cap,
            ROUND(salary_cap / 1e6, 3) AS salary_cap_M,
            tax_line,
            ROUND(tax_line / 1e6, 3) AS tax_line_M,
            first_apron,
            ROUND(first_apron / 1e6, 3) AS first_apron_M,
            second_apron,
            ROUND(second_apron / 1e6, 3) AS second_apron_M,
            season_id IN (2020, 2021) AS is_shortened_season,
            is_projected_cap
        FROM (SELECT * FROM base UNION ALL SELECT * FROM future_yrs)
        ORDER BY season_id;
        """)

        con.execute("CREATE OR REPLACE TABLE dim_player AS SELECT * FROM dim_player_df;")
        con.execute("CREATE OR REPLACE TABLE dim_team AS SELECT * FROM dim_team_df;")
        con.execute("CREATE OR REPLACE TABLE dim_archetype AS SELECT * FROM dim_archetype_df;")

        # -------------------------------------------------------------------
        # Fact Tables (5 Core + 1 Pricing Bridge + 1 Optional Backtest)
        # -------------------------------------------------------------------
        print("Building Fact tables...")

        # 1) fact_player_season: built from deduplicated psm_df; includes v10 Stage 2's onoff2 feature
        con.execute("""
        CREATE OR REPLACE TABLE fact_player_season AS
        SELECT
            p.player_id,
            CAST(p.season AS INTEGER) AS season_id,
            p.team AS team_id,
            a.archetype_id,
            p.pos,
            CAST(p.age AS INTEGER) AS age,
            CAST(p.experience AS INTEGER) AS experience,
            CAST(p.g AS INTEGER) AS g,
            CAST(p.mp AS INTEGER) AS mp,
            (p.mp >= 500) AS meets_500_mp,
            -- Advanced & style metrics
            p.usg, p.ast, p.orb, p.drb, p.stl, p.blk, p.tov, p.par3, p.ftr, p.ts,
            p.ws, p.ws48, p.bpm, p.vorp,
            ROUND(df.onoff, 3) AS onoff_clipped,
            ROUND(df.onoff2, 3) AS onoff_2yr_avg,
            -- Salary & contract classification
            p.salary,
            ROUND(p.salary / 1e6, 3) AS salary_M,
            p.cap_pct,
            ROUND(p.cap_pct * 100.0, 2) AS cap_pct_points,
            p.contract_type,
            p.rookie_scale,
            p.max_tier,
            p.max_contract,
            p.minimum_approx,
            p.new_contract_starts,
            p.extension_starts,
            p.signed_extension_this_season,
            -- Per-game box score
            p.pg_games_started, p.pg_mp_per_g, p.pg_fg_per_g, p.pg_fga_per_g, p.pg_fg_pct,
            p.pg_fg3_per_g, p.pg_fg3a_per_g, p.pg_fg3_pct, p.pg_fg2_per_g, p.pg_fg2a_per_g,
            p.pg_fg2_pct, p.pg_efg_pct, p.pg_ft_per_g, p.pg_fta_per_g, p.pg_ft_pct,
            p.pg_orb_per_g, p.pg_drb_per_g, p.pg_trb_per_g, p.pg_ast_per_g,
            p.pg_stl_per_g, p.pg_blk_per_g, p.pg_tov_per_g, p.pg_pf_per_g, p.pg_pts_per_g,
            p.pg_awards,
            -- Play-by-play & positional distribution
            p.pbp_pct_1, p.pbp_pct_2, p.pbp_pct_3, p.pbp_pct_4, p.pbp_pct_5,
            p.pbp_plus_minus_on, p.pbp_plus_minus_net,
            p.pbp_tov_bad_pass, p.pbp_tov_lost_ball,
            p.pbp_fouls_shooting, p.pbp_fouls_offensive,
            p.pbp_drawn_shooting, p.pbp_drawn_offensive,
            p.pbp_astd_pts, p.pbp_and1s, p.pbp_own_shots_blk,
            -- Shooting profile
            p.sh_avg_dist, p.sh_pct_fga_fg2a, p.sh_pct_fga_00_03, p.sh_pct_fga_03_10,
            p.sh_pct_fga_10_16, p.sh_pct_fga_16_xx, p.sh_pct_fga_fg3a,
            p.sh_fg_pct_fg2a, p.sh_fg_pct_00_03, p.sh_fg_pct_03_10,
            p.sh_fg_pct_10_16, p.sh_fg_pct_16_xx, p.sh_fg_pct_fg3a,
            p.sh_pct_ast_fg2, p.sh_pct_ast_fg3, p.sh_pct_fga_dunk, p.sh_fg_dunk,
            p.sh_pct_fg3a_corner3, p.sh_fg_pct_corner3,
            -- Team context
            p.team_wins, p.team_losses, p.team_net_rtg, p.team_srs
        FROM psm_df p
        LEFT JOIN dim_archetype a ON p.archetype = a.archetype_name
        LEFT JOIN def_df df ON p.player_id = df.player_id AND CAST(p.season AS INTEGER) = CAST(df.season AS INTEGER);
        """)

        # 2) fact_contract_valuations: 1,119 rows (1,106 active + 13 dead money flagged)
        # All cap percentages standardized to percentage points (e.g., 18.2 = 18.2% of cap)
        con.execute(f"""
        CREATE OR REPLACE TABLE fact_contract_valuations AS
        SELECT
            c.player_id,
            c.team AS team_id,
            CAST(c.season AS INTEGER) AS season_id,
            CAST(c.salary AS DOUBLE) AS salary,
            ROUND(CAST(c.salary AS DOUBLE) / 1e6, 2) AS commit_M,
            COALESCE(v.commit_pct, ROUND((CAST(c.salary AS DOUBLE) / s.salary_cap) * 100.0, 2)) AS commit_pct_cap,
            c.option_type,
            CAST(c.not_fully_guaranteed AS BOOLEAN) AS not_fully_guaranteed,
            CAST(c.guaranteed_total AS DOUBLE) AS guaranteed_total,
            COALESCE(c.team != m.team, TRUE) AS is_dead_money,
            v.fair AS fair_pct_cap,
            v.fair_lo AS fair_lo_pct_cap,
            v.fair_hi AS fair_hi_pct_cap,
            v.fair_M,
            v.overpay_M,
            v.overpay_M_best,
            v.overpay_M_worst,
            v.tax_cost_M,
            COALESCE(v.cap_M, s.salary_cap_M) AS cap_M,
            v.payroll_M,
            CAST(COALESCE(v.missed_2026, FALSE) AS BOOLEAN) AS missed_2026
        FROM {csv_sql(ccl_path)} c
        JOIN dim_season s ON CAST(c.season AS INTEGER) = s.season_id
        LEFT JOIN {csv_sql(ccm_path)} m ON c.player_id = m.player_id
        LEFT JOIN {csv_sql(cyo_path)} v
            ON c.player_id = v.player_id
           AND c.team = v.team
           AND CAST(c.season AS INTEGER) = CAST(v.season AS INTEGER);
        """)

        # 3) fact_aging_projections + 32-row missed_2026 h=1 pricing bridge
        con.execute("CREATE OR REPLACE TABLE fact_aging_projections AS SELECT * FROM aging_df;")
        con.execute("CREATE OR REPLACE TABLE bridge_missed_2026_pricing AS SELECT * FROM missed_2026_bridge_df;")

        # 4) fact_player_recommendations: 456 active 2026-27 contracts
        con.execute(f"""
        CREATE OR REPLACE TABLE fact_player_recommendations AS
        SELECT
            r.player_id,
            2027 AS evaluation_season_id,
            r.team AS team_id,
            a.archetype_id,
            r.age_now,
            CAST(r.experience AS INTEGER) AS experience,
            r.contract_type,
            CAST(r.years_remaining AS INTEGER) AS years_remaining,
            r.final_season_label,
            r.option_2028,
            r.decision_point,
            (r.contract_type = 'Rookie scale' AND CAST(r.years_remaining AS INTEGER) = 1) AS is_rfa,
            m.total_remaining,
            m.guaranteed_total,
            m.has_player_option,
            m.has_team_option,
            r.pay_2026_27_pct_cap,
            r.fair_2026_27_pct_cap,
            r.fair_2027_28_pct_cap,
            r.next_deal_fair_pct_cap,
            r.next_deal_fair_lo,
            r.next_deal_fair_hi,
            r.commit_total_M,
            r.fair_total_M,
            r.overpay_M,
            r.overpay_M_best,
            r.overpay_M_worst,
            r.tax_cost_M,
            r.stake_M,
            r.verdict_basis,
            r.verdict,
            NULLIF(TRIM(COALESCE(CAST(r.lean AS VARCHAR), '')), '') AS lean,
            r.call,
            r.team_status,
            CAST(r.rebuilding AS BOOLEAN) AS rebuilding,
            NULLIF(TRIM(COALESCE(CAST(r.team_note AS VARCHAR), '')), '') AS team_note,
            r.final_call,
            NULLIF(TRIM(COALESCE(CAST(r.flags AS VARCHAR), '')), '') AS flags
        FROM {csv_sql(rec_path)} r
        LEFT JOIN {csv_sql(ccm_path)} m ON r.player_id = m.player_id
        LEFT JOIN dim_archetype a ON m.archetype = a.archetype_name;
        """)

        # 5) fact_team_financials: standardized tax_status across 2020-2032 + cap_status_detail
        con.execute(f"""
        CREATE OR REPLACE TABLE fact_team_financials AS
        WITH psm_team AS (
            SELECT
                team AS team_id,
                CAST(season AS INTEGER) AS season_id,
                MAX(team_wins) AS wins,
                MAX(team_losses) AS losses,
                MAX(team_net_rtg) AS net_rtg,
                MAX(team_srs) AS srs
            FROM psm_df
            WHERE team NOT IN ('2TM', '3TM', '4TM')
            GROUP BY team, season
        ),
        hist AS (
            SELECT
                t.team AS team_id,
                CAST(t.season AS INTEGER) AS season_id,
                ROUND(CAST(t.payroll AS DOUBLE) / 1e6, 2) AS payroll_M,
                CAST(t.players_paid AS INTEGER) AS players_paid,
                CASE t.tax_status
                    WHEN 'Above second apron'  THEN 'Over 2nd apron'
                    WHEN 'Above (first) apron' THEN 'Over 1st apron'
                    WHEN 'Taxpayer'            THEN 'Taxpayer'
                    ELSE 'Under tax'
                END AS tax_status,
                CASE t.tax_status
                    WHEN 'Above second apron'  THEN 'Over 2nd apron'
                    WHEN 'Above (first) apron' THEN 'Over 1st apron'
                    ELSE t.tax_status
                END AS cap_status_detail,
                FALSE AS is_future,
                pt.wins,
                pt.losses,
                pt.net_rtg,
                pt.srs
            FROM {csv_sql(tts_path)} t
            LEFT JOIN psm_team pt
                ON t.team = pt.team_id AND CAST(t.season AS INTEGER) = pt.season_id
        ),
        fut AS (
            SELECT
                f.team AS team_id,
                CAST(f.season AS INTEGER) AS season_id,
                ROUND(CAST(f.committed_payroll AS DOUBLE) / 1e6, 2) AS payroll_M,
                NULL::INTEGER AS players_paid,
                CASE
                    WHEN f.committed_payroll > s.second_apron THEN 'Over 2nd apron'
                    WHEN f.committed_payroll > s.first_apron  THEN 'Over 1st apron'
                    WHEN f.committed_payroll > s.tax_line     THEN 'Taxpayer'
                    ELSE 'Under tax'
                END AS tax_status,
                CASE
                    WHEN f.committed_payroll > s.second_apron THEN 'Over 2nd apron'
                    WHEN f.committed_payroll > s.first_apron  THEN 'Over 1st apron'
                    WHEN f.committed_payroll > s.tax_line     THEN 'Taxpayer'
                    WHEN f.committed_payroll > s.salary_cap   THEN 'Over cap'
                    ELSE 'Under cap'
                END AS cap_status_detail,
                TRUE AS is_future,
                NULL::DOUBLE AS wins,
                NULL::DOUBLE AS losses,
                NULL::DOUBLE AS net_rtg,
                NULL::DOUBLE AS srs
            FROM {csv_sql(ftp_path)} f
            JOIN dim_season s ON CAST(f.season AS INTEGER) = s.season_id
        )
        SELECT
            u.team_id,
            u.season_id,
            u.payroll_M,
            u.players_paid,
            COALESCE(ts.status, u.tax_status) AS tax_status,
            u.cap_status_detail,
            u.is_future,
            COALESCE(u.wins, ts.wins_2025_26) AS wins_context,
            u.losses,
            u.net_rtg,
            u.srs,
            CAST(ts.rebuilding AS BOOLEAN) AS rebuilding,
            ts.committed_remaining_M,
            ts.fair_remaining_M,
            ts.overpay_remaining_M,
            ts.tax_cost_M,
            ts.lean_overvalued,
            ts.lean_undervalued,
            ts.trade_candidates,
            ts.extend_or_resign,
            ts.let_walk_or_decline
        FROM (SELECT * FROM hist UNION ALL SELECT * FROM fut) u
        LEFT JOIN {csv_sql(tsum_path)} ts
            ON u.team_id = ts.team AND u.season_id = 2027
        ORDER BY u.team_id, u.season_id;
        """)

        # 6) Optional: fact_decision_backtest (if v10_decision_backtest.csv is present)
        has_backtest = False
        if dbt_path is not None:
            con.execute(f"""
            CREATE OR REPLACE TABLE fact_decision_backtest AS
            SELECT * FROM {csv_sql(dbt_path)};
            """)
            has_backtest = True

        # -------------------------------------------------------------------
        # Pre-Joined Semantic Views for RAG Text-to-SQL & R Shiny Dashboard
        # -------------------------------------------------------------------
        print("Building RAG Semantic Views...")

        con.execute("""
        CREATE OR REPLACE VIEW vw_gm_player_overview AS
        SELECT
            p.player_id,
            p.player_name,
            p.player_name_ascii,
            r.team_id AS team,
            t.team_full_name,
            t.conference,
            t.division,
            a.archetype_name AS archetype,
            r.age_now,
            r.experience,
            r.contract_type,
            r.years_remaining,
            r.final_season_label,
            r.option_2028,
            r.decision_point,
            r.is_rfa,
            r.pay_2026_27_pct_cap,
            r.fair_2026_27_pct_cap,
            r.fair_2027_28_pct_cap,
            r.next_deal_fair_pct_cap,
            r.next_deal_fair_lo,
            r.next_deal_fair_hi,
            r.commit_total_M,
            r.fair_total_M,
            r.overpay_M,
            r.overpay_M_best,
            r.overpay_M_worst,
            r.tax_cost_M,
            r.stake_M,
            r.verdict_basis,
            r.verdict,
            r.lean,
            r.call,
            r.team_status,
            r.rebuilding,
            r.team_note,
            r.final_call,
            r.flags,
            ag.vorp_2026,
            ag.vorp_last_healthy,
            ag.proj_vorp AS proj_vorp_2026_27,
            ag.vorp_low AS vorp_2026_27_low,
            ag.vorp_high AS vorp_2026_27_high,
            ag.proj_bpm AS proj_bpm_2026_27,
            ag.proj_games AS proj_games_2026_27,
            ag.missed_or_lt500_2026,
            ag.missed_all_2026
        FROM fact_player_recommendations r
        JOIN dim_player p ON r.player_id = p.player_id
        JOIN dim_team t ON r.team_id = t.team_id
        LEFT JOIN dim_archetype a ON r.archetype_id = a.archetype_id
        LEFT JOIN fact_aging_projections ag
            ON r.player_id = ag.player_id AND ag.season_id = 2027;
        """)

        # Dead money excluded by default per v10 PDF p. 4 (query fact_contract_valuations directly for dead money)
        con.execute("""
        CREATE OR REPLACE VIEW vw_contract_trajectory AS
        WITH actual_stat AS (
            SELECT
                player_id,
                season_id,
                age,
                vorp,
                bpm,
                CAST(g AS DOUBLE) AS g,
                ROUND(CAST(mp AS DOUBLE) / NULLIF(g, 0), 1) AS mpg
            FROM fact_player_season
            QUALIFY ROW_NUMBER() OVER (PARTITION BY player_id, season_id ORDER BY mp DESC) = 1
        )
        SELECT
            p.player_id,
            p.player_name,
            p.player_name_ascii,
            v.team_id AS team,
            t.team_full_name,
            s.season_label,
            v.season_id,
            v.option_type,
            v.not_fully_guaranteed,
            v.commit_M,
            v.commit_pct_cap,
            v.fair_M,
            v.fair_pct_cap,
            v.fair_lo_pct_cap,
            v.fair_hi_pct_cap,
            v.overpay_M,
            v.overpay_M_best,
            v.overpay_M_worst,
            v.tax_cost_M,
            v.cap_M,
            v.payroll_M,
            -- v10 stat_lag = 1: season S stats price pay in season S + 1.
            -- 2026-27 pay uses actual 2025-26 stats, or bridge_missed_2026_pricing when missed_2026 = TRUE.
            COALESCE(ag.season_id, m26.season_id, act.season_id) AS pricing_stat_season_id,
            COALESCE(ag.proj_age, m26.proj_age, act.age) AS age_in_stat_season,
            COALESCE(ag.proj_vorp, m26.proj_vorp, act.vorp) AS pricing_proj_vorp,
            COALESCE(ag.vorp_low, m26.vorp_low) AS pricing_vorp_low,
            COALESCE(ag.vorp_high, m26.vorp_high) AS pricing_vorp_high,
            COALESCE(ag.proj_bpm, m26.proj_bpm, act.bpm) AS pricing_proj_bpm,
            COALESCE(ag.proj_games, m26.proj_games, act.g) AS pricing_proj_games,
            COALESCE(ag.proj_mpg, m26.proj_mpg, act.mpg) AS pricing_proj_mpg,
            COALESCE(ag.vorp_last_healthy, m26.vorp_last_healthy, act.vorp) AS vorp_last_healthy,
            COALESCE(
                ag.vorp_delta_vs_baseline,
                m26.vorp_delta_vs_baseline,
                CASE WHEN act.vorp IS NOT NULL THEN 0.0 ELSE NULL END
            ) AS vorp_delta_vs_baseline,
            v.missed_2026
        FROM fact_contract_valuations v
        JOIN dim_player p ON v.player_id = p.player_id
        JOIN dim_team t ON v.team_id = t.team_id
        JOIN dim_season s ON v.season_id = s.season_id
        LEFT JOIN fact_aging_projections ag
            ON v.player_id = ag.player_id AND v.season_id = ag.season_id + 1
        LEFT JOIN bridge_missed_2026_pricing m26
            ON v.player_id = m26.player_id
           AND v.season_id = m26.season_id + 1
           AND v.missed_2026 = TRUE
        LEFT JOIN actual_stat act
            ON v.player_id = act.player_id
           AND v.season_id = act.season_id + 1
           AND v.missed_2026 = FALSE
        WHERE v.is_dead_money = FALSE;
        """)

        con.execute("""
        CREATE OR REPLACE VIEW vw_team_cap_outlook AS
        SELECT
            f.team_id AS team,
            t.team_full_name,
            t.conference,
            t.division,
            s.season_label,
            f.season_id,
            f.is_future,
            f.payroll_M,
            s.salary_cap_M,
            s.tax_line_M,
            s.first_apron_M,
            s.second_apron_M,
            ROUND(f.payroll_M - s.tax_line_M, 2) AS over_tax_line_M,
            ROUND(f.payroll_M - s.first_apron_M, 2) AS over_first_apron_M,
            ROUND(f.payroll_M - s.second_apron_M, 2) AS over_second_apron_M,
            f.tax_status,
            f.cap_status_detail,
            f.wins_context,
            f.rebuilding,
            f.committed_remaining_M,
            f.fair_remaining_M,
            f.overpay_remaining_M,
            f.tax_cost_M,
            f.lean_overvalued,
            f.lean_undervalued,
            f.trade_candidates,
            f.extend_or_resign,
            f.let_walk_or_decline
        FROM fact_team_financials f
        JOIN dim_team t ON f.team_id = t.team_id
        JOIN dim_season s ON f.season_id = s.season_id;
        """)

        if has_backtest:
            con.execute("""
            CREATE OR REPLACE VIEW vw_decision_backtest AS
            SELECT
                b.*,
                p.player_name_ascii
            FROM fact_decision_backtest b
            LEFT JOIN dim_player p ON b.player_id = p.player_id;
            """)

        if existing_jerseys_df is not None and not existing_jerseys_df.empty:
            con.register("existing_jerseys_df", existing_jerseys_df)
            con.execute("CREATE OR REPLACE TABLE dim_player_jerseys AS SELECT * FROM existing_jerseys_df;")

        run_validation_checks(con, has_backtest=has_backtest)
    except Exception:
        con.close()
        if tmp_db_path.exists():
            tmp_db_path.unlink()
        raise
    else:
        con.close()

    try:
        tmp_db_path.replace(db_path)
    except PermissionError as exc:
        if tmp_db_path.exists():
            tmp_db_path.unlink()
        raise PermissionError(
            f"Could not replace '{db_path.resolve()}' because it is locked by another process. "
            "Stop R Shiny and the RAG sidecar before rebuilding DuckDB."
        ) from exc


# ---------------------------------------------------------------------------
# 4. Automated Post-Build QA Assertions (Aligned to v10 PDF Benchmarks)
# ---------------------------------------------------------------------------

def run_validation_checks(con: duckdb.DuckDBPyConnection, has_backtest: bool = False) -> None:
    print("\n=== Warehouse QA Validation ===")
    tables = [
        "dim_player", "dim_team", "dim_season", "dim_archetype",
        "fact_player_season", "fact_contract_valuations", "fact_aging_projections",
        "bridge_missed_2026_pricing", "fact_player_recommendations", "fact_team_financials",
    ]
    if has_backtest:
        tables.append("fact_decision_backtest")

    for tbl in tables:
        n = con.execute(f"SELECT COUNT(*) FROM {tbl}").fetchone()[0]
        print(f"  {tbl:30s} {n:6,d} rows")

    # 1. Exact row counts & PDF p. 8 coverage checks
    assert con.execute("SELECT COUNT(*) FROM dim_player").fetchone()[0] == 1043
    assert con.execute("SELECT COUNT(*) FROM dim_season").fetchone()[0] == 13  # 2020..2032
    assert con.execute("SELECT COUNT(*) FROM fact_player_recommendations").fetchone()[0] == 456
    assert con.execute("SELECT COUNT(*) FROM fact_contract_valuations WHERE is_dead_money = FALSE").fetchone()[0] == 1106
    assert con.execute("SELECT COUNT(*) FROM fact_contract_valuations WHERE is_dead_money = TRUE").fetchone()[0] == 13
    assert con.execute("SELECT COUNT(*) FROM vw_contract_trajectory").fetchone()[0] == 1106
    assert con.execute("SELECT COUNT(*) FROM fact_aging_projections").fetchone()[0] == 3036  # 506 x 6 seasons
    assert con.execute("SELECT COUNT(*) FROM bridge_missed_2026_pricing").fetchone()[0] == 32
    assert con.execute("SELECT COUNT(DISTINCT player_id) FROM fact_aging_projections WHERE missed_or_lt500_2026 = TRUE").fetchone()[0] == 32
    assert con.execute("SELECT COUNT(DISTINCT player_id) FROM fact_aging_projections WHERE missed_all_2026 = TRUE").fetchone()[0] == 8

    # 2. Zero orphaned foreign keys across all fact tables
    fk_checks = [
        ("fact_player_season", "player_id", "dim_player", "player_id"),
        ("fact_player_season", "team_id", "dim_team", "team_id"),
        ("fact_player_season", "season_id", "dim_season", "season_id"),
        ("fact_player_season", "archetype_id", "dim_archetype", "archetype_id"),
        ("fact_contract_valuations", "player_id", "dim_player", "player_id"),
        ("fact_contract_valuations", "team_id", "dim_team", "team_id"),
        ("fact_contract_valuations", "season_id", "dim_season", "season_id"),
        ("fact_aging_projections", "player_id", "dim_player", "player_id"),
        ("fact_aging_projections", "season_id", "dim_season", "season_id"),
        ("bridge_missed_2026_pricing", "player_id", "dim_player", "player_id"),
        ("bridge_missed_2026_pricing", "season_id", "dim_season", "season_id"),
        ("fact_player_recommendations", "player_id", "dim_player", "player_id"),
        ("fact_player_recommendations", "team_id", "dim_team", "team_id"),
        ("fact_team_financials", "team_id", "dim_team", "team_id"),
        ("fact_team_financials", "season_id", "dim_season", "season_id"),
        ("fact_player_recommendations", "archetype_id", "dim_archetype", "archetype_id"),
    ]
    for f_tbl, f_col, d_tbl, d_col in fk_checks:
        orphans = con.execute(f"""
            SELECT COUNT(*) FROM {f_tbl} f
            LEFT JOIN {d_tbl} d ON f.{f_col} = d.{d_col}
            WHERE f.{f_col} IS NOT NULL AND d.{d_col} IS NULL
        """).fetchone()[0]
        assert orphans == 0, f"Found {orphans} orphaned keys in {f_tbl}.{f_col} -> {d_tbl}.{d_col}"

    # 3. Unified tax_status check across all seasons (2020-2032)
    valid_statuses = {"Over 2nd apron", "Over 1st apron", "Taxpayer", "Under tax"}
    actual_statuses = {
        row[0] for row in con.execute("SELECT DISTINCT tax_status FROM fact_team_financials").fetchall()
    }
    assert actual_statuses <= valid_statuses, f"Unexpected tax_status values: {actual_statuses - valid_statuses}"

    # 4. vorp_last_healthy & missed_2026 trajectory pricing checks
    bad_missed = con.execute("""
        SELECT COUNT(*) FROM fact_aging_projections
        WHERE missed_all_2026 = TRUE AND (vorp_2026 IS NOT NULL OR vorp_last_healthy IS NULL)
    """).fetchone()[0]
    assert bad_missed == 0, f"Found {bad_missed} missed_all_2026 rows with invalid baseline VORP"

    bad_m26_traj = con.execute("""
        SELECT COUNT(*) FROM vw_contract_trajectory
        WHERE missed_2026 = TRUE AND season_id = 2027 AND pricing_proj_vorp IS NULL
    """).fetchone()[0]
    assert bad_m26_traj == 0, f"Found {bad_m26_traj} missed_2026 2026-27 trajectory rows missing pricing stats"

    # 5. ASCII lookup check
    for target in ("Nikola Jokic", "Luka Doncic", "Alperen Sengun"):
        hit = con.execute(
            "SELECT COUNT(*) FROM vw_gm_player_overview WHERE player_name_ascii = ?",
            [target],
        ).fetchone()[0]
        assert hit == 1, f"ASCII lookup failed for '{target}'"

    # Print v10 PDF p. 8 decision summary for visual verification against Daniel's run
    verdict_counts = dict(
        con.execute("SELECT verdict, COUNT(*) FROM fact_player_recommendations GROUP BY verdict").fetchall()
    )
    lean_counts = dict(
        con.execute("SELECT lean, COUNT(*) FROM fact_player_recommendations WHERE lean IS NOT NULL GROUP BY lean").fetchall()
    )
    print(f"  Verdict counts (PDF expects Overvalued=33, Undervalued=60, Fair=239, CBA-set=100, Not enough minutes=24): {verdict_counts}")
    print(f"  Lean counts    (PDF expects 46 total leans): {lean_counts}")
    print("All QA assertions PASSED.")


# ---------------------------------------------------------------------------
# 5. CLI Entry Point
# ---------------------------------------------------------------------------

def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Build Team 51 DuckDB Star Schema Warehouse (v10 aligned)")
    parser.add_argument("--data-dir", type=Path, default=Path("data/cleaned"), help="Directory with the 6 cleaned CSVs")
    parser.add_argument("--model-dir", type=Path, default=Path("data/model_outputs"), help="Directory with frozen v10 model CSVs")
    parser.add_argument("--db-path", type=Path, default=Path("data/nba_contracts.duckdb"), help="Output DuckDB path")
    parser.add_argument("--cap-growth", type=float, default=0.05, help="Annual cap growth beyond 2027 (v10 PDF: 0.05)")
    return parser.parse_args()


if __name__ == "__main__":
    args = parse_args()
    build_warehouse(
        data_dir=args.data_dir,
        model_dir=args.model_dir,
        db_path=args.db_path,
        cap_growth=args.cap_growth,
    )
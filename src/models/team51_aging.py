"""
team51_aging.py  -  the Aging Projections Model (v4.1) as an importable module.

Same math as Team51_Aging_Projections_latest.ipynb, packaged so the connected fair-pay pipeline can
call it "as of" any season (needed for honest backtests).

Usage
-----
    import team51_aging as aging
    aging.init(psm)                         # psm = player_season_master DataFrame
    eng  = aging.fit(cutoff=2024)           # uses only seasons <= 2024
    proj = aging.project(eng, rows, H=3)    # rows = player-seasons to project from (one row per player)
    # proj: player_id, origin, h, age, proj (VORP), proj_bpm, proj_games, proj_mpg
    # projected season = origin + h
"""
import itertools
import numpy as np
import pandas as pd

STATS = {"bpm": ("mp", 1000.0), "g_share": (None, 1.0), "mpg": ("g", 40.0)}   # stat: (playing-time weight, unit)
CLIP = {"bpm": (-8, 14), "g_share": (0, 1), "mpg": (0, 38)}
STAR_KNOT = 4.0

p = None      # player-season panel (set by init)
K = None      # VORP identity constant (set by init)
LAST = None   # last completed season
_FIT_CACHE = {}


def init(psm):
    """Build the panel from player_season_master. Must be called once before fit/project."""
    global p, K, LAST
    _FIT_CACHE.clear()
    q = psm[["player_id", "season", "age", "g", "mp", "bpm", "vorp"]].copy()
    tg = psm["team_wins"] + psm["team_losses"]
    q["team_games"] = tg.fillna(tg.groupby(psm["season"]).transform("median"))
    q["g_share"] = (q["g"] / q["team_games"]).clip(0, 1)
    q["mpg"] = np.where(q["g"] > 0, q["mp"] / q["g"], 0.0)
    a = np.sum(q["vorp"] * (q["bpm"] + 2) * q["mp"]) / np.sum(((q["bpm"] + 2) * q["mp"]) ** 2)
    p, K, LAST = q, 1 / a, int(q["season"].max())
    return p


def vorp_from(bpm, g_share, mpg):
    return (bpm + 2) * (g_share * 82) * mpg / K


def lagged(rows, lags=3):
    out = rows[["player_id", "season", "age"]].copy()
    for L in range(lags):
        sub = p[["player_id", "season", "bpm", "g_share", "mpg", "mp", "g"]].copy()
        sub["season"] += L
        out = out.merge(sub.rename(columns={c: f"{c}_{L}" for c in sub.columns if c not in ("player_id", "season")}),
                        on=["player_id", "season"], how="left")
    return out


def marcel_base(lag, W, R, prior):
    res = {}
    for stat, (pt, unit) in STATS.items():
        num = np.zeros(len(lag)); den = np.zeros(len(lag))
        for L, w in enumerate(W):
            x = lag[f"{stat}_{L}"].to_numpy()
            ptw = lag[f"{pt}_{L}"].to_numpy() / unit if pt else np.ones(len(lag))
            ok = ~np.isnan(x)
            num[ok] += w * ptw[ok] * x[ok]; den[ok] += w * ptw[ok]
        res[stat] = (num + R[stat] * prior[stat]) / (den + R[stat])
    return pd.DataFrame(res, index=lag.index)


def one_year_pairs(cutoff):
    cur = p[(p["mp"] >= 500) & (p["season"] < cutoff)]
    lag = lagged(cur)
    nxt = p[["player_id", "season", "bpm", "g_share", "mpg", "vorp", "mp"]].copy(); nxt["season"] -= 1
    return lag.merge(nxt.rename(columns={c: c + "_n" for c in ["bpm", "g_share", "mpg", "vorp", "mp"]}),
                     on=["player_id", "season"])


def project(eng, rows, H):
    lag = lagged(rows); b = marcel_base(lag, eng["W"], eng["R"], eng["prior"])
    if eng.get("star_k"):
        b["bpm"] = b["bpm"] + eng["star_k"] * np.maximum(0, b["bpm"] - eng["knot"])
    out = []
    for h in range(1, H + 1):
        st = {}
        for s in STATS:
            adj = (eng["level"][s] + sum(eng["damp"] ** j * np.polyval(eng["age"][s], lag["age"] + j) for j in range(h))
                   if eng["aging"] else 0)
            st[s] = np.clip(b[s] + adj, *CLIP[s])
        out.append(pd.DataFrame({"player_id": lag["player_id"], "origin": lag["season"], "h": h, "age": lag["age"],
                                 "proj": vorp_from(st["bpm"], st["g_share"], st["mpg"]),
                                 "proj_bpm": st["bpm"], "proj_games": st["g_share"] * 82, "proj_mpg": st["mpg"]}))
    return pd.concat(out, ignore_index=True)


def fit(cutoff):
    """Fit the v4.1 engine using only seasons <= cutoff (cached)."""
    if cutoff in _FIT_CACHE:
        return _FIT_CACHE[cutoff]
    tr = one_year_pairs(cutoff)
    prior = {"bpm": np.average(tr["bpm_n"], weights=tr["mp_n"]), "g_share": tr["g_share_n"].mean(), "mpg": tr["mpg_n"].mean()}
    best = None
    for W, rb, rg, rm in itertools.product([(5, 4, 3), (5, 3, 2), (6, 3, 1), (3, 2, 1), (1, 0, 0)],
                                           [1, 2, 3, 4, 6], [3, 5, 8, 12, 20, 30], [0, 0.05, 0.1, 0.25]):
        R = {"bpm": rb, "g_share": rg, "mpg": rm}
        b = marcel_base(tr, W, R, prior)
        mae = np.mean(np.abs(vorp_from(b["bpm"], b["g_share"], b["mpg"]) - tr["vorp_n"]))
        if best is None or mae < best[0]:
            best = (mae, W, R)
    _, W, R = best
    b = marcel_base(tr, W, R, prior)
    wts = np.sqrt(np.minimum(tr["mp_0"], tr["mp_n"]))
    age, level = {}, {}
    for s_ in STATS:
        c = np.polyfit(tr["age"], tr[f"{s_}_n"] - b[s_], 2, w=wts)
        level[s_] = np.average(np.polyval(c, tr["age"]), weights=wts ** 2)
        c[-1] -= level[s_]; age[s_] = c
    resid = tr["bpm_n"] - (b["bpm"] + level["bpm"] + np.polyval(age["bpm"], tr["age"]))
    x = np.maximum(0, b["bpm"] - STAR_KNOT)
    star_k = max(0.0, float(np.sum(tr["mp_n"] * x * resid) / np.sum(tr["mp_n"] * x * x)))
    eng = {"W": W, "R": R, "prior": prior, "age": age, "level": level, "aging": True, "damp": 1.0,
           "star_k": star_k, "knot": STAR_KNOT}
    rows = p[(p["season"] <= cutoff - 2) & (p["mp"] >= 500)]
    if len(rows):
        best = None
        for lam in [0.5, 0.6, 0.7, 0.8, 0.9, 1.0]:
            d = project({**eng, "damp": lam}, rows, cutoff - int(rows["season"].min()))
            d = d.assign(season=d["origin"] + d["h"]).query("h >= 2 and season <= @cutoff")
            d = d.merge(p[["player_id", "season", "vorp"]], on=["player_id", "season"])
            m_ = np.mean(np.abs(d["proj"] - d["vorp"]))
            if best is None or m_ < best[0]:
                best = (m_, lam)
        eng["damp"] = best[1]
    _FIT_CACHE[cutoff] = eng
    return eng


def project_asof(S, rows, H):
    """Projections a forecaster could have made at the end of season S (engine fit on seasons <= S)."""
    return project(fit(S), rows, H)
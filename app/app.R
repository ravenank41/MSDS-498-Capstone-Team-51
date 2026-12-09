# Team 51 - NBA Contract Evaluation Tool (Unified DuckDB + Hybrid RAG Edition)
#
# One-time R package install (R 4.6+ recommended for duckdb >= 2.0.0 binaries):
#   install.packages(c(
#     "shiny", "bslib", "ggplot2", "dplyr",
#     "htmltools", "DT", "DBI", "duckdb", "httr2", "commonmark"
#   ), type = "binary")

library(shiny)
library(bslib)
library(ggplot2)
library(dplyr)
library(htmltools)
library(DT)
library(DBI)
library(duckdb)
library(httr2)
library(commonmark)

# Prevent any attached package from masking shiny::validate()
validate <- shiny::validate

# --------------------------------------------------------------------------- #
# Config / palette
# --------------------------------------------------------------------------- #
FIRST_CONTRACT_YEAR <- 2027     # 2026-27 active contract season
LAST_COMPLETED_YEAR <- 2026     # 2025-26 last completed stat season
TRADE_SEASONS       <- FIRST_CONTRACT_YEAR:2032
CAP_GROWTH          <- 0.05     # matches v10 notebook assumption
TAX_RATE            <- 1.5      # flat illustrative rate (matches v10)
REBUILD_WINS        <- 30       # matches v10 decision engine
CONTEND_WINS        <- 48
CBA_2023_CAP        <- 136021000
CBA_2023_MID_ADDON  <- 7500000
CBA_TPE_ALLOWANCE   <- 250000
RAG_API_URL         <- Sys.getenv("TEAM51_RAG_URL", unset = "http://127.0.0.1:8000")

BG        <- "#0B1D33"
BG2       <- "#06121F"
FG        <- "#E9ECEF"
MUTED     <- "#AEB8C4"
GRID      <- "#1C2F45"
TEAM_RED  <- "#C8102E"
TEAM_BLUE <- "#1D428A"

ARCH_COLORS <- c(
  "Primary Creators" = "#C8102E", "Scoring Wings" = "#1D428A",
  "Traditional Bigs" = "#F58426", "Versatile Forwards" = "#2E8B57",
  "Point-of-Attack Defenders" = "#6A4C93", "3-and-D Shooters" = "#17A2B8",
  "Backup Playmakers" = "#E4A000"
)
REAL_ARCHETYPES <- names(ARCH_COLORS)

TEAM_META <- tibble::tribble(
  ~abbr, ~name,                    ~primary,  ~espn,
  "ATL", "Atlanta Hawks",          "#E03A3E", "atl",
  "BOS", "Boston Celtics",         "#007A33", "bos",
  "BRK", "Brooklyn Nets",          "#000000", "bkn",
  "CHO", "Charlotte Hornets",      "#1D1160", "cha",
  "CHI", "Chicago Bulls",          "#CE1141", "chi",
  "CLE", "Cleveland Cavaliers",    "#860038", "cle",
  "DAL", "Dallas Mavericks",       "#00538C", "dal",
  "DEN", "Denver Nuggets",         "#0E2240", "den",
  "DET", "Detroit Pistons",        "#C8102E", "det",
  "GSW", "Golden State Warriors",  "#1D428A", "gs",
  "HOU", "Houston Rockets",        "#CE1141", "hou",
  "IND", "Indiana Pacers",         "#002D62", "ind",
  "LAC", "Los Angeles Clippers",   "#C8102E", "lac",
  "LAL", "Los Angeles Lakers",     "#552583", "lal",
  "MEM", "Memphis Grizzlies",      "#5D76A9", "mem",
  "MIA", "Miami Heat",             "#98002E", "mia",
  "MIL", "Milwaukee Bucks",        "#00471B", "mil",
  "MIN", "Minnesota Timberwolves", "#0C2340", "min",
  "NOP", "New Orleans Pelicans",   "#0C2340", "no",
  "NYK", "New York Knicks",        "#006BB6", "ny",
  "OKC", "Oklahoma City Thunder",  "#007AC1", "okc",
  "ORL", "Orlando Magic",          "#0077C0", "orl",
  "PHI", "Philadelphia 76ers",     "#006BB6", "phi",
  "PHO", "Phoenix Suns",           "#1D1160", "phx",
  "POR", "Portland Trail Blazers", "#E03A3E", "por",
  "SAC", "Sacramento Kings",       "#5A2D81", "sac",
  "SAS", "San Antonio Spurs",      "#C4CED4", "sa",
  "TOR", "Toronto Raptors",        "#CE1141", "tor",
  "UTA", "Utah Jazz",              "#002B5C", "utah",
  "WAS", "Washington Wizards",     "#002B5C", "wsh"
)

logo_url <- function(abbr) {
  s <- TEAM_META$espn[match(abbr, TEAM_META$abbr)]
  if (is.na(s)) NA_character_ else sprintf("https://a.espncdn.com/i/teamlogos/nba/500/%s.png", s)
}
team_color <- function(abbr) {
  v <- TEAM_META$primary[match(abbr, TEAM_META$abbr)]
  if (length(v) == 0 || is.na(v)) TEAM_RED else v
}
bar_color <- function(abbr) {
  col <- team_color(abbr)
  if (identical(toupper(col), "#000000")) "#5C6F84" else col
}
contrast_text <- function(hex) {
  rgb  <- grDevices::col2rgb(hex)
  luma <- 0.299 * rgb[1] + 0.587 * rgb[2] + 0.114 * rgb[3]
  if (luma > 165) "#06121F" else "#FFFFFF"
}
team_name <- function(abbr) {
  nm <- TEAM_META$name[match(abbr, TEAM_META$abbr)]
  ifelse(is.na(nm), abbr, nm)
}
season_label <- function(y) sprintf("%d-%s", y - 1, substr(as.character(y), 3, 4))
fmtM <- function(x) ifelse(is.na(x), "-", paste0("$", formatC(x / 1e6, format = "f", digits = 1), "M"))
fmtM_raw <- function(m) ifelse(is.na(m), "-", paste0("$", formatC(m, format = "f", digits = 1), "M"))
fmtSignedM <- function(m) {
  ifelse(is.na(m), "-", paste0(ifelse(m >= 0, "+$", "-$"), formatC(abs(m), format = "f", digits = 1), "M"))
}

short_name <- function(nm) {
  vapply(nm, function(x) {
    if (is.na(x) || !nzchar(trimws(x))) return(NA_character_)
    parts <- strsplit(trimws(x), "\\s+")[[1]]
    if (length(parts) <= 1) return(x)
    first_init <- paste0(substr(parts[1], 1, 1), ".")
    suffixes <- c("Jr.", "Jr", "Sr.", "Sr", "II", "III", "IV", "V")
    if (length(parts) >= 3 && parts[length(parts)] %in% suffixes) {
      last_part <- paste(parts[(length(parts) - 1):length(parts)], collapse = " ")
    } else {
      last_part <- parts[length(parts)]
    }
    paste(first_init, last_part)
  }, character(1), USE.NAMES = FALSE)
}

verdict_color <- function(v) {
  if (is.na(v) || !nzchar(v)) return(MUTED)
  switch(v,
    "Undervalued"        = "#2E8B57",
    "Fair"               = "#F58426",
    "Overvalued"         = TEAM_RED,
    "CBA-set"            = "#17A2B8",
    "Not enough minutes" = MUTED,
    MUTED
  )
}

dark_gg <- function() {
  theme_minimal(base_size = 12) + theme(
    plot.background   = element_rect(fill = BG2, color = NA),
    panel.background  = element_rect(fill = BG2, color = NA),
    panel.grid        = element_line(color = GRID),
    text              = element_text(color = FG),
    axis.text         = element_text(color = MUTED),
    legend.background = element_rect(fill = BG2, color = NA),
    legend.key        = element_rect(fill = BG2, color = NA)
  )
}

# --------------------------------------------------------------------------- #
# Load Canonical Star Schema from DuckDB 2.0 (read_only = TRUE)
# --------------------------------------------------------------------------- #
find_path <- function(rel_candidates) {
  for (p in rel_candidates) if (nzchar(p) && file.exists(p)) return(normalizePath(p, winslash = "/"))
  NA_character_
}

DB_PATH <- find_path(c(
  Sys.getenv("NBA_DB_PATH", unset = ""),
  "data/nba_contracts.duckdb",
  "../data/nba_contracts.duckdb",
  "nba_contracts.duckdb"
))

if (is.na(DB_PATH)) {
  stop("Could not find 'nba_contracts.duckdb'. Run src/warehouse/build_star_schema.py first.")
}

load_warehouse <- function(db_path) {
  con <- DBI::dbConnect(duckdb::duckdb(), dbdir = db_path, read_only = TRUE)
  on.exit(DBI::dbDisconnect(con, shutdown = TRUE), add = TRUE)

  # Gracefully join dim_player_jerseys if loaded via src/warehouse/load_jerseys.py
  has_jerseys <- DBI::dbGetQuery(con, "
    SELECT COUNT(*) AS n
    FROM information_schema.tables
    WHERE table_name = 'dim_player_jerseys'
  ")$n[1] > 0

  jersey_col  <- if (has_jerseys) "dj.jersey_number AS jersey," else "CAST(NULL AS VARCHAR) AS jersey,"
  jersey_join <- if (has_jerseys) "LEFT JOIN dim_player_jerseys dj USING (player_id)" else ""

  # Inspect fact_player_season columns so per-game counting stats resolve safely
  fps_cols <- DBI::dbGetQuery(con, "
    SELECT column_name
    FROM information_schema.columns
    WHERE table_name = 'fact_player_season'
  ")$column_name
  fps_lower <- tolower(fps_cols)

  pick_fps_col <- function(candidates, alias, fallback_regex = NULL) {
    for (cand in candidates) {
      idx <- match(tolower(cand), fps_lower)
      if (!is.na(idx)) {
        return(sprintf('f."%s" AS %s', fps_cols[idx], alias))
      }
    }
    if (!is.null(fallback_regex)) {
      hits <- which(grepl(fallback_regex, fps_lower, perl = TRUE))
      if (length(hits) > 0) {
        return(sprintf('f."%s" AS %s', fps_cols[hits[1]], alias))
      }
    }
    sprintf("CAST(NULL AS DOUBLE) AS %s", alias)
  }

  pg_select_sql <- paste(
    c(
      pick_fps_col(c("pg_pts_per_game", "pg_pts", "pts_per_game", "pts_pg", "ppg"), "pts_pg", "^pg_.*pts"),
      pick_fps_col(c("pg_trb_per_game", "pg_trb", "pg_reb_per_game", "pg_reb", "trb_per_game", "reb_per_game", "trb_pg", "reb_pg", "rpg"), "reb_pg", "^pg_.*(trb|reb)"),
      pick_fps_col(c("pg_ast_per_game", "pg_ast", "ast_per_game", "ast_pg", "apg"), "ast_pg", "^pg_.*ast"),
      pick_fps_col(c("pg_stl_per_game", "pg_stl", "stl_per_game", "stl_pg", "spg"), "stl_pg", "^pg_.*stl"),
      pick_fps_col(c("pg_blk_per_game", "pg_blk", "blk_per_game", "blk_pg", "bpg"), "blk_pg", "^pg_.*blk"),
      pick_fps_col(c("onoff_2yr_avg", "onoff_clipped", "pbp_plus_minus_net"), "onoff_2yr_avg")
    ),
    collapse = ",\n      "
  )

  # Unified active 2026-27 player overview (456 rows) with active-team salary + latest stats
  cc <- DBI::dbGetQuery(con, paste0("
    WITH latest_stats AS (
      SELECT
        player_id, pos, vorp, bpm, usg, ts, max_tier
      FROM fact_player_season
      QUALIFY ROW_NUMBER() OVER (
        PARTITION BY player_id
        ORDER BY season_id DESC, mp DESC NULLS LAST
      ) = 1
    ),
    sal27 AS (
      SELECT player_id, salary, commit_pct_cap
      FROM fact_contract_valuations
      WHERE season_id = 2027 AND is_dead_money = FALSE
      QUALIFY ROW_NUMBER() OVER (
        PARTITION BY player_id
        ORDER BY salary DESC NULLS LAST
      ) = 1
    )
    SELECT
      v.player_id,
      v.player_name AS player,
      ", jersey_col, "
      v.team,
      v.team_full_name,
      v.archetype,
      ls.pos,
      v.age_now,
      v.experience,
      v.contract_type,
      v.years_remaining,
      v.final_season_label,
      v.decision_point,
      s27.salary,
      COALESCE(v.pay_2026_27_pct_cap, s27.commit_pct_cap) AS pay_2026_27_pct_cap,
      r.total_remaining,
      v.fair_2026_27_pct_cap,
      v.next_deal_fair_pct_cap,
      v.next_deal_fair_lo,
      v.next_deal_fair_hi,
      v.overpay_M,
      v.tax_cost_M,
      v.stake_M,
      v.verdict,
      v.lean,
      v.final_call,
      v.flags,
      ls.vorp,
      ls.bpm,
      ls.usg,
      ls.ts,
      ls.max_tier
    FROM vw_gm_player_overview v
    JOIN fact_player_recommendations r USING (player_id)
    LEFT JOIN sal27 s27 USING (player_id)
    LEFT JOIN latest_stats ls USING (player_id)
    ", jersey_join, "
    ORDER BY v.player_name_ascii
  "))

  # Active contract trajectories (1,106 rows, 2027-2032, dead money excluded)
  cyv <- DBI::dbGetQuery(con, "
    SELECT * FROM vw_contract_trajectory
    ORDER BY player_id, season_id
  ")

  # Active committed salaries by player-season in exact USD (dead money excluded)
  cl_cur <- DBI::dbGetQuery(con, "
    SELECT player_id, team_id AS team, season_id AS season, salary
    FROM fact_contract_valuations
    WHERE is_dead_money = FALSE
    ORDER BY player_id, season_id
  ") %>% distinct(player_id, season, .keep_all = TRUE)

  # Team cap outlook (390 rows: 30 teams x 2020-2032)
  team_cap <- DBI::dbGetQuery(con, "
    SELECT * FROM vw_team_cap_outlook
    ORDER BY team, season_id
  ")

  # Season cap thresholds (2020-2032, actual + 5%/yr projected)
  seasons <- DBI::dbGetQuery(con, "SELECT * FROM dim_season ORDER BY season_id")

  # Historical player seasons (3,494 rows, 2020-2026) with per-game & advanced stats
  psm <- DBI::dbGetQuery(con, paste0("
    SELECT
      p.player_name AS player,
      f.player_id, f.season_id AS season, f.team_id AS team,
      f.pos, f.age, f.g, f.mp, f.vorp, f.bpm, f.ws, f.usg, f.ts,
      ", pg_select_sql, ",
      f.salary, f.salary_M, f.cap_pct, f.cap_pct_points
    FROM fact_player_season f
    JOIN dim_player p USING (player_id)
    ORDER BY p.player_name, f.season_id
  "))

  # Forward v4.1 aging projections (3,036 rows: 506 players x 2027-2032)
  # proj_wins = proj_vorp * 2.7 (wins above replacement, matches Trade Insights)
  aging <- DBI::dbGetQuery(con, "
    SELECT
      p.player_name AS player,
      a.player_id, a.season_id AS season, a.proj_age,
      a.proj_vorp, a.vorp_low, a.vorp_high, a.proj_bpm,
      a.proj_vorp * 2.7 AS proj_wins,
      a.proj_games, a.proj_mpg
    FROM fact_aging_projections a
    JOIN dim_player p USING (player_id)
    ORDER BY p.player_name, a.season_id
  ")

  list(
    cc = cc, cyv = cyv, cl_cur = cl_cur,
    team_cap = team_cap, seasons = seasons, psm = psm, aging = aging
  )
}

wh       <- load_warehouse(DB_PATH)
cc       <- wh$cc
cyv      <- wh$cyv
cl_cur   <- wh$cl_cur
team_cap <- wh$team_cap
seasons  <- wh$seasons
psm      <- wh$psm
aging    <- wh$aging

# Cap, Tax & 2023 CBA Trade-Matching Helpers (100% DuckDB-backed)
thresholds_for <- function(s) {
  r <- seasons[seasons$season_id == s, ]
  if (nrow(r) >= 1) {
    r <- r[1, ]
    return(c(cap = r$salary_cap, tax = r$tax_line, apron1 = r$first_apron, apron2 = r$second_apron))
  }
  ok <- seasons[!is.na(seasons$second_apron), ]
  last <- max(ok$season_id)
  r <- ok[ok$season_id == last, ][1, ]
  g <- (1 + CAP_GROWTH)^max(0, s - last)
  c(cap = r$salary_cap * g, tax = r$tax_line * g, apron1 = r$first_apron * g, apron2 = r$second_apron * g)
}

status_for <- function(pay, s) {
  t <- thresholds_for(s)
  if (is.na(pay)) "-"
  else if (!is.na(t[["apron2"]]) && pay >= t[["apron2"]]) "Over 2nd apron"
  else if (!is.na(t[["apron1"]]) && pay >= t[["apron1"]]) "Over 1st apron"
  else if (!is.na(t[["tax"]])    && pay >= t[["tax"]])    "Taxpayer"
  else if (!is.na(t[["cap"]])    && pay >= t[["cap"]])    "Over cap"
  else "Under cap"
}

tax_bill <- function(pay, s) TAX_RATE * max(0, pay - thresholds_for(s)[["tax"]])

# 2023 CBA Art. VII §6(j) Expanded Traded Player Exception bands (indexed to season cap)
cba_expanded_match <- function(out_sal, s = FIRST_CONTRACT_YEAR) {
  cap_s     <- thresholds_for(s)[["cap"]]
  mid_addon <- round(CBA_2023_MID_ADDON * (cap_s / CBA_2023_CAP), -3)  # $9,096,000 for 2026-27
  t1_max    <- mid_addon - CBA_TPE_ALLOWANCE                           # $8,846,000
  t2_max    <- (mid_addon - CBA_TPE_ALLOWANCE) / 0.25                  # $35,384,000

  if (out_sal <= t1_max) {
    list(
      allowed = 2.00 * out_sal + CBA_TPE_ALLOWANCE,
      band = sprintf("Tier 1: 200%% + $0.25M (outgoing <= %s)", fmtM(t1_max))
    )
  } else if (out_sal <= t2_max) {
    list(
      allowed = out_sal + mid_addon,
      band = sprintf("Tier 2: Outgoing + %s (%s–%s)", fmtM(mid_addon), fmtM(t1_max), fmtM(t2_max))
    )
  } else {
    list(
      allowed = 1.25 * out_sal + CBA_TPE_ALLOWANCE,
      band = sprintf("Tier 3: 125%% + $0.25M (outgoing > %s)", fmtM(t2_max))
    )
  }
}

# Exact 2nd-apron non-aggregation check: can every incoming salary fit inside a
# single outgoing salary's 100% capacity without combining outgoing salaries?
can_match_no_agg <- function(out_sals, in_sals) {
  in_sals  <- sort(in_sals[!is.na(in_sals) & in_sals > 0], decreasing = TRUE)
  out_sals <- sort(out_sals[!is.na(out_sals) & out_sals > 0], decreasing = TRUE)
  if (!length(in_sals)) return(TRUE)
  if (!length(out_sals) || sum(in_sals) > sum(out_sals) + 1e-6) return(FALSE)
  if (in_sals[1] > out_sals[1] + 1e-6) return(FALSE)

  assign_rec <- function(idx, rem) {
    if (idx > length(in_sals)) return(TRUE)
    need  <- in_sals[idx]
    tried <- numeric(0)
    for (j in seq_along(rem)) {
      if (rem[j] + 1e-6 >= need && !(rem[j] %in% tried)) {
        tried <- c(tried, rem[j])
        next_rem <- rem
        next_rem[j] <- next_rem[j] - need
        if (assign_rec(idx + 1L, next_rem)) return(TRUE)
      }
    }
    FALSE
  }
  assign_rec(1L, out_sals)
}

wins_prev <- team_cap %>%
  filter(season_id == FIRST_CONTRACT_YEAR) %>%
  select(team, wins = wins_context) %>%
  distinct(team, .keep_all = TRUE)

timeline_of <- function(ab) {
  w <- wins_prev$wins[match(ab, wins_prev$team)]
  lab <- if (is.na(w)) "Unknown"
         else if (w <= REBUILD_WINS) "Rebuilding"
         else if (w >= CONTEND_WINS) "Contending"
         else "Middle of the pack"
  list(label = lab, wins = w)
}

# Archetype-based similarity reference (with committed contract years & total from DuckDB)
SIM_FEAT <- c("vorp", "bpm", "usg", "ts", "age_now")
sim_ref <- cc %>% filter(archetype %in% REAL_ARCHETYPES)
for (f in SIM_FEAT) sim_ref[[f]] <- suppressWarnings(as.numeric(sim_ref[[f]]))
sim_ref <- sim_ref %>% filter(if_all(all_of(SIM_FEAT), ~ !is.na(.)))
SIM_MU <- sapply(sim_ref[SIM_FEAT], mean)
SIM_SD <- sapply(sim_ref[SIM_FEAT], sd)

similar_players <- function(pid, k = 5) {
  row <- sim_ref[sim_ref$player_id == pid, ]
  if (nrow(row) == 0) return(NULL)
  arch <- row$archetype[1]
  pool <- sim_ref[sim_ref$archetype == arch & sim_ref$player_id != pid, ]
  if (nrow(pool) == 0) return(NULL)
  z <- scale(as.matrix(pool[SIM_FEAT]), center = SIM_MU, scale = SIM_SD)
  q <- (unlist(row[1, SIM_FEAT]) - SIM_MU) / SIM_SD
  d <- sqrt(rowSums(sweep(z, 2, q)^2))
  max_d <- if (max(d) == 0) 1 else max(d)
  pool$dist <- d
  pool$sim <- round((1 - d / max_d) * 100)
  pool <- pool[order(pool$dist), ][seq_len(min(k, nrow(pool))), ]

  # Compute active committed years & total contract value from DuckDB cl_cur (cc fallback)
  pool$ccl_years <- NA_integer_
  pool$ccl_total <- NA_real_
  if (!is.null(cl_cur) && nrow(cl_cur) > 0) {
    ccl_sub <- cl_cur %>% filter(player_id %in% pool$player_id, season >= FIRST_CONTRACT_YEAR)
    if (nrow(ccl_sub) > 0) {
      ccl_sum <- ccl_sub %>%
        group_by(player_id) %>%
        summarise(
          ccl_years = dplyr::n_distinct(season),
          ccl_total = sum(suppressWarnings(as.numeric(salary)), na.rm = TRUE),
          .groups = "drop"
        )
      pool <- pool %>%
        select(-ccl_years, -ccl_total) %>%
        left_join(ccl_sum, by = "player_id")
    }
  }

  n_years <- pmax(1L, dplyr::coalesce(as.integer(pool$ccl_years), as.integer(pool$years_remaining), 1L))
  tot_val <- dplyr::coalesce(
    pool$ccl_total,
    suppressWarnings(as.numeric(pool$total_remaining)),
    suppressWarnings(as.numeric(pool$salary))
  )

  data.frame(
    player_id    = pool$player_id,
    player       = pool$player,
    short_player = short_name(pool$player),
    team         = ifelse(is.na(pool$team), "-", pool$team),
    pos          = ifelse(is.na(pool$pos), "-", pool$pos),
    archetype    = pool$archetype,
    value        = tot_val,
    years        = n_years,
    verdict      = pool$verdict,
    sim          = pool$sim,
    stringsAsFactors = FALSE
  )
}

teams_available <- sort(intersect(TEAM_META$abbr, unique(cc$team[!is.na(cc$team)])))
DEFAULT_TEAM <- if ("CLE" %in% teams_available) "CLE" else teams_available[1]

players_of <- function(team) {
  d <- cc %>% filter(team == !!team, !is.na(player)) %>% arrange(player)
  setNames(d$player_id, d$player)
}

default_pl <- players_of(DEFAULT_TEAM)
mobley_id  <- cc$player_id[cc$team == DEFAULT_TEAM & cc$player == "Evan Mobley"]
DEFAULT_PLAYER <- if (length(mobley_id) >= 1) mobley_id[1] else unname(default_pl[1])

all_players_df <- cc %>% filter(!is.na(player)) %>% distinct(player_id, .keep_all = TRUE) %>% arrange(player)
all_player_choices <- setNames(
  all_players_df$player_id,
  sprintf("%s (%s)", all_players_df$player, ifelse(is.na(all_players_df$team), "FA", all_players_df$team))
)

hist_players_df <- psm %>%
  filter(!is.na(player)) %>%
  group_by(player_id) %>%
  summarise(
    player      = dplyr::last(player),
    last_team   = dplyr::last(team),
    last_season = max(season, na.rm = TRUE),
    .groups     = "drop"
  ) %>%
  arrange(player, desc(last_season))
dup_hist <- duplicated(hist_players_df$player) | duplicated(hist_players_df$player, fromLast = TRUE)
hist_player_choices <- setNames(
  hist_players_df$player_id,
  ifelse(
    dup_hist,
    sprintf("%s (%s, %s)", hist_players_df$player, coalesce(hist_players_df$last_team, "-"), season_label(hist_players_df$last_season)),
    hist_players_df$player
  )
)
tatum_id <- hist_players_df$player_id[hist_players_df$player == "Jayson Tatum"]
DEFAULT_HIST_PLAYER <- if (length(tatum_id) >= 1) tatum_id[1] else unname(hist_player_choices[1])

# --------------------------------------------------------------------------- #
# Helper: Call Python RAG Sidecar (httr2)
# --------------------------------------------------------------------------- #
parse_resp_json_safe <- function(resp) {
  if (!httr2::resp_has_body(resp)) return(NULL)
  ct <- httr2::resp_content_type(resp)
  if (!is.na(ct) && grepl("json", ct, ignore.case = TRUE)) {
    tryCatch(httr2::resp_body_json(resp, simplifyVector = FALSE), error = function(e) NULL)
  } else {
    NULL
  }
}

rag_health_check <- function() {
  tryCatch({
    resp <- httr2::request(paste0(RAG_API_URL, "/health")) |>
      httr2::req_timeout(1) |>
      httr2::req_error(is_error = function(r) FALSE) |>
      httr2::req_perform()
    if (httr2::resp_status(resp) == 200) parse_resp_json_safe(resp) else NULL
  }, error = function(e) NULL)
}

rag_ask <- function(question) {
  resp <- tryCatch(
    httr2::request(paste0(RAG_API_URL, "/ask")) |>
      httr2::req_body_json(list(question = question)) |>
      httr2::req_timeout(120) |>
      httr2::req_error(is_error = function(r) FALSE) |>
      httr2::req_perform(),
    error = function(e) e
  )

  if (inherits(resp, "error")) {
    return(list(ok = FALSE, error = paste0(
      "Could not reach RAG sidecar at ", RAG_API_URL,
      " (", conditionMessage(resp), "). Start it with: uvicorn src.rag.api_server:app --host 127.0.0.1 --port 8000"
    )))
  }

  status <- httr2::resp_status(resp)
  body   <- parse_resp_json_safe(resp)

  if (status != 200) {
    raw_txt <- if (is.null(body) && httr2::resp_has_body(resp)) {
      substr(trimws(httr2::resp_body_string(resp)), 1, 240)
    } else ""
    err_msg <- if (!is.null(body) && !is.null(body$error)) {
      as.character(body$error)
    } else if (nzchar(raw_txt)) {
      sprintf("HTTP %d: %s", status, raw_txt)
    } else {
      sprintf("HTTP %d from RAG sidecar.", status)
    }
    return(list(ok = FALSE, error = err_msg))
  }

  if (is.null(body)) {
    return(list(ok = FALSE, error = "RAG sidecar returned HTTP 200 with a non-JSON body."))
  }

  list(ok = TRUE, data = body)
}

rag_reset <- function() {
  tryCatch({
    resp <- httr2::request(paste0(RAG_API_URL, "/reset")) |>
      httr2::req_method("POST") |>
      httr2::req_timeout(5) |>
      httr2::req_error(is_error = function(r) FALSE) |>
      httr2::req_perform()
    httr2::resp_status(resp) == 200
  }, error = function(e) FALSE)
}

# --------------------------------------------------------------------------- #
# UI & Styling
# --------------------------------------------------------------------------- #
dark_theme <- bs_theme(version = 5, bg = BG, fg = FG, primary = TEAM_RED, secondary = TEAM_BLUE)

app_css <- paste0(
  sprintf(":root { --bg:%s; --bg2:%s; --fg:%s; --muted:%s; --grid:%s; --red:%s; --blue:%s; }\n",
          BG, BG2, FG, MUTED, GRID, TEAM_RED, TEAM_BLUE),
  "
  .card { background: var(--bg2) !important; border-color: var(--grid) !important; margin-bottom: 0 !important; }
  .card-header { padding: 0.45rem 0.85rem !important; font-size: 0.88rem !important; }
  .card-header .shiny-input-container { margin-bottom: 0 !important; }
  .card-body { padding: 0.65rem 0.85rem !important; }
  .navbar { background: var(--bg2) !important; }
  .bslib-sidebar-layout > .sidebar { background: var(--bg2) !important; }
  .bslib-grid { gap: 0.75rem !important; align-items: stretch !important; }
  .val-col { display: flex; flex-direction: column; gap: 0.75rem; height: 100%; }
  .val-bottom-card { flex: 1 1 auto; display: flex; flex-direction: column; }
  .val-bottom-card > .card-body { flex: 1 1 auto; display: flex; flex-direction: column; justify-content: center; }
  .val-bottom-card .shiny-plot-output { flex: 1 1 auto; min-height: 220px; }
  .val-fill-card { flex: 1 1 auto !important; display: flex; flex-direction: column; }
  .val-fill-card > .card-body { flex: 1 1 auto !important; display: flex; flex-direction: column; }
  .val-fill-card .plot-hover-wrap { flex: 1 1 auto !important; display: flex; flex-direction: column; min-height: 360px; }
  .val-fill-card .shiny-plot-output { flex: 1 1 auto !important; height: 100% !important; min-height: 360px; }
  .slider-card, .slider-card .card-body, #slider_ui { overflow: visible !important; }
  #slider_ui .shiny-input-container { margin-bottom: 0 !important; padding: 0 4px; }
  .sim-players-grid { display: grid; grid-template-columns: repeat(5, minmax(0, 1fr)); gap: 8px; width: 100%; align-items: stretch; }
  .sim-player-item {
    background-color: #0B192C; padding: 7px 8px; border-radius: 6px;
    border: 1px solid #1C2F45; cursor: pointer; min-width: 0;
    transition: background-color 0.15s ease, border-color 0.15s ease, transform 0.12s ease;
  }
  .sim-player-item:hover { background-color: #13263E; border-color: #3B6291; transform: translateY(-1px); }
  .stat-section-hdr {
    font-size: 0.65rem; font-weight: 700; text-transform: uppercase;
    letter-spacing: 0.06em; color: #7CC4FA; margin: 2px 0 4px 1px;
  }
  .stat-section-hdr + .stat-grid { margin-bottom: 7px; }
  .stat-grid { display: grid; grid-template-columns: repeat(3, minmax(0, 1fr)); gap: 5px; }
  .stat-tile {
    background: #0B192C; border: 1px solid #1C2F45; border-radius: 6px;
    padding: 4px 5px; text-align: center;
  }
  .stat-lbl { font-size: 0.62rem; color: var(--muted); text-transform: uppercase; letter-spacing: 0.04em; }
  .stat-val { font-size: 0.88rem; font-weight: 700; color: #FFFFFF; line-height: 1.2; margin-top: 1px; }
  .flag-pill {
    display: inline-block; background: #2B1A26; border: 1px solid #C8102E;
    color: #FFB3BE; border-radius: 999px; padding: 2px 8px; font-size: 0.68rem;
    margin: 2px 4px 2px 0; font-weight: 600;
  }
  .lean-pill {
    display: inline-block; background: #242110; border: 1px solid #E4A000;
    color: #FFE082; border-radius: 999px; padding: 1px 7px; font-size: 0.68rem;
    margin-left: 6px; font-weight: 600;
  }
  .trade-table {
    --bs-table-bg: transparent;
    --bs-table-color: var(--fg);
    --bs-table-border-color: var(--grid);
    color: var(--fg) !important;
    margin: 0 !important;
  }
  .trade-table th, .trade-table td {
    background-color: transparent !important;
    border-color: var(--grid) !important;
    vertical-align: middle;
  }
  .plot-hover-wrap { position: relative; }
  .plot-tooltip-host {
    position: absolute;
    top: 0;
    left: 0;
    pointer-events: none;
    z-index: 1000;
    display: none;
    will-change: left, top, transform;
  }
  .plot-tooltip-host .shiny-html-output.recalculating {
    opacity: 1 !important;
    transition: none !important;
  }
  .plot-tooltip {
    background: rgba(6, 18, 31, 0.96);
    border: 1px solid #3B6291;
    border-radius: 6px;
    padding: 6px 10px;
    color: #FFFFFF;
    font-size: 0.78rem;
    line-height: 1.35;
    box-shadow: 0 4px 12px rgba(0, 0, 0, 0.45);
    white-space: nowrap;
  }
  .chat-feed { max-height: 62vh; overflow-y: auto; padding-right: 6px; display: flex; flex-direction: column; gap: 12px; }
  .chat-msg { padding: 12px 14px; border-radius: 8px; font-size: 0.9rem; line-height: 1.48; }
  .chat-user { background: #132B47; border: 1px solid #284C77; align-self: flex-end; max-width: 82%; }
  .chat-bot  { background: #0B192C; border: 1px solid #1C2F45; align-self: stretch; }
  .chat-bot table { width: 100%; border-collapse: collapse; margin: 10px 0; font-size: 0.82rem; }
  .chat-bot th, .chat-bot td { border: 1px solid #1C2F45; padding: 5px 8px; text-align: left; }
  .chat-bot th { background: #13263E; color: #FFFFFF; font-weight: 600; }
  .chat-bot code { color: #7CC4FA; background: #06121F; padding: 1px 4px; border-radius: 3px; }
  .audit-drawer { margin-top: 10px; border-top: 1px solid #1C2F45; padding-top: 8px; font-size: 0.78rem; color: var(--muted); }
  .audit-drawer summary { cursor: pointer; font-weight: 600; color: #8AB4F8; }
  .audit-sql { background: #06121F; border: 1px solid #1C2F45; border-radius: 4px; padding: 6px 8px; margin: 6px 0; white-space: pre-wrap; font-family: monospace; font-size: 0.74rem; color: #DCE3EC; }
  .quick-btn { width: 100%; text-align: left; margin-bottom: 6px; font-size: 0.78rem; white-space: normal; }
  "
)

# Client-side 60fps tooltip tracking + Enter-to-send + Chat auto-scroll + Tab blur
app_js <- "
document.addEventListener('mousemove', function(e) {
  var wrap = e.target.closest('.plot-hover-wrap');
  if (!wrap) return;
  var host = wrap.querySelector('.plot-tooltip-host');
  if (!host) return;
  var rect = wrap.getBoundingClientRect();
  var x = e.clientX - rect.left;
  var y = e.clientY - rect.top;
  var flipX = x > rect.width * 0.60;
  var flipY = y < 85;
  host.style.display = 'block';
  host.style.left = Math.round(x) + 'px';
  host.style.top  = Math.round(y) + 'px';
  host.style.transform = 'translate(' + (flipX ? '-106%' : '14px') + ', ' + (flipY ? '14px' : '-108%') + ')';
});
document.addEventListener('pointerout', function(e) {
  var wrap = e.target.closest('.plot-hover-wrap');
  if (!wrap || (e.relatedTarget && wrap.contains(e.relatedTarget))) return;
  var host = wrap.querySelector('.plot-tooltip-host');
  if (host) host.style.display = 'none';
});
document.addEventListener('keydown', function(e) {
  if (e.key === 'Enter' && e.target && e.target.id === 'chat_input') {
    e.preventDefault();
    var btn = document.getElementById('chat_send');
    if (btn) btn.click();
  }
});
$(document).on('shiny:value', function(e) {
  if (e.name === 'chat_history_ui') {
    var feed = document.querySelector('.chat-feed');
    if (feed) setTimeout(function() { feed.scrollTop = feed.scrollHeight; }, 40);
  }
});
document.addEventListener('click', function(e) {
  var tab = e.target.closest('.navbar .nav-link[data-bs-toggle=tab], .navbar .nav-link[role=tab]');
  if (tab && e.detail > 0) {
    setTimeout(function() { tab.blur(); }, 0);
  }
});
"

panel_card <- function(title, ..., accent = TEAM_RED, height = NULL, class = NULL) {
  card(
    card_header(title, style = sprintf(
      "background:%s; color:#fff; font-weight:600; letter-spacing:.02em;", accent)),
    ..., height = height, class = paste("shadow-sm", class)
  )
}

# ---- Tab 1: Roster Management ---- #
roster_tab <- nav_panel(
  "Roster Management",
  layout_sidebar(
    sidebar = sidebar(
      width = 270, bg = BG2,
      selectInput("ros_team", "Team", choices = teams_available, selected = DEFAULT_TEAM),
      checkboxInput("ros_start_floor", "Start 2026-27 bar at floor ($148.5M)", value = TRUE),
      hr(),
      helpText(style = "font-size:.78rem;",
               "2026-27 active roster, v10 verdicts, and committed future payroll loaded from DuckDB. ",
               "Hover over bars or dashed threshold lines to inspect exact margins.")
    ),
    uiOutput("ros_header"),
    layout_columns(
      col_widths = c(7, 5),
      panel_card("Current Roster, Salaries & v10 Decisions", DT::DTOutput("ros_table")),
      div(
        class = "val-col",
        panel_card(
          "2026-27 Cap Hit vs. Aprons",
          div(
            class = "plot-hover-wrap",
            plotOutput(
              "ros_cap", height = "210px",
              hover = hoverOpts("ros_cap_hover", delay = 80, delayType = "throttle", nullOutside = TRUE)
            ),
            div(class = "plot-tooltip-host", uiOutput("ros_cap_tooltip"))
          ),
          accent = TEAM_BLUE
        ),
        panel_card("Front-Office Portfolio Summary", uiOutput("ros_insights"), accent = TEAM_BLUE, class = "val-bottom-card")
      )
    ),
    panel_card(
      "Cap Outlook 2026-27 to 2031-32 (Actual + 5%/yr Projected Lines)",
      div(
        class = "plot-hover-wrap",
        plotOutput(
          "ros_outlook", height = "260px",
          hover = hoverOpts("ros_outlook_hover", delay = 80, delayType = "throttle", nullOutside = TRUE)
        ),
        div(class = "plot-tooltip-host", uiOutput("ros_outlook_tooltip"))
      )
    )
  )
)

# ---- Tab 2: Valuation Engine (Final Integrated Edition) ---- #
valuation_tab <- nav_panel(
  "Valuation Engine",
  layout_sidebar(
    sidebar = sidebar(
      width = 245, bg = BG2,
      selectizeInput(
        "player_search", "Search Player",
        choices = c("Search any player..." = "", all_player_choices),
        selected = "",
        options = list(placeholder = "Type a player name...", allowEmptyOption = TRUE)
      ),
      hr(),
      selectInput("team", "Team", choices = teams_available, selected = DEFAULT_TEAM),
      selectInput("player", "Player", choices = players_of(DEFAULT_TEAM), selected = DEFAULT_PLAYER),
      hr(),
      actionButton("ask_selected_player", "Ask GM Advisor about player",
                   class = "btn-danger btn-sm w-100 fw-semibold"),
      hr(),
      helpText(style = "font-size: 0.76rem; line-height: 1.35;",
               "Season 2026-27. Expected Salary and Outcomes use canonical Team 51 v10 ",
               "(Aging v4.1 + Fair-Pay + CBA YoS clamps) via DuckDB. Move the Salary Slider ",
               "to simulate multi-year cap, outcome probabilities, and apron impact.")
    ),
    layout_columns(
      col_widths = c(3, 6, 3),

      # ----- Left Column: Player Profile + Key Player Stats + Expected Salary ----- #
      div(
        class = "val-col",
        uiOutput("profile_card"),
        panel_card(
          div(style = "display:flex; justify-content:space-between; align-items:center; width:100%;",
              span("Key Player Stats"),
              span(textOutput("stats_season_badge", inline = TRUE),
                   style = "font-size:0.72rem; font-weight:600; color:#DCE3EC;")),
          uiOutput("player_stats_window"),
          accent = TEAM_BLUE
        ),
        panel_card("Expected Salary (v10 Fair Value)", uiOutput("expected_salary"),
                   accent = TEAM_RED, class = "val-bottom-card")
      ),

      # ----- Center Column: Slider -> Cap Hit (Fills Space) -> Compact Similar Players ----- #
      div(
        class = "val-col",
        panel_card(
          div(style = "display:flex; justify-content:space-between; align-items:center; width:100%;",
              span("Salary Slider (2026-27 Simulator)"),
              span(textOutput("proposed", inline = TRUE),
                   style = "font-size:0.78rem; font-weight:500; color:#F8F9FA;")),
          uiOutput("slider_ui"),
          class = "slider-card"
        ),
        panel_card(
          div(style = "display:flex; justify-content:space-between; align-items:center; width:100%;",
              span("Cap Hit (Team Total vs. Player Impact)"),
              radioButtons("cap_chart_mode", NULL,
                           choices = c("Team Cap Impact" = "team", "Pay vs. Fair Value" = "fair"),
                           selected = "team", inline = TRUE)),
          div(
            class = "plot-hover-wrap",
            plotOutput(
              "cap_hit", height = "100%",
              hover = hoverOpts("cap_hit_hover", delay = 80, delayType = "throttle", nullOutside = TRUE)
            ),
            div(class = "plot-tooltip-host", uiOutput("cap_hit_tooltip"))
          ),
          accent = TEAM_BLUE,
          class = "val-fill-card"
        ),
        panel_card("Similar Players (Click to Inspect)", uiOutput("similar_players"))
      ),

      # ----- Right Column: Expected Outcomes -> Tax Bracket ----- #
      div(
        class = "val-col",
        panel_card("Expected Outcomes (Live Slider)", uiOutput("expected_outcomes"),
                   accent = TEAM_BLUE),
        panel_card("2026-27 Tax Bracket (Live Slider)",
                   plotOutput("tax_bracket", height = "220px"),
                   accent = TEAM_BLUE, class = "val-bottom-card")
      )
    )
  )
)

# ---- Tab 3: Trade Insights (Upgraded Before/After Simulator) ---- #
trade_tab <- nav_panel(
  "Trade Insights",
  layout_sidebar(
    sidebar = sidebar(
      width = 320, bg = BG2,
      selectInput("ta", "Team A", choices = teams_available, selected = DEFAULT_TEAM),
      selectizeInput("pa", "Players out (A)", choices = players_of(DEFAULT_TEAM),
                     multiple = TRUE, options = list(placeholder = "Select players")),
      hr(),
      selectInput("tb", "Team B", choices = teams_available,
                  selected = teams_available[teams_available != DEFAULT_TEAM][1]),
      selectizeInput("pb", "Players out (B)", choices = NULL,
                     multiple = TRUE, options = list(placeholder = "Select players")),
      hr(),
      actionButton("ask_trade_advisor", "Ask GM Advisor about this trade",
                   class = "btn-danger btn-sm w-100 fw-semibold"),
      hr(),
      helpText(style = "font-size: 0.76rem; line-height: 1.35;",
               "Wins = aging-model projected VORP x 2.7 (wins above replacement). ",
               "Contract value = v10 fair value minus committed pay over the remaining deal. ",
               "Hover over the multi-year payroll chart to inspect Before/After margins vs. thresholds.")
    ),
    uiOutput("trade_headline"),
    panel_card("Before vs. After", uiOutput("trade_scorecard")),
    layout_columns(
      col_widths = c(7, 5),
      panel_card("Players in the Deal", uiOutput("trade_players"), accent = TEAM_BLUE),
      panel_card("Fit & Warnings", uiOutput("trade_fit"), accent = TEAM_BLUE)
    ),
    layout_columns(
      col_widths = c(7, 5),
      panel_card(
        "Committed Payroll 2026-27 to 2031-32: Before vs. After",
        div(
          class = "plot-hover-wrap",
          plotOutput(
            "trade_cap", height = "300px",
            hover = hoverOpts("trade_cap_hover", delay = 80, delayType = "throttle", nullOutside = TRUE)
          ),
          div(class = "plot-tooltip-host", uiOutput("trade_cap_tooltip"))
        )
      ),
      panel_card("Trade Rules Check", uiOutput("trade_match"))
    )
  )
)

# ---- Tab 4: History + Projections ---- #
history_tab <- nav_panel(
  "History",
  layout_sidebar(
    sidebar = sidebar(
      width = 290, bg = BG2,
      radioButtons("hist_mode", "View", choices = c("Player", "Team"), selected = "Player"),
      uiOutput("hist_controls")
    ),
    panel_card(
      "Historical Trend into v10 / v4.1 Projections",
      div(
        class = "plot-hover-wrap",
        plotOutput(
          "hist_plot", height = "450px",
          hover = hoverOpts("hist_hover", delay = 80, delayType = "throttle", nullOutside = TRUE)
        ),
        div(class = "plot-tooltip-host", uiOutput("hist_tooltip"))
      )
    )
  )
)

# ---- Tab 5: GM Advisor (Hybrid RAG Sidecar) ---- #
advisor_tab <- nav_panel(
  "GM Advisor",
  value = "GM Advisor",
  layout_sidebar(
    sidebar = sidebar(
      width = 300, bg = BG2,
      uiOutput("rag_status_badge"),
      hr(),
      tags$div("Quick Front-Office Prompts", style = "font-weight:700; font-size:.82rem; margin-bottom:8px;"),
      actionButton("qp_selected",   "Evaluate current Valuation Engine player",           class = "btn-outline-light btn-sm quick-btn"),
      actionButton("qp_top5",       "Top 5 mid-contract stake (+ flags & caveats)",       class = "btn-outline-light btn-sm quick-btn"),
      actionButton("qp_teams",      "Audit CLE–NYK trade (2026-27 aprons & v10 value)",   class = "btn-outline-light btn-sm quick-btn"),
      actionButton("qp_haliburton", "Haliburton missed 2025-26: trajectory & v4.1 risk",  class = "btn-outline-light btn-sm quick-btn"),
      actionButton("qp_deadmoney",  "Audit 2026-27+ dead money & CBA stretch rule",       class = "btn-outline-light btn-sm quick-btn"),
      actionButton("qp_rules",      "Compare v10 verdicts/1.5x tax vs. 2023 CBA tiers",   class = "btn-outline-light btn-sm quick-btn"),
      hr(),
      actionButton("rag_reset_btn", "Reset Chat Memory", class = "btn-secondary btn-sm w-100"),
      div(style = paste0("color:", MUTED, "; font-size:.72rem; margin-top:10px;"),
          textOutput("rag_usage_summary"))
    ),
    panel_card(
      "Team 51 Hybrid RAG Front-Office Advisor (DuckDB SQL + ChromaDB Docs)",
      div(class = "chat-feed", uiOutput("chat_history_ui")),
      hr(),
      div(
        style = "display:flex; gap:8px; align-items:flex-end;",
        div(style = "flex:1;",
            textInput("chat_input", NULL, width = "100%",
                      placeholder = "Ask about any player, team cap, trade scenario, aging forecast, or v10 method...")),
        actionButton("chat_send", "Send", class = "btn-danger fw-semibold", style = "height:38px; margin-bottom:16px;")
      ),
      accent = TEAM_RED
    )
  )
)

ui <- page_navbar(
  title = tags$span(
    tags$span("TEAM 51", style = paste0("color:", TEAM_RED, "; font-weight:800;")),
    tags$span("  Contract Valuation Engine", style = "font-weight:600;")
  ),
  id = "tabs", theme = dark_theme, fillable = FALSE,
  header = tags$head(tags$style(HTML(app_css)), tags$script(HTML(app_js))),
  roster_tab,
  valuation_tab,
  trade_tab,
  history_tab,
  advisor_tab,
  selected = "Valuation Engine"
)

# --------------------------------------------------------------------------- #
# Server
# --------------------------------------------------------------------------- #
server <- function(input, output, session) {

  pending_player <- reactiveVal(NULL)
  slider_player  <- reactiveVal(NULL)

  observeEvent(input$team, {
    pl   <- players_of(input$team)
    pend <- pending_player()
    sel  <- if (!is.null(pend) && pend %in% unname(pl)) pend else if (length(pl)) unname(pl[1]) else NULL
    pending_player(NULL)
    updateSelectInput(session, "player", choices = pl, selected = sel)
  }, ignoreInit = TRUE)

  select_player_across_teams <- function(target_pid) {
    req(target_pid, nzchar(target_pid), target_pid %in% cc$player_id)
    target_team <- cc$team[cc$player_id == target_pid][1]
    if (!is.na(target_team) && target_team %in% teams_available && !identical(target_team, input$team)) {
      pending_player(target_pid)
      updateSelectInput(session, "team", selected = target_team)
    } else {
      updateSelectInput(session, "player", selected = target_pid)
    }
  }

  observeEvent(input$player_search, {
    req(input$player_search, nzchar(input$player_search))
    select_player_across_teams(input$player_search)
    updateSelectizeInput(session, "player_search", selected = "")
  }, ignoreInit = TRUE)

  observeEvent(input$sim_player_click, {
    select_player_across_teams(input$sim_player_click)
  })

  prow <- reactive({
    req(input$player, input$player %in% cc$player_id)
    cc[cc$player_id == input$player, ][1, ]
  })
  tabbr <- reactive({ r <- prow(); if (is.na(r$team)) input$team else r$team })
  cyv_for <- function(pid) { d <- cyv[cyv$player_id == pid, ]; d[order(d$season_id), ] }

  thr27 <- seasons[seasons$season_id == FIRST_CONTRACT_YEAR, ]
  if (nrow(thr27) == 0) {
    stop(sprintf("Season %d not found in dim_season. Rebuild nba_contracts.duckdb.", FIRST_CONTRACT_YEAR))
  }
  thr27 <- thr27[1, ]
  cap27_usd <- thr27$salary_cap
  min_floor_27 <- thr27$salary_cap_M * 0.90  # $148.465M (90% of 2026-27 cap)

  team_payroll_27 <- function(ab) {
    row <- team_cap[team_cap$team == ab & team_cap$season_id == FIRST_CONTRACT_YEAR, ]
    if (nrow(row) && !is.na(row$payroll_M[1])) row$payroll_M[1] * 1e6 else NA_real_
  }

  # Shared cap/apron proximity callout (handles both 3-line historical and 4-line 2024+ seasons)
  cap_proximity_ui <- function(pay_M, yr, vals_override = NULL) {
    labs <- c("Salary Cap", "Luxury Tax", "1st Apron", "2nd Apron")
    vals <- if (!is.null(vals_override)) {
      as.numeric(vals_override)
    } else {
      unname((thresholds_for(yr) / 1e6)[c("cap", "tax", "apron1", "apron2")])
    }

    valid <- !is.na(vals)
    labs  <- labs[valid]
    vals  <- vals[valid]
    if (!length(vals)) return(NULL)

    diffs    <- pay_M - vals
    near_idx <- which.min(abs(diffs))
    above    <- which(vals > pay_M)
    below    <- which(vals <= pay_M)

    fmt_gap <- function(idx) {
      d <- pay_M - vals[idx]
      if (abs(d) < 0.005) {
        sprintf("At %s ($%.1fM)", labs[idx], vals[idx])
      } else if (d < 0) {
        sprintf("$%.2fM below %s ($%.1fM)", abs(d), labs[idx], vals[idx])
      } else {
        sprintf("$%.2fM over %s ($%.1fM)", d, labs[idx], vals[idx])
      }
    }

    near_name <- labs[near_idx]
    near_col <- if (length(above) == 0) {
      "#FF6B6B"                                           # Over highest threshold
    } else if (diffs[near_idx] >= 0 && near_name %in% c("1st Apron", "2nd Apron")) {
      "#FF6B6B"                                           # Over an apron
    } else if (abs(diffs[near_idx]) <= 5.0 && near_name != "Salary Cap") {
      "#F58426"                                           # Within $5M of tax/apron
    } else if (diffs[near_idx] < 0) {
      "#4CAF50"                                           # Clear headroom below line
    } else {
      "#F58426"                                           # Over cap or tax
    }

    primary_lbl <- if (length(above) > 0 && near_idx == above[1]) {
      paste("Next / Closest:", fmt_gap(near_idx))
    } else {
      paste("Closest line:", fmt_gap(near_idx))
    }

    secondary_lbl <- if (length(above) == 0 && length(vals) >= 2) {
      prev_idx <- length(vals) - 1
      paste0("vs. ", labs[prev_idx], ": ", fmt_gap(prev_idx))
    } else if (length(above) > 0 && near_idx != above[1]) {
      paste("Next up:", fmt_gap(above[1]))
    } else if (length(below) > 0 && near_idx != tail(below, 1)) {
      paste("Above:", fmt_gap(tail(below, 1)))
    } else {
      NULL
    }

    tagList(
      tags$div(primary_lbl, style = sprintf("color:%s; font-weight:600; margin-top:2px;", near_col)),
      if (!is.null(secondary_lbl))
        tags$div(secondary_lbl, style = paste0("color:", MUTED, "; font-size:.73rem;"))
    )
  }

  # Active 2026-27 cap hit on the selected team (handles split/stretched deals via cl_cur)
  cur_team_sal <- reactive({
    r <- prow(); ab <- tabbr()
    if (!is.null(cl_cur)) {
      hit <- cl_cur %>% filter(player_id == r$player_id, team == ab, season == FIRST_CONTRACT_YEAR)
      if (nrow(hit) > 0 && !is.na(hit$salary[1])) return(as.numeric(hit$salary[1]))
    }
    as.numeric(r$salary)
  })

  # Maximum contract the player can receive in 2026-27 (CBA YoS / max_tier or active Supermax)
  player_max_info <- reactive({
    r <- prow()
    exp_n <- suppressWarnings(as.numeric(r$experience)); if (is.na(exp_n)) exp_n <- 0
    tier_pct <- suppressWarnings(as.numeric(r$max_tier))
    if (is.na(tier_pct)) {
      tier_pct <- if (exp_n < 7) 0.25 else if (exp_n < 10) 0.30 else 0.35
    }
    cur_usd <- cur_team_sal()
    max_usd <- max(tier_pct * cap27_usd, cur_usd, na.rm = TRUE)
    list(max_usd = max_usd, tier_pct = tier_pct, eff_pct = max_usd / cap27_usd, exp = as.integer(exp_n))
  })

  proposed_sal <- reactive({
    r  <- prow()
    mx <- player_max_info()$max_usd
    if (!is.null(input$proposed_salary) && !is.na(input$proposed_salary) &&
        identical(isolate(slider_player()), r$player_id)) {
      min(as.numeric(input$proposed_salary) * 1e6, mx, na.rm = TRUE)
    } else {
      cur_s <- cur_team_sal()
      if (is.na(cur_s)) 0 else cur_s
    }
  })

  # Canonical DuckDB v10 fair-pay lookup (drives Expected Salary + live Expected Outcomes)
  fair_for <- function(pid) {
    r_row <- cc[cc$player_id == pid, ]
    if (nrow(r_row) == 0) return(NULL)
    r_row <- r_row[1, ]
    d     <- cyv_for(pid)
    d_val <- d[!is.na(d$fair_pct_cap), ]

    exp_n <- suppressWarnings(as.numeric(r_row$experience))
    if (is.na(exp_n)) exp_n <- 0
    cba_max_v <- suppressWarnings(as.numeric(r_row$max_tier))
    if (is.na(cba_max_v)) cba_max_v <- if (exp_n < 7) 0.25 else if (exp_n < 10) 0.30 else 0.35
    is_rookie <- grepl("rookie", coalesce(as.character(r_row$contract_type), ""), ignore.case = TRUE) ||
                 identical(r_row$verdict, "CBA-set")

    if (nrow(d_val) == 0 && is.na(r_row$fair_2026_27_pct_cap)) {
      return(list(
        fair = NA_real_, lo = NA_real_, hi = NA_real_, sd = 0.055,
        fair_M = NA_real_, lo_M = NA_real_, hi_M = NA_real_,
        cba_max = cba_max_v, rookie = is_rookie, exp = exp_n,
        season_lbl = season_label(FIRST_CONTRACT_YEAR)
      ))
    }

    if (nrow(d_val) > 0) {
      first  <- d_val[which.min(d_val$season_id), ]
      fair_v <- as.numeric(first$fair_pct_cap) / 100
      lo_v   <- as.numeric(first$fair_lo_pct_cap) / 100
      hi_v   <- as.numeric(first$fair_hi_pct_cap) / 100
      fair_M <- as.numeric(first$fair_M)
      lo_M   <- lo_v * as.numeric(first$cap_M)
      hi_M   <- hi_v * as.numeric(first$cap_M)
      s_lbl  <- first$season_label
    } else {
      fair_v <- as.numeric(r_row$fair_2026_27_pct_cap) / 100
      lo_v   <- NA_real_
      hi_v   <- NA_real_
      fair_M <- fair_v * thr27$salary_cap_M
      lo_M   <- NA_real_
      hi_M   <- NA_real_
      s_lbl  <- season_label(FIRST_CONTRACT_YEAR)
    }

    # Recover unclipped 80% conformal half-width (max deals clip fair_hi at CBA ceiling; min deals clip fair_lo at 0)
    half_w <- suppressWarnings(max(c(fair_v - lo_v, hi_v - fair_v), na.rm = TRUE))
    sd_v <- if (is.finite(half_w) && half_w > 0) {
      max(0.015, half_w / qnorm(0.90))
    } else {
      0.055
    }

    list(
      fair = fair_v, lo = lo_v, hi = hi_v, sd = sd_v,
      fair_M = fair_M, lo_M = lo_M, hi_M = hi_M,
      cba_max = cba_max_v, rookie = is_rookie, exp = exp_n,
      season_lbl = s_lbl
    )
  }

  # ---------- Valuation Engine: Player Profile ---------- #
  output$profile_card <- renderUI({
    r <- prow(); ab <- tabbr()
    pc <- team_color(ab); lg <- logo_url(ab)
    tc <- contrast_text(pc)
    sc <- if (identical(tc, "#FFFFFF")) "#F0F0F0" else "#1C2F45"
    jersey_clean <- if (!is.na(r$jersey) && nzchar(trimws(as.character(r$jersey)))) {
      paste0("#", trimws(as.character(r$jersey)))
    } else NULL
    posline <- paste(c(
      if (!is.na(r$pos)) r$pos,
      if (!is.na(r$archetype)) r$archetype,
      jersey_clean
    ), collapse = "  |  ")

    flag_pills <- NULL
    if (!is.na(r$flags) && nzchar(trimws(r$flags))) {
      fls <- trimws(unlist(strsplit(r$flags, "[;,]")))
      fls <- fls[nzchar(fls)]
      flag_pills <- div(style = "margin-top:8px;", lapply(fls, function(fl) span(class = "flag-pill", fl)))
    }
    lean_badge <- if (!is.na(r$lean) && nzchar(trimws(r$lean))) span(class = "lean-pill", r$lean) else NULL

    card(
      div(style = sprintf("background:%s; padding:12px 14px; display:flex; align-items:center; gap:10px;", pc),
          if (!is.na(lg)) tags$img(src = lg, height = "42px") else NULL,
          div(tags$div(r$player, style = sprintf("color:%s; font-size:1.18rem; font-weight:700;", tc)),
              tags$div(posline, style = sprintf("color:%s; font-size:.76rem;", sc)))),
      div(class = "p-3",
          tags$div(paste(season_label(FIRST_CONTRACT_YEAR), "active salary"),
                   style = paste0("color:", MUTED, "; font-size:.74rem;")),
          tags$div(fmtM(cur_team_sal()), style = "font-size:1.75rem; font-weight:800;"),
          tags$div(style = "margin-top:6px; font-size:.83rem;",
                   tags$span("Decision point: ", style = paste0("color:", MUTED, ";")),
                   tags$span(r$decision_point, style = "font-weight:600;")),
          tags$div(style = "font-size:.83rem;",
                   tags$span("Contract through: ", style = paste0("color:", MUTED, ";")),
                   tags$span(ifelse(is.na(r$final_season_label), "-", r$final_season_label))),
          tags$div(style = "font-size:.83rem;",
                   tags$span("v10 Verdict: ", style = paste0("color:", MUTED, ";")),
                   tags$span(style = sprintf("color:%s;", verdict_color(r$verdict)), "● "),
                   tags$span(r$verdict, style = "font-weight:700;"), lean_badge),
          tags$div(style = "font-size:.83rem;",
                   tags$span("Final call: ", style = paste0("color:", MUTED, ";")),
                   tags$span(r$final_call, style = "font-weight:700;")),
          flag_pills,
          tags$div(style = paste0("color:", MUTED, "; font-size:.68rem; margin-top:8px;"),
                   "Model estimates are illustrative, not an official statistic.")
      )
    )
  })

  # ---------- Valuation Engine: Key Player Stats (Per-Game + Advanced) ---------- #
  latest_player_stat_row <- reactive({
    r <- prow()
    h <- psm %>%
      filter(player_id == r$player_id) %>%
      arrange(desc(season), desc(mp))
    if (nrow(h) > 0) h[1, ] else NULL
  })

  output$stats_season_badge <- renderText({
    st <- latest_player_stat_row()
    if (!is.null(st)) {
      suffix <- if (st$season < LAST_COMPLETED_YEAR) " (Last Healthy)" else ""
      paste0(season_label(st$season), suffix)
    } else {
      paste0(season_label(FIRST_CONTRACT_YEAR), " Proj.")
    }
  })

  output$player_stats_window <- renderUI({
    r  <- prow()
    st <- latest_player_stat_row()

    stat_tile <- function(lbl, val, col = "#FFFFFF") {
      div(
        class = "stat-tile",
        div(class = "stat-lbl", lbl),
        div(class = "stat-val", style = sprintf("color:%s;", col), val)
      )
    }

    fmt_num <- function(x, digits = 1, signed = FALSE) {
      val <- suppressWarnings(as.numeric(x))
      if (length(val) == 0 || is.na(val)) return("-")
      fmt <- paste0("%", if (signed) "+" else "", ".", digits, "f")
      sprintf(fmt, val)
    }

    fmt_pct <- function(x) {
      val <- suppressWarnings(as.numeric(x))
      if (length(val) == 0 || is.na(val)) return("-")
      if (abs(val) <= 1.5) val <- val * 100
      sprintf("%.1f%%", val)
    }

    if (!is.null(st)) {
      g_val   <- suppressWarnings(as.numeric(st$g))
      mp_val  <- suppressWarnings(as.numeric(st$mp))
      mpg_val <- if (!is.na(g_val) && g_val > 0 && !is.na(mp_val)) mp_val / g_val else NA_real_

      vorp_v  <- suppressWarnings(as.numeric(st$vorp))
      bpm_v   <- suppressWarnings(as.numeric(st$bpm))
      onoff_v <- suppressWarnings(as.numeric(st$onoff_2yr_avg))

      vorp_col  <- if (!is.na(vorp_v) && vorp_v >= 2.0) "#4CAF50"
                   else if (!is.na(vorp_v) && vorp_v < 0) "#FF6B6B"
                   else "#FFFFFF"
      bpm_col   <- if (!is.na(bpm_v) && bpm_v >= 2.0) "#4CAF50"
                   else if (!is.na(bpm_v) && bpm_v < 0) "#FF6B6B"
                   else "#FFFFFF"
      onoff_col <- if (!is.na(onoff_v) && onoff_v >= 3.0) "#4CAF50"
                   else if (!is.na(onoff_v) && onoff_v <= -3.0) "#FF6B6B"
                   else "#FFFFFF"

      sample_col <- if (!is.na(mp_val) && mp_val < 500) "#F58426" else MUTED
      sample_txt <- if (!is.na(g_val) && !is.na(mp_val)) {
        base_txt <- sprintf("%d G · %s MP · %s", as.integer(g_val), format(round(mp_val), big.mark = ","), coalesce(st$team, "-"))
        if (mp_val < 500) paste0(base_txt, " (<500 min)") else base_txt
      } else ""

      return(tagList(
        div(class = "stat-section-hdr", "Per Game"),
        div(
          class = "stat-grid",
          stat_tile("PTS", fmt_num(st$pts_pg)),
          stat_tile("REB", fmt_num(st$reb_pg)),
          stat_tile("AST", fmt_num(st$ast_pg)),
          stat_tile("STL", fmt_num(st$stl_pg)),
          stat_tile("BLK", fmt_num(st$blk_pg)),
          stat_tile("MPG", fmt_num(mpg_val))
        ),
        div(class = "stat-section-hdr", "Advanced"),
        div(
          class = "stat-grid",
          stat_tile("VORP",   fmt_num(vorp_v), vorp_col),
          stat_tile("BPM",    fmt_num(bpm_v, signed = TRUE), bpm_col),
          stat_tile("WS",     fmt_num(st$ws)),
          stat_tile("TS%",    fmt_pct(st$ts)),
          stat_tile("USG%",   fmt_pct(st$usg)),
          stat_tile("On/Off", fmt_num(onoff_v, signed = TRUE), onoff_col)
        ),
        if (nzchar(sample_txt))
          div(style = sprintf("color:%s; font-size:.69rem; margin-top:6px; text-align:center;", sample_col),
              sample_txt)
      ))
    }

    # Fallback for players with no prior NBA season in fact_player_season
    ag <- aging %>% filter(player_id == r$player_id, season == FIRST_CONTRACT_YEAR)
    if (nrow(ag) > 0) {
      a <- ag[1, ]
      return(tagList(
        div(class = "stat-section-hdr", "Aging v4.1 Projection"),
        div(
          class = "stat-grid",
          stat_tile("Proj VORP", fmt_num(a$proj_vorp), "#7CC4FA"),
          stat_tile("Proj BPM",  fmt_num(a$proj_bpm, signed = TRUE), "#7CC4FA"),
          stat_tile("Proj Wins", fmt_num(a$proj_wins), "#7CC4FA"),
          stat_tile("Proj G",    fmt_num(a$proj_games, digits = 0)),
          stat_tile("Proj MPG",  fmt_num(a$proj_mpg)),
          stat_tile("Age",       ifelse(is.na(r$age_now), "-", as.character(r$age_now)))
        ),
        div(style = paste0("color:", MUTED, "; font-size:.69rem; margin-top:6px; text-align:center;"),
            "No prior NBA season in warehouse; showing v4.1 aging baseline.")
      ))
    }

    div(style = paste0("color:", MUTED, "; font-size:.78rem; text-align:center; padding:8px;"),
        "No historical or projected stats available.")
  })

  # ---------- Valuation Engine: Expected Salary (v10 + CBA Max Context) ---------- #
  output$expected_salary <- renderUI({
    r  <- prow()
    fv <- fair_for(r$player_id)
    cur_s <- cur_team_sal()

    if (is.null(fv) || is.na(fv$fair)) {
      return(div(class = "text-center py-2",
                 tags$div(fmtM(cur_s), style = "font-size:1.8rem; font-weight:800; color:#FFFFFF;"),
                 tags$div(sprintf("%.1f%% of 2026-27 cap (%s)", (cur_s / cap27_usd) * 100, coalesce(r$verdict, "CBA-set")),
                          style = paste0("color:", MUTED, "; font-size:.8rem;")),
                 tags$div("No v10 open-market fair value (CBA rookie/entry scale or <500 min).",
                          style = paste0("color:", MUTED, "; font-size:.72rem; margin-top:6px;"))))
    }

    rng_txt <- if (!is.na(fv$lo_M) && !is.na(fv$hi_M)) {
      sprintf("80%% Range: %s – %s", fmtM_raw(fv$lo_M), fmtM_raw(fv$hi_M))
    } else ""

    max_note <- if (!is.na(fv$cba_max) && !is.na(fv$exp)) {
      sprintf("CBA Max Tier (%d YoS): %.0f%% (%s)",
              as.integer(fv$exp), fv$cba_max * 100, fmtM(fv$cba_max * cap27_usd))
    } else ""

    next_line <- if (!is.na(r$next_deal_fair_pct_cap)) {
      tags$div(style = paste0("color:", MUTED, "; font-size:.72rem; margin-top:3px;"),
               sprintf("Next-deal avg fair: %.1f%% cap (80%%: %.1f%%–%.1f%%)",
                       r$next_deal_fair_pct_cap, r$next_deal_fair_lo, r$next_deal_fair_hi))
    } else NULL

    div(class = "text-center",
        tags$div(paste(fv$season_lbl, "v10 Fair Value"),
                 style = paste0("color:", MUTED, "; font-size:.74rem;")),
        tags$div(fmtM_raw(fv$fair_M), style = "font-size:1.95rem; font-weight:800; color:#FFFFFF;"),
        tags$div(sprintf("Fair Cap Share: %.1f%%  |  Actual: %s", fv$fair * 100, fmtM(cur_s)),
                 style = paste0("color:", FG, "; font-size:.79rem; font-weight:600;")),
        if (nzchar(rng_txt)) tags$div(rng_txt, style = paste0("color:", MUTED, "; font-size:.77rem; margin-top:3px;")),
        if (nzchar(max_note)) tags$div(max_note, style = paste0("color:", MUTED, "; font-size:.71rem; margin-top:2px;")),
        if (isTRUE(fv$rookie))
          tags$div("Active contract is on a CBA Rookie / Entry Scale",
                   style = "color:#17A2B8; font-size:.72rem; font-weight:600; margin-top:3px;"),
        tags$hr(style = "margin:7px 0; border-color:#1C2F45;"),
        tags$div(style = "font-size:.76rem;",
                 sprintf("Rem. Overpay: %s  |  Tax: %s", fmtSignedM(r$overpay_M), fmtM_raw(r$tax_cost_M))),
        tags$div(style = "font-size:.80rem; font-weight:700; margin-top:2px;",
                 sprintf("Total $ at Stake: %s", fmtSignedM(r$stake_M))),
        next_line
    )
  })

  # ---------- Valuation Engine: Salary Slider (0.1M steps, CBA max clamp) ---------- #
  output$slider_ui <- renderUI({
    r   <- prow()
    cur <- cur_team_sal() / 1e6
    if (is.na(cur)) cur <- 0
    mx  <- player_max_info()$max_usd / 1e6
    if (is.na(mx)) mx <- max(cur, 1)
    hi  <- round(max(mx, cur, 1, na.rm = TRUE), 1)
    lo  <- round(max(0.1, min(cur * 0.5, hi - 0.5, na.rm = TRUE), na.rm = TRUE), 1)
    slider_player(r$player_id)
    sliderInput("proposed_salary", NULL, min = lo, max = hi, value = round(cur, 1),
                step = 0.1, post = "M", pre = "$", width = "100%")
  })

  output$proposed <- renderText({
    info <- player_max_info()
    sprintf("$%.1fM  (Max: $%.1fM · %.0f%% cap)",
            proposed_sal() / 1e6, info$max_usd / 1e6, info$eff_pct * 100)
  })

  # ---------- Valuation Engine: Dual-Mode Cap Hit Chart + Flicker-Free Hover ---------- #
  cap_hit_data <- reactive({
    r  <- prow(); ab <- tabbr()
    d  <- cyv_for(r$player_id)
    if (nrow(d) == 0) return(NULL)

    t_fut <- team_cap %>% filter(team == ab) %>% select(season_id, team_payroll_M = payroll_M)
    ccl_sum <- cl_cur %>% filter(team == ab) %>% group_by(season) %>%
      summarise(ccl_team_M = sum(salary, na.rm = TRUE) / 1e6, .groups = "drop")

    d <- d %>%
      left_join(t_fut, by = "season_id") %>%
      left_join(ccl_sum, by = c("season_id" = "season")) %>%
      mutate(
        team_base = coalesce(team_payroll_M, payroll_M, ccl_team_M, commit_M),
        rest_M    = pmax(0, team_base - commit_M)
      )

    base_s   <- cur_team_sal()
    prop_s   <- proposed_sal()
    use_mult <- !is.na(base_s) && base_s > 0

    d %>% mutate(
      adj_player = if (use_mult) commit_M * (prop_s / base_s) else pmax(0, prop_s / 1e6),
      adj_total  = rest_M + adj_player,
      fair_lo_M  = fair_lo_pct_cap / 100 * cap_M,
      fair_hi_M  = fair_hi_pct_cap / 100 * cap_M
    )
  })

  output$cap_hit <- renderPlot({
    ab <- tabbr()
    d  <- cap_hit_data()
    validate(need(!is.null(d) && nrow(d) > 0, "No committed contract years for this player."))

    if (identical(input$cap_chart_mode, "fair")) {
      has_fair <- any(!is.na(d$fair_M))
      g <- ggplot(d, aes(season_id)) +
        geom_col(aes(y = adj_player, fill = "Committed / Simulated Pay"), width = 0.52)
      if (has_fair) {
        g <- g +
          geom_ribbon(aes(ymin = fair_lo_M, ymax = fair_hi_M), fill = TEAM_BLUE, alpha = 0.22, na.rm = TRUE) +
          geom_line(aes(y = fair_M, color = "v10 Fair Value (80% band)"), linewidth = 1.1, na.rm = TRUE) +
          geom_point(aes(y = fair_M), color = "#6EA8FE", size = 2.4, na.rm = TRUE) +
          scale_color_manual(values = c("v10 Fair Value (80% band)" = "#6EA8FE"), name = NULL)
      }
      g +
        scale_fill_manual(values = c("Committed / Simulated Pay" = bar_color(ab)), name = NULL) +
        scale_x_continuous(breaks = d$season_id, labels = season_label(d$season_id)) +
        labs(x = NULL, y = "$M") + dark_gg() +
        theme(legend.position = "bottom", legend.text = element_text(size = 8))
    } else {
      # Stacked Team Payroll vs. Player Cap Hit with 5%/yr projected threshold lines
      bar_df <- bind_rows(
        d %>% transmute(season_id, component = "Rest of Team", val = rest_M),
        d %>% transmute(season_id, component = "Player Cap Hit", val = adj_player)
      ) %>% mutate(component = factor(component, levels = c("Player Cap Hit", "Rest of Team")))

      lbl_df <- d %>% transmute(
        season_id,
        player_m     = adj_player,
        total_m      = adj_total,
        rest_m       = rest_M,
        rest_mid_y   = rest_M / 2,
        player_mid_y = rest_M + adj_player / 2
      )

      highlight_col <- bar_color(ab)
      player_txt_col <- contrast_text(highlight_col)

      thr_df <- do.call(rbind, lapply(d$season_id, function(s) {
        x <- thresholds_for(s) / 1e6
        data.frame(
          season_id = s,
          val = c(x[["cap"]], x[["tax"]], x[["apron1"]], x[["apron2"]]),
          lab = c("Salary Cap", "Luxury Tax", "1st Apron", "2nd Apron")
        )
      }))
      thr_df <- thr_df[!is.na(thr_df$val), ]

      max_y <- max(c(lbl_df$total_m, thr_df$val), na.rm = TRUE)
      bar_w <- if (nrow(d) == 1) 0.42 else 0.58

      p <- ggplot()
      if (nrow(d) == 1) {
        p <- p + geom_hline(data = thr_df, aes(yintercept = val, color = lab), linetype = "dashed", linewidth = 0.55)
      } else {
        p <- p + geom_line(data = thr_df, aes(x = season_id, y = val, color = lab), linetype = "dashed", linewidth = 0.6)
      }

      p +
        scale_color_manual(values = c("Salary Cap" = "#2E8B57", "Luxury Tax" = "#F58426",
                                      "1st Apron" = TEAM_RED, "2nd Apron" = "#9B7EDE"), name = NULL) +
        geom_col(data = bar_df, aes(x = season_id, y = val, fill = component),
                 width = bar_w, color = "#E9ECEF", linewidth = 0.25) +
        scale_fill_manual(values = c("Player Cap Hit" = highlight_col, "Rest of Team" = "#243B55"), name = NULL) +
        geom_text(data = lbl_df %>% filter(rest_m >= 12),
                  aes(x = season_id, y = rest_mid_y, label = sprintf("$%.1fM", rest_m)),
                  color = "#DCE3EC", fontface = "bold", size = 3.1) +
        geom_text(data = lbl_df %>% filter(player_m >= 12),
                  aes(x = season_id, y = player_mid_y, label = sprintf("$%.1fM", player_m)),
                  color = player_txt_col, fontface = "bold", size = 3.1) +
        geom_text(data = lbl_df,
                  aes(x = season_id, y = total_m, label = sprintf("$%.1fM", total_m)),
                  vjust = -0.35, color = "#FFFFFF", fontface = "bold", size = 3.8) +
        scale_x_continuous(breaks = d$season_id, labels = season_label(d$season_id)) +
        scale_y_continuous(limits = c(0, max_y * 1.15), labels = function(x) paste0("$", x, "M")) +
        labs(x = NULL, y = "Team Payroll ($M)") + dark_gg() +
        theme(
          legend.position = "bottom",
          legend.box      = "vertical",
          legend.margin   = margin(t = -4, b = 0),
          legend.text     = element_text(size = 7.5)
        )
    }
  })

  cap_hit_key <- reactiveVal(NULL)
  observeEvent(list(input$cap_hit_hover, input$player, input$team, input$cap_chart_mode, input$proposed_salary), {
    h <- input$cap_hit_hover
    if (is.null(h) || is.null(h$x) || is.null(h$y)) {
      cap_hit_key(NULL)
      return()
    }
    d <- cap_hit_data()
    if (is.null(d) || nrow(d) == 0) {
      cap_hit_key(NULL)
      return()
    }
    yr <- round(h$x)
    if (!yr %in% d$season_id || abs(h$x - yr) > 0.48) {
      cap_hit_key(NULL)
      return()
    }
    row  <- d[d$season_id == yr, ][1, ]
    mode <- input$cap_chart_mode %||% "team"

    hit_idx <- 0L
    if (identical(mode, "team")) {
      thr        <- thresholds_for(yr) / 1e6
      vals       <- unname(thr[c("cap", "tax", "apron1", "apron2")])
      y_span     <- if (!is.null(h$domain$top) && !is.null(h$domain$bottom)) h$domain$top - h$domain$bottom else 250
      line_tol   <- max(3.0, y_span * 0.045)
      line_dists <- ifelse(is.na(vals), Inf, abs(h$y - vals))
      idx        <- which.min(line_dists)
      if (is.finite(line_dists[idx]) && line_dists[idx] <= line_tol) hit_idx <- as.integer(idx)
    }

    cap_hit_key(list(
      player     = prow()$player,
      team       = tabbr(),
      mode       = mode,
      yr         = as.integer(yr),
      adj_player = round(row$adj_player, 2),
      rest_M     = round(row$rest_M, 2),
      adj_total  = round(row$adj_total, 2),
      fair_M     = if (is.na(row$fair_M)) NA_real_ else round(row$fair_M, 2),
      fair_lo_M  = if (is.na(row$fair_lo_M)) NA_real_ else round(row$fair_lo_M, 2),
      fair_hi_M  = if (is.na(row$fair_hi_M)) NA_real_ else round(row$fair_hi_M, 2),
      hit_idx    = hit_idx
    ))
  }, ignoreNULL = FALSE)

  output$cap_hit_tooltip <- renderUI({
    k <- cap_hit_key()
    if (is.null(k)) return(NULL)
    yr <- k$yr

    if (identical(k$mode, "fair")) {
      fair_ui <- if (!is.na(k$fair_M)) {
        gap_M   <- k$adj_player - k$fair_M
        gap_col <- if (gap_M > 0.05) "#FF6B6B" else if (gap_M < -0.05) "#4CAF50" else MUTED
        gap_lbl <- if (gap_M >= 0) sprintf("Overpay: +$%.2fM", gap_M) else sprintf("Team Surplus: $%.2fM", abs(gap_M))
        rng_str <- if (!is.na(k$fair_lo_M) && !is.na(k$fair_hi_M)) {
          sprintf(" (80%%: $%.1fM – $%.1fM)", k$fair_lo_M, k$fair_hi_M)
        } else ""
        tagList(
          tags$div(sprintf("v10 Fair Value: $%.2fM%s", k$fair_M, rng_str),
                   style = "color:#7CC4FA; font-weight:600;"),
          tags$div(gap_lbl, style = sprintf("color:%s; font-size:.74rem; font-weight:600;", gap_col))
        )
      } else {
        tags$div("v10 Fair Value: N/A (CBA-set or <500 min)", style = paste0("color:", MUTED, "; font-size:.73rem;"))
      }
      return(div(
        class = "plot-tooltip",
        tags$div(sprintf("%s — %s", k$player, season_label(yr)), style = "font-weight:700;"),
        tags$div(sprintf("Simulated / Committed Pay: $%.2fM", k$adj_player), style = "font-weight:600;"),
        fair_ui
      ))
    }

    # Team Cap Impact mode (matches that season's 5%/yr projected lines)
    thr  <- thresholds_for(yr) / 1e6
    labs <- c("Salary Cap", "Luxury Tax", "1st Apron", "2nd Apron")
    vals <- unname(thr[c("cap", "tax", "apron1", "apron2")])

    detail_ui <- if (k$hit_idx > 0L && !is.na(vals[k$hit_idx])) {
      idx     <- k$hit_idx
      d_val   <- k$adj_total - vals[idx]
      gap_txt <- if (abs(d_val) < 0.005) "At threshold"
                 else if (d_val < 0) sprintf("$%.2fM below line", abs(d_val))
                 else sprintf("$%.2fM over line", d_val)
      gap_col <- if (d_val < 0) "#4CAF50" else if (idx >= 3) "#FF6B6B" else "#F58426"
      tagList(
        tags$div(sprintf("%s (%s): $%.2fM", labs[idx], season_label(yr), vals[idx]),
                 style = "color:#7CC4FA; font-weight:600; margin-top:2px;"),
        tags$div(sprintf("Simulated Team vs. %s: %s", labs[idx], gap_txt),
                 style = sprintf("color:%s; font-size:.74rem; font-weight:600;", gap_col))
      )
    } else {
      cap_proximity_ui(k$adj_total, yr)
    }

    div(
      class = "plot-tooltip",
      tags$div(sprintf("%s — %s (Simulated)", team_name(k$team), season_label(yr)), style = "font-weight:700;"),
      tags$div(sprintf("Total: $%.2fM  (%s: $%.2fM  |  Rest: $%.2fM)",
                       k$adj_total, short_name(k$player), k$adj_player, k$rest_M),
               style = "font-weight:600;"),
      detail_ui
    )
  })

  # ---------- Valuation Engine: Expected Outcomes (Live Decision Engine + Slider) ---------- #
  output$expected_outcomes <- renderUI({
    r        <- prow()
    ab       <- tabbr()
    fv       <- fair_for(r$player_id)
    cur_s    <- cur_team_sal()
    cur_num  <- if (is.na(cur_s)) 0 else cur_s
    prop_s   <- proposed_sal()
    prop_pct <- prop_s / cap27_usd
    is_sim   <- abs(prop_s - cur_num) >= 0.05e6

    base_pay <- team_payroll_27(ab)
    new_pay  <- if (!is.na(base_pay)) max(0, base_pay - cur_num + prop_s) else NA_real_

    apron_msg <- if (!is.na(new_pay)) {
      if (!is.na(thr27$second_apron) && new_pay >= thr27$second_apron)
        sprintf("2nd Apron Warning: %s reaches %s (+%s over 2nd apron) — restricts trades & MLE.",
                ab, fmtM(new_pay), fmtM(new_pay - thr27$second_apron))
      else if (new_pay >= thr27$first_apron)
        sprintf("1st Apron Alert: %s reaches %s (%s below 2nd apron).",
                ab, fmtM(new_pay), fmtM(thr27$second_apron - new_pay))
      else if (new_pay >= thr27$tax_line)
        sprintf("Luxury Tax Zone: %s at %s (%s below 1st apron).",
                ab, fmtM(new_pay), fmtM(thr27$first_apron - new_pay))
      else if (new_pay >= thr27$salary_cap)
        sprintf("Over Cap (%s): %s below Luxury Tax line.",
                fmtM(new_pay), fmtM(thr27$tax_line - new_pay))
      else
        sprintf("Under Cap (%s): %s in practical cap room.",
                fmtM(new_pay), fmtM(thr27$salary_cap - new_pay))
    } else ""

    if (is.null(fv) || is.na(fv$fair)) {
      banner_lbl <- if (isTRUE(fv$rookie)) "ROOKIE SCALE / CBA-SET CONTRACT" else "INSUFFICIENT MINUTES (<500 MIN)"
      return(div(
        style = "padding:6px 2px;",
        div(style = "background:#17A2B8; color:#fff; padding:6px 10px; border-radius:6px; font-weight:700; font-size:.76rem; text-align:center; margin-bottom:10px;",
            banner_lbl),
        div(style = paste0("font-size:.80rem; color:", FG, "; margin-bottom:8px; text-align:center;"),
            sprintf("Simulated offer: %s (%.1f%% of 2026-27 cap)", fmtM(prop_s), prop_pct * 100)),
        if (nzchar(apron_msg))
          div(style = "background:#13263E; border-left:3px solid #17A2B8; padding:6px 8px; font-size:.73rem; line-height:1.3; border-radius:4px;",
              apron_msg)
      ))
    }

    surplus_pct  <- fv$fair - prop_pct
    surplus_m    <- surplus_pct * cap27_usd
    sd_v         <- if (!is.na(fv$sd) && fv$sd > 0) fv$sd else 0.055
    max_worthy   <- !is.na(fv$cba_max) && fv$fair >= 0.97 * fv$cba_max
    band_half    <- qnorm(0.90) * sd_v
    eff_prop_pct <- if (max_worthy) min(prop_pct, fv$fair) else prop_pct

    p_ext  <- 1 - pnorm(eff_prop_pct + band_half, mean = fv$fair, sd = sd_v)
    p_hold <- pnorm(eff_prop_pct + band_half, mean = fv$fair, sd = sd_v) -
              pnorm(eff_prop_pct - band_half, mean = fv$fair, sd = sd_v)
    p_trd  <- pnorm(eff_prop_pct - band_half, mean = fv$fair, sd = sd_v)

    probs <- round(c(p_ext, p_hold, p_trd) * 100)
    probs[which.max(probs)] <- probs[which.max(probs)] + (100 - sum(probs))
    probs <- pmax(0L, pmin(100L, probs))

    # At baseline salary: show canonical v10 call so banner never contradicts Profile Card.
    # When slider moves: evaluate the simulated Year-1 offer against the v10 80% conformal band.
    if (!is_sim) {
      badge_txt <- sprintf("v10 CALL: %s", toupper(coalesce(r$final_call, r$verdict, "HOLD")))
      badge_col <- verdict_color(r$verdict)
      lean_note <- if (!is.na(r$lean) && nzchar(trimws(r$lean))) paste0(" · ", r$lean) else ""
      delta_txt <- sprintf("Canonical v10 (%s%s) · Year-1 diff: %s/yr",
                           coalesce(r$verdict, "-"), lean_note, fmtSignedM(-surplus_m / 1e6))
    } else {
      lo_thr <- if (!is.na(fv$lo)) fv$lo else fv$fair - 0.03
      hi_thr <- if (!is.na(fv$hi)) fv$hi else fv$fair + 0.03

      if (prop_pct < lo_thr) {
        badge_txt <- "SIMULATED: SURPLUS VALUE"
        badge_col <- "#2E8B57"
        delta_txt <- sprintf("Below %s 80%% fair band (+%s/yr surplus)", fv$season_lbl, fmtM(surplus_m))
      } else if (prop_pct > hi_thr && !max_worthy) {
        badge_txt <- "SIMULATED: OVERPAY"
        badge_col <- TEAM_RED
        delta_txt <- sprintf("Above %s 80%% fair band (%s/yr over fair)", fv$season_lbl, fmtM(abs(surplus_m)))
      } else {
        badge_txt <- if (max_worthy && prop_pct > hi_thr) "SIMULATED: MAX-WORTHY" else "SIMULATED: WITHIN 80% FAIR BAND"
        badge_col <- "#F58426"
        delta_txt <- sprintf("Simulated %s vs. %s fair value (%s/yr diff)",
                             fmtM(prop_s), fv$season_lbl, fmtSignedM(-surplus_m / 1e6))
      }
    }

    outcomes_df <- data.frame(
      label = c("Extend / Surplus Value", "Hold / Market Rate", "Trade / Let Walk"),
      pct   = probs,
      col   = c("#2E8B57", "#F58426", TEAM_RED),
      stringsAsFactors = FALSE
    )

    bars <- lapply(seq_len(nrow(outcomes_df)), function(i) {
      row_o <- outcomes_df[i, ]
      div(
        style = "margin-bottom:5px;",
        div(style = "display:flex; justify-content:space-between; font-size:.75rem; line-height:1.2;",
            span(row_o$label),
            span(sprintf("%d%%", row_o$pct), style = "font-weight:700;")),
        div(style = "background:#1c2f45; border-radius:3px; height:6px; margin-top:2px;",
            div(style = sprintf("width:%d%%; height:6px; border-radius:3px; background:%s;",
                                row_o$pct, row_o$col)))
      )
    })

    apron_border <- if (grepl("2nd Apron|1st Apron", apron_msg)) TEAM_RED
                    else if (grepl("Luxury Tax", apron_msg)) "#F58426"
                    else "#2E8B57"

    tagList(
      div(style = sprintf(
        "background:%s; color:#fff; padding:4px 8px; border-radius:5px; font-weight:700; font-size:.75rem; text-align:center; margin-bottom:4px;",
        badge_col), badge_txt),
      div(class = "text-center",
          style = paste0("color:", MUTED, "; font-size:.70rem; margin-bottom:6px;"), delta_txt),
      bars,
      if (nzchar(apron_msg))
        div(style = sprintf(
          "background:#13263E; border-left:3px solid %s; padding:5px 8px; font-size:.71rem; line-height:1.25; border-radius:4px; margin-top:4px;",
          apron_border), apron_msg)
    )
  })

  # ---------- Valuation Engine: Vertical 2026-27 Tax Bracket Meter ---------- #
  output$tax_bracket <- renderPlot({
    ab <- tabbr(); base_pay <- team_payroll_27(ab)
    validate(need(!is.na(base_pay), "No 2026-27 payroll data for this team."))
    cur_num <- if (is.na(cur_team_sal())) 0 else cur_team_sal()
    pay     <- max(0, base_pay - cur_num + proposed_sal())

    zones <- data.frame(
      ymin = c(0, 1, 2, 3, 4), ymax = c(1, 2, 3, 4, 5),
      fill = c("#2E8B57", "#3B7A9E", "#F58426", TEAM_RED, "#6A4C93"),
      lab  = c("Under Cap", "Over Cap", "Tax", "1st Apron", "2nd Apron")
    )
    map_pos <- function(val) {
      if (val < thr27$salary_cap) pmax(0.08, val / thr27$salary_cap)
      else if (val < thr27$tax_line) 1 + (val - thr27$salary_cap) / (thr27$tax_line - thr27$salary_cap)
      else if (val < thr27$first_apron) 2 + (val - thr27$tax_line) / (thr27$first_apron - thr27$tax_line)
      else if (val < thr27$second_apron) 3 + (val - thr27$first_apron) / (thr27$second_apron - thr27$first_apron)
      else pmin(4.90, 4 + 0.90 * ((val - thr27$second_apron) / 25e6))
    }
    pos <- map_pos(pay); base_pos <- map_pos(base_pay)
    starts_df <- data.frame(
      y = c(1, 2, 3, 4),
      lbl = sprintf("$%.1fM", c(thr27$salary_cap_M, thr27$tax_line_M, thr27$first_apron_M, thr27$second_apron_M))
    )
    status_txt <- if (!is.na(thr27$second_apron) && pay >= thr27$second_apron) "2nd Apron"
                  else if (pay >= thr27$first_apron) "1st Apron"
                  else if (pay >= thr27$tax_line) "Luxury Tax"
                  else if (pay >= thr27$salary_cap) "Over Cap"
                  else "Under Cap"
    lbl_y <- pmin(pmax(pos, 0.55), 4.45)

    ggplot(zones) +
      geom_rect(aes(xmin = 0.77, xmax = 1.23, ymin = ymin, ymax = ymax, fill = fill)) +
      scale_fill_identity() +
      geom_segment(data = starts_df, aes(x = 0.75, xend = 1.23, y = y, yend = y), color = BG2, linewidth = 0.75) +
      geom_text(data = starts_df, aes(x = 0.72, y = y, label = lbl), hjust = 1, color = "#DCE3EC", size = 3.2, fontface = "bold") +
      geom_segment(aes(x = 0.75, xend = 1.25, y = base_pos, yend = base_pos), color = "#DCE3EC", linetype = "dotted", linewidth = 0.85) +
      geom_segment(aes(x = 0.74, xend = 1.27, y = pos, yend = pos), color = "#FFFFFF", linewidth = 1.6) +
      annotate("point", x = 1.27, y = pos, color = "#FFFFFF", size = 2.6) +
      geom_text(aes(x = 1.00, y = (ymin + ymax) / 2, label = lab), color = "#FFFFFF", size = 3.2, fontface = "bold") +
      annotate("text", x = 1.32, y = lbl_y, hjust = 0, vjust = 0.5, lineheight = 1.05,
               label = sprintf("%s\n$%.1fM", status_txt, pay / 1e6),
               color = "#FFFFFF", size = 4.0, fontface = "bold") +
      coord_cartesian(xlim = c(0, 2.02), ylim = c(0, 5), expand = FALSE, clip = "off") +
      dark_gg() + theme(axis.text = element_blank(), axis.title = element_blank(),
                        panel.grid = element_blank(), plot.margin = margin(6, 8, 6, 8))
  })

  # ---------- Valuation Engine: Clickable Horizontal Similar Players ---------- #
  output$similar_players <- renderUI({
    r <- prow(); sp <- similar_players(r$player_id, 5)
    if (is.null(sp)) {
      return(div(style = paste0("color:", MUTED, "; padding:6px; font-size:.8rem;"),
                 "No modeled archetype for this player (requires 500+ minutes)."))
    }
    cards <- lapply(seq_len(nrow(sp)), function(i) {
      x <- sp[i, ]
      yr_lbl     <- ifelse(x$years == 1, "yr", "yrs")
      val_per_yr <- if (!is.na(x$value)) sprintf("%s / %d %s", fmtM(x$value), x$years, yr_lbl) else "-"
      div(
        class = "sim-player-item",
        `data-player` = x$player_id,
        title = sprintf("%s (%s · %s) — %s · %d%% similar | %s",
                        x$player, x$pos, x$team, val_per_yr, as.integer(x$sim), x$verdict),
        onclick = "Shiny.setInputValue('sim_player_click', this.getAttribute('data-player'), {priority: 'event'})",
        div(style = "font-size:.78rem; font-weight:700; color:#FFFFFF; white-space:nowrap; overflow:hidden; text-overflow:ellipsis;",
            x$short_player),
        div(style = paste0("font-size:.75rem; font-weight:600; color:", FG, "; margin-top:2px; white-space:nowrap;"),
            val_per_yr),
        div(style = "background:#1c2f45; border-radius:3px; height:6px; margin:5px 0;",
            div(style = sprintf("width:%d%%; height:6px; border-radius:3px; background:%s;",
                                as.integer(x$sim), ARCH_COLORS[[x$archetype]]))),
        div(style = paste0("font-size:.67rem; color:", MUTED, "; white-space:nowrap;"),
            sprintf("%s · %s · %d%%", x$pos, x$team, as.integer(x$sim)))
      )
    })
    div(class = "sim-players-grid", cards)
  })

  # ===================== Tab 1: Roster Management ===================== #
  output$ros_header <- renderUI({
    ab <- input$ros_team; lg <- logo_url(ab)
    nm <- team_name(ab)
    pc <- team_color(ab)
    tc <- contrast_text(pc)
    sc <- if (identical(tc, "#FFFFFF")) "#F0F0F0" else "#1C2F45"
    t27 <- team_cap[team_cap$team == ab & team_cap$season_id == FIRST_CONTRACT_YEAR, ]
    status_str <- if (nrow(t27)) sprintf("2026-27  ·  %s  ·  Payroll: $%.1fM", t27$tax_status[1], t27$payroll_M[1]) else "2026-27"
    div(style = sprintf("display:flex; align-items:center; gap:12px; background:%s; padding:12px 16px; border-radius:8px; margin-bottom:10px;", pc),
        if (!is.na(lg)) tags$img(src = lg, height = "40px") else NULL,
        tags$div(tags$div(nm, style = sprintf("color:%s; font-weight:700; font-size:1.2rem;", tc)),
                 tags$div(status_str, style = sprintf("color:%s; font-size:.82rem;", sc))))
  })

  output$ros_table <- DT::renderDT({
    d <- cc %>% filter(team == input$ros_team) %>%
      transmute(
        `#` = coalesce(na_if(trimws(as.character(jersey)), ""), "-"),
        Player = player, Pos = coalesce(pos, "-"), Arch = archetype, Age = age_now,
        `Sal ($M)` = round(salary / 1e6, 1), `Cap%` = round(pay_2026_27_pct_cap, 1),
        Verdict = verdict, `Overpay ($M)` = round(overpay_M, 1), `Final Call` = final_call
      ) %>% arrange(desc(`Sal ($M)`))
    DT::datatable(d, rownames = FALSE, options = list(pageLength = 18, dom = "t", scrollX = TRUE)) %>%
      DT::formatStyle(names(d), color = FG, backgroundColor = BG2)
  })

  output$ros_cap <- renderPlot({
    pay_M <- team_payroll_27(input$ros_team) / 1e6
    validate(need(!is.na(pay_M), "No 2026-27 payroll data"))

    use_floor <- isTRUE(input$ros_start_floor) && pay_M >= min_floor_27
    x_floor   <- if (use_floor) min_floor_27 else 0
    x_lbl     <- if (use_floor) sprintf("$M (starts at $%.1fM salary floor)", min_floor_27) else "$M"

    bar_df <- data.frame(lbl = "2026-27 Payroll", pay_M = pay_M)
    lines  <- data.frame(
      val = c(thr27$salary_cap_M, thr27$tax_line_M, thr27$first_apron_M, thr27$second_apron_M),
      lab = c("Cap", "Tax", "1st apron", "2nd apron")
    )
    ggplot() +
      geom_col(data = bar_df, aes(x = pay_M, y = lbl),
               fill = bar_color(input$ros_team), width = 0.4) +
      geom_vline(data = lines, aes(xintercept = val, color = lab), linetype = "dashed") +
      scale_color_manual(values = c("Cap" = "#2E8B57", "Tax" = "#F58426",
                                    "1st apron" = TEAM_RED, "2nd apron" = "#6A4C93"), name = NULL) +
      scale_x_continuous(expand = expansion(mult = c(0, 0.06))) +
      coord_cartesian(xlim = c(x_floor, NA)) +
      labs(x = x_lbl, y = NULL) + dark_gg() +
      theme(legend.position = "bottom", legend.text = element_text(size = 7.5))
  })

  ros_cap_key <- reactiveVal(NULL)
  observeEvent(list(input$ros_cap_hover, input$ros_team), {
    h <- input$ros_cap_hover
    if (is.null(h) || is.null(h$x) || is.null(h$y) || abs(h$y - 1) > 0.42) {
      ros_cap_key(NULL)
      return()
    }
    pay_M <- team_payroll_27(input$ros_team) / 1e6
    if (is.na(pay_M)) {
      ros_cap_key(NULL)
      return()
    }
    ros_cap_key(list(team = input$ros_team, pay_M = round(pay_M, 2)))
  }, ignoreNULL = FALSE)

  output$ros_cap_tooltip <- renderUI({
    k <- ros_cap_key()
    if (is.null(k)) return(NULL)
    div(
      class = "plot-tooltip",
      tags$div(sprintf("%s — 2026-27", team_name(k$team)), style = "font-weight:700;"),
      tags$div(sprintf("Payroll: $%.2fM (%s)", k$pay_M, status_for(k$pay_M * 1e6, FIRST_CONTRACT_YEAR))),
      cap_proximity_ui(k$pay_M, FIRST_CONTRACT_YEAR)
    )
  })

  output$ros_insights <- renderUI({
    t27 <- team_cap[team_cap$team == input$ros_team & team_cap$season_id == FIRST_CONTRACT_YEAR, ]
    d <- cc %>% filter(team == input$ros_team)
    validate(need(nrow(t27) == 1, "No team summary"))
    tags$ul(style = paste0("color:", FG, "; margin:0; padding-left:18px; font-size:.86rem; line-height:1.5;"),
      tags$li(sprintf("%d contracts | 2025-26 Wins: %s | Rebuilding: %s",
                      nrow(d), ifelse(is.na(t27$wins_context[1]), "-", t27$wins_context[1]),
                      ifelse(isTRUE(t27$rebuilding[1]), "Yes (<=30 wins)", "No"))),
      tags$li(sprintf("Remaining Portfolio: %s committed vs. %s fair value (%s net).",
                      fmtM_raw(t27$committed_remaining_M[1]), fmtM_raw(t27$fair_remaining_M[1]),
                      fmtSignedM(t27$overpay_remaining_M[1]))),
      tags$li(sprintf("Est. Luxury Tax Exposure (lower bound): %s.", fmtM_raw(t27$tax_cost_M[1]))),
      tags$li(sprintf("Action Mix: %d trade candidates · %d extend/re-sign · %d let walk/decline.",
                      t27$trade_candidates[1], t27$extend_or_resign[1], t27$let_walk_or_decline[1]))
    )
  })

  output$ros_outlook <- renderPlot({
    d <- team_cap %>%
      filter(team == input$ros_team, season_id >= FIRST_CONTRACT_YEAR, !is.na(payroll_M)) %>%
      arrange(season_id)
    validate(need(nrow(d) > 0, "No future payroll data"))

    ggplot(d, aes(season_id)) +
      geom_col(aes(y = payroll_M), fill = bar_color(input$ros_team), width = 0.6) +
      geom_line(aes(y = salary_cap_M, color = "Salary Cap"), linetype = "dashed", linewidth = 0.7) +
      geom_line(aes(y = tax_line_M, color = "Luxury Tax"), linetype = "dashed", linewidth = 0.7) +
      geom_line(aes(y = first_apron_M, color = "1st Apron"), linetype = "dashed", linewidth = 0.7) +
      geom_line(aes(y = second_apron_M, color = "2nd Apron"), linetype = "dashed", linewidth = 0.7) +
      scale_color_manual(values = c("Salary Cap" = "#2E8B57", "Luxury Tax" = "#F58426",
                                    "1st Apron" = TEAM_RED, "2nd Apron" = "#9B7EDE"), name = NULL) +
      scale_x_continuous(breaks = d$season_id, labels = season_label(d$season_id)) +
      scale_y_continuous(expand = expansion(mult = c(0, 0.06))) +
      coord_cartesian(ylim = c(0, NA)) +
      labs(x = NULL, y = "$M") + dark_gg() +
      theme(legend.position = "bottom", legend.text = element_text(size = 8))
  })

  ros_outlook_key <- reactiveVal(NULL)
  observeEvent(list(input$ros_outlook_hover, input$ros_team), {
    h <- input$ros_outlook_hover
    if (is.null(h) || is.null(h$x) || is.null(h$y)) {
      ros_outlook_key(NULL)
      return()
    }
    yr <- round(h$x)
    if (yr < FIRST_CONTRACT_YEAR || yr > max(TRADE_SEASONS) || abs(h$x - yr) > 0.48) {
      ros_outlook_key(NULL)
      return()
    }
    row <- team_cap %>% filter(team == input$ros_team, season_id == yr, !is.na(payroll_M))
    if (nrow(row) != 1) {
      ros_outlook_key(NULL)
      return()
    }
    thr        <- thresholds_for(yr) / 1e6
    vals       <- unname(thr[c("cap", "tax", "apron1", "apron2")])
    y_span     <- if (!is.null(h$domain$top) && !is.null(h$domain$bottom)) h$domain$top - h$domain$bottom else 100
    line_tol   <- max(2.5, y_span * 0.045)
    line_dists <- ifelse(is.na(vals), Inf, abs(h$y - vals))
    hit_idx    <- which.min(line_dists)
    on_line    <- is.finite(line_dists[hit_idx]) && line_dists[hit_idx] <= line_tol

    ros_outlook_key(list(
      team    = input$ros_team,
      yr      = as.integer(yr),
      pay_M   = round(row$payroll_M, 2),
      hit_idx = if (on_line) as.integer(hit_idx) else 0L
    ))
  }, ignoreNULL = FALSE)

  output$ros_outlook_tooltip <- renderUI({
    k <- ros_outlook_key()
    if (is.null(k)) return(NULL)

    pay_M <- k$pay_M
    yr    <- k$yr
    st    <- status_for(pay_M * 1e6, yr)
    thr   <- thresholds_for(yr) / 1e6
    labs  <- c("Salary Cap", "Luxury Tax", "1st Apron", "2nd Apron")
    vals  <- unname(thr[c("cap", "tax", "apron1", "apron2")])

    detail_ui <- if (k$hit_idx > 0L) {
      idx     <- k$hit_idx
      d       <- pay_M - vals[idx]
      gap_txt <- if (abs(d) < 0.005) "At threshold"
                 else if (d < 0) sprintf("$%.2fM below line", abs(d))
                 else sprintf("$%.2fM over line", d)
      gap_col <- if (d < 0) "#4CAF50" else if (idx >= 3) "#FF6B6B" else "#F58426"
      tagList(
        tags$div(sprintf("%s (%s): $%.2fM", labs[idx], season_label(yr), vals[idx]),
                 style = "color:#7CC4FA; font-weight:600; margin-top:2px;"),
        tags$div(sprintf("Team vs. %s: %s", labs[idx], gap_txt),
                 style = sprintf("color:%s; font-size:.74rem; font-weight:600;", gap_col))
      )
    } else {
      cap_proximity_ui(pay_M, yr)
    }

    div(
      class = "plot-tooltip",
      tags$div(sprintf("%s — %s", team_name(k$team), season_label(yr)), style = "font-weight:700;"),
      tags$div(sprintf("Committed: $%.2fM (%s)", pay_M, st)),
      detail_ui
    )
  })

  # ===================== Tab 3: Trade Insights (DuckDB-backed) ===================== #
  observeEvent(input$ta, {
    updateSelectizeInput(session, "pa", choices = players_of(input$ta), selected = character(0))
  })
  observeEvent(input$tb, {
    updateSelectizeInput(session, "pb", choices = players_of(input$tb), selected = character(0))
  })

  ids_for <- function(team, pids) {
    if (is.null(pids) || !length(pids)) return(character(0))
    cc$player_id[cc$team == team & cc$player_id %in% pids]
  }

  sal_by_season <- function(ids) {
    s <- setNames(rep(0, length(TRADE_SEASONS)), as.character(TRADE_SEASONS))
    if (is.null(cl_cur) || !length(ids)) return(s)
    d <- cl_cur %>%
      filter(player_id %in% ids, season %in% TRADE_SEASONS) %>%
      group_by(season) %>%
      summarise(v = sum(salary, na.rm = TRUE), .groups = "drop")
    if (nrow(d) > 0) s[as.character(d$season)] <- d$v
    s
  }

  payroll_by_season <- function(team) {
    s <- setNames(rep(0, length(TRADE_SEASONS)), as.character(TRADE_SEASONS))
    d <- team_cap %>% filter(team == !!team, season_id %in% TRADE_SEASONS)
    if (nrow(d) > 0) {
      s[as.character(d$season_id)] <- ifelse(is.na(d$payroll_M), 0, d$payroll_M * 1e6)
    }
    s
  }

  # Projected wins above replacement: 2026-27 and next 3 seasons while under contract
  wins_now <- function(ids) {
    if (is.null(aging) || !length(ids)) return(0)
    sum(aging$proj_wins[aging$player_id %in% ids & aging$season == FIRST_CONTRACT_YEAR], na.rm = TRUE)
  }

  wins_3yr <- function(ids) {
    if (is.null(aging) || is.null(cl_cur) || !length(ids)) return(0)
    yrs <- cl_cur %>%
      filter(player_id %in% ids, season %in% FIRST_CONTRACT_YEAR:(FIRST_CONTRACT_YEAR + 2)) %>%
      select(player_id, season)
    sum(aging %>% inner_join(yrs, by = c("player_id", "season")) %>% pull(proj_wins), na.rm = TRUE)
  }

  # Contract value = fair value minus committed pay over remaining deal (+ = team surplus)
  value_of <- function(ids) {
    if (is.null(cyv) || !length(ids)) return(list(v = 0, missing = 0))
    d <- cyv %>% filter(player_id %in% ids)
    list(
      v = -sum(d$overpay_M, na.rm = TRUE) * 1e6,
      missing = length(setdiff(ids, d$player_id[!is.na(d$fair_M)]))
    )
  }

  side <- function(team, out_ids, in_ids) {
    roster <- cc$player_id[cc$team == team]
    pay_b <- payroll_by_season(team)
    pay_a <- pay_b - sal_by_season(out_ids) + sal_by_season(in_ids)
    s0 <- as.character(FIRST_CONTRACT_YEAR)
    tax_b <- mapply(tax_bill, pay_b, TRADE_SEASONS)
    tax_a <- mapply(tax_bill, pay_a, TRADE_SEASONS)
    st_b  <- mapply(status_for, pay_b, TRADE_SEASONS)
    st_a  <- mapply(status_for, pay_a, TRADE_SEASONS)
    v_in  <- value_of(in_ids)
    v_out <- value_of(out_ids)

    sals_27 <- function(ids) {
      if (is.null(cl_cur) || !length(ids)) return(numeric(0))
      d <- cl_cur %>% filter(player_id %in% ids, season == FIRST_CONTRACT_YEAR)
      d$salary[!is.na(d$salary)]
    }

    commit <- function(ids) {
      if (is.null(cl_cur) || !length(ids)) return(list(total = 0, last = NA))
      d <- cl_cur %>% filter(player_id %in% ids)
      list(total = sum(d$salary, na.rm = TRUE), last = if (nrow(d)) max(d$season) else NA)
    }
    age_of <- function(ids) if (!length(ids)) NA else mean(cc$age_now[cc$player_id %in% ids], na.rm = TRUE)

    list(
      team = team, out_ids = out_ids, in_ids = in_ids,
      wins_before = wins_now(roster),
      wins_after = wins_now(roster) - wins_now(out_ids) + wins_now(in_ids),
      wins3_delta = wins_3yr(in_ids) - wins_3yr(out_ids),
      value_delta = v_in$v - v_out$v,
      value_missing = v_in$missing + v_out$missing,
      pay_b = pay_b, pay_a = pay_a,
      st_now_b = st_b[[s0]], st_now_a = st_a[[s0]], st_b = st_b, st_a = st_a,
      tax_now_b = tax_b[[s0]], tax_now_a = tax_a[[s0]],
      tax_tot_b = sum(tax_b, na.rm = TRUE), tax_tot_a = sum(tax_a, na.rm = TRUE),
      out_sal = sal_by_season(out_ids)[[s0]], in_sal = sal_by_season(in_ids)[[s0]],
      out_sals = sals_27(out_ids), in_sals = sals_27(in_ids),
      commit_in = commit(in_ids), commit_out = commit(out_ids),
      age_in = age_of(in_ids), age_out = age_of(out_ids),
      timeline = timeline_of(team)
    )
  }

  trade <- reactive({
    req(input$ta, input$tb)
    validate(need(input$ta != input$tb, "Pick two different teams."))
    ia <- ids_for(input$ta, input$pa)
    ib <- ids_for(input$tb, input$pb)
    list(
      ready = length(ia) + length(ib) > 0,
      A = side(input$ta, ia, ib),
      B = side(input$tb, ib, ia)
    )
  })

  signed_num <- function(x, digits = 1, unit = "") {
    if (is.na(x)) return("-")
    paste0(ifelse(x >= 0, "+", "\u2212"), unit, formatC(abs(x), format = "f", digits = digits))
  }
  signed_usd <- function(x) {
    if (is.na(x)) return("-")
    paste0(ifelse(x >= 0, "+", "\u2212"), "$", formatC(abs(x) / 1e6, format = "f", digits = 1), "M")
  }
  delta_col <- function(x, good_if_positive = TRUE) {
    if (is.na(x) || abs(x) < 1e-9) MUTED
    else if ((x > 0) == good_if_positive) "#4caf50"
    else "#ff6b6b"
  }

  empty_trade_msg <- div(
    style = paste0("color:", MUTED, "; padding:8px;"),
    "Add players to either side to see the before / after comparison."
  )

  # ---- Trade Headline ---- #
  output$trade_headline <- renderUI({
    t <- trade(); if (!t$ready) return(NULL)
    A <- t$A; B <- t$B
    dA <- A$wins_after - A$wins_before
    now_txt <- if (abs(dA) < 0.05) {
      "Neither team gains projected wins in 2026-27"
    } else {
      sprintf("%s gains %.1f projected wins in 2026-27", if (dA > 0) A$team else B$team, abs(dA))
    }
    val_txt <- if (abs(A$value_delta) < 0.5e6) {
      "contract value is roughly even"
    } else {
      sprintf("%s gains %s of contract value", if (A$value_delta > 0) A$team else B$team, fmtM(abs(A$value_delta)))
    }
    lt_txt <- if (abs(A$wins3_delta) < 0.05) {
      ""
    } else {
      sprintf("Over the next 3 seasons, %s comes out %.1f wins ahead.",
              if (A$wins3_delta > 0) A$team else B$team, abs(A$wins3_delta))
    }
    div(
      style = sprintf("background:%s; border-left:6px solid %s; padding:12px 16px; border-radius:8px; margin-bottom:12px;",
                      BG2, TEAM_RED),
      tags$div(paste0(now_txt, "; ", val_txt, "."), style = "font-size:1.15rem; font-weight:700;"),
      if (nzchar(lt_txt)) tags$div(lt_txt, style = paste0("color:", MUTED, ";"))
    )
  })

  # ---- Trade Before vs. After Scorecard ---- #
  output$trade_scorecard <- renderUI({
    t <- trade(); if (!t$ready) return(empty_trade_msg)
    A <- t$A; B <- t$B

    cell <- function(before, after, delta, good_pos = TRUE) {
      tags$td(
        tags$span(before, style = paste0("color:", MUTED, ";")), " \u2192 ",
        tags$span(after, style = "font-weight:700;"),
        if (!is.null(delta)) tags$span(
          paste0("  (", delta$txt, ")"),
          style = paste0("color:", delta_col(delta$x, good_pos), ";")
        )
      )
    }
    only <- function(x, txt, good_pos = TRUE) {
      tags$td(tags$span(txt, style = paste0("font-weight:700; color:", delta_col(x, good_pos), ";")))
    }
    commit_txt <- function(s) {
      i <- s$commit_in; o <- s$commit_out
      paste0(
        "In ", fmtM(i$total), if (!is.na(i$last)) paste0(" thru ", season_label(i$last)) else "",
        " / out ", fmtM(o$total), if (!is.na(o$last)) paste0(" thru ", season_label(o$last)) else ""
      )
    }
    row <- function(label, a, b, note = NULL) {
      tags$tr(
        tags$td(
          label,
          if (!is.null(note)) tags$div(note, style = paste0("color:", MUTED, "; font-size:.7rem;")),
          style = "font-weight:600;"
        ),
        a, b
      )
    }

    dwa <- A$wins_after - A$wins_before
    dwb <- B$wins_after - B$wins_before

    tags$table(
      class = "table table-sm trade-table",
      tags$thead(tags$tr(
        tags$th(""),
        tags$th(paste0(team_name(A$team), " (", A$timeline$label, ")"), style = "color:#FFFFFF;"),
        tags$th(paste0(team_name(B$team), " (", B$timeline$label, ")"), style = "color:#FFFFFF;")
      )),
      tags$tbody(
        row("Projected wins, 2026-27",
            cell(formatC(A$wins_before, format = "f", digits = 1), formatC(A$wins_after, format = "f", digits = 1),
                 list(x = dwa, txt = signed_num(dwa))),
            cell(formatC(B$wins_before, format = "f", digits = 1), formatC(B$wins_after, format = "f", digits = 1),
                 list(x = dwb, txt = signed_num(dwb))),
            "Aging model"),
        row("Projected wins, next 3 seasons",
            only(A$wins3_delta, signed_num(A$wins3_delta)),
            only(B$wins3_delta, signed_num(B$wins3_delta)),
            "Contract years only"),
        row("Contract value",
            only(A$value_delta, signed_usd(A$value_delta)),
            only(B$value_delta, signed_usd(B$value_delta)),
            "Fair value minus pay"),
        row("Payroll, 2026-27",
            cell(fmtM(A$pay_b[[1]]), fmtM(A$pay_a[[1]]),
                 list(x = A$pay_a[[1]] - A$pay_b[[1]], txt = signed_usd(A$pay_a[[1]] - A$pay_b[[1]])), FALSE),
            cell(fmtM(B$pay_b[[1]]), fmtM(B$pay_a[[1]]),
                 list(x = B$pay_a[[1]] - B$pay_b[[1]], txt = signed_usd(B$pay_a[[1]] - B$pay_b[[1]])), FALSE)),
        row("Cap status, 2026-27", cell(A$st_now_b, A$st_now_a, NULL), cell(B$st_now_b, B$st_now_a, NULL)),
        row("Luxury tax, 2026-27",
            cell(fmtM(A$tax_now_b), fmtM(A$tax_now_a),
                 list(x = A$tax_now_a - A$tax_now_b, txt = signed_usd(A$tax_now_a - A$tax_now_b)), FALSE),
            cell(fmtM(B$tax_now_b), fmtM(B$tax_now_a),
                 list(x = B$tax_now_a - B$tax_now_b, txt = signed_usd(B$tax_now_a - B$tax_now_b)), FALSE),
            "1.5x flat rate"),
        row("Luxury tax, 2026-27 to 2031-32",
            cell(fmtM(A$tax_tot_b), fmtM(A$tax_tot_a),
                 list(x = A$tax_tot_a - A$tax_tot_b, txt = signed_usd(A$tax_tot_a - A$tax_tot_b)), FALSE),
            cell(fmtM(B$tax_tot_b), fmtM(B$tax_tot_a),
                 list(x = B$tax_tot_a - B$tax_tot_b, txt = signed_usd(B$tax_tot_a - B$tax_tot_b)), FALSE),
            "Signed deals only"),
        row("Salary committed", tags$td(commit_txt(A)), tags$td(commit_txt(B)))
      ),
      if (A$value_missing + B$value_missing > 0) tags$caption(
        style = paste0("color:", MUTED, "; font-size:.72rem; caption-side:bottom;"),
        sprintf("%d player(s) in the deal have no fair value (CBA-set or under 500 minutes in 2025-26); their contract value counts as zero.",
                (A$value_missing + B$value_missing) %/% 2)
      )
    )
  })

  # ---- Trade: Players in the Deal ---- #
  verdict_badge <- function(v, lean) {
    v_str    <- if (is.null(v) || is.na(v) || !nzchar(trimws(v))) "-" else trimws(v)
    lean_str <- if (is.null(lean) || is.na(lean)) "" else trimws(lean)
    col <- switch(v_str,
      "Overvalued"  = "#c8102e",
      "Undervalued" = "#2e8b57",
      "Fair"        = "#5a6b7d",
      "CBA-set"     = "#17A2B8",
      "#3a4a5e"
    )
    lab <- if (nzchar(lean_str)) lean_str else v_str
    if (nzchar(lean_str)) col <- if (grepl("over", lean_str, ignore.case = TRUE)) "#e06b7d" else "#6fbf8f"
    tags$span(
      lab,
      style = sprintf("background:%s; color:#fff; padding:2px 8px; border-radius:10px; font-size:.73rem; white-space:nowrap;", col)
    )
  }

  output$trade_players <- renderUI({
    t <- trade(); if (!t$ready) return(empty_trade_msg)
    mk <- function(ids, from, to) {
      if (!length(ids)) return(NULL)
      r <- cc %>%
        filter(player_id %in% ids) %>%
        select(player_id, player, age_now, salary, years_remaining,
               fair_2026_27_pct_cap, verdict, lean, final_call, flags) %>%
        left_join(
          aging %>% filter(season == FIRST_CONTRACT_YEAR) %>% select(player_id, proj_wins),
          by = "player_id"
        )
      r$from <- from; r$to <- to
      r
    }
    d <- bind_rows(mk(t$A$out_ids, t$A$team, t$B$team), mk(t$B$out_ids, t$B$team, t$A$team))
    capN <- thresholds_for(FIRST_CONTRACT_YEAR)[["cap"]]

    rows <- lapply(seq_len(nrow(d)), function(i) {
      x <- d[i, ]
      tags$tr(
        tags$td(
          tags$div(x$player, style = "font-weight:600;"),
          tags$div(
            paste0(x$from, " \u2192 ", x$to, "  |  age ", ifelse(is.na(x$age_now), "-", x$age_now),
                   "  |  ", x$years_remaining, " yr left"),
            style = paste0("color:", MUTED, "; font-size:.72rem;")
          ),
          if (!is.na(x$flags) && nzchar(trimws(x$flags))) tags$div(x$flags, style = "color:#F58426; font-size:.7rem;")
        ),
        tags$td(fmtM(x$salary)),
        tags$td(ifelse(is.na(x$fair_2026_27_pct_cap), "-", fmtM(x$fair_2026_27_pct_cap / 100 * capN))),
        tags$td(ifelse(is.na(x$proj_wins), "-", formatC(x$proj_wins, format = "f", digits = 1))),
        tags$td(verdict_badge(x$verdict, x$lean))
      )
    })

    tags$table(
      class = "table table-sm trade-table",
      tags$thead(tags$tr(
        tags$th("Player"), tags$th("Salary 26-27"), tags$th("Fair 26-27"),
        tags$th("Proj. wins"), tags$th("Verdict")
      )),
      tags$tbody(rows)
    )
  })

  # ---- Trade: Fit & Warnings ---- #
  output$trade_fit <- renderUI({
    t <- trade(); if (!t$ready) return(empty_trade_msg)
    warn <- function(s) {
      out <- character(0)
      tl <- s$timeline$label
      dw <- s$wins_after - s$wins_before
      if (tl == "Contending" && dw < -0.3) out <- c(out, sprintf("Contender gives up %.1f projected wins this season.", abs(dw)))
      if (tl == "Contending" && dw > 0.3)  out <- c(out, sprintf("Adds %.1f projected wins now, which fits a contender.", dw))
      if (tl == "Rebuilding") {
        old <- cc %>% filter(player_id %in% s$in_ids, age_now >= 29, years_remaining >= 3)
        if (nrow(old)) out <- c(out, sprintf("Rebuilding team takes on %s (age 29+, 3+ seasons left).", paste(old$player, collapse = ", ")))
        if (s$value_delta > 0) out <- c(out, "Gains contract value, which fits a rebuild.")
      }
      if (s$st_now_a != s$st_now_b) out <- c(out, sprintf("Cap status changes: %s \u2192 %s.", s$st_now_b, s$st_now_a))
      later <- which(s$st_a != s$st_b)
      later <- later[TRADE_SEASONS[later] > FIRST_CONTRACT_YEAR]
      if (length(later)) {
        out <- c(out, sprintf("Cap status in %s: %s \u2192 %s.",
                              season_label(TRADE_SEASONS[later[1]]), s$st_b[[later[1]]], s$st_a[[later[1]]]))
      }
      bad <- cc %>% filter(player_id %in% s$in_ids, verdict == "Overvalued")
      if (nrow(bad)) out <- c(out, sprintf("Takes on overvalued contract(s): %s.", paste(bad$player, collapse = ", ")))
      good <- cc %>% filter(player_id %in% s$out_ids, verdict == "Undervalued")
      if (nrow(good)) out <- c(out, sprintf("Gives up undervalued contract(s): %s.", paste(good$player, collapse = ", ")))

      arch_lost <- intersect(unique(cc$archetype[cc$player_id %in% s$out_ids]), REAL_ARCHETYPES)
      for (a in arch_lost) {
        left <- sum(cc$team == s$team & cc$archetype == a & !cc$player_id %in% s$out_ids, na.rm = TRUE) +
                sum(cc$player_id %in% s$in_ids & cc$archetype == a, na.rm = TRUE)
        if (left == 0) out <- c(out, sprintf("Loses its only %s player.", sub("s$", "", a)))
      }
      if (!length(out)) out <- "No fit concerns flagged."

      div(
        style = "margin-bottom:10px;",
        tags$div(
          sprintf("%s: %s%s", s$team, s$timeline$label,
                  if (!is.na(s$timeline$wins)) sprintf(" (%d wins in 2025-26)", as.integer(s$timeline$wins)) else ""),
          style = "font-weight:700; color:#FFFFFF;"
        ),
        tags$ul(style = "margin:4px 0 0 0; padding-left:18px; font-size:.85rem;", lapply(out, tags$li))
      )
    }
    tagList(warn(t$A), warn(t$B))
  })

  # ---- Trade: Multi-year Payroll Before vs. After + Flicker-Free Hover ---- #
  output$trade_cap <- renderPlot({
    t <- trade(); validate(need(t$ready, "Add players to either side."))
    mk <- function(s) rbind(
      data.frame(team = s$team, season = TRADE_SEASONS, payroll = unname(s$pay_b) / 1e6, when = "Before"),
      data.frame(team = s$team, season = TRADE_SEASONS, payroll = unname(s$pay_a) / 1e6, when = "After")
    )
    d <- rbind(mk(t$A), mk(t$B))
    d$team <- factor(d$team, levels = c(t$A$team, t$B$team))
    thr <- do.call(rbind, lapply(TRADE_SEASONS, function(s) {
      x <- thresholds_for(s)
      data.frame(
        season = s,
        val = c(x[["tax"]], x[["apron1"]], x[["apron2"]]) / 1e6,
        lab = c("Luxury tax", "1st apron", "2nd apron")
      )
    }))

    ggplot(d, aes(season, payroll)) +
      geom_line(data = thr, aes(season, val, color = lab), linetype = "dashed", linewidth = 0.5, inherit.aes = FALSE) +
      geom_line(aes(linetype = when, alpha = when), color = "#E9ECEF", linewidth = 1) +
      geom_point(aes(alpha = when), color = "#E9ECEF", size = 1.8) +
      scale_alpha_manual(values = c(Before = 0.45, After = 1), name = NULL) +
      scale_linetype_manual(values = c(Before = "dotted", After = "solid"), name = NULL) +
      scale_color_manual(values = c("Luxury tax" = "#F58426", "1st apron" = TEAM_RED, "2nd apron" = "#6A4C93"), name = NULL) +
      scale_x_continuous(breaks = TRADE_SEASONS, labels = season_label(TRADE_SEASONS)) +
      facet_wrap(~team) +
      labs(x = NULL, y = "$M", subtitle = "Signed contracts only; later seasons fall as deals expire. Lines grow 5%/yr past 2026-27.") +
      dark_gg() +
      theme(
        legend.position = "bottom",
        legend.text = element_text(size = 9),
        axis.text.x = element_text(angle = 45, hjust = 1, size = 9),
        plot.subtitle = element_text(size = 9, color = MUTED),
        strip.text = element_text(color = FG, face = "bold", size = 12)
      )
  })

  trade_cap_key <- reactiveVal(NULL)
  observeEvent(list(input$trade_cap_hover, input$ta, input$tb, input$pa, input$pb), {
    h <- input$trade_cap_hover
    if (is.null(h) || is.null(h$x) || is.null(h$y) || is.null(h$panelvar1) ||
        is.null(input$ta) || is.null(input$tb) || identical(input$ta, input$tb)) {
      trade_cap_key(NULL)
      return()
    }
    t <- trade()
    if (!t$ready) {
      trade_cap_key(NULL)
      return()
    }
    s  <- if (identical(h$panelvar1, t$A$team)) t$A else if (identical(h$panelvar1, t$B$team)) t$B else NULL
    yr <- round(h$x)
    if (is.null(s) || yr < FIRST_CONTRACT_YEAR || yr > max(TRADE_SEASONS) || abs(h$x - yr) > 0.48) {
      trade_cap_key(NULL)
      return()
    }

    yr_key     <- as.character(yr)
    thr        <- thresholds_for(yr) / 1e6
    vals       <- unname(thr[c("tax", "apron1", "apron2")])
    y_span     <- if (!is.null(h$domain$top) && !is.null(h$domain$bottom)) h$domain$top - h$domain$bottom else 200
    line_tol   <- max(3.0, y_span * 0.045)
    line_dists <- ifelse(is.na(vals), Inf, abs(h$y - vals))
    hit_idx    <- which.min(line_dists)
    on_line    <- is.finite(line_dists[hit_idx]) && line_dists[hit_idx] <= line_tol

    trade_cap_key(list(
      team     = s$team,
      yr       = as.integer(yr),
      before_M = round(unname(s$pay_b[[yr_key]]) / 1e6, 2),
      after_M  = round(unname(s$pay_a[[yr_key]]) / 1e6, 2),
      st_b     = unname(s$st_b[[yr_key]]),
      st_a     = unname(s$st_a[[yr_key]]),
      hit_idx  = if (on_line) as.integer(hit_idx) else 0L
    ))
  }, ignoreNULL = FALSE)

  output$trade_cap_tooltip <- renderUI({
    k <- trade_cap_key()
    if (is.null(k)) return(NULL)

    yr      <- k$yr
    delta_M <- k$after_M - k$before_M
    thr     <- thresholds_for(yr) / 1e6
    labs    <- c("Luxury Tax", "1st Apron", "2nd Apron")
    vals    <- unname(thr[c("tax", "apron1", "apron2")])

    detail_ui <- if (k$hit_idx > 0L) {
      idx     <- k$hit_idx
      d       <- k$after_M - vals[idx]
      gap_txt <- if (abs(d) < 0.005) "At threshold"
                 else if (d < 0) sprintf("$%.2fM below line", abs(d))
                 else sprintf("$%.2fM over line", d)
      gap_col <- if (d < 0) "#4CAF50" else if (idx >= 2) "#FF6B6B" else "#F58426"
      tagList(
        tags$div(sprintf("%s (%s): $%.2fM", labs[idx], season_label(yr), vals[idx]),
                 style = "color:#7CC4FA; font-weight:600; margin-top:2px;"),
        tags$div(sprintf("Post-trade vs. %s: %s", labs[idx], gap_txt),
                 style = sprintf("color:%s; font-size:.74rem; font-weight:600;", gap_col))
      )
    } else {
      cap_proximity_ui(k$after_M, yr)
    }

    status_line <- if (!identical(k$st_b, k$st_a)) {
      sprintf("Status: %s \u2192 %s", k$st_b, k$st_a)
    } else {
      sprintf("Status: %s", k$st_a)
    }

    div(
      class = "plot-tooltip",
      tags$div(sprintf("%s — %s", team_name(k$team), season_label(yr)), style = "font-weight:700;"),
      tags$div(
        tags$span(sprintf("Before: $%.2fM \u2192 ", k$before_M), style = paste0("color:", MUTED, ";")),
        tags$span(sprintf("After: $%.2fM", k$after_M), style = "font-weight:700;"),
        tags$span(
          sprintf(" (%s)", fmtSignedM(delta_M)),
          style = sprintf("color:%s; font-weight:600;", delta_col(delta_M, good_if_positive = FALSE))
        )
      ),
      tags$div(status_line, style = paste0("color:", FG, "; font-size:.73rem;")),
      detail_ui
    )
  })

  # ---- Trade: Rules Check (2026-27 Three-Tier CBA Matching + Aprons) ---- #
  output$trade_match <- renderUI({
    t <- trade(); if (!t$ready) return(empty_trade_msg)
    s0  <- as.character(FIRST_CONTRACT_YEAR)
    thr <- thresholds_for(FIRST_CONTRACT_YEAR)

    rule <- function(s) {
      st     <- s$st_now_a
      pay_a  <- s$pay_a[[s0]]
      inn    <- s$in_sal
      out    <- s$out_sal
      n_out  <- length(s$out_ids)
      hard_cap_note <- NULL

      res <- if (st == "Over 2nd apron") {
        if (inn > out) {
          list(ok = FALSE, msg = sprintf(
            "Over 2nd apron: incoming (%s) cannot exceed outgoing (%s) — 100%% max, no $0.25M cushion.",
            fmtM(inn), fmtM(out)
          ))
        } else if (!can_match_no_agg(s$out_sals, s$in_sals)) {
          list(ok = FALSE, msg = sprintf(
            "Over 2nd apron after trade: incoming salaries (%s) cannot be matched without aggregating %d outgoing contracts.",
            fmtM(inn), n_out
          ))
        } else {
          list(ok = TRUE, msg = "Passes 2nd-apron 100% dollar-for-dollar rule (each incoming contract fits within a single outgoing salary; no aggregation).")
        }
      } else if (st == "Over 1st apron") {
        if (inn > out) {
          list(ok = FALSE, msg = sprintf("Over 1st apron after trade: incoming (%s) cannot exceed outgoing (%s) — 100%% max, no $0.25M cushion.", fmtM(inn), fmtM(out)))
        } else {
          list(ok = TRUE, msg = "Passes 1st-apron 100% dollar-for-dollar rule.")
        }
      } else if (!is.na(pay_a) && pay_a <= thr[["cap"]] + CBA_TPE_ALLOWANCE) {
        list(ok = TRUE, msg = sprintf("Finishes under/within $0.25M of the %s cap: absorbs salary into cap room.", fmtM(thr[["cap"]])))
      } else if (out == 0 && inn > 0) {
        list(ok = FALSE, msg = "Over the cap with $0 outgoing salary: requires cap space or an existing trade exception.")
      } else {
        m <- cba_expanded_match(out, FIRST_CONTRACT_YEAR)
        if (inn > m$allowed) {
          list(ok = FALSE, msg = sprintf("Takes back %s vs. %s max allowed [%s].", fmtM(inn), fmtM(m$allowed), m$band))
        } else if (inn <= out + CBA_TPE_ALLOWANCE) {
          list(ok = TRUE, msg = sprintf("Within standard 100%% + $0.25M matching (%s allowed; expanded max %s via %s).",
                                        fmtM(out + CBA_TPE_ALLOWANCE), fmtM(m$allowed), m$band))
        } else {
          hard_cap_note <- sprintf("Note: Using expanded matching hard-caps %s at the 1st apron (%s) for 2026-27.",
                                   s$team, fmtM(thr[["apron1"]]))
          list(ok = TRUE, msg = sprintf("Takes back %s, within %s max allowed [%s].", fmtM(inn), fmtM(m$allowed), m$band))
        }
      }

      div(
        style = "margin-bottom:10px;",
        tags$div(
          tags$span(if (res$ok) "\u2714 " else "\u2716 ",
                    style = paste0("color:", if (res$ok) "#4caf50" else "#ff6b6b", ";")),
          tags$span(sprintf("%s: out %s, in %s (%s)", s$team, fmtM(out), fmtM(inn), st), style = "font-weight:700;")
        ),
        tags$div(res$msg, style = paste0("color:", FG, "; font-size:.84rem;")),
        if (!is.null(hard_cap_note))
          tags$div(hard_cap_note, style = "color:#F58426; font-size:.75rem; margin-top:2px;")
      )
    }

    mid_addon <- round(CBA_2023_MID_ADDON * (thr[["cap"]] / CBA_2023_CAP), -3)
    t1_max    <- mid_addon - CBA_TPE_ALLOWANCE
    t2_max    <- (mid_addon - CBA_TPE_ALLOWANCE) / 0.25

    tagList(
      rule(t$A), rule(t$B),
      tags$div(
        sprintf(
          "%s 3-tier expanded bands (indexed to %s cap): <=%s out -> 200%%+$0.25M; %s–%s -> out+%s; >%s -> 125%%+$0.25M. ",
          season_label(FIRST_CONTRACT_YEAR), fmtM(thr[["cap"]]),
          fmtM(t1_max), fmtM(t1_max), fmtM(t2_max), fmtM(mid_addon), fmtM(t2_max)
        ),
        "Existing TPEs, trade kickers, poison-pill extensions, minimum exceptions, and cash/picks are not modeled.",
        style = paste0("color:", MUTED, "; font-size:.7rem; margin-top:6px;")
      )
    )
  })

  # ===================== Tab 4: History + v4.1 Aging Projections ===================== #
  output$hist_controls <- renderUI({
    if (identical(input$hist_mode, "Team")) {
      tagList(
        selectInput("hist_pick", "Team", choices = teams_available, selected = DEFAULT_TEAM),
        helpText(style = "font-size:.76rem;",
                 "Hover over any season bar or threshold line to inspect historical and projected cap margins.")
      )
    } else {
      tagList(
        selectizeInput("hist_pick", "Player", choices = hist_player_choices, selected = DEFAULT_HIST_PLAYER),
        selectInput("hist_metric", "Metric",
                    choices = c("Cap Hit (% of cap)", "Salary ($M)", "VORP (History + Aging v4.1)",
                                "BPM (History + Aging v4.1)", "Win Shares", "Usage %", "True Shooting %"),
                    selected = "VORP (History + Aging v4.1)"),
        helpText(style = "font-size:.76rem;",
                 "Pay metrics plot history into v10 fair value; VORP & BPM plot history into v4.1 aging forecasts. ",
                 "Hover over any season to inspect exact historical or projected values.")
      )
    }
  })

  output$hist_plot <- renderPlot({
    req(input$hist_pick)
    if (identical(input$hist_mode, "Team")) {
      d <- team_cap %>% filter(team == input$hist_pick, !is.na(payroll_M)) %>% arrange(season_id)
      validate(need(nrow(d) > 0, "No team payroll history"))
      d$series <- ifelse(d$is_future, "Committed (future)", "Actual payroll")
      ggplot(d, aes(season_id)) +
        geom_col(aes(y = payroll_M, fill = series), width = 0.65) +
        geom_line(aes(y = salary_cap_M), color = "#2E8B57", linewidth = 0.75) +
        geom_line(aes(y = tax_line_M), color = "#F58426", linewidth = 0.75) +
        geom_line(aes(y = first_apron_M), color = TEAM_RED, linewidth = 0.75) +
        geom_line(aes(y = second_apron_M), color = "#9B7EDE", linewidth = 0.75, na.rm = TRUE) +
        geom_vline(xintercept = LAST_COMPLETED_YEAR + 0.5, linetype = "dotted", color = MUTED) +
        scale_fill_manual(values = c("Actual payroll" = TEAM_BLUE, "Committed (future)" = "#6A4C93"), name = NULL) +
        scale_x_continuous(breaks = d$season_id, labels = season_label(d$season_id)) +
        labs(x = NULL, y = "$M", subtitle = "Actual + future committed payroll vs. cap (green), tax (orange), 1st (red), 2nd apron (purple)") +
        dark_gg() + theme(legend.position = "bottom", axis.text.x = element_text(size = 8))
    } else {
      req(input$hist_metric)
      metric <- input$hist_metric
      h <- psm %>% filter(player_id == input$hist_pick) %>% arrange(season)
      validate(need(nrow(h) > 0, "No historical data for this player"))
      pid    <- h$player_id[1]
      p_name <- h$player[1]

      if (metric %in% c("VORP (History + Aging v4.1)", "BPM (History + Aging v4.1)")) {
        is_vorp <- startsWith(metric, "VORP")
        ag <- aging %>% filter(player_id == pid) %>% arrange(season)
        hist_df <- data.frame(season = h$season, val = if (is_vorp) h$vorp else h$bpm, series = "Actual (Historical)")
        parts <- list(hist_df); ribbon <- NULL
        if (nrow(ag) > 0) {
          parts <- c(parts, list(data.frame(
            season = ag$season,
            val = if (is_vorp) ag$proj_vorp else ag$proj_bpm,
            series = "Projected (Aging v4.1)"
          )))
          if (is_vorp) ribbon <- data.frame(season = ag$season, lo = ag$vorp_low, hi = ag$vorp_high)
        }
        long <- do.call(rbind, parts)
        g <- ggplot()
        if (!is.null(ribbon)) {
          g <- g + geom_ribbon(data = ribbon, aes(season, ymin = lo, ymax = hi), fill = "#6EA8FE", alpha = 0.18)
        }
        g +
          geom_line(data = long, aes(season, val, color = series), linewidth = 1.1) +
          geom_point(data = long, aes(season, val, color = series), size = 2.4) +
          geom_vline(xintercept = LAST_COMPLETED_YEAR + 0.5, linetype = "dotted", color = MUTED) +
          scale_color_manual(values = c("Actual (Historical)" = TEAM_RED, "Projected (Aging v4.1)" = "#6EA8FE"), name = NULL) +
          scale_x_continuous(breaks = sort(unique(long$season)), labels = season_label(sort(unique(long$season)))) +
          labs(x = NULL, y = if (is_vorp) "VORP" else "BPM",
               subtitle = paste0(p_name, " — Historical production into v4.1 aging forecast",
                                 if (is_vorp) " (shaded = 80% VORP band)" else "")) +
          dark_gg() + theme(legend.position = "bottom", axis.text.x = element_text(size = 8))

      } else if (metric %in% c("Cap Hit (% of cap)", "Salary ($M)")) {
        is_sal <- metric == "Salary ($M)"
        hist_df <- data.frame(season = h$season, value = if (is_sal) h$salary_M else h$cap_pct_points, series = "Actual")
        parts <- list(hist_df); ribbon <- NULL
        d <- cyv_for(pid)
        if (nrow(d) > 0) {
          parts <- c(parts, list(
            data.frame(season = d$season_id, value = if (is_sal) d$commit_M else d$commit_pct_cap, series = "Committed (future)")
          ))
          if (any(!is.na(d$fair_M))) {
            parts <- c(parts, list(
              data.frame(season = d$season_id, value = if (is_sal) d$fair_M else d$fair_pct_cap, series = "v10 Fair Value")
            ))
            ribbon <- data.frame(
              season = d$season_id,
              lo = if (is_sal) d$fair_lo_pct_cap / 100 * d$cap_M else d$fair_lo_pct_cap,
              hi = if (is_sal) d$fair_hi_pct_cap / 100 * d$cap_M else d$fair_hi_pct_cap
            )
          }
        }
        long <- do.call(rbind, parts)
        g <- ggplot()
        if (!is.null(ribbon)) {
          g <- g + geom_ribbon(data = ribbon, aes(season, ymin = lo, ymax = hi), fill = "#6EA8FE", alpha = 0.16, na.rm = TRUE)
        }
        g +
          geom_line(data = long, aes(season, value, color = series), linewidth = 1.1, na.rm = TRUE) +
          geom_point(data = long, aes(season, value, color = series), size = 2.2, na.rm = TRUE) +
          geom_vline(xintercept = LAST_COMPLETED_YEAR + 0.5, linetype = "dotted", color = MUTED) +
          scale_color_manual(values = c("Actual" = FG, "Committed (future)" = TEAM_RED, "v10 Fair Value" = "#6EA8FE"), name = NULL) +
          scale_x_continuous(breaks = sort(unique(long$season)), labels = season_label(sort(unique(long$season)))) +
          labs(x = NULL, y = if (is_sal) "$M" else "% of cap",
               subtitle = paste(p_name, "— Actual pay into v10 fair value (80% band)")) +
          dark_gg() + theme(legend.position = "bottom", axis.text.x = element_text(size = 8))

      } else {
        pm <- c("Win Shares" = "ws", "Usage %" = "usg", "True Shooting %" = "ts")
        col <- pm[[metric]]
        is_pct <- metric %in% c("Usage %", "True Shooting %")
        vals <- h[[col]]
        scale_100 <- is_pct && any(!is.na(vals)) && max(abs(vals), na.rm = TRUE) <= 1.5
        h_plot <- h %>% mutate(plot_val = if (scale_100) .data[[col]] * 100 else .data[[col]])

        g <- ggplot(h_plot, aes(season, plot_val)) +
          geom_line(color = TEAM_RED, linewidth = 1.1) +
          geom_point(color = TEAM_RED, size = 2.6) +
          scale_x_continuous(breaks = h_plot$season, labels = season_label(h_plot$season)) +
          labs(x = NULL, y = metric, subtitle = paste(p_name, "—", metric, "(Historical)")) +
          dark_gg()
        if (is_pct) {
          g <- g + scale_y_continuous(labels = function(x) paste0(x, "%"))
        }
        g
      }
    }
  })

  # ---- History: Flicker-Free Cursor-Aware Hover ---- #
  hist_key <- reactiveVal(NULL)
  observeEvent(list(input$hist_hover, input$hist_mode, input$hist_pick, input$hist_metric), {
    h <- input$hist_hover
    if (is.null(h) || is.null(h$x) || is.null(h$y) || is.null(input$hist_pick) || !nzchar(input$hist_pick)) {
      hist_key(NULL)
      return()
    }
    yr <- round(h$x)
    if (abs(h$x - yr) > 0.48) {
      hist_key(NULL)
      return()
    }

    if (identical(input$hist_mode, "Team")) {
      row <- team_cap %>% filter(team == input$hist_pick, season_id == yr, !is.na(payroll_M))
      if (nrow(row) != 1) {
        hist_key(NULL)
        return()
      }
      vals       <- c(row$salary_cap_M, row$tax_line_M, row$first_apron_M, row$second_apron_M)
      y_span     <- if (!is.null(h$domain$top) && !is.null(h$domain$bottom)) h$domain$top - h$domain$bottom else 200
      line_tol   <- max(3.0, y_span * 0.04)
      line_dists <- ifelse(is.na(vals), Inf, abs(h$y - vals))
      hit_idx    <- which.min(line_dists)
      on_line    <- is.finite(line_dists[hit_idx]) && line_dists[hit_idx] <= line_tol

      hist_key(list(
        mode    = "Team",
        pick    = input$hist_pick,
        yr      = as.integer(yr),
        hit_idx = if (on_line) as.integer(hit_idx) else 0L
      ))
    } else {
      metric <- input$hist_metric
      if (is.null(metric) || !nzchar(metric)) {
        hist_key(NULL)
        return()
      }
      h_df <- psm %>% filter(player_id == input$hist_pick)
      if (nrow(h_df) == 0) {
        hist_key(NULL)
        return()
      }
      pid <- h_df$player_id[1]
      avail <- h_df$season
      if (metric %in% c("VORP (History + Aging v4.1)", "BPM (History + Aging v4.1)")) {
        avail <- union(avail, aging$season[aging$player_id == pid])
      } else if (metric %in% c("Cap Hit (% of cap)", "Salary ($M)")) {
        avail <- union(avail, cyv_for(pid)$season_id)
      }
      if (!yr %in% avail) {
        hist_key(NULL)
        return()
      }
      hist_key(list(
        mode      = "Player",
        pick      = input$hist_pick,
        pick_name = h_df$player[1],
        metric    = metric,
        yr        = as.integer(yr)
      ))
    }
  }, ignoreNULL = FALSE)

  output$hist_tooltip <- renderUI({
    k <- hist_key()
    if (is.null(k)) return(NULL)
    yr <- k$yr

    if (identical(k$mode, "Team")) {
      row <- team_cap %>% filter(team == k$pick, season_id == yr, !is.na(payroll_M))
      if (nrow(row) != 1) return(NULL)

      pay_M <- row$payroll_M
      vals  <- c(row$salary_cap_M, row$tax_line_M, row$first_apron_M, row$second_apron_M)
      labs  <- c("Salary Cap", "Luxury Tax", "1st Apron", "2nd Apron")
      st    <- status_for(pay_M * 1e6, yr)
      kind  <- if (isTRUE(row$is_future)) "Committed" else "Actual"

      detail_ui <- if (k$hit_idx > 0L && !is.na(vals[k$hit_idx])) {
        idx     <- k$hit_idx
        d       <- pay_M - vals[idx]
        gap_txt <- if (abs(d) < 0.005) "At threshold"
                   else if (d < 0) sprintf("$%.2fM below line", abs(d))
                   else sprintf("$%.2fM over line", d)
        gap_col <- if (d < 0) "#4CAF50" else if (idx >= 3) "#FF6B6B" else "#F58426"
        tagList(
          tags$div(sprintf("%s (%s): $%.2fM", labs[idx], season_label(yr), vals[idx]),
                   style = "color:#7CC4FA; font-weight:600; margin-top:2px;"),
          tags$div(sprintf("Team vs. %s: %s", labs[idx], gap_txt),
                   style = sprintf("color:%s; font-size:.74rem; font-weight:600;", gap_col))
        )
      } else {
        cap_proximity_ui(pay_M, yr, vals_override = vals)
      }

      return(div(
        class = "plot-tooltip",
        tags$div(sprintf("%s — %s (%s)", team_name(k$pick), season_label(yr), kind), style = "font-weight:700;"),
        tags$div(sprintf("Payroll: $%.2fM (%s)", pay_M, st)),
        detail_ui
      ))
    }

    # Player History + Projections tooltip
    h_df <- psm %>% filter(player_id == k$pick)
    if (nrow(h_df) == 0) return(NULL)
    pid    <- h_df$player_id[1]
    h_row  <- h_df %>% filter(season == yr)
    metric <- k$metric

    if (metric %in% c("VORP (History + Aging v4.1)", "BPM (History + Aging v4.1)")) {
      is_vorp <- startsWith(metric, "VORP")
      ag_row  <- aging %>% filter(player_id == pid, season == yr)

      if (nrow(ag_row) >= 1 && yr >= FIRST_CONTRACT_YEAR) {
        a <- ag_row[1, ]
        val_line <- if (is_vorp) {
          sprintf("Projected VORP: %.2f (80%% band: %.2f to %.2f)", a$proj_vorp, a$vorp_low, a$vorp_high)
        } else {
          sprintf("Projected BPM: %.2f", a$proj_bpm)
        }
        meta_line <- sprintf("Proj. Age: %s  |  %.0f G, %.1f MPG",
                             ifelse(is.na(a$proj_age), "-", as.character(round(a$proj_age))),
                             ifelse(is.na(a$proj_games), 0, a$proj_games),
                             ifelse(is.na(a$proj_mpg), 0, a$proj_mpg))
        return(div(
          class = "plot-tooltip",
          tags$div(sprintf("%s — %s (Aging v4.1)", k$pick_name, season_label(yr)), style = "font-weight:700;"),
          tags$div(val_line, style = "color:#7CC4FA; font-weight:600;"),
          tags$div(meta_line, style = paste0("color:", MUTED, "; font-size:.73rem;"))
        ))
      } else if (nrow(h_row) >= 1) {
        r <- h_row[1, ]
        val_line <- if (is_vorp) sprintf("Actual VORP: %.1f", r$vorp) else sprintf("Actual BPM: %.1f", r$bpm)
        meta_line <- sprintf("%s  |  Age %s  |  %s G, %s MP",
                             coalesce(as.character(r$team), "-"),
                             ifelse(is.na(r$age), "-", as.character(r$age)),
                             ifelse(is.na(r$g), "-", as.character(r$g)),
                             ifelse(is.na(r$mp), "-", format(round(r$mp), big.mark = ",")))
        return(div(
          class = "plot-tooltip",
          tags$div(sprintf("%s — %s (Actual)", k$pick_name, season_label(yr)), style = "font-weight:700;"),
          tags$div(val_line, style = "font-weight:600;"),
          tags$div(meta_line, style = paste0("color:", MUTED, "; font-size:.73rem;"))
        ))
      }
      return(NULL)
    }

    if (metric %in% c("Cap Hit (% of cap)", "Salary ($M)")) {
      f_row <- cyv_for(pid) %>% filter(season_id == yr)
      if (nrow(f_row) >= 1 && yr >= FIRST_CONTRACT_YEAR) {
        f <- f_row[1, ]
        fair_ui <- if (!is.na(f$fair_M)) {
          has_rng <- !is.na(f$fair_lo_pct_cap) && !is.na(f$fair_hi_pct_cap) && !is.na(f$cap_M)
          lo_M    <- if (has_rng) f$fair_lo_pct_cap / 100 * f$cap_M else NA_real_
          hi_M    <- if (has_rng) f$fair_hi_pct_cap / 100 * f$cap_M else NA_real_
          gap_M   <- f$commit_M - f$fair_M
          gap_col <- if (gap_M > 0.05) "#FF6B6B" else if (gap_M < -0.05) "#4CAF50" else MUTED
          gap_lbl <- if (gap_M >= 0) sprintf("Overpay: +$%.2fM", gap_M) else sprintf("Team Surplus: $%.2fM", abs(gap_M))
          tagList(
            tags$div(sprintf("v10 Fair Value: $%.2fM (%.1f%% of cap)", f$fair_M, f$fair_pct_cap),
                     style = "color:#7CC4FA; font-weight:600;"),
            if (has_rng)
              tags$div(sprintf("80%% Range: $%.1fM – $%.1fM (%.1f%% – %.1f%% cap)",
                               lo_M, hi_M, f$fair_lo_pct_cap, f$fair_hi_pct_cap),
                       style = paste0("color:", MUTED, "; font-size:.73rem;")),
            tags$div(gap_lbl, style = sprintf("color:%s; font-size:.74rem; font-weight:600;", gap_col))
          )
        } else {
          tags$div("v10 Fair Value: N/A (CBA-set or <500 min)", style = paste0("color:", MUTED, "; font-size:.73rem;"))
        }
        return(div(
          class = "plot-tooltip",
          tags$div(sprintf("%s — %s (Contract)", k$pick_name, season_label(yr)), style = "font-weight:700;"),
          tags$div(sprintf("Committed: $%.2fM (%.1f%% of cap)", f$commit_M, f$commit_pct_cap), style = "font-weight:600;"),
          fair_ui
        ))
      } else if (nrow(h_row) >= 1) {
        r <- h_row[1, ]
        sal_txt <- if (is.na(r$salary_M)) "-" else sprintf("$%.2fM", r$salary_M)
        cap_txt <- if (is.na(r$cap_pct_points)) "-" else sprintf("%.1f%% of cap", r$cap_pct_points)
        return(div(
          class = "plot-tooltip",
          tags$div(sprintf("%s — %s (Actual)", k$pick_name, season_label(yr)), style = "font-weight:700;"),
          tags$div(sprintf("Salary: %s (%s)", sal_txt, cap_txt), style = "font-weight:600;"),
          tags$div(sprintf("%s  |  Age %s", coalesce(as.character(r$team), "-"),
                           ifelse(is.na(r$age), "-", as.character(r$age))),
                   style = paste0("color:", MUTED, "; font-size:.73rem;"))
        ))
      }
      return(NULL)
    }

    # Win Shares, Usage %, True Shooting %
    if (nrow(h_row) < 1) return(NULL)
    r <- h_row[1, ]
    pm <- c("Win Shares" = "ws", "Usage %" = "usg", "True Shooting %" = "ts")
    val <- r[[pm[[metric]]]]
    val_txt <- if (is.na(val)) {
      "-"
    } else if (metric == "Win Shares") {
      sprintf("%.1f", val)
    } else if (abs(val) <= 1.5) {
      sprintf("%.1f%%", val * 100)
    } else {
      sprintf("%.1f%%", val)
    }
    div(
      class = "plot-tooltip",
      tags$div(sprintf("%s — %s", k$pick_name, season_label(yr)), style = "font-weight:700;"),
      tags$div(sprintf("%s: %s", metric, val_txt), style = "font-weight:600;"),
      tags$div(sprintf("%s  |  Age %s  |  %s G, %s MP",
                       coalesce(as.character(r$team), "-"),
                       ifelse(is.na(r$age), "-", as.character(r$age)),
                       ifelse(is.na(r$g), "-", as.character(r$g)),
                       ifelse(is.na(r$mp), "-", format(round(r$mp), big.mark = ","))),
               style = paste0("color:", MUTED, "; font-size:.73rem;"))
    )
  })

  # ===================== Tab 5: GM Advisor (Python RAG Sidecar) ===================== #
  chat_history <- reactiveVal(list())
  last_usage   <- reactiveVal("")
  health_tick  <- reactiveTimer(30000)

  output$rag_status_badge <- renderUI({
    health_tick()
    h <- rag_health_check()
    if (!is.null(h) && identical(h$status, "ok")) {
      if (!nzchar(last_usage()) && !is.null(h$usage_line)) last_usage(h$usage_line)
      div(style = "background:#0F2E1E; border:1px solid #2E8B57; padding:8px 10px; border-radius:6px; font-size:.78rem;",
          span("● ", style = "color:#4CAF50;"),
          strong("RAG Sidecar Online"),
          div(style = paste0("color:", MUTED, "; margin-top:2px;"),
              sprintf("Model: %s (effort=%s)", h$model, h$effort)))
    } else {
      div(style = "background:#33151B; border:1px solid #C8102E; padding:8px 10px; border-radius:6px; font-size:.78rem;",
          span("● ", style = "color:#FF6B6B;"),
          strong("RAG Sidecar Offline"),
          div(style = paste0("color:", MUTED, "; margin-top:2px;"),
              "Run: uvicorn src.rag.api_server:app --port 8000"))
    }
  })

  output$rag_usage_summary <- renderText({
    u <- last_usage()
    if (nzchar(u)) u else "Session usage will appear after first query."
  })

  send_rag_question <- function(q) {
    q <- trimws(q)
    req(nzchar(q))
    cur <- chat_history()
    cur <- c(cur, list(list(role = "user", text = q)))
    chat_history(cur)

    res <- withProgress(message = "Querying DuckDB & ChromaDB...", value = 0.5, {
      rag_ask(q)
    })

    if (isTRUE(res$ok)) {
      d <- res$data
      if (!is.null(d$usage_line)) last_usage(d$usage_line)
      cur <- c(cur, list(list(
        role = "assistant",
        text = d$answer,
        sql_queries = d$sql_queries,
        retrieved_sources = d$retrieved_sources,
        usage_line = d$usage_line
      )))
    } else {
      cur <- c(cur, list(list(role = "assistant", text = paste0("**Error:** ", res$error))))
    }
    chat_history(cur)
  }

  observeEvent(input$chat_send, {
    q <- input$chat_input
    updateTextInput(session, "chat_input", value = "")
    send_rag_question(q)
  })

  # One-click handoff from Valuation Engine sidebar -> GM Advisor tab
  observeEvent(input$ask_selected_player, {
    r <- prow()
    nav_select("tabs", "GM Advisor")
    q <- sprintf(
      "Evaluate %s's contract for %s, including his 80%% fair-value range, aging trajectory, and any model flags or caveats.",
      r$player, r$team_full_name
    )
    send_rag_question(q)
  })

  # One-click handoff from Trade Insights sidebar -> GM Advisor tab
  observeEvent(input$ask_trade_advisor, {
    req(input$ta, input$tb, input$ta != input$tb)
    pa_names <- cc$player[match(input$pa, cc$player_id)]
    pa_names <- pa_names[!is.na(pa_names)]
    pb_names <- cc$player[match(input$pb, cc$player_id)]
    pb_names <- pb_names[!is.na(pb_names)]
    pa_str <- if (length(pa_names)) paste(pa_names, collapse = ", ") else "no players"
    pb_str <- if (length(pb_names)) paste(pb_names, collapse = ", ") else "no players"
    if (!length(input$pa) && !length(input$pb)) {
      showNotification("Select at least one player in Trade Insights first.", type = "warning")
      return()
    }
    nav_select("tabs", "GM Advisor")
    q <- sprintf(
      "Evaluate a proposed 2026-27 trade where %s (%s) sends %s to %s (%s) for %s. Compare 2026-27 payroll vs luxury tax and aprons, v10 contract value/flags, and 3-year aging outlook for both teams.",
      team_name(input$ta), input$ta, pa_str, team_name(input$tb), input$tb, pb_str
    )
    send_rag_question(q)
  })

  observeEvent(input$qp_selected, {
    r <- prow()
    send_rag_question(sprintf(
      "Evaluate %s's contract for %s, including his 80%% fair-value range, aging trajectory, and any model flags or caveats.",
      r$player, r$team_full_name
    ))
  })
  observeEvent(input$qp_top5, {
    send_rag_question(
      "Which 5 mid-contract players have the highest dollars at stake for overpay in 2026-27+, what active model flags do they carry, and how should a GM interpret those flags alongside any v10 defensive-value caveats?"
    )
  })
  observeEvent(input$qp_teams, {
    send_rag_question(
      "Evaluate a proposed 2026-27 trade where Cleveland sends Evan Mobley to New York for OG Anunoby. Check both teams' before-and-after 2026-27 payrolls against the luxury tax and aprons, explain which 2023 CBA salary-matching and apron rules apply, and summarize the v10 contract value impact."
    )
  })
  observeEvent(input$qp_haliburton, {
    send_rag_question(
      "Should Indiana be worried about Tyrese Haliburton's contract given he missed the 2025-26 season? Show his 2026-27+ committed salary vs. v10 fair value (with 80% range), his v4.1 aging forecast, and how Team 51 handles missed-season players."
    )
  })
  observeEvent(input$qp_deadmoney, {
    send_rag_question(
      "Which teams still carry dead money on waived players in 2026-27 or later, how much total dead money is on each team's books, and how does the 2023 CBA stretch provision spread remaining protected salary after a waiver?"
    )
  })
  observeEvent(input$qp_rules, {
    send_rag_question(
      "How does Team 51's v10 decision engine determine verdicts and 70% leans, and how does v10's 1.5x flat luxury tax estimate differ from the actual progressive tax brackets under the 2023 CBA starting in 2025-26?"
    )
  })

  observeEvent(input$rag_reset_btn, {
    ok <- rag_reset()
    chat_history(list())
    if (!isTRUE(ok)) {
      showNotification(
        "Cleared chat view, but could not reach the RAG sidecar to reset server memory.",
        type = "warning"
      )
    }
  })

  output$chat_history_ui <- renderUI({
    msgs <- chat_history()
    if (length(msgs) == 0) {
      return(div(style = paste0("color:", MUTED, "; padding:20px; text-align:center;"),
                 "Select a quick front-office prompt on the left, click 'Ask GM Advisor' on any player or trade, or type a question below."))
    }
    lapply(msgs, function(m) {
      if (identical(m$role, "user")) {
        div(class = "chat-msg chat-user", strong("GM: "), m$text)
      } else {
        html_body <- HTML(commonmark::markdown_html(as.character(m$text %||% ""), extensions = TRUE))
        sql_list <- m$sql_queries
        doc_list <- m$retrieved_sources
        has_audit <- (!is.null(sql_list) && length(sql_list) > 0) ||
                     (!is.null(doc_list) && length(doc_list) > 0) ||
                     (!is.null(m$usage_line) && nzchar(m$usage_line))

        audit_ui <- if (has_audit) {
          tags$details(
            class = "audit-drawer",
            tags$summary(sprintf(
              "View Audit Trail (%d SQL call(s), %d doc hit(s))",
              length(sql_list %||% list()), length(doc_list %||% list())
            )),
            if (length(sql_list %||% list()) > 0) lapply(sql_list, function(s) {
              div(class = "audit-sql", sprintf("[%s | %s rows]\n%s", s$tool %||% "sql", s$rows %||% 0, s$sql %||% ""))
            }),
            if (length(doc_list %||% list()) > 0) tags$ul(
              style = "margin:6px 0 4px 16px; padding:0;",
              lapply(doc_list, function(doc) {
                tags$li(sprintf("%s (score=%s)", doc$title %||% "Source", doc$score %||% "-"))
              })
            ),
            if (!is.null(m$usage_line) && nzchar(m$usage_line)) div(style = "margin-top:4px;", m$usage_line)
          )
        } else NULL

        div(class = "chat-msg chat-bot", html_body, audit_ui)
      }
    })
  })
}

shinyApp(ui, server)

# fetch_jerseys.R
# Optional one-time helper to rebuild data/jersey_numbers.csv using hoopR.
# Requires extra packages not installed by default in app/setup_r.R:
#   Rscript app/setup_r.R --with-jerseys
# Run once from the project root on a machine with internet:
#   Rscript app/fetch_jerseys.R
#   .\.venv\Scripts\python.exe src/warehouse/load_jerseys.py
#
# Output columns: player, jersey, team (BBRef abbreviation).

for (pkg in c("hoopR", "dplyr", "readr")) {
  if (!requireNamespace(pkg, quietly = TRUE)) {
    stop(sprintf("Missing package '%s'. Run: Rscript app/setup_r.R --with-jerseys", pkg), call. = FALSE)
  }
}

library(hoopR)
library(dplyr)
library(readr)

SEASON <- 2026  # NBA season end year for the roster (2025-26)

# NBA team IDs mapped to the Basketball-Reference abbreviations used in the data.
team_ids <- tibble::tribble(
  ~abbr, ~id,
  "ATL",1610612737,"BOS",1610612738,"BRK",1610612751,"CHO",1610612766,
  "CHI",1610612741,"CLE",1610612739,"DAL",1610612742,"DEN",1610612743,
  "DET",1610612765,"GSW",1610612744,"HOU",1610612745,"IND",1610612754,
  "LAC",1610612746,"LAL",1610612747,"MEM",1610612763,"MIA",1610612748,
  "MIL",1610612749,"MIN",1610612750,"NOP",1610612740,"NYK",1610612752,
  "OKC",1610612760,"ORL",1610612753,"PHI",1610612755,"PHO",1610612756,
  "POR",1610612757,"SAC",1610612758,"SAS",1610612759,"TOR",1610612761,
  "UTA",1610612762,"WAS",1610612764
)

out <- list()
for (i in seq_len(nrow(team_ids))) {
  ab <- team_ids$abbr[i]; id <- team_ids$id[i]
  message("Fetching roster: ", ab)
  r <- tryCatch(
    hoopR::nba_commonteamroster(season = SEASON, team_id = id),
    error = function(e) { message("  failed: ", conditionMessage(e)); NULL }
  )
  if (is.null(r)) next
  tbl <- r[["CommonTeamRoster"]]
  if (is.null(tbl) || !nrow(tbl)) next
  # column names from the NBA endpoint are PLAYER and NUM (jersey)
  out[[ab]] <- tibble(
    player = tbl$PLAYER,
    jersey = tbl$NUM,
    team = ab
  )
  Sys.sleep(0.6)  # be polite to the endpoint
}

if (length(out) == 0) {
  stop(
    "Failed to fetch any team rosters from NBA Stats. Keeping existing data/jersey_numbers.csv untouched.",
    call. = FALSE
  )
}

jerseys <- bind_rows(out)
if (nrow(jerseys) == 0 || length(out) < 25) {
  stop(
    sprintf(
      "Only fetched %d/%d teams (%d rows). Aborting without overwriting data/jersey_numbers.csv.",
      length(out), nrow(team_ids), nrow(jerseys)
    ),
    call. = FALSE
  )
}

dir.create("data", showWarnings = FALSE)
write_csv(jerseys, "data/jersey_numbers.csv")
message(sprintf(
  "Wrote data/jersey_numbers.csv with %d rows across %d/%d teams.",
  nrow(jerseys), length(out), nrow(team_ids)
))
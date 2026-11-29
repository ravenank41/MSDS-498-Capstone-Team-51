# app/setup_r.R — One-time R dependency setup for Team 51 Dashboard
# Installs runtime dependencies for app/app.R by default.
# Pass --with-jerseys to also install optional packages (hoopR, readr) for app/fetch_jerseys.R.
args <- commandArgs(trailingOnly = TRUE)

required_pkgs <- c(
  "shiny", "bslib", "ggplot2", "dplyr", "tibble",
  "htmltools", "DT", "DBI", "duckdb", "httr2", "commonmark"
)
if ("--with-jerseys" %in% args) {
  required_pkgs <- c(required_pkgs, "hoopR", "readr")
}

if (getRversion() < "4.6.0") {
  warning(
    "R >= 4.6.0 is recommended so CRAN provides prebuilt binaries for duckdb >= 2.0.0 ",
    "and httr2/rlang. Current version: ", R.version.string
  )
}

installed <- rownames(installed.packages())
pkgs_to_install <- setdiff(required_pkgs, installed)

# Force-upgrade duckdb if an older < 2.0.0 version is already installed
if ("duckdb" %in% installed && packageVersion("duckdb") < "2.0.0") {
  message("Installed duckdb (", packageVersion("duckdb"), ") is < 2.0.0; scheduling upgrade...")
  pkgs_to_install <- union(pkgs_to_install, "duckdb")
}

if (length(pkgs_to_install) > 0) {
  message("Installing/upgrading R packages: ", paste(pkgs_to_install, collapse = ", "))
  install.packages(
    pkgs_to_install,
    repos = "https://cloud.r-project.org",
    type = if (.Platform$OS.type == "windows") "binary" else getOption("pkgType")
  )
} else {
  message("All required R packages are already installed.")
}

duck_ver <- packageVersion("duckdb")
if (duck_ver < "2.0.0") {
  stop(
    "Installed R duckdb version is ", duck_ver, ", but data/nba_contracts.duckdb requires >= 2.0.0. ",
    "Upgrade to R 4.6.x and re-run app/setup_r.R."
  )
}

message("R environment ready (duckdb ", duck_ver, ").")
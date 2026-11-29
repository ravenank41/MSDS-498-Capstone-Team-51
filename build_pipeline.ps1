# build_pipeline.ps1 — One-Command Fresh Install & Full Pipeline Builder (Windows)
#
# Usage:
#   .\build_pipeline.ps1                      # Fast rebuild using committed data/model_outputs/
#   .\build_pipeline.ps1 -RunNotebook         # Full end-to-end rebuild including v10 modeling notebook
#   .\build_pipeline.ps1 -FetchJerseys        # Also re-scrape data/jersey_numbers.csv via hoopR
#   .\build_pipeline.ps1 -SkipVectorIndex     # Build DuckDB + R env without calling OpenAI embeddings
param(
    [switch]$RunNotebook,
    [switch]$FetchJerseys,
    [switch]$SkipVectorIndex
)

$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot

function Invoke-Checked {
    param(
        [Parameter(Mandatory = $true)][string]$Exe,
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [Parameter(Mandatory = $true)][string]$StepName
    )
    & $Exe @Arguments
    $code = $LASTEXITCODE
    if ($code -ne 0) {
        throw "$StepName failed with exit code $code."
    }
}

function Resolve-Rscript {
    $candidates = @(
        "C:\Program Files\R\R-*\bin\x64\Rscript.exe",
        (Join-Path $env:LOCALAPPDATA "Programs\R\R-*\bin\x64\Rscript.exe")
    )
    $found = Get-ChildItem -Path $candidates -ErrorAction SilentlyContinue |
        Sort-Object {
            if ($_.FullName -match 'R-(\d+)\.(\d+)\.(\d+)') {
                [version]"$($Matches[1]).$($Matches[2]).$($Matches[3])"
            } else {
                [version]"0.0.0"
            }
        } |
        Select-Object -Last 1
    if ($found) { return $found.FullName }

    $cmd = Get-Command Rscript -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    throw "Rscript.exe not found under 'C:\Program Files\R\', '$env:LOCALAPPDATA\Programs\R\', or PATH. Install R 4.6+ from CRAN."
}

# Warn early if the demo is still running and holding a lock on DuckDB
foreach ($port in @(8000, 3838)) {
    $inUse = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue
    if ($inUse) {
        $pids = ($inUse.OwningProcess | Sort-Object -Unique) -join ", "
        throw "Port $port is active (PID: $pids). Stop the running RAG sidecar / Shiny app before rebuilding DuckDB."
    }
}

$PyExe = Join-Path $PSScriptRoot ".venv\Scripts\python.exe"
$Rscript = Resolve-Rscript
Write-Host "Using Rscript: $Rscript" -ForegroundColor DarkGray

# 1. Create .venv if missing (prefer Python 3.11 for prebuilt wheel compatibility)
if (-not (Test-Path $PyExe)) {
    Write-Host "`n[1/6] Creating Python virtual environment (.venv)..." -ForegroundColor Cyan
    $pyLauncher = Get-Command py -ErrorAction SilentlyContinue
    if ($pyLauncher) {
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        & py -3.11 --version 2>$null
        $has311 = ($LASTEXITCODE -eq 0)
        $ErrorActionPreference = $prevEap
        if ($has311) {
            Invoke-Checked -Exe "py" -Arguments @("-3.11", "-m", "venv", ".venv") -StepName "Create .venv (Python 3.11)"
        } else {
            Invoke-Checked -Exe "py" -Arguments @("-3", "-m", "venv", ".venv") -StepName "Create .venv (Python 3)"
        }
    } elseif (Get-Command python -ErrorAction SilentlyContinue) {
        Invoke-Checked -Exe "python" -Arguments @("-m", "venv", ".venv") -StepName "Create .venv"
    } else {
        throw "Python 3.11+ not found. Install Python 3.11 from python.org and re-run build_pipeline.ps1."
    }
} else {
    Write-Host "`n[1/6] Existing .venv found." -ForegroundColor DarkGray
}

# 2. Install Python dependencies
Write-Host "`n[2/6] Installing Python dependencies from requirements.txt..." -ForegroundColor Cyan
Invoke-Checked -Exe $PyExe -Arguments @("-m", "pip", "install", "-r", "requirements.txt") -StepName "pip install"

# 3. Optional: execute v10 modeling notebook
if ($RunNotebook) {
    Write-Host "`n[3/6] Executing Team51_Connected_Pipeline_v10.ipynb (headless, Section 9 skipped)..." -ForegroundColor Cyan
    Invoke-Checked -Exe $PyExe -Arguments @(
        "-m", "jupyter", "nbconvert", "--to", "notebook", "--execute",
        "--ExecutePreprocessor.timeout=-1",
        "src\models\Team51_Connected_Pipeline_v10.ipynb",
        "--output-dir", $env:TEMP
    ) -StepName "v10 modeling notebook"
} else {
    Write-Host "`n[3/6] Skipping modeling notebook (using committed data\model_outputs\; pass -RunNotebook to retrain)." -ForegroundColor DarkGray
}

# 4. Build DuckDB Star Schema warehouse
Write-Host "`n[4/6] Building DuckDB Star Schema warehouse..." -ForegroundColor Cyan
Invoke-Checked -Exe $PyExe -Arguments @("src\warehouse\build_star_schema.py") -StepName "build_star_schema.py"

# 5. Setup R packages & load jersey numbers
Write-Host "`n[5/6] Setting up R packages and loading jersey numbers..." -ForegroundColor Cyan
if ($FetchJerseys) {
    Invoke-Checked -Exe $Rscript -Arguments @("app\setup_r.R", "--with-jerseys") -StepName "setup_r.R --with-jerseys"
    Invoke-Checked -Exe $Rscript -Arguments @("app\fetch_jerseys.R") -StepName "fetch_jerseys.R"
} else {
    Invoke-Checked -Exe $Rscript -Arguments @("app\setup_r.R") -StepName "setup_r.R"
}

if (Test-Path "data\jersey_numbers.csv") {
    Invoke-Checked -Exe $PyExe -Arguments @("src\warehouse\load_jerseys.py") -StepName "load_jerseys.py"
} else {
    Write-Host "    data\jersey_numbers.csv not found; skipping jersey load (pass -FetchJerseys to scrape)." -ForegroundColor Yellow
}

# 6. Build ChromaDB vector index
if ($SkipVectorIndex) {
    Write-Host "`n[6/6] Skipping ChromaDB vector index (-SkipVectorIndex passed)." -ForegroundColor DarkGray
} else {
    Write-Host "`n[6/6] Building ChromaDB vector index (OpenAI embeddings)..." -ForegroundColor Cyan
    $EnvFile = Join-Path $PSScriptRoot ".env"
    if (-not (Test-Path $EnvFile)) {
        if (Test-Path (Join-Path $PSScriptRoot ".env.example")) {
            Copy-Item ".env.example" ".env"
        }
        throw ".env was missing (created from .env.example). Add your OPENAI_API_KEY to .env, then re-run: .\.venv\Scripts\python.exe src\rag\build_vector_index.py"
    }
    $envText = Get-Content $EnvFile -Raw
    if ($envText -match "sk-your-openai-api-key-here" -or $envText -notmatch "(?m)^\s*OPENAI_API_KEY\s*=\s*\S+") {
        throw "OPENAI_API_KEY in .env is missing or still set to the placeholder value. Update .env and re-run build_vector_index.py."
    }
    Invoke-Checked -Exe $PyExe -Arguments @("src\rag\build_vector_index.py") -StepName "build_vector_index.py"
}

Write-Host "`nPipeline build complete! Launch the app with: .\run_demo.ps1" -ForegroundColor Green
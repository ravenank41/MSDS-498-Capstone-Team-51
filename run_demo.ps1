# run_demo.ps1 — Team 51 One-Command Demo Launcher (Python .venv Sidecar + R Shiny)
$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot

$PyExe    = Join-Path $PSScriptRoot ".venv\Scripts\python.exe"
$EnvFile  = Join-Path $PSScriptRoot ".env"
$DbFile   = Join-Path $PSScriptRoot "data\nba_contracts.duckdb"
$ChromaDir = Join-Path $PSScriptRoot "data\chroma_db"
$ApiUrl   = "http://127.0.0.1:8000/health"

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

# Preflight checks
if (-not (Test-Path $PyExe)) {
    throw "Python venv not found at '$PyExe'. Run .\build_pipeline.ps1 first."
}
if (-not (Test-Path $EnvFile)) {
    throw ".env not found. Run 'Copy-Item .env.example .env' and add your OPENAI_API_KEY."
}
$envText = Get-Content $EnvFile -Raw
if ($envText -match "sk-your-openai-api-key-here" -or $envText -notmatch "(?m)^\s*OPENAI_API_KEY\s*=\s*\S+") {
    throw "OPENAI_API_KEY in .env is missing or still set to the placeholder value."
}
if (-not (Test-Path $DbFile)) {
    throw "DuckDB warehouse not found at '$DbFile'. Run .\build_pipeline.ps1 (or src\warehouse\build_star_schema.py) first."
}
if (-not (Test-Path $ChromaDir)) {
    throw "ChromaDB index not found at '$ChromaDir'. Run .\build_pipeline.ps1 (or src\rag\build_vector_index.py) first."
}

$portInUse = Get-NetTCPConnection -LocalPort 8000 -State Listen -ErrorAction SilentlyContinue
if ($portInUse) {
    $pids = ($portInUse.OwningProcess | Sort-Object -Unique) -join ", "
    throw "Port 8000 is already in use (PID: $pids). Stop the existing process before running run_demo.ps1."
}

$shinyPortInUse = Get-NetTCPConnection -LocalPort 3838 -State Listen -ErrorAction SilentlyContinue
if ($shinyPortInUse) {
    $pids = ($shinyPortInUse.OwningProcess | Sort-Object -Unique) -join ", "
    throw "Port 3838 is already in use (PID: $pids). Stop the existing process before running run_demo.ps1."
}

$Rscript = Resolve-Rscript
Write-Host "Using Rscript: $Rscript" -ForegroundColor DarkGray
Write-Host "1/2 Starting Team 51 RAG Sidecar (uvicorn on 127.0.0.1:8000)..." -ForegroundColor Cyan

$apiProc = Start-Process -FilePath $PyExe `
    -ArgumentList "-m", "uvicorn", "src.rag.api_server:app", "--host", "127.0.0.1", "--port", "8000" `
    -PassThru -NoNewWindow

try {
    $ready = $false
    for ($i = 0; $i -lt 30; $i++) {
        if ($apiProc.HasExited) {
            throw "RAG Sidecar exited unexpectedly (exit code $($apiProc.ExitCode)). Check console output above."
        }
        Start-Sleep -Seconds 1
        try {
            $resp = Invoke-RestMethod -Uri $ApiUrl -TimeoutSec 2
            if ($resp.status -eq "ok") {
                Write-Host "    RAG Sidecar online: $($resp.model) (effort=$($resp.effort), cap=`$$($resp.max_session_cost_usd))" -ForegroundColor Green
                $ready = $true
                break
            }
        } catch {}
    }
    if (-not $ready) {
        throw "RAG Sidecar did not respond at $ApiUrl within 30 seconds."
    }

    Write-Host "2/2 Launching R Shiny Dashboard on http://127.0.0.1:3838 (Ctrl+C to stop both)..." -ForegroundColor Cyan
    & $Rscript --vanilla -e "shiny::runApp('app/app.R', host = '127.0.0.1', port = 3838, launch.browser = TRUE)"
}
finally {
    if ($apiProc -and -not $apiProc.HasExited) {
        Write-Host "`nStopping RAG Sidecar (PID $($apiProc.Id))..." -ForegroundColor Yellow
        Stop-Process -Id $apiProc.Id -Force
    }
}
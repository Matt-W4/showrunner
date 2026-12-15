<#
.SYNOPSIS
  One-command launcher for the Showrunner Godot demo (for recording).

.DESCRIPTION
  1. Starts the Showrunner server on 127.0.0.1:8000 if it is not already running.
  2. Pre-loads the Ollama model so the first turn has no cold-start delay.
  3. Opens the Godot demo window.

  Then start your screen recorder and press SPACE in the demo window
  (or pass -AutoPlay to start the scripted conversation automatically after 2 s).

.EXAMPLE
  .\demo\run_demo.ps1
.EXAMPLE
  .\demo\run_demo.ps1 -Model qwen2.5-coder:7b -AutoPlay
#>
param(
    [string]$Model = "llama3.1:8b",
    [string]$Godot = "$env:USERPROFILE\OneDrive\Desktop\Desktop_Executables\Godot_v4.7.1-stable_win64.exe",
    [switch]$AutoPlay
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot

if (-not (Test-Path $Godot)) {
    throw "Godot not found at '$Godot'. Pass -Godot <path to Godot 4.5+ exe>."
}

function Test-Showrunner {
    try { Invoke-RestMethod -Uri "http://127.0.0.1:8000/health" -TimeoutSec 3 | Out-Null; return $true } catch { return $false }
}

if (-not (Test-Showrunner)) {
    Write-Host "Starting Showrunner server (model: $Model)..."
    $env:DEFAULT_MODEL = $Model
    Start-Process -FilePath "python" -ArgumentList "-m", "uvicorn", "director.main:app", "--host", "127.0.0.1", "--port", "8000" `
        -WorkingDirectory $root -WindowStyle Minimized
    for ($i = 0; $i -lt 40 -and -not (Test-Showrunner); $i++) { Start-Sleep -Milliseconds 500 }
    if (-not (Test-Showrunner)) { throw "Showrunner did not start on port 8000." }
} else {
    Write-Host "Showrunner already running."
}

Write-Host "Warming up $Model in Ollama (first load can take ~1 minute)..."
$warm = @{ model = $Model; prompt = "hi"; stream = $false; keep_alive = "30m"; options = @{ num_predict = 1 } } | ConvertTo-Json
Invoke-RestMethod -Uri "http://127.0.0.1:11434/api/generate" -Method Post -Body $warm -ContentType "application/json" -TimeoutSec 300 | Out-Null

$godotArgs = @("--path", (Join-Path $PSScriptRoot "godot"))
if ($AutoPlay) { $godotArgs += @("--", "--autoplay") }
Start-Process -FilePath $Godot -ArgumentList $godotArgs

Write-Host ""
Write-Host "Demo window is open. To record:"
Write-Host "  * Click the demo window, press Win+Alt+R (Xbox Game Bar) to start/stop recording,"
Write-Host "    or Win+Shift+R (Snipping Tool) to record just a region."
Write-Host "  * Press SPACE in the demo to play the scripted conversation. R resets NPC memory."

<#
.SYNOPSIS
  Gemini Forge Windows Installer (Phase 1: gbatch + WinRT OCR + swarmctl + Web Dashboard).
.DESCRIPTION
  Usage:
    .\scripts\install.ps1                  # Install gbatch + gbatch-vision.ps1 + swarm-orchestrator
    .\scripts\install.ps1 -WithDaemon      # Also register & start a logon Scheduled Task for Dashboard (127.0.0.1:56432)
    .\scripts\install.ps1 -GbatchOnly      # Install only gbatch + gbatch-vision.ps1 (single-window lightweight mode)
#>
param(
  [switch]$WithDaemon,
  [switch]$GbatchOnly
)

$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$RepoDir = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$Prefix = Join-Path $env:LOCALAPPDATA "gemini-forge"
$BinDir = Join-Path $Prefix "bin"
$LibDir = Join-Path $Prefix "lib"
$GbatchLibDir = Join-Path $LibDir "gbatch"
$SwarmLibDir = Join-Path $LibDir "swarm_mcp"

Write-Host "============================================================"
Write-Host "  Gemini Forge Windows Installer (Phase 1)"
Write-Host "  Install Dir : $Prefix"
Write-Host "  Repo Dir    : $RepoDir"
Write-Host "============================================================"

# Check Python 3
$pyCmd = Get-Command py -ErrorAction SilentlyContinue
$pythonCmd = Get-Command python -ErrorAction SilentlyContinue
if (-not $pyCmd -and -not $pythonCmd) {
  Write-Error "Python 3.10+ not found in PATH. Install via: winget install Python.Python.3.12"
  exit 1
}

New-Item -ItemType Directory -Force -Path $BinDir, $GbatchLibDir | Out-Null

# [1/4] Install gbatch + gbatch.cmd + gbatch-vision.ps1
Write-Host "[1/4] Installing gbatch -> $BinDir"
Copy-Item -Force (Join-Path $RepoDir "bin\gbatch") (Join-Path $BinDir "gbatch")
Copy-Item -Force (Join-Path $RepoDir "bin\gbatch.cmd") (Join-Path $BinDir "gbatch.cmd")
Copy-Item -Force (Join-Path $RepoDir "bin\gbatch-vision.ps1") (Join-Path $BinDir "gbatch-vision.ps1")
Copy-Item -Force (Join-Path $RepoDir "tests\test_gbatch.py") (Join-Path $GbatchLibDir "test_gbatch.py")

# Ensure BinDir is in User PATH (idempotent)
$userPath = [Environment]::GetEnvironmentVariable("Path", "User")
if (-not $userPath) { $userPath = "" }
$pathEntries = @($userPath -split ";" | Where-Object { $_ -and $_.Trim() -ne "" })
$alreadyInPath = $false
foreach ($entry in $pathEntries) {
  if ($entry.TrimEnd("\") -ieq $BinDir.TrimEnd("\")) {
    $alreadyInPath = $true
    break
  }
}
if (-not $alreadyInPath) {
  $newPath = ($pathEntries + $BinDir) -join ";"
  [Environment]::SetEnvironmentVariable("Path", $newPath, "User")
  $env:Path = "$BinDir;$env:Path"
  Write-Host "      Added $BinDir to User PATH (restart terminals to pick up)."
}

if ($GbatchOnly) {
  Write-Host ""
  Write-Host "[OK] -GbatchOnly install complete. Verify with: python tests\test_gbatch.py"
  exit 0
}

# [2/4] Check Node.js >= 18
$nodeCmd = Get-Command node -ErrorAction SilentlyContinue
if (-not $nodeCmd) {
  Write-Error "Node.js >= 18 not found in PATH. Install via: winget install OpenJS.NodeJS.LTS"
  exit 1
}
$NodeExe = $nodeCmd.Source

# [3/4] Install swarm-orchestrator
Write-Host "[2/4] Installing swarm-orchestrator -> $SwarmLibDir"
if (Test-Path $SwarmLibDir) {
  # Remove old src/test while preserving node_modules if present to speed up re-installs
  Get-ChildItem -Path $SwarmLibDir -Force | Where-Object { $_.Name -ne "node_modules" } | Remove-Item -Recurse -Force
} else {
  New-Item -ItemType Directory -Force -Path $SwarmLibDir | Out-Null
}

$srcSwarm = Join-Path $RepoDir "packages\swarm-orchestrator"
Get-ChildItem -Path $srcSwarm -Force | Where-Object {
  $_.Name -notin @("node_modules", ".git") -and $_.Name -notlike "*.bak.*"
} | ForEach-Object {
  Copy-Item -Recurse -Force $_.FullName (Join-Path $SwarmLibDir $_.Name)
}

Write-Host "[3/4] Installing Node dependencies (--ignore-scripts)..."
Push-Location $SwarmLibDir
try {
  $npmCmd = Get-Command npm.cmd -ErrorAction SilentlyContinue
  if (-not $npmCmd) { $npmCmd = Get-Command npm -ErrorAction Stop }
  & $npmCmd.Source ci --ignore-scripts --silent 2>$null
  if ($LASTEXITCODE -ne 0) {
    & $npmCmd.Source install --ignore-scripts --silent
  }
} finally {
  Pop-Location
}

# Create swarmctl.cmd and swarm-dashboard.cmd wrappers
$swarmctlCmd = "@echo off`r`n`"$NodeExe`" `"$SwarmLibDir\src\swarmctl.js`" %*`r`n"
$dashboardCmd = "@echo off`r`n`"$NodeExe`" `"$SwarmLibDir\src\index.js`" dashboard %*`r`n"
[System.IO.File]::WriteAllText((Join-Path $BinDir "swarmctl.cmd"), $swarmctlCmd, [System.Text.Encoding]::ASCII)
[System.IO.File]::WriteAllText((Join-Path $BinDir "swarm-dashboard.cmd"), $dashboardCmd, [System.Text.Encoding]::ASCII)

# [4/4] Optional background daemon via Windows Scheduled Task
if ($WithDaemon) {
  Write-Host "[4/4] Registering Scheduled Task 'GeminiForgeDashboard' (http://127.0.0.1:56432)..."
  $taskName = "GeminiForgeDashboard"
  $swarmHome = Join-Path $env:USERPROFILE ".swarm-mcp"
  New-Item -ItemType Directory -Force -Path $swarmHome | Out-Null

  $vbsPath = Join-Path $Prefix "start-dashboard-hidden.vbs"
  $vbsContent = "Set WshShell = CreateObject(""WScript.Shell"")`r`nWshShell.Run """"""$NodeExe"""" """"$SwarmLibDir\src\index.js"""" dashboard --no-open"", 0, False`r`n"
  [System.IO.File]::WriteAllText($vbsPath, $vbsContent, [System.Text.Encoding]::ASCII)

  $action = New-ScheduledTaskAction -Execute "wscript.exe" -Argument "`"$vbsPath`""
  $trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
  $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Days 365)
  Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings -Force | Out-Null
  Start-ScheduledTask -TaskName $taskName
  Write-Host "      Scheduled Task '$taskName' started."
} else {
  Write-Host "[4/4] Skipped daemon registration (pass -WithDaemon to auto-start Dashboard at logon)."
}

Write-Host ""
Write-Host "============================================================"
Write-Host "  [OK] Windows Phase 1 installation complete!"
Write-Host "  Next steps:"
Write-Host "  1) Open a NEW terminal and run: .\scripts\doctor.ps1"
Write-Host "  2) Start Dashboard manually if not using -WithDaemon: swarm-dashboard"
Write-Host "  3) Upload skill\gemini-engineering.zip in Gemini Desktop App -> Skills"
Write-Host "  4) For Phase 2 (Windows UIA Bridge), run: .\windows\probe-gemini-uia.ps1"
Write-Host "============================================================"

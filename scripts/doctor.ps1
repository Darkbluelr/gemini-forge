<#
.SYNOPSIS
  Gemini Forge Windows Environment Doctor (Phase 1 & Phase 2 readiness check).
#>
$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$ok = 0
$warn = 0
$fail = 0

function Check-Pass([string]$msg) { $script:ok++; Write-Host "  [OK]   $msg" -ForegroundColor Green }
function Check-Warn([string]$msg) { $script:warn++; Write-Host "  [WARN] $msg" -ForegroundColor Yellow }
function Check-Fail([string]$msg) { $script:fail++; Write-Host "  [FAIL] $msg" -ForegroundColor Red }

function Test-LocalHttpHealth([int]$Port, [string]$Path) {
  $ub = New-Object System.UriBuilder
  $ub.Scheme = "http"
  $ub.Host = "127.0.0.1"
  $ub.Port = $Port
  $ub.Path = $Path
  $resp = Invoke-WebRequest -Uri $ub.Uri.AbsoluteUri -TimeoutSec 2 -UseBasicParsing -ErrorAction Stop
  return $resp.StatusCode
}

Write-Host "============================================================"
Write-Host "  Gemini Forge Doctor (Windows)"
Write-Host "============================================================"

Write-Host "`n[1] Runtime & CLI Dependencies"
$py = Get-Command python -ErrorAction SilentlyContinue
if (-not $py) { $py = Get-Command py -ErrorAction SilentlyContinue }
if ($py) {
  $pyVer = (& $py.Source --version 2>&1) -join " "
  Check-Pass "Python: $pyVer ($($py.Source))"
} else {
  Check-Fail "Python 3.10+ missing (winget install Python.Python.3.12)"
}

$node = Get-Command node -ErrorAction SilentlyContinue
if ($node) {
  $nodeVer = (& $node.Source --version 2>&1) -join " "
  Check-Pass "Node.js: $nodeVer ($($node.Source))"
} else {
  Check-Fail "Node.js >= 18 missing (winget install OpenJS.NodeJS.LTS)"
}

$rg = Get-Command rg -ErrorAction SilentlyContinue
if ($rg) {
  Check-Pass "ripgrep (rg): $($rg.Source)"
} else {
  Check-Warn "ripgrep (rg) missing — gbatch refs will use slower pure-Python fallback (winget install BurntSushi.ripgrep.MSVC)"
}

$sg = Get-Command ast-grep -ErrorAction SilentlyContinue
if ($sg) {
  Check-Pass "ast-grep: $($sg.Source)"
} else {
  Check-Warn "ast-grep missing — gbatch sym/outline disabled until installed (npm i -g @ast-grep/cli or winget install ast-grep.ast-grep)"
}

Write-Host "`n[2] Installed Gemini Forge Binaries"
$binDir = Join-Path $env:LOCALAPPDATA "gemini-forge\bin"
foreach ($name in @("gbatch.cmd", "gbatch-vision.ps1", "swarmctl.cmd", "swarm-dashboard.cmd")) {
  $full = Join-Path $binDir $name
  if (Test-Path $full) {
    Check-Pass "$name -> $full"
  } else {
    Check-Warn "$name not installed in $binDir (run .\scripts\install.ps1)"
  }
}

$gbatchInPath = Get-Command gbatch -ErrorAction SilentlyContinue
if ($gbatchInPath) {
  Check-Pass "gbatch is reachable in PATH: $($gbatchInPath.Source)"
} else {
  Check-Warn "gbatch not yet in current session PATH (open a new terminal after install.ps1)"
}

Write-Host "`n[3] Local Services"
try {
  $code = Test-LocalHttpHealth -Port 56432 -Path "/api/health"
  if ($code -eq 200) {
    Check-Pass "Swarm Dashboard online: 127.0.0.1:56432"
  } else {
    Check-Warn "Swarm Dashboard returned HTTP $code"
  }
} catch {
  Check-Warn "Swarm Dashboard offline (run 'swarm-dashboard' or '.\scripts\install.ps1 -WithDaemon')"
}

try {
  $code = Test-LocalHttpHealth -Port 56433 -Path "/health"
  if ($code -eq 200) {
    Check-Pass "Local UIA/AX Bridge online: 127.0.0.1:56433"
  }
} catch {
  Check-Warn "Local UIA Bridge (127.0.0.1:56433) offline — expected in Phase 1; needed only for Phase 2 autonomous scheduling"
}

Write-Host "`n[4] Google Core Endpoints TLS Handshake Check"
$hosts = @(
  "generativelanguage.googleapis.com",
  "push.clients6.google.com",
  "accounts.google.com"
)
foreach ($h in $hosts) {
  $client = $null
  $ssl = $null
  try {
    $client = New-Object System.Net.Sockets.TcpClient
    $ar = $client.BeginConnect($h, 443, $null, $null)
    if (-not $ar.AsyncWaitHandle.WaitOne(4000, $false)) {
      throw "TCP connect timed out (4s)"
    }
    $client.EndConnect($ar)
    $ssl = New-Object System.Net.Security.SslStream($client.GetStream(), $false)
    $ssl.AuthenticateAsClient($h)
    Check-Pass "${h}:443 TLS OK ($($ssl.SslProtocol))"
  } catch {
    Check-Warn "${h}:443 -> $($_.Exception.Message)"
  } finally {
    if ($ssl) { $ssl.Dispose() }
    if ($client) { $client.Dispose() }
  }
}

Write-Host "`n============================================================"
Write-Host "  Summary: $ok OK | $warn WARN | $fail FAIL"
Write-Host "============================================================"
if ($fail -gt 0) { exit 1 } else { exit 0 }

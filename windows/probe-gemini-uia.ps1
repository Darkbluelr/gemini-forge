<#
.SYNOPSIS
  Probes the running Windows Gemini Desktop App via Windows UI Automation (UIA) and collects:
    1) Matching processes (PID, executable path, main window title, window class)
    2) UIA control tree (Name, AutomationId, ControlType, ClassName, Patterns, BoundingRect)
    3) Candidate diagnostic log directories
.DESCRIPTION
  Run while Windows Gemini Desktop App is open (ideally in Tasks mode with sidebar visible and
  at least one chat open). Outputs a structured JSON report to windows\uia-probe-report.json
  for Phase-2 GeminiUIABridge development.
#>
param(
  [string]$ProcessFilter = "gemini",
  [int]$MaxDepth = 8,
  [int]$MaxNodes = 1200,
  [string]$OutFile = ""
)

$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes

$RepoDir = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
if (-not $OutFile) {
  $OutFile = Join-Path $RepoDir "windows\uia-probe-report.json"
}

Write-Host "============================================================"
Write-Host "  Gemini Desktop App (Windows) UIA Probe"
Write-Host "  Filter: *$ProcessFilter* | MaxDepth: $MaxDepth | MaxNodes: $MaxNodes"
Write-Host "============================================================"

# 1. Discover processes
$allProcs = Get-Process | Where-Object {
  ($_.ProcessName -like "*$ProcessFilter*") -or ($_.MainWindowTitle -like "*Gemini*")
}

$procSummaries = @()
foreach ($p in $allProcs) {
  $exePath = $null
  try { $exePath = $p.Path } catch {}
  $procSummaries += [ordered]@{
    pid             = $p.Id
    process_name    = $p.ProcessName
    main_window_hwnd = [int64]$p.MainWindowHandle
    main_window_title = $p.MainWindowTitle
    exe_path        = $exePath
  }
}

Write-Host "`n[1] Matched Processes ($($procSummaries.Count)):"
foreach ($ps in $procSummaries) {
  Write-Host ("  PID={0} Name={1} HWND={2} Title='{3}' Path={4}" -f $ps.pid, $ps.process_name, $ps.main_window_hwnd, $ps.main_window_title, $ps.exe_path)
}

# 2. Dump UIA tree for each top-level window matching the processes
$root = [System.Windows.Automation.AutomationElement]::RootElement
$walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
$targetPids = @($procSummaries | Where-Object { $_.main_window_hwnd -ne 0 } | ForEach-Object { $_.pid } | Select-Object -Unique)

$windowsReport = @()
$nodeCounter = 0

function Convert-Element {
  param(
    [System.Windows.Automation.AutomationElement]$El,
    [int]$Depth
  )
  if ($null -eq $El -or $script:nodeCounter -ge $MaxNodes) { return $null }
  $script:nodeCounter++

  $c = $El.Current
  $patterns = @()
  try {
    foreach ($pat in $El.GetSupportedPatterns()) {
      $patterns += $pat.ProgrammaticName
    }
  } catch {}

  $rect = $null
  try {
    $r = $c.BoundingRectangle
    if (-not $r.IsEmpty -and -not [double]::IsInfinity($r.X)) {
      $rect = [ordered]@{
        x = [int][Math]::Round($r.X)
        y = [int][Math]::Round($r.Y)
        w = [int][Math]::Round($r.Width)
        h = [int][Math]::Round($r.Height)
      }
    }
  } catch {}

  $children = @()
  if ($Depth -lt $MaxDepth -and $script:nodeCounter -lt $MaxNodes) {
    try {
      $child = $walker.GetFirstChild($El)
      while ($null -ne $child -and $script:nodeCounter -lt $MaxNodes) {
        $converted = Convert-Element -El $child -Depth ($Depth + 1)
        if ($null -ne $converted) { $children += $converted }
        $child = $walker.GetNextSibling($child)
      }
    } catch {}
  }

  $nameStr = ""
  try { $nameStr = if ($c.Name) { $c.Name.Substring(0, [Math]::Min(160, $c.Name.Length)) } else { "" } } catch {}

  return [ordered]@{
    control_type  = $c.ControlType.ProgrammaticName
    name          = $nameStr
    automation_id = $c.AutomationId
    class_name    = $c.ClassName
    framework_id  = $c.FrameworkId
    is_enabled    = $c.IsEnabled
    is_offscreen  = $c.IsOffscreen
    patterns      = $patterns
    rect          = $rect
    children      = $children
  }
}

Write-Host "`n[2] Scanning UIA Top-Level Windows..."
$winCond = [System.Windows.Automation.Condition]::TrueCondition
$topWins = $root.FindAll([System.Windows.Automation.TreeScope]::Children, $winCond)

for ($i = 0; $i -lt $topWins.Count; $i++) {
  $w = $topWins[$i]
  try {
    $wpid = $w.Current.ProcessId
    $wname = $w.Current.Name
    if (($targetPids -contains $wpid) -or ($wname -like "*Gemini*")) {
      Write-Host ("  Inspecting Window PID={0} Framework={1} Class={2} Title='{3}'" -f $wpid, $w.Current.FrameworkId, $w.Current.ClassName, $wname)
      $script:nodeCounter = 0
      $tree = Convert-Element -El $w -Depth 0
      $windowsReport += [ordered]@{
        pid           = $wpid
        title         = $wname
        class_name    = $w.Current.ClassName
        framework_id  = $w.Current.FrameworkId
        nodes_captured = $script:nodeCounter
        truncated     = ($script:nodeCounter -ge $MaxNodes)
        tree          = $tree
      }
    }
  } catch {}
}

# 3. Probe candidate log directories
Write-Host "`n[3] Probing Candidate Diagnostic Log Directories..."
$logCandidates = @(
  (Join-Path $env:LOCALAPPDATA "Google\Gemini"),
  (Join-Path $env:LOCALAPPDATA "Gemini"),
  (Join-Path $env:LOCALAPPDATA "Google\GeminiDesktop"),
  (Join-Path $env:APPDATA "Google\Gemini"),
  (Join-Path $env:APPDATA "Gemini"),
  (Join-Path $env:LOCALAPPDATA "Packages")
)

$foundLogs = @()
foreach ($base in $logCandidates) {
  if (-not (Test-Path $base)) { continue }
  if ($base -eq (Join-Path $env:LOCALAPPDATA "Packages")) {
    Get-ChildItem -Path $base -Directory -Filter "*Gemini*" -ErrorAction SilentlyContinue | ForEach-Object {
      $foundLogs += [ordered]@{ path = $_.FullName; kind = "msix_package_dir" }
    }
    continue
  }
  $logFiles = @(Get-ChildItem -Path $base -Recurse -Filter "*.log" -ErrorAction SilentlyContinue | Select-Object -First 10)
  $foundLogs += [ordered]@{
    path        = $base
    kind        = "appdata_dir"
    sample_logs = @($logFiles | ForEach-Object { $_.FullName })
  }
}

foreach ($fl in $foundLogs) {
  Write-Host "  Found ($($fl.kind)): $($fl.path)"
}

$report = [ordered]@{
  probed_at    = (Get-Date).ToString("o")
  os_version   = [System.Environment]::OSVersion.VersionString
  processes    = $procSummaries
  windows      = $windowsReport
  log_dirs     = $foundLogs
}

$outDir = Split-Path -Parent $OutFile
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
$report | ConvertTo-Json -Depth 14 | Set-Content -Path $OutFile -Encoding UTF8

Write-Host "`n[OK] UIA probe report written to: $OutFile"
Write-Host "     Hand this report + windows\BRIDGE-CONTRACT.md to your Windows AI for Phase 2."

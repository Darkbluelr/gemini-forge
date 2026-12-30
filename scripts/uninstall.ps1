<#
.SYNOPSIS
  Gemini Forge Windows Uninstaller (removes installed CLI, Dashboard task, and PATH entry; never touches project repos).
#>
$ErrorActionPreference = "Continue"

$Prefix = Join-Path $env:LOCALAPPDATA "gemini-forge"
$BinDir = Join-Path $Prefix "bin"
$TaskName = "GeminiForgeDashboard"

Write-Host "Uninstalling Gemini Forge from $Prefix ..."

$task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($task) {
  Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
  Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
  Write-Host "  Removed Scheduled Task: $TaskName"
}

if (Test-Path $Prefix) {
  Remove-Item -Recurse -Force $Prefix
  Write-Host "  Removed directory: $Prefix"
}

$userPath = [Environment]::GetEnvironmentVariable("Path", "User")
if ($userPath) {
  $filtered = @($userPath -split ";" | Where-Object { $_ -and ($_.TrimEnd("\") -ine $BinDir.TrimEnd("\")) })
  [Environment]::SetEnvironmentVariable("Path", ($filtered -join ";"), "User")
  Write-Host "  Cleaned User PATH entry: $BinDir"
}

Write-Host "[OK] Gemini Forge uninstalled cleanly."

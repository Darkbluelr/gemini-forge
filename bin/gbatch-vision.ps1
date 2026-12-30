<#
.SYNOPSIS
  Offline local image diagnostics + Windows WinRT OCR engine for `gbatch image` on Windows.
.DESCRIPTION
  Emits the exact same JSON array schema as macOS `gbatch-vision.swift`:
    width, height, file_bytes, theme, avg_luma, luma_std, edge_ratio,
    blank_screen, blank_reason, dominant_colors, quadrant_luma,
    ocr_count, ocr_truncated, ocr_lines, elapsed_ms.
  Uses System.Drawing for pixel diagnostics and Windows.Media.Ocr (built-in Windows 10/11)
  for offline OCR when available (gracefully returns empty ocr_lines if WinRT OCR is unavailable).
#>
param(
  [Parameter(ValueFromRemainingArguments = $true)]
  [string[]]$RawArgs
)

$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$noOcr = $false
$fast = $false
$maxLines = 120
$paths = New-Object System.Collections.Generic.List[string]

for ($i = 0; $i -lt $RawArgs.Count; $i++) {
  $a = $RawArgs[$i]
  if ($a -eq "--no-ocr") {
    $noOcr = $true
  } elseif ($a -eq "--fast") {
    $fast = $true
  } elseif ($a -eq "--max-lines" -and ($i + 1) -lt $RawArgs.Count) {
    $i++
    $parsed = 0
    if ([int]::TryParse($RawArgs[$i], [ref]$parsed) -and $parsed -ge 1) {
      $maxLines = $parsed
    }
  } elseif (-not $a.StartsWith("-")) {
    $paths.Add($a)
  }
}

if ($paths.Count -eq 0) {
  [Console]::Error.WriteLine("Usage: gbatch-vision.ps1 [--no-ocr] [--fast] [--max-lines N] <image_path...>")
  exit 2
}

Add-Type -AssemblyName System.Drawing

function Get-PixelStats {
  param([System.Drawing.Bitmap]$Bitmap)
  $sampleW = [Math]::Min(160, [Math]::Max(16, $Bitmap.Width))
  $sampleH = [Math]::Min(160, [Math]::Max(16, $Bitmap.Height))
  $small = New-Object System.Drawing.Bitmap($sampleW, $sampleH)
  $g = [System.Drawing.Graphics]::FromImage($small)
  try {
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::Low
    $g.DrawImage($Bitmap, 0, 0, $sampleW, $sampleH)
  } finally {
    $g.Dispose()
  }

  try {
    $total = $sampleW * $sampleH
    $lumas = New-Object double[] $total
    $sumLuma = 0.0
    $darkPx = 0
    $lightPx = 0
    $buckets = @{}
    $qSum = @(0.0, 0.0, 0.0, 0.0)
    $qCnt = @(0, 0, 0, 0)
    $midX = [int]($sampleW / 2)
    $midY = [int]($sampleH / 2)

    for ($y = 0; $y -lt $sampleH; $y++) {
      for ($x = 0; $x -lt $sampleW; $x++) {
        $px = $small.GetPixel($x, $y)
        $r = [double]$px.R
        $gr = [double]$px.G
        $b = [double]$px.B
        $luma = 0.2126 * $r + 0.7152 * $gr + 0.0722 * $b
        $idx = $y * $sampleW + $x
        $lumas[$idx] = $luma
        $sumLuma += $luma
        if ($luma -lt 75) { $darkPx++ }
        elseif ($luma -gt 180) { $lightPx++ }

        $qr = ([int]$px.R) -band 0xF0
        $qg = ([int]$px.G) -band 0xF0
        $qb = ([int]$px.B) -band 0xF0
        $key = ($qr -shl 16) -bor ($qg -shl 8) -bor $qb
        if ($buckets.ContainsKey($key)) { $buckets[$key]++ } else { $buckets[$key] = 1 }

        $qi = $(if ($y -lt $midY) { 0 } else { 2 }) + $(if ($x -lt $midX) { 0 } else { 1 })
        $qSum[$qi] += $luma
        $qCnt[$qi]++
      }
    }

    $avg = $sumLuma / $total
    $varSum = 0.0
    for ($k = 0; $k -lt $total; $k++) {
      $d = $lumas[$k] - $avg
      $varSum += $d * $d
    }
    $std = [Math]::Sqrt($varSum / $total)

    $edges = 0
    $comparisons = 0
    for ($y = 0; $y -lt $sampleH; $y++) {
      for ($x = 0; $x -lt $sampleW; $x++) {
        $l = $lumas[$y * $sampleW + $x]
        if (($x + 1) -lt $sampleW) {
          $comparisons++
          if ([Math]::Abs($l - $lumas[$y * $sampleW + ($x + 1)]) -gt 18.0) { $edges++ }
        }
        if (($y + 1) -lt $sampleH) {
          $comparisons++
          if ([Math]::Abs($l - $lumas[($y + 1) * $sampleW + $x]) -gt 18.0) { $edges++ }
        }
      }
    }
    $edgeRatio = if ($comparisons -gt 0) { [double]$edges / $comparisons } else { 0.0 }

    $darkRatio = [double]$darkPx / $total
    $lightRatio = [double]$lightPx / $total
    $theme = if ($darkRatio -ge 0.55) { "dark" } elseif ($lightRatio -ge 0.55) { "light" } else { "mixed" }

    $blank = $false
    $blankReason = $null
    if ($std -lt 3.0 -and $edgeRatio -lt 0.005) {
      $blank = $true
      if ($avg -lt 18) { $blankReason = "solid_black" }
      elseif ($avg -gt 238) { $blankReason = "solid_white" }
      else { $blankReason = "near_uniform_canvas" }
    }

    $topColors = @()
    foreach ($entry in ($buckets.GetEnumerator() | Sort-Object -Property Value -Descending | Select-Object -First 4)) {
      $k = [int]$entry.Key
      $cr = ($k -shr 16) -band 0xFF
      $cg = ($k -shr 8) -band 0xFF
      $cb = $k -band 0xFF
      $topColors += [ordered]@{
        hex = ("#{0:x2}{1:x2}{2:x2}" -f $cr, $cg, $cb)
        pct = [Math]::Round(([double]$entry.Value * 100.0 / $total), 1)
      }
    }

    $quadrants = [ordered]@{
      top_left     = if ($qCnt[0] -gt 0) { [Math]::Round($qSum[0] / $qCnt[0], 1) } else { 0.0 }
      top_right    = if ($qCnt[1] -gt 0) { [Math]::Round($qSum[1] / $qCnt[1], 1) } else { 0.0 }
      bottom_left  = if ($qCnt[2] -gt 0) { [Math]::Round($qSum[2] / $qCnt[2], 1) } else { 0.0 }
      bottom_right = if ($qCnt[3] -gt 0) { [Math]::Round($qSum[3] / $qCnt[3], 1) } else { 0.0 }
    }

    return @{
      avg_luma        = [Math]::Round($avg, 1)
      luma_std        = [Math]::Round($std, 1)
      edge_ratio      = [Math]::Round($edgeRatio, 3)
      theme           = $theme
      blank_screen    = $blank
      blank_reason    = $blankReason
      dominant_colors = $topColors
      quadrant_luma   = $quadrants
    }
  } finally {
    $small.Dispose()
  }
}

function Invoke-WinRtOcr {
  param([string]$FullPath, [int]$ImgWidth, [int]$ImgHeight)
  $items = @()
  try {
    # WinRT projection works natively in Windows PowerShell 5.1; gracefully skip if unavailable in pwsh 7+
    Add-Type -AssemblyName System.Runtime.WindowsRuntime -ErrorAction Stop
    $null = [Windows.Storage.StorageFile, Windows.Storage, ContentType = WindowsRuntime]
    $null = [Windows.Graphics.Imaging.BitmapDecoder, Windows.Graphics.Imaging, ContentType = WindowsRuntime]
    $null = [Windows.Media.Ocr.OcrEngine, Windows.Foundation, ContentType = WindowsRuntime]

    $asTaskGeneric = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
      $_.Name -eq "AsTask" -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq "IAsyncOperation``1"
    })[0]

    function Await-WinRt($WinRtTask, $ResultType) {
      $netTask = $asTaskGeneric.MakeGenericMethod($ResultType).Invoke($null, @($WinRtTask))
      $netTask.Wait(-1) | Out-Null
      return $netTask.Result
    }

    $storageFile = Await-WinRt ([Windows.Storage.StorageFile]::GetFileFromPathAsync($FullPath)) ([Windows.Storage.StorageFile])
    $stream = Await-WinRt ($storageFile.OpenAsync([Windows.Storage.FileAccessMode]::Read)) ([Windows.Storage.Streams.IRandomAccessStream])
    $decoder = Await-WinRt ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($stream)) ([Windows.Graphics.Imaging.BitmapDecoder])
    $softBmp = Await-WinRt ($decoder.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap])
    $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromUserProfileLanguages()
    if ($null -eq $engine) {
      return @()
    }
    $ocrRes = Await-WinRt ($engine.RecognizeAsync($softBmp)) ([Windows.Media.Ocr.OcrResult])
    foreach ($line in $ocrRes.Lines) {
      $txt = ($line.Text).Trim()
      if ([string]::IsNullOrWhiteSpace($txt)) { continue }
      $minX = [double]::PositiveInfinity
      $minY = [double]::PositiveInfinity
      $maxX = 0.0
      $maxY = 0.0
      foreach ($w in $line.Words) {
        $r = $w.BoundingRect
        if ($r.X -lt $minX) { $minX = $r.X }
        if ($r.Y -lt $minY) { $minY = $r.Y }
        if (($r.X + $r.Width) -gt $maxX) { $maxX = $r.X + $r.Width }
        if (($r.Y + $r.Height) -gt $maxY) { $maxY = $r.Y + $r.Height }
      }
      if ([double]::IsInfinity($minX)) { $minX = 0; $minY = 0 }
      $xPct = if ($ImgWidth -gt 0) { [int][Math]::Round($minX * 100.0 / $ImgWidth) } else { 0 }
      $yPct = if ($ImgHeight -gt 0) { [int][Math]::Round($minY * 100.0 / $ImgHeight) } else { 0 }
      $wPct = if ($ImgWidth -gt 0) { [int][Math]::Round(($maxX - $minX) * 100.0 / $ImgWidth) } else { 0 }
      $hPct = if ($ImgHeight -gt 0) { [int][Math]::Round(($maxY - $minY) * 100.0 / $ImgHeight) } else { 0 }
      $items += [ordered]@{
        text = $txt
        x    = $xPct
        y    = $yPct
        w    = $wPct
        h    = $hPct
        conf = 1.0
      }
    }
    $stream.Dispose()
  } catch {
    return @()
  }
  return $items
}

$reports = @()
$anyFail = $false

foreach ($p in $paths) {
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  $resolved = [System.IO.Path]::GetFullPath($p)
  if (-not (Test-Path -LiteralPath $resolved -PathType Leaf)) {
    $anyFail = $true
    $sw.Stop()
    $reports += [ordered]@{
      path            = $p
      ok              = $false
      error           = "file not found"
      width           = 0
      height          = 0
      file_bytes      = 0
      theme           = "unknown"
      avg_luma        = 0.0
      luma_std        = 0.0
      edge_ratio      = 0.0
      blank_screen    = $false
      blank_reason    = $null
      dominant_colors = @()
      quadrant_luma   = @{}
      ocr_count       = 0
      ocr_truncated   = $false
      ocr_lines       = @()
      elapsed_ms      = [int]$sw.ElapsedMilliseconds
    }
    continue
  }

  $fileBytes = (Get-Item -LiteralPath $resolved).Length
  try {
    $bmp = [System.Drawing.Bitmap]::FromFile($resolved)
    try {
      $w = $bmp.Width
      $h = $bmp.Height
      $stats = Get-PixelStats -Bitmap $bmp
    } finally {
      $bmp.Dispose()
    }

    $ocrAll = @()
    if (-not $noOcr) {
      $ocrAll = @(Invoke-WinRtOcr -FullPath $resolved -ImgWidth $w -ImgHeight $h)
    }
    $ocrCount = $ocrAll.Count
    $ocrTrunc = $false
    if ($ocrCount -gt $maxLines) {
      $ocrLines = @($ocrAll | Select-Object -First $maxLines)
      $ocrTrunc = $true
    } else {
      $ocrLines = $ocrAll
    }

    $sw.Stop()
    $reports += [ordered]@{
      path            = $p
      ok              = $true
      error           = $null
      width           = $w
      height          = $h
      file_bytes      = $fileBytes
      theme           = $stats.theme
      avg_luma        = $stats.avg_luma
      luma_std        = $stats.luma_std
      edge_ratio      = $stats.edge_ratio
      blank_screen    = $stats.blank_screen
      blank_reason    = $stats.blank_reason
      dominant_colors = $stats.dominant_colors
      quadrant_luma   = $stats.quadrant_luma
      ocr_count       = $ocrCount
      ocr_truncated   = $ocrTrunc
      ocr_lines       = $ocrLines
      elapsed_ms      = [int]$sw.ElapsedMilliseconds
    }
  } catch {
    $anyFail = $true
    $sw.Stop()
    $reports += [ordered]@{
      path            = $p
      ok              = $false
      error           = $_.Exception.Message
      width           = 0
      height          = 0
      file_bytes      = $fileBytes
      theme           = "unknown"
      avg_luma        = 0.0
      luma_std        = 0.0
      edge_ratio      = 0.0
      blank_screen    = $false
      blank_reason    = $null
      dominant_colors = @()
      quadrant_luma   = @{}
      ocr_count       = 0
      ocr_truncated   = $false
      ocr_lines       = @()
      elapsed_ms      = [int]$sw.ElapsedMilliseconds
    }
  }
}

$json = ConvertTo-Json -InputObject @($reports) -Depth 6 -Compress
[Console]::Out.WriteLine($json)
if ($anyFail) { exit 1 } else { exit 0 }

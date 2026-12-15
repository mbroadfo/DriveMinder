<#
.SYNOPSIS
  Builds the rescue plan (rescue-state\plan.json): which folders to copy from the old
  drives, to where, and in what order. Reads DriveMinder's cache only - it does NOT touch
  the old drives (the cache already knows their folder sizes).

.DESCRIPTION
  Completeness is guaranteed by construction, not by trusting the cache:
    * every folder big enough to split gets one job per child folder PLUS a "remainder"
      job that copies everything else inside it (loose files, and any folder created
      after the cache was built), using /XD to skip only the children that have their own
      job;
    * the drive root gets a remainder job the same way.
  So files added or folders created since the cache was written are still copied; the
  cache only supplies size estimates for the progress bar and the ordering.

  Order: tier (1 = irreplaceable personal material, 2 = big libraries, 3 = re-downloadable),
  then the drive listed first in -Sources (default E: - it reports predictive failure),
  then smaller jobs first so more finished units exist if a drive dies early.

  Tiers come from folder names (see Get-RescueTier in RescueLib.ps1). They are guesses:
  read the printed summary and edit plan.json before starting if any are wrong.

.EXAMPLE
  .\New-RescuePlan.ps1                       # E: then D:, from the cache
  .\New-RescuePlan.ps1 -Sources D -DestLetters D=R
#>
[CmdletBinding()]
param(
    [string[]]$Sources = @('E', 'D'),
    # "SourceLetter=DestLetter". Defaults come from rescue-state\disk.json if Initialize-RescueDisk.ps1 ran, else D=R, E=S.
    [string[]]$DestLetters,
    [string]$CacheDir,
    [string]$OutPath,
    [double]$SplitThresholdGB = 120,
    [int]$MaxSplitDepth = 4,
    # Only if there is no cache for a drive: list the drive's TOP-LEVEL folders once (a single
    # directory listing) instead of failing. Off by default so nothing touches a failing drive unasked.
    [switch]$AllowLiveListing
)
$ErrorActionPreference = 'Stop'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
. (Join-Path $here 'RescueLib.ps1')
$repo = Split-Path -Parent (Split-Path -Parent $here)
if (-not $CacheDir) { $CacheDir = Join-Path $repo 'cache' }
if (-not $OutPath)  { $OutPath  = Join-Path $repo 'rescue-state\plan.json' }

# --- drive letter mapping ---------------------------------------------------------------
$map = @{}
$disk = Read-JsonFile (Join-Path (Split-Path -Parent $OutPath) 'disk.json')
if ($disk) { $map['D'] = $disk.TempDLetter; $map['E'] = $disk.TempELetter } else { $map['D'] = 'R'; $map['E'] = 'S' }
foreach ($pair in @($DestLetters | Where-Object { $_ })) {
    if ($pair -notmatch '^([A-Za-z])=([A-Za-z])$') { throw "-DestLetters entries look like D=R, got '$pair'" }
    $map[$Matches[1].ToUpper()] = $Matches[2].ToUpper()
}
$Sources = @($Sources | ForEach-Object { ([string]$_).Trim().TrimEnd(':').ToUpper() })
foreach ($s in $Sources) {
    if (-not $map.ContainsKey($s)) { throw "No destination letter for source $s - pass -DestLetters ${s}=<letter>" }
    if ($map[$s] -eq $s) { throw "Destination letter for $s must differ from the source ($s)" }
}
$thresholdBytes = [int64]($SplitThresholdGB * 1e9)
$jobs = New-Object System.Collections.Generic.List[object]
$cacheAsOf = @{}; $warnings = New-Object System.Collections.Generic.List[string]

function New-Job($drive, $kind, $srcPath, $xd, $tier, [Nullable[int64]]$bytes) {
    $rel = $srcPath.Substring(3).Trim('\')          # path below "X:\"
    $destRoot = "$($map[$drive]):\"
    [pscustomobject]@{
        Id = ''; Name = $(if ($rel) { "${drive}:\$rel" } else { "${drive}:\ (root)" }); Drive = $drive; Kind = $kind
        Source = $srcPath; Dest = ($destRoot + $rel)    # not Join-Path: the new drive doesn't exist yet when planning
        XD = @($xd); Tier = $tier; BytesExpected = $(if ($null -ne $bytes) { [int64]$bytes } else { $null })
    }
}

foreach ($drive in $Sources) {
    $root = "${drive}:\"
    $cacheFile = Join-Path $CacheDir "${drive}_folders.json"
    if (Test-Path -LiteralPath $cacheFile) {
        $cacheAsOf[$drive] = (Get-Item -LiteralPath $cacheFile).LastWriteTimeUtc.ToString('o')
        $age = [int]((Get-Date).ToUniversalTime() - (Get-Item -LiteralPath $cacheFile).LastWriteTimeUtc).TotalDays
        if ($age -gt 7) { $warnings.Add("$drive`: cache is $age days old - sizes are estimates (all files are still covered)") }
        # PowerShell 5.1's ConvertFrom-Json returns a JSON array as ONE object; piping it through
        # ForEach-Object is what actually unrolls it into one object per folder.
        $parsed = Get-Content -LiteralPath $cacheFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $nodes = @($parsed | ForEach-Object { $_ })
        $kids = @{}
        foreach ($n in $nodes) {
            if ($n.Depth -eq 0) { continue }
            $p = [string]$n.Parent
            if (-not $kids.ContainsKey($p)) { $kids[$p] = New-Object System.Collections.Generic.List[object] }
            $kids[$p].Add($n)
        }
        $rootNode = $nodes | Where-Object { $_.Depth -eq 0 } | Select-Object -First 1
        if (-not $rootNode) { throw "$cacheFile has no root (depth 0) entry - the cache looks incomplete or from an unknown version. Re-run a scan." }
        $rootBytes = [int64]$rootNode.Bytes

        # Recursively: split big folders into child jobs + a remainder job; leaf folders are one job.
        $emit = {
            param($path, $depth, $bytes, $isRoot)
            $children = @()
            if ($kids.ContainsKey($path)) { $children = @($kids[$path] | Sort-Object { [int64]$_.Bytes } -Descending) }
            $split = $isRoot -or ($bytes -gt $thresholdBytes -and $depth -lt $MaxSplitDepth -and $children.Count -gt 0)
            $rel = $path.Substring(3)
            $tier = if ($isRoot) { 1 } else { Get-RescueTier $rel }
            if (-not $split) { $jobs.Add((New-Job $drive 'folder' $path @() $tier $bytes)); return }
            foreach ($c in $children) { & $emit ([string]$c.Path) ([int]$c.Depth) ([int64]$c.Bytes) $false }
            $sum = [int64](($children | Measure-Object Bytes -Sum).Sum)
            $kind = if ($isRoot) { 'root' } else { 'remainder' }
            $jobs.Add((New-Job $drive $kind $path @($children | ForEach-Object { [string]$_.Path }) $tier ([math]::Max([int64]0, $bytes - $sum))))
        }
        & $emit $root 0 $rootBytes $true
    }
    elseif ($AllowLiveListing) {
        $warnings.Add("$drive`: no cache - used ONE top-level directory listing of the live drive; sizes unknown")
        $top = @(Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction Stop | Where-Object { $_.Name -notin 'System Volume Information', '$RECYCLE.BIN', 'RECYCLER' })
        foreach ($t in $top) { $jobs.Add((New-Job $drive 'folder' $t.FullName @() (Get-RescueTier $t.Name) $null)) }
        $jobs.Add((New-Job $drive 'root' $root @($top | ForEach-Object FullName) 1 $null))
    }
    else {
        throw "No cache for ${drive}: ($cacheFile). Run a DriveMinder scan first, or pass -AllowLiveListing to take a single top-level listing of the live drive."
    }
}

# --- order, number, summarize --------------------------------------------------------------
$order = @{}; for ($i = 0; $i -lt $Sources.Count; $i++) { $order[$Sources[$i]] = $i }
$sorted = @(Sort-RescueJobs $jobs $Sources)
for ($i = 0; $i -lt $sorted.Count; $i++) { $sorted[$i].Id = 'J{0:D3}' -f ($i + 1) }

$used = @{}; $free = @{}
foreach ($d in $Sources) {
    $v = Get-Volume -DriveLetter $d -ErrorAction SilentlyContinue; if ($v) { $used[$d] = [int64]($v.Size - $v.SizeRemaining) }
    $dv = Get-Volume -DriveLetter $map[$d] -ErrorAction SilentlyContinue; if ($dv) { $free[$d] = [int64]$dv.SizeRemaining }
}
$plan = [ordered]@{
    Version = 1; CreatedUtc = (Get-Date).ToUniversalTime().ToString('o')
    Sources = $Sources; DestMap = $map; CacheAsOf = $cacheAsOf
    SourceUsedBytes = $used; DestFreeBytes = $free
    Options = @{ SplitThresholdGB = $SplitThresholdGB; MaxSplitDepth = $MaxSplitDepth }
    Jobs = $sorted
}
Write-JsonAtomic $OutPath $plan 6

Write-Host ''
Write-Host "Rescue plan written: $OutPath" -ForegroundColor Cyan
Write-Host ("{0} jobs. Order: tier, then {1}, with personal content before catch-all and support folders." -f $sorted.Count, ($Sources -join ' then ')) -ForegroundColor DarkGray
Write-Host ''
Write-Host ('{0,-6} {1,-6} {2,6} {3,12}' -f 'Tier', 'Drive', 'Jobs', 'Est. GB') -ForegroundColor Cyan
foreach ($g in ($sorted | Group-Object Tier, Drive | Sort-Object { $_.Group[0].Tier }, { $order[$_.Group[0].Drive] })) {
    $gb = ($g.Group | Measure-Object BytesExpected -Sum).Sum / 1e9
    Write-Host ('{0,-6} {1,-6} {2,6} {3,12:N1}' -f $g.Group[0].Tier, "$($g.Group[0].Drive):", $g.Count, $gb)
}
foreach ($d in $Sources) {
    $est = ($sorted | Where-Object { $_.Drive -eq $d } | Measure-Object BytesExpected -Sum).Sum
    $u = $used[$d]
    Write-Host ("  {0}: plan estimates {1:N0} GB; Windows says {2:N0} GB in use; new volume {3}: has {4} free" -f $d, ($est / 1e9), ($u / 1e9), $map[$d], $(if ($free.ContainsKey($d)) { '{0:N0} GB' -f ($free[$d] / 1e9) } else { '(not present yet)' })) -ForegroundColor DarkGray
}
$warnings | ForEach-Object { Write-Host "  ! $_" -ForegroundColor Yellow }
Write-Host ''
Write-Host 'Tier 1 = personal photos/video/documents, 2 = big libraries (music, movies), 3 = re-downloadable. Names are guesses - edit Tier in the plan file if any look wrong.' -ForegroundColor DarkGray

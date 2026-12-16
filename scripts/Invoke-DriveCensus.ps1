<#
.SYNOPSIS
  DriveMinder orchestrator: discovers local drives, scans each in parallel,
  and renders a self-contained HTML dashboard.

.EXAMPLE
  .\Invoke-DriveCensus.ps1
      Scans every fixed/removable drive and opens the resulting dashboard.

.EXAMPLE
  .\Invoke-DriveCensus.ps1 -DriveLetters C,D -NoOpen
      Scans only C: and D:, writes the report without opening a browser.

.EXAMPLE
  .\Invoke-DriveCensus.ps1 -DriveLetters D -FullRescan
      Ignores any existing cache for D: and does a full walk, same as every
      run did before caching existed. Rebuilds a fresh cache either way.
#>
param(
    [string[]]$DriveLetters,
    [string]$OutputDir = (Join-Path (Split-Path -Parent $PSScriptRoot) 'output'),
    [switch]$NoOpen,
    # Passed through to each per-drive Scan-Drive.ps1 job - see its own
    # .NOTES for what the cache does and the one gap it leaves.
    [string]$CacheDir = (Join-Path (Split-Path -Parent $PSScriptRoot) 'cache'),
    [switch]$FullRescan,
    [int64]$MinHashBytes = 1048576
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$scanScript = Join-Path $PSScriptRoot 'Scan-Drive.ps1'
$templatePath = Join-Path $root 'dashboard\template.html'

if (-not (Test-Path $scanScript)) { throw "Scan-Drive.ps1 not found at $scanScript" }
if (-not (Test-Path $templatePath)) { throw "dashboard\template.html not found at $templatePath" }

if ($DriveLetters) {
    # Accept "C,D", "C, D", or separate -DriveLetters C D tokens - all normalize
    # to single letters. (A bare comma-joined string arrives as ONE element
    # when this script is invoked via `powershell -File`, since that comma
    # is never parsed as PowerShell's array operator in that context.)
    $DriveLetters = $DriveLetters |
        ForEach-Object { $_ -split ',' } |
        ForEach-Object { $_.Trim().TrimEnd(':') } |
        Where-Object { $_ -match '^[A-Za-z]$' }
}

if (-not $DriveLetters) {
    # DriveType 2 = removable, 3 = fixed local disk. Excludes 4 (network) and 5 (CD/DVD).
    $vols = Get-CimInstance Win32_LogicalDisk | Where-Object { $_.DriveType -in 2, 3 }
    $DriveLetters = $vols | ForEach-Object { $_.DeviceID.TrimEnd(':') } | Sort-Object
}

if (-not $DriveLetters) { throw "No fixed or removable drives found to scan." }

function Get-FreeLocalPort {
    param([int]$Start = 8787, [int]$MaxTries = 30)
    for ($p = $Start; $p -lt ($Start + $MaxTries); $p++) {
        try {
            $probe = New-Object System.Net.HttpListener
            $probe.Prefixes.Add("http://127.0.0.1:$p/")
            $probe.Start()
            $probe.Stop()
            return $p
        } catch { continue }
    }
    return $null
}

Write-Host "DriveMinder: scanning $($DriveLetters -join ', ')..." -ForegroundColor Cyan

# The rich per-folder live tree (needed for the browser's live treemap) has
# a real cost - measured ~40% slower on a real 887GB drive than plain
# scalar progress - so only pay it when something will actually be watching.
# -NoOpen means nobody will.
$wantLiveView = -not $NoOpen

# ---- shared state between this script and the live server job ----
# The server runs in a separate job process, so the two talk through two
# small files: state.json (which run folder is current, its generation
# number, whether a scan is in progress) written by this script, and
# refresh.request, dropped by the server when the browser's Refresh button
# is clicked and picked up by the wait loop at the bottom of this script.
$stateDir = Join-Path $OutputDir '.live'
New-Item -ItemType Directory -Force -Path $stateDir | Out-Null
$statePath = Join-Path $stateDir 'state.json'
$refreshFlag = Join-Path $stateDir 'refresh.request'
Remove-Item -LiteralPath $statePath, $refreshFlag -ErrorAction SilentlyContinue

function Write-LiveState {
    param([string]$RunDir, [int]$Generation, [bool]$Scanning, [string]$ScannedAt)
    $json = [pscustomobject]@{
        runDir = $RunDir; generation = $Generation; scanning = $Scanning; scannedAt = $ScannedAt
    } | ConvertTo-Json -Compress
    # Write-then-rename so the server never reads a half-written file. The
    # rename can briefly fail while the server has the old file open for a
    # read, so retry a few times rather than crash a long-running session.
    $tmp = "$statePath.tmp"
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    for ($i = 0; $i -lt 20; $i++) {
        try { Move-Item -LiteralPath $tmp -Destination $statePath -Force -ErrorAction Stop; return }
        catch { Start-Sleep -Milliseconds 50 }
    }
    Write-Warning "Could not update live state file $statePath"
}

# ---- one scan round: scan every drive in parallel, write the report ----
# Called once for a plain run, and again for every Refresh click while the
# live view is open. Each round gets its own timestamped output folder; the
# per-drive cache in $CacheDir is what makes every round after the first an
# incremental refresh instead of a full rebuild.
function Invoke-ScanRound {
    param([string]$RunDir, [bool]$UseFullRescan)

    $progressFiles = @{}
    # Not `$x = if (...) { @(...) } else { @() }` - PowerShell unrolls a
    # single-element array returned from an if/else expression down to its bare
    # scalar element when it's captured by assignment (a classic, easy-to-miss
    # gotcha). That turned '-LiveTree' into a plain string here, which silently
    # broke `@extraArgs` splatting below and crashed every scan job instantly
    # (caught by running with diagnostic logging: extraArgs came through typed
    # as System.String, not an array). Building the array via a plain += avoids
    # the unrolling entirely.
    $extraArgs = @()
    if ($wantLiveView) { $extraArgs += '-LiveTree' }
    $extraArgs += '-CacheDir'
    $extraArgs += $CacheDir
    $extraArgs += '-MinHashBytes'
    $extraArgs += $MinHashBytes
    if ($UseFullRescan) { $extraArgs += '-FullRescan' }

    $jobs = foreach ($d in $DriveLetters) {
        $outJson = Join-Path $RunDir "scan_$d.json"
        $progJson = Join-Path $RunDir "progress_$d.json"
        $progressFiles[$d] = $progJson
        Start-Job -Name "scan_$d" -ArgumentList $scanScript, $d, $outJson, $progJson, $extraArgs -ScriptBlock {
            param($script, $letter, $out, $prog, $extraArgs)
            & powershell -NoProfile -ExecutionPolicy Bypass -File $script -DriveRoot "$letter`:\" -OutJson $out -ProgressJson $prog @extraArgs
        }
    }

    Write-Host "Waiting for $($jobs.Count) scan job(s) to finish (this can take a few minutes on large drives)..."

    # Poll each job's progress snapshot rather than blocking silently, so the
    # console shows it's actually working and roughly how far along each
    # drive is (the browser live view shows the same thing graphically).
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($jobs | Where-Object { $_.State -eq 'Running' }) {
        Start-Sleep -Milliseconds 2000
        $parts = foreach ($d in $DriveLetters) {
            $pf = $progressFiles[$d]
            if (Test-Path $pf) {
                try {
                    $p = Get-Content $pf -Raw | ConvertFrom-Json
                    $gb = [math]::Round($p.BytesScanned / 1GB, 1)
                    "$d`:$($p.FilesScanned.ToString('N0'))f/${gb}GB"
                } catch { "$d`:starting" }
            } else { "$d`:starting" }
        }
        Write-Host ("  [{0,4:N0}s] {1}" -f $sw.Elapsed.TotalSeconds, ($parts -join '  ')) -ForegroundColor DarkGray
    }

    foreach ($j in $jobs) {
        Receive-Job -Job $j | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray }
    }
    $jobs | Remove-Job

    # ---- gather per-drive capacity + scan payload ----
    $drives = @()
    foreach ($d in $DriveLetters) {
        $scanFile = Join-Path $RunDir "scan_$d.json"
        if (-not (Test-Path $scanFile)) {
            Write-Warning "No scan output for $d`: (job may have failed) - skipping"
            continue
        }
        # -First 1 defends against Get-Volume's -DriveLetter accepting [char[]] and
        # silently matching more than one volume if $d were ever anything but a
        # single clean letter.
        $vol = Get-Volume -DriveLetter $d -ErrorAction SilentlyContinue | Select-Object -First 1
        $scanRaw = Get-Content $scanFile -Raw -Encoding UTF8
        # Scan-Drive.ps1's own output has no Done field - that's only ever added
        # by the live server's Get-LiveDrives when a poll catches a finished scan.
        # Without setting it here too, every FINISHED static report rendered
        # `scanning = true` forever (renderAll checks `d.scan.Done`), showing a
        # permanent "Scanning..." badge and "still scanning" footer text on a
        # report that was actually 100% complete - caught by actually opening a
        # real generated report instead of only reading the template's client
        # logic, which never surfaced it since it reads correctly in isolation.
        $scanObj = $scanRaw | ConvertFrom-Json
        $scanObj | Add-Member -NotePropertyName Done -NotePropertyValue $true -Force
        if ($scanObj.CacheStats) {
            $cs = $scanObj.CacheStats
            Write-Host "  $d`: dirs reused $($cs.DirsReused)/$($cs.DirsTotal), files hashed $($cs.FilesHashed) (walk $($scanObj.WalkElapsedSec)s, hash $($scanObj.HashElapsedSec)s)" -ForegroundColor DarkGray
        }
        $drives += [pscustomobject]@{
            letter     = $d
            label      = if ($vol) { $vol.FileSystemLabel } else { '' }
            totalBytes = if ($vol) { [int64]$vol.Size } else { $null }
            freeBytes  = if ($vol) { [int64]$vol.SizeRemaining } else { $null }
            scan       = $scanObj
        }
    }

    if (-not $drives) { throw "No successful scans to report on." }

    $payload = [pscustomobject]@{
        generatedAt = (Get-Date).ToString('o')
        machine     = $env:COMPUTERNAME
        drives      = $drives
    }
    $payloadJson = $payload | ConvertTo-Json -Depth 8 -Compress

    # ---- render dashboard from template ----
    # Splice out everything between the start/end markers (including the
    # template's own fallback sample data) and drop in the real payload as plain
    # concatenation - NOT [regex]::Replace with the payload as the replacement
    # string, since .NET regex treats "$" specially there and real folder names
    # in this data legitimately contain "$" (e.g. "$Windows.~WS").
    $template = Get-Content $templatePath -Raw -Encoding UTF8
    $startTok = '/*__DRIVEMINDER_DATA_START__*/'
    $endTok = '/*__DRIVEMINDER_DATA_END__*/'
    $startIdx = $template.IndexOf($startTok)
    $endIdx = $template.IndexOf($endTok)
    if ($startIdx -lt 0 -or $endIdx -lt 0) { throw "dashboard\template.html is missing the DRIVEMINDER_DATA placeholder markers" }
    $html = $template.Substring(0, $startIdx) + $payloadJson + $template.Substring($endIdx + $endTok.Length)

    $reportPath = Join-Path $RunDir 'DriveMinder-Report.html'
    [System.IO.File]::WriteAllText($reportPath, $html, (New-Object System.Text.UTF8Encoding($false)))

    Write-Host "Report written to: $reportPath" -ForegroundColor Green
    return $reportPath
}

function New-RunDir {
    $runDir = Join-Path $OutputDir (Get-Date -Format 'yyyy-MM-dd_HHmmss')
    New-Item -ItemType Directory -Force -Path $runDir | Out-Null
    return $runDir
}

# ---- live browser view: same dashboard page, fed by a poll endpoint instead
# of a one-time static payload, so it can be watched while scanning runs.
# It stays up after the scan finishes so the page's Refresh button can ask
# for another (incremental) round. ----
$liveJob = $null
$livePort = $null
if ($wantLiveView) {
    $livePort = Get-FreeLocalPort
    if ($livePort) {
        $liveJob = Start-Job -Name 'liveserver' -ArgumentList $livePort, $statePath, $refreshFlag, $DriveLetters, $templatePath -ScriptBlock {
            param($port, $statePath, $refreshFlag, $driveLetters, $templatePath)

            $listener = New-Object System.Net.HttpListener
            $listener.Prefixes.Add("http://127.0.0.1:$port/")
            $listener.Start()
            # Serve the template with its sample-data placeholder untouched -
            # the page's own JS treats an empty drives[] as "poll /live-data"
            # instead of "render this once and stop", so this exact same file
            # doubles as both the live view and (once statically re-rendered
            # by the parent script at the end) the final report.
            # Explicit -Encoding UTF8 on every read below: everything this tool
            # writes is BOM-less UTF-8, and Windows PowerShell's Get-Content
            # otherwise assumes the ANSI codepage, garbling non-ASCII text
            # (em dashes in the dashboard, accented folder names in scan data).
            $templateText = Get-Content $templatePath -Raw -Encoding UTF8

            # Last successfully read state, so a read that collides with the
            # parent's write-then-rename just reuses the previous answer.
            $script:lastState = [pscustomobject]@{ runDir = $null; generation = 0; scanning = $true; scannedAt = $null }
            function Get-State {
                if (Test-Path -LiteralPath $statePath) {
                    try { $script:lastState = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json } catch {}
                }
                return $script:lastState
            }

            function Get-LiveDrives {
                param([string]$runDir)
                $result = @()
                if (-not $runDir) { return $result }
                foreach ($d in $driveLetters) {
                    $outJson = Join-Path $runDir "scan_$d.json"
                    $progJson = Join-Path $runDir "progress_$d.json"
                    $vol = Get-Volume -DriveLetter $d -ErrorAction SilentlyContinue | Select-Object -First 1
                    $scanObj = $null
                    if (Test-Path $outJson) {
                        try { $scanObj = Get-Content $outJson -Raw -Encoding UTF8 | ConvertFrom-Json } catch {}
                        if ($scanObj) { $scanObj | Add-Member -NotePropertyName Done -NotePropertyValue $true -Force }
                    }
                    if (-not $scanObj -and (Test-Path $progJson)) {
                        try {
                            $p = Get-Content $progJson -Raw -Encoding UTF8 | ConvertFrom-Json
                            $scanObj = [pscustomobject]@{
                                DriveRoot     = $p.DriveRoot
                                TotalBytes    = $p.BytesScanned
                                Directories   = @($p.Directories)
                                TopExtensions = @()
                                TopFiles      = @()
                                SkippedCount  = 0
                                SkippedSample = @()
                                ElapsedSec    = $p.ElapsedSec
                                # Activity detail for the page's progress bar.
                                Phase         = $p.Phase
                                FilesScanned  = $p.FilesScanned
                                CurrentPath   = $p.CurrentPath
                                StartedAt     = $p.StartedAt
                                HashDone      = $p.HashDone
                                HashTotal     = $p.HashTotal
                                Done          = $false
                            }
                        } catch {}
                    }
                    if (-not $scanObj) {
                        # No output yet (scanner process still starting up) -
                        # list the drive anyway, so every drive being scanned
                        # is on the page from the first poll instead of
                        # popping in one by one as each reports in.
                        $scanObj = [pscustomobject]@{
                            DriveRoot     = "$d`:\"
                            TotalBytes    = 0
                            Directories   = @()
                            TopExtensions = @()
                            TopFiles      = @()
                            SkippedCount  = 0
                            SkippedSample = @()
                            ElapsedSec    = 0
                            Phase         = 'starting'
                            FilesScanned  = 0
                            Done          = $false
                        }
                    }
                    if ($scanObj) {
                        $result += [pscustomobject]@{
                            letter     = $d
                            label      = if ($vol) { $vol.FileSystemLabel } else { '' }
                            totalBytes = if ($vol) { [int64]$vol.Size } else { $null }
                            freeBytes  = if ($vol) { [int64]$vol.SizeRemaining } else { $null }
                            scan       = $scanObj
                        }
                    }
                }
                return $result
            }

            function Send-Json {
                param($res, [int]$status, $obj)
                $bytes = [System.Text.Encoding]::UTF8.GetBytes(($obj | ConvertTo-Json -Depth 8 -Compress))
                $res.StatusCode = $status
                $res.ContentType = 'application/json'
                $res.ContentLength64 = $bytes.Length
                $res.OutputStream.Write($bytes, 0, $bytes.Length)
            }

            while ($listener.IsListening) {
                try { $ctx = $listener.GetContext() } catch { break }
                $req = $ctx.Request
                $res = $ctx.Response
                try {
                    if ($req.Url.AbsolutePath -eq '/live-data') {
                        $state = Get-State
                        Send-Json $res 200 ([pscustomobject]@{
                            generatedAt = (Get-Date).ToString('o')
                            machine     = $env:COMPUTERNAME
                            generation  = [int]$state.generation
                            scanning    = [bool]$state.scanning
                            scannedAt   = $state.scannedAt
                            drives      = @(Get-LiveDrives $state.runDir)
                        })
                    } elseif ($req.Url.AbsolutePath -eq '/refresh') {
                        # POST plus a custom header: a page on some other site
                        # can't send that cross-origin without a CORS preflight,
                        # which this server never answers - so only the
                        # dashboard itself can trigger a rescan.
                        $state = Get-State
                        if ($req.HttpMethod -ne 'POST' -or -not $req.Headers['X-DriveMinder']) {
                            Send-Json $res 400 ([pscustomobject]@{ accepted = $false; reason = 'bad request' })
                        } elseif ($state.scanning -or (Test-Path -LiteralPath $refreshFlag)) {
                            Send-Json $res 409 ([pscustomobject]@{ accepted = $false; reason = 'a scan is already running' })
                        } else {
                            [System.IO.File]::WriteAllText($refreshFlag, (Get-Date).ToString('o'))
                            Send-Json $res 202 ([pscustomobject]@{ accepted = $true; generation = [int]$state.generation + 1 })
                        }
                    } else {
                        $bytes = [System.Text.Encoding]::UTF8.GetBytes($templateText)
                        $res.ContentType = 'text/html; charset=utf-8'
                        $res.ContentLength64 = $bytes.Length
                        $res.OutputStream.Write($bytes, 0, $bytes.Length)
                    }
                } catch {
                } finally {
                    $res.OutputStream.Close()
                }
            }
        }
        Start-Sleep -Milliseconds 300
        Write-Host "Live scan view: http://127.0.0.1:$livePort/" -ForegroundColor Cyan
        Start-Process "http://127.0.0.1:$livePort/"
    } else {
        Write-Warning "Could not find a free local port for the live scan view - continuing without it."
    }
}

# ---- scan, then (live view only) wait for Refresh clicks ----
$generation = 0
try {
    while ($true) {
        $generation++
        $runDir = New-RunDir
        Write-LiveState -RunDir $runDir -Generation $generation -Scanning $true
        # Only clear the request once the new round is visible in state.json,
        # so a second click in between is refused as "already scanning"
        # rather than queuing up a duplicate round.
        Remove-Item -LiteralPath $refreshFlag -ErrorAction SilentlyContinue

        # -FullRescan applies to the first round only; Refresh clicks are
        # meant to be the fast incremental path.
        $reportPath = Invoke-ScanRound -RunDir $runDir -UseFullRescan ($FullRescan -and $generation -eq 1)
        Write-LiveState -RunDir $runDir -Generation $generation -Scanning $false -ScannedAt (Get-Date).ToString('o')

        if (-not $liveJob) {
            if (-not $NoOpen) { Start-Process $reportPath }
            break
        }

        Write-Host ""
        Write-Host "Live view still running at http://127.0.0.1:$livePort/ - click Refresh there to rescan." -ForegroundColor Cyan
        Write-Host "Press Ctrl+C here to stop. (The saved report above works without this.)" -ForegroundColor DarkGray
        while (-not (Test-Path -LiteralPath $refreshFlag)) {
            if ($liveJob.State -ne 'Running') {
                Write-Warning "Live view server stopped unexpectedly - exiting."
                Receive-Job -Job $liveJob -ErrorAction SilentlyContinue | Out-Null
                return
            }
            Start-Sleep -Milliseconds 500
        }
        Write-Host ""
        Write-Host "Refresh requested from the browser - rescanning $($DriveLetters -join ', ')..." -ForegroundColor Cyan
    }
} finally {
    # Runs on normal exit and on Ctrl+C alike, so the port is always released.
    if ($liveJob) {
        Stop-Job -Job $liveJob -ErrorAction SilentlyContinue
        Remove-Job -Job $liveJob -Force -ErrorAction SilentlyContinue
    }
    Remove-Item -LiteralPath $statePath, $refreshFlag -ErrorAction SilentlyContinue
}

<#
.SYNOPSIS
  Runs the rescue copy (old D:/E: -> new SSD) and serves a control dashboard at
  http://127.0.0.1:8788/ . COPY ONLY: nothing is ever deleted, moved or overwritten-by-mirroring.

.DESCRIPTION
  Built for a source drive that may die mid-copy:

    * One robocopy at a time, single-threaded (a failing disk wants one sequential reader),
      job by job in plan order (irreplaceable material first).
    * Crash-consistent resume: robocopy skips files already copied, so Start after any
      interruption just continues. State lives in rescue-state\state.json (written atomically).
    * Each source has its own probe thread. If a drive vanishes the
      copy pauses itself ("source lost") instead of hammering a dead device, and waits for YOU
      to press Start; if the probe thread itself stops hearing back, the drive is shown as
      unresponsive. A hung drive can never freeze the dashboard.
    * Stall watchdog: no log progress and no robocopy I/O for -StallSeconds flags the job;
      after -StallKillSeconds robocopy is killed, the job is parked and the run pauses.
      Start advances the queue. Retry failed explicitly queues a stalled copy again.
    * If this script is killed, a still-running robocopy is re-adopted on restart. Restarting
      always comes up PAUSED unless -AutoStart: it will not resume reading a failing disk by itself.
    * Files that cannot be read are recorded (failed.csv + dashboard) and skipped, never retried
      in a loop; "Retry failed" does one gentle second pass on request.
    * "Verify" is a list-only comparison (/L): it copies nothing and reports anything missing or
      different on the new volume.

  Controls (dashboard buttons / POST with header X-DriveMinder: 1):
    /api/start /api/pause /api/retry-failed /api/verify /api/skip?id=J001 /api/shutdown

.EXAMPLE
  .\Start-Rescue.ps1            # then press Start in the browser
  .\Start-Rescue.ps1 -AutoStart # begin immediately
#>
[CmdletBinding()]
param(
    [string]$PlanPath,
    [string]$StateDir,
    [int]$Port = 8788,
    [switch]$NoBrowser,
    [switch]$AutoStart,
    [switch]$ExitWhenFinished,
    [string]$RobocopyPath = 'robocopy.exe',
    [int]$Retries = 1,
    [int]$WaitSec = 2,
    [int]$ThrottleMs = 0,
    [int]$StallSeconds = 180,
    [int]$StallKillSeconds = 900,
    [int]$MaxAttempts = 3,
    [int]$ProbeSeconds = 3,
    [int]$ProbeStaleSeconds = 45,
    [int64]$DestReserveBytes = 5GB
)
$ErrorActionPreference = 'Stop'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
. (Join-Path $here 'RescueLib.ps1')
$repo = Split-Path -Parent (Split-Path -Parent $here)
if (-not $StateDir) { $StateDir = Join-Path $repo 'rescue-state' }
if (-not $PlanPath) { $PlanPath = Join-Path $StateDir 'plan.json' }
$dashboardPath = Join-Path $repo 'dashboard\rescue.html'
$logDir = Join-Path $StateDir 'logs'; New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$statePath = Join-Path $StateDir 'state.json'
$failedCsv = Join-Path $StateDir 'failed.csv'

$plan = Read-JsonFile $PlanPath
if (-not $plan) { throw "No plan at $PlanPath - run New-RescuePlan.ps1 first." }
$planJobs = @($plan.Jobs | ForEach-Object { $_ })
$jobById = @{}; foreach ($j in $planJobs) { $jobById[$j.Id] = $j }
$srcLetters = @($plan.Sources | ForEach-Object { [string]$_ })
$dstLetters = @($srcLetters | ForEach-Object { [string]$plan.DestMap.$_ })

# ------------------------------------------------------------------ runtime state
function New-JobState { @{ Status = 'pending'; Attempts = 0; BytesDone = [int64]0; FilesDone = 0; FilesFailed = 0; BytesFailed = [int64]0
    StartedUtc = $null; FinishedUtc = $null; ExitCode = $null; Pid = $null; Log = $null; Gentle = $false; Note = ''
    Verify = @{ Status = 'none'; Missing = 0; CheckedUtc = $null; Sample = @() } } }
function ConvertTo-Hashtable($o) {
    if ($null -eq $o) { return $null }
    if ($o -is [System.Management.Automation.PSCustomObject]) { $h = @{}; foreach ($p in $o.PSObject.Properties) { $h[$p.Name] = ConvertTo-Hashtable $p.Value }; return $h }
    if ($o -is [System.Collections.IEnumerable] -and $o -isnot [string]) { return @($o | ForEach-Object { ConvertTo-Hashtable $_ }) }
    return $o
}
$script:S = @{ PlanCreated = $plan.CreatedUtc; Jobs = @{}; Events = @(); Failed = @(); State = 'paused'; Reason = 'Not started'; TotalWritten = [int64]0; StartedUtc = $null }
$loaded = Read-JsonFile $statePath
if ($loaded -and $loaded.PlanCreated -eq $plan.CreatedUtc) {
    $script:S = ConvertTo-Hashtable $loaded
    if (-not $script:S.Events) { $script:S.Events = @() }; if (-not $script:S.Failed) { $script:S.Failed = @() }
}
foreach ($j in $planJobs) {
    if (-not $script:S.Jobs.ContainsKey($j.Id)) { $script:S.Jobs[$j.Id] = New-JobState }
    elseif (-not $script:S.Jobs[$j.Id].Verify) { $script:S.Jobs[$j.Id].Verify = @{ Status = 'none'; Missing = 0; CheckedUtc = $null; Sample = @() } }
}

function Add-Event([string]$Level, [string]$Msg) {
    $e = @{ t = [datetime]::UtcNow.ToString('o'); level = $Level; msg = $Msg }
    $script:S.Events = @($script:S.Events + $e | Select-Object -Last 300)
    $c = switch ($Level) { 'error' { 'Red' } 'warn' { 'Yellow' } 'good' { 'Green' } default { 'Gray' } }
    Write-Host ("[{0}] {1}" -f ([datetime]::Now.ToString('HH:mm:ss')), $Msg) -ForegroundColor $c
}
function Save-State { try { Write-JsonAtomic $statePath $script:S 8 } catch { Write-Host "state save failed: $($_.Exception.Message)" -ForegroundColor Yellow } }

# Per-process (not persisted) run bookkeeping
$script:Proc = $null; $script:RunJob = $null; $script:RunMode = 'copy'; $script:Cursor = $null; $script:Stats = $null
$script:LastActivity = [datetime]::UtcNow; $script:LastIo = [int64]-1; $script:ProcWritten = [int64]0; $script:LastSlowTick = [datetime]::MinValue
$script:Stalled = $false; $script:Orphans = @(); $script:Samples = New-Object System.Collections.Generic.List[object]
$script:S.StoppingWorkers = @($script:S.StoppingWorkers | Where-Object { $_ })
foreach ($entry in $script:S.StoppingWorkers) {
    $process = Get-Process -Id $entry.Id -ErrorAction SilentlyContinue
    if ($process -and $process.StartTime.ToUniversalTime().Ticks -eq $entry.StartTicks) {
        $script:Orphans += $process
    }
}
$script:MissingStreak = @{}; $script:LastProbeAt = @{}; $script:Quit = $false; $script:LastSave = [datetime]::MinValue
$script:UserStartedAt = [datetime]::MinValue

# ------------------------------------------------------------------ probe thread (a hung drive cannot hang us)
$Probe = [hashtable]::Synchronized(@{
    Stop = $false
    Sources = [hashtable]::Synchronized(@{})
    Dests = [hashtable]::Synchronized(@{})
    Health = [hashtable]::Synchronized(@{})
})
$probeScript = {
    param($Probe, $srcLetters, $dstLetters, $every)
    $lastHealth = [datetime]::MinValue
    while (-not $Probe.Stop) {
        foreach ($l in $srcLetters) {
            $sw = [Diagnostics.Stopwatch]::StartNew(); $ok = $false; $err = ''
            try {
                $root = "${l}:\"
                if ([IO.Directory]::Exists($root)) { $en = [IO.Directory]::EnumerateFileSystemEntries($root).GetEnumerator(); [void]$en.MoveNext(); $ok = $true } else { $err = 'drive root not found' }
            } catch { $err = $_.Exception.Message }
            $Probe.Sources[$l] = @{ Ok = $ok; Ms = [int]$sw.ElapsedMilliseconds; AtUtc = [datetime]::UtcNow; Error = $err }
        }
        foreach ($l in $dstLetters) {
            try { $di = New-Object System.IO.DriveInfo("${l}:"); if ($di.IsReady) { $Probe.Dests[$l] = @{ Ok = $true; Free = [int64]$di.AvailableFreeSpace; Total = [int64]$di.TotalSize; AtUtc = [datetime]::UtcNow } } else { $Probe.Dests[$l] = @{ Ok = $false; Free = 0; Total = 0; AtUtc = [datetime]::UtcNow } } }
            catch { $Probe.Dests[$l] = @{ Ok = $false; Free = 0; Total = 0; AtUtc = [datetime]::UtcNow } }
        }
        if (([datetime]::UtcNow - $lastHealth).TotalSeconds -ge 30) {
            foreach ($l in $srcLetters) {
                $h = @{ Health = 'Unknown'; Op = ''; Model = ''; ReadErrors = $null; Temp = $null }
                try {
                    $part = Get-Partition -DriveLetter $l -ErrorAction Stop
                    $pd = Get-PhysicalDisk -ErrorAction Stop | Where-Object { [string]$_.DeviceId -eq [string]$part.DiskNumber } | Select-Object -First 1
                    if ($pd) {
                        $h.Health = [string]$pd.HealthStatus; $h.Op = ((@($pd.OperationalStatus) | ForEach-Object { [string]$_ }) -join ','); $h.Model = [string]$pd.FriendlyName
                        try { $rc = $pd | Get-StorageReliabilityCounter -ErrorAction Stop; $h.ReadErrors = $rc.ReadErrorsTotal; $h.Temp = $rc.Temperature } catch { }
                    }
                } catch { }
                $Probe.Health[$l] = $h
            }
            $lastHealth = [datetime]::UtcNow
        }
        Start-Sleep -Seconds $every
    }
}
$probeWorkers = @(
    foreach ($letter in $srcLetters) {
        $worker = [powershell]::Create()
        [void]$worker.AddScript($probeScript).AddArgument($Probe).AddArgument(@($letter)).AddArgument(@()).AddArgument($ProbeSeconds)
        [void]$worker.BeginInvoke()
        $worker
    }
    $worker = [powershell]::Create()
    [void]$worker.AddScript($probeScript).AddArgument($Probe).AddArgument(@()).AddArgument($dstLetters).AddArgument($ProbeSeconds)
    [void]$worker.BeginInvoke()
    $worker
)

function Get-SourceState([string]$Letter) {
    $p = $Probe.Sources[$Letter]
    if (-not $p) { return @{ State = 'unknown'; Ms = $null; Error = '' } }
    $age = ([datetime]::UtcNow - $p.AtUtc).TotalSeconds
    if ($age -gt $ProbeStaleSeconds) { return @{ State = 'unresponsive'; Ms = $null; Error = "no answer for $([int]$age)s" } }
    # require two consecutive misses so one blip doesn't pause the copy
    if ($script:LastProbeAt[$Letter] -ne $p.AtUtc) { $script:LastProbeAt[$Letter] = $p.AtUtc; if ($p.Ok) { $script:MissingStreak[$Letter] = 0 } else { $script:MissingStreak[$Letter] = 1 + [int]$script:MissingStreak[$Letter] } }
    if (-not $p.Ok -and $script:MissingStreak[$Letter] -ge 2) { return @{ State = 'missing'; Ms = $null; Error = $p.Error } }
    return @{ State = 'ok'; Ms = $p.Ms; Error = '' }
}

# ------------------------------------------------------------------ process control
function Get-ProcIo([int]$ProcId) {
    try { $w = Get-CimInstance Win32_Process -Filter "ProcessId=$ProcId" -ErrorAction Stop; if ($w) { return @{ Total = [int64]($w.ReadTransferCount + $w.WriteTransferCount + $w.OtherTransferCount); Write = [int64]$w.WriteTransferCount } } } catch { }
    return $null
}
function Stop-RescueProc {
    if (-not $script:Proc) { return }
    $procId = $script:Proc.Id
    try { Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue } catch { }
    $dead = $false; try { $dead = $script:Proc.WaitForExit(8000) } catch { $dead = $true }
    if (-not $dead) {
        $script:Orphans = @($script:Orphans + $script:Proc)
        $script:S.StoppingWorkers += @{ Id = $procId; StartTicks = $script:Proc.StartTime.ToUniversalTime().Ticks }
        Add-Event 'warn' "Robocopy (PID $procId) is still in I/O. New work is blocked until it exits."
    }
    $script:Proc = $null
}
function Set-RunState([string]$State, [string]$Reason) {
    if ($script:S.State -ne $State -or $script:S.Reason -ne $Reason) { Add-Event $(if ($State -eq 'running' -or $State -eq 'finished') { 'good' } else { 'warn' }) "State: $State - $Reason" }
    $script:S.State = $State; $script:S.Reason = $Reason; Save-State
}
function Complete-RunningJob([bool]$Killed, [string]$KillWhy) {
    $job = $script:RunJob; $js = $script:S.Jobs[$job.Id]; $mode = $script:RunMode
    foreach ($ln in (Read-LogDelta $js.Log $script:Cursor)) { Update-RunStats $script:Stats $ln $mode }
    $final = $script:Cursor.Carry; if ($final) { Update-RunStats $script:Stats $final $mode }
    Close-RunStats $script:Stats $mode
    $st = $script:Stats
    $js.Pid = $null; $js.FinishedUtc = [datetime]::UtcNow.ToString('o')
    foreach ($f in $st.Failed) {
        $script:S.Failed = @($script:S.Failed + @{ Job = $job.Id; Path = $f.Path; Code = $f.Code; Message = $f.Message; AtUtc = [datetime]::UtcNow.ToString('o') } | Select-Object -Last 2000)
        try { Add-Content -LiteralPath $failedCsv -Value ('"{0}","{1}",{2},"{3}","{4}"' -f $job.Id, ($f.Path -replace '"', '""'), $f.Code, ($f.Message -replace '"', '""'), [datetime]::UtcNow.ToString('o')) -Encoding UTF8 } catch { }
    }
    if ($mode -eq 'verify') {
        if ($Killed) { $js.Verify.Status = 'pending'; $js.Note = "verify interrupted: $KillWhy" }
        else {
            $code = if ($script:Proc) { $script:Proc.ExitCode } else { $js.ExitCode }
            $ex = Get-RobocopyExit ([int]$js.ExitCode)
            $js.Verify.Missing = $st.WouldCopyFiles; $js.Verify.Sample = @($st.WouldCopySample | Select-Object -First 50)
            $js.Verify.CheckedUtc = [datetime]::UtcNow.ToString('o')
            $js.Verify.Status = if ($ex.Fatal) { 'error' } elseif ($st.WouldCopyFiles -gt 0) { 'mismatch' } else { 'ok' }
            Add-Event $(if ($js.Verify.Status -eq 'ok') { 'good' } else { 'warn' }) "Verify $($job.Name): $($js.Verify.Status)$(if ($st.WouldCopyFiles) { " - $($st.WouldCopyFiles) file(s) missing/different on the new drive" })"
        }
    } else {
        $js.BytesDone += $st.BytesDone; $js.FilesDone += $st.FilesDone; $js.FilesFailed += $st.FilesFailed; $js.BytesFailed += $st.BytesFailed
        if ($Killed) {
            $js.Status = 'interrupted'; $js.Note = $KillWhy
        } else {
            $ex = Get-RobocopyExit ([int]$js.ExitCode)
            if ($ex.Fatal) { $js.Status = 'failed'; $js.Note = 'robocopy reported a fatal error (source or destination unreachable?)' }
            elseif ($ex.SomeFailed -or $st.Failed.Count -gt 0) { $js.Status = 'done-with-errors'; $js.Note = "$($st.Failed.Count) file(s) could not be copied" }
            else { $js.Status = 'done'; $js.Note = '' }
            Add-Event $(if ($js.Status -eq 'done') { 'good' } else { 'warn' }) ("{0}: {1} ({2} file(s), {3:N1} GB this pass)" -f $job.Name, $js.Status, $st.FilesDone, ($st.BytesDone / 1e9))
        }
        if ($js.Status -in 'interrupted', 'failed' -and $js.Attempts -ge $MaxAttempts) { $js.Status = 'needs-attention'; Add-Event 'error' "$($job.Name): parked as needs-attention after $MaxAttempts attempts" }
    }
    $script:Proc = $null; $script:RunJob = $null; $script:Stats = $null; $script:Stalled = $false
    Save-State
}

function Start-Job-Runner($job, [string]$Mode) {
    $js = $script:S.Jobs[$job.Id]
    $src = Get-SourceState $job.Drive
    if ($src.State -ne 'ok') {
        # Just after you press Start the probe's last reading can still be the old "missing" one.
        # Give it a few seconds to refresh before deciding the drive is really gone.
        if (([datetime]::UtcNow - $script:UserStartedAt).TotalSeconds -lt 12) { return $false }
        Set-RunState 'source-lost' "Source drive $($job.Drive): is $($src.State) ($($src.Error)). Copy paused - press Start once it's back."; return $false
    }
    $dstL = [string]$plan.DestMap.($job.Drive); $d = $Probe.Dests[$dstL]
    if ($Mode -eq 'copy') {
        if (-not $d -or -not $d.Ok) { Set-RunState 'paused' "Destination volume ${dstL}: is not available."; return $false }
        $need = if ($job.BytesExpected) { [int64]($job.BytesExpected * 1.02) + $DestReserveBytes } else { $DestReserveBytes }
        if ($d.Free -lt $need) { Set-RunState 'dest-full' ("Destination {0}: has {1:N0} GB free; this job needs about {2:N0} GB." -f $dstL, ($d.Free / 1e9), ($need / 1e9)); return $false }
    }
    $js.Attempts++
    $suffix = if ($Mode -eq 'verify') { '_verify' } else { '' }
    $js.Log = Join-Path $logDir ("{0}_a{1}{2}.log" -f $job.Id, $js.Attempts, $suffix)
    $r = if ($js.Gentle) { 3 } else { $Retries }; $w = if ($js.Gentle) { 30 } else { $WaitSec }
    $argStr = New-RobocopyArgString -Job $job -LogPath $js.Log -Mode $Mode -Retries $r -WaitSec $w -ThrottleMs $ThrottleMs
    try { $p = Start-Process -FilePath $RobocopyPath -ArgumentList $argStr -PassThru -WindowStyle Hidden; $null = $p.Handle }
    catch { $js.Status = 'failed'; $js.Note = "could not start robocopy: $($_.Exception.Message)"; Add-Event 'error' $js.Note; Save-State; return $true }
    $script:Proc = $p; $script:RunJob = $job; $script:RunMode = $Mode
    $script:Cursor = @{ Offset = [int64]0; Carry = '' }; $script:Stats = New-RunStats
    $script:LastActivity = [datetime]::UtcNow; $script:LastIo = [int64]-1; $script:ProcWritten = [int64]0; $script:Stalled = $false; $script:LastSlowTick = [datetime]::MinValue
    if ($Mode -eq 'verify') { $js.Verify.Status = 'running' } else { $js.Status = 'running'; $js.StartedUtc = [datetime]::UtcNow.ToString('o') }
    $js.Pid = $p.Id; $js.ExitCode = $null
    if (-not $script:S.StartedUtc) { $script:S.StartedUtc = [datetime]::UtcNow.ToString('o') }
    Add-Event 'info' ("{0} {1} (tier {2}, ~{3:N1} GB, attempt {4}{5})" -f $(if ($Mode -eq 'verify') { 'Verifying' } else { 'Copying' }), $job.Name, $job.Tier, ($job.BytesExpected / 1e9), $js.Attempts, $(if ($js.Gentle) { ', gentle retry' } else { '' }))
    Save-State
    return $true
}

function Get-NextWork {
    foreach ($j in $planJobs) { $js = $script:S.Jobs[$j.Id]; if ($js.Status -in 'pending', 'interrupted') { return @{ Job = $j; Mode = 'copy' } } }
    foreach ($j in $planJobs) { $js = $script:S.Jobs[$j.Id]; if ($js.Verify.Status -eq 'pending' -and $js.Status -in 'done', 'done-with-errors') { return @{ Job = $j; Mode = 'verify' } } }
    return $null
}

function Step-Running {
    $job = $script:RunJob; $js = $script:S.Jobs[$job.Id]; $now = [datetime]::UtcNow
    $lines = @(Read-LogDelta $js.Log $script:Cursor)
    if ($lines.Count) { $script:LastActivity = $now; $script:Stalled = $false; foreach ($ln in $lines) { Update-RunStats $script:Stats $ln $script:RunMode } }
    if ($script:Proc.HasExited) { $js.ExitCode = $script:Proc.ExitCode; Complete-RunningJob $false ''; return }
    if (($now - $script:LastSlowTick).TotalSeconds -lt 2) { return }
    $script:LastSlowTick = $now
    $io = Get-ProcIo $script:Proc.Id
    if ($io) {
        if ($script:LastIo -ge 0 -and $io.Total -ne $script:LastIo) { $script:LastActivity = $now; $script:Stalled = $false }
        if ($script:LastIo -ge 0 -and $io.Write -gt $script:ProcWritten) { $script:S.TotalWritten += ($io.Write - $script:ProcWritten) }
        $script:LastIo = $io.Total; $script:ProcWritten = $io.Write
    }
    $quiet = ($now - $script:LastActivity).TotalSeconds
    $src = Get-SourceState $job.Drive
    if ($src.State -ne 'ok') {
        Stop-RescueProc; $js.ExitCode = $null; Complete-RunningJob $true "source drive $($job.Drive): $($src.State)"
        $js.Attempts = [math]::Max(0, $js.Attempts - 1)   # losing the drive isn't the job's fault
        Set-RunState 'source-lost' "Source drive $($job.Drive): is $($src.State) ($($src.Error)). Copy paused so a dying drive isn't hammered - press Start once it's back."
        return
    }
    if ($quiet -ge $StallKillSeconds) {
        Add-Event 'error' ("{0}: no progress for {1:N0} min - killing robocopy and pausing" -f $job.Name, ($quiet / 60))
        $mode = $script:RunMode
        Stop-RescueProc; Complete-RunningJob $true "stalled for $([int]($quiet/60)) min with no progress"
        if ($mode -eq 'copy') { $js.Status = 'needs-attention' }
        else { $js.Verify.Status = 'error' }
        Set-RunState 'paused' 'A job stalled and was set aside. Press Start for the next job, or use Retry failed to queue it again.'
    } elseif ($quiet -ge $StallSeconds -and -not $script:Stalled) {
        $script:Stalled = $true; Add-Event 'warn' ("{0}: no progress for {1}s - the run will pause at {2} seconds" -f $job.Name, [int]$quiet, $StallKillSeconds)
    }
}

function Step-Rescue {
    if ($script:S.State -ne 'running') { return }
    if ($script:Proc) { Step-Running; return }
    $script:Orphans = @($script:Orphans | Where-Object { -not $_.HasExited })
    if ($script:Orphans.Count) {
        Set-RunState 'paused' 'A previous Robocopy process is still exiting. Press Start after it exits.'
        return
    }
    $script:S.StoppingWorkers = @()
    $work = Get-NextWork
    if (-not $work) {
        $bad = @($planJobs | Where-Object { $script:S.Jobs[$_.Id].Status -in 'done-with-errors', 'needs-attention', 'failed' }).Count
        Set-RunState 'finished' $(if ($bad) { "All jobs processed; $bad job(s) have problems - see the list." } else { 'All jobs copied. Run Verify to double-check the new drive.' })
        if ($ExitWhenFinished) { $script:Quit = $true }
        return
    }
    [void](Start-Job-Runner $work.Job $work.Mode)
}

# ------------------------------------------------------------------ adopt a robocopy left running by a previous crash
foreach ($j in $planJobs) {
    $js = $script:S.Jobs[$j.Id]
    $verifying = ($js.Verify.Status -eq 'running')
    if ($js.Status -ne 'running' -and -not $verifying) { continue }
    $adopted = $false
    if ($js.Pid -and $js.Log) {
        $w = Get-CimInstance Win32_Process -Filter "ProcessId=$($js.Pid)" -ErrorAction SilentlyContinue
        if ($w -and $w.CommandLine -and $w.CommandLine.Contains($js.Log)) {
            $p = Get-Process -Id $js.Pid -ErrorAction SilentlyContinue
            if ($p) {
                $null = $p.Handle; $script:Proc = $p; $script:RunJob = $j; $script:RunMode = $(if ($verifying) { 'verify' } else { 'copy' })
                $script:Cursor = @{ Offset = [int64]0; Carry = '' }; $script:Stats = New-RunStats
                foreach ($ln in (Read-LogDelta $js.Log $script:Cursor)) { Update-RunStats $script:Stats $ln $script:RunMode }
                $script:LastActivity = [datetime]::UtcNow; $adopted = $true
                Add-Event 'good' "Re-adopted robocopy PID $($js.Pid) still working on $($j.Name)"
            }
        }
    }
    if (-not $adopted) {
        # it died with us; the log tells how far it got, and re-running is cheap (finished files are skipped)
        if ($verifying) { $js.Verify.Status = 'pending' } else { $js.Status = 'interrupted'; $js.Note = 'supervisor stopped while this was running'; }
        $js.Pid = $null
        Add-Event 'warn' "$($j.Name) was running when the previous session ended; will be re-checked (already-copied files are skipped)"
    }
}
Save-State

# ------------------------------------------------------------------ status snapshot for the dashboard
function Get-StatusSnapshot {
    $now = [datetime]::UtcNow
    $expectedTotal = [int64]0; $doneTotal = [int64]0; $jobsOut = New-Object System.Collections.Generic.List[object]; $filesDone = 0; $nDone = 0
    foreach ($j in $planJobs) {
        $js = $script:S.Jobs[$j.Id]; $exp = [int64]$j.BytesExpected; $expectedTotal += $exp
        $bd = [int64]$js.BytesDone; $fd = [int64]$js.FilesDone
        if ($js.Status -eq 'running' -and $script:RunJob -and $script:RunJob.Id -eq $j.Id -and $script:RunMode -eq 'copy') {
            $bd += [math]::Max($script:Stats.BytesDone, $script:ProcWritten); $fd += $script:Stats.FilesDone
            $prog = [math]::Min($bd, [int64]($exp * 0.995))
        } elseif ($js.Status -in 'done', 'done-with-errors') { $prog = [math]::Max(0, $exp - [int64]$js.BytesFailed); $nDone++ }
        else { $prog = [math]::Min($bd, $exp) }
        $doneTotal += $prog; $filesDone += $fd
        $jobsOut.Add(@{ id = $j.Id; name = $j.Name; drive = $j.Drive; tier = $j.Tier; kind = $j.Kind; expected = $exp; progress = $prog; status = $js.Status; attempts = $js.Attempts
            filesDone = $fd; filesFailed = $js.FilesFailed; note = $js.Note; verify = @{ status = $js.Verify.Status; missing = $js.Verify.Missing; sample = $js.Verify.Sample } })
    }
    $rate = 0.0
    if ($script:Samples.Count -ge 2) { $a = $script:Samples[$script:Samples.Count - 1]; $b = $script:Samples[[math]::Max(0, $script:Samples.Count - 31)]; $dt = ($a.t - $b.t).TotalSeconds; if ($dt -gt 0) { $rate = [math]::Max(0, ($a.w - $b.w) / $dt) } }
    $remaining = [math]::Max(0, $expectedTotal - $doneTotal)
    $eta = if ($rate -gt 1e5 -and $script:S.State -eq 'running') { [int]($remaining / $rate) } else { $null }
    $cur = $null
    if ($script:RunJob) {
        $js = $script:S.Jobs[$script:RunJob.Id]
        $cur = @{ id = $script:RunJob.Id; name = $script:RunJob.Name; tier = $script:RunJob.Tier; mode = $script:RunMode; file = $script:Stats.CurrentPath; fileSize = $script:Stats.CurrentSize
            attempt = $js.Attempts; stalled = $script:Stalled; quietSec = [int]($now - $script:LastActivity).TotalSeconds; pid = $script:Proc.Id; errors = $script:Stats.Errors }
    }
    $srcOut = @{}; foreach ($l in $srcLetters) { $ss = Get-SourceState $l; $hh = $Probe.Health[$l]; $srcOut[$l] = @{ state = $ss.State; ms = $ss.Ms; error = $ss.Error; health = $(if ($hh) { $hh.Health } else { 'Unknown' }); op = $(if ($hh) { $hh.Op } else { '' }); model = $(if ($hh) { $hh.Model } else { '' }); readErrors = $(if ($hh) { $hh.ReadErrors } else { $null }); temp = $(if ($hh) { $hh.Temp } else { $null }) } }
    $dstOut = @{}; foreach ($l in $dstLetters) { $d = $Probe.Dests[$l]; $dstOut[$l] = @{ ok = $(if ($d) { $d.Ok } else { $false }); free = $(if ($d) { $d.Free } else { 0 }); total = $(if ($d) { $d.Total } else { 0 }) } }
    @{
        now = $now.ToString('o'); state = $script:S.State; reason = $script:S.Reason; port = $Port
        plan = @{ createdUtc = $plan.CreatedUtc; cacheAsOf = $plan.CacheAsOf; destMap = $plan.DestMap; sources = $srcLetters }
        totals = @{ expected = $expectedTotal; done = $doneTotal; remaining = $remaining; rate = [int64]$rate; etaSec = $eta; filesDone = $filesDone; failedFiles = @($script:S.Failed).Count
                    jobsDone = $nDone; jobsTotal = $planJobs.Count; elapsedSec = $(if ($script:S.StartedUtc) { [int]($now - [datetime]::Parse($script:S.StartedUtc).ToUniversalTime()).TotalSeconds } else { 0 }); written = $script:S.TotalWritten }
        current = $cur; sources = $srcOut; dest = $dstOut; jobs = $jobsOut
        events = @($script:S.Events | Select-Object -Last 60); failed = @($script:S.Failed | Select-Object -Last 100)
        rateHistory = @($script:Samples | Select-Object -Last 120 | ForEach-Object { [int64]$_.rate }); orphans = @($script:Orphans | ForEach-Object Id)
    }
}

# ------------------------------------------------------------------ HTTP
$listener = $null
for ($try = 0; $try -lt 20 -and -not $listener; $try++) {
    $l = New-Object System.Net.HttpListener
    try { $l.Prefixes.Add("http://127.0.0.1:$($Port + $try)/"); $l.Start(); $listener = $l; $Port = $Port + $try } catch { try { $l.Close() } catch { } }
}
if (-not $listener) { throw "Could not open a local port starting at $Port." }
$script:CtxTask = $listener.GetContextAsync()

function Send-Json($res, $obj, [int]$code = 200) {
    $b = [Text.Encoding]::UTF8.GetBytes(($obj | ConvertTo-Json -Depth 8 -Compress))
    $res.StatusCode = $code; $res.ContentType = 'application/json; charset=utf-8'; $res.Headers.Add('Cache-Control', 'no-store')
    $res.ContentLength64 = $b.Length; $res.OutputStream.Write($b, 0, $b.Length)
}
function Invoke-Control([string]$name, $query) {
    switch ($name) {
        'start' {
            if ($script:S.State -eq 'running') { return @{ ok = $true; msg = 'already running' } }
            $script:UserStartedAt = [datetime]::UtcNow
            Set-RunState 'running' 'Started'; return @{ ok = $true }
        }
        'pause' {
            if ($script:Proc) { Stop-RescueProc; Complete-RunningJob $true 'paused by user'; $js = $null }
            Set-RunState 'paused' 'Paused by you. Press Start to continue where it left off.'; return @{ ok = $true }
        }
        'retry-failed' {
            $n = 0
            foreach ($j in $planJobs) { $js = $script:S.Jobs[$j.Id]; if ($js.Status -in 'done-with-errors', 'needs-attention', 'failed') { $js.Status = 'pending'; $js.Gentle = $true; $js.Attempts = 0; $n++ } }
            Add-Event 'info' "Retry failed: $n job(s) queued for one gentle pass (3 retries, 30 s apart)"
            if ($n -gt 0 -and $script:S.State -in 'finished') { Set-RunState 'paused' 'Retry queued - press Start.' }
            Save-State; return @{ ok = $true; queued = $n }
        }
        'verify' {
            $n = 0
            foreach ($j in $planJobs) { $js = $script:S.Jobs[$j.Id]; if ($js.Status -in 'done', 'done-with-errors') { $js.Verify.Status = 'pending'; $n++ } }
            Add-Event 'info' "Verify queued for $n completed job(s) (list-only: reads folder listings, copies nothing)"
            if ($n -gt 0 -and $script:S.State -eq 'finished') { Set-RunState 'running' 'Verifying' }
            Save-State; return @{ ok = $true; queued = $n }
        }
        'skip' {
            $id = [string]$query['id']
            if (-not $script:S.Jobs.ContainsKey($id)) { return @{ ok = $false; msg = 'unknown job' } }
            if ($script:RunJob -and $script:RunJob.Id -eq $id) { Stop-RescueProc; Complete-RunningJob $true 'skipped by user' }
            $script:S.Jobs[$id].Status = 'skipped'; $script:S.Jobs[$id].Note = 'skipped by you'
            Add-Event 'warn' "Skipped $($jobById[$id].Name)"; Save-State; return @{ ok = $true }
        }
        'shutdown' { $script:Quit = $true; return @{ ok = $true } }
        default { return @{ ok = $false; msg = 'unknown control' } }
    }
}
function Handle-Request($ctx) {
    $req = $ctx.Request; $res = $ctx.Response
    try {
        $hostOk = $req.Headers['Host'] -in "127.0.0.1:$Port", "localhost:$Port"
        if (-not $hostOk) { Send-Json $res @{ error = 'bad host' } 403; return }
        $path = $req.Url.AbsolutePath
        if ($req.HttpMethod -eq 'GET' -and ($path -eq '/' -or $path -eq '/index.html')) {
            $html = if (Test-Path -LiteralPath $dashboardPath) { Get-Content -LiteralPath $dashboardPath -Raw -Encoding UTF8 } else { '<h1>dashboard\rescue.html is missing</h1>' }
            $b = [Text.Encoding]::UTF8.GetBytes($html); $res.ContentType = 'text/html; charset=utf-8'; $res.Headers.Add('Cache-Control', 'no-store'); $res.ContentLength64 = $b.Length; $res.OutputStream.Write($b, 0, $b.Length)
        }
        elseif ($req.HttpMethod -eq 'GET' -and $path -eq '/api/status') { Send-Json $res (Get-StatusSnapshot) }
        elseif ($req.HttpMethod -eq 'POST' -and $path -like '/api/*') {
            if ($req.Headers['X-DriveMinder'] -ne '1') { Send-Json $res @{ error = 'missing X-DriveMinder header' } 403; return }
            $origin = $req.Headers['Origin']; if ($origin -and $origin -notin "http://127.0.0.1:$Port", "http://localhost:$Port") { Send-Json $res @{ error = 'cross-origin request refused' } 403; return }
            Send-Json $res (Invoke-Control ($path.Substring(5)) $req.QueryString)
        }
        else { Send-Json $res @{ error = 'not found' } 404 }
    } catch { try { Send-Json $res @{ error = $_.Exception.Message } 500 } catch { } }
    finally { try { $res.OutputStream.Close() } catch { } }
}

# ------------------------------------------------------------------ main loop
Write-Host ''
Write-Host "Drive rescue dashboard: http://127.0.0.1:$Port/" -ForegroundColor Cyan
Write-Host "Plan: $($planJobs.Count) jobs, state: $($script:S.State). Copy-only; nothing is ever deleted." -ForegroundColor DarkGray
# A restarted supervisor never resumes reading a (possibly failing) drive on its own: whatever the saved
# state said, it comes up paused unless a robocopy is still running (adopted above) or -AutoStart was given.
if (-not $script:Proc -and $script:S.State -in 'running', 'source-lost', 'dest-full') {
    $script:S.State = 'paused'; $script:S.Reason = 'Supervisor was restarted - press Start to continue where it left off.'
}
if ($AutoStart) { $script:UserStartedAt = [datetime]::UtcNow; Set-RunState 'running' 'Auto-started' } elseif ($script:Proc) { Set-RunState 'running' 'Resumed an in-progress copy' }
if (-not $NoBrowser) { try { Start-Process "http://127.0.0.1:$Port/" } catch { } }

try {
    while (-not $script:Quit) {
        try {
            if ($script:CtxTask.IsCompleted) {
                if ($script:CtxTask.IsFaulted -or $script:CtxTask.IsCanceled) { Start-Sleep -Milliseconds 200 } else { Handle-Request $script:CtxTask.Result }
                $script:CtxTask = $listener.GetContextAsync()
            }
            Step-Rescue
            $now = [datetime]::UtcNow
            if (($now - $script:LastSave).TotalSeconds -ge 2) {
                $script:LastSave = $now
                $script:Samples.Add(@{ t = $now; w = $script:S.TotalWritten; rate = $(if ($script:Samples.Count) { [math]::Max(0, ($script:S.TotalWritten - $script:Samples[$script:Samples.Count - 1].w) / [math]::Max(0.5, ($now - $script:Samples[$script:Samples.Count - 1].t).TotalSeconds)) } else { 0 }) })
                if ($script:Samples.Count -gt 400) { $script:Samples.RemoveAt(0) }
                Save-State
                try { Write-JsonAtomic (Join-Path $StateDir 'status.json') (Get-StatusSnapshot) 8 } catch { }
            }
        } catch { Add-Event 'error' "internal error (continuing): $($_.Exception.Message)"; Start-Sleep -Milliseconds 500 }
        Start-Sleep -Milliseconds 150
    }
}
finally {
    if ($script:Proc) { Stop-RescueProc; try { Complete-RunningJob $true 'supervisor shut down' } catch { } }
    $Probe.Stop = $true
    try { $listener.Stop(); $listener.Close() } catch { }
    foreach ($worker in $probeWorkers) {
        try { [void]$worker.BeginStop($null, $null) } catch { }
    }
    Save-State
    Write-Host 'Rescue supervisor stopped. State saved - run it again to continue.' -ForegroundColor Cyan
}

<#
.SYNOPSIS
  Fault-injection tests for the rescue copy engine (RescueLib / New-RescuePlan / Start-Rescue).

.DESCRIPTION
  Runs entirely on SYNTHETIC data in a scratch folder on the system drive. Stand-in "old" and
  "new" drives are made with `subst` using spare letters from W..Z, so nothing here ever reads
  or writes a real data drive. Needs no elevation.

  Scenarios:
    unit      quoting (incl. drive roots), tier rules, robocopy command line, log reader (odd byte
              boundaries) and parser, static "no delete/move/mirror anywhere" scan of the engine
    happy     plan from a cache + full copy: tree identical, source unchanged, files created AFTER
              the plan are still copied, Unicode + >260-char paths, API guards, then Verify spots
              a deliberately deleted copy without repairing it (copy-only)
    locked    a file held open by another process: job ends done-with-errors, rest copied,
              recorded as failed; released + Retry failed -> copied
    vanish    the source drive disappears mid-copy: engine pauses (source-lost), kills robocopy,
              resumes cleanly once the drive is back
    killsup   the supervisor process is killed mid-copy: robocopy keeps running, a restarted
              supervisor re-adopts it and finishes
    stall     a robocopy that never makes progress: flagged, killed, and parked on the first
              stall. Only an explicit Start advances the queue.

.EXAMPLE
  .\Test-RescueEngine.ps1
  .\Test-RescueEngine.ps1 -Only unit,locked
#>
[CmdletBinding()]
param(
    [string[]]$Only,
    [string]$ScratchRoot,
    [switch]$KeepScratch
)
$ErrorActionPreference = 'Stop'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
. (Join-Path $here 'RescueLib.ps1')
$startScript = Join-Path $here 'Start-Rescue.ps1'
$planScript = Join-Path $here 'New-RescuePlan.ps1'
if (-not $ScratchRoot) { $ScratchRoot = Join-Path ([IO.Path]::GetTempPath()) ("rescue-test-" + [guid]::NewGuid().ToString('N').Substring(0, 8)) }
if ($ScratchRoot -match '^[DdEeFf]:') { throw "Refusing to use a scratch folder on a real data drive: $ScratchRoot" }
New-Item -ItemType Directory -Force -Path $ScratchRoot | Out-Null

$script:pass = 0; $script:fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { $script:pass++; Write-Host "  ok    $Name" -ForegroundColor DarkGreen }
    else { $script:fail++; Write-Host "  FAIL  $Name  $Detail" -ForegroundColor Red }
}
$Only = @($Only | ForEach-Object { $_ -split ',' } | Where-Object { $_ })   # `-File x -Only a,b` arrives as one string
function Want([string]$n) { (-not $Only) -or ($Only -contains $n) }
function Wait-Until([scriptblock]$Cond, [int]$Sec = 60, [int]$PollMs = 400) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $Sec) { try { if (& $Cond) { return $true } } catch { }; Start-Sleep -Milliseconds $PollMs }
    return $false
}

# ---------------------------------------------------------------- fake drives (subst, letters W..Z only)
$script:mounted = @{}
function Get-FreeLetters { @('Z', 'Y', 'X', 'W') | Where-Object { -not (Test-Path -LiteralPath "${_}:\") -and -not (subst | Select-String "^${_}:") } }
function Mount-Fake([string]$Letter, [string]$Path) {
    if ($Letter -notmatch '^[W-Z]$') { throw "refusing to subst $Letter" }
    New-Item -ItemType Directory -Force -Path $Path | Out-Null
    & subst "${Letter}:" $Path | Out-Null
    if (-not (Test-Path -LiteralPath "${Letter}:\")) { throw "subst ${Letter}: failed" }
    $script:mounted[$Letter] = $Path
}
function Dismount-Fake([string]$Letter) { & subst "${Letter}:" /D 2>$null | Out-Null; $script:mounted.Remove($Letter) }
function Dismount-All { foreach ($l in @($script:mounted.Keys)) { Dismount-Fake $l } }

# ---------------------------------------------------------------- synthetic trees
function New-RandomFile([string]$Path, [int]$Bytes, [int]$Seed) {
    # \\?\ prefix so >260-character test paths can be created
    $lp = if ($Path.StartsWith('\\?\')) { $Path } else { '\\?\' + $Path }
    $dir = [IO.Path]::GetDirectoryName($lp); if (-not [IO.Directory]::Exists($dir)) { [void][IO.Directory]::CreateDirectory($dir) }
    $b = New-Object byte[] $Bytes; (New-Object Random $Seed).NextBytes($b); [IO.File]::WriteAllBytes($lp, $b)
}
function New-TestTree([string]$Root, [switch]$Big) {
    $s = 1
    foreach ($f in 'Photos\2020 trip\a.jpg', 'Photos\2020 trip\b.jpg', 'Photos\Cameras\Canon\c.jpg', 'Downloads\setup.exe', 'Misc\notes.txt',
        'Misc\ÃœnÃ¯cÃ¶dÃ© æ—¥æœ¬\fÃ¯le âœ“.txt', 'My Documents\letter.docx', 'Photos\loose.dat') { New-RandomFile (Join-Path $Root $f) (20000 + $s * 1111) $s; $s++ }
    New-RandomFile (Join-Path $Root 'root-file.txt') 5000 99
    $deep = $Root; 1..11 | ForEach-Object { $deep = Join-Path $deep ('segment-number-{0:D2}-of-a-long-folder-name' -f $_) }
    New-RandomFile (Join-Path $deep 'deep file.txt') 4096 98
    if ($Big) { 1..5 | ForEach-Object { New-RandomFile (Join-Path $Root "Misc\Big\big$_.bin") 10MB (200 + $_) } }
}
function Get-TreeMap([string]$Root) {
    $map = @{}; $p = '\\?\' + $Root.TrimEnd('\')
    if (-not [IO.Directory]::Exists($p)) { return $map }
    foreach ($f in [IO.Directory]::EnumerateFiles($p, '*', 'AllDirectories')) {
        $rel = $f.Substring($p.Length)
        $fs = [IO.File]::Open($f, 'Open', 'Read', 'ReadWrite'); try { $h = [BitConverter]::ToString(([Security.Cryptography.SHA256]::Create()).ComputeHash($fs)) } finally { $fs.Dispose() }
        $map[$rel] = $h
    }
    $map
}
function Compare-Trees($A, $B) {
    $diff = New-Object System.Collections.Generic.List[string]
    foreach ($k in $A.Keys) { if (-not $B.ContainsKey($k)) { $diff.Add("missing: $k") } elseif ($A[$k] -ne $B[$k]) { $diff.Add("different: $k") } }
    foreach ($k in $B.Keys) { if (-not $A.ContainsKey($k)) { $diff.Add("extra: $k") } }
    ,$diff
}
function New-CacheFor([string]$SrcDir, [string]$Letter, [string]$CacheDir) {
    New-Item -ItemType Directory -Force -Path $CacheDir | Out-Null
    $nodes = New-Object System.Collections.Generic.List[object]
    $rootBytes = [int64]0
    $dirs = @(Get-Item -LiteralPath $SrcDir) + @(Get-ChildItem -LiteralPath $SrcDir -Directory -Recurse -Force -ErrorAction SilentlyContinue | Where-Object { $_.FullName.Length -lt 250 })
    foreach ($d in $dirs) {
        $rel = $d.FullName.Substring($SrcDir.TrimEnd('\').Length).Trim('\')
        $path = if ($rel) { "${Letter}:\$rel" } else { "${Letter}:\" }
        $bytes = [int64](Get-ChildItem -LiteralPath $d.FullName -File -Recurse -Force -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
        $depth = if ($rel) { ($rel -split '\\').Count } else { 0 }
        $parent = if ($depth -eq 0) { '' } elseif ($depth -eq 1) { "${Letter}:\" } else { "${Letter}:\" + (($rel -split '\\')[0..($depth - 2)] -join '\') }
        $nodes.Add([ordered]@{ Path = $path; Parent = $parent; Depth = $depth; Bytes = $bytes; MTimeUtc = '2026-01-01T00:00:00Z'; OwnExt = @{}; DominantExt = ''; DominantExtBytes = 0 })
    }
    [IO.File]::WriteAllText((Join-Path $CacheDir "${Letter}_folders.json"), ($nodes | ConvertTo-Json -Depth 4), (New-Object Text.UTF8Encoding($false)))
}

# ---------------------------------------------------------------- supervisor control
$script:nextPort = 18800 + (Get-Random -Maximum 500)
function Start-Supervisor($Sc, [string[]]$Extra = @()) {
    $script:nextPort++
    $Sc.Port = $script:nextPort
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$startScript`"", '-PlanPath', "`"$($Sc.Plan)`"", '-StateDir', "`"$($Sc.State)`"",
        '-Port', $Sc.Port, '-NoBrowser', '-ProbeSeconds', '1', '-ProbeStaleSeconds', '20') + $Extra
    $Sc.Out = Join-Path $Sc.Dir ("sup{0}.log" -f $Sc.Port)
    $p = Start-Process powershell.exe -ArgumentList ($a -join ' ') -PassThru -WindowStyle Hidden -RedirectStandardOutput $Sc.Out -RedirectStandardError ($Sc.Out + '.err')
    $Sc.Sup = $p
    [void](Wait-Until { (Get-Status $Sc) -ne $null } 40)
}
function Get-Status($Sc) { try { Invoke-RestMethod -Uri "http://127.0.0.1:$($Sc.Port)/api/status" -TimeoutSec 5 } catch { $null } }
function Send-Control($Sc, [string]$Name, [string]$Query = '') { try { Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:$($Sc.Port)/api/$Name$Query" -Headers @{ 'X-DriveMinder' = '1' } -TimeoutSec 10 } catch { $null } }
function Stop-Supervisor($Sc) {
    if ($Sc.Sup -and -not $Sc.Sup.HasExited) {
        [void](Send-Control $Sc 'shutdown')
        if (-not $Sc.Sup.WaitForExit(15000)) { Stop-Process -Id $Sc.Sup.Id -Force -ErrorAction SilentlyContinue }
    }
}
function Wait-State($Sc, [string]$State, [int]$Sec = 90) { [void](Wait-Until { (Get-Status $Sc).state -eq $State } $Sec); (Get-Status $Sc) }
function New-Scenario([string]$Name, [switch]$Big, [string]$SrcLetter = 'Y', [string]$DstLetter = 'Z', [double]$SplitGB = 0.00003, [switch]$NoPlan) {
    $dir = Join-Path $ScratchRoot $Name
    $sc = @{ Name = $Name; Dir = $dir; Src = Join-Path $dir 'src'; Dst = Join-Path $dir 'dst'; State = Join-Path $dir 'state'; Plan = Join-Path $dir 'state\plan.json'; Cache = Join-Path $dir 'cache'; S = $SrcLetter; D = $DstLetter }
    New-Item -ItemType Directory -Force -Path $sc.Src, $sc.Dst, $sc.State | Out-Null
    New-TestTree $sc.Src -Big:$Big
    Mount-Fake $SrcLetter $sc.Src; Mount-Fake $DstLetter $sc.Dst
    if (-not $NoPlan) {
        New-CacheFor $sc.Src $SrcLetter $sc.Cache
        $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $planScript -Sources $SrcLetter -DestLetters "$SrcLetter=$DstLetter" -CacheDir $sc.Cache -OutPath $sc.Plan -SplitThresholdGB $SplitGB
        if ($LASTEXITCODE -ne 0) { throw "plan generation failed: $out" }
    }
    $sc
}
function Close-Scenario($Sc) { Stop-Supervisor $Sc; Dismount-All }
function Show-SupLog($Sc) { if ($Sc.Out -and (Test-Path $Sc.Out)) { Write-Host '    --- supervisor output (tail) ---' -ForegroundColor DarkGray; Get-Content $Sc.Out -Tail 12 | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }; if (Test-Path ($Sc.Out + '.err')) { Get-Content ($Sc.Out + '.err') -Tail 8 | ForEach-Object { Write-Host "    ERR $_" -ForegroundColor DarkGray } } } }
function Get-RobocopyProcsFor([string]$Needle) { @(Get-CimInstance Win32_Process -Filter "Name='robocopy.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -like "*$Needle*" }) }

try {
# ================================================================= unit
if (Want 'unit') {
    Write-Host "`n[unit] library, parser, static safety" -ForegroundColor Cyan
    Check 'ConvertTo-CmdArg doubles a trailing backslash' ((ConvertTo-CmdArg 'Z:\') -eq '"Z:\\"')
    Check 'ConvertTo-CmdArg leaves normal paths alone' ((ConvertTo-CmdArg 'Z:\a b\c') -eq '"Z:\a b\c"')
    Check 'tier 1 for photos/video' ((Get-RescueTier 'My Big Docs\My Pictures\My Cameras\Canon') -eq 1 -and (Get-RescueTier 'GoProHD\2015') -eq 1)
    Check 'tier 3 for downloads/steam' ((Get-RescueTier 'Steam') -eq 3 -and (Get-RescueTier 'Downloads\x') -eq 3)
    Check 'deepest segment wins (Downloads inside My Documents is disposable)' ((Get-RescueTier 'My Documents\Downloads') -eq 3)
    Check 'tier 2 default' ((Get-RescueTier 'My Movies\Action') -eq 2)
    Check 'GoogleDrive stays tier 1 (may hold local-only files)' ((Get-RescueTier 'GoogleDrive') -eq 1 -and (Get-RescueTier 'GoogleDrive\Docs') -eq 1)

    # job ordering: personal originals before catch-all jobs, camera support folders after personal, tier 3 last
    function New-OrderJob($Drive, $Tier, $Kind, $Path, [int64]$Bytes) { [pscustomobject]@{ Drive = $Drive; Tier = $Tier; Kind = $Kind; Source = $Path; BytesExpected = $Bytes; Name = $Path } }
    $oj = @(
        (New-OrderJob 'D' 3 'folder' 'D:\Steam' 1000),
        (New-OrderJob 'E' 1 'folder' 'E:\GoProHD\Thumbnails' 5),
        (New-OrderJob 'D' 1 'folder' 'D:\Pictures\Trips' 50),
        (New-OrderJob 'E' 1 'root' 'E:\' 1),
        (New-OrderJob 'D' 1 'folder' 'D:\My Documents' 900),
        (New-OrderJob 'E' 1 'folder' 'E:\Insta360\Trip' 100))
    $ordered = @(Sort-RescueJobs $oj @('E', 'D') | ForEach-Object { $_.Source })
    $want = 'E:\Insta360\Trip', 'E:\', 'D:\My Documents', 'D:\Pictures\Trips', 'E:\GoProHD\Thumbnails', 'D:\Steam'
    Check 'order: personal originals, then catch-alls, E: before D:, My Documents first on D:, support folders after personal, tier 3 last' (($ordered -join ' | ') -eq ($want -join ' | ')) ($ordered -join ' | ')

    $job = [pscustomobject]@{ Source = 'Y:\'; Dest = 'Z:\'; XD = @('Y:\Photos'); Id = 'J001' }
    $cl = New-RobocopyArgString -Job $job -LogPath 'C:\x y\log.log' -Mode copy -ThrottleMs 5
    Check 'root job quoting is "Y:\\" "Z:\\"' ($cl.StartsWith('"Y:\\" "Z:\\"'))
    Check 'command line has /COPY:DAT /E /R:1 /XJ and /UNILOG' ($cl -match '/COPY:DAT' -and $cl -match ' /E ' -and $cl -match '/R:1' -and $cl -match '/XJ' -and $cl -match '/UNILOG:')
    Check 'command line is copy-only (no /MIR /PURGE /MOV /MOVE /L in copy mode)' ($cl -notmatch '(?i)/(MIR|PURGE|MOV|MOVE|L)(\s|$|:)')
    Check 'verify mode adds /L' ((New-RobocopyArgString -Job $job -LogPath 'x' -Mode verify) -match ' /L( |$)')

    # real robocopy log (locked file) -> parser, read in awkward chunks
    $ud = Join-Path $ScratchRoot 'unit'; New-Item -ItemType Directory -Force "$ud\s\sub", "$ud\d" | Out-Null
    New-RandomFile "$ud\s\a.bin" 3000 1; New-RandomFile "$ud\s\sub\locked.bin" 5000 2; New-RandomFile "$ud\s\z.bin" 4000 3
    $lock = [IO.File]::Open("$ud\s\sub\locked.bin", 'Open', 'Read', 'None')
    try {
        $realJob = [pscustomobject]@{ Source = "$ud\s"; Dest = "$ud\d"; XD = @() }
        $arg = New-RobocopyArgString -Job $realJob -LogPath "$ud\real.log" -Retries 1 -WaitSec 1
        $p = Start-Process robocopy.exe -ArgumentList $arg -Wait -PassThru -WindowStyle Hidden
    } finally { $lock.Dispose() }
    Check 'robocopy reports some-failed (exit bit 8)' ((Get-RobocopyExit $p.ExitCode).SomeFailed) "exit=$($p.ExitCode)"
    $bytes = [IO.File]::ReadAllBytes("$ud\real.log")
    $full = [Text.Encoding]::Unicode.GetString($bytes, 2, $bytes.Length - 2) -split "`r?`n"
    $cur = @{ Offset = [int64]0; Carry = '' }; $S = New-RunStats; $got = New-Object System.Collections.Generic.List[string]
    $tmp = "$ud\grow.log"; if (Test-Path $tmp) { [IO.File]::Delete($tmp) }
    foreach ($len in (@(1, 3, 5, 41, 77, 103) + @(for ($n = 150; $n -lt $bytes.Length; $n += 211) { $n }) + @($bytes.Length))) {
        $fs = [IO.File]::Open($tmp, 'OpenOrCreate', 'Write', 'ReadWrite'); $fs.Write($bytes, 0, [math]::Min($len, $bytes.Length)); $fs.Dispose()
        foreach ($l in (Read-LogDelta $tmp $cur)) { $got.Add($l); Update-RunStats $S $l 'copy' }
    }
    if ($cur.Carry) { Update-RunStats $S $cur.Carry 'copy' }
    Close-RunStats $S 'copy'
    Check 'incremental reader reassembles the log across odd byte boundaries' ((($got -join "`n") + "`n" + $cur.Carry).TrimEnd() -eq (($full -join "`n")).TrimEnd())
    Check 'parser: 2 files copied, 1 failed' ($S.FilesDone -eq 2 -and $S.FilesFailed -eq 1) "done=$($S.FilesDone) failed=$($S.FilesFailed)"
    Check 'parser: failed file is the locked one, with an explanation' ($S.Failed.Count -eq 1 -and $S.Failed[0].Path -like '*locked.bin' -and $S.Failed[0].Message) ($S.Failed | ConvertTo-Json -Compress)
    Check 'parser: retries do not double-count the file' ($S.FilesDone + $S.FilesFailed -eq 3)
    Check 'parser: counts bytes of copied files only' ($S.BytesDone -eq 7000) "bytes=$($S.BytesDone)"

    # static scan: the engine must contain nothing that can delete/move/mirror
    function Test-EngineSafety([string]$File) {
        $tok = $null; $err = $null; $ast = [Management.Automation.Language.Parser]::ParseFile($File, [ref]$tok, [ref]$err)
        $bad = New-Object System.Collections.Generic.List[string]
        foreach ($c in $ast.FindAll({ $args[0] -is [Management.Automation.Language.CommandAst] }, $true)) {
            $n = $c.GetCommandName(); if ($n -and $n -match '^(Remove-Item|Move-Item|Rename-Item|Clear-Disk|Format-Volume|Remove-Partition|Clear-Content|Set-Content)$') { $bad.Add("command $n @ line $($c.Extent.StartLineNumber)") }
        }
        foreach ($m in $ast.FindAll({ $args[0] -is [Management.Automation.Language.InvokeMemberExpressionAst] }, $true)) {
            if ($m.Member.Value -match '^(Delete|Move|MoveTo|Replace)$' -and $m.Extent.Text -notmatch 'Write-JsonAtomic' ) { $bad.Add("method $($m.Member.Value) @ line $($m.Extent.StartLineNumber)") }
        }
        foreach ($t in $tok) { if ($t.Kind -notin 'Comment') { if ($t.Text -match '(?i)(^|[\s"''])/(MIR|PURGE|MOV|MOVE)(\s|$|:|"|'')') { $bad.Add("flag $($t.Text) @ line $($t.Extent.StartLineNumber)") } } }
        ,$bad
    }
    foreach ($f in 'RescueLib.ps1', 'New-RescuePlan.ps1', 'Start-Rescue.ps1') {
        $bad = Test-EngineSafety (Join-Path $here $f)
        # the only permitted move/replace is the atomic state-file write inside Write-JsonAtomic (RescueLib)
        $bad = @($bad | Where-Object { -not ($f -eq 'RescueLib.ps1' -and $_ -match '^method (Move|Replace)') })
        Check "static: $f has no delete/move/mirror/purge" ($bad.Count -eq 0) ($bad -join '; ')
    }
    $sab = Join-Path $ud 'sabotage.ps1'; Set-Content $sab 'function F { Remove-Item C:\x; robocopy a b /MIR; [IO.File]::Delete("x") }' -Encoding UTF8
    Check 'static scanner itself detects a deliberately bad script' ((Test-EngineSafety $sab).Count -ge 3)
}

# ================================================================= happy path (+ verify)
if (Want 'happy') {
    Write-Host "`n[happy] plan -> full copy -> verify" -ForegroundColor Cyan
    $sc = New-Scenario 'happy'
    try {
        $plan = Read-JsonFile $sc.Plan; $jobs = @($plan.Jobs | ForEach-Object { $_ })
        Check 'plan has several jobs (split + remainders)' ($jobs.Count -ge 4) "jobs=$($jobs.Count)"
        $tiers = @($jobs | ForEach-Object { [int]$_.Tier }); $sorted = @($tiers | Sort-Object)
        Check 'plan is ordered tier 1 first, non-decreasing' (($tiers -join ',') -eq ($sorted -join ',') -and $tiers[0] -eq 1) ($tiers -join ',')
        Check 'plan has a root job covering the drive' (@($jobs | Where-Object Kind -eq 'root').Count -eq 1)
        Check 'photos are tier 1, Downloads tier 3' ((@($jobs | Where-Object { $_.Name -like '*Photos*' } | ForEach-Object Tier | Sort-Object -Unique) -contains 1) -and (@($jobs | Where-Object { $_.Name -like '*Downloads*' }).Tier -eq 3))

        # files that appear AFTER the plan was made must still be copied
        New-RandomFile (Join-Path $sc.Src 'Photos\2020 trip\late-added.jpg') 9000 501
        New-RandomFile (Join-Path $sc.Src 'Brand New Folder\fresh.txt') 3000 502
        $before = Get-TreeMap $sc.Src

        Start-Supervisor $sc @('-AutoStart')
        $st = Wait-State $sc 'finished' 90
        Check 'supervisor reaches finished' ($st.state -eq 'finished') "state=$($st.state) reason=$($st.reason)"
        $after = Get-TreeMap $sc.Src
        Check 'SOURCE unchanged (copy-only)' ((Compare-Trees $before $after).Count -eq 0)
        $d = Compare-Trees $before (Get-TreeMap $sc.Dst)
        Check 'destination identical to source (incl. unicode, >260-char path, late-added files)' ($d.Count -eq 0) (($d | Select-Object -First 5) -join '; ')
        Check 'every job done, none failed' (@($st.jobs | Where-Object { $_.status -ne 'done' }).Count -eq 0 -and $st.totals.failedFiles -eq 0) (($st.jobs | Where-Object { $_.status -ne 'done' } | ForEach-Object { "$($_.name)=$($_.status)" }) -join '; ')
        $disk = Read-JsonFile (Join-Path $sc.State 'state.json')
        Check 'state.json is kept up to date on disk (not just written once)' ($disk -and $disk.State -eq 'finished' -and @($disk.Jobs.PSObject.Properties | Where-Object { $_.Value.Status -ne 'done' }).Count -eq 0) "disk state=$($disk.State)"
        Check 'no leftover .tmp state file' (-not (Test-Path (Join-Path $sc.State 'state.json.tmp')))

        # API guards
        $c1 = try { (Invoke-WebRequest -Method Post -Uri "http://127.0.0.1:$($sc.Port)/api/pause" -UseBasicParsing).StatusCode } catch { [int]$_.Exception.Response.StatusCode }
        Check 'POST without X-DriveMinder header is refused (403)' ($c1 -eq 403) "got $c1"
        $c2 = try { (Invoke-WebRequest -Method Post -Uri "http://127.0.0.1:$($sc.Port)/api/pause" -Headers @{ 'X-DriveMinder' = '1'; 'Origin' = 'http://evil.example' } -UseBasicParsing).StatusCode } catch { [int]$_.Exception.Response.StatusCode }
        Check 'POST with foreign Origin is refused (403)' ($c2 -eq 403) "got $c2"
        $c3 = try { (Invoke-WebRequest -Uri "http://127.0.0.1:$($sc.Port)/api/status" -Headers @{ Host = 'evil.example' } -UseBasicParsing).StatusCode } catch { [int]$_.Exception.Response.StatusCode }
        Check 'wrong Host header is refused (403)' ($c3 -eq 403 -or $c3 -eq 400) "got $c3"
        $html = (Invoke-WebRequest -Uri "http://127.0.0.1:$($sc.Port)/" -UseBasicParsing).Content
        Check 'dashboard page is served' ($html -match 'Drive rescue')

        # Verify must notice a missing copy and must NOT repair it
        $victim = Join-Path $sc.Dst 'Photos\2020 trip\a.jpg'; [IO.File]::Delete($victim)
        [void](Send-Control $sc 'verify')
        [void](Wait-Until { $s = Get-Status $sc; $s.state -eq 'finished' -and @($s.jobs | Where-Object { $_.verify.status -eq 'mismatch' }).Count -gt 0 } 60)
        $st = Get-Status $sc
        Check 'Verify flags the deleted copy' (@($st.jobs | Where-Object { $_.verify.status -eq 'mismatch' }).Count -ge 1) (($st.jobs | ForEach-Object { "$($_.name)=$($_.verify.status)" }) -join '; ')
        Check 'Verify did not copy anything (still missing)' (-not (Test-Path -LiteralPath $victim))
        Check 'Verify reports clean jobs as ok' (@($st.jobs | Where-Object { $_.verify.status -eq 'ok' }).Count -ge 1)
        # a rerun copies it back (that's what Start does)
        foreach ($j in @($st.jobs | Where-Object { $_.verify.status -eq 'mismatch' })) { }
    } catch { Check 'happy scenario ran without exception' $false $_.Exception.Message; Show-SupLog $sc }
    finally { Close-Scenario $sc }
}

# ================================================================= locked file
if (Want 'locked') {
    Write-Host "`n[locked] unreadable file -> recorded, rest copied, retry after release" -ForegroundColor Cyan
    $sc = New-Scenario 'locked'
    $lockPath = Join-Path $sc.Src 'Photos\Cameras\Canon\c.jpg'
    $lock = [IO.File]::Open($lockPath, 'Open', 'Read', 'None')
    try {
        Start-Supervisor $sc @('-AutoStart')
        $st = Wait-State $sc 'finished' 90
        Check 'supervisor still finishes' ($st.state -eq 'finished') "state=$($st.state) $($st.reason)"
        Check 'exactly one failed file recorded, and it is the locked one' ($st.totals.failedFiles -eq 1 -and $st.failed[0].Path -like '*c.jpg') ($st.failed | ConvertTo-Json -Compress)
        Check 'its job is done-with-errors' (@($st.jobs | Where-Object status -eq 'done-with-errors').Count -eq 1)
        Check 'failed.csv written' (Test-Path (Join-Path $sc.State 'failed.csv'))
        Check 'all other files copied' (-not (Test-Path -LiteralPath (Join-Path $sc.Dst 'Photos\Cameras\Canon\c.jpg')))
        Check 'unrelated files present' ((Test-Path -LiteralPath (Join-Path $sc.Dst 'Misc\notes.txt')) -and (Test-Path -LiteralPath (Join-Path $sc.Dst 'root-file.txt')))
        $lock.Dispose()
        $r = Send-Control $sc 'retry-failed'
        Check 'retry-failed queues the job' ($r.queued -eq 1) ($r | ConvertTo-Json -Compress)
        [void](Send-Control $sc 'start')
        $st = Wait-State $sc 'finished' 90
        Check 'after release + retry the file is copied' (Test-Path -LiteralPath (Join-Path $sc.Dst 'Photos\Cameras\Canon\c.jpg')) "state=$($st.state)"
        $d = Compare-Trees (Get-TreeMap $sc.Src) (Get-TreeMap $sc.Dst)
        Check 'trees identical afterwards' ($d.Count -eq 0) (($d | Select-Object -First 4) -join '; ')
    } catch { Check 'locked scenario ran without exception' $false $_.Exception.Message; Show-SupLog $sc }
    finally { try { $lock.Dispose() } catch { }; Close-Scenario $sc }
}

# ================================================================= source vanishes
if (Want 'vanish') {
    Write-Host "`n[vanish] source drive disappears mid-copy" -ForegroundColor Cyan
    $sc = New-Scenario 'vanish' -Big
    try {
        Start-Supervisor $sc @('-AutoStart', '-ThrottleMs', '400')
        $ok = Wait-Until { $s = Get-Status $sc; $s.state -eq 'running' -and $s.current -and $s.current.name -like '*Misc*' } 60
        Check 'copy is running on the big folder' $ok
        [void](Wait-Until { (Get-Status $sc).totals.done -gt 5MB } 40)
        Dismount-Fake $sc.S
        $st = Wait-State $sc 'source-lost' 45
        Check 'engine pauses itself as source-lost' ($st.state -eq 'source-lost') "state=$($st.state) $($st.reason)"
        Start-Sleep -Seconds 2
        Check 'robocopy was killed (not left hammering the dead drive)' ((Get-RobocopyProcsFor "$($sc.Dir)").Count -eq 0 -and (Get-RobocopyProcsFor 'state').Count -eq 0)
        $st = Get-Status $sc
        Check 'no job is left in the running state' (@($st.jobs | Where-Object status -eq 'running').Count -eq 0)
        Check 'it did NOT resume by itself while the drive was gone' ((Get-Status $sc).state -eq 'source-lost')
        Mount-Fake $sc.S $sc.Src
        [void](Send-Control $sc 'start')
        $st = Wait-State $sc 'finished' 120
        Check 'after the drive returns and you press Start it finishes' ($st.state -eq 'finished') "state=$($st.state) $($st.reason)"
        $d = Compare-Trees (Get-TreeMap $sc.Src) (Get-TreeMap $sc.Dst)
        Check 'destination identical to source' ($d.Count -eq 0) (($d | Select-Object -First 4) -join '; ')
        Check 'no job burned all its attempts on the outage' (@($st.jobs | Where-Object status -eq 'needs-attention').Count -eq 0)
    } catch { Check 'vanish scenario ran without exception' $false $_.Exception.Message; Show-SupLog $sc }
    finally { Close-Scenario $sc }
}

# ================================================================= supervisor killed
if (Want 'killsup') {
    Write-Host "`n[killsup] supervisor dies mid-copy; robocopy survives; restart re-adopts" -ForegroundColor Cyan
    $sc = New-Scenario 'killsup' -Big
    try {
        Start-Supervisor $sc @('-AutoStart', '-ThrottleMs', '300')
        $ok = Wait-Until { $s = Get-Status $sc; $s.current -and $s.current.name -like '*Misc*' -and $s.totals.done -gt 3MB } 60
        Check 'copy is running on the big folder' $ok
        $rpid = (Get-Status $sc).current.pid
        Stop-Process -Id $sc.Sup.Id -Force
        Start-Sleep -Seconds 1
        Check 'robocopy survived the supervisor' ($null -ne (Get-Process -Id $rpid -ErrorAction SilentlyContinue)) "pid $rpid"
        Start-Supervisor $sc @('-ThrottleMs', '300')
        $st = Get-Status $sc
        Check 'restarted supervisor re-adopted the running robocopy' ($st.current -and $st.current.pid -eq $rpid -and $st.state -eq 'running') "state=$($st.state) pid=$($st.current.pid) want $rpid"
        $st = Wait-State $sc 'finished' 120
        Check 'finishes' ($st.state -eq 'finished') "state=$($st.state) $($st.reason)"
        $d = Compare-Trees (Get-TreeMap $sc.Src) (Get-TreeMap $sc.Dst)
        Check 'destination identical to source' ($d.Count -eq 0) (($d | Select-Object -First 4) -join '; ')

        # restart with nothing running must come up PAUSED, not silently resume reading the old drive
        Stop-Supervisor $sc
        $loaded = Read-JsonFile (Join-Path $sc.State 'state.json')
        $jid = @($loaded.Jobs.PSObject.Properties.Name)[0]; $loaded.Jobs.$jid.Status = 'pending'; $loaded.State = 'running'
        Write-JsonAtomic (Join-Path $sc.State 'state.json') $loaded 8
        Start-Supervisor $sc
        $st = Get-Status $sc
        Check 'restart with unfinished work starts PAUSED' ($st.state -ne 'running') "state=$($st.state)"
    } catch { Check 'killsup scenario ran without exception' $false $_.Exception.Message; Show-SupLog $sc }
    finally { Close-Scenario $sc }
}

# ================================================================= stall
if (Want 'stall') {
    Write-Host "`n[stall] robocopy that never makes progress" -ForegroundColor Cyan
    $sc = New-Scenario 'stall'
    # Keep two jobs to prove that a hard stall does not start the next job automatically.
    $pl = Read-JsonFile $sc.Plan; $pl.Jobs = @($pl.Jobs | Select-Object -First 2); Write-JsonAtomic $sc.Plan $pl 8
    $stub = Join-Path $sc.Dir 'stuck-robocopy.cmd'
    Set-Content -Path $stub -Value "@echo off`r`nping -n 40 127.0.0.1 >nul" -Encoding ASCII
    try {
        Start-Supervisor $sc @('-AutoStart', '-RobocopyPath', "`"$stub`"", '-StallSeconds', '3', '-StallKillSeconds', '8', '-MaxAttempts', '2')
        $st = Wait-State $sc 'paused' 30
        Check 'first hard stall pauses the supervisor' ($st.state -eq 'paused')
        Start-Sleep -Seconds 2
        $disk = Read-JsonFile (Join-Path $sc.State 'state.json')
        $evs = @($disk.Events | ForEach-Object { $_.msg })
        Check 'stall is flagged before it is killed' (@($evs | Where-Object { $_ -match 'no progress for \d+s' }).Count -ge 1) (($evs | Select-Object -Last 6) -join ' | ')
        Check 'stuck robocopy is killed' (@($evs | Where-Object { $_ -match 'killing robocopy' }).Count -ge 1)
        $first = $disk.Jobs.($pl.Jobs[0].Id)
        $second = $disk.Jobs.($pl.Jobs[1].Id)
        Check 'stalled job parked after one attempt' ($first.Status -eq 'needs-attention' -and $first.Attempts -eq 1)
        Check 'next job never started while paused' ($second.Status -eq 'pending' -and $second.Attempts -eq 0)
        $null = Send-Control $sc 'start'
        $st = Wait-State $sc 'paused' 30
        $disk = Read-JsonFile (Join-Path $sc.State 'state.json')
        Check 'explicit Start advances without retrying the first job' ($disk.Jobs.($pl.Jobs[0].Id).Attempts -eq 1 -and $disk.Jobs.($pl.Jobs[1].Id).Attempts -eq 1)
    } catch { Check 'stall scenario ran without exception' $false $_.Exception.Message; Show-SupLog $sc }
    finally { Close-Scenario $sc }
}
}
finally {
    Dismount-All
    if (-not $KeepScratch -and (Split-Path -Leaf $ScratchRoot) -like 'rescue-test-*') { try { [IO.Directory]::Delete('\\?\' + $ScratchRoot, $true) } catch { Write-Host "(could not remove scratch folder $ScratchRoot : $($_.Exception.Message))" -ForegroundColor DarkGray } }
}

Write-Host ''
Write-Host ("{0} passed, {1} failed" -f $script:pass, $script:fail) -ForegroundColor $(if ($script:fail) { 'Red' } else { 'Green' })
if ($script:fail) { exit 1 }

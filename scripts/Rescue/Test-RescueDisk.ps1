<#
.SYNOPSIS
  Safety tests for Initialize-RescueDisk.ps1. Touches NO real disk: it uses
  fake disk objects and shadows every disk-changing cmdlet with a recording
  stub (a function beats a cmdlet in PowerShell's name resolution).

  Run: powershell -NoProfile -File .\Test-RescueDisk.ps1
#>
[CmdletBinding()]
param([string]$Target)   # point at a sabotaged copy to prove the static checks can actually fail

$ErrorActionPreference = 'Stop'
$script:fail = 0
function Check([bool]$cond, [string]$msg) {
    if ($cond) { Write-Host "ok   $msg" } else { Write-Host "FAIL $msg" -ForegroundColor Red; $script:fail++ }
}

$here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$target = if ($Target) { $Target } else { Join-Path $here 'Initialize-RescueDisk.ps1' }
. $target    # defines the functions; the script's own guard returns before the main body

# -- a fake, healthy, blank 4 TB SATA SSD, and variants of it ------------------
function New-FakeDisk([hashtable]$over = @{}) {
    $d = [ordered]@{
        Number = 7; Model = 'FAKE SSD 4TB'; Serial = 'FAKE-0001'; Size = [int64]4000787030016
        PartitionStyle = 'RAW'; IsBoot = $false; IsSystem = $false; IsOffline = $false; IsReadOnly = $false
        BusType = 'SATA'; HealthStatus = 'Healthy'; Partitions = @(); Letters = @()
    }
    foreach ($k in $over.Keys) { $d[$k] = $over[$k] }
    [pscustomobject]$d
}

Write-Host "`n-- eligibility rules --"
$v = Test-RescueDiskEligible -Disk (New-FakeDisk)
Check $v.Eligible 'blank healthy 4 TB SATA disk is eligible'

# every single failing property, one at a time, must refuse on its own
$cases = [ordered]@{
    'boot disk'                = @{ IsBoot = $true }
    'system disk'              = @{ IsSystem = $true }
    'has a drive letter'       = @{ Letters = @('Z') }
    'unhealthy (Warning)'      = @{ HealthStatus = 'Warning' }
    'unknown health'           = @{ HealthStatus = 'Unknown' }
    'USB bus'                  = @{ BusType = 'USB' }
    'NVMe bus (not allowed)'   = @{ BusType = 'NVMe' }
    'too small (1 TB)'         = @{ Size = [int64]1000204886016 }
    'too small (512 GB)'       = @{ Size = [int64]512110190592 }
    'too big (8 TB)'           = @{ Size = [int64]8001563222016 }
    'already GPT'              = @{ PartitionStyle = 'GPT' }
    'already MBR'              = @{ PartitionStyle = 'MBR' }
    'has partitions'           = @{ Partitions = @([pscustomobject]@{ n = 1 }) }
}
foreach ($name in $cases.Keys) {
    $r = Test-RescueDiskEligible -Disk (New-FakeDisk $cases[$name])
    Check (-not $r.Eligible) "refused: $name"
}

# the dangerous lookalike: this PC's real 4 TB USB backup drive (MBR, letter F, USB)
$seagate = New-FakeDisk @{ Number = 4; Model = 'Seagate Backup+ Desk'; Serial = 'NA5JWAT7'; Size = [int64]4000787030016; PartitionStyle = 'MBR'; BusType = 'USB'; Letters = @('F'); Partitions = @([pscustomobject]@{ n = 1 }) }
$r = Test-RescueDiskEligible -Disk $seagate -AllowWipe $true
Check (-not $r.Eligible) 'the 4 TB backup drive is refused even WITH -Wipe (it has a letter and is USB)'
Check ($r.Reasons.Count -ge 2) "...for more than one independent reason ($($r.Reasons.Count))"

# -Wipe only unlocks the "has partitions" rule, nothing else
$used = New-FakeDisk @{ PartitionStyle = 'GPT'; Partitions = @([pscustomobject]@{ n = 1 }) }
Check (-not (Test-RescueDiskEligible -Disk $used).Eligible) 'previously-used blank-lettered disk refused without -Wipe'
$w = Test-RescueDiskEligible -Disk $used -AllowWipe $true
Check ($w.Eligible -and $w.Warnings.Count -ge 1) 'same disk allowed with -Wipe, with a loud erase warning'
$wl = Test-RescueDiskEligible -Disk (New-FakeDisk @{ PartitionStyle = 'GPT'; Letters = @('Q'); Partitions = @([pscustomobject]@{ n = 1 }) }) -AllowWipe $true
Check (-not $wl.Eligible) '-Wipe never unlocks a disk that has a lettered volume'
$off = Test-RescueDiskEligible -Disk (New-FakeDisk @{ IsOffline = $true; IsReadOnly = $true })
Check ($off.Eligible -and $off.Warnings.Count -eq 2) 'a brand-new disk that arrives offline/read-only is eligible, with warnings'

Write-Host "`n-- partition plan --"
$p = Get-RescuePartitionPlan -DiskBytes ([int64]4000787030016)
Check ($p.Fits) 'default plan fits'
Check ($p.DBytes -eq $p.EBytes) 'default plan splits evenly'
Check (($p.DBytes % 1MB) -eq 0 -and ($p.EBytes % 1MB) -eq 0) 'both volumes are 1 MiB aligned'
Check (($p.DBytes + $p.EBytes + 64MB + $p.ReserveBytes) -eq 4000787030016) 'volumes + overhead + spare area account for every byte'
Check ([math]::Abs($p.ReserveBytes / 4000787030016.0 - 0.05) -lt 0.001) 'about 5% is left as spare area'
Check ($p.DBytes -gt 1.0e12 -and $p.DBytes -lt 2.0e12) 'each volume is ~1.8 TB (room for ~1.9x the old data)'
$p2 = Get-RescuePartitionPlan -DiskBytes ([int64]4000787030016) -DSizeGB 2500 -ESizeGB 1500
Check ($p2.DBytes -eq [int64][math]::Floor(2500e9 / 1MB) * 1MB) 'explicit sizes are honoured (MiB-rounded)'
$p3 = Get-RescuePartitionPlan -DiskBytes ([int64]4000787030016) -DSizeGB 3000 -ESizeGB 3000
Check (-not $p3.Fits) 'volumes that exceed the disk are flagged as not fitting'

Write-Host "`n-- destructive step: stubs record, nothing real runs --"
$script:calls = New-Object System.Collections.Generic.List[string]
$script:liveSerial = 'FAKE-0001'; $script:liveStyle = 'RAW'; $script:liveOffline = $false; $script:liveReadOnly = $false
function Get-Disk       { param($Number) [pscustomobject]@{ Number = $Number; SerialNumber = " $($script:liveSerial) "; PartitionStyle = $script:liveStyle; IsOffline = $script:liveOffline; IsReadOnly = $script:liveReadOnly } }
function Set-Disk       { $script:calls.Add('Set-Disk') }
function Clear-Disk     { $script:calls.Add('Clear-Disk') }
function Initialize-Disk{ $script:calls.Add('Initialize-Disk') }
function New-Partition  { param($DiskNumber, $Size, $DriveLetter) $script:calls.Add("New-Partition:$DriveLetter"); [pscustomobject]@{ PartitionNumber = $script:calls.Count } }
function Format-Volume  { param($Partition, $FileSystem, $NewFileSystemLabel, $AllocationUnitSize) $script:calls.Add("Format-Volume:$NewFileSystemLabel"); $null }
function Set-Partition  { param($DiskNumber, $PartitionNumber, $NewDriveLetter) $script:calls.Add("Set-Partition:$NewDriveLetter") }

$disk = New-FakeDisk
$null = Invoke-DestructivePrepare -Disk $disk -DBytes 1.8e12 -EBytes 1.8e12 -DLabel TERADRIVE -ELabel MOVIES -TempD R -TempE S -ConfirmSerial 'FAKE-0001' -Wipe $false
Check (($script:calls -join ',') -eq 'Initialize-Disk,New-Partition:R,Format-Volume:TERADRIVE,New-Partition:S,Format-Volume:MOVIES') "happy path runs in the right order: $($script:calls -join ' > ')"
Check (-not ($script:calls -contains 'Clear-Disk')) 'a blank disk is never "cleared"'

# the disk number was reassigned between confirming and executing -> abort BEFORE any change
$script:calls.Clear(); $script:liveSerial = 'SOME-OTHER-DISK'
$threw = $false; try { $null = Invoke-DestructivePrepare -Disk $disk -DBytes 1e12 -EBytes 1e12 -DLabel A -ELabel B -TempD R -TempE S -ConfirmSerial 'FAKE-0001' -Wipe $true } catch { $threw = $true }
Check ($threw -and $script:calls.Count -eq 0) 'serial mismatch at execution time aborts with ZERO disk changes (even with -Wipe)'

# disk got partitioned in the meantime and -Wipe not given -> refuse
$script:calls.Clear(); $script:liveSerial = 'FAKE-0001'; $script:liveStyle = 'GPT'
$threw = $false; try { $null = Invoke-DestructivePrepare -Disk $disk -DBytes 1e12 -EBytes 1e12 -DLabel A -ELabel B -TempD R -TempE S -ConfirmSerial 'FAKE-0001' -Wipe $false } catch { $threw = $true }
Check ($threw -and -not ($script:calls -contains 'Clear-Disk') -and -not ($script:calls -contains 'Initialize-Disk')) 'a no-longer-blank disk is not cleared without -Wipe'

# offline / read-only disks are brought online first
$script:calls.Clear(); $script:liveStyle = 'RAW'; $script:liveOffline = $true; $script:liveReadOnly = $true
$null = Invoke-DestructivePrepare -Disk $disk -DBytes 1e12 -EBytes 1e12 -DLabel A -ELabel B -TempD R -TempE S -ConfirmSerial 'FAKE-0001' -Wipe $false
Check (($script:calls | Select-Object -First 2) -join ',' -eq 'Set-Disk,Set-Disk') 'offline + read-only are fixed before anything is written'

$script:calls.Clear()
Invoke-DestructiveAssignLetter -DiskNumber 7 -PartitionNumber 2 -NewLetter D
Check (($script:calls -join ',') -eq 'Set-Partition:D') 'Finalize assigns exactly one letter per call'

Write-Host "`n-- static guarantees about the script itself --"
$ast = [System.Management.Automation.Language.Parser]::ParseFile($target, [ref]$null, [ref]$null)
$destructive = @('Clear-Disk','Initialize-Disk','New-Partition','Format-Volume','Set-Partition','Set-Disk','Remove-Partition','Resize-Partition','Clear-Disk','Remove-Item','Format-Disk','Reset-PhysicalDisk')
$cmds = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)
$offenders = @()
foreach ($c in $cmds) {
    $name = $c.GetCommandName()
    if ($name -and ($destructive -contains $name)) {
        $fn = $c.Parent
        while ($fn -and $fn -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $fn = $fn.Parent }
        if (-not $fn -or $fn.Name -notlike 'Invoke-Destructive*') { $offenders += "$name (line $($c.Extent.StartLineNumber))" }
    }
}
Check ($offenders.Count -eq 0) "disk-changing cmdlets appear ONLY inside Invoke-Destructive* functions$(if ($offenders) { ': ' + ($offenders -join ', ') })"

# every call to an Invoke-Destructive* function must be preceded, in its own block, by an
# `if (... $Execute ...) { ...return... }` bail-out, so a dry run can never reach it.
$unguarded = @()
foreach ($c in $cmds) {
    $name = $c.GetCommandName()
    if ($name -like 'Invoke-Destructive*') {
        # Walk up through EVERY enclosing block (the call may be inside a foreach/if): the call is
        # guarded if, at any level, an earlier sibling statement is an `if (...$Execute...) { ...return/exit... }`.
        $guarded = $false
        $node = $c
        while ($node -and -not $guarded) {
            $parent = $node.Parent
            if ($parent -is [System.Management.Automation.Language.StatementBlockAst] -or $parent -is [System.Management.Automation.Language.NamedBlockAst]) {
                $siblings = @($parent.Statements)
                $idx = [array]::IndexOf($siblings, $node)
                for ($i = 0; $i -lt $idx; $i++) {
                    $s = $siblings[$i]
                    if ($s -is [System.Management.Automation.Language.IfStatementAst]) {
                        $condText = $s.Clauses[0].Item1.Extent.Text
                        $hasBail = $s.Clauses[0].Item2.FindAll({ param($n) $n -is [System.Management.Automation.Language.ReturnStatementAst] -or $n -is [System.Management.Automation.Language.ExitStatementAst] }, $true).Count -gt 0
                        if ($condText -match '\$Execute' -and $hasBail) { $guarded = $true }
                    }
                }
            }
            $node = $parent
        }
        if (-not $guarded) { $unguarded += "$name (line $($c.Extent.StartLineNumber))" }
    }
}
Check ($unguarded.Count -eq 0) "every Invoke-Destructive* call sits behind a dry-run bail-out on `$Execute$(if ($unguarded) { ': ' + ($unguarded -join ', ') })"

$text = Get-Content $target -Raw
Check ($text -notmatch '(?i)Remove-Item|\bdel\b|\bformat\.com\b|diskpart') 'no file deletion, format.com or diskpart anywhere in the script'
Check ($text -match 'if \(-not \(Test-IsElevated\)\)') 'execution requires an elevated shell'
Check ($text -match 'ConfirmSerial.*Trim\(\) -ne \$target\.Serial') 'execution requires -ConfirmSerial to equal the disk''s serial'

Write-Host ''
if ($script:fail -eq 0) { Write-Host 'ALL RESCUE-DISK SAFETY TESTS PASSED' -ForegroundColor Green; exit 0 }
else { Write-Host "$($script:fail) TEST(S) FAILED" -ForegroundColor Red; exit 1 }

#requires -Version 5.1
# Simulate the offline state machine. No real files, mounts or registry reads.
$ErrorActionPreference='Stop'
Set-StrictMode -Version 2.0
$base=Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'Scripts\Reports\WindowsIOC'
. ([scriptblock]::Create([IO.File]::ReadAllText((Join-Path $base 'Scan.ps1'))))
function Test-IocLoaded($Sid) {
    if ($Sid -like 'EEIOC_*') { return $case -eq 'foreign' }
    return ($case -eq 'loaded' -or ($case -eq 'race' -and $trace.Copy))
}
function New-IocHiveFolder { $trace.Folder++ }
function Get-IocHiveSnapshot {
    [pscustomobject]@{Name='NTUSER.DAT';Length=10;Ticks=10}
    if ($case -eq 'newlog' -and $trace.Copy) { [pscustomobject]@{Name='NTUSER.DAT.LOG1';Length=20;Ticks=20} }
}
function Copy-IocHiveFiles { $trace.Copy++; if ($case -eq 'denied') { throw 'Denied' } }
function Mount-IocCopy($Mount,$Work) {
    $trace.Mount++
    $trace.Path=$Work
    $trace.Key=$Mount
    return $true
}
function Read-IocRegistry { $trace.Read++ }
function Dismount-IocCopy { $trace.Unload++; return $case -ne 'unload' }
function Clear-IocHiveCopy { $trace.Clear++ }
foreach ($case in 'ok','loaded','foreign','race','newlog','denied','unload') {
    $trace=@{Folder=0;Copy=0;Mount=0;Unload=0;Read=0;Clear=0}
    $issues=[Collections.Generic.List[object]]::new()
    $state=@{OfflineBlocked=$false}
    Read-IocOffline 'S-1-5-21-1' 'C:\Lab'
    switch ($case) {
        'loaded' { if ($trace.Folder -or $trace.Read -ne 1) { throw $case } }
        'ok' { if ($trace.Unload -ne 1 -or $trace.Read -ne 1 -or $trace.Clear -ne 1 -or $issues.Count) { throw $case } }
        'unload' {
            if ($trace.Clear -or !$state.OfflineBlocked -or $issues[0].Stage -ne 'OfflineCleanup' -or
                !$issues[0].Detail.Contains($trace.Path) -or !$issues[0].Detail.Contains($trace.Key)) { throw $case }
        }
        default {
            if ($trace.Mount -or $trace.Unload -or $trace.Clear -ne 1 -or !$issues.Count) { throw $case }
        }
    }
}
Write-Host 'PASS simulated offline registry lifecycle'

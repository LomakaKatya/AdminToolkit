#requires -Version 5.1
# Hermetic fixtures, no local Windows inventory or calls to reg.exe.
$ErrorActionPreference='Stop'
Set-StrictMode -Version 2.0
$base=Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'Scripts\Reports\WindowsIOC'
foreach ($file in 'Contract.ps1','Scan.ps1') {
    . ([scriptblock]::Create([IO.File]::ReadAllText((Join-Path $base $file))))
}
function Get-CimInstance($ClassName,$Filter,$Namespace) {
    switch ($ClassName) {
        'Win32_LogicalDisk' { [pscustomobject]@{DeviceID='C:'} }
        'Win32_UserProfile' { [pscustomobject]@{SID='S-1-5-21-100';Special=$false;LocalPath='C:\Lab';Loaded=$false} }
        'Win32_ComputerSystem' { [pscustomobject]@{DomainRole=3} }
        'Win32_Service' { [pscustomobject]@{Name='Test';PathName='C:\demo\test.exe'} }
    }
}
function Get-NetTCPConnection { [pscustomobject]@{RemoteAddress='192.0.2.1';RemotePort=80;OwningProcess=42} }
function Get-ScheduledTask { throw 'Denied' }
function Read-IocRegistry { }
function Read-IocEvents { }
function Read-IocDirectory { }
function Test-IocLoaded { return $false }
function Read-IocFile { }
function Invoke-IocStage($Name,$Body) {
    if ($Name -eq 'LoadedRegistry') { return }
    try { & $Body } catch { Add-IocIssue $Name 'Unavailable' }
}
$feed=[pscustomobject]@{
    Schema=1;Version='2026.12.22.1'
    Hashes=@([pscustomobject]@{SHA256='A'*64;Source='Lab'})
    Rules=@(
        [pscustomobject]@{Type='Suffix';Level='Medium';Source='Lab';Value='\demo\test.exe';ExpiresUTC=''}
        [pscustomobject]@{Type='IP';Level='High';Source='Lab';Value='192.0.2.1';ExpiresUTC='2000-01-01'}
    )
}
Assert-IocFeed $feed
$r=Invoke-IocScan $feed $false $false $false
if ($r.Status -ne 'IOC DETECTED' -or $r.Findings.Count -ne 1 -or $r.Findings[0].Kind -ne 'Service') { throw 'Service / expiry' }
foreach ($stage in 'OfflineRegistry','ExpiredIP','Tasks') {
    if ($r.CoverageIssues.Stage -notcontains $stage) { throw "Missing issue $stage" }
}
$packet=ConvertTo-Json -InputObject $r -Compress -Depth 7
$null=Read-IocReport $packet ([Environment]::MachineName) $feed.Version $false $false $false
$feed.Rules[1].ExpiresUTC='2099-01-01'
$r=Invoke-IocScan $feed $false $false $false
if ($r.Findings.Count -ne 2 -or $r.Findings.Kind -notcontains 'TCP') { throw 'Active IP' }
Write-Host 'PASS synthetic collection'

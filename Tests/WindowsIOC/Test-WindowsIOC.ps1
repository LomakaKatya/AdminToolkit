#requires -Version 5.1
# No elevated permissions, network, Windows state changes or real IOC required.
[CmdletBinding()]
param()
$ErrorActionPreference='Stop'
Set-StrictMode -Version 2.0
$repo=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$module=Join-Path $repo 'Scripts\Reports\WindowsIOC'
$script:count=0
function Assert-Check($Condition,$Label) {
    if (!$Condition) { throw "FAIL: $Label" }
    $script:count++
}
function Assert-Rejected([scriptblock]$Operation,$Label) {
    $failed=$false
    try { $null=& $Operation } catch { $failed=$true }
    Assert-Check $failed $Label
}
$starter=[IO.File]::ReadAllText("$repo\Scripts\Reports\Start-WindowsIOC.ps1")
foreach ($file in @((Get-ChildItem $module -File -Filter '*.ps1'))+@(Get-Item "$repo\Scripts\Reports\Start-WindowsIOC.ps1","$repo\Scripts\Reports\New-IocRelease.ps1")) {
    $errors=$null
    $tokens=$null
    $src=[IO.File]::ReadAllText($file.FullName)
    $null=[Management.Automation.Language.Parser]::ParseInput($src,[ref]$tokens,[ref]$errors)
    Assert-Check (!$errors.Count) ("Parse "+$file.Name+" "+($errors -join ' '))
    if ($file.DirectoryName -eq $module) {
        $digest=(Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
        Assert-Check ($starter.Contains("'$($file.Name)'='$digest'")) ("Pin "+$file.Name)
        if ($file.Name -ne 'Worker.ps1') { . ([scriptblock]::Create($src)) }
    }
}
$testFeed=[pscustomobject]@{
    Version='2026.12.22.1';Schema=1
    Hashes=@([pscustomobject]@{SHA256=('A'*64);Source='Lab'})
    Rules=@(
        [pscustomobject]@{Type='Roaming';Level='Medium';Source='Lab';Value='Demo\test.exe';ExpiresUTC=''}
        [pscustomobject]@{Type='IP';Level='Review';Source='Lab';Value='192.0.2.1';ExpiresUTC='2026-01-01'}
    )
}
Assert-IocFeed $testFeed
$testFeed.Rules[0].Value='..\test.exe'
Assert-Rejected { Assert-IocFeed $testFeed } 'Traversal'
$testFeed.Rules[0].Value='Demo\test.exe'
$testFeed.Rules[1].ExpiresUTC='2026-13-10'
Assert-Rejected { Assert-IocFeed $testFeed } 'Date'
$testFeed.Rules[1].ExpiresUTC='2026-01-01'
$testFeed.Hashes[0].SHA256='invalid'
Assert-Rejected { Assert-IocFeed $testFeed } 'Invalid hash'
$testFeed.Hashes[0].SHA256='A'*64
$high=[pscustomobject]@{Level='High';Kind='Test';Location='test';Detail='test'}
$review=[pscustomobject]@{Level='Review';Kind='Test';Location='test';Detail='test'}
$issue=[pscustomobject]@{Stage='OfflineRegistry';Detail='test'}
Assert-Check ((Get-IocStatus @() @()) -eq 'NO IOC FOUND') 'Empty'
Assert-Check ((Get-IocStatus @($review) @()) -eq 'REVIEW REQUIRED') 'Review'
Assert-Check ((Get-IocStatus @($review) @($issue)) -eq 'INCOMPLETE') 'Partial'
Assert-Check ((Get-IocStatus @($high) @($issue)) -eq 'IOC DETECTED') 'Mixed'
$high.Level='Medium'
Assert-Check ((Get-IocStatus @($high) @()) -eq 'IOC DETECTED') 'Medium'
$sample=[pscustomobject]@{
    Version='2.0';Time=[datetimeoffset]::UtcNow.ToString('o');Host='TEST';FeedVersion=$testFeed.Version
    DurationSeconds=0.2;DeepHash=$false;OfflineRegistry=$false;SqlAudit=$false;DeepFiles=0
    Status='IOC DETECTED';SQLInventory=@();Findings=@($high);CoverageIssues=@($issue)
}
function Read-TestReport($Text) { Read-IocReport $Text 'TEST' $testFeed.Version $false $false $false }
$json=ConvertTo-Json $sample -Depth 6 -Compress
$r=Read-TestReport $json
Assert-Check ($r.CoverageIssues.Count -eq 1) 'Preserve limitations'
foreach ($invalid in '', ' ', '{', '{}', 'null', ('x'*1048577), $json.Replace('TEST','WRONG'),
    $json.Replace('2.0"','9.0"'), $json.Replace('IOC DETECTED','NO IOC FOUND'), $json.Replace('Medium','Other')) {
    Assert-Rejected { Read-TestReport $invalid } 'Invalid transport'
}
$high.Detail=[string][char]0x0407+[char]0x0457
$r=Read-TestReport (ConvertTo-Json $sample -Depth 6 -Compress)
Assert-Check ($r.Findings[0].Detail -ceq $high.Detail) 'Unicode'
Assert-Check ((ConvertTo-IocCsvCell ' =1') -eq '"'' =1"') 'Formula neutralization'
Assert-Check ((ConvertTo-IocCsvCell 'a"b') -eq '"a""b"') 'CSV quoting'
Assert-Check (Test-IocExcluded 'C:\ProgramData\Backups\Sample.exe') 'Backups'
Assert-Check (Test-IocExcluded 'C:\ProgramData\Quarantine\Sample.exe') 'Quarantine'
Assert-Check (Test-IocExcluded 'C:\Reports\Sample.exe') 'Reports'
$fixedDrives=@('C:')
Assert-Rejected { Test-IocPath '\\invalid\share\test.exe' } 'UNC'
Assert-Rejected { Test-IocPath 'C:\..\windows' } 'Traversal before IO'
$storeMock=@{}
function Write-IocAudit($Action,$Key) { }
function Save-IocPrivate($Name,$Text) { $storeMock[$Name]=$Text }
$store='memory'
$high.Detail='<script>alert(1)</script>'
$record=[pscustomobject]@{
    Job='example';Status='IOC DETECTED';Client='lab';HostId='one';Report=$sample
    End='test';Feed=$testFeed.Version;Failure='';Json='';Deep=$false;Offline=$false;Sql=$false
}
Export-IocRecord $record
$html=@($storeMock.Keys | Where-Object { $_ -like '*.html.dpapi' })[0]
Assert-Check ($storeMock[$html].Contains('&lt;script&gt;') -and !$storeMock[$html].Contains('<script>')) 'HTML'
$record.Status='FAILED'
$record.Report=$null
$task=[pscustomobject]@{Record=$record;Server=[pscustomobject]@{Computer='TEST'};Clock=[Diagnostics.Stopwatch]::StartNew()}
$bad=Complete-IocRequest $task @() ''
Assert-Check ($bad.Status -eq 'FAILED') 'No packet'
$ok=Complete-IocRequest $task @([pscustomobject]@{Request='example';Json=$json}) ''
Assert-Check ($ok.Status -eq 'IOC DETECTED' -and $ok.Report.CoverageIssues.Count -eq 1) 'Packet'
$operatorSid='S-1-5-21-100'
$client=[pscustomobject]@{Operators=@($operatorSid);SqlOperators=@();Hosts=@()}
Assert-Rejected { Invoke-IocBatch @() $false $false $true } 'SQL requires separate access'
$operatorSid='S-1-5-21-200'
Assert-Rejected { Invoke-IocBatch @() $false $false $false } 'Client authorization'
Write-Host "PASS $script:count checks"

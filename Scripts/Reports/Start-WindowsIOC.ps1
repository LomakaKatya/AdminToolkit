#requires -Version 5.1
[CmdletBinding()]
param(
    [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}$')][string]$ClientId,
    [ValidatePattern('^(export-[a-f0-9]{32}-[a-f0-9]{8}\.(html|json|csv)|audit-[a-f0-9]{32})\.dpapi$')][string]$ArchiveName
)
Set-StrictMode -Version 2.0
$ErrorActionPreference='Stop'
if ($PSVersionTable.PSVersion.Major -ne 5 -or ![Environment]::Is64BitProcess -or
    !([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Потрібен Windows PowerShell 5.1 x64 від імені адміністратора.'
}
Add-Type -AssemblyName System.Security
$operatorSid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$moduleRoot=[IO.Path]::Combine([Environment]::GetFolderPath('ProgramFiles'),'RaccoonAdminToolkit.WindowsIOC')
$expected=@{
    'Console.ps1'='6E7DEEF2BE45388EA23E8D59AF4C6DC343E830CCCF1853A0A40BD4AD0234FBB2'
    'Contract.ps1'='2101EE411F4A60D75E7B44B11B5A7AD94E98C8E31DCD6280F57E29E4D2F09705'
    'Controller.ps1'='19F913656EB200F28BCD677B86F6D4F36D34BF7C1B9ADE95097CFC61758CC30B'
    'Scan.ps1'='5905E097ED173B1CBB44317AE8558C78D17C7F9CD820D7EE975038F96291E40D'
    'Store.ps1'='1703E2B8F330DE6674D30D691FCB85A66D32641CD49A865AC3792BBB3F4A60BE'
    'Worker.ps1'='F568D357D1D8910AE5D7CD713458625C89599FC61147955BE980B833FF14D51D'
}

function Assert-IocTrustedPath($Path) {
    $item=Get-Item -LiteralPath $Path -Force
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Untrusted path' }
    $acl=Get-Acl -LiteralPath $Path
    $trusted=@('S-1-5-18','S-1-5-32-544','S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
    if ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $trusted) { throw 'Unexpected owner' }
    foreach ($entry in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) {
        if ($entry.AccessControlType -ne 'Allow' -or $entry.IdentityReference.Value -in $trusted -or
            ($entry.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly)) { continue }
        if ([int]$entry.FileSystemRights -ne 0) { throw 'Unsafe package ACL' }
    }
}

function Read-IocTrusted($Name,$Limit) {
    $path=[IO.Path]::Combine($moduleRoot,$Name)
    Assert-IocTrustedPath $path
    $file=[IO.FileInfo]::new($path)
    if ($file.Length -lt 1 -or $file.Length -gt $Limit) { throw 'Invalid local file length' }
    $bytes=[IO.File]::ReadAllBytes($path)
    if ($bytes.Length -ne $file.Length) { throw 'Local file changed' }
    return ,$bytes
}
if (![IO.Directory]::Exists($moduleRoot)) { throw "Підготуйте локальний пакет Windows IOC за інструкцією F1. $moduleRoot" }
Assert-IocTrustedPath $moduleRoot
$sources=@{}
foreach ($name in $expected.Keys) {
    $bytes=Read-IocTrusted $name 262144
    $sha=[Security.Cryptography.SHA256]::Create()
    try { $digest=[BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-','') }
    finally { $sha.Dispose() }
    if ($digest -cne $expected[$name]) { throw "SHA256 / $name" }
    $sources[$name]=[Text.UTF8Encoding]::new($false,$true).GetString($bytes)
}
foreach ($name in 'Contract.ps1','Scan.ps1','Store.ps1','Controller.ps1','Console.ps1') {
    . ([scriptblock]::Create($sources[$name]))
}
$policyText=[Text.UTF8Encoding]::new($false,$true).GetString((Read-IocTrusted 'policy.json' 262144))
$policy=ConvertFrom-Json -InputObject $policyText.TrimStart([char]0xFEFF)
Assert-IocPolicy $policy
if ($ClientId -or $ArchiveName) {
    if (!$ClientId -or !$ArchiveName) { throw 'ClientId and ArchiveName required' }
    $allowed=@($policy.Clients | Where-Object { $_.Id -ceq $ClientId -and $operatorSid -in $_.Operators })
    if ($allowed.Count -ne 1) { throw 'Access denied' }
    $client=$allowed[0]
    $store=Get-IocStorePath $client.Id
    Write-IocAudit 'ReadArchive' $ArchiveName
    if ($ArchiveName.StartsWith('export-')) {
        $jobId=$ArchiveName.Split('-')[1]
        $visible=@(Get-IocHistory | Where-Object { $_.Job -ceq $jobId })
        if ($visible.Count -ne 1) { throw 'Job unavailable or expired' }
    }
    return Read-IocPrivate $ArchiveName
}
$worker=[scriptblock]::Create((@(
    'param([string]$Request,[string]$ExpectedHost,[string]$MachineId,[string]$FeedJson,[bool]$Deep,[bool]$Offline,[bool]$Sql)'
    $sources['Contract.ps1']
    $sources['Scan.ps1']
    $sources['Worker.ps1']
) -join [Environment]::NewLine))
Start-IocConsole

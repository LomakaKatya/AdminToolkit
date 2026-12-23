#requires -Version 5.1
# Offline packaging utility only. Never called by the scanner or by the online menu.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$PrivateDirectory,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F]{40}$')][string]$SignerThumbprint,
    [Parameter(Mandatory)][string]$Version,
    [Parameter(Mandatory)][string]$Destination
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version 2.0
if ($PSVersionTable.PSVersion.Major -ne 5 -or ![Environment]::Is64BitProcess) { throw 'Use Windows PowerShell 5.1 x64' }
$admin=[Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (!$admin.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Administrator required' }
$code=Join-Path $PSScriptRoot 'WindowsIOC'
foreach ($name in 'Contract.ps1','Controller.ps1') {
    . ([scriptblock]::Create([IO.File]::ReadAllText((Join-Path $code $name))))
}
$policy=ConvertFrom-Json -InputObject ([IO.File]::ReadAllText((Join-Path $PrivateDirectory 'policy.json')))
$policy.Publisher=$SignerThumbprint
$policy.FeedVersion=$Version
Assert-IocPolicy $policy
$feed=[pscustomobject]@{
    Schema=1
    Version=$Version
    Hashes=(ConvertFrom-Json -InputObject ('{"Items":'+[IO.File]::ReadAllText((Join-Path $PrivateDirectory 'hashes.json'))+'}')).Items
    Rules=(ConvertFrom-Json -InputObject ('{"Items":'+[IO.File]::ReadAllText((Join-Path $PrivateDirectory 'rules.json'))+'}')).Items
}
Assert-IocFeed $feed
$utf=[Text.UTF8Encoding]::new($false)
$bytes=$utf.GetBytes((ConvertTo-Json -InputObject $feed -Depth 6 -Compress))
if ($bytes.Length -gt 262144) { throw 'Feed exceeds 256 KiB' }
$cert=Get-Item -LiteralPath "Cert:\CurrentUser\My\$SignerThumbprint"
if (!$cert.HasPrivateKey -or $cert.NotBefore -gt (Get-Date) -or $cert.NotAfter -lt (Get-Date)) { throw 'Invalid signing certificate' }
$key=[Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert)
try {
    if (!$key -or $key.KeySize -lt 2048) { throw 'RSA 2048+ required' }
    $signature=$key.SignData($bytes,[Security.Cryptography.HashAlgorithmName]::SHA256,[Security.Cryptography.RSASignaturePadding]::Pkcs1)
} finally { if ($key) { $key.Dispose() } }
if ($Destination -notmatch '^[A-Z]:\\' -or (Test-Path -LiteralPath $Destination)) { throw 'Use a fresh local destination' }
$parent=[IO.DirectoryInfo]::new([IO.Path]::GetDirectoryName($Destination))
if (!$parent.Exists -or [IO.DriveInfo]::new($Destination.Substring(0,3)).DriveType -ne 'Fixed') { throw 'Use an existing trusted parent' }
while ($parent) {
    if ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unsafe destination' }
    $parent=$parent.Parent
}
$acl=[Security.AccessControl.DirectorySecurity]::new()
$acl.SetSecurityDescriptorSddlForm('O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)')
[void][IO.Directory]::CreateDirectory($Destination,$acl)
foreach ($file in Get-ChildItem -LiteralPath $code -File -Filter '*.ps1') {
    [IO.File]::Copy($file.FullName,[IO.Path]::Combine($Destination,$file.Name),$false)
}
[IO.File]::WriteAllText("$Destination\policy.json",(ConvertTo-Json -InputObject $policy -Depth 8),$utf)
[IO.File]::WriteAllBytes("$Destination\feed.json",$bytes)
[IO.File]::WriteAllBytes("$Destination\feed.sig",$signature)
[IO.File]::WriteAllBytes("$Destination\publisher.cer",$cert.RawData)
foreach ($item in Get-ChildItem -LiteralPath $Destination -File) {
    $security=$item.GetAccessControl()
    $security.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
    $item.SetAccessControl($security)
}
Write-Host "Ready for review: $Destination / $Version"

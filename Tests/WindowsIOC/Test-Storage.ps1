#requires -Version 5.1
# Opt-in Windows test. Uses a fresh folder in LocalApplicationData. No automatic deletion.
$ErrorActionPreference='Stop'
Set-StrictMode -Version 2.0
Add-Type -AssemblyName System.Security
$base=Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'Scripts\Reports\WindowsIOC'
. ([scriptblock]::Create([IO.File]::ReadAllText((Join-Path $base 'Store.ps1'))))
$operatorSid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$client=[pscustomobject]@{Id='LabA'}
$store=Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) ('IOC-Test-'+[guid]::NewGuid().ToString('N'))
New-IocPrivateFolder $store
$fixture='example-'+[guid]::NewGuid().ToString('N')
Save-IocPrivate 'fixture.dpapi' $fixture
if ((Read-IocPrivate 'fixture.dpapi') -cne $fixture) { throw 'DPAPI round trip' }
$client.Id='LabB'
$accepted=$false
try { $null=Read-IocPrivate 'fixture.dpapi'; $accepted=$true } catch { }
if ($accepted) { throw 'Client scope' }
Write-Host "PASS. Lab folder: $store"

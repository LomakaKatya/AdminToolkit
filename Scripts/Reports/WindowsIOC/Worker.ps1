# Worker body. Param block and definitions are assembled from pinned local files.
Set-StrictMode -Version 2.0
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
if ($PSVersionTable.PSVersion.Major -ne 5 -or $PSVersionTable.PSVersion.Minor -ne 1 -or
    ![Environment]::Is64BitProcess -or [Environment]::MachineName -ine $ExpectedHost) { throw 'Host or runtime mismatch' }
$principal=[Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Admin required' }
$actualId=[Microsoft.Win32.Registry]::GetValue('HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Cryptography','MachineGuid','')
if (!$actualId -or $actualId -ine $MachineId) { throw 'Unapproved host' }
$mutex=[Threading.Mutex]::new($false,'Global\RaccoonAdminToolkit.WindowsIOC')
$held=$false
try {
    try { $held=$mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $held=$true }
    if (!$held) { throw 'Busy' }
    $feed=ConvertFrom-Json -InputObject $FeedJson
    Assert-IocFeed $feed
    $result=Invoke-IocScan $feed $Deep $Offline $Sql
    $json=ConvertTo-Json -InputObject $result -Depth 7 -Compress
    if ([Text.Encoding]::UTF8.GetByteCount($json) -gt 1048576) { throw 'Report too large' }
    [pscustomobject]@{Request=$Request;Json=$json}
} finally {
    if ($held) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}

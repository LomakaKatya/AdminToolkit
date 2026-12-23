function Read-IocFeed {
    $bytes=Read-IocTrusted 'feed.json' 262144
    $signature=Read-IocTrusted 'feed.sig' 1024
    $cert=[Security.Cryptography.X509Certificates.X509Certificate2]::new((Read-IocTrusted 'publisher.cer' 16384))
    try {
        if ($cert.Thumbprint -ne $policy.Publisher -or $cert.NotBefore -gt (Get-Date) -or $cert.NotAfter -lt (Get-Date)) {
            throw 'Untrusted signer'
        }
        $key=[Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPublicKey($cert)
        try {
            if ($key.KeySize -lt 2048 -or !$key.VerifyData($bytes,$signature,
                [Security.Cryptography.HashAlgorithmName]::SHA256,[Security.Cryptography.RSASignaturePadding]::Pkcs1)) {
                throw 'Invalid signature'
            }
        } finally { if ($key) { $key.Dispose() } }
    } finally { $cert.Dispose() }
    $json=[Text.UTF8Encoding]::new($false,$true).GetString($bytes)
    $feed=ConvertFrom-Json -InputObject $json
    Assert-IocFeed $feed
    if ($feed.Version -cne $policy.FeedVersion) { throw 'Unexpected feed version' }
    return $json
}

function Assert-IocPolicy($PolicyObject) {
    Assert-IocRecord $PolicyObject @('Publisher','FeedVersion','Clients')
    if ($PolicyObject.Publisher -isnot [string] -or $PolicyObject.Publisher -notmatch '^[0-9a-f]{40}$' -or
        $PolicyObject.FeedVersion -isnot [string] -or $PolicyObject.Clients -isnot [array]) { throw 'Invalid policy' }
    $ids=@{}
    $machines=@{}
    foreach ($c in $PolicyObject.Clients) {
        Assert-IocRecord $c @('Id','Operators','SqlOperators','RetentionDays','Hosts')
        Assert-IocId $c.Id
        if ($ids.ContainsKey($c.Id) -or $c.Operators -isnot [array] -or $c.SqlOperators -isnot [array] -or
            $c.Hosts -isnot [array] -or !$c.Hosts.Count -or ($c.RetentionDays -isnot [int] -and $c.RetentionDays -isnot [long]) -or
            $c.RetentionDays -lt 1 -or $c.RetentionDays -gt 365) { throw 'Invalid client' }
        $ids[$c.Id]=1
        foreach ($sid in ($c.Operators+$c.SqlOperators)) {
            if ($sid -isnot [string] -or $sid -notmatch '^S-1-[\d-]+$') { throw 'Expected operator SID' }
        }
        $hostIds=@{}
        foreach ($server in $c.Hosts) {
            Assert-IocRecord $server @('Id','Computer','Target','MachineGuid')
            Assert-IocId $server.Id
            foreach ($field in 'Computer','Target','MachineGuid') { Assert-IocText $server.$field 253 }
            if ($server.Computer -notmatch '^[a-z0-9][a-z0-9_-]{0,62}$' -or
                ($server.Target -ne '.' -and $server.Target -notmatch '^[a-z0-9][a-z0-9.-]+$') -or
                $server.MachineGuid -notmatch '^[\da-f]{8}(-[\da-f]{4}){3}-[\da-f]{12}$' -or
                $machines.ContainsKey($server.MachineGuid) -or $hostIds.ContainsKey($server.Id)) { throw 'Invalid or duplicate host' }
            $machines[$server.MachineGuid]=1
            $hostIds[$server.Id]=1
        }
    }
}

function Get-IocSession($Server) {
    if ($Server.Target -eq '.') { return }
    $available=@(Get-PSSession | Where-Object {
        $_.ComputerName -ieq $Server.Target -and $_.State -eq 'Opened' -and $_.Availability -eq 'Available'
    })
    foreach ($session in $available) {
        $info=$session.Runspace.ConnectionInfo
        if ($info -isnot [System.Management.Automation.Runspaces.WSManConnectionInfo]) { continue }
        if ($info.ConnectionUri.Host -ine $Server.Target -or $info.NoEncryption) { continue }
        if ($info.AuthenticationMechanism -eq 'Kerberos' -or
            ($info.ConnectionUri.Scheme -eq 'https' -and !$info.SkipCACheck -and !$info.SkipCNCheck -and !$info.SkipRevocationCheck)) {
            return $session
        }
    }
    throw 'No approved open session'
}

function Complete-IocRequest($Task,$Packets,$Failure) {
    $record=$Task.Record
    $record.End=[DateTimeOffset]::UtcNow.ToString('o')
    if ($Task.Clock.Elapsed.TotalSeconds -gt 600) { $failure='Timeout' }
    try {
        if ($Packets.Count -ne 1 -or $Packets[0].Request -isnot [string] -or $Packets[0].Request -cne $record.Job) { throw 'Invalid envelope' }
        $record.Report=Read-IocReport $Packets[0].Json $Task.Server.Computer $record.Feed $record.Deep $record.Offline $record.Sql
        $record.Json=$Packets[0].Json
        if (!$failure) { $record.Status=$record.Report.Status }
    } catch { if (!$failure) { $failure='Invalid or missing report' } }
    $record.Failure=$failure
    $name='job-'+[datetime]::UtcNow.ToString('yyyyMMddHHmmssfff')+'-'+$record.Job+'.dpapi'
    try {
        $payload=$record.PSObject.Copy()
        $payload.Report=$null
        Save-IocPrivate $name (ConvertTo-Json -InputObject $payload -Depth 5 -Compress)
        Write-IocAudit 'Result' ($record.Job+'/'+$record.Status)
    } catch {
        $record.Status='FAILED'
        $record.Failure='Archive or audit write failed'
    }
    Write-Host ("  {0,-20} {1} {2}" -f $record.HostId,$record.Status,$record.Failure)
    if ($record.Report) {
        foreach ($issue in $record.Report.CoverageIssues) {
            if ($issue.Stage -eq 'OfflineCleanup') { Write-Host $issue.Detail -ForegroundColor Yellow }
        }
    }
    return $record
}

function Invoke-IocBatch($Servers,[bool]$Deep,[bool]$Offline,[bool]$Sql) {
    if ($operatorSid -notin $client.Operators -or ($Sql -and $operatorSid -notin $client.SqlOperators)) { throw 'Access denied' }
    $feedJson=Read-IocFeed
    $batch=[guid]::NewGuid().ToString('N')
    $pending=[Collections.Generic.Queue[object]]::new()
    $running=[Collections.Generic.List[object]]::new()
    $results=[Collections.Generic.List[object]]::new()
    foreach ($server in $Servers) {
        if ($server -notin $client.Hosts) { throw 'Unknown target' }
        $pending.Enqueue($server)
    }
    $total=$pending.Count
    while ($pending.Count -or $running.Count) {
        while ($pending.Count -and $running.Count -lt 3) {
            $server=$pending.Dequeue()
            $record=[pscustomobject]@{
                Job=[guid]::NewGuid().ToString('N');Batch=$batch;Client=$client.Id;Operator=$operatorSid
                HostId=$server.Id;MachineGuid=$server.MachineGuid;Feed=$policy.FeedVersion
                Start=[DateTimeOffset]::UtcNow.ToString('o');End='';Deep=$Deep;Offline=$Offline;Sql=$Sql
                Status='FAILED';Failure='';Json='';Report=$null
            }
            $task=[pscustomobject]@{Record=$record;Server=$server;Handle=$null;Local=$null;Clock=[Diagnostics.Stopwatch]::StartNew();Late=$false}
            $failure='Audit unavailable'
            try {
                Write-IocAudit 'Start' ($record.Job+'/'+$server.Id)
                $failure='No approved session'
                $session=Get-IocSession $server
                $parameters=@($record.Job,$server.Computer,$server.MachineGuid,$feedJson,$Deep,$Offline,$Sql)
                $failure='Execution failed or host mismatch'
                Write-Host "  $($server.Id) ... " -ForegroundColor Cyan
                if ($session) {
                    $task.Handle=Invoke-Command -Session $session -ScriptBlock $worker -ArgumentList $parameters -AsJob -ErrorAction Stop
                    $running.Add($task)
                } else {
                    $task.Local=[PowerShell]::Create()
                    [void]$task.Local.AddScript($worker.ToString())
                    foreach ($parameter in $parameters) { [void]$task.Local.AddArgument($parameter) }
                    $task.Handle=$task.Local.BeginInvoke()
                    $running.Add($task)
                }
            } catch {
                if ($task.Local) { $task.Local.Dispose() }
                $results.Add((Complete-IocRequest $task @() $failure))
            }
        }
        foreach ($task in $running.ToArray()) {
            $job=$task.Handle
            $waiting=if ($task.Local) { !$job.IsCompleted } else { $job.State -notin 'Completed','Failed','Stopped','Disconnected','Blocked' }
            if ($waiting) {
                if (!$task.Late -and $task.Clock.Elapsed.TotalSeconds -gt 600) {
                    Write-Host "  $($task.Server.Id) FAILED / тайм-аут. Очікую безпечного завершення." -ForegroundColor Yellow
                    $task.Late=$true
                    try { Write-IocAudit 'FAILED-Timeout' $task.Record.Job }
                    catch { Write-Host '  FAILED / аудит недоступний' -ForegroundColor Yellow }
                }
                continue
            }
            $packets=@()
            $failure=''
            try {
                if ($task.Local) {
                    $packets=@($task.Local.EndInvoke($job))
                    if ($task.Local.Streams.Error.Count) { $failure='Local runtime error' }
                } else {
                    if ($job.State -ne 'Completed' -or $job.ChildJobs[0].State -ne 'Completed') { throw 'Failed job' }
                    $packets=@(Receive-Job -Job $job -ErrorAction Stop)
                }
            } catch { $failure='Session or execution error' }
            finally {
                if ($task.Local) { $task.Local.Dispose() }
                elseif ($job.State -in 'Completed','Failed','Stopped') { Remove-Job -Job $job -ErrorAction SilentlyContinue }
            }
            $results.Add((Complete-IocRequest $task $packets $failure))
            [void]$running.Remove($task)
        }
        Write-Progress -Activity 'Windows IOC Scanner' -Status "$($results.Count) / $total" -PercentComplete (100*$results.Count/$total)
        if ($running.Count) { Start-Sleep -Milliseconds 350 }
    }
    Write-Progress -Activity 'Windows IOC Scanner' -Completed
    return $results.ToArray()
}

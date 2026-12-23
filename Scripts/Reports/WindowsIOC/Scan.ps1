# Private collector. Only called by the verified local entry or its WSMan script block.
function Format-IocField($Value) {
    $s = ([string]$Value -replace '[\p{Cc}\p{Cf}]',' ').Trim()
    if (!$s) { return '-' }
    return $s.Substring(0,[Math]::Min(512,$s.Length))
}

function Add-IocIssue($Stage,$Detail) {
    if ($issues.Count -ge 400) {
        if ($issues.Count -eq 400) { $issues.Add([pscustomobject]@{Stage='Coverage';Detail='Issue limit reached'}) }
        return
    }
    $issues.Add([pscustomobject]@{Stage=$Stage;Detail=(Format-IocField $Detail)})
}

function Add-IocFinding($Level,$Kind,$Location,$Detail) {
    if ($hits.Count -ge 450) {
        if (!$state.Limited) { Add-IocIssue 'Findings' 'Finding limit reached'; $state.Limited=$true }
        if ($Level -eq 'Review') { return }
        for ($i=0; $i -lt $hits.Count; $i++) {
            if ($hits[$i].Level -eq 'Review') { $hits.RemoveAt($i); break }
        }
        if ($hits.Count -ge 450) { return }
    }
    $hits.Add([pscustomobject]@{Level=$Level;Kind=$Kind;Location=(Format-IocField $Location);Detail=(Format-IocField $Detail)})
}

function Test-IocText($Kind,$Location,[string]$Text,[string]$Name='') {
    # Do not return arbitrary command lines, script text or registry data.
    foreach ($rule in $textRules) {
        $matched = switch ($rule.Type) {
            'ValueName' { $Name -eq $rule.Value }
            'Suffix' { $Text -match ([regex]::Escape($rule.Value) + '(?=["\s]|$)') }
            'Tool' { $Text.IndexOf($rule.Value,[StringComparison]::OrdinalIgnoreCase) -ge 0 }
        }
        if ($matched) {
            Add-IocFinding $rule.Level $Kind $Location ($rule.Type + ' ' + $rule.Value + ' / ' + $rule.Source)
            return
        }
    }
}

function Test-IocPath([string]$Path) {
    # Reject UNC, providers, relative segments, ADS, mapped drives and reparse ancestors before opening.
    if ($Path -notmatch '^[a-z]:\\' -or $Path.Substring(2) -match '[:/]|[. ](\\|$)' -or
        !($fixedDrives -contains $Path.Substring(0,2))) { throw 'Not a local fixed path' }
    $current=$Path.Substring(0,3)
    foreach ($part in $Path.Substring(3).Split('\')) {
        if (!$part) { continue }
        $current=[IO.Path]::Combine($current,$part)
        try { $attr=[IO.File]::GetAttributes($current) }
        catch [IO.FileNotFoundException] { return $false }
        catch [IO.DirectoryNotFoundException] { return $false }
        if ($attr -band ([IO.FileAttributes]::ReparsePoint -bor [IO.FileAttributes]::Offline)) { throw 'Unsafe path' }
    }
    return $true
}

function Test-IocExcluded($Path) {
    return $Path -match '(?i)(^|\\)(?:EE-IR-[^\\]*|EE-IOC-[^\\]*|RaccoonAdminToolkit|quarantine[^\\]*|backup[^\\]*|backups|reports?|samples?|evidence|карантин[^\\]*|резервн[^\\]*)(\\|$)'
}

function Read-IocFile([string]$Path,[bool]$Known=$false,[bool]$Shortcut=$false) {
    try {
        if (Test-IocExcluded $Path) { return }
        if (!(Test-IocPath $Path)) { return }
        if ($visited.ContainsKey($Path)) { return }
        $visited[$Path]=$true
        $f = [IO.FileInfo]::new($Path)
        if ($Known) { Add-IocFinding 'Medium' 'KnownPath' $Path 'Known path, verify locally' }
        elseif (!$Shortcut) { Test-IocText 'FilePath' $Path $Path }
        if ($f.Length -gt 67108864 -or ($Shortcut -and $f.Length -gt 1048576)) {
            Add-IocIssue 'SizeLimit' $Path
            return
        }
        $fileClock=[Diagnostics.Stopwatch]::StartNew()
        $stream=[IO.File]::Open($Path,'Open','Read','ReadWrite')
        try {
            if ($Shortcut) {
                if ($stream.Length -gt 1048576) { throw 'Size limit' }
                # Passive string inspection avoids resolving shortcuts or accessing a network share.
                $buffer=[byte[]]::new([int]$stream.Length)
                if ($stream.Read($buffer,0,$buffer.Length) -ne $buffer.Length) { throw 'Short read' }
                $text=[Text.Encoding]::ASCII.GetString($buffer)+' '+[Text.Encoding]::Unicode.GetString($buffer)
                if ($buffer.Length -gt 1) { $text+=' '+[Text.Encoding]::Unicode.GetString($buffer,1,$buffer.Length-1) }
                Test-IocText 'StartupLink' $Path ($text -replace '\x00',' ')
                return
            }
            $sha=[Security.Cryptography.SHA256]::Create()
            try {
                $buffer=[byte[]]::new(131072)
                $total=0
                while (($n=$stream.Read($buffer,0,$buffer.Length)) -gt 0) {
                    $total+=$n
                    if ($total -gt 67108864 -or $fileClock.Elapsed.TotalSeconds -ge 5) {
                        Add-IocIssue 'FileBudget' $Path
                        return
                    }
                    [void]$sha.TransformBlock($buffer,0,$n,$buffer,0)
                }
                [void]$sha.TransformFinalBlock($buffer,0,0)
                $hash=[BitConverter]::ToString($sha.Hash).Replace('-','')
                if ($hashes.ContainsKey($hash)) { Add-IocFinding 'High' 'KnownHash' $Path ($hash+' / '+$hashes[$hash]) }
                if ($total -ne $f.Length -or [IO.File]::GetLastWriteTimeUtc($Path) -ne $f.LastWriteTimeUtc) {
                    Add-IocIssue 'FileChanged' $Path
                }
            } finally { $sha.Dispose() }
        } finally { $stream.Dispose() }
    } catch { Add-IocIssue 'File' "$Path / $($_.Exception.GetType().Name)" }
}

function Read-IocDirectory($Root,[bool]$Deep) {
    $queue=[Collections.Generic.Queue[string]]::new()
    $queue.Enqueue($Root)
    while ($queue.Count) {
        $dir=$queue.Dequeue()
        if (Test-IocExcluded $dir) { continue }
        try {
            if ($Deep -and $deepClock.Elapsed.TotalSeconds -ge $MaxDeepSeconds) { throw 'Limit' }
            if (!(Test-IocPath $dir)) { continue }
            foreach ($entry in [IO.Directory]::EnumerateFileSystemEntries($dir)) {
                if ($Deep -and ($state.Count -ge $MaxHashFiles -or $deepClock.Elapsed.TotalSeconds -ge $MaxDeepSeconds -or
                    $queue.Count -gt 20000)) { throw 'Limit' }
                if (Test-IocExcluded $entry) { continue }
                try {
                    $attr=[IO.File]::GetAttributes($entry)
                    if ($attr -band ([IO.FileAttributes]::ReparsePoint -bor [IO.FileAttributes]::Offline)) {
                        Add-IocIssue 'SkippedLinkOrOffline' $entry
                        continue
                    }
                    if ($attr -band [IO.FileAttributes]::Directory) {
                        if ($Deep) { $queue.Enqueue($entry) }
                    } elseif (!$Deep) {
                        if ($entry -match '\.lnk$') { Read-IocFile $entry $false $true }
                        else { Read-IocFile $entry }
                    } elseif ($entry -match '\.(exe|dll|scr)$' -and !$visited.ContainsKey($entry)) {
                        $state.Count++
                        Read-IocFile $entry
                    }
                } catch { Add-IocIssue 'Entry' $entry }
            }
        } catch {
            if ($_.Exception.Message -eq 'Limit') {
                Add-IocIssue 'DeepHash' 'File, queue or time budget reached'
                $state.Stop=$true
                return
            }
            Add-IocIssue 'Directory' $dir
        }
    }
}

function Read-IocKey($Base,$Sub,$Label,$Mode,$Profile,$Depth=0) {
    $key=$null
    try {
        $key=$Base.OpenSubKey($Sub,$false)
        if (!$key) { return }
        if ($Mode -eq 'Install') {
            Test-IocText 'InstalledTool' $Label ([string]$key.GetValue('DisplayName','','DoNotExpandEnvironmentNames'))
            return
        }
        foreach ($name in $key.GetValueNames()) {
            if ($Mode -eq 'Folders' -and $name -notin 'Startup','Common Startup') { continue }
            if ($key.GetValueKind($name) -notin 'String','ExpandString','MultiString') { continue }
            $v=($key.GetValue($name,'','DoNotExpandEnvironmentNames') -join ' ')
            if ($Mode -eq 'Folders') {
                if (!$Profile -and $v -match '%(USERPROFILE|APPDATA)%') { Add-IocIssue 'Startup' $Label; continue }
                $v=$v -replace '(?i)%USERPROFILE%',($Profile.Replace('$','$$'))
                $v=$v -replace '(?i)%APPDATA%',("$Profile\AppData\Roaming".Replace('$','$$'))
                $v=$v -replace '(?i)%ProgramData%',($programData.Replace('$','$$'))
                if ($v -match '%') { Add-IocIssue 'Startup' "$Label / unresolved"; continue }
                Read-IocDirectory $v $false
            } else {
                Test-IocText 'Registry' "$Label\$name" $v $name
                if ($name -in 'Debugger','MonitorProcess' -and $v) {
                    Add-IocFinding 'Review' 'RegistryOverride' "$Label\$name" 'Inspect locally'
                }
            }
        }
        if ($Mode -in 'Recursive','Uninstall') {
            if ($Depth -ge 6 -and $key.SubKeyCount) { Add-IocIssue 'RegistryDepth' $Label; return }
            $childMode=if ($Mode -eq 'Uninstall') { 'Install' } else { $Mode }
            foreach ($child in $key.GetSubKeyNames()) {
                Read-IocKey $key $child "$Label\$child" $childMode $Profile ($Depth+1)
            }
        }
    } catch { Add-IocIssue 'Registry' "$Label / $($_.Exception.GetType().Name)" }
    finally { if ($key) { $key.Dispose() } }
}

function Read-IocRegistry($Sid,$Profile,$Label) {
    foreach ($view in 'Registry64','Registry32') {
        $base=$null
        $root=$null
        try {
            if ($Sid) {
                $base=[Microsoft.Win32.RegistryKey]::OpenBaseKey('Users',$view)
                $root=$base.OpenSubKey($Sid,$false)
                if (!$root) { throw 'Hive unavailable' }
            } else {
                $root=[Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine',$view)
            }
            $cv='Software\Microsoft\Windows\CurrentVersion'
            $nt='Software\Microsoft\Windows NT\CurrentVersion'
            foreach ($path in "$cv\Run","$cv\RunOnce","$cv\Policies\Explorer\Run","$nt\Winlogon") {
                Read-IocKey $root $path "$Label\$view\$path" 'Values' $Profile
            }
            foreach ($path in "$nt\Image File Execution Options","$nt\SilentProcessExit",
                'Software\Microsoft\Windows\CurrentVersion\Group Policy\Scripts',
                'Software\Microsoft\Windows\CurrentVersion\Group Policy\State\Machine\Scripts') {
                Read-IocKey $root $path "$Label\$view\$path" 'Recursive' $Profile
            }
            Read-IocKey $root "$cv\Explorer\User Shell Folders" "$Label\$view\Startup" 'Folders' $Profile
            Read-IocKey $root "$cv\Uninstall" "$Label\$view\Uninstall" 'Uninstall' $Profile
        } catch { Add-IocIssue 'RegistryView' "$Label / $view" }
        finally {
            if ($root) { $root.Dispose() }
            if ($base) { $base.Dispose() }
        }
    }
}

function Test-IocLoaded($Sid) {
    $key=[Microsoft.Win32.Registry]::Users.OpenSubKey($Sid,$false)
    if (!$key) { return $false }
    $key.Dispose()
    return $true
}

function Get-IocHiveSnapshot($Dir) {
    if (!(Test-IocPath $Dir)) { throw 'Missing profile' }
    foreach ($path in [IO.Directory]::EnumerateFiles($Dir,'NTUSER.DAT*')) {
        if ([IO.Path]::GetFileName($path) -notmatch '^NTUSER\.DAT(\.LOG[12]?)?$') { continue }
        if (!(Test-IocPath $path)) { throw 'Hive file disappeared' }
        $f=[IO.FileInfo]::new($path)
        [pscustomobject]@{Name=$f.Name;Length=$f.Length;Ticks=$f.LastWriteTimeUtc.Ticks}
    }
}

function New-IocHiveFolder($work) {
    if (Test-IocPath $work) { throw 'Work directory exists' }
    $acl=[Security.AccessControl.DirectorySecurity]::new()
    $acl.SetSecurityDescriptorSddlForm('O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)')
    [void][IO.Directory]::CreateDirectory($work,$acl)
}

function Copy-IocHiveFiles($before,$Dir,$work) {
    foreach ($f in $before) {
        $src=[IO.Path]::Combine($Dir,$f.Name)
        if ($f.Length -gt 536870912 -or !(Test-IocPath $src)) { throw 'Invalid hive size or path' }
        [IO.File]::Copy($src,[IO.Path]::Combine($work,$f.Name),$false)
    }
}

function Clear-IocHiveCopy($work) {
    if (!(Test-IocPath $work)) { throw 'Work folder unavailable' }
    foreach ($file in [IO.Directory]::EnumerateFiles($work)) {
        if ([IO.Path]::GetFileName($file) -match '^NTUSER\.DAT(?:\..+)?$' -and (Test-IocPath $file)) {
            [IO.File]::Delete($file)
        }
    }
    [IO.Directory]::Delete($work,$false)
}

function Mount-IocCopy($mount,$work) {
    $reg=[IO.Path]::Combine([Environment]::SystemDirectory,'reg.exe')
    $null=& $reg load "HKU\$mount" "$work\NTUSER.DAT" 2>&1
    return ($LASTEXITCODE -eq 0)
}

function Dismount-IocCopy($mount) {
    $reg=[IO.Path]::Combine([Environment]::SystemDirectory,'reg.exe')
    $null=& $reg unload "HKU\$mount" 2>&1
    return ($LASTEXITCODE -eq 0)
}

function Read-IocOffline($Sid,$Dir) {
    $mount='EEIOC_'+[guid]::NewGuid().ToString('N')
    $work=[IO.Path]::Combine([Environment]::GetFolderPath('ProgramFiles'),$mount)
    $created=$false
    $loaded=$false
    $uncertain=$false
    try {
        if (Test-IocLoaded $Sid) { Read-IocRegistry $Sid $Dir $Sid; return }
        New-IocHiveFolder $work
        $created=$true
        $before=@(Get-IocHiveSnapshot $Dir | Sort-Object Name)
        if (!$before.Count -or $before.Name -notcontains 'NTUSER.DAT') { throw 'Missing hive' }
        Copy-IocHiveFiles $before $Dir $work
        $after=@(Get-IocHiveSnapshot $Dir | Sort-Object Name)
        if (!$after.Count -or (Compare-Object $before $after -Property Name,Length,Ticks) -or (Test-IocLoaded $Sid)) {
            Add-IocIssue 'OfflineRegistry' "$Sid / profile loaded or changed during copy"
            return
        }
        if (Test-IocLoaded $mount) { throw 'Mount exists' }
        $uncertain=$true
        if (!(Mount-IocCopy $mount $work)) { $uncertain=Test-IocLoaded $mount; throw 'Load failed' }
        $loaded=$true
        $uncertain=$false
        Read-IocRegistry $mount $Dir $Sid
    } catch { Add-IocIssue 'OfflineRegistry' "$Sid / $($_.Exception.GetType().Name)" }
    finally {
        if ($loaded) {
            try {
                if (Dismount-IocCopy $mount) { $loaded=$false }
            } catch { $loaded=$true }
        }
        if ($created -and !$loaded -and !$uncertain) {
            try {
                Clear-IocHiveCopy $work
                $created=$false
            } catch { $created=$true }
        }
        if ($created) {
            $issues.Insert(0,[pscustomobject]@{Stage='OfflineCleanup';Detail="Inspect HKU\$mount / $work"})
            $state.OfflineBlocked=$true
        }
    }
}
function Invoke-IocStage($Name,[scriptblock]$Body) {
    try { & $Body }
    catch { Add-IocIssue $Name ($_.Exception.GetType().Name) }
}

function Read-IocEvents {
    $since=(Get-Date).AddDays(-7)
    $sources=@(
        @{LogName='Security';Id=@(4624,4625,4720,4732,4627);StartTime=$since},
        @{LogName='Microsoft-Windows-TerminalServices-RemoteConnectionManager/Operational';Id=1149;StartTime=$since}
    )
    foreach ($filter in $sources) {
        try {
            $events=@(Get-WinEvent -FilterHashtable $filter -MaxEvents 2001 -ErrorAction Stop)
            if ($events.Count -gt 2000) { Add-IocIssue 'Events' ($filter.LogName+' / newest 2000 only') }
            foreach ($ev in ($events | Select-Object -First 2000)) {
                # Local XML only. Never render localized event messages or return raw XML.
                $xml=[xml]$ev.ToXml()
                $fields=@{}
                foreach ($node in $xml.SelectNodes("//*[local-name()='EventData']/*[local-name()='Data']")) {
                    $fields[$node.GetAttribute('Name')]=$node.InnerText
                }
                foreach ($node in $xml.SelectNodes("//*[local-name()='UserData']/*/*")) {
                    $fields[$node.LocalName]=$node.InnerText
                }
                $location="$($ev.Id) / $($ev.RecordId) / $($ev.TimeCreated.ToString('s'))"
                foreach ($address in $fields['IpAddress'],$fields['Param3']) {
                    if ($address -and $addresses.ContainsKey($address)) {
                        $indicator=$addresses[$address]
                        Add-IocFinding $indicator.Level 'EventIP' $location "$address / $($indicator.Source)"
                    }
                }
                if ($fields['TargetUserName'] -in $accounts -or $fields['Param1'] -in $accounts -or
                    ($fields['MemberSid'] -and $accountSids.ContainsKey($fields['MemberSid']))) {
                    $label='Account in historical event'
                    if ($fields['GroupMembership'] -match 'S-1-5-32-544\b|S-1-5-21-(?:\d+-){3}(?:512|519)\b' -or
                        $fields['TargetSid'] -eq 'S-1-5-32-544') { $label='Privileged group SID in historical event' }
                    Add-IocFinding 'Review' 'AccountEvent' $location $label
                }
            }
        } catch {
            if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') { Add-IocIssue 'Events' $filter.LogName }
        }
    }
}

function Read-IocSql($Service) {
    # Fixed, local shared-memory provider only. No SQL Browser or remote server name.
    $endpoint='lpc:.'
    if ($Service -match '^MSSQL\$([a-zA-Z0-9_]{1,16})$') { $endpoint+='\'+$Matches[1] }
    elseif ($Service -ne 'MSSQLSERVER') { Add-IocIssue 'SQLInstance' $Service; return }
    $cn=[Data.SqlClient.SqlConnection]::new("Server=$endpoint;Integrated Security=True;Connect Timeout=4;Pooling=False;Application Name=Windows IOC")
    try {
        $cn.Open()
        $queries=[ordered]@{
            Version="SELECT CONVERT(nvarchar(100),SERVERPROPERTY('ProductVersion'))"
            Port="SELECT DISTINCT CONVERT(nvarchar(12),port) FROM sys.dm_tcp_listener_states"
            Privileges="SELECT p.name FROM sys.server_role_members r JOIN sys.server_principals p ON r.member_principal_id=p.principal_id JOIN sys.server_principals g ON g.principal_id=r.role_principal_id WHERE g.name='sysadmin'"
            Shell="SELECT CONVERT(nvarchar(12),value_in_use) FROM sys.configurations WHERE name='xp_cmdshell'"
            Jobs="SELECT TOP(201) name FROM msdb.dbo.sysjobs WHERE enabled=1 ORDER BY name"
            Log="EXEC master.dbo.sp_readerrorlog 0,1,N'Login failed'"
        }
        foreach ($q in $queries.Keys) {
            $cmd=$cn.CreateCommand()
            $reader=$null
            try {
                $cmd.CommandText=$queries[$q]
                $cmd.CommandTimeout=5
                $reader=$cmd.ExecuteReader()
                $count=0
                while ($reader.Read()) {
                    if (++$count -gt 200) { Add-IocIssue 'SqlLimit' "$Service / $q"; break }
                    if ($q -eq 'Log') { continue }
                    $v=[string]$reader.GetValue(0)
                    Add-IocFinding 'Review' "SQL$q" $Service $v
                }
                if ($q -eq 'Privileges' -and !$count) { Add-IocIssue 'SQLPrivileges' "$Service / no visible members" }
                if ($q -eq 'Log') { Add-IocFinding 'Review' 'SqlLoginFailures' $Service "Current ERRORLOG matches: $count" }
            } catch { Add-IocIssue 'SqlQuery' "$Service / $q" }
            finally { if ($reader) { $reader.Dispose() }; $cmd.Dispose() }
        }
    } catch { Add-IocIssue 'SqlConnection' $Service }
    finally { $cn.Dispose() }
}

function Invoke-IocScan($Feed,[bool]$Deep,[bool]$Offline,[bool]$Sql,
    [ValidateRange(1,5000)][int]$MaxHashFiles=5000,[ValidateRange(1,120)][int]$MaxDeepSeconds=120) {
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $deepClock=[Diagnostics.Stopwatch]::new()
    $state=@{Count=0;Stop=$false;Limited=$false;OfflineBlocked=$false}
    $hits=[Collections.Generic.List[object]]::new()
    $issues=[Collections.Generic.List[object]]::new()
    $inventory=[Collections.Generic.List[object]]::new()
    $visited=@{}
    $hashes=@{}
    $addresses=@{}
    $accountSids=@{}
    $today=[datetime]::UtcNow.ToString('yyyy-MM-dd')
    foreach ($item in $Feed.Hashes) { $hashes[$item.SHA256]=$item.Source }
    foreach ($item in $Feed.Rules) {
        if ($item.Type -eq 'IP') {
            if ($item.ExpiresUTC -lt $today) { Add-IocIssue 'ExpiredIP' ($item.Value+' / '+$item.ExpiresUTC) }
            else { $addresses[$item.Value]=$item }
        }
    }
    $textRules=@($Feed.Rules | Where-Object { $_.Type -in 'ValueName','Suffix','Tool' } |
        Sort-Object { if ($_.Type -eq 'ValueName') { 0 } elseif ($_.Type -eq 'Suffix') { 1 } else { 2 } })
    $accounts=@($Feed.Rules | Where-Object Type -eq 'Account' | ForEach-Object { $_.Value })
    $fixedDrives=@(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | ForEach-Object { $_.DeviceID })
    if (!$fixedDrives.Count) { throw 'Local disks unavailable' }
    $programData=[Environment]::GetFolderPath('CommonApplicationData')
    foreach ($rule in $Feed.Rules) {
        if ($rule.Type -eq 'ProgramData') { Read-IocFile "$programData\$($rule.Value)" $true }
    }
    Read-IocRegistry '' '' 'HKLM'
    Read-IocDirectory "$programData\Microsoft\Windows\Start Menu\Programs\Startup" $false
    $deepRoots=[Collections.Generic.List[string]]::new()
    $scanned=@{}
    Invoke-IocStage 'Profiles' {
        foreach ($p in Get-CimInstance Win32_UserProfile) {
            if ($p.Special) { continue }
            $sid=[string]$p.SID
            try {
                if ($sid -notmatch '^S-1-[0-9-]+$' -or !$p.LocalPath) { throw 'Profile' }
                $roaming="$($p.LocalPath)\AppData\Roaming"
                foreach ($rule in $Feed.Rules) {
                    if ($rule.Type -eq 'Roaming') { Read-IocFile "$roaming\$($rule.Value)" $true }
                }
                Read-IocDirectory "$roaming\Microsoft\Windows\Start Menu\Programs\Startup" $false
                if (Test-IocLoaded $sid) {
                    Read-IocRegistry $sid $p.LocalPath $sid
                    $scanned[$sid]=1
                } elseif ($Offline -and !$state.OfflineBlocked -and !$p.Loaded) { Read-IocOffline $sid $p.LocalPath }
                else { Add-IocIssue 'OfflineRegistry' "$sid / hive not inspected" }
                $deepRoots.Add($roaming)
            } catch { Add-IocIssue 'Profile' $sid }
        }
    }
    Invoke-IocStage 'LoadedRegistry' {
        foreach ($sid in [Microsoft.Win32.Registry]::Users.GetSubKeyNames()) {
            if ($sid -match '^S-1-(5-21|12-1)-[\d-]+$' -and !$scanned.ContainsKey($sid)) {
                Read-IocRegistry $sid '' $sid
            }
        }
    }
    if ($Deep) {
        $deepRoots.Add($programData)
        $deepClock.Start()
        foreach ($d in $deepRoots) { if ($state.Stop) { break }; Read-IocDirectory $d $true }
        $deepClock.Stop()
    }
    Invoke-IocStage 'Processes' {
        foreach ($process in Get-CimInstance Win32_Process) {
            if (!$process.ExecutablePath -and $process.ProcessId -gt 4) {
                Add-IocIssue 'ProcessPath' ("PID "+$process.ProcessId)
            }
            Test-IocText 'Process' $process.ProcessId "$($process.ExecutablePath) $($process.CommandLine)"
        }
    }
    Invoke-IocStage 'Services' {
        foreach ($service in Get-CimInstance Win32_Service) {
            Test-IocText 'Service' $service.Name "$($service.Name) $($service.PathName)"
            if ($service.Name -match '^(MSSQLSERVER$|MSSQL\$|SQLSERVERAGENT$|SQLAgent\$|SQLBrowser$)') {
                $inventory.Add([pscustomobject]@{
                    Name=Format-IocField $service.Name
                    State=Format-IocField $service.State
                    StartName=Format-IocField $service.StartName
                    ProcessId=Format-IocField $service.ProcessId
                })
                if ($Sql -and $service.Name -match '^(MSSQLSERVER$|MSSQL\$)') {
                    if ($service.State -eq 'Running') { Read-IocSql $service.Name }
                    else { Add-IocIssue 'SqlStopped' $service.Name }
                }
            }
        }
    }
    Invoke-IocStage 'Tasks' {
        foreach ($task in Get-ScheduledTask) {
            foreach ($a in $task.Actions) {
                if (!$a.PSObject.Properties['Execute']) { Add-IocIssue 'TaskAction' $task.TaskName; continue }
                Test-IocText 'Task' "$($task.TaskPath)$($task.TaskName)" "$($a.Execute) $($a.Arguments)"
            }
        }
    }
    Invoke-IocStage 'TCP' {
        foreach ($c in Get-NetTCPConnection) {
            if ($addresses.ContainsKey($c.RemoteAddress)) {
                $item=$addresses[$c.RemoteAddress]
                Add-IocFinding $item.Level 'TCP' $c.OwningProcess "$($c.RemoteAddress):$($c.RemotePort) / $($item.Source)"
            }
        }
    }
    Invoke-IocStage 'Accounts' {
        $role=(Get-CimInstance Win32_ComputerSystem).DomainRole
        if ($role -ge 4) { Add-IocIssue 'AD' 'DC / live directory queries excluded by offline policy' }
        else {
            foreach ($u in Get-CimInstance Win32_UserAccount -Filter 'LocalAccount=True') {
                if ($u.Name -in $accounts) {
                    $accountSids[$u.SID]=1
                    Add-IocFinding 'Review' 'LocalAccount' $u.SID "$($u.Name) / Disabled=$($u.Disabled)"
                    Add-IocIssue 'Privileges' "$($u.SID) / effective nested membership not verified"
                }
            }
        }
    }
    Read-IocEvents
    foreach ($class in 'CommandLineEventConsumer','ActiveScriptEventConsumer','__FilterToConsumerBinding') {
        Invoke-IocStage $class {
            foreach ($w in Get-CimInstance -Namespace root/subscription -ClassName $class) {
                if ($class -eq '__FilterToConsumerBinding') {
                    Add-IocFinding 'Review' 'WmiBinding' $class 'Permanent binding, inspect locally'
                    continue
                }
                $value=if ($class -eq 'CommandLineEventConsumer') { "$($w.ExecutablePath) $($w.CommandLineTemplate)" } else { $w.ScriptText }
                Test-IocText 'WmiIOC' $w.Name $value
                Add-IocFinding 'Review' 'WmiPersistence' $w.Name $class
            }
        }
    }
    $findings=$hits.ToArray()
    $coverage=$issues.ToArray()
    return [ordered]@{
        Version='2.0'
        Host=[Environment]::MachineName
        Time=[DateTimeOffset]::UtcNow.ToString('o')
        FeedVersion=$Feed.Version
        Status=Get-IocStatus $findings $coverage
        DurationSeconds=[math]::Round($clock.Elapsed.TotalSeconds,2)
        DeepHash=$Deep
        DeepFiles=$state.Count
        OfflineRegistry=$Offline
        SqlAudit=$Sql
        SQLInventory=$inventory.ToArray()
        Findings=$findings
        CoverageIssues=$coverage
    }
}

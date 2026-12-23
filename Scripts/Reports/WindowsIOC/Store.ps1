# Per-administrator history. Audit and exports use the same DPAPI scope as reports.
function New-IocPrivateFolder($Path) {
    $acl=[Security.AccessControl.DirectorySecurity]::new()
    $acl.SetSecurityDescriptorSddlForm("D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;$operatorSid)")
    $part=$Path.Substring(0,3)
    foreach ($name in $Path.Substring(3).Split('\')) {
        $part=[IO.Path]::Combine($part,$name)
        if ([IO.Directory]::Exists($part) -and ([IO.File]::GetAttributes($part) -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'Redirected store'
        }
    }
    [void][IO.Directory]::CreateDirectory($Path,$acl)
    $actual=[IO.Directory]::GetAccessControl($Path)
    if (!$actual.AreAccessRulesProtected) { throw 'Inherited permissions on private store' }
    foreach ($rule in $actual.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) {
        if ($rule.IdentityReference.Value -notin $operatorSid,'S-1-5-18') { throw 'Unexpected store principal' }
    }
}

function Save-IocPrivate($Name,[string]$Text) {
    $path=[IO.Path]::Combine($store,$Name)
    $data=[Security.Cryptography.ProtectedData]::Protect(
        [Text.Encoding]::UTF8.GetBytes($Text),[Text.Encoding]::UTF8.GetBytes($client.Id+'/'+$Name),'CurrentUser')
    $outFile=[IO.File]::Open($path,'CreateNew','Write','None')
    try { $outFile.Write($data,0,$data.Length); $outFile.Flush($true) }
    finally { $outFile.Dispose() }
}

function Write-IocAudit($Action,$Key) {
    $event=[ordered]@{Time=[DateTimeOffset]::UtcNow.ToString('o');SID=$operatorSid;Client=$client.Id;Action=$Action;Key=$Key}
    Save-IocPrivate ('audit-'+[guid]::NewGuid().ToString('N')+'.dpapi') (ConvertTo-Json -InputObject $event -Compress)
}

function Read-IocPrivate($Name) {
    $path=[IO.Path]::Combine($store,$Name)
    $file=[IO.FileInfo]::new($path)
    if (!$file.Exists -or $file.Length -gt 8388608 -or $file.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw 'Invalid archive'
    }
    $bytes=[Security.Cryptography.ProtectedData]::Unprotect(
        [IO.File]::ReadAllBytes($path),[Text.Encoding]::UTF8.GetBytes($client.Id+'/'+$Name),'CurrentUser')
    return [Text.Encoding]::UTF8.GetString($bytes)
}

function Get-IocHistory {
    Write-IocAudit 'History' 'list'
    foreach ($file in Get-ChildItem -LiteralPath $store -Filter 'job-*.dpapi' -File | Sort-Object Name -Descending) {
        try {
            if ($file.Name -notmatch '^job-\d{17}-[a-f0-9]{32}\.dpapi$') { continue }
            $record=ConvertFrom-Json -InputObject (Read-IocPrivate $file.Name)
            if ($record.Client -cne $client.Id -or $record.Operator -ne $operatorSid) { throw 'Identity mismatch' }
            $target=@($client.Hosts | Where-Object { $_.Id -ceq $record.HostId -and $_.MachineGuid -eq $record.MachineGuid })
            if ($target.Count -ne 1) { continue }
            $time=[datetimeoffset]::ParseExact($record.End,'o',[cultureinfo]::InvariantCulture)
            if ($time -lt [DateTimeOffset]::UtcNow.AddDays(-$client.RetentionDays)) { continue }
            if ($record.Json) {
                $record.Report=Read-IocReport $record.Json $target[0].Computer $record.Feed $record.Deep $record.Offline $record.Sql
                if ($record.Status -cne 'FAILED' -and $record.Report.Status -cne $record.Status) { throw 'Status mismatch' }
            }
            elseif ($record.Status -cne 'FAILED') { throw 'Missing report' }
            $record
        } catch { Write-Host '  FAILED | Пошкоджений або недоступний запис історії.' -ForegroundColor Yellow }
    }
}

function ConvertTo-IocCsvCell($Value) {
    $s=[string]$Value -replace '[\p{Cc}\p{Cf}]',' '
    if ($s -match '^\s*[=+@\-＝＋＠－]') { $s=([string][char]39)+$s }
    return '"'+$s.Replace('"','""')+'"'
}

function Export-IocRecord($Record) {
    Write-IocAudit 'Export' $Record.Job
    $rows=[Collections.Generic.List[string]]::new()
    $rows.Add('"Level","Kind","Location","Detail"')
    $html=[Text.StringBuilder]::new()
    [void]$html.Append('<!doctype html><html lang="uk"><meta charset="utf-8"><title>Windows IOC</title><body>')
    [void]$html.Append('<h1>Windows IOC Scanner</h1><table><tr><th>Рівень</th><th>Джерело</th><th>Розташування</th><th>Деталі</th></tr>')
    function Add-IocRow($Level,$Kind,$Location,$Detail) {
        $cells=@($Level,$Kind,$Location,$Detail)
        $rows.Add((($cells | ForEach-Object { ConvertTo-IocCsvCell $_ }) -join ','))
        [void]$html.Append('<tr>')
        foreach ($value in $cells) { [void]$html.Append('<td>'+[Net.WebUtility]::HtmlEncode([string]$value)+'</td>') }
        [void]$html.Append('</tr>')
    }
    Add-IocRow $Record.Status $Record.Client $Record.HostId "$($Record.End) / $($Record.Feed) / $($Record.Failure)"
    if ($Record.Report) {
        foreach ($f in $Record.Report.Findings) { Add-IocRow $f.Level $f.Kind $f.Location $f.Detail }
        foreach ($i in $Record.Report.CoverageIssues) { Add-IocRow 'LIMIT' $i.Stage '-' $i.Detail }
        foreach ($s in $Record.Report.SQLInventory) { Add-IocRow 'SQL' $s.Name $s.StartName "$($s.State) / $($s.ProcessId)" }
    }
    [void]$html.Append('</table></body></html>')
    $prefix='export-'+$Record.Job+'-'+[guid]::NewGuid().ToString('N').Substring(0,8)
    Save-IocPrivate "$prefix.html.dpapi" $html.ToString()
    Save-IocPrivate "$prefix.csv.dpapi" ($rows -join [Environment]::NewLine)
    Save-IocPrivate "$prefix.json.dpapi" (ConvertTo-Json -InputObject $Record -Depth 9)
    Write-Host "  $store\$prefix.*.dpapi" -ForegroundColor Cyan
}

function Get-IocStorePath($Id) {
    $root=[Environment]::GetFolderPath('LocalApplicationData')
    if ($root -notmatch '^[A-Z]:\\' -or [IO.DriveInfo]::new($root.Substring(0,3)).DriveType -ne 'Fixed') { throw 'Local storage required' }
    $store="$root\RaccoonAdminToolkit\Reports\WindowsIOC\$Id"
    New-IocPrivateFolder $store
    return $store
}

# Shared validation. Nothing from a report or a feed becomes PowerShell code.
function Assert-IocRecord($Value, [string[]]$Fields) {
    if ($Value -isnot [pscustomobject] -or @($Value.PSObject.Properties).Count -ne $Fields.Count) {
        throw 'Invalid record'
    }
    foreach ($field in $Fields) {
        if ($null -eq $Value.PSObject.Properties[$field]) { throw "Missing $field" }
    }
}

function Assert-IocText($Value, $Limit=512) {
    if ($Value -isnot [string] -or [string]::IsNullOrWhiteSpace($Value) -or
        $Value.Length -gt $Limit -or $Value -match '[\p{Cc}\p{Cf}]') { throw 'Invalid text' }
}

function Assert-IocId($Value) {
    Assert-IocText $Value 64
    if ($Value -cnotmatch '^[a-zA-Z0-9][a-zA-Z0-9_-]*$') { throw 'Invalid ID' }
}

function Assert-IocFeed($Feed) {
    Assert-IocRecord $Feed @('Schema','Version','Hashes','Rules')
    if ($Feed.Schema -isnot [int] -and $Feed.Schema -isnot [long]) { throw 'Invalid schema' }
    if ($Feed.Schema -ne 1 -or $Feed.Version -isnot [string] -or
        $Feed.Version -cnotmatch '^\d{4}\.\d{2}\.\d{2}\.[0-9]{1,6}$') { throw 'Invalid feed version' }
    $seen = @{}
    foreach ($collection in 'Hashes','Rules') {
        if ($Feed.$collection -isnot [array] -or $Feed.$collection.Count -gt 2000) { throw 'Invalid feed size' }
    }
    if (!$Feed.Hashes.Count -or !$Feed.Rules.Count) { throw 'Empty feed' }
    foreach ($item in $Feed.Hashes) {
        Assert-IocRecord $item @('SHA256','Source')
        Assert-IocText $item.Source 128
        Assert-IocText $item.SHA256 64
        if ($item.SHA256 -notmatch '^[A-F0-9]{64}$' -or $seen.ContainsKey($item.SHA256)) { throw 'Invalid hash' }
        $seen[$item.SHA256] = 1
    }
    foreach ($item in $Feed.Rules) {
        Assert-IocRecord $item @('Type','Value','Level','Source','ExpiresUTC')
        foreach ($name in 'Type','Value','Level','Source') { Assert-IocText $item.$name 128 }
        $key = $item.Type + ':' + $item.Value
        if ($seen.ContainsKey($key) -or $item.Level -cnotmatch '^(High|Medium|Review)$') { throw 'Invalid rule' }
        $seen[$key] = 1
        if ($item.ExpiresUTC -isnot [string]) { throw 'Invalid expiry' }
        if ($item.Type -ceq 'IP') {
            $ip = [Net.IPAddress]::Parse($item.Value)
            if ($ip.ToString() -ne $item.Value) { throw 'Invalid IP' }
            [void][datetime]::ParseExact($item.ExpiresUTC,'yyyy-MM-dd',[cultureinfo]::InvariantCulture)
        } elseif ($item.ExpiresUTC.Length) { throw 'Unexpected expiry' }
        switch -CaseSensitive ($item.Type) {
            'IP' { }
            'ValueName' { }
            'Tool' { if ($item.Level -ne 'Review') { throw 'Tools are context only' } }
            'Account' {
                if ($item.Level -ne 'Review' -or $item.Value -notmatch '^[\w.-]{1,32}$') { throw 'Invalid account' }
            }
            'Suffix' {
                if (!$item.Value.StartsWith('\') -or $item.Level -ne 'Medium') { throw 'Invalid suffix' }
            }
            { $_ -cmatch '^(ProgramData|Roaming)$' } {
                if ($item.Value -notmatch '^[\w-][\w. -]*(\\[\w-][\w. -]*)*$' -or
                    $item.Value -match '[. ](\\|$)' -or $item.Level -ne 'Medium') { throw 'Unsafe relative path' }
            }
            default { throw 'Unknown rule type' }
        }
    }
}

function Get-IocStatus($Findings,$Issues) {
    foreach ($f in $Findings) {
        if ($f.Level -in 'High','Medium') { return 'IOC DETECTED' }
    }
    if ($Issues.Count) { return 'INCOMPLETE' }
    if ($Findings.Count) { return 'REVIEW REQUIRED' }
    return 'NO IOC FOUND'
}

function Read-IocReport($Json,$ExpectedHost,$Version,$Deep,$Offline,$Sql) {
    if ($Json -isnot [string] -or !$Json.Length -or [Text.Encoding]::UTF8.GetByteCount($Json) -gt 1048576 -or
        !$Json.TrimStart().StartsWith('{')) { throw 'Missing or oversized report' }
    $r = ConvertFrom-Json -InputObject $Json -ErrorAction Stop
    Assert-IocRecord $r @('Version','Host','Time','Status','DurationSeconds','OfflineRegistry','DeepHash','DeepFiles',
        'SQLInventory','Findings','CoverageIssues','FeedVersion','SqlAudit')
    foreach ($k in 'Version','Host','Time','Status','FeedVersion') { Assert-IocText $r.$k 80 }
    if ($r.Version -cne '2.0' -or $r.Host -ine $ExpectedHost -or $r.FeedVersion -cne $Version) { throw 'Report mismatch' }
    [void][datetimeoffset]::ParseExact($r.Time,'o',[cultureinfo]::InvariantCulture)
    foreach ($k in 'DeepHash','OfflineRegistry','SqlAudit') {
        if ($r.$k -isnot [bool]) { throw 'Invalid mode' }
    }
    if ($r.DeepHash -ne $Deep -or $r.OfflineRegistry -ne $Offline -or $r.SqlAudit -ne $Sql) { throw 'Mode mismatch' }
    if (($r.DeepFiles -isnot [int] -and $r.DeepFiles -isnot [long]) -or $r.DeepFiles -lt 0 -or
        $r.DeepFiles -gt 5000 -or (!$Deep -and $r.DeepFiles) -or
        ($r.DurationSeconds -isnot [double] -and $r.DurationSeconds -isnot [int] -and $r.DurationSeconds -isnot [long]) -or
        [double]::IsNaN($r.DurationSeconds) -or $r.DurationSeconds -lt 0 -or $r.DurationSeconds -gt 86400) { throw 'Invalid counters' }
    foreach ($k in 'SQLInventory','Findings','CoverageIssues') {
        if ($r.$k -isnot [array] -or $r.$k.Count -gt 2000) { throw 'Invalid collection' }
    }
    foreach ($f in $r.Findings) {
        Assert-IocRecord $f @('Level','Kind','Location','Detail')
        foreach ($k in 'Level','Kind','Location','Detail') { Assert-IocText $f.$k }
        if ($f.Level -cnotmatch '^(High|Medium|Review)$') { throw 'Unknown severity' }
    }
    foreach ($issue in $r.CoverageIssues) {
        Assert-IocRecord $issue @('Stage','Detail')
        Assert-IocText $issue.Stage
        Assert-IocText $issue.Detail
    }
    foreach ($row in $r.SQLInventory) {
        Assert-IocRecord $row @('Name','State','StartName','ProcessId')
        foreach ($k in 'Name','State','StartName','ProcessId') { Assert-IocText $row.$k }
    }
    if ($r.Status -cne (Get-IocStatus $r.Findings $r.CoverageIssues)) { throw 'Inconsistent status' }
    return $r
}

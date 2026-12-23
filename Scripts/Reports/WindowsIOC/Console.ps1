function Read-IocSelection($Count,$Prompt,[bool]$Multiple=$false) {
    $raw=(Microsoft.PowerShell.Utility\Read-Host -Prompt $Prompt)
    if (!$raw -or $raw -eq '0') { return }
    if ($Multiple -and $raw -eq '*') { return 0..($Count-1) }
    $numbers=@($raw -split '\s*,\s*' | Select-Object -Unique)
    if (!$Multiple -and $numbers.Count -ne 1) { throw 'Оберіть один номер.' }
    foreach ($number in $numbers) {
        if ($number -notmatch '^[1-9]\d{0,5}$' -or [int]$number -gt $Count) { throw 'Перевірте номери.' }
        [int]$number-1
    }
}

function Show-IocDetail($Record) {
    Write-IocAudit 'Detail' $Record.Job
    $r=$Record.Report
    Write-Host "  $($Record.HostId) | $($Record.Status) $($Record.Failure) | $($Record.End)" -ForegroundColor Cyan
    Write-Host "  База $($Record.Feed) | DeepHash $($Record.Deep) | Offline $($Record.Offline) | SQL $($Record.Sql)"
    if (!$r) { return }
    Write-Host "  $($r.DurationSeconds) с | DeepHash, файлів $($r.DeepFiles) | Знахідки $($r.Findings.Count) | Обмеження $($r.CoverageIssues.Count)"
    foreach ($f in $r.Findings) {
        $color=if ($f.Level -eq 'Review') { 'Cyan' } else { 'Yellow' }
        Write-Host "  [$($f.Level)] $($f.Kind) / $($f.Location)" -ForegroundColor $color
        Write-Host "      $($f.Detail)"
    }
    foreach ($issue in $r.CoverageIssues) { Write-Host "  [!] $($issue.Stage) / $($issue.Detail)" -ForegroundColor Yellow }
    foreach ($service in $r.SQLInventory) {
        Write-Host "  [SQL] $($service.Name) / $($service.State) / $($service.StartName) / PID $($service.ProcessId)"
    }
    Write-Host '  Відсутність збігів не гарантує безпеки. Review потребує перевірки контексту.' -ForegroundColor DarkGray
}

function Compare-IocRecords($Current,$Previous) {
    if (!$Current.Report -or !$Previous.Report -or $Previous.MachineGuid -ne $Current.MachineGuid -or
        $Current.Status -eq 'FAILED' -or $Previous.Status -eq 'FAILED') { throw 'Потрібні два звіти одного сервера.' }
    Write-IocAudit 'Compare' ($Previous.Job+'/'+$Current.Job)
    Write-Host "  $($Previous.End) -> $($Current.End) | $($Previous.Feed) -> $($Current.Feed)"
    if ($Current.Feed -ne $Previous.Feed -or $Current.Deep -ne $Previous.Deep -or $Current.Offline -ne $Previous.Offline -or
        $Current.Sql -ne $Previous.Sql -or $Current.Report.CoverageIssues.Count -or $Previous.Report.CoverageIssues.Count) {
        Write-Host '  Умови відрізняються або є обмеження. Зникнення збігу не доводить усунення загрози.' -ForegroundColor Yellow
    }
    function Get-IocLines($Report) {
        foreach ($f in $Report.Findings) { "$($f.Level) | $($f.Kind) | $($f.Location) | $($f.Detail)" }
        foreach ($i in $Report.CoverageIssues) { "LIMIT | $($i.Stage) | $($i.Detail)" }
    }
    $before=@(Get-IocLines $Previous.Report)
    $after=@(Get-IocLines $Current.Report)
    $changes=@(Compare-Object -ReferenceObject $before -DifferenceObject $after)
    if (!$changes.Count) { Write-Host '  Змін у збігах та обмеженнях немає.' }
    foreach ($change in $changes) {
        $sign=if ($change.SideIndicator -eq '=>') { '+' } else { '-' }
        Write-Host "  $sign $($change.InputObject)"
    }
}

function Show-IocList($Records) {
    if (!$Records.Count) { Write-Host '  Немає звітів за цей період.'; return }
    foreach ($status in 'IOC DETECTED','INCOMPLETE','REVIEW REQUIRED','NO IOC FOUND','FAILED') {
        $count=@($Records | Where-Object Status -eq $status).Count
        if ($count) { Write-Host ("  {0,-18} {1}" -f $status,$count) -ForegroundColor Cyan }
    }
    for ($i=0;$i -lt $Records.Count;$i++) {
        $item=$Records[$i]
        $summary=if ($item.Report) { "IOC $($item.Report.Findings.Count) / обмежень $($item.Report.CoverageIssues.Count)" } else { $item.Failure }
        Write-Host ("  {0,3}. {1}  {2,-16} {3,-17} {4}" -f ($i+1),$item.End.Substring(0,19),$item.HostId,$item.Status,$summary)
    }
    if ($Records.Count -eq 1) { Show-IocDetail $Records[0] }
    while ($true) {
        $idx=@(Read-IocSelection $Records.Count 'Номер звіту, 0 назад')
        if (!$idx.Count) { return }
        $selected=$Records[$idx[0]]
        Show-IocDetail $selected
        Write-Host '  1. Порівняти з попереднім   2. Експорт JSON / CSV / HTML (DPAPI)   0. Назад'
        switch (Read-RaccoonKey -Prompt 'Дія') {
            '1' {
                $last=@(Get-IocHistory | Where-Object {
                    $_.MachineGuid -eq $selected.MachineGuid -and $_.End -lt $selected.End -and $_.Status -ne 'FAILED'
                } | Select-Object -First 1)
                if ($last.Count) { Compare-IocRecords $selected $last[0] }
                else { Write-Host '  Немає попередньої перевірки.' }
            }
            '2' { Export-IocRecord $selected }
        }
    }
}

function Start-IocConsole {
    $ProgressPreference='Continue'
    $allowed=@($policy.Clients | Where-Object { $operatorSid -in $_.Operators })
    if (!$allowed.Count) { throw 'Немає дозволених клієнтів для цього SID.' }
    Write-RaccoonHeader -SectionName 'Windows IOC Scanner'
    for ($i=0;$i -lt $allowed.Count;$i++) { Write-Host "  $($i+1). $($allowed[$i].Id)" }
    $idx=@(Read-IocSelection $allowed.Count 'Клієнт, 0 назад')
    if (!$idx.Count) { return }
    $client=$allowed[$idx[0]]
    $store=Get-IocStorePath $client.Id
    Write-IocAudit 'Open' $client.Id
    while ($true) {
        Write-RaccoonHeader -SectionName "Windows IOC Scanner / $($client.Id)"
        Write-Host '  1. Швидка перевірка'
        Write-Host '  2. Розширена перевірка з DeepHash'
        Write-Host "  3. Історія, порівняння та експорт за $($client.RetentionDays) дн."
        Write-Host '  0. Назад'
        $choice=Read-RaccoonKey -Prompt 'Обери пункт'
        if ($choice -in '0','esc') { return }
        try {
            if ($choice -eq '3') {
                Show-IocList @(Get-IocHistory)
            } elseif ($choice -in '1','2') {
                for ($i=0;$i -lt $client.Hosts.Count;$i++) {
                    $target=$client.Hosts[$i]
                    $label=if ($target.Target -eq '.') { 'локально' } else { $target.Target }
                    Write-Host "  $($i+1). $($target.Id) / $label"
                }
                $indices=@(Read-IocSelection $client.Hosts.Count 'Сервери (1,3 або * для всіх), 0 назад' $true)
                if (!$indices.Count) { continue }
                $selected=@($client.Hosts[$indices])
                $offline=Confirm-RaccoonAction -Prompt 'Окремо перевірити копії NTUSER.DAT незавантажених профілів?'
                $sql=$false
                if ($operatorSid -in $client.SqlOperators) {
                    $sql=Confirm-RaccoonAction -Prompt 'Додати читання локального SQL через shared memory?'
                }
                $deep=($choice -eq '2')
                Write-Host "  $($client.Id) / $($selected.Id -join ', ') / DeepHash=$deep / Offline=$offline / SQL=$sql"
                if (!(Confirm-RaccoonAction -Prompt 'Розпочати діагностику вибраних серверів?')) { continue }
                Show-IocList @(Invoke-IocBatch $selected $deep $offline $sql)
            } else { continue }
        } catch { Write-Host ('  FAILED | '+(Format-IocField $_.Exception.Message)) -ForegroundColor Yellow }
        Pause-RaccoonToolkit
    }
}

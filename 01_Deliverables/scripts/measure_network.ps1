# ROUND12 L3 - gateway byte/request meter (PS 5.1). Read-only parse of gateway.log.
# Counts only controller-plane traffic that traverses the GET-only gateway.
# External L0/download traffic is NOT visible here; the run report must state that limitation.
param(
    [string]$LogPath = 'C:\ProgramData\ClashAutoNode-L3\evidence\gateway.log',
    [string]$OutJson = '',
    [int]$SinceLine = 0,
    [string]$SinceTime = '',
    [int]$BudgetMB = 20,
    [int]$WarnMB = 16
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}

$lines = @()
if (Test-Path -LiteralPath $LogPath) { $lines = @(Get-Content -LiteralPath $LogPath) }
$totalLines = $lines.Count

$forwardGet = 0; $forwardBytes = [int64]0
$reject = 0; $deny = 0; $forwardNonGet = 0
$firstTs = ''; $lastTs = ''
$sample = New-Object System.Collections.ArrayList

for ($i = $SinceLine; $i -lt $lines.Count; $i++) {
    $ln = $lines[$i]
    if ($ln -notmatch '^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3})\s+(.+)$') { continue }
    $ts = $Matches[1]; $body = $Matches[2]
    if ($SinceTime -and ($ts -lt $SinceTime)) { continue }
    if (-not $firstTs) { $firstTs = $ts }
    $lastTs = $ts

    if ($body -match '^FORWARD\s+(\w+)\s+path=(\S+).*?->(\d+)\s+bytes=(\d+)') {
        $m = $Matches[1]; $path = $Matches[2]; $code = [int]$Matches[3]; $bytes = [int64]$Matches[4]
        if ($m -eq 'GET') { $forwardGet++; $forwardBytes += $bytes } else { $forwardNonGet++ }
        if ($sample.Count -lt 200) { [void]$sample.Add([pscustomobject]@{ts=$ts;method=$m;path=$path;code=$code;bytes=$bytes}) }
    } elseif ($body -match '^REJECT\s+method=(\S+)\s+path=(\S+)') {
        $reject++
    } elseif ($body -match '^DENY\s+path=(\S+)') {
        $deny++
    }
}

$mb = [math]::Round($forwardBytes / 1MB, 4)
$result = [ordered]@{
    generatedAt      = (Get-Date).ToString('o')
    logPath          = $LogPath
    totalLogLines    = $totalLines
    sinceLine        = $SinceLine
    sinceTime        = $SinceTime
    firstTs          = $firstTs
    lastTs           = $lastTs
    forwardGetCount  = $forwardGet
    forwardBytes     = $forwardBytes
    forwardMB        = $mb
    rejectCount      = $reject
    denyCount        = $deny
    forwardNonGetCount = $forwardNonGet
    budgetMB         = $BudgetMB
    warnMB           = $WarnMB
    warnReached      = ($forwardBytes -ge ($WarnMB * 1MB))
    hardLimitReached = ($forwardBytes -ge ($BudgetMB * 1MB))
    note             = 'Gateway controller-plane bytes only. External L0/speedtest traffic is not counted; C3 speedtest is disabled.'
    recent           = @($sample)
}
$json = $result | ConvertTo-Json -Depth 5
if ($OutJson) { [IO.File]::WriteAllText($OutJson, $json, (New-Object Text.UTF8Encoding($false))) }
$json

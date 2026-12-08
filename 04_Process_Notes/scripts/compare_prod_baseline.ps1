# ROUND12 L3 - compare current production tree against an A1 baseline CSV (PS 5.1).
# Read-only: never writes into the production tree. Emits JSON + a detail CSV.
param(
    [Parameter(Mandatory=$true)][string]$BaselineCsv,
    [Parameter(Mandatory=$true)][string]$Root,
    [Parameter(Mandatory=$true)][string]$OutJson,
    [string]$OutCsv
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}

$base = @(Import-Csv -LiteralPath $BaselineCsv)
$cur = @{}
Get-ChildItem -LiteralPath $Root -Recurse -File -Force -ErrorAction Stop | ForEach-Object {
    $rel = $_.FullName.Substring($Root.Length).TrimStart('\') -replace '/','\'
    $h = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
    $cur[$rel] = [pscustomobject]@{
        rel = $rel
        size = [int64]$_.Length
        lw  = $_.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss.fff')
        sha = $h
    }
}

$changed = New-Object System.Collections.ArrayList
$removed = New-Object System.Collections.ArrayList
$unchanged = 0
foreach ($b in $base) {
    if (-not $cur.ContainsKey($b.rel)) { [void]$removed.Add($b.rel); continue }
    $c = $cur[$b.rel]
    $fields = @()
    if ([int64]$c.size -ne [int64]$b.size) { $fields += 'size' }
    if ($c.sha.ToLowerInvariant() -ne ([string]$b.sha256).ToLowerInvariant()) { $fields += 'sha256' }
    try {
        $bt = [datetime]::Parse($b.lastWrite, [Globalization.CultureInfo]::InvariantCulture)
        $ct = [datetime]::Parse($c.lw,  [Globalization.CultureInfo]::InvariantCulture)
        if ($bt.Ticks -ne $ct.Ticks) { $fields += 'lastWrite' }
    } catch { $fields += 'timeParseError' }
    if ($fields.Count -gt 0) {
        [void]$changed.Add([pscustomobject]@{
            rel=$b.rel; fields=($fields -join '|')
            baseSize=$b.size; curSize=$c.size
            baseSha=$b.sha256; curSha=$c.sha
            baseLw=$b.lastWrite; curLw=$c.lw
        })
    } else { $unchanged++ }
}
$baseRels = @($base | ForEach-Object { $_.rel })
$added = @($cur.Keys | Where-Object { $baseRels -notcontains $_ } | Sort-Object)

$result = [ordered]@{
    generatedAt   = (Get-Date).ToString('o')
    root          = $Root
    baselineCsv   = $BaselineCsv
    baselineCount = $base.Count
    currentCount  = $cur.Count
    unchanged     = $unchanged
    changedCount  = $changed.Count
    removedCount  = $removed.Count
    addedCount    = $added.Count
    changed       = @($changed)
    removed       = @($removed)
    added         = @($added)
    verdict       = if ($changed.Count -eq 0 -and $removed.Count -eq 0 -and $added.Count -eq 0) { 'IDENTICAL' } else { 'DIFF' }
}
$json = $result | ConvertTo-Json -Depth 6
[IO.File]::WriteAllText($OutJson, $json, (New-Object Text.UTF8Encoding($false)))
if ($OutCsv) {
    $rows = @()
    foreach ($x in $changed) { $rows += [pscustomobject]@{kind='changed';rel=$x.rel;detail=$x.fields;base=$x.baseSha;cur=$x.curSha} }
    foreach ($r in $removed) { $rows += [pscustomobject]@{kind='removed';rel=$r;detail='missing';base='';cur=''} }
    foreach ($a in $added)   { $rows += [pscustomobject]@{kind='added';rel=$a;detail='new';base='';cur=''} }
    $rows | Export-Csv -LiteralPath $OutCsv -NoTypeInformation -Encoding UTF8
}
"verdict=$($result.verdict) unchanged=$unchanged changed=$($changed.Count) removed=$($removed.Count) added=$($added.Count)"
"json=$OutJson"

#Requires -Version 5.1
<#
    Run-TagProfileTests.ps1 - v2.6.13 节点标签筛选 / 多方案解析 离线单测

    覆盖：
      T01 ConvertTo-TagArray 规范化（字符串/中文逗号/分号/空白/数组/null）
      T02 Test-NodeTagAllowed（Include OR、Exclude 优先、空 Include 不限）
      T03 Resolve-ActiveTagProfile（命中/回退/空方案/hashtable/字符串规范化）
      T04 Get-ArchivePool 集成：Include 只留命中节点
      T05 Get-ArchivePool 集成：Exclude 排除
      T06 Exclude 优先于 Include
      T07 不传标签参数 = 不过滤（老调用零行为变化）
      T08 TagReasons 记录拒绝原因
      T09 当前节点即使标签符合也不进候选池（既有行为回归）
    退出码：0 全过；1 有失败。
#>

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'lib\Selector.psm1') -Force

$script:Pass = 0
$script:Fail = 0
function Check([string]$Id, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { $script:Pass++; Write-Host ("PASS {0}  {1}" -f $Id, $Detail) }
    else { $script:Fail++; Write-Host ("FAIL {0}  {1}" -f $Id, $Detail) -ForegroundColor Red }
}

$now = Get-Date '2026-12-08 10:00:00'
$pol = New-SelectorPolicy

function New-GoodStat {
    param($Now = (Get-Date))
    $s = New-NodeStat
    $s = Update-NodeDelayStat -Stat $s -Ok $true -DelayMs 80 -Now $Now
    $s = Update-NodeSpeedStat -Stat $s -Mbps 25 -Now $Now
    return $s
}

function New-ThreeStats {
    param($Now = (Get-Date))
    $h = @{}
    foreach ($n in @('A', 'B', 'C')) { $h[$n] = New-GoodStat -Now $Now }
    return $h
}

function Pool-Names {
    param($Pool)
    return @($Pool | ForEach-Object { [string]$_.Node })
}

# ---------- T01 标签规范化 ----------
$t1a = ConvertTo-TagArray '日本, 美国，香港; 新加坡'
Check 'T01a 字符串多分隔符' (($t1a.Count -eq 4) -and ($t1a -contains '日本') -and ($t1a -contains '美国') -and ($t1a -contains '香港') -and ($t1a -contains '新加坡')) ("got=" + ($t1a -join '|'))
$t1b = ConvertTo-TagArray @('日本', ' 美国 ', '', $null)
Check 'T01b 数组去空白/空项' (($t1b.Count -eq 2) -and ($t1b[0] -eq '日本') -and ($t1b[1] -eq '美国')) ("got=" + ($t1b -join '|'))
$t1c = ConvertTo-TagArray $null
Check 'T01c null 返回空（$null 或空数组均可）' ($null -eq $t1c -or @($t1c).Count -eq 0) 'empty'
$t1d = ConvertTo-TagArray @('日本,美国')
Check 'T01d 数组元素内逗号也拆分' (($t1d.Count -eq 2) -and ($t1d -contains '日本') -and ($t1d -contains '美国')) ("got=" + ($t1d -join '|'))

# ---------- T02 准入语义 ----------
$r = Test-NodeTagAllowed -NodeTags @('日本')
Check 'T02a 无任何条件=放行' ($r.Ok -and $r.Reason -eq 'tag_ok') $r.Reason

$r = Test-NodeTagAllowed -NodeTags @('日本') -IncludeTags @('日本', '美国')
Check 'T02b Include OR 命中' ($r.Ok) $r.Reason

$r = Test-NodeTagAllowed -NodeTags @('香港') -IncludeTags @('日本', '美国')
Check 'T02c Include 不命中拒绝' ((-not $r.Ok) -and $r.Reason -eq 'only_tags_no_match') $r.Reason

$r = Test-NodeTagAllowed -NodeTags @('日本', '备用') -ExcludeTags @('备用')
Check 'T02d Exclude 命中拒绝' ((-not $r.Ok) -and $r.Reason -eq 'exclude_tag:备用') $r.Reason

$r = Test-NodeTagAllowed -NodeTags @('日本') -IncludeTags @('日本') -ExcludeTags @('日本')
Check 'T02e Exclude 优先于 Include' ((-not $r.Ok) -and $r.Reason -like 'exclude_tag:*') $r.Reason

$r = Test-NodeTagAllowed -NodeTags @('香港') -IncludeTags @() -ExcludeTags @()
Check 'T02f 空 Include 不限制' ($r.Ok) $r.Reason

$r = Test-NodeTagAllowed -NodeTags '日本, 美国' -IncludeTags '美国'
Check 'T02g 字符串标签与字符串条件' ($r.Ok) $r.Reason

# ---------- T03 方案解析 ----------
$p = Resolve-ActiveTagProfile $null
Check 'T03a null 配置=空方案' ($p.Found -eq $false -and $p.IncludeTags.Count -eq 0 -and $p.ExcludeTags.Count -eq 0) 'empty'

$cfg = [pscustomobject]@{
    Active   = '工作'
    Profiles = @(
        [pscustomobject]@{ Name = '工作'; IncludeTags = @('日本', '美国'); ExcludeTags = @('备用') },
        [pscustomobject]@{ Name = '娱乐'; IncludeTags = @('香港'); ExcludeTags = @() }
    )
}
$p = Resolve-ActiveTagProfile $cfg
Check 'T03b Active 命中' ($p.Found -and $p.Name -eq '工作' -and $p.IncludeTags.Count -eq 2 -and $p.ExcludeTags.Count -eq 1) ("name={0} inc={1}" -f $p.Name, ($p.IncludeTags -join '/'))

$cfgBad = [pscustomobject]@{
    Active   = '不存在'
    Profiles = @([pscustomobject]@{ Name = '全部'; IncludeTags = @(); ExcludeTags = @() })
}
$p = Resolve-ActiveTagProfile $cfgBad
Check 'T03c Active 找不到时 fail-open 不过滤（不擅自落到首个方案）' ($p.Found -eq $false -and $p.IncludeTags.Count -eq 0 -and $p.ExcludeTags.Count -eq 0) $p.Name

$cfgEmpty = [pscustomobject]@{ Active = 'x'; Profiles = @() }
$p = Resolve-ActiveTagProfile $cfgEmpty
Check 'T03d 无方案=空（不过滤）' ($p.Found -eq $false -and $p.IncludeTags.Count -eq 0) 'empty'

$cfgHash = @{
    Active   = '下载'
    Profiles = @(
        @{ Name = '工作'; IncludeTags = @('日本'); ExcludeTags = @() },
        @{ Name = '下载'; IncludeTags = '美国, 新加坡'; ExcludeTags = @('限速') }
    )
}
$p = Resolve-ActiveTagProfile $cfgHash
Check 'T03e hashtable 配置 + 字符串规范化' ($p.Found -and $p.Name -eq '下载' -and $p.IncludeTags.Count -eq 2 -and $p.ExcludeTags.Count -eq 1) ("inc={0}" -f ($p.IncludeTags -join '/'))

# ---------- T04-T09 候选池集成 ----------
$stats = New-ThreeStats -Now $now
$tags = @{ A = @('日本'); B = @('美国'); C = @() }

$pool = @(Get-ArchivePool -CurrentNode 'CUR' -Stats $stats -Policy $pol -MinSpeedMbps 8.0 -MaxAgeHours 6.0 -Now $now `
    -NodeTags $tags -IncludeTags @('日本') -ExcludeTags @())
$names = Pool-Names $pool
Check 'T04 Include 只留命中节点' (($names.Count -eq 1) -and ($names -contains 'A')) ("pool=" + ($names -join ','))

$pool = @(Get-ArchivePool -CurrentNode 'CUR' -Stats $stats -Policy $pol -MinSpeedMbps 8.0 -MaxAgeHours 6.0 -Now $now `
    -NodeTags $tags -IncludeTags @() -ExcludeTags @('美国'))
$names = Pool-Names $pool
Check 'T05 Exclude 排除命中节点' (($names.Count -eq 2) -and ($names -contains 'A') -and ($names -contains 'C') -and -not ($names -contains 'B')) ("pool=" + ($names -join ','))

$pool = @(Get-ArchivePool -CurrentNode 'CUR' -Stats $stats -Policy $pol -MinSpeedMbps 8.0 -MaxAgeHours 6.0 -Now $now `
    -NodeTags $tags -IncludeTags @('日本') -ExcludeTags @('日本'))
$names = Pool-Names $pool
Check 'T06 Exclude 优先（A 同时在 Include/Exclude）' ($names.Count -eq 0) ("pool=" + ($names -join ','))

$pool = @(Get-ArchivePool -CurrentNode 'CUR' -Stats $stats -Policy $pol -MinSpeedMbps 8.0 -MaxAgeHours 6.0 -Now $now)
$names = Pool-Names $pool
Check 'T07 不传标签参数=三节点全进池（老行为不变）' (($names.Count -eq 3) -and ($names -contains 'A') -and ($names -contains 'B') -and ($names -contains 'C')) ("pool=" + ($names -join ','))

$reasons = @{}
$pool = @(Get-ArchivePool -CurrentNode 'CUR' -Stats $stats -Policy $pol -MinSpeedMbps 8.0 -MaxAgeHours 6.0 -Now $now `
    -NodeTags $tags -IncludeTags @('日本') -ExcludeTags @() -TagReasons $reasons)
Check 'T08 TagReasons 记录未命中原因' (($reasons['B'] -eq 'only_tags_no_match') -and ($reasons['C'] -eq 'only_tags_no_match')) ("B={0} C={1}" -f $reasons['B'], $reasons['C'])

$pool = @(Get-ArchivePool -CurrentNode 'A' -Stats $stats -Policy $pol -MinSpeedMbps 8.0 -MaxAgeHours 6.0 -Now $now `
    -NodeTags $tags -IncludeTags @('日本') -ExcludeTags @())
$names = Pool-Names $pool
Check 'T09 当前节点即使符合标签也不进候选池' (($names.Count -eq 0) -and -not ($names -contains 'A')) ("pool=" + ($names -join ','))

# PSCustomObject 形式的 NodeTags（config JSON 反序列化）也要能读
$tagsObj = [pscustomobject]@{ A = @('日本'); B = @('美国'); C = @() }
$pool = @(Get-ArchivePool -CurrentNode 'CUR' -Stats $stats -Policy $pol -MinSpeedMbps 8.0 -MaxAgeHours 6.0 -Now $now `
    -NodeTags $tagsObj -IncludeTags @('美国'))
$names = Pool-Names $pool
Check 'T10 PSCustomObject 标签 map 兼容' (($names.Count -eq 1) -and ($names -contains 'B')) ("pool=" + ($names -join ','))

Write-Host ""
Write-Host ("==== TagProfile tests: PASS={0} FAIL={1} ====" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 } else { exit 0 }

# v2.6.5: "which group actually carries traffic" must be derived from /rules,
# not from a guess about selector membership. Getting this wrong makes every
# switch silently target an unused group (the classic "clicked switch, nothing
# happened"). These are the real functions from lib\Selector.psm1.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail) {
    if ($Ok) { "PASS $Name  ($Detail)" } else { "FAIL $Name  ($Detail)"; $script:fail++ }
}

Import-Module (Join-Path $root 'lib\Selector.psm1') -Force

function New-Rule([string]$Type, [string]$Proxy) {
    return [pscustomobject]@{ type = $Type; payload = 'x'; proxy = $Proxy }
}

# T01: the rule that appears most often wins (that is where traffic really goes).
$rules = @(
    (New-Rule 'DomainSuffix' '吹雪云'),
    (New-Rule 'GeoSite' '吹雪云'),
    (New-Rule 'GeoSite' '吹雪云'),
    (New-Rule 'Domain' '自动选择'),
    (New-Rule 'Match' '故障转移')
)
$pick = Select-ExitGroupFromRules -Rules $rules
Check 'T01 majority rule target wins' ($pick.Group -eq '吹雪云' -and [int]$pick.Hits -eq 3) ("$($pick.Group)/$($pick.Hits)")

# T02: on a tie the MATCH rule decides (that is the default route).
$tie = @(
    (New-Rule 'DomainSuffix' 'A组'),
    (New-Rule 'DomainSuffix' 'B组'),
    (New-Rule 'Match' 'B组')
)
$pick2 = Select-ExitGroupFromRules -Rules $tie
Check 'T02 tie broken by MATCH' ($pick2.Group -eq 'B组') ("$($pick2.Group)/$($pick2.Hits)")

# T03: DIRECT/REJECT never count as an exit group.
$noise = @(
    (New-Rule 'GeoSite' 'DIRECT'),
    (New-Rule 'GeoSite' 'DIRECT'),
    (New-Rule 'GeoSite' 'REJECT'),
    (New-Rule 'DomainSuffix' '真出口')
)
$pick3 = Select-ExitGroupFromRules -Rules $noise
Check 'T03 DIRECT/REJECT ignored' ($pick3.Group -eq '真出口' -and [int]$pick3.Hits -eq 1) ("$($pick3.Group)/$($pick3.Hits)")

# T04: no usable rules -> empty (caller falls back to the old heuristic).
$pick4 = Select-ExitGroupFromRules -Rules @()
Check 'T04 empty rules -> no exit group' ($pick4.Group -eq '' -and [int]$pick4.Hits -eq 0) 'fallback path'

# T05: exit group points straight at a leaf node -> the group itself is written.
$gi = @{
    '吹雪云'   = @{ Type = 'Selector'; Nodes = @(); Now = '🇰🇷韩国•移联01' }
    '自动选择' = @{ Type = 'URLTest';  Nodes = @(); Now = '🇯🇵日本•移联01' }
}
Check 'T05 leaf now -> group is the target' ((Get-ExitTarget -GroupInfo $gi -Name '吹雪云') -eq '吹雪云') 'selector stays target'

# T06: exit group currently points at a sub-group -> the sub-group is written.
$gi2 = @{
    '吹雪云'   = @{ Type = 'Selector'; Nodes = @(); Now = '自动选择' }
    '自动选择' = @{ Type = 'URLTest';  Nodes = @(); Now = '🇯🇵日本•移联01' }
}
Check 'T06 subgroup now -> descend one hop' ((Get-ExitTarget -GroupInfo $gi2 -Name '吹雪云') -eq '自动选择') 'descend to url-test group'

# T07: unknown group name must not throw.
Check 'T07 unknown group -> empty' ((Get-ExitTarget -GroupInfo $gi -Name '不存在') -eq '') 'no exception'

# T08: two hops deep still resolves to the deepest writable group.
$gi3 = @{
    'A' = @{ Type = 'Selector'; Nodes = @(); Now = 'B' }
    'B' = @{ Type = 'Selector'; Nodes = @(); Now = 'C' }
    'C' = @{ Type = 'URLTest';  Nodes = @(); Now = '节点1' }
}
Check 'T08 two hops resolve to deepest group' ((Get-ExitTarget -GroupInfo $gi3 -Name 'A') -eq 'C') 'A->B->C'

# T09: a cycle must terminate instead of looping forever.
$gi4 = @{
    'X' = @{ Type = 'Selector'; Nodes = @(); Now = 'Y' }
    'Y' = @{ Type = 'Selector'; Nodes = @(); Now = 'X' }
}
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$r9 = Get-ExitTarget -GroupInfo $gi4 -Name 'X'
$sw.Stop()
Check 'T09 cycle terminates' ($sw.ElapsedMilliseconds -lt 1000 -and $r9 -ne '') ("$r9 in $($sw.ElapsedMilliseconds)ms")

# T10: a leaf proxy that happens to exist as a key must never be descended into.
$gi5 = @{
    '吹雪云'   = @{ Type = 'Selector'; Nodes = @(); Now = '🇰🇷韩国•移联01' }
    '🇰🇷韩国•移联01' = @{ Type = 'Vmess'; Nodes = @(); Now = '' }
}
Check 'T10 leaf proxy is not a group' ((Get-ExitTarget -GroupInfo $gi5 -Name '吹雪云') -eq '吹雪云') 'type gate'
Check 'T11 non-group start -> empty' ((Get-ExitTarget -GroupInfo $gi5 -Name '🇰🇷韩国•移联01') -eq '') 'vmess start'

"RESULT fail=$script:fail"

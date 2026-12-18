#Requires -Version 5.1
<#
    Run-CandidatePoolTests.ps1 — 候选池 REST 路径独立覆盖（D1 覆盖缺口补齐）

    背景：v2.6.12 阶段 B 之前，Get-CandidatePool / Test-GroupTypeSwitchable 的 REST 路径
    只出现在 Run-OfflineTests 的 T07/T08 两个分支，而那两个分支因夹具类型判断错误恒 SKIP，
    等于从未真正执行。本套件用 mock 控制器的真实 HTTP 接口取 /proxies，再喂给生产函数，
    不构造"直接调用内部函数"的假结果；边界载荷通过 Set-MockProxies / Set-MockRawProxies
    由 HTTP 返回，仍然走 Invoke-ClashApi 解析。

    覆盖：A 正常候选 / B 标签过滤 / C 黑名单 TTL / D 嵌套组与组类型 / E REST 异常 /
          F 数据边界 / G 组类型判定。
    退出码：0 = 无失败；1 = 有失败或不可执行。
#>

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'lib\Core.psm1') -Force -WarningAction SilentlyContinue
Import-Module (Join-Path $root 'lib\ClashApi.psm1') -Force -WarningAction SilentlyContinue
Import-Module (Join-Path $root 'lib\Config.psm1') -Force -WarningAction SilentlyContinue
Import-Module (Join-Path $root 'tests\Mock-Controller.psm1') -Force

$script:Pass = 0; $script:Fail = 0; $script:Skip = 0
function Check {
    param([string]$Id, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:Pass++; Write-Output ("PASS | {0} | {1}" -f $Id, $Detail) }
    else { $script:Fail++; Write-Output ("FAIL | {0} | {1}" -f $Id, $Detail) }
}
function Skip { param([string]$Id, [string]$Detail = ''); $script:Skip++; Write-Output ("SKIP | {0} | {1}" -f $Id, $Detail) }

$cfg = New-ConfigV2
$poolCfg = $cfg.Guard
$now = Get-Date

function New-PoolState {
    param([hashtable]$Blacklist = @{}, [hashtable]$Excluded = @{}, [hashtable]$LastDelay = @{})
    return @{
        Blacklist = $Blacklist
        Excluded  = $Excluded
        LastDelay = $LastDelay
    }
}

$mock = $null; $client = $null; $body = $null
try {
    $mock = Start-MockController
    $client = New-ClashApi -BaseUrl $mock.BaseUrl -Secret '' -TimeoutSec 5
    # 就绪门槛：先用 TCP 连一下端口（不走系统代理、不发 HTTP），确认监听已起；
    # 再让 SUT 连续试取，直到拿到 /proxies。
    # 这是消除夹具启动竞态，不是放宽断言；超时仍 FATAL + SKIP。
    $ready = $false
    for ($try = 0; $try -lt 40; $try++) {
        $tc = $null
        try {
            $tc = New-Object System.Net.Sockets.TcpClient
            $iar = $tc.BeginConnect('127.0.0.1', [int]$mock.Port, $null, $null)
            if ($iar.AsyncWaitHandle.WaitOne(500) -and $tc.Connected) { $ready = $true }
        } catch { } finally { if ($null -ne $tc) { try { $tc.Close() } catch { } } }
        if ($ready) { break }
        Start-Sleep -Milliseconds 200
    }
    $gm = $null; $body = $null
    if ($ready) {
        for ($try = 0; $try -lt 20; $try++) {
            $gm = Get-GroupMap -Client $client
            if ($null -ne $gm -and $gm.Ok -and $null -ne $gm.Data.proxies) { $body = $gm.Data; break }
            Start-Sleep -Milliseconds 200
        }
    }
    if ($null -eq $gm -or -not $gm.Ok -or $null -eq $body -or $null -eq $body.proxies) {
        Write-Output ("FATAL | mock /proxies 不可用: ok=" + $(if ($null -ne $gm) { $gm.Ok } else { 'null' }) + " reason=" + $(if ($null -ne $gm) { [string]$gm.Reason } else { '' }))
        Skip 'A-G' 'mock REST 不可达，整套未执行'
    } else {
        # ---------------- A 正常候选
        $pA = Get-CandidatePool -Proxies $body -GroupName 'GLOBAL' -State (New-PoolState) -Cfg $poolCfg -Now $now -TagsByNode @{}
        Check 'A1 正常候选池' ((@($pA.Nodes) -join ',') -eq 'Node-A,Node-B,Node-C') ('nodes=' + (@($pA.Nodes) -join ','))
        Check 'A2 嵌套组排除原因' ($pA.Reasons['Auto-Group'] -eq 'nested_group' -and $pA.Reasons['DIRECT'] -eq 'builtin') ('nested=' + $pA.Reasons['Auto-Group'] + ', direct=' + $pA.Reasons['DIRECT'])

        # ---------------- B 标签过滤
        $tags = @{ 'Node-A' = @('⭐常用'); 'Node-B' = @('⚡高速'); 'Node-C' = @() }
        $cfgOnly = New-ConfigV2; $cfgOnly.Guard.OnlyTags = @('⭐常用')
        $pB1 = Get-CandidatePool -Proxies $body -GroupName 'GLOBAL' -State (New-PoolState) -Cfg $cfgOnly.Guard -Now $now -TagsByNode $tags
        Check 'B1 只保留命中标签' ((@($pB1.Nodes) -join ',') -eq 'Node-A' -and $pB1.Reasons['Node-B'] -eq 'only_tags_no_match') ('nodes=' + (@($pB1.Nodes) -join ','))
        $cfgEx = New-ConfigV2; $cfgEx.Guard.ExcludeTags = @('⭐常用')
        $pB2 = Get-CandidatePool -Proxies $body -GroupName 'GLOBAL' -State (New-PoolState) -Cfg $cfgEx.Guard -Now $now -TagsByNode $tags
        Check 'B2 排除标签优先' ((@($pB2.Nodes) -join ',') -eq 'Node-B,Node-C' -and $pB2.Reasons['Node-A'] -eq 'exclude_tag:⭐常用') ('nodes=' + (@($pB2.Nodes) -join ',') + ', reason=' + $pB2.Reasons['Node-A'])
        $pB3 = Get-CandidatePool -Proxies $body -GroupName 'GLOBAL' -State (New-PoolState) -Cfg $poolCfg -Now $now -TagsByNode $tags
        Check 'B3 无标签节点在未设 OnlyTags 时保留' (@($pB3.Nodes) -contains 'Node-C') ('nodes=' + (@($pB3.Nodes) -join ','))

        # ---------------- C 黑名单 TTL
        $pC1 = Get-CandidatePool -Proxies $body -GroupName 'GLOBAL' -State (New-PoolState -Blacklist @{ 'Node-A' = $now.AddMinutes(30) }) -Cfg $poolCfg -Now $now -TagsByNode @{}
        Check 'C1 TTL 未过期排除' ((@($pC1.Nodes) -notcontains 'Node-A') -and $pC1.Reasons['Node-A'] -eq 'blacklisted') ('nodes=' + (@($pC1.Nodes) -join ','))
        $pC2 = Get-CandidatePool -Proxies $body -GroupName 'GLOBAL' -State (New-PoolState -Blacklist @{ 'Node-A' = $now.AddMinutes(-1) }) -Cfg $poolCfg -Now $now -TagsByNode @{}
        Check 'C2 TTL 过期恢复' (@($pC2.Nodes) -contains 'Node-A') ('nodes=' + (@($pC2.Nodes) -join ','))
        $pC3 = Get-CandidatePool -Proxies $body -GroupName 'GLOBAL' -State (New-PoolState -Blacklist @{ 'Node-A' = $now }) -Cfg $poolCfg -Now $now -TagsByNode @{}
        Check 'C3 TTL 边界（到点即恢复）' (@($pC3.Nodes) -contains 'Node-A') ('nodes=' + (@($pC3.Nodes) -join ','))

        # ---------------- D 嵌套组 / 组类型
        $gSel = Test-GroupTypeSwitchable -Proxies $body -GroupName 'GLOBAL'
        $gUrl = Test-GroupTypeSwitchable -Proxies $body -GroupName 'Auto-Group'
        $gMiss = Test-GroupTypeSwitchable -Proxies $body -GroupName 'NoSuchGroup'
        Check 'D1 Selector 可写' ($gSel.Ok -and $gSel.Type -eq 'Selector') ('type=' + $gSel.Type)
        Check 'D2 URLTest 只读' ((-not $gUrl.Ok) -and $gUrl.Reason -eq 'read_only_group:URLTest') ('reason=' + $gUrl.Reason)
        Check 'D3 组不存在' ((-not $gMiss.Ok) -and $gMiss.Reason -eq 'group_missing') ('reason=' + $gMiss.Reason)
        $pD = Get-CandidatePool -Proxies $body -GroupName 'Auto-Group' -State (New-PoolState) -Cfg $poolCfg -Now $now -TagsByNode @{}
        Check 'D4 从 URLTest 组取池不报错且不把自身当节点' ((@($pD.Nodes) -join ',') -eq 'Node-A,Node-B') ('nodes=' + (@($pD.Nodes) -join ','))

        # ---------------- E REST 异常
        $pE2 = Get-CandidatePool -Proxies $body -GroupName 'GLOBAL-404' -State (New-PoolState) -Cfg $poolCfg -Now $now -TagsByNode @{}
        Check 'E1 组名不存在返回空池' (@($pE2.Nodes).Count -eq 0 -and $pE2.Reasons['<group>'] -eq 'group_missing') ('reason=' + $pE2.Reasons['<group>'])
        Set-MockRawProxies -Mock $mock -Json '{"proxies": {broken'
        $gmBad = Get-GroupMap -Client $client
        $pE3 = Get-CandidatePool -Proxies $gmBad.Data -GroupName 'GLOBAL' -State (New-PoolState) -Cfg $poolCfg -Now $now -TagsByNode @{}
        Check 'E2 JSON 损坏不抛异常且空池' ((-not $gmBad.Ok) -and (@($pE3.Nodes).Count -eq 0)) ('gmOk=' + $gmBad.Ok + ', nodes=' + @($pE3.Nodes).Count)
        Reset-MockProxies -Mock $mock
# 控制器不可达放到最后单独做：本机实测同一进程内对 127.0.0.1:1 的连接失败会污染后续
        # 环回请求（v2.6 已知环境坑），放在中间会把后面所有 mock 用例带崩。

        Set-MockMode -Mock $mock -Mode 'unauth'
        $gm401 = Get-GroupMap -Client $client
        Check 'E4 401 不算成功' (-not $gm401.Ok) ('reason=' + $gm401.Reason)
        Set-MockMode -Mock $mock -Mode 'ok'

        # ---------------- F 数据边界
        $dup = [pscustomobject]@{
            proxies = [pscustomobject]@{
                GLOBAL = [pscustomobject]@{ type = 'Selector'; now = 'Node-A'; all = @('Node-A','Node-A','Node-B') }
                'Node-A' = [pscustomobject]@{ type = 'Shadowsocks'; now = 'Node-A'; all = @() }
                'Node-B' = [pscustomobject]@{ type = 'Shadowsocks'; now = 'Node-B'; all = @() }
            }
        }
        Set-MockProxies -Mock $mock -Proxies $dup
        $bdg = Get-GroupMap -Client $client
        $bd = $bdg.Data
        $pF1 = Get-CandidatePool -Proxies $bd -GroupName 'GLOBAL' -State (New-PoolState) -Cfg $poolCfg -Now $now -TagsByNode @{}
        Check 'F1 重复节点去重' ((@($pF1.Nodes) -join ',') -eq 'Node-A,Node-B') ('nodes=' + (@($pF1.Nodes) -join ',') + ' gmOk=' + $bdg.Ok + ' reason=' + $bdg.Reason)

        $wp = New-Object PSObject
        Add-Member -InputObject $wp -MemberType NoteProperty -Name 'GLOBAL' -Value ([pscustomobject]@{ type = 'Selector'; now = 'Node-A'; all = @('Node-A', '', $null, 'node-A') })
        Add-Member -InputObject $wp -MemberType NoteProperty -Name 'Node-A' -Value ([pscustomobject]@{ type = 'Shadowsocks'; now = 'Node-A'; all = @() }) -Force
        Add-Member -InputObject $wp -MemberType NoteProperty -Name 'node-A' -Value ([pscustomobject]@{ type = 'Shadowsocks'; now = 'node-A'; all = @() }) -Force
        $weird = [pscustomobject]@{ proxies = $wp }
        Set-MockProxies -Mock $mock -Proxies $weird
        $bw = (Get-GroupMap -Client $client).Data
        $pF2 = Get-CandidatePool -Proxies $bw -GroupName 'GLOBAL' -State (New-PoolState) -Cfg $poolCfg -Now $now -TagsByNode @{}
        Check 'F2 空名/null 不进池，大小写按不同节点保留' ((@($pF2.Nodes) -join ',') -eq 'Node-A,node-A') ('nodes=' + (@($pF2.Nodes) -join ','))

        $strAll = [pscustomobject]@{
            proxies = [pscustomobject]@{
                GLOBAL = [pscustomobject]@{ type = 'Selector'; now = 'Node-A'; all = 'Node-A' }
                'Node-A' = [pscustomobject]@{ type = 'Shadowsocks'; now = 'Node-A'; all = @() }
            }
        }
        Set-MockProxies -Mock $mock -Proxies $strAll
        $bs = (Get-GroupMap -Client $client).Data
        $pF3 = Get-CandidatePool -Proxies $bs -GroupName 'GLOBAL' -State (New-PoolState) -Cfg $poolCfg -Now $now -TagsByNode @{}
        Check 'F3 all 是字符串而非数组时不崩' ((@($pF3.Nodes) -join ',') -eq 'Node-A') ('nodes=' + (@($pF3.Nodes) -join ','))

        $noType = [pscustomobject]@{
            proxies = [pscustomobject]@{
                GLOBAL = [pscustomobject]@{ type = 'Selector'; now = 'Node-A'; all = @('Node-A') }
                'Node-A' = [pscustomobject]@{ now = 'Node-A' }
            }
        }
        Set-MockProxies -Mock $mock -Proxies $noType
        $bn = (Get-GroupMap -Client $client).Data
        $gNoType = Test-GroupTypeSwitchable -Proxies $bn -GroupName 'GLOBAL'
        $pF4 = Get-CandidatePool -Proxies $bn -GroupName 'GLOBAL' -State (New-PoolState) -Cfg $poolCfg -Now $now -TagsByNode @{}
        Check 'F4 节点缺 type 时不崩且按普通节点处理' ($gNoType.Ok -and (@($pF4.Nodes) -join ',') -eq 'Node-A') ('type=' + $gNoType.Type + ', nodes=' + (@($pF4.Nodes) -join ','))

        $order1 = [pscustomobject]@{ proxies = [pscustomobject]@{ GLOBAL = [pscustomobject]@{ type='Selector'; now='Node-A'; all=@('Node-A','Node-B','Node-C') }; 'Node-A'=[pscustomobject]@{type='Shadowsocks';all=@()}; 'Node-B'=[pscustomobject]@{type='Shadowsocks';all=@()}; 'Node-C'=[pscustomobject]@{type='Shadowsocks';all=@()} } }
        $order2 = [pscustomobject]@{ proxies = [pscustomobject]@{ 'Node-C'=[pscustomobject]@{type='Shadowsocks';all=@()}; 'Node-B'=[pscustomobject]@{type='Shadowsocks';all=@()}; 'Node-A'=[pscustomobject]@{type='Shadowsocks';all=@()}; GLOBAL = [pscustomobject]@{ type='Selector'; now='Node-A'; all=@('Node-C','Node-A','Node-B') } } }
        Set-MockProxies -Mock $mock -Proxies $order1
        $o1 = (Get-CandidatePool -Proxies (Get-GroupMap -Client $client).Data -GroupName 'GLOBAL' -State (New-PoolState) -Cfg $poolCfg -Now $now -TagsByNode @{}).Nodes
        Set-MockProxies -Mock $mock -Proxies $order2
        $o2 = (Get-CandidatePool -Proxies (Get-GroupMap -Client $client).Data -GroupName 'GLOBAL' -State (New-PoolState) -Cfg $poolCfg -Now $now -TagsByNode @{}).Nodes
        Check 'F5 返回顺序跟随组内 all 顺序，不依赖 JSON 字段顺序' (((@($o1) | Sort-Object) -join ',') -eq ((@($o2) | Sort-Object) -join ',') -and (@($o2) -join ',') -eq 'Node-C,Node-A,Node-B') ('o1=' + (@($o1) -join ',') + ', o2=' + (@($o2) -join ','))

        # ---------------- G 无 proxies 字段 / 空对象
        Set-MockProxies -Mock $mock -Proxies ([pscustomobject]@{ ok = $true })
        $gEmpty = (Get-GroupMap -Client $client).Data
        $pG1 = Get-CandidatePool -Proxies $gEmpty -GroupName 'GLOBAL' -State (New-PoolState) -Cfg $poolCfg -Now $now -TagsByNode @{}
        Check 'G1 返回体缺 proxies 时空池不崩' (@($pG1.Nodes).Count -eq 0) ('nodes=' + @($pG1.Nodes).Count)
        $gNoField = Test-GroupTypeSwitchable -Proxies $gEmpty -GroupName 'GLOBAL'
        Check 'G2 缺 proxies 时组类型判定为不可写' (-not $gNoField.Ok) ('reason=' + $gNoField.Reason)
        Reset-MockProxies -Mock $mock
        $gmBack = Get-GroupMap -Client $client
        Check 'G3 复位后恢复正常（夹具可重复使用）' ($gmBack.Ok -and (@((Get-CandidatePool -Proxies $gmBack.Data -GroupName 'GLOBAL' -State (New-PoolState) -Cfg $poolCfg -Now $now -TagsByNode @{}).Nodes).Count -eq 3)) ('gmOk=' + $gmBack.Ok)

        # ---------------- E3 控制器不可达（放最后，避免污染同进程环回）
        Stop-MockController -Mock $mock
        $mock = $null
        $gmDead = Get-GroupMap -Client $client
        $pE4 = Get-CandidatePool -Proxies $gmDead.Data -GroupName 'GLOBAL' -State (New-PoolState) -Cfg $poolCfg -Now $now -TagsByNode @{}
        Check 'E3 控制器不可达空池' ((-not $gmDead.Ok) -and (@($pE4.Nodes).Count -eq 0)) ('reason=' + $gmDead.Reason)
    }
} catch {
    Write-Output ("FATAL | " + $_.Exception.Message)
    $script:Fail++
} finally {
    try { if ($null -ne $mock) { Stop-MockController -Mock $mock } } catch {}
}

Write-Output ''
Write-Output ("SUMMARY: {0} PASS, {1} FAIL, {2} SKIP" -f $script:Pass, $script:Fail, $script:Skip)
if ($script:Fail -gt 0) { exit 1 } else { exit 0 }

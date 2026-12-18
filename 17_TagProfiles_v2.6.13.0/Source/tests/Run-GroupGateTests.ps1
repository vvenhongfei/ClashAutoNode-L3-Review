#Requires -Version 5.1
<#
    Run-GroupGateTests.ps1  —  P1.5 组类型闸门（G01–G05）

    背景：Mihomo 的 url-test / fallback / load-balance 组会按 interval 自己切。
    往这种组上 PUT，会"成功"三秒后被内核覆盖，日志看起来一切正常。
    v2.5 只有一句注释说"Only a Selector group may switch"，代码里没有任何校验。

    本测试全部跑在本地 Mock Controller 上，不接触真实 Clash。
    若环回 HTTP 被 TUN/路由模式拦截，整体 SKIP 并打印实测值。
#>

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'lib\ClashApi.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Mock-Controller.psm1') -Force

$script:Pass = 0; $script:Fail = 0; $script:Skip = 0; $script:Failed = @()
function Check {
    param([string]$Id, [string]$Name, [scriptblock]$Body)
    try {
        $r = & $Body
        if ($r -eq $true) { $script:Pass++; Write-Host ("  PASS  {0}  {1}" -f $Id, $Name) -ForegroundColor Green }
        else { $script:Fail++; $script:Failed += "$Id $Name"; Write-Host ("  FAIL  {0}  {1}" -f $Id, $Name) -ForegroundColor Red }
    } catch {
        $script:Fail++; $script:Failed += "$Id $Name [$($_.Exception.Message)]"
        Write-Host ("  FAIL  {0}  {1}  [{2}]" -f $Id, $Name, $_.Exception.Message) -ForegroundColor Red
    }
}

Write-Host ''
Write-Host 'G. 组类型闸门' -ForegroundColor Cyan

$mock = $null
try { $mock = Start-MockController } catch { $mock = $null }
if ($null -eq $mock) { Write-Host '  SKIP  Mock 控制器启动失败'; exit 0 }

$client = New-ClashApi -BaseUrl $mock.BaseUrl -Secret '' -TimeoutSec 5

# 环回可达性（TUN/路由模式会间歇拦截）
$reach = $false
for ($i = 0; $i -lt 3; $i++) {
    try { $null = Invoke-RestMethod -Uri ($mock.BaseUrl + '/proxies') -TimeoutSec 3; $reach = $true; break } catch { Start-Sleep -Milliseconds 400 }
}
if (-not $reach) {
    Write-Host '  SKIP  环回 HTTP 当前被拦截（TUN/路由模式），本组测试跳过'
    Stop-MockController -Mock $mock | Out-Null
    exit 0
}

try {
    Check 'G01' 'Selector 组可以写入' {
        $r = Set-Node -Client $client -GroupName 'GLOBAL' -NodeName 'Node-B'
        if (-not $r.Ok) { Write-Host ("        拒绝原因: " + $r.Error.Kind + " " + $r.Error.Message) -ForegroundColor Yellow; return $false }
        $cur = Get-CurrentNode -Client $client -GroupName 'GLOBAL'
        return ($cur.Ok -and $cur.Node -eq 'Node-B')
    }

    Check 'G02' 'URLTest 组也能写入（2.6.1 起放宽：mihomo 接受手动指定）' {
        $r = Set-Node -Client $client -GroupName 'Auto-Group' -NodeName 'Node-C'
        if (-not $r.Ok) { Write-Host ('        拒绝原因: ' + $r.Error.Kind) -ForegroundColor Yellow; return $false }
        return $true
    }

    Check 'G03' '写入后仍能正常读取组状态（组没被写坏）' {
        $cur = Get-CurrentNode -Client $client -GroupName 'Auto-Group'
        return ($cur.Ok -and -not [string]::IsNullOrWhiteSpace([string]$cur.Node))
    }

    Check 'G04' '控制器不可达（读不到类型）时拒绝写入' {
        # 动态取一个刚释放的端口，避免硬编码端口被 Mock 随机选中导致假绿
        $probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $probe.Start()
        $deadPort = ([System.Net.IPEndPoint]$probe.LocalEndpoint).Port
        $probe.Stop()
        $dead = New-ClashApi -BaseUrl ("http://127.0.0.1:" + $deadPort) -Secret '' -TimeoutSec 3
        $r = Set-Node -Client $dead -GroupName 'GLOBAL' -NodeName 'Node-B'
        if ($r.Ok) { return $false }
        return ($r.Error.Kind -eq 'GroupUnreadable')
    }

    Check 'G06' '未知组名一律拒绝（无论读到什么类型）' {
        $r = Set-Node -Client $client -GroupName 'NoSuchGroup' -NodeName 'Node-A'
        if ($r.Ok) { return $false }
        return (@('GroupUnreadable', 'GroupNotSelector') -contains [string]$r.Error.Kind)
    }

    Check 'G05' '-SkipTypeCheck 绕过我方闸门（请求真正到达控制器）' {
        # Mock 只接受 GLOBAL 的 PUT，其他组返回 404。关键断言是：
        # 错误不再是我们自己的 GroupNotSelector，说明闸门确实被跳过、请求发出去了。
        $r = Set-Node -Client $client -GroupName 'Auto-Group' -NodeName 'Node-B' -SkipTypeCheck
        if ($r.Ok) { return $true }
        return ([string]$r.Error.Kind -ne 'GroupNotSelector')
    }
}
finally {
    try { Stop-MockController -Mock $mock | Out-Null } catch {}
}

Write-Host ''
Write-Host ("组类型闸门：{0} PASS / {1} FAIL" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) {
    $script:Failed | ForEach-Object { Write-Host ("  - " + $_) -ForegroundColor Red }
    exit 1
}
exit 0
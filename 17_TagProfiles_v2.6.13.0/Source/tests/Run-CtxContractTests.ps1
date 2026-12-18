#Requires -Version 5.1
<#
    Run-CtxContractTests.ps1  —  P0 参数契约静态校验

    不启动 UI、不连网络。直接解析 ClashSpeedTest-v2.ps1 的文本，验证：
      1. 所有 worker 都已改成 param($Ctx)，不存在残留的位置参数
      2. worker 里读取的每个 $Ctx['Key'] 都能在对应调用点的 hashtable 里找到
      3. 每个 worker 的必需键清单都出现在 -Required 里
      4. 调用点不再出现 -Arguments $args 这种位置传参

    这套断言解决的是"改了 worker 忘了改调用点"这类静默错位——
    v2.4 正是因为没有这层校验，参数错位不会报错，只会连到错误端点。
#>

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$mainPath = Join-Path $root 'ClashSpeedTest-v2.ps1'

$script:Pass = 0; $script:Fail = 0; $script:Failed = @()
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

$text = [System.IO.File]::ReadAllText($mainPath, [System.Text.Encoding]::UTF8)

# ---- 抽取 worker 脚本块：名字 + 正文 + 内部引用的 ctx 键
$workers = @{}
$rxWorker = [regex]"(?s)\`$script:(worker\w+)\s*=\s*@'\r?\n(.*?)\r?\n'@"
foreach ($m in $rxWorker.Matches($text)) {
    $name = $m.Groups[1].Value
    $body = $m.Groups[2].Value
    $keys = @()
    foreach ($k in [regex]::Matches($body, "\`$Ctx\['([A-Za-z_]\w*)'\]")) { $keys += $k.Groups[1].Value }
    $req = @()
    $rm = [regex]::Match($body, "foreach \(\`$k in ([^\r\n]+)\)")
    if ($rm.Success) { foreach ($q in [regex]::Matches($rm.Groups[1].Value, "'([A-Za-z_]\w*)'")) { $req += $q.Groups[1].Value } }
    $workers[$name] = [pscustomobject]@{
        Name = $name
        Body = $body
        Keys = @($keys | Sort-Object -Unique)
        Required = @($req | Sort-Object -Unique)
    }
}

# ---- 抽取调用点：$wctx = New-WorkerCtx ... -Values @{ ... } ... -ScriptText $script:workerX
$sites = @{}
$rxSite = [regex]"(?s)\`$wctx = New-WorkerCtx(.*?)-ScriptText \`$script:(worker\w+)"
foreach ($m in $rxSite.Matches($text)) {
    $block  = $m.Groups[1].Value
    $worker = $m.Groups[2].Value
    $provided = @()
    foreach ($p in [regex]::Matches($block, "(?m)^[ \t]{4,}([A-Za-z_]\w*)[ \t]*=(?!=)")) { $provided += $p.Groups[1].Value }
    $required = @()
    $rq = [regex]::Match($block, "-Required @\(([^\r\n]+)\)")
    if ($rq.Success) { foreach ($q in [regex]::Matches($rq.Groups[1].Value, "'([A-Za-z_]\w*)'")) { $required += $q.Groups[1].Value } }
    $sites[$worker] = [pscustomobject]@{
        Worker = $worker
        Provided = @($provided | Sort-Object -Unique)
        Required = @($required | Sort-Object -Unique)
    }
}

Write-Host ''
Write-Host 'C. P0 参数契约静态校验' -ForegroundColor Cyan
Write-Host ("   发现 worker {0} 个，调用点 {1} 个" -f $workers.Count, $sites.Count)

Check 'C01' '六个 worker 全部存在且已改为 param($Ctx)' {
    $expect = @('workerTestController', 'workerLatency', 'workerBandwidth', 'workerAutoLoop', 'workerSwitch', 'workerGuard')
    foreach ($n in $expect) {
        if (-not $workers.ContainsKey($n)) { return $false }
        if ($workers[$n].Body -notmatch '\Aparam\(\$Ctx\)') { return $false }
    }
    return $true
}

Check 'C02' '全项目无残留位置参数声明' {
    if ($text -match 'param\(\$LibDir') { return $false }
    if ($text -match '-Arguments \$args') { return $false }
    return $true
}

Check 'C03' '每个 worker 都有对应调用点' {
    foreach ($n in $workers.Keys) { if (-not $sites.ContainsKey($n)) { return $false } }
    return ($sites.Count -ge 6)
}

Check 'C04' 'worker 读取的每个 ctx 键都能在调用点找到（无遗漏/无拼写错误）' {
    foreach ($n in $workers.Keys) {
        if (-not $sites.ContainsKey($n)) { return $false }
        $missing = @()
        foreach ($k in $workers[$n].Keys) {
            if ($sites[$n].Provided -notcontains $k) { $missing += "$n.$k" }
        }
        if ($missing.Count -gt 0) {
            Write-Host ("        缺失键: " + ($missing -join ', ')) -ForegroundColor Yellow
            return $false
        }
    }
    return $true
}

Check 'C05' 'worker 的必需键清单与调用点 -Required 一致' {
    foreach ($n in $workers.Keys) {
        if (-not $sites.ContainsKey($n)) { return $false }
        $w = $workers[$n].Required
        $s = $sites[$n].Required
        if (($w -join ',') -ne ($s -join ',')) {
            Write-Host ("        {0}: worker=[{1}] site=[{2}]" -f $n, ($w -join ','), ($s -join ',')) -ForegroundColor Yellow
            return $false
        }
    }
    return $true
}

Check 'C06' '调用点没有多余键（避免拼写错误被静默忽略）' {
    foreach ($n in $sites.Keys) {
        if (-not $workers.ContainsKey($n)) { return $false }
        foreach ($k in $sites[$n].Provided) {
            if ($workers[$n].Keys -notcontains $k) {
                Write-Host ("        多余键: {0}.{1}" -f $n, $k) -ForegroundColor Yellow
                return $false
            }
        }
    }
    return $true
}

Write-Host ''
Write-Host ("参数契约：{0} PASS / {1} FAIL" -f $Pass, $Fail)
if ($Fail -gt 0) {
    $Failed | ForEach-Object { Write-Host ("  - " + $_) -ForegroundColor Red }
    exit 1
}

# 附带输出普查结果，供文档引用
Write-Host ''
Write-Host '--- 参数普查 ---'
foreach ($n in ($workers.Keys | Sort-Object)) {
    Write-Host ("  {0,-20} 读取键 {1,2} 个，必需 {2,2} 个" -f $n, $workers[$n].Keys.Count, $workers[$n].Required.Count)
}
exit 0

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
# Run-OfflineTests.ps1 — Clash 测速 v2 离线验收（PowerShell 5.1）
# 全程使用本地 Mock Controller；不连接真实 Clash、不连接真实代理、不执行真实换线。

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$base = Split-Path -Parent $root
Import-Module (Join-Path $base "lib/Core.psm1") -Force
Import-Module (Join-Path $base "lib/ClashApi.psm1") -Force
Import-Module (Join-Path $base "lib/Config.psm1") -Force
Import-Module (Join-Path $root "Mock-Controller.psm1") -Force
. (Join-Path $base "lib/SpeedMeter.ps1")

$script:Pass = 0
$script:Fail = 0
$script:Skip = 0
function Check {
    param([string]$Name, [bool]$Condition, [string]$Detail)
    if ($Condition) { $script:Pass++; Write-Output ("PASS | " + $Name + " | " + $Detail) }
    else { $script:Fail++; Write-Output ("FAIL | " + $Name + " | " + $Detail) }
}
function Skip {
    param([string]$Name, [string]$Detail)
    $script:Skip++
    Write-Output ("SKIP | " + $Name + " | " + $Detail)
}

function ConvertTo-HashMap {
    # Get-GroupMap().Data 是 PSCustomObject（Newtonsoft 反序列化结果），生产侧在
    # Get-CandidatePool/Test-GroupTypeSwitchable 里按 IDictionary 使用。测试夹具必须做
    # 同样的归一化，否则 "-is [hashtable]" 恒为假，用例会永远 SKIP 而不是真正执行。
    param($Obj)
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [hashtable]) { return $Obj }
    if ($Obj -is [System.Collections.IDictionary]) {
        $h0 = @{}
        foreach ($k in @($Obj.Keys)) { $h0[[string]$k] = $Obj[$k] }
        return $h0
    }
    $h = @{}
    foreach ($p in $Obj.PSObject.Properties) { $h[[string]$p.Name] = $p.Value }
    return $h
}
$cfg = New-ConfigV2
$guard = $cfg.Guard
$mock = Start-MockController
$client = New-ClashApi -BaseUrl $mock.BaseUrl -Secret "" -TimeoutSec 5

# Loopback HTTP can be hijacked by a TUN / route-mode proxy on some machines.
# Probe once so REST-dependent cases report SKIP with the reason instead of a
# false FAIL; pure-logic assertions still run and can still fail.
# T10 修复：探针改用裸 TcpClient（Test-MockHealthy）与 HttpWebRequest + Proxy=$null，
# 明确不经过系统代理，把"mock 死"和"环境不可达"分成两种可归因的原因。
$script:LoopbackOk = $false
for ($probe = 0; $probe -lt 8; $probe++) {
    if ((Test-MockHealthy -Mock $mock -TimeoutMs 1500).Healthy) { $script:LoopbackOk = $true; break }
    Start-Sleep -Milliseconds 300
}
if (-not $script:LoopbackOk) { Write-Output "WARN | loopback HTTP unreachable on this host; REST cases will be SKIP" }
$script:MockBase = $mock.BaseUrl
function Test-LoopbackNow {
    for ($i = 0; $i -lt 4; $i++) {
        $resp = $null
        try {
            $req = [System.Net.WebRequest]::Create($script:MockBase + "/version")
            $req.Proxy = $null
            $req.Timeout = 2000
            $resp = $req.GetResponse()
            $resp.Close()
            return $true
        } catch {
            if ($null -ne $resp) { try { $resp.Close() } catch {} }
            Start-Sleep -Milliseconds 300
        }
    }
    return $false
}
function Restart-MockFresh {
    # 显式重启并把调用方的 $mock / $client / MockBase 一起换掉：
    # 每次 Start 都是随机端口，漏刷一处就会探到死端口。
    param([object]$Mock)
    Stop-MockController -Mock $Mock
    $fresh = Start-MockController
    $script:MockBase = $fresh.BaseUrl
    $script:LastRestartAt = Get-Date
    return $fresh
}

try {
    # ---- T01 延迟边界 ----
    $v600 = Get-DelayVerdict 600 $guard.Delay.HardLimitMs $guard.Delay.WarnFromMs
    $v601 = Get-DelayVerdict 601 $guard.Delay.HardLimitMs $guard.Delay.WarnFromMs
    $v300 = Get-DelayVerdict 300 $guard.Delay.HardLimitMs $guard.Delay.WarnFromMs
    $v301 = Get-DelayVerdict 301 $guard.Delay.HardLimitMs $guard.Delay.WarnFromMs
    $v0 = Get-DelayVerdict 0 $guard.Delay.HardLimitMs $guard.Delay.WarnFromMs
    $vn = Get-DelayVerdict $null $guard.Delay.HardLimitMs $guard.Delay.WarnFromMs
    $vt = Get-DelayVerdict "timeout" $guard.Delay.HardLimitMs $guard.Delay.WarnFromMs
    Check "T01 延迟边界" ($v600.Usable -and $v600.Verdict -eq "Valid" -and $v600.Warn -and
        (-not $v601.Usable) -and $v601.Verdict -eq "Excluded" -and $v300.Usable -and (-not $v300.Warn) -and
        $v301.Warn -and $v301.Usable -and (-not $v0.Usable) -and (-not $vn.Usable) -and (-not $vt.Usable)) `
        "600=usable/no-warn, 601=excluded, 300=no-warn, 301=warn, 0/null/timeout=invalid"

    # ---- T02 连续失败 + 警告区滞留 ----
    $st = @{ FailStreak = 0; DwellSec = 0; DwellCount = 0 }
    for ($i = 0; $i -lt 2; $i++) { $null = Update-SampleState $st @{ Ok = $false } $guard }
    $f2 = Test-FailureThreshold -FailStreak $st.FailStreak -Threshold 3
    $null = Update-SampleState $st @{ Ok = $false } $guard
    $f3 = Test-FailureThreshold -FailStreak $st.FailStreak -Threshold 3
    $st2 = @{ FailStreak = 0; DwellSec = 0; DwellCount = 0 }
    $trigger = $false
    for ($i = 0; $i -lt 10; $i++) {
        $r = Update-SampleState $st2 @{ Ok = $true; DelayMs = 480 } $guard
        if ($r.TriggerL1) { $trigger = $true }
    }
    $spike = Update-SampleState (@{ FailStreak = 0; DwellSec = 0; DwellCount = 0 }) @{ Ok = $true; DelayMs = 480 } $guard
    Check "T02 连续失败与警告区滞留" ((-not $f2.Failed) -and $f3.Failed -and $trigger -and (-not $spike.TriggerL1) -and $st2.DwellSec -eq 300 -and $st2.DwellCount -eq 10) `
        "fail2=$($f2.Failed), fail3=$($f3.Failed), dwell=$($st2.DwellSec)s/$($st2.DwellCount) samples, single-spike-trigger=$($spike.TriggerL1)"

    # ---- T03 低速两次确认 + 样本不足 ----
    $rows = @()
    $baseFew = Get-Baseline -Rows $rows -Node "Node-A" -Bucket "day" -MinSamples 3
    $low1 = Test-LowSpeedConfirm -Mbps 5 -Baseline $baseFew -ConsecutiveLow 1 -Cfg $guard
    $low2 = Test-LowSpeedConfirm -Mbps 5 -Baseline $baseFew -ConsecutiveLow 2 -Cfg $guard
    for ($i = 0; $i -lt 5; $i++) { $rows += [pscustomobject]@{ Node = "Node-A"; Bucket = "day"; Mbps = 30; Ok = $true } }
    $baseOk = Get-Baseline -Rows $rows -Node "Node-A" -Bucket "day" -MinSamples 3
    $relLow = Test-LowSpeedConfirm -Mbps 11 -Baseline $baseOk -ConsecutiveLow 2 -Cfg $guard
    Check "T03 低速确认与基线样本" ((-not $baseFew.HasBaseline) -and $low1.Low -and (-not $low1.Confirmed) -and $low2.Confirmed -and $baseOk.HasBaseline -and $relLow.Confirmed) `
        "few=$($baseFew.SampleCount) samples(no baseline), low1=$($low1.Confirmed), low2=$($low2.Confirmed), baseline=$([math]::Round($baseOk.Mbps,1))Mbps"

    # ---- T04 下载失败判定 ----
    $dl1 = Test-DownloadFailure -IndependentFailures 1 -PayloadBytes 1000000 -RetryFailures 0 -Cfg $guard
    $dl2 = Test-DownloadFailure -IndependentFailures 2 -PayloadBytes 1000000 -RetryFailures 0 -Cfg $guard
    $dlSmall = Test-DownloadFailure -IndependentFailures 0 -PayloadBytes 100000 -RetryFailures 1 -Cfg $guard
    Check "T04 下载失败确认" ((-not $dl1.Confirmed) -and $dl2.Confirmed -and $dlSmall.Confirmed) `
        "1fail=$($dl1.Confirmed), 2fails=$($dl2.Confirmed), small+retry=$($dlSmall.Confirmed)"

    # ---- T05 标签 Only/Exclude 优先级 ----
    $onlyOr = Test-TagFilter -NodeTags @("⭐常用","⚡高速") -OnlyTags @("🎯低延迟","⚡高速") -ExcludeTags @("🚫排除")
    $exWins = Test-TagFilter -NodeTags @("⭐常用","🚫排除") -OnlyTags @("⭐常用") -ExcludeTags @("🚫排除")
    $noMatch = Test-TagFilter -NodeTags @("⭐常用") -OnlyTags @("⚡高速") -ExcludeTags @("🚫排除")
    Check "T05 Only/Exclude 标签" ($onlyOr.Ok -and (-not $exWins.Ok) -and $exWins.Reason -like "exclude_tag:*" -and (-not $noMatch.Ok)) `
        "OR hit=$($onlyOr.Ok), exclude-wins=$(-not $exWins.Ok), no-match=$(-not $noMatch.Ok)"

    # ---- T06 Pin 冲突 ----
    $pinOk = Test-PinConflict -PinNode "Node-A" -ExcludeTags @("🚫排除") -NodeTags @("⭐常用")
    $pinBad = Test-PinConflict -PinNode "Node-B" -ExcludeTags @("🚫排除") -NodeTags @("🚫排除")
    Check "T06 Pin 冲突排除优先" ((-not $pinOk.Conflict) -and $pinBad.Conflict -and $pinBad.Winner -eq "exclude") `
        "normal=$($pinOk.Conflict), conflict=$($pinBad.Conflict), winner=$($pinBad.Winner)"

    # ---- T07 候选池与黑名单 TTL ----
    # 候选池/组类型都要读 Mock 的 /proxies；loopback 被 TUN 劫持时读不到，报 SKIP 而不是假失败。
    $now = Get-Date
    $st3 = @{ Blacklist = @{}; Excluded = @{}; LastDelay = @{ "Node-A" = 120; "Node-B" = 601; "Node-C" = 200 } }
    $st3.Blacklist["Node-C"] = $now.AddMinutes(30)
    $tagsMap = @{ "Node-A" = @("⭐常用"); "Node-B" = @("⚡高速"); "Node-C" = @("⭐常用") }
    $gmap = $null
    $gbody = $null
    if (Test-LoopbackNow) { try { $gbody = (Get-GroupMap -Client $client).Data; $gmap = ConvertTo-HashMap $gbody.proxies } catch { $gmap = $null } }
    if ($null -eq $gmap -or -not ($gmap -is [hashtable]) -or -not $gmap.ContainsKey("GLOBAL")) {
        Check "T07 候选池过滤+黑名单TTL" $false ("proxies map unavailable: type=" + $(if ($null -ne $gmap) { $gmap.GetType().FullName } else { 'null' }) + ", loopback=" + $script:LoopbackOk)
    } else {
        $poolCfg = $guard
        $poolCfg.OnlyTags = @()
        $pool = Get-CandidatePool -Proxies $gbody -GroupName "GLOBAL" -State $st3 -Cfg $poolCfg -Now $now -TagsByNode $tagsMap
        $poolLater = Get-CandidatePool -Proxies $gbody -GroupName "GLOBAL" -State $st3 -Cfg $poolCfg -Now $now.AddMinutes(31) -TagsByNode $tagsMap
        Check "T07 候选池过滤+黑名单TTL" ($pool.Nodes -contains "Node-A" -and ($pool.Nodes -notcontains "Node-B") -and ($pool.Nodes -notcontains "Node-C") -and $pool.Reasons["Node-B"] -like "delay_*" -and $pool.Reasons["Auto-Group"] -eq "nested_group" -and $poolLater.Nodes -contains "Node-C") `
            "now=[$($pool.Nodes -join ',')], reasons B=$($pool.Reasons['Node-B']), nested=$($pool.Reasons['Auto-Group']), afterTTL=[$($poolLater.Nodes -join ',')]"
    }

    # ---- T08 非 Selector 禁止切换 ----
    if ($null -eq $gmap -or -not ($gmap -is [hashtable]) -or -not $gmap.ContainsKey("Auto-Group")) {
        Check "T08 仅 Selector 可切换" $false ("proxies map unavailable: type=" + $(if ($null -ne $gmap) { $gmap.GetType().FullName } else { 'null' }) + ", loopback=" + $script:LoopbackOk)
    } else {
        $gsel = Test-GroupTypeSwitchable -Proxies $gbody -GroupName "GLOBAL"
        $gauto = Test-GroupTypeSwitchable -Proxies $gbody -GroupName "Auto-Group"
        Check "T08 仅 Selector 可切换" ($gsel.Ok -and (-not $gauto.Ok) -and $gauto.Reason -like "read_only_group:*") `
            "GLOBAL=$($gsel.Type)/$($gsel.Ok), Auto-Group=$($gauto.Type)/$($gauto.Ok)"
    }

    # ---- T09 预算与 byte cap ----
    $b0 = Test-BudgetGate -UsedBytes 0 -DailyBudgetBytes (100L * 1048576L) -PlannedBytes 1048576L
    $b1 = Test-BudgetGate -UsedBytes (100L * 1048576L) -DailyBudgetBytes (100L * 1048576L) -PlannedBytes 1L
    $cap = Get-EffectiveByteCap -RequestedCap 5000000L -RemainingDailyBytes 300000L -PerRunBytes 10485760L -MaxNodeBytes 1048576L
    Check "T09 预算耗尽/byte cap" ($b0.Ok -and (-not $b1.Ok) -and $b1.L0Only -and $cap -eq 300000L) `
        "budget0=$($b0.Ok), exhausted=$(-not $b1.Ok)/$($b1.L0Only), effectiveCap=$cap"

    # ---- T10 C# byte cap + 预热计量（本地数据源，不用代理） ----
    # 归因规则（T10 修复）：
    #   mock 健康 + 计量断言不满足        → FAIL（产品缺陷）
    #   mock 监听中但无响应               → FAIL（测试基础设施故障，不得降级 SKIP）
    #   mock 监听器已停（端口确实不可达） → SKIP（唯一允许的 SKIP）
    $healthIn = Test-MockHealthy -Mock $mock -TimeoutMs 1500
    $listenerIn = $false
    try { $listenerIn = [bool]$mock.State["listener"].IsListening } catch { $listenerIn = $false }
    if ((-not $healthIn.Healthy) -and $listenerIn) {
        # 故意不在此处自动重启：监听中却无响应就是基础设施故障，必须让 T10 FAIL 暴露出来，
        # 否则"重启后恰好通过"会把真实的退化掩盖成绿色。
        Write-Output ("WARN | mock listening but unresponsive before T10 (" + $healthIn.Reason + "); T10 will FAIL (no silent restart)")
    }
    $warmUrl = $mock.BaseUrl + "/__mock/slowdata?bytes=20000000"
    $capUrl = $mock.BaseUrl + "/__mock/data?bytes=5000000&c=1"
    $warmResult = $null
    $capResult = $null
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $warmResult = Invoke-SpeedMeter -ProxyUrl "" -Urls @($warmUrl) -WarmupSeconds 1 -MeasureSeconds 1 -Streams 1 -ByteCap 52428800L
        $capResult = Invoke-SpeedMeter -ProxyUrl "" -Urls @($capUrl) -WarmupSeconds 0 -MeasureSeconds 2 -Streams 2 -ByteCap 300000L
        if ($null -ne $capResult -and $capResult.TotalBytes -gt 0) { break }
        Start-Sleep -Milliseconds 400
    }
    $warmOk = ($null -ne $warmResult) -and $warmResult.Success -and $warmResult.TotalBytes -gt $warmResult.MeasuredBytes -and $warmResult.MeasuredBytes -gt 0
    $capOk = ($null -ne $capResult) -and $capResult.Success -and $capResult.StoppedReason -eq "byte_cap" -and
             $capResult.TotalBytes -le (300000L + 131072L) -and $capResult.MeasuredBytes -le $capResult.TotalBytes -and $capResult.AverageMbps -gt 0
    $healthOut = Test-MockHealthy -Mock $mock -TimeoutMs 1500
    $listenerOut = $false
    try { $listenerOut = [bool]$mock.State["listener"].IsListening } catch { $listenerOut = $false }
    $t10Detail = "warmup: total=$($warmResult.TotalBytes) measured=$($warmResult.MeasuredBytes) reason=$($warmResult.StoppedReason) err=$($warmResult.ErrorMessage); cap: total=$($capResult.TotalBytes) measured=$($capResult.MeasuredBytes) reason=$($capResult.StoppedReason); health in=$($healthIn.Reason)/listening=$listenerIn out=$($healthOut.Reason)/listening=$listenerOut aborted=$($healthOut.Aborted) reqErrors=$($healthOut.ReqErrors)"
    if (($capOk -and $warmOk) -and $healthOut.Healthy) { Check "T10 byte cap 与预热计量" $true $t10Detail }
    elseif (-not $listenerIn -and -not $listenerOut) { Skip "T10 byte cap 与预热计量" ("mock listener stopped (port truly unreachable, not a wedge); " + $t10Detail) }
    else { Check "T10 byte cap 与预热计量" $false $t10Detail }

    # ---- T11 取消 ----
    # 前置健康检查：mock 已死时"期望失败"会假通过，必须先把基础设施拉回来。
    $hT11a = Test-MockHealthy -Mock $mock -TimeoutMs 1500
    if (-not $hT11a.Healthy) {
        Write-Output ("WARN | mock unhealthy before T11 (" + $hT11a.Reason + "); restarting mock")
        $mock = Restart-MockFresh -Mock $mock
        $client = New-ClashApi -BaseUrl $mock.BaseUrl -Secret "" -TimeoutSec 5
        $hT11a = Test-MockHealthy -Mock $mock -TimeoutMs 2500
    }
    $dataUrl = $mock.BaseUrl + "/__mock/data?bytes=5000000&cancel=1"
    $cts = New-Object System.Threading.CancellationTokenSource
    $cts.Cancel()
    $cancelResult = Invoke-SpeedMeter -ProxyUrl "" -Urls @($dataUrl) -WarmupSeconds 0 -MeasureSeconds 2 -Streams 1 -ByteCap 1048576L -Token $cts.Token
    $hT11b = Test-MockHealthy -Mock $mock -TimeoutMs 1500
    Check "T11 取消测速" ($hT11a.Healthy -and $hT11b.Healthy -and $null -ne $cancelResult -and (-not $cancelResult.Success) -and $cancelResult.StoppedReason -eq "cancelled") `
        "mockHealthy pre=$($hT11a.Healthy)/post=$($hT11b.Healthy), stopped=$($cancelResult.StoppedReason), measured=$($cancelResult.MeasuredBytes)"

    # Aborted streaming requests can leave HttpListener in a bad state; restart
    # before the REST contract checks.
    Stop-MockController -Mock $mock
    $mock = Start-MockController
    $script:MockBase = $mock.BaseUrl   # mock 每次启动都用随机端口，重启后必须刷新，否则 T14/T18 探的是死端口
    $client = New-ClashApi -BaseUrl $mock.BaseUrl -Secret "" -TimeoutSec 5

    # ---- T12 空闲闸门 / 恢复闸门 ----
    $idleOk = Test-IdleGate -BytesPerSec 10 -Cfg $guard
    $idleBusy = Test-IdleGate -BytesPerSec 100000 -Cfg $guard
    $resume = Test-ResumeGate -BytesPerSec 300000 -Cfg $guard
    Check "T12 空闲闸门" ($idleOk.Ok -and (-not $idleBusy.Ok) -and $resume.Resume) `
        "idle10KBps=$($idleOk.Ok), busy=$($idleBusy.Ok), resume=$($resume.Resume)"

    # ---- T13 冷却与限次 ----
    $now2 = Get-Date
    $coolNo = Test-CooldownGate -LastSwitchAt $now2.AddMinutes(-5) -Now $now2 -CooldownMin 10
    $coolYes = Test-CooldownGate -LastSwitchAt $now2.AddMinutes(-15) -Now $now2 -CooldownMin 10
    $rateNo = Test-RateLimitGate -SwitchHistory @($now2.AddMinutes(-5), $now2.AddMinutes(-4)) -Now $now2 -WindowMin 30 -MaxSwitches 2
    $rateYes = Test-RateLimitGate -SwitchHistory @($now2.AddMinutes(-5)) -Now $now2 -WindowMin 30 -MaxSwitches 2
    Check "T13 冷却/30分钟限次" ((-not $coolNo.Ok) -and $coolYes.Ok -and (-not $rateNo.Ok) -and $rateYes.Ok) `
        "cooldown5m=$($coolNo.Ok)/15m=$($coolYes.Ok), rate2=$($rateNo.Ok)/1=$($rateYes.Ok)"

    # ---- T14 切换验收/回滚/全失败 + Mock PUT ----
    $acc2 = Test-Acceptance -DelayMs 120 -Mbps 15 -Bytes 400000 -Baseline $baseOk -Cfg $guard
    $accBad = Test-Acceptance -DelayMs 120 -Mbps 5 -Bytes 400000 -Baseline $baseOk -Cfg $guard
    $accSmall = Test-Acceptance -DelayMs 120 -Mbps 20 -Bytes 1000 -Baseline $baseOk -Cfg $guard
    $planOK = Get-SwitchPlanResult -Candidates @("Node-B","Node-C") -OriginalNode "Node-A" -AcceptanceByNode @{ "Node-B" = $accBad; "Node-C" = $acc2 } -MaxCandidates 3 -BlacklistMin 30 -Now $now
    $planFail = Get-SwitchPlanResult -Candidates @("Node-B","Node-C") -OriginalNode "Node-A" -AcceptanceByNode @{ "Node-B" = $accBad; "Node-C" = $accBad } -MaxCandidates 3 -BlacklistMin 30 -Now $now
    $put = Set-Node -Client $client -GroupName "GLOBAL" -NodeName "Node-B"
    $cur = Get-CurrentNode -Client $client -GroupName "GLOBAL"
    $t14Logic = $acc2.Ok -and (-not $accBad.Ok) -and (-not $accSmall.Ok) -and $planOK.Ok -and $planOK.Chosen -eq "Node-C" -and (-not $planFail.Ok) -and $planFail.Rollback -and $planFail.Chosen -eq "Node-A"
    $t14Rest = $put.Ok -and $cur.Node -eq "Node-B"
    $t14Detail = "acc=$($acc2.Ok), chosen=$($planOK.Chosen), allFailRollback=$($planFail.Rollback), mockPUT=$($put.Ok)/current=$($cur.Node)"
    if (-not $t14Logic) { Check "T14 验收/回滚/Mock切换" $false $t14Detail }
    elseif (-not (Test-LoopbackNow)) { Skip "T14 验收/回滚/Mock切换" ("logic ok, REST part skipped (loopback); " + $t14Detail) }
    else { Check "T14 验收/回滚/Mock切换" $t14Rest $t14Detail }

    # ---- T15 控制器/公共故障不得误切 ----
    $before = @(Get-MockSwitches -Mock $mock).Count
    Set-MockMode -Mock $mock -Mode "unauth"
    $ctrlFault = Test-ControllerFault -ErrorKind "Unauthorized" -ConsecutiveFailures 1
    $vFault = Test-Controller -Client $client
    Set-MockMode -Mock $mock -Mode "ok"
    $common = Test-CommonSourceFault -SourceCount 2 -FailingSources 2
    $partial = Test-CommonSourceFault -SourceCount 2 -FailingSources 1
    $gates = Test-SwitchGates -State @{ HoldUntil = $null; Budget = @{ UsedBytes = 0L }; LastSwitchAt = [datetime]::MinValue; SwitchHistory = @(); PinnedNode = ""; PinConflict = $false } -Cfg $guard -Now $now -AutoSwitchEnabled $true -GroupKind $gsel -ControllerOk $false -PlannedBytes 1048576 -BytesPerSec 0 -TestRunning $false
    $after = @(Get-MockSwitches -Mock $mock).Count
    Check "T15 控制面/公共故障不误切" ($ctrlFault.Hold -and (-not $vFault.Ok) -and $common.CommonFault -and $common.NoSwitch -and (-not $partial.NoSwitch) -and (-not $gates.Ok) -and ($gates.Gates -contains "controller_unreachable") -and $before -eq $after) `
        "401hold=$($ctrlFault.Hold), commonFault=$($common.CommonFault), gates=$($gates.Reason), switches $before->$after"

    # ---- T16 手动覆盖 ----
    $st4 = @{ CurrentNode = "Node-B"; LastSetNode = "Node-B" }
    $mo1 = Test-ManualOverride -ObservedNode "Node-B" -State $st4 -Now $now -Cfg $guard
    $mo2 = Test-ManualOverride -ObservedNode "Node-C" -State $st4 -Now $now -Cfg $guard
    Check "T16 手动覆盖让路10分钟" ((-not $mo1.Override) -and $mo2.Override -and $mo2.HoldUntil -eq $now.AddMinutes(10)) `
        "same=$($mo1.Override), other=$($mo2.Override), holdUntil=$($mo2.HoldUntil)"

    # ---- T17 Mock 隔离 ----
    $isMock = $client.BaseUrl -like "http://127.0.0.1:*" -and $client.BaseUrl -ne "http://127.0.0.1:9090"
    Check "T17 Mock 全程隔离" ($isMock) "controller=$($client.BaseUrl)，未触碰用户真实 Clash 配置/活动节点"

    # ---- T18 API 契约 ----
    $ver = Test-Controller -Client $client
    $delay = Get-NodeDelay -Client $client -NodeName "Node-A" -TimeoutMs 3000
    Set-MockDelay -Mock $mock -Node "Node-C" -Value "601"
    $delay601 = Get-NodeDelay -Client $client -NodeName "Node-C" -TimeoutMs 3000
    Set-MockDelay -Mock $mock -Node "Node-C" -Value "timeout"
    $delayFail = Get-NodeDelay -Client $client -NodeName "Node-C" -TimeoutMs 3000
    $t18Ok = $ver.Ok -and $delay.Ok -and $delay.DelayMs -eq 120 -and $delay601.DelayMs -eq 601 -and (-not $delayFail.Ok)
    $t18Detail = "version=$($ver.Ok), delayA=$($delay.DelayMs), delayC=$($delay601.DelayMs), timeoutOk=$($delayFail.Ok)"
    if (-not (Test-LoopbackNow)) { Skip "T18 REST 契约(Mock)" ("REST skipped (loopback); " + $t18Detail) }
    else { Check "T18 REST 契约(Mock)" $t18Ok $t18Detail }

    # ---- T19 secret DPAPI（不打印任何 Secret） ----
    $probe = Protect-Secret -Plain "dummy-not-a-real-secret"
    $rt = Unprotect-Secret -Protected $probe.Value
    Check "T19 Secret DPAPI 编解码" ($probe.Ok -and $rt.Ok -and $rt.Value -eq "dummy-not-a-real-secret") `
        "protect=$($probe.Ok), roundtrip=$($rt.Value -eq 'dummy-not-a-real-secret')（未打印任何值）"

    # ---- T20 决策日志字段完整 ----
    $d = New-DecisionRecord -At $now -Trigger "warn_dwell" -Evidence "5 samples/300s" -TestDecision "L1" -CandidatePool "Node-A,Node-C" -BytesUsed 1048576 -SwitchDecision "no_switch" -SwitchResult "none" -RollbackResult "none"
    $line = Format-DecisionLine -Decision $d
    $hasAll = $line -match "trigger=" -and $line -match "evidence=" -and $line -match "test=" -and $line -match "pool=" -and $line -match "bytes=" -and $line -match "switch=" -and $line -match "rollback="
    Check "T20 决策日志可追溯" ($hasAll) "含触发/证据/测或不测/候选池/字节/切换/回滚"

    # ---- T21 配置保存/重开：磁盘密文，内存明文（不打印任何 Secret） ----
    $tmpConfig = Join-Path $root ("config-roundtrip-" + [guid]::NewGuid().ToString('N') + ".json")
    try {
        $saveCfg = New-ConfigV2
        $saveCfg.SaveConfig = $true
        $saveCfg.Secret = "dummy-not-a-real-secret"
        $exported = Export-ConfigV2 -Path $tmpConfig -Config $saveCfg -Encrypt $true
        $diskCfg = Get-Content -LiteralPath $tmpConfig -Raw -Encoding UTF8 | ConvertFrom-Json
        $loadedCfg = Import-ConfigV2 -Path $tmpConfig
        $plainCfg = Get-PlainSecret -Config $loadedCfg
        $roundTripOk = $exported.Ok -and ([string]$diskCfg.Secret).StartsWith('dpapi:') -and
            (-not ([string]$loadedCfg.Secret).StartsWith('dpapi:')) -and
            $loadedCfg.Secret -eq "dummy-not-a-real-secret" -and $plainCfg -eq "dummy-not-a-real-secret"
        Check "T21 配置重启密钥往返" $roundTripOk "磁盘=DPAPI密文，Import=明文，Get-PlainSecret=一致"
    }
    finally {
        if (Test-Path -LiteralPath $tmpConfig) { Remove-Item -LiteralPath $tmpConfig -Force }
    }

    # ---- T22 节点档案历史持久化 ----
    $tmpHistory = Join-Path $root ("history-roundtrip-" + [guid]::NewGuid().ToString('N') + ".jsonl")
    try {
        $s1 = [pscustomobject]@{ At = (Get-Date).AddMinutes(-5); Node = 'Profile-Test'; DelayMs = 123; Mbps = 45.67; Ok = $true; ErrorKind = '' }
        $s2 = [pscustomobject]@{ At = (Get-Date); Node = 'Profile-Test'; DelayMs = 155; Mbps = 38.12; Ok = $true; ErrorKind = '' }
        $a1 = Append-HistorySample -Path $tmpHistory -Sample $s1
        $a2 = Append-HistorySample -Path $tmpHistory -Sample $s2
        $rows = @(Read-HistorySamples -Path $tmpHistory)
        $ok = $a1 -and $a2 -and $rows.Count -eq 2 -and $rows[1].Node -eq 'Profile-Test' -and
              [double]$rows[1].DelayMs -eq 155 -and [double]$rows[1].Mbps -eq 38.12 -and [bool]$rows[1].Ok
        Check "T22 节点档案跨重启保存" $ok "rows=$($rows.Count) lastDelay=$($rows[1].DelayMs) lastMbps=$($rows[1].Mbps)"
    }
    finally {
        if (Test-Path -LiteralPath $tmpHistory) { Remove-Item -LiteralPath $tmpHistory -Force }
    }
}
finally {
    Stop-MockController -Mock $mock
}

Write-Output ""
Write-Output ("SUMMARY: {0} PASS, {1} FAIL, {2} SKIP" -f $script:Pass, $script:Fail, $script:Skip)
if ($script:Fail -gt 0) { exit 1 }

#requires -Version 5.1
# Run-SelectorTests.ps1 - offline unit tests for lib\Selector.psm1 (v2.5 decision engine)
# Usage: powershell -ExecutionPolicy Bypass -File tests\Run-SelectorTests.ps1

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$mod = Join-Path $root 'lib\Selector.psm1'
Import-Module $mod -Force

$script:Pass = 0
$script:Fail = 0
function Check([string]$Id, [bool]$Ok, [string]$Detail) {
    if ($Ok) { $script:Pass++; Write-Host ("PASS {0}  {1}" -f $Id, $Detail) }
    else { $script:Fail++; Write-Host ("FAIL {0}  {1}" -f $Id, $Detail) -ForegroundColor Red }
}

function New-StatFrom {
    param([double[]]$Delays = @(), [double[]]$Speeds = @(), [int]$Fails = 0, $Now = (Get-Date))
    $s = New-NodeStat
    foreach ($d in @($Delays)) { $s = Update-NodeDelayStat -Stat $s -Ok $true -DelayMs $d -Now $Now }
    if ($Fails -gt 0) { 1..$Fails | ForEach-Object { $s = Update-NodeDelayStat -Stat $s -Ok $false -DelayMs $null -Now $Now } }
    foreach ($m in @($Speeds)) { $s = Update-NodeSpeedStat -Stat $s -Mbps $m -Now $Now }
    return $s
}

$pol = New-SelectorPolicy
$now = Get-Date '2026-12-01 10:00:00'

# S01 median (even count must average the two middles)
$m1 = Measure-Median -Values @(1, 2, 3)
$m2 = Measure-Median -Values @(10, 20)
$m3 = Measure-Median -Values @()
Check 'S01' (($m1 -eq 2) -and ($m2 -eq 15) -and ($null -eq $m3)) ("median odd={0} even={1} empty={2}" -f $m1, $m2, [string]$m3)

# S02 delay score: absolute bands, monotonic, bounded
$d30 = Get-DelayScore -DelayMs 30
$d120 = Get-DelayScore -DelayMs 120
$d400 = Get-DelayScore -DelayMs 400
$d900 = Get-DelayScore -DelayMs 900
Check 'S02' (($d30 -ge 99) -and ($d30 -gt $d120) -and ($d120 -gt $d400) -and ($d400 -gt $d900) -and ($d900 -le 0.01)) ("30={0} 120={1} 400={2} 900={3}" -f $d30, $d120, $d400, $d900)

# S03 speed score: concave, saturates at target, zero without data
$sp50 = Get-SpeedScore -Mbps 15 -Target 30
$sp100 = Get-SpeedScore -Mbps 30 -Target 30
$sp0 = Get-SpeedScore -Mbps 0 -Target 30
Check 'S03' (($sp100 -ge 99.9) -and ($sp50 -gt 55) -and ($sp50 -lt 70) -and ($sp0 -eq 0)) ("half={0} full={1} zero={2}" -f $sp50, $sp100, $sp0)

# S04 confidence: monotonic, bounded
$c1 = Get-NodeConfidence (New-StatFrom -Delays @(100))
$c5 = Get-NodeConfidence (New-StatFrom -Delays @(100, 100, 100, 100, 100))
$c0 = Get-NodeConfidence (New-NodeStat)
Check 'S04' (($c0 -eq 0) -and ($c1 -gt 0.1) -and ($c5 -gt $c1) -and ($c5 -lt 1)) ("n0={0} n1={1} n5={2}" -f $c0, $c1, $c5)

# S05 SRTT smoothing: one 800ms spike must not drag SRTT to 800
$s = New-StatFrom -Delays @(100, 100, 100, 100)
$before = [double]$s.Srtt
$s = Update-NodeDelayStat -Stat $s -Ok $true -DelayMs 800 -Now $now
$after = [double]$s.Srtt
Check 'S05' (($before -lt 110) -and ($after -lt 200) -and ($after -gt $before)) ("before={0:N1} afterSpike={1:N1}" -f $before, $after)

# S06 stability: loss and jitter both lower the score
$stClean = Get-StabilityScore -LossRate 0.0 -Srtt 100 -RttVar 5
$stLoss = Get-StabilityScore -LossRate 0.3 -Srtt 100 -RttVar 5
$stJitter = Get-StabilityScore -LossRate 0.0 -Srtt 100 -RttVar 80
Check 'S06' (($stClean -gt 95) -and ($stLoss -lt $stClean) -and ($stJitter -lt $stClean)) ("clean={0} loss={1} jitter={2}" -f $stClean, $stLoss, $stJitter)

# S07 shrinkage: same raw quality, fewer samples => lower score
$few = Get-NodeQuality -Node 'few' -Stat (New-StatFrom -Delays @(100) -Speeds @(20)) -Policy $pol -SpeedTarget 30
$many = Get-NodeQuality -Node 'many' -Stat (New-StatFrom -Delays @(100, 102, 98, 101, 99, 100) -Speeds @(20, 21, 19, 20)) -Policy $pol -SpeedTarget 30
Check 'S07' (([double]$many.Score -gt [double]$few.Score) -and ([double]$few.Confidence -lt [double]$many.Confidence)) ("few={0}/{1} many={2}/{3}" -f $few.Score, $few.Confidence, $many.Score, $many.Confidence)

# S08 eligibility gates
$e1 = Test-NodeEligible -Node 'never' -Stat (New-NodeStat) -Policy $pol -Now $now
$e2 = Test-NodeEligible -Node 'ok' -Stat (New-StatFrom -Delays @(120, 125)) -Policy $pol -Now $now
$e3 = Test-NodeEligible -Node 'dead' -Stat (New-StatFrom -Delays @(120) -Fails 2) -Policy $pol -Now $now
$locked = New-StatFrom -Delays @(120)
$locked.LockedUntil = $now.AddMinutes(10)
$e4 = Test-NodeEligible -Node 'locked' -Stat $locked -Policy $pol -Now $now
Check 'S08' ((-not $e1.Eligible) -and ($e2.Eligible) -and (-not $e3.Eligible) -and (-not $e4.Eligible)) ("never={0} ok={1} dead={2} locked={3}" -f $e1.Reason, $e2.Reason, $e3.Reason, $e4.Reason)

# S09 near-equal nodes must not switch
$qa = Get-NodeQuality -Node 'A' -Stat (New-StatFrom -Delays @(100, 101, 99, 100, 102) -Speeds @(20, 21, 20)) -Policy $pol -SpeedTarget 30
$qb = Get-NodeQuality -Node 'B' -Stat (New-StatFrom -Delays @(100, 100, 101, 99, 100) -Speeds @(20, 20, 21)) -Policy $pol -SpeedTarget 30
$ch = @{}
$dec = Get-SwitchDecision -CurrentNode 'A' -CurrentQuality $qa -Candidates @($qa, $qb) -Policy $pol -Now $now -Challengers $ch
Check 'S09' ($dec.Action -eq 'keep' -and $dec.Reason -eq 'within_tolerance') ("action={0} reason={1} delta={2}" -f $dec.Action, $dec.Reason, $dec.Delta)

# S10 clearly better node needs two confirmations
$good = Get-NodeQuality -Node 'C' -Stat (New-StatFrom -Delays @(55, 56, 54, 55, 57) -Speeds @(40, 42, 41)) -Policy $pol -SpeedTarget 30
$bad = Get-NodeQuality -Node 'A' -Stat (New-StatFrom -Delays @(260, 265, 258, 262, 260) -Speeds @(9, 9.5, 8.8)) -Policy $pol -SpeedTarget 30
$ch = @{}
$d1 = Get-SwitchDecision -CurrentNode 'A' -CurrentQuality $bad -Candidates @($bad, $good) -Policy $pol -Now $now -Challengers $ch
$ch = $d1.Challengers
$d2 = Get-SwitchDecision -CurrentNode 'A' -CurrentQuality $bad -Candidates @($bad, $good) -Policy $pol -Now $now.AddSeconds(10) -Challengers $ch
Check 'S10' (($d1.Reason -eq 'await_confirm') -and ($d2.Action -eq 'switch') -and ($d2.SwitchTo -eq 'C')) ("first={0} second={1}->{2} delta={3}" -f $d1.Reason, $d2.Action, $d2.SwitchTo, $d2.Delta)

# S11 cooldown blocks the switch but keeps the challenger streak
$ch = @{}
$last = $now.AddMinutes(-5)
$c1 = Get-SwitchDecision -CurrentNode 'A' -CurrentQuality $bad -Candidates @($bad, $good) -Policy $pol -Now $now -Challengers $ch -LastSwitchAt $last
$ch = $c1.Challengers
$c2 = Get-SwitchDecision -CurrentNode 'A' -CurrentQuality $bad -Candidates @($bad, $good) -Policy $pol -Now $now.AddMinutes(20) -Challengers $ch -LastSwitchAt $last
Check 'S11' (($c1.Reason -eq 'cooldown') -and ($c2.Action -eq 'switch')) ("during={0} after={1}" -f $c1.Reason, $c2.Action)

# S12 emergency takeover when the current node is degraded
$degraded = Get-NodeQuality -Node 'A' -Stat (New-StatFrom -Delays @(300) -Speeds @(5) -Fails 2) -Policy $pol -SpeedTarget 30
$ch = @{}
$em = Get-SwitchDecision -CurrentNode 'A' -CurrentQuality $degraded -Candidates @($good) -Policy $pol -Now $now -Challengers $ch -LastSwitchAt $now.AddMinutes(-30)
Check 'S12' ($em.Action -eq 'emergency' -and $em.SwitchTo -eq 'C') ("action={0} reason={1} to={2}" -f $em.Action, $em.Reason, $em.SwitchTo)

# S13 busy/test/hold gates block everything
$blk1 = Get-SwitchDecision -CurrentNode 'A' -CurrentQuality $bad -Candidates @($good) -Policy $pol -Now $now -TestRunning $true
$blk2 = Get-SwitchDecision -CurrentNode 'A' -CurrentQuality $bad -Candidates @($good) -Policy $pol -Now $now -TrafficBusy $true
$blk3 = Get-SwitchDecision -CurrentNode 'A' -CurrentQuality $bad -Candidates @($good) -Policy $pol -Now $now -Hold $true
Check 'S13' (($blk1.Action -eq 'keep') -and ($blk2.Action -eq 'keep') -and ($blk3.Action -eq 'keep')) ("test={0} busy={1} hold={2}" -f $blk1.Reason, $blk2.Reason, $blk3.Reason)

# S14 rate limit (3 switches in the last hour, max 3)
$hist = @($now.AddMinutes(-50), $now.AddMinutes(-30), $now.AddMinutes(-10))
$ch = @{ 'C' = 5 }
$rl = Get-SwitchDecision -CurrentNode 'A' -CurrentQuality $bad -Candidates @($bad, $good) -Policy $pol -Now $now -Challengers $ch -SwitchHistory $hist -LastSwitchAt $now.AddHours(-2)
Check 'S14' ($rl.Reason -eq 'rate_limited') ("reason={0}" -f $rl.Reason)

# S15 traffic estimate math
$te = Get-TrafficEstimate -NodeCount 10 -PerNodeCapBytes 52428800 -MeasureSec 3 -Samples 2 -SettleSec 2
Check 'S15' (($te.Bytes -eq 524288000) -and ($te.MB -eq 500) -and ($te.Seconds -eq 90)) ("bytes={0} mb={1} sec={2}" -f $te.Bytes, $te.MB, $te.Seconds)

# S16 pool speed target bounded by floor and ceiling
$t1 = Get-PoolSpeedTarget -Speeds @(1, 2, 3) -Policy $pol
$t2 = Get-PoolSpeedTarget -Speeds @(200, 300) -Policy $pol
$t3 = Get-PoolSpeedTarget -Speeds @() -Policy $pol
Check 'S16' (($t1 -eq 4) -and ($t2 -eq 50) -and ($t3 -eq 4)) ("slow={0} fast={1} empty={2}" -f $t1, $t2, $t3)

# ---------- v2.6 P1：证据层 ----------

function New-RoundsStat {
    # 按"轮次"造证据：每轮 1 次延迟（可选带宽），轮间隔 $StepMin 分钟
    param([int]$Rounds = 3, [double]$DelayMs = 120, [double]$Mbps = 0, [int]$StepMin = 10, $Start = (Get-Date '2026-12-01 09:00:00'))
    $s = New-NodeStat
    for ($i = 1; $i -le $Rounds; $i++) {
        $at = $Start.AddMinutes($StepMin * ($i - 1))
        $rid = 'cycle-' + $i
        $s = Update-NodeDelayStat -Stat $s -Ok $true -DelayMs $DelayMs -Now $at -RoundId $rid
        if ($Mbps -gt 0) { $s = Update-NodeSpeedStat -Stat $s -Mbps $Mbps -Now $at.AddSeconds(2) -RoundId $rid }
    }
    return $s
}

# S17 Kish：4 轮、间隔 10 分钟（跨度 ≥ 5min，span=1），每轮一个延迟单位 => n_eff = 4
# 用近乎不衰减的半衰期隔离新鲜度，只验 Kish 公式本身
$polKish = New-SelectorPolicy -Override @{ EvidenceHalfLifeMin = 100000.0 }
$ev17 = Get-NodeEvidence -Stat (New-RoundsStat -Rounds 4) -Policy $polKish -Now (Get-Date '2026-12-01 09:31:00')
Check 'S17' (([math]::Abs([double]$ev17.NEff - 4.0) -lt 0.01) -and ($ev17.Units -eq 4) -and ($ev17.SpanFactor -eq 1.0)) ("n_eff={0} units={1} span={2}" -f $ev17.NEff, $ev17.Units, $ev17.SpanFactor)

# S18 同一轮的多次探测合并成一个证据单元（重复探测不得刷高置信度）
$s18 = New-NodeStat
1..5 | ForEach-Object { $s18 = Update-NodeDelayStat -Stat $s18 -Ok $true -DelayMs 120 -Now $now -RoundId 'cycle-1' }
$ev18 = Get-NodeEvidence -Stat $s18 -Policy $pol -Now $now.AddSeconds(1)
$c18 = Get-NodeConfidence -Stat $s18 -Policy $pol -Now $now.AddSeconds(1)
$c18single = Get-NodeConfidence -Stat (New-RoundsStat -Rounds 1) -Policy $pol -Now (Get-Date '2026-12-01 09:00:30')
Check 'S18' (($ev18.Units -eq 1) -and ([double]$ev18.NEff -eq 1.0) -and ([math]::Abs($c18 - $c18single) -lt 0.01)) ("units={0} n_eff={1} conf={2} single={3}" -f $ev18.Units, $ev18.NEff, $c18, $c18single)

# S19 证据跨度分档：<30s ×0.5，<5min ×0.8，≥5min ×1.0
$uShort = @(@{ At = $now }, @{ At = $now.AddSeconds(20) })
$uMid = @(@{ At = $now }, @{ At = $now.AddMinutes(2) })
$uLong = @(@{ At = $now }, @{ At = $now.AddMinutes(6) })
$uOne = @(@{ At = $now })
$f1 = Get-EvidenceSpanFactor -Units $uShort
$f2 = Get-EvidenceSpanFactor -Units $uMid
$f3 = Get-EvidenceSpanFactor -Units $uLong
$f4 = Get-EvidenceSpanFactor -Units $uOne
Check 'S19' (($f1 -eq 0.5) -and ($f2 -eq 0.8) -and ($f3 -eq 1.0) -and ($f4 -eq 1.0)) ("short={0} mid={1} long={2} single={3}" -f $f1, $f2, $f3, $f4)

# S20 新鲜度：同样 3 轮证据，2 小时前的样本权重更低
$fresh = New-RoundsStat -Rounds 3 -Start (Get-Date '2026-12-01 09:00:00')
$old = New-RoundsStat -Rounds 3 -Start (Get-Date '2026-12-01 07:00:00')
$evFresh = Get-NodeEvidence -Stat $fresh -Policy $pol -Now (Get-Date '2026-12-01 09:21:00')
$evOld = Get-NodeEvidence -Stat $old -Policy $pol -Now (Get-Date '2026-12-01 09:21:00')
Check 'S20' ([double]$evOld.NEff -lt [double]$evFresh.NEff) ("fresh n_eff={0} old n_eff={1}" -f $evFresh.NEff, $evOld.NEff)

# S21 置信度 = 1 - exp(-n_eff/K)，有界且单调
$k = [double]$pol.EvidenceK
$ev21 = Get-NodeEvidence -Stat (New-RoundsStat -Rounds 3) -Policy $pol -Now (Get-Date '2026-12-01 09:21:00')
$expect21 = [Math]::Round(1.0 - [Math]::Exp(-1.0 * [double]$ev21.NEff / $k), 3)
$c21 = Get-NodeConfidence -Stat (New-RoundsStat -Rounds 3) -Policy $pol -Now (Get-Date '2026-12-01 09:21:00')
$c21more = Get-NodeConfidence -Stat (New-RoundsStat -Rounds 6) -Policy $pol -Now (Get-Date '2026-12-01 09:51:00')
Check 'S21' (($c21 -eq $expect21) -and ($c21more -gt $c21) -and ($c21more -lt 1.0) -and ($k -eq [double]$pol.EvidenceK)) ("conf={0} expect={1} more={2} K={3}" -f $c21, $expect21, $c21more, $k)

# S22 准入看 Mbps 绝对阈值，不看分数：把 MinQualityScore 抬到 99，够快的节点照样合格
$polStrict = New-SelectorPolicy -Override @{ MinQualityScore = 99.0; MinSpeedMbps = 8.0 }
$statFast = New-RoundsStat -Rounds 3 -DelayMs 550
$statFast = Update-NodeSpeedStat -Stat $statFast -Mbps 40 -Now (Get-Date '2026-12-01 09:20:02') -RoundId 'cycle-3'
$statSlow = New-RoundsStat -Rounds 3 -DelayMs 120
$statSlow = Update-NodeSpeedStat -Stat $statSlow -Mbps 3 -Now (Get-Date '2026-12-01 09:20:02') -RoundId 'cycle-3'
$q22fast = Get-NodeQuality -Node 'fast' -Stat $statFast -Policy $polStrict -Now (Get-Date '2026-12-01 09:21:00')
$q22slow = Get-NodeQuality -Node 'slow' -Stat $statSlow -Policy $polStrict -Now (Get-Date '2026-12-01 09:21:00')
$e22a = Test-NodeEligible -Node 'fast' -Stat $statFast -Policy $polStrict -Now (Get-Date '2026-12-01 09:21:00')
$e22b = Test-NodeEligible -Node 'slow' -Stat $statSlow -Policy $polStrict -Now (Get-Date '2026-12-01 09:21:00')
Check 'S22' (([double]$q22fast.Score -lt 99) -and ($e22a.Eligible) -and (-not $e22b.Eligible) -and ($e22b.Reason -eq 'speed_too_low')) ("fast score={0} -> {1} | slow score={2} -> {3}" -f $q22fast.Score, $e22a.Reason, $q22slow.Score, $e22b.Reason)

# ---------- v2.6 P1：DecisionResult 与门禁 ----------

function New-FakeQ {
    param([string]$Node, [double]$Score, [double]$Conf = 0.9, $Mbps = 40.0, [bool]$Degraded = $false, [bool]$HasData = $true)
    return [pscustomobject]@{
        Node = $Node; Score = $Score; Confidence = $Conf; Mbps = $Mbps
        HasData = $HasData; Degraded = $Degraded; NEff = 9.0; HasSpeed = ($null -ne $Mbps)
    }
}

# S23 决策结果带 DecisionId / ReasonCode / GateResults
$q23cur = New-FakeQ 'A' 50 0.9 40
$q23best = New-FakeQ 'B' 70 0.9 50
$ch23 = @{}
$d23 = Get-SwitchDecision -CurrentNode 'A' -CurrentQuality $q23cur -Candidates @($q23cur, $q23best) -Policy $pol -Now $now -Challengers $ch23
$gateNames = @($d23.GateResults | ForEach-Object { $_.Name })
Check 'S23' (($d23.DecisionId -like 'DEC-*') -and (-not [string]::IsNullOrWhiteSpace([string]$d23.ReasonCode)) -and ($d23.GateResults.Count -ge 3) -and ($gateNames -contains 'delta') -and ($gateNames -contains 'confirm')) ("id={0} code={1} gates={2}" -f $d23.DecisionId, $d23.ReasonCode, ($gateNames -join '>'))

# S24 引擎可能吐出的每个原因码都必须在 Spec 原因码目录里
$selPath = Join-Path $PSScriptRoot '..\lib\Selector.psm1'
$selText = [System.IO.File]::ReadAllText($selPath, [System.Text.Encoding]::UTF8)
$codes = @()
foreach ($m in [regex]::Matches($selText, "New-GateResult\s+'[^']+'\s+'([A-Z_]{4,})'")) { $codes += $m.Groups[1].Value }
foreach ($m in [regex]::Matches($selText, "Complete-Decision[^\r\n]*-ReasonCode\s+'([A-Z_]{4,})'")) { $codes += $m.Groups[1].Value }
$codes = @($codes | Sort-Object -Unique)
Import-Module (Join-Path $PSScriptRoot '..\lib\Spec.psm1') -Force
$missing = @($codes | Where-Object { -not (Test-ReasonCode -Code $_) })
Check 'S24' (($codes.Count -ge 12) -and ($missing.Count -eq 0)) ("codes={0} missing={1}" -f $codes.Count, ($missing -join ','))

# S25 速度不达标的最佳候选：拒绝切换并给出 NO_QUALIFIED_CANDIDATE
$q25cur = New-FakeQ 'A' 40 0.9 30
$q25best = New-FakeQ 'B' 75 0.9 5
$ch25 = @{}
$d25 = Get-SwitchDecision -CurrentNode 'A' -CurrentQuality $q25cur -Candidates @($q25cur, $q25best) -Policy $pol -Now $now -Challengers $ch25
Check 'S25' (($d25.Action -eq 'keep') -and ($d25.ReasonCode -eq 'NO_QUALIFIED_CANDIDATE')) ("action={0} code={1} gate={2}" -f $d25.Action, $d25.ReasonCode, $d25.BlockedGate)

# S26 证据不足的候选被置信度门挡住
$q26cur = New-FakeQ 'A' 50 0.9 40
$q26thin = New-FakeQ 'B' 90 0.2 50
$ch26 = @{}
$d26 = Get-SwitchDecision -CurrentNode 'A' -CurrentQuality $q26cur -Candidates @($q26cur, $q26thin) -Policy $pol -Now $now -Challengers $ch26
Check 'S26' (($d26.Action -eq 'keep') -and ($d26.ReasonCode -eq 'CONFIDENCE_BLOCKED')) ("action={0} code={1}" -f $d26.Action, $d26.ReasonCode)

# S27 sticky 只扣一次：delta 里不再减 sticky，阈值 = max(8, 0.12*cur) - 3
$q27cur = New-FakeQ 'A' 50 0.9 40
$q27near = New-FakeQ 'B' 54 0.9 50      # delta=4 < 8-3=5 -> 挡
$q27far = New-FakeQ 'C' 62 0.9 50       # delta=12 >= 5 -> 放行（但要过确认周期）
$ch27 = @{ 'C' = 1 }
$d27a = Get-SwitchDecision -CurrentNode 'A' -CurrentQuality $q27cur -Candidates @($q27cur, $q27near) -Policy $pol -Now $now -Challengers @{}
$d27b = Get-SwitchDecision -CurrentNode 'A' -CurrentQuality $q27cur -Candidates @($q27cur, $q27far) -Policy $pol -Now $now -Challengers $ch27
Check 'S27' (($d27a.ReasonCode -eq 'DELTA_BELOW_THRESHOLD') -and ([double]$d27a.RequiredDelta -eq 8.0) -and ([double]$d27a.StickyApplied -eq 3.0) -and
             ($d27b.ReasonCode -eq 'SWITCH_APPROVED') -and ([double]$d27b.Delta -eq 12.0) -and ($d27b.SwitchTo -eq 'C')) ("near={0} delta={1} need={2} | far={3} delta={4}" -f $d27a.ReasonCode, $d27a.Delta, $d27a.RequiredDelta, $d27b.ReasonCode, $d27b.Delta)

# S28 可用性下限只有一个来源：DefaultPolicy.MinSpeedMbps 必须等于 config 的 Guard.Speed.MinMbps
# 源码包按约定不含 config.v2.json（含控制器地址与密钥），缺文件时降级为 SKIP，而不是 FAIL。
$cfgPath = Join-Path $PSScriptRoot '..\config.v2.json'
if (-not (Test-Path -LiteralPath $cfgPath)) {
    Write-Host 'SKIP S28 无 config.v2.json（源码包按约定不含配置），跳过"策略下限 = 配置下限"的一致性检查'
} else {
    $cfgObj = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
    $cfgMin = [double]$cfgObj.Guard.Speed.MinMbps
    Check 'S28' (([double]$pol.MinSpeedMbps -eq $cfgMin) -and ($cfgMin -eq 8.0)) ("policy={0} config={1}" -f $pol.MinSpeedMbps, $cfgMin)
}

Write-Host ''
Write-Host ("RESULT: {0} PASS, {1} FAIL" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 }

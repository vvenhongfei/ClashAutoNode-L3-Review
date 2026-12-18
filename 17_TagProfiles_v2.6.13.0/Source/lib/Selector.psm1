# Selector.psm1 - node quality scoring + switch decision engine (pure functions, PS 5.1)
#
# Why this module exists
#   v2.4 decided a switch with: score(delay, loss, speed) + a single tolerance and a
#   global cooldown. That answers "is another node better?" but not "is the difference
#   real, and is switching worth it?". Two nodes 3 points apart swap every cycle.
#   This module separates the two questions:
#     1) How good is a node, in absolute terms, with bounded confidence?
#     2) Is switching now justified given noise, dwell time, switch cost and rate limits?
#
# References (all public implementations of the same idea):
#   - sing-box urltest: interval 3m, tolerance 50ms default, idle_timeout 30m; a new
#     outbound must be faster than the current one by more than tolerance.
#   - mihomo / Clash url-test: tolerance (ms) is a switch threshold, not a delay filter,
#     precisely to stop flapping between two near-equal exits.
#   - RFC 6298: SRTT / RTTVAR smoothing (alpha 1/8, beta 1/4) instead of a raw last sample.
#   - TCP throughput practice: measure a window, drop the ramp-up, prefer the median of
#     repeated windows; a single 3s window is noise, the max of two is optimistic.
#
# Design rules kept deliberately explicit:
#   - No side effects: no I/O, no network, no global state. Everything is data in/out.
#   - Every score is 0..100, higher is better (the old engine was 0..1, lower better,
#     which made "tolerance" mean the opposite of the intuition and hid the scale).
#   - Absolute bands, not "relative to the best of this round": a pool of 20 bad nodes
#     must not produce a node with score 95.
#   - Confidence shrinkage: a node with one lucky sample is pulled towards the prior,
#     so it cannot beat a node with ten consistent samples by noise.

$script:DefaultPolicy = @{
    WeightSpeed        = 0.40
    WeightDelay        = 0.32
    WeightStability    = 0.28
    PriorScore         = 55.0
    MaxDelayMs         = 600.0
    # v2.6：分数阈值退出准入。绝对分以 ReferenceMbps=80 为标尺，13.9 Mbps（本机 P50）
    # 只值约 25 分，再用 MinQualityScore=45 卡会把一半节点判死。准入改为 Mbps 绝对阈值。
    MinQualityScore    = 45.0          # 已废弃：仅保留给旧调用方，不再参与任何判定
    MinSpeedMbps       = 8.0           # 准入硬阈值（沿用 config 的 Guard.Speed.MinMbps=8）
    ReferenceMbps      = 80.0          # 速度绝对分标尺（≈本机 P99）
    MinImproveScore    = 8.0
    MinImproveRatio    = 0.12
    StickyBonus        = 3.0
    ConfirmCycles      = 2
    CooldownMin        = 15
    EmergencyCooldownSec = 60
    EmergencyMinGain    = 3.0
    # v2.6.13（R3）：应急通道触发阈值。原为散落在 Get-SwitchDecision 里的魔法数字 40.0，
    # 收敛进 Policy 使"当前节点多差才算应急"可配置、可审查、可测试。
    EmergencyScoreFloor = 40.0
    MaxPerHour         = 3
    UnknownCurrentScore = 50.0
    SpeedFloorMbps     = 4.0
    SpeedCeilingMbps   = 50.0
    MaxFailStreak      = 2
    SpeedSampleWindowMin = 30
    DegradePenalty     = 12.0
    FailPenalty        = 8.0

    # ---- 证据层（v2.6 §7.1）----
    MinConfidence        = 0.35        # 候选置信度低于此值不参与切换
    EvidenceHalfLifeMin  = 30.0        # 新鲜度半衰期：30 分钟前的样本权重减半
    EvidenceSpanShortSec = 30          # 证据跨度 < 30s → ×0.5
    EvidenceSpanMidSec   = 300         # < 5min → ×0.8，≥ 5min → ×1.0
    DelayEvidenceWeight  = 1.0         # 一次延迟探针的证据权重
    SpeedEvidenceWeight  = 2.0         # 一次带宽窗口更难得，权重加倍（沿用 v2.5 的 2×）
    # n_eff 的 Kish 收敛常数 K。v2.5 的 K=5 是对"计数"标定的，换成 n_eff 后尺度不同，
    # 必须重标（见 docs\P1-回归报告.md 的标定表）。取 4.0：单轮证据 conf≈0.20（被
    # MinConfidence 挡住），两轮≈0.59，三轮≈0.74。
    EvidenceK            = 4.0
    ScoringVersion        = '2.6.0'
    DecisionPolicyVersion = '2.6.0'
    EvidencePolicyVersion = '2.6.0'
}

# v2.6.13（R3）：散落的判定阈值集中声明（模块级常量），避免魔法数字藏在函数体内。
# 这两个函数（Update-NodeDelayStat / Get-NodeLossRate）无 Policy 上下文，故用脚本常量而非 Policy 键。
$script:DegradeFailStreak = 2   # 连续失败 >= 2 次 -> 标记 Degraded（原硬编码在 Update-NodeDelayStat）
$script:MinLossSamples    = 5   # 损失率至少 5 个样本才计算（原硬编码在 Get-NodeLossRate）

function New-SelectorPolicy {
    param([hashtable]$Override)
    $p = @{}
    foreach ($k in $script:DefaultPolicy.Keys) { $p[$k] = $script:DefaultPolicy[$k] }
    if ($null -ne $Override) {
        foreach ($k in $Override.Keys) { if ($p.ContainsKey($k)) { $p[$k] = $Override[$k] } }
    }
    return $p
}

# ---------- small math helpers ----------

function Measure-Median {
    param($Values)
    $v = @()
    foreach ($x in @($Values)) {
        $d = 0.0
        if ($null -ne $x -and [double]::TryParse([string]$x, [ref]$d)) { $v += $d }
    }
    if ($v.Count -eq 0) { return $null }
    $s = @($v | Sort-Object)
    $n = $s.Count
    if (($n % 2) -eq 1) { return [double]$s[[int](($n - 1) / 2)] }
    $a = [double]$s[[int]($n / 2) - 1]
    $b = [double]$s[[int]($n / 2)]
    return ($a + $b) / 2.0
}

function Get-Percentile {
    param($Values, [double]$P)
    $v = @()
    foreach ($x in @($Values)) {
        $d = 0.0
        if ($null -ne $x -and [double]::TryParse([string]$x, [ref]$d) -and $d -gt 0) { $v += $d }
    }
    if ($v.Count -eq 0) { return $null }
    $s = @($v | Sort-Object)
    if ($s.Count -eq 1) { return [double]$s[0] }
    $rank = ($s.Count - 1) * ($P / 100.0)
    $lo = [int][Math]::Floor($rank)
    $hi = [int][Math]::Ceiling($rank)
    if ($lo -eq $hi) { return [double]$s[$lo] }
    $w = $rank - $lo
    return ([double]$s[$lo] * (1.0 - $w)) + ([double]$s[$hi] * $w)
}

# ---------- per-node statistics ----------

function New-NodeStat {
    return @{
        DelaySamples = 0
        Srtt         = 0.0      # RFC 6298 smoothed RTT (ms)
        RttVar       = 0.0      # RFC 6298 RTT variance (ms)
        LastDelayMs  = $null
        LastDelayAt  = $null
        DelayOkStreak = 0
        FailStreak   = 0
        Recent       = @()      # recent ok/fail results, newest last
        DelayHist    = @()      # @{ At; Ok; Ms; Round } —— 证据层的原始记录（带时间与轮次）
        SpeedSamples = 0
        SpeedHist    = @()      # array of @{ Mbps = x; At = datetime; Round = id }
        Speed        = $null    # median of recent windows (Mbps)
        LastSpeedAt  = $null
        Degraded     = $false
        LockedUntil  = $null
    }
}

# 调用方不给 RoundId 时，把这一次调用当成独立一轮。同一轮多次探测要合并成一个证据单元，
# 必须由调用方显式传同一个 RoundId（主脚本用 cycle 号）。
$script:RoundSeq = 0
function New-EvidenceRound {
    $script:RoundSeq++
    return ('auto-' + $script:RoundSeq)
}

function Update-NodeDelayStat {
    param($Stat, [bool]$Ok, $DelayMs, $Now = (Get-Date), [string]$RoundId = '')
    if ($null -eq $Stat) { return $null }
    if ([string]::IsNullOrWhiteSpace($RoundId)) { $RoundId = New-EvidenceRound }
    $recent = @($Stat.Recent) + @([bool]$Ok)
    if ($recent.Count -gt 20) { $recent = @($recent | Select-Object -Last 20) }
    $Stat.Recent = $recent
    $Stat.LastDelayAt = $Now

    $r = 0.0
    $hasMs = ($null -ne $DelayMs) -and [double]::TryParse([string]$DelayMs, [ref]$r) -and $r -gt 0
    $hist = @($Stat.DelayHist) + @(@{ At = $Now; Ok = [bool]$Ok; Ms = $(if ($hasMs) { $r } else { $null }); Round = $RoundId })
    if ($hist.Count -gt 40) { $hist = @($hist | Select-Object -Last 40) }
    $Stat.DelayHist = $hist

    if (-not $Ok) {
        $Stat.FailStreak = [int]$Stat.FailStreak + 1
        $Stat.DelayOkStreak = 0
        if ([int]$Stat.FailStreak -ge [int]$script:DegradeFailStreak) { $Stat.Degraded = $true }
        return $Stat
    }

    if (-not $hasMs) { return $Stat }

    $Stat.FailStreak = 0
    $Stat.DelayOkStreak = [int]$Stat.DelayOkStreak + 1
    if ([int]$Stat.DelaySamples -eq 0) {
        $Stat.Srtt = $r
        $Stat.RttVar = $r / 2.0
    } else {
        $dev = [Math]::Abs([double]$Stat.Srtt - $r)
        $Stat.RttVar = 0.75 * [double]$Stat.RttVar + 0.25 * $dev
        $Stat.Srtt = 0.875 * [double]$Stat.Srtt + 0.125 * $r
    }
    $Stat.DelaySamples = [int]$Stat.DelaySamples + 1
    $Stat.LastDelayMs = $r
    if ([int]$Stat.DelayOkStreak -ge 2) { $Stat.Degraded = $false }
    return $Stat
}

function Update-NodeSpeedStat {
    param($Stat, $Mbps, $Now = (Get-Date), [int]$WindowMin = 30, [string]$RoundId = '')
    if ($null -eq $Stat) { return $null }
    $m = 0.0
    if ($null -eq $Mbps -or -not [double]::TryParse([string]$Mbps, [ref]$m) -or $m -le 0) { return $Stat }
    if ([string]::IsNullOrWhiteSpace($RoundId)) { $RoundId = New-EvidenceRound }

    $hist = @($Stat.SpeedHist)
    $hist += @(@{ Mbps = $m; At = $Now; Round = $RoundId })
    if ($hist.Count -gt 8) { $hist = @($hist | Select-Object -Last 8) }
    $Stat.SpeedHist = $hist
    $Stat.SpeedSamples = [int]$Stat.SpeedSamples + 1
    $Stat.LastSpeedAt = $Now

    $live = @()
    foreach ($h in $hist) {
        $at = $h.At
        if ($null -ne $at -and ($Now - [datetime]$at).TotalMinutes -le $WindowMin) { $live += [double]$h.Mbps }
    }
    if ($live.Count -eq 0) { $live = @($m) }
    if ($live.Count -gt 5) { $live = @($live | Select-Object -Last 5) }
    $Stat.Speed = Measure-Median -Values $live
    return $Stat
}

function Get-NodeLossRate {
    param($Stat)
    if ($null -eq $Stat) { return 0.0 }
    $r = @($Stat.Recent)
    if ($r.Count -lt [int]$script:MinLossSamples) { return 0.0 }
    $fail = @($r | Where-Object { -not [bool]$_ }).Count
    return ([double]$fail / [double]$r.Count)
}

# ---------- absolute band scores (0..100) ----------

function Get-DelayScore {
    param($DelayMs)
    $d = 0.0
    if ($null -eq $DelayMs -or -not [double]::TryParse([string]$DelayMs, [ref]$d) -or $d -le 0) { return 0.0 }
    # control points: latency band -> score. Bands follow what a human feels:
    # <60ms indistinguishable, 150ms noticeable, 300ms sluggish, >600ms unusable.
    $pts = @(
        @(30, 100.0), @(60, 95.0), @(100, 88.0), @(150, 78.0), @(220, 65.0),
        @(320, 48.0), @(450, 30.0), @(600, 15.0), @(900, 0.0)
    )
    if ($d -le [double]$pts[0][0]) { return 100.0 }
    for ($i = 1; $i -lt $pts.Count; $i++) {
        $x0 = [double]$pts[$i - 1][0]; $y0 = [double]$pts[$i - 1][1]
        $x1 = [double]$pts[$i][0];     $y1 = [double]$pts[$i][1]
        if ($d -le $x1) {
            $w = ($d - $x0) / ($x1 - $x0)
            return [Math]::Round($y0 + ($y1 - $y0) * $w, 2)
        }
    }
    return 0.0
}

function Get-SpeedScore {
    param($Mbps, $Target)
    $m = 0.0; $t = 0.0
    if ($null -eq $Mbps -or -not [double]::TryParse([string]$Mbps, [ref]$m) -or $m -le 0) { return 0.0 }
    if ($null -eq $Target -or -not [double]::TryParse([string]$Target, [ref]$t) -or $t -le 0) { return 0.0 }
    $ratio = $m / $t
    if ($ratio -ge 1.0) { return 100.0 }
    # concave: half of target is still useful (0.5^0.7 = 0.62), a tenth is not.
    return [Math]::Round(100.0 * [Math]::Pow($ratio, 0.7), 2)
}

function Get-StabilityScore {
    param($LossRate, $Srtt, $RttVar)
    $loss = 0.0
    if ($null -ne $LossRate -and [double]::TryParse([string]$LossRate, [ref]$loss)) {
        $loss = [Math]::Max(0.0, [Math]::Min(1.0, $loss))
    }
    $s = 0.0; $v = 0.0
    $cv = 0.0
    if ([double]::TryParse([string]$Srtt, [ref]$s) -and $s -gt 0 -and
        [double]::TryParse([string]$RttVar, [ref]$v) -and $v -gt 0) {
        $cv = $v / $s
    }
    $jitter = [Math]::Min(1.0, $cv / 0.8)
    $score = 100.0 * (1.0 - $loss) * (1.0 - 0.6 * $jitter)
    return [Math]::Round([Math]::Max(0.0, $score), 2)
}

# ---------- evidence layer (v2.6 §7.1) ----------
#
# v2.5 counted samples: conf = 1 - exp(-n/5), n = delays + 2 x speed windows.
# Counting is wrong when the samples are not independent: five probes fired inside the
# same cycle are one observation repeated, and a probe from two hours ago is not the
# same evidence as one from two minutes ago. v2.6 replaces the count with the Kish
# effective sample size over weighted evidence units:
#
#     w_i   = kind_weight x freshness(age)      (one unit per round per kind)
#     n_eff = (Sigma w)^2 / Sigma w^2  x span_factor
#     conf  = 1 - exp(-n_eff / K)
#
# K is NOT 5: the scale changed with n_eff, keeping 5 would shift every confidence
# and silently disable MinConfidence. K is recalibrated against history.csv
# (docs\P1-回归报告.md keeps the before/after table).

function Get-EvidenceFreshness {
    param($AgeMin, [double]$HalfLifeMin = 30.0)
    $age = 0.0
    if ($null -eq $AgeMin -or -not [double]::TryParse([string]$AgeMin, [ref]$age)) { $age = 0.0 }
    if ($age -lt 0) { $age = 0.0 }
    if ($HalfLifeMin -le 0) { return 1.0 }
    return [Math]::Pow(0.5, $age / $HalfLifeMin)
}

function Get-EvidenceSpanFactor {
    # 证据跨度太短 = 同一次网络状况下的重复采样，不能当成独立证据。
    param($Units, [int]$ShortSec = 30, [int]$MidSec = 300)
    $ats = @()
    foreach ($u in @($Units)) {
        if ($null -ne $u -and $null -ne $u.At) { $ats += [datetime]$u.At }
    }
    if ($ats.Count -lt 2) { return 1.0 }   # 单点没有"跨度"可言，不叠加惩罚（新鲜度已经算过）
    $sorted = @($ats | Sort-Object)
    $span = ([datetime]$sorted[$sorted.Count - 1] - [datetime]$sorted[0]).TotalSeconds
    if ($span -lt $ShortSec) { return 0.5 }
    if ($span -lt $MidSec) { return 0.8 }
    return 1.0
}

function Get-NodeEvidence {
    <#
        返回 @{ NEff; Units; SpanFactor; WeightSum; FreshnessMean; FromHistory }
        Units 是"合并后的证据单元"数量（同一轮同一类只算一个）。
    #>
    param($Stat, $Policy, $Now = (Get-Date))
    if ($null -eq $Policy) { $Policy = New-SelectorPolicy }
    $out = [pscustomobject]@{
        NEff = 0.0; Units = 0; SpanFactor = 1.0; WeightSum = 0.0; FreshnessMean = 0.0; FromHistory = $false
    }
    if ($null -eq $Stat) { return $out }

    $halfLife = [double]$Policy.EvidenceHalfLifeMin
    $wDelay = [double]$Policy.DelayEvidenceWeight
    $wSpeed = [double]$Policy.SpeedEvidenceWeight

    # 候选证据：@{ Kind; At; Round }
    $raw = @()
    $fromHist = $false
    foreach ($h in @($Stat.DelayHist)) {
        if ($null -eq $h) { continue }
        if (-not [bool]$h.Ok) { continue }                     # 探测失败不计入有效样本
        $ms = 0.0
        if ($null -eq $h.Ms -or -not [double]::TryParse([string]$h.Ms, [ref]$ms) -or $ms -le 0) { continue }
        $raw += @(@{ Kind = 'delay'; At = $h.At; Round = [string]$h.Round })
        $fromHist = $true
    }
    foreach ($h in @($Stat.SpeedHist)) {
        if ($null -eq $h) { continue }
        $m = 0.0
        if ($null -eq $h.Mbps -or -not [double]::TryParse([string]$h.Mbps, [ref]$m) -or $m -le 0) { continue }
        $raw += @(@{ Kind = 'speed'; At = $h.At; Round = [string]$h.Round })
        $fromHist = $true
    }
    # 兼容旧状态：只有计数、没有带时间的明细时，按"每次调用一轮、权重 1"退化成老口径。
    if (-not $fromHist) {
        for ($i = 0; $i -lt [int]$Stat.DelaySamples; $i++) { $raw += @(@{ Kind = 'delay'; At = $null; Round = ('legacy-d' + $i) }) }
        for ($i = 0; $i -lt [int]$Stat.SpeedSamples; $i++) { $raw += @(@{ Kind = 'speed'; At = $null; Round = ('legacy-s' + $i) }) }
    }

    # 同一轮同一类的多次探测 → 只留一个证据单元（权重取其中最大值）
    $byKey = @{}
    foreach ($u in $raw) {
        $kindW = $wDelay
        if ($u.Kind -eq 'speed') { $kindW = $wSpeed }
        $fresh = 1.0
        if ($null -ne $u.At) { $fresh = Get-EvidenceFreshness -AgeMin ($Now - [datetime]$u.At).TotalMinutes -HalfLifeMin $halfLife }
        $w = $kindW * $fresh
        $key = [string]$u.Round + '|' + [string]$u.Kind
        if (-not $byKey.ContainsKey($key)) { $byKey[$key] = @{ Kind = $u.Kind; At = $u.At; Weight = $w } }
        elseif ([double]$w -gt [double]$byKey[$key].Weight) { $byKey[$key].Weight = $w; $byKey[$key].At = $u.At }
    }
    if ($byKey.Count -eq 0) { return $out }

    $units = @()
    $sumW = 0.0; $sumW2 = 0.0; $sumFresh = 0.0
    foreach ($k in $byKey.Keys) {
        $u = $byKey[$k]
        $units += $u
        $sumW += [double]$u.Weight
        $sumW2 += [double]$u.Weight * [double]$u.Weight
    }
    if ($sumW2 -le 0) { return $out }
    $span = Get-EvidenceSpanFactor -Units $units -ShortSec ([int]$Policy.EvidenceSpanShortSec) -MidSec ([int]$Policy.EvidenceSpanMidSec)
    $nEff = (($sumW * $sumW) / $sumW2) * $span

    # 坑（S20 抓到）：Kish 公式对权重的整体缩放不变——所有样本一起变旧时，
    # n_eff 一点都不降，两小时前的证据会和刚测的证据一样有把握。
    # 所以"整体陈旧"必须单独乘一次，按最新一条证据的年龄算。
    $newest = $null
    foreach ($u in $units) {
        if ($null -eq $u.At) { continue }
        if ($null -eq $newest -or [datetime]$u.At -gt [datetime]$newest) { $newest = [datetime]$u.At }
    }
    if ($null -ne $newest) {
        $staleFactor = Get-EvidenceFreshness -AgeMin ($Now - $newest).TotalMinutes -HalfLifeMin $halfLife
        $nEff = $nEff * $staleFactor
        $out.FreshnessMean = [Math]::Round($staleFactor, 3)
    }

    $out.NEff = [Math]::Round($nEff, 3)
    $out.Units = $units.Count
    $out.SpanFactor = [double]$span
    $out.WeightSum = [Math]::Round($sumW, 3)
    $out.FreshnessMean = [Math]::Round(($sumW / [Math]::Max(0.0001, ($wDelay * $units.Count))), 3)
    $out.FromHistory = $fromHist
    return $out
}

function Get-NodeConfidence {
    param($Stat, $Policy, $Now = (Get-Date))
    if ($null -eq $Stat) { return 0.0 }
    if ($null -eq $Policy) { $Policy = New-SelectorPolicy }
    $ev = Get-NodeEvidence -Stat $Stat -Policy $Policy -Now $Now
    if ([double]$ev.NEff -le 0) { return 0.0 }
    $k = [double]$Policy.EvidenceK
    if ($k -le 0) { $k = 3.5 }
    return [Math]::Round(1.0 - [Math]::Exp(-1.0 * [double]$ev.NEff / $k), 3)
}

# ---------- eligibility ----------

function Test-NodeEligible {
    param([string]$Node, $Stat, $Policy, $Now = (Get-Date))
    if ($null -eq $Policy) { $Policy = New-SelectorPolicy }
    if ([string]::IsNullOrWhiteSpace($Node)) { return [pscustomobject]@{ Eligible = $false; Reason = 'empty_name' } }
    if ($null -eq $Stat) { return [pscustomobject]@{ Eligible = $false; Reason = 'no_data' } }
    if ($null -ne $Stat.LockedUntil -and $Now -lt [datetime]$Stat.LockedUntil) {
        return [pscustomobject]@{ Eligible = $false; Reason = 'locked' }
    }
    if ([int]$Stat.FailStreak -ge [int]$Policy.MaxFailStreak) {
        return [pscustomobject]@{ Eligible = $false; Reason = 'failing' }
    }
    if ([int]$Stat.DelaySamples -eq 0) { return [pscustomobject]@{ Eligible = $false; Reason = 'never_measured' } }
    if ([double]$Stat.Srtt -gt [double]$Policy.MaxDelayMs) {
        return [pscustomobject]@{ Eligible = $false; Reason = 'delay_too_high' }
    }
    $sp = 0.0
    if ($null -ne $Stat.Speed -and [double]::TryParse([string]$Stat.Speed, [ref]$sp)) {
        if ($sp -gt 0 -and -not (Test-NodeSwitchEligible -Stage 'history' -SpeedMbps $sp -FloorMbps ([double]$Policy.MinSpeedMbps) -Now $Now).Eligible) {
            return [pscustomobject]@{ Eligible = $false; Reason = 'speed_too_low' }
        }
    }
    return [pscustomobject]@{ Eligible = $true; Reason = 'ok' }
}

# ---------- quality ----------

function Get-NodeQuality {
    param([string]$Node, $Stat, $Policy, [double]$SpeedTarget = 0.0, $Now = (Get-Date))
    if ($null -eq $Policy) { $Policy = New-SelectorPolicy }
    $delayScore = 0.0
    $speedScore = 0.0
    $stabScore = 0.0
    $conf = 0.0
    $nEff = 0.0
    $evUnits = 0
    $hasData = $false

    if ($null -ne $Stat) {
        if ([double]$Stat.Srtt -gt 0) { $delayScore = Get-DelayScore -DelayMs $Stat.Srtt; $hasData = $true }
        # 绝对分标尺固定为 ReferenceMbps；SpeedTarget 只作显式覆盖（测试/实验用）。
        $target = $SpeedTarget
        if ($target -le 0) { $target = [double]$Policy.ReferenceMbps }
        if ($target -le 0) { $target = [double]$Policy.SpeedFloorMbps }
        if ($null -ne $Stat.Speed -and [double]$Stat.Speed -gt 0) {
            $speedScore = Get-SpeedScore -Mbps $Stat.Speed -Target $target
            $hasData = $true
        }
        $loss = Get-NodeLossRate $Stat
        # RTTVAR of a single sample is meaningless (cv = 0.5 by construction), which
        # would systematically punish fresh nodes. Only score jitter from 3 samples up.
        $rttvar = 0.0
        if ([int]$Stat.DelaySamples -ge 3) { $rttvar = [double]$Stat.RttVar }
        $stabScore = Get-StabilityScore -LossRate $loss -Srtt $Stat.Srtt -RttVar $rttvar
        $ev = Get-NodeEvidence -Stat $Stat -Policy $Policy -Now $Now
        $nEff = [double]$ev.NEff
        $evUnits = [int]$ev.Units
        $conf = Get-NodeConfidence -Stat $Stat -Policy $Policy -Now $Now
    }

    if (-not $hasData) {
        return [pscustomobject]@{
            Node = $Node; Score = 0.0; Raw = 0.0; Confidence = 0.0; HasData = $false
            DelayScore = 0.0; SpeedScore = 0.0; StabilityScore = 0.0; LossRate = 0.0; Degraded = $false
            NEff = 0.0; Units = 0; Mbps = $null; HasSpeed = $false; SpeedTarget = $SpeedTarget
        }
    }

    $ws = [double]$Policy.WeightSpeed; $wd = [double]$Policy.WeightDelay; $wt = [double]$Policy.WeightStability
    # A node with no successful speed window must not be scored as if it delivered
    # 0 Mbps: when the bandwidth probe is unavailable (busy uplink, blocked source,
    # proxy refusing ranged downloads) every node would lose the same 40-point term
    # and the ranking would collapse to delay-only noise. Drop the term instead and
    # renormalise the remaining weights.
    $hasSpeed = ($null -ne $Stat) -and ([int]$Stat.SpeedSamples -gt 0) -and ([double]$Stat.Speed -gt 0)
    if (-not $hasSpeed) { $ws = 0.0 }
    $sum = $ws + $wd + $wt
    if ($sum -le 0) { $sum = 1.0 }
    $raw = ($ws * $speedScore + $wd * $delayScore + $wt * $stabScore) / $sum

    # shrinkage towards the prior: one sample must not outrank ten consistent ones
    $prior = [double]$Policy.PriorScore
    $score = $prior + $conf * ($raw - $prior)

    if ([bool]$Stat.Degraded) { $score -= [double]$Policy.DegradePenalty }
    $fs = [int]$Stat.FailStreak
    if ($fs -gt 0) { $score -= [double]$Policy.FailPenalty * [Math]::Min(2, $fs) }

    $score = [Math]::Max(0.0, [Math]::Min(100.0, $score))
    $mbpsOut = $null
    if ($hasSpeed) { $mbpsOut = [Math]::Round([double]$Stat.Speed, 2) }
    return [pscustomobject]@{
        Node = $Node
        Score = [Math]::Round($score, 2)
        Raw = [Math]::Round($raw, 2)
        Confidence = $conf
        NEff = [Math]::Round($nEff, 3)
        Units = $evUnits
        HasData = $true
        DelayScore = [Math]::Round($delayScore, 2)
        SpeedScore = [Math]::Round($speedScore, 2)
        StabilityScore = [Math]::Round($stabScore, 2)
        HasSpeed = $hasSpeed
        Mbps = $mbpsOut
        SpeedTarget = $(if ($SpeedTarget -gt 0) { $SpeedTarget } else { [double]$Policy.ReferenceMbps })
        LossRate = [Math]::Round((Get-NodeLossRate $Stat), 3)
        Degraded = [bool]$Stat.Degraded
    }
}

function Get-PoolSpeedTarget {
    param($Speeds, $Policy)
    if ($null -eq $Policy) { $Policy = New-SelectorPolicy }
    $p75 = Get-Percentile -Values $Speeds -P 75
    $target = [double]$Policy.SpeedFloorMbps
    if ($null -ne $p75 -and $p75 -gt $target) { $target = [double]$p75 }
    if ($target -gt [double]$Policy.SpeedCeilingMbps) { $target = [double]$Policy.SpeedCeilingMbps }
    if ($target -le 0) { $target = 1.0 }
    return [Math]::Round($target, 2)
}

# ---------- switch decision ----------

function Test-SwitchRateOk {
    param($SwitchHistory, [datetime]$Now, [int]$MaxPerHour = 3)
    $cut = $Now.AddHours(-1)
    $count = 0
    foreach ($t in @($SwitchHistory)) {
        $d = [datetime]::MinValue
        if ($t -is [datetime]) { $d = $t }
        elseif ([datetime]::TryParse([string]$t, [ref]$d)) { }
        if ($d -ne [datetime]::MinValue -and $d -ge $cut) { $count++ }
    }
    return [pscustomobject]@{ Ok = ($count -lt $MaxPerHour); Count = $count; Max = $MaxPerHour }
}

function New-DecisionId {
    param([datetime]$Now = (Get-Date))
    return ('DEC-' + $Now.ToString('yyyyMMddHHmmss') + '-' + ([guid]::NewGuid().ToString('N')).Substring(0, 6))
}

function New-GateResult {
    param([string]$Name, [string]$Code, [bool]$Passed, [string]$Detail = '')
    return [pscustomobject]@{ Name = [string]$Name; Code = [string]$Code; Passed = [bool]$Passed; Detail = [string]$Detail }
}

function Complete-Decision {
    <# 收口：写回原因与门禁结果，并标出第一个失败门（用于日志与对账） #>
    param($Out, $Gates, [string]$Reason, [string]$ReasonCode)
    $Out.Reason = $Reason
    $Out.ReasonCode = $ReasonCode
    $Out.GateResults = @($Gates)
    foreach ($g in @($Gates)) {
        if (-not [bool]$g.Passed) { $Out.BlockedGate = [string]$g.Name; $Out.Blocked = [string]$g.Name; break }
    }
    return $Out
}

function Get-SwitchDecision {
    <#
        返回值是 DecisionResult（v2.6 §决策）：
          DecisionId / Action / SwitchTo / ReasonCode / GateResults[] / Delta / Ratio ...
        Reason 是 v2.5 的短标签，保留给既有日志与测试；ReasonCode 是原因码目录里的正式码。
        GateResults 记录"每个门都判过什么"，而不是只留第一个失败项——这是可解释性的下限。

        v2.6 口径修正（契约 §7.4）：
          RequiredDelta = max(MinImproveScore, MinImproveRatio x curScore)
          delta         = bestScore - curScore          （sticky 不再进 delta）
          判定          = delta >= RequiredDelta - StickyBonus
          sticky 只扣一次，分子分母口径一致（ratio 的分母是 curScore，不是 curScore + sticky）。
    #>
    param(
        [string]$CurrentNode,
        $CurrentQuality,
        $Candidates,                 # array of quality objects (Get-NodeQuality output)
        $Policy,
        [datetime]$Now = (Get-Date),
        $LastSwitchAt = [datetime]::MinValue,
        $SwitchHistory = @(),
        $Challengers = @{},
        [bool]$TestRunning = $false,
        [bool]$TrafficBusy = $false,
        [bool]$Hold = $false,
        [string]$PinnedNode = '',
        [string]$DecisionId = ''
    )
    if ($null -eq $Policy) { $Policy = New-SelectorPolicy }
    if ([string]::IsNullOrWhiteSpace($DecisionId)) { $DecisionId = New-DecisionId -Now $Now }

    $out = [pscustomobject]@{
        DecisionId            = [string]$DecisionId
        Action                = 'keep'
        SwitchTo              = $null
        Reason                = 'keep'
        ReasonCode            = 'NO_CANDIDATE'
        Delta                 = 0.0
        Ratio                 = 0.0
        RequiredDelta         = 0.0
        StickyApplied         = 0.0
        BestNode              = $null
        BestScore             = $null
        BestConfidence        = $null
        BestMbps              = $null
        CurrentScore          = $null
        CurrentMbps           = $null
        ChallengerStreak      = 0
        Evidence              = ''
        Blocked               = ''
        BlockedGate           = ''
        GateResults           = @()
        Challengers           = @{}
        ScoringVersion        = [string]$Policy.ScoringVersion
        DecisionPolicyVersion = [string]$Policy.DecisionPolicyVersion
        EvidencePolicyVersion = [string]$Policy.EvidencePolicyVersion
        At                    = $Now
    }

    # v2.6.13（R1）：默认返回"未推进"的挑战者状态（= 传入拷贝）。只有真正评估候选并走到
    # streak 累计才会覆盖为推进后的新状态。这样被 hold/pin/pool/confidence/speed 等外部门
    # 挡下时，调用方无条件赋值 `$challengers = $dec.Challengers` 也不会丢状态。
    if ($null -ne $Challengers) {
        foreach ($ck in @($Challengers.Keys)) { $out.Challengers[[string]$ck] = [int]$Challengers[$ck] }
    }

    $gates = @()

    # ---- 1. 外部条件：这些门不判优劣，只判"现在能不能判" ----
    $gates += New-GateResult 'hold' 'HELD_BY_HOLD' (-not $Hold) $(if ($Hold) { '保持中' } else { '' })
    if ($Hold) { return (Complete-Decision -Out $out -Gates $gates -Reason 'hold' -ReasonCode 'HELD_BY_HOLD') }

    $gates += New-GateResult 'test_running' 'TEST_IN_PROGRESS' (-not $TestRunning) $(if ($TestRunning) { '测速占用中' } else { '' })
    if ($TestRunning) { return (Complete-Decision -Out $out -Gates $gates -Reason 'test_running' -ReasonCode 'TEST_IN_PROGRESS') }

    $gates += New-GateResult 'traffic_busy' 'TRAFFIC_BUSY' (-not $TrafficBusy) $(if ($TrafficBusy) { '有真实流量' } else { '' })
    if ($TrafficBusy) { return (Complete-Decision -Out $out -Gates $gates -Reason 'traffic_busy' -ReasonCode 'TRAFFIC_BUSY') }

    $pinBlocks = (-not [string]::IsNullOrWhiteSpace($PinnedNode)) -and ($PinnedNode -ne $CurrentNode)
    $gates += New-GateResult 'pin' 'PINNED' (-not $pinBlocks) $(if ($pinBlocks) { '已锁定 ' + $PinnedNode } else { '' })
    if ($pinBlocks) { return (Complete-Decision -Out $out -Gates $gates -Reason 'pin_enforced' -ReasonCode 'PINNED') }

    # ---- 2. 候选池 ----
    $pool = @()
    foreach ($c in @($Candidates)) {
        if ($null -eq $c) { continue }
        if ([string]$c.Node -eq $CurrentNode) { continue }
        if (-not [bool]$c.HasData) { continue }
        $pool += $c
    }
    $gates += New-GateResult 'pool' 'NO_CANDIDATE' ($pool.Count -gt 0) ('candidates=' + $pool.Count)
    if ($pool.Count -eq 0) { return (Complete-Decision -Out $out -Gates $gates -Reason 'no_candidate' -ReasonCode 'NO_CANDIDATE') }

    # ---- 3. 证据量：置信度不够的候选不参与竞争（不是"扣分"，是不让噪声赢） ----
    $minConf = [double]$Policy.MinConfidence
    $confident = @()
    $lowConf = 0
    foreach ($c in $pool) {
        $cf = 0.0
        if ($null -ne $c.PSObject.Properties['Confidence']) { $cf = [double]$c.Confidence }
        if ($cf -ge $minConf) { $confident += $c } else { $lowConf++ }
    }
    $gates += New-GateResult 'candidate_confidence' 'CONFIDENCE_BLOCKED' ($confident.Count -gt 0) ('enough=' + $confident.Count + ' low=' + $lowConf + ' min=' + $minConf)
    if ($confident.Count -eq 0) { return (Complete-Decision -Out $out -Gates $gates -Reason 'confidence_blocked' -ReasonCode 'CONFIDENCE_BLOCKED') }

    $best = $confident[0]
    foreach ($c in $confident) { if ([double]$c.Score -gt [double]$best.Score) { $best = $c } }

    # ---- 4. 准入：Mbps 绝对阈值（MinQualityScore 已退场） ----
    $minSpeed = [double]$Policy.MinSpeedMbps
    $bestMbps = $null
    if ($null -ne $best.PSObject.Properties['Mbps'] -and $null -ne $best.Mbps) { $bestMbps = [double]$best.Mbps }
    # v2.6.11（P0）：三态。未知速度不再放行 —— 没有吞吐证据的候选不允许获得切换资格。
    # 已测且达标 / 已测不达标 / 未知，只有前两者之一能过；"未知"一律 block，由全量回测补证据。
    $speedPass = $false
    $speedDetail = 'mbps=unknown'
    if ($null -ne $bestMbps) {
        $speedPass = [bool](Test-NodeSwitchEligible -Stage 'history' -SpeedMbps $bestMbps -FloorMbps $minSpeed -Now $Now).Eligible
        $speedDetail = ('mbps=' + $bestMbps + ' min=' + $minSpeed)
    }
    $gates += New-GateResult 'candidate_speed' 'NO_QUALIFIED_CANDIDATE' $speedPass $speedDetail
    if (-not $speedPass) { return (Complete-Decision -Out $out -Gates $gates -Reason 'no_qualified_candidate' -ReasonCode 'NO_QUALIFIED_CANDIDATE') }

    $curScore = [double]$Policy.UnknownCurrentScore
    $curHasData = $false
    if ($null -ne $CurrentQuality -and [bool]$CurrentQuality.HasData) {
        $curScore = [double]$CurrentQuality.Score
        $curHasData = $true
    }
    $curMbps = $null
    if ($null -ne $CurrentQuality -and $null -ne $CurrentQuality.PSObject.Properties['Mbps'] -and $null -ne $CurrentQuality.Mbps) {
        $curMbps = [double]$CurrentQuality.Mbps
    }

    # sticky 只在阈值里扣一次，delta 里不再重复扣
    $sticky = [double]$Policy.StickyBonus
    $delta = [double]$best.Score - $curScore
    $required = [double]$Policy.MinImproveScore
    $ratioGate = [double]$Policy.MinImproveRatio * $curScore
    if ($ratioGate -gt $required) { $required = $ratioGate }
    $threshold = $required - $sticky
    if ($threshold -lt 0) { $threshold = 0 }
    $ratio = 0.0
    if ($curScore -gt 0) { $ratio = $delta / $curScore }

    $out.BestNode = [string]$best.Node
    $out.BestScore = [double]$best.Score
    $out.BestConfidence = $(if ($null -ne $best.PSObject.Properties['Confidence']) { [double]$best.Confidence } else { $null })
    $out.BestMbps = $bestMbps
    $out.CurrentScore = [Math]::Round($curScore, 2)
    $out.CurrentMbps = $curMbps
    $out.Delta = [Math]::Round($delta, 2)
    $out.Ratio = [Math]::Round($ratio, 3)
    $out.RequiredDelta = [Math]::Round($required, 2)
    $out.StickyApplied = [Math]::Round($sticky, 2)

    # challenger streak 先累计：它必须能穿过 cooldown / rate 这类"暂时性"阻挡。
    # v2.6.13（R1）：纯函数化 —— 不再就地修改传入的 $Challengers，而是在 $out.Challengers 的
    # 副本上推进，结果经返回值交给调用方显式保存。锁内复核、重算、单测都不再污染外部状态。
    $nextChallengers = @{}
    foreach ($k in @($out.Challengers.Keys)) { $nextChallengers[[string]$k] = [int]$out.Challengers[$k] }
    foreach ($k in @($nextChallengers.Keys)) { if ($k -ne [string]$best.Node) { $nextChallengers[$k] = 0 } }
    $streak = 0
    if ($nextChallengers.ContainsKey([string]$best.Node)) { $streak = [int]$nextChallengers[[string]$best.Node] }
    $streak++
    $nextChallengers[[string]$best.Node] = $streak
    $out.Challengers = $nextChallengers
    $out.ChallengerStreak = $streak

    $rate = Test-SwitchRateOk -SwitchHistory $SwitchHistory -Now $Now -MaxPerHour ([int]$Policy.MaxPerHour)
    $out.Evidence = ('cur=' + $out.CurrentScore + '/' + $(if ($null -ne $curMbps) { $curMbps } else { '--' }) + 'Mbps' +
                     ' best=' + $out.BestNode + ':' + $out.BestScore + '/' + $(if ($null -ne $bestMbps) { $bestMbps } else { '--' }) + 'Mbps' +
                     ' conf=' + $(if ($null -ne $out.BestConfidence) { $out.BestConfidence } else { '--' }) +
                     ' delta=' + $out.Delta + ' need=' + $threshold + ' ratio=' + $out.Ratio +
                     ' streak=' + $streak + '/' + [int]$Policy.ConfirmCycles)

    # ---- 5. 应急通道：当前节点已经不能用时，不等确认周期 ----
    $emergency = $false
    if ($null -ne $CurrentQuality) {
        if ([bool]$CurrentQuality.Degraded -or [double]$CurrentQuality.Score -lt [double]$Policy.EmergencyScoreFloor) { $emergency = $true }
    }
    if ($null -ne $CurrentQuality -and -not $curHasData) { $emergency = $true }

    if ($emergency) {
        # v2.6.13（R2）：应急通道实际门槛是 EmergencyMinGain，而非常规的 RequiredDelta。
        # 同步更新字段，否则 decision 事件里 RequiredDelta 显示常规阈值，日志对账会误读。
        $out.RequiredDelta = [Math]::Round([double]$Policy.EmergencyMinGain, 2)
        $gainPass = ($delta -ge [double]$Policy.EmergencyMinGain)
        $gates += New-GateResult 'emergency_gain' 'EMERGENCY_NO_GAIN' $gainPass ('delta=' + $out.Delta + ' min=' + $Policy.EmergencyMinGain)
        if (-not $gainPass) { return (Complete-Decision -Out $out -Gates $gates -Reason 'emergency_no_gain' -ReasonCode 'EMERGENCY_NO_GAIN') }

        $sinceLast = 999999.0
        if ($LastSwitchAt -ne [datetime]::MinValue) { $sinceLast = ($Now - [datetime]$LastSwitchAt).TotalSeconds }
        $coolPass = ($sinceLast -ge [double]$Policy.EmergencyCooldownSec)
        $gates += New-GateResult 'emergency_cooldown' 'EMERGENCY_COOLDOWN' $coolPass ('since=' + [Math]::Round($sinceLast, 1) + 's min=' + $Policy.EmergencyCooldownSec)
        if (-not $coolPass) { return (Complete-Decision -Out $out -Gates $gates -Reason 'emergency_cooldown' -ReasonCode 'EMERGENCY_COOLDOWN') }

        $gates += New-GateResult 'rate' 'RATE_LIMITED' ([bool]$rate.Ok) ('count=' + $rate.Count + ' max=' + $rate.Max)
        if (-not $rate.Ok) { return (Complete-Decision -Out $out -Gates $gates -Reason 'rate_limited' -ReasonCode 'RATE_LIMITED') }

        $gates += New-GateResult 'emergency' 'EMERGENCY_SWITCH' $true ''
        $out.Action = 'emergency'
        $out.SwitchTo = [string]$best.Node
        return (Complete-Decision -Out $out -Gates $gates -Reason 'current_degraded' -ReasonCode 'EMERGENCY_SWITCH')
    }

    # ---- 6. 常规通道：先判差距，再判比率，再判冷却与限频，最后判确认周期 ----
    $deltaPass = ($delta -ge $threshold)
    $gates += New-GateResult 'delta' 'DELTA_BELOW_THRESHOLD' $deltaPass ('delta=' + $out.Delta + ' need=' + $out.RequiredDelta + '-' + $sticky + '=' + $threshold)
    if (-not $deltaPass) { return (Complete-Decision -Out $out -Gates $gates -Reason 'within_tolerance' -ReasonCode 'DELTA_BELOW_THRESHOLD') }

    # v2.6.13（R4）：curScore 来自占位（UnknownCurrentScore，当前节点从未测过）时，
    # "相对提升比例"没有物理意义 —— 用一个拍脑袋的 50 分做分母去卡 ratio 门会误判。
    # 此时跳过 ratio 门，只保留 delta 绝对门把关（并在门结果里如实记录跳过原因）。
    $ratioPass = $true
    if ($curHasData) {
        $ratioPass = ($ratio -ge [double]$Policy.MinImproveRatio)
        $gates += New-GateResult 'ratio' 'RATIO_BELOW_THRESHOLD' $ratioPass ('ratio=' + $out.Ratio + ' min=' + $Policy.MinImproveRatio)
    } else {
        $gates += New-GateResult 'ratio' 'RATIO_SKIPPED_UNKNOWN_CUR' $true ('cur_score_unknown, skipped')
    }
    if (-not $ratioPass) { return (Complete-Decision -Out $out -Gates $gates -Reason 'within_ratio' -ReasonCode 'RATIO_BELOW_THRESHOLD') }

    if ($LastSwitchAt -ne [datetime]::MinValue) {
        $mins = ($Now - [datetime]$LastSwitchAt).TotalMinutes
        $coolPass = ($mins -ge [double]$Policy.CooldownMin)
        $gates += New-GateResult 'cooldown' 'COOLDOWN_ACTIVE' $coolPass ('since=' + [Math]::Round($mins, 1) + 'min min=' + $Policy.CooldownMin)
        if (-not $coolPass) { return (Complete-Decision -Out $out -Gates $gates -Reason 'cooldown' -ReasonCode 'COOLDOWN_ACTIVE') }
    }

    $gates += New-GateResult 'rate' 'RATE_LIMITED' ([bool]$rate.Ok) ('count=' + $rate.Count + ' max=' + $rate.Max)
    if (-not $rate.Ok) { return (Complete-Decision -Out $out -Gates $gates -Reason 'rate_limited' -ReasonCode 'RATE_LIMITED') }

    $confirmPass = ($streak -ge [int]$Policy.ConfirmCycles)
    $gates += New-GateResult 'confirm' 'AWAITING_CONFIRMATION' $confirmPass ('streak=' + $streak + ' need=' + [int]$Policy.ConfirmCycles)
    if (-not $confirmPass) { return (Complete-Decision -Out $out -Gates $gates -Reason 'await_confirm' -ReasonCode 'AWAITING_CONFIRMATION') }

    $gates += New-GateResult 'approve' 'SWITCH_APPROVED' $true ''
    $out.Action = 'switch'
    $out.SwitchTo = [string]$best.Node
    return (Complete-Decision -Out $out -Gates $gates -Reason 'score_improve' -ReasonCode 'SWITCH_APPROVED')
}

# ---------- cost / traffic planning ----------

function Get-TrafficEstimate {
    param([int]$NodeCount, [long]$PerNodeCapBytes, [int]$MeasureSec = 3, [int]$Samples = 2, [int]$SettleSec = 2)
    if ($NodeCount -lt 0) { $NodeCount = 0 }
    $bytes = [long]$NodeCount * [long]$PerNodeCapBytes
    $secPerNode = $SettleSec + ($MeasureSec * $Samples) + 1
    $seconds = $NodeCount * $secPerNode
    return [pscustomobject]@{
        Nodes = $NodeCount
        Bytes = $bytes
        MB = [Math]::Round([double]$bytes / 1048576.0, 1)
        Seconds = $seconds
        Text = ('{0} 个节点 / 预计最多 {1} MB / 约 {2} 分钟' -f $NodeCount, [Math]::Round([double]$bytes / 1048576.0, 1), [Math]::Round($seconds / 60.0, 1))
    }
}

# ---------------------------------------------------------------- 三探判定（契约 §4.3）

function Get-ProbeVerdict {
    <#
        三次探测 -> PASS / FAIL / INCONCLUSIVE。
        INCONCLUSIVE 绝不当 FAIL：探测源故障导致回滚是最典型的误伤。
        连续两轮 FAIL 才启动回滚由调用方负责（这里只判单轮）。
    #>
    param([string[]]$Results)
    $r = @($Results | ForEach-Object { ([string]$_).ToUpperInvariant() })
    $pass = @($r | Where-Object { $_ -eq 'PASS' }).Count
    $fail = @($r | Where-Object { $_ -eq 'FAIL' }).Count
    if ($pass -ge 2) { return 'PASS' }
    if ($fail -ge 2) { return 'FAIL' }
    return 'INCONCLUSIVE'
}

function Test-SuspectTimeout {
    <#
        Suspect 硬超时（默认 90s）：全 UNAVAILABLE 会永远 INCONCLUSIVE，
        超时必须转 Completed + UNKNOWN_OUTCOME + PENDING，不允许无限等待。
    #>
    param([double]$SinceMonoMs, [double]$NowMonoMs = -1, [double]$TimeoutSec = 90)
    if ($NowMonoMs -lt 0) { $NowMonoMs = (Get-MonoMs) }
    if ($SinceMonoMs -le 0) { return $false }
    return (($NowMonoMs - $SinceMonoMs) / 1000.0 -ge $TimeoutSec)
}

function Get-ExitTarget {
    <#
        顺着 now 链解析"真正被写的那个组"。
        $GroupInfo: hashtable  name -> @{ Type; Nodes; Now }
        例：吹雪云(Selector).now = 自动选择 → 返回 自动选择；
            吹雪云.now = 🇰🇷韩国•移联01（叶子节点）→ 返回 吹雪云。
        只往"真正的代理组"里钻：叶子节点的名字即使出现在映射里也不当成组。
    #>
    param($GroupInfo, [string]$Name)
    $groupTypes = @('Selector', 'URLTest', 'Fallback', 'LoadBalance', 'Relay')
    if ([string]::IsNullOrWhiteSpace($Name)) { return '' }
    if ($null -eq $GroupInfo) { return '' }
    if (-not $GroupInfo.ContainsKey($Name)) { return '' }

    $start = $GroupInfo[$Name]
    $startType = ''
    if ($start -is [System.Collections.IDictionary]) { if ($start.Contains('Type')) { $startType = [string]$start['Type'] } }
    elseif ($null -ne $start.PSObject.Properties['Type']) { $startType = [string]$start.Type }
    if ($groupTypes -notcontains $startType) { return '' }

    $cur = $Name
    for ($hop = 0; $hop -lt 8; $hop++) {
        $info = $GroupInfo[$cur]
        if ($null -eq $info) { break }
        $now = ''
        if ($info -is [System.Collections.IDictionary]) {
            if ($info.Contains('Now')) { $now = [string]$info['Now'] }
        } elseif ($null -ne $info.PSObject.Properties['Now']) {
            $now = [string]$info.Now
        }
        if ([string]::IsNullOrWhiteSpace($now)) { break }
        if (-not $GroupInfo.ContainsKey($now)) { break }
        if ($now -eq $cur) { break }
        $next = $GroupInfo[$now]
        $nextType = ''
        if ($next -is [System.Collections.IDictionary]) { if ($next.Contains('Type')) { $nextType = [string]$next['Type'] } }
        elseif ($null -ne $next.PSObject.Properties['Type']) { $nextType = [string]$next.Type }
        if ($groupTypes -notcontains $nextType) { break }
        $cur = $now
    }
    return $cur
}
function Select-ExitGroupFromRules {
    <#
        从 /rules 里挑出"实际承载流量"的代理组：被引用次数最多的那个组。
        平票时优先 MATCH/Final 指向的组。返回 @{ Group; Hits }。
    #>
    param($Rules)
    $hits = @{}
    $matchPick = ''
    foreach ($ru in @($Rules)) {
        if ($null -eq $ru) { continue }
        $type = ''
        if ($null -ne $ru.PSObject.Properties['type']) { $type = [string]$ru.type }
        $proxy = ''
        if ($null -ne $ru.PSObject.Properties['proxy']) { $proxy = [string]$ru.proxy }
        if ([string]::IsNullOrWhiteSpace($proxy)) { continue }
        if ($proxy -in @('DIRECT', 'REJECT', 'PASS', 'COMPATIBLE')) { continue }
        if ($type -eq 'Match' -or $type -eq 'MATCH' -or $type -eq 'Final') { $matchPick = $proxy }
        if ($hits.ContainsKey($proxy)) { $hits[$proxy] = [int]$hits[$proxy] + 1 } else { $hits[$proxy] = 1 }
    }
    $best = ''
    $bestCount = 0
    foreach ($k in $hits.Keys) {
        if ([int]$hits[$k] -gt $bestCount) { $bestCount = [int]$hits[$k]; $best = [string]$k }
    }
    if (-not [string]::IsNullOrWhiteSpace($matchPick) -and $hits.ContainsKey($matchPick)) {
        if ([int]$hits[$matchPick] -ge $bestCount) { $best = $matchPick; $bestCount = [int]$hits[$matchPick] }
    }
    return [pscustomobject]@{ Group = $best; Hits = $bestCount }
}

function Get-UsageVerdict {
    <#
    .SYNOPSIS
    用 60 秒窗口判断"有没有人在用网"和"是不是拉不动"（纯函数）。
    为什么不看瞬时速度：网页是"前两秒猛、加载完就静"，单窗口一定会误判。
      Active = 60 秒累计 >= BusyBytes60（默认 2 MB，实测空闲约 0.15 MB/分钟）
      Slow   = Active 且 60 秒平均 < SlowFloorMbps 且 近 15 秒仍在拉（>= RecentBytes15）
               后一条把"加载完就静"排除掉：静下来了不是慢，是没人用了。
    #>
    [CmdletBinding()]
    param(
        [double]$Bytes60 = 0,
        [double]$AvgMbps60 = 0,
        [double]$Bytes15 = 0,
        [double]$BusyBytes60 = 2097152,
        [double]$RecentBytes15 = 419430,
        [double]$SlowFloorMbps = 0.5
    )
    $active = ($Bytes60 -ge $BusyBytes60)
    $slow = ($active -and $AvgMbps60 -lt $SlowFloorMbps -and $Bytes15 -ge $RecentBytes15)
    return [pscustomobject]@{
        Active = $active
        Slow = $slow
        AvgMbps = [Math]::Round($AvgMbps60, 2)
        MB60 = [Math]::Round($Bytes60 / 1MB, 2)
        KB15 = [Math]::Round($Bytes15 / 1KB, 0)
    }
}

# ---------------------------------------------------------------- 档案评估（v2.6.11）

# ---------- 标签筛选（v2.6.13 多方案） ----------

function ConvertTo-TagArray {
    <# 把 string（逗号/中文逗号/分号/空白分隔）、数组、null 统一成去空白的 string[]。 #>
    param($Value)
    if ($null -eq $Value) { return @() }
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($item in @($Value)) {
        if ($null -eq $item) { continue }
        foreach ($part in ([string]$item -split '[\s,，;；]+')) {
            $t = $part.Trim()
            if ($t) { [void]$list.Add($t) }
        }
    }
    return @($list)
}

function Get-ObjField {
    <# 同时兼容 PSCustomObject（config JSON 反序列化）与 IDictionary（Arbiter/hashtable）的字段读取。 #>
    param($Obj, [string]$Name)
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [System.Collections.IDictionary]) {
        if ($Obj.Contains($Name)) { return $Obj[$Name] }
        return $null
    }
    try { return $Obj.$Name } catch { return $null }
}

function Test-NodeTagAllowed {
    <#
        标签准入（与 Core.Test-TagFilter 同语义；Selector 不反向依赖 Core，避免模块加载顺序问题）：
          Exclude 命中即拒（优先级最高）；Include 非空时需命中任一（OR）；Include 为空=不限制。
    #>
    param($NodeTags, [string[]]$IncludeTags = @(), [string[]]$ExcludeTags = @())
    $tags = ConvertTo-TagArray $NodeTags
    $ex = ConvertTo-TagArray $ExcludeTags
    foreach ($t in $ex) {
        if ($tags -contains $t) { return [pscustomobject]@{ Ok = $false; Reason = "exclude_tag:$t" } }
    }
    $inc = ConvertTo-TagArray $IncludeTags
    if ($inc.Count -gt 0) {
        $hit = $false
        foreach ($t in $inc) { if ($tags -contains $t) { $hit = $true; break } }
        if (-not $hit) { return [pscustomobject]@{ Ok = $false; Reason = 'only_tags_no_match' } }
    }
    return [pscustomobject]@{ Ok = $true; Reason = 'tag_ok' }
}

function Get-TagProfileField {
    <#
        读取单个方案的包含/排除字段。兼容两种键名：
          - 规范名 IncludeTags/ExcludeTags（Core.psm1 / Config.psm1 / UI 持久化实际使用）；
          - 别名 Include/Exclude（早期文档示例曾用此名，用户手改 JSON 时可能照抄）。
        两者都没有 -> 返回 @()（不过滤，fail-open），避免静默失效。
    #>
    param($Profile, [string]$Canonical, [string]$Alias)
    $v = Get-ObjField $Profile $Canonical
    if ($null -eq $v) { $v = Get-ObjField $Profile $Alias }
    return $v
}

function Resolve-ActiveTagProfile {
    <#
        从 TagProfiles 配置解析当前激活方案。
        - Active 明确且能匹配到方案 -> 用该方案（Found=true）。
        - Active 为空 -> 回退第一个方案（Found=true，保持旧行为：默认"全部"在首位）。
        - Active 非空但匹配不到（如手改 JSON / 残留指向已删方案）-> 返回空方案
          （Found=false，等价不过滤），而非静默落到第一个方案，避免意外启用非预期过滤。
        - 一个方案都没有 -> 空方案（等价不过滤）。
        返回 Name / IncludeTags / ExcludeTags / Found。
    #>
    param($TagProfiles)
    $empty = [pscustomobject]@{ Name = ''; IncludeTags = @(); ExcludeTags = @(); Found = $false }
    if ($null -eq $TagProfiles) { return $empty }
    $rawProfiles = Get-ObjField $TagProfiles 'Profiles'
    $profiles = @()
    if ($null -ne $rawProfiles) { $profiles = @($rawProfiles) }
    if ($profiles.Count -eq 0) { return $empty }
    $active = [string](Get-ObjField $TagProfiles 'Active')
    $pick = $null
    if ([string]::IsNullOrWhiteSpace($active)) {
        # 未指定激活方案：默认第一个（新配置首个即内置"全部"，行为=不过滤）。
        $pick = $profiles[0]
    } else {
        foreach ($p in $profiles) {
            if ($null -ne $p -and [string](Get-ObjField $p 'Name') -eq $active) { $pick = $p; break }
        }
        if ($null -eq $pick) {
            # 明确指定了 Active 但匹配不到：fail-open，返回空方案而非猜测回退。
            return $empty
        }
    }
    if ($null -eq $pick) { return $empty }
    return [pscustomobject]@{
        Name        = [string](Get-ObjField $pick 'Name')
        IncludeTags = ConvertTo-TagArray (Get-TagProfileField $pick 'IncludeTags' 'Include')
        ExcludeTags = ConvertTo-TagArray (Get-TagProfileField $pick 'ExcludeTags' 'Exclude')
        Found       = $true
    }
}

function Get-ArchivePool {
    <#
        构建"可以参选"的候选池（纯函数，无 I/O、无测量）。
        五道过滤，任何一道不过就不进池：
          1) 有延迟数据，且通过 Test-NodeEligible（锁定 / 连击失败 / 延迟超限 / 已测速度低于门槛）
          2) 速度证据新鲜：Speed>0、LastSpeedAt 在 MaxAgeHours 内 —— 未知速度不放行（P0）
          3) 不在 Banned / Banned2 的拉黑窗口内（切后判死的、刚含泪离开的）
          4) 当前节点不参与（它自己的分由调用方单独算）
          5) 标签方案：Exclude 优先、Include OR；默认空=不过滤（v2.6.13，仅自动优选候选）
        返回按分数降序排列的质量对象数组。
    #>
    param(
        [string]$CurrentNode,
        [hashtable]$Stats,
        $Policy,
        [double]$MinSpeedMbps = 8.0,
        [double]$MaxAgeHours = 6.0,
        $Banned = @{},
        $Banned2 = @{},
        [double]$BanMinutes = 30.0,
        $Now = (Get-Date),
        $NodeTags = $null,
        [string[]]$IncludeTags = @(),
        [string[]]$ExcludeTags = @(),
        [hashtable]$TagReasons = $null
    )
    $out = @()
    if ($null -eq $Stats) { return $out }
    if ($null -eq $Policy) { $Policy = New-SelectorPolicy }
    $maxAge = [Math]::Abs([double]$MaxAgeHours)
    if ($maxAge -le 0) { $maxAge = 6.0 }
    $freshLimit = $Now.AddHours(-1.0 * $maxAge)
    foreach ($k in @($Stats.Keys)) {
        $n2 = [string]$k
        if ([string]::IsNullOrWhiteSpace($n2)) { continue }
        if ($n2 -eq [string]$CurrentNode) { continue }
        $s = $Stats[$k]
        if ($null -eq $s) { continue }
        if ([int]$s.DelaySamples -le 0) { continue }
        if ($null -eq $s.Speed -or [double]$s.Speed -le 0) { continue }
        if (-not (Test-NodeSwitchEligible -Stage 'history' -SpeedMbps $s.Speed -FloorMbps ([double]$MinSpeedMbps) -Now $Now).Eligible) { continue }
        if ($null -eq $s.LastSpeedAt) { continue }
        $ageOk = $true
        try { if ([datetime]$s.LastSpeedAt -lt $freshLimit) { $ageOk = $false } } catch { $ageOk = $false }
        if (-not $ageOk) { continue }
        $excluded = $false
        foreach ($map in @($Banned, $Banned2)) {
            if ($null -eq $map -or -not $map.ContainsKey($n2)) { continue }
            $bAt = [datetime]::MinValue
            if ($map[$n2] -is [datetime]) { $bAt = [datetime]$map[$n2] }
            else { [void][datetime]::TryParse([string]$map[$n2], [ref]$bAt) }
            if ($bAt -ne [datetime]::MinValue -and ($Now - $bAt).TotalMinutes -lt [double]$BanMinutes) { $excluded = $true; break }
        }
        if ($excluded) { continue }
        $e = Test-NodeEligible -Node $n2 -Stat $s -Policy $Policy -Now $Now
        if (-not $e.Eligible) { continue }
        # v2.6.13 标签方案过滤：只决定"能切到谁"。当前节点已在上方跳过；
        # 切后恢复原节点走 Invoke-MeasureRestore，不经过本池，故不受标签限制。
        $nodeTagList = $null
        if ($null -ne $NodeTags) {
            if ($NodeTags -is [System.Collections.IDictionary]) {
                if ($NodeTags.Contains($n2)) { $nodeTagList = $NodeTags[$n2] }
            } else {
                $tagProp = $NodeTags.PSObject.Properties[$n2]
                if ($null -ne $tagProp) { $nodeTagList = $tagProp.Value }
            }
        }
        $tagVerdict = Test-NodeTagAllowed -NodeTags $nodeTagList -IncludeTags $IncludeTags -ExcludeTags $ExcludeTags
        if (-not $tagVerdict.Ok) {
            if ($null -ne $TagReasons) { $TagReasons[$n2] = $tagVerdict.Reason }
            continue
        }
        $q = Get-NodeQuality -Node $n2 -Stat $s -Policy $Policy -Now $Now
        if (-not [bool]$q.HasData) { continue }
        $out += $q
    }
    return @($out | Sort-Object -Property @{ Expression = { [double]$_.Score }; Descending = $true })
}

function Get-PostSwitchVerdict {
    <#
        切后验收的纯状态机（v2.6.11）。输入时间与吞吐，输出状态与新的累加值。
          过期   AgeSec >= TimeoutSec      -> 'expired'（人没在用网时不可能有结论，不判死）
          空闲   非 Active                 -> 'waiting'（不累计、也不清零）
          达标   连续 LockSec 秒 >= Floor  -> 'good'（锁定，不再动它）
          不合格 连续 FailSec 秒 <  Floor  -> 'bad'（拉黑换人）
        一短一长：好要 15 秒确认，坏要 30 秒确认 —— 短的容易骗过去，长的不容易冤枉。
    #>
    param(
        [double]$AgeSec = 999.0,
        [bool]$UserActive = $false,
        [double]$Throughput = 0.0,
        [double]$GoodSec = 0.0,
        [double]$BadSec = 0.0,
        [double]$FloorMbps = 0.5,
        [double]$LockSec = 15.0,
        [double]$FailSec = 30.0,
        [double]$TimeoutSec = 180.0,
        [double]$SampleSec = 5.0
    )
    if ($AgeSec -ge $TimeoutSec) { return [pscustomobject]@{ State = 'expired'; GoodSec = 0.0; BadSec = 0.0; Note = 'timeout' } }
    if (-not $UserActive) { return [pscustomobject]@{ State = 'waiting'; GoodSec = [double]$GoodSec; BadSec = [double]$BadSec; Note = 'idle' } }
    if ($Throughput -ge $FloorMbps) {
        $GoodSec = [double]$GoodSec + [double]$SampleSec
        $BadSec = 0.0
        if ($GoodSec -ge $LockSec) { return [pscustomobject]@{ State = 'good'; GoodSec = $GoodSec; BadSec = 0.0; Note = 'locked' } }
    } else {
        $BadSec = [double]$BadSec + [double]$SampleSec
        $GoodSec = 0.0
        if ($BadSec -ge $FailSec) { return [pscustomobject]@{ State = 'bad'; GoodSec = 0.0; BadSec = $BadSec; Note = 'failed' } }
    }
    return [pscustomobject]@{ State = 'waiting'; GoodSec = $GoodSec; BadSec = $BadSec; Note = 'accumulating' }
}

function Test-ManualHoldActive {
    <# 手动/外部切换后的避让窗口（只由 lastManualAt 决定，自动切换不影响它）。 #>
    param($LastManualAt = $null, $Now = (Get-Date), [double]$PauseMin = 10.0)
    if ($null -eq $LastManualAt) { return $false }
    if ($LastManualAt -is [datetime]) {
        if ([datetime]$LastManualAt -eq [datetime]::MinValue) { return $false }
        return ((($Now - [datetime]$LastManualAt).TotalMinutes) -lt [double]$PauseMin)
    }
    $tm = [datetime]::MinValue
    if (-not [datetime]::TryParse([string]$LastManualAt, [ref]$tm)) { return $false }
    if ($tm -eq [datetime]::MinValue) { return $false }
    return ((($Now - $tm).TotalMinutes) -lt [double]$PauseMin)
}

function Test-ManualSlowNotice {
    <#
        手动换节点后的"慢"提示（v2.6.11）：只提示，不写代理组、不拉黑、不换人。
        条件：避让已满 AfterMin 分钟、当前确实在用网、60 秒均值 < MinMbps、本轮手动切换还没提示过。
    #>
    param(
        [double]$HoldElapsedMin = 0.0,
        [bool]$UserActive = $false,
        [double]$AvgMbps60 = 0.0,
        [double]$MinMbps = 8.0,
        [bool]$AlreadyNotified = $false,
        [double]$AfterMin = 15.0
    )
    if ($AlreadyNotified) { return [pscustomobject]@{ Notify = $false; Reason = 'already_notified' } }
    if ($HoldElapsedMin -lt $AfterMin) { return [pscustomobject]@{ Notify = $false; Reason = 'too_early' } }
    if (-not $UserActive) { return [pscustomobject]@{ Notify = $false; Reason = 'idle' } }
    if ($AvgMbps60 -ge $MinMbps) { return [pscustomobject]@{ Notify = $false; Reason = 'fast_enough' } }
    return [pscustomobject]@{ Notify = $true; Reason = 'manual_slow' }
}
function Test-MeasureRestoreAllowed {
    <#
        测速恢复的所有权判定（v2.6.12 阶段 A 修正）。纯函数，只做判断，不动状态。
        背景：测速会临时把出口切到目标节点，结束时必须切回来。但如果这期间用户自己换了节点
        （Clash 面板、本程序手动按钮、守护接手），"切回原节点"就等于覆盖用户的选择 ——
        这与本项目"手动优先"的根原则冲突。所以恢复前必须确认：当前这次临时切换还属于我。
        判定全过才允许恢复；任何一条不成立，就放弃恢复并把当前选择留给用户。
    #>
    param(
        [string]$Token = '',
        [string]$OwnerNow = '',
        [bool]$GuardOwns = $false,
        [string]$CurrentNode = '',
        [string]$LastParked = '',
        [bool]$Aborted = $false
    )
    if ($Aborted) { return [pscustomobject]@{ Allowed = $false; Reason = 'aborted_by_change' } }
    if ($GuardOwns) { return [pscustomobject]@{ Allowed = $false; Reason = 'guard_owns' } }
    if ([string]::IsNullOrWhiteSpace($Token)) { return [pscustomobject]@{ Allowed = $false; Reason = 'no_token' } }
    if ([string]$OwnerNow -ne [string]$Token) { return [pscustomobject]@{ Allowed = $false; Reason = 'owner_changed' } }
    if ([string]::IsNullOrWhiteSpace($LastParked)) { return [pscustomobject]@{ Allowed = $false; Reason = 'unknown_state' } }
    if ([string]::IsNullOrWhiteSpace($CurrentNode)) { return [pscustomobject]@{ Allowed = $false; Reason = 'current_unknown' } }
    if ([string]$CurrentNode -ne [string]$LastParked) { return [pscustomobject]@{ Allowed = $false; Reason = 'node_changed' } }
    return [pscustomobject]@{ Allowed = $true; Reason = 'owned' }
}

function Test-MeasureCleanupAllowed {
    <#
        收尾清理的准入（v2.6.12 阶段 A 最终修正）。纯函数。
        规则：只有"现在登记的 owner 仍是我这一轮"，才允许我清 owner / 清 RetestOriginal。
        owner 已经被别的轮次接管 → 什么都不许动，否则就是替别人擦掉恢复依据。
    #>
    param([string]$Token = '', [string]$OwnerNow = '')
    if ([string]::IsNullOrWhiteSpace($Token)) { return $false }
    return ([string]$OwnerNow -eq [string]$Token)
}

function Test-MeasureRestoreNeeded {
    <#
        是否需要发恢复 PUT。纯函数。
        只有"确实成功 park 过"才需要恢复：
          - observing 模式从不 park（不能因为有 RetestOriginal 就恢复）
          - 测速在第一次 park 之前被取消、或所有候选都 park 失败 → 什么都没改，恢复就是多余的一次写
    #>
    param([bool]$Observing = $false, [bool]$Parked = $false)
    if ($Observing) { return $false }
    return [bool]$Parked
}

function Resolve-MeasureParkStep {
    <#
        解释一次 park 的结果（v2.6.12 阶段 A 最终修正）。纯函数，只看入参，不发起 IO。
        Invoke-SwitchStep 可能返回 Ok=false 但 Applied=true + UnknownOutcome=true（PUT 可能已生效、
        RESULT 没落盘）。这种既不能当"失败"继续下一个节点，也不能当"成功"直接测：
        必须回读当前节点，能确认到达目标节点才按"已 park"处理，否则保留恢复依据并告警。
        Reason: applied / unknown_confirmed / unknown_diverged / unknown_no_readback /
                failed:<step reason> / no_step
    #>
    param($Step = $null, [string]$TargetNode = '', [string]$ReadbackNode = '')
    if ($null -eq $Step) { return [pscustomobject]@{ Parked = $false; Unknown = $false; Reason = 'no_step' } }
    if ([bool]$Step.Ok -and [bool]$Step.Applied) { return [pscustomobject]@{ Parked = $true; Unknown = $false; Reason = 'applied' } }
    $unknown = ([bool]$Step.UnknownOutcome) -or ([bool]$Step.Applied -and -not [bool]$Step.Ok)
    if ($unknown) {
        if ([string]::IsNullOrWhiteSpace($ReadbackNode)) {
            return [pscustomobject]@{ Parked = $false; Unknown = $true; Reason = 'unknown_no_readback' }
        }
        if ([string]$ReadbackNode -eq [string]$TargetNode) {
            return [pscustomobject]@{ Parked = $true; Unknown = $true; Reason = 'unknown_confirmed' }
        }
        return [pscustomobject]@{ Parked = $false; Unknown = $true; Reason = 'unknown_diverged' }
    }
    return [pscustomobject]@{ Parked = $false; Unknown = $false; Reason = ('failed:' + [string]$Step.Reason) }
}

function Select-RollingRetestNodes {
    <#
        滚动测速选点（v2.6.12 / 阶段 A）。纯函数：不读文件、不发请求、不看时间以外的东西。
        解决两件事：
          ① 速度证据只靠"168 小时一次的全量回测"刷新 → 6 小时证据窗之外全是死区；
          ② 全量回测每轮按分数取前 5 → 永远只测那几个高分节点，其余节点永远没证据（自我强化死角）。
        名额规则（MaxNodes=2 时）：
          名额 1「最陈旧」：LastSpeedAt 最早的先测（从未测过速度的排在"有记录"的后面，交给探索名额）
          名额 2「探索」  ：SpeedSamples 最少的先测（一条都没有的优先）；没有探索对象时补"次陈旧"
        只考虑"测了有意义"的节点：已在组内、有延迟数据、未锁定、失败连击未超限、延迟未超上限。
        （这些是"切不过去"的节点，给它们花带宽是纯浪费。）
    #>
    param(
        [string[]]$Nodes,
        [hashtable]$Stats,
        $Policy,
        [string]$CurrentNode = '',
        [int]$MaxNodes = 2,
        $Now = (Get-Date)
    )
    $out = @()
    if ($null -eq $Stats) { return $out }
    if ($null -eq $Policy) { $Policy = New-SelectorPolicy }
    if ($MaxNodes -le 0) { $MaxNodes = 2 }
    $cand = @()
    foreach ($n in @($Nodes)) {
        $name = [string]$n
        if ([string]::IsNullOrWhiteSpace($name)) { continue }
        if ($name -eq [string]$CurrentNode) { continue }
        if (-not $Stats.ContainsKey($name)) {
            # 组里有、档案里没有：从没被测过，按"探索对象"处理（有延迟数据之前，它本来也进不了决策池）
            $cand += [pscustomobject]@{ Node = $name; Stat = $null; LastSpeedAt = $null; SpeedSamples = 0; HasStat = $false }
            continue
        }
        $s = $Stats[$name]
        if ($null -eq $s) { continue }
        if ([int]$s.DelaySamples -le 0) { continue }
        if ($null -ne $s.LockedUntil -and $Now -lt [datetime]$s.LockedUntil) { continue }
        if ([int]$s.FailStreak -ge [int]$Policy.MaxFailStreak) { continue }
        if ([double]$s.Srtt -gt [double]$Policy.MaxDelayMs) { continue }
        $lsa = $null
        if ($null -ne $s.LastSpeedAt) { try { $lsa = [datetime]$s.LastSpeedAt } catch { $lsa = $null } }
        $cand += [pscustomobject]@{ Node = $name; Stat = $s; LastSpeedAt = $lsa; SpeedSamples = [int]$s.SpeedSamples; HasStat = $true }
    }
    if ($cand.Count -eq 0) { return $out }

    # 陈旧序：有速度记录的按时间正序（最早在前），没记录的统一排在后面（稳定性靠名字）
    $staleSorted = @($cand |
        Sort-Object -Property @{ Expression = { if ($null -eq $_.LastSpeedAt) { 1 } else { 0 } } },
                              @{ Expression = { if ($null -eq $_.LastSpeedAt) { [datetime]::MaxValue } else { $_.LastSpeedAt } } },
                              @{ Expression = { [string]$_.Node } })
    # 探索序：样本数少的先测，从没测过的样本数就是 0，天然排最前
    $exploreSorted = @($cand |
        Sort-Object -Property @{ Expression = { [int]$_.SpeedSamples } },
                              @{ Expression = { if ($null -eq $_.LastSpeedAt) { [datetime]::MinValue } else { $_.LastSpeedAt } } },
                              @{ Expression = { [string]$_.Node } })

    # ---- 排队：① 最陈旧 ② 探索（从没测过速度的） ③ 其余按陈旧序补满 ----
    $order = @()
    $reasons = @{}
    if ($staleSorted.Count -gt 0) {
        $order += $staleSorted[0]
        $reasons[[string]$staleSorted[0].Node] = 'stale'
    }
    foreach ($e in $exploreSorted) {
        # "探索"= 一条速度记录都没有（含组里有、档案里没有的新节点）。有记录但很旧的不算探索，走陈旧序。
        if ([int]$e.SpeedSamples -gt 0) { continue }
        if ($reasons.ContainsKey([string]$e.Node)) { continue }
        $order += $e
        $reasons[[string]$e.Node] = 'explore'
        break
    }
    foreach ($s2 in $staleSorted) {
        if ($order.Count -ge $MaxNodes) { break }
        if ($reasons.ContainsKey([string]$s2.Node)) { continue }
        $order += $s2
        $reasons[[string]$s2.Node] = 'stale'
    }
    foreach ($it in @($order | Select-Object -First $MaxNodes)) {
        $age = -1.0
        if ($null -ne $it.LastSpeedAt) { $age = [Math]::Round(($Now - [datetime]$it.LastSpeedAt).TotalHours, 2) }
        $out += [pscustomobject]@{ Node = [string]$it.Node; Reason = [string]$reasons[[string]$it.Node]; AgeHours = $age; SpeedSamples = [int]$it.SpeedSamples }
    }
    return @($out)
}

# ---------- v2.6.12（阶段 B）：切前实测的纯函数 ----------
# 设计约束：只做判定，不读文件、不发请求、不改任何全局状态，便于单测钉死语义。

function Get-PreSwitchBaseline {
    <#
        把"本轮不可变授权基准"封成一个对象，避免三处入口各自拼参数。
        T1 的决策结果只提供目标与基准节点；ownerToken / ManualSeq0 是 T9 唯一允许带入锁内比较的旧值。
        Challengers 一律深拷贝：baseline 是 T1 决策时刻的快照，锁内复核（T9）必须基于该快照重算，
        不受主循环在 T1→T9 之间的后续推进影响（v2.6.13 起 Get-SwitchDecision 已纯化，不再就地自增，
        这里的拷贝语义从"防污染"转为"定快照"）。
    #>
    param(
        [string]$OriginalNode = '',
        [string]$DecisionId = '',
        [string]$OwnerToken = '',
        [long]$ManualSeq0 = 0,
        $Challengers = @{},
        [datetime]$StartedAt = (Get-Date)
    )
    $copy = @{}
    if ($null -ne $Challengers) {
        foreach ($k in @($Challengers.Keys)) { $copy[[string]$k] = [int]$Challengers[$k] }
    }
    return [pscustomobject]@{
        BaselineNode = [string]$OriginalNode
        DecisionId   = [string]$DecisionId
        OwnerToken   = [string]$OwnerToken
        ManualSeq0   = [long]$ManualSeq0
        Challengers  = $copy
        StartedAt    = $StartedAt
    }
}

function Test-PreSwitchAcceptance {
    <#
        单个探测样本能不能当"通过证据"。
        三档：full3s（完整窗口）/ capped（触顶，样本被截短）/ invalid（不可用）。
        capped 只说明跑满了流量上限，不说明数据有效：必须先过 Success、字节下限、可算出 Mbps，
        再看是否达到地板；任何一档不满足都 fail closed。
    #>
    param(
        [bool]$Success = $false,
        [string]$StoppedReason = '',
        [double]$WallSeconds = 0.0,
        [long]$MeasuredBytes = 0,
        $AverageMbps = $null,
        $CompletedAt = $null,
        $Now = (Get-Date),
        [double]$FloorMbps = 8.0,
        [double]$MaxAgeSec = 90.0
    )
    $mbps = $null
    if ($null -ne $AverageMbps) {
        try { $mbps = [double]$AverageMbps } catch { $mbps = $null }
    }
    if ($null -ne $mbps -and ([double]::IsNaN($mbps) -or [double]::IsInfinity($mbps) -or $mbps -lt 0)) { $mbps = $null }

    $kind = 'invalid'
    $why = ''
    if (-not $Success) { $why = 'not_success' }
    elseif ($null -eq $mbps) { $why = 'no_mbps' }
    elseif ($null -eq $CompletedAt) { $why = 'no_timestamp' }
    elseif ($StoppedReason -eq 'completed') {
        if ($WallSeconds -lt 2.5) { $why = 'short_window' }
        elseif ($MeasuredBytes -lt 65536) { $why = 'too_few_bytes' }
        else { $kind = 'full3s' }
    } elseif ($StoppedReason -eq 'byte_cap') {
        if ($MeasuredBytes -lt 1048576) { $why = 'capped_too_few_bytes' }
        elseif ($WallSeconds -lt 0.5) { $why = 'capped_too_short' }
        else { $kind = 'capped' }
    } else { $why = 'unknown_stop_reason' }

    $age = $null
    if ($null -ne $CompletedAt) {
        try { $age = [Math]::Round((([datetime]$Now) - [datetime]$CompletedAt).TotalSeconds, 2) } catch { $age = $null }
        if ($null -ne $age -and $age -lt 0) { $age = 0.0 }
    }

    $out = [pscustomobject]@{
        Allowed    = $false
        SampleKind = $kind
        Reason     = 'probe_invalid'
        Mbps       = $mbps
        AgeSec     = $age
        Detail     = $why
    }
    if ($kind -eq 'invalid') { return $out }
    if ($null -eq $age) { $out.Detail = 'no_timestamp'; return $out }
    if ($age -gt [double]$MaxAgeSec) { $out.Reason = 'probe_stale'; return $out }
    if ($mbps -lt [double]$FloorMbps) { $out.Reason = 'probe_slow'; return $out }
    $out.Allowed = $true
    $out.Reason = 'ok'
    return $out
}

function Test-PreSwitchReverify {
    <#
        T8/T9 共用的九项重跑。纯函数：所有状态由调用方现场取好传进来。
        失败码顺序固定：owner → guard → current → manual_hold → manual_takeover →
        candidate_invalid → decision_changed → cooldown/rate_limit → probe。
        第 6 与第 7 项并列存在：候选合格只说明"X 没坏"，不说明"此刻仍该切到 X"。
    #>
    param(
        [string]$OwnerToken = '',
        [string]$OwnerNow = '',
        [bool]$GuardOwns = $false,
        [string]$CurrentNode = '',
        [string]$Candidate = '',
        [bool]$ManualHold = $false,
        [long]$ManualSeq0 = 0,
        [long]$ManualSeqNow = 0,
        [bool]$CandidateEligible = $false,
        $Decision = $null,
        [bool]$CooldownOk = $true,
        [bool]$RateLimitOk = $true,
        $Acceptance = $null
    )
    $results = @()

    $ownerPass = (-not [string]::IsNullOrWhiteSpace($OwnerToken)) -and ($OwnerToken -eq $OwnerNow)
    $results += [pscustomobject]@{ Name = 'owner'; Passed = $ownerPass; Code = 'owner_changed'; Detail = ('now=' + [string]$OwnerNow) }
    $results += [pscustomobject]@{ Name = 'guard'; Passed = (-not $GuardOwns); Code = 'guard_owns'; Detail = '' }
    $curPass = (-not [string]::IsNullOrWhiteSpace($Candidate)) -and ($CurrentNode -eq $Candidate)
    $results += [pscustomobject]@{ Name = 'current'; Passed = $curPass; Code = 'current_moved'; Detail = ('cur=' + [string]$CurrentNode + ' want=' + [string]$Candidate) }
    $results += [pscustomobject]@{ Name = 'manual_hold'; Passed = (-not $ManualHold); Code = 'manual_hold'; Detail = '' }
    $results += [pscustomobject]@{ Name = 'manual_takeover'; Passed = ([long]$ManualSeqNow -eq [long]$ManualSeq0); Code = 'manual_takeover'; Detail = ('seq=' + [string]$ManualSeqNow + ' base=' + [string]$ManualSeq0) }
    $results += [pscustomobject]@{ Name = 'candidate'; Passed = [bool]$CandidateEligible; Code = 'candidate_invalid'; Detail = '' }

    $decPass = $false
    $decDetail = 'decision=null'
    if ($null -ne $Decision) {
        $act = ''
        $to = ''
        if ($null -ne $Decision.PSObject.Properties['Action']) { $act = [string]$Decision.Action }
        if ($null -ne $Decision.PSObject.Properties['SwitchTo']) { $to = [string]$Decision.SwitchTo }
        $decPass = ((($act -eq 'switch') -or ($act -eq 'emergency')) -and ($to -eq $Candidate) -and (-not [string]::IsNullOrWhiteSpace([string]$Candidate)))
        $decDetail = ('action=' + $act + ' to=' + $to)
    }
    $results += [pscustomobject]@{ Name = 'decision'; Passed = $decPass; Code = 'decision_changed'; Detail = $decDetail }

    if (-not $CooldownOk) { $results += [pscustomobject]@{ Name = 'cooldown_rate'; Passed = $false; Code = 'cooldown'; Detail = '' } }
    elseif (-not $RateLimitOk) { $results += [pscustomobject]@{ Name = 'cooldown_rate'; Passed = $false; Code = 'rate_limit'; Detail = '' } }
    else { $results += [pscustomobject]@{ Name = 'cooldown_rate'; Passed = $true; Code = ''; Detail = '' } }

    $accPass = ($null -ne $Acceptance) -and [bool]$Acceptance.Allowed
    # 没有证据 ≠ 速度不够：Acceptance 为空必须报 probe_invalid，否则日志会把"缺证据"误读成"测得慢"。
    $accCode = $(if ($null -eq $Acceptance) { 'probe_invalid' } else { 'probe_slow' })
    if ($null -ne $Acceptance -and $null -ne $Acceptance.PSObject.Properties['Reason']) {
        if ([string]$Acceptance.Reason -eq 'probe_stale' -or [string]$Acceptance.Reason -eq 'probe_invalid') { $accCode = [string]$Acceptance.Reason }
    }
    $results += [pscustomobject]@{ Name = 'probe'; Passed = $accPass; Code = $accCode; Detail = $(if ($null -ne $Acceptance) { [string]$Acceptance.Reason } else { 'acceptance=null' }) }

    $first = $null
    foreach ($r in $results) { if (-not $r.Passed) { $first = $r; break } }
    return [pscustomobject]@{
        Allowed = ($null -eq $first)
        Reason  = $(if ($null -eq $first) { 'ok' } else { [string]$first.Code })
        Gate    = $(if ($null -eq $first) { '' } else { [string]$first.Name })
        Results = $results
    }
}

function Get-ProbeField($Object, [string]$Name) {
    # 模块内不能依赖主脚本的 Get-FieldValue（worker 作用域才有）；这里自带一个安全取值器。
    if ($null -eq $Object) { return $null }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -ne $p) { return $p.Value }
    return $null
}
function Test-NodeSwitchEligible {
    <#
        v2.6.12（阶段 C）：唯一节点准入判定函数。

        为什么需要它：改前"能不能切"的判断散落在 4 处（Test-NodeEligible 内、决策门禁、候选池循环、
        快速通道循环），阈值恰好都取自 Guard.Speed.MinMbps（默认 8），但代码上没有一个地方能一眼
        看全。审计要回答"三个入口准入是否一致"，只能靠逐个读代码。统一到本函数后，任何入口的准入
        判定都必须落在这里，改门槛只改一处。

        两阶段严格分开，绝不合并成一个 Mbps 比较：
          Stage='history' —— 历史测速证据（候选池 / 快速通道预筛共用）。只回答"历史上够不够快"。
          Stage='probe'   —— 切前 3 秒实测证据（full3s / capped / invalid 三档）。只回答"这次实测够不够快"。
        capped 只是"够用即可"的准入证据，不能当评分证据；本函数不做评分，也不回写任何统计。

        参数：
          -SpeedMbps  history 阶段的实测值（可为 $null/字符串/NaN）
          -Probe      probe 阶段样本（Success/StoppedReason/WallSeconds/MeasuredBytes/AverageMbps/CompletedAt）
          -FloorMbps  门槛，调用方必须传配置真源（Guard.Speed.MinMbps）
        返回：Stage / Eligible / Reason / Evidence / Mbps / Kind / FloorMbps
    #>
    param(
        [ValidateSet('history', 'probe')][string]$Stage = 'history',
        $SpeedMbps = $null,
        [double]$FloorMbps = 8.0,
        $Probe = $null,
        $Now = (Get-Date),
        [double]$MaxAgeSec = 90.0
    )
    $floor = [double]$FloorMbps
    if ($floor -le 0) { $floor = 0.0 }

    if ($Stage -eq 'probe') {
        if ($null -eq $Probe) {
            return [pscustomobject]@{ Stage = 'probe'; Eligible = $false; Reason = 'no_probe'; Evidence = 'probe'; Mbps = $null; Kind = 'invalid'; FloorMbps = $floor }
        }
        $acc = @(Test-PreSwitchAcceptance -Success ([bool](Get-ProbeField $Probe 'Success')) `
            -StoppedReason ([string](Get-ProbeField $Probe 'StoppedReason')) `
            -WallSeconds ([double](Get-ProbeField $Probe 'WallSeconds')) `
            -MeasuredBytes ([long](Get-ProbeField $Probe 'MeasuredBytes')) `
            -AverageMbps (Get-ProbeField $Probe 'AverageMbps') `
            -CompletedAt (Get-ProbeField $Probe 'CompletedAt') `
            -Now $Now -FloorMbps $floor -MaxAgeSec $MaxAgeSec)[-1]
        return [pscustomobject]@{
            Stage = 'probe'; Eligible = [bool]$acc.Allowed; Reason = [string]$acc.Reason; Evidence = 'probe'
            Mbps = $acc.Mbps; Kind = [string]$acc.SampleKind; FloorMbps = $floor
        }
    }

    # ---- history：只有"能算出正数且达到门槛"才算合格；算不出就是没有证据，一律不合格
    $v = $null
    if ($null -ne $SpeedMbps) {
        try { $v = [double]$SpeedMbps } catch { $v = $null }
    }
    if ($null -ne $v -and ([double]::IsNaN($v) -or [double]::IsInfinity($v) -or $v -le 0)) { $v = $null }
    if ($null -eq $v) {
        return [pscustomobject]@{ Stage = 'history'; Eligible = $false; Reason = 'no_speed_data'; Evidence = 'history'; Mbps = $null; Kind = 'history'; FloorMbps = $floor }
    }
    if ($v -lt $floor) {
        return [pscustomobject]@{ Stage = 'history'; Eligible = $false; Reason = 'speed_too_low'; Evidence = 'history'; Mbps = $v; Kind = 'history'; FloorMbps = $floor }
    }
    return [pscustomobject]@{ Stage = 'history'; Eligible = $true; Reason = 'ok'; Evidence = 'history'; Mbps = $v; Kind = 'history'; FloorMbps = $floor }
}
Export-ModuleMember -Function *

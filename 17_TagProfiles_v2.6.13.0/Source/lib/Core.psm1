# Core.psm1 — Clash 测速工具 v2 的纯逻辑层（可离线单测）
# 兼容 PowerShell 5.1：无 ??、无三元、无 -AsHashtable、无 C#6 语法。

$script:MB = 1048576L

function New-ConfigV2 {
    param([string]$Controller = "http://127.0.0.1:9090", [string]$Proxy = "http://127.0.0.1:7897")
    return [pscustomobject]@{
        Version = 2
        Controller = $Controller
        Secret = ""
        Proxy = $Proxy
        SaveConfig = $false
        AutoRun = $true
        LastGroup = ""
        # 提醒（气泡/弹窗）总开关。Silent work: Enabled=false 时只写日志与状态栏。
        Notify = [pscustomobject]@{
            Enabled            = $true
            SwitchBalloon      = $true
            AlertBalloon       = $true
            SuppressWhenActive = $true   # 窗口在前台时不打扰
            DialogOnError      = $false  # 连接失败用模态弹窗（默认关，只记日志）
            MuteUntil          = ""      # 临时静默到期时间（ISO8601），空=未静默
        }
        Ui = [pscustomobject]@{ CloseAction = "ask" }   # ask / exit / tray
        Test = [pscustomobject]@{ Duration = 4; Streams = 2; L0Url = "https://www.gstatic.com/generate_204"; MaxBytesPerNode = 1048576L; SpeedTestUrls = @("https://ash-speed.hetzner.com/100MB.bin", "https://cachefly.cachefly.net/100mb.test", "https://speed.cloudflare.com/__down?bytes=104857600"); ExcludeNamePattern = "剩余流量|套餐到期|到期时间|流量重置|重置时间|官网|网址|订阅|客服|公告|通知|邀请|https?://|t\.me|Expire|Remaining|Traffic|Reset|Website|Official"; WebsiteProbe = [pscustomobject]@{ Enabled = $false; Url = "https://www.youtube.com"; Seconds = 5; Streams = 2; CapMB = 20 } }
        Guard = [pscustomobject]@{
            Enabled = $false
            ObserveOnly = $true
            Group = ""
            OnlyTags = @()
            ExcludeTags = @("🚫排除")
            PinNode = ""
            Delay = [pscustomobject]@{ HardLimitMs = 600; WarnFromMs = 300; WarnDwellSec = 300; WarnSamples = 5 }
            Speed = [pscustomobject]@{ MinMbps = 8.0; MinRatioOfBaseline = 0.4; ConsecutiveLow = 2 }
            Failure = [pscustomobject]@{ ConsecutiveFailures = 3; MinPayloadBytes = 262144L; MaxDownloadErrors = 2 }
            Trigger = [pscustomobject]@{ L0IntervalSec = 30; MaxCandidates = 3; NodeCacheMin = 15 }
            Budget = [pscustomobject]@{ DailyMB = 100; PerRunMB = 20; L1MaxMB = 1; L2MaxMB = 10; L3MaxMB = 30 }
            Switch = [pscustomobject]@{ CooldownMin = 10; MaxPer30Min = 2; BlacklistMin = 30; ManualOverridePauseMin = 10; VerifyDelaySec = 2 }
            Idle = [pscustomobject]@{ WindowSec = 10; MaxDownKBps = 50; ResumeKBps = 200 }
            Weights = [pscustomobject]@{ Speed = 0.5; Delay = 0.25; Stability = 0.2; Freshness = 0.05 }
            AutoSwitch = [pscustomobject]@{ IntervalMin = 10; DelayThresholdMs = 800; BandwidthSec = 6; ImproveMbps = 2.0; MaxNodes = 5; Streams = 2; PerNodeCapMB = 50; MinMbpsQualify = 20.0; MidLowMbps = 3.0; MidHighMbps = 10.0; MidStallMin = 20; ConsecutiveFailRounds = 3; FullRetestCycles = 6; StallEnabled = $true; FailEnabled = $true; FullRetestEnabled = $true; LatStallEnabled = $false; LatStallMs = 500; LatStallSec = 30; AdaptiveInterval = $true; ManualOverridePauseMin = 10; FullRetestHours = 24; MinUsableMbps = 2.0; SwitchTolerance = 0.1; SwitchCooldownMin = 15; LatencyDegradeFactor = 1.5; ThroughputFloorMbps = 0.5; SlowThroughputFloorMbps = 0.5; PostSwitchAcceptanceFloorMbps = 0.5; RollingRetestHours = 6; RollingRetestNodes = 2; ThroughputHoldSec = 60; SpeedFloorMbps = 4.0; SpeedCeilingMbps = 50.0; BadStreakRetest = 2 }
        }
        Tags = [pscustomobject]@{ Rules = @(); Manual = [pscustomobject]@{} }
        # v2.6.13 标签筛选方案：Active=当前方案名；Profiles 每套含 IncludeTags(OR)/ExcludeTags(优先)。
        # 默认"全部"且包含/排除均为空 => 不过滤，行为与旧版完全一致。
        TagProfiles = [pscustomobject]@{
            Active   = ''
            Profiles = @([pscustomobject]@{ Name = '全部'; IncludeTags = @(); ExcludeTags = @() })
        }
    }
}

# ---------- 带宽测试准入（延迟门槛的唯一判定入口，手动/自动共用） ----------
function Test-BandwidthEligible {
    param($DelayMs, [int]$DelayThresholdMs)
    if ($null -eq $DelayMs) { return [pscustomobject]@{ Eligible = $false; Reason = "no_delay_data" } }
    $v = 0.0
    if (-not [double]::TryParse([string]$DelayMs, [ref]$v)) { return [pscustomobject]@{ Eligible = $false; Reason = "delay_not_number" } }
    if ($v -le 0) { return [pscustomobject]@{ Eligible = $false; Reason = "delay_invalid" } }
    if ($v -gt [double]$DelayThresholdMs) { return [pscustomobject]@{ Eligible = $false; Reason = "delay_above_threshold" } }
    return [pscustomobject]@{ Eligible = $true; Reason = "delay_ok" }
}

# ---------- 自动优选单轮决策（纯函数：输入本轮测量结果，输出执行计划） ----------
# 调用方（worker）只执行计划，不做判断；本函数返回所有状态增量，便于单测覆盖。
function Get-AutoCyclePlan {
    param([string]$CurrentNode, $CurrentMbps, [string]$BestNode, $BestMbps, [int]$CandidateCount,
          [double]$ImproveMbps,
          [bool]$StallEnabled, [double]$MidLowMbps, [double]$MidHighMbps, [int]$MidStallMin, [int]$StallAccumMin,
          [bool]$FailEnabled, [double]$MinMbpsQualify, [int]$ConsecutiveFailRounds, [int]$FailStreak,
          [int]$IntervalMin)
    $out = @{ SwitchTo = $null; Reason = "keep"; BarMbps = $ImproveMbps;
              StallAccumMin = $StallAccumMin; FailStreak = $FailStreak; ImmediateRetest = $false }

    # 1) 卡住累计：带宽落在(下限,上限)开区间内 → 累计分钟；否则清零
    $cur = 0.0
    $curMeasured = $false
    if ($null -ne $CurrentMbps) {
        if ([double]::TryParse([string]$CurrentMbps, [ref]$cur) -and $cur -gt 0) { $curMeasured = $true }
    }
    if ($StallEnabled -and $curMeasured -and $cur -gt $MidLowMbps -and $cur -lt $MidHighMbps) {
        $out.StallAccumMin = $StallAccumMin + [Math]::Max(1, $IntervalMin)
    } else {
        $out.StallAccumMin = 0
    }
    $stalled = ($StallEnabled -and $out.StallAccumMin -ge $MidStallMin)

    # 2) 切换门槛：常规 = ImproveMbps；卡住触发后减半（更积极）
    $bar = [double]$ImproveMbps
    if ($stalled) { $bar = [double]$ImproveMbps / 2.0 }
    $out.BarMbps = $bar

    # 3) 切换判定：存在更优节点且提升 >= 门槛；当前无测量值时按 0 处理（节点失测优先切走）
    if (-not [string]::IsNullOrWhiteSpace([string]$BestNode) -and $null -ne $BestMbps) {
        $best = [double]$BestMbps
        $base = 0.0
        if ($curMeasured) { $base = $cur }
        if ([string]$BestNode -ne [string]$CurrentNode -and $best -ge ($base + $bar)) {
            $out.SwitchTo = [string]$BestNode
            $out.Reason = $(if ($stalled) { "stall_switch" } else { "improve_switch" })
            $out.StallAccumMin = 0   # 切换后重新观察卡住区间
        }
    }

    # 4) 连续不达标：本轮候选全部 < 达标线（或全部测速失败）→ 计数+1；达到阈值 → 立即重测并清零
    if ($FailEnabled) {
        $allFail = ($CandidateCount -gt 0 -and ($null -eq $BestNode -or $null -eq $BestMbps -or [double]$BestMbps -lt $MinMbpsQualify))
        if ($allFail) { $out.FailStreak = $FailStreak + 1 } else { $out.FailStreak = 0 }
        if ($out.FailStreak -ge $ConsecutiveFailRounds) {
            $out.ImmediateRetest = $true
            $out.FailStreak = 0
        }
    }
    return [pscustomobject]$out
}


# ---------- Smart scoring: EMA delay baseline + multi-dimensional score ----------
# Adapted from the mature approach used by Mihomo Smart group: bounded EMA,
# spike rejection, hysteresis on recovery, and score-based switch tolerance.
function Update-DelayBaseline {
    param([hashtable]$State, [bool]$Success, $DelayMs,
          [double]$DegradeFactor = 1.5, [double]$RecoverFactor = 1.2,
          [int]$RecoverSuccesses = 2, [int]$SpikeFactor = 3,
          [double]$MaxStepUp = 1.25, [int]$ReseedHighStreak = 5)
    if ($null -eq $State) { $State = @{} }
    if (-not $State.ContainsKey('Samples')) {
        $State.Samples = 0; $State.Baseline = 0.0; $State.HighStreak = 0
        $State.Degraded = $false; $State.RecoverStreak = 0; $State.Recent = @()
    }
    if (-not $Success) {
        $State.Degraded = $true
        $State.RecoverStreak = 0
        return $State
    }
    $v = 0.0
    if ($null -eq $DelayMs -or -not [double]::TryParse([string]$DelayMs, [ref]$v) -or $v -le 0) { return $State }
    $recent = @($State.Recent) + @($v)
    if ($recent.Count -gt 10) { $recent = @($recent | Select-Object -Last 10) }
    $State.Recent = $recent
    if ([int]$State.Samples -lt 3) {
        $State.Samples = [int]$State.Samples + 1
        $State.Baseline = ([double]$State.Baseline * ([int]$State.Samples - 1) + $v) / [int]$State.Samples
    } else {
        if ($v -gt ([double]$State.Baseline * $SpikeFactor)) {
            $State.HighStreak = [int]$State.HighStreak + 1
            if ([int]$State.HighStreak -ge $ReseedHighStreak) {
                $ordered = @($recent | Sort-Object)
                $mid = [int][Math]::Floor($ordered.Count / 2.0)
                $State.Baseline = [double]$ordered[$mid]
                $State.HighStreak = 0
            }
        } else {
            $State.HighStreak = 0
            $candidate = [double]$State.Baseline * 0.8 + $v * 0.2
            $ceiling = [double]$State.Baseline * $MaxStepUp
            if ($candidate -gt $ceiling) { $candidate = $ceiling }
            $State.Baseline = $candidate
        }
        if ([bool]$State.Degraded -and $v -le ([double]$State.Baseline * $RecoverFactor)) {
            $State.RecoverStreak = [int]$State.RecoverStreak + 1
            if ([int]$State.RecoverStreak -ge $RecoverSuccesses) {
                $State.Degraded = $false
                $State.RecoverStreak = 0
            }
        } else {
            $State.RecoverStreak = 0
        }
        if ($v -gt ([double]$State.Baseline * $DegradeFactor)) { $State.Degraded = $true }
    }
    return $State
}

function Get-NodeScore {
    param($DelayMs, $LossRate, $Mbps, $SpeedRef, [bool]$Degraded,
          [double]$WeightDelay = 0.3, [double]$WeightLoss = 0.3, [double]$WeightSpeed = 0.4,
          [double]$DegradePenalty = 0.5, [double]$DelayCeilingMs = 2000.0)
    $normDelay = 1.0
    $dv = 0.0
    if ($null -ne $DelayMs -and [double]::TryParse([string]$DelayMs, [ref]$dv) -and $dv -gt 0) {
        $normDelay = [Math]::Min(1.0, $dv / $DelayCeilingMs)
    }
    $loss = 0.0
    $lv = 0.0
    if ($null -ne $LossRate -and [double]::TryParse([string]$LossRate, [ref]$lv)) {
        $loss = [Math]::Max(0.0, [Math]::Min(1.0, $lv))
    }
    $normSpeed = 1.0
    $mv = 0.0; $sv = 0.0
    if ($null -ne $Mbps -and $null -ne $SpeedRef -and
        [double]::TryParse([string]$Mbps, [ref]$mv) -and
        [double]::TryParse([string]$SpeedRef, [ref]$sv) -and $mv -gt 0 -and $sv -gt 0) {
        $normSpeed = [Math]::Min(1.0, $mv / $sv)
    }
    $score = $WeightDelay * $normDelay + $WeightLoss * $loss + $WeightSpeed * (1.0 - $normSpeed)
    if ($Degraded) { $score += $DegradePenalty }
    return [Math]::Round($score, 4)
}

function Get-SmartSwitchPlan {
    param([string]$CurrentNode, $CurrentScore, [string]$BestNode, $BestScore, $BestMbps,
          [double]$MinUsableMbps, [double]$Tolerance, [bool]$CooldownPassed)
    $out = [pscustomobject]@{ SwitchTo = $null; Reason = 'keep'; Improvement = 0.0 }
    if ([string]::IsNullOrWhiteSpace([string]$BestNode) -or $null -eq $BestScore) { return $out }
    $bs = 0.0; $cs = 0.0; $bm = 0.0
    [void][double]::TryParse([string]$BestScore, [ref]$bs)
    if ($null -ne $CurrentScore) { [void][double]::TryParse([string]$CurrentScore, [ref]$cs) }
    if ($null -ne $BestMbps) { [void][double]::TryParse([string]$BestMbps, [ref]$bm) }
    if ($bm -lt $MinUsableMbps) { $out.Reason = 'below_floor'; return $out }
    $improvement = $cs - $bs
    $out.Improvement = [Math]::Round($improvement, 4)
    if ($improvement -le $Tolerance) { $out.Reason = 'within_tolerance'; return $out }
    if (-not $CooldownPassed) { $out.Reason = 'cooldown'; return $out }
    if ([string]$BestNode -eq [string]$CurrentNode) { $out.Reason = 'same_node'; return $out }
    $out.SwitchTo = [string]$BestNode
    $out.Reason = 'score_improve'
    return $out
}

function Get-DelayVerdict {
    param($DelayMs, [int]$HardLimitMs = 600, [int]$WarnFromMs = 300)
    if ($null -eq $DelayMs) { return [pscustomobject]@{ Verdict = "Invalid"; Reason = "missing_delay"; Usable = $false; Warn = $false } }
    $text = [string]$DelayMs
    if ($text -match "timeout|fail|error|null") { return [pscustomobject]@{ Verdict = "Invalid"; Reason = "timeout_or_error"; Usable = $false; Warn = $false } }
    $value = 0.0
    if (-not [double]::TryParse($text, [ref]$value)) { return [pscustomobject]@{ Verdict = "Invalid"; Reason = "not_a_number"; Usable = $false; Warn = $false } }
    if ($value -le 0) { return [pscustomobject]@{ Verdict = "Invalid"; Reason = "non_positive_delay"; Usable = $false; Warn = $false } }
    if ($value -gt $HardLimitMs) { return [pscustomobject]@{ Verdict = "Excluded"; Reason = "delay_gt_hard_limit"; Usable = $false; Warn = $false } }
    $warn = ($value -gt $WarnFromMs)
    return [pscustomobject]@{ Verdict = "Valid"; Reason = $(if ($warn) { "warn_zone" } else { "ok" }); Usable = $true; Warn = $warn }
}

# ---------- L0 采样状态更新 ----------
function Update-SampleState {
    param([hashtable]$State, $Sample, $Cfg)
    if ($null -eq $Sample -or $Sample.Ok -ne $true) {
        $State.FailStreak = [int]$State.FailStreak + 1
        $State.DwellSec = 0
        $State.DwellCount = 0
        return [pscustomobject]@{ FailStreak = $State.FailStreak; DwellSec = 0; DwellCount = 0; TriggerL1 = $false; ExcludeNow = $false }
    }
    $State.FailStreak = 0
    $verdict = Get-DelayVerdict -DelayMs $Sample.DelayMs -HardLimitMs $Cfg.Delay.HardLimitMs -WarnFromMs $Cfg.Delay.WarnFromMs
    $excludeNow = $false
    if ($verdict.Verdict -eq "Excluded") {
        $State.DwellSec = 0
        $State.DwellCount = 0
        $excludeNow = $true
    } elseif ($verdict.Warn) {
        $State.DwellSec = [int]$State.DwellSec + [int]$Cfg.Trigger.L0IntervalSec
        $State.DwellCount = [int]$State.DwellCount + 1
    } else {
        $State.DwellSec = 0
        $State.DwellCount = 0
    }
    $trigger = ($State.DwellSec -ge [int]$Cfg.Delay.WarnDwellSec -and $State.DwellCount -ge [int]$Cfg.Delay.WarnSamples)
    return [pscustomobject]@{
        FailStreak = 0
        DwellSec = $State.DwellSec
        DwellCount = $State.DwellCount
        TriggerL1 = $trigger
        ExcludeNow = $excludeNow
        Verdict = $verdict.Verdict
    }
}

# ---------- 连续失败 ----------
function Test-FailureThreshold {
    param([int]$FailStreak, [int]$Threshold = 3)
    return [pscustomobject]@{ Failed = ($FailStreak -ge $Threshold); FailStreak = $FailStreak; Threshold = $Threshold }
}

# ---------- 基线 ----------
function Get-Baseline {
    param([object[]]$Rows, [string]$Node, [string]$Bucket, [int]$MinSamples = 3)
    $values = @()
    foreach ($r in $Rows) {
        if ($null -eq $r) { continue }
        if ([string]$r.Node -ne $Node) { continue }
        if ([string]$r.Bucket -ne $Bucket) { continue }
        if ($r.Ok -ne $true) { continue }
        $m = 0.0
        if ([double]::TryParse([string]$r.Mbps, [ref]$m)) { $values += $m }
    }
    if ($values.Count -lt $MinSamples) {
        return [pscustomobject]@{ HasBaseline = $false; Mbps = $null; SampleCount = $values.Count; Bucket = $Bucket }
    }
    $sorted = @($values | Sort-Object)
    $mid = [int][math]::Floor($sorted.Count / 2)
    $median = if (($sorted.Count % 2) -eq 0) { ($sorted[$mid - 1] + $sorted[$mid]) / 2.0 } else { $sorted[$mid] }
    return [pscustomobject]@{ HasBaseline = $true; Mbps = $median; SampleCount = $sorted.Count; Bucket = $Bucket }
}

function Get-TimeBucket {
    param([datetime]$Now)
    $h = $Now.Hour
    if ($h -ge 8 -and $h -lt 19) { return "day" }
    if ($h -ge 19) { return "evening" }
    return "night"
}

# ---------- 低速确认 ----------
function Test-LowSpeedConfirm {
    param([double]$Mbps, $Baseline, [int]$ConsecutiveLow, $Cfg)
    $min = [double]$Cfg.Speed.MinMbps
    $effective = $min
    if ($null -ne $Baseline -and $Baseline.HasBaseline -eq $true -and $null -ne $Baseline.Mbps) {
        $relative = [double]$Baseline.Mbps * [double]$Cfg.Speed.MinRatioOfBaseline
        if ($relative -gt $effective) { $effective = $relative }
    }
    $low = ($Mbps -lt $effective)
    $confirmed = ($low -and $ConsecutiveLow -ge [int]$Cfg.Speed.ConsecutiveLow)
    return [pscustomobject]@{
        Low = $low
        Confirmed = $confirmed
        EffectiveMbps = $effective
        UsedBaseline = ($null -ne $Baseline -and $Baseline.HasBaseline -eq $true)
        ConsecutiveLow = $ConsecutiveLow
    }
}

# ---------- 下载失败确认 ----------
function Test-DownloadFailure {
    param([int]$IndependentFailures, [long]$PayloadBytes, [int]$RetryFailures, $Cfg)
    $minPayload = [long]$Cfg.Failure.MinPayloadBytes
    $maxErrors = [int]$Cfg.Failure.MaxDownloadErrors
    $tooSmall = ($PayloadBytes -lt $minPayload)
    $confirmed = ($IndependentFailures -ge 2 -or ($tooSmall -and $RetryFailures -ge 1) -or $RetryFailures -ge $maxErrors)
    return [pscustomobject]@{ Confirmed = $confirmed; IndependentFailures = $IndependentFailures; PayloadBytes = $PayloadBytes; RetryFailures = $RetryFailures; MinPayloadBytes = $minPayload }
}

# ---------- 提醒策略（纯函数：决定这条消息要不要打扰用户） ----------
# kind: switch / alert / info。静默工作 = Enabled=false 或处于 MuteUntil 期间。
function Test-NotifyAllowed {
    param([string]$Kind, $Notify, [bool]$WindowActive = $false, [datetime]$Now = (Get-Date))
    if ($null -eq $Notify) { return [pscustomobject]@{ Allowed = $false; Reason = "no_notify_config" } }
    $enabled = $true
    if ($null -ne $Notify.PSObject.Properties['Enabled']) { $enabled = [bool]$Notify.Enabled }
    if (-not $enabled) { return [pscustomobject]@{ Allowed = $false; Reason = "notify_disabled" } }

    $mute = ""
    if ($null -ne $Notify.PSObject.Properties['MuteUntil']) { $mute = [string]$Notify.MuteUntil }
    if (-not [string]::IsNullOrWhiteSpace($mute)) {
        $d = [datetime]::MinValue
        if ([datetime]::TryParse($mute, [ref]$d) -and $Now -lt $d) {
            return [pscustomobject]@{ Allowed = $false; Reason = "muted"; Until = $d }
        }
    }

    if ($Kind -eq 'switch') {
        $on = $true
        if ($null -ne $Notify.PSObject.Properties['SwitchBalloon']) { $on = [bool]$Notify.SwitchBalloon }
        if (-not $on) { return [pscustomobject]@{ Allowed = $false; Reason = "switch_balloon_off" } }
    } elseif ($Kind -eq 'alert') {
        $on = $true
        if ($null -ne $Notify.PSObject.Properties['AlertBalloon']) { $on = [bool]$Notify.AlertBalloon }
        if (-not $on) { return [pscustomobject]@{ Allowed = $false; Reason = "alert_balloon_off" } }
    }

    $suppress = $true
    if ($null -ne $Notify.PSObject.Properties['SuppressWhenActive']) { $suppress = [bool]$Notify.SuppressWhenActive }
    if ($suppress -and $WindowActive) { return [pscustomobject]@{ Allowed = $false; Reason = "window_active" } }

    return [pscustomobject]@{ Allowed = $true; Reason = "allowed" }
}

# ---------- 伪节点过滤（订阅信息节点：剩余流量/套餐到期/官网…） ----------
# 这些条目出现在 group.all 里，但不是可测速的真实节点，必须从候选池与列表里剔除，
# 否则会被当成节点测速、写进档案、甚至被选为“最优节点”。
function Test-NodeNameUsable {
    param([string]$Name, [string]$Pattern = "")
    $n = [string]$Name
    if ([string]::IsNullOrWhiteSpace($n)) { return [pscustomobject]@{ Usable = $false; Reason = "empty" } }
    if ($n -in @('DIRECT', 'REJECT', 'REJECT-DROP', 'PASS', 'COMPATIBLE')) { return [pscustomobject]@{ Usable = $false; Reason = "builtin" } }
    $p = $Pattern
    if ([string]::IsNullOrWhiteSpace($p)) { $p = "剩余流量|套餐到期|到期时间|流量重置|重置时间|官网|网址|订阅|客服|公告|通知|邀请|https?://|t\.me|Expire|Remaining|Traffic|Reset|Website|Official" }
    if ($n -match $p) { return [pscustomobject]@{ Usable = $false; Reason = "info_pseudo_node" } }
    return [pscustomobject]@{ Usable = $true; Reason = "ok" }
}

# ---------- 标签过滤 ----------
function Test-TagFilter {
    param([string[]]$NodeTags, [string[]]$OnlyTags, [string[]]$ExcludeTags)
    $tags = @($NodeTags | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $ex = @($ExcludeTags | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    foreach ($t in $ex) {
        if ($tags -contains $t) { return [pscustomobject]@{ Ok = $false; Reason = "exclude_tag:$t" } }
    }
    $only = @($OnlyTags | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($only.Count -gt 0) {
        $hit = $false
        foreach ($t in $only) { if ($tags -contains $t) { $hit = $true; break } }
        if (-not $hit) { return [pscustomobject]@{ Ok = $false; Reason = "only_tags_no_match" } }
    }
    return [pscustomobject]@{ Ok = $true; Reason = "tag_ok" }
}

function Test-PinConflict {
    param([string]$PinNode, [string[]]$ExcludeTags, [string[]]$NodeTags)
    if ([string]::IsNullOrWhiteSpace($PinNode)) { return [pscustomobject]@{ Conflict = $false; Reason = "no_pin" } }
    $tags = @($NodeTags | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    foreach ($t in @($ExcludeTags)) {
        if (-not [string]::IsNullOrWhiteSpace($t) -and $tags -contains $t) {
            return [pscustomobject]@{ Conflict = $true; Reason = "pinned_node_has_exclude_tag:$t"; Winner = "exclude" }
        }
    }
    return [pscustomobject]@{ Conflict = $false; Reason = "pin_ok" }
}

# ---------- 候选池 ----------
function Get-CandidatePool {
    param([object]$Proxies, [string]$GroupName, [hashtable]$State, $Cfg, $Now, [hashtable]$TagsByNode)
    $result = @()
    $reasons = @{}
    if ($null -eq $Proxies -or $null -eq $Proxies.proxies) { return [pscustomobject]@{ Nodes = @(); Reasons = $reasons } }
    $group = $null
    foreach ($p in $Proxies.proxies.PSObject.Properties) { if ($p.Name -eq $GroupName) { $group = $p.Value; break } }
    if ($null -eq $group) { $reasons["<group>"] = "group_missing"; return [pscustomobject]@{ Nodes = @(); Reasons = $reasons } }

    $nested = @("Selector", "URLTest", "Fallback", "LoadBalance", "Relay")
    foreach ($name in @($group.all)) {
        $node = [string]$name
        if ([string]::IsNullOrWhiteSpace($node)) { continue }
        if ($node -in @("DIRECT", "REJECT")) { $reasons[$node] = "builtin"; continue }
        $meta = $null
        foreach ($p in $Proxies.proxies.PSObject.Properties) { if ($p.Name -eq $node) { $meta = $p.Value; break } }
        if ($null -ne $meta -and $meta.type -in $nested) { $reasons[$node] = "nested_group"; continue }
        $black = $State.Blacklist
        if ($black.ContainsKey($node) -and $Now -lt $black[$node]) { $reasons[$node] = "blacklisted"; continue }
        $excluded = $State.Excluded
        if ($excluded.ContainsKey($node) -and $Now -lt $excluded[$node]) { $reasons[$node] = "excluded_this_round"; continue }
        $delay = $null
        if ($State.LastDelay.ContainsKey($node)) { $delay = $State.LastDelay[$node] }
        $verdict = Get-DelayVerdict -DelayMs $delay -HardLimitMs $Cfg.Delay.HardLimitMs -WarnFromMs $Cfg.Delay.WarnFromMs
        if ($null -ne $delay -and -not $verdict.Usable) { $reasons[$node] = "delay_" + $verdict.Reason; continue }
        $tags = @()
        if ($null -ne $TagsByNode -and $TagsByNode.ContainsKey($node)) { $tags = $TagsByNode[$node] }
        $tf = Test-TagFilter -NodeTags $tags -OnlyTags $Cfg.OnlyTags -ExcludeTags $Cfg.ExcludeTags
        if (-not $tf.Ok) { $reasons[$node] = $tf.Reason; continue }
        $dupNode = $false
        foreach ($rn in $result) { if ([string]::Equals([string]$rn, $node, [StringComparison]::Ordinal)) { $dupNode = $true; break } }
        if ($dupNode) { continue }   # 同名只进池一次；大小写不同视为不同节点
        $result += $node
    }
    return [pscustomobject]@{ Nodes = @($result); Reasons = $reasons }
}

function Test-GroupTypeSwitchable {
    param([object]$Proxies, [string]$GroupName)
    foreach ($p in $Proxies.proxies.PSObject.Properties) {
        if ($p.Name -eq $GroupName) {
            $t = [string]$p.Value.type
            return [pscustomobject]@{ Ok = ($t -eq "Selector"); Type = $t; Reason = $(if ($t -eq "Selector") { "selector_ok" } else { "read_only_group:$t" }) }
        }
    }
    return [pscustomobject]@{ Ok = $false; Type = "<missing>"; Reason = "group_missing" }
}

# ---------- 预算 / 闸门 ----------
function Test-BudgetGate {
    param([long]$UsedBytes, [long]$DailyBudgetBytes, [long]$PlannedBytes)
    $remaining = $DailyBudgetBytes - $UsedBytes
    if ($remaining -le 0) { return [pscustomobject]@{ Ok = $false; Reason = "daily_budget_exhausted"; RemainingBytes = 0; L0Only = $true } }
    if ($PlannedBytes -gt $remaining) {
        return [pscustomobject]@{ Ok = $false; Reason = "plan_exceeds_daily_budget"; RemainingBytes = $remaining; L0Only = $true }
    }
    return [pscustomobject]@{ Ok = $true; Reason = "budget_ok"; RemainingBytes = $remaining; L0Only = $false }
}

function Get-EffectiveByteCap {
    param([long]$RequestedCap, [long]$RemainingDailyBytes, [long]$PerRunBytes, [long]$MaxNodeBytes)
    $cap = $RequestedCap
    if ($PerRunBytes -gt 0 -and $PerRunBytes -lt $cap) { $cap = $PerRunBytes }
    if ($MaxNodeBytes -gt 0 -and $MaxNodeBytes -lt $cap) { $cap = $MaxNodeBytes }
    if ($RemainingDailyBytes -lt $cap) { $cap = $RemainingDailyBytes }
    if ($cap -lt 0) { $cap = 0 }
    return $cap
}

function Test-IdleGate {
    param([double]$BytesPerSec, $Cfg)
    $max = [double]$Cfg.Idle.MaxDownKBps * 1024.0
    return [pscustomobject]@{ Ok = ($BytesPerSec -le $max); Reason = $(if ($BytesPerSec -le $max) { "idle_ok" } else { "traffic_busy" }); BytesPerSec = $BytesPerSec; MaxBytesPerSec = $max }
}

function Test-ResumeGate {
    param([double]$BytesPerSec, $Cfg)
    $resume = [double]$Cfg.Idle.ResumeKBps * 1024.0
    return [pscustomobject]@{ Resume = ($BytesPerSec -ge $resume); Reason = $(if ($BytesPerSec -ge $resume) { "user_traffic_resumed" } else { "still_idle" }); BytesPerSec = $BytesPerSec }
}

function Test-CooldownGate {
    param([datetime]$LastSwitchAt, [datetime]$Now, [int]$CooldownMin)
    if ($LastSwitchAt -eq [datetime]::MinValue) { return [pscustomobject]@{ Ok = $true; Reason = "never_switched" } }
    $ok = ($Now - $LastSwitchAt).TotalMinutes -ge $CooldownMin
    return [pscustomobject]@{ Ok = $ok; Reason = $(if ($ok) { "cooldown_ok" } else { "cooldown_active" }) }
}

function Test-RateLimitGate {
    param([datetime[]]$SwitchHistory, [datetime]$Now, [int]$WindowMin = 30, [int]$MaxSwitches = 2)
    $cutoff = $Now.AddMinutes(-$WindowMin)
    $count = 0
    foreach ($t in @($SwitchHistory)) { if ($t -ge $cutoff) { $count++ } }
    $ok = ($count -lt $MaxSwitches)
    return [pscustomobject]@{ Ok = $ok; Count = $count; Max = $MaxSwitches; Reason = $(if ($ok) { "rate_ok" } else { "rate_limited_hold" }) }
}

function Test-SwitchGates {
    param([hashtable]$State, $Cfg, [datetime]$Now, [bool]$AutoSwitchEnabled, [object]$GroupKind,
          [bool]$ControllerOk, [long]$PlannedBytes, [double]$BytesPerSec, [bool]$TestRunning)
    $gates = @()
    if (-not $AutoSwitchEnabled) { $gates += "auto_switch_disabled" }
    if ($State.HoldUntil -and $Now -lt $State.HoldUntil) { $gates += "hold_active" }
    if ($null -eq $GroupKind -or $GroupKind.Ok -ne $true) { $gates += "not_selector" }
    if (-not $ControllerOk) { $gates += "controller_unreachable" }
    $used = [long]$State.Budget.UsedBytes
    $daily = [long]$Cfg.Budget.DailyMB * $script:MB
    if ($used -ge $daily) { $gates += "budget_exhausted" }
    if ($PlannedBytes -gt ($daily - $used)) { $gates += "plan_exceeds_budget" }
    $idle = Test-IdleGate -BytesPerSec $BytesPerSec -Cfg $Cfg
    if (-not $idle.Ok) { $gates += "idle_gate" }
    $cool = Test-CooldownGate -LastSwitchAt $State.LastSwitchAt -Now $Now -CooldownMin $Cfg.Switch.CooldownMin
    if (-not $cool.Ok) { $gates += "cooldown" }
    $rate = Test-RateLimitGate -SwitchHistory $State.SwitchHistory -Now $Now -WindowMin 30 -MaxSwitches $Cfg.Switch.MaxPer30Min
    if (-not $rate.Ok) { $gates += "rate_limited" }
    if ($TestRunning) { $gates += "test_running" }
    if ([string]::IsNullOrWhiteSpace([string]$State.PinnedNode) -eq $false -and $State.PinConflict) { $gates += "pin_conflict" }
    return [pscustomobject]@{ Ok = ($gates.Count -eq 0); Gates = $gates; Reason = $(if ($gates.Count -eq 0) { "gates_ok" } else { $gates -join "," }) }
}

# ---------- 验收 ----------
function Test-Acceptance {
    param($DelayMs, [double]$Mbps, [long]$Bytes, $Baseline, $Cfg)
    $v = Get-DelayVerdict -DelayMs $DelayMs -HardLimitMs $Cfg.Delay.HardLimitMs -WarnFromMs $Cfg.Delay.WarnFromMs
    $min = [double]$Cfg.Speed.MinMbps
    if ($null -ne $Baseline -and $Baseline.HasBaseline -eq $true -and $null -ne $Baseline.Mbps) {
        $r = [double]$Baseline.Mbps * [double]$Cfg.Speed.MinRatioOfBaseline
        if ($r -gt $min) { $min = $r }
    }
    $reasons = @()
    if (-not $v.Usable) { $reasons += "delay_" + $v.Reason }
    if ($Mbps -lt $min) { $reasons += "speed_below_" + $min.ToString("0.00") }
    if ($Bytes -lt [long]$Cfg.Failure.MinPayloadBytes) { $reasons += "payload_too_small" }
    return [pscustomobject]@{ Ok = ($reasons.Count -eq 0); Reasons = $reasons; EffectiveMinMbps = $min }
}

# ---------- 健康状态机 ----------
function Get-HealthState {
    param([string]$Current, [hashtable]$Signals)
    if ($Signals.Pinned) { return "PINNED" }
    if ($Signals.Hold) { return "HOLD" }
    if ($Signals.Blacklisted) { return "BLACKLIST" }
    if ($Signals.Switching) { return "SWITCHING" }
    if ($Signals.Degraded) { return "DEGRADED" }
    if ($Signals.Suspect) { return "SUSPECT" }
    if ($Current -in @("PINNED", "HOLD", "BLACKLIST", "SWITCHING", "DEGRADED", "SUSPECT")) {
        if ($Signals.Recovered) { return "HEALTHY" }
        return $Current
    }
    return "HEALTHY"
}

# ---------- 手动覆盖 / 控制面故障 ----------
function Test-ManualOverride {
    param([string]$ObservedNode, [hashtable]$State, [datetime]$Now, $Cfg)
    if ([string]::IsNullOrWhiteSpace($ObservedNode)) { return [pscustomobject]@{ Override = $false; Reason = "no_observation" } }
    if ($ObservedNode -eq [string]$State.CurrentNode) { return [pscustomobject]@{ Override = $false; Reason = "same_as_current" } }
    if ($ObservedNode -eq [string]$State.LastSetNode) { return [pscustomobject]@{ Override = $false; Reason = "guard_set_this_node" } }
    return [pscustomobject]@{
        Override = $true
        HoldUntil = $Now.AddMinutes([int]$Cfg.Switch.ManualOverridePauseMin)
        Reason = "manual_override_detected"
    }
}

function Test-ControllerFault {
    param([string]$ErrorKind, [int]$ConsecutiveFailures)
    if ($ErrorKind -eq "Unauthorized") {
        return [pscustomobject]@{ Hold = $true; BackoffSec = 0; Reason = "controller_401_hold" }
    }
    if ($ErrorKind -in @("ConnRefused", "Timeout", "Http5xx")) {
        $backoff = 30
        if ($ConsecutiveFailures -ge 2) { $backoff = 60 }
        if ($ConsecutiveFailures -ge 3) { $backoff = 120 }
        if ($ConsecutiveFailures -ge 4) { $backoff = 300 }
        return [pscustomobject]@{ Hold = ($ConsecutiveFailures -ge 3); BackoffSec = $backoff; Reason = "controller_transport_fault" }
    }
    return [pscustomobject]@{ Hold = $false; BackoffSec = 0; Reason = "ignored_fault_kind" }
}

function Test-CommonSourceFault {
    param([int]$SourceCount, [int]$FailingSources)
    if ($SourceCount -le 0) { return [pscustomobject]@{ CommonFault = $true; NoSwitch = $true; Reason = "no_sources" } }
    return [pscustomobject]@{ CommonFault = ($FailingSources -ge $SourceCount); NoSwitch = ($FailingSources -ge $SourceCount); Reason = $(if ($FailingSources -ge $SourceCount) { "all_sources_failed" } else { "partial_source_fault" }) }
}

# ---------- 切换计划（纯决策，便于单测回滚/拉黑） ----------
function Get-SwitchPlanResult {
    param([string[]]$Candidates, [string]$OriginalNode, [hashtable]$AcceptanceByNode,
          [int]$MaxCandidates = 3, [int]$BlacklistMin = 30, [datetime]$Now)
    $blacklist = @{}
    $tried = @()
    $ordered = @($Candidates | Select-Object -First $MaxCandidates)
    foreach ($c in $ordered) {
        $tried += $c
        $acc = $null
        if ($AcceptanceByNode.ContainsKey($c)) { $acc = $AcceptanceByNode[$c] }
        if ($null -ne $acc -and $acc.Ok -eq $true) {
            return [pscustomobject]@{
                Ok = $true; Chosen = $c; Rollback = $false; Blacklist = $blacklist
                Tried = $tried; Reason = "acceptance_passed"
            }
        }
        $blacklist[$c] = $Now.AddMinutes($BlacklistMin)
    }
    return [pscustomobject]@{
        Ok = $false; Chosen = $OriginalNode; Rollback = $true; Blacklist = $blacklist
        Tried = $tried; Reason = "all_candidates_failed"
    }
}

# ---------- 决策日志 ----------
function New-DecisionRecord {
    param([datetime]$At, [string]$Trigger, [string]$Evidence, [string]$TestDecision,
          [string]$CandidatePool, [long]$BytesUsed, [string]$SwitchDecision,
          [string]$SwitchResult, [string]$RollbackResult)
    return [pscustomobject]@{
        At = $At.ToString("o"); Trigger = $Trigger; Evidence = $Evidence; TestDecision = $TestDecision
        CandidatePool = $CandidatePool; BytesUsed = $BytesUsed; SwitchDecision = $SwitchDecision
        SwitchResult = $SwitchResult; RollbackResult = $RollbackResult
    }
}

function Format-DecisionLine {
    param($Decision)
    return ("{0} | trigger={1} | evidence={2} | test={3} | pool={4} | bytes={5} | switch={6} | result={7} | rollback={8}" -f
        $Decision.At, $Decision.Trigger, $Decision.Evidence, $Decision.TestDecision,
        $Decision.CandidatePool, $Decision.BytesUsed, $Decision.SwitchDecision, $Decision.SwitchResult, $Decision.RollbackResult)
}

# ---------- 原子持久化 ----------
function Write-JsonAtomic {
    param([string]$Path, $Value, [int]$Retries = 10)
    $dir = Split-Path $Path -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = Join-Path $dir (".{0}.{1}.tmp" -f (Split-Path $Path -Leaf), $PID)
    $json = $Value | ConvertTo-Json -Depth 12 -Compress
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    for ($i = 0; $i -lt $Retries; $i++) {
        try {
            if (Test-Path -LiteralPath $Path) {
                # Real atomic swap: the reader either sees the old file or the new one,
                # never a missing file. Remove-then-move (v2.4) had a window where a
                # crash left no config at all.
                $bak = $Path + '.bak'
                [System.IO.File]::Replace($tmp, $Path, $bak, $true)
            } else {
                [System.IO.File]::Move($tmp, $Path)
            }
            return [pscustomobject]@{ Ok = $true; Attempts = ($i + 1) }
        } catch {
            Start-Sleep -Milliseconds 25
        }
    }
    return [pscustomobject]@{ Ok = $false; Error = $_.Exception.Message; TmpLeft = $tmp }
}

function Read-JsonSafe {
    param([string]$Path)
    if (-not (Test-Path $Path)) { return $null }
    for ($i = 0; $i -lt 5; $i++) {
        try { return (Get-Content -Path $Path -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { Start-Sleep -Milliseconds 15 }
    }
    return $null
}

function Write-CsvAppend {
    param([string]$Path, [object]$Row)
    $dir = Split-Path $Path -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $line = ("{0},{1},{2},{3},{4},{5},{6},{7},{8}" -f
        $Row.Time, $Row.Node, $Row.Level, $Row.DelayMs, $Row.Mbps, $Row.Bytes, $Row.Source, $(if ($Row.Ok) { "1" } else { "0" }), $Row.ErrorKind)
    try { Add-Content -Path $Path -Value $line -Encoding UTF8 } catch {}
}

function Write-GuardLog {
    param([string]$Path, [string]$Line, [int]$MaxBytes = 2097152)
    $dir = Split-Path $Path -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    try { Add-Content -Path $Path -Value $Line -Encoding UTF8 } catch { return }
    try {
        if ((Get-Item $Path).Length -gt $MaxBytes) {
            for ($i = 2; $i -ge 1; $i--) {
                $src = if ($i -eq 1) { $Path } else { "$Path.$($i - 1)" }
                $dst = "$Path.$i"
                if (Test-Path $src) { Copy-Item $src $dst -Force }
            }
            Set-Content -Path $Path -Value ("rotated at " + (Get-Date).ToString("o")) -Encoding UTF8
        }
    } catch {}
}

# ---------- Secret：DPAPI 当前用户加密，失败保留原配置 ----------
function Protect-Secret {
    param([string]$Plain)
    if ([string]::IsNullOrEmpty($Plain)) { return [pscustomobject]@{ Ok = $true; Value = "" } }
    try {
        Add-Type -AssemblyName System.Security -ErrorAction Stop
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Plain)
        $enc = [System.Security.Cryptography.ProtectedData]::Protect($bytes, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
        return [pscustomobject]@{ Ok = $true; Value = [Convert]::ToBase64String($enc) }
    } catch {
        return [pscustomobject]@{ Ok = $false; Error = $_.Exception.Message; Value = "" }
    }
}

function Unprotect-Secret {
    param([string]$Protected)
    if ([string]::IsNullOrEmpty($Protected)) { return [pscustomobject]@{ Ok = $true; Value = "" } }
    try {
        Add-Type -AssemblyName System.Security -ErrorAction Stop
        $bytes = [Convert]::FromBase64String($Protected)
        $dec = [System.Security.Cryptography.ProtectedData]::Unprotect($bytes, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
        return [pscustomobject]@{ Ok = $true; Value = [System.Text.Encoding]::UTF8.GetString($dec) }
    } catch {
        return [pscustomobject]@{ Ok = $false; Error = $_.Exception.Message; Value = "" }
    }
}

Export-ModuleMember -Function * -Alias *

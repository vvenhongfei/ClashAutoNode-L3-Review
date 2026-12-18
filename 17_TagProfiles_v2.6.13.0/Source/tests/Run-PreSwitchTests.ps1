# v2.6.12（阶段 B）：切前实测纯函数单测。不连控制器、不发请求、不写数据目录。
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'lib\Selector.psm1') -Force
Import-Module (Join-Path $root 'lib\Core.psm1') -Force
Import-Module (Join-Path $root 'lib\Lock.psm1') -Force
$fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail) {
    if ($Ok) { "PASS $Name  ($Detail)" } else { "FAIL $Name  ($Detail)"; $script:fail++ }
}
$now = Get-Date '2026-12-03 12:00:00'

# ---------------------------------------------------------------- B01–B09 样本有效性
$a = Test-PreSwitchAcceptance -Success $true -StoppedReason 'completed' -WallSeconds 3.0 -MeasuredBytes 20000000 -AverageMbps 45.2 -CompletedAt $now.AddSeconds(-5) -Now $now
Check 'B01 完整 3 秒样本通过' (([bool]$a.Allowed) -and ([string]$a.SampleKind -eq 'full3s') -and ([string]$a.Reason -eq 'ok')) ('kind=' + $a.SampleKind + ' reason=' + $a.Reason)

$a = Test-PreSwitchAcceptance -Success $true -StoppedReason 'completed' -WallSeconds 3.0 -MeasuredBytes 3000000 -AverageMbps 7.9 -CompletedAt $now -Now $now
Check 'B02 完整样本低于 8 Mbps 拒绝' ((-not $a.Allowed) -and ([string]$a.Reason -eq 'probe_slow') -and ([string]$a.SampleKind -eq 'full3s')) ('reason=' + $a.Reason)

$a = Test-PreSwitchAcceptance -Success $true -StoppedReason 'byte_cap' -WallSeconds 0.9 -MeasuredBytes 52428800 -AverageMbps 400 -CompletedAt $now -Now $now
Check 'B03 触顶样本通过且标注 capped' (([bool]$a.Allowed) -and ([string]$a.SampleKind -eq 'capped')) ('kind=' + $a.SampleKind + ' mbps=' + $a.Mbps)

$a = Test-PreSwitchAcceptance -Success $true -StoppedReason 'byte_cap' -WallSeconds 0.9 -MeasuredBytes 300000 -AverageMbps 40 -CompletedAt $now -Now $now
Check 'B04 触顶但字节不足 -> invalid（不因触顶放行）' ((-not $a.Allowed) -and ([string]$a.SampleKind -eq 'invalid') -and ([string]$a.Detail -eq 'capped_too_few_bytes')) ('detail=' + $a.Detail)

$a = Test-PreSwitchAcceptance -Success $true -StoppedReason 'byte_cap' -WallSeconds 0.2 -MeasuredBytes 52428800 -AverageMbps 400 -CompletedAt $now -Now $now
Check 'B05 触顶但窗口过短 -> invalid' ((-not $a.Allowed) -and ([string]$a.SampleKind -eq 'invalid') -and ([string]$a.Detail -eq 'capped_too_short')) ('detail=' + $a.Detail)

$a = Test-PreSwitchAcceptance -Success $false -StoppedReason 'completed' -WallSeconds 3.0 -MeasuredBytes 0 -AverageMbps $null -CompletedAt $now -Now $now
Check 'B06 失败样本 -> invalid / probe_invalid' ((-not $a.Allowed) -and ([string]$a.Reason -eq 'probe_invalid') -and ([string]$a.Detail -eq 'not_success')) ('detail=' + $a.Detail)

$a = Test-PreSwitchAcceptance -Success $true -StoppedReason 'completed' -WallSeconds 3.0 -MeasuredBytes 20000000 -AverageMbps $null -CompletedAt $now -Now $now
Check 'B07 算不出 Mbps -> invalid' ((-not $a.Allowed) -and ([string]$a.Detail -eq 'no_mbps')) ('detail=' + $a.Detail)

$a = Test-PreSwitchAcceptance -Success $true -StoppedReason 'completed' -WallSeconds 1.0 -MeasuredBytes 20000000 -AverageMbps 60 -CompletedAt $now -Now $now
Check 'B08 completed 但窗口不足 2.5s -> invalid' ((-not $a.Allowed) -and ([string]$a.Detail -eq 'short_window')) ('detail=' + $a.Detail)

$a = Test-PreSwitchAcceptance -Success $true -StoppedReason 'completed' -WallSeconds 3.0 -MeasuredBytes 20000000 -AverageMbps 60 -CompletedAt $now.AddSeconds(-120) -Now $now
Check 'B09 超过 90 秒有效期 -> probe_stale' ((-not $a.Allowed) -and ([string]$a.Reason -eq 'probe_stale')) ('age=' + $a.AgeSec)

# ---------------------------------------------------------------- B10–B19 九项授权
$good = Test-PreSwitchAcceptance -Success $true -StoppedReason 'completed' -WallSeconds 3.0 -MeasuredBytes 20000000 -AverageMbps 45 -CompletedAt $now -Now $now
$decOk = [pscustomobject]@{ Action = 'switch'; SwitchTo = 'X' }
function New-Args {
    return @{
        OwnerToken = 'T1'; OwnerNow = 'T1'; GuardOwns = $false; CurrentNode = 'X'; Candidate = 'X'
        ManualHold = $false; ManualSeq0 = 7; ManualSeqNow = 7; CandidateEligible = $true
        Decision = $decOk; CooldownOk = $true; RateLimitOk = $true; Acceptance = $good
    }
}
$h0 = New-Args
$r = Test-PreSwitchReverify @h0
Check 'B10 九项全过 -> 允许，且恰好 9 条结果' (([bool]$r.Allowed) -and (@($r.Results).Count -eq 9)) ('gates=' + @($r.Results).Count)

$h = New-Args; $h.OwnerNow = 'T2'; $r = Test-PreSwitchReverify @h
Check 'B11 owner 被接管 -> owner_changed' (([string]$r.Reason -eq 'owner_changed')) ('reason=' + $r.Reason)

$h = New-Args; $h.GuardOwns = $true; $r = Test-PreSwitchReverify @h
Check 'B12 Guard 接管 -> guard_owns' (([string]$r.Reason -eq 'guard_owns')) ('reason=' + $r.Reason)

$h = New-Args; $h.CurrentNode = 'Y'; $r = Test-PreSwitchReverify @h
Check 'B13 当前节点已变 -> current_moved' (([string]$r.Reason -eq 'current_moved')) ('reason=' + $r.Reason)

$h = New-Args; $h.ManualHold = $true; $r = Test-PreSwitchReverify @h
Check 'B14 手动暂停窗口生效 -> manual_hold' (([string]$r.Reason -eq 'manual_hold')) ('reason=' + $r.Reason)

$h = New-Args; $h.ManualSeqNow = 8; $r = Test-PreSwitchReverify @h
Check 'B15 手动序号自增 -> manual_takeover' (([string]$r.Reason -eq 'manual_takeover')) ('reason=' + $r.Reason)

$h = New-Args; $h.CandidateEligible = $false; $r = Test-PreSwitchReverify @h
Check 'B16 候选不合格 -> candidate_invalid' (([string]$r.Reason -eq 'candidate_invalid')) ('reason=' + $r.Reason)

$h = New-Args; $h.Decision = [pscustomobject]@{ Action = 'switch'; SwitchTo = 'Y' }; $r = Test-PreSwitchReverify @h
Check 'B17 候选合格但决策改指 Y -> decision_changed（第 6、7 项独立）' (([string]$r.Reason -eq 'decision_changed') -and ($h.CandidateEligible)) ('reason=' + $r.Reason)

$h = New-Args; $h.CandidateEligible = $false; $h.Decision = [pscustomobject]@{ Action = 'switch'; SwitchTo = 'Y' }; $r = Test-PreSwitchReverify @h
Check 'B18 两项都不过时先报 candidate_invalid（顺序固定）' (([string]$r.Reason -eq 'candidate_invalid')) ('reason=' + $r.Reason)

$h = New-Args; $h.CooldownOk = $false; $r = Test-PreSwitchReverify @h
Check 'B19 冷却未过 -> cooldown' (([string]$r.Reason -eq 'cooldown')) ('reason=' + $r.Reason)

$h = New-Args; $h.RateLimitOk = $false; $r = Test-PreSwitchReverify @h
Check 'B20 限频未过 -> rate_limit' (([string]$r.Reason -eq 'rate_limit')) ('reason=' + $r.Reason)

$stale = Test-PreSwitchAcceptance -Success $true -StoppedReason 'completed' -WallSeconds 3.0 -MeasuredBytes 20000000 -AverageMbps 60 -CompletedAt $now.AddSeconds(-200) -Now $now
$h = New-Args; $h.Acceptance = $stale; $r = Test-PreSwitchReverify @h
Check 'B21 探测过期 -> probe_stale' (([string]$r.Reason -eq 'probe_stale')) ('reason=' + $r.Reason)

$h = New-Args; $h.OwnerNow = 'T2'; $h.GuardOwns = $true; $h.CurrentNode = 'Y'; $r = Test-PreSwitchReverify @h
Check 'B22 多项失败时 owner 优先（失败码稳定）' (([string]$r.Reason -eq 'owner_changed')) ('reason=' + $r.Reason)

# ---------------------------------------------------------------- B23 基准对象隔离
$src = @{ 'X' = 2 }
$b = Get-PreSwitchBaseline -OriginalNode 'A' -DecisionId 'D1' -OwnerToken 'T1' -ManualSeq0 7 -Challengers $src
$src['X'] = 99
Check 'B23 基准 Challengers 是深拷贝（原对象后续修改不影响）' (([int]$b.Challengers['X'] -eq 2) -and ([string]$b.BaselineNode -eq 'A') -and ([long]$b.ManualSeq0 -eq 7)) ('copy=' + [int]$b.Challengers['X'])

# ---------------------------------------------------------------- B24 决策基准：park 后必须用 A 重算
function New-Stat2([double]$Mbps) {
    $s = New-NodeStat
    for ($i = 0; $i -lt 4; $i++) { $s = Update-NodeSpeedStat -Stat $s -Mbps $Mbps -Now $now.AddMinutes(-3 * ($i + 1)) -RoundId ('s' + $i) }
    for ($i = 0; $i -lt 4; $i++) { $s = Update-NodeDelayStat -Stat $s -Ok $true -DelayMs 60 -Now $now.AddMinutes(-1 * ($i + 1)) -RoundId ('d' + $i) }
    return $s
}
$polB = New-SelectorPolicy -Override @{ ConfirmCycles = 1; MinConfidence = 0.0; MinImproveScore = 0.0; MinImproveRatio = 0.0 }
$sa = New-Stat2 10.0
$sx = New-Stat2 60.0
$qa = Get-NodeQuality -Node 'A' -Stat $sa -Policy $polB -Now $now
$qx = Get-NodeQuality -Node 'X' -Stat $sx -Policy $polB -Now $now
$decA = Get-SwitchDecision -CurrentNode 'A' -CurrentQuality $qa -Candidates @($qx) -Policy $polB -Now $now -Challengers @{}
$decX = Get-SwitchDecision -CurrentNode 'X' -CurrentQuality $qx -Candidates @($qx) -Policy $polB -Now $now -Challengers @{}
Check 'B24 基准=A 时决策选 X' (([string]$decA.SwitchTo -eq 'X')) ('action=' + $decA.Action + ' to=' + $decA.SwitchTo)
Check 'B25 基准=X 时 X 被候选池排除（钉住 Selector:651，禁止用当前节点重算）' (([string]::IsNullOrWhiteSpace([string]$decX.SwitchTo)) -and ([string]$decX.ReasonCode -eq 'NO_CANDIDATE')) ('action=' + $decX.Action + ' code=' + $decX.ReasonCode)

$ch = @{ 'X' = 1 }
$before = [int]$ch['X']
$r1 = Get-SwitchDecision -CurrentNode 'A' -CurrentQuality $qa -Candidates @($qx) -Policy $polB -Now $now -Challengers $ch
Check 'B26 传入 Challengers 不再被就地自增（v2.6.13 纯函数化）' ([int]$ch['X'] -eq $before) ('after=' + [int]$ch['X'])
Check 'B26b 推进后的状态经返回值取回' ([int]$r1.Challengers['X'] -eq $before + 1) ('returned=' + [int]$r1.Challengers['X'])
$b2 = Get-PreSwitchBaseline -OriginalNode 'A' -Challengers $r1.Challengers
$snapBefore = [int]$b2.Challengers['X']
[void](Get-SwitchDecision -CurrentNode 'A' -CurrentQuality $qa -Candidates @($qx) -Policy $polB -Now $now -Challengers $b2.Challengers)
Check 'B27 用基准副本重算不污染副本，原状态也不变' (([int]$b2.Challengers['X'] -eq $snapBefore) -and ([int]$r1.Challengers['X'] -eq $before + 1)) ('orig=' + [int]$r1.Challengers['X'] + ' copy=' + [int]$b2.Challengers['X'])

# ---------------------------------------------------------------- B28 200 次并发原子自增
$arb = [hashtable]::Synchronized(@{})
$pool = [runspacefactory]::CreateRunspacePool(1, 4)
$pool.Open()
$jobs = @()
$modPath = Join-Path $root 'lib\Lock.psm1'
for ($w = 0; $w -lt 4; $w++) {
    $p = [powershell]::Create()
    $p.RunspacePool = $pool
    [void]$p.AddScript({
        param($a, $m)
        Import-Module $m -Force
        for ($i = 0; $i -lt 50; $i++) { [void](Add-ArbCounter -Arbiter $a -Key 'ManualSwitchSeq') }
    }).AddArgument($arb).AddArgument($modPath)
    $jobs += [pscustomobject]@{ P = $p; H = $p.BeginInvoke() }
}
foreach ($j in $jobs) { $j.P.EndInvoke($j.H); $j.P.Dispose() }
$pool.Close(); $pool.Dispose()
$seq = 0L
if ($arb.ContainsKey('ManualSwitchSeq')) { $seq = [long]$arb['ManualSwitchSeq'] }
Check 'B28 200 次并发自增无丢失' ($seq -eq 200) ('seq=' + $seq)

# ---------------------------------------------------------------- B29 空 Arbiter 容错
$z = Add-ArbCounter -Arbiter $null -Key 'ManualSwitchSeq'
Check 'B29 空 Arbiter 返回 0 且不抛异常' ($z -eq 0) ('ret=' + $z)

"RESULT fail=$script:fail"

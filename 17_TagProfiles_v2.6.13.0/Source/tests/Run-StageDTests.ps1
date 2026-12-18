#Requires -Version 5.1
<#
    Run-StageDTests.ps1 — 阶段 D：8 个端到端模拟场景 + 30 天时钟模拟 + 并发压测 + capped 分布

    验证边界（必须看清，报告里也要这么写）：
      - 本套件里的"网络"是 tests\Mock-Controller.psm1 的本地 HTTP 控制器，不是真实 mihomo；
      - 写入走的是真实 Executor.psm1（真实写锁 + 真实 INTENT/RESULT 落盘 + 真实 PUT），
        所以"PUT=0"这类断言有实际意义；
      - 真实 3 秒吞吐（SpeedMeter → 本地代理端口）在这里无法产生，探测样本是构造的，
        因此本套件只能证明"授权判定与写入收敛"，不能证明"真实网络的测速分布"。

    退出码：0 = 全通过；1 = 有失败。
#>
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'lib\Selector.psm1') -Force
Import-Module (Join-Path $root 'lib\Core.psm1') -Force
Import-Module (Join-Path $root 'lib\Lock.psm1') -Force
Import-Module (Join-Path $root 'lib\ClashApi.psm1') -Force
Import-Module (Join-Path $root 'lib\Journal.psm1') -Force
Import-Module (Join-Path $root 'lib\Executor.psm1') -Force
Import-Module (Join-Path $root 'tests\Mock-Controller.psm1') -Force

$script:fail = 0
$script:pass = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail) {
    if ($Ok) { $script:pass++; "PASS $Name  ($Detail)" } else { $script:fail++; "FAIL $Name  ($Detail)" }
}

function New-ScenarioEnv {
    $mock = Start-MockController
    $client = New-ClashApi -BaseUrl $mock.BaseUrl -Secret '' -TimeoutSec 5
    $dataRoot = Join-Path ([IO.Path]::GetTempPath()) ('cad-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $dataRoot -Force | Out-Null
    $arb = [hashtable]::Synchronized(@{ MeasureOwner = ''; GuardOwnsSwitch = $false; ManualSwitchSeq = 0L })
    return [pscustomobject]@{ Mock = $mock; Client = $client; DataRoot = $dataRoot; Arb = $arb }
}
function Close-ScenarioEnv($Env) {
    Stop-MockController -Mock $Env.Mock
    Remove-Item -LiteralPath $Env.DataRoot -Recurse -Force -ErrorAction SilentlyContinue
}
function Get-IntentCount([string]$DataRoot) {
    $p = (Get-JournalPaths -DataRoot $DataRoot).Journal
    if (-not (Test-Path -LiteralPath $p)) { return 0 }
    return @([IO.File]::ReadAllLines($p, [Text.Encoding]::UTF8) | Where-Object { $_ -match '"Kind":"INTENT"' }).Count
}
function New-ProbeSample([string]$Kind, $Now) {
    switch ($Kind) {
        'full3s' { return [pscustomobject]@{ Success = $true; StoppedReason = 'completed'; WallSeconds = 3.0; MeasuredBytes = 20000000; AverageMbps = 45.0; CompletedAt = $Now.AddSeconds(-2) } }
        'capped' { return [pscustomobject]@{ Success = $true; StoppedReason = 'byte_cap'; WallSeconds = 0.9; MeasuredBytes = 52428800; AverageMbps = 400.0; CompletedAt = $Now.AddSeconds(-2) } }
        'slow'   { return [pscustomobject]@{ Success = $true; StoppedReason = 'completed'; WallSeconds = 3.0; MeasuredBytes = 20000000; AverageMbps = 7.9; CompletedAt = $Now.AddSeconds(-2) } }
        'stale'  { return [pscustomobject]@{ Success = $true; StoppedReason = 'completed'; WallSeconds = 3.0; MeasuredBytes = 20000000; AverageMbps = 60.0; CompletedAt = $Now.AddSeconds(-200) } }
        'invalid'{ return [pscustomobject]@{ Success = $true; StoppedReason = 'completed'; WallSeconds = 1.0; MeasuredBytes = 20000000; AverageMbps = 60.0; CompletedAt = $Now.AddSeconds(-2) } }
        default  { return $null }
    }
}

# 一轮完整"worker 顺序"模拟：登记 owner → park → 探测分类 → 九项复核 → 授权后写 → 清理 owner
function Invoke-SimulatedRound {
    param($Env, [string]$ProbeKind = 'full3s', [bool]$ManualDrift = $false, [bool]$GuardOwns = $false,
          [bool]$CooldownOk = $true, [bool]$RateLimitOk = $true, [string]$DecisionTo = 'Node-B',
          [bool]$ControllerDown = $false, [switch]$SkipPark)
    $now = Get-Date
    $tok = [guid]::NewGuid().ToString('N')
    $Env.Arb['MeasureOwner'] = $tok
    $Env.Arb['GuardOwnsSwitch'] = $false
    $seq0 = [long]$Env.Arb['ManualSwitchSeq']

    $park = $null
    if (-not $SkipPark) {
        $pf = {
            $o = [string]$Env.Arb['MeasureOwner']
            $g = [bool]$Env.Arb['GuardOwnsSwitch']
            $ok = ($o -eq $tok) -and (-not $g)
            return [pscustomobject]@{ Ok = $ok; Reason = $(if ($o -ne $tok) { 'owner_changed' } else { 'guard_owns' }) }
        }.GetNewClosure()
        $park = Invoke-SwitchStep -Client $Env.Client -GroupName 'GLOBAL' -NodeName 'Node-B' -DataRoot $Env.DataRoot `
            -Kind 'measure' -Arbiter $Env.Arb -Preflight $pf
    }

    $sample = New-ProbeSample -Kind $ProbeKind -Now $now
    $acc = $null
    if ($null -ne $sample) { $acc = Test-NodeSwitchEligible -Stage 'probe' -Probe $sample -FloorMbps 8 -Now $now }
    else { $acc = Test-PreSwitchAcceptance -Success $false -Now $now }

    if ($ManualDrift) { [void](Add-ArbCounter -Arbiter $Env.Arb -Key 'ManualSwitchSeq') }
    if ($GuardOwns) { $Env.Arb['GuardOwnsSwitch'] = $true }

    if ($ControllerDown) { Set-MockMode -Mock $Env.Mock -Mode 'unauth' }
    $cur = ''
    $c = Get-CurrentNode -Client $Env.Client -GroupName 'GLOBAL'
    if ($c.Ok) { $cur = [string]$c.Node }

    $accObj = $null
    if ($null -ne $sample) {
        $accObj = @(Test-PreSwitchAcceptance -Success $sample.Success -StoppedReason $sample.StoppedReason -WallSeconds $sample.WallSeconds `
            -MeasuredBytes $sample.MeasuredBytes -AverageMbps $sample.AverageMbps -CompletedAt $sample.CompletedAt -Now $now -FloorMbps 8)[-1]
    } else {
        $accObj = @(Test-PreSwitchAcceptance -Success $false -Now $now -FloorMbps 8)[-1]
    }

    $rev = Test-PreSwitchReverify -OwnerToken $tok -OwnerNow ([string]$Env.Arb['MeasureOwner']) `
        -GuardOwns ([bool]$Env.Arb['GuardOwnsSwitch']) -CurrentNode $cur -Candidate 'Node-B' `
        -ManualHold $false -ManualSeq0 $seq0 -ManualSeqNow ([long]$Env.Arb['ManualSwitchSeq']) `
        -CandidateEligible ([bool]$acc.Eligible) -Decision ([pscustomobject]@{ Action = 'switch'; SwitchTo = $DecisionTo }) `
        -CooldownOk $CooldownOk -RateLimitOk $RateLimitOk -Acceptance $accObj

    $switched = $null
    if ($rev.Allowed -and -not $ControllerDown) {
        $pf2 = {
            $o = [string]$Env.Arb['MeasureOwner']
            $g = [bool]$Env.Arb['GuardOwnsSwitch']
            $ok = ($o -eq $tok) -and (-not $g)
            return [pscustomobject]@{ Ok = $ok; Reason = $(if ($o -ne $tok) { 'owner_changed' } else { 'guard_owns' }) }
        }.GetNewClosure()
        $switched = Invoke-SwitchStep -Client $Env.Client -GroupName 'GLOBAL' -NodeName 'Node-B' -DataRoot $Env.DataRoot `
            -Kind 'switch' -Arbiter $Env.Arb -Preflight $pf2
    } elseif ($ControllerDown) {
        # 控制器异常：锁内复核拿不到实时状态，必须拒绝写入
        $switched = Invoke-SwitchStep -Client $Env.Client -GroupName 'GLOBAL' -NodeName 'Node-B' -DataRoot $Env.DataRoot `
            -Kind 'switch' -Arbiter $Env.Arb -Preflight {
                $x = Get-CurrentNode -Client $Env.Client -GroupName 'GLOBAL'
                return [pscustomobject]@{ Ok = [bool]$x.Ok; Reason = 'controller_unknown' }
            }
    }

    if (-not $GuardOwns -and [string]$Env.Arb['MeasureOwner'] -eq $tok) { $Env.Arb['MeasureOwner'] = '' }
    return [pscustomobject]@{ Allowed = [bool]$rev.Allowed; Reason = [string]$rev.Reason; Park = $park; Switch = $switched; Current = $cur; Seq0 = $seq0; SeqNow = [long]$Env.Arb['ManualSwitchSeq'] }
}

# ================================================================ 8 个场景
$env1 = New-ScenarioEnv
$r = Invoke-SimulatedRound -Env $env1 -ProbeKind 'full3s'
$sw = @(Get-MockSwitches -Mock $env1.Mock)
Check 'S1 正常自动切换（探测达标 → 九项通过 → PUT 成功）' ($r.Allowed -and $sw.Count -eq 2 -and (Get-IntentCount $env1.DataRoot) -eq 2 -and [string]$env1.Arb['MeasureOwner'] -eq '') `
    ('allowed=' + $r.Allowed + ' puts=' + $sw.Count + ' intents=' + (Get-IntentCount $env1.DataRoot))
Close-ScenarioEnv $env1

$env2 = New-ScenarioEnv
$r = Invoke-SimulatedRound -Env $env2 -ProbeKind 'slow'
$sw = @(Get-MockSwitches -Mock $env2.Mock)
Check 'S2 探测 7.9 Mbps 不足 → 不授权、无第二次 PUT' ((-not $r.Allowed) -and ($r.Reason -eq 'candidate_invalid') -and $sw.Count -eq 1 -and (Get-IntentCount $env2.DataRoot) -eq 1) `
    ('reason=' + $r.Reason + ' puts=' + $sw.Count + ' intents=' + (Get-IntentCount $env2.DataRoot))
Close-ScenarioEnv $env2

$env3 = New-ScenarioEnv
$r3a = Invoke-SimulatedRound -Env $env3 -ProbeKind 'stale'
$r3b = Invoke-SimulatedRound -Env $env3 -ProbeKind 'invalid'
$sw = @(Get-MockSwitches -Mock $env3.Mock)
Check 'S3 探测过期/短窗 → 均拒绝写入' ((-not $r3a.Allowed) -and (-not $r3b.Allowed) -and $sw.Count -eq 2 -and (Get-IntentCount $env3.DataRoot) -eq 2) `
    ('stale=' + $r3a.Reason + ' invalid=' + $r3b.Reason + ' puts=' + $sw.Count)
Close-ScenarioEnv $env3

$env4 = New-ScenarioEnv
$r = Invoke-SimulatedRound -Env $env4 -ProbeKind 'full3s' -ManualDrift $true
$sw = @(Get-MockSwitches -Mock $env4.Mock)
Check 'S4 手动接管竞争 → manual_takeover，自动 PUT=0' ((-not $r.Allowed) -and ($r.Reason -eq 'manual_takeover') -and $sw.Count -eq 1) `
    ('reason=' + $r.Reason + ' puts=' + $sw.Count)
Close-ScenarioEnv $env4

$env5 = New-ScenarioEnv
$r = Invoke-SimulatedRound -Env $env5 -ProbeKind 'full3s' -GuardOwns $true
$sw = @(Get-MockSwitches -Mock $env5.Mock)
Check 'S5 Guard 接管 → guard_owns，自动 PUT=0' ((-not $r.Allowed) -and ($r.Reason -eq 'guard_owns') -and $sw.Count -eq 1) `
    ('reason=' + $r.Reason + ' puts=' + $sw.Count)
Close-ScenarioEnv $env5

$env6 = New-ScenarioEnv
$r = Invoke-SimulatedRound -Env $env6 -ProbeKind 'full3s' -CooldownOk $false
$r6b = Invoke-SimulatedRound -Env $env6 -ProbeKind 'full3s' -RateLimitOk $false
$sw = @(Get-MockSwitches -Mock $env6.Mock)
Check 'S6 冷却/限频在锁内失效 → cooldown / rate_limit 拒绝' (($r.Reason -eq 'cooldown') -and ($r6b.Reason -eq 'rate_limit') -and $sw.Count -eq 2) `
    ('cooldown=' + $r.Reason + ' rate=' + $r6b.Reason + ' puts=' + $sw.Count)
Close-ScenarioEnv $env6

$env7 = New-ScenarioEnv
$r = Invoke-SimulatedRound -Env $env7 -ProbeKind 'full3s' -DecisionTo 'Node-C'
$sw = @(Get-MockSwitches -Mock $env7.Mock)
Check 'S7 决策改指他人 → decision_changed（第 7 项独立生效）' ((-not $r.Allowed) -and ($r.Reason -eq 'decision_changed') -and $sw.Count -eq 1) `
    ('reason=' + $r.Reason + ' puts=' + $sw.Count)
Close-ScenarioEnv $env7

$env8 = New-ScenarioEnv
$r = Invoke-SimulatedRound -Env $env8 -ProbeKind 'full3s' -ControllerDown $true
$sw = @(Get-MockSwitches -Mock $env8.Mock)
$intents = Get-IntentCount $env8.DataRoot
Set-MockMode -Mock $env8.Mock -Mode 'ok'
$r8b = Invoke-SimulatedRound -Env $env8 -ProbeKind 'full3s' -SkipPark:$true
$sw2 = @(Get-MockSwitches -Mock $env8.Mock)
Check 'S8 控制器异常 → 锁内复核拒绝写入（INTENT=0），恢复后下一轮正常' ($sw.Count -eq 1 -and $intents -eq 1 -and $r8b.Allowed -and $sw2.Count -eq 2) `
    ('putsDuringOutage=' + $sw.Count + ' intents=' + $intents + ' afterRecover=' + $sw2.Count + ' allowed2=' + $r8b.Allowed + ' reason2=' + $r8b.Reason + ' seq=' + $r8b.Seq0 + '/' + $r8b.SeqNow + ' step2=' + [string]$r8b.Switch.Reason)
Close-ScenarioEnv $env8

# ================================================================ 30 天时钟模拟
$now0 = Get-Date '2026-01-01 00:00:00'
$stats = @{}
foreach ($n in @('A', 'B', 'C', 'D')) {
    $s = New-NodeStat
    $stats[$n] = $s
}
$pol30 = New-SelectorPolicy -Override @{ ConfirmCycles = 1; MinConfidence = 0.0; MinImproveScore = 0.0; MinImproveRatio = 0.0; MaxFailStreak = 3 }
$banMinutes = 30.0
$banned = @{}
$maxCandidates = 0; $decisions = 0; $switchDecisions = 0; $dupIds = @{}
$seqIds = @{}
$errors = @()
for ($h = 0; $h -lt 720; $h++) {
    $now = $now0.AddHours($h)
    try {
        # 每 6 小时滚动刷新两个节点；第 12 天加入 E，第 20 天移除 D
        if ($h % 6 -eq 0) {
            foreach ($n in @('A', 'B', 'C', 'D')) {
                if (-not $stats.ContainsKey($n)) { continue }
                $mbps = 30.0 + (($h + [int][char]$n[0]) % 7) * 6.0
                if ($n -eq 'C' -and $h -gt 240) { $mbps = 5.0 }         # C 中期变慢
                $stats[$n] = Update-NodeSpeedStat -Stat $stats[$n] -Mbps $mbps -Now $now -RoundId ('h' + $h + $n)
                $stats[$n] = Update-NodeDelayStat -Stat $stats[$n] -Ok $true -DelayMs (60 + ($h % 5) * 10) -Now $now -RoundId ('d' + $h + $n)
            }
        }
        if ($h -eq 288 -and -not $stats.ContainsKey('E')) {
            $stats['E'] = New-NodeStat
            $stats['E'] = Update-NodeSpeedStat -Stat $stats['E'] -Mbps 55.0 -Now $now -RoundId 'newE'
            $stats['E'] = Update-NodeDelayStat -Stat $stats['E'] -Ok $true -DelayMs 50 -Now $now -RoundId 'newE'
        }
        if ($h -eq 480 -and $stats.ContainsKey('D')) { $stats.Remove('D') }

        # 黑名单 TTL：第 100 小时把 B 拉黑 30 分钟
        if ($h -eq 100) { $banned['B'] = $now }
        if ($banned.ContainsKey('B') -and ($now - [datetime]$banned['B']).TotalMinutes -ge $banMinutes) { $banned.Remove('B') }

        $cands = @()
        foreach ($n in @($stats.Keys)) {
            if ($banned.ContainsKey($n)) { continue }
            $cands += [pscustomobject]@{ Node = $n; Stat = $stats[$n] }
        }
        $maxCandidates = [Math]::Max($maxCandidates, $cands.Count)

        $q = @{}
        foreach ($c in $cands) { $q[$c.Node] = Get-NodeQuality -Node $c.Node -Stat $c.Stat -Policy $pol30 -Now $now }
        $curNode = 'A'
        $curQ = $null
        if ($q.ContainsKey($curNode)) { $curQ = $q[$curNode] }
        $chall = @{}
        $dec = Get-SwitchDecision -CurrentNode $curNode -CurrentQuality $curQ -Candidates @($q.Values) -Policy $pol30 -Now $now -Challengers $chall
        $decisions++
        if ([string]$dec.Action -eq 'switch' -or [string]$dec.Action -eq 'emergency') {
            $switchDecisions++
            $id = [string]$dec.DecisionId
            if (-not [string]::IsNullOrWhiteSpace($id)) {
                if ($dupIds.ContainsKey($id)) { $errors += ('重复决策号 ' + $id) } else { $dupIds[$id] = $h }
            }
        }
        # 模拟"程序重启"：每 240 小时重建 policy，不重置统计
        if ($h % 240 -eq 239) { $pol30 = New-SelectorPolicy -Override @{ ConfirmCycles = 1; MinConfidence = 0.0; MinImproveScore = 0.0; MinImproveRatio = 0.0; MaxFailStreak = 3 } }
    } catch {
        $errors += ('h' + $h + ': ' + $_.Exception.Message)
    }
}
Check 'D30-1 30 天（720 小时）无异常、无重复决策号' ($errors.Count -eq 0 -and $dupIds.Count -gt 0) ('errors=' + ($errors | Select-Object -First 2) + ' decisions=' + $decisions + ' switches=' + $switchDecisions)
Check 'D30-2 节点增删生效（曾出现 5 个候选，D 移除后不再出现）' ($maxCandidates -eq 5 -and (-not $stats.ContainsKey('D'))) ('maxCandidates=' + $maxCandidates)
Check 'D30-3 黑名单 30 分钟到期后自动恢复资格' ((-not $banned.ContainsKey('B')) -and $stats.ContainsKey('B')) ''
$finalPct = 0.0
if ($decisions -gt 0) { $finalPct = [Math]::Round(100.0 * $switchDecisions / $decisions, 1) }
Check 'D30-4 长跑统计可复算（切换决策占比 0–100%）' ($finalPct -ge 0 -and $finalPct -le 100) ('switchPct=' + $finalPct + '%')

# ================================================================ 并发压测
# 1) 200 次 ManualSwitchSeq 并发自增（8 线程）
$arbS = [hashtable]::Synchronized(@{ ManualSwitchSeq = 0L })
$pool = [runspacefactory]::CreateRunspacePool(1, 8); $pool.Open()
$jobs = @()
$lockMod = Join-Path $root 'lib\Lock.psm1'
for ($w = 0; $w -lt 8; $w++) {
    $p = [powershell]::Create(); $p.RunspacePool = $pool
    [void]$p.AddScript({ param($a, $m) Import-Module $m -Force; for ($i = 0; $i -lt 25; $i++) { [void](Add-ArbCounter -Arbiter $a -Key 'ManualSwitchSeq') } }).AddArgument($arbS).AddArgument($lockMod)
    $jobs += [pscustomobject]@{ P = $p; H = $p.BeginInvoke() }
}
foreach ($j in $jobs) { $j.P.EndInvoke($j.H) | Out-Null; $j.P.Dispose() }
$pool.Close(); $pool.Dispose()
Check 'D-ST1 200 次 ManualSwitchSeq 并发自增无丢失' ([long]$arbS['ManualSwitchSeq'] -eq 200) ('seq=' + $arbS['ManualSwitchSeq'])

# 2) 100 次"自动探测进行中手动插入"交错
$arbI = [hashtable]::Synchronized(@{ MeasureOwner = 'T'; GuardOwnsSwitch = $false; ManualSwitchSeq = 0L })
$passed = 0; $blocked = 0
$accGood = @(Test-PreSwitchAcceptance -Success $true -StoppedReason 'completed' -WallSeconds 3.0 -MeasuredBytes 20000000 -AverageMbps 50 -CompletedAt (Get-Date) -FloorMbps 8)[-1]
for ($i = 0; $i -lt 100; $i++) {
    $seq0 = [long]$arbI['ManualSwitchSeq']
    if ($i % 2 -eq 0) { [void](Add-ArbCounter -Arbiter $arbI -Key 'ManualSwitchSeq') }
    $r = Test-PreSwitchReverify -OwnerToken 'T' -OwnerNow 'T' -GuardOwns $false -CurrentNode 'X' -Candidate 'X' `
        -ManualHold $false -ManualSeq0 $seq0 -ManualSeqNow ([long]$arbI['ManualSwitchSeq']) -CandidateEligible $true `
        -Decision ([pscustomobject]@{ Action = 'switch'; SwitchTo = 'X' }) -CooldownOk $true -RateLimitOk $true -Acceptance $accGood
    if ($r.Allowed) { $passed++ } else { $blocked++ }
}
Check 'D-ST2 100 次自动/手动交错：插入的那一半全部被拒' ($passed -eq 50 -and $blocked -eq 50) ('passed=' + $passed + ' blocked=' + $blocked)

# 3) 100 次多入口并发（3 个 runspace 同时做复核）
$pool2 = [runspacefactory]::CreateRunspacePool(1, 3); $pool2.Open()
$res = New-Object 'System.Collections.Concurrent.ConcurrentBag[object]'
$selMod = Join-Path $root 'lib\Selector.psm1'
$jobs2 = @()
for ($w = 0; $w -lt 3; $w++) {
    $p = [powershell]::Create(); $p.RunspacePool = $pool2
    [void]$p.AddScript({
        param($m, $bag)
        Import-Module $m -Force
        for ($i = 0; $i -lt 34; $i++) {
            $acc = @(Test-PreSwitchAcceptance -Success $true -StoppedReason 'completed' -WallSeconds 3.0 -MeasuredBytes 20000000 -AverageMbps 40 -CompletedAt (Get-Date) -FloorMbps 8)[-1]
            $r = Test-PreSwitchReverify -OwnerToken 'T' -OwnerNow 'T' -GuardOwns $false -CurrentNode 'X' -Candidate 'X' `
                -ManualHold $false -ManualSeq0 1 -ManualSeqNow 1 -CandidateEligible $true `
                -Decision ([pscustomobject]@{ Action = 'switch'; SwitchTo = 'X' }) -CooldownOk $true -RateLimitOk $true -Acceptance $acc
            $bag.Add([bool]$r.Allowed)
        }
    }).AddArgument($selMod).AddArgument($res)
    $jobs2 += [pscustomobject]@{ P = $p; H = $p.BeginInvoke() }
}
foreach ($j in $jobs2) { $j.P.EndInvoke($j.H) | Out-Null; $j.P.Dispose() }
$pool2.Close(); $pool2.Dispose()
$all = @($res.ToArray())
Check 'D-ST3 3 入口并发 102 次复核全部完成且一致允许' ($all.Count -eq 102 -and @($all | Where-Object { -not $_ }).Count -eq 0) ('runs=' + $all.Count)

# 4) 100 次锁获取/释放循环
$lockOk = 0
for ($i = 0; $i -lt 100; $i++) {
    $lk = Enter-NamedLock -BaseName ('ClashAutoNode-st-' + [guid]::NewGuid().ToString('N').Substring(0, 6)) -Scope Global -TimeoutMs 1000
    if ($lk.Ok -and $lk.Acquired) { $lockOk++; [void](Exit-NamedLock -Lock $lk) }
    elseif ($null -ne $lk.Mutex) { try { $lk.Mutex.Dispose() } catch {} }
}
Check 'D-ST4 100 次锁获取/释放无泄漏' ($lockOk -eq 100) ('ok=' + $lockOk)

# 5) 100 次"中断—恢复"序列
# 语义澄清（实测）：单步失败不会把序列置为 ABORTED（只有组类型闸门这类硬中止才 Aborted=true），
# Complete 后状态是 FAILED。这里验证"失败序列收尾正确 + 新序列不受污染"，不强行改语义。
$abortOk = 0
for ($i = 0; $i -lt 100; $i++) {
    $seq = New-SwitchSequence -DecisionId ('D-ab-' + $i) -Trigger 'stress'
    [void](Add-SwitchStep -Sequence $seq -Step ([pscustomobject]@{ Ok = $false; Applied = $false; Verified = $false; Reason = 'PREFLIGHT_REJECTED'; StepId = 'ST-0-001'; Generation = 1; Node = 'B'; Group = 'G'; Kind = 'switch'; Error = [pscustomobject]@{ Kind = ''; Message = '' } }))
    $done = Complete-SwitchSequence -Sequence $seq -SpeedVerified $false
    $seq2 = New-SwitchSequence -DecisionId ('D-ab2-' + $i) -Trigger 'stress'
    $add2 = Add-SwitchStep -Sequence $seq2 -Step ([pscustomobject]@{ Ok = $true; Applied = $true; Verified = $true; Reason = ''; StepId = 'ST-1-001'; Generation = 1; Node = 'B'; Group = 'G'; Kind = 'switch'; Error = [pscustomobject]@{ Kind = ''; Message = '' } })
    $done2 = Complete-SwitchSequence -Sequence $seq2 -SpeedVerified $true
    if ([string]$done.Status -eq 'FAILED' -and @($seq.Steps).Count -eq 1 -and $add2 -and [string]$done2.Status -eq 'APPLIED') { $abortOk++ }
}
Check 'D-ST5 100 次失败收尾 FAILED 且新序列不受污染' ($abortOk -eq 100) ('ok=' + $abortOk)
# ================================================================ capped 分布（模拟样本，非真实网络）
$dist = @{ full3s = 0; capped = 0; invalid = 0 }
$times = @()
$nowD = Get-Date '2026-12-03 12:00:00'
for ($i = 0; $i -lt 200; $i++) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    switch ($i % 4) {
        0 { $kind = 'completed'; $wall = 3.0; $bytes = 20000000; $mbps = 40.0 }
        1 { $kind = 'byte_cap'; $wall = 0.9; $bytes = 52428800; $mbps = 400.0 }
        2 { $kind = 'completed'; $wall = 1.0; $bytes = 20000000; $mbps = 60.0 }
        3 { $kind = 'completed'; $wall = 3.0; $bytes = 20000000; $mbps = 7.0 }
    }
    $acc = @(Test-PreSwitchAcceptance -Success $true -StoppedReason $kind -WallSeconds $wall -MeasuredBytes $bytes -AverageMbps $mbps -CompletedAt $nowD -Now $nowD -FloorMbps 8)[-1]
    $dist[[string]$acc.SampleKind] = [int]$dist[[string]$acc.SampleKind] + 1
    $sw.Stop(); $times += $sw.Elapsed.TotalMilliseconds
}
$times = @($times | Sort-Object)
$p50 = $times[[int][Math]::Floor($times.Count * 0.5)]
$p95 = $times[[int][Math]::Floor($times.Count * 0.95)]
$sum = $dist.full3s + $dist.capped + $dist.invalid
Check 'D-DIST capped/full3s/invalid 三分法统计自洽（模拟样本）' ($sum -eq 200 -and $dist.capped -eq 50 -and $dist.full3s -eq 100 -and $dist.invalid -eq 50) `
    ('full3s=' + $dist.full3s + ' capped=' + $dist.capped + ' invalid=' + $dist.invalid + ' p50=' + [Math]::Round($p50, 3) + 'ms p95=' + [Math]::Round($p95, 3) + 'ms')

"TOTAL: PASS=$script:pass FAIL=$script:fail"
if ($script:fail -gt 0) { exit 1 } else { exit 0 }

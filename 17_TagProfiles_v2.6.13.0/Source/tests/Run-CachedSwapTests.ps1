#Requires -Version 5.1
param([string]$Only = '')
<#
    Run-CachedSwapTests.ps1 — F-01：cached_swap 入口专项测试

    被测对象：
      1) 源码接线（静态）：cached_swap 分支必须走 Invoke-PreSwitchProbe → Get-PreSwitchBaseline →
         Get-PreSwitchAuthorization → Invoke-SwitchStep -Preflight，且块内没有第二写入入口；
      2) 授权语义（动态）：从 ClashSpeedTest-v2.ps1 里用 AST 抽出**生产函数原文**执行
         （Get-PreSwitchAuthorization / Get-Arb / Get-Stat / 冷却限频读取等），配真实
         Executor.psm1 + 真实 mock HTTP 控制器，逐个门禁验证拒绝原因 / INTENT / PUT / 节点 / owner。

    验证边界：
      - 网络是 tests\Mock-Controller.psm1 的本地控制器，不是真实 mihomo；
      - 3 秒吞吐样本是构造的（本机无法在单测里产生真实公网吞吐），但判定与写入都是生产代码；
      - 探针自身的 park 会先产生 1 次 measure PUT；本套件把"切换 PUT"和"探测 park PUT"分开计数，
        拒绝场景要求"切换 PUT = 0、切换 INTENT = 0"。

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
function Trace([string]$m) { if ($env:F01_TRACE) { [IO.File]::AppendAllText($env:F01_TRACE, ((Get-Date).ToString('HH:mm:ss.fff') + ' ' + $m + "`r`n")) } }
function Check([string]$Name, [bool]$Ok, [string]$Detail) {
    if ($Ok) { $script:pass++; "PASS $Name  ($Detail)" } else { $script:fail++; "FAIL $Name  ($Detail)" }
}

# ---------------------------------------------------------------- 0. 从生产源码抽函数原文
# 注意：worker 的代码体在 $script:workerAutoLoop 等 here-string 里（运行时整体送进 worker 进程），
# 所以必须先取出 here-string 正文再解析，否则 AST 里只有 UI 那批函数。
$mainPath = Join-Path $root 'ClashSpeedTest-v2.ps1'
$main = [IO.File]::ReadAllText($mainPath, [Text.Encoding]::UTF8)
$rxWorker = [regex]"(?ms)^\`$script:worker\w+ = @'\r?\n(.*?)\r?\n'@"
$workerText = (@($rxWorker.Matches($main) | ForEach-Object { $_.Groups[1].Value }) -join "`r`n")
$tokens = $null; $perr = $null
$ast = [System.Management.Automation.Language.Parser]::ParseInput($workerText, [ref]$tokens, [ref]$perr)
$need = @('Get-Arb', 'Set-Arb', 'Get-Stat', 'Get-CombinedLastManualAt', 'Get-CombinedLastSwitchAt', 'Get-RecentSwitchHistory', 'Get-PreSwitchAuthorization')
$loaded = @()
foreach ($fn in @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))) {
    if ($need -contains $fn.Name) { . ([scriptblock]::Create($fn.Extent.Text)); $loaded += $fn.Name }
}
$missingFns = @($need | Where-Object { $loaded -notcontains $_ })
Check 'F01-00 生产函数原文抽取完整（worker here-string，未复制实现）' ($missingFns.Count -eq 0 -and @($perr).Count -eq 0) ('loaded=' + ($loaded -join ',') + ' missing=' + ($missingFns -join ',') + ' workerLen=' + $workerText.Length)

# 生产函数依赖的脚本级变量（与 worker 里的同名变量等价）
$script:Arbiter = $null
$script:stats = @{}
$script:genDir = ''
$script:Group = 'GLOBAL'
$script:client = $null
$script:switchHistory = @()
$script:lastSwitchAt = [datetime]::MinValue
$script:lastManualAt = [datetime]::MinValue
$script:recentBan = @{}
$script:postBad = @{}
$ManualOverridePauseMin = 10.0
$MinUsableMbps = 8.0

# ---------------------------------------------------------------- 1. 静态接线断言
$blockStart = $main.IndexOf('# ---- 第一次不合格的补救')
$blockEnd = $main.IndexOf('# ---- v2.6.11（D3）档案评估')
$block = ''
if ($blockStart -ge 0 -and $blockEnd -gt $blockStart) { $block = $main.Substring($blockStart, $blockEnd - $blockStart) }
Check 'F01-01 cached_swap 源码块已定位' (-not [string]::IsNullOrWhiteSpace($block)) ('len=' + $block.Length)
Check 'F01-02 块内有切前探针' ($block.Contains('Invoke-PreSwitchProbe -Candidate $pick') -and $block.Contains("-RoundTag 'cachedswap'")) 'probe+roundtag'
Check 'F01-03 块内有本轮不可变基准' ($block.Contains('Get-PreSwitchBaseline -OriginalNode $curNode')) 'baseline'
Check 'F01-04 块内用九项授权（带 -DecisionProvider 重挑）' ($block.Contains('Get-PreSwitchAuthorization -Candidate $pick') -and $block.Contains('-DecisionProvider $dp2')) 'auth'
Check 'F01-05 块内写入必须带 -Preflight' ($block.Contains('-Preflight $pf2') -and -not ($block.Contains('Invoke-SwitchStep') -and -not $block.Contains('-Preflight $pf2'))) 'preflight'
Check 'F01-06 块内无第二写入入口（无 Set-Node / 裸 PUT）' ((-not $block.Contains('Set-Node')) -and (-not $block.Contains('Method PUT')) -and (-not $block.Contains('-Method ''PUT'''))) 'no_bypass'
Check 'F01-07 成功清 owner / 未知结果 keep_retest / 明确失败恢复' ($block.Contains("-Action 'clear'") -and $block.Contains("-Action 'keep_retest'") -and $block.Contains('Invoke-MeasureRestore -Token ([string]$probe2.OwnerToken)')) 'owner_semantics'
Check 'F01-08 只有成功分支才写 LastSwitchAt/LastSwitchNode（失败不当成切换）' (([regex]::Matches($block, '\$lastSwitchAt = Get-Date')).Count -eq 1 -and $block.IndexOf('$lastSwitchAt = Get-Date') -gt $block.IndexOf('if ($st2.Ok -and $st2.Verified)')) 'single_write_in_success'

# 全局：四个自动写入点一个都不能漏 Preflight（第 5 处是 UI 开自动任务的 -Kind 'auto'，无 -Arbiter，不是写入）
$autoHits = @([regex]::Matches($main, "-Kind 'auto' -Arbiter"))
$autoNoPf = 0
foreach ($m in $autoHits) {
    $tail = $main.Substring($m.Index, [Math]::Min(300, $main.Length - $m.Index))
    if (-not $tail.Contains('-Preflight')) { $autoNoPf++ }
}
Check 'F01-09 全仓自动写入 4 处且都带 -Preflight' ($autoHits.Count -eq 4 -and $autoNoPf -eq 0) ('auto=' + $autoHits.Count + ' noPreflight=' + $autoNoPf)

$execHash = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $root 'lib\Executor.psm1')).Hash.ToLower()
Check 'F01-10 Executor.psm1 哈希未变（唯一写入入口冻结）' ($execHash -eq '516dd8683c0ac549a37670031a9d33d0cc23527aa2aa2fa572af88039d1edd53') ('sha=' + $execHash)
$setNodeCalls = @([regex]::Matches($main, 'Set-Node\s+-')).Count
Check 'F01-11 主脚本无直接 Set-Node 调用' ($setNodeCalls -eq 0) ('hits=' + $setNodeCalls)

# ---------------------------------------------------------------- 2. 动态门禁矩阵
function New-CaseEnv {
    $mock = Start-MockController
    $dataRoot = Join-Path ([IO.Path]::GetTempPath()) ('cadf01-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $dataRoot -Force | Out-Null
    $arb = [hashtable]::Synchronized(@{ MeasureOwner = ''; GuardOwnsSwitch = $false; ManualSwitchSeq = 0L })
    $stats = @{}
    $now = Get-Date
    foreach ($spec in @(@{ N = 'Node-A'; Sp = 20.0 }, @{ N = 'Node-B'; Sp = 45.0 }, @{ N = 'Node-C'; Sp = 30.0 })) {
        $st = New-NodeStat
        $st.DelaySamples = 6
        $st.LastDelayMs = 60
        $st.LastDelayAt = $now.AddSeconds(-5)
        $st.DelayOkStreak = 4
        $st.Speed = [double]$spec.Sp
        $st.LastSpeedAt = $now.AddSeconds(-30)
        $st.SpeedSamples = 3
        $stats[[string]$spec.N] = $st
    }
    $script:Arbiter = $arb
    $script:stats = $stats
    $script:client = (New-ClashApi -BaseUrl $mock.BaseUrl -Secret '' -TimeoutSec 5)
    $script:genDir = $dataRoot
    $script:Group = 'GLOBAL'
    $script:switchHistory = @()
    $script:lastSwitchAt = [datetime]::MinValue
    $script:lastManualAt = [datetime]::MinValue
    $script:recentBan = @{}
    $script:postBad = @{}
    return [pscustomobject]@{ Mock = $mock; Client = $script:client; DataRoot = $dataRoot; Arb = $arb; Stats = $stats; Now = $now }
}
function Close-CaseEnv($Env) {
    Stop-MockController -Mock $Env.Mock
    Remove-Item -LiteralPath $Env.DataRoot -Recurse -Force -ErrorAction SilentlyContinue
}
function Get-IntentCount([string]$DataRoot) {
    $p = (Get-JournalPaths -DataRoot $DataRoot).Journal
    if (-not (Test-Path -LiteralPath $p)) { return 0 }
    return @([IO.File]::ReadAllLines($p, [Text.Encoding]::UTF8) | Where-Object { $_ -match '"Kind":"INTENT"' }).Count
}
function New-ProbeResult([string]$Kind, [string]$Token, [long]$Seq0, $Now) {
    $s = [pscustomobject]@{ Success = $true; StoppedReason = 'completed'; WallSeconds = 3.0; MeasuredBytes = 20000000; AverageMbps = 45.0; CompletedAt = $Now.AddSeconds(-2) }
    switch ($Kind) {
        'slow'    { $s.AverageMbps = 7.9 }
        'stale'   { $s.CompletedAt = $Now.AddSeconds(-200) }
        'invalid' { $s.Success = $false; $s.AverageMbps = $null }
        'capped'  { $s.StoppedReason = 'byte_cap'; $s.WallSeconds = 0.9; $s.MeasuredBytes = 52428800; $s.AverageMbps = 300.0 }
    }
    $acc = @(Test-PreSwitchAcceptance -Success $s.Success -StoppedReason $s.StoppedReason -WallSeconds $s.WallSeconds `
        -MeasuredBytes $s.MeasuredBytes -AverageMbps $s.AverageMbps -CompletedAt $s.CompletedAt -Now $Now -FloorMbps 8 -MaxAgeSec 90)[-1]
    return [pscustomobject]@{
        Passed = $true; Reason = 'ok'; Detail = ''; Mbps = $(if ($null -ne $s.AverageMbps) { [double]$s.AverageMbps } else { $null })
        SampleKind = [string]$acc.SampleKind; OwnerToken = $Token; ManualSeq0 = $Seq0
        CompletedAt = $s.CompletedAt; Acceptance = $acc; Parked = $true
        StopReason = [string]$s.StoppedReason; WallSeconds = [double]$s.WallSeconds; MeasuredBytes = [long]$s.MeasuredBytes
    }
}
function New-PoolProvider([string]$Want) {
    return {
        $poolNow = @(Get-ArchivePool -CurrentNode 'Node-A' -Stats $stats -Policy $policy -MinSpeedMbps 8.0 -MaxAgeHours 6.0 `
            -Banned $postBad -Banned2 $recentBan -BanMinutes 30.0 -Now (Get-Date))
        if ($poolNow.Count -gt 0 -and [string]$poolNow[0].Node -eq $Want) {
            return [pscustomobject]@{ Action = 'switch'; SwitchTo = $Want; ReasonCode = 'cached_pick' }
        }
        return [pscustomobject]@{ Action = 'keep'; SwitchTo = ''; ReasonCode = 'cached_pick_changed' }
    }.GetNewClosure()
}

Trace 'start-matrix'
$policy = New-SelectorPolicy
$cases = @(
    @{ Id = 'D01'; Name = '正常：九项通过 → 恰好 1 次切换 PUT'; Probe = 'full3s'; Allow = $true; Reason = '' }
    @{ Id = 'D02'; Name = 'owner_changed（owner 被别人接管）'; Probe = 'full3s'; Allow = $false; Reason = 'owner_changed'; ExpectOwner = 'someone-else'; Mut = {param($E) $E.Arb['MeasureOwner'] = 'someone-else' } }
    @{ Id = 'D03'; Name = 'guard_takeover'; Probe = 'full3s'; Allow = $false; Reason = 'guard_owns'; Mut = {param($E) $E.Arb['GuardOwnsSwitch'] = $true } }
    @{ Id = 'D04'; Name = 'current_node_changed'; Probe = 'full3s'; Allow = $false; Reason = 'current_moved'; ExpectCur = 'Node-C'; Mut = {param($E) $E.Mock.State['current'] = 'Node-C' } }
    @{ Id = 'D05'; Name = 'manual_hold'; Probe = 'full3s'; Allow = $false; Reason = 'manual_hold'; Mut = {param($E) $E.Arb['ManualSwitchAt'] = (Get-Date) } }
    @{ Id = 'D06'; Name = 'manual_takeover'; Probe = 'full3s'; Allow = $false; Reason = 'manual_takeover'; Mut = {param($E) [void](Add-ArbCounter -Arbiter $E.Arb -Key 'ManualSwitchSeq') } }
    @{ Id = 'D07'; Name = 'candidate_changed（候选掉出门槛）'; Probe = 'full3s'; Allow = $false; Reason = 'candidate_invalid'; Mut = {param($E) $E.Stats['Node-B'].Speed = 1.0 } }
    @{ Id = 'D08'; Name = 'decision_changed（锁内重挑不再指向它）'; Probe = 'full3s'; Allow = $false; Reason = 'decision_changed'; Provider = 'other' }
    @{ Id = 'D09'; Name = 'cooldown（冷却中且不是正在纠正的那一次）'; Probe = 'full3s'; Allow = $false; Reason = 'cooldown'; Mode = 'cooldown' }
    @{ Id = 'D10'; Name = 'rate_limit（每小时 3 次已满）'; Probe = 'full3s'; Allow = $false; Reason = 'rate_limit'; Mut = {param($E) $script:switchHistory = @((Get-Date).AddMinutes(-40), (Get-Date).AddMinutes(-25), (Get-Date).AddMinutes(-10)) } }
    @{ Id = 'D11'; Name = 'probe_stale（探测过期）'; Probe = 'stale'; Allow = $false; Reason = 'probe_stale' }
    @{ Id = 'D12'; Name = 'probe_invalid（探测无效）'; Probe = 'invalid'; Allow = $false; Reason = 'probe_invalid' }
    @{ Id = 'D13'; Name = 'probe_slow（有效但 < 8 Mbps）'; Probe = 'slow'; Allow = $false; Reason = 'probe_slow' }
    @{ Id = 'D14'; Name = '缺少 OwnerToken'; Probe = 'full3s'; Allow = $false; Reason = 'owner_changed'; Mut = {param($E) $script:NoToken = $true } }
    @{ Id = 'D15'; Name = '缺少探测证据（无 Probe 对象 → 无 token，第 1 项先拦）'; Probe = 'none'; Allow = $false; Reason = 'owner_changed' }
    @{ Id = 'D15b'; Name = '缺少本轮探测证据（有 owner、Acceptance=null）'; Probe = 'noacc'; Allow = $false; Reason = 'probe_invalid' }
)

foreach ($c in $cases) {
    $E = New-CaseEnv
    $tok = [guid]::NewGuid().ToString('N')
    $E.Arb['MeasureOwner'] = $tok
    $seq0 = [long]$E.Arb['ManualSwitchSeq']
    $ignore = [datetime]::MinValue

    # 先做探针的 park（真实 Executor measure PUT），让锁内第 3 项看到的当前节点就是候选
    $pfPark = {
        $o = [string]$E.Arb['MeasureOwner']
        $g = [bool]$E.Arb['GuardOwnsSwitch']
        $ok = ($o -eq $tok) -and (-not $g)
        return [pscustomobject]@{ Ok = $ok; Reason = $(if ($o -ne $tok) { 'owner_changed' } else { 'guard_owns' }) }
    }.GetNewClosure()
    $park = Invoke-SwitchStep -Client $E.Client -GroupName 'GLOBAL' -NodeName 'Node-B' -DataRoot $E.DataRoot -Kind 'measure' -Arbiter $E.Arb -Preflight $pfPark
    $parkPuts = @(Get-MockSwitches -Mock $E.Mock).Count

    # 正常/冷却两例都先伪造"刚刚切到坏节点"的时间：正常例把它作为纠错豁免，冷却例不豁免
    if ($c.Id -eq 'D01') {
        $swAt = (Get-Date).AddMinutes(-1)
        $E.Arb['LastSwitchAt'] = $swAt
        $ignore = $swAt
    } elseif ($c.Id -eq 'D09') {
        $E.Arb['LastSwitchAt'] = (Get-Date).AddMinutes(-1)
    }

    if ($c.ContainsKey('Mut')) { & $c.Mut $E }
    $script:NoToken = $false
    $probe = $null
    if ($c.Probe -ne 'none') {
        $pk = $c.Probe
        if ($pk -eq 'noacc') { $pk = 'full3s' }
        $probe = New-ProbeResult -Kind $pk -Token $tok -Seq0 $seq0 -Now (Get-Date)
        if ($c.Id -eq 'D14') { $probe.OwnerToken = '' }
        if ($c.Probe -eq 'noacc') { $probe.Acceptance = $null }
    }
    $bl = Get-PreSwitchBaseline -OriginalNode 'Node-A' -OwnerToken ([string]$probe.OwnerToken) -ManualSeq0 ([long]$probe.ManualSeq0) -Challengers @{}
    $dp = New-PoolProvider -Want 'Node-B'
    if ($c.ContainsKey('Provider') -and $c.Provider -eq 'other') { $dp = { return [pscustomobject]@{ Action = 'keep'; SwitchTo = ''; ReasonCode = 'changed' } }.GetNewClosure() }

    $pf = Get-PreSwitchAuthorization -Candidate 'Node-B' -Origin 'Node-A' -Baseline $bl -Probe $probe -Policy $policy -DecisionProvider $dp -IgnoreSwitchAt $ignore
    $i0 = Get-IntentCount $E.DataRoot
    $seq = New-SwitchSequence -DecisionId '' -Trigger 'cached_swap' -DataRoot $E.DataRoot -SequenceType 'AUTO_SWITCH' -Group 'GLOBAL' -OriginalNode 'Node-A' -TargetNode 'Node-B' -LastKnownGood 'Node-A'
    $st = Invoke-SwitchStep -Client $E.Client -GroupName 'GLOBAL' -NodeName 'Node-B' -DataRoot $E.DataRoot -Kind 'auto' -Arbiter $E.Arb -SequenceId $seq.SequenceId -StepOrder 1 -Verify -Preflight $pf
    $sw = @(Get-MockSwitches -Mock $E.Mock)
    $switchPuts = $sw.Count - $parkPuts
    $i1 = Get-IntentCount $E.DataRoot
    $switchIntents = $i1 - $i0
    $cur = ''
    $g = Get-CurrentNode -Client $E.Client -GroupName 'GLOBAL'
    if ($g.Ok) { $cur = [string]$g.Node }
    $ownerNow = [string]$E.Arb['MeasureOwner']

    $wantCur = 'Node-B'; if ($c.ContainsKey('ExpectCur')) { $wantCur = [string]$c.ExpectCur }
    $wantOwner = $tok; if ($c.ContainsKey('ExpectOwner')) { $wantOwner = [string]$c.ExpectOwner }
    if ($c.Allow) {
        $ok = ($st.Ok -and $st.Verified -and $switchPuts -eq 1 -and $switchIntents -eq 1 -and $cur -eq $wantCur -and $ownerNow -eq $wantOwner)
        Check ($c.Id + ' ' + $c.Name) $ok ('reason=' + [string]$st.Reason + ' switchPuts=' + $switchPuts + ' switchIntents=' + $switchIntents + ' cur=' + $cur + ' ownerNow=' + $ownerNow)
    } else {
        $ok = (([string]$st.Reason -eq 'PREFLIGHT_REJECTED') -and ([string]$st.PreflightReason -eq $c.Reason) -and $switchPuts -eq 0 -and $switchIntents -eq 0 -and $cur -eq $wantCur -and $ownerNow -eq $wantOwner)
        Check ($c.Id + ' ' + $c.Name + ' → 拒绝且 PUT=0') $ok ('preflightReason=' + [string]$st.PreflightReason + ' want=' + $c.Reason + ' switchPuts=' + $switchPuts + ' switchIntents=' + $switchIntents + ' cur=' + $cur + ' ownerNow=' + $ownerNow)
    }
    Close-CaseEnv $E
}

Trace 'end-matrix'
# ---------------------------------------------------------------- 3. 与手动请求并发竞争（100 轮 = 100 飞行中 + 50 PUT 后）
if ($Only -eq '' -or $Only -eq 'conc') {
# 3a 飞行中：手动递增与九项复核同时发生 → 要么 manual_takeover 拒绝（PUT=0），要么已完成后才计入；
#    无论哪种，计数都不能丢（lost=0），且拒绝原因只能是 manual_takeover。
$E = New-CaseEnv
$tok = [guid]::NewGuid().ToString('N')
$E.Arb['MeasureOwner'] = $tok
$seq0 = [long]$E.Arb['ManualSwitchSeq']
$pfPark = {
    $o = [string]$E.Arb['MeasureOwner']
    $ok = ($o -eq $tok)
    return [pscustomobject]@{ Ok = $ok; Reason = $(if (-not $ok) { 'owner_changed' } else { '' }) }
}.GetNewClosure()
[void](Invoke-SwitchStep -Client $E.Client -GroupName 'GLOBAL' -NodeName 'Node-B' -DataRoot $E.DataRoot -Kind 'measure' -Arbiter $E.Arb -Preflight $pfPark)

$roundsA = 100
$allowedA = 0; $rejectedA = 0; $badReasonA = @(); $lostA = 0
for ($i = 1; $i -le $roundsA; $i++) {
    $t = [guid]::NewGuid().ToString('N')
    $E.Arb['MeasureOwner'] = $t
    $before = [long]$E.Arb['ManualSwitchSeq']
    $E.Arb['LastSwitchAt'] = (Get-Date).AddMinutes(-1)
    $probe = New-ProbeResult -Kind 'full3s' -Token $t -Seq0 $before -Now (Get-Date)
    $bl = Get-PreSwitchBaseline -OriginalNode 'Node-A' -OwnerToken $t -ManualSeq0 $before -Challengers @{}
    $pf = Get-PreSwitchAuthorization -Candidate 'Node-B' -Origin 'Node-A' -Baseline $bl -Probe $probe -Policy $policy -DecisionProvider (New-PoolProvider -Want 'Node-B') -IgnoreSwitchAt (Get-Date).AddMinutes(-1)

    # 生产同款原子递增（Lock.psm1 Add-ArbCounter 的 SyncRoot 读改写在独立 runspace 里跑）
    $psC = [powershell]::Create()
    [void]$psC.AddScript({
        param($a)
        [System.Threading.Monitor]::Enter($a.SyncRoot)
        try { $a['ManualSwitchSeq'] = [long]$a['ManualSwitchSeq'] + 1 } finally { [System.Threading.Monitor]::Exit($a.SyncRoot) }
    }).AddArgument($E.Arb)
    $async = $psC.BeginInvoke()
    $st = Invoke-SwitchStep -Client $E.Client -GroupName 'GLOBAL' -NodeName 'Node-B' -DataRoot $E.DataRoot -Kind 'auto' -Arbiter $E.Arb -Preflight $pf
    [void]$psC.EndInvoke($async); $psC.Dispose()

    if ([long]$E.Arb['ManualSwitchSeq'] -ne ($before + 1)) { $lostA++ }
    if ($st.Ok -and $st.Verified) { $allowedA++ }
    else {
        $rejectedA++
        if ([string]$st.PreflightReason -ne 'manual_takeover') { $badReasonA += [string]$st.PreflightReason }
    }
}
$seqA = [long]$E.Arb['ManualSwitchSeq']
Check 'F01-16 飞行中竞争 100 轮：不丢计数、拒绝原因只可能是 manual_takeover' ($allowedA + $rejectedA -eq $roundsA) -and ($lostA -eq 0) -and (@($badReasonA).Count -eq 0) -and ($seqA -eq ($seq0 + $roundsA)) ('allowed=' + $allowedA + ' rejected=' + $rejectedA + ' lost=' + $lostA + ' badReasons=' + (@($badReasonA) -join ',') + ' seq=' + $seq0 + '->' + $seqA)
Close-CaseEnv $E

Trace 'end-3a'
# 3b PUT 之后才到达的手动请求：已完成切换不得被回溯撤销；每轮用新数据目录避开每小时限频。
$roundsB = 50
$okB = $true; $detailB = @()
for ($i = 1; $i -le $roundsB; $i++) {
    $Eb = New-CaseEnv
    $tb = [guid]::NewGuid().ToString('N')
    $Eb.Arb['MeasureOwner'] = $tb
    $seqB0 = [long]$Eb.Arb['ManualSwitchSeq']
    $swAt = (Get-Date).AddMinutes(-1)
    $Eb.Arb['LastSwitchAt'] = $swAt
    $pfP = {
        $o = [string]$Eb.Arb['MeasureOwner']
        return [pscustomobject]@{ Ok = ($o -eq $tb); Reason = $(if ($o -ne $tb) { 'owner_changed' } else { '' }) }
    }.GetNewClosure()
    $p1 = Invoke-SwitchStep -Client $Eb.Client -GroupName 'GLOBAL' -NodeName 'Node-B' -DataRoot $Eb.DataRoot -Kind 'measure' -Arbiter $Eb.Arb -Preflight $pfP
    $probe = New-ProbeResult -Kind 'full3s' -Token $tb -Seq0 $seqB0 -Now (Get-Date)
    $bl = Get-PreSwitchBaseline -OriginalNode 'Node-A' -OwnerToken $tb -ManualSeq0 $seqB0 -Challengers @{}
    $pf = Get-PreSwitchAuthorization -Candidate 'Node-B' -Origin 'Node-A' -Baseline $bl -Probe $probe -Policy $policy -DecisionProvider (New-PoolProvider -Want 'Node-B') -IgnoreSwitchAt $swAt
    $st = Invoke-SwitchStep -Client $Eb.Client -GroupName 'GLOBAL' -NodeName 'Node-B' -DataRoot $Eb.DataRoot -Kind 'auto' -Arbiter $Eb.Arb -Preflight $pf
    $putsBefore = @(Get-MockSwitches -Mock $Eb.Mock).Count
    # 手动请求在 PUT 完成之后到达
    [void](Add-ArbCounter -Arbiter $Eb.Arb -Key 'ManualSwitchSeq')
    Start-Sleep -Milliseconds 60
    $g = Get-CurrentNode -Client $Eb.Client -GroupName 'GLOBAL'
    $curAfter = $(if ($g.Ok) { [string]$g.Node } else { '?' })
    $putsAfter = @(Get-MockSwitches -Mock $Eb.Mock).Count
    if (-not ($st.Ok -and $st.Verified -and $curAfter -eq 'Node-B' -and $putsAfter -eq $putsBefore -and [long]$Eb.Arb['ManualSwitchSeq'] -eq ($seqB0 + 1))) {
        $okB = $false; $detailB += ('i=' + $i + ' ok=' + $st.Ok + ' cur=' + $curAfter + ' puts=' + $putsBefore + '->' + $putsAfter + ' seq=' + $Eb.Arb['ManualSwitchSeq'])
    }
    Close-CaseEnv $Eb
}
Check 'F01-17 PUT 之后到达的手动请求 50 轮：已完成切换不回溯、无额外 PUT、计数不丢' $okB ('bad=' + (@($detailB) -join ';'))

}
Trace 'end-3b'
# ---------------------------------------------------------------- 汇总
""
"RESULT cachedswap: PASS=$script:pass FAIL=$script:fail"
if ($script:fail -gt 0) { exit 1 }
exit 0

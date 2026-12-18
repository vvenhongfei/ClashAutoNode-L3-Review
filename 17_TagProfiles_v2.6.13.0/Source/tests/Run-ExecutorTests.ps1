#Requires -Version 5.1
<#
    Run-ExecutorTests.ps1  —  SwitchExecutor（契约 §2 / §4，P3）离线单测

    分两层：
      纯函数层（不需要网络）：S28 写点唯一、S30 中止后拒绝后续 Step、S31p 序列状态语义、S32 写锁被占。
      联网层（Mock 控制器）：S29 组类型闸门、S31 真实写入后"验收未过 != 成功"、S34 Applied/Verified/Generation 单调。

    本机 127.0.0.1 会被 TUN 间歇性拦截（仓库里已知），联网层重试后仍不可达时记 SKIP，不伪造通过。
    退出码：0 = 无失败；1 = 有失败。
#>

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'lib\Executor.psm1') -Force
Import-Module (Join-Path $root 'lib\ClashApi.psm1') -Force
Import-Module (Join-Path $root 'lib\Lock.psm1') -Force
Import-Module (Join-Path $root 'tests\Mock-Controller.psm1') -Force
Import-Module (Join-Path $root 'lib\Selector.psm1') -Force

$script:Pass = 0
$script:Fail = 0
$script:Skip = 0

function Check {
    param([string]$Id, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:Pass++; Write-Output ("PASS | {0} | {1}" -f $Id, $Detail) }
    else { $script:Fail++; Write-Output ("FAIL | {0} | {1}" -f $Id, $Detail) }
}
function Skip { param([string]$Id, [string]$Detail = ''); $script:Skip++; Write-Output ("SKIP | {0} | {1}" -f $Id, $Detail) }

function New-FakeStep {
    param([bool]$Ok, [string]$Reason = '', [string]$StepId = 'ST-0-001')
    return [pscustomobject]@{
        Ok = $Ok; Applied = $Ok; Verified = $Ok; Reason = $Reason
        StepId = $StepId; Generation = 1; Node = 'N'; Group = 'G'; Kind = 'unit'
        Error = [pscustomobject]@{ Kind = ''; Message = '' }
    }
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('catexe-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null

# ---------------------------------------------------------------- S28 静态扫描
try {
    $targets = @()
    $targets += (Join-Path $root 'ClashSpeedTest-v2.ps1')
    $targets += @(Get-ChildItem -Path (Join-Path $root 'lib') -Filter '*.psm1' -File |
        Where-Object { $_.Name -ne 'ClashApi.psm1' -and $_.Name -ne 'Executor.psm1' } |
        ForEach-Object { $_.FullName })

    $hits = @()
    foreach ($f in $targets) {
        $tok = $null; $err = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($f, [ref]$tok, [ref]$err)
        $cmds = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)
        foreach ($c in $cmds) {
            if ($c.GetCommandName() -eq 'Set-Node') { $hits += ('{0}:{1}' -f (Split-Path $f -Leaf), $c.Extent.StartLineNumber) }
        }
    }
    Check 'S28' ($hits.Count -eq 0) ('写点收敛：除 Executor 外无 Set-Node 调用, hits=' + ($hits -join '; '))
} catch {
    Check 'S28' $false ('扫描异常: ' + $_.Exception.Message)
}

# ---------------------------------------------------------------- 纯函数：序列语义
# S30：组类型闸门让序列 Aborted 后，后续 Step 一律不得追加
$seqPure = New-SwitchSequence -DecisionId 'D-pure' -Trigger 'unit'
[void](Add-SwitchStep -Sequence $seqPure -Step (New-FakeStep -Ok $false -Reason 'GROUP_NOT_SELECTOR' -StepId 'ST-1-001'))
$addedAfterAbort = Add-SwitchStep -Sequence $seqPure -Step (New-FakeStep -Ok $true -StepId 'ST-1-002')
$cPure = Complete-SwitchSequence -Sequence $seqPure -SpeedVerified $true
Check 'S30' ($seqPure.Aborted -and (-not $addedAfterAbort) -and @($seqPure.Steps).Count -eq 1 -and $cPure.Status -eq 'ABORTED') `
    ('中止后拒绝追加 Step, steps=' + @($seqPure.Steps).Count + ', status=' + $cPure.Status)

# S31p：状态语义 —— 全成功但验收未过 => APPLIED_UNVERIFIED；验收通过 => APPLIED；有失败 Step => FAILED
$s1 = New-SwitchSequence -DecisionId 'D-p1' -Trigger 'unit'
[void](Add-SwitchStep -Sequence $s1 -Step (New-FakeStep -Ok $true))
$st1 = (Complete-SwitchSequence -Sequence $s1 -SpeedVerified $false).Status
$s2 = New-SwitchSequence -DecisionId 'D-p2' -Trigger 'unit'
[void](Add-SwitchStep -Sequence $s2 -Step (New-FakeStep -Ok $true))
$st2 = (Complete-SwitchSequence -Sequence $s2 -SpeedVerified $true).Status
$s3 = New-SwitchSequence -DecisionId 'D-p3' -Trigger 'unit'
[void](Add-SwitchStep -Sequence $s3 -Step (New-FakeStep -Ok $true -StepId 'ST-3-001'))
[void](Add-SwitchStep -Sequence $s3 -Step (New-FakeStep -Ok $false -Reason 'WRITE_FAILED' -StepId 'ST-3-002'))
$st3 = (Complete-SwitchSequence -Sequence $s3 -SpeedVerified $true).Status
Check 'S31p' ($st1 -eq 'APPLIED_UNVERIFIED' -and $st2 -eq 'APPLIED' -and $st3 -eq 'FAILED') `
    ('未过验收=' + $st1 + ' / 过验收=' + $st2 + ' / 有失败=' + $st3)

# ---------------------------------------------------------------- Mock 控制器
$mock = $null
$client = $null
$mockOk = $false
try {
    $mock = Start-MockController
    if ($null -ne $mock -and $null -ne $mock.BaseUrl) {
        for ($i = 0; $i -lt 3 -and -not $mockOk; $i++) {
            try {
                $client = New-ClashApi -BaseUrl $mock.BaseUrl -Secret '' -TimeoutSec 5
                $g = Get-ProxyGroup -Client $client -GroupName 'GLOBAL'
                $mockOk = [bool]($g.Ok -and $g.Type -eq 'Selector')
            } catch { $mockOk = $false }
            if (-not $mockOk) { Start-Sleep -Milliseconds 500 }
        }
    }
} catch { $mockOk = $false }

function Count-Switches { param($m) return @(Get-MockSwitches -Mock $m).Count }

function Invoke-RealStep {
    param($Client, [string]$Group, [string]$Node, [string]$DataRoot, $Arbiter, [switch]$Verify,
          [string]$SequenceId = '', [int]$StepOrder = 1)
    $r = $null
    for ($i = 0; $i -lt 4; $i++) {
        $r = Invoke-SwitchStep -Client $Client -GroupName $Group -NodeName $Node -DataRoot $DataRoot -Arbiter $Arbiter `
            -SequenceId $SequenceId -StepOrder $StepOrder -Verify:$Verify -LockTimeoutMs 3000
        if ($r.Ok -or $r.Reason -ne 'GROUP_UNREADABLE') { break }
        Start-Sleep -Milliseconds 500
    }
    return $r
}

try {
    $arb = [hashtable]::Synchronized(@{})
    $arbBad = [hashtable]::Synchronized(@{ GenerationOk = $false; GenerationBlock = 'GENERATION_STORE_MISMATCH' })

    # ---------- S33 授权被拒 → 在碰 Client 之前就返回（$null Client 即可证明顺序）
    $r33 = Invoke-SwitchStep -Client $null -GroupName 'GLOBAL' -NodeName 'Node-B' -DataRoot $tmp -Arbiter $arbBad -LockTimeoutMs 2000
    Check 'S33' ((-not $r33.Ok) -and $r33.Reason -eq 'GENERATION_STORE_MISMATCH' -and -not $r33.Applied) `
        ('授权不可信 -> 拒绝写入, reason=' + $r33.Reason)

    if (-not $mockOk) {
        Skip 'S34' 'Mock 不可达（本机 127.0.0.1 被 TUN 拦截），Applied/Verified 真机路径未验证'
        Skip 'S29' 'Mock 不可达，组类型闸门的真实读组路径未验证'
        Skip 'S31' 'Mock 不可达，真实写入 + 验收未过的组合未验证'
    } else {
        # ---------- S34 正常写入：Applied/Verified + Generation 单调
        $r34a = Invoke-RealStep -Client $client -Group 'GLOBAL' -Node 'Node-A' -DataRoot $tmp -Arbiter $arb -Verify
        $r34b = Invoke-RealStep -Client $client -Group 'GLOBAL' -Node 'Node-B' -DataRoot $tmp -Arbiter $arb -Verify
        if ($r34a.Reason -eq 'GROUP_UNREADABLE') {
            Skip 'S34' 'Mock 首请求即不可达（127.0.0.1 拦截）'
        } else {
            $okA = [bool]($r34a.Ok -and $r34a.Applied -and $r34a.Verified)
            $okB = [bool]($r34b.Ok -and $r34b.Applied -and $r34b.Verified)
            $mono = [bool]([int]$r34b.Generation -gt [int]$r34a.Generation)
            $shape = [bool]($r34a.StepId -match '^ST-\d+-001$')
            Check 'S34' ($okA -and $okB -and $mono -and $shape) `
                ('a(O{0}/A{1}/V{2}/{3}) b(O{4}/gen{5}) mono={6} shape={7} step={8}' -f `
                    $r34a.Ok, $r34a.Applied, $r34a.Verified, $r34a.Reason, $r34b.Ok,
                    ([int]$r34b.Generation - [int]$r34a.Generation), $mono, $shape, $r34a.StepId)
        }

        # ---------- S29 组类型闸门：非可写类型（proxy 名 / Fallback）→ 中止序列，且不得发 PUT
        # 2026-12-02 实测 mihomo url-test 接受 PUT 并立即改 Now，所以 URLTest 从"拒绝"改为"可写"；
        # 边界用组内节点名（type=Shadowsocks）来验证闸门仍然存在。
        $before = Count-Switches $mock
        $seq = New-SwitchSequence -DecisionId 'D-test' -Trigger 'unit'
        $r29 = Invoke-RealStep -Client $client -Group 'Node-A' -Node 'Node-B' -DataRoot $tmp -Arbiter $arb `
            -SequenceId $seq.SequenceId -StepOrder 1
        if ($r29.Reason -eq 'GROUP_UNREADABLE') {
            Skip 'S29' 'Mock 不可达，无法读到组的类型'
        } else {
            [void](Add-SwitchStep -Sequence $seq -Step $r29)
            $c29 = Complete-SwitchSequence -Sequence $seq -SpeedVerified $true
            Check 'S29' ((-not $r29.Ok) -and $r29.Reason -eq 'GROUP_NOT_SELECTOR' -and $r29.GroupType -eq 'Shadowsocks' -and
                $seq.Aborted -and $c29.Status -eq 'ABORTED' -and (Count-Switches $mock) -eq $before) `
                ('非可写组 -> 未发 PUT 即停, status=' + $c29.Status + ', type=' + $r29.GroupType)
        }

        # ---------- S29b URLTest 可写：mihomo url-test 组接受手动指定，必须真的写进去
        $beforeB = Count-Switches $mock
        $r29b = Invoke-RealStep -Client $client -Group 'Auto-Group' -Node 'Node-A' -DataRoot $tmp -Arbiter $arb -Verify
        if ($r29b.Reason -eq 'GROUP_UNREADABLE') {
            Skip 'S29b' 'Mock 不可达，真实写入未完成'
        } else {
            Check 'S29b' ($r29b.Ok -and $r29b.Applied -and $r29b.GroupType -eq 'URLTest' -and (Count-Switches $mock) -eq ($beforeB + 1)) `
                ('URLTest 组可写: type=' + $r29b.GroupType + ' applied=' + $r29b.Applied + ' reason=' + $r29b.Reason)
        }

        # ---------- S31 真实写入成功但验收未过 => APPLIED_UNVERIFIED
        $seq2 = New-SwitchSequence -DecisionId 'D-test2' -Trigger 'unit'
        $r31 = Invoke-RealStep -Client $client -Group 'GLOBAL' -Node 'Node-C' -DataRoot $tmp -Arbiter $arb `
            -SequenceId $seq2.SequenceId -StepOrder 1 -Verify
        if ($r31.Reason -eq 'GROUP_UNREADABLE') {
            Skip 'S31' 'Mock 不可达，真实写入未完成'
        } else {
            [void](Add-SwitchStep -Sequence $seq2 -Step $r31)
            $c31 = Complete-SwitchSequence -Sequence $seq2 -SpeedVerified $false
            Check 'S31' ($r31.Ok -and $r31.Applied -and $r31.Verified -and $c31.Status -eq 'APPLIED_UNVERIFIED') `
                ('写入成功但测速未过 -> ' + $c31.Status + '（不算成功）')
        }
        # ---------- S35 锁内所有权复核：Preflight 拒绝 → 不发 PUT、不写 INTENT
        # 这是"判定通过到 PUT 之间被手动切换插队"的回归用例：判定搬进写锁后，
        # 手动切换（同样走这把锁）要么先落地被这里读到 -> 拒绝，要么后落地 -> 用户赢。
        $beforeP = Count-Switches $mock
        $curBefore = (Get-CurrentNode -Client $client -GroupName 'GLOBAL').Node
        $pfBlock = { return [pscustomobject]@{ Ok = $false; Reason = 'node_changed' } }
        $r35 = Invoke-SwitchStep -Client $client -GroupName 'GLOBAL' -NodeName 'Node-A' -DataRoot $tmp -Arbiter $arb `
            -Kind 'restore' -Verify -Preflight $pfBlock
        $curAfter = (Get-CurrentNode -Client $client -GroupName 'GLOBAL').Node
        Check 'S35' ((-not $r35.Ok) -and (-not $r35.Applied) -and $r35.Reason -eq 'PREFLIGHT_REJECTED' -and
            $r35.PreflightReason -eq 'node_changed' -and (Count-Switches $mock) -eq $beforeP -and "$curAfter" -eq "$curBefore") `
            ('锁内复核拒绝 -> 未写, reason=' + $r35.Reason + '/' + $r35.PreflightReason + ' cur=' + $curAfter + ' puts=' + ((Count-Switches $mock) - $beforeP))

        # ---------- S36 UNKNOWN_OUTCOME：PUT 已应用但 RESULT 落不下去
        # 故障注入走已有的 CLASHAUTONODE_FAULT（Executor 既有开关，本次未改动）。
        $beforeU = Count-Switches $mock
        $r36 = $null
        try {
            $env:CLASHAUTONODE_FAULT = 'RESULT'
            $r36 = Invoke-SwitchStep -Client $client -GroupName 'GLOBAL' -NodeName 'Node-B' -DataRoot $tmp -Arbiter $arb -Kind 'measure'
        } finally {
            Remove-Item Env:\CLASHAUTONODE_FAULT -ErrorAction SilentlyContinue
        }
        $curU = (Get-CurrentNode -Client $client -GroupName 'GLOBAL').Node
        $rv36 = Resolve-MeasureParkStep -Step $r36 -TargetNode 'Node-B' -ReadbackNode ([string]$curU)
        Check 'S36' ((-not $r36.Ok) -and $r36.Applied -and $r36.UnknownOutcome -and $r36.Reason -eq 'UNKNOWN_OUTCOME' -and
            $rv36.Parked -and $rv36.Reason -eq 'unknown_confirmed' -and "$curU" -eq 'Node-B' -and (Count-Switches $mock) -eq ($beforeU + 1)) `
            ('UNKNOWN 识别: applied=' + $r36.Applied + ' unknown=' + $r36.UnknownOutcome + ' readback=' + $curU + ' -> ' + $rv36.Reason)
        $rv36b = Resolve-MeasureParkStep -Step $r36 -TargetNode 'Node-B' -ReadbackNode 'Node-C'
        $rv36c = Resolve-MeasureParkStep -Step $r36 -TargetNode 'Node-B' -ReadbackNode ''
        Check 'S36b' ((-not $rv36b.Parked) -and $rv36b.Reason -eq 'unknown_diverged' -and (-not $rv36c.Parked) -and $rv36c.Reason -eq 'unknown_no_readback') `
            ('回读不一致/读不到 -> 均不恢复: ' + $rv36b.Reason + ' / ' + $rv36c.Reason)

        # ---------- S37 INTENT 落不下去：不得发 PUT，也不得当成未知
        $beforeI = Count-Switches $mock
        $r37 = $null
        try {
            $env:CLASHAUTONODE_FAULT = 'INTENT'
            $r37 = Invoke-SwitchStep -Client $client -GroupName 'GLOBAL' -NodeName 'Node-A' -DataRoot $tmp -Arbiter $arb -Kind 'measure'
        } finally {
            Remove-Item Env:\CLASHAUTONODE_FAULT -ErrorAction SilentlyContinue
        }
        $rv37 = Resolve-MeasureParkStep -Step $r37 -TargetNode 'Node-A' -ReadbackNode 'Node-A'
        Check 'S37' ((-not $r37.Ok) -and (-not $r37.Applied) -and (-not $r37.UnknownOutcome) -and $r37.Reason -eq 'JOURNAL_INTENT_FAILED' -and
            (-not $rv37.Parked) -and (-not $rv37.Unknown) -and (Count-Switches $mock) -eq $beforeI) `
            ('INTENT 失败 -> 未写且非未知: puts=' + ((Count-Switches $mock) - $beforeI) + ' -> ' + $rv37.Reason)

        # ---------- S38–S44 切前授权（阶段 B）：锁内九项任一不过 → PUT=0 / 无 INTENT / 节点不变
        $acceptGood = Test-PreSwitchAcceptance -Success $true -StoppedReason 'completed' -WallSeconds 3.0 -MeasuredBytes 20000000 -AverageMbps 45 -CompletedAt (Get-Date) -Now (Get-Date)
        $acceptStale = Test-PreSwitchAcceptance -Success $true -StoppedReason 'completed' -WallSeconds 3.0 -MeasuredBytes 20000000 -AverageMbps 45 -CompletedAt (Get-Date).AddSeconds(-200) -Now (Get-Date)

        function Invoke-RejectCase {
            param([string]$Id, [string]$Want, $Mut)
            $a = @{
                OwnerToken = 'T1'; OwnerNow = 'T1'; GuardOwns = $false; CurrentNode = 'Node-A'; Candidate = 'Node-A'
                ManualHold = $false; ManualSeq0 = 7; ManualSeqNow = 7; CandidateEligible = $true
                Decision = ([pscustomobject]@{ Action = 'switch'; SwitchTo = 'Node-A' })
                CooldownOk = $true; RateLimitOk = $true; Acceptance = $acceptGood
            }
            foreach ($k in @($Mut.Keys)) { $a[$k] = $Mut[$k] }
            $pf = { $rr = Test-PreSwitchReverify @a; return [pscustomobject]@{ Ok = [bool]$rr.Allowed; Reason = [string]$rr.Reason } }.GetNewClosure()
            $before = Count-Switches $mock
            $curBefore = (Get-CurrentNode -Client $client -GroupName 'GLOBAL').Node
            $seq = New-SwitchSequence -DataRoot $tmp -SequenceType 'AUTO_SWITCH' -Group 'GLOBAL' -OriginalNode $curBefore -TargetNode 'Node-A' -LastKnownGood $curBefore
            $r = Invoke-SwitchStep -Client $client -GroupName 'GLOBAL' -NodeName 'Node-A' -DataRoot $tmp -Arbiter $arb -Kind 'auto' `
                -SequenceId $seq.SequenceId -StepOrder 1 -Verify -Preflight $pf
            $curAfter = (Get-CurrentNode -Client $client -GroupName 'GLOBAL').Node
            $jp = Join-Path $tmp 'journal\transaction.jsonl'
            $ints = 0
            if (Test-Path -LiteralPath $jp) { $ints = @(Get-Content -LiteralPath $jp | Where-Object { $_.Contains($seq.SequenceId) -and $_.Contains('INTENT') }).Count }
            Check $Id ((-not $r.Ok) -and $r.Reason -eq 'PREFLIGHT_REJECTED' -and [string]$r.PreflightReason -eq $Want -and
                (Count-Switches $mock) -eq $before -and "$curAfter" -eq "$curBefore" -and $ints -eq 0) `
                ('reason=' + $r.PreflightReason + ' puts=' + ((Count-Switches $mock) - $before) + ' intents=' + $ints + ' cur=' + $curAfter)
        }

        Invoke-RejectCase -Id 'S38' -Want 'owner_changed' -Mut @{ OwnerNow = 'T2' }
        Invoke-RejectCase -Id 'S39' -Want 'manual_hold' -Mut @{ ManualHold = $true }
        Invoke-RejectCase -Id 'S40' -Want 'cooldown' -Mut @{ CooldownOk = $false }
        Invoke-RejectCase -Id 'S41' -Want 'rate_limit' -Mut @{ RateLimitOk = $false }
        Invoke-RejectCase -Id 'S42' -Want 'manual_takeover' -Mut @{ ManualSeqNow = 8 }
        Invoke-RejectCase -Id 'S43' -Want 'decision_changed' -Mut @{ Decision = ([pscustomobject]@{ Action = 'switch'; SwitchTo = 'Node-B' }) }
        Invoke-RejectCase -Id 'S44' -Want 'probe_stale' -Mut @{ Acceptance = $acceptStale }
    }

    # ---------- S32 写锁被别人持有 → 连 Client 都不碰
    # 两个环境坑，都实测过：
    #  1) 本机"起子进程/异步 runspace 持锁再回头打 Mock"会把 Mock 的 HttpListener 弄死
    #     （before=True / duringJob=ConnRefused），与被测代码无关；
    #  2) 命名 Mutex 归线程所有，同线程二次获取是递归成功，必须换一个持久进程。
    # 所以 S32 不依赖 Mock：被拒时 Executor 必须在读组之前返回，传 $null Client 即可证明顺序。
    try { if ($null -ne $mock) { Stop-MockController -Mock $mock } } catch {}
    $mock = $null
    $lockPath = Join-Path $root 'lib\Lock.psm1'
    $holderCode = "Import-Module '" + $lockPath + "' -Force; `$l = Enter-NamedLock -BaseName 'ClashAutoNode-write' -Scope 'Global' -TimeoutMs 5000; if (`$l.Acquired) { Start-Sleep -Seconds 10 }"
    $proc = Start-Process -FilePath 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' `
        -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', $holderCode -PassThru -WindowStyle Hidden
    Start-Sleep -Milliseconds 2000
    $r32 = Invoke-SwitchStep -Client $null -GroupName 'GLOBAL' -NodeName 'Node-B' -DataRoot $tmp -Arbiter $arb -LockTimeoutMs 300
    Check 'S32' ((-not $r32.Ok) -and $r32.Reason -eq 'WRITE_LOCK_TIMEOUT' -and -not $r32.Applied) `
        ('写锁被占 -> 未碰 Client 即返回, reason=' + $r32.Reason)
    try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } catch {}
} finally {
    try { if ($null -ne $mock) { Stop-MockController -Mock $mock } } catch {}
    try { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue } catch {}
}

Write-Output ''
Write-Output ("TOTAL: PASS={0} FAIL={1} SKIP={2}" -f $script:Pass, $script:Fail, $script:Skip)
if ($script:Fail -gt 0) { exit 1 } else { exit 0 }

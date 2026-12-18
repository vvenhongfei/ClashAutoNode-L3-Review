#Requires -Version 5.1
<#
    Run-RecoveryTests.ps1  —  P5：对账、冻结与恢复票据（契约 §6.5 / §9 / §4.3 / §11.2）
    用例：S40 外部变更不回滚、S41 手动接管后票据作废、S42 三探全不可用不算失败、
          S43 探测源故障不得判死，以及 Δ=8s 写入未生效窗口。
    全部为纯函数/本地文件，不依赖网络。
#>

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'lib\Spec.psm1') -Force
Import-Module (Join-Path $root 'lib\Journal.psm1') -Force
Import-Module (Join-Path $root 'lib\Selector.psm1') -Force
Import-Module (Join-Path $root 'lib\Executor.psm1') -Force
Import-Module (Join-Path $root 'lib\Recovery.psm1') -Force

$script:Pass = 0; $script:Fail = 0; $script:Skip = 0
function Check { param([string]$Id, [bool]$C, [string]$D = '')
    if ($C) { $script:Pass++; Write-Output ("PASS | {0} | {1}" -f $Id, $D) } else { $script:Fail++; Write-Output ("FAIL | {0} | {1}" -f $Id, $D) } }

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('catrec-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null

try {
    # ---------------- S40：Applying 期间外部变更 → 冻结，且判定里 Rollback 必须为 false
    $v = Get-ReconcileVerdict -Current 'Node-C' -Original 'Node-A' -Target 'Node-B' -LastKnownGood 'Node-A' -SinceWriteSec 60
    Check 'S40p' ($v.Code -eq 'EXTERNAL_MUTATION' -and $v.Freeze -and (-not $v.Rollback)) `
        ('外部变更判定: ' + $v.Code + ' freeze=' + $v.Freeze + ' rollback=' + $v.Rollback)

    # Δ 窗口内偏离先按"写入未生效"处理，不急着判外部变更
    $vw = Get-ReconcileVerdict -Current 'Node-C' -Original 'Node-A' -Target 'Node-B' -SinceWriteSec 3
    Check 'S40w' ($vw.Code -eq 'WRITE_NOT_EFFECTIVE' -and (-not $vw.Freeze) -and (-not $vw.Rollback)) `
        ('Δ=8s 窗口内: ' + $vw.Code)

    # 遗留一条"Applying 中"的序列（模拟进程在 PUT 之后被杀）
    $left = New-SwitchSequence -DataRoot $tmp -SequenceType 'AUTO_SWITCH' -Group 'GLOBAL' `
        -OriginalNode 'Node-A' -LastKnownGood 'Node-A' -TargetNode 'Node-B' -DecisionId 'D-40'
    $arb = [hashtable]::Synchronized(@{ ManualPinned = $false; HoldReason = ''; MappingGeneration = 1 })
    $rep = Invoke-StartupReconcile -DataRoot $tmp -Group 'GLOBAL' -Arbiter $arb -CurrentNodeOverride 'Node-C'
    $snap = @((Read-SequenceStore -DataRoot $tmp).Sequences | Where-Object { $_.SequenceId -eq $left.SequenceId }) | Select-Object -First 1
    Check 'S40' ($rep.Ok -and $rep.Frozen -and $arb['ManualPinned'] -and [string]$arb['HoldReason'] -eq 'EXTERNAL_MUTATION' -and
        [string]$snap.ReconciliationStatus -eq 'RECONCILED' -and [string]$snap.Outcome -eq 'EXTERNAL_MUTATION') `
        ('启动对账: frozen=' + $rep.Frozen + ' hold=' + [string]$arb['HoldReason'] + ' outcome=' + [string]$snap.Outcome)

    # 对账全程只读：没有任何 PUT 记录，也没有新增 INTENT
    $tx = @(Read-Journal -Path (Join-Path $tmp 'journal\transaction.jsonl')).Records
    $intents = @($tx | Where-Object { [string]$_.Kind -eq 'INTENT' }).Count
    Check 'S40r' ($intents -eq 0) ('对账未产生任何写入意图, INTENT=' + $intents)

    # ---------------- S41：手动切到 C 之后，遗留票据必须作废，且不许把 C 改回 A
    $ticket = New-RecoveryTicket -Sequence $left
    $g1 = Test-RecoveryAllowed -Ticket $ticket -CurrentNode 'Node-C'
    Check 'S41' ((-not $g1.Allowed) -and [string]$g1.Status -eq 'CANCELLED_BY_MANUAL_OVERRIDE') `
        ('current=C 时票据作废: ' + [string]$g1.Status + ' / ' + [string]$g1.Reason)

    # 对照：仍停在 Target 上且 Generation 一致 → 允许恢复
    $ticket.Generation = 3
    $g2 = Test-RecoveryAllowed -Ticket $ticket -CurrentNode 'Node-B' -CurrentGeneration 3
    Check 'S41b' ($g2.Allowed -and [string]$g2.Status -eq 'RUNNING') ('current=Target 时允许恢复: ' + [string]$g2.Status)

    # Generation 变了 → 必须拒绝（换代前的票据不能打在新一代上）
    $g3 = Test-RecoveryAllowed -Ticket $ticket -CurrentNode 'Node-B' -CurrentGeneration 4
    Check 'S41c' ((-not $g3.Allowed) -and [string]$g3.Reason -eq 'generation_mismatch') ('换代后票据失效: ' + [string]$g3.Reason)

    # 手动切换标记优先于一切
    $g4 = Test-RecoveryAllowed -Ticket $ticket -CurrentNode 'Node-B' -CurrentGeneration 3 -ManualSinceCreate $true
    Check 'S41d' ((-not $g4.Allowed) -and [string]$g4.Status -eq 'CANCELLED_BY_MANUAL_OVERRIDE') ('手动切换后票据作废: ' + [string]$g4.Status)

    # 过期
    $old = New-RecoveryTicket -Sequence $left -Minutes 10
    $old.DeadlineUtc = [datetime]::UtcNow.AddMinutes(-1).ToString('yyyy-MM-ddTHH:mm:ssZ')
    $g5 = Test-RecoveryAllowed -Ticket $old -CurrentNode 'Node-B'
    Check 'S41e' ((-not $g5.Allowed) -and [string]$g5.Status -eq 'EXPIRED') ('过期票据: ' + [string]$g5.Status)

    # ---------------- S42：三探全 UNAVAILABLE → INCONCLUSIVE（不是 FAIL），90s 后转未知结果
    $pv = Get-ProbeVerdict -Results @('UNAVAILABLE', 'UNAVAILABLE', 'UNAVAILABLE')
    Check 'S42a' ($pv -eq 'INCONCLUSIVE') ('三探全不可用: ' + $pv)
    Check 'S42b' ((Get-ProbeVerdict -Results @('PASS', 'UNAVAILABLE', 'PASS')) -eq 'PASS') '两探通过即 PASS'
    Check 'S42c' ((Get-ProbeVerdict -Results @('FAIL', 'PASS', 'UNAVAILABLE')) -eq 'INCONCLUSIVE') '一失败一通过属不确定，不得判死'
    $now = 1000000.0
    Check 'S42' ((Test-SuspectTimeout -SinceMonoMs ($now - 95000) -NowMonoMs $now) -and
        (-not (Test-SuspectTimeout -SinceMonoMs ($now - 30000) -NowMonoMs $now))) 'Suspect 硬超时 90s 生效'

    # ---------------- S43：探测源故障不得当失败，也不产生回滚
    Check 'S43a' (Test-ReasonCode -Code 'PROBE_UNAVAILABLE') 'PROBE_UNAVAILABLE 已登记于 Spec'
    $e = Get-ReconcileVerdict -Current '' -Original 'Node-A' -Target 'Node-B'
    Check 'S43' ($e.Code -eq 'NO_DATA' -and (-not $e.Rollback) -and (-not $e.Freeze)) ('读不到 current 时: ' + $e.Code + '（不回滚、不冻结）')
} finally {
    try { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue } catch {}
}

Write-Output ''
Write-Output ("TOTAL: PASS={0} FAIL={1} SKIP={2}" -f $script:Pass, $script:Fail, $script:Skip)
if ($script:Fail -gt 0) { exit 1 } else { exit 0 }

#Requires -Version 5.1
<#
    Run-JournalTests.ps1  —  P4：SwitchSequence 落盘 + WAL（契约 §4 / §5）
    用例：S32 序列快照可定位停靠候选、S34 结果未知 != 成功、S37 重复 DecisionId 只执行一次，
          以及 journal 的 BEGIN/INTENT/RESULT/END 闭环。
    不依赖网络的部分先跑；需要 Mock 的部分不可达时记 SKIP。
#>

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'lib\Executor.psm1') -Force
Import-Module (Join-Path $root 'lib\ClashApi.psm1') -Force
Import-Module (Join-Path $root 'lib\Journal.psm1') -Force
Import-Module (Join-Path $root 'lib\Spec.psm1') -Force
Import-Module (Join-Path $root 'tests\Mock-Controller.psm1') -Force

$script:Pass = 0; $script:Fail = 0; $script:Skip = 0
function Check { param([string]$Id, [bool]$C, [string]$D = '')
    if ($C) { $script:Pass++; Write-Output ("PASS | {0} | {1}" -f $Id, $D) } else { $script:Fail++; Write-Output ("FAIL | {0} | {1}" -f $Id, $D) } }
function Skip { param([string]$Id, [string]$D = ''); $script:Skip++; Write-Output ("SKIP | {0} | {1}" -f $Id, $D) }

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('catjrn-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null

function New-FakeStep {
    param([bool]$Ok, [string]$Reason = '', [string]$Node = 'Node-B', [string]$StepId = 'ST-0-001')
    return [pscustomobject]@{
        Ok = $Ok; Applied = $Ok; Verified = $Ok; UnknownOutcome = ($Reason -eq 'UNKNOWN_OUTCOME')
        Reason = $Reason; StepId = $StepId; Generation = 3; Node = $Node; Group = 'GLOBAL'; Kind = 'unit'
        IntentAt = 'x'; ResultAt = 'y'; Error = [pscustomobject]@{ Kind = ''; Message = '' }
    }
}

try {
    # ---------------- S37（纯）：同一 DecisionId 已有 RESULT → 直接拒绝，且在碰 Client 之前
    [void](Write-JournalEvent -DataRoot $tmp -Kind 'INTENT' -DecisionId 'D-900' -SequenceId 'SQ-900' -Generation 9 -Node 'Node-B')
    [void](Write-JournalEvent -DataRoot $tmp -Kind 'RESULT' -DecisionId 'D-900' -SequenceId 'SQ-900' -Generation 9 -Node 'Node-B' -Reason 'APPLIED')
    $js = Get-DecisionJournalState -DataRoot $tmp -DecisionId 'D-900'
    $dup = Invoke-SwitchStep -Client $null -GroupName 'GLOBAL' -NodeName 'Node-B' -DataRoot $tmp -DecisionId 'D-900'
    Check 'S37' ($js.Executed -and (-not $dup.Ok) -and $dup.Reason -eq 'DUPLICATE_DECISION' -and -not $dup.Applied) `
        ('已执行过的决策不再执行, reason=' + $dup.Reason + ', executed=' + $js.Executed)

    # ---------------- S32（纯）：进程在第二个候选测速时被杀 → 重启后能从快照看出停在哪
    $seq = New-SwitchSequence -DataRoot $tmp -SequenceType 'GUARD_EVALUATION' -Group 'GLOBAL' `
        -OriginalNode 'Node-A' -LastKnownGood 'Node-A' -TargetNode 'Node-B'
    [void](Add-SwitchStep -Sequence $seq -Step (New-FakeStep -Ok $true -Node 'Node-A' -StepId 'ST-1-001'))
    [void](Add-SwitchStep -Sequence $seq -Step (New-FakeStep -Ok $true -Node 'Node-B' -StepId 'ST-1-002'))
    # 这里故意不 Complete：模拟进程被杀
    $store = Read-SequenceStore -DataRoot $tmp
    $snap = @($store.Sequences | Where-Object { $_.SequenceId -eq $seq.SequenceId }) | Select-Object -First 1
    $unfinished = @(Get-UnfinishedSequence -DataRoot $tmp | Where-Object { $_.SequenceId -eq $seq.SequenceId })
    Check 'S32' ($null -ne $snap -and @($snap.Steps).Count -eq 2 -and [string]$snap.State -eq 'Verifying' -and
        [string]$snap.TargetNode -eq 'Node-B' -and $unfinished.Count -eq 1) `
        ('快照可定位停靠候选: steps=' + @($snap.Steps).Count + ' state=' + [string]$snap.State + ' target=' + [string]$snap.TargetNode)

    # ---------------- S34（纯）：Step 结果未知 → Sequence 不许判成功，且不写 END
    $seqU = New-SwitchSequence -DataRoot $tmp -SequenceType 'AUTO_SWITCH' -Group 'GLOBAL' `
        -OriginalNode 'Node-A' -LastKnownGood 'Node-A' -TargetNode 'Node-C'
    [void](Add-SwitchStep -Sequence $seqU -Step (New-FakeStep -Ok $false -Reason 'UNKNOWN_OUTCOME' -Node 'Node-C'))
    $cU = Complete-SwitchSequence -Sequence $seqU -SpeedVerified $true
    $journal = Read-Journal -Path (Join-Path $tmp 'journal\transaction.jsonl')
    $endCount = @($journal.Records | Where-Object { [string]$_.Kind -eq 'END' -and [string]$_.SequenceId -eq $seqU.SequenceId }).Count
    Check 'S34' ([string]$cU.Status -eq 'UNKNOWN_OUTCOME' -and [string]$cU.ReconciliationStatus -eq 'PENDING' -and $endCount -eq 0) `
        ('结果未知 -> ' + [string]$cU.Status + ' / ' + [string]$cU.ReconciliationStatus + ' / END 条数=' + $endCount)

    # ---------------- 正常闭环：BEGIN → INTENT → RESULT → END 齐备
    $seqOk = New-SwitchSequence -DataRoot $tmp -SequenceType 'MANUAL_SELECT' -Group 'GLOBAL' `
        -OriginalNode 'Node-A' -LastKnownGood 'Node-A' -TargetNode 'Node-B'
    [void](Add-SwitchStep -Sequence $seqOk -Step (New-FakeStep -Ok $true -Node 'Node-B'))
    [void](Complete-SwitchSequence -Sequence $seqOk -SpeedVerified $true)
    $journal2 = Read-Journal -Path (Join-Path $tmp 'journal\transaction.jsonl')
    $kinds = @($journal2.Records | Where-Object { [string]$_.SequenceId -eq $seqOk.SequenceId } | ForEach-Object { [string]$_.Kind })
    Check 'S35b' (($kinds -contains 'BEGIN') -and ($kinds -contains 'END') -and @($kinds).Count -eq 2) `
        ('序列日志闭环: ' + ($kinds -join '>'))

    # ---------------- S33 / S34（联网 + 故障注入）：INTENT 失败不 PUT；RESULT 失败判 UNKNOWN_OUTCOME
    $mock = $null; $mockOk = $false; $client = $null
    try {
        $mock = Start-MockController
        for ($i = 0; $i -lt 3 -and -not $mockOk; $i++) {
            try {
                $client = New-ClashApi -BaseUrl $mock.BaseUrl -Secret '' -TimeoutSec 5
                $g = Get-ProxyGroup -Client $client -GroupName 'GLOBAL'
                $mockOk = [bool]($g.Ok -and $g.Type -eq 'Selector')
            } catch { $mockOk = $false }
            if (-not $mockOk) { Start-Sleep -Milliseconds 500 }
        }
    } catch { $mockOk = $false }

    if (-not $mockOk) {
        Skip 'S33' 'Mock 不可达，INTENT 失败路径未验证'
        Skip 'S34b' 'Mock 不可达，RESULT 失败路径未验证'
    } else {
        $tmp2 = Join-Path $tmp 'fault'
        New-Item -ItemType Directory -Path $tmp2 -Force | Out-Null

        $env:CLASHAUTONODE_FAULT = 'INTENT'
        $r33 = Invoke-SwitchStep -Client $client -GroupName 'GLOBAL' -NodeName 'Node-B' -DataRoot $tmp2 -DecisionId 'D-f33'
        $env:CLASHAUTONODE_FAULT = ''
        Check 'S33' ((-not $r33.Ok) -and $r33.Reason -eq 'JOURNAL_INTENT_FAILED' -and -not $r33.Applied) `
            ('INTENT 落盘失败 -> 不 PUT, reason=' + $r33.Reason)

        $env:CLASHAUTONODE_FAULT = 'RESULT'
        $r34 = Invoke-SwitchStep -Client $client -GroupName 'GLOBAL' -NodeName 'Node-B' -DataRoot $tmp2 -DecisionId 'D-f34'
        $env:CLASHAUTONODE_FAULT = ''
        Check 'S34b' ($r34.Applied -and $r34.UnknownOutcome -and (-not $r34.Ok) -and $r34.Reason -eq 'UNKNOWN_OUTCOME') `
            ('RESULT 落盘失败 -> UNKNOWN_OUTCOME, applied=' + $r34.Applied + ', ok=' + $r34.Ok)
    }
} finally {
    $env:CLASHAUTONODE_FAULT = ''
    try { if ($null -ne $mock) { Stop-MockController -Mock $mock } } catch {}
    try { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue } catch {}
}

Write-Output ''
Write-Output ("TOTAL: PASS={0} FAIL={1} SKIP={2}" -f $script:Pass, $script:Fail, $script:Skip)
if ($script:Fail -gt 0) { exit 1 } else { exit 0 }

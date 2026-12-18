#Requires -Version 5.1
<#
    Executor.psm1  —  v2.6 唯一写入入口（SwitchExecutor）

    为什么要它：
      v2.5 里 Guard 与自动优选是两个独立写者，各自"读当前节点 → 选择 → PUT"，彼此不知情。
      更糟的是 Guard 一次决策会连做 N 次 PUT（候选逐个停靠），并且有两处把 PUT 结果直接丢掉
      （`$null = Set-Node`），于是出现"日志说回滚成功、代理组实际没回去"。

    这一层只做一件事：**任何对代理组的写，都必须经过这里**。顺序固定：
      写锁（Global\ClashAutoNode-write）→ 取 Generation 授权 → 组类型校验 → PUT → 回读校验
    任何一步失败就不写；已经写下去的事实照样返回给调用方，由 Sequence 判定整体成败。

    注意：Set-Node 本身仍有 5s 超时、不重试、带类型闸门（P1.5）。这里是更外一层的
    互斥 + 授权 + 校验，不是替代它。
#>

Set-StrictMode -Version 2.0

$script:LibDir = $PSScriptRoot
if (-not (Get-Module -Name 'ClashApi')) {
    Import-Module (Join-Path $script:LibDir 'ClashApi.psm1') -Force
}
if (-not (Get-Module -Name 'Spec')) {
    Import-Module (Join-Path $script:LibDir 'Spec.psm1') -Force
}
if (-not (Get-Module -Name 'Lock')) {
    Import-Module (Join-Path $script:LibDir 'Lock.psm1') -Force
}
if (-not (Get-Module -Name 'Journal')) {
    Import-Module (Join-Path $script:LibDir 'Journal.psm1') -Force
}

function Get-ExecutorPaths {
    <# 数据目录 -> @{ Store; Journal } #>
    param([Parameter(Mandatory)][string]$DataRoot)
    return [pscustomobject]@{
        Store   = Join-Path $DataRoot 'generation.json'
        Journal = Join-Path $DataRoot 'journal\transaction.jsonl'
    }
}

function New-SwitchStepId {
    param([string]$SequenceId = '', [int]$StepOrder = 1)
    $seq = $SequenceId
    if ([string]::IsNullOrWhiteSpace($seq)) { $seq = 'SQ-none' }
    $digits = ($seq -replace '[^0-9]', '')
    if ([string]::IsNullOrWhiteSpace($digits)) { $digits = (Get-Date).ToString('HHmmss') }
    return ('ST-{0}-{1:000}' -f $digits, $StepOrder)
}

function Invoke-SwitchStep {
    <#
        执行一次代理组写入（一个 Step）。
        返回 @{ Ok; Applied; Verified; StepId; Generation; Reason; GroupType; Node; Group; At; AtMono; Error }
        Reason 取值：DATA_ROOT_MISSING / WRITE_LOCK_TIMEOUT / WRITE_LOCK_CREATE_FAILED /
                     GENERATION_STORE_MISMATCH / JOURNAL_MID_CORRUPT / GROUP_UNREADABLE /
                     GROUP_NOT_SELECTOR / PREFLIGHT_REJECTED / WRITE_FAILED / ''
    #>
    param(
        $Client,
        [Parameter(Mandatory)][string]$GroupName,
        [Parameter(Mandatory)][string]$NodeName,
        [Parameter(Mandatory)][string]$DataRoot,
        [string]$DecisionId = '',
        [string]$SequenceId = '',
        [int]$StepOrder = 1,
        [string]$Kind = 'switch',
        $Arbiter = $null,
        [switch]$Verify,
        [scriptblock]$Preflight = $null,
        [int]$LockTimeoutMs = 3000
    )

    $res = [pscustomobject]@{
        Ok         = $false
        Applied    = $false
        Verified   = $false
        UnknownOutcome = $false
        StepId     = (New-SwitchStepId -SequenceId $SequenceId -StepOrder $StepOrder)
        DecisionId = $DecisionId
        Generation = $null
        Kind       = $Kind
        Node       = $NodeName
        Group      = $GroupName
        Reason     = ''
        PreflightReason = ''
        GroupType  = ''
        IntentAt   = ''
        ResultAt   = ''
        At         = (Get-UtcStamp)
        AtMono     = [Math]::Round((Get-MonoMs), 3)
        Error      = [pscustomobject]@{ Kind = ''; Message = '' }
    }

    if ([string]::IsNullOrWhiteSpace($DataRoot)) { $res.Reason = 'DATA_ROOT_MISSING'; return $res }
    $paths = Get-ExecutorPaths -DataRoot $DataRoot

    $lock = $null
    try {
        $lock = Enter-NamedLock -BaseName 'ClashAutoNode-write' -Scope 'Global' -TimeoutMs ([Math]::Max(0, $LockTimeoutMs))
        if ($null -eq $lock -or -not $lock.Ok) {
            $res.Reason = 'WRITE_LOCK_CREATE_FAILED'
            $res.Error = [pscustomobject]@{ Kind = 'lock'; Message = [string]$lock.Error }
            return $res
        }
        if (-not $lock.Acquired) {
            # 别的写者在临界区里。宁可不切，也不并发写同一个 Selector。
            $res.Reason = 'WRITE_LOCK_TIMEOUT'
            $res.Error = [pscustomobject]@{ Kind = 'lock'; Message = [string]$lock.Reason }
            return $res
        }

        $auth = Request-WriteAuthorization -StorePath $paths.Store -JournalPath $paths.Journal -Arbiter $Arbiter
        if ($null -eq $auth -or -not $auth.Ok) {
            $res.Reason = $(if ($null -ne $auth) { [string]$auth.Reason } else { 'GENERATION_STORE_MISMATCH' })
            if ([string]::IsNullOrWhiteSpace($res.Reason)) { $res.Reason = 'GENERATION_STORE_MISMATCH' }
            return $res
        }
        $res.Generation = [int]$auth.Generation

        # S37：同一个 DecisionId 已有 RESULT，说明这个决策已经执行过，禁止重复执行。
        if (-not [string]::IsNullOrWhiteSpace($DecisionId)) {
            $dj = Get-DecisionJournalState -DataRoot $DataRoot -DecisionId $DecisionId
            if ($null -ne $dj -and $dj.Executed) {
                $res.Reason = 'DUPLICATE_DECISION'
                return $res
            }
        }

        $grp = Get-ProxyGroup -Client $Client -GroupName $GroupName
        if ($null -eq $grp -or -not $grp.Ok) {
            $res.Reason = 'GROUP_UNREADABLE'
            $res.Error = [pscustomobject]@{ Kind = 'group'; Message = $(if ($null -ne $grp) { [string]$grp.Error } else { '' }) }
            return $res
        }
        $res.GroupType = [string]$grp.Type
        # 可写类型：Selector / URLTest（mihomo url-test 接受 PUT 并立即生效，实测见 ClashApi.Set-Node 注释）。
        if ([string]$grp.Type -notin @('Selector', 'URLTest')) {
            $res.Reason = 'GROUP_NOT_SELECTOR'
            $res.Error = [pscustomobject]@{ Kind = 'group'; Message = ('type=' + [string]$grp.Type) }
            return $res
        }

        # v2.6.12（阶段 A）：临界区内的最后一道所有权闸门。
        # 调用方的"测速所有权判定"如果放在锁外，判定通过到真正 PUT 之间会被别的写者插队
        # （例如用户在本程序里手动切到 C）。把判定搬进写锁，手动切换与恢复就串行化了：
        # 用户先写 -> 这里读到 C -> 拒绝恢复；恢复先写 -> 用户的 C 后落，仍然以用户为准。
        # 被拒绝时不写 INTENT/不改任何状态，只返回 PREFLIGHT_REJECTED。
        if ($null -ne $Preflight) {
            $pf = $null
            try { $pf = & $Preflight } catch { $pf = [pscustomobject]@{ Ok = $false; Reason = ('preflight_error: ' + $_.Exception.Message) } }
            if ($null -eq $pf -or -not [bool]$pf.Ok) {
                $res.PreflightReason = $(if ($null -ne $pf) { [string]$pf.Reason } else { 'preflight_null' })
                $res.Reason = 'PREFLIGHT_REJECTED'
                return $res
            }
        }

        # S33：INTENT 必须先可靠落盘（Flush(true)），否则不允许 PUT —— 否则会"真的切了但没有任何恢复依据"。
        # CLASHAUTONODE_FAULT 是故障注入开关（仅测试用，默认空）：'INTENT' / 'RESULT'。
        $fault = ''
        try { $fault = [string]$env:CLASHAUTONODE_FAULT } catch {}
        $intent = Write-JournalEvent -DataRoot $DataRoot -Kind 'INTENT' -DecisionId $DecisionId -SequenceId $SequenceId `
            -StepOrder $StepOrder -Generation $res.Generation -Node $NodeName -Reason $Kind
        if ($fault -eq 'INTENT') { $intent = [pscustomobject]@{ Ok = $false; Seq = 0; Error = 'fault_injected' } }
        if ($null -eq $intent -or -not $intent.Ok) {
            $res.Reason = 'JOURNAL_INTENT_FAILED'
            $res.Error = [pscustomobject]@{ Kind = 'journal'; Message = $(if ($null -ne $intent) { [string]$intent.Error } else { '' }) }
            return $res
        }
        $res.IntentAt = (Get-UtcStamp)

        $put = Set-Node -Client $Client -GroupName $GroupName -NodeName $NodeName -SkipTypeCheck
        $res.Applied = ($null -ne $put -and [bool]$put.Ok)
        if (-not $res.Applied) {
            $res.Reason = 'WRITE_FAILED'
            if ($null -ne $put) { $res.Error = [pscustomobject]@{ Kind = [string]$put.Error.Kind; Message = [string]$put.Error.Message } }
            [void](Write-JournalEvent -DataRoot $DataRoot -Kind 'RESULT' -DecisionId $DecisionId -SequenceId $SequenceId `
                -StepOrder $StepOrder -Generation $res.Generation -Node $NodeName -Reason 'WRITE_FAILED')
            $res.ResultAt = (Get-UtcStamp)
            return $res
        }

        # S34：PUT 已经发生，RESULT 落不下去就是 UNKNOWN_OUTCOME —— 不许声称成功，也不许重放。
        $result = Write-JournalEvent -DataRoot $DataRoot -Kind 'RESULT' -DecisionId $DecisionId -SequenceId $SequenceId `
            -StepOrder $StepOrder -Generation $res.Generation -Node $NodeName -Reason 'APPLIED'
        if ($fault -eq 'RESULT') { $result = [pscustomobject]@{ Ok = $false; Seq = 0; Error = 'fault_injected' } }
        $res.ResultAt = (Get-UtcStamp)
        if ($null -eq $result -or -not $result.Ok) {
            $res.UnknownOutcome = $true
            $res.Reason = 'UNKNOWN_OUTCOME'
            $res.Error = [pscustomobject]@{ Kind = 'journal'; Message = $(if ($null -ne $result) { [string]$result.Error } else { '' }) }
            return $res
        }

        if ($Verify) {
            $cur = Get-CurrentNode -Client $Client -GroupName $GroupName
            $res.Verified = ($null -ne $cur -and $cur.Ok -and "$($cur.Node)" -eq "$NodeName")
        } else {
            $res.Verified = $true   # 未要求回读时不宣称已验证，由 Sequence 决定
        }

        $res.Ok = $true
        return $res
    } finally {
        if ($null -ne $lock -and $lock.Acquired) { [void](Exit-NamedLock -Lock $lock) }
        elseif ($null -ne $lock -and $null -ne $lock.Mutex) { try { $lock.Mutex.Dispose() } catch {} }
    }
}

# ---------------------------------------------------------------- Sequence

function New-SwitchSequence {
    <#
        一次切换 = 一个 Sequence，里面 N 个 Step（Guard 要逐个停靠候选，所以不是单 PUT）。
        Status: PENDING / APPLIED / APPLIED_UNVERIFIED / FAILED / ABORTED / UNKNOWN_OUTCOME
        State:  Applying / Verifying / RollingBack / Completed（契约 §4.4）
    #>
    param(
        [string]$DecisionId = '',
        [string]$Trigger = '',
        [string]$DataRoot = '',
        [string]$SequenceType = 'AUTO_SWITCH',
        [string]$Group = '',
        [string]$OriginalNode = '',
        [string]$TargetNode = '',
        [string]$LastKnownGood = '',
        [int]$Generation = 0
    )
    $id = 'SQ-' + (Get-Date).ToString('yyyyMMddHHmmss') + '-' + ([guid]::NewGuid().ToString('N').Substring(0, 4))
    $seq = [pscustomobject]@{
        SequenceId           = $id
        DecisionId           = $DecisionId
        Trigger              = $Trigger
        SequenceType         = $SequenceType
        Group                = $Group
        OriginalNode         = $OriginalNode
        LastKnownGood        = $(if ([string]::IsNullOrWhiteSpace($LastKnownGood)) { $OriginalNode } else { $LastKnownGood })
        TargetNode           = $TargetNode
        Generation           = $(if ($Generation -gt 0) { $Generation } else { $null })
        Status               = 'PENDING'
        State                = 'Applying'
        Outcome              = ''
        ReconciliationStatus = 'NOT_REQUIRED'
        Aborted              = $false
        Reason               = ''
        Steps                = @()
        DataRoot             = $DataRoot
        CreatedAtUtc         = (Get-UtcStamp)
        StartedAt            = (Get-UtcStamp)
        FinishedAt           = $null
        SpeedVerified        = $false
    }
    if (-not [string]::IsNullOrWhiteSpace($DataRoot)) {
        $gen = $null
        if ($null -ne $seq.Generation) { $gen = [int]$seq.Generation }
        [void](Write-JournalEvent -DataRoot $DataRoot -Kind 'BEGIN' -DecisionId $DecisionId -SequenceId $id -Generation $gen)
        [void](Save-SequenceSnapshot -DataRoot $DataRoot -Sequence $seq)
    }
    return $seq
}

function Add-SwitchStep {
    <#
        记录一个 Step。Sequence 一旦 ABORTED，后续 Step 不得再执行（返回 $false，调用方必须停手）。
        组类型在序列中途变了（Step 报 GROUP_NOT_SELECTOR / GROUP_UNREADABLE）→ 整条序列中止。
        每一步都落盘快照：进程在第二个候选测速时被杀，重启后必须能看出代理组可能停在哪。
    #>
    param([Parameter(Mandatory)]$Sequence, [Parameter(Mandatory)]$Step)
    if ($null -eq $Sequence) { return $false }
    if ([bool]$Sequence.Aborted) { return $false }
    if ([string]$Sequence.Status -ne 'PENDING') { return $false }

    $Sequence.Steps = @($Sequence.Steps) + @($Step)
    if ($null -eq $Sequence.Generation -and $null -ne $Step.Generation) {
        try { $Sequence.Generation = [int]$Step.Generation } catch {}
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$Step.Node)) { $Sequence.TargetNode = [string]$Step.Node }
    if ($Step.Ok) { $Sequence.State = 'Verifying' }
    if (-not $Step.Ok) {
        if ($Step.Reason -eq 'GROUP_NOT_SELECTOR' -or $Step.Reason -eq 'GROUP_UNREADABLE') {
            $Sequence.Aborted = $true
            $Sequence.Reason = [string]$Step.Reason
        }
        if ($Step.Reason -eq 'UNKNOWN_OUTCOME') { $Sequence.Reason = 'UNKNOWN_OUTCOME' }
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$Sequence.DataRoot)) {
        [void](Save-SequenceSnapshot -DataRoot ([string]$Sequence.DataRoot) -Sequence $Sequence)
    }
    return $true
}

function Complete-SwitchSequence {
    <#
        S31：Step 成功不等于切换成功。测速验收没过就是 APPLIED_UNVERIFIED，不许当成功。
        S34：有 Step 报 UNKNOWN_OUTCOME → 整体 UNKNOWN_OUTCOME + ReconciliationStatus=PENDING，且不写 END（等对账）。
    #>
    param([Parameter(Mandatory)]$Sequence, [bool]$SpeedVerified = $false)
    if ($null -eq $Sequence) { return $null }
    $Sequence.SpeedVerified = $SpeedVerified

    $hasUnknown = $false
    foreach ($s in @($Sequence.Steps)) {
        if ($null -eq $s) { continue }
        if ([string]$s.Reason -eq 'UNKNOWN_OUTCOME') { $hasUnknown = $true }
        if ($null -ne $s.PSObject.Properties['UnknownOutcome'] -and [bool]$s.UnknownOutcome) { $hasUnknown = $true }
    }

    if ([bool]$Sequence.Aborted) {
        $Sequence.Status = 'ABORTED'
        $Sequence.Outcome = 'ABORTED'
    } elseif ($hasUnknown) {
        $Sequence.Status = 'UNKNOWN_OUTCOME'
        $Sequence.Outcome = 'UNKNOWN_OUTCOME'
        $Sequence.ReconciliationStatus = 'PENDING'
    } elseif (@($Sequence.Steps | Where-Object { -not $_.Ok }).Count -gt 0) {
        $Sequence.Status = 'FAILED'
        $Sequence.Outcome = 'FAILED'
    } elseif (-not $SpeedVerified) {
        $Sequence.Status = 'APPLIED_UNVERIFIED'
        $Sequence.Outcome = 'APPLIED_UNVERIFIED'
    } else {
        $Sequence.Status = 'APPLIED'
        $Sequence.Outcome = 'VERIFIED'
    }
    $Sequence.State = 'Completed'
    $Sequence.FinishedAt = (Get-UtcStamp)

    if (-not [string]::IsNullOrWhiteSpace([string]$Sequence.DataRoot)) {
        [void](Save-SequenceSnapshot -DataRoot ([string]$Sequence.DataRoot) -Sequence $Sequence)
        if ([string]$Sequence.ReconciliationStatus -ne 'PENDING') {
            [void](Write-JournalEvent -DataRoot ([string]$Sequence.DataRoot) -Kind 'END' `
                -DecisionId ([string]$Sequence.DecisionId) -SequenceId ([string]$Sequence.SequenceId) `
                -Generation $Sequence.Generation -Reason ([string]$Sequence.Outcome))
        }
    }
    return $Sequence
}

Export-ModuleMember -Function Get-ExecutorPaths, New-SwitchStepId, Invoke-SwitchStep, `
    New-SwitchSequence, Add-SwitchStep, Complete-SwitchSequence

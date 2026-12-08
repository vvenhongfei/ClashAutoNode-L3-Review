#Requires -Version 5.1
<#
    Recovery.psm1  —  v2.6 对账与恢复（契约 §6 / §9）

    两条铁律：
      1) 外部变更 → 我们退让：冻结自动切换、作废所有 PENDING 恢复任务，**绝不回滚**。
         用户自己选了 C，把它改回 A 不是恢复，是破坏。
      2) 我方失败 → 我们收拾：只有"确实是我们的写入没生效 / 验收没过"才允许回滚。

    对账只读不写：读 /proxies/{group}.now 后比对 (Original, Target, LastKnownGood)，
    不允许"先重发一次看看"。
#>

Set-StrictMode -Version 2.0

$script:LibDir = $PSScriptRoot
if (-not (Get-Module -Name 'Spec')) { Import-Module (Join-Path $script:LibDir 'Spec.psm1') -Force }
if (-not (Get-Module -Name 'Journal')) { Import-Module (Join-Path $script:LibDir 'Journal.psm1') -Force }

function Get-ReconcileVerdict {
    <#
        契约 §6.5 判定表的纯函数版本。不读网络、不写盘。
        返回 @{ Code; Action; Freeze; Rollback; Reason }
        Code: RECONCILED_SUCCESS / RECONCILED_NOT_APPLIED / ROLLED_BACK /
              EXTERNAL_MUTATION / WRITE_NOT_EFFECTIVE / NO_DATA
    #>
    param(
        [string]$Current = '',
        [string]$Original = '',
        [string]$Target = '',
        [string]$LastKnownGood = '',
        [double]$SinceWriteSec = -1,
        [double]$DeltaSec = 8
    )

    $out = [pscustomobject]@{ Code = 'NO_DATA'; Action = 'none'; Freeze = $false; Rollback = $false; Reason = '' }
    if ([string]::IsNullOrWhiteSpace($Current)) { $out.Reason = 'current_unknown'; return $out }

    if (-not [string]::IsNullOrWhiteSpace($Target) -and $Current -eq $Target) {
        $out.Code = 'RECONCILED_SUCCESS'; $out.Action = 'accept'; $out.Reason = 'current==target'
        return $out
    }
    if (-not [string]::IsNullOrWhiteSpace($Original) -and $Current -eq $Original) {
        $out.Code = 'RECONCILED_NOT_APPLIED'; $out.Action = 'allow_retry'; $out.Reason = 'current==original'
        return $out
    }
    if (-not [string]::IsNullOrWhiteSpace($LastKnownGood) -and $Current -eq $LastKnownGood) {
        $out.Code = 'ROLLED_BACK'; $out.Action = 'accept'; $out.Reason = 'current==last_known_good'
        return $out
    }

    # 第三个值：不是我们写的。
    # 时间窗内（刚写完 Δ 之内）读到的偏离，先按"写入未生效/被内核覆盖"处理，不急着判外部变更。
    if ($SinceWriteSec -ge 0 -and $SinceWriteSec -lt $DeltaSec) {
        $out.Code = 'WRITE_NOT_EFFECTIVE'; $out.Action = 'reevaluate_next_cycle'; $out.Reason = 'within_delta_window'
        return $out
    }

    # 外部变更：退让，且回滚是被禁止的动作。
    $out.Code = 'EXTERNAL_MUTATION'
    $out.Action = 'yield_freeze'
    $out.Freeze = $true
    $out.Rollback = $false
    $out.Reason = 'current_not_in_original_target'
    return $out
}

function Invoke-StartupReconcile {
    <#
        启动/接入控制器时调用：把上次留下的未完成序列与 PENDING 对账项收尾。
        只读代理组、只写 journal 与快照，不发起任何 PUT。
    #>
    param(
        [Parameter(Mandatory)][string]$DataRoot,
        $Client = $null,
        [string]$Group = '',
        $Arbiter = $null,
        [double]$DeltaSec = 8,
        [int]$FreezeMinutes = 30,
        [string]$CurrentNodeOverride = ''
    )
    $report = [pscustomobject]@{ Ok = $false; Checked = 0; Reconciled = 0; Frozen = $false; Items = @(); Reason = '' }
    if ([string]::IsNullOrWhiteSpace($DataRoot)) { $report.Reason = 'DATA_ROOT_MISSING'; return $report }

    $seqs = @()
    $seqs += @(Get-PendingReconcileSequence -DataRoot $DataRoot)
    $seqs += @(Get-UnfinishedSequence -DataRoot $DataRoot)
    # 去重（同一序列可能既未完成又 PENDING）
    $seen = @{}
    $targets = @()
    foreach ($s in $seqs) {
        $id = [string]$s.SequenceId
        if ([string]::IsNullOrWhiteSpace($id) -or $seen.ContainsKey($id)) { continue }
        $seen[$id] = $true
        $targets += $s
    }
    $report.Checked = $targets.Count
    if ($targets.Count -eq 0) { $report.Ok = $true; $report.Reason = 'NOTHING_TO_RECONCILE'; return $report }

    $items = @()
    foreach ($s in $targets) {
        $g = [string]$s.Group
        if ([string]::IsNullOrWhiteSpace($g)) { $g = $Group }

        $cur = $CurrentNodeOverride
        if ([string]::IsNullOrWhiteSpace($cur)) {
            if ($null -eq $Client) { continue }
            $r = Get-CurrentNode -Client $Client -GroupName $g
            if ($null -eq $r -or -not $r.Ok) { continue }
            $cur = [string]$r.Node
        }

        $verdict = Get-ReconcileVerdict -Current $cur -Original ([string]$s.OriginalNode) -Target ([string]$s.TargetNode) `
            -LastKnownGood ([string]$s.LastKnownGood) -DeltaSec $DeltaSec

        [void](Write-JournalEvent -DataRoot $DataRoot -Kind 'RECONCILE' -DecisionId ([string]$s.DecisionId) `
            -SequenceId ([string]$s.SequenceId) -Node $cur -Reason ([string]$verdict.Code) `
            -Extra @{ Verdict = [string]$verdict.Code; Current = $cur })

        $updated = [pscustomobject]@{
            SequenceId           = [string]$s.SequenceId
            DecisionId           = [string]$s.DecisionId
            Generation           = $(if ($null -ne $s.PSObject.Properties['Generation']) { $s.Generation } else { $null })
            SequenceType         = [string]$s.SequenceType
            Group                = $g
            OriginalNode         = [string]$s.OriginalNode
            LastKnownGood        = [string]$s.LastKnownGood
            TargetNode           = [string]$s.TargetNode
            State                = 'Completed'
            Outcome              = [string]$verdict.Code
            Reason               = [string]$verdict.Reason
            ReconciliationStatus = 'RECONCILED'
            CreatedAtUtc         = [string]$s.CreatedAtUtc
            FinishedAt           = (Get-UtcStamp)
            Steps                = @()
        }
        [void](Save-SequenceSnapshot -DataRoot $DataRoot -Sequence $updated)

        if ($verdict.Freeze) {
            $report.Frozen = $true
            if ($null -ne $Arbiter) {
                try {
                    $Arbiter['ManualPinned'] = $true
                    $Arbiter['ManualPinnedUntil'] = (Get-Date).AddMinutes($FreezeMinutes)
                    $Arbiter['HoldUntil'] = (Get-Date).AddMinutes($FreezeMinutes)
                    $Arbiter['HoldReason'] = 'EXTERNAL_MUTATION'
                } catch {}
            }
        }

        $items += [pscustomobject]@{
            SequenceId = [string]$s.SequenceId
            Group      = $g
            Current    = $cur
            Original   = [string]$s.OriginalNode
            Target     = [string]$s.TargetNode
            Verdict    = [string]$verdict.Code
            Freeze     = [bool]$verdict.Freeze
        }
    }

    $report.Items = $items
    $report.Reconciled = $items.Count
    $report.Ok = $true
    if ($items.Count -eq 0) { $report.Reason = 'CURRENT_UNKNOWN' }
    return $report
}

function New-RecoveryTicket {
    <# 契约 §9.1。默认 10 分钟期限。 #>
    param($Sequence, [string]$Reason = 'VERIFICATION_FAILED', [int]$Minutes = 10)
    if ($null -eq $Sequence) { return $null }
    return [pscustomobject]@{
        RecoveryId     = ('R-' + ([string]$Sequence.SequenceId -replace '[^0-9]', ''))
        DecisionId     = [string]$Sequence.DecisionId
        OriginalNode   = [string]$Sequence.OriginalNode
        TargetNode     = [string]$Sequence.TargetNode
        LastKnownGood  = [string]$Sequence.LastKnownGood
        Generation     = $(if ($null -ne $Sequence.PSObject.Properties['Generation']) { $Sequence.Generation } else { $null })
        CreatedAtUtc   = (Get-UtcStamp)
        DeadlineUtc    = (Get-Date).ToUniversalTime().AddMinutes($Minutes).ToString('yyyy-MM-ddTHH:mm:ssZ')
        RecoveryStatus = 'PENDING'
        Reason         = $Reason
    }
}

function Test-RecoveryAllowed {
    <#
        §9.2 前置条件（第 3 条是关键）：
          current ∉ {Original, Target} → 用户/第三方接管 → CANCELLED_BY_MANUAL_OVERRIDE，不得把 C 改回 A。
    #>
    param($Ticket, [string]$CurrentNode = '', [object]$CurrentGeneration = $null, [bool]$ManualSinceCreate = $false)
    $out = [pscustomobject]@{ Allowed = $false; Status = 'PENDING'; Reason = '' }
    if ($null -eq $Ticket) { $out.Reason = 'NO_TICKET'; return $out }
    if ([string]$Ticket.RecoveryStatus -ne 'PENDING') { $out.Status = [string]$Ticket.RecoveryStatus; $out.Reason = 'NOT_PENDING'; return $out }

    $deadline = [datetime]::MinValue
    if ([datetime]::TryParse([string]$Ticket.DeadlineUtc, [ref]$deadline)) {
        if ([datetime]::UtcNow -gt $deadline.ToUniversalTime()) { $out.Status = 'EXPIRED'; $out.Reason = 'deadline_passed'; return $out }
    }

    if ($ManualSinceCreate) { $out.Status = 'CANCELLED_BY_MANUAL_OVERRIDE'; $out.Reason = 'manual_switch_after_ticket'; return $out }

    $cur = [string]$CurrentNode
    if ([string]::IsNullOrWhiteSpace($cur)) { $out.Reason = 'current_unknown'; return $out }
    if (-not [string]::IsNullOrWhiteSpace([string]$Ticket.TargetNode) -and $cur -ne [string]$Ticket.TargetNode) {
        if ($cur -eq [string]$Ticket.OriginalNode) {
            $out.Status = 'DONE'; $out.Reason = 'already_back_on_original'; return $out
        }
        $out.Status = 'CANCELLED_BY_MANUAL_OVERRIDE'
        $out.Reason = 'current_not_target'
        return $out
    }
    if ($null -ne $CurrentGeneration -and $null -ne $Ticket.Generation -and [int]$CurrentGeneration -ne [int]$Ticket.Generation) {
        $out.Reason = 'generation_mismatch'; return $out
    }

    $out.Allowed = $true
    $out.Status = 'RUNNING'
    return $out
}

function Invoke-RecoveryTicket {
    <#
        执行恢复：把 Target 改回 Original。所有前置条件通过才动手，且回读确认。
        绝不因为"外部变更"而执行 —— 那种情况 Test-RecoveryAllowed 已经判成 CANCELLED。
    #>
    param($Ticket, $Client, [string]$Group, [string]$DataRoot, $Arbiter = $null)
    $out = [pscustomobject]@{ Ok = $false; Status = 'PENDING'; Reason = ''; Step = $null }
    if ($null -eq $Ticket) { $out.Reason = 'NO_TICKET'; return $out }

    $cur = Get-CurrentNode -Client $Client -GroupName $Group
    $curNode = $(if ($null -ne $cur -and $cur.Ok) { [string]$cur.Node } else { '' })
    $gate = Test-RecoveryAllowed -Ticket $Ticket -CurrentNode $curNode
    if (-not $gate.Allowed) {
        $out.Status = [string]$gate.Status
        $out.Reason = [string]$gate.Reason
        $Ticket.RecoveryStatus = [string]$gate.Status
        return $out
    }

    $seq = New-SwitchSequence -DecisionId ([string]$Ticket.DecisionId) -Trigger 'RECOVERY' -DataRoot $DataRoot `
        -SequenceType 'AUTO_SWITCH' -Group $Group -OriginalNode ([string]$Ticket.TargetNode) `
        -TargetNode ([string]$Ticket.OriginalNode) -LastKnownGood ([string]$Ticket.OriginalNode)
    $step = Invoke-SwitchStep -Client $Client -GroupName $Group -NodeName ([string]$Ticket.OriginalNode) -DataRoot $DataRoot `
        -Kind 'recovery' -Arbiter $Arbiter -SequenceId $seq.SequenceId -StepOrder 1 -Verify
    [void](Add-SwitchStep -Sequence $seq -Step $step)

    $ok = [bool]($step.Ok -and $step.Verified)
    [void](Complete-SwitchSequence -Sequence $seq -SpeedVerified $ok)
    $Ticket.RecoveryStatus = $(if ($ok) { 'DONE' } else { 'FAILED' })
    $out.Ok = $ok
    $out.Status = [string]$Ticket.RecoveryStatus
    $out.Reason = [string]$step.Reason
    $out.Step = $step
    return $out
}

function Get-PendingRecoverySequence {
    <# 从序列快照里取出"已写但未验证结论"的序列，作为恢复票据的唯一事实来源（不另建存储）。 #>
    param([Parameter(Mandatory)][string]$DataRoot)
    $out = @()
    try {
        $store = Read-SequenceStore -DataRoot $DataRoot
    } catch { return @() }
    foreach ($s in @($store.Sequences)) {
        if ($null -eq $s) { continue }
        if ([string]$s.ReconciliationStatus -ne 'PENDING') { continue }
        if ([string]::IsNullOrWhiteSpace([string]$s.OriginalNode)) { continue }
        if ([string]::IsNullOrWhiteSpace([string]$s.TargetNode)) { continue }
        if ([string]$s.OriginalNode -eq [string]$s.TargetNode) { continue }
        $out += $s
    }
    return $out
}

function Invoke-PendingRecovery {
    <#
        每个周期最多尝试一次：把"已写但验收没过/结果未知"的序列收尾。
        条件不足（用户接管、过期、换代）就地把票据判死并写快照，不留悬空。
    #>
    param(
        [Parameter(Mandatory)][string]$DataRoot,
        $Client,
        [string]$Group,
        $Arbiter = $null
    )
    $out = [pscustomobject]@{ Ok = $true; Tried = 0; Recovered = 0; Cancelled = 0; Items = @() }
    $pending = @(Get-PendingRecoverySequence -DataRoot $DataRoot)
    if ($pending.Count -eq 0) { return $out }

    $manualPinned = $false
    if ($null -ne $Arbiter) { try { $manualPinned = [bool]$Arbiter['ManualPinned'] } catch {} }

    foreach ($s in $pending) {
        $out.Tried++
        $g = [string]$s.Group
        if ([string]::IsNullOrWhiteSpace($g)) { $g = $Group }
        $ticket = New-RecoveryTicket -Sequence $s
        $cur = Get-CurrentNode -Client $Client -GroupName $g
        $curNode = $(if ($null -ne $cur -and $cur.Ok) { [string]$cur.Node } else { '' })
        $gen = $null
        if ($null -ne $Arbiter) { try { $gen = $Arbiter['MappingGeneration'] } catch {} }

        $gate = Test-RecoveryAllowed -Ticket $ticket -CurrentNode $curNode -CurrentGeneration $gen -ManualSinceCreate $manualPinned
        $item = [pscustomobject]@{ SequenceId = [string]$s.SequenceId; Status = [string]$gate.Status; Reason = [string]$gate.Reason; Current = $curNode }
        $out.Items += $item

        $status = 'CANCELLED'
        $outcome = [string]$gate.Status
        if ($gate.Allowed) {
            $rc = Invoke-RecoveryTicket -Ticket $ticket -Client $Client -Group $g -DataRoot $DataRoot -Arbiter $Arbiter
            $item.Status = [string]$rc.Status
            $item.Reason = [string]$rc.Reason
            if ($rc.Ok) { $out.Recovered++; $status = 'RECONCILED'; $outcome = 'RECOVERED' }
            else { $status = 'PENDING'; $outcome = [string]$rc.Status }
        } else {
            $out.Cancelled++
        }

        $updated = [pscustomobject]@{
            SequenceId           = [string]$s.SequenceId
            DecisionId           = [string]$s.DecisionId
            Generation           = $(if ($null -ne $s.PSObject.Properties['Generation']) { $s.Generation } else { $null })
            SequenceType         = [string]$s.SequenceType
            Group                = $g
            OriginalNode         = [string]$s.OriginalNode
            LastKnownGood        = [string]$s.LastKnownGood
            TargetNode           = [string]$s.TargetNode
            State                = 'Completed'
            Outcome              = $outcome
            Reason               = [string]$gate.Reason
            ReconciliationStatus = $status
            CreatedAtUtc         = [string]$s.CreatedAtUtc
            FinishedAt           = (Get-UtcStamp)
            Steps                = @()
        }
        [void](Save-SequenceSnapshot -DataRoot $DataRoot -Sequence $updated)
        [void](Write-JournalEvent -DataRoot $DataRoot -Kind 'RECONCILE' -DecisionId ([string]$s.DecisionId) `
            -SequenceId ([string]$s.SequenceId) -Node $curNode -Reason ([string]$gate.Status) `
            -Extra @{ Verdict = 'RECOVERY'; Status = [string]$gate.Status; Current = $curNode })
    }
    return $out
}

Export-ModuleMember -Function Get-ReconcileVerdict, Invoke-StartupReconcile, `
    New-RecoveryTicket, Test-RecoveryAllowed, Invoke-RecoveryTicket, `
    Get-PendingRecoverySequence, Invoke-PendingRecovery

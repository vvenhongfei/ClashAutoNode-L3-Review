#Requires -Version 5.1
<#
    Journal.psm1  —  v2.6 事务日志与序列存储（契约 §5）

    两类日志，可靠性要求不同：
      journal\transaction.jsonl   事务日志，必须 Flush(true)，参与崩溃恢复
      journal\sequences.jsonl     序列快照，追加式（同一 SequenceId 取最后一条），
                                  用来回答"进程被杀时代理组可能停在哪一个候选上"

    为什么快照也走追加而不是原地覆盖：
      原地重写一个 JSON 文件在断电时最容易留下半截文件。追加 + 最后一条胜出，
      撕裂只会坏最后一条，前面的历史仍然可读。
#>

Set-StrictMode -Version 2.0

$script:LibDir = $PSScriptRoot
if (-not (Get-Module -Name 'Spec')) { Import-Module (Join-Path $script:LibDir 'Spec.psm1') -Force }

function Get-JournalPaths {
    param([Parameter(Mandatory)][string]$DataRoot)
    return [pscustomobject]@{
        Journal   = (Join-Path $DataRoot 'journal\transaction.jsonl')
        Sequences = (Join-Path $DataRoot 'journal\sequences.jsonl')
    }
}

function Write-JournalEvent {
    <#
        Kind: BEGIN / INTENT / RESULT / END / RECONCILE
        返回 @{ Ok; Seq; Error }；失败不抛，由调用方决定是否禁止 PUT。
    #>
    param(
        [Parameter(Mandatory)][string]$DataRoot,
        [Parameter(Mandatory)][string]$Kind,
        [string]$DecisionId = '',
        [string]$SequenceId = '',
        [int]$StepOrder = 0,
        [object]$Generation = $null,
        [string]$Node = '',
        [string]$Reason = '',
        [hashtable]$Extra = $null
    )
    $p = Get-JournalPaths -DataRoot $DataRoot
    $rec = @{ Kind = $Kind }
    if (-not [string]::IsNullOrWhiteSpace($DecisionId)) { $rec['DecisionId'] = $DecisionId }
    if (-not [string]::IsNullOrWhiteSpace($SequenceId)) { $rec['SequenceId'] = $SequenceId }
    if ($StepOrder -gt 0) { $rec['StepOrder'] = $StepOrder }
    if ($null -ne $Generation) { $rec['Generation'] = [int]$Generation }
    if (-not [string]::IsNullOrWhiteSpace($Node)) { $rec['Node'] = $Node }
    if (-not [string]::IsNullOrWhiteSpace($Reason)) { $rec['Reason'] = $Reason }
    if ($null -ne $Extra) { foreach ($k in $Extra.Keys) { $rec[$k] = $Extra[$k] } }

    try {
        $seq = Add-JournalRecord -Path $p.Journal -Record $rec
        return [pscustomobject]@{ Ok = $true; Seq = [int]$seq; Error = '' }
    } catch {
        return [pscustomobject]@{ Ok = $false; Seq = 0; Error = $_.Exception.Message }
    }
}

function Get-DecisionJournalState {
    <#
        S37 用：同一 DecisionId 只执行一次。
        Executed = 该 DecisionId 已有 RESULT 记录（说明 PUT 已经发生过）。
    #>
    param([Parameter(Mandatory)][string]$DataRoot, [Parameter(Mandatory)][string]$DecisionId)
    $p = Get-JournalPaths -DataRoot $DataRoot
    $out = [pscustomobject]@{ Seen = $false; Executed = $false; HasIntent = $false; HasResult = $false; LastSeq = 0 }
    if ([string]::IsNullOrWhiteSpace($DecisionId)) { return $out }
    $jr = Read-Journal -Path $p.Journal
    if ($null -eq $jr -or -not $jr.Ok) { return $out }
    foreach ($r in @($jr.Records)) {
        if ($null -eq $r.PSObject.Properties['DecisionId']) { continue }
        if ([string]$r.DecisionId -ne $DecisionId) { continue }
        $out.Seen = $true
        $k = ''
        if ($null -ne $r.PSObject.Properties['Kind']) { $k = [string]$r.Kind }
        if ($k -eq 'INTENT') { $out.HasIntent = $true }
        if ($k -eq 'RESULT') { $out.HasResult = $true; $out.Executed = $true }
        try { $s = [int]$r.Seq; if ($s -gt $out.LastSeq) { $out.LastSeq = $s } } catch {}
    }
    return $out
}

function Save-SequenceSnapshot {
    param([Parameter(Mandatory)][string]$DataRoot, [Parameter(Mandatory)]$Sequence)
    $p = Get-JournalPaths -DataRoot $DataRoot
    $dir = Split-Path -Parent $p.Sequences
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    $steps = @()
    foreach ($s in @($Sequence.Steps)) {
        if ($null -eq $s) { continue }
        $errKind = ''
        if ($null -ne $s.PSObject.Properties['Error'] -and $null -ne $s.Error) {
            if ($null -ne $s.Error.PSObject.Properties['Kind']) { $errKind = [string]$s.Error.Kind }
        }
        $steps += [ordered]@{
            StepId    = [string]$s.StepId
            Node      = [string]$s.Node
            Verdict   = [string]$(if ($s.Ok) { 'PASS' } else { 'FAIL' })
            Reason    = [string]$s.Reason
            IntentAt  = [string]$(if ($null -ne $s.PSObject.Properties['IntentAt']) { $s.IntentAt } else { '' })
            ResultAt  = [string]$(if ($null -ne $s.PSObject.Properties['ResultAt']) { $s.ResultAt } else { '' })
            PutOk     = [bool]$s.Applied
            ErrorKind = $errKind
        }
    }
    $obj = [ordered]@{
        SnapshotAt           = (Get-UtcStamp)
        SequenceId           = [string]$Sequence.SequenceId
        DecisionId           = [string]$Sequence.DecisionId
        Generation           = $(if ($null -ne $Sequence.Generation) { [int]$Sequence.Generation } else { 0 })
        SequenceType         = [string]$Sequence.SequenceType
        Group                = [string]$Sequence.Group
        OriginalNode         = [string]$Sequence.OriginalNode
        LastKnownGood        = [string]$Sequence.LastKnownGood
        TargetNode           = [string]$Sequence.TargetNode
        CurrentStep          = [int]@($Sequence.Steps).Count
        State                = [string]$Sequence.State
        Outcome              = [string]$Sequence.Outcome
        Reason               = [string]$Sequence.Reason
        ReconciliationStatus = [string]$Sequence.ReconciliationStatus
        CreatedAtUtc         = [string]$Sequence.CreatedAtUtc
        FinishedAt           = [string]$Sequence.FinishedAt
        Steps                = $steps
    }
    $line = ($obj | ConvertTo-Json -Compress -Depth 8) + "`n"
    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($line)
    $fs = $null
    try {
        $fs = New-Object System.IO.FileStream($p.Sequences, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
        $fs.Write($bytes, 0, $bytes.Length)
        $fs.Flush($true)
        return $true
    } catch {
        return $false
    } finally {
        if ($null -ne $fs) { $fs.Dispose() }
    }
}

function Read-SequenceStore {
    <#
        每个 SequenceId 取最后一条快照（追加式，最后一条胜出）。
        尾部撕裂忽略最后一条坏行；中段损坏标记 MidCorrupt（禁止自动写入由调用方判断）。
    #>
    param([Parameter(Mandatory)][string]$DataRoot)
    $p = Get-JournalPaths -DataRoot $DataRoot
    $res = [pscustomobject]@{ Ok = $true; Sequences = @(); TailCorrupt = $false; MidCorrupt = $false; Reason = '' }
    if (-not (Test-Path -LiteralPath $p.Sequences)) { $res.Reason = 'EMPTY'; return $res }

    $lines = @()
    try { $lines = [System.IO.File]::ReadAllLines($p.Sequences, [System.Text.Encoding]::UTF8) }
    catch { $res.Ok = $false; $res.Reason = 'READ_FAILED'; return $res }

    $latest = @{}
    $order = New-Object System.Collections.ArrayList
    $lastNonEmpty = -1
    $badMid = $false
    for ($i = 0; $i -lt $lines.Length; $i++) {
        if ([string]::IsNullOrWhiteSpace($lines[$i])) { continue }
        $lastNonEmpty = $i
        $o = $null
        try { $o = $lines[$i] | ConvertFrom-Json } catch { $o = $null }
        if ($null -eq $o -or $null -eq $o.PSObject.Properties['SequenceId']) {
            if ($i -ne $lastNonEmpty) { $badMid = $true }
            continue
        }
        $sid = [string]$o.SequenceId
        if (-not $latest.ContainsKey($sid)) { [void]$order.Add($sid) }
        $latest[$sid] = $o
    }
    if ($badMid) { $res.MidCorrupt = $true; $res.Reason = 'SEQUENCE_CORRUPT_MID' }
    $list = @()
    foreach ($sid in $order) { $list += $latest[$sid] }
    $res.Sequences = $list
    return $res
}

function Get-UnfinishedSequence {
    <# 状态为 Applying / Verifying / RollingBack 的序列：进程被杀后要拿它做恢复判断。 #>
    param([Parameter(Mandatory)][string]$DataRoot)
    $store = Read-SequenceStore -DataRoot $DataRoot
    if ($null -eq $store -or -not $store.Ok) { return @() }
    return @($store.Sequences | Where-Object {
            $st = [string]$_.State
            $st -eq 'Applying' -or $st -eq 'Verifying' -or $st -eq 'RollingBack'
        })
}

function Get-PendingReconcileSequence {
    param([Parameter(Mandatory)][string]$DataRoot)
    $store = Read-SequenceStore -DataRoot $DataRoot
    if ($null -eq $store -or -not $store.Ok) { return @() }
    return @($store.Sequences | Where-Object { [string]$_.ReconciliationStatus -eq 'PENDING' })
}

Export-ModuleMember -Function Get-JournalPaths, Write-JournalEvent, Get-DecisionJournalState, `
    Save-SequenceSnapshot, Read-SequenceStore, Get-UnfinishedSequence, Get-PendingReconcileSequence

# Guard.psm1 - v2 guard engine (orchestration, PowerShell 5.1)
# SAFETY: ObserveOnly and Enabled=false NEVER issue a PUT. Only a Selector group may switch.
# All switching decisions go through Core pure functions; this module only drives them.
# Cancellation is cooperative and checked every loop so the host process exits cleanly.

$ErrorActionPreference = "Stop"
Import-Module (Join-Path $PSScriptRoot "Core.psm1") -WarningAction SilentlyContinue
Import-Module (Join-Path $PSScriptRoot "ClashApi.psm1") -WarningAction SilentlyContinue
Import-Module (Join-Path $PSScriptRoot "Executor.psm1") -WarningAction SilentlyContinue
Import-Module (Join-Path $PSScriptRoot "SpeedMeter.ps1") -WarningAction SilentlyContinue
Import-Module (Join-Path $PSScriptRoot "Config.psm1") -WarningAction SilentlyContinue

$script:MB = 1048576L

function New-GuardQueues {
    $cts = New-Object System.Threading.CancellationTokenSource
    return [pscustomobject]@{
        CmdQueue         = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
        EvtQueue         = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
        CancelTokenSource = $cts
        CancelToken      = $cts.Token
    }
}

function New-GuardEvent {
    param([string]$Kind, $Payload)
    return [pscustomobject]@{ Kind = $Kind; At = (Get-Date); Payload = $Payload }
}

function Write-GuardEvent {
    param($EvtQueue, [string]$Kind, $Payload)
    if ($null -ne $EvtQueue) { $EvtQueue.Enqueue((New-GuardEvent -Kind $Kind -Payload $Payload)) }
}

# Real proxy throughput from /connections, used by the idle gate. Sampling is only
# done when a trigger fires (twice, 1s apart), so the steady-state loop stays cheap.
function Get-GuardConnBytes {
    param($Client)
    try {
        $r = Invoke-ClashApi -Client $Client -Method GET -Path '/connections'
        if (-not $r.Ok) { return 0L }
        $sum = 0L
        foreach ($c in @($r.Data.connections)) {
            $d = $c.PSObject.Properties['download']
            $u = $c.PSObject.Properties['upload']
            if ($null -ne $d -and $null -ne $d.Value) { $sum += [long]$d.Value }
            if ($null -ne $u -and $null -ne $u.Value) { $sum += [long]$u.Value }
        }
        return $sum
    } catch { return 0L }
}

function Measure-GuardTraffic {
    param($Client, $CancelToken, [int]$WindowMs = 1000)
    $b1 = Get-GuardConnBytes -Client $Client
    if ($null -ne $CancelToken) { [void]$CancelToken.WaitHandle.WaitOne($WindowMs) } else { Start-Sleep -Milliseconds $WindowMs }
    $b2 = Get-GuardConnBytes -Client $Client
    $delta = [double]($b2 - $b1)
    if ($delta -lt 0) { $delta = 0 }
    return ($delta / ([double]$WindowMs / 1000.0))
}

# Candidates are tried in measured-latency order: the first one that passes
# acceptance wins, so ordering decides how much traffic a switch costs.
function Sort-GuardCandidates {
    param([string[]]$Nodes, [hashtable]$State)
    $scored = @()
    foreach ($n in @($Nodes)) {
        $d = 99999.0
        if ($State.LastDelay.ContainsKey($n)) {
            $v = 0.0
            if ([double]::TryParse([string]$State.LastDelay[$n], [ref]$v) -and $v -gt 0) { $d = $v }
        }
        $scored += [pscustomobject]@{ Node = $n; Delay = $d }
    }
    return @($scored | Sort-Object -Property Delay | ForEach-Object { [string]$_.Node })
}

function New-GuardState {
    param([object]$Config)
    return @{
        Enabled          = [bool]$Config.Guard.Enabled
        ObserveOnly      = [bool]$Config.Guard.ObserveOnly
        Group            = [string]$Config.Guard.Group
        CurrentNode      = ""
        LastSetNode      = ""
        LastSetAt        = [datetime]::MinValue
        LastSwitchAt     = [datetime]::MinValue
        PinnedNode       = [string]$Config.Guard.PinNode
        FailStreak       = 0
        DwellSec         = 0
        DwellCount       = 0
        LastDelay        = @{}
        LastMbps         = @{}
        LastTestAt       = @{}
        DownloadErrors   = 0
        Blacklist        = @{}
        Excluded         = @{}
        SwitchHistory    = @()
        HoldUntil        = $null
        HoldReason       = ""
        PinConflict      = $false
        Budget           = @{ Date = (Get-Date).ToString("yyyy-MM-dd"); UsedBytes = 0L }
        NextL0At         = [datetime]::MinValue
        LastStateWrite   = [datetime]::MinValue
        DecisionCount    = 0
        ControllerFailStreak = 0
        NextControllerAttemptAt = [datetime]::MinValue
        ForceRerank      = $false
        LastTrigger      = ""
    }
}

function Restore-GuardState {
    param([object]$Paths, [object]$Config)
    $s = New-GuardState -Config $Config
    $disk = Read-JsonSafe -Path $Paths.StatePath
    if ($null -eq $disk) { return $s }
    foreach ($k in @('CurrentNode','LastSetNode','FailStreak','DwellSec','DwellCount',
                     'DownloadErrors','HoldReason','DecisionCount','PinnedNode','ControllerFailStreak','LastTrigger')) {
        if ($null -ne $disk.PSObject.Properties[$k]) { $s[$k] = $disk.PSObject.Properties[$k].Value }
    }
    if ($null -ne $disk.PSObject.Properties['LastSetAt']) {
        $d = [datetime]::MinValue
        if ([datetime]::TryParse([string]$disk.LastSetAt, [ref]$d)) { $s.LastSetAt = $d }
    }
    if ($null -ne $disk.PSObject.Properties['LastSwitchAt']) {
        $d = [datetime]::MinValue
        if ([datetime]::TryParse([string]$disk.LastSwitchAt, [ref]$d)) { $s.LastSwitchAt = $d }
    }
    if ($null -ne $disk.PSObject.Properties['HoldUntil'] -and $null -ne $disk.HoldUntil) {
        $d = [datetime]::MinValue
        if ([datetime]::TryParse([string]$disk.HoldUntil, [ref]$d)) { $s.HoldUntil = $d }
    }
    if ($null -ne $disk.PSObject.Properties['NextControllerAttemptAt'] -and $null -ne $disk.NextControllerAttemptAt) {
        $d = [datetime]::MinValue
        if ([datetime]::TryParse([string]$disk.NextControllerAttemptAt, [ref]$d)) { $s.NextControllerAttemptAt = $d }
    }
    if ($null -ne $disk.PSObject.Properties['Budget'] -and $null -ne $disk.Budget) {
        $s.Budget.Date = [string]$disk.Budget.Date
        $b = 0L
        if ([long]::TryParse([string]$disk.Budget.UsedBytes, [ref]$b)) { $s.Budget.UsedBytes = $b }
    }
    # Rolling daily budget reset on date change
    if ($s.Budget.Date -ne (Get-Date).ToString("yyyy-MM-dd")) {
        $s.Budget.Date = (Get-Date).ToString("yyyy-MM-dd")
        $s.Budget.UsedBytes = 0L
    }
    foreach ($map in @('LastDelay','LastMbps','LastTestAt','Blacklist','Excluded')) {
        if ($null -ne $disk.PSObject.Properties[$map] -and $null -ne $disk.PSObject.Properties[$map].Value) {
            foreach ($p in $disk.PSObject.Properties[$map].Value.PSObject.Properties) { $s[$map][$p.Name] = $p.Value }
        }
    }
    if ($null -ne $disk.PSObject.Properties['SwitchHistory'] -and $null -ne $disk.SwitchHistory) {
        foreach ($t in @($disk.SwitchHistory)) {
            $d = [datetime]::MinValue
            if ([datetime]::TryParse([string]$t, [ref]$d)) { $s.SwitchHistory += $d }
        }
    }
    return $s
}

function Save-GuardState {
    param([hashtable]$State, [object]$Paths)
    $obj = [pscustomobject]@{
        At = (Get-Date).ToString("o")
        CurrentNode = [string]$State.CurrentNode
        LastSetNode = [string]$State.LastSetNode
        Group = [string]$State.Group
        FailStreak = [int]$State.FailStreak
        DwellSec = [int]$State.DwellSec
        DwellCount = [int]$State.DwellCount
        LastSetAt = $State.LastSetAt.ToString("o")
        LastSwitchAt = $State.LastSwitchAt.ToString("o")
        PinnedNode = [string]$State.PinnedNode
        LastDelay = $State.LastDelay
        LastMbps = $State.LastMbps
        LastTestAt = $State.LastTestAt
        DownloadErrors = [int]$State.DownloadErrors
        Blacklist = $State.Blacklist
        Excluded = $State.Excluded
        SwitchHistory = @($State.SwitchHistory | ForEach-Object { $_.ToString("o") })
        HoldUntil = $(if ($null -eq $State.HoldUntil) { $null } else { $State.HoldUntil.ToString("o") })
        HoldReason = [string]$State.HoldReason
        NextControllerAttemptAt = $(if ($null -eq $State.NextControllerAttemptAt) { $null } else { $State.NextControllerAttemptAt.ToString("o") })
        Budget = $State.Budget
        DecisionCount = [int]$State.DecisionCount
        ControllerFailStreak = [int]$State.ControllerFailStreak
        LastTrigger = [string]$State.LastTrigger
    }
    $null = Write-JsonAtomic -Path $Paths.StatePath -Value $obj
}

function Receive-GuardCommands {
    param($CmdQueue, [hashtable]$State, [object]$Config, $EvtQueue)
    $cmd = $null
    while ($CmdQueue.TryDequeue([ref]$cmd)) {
        if ($null -eq $cmd) { continue }
        $name = [string]$cmd.Cmd
        switch ($name) {
            'Enable'       { $State.Enabled = $true;  Write-GuardEvent $EvtQueue 'status' @{ Text = 'guard enabled' } }
            'Disable'      { $State.Enabled = $false; Write-GuardEvent $EvtQueue 'status' @{ Text = 'guard disabled' } }
            'ObserveOnly'  { $State.ObserveOnly = [bool]$cmd.Value; Write-GuardEvent $EvtQueue 'status' @{ Text = $(if ($State.ObserveOnly) { 'observe only' } else { 'auto switch enabled' }) } }
            'Pause'        {
                $minutes = 30
                if ($null -ne $cmd.Value) { $minutes = [int]$cmd.Value }
                $State.HoldUntil = (Get-Date).AddMinutes($minutes)
                $State.HoldReason = 'manual_pause'
                Write-GuardEvent $EvtQueue 'status' @{ Text = ('paused ' + $minutes + ' min') }
            }
            'SetGroup'     {
                $State.Group = [string]$cmd.Value
                $State.CurrentNode = ""
                $State.LastSetNode = ""
                $State.FailStreak = 0
                $State.DwellSec = 0
                $State.DwellCount = 0
                $State.NextL0At = [datetime]::MinValue
                $State.ForceRerank = $true
                Write-GuardEvent $EvtQueue 'status' @{ Text = ('guard group: ' + $State.Group) }
            }
            'PinNode'      {
                $State.PinnedNode = [string]$cmd.Value
                $State.ForceRerank = $true
                Write-GuardEvent $EvtQueue 'status' @{ Text = $(if ([string]::IsNullOrWhiteSpace($State.PinnedNode)) { 'pin cleared' } else { ('pinned: ' + $State.PinnedNode) }) }
            }
            'Rerank'       {
                $State.ForceRerank = $true
                $State.NextL0At = [datetime]::MinValue
                Write-GuardEvent $EvtQueue 'status' @{ Text = 'rerank requested' }
            }
            default        { Write-GuardEvent $EvtQueue 'status' @{ Text = ('unknown command: ' + $name) } }
        }
        $cmd = $null
    }
}

function Get-TagsByNode {
    param([object]$Paths, [object]$Config)
    $map = @{}
    $disk = Read-JsonSafe -Path $Paths.TagsPath
    if ($null -ne $Config.Tags -and $null -ne $Config.Tags.Manual) {
        foreach ($p in $Config.Tags.Manual.PSObject.Properties) { $map[$p.Name] = @($p.Value) }
    }
    if ($null -ne $disk -and $null -ne $disk.Manual) {
        foreach ($p in $disk.Manual.PSObject.Properties) { $map[$p.Name] = @($p.Value) }
    }
    return $map
}

function Write-Decision {
    param([hashtable]$State, [object]$Paths, $EvtQueue, [string]$Trigger, [string]$Evidence,
          [string]$TestDecision, [string]$CandidatePool, [long]$BytesUsed,
          [string]$SwitchDecision, [string]$SwitchResult, [string]$RollbackResult, [string]$SequenceId = '')
    $rec = New-DecisionRecord -At (Get-Date) -Trigger $Trigger -Evidence $Evidence `
        -TestDecision $TestDecision -CandidatePool $CandidatePool -BytesUsed $BytesUsed `
        -SwitchDecision $SwitchDecision -SwitchResult $SwitchResult -RollbackResult $RollbackResult
    $line = Format-DecisionLine -Decision $rec
    Write-GuardLog -Path $Paths.GuardLog -Line $line
    $State.DecisionCount = [int]$State.DecisionCount + 1
    Write-GuardEvent $EvtQueue 'decision' @{ Text = $line; RuleId = $Trigger; SequenceId = $SequenceId }
}

function Invoke-GuardSwitch {
    param([hashtable]$State, [object]$Config, [object]$Client, [object]$Paths, $EvtQueue,
          [string[]]$Candidates, [string]$Reason, $CancelToken, $Arbiter = $null)
    $prev = [string]$State.CurrentNode
    if ([string]::IsNullOrWhiteSpace($prev)) { return $false }
    # Announce that the selector is temporarily parked on candidates: the auto
    # optimiser must not start a retest while the guard is measuring.
    if ($null -ne $Arbiter) { try { $Arbiter['TestRunning'] = $true; $Arbiter['RetestOriginal'] = $prev } catch {} }
    try {
    $accept = @{}
    $triedBytes = 0L
    $cap = Get-EffectiveByteCap -RequestedCap ([long]$Config.Guard.Budget.L1MaxMB * $script:MB) `
        -RemainingDailyBytes ([long]$Config.Guard.Budget.DailyMB * $script:MB - [long]$State.Budget.UsedBytes) `
        -PerRunBytes ([long]$Config.Guard.Budget.PerRunMB * $script:MB) `
        -MaxNodeBytes ([long]$Config.Test.MaxBytesPerNode)
    # 验收必须下载“有实体载荷”的地址：generate_204 只有几十字节，永远过不了
    # MinPayloadBytes 检查，会让每次切换都判失败并回滚。
    $verifyUrls = @()
    try { $verifyUrls = @($Config.Test.SpeedTestUrls | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }) } catch { $verifyUrls = @() }
    if ($verifyUrls.Count -eq 0) { $verifyUrls = @([string]$Config.Test.L0Url) }
    $histRows = @()
    try { $histRows = @(Read-HistorySamples -Path $Paths.HistoryCsv -Limit 2000) } catch { $histRows = @() }
    $seq = New-SwitchSequence -Trigger ([string]$Reason) -DataRoot ([string]$Paths.DataRoot) `
        -SequenceType 'GUARD_EVALUATION' -Group ([string]$State.Group) -OriginalNode $prev -LastKnownGood $prev `
        -DecisionId ([string]$State.LastDecisionId)
    $stepOrder = 0
    foreach ($c in @($Candidates)) {
        if ($CancelToken.IsCancellationRequested) { break }
        if ([bool]$seq.Aborted) { break }
        $stepOrder++
        $put = Invoke-SwitchStep -Client $Client -GroupName $State.Group -NodeName $c -DataRoot $Paths.DataRoot `
            -Kind 'guard-candidate' -SequenceId $seq.SequenceId -StepOrder $stepOrder -Arbiter $Arbiter
        [void](Add-SwitchStep -Sequence $seq -Step $put)
        if ([bool]$seq.Aborted) {
            Write-GuardEvent $EvtQueue 'error' @{ Kind = [string]$put.Reason; Message = ('guard sequence aborted at ' + $c) }
            break
        }
        if (-not $put.Ok) { $State.Blacklist[$c] = (Get-Date).AddMinutes([int]$Config.Guard.Switch.BlacklistMin); continue }
        $State.LastSetNode = $c
        $State.LastSetAt = Get-Date
        Start-Sleep -Seconds ([int]$Config.Guard.Switch.VerifyDelaySec)
        $delay = Get-NodeDelay -Client $Client -NodeName $c -TimeoutMs 3000
        $mbps = 0.0
        $candBytes = 0L   # 单节点载荷，不能跨候选累加，否则后面的节点会“借用”前一个的字节
        if ($delay.Ok) {
            $r = Invoke-SpeedMeter -ProxyUrl $Config.Proxy -Urls $verifyUrls `
                -WarmupSeconds 0 -MeasureSeconds ([int]$Config.Guard.Switch.VerifyDelaySec + 1) `
                -Streams 1 -ByteCap $cap -Token $CancelToken
            if ($null -ne $r) {
                $candBytes = [long]$r.TotalBytes
                if ($r.Success) { $mbps = [double]$r.AverageMbps }
            }
            $triedBytes += $candBytes
        }
        $base = Get-Baseline -Rows $histRows -Node $c -Bucket (Get-TimeBucket -Now (Get-Date)) -MinSamples 3
        $acc = Test-Acceptance -DelayMs $(if ($delay.Ok) { $delay.DelayMs } else { $null }) -Mbps $mbps -Bytes $candBytes -Baseline $base -Cfg $Config.Guard
        $accept[$c] = $acc
    }
    if ($CancelToken.IsCancellationRequested) {
        # Never leave the selector parked on a candidate that was only being tested.
        # 这里以前是 `$null = Set-Node`：结果被丢弃，日志说已还原、代理组其实还在候选上。
        $stepOrder++
        $rb = Invoke-SwitchStep -Client $Client -GroupName $State.Group -NodeName $prev -DataRoot $Paths.DataRoot `
            -Kind 'guard-restore-cancel' -SequenceId $seq.SequenceId -StepOrder $stepOrder -Arbiter $Arbiter -Verify
        [void](Add-SwitchStep -Sequence $seq -Step $rb)
        [void](Complete-SwitchSequence -Sequence $seq -SpeedVerified $false)
        if (-not ($rb.Ok -and $rb.Verified)) {
            Write-GuardEvent $EvtQueue 'error' @{ Kind = [string]$rb.Reason; Message = ('cancel restore failed, selector may be parked on ' + [string]$State.LastSetNode) }
        }
        $State.CurrentNode = $prev
        return $false
    }
    $plan = Get-SwitchPlanResult -Candidates $Candidates -OriginalNode $prev -AcceptanceByNode $accept `
        -MaxCandidates ([int]$Config.Guard.Trigger.MaxCandidates) -BlacklistMin ([int]$Config.Guard.Switch.BlacklistMin) -Now (Get-Date)
    $State.Budget.UsedBytes = [long]$State.Budget.UsedBytes + $triedBytes
    foreach ($k in $plan.Blacklist.Keys) { $State.Blacklist[$k] = $plan.Blacklist[$k] }

    if ($plan.Ok) {
        $stepOrder++
        $final = Invoke-SwitchStep -Client $Client -GroupName $State.Group -NodeName ([string]$plan.Chosen) -DataRoot $Paths.DataRoot `
            -Kind 'guard-apply' -SequenceId $seq.SequenceId -StepOrder $stepOrder -Arbiter $Arbiter -Verify
        [void](Add-SwitchStep -Sequence $seq -Step $final)
        if ($final.Ok -and $final.Verified) {
            [void](Complete-SwitchSequence -Sequence $seq -SpeedVerified $true)
            $State.CurrentNode = [string]$plan.Chosen
            $State.SwitchHistory += (Get-Date)
            $State.LastSwitchAt = Get-Date
            Write-Decision -State $State -Paths $Paths -EvtQueue $EvtQueue -Trigger $Reason `
                -Evidence ('acceptance ' + $plan.Chosen) -TestDecision 'L1' -CandidatePool ($Candidates -join ',') `
                -BytesUsed $triedBytes -SwitchDecision 'switch' -SwitchResult ([string]$plan.Chosen) -RollbackResult 'none' `
                -SequenceId $seq.SequenceId
            Write-GuardEvent $EvtQueue 'switch' @{ From = $prev; To = ([string]$plan.Chosen); Reason = $Reason; Ok = $true; SequenceId = $seq.SequenceId }
            return $true
        }
    }
    # rollback
    $stepOrder++
    $rbk = Invoke-SwitchStep -Client $Client -GroupName $State.Group -NodeName $prev -DataRoot $Paths.DataRoot `
        -Kind 'guard-rollback' -SequenceId $seq.SequenceId -StepOrder $stepOrder -Arbiter $Arbiter -Verify
    [void](Add-SwitchStep -Sequence $seq -Step $rbk)
    [void](Complete-SwitchSequence -Sequence $seq -SpeedVerified $false)
    if (-not ($rbk.Ok -and $rbk.Verified)) {
        Write-GuardEvent $EvtQueue 'error' @{ Kind = [string]$rbk.Reason; Message = 'rollback did not restore the original node' }
    }
    $State.CurrentNode = $prev
    $State.HoldUntil = (Get-Date).AddMinutes(30)
    $State.HoldReason = 'all_candidates_failed'
    Write-Decision -State $State -Paths $Paths -EvtQueue $EvtQueue -Trigger $Reason `
        -Evidence 'all candidates failed' -TestDecision 'L1' -CandidatePool ($Candidates -join ',') `
        -BytesUsed $triedBytes -SwitchDecision 'rollback' -SwitchResult 'none' -RollbackResult $prev `
        -SequenceId $seq.SequenceId
    Write-GuardEvent $EvtQueue 'switch' @{ From = $prev; To = $prev; Reason = $Reason; Ok = $false; Rollback = $true; SequenceId = $seq.SequenceId }
    return $false
    } finally {
        if ($null -ne $Arbiter) { try { $Arbiter['TestRunning'] = $false; $Arbiter['RetestOriginal'] = '' } catch {} }
    }
}

function Invoke-GuardTick {
    param([hashtable]$State, [object]$Config, [object]$Client, [object]$Paths, $EvtQueue, $CancelToken, $CmdQueue = $null, $Arbiter = $null)
    $now = Get-Date
    if ($null -ne $CmdQueue) {
        Receive-GuardCommands -CmdQueue $CmdQueue -State $State -Config $Config -EvtQueue $EvtQueue
    }
    $forceRerank = [bool]$State.ForceRerank
    $State.ForceRerank = $false
    if (-not $State.Enabled) {
        if ($null -ne $Arbiter) { try { $Arbiter['GuardOwnsSwitch'] = $false } catch {} }
        return
    }

    # Publish whether the guard is the switch authority right now. The auto optimiser
    # reads this flag and degrades to observation instead of fighting for the selector.
    $owns = -not [bool]$State.ObserveOnly
    if ($null -ne $State.HoldUntil -and $now -lt $State.HoldUntil) { $owns = $false }
    if ($null -ne $Arbiter) {
        try {
            $Arbiter['GuardOwnsSwitch'] = $owns
            $Arbiter['GuardHoldUntil'] = $State.HoldUntil
        } catch {}
    }

    # Respect manual pause and controller backoff before making any request.
    if ($null -ne $State.HoldUntil -and $now -lt $State.HoldUntil) { return }
    if ($null -ne $State.NextControllerAttemptAt -and $now -lt $State.NextControllerAttemptAt) { return }

    $ver = Test-Controller -Client $Client
    if (-not $ver.Ok) {
        $State.ControllerFailStreak = [int]$State.ControllerFailStreak + 1
        $kind = 'ConnRefused'
        if ($null -ne $ver.Error -and -not [string]::IsNullOrWhiteSpace([string]$ver.Error.Kind)) { $kind = [string]$ver.Error.Kind }
        $fault = Test-ControllerFault -ErrorKind $kind -ConsecutiveFailures ([int]$State.ControllerFailStreak)
        $backoff = 10
        if ($fault.Hold) {
            $backoff = [int]$fault.BackoffSec
            if ($backoff -le 0) { $backoff = 300 }   # 401 must not retry every second.
            $State.HoldUntil = $now.AddSeconds($backoff)
            $State.HoldReason = 'controller_fault'
            $State.NextControllerAttemptAt = $now.AddSeconds($backoff)
        } else {
            $State.NextControllerAttemptAt = $now.AddSeconds(10)
        }
        Write-GuardEvent $EvtQueue 'status' @{ Text = ('controller ' + $kind + ' - retry in ' + $backoff + 's') }
        return
    }
    $State.ControllerFailStreak = 0
    $State.NextControllerAttemptAt = [datetime]::MinValue
    if ($State.HoldReason -eq 'controller_fault') { $State.HoldReason = '' }

    # Current node + manual override detection
    $cur = Get-CurrentNode -Client $Client -GroupName $State.Group
    if ($cur.Ok -and -not [string]::IsNullOrWhiteSpace([string]$cur.Node)) {
        $mo = Test-ManualOverride -ObservedNode ([string]$cur.Node) -State $State -Now $now -Cfg $Config
        if ($mo.Override) {
            $freshHold = ($null -eq $State.HoldUntil -or $now -ge $State.HoldUntil)
            $State.HoldUntil = $mo.HoldUntil
            $State.HoldReason = 'manual_override'
            $State.FailStreak = 0; $State.DwellSec = 0; $State.DwellCount = 0
            # Accept the observed node as the new baseline, otherwise the next
            # tick would flag the same node as a manual override again.
            $State.CurrentNode = [string]$cur.Node
            if ($freshHold) {
                Write-GuardEvent $EvtQueue 'status' @{ Text = 'manual override - yielding 10 min' }
            }
            return
        }
        $State.CurrentNode = [string]$cur.Node
    }
    if ($null -ne $State.HoldUntil -and $now -lt $State.HoldUntil) { return }

    # Config is the source of truth for the pin unless a PinNode command overrode it this tick.
    if ([string]$State.PinnedNode -ne [string]$Config.Guard.PinNode) { $State.PinnedNode = [string]$Config.Guard.PinNode }
    $tags = Get-TagsByNode -Paths $Paths -Config $Config

    # L0 sampling: trigger signals are only valid for a fresh sample.
    $sampled = $false
    $u = $null
    if ($now -ge $State.NextL0At -and -not [string]::IsNullOrWhiteSpace($State.CurrentNode)) {
        $d = Get-NodeDelay -Client $Client -NodeName $State.CurrentNode -TimeoutMs 3000
        $sample = @{ Ok = $d.Ok; DelayMs = $(if ($d.Ok) { $d.DelayMs } else { $null }) }
        $u = Update-SampleState -State $State -Sample $sample -Cfg $Config.Guard
        $State.LastDelay[$State.CurrentNode] = $(if ($d.Ok) { $d.DelayMs } else { 'timeout' })
        $State.NextL0At = $now.AddSeconds([int]$Config.Guard.Trigger.L0IntervalSec)
        $sampled = $true
        Write-GuardEvent $EvtQueue 'sample' @{ Node = $State.CurrentNode; DelayMs = $sample.DelayMs; Ok = $sample.Ok }
    }

    $trigger = ''
    if ($sampled -and (Test-FailureThreshold -FailStreak $State.FailStreak -Threshold ([int]$Config.Guard.Failure.ConsecutiveFailures)).Failed) {
        $trigger = 'consecutive_l0_failure'
    } elseif ($sampled -and $null -ne $u -and [bool]$u.ExcludeNow) {
        $trigger = 'delay_hard_limit'
    } elseif ($sampled -and $null -ne $u -and [bool]$u.TriggerL1) {
        $trigger = 'delay_warn_dwell'
    } elseif ($forceRerank) {
        $trigger = 'manual_rerank'
    } elseif (-not [string]::IsNullOrWhiteSpace([string]$State.PinnedNode)) {
        $pinTags = @()
        if ($tags.ContainsKey([string]$State.PinnedNode)) { $pinTags = @($tags[[string]$State.PinnedNode]) }
        $pf = Test-PinConflict -PinNode ([string]$State.PinnedNode) -ExcludeTags @($Config.Guard.ExcludeTags) -NodeTags $pinTags
        if ($pf.Conflict) {
            $State.PinConflict = $true
            $trigger = 'pin_conflict'
        } elseif ([string]$State.CurrentNode -ne [string]$State.PinnedNode) {
            $State.PinConflict = $false
            $trigger = 'pin_enforce'
        } else {
            $State.PinConflict = $false
        }
    } else {
        $State.PinConflict = $false
    }
    if ([string]::IsNullOrWhiteSpace($trigger)) { $State.LastTrigger = ''; return }

    # Avoid writing the same standing trigger every second; log new samples/changes only.
    $newDecision = $sampled -or $forceRerank -or ($State.LastTrigger -ne $trigger)
    $State.LastTrigger = $trigger
    if (-not $newDecision) { return }

    if ($State.ObserveOnly) {
        Write-Decision -State $State -Paths $Paths -EvtQueue $EvtQueue -Trigger $trigger `
            -Evidence ('failStreak=' + $State.FailStreak + ' dwell=' + $State.DwellSec) -TestDecision 'none' `
            -CandidatePool '' -BytesUsed 0L -SwitchDecision 'observe_only' -SwitchResult 'none' -RollbackResult 'none'
        return
    }

    # Build gates. Traffic and "someone is testing right now" must be real values:
    # v2.4 passed 0/false here, which made idle_gate and test_running permanently
    # false and let the guard switch during downloads and during a full retest.
    $gk = Test-GroupTypeSwitchable -Proxies (Get-GroupMap -Client $Client).Data -GroupName $State.Group
    $planned = [long]$Config.Guard.Budget.L1MaxMB * $script:MB
    $bps = Measure-GuardTraffic -Client $Client -CancelToken $CancelToken
    if ($bps -le 0 -and $null -ne $Arbiter) { try { $bps = [double]$Arbiter['BytesPerSec'] } catch { $bps = 0.0 } }
    if ($bps -gt 0 -and $null -ne $Arbiter) { try { $Arbiter['BytesPerSec'] = $bps } catch {} }
    $testRunning = $false
    if ($null -ne $Arbiter) { try { $testRunning = [bool]$Arbiter['TestRunning'] } catch {} }
    if ($null -ne $Arbiter -and [bool]$Arbiter['AutoObserving']) { $testRunning = $false }
    $gates = Test-SwitchGates -State $State -Cfg $Config.Guard -Now $now -AutoSwitchEnabled $State.Enabled `
        -GroupKind $gk -ControllerOk $ver.Ok -PlannedBytes $planned -BytesPerSec $bps -TestRunning $testRunning
    if (-not $gates.Ok) {
        Write-Decision -State $State -Paths $Paths -EvtQueue $EvtQueue -Trigger $trigger `
            -Evidence ('gates=' + $gates.Reason) -TestDecision 'none' -CandidatePool '' -BytesUsed 0L `
            -SwitchDecision 'blocked' -SwitchResult 'none' -RollbackResult 'none'
        return
    }

    $poolCfg = $Config.Guard
    $pool = Get-CandidatePool -Proxies (Get-GroupMap -Client $Client).Data -GroupName $State.Group `
        -State $State -Cfg $poolCfg -Now $now -TagsByNode $tags
    # 订阅信息项（剩余流量/套餐到期…）永远不是候选节点
    $usable = @()
    $namePattern = ''
    try { $namePattern = [string]$Config.Test.ExcludeNamePattern } catch {}
    foreach ($n in @($pool.Nodes)) {
        $nu = Test-NodeNameUsable -Name ([string]$n) -Pattern $namePattern
        if ($nu.Usable) { $usable += [string]$n }
    }
    if ($trigger -eq 'pin_enforce') {
        $cands = @($usable | Where-Object { $_ -eq [string]$State.PinnedNode })
    } else {
        $cands = @($usable | Where-Object { $_ -ne $State.CurrentNode } | Select-Object -First ([int]$Config.Guard.Trigger.MaxCandidates))
    }
    if ($cands.Count -eq 0) {
        Write-Decision -State $State -Paths $Paths -EvtQueue $EvtQueue -Trigger $trigger `
            -Evidence 'empty candidate pool' -TestDecision 'none' -CandidatePool '' -BytesUsed 0L `
            -SwitchDecision 'no_switch' -SwitchResult 'none' -RollbackResult 'none'
        return
    }
    $cands = @(Sort-GuardCandidates -Nodes $cands -State $State)
    $null = Invoke-GuardSwitch -State $State -Config $Config -Client $Client -Paths $Paths -EvtQueue $EvtQueue `
        -Candidates $cands -Reason $trigger -CancelToken $CancelToken -Arbiter $Arbiter
}

function Start-GuardLoop {
    param([object]$Config, [object]$Paths, [object]$Client, $CmdQueue, $EvtQueue, $CancelToken, $Arbiter = $null)
    $state = Restore-GuardState -Paths $Paths -Config $Config
    try {
        while (-not $CancelToken.IsCancellationRequested) {
            $t0 = Get-Date
            try {
                Invoke-GuardTick -State $state -Config $Config -Client $Client -Paths $Paths `
                    -EvtQueue $EvtQueue -CancelToken $CancelToken -CmdQueue $CmdQueue -Arbiter $Arbiter
                if (($t0 - $state.LastStateWrite).TotalSeconds -ge 5) {
                    Save-GuardState -State $state -Paths $Paths
                    $state.LastStateWrite = $t0
                    Write-GuardEvent $EvtQueue 'budget' @{ UsedMB = [math]::Round([double]$state.Budget.UsedBytes / $script:MB, 1); DailyMB = [int]$Config.Guard.Budget.DailyMB }
                }
            } catch {
                Write-GuardEvent $EvtQueue 'alert' @{ Level = 'error'; Text = $_.Exception.Message }
            }
            [void]$CancelToken.WaitHandle.WaitOne(1000)
        }
    } finally {
        Save-GuardState -State $state -Paths $Paths
        Write-GuardEvent $EvtQueue 'status' @{ Text = 'guard loop stopped' }
    }
}

Set-Alias -Name Emit-Guard -Value Write-GuardEvent
Export-ModuleMember -Function New-GuardQueues, New-GuardState, Restore-GuardState, Save-GuardState, `
    Invoke-GuardTick, Start-GuardLoop, Receive-GuardCommands, Write-GuardEvent, Get-TagsByNode -Alias Emit-Guard

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
# Run-GuardTests.ps1 - guard engine offline integration (PowerShell 5.1)
# Mock Controller only. ObserveOnly is forced so NO PUT is ever issued.
# Verifies: module load, state restore/save, single tick under mock,
# observe-only never switches, command queue, clean cancellation within grace period.

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$base = Split-Path -Parent $root
$lib = Join-Path $base "lib"

Import-Module (Join-Path $lib "Core.psm1") -Force -WarningAction SilentlyContinue
Import-Module (Join-Path $lib "ClashApi.psm1") -Force -WarningAction SilentlyContinue
Import-Module (Join-Path $lib "Config.psm1") -Force -WarningAction SilentlyContinue
Import-Module (Join-Path $lib "Guard.psm1") -Force -WarningAction SilentlyContinue
Import-Module (Join-Path $root "Mock-Controller.psm1") -Force -WarningAction SilentlyContinue

$script:Pass = 0
$script:Fail = 0
function Check {
    param([string]$Name, [bool]$Condition, [string]$Detail)
    if ($Condition) { $script:Pass++; Write-Output ("PASS | " + $Name + " | " + $Detail) }
    else { $script:Fail++; Write-Output ("FAIL | " + $Name + " | " + $Detail) }
}

$tmp = Join-Path $env:TEMP ("v2guard-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
$mock = $null
try {
    # G01 module load + exported functions
    $cmds = @('New-GuardQueues','New-GuardState','Restore-GuardState','Save-GuardState','Invoke-GuardTick','Start-GuardLoop')
    $all = $true
    foreach ($c in $cmds) { if ($null -eq (Get-Command $c -ErrorAction SilentlyContinue)) { $all = $false } }
    Check "G01 守护模块导出" $all ($cmds -join ',')

    # G02 queues + token
    $q = New-GuardQueues
    Check "G02 队列与取消令牌" ($null -ne $q.CmdQueue -and $null -ne $q.EvtQueue -and $null -ne $q.CancelToken) "queues ready"

    # G03 state round-trip (with budget/blacklist maps)
    $cfg = New-ConfigV2
    $paths = Initialize-V2Paths -Root $tmp
    $s = New-GuardState -Config $cfg
    $s.CurrentNode = "Node-A"
    $s.LastSetNode = "Node-A"
    $s.Budget.UsedBytes = 12345L
    $s.Blacklist["Node-C"] = (Get-Date).AddMinutes(10)
    $s.SwitchHistory += (Get-Date)
    Save-GuardState -State $s -Paths $paths
    $s2 = Restore-GuardState -Paths $paths -Config $cfg
    Check "G03 状态持久化往返" ($s2.CurrentNode -eq "Node-A" -and $s2.Budget.UsedBytes -eq 12345L -and $s2.Blacklist.ContainsKey("Node-C") -and @($s2.SwitchHistory).Count -eq 1) `
        "node=$($s2.CurrentNode) bytes=$($s2.Budget.UsedBytes) blacklist=$($s2.Blacklist.ContainsKey('Node-C')) history=$(@($s2.SwitchHistory).Count)"

    # G04 single tick against mock, ObserveOnly forced -> no PUT, no throw
    $mock = Start-MockController
    $client = New-ClashApi -BaseUrl $mock.BaseUrl -Secret "" -TimeoutSec 5
    $cfg.Guard.Group = "GLOBAL"
    $cfg.Guard.Enabled = $true
    $cfg.Guard.ObserveOnly = $true
    $st = New-GuardState -Config $cfg
    $st.CurrentNode = "Node-A"
    $st.FailStreak = 5
    # Force L0 failure so the observe-only decision path is actually exercised
    # (a successful sample would reset FailStreak and produce no trigger by design).
    Set-MockDelay -Mock $mock -Node "Node-A" -Value "timeout"
    $q2 = New-GuardQueues
    $err = $null
    try { Invoke-GuardTick -State $st -Config $cfg -Client $client -Paths $paths -EvtQueue $q2.EvtQueue -CancelToken $q2.CancelToken -CmdQueue $q2.CmdQueue } catch { $err = $_ }
    $events = @()
    $e = $null
    while ($q2.EvtQueue.TryDequeue([ref]$e)) { $events += $e; $e = $null }
    $switches = @(Get-MockSwitches -Mock $mock).Count
    $decision = @($events | Where-Object { $_.Kind -eq 'decision' })
    Check "G04 单次 tick + 观察模式不切换" ($null -eq $err -and $switches -eq 0 -and $decision.Count -ge 1) `
        "err=$($null -eq $err) mockPUT=$switches decisionEvents=$($decision.Count)"

    # G05 command queue: Enable/Disable/Pause processed
    $q3 = New-GuardQueues
    $st3 = New-GuardState -Config $cfg
    $q3.CmdQueue.Enqueue(@{ Cmd = 'Disable' })
    $q3.CmdQueue.Enqueue(@{ Cmd = 'Pause'; Value = 5 })
    Receive-GuardCommands -CmdQueue $q3.CmdQueue -State $st3 -Config $cfg -EvtQueue $q3.EvtQueue
    Check "G05 命令队列" ((-not $st3.Enabled) -and ($null -ne $st3.HoldUntil) -and $st3.HoldUntil -gt (Get-Date)) `
        "enabled=$($st3.Enabled) holdUntil=$($st3.HoldUntil)"

    # G06 cancellation: start loop in same runspace, cancel immediately, must stop < 5s
    $cfg.Guard.Enabled = $false
    $q4 = New-GuardQueues
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    # Use a real runspace (same as the UI): object references survive, unlike Start-Job serialization.
    $rs = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
    $rs.Open()
    $ps = [System.Management.Automation.PowerShell]::Create()
    $ps.Runspace = $rs
    $loopScript = {
        param($Cfg, $Paths, $BaseUrl, $Token, $LibDir)
        Import-Module (Join-Path $LibDir 'Core.psm1') -WarningAction SilentlyContinue
        Import-Module (Join-Path $LibDir 'ClashApi.psm1') -WarningAction SilentlyContinue
        Import-Module (Join-Path $LibDir 'Config.psm1') -WarningAction SilentlyContinue
        Import-Module (Join-Path $LibDir 'Guard.psm1') -WarningAction SilentlyContinue
        $cl = New-ClashApi -BaseUrl $BaseUrl -Secret "" -TimeoutSec 3
        $cq = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
        $eq = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
        Start-GuardLoop -Config $Cfg -Paths $Paths -Client $cl -CmdQueue $cq -EvtQueue $eq -CancelToken $Token
        "stopped"
    }
    $null = $ps.AddScript($loopScript).AddArgument($cfg).AddArgument($paths).AddArgument($mock.BaseUrl).AddArgument($q4.CancelToken).AddArgument($lib)
    $async = $ps.BeginInvoke()
    Start-Sleep -Milliseconds 400
    $q4.CancelTokenSource.Cancel()
    $ih = $async.AsyncWaitHandle
    $done = $ih.WaitOne(5000)
    $sw.Stop()
    $result = $null
    if ($done) { $result = ($ps.EndInvoke($async) | Select-Object -Last 1) }
    try { $ps.Dispose() } catch {}
    try { $rs.Close(); $rs.Dispose() } catch {}
    Check "G06 取消后 5 秒内退出" ($done -and $result -eq 'stopped' -and $sw.Elapsed.TotalSeconds -lt 5) `
        "elapsed=$([math]::Round($sw.Elapsed.TotalSeconds,2))s result=$result"

    # G07 current config group wins over stale state.json group
    $oldCfg = New-ConfigV2
    $oldCfg.Guard.Group = 'OldGroup'
    $oldState = New-GuardState -Config $oldCfg
    Save-GuardState -State $oldState -Paths $paths
    $newCfg = New-ConfigV2
    $newCfg.Guard.Group = 'NewGroup'
    $restoredCfg = Restore-GuardState -Paths $paths -Config $newCfg
    Check "G07 守护组以当前配置为准" ($restoredCfg.Group -eq 'NewGroup') "group=$($restoredCfg.Group)"

    # G08 Rerank / SetGroup commands are actually consumed
    $q5 = New-GuardQueues
    $st5 = New-GuardState -Config $newCfg
    $q5.CmdQueue.Enqueue(@{ Cmd = 'Rerank' })
    $q5.CmdQueue.Enqueue(@{ Cmd = 'SetGroup'; Value = 'NewGroup' })
    Receive-GuardCommands -CmdQueue $q5.CmdQueue -State $st5 -Config $newCfg -EvtQueue $q5.EvtQueue
    Check "G08 Rerank/SetGroup 命令" ($st5.ForceRerank -and $st5.Group -eq 'NewGroup') "force=$($st5.ForceRerank) group=$($st5.Group)"

    # Restart mock after the cancelled runspace: its listener can be torn down
    # when that runspace is disposed, which would otherwise make later ticks fail.
    Stop-MockController -Mock $mock
    $mock = Start-MockController
    $client = New-ClashApi -BaseUrl $mock.BaseUrl -Secret "" -TimeoutSec 5

    # G10 standing trigger is not logged every second if no new sample arrives
    $st10 = New-GuardState -Config $cfg
    $st10.Enabled = $true
    $st10.ObserveOnly = $true
    $st10.CurrentNode = 'Node-A'
    $st10.FailStreak = 5
    $st10.NextL0At = [datetime]::MinValue
    $q10 = New-GuardQueues
    Set-MockDelay -Mock $mock -Node 'Node-A' -Value 'timeout'
    Invoke-GuardTick -State $st10 -Config $cfg -Client $client -Paths $paths -EvtQueue $q10.EvtQueue -CancelToken $q10.CancelToken
    Invoke-GuardTick -State $st10 -Config $cfg -Client $client -Paths $paths -EvtQueue $q10.EvtQueue -CancelToken $q10.CancelToken
    $dcount = 0; $ev = $null
    while ($q10.EvtQueue.TryDequeue([ref]$ev)) { if ($ev.Kind -eq 'decision') { $dcount++ }; $ev = $null }
    Check "G10 持续触发不刷屏" ($dcount -eq 1) "decisionEvents=$dcount last=$($st10.LastTrigger) fail=$($st10.FailStreak) hold=$($st10.HoldUntil) cur=$($st10.CurrentNode)"

    # G11 pin enforcement uses real node tags and re-enforces a locked node
    $pinCfg = New-ConfigV2
    $pinCfg.Guard.Enabled = $true
    $pinCfg.Guard.ObserveOnly = $true
    $pinCfg.Guard.Group = 'GLOBAL'
    $pinCfg.Guard.PinNode = 'Node-A'
    $st11 = New-GuardState -Config $pinCfg
    $st11.Enabled = $true
    $st11.ObserveOnly = $true
    $st11.CurrentNode = 'Node-C'
    $st11.NextL0At = (Get-Date).AddMinutes(5)
    $mock.State["current"] = "Node-C"
    $q11 = New-GuardQueues
    Invoke-GuardTick -State $st11 -Config $pinCfg -Client $client -Paths $paths -EvtQueue $q11.EvtQueue -CancelToken $q11.CancelToken
    $pinDecision = $false; $ev11 = $null
    while ($q11.EvtQueue.TryDequeue([ref]$ev11)) { if ($ev11.Kind -eq 'decision' -and $ev11.Payload.Text -match 'pin_enforce') { $pinDecision = $true }; $ev11 = $null }
    Check "G11 锁定节点触发" $pinDecision "trigger=$($st11.LastTrigger) pin=$($st11.PinnedNode) cur=$($st11.CurrentNode) enabled=$($st11.Enabled) observe=$($st11.ObserveOnly) hold=$($st11.HoldUntil) next=$($st11.NextControllerAttemptAt)"

    # G12 controller failure sets a real retry backoff (no 1 Hz request storm)
    $badClient = New-ClashApi -BaseUrl 'http://127.0.0.1:1' -Secret '' -TimeoutSec 2
    $st9 = New-GuardState -Config $newCfg
    $st9.Enabled = $true
    $st9.ObserveOnly = $true
    $q9 = New-GuardQueues
    Invoke-GuardTick -State $st9 -Config $newCfg -Client $badClient -Paths $paths -EvtQueue $q9.EvtQueue -CancelToken $q9.CancelToken
    Check "G12 控制器故障退避" ($st9.ControllerFailStreak -eq 1 -and $st9.NextControllerAttemptAt -gt (Get-Date)) `
        "streak=$($st9.ControllerFailStreak) retryAt=$($st9.NextControllerAttemptAt) reason=$($st9.HoldReason)"

    Write-Output ""
    Write-Output ("SUMMARY: {0} PASS, {1} FAIL" -f $script:Pass, $script:Fail)
    if ($script:Fail -gt 0) { exit 1 }
}
finally {
    if ($null -ne $mock) { Stop-MockController -Mock $mock }
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

# v2.6.11（P0/P1）：把验收状态机、手动避让、手动慢提示、候选池过滤抽成纯函数后，这里对它们做行为级单测。
# 只测纯函数：不连控制器、不发请求、不写文件。
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'lib\Selector.psm1') -Force
$fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail) {
    if ($Ok) { "PASS $Name  ($Detail)" } else { "FAIL $Name  ($Detail)"; $script:fail++ }
}

$pol = New-SelectorPolicy

# ---------------------------------------------------------------- 切后验收状态机
# 15 秒确认好、30 秒确认坏、180 秒过期、空闲不累计 —— 全部 5 秒一个采样点。
$g = 0.0; $b = 0.0; $st = @()
1..4 | ForEach-Object {
    $v = Get-PostSwitchVerdict -AgeSec (10 * $_) -UserActive $true -Throughput 3.0 -GoodSec $g -BadSec $b -FloorMbps 0.5
    $g = $v.GoodSec; $b = $v.BadSec; $st += $v.State
}
Check 'T01 切后 15 秒达标 -> good' (($st[2] -eq 'good') -and ($g -ge 15)) ('states=' + ($st -join '>') + ' good=' + $g)

$g = 0.0; $b = 0.0; $st = @()
1..7 | ForEach-Object {
    $v = Get-PostSwitchVerdict -AgeSec (10 * $_) -UserActive $true -Throughput 0.2 -GoodSec $g -BadSec $b -FloorMbps 0.5
    $g = $v.GoodSec; $b = $v.BadSec; $st += $v.State
}
Check 'T02 切后 30 秒拉不动 -> bad' (($st[5] -eq 'bad') -and ($st[4] -eq 'waiting')) ('states=' + ($st -join '>'))

$g = 0.0; $b = 0.0
$v1 = Get-PostSwitchVerdict -AgeSec 5 -UserActive $true -Throughput 0.1 -GoodSec 0 -BadSec 0 -FloorMbps 0.5
$g = $v1.GoodSec; $b = $v1.BadSec
$v2 = Get-PostSwitchVerdict -AgeSec 10 -UserActive $true -Throughput 0.1 -GoodSec $g -BadSec $b -FloorMbps 0.5
$g = $v2.GoodSec; $b = $v2.BadSec
$v3 = Get-PostSwitchVerdict -AgeSec 15 -UserActive $true -Throughput 5.0 -GoodSec $g -BadSec $b -FloorMbps 0.5
$g = $v3.GoodSec; $b = $v3.BadSec
$v4 = Get-PostSwitchVerdict -AgeSec 20 -UserActive $true -Throughput 5.0 -GoodSec $g -BadSec $b -FloorMbps 0.5
$g = $v4.GoodSec; $b = $v4.BadSec
$v5 = Get-PostSwitchVerdict -AgeSec 25 -UserActive $true -Throughput 5.0 -GoodSec $g -BadSec $b -FloorMbps 0.5
Check 'T03 中间抖一下不误判（坏计数被好样本清零）' (($v3.BadSec -eq 0) -and ($v5.State -eq 'good')) ('v3 bad=' + $v3.BadSec + ' v5=' + $v5.State)

$v = Get-PostSwitchVerdict -AgeSec 30 -UserActive $false -Throughput 0.0 -GoodSec 10 -BadSec 20 -FloorMbps 0.5
Check 'T04 没人在用网时不判死（只等待，不累计）' (($v.State -eq 'waiting') -and ($v.GoodSec -eq 10) -and ($v.BadSec -eq 20)) ('state=' + $v.State + ' good=' + $v.GoodSec + ' bad=' + $v.BadSec)

$v180 = Get-PostSwitchVerdict -AgeSec 179 -UserActive $true -Throughput 0.1 -GoodSec 0 -BadSec 20 -FloorMbps 0.5
$v181 = Get-PostSwitchVerdict -AgeSec 181 -UserActive $true -Throughput 0.1 -GoodSec 0 -BadSec 20 -FloorMbps 0.5
Check 'T05 180 秒后才过期（到点前还能判）' (($v180.State -eq 'waiting') -and ($v181.State -eq 'expired')) ('179=' + $v180.State + ' 181=' + $v181.State)

$vFloor = Get-PostSwitchVerdict -AgeSec 5 -UserActive $true -Throughput 0.6 -GoodSec 0 -BadSec 30 -FloorMbps 0.5
Check 'T05b 地板之上的吞吐不会误判坏' ($vFloor.State -eq 'waiting' -and $vFloor.BadSec -eq 0) ('state=' + $vFloor.State + ' bad=' + $vFloor.BadSec)

# ---------------------------------------------------------------- 手动避让 & 慢提示
$now = Get-Date '2026-12-02 12:00:00'
Check 'T06 手动避让 9 分钟仍生效' ((Test-ManualHoldActive -LastManualAt $now.AddMinutes(-9) -Now $now -PauseMin 10)) '9min'
Check 'T06b 手动避让 11 分钟已解除' (-not (Test-ManualHoldActive -LastManualAt $now.AddMinutes(-11) -Now $now -PauseMin 10)) '11min'
Check 'T06c 没手动切换过就不避让' (-not (Test-ManualHoldActive -LastManualAt ([datetime]::MinValue) -Now $now -PauseMin 10)) 'minvalue'

$m14 = Test-ManualSlowNotice -HoldElapsedMin 14 -UserActive $true -AvgMbps60 3.0 -MinMbps 8 -AfterMin 15
$m15idle = Test-ManualSlowNotice -HoldElapsedMin 20 -UserActive $false -AvgMbps60 3.0 -MinMbps 8 -AfterMin 15
$m15ok = Test-ManualSlowNotice -HoldElapsedMin 20 -UserActive $true -AvgMbps60 30.0 -MinMbps 8 -AfterMin 15
$m15 = Test-ManualSlowNotice -HoldElapsedMin 15 -UserActive $true -AvgMbps60 7.9 -MinMbps 8 -AfterMin 15
$mAgain = Test-ManualSlowNotice -HoldElapsedMin 40 -UserActive $true -AvgMbps60 1.0 -MinMbps 8 -AlreadyNotified $true -AfterMin 15
Check 'T07 手动慢提示：15 分钟 + 在用网 + <8Mbps 才提示，且只一次' (($m14.Notify -eq $false) -and ($m15idle.Notify -eq $false) -and ($m15ok.Notify -eq $false) -and ($m15.Notify -eq $true) -and ($mAgain.Notify -eq $false)) ('14=' + $m14.Reason + ' idle=' + $m15idle.Reason + ' fast=' + $m15ok.Reason + ' hit=' + $m15.Reason + ' again=' + $mAgain.Reason)

# ---------------------------------------------------------------- 候选池：先过滤、再排序
function New-PoolStat([double]$Mbps, [double]$AgeHours, [int]$DelaySamples = 2) {
    $s = New-NodeStat
    $at = $now.AddHours(-1.0 * [Math]::Abs($AgeHours))
    1..([Math]::Max(1, $DelaySamples)) | ForEach-Object {
        $s = Update-NodeDelayStat -Stat $s -Ok $true -DelayMs 80 -Now $at -RoundId 'pool'
    }
    if ($Mbps -gt 0) { $s = Update-NodeSpeedStat -Stat $s -Mbps $Mbps -Now $at -RoundId 'pool' }
    return $s
}

$stats = @{}
$stats['CUR'] = New-PoolStat -Mbps 40 -AgeHours 0.2      # 当前节点：不参与候选池
$stats['FAST'] = New-PoolStat -Mbps 40 -AgeHours 0.2
$stats['FAST2'] = New-PoolStat -Mbps 62 -AgeHours 1.0
$stats['SLOW'] = New-PoolStat -Mbps 3 -AgeHours 0.2      # 低于 8 Mbps
$stats['STALE'] = New-PoolStat -Mbps 45 -AgeHours 8.0    # 速度证据超过 6 小时
$stats['NOSPEED'] = New-PoolStat -Mbps 0 -AgeHours 0.2   # 未知速度
$stats['BANNED'] = New-PoolStat -Mbps 50 -AgeHours 0.2   # 刚被判死 / 刚含泪离开

$pool = @(Get-ArchivePool -CurrentNode 'CUR' -Stats $stats -Policy $pol -MinSpeedMbps 8.0 -MaxAgeHours 6.0 `
    -Banned @{ 'BANNED' = $now.AddMinutes(-30) } -Banned2 @{ 'BANNED' = $now.AddMinutes(-5) } -BanMinutes 30.0 -Now $now)
$names = @($pool | ForEach-Object { [string]$_.Node })
Check 'T08 候选池：准入 + 6 小时速度证据 + 拉黑窗口' (($names.Count -eq 2) -and ($names -contains 'FAST') -and ($names -contains 'FAST2') -and (-not ($names -contains 'SLOW')) -and (-not ($names -contains 'STALE')) -and (-not ($names -contains 'NOSPEED')) -and (-not ($names -contains 'BANNED'))) ('pool=' + ($names -join ','))

$poolSelf = @(Get-ArchivePool -CurrentNode 'CUR' -Stats $stats -Policy $pol -MinSpeedMbps 8.0 -MaxAgeHours 6.0 -Now $now)
Check 'T08b 当前节点不出现在自己的候选池里' (-not (@($poolSelf | ForEach-Object { [string]$_.Node }) -contains 'CUR')) ('n=' + $poolSelf.Count)

# ---------------------------------------------------------------- 未知速度不放行（P0）
function New-Q([string]$Node, [double]$Score, $Mbps) {
    return [pscustomobject]@{
        Node = $Node; Score = $Score; Confidence = 0.9; Mbps = $Mbps
        HasData = $true; Degraded = $false; NEff = 9.0; HasSpeed = ($null -ne $Mbps)
    }
}
$curQ = New-Q 'A' 60.0 30.0
$candUnknown = New-Q 'B' 95.0 $null
$d1 = Get-SwitchDecision -CurrentNode 'A' -CurrentQuality $curQ -Candidates @($candUnknown) -Policy $pol `
    -Now $now -LastSwitchAt ([datetime]::MinValue) -SwitchHistory @() -Challengers @{}
Check 'T09 未知速度的候选不放行' (($d1.Action -eq 'keep') -and ($d1.BlockedGate -eq 'candidate_speed')) ('action=' + $d1.Action + ' gate=' + $d1.BlockedGate + ' code=' + $d1.ReasonCode)

$candKnown = New-Q 'B' 95.0 30.0
$chal = @{}
$d1a = Get-SwitchDecision -CurrentNode 'A' -CurrentQuality $curQ -Candidates @($candKnown) -Policy $pol -Now $now -LastSwitchAt ([datetime]::MinValue) -SwitchHistory @() -Challengers $chal
$chal = $d1a.Challengers
$d2 = Get-SwitchDecision -CurrentNode 'A' -CurrentQuality $curQ -Candidates @($candKnown) -Policy $pol -Now $now.AddMinutes(6) -LastSwitchAt ([datetime]::MinValue) -SwitchHistory @() -Challengers $chal
Check 'T10 有速度证据的候选照常走两轮确认' (($d2.Action -eq 'switch') -and ([string]$d2.SwitchTo -eq 'B')) ('action=' + $d2.Action + ' to=' + $d2.SwitchTo + ' streak=' + $d2.ChallengerStreak)

# ---------------------------------------------------------------- 两处 floor 的默认值与迁移
Import-Module (Join-Path $root 'lib\Core.psm1') -Force
Import-Module (Join-Path $root 'lib\Config.psm1') -Force
$cfg = New-ConfigV2
$slowFloor = [double]$cfg.Guard.AutoSwitch.SlowThroughputFloorMbps
$acceptFloor = [double]$cfg.Guard.AutoSwitch.PostSwitchAcceptanceFloorMbps
Check 'T11 默认两个 floor 都是 0.5' (($slowFloor -eq 0.5) -and ($acceptFloor -eq 0.5)) ('slow=' + $slowFloor + ' accept=' + $acceptFloor)

$legacy = New-ConfigV2
$legacy.Guard.AutoSwitch.PSObject.Properties.Remove('SlowThroughputFloorMbps')
$legacy.Guard.AutoSwitch.PSObject.Properties.Remove('PostSwitchAcceptanceFloorMbps')
$legacy.Guard.AutoSwitch.ThroughputFloorMbps = 0.8
$legacy | Add-Member -NotePropertyName ConfigSchemaVersion -NotePropertyValue 3 -Force
[void](Update-ConfigClamp -Config $legacy)
$sf = [double]$legacy.Guard.AutoSwitch.SlowThroughputFloorMbps
$af = [double]$legacy.Guard.AutoSwitch.PostSwitchAcceptanceFloorMbps
Check 'T12 旧键回填 + schema 升到 5' (($sf -eq 0.8) -and ($af -eq 0.8) -and ([int]$legacy.ConfigSchemaVersion -eq 5)) ('slow=' + $sf + ' accept=' + $af + ' schema=' + $legacy.ConfigSchemaVersion)

"RESULT fail=$script:fail"

# v2.6.12（阶段 A）：滚动测速选点 + 配置键迁移。只测纯函数与配置归一化，不连控制器、不发请求。
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'lib\Selector.psm1') -Force
Import-Module (Join-Path $root 'lib\Core.psm1') -Force
Import-Module (Join-Path $root 'lib\Config.psm1') -Force
$fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail) {
    if ($Ok) { "PASS $Name  ($Detail)" } else { "FAIL $Name  ($Detail)"; $script:fail++ }
}
$pol = New-SelectorPolicy
$now = Get-Date '2026-12-03 12:00:00'

# 造档案：ageMin = 上次测速距今多少分钟；speedSamples = 测过几次速度（0 = 从没测过）
function New-St([int]$AgeMin, [int]$SpeedSamples, [double]$Srtt = 40.0, [int]$DelaySamples = 3) {
    $s = New-NodeStat
    for ($i = 0; $i -lt $DelaySamples; $i++) {
        $s = Update-NodeDelayStat -Stat $s -Ok $true -DelayMs $Srtt -Now $now.AddMinutes(-1 * ($i + 1)) -RoundId ('d' + $i)
    }
    for ($i = 0; $i -lt $SpeedSamples; $i++) {
        $s = Update-NodeSpeedStat -Stat $s -Mbps 20.0 -Now $now.AddMinutes(-1 * $AgeMin) -RoundId ('s' + $i)
    }
    return $s
}

# ---------------------------------------------------------------- R01 最陈旧优先
$stats = @{}
$stats['A-old'] = New-St -AgeMin 480 -SpeedSamples 3
$stats['B-new'] = New-St -AgeMin 60 -SpeedSamples 3
$p = @(Select-RollingRetestNodes -Nodes @('A-old', 'B-new') -Stats $stats -Policy $pol -CurrentNode 'cur' -MaxNodes 2 -Now $now)
Check 'R01 名额1 给最陈旧节点' (($p.Count -eq 2) -and ([string]$p[0].Node -eq 'A-old') -and ([string]$p[0].Reason -eq 'stale')) ('picks=' + (($p | ForEach-Object { $_.Node + '/' + $_.Reason }) -join ','))
Check 'R02 没有探索对象时补次陈旧（不拿新鲜节点当探索）' (([string]$p[1].Node -eq 'B-new') -and ([string]$p[1].Reason -eq 'stale')) ('second=' + [string]$p[1].Node + '/' + [string]$p[1].Reason)

# ---------------------------------------------------------------- R03 探索名额给"从没测过速度"的节点
$stats = @{}
$stats['A-old'] = New-St -AgeMin 480 -SpeedSamples 3
$stats['N-new'] = New-St -AgeMin 0 -SpeedSamples 0
$p = @(Select-RollingRetestNodes -Nodes @('A-old', 'N-new') -Stats $stats -Policy $pol -CurrentNode 'cur' -MaxNodes 2 -Now $now)
Check 'R03 探索名额给没测过速度的节点' (($p.Count -eq 2) -and ([string]$p[1].Node -eq 'N-new') -and ([string]$p[1].Reason -eq 'explore')) ('picks=' + (($p | ForEach-Object { $_.Node + '/' + $_.Reason }) -join ','))

# ---------------------------------------------------------------- R04 组里有、档案里没有的节点也能被探索到
$stats = @{}
$stats['A-old'] = New-St -AgeMin 480 -SpeedSamples 3
$p = @(Select-RollingRetestNodes -Nodes @('A-old', 'Ghost') -Stats $stats -Policy $pol -CurrentNode 'cur' -MaxNodes 2 -Now $now)
Check 'R04 新节点（档案里没有）拿到探索名额' (([string]$p[1].Node -eq 'Ghost') -and ([string]$p[1].Reason -eq 'explore') -and ([double]$p[1].AgeHours -eq -1)) ('second=' + [string]$p[1].Node + ' age=' + [string]$p[1].AgeHours)

# ---------------------------------------------------------------- R05 当前节点不参与
$stats = @{}
$stats['A-old'] = New-St -AgeMin 480 -SpeedSamples 3
$stats['B-mid'] = New-St -AgeMin 300 -SpeedSamples 3
$p = @(Select-RollingRetestNodes -Nodes @('A-old', 'B-mid') -Stats $stats -Policy $pol -CurrentNode 'A-old' -MaxNodes 2 -Now $now)
Check 'R05 当前节点排除在测量队列之外' (($p.Count -eq 1) -and ([string]$p[0].Node -eq 'B-mid')) ('picks=' + (($p | ForEach-Object { $_.Node }) -join ','))

# ---------------------------------------------------------------- R06 不可测节点不花流量
$stats = @{}
$s = New-St -AgeMin 480 -SpeedSamples 3
$s.LockedUntil = $now.AddMinutes(30)
$stats['L-locked'] = $s
$stats['F-fail'] = New-St -AgeMin 500 (3)
$stats['F-fail'].FailStreak = 5
$stats['S-slow'] = New-St -AgeMin 520 -SpeedSamples 3 -Srtt 900.0
$stats['OK'] = New-St -AgeMin 400 -SpeedSamples 3
$stats['OK2'] = New-St -AgeMin 420 -SpeedSamples 3
$p = @(Select-RollingRetestNodes -Nodes @('L-locked', 'F-fail', 'S-slow', 'OK', 'OK2') -Stats $stats -Policy $pol -CurrentNode 'cur' -MaxNodes 2 -Now $now)
$pickedNames = @($p | ForEach-Object { [string]$_.Node })
Check 'R06 锁定/连击失败/延迟超限的节点不进测量队列' (($p.Count -eq 2) -and ($pickedNames -contains 'OK2') -and ($pickedNames -contains 'OK') -and ($pickedNames -notcontains 'L-locked') -and ($pickedNames -notcontains 'F-fail') -and ($pickedNames -notcontains 'S-slow')) ('picks=' + ($pickedNames -join ','))

# ---------------------------------------------------------------- R07 名额数 = 1 时只补最陈旧
$stats = @{}
$stats['A-old'] = New-St -AgeMin 480 -SpeedSamples 3
$stats['B-mid'] = New-St -AgeMin 300 -SpeedSamples 3
$p = @(Select-RollingRetestNodes -Nodes @('A-old', 'B-mid') -Stats $stats -Policy $pol -CurrentNode 'cur' -MaxNodes 1 -Now $now)
Check 'R07 名额=1 只返回最陈旧一个' (($p.Count -eq 1) -and ([string]$p[0].Node -eq 'A-old')) ('count=' + $p.Count)

# ---------------------------------------------------------------- R08 名额 > 2 时按陈旧序补满（配置允许 1..5）
$p = @(Select-RollingRetestNodes -Nodes @('A-old', 'B-mid') -Stats $stats -Policy $pol -CurrentNode 'cur' -MaxNodes 3 -Now $now)
Check 'R08 名额=3 时补满且不重复' (($p.Count -eq 2) -and ([string]$p[0].Node -eq 'A-old') -and ([string]$p[1].Node -eq 'B-mid')) ('count=' + $p.Count)

# ---------------------------------------------------------------- R09 没有候选时返回空
$empty = @(Select-RollingRetestNodes -Nodes @() -Stats @{} -Policy $pol -CurrentNode 'cur' -MaxNodes 2 -Now $now)
Check 'R09 空名单返回空数组' ($empty.Count -eq 0) ('count=' + $empty.Count)

# ---------------------------------------------------------------- R10 结果稳定（同输入同输出，可复现）
$stats2 = @{}
$stats2['X'] = New-St -AgeMin 300 -SpeedSamples 2
$stats2['Y'] = New-St -AgeMin 300 -SpeedSamples 2
$a = (@(Select-RollingRetestNodes -Nodes @('Y', 'X') -Stats $stats2 -Policy $pol -CurrentNode 'cur' -MaxNodes 2 -Now $now) | ForEach-Object { $_.Node }) -join ','
$b = (@(Select-RollingRetestNodes -Nodes @('X', 'Y') -Stats $stats2 -Policy $pol -CurrentNode 'cur' -MaxNodes 2 -Now $now) | ForEach-Object { $_.Node }) -join ','
Check 'R10 同分同时长时按名字定序（结果与传入顺序无关）' (($a -eq 'X,Y') -and ($a -eq $b)) ('a=' + $a + ' b=' + $b)

# ---------------------------------------------------------------- R11 老化小时数如实回报
$stats = @{}
$stats['A-old'] = New-St -AgeMin 480 -SpeedSamples 3
$p = @(Select-RollingRetestNodes -Nodes @('A-old') -Stats $stats -Policy $pol -CurrentNode 'cur' -MaxNodes 1 -Now $now)
Check 'R11 AgeHours 与实际间隔一致（8 小时）' ([Math]::Abs([double]$p[0].AgeHours - 8.0) -le 0.1) ('age=' + [string]$p[0].AgeHours)

# ---------------------------------------------------------------- R12 配置默认值与迁移（阶段 A 新增两个键）
$cfg = New-ConfigV2
$rh = [double]$cfg.Guard.AutoSwitch.RollingRetestHours
$rn = [int]$cfg.Guard.AutoSwitch.RollingRetestNodes
Check 'R12 默认滚动测速 6 小时 / 2 个节点' (($rh -eq 6.0) -and ($rn -eq 2)) ('hours=' + $rh + ' nodes=' + $rn)

$legacy = New-ConfigV2
$legacy.Guard.AutoSwitch.PSObject.Properties.Remove('RollingRetestHours')
$legacy.Guard.AutoSwitch.PSObject.Properties.Remove('RollingRetestNodes')
$legacy | Add-Member -NotePropertyName ConfigSchemaVersion -NotePropertyValue 4 -Force
[void](Update-ConfigClamp -Config $legacy)
$rh2 = [double]$legacy.Guard.AutoSwitch.RollingRetestHours
$rn2 = [int]$legacy.Guard.AutoSwitch.RollingRetestNodes
Check 'R13 旧配置缺键自动补齐 6/2 且 schema 升到 5' (($rh2 -eq 6.0) -and ($rn2 -eq 2) -and ([int]$legacy.ConfigSchemaVersion -eq 5)) ('hours=' + $rh2 + ' nodes=' + $rn2 + ' schema=' + $legacy.ConfigSchemaVersion)

$odd = New-ConfigV2
$odd.Guard.AutoSwitch.RollingRetestHours = 0
$odd.Guard.AutoSwitch.RollingRetestNodes = 99
[void](Update-ConfigClamp -Config $odd)
Check 'R14 越界值被夹到合法区间（下界 1 小时 / 上界 5 个）' (([double]$odd.Guard.AutoSwitch.RollingRetestHours -eq 1.0) -and ([int]$odd.Guard.AutoSwitch.RollingRetestNodes -eq 5)) ('hours=' + $odd.Guard.AutoSwitch.RollingRetestHours + ' nodes=' + $odd.Guard.AutoSwitch.RollingRetestNodes)

# 不变量：刷新节拍不得大于 6 小时证据有效期（否则证据必然空窗，就是 v2.6.11 的 P0-2）
$over = New-ConfigV2
$over.Guard.AutoSwitch.RollingRetestHours = 12
[void](Update-ConfigClamp -Config $over)
Check 'R15 刷新节拍超过 6 小时被夹回 6（证据有效期是硬上限）' ([double]$over.Guard.AutoSwitch.RollingRetestHours -eq 6.0) ('hours=' + $over.Guard.AutoSwitch.RollingRetestHours)

# ---------------------------------------------------------------- R16–R22 测速恢复的所有权判定
# 场景：原节点 A，本轮临时切到 B，用户在测速期间手动切到 C。
$tok = 'tk-1'
$v = Test-MeasureRestoreAllowed -Token $tok -OwnerNow $tok -GuardOwns $false -CurrentNode 'B' -LastParked 'B' -Aborted $false
Check 'R16 仍属于本轮且出口未变 -> 允许恢复' (($v.Allowed) -and ([string]$v.Reason -eq 'owned')) ('allowed=' + $v.Allowed + ' reason=' + $v.Reason)

$v = Test-MeasureRestoreAllowed -Token $tok -OwnerNow $tok -GuardOwns $false -CurrentNode 'C' -LastParked 'B' -Aborted $false
Check 'R17 用户手动切到 C -> 拒绝恢复（不覆盖用户选择）' ((-not $v.Allowed) -and ([string]$v.Reason -eq 'node_changed')) ('allowed=' + $v.Allowed + ' reason=' + $v.Reason)

$v = Test-MeasureRestoreAllowed -Token $tok -OwnerNow 'tk-2' -GuardOwns $false -CurrentNode 'B' -LastParked 'B' -Aborted $false
Check 'R18 所有权已被别的测速轮次接管 -> 拒绝恢复' ((-not $v.Allowed) -and ([string]$v.Reason -eq 'owner_changed')) ('allowed=' + $v.Allowed + ' reason=' + $v.Reason)

$v = Test-MeasureRestoreAllowed -Token $tok -OwnerNow $tok -GuardOwns $true -CurrentNode 'B' -LastParked 'B' -Aborted $false
Check 'R19 守护接手 -> 拒绝恢复' ((-not $v.Allowed) -and ([string]$v.Reason -eq 'guard_owns')) ('allowed=' + $v.Allowed + ' reason=' + $v.Reason)

$v = Test-MeasureRestoreAllowed -Token $tok -OwnerNow $tok -GuardOwns $false -CurrentNode 'C' -LastParked 'B' -Aborted $true
Check 'R20 已判定中止 -> 拒绝恢复' ((-not $v.Allowed) -and ([string]$v.Reason -eq 'aborted_by_change')) ('allowed=' + $v.Allowed + ' reason=' + $v.Reason)

$v = Test-MeasureRestoreAllowed -Token '' -OwnerNow '' -GuardOwns $false -CurrentNode 'B' -LastParked 'B' -Aborted $false
Check 'R21 没有所有权标识 -> 拒绝恢复（宁可不切回去）' ((-not $v.Allowed) -and ([string]$v.Reason -eq 'no_token')) ('allowed=' + $v.Allowed + ' reason=' + $v.Reason)

$v = Test-MeasureRestoreAllowed -Token $tok -OwnerNow $tok -GuardOwns $false -CurrentNode '' -LastParked 'B' -Aborted $false
Check 'R22 读不到当前节点 -> 拒绝恢复（无法证明归属）' ((-not $v.Allowed) -and ([string]$v.Reason -eq 'current_unknown')) ('allowed=' + $v.Allowed + ' reason=' + $v.Reason)

# ---------------------------------------------------------------- R23–R33 最终修正：清理准入 / 恢复必要性 / park 语义
$v = Test-MeasureCleanupAllowed -Token 'tk-A' -OwnerNow 'tk-A'
Check 'R23 owner 仍属于本轮 -> 允许清理' ([bool]$v) ('allowed=' + $v)
$v = Test-MeasureCleanupAllowed -Token 'tk-A' -OwnerNow 'tk-B'
Check 'R24 owner 已被 B 接管 -> A 不得清理（不清 B 的 owner/RetestOriginal）' ((-not $v)) ('allowed=' + $v)
$v = Test-MeasureCleanupAllowed -Token 'tk-A' -OwnerNow ''
Check 'R25 owner 已空 -> 不重复清理' ((-not $v)) ('allowed=' + $v)
$v = Test-MeasureCleanupAllowed -Token '' -OwnerNow 'tk-B'
Check 'R26 无 token -> 一律不许清理' ((-not $v)) ('allowed=' + $v)

$v = Test-MeasureRestoreNeeded -Observing $true -Parked $true
Check 'R27 observing 模式 -> 不发恢复 PUT' ((-not $v)) ('needed=' + $v)
$v = Test-MeasureRestoreNeeded -Observing $false -Parked $false
Check 'R28 未成功 park（含首次 park 前取消/全部 park 失败）-> 不发恢复 PUT' ((-not $v)) ('needed=' + $v)
$v = Test-MeasureRestoreNeeded -Observing $false -Parked $true
Check 'R29 确实成功 park -> 需要恢复' ([bool]$v) ('needed=' + $v)

$okStep = [pscustomobject]@{ Ok = $true; Applied = $true; UnknownOutcome = $false; Reason = '' }
$v = Resolve-MeasureParkStep -Step $okStep -TargetNode 'B' -ReadbackNode 'B'
Check 'R30 park 成功 -> applied' (([bool]$v.Parked) -and ([string]$v.Reason -eq 'applied')) ('reason=' + $v.Reason)

$failStep = [pscustomobject]@{ Ok = $false; Applied = $false; UnknownOutcome = $false; Reason = 'WRITE_FAILED' }
$v = Resolve-MeasureParkStep -Step $failStep -TargetNode 'B' -ReadbackNode ''
Check 'R31 park 明确失败 -> 不 park、不未知' ((-not $v.Parked) -and (-not $v.Unknown) -and ([string]$v.Reason -eq 'failed:WRITE_FAILED')) ('reason=' + $v.Reason)

# PUT 已应用但 RESULT 没落盘：Applied=true / Ok=false / UnknownOutcome=true
$unkStep = [pscustomobject]@{ Ok = $false; Applied = $true; UnknownOutcome = $true; Reason = 'UNKNOWN_OUTCOME' }
$v = Resolve-MeasureParkStep -Step $unkStep -TargetNode 'B' -ReadbackNode 'B'
Check 'R32 UNKNOWN 且回读到目标节点 -> 视为已 park（按所有权规则决定恢复）' (([bool]$v.Parked) -and ([bool]$v.Unknown) -and ([string]$v.Reason -eq 'unknown_confirmed')) ('reason=' + $v.Reason)
$v = Resolve-MeasureParkStep -Step $unkStep -TargetNode 'B' -ReadbackNode 'C'
Check 'R33 UNKNOWN 且回读不是目标 -> 不恢复，保留依据' ((-not $v.Parked) -and ([bool]$v.Unknown) -and ([string]$v.Reason -eq 'unknown_diverged')) ('reason=' + $v.Reason)
$v = Resolve-MeasureParkStep -Step $unkStep -TargetNode 'B' -ReadbackNode ''
Check 'R34 UNKNOWN 且读不到当前节点 -> 不恢复，保留依据' ((-not $v.Parked) -and ([bool]$v.Unknown) -and ([string]$v.Reason -eq 'unknown_no_readback')) ('reason=' + $v.Reason)

"RESULT fail=$script:fail"

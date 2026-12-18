#Requires -Version 5.1
<#
    Run-StageCTests.ps1 — 阶段 C：统一节点准入（Test-NodeSwitchEligible）

    任务书要求"先审查现有规则的业务含义，再统一"，所以本套件同时验证两件事：
      A) 新函数的语义边界（含 8 Mbps 边界、full3s/capped/invalid、无数据、过期）；
      B) 统一之后行为没变（与改前逐点等价），且三个入口共用同一套准入。

    业务事实（审计结论，写进报告）：改前"30 Mbps 快速通道 vs 8 Mbps 候选池"的双门槛在当前源码里
    并不存在 —— AutoSwitch.MinUsableMbps 已被降级为只读报告目标，Config 会把它下限钳到
    Guard.Speed.MinMbps，宿主构造 ctx 时两者都取 Guard.Speed.MinMbps。所以阶段 C 不动任何数值，
    只把散落的判断收敛成一个函数。

    退出码：0 = 全通过；1 = 有失败。
#>
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'lib\Selector.psm1') -Force
Import-Module (Join-Path $root 'lib\Core.psm1') -Force
Import-Module (Join-Path $root 'lib\Config.psm1') -Force

$script:fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail) {
    if ($Ok) { "PASS $Name  ($Detail)" } else { "FAIL $Name  ($Detail)"; $script:fail++ }
}
$now = Get-Date '2026-12-03 12:00:00'

# ---------------------------------------------------------------- A. history 阶段
$cases = @(
    @{ V = 7.99; Ok = $false; R = 'speed_too_low' },
    @{ V = 8.0;  Ok = $true;  R = 'ok' },
    @{ V = 8.01; Ok = $true;  R = 'ok' },
    @{ V = 0;    Ok = $false; R = 'no_speed_data' },
    @{ V = -3;   Ok = $false; R = 'no_speed_data' },
    @{ V = $null; Ok = $false; R = 'no_speed_data' },
    @{ V = 'abc'; Ok = $false; R = 'no_speed_data' }
)
$bad = @()
foreach ($c in $cases) {
    $r = Test-NodeSwitchEligible -Stage 'history' -SpeedMbps $c.V -FloorMbps 8 -Now $now
    if (($r.Eligible -ne $c.Ok) -or ($r.Reason -ne $c.R)) { $bad += ('[' + [string]$c.V + ']→' + $r.Eligible + '/' + $r.Reason) }
}
Check 'C01 history 8 Mbps 边界与无数据处理' ($bad.Count -eq 0) ('bad=' + ($bad -join '; '))

$r = Test-NodeSwitchEligible -Stage 'history' -SpeedMbps ([double]::NaN) -FloorMbps 8
$r2 = Test-NodeSwitchEligible -Stage 'history' -SpeedMbps ([double]::PositiveInfinity) -FloorMbps 8
Check 'C02 NaN/Inf 归为无数据（不放行）' ((-not $r.Eligible) -and (-not $r2.Eligible) -and $r.Reason -eq 'no_speed_data') ('nan=' + $r.Reason + ' inf=' + $r2.Reason)

$r = Test-NodeSwitchEligible -Stage 'history' -SpeedMbps 30 -FloorMbps 30
$r2 = Test-NodeSwitchEligible -Stage 'history' -SpeedMbps 30 -FloorMbps 8
Check 'C03 30 Mbps 只是门槛取值，不是隐藏的第二门槛' (($r.Eligible) -and ($r2.Eligible) -and $r2.FloorMbps -eq 8) ('f30=' + $r.Eligible + ' f8=' + $r2.Eligible)

# ---------------------------------------------------------------- B. probe 阶段
$good = [pscustomobject]@{ Success = $true; StoppedReason = 'completed'; WallSeconds = 3.0; MeasuredBytes = 20000000; AverageMbps = 45.0; CompletedAt = $now.AddSeconds(-3) }
$r = Test-NodeSwitchEligible -Stage 'probe' -Probe $good -FloorMbps 8 -Now $now
Check 'C04 full3s 达标放行且标注证据类型' ($r.Eligible -and $r.Kind -eq 'full3s' -and $r.Evidence -eq 'probe') ('kind=' + $r.Kind)

$capped = [pscustomobject]@{ Success = $true; StoppedReason = 'byte_cap'; WallSeconds = 0.9; MeasuredBytes = 52428800; AverageMbps = 400.0; CompletedAt = $now.AddSeconds(-3) }
$r = Test-NodeSwitchEligible -Stage 'probe' -Probe $capped -FloorMbps 8 -Now $now
Check 'C05 capped 可作准入证据且单独标注' ($r.Eligible -and $r.Kind -eq 'capped') ('kind=' + $r.Kind)

$slow = [pscustomobject]@{ Success = $true; StoppedReason = 'completed'; WallSeconds = 3.0; MeasuredBytes = 20000000; AverageMbps = 7.9; CompletedAt = $now }
$stale = [pscustomobject]@{ Success = $true; StoppedReason = 'completed'; WallSeconds = 3.0; MeasuredBytes = 20000000; AverageMbps = 60.0; CompletedAt = $now.AddSeconds(-120) }
$short = [pscustomobject]@{ Success = $true; StoppedReason = 'completed'; WallSeconds = 1.0; MeasuredBytes = 20000000; AverageMbps = 60.0; CompletedAt = $now }
$r1 = Test-NodeSwitchEligible -Stage 'probe' -Probe $slow -FloorMbps 8 -Now $now
$r2 = Test-NodeSwitchEligible -Stage 'probe' -Probe $stale -FloorMbps 8 -Now $now
$r3 = Test-NodeSwitchEligible -Stage 'probe' -Probe $short -FloorMbps 8 -Now $now
$r4 = Test-NodeSwitchEligible -Stage 'probe' -Probe $null -FloorMbps 8 -Now $now
Check 'C06 慢/过期/短窗/无样本 四种拒绝' ((-not $r1.Eligible) -and $r1.Reason -eq 'probe_slow' -and (-not $r2.Eligible) -and $r2.Reason -eq 'probe_stale' -and (-not $r3.Eligible) -and $r3.Reason -eq 'probe_invalid' -and (-not $r4.Eligible) -and $r4.Reason -eq 'no_probe') `
    ('slow=' + $r1.Reason + ' stale=' + $r2.Reason + ' short=' + $r3.Reason + ' none=' + $r4.Reason)

# ---------------------------------------------------------------- C. 与改前逐点等价
$pol = New-SelectorPolicy -Override @{ MinSpeedMbps = 8.0 }
$eq = $true; $diff = @()
foreach ($v in @(0.01, 1.0, 7.99, 8.0, 8.5, 30.0, 100.0)) {   # 改前调用方已先保证 Speed>0，0 值由上游拦截
    $unified = (Test-NodeSwitchEligible -Stage 'history' -SpeedMbps $v -FloorMbps 8.0 -Now $now).Eligible
    $legacy = -not ($v -gt 0 -and $v -lt 8.0)   # 改前：只有"大于 0 且小于门槛"才拦
    if ($unified -ne $legacy) { $eq = $false; $diff += ('[' + $v + '] unified=' + $unified + ' legacy=' + $legacy) }
}
Check 'C07 与改前"0<v<门槛才拦"逐点等价' $eq ('diff=' + ($diff -join '; '))

$eq2 = $true; $d2 = @()
foreach ($p in @($good, $slow, $stale, $short, $capped)) {
    $a = @(Test-PreSwitchAcceptance -Success $p.Success -StoppedReason $p.StoppedReason -WallSeconds $p.WallSeconds -MeasuredBytes $p.MeasuredBytes -AverageMbps $p.AverageMbps -CompletedAt $p.CompletedAt -Now $now -FloorMbps 8)[-1]
    $u = Test-NodeSwitchEligible -Stage 'probe' -Probe $p -FloorMbps 8 -Now $now
    if ([bool]$a.Allowed -ne [bool]$u.Eligible) { $eq2 = $false; $d2 += ('kind=' + $a.SampleKind) }
}
Check 'C08 probe 阶段与 Test-PreSwitchAcceptance 完全一致' $eq2 ('diff=' + ($d2 -join ','))

# ---------------------------------------------------------------- D. 三入口一致性（静态）
$main = [IO.File]::ReadAllText((Join-Path $root 'ClashSpeedTest-v2.ps1'), [Text.Encoding]::UTF8)
$probeCalls = ([regex]::Matches($main, 'Invoke-PreSwitchProbe -Candidate')).Count
$authCalls = ([regex]::Matches($main, 'Get-PreSwitchAuthorization')).Count
Check 'C09 四个自动入口都走同一探针与授权' ($probeCalls -eq 4 -and $authCalls -ge 4) ('probeCalls=' + $probeCalls + ' authCalls=' + $authCalls)

$roundTags = @('cycle', 'archive', 'fastswap', 'cachedswap')
$missing = @()
foreach ($t in $roundTags) { if (-not $main.Contains($t)) { $missing += $t } }
Check 'C10 四个入口的 RoundTag 齐全（cycle/archive/fastswap/cachedswap）' ($missing.Count -eq 0) ('missing=' + ($missing -join ','))

# 改后不允许再出现"裸 Mbps 比较"的准入判断（统一函数内部除外）
$sel = [IO.File]::ReadAllText((Join-Path $root 'lib\Selector.psm1'), [Text.Encoding]::UTF8)
$rawSel = ([regex]::Matches($sel, '\$sp -lt \[double\]\$Policy\.MinSpeedMbps')).Count +
          ([regex]::Matches($sel, '\$bestMbps -ge \$minSpeed')).Count +
          ([regex]::Matches($sel, '\[double\]\$s\.Speed -lt \[double\]\$MinSpeedMbps')).Count
$rawMain = ([regex]::Matches($main, '\[double\]\$s2\.Speed -lt \[double\]\$MinUsableMbps')).Count +
           ([regex]::Matches($main, '\[double\]\$Stat\.Speed -lt \[double\]\$MinUsableMbps')).Count
Check 'C11 准入裸比较已收敛（Selector/主脚本各 0 处）' ($rawSel -eq 0 -and $rawMain -eq 0) ('sel=' + $rawSel + ' main=' + $rawMain)

$entryUse = ([regex]::Matches($main, 'Test-NodeSwitchEligible')).Count
Check 'C12 主脚本快速通道已改用统一函数' ($entryUse -ge 1 -and $main.Contains('Test-NodeSwitchEligible -Stage ''history'' -SpeedMbps $s2.Speed')) ('uses=' + $entryUse)

# ---------------------------------------------------------------- E. capped 不得参与评分
$scoreFns = @('Get-NodeQuality', 'Get-SwitchDecision', 'Get-NodeScore')
$badScore = @()
foreach ($fn in $scoreFns) {
    $m = [regex]::Match($sel, "(?ms)^function " + $fn + "\b.*?(?=^function )")
    if ($m.Success -and ($m.Value -match 'capped|SampleKind')) { $badScore += $fn }
}
Check 'C13 capped 不进入评分函数' ($badScore.Count -eq 0) ('hit=' + ($badScore -join ','))

# ---------------------------------------------------------------- F. 门槛真源未被改动
$cfg = New-ConfigV2
$minMbps = [double]$cfg.Guard.Speed.MinMbps
Check 'C14 默认 Guard.Speed.MinMbps 仍为 8' ($minMbps -eq 8.0) ('minMbps=' + $minMbps)

# 业务含义核对（静态，防止有人把 30 Mbps 当第二道门槛重新引入）：
#   1) Config 里保留"MinUsableMbps 不得低于 MinMbps"的钳制规则；
#   2) 宿主构造 worker ctx 时，MinUsableMbps 与 MinSpeedMbps 都取 Guard.Speed.MinMbps。
$cfgSrc = [IO.File]::ReadAllText((Join-Path $root 'lib\Config.psm1'), [Text.Encoding]::UTF8)
$clampRule = $cfgSrc.Contains('if ([double]$Config.Guard.AutoSwitch.MinUsableMbps -lt $minMbps)')
$mainSrc = $main
$ctxSame = ([regex]::Matches($mainSrc, 'MinUsableMbps\s*=\s*\[double\]\$script:Cfg\.Guard\.Speed\.MinMbps')).Count -ge 1 -and
           ([regex]::Matches($mainSrc, 'MinSpeedMbps\s*=\s*\[double\]\$script:Cfg\.Guard\.Speed\.MinMbps')).Count -ge 1
Check 'C15 30 Mbps 已降级为报告目标（钳制规则 + ctx 同源）' ($clampRule -and $ctxSame) ('clampRule=' + $clampRule + ' ctxSame=' + $ctxSame)
# ---------------------------------------------------------------- G. capped 不回写评分证据（审计修复 F-03）
$probeOnly = $mainSrc.Contains("SampleKind -eq 'full3s' -and `$null -ne `$acc.Mbps")
$noInvalidGate = -not $mainSrc.Contains("SampleKind -ne 'invalid' -and `$null -ne `$acc.Mbps")
Check 'C16 探测样本只在 full3s 时回写速度统计（capped 不污染评分）' ($probeOnly -and $noInvalidGate) ('full3s_only=' + $probeOnly + ' old_gate_gone=' + $noInvalidGate)

"RESULT fail=$script:fail"
if ($script:fail -gt 0) { exit 1 } else { exit 0 }

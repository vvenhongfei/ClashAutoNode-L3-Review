# T21-T24: pure-function tests for bandwidth eligibility and auto-cycle planning.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'lib\Core.psm1') -Force -WarningAction SilentlyContinue
$fail = 0; $pass = 0
function Assert([string]$Name, [bool]$Cond) {
    if ($Cond) { $script:pass++; Write-Output ("PASS | " + $Name) }
    else { $script:fail++; Write-Output ("FAIL | " + $Name) }
}

# T21 delay gate (single source of truth for latency-only-bandwidth rule)
$r1 = Test-BandwidthEligible -DelayMs 799 -DelayThresholdMs 800
$r2 = Test-BandwidthEligible -DelayMs 801 -DelayThresholdMs 800
$r3 = Test-BandwidthEligible -DelayMs $null -DelayThresholdMs 800
$r4 = Test-BandwidthEligible -DelayMs 0 -DelayThresholdMs 800
Assert "T21a 799<=800 eligible" $r1.Eligible
Assert "T21b 801>800 excluded" (-not $r2.Eligible)
Assert "T21c no-delay excluded" (-not $r3.Eligible)
Assert "T21d zero-delay excluded" (-not $r4.Eligible)

# T22 stall mode: accumulate in-band, trigger halves the bar, switch clears accumulation
$p1 = Get-AutoCyclePlan -CurrentNode 'A' -CurrentMbps 5.0 -BestNode 'B' -BestMbps 6.0 -CandidateCount 2 `
    -ImproveMbps 2.0 -StallEnabled $true -MidLowMbps 3.0 -MidHighMbps 10.0 -MidStallMin 20 -StallAccumMin 0 `
    -FailEnabled $false -MinMbpsQualify 20.0 -ConsecutiveFailRounds 3 -FailStreak 0 -IntervalMin 10
Assert "T22a in-band accumulates, full bar keeps" ($p1.StallAccumMin -eq 10 -and $p1.SwitchTo -eq $null)
$p2 = Get-AutoCyclePlan -CurrentNode 'A' -CurrentMbps 5.0 -BestNode 'B' -BestMbps 6.0 -CandidateCount 2 `
    -ImproveMbps 2.0 -StallEnabled $true -MidLowMbps 3.0 -MidHighMbps 10.0 -MidStallMin 20 -StallAccumMin 20 `
    -FailEnabled $false -MinMbpsQualify 20.0 -ConsecutiveFailRounds 3 -FailStreak 0 -IntervalMin 10
Assert "T22b stalled halves bar and switches" ($p2.SwitchTo -eq 'B' -and $p2.Reason -eq 'stall_switch' -and $p2.BarMbps -eq 1.0 -and $p2.StallAccumMin -eq 0)
$p3 = Get-AutoCyclePlan -CurrentNode 'A' -CurrentMbps 15.0 -BestNode 'B' -BestMbps 16.0 -CandidateCount 2 `
    -ImproveMbps 2.0 -StallEnabled $true -MidLowMbps 3.0 -MidHighMbps 10.0 -MidStallMin 20 -StallAccumMin 50 `
    -FailEnabled $false -MinMbpsQualify 20.0 -ConsecutiveFailRounds 3 -FailStreak 0 -IntervalMin 10
Assert "T22c out-of-band resets accumulation" ($p3.StallAccumMin -eq 0 -and $p3.SwitchTo -eq $null)

# T23 improve switch without stall
$p4 = Get-AutoCyclePlan -CurrentNode 'A' -CurrentMbps 5.0 -BestNode 'B' -BestMbps 7.5 -CandidateCount 2 `
    -ImproveMbps 2.0 -StallEnabled $false -MidLowMbps 3.0 -MidHighMbps 10.0 -MidStallMin 20 -StallAccumMin 0 `
    -FailEnabled $false -MinMbpsQualify 20.0 -ConsecutiveFailRounds 3 -FailStreak 0 -IntervalMin 10
Assert "T23a improve switch" ($p4.SwitchTo -eq 'B' -and $p4.Reason -eq 'improve_switch')
$p5 = Get-AutoCyclePlan -CurrentNode 'A' -CurrentMbps 5.0 -BestNode 'B' -BestMbps 6.5 -CandidateCount 2 `
    -ImproveMbps 2.0 -StallEnabled $false -MidLowMbps 3.0 -MidHighMbps 10.0 -MidStallMin 20 -StallAccumMin 0 `
    -FailEnabled $false -MinMbpsQualify 20.0 -ConsecutiveFailRounds 3 -FailStreak 0 -IntervalMin 10
Assert "T23b below bar keeps" ($p5.SwitchTo -eq $null)
# current unmeasured -> treated as 0, switch allowed
$p6 = Get-AutoCyclePlan -CurrentNode 'A' -CurrentMbps $null -BestNode 'B' -BestMbps 3.0 -CandidateCount 2 `
    -ImproveMbps 2.0 -StallEnabled $false -MidLowMbps 3.0 -MidHighMbps 10.0 -MidStallMin 20 -StallAccumMin 0 `
    -FailEnabled $false -MinMbpsQualify 20.0 -ConsecutiveFailRounds 3 -FailStreak 0 -IntervalMin 10
Assert "T23c unmeasured current switches" ($p6.SwitchTo -eq 'B')

# T24 consecutive-fail -> immediate retest, streak reset; pass round clears streak
$f1 = Get-AutoCyclePlan -CurrentNode 'A' -CurrentMbps 5.0 -BestNode 'B' -BestMbps 10.0 -CandidateCount 2 `
    -ImproveMbps 2.0 -StallEnabled $false -MidLowMbps 3.0 -MidHighMbps 10.0 -MidStallMin 20 -StallAccumMin 0 `
    -FailEnabled $true -MinMbpsQualify 20.0 -ConsecutiveFailRounds 3 -FailStreak 2 -IntervalMin 10
Assert "T24a 3rd fail triggers immediate retest" ($f1.ImmediateRetest -eq $true -and $f1.FailStreak -eq 0)
$f2 = Get-AutoCyclePlan -CurrentNode 'A' -CurrentMbps 5.0 -BestNode 'B' -BestMbps 25.0 -CandidateCount 2 `
    -ImproveMbps 2.0 -StallEnabled $false -MidLowMbps 3.0 -MidHighMbps 10.0 -MidStallMin 20 -StallAccumMin 0 `
    -FailEnabled $true -MinMbpsQualify 20.0 -ConsecutiveFailRounds 3 -FailStreak 2 -IntervalMin 10
Assert "T24b qualified round clears streak" ($f2.FailStreak -eq 0 -and $f2.ImmediateRetest -eq $false)
$f3 = Get-AutoCyclePlan -CurrentNode 'A' -CurrentMbps 5.0 -BestNode $null -BestMbps $null -CandidateCount 3 `
    -ImproveMbps 2.0 -StallEnabled $false -MidLowMbps 3.0 -MidHighMbps 10.0 -MidStallMin 20 -StallAccumMin 0 `
    -FailEnabled $true -MinMbpsQualify 20.0 -ConsecutiveFailRounds 3 -FailStreak 0 -IntervalMin 10
Assert "T24c all-fail round counts" ($f3.FailStreak -eq 1 -and $f3.ImmediateRetest -eq $false)

# T25 smart: bounded EMA baseline ignores spikes and uses hysteresis
$st = @{}
$st = Update-DelayBaseline -State $st -Success $true -DelayMs 100
$st = Update-DelayBaseline -State $st -Success $true -DelayMs 110
$st = Update-DelayBaseline -State $st -Success $true -DelayMs 120
$baseBefore = [double]$st.Baseline
$st = Update-DelayBaseline -State $st -Success $true -DelayMs 500
Assert "T25a bootstrap baseline" ([math]::Abs($baseBefore - 110) -lt 0.1 -and [math]::Abs([double]$st.Baseline - $baseBefore) -lt 0.1)
$st = Update-DelayBaseline -State $st -Success $false -DelayMs $null
Assert "T25b failure marks degraded" ([bool]$st.Degraded)
$st = Update-DelayBaseline -State $st -Success $true -DelayMs ([double]$st.Baseline * 1.1)
$st = Update-DelayBaseline -State $st -Success $true -DelayMs ([double]$st.Baseline * 1.1)
Assert "T25c hysteresis clears degraded" (-not [bool]$st.Degraded)

# T26 smart: score rewards speed and penalises degraded nodes
$sFast = Get-NodeScore -DelayMs 80 -LossRate 0.0 -Mbps 40 -SpeedRef 20 -Degraded $false
$sSlow = Get-NodeScore -DelayMs 120 -LossRate 0.1 -Mbps 2 -SpeedRef 20 -Degraded $false
$sDeg = Get-NodeScore -DelayMs 120 -LossRate 0.1 -Mbps 2 -SpeedRef 20 -Degraded $true
Assert "T26a faster node scores lower" ($sFast -lt $sSlow)
Assert "T26b degraded node penalised" ($sDeg -gt $sSlow)

# T27 smart: tolerance, absolute floor and cooldown all gate switching
$sp1 = Get-SmartSwitchPlan -CurrentNode 'A' -CurrentScore 0.50 -BestNode 'B' -BestScore 0.45 -BestMbps 20 -MinUsableMbps 2 -Tolerance 0.1 -CooldownPassed $true
Assert "T27a within tolerance keeps" ($null -eq $sp1.SwitchTo -and $sp1.Reason -eq 'within_tolerance')
$sp2 = Get-SmartSwitchPlan -CurrentNode 'A' -CurrentScore 0.70 -BestNode 'B' -BestScore 0.30 -BestMbps 1 -MinUsableMbps 2 -Tolerance 0.1 -CooldownPassed $true
Assert "T27b below usable floor keeps" ($null -eq $sp2.SwitchTo -and $sp2.Reason -eq 'below_floor')
$sp3 = Get-SmartSwitchPlan -CurrentNode 'A' -CurrentScore 0.70 -BestNode 'B' -BestScore 0.30 -BestMbps 20 -MinUsableMbps 2 -Tolerance 0.1 -CooldownPassed $false
Assert "T27c cooldown keeps" ($null -eq $sp3.SwitchTo -and $sp3.Reason -eq 'cooldown')
$sp4 = Get-SmartSwitchPlan -CurrentNode 'A' -CurrentScore 0.70 -BestNode 'B' -BestScore 0.30 -BestMbps 20 -MinUsableMbps 2 -Tolerance 0.1 -CooldownPassed $true
Assert "T27d clear winner switches" ($sp4.SwitchTo -eq 'B' -and $sp4.Reason -eq 'score_improve')

Write-Output ('SUMMARY: ' + $pass + ' PASS, ' + $fail + ' FAIL')
if ($fail -gt 0) { exit 1 }

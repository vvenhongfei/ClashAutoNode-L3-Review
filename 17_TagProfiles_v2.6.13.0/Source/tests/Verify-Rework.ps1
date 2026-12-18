# Verify-Rework.ps1 - verify v2.6.13.0 judgment rework (R1 pure-function / R2 emergency delta / R3 policy key / R4 ratio skip)
# Pure-ASCII assertions.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'lib\Selector.psm1') -Force

$script:fail = 0
function Check([string]$name, [bool]$cond) {
    if ($cond) { Write-Output ("PASS  " + $name) }
    else { Write-Output ("FAIL  " + $name); $script:fail++ }
}

$policy = New-SelectorPolicy

# helper: build a candidate quality object
function Q([string]$node, [double]$score, [double]$conf, [double]$mbps) {
    return [pscustomobject]@{ Node = $node; Score = $score; Confidence = $conf; Mbps = $mbps; HasData = $true }
}

# ================= R1: pure-function challenger streak =================
$challengers = @{ 'Best' = 1; 'Other' = 5 }
$curQ = [pscustomobject]@{ Node = 'Cur'; Score = 50.0; Confidence = 0.8; Mbps = 10.0; HasData = $true; Degraded = $false }
$cands = @((Q 'Best' 70.0 0.8 30.0))

$dec = Get-SwitchDecision -CurrentNode 'Cur' -CurrentQuality $curQ -Candidates $cands -Policy $policy `
    -Now (Get-Date) -LastSwitchAt ([datetime]::MinValue) -SwitchHistory @() -Challengers $challengers

Check 'R1a passed-in challengers NOT mutated (Best=1)' ([int]$challengers['Best'] -eq 1)
Check 'R1b passed-in challengers NOT mutated (Other=5)' ([int]$challengers['Other'] -eq 5)
Check 'R1c returned challengers advanced (Best=2)' ([int]$dec.Challengers['Best'] -eq 2)
Check 'R1d returned challengers reset others (Other=0)' ([int]$dec.Challengers['Other'] -eq 0)
Check 'R1e decision reached switch (streak>=2)' ([string]$dec.Action -eq 'switch')

# blocked by external gate -> Challengers returned as un-advanced copy (no state loss)
$decHold = Get-SwitchDecision -CurrentNode 'Cur' -CurrentQuality $curQ -Candidates $cands -Policy $policy `
    -Now (Get-Date) -LastSwitchAt ([datetime]::MinValue) -SwitchHistory @() -Challengers $challengers -Hold $true
Check 'R1f hold gate returns un-advanced challengers' ([int]$decHold.Challengers['Best'] -eq 1 -and [int]$decHold.Challengers['Other'] -eq 5)

# ================= R2: emergency RequiredDelta reflects EmergencyMinGain =================
$curBad = [pscustomobject]@{ Node = 'Cur'; Score = 30.0; Confidence = 0.8; Mbps = 1.0; HasData = $true; Degraded = $true }
$candsHi = @((Q 'Best' 80.0 0.8 40.0))
$decE = Get-SwitchDecision -CurrentNode 'Cur' -CurrentQuality $curBad -Candidates $candsHi -Policy $policy `
    -Now (Get-Date) -LastSwitchAt ([datetime]::MinValue) -SwitchHistory @() -Challengers @{}

Check 'R2a emergency triggered' ([string]$decE.Action -eq 'emergency')
Check 'R2b emergency RequiredDelta == EmergencyMinGain' ([double]$decE.RequiredDelta -eq [double]$policy.EmergencyMinGain)

# ================= R3: EmergencyScoreFloor in policy and overridable =================
Check 'R3a default EmergencyScoreFloor=40' ([double]$policy.EmergencyScoreFloor -eq 40.0)
$pLow = New-SelectorPolicy -Override @{ EmergencyScoreFloor = 10.0 }
Check 'R3b override EmergencyScoreFloor works' ([double]$pLow.EmergencyScoreFloor -eq 10.0)

# ================= R4: ratio gate skipped when curScore unknown =================
$decNull = Get-SwitchDecision -CurrentNode 'Cur' -CurrentQuality $null -Candidates $candsHi -Policy $policy `
    -Now (Get-Date) -LastSwitchAt ([datetime]::MinValue) -SwitchHistory @() -Challengers @{}
$ratioGate = $null
foreach ($g in @($decNull.GateResults)) { if ([string]$g.Name -eq 'ratio') { $ratioGate = $g } }
Check 'R4a ratio gate present' ($null -ne $ratioGate)
Check 'R4b ratio gate code = RATIO_SKIPPED_UNKNOWN_CUR' ([string]$ratioGate.Code -eq 'RATIO_SKIPPED_UNKNOWN_CUR')
Check 'R4c ratio gate passed (skipped)' ([bool]$ratioGate.Passed)

# sanity: with known current, ratio gate is the normal RATIO_BELOW_THRESHOLD path
$decKnown = Get-SwitchDecision -CurrentNode 'Cur' -CurrentQuality $curQ -Candidates $candsHi -Policy $policy `
    -Now (Get-Date) -LastSwitchAt ([datetime]::MinValue) -SwitchHistory @() -Challengers @{}
$ratioGate2 = $null
foreach ($g in @($decKnown.GateResults)) { if ([string]$g.Name -eq 'ratio') { $ratioGate2 = $g } }
Check 'R4d known current uses normal ratio gate' ($null -ne $ratioGate2 -and [string]$ratioGate2.Code -eq 'RATIO_BELOW_THRESHOLD')

Write-Output ''
Write-Output ('RESULT: ' + $(if ($script:fail -eq 0) { 'ALL PASS' } else { "$script:fail FAILED" }))
exit $(if ($script:fail -eq 0) { 0 } else { 1 })

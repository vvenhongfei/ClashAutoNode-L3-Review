# Bandwidth worker: delay prefilter + candidate trim (v2.6.4).
# Goal: prove that "measure fastest" walks delay first, drops nodes above the
# threshold, and only spends bandwidth on the top-N candidates unless the user
# explicitly ticked nodes. Mock controller only; no real proxy, no real traffic.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$lib = Join-Path $root 'lib'
Import-Module (Join-Path $PSScriptRoot 'Mock-Controller.psm1') -Force
Import-Module (Join-Path $lib 'ClashApi.psm1') -Force
Import-Module (Join-Path $lib 'Core.psm1') -Force
Import-Module (Join-Path $lib 'Config.psm1') -Force
Import-Module (Join-Path $lib 'Selector.psm1') -Force
Import-Module (Join-Path $lib 'Spec.psm1') -Force
Import-Module (Join-Path $lib 'Executor.psm1') -Force
. (Join-Path $lib 'SpeedMeter.ps1')

$fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail) {
    if ($Ok) { "PASS $Name  ($Detail)" } else { "FAIL $Name  ($Detail)"; $script:fail++ }
}

# --- extract the worker body straight from the shipped source ---
$source = [System.IO.File]::ReadAllText((Join-Path $root 'ClashSpeedTest-v2.ps1'))
$m = [regex]::Match($source, "\`$script:workerBandwidth = @'\r?\n(.*?)\r?\n'@", 'Singleline')
if (-not $m.Success) { throw 'workerBandwidth block not found in source' }
$workerCode = $m.Groups[1].Value

$mock = Start-MockController
try {
    $base = $mock.BaseUrl
    Set-MockDelay -Mock $mock -Node 'Node-A' -Value '100'
    Set-MockDelay -Mock $mock -Node 'Node-B' -Value '200'
    Set-MockDelay -Mock $mock -Node 'Node-C' -Value '400'
    $speedUrl = $base + '/__mock/none'

    function New-Ctx([bool]$trim, [int]$maxCand, $known) {
        $events = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
        $arb = [hashtable]::Synchronized(@{})
        $dataRoot = Join-Path $env:TEMP ('cano-prefilter-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dataRoot -Force | Out-Null
        $ctx = New-WorkerCtx -Required @('LibDir', 'Nodes', 'BaseUrl', 'Secret', 'Group', 'Proxy', 'SpeedUrls', 'DurationSec', 'Streams', 'Cap', 'OriginalNode', 'SwitchToBest', 'Events', 'Token', 'Arbiter', 'DataRoot', 'ProbeUrl', 'DelayThresholdMs', 'MaxCandidates', 'TrimCandidates', 'KnownDelays', 'MinUsableMbps') -Values @{
            LibDir           = $lib
            Nodes            = @('Node-A', 'Node-B', 'Node-C')
            BaseUrl          = $base
            Secret           = ''
            Group            = 'GLOBAL'
            Proxy            = ''
            SpeedUrls        = @($speedUrl)
            DurationSec      = 1
            Streams          = 1
            Cap              = 5242880L
            OriginalNode     = 'Node-A'
            SwitchToBest     = $false
            Events           = $events
            Token            = (New-Object System.Threading.CancellationTokenSource).Token
            Arbiter          = $arb
            DataRoot         = $dataRoot
            ProbeUrl         = $base + '/version'
            DelayThresholdMs = 250
            MaxCandidates    = $maxCand
            TrimCandidates   = $trim
            KnownDelays      = $known
        MinUsableMbps    = 8.0
        }
        return @{ Ctx = $ctx; Events = $events; DataRoot = $dataRoot }
    }

    # Which nodes actually entered the bandwidth phase. The worker announces
    # "测带宽: <node>" right before it parks the selector, so this is the exact
    # set that would have cost traffic (independent of whether the metering
    # itself succeeds against the mock).
    function Get-Sampled($ev) {
        $names = @()
        $e = $null
        while ($ev.TryDequeue([ref]$e)) {
            if ($null -eq $e) { continue }
            $kind = [string]$e.Kind
            if ($kind -eq 'status') {
                $txt = [string]$e.Payload.Text
                if ($txt -like '测带宽: *') { $names += $txt.Substring(5).Trim() }
            } elseif ($kind -eq 'sample') {
                $n = [string]$e.Payload.Node
                if ($names -notcontains $n) { $names += $n }
            }
        }
        return @($names)
    }

    # Case 1: no known delays (worker must probe), trim to 1 -> Node-A only.
    $c1 = New-Ctx $true 1 $null
    & ([scriptblock]::Create($workerCode)) $c1.Ctx
    $s1 = @(Get-Sampled $c1.Events)
    Check 'T01 probes when delay unknown, keeps worst out' ($s1.Count -eq 1 -and $s1[0] -eq 'Node-A') ('measured=' + ($s1 -join ','))

    # Case 2: trim off (user ticked nodes) -> A and B measured, C still gated out.
    $known = @{ 'Node-A' = 100.0; 'Node-B' = 200.0; 'Node-C' = 400.0 }
    $c2 = New-Ctx $false 1 $known
    & ([scriptblock]::Create($workerCode)) $c2.Ctx
    $s2 = @(Get-Sampled $c2.Events)
    $ok2 = ($s2.Count -eq 2) -and ($s2 -contains 'Node-A') -and ($s2 -contains 'Node-B') -and (-not ($s2 -contains 'Node-C'))
    Check 'T02 ticked nodes: threshold gates, count not trimmed' $ok2 ('measured=' + ($s2 -join ','))

    # Case 3: all three pass the threshold, cap 2 -> trim must drop the slowest (C).
    $knownFast = @{ 'Node-A' = 100.0; 'Node-B' = 200.0; 'Node-C' = 240.0 }
    $c3 = New-Ctx $true 2 $knownFast
    & ([scriptblock]::Create($workerCode)) $c3.Ctx
    $s3 = @(Get-Sampled $c3.Events)
    $ok3 = ($s3.Count -eq 2) -and ($s3 -contains 'Node-A') -and ($s3 -contains 'Node-B') -and (-not ($s3 -contains 'Node-C'))
    Check 'T03 trim keeps top-N by delay' $ok3 ('measured=' + ($s3 -join ','))

    # Case 4: nobody under threshold -> zero samples, no bandwidth spent.
    $knownSlow = @{ 'Node-A' = 400.0; 'Node-B' = 500.0; 'Node-C' = 600.0 }
    $c4 = New-Ctx $true 2 $knownSlow
    & ([scriptblock]::Create($workerCode)) $c4.Ctx
    $s4 = @(Get-Sampled $c4.Events)
    Check 'T04 no eligible node -> nothing measured' ($s4.Count -eq 0) ('measured=' + ($s4 -join ','))

    foreach ($d in @($c1.DataRoot, $c2.DataRoot, $c3.DataRoot, $c4.DataRoot)) {
        Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue
    }
} finally {
    Stop-MockController -Mock $mock
}
"RESULT fail=$script:fail"

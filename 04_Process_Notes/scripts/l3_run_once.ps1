# ROUND12 L3 R2 - ONE-SHOT controlled run under ClashAutoNodeL3 (PS 5.1).
# Read-only observation only: no switch/apply/auto-select/bandwidth. Starts the frozen EXE once.
# Hard budget: 10 min / 20 MB download; warn at 16 MB. Exits normally when the user closes it.
# All secrets are redacted; the DPAPI plaintext is used only in-memory for one GET /delay.
param(
    [string]$DataDir = '',
    [string]$Exe     = 'C:\ProgramData\ClashAutoNode-L3\bin\ClashAutoNode-v2.6.11.0.exe',
    [string]$EvUser  = 'C:\ProgramData\ClashAutoNode-L3\evidence\l3user',
    [string]$GwLog   = 'C:\ProgramData\ClashAutoNode-L3\evidence\gateway.log',
    [int]$MaxMinutes = 10,
    [int]$WarnMB     = 16,
    [int]$HardMB     = 20,
    [int]$SampleSec  = 2,
    [int]$DelayAfterSec = 25
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}
Add-Type -AssemblyName System.Security
Add-Type -AssemblyName System.Net.Http

if (-not $DataDir) {
    if ($env:CLASHAUTONODE_DATA) { $DataDir = $env:CLASHAUTONODE_DATA }
    else { $DataDir = Join-Path $env:LOCALAPPDATA 'ClashAutoNode-L3\data' }
}
$env:CLASHAUTONODE_DATA = $DataDir
$env:PSExecutionPolicyPreference = 'Bypass'

$ts = Get-Date -Format 'yyyyMMdd-HHmmss'
$runDir = Join-Path $EvUser ("run_" + $ts)
New-Item -ItemType Directory -Force -Path $runDir | Out-Null
function W($m){ Write-Host ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $m) }
function J($o){ $o | ConvertTo-Json -Depth 8 }
function Write-Json($name,$obj){
    $p = Join-Path $runDir $name
    [IO.File]::WriteAllText($p, (J $obj), (New-Object Text.UTF8Encoding($false)))
    return $p
}

function Redact-Text([string]$t){
    if ($null -eq $t) { return $t }
    $t = [regex]::Replace($t, '("(?i:secret)"\s*:\s*")dpapi:[^"]*(")', '${1}dpapi:***REDACTED***${2}')
    $t = [regex]::Replace($t, '(?i)(bearer\s+)[A-Za-z0-9\-\._~\+/=]+', '${1}***REDACTED***')
    return $t
}

function Get-DataSnap([string]$dir){
    $h = @{}
    if (Test-Path -LiteralPath $dir) {
        Get-ChildItem -LiteralPath $dir -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object {
            $rel = $_.FullName.Substring($dir.Length).TrimStart('\')
            $sha = $null
            try { $sha = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash } catch {}
            $h[$rel] = [pscustomobject]@{ size=$_.Length; lastWrite=$_.LastWriteTime.ToString('o'); sha=$sha }
        }
    }
    return $h
}

function Get-PhysNet(){
    $sum = [int64]0; $names = @()
    try {
        Get-NetAdapter -Physical -ErrorAction Stop | Where-Object { $_.Status -eq 'Up' } | ForEach-Object {
            $s = Get-NetAdapterStatistics -Name $_.Name -ErrorAction SilentlyContinue
            if ($s) { $sum += [int64]$s.ReceivedBytes; $names += $_.Name }
        }
    } catch {}
    return [pscustomobject]@{ receivedBytes=$sum; adapters=($names -join ',') }
}

function Get-ProcIo([int]$procId){
    try {
        $p = Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -Filter ("IDProcess=" + $procId) -ErrorAction Stop
        if ($p -and $null -ne $p.IODataBytesPersec) { return [double]$p.IODataBytesPersec }
    } catch {}
    return $null
}

function Get-GwSince([string]$path,[int]$sinceLine){
    $lines = @()
    if (Test-Path -LiteralPath $path) { $lines = @(Get-Content -LiteralPath $path) }
    $fwd=0; $bytes=[int64]0; $nonGet=0; $reject=0; $deny=0; $first=''; $last=''
    for ($i=$sinceLine; $i -lt $lines.Count; $i++) {
        $ln = $lines[$i]
        if ($ln -match '^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3})\s+(.+)$') {
            $t=$Matches[1]; $b=$Matches[2]
            if (-not $first) { $first=$t }; $last=$t
            if ($b -match '^FORWARD\s+(\w+)\s+path=(\S+).*?->(\d+)\s+bytes=(\d+)') {
                if ($Matches[1] -eq 'GET') { $fwd++; $bytes += [int64]$Matches[4] } else { $nonGet++ }
            } elseif ($b -match '^REJECT') { $reject++ }
            elseif ($b -match '^DENY') { $deny++ }
        }
    }
    return [pscustomobject]@{ totalLines=$lines.Count; forwardGet=$fwd; forwardBytes=$bytes;
        forwardMB=[math]::Round($bytes/1MB,4); forwardNonGet=$nonGet; reject=$reject; deny=$deny; firstTs=$first; lastTs=$last }
}

function Get-DpapiSecret([string]$cfgPath){
    try {
        $c = Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $s = [string]$c.Secret
        if (-not $s.StartsWith('dpapi:')) { return $null }
        $enc = [Convert]::FromBase64String($s.Substring(6))
        $plain = [Security.Cryptography.ProtectedData]::Unprotect($enc,$null,[Security.Cryptography.DataProtectionScope]::CurrentUser)
        return [Text.Encoding]::UTF8.GetString($plain)
    } catch { return $null }
}

function Invoke-GwGet([string]$path,[string]$secret){
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.UseProxy = $false
    $client = New-Object System.Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromSeconds(8)
    if ($secret) {
        $client.DefaultRequestHeaders.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue('Bearer',$secret)
    }
    try {
        $resp = $client.GetAsync('http://127.0.0.1:9091' + $path).GetAwaiter().GetResult()
        $body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        return [pscustomobject]@{ code=[int]$resp.StatusCode; body=$body }
    } catch {
        return [pscustomobject]@{ code=0; body=$_.Exception.Message }
    } finally { $client.Dispose(); $handler.Dispose() }
}

function Copy-DataFiles([string]$src,[string]$dst){
    if (-not (Test-Path -LiteralPath $src)) { return @() }
    New-Item -ItemType Directory -Force -Path $dst | Out-Null
    $textExt = @('.json','.bak','.csv','.log','.txt','.xml','.ini','.conf','.md')
    $copied = @()
    Get-ChildItem -LiteralPath $src -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object {
        $rel = $_.FullName.Substring($src.Length).TrimStart('\')
        $target = Join-Path $dst $rel
        $td = Split-Path $target -Parent
        if (-not (Test-Path -LiteralPath $td)) { New-Item -ItemType Directory -Force -Path $td | Out-Null }
        if ($textExt -contains $_.Extension.ToLower()) {
            $txt = Redact-Text ([IO.File]::ReadAllText($_.FullName))
            [IO.File]::WriteAllText($target,$txt,(New-Object Text.UTF8Encoding($false)))
        } else {
            Copy-Item -LiteralPath $_.FullName -Destination $target -Force
        }
        $copied += $rel
    }
    return $copied
}

# ---------------- PREFLIGHT ----------------
W "L3 ONE-SHOT run preflight (read-only, no switch / no bandwidth test)"
$checks = New-Object System.Collections.ArrayList
function Add-Check($id,$ok,$detail){ [void]$script:checks.Add([pscustomobject]@{ id=$id; ok=[bool]$ok; detail=$detail }) }

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
$isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
Add-Check 'user' ($identity.Name -like '*ClashAutoNodeL3') ("identity=" + $identity.Name + " admin=" + $isAdmin)
Add-Check 'notAdmin' (-not $isAdmin) "standard user required"

Add-Check 'dataDir' ($DataDir -like 'C:\Users\ClashAutoNodeL3\*' -and (Test-Path -LiteralPath $DataDir)) "dataDir=$DataDir"
$probe = Join-Path $DataDir (".writeprobe_" + $ts)
$writable = $false
try { [IO.File]::WriteAllText($probe,'x'); Remove-Item $probe -Force; $writable=$true } catch {}
Add-Check 'dataWritable' $writable "write probe"

$exeOk=$false; $exeSize=0; $exeSha=''
if (Test-Path -LiteralPath $Exe) {
    $exeSize=(Get-Item -LiteralPath $Exe).Length
    $exeSha=(Get-FileHash -LiteralPath $Exe -Algorithm SHA256).Hash
    $exeOk = ($exeSize -eq 505856 -and $exeSha -eq '292E42F058F0C3717D626EF2A898BD98861249CAA2234E1F4A3E27A12608D219')
}
Add-Check 'exeHash' $exeOk "size=$exeSize sha=$exeSha"

$existing = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -like 'ClashAutoNode*' })
Add-Check 'noExistingProcess' ($existing.Count -eq 0) ("existing=" + $existing.Count)

$gwUp=$false
try {
    $tcp = New-Object Net.Sockets.TcpClient
    $iar = $tcp.BeginConnect('127.0.0.1',9091,$null,$null)
    if ($iar.AsyncWaitHandle.WaitOne(1500) -and $tcp.Connected) { $gwUp=$true; $tcp.EndConnect($iar) }
    $tcp.Close()
} catch {}
Add-Check 'gateway9091' $gwUp "GET-only gateway must be listening"

$cfgPath = Join-Path $DataDir 'config.v2.json'
$cfg = $null; $cfgOk=$false; $cfgDetail=''
if (Test-Path -LiteralPath $cfgPath) {
    try {
        $cfg = Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $autoOff = ($cfg.AutoRun -eq $false)
        $saveOn  = ($cfg.SaveConfig -eq $true)
        $guardOff= ($cfg.Guard.Enabled -eq $false)
        $obsOn   = ($cfg.Guard.ObserveOnly -eq $true)
        $closeExit = ($cfg.Ui.CloseAction -eq 'exit')
        $ctrlOk  = ($cfg.Controller -eq 'http://127.0.0.1:9091')
        $swOff=$true
        foreach ($k in 'StallEnabled','FailEnabled','FullRetestEnabled','LatStallEnabled','AdaptiveInterval') {
            if ($cfg.Guard.AutoSwitch.PSObject.Properties[$k] -and $cfg.Guard.AutoSwitch.$k -eq $true) { $swOff=$false }
        }
        $secretPrefix = ([string]$cfg.Secret).StartsWith('dpapi:')
        $cfgOk = ($autoOff -and $saveOn -and $guardOff -and $obsOn -and $closeExit -and $ctrlOk -and $swOff -and $secretPrefix)
        $cfgDetail = "ctrl=$($cfg.Controller) AutoRun=$($cfg.AutoRun) Save=$($cfg.SaveConfig) Guard=$($cfg.Guard.Enabled) Observe=$($cfg.Guard.ObserveOnly) Close=$($cfg.Ui.CloseAction) autoSwitchOff=$swOff secretDpapi=$secretPrefix"
    } catch { $cfgDetail = "parse error: $($_.Exception.Message)" }
} else { $cfgDetail = 'config.v2.json missing' }
Add-Check 'config' $cfgOk $cfgDetail

$secret = $null; $dpapiLen=0
if ($cfg) { $secret = Get-DpapiSecret $cfgPath; if ($secret) { $dpapiLen=$secret.Length } }
Add-Check 'dpapiSecret' ($dpapiLen -gt 0) "DPAPI decrypt length=$dpapiLen (plaintext never logged)"

$net0 = Get-PhysNet
Add-Check 'netMeter' ($net0.receivedBytes -gt 0) ("physical adapter=" + $net0.adapters + " recv=" + $net0.receivedBytes)

$gwStartLines = 0
if (Test-Path -LiteralPath $GwLog) { $gwStartLines = @(Get-Content -LiteralPath $GwLog).Count }
$before = Get-DataSnap $DataDir
$preflight = [pscustomobject]@{
    generatedAt=(Get-Date).ToString('o'); runId=$ts; identity=$identity.Name; isAdmin=$isAdmin
    dataDir=$DataDir; exe=$Exe; exeSize=$exeSize; exeSha=$exeSha
    gatewayLog=$GwLog; gatewayStartLines=$gwStartLines
    netBefore=$net0; dataBefore=$before; checks=$checks
}
$pfPath = Write-Json 'preflight.json' $preflight

$failed = @($checks | Where-Object { -not $_.ok })
if ($failed.Count -gt 0) {
    W "PREFLIGHT FAILED - EXE NOT STARTED. Blockers:"
    foreach ($f in $failed) { W ("  FAIL " + $f.id + " : " + $f.detail) }
    $block = [pscustomobject]@{ generatedAt=(Get-Date).ToString('o'); verdict='BLOCKED'; started=$false; failed=$failed; runDir=$runDir }
    Write-Json 'run_summary.json' $block | Out-Null
    W "Evidence: $runDir"
    return
}
W "Preflight PASS. Starting EXE once (no retry on early exit)..."

# ---------------- LAUNCH + MONITOR ----------------
$p = Start-Process -FilePath $Exe -PassThru
$start = Get-Date
$deadline = $start.AddMinutes($MaxMinutes)
$warned=$false; $hardStop=$false; $closeRequested=$false; $forcedKill=$false
$ioBytes=0.0; $ioSamples=0; $ioAvailable=$false
$last = Get-Date
$delayDone=$false; $delayResult=$null
$earlyExit=$false; $exitCode=$null

while ($true) {
    if ($p.HasExited) { $earlyExit=$true; break }
    Start-Sleep -Milliseconds ($SampleSec*1000)
    $now = Get-Date
    $dt = ($now-$last).TotalSeconds; $last=$now
    $rate = Get-ProcIo $p.Id
    if ($null -ne $rate) { $ioAvailable=$true; $ioBytes += ($rate*$dt); $ioSamples++ }

    if (-not $delayDone -and ($now-$start).TotalSeconds -ge $DelayAfterSec) {
        $delayDone=$true
        W "One read-only delay sample via gateway (GET /proxies/{node}/delay)..."
        try {
            $px = Invoke-GwGet '/proxies' $secret
            $node=$null; $group=$null
            if ($px.code -eq 200 -and $px.body) {
                $j = $px.body | ConvertFrom-Json
                $proxies = $j.proxies
                foreach ($prop in $proxies.PSObject.Properties) {
                    $v=$prop.Value
                    if ($v.type -eq 'Selector' -and $v.now) { $group=$prop.Name; $node=[string]$v.now; break }
                }
            }
            if ($node) {
                $enc=[Uri]::EscapeDataString($node)
                $url=[Uri]::EscapeDataString('https://www.gstatic.com/generate_204')
                $sw=[Diagnostics.Stopwatch]::StartNew()
                $d = Invoke-GwGet ("/proxies/$enc/delay?timeout=3000&url=$url") $secret
                $sw.Stop()
                $delayMs=$null
                if ($d.code -eq 200 -and $d.body) { try { $dj=$d.body|ConvertFrom-Json; $delayMs=$dj.delay } catch {} }
                $delayResult=[pscustomobject]@{ at=(Get-Date).ToString('o'); group=$group; node=$node; httpCode=$d.code; delayMs=$delayMs; elapsedMs=$sw.ElapsedMilliseconds; error=($(if($d.code -ne 200){$d.body}else{$null})) }
                W ("delay sample: group=$group node=$node code=$($d.code) delayMs=$delayMs")
            } else {
                $delayResult=[pscustomobject]@{ at=(Get-Date).ToString('o'); attempted=$true; reason='no Selector with now found'; proxiesCode=$px.code }
                W "delay sample skipped: no current selector node"
            }
        } catch {
            $delayResult=[pscustomobject]@{ at=(Get-Date).ToString('o'); attempted=$true; error=$_.Exception.Message }
        }
        Write-Json 'delay_sample.json' $delayResult | Out-Null
    }

    $elapsedMin = ($now-$start).TotalMinutes
    if ($ioAvailable -and -not $warned -and $ioBytes -ge ($WarnMB*1MB)) {
        $warned=$true; W "WARN: process IO reached $WarnMB MB (conservative upper bound). Prepare to exit; no new optional probes."
    }
    if ($ioAvailable -and $ioBytes -ge ($HardMB*1MB)) {
        $hardStop=$true; W "HARD STOP: process IO >= $HardMB MB. Requesting normal exit..."
        break
    }
    if ($now -ge $deadline) {
        $hardStop=$true; W "HARD STOP: $MaxMinutes minutes reached. Requesting normal exit..."
        break
    }
}

$exitTime = Get-Date
if (-not $earlyExit) {
    $closeRequested=$true
    try { [void]$p.CloseMainWindow() } catch {}
    if (-not $p.WaitForExit(30000)) {
        W "App did not exit within 30s; forcing termination (emergency)."
        try { $p.Kill() } catch {}
        $p.WaitForExit(5000) | Out-Null
        $forcedKill=$true
    }
}
Start-Sleep -Seconds 2
try { $exitCode=$p.ExitCode } catch { $exitCode=$null }
$durationSec=[math]::Round(($exitTime-$start).TotalSeconds,1)

# ---------------- POST COLLECTION ----------------
W "Collecting evidence..."
$gw = Get-GwSince $GwLog $gwStartLines
$net1 = Get-PhysNet
$after = Get-DataSnap $DataDir
$added=@(); $removed=@(); $changed=@()
foreach ($k in $after.Keys) {
    if (-not $before.ContainsKey($k)) { $added+=$k }
    elseif ($before[$k].sha -ne $after[$k].sha) { $changed += [pscustomobject]@{ rel=$k; before=$before[$k].sha; after=$after[$k].sha } }
}
foreach ($k in $before.Keys) { if (-not $after.ContainsKey($k)) { $removed+=$k } }

$copied = Copy-DataFiles $DataDir (Join-Path $runDir 'data_files')
$runtimeList = @()
$rtRoot = Join-Path $env:LOCALAPPDATA 'ClashAutoNode\runtime'
if (Test-Path -LiteralPath $rtRoot) {
    Get-ChildItem -LiteralPath $rtRoot -Directory -ErrorAction SilentlyContinue | ForEach-Object {
        $dir=$_
        Get-ChildItem -LiteralPath $dir.FullName -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object {
            $runtimeList += [pscustomobject]@{ rel=($_.FullName.Substring($rtRoot.Length).TrimStart('\')); size=$_.Length; sha=(Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash }
        }
    }
}
$residual = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -like 'ClashAutoNode*' })

$summary = [ordered]@{
    generatedAt=(Get-Date).ToString('o')
    phase='C one-shot run'
    runId=$ts
    identity=[pscustomobject]@{ user=$identity.Name; isAdmin=$isAdmin; profile=$env:USERPROFILE; localAppData=$env:LOCALAPPDATA; dataDir=$DataDir; envDataDir=$env:CLASHAUTONODE_DATA }
    preflightPassed=($failed.Count -eq 0)
    launch=[pscustomobject]@{ exe=$Exe; pid=$p.Id; startTime=$start.ToString('o') }
    exit=[pscustomobject]@{
        earlyExit=$earlyExit; exitCode=$exitCode; exitTime=$exitTime.ToString('o'); durationSec=$durationSec
        closeRequested=$closeRequested; forcedKill=$forcedKill
        normalExit=(-not $forcedKill -and $earlyExit)
    }
    budget=[pscustomobject]@{
        maxMinutes=$MaxMinutes; warnMB=$WarnMB; hardMB=$HardMB
        ioMeterAvailable=$ioAvailable; ioSamples=$ioSamples; ioBytes=[int64]$ioBytes; ioMB=[math]::Round($ioBytes/1MB,3)
        ioNote='Process IO Data Bytes (network+disk) sampled from Win32_PerfFormattedData; conservative upper bound on download, disk reads included.'
        netPhysBefore=$net0.receivedBytes; netPhysAfter=$net1.receivedBytes
        netPhysDelta=[int64]($net1.receivedBytes-$net0.receivedBytes)
        netPhysDeltaMB=[math]::Round(($net1.receivedBytes-$net0.receivedBytes)/1MB,3)
        netNote='Physical adapter whole-machine bytes; includes other programs. Virtual adapters excluded to avoid double counting.'
        gateway=$gw
        hardLimitReached=($ioBytes -ge ($HardMB*1MB) -or $durationSec -ge ($MaxMinutes*60))
        warnReached=$warned
    }
    delaySample=$delayResult
    dataDiff=[pscustomobject]@{ added=$added; removed=$removed; changed=$changed; copiedFiles=$copied }
    runtimeFiles=$runtimeList
    residualProcesses=$residual.Count
    runDir=$runDir
    notes=@(
        'Only GET requests were allowed through the gateway; non-GET are locally rejected and never forwarded.',
        'Delay sample was issued by the runner through the read-only gateway (GET /proxies/{node}/delay); it does not switch the proxy group.',
        'AutoRun=false / Guard disabled / auto-switch flags off, so the app itself may not write history/state during this observation; absence of such files is recorded, not fabricated.'
    )
}
Write-Json 'run_summary.json' $summary | Out-Null
Write-Json 'data_before.json' $before | Out-Null
Write-Json 'data_after.json' $after | Out-Null
Write-Json 'runtime_files.json' $runtimeList | Out-Null
if (Test-Path $GwLog) { Copy-Item -LiteralPath $GwLog -Destination (Join-Path $runDir 'gateway.log') -Force }

W "============================================================"
W ("DONE duration={0}s ioMB={1} netPhysMB={2} gwGet={3} gwBytes={4} nonGetForward={5} residual={6}" -f `
    $durationSec,[math]::Round($ioBytes/1MB,3),[math]::Round(($net1.receivedBytes-$net0.receivedBytes)/1MB,3),$gw.forwardGet,$gw.forwardBytes,$gw.forwardNonGet,$residual.Count)
W "Evidence: $runDir"
W "============================================================"

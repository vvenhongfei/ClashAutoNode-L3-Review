# ROUND12 L3 R2 - one-shot G1-G7 pre-launch gate (Administrator side, read-only).
# Does NOT start the EXE. Emits L3_PRE_GATE_RESULT.json / .md in evidence.
param(
    [string]$ProgramRoot = 'C:\ProgramData\ClashAutoNode-L3',
    [string]$TestUser    = 'ClashAutoNodeL3',
    [string]$ProdUser    = 'Administrator'
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}

$ev       = Join-Path $ProgramRoot 'evidence'
$l3ev     = Join-Path $ev 'l3user'
$binExe   = Join-Path $ProgramRoot 'bin\ClashAutoNode-v2.6.11.0.exe'
$gwLog    = Join-Path $ev 'gateway.log'
$prodRoot = "C:\Users\$ProdUser\AppData\Local\ClashAutoNode"
$testRoot = "C:\Users\$TestUser"
$expectedSha = '292E42F058F0C3717D626EF2A898BD98861249CAA2234E1F4A3E27A12608D219'
$expectedSize = 505856

function Latest-File($dir,$pattern){ Get-ChildItem -LiteralPath $dir -Filter $pattern -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 1 }
function Add-Gate([string]$id,[string]$status,[string]$evidence,[string]$detail){
    [void]$script:gates.Add([pscustomobject]@{ gate=$id; status=$status; evidence=$evidence; detail=$detail })
}

$gates = New-Object System.Collections.ArrayList

# ---- load evidence ----
$setupF = Latest-File $ev 'setup_user_*.json'
$setup  = if($setupF){ Get-Content $setupF.FullName -Raw | ConvertFrom-Json } else { $null }
$a3F    = Latest-File $l3ev 'user_prepare_*.json'
$a3     = if($a3F){ Get-Content $a3F.FullName -Raw | ConvertFrom-Json } else { $null }
$cmpDataF = Latest-File $ev 'prod_compare_data_pre_*.json'
$cmpRtF   = Latest-File $ev 'prod_compare_runtime_pre_*.json'
$cmpData = if($cmpDataF){ Get-Content $cmpDataF.FullName -Raw | ConvertFrom-Json } else { $null }
$cmpRt   = if($cmpRtF){ Get-Content $cmpRtF.FullName -Raw | ConvertFrom-Json } else { $null }

$cfgPath = Join-Path $testRoot 'AppData\Local\ClashAutoNode-L3\data\config.v2.json'
$cfg = $null
if(Test-Path $cfgPath){ try { $cfg = Get-Content $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch {} }

# gateway log parse
$gwLines = if(Test-Path $gwLog){ @(Get-Content $gwLog) } else { @() }
$gwForwardGet=0; $gwForwardNonGet=0; $gwReject=0; $gwDeny=0; $gwVersion200=$false; $gwAuthLeak=$false
foreach($ln in $gwLines){
    if($ln -match 'FORWARD\s+(\w+)\s+path=(\S+).*?->(\d+)'){
        if($Matches[1] -eq 'GET'){ $gwForwardGet++ } else { $gwForwardNonGet++ }
        if($Matches[2] -eq '/version' -and [int]$Matches[3] -eq 200){ $gwVersion200=$true }
    } elseif($ln -match '^[\d\.\-: ]+REJECT'){ $gwReject++ }
    elseif($ln -match '^[\d\.\-: ]+DENY'){ $gwDeny++ }
    if($ln -match 'Authorization|Bearer'){ $gwAuthLeak=$true }
}

$proc = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -like 'ClashAutoNode*' })
$listen9091 = @(Get-NetTCPConnection -State Listen -LocalPort 9091 -ErrorAction SilentlyContinue)
$runtimeDirs = @(Get-ChildItem (Join-Path $testRoot 'AppData\Local\ClashAutoNode\runtime') -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '2.6.11.0*' })
$runtimeCore = $false; $runtimeActual=''
foreach($d in $runtimeDirs){ if(Test-Path (Join-Path $d.FullName 'lib\Core.psm1')){ $runtimeCore=$true; $runtimeActual=$d.FullName } }

# ================= G1 =================
$sha=''; $size=0; $g1=$false
if(Test-Path $binExe){
    $size=(Get-Item $binExe).Length
    $sha=(Get-FileHash $binExe -Algorithm SHA256).Hash
    $g1 = ($size -eq $expectedSize -and $sha -eq $expectedSha)
}
Add-Gate 'G1' $(if($g1){'PASS'}else{'FAIL'}) 'bin\ClashAutoNode-v2.6.11.0.exe' ("size=$size sha=$sha expected=$expectedSha")

# ================= G2 =================
$g2 = $false; $g2d=''
if($a3){
    $envLauncher = Join-Path $ProgramRoot 'scripts\l3_config_launch_and_verify.cmd'
    $envSet = $false
    if(Test-Path $envLauncher){ $envSet = ([IO.File]::ReadAllText($envLauncher) -match 'CLASHAUTONODE_DATA=') }
    $dataCfg = Test-Path (Join-Path $a3.dataDir 'config.v2.json')
    $g2 = ($a3.currentUser -eq $TestUser -and -not $a3.isAdmin -and $a3.dataDir -like "$testRoot\*" -and $a3.dataDirWritable -and $dataCfg -and $envSet)
    $g2d = "user=$($a3.currentUser) admin=$($a3.isAdmin) dataDir=$($a3.dataDir) writable=$($a3.dataDirWritable) configOnDisk=$dataCfg launcherSetsEnv=$envSet"
} else { $g2d='A3 JSON missing' }
Add-Gate 'G2' $(if($g2){'PASS'}else{'FAIL'}) ($a3F.Name) $g2d

# ================= G3 =================
$g3 = $false; $g3d=''
$prodDataOk = ($cmpData -and $cmpData.verdict -eq 'IDENTICAL' -and $cmpData.changedCount -eq 0 -and $cmpData.removedCount -eq 0 -and $cmpData.addedCount -eq 0)
$prodRtOk   = ($cmpRt -and $cmpRt.verdict -eq 'IDENTICAL' -and $cmpRt.changedCount -eq 0 -and $cmpRt.removedCount -eq 0 -and $cmpRt.addedCount -eq 0)
$denied = ($a3 -and $a3.prodDataWriteAccess -eq 'ACCESS_DENIED' -and $a3.prodRuntimeWriteAccess -eq 'ACCESS_DENIED')
$g3 = ($runtimeCore -and $prodDataOk -and $prodRtOk -and $denied)
$g3d = "testRuntime=$runtimeActual core=$runtimeCore; prodData=$($cmpData.verdict)($($cmpData.unchanged)/$($cmpData.baselineCount)); prodRuntime=$($cmpRt.verdict)($($cmpRt.unchanged)/$($cmpRt.baselineCount)); a3ProdAccess=$($a3.prodDataWriteAccess)/$($a3.prodRuntimeWriteAccess)"
Add-Gate 'G3' $(if($g3){'PASS'}else{'FAIL'}) ($cmpDataF.Name + '; ' + $cmpRtF.Name) $g3d

# ================= G4 =================
$g4 = $false; $g4d=''
$notAdmin = ($setup -and -not $setup.isAdminMember -and $setup.enabled)
$noProc = ($proc.Count -eq 0)
$g4 = ($notAdmin -and $noProc)
$g4d = "standardUser=$notAdmin enabled=$($setup.enabled) isAdminMember=$($setup.isAdminMember); runningClashProcesses=$($proc.Count); 9091listeners=$($listen9091.Count)"
Add-Gate 'G4' $(if($g4){'PASS'}else{'FAIL'}) ($setupF.Name) $g4d

# ================= G5 =================
$meter = Join-Path $ProgramRoot 'scripts\measure_network.ps1'
$meterReady = Test-Path $meter
$gwUp = ($listen9091.Count -gt 0)
$g5 = ($meterReady -and $gwUp)
$g5d = "meterScript=$meterReady gateway9091=$gwUp budget=20MB/10min warn=16MB; controller-plane bytes parsed from gateway.log (external L0 estimated, C3 disabled)"
Add-Gate 'G5' $(if($g5){'PASS'}else{'FAIL'}) 'measure_network.ps1; gateway.log' $g5d

# ================= G6 =================
$g6=$false; $g6d=''
if($cfg){
    $autoSwitchOk = $true
    foreach($k in 'StallEnabled','FailEnabled','FullRetestEnabled','LatStallEnabled','AdaptiveInterval'){
        if($null -ne $cfg.Guard.AutoSwitch.PSObject.Properties[$k] -and $cfg.Guard.AutoSwitch.$k -eq $true){ $autoSwitchOk=$false }
    }
    $fieldsOk = ($cfg.Controller -eq 'http://127.0.0.1:9091' -and $cfg.AutoRun -eq $false -and $cfg.SaveConfig -eq $true `
        -and $cfg.Guard.Enabled -eq $false -and $cfg.Guard.ObserveOnly -eq $true -and $cfg.Ui.CloseAction -eq 'exit' -and $autoSwitchOk)
    $noWriteForward = ($gwForwardNonGet -eq 0)
    $g6 = ($fieldsOk -and $noWriteForward)
    $g6d = "controller=$($cfg.Controller) AutoRun=$($cfg.AutoRun) SaveConfig=$($cfg.SaveConfig) GuardEnabled=$($cfg.Guard.Enabled) ObserveOnly=$($cfg.Guard.ObserveOnly) CloseAction=$($cfg.Ui.CloseAction) autoSwitchAllOff=$autoSwitchOk; forwardGet=$gwForwardGet forwardNonGet=$gwForwardNonGet localReject=$gwReject localDeny=$gwDeny; C3=DISABLED(no bandwidth job; AutoRun=false)"
} else { $g6d='config unreadable' }
Add-Gate 'G6' $(if($g6){'PASS'}else{'FAIL'}) 'config.v2.json; gateway.log' $g6d

# ================= G7 =================
$g7=$false; $g7d=''
$dpapi = ($a3 -and $a3.secretState -eq 'DPAPI_OK' -and $a3.secretDpapiDecryptOk -and [int]$a3.secretLength -gt 0)
$cfgDpapi = ($cfg -and ([string]$cfg.Secret).StartsWith('dpapi:'))
$auth200 = $gwVersion200
$noLeak = (-not $gwAuthLeak)
$g7 = ($dpapi -and $cfgDpapi -and $auth200 -and $noLeak)
$g7d = "a3=$($a3.secretState)/decrypt=$($a3.secretDpapiDecryptOk)/len=$($a3.secretLength); configPrefix=dpapi; gatewayVersion200=$auth200; authHeaderInLog=$gwAuthLeak"
Add-Gate 'G7' $(if($g7){'PASS'}else{'FAIL'}) ($a3F.Name + '; gateway.log') $g7d

# ================= overall =================
$allPass = ($gates | Where-Object { $_.status -ne 'PASS' }).Count -eq 0
$overall = if($allPass){'ALL_PASS'}else{'BLOCKED'}

$result = [ordered]@{
    generatedAt = (Get-Date).ToString('o')
    phase = 'B pre-launch one-shot gate'
    overall = $overall
    launchAuthorized = $allPass
    gates = @($gates)
    notes = @(
        'Configuration-only launch (Secret entry) already occurred 10:30-10:32 and is NOT counted in the formal 10min/20MB run; its read-only GET traffic is disclosed in gateway.log.',
        'A3 runtimeExistsBefore=false is a path-name artifact: actual unpacked dir is runtime\2.6.11.0-f04-5ae59e87 (G3 uses the stamped directory).',
        'Secret plaintext was briefly visible in a user screenshot/chat; it was never written to evidence. Owner may rotate it after the test.'
    )
}
$jsonOut = Join-Path $ev 'L3_PRE_GATE_RESULT.json'
[IO.File]::WriteAllText($jsonOut, ($result | ConvertTo-Json -Depth 7), (New-Object Text.UTF8Encoding($false)))

$md = New-Object System.Collections.ArrayList
[void]$md.Add('# ROUND12 L3 R2 · G1–G7 一次性前置门槛结果')
[void]$md.Add('')
[void]$md.Add("- 生成时间：$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')")
[void]$md.Add("- 总体结论：**$overall**（launchAuthorized=$allPass）")
[void]$md.Add('- 说明：本门槛只读，未启动 EXE；G1–G7 全部 PASS 后才进入阶段 C 的唯一一次受控运行。')
[void]$md.Add('')
[void]$md.Add('| 门槛 | 结论 | 证据 | 细节 |')
[void]$md.Add('|---|---|---|---|')
foreach($g in $gates){
    $det = ($g.detail -replace '\|','\|')
    [void]$md.Add("| $($g.gate) | $($g.status) | $($g.evidence) | $det |")
}
[void]$md.Add('')
[void]$md.Add('## 备注')
foreach($n in $result.notes){ [void]$md.Add("- $n") }
$mdOut = Join-Path $ev 'L3_PRE_GATE_RESULT.md'
[IO.File]::WriteAllText($mdOut, ($md -join "`r`n"), (New-Object Text.UTF8Encoding($true)))

"OVERALL=$overall"
foreach($g in $gates){ "{0} {1}  {2}" -f $g.gate,$g.status,$g.detail }
"JSON=$jsonOut"
"MD=$mdOut"

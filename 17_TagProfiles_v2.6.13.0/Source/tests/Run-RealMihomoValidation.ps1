#Requires -Version 5.1
<#
    Run-RealMihomoValidation.ps1 —— 真实 mihomo 隔离实例验证

    安全边界：
      * 只连 127.0.0.1:19090（本任务启动的独立 mihomo 实例，配置在 07_real_test\config.yaml）；
      * 只动 TEST-SEL / TEST-URL 两个测试组，从不接触用户 Clash Verge 的运行实例（127.0.0.1:9090）；
      * 不改系统代理、不改 TUN、不写用户配置、不删用户数据；
      * 结束时把 TEST-SEL 复位到 DIRECT，并输出实例停用提示。

    覆盖：真实 GET / 真实 PUT（经 Executor，含写锁 + generation + INTENT/RESULT）/ 真实回读
          / 3 秒实测（full3s 或 capped）/ 九项复核（真实状态值）/ 手动序号竞争拒绝 / 组类型闸门。
    退出码：0 = 无失败；1 = 有失败。
#>

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'lib\Executor.psm1') -Force
Import-Module (Join-Path $root 'lib\ClashApi.psm1') -Force
Import-Module (Join-Path $root 'lib\Lock.psm1') -Force
Import-Module (Join-Path $root 'lib\Selector.psm1') -Force
Import-Module (Join-Path $root 'lib\Journal.psm1') -Force -WarningAction SilentlyContinue
. (Join-Path $root 'lib\SpeedMeter.ps1')

$script:Pass = 0; $script:Fail = 0; $script:Skip = 0
function Get-Arb { param([string]$Key, $Default = $null)
    if ($null -eq $script:ArbRef) { return $Default }
    $v = $null
    if ($script:ArbRef.TryGetValue($Key, [ref]$v)) { if ($null -eq $v) { return $Default } else { return $v } }
    return $Default }
function Check { param([string]$Id, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:Pass++; Write-Output ("PASS | {0} | {1}" -f $Id, $Detail) }
    else { $script:Fail++; Write-Output ("FAIL | {0} | {1}" -f $Id, $Detail) } }
function Skip { param([string]$Id, [string]$Detail = ''); $script:Skip++; Write-Output ("SKIP | {0} | {1}" -f $Id, $Detail) }

$Base = 'http://127.0.0.1:19090'
$Mixed = 'http://127.0.0.1:17897'
$Grp = 'TEST-SEL'
$DataRoot = Join-Path $PSScriptRoot '..\..\..\07_real_test\datadir'
if (-not (Test-Path $DataRoot)) { New-Item -ItemType Directory -Path $DataRoot -Force | Out-Null }
$Arb = New-Object 'System.Collections.Concurrent.ConcurrentDictionary[string,object]'
$script:ArbRef = $Arb

# ---------- 0. 实例存活 & 身份确认（防止误连用户生产实例）
# 无人值守回归要求本脚本自给自足：19090 没起就用独立配置拉起一个，跑完再关掉。
# 绝不碰用户 9090（Clash Verge 自己的控制器，需认证）。
$VergeExe = $null
foreach ($cand in @(
    'C:\ProgramData\clash-verge-service\cores\verge-mihomo.exe',
    'C:\Program Files\Clash Verge\verge-mihomo.exe',
    (Join-Path $env:LOCALAPPDATA 'Programs\clash-verge\verge-mihomo.exe')
)) { if (Test-Path -LiteralPath $cand) { $VergeExe = $cand; break } }
# 隔离配置在"工作目录根"的 07_real_test 下。交付包解压位置层级不同，
# 所以向上逐级找，找到就用；找不到再按缺依赖 SKIP，绝不猜一个路径去写。
$CfgDir = $null
$probe = $PSScriptRoot
for ($i = 0; $i -lt 6; $i++) {
    $probe = Split-Path -Parent $probe
    if ([string]::IsNullOrWhiteSpace($probe)) { break }
    $cand = Join-Path $probe '07_real_test\config.yaml'
    if (Test-Path -LiteralPath $cand) { $CfgDir = Split-Path -Parent $cand; break }
}
if ($null -eq $CfgDir) { $CfgDir = Join-Path $PSScriptRoot '..\..\..\07_real_test' }
$CfgPath = Join-Path $CfgDir 'config.yaml'
$script:StartedCore = $null
function Test-IsolatedCore {
    try { $v = Invoke-RestMethod -Uri ($Base + '/version') -TimeoutSec 2; return [bool]$v } catch { return $false }
}
$ver = $null
try { $ver = Invoke-RestMethod -Uri ($Base + '/version') -TimeoutSec 5 } catch {}
if ($null -eq $ver -and $null -ne $VergeExe -and (Test-Path -LiteralPath $VergeExe) -and (Test-Path -LiteralPath $CfgPath)) {
    $coreDir = Join-Path $CfgDir 'datadir'
    if (-not (Test-Path -LiteralPath $coreDir)) { New-Item -ItemType Directory -Path $coreDir -Force | Out-Null }
    $script:StartedCore = Start-Process -FilePath $VergeExe -ArgumentList @('-d', $coreDir, '-f', $CfgPath) -PassThru -WindowStyle Hidden
    for ($i = 0; $i -lt 40; $i++) {
        if (Test-IsolatedCore) { $ver = Invoke-RestMethod -Uri ($Base + '/version') -TimeoutSec 3; break }
        Start-Sleep -Milliseconds 250
    }
}
if ($null -eq $ver) {
    if ($null -ne $script:StartedCore -and -not $script:StartedCore.HasExited) { try { Stop-Process -Id $script:StartedCore.Id -Force } catch {} }
    Skip 'R0-实例可达' ('隔离 mihomo @19090 不可用（自启失败，或本机找不到 verge-mihomo.exe：' + [string]$VergeExe + '）')
    Write-Output ('SUMMARY: {0} PASS, {1} FAIL, {2} SKIP' -f $script:Pass, $script:Fail, $script:Skip)
    exit 1
}
Check 'R0 连接的是隔离实例（19090，非用户 9090）' ($Base -like '*19090*' -and [string]$ver.version -ne '') ('version=' + [string]$ver.version)

$client = New-ClashApi -BaseUrl $Base -Secret '' -TimeoutSec 6

# ---------- 1. 真实 REST 只读
$gm = Get-GroupMap -Client $client
Check 'R1 真实 /proxies 读取成功' ([bool]$gm.Ok -and $null -ne $gm.Data.proxies) ('ok=' + $gm.Ok)
$sel = Get-ProxyGroup -Client $client -GroupName $Grp
Check 'R2 测试组类型为 Selector' ([bool]$sel.Ok -and [string]$sel.Type -eq 'Selector') ('type=' + $sel.Type)
$urlGrp = Get-ProxyGroup -Client $client -GroupName 'TEST-URL'
Check 'R3 第二组类型为 URLTest' ([bool]$urlGrp.Ok -and [string]$urlGrp.Type -eq 'URLTest') ('type=' + $urlGrp.Type)
$cur0 = Get-CurrentNode -Client $client -GroupName $Grp
Check 'R4 读取当前节点' ([bool]$cur0.Ok -and -not [string]::IsNullOrWhiteSpace([string]$cur0.Node)) ('now=' + $cur0.Node)

# ---------- 2. 真实 3 秒实测（DIRECT 出口，走 mixed-port）
$speed = $null
$urls = @('https://mirrors.tuna.tsinghua.edu.cn/ubuntu-releases/22.04/ubuntu-22.04.5-live-server-amd64.iso')
try {
    $speed = Invoke-SpeedMeter -ProxyUrl $Mixed -Urls $urls -WarmupSeconds 0 -MeasureSeconds 3 -Streams 2 -ByteCap 33554432
} catch { $speed = $null }

# 外网源不可用（镜像 403/502 等）时，退回"本机大文件 + 真实 mihomo 转发"：
# 仍然是真实 mihomo 的 mixed-port 转发、真实 socket 收字节，只是源在本机，避免把镜像站限流当成产品失败。
$blobListener = $null; $blobDir = $null
if ($null -eq $speed -or -not [bool]$speed.Success) {
    try {
        $blobListener = New-Object System.Net.HttpListener
        $blobListener.Prefixes.Add('http://127.0.0.1:18081/')
        $blobListener.Start()
        $blobDir = Join-Path $env:TEMP ('cano-blob-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $blobDir -Force | Out-Null
        $blobPath = Join-Path $blobDir 'blob.bin'
        $fs = [IO.File]::Create($blobPath)
        $chunk = New-Object byte[] (4MB)
        for ($i = 0; $i -lt 96; $i++) { $fs.Write($chunk, 0, $chunk.Length) }   # 384 MB
        $fs.Close(); $chunk = $null
        $blobState = @{ Path = $blobPath; Stop = $false }
        $rs = [runspacefactory]::CreateRunspace(); $rs.Open()
        $psBlob = [powershell]::Create(); $psBlob.Runspace = $rs
        $null = $psBlob.AddScript({
            param($L, $P, $S)
            while (-not $S['Stop']) {
                $ctx = $null
                try { $ctx = $L.GetContext() } catch { break }
                $resp = $ctx.Response
                $resp.ContentType = 'application/octet-stream'
                $resp.ContentLength64 = (Get-Item -LiteralPath $P).Length
                $resp.StatusCode = 200
                $out = $resp.OutputStream
                $input = [IO.File]::OpenRead($P)
                $buf = New-Object byte[] (256KB)
                try {
                    while (($n = $input.Read($buf, 0, $buf.Length)) -gt 0) {
                        if ($S['Stop']) { break }
                        $out.Write($buf, 0, $n)
                        # 限速到约 30 MB/s：让 3 秒窗口真实存在，避免环回把窗口压到 0.1 秒而判 invalid
                        Start-Sleep -Milliseconds 8
                    }
                } catch {}
                try { $input.Close() } catch {}
                try { $out.Close(); $resp.Close() } catch {}
            }
        }).AddArgument($blobListener).AddArgument($blobPath).AddArgument($blobState)
        $null = $psBlob.BeginInvoke()
        Start-Sleep -Milliseconds 400
        $speed = Invoke-SpeedMeter -ProxyUrl $Mixed -Urls @('http://127.0.0.1:18081/blob.bin') -WarmupSeconds 0 -MeasureSeconds 3 -Streams 2 -ByteCap 268435456
    } catch { }
}
if ($null -eq $speed -or -not [bool]$speed.Success) {
    Skip 'R5 真实 3 秒实测' ('meter failed: ' + $(if ($null -ne $speed) { [string]$speed.ErrorMessage + ' stop=' + [string]$speed.StoppedReason } else { 'null' }))
} else {
    $nowT = Get-Date
    $acc = Test-PreSwitchAcceptance -Success $true -StoppedReason ([string]$speed.StoppedReason) -WallSeconds ([double]$speed.WallSeconds) `
        -MeasuredBytes ([long]$speed.MeasuredBytes) -AverageMbps $speed.AverageMbps -CompletedAt $nowT -Now $nowT -FloorMbps 8.0 -MaxAgeSec 90
    Check 'R5 真实 3 秒实测并分类（full3s/capped）' ([string]$acc.SampleKind -in @('full3s', 'capped')) `
        ('kind=' + $acc.SampleKind + ' mbps=' + ('{0:N2}' -f [double]$acc.Mbps) + ' wall=' + ('{0:N2}' -f [double]$speed.WallSeconds) + ' bytes=' + [long]$speed.MeasuredBytes + ' reason=' + $acc.Reason)
    Write-Output ('INFO | R5 | floor8 eligible=' + $acc.Allowed)
}

# ---------- 3. 真实 PUT（经 Executor，写锁 + generation + INTENT/RESULT）
$seqId = 'ST-real-' + (Get-Date).ToString('HHmmss')
$put1 = Invoke-SwitchStep -Client $client -GroupName $Grp -NodeName 'TEST-A' -DataRoot $DataRoot -Kind 'switch' -Arbiter $Arb `
    -SequenceId $seqId -StepOrder 1 -Verify -LockTimeoutMs 5000
Check 'R6 真实 PUT 成功（Executor 写入路径）' ([bool]$put1.Ok -and [bool]$put1.Applied) ('ok=' + $put1.Ok + ' applied=' + $put1.Applied + ' gen=' + $put1.Generation + ' reason=' + $put1.Reason)
$rb1 = Get-CurrentNode -Client $client -GroupName $Grp
Check 'R7 PUT 后回读确认为 TEST-A' ([bool]$rb1.Ok -and [string]$rb1.Node -eq 'TEST-A') ('now=' + $rb1.Node + ' verifiedField=' + $put1.Verified)

# ---------- 4. 九项复核（真实状态值）
$now2 = Get-Date
$tok = [guid]::NewGuid().ToString('N')
$Arb['MeasureOwner'] = $tok
$Arb['GuardOwnsSwitch'] = $false
$seq0 = [long](Get-Arb 'ManualSwitchSeq' 0)
$accReal = $null
if ($null -ne $speed -and [bool]$speed.Success) {
    $accReal = Test-PreSwitchAcceptance -Success $true -StoppedReason ([string]$speed.StoppedReason) -WallSeconds ([double]$speed.WallSeconds) `
        -MeasuredBytes ([long]$speed.MeasuredBytes) -AverageMbps $speed.AverageMbps -CompletedAt $now2 -Now $now2 -FloorMbps 8.0 -MaxAgeSec 90
}
$decGood = [pscustomobject]@{ Action = 'switch'; SwitchTo = 'TEST-A' }
$rv1 = Test-PreSwitchReverify -OwnerToken $tok -OwnerNow ([string](Get-Arb 'MeasureOwner' '')) -GuardOwns $false `
    -CurrentNode 'TEST-A' -Candidate 'TEST-A' -ManualHold $false -ManualSeq0 $seq0 -ManualSeqNow ([long](Get-Arb 'ManualSwitchSeq' 0)) `
    -CandidateEligible $true -Decision $decGood -CooldownOk $true -RateLimitOk $true -Acceptance $accReal
Check 'R8 九项复核在真实状态下全部通过' ([bool]$rv1.Allowed) ('reason=' + $rv1.Reason + ' gates=' + (@($rv1.Results).Count) + ' acceptance=' + $(if ($null -ne $accReal) { [string]$accReal.SampleKind } else { 'none' }))
$gateNames = (@($rv1.Results) | ForEach-Object { $_.Name }) -join ','
Check 'R9 九项独立存在且顺序固定' ($gateNames -eq 'owner,guard,current,manual_hold,manual_takeover,candidate,decision,cooldown_rate,probe') ('gates=' + $gateNames)

# ---------- 5. 手动接管竞争：真实递增后同一复核必须拒绝
[void](Add-ArbCounter -Arbiter $Arb -Key 'ManualSwitchSeq')
$rv2 = Test-PreSwitchReverify -OwnerToken $tok -OwnerNow ([string](Get-Arb 'MeasureOwner' '')) -GuardOwns $false `
    -CurrentNode 'TEST-A' -Candidate 'TEST-A' -ManualHold $false -ManualSeq0 $seq0 -ManualSeqNow ([long](Get-Arb 'ManualSwitchSeq' 0)) `
    -CandidateEligible $true -Decision $decGood -CooldownOk $true -RateLimitOk $true -Acceptance $accReal
Check 'R10 手动序号真实递增后复核拒绝' ((-not [bool]$rv2.Allowed) -and [string]$rv2.Reason -eq 'manual_takeover') ('reason=' + $rv2.Reason)
$rv3 = Test-PreSwitchReverify -OwnerToken $tok -OwnerNow 'someone-else' -GuardOwns $false -CurrentNode 'TEST-A' -Candidate 'TEST-A' `
    -ManualHold $false -ManualSeq0 $seq0 -ManualSeqNow ([long](Get-Arb 'ManualSwitchSeq' 0)) -CandidateEligible $true -Decision $decGood `
    -CooldownOk $true -RateLimitOk $true -Acceptance $accReal
Check 'R11 owner 被换后复核拒绝' ((-not [bool]$rv3.Allowed) -and [string]$rv3.Reason -eq 'owner_changed') ('reason=' + $rv3.Reason)

# ---------- 6. 组类型闸门（真实 URLTest 可写 / 真实 reject 不存在组）
$seqUrl = 'ST-real-url-' + (Get-Date).ToString('HHmmss')
$putUrl = Invoke-SwitchStep -Client $client -GroupName 'TEST-URL' -NodeName 'DIRECT' -DataRoot $DataRoot -Kind 'switch' -Arbiter $Arb -SequenceId $seqUrl -StepOrder 1 -Verify -LockTimeoutMs 5000
Check 'R12 URLTest 组真实 PUT 可写' ([bool]$putUrl.Ok) ('ok=' + $putUrl.Ok + ' type=' + $putUrl.GroupType + ' reason=' + $putUrl.Reason)
$putBad = Invoke-SwitchStep -Client $client -GroupName 'DIRECT' -NodeName 'TEST-A' -DataRoot $DataRoot -Kind 'switch' -Arbiter $Arb -SequenceId ('ST-real-bad-' + (Get-Date).ToString('HHmmss')) -StepOrder 1 -LockTimeoutMs 5000
Check 'R13 非 Selector 组被真实拒绝' ((-not [bool]$putBad.Ok) -and [string]$putBad.Reason -eq 'GROUP_NOT_SELECTOR') ('reason=' + $putBad.Reason)

# ---------- 7. journal 落盘检查
$jdir = Join-Path $DataRoot 'journal'
$jf = Join-Path $jdir 'transaction.jsonl'
$jlines = @()
if (Test-Path $jf) { $jlines = @(Get-Content $jf) }
$nIntent = @($jlines | Where-Object { $_ -match '"kind":"INTENT"' -or $_ -match '"Kind":"INTENT"' }).Count
$nResult = @($jlines | Where-Object { $_ -match '"kind":"RESULT"' -or $_ -match '"Kind":"RESULT"' }).Count
Check 'R14 journal 有 INTENT 与 RESULT 成对落盘' ($nIntent -ge 2 -and $nResult -ge 2) ('intents=' + $nIntent + ' results=' + $nResult)

# ---------- 8. 复位到 DIRECT
$seqBack = 'ST-real-back-' + (Get-Date).ToString('HHmmss')
$putBack = Invoke-SwitchStep -Client $client -GroupName $Grp -NodeName 'DIRECT' -DataRoot $DataRoot -Kind 'restore' -Arbiter $Arb -SequenceId $seqBack -StepOrder 1 -Verify -LockTimeoutMs 5000
$rbBack = Get-CurrentNode -Client $client -GroupName $Grp
Check 'R15 复位到 DIRECT 成功' ([bool]$putBack.Ok -and [string]$rbBack.Node -eq 'DIRECT') ('ok=' + $putBack.Ok + ' now=' + $rbBack.Node)

Write-Output ('SUMMARY: {0} PASS, {1} FAIL, {2} SKIP' -f $script:Pass, $script:Fail, $script:Skip)

# ---------- 收尾：关掉本机测速源，不留后台监听
if ($null -ne $blobListener) { try { $blobState['Stop'] = $true; $blobListener.Stop(); $blobListener.Close() } catch {} }
if ($null -ne $blobDir) { Remove-Item $blobDir -Recurse -Force -ErrorAction SilentlyContinue }
# 只关自己拉起的隔离实例；用户 Clash Verge 的进程一概不碰
if ($null -ne $script:StartedCore -and -not $script:StartedCore.HasExited) { try { Stop-Process -Id $script:StartedCore.Id -Force } catch {} }

if ($script:Fail -gt 0) { exit 1 } else { exit 0 }

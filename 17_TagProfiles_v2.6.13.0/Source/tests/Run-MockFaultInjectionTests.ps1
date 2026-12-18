[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
# Run-MockFaultInjectionTests.ps1 — T10 修复配套：mock 容错 / 故障注入验收（PowerShell 5.1）
# 目标不是"Abort 不抛异常"，而是证明：客户端中途截断连接后，mock 仍能继续接收并
# 完整服务新请求；warm+cap 连续 20 轮不退化；失败归因不会被 SKIP 吞掉。
# 只操作 127.0.0.1 随机端口的 mock，不连接真实 Clash / 真实代理。

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$base = Split-Path -Parent $root
Import-Module (Join-Path $root "Mock-Controller.psm1") -Force
. (Join-Path $base "lib/SpeedMeter.ps1")

$script:Pass = 0
$script:Fail = 0
function Check {
    param([string]$Name, [bool]$Condition, [string]$Detail)
    if ($Condition) { $script:Pass++; Write-Output ("PASS | " + $Name + " | " + $Detail) }
    else { $script:Fail++; Write-Output ("FAIL | " + $Name + " | " + $Detail) }
}

function Read-HttpHead {
    # 读够 $Bytes 就主动断开，并用 LingerState(0) 发 RST：
    # 这是最恶劣的"客户端中途截断"，等价于测速器按 cap 提前停止。
    param([string]$Url, [int]$Bytes = 65536, [bool]$Rst = $true)
    $u = [Uri]$Url
    $tcp = New-Object System.Net.Sockets.TcpClient
    try {
        $tcp.Connect($u.Host, $u.Port)
        $st = $tcp.GetStream()
        $req = "GET " + $u.PathAndQuery + " HTTP/1.1`r`nHost: " + $u.Host + "`r`nConnection: close`r`n`r`n"
        $rb = [Text.Encoding]::ASCII.GetBytes($req)
        $st.Write($rb, 0, $rb.Length)
        $st.Flush()
        $buf = New-Object byte[] 4096
        $got = 0
        while ($got -lt $Bytes) {
            $n = $st.Read($buf, 0, $buf.Length)
            if ($n -le 0) { break }
            $got += $n
        }
        return $got
    } finally {
        if ($Rst) { try { $tcp.LingerState = New-Object System.Net.Sockets.LingerState($true, 0) } catch {} }
        try { $tcp.Close() } catch {}
    }
}

function Get-Healthy {
    param([object]$Mock, [int]$TimeoutMs = 2000)
    return (Test-MockHealthy -Mock $Mock -TimeoutMs $TimeoutMs)
}

$mock = Start-MockController
$base0 = $mock.BaseUrl

try {
    # ---- FI0 基线：健康 + 一次完整下载 ----
    $h0 = Get-Healthy $mock
    $full = Invoke-SpeedMeter -ProxyUrl "" -Urls @($base0 + "/__mock/data?bytes=1048576") -WarmupSeconds 0 -MeasureSeconds 3 -Streams 1 -ByteCap 52428800L
    Check "FI0 基线健康与完整下载" ($h0.Healthy -and $full.Success -and $full.MeasuredBytes -gt 0 -and $full.TotalBytes -ge 1048576) `
        "healthy=$($h0.Healthy)|$($h0.Reason), total=$($full.TotalBytes), reason=$($full.StoppedReason)"

    # ---- FI1 单连接截断后，新请求必须被完整服务 ----
    $cut = Read-HttpHead -Url ($base0 + "/__mock/data?bytes=50000000") -Bytes 65536
    $h1 = Get-Healthy $mock
    $after1 = Invoke-SpeedMeter -ProxyUrl "" -Urls @($base0 + "/__mock/data?bytes=1048576") -WarmupSeconds 0 -MeasureSeconds 3 -Streams 1 -ByteCap 52428800L
    Check "FI1 截断后 mock 仍服务新请求" ($cut -gt 0 -and $h1.Healthy -and $after1.Success -and $after1.MeasuredBytes -gt 0 -and $after1.TotalBytes -ge 1048576) `
        "cutAfter=$cut B, healthy=$($h1.Healthy)|$($h1.Reason), aborted=$($h1.Aborted), nextTotal=$($after1.TotalBytes)/$($after1.StoppedReason)"

    # ---- FI2 两个并发截断 ----
    $truncJob = {
        param($u)
        $t = New-Object Net.Sockets.TcpClient
        $x = [Uri]$u
        $t.Connect($x.Host, $x.Port)
        $s = $t.GetStream()
        $b = [Text.Encoding]::ASCII.GetBytes("GET $($x.PathAndQuery) HTTP/1.1`r`nHost: $($x.Host)`r`nConnection: close`r`n`r`n")
        $s.Write($b, 0, $b.Length)
        $buf = New-Object byte[] 4096
        $g = 0
        while ($g -lt 32768) { $n = $s.Read($buf, 0, $buf.Length); if ($n -le 0) { break }; $g += $n }
        try { $t.LingerState = New-Object Net.Sockets.LingerState($true, 0) } catch {}
        $t.Close()
        return $g
    }
    $job1 = Start-Job -ScriptBlock $truncJob -ArgumentList ($base0 + "/__mock/data?bytes=50000000")
    $job2 = Start-Job -ScriptBlock $truncJob -ArgumentList ($base0 + "/__mock/data?bytes=50000000")
    $jobs = @($job1, $job2)
    $null = $jobs | Wait-Job -Timeout 30
    $jr = @($jobs | ForEach-Object { $_.Output } )
    $jobs | Remove-Job -Force
    $h2 = Get-Healthy $mock
    $after2 = Invoke-SpeedMeter -ProxyUrl "" -Urls @($base0 + "/__mock/data?bytes=1048576") -WarmupSeconds 0 -MeasureSeconds 3 -Streams 1 -ByteCap 52428800L
    Check "FI2 双并发截断后 mock 仍服务" ($h2.Healthy -and $after2.Success -and $after2.MeasuredBytes -gt 0 -and $after2.TotalBytes -ge 1048576) `
        "jobs=$($jr.Count), healthy=$($h2.Healthy)|$($h2.Reason), aborted=$($h2.Aborted), nextTotal=$($after2.TotalBytes)"

    # ---- FI3 slowdata（32KB/块 + 5ms 延迟）截断 ----
    $cut3 = Read-HttpHead -Url ($base0 + "/__mock/slowdata?bytes=20000000") -Bytes 131072
    $h3 = Get-Healthy $mock
    $after3 = Invoke-SpeedMeter -ProxyUrl "" -Urls @($base0 + "/__mock/data?bytes=524288") -WarmupSeconds 0 -MeasureSeconds 3 -Streams 1 -ByteCap 52428800L
    Check "FI3 slowdata 截断后 mock 仍服务" ($cut3 -gt 0 -and $h3.Healthy -and $after3.Success -and $after3.MeasuredBytes -gt 0 -and $after3.TotalBytes -ge 524288) `
        "cutAfter=$cut3 B, healthy=$($h3.Healthy)|$($h3.Reason), nextTotal=$($after3.TotalBytes)"

    # ---- FI4 warm+cap 连续 20 轮，每轮后健康 ----
    $rows = @()
    $allOk = $true
    $fi4Rounds = 20
    if ($env:FI4_ROUNDS) { $fi4Rounds = [int]$env:FI4_ROUNDS }
    for ($i = 1; $i -le $fi4Rounds; $i++) {
        $w = Invoke-SpeedMeter -ProxyUrl "" -Urls @($base0 + "/__mock/slowdata?bytes=20000000") -WarmupSeconds 1 -MeasureSeconds 1 -Streams 1 -ByteCap 52428800L
        $c = Invoke-SpeedMeter -ProxyUrl "" -Urls @($base0 + "/__mock/data?bytes=5000000&r=$i") -WarmupSeconds 0 -MeasureSeconds 2 -Streams 2 -ByteCap 300000L
        $h = Get-Healthy $mock
        $ok = $w.Success -and $w.TotalBytes -gt $w.MeasuredBytes -and $w.MeasuredBytes -gt 0 -and
              $c.Success -and $c.StoppedReason -eq "byte_cap" -and $c.TotalBytes -le (300000L + 131072L) -and $h.Healthy
        if (-not $ok) { $allOk = $false }
        $rows += [pscustomobject]@{ Round = $i; WarmTotal = $w.TotalBytes; WarmMeasured = $w.MeasuredBytes; CapTotal = $c.TotalBytes; CapReason = $c.StoppedReason; Healthy = $h.Healthy; Aborted = $h.Aborted; Ok = $ok }
        Write-Output ("ROUND | {0,2} | warm={1}/{2} | cap={3} | {4} | healthy={5} aborted={6} | {7}" -f $i, $w.TotalBytes, $w.MeasuredBytes, $c.TotalBytes, $c.StoppedReason, $h.Healthy, $h.Aborted, $(if ($ok) { 'OK' } else { 'BAD' }))
    }
    $rows | ForEach-Object { Write-Output ("ROUND | {0,2} | warm={1,9}/{2,9} | cap={3,7} | {4,-10} | healthy={5} aborted={6} | {7}" -f $_.Round, $_.WarmTotal, $_.WarmMeasured, $_.CapTotal, $_.CapReason, $_.Healthy, $_.Aborted, $(if ($_.Ok) { 'OK' } else { 'BAD' })) }
    $okCount = @($rows | Where-Object { $_.Ok }).Count
    Check ("FI4 warm+cap 连续 " + $fi4Rounds + " 轮") ($allOk -and $okCount -eq $fi4Rounds) "okRounds=$okCount/$fi4Rounds, abortedFinal=$($rows[-1].Aborted), mock port=$($mock.Port)"

    # ---- FI5 启停循环 5 次 ----
    $cycleOk = $true
    for ($i = 1; $i -le 5; $i++) {
        $m2 = Start-MockController
        $hh = Get-Healthy $m2
        if (-not $hh.Healthy) { $cycleOk = $false }
        Stop-MockController -Mock $m2
    }
    $hAfterCycles = Get-Healthy $mock
    Check "FI5 启停 5 轮不残留" ($cycleOk -and $hAfterCycles.Healthy) "cycles=5, origMockHealthy=$($hAfterCycles.Healthy)"

    # ---- FI6 SKIP 归因：只有"监听已停"才允许 SKIP ----
    # Windows 上对已关闭端口既有 RST 也有静默丢弃（两者都可能出现），
    # 所以判定 SKIP 的依据不是 connect 的具体错误码，而是"mock 监听器确实已停"。
    $m3 = Start-MockController
    $m3Port = $m3.Port
    Stop-MockController -Mock $m3
    $deadListening = $true
    try { $deadListening = [bool]$m3.State["listener"].IsListening } catch { $deadListening = $false }
    $dead = [pscustomobject]@{ Port = $m3Port; BaseUrl = "http://127.0.0.1:$m3Port" }
    $hd = Get-Healthy $dead -TimeoutMs 800
    $liveListening = $false
    try { $liveListening = [bool]$mock.State["listener"].IsListening } catch { $liveListening = $false }
    Check "FI6 SKIP 只在监听已停时成立" ((-not $hd.Healthy) -and (-not $deadListening) -and $liveListening) `
        "stoppedPort=$m3Port unreachable=$(-not $hd.Healthy)/$($hd.Reason), stoppedListener=$deadListening, liveMockListening=$liveListening"

    # ---- FI7 断言计数证据：aborted 增加、reqErrors 不因截断爆掉 ----
    $hf = Get-Healthy $mock
    Check "FI7 截断被服务端记账" ($hf.Aborted -ge 3 -and $hf.ReqErrors -le 4) `
        "aborted=$($hf.Aborted) (>=3 次截断), reqErrors=$($hf.ReqErrors)"
}
finally {
    Stop-MockController -Mock $mock
}

Write-Output ""
Write-Output ("SUMMARY: {0} PASS, {1} FAIL" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 }

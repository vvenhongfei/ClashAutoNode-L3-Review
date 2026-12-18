# Mock-Controller.psm1 — 本地 Mock Clash Controller，测试专用
# 仅监听 127.0.0.1 随机端口；不连接任何真实 Clash / 真实代理。
#
# T10 修复（仅测试基础设施）：
#   1) 响应体逐块写 + 有界等待（WriteAsync.Wait(3000)），客户端中途断开时 Abort 并让出循环；
#   2) 请求级异常隔离，单请求失败不杀死监听循环，异常计入 reqErrors；
#   3) 新增 /__mock/health 与 Test-MockHealthy（TcpClient 直连，天然不走系统代理）。
# 产品计量逻辑（lib/SpeedMeter.ps1）未改动。

$script:MockLoop = @'
param($state)
$listener = $state["listener"]
$started = Get-Date
function Write-Json($ctx, $status, $obj) {
    $bytes = [System.Text.Encoding]::UTF8.GetBytes(($obj | ConvertTo-Json -Depth 8 -Compress))
    $ctx.Response.StatusCode = $status
    $ctx.Response.ContentType = "application/json; charset=utf-8"
    $ctx.Response.ContentLength64 = $bytes.Length
    $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $ctx.Response.Close()
}
function Get-Param($ctx, $name) {
    $v = $ctx.Request.QueryString[$name]
    return $v
}
function Add-Counter($name) {
    try { $state[$name] = [int]$state[$name] + 1 } catch {}
}
# 逐块写响应体：每块最多等 3 秒。客户端按 cap 截断后主动断开时，WriteAsync 的返回
# 永远等不到，若同步 Write 就会把单线程循环卡死在这里；有界等待保证循环一定能回到
# GetContextAsync，后续请求照常服务。
function Send-Stream($ctx, [long]$bytes, [bool]$slow) {
    $ctx.Response.StatusCode = 200
    $ctx.Response.ContentType = "application/octet-stream"
    $ctx.Response.ContentLength64 = $bytes
    $buffer = New-Object byte[] 32768
    $sent = 0L
    $broken = $false
    while ($sent -lt $bytes -and -not $state["stop"]) {
        $chunk = [int][Math]::Min($buffer.Length, $bytes - $sent)
        $ok = $false
        try {
            $task = $ctx.Response.OutputStream.WriteAsync($buffer, 0, $chunk)
            $ok = $task.Wait(3000)
        } catch { $ok = $false }
        if (-not $ok) { $broken = $true; break }
        if ($slow) {
            try { $ctx.Response.OutputStream.Flush() } catch { $broken = $true; break }
            Start-Sleep -Milliseconds 5
        }
        $sent += $chunk
    }
    if ($broken -or $state["stop"]) {
        Add-Counter "aborted"
        try { $ctx.Response.Abort() } catch {}
    } else {
        try { $ctx.Response.Close() } catch { Add-Counter "aborted" }
    }
    return $sent
}
$task = $listener.GetContextAsync()
while (-not $state["stop"]) {
    # 关键：始终只保留"一个"未完成的 GetContextAsync。
    # 旧实现每 200ms 超时就 new 一个新 task 并 continue，被丢弃的 task 仍挂在
    # HttpListener 上；下一个连接会被投递给那个没人收的 task，于是出现
    # "端口连得上、永远没响应"——这才是 T10 偶发 no_bytes 的真正机制。
    if (-not $task.Wait(200)) { continue }
    $ctx = $null
    $acceptFault = $false
    try { $ctx = $task.Result } catch { $acceptFault = $true }
    if ($state["stop"]) { break }
    try { $task = $listener.GetContextAsync() } catch { break }
    if ($acceptFault -or $null -eq $ctx) { continue }
    try {
        $path = [System.Uri]::UnescapeDataString($ctx.Request.Url.AbsolutePath)
        $method = $ctx.Request.HttpMethod
        $mode = [string]$state["mode"]

        if ($path -like "/__mock/*") {
            if ($path -eq "/__mock/mode") {
                $state["mode"] = [string](Get-Param $ctx "value")
                Write-Json $ctx 200 @{ ok = $true }
            } elseif ($path -eq "/__mock/delay") {
                $node = [string](Get-Param $ctx "node")
                $state["delay.$node"] = [string](Get-Param $ctx "value")
                Write-Json $ctx 200 @{ ok = $true }
            } elseif ($path -eq "/__mock/connections") {
                $state["connections"] = [long](Get-Param $ctx "bytes")
                Write-Json $ctx 200 @{ ok = $true }
            } elseif ($path -eq "/__mock/health") {
                $up = [int]((Get-Date) - $started).TotalSeconds
                Write-Json $ctx 200 @{ ok = $true; aborted = [int]$state["aborted"]; reqErrors = [int]$state["reqErrors"]; uptimeSec = $up }
            } elseif ($path -eq "/__mock/switch") {
                $arr = @($state["switches"].ToArray())
                Write-Json $ctx 200 @{ switches = $arr }
            } elseif ($path -eq "/__mock/switch/clear") {
                $item = $null
                while ($state["switches"].TryDequeue([ref]$item)) {}
                Write-Json $ctx 200 @{ ok = $true }
            } elseif ($path -eq "/__mock/data") {
                $bytes = [long](Get-Param $ctx "bytes")
                if ($bytes -le 0) { $bytes = 2000000 }
                $null = Send-Stream $ctx $bytes $false
            } elseif ($path -eq "/__mock/slowdata") {
                $bytes = [long](Get-Param $ctx "bytes")
                if ($bytes -le 0) { $bytes = 20000000 }
                $null = Send-Stream $ctx $bytes $true
            } elseif ($path -eq "/__mock/none") {
                Write-Json $ctx 404 @{ error = "not_found" }
            } else {
                Write-Json $ctx 404 @{ error = "unknown_mock_route" }
            }
            continue
        }

        if ($mode -eq "unauth") { Write-Json $ctx 401 @{ error = "unauthorized" }; continue }

        if ($path -eq "/version") {
            Write-Json $ctx 200 @{ version = "1.0-mock"; premium = $false }
            continue
        }
        if ($path -eq "/proxies") {
            if ($null -ne $state["proxiesRaw"]) {
                $raw = [string]$state["proxiesRaw"]
                $bytes = [System.Text.Encoding]::UTF8.GetBytes($raw)
                $ctx.Response.StatusCode = 200
                $ctx.Response.ContentType = "application/json"
                $ctx.Response.ContentLength64 = $bytes.Length
                $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
                $ctx.Response.Close()
                continue
            }
            if ($null -ne $state["proxiesOverride"]) {
                Write-Json $ctx 200 $state["proxiesOverride"]
                continue
            }
            $p = New-Object PSObject
            $all = @("Node-A","Node-B","Node-C","DIRECT","Auto-Group")
            $g = [pscustomobject]@{ type = "Selector"; now = [string]$state["current"]; all = $all }
            Add-Member -InputObject $p -MemberType NoteProperty -Name "GLOBAL" -Value $g -Force
            foreach ($n in @("Node-A","Node-B","Node-C")) {
                Add-Member -InputObject $p -MemberType NoteProperty -Name $n -Value ([pscustomobject]@{ type = "Shadowsocks"; now = $n; all = @() }) -Force
            }
            Add-Member -InputObject $p -MemberType NoteProperty -Name "Auto-Group" -Value ([pscustomobject]@{ type = "URLTest"; now = "Node-A"; all = @("Node-A","Node-B") }) -Force
            Write-Json $ctx 200 @{ proxies = $p }
            continue
        }
        if ($path -eq "/connections") {
            $conn = @([pscustomobject]@{ download = [long]$state["connections"] })
            Write-Json $ctx 200 @{ connections = $conn }
            continue
        }
        if ($path -match "^/proxies/([^/]+)/delay$") {
            $node = $Matches[1]
            $key = "delay.$node"
            $raw = [string]$state[$key]
            if ([string]::IsNullOrEmpty($raw)) { $raw = "120" }
            if ($raw -match "timeout|fail") { Write-Json $ctx 400 @{ error = "delay_failed" }; continue }
            $d = 0
            if (-not [int]::TryParse($raw, [ref]$d)) { $d = 120 }
            Write-Json $ctx 200 @{ delay = $d }
            continue
        }
        if ($path -match "^/proxies/([^/]+)$") {
            $name = $Matches[1]
            if ($method -eq "PUT") {
                $reader = New-Object System.IO.StreamReader($ctx.Request.InputStream)
                $body = $reader.ReadToEnd()
                $target = ""
                try { $target = [string](($body | ConvertFrom-Json).name) } catch {}
                $state["current"] = $target
                $state["switches"].Enqueue([pscustomobject]@{ at = (Get-Date).ToString("o"); from = [string]$state["lastFrom"]; to = $target })
                Write-Json $ctx 200 @{ ok = $true }
                continue
            }
            if ($name -eq "GLOBAL") {
                Write-Json $ctx 200 @{ type = "Selector"; now = [string]$state["current"]; all = @("Node-A","Node-B","Node-C","DIRECT","Auto-Group") }
                continue
            }
            if ($name -eq "Auto-Group") {
                Write-Json $ctx 200 @{ type = "URLTest"; now = "Node-A"; all = @("Node-A","Node-B") }
                continue
            }
            Write-Json $ctx 200 @{ type = "Shadowsocks"; now = $name; all = @() }
            continue
        }
        Write-Json $ctx 404 @{ error = "not_found" }
    } catch {
        # 请求级隔离：一个坏客户端只影响它自己，监听循环继续。
        Add-Counter "reqErrors"
        try { $ctx.Response.Abort() } catch {}
    }
}
'@

function Start-MockController {
    $state = New-Object 'System.Collections.Concurrent.ConcurrentDictionary[string,object]'
    $listener = New-Object System.Net.HttpListener
    $port = 0
    for ($try = 0; $try -lt 20; $try++) {
        $candidate = (Get-Random -Minimum 20000 -Maximum 60000)
        try {
            $listener.Prefixes.Clear()
            $listener.Prefixes.Add("http://127.0.0.1:$candidate/")
            $listener.Start()
            $port = $candidate
            break
        } catch { Start-Sleep -Milliseconds 30 }
    }
    if ($port -eq 0) { throw "无法启动 Mock Controller 监听端口" }

    $state["listener"] = $listener
    $state["stop"] = $false
    $state["mode"] = "ok"
    $state["current"] = "Node-A"
    $state["lastFrom"] = "Node-A"
    $state["connections"] = 0L
    $state["aborted"] = 0
    $state["reqErrors"] = 0
    $state["switches"] = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
    foreach ($n in @("Node-A","Node-B","Node-C","Auto-Group")) { $state["delay.$n"] = 120 }
    $state["proxiesOverride"] = $null
    $state["proxiesRaw"] = $null

    $rs = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
    $rs.Open()
    $ps = [System.Management.Automation.PowerShell]::Create()
    $ps.Runspace = $rs
    $null = $ps.AddScript($script:MockLoop).AddArgument($state)
    $async = $ps.BeginInvoke()

    return [pscustomobject]@{
        Port = $port
        BaseUrl = "http://127.0.0.1:$port"
        State = $state
        Runspace = $rs
        PowerShell = $ps
        Async = $async
    }
}

function Stop-MockController {
    param([object]$Mock)
    if ($null -eq $Mock) { return }
    $Mock.State["stop"] = $true
    try { $Mock.State["listener"].Stop(); $Mock.State["listener"].Close() } catch {}
    try { $Mock.PowerShell.EndInvoke($Mock.Async) | Out-Null } catch {}
    try { $Mock.PowerShell.Dispose() } catch {}
    try { $Mock.Runspace.Close(); $Mock.Runspace.Dispose() } catch {}
}

function Test-MockHealthy {
    # 用裸 TcpClient 走 127.0.0.1，不经过 Invoke-RestMethod/WebRequest，
    # 因此系统代理（本机 Clash）不会影响"mock 是否活着"的判断。
    # Reason: ok / connect_refused / connect_timeout / no_response / error
    param([object]$Mock, [int]$TimeoutMs = 1500)
    if ($null -eq $Mock) { return [pscustomobject]@{ Healthy = $false; Reason = 'no_mock'; Aborted = 0; ReqErrors = 0; Detail = '' } }
    $tcp = $null
    try {
        $tcp = New-Object System.Net.Sockets.TcpClient
        $iar = $tcp.BeginConnect("127.0.0.1", [int]$Mock.Port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs)) {
            return [pscustomobject]@{ Healthy = $false; Reason = 'connect_timeout'; Aborted = 0; ReqErrors = 0; Detail = "port=$($Mock.Port)" }
        }
        try { $tcp.EndConnect($iar) } catch {
            return [pscustomobject]@{ Healthy = $false; Reason = 'connect_refused'; Aborted = 0; ReqErrors = 0; Detail = $_.Exception.Message }
        }
        $tcp.ReceiveTimeout = $TimeoutMs
        $stream = $tcp.GetStream()
        $req = "GET /__mock/health HTTP/1.1`r`nHost: 127.0.0.1`r`nConnection: close`r`n`r`n"
        $bytes = [System.Text.Encoding]::ASCII.GetBytes($req)
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush()
        $sb = New-Object System.Text.StringBuilder
        $buf = New-Object byte[] 4096
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
            if ($stream.DataAvailable) {
                $n = $stream.Read($buf, 0, $buf.Length)
                if ($n -le 0) { break }
                [void]$sb.Append([System.Text.Encoding]::ASCII.GetString($buf, 0, $n))
            } else { Start-Sleep -Milliseconds 10 }
            if ($sb.ToString() -match '"ok":true') { break }
        }
        $text = $sb.ToString()
        if ($text -match '"ok":true') {
            $ab = 0; if ($text -match '"aborted":(\d+)') { $ab = [int]$Matches[1] }
            $er = 0; if ($text -match '"reqErrors":(\d+)') { $er = [int]$Matches[1] }
            return [pscustomobject]@{ Healthy = $true; Reason = 'ok'; Aborted = $ab; ReqErrors = $er; Detail = "port=$($Mock.Port)" }
        }
        return [pscustomobject]@{ Healthy = $false; Reason = 'no_response'; Aborted = 0; ReqErrors = 0; Detail = ("recvBytes=" + $text.Length) }
    } catch {
        return [pscustomobject]@{ Healthy = $false; Reason = 'error'; Aborted = 0; ReqErrors = 0; Detail = $_.Exception.Message }
    } finally { if ($null -ne $tcp) { try { $tcp.Close() } catch {} } }
}

function Set-MockDelay {
    param([object]$Mock, [string]$Node, $Value)
    $Mock.State["delay.$Node"] = [string]$Value
}

function Set-MockProxies {
    # 用定制 /proxies 载荷跑 REST 边界用例（重复名、空串、类型异常、字段顺序变化）。
    param([object]$Mock, $Proxies)
    $Mock.State["proxiesOverride"] = $Proxies
    $Mock.State["proxiesRaw"] = $null
}

function Set-MockRawProxies {
    param([object]$Mock, [string]$Json)
    $Mock.State["proxiesRaw"] = $Json
    $Mock.State["proxiesOverride"] = $null
}

function Reset-MockProxies {
    param([object]$Mock)
    $Mock.State["proxiesOverride"] = $null
    $Mock.State["proxiesRaw"] = $null
}

function Set-MockMode {
    param([object]$Mock, [string]$Mode)
    $Mock.State["mode"] = $Mode
}

function Set-MockConnections {
    param([object]$Mock, [long]$Bytes)
    $Mock.State["connections"] = $Bytes
}

function Get-MockSwitches {
    param([object]$Mock)
    # Use HttpWebRequest with proxy disabled: the test env may set HTTP_PROXY,
    # and Invoke-RestMethod can route localhost traffic through it, causing timeouts.
    $url = $Mock.BaseUrl + "/__mock/switch"
    $req = [System.Net.WebRequest]::Create($url)
    $req.Proxy = $null
    $req.Timeout = 3000
    try {
        $resp = $req.GetResponse()
        try {
            $stream = $resp.GetResponseStream()
            $reader = New-Object System.IO.StreamReader($stream)
            try { $text = $reader.ReadToEnd() } finally { $reader.Dispose() }
            $obj = $text | ConvertFrom-Json
            return @($obj.switches)
        } finally { $resp.Close() }
    } catch {
        return @()
    }
}

Export-ModuleMember -Function Start-MockController, Stop-MockController, Test-MockHealthy, Set-MockDelay, Set-MockMode, Set-MockConnections, Get-MockSwitches, Set-MockProxies, Set-MockRawProxies, Reset-MockProxies

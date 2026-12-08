# L3 R2 GET-only controller gateway (PS 5.1 compatible).
# Listens on 127.0.0.1:9091, fixed upstream http://127.0.0.1:9090.
# Only whitelisted GET paths are forwarded. Every other method (POST/PUT/PATCH/DELETE/...)
# is rejected locally with 405 and NEVER forwarded. Authorization headers are forwarded but
# never logged. This gateway is a local loopback-only test harness; it is not a general proxy.
param(
    [switch]$Run,
    [switch]$SelfTest,
    [string]$Listen = 'http://127.0.0.1:9091/',
    [string]$Upstream = 'http://127.0.0.1:9090',
    [string]$LogPath = 'C:\ProgramData\ClashAutoNode-L3\evidence\gateway.log'
)

$ErrorActionPreference = 'Stop'
if (-not (Test-Path -LiteralPath (Split-Path $LogPath -Parent))) {
    New-Item -ItemType Directory -Path (Split-Path $LogPath -Parent) -Force | Out-Null
}

# Ordered whitelist of read-only path patterns (path without query).
$script:Allowed = @(
    '^/version$',
    '^/configs$',
    '^/proxies$',
    '^/rules$',
    '^/group(/.*)?$',
    '^/proxies/[^/]+/delay$',
    '^/proxies/[^/]+$',
    '^/connections$',
    '^/memory$',
    '^/providers/(proxies|rules)(/.*)?$',
    '^/traffic$',
    '^/logs$'
)

function Write-GwLog([string]$msg) {
    $line = ('{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff'), $msg)
    try { Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8 } catch {}
}

function Test-AllowedPath([string]$pathOnly) {
    foreach ($p in $script:Allowed) { if ($pathOnly -match $p) { return $true } }
    return $false
}

function Send-Simple([System.Net.HttpListenerContext]$ctx, [int]$code, [string]$text) {
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($text)
        $ctx.Response.StatusCode = $code
        $ctx.Response.ContentType = 'text/plain; charset=utf-8'
        $ctx.Response.ContentLength64 = $bytes.Length
        $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    } catch {} finally {
        try { $ctx.Response.OutputStream.Close() } catch {}
        try { $ctx.Response.Close() } catch {}
    }
}

function Handle-Context([System.Net.HttpListenerContext]$ctx) {
    $req = $ctx.Request
    $method = $req.HttpMethod
    $rawUrl = $req.Url.PathAndQuery
    $pathOnly = $req.Url.AbsolutePath
    # Never log query secrets; query for delay is a public URL, but strip any token-like param defensively.
    $safeQuery = $req.Url.Query
    if ($safeQuery -match '(?i)(secret|token|key|auth|password)=') { $safeQuery = '[redacted-query]' }

    if ($method -ne 'GET') {
        Write-GwLog ("REJECT method={0} path={1} query={2} ->405 (not forwarded)" -f $method, $pathOnly, $safeQuery)
        Send-Simple $ctx 405 'Method Not Allowed (GET-only test gateway)'
        return
    }
    if (-not (Test-AllowedPath $pathOnly)) {
        Write-GwLog ("DENY path={0} query={1} ->404 (not in GET whitelist)" -f $pathOnly, $safeQuery)
        Send-Simple $ctx 404 'Not in read-only whitelist'
        return
    }

    $target = $Upstream.TrimEnd('/') + $rawUrl
    try {
        $wr = [System.Net.HttpWebRequest]::Create($target)
        $wr.Proxy = $null
        $wr.Method = 'GET'
        $wr.Timeout = 15000
        $wr.ReadWriteTimeout = 15000
        $wr.AllowAutoRedirect = $false
        # Forward only safe request headers. Authorization is forwarded but never logged.
        # .NET HttpWebRequest restricts several headers; skip them and set the common ones via properties.
        $restricted = @('Host','Connection','Content-Length','Expect','Transfer-Encoding','If-Modified-Since','If-None-Match','Accept','User-Agent','Referer','Date','Range','Content-Type','Keep-Alive','Proxy-Connection')
        foreach ($hk in $req.Headers.AllKeys) {
            if ($restricted -contains $hk) { continue }
            try { $wr.Headers.Set($hk, $req.Headers[$hk]) } catch {}
        }
        try { if ($req.Headers['Accept']) { $wr.Accept = $req.Headers['Accept'] } } catch {}
        try { if ($req.UserAgent) { $wr.UserAgent = $req.UserAgent } } catch {}
        $resp = $null
        try {
            $resp = $wr.GetResponse()
        } catch [System.Net.WebException] {
            if ($_.Exception.Response) { $resp = $_.Exception.Response } else { throw }
        }
        $code = [int]$resp.StatusCode
        $ct = $resp.ContentType
        $ms = New-Object System.IO.MemoryStream
        $rs = $resp.GetResponseStream()
        $rs.CopyTo($ms)
        $body = $ms.ToArray()
        $rs.Close(); $resp.Close()

        $ctx.Response.StatusCode = $code
        if ($ct) { $ctx.Response.ContentType = $ct }
        $ctx.Response.ContentLength64 = $body.Length
        $ctx.Response.OutputStream.Write($body, 0, $body.Length)
        $ctx.Response.OutputStream.Close()
        $ctx.Response.Close()
        Write-GwLog ("FORWARD GET path={0} query={1} ->{2} bytes={3}" -f $pathOnly, $safeQuery, $code, $body.Length)
    } catch {
        Write-GwLog ("ERROR GET path={0} : {1}" -f $pathOnly, $_.Exception.Message)
        Send-Simple $ctx 502 ('Bad Gateway: ' + $_.Exception.Message)
    }
}

function Start-Gateway {
    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add($Listen)
    $listener.Start()
    Write-GwLog ("GATEWAY START listen={0} upstream={1}" -f $Listen, $Upstream)
    while ($listener.IsListening) {
        $ctx = $null
        try {
            $ctx = $listener.GetContext()
            Handle-Context $ctx
        } catch {
            if ($ctx) { try { Send-Simple $ctx 500 'internal' } catch {} }
        }
    }
}

if ($SelfTest) {
    # Launch the REAL gateway process (-Run) so the exact production code path and log are exercised.
    $selfLog = $LogPath
    if (Test-Path -LiteralPath $selfLog) { Remove-Item -LiteralPath $selfLog -Force }
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

    # Fail fast if the listen port is already occupied (do not kill an unknown process).
    $port = ([Uri]$Listen).Port
    $busy = $false
    try { $tc = New-Object Net.Sockets.TcpClient; $iar = $tc.BeginConnect('127.0.0.1', $port, $null, $null); if ($iar.AsyncWaitHandle.WaitOne(400)) { $tc.EndConnect($iar); $busy = $true }; $tc.Close() } catch {}
    if ($busy) { Write-Output "SELFTEST ABORT: port $port already in use"; [Environment]::Exit(2) }

    $argString = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Run -Listen "{1}" -Upstream "{2}" -LogPath "{3}"' -f $PSCommandPath, $Listen, $Upstream, $selfLog
    $p = Start-Process -FilePath $psExe -ArgumentList $argString -PassThru -WindowStyle Hidden
    try {
        $ready = $false
        for ($i = 0; $i -lt 40; $i++) {
            Start-Sleep -Milliseconds 250
            try {
                $tc = New-Object Net.Sockets.TcpClient
                $iar = $tc.BeginConnect('127.0.0.1', $port, $null, $null)
                if ($iar.AsyncWaitHandle.WaitOne(300)) { $tc.EndConnect($iar); $tc.Close(); $ready = $true; break }
                $tc.Close()
            } catch {}
        }
        if (-not $ready) { throw 'gateway did not start listening within 10s' }

        function Send-TestRequest([string]$method, [string]$path, [string]$body) {
            $u = $Listen.TrimEnd('/') + $path
            $w = [Net.HttpWebRequest]::Create($u)
            $w.Proxy = $null
            $w.Method = $method
            $w.Timeout = 8000
            if ($body) {
                $bb = [Text.Encoding]::UTF8.GetBytes($body)
                $w.ContentType = 'application/json'
                $w.ContentLength = $bb.Length
                $s = $w.GetRequestStream(); $s.Write($bb, 0, $bb.Length); $s.Close()
            }
            $code = 0; $txt = ''
            try {
                $r = $w.GetResponse()
                $code = [int]$r.StatusCode
                $ms = New-Object IO.MemoryStream; $r.GetResponseStream().CopyTo($ms)
                $txt = [Text.Encoding]::UTF8.GetString($ms.ToArray()); $r.Close()
            } catch [Net.WebException] {
                if ($_.Exception.Response) {
                    $r = $_.Exception.Response
                    $code = [int]$r.StatusCode
                    $ms = New-Object IO.MemoryStream; $r.GetResponseStream().CopyTo($ms)
                    $txt = [Text.Encoding]::UTF8.GetString($ms.ToArray()); $r.Close()
                } else { $txt = $_.Exception.Message }
            }
            return [pscustomobject]@{ Code = $code; Body = $txt }
        }

        $g = Send-TestRequest 'GET' '/version' $null
        $post = Send-TestRequest 'POST' '/proxies/test-group' '{"name":"x"}'
        $unk = Send-TestRequest 'GET' '/not-a-real-path' $null

        # No token in self-test: upstream 401/403 proves the request reached mihomo and auth is enforced.
        # 200 would mean auth is disabled. 502/0 means the forward path is broken.
        $getForwardOk = ($g.Code -eq 200 -or $g.Code -eq 401 -or $g.Code -eq 403)
        $postRejected = ($post.Code -eq 405)
        $unkOk = ($unk.Code -eq 404)

        Start-Sleep -Milliseconds 400
        $logText = ''
        if (Test-Path -LiteralPath $selfLog) { $logText = Get-Content -LiteralPath $selfLog -Raw }
        $logHasReject = $logText -match 'REJECT method=POST'
        $logHasDeny = $logText -match 'DENY path=/not-a-real-path'
        $logHasForward = $logText -match 'FORWARD GET path=/version'

        "SELFTEST GET /version code=$($g.Code) forwardOk=$getForwardOk (200/401/403 expected; 401=upstream auth required, normal without token)"
        "SELFTEST POST /proxies/test-group code=$($post.Code) rejected=$postRejected (405 expected; must be blocked before upstream)"
        "SELFTEST GET unknown code=$($unk.Code) deny=$unkOk (404 expected)"
        "SELFTEST log REJECT=$logHasReject DENY=$logHasDeny FORWARD=$logHasForward"

        $all = $getForwardOk -and $postRejected -and $unkOk -and $logHasReject -and $logHasDeny -and $logHasForward
        if (-not $all) { [Environment]::Exit(1) } else { [Environment]::Exit(0) }
    }
    finally {
        try { if ($p -and -not $p.HasExited) { $p.Kill(); $p.WaitForExit(3000) | Out-Null } } catch {}
    }
}

if ($Run) { Start-Gateway }

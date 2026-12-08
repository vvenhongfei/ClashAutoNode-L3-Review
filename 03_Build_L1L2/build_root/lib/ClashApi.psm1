# ClashApi.psm1 — Clash Controller REST 客户端（v2）
# 所有调用返回统一结构 @{ Ok; Data; Error = @{ Kind; Message; Status } }
# 通过 -Client 注入地址与 Secret；测试时把 BaseUrl 指向 Mock Controller。
Add-Type -AssemblyName System.Net.Http

function New-ClashApi {
    param([string]$BaseUrl, [string]$Secret = "", [int]$TimeoutSec = 10)
    return [pscustomobject]@{ BaseUrl = $BaseUrl.TrimEnd("/"); Secret = $Secret; TimeoutSec = $TimeoutSec }
}

function New-ApiError {
    param([string]$Kind, [string]$Message, [int]$Status = 0)
    return [pscustomobject]@{ Kind = $Kind; Message = $Message; Status = $Status }
}

function Invoke-ClashApi {
    param([object]$Client, [ValidateSet("GET", "PUT")][string]$Method, [string]$Path,
          $Body = $null, [int]$TimeoutSec = 0, [bool]$AllowRetry = $false)
    $timeout = if ($TimeoutSec -gt 0) { $TimeoutSec } else { $Client.TimeoutSec }
    $uri = $Client.BaseUrl + $Path
    $attempt = 0
    $maxAttempt = if ($AllowRetry -and $Method -eq "GET") { 2 } else { 1 }
    while ($attempt -lt $maxAttempt) {
        $attempt++
        $handler = New-Object System.Net.Http.HttpClientHandler
        # The controller is local (127.0.0.1 / LAN). Never let a system HTTP
        # proxy intercept it: doing so causes fake 401/connection failures.
        $handler.UseProxy = $false
        $httpClient = New-Object System.Net.Http.HttpClient($handler)
        $httpClient.Timeout = [TimeSpan]::FromSeconds($timeout)
        if (-not [string]::IsNullOrWhiteSpace($Client.Secret)) {
            $httpClient.DefaultRequestHeaders.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue("Bearer", $Client.Secret.Trim())
        }
        $request = $null
        $response = $null
        try {
            if ($Method -eq "GET") {
                $request = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, $uri)
            } else {
                $request = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Put, $uri)
                $json = $Body | ConvertTo-Json -Depth 6 -Compress
                $request.Content = New-Object System.Net.Http.StringContent($json, [System.Text.Encoding]::UTF8, "application/json")
            }
            $response = $httpClient.SendAsync($request).GetAwaiter().GetResult()
            $bytes = $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
            $text = [System.Text.Encoding]::UTF8.GetString($bytes)
            $status = [int]$response.StatusCode
            if ($status -eq 401 -or $status -eq 403) {
                return [pscustomobject]@{ Ok = $false; Data = $null; Error = (New-ApiError -Kind "Unauthorized" -Message "HTTP $status" -Status $status) }
            }
            if ($status -ge 500) {
                if ($attempt -lt $maxAttempt) { continue }
                return [pscustomobject]@{ Ok = $false; Data = $null; Error = (New-ApiError -Kind "Http5xx" -Message "HTTP $status" -Status $status) }
            }
            if (-not $response.IsSuccessStatusCode) {
                return [pscustomobject]@{ Ok = $false; Data = $null; Error = (New-ApiError -Kind "Http4xx" -Message "HTTP $status" -Status $status) }
            }
            $data = $null
            if (-not [string]::IsNullOrWhiteSpace($text)) {
                try { $data = $text | ConvertFrom-Json } catch {
                    return [pscustomobject]@{ Ok = $false; Data = $null; Error = (New-ApiError -Kind "BadJson" -Message "响应不是合法 JSON" -Status $status) }
                }
            }
            return [pscustomobject]@{ Ok = $true; Data = $data; Error = $null }
        } catch {
            $msg = $_.Exception.Message
            $kind = "ConnRefused"
            if ($msg -match "timeout|超时") { $kind = "Timeout" }
            if ($attempt -lt $maxAttempt) { continue }
            return [pscustomobject]@{ Ok = $false; Data = $null; Error = (New-ApiError -Kind $kind -Message $msg) }
        } finally {
            if ($null -ne $response) { $response.Dispose() }
            if ($null -ne $request) { $request.Dispose() }
            $httpClient.Dispose()
        }
    }
    return [pscustomobject]@{ Ok = $false; Data = $null; Error = (New-ApiError -Kind "Unknown" -Message "调用失败") }
}

function Test-Controller {
    param([object]$Client)
    return Invoke-ClashApi -Client $Client -Method GET -Path "/version" -TimeoutSec 5 -AllowRetry $true
}

function Get-GroupMap {
    param([object]$Client)
    return Invoke-ClashApi -Client $Client -Method GET -Path "/proxies" -AllowRetry $true
}

function Get-Rules {
    <# 读取当前生效的规则表（/rules）。用于判断"哪个代理组真正承载流量"。 #>
    param([object]$Client)
    return Invoke-ClashApi -Client $Client -Method GET -Path "/rules" -AllowRetry $true
}

function Get-CurrentNode {
    param([object]$Client, [string]$GroupName)
    $encoded = [System.Uri]::EscapeDataString($GroupName)
    $r = Invoke-ClashApi -Client $Client -Method GET -Path "/proxies/$encoded" -AllowRetry $true
    if (-not $r.Ok) { return [pscustomobject]@{ Ok = $false; Node = $null; Error = $r.Error } }
    return [pscustomobject]@{ Ok = $true; Node = [string]$r.Data.now; Error = $null }
}

function Get-ProxyGroup {
    <# 读取代理组元信息。返回 @{ Ok; Type; Now; Error }。Type 是内核给的组类型字符串。 #>
    param([object]$Client, [string]$GroupName)
    $encoded = [System.Uri]::EscapeDataString($GroupName)
    $r = Invoke-ClashApi -Client $Client -Method GET -Path "/proxies/$encoded" -AllowRetry $true
    if (-not $r.Ok) { return [pscustomobject]@{ Ok = $false; Type = $null; Now = $null; Error = $r.Error } }
    $type = ''
    if ($null -ne $r.Data -and $null -ne $r.Data.PSObject.Properties['type']) { $type = [string]$r.Data.type }
    $now = ''
    if ($null -ne $r.Data -and $null -ne $r.Data.PSObject.Properties['now']) { $now = [string]$r.Data.now }
    return [pscustomobject]@{ Ok = $true; Type = $type; Now = $now; Error = $null }
}

function Set-Node {
    <#
        写代理组 + 组类型闸门（契约 §2.4）。
          - 可写：Selector / URLTest。mihomo 的 url-test 组接受 PUT /proxies/{group}
            并立即改 Now（2026-12-02 对 127.0.0.1:9090 实测：PUT 返回 204、Now 立刻变），
            所以"只有 Selector 才能写"是过严的，会让最常见的"自动选择"组彻底无法切换。
            代价：url-test 在下一次 interval 自测时可能重新挑选，届时 Now 会变，我们的
            下一轮对账/决策会重新评估，不会误以为还在目标上。
          - 拒绝：fallback / load-balance / 普通 proxy 名（写成 proxy 名会 400 或静默无效），
            以及类型读不到（无法确认，就不写）。
        -SkipTypeCheck 仅供 Executor（它自己查过类型）与离线测试使用。
    #>
    param([object]$Client, [string]$GroupName, [string]$NodeName, [switch]$SkipTypeCheck)
    if (-not $SkipTypeCheck) {
        $g = Get-ProxyGroup -Client $Client -GroupName $GroupName
        if (-not $g.Ok) {
            return [pscustomobject]@{ Ok = $false; Data = $null; Error = (New-ApiError -Kind "GroupUnreadable" -Message "无法读取代理组类型，拒绝写入") }
        }
        if ($g.Type -notin @('Selector', 'URLTest')) {
            return [pscustomobject]@{ Ok = $false; Data = $null; Error = (New-ApiError -Kind "GroupNotSelector" -Message ("组 " + $GroupName + " 类型为 " + $g.Type + "，不支持手动指定，拒绝写入")) }
        }
    }
    # PUT 不自动重试：避免重复切换。
    $encoded = [System.Uri]::EscapeDataString($GroupName)
    return Invoke-ClashApi -Client $Client -Method PUT -Path "/proxies/$encoded" -Body @{ name = $NodeName } -TimeoutSec 5 -AllowRetry $false
}

function Get-NodeDelay {
    param([object]$Client, [string]$NodeName, [int]$TimeoutMs = 3000, [string]$ProbeUrl = "https://www.gstatic.com/generate_204")
    $encoded = [System.Uri]::EscapeDataString($NodeName)
    $url = [System.Uri]::EscapeDataString($ProbeUrl)
    $r = Invoke-ClashApi -Client $Client -Method GET -Path "/proxies/$encoded/delay?timeout=$TimeoutMs&url=$url" -TimeoutSec 6 -AllowRetry $false
    if (-not $r.Ok) { return [pscustomobject]@{ Ok = $false; DelayMs = $null; Error = $r.Error } }
    if ($null -eq $r.Data.delay) { return [pscustomobject]@{ Ok = $false; DelayMs = $null; Error = (New-ApiError -Kind "BadJson" -Message "缺少 delay 字段") } }
    return [pscustomobject]@{ Ok = $true; DelayMs = [int]$r.Data.delay; Error = $null }
}

function Get-Connections {
    param([object]$Client)
    return Invoke-ClashApi -Client $Client -Method GET -Path "/connections" -TimeoutSec 5 -AllowRetry $false
}

function Get-ConnectionBytes {
    param([object]$Client)
    $r = Get-Connections -Client $Client
    if (-not $r.Ok) { return [pscustomobject]@{ Ok = $false; Bytes = 0; Error = $r.Error } }
    $total = 0L
    foreach ($c in @($r.Data.connections)) { $total += [long]$c.download }
    return [pscustomobject]@{ Ok = $true; Bytes = $total; Error = $null }
}

Export-ModuleMember -Function *

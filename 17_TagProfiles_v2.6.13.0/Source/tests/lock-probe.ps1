#Requires -Version 5.1
<#
    lock-probe.ps1 —— Run-LockTests 的跨进程探针

    背景：Stage B 源码包（47 文件）里缺少这个夹具脚本，导致 L01/L02/L04/L05 四个跨进程
          用例在执行时子进程直接退出、状态文件永不出现，恒判失败（不是断言错，是缺文件）。
          本文件按 Run-LockTests 的调用约定补齐，不改任何生产代码。

    参数与返回：
      -BaseName   锁名（不含 Scope 前缀）
      -Scope      Global / Local
      -HoldSec    拿到锁后保持多少秒（用于"父进程观察子进程持锁"的场景）
      -WaitMs     取锁超时（毫秒）
      -StateFile  结果 JSON 落盘路径：{ Ok, Acquired, Reason, Mode, Degraded, Abandoned }

    退出码：0 = 探针正常完成（无论是否拿到锁）。
#>

param(
    [Parameter(Mandatory)][string]$BaseName,
    [string]$Scope = 'Global',
    [int]$HoldSec = 0,
    [int]$WaitMs = 0,
    [string]$StateFile = ''
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'lib\Lock.psm1') -Force

$lock = $null
$result = [pscustomobject]@{
    Ok = $false; Acquired = $false; Reason = ''; Mode = ''; Degraded = $false; Abandoned = $false; Error = ''
}
try {
    $lock = Enter-NamedLock -BaseName $BaseName -Scope $Scope -TimeoutMs ([Math]::Max(0, $WaitMs))
    $result.Ok = [bool]$lock.Ok
    $result.Acquired = [bool]$lock.Acquired
    $result.Reason = [string]$lock.Reason
    $result.Mode = [string]$lock.Mode
    $result.Degraded = [bool]$lock.Degraded
    $result.Abandoned = [bool]$lock.Abandoned
} catch {
    $result.Error = [string]$_.Exception.Message
}

if (-not [string]::IsNullOrWhiteSpace($StateFile)) {
    $dir = Split-Path -Parent $StateFile
    if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    ($result | ConvertTo-Json -Compress) | Set-Content -LiteralPath $StateFile -Encoding UTF8
}

if ($HoldSec -gt 0 -and $result.Acquired) { Start-Sleep -Seconds $HoldSec }
if ($result.Acquired -and $null -ne $lock) { Exit-NamedLock -Lock $lock | Out-Null }
exit 0

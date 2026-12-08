#Requires -Version 5.1
<#
    Lock.psm1  —  v2.6 命名互斥（跨进程 / 跨登录会话）

    两个用途，两个名字，职责不同，不能合并：
      Global\ClashAutoNode-v2       实例锁：一台电脑只允许一个实例
      Global\ClashAutoNode-write    写锁：代理组写入临界区（由 SwitchExecutor 持有）

    为什么不是 SemaphoreSlim：
      SemaphoreSlim 只在同进程的 runspace 之间有效；Start-Job、独立进程、
      另一个登录会话（远程桌面 / 快速用户切换）都拦不住。命名 Mutex 由内核
      按名字全局唯一，天然跨进程。

    AbandonedMutexException 的语义（容易写错的地方）：
      上一个持有者异常退出时，WaitOne 抛出该异常，但**当前线程已经取得所有权**。
      所以必须按"已获锁 + 需要恢复检查"处理，绝不能当成获取失败去重试。
#>

Set-StrictMode -Version 2.0

function Get-FullLockName {
    param([string]$BaseName, [string]$Scope = 'Global')
    return ($Scope + '\' + $BaseName)
}

function Enter-NamedLock {
    <#
        返回 @{ Ok; Acquired; Mode; Name; Degraded; Abandoned; Mutex; Reason; Error }
        Acquired=$false 表示别的持有者还活着（Reason='ALREADY_HELD'）。
        Degraded=$true 表示 Global 创建失败、已退回 Local（调用方必须把它显示出来，
        不允许静默降级 —— 见 PROJECT_SPEC §12 与契约 §2.3）。
    #>
    param(
        [Parameter(Mandatory)][string]$BaseName,
        [ValidateSet('Global', 'Local')][string]$Scope = 'Global',
        [int]$TimeoutMs = 0
    )

    $mode = $Scope
    $name = Get-FullLockName -BaseName $BaseName -Scope $Scope
    $degraded = $false
    $mutex = $null

    try {
        $created = $false
        $mutex = [System.Threading.Mutex]::new($false, $name, [ref]$created)
    } catch [System.UnauthorizedAccessException] {
        # Global 命名对象在受限环境可能因缺少权限而无法创建/打开
        $degraded = $true
        $mode = 'Local'
        $name = Get-FullLockName -BaseName $BaseName -Scope 'Local'
        try {
            $created = $false
            $mutex = [System.Threading.Mutex]::new($false, $name, [ref]$created)
        } catch {
            return [pscustomobject]@{
                Ok = $false; Acquired = $false; Mode = $mode; Name = $name
                Degraded = $true; Abandoned = $false; Mutex = $null
                Reason = 'CREATE_FAILED'; Error = $_.Exception.Message
            }
        }
    } catch {
        return [pscustomobject]@{
            Ok = $false; Acquired = $false; Mode = $mode; Name = $name
            Degraded = $false; Abandoned = $false; Mutex = $null
            Reason = 'CREATE_FAILED'; Error = $_.Exception.Message
        }
    }

    $abandoned = $false
    $acquired = $false
    try {
        $acquired = $mutex.WaitOne([Math]::Max(0, $TimeoutMs))
    } catch [System.Threading.AbandonedMutexException] {
        # 前一个持有者死了，当前线程已获得所有权
        $abandoned = $true
        $acquired = $true
    } catch {
        try { $mutex.Dispose() } catch {}
        return [pscustomobject]@{
            Ok = $false; Acquired = $false; Mode = $mode; Name = $name
            Degraded = $degraded; Abandoned = $false; Mutex = $null
            Reason = 'WAIT_FAILED'; Error = $_.Exception.Message
        }
    }

    if (-not $acquired) {
        try { $mutex.Dispose() } catch {}
        return [pscustomobject]@{
            Ok = $true; Acquired = $false; Mode = $mode; Name = $name
            Degraded = $degraded; Abandoned = $false; Mutex = $null
            Reason = 'ALREADY_HELD'; Error = ''
        }
    }

    return [pscustomobject]@{
        Ok = $true; Acquired = $true; Mode = $mode; Name = $name
        Degraded = $degraded; Abandoned = $abandoned; Mutex = $mutex
        Reason = $(if ($abandoned) { 'ABANDONED_RECOVERED' } else { '' }); Error = ''
    }
}

function Exit-NamedLock {
    <# 必须在获取锁的同一线程释放。返回 $true 表示释放成功。 #>
    param($Lock)
    if ($null -eq $Lock) { return $false }
    $ok = $false
    try {
        if ($null -ne $Lock.Mutex) { $Lock.Mutex.ReleaseMutex(); $ok = $true }
    } catch {
        $ok = $false
    }
    try { if ($null -ne $Lock.Mutex) { $Lock.Mutex.Dispose() } } catch {}
    return $ok
}

function Add-ArbCounter {
    <#
        v2.6.12（阶段 B）：Arbiter 里的单调计数器，读改写必须在 SyncRoot 上原子完成。
        用途：手动切换请求序号（ManualSwitchSeq）。分开执行 Get-Arb 再 Set-Arb 会丢计数：
        A 读到 7、B 读到 7、各自写 8，两次请求只留下一次。

        不依赖调用方加锁；$Arbiter 为空时返回 0 且不抛异常（与 Get-Arb/Set-Arb 的容错口径一致）。
    #>
    param(
        $Arbiter,
        [string]$Key,
        [long]$Delta = 1
    )
    if ($null -eq $Arbiter -or [string]::IsNullOrWhiteSpace($Key)) { return 0L }
    $sync = $null
    try { $sync = $Arbiter.SyncRoot } catch { $sync = $null }
    if ($null -ne $sync) { [System.Threading.Monitor]::Enter($sync) }
    try {
        $v = 0L
        try { if ($Arbiter.ContainsKey($Key)) { $v = [long]$Arbiter[$Key] } } catch { $v = 0L }
        $v = $v + [long]$Delta
        try { $Arbiter[$Key] = $v } catch { return 0L }
        return $v
    } finally {
        if ($null -ne $sync) { [System.Threading.Monitor]::Exit($sync) }
    }
}

function New-MeasureUnavailableEvent {
    <#
        v2.6.12（D1）：所有权登记不可用时的统一分类事件。
        语义边界（已拍板）：
          - 只跳过本轮自动补测；
          - 不阻断程序启动与非相关功能；
          - 绝不因为"登记失败"就视为授权成功：AllowSwitch 恒为 false。
        返回对象而不是直接 Emit，便于测试断言分类码与策略位，不依赖 UI/事件队列。
    #>
    param([string]$Reason)
    $r = [string]$Reason
    if ([string]::IsNullOrWhiteSpace($r)) { $r = 'unknown' }
    $why = switch ($r) {
        'write_lock_timeout'    { '拿不到写锁（可能被控制器请求占用）' }
        'arb_lock_unavailable'  { '仲裁锁不可用' }
        default                 { '仲裁写入失败（' + $r + '）' }
    }
    return [pscustomobject]@{
        Code        = 'MEASURE_OWNERSHIP_UNAVAILABLE'
        Reason      = $r
        SkipRound   = $true
        AllowSwitch = $false
        Text        = ('[MEASURE_OWNERSHIP_UNAVAILABLE] 所有权登记不可用：' + $why + '；本轮跳过自动补测，程序继续运行，本轮不授权自动切换。')
    }
}
Export-ModuleMember -Function Enter-NamedLock, Exit-NamedLock, Get-FullLockName, Add-ArbCounter, New-MeasureUnavailableEvent

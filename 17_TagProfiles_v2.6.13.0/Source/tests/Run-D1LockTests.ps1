#Requires -Version 5.1
<#
    Run-D1LockTests.ps1 — D1 锁降级与"登记失败不得变成授权"的离线验证

    覆盖任务书 §4.1：
      1) 分类码 MEASURE_OWNERSHIP_UNAVAILABLE 的四类原因；
      2) 降级语义：只跳过本轮，不阻断运行，且 AllowSwitch 恒 false；
      3) 写锁被真占（独立进程持锁）时登记拿不到锁；
      4) 持锁进程退出后下一轮可重新登记（恢复）；
      5) 释放未持有的锁不抛异常；
      6) 多线程竞争下互斥不重叠、不死锁；
      7) 静态证明 New-MeasureOwnership 失败分支只 return ''（不写节点、不抛错）。

    说明：本套件不启动 mihomo，全部为本地锁与源码静态断言，属"自动化测试"，
    不代表实机验证。
    退出码：0 = 无失败；1 = 有失败。
#>

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'lib\Lock.psm1') -Force

$script:Pass = 0
$script:Fail = 0
function Check {
    param([string]$Id, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:Pass++; Write-Output ("PASS | {0} | {1}" -f $Id, $Detail) }
    else { $script:Fail++; Write-Output ("FAIL | {0} | {1}" -f $Id, $Detail) }
}

# ---------------------------------------------------------------- 1) 分类码
$cases = @(
    @{ Reason = 'write_lock_timeout'; Expect = 'write_lock_timeout' },
    @{ Reason = 'arb_lock_unavailable'; Expect = 'arb_lock_unavailable' },
    @{ Reason = 'arb_error: boom'; Expect = 'arb_error: boom' },
    @{ Reason = ''; Expect = 'unknown' }
)
$allOk = $true; $bad = @()
foreach ($c in $cases) {
    $ev = New-MeasureUnavailableEvent -Reason $c.Reason
    $ok = ($ev.Code -eq 'MEASURE_OWNERSHIP_UNAVAILABLE') -and ($ev.Reason -eq $c.Expect) -and
          ($ev.SkipRound -eq $true) -and ($ev.AllowSwitch -eq $false) -and
          ([string]$ev.Text).Contains('MEASURE_OWNERSHIP_UNAVAILABLE')
    if (-not $ok) { $allOk = $false; $bad += ('[' + $c.Reason + ']→code=' + $ev.Code + ',reason=' + $ev.Reason + ',allow=' + $ev.AllowSwitch) }
}
Check 'D1-01 分类码与降级策略位' $allOk ('cases=4 bad=' + ($bad -join '; '))

$evNull = New-MeasureUnavailableEvent -Reason $null
Check 'D1-02 null 原因归为 unknown 且不抛' (($evNull.Reason -eq 'unknown') -and ($evNull.AllowSwitch -eq $false)) ('reason=' + $evNull.Reason)

# ---------------------------------------------------------------- 2) 独立进程真占写锁
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('cad1-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
$holder = Join-Path $tmp 'hold.ps1'
$holdCode = @'
param([string]$LockModule, [string]$BaseName, [int]$HoldMs)
Import-Module $LockModule -Force
$lk = Enter-NamedLock -BaseName $BaseName -Scope Global -TimeoutMs 3000
if (-not $lk.Ok -or -not $lk.Acquired) { Write-Output 'HOLDER_FAIL'; exit 2 }
Write-Output 'HOLDER_OK'
Start-Sleep -Milliseconds $HoldMs
[void](Exit-NamedLock -Lock $lk)
Write-Output 'HOLDER_RELEASED'
'@
[IO.File]::WriteAllText($holder, $holdCode, (New-Object Text.UTF8Encoding($true)))

$lockBase = 'ClashAutoNode-d1test-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
$psi = New-Object Diagnostics.ProcessStartInfo
$psi.FileName = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
$psi.Arguments = ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -LockModule "{1}" -BaseName "{2}" -HoldMs 4000' -f $holder, (Join-Path $root 'lib\Lock.psm1'), $lockBase)
$psi.UseShellExecute = $false
$psi.RedirectStandardOutput = $true
$psi.CreateNoWindow = $true
$proc = [Diagnostics.Process]::Start($psi)
$holderLine = $proc.StandardOutput.ReadLine()
$sw = [Diagnostics.Stopwatch]::StartNew()
$blocked = Enter-NamedLock -BaseName $lockBase -Scope Global -TimeoutMs 700
$sw.Stop()
Check 'D1-03 写锁被占时登记拿不到锁' ($holderLine -eq 'HOLDER_OK' -and $blocked.Ok -and (-not $blocked.Acquired) -and $blocked.Reason -eq 'ALREADY_HELD') `
    ('holder=' + $holderLine + ' reason=' + $blocked.Reason + ' waitMs=' + $sw.ElapsedMilliseconds)
if ($null -ne $blocked.Mutex) { try { $blocked.Mutex.Dispose() } catch {} }

# 不阻塞：等待时间应接近超时而不是无限（700ms 超时，实测应 < 3000ms）
Check 'D1-04 拿不到锁是"快速失败"而非挂死' ($sw.ElapsedMilliseconds -lt 3000) ('waitMs=' + $sw.ElapsedMilliseconds)

# 释放未持有的锁：不抛异常，返回 false
$relOk = $true
try { $r = Exit-NamedLock -Lock $blocked; if ($r -ne $false) { $relOk = $false } } catch { $relOk = $false }
Check 'D1-05 释放未持有的锁安全返回 false' $relOk ''

# ---------------------------------------------------------------- 3) 持锁进程退出后可重新登记
[void]$proc.WaitForExit(12000)
$lk2 = Enter-NamedLock -BaseName $lockBase -Scope Global -TimeoutMs 3000
$reOk = ($lk2.Ok -and $lk2.Acquired)
if ($reOk) { [void](Exit-NamedLock -Lock $lk2) } elseif ($null -ne $lk2.Mutex) { try { $lk2.Mutex.Dispose() } catch {} }
Check 'D1-06 上一轮释放后下一轮可重新登记' $reOk ('acquired=' + $lk2.Acquired + ' reason=' + $lk2.Reason)

# ---------------------------------------------------------------- 4) 8 线程 × 25 次竞争
# 用"持锁区间"判定重叠：每个线程把 [进入, 离开] 时间戳写进并发包，事后排序检查。
# 不用 Interlocked 计数器——PowerShell 里 [ref]$arr[0] 不回写，计数会永远为 0（已踩过）。
$intervals = New-Object 'System.Collections.Concurrent.ConcurrentBag[object]'
$pool = [runspacefactory]::CreateRunspacePool(1, 8)
$pool.Open()
$jobs = @()
for ($t = 0; $t -lt 8; $t++) {
    $ps = [powershell]::Create()
    $ps.RunspacePool = $pool
    [void]$ps.AddScript({
        param($mod, $base, $bag, $loops)
        Import-Module $mod -Force
        for ($i = 0; $i -lt $loops; $i++) {
            $lk = Enter-NamedLock -BaseName $base -Scope Global -TimeoutMs 5000
            if ($lk.Ok -and $lk.Acquired) {
                $s = [DateTime]::UtcNow.Ticks
                Start-Sleep -Milliseconds 1
                $e = [DateTime]::UtcNow.Ticks
                $bag.Add(@($s, $e))
                [void](Exit-NamedLock -Lock $lk)
            } elseif ($null -ne $lk.Mutex) { try { $lk.Mutex.Dispose() } catch {} }
        }
    }).AddArgument((Join-Path $root 'lib\Lock.psm1')).AddArgument($lockBase).AddArgument($intervals).AddArgument(25)
    $jobs += [pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke() }
}
$done = $true; $errs = @()
foreach ($j in $jobs) {
    if (-not $j.Handle.AsyncWaitHandle.WaitOne(60000)) { $done = $false }
    try { $o = $j.PS.EndInvoke($j.Handle); if ($o) { $errs += ($o | Out-String) } } catch { $done = $false; $errs += $_.Exception.Message }
    $j.PS.Dispose()
}
$pool.Close(); $pool.Dispose()
$iv = @($intervals.ToArray()) | Sort-Object { $_[0] }
$overlap = 0; $prevEnd = [long]0
foreach ($x in $iv) { if ([long]$x[0] -lt $prevEnd) { $overlap++ }; if ([long]$x[1] -gt $prevEnd) { $prevEnd = [long]$x[1] } }
Check 'D1-07 200 次跨线程取锁无重叠不死锁' ($done -and $overlap -eq 0 -and $iv.Count -eq 200) `
    ('acquired=' + $iv.Count + '/200 overlap=' + $overlap + ' done=' + $done + $(if ($errs.Count) { ' err=' + ($errs -join '|') } else { '' }))
# ---------------------------------------------------------------- 5) 静态：登记失败不产生写入
# 重要：worker 的函数体以 here-string 形式嵌在主脚本里，宿主 AST 里没有这些函数（实测 0 命中）。
# 所以必须从原文按"函数块"截取，再对截取结果做断言。
$main = Join-Path $root 'ClashSpeedTest-v2.ps1'
$srcMain = [IO.File]::ReadAllText($main, [Text.Encoding]::UTF8)
$m = [regex]::Match($srcMain, "(?ms)^function New-MeasureOwnership.*?(?=^function )")
$fnText = if ($m.Success) { $m.Value } else { '' }
$hasWrite = ($fnText -match 'Set-Node') -or ($fnText -match 'Invoke-SwitchStep') -or ($fnText -match 'Invoke-WebRequest')
$returnsEmpty = ([regex]::Matches($fnText, "return\s+''")).Count -ge 2
$emitsCode = ([regex]::Matches($fnText, 'New-MeasureUnavailableEvent')).Count -ge 2
$noThrow = -not ($fnText -match '\bthrow\b')
Check 'D1-08 登记失败分支只返回空 token（无写入）' (($fnText.Length -gt 0) -and $returnsEmpty -and (-not $hasWrite)) `
    ('fnLen=' + $fnText.Length + ' returnsEmpty=' + $returnsEmpty + ' hasWrite=' + $hasWrite)
Check 'D1-09 两个失败分支都发分类事件且不抛错' ($emitsCode -and $noThrow) ('emits=' + $emitsCode + ' noThrow=' + $noThrow)
$srcAll = [IO.File]::ReadAllText($main, [Text.Encoding]::UTF8) + [IO.File]::ReadAllText((Join-Path $root 'lib\Lock.psm1'), [Text.Encoding]::UTF8)
Check 'D1-10 分类码在源码中可检索' ($srcAll.Contains('MEASURE_OWNERSHIP_UNAVAILABLE') -and $srcAll.Contains('Code = $ev.Code')) ''

Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
Write-Output ''
Write-Output ("SUMMARY: {0} PASS, {1} FAIL, 0 SKIP" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 } else { exit 0 }

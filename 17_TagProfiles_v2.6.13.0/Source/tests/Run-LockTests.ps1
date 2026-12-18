#Requires -Version 5.1
<#
    Run-LockTests.ps1  —  P1.5 命名互斥（L01–L05）

    跨进程互斥只能靠子进程验证：同线程重复 WaitOne 是可重入的，测不出问题。
#>

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'lib\Lock.psm1') -Force

$script:Pass = 0; $script:Fail = 0; $script:Failed = @()
function Check {
    param([string]$Id, [string]$Name, [scriptblock]$Body)
    try {
        $r = & $Body
        if ($r -eq $true) { $script:Pass++; Write-Host ("  PASS  {0}  {1}" -f $Id, $Name) -ForegroundColor Green }
        else { $script:Fail++; $script:Failed += "$Id $Name"; Write-Host ("  FAIL  {0}  {1}" -f $Id, $Name) -ForegroundColor Red }
    } catch {
        $script:Fail++; $script:Failed += "$Id $Name [$($_.Exception.Message)]"
        Write-Host ("  FAIL  {0}  {1}  [{2}]" -f $Id, $Name, $_.Exception.Message) -ForegroundColor Red
    }
}

$probe = Join-Path $PSScriptRoot 'lock-probe.ps1'
$tag = 'ClashAutoNode-p15-' + [guid]::NewGuid().ToString('N').Substring(0, 8)

function Start-Probe {
    param([string]$BaseName, [string]$Scope = 'Global', [int]$HoldSec = 0, [int]$WaitMs = 0, [string]$StateFile)
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $probe,
           '-BaseName', $BaseName, '-Scope', $Scope, '-HoldSec', $HoldSec, '-WaitMs', $WaitMs)
    if ($StateFile) { $a += @('-StateFile', $StateFile) }
    return Start-Process -FilePath 'powershell.exe' -ArgumentList $a -PassThru -WindowStyle Hidden
}

function Wait-State {
    param([string]$Path, [int]$TimeoutMs = 15000)
    $deadline = (Get-Date).AddMilliseconds($TimeoutMs)
    while ((Get-Date) -lt $deadline) {
        if (Test-Path -LiteralPath $Path) {
            Start-Sleep -Milliseconds 120
            try { return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json) } catch { }
        }
        Start-Sleep -Milliseconds 150
    }
    return $null
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('catlock-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null

Write-Host ''
Write-Output 'L. 命名互斥（跨进程）'

try {
    Check 'L01' '父进程持有实例锁时，子进程取不到' {
        $name = $tag + '-inst'
        $lock = Enter-NamedLock -BaseName $name -Scope 'Global'
        try {
            if (-not $lock.Acquired) { return $false }
            $sf = Join-Path $tmp 'l01.json'
            $p = Start-Probe -BaseName $name -StateFile $sf
            $st = Wait-State -Path $sf
            try { if (-not $p.HasExited) { $p.Kill() } } catch {}
            if ($null -eq $st) { return $false }
            return (($st.Acquired -eq $false) -and ($st.Reason -eq 'ALREADY_HELD'))
        } finally { Exit-NamedLock -Lock $lock | Out-Null }
    }

    Check 'L02' '父进程释放后，子进程可以取得' {
        $name = $tag + '-free'
        $lock = Enter-NamedLock -BaseName $name -Scope 'Global'
        if (-not $lock.Acquired) { return $false }
        Exit-NamedLock -Lock $lock | Out-Null
        $sf = Join-Path $tmp 'l02.json'
        $p = Start-Probe -BaseName $name -StateFile $sf
        $st = Wait-State -Path $sf
        try { if (-not $p.HasExited) { $p.Kill() } } catch {}
        if ($null -eq $st) { return $false }
        return ($st.Acquired -eq $true)
    }

    Check 'L03' '正常环境使用 Global，未降级' {
        $name = $tag + '-mode'
        $lock = Enter-NamedLock -BaseName $name -Scope 'Global'
        try {
            if (-not $lock.Acquired) { return $false }
            if ($lock.Mode -ne 'Global') { return $false }
            if ($lock.Degraded -ne $false) { return $false }
            return ($lock.Name -eq ('Global\' + $name))
        } finally { Exit-NamedLock -Lock $lock | Out-Null }
    }

    Check 'L04' '持有者被强杀后，Abandoned 视为已获得所有权' {
        $name = $tag + '-aband'
        # 关键：父进程必须先把句柄打开，否则子进程死亡时命名对象无人引用、被内核销毁，
        # 父进程拿到的是全新对象，永远看不到 abandoned 状态。
        $holder = $null
        $created = $false
        try { $holder = [System.Threading.Mutex]::new($false, ('Global\' + $name), [ref]$created) } catch { return $false }
        if ($null -eq $holder) { return $false }
        try {
            $sf = Join-Path $tmp 'l04.json'
            $p = Start-Probe -BaseName $name -HoldSec 30 -StateFile $sf
            $st = Wait-State -Path $sf
            if ($null -eq $st -or $st.Acquired -ne $true) { try { $p.Kill() } catch {}; return $false }
            try { $p.Kill(); $p.WaitForExit(5000) | Out-Null } catch {}
            Start-Sleep -Milliseconds 400
            $lock = Enter-NamedLock -BaseName $name -Scope 'Global' -TimeoutMs 3000
            try {
                if (-not $lock.Acquired) { return $false }
                if ($lock.Abandoned -ne $true) { return $false }
                return ($lock.Reason -eq 'ABANDONED_RECOVERED')
            } finally { Exit-NamedLock -Lock $lock | Out-Null }
        } finally {
            try { $holder.Dispose() } catch {}
        }
    }

    Check 'L05' '实例锁与写锁互不干扰' {
        $inst = $tag + '-i2'
        $wr = $tag + '-w2'
        $lock = Enter-NamedLock -BaseName $inst -Scope 'Global'
        try {
            if (-not $lock.Acquired) { return $false }
            $sf = Join-Path $tmp 'l05.json'
            $p = Start-Probe -BaseName $wr -StateFile $sf
            $st = Wait-State -Path $sf
            try { if (-not $p.HasExited) { $p.Kill() } } catch {}
            if ($null -eq $st) { return $false }
            return ($st.Acquired -eq $true)
        } finally { Exit-NamedLock -Lock $lock | Out-Null }
    }
}
finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host ("锁测试：{0} PASS / {1} FAIL" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) {
    $script:Failed | ForEach-Object { Write-Host ("  - " + $_) -ForegroundColor Red }
    exit 1
}
exit 0

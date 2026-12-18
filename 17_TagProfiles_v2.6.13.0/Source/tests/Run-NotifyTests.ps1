#Requires -Version 5.1
<#
v2.4 新增能力的离线测试：提醒策略 / 伪节点过滤 / 配置兼容。
不联网、不启动 UI、不接触任何 Clash 实例。
#>
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'lib\Core.psm1') -Force
Import-Module (Join-Path $root 'lib\Config.psm1') -Force

$pass = 0
$fail = 0
function Check {
    param([string]$Name, [bool]$Ok, [string]$Detail = '')
    if ($Ok) { $script:pass++; Write-Output ('PASS | ' + $Name + ' | ' + $Detail) }
    else { $script:fail++; Write-Output ('FAIL | ' + $Name + ' | ' + $Detail) }
}

# ---------- N1 总开关 ----------
$n = [pscustomobject]@{ Enabled = $false; SwitchBalloon = $true; AlertBalloon = $true; SuppressWhenActive = $true; MuteUntil = '' }
$a1 = Test-NotifyAllowed -Kind 'switch' -Notify $n -WindowActive $false
$a2 = Test-NotifyAllowed -Kind 'alert' -Notify $n -WindowActive $false
Check 'N01 总开关关闭=全部静默' ((-not $a1.Allowed) -and (-not $a2.Allowed) -and $a1.Reason -eq 'notify_disabled') ("switch=" + $a1.Reason + ", alert=" + $a2.Reason)

# ---------- N2 临时静默 ----------
$n.Enabled = $true
$n.MuteUntil = (Get-Date).AddMinutes(30).ToString('o')
$a3 = Test-NotifyAllowed -Kind 'switch' -Notify $n -WindowActive $false
$a4 = Test-NotifyAllowed -Kind 'alert' -Notify $n -WindowActive $false
$n.MuteUntil = (Get-Date).AddMinutes(-1).ToString('o')
$a5 = Test-NotifyAllowed -Kind 'switch' -Notify $n -WindowActive $false
Check 'N02 静默期内拦截/到期恢复' ((-not $a3.Allowed) -and (-not $a4.Allowed) -and $a3.Reason -eq 'muted' -and $a5.Allowed) ("muted=" + $a3.Reason + ", expired=" + $a5.Reason)
$n.MuteUntil = 'not-a-date'
$a6 = Test-NotifyAllowed -Kind 'switch' -Notify $n -WindowActive $false
Check 'N03 非法静默时间不炸且不拦截' ($a6.Allowed) ("reason=" + $a6.Reason)

# ---------- N4 前台抑制 ----------
$n.MuteUntil = ''
$a7 = Test-NotifyAllowed -Kind 'switch' -Notify $n -WindowActive $true
$a8 = Test-NotifyAllowed -Kind 'switch' -Notify $n -WindowActive $false
Check 'N04 前台不打扰/后台提醒' ((-not $a7.Allowed) -and $a7.Reason -eq 'window_active' -and $a8.Allowed) ("active=" + $a7.Reason + ", idle=" + $a8.Reason)

# ---------- N5 分类开关 ----------
$n.SwitchBalloon = $false
$a9 = Test-NotifyAllowed -Kind 'switch' -Notify $n -WindowActive $false
$a10 = Test-NotifyAllowed -Kind 'alert' -Notify $n -WindowActive $false
Check 'N05 关切换提醒但保留告警' ((-not $a9.Allowed) -and $a9.Reason -eq 'switch_balloon_off' -and $a10.Allowed) ("switch=" + $a9.Reason + ", alert=" + $a10.Reason)

# ---------- N6 伪节点过滤 ----------
$cases = @(
    @{ N = '剩余流量：871.2 GB'; Want = $false },
    @{ N = '套餐到期：长期有效'; Want = $false },
    @{ N = '官网：example.com'; Want = $false },
    @{ N = 'DIRECT'; Want = $false },
    @{ N = '🇭🇰 香港•移联01'; Want = $true },
    @{ N = '🇯🇵 日本东京 IEPL-02'; Want = $true },
    @{ N = ' https://t.me/xxx'; Want = $false }
)
$bad = @()
foreach ($c in $cases) {
    $r = Test-NodeNameUsable -Name $c.N
    if ($r.Usable -ne $c.Want) { $bad += ($c.N + '=>' + $r.Usable) }
}
Check 'N06 伪节点/真实节点判定' ($bad.Count -eq 0) ("cases=" + $cases.Count + "; wrong=" + ($bad -join ','))

# ---------- N7 配置默认与兼容 ----------
$cfg = New-ConfigV2
$okDefault = ($null -ne $cfg.Notify) -and ($cfg.Notify.Enabled -eq $true) -and ($cfg.Notify.SuppressWhenActive -eq $true) -and ($cfg.Ui.CloseAction -eq 'ask')
Check 'N07 新配置含 Notify/Ui 默认值' $okDefault ("enabled=" + $cfg.Notify.Enabled + ", close=" + $cfg.Ui.CloseAction)

# 模拟 v2.3 旧配置（无 Notify / Ui / ExcludeNamePattern）
$legacy = New-ConfigV2
$legacy.PSObject.Properties.Remove('Notify')
$legacy.PSObject.Properties.Remove('Ui')
$legacy.Test.PSObject.Properties.Remove('ExcludeNamePattern')
Update-ConfigClamp -Config $legacy   # 原地补齐，无返回值
$okLegacy = ($null -ne $legacy.Notify) -and ($legacy.Notify.Enabled -eq $true) -and ($legacy.Ui.CloseAction -eq 'ask') -and
            (-not [string]::IsNullOrWhiteSpace([string]$legacy.Test.ExcludeNamePattern))
Check 'N08 旧配置自动补齐（升级不炸）' $okLegacy ("notify=" + ($null -ne $legacy.Notify) + ", pattern=" + ([string]$legacy.Test.ExcludeNamePattern).Length + " chars")

$legacy.Ui.CloseAction = 'never-ask-again'
Update-ConfigClamp -Config $legacy
Check 'N09 非法关闭策略回退 ask' ($legacy.Ui.CloseAction -eq 'ask') ("close=" + $legacy.Ui.CloseAction)

# ---------- 汇总 ----------
Write-Output ('SUMMARY: ' + $script:pass + ' PASS, ' + $script:fail + ' FAIL')
if ($script:fail -gt 0) { exit 1 }
exit 0

# Config.psm1 - v2 config load/migration/atomic save (PowerShell 5.1)
# SECURITY: never print or log Secret values. Secret is DPAPI-encrypted at rest.
# Migration backs up the old config file before any change.

$ErrorActionPreference = "Stop"

function Initialize-V2Paths {
    param([string]$Root, [string]$DataMode = 'portable', [string]$AppName = 'ClashAutoNode')
    if ([string]::IsNullOrWhiteSpace($Root)) { $Root = Split-Path -Parent $PSScriptRoot }

    # DataMode 'user': state lives in %LOCALAPPDATA%\ClashAutoNode so the exe can be
    # installed read-only (Program Files) and uninstalling leaves nothing behind.
    # 'portable' keeps everything next to the exe (tests and USB use).
    $dataRoot = $Root
    # Explicit override wins: lets QA run a fully isolated profile and lets a user
    # keep the profile on a USB stick without touching %LOCALAPPDATA%.
    $override = [Environment]::GetEnvironmentVariable('CLASHAUTONODE_DATA')
    if (-not [string]::IsNullOrWhiteSpace($override)) {
        try {
            if (-not (Test-Path -LiteralPath $override)) { New-Item -ItemType Directory -Path $override -Force | Out-Null }
            [System.IO.File]::WriteAllText((Join-Path $override ('.write-probe-' + $PID)), 'ok')
            Remove-Item -LiteralPath (Join-Path $override ('.write-probe-' + $PID)) -Force -ErrorAction SilentlyContinue
            $dataRoot = $override
        } catch { $dataRoot = $Root }
    } elseif ($DataMode -eq 'user') {
        try {
            $base = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
            if (-not [string]::IsNullOrWhiteSpace($base)) {
                $candidate = Join-Path $base $AppName
                if (-not (Test-Path -LiteralPath $candidate)) { New-Item -ItemType Directory -Path $candidate -Force | Out-Null }
                $probe = Join-Path $candidate ('.write-probe-' + $PID)
                [System.IO.File]::WriteAllText($probe, 'ok')
                Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
                $dataRoot = $candidate
            }
        } catch { $dataRoot = $Root }
    }

    $paths = [pscustomobject]@{
        Root       = $Root
        DataRoot   = $dataRoot
        Portable   = ($dataRoot -eq $Root)
        ConfigPath = Join-Path $dataRoot "config.v2.json"
        StatePath  = Join-Path $dataRoot "state.json"
        TagsPath   = Join-Path $dataRoot "tags.json"
        HistoryCsv = Join-Path $dataRoot "history.csv"
        GuardLog   = Join-Path $dataRoot "guard.log"
        CrashLog   = Join-Path $dataRoot "crash.log"
        BackupDir  = Join-Path $dataRoot "backup"
    }

    # One-time migration: copy (never move) legacy portable data into the user dir
    # on first run, so an upgrade never loses the existing profile.
    if ($dataRoot -ne $Root) {
        foreach ($name in @('config.v2.json', 'state.json', 'tags.json', 'history.csv', 'guard.log')) {
            try {
                $src = Join-Path $Root $name
                $dst = Join-Path $dataRoot $name
                if ((Test-Path -LiteralPath $src) -and -not (Test-Path -LiteralPath $dst)) {
                    Copy-Item -LiteralPath $src -Destination $dst -Force
                }
            } catch {}
        }
    }
    return $paths
}

function New-Backup {
    param([string]$Path, [string]$BackupDir)
    if (-not (Test-Path -LiteralPath $Path)) { return [pscustomobject]@{ Ok = $true; Skipped = $true; Path = "" } }
    if (-not (Test-Path -LiteralPath $BackupDir)) { New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null }
    $name = Split-Path -Leaf $Path
    $stamp = (Get-Date).ToString("yyyyMMdd-HHmmss")
    $dest = Join-Path $BackupDir ($name + "." + $stamp + ".bak")
    try {
        Copy-Item -LiteralPath $Path -Destination $dest -Force
        return [pscustomobject]@{ Ok = $true; Skipped = $false; Path = $dest }
    } catch {
        return [pscustomobject]@{ Ok = $false; Skipped = $false; Path = ""; Error = $_.Exception.Message }
    }
}

function Get-PlainSecret {
    param([object]$Config)
    if ($null -eq $Config) { return "" }
    $s = [string]$Config.Secret
    if ([string]::IsNullOrWhiteSpace($s)) { return "" }
    if ($s.StartsWith("dpapi:")) {
        $prot = $s.Substring(6)
        $r = Unprotect-Secret -Protected $prot
        if ($r.Ok) { return $r.Value }
        return ""
    }
    return $s
}

function Import-ConfigV2 {
    param([string]$Path, [string]$LegacyPath = "")
    $core = Join-Path $PSScriptRoot "Core.psm1"
    Import-Module $core -ErrorAction Stop -WarningAction SilentlyContinue
    $defaults = New-ConfigV2
    $cfg = $null

    # 1) Try v2 config (atomic-safe read)
    if (Test-Path -LiteralPath $Path) {
        for ($i = 0; $i -lt 5; $i++) {
            try { $cfg = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json; break } catch { Start-Sleep -Milliseconds 15 }
        }
    }

    # 2) Fall back to legacy config.json migration
    if ($null -eq $cfg) {
        $legacy = $LegacyPath
        if ([string]::IsNullOrWhiteSpace($legacy)) { $legacy = Join-Path (Split-Path -Parent $Path) "config.json" }
        if (Test-Path -LiteralPath $legacy) {
            $old = $null
            for ($i = 0; $i -lt 5; $i++) {
                try { $old = Get-Content -LiteralPath $legacy -Raw -Encoding UTF8 | ConvertFrom-Json; break } catch { Start-Sleep -Milliseconds 15 }
            }
            if ($null -ne $old) {
                $cfg = $defaults
                if ($null -ne $old.Controller) { $cfg.Controller = [string]$old.Controller }
                if ($null -ne $old.Proxy) { $cfg.Proxy = [string]$old.Proxy }
                if ($null -ne $old.SaveConfig) { $cfg.SaveConfig = [bool]$old.SaveConfig }
                if ($cfg.SaveConfig -and $null -ne $old.Secret) {
                    $prot = Protect-Secret -Plain ([string]$old.Secret)
                    if ($prot.Ok) { $cfg.Secret = "dpapi:" + $prot.Value }
                }
                # Manual speed settings -> Test section
                if ($null -ne $old.Duration) {
                    $d = 0
                    if ([int]::TryParse([string]$old.Duration, [ref]$d)) { $cfg.Test.Duration = $d }
                }
                if ($null -ne $old.Streams) {
                    $s = 0
                    if ([int]::TryParse([string]$old.Streams, [ref]$s)) { $cfg.Test.Streams = $s }
                }
                # Legacy DelayLimit -> Delay.HardLimitMs
                if ($null -ne $old.DelayLimit) {
                    $dl = 0
                    if ([int]::TryParse([string]$old.DelayLimit, [ref]$dl)) { $cfg.Guard.Delay.HardLimitMs = $dl }
                }
            }
        }
    }

    if ($null -eq $cfg) { $cfg = $defaults }

    # 3) Normalize: fill any missing fields from defaults (never overwrite existing)
    Merge-Defaults -Target $cfg -Defaults $defaults
    Update-ConfigClamp -Config $cfg
    # DPAPI is an at-rest format only. Callers must receive the plain in-memory
    # value, never the literal "dpapi:..." payload (which is not the API key).
    if ([bool]$cfg.SaveConfig) { $cfg.Secret = [string](Get-PlainSecret -Config $cfg) }
    else { $cfg.Secret = "" }
    return $cfg
}

function Merge-Defaults {
    param([object]$Target, [object]$Defaults)
    foreach ($p in $Defaults.PSObject.Properties) {
        $name = $p.Name
        $dv = $p.Value
        $tv = $null
        if ($null -ne $Target.PSObject.Properties[$name]) { $tv = $Target.PSObject.Properties[$name].Value }
        if ($null -eq $tv) {
            $Target | Add-Member -NotePropertyName $name -NotePropertyValue $dv -Force
        } elseif ($dv -is [pscustomobject] -and $tv -is [pscustomobject]) {
            Merge-Defaults -Target $tv -Defaults $dv
        }
    }
}

function Clamp-Int {
    param($Value, [int]$Min, [int]$Max, [int]$Fallback)
    $n = $Fallback
    if ($null -ne $Value) { [void][int]::TryParse([string]$Value, [ref]$n) }
    if ($n -lt $Min) { $n = $Min }
    if ($n -gt $Max) { $n = $Max }
    return $n
}

function Clamp-Double {
    param($Value, [double]$Min, [double]$Max, [double]$Fallback)
    $n = $Fallback
    if ($null -ne $Value) { [void][double]::TryParse([string]$Value, [ref]$n) }
    if ($n -lt $Min) { $n = $Min }
    if ($n -gt $Max) { $n = $Max }
    return $n
}

function Update-ConfigClamp {
    param([object]$Config)
    $g = $Config.Guard
    $g.Delay.HardLimitMs = Clamp-Int $g.Delay.HardLimitMs 100 5000 600
    $g.Delay.WarnFromMs = Clamp-Int $g.Delay.WarnFromMs 50 5000 300
    $g.Delay.WarnDwellSec = Clamp-Int $g.Delay.WarnDwellSec 30 7200 300
    $g.Delay.WarnSamples = Clamp-Int $g.Delay.WarnSamples 2 100 5
    $g.Speed.MinMbps = Clamp-Double $g.Speed.MinMbps 0.5 1000 8.0
    $g.Speed.MinRatioOfBaseline = Clamp-Double $g.Speed.MinRatioOfBaseline 0.05 1.0 0.4
    $g.Speed.ConsecutiveLow = Clamp-Int $g.Speed.ConsecutiveLow 1 20 2
    $g.Failure.ConsecutiveFailures = Clamp-Int $g.Failure.ConsecutiveFailures 1 20 3
    $g.Failure.MaxDownloadErrors = Clamp-Int $g.Failure.MaxDownloadErrors 1 10 2
    $g.Trigger.L0IntervalSec = Clamp-Int $g.Trigger.L0IntervalSec 5 3600 30
    $g.Trigger.MaxCandidates = Clamp-Int $g.Trigger.MaxCandidates 1 20 3
    $g.Budget.DailyMB = Clamp-Int $g.Budget.DailyMB 1 100000 100
    $g.Budget.PerRunMB = Clamp-Int $g.Budget.PerRunMB 1 10000 20
    $g.Budget.L1MaxMB = Clamp-Int $g.Budget.L1MaxMB 1 1000 1
    $g.Budget.L2MaxMB = Clamp-Int $g.Budget.L2MaxMB 1 1000 10
    $g.Budget.L3MaxMB = Clamp-Int $g.Budget.L3MaxMB 1 1000 30
    $g.Switch.CooldownMin = Clamp-Int $g.Switch.CooldownMin 0 1440 10
    $g.Switch.MaxPer30Min = Clamp-Int $g.Switch.MaxPer30Min 1 100 2
    $g.Switch.BlacklistMin = Clamp-Int $g.Switch.BlacklistMin 1 1440 30
    $g.Switch.ManualOverridePauseMin = Clamp-Int $g.Switch.ManualOverridePauseMin 1 1440 10
    $g.Switch.VerifyDelaySec = Clamp-Int $g.Switch.VerifyDelaySec 0 600 2
    $g.Idle.WindowSec = Clamp-Int $g.Idle.WindowSec 1 300 10
    $g.Idle.MaxDownKBps = Clamp-Double $g.Idle.MaxDownKBps 0 1000000 50
    $g.Idle.ResumeKBps = Clamp-Double $g.Idle.ResumeKBps 0 1000000 200
    if ($null -ne $g.PSObject.Properties['AutoSwitch'] -and $null -ne $g.AutoSwitch) {
        $g.AutoSwitch.IntervalMin = Clamp-Int $g.AutoSwitch.IntervalMin 1 240 10
        $g.AutoSwitch.DelayThresholdMs = Clamp-Int $g.AutoSwitch.DelayThresholdMs 100 5000 800
        $g.AutoSwitch.BandwidthSec = Clamp-Int $g.AutoSwitch.BandwidthSec 1 30 6
        $g.AutoSwitch.ImproveMbps = Clamp-Double $g.AutoSwitch.ImproveMbps 0.1 6.0 2.0
        $g.AutoSwitch.MaxNodes = Clamp-Int $g.AutoSwitch.MaxNodes 1 50 5
        $g.AutoSwitch.Streams = Clamp-Int $g.AutoSwitch.Streams 1 16 2
        $g.AutoSwitch.PerNodeCapMB = Clamp-Int $g.AutoSwitch.PerNodeCapMB 1 1000 50
        $g.AutoSwitch.MinMbpsQualify = Clamp-Double $g.AutoSwitch.MinMbpsQualify 0.1 1000 20.0
        $g.AutoSwitch.MidLowMbps = Clamp-Double $g.AutoSwitch.MidLowMbps 0.1 1000 3.0
        $g.AutoSwitch.MidHighMbps = Clamp-Double $g.AutoSwitch.MidHighMbps 0.1 1000 10.0
        $g.AutoSwitch.MidStallMin = Clamp-Int $g.AutoSwitch.MidStallMin 1 720 20
        $g.AutoSwitch.ConsecutiveFailRounds = Clamp-Int $g.AutoSwitch.ConsecutiveFailRounds 1 20 3
        $g.AutoSwitch.FullRetestCycles = Clamp-Int $g.AutoSwitch.FullRetestCycles 1 100 6
        $g.AutoSwitch.StallEnabled = [bool]$g.AutoSwitch.StallEnabled
        $g.AutoSwitch.FailEnabled = [bool]$g.AutoSwitch.FailEnabled
        $g.AutoSwitch.FullRetestEnabled = [bool]$g.AutoSwitch.FullRetestEnabled
        $g.AutoSwitch.LatStallEnabled = [bool]$g.AutoSwitch.LatStallEnabled
        $g.AutoSwitch.LatStallMs = Clamp-Int $g.AutoSwitch.LatStallMs 100 5000 500
        $g.AutoSwitch.LatStallSec = Clamp-Int $g.AutoSwitch.LatStallSec 5 600 30
        $g.AutoSwitch.AdaptiveInterval = [bool]$g.AutoSwitch.AdaptiveInterval
        $g.AutoSwitch.FullRetestHours = Clamp-Int $g.AutoSwitch.FullRetestHours 1 168 24
        $g.AutoSwitch.MinUsableMbps = Clamp-Double $g.AutoSwitch.MinUsableMbps 0.1 1000 2.0
        $g.AutoSwitch.SwitchTolerance = Clamp-Double $g.AutoSwitch.SwitchTolerance 0.0 1.0 0.1
        $g.AutoSwitch.SwitchCooldownMin = Clamp-Int $g.AutoSwitch.SwitchCooldownMin 0 1440 15
        $g.AutoSwitch.LatencyDegradeFactor = Clamp-Double $g.AutoSwitch.LatencyDegradeFactor 1.1 5.0 1.5
        $g.AutoSwitch.ThroughputFloorMbps = Clamp-Double $g.AutoSwitch.ThroughputFloorMbps 0.01 100 0.5
        # v2.6.11：把"拉不动判定"和"切后验收"拆成两个键。旧键 ThroughputFloorMbps 只作缺省回退：
        # 新键缺省时按旧键回填（升级不改变行为），以后新键优先。
        if ($null -eq $g.AutoSwitch.PSObject.Properties['SlowThroughputFloorMbps']) {
            Add-Member -InputObject $g.AutoSwitch -NotePropertyName SlowThroughputFloorMbps -NotePropertyValue ([double]$g.AutoSwitch.ThroughputFloorMbps) -Force
        }
        if ($null -eq $g.AutoSwitch.PSObject.Properties['PostSwitchAcceptanceFloorMbps']) {
            Add-Member -InputObject $g.AutoSwitch -NotePropertyName PostSwitchAcceptanceFloorMbps -NotePropertyValue ([double]$g.AutoSwitch.ThroughputFloorMbps) -Force
        }
        $g.AutoSwitch.SlowThroughputFloorMbps = Clamp-Double $g.AutoSwitch.SlowThroughputFloorMbps 0.01 100 ([double]$g.AutoSwitch.ThroughputFloorMbps)
        $g.AutoSwitch.PostSwitchAcceptanceFloorMbps = Clamp-Double $g.AutoSwitch.PostSwitchAcceptanceFloorMbps 0.01 100 ([double]$g.AutoSwitch.ThroughputFloorMbps)
        $g.AutoSwitch.ThroughputHoldSec = Clamp-Int $g.AutoSwitch.ThroughputHoldSec 5 600 60
        # v2.6.12（阶段 A）：滚动测速。每 RollingRetestHours 小时测 RollingRetestNodes 个节点
        # （1 陈旧 + 1 探索），让 6 小时速度证据窗不依赖 168 小时的全量回测。旧配置缺键按默认值补。
        if ($null -eq $g.AutoSwitch.PSObject.Properties['RollingRetestHours']) {
            Add-Member -InputObject $g.AutoSwitch -NotePropertyName RollingRetestHours -NotePropertyValue 6.0 -Force
        }
        if ($null -eq $g.AutoSwitch.PSObject.Properties['RollingRetestNodes']) {
            Add-Member -InputObject $g.AutoSwitch -NotePropertyName RollingRetestNodes -NotePropertyValue 2 -Force
        }
        # 上限锁死 6 小时 = 速度证据有效期。这不是随手拍的：刷新节拍一旦超过证据有效期，
        # 证据必然出现空窗（v2.6.11 的 P0-2 就是这么来的），所以从配置层就不允许越界。
        $g.AutoSwitch.RollingRetestHours = Clamp-Double $g.AutoSwitch.RollingRetestHours 1 6 6.0
        $g.AutoSwitch.RollingRetestNodes = Clamp-Int $g.AutoSwitch.RollingRetestNodes 1 5 2
        $g.AutoSwitch.SpeedFloorMbps = Clamp-Double $g.AutoSwitch.SpeedFloorMbps 0.1 100 4.0
        $g.AutoSwitch.SpeedCeilingMbps = Clamp-Double $g.AutoSwitch.SpeedCeilingMbps 1.0 1000 50.0
        $g.AutoSwitch.ManualOverridePauseMin = Clamp-Int $g.AutoSwitch.ManualOverridePauseMin 0 120 10
        # v2.6.13（需求3）：连续 N 次切后验收不达标 → 自动触发全量回测（等价手动「一键测切」）。
        # 旧配置缺键按默认 2 补；1..10 之间可调。
        if ($null -eq $g.AutoSwitch.PSObject.Properties['BadStreakRetest']) {
            Add-Member -InputObject $g.AutoSwitch -NotePropertyName BadStreakRetest -NotePropertyValue 2 -Force
        }
        $g.AutoSwitch.BadStreakRetest = Clamp-Int $g.AutoSwitch.BadStreakRetest 1 10 2
    }
    $Config.Test.Duration = Clamp-Int $Config.Test.Duration 1 120 4
    $Config.Test.Streams = Clamp-Int $Config.Test.Streams 1 32 2
    if ($null -eq $Config.Test.PSObject.Properties['ExcludeNamePattern']) {
        Add-Member -InputObject $Config.Test -NotePropertyName ExcludeNamePattern -Force `
            -NotePropertyValue ((New-ConfigV2).Test.ExcludeNamePattern)
    } elseif ([string]::IsNullOrWhiteSpace([string]$Config.Test.ExcludeNamePattern)) {
        $Config.Test.ExcludeNamePattern = (New-ConfigV2).Test.ExcludeNamePattern
    }
    # ---------- 提醒开关（v2.4） ----------
    if ($null -eq $Config.PSObject.Properties['Notify'] -or $null -eq $Config.Notify) {
        # 注意：不要写 $Config | Add-Member（管道会把对象再输出一次，污染函数返回值）
        Add-Member -InputObject $Config -NotePropertyName Notify -NotePropertyValue ((New-ConfigV2).Notify) -Force
    }
    $n = $Config.Notify
    $n.Enabled = [bool]$n.Enabled
    $n.SwitchBalloon = [bool]$n.SwitchBalloon
    $n.AlertBalloon = [bool]$n.AlertBalloon
    $n.SuppressWhenActive = [bool]$n.SuppressWhenActive
    $n.DialogOnError = [bool]$n.DialogOnError
    $mu = [string]$n.MuteUntil
    if (-not [string]::IsNullOrWhiteSpace($mu)) {
        $d = [datetime]::MinValue
        if (-not [datetime]::TryParse($mu, [ref]$d)) { $n.MuteUntil = "" }
    }
    # ---------- 关闭行为 ----------
    if ($null -eq $Config.PSObject.Properties['Ui'] -or $null -eq $Config.Ui) {
        Add-Member -InputObject $Config -NotePropertyName Ui -NotePropertyValue ((New-ConfigV2).Ui) -Force
    }
    $ca = [string]$Config.Ui.CloseAction
    if ($ca -notin @('ask', 'exit', 'tray')) { $Config.Ui.CloseAction = 'ask' }
    # ---------- 启动时网站探测（v2.6.13）----------
    # 只对"指定网站"做一次延迟+下载测速，纯显示、不参与任何切换决策。默认关闭。
    if ($null -eq $Config.Test.PSObject.Properties['WebsiteProbe'] -or $null -eq $Config.Test.WebsiteProbe) {
        Add-Member -InputObject $Config.Test -NotePropertyName WebsiteProbe -Force `
            -NotePropertyValue ((New-ConfigV2).Test.WebsiteProbe)
    } else {
        $wp = $Config.Test.WebsiteProbe
        $wp.Enabled = [bool]$wp.Enabled
        if ([string]::IsNullOrWhiteSpace([string]$wp.Url)) { $wp.Url = 'https://www.youtube.com' }
        $wp.Seconds = Clamp-Int $wp.Seconds 2 30 5
        $wp.Streams = Clamp-Int $wp.Streams 1 8 2
        $wp.CapMB = Clamp-Int $wp.CapMB 1 500 20
    }
    $urls = @($Config.Test.SpeedTestUrls | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    $preferred = 'https://ash-speed.hetzner.com/100MB.bin'
    if ($urls.Count -eq 0 -or -not ($urls -contains $preferred)) {
        $urls = @($preferred) + @($urls | Where-Object { $_ -ne $preferred })
        $Config.Test.SpeedTestUrls = $urls
    }
    $Config.AutoRun = [bool]$Config.AutoRun
    $Config.LastGroup = [string]$Config.LastGroup
    $Config.Version = 2

    # ---------- 配置迁移（契约 §10） ----------
    # 旧配置没有 ConfigSchemaVersion。这里只做"补齐 + 消歧义"，绝不改动用户已设的阈值。
    if ($null -eq $Config.PSObject.Properties['ConfigSchemaVersion']) {
        Add-Member -InputObject $Config -NotePropertyName ConfigSchemaVersion -NotePropertyValue 0 -Force
    }
    $schema = 0
    [void][int]::TryParse([string]$Config.ConfigSchemaVersion, [ref]$schema)
    if ($schema -lt 3) {
        # 唯一速度准入真源是 Guard.Speed.MinMbps；AutoSwitch.MinUsableMbps 只是报告目标。
        # 若用户把它设得比真门槛还低，会读到"已达标但又不放行"的矛盾，这里抬齐。
        if ($null -ne $Config.Guard.PSObject.Properties['AutoSwitch'] -and $null -ne $Config.Guard.AutoSwitch) {
            $minMbps = [double]$Config.Guard.Speed.MinMbps
            if ([double]$Config.Guard.AutoSwitch.MinUsableMbps -lt $minMbps) {
                $Config.Guard.AutoSwitch.MinUsableMbps = $minMbps
            }
        }
        $Config.ConfigSchemaVersion = 3
    }
    if ($schema -lt 4) {
        # v2.6.11：两个 floor 已在上面的归一化里补齐（缺省按旧键回填），这里只记版本。
        $Config.ConfigSchemaVersion = 4
    }
    if ($schema -lt 5) {
        # v2.6.12（阶段 A）：滚动测速两个键已在上面的归一化里补齐，这里只记版本。
        # 行为影响：默认值 6 小时 / 2 个节点，所以升级后第一轮滚动测速最晚 6 小时内发生。
        $Config.ConfigSchemaVersion = 5
    }

    # v2.6.13 标签筛选方案：缺字段补默认即可，不升 schema 版本（既有测试仍断言 schema=5）。
    # 默认 Include/Exclude 均为空 => 不做任何标签过滤，旧配置行为不变。
    if ($null -eq $Config.PSObject.Properties['TagProfiles']) {
        $defaultProfiles = [pscustomobject]@{
            Active   = ''
            Profiles = @([pscustomobject]@{ Name = '全部'; IncludeTags = @(); ExcludeTags = @() })
        }
        $Config | Add-Member -NotePropertyName TagProfiles -NotePropertyValue $defaultProfiles -Force
    } else {
        if ($null -eq $Config.TagProfiles.PSObject.Properties['Active']) {
            $Config.TagProfiles | Add-Member -NotePropertyName Active -NotePropertyValue '' -Force
        }
        if ($null -eq $Config.TagProfiles.PSObject.Properties['Profiles']) {
            $Config.TagProfiles | Add-Member -NotePropertyName Profiles -NotePropertyValue @() -Force
        }
    }
}

function Export-ConfigV2 {
    param([string]$Path, [object]$Config, [bool]$Encrypt = $true)
    $core = Join-Path $PSScriptRoot "Core.psm1"
    Import-Module $core -ErrorAction Stop -WarningAction SilentlyContinue
    $copy = $Config | ConvertTo-Json -Depth 12 | ConvertFrom-Json
    if ($Encrypt) {
        $plain = Get-PlainSecret -Config $Config
        if (-not [string]::IsNullOrEmpty($plain)) {
            $prot = Protect-Secret -Plain $plain
            if ($prot.Ok) { $copy.Secret = "dpapi:" + $prot.Value }
            else { $copy.Secret = "" }
        }
    }
    # Write-JsonAtomic returns Ok; never echo config content (may include secret).
    $r = Write-JsonAtomic -Path $Path -Value $copy
    return [pscustomobject]@{ Ok = $r.Ok; Attempts = $r.Attempts; Path = $Path }
}

# ---------- Node profile history (JSONL, one measurement per line) ----------
function Read-HistorySamples {
    param([string]$Path, [int]$Limit = 2000)
    $rows = @()
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) { return $rows }
    try {
        $lines = [System.IO.File]::ReadAllLines($Path)
        if ($lines.Length -gt $Limit) { $lines = @($lines | Select-Object -Last $Limit) }
        foreach ($line in $lines) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            try {
                $r = $line | ConvertFrom-Json
                $nodeProp = $r.PSObject.Properties['Node']
                if ($null -eq $nodeProp) { continue }
                $node = [string]$nodeProp.Value
                if ([string]::IsNullOrWhiteSpace($node)) { continue }
                $at = Get-Date
                $atProp = $r.PSObject.Properties['At']
                if ($null -ne $atProp) {
                    $parsed = Get-Date
                    if ([datetime]::TryParse([string]$atProp.Value, [ref]$parsed)) { $at = $parsed }
                }
                $delay = $null
                $pDelay = $r.PSObject.Properties['DelayMs']
                if ($null -ne $pDelay -and $null -ne $pDelay.Value) {
                    $dv = 0.0
                    if ([double]::TryParse([string]$pDelay.Value, [ref]$dv)) { $delay = $dv }
                }
                $mbps = $null
                $pMbps = $r.PSObject.Properties['Mbps']
                if ($null -ne $pMbps -and $null -ne $pMbps.Value) {
                    $mv = 0.0
                    if ([double]::TryParse([string]$pMbps.Value, [ref]$mv)) { $mbps = $mv }
                }
                $pOk = $r.PSObject.Properties['Ok']
                $pErr = $r.PSObject.Properties['ErrorKind']
                $rows += [pscustomobject]@{
                    At = $at
                    Node = $node
                    DelayMs = $delay
                    Mbps = $mbps
                    Ok = [bool]$(if ($null -ne $pOk) { $pOk.Value } else { $false })
                    ErrorKind = [string]$(if ($null -ne $pErr) { $pErr.Value } else { '' })
                }
            } catch {}
        }
    } catch {}
    return $rows
}

function Append-HistorySample {
    param([string]$Path, [object]$Sample, [int]$Limit = 2000)
    if ([string]::IsNullOrWhiteSpace($Path) -or $null -eq $Sample) { return $false }
    try {
        $row = [pscustomobject]@{
            At = ([datetime]$Sample.At).ToString('o')
            Node = [string]$Sample.Node
            DelayMs = $Sample.DelayMs
            Mbps = $Sample.Mbps
            Ok = [bool]$Sample.Ok
            ErrorKind = [string]$Sample.ErrorKind
        }
        $line = $row | ConvertTo-Json -Compress -Depth 4
        $enc = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::AppendAllText($Path, $line + "`r`n", $enc)
        $lines = [System.IO.File]::ReadAllLines($Path)
        if ($lines.Length -gt $Limit) {
            $keep = @($lines | Select-Object -Last $Limit)
            [System.IO.File]::WriteAllText($Path, ([string]::Join("`r`n", $keep) + "`r`n"), $enc)
        }
        return $true
    } catch { return $false }
}

Set-Alias -Name Clamp-Config -Value Update-ConfigClamp
Export-ModuleMember -Function Initialize-V2Paths, New-Backup, Import-ConfigV2, Export-ConfigV2, Get-PlainSecret, Update-ConfigClamp, Read-HistorySamples, Append-HistorySample -Alias Clamp-Config

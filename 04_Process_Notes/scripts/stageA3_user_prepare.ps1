# ROUND12 L3 R2 - Stage A3: isolated-user prepare + read-only self-check (PS 5.1)
# Run INSIDE the ClashAutoNodeL3 desktop session (double-click run_user_prepare.cmd).
# Does NOT start the EXE. Never prints the Secret. DPAPI is verified in this user context only.
param(
    [string]$UserName    = 'ClashAutoNodeL3',
    [string]$ProdUser    = 'Administrator',
    [string]$ProgramRoot = 'C:\ProgramData\ClashAutoNode-L3',
    [switch]$ApplyOverrides
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}
function W($m){ Write-Host "[A3] $m" -ForegroundColor Cyan }
function OK($m){ Write-Host "[A3] PASS $m" -ForegroundColor Green }
function BAD($m){ Write-Host "[A3] FAIL $m" -ForegroundColor Red }
function WARN($m){ Write-Host "[A3] WARN $m" -ForegroundColor Yellow }

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$outDir = Join-Path $ProgramRoot 'evidence\l3user'
if (-not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }

$result = [ordered]@{
    generatedAt = (Get-Date).ToString('o')
    script      = 'stageA3_user_prepare.ps1'
    currentUser = $env:USERNAME
    isAdmin     = $false
    userProfile = $env:USERPROFILE
    localAppData = $env:LOCALAPPDATA
    dataDir     = ''
    dataDirWritable = $false
    runtimeExpected = ''
    runtimeExistsBefore = $false
    prodDataPath = "C:\Users\$ProdUser\AppData\Local\ClashAutoNode"
    prodRuntimePath = "C:\Users\$ProdUser\AppData\Local\ClashAutoNode\runtime"
    prodDataWriteAccess = 'UNKNOWN'
    prodRuntimeWriteAccess = 'UNKNOWN'
    exePath = Join-Path $ProgramRoot 'bin\ClashAutoNode-v2.6.11.0.exe'
    exeExists = $false
    exeSize = 0
    exeSha256 = ''
    hashMatch = $false
    runningClashProcesses = @()
    configPath = ''
    configExists = $false
    controller = ''
    autoRun = $null
    saveConfig = $null
    guardEnabled = $null
    observeOnly = $null
    autoSwitchAutoFlags = $null
    secretState = 'UNKNOWN'
    secretDpapiDecryptOk = $false
    secretLength = 0
    overridesApplied = $false
    warnings = @()
    blockers = @()
}

# 1) Identity gate (FIRST, before creating any data/config): must be the isolated standard user.
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$pr = New-Object Security.Principal.WindowsPrincipal($id)
$result.isAdmin = [bool]$pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$identityBad = ($env:USERNAME -cne $UserName) -or $result.isAdmin
if ($identityBad) {
    if ($env:USERNAME -cne $UserName) { $result.blockers += "Current user '$($env:USERNAME)' is not '$UserName'. You must switch user and log in as $UserName." }
    if ($result.isAdmin) { $result.blockers += 'Isolated user must be standard (non-admin); do not run this in the Administrator session.' }
    $blockedJson = Join-Path $outDir ("user_prepare_BLOCKED_{0}.json" -f $stamp)
    $result | ConvertTo-Json -Depth 8 | Out-File -LiteralPath $blockedJson -Encoding utf8
    Write-Host ""
    Write-Host "[A3] BLOCKED: wrong session. No data/config was created." -ForegroundColor Red
    Write-Host "[A3] Current user=$($env:USERNAME) admin=$($result.isAdmin). Switch user to '$UserName' and run this again." -ForegroundColor Red
    Write-Host "[A3] Evidence: $blockedJson" -ForegroundColor Yellow
    exit 1
}

# 2) Data dir (CLASHAUTONODE_DATA target) and expected runtime.
$dataDir = Join-Path $env:LOCALAPPDATA 'ClashAutoNode-L3\data'
$result.dataDir = $dataDir
$result.runtimeExpected = Join-Path $env:LOCALAPPDATA 'ClashAutoNode\runtime\2.6.11.0'
try {
    if (-not (Test-Path -LiteralPath $dataDir)) { New-Item -ItemType Directory -Path $dataDir -Force | Out-Null }
    $probe = Join-Path $dataDir ('.write-probe-' + $PID)
    [IO.File]::WriteAllText($probe, 'ok')
    Remove-Item -LiteralPath $probe -Force
    $result.dataDirWritable = $true
} catch { $result.blockers += "Data dir not writable: $($_.Exception.Message)" }

if (Test-Path -LiteralPath $result.runtimeExpected) { $result.runtimeExistsBefore = $true }

# 3) Production profile write-access check via ACL only (never write a probe into production).
function Get-AclWriteState([string]$path) {
    try {
        if (-not (Test-Path -LiteralPath $path -ErrorAction Stop)) { return 'NOT_PRESENT' }
    } catch {
        # Standard user cannot even enumerate the production profile: strong isolation evidence.
        return 'ACCESS_DENIED'
    }
    try {
        $acl = Get-Acl -LiteralPath $path -ErrorAction Stop
        $me = $id.Name
        foreach ($r in $acl.Access) {
            if ($r.AccessControlType -eq 'Deny') {
                if ($r.IdentityReference.Value -match [regex]::Escape($UserName) -or $r.IdentityReference.Value -match 'Everyone|Users') {
                    return 'DENY_ACE'
                }
            }
        }
        foreach ($r in $acl.Access) {
            if ($r.AccessControlType -eq 'Allow' -and $r.IdentityReference.Value -match [regex]::Escape($UserName) -or $r.IdentityReference.Value -match '^.*\\Users$|Everyone|Authenticated Users') {
                $rights = "$($r.FileSystemRights)"
                if ($rights -match 'Write|Modify|FullControl|CreateFiles|CreateDirectories') { return 'WRITABLE' }
            }
        }
        return 'NO_WRITE_ACE'
    } catch { return 'ACL_UNREADABLE' }
}
$result.prodDataWriteAccess = Get-AclWriteState $result.prodDataPath
$result.prodRuntimeWriteAccess = Get-AclWriteState $result.prodRuntimePath
if ($result.prodDataWriteAccess -eq 'WRITABLE') { $result.blockers += 'Production data dir appears writable by this user (isolation failure).' }
if ($result.prodRuntimeWriteAccess -eq 'WRITABLE') { $result.blockers += 'Production runtime dir appears writable by this user (isolation failure).' }

# 4) EXE identity (read-only hash).
if (Test-Path -LiteralPath $result.exePath) {
    $result.exeExists = $true
    $fi = Get-Item -LiteralPath $result.exePath
    $result.exeSize = $fi.Length
    $h = (Get-FileHash -LiteralPath $result.exePath -Algorithm SHA256).Hash
    $result.exeSha256 = $h
    $result.hashMatch = ($h -eq '292E42F058F0C3717D626EF2A898BD98861249CAA2234E1F4A3E27A12608D219')
    if (-not $result.hashMatch) { $result.blockers += 'EXE SHA-256 mismatch.' }
} else { $result.blockers += 'EXE copy missing.' }

# 5) No existing ClashAutoNode process (Global mutex contention / production instance).
$procs = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -like 'ClashAutoNode*' })
$result.runningClashProcesses = @($procs | ForEach-Object { "$($_.ProcessName)#$($_.Id)" })
if ($procs.Count -gt 0) { $result.blockers += 'Existing ClashAutoNode process detected (single-instance contention).' }

# 6) Config: create a minimal compliant template if absent; otherwise diagnose (and optionally override).
$cfgPath = Join-Path $dataDir 'config.v2.json'
$result.configPath = $cfgPath

function Set-NestedProp($obj, [string]$name, $value) {
    if ($null -ne $obj.PSObject.Properties[$name]) { $obj.$name = $value }
    else { $obj | Add-Member -NotePropertyName $name -NotePropertyValue $value -Force }
}

$template = [ordered]@{
    Version = 2
    Controller = 'http://127.0.0.1:9091'
    Secret = ''
    SaveConfig = $true
    AutoRun = $false
    Ui = [ordered]@{ CloseAction = 'exit' }
    Guard = [ordered]@{
        Enabled = $false
        ObserveOnly = $true
        AutoSwitch = [ordered]@{
            StallEnabled = $false
            FailEnabled = $false
            FullRetestEnabled = $false
            LatStallEnabled = $false
            AdaptiveInterval = $false
        }
        Budget = [ordered]@{ DailyMB = 20; PerRunMB = 20; L1MaxMB = 1; L2MaxMB = 10; L3MaxMB = 20 }
    }
}

if (-not (Test-Path -LiteralPath $cfgPath)) {
    $json = $template | ConvertTo-Json -Depth 12
    [IO.File]::WriteAllText($cfgPath, $json, (New-Object Text.UTF8Encoding($false)))
    $result.configExists = $true
    W "Created isolated config template (Secret empty) -> $cfgPath"
}

if (Test-Path -LiteralPath $cfgPath) {
    $result.configExists = $true
    $cfg = $null
    try { $cfg = Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json }
    catch { $result.blockers += "config.v2.json parse error: $($_.Exception.Message)" }

    if ($null -ne $cfg) {
        if ($ApplyOverrides) {
            # Backup first; never touch the Secret field.
            $bakDir = Join-Path $dataDir 'backup'
            if (-not (Test-Path $bakDir)) { New-Item -ItemType Directory -Path $bakDir -Force | Out-Null }
            Copy-Item -LiteralPath $cfgPath -Destination (Join-Path $bakDir ("pre_l3_override_{0}.json" -f $stamp)) -Force
            Set-NestedProp $cfg 'Controller' 'http://127.0.0.1:9091'
            Set-NestedProp $cfg 'SaveConfig' $true
            Set-NestedProp $cfg 'AutoRun' $false
            if ($null -eq $cfg.Ui) { $cfg | Add-Member Ui ([pscustomobject]@{ CloseAction = 'exit' }) -Force }
            else { Set-NestedProp $cfg.Ui 'CloseAction' 'exit' }
            if ($null -eq $cfg.Guard) { $cfg | Add-Member Guard ([pscustomobject]@{ Enabled=$false; ObserveOnly=$true }) -Force }
            else {
                Set-NestedProp $cfg.Guard 'Enabled' $false
                Set-NestedProp $cfg.Guard 'ObserveOnly' $true
                if ($null -eq $cfg.Guard.AutoSwitch) { $cfg.Guard | Add-Member AutoSwitch ([pscustomobject]@{ StallEnabled=$false; FailEnabled=$false; FullRetestEnabled=$false; LatStallEnabled=$false; AdaptiveInterval=$false }) -Force }
                else {
                    foreach ($k in 'StallEnabled','FailEnabled','FullRetestEnabled','LatStallEnabled','AdaptiveInterval') { Set-NestedProp $cfg.Guard.AutoSwitch $k $false }
                }
                if ($null -eq $cfg.Guard.Budget) { $cfg.Guard | Add-Member Budget ([pscustomobject]@{ DailyMB=20; PerRunMB=20; L1MaxMB=1; L2MaxMB=10; L3MaxMB=20 }) -Force }
                else {
                    Set-NestedProp $cfg.Guard.Budget 'DailyMB' 20
                    Set-NestedProp $cfg.Guard.Budget 'PerRunMB' 20
                    Set-NestedProp $cfg.Guard.Budget 'L3MaxMB' 20
                }
            }
            $tmp = $cfgPath + '.tmp'
            ($cfg | ConvertTo-Json -Depth 12) | Out-File -LiteralPath $tmp -Encoding utf8
            Move-Item -LiteralPath $tmp -Destination $cfgPath -Force
            $result.overridesApplied = $true
            W 'Safe overrides applied (Secret untouched); backup written.'
            $cfg = Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
        }

        $result.controller = [string]$cfg.Controller
        $result.autoRun = $cfg.AutoRun
        $result.saveConfig = $cfg.SaveConfig
        $result.guardEnabled = $cfg.Guard.Enabled
        $result.observeOnly = $cfg.Guard.ObserveOnly
        if ($null -ne $cfg.Guard.AutoSwitch) {
            $result.autoSwitchAutoFlags = [ordered]@{
                StallEnabled = $cfg.Guard.AutoSwitch.StallEnabled
                FailEnabled = $cfg.Guard.AutoSwitch.FailEnabled
                FullRetestEnabled = $cfg.Guard.AutoSwitch.FullRetestEnabled
                LatStallEnabled = $cfg.Guard.AutoSwitch.LatStallEnabled
                AdaptiveInterval = $cfg.Guard.AutoSwitch.AdaptiveInterval
            }
        }

        # Secret state + DPAPI verify (no plaintext output).
        $s = [string]$cfg.Secret
        if ([string]::IsNullOrWhiteSpace($s)) {
            $result.secretState = 'EMPTY'
            $result.warnings += 'Secret empty: enter it in the app UI and save before the gate.'
        } elseif ($s.StartsWith('dpapi:')) {
            try {
                Add-Type -AssemblyName System.Security
                $bytes = [Convert]::FromBase64String($s.Substring(6))
                $dec = [Security.Cryptography.ProtectedData]::Unprotect($bytes, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
                $plain = [Text.Encoding]::UTF8.GetString($dec)
                $result.secretDpapiDecryptOk = ($plain.Length -gt 0)
                $result.secretLength = $plain.Length
                $result.secretState = if ($plain.Length -gt 0) { 'DPAPI_OK' } else { 'DPAPI_EMPTY' }
                if (-not $result.secretDpapiDecryptOk) { $result.blockers += 'DPAPI Secret decrypted to empty.' }
            } catch {
                $result.secretState = 'DPAPI_DECRYPT_FAILED'
                $result.blockers += 'DPAPI Secret cannot be decrypted in this user context (must be re-entered via UI).'
            }
        } else {
            $result.secretState = 'PLAINTEXT_UNENCRYPTED'
            $result.secretLength = $s.Length
            $result.blockers += 'Secret is plaintext (SaveConfig likely false); re-enter via UI with SaveConfig enabled.'
        }

        # G6 field-level blockers (do not guess; explicit false required).
        if ($null -eq $cfg.AutoRun) { $result.blockers += 'AutoRun missing.' }
        elseif ([bool]$cfg.AutoRun -ne $false) { $result.blockers += 'AutoRun is not false.' }
        if ($result.controller -ne 'http://127.0.0.1:9091') { $result.blockers += "Controller must be http://127.0.0.1:9091 (got '$($result.controller)')." }
        if ($null -eq $cfg.SaveConfig -or [bool]$cfg.SaveConfig -ne $true) { $result.blockers += 'SaveConfig must be true for DPAPI Secret persistence.' }
        if ($null -eq $cfg.Guard.Enabled -or [bool]$cfg.Guard.Enabled -ne $false) { $result.blockers += 'Guard.Enabled must be false.' }
        if ($null -eq $cfg.Guard.ObserveOnly -or [bool]$cfg.Guard.ObserveOnly -ne $true) { $result.blockers += 'Guard.ObserveOnly must be true.' }
    }
}

# 7) Write result JSON (no secret).
$outJson = Join-Path $outDir ("user_prepare_{0}.json" -f $stamp)
$result | ConvertTo-Json -Depth 8 | Out-File -LiteralPath $outJson -Encoding utf8

Write-Host ""
W "Result JSON: $outJson"
W ("User={0} admin={1} profile={2}" -f $result.currentUser,$result.isAdmin,$result.userProfile)
W ("DataDir={0} writable={1}" -f $result.dataDir,$result.dataDirWritable)
W ("RuntimeExpected={0} existsBefore={1}" -f $result.runtimeExpected,$result.runtimeExistsBefore)
W ("ProdDataWrite={0} ProdRuntimeWrite={1}" -f $result.prodDataWriteAccess,$result.prodRuntimeWriteAccess)
W ("EXE hashMatch={0} size={1}" -f $result.hashMatch,$result.exeSize)
W ("Controller={0} AutoRun={1} SaveConfig={2} GuardEnabled={3} ObserveOnly={4}" -f $result.controller,$result.autoRun,$result.saveConfig,$result.guardEnabled,$result.observeOnly)
W ("Secret={0} decryptOk={1} length={2}" -f $result.secretState,$result.secretDpapiDecryptOk,$result.secretLength)
if ($result.blockers.Count -gt 0) {
    Write-Host ""
    BAD "BLOCKERS:"
    $result.blockers | ForEach-Object { BAD " - $_" }
}
if ($result.warnings.Count -gt 0) {
    Write-Host ""
    WARN "WARNINGS:"
    $result.warnings | ForEach-Object { WARN " - $_" }
}
Write-Host ""
if ($result.blockers.Count -eq 0) { OK 'User-side preparation facts collected. Next: enter Secret in app UI, save, exit; then run the G1-G7 gate.' }
else { BAD 'Resolve blockers above before any EXE launch.' }

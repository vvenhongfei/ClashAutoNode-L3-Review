# ROUND12 L3 R2 - Stage A2: create standard isolated local user + ACL (PS 5.1)
# Run ELEVATED in an Administrator PowerShell window.
# Password is entered via Read-Host -AsSecureString and is NEVER written to disk/log/chat.
# This script does NOT start the EXE and does NOT touch production profile/runtime/data.
param(
    [string]$UserName    = 'ClashAutoNodeL3',
    [string]$ProgramRoot = 'C:\ProgramData\ClashAutoNode-L3',
    [string]$ProdUser    = 'Administrator',
    [switch]$ResetPassword
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}
function Write-Step($m){ Write-Host "[A2] $m" -ForegroundColor Cyan }
function Write-Ok($m){ Write-Host "[A2] PASS $m" -ForegroundColor Green }
function Write-Warn2($m){ Write-Host "[A2] WARN $m" -ForegroundColor Yellow }

# 1) Must be elevated.
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$pr = New-Object Security.Principal.WindowsPrincipal($id)
if (-not $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'This script must run in an elevated (Run as administrator) PowerShell.'
}

$evDir   = Join-Path $ProgramRoot 'evidence'
$l3Dir   = Join-Path $evDir 'l3user'
$binDir  = Join-Path $ProgramRoot 'bin'
$scrDir  = Join-Path $ProgramRoot 'scripts'
foreach ($d in @($ProgramRoot,$evDir,$l3Dir,$binDir,$scrDir)) {
    if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}

# 2) Create or reuse the standard user.
$existing = Get-LocalUser -Name $UserName -ErrorAction SilentlyContinue
if ($existing) {
    Write-Warn2 "User '$UserName' already exists (Enabled=$($existing.Enabled), SID=$($existing.SID.Value))."
    if ($ResetPassword) {
        $sec1 = Read-Host "Enter NEW strong password for $UserName" -AsSecureString
        $sec2 = Read-Host "Confirm NEW password" -AsSecureString
        $b1 = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec1)
        $b2 = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec2)
        try {
            $p1 = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b1)
            $p2 = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b2)
            if ($p1 -cne $p2) { throw 'Passwords do not match.' }
            Set-LocalUser -Name $UserName -Password $sec1
            Write-Ok 'Password reset (not recorded).'
        } finally {
            if ($b1 -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b1) }
            if ($b2 -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b2) }
        }
    } else {
        Write-Warn2 'Password NOT changed (use -ResetPassword to change).'
    }
} else {
    Write-Host ""
    Write-Host "Enter a strong password for the NEW standard user '$UserName'." -ForegroundColor Yellow
    Write-Host "It is read as a SecureString and will never be written to a file or log." -ForegroundColor Yellow
    $sec1 = Read-Host "Password" -AsSecureString
    $sec2 = Read-Host "Confirm password" -AsSecureString
    $b1 = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec1)
    $b2 = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec2)
    try {
        $p1 = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b1)
        $p2 = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b2)
        if ([string]::IsNullOrEmpty($p1)) { throw 'Empty password rejected.' }
        if ($p1 -cne $p2) { throw 'Passwords do not match.' }
        New-LocalUser -Name $UserName -Password $sec1 -FullName $UserName `
            -Description 'L3 R2 isolated standard test user' `
            -PasswordNeverExpires:$true -AccountNeverExpires:$false | Out-Null
        Write-Ok "Created standard user '$UserName'."
    } finally {
        if ($b1 -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b1) }
        if ($b2 -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b2) }
    }
}

# 3) Hard guarantee: NOT in Administrators.
$adminSid = 'S-1-5-32-544'
$isAdminMember = $false
try {
    $admins = Get-LocalGroupMember -SID $adminSid -ErrorAction Stop
    foreach ($m in $admins) { if ($m.Name -like "*\$UserName") { $isAdminMember = $true } }
} catch { Write-Warn2 "Could not enumerate Administrators: $($_.Exception.Message)" }
if ($isAdminMember) {
    Write-Warn2 "$UserName is a member of Administrators; removing (this is required by the work order)."
    Remove-LocalGroupMember -SID $adminSid -Member $UserName
} else {
    Write-Ok "$UserName is NOT in Administrators (standard user)."
}

$user = Get-LocalUser -Name $UserName
$sid  = $user.SID.Value
$profilePath = "C:\Users\$UserName"
$profileExists = Test-Path -LiteralPath (Join-Path $profilePath 'NTUSER.DAT')
Write-Step "Profile path: $profilePath (NTUSER.DAT exists=$profileExists)"
if (-not $profileExists) {
    Write-Warn2 'Profile not generated yet. Sign in once as this user (Start menu -> switch user), then sign out, and re-run A2 or proceed to A3.'
}

# 4) ACLs. bin = read/execute for the test user; evidence\l3user = modify for the test user.
#    Administrators/SYSTEM retain full control. Inheritance is disabled on the dedicated dirs.
$icaclsBin = & icacls $binDir /inheritance:r /grant:r "Administrators:(OI)(CI)F" "SYSTEM:(OI)(CI)F" "$UserName`:(OI)(CI)RX" 2>&1
if ($LASTEXITCODE -ne 0) { throw "icacls bin failed: $icaclsBin" }
$icaclsL3 = & icacls $l3Dir /inheritance:r /grant:r "Administrators:(OI)(CI)F" "SYSTEM:(OI)(CI)F" "$UserName`:(OI)(CI)M" 2>&1
if ($LASTEXITCODE -ne 0) { throw "icacls l3user failed: $icaclsL3" }
Write-Ok "ACL set: bin RX for $UserName; evidence\l3user Modify for $UserName."

# scripts dir: test user can read/execute the user-side scripts.
$icaclsScr = & icacls $scrDir /inheritance:r /grant:r "Administrators:(OI)(CI)F" "SYSTEM:(OI)(CI)F" "$UserName`:(OI)(CI)RX" 2>&1
if ($LASTEXITCODE -ne 0) { throw "icacls scripts failed: $icaclsScr" }

# 5) Deploy user-side scripts from the source folder (same directory as this script) into ProgramData\scripts.
$srcDir = $PSScriptRoot
foreach ($f in @('stageA3_user_prepare.ps1','run_user_prepare.cmd')) {
    $src = Join-Path $srcDir $f
    if (Test-Path -LiteralPath $src) {
        Copy-Item -LiteralPath $src -Destination (Join-Path $scrDir $f) -Force
        & icacls (Join-Path $scrDir $f) /grant:r "$UserName`:R" | Out-Null
    }
}
Write-Ok "User-side scripts deployed to $scrDir."

# 6) Record setup facts (NO password, NO secret).
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$record = [ordered]@{
    generatedAt   = (Get-Date).ToString('o')
    userName      = $UserName
    sid           = $sid
    enabled       = [bool]$user.Enabled
    isAdminMember = $isAdminMember
    profilePath   = $profilePath
    profileGenerated = [bool]$profileExists
    programRoot   = $ProgramRoot
    binDir        = $binDir
    evidenceDir   = $evDir
    l3UserEvidenceDir = $l3Dir
    scriptsDir    = $scrDir
    prodUser      = $ProdUser
    prodProfile   = "C:\Users\$ProdUser"
    passwordStored = $false
}
$outJson = Join-Path $evDir ("setup_user_{0}.json" -f $stamp)
$record | ConvertTo-Json -Depth 5 | Out-File -LiteralPath $outJson -Encoding utf8
Write-Ok "Setup record (no secret) -> $outJson"

Write-Host ""
Write-Host "NEXT (manual):" -ForegroundColor Yellow
Write-Host " 1) Sign out / switch user and log in as '$UserName' once to create the profile."
Write-Host " 2) In that session run:  $scrDir\run_user_prepare.cmd"
Write-Host " 3) In the app, enter the controller Secret through the normal UI, confirm 9091/AutoRun=false, then close choosing Exit."
Write-Host " 4) Sign out and return to Administrator; tell the agent to run the G1-G7 gate."

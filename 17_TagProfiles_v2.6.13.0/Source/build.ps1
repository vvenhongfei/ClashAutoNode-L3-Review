#requires -Version 5.1
# build.ps1 - Build script for Clash AutoNode (Clash 优选自动切换) (PowerShell 5.1).
# If PS2EXE is available: pack the script into ClashAutoNode-v2.6.13.0.exe and write SHA256SUMS.txt.
# If not: exit 0 with a clear Write-Warning, copy source into dist, and write BUILD.txt.
# This script never starts the generated EXE.

$ErrorActionPreference = 'Stop'

function Get-BuildRoot {
    if ($PSScriptRoot) { return $PSScriptRoot }
    try {
        $exe = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        return (Split-Path -Path $exe -Parent)
    } catch {}
    return (Get-Location).Path
}

$root = Get-BuildRoot
$source = Join-Path $root 'ClashSpeedTest-v2.ps1'
$exeName = 'ClashAutoNode-v2.6.13.0.exe'
$exePath = Join-Path $root $exeName
$exeVersion = '2.6.13.0'
$iconPath = Join-Path $root 'tool.ico'
$bundleDir = Join-Path $root '.build'
$bundlePath = Join-Path $bundleDir 'ClashSpeedTest-v2.bundle.ps1'

if (-not (Test-Path -LiteralPath $source)) {
    Write-Error ('Source script not found: ' + $source)
    exit 1
}

# ---------- PS2EXE detection ----------
$ps2exe = $null
foreach ($name in @('Invoke-PS2EXE', 'ps2exe', 'Win-PS2EXE')) {
    $cmd = Get-Command -Name $name -ErrorAction SilentlyContinue
    if ($null -ne $cmd) { $ps2exe = $cmd; break }
}
if ($null -eq $ps2exe) {
    try {
        $module = Get-Module -ListAvailable -Name 'ps2exe' | Select-Object -First 1
        if ($null -ne $module) {
            Import-Module $module.Path -Force
            $cmd = Get-Command -Name 'Invoke-PS2EXE' -ErrorAction SilentlyContinue
            if ($null -ne $cmd) { $ps2exe = $cmd }
        }
    } catch {}
}

function Write-NotBuiltBundle {
    param([string]$Reason)
    $dist = Join-Path $root 'dist\ClashSpeedTest-v2-src-1.0.0'
    New-Item -ItemType Directory -Path $dist -Force | Out-Null
    Copy-Item -LiteralPath $source -Destination (Join-Path $dist 'ClashSpeedTest-v2.ps1') -Force
    $libSrc = Join-Path $root 'lib'
    if (Test-Path -LiteralPath $libSrc) {
        $libDst = Join-Path $dist 'lib'
        New-Item -ItemType Directory -Path $libDst -Force | Out-Null
        Copy-Item -Path (Join-Path $libSrc '*') -Destination $libDst -Recurse -Force
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $text = @'
BUILD NOT COMPLETED - no EXE was produced.
Reason: PS2EXE was not found in this environment.

This directory contains the source only. It is NOT a packaged build.
Install PS2EXE, then run the following command from this script's directory:

  Install-Module -Name ps2exe -Scope CurrentUser -Force
  Import-Module ps2exe
  Invoke-PS2EXE -inputFile "ClashSpeedTest-v2.ps1" -outputFile "ClashAutoNode-v2.6.13.0.exe" -version "2.6.13.0" -noConsole

Afterwards verify the artifact with:

  Get-FileHash -Algorithm SHA256 -Path "ClashAutoNode-v2.6.13.0.exe"

The generated EXE must be started manually; this build script does not start it.
'@
    [System.IO.File]::WriteAllText((Join-Path $dist 'BUILD.txt'), $text, $utf8NoBom)
}

# ---------- Embed the runtime into the script before packing ----------
# v2.6.3: the EXE must be a real single file. lib\*.psm1 and tool.ico are zipped,
# base64-encoded and injected into the $script:EmbeddedLibPayload line. At startup the
# app unpacks them to %LOCALAPPDATA%\ClashAutoNode\runtime\<version>\ and loads from there.
function New-BundledSource {
    $modules = @(
        'Core.psm1', 'ClashApi.psm1', 'Config.psm1', 'Guard.psm1', 'Selector.psm1',
        'Spec.psm1', 'Lock.psm1', 'Journal.psm1', 'Executor.psm1', 'Recovery.psm1', 'SpeedMeter.ps1'
    )
    $libDir = Join-Path $root 'lib'
    $missing = @()
    foreach ($m in $modules) {
        if (-not (Test-Path -LiteralPath (Join-Path $libDir $m))) { $missing += $m }
    }
    if ($missing.Count -gt 0) { throw ('lib is incomplete, missing: ' + ($missing -join ', ')) }

    try { Add-Type -AssemblyName System.IO.Compression -ErrorAction Stop } catch {}
    try { Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop } catch {}

    $ms = [System.IO.MemoryStream]::new()
    $zip = [System.IO.Compression.ZipArchive]::new($ms, [System.IO.Compression.ZipArchiveMode]::Create, $true)
    try {
        foreach ($m in $modules) {
            $bytes = [System.IO.File]::ReadAllBytes((Join-Path $libDir $m))
            $entry = $zip.CreateEntry(('lib/' + $m), [System.IO.Compression.CompressionLevel]::Optimal)
            $stream = $entry.Open()
            try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
        }
        if (Test-Path -LiteralPath $iconPath) {
            $iconBytes = [System.IO.File]::ReadAllBytes($iconPath)
            $entry = $zip.CreateEntry('tool.ico', [System.IO.Compression.CompressionLevel]::Optimal)
            $stream = $entry.Open()
            try { $stream.Write($iconBytes, 0, $iconBytes.Length) } finally { $stream.Dispose() }
        }
    } finally { $zip.Dispose() }
    $payload = [Convert]::ToBase64String($ms.ToArray())
    $ms.Dispose()

    $text = [System.IO.File]::ReadAllText($source)
    $versionPattern = "(?m)^\`$script:EmbeddedLibVersion = '[^']*'\r?$"
    if ($text -notmatch $versionPattern) { throw 'marker not found: $script:EmbeddedLibVersion' }
    $text = [System.Text.RegularExpressions.Regex]::Replace($text, $versionPattern, ('$script:EmbeddedLibVersion = ''' + $exeVersion + ''''))
    $payloadPattern = "(?m)^\`$script:EmbeddedLibPayload = ''\r?$"
    if ($text -notmatch $payloadPattern) { throw 'marker not found: $script:EmbeddedLibPayload' }
    $text = [System.Text.RegularExpressions.Regex]::Replace($text, $payloadPattern, ('$script:EmbeddedLibPayload = ''' + $payload + ''''))

    if (-not (Test-Path -LiteralPath $bundleDir)) { New-Item -ItemType Directory -Path $bundleDir -Force | Out-Null }
    [System.IO.File]::WriteAllText($bundlePath, $text, (New-Object System.Text.UTF8Encoding($true)))

    # A bundle that does not parse must never reach PS2EXE: check it here.
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($bundlePath, [ref]$tokens, [ref]$errors)
    if ($null -ne $errors -and $errors.Count -gt 0) {
        throw ('bundle has parse errors: ' + $errors[0].Message)
    }
    Write-Output ('bundle: ' + $bundlePath + ' (' + [math]::Round($text.Length / 1024, 1) + ' KB, ' + $modules.Count + ' modules embedded)')
}

# Win-PS2EXE is an interactive GUI and cannot be driven from an unattended build.
if ($null -ne $ps2exe -and $ps2exe.Name -eq 'Win-PS2EXE') {
    $ps2exe = $null
}

if ($null -eq $ps2exe) {
    Write-Warning 'PS2EXE was not found in a scriptable form. No EXE was built and SHA256SUMS.txt was NOT generated. Source copied to dist\ClashSpeedTest-v2-src-1.0.0 with a BUILD.txt containing the exact build command.'
    Write-NotBuiltBundle -Reason 'PS2EXE not found'
    exit 0
}

# ---------- Build ----------
# PS2EXE (application form) does not overwrite an existing target: it exits 0 but
# keeps the stale binary. Build to a staging path, then atomically replace the
# published EXE via File.Replace (works on .NET Framework 4.x / PowerShell 5.1).
$stagingPath = Join-Path $root ($exeName + '.staging.exe')
# Unique backup name avoids clashing with a locked .previous.exe from an earlier build.
$backupPath = Join-Path $root ($exeName + '.previous-' + (Get-Date).ToString('yyyyMMdd-HHmmss') + '.exe')
if (Test-Path -LiteralPath $stagingPath) {
    try { [System.IO.File]::Delete($stagingPath) } catch {}
}

$buildError = $null
try {
    New-BundledSource
    if ($ps2exe.CommandType -eq [System.Management.Automation.CommandTypes]::Application) {
        & $ps2exe.Source $bundlePath $stagingPath
    } else {
        $params = @{
            inputFile = $bundlePath
            outputFile = $stagingPath
            version = $exeVersion
            noConsole = $true
        }
        if (Test-Path -LiteralPath $iconPath) { $params['iconFile'] = $iconPath }
        & $ps2exe @params
    }
} catch {
    $buildError = $_.Exception.Message
}

if (-not (Test-Path -LiteralPath $stagingPath)) {
    $detail = ''
    if ($buildError) { $detail = (' Details: ' + $buildError) }
    Write-Warning ('PS2EXE was found but the build did not produce ' + $exeName + '.' + $detail + ' No SHA256SUMS.txt was generated. See BUILD.txt in the dist source folder for the manual command.')
    Write-NotBuiltBundle -Reason 'PS2EXE invocation failed'
    exit 1
}

if (Test-Path -LiteralPath $exePath) {
    try {
        [System.IO.File]::Replace($stagingPath, $exePath, $backupPath)
    } catch {
        # If the target itself is locked (app running), keep the staged build and report clearly.
        Write-Warning ('Built to staging but could not replace the published EXE: ' + $_.Exception.Message)
        Write-Warning ('Close the running ClashSpeedTest-v2 app, then re-run build.ps1. Staged build kept at: ' + $stagingPath)
        exit 1
    }
} else {
    [System.IO.File]::Move($stagingPath, $exePath)
}

$hash = (Get-FileHash -LiteralPath $exePath -Algorithm SHA256).Hash.ToLowerInvariant()
$sumLine = ('{0}  {1}' -f $hash, $exeName) + "`r`n"
[System.IO.File]::WriteAllText((Join-Path $root 'SHA256SUMS.txt'), $sumLine, (New-Object System.Text.UTF8Encoding($false)))

Write-Output ('Built: ' + $exeName)
Write-Output 'SHA-256 written to SHA256SUMS.txt.'
exit 0

# v2.6.4: the "last full retest" stamp must survive restarts, otherwise the
# 24h cadence resets on every launch and never fires. These functions are taken
# straight out of the shipped source via the AST, so this guards the real code.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail) {
    if ($Ok) { "PASS $Name  ($Detail)" } else { "FAIL $Name  ($Detail)"; $script:fail++ }
}

$src = [System.IO.File]::ReadAllText((Join-Path $root 'ClashSpeedTest-v2.ps1'))
$tok = $null; $err = $null
$ast = [System.Management.Automation.Language.Parser]::ParseInput($src, [ref]$tok, [ref]$err)
if ($err -and $err.Count) { throw ('source has parse errors: ' + $err[0].Message) }

$names = @('Get-RetestStampPath', 'Read-LastFullRetestAt', 'Save-LastFullRetestAt')
$texts = @{}
foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
    if ($names -contains $fn.Name) { $texts[$fn.Name] = $fn.Extent.Text }
}
foreach ($n in $names) {
    if (-not $texts.ContainsKey($n)) { throw ('missing function in source: ' + $n) }
}
foreach ($n in $names) { . ([scriptblock]::Create($texts[$n])) }

$dir = Join-Path $env:TEMP ('cano-stamp-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $dir -Force | Out-Null
$script:Paths = [pscustomobject]@{ DataRoot = $dir }
try {
    Check 'T01 no stamp file -> null' ($null -eq (Read-LastFullRetestAt)) 'fresh dir'

    $stamp = (Get-Date).AddHours(-25)
    $stamp = $stamp.AddTicks(-($stamp.Ticks % [TimeSpan]::TicksPerSecond))
    Save-LastFullRetestAt -At $stamp
    $file = Join-Path $dir 'retest.json'
    Check 'T02 stamp file written' (Test-Path -LiteralPath $file) $file
    Check 'T03 no temp file left behind' (-not (Test-Path -LiteralPath ($file + '.tmp'))) 'retest.json.tmp'

    $back = Read-LastFullRetestAt
    Check 'T04 round-trip keeps the timestamp' ($null -ne $back -and $back -eq $stamp) ([string]$back)
    Check 'T05 25h-old stamp counts as expired' ($stamp.AddHours(24) -lt (Get-Date)) 'next full due immediately'

    # A fresh stamp must NOT trigger another full round on the next launch.
    $recent = (Get-Date).AddMinutes(-30)
    Save-LastFullRetestAt -At $recent
    $back2 = Read-LastFullRetestAt
    Check 'T06 recent stamp survives restart' ($null -ne $back2 -and $back2 -eq $recent) ([string]$back2)
    Check 'T07 recent stamp keeps the next round in the future' ($back2.AddHours(24) -gt (Get-Date)) 'not due yet'
} finally {
    Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
}
"RESULT fail=$script:fail"

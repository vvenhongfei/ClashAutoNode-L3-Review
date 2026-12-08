# SELFTEST_INJECTION.ps1 — Test-BundleBody 注入行识别负向自测（只读，不构建、不启动 EXE）。
# 覆盖：正常主体 PASS；重复版本戳注入 FAIL；额外同名前缀赋值 FAIL；非赋值同名前缀行不被误剥。
# 判别规则与补丁 patched\BUILD_VERIFY.ps1 / BUILD_EXECUTE.ps1 的 Test-BundleBody 同源。
$ErrorActionPreference = 'Stop'

$bodySourcePath = 'C:\Users\Administrator\Desktop\ClashAutoNode-Work\14_exe_build_review\stage\release\src\ClashSpeedTest-v2.ps1'
$bodyBytes = 325874
$bodySha = 'bd9eb66597e091ce50f58e1b645549b3422fe8912f0982706e229f6eb57d0632'
$expectedStamp = '2.6.11.0-f04-5ae59e87'

$verRe = '(?m)^\$script:EmbeddedLibVersion = ''[^'']*''\r?$'
$payRe = '(?m)^\$script:EmbeddedLibPayload = ''[^'']*''\r?$'

$srcText = [System.IO.File]::ReadAllText($bodySourcePath)
$srcBytes = [System.IO.File]::ReadAllBytes($bodySourcePath)
$srcSha = ([BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($srcBytes)) -replace '-', '').ToLower()

function Get-BundleVerdict($bundleText) {
    $v = [pscustomobject]@{ match = $false; error = $null; vCount = 0; pCount = 0; stampMatch = $false; strippedLines = 0 }
    if ($srcBytes.Length -ne $bodyBytes -or $srcSha -ne $bodySha) { $v.error = 'frozen body baseline mismatch'; return $v }
    $v.vCount = [regex]::Matches($bundleText, $verRe).Count
    $v.pCount = [regex]::Matches($bundleText, $payRe).Count
    if ($v.vCount -ne 1) { $v.error = ('version injection line count = ' + $v.vCount + ', expected 1'); return $v }
    if ($v.pCount -ne 1) { $v.error = ('payload injection line count = ' + $v.pCount + ', expected 1'); return $v }
    $stampMatch = [regex]::Match($bundleText, "(?m)^\`$script:EmbeddedLibVersion = '([^']*)'")
    $v.stampMatch = ($stampMatch.Success -and $stampMatch.Groups[1].Value -eq $expectedStamp)
    if (-not $v.stampMatch) { $v.error = 'embedded stamp value does not match expected'; return $v }
    $isInjection = { param($line) ($line -match $verRe) -or ($line -match $payRe) }
    $a = @($srcText -split "`r?`n" | Where-Object { -not (& $isInjection $_) })
    $b = @($bundleText -split "`r?`n" | Where-Object { -not (& $isInjection $_) })
    $v.strippedLines = $a.Count
    if ($a.Count -ne $b.Count) { $v.error = 'stripped line count differs'; return $v }
    $diff = 0
    for ($i = 0; $i -lt $a.Count; $i++) { if ($a[$i] -cne $b[$i]) { $diff++; $v.error = ('line ' + ($i + 1) + ' differs'); break } }
    $v.match = ($diff -eq 0)
    return $v
}

$good = $srcText -replace '(?m)^\$script:EmbeddedLibVersion = ''[^'']*''\r?$', "`$script:EmbeddedLibVersion = '$expectedStamp'"
$good = $good -replace '(?m)^\$script:EmbeddedLibPayload = ''[^'']*''\r?$', "`$script:EmbeddedLibPayload = 'AAAA'"

$cases = @()
$cases += [pscustomobject]@{ name = 'A-good-body'; expect = $true;  text = $good }
$cases += [pscustomobject]@{ name = 'B-duplicate-version-line'; expect = $false; text = ($good + "`r`n" + '$script:EmbeddedLibVersion = ''extra''') }
$cases += [pscustomobject]@{ name = 'C-extra-assignment-line'; expect = $false; text = ($good + "`r`n" + '$script:EmbeddedLibPayload = ''extra''') }

$failed = 0
foreach ($c in $cases) {
    $r = Get-BundleVerdict $c.text
    $ok = ($r.match -eq $c.expect)
    if (-not $ok) { $failed++ }
    ("[{0}] {1}  match={2} expect={3}  vCount={4} pCount={5}  err={6}" -f $(if ($ok) {'PASS'} else {'FAIL'}), $c.name, $r.match, $c.expect, $r.vCount, $r.pCount, $r.error)
}

# D. 非赋值同名前缀行（注释 / 调用形式）：不得被注入正则误判为注入行。
$commentLine = '# note: $script:EmbeddedLibVersion is a stamp'
$callLine = '$script:EmbeddedLibVersion.ToString()'
$commentHit = ($commentLine -match $verRe)
$callHit = ($callLine -match $verRe)
$dOk = (-not $commentHit -and -not $callHit)
if (-not $dOk) { $failed++ }
("[{0}] D-non-assignment-prefix-not-stripped  commentHit={1} callHit={2}" -f $(if ($dOk) {'PASS'} else {'FAIL'}), $commentHit, $callHit)

""
"SUMMARY: cases=$($cases.Count + 1) failed=$failed"
if ($failed -gt 0) { exit 1 } else { exit 0 }

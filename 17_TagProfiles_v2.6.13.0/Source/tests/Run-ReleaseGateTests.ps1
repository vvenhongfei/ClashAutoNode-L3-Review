#Requires -Version 5.1
<#
    Run-ReleaseGateTests.ps1 — 发布源码故障注入剥离闸门 + 剥离后功能烟测

    背景（审计实测）：
      CLASHAUTONODE_FAULT 确实存在，而且不在主脚本里，在冻结文件 lib\Executor.psm1（5 行：
      注释 1 + 赋值 2 + INTENT/RESULT 注入 2）。开发源按任务书不允许改，所以剥离只发生在
      发布源码副本（04_release_source\src），由 build-release-source.ps1 执行并校验。

    本套件证明四件事：
      R1 开发源里确实存在这 5 行（不是我们凭空假设）；
      R2 发布副本里 0 残留、无 tests 目录、无环境变量钩子；
      R3 发布副本与开发源的差异只有这 5 行（不是顺手改了别处）；
      R4 剥离后 Executor 仍能通过既有 Executor 测试套件（功能烟测）；
      R5 扫描器本身有效：往副本里注一行故障开关，闸门必须失败。

    退出码：0 = 全通过；1 = 有失败。
#>

$ErrorActionPreference = 'Stop'
$dev = 'C:\Users\Administrator\Desktop\ClashAutoNode-Work\02_development\src'
$relRoot = 'C:\Users\Administrator\Desktop\ClashAutoNode-Work\04_release_source'
$relSrc = Join-Path $relRoot 'src'
$builder = Join-Path $relRoot 'build-release-source.ps1'
$exe = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
# 子进程是 5.1；把模块路径钉回 5.1 默认值，防止从 pwsh 7 继承后 Get-FileHash 解析失败
$env:PSModulePath = "$env:SystemRoot\system32\WindowsPowerShell\v1.0\Modules"

# 先生成/刷新发布副本：R6 要求"其余文件与开发源逐字节一致"，旧快照会误报。
# 重建失败本身就是闸门失败（不许拿旧树通过检查）。
$buildOut = & $exe -NoProfile -ExecutionPolicy Bypass -File $builder 2>&1 | Out-String
if ($LASTEXITCODE -ne 0) {
    Write-Output ('FATAL | 发布副本重建失败 exit=' + $LASTEXITCODE + ' :: ' + $buildOut.Trim())
    exit 1
}

$script:Pass = 0
$script:Fail = 0
function Check {
    param([string]$Id, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:Pass++; Write-Output ("PASS | {0} | {1}" -f $Id, $Detail) }
    else { $script:Fail++; Write-Output ("FAIL | {0} | {1}" -f $Id, $Detail) }
}

# ---------------------------------------------------------------- R1 开发源确有故障注入
$devExe = Join-Path $dev 'lib\Executor.psm1'
$devText = [IO.File]::ReadAllText($devExe, [Text.Encoding]::UTF8)
$devHits = ([regex]::Matches($devText, 'CLASHAUTONODE_FAULT')).Count
Check 'R1 开发源故障注入为已知 5 行（冻结文件，不改）' ($devHits -eq 2 -and $devText.Contains("`$fault = ''")) `
    ('CLASHAUTONODE_FAULT 出现=' + $devHits + ' 处（注释1+赋值1+两处判断共用变量）')

# ---------------------------------------------------------------- R2 发布副本干净
$relExe = Join-Path $relSrc 'lib\Executor.psm1'
$allRel = @(Get-ChildItem -LiteralPath $relSrc -Recurse -File)
$hits = @()
foreach ($f in $allRel) {
    if ($f.Extension -eq '.ico') { continue }
    $tx = [IO.File]::ReadAllText($f.FullName, [Text.Encoding]::UTF8)
    if ($tx -match 'CLASHAUTONODE_FAULT') { $hits += $f.Name }
}
Check 'R2 发布副本 0 故障注入残留' (($hits.Count -eq 0) -and (Test-Path -LiteralPath $relExe)) ('命中=' + ($hits -join ',') + ' 文件数=' + $allRel.Count)
Check 'R3 发布副本不含 tests 目录' (-not (Test-Path -LiteralPath (Join-Path $relSrc 'tests'))) ''

# ---------------------------------------------------------------- R4 差异只有 5 行
$relText = [IO.File]::ReadAllText($relExe, [Text.Encoding]::UTF8)
$devLines = @([IO.File]::ReadAllLines($devExe, [Text.Encoding]::UTF8))
$relLines = @([IO.File]::ReadAllLines($relExe, [Text.Encoding]::UTF8))
$onlyDev = @($devLines | Where-Object { $relLines -notcontains $_ })
$onlyRel = @($relLines | Where-Object { $devLines -notcontains $_ })
$diffOk = ($onlyDev.Count -eq 5) -and ($onlyRel.Count -eq 0) -and (($devLines.Count - $relLines.Count) -eq 5)
Check 'R4 剥离差异恰为 5 行且无其他改动' $diffOk ('dev=' + $devLines.Count + ' rel=' + $relLines.Count + ' onlyDev=' + $onlyDev.Count + ' onlyRel=' + $onlyRel.Count)
$perr = $null
[void][System.Management.Automation.Language.Parser]::ParseFile($relExe, [ref]$null, [ref]$perr)
Check 'R5 剥离后 Executor 语法 0 错误' (@($perr).Count -eq 0) ('errors=' + @($perr).Count)

# 主脚本与图标必须逐字节一致（只允许 Executor 有差异）
$sameMain = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $dev 'ClashSpeedTest-v2.ps1')).Hash -eq
            (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $relSrc 'ClashSpeedTest-v2.ps1')).Hash
$libDiff = @()
foreach ($n in @('Core.psm1','ClashApi.psm1','Config.psm1','Guard.psm1','Selector.psm1','Spec.psm1','Lock.psm1','Journal.psm1','Recovery.psm1','SpeedMeter.ps1')) {
    $a = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $dev ('lib\' + $n))).Hash
    $b = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $relSrc ('lib\' + $n))).Hash
    if ($a -ne $b) { $libDiff += $n }
}
Check 'R6 其余发布文件与开发源逐字节一致' ($sameMain -and $libDiff.Count -eq 0) ('mainSame=' + $sameMain + ' 差异lib=' + ($libDiff -join ','))

# ---------------------------------------------------------------- R7 扫描器有效性（注入必被拦）
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('cagate-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
Copy-Item -LiteralPath $relSrc -Destination (Join-Path $tmp 'src') -Recurse -Force
Add-Content -LiteralPath (Join-Path $tmp 'src\lib\Core.psm1') -Value "`$x = [string]`$env:CLASHAUTONODE_FAULT" -Encoding UTF8
$out = & $exe -NoProfile -ExecutionPolicy Bypass -File $builder -ScanOnly -OutRoot $tmp 2>&1 | Out-String
$code = $LASTEXITCODE
Check 'R7 注入故障开关后闸门必须失败' ($code -ne 0 -and $out -match 'RELEASE_GATE_FAIL') ('exit=' + $code)
Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue

# ---------------------------------------------------------------- R8 开关在发布副本里"物理失效"
# 剥离后即使把环境变量设成 INTENT/RESULT，也不该有任何注入效果。
# 用既有 Offline 套件做烟测：T14 会真的发一次 PUT，若注入仍在，这条必失败。
$smoke = Join-Path ([IO.Path]::GetTempPath()) ('casmoke-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $smoke -Force | Out-Null
Copy-Item -LiteralPath $relSrc -Destination (Join-Path $smoke 'src') -Recurse -Force
Copy-Item -LiteralPath (Join-Path $dev 'tests') -Destination (Join-Path $smoke 'src\tests') -Recurse -Force

$oldFault = $env:CLASHAUTONODE_FAULT
$env:CLASHAUTONODE_FAULT = 'RESULT'
try {
    $offOut = & $exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $smoke 'src\tests\Run-OfflineTests.ps1') 2>&1 | Out-String
    $offCode = $LASTEXITCODE
} finally {
    if ($null -eq $oldFault) { Remove-Item Env:\CLASHAUTONODE_FAULT -ErrorAction SilentlyContinue } else { $env:CLASHAUTONODE_FAULT = $oldFault }
}
$offSum = (($offOut -split "`r?`n" | Where-Object { $_ -match 'SUMMARY:' } | Select-Object -Last 1) + '').Trim()
Check 'R8 设了 CLASHAUTONODE_FAULT 也不产生注入（发布副本物理失效）' ($offCode -eq 0 -and $offSum -match '0 FAIL') ('exit=' + $offCode + ' ' + $offSum)
if ($offSum -notmatch '0 FAIL') { Write-Output ($offOut -split "`r?`n" | Where-Object { $_ -match 'FAIL \|' } | Select-Object -First 5) }

# R9：剥离必须"精准"。开发源的 Executor 套件里有 3 例（S36 / S36b / S37）本身就是靠注入开关造故障的，
# 发布副本没有这个分支，它们必然失败 —— 除这 3 例外不允许有任何别的失败。
$exeOut = & $exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $smoke 'src\tests\Run-ExecutorTests.ps1') 2>&1 | Out-String
$fails = @($exeOut -split "`r?`n" | Where-Object { $_ -match '^FAIL \|' } | ForEach-Object { ($_ -split '\|')[1].Trim() })
$expected = @('S36', 'S36b', 'S37')
$unexpected = @($fails | Where-Object { $expected -notcontains $_ })
Check 'R9 发布副本仅注入依赖用例失败，无其他回归' ($unexpected.Count -eq 0 -and $fails.Count -eq 3) `
    ('fails=' + ($fails -join ',') + ' unexpected=' + ($unexpected -join ','))
Remove-Item -LiteralPath $smoke -Recurse -Force -ErrorAction SilentlyContinue
Write-Output ''
Write-Output ("SUMMARY: {0} PASS, {1} FAIL, 0 SKIP" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 } else { exit 0 }

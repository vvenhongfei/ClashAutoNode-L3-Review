# v2.6.6: 待机保护与切后验收都是 worker 里的内联逻辑，不能直接调函数，
# 所以这里对真实源码做结构性断言：条件必须存在、且顺序正确（先判"有人在用"再判卡顿）。
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail) {
    if ($Ok) { "PASS $Name  ($Detail)" } else { "FAIL $Name  ($Detail)"; $script:fail++ }
}

$src = [System.IO.File]::ReadAllText((Join-Path $root 'ClashSpeedTest-v2.ps1'), [System.Text.Encoding]::UTF8)

# workerAutoLoop 的源码块
$a = $src.IndexOf("`$script:workerAutoLoop = @'")
$b = $src.IndexOf("@'", $a + 30)
if ($a -lt 0 -or $b -lt 0) { throw 'workerAutoLoop block not found' }
$worker = $src.Substring($a, $b - $a)

Check 'T01 60s window defined (v2.6.8)' ($worker.Contains("New-Object 'double[]' 12")) '12 x 5s'

$iActive = $worker.IndexOf('$userActive = [bool]$verdict.Active')
$iStall = $worker.IndexOf('$triggerFlow = ($StallEnabled')
Check 'T02 userActive computed before stall check' ($iActive -gt 0 -and $iStall -gt $iActive) 'ordering'

Check 'T03 slow needs sustained pull' ($worker.Contains('$triggerFlow = ($StallEnabled -and [bool]$verdict.Slow)')) 'verdict gate'

Check 'T04 scheduled retest deferred while idle' ($worker.Contains("`$dueReason -eq 'schedule' -and -not `$userActive")) 'idle defer'
Check 'T05 bootstrap run is never deferred' ($src.Contains("`$dueReason = 'bootstrap'")) 'first run'
Check 'T06 deferral has a hard cap' ($src.Contains('$nextFullCap = $nextFull.AddHours(12)')) '12h cap'

Check 'T07 post-switch verification exists' ($worker.Contains("Set-Arb 'LastSwitchNode'") -and $worker.Contains('$postBad[$postNode] = Get-Date')) '3 min / 30 min'
Check 'T08 bad nodes excluded from candidates' ((($worker.Contains('-Banned $postBad -Banned2 $recentBan')) -and ($worker.Contains('Get-ArchivePool'))) -and (([System.IO.File]::ReadAllText((Join-Path $root 'lib\Selector.psm1'), [System.Text.Encoding]::UTF8)).Contains('$map.ContainsKey($n2)'))) '30 min filter (pool)'
Check 'T09 all-candidates-too-slow is announced' ($worker.Contains('本轮全部候选都没跑到')) 'alert'
Check 'T10 manual switch carries node name' ($src.Contains("Enqueue('ManualSwitch|' + `$swNode)")) 'host -> worker'

"RESULT fail=$script:fail"

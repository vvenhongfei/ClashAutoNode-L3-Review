# v2.6.8：60 秒窗口使用判定（用例数值来自 2026-12-02 本机实测曲线）
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'lib\Selector.psm1') -Force
$fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail) {
    if ($Ok) { "PASS $Name  ($Detail)" } else { "FAIL $Name  ($Detail)"; $script:fail++ }
}
function V([double]$bytes60, [double]$mbps, [double]$bytes15) {
    return Get-UsageVerdict -Bytes60 $bytes60 -AvgMbps60 $mbps -Bytes15 $bytes15
}

# 实测基线：空闲 0.15 MB/分钟、0.09~0.17 Mbps、连接数 80（keep-alive 不能当活跃信号）
$r = V 153600 0.12 30720
Check 'U01 空闲：不算在用，也不算慢' ((-not $r.Active) -and (-not $r.Slow)) ('MB60=' + $r.MB60)

# 网页突发：8 个小请求约 2.5 MB，峰值 16.75 Mbps，随后 10 秒内归零
$r = V 2600000 0.33 30720
Check 'U02 网页突发后静：算在用但不算慢（关键）' ($r.Active -and (-not $r.Slow)) ('MB60=' + $r.MB60 + ' KB15=' + $r.KB15)

# 视频/大文件卡住：一分钟只拉到 2.4 MB，但近 15 秒仍在慢慢爬
$r = V 2516582 0.32 524288
Check 'U03 持续拉但拉不动：判慢' ($r.Active -and $r.Slow) ('avg=' + $r.AvgMbps)

# 正常刷视频：限速 2 MB/s 实测 10.2 Mbps
$r = V 78643200 10.2 19922944
Check 'U04 正常刷视频：在用但不慢' ($r.Active -and (-not $r.Slow)) ('avg=' + $r.AvgMbps)

$r = V 2097152 0.28 419430
Check 'U05 2 MB 边界：算在用' ($r.Active) 'boundary'
$r = V 1992294 0.26 419430
Check 'U06 1.9 MB：不算在用' (-not $r.Active) 'below'
$r = V 3145728 0.42 1048576
Check 'U07 3 MB / 0.42 Mbps / 近 15 秒 1 MB：判慢' ($r.Slow) 'slow'
$r = V 3145728 0.42 204800
Check 'U08 同上但近 15 秒只有 0.2 MB（已静）：不判慢' (-not $r.Slow) 'quiet tail'
$r = Get-UsageVerdict -Bytes60 3145728 -AvgMbps60 0.42 -Bytes15 1048576 -SlowFloorMbps 0.3
Check 'U09 地板可调：0.3 时 0.42 不算慢' (-not $r.Slow) 'custom floor'

# 源码结构
$src = [System.IO.File]::ReadAllText((Join-Path $root 'ClashSpeedTest-v2.ps1'), [System.Text.Encoding]::UTF8)
$a = $src.IndexOf("`$script:workerAutoLoop = @'")
$b = $src.IndexOf("@'", $a + 30)
$worker = $src.Substring($a, $b - $a)
Check 'U10 60 秒窗口（12 格）' ($worker.Contains("New-Object 'double[]' 12")) 'buffer'
Check 'U11 判定走纯函数' ($worker.Contains('Get-UsageVerdict -Bytes60')) 'Selector'
Check 'U12 慢判定不再看瞬时吞吐' ($worker.Contains('$triggerFlow = ($StallEnabled -and [bool]$verdict.Slow)')) 'no instant'
Check 'U13 确认后安静 10 分钟' ($worker.Contains('$quickQuietMin = 10')) 'quiet'
Check 'U14 确认门槛 40% 历史速度' ($worker.Contains('$quickCheckFloorRatio = 0.40')) 'ratio'
Check 'U15 第一次不合格只换缓存候选' ($worker.Contains("Action = 'CachedSwap'")) 'cached'
Check 'U16 连续 2 次才升级重测' ($worker.Contains('if ($postBadStreak -ge 2)')) 'escalate'
Check 'U17 两次全量至少 30 分钟' ($worker.Contains('$fullGapMin = 30')) 'gap'

"RESULT fail=$script:fail"

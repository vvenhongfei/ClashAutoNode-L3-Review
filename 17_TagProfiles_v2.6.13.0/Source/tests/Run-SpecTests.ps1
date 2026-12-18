#Requires -Version 5.1
<#
    Run-SpecTests.ps1  —  lib\Spec.psm1 离线单测
    用例前缀 V（Verification）。不依赖网络、不依赖 Clash、不碰真实数据目录。
    退出码：0 = 全通过；1 = 有失败。
#>

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'lib\Spec.psm1') -Force

$script:Pass = 0
$script:Fail = 0
$script:Failed = @()

function Check {
    param([string]$Id, [string]$Name, [scriptblock]$Body)
    try {
        $r = & $Body
        if ($r -eq $true) {
            $script:Pass++
            Write-Host ("  PASS  {0}  {1}" -f $Id, $Name) -ForegroundColor Green
        } else {
            $script:Fail++
            $script:Failed += "$Id $Name -> 断言返回 $(if ($null -eq $r) { '$null' } else { $r })"
            Write-Host ("  FAIL  {0}  {1}" -f $Id, $Name) -ForegroundColor Red
        }
    } catch {
        $script:Fail++
        $script:Failed += "$Id $Name -> 异常: $($_.Exception.Message)"
        Write-Host ("  FAIL  {0}  {1}  [{2}]" -f $Id, $Name, $_.Exception.Message) -ForegroundColor Red
    }
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('catspec-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null

try {
    Write-Host ''
    Write-Host 'V. Spec 基础层单测' -ForegroundColor Cyan

    # ---------------- 枚举与原因码 ----------------

    Check 'V01' '五态/四 Outcome/四对账状态齐备且无交集' {
        $tx = Get-SpecEnum -Name 'TxState'
        $oc = Get-SpecEnum -Name 'Outcome'
        $rc = Get-SpecEnum -Name 'Reconciliation'
        if ($tx.Count -ne 5) { return $false }
        if ($oc.Count -ne 4) { return $false }
        if ($rc.Count -ne 4) { return $false }
        # Outcome 不得出现在 TxState 里（防止再次混用）
        foreach ($v in $oc) { if ($tx -contains $v) { return $false } }
        return $true
    }

    Check 'V02' '枚举校验拒绝空值与非法值' {
        if (Test-SpecEnumValue -Name 'Outcome' -Value $null) { return $false }
        if (Test-SpecEnumValue -Name 'Outcome' -Value '') { return $false }
        if (Test-SpecEnumValue -Name 'Outcome' -Value 'Done') { return $false }
        if (-not (Test-SpecEnumValue -Name 'Outcome' -Value 'VERIFIED')) { return $false }
        return $true
    }

    Check 'V03' '原因码目录完整：每条都有合法 Category 与 Severity' {
        $all = Get-ReasonCatalog
        if ($all.Count -lt 30) { return $false }
        foreach ($r in $all) {
            if ([string]::IsNullOrWhiteSpace($r.Category)) { return $false }
            if (-not (Test-SpecEnumValue -Name 'Severity' -Value $r.Severity)) { return $false }
        }
        return $true
    }

    Check 'V04' '未知原因码返回 $null，不做模糊匹配' {
        if ($null -ne (Get-ReasonInfo -Code 'PUT_TIMEOUT_TYPO')) { return $false }
        $i = Get-ReasonInfo -Code 'PUT_TIMEOUT'
        if ($null -eq $i) { return $false }
        if ($i.Severity -ne 'ERROR') { return $false }
        return $true
    }

    # ---------------- ID 与时钟 ----------------

    Check 'V05' 'ID 格式与步号补零' {
        if ((New-SpecId -Prefix 'D' -Number 128) -ne 'D-000128') { return $false }
        if ((New-SpecId -Prefix 'SQ' -Number 128) -ne 'SQ-000128') { return $false }
        if ((New-SpecId -Prefix 'ST' -Number 128 -Order 2) -ne 'ST-000128-002') { return $false }
        if ((New-SpecId -Prefix 'ST' -Number 128 -Order 0) -ne 'ST-000128-001') { return $false }
        return $true
    }

    Check 'V06' '单调时钟严格递增' {
        $a = Get-MonoMs
        Start-Sleep -Milliseconds 5
        $b = Get-MonoMs
        return ($b -gt $a)
    }

    # ---------------- Generation ----------------

    $genPath = Join-Path $tmp 'generation.json'

    Check 'V07' 'Generation 初始化从 0 开始' {
        Initialize-GenerationStore -Path $genPath | Out-Null
        $s = Read-GenerationStore -Path $genPath
        if (-not $s.Ok) { return $false }
        return ($s.Generation -eq 0)
    }

    Check 'V08' 'Generation 递增并持久化（重读一致）' {
        $a = New-NextGeneration -Path $genPath -JournalMax 0
        if (-not $a.Ok -or $a.Generation -ne 1) { return $false }
        $b = New-NextGeneration -Path $genPath -JournalMax 0
        if (-not $b.Ok -or $b.Generation -ne 2) { return $false }
        $s = Read-GenerationStore -Path $genPath
        return ($s.Generation -eq 2)
    }

    Check 'V09' 'store 落后于 journal 时取安全较大值并修复' {
        $r = New-NextGeneration -Path $genPath -JournalMax 100
        if (-not $r.Ok) { return $false }
        if ($r.Generation -ne 101) { return $false }
        if ($r.Reason -ne 'GENERATION_REPAIRED') { return $false }
        $s = Read-GenerationStore -Path $genPath
        return ($s.Generation -eq 101)
    }

    Check 'V10' 'store 损坏时拒绝分配（禁止自动写入）' {
        $bad = Join-Path $tmp 'generation-bad.json'
        [System.IO.File]::WriteAllText($bad, '{ this is not json', (New-Object System.Text.UTF8Encoding($false)))
        $r = New-NextGeneration -Path $bad -JournalMax 0
        if ($r.Ok) { return $false }
        return ($r.Reason -eq 'GENERATION_STORE_MISMATCH')
    }

    # ---------------- 事务日志 ----------------

    $jPath = Join-Path $tmp 'transaction.jsonl'

    Check 'V11' '日志追加后 Seq 连续、Generation 取最大值' {
        for ($i = 1; $i -le 5; $i++) {
            Add-JournalRecord -Path $jPath -Record @{ Kind = 'INTENT'; DecisionId = ('D-{0:D6}' -f $i); Generation = $i } | Out-Null
        }
        $j = Read-Journal -Path $jPath
        if (-not $j.Ok) { return $false }
        if ($j.Count -ne 5) { return $false }
        if ($j.LastSeq -ne 5) { return $false }
        return ($j.MaxGeneration -eq 5)
    }

    Check 'V12' '尾部撕裂：识别 + 隔离后保留有效记录' {
        $fs = New-Object System.IO.FileStream($jPath, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
        $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes('{"Seq":6,"Kind":"INTENT","Decis')
        try { $fs.Write($bytes, 0, $bytes.Length); $fs.Flush($true) } finally { $fs.Dispose() }

        $a = Read-Journal -Path $jPath
        if (-not $a.TailCorrupt) { return $false }
        if ($a.MidCorrupt) { return $false }

        $b = Read-Journal -Path $jPath -QuarantineTail
        if ($b.Count -ne 5) { return $false }
        $q = @(Get-ChildItem -LiteralPath $tmp -Filter 'transaction.jsonl.corrupt-*')
        if ($q.Count -ne 1) { return $false }

        # 隔离后可继续追加且 Seq 不回退
        $seq = Add-JournalRecord -Path $jPath -Record @{ Kind = 'END'; DecisionId = 'D-000005' }
        return ($seq -eq 6)
    }

    Check 'V13' '中段损坏：标记 IntegrityOk 失效但不丢有效记录' {
        $mid = Join-Path $tmp 'transaction-mid.jsonl'
        Add-JournalRecord -Path $mid -Record @{ Kind = 'BEGIN'; DecisionId = 'D-000010' } | Out-Null
        [System.IO.File]::AppendAllText($mid, '{"Seq":99,"Kind":"BREAK' + "`n", (New-Object System.Text.UTF8Encoding($false)))
        Add-JournalRecord -Path $mid -Record @{ Kind = 'END'; DecisionId = 'D-000010' } | Out-Null
        $j = Read-Journal -Path $mid
        if (-not $j.MidCorrupt) { return $false }
        if ($j.TailCorrupt) { return $false }
        return ($j.Count -eq 2)
    }

    Check 'V14' '重复 DecisionId 被识别' {
        $dup = Join-Path $tmp 'transaction-dup.jsonl'
        Add-JournalRecord -Path $dup -Record @{ Kind = 'BEGIN'; DecisionId = 'D-000128'; Generation = 128 } | Out-Null
        Add-JournalRecord -Path $dup -Record @{ Kind = 'BEGIN'; DecisionId = 'D-000128'; Generation = 128 } | Out-Null
        $j = Read-Journal -Path $dup
        return ($j.Duplicates.Count -ge 1 -and $j.Duplicates -contains 'D-000128')
    }

    Check 'V15' '日志文件不存在时返回空集而不是报错' {
        $j = Read-Journal -Path (Join-Path $tmp 'nope.jsonl')
        if (-not $j.Ok) { return $false }
        if ($j.Count -ne 0) { return $false }
        return ($j.Reason -eq 'EMPTY')
    }

    # ---------------- Worker 上下文 ----------------

    Check 'V16' 'WorkerCtx 保留全部键，且是同步哈希表（可跨 runspace）' {
        $ctx = New-WorkerCtx -Required @('LibDir') -Values @{ LibDir = 'X:\lib'; Events = 'q'; Token = 1 }
        if (-not $ctx.ContainsKey('LibDir')) { return $false }
        if (-not $ctx.ContainsKey('Events')) { return $false }
        if (-not $ctx.ContainsKey('Token')) { return $false }
        return ($ctx.IsSynchronized -eq $true)
    }

    Check 'V17' 'WorkerCtx 检出缺失的必需键' {
        $ctx = New-WorkerCtx -Required @('LibDir', 'BaseUrl', 'Secret') -Values @{ LibDir = 'x'; BaseUrl = 'y' }
        $r = Test-WorkerCtx -Ctx $ctx
        if ($r.Ok) { return $false }
        return ($r.Missing.Count -eq 1 -and $r.Missing -contains 'Secret')
    }

    Check 'V18' '未声明必需键时校验通过' {
        $ctx = New-WorkerCtx -Values @{ LibDir = 'x' }
        return ((Test-WorkerCtx -Ctx $ctx).Ok -eq $true)
    }

    Check 'V19' '键存在但值为 $null 仍视为通过（允许 null 值的参数）' {
        $ctx = New-WorkerCtx -Required @('OriginalNode') -Values @{ OriginalNode = $null }
        return ((Test-WorkerCtx -Ctx $ctx).Ok -eq $true)
    }
}
finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
$total = $script:Pass + $script:Fail
Write-Host ("Spec 单测：{0} PASS / {1} FAIL / 共 {2}" -f $script:Pass, $script:Fail, $total)
if ($script:Fail -gt 0) {
    Write-Host ''
    Write-Host '失败明细：' -ForegroundColor Red
    $script:Failed | ForEach-Object { Write-Host ("  - " + $_) -ForegroundColor Red }
    exit 1
}
exit 0

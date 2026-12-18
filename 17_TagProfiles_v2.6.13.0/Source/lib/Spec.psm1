#Requires -Version 5.1
<#
    Spec.psm1  —  ClashAutoNode v2.6 基础契约层（纯函数，可离线单测）

    职责边界：
      1. 枚举与原因码目录（State / Outcome / Reason / Severity / Evidence / Stuck / Journal / Sequence）
      2. ID 生成（DecisionId / SequenceId / StepId / RecoveryId / EvidenceRoundId）
      3. 单调时钟（进程内，用于判定时间窗，不受系统时间调整影响）
      4. Generation 持久化计数器（原子落盘，启动时与 Journal 交叉校验）
      5. 事务日志（JSONL，Flush(true) 落盘，读取时处理尾部撕裂与中段损坏）

    本模块不做任何网络 I/O，不碰代理组，不依赖 UI。所有函数都必须能在
    PowerShell 5.1 下离线运行，供 tests\Run-SpecTests.ps1 直接断言。
#>

Set-StrictMode -Version 2.0

# ---------------------------------------------------------------- 枚举目录

$script:SpecEnums = @{
    TxState        = @('Applying', 'Verifying', 'Suspect', 'RollingBack', 'Completed')
    Outcome        = @('VERIFIED', 'ROLLED_BACK', 'ABORTED', 'UNKNOWN_OUTCOME')
    Reconciliation = @('NOT_REQUIRED', 'PENDING', 'RECONCILED', 'MANUAL_INTERVENTION')
    Evidence       = @('HEALTHY', 'NO_DATA', 'INSUFFICIENT_DATA', 'PROBE_UNAVAILABLE', 'STALE')
    StuckAlert     = @('NONE', 'EVIDENCE_STARVATION', 'UNEXPECTED_STUCK')
    Severity       = @('INFO', 'WARNING', 'ERROR', 'CRITICAL')
    JournalKind    = @('BEGIN', 'INTENT', 'RESULT', 'END', 'RECONCILE')
    SequenceType   = @('GUARD_EVALUATION', 'AUTO_SWITCH', 'MANUAL_SELECT', 'BANDWIDTH_ADOPT')
    ProbeVerdict   = @('PASS', 'FAIL', 'UNAVAILABLE', 'INCONCLUSIVE')
    RecoveryStatus = @('PENDING', 'RUNNING', 'DONE', 'SUPERSEDED', 'CANCELLED_BY_MANUAL_OVERRIDE', 'EXPIRED', 'FAILED')
}

# 原因码目录：Code => Category / Severity
# 规则：一经发布，只能新增，不能改名、不能复用于别的语义。
$script:ReasonCatalog = @{
    # 传输层
    'PUT_TIMEOUT'                = @{ Category = 'Transport';   Severity = 'ERROR' }
    'PUT_CONN_RESET'             = @{ Category = 'Transport';   Severity = 'ERROR' }
    'PUT_REFUSED'                = @{ Category = 'Transport';   Severity = 'ERROR' }
    'READBACK_FAILED'            = @{ Category = 'Transport';   Severity = 'ERROR' }
    # 授权
    'STALE_GENERATION'           = @{ Category = 'Auth';        Severity = 'WARNING' }
    'LEASE_LOST'                 = @{ Category = 'Auth';        Severity = 'WARNING' }
    'NOT_OWNER'                  = @{ Category = 'Auth';        Severity = 'WARNING' }
    'DUPLICATE_DECISION'         = @{ Category = 'Auth';        Severity = 'WARNING' }
    # 证据
    'INSUFFICIENT_SAMPLES'       = @{ Category = 'Evidence';    Severity = 'INFO' }
    'EVIDENCE_STALE'             = @{ Category = 'Evidence';    Severity = 'INFO' }
    'PROBE_UNAVAILABLE'          = @{ Category = 'Evidence';    Severity = 'WARNING' }
    'PROBE_INCONSISTENT'         = @{ Category = 'Evidence';    Severity = 'WARNING' }
    # 决策
    'NO_CANDIDATE'               = @{ Category = 'Decision';    Severity = 'INFO' }
    'DELTA_BELOW_THRESHOLD'      = @{ Category = 'Decision';    Severity = 'INFO' }
    'COOLDOWN_ACTIVE'            = @{ Category = 'Decision';    Severity = 'INFO' }
    'RATE_LIMITED'               = @{ Category = 'Decision';    Severity = 'INFO' }
    'CONFIDENCE_BLOCKED'         = @{ Category = 'Decision';    Severity = 'INFO' }
    'HELD_BY_HOLD'               = @{ Category = 'Decision';    Severity = 'INFO' }
    'TEST_IN_PROGRESS'           = @{ Category = 'Decision';    Severity = 'INFO' }
    'TRAFFIC_BUSY'               = @{ Category = 'Decision';    Severity = 'INFO' }
    'PINNED'                     = @{ Category = 'Decision';    Severity = 'INFO' }
    'RATIO_BELOW_THRESHOLD'      = @{ Category = 'Decision';    Severity = 'INFO' }
    'RATIO_SKIPPED_UNKNOWN_CUR'  = @{ Category = 'Decision';    Severity = 'INFO' }
    'AWAITING_CONFIRMATION'      = @{ Category = 'Decision';    Severity = 'INFO' }
    'NO_QUALIFIED_CANDIDATE'     = @{ Category = 'Decision';    Severity = 'INFO' }
    'EMERGENCY_NO_GAIN'          = @{ Category = 'Decision';    Severity = 'INFO' }
    'EMERGENCY_COOLDOWN'         = @{ Category = 'Decision';    Severity = 'INFO' }
    'EMERGENCY_SWITCH'           = @{ Category = 'Decision';    Severity = 'WARNING' }
    'SWITCH_APPROVED'            = @{ Category = 'Decision';    Severity = 'INFO' }
    # 外部变更
    'EXTERNAL_MUTATION'          = @{ Category = 'External';    Severity = 'WARNING' }
    'MANUAL_OVERRIDE_SUSPECTED'  = @{ Category = 'External';    Severity = 'WARNING' }
    'MANUAL_OVERRIDE_DETECTED'   = @{ Category = 'External';    Severity = 'WARNING' }
    'EXTERNAL_CHANGE_CONFIRMED'  = @{ Category = 'External';    Severity = 'WARNING' }
    # 序列
    'STEP_PROBE_FAILED'          = @{ Category = 'Sequence';    Severity = 'INFO' }
    'STEP_PROBE_INCONCLUSIVE'    = @{ Category = 'Sequence';    Severity = 'WARNING' }
    'VERIFY_TIMEOUT'             = @{ Category = 'Sequence';    Severity = 'ERROR' }
    'ROLLBACK_FAILED'            = @{ Category = 'Sequence';    Severity = 'CRITICAL' }
    'LASTKNOWNGOOD_MISSING'      = @{ Category = 'Sequence';    Severity = 'ERROR' }
    'END_MISSING'                = @{ Category = 'Journal';     Severity = 'INFO' }
    # 组
    'GROUP_NOT_SELECTOR'         = @{ Category = 'Group';       Severity = 'ERROR' }
    'GROUP_MISSING'              = @{ Category = 'Group';       Severity = 'ERROR' }
    # 日志
    'JOURNAL_INTENT_FAILED'      = @{ Category = 'Journal';     Severity = 'CRITICAL' }
    'JOURNAL_RESULT_MISSING'     = @{ Category = 'Journal';     Severity = 'ERROR' }
    'JOURNAL_CORRUPT_TAIL'       = @{ Category = 'Journal';     Severity = 'WARNING' }
    'JOURNAL_CORRUPT_MID'        = @{ Category = 'Journal';     Severity = 'CRITICAL' }
    'JOURNAL_SEQ_REGRESSION'     = @{ Category = 'Journal';     Severity = 'ERROR' }
    # 恢复
    'RECOVERY_SUPERSEDED'        = @{ Category = 'Recovery';    Severity = 'INFO' }
    'RECOVERY_DEADLINE_EXPIRED'  = @{ Category = 'Recovery';    Severity = 'WARNING' }
    'RECOVERY_TARGET_MISMATCH'   = @{ Category = 'Recovery';    Severity = 'WARNING' }
    # 配置 / 授权状态
    'CONFIG_SCHEMA_UNSUPPORTED'  = @{ Category = 'Config';      Severity = 'CRITICAL' }
    'CONFIG_DUPLICATE_KEY'       = @{ Category = 'Config';      Severity = 'WARNING' }
    'GENERATION_STORE_MISMATCH'  = @{ Category = 'Config';      Severity = 'CRITICAL' }
    'GENERATION_REPAIRED'        = @{ Category = 'Config';      Severity = 'WARNING' }
}

$script:MonoWatch = [System.Diagnostics.Stopwatch]::StartNew()

# ---------------------------------------------------------------- 枚举与原因码

function Get-SpecEnum {
    <# 返回某个枚举的合法取值数组；未知名称返回 $null #>
    param([Parameter(Mandatory)][string]$Name)
    if ($script:SpecEnums.ContainsKey($Name)) { return , $script:SpecEnums[$Name] }
    return $null
}

function Test-SpecEnumValue {
    <# 校验取值是否合法。空值一律不合法（避免 null 被当作合法状态）。 #>
    param([Parameter(Mandatory)][string]$Name, $Value)
    if ($null -eq $Value -or [string]::IsNullOrWhiteSpace([string]$Value)) { return $false }
    $list = Get-SpecEnum -Name $Name
    if ($null -eq $list) { return $false }
    return ($list -contains [string]$Value)
}

function Get-ReasonInfo {
    <# 返回 @{ Code; Category; Severity }；未知原因码返回 $null #>
    param([Parameter(Mandatory)][string]$Code)
    $key = [string]$Code
    if (-not $script:ReasonCatalog.ContainsKey($key)) { return $null }
    $meta = $script:ReasonCatalog[$key]
    return [pscustomobject]@{ Code = $key; Category = $meta.Category; Severity = $meta.Severity }
}

function Test-ReasonCode {
    param([Parameter(Mandatory)][string]$Code)
    return $script:ReasonCatalog.ContainsKey([string]$Code)
}

function Get-ReasonCatalog {
    <# 全量导出，供文档同步与静态校验 #>
    $out = @()
    foreach ($k in ($script:ReasonCatalog.Keys | Sort-Object)) {
        $out += [pscustomobject]@{ Code = $k; Category = $script:ReasonCatalog[$k].Category; Severity = $script:ReasonCatalog[$k].Severity }
    }
    return $out
}

# ---------------------------------------------------------------- ID 与时钟

function New-SpecId {
    <#
        New-SpecId -Prefix 'D' -Number 128            -> D-000128
        New-SpecId -Prefix 'ST' -Number 128 -Order 2  -> ST-000128-002
    #>
    param(
        [Parameter(Mandatory)][ValidateSet('D', 'SQ', 'ST', 'R', 'EV')][string]$Prefix,
        [Parameter(Mandatory)][int]$Number,
        [int]$Order = 0
    )
    if ($Number -lt 0) { throw 'Number must be >= 0' }
    $head = '{0}-{1:D6}' -f $Prefix, $Number
    if ($Prefix -eq 'ST') { return ('{0}-{1:D3}' -f $head, [Math]::Max(1, $Order)) }
    return $head
}

function Get-MonoMs {
    <# 进程内单调毫秒。用于时间窗判定，不用于展示时间。 #>
    return [double]$script:MonoWatch.Elapsed.TotalMilliseconds
}

function Get-UtcStamp {
    return [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
}

# ---------------------------------------------------------------- 原子写

function Write-TextAtomic {
    <# 先写临时文件、Flush(true)、再替换。用于小文件（config / generation）。 #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text
    )
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = $Path + '.tmp-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($Text)
    $fs = $null
    try {
        $fs = New-Object System.IO.FileStream($tmp, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        $fs.Write($bytes, 0, $bytes.Length)
        $fs.Flush($true)
    } finally {
        if ($null -ne $fs) { $fs.Dispose() }
    }
    if (Test-Path -LiteralPath $Path) {
        try {
            [System.IO.File]::Replace($tmp, $Path, $null, $true)
            return $true
        } catch {
            # 跨卷或锁冲突时退化为覆盖写
            Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
        }
    }
    try { [System.IO.File]::Move($tmp, $Path) } catch { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue; throw }
    return $true
}

# ---------------------------------------------------------------- Generation

function Initialize-GenerationStore {
    <# 不存在则创建，内容 {"Generation":0,...}。已存在不动。 #>
    param([Parameter(Mandatory)][string]$Path)
    if (Test-Path -LiteralPath $Path) { return $true }
    $obj = [ordered]@{ Generation = 0; UpdatedAt = (Get-UtcStamp) }
    Write-TextAtomic -Path $Path -Text ($obj | ConvertTo-Json -Compress) | Out-Null
    return $true
}

function Read-GenerationStore {
    <#
        返回 @{ Ok; Generation; Reason }
        Ok=$false 表示文件存在但不可解析 —— 调用方必须禁止自动写入。
    #>
    param([Parameter(Mandatory)][string]$Path)
    $r = [pscustomobject]@{ Ok = $false; Generation = 0; Reason = '' }
    if (-not (Test-Path -LiteralPath $Path)) { $r.Ok = $true; $r.Reason = 'EMPTY'; return $r }
    try {
        $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
        $obj = $raw | ConvertFrom-Json
        if ($null -eq $obj -or $null -eq $obj.PSObject.Properties['Generation']) {
            $r.Reason = 'GENERATION_STORE_MISMATCH'; return $r
        }
        $g = 0
        if (-not [int]::TryParse([string]$obj.Generation, [ref]$g) -or $g -lt 0) {
            $r.Reason = 'GENERATION_STORE_MISMATCH'; return $r
        }
        $r.Ok = $true; $r.Generation = $g; return $r
    } catch {
        $r.Reason = 'GENERATION_STORE_MISMATCH'; return $r
    }
}

function New-NextGeneration {
    <#
        取 max(store, journalMax) + 1，先持久化再返回。
        store 损坏 -> Ok=$false，禁止写入（见契约 §3.3）。
        store 落后于 journal -> 采用 journalMax+1 并修复 store，Reason=GENERATION_REPAIRED。
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [int]$JournalMax = 0
    )
    $st = Read-GenerationStore -Path $Path
    if (-not $st.Ok) {
        return [pscustomobject]@{ Ok = $false; Generation = $null; Previous = $null; Reason = $st.Reason }
    }
    $base = [Math]::Max([int]$st.Generation, [int]$JournalMax)
    $reason = ''
    if ([int]$st.Generation -lt [int]$JournalMax) { $reason = 'GENERATION_REPAIRED' }
    $next = $base + 1
    $obj = [ordered]@{ Generation = $next; UpdatedAt = (Get-UtcStamp) }
    try {
        Write-TextAtomic -Path $Path -Text ($obj | ConvertTo-Json -Compress) | Out-Null
    } catch {
        return [pscustomobject]@{ Ok = $false; Generation = $null; Previous = $st.Generation; Reason = 'GENERATION_STORE_MISMATCH' }
    }
    return [pscustomobject]@{ Ok = $true; Generation = $next; Previous = $st.Generation; Reason = $reason }
}

# ---------------------------------------------------------------- Worker 上下文

function New-WorkerCtx {
    <#
        构造 worker 上下文。用 [hashtable]::Synchronized，跨 runspace 共享时才安全
        （普通 hashtable 在并发读写下会抛 "Collection was modified" 或读脏）。
        Required 里声明的键若在 worker 内缺失，worker 必须立即失败，不允许带 null 继续跑。
    #>
    param(
        [Parameter(Mandatory)][hashtable]$Values,
        [string[]]$Required = @()
    )
    $ctx = [hashtable]::Synchronized(@{})
    foreach ($k in $Values.Keys) { $ctx[[string]$k] = $Values[$k] }
    $ctx['__Required'] = @($Required)
    return $ctx
}

function Test-WorkerCtx {
    <# 返回 @{ Ok; Missing }。只校验键是否存在，不校验值是否为 null（有些键允许为 null）。 #>
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $missing = @()
    if ($Ctx.ContainsKey('__Required')) {
        foreach ($k in @($Ctx['__Required'])) {
            if (-not $Ctx.ContainsKey([string]$k)) { $missing += [string]$k }
        }
    }
    return [pscustomobject]@{ Ok = ($missing.Count -eq 0); Missing = @($missing) }
}

# ---------------------------------------------------------------- 事务日志

function Add-JournalRecord {
    <# 追加一条事务记录并 Flush(true)。返回写入后的 Seq。失败抛异常由调用方转 JOURNAL_INTENT_FAILED。 #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][hashtable]$Record,
        [int]$Seq = -1
    )
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    if ($Seq -lt 0) {
        $prev = Read-Journal -Path $Path
        $Seq = [int]$prev.LastSeq + 1
    }
    $obj = [ordered]@{ Seq = $Seq; At = (Get-UtcStamp); AtMono = [Math]::Round((Get-MonoMs), 3) }
    foreach ($k in $Record.Keys) { $obj[$k] = $Record[$k] }

    $line = ($obj | ConvertTo-Json -Compress -Depth 6) + "`n"
    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($line)
    $fs = $null
    try {
        $fs = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
        $fs.Write($bytes, 0, $bytes.Length)
        $fs.Flush($true)
    } finally {
        if ($null -ne $fs) { $fs.Dispose() }
    }
    return $Seq
}

function Read-Journal {
    <#
        读取事务日志。
        尾部撕裂：最后一条无法解析 -> TailCorrupt=$true；加 -QuarantineTail 则把坏尾隔离到 .corrupt-<ts>
        中段损坏：非末尾记录无法解析 -> MidCorrupt=$true，IntegrityOk 由调用方判断（应禁止自动写入）
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$QuarantineTail
    )
    $res = [pscustomobject]@{
        Ok             = $false
        Records        = @()
        Count          = 0
        LastSeq        = 0
        MaxGeneration  = 0
        TailCorrupt    = $false
        MidCorrupt     = $false
        Duplicates     = @()
        Reason         = ''
    }
    if (-not (Test-Path -LiteralPath $Path)) { $res.Ok = $true; $res.Reason = 'EMPTY'; return $res }

    $lines = @()
    try { $lines = [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8) }
    catch { $res.Reason = 'READ_FAILED'; return $res }

    $validRaw = New-Object System.Collections.ArrayList
    $validObj = New-Object System.Collections.ArrayList
    $badIdx = New-Object System.Collections.ArrayList
    $lastNonEmpty = -1

    for ($i = 0; $i -lt $lines.Length; $i++) {
        if ([string]::IsNullOrWhiteSpace($lines[$i])) { continue }
        $lastNonEmpty = $i
        $obj = $null
        try { $obj = $lines[$i] | ConvertFrom-Json } catch { $obj = $null }
        if ($null -eq $obj -or $null -eq $obj.PSObject.Properties['Seq']) {
            [void]$badIdx.Add($i); continue
        }
        [void]$validRaw.Add($lines[$i])
        [void]$validObj.Add($obj)
    }

    $res.Ok = $true
    $res.Records = @($validObj)
    $res.Count = $validObj.Count

    foreach ($o in $validObj) {
        $s = 0
        if ([int]::TryParse([string]$o.Seq, [ref]$s) -and $s -gt $res.LastSeq) { $res.LastSeq = $s }
        if ($null -ne $o.PSObject.Properties['Generation']) {
            $g = 0
            if ([int]::TryParse([string]$o.Generation, [ref]$g) -and $g -gt $res.MaxGeneration) { $res.MaxGeneration = $g }
        }
    }

    if ($badIdx.Count -gt 0) {
        if ($badIdx -contains $lastNonEmpty) { $res.TailCorrupt = $true } else { $res.MidCorrupt = $true }
    }

    # 重复 DecisionId（以 BEGIN/INTENT 为准，只保留 Seq 最大者）
    $seen = @{}
    foreach ($o in $validObj) {
        if ($null -eq $o.PSObject.Properties['DecisionId']) { continue }
        $d = [string]$o.DecisionId
        if ([string]::IsNullOrWhiteSpace($d)) { continue }
        if ($seen.ContainsKey($d)) { $res.Duplicates += $d } else { $seen[$d] = [int]$o.Seq }
    }

    if ($res.TailCorrupt -and $QuarantineTail) {
        $ts = (Get-UtcStamp) -replace '[:\.]', ''
        $tailPath = $Path + '.corrupt-' + $ts
        $badText = @()
        foreach ($i in $badIdx) { $badText += $lines[$i] }
        try { Write-TextAtomic -Path $tailPath -Text (($badText -join "`n") + "`n") | Out-Null } catch { }
        try { Write-TextAtomic -Path $Path -Text ((@($validRaw) -join "`n") + "`n") | Out-Null } catch { }
        $res.Reason = 'JOURNAL_CORRUPT_TAIL'
    } elseif ($res.MidCorrupt) {
        $res.Reason = 'JOURNAL_CORRUPT_MID'
    }

    return $res
}

# ---------------------------------------------------------------- Generation 授权

function Initialize-GenerationAuthority {
    <#
        启动校验（契约 §3.3）。返回 @{ Ok; Generation; Reason; Repaired; JournalMax }。
        Ok=$false 时调用方必须禁止一切自动写入：
          GENERATION_STORE_MISMATCH —— generation.json 损坏/不可解析（S39）
          JOURNAL_MID_CORRUPT       —— 事务日志中段损坏（S36）
        store 丢失或落后于日志 -> 取 max+1 并修复 store，Reason=GENERATION_REPAIRED（S38）
    #>
    param(
        [Parameter(Mandatory)][string]$StorePath,
        [string]$JournalPath = '',
        $Arbiter = $null
    )
    $out = [pscustomobject]@{ Ok = $false; Generation = 0; Reason = ''; Repaired = $false; JournalMax = 0 }
    $block = {
        param($reason)
        if ($null -ne $Arbiter) {
            try { $Arbiter['GenerationOk'] = $false; $Arbiter['GenerationBlock'] = [string]$reason } catch {}
        }
    }
    $jmax = 0
    if (-not [string]::IsNullOrWhiteSpace($JournalPath)) {
        $jr = Read-Journal -Path $JournalPath
        if ($null -ne $jr) {
            if ([bool]$jr.MidCorrupt) { $out.Reason = 'JOURNAL_MID_CORRUPT'; & $block $out.Reason; return $out }
            $jmax = [int]$jr.MaxGeneration
        }
    }
    $out.JournalMax = $jmax
    Initialize-GenerationStore -Path $StorePath | Out-Null
    $st = Read-GenerationStore -Path $StorePath
    if (-not $st.Ok) { $out.Reason = 'GENERATION_STORE_MISMATCH'; & $block $out.Reason; return $out }
    if ([int]$st.Generation -lt $jmax) {
        # store 曾丢失：只信日志，取 journalMax+1，把 store 修回来
        $n = New-NextGeneration -Path $StorePath -JournalMax $jmax
        if (-not $n.Ok) { $out.Reason = $n.Reason; & $block $out.Reason; return $out }
        $out.Ok = $true; $out.Generation = [int]$n.Generation; $out.Repaired = $true; $out.Reason = 'GENERATION_REPAIRED'
    } else {
        $out.Ok = $true; $out.Generation = [int]$st.Generation; $out.Reason = $(if ($st.Reason -eq 'EMPTY') { 'GENERATION_STORE_NEW' } else { '' })
    }
    if ($null -ne $Arbiter) {
        try {
            $Arbiter['Generation'] = [int]$out.Generation
            $Arbiter['GenerationOk'] = [bool]$out.Ok
            $Arbiter['GenerationBlock'] = ''
            $Arbiter['JournalMax'] = $jmax
        } catch {}
    }
    return $out
}

function Request-WriteAuthorization {
    <#
        取得写入授权：分配 Generation 并先原子落盘，成功后才允许本次 PUT 使用它（契约 §3.2）。
        Ok=$false 时调用方必须放弃写入，不得带旧 Generation 硬写。
    #>
    param(
        [Parameter(Mandatory)][string]$StorePath,
        [string]$JournalPath = '',
        $Arbiter = $null
    )
    $out = [pscustomobject]@{ Ok = $false; Generation = $null; Reason = '' }
    if ($null -ne $Arbiter) {
        try {
            if ($Arbiter.ContainsKey('GenerationOk') -and -not [bool]$Arbiter['GenerationOk']) {
                $out.Reason = [string]$Arbiter['GenerationBlock']
                if ([string]::IsNullOrWhiteSpace($out.Reason)) { $out.Reason = 'GENERATION_STORE_MISMATCH' }
                return $out
            }
        } catch {}
    }
    $jmax = 0
    if (-not [string]::IsNullOrWhiteSpace($JournalPath)) {
        $jr = Read-Journal -Path $JournalPath
        if ($null -ne $jr) {
            if ([bool]$jr.MidCorrupt) { $out.Reason = 'JOURNAL_MID_CORRUPT'; return $out }
            $jmax = [int]$jr.MaxGeneration
        }
    }
    $n = New-NextGeneration -Path $StorePath -JournalMax $jmax
    if (-not $n.Ok) { $out.Reason = [string]$n.Reason; return $out }
    $out.Ok = $true; $out.Generation = [int]$n.Generation
    if ($null -ne $Arbiter) {
        try { $Arbiter['Generation'] = [int]$n.Generation; $Arbiter['JournalMax'] = $jmax } catch {}
    }
    return $out
}

Export-ModuleMember -Function `
    Get-SpecEnum, Test-SpecEnumValue, Get-ReasonInfo, Test-ReasonCode, Get-ReasonCatalog, `
    New-SpecId, Get-MonoMs, Get-UtcStamp, Write-TextAtomic, `
    Initialize-GenerationStore, Read-GenerationStore, New-NextGeneration, `
    Initialize-GenerationAuthority, Request-WriteAuthorization, `
    New-WorkerCtx, Test-WorkerCtx, `
    Add-JournalRecord, Read-Journal

#Requires -Version 5.1
<#
    BUILD_EXECUTE.ps1 — ClashAutoNode 2.6.11.0 受控构建执行脚本（待审查，未获构建授权前不得运行）

    原则：可复现、可审计、可回滚。
    本脚本只做"受控构建编排"，不自动下载/升级任何构建依赖，不修改原始 build.ps1，
    不覆盖现有 EXE，不写入生产 runtime，不启动生成的 EXE。

    退出码：
      0 = 全部前置检查通过、产物真实生成并通过内联校验
      1 = 前置检查失败（环境 / 工具身份 / 输入一致性 / 环境隔离）
      2 = 构建调用失败，或产物未真实生成（禁止退化成"复制源码后返回成功"）
      3 = 产物校验失败（版本 / 内嵌戳 / payload 哈希 / 特征 / 禁止 token；含 NOT_VERIFIED）
      4 = 审计记录未能落盘（记录可靠性失败；绝不允许在记录未写入时返回成功）

    记录：每次运行（含失败）在已验证的安全记录目录下写 BUILD_RECORD-<时间戳>-<guid>.json，
    记录的是现场采集到的实际值，不预写预期成功结果。
#>

param(
    [string]$SourceRoot = '',
    [string]$WorkRoot = '',
    [string]$RecordDir = '',
    [string]$Ps2ExeModule = '',
    [string]$BuilderScript = ''
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

# ---------------------------------------------------------------------------
# 0. 冻结常量（不可被外部参数覆盖；D2 版本分离 / D1 工具身份固定）
# ---------------------------------------------------------------------------
$script:PublicVersion = '2.6.11.0'
$script:EmbeddedStamp = '2.6.11.0-f04-5ae59e87'
$script:Ps2ExeVersion = '1.0.18'

$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not $SourceRoot)    { $SourceRoot    = Join-Path $repoRoot '14_exe_build_review\stage\release\src' }
if (-not $WorkRoot)      { $WorkRoot      = Join-Path $PSScriptRoot 'build_root' }
if (-not $RecordDir)     { $RecordDir     = Join-Path $PSScriptRoot 'records' }
if (-not $Ps2ExeModule)  { $Ps2ExeModule  = Join-Path $repoRoot '14_exe_build_review\tools\ps2exe\ps2exe.psd1' }
if (-not $BuilderScript) { $BuilderScript = Join-Path $repoRoot '14_exe_build_review\build_f04_stamped.ps1' }

# 受控探针临时目录（不使用可能被劫持的 %TEMP%）；第 1 节路径守卫阶段验证。
$script:probeDir = Join-Path $PSScriptRoot 'probe_tmp'

$exeName = 'ClashAutoNode-v2.6.11.0.exe'

# 13 个构建输入基准（与 RELEASE_PROVENANCE.md 一致；任一不符即中止）
$baseline = @(
    @{ Rel = 'ClashSpeedTest-v2.ps1'; Bytes = 325874; Sha = 'bd9eb66597e091ce50f58e1b645549b3422fe8912f0982706e229f6eb57d0632' },
    @{ Rel = 'lib\ClashApi.psm1';     Bytes = 9398;  Sha = '653654d6dcbc78f7ebdcd8d8ab1ba0cd50870939893bd4f0e36133195e265d8e' },
    @{ Rel = 'lib\Config.psm1';        Bytes = 23076; Sha = 'c82f3024ad2409eb06e70b6f0d73b9bbc1ef25c0b1fef19ba68829bfc6ba9ae9' },
    @{ Rel = 'lib\Core.psm1';          Bytes = 38841; Sha = 'c42eb9d3cd194fd14e0830f3d63fb7d8202ef0a34c0c3263dd8e3a44878f3a1e' },
    @{ Rel = 'lib\Executor.psm1';      Bytes = 16103; Sha = 'd6b87ad649c247b9ddbf3d5464fa47d996ac7b351c6ac9c2886811554948121c' },
    @{ Rel = 'lib\Guard.psm1';         Bytes = 30529; Sha = '41037a58bf253ccdcc527a328df85cbef88dcaf15b866e7f3929d95196ac6e6b' },
    @{ Rel = 'lib\Journal.psm1';       Bytes = 9012;  Sha = 'de583bf595f53cbc9cf269f96f03fd2ce934af3e65f50327e12599609db43d62' },
    @{ Rel = 'lib\Lock.psm1';         Bytes = 6828;  Sha = 'fe8ba75ed5320b556913953c3e92a6e6b35d20046a1d1b233293023388d21201' },
    @{ Rel = 'lib\Recovery.psm1';     Bytes = 15927; Sha = 'ae1e8f24efc6f0cf4c403bda7542c911e2e39981423daf2f0b175e8c077de952' },
    @{ Rel = 'lib\Selector.psm1';     Bytes = 72489; Sha = 'a1e7422a22d3d2be148c973eb68770d994f26b49f715addc6d95bfe4031b0542' },
    @{ Rel = 'lib\Spec.psm1';          Bytes = 23133; Sha = '207448a185d3b2810af3bfaa6906bee3e08e68cecca84b864187778be146a6f8' },
    @{ Rel = 'lib\SpeedMeter.ps1';     Bytes = 11598; Sha = 'caa163ce2386b81b7cd5f3d719df9b644b351df0662ea7d9d2e516c79ff12baf' },
    @{ Rel = 'tool.ico';               Bytes = 41086; Sha = 'd4515e4e93bc1791d982e164378544cbb03769b15be2ffdeccdd30acd8231cf9' }
)

# 资源分两类，严禁混入同一严格集合：
#   bodyBaseline    —— Bundle 主体主脚本 ClashSpeedTest-v2.ps1，ps2exe 打包主体，不在内嵌 payload ZIP；
#                      由 Bundle 校验单独覆盖（逐行一致性 / 版本戳 / F-04 特征）。
#   payloadBaseline —— 内嵌 payload ZIP 严格集合：11 个 lib 模块 + tool.ico，共 12 项。
# $baseline 13 项仍用于 WorkRoot 输入快照完整性校验。
$bodyBaseline = @($baseline | Where-Object { $_.Rel -eq 'ClashSpeedTest-v2.ps1' })
$payloadBaseline = @($baseline | Where-Object { $_.Rel -ne 'ClashSpeedTest-v2.ps1' })
$bodySourcePath = Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))) '14_exe_build_review\stage\release\src\ClashSpeedTest-v2.ps1'

$forbiddenTokens = @('CLASHAUTONODE_FAULT', 'CLASHAUTONODE_DEBUG', 'FAULT_INJECT', 'Mock-Controller', 'Set-MockMode')

# D1 冻结工具身份：ps2exe 1.0.18 各文件固定 SHA-256（逐项比对，不只记录）。
$toolFrozen = @{
    psd1  = '385d548833bab9599ad8f6b936f695a2f107fe172a4f9b411819223563573ba3'
    psm1  = 'e27da8205a1281e0089dbb06036eeaa9568d22c4a26edc0cff66234efe9a735b'
    ps1   = '94613e703fa2ec67a01255e5917a056a9406fd31c557685b7ae76417f706a09a'
    nupkg = '692124163d0e71262d76e2f2b2588e1661df28a8f0cf3b1725e47a957afce39f'
}
# 已审查构建脚本固定哈希（build_f04_stamped.ps1）。
$builderScriptFrozenSha = 'd2032bd606b3e19f80df05d0ddca6528d8e196b6eec6ad097e289567a453168a'

# L1 / L2 独立分层状态（PENDING 表示该层尚未完成；落盘前归一为 NOT_VERIFIED）。
$script:l1Status = 'PENDING'
$script:l2Status = 'PENDING'
# 构建子进程是否非零退出：只要为 true，整体结论绝不允许 PASS（FAIL）。
$script:buildInvocationFailed = $false

# 分层状态转换：FAIL 最高，其后 NOT_VERIFIED、PASS、PENDING。
# 转换矩阵（只允许向更确定/更严重的方向走，禁止降级）：
#   PENDING → PASS / NOT_VERIFIED / FAIL 均允许；
#   PASS    → NOT_VERIFIED / FAIL 允许；
#   NOT_VERIFIED → FAIL 允许；
#   FAIL    → 任何其它状态一律禁止。
# 权重 FAIL=3 > NOT_VERIFIED=2 > PASS=1 > PENDING=0；新状态权重不低于当前才采纳。
function Set-LayerStatus($layer, $newStatus) {
    $order = @{ 'FAIL' = 3; 'NOT_VERIFIED' = 2; 'PASS' = 1; 'PENDING' = 0 }
    $cur = if ($layer -eq 'l1') { $script:l1Status } else { $script:l2Status }
    if ($order[$newStatus] -ge $order[$cur]) {
        if ($layer -eq 'l1') { $script:l1Status = $newStatus } else { $script:l2Status = $newStatus }
    }
}

# ---------------------------------------------------------------------------
# 记录对象（现场采集，不预填成功结论）
# ---------------------------------------------------------------------------
$record = [ordered]@{
    schema            = 'clashautonode-build-record/1'
    startedAt         = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    finishedAt        = $null
    exitCode          = $null
    verdict           = 'UNKNOWN'
    host              = $env:COMPUTERNAME
    psVersion         = $PSVersionTable.PSVersion.ToString()
    psEdition         = $PSVersionTable.PSEdition
    sourceRoot        = $SourceRoot
    workRoot          = $WorkRoot
    builderScript     = $BuilderScript
    expected          = [ordered]@{
        publicVersion = $script:PublicVersion
        embeddedStamp = $script:EmbeddedStamp
        ps2exeVersion = $script:Ps2ExeVersion
    }
    tool              = $null
    inputs            = @()
    environment       = $null
    buildInvocation   = $null
    artifact          = $null
    checks            = @()
    failures          = @()
}

function Add-Check($name, $status, $detail) {
    $record.checks += [ordered]@{ name = $name; status = $status; detail = $detail }
    Write-Output ("[{0}] {1} — {2}" -f $status, $name, $detail)
}
function Add-Failure($stage, $message) {
    $record.failures += [ordered]@{ stage = $stage; message = $message; at = (Get-Date).ToString('HH:mm:ss') }
}
function Get-Sha256($path) {
    return (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLower()
}

# ---------------------------------------------------------------------------
# R6 路径安全：规范化 + 禁止位置边界比较 + 逐级祖先链接检查 + 目录树链接检查
# ---------------------------------------------------------------------------
function Test-ReparsePoint($path) {
    if (-not (Test-Path -LiteralPath $path)) { return $false }
    $i = Get-Item -LiteralPath $path -Force
    return (($i.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)
}
function Test-ForbiddenLocation($full) {
    $desktop = [Environment]::GetFolderPath('Desktop')
    $forbidden = @(
        (Join-Path $desktop 'clash测速软件'),
        (Join-Path $env:LOCALAPPDATA 'ClashAutoNode\runtime'),
        (Join-Path $env:LOCALAPPDATA 'ClashAutoNode')
    )
    foreach ($f in $forbidden) {
        $fn = $f.TrimEnd('\')
        if ($full.Equals($fn, [StringComparison]::OrdinalIgnoreCase)) { return $f }
        if ($full.StartsWith($fn + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) { return $f }
    }
    return $null
}
function Test-AncestorReparse($full) {
    $dir = $full
    while (-not [string]::IsNullOrEmpty($dir)) {
        if (Test-ReparsePoint $dir) { return $dir }
        $parent = Split-Path -Parent $dir
        if ($parent -eq $dir) { break }
        $dir = $parent
    }
    return $null
}
function Assert-SafePath($label, $path, $mustExist) {
    if ([string]::IsNullOrWhiteSpace($path)) { throw ($label + ': path empty') }
    # 绝对路径（盘符 / UNC）直接规范化；仅相对路径才拼到当前目录。5.1 的 Join-Path 不会把绝对子路径当作新根。
    if ([IO.Path]::IsPathRooted($path)) {
        $full = [IO.Path]::GetFullPath($path)
    } else {
        $full = [IO.Path]::GetFullPath((Join-Path $PWD.Path $path))
    }
    if ($mustExist -and -not (Test-Path -LiteralPath $full)) { throw ($label + ': missing ' + $full) }
    $bad = Test-ForbiddenLocation $full
    if ($bad) { throw ($label + ': resolves to forbidden location: ' + $bad) }
    $anc = Test-AncestorReparse $full
    if ($anc) { throw ($label + ': ancestor reparse point rejected: ' + $anc) }
    if (Test-ReparsePoint $full) { throw ($label + ': reparse point / symlink rejected: ' + $full) }
    return $full
}
# 递归枚举目录树（含子目录与文件），返回首个命中的链接点；枚举异常记 Incomplete，不得视为安全。
function Test-TreeReparse($root) {
    if (-not (Test-Path -LiteralPath $root)) { return @{ Hit = $null; Incomplete = $false } }
    if (Test-ReparsePoint $root) { return @{ Hit = $root; Incomplete = $false } }
    $hits = @(); $incomplete = $false
    try {
        $items = @(Get-ChildItem -LiteralPath $root -Recurse -Force -ErrorAction Stop)
        foreach ($i in $items) {
            if (($i.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { $hits += $i.FullName }
        }
    } catch {
        $incomplete = $true
    }
    return @{ Hit = if ($hits.Count -gt 0) { $hits[0] } else { $null }; Incomplete = $incomplete }
}

# ---------------------------------------------------------------------------
# 记录落盘（R1 安全回退 / R4 失败必须明确非零退出；唯一文件名避免同秒覆盖）
# ---------------------------------------------------------------------------
$script:recordDir = $null
$script:recordWriteFailed = $false

# 先验证一个预先确定的安全默认记录目录；用户目录被守卫拒绝时回退到它。
function Resolve-RecordDir($userDir) {
    $defaultDir = Join-Path $PSScriptRoot 'records'
    $safeDefault = $null
    try { $safeDefault = Assert-SafePath 'RecordDir(default)' $defaultDir $false } catch { $safeDefault = $null }

    if (-not [string]::IsNullOrWhiteSpace($userDir)) {
        try {
            return (Assert-SafePath 'RecordDir' $userDir $false)
        } catch {
            Add-Failure 'environment' ('RecordDir rejected by guard; will fall back to safe default: ' + $_.Exception.Message)
        }
    }
    if ($null -ne $safeDefault) { return $safeDefault }
    throw 'no verified safe record directory available; refusing to write to an unverified path'
}

function Save-Record($exitCode) {
    $record.finishedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $record.exitCode = $exitCode
    try {
        if ($null -eq $script:recordDir) { throw 'record directory not resolved' }
        if (-not (Test-Path -LiteralPath $script:recordDir)) { New-Item -ItemType Directory -Path $script:recordDir -Force | Out-Null }
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $json = Join-Path $script:recordDir ("BUILD_RECORD-" + $stamp + "-" + [guid]::NewGuid().ToString('N').Substring(0, 8) + ".json")
        [System.IO.File]::WriteAllText($json, ($record | ConvertTo-Json -Depth 12), (New-Object System.Text.UTF8Encoding($false)))
        return $json
    } catch {
        $script:recordWriteFailed = $true
        Write-Output ('RECORD_WRITE_FAILED: ' + $_.Exception.Message)
        return $null
    }
}

# 落盘前把当前 L1/L2 状态同步进记录；PENDING 归一为 NOT_VERIFIED，不留过期 PASS/PENDING。
function Sync-Layers {
    if ($null -eq $record.artifact) { return }
    if ($null -eq $record.artifact.identity) {
        $record.artifact.identity = [ordered]@{ status = 'NOT_VERIFIED'; extraction = 'UNRELIABLE'; layers = [ordered]@{} }
    }
    $l1 = if ($script:l1Status -eq 'PENDING') { 'NOT_VERIFIED' } else { $script:l1Status }
    $l2 = if ($script:l2Status -eq 'PENDING') { 'NOT_VERIFIED' } else { $script:l2Status }
    $record.artifact.identity.layers = [ordered]@{
        L1 = $l1
        L2 = $l2
        L3 = 'NOT_STARTED'
    }
}

# 按实际 L1/L2 分层汇总整体结论：FAIL 优先；无 FAIL 但有 NOT_VERIFIED/PENDING → NOT_VERIFIED；全 PASS → PASS。
# PENDING 绝不产生 PASS；构建子进程非零退出后整体绝不允许 PASS。
function Resolve-Verdict {
    if ($script:buildInvocationFailed) { return 'FAIL' }
    if ($script:l1Status -eq 'FAIL' -or $script:l2Status -eq 'FAIL') { return 'FAIL' }
    if ($script:l1Status -eq 'PENDING' -or $script:l1Status -eq 'NOT_VERIFIED' -or
        $script:l2Status -eq 'PENDING' -or $script:l2Status -eq 'NOT_VERIFIED') { return 'NOT_VERIFIED' }
    return 'PASS'
}

# 统一退出：先同步分层、按分层与退出码汇总 verdict 并同步 identity.status；落记录；
# 记录未成功落盘时，即使原计划码为 0 也以退出码 4 退出。
function Exit-WithCode($code) {
    Sync-Layers
    $v = Resolve-Verdict
    if ($code -eq 1 -or $code -eq 2) {
        # 前置检查 / 构建调用失败：无论分层是否完成，整体记 FAIL。
        $v = 'FAIL'
    } elseif ($code -eq 0) {
        # 退出码 0 只允许全部分层 PASS；否则兜底 FAIL。
        if ($v -ne 'PASS') { $v = 'FAIL' }
    }
    # code 3 保留 Resolve-Verdict 的 FAIL / NOT_VERIFIED 区分。
    $record.verdict = $v
    if ($null -ne $record.artifact -and $null -ne $record.artifact.identity) {
        $record.artifact.identity.status = if ($v -eq 'PASS') { 'PASS' } elseif ($v -eq 'FAIL') { 'FAIL' } else { 'NOT_VERIFIED' }
    }
    $rec = Save-Record $code
    if ($null -eq $rec) {
        Write-Output 'RECORD_WRITE_FAILED; exiting non-zero (recordability failure)'
        exit 4
    }
    Write-Output ('RECORD=' + $rec)
    exit $code
}

# ---------------------------------------------------------------------------
# 同快照探针：原始 EXE → 唯一 TEMP 探针 → 对探针算哈希/大小 → 从同一探针提取资源
# ---------------------------------------------------------------------------
function New-ProbeSnapshot($exePath) {
    $tmp = Join-Path $script:probeDir ('probe-' + [guid]::NewGuid().ToString('N') + '.exe')
    Copy-Item -LiteralPath $exePath -Destination $tmp -Force
    $bytes = (Get-Item -LiteralPath $tmp).Length
    $sha = Get-Sha256 $tmp
    return [ordered]@{ Temp = $tmp; Bytes = $bytes; Sha = $sha }
}

function Read-ExeBundle($probePath) {
    $result = [ordered]@{ Text = $null; Resource = $null; AllResources = @(); CandidateCount = 0; Status = 'UNRELIABLE'; Temp = $probePath; Error = $null }
    try {
        $asm = [Reflection.Assembly]::LoadFile($probePath)
        $names = @($asm.GetManifestResourceNames())
        $result.AllResources = $names
        $candidates = @($names | Where-Object { $_ -like '*.bundle.ps1' })
        $result.CandidateCount = $candidates.Count
        if ($candidates.Count -eq 1) {
            $res = $candidates[0]
            $result.Resource = $res
            $stream = $asm.GetManifestResourceStream($res)
            if ($null -eq $stream) { $result.Status = 'UNREADABLE'; return $result }
            $reader = New-Object IO.StreamReader($stream)
            $result.Text = $reader.ReadToEnd()
            $reader.Dispose(); $stream.Dispose()
            $result.Status = 'OK'
        } elseif ($candidates.Count -eq 0) {
            $result.Status = 'NO_CANDIDATE'
        } else {
            $result.Status = 'AMBIGUOUS'
        }
    } catch {
        $result.Status = 'EXCEPTION'
        $result.Error = $_.Exception.Message
    }
    return $result
}

# payload 解析：异常收口，不直接崩溃；返回条目映射 + 严格集合统计。
function Parse-PayloadEntries($base64) {
    $out = [ordered]@{
        Parsed = $false; Error = $null; Map = $null; Names = @()
        FileCount = 0; Duplicates = 0; DirEntries = 0; BadPath = 0
    }
    try {
        Add-Type -AssemblyName System.IO.Compression -ErrorAction SilentlyContinue
        Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
        $raw = [Convert]::FromBase64String($base64)
        $ms = New-Object IO.MemoryStream(,$raw)
        $zip = New-Object IO.Compression.ZipArchive($ms, [IO.Compression.ZipArchiveMode]::Read)
        $sha = [Security.Cryptography.SHA256]::Create()
        # 大小写敏感（Ordinal）条目映射，避免 lib/Core.psm1 与 LIB/CORE.PSM1 被视为同名。
        $out.Map = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
        try {
            foreach ($e in $zip.Entries) {
                $n = $e.FullName
                $out.Names += $n
                if ($n.EndsWith('/')) { $out.DirEntries++; continue }
                if ($out.Map.ContainsKey($n)) { $out.Duplicates++; continue }
                if ($n -match '\.\.' -or [IO.Path]::IsPathRooted($n) -or $n -match '^[A-Za-z]:') { $out.BadPath++ }
                $s = $e.Open()
                $buf = New-Object IO.MemoryStream
                try { $s.CopyTo($buf) } finally { $s.Dispose() }
                $bytes = $buf.ToArray(); $buf.Dispose()
                $h = ([BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToLower()
                $text = [System.Text.Encoding]::UTF8.GetString($bytes)
                $out.Map[$n] = [ordered]@{ Bytes = $bytes.Length; Sha = $h; Text = $text }
                $out.FileCount++
            }
        } finally { $sha.Dispose(); $zip.Dispose(); $ms.Dispose() }
        $out.Parsed = $true
    } catch {
        $out.Error = $_.Exception.Message
    }
    return $out
}

# 严格集合校验：内嵌 payload 条目必须恰好等于 12 项 payloadBaseline（11 lib 模块 + tool.ico）；
# 重复/未知/缺失/异常路径/目录条目均判不合格。主脚本是 Bundle 主体，不在此集合内。
function Test-PayloadSet($parsed) {
    $expected = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($b in $payloadBaseline) { [void]$expected.Add(($b.Rel -replace '\\', '/')) }
    $unknown = @(); $missing = @()
    foreach ($n in $parsed.Map.Keys) { if (-not $expected.Contains($n)) { $unknown += $n } }
    foreach ($k in $expected) { if (-not $parsed.Map.ContainsKey($k)) { $missing += $k } }
    $strictOk = ($parsed.Parsed -and
        $parsed.FileCount -eq $payloadBaseline.Count -and
        $parsed.Duplicates -eq 0 -and $parsed.DirEntries -eq 0 -and $parsed.BadPath -eq 0 -and
        $unknown.Count -eq 0 -and $missing.Count -eq 0)
    return [ordered]@{
        fileCount   = $parsed.FileCount
        expectedCount = $payloadBaseline.Count
        duplicates  = $parsed.Duplicates
        dirEntries  = $parsed.DirEntries
        badPath     = $parsed.BadPath
        unknown     = $unknown
        missing     = $missing
        strictOk    = $strictOk
    }
}

# Bundle 主体校验：内嵌 bundle 文本与冻结主脚本基准逐行一致性（剥离两处注入行）。
function Test-BundleBody($bundleText) {
    $r = [ordered]@{
        present = $false; sourcePath = $bodySourcePath; sourceBytes = $null; sourceSha = $null
        sourceLines = 0; bundleLines = 0; strippedLines = 0
        injectionVersionCount = 0; injectionPayloadCount = 0; stampMatch = $false
        identical = $false; match = $false; error = $null
    }
    try {
        if (-not (Test-Path -LiteralPath $bodySourcePath)) { $r.error = 'frozen body source missing: ' + $bodySourcePath; return $r }
        $body = $bodyBaseline[0]
        $srcBytes = [System.IO.File]::ReadAllBytes($bodySourcePath)
        $sha = [Security.Cryptography.SHA256]::Create()
        $srcSha = ([BitConverter]::ToString($sha.ComputeHash($srcBytes)) -replace '-', '').ToLower(); $sha.Dispose()
        $r.present = $true; $r.sourceBytes = $srcBytes.Length; $r.sourceSha = $srcSha
        if ($srcBytes.Length -ne $body.Bytes -or $srcSha -ne $body.Sha) { $r.error = 'frozen body source bytes/sha do not match baseline'; return $r }

        # 注入行必须各恰好 1 条，且为整行赋值格式；重复赋值或额外同名前缀语句不得被静默跳过。
        $verRe = '(?m)^\$script:EmbeddedLibVersion = ''[^'']*''\r?$'
        $payRe = '(?m)^\$script:EmbeddedLibPayload = ''[^'']*''\r?$'
        $r.injectionVersionCount = [regex]::Matches($bundleText, $verRe).Count
        $r.injectionPayloadCount = [regex]::Matches($bundleText, $payRe).Count
        if ($r.injectionVersionCount -ne 1) { $r.error = ('embedded version injection line count = ' + $r.injectionVersionCount + ', expected 1'); return $r }
        if ($r.injectionPayloadCount -ne 1) { $r.error = ('embedded payload injection line count = ' + $r.injectionPayloadCount + ', expected 1'); return $r }
        $stampMatch = [regex]::Match($bundleText, '(?m)^\$script:EmbeddedLibVersion = ''([^'']*)''\r?$')
        $r.stampMatch = ($stampMatch.Success -and $stampMatch.Groups[1].Value -eq $script:EmbeddedStamp)
        if (-not $r.stampMatch) { $r.error = 'embedded stamp value does not match expected'; return $r }

        $srcText = [System.IO.File]::ReadAllText($bodySourcePath)
        $srcLines = @($srcText -split "`r?`n")
        $bunLines = @($bundleText -split "`r?`n")
        $r.sourceLines = $srcLines.Count; $r.bundleLines = $bunLines.Count
        # 仅剥离经精确格式确认的两条注入行；其余所有行必须参与逐行比较。
        $isInjection = { param($line) ($line -match $verRe) -or ($line -match $payRe) }
        $a = @($srcLines | Where-Object { -not (& $isInjection $_) })
        $b = @($bunLines | Where-Object { -not (& $isInjection $_) })
        $r.strippedLines = $a.Count
        if ($a.Count -ne $b.Count) { $r.error = 'stripped line count differs: src=' + $a.Count + ' bundle=' + $b.Count; return $r }
        $diff = 0
        for ($i = 0; $i -lt $a.Count; $i++) { if ($a[$i] -cne $b[$i]) { $diff++; $r.error = ('line ' + ($i + 1) + ' differs'); break } }
        $r.identical = ($diff -eq 0); $r.match = $r.identical
    } catch { $r.error = $_.Exception.Message }
    return $r
}

# ---------------------------------------------------------------------------
# 1. 环境前置检查 + R6 路径守卫（记录目录走安全回退）
# ---------------------------------------------------------------------------
try {
    if ($PSVersionTable.PSVersion.Major -lt 5 -or ($PSVersionTable.PSVersion.Major -eq 5 -and $PSVersionTable.PSVersion.Minor -lt 1)) {
        Add-Check 'environment.psVersion' 'FAIL' ("requires 5.1, got " + $PSVersionTable.PSVersion)
        Add-Failure 'environment' 'PowerShell 5.1 required'
        Exit-WithCode 1
    }
    Add-Check 'environment.psVersion' 'PASS' ($PSVersionTable.PSVersion.ToString())

    # 记录目录先行解析并落定；守卫失败回退安全默认目录，绝不向被拒绝路径写入。
    $script:recordDir = Resolve-RecordDir $RecordDir
    $record.recordDir = $script:recordDir

    # 探针临时目录纳入 R6 守卫：规范化、禁止位置、祖先/目标链接点一并检查。
    $script:probeDir = Assert-SafePath 'ProbeDir' $script:probeDir $false
    if (-not (Test-Path -LiteralPath $script:probeDir)) { New-Item -ItemType Directory -Path $script:probeDir -Force | Out-Null }

    $SourceRoot    = Assert-SafePath 'SourceRoot'    $SourceRoot    $true
    $WorkRoot      = Assert-SafePath 'WorkRoot'      $WorkRoot      $false
    $BuilderScript = Assert-SafePath 'BuilderScript' $BuilderScript $true
    $Ps2ExeModule  = Assert-SafePath 'Ps2ExeModule'  $Ps2ExeModule  $true
    # 规范化完成后，记录实际使用的绝对路径（而非入参原值）。
    $record.sourceRoot    = $SourceRoot
    $record.workRoot      = $WorkRoot
    $record.builderScript  = $BuilderScript
    Add-Check 'environment.pathGuard' 'PASS' 'all paths outside production/runtime; ancestors and targets are not reparse points'
} catch {
    Add-Failure 'environment' $_.Exception.Message
    Exit-WithCode 1
}

# ---------------------------------------------------------------------------
# 2. 工具与构建脚本身份固定：版本 + 隔离边界 + 命令来源强制验证 + 逐项冻结哈希比对
# ---------------------------------------------------------------------------
function Confirm-ToolIdentity {
    if (-not (Test-Path -LiteralPath $Ps2ExeModule)) { throw 'isolated ps2exe module missing: ' + $Ps2ExeModule }
    Import-Module $Ps2ExeModule -Force -ErrorAction Stop
    $mod = Get-Module ps2exe
    if ($null -eq $mod) { throw 'Get-Module ps2exe returned null' }

    $modBase = [IO.Path]::GetFullPath($mod.ModuleBase)
    $isolatedRoot = [IO.Path]::GetFullPath((Join-Path $repoRoot '14_exe_build_review\tools\ps2exe'))
    $isoPrefix = $isolatedRoot.TrimEnd('\') + [IO.Path]::DirectorySeparatorChar
    $isIsolated = $modBase.Equals($isolatedRoot, [StringComparison]::OrdinalIgnoreCase) -or
                  $modBase.StartsWith($isoPrefix, [StringComparison]::OrdinalIgnoreCase)
    if (-not $isIsolated) { throw ('module base outside isolated root: ' + $modBase) }
    if ($mod.Version.ToString() -ne $script:Ps2ExeVersion) { throw ('ps2exe version mismatch: expected ' + $script:Ps2ExeVersion + ', got ' + $mod.Version) }

    # 命令来源强制验证：以命令绑定的 Module 对象为准（不把 $cmd.Source 当作文件路径）。
    $cmd = Get-Command Invoke-PS2EXE -ErrorAction SilentlyContinue
    if ($null -eq $cmd) { throw 'Invoke-PS2EXE not found after isolated import' }
    $cmdMod = $cmd.Module
    if ($null -eq $cmdMod) { throw 'Invoke-PS2EXE has no bound module; isolated module not proven' }
    if ($cmdMod.Name -ne $mod.Name) { throw ('command module does not match isolated module: cmdModule=' + $cmdMod.Name + ' expected=' + $mod.Name) }
    $cmdModBase = [IO.Path]::GetFullPath($cmdMod.ModuleBase)
    $modBaseCmp = $modBase.TrimEnd('\')
    # 命令绑定模块的 ModuleBase 必须与本次 Import-Module 得到的模块完全对应，
    # 不接受仅同名或仅路径前缀落在隔离目录内的其它模块。
    if (-not $cmdModBase.Equals($modBaseCmp, [StringComparison]::OrdinalIgnoreCase)) {
        throw ('command module base does not match loaded module: cmdModuleBase=' + $cmdModBase + ' moduleBase=' + $modBaseCmp)
    }
    # 同名命令冲突：除当前隔离模块提供的命令外，不得存在其他来源。
    $allCmds = @(Get-Command Invoke-PS2EXE -All -ErrorAction SilentlyContinue)
    $others = @($allCmds | Where-Object { $null -ne $_.Module -and $_.Module.Name -ne $mod.Name })
    if ($others.Count -gt 0) { throw ('ambiguous Invoke-PS2EXE providers: ' + (($others | ForEach-Object { $_.Module.Name + ':' + $_.Source }) -join ';')) }

    $psd1Hash  = Get-Sha256 $Ps2ExeModule
    $psm1Path  = Join-Path $modBase 'ps2exe.psm1'
    $ps1Path   = Join-Path $modBase 'ps2exe.ps1'
    $nupkgPath = Join-Path $repoRoot '14_exe_build_review\tools\packages\ps2exe.1.0.18.nupkg'
    $psm1Hash  = if (Test-Path $psm1Path)   { Get-Sha256 $psm1Path }  else { 'MISSING' }
    $ps1Hash   = if (Test-Path $ps1Path)    { Get-Sha256 $ps1Path }   else { 'MISSING' }
    $nupkgHash = if (Test-Path $nupkgPath)  { Get-Sha256 $nupkgPath } else { 'MISSING' }

    $hashMismatch = @()
    if ($psd1Hash  -ne $toolFrozen.psd1)  { $hashMismatch += 'psd1' }
    if ($psm1Hash  -ne $toolFrozen.psm1)  { $hashMismatch += 'psm1' }
    if ($ps1Hash   -ne $toolFrozen.ps1)   { $hashMismatch += 'ps1' }
    if ($nupkgHash -ne $toolFrozen.nupkg) { $hashMismatch += 'nupkg' }
    if ($hashMismatch.Count -gt 0) { throw ('frozen tool hash mismatch: ' + ($hashMismatch -join ',')) }

    $builderHash = Get-Sha256 $BuilderScript
    if ($builderHash -ne $builderScriptFrozenSha) { throw 'builder script sha256 does not match reviewed frozen version' }

    return [ordered]@{
        version       = $mod.Version.ToString()
        moduleBase    = $modBase
        command       = $cmd.Name
        commandType   = $cmd.CommandType.ToString()
        commandModule = $cmdMod.Name
        commandModuleBase = $cmdModBase
        commandSource = $cmd.Source
        psd1Path      = $Ps2ExeModule
        psd1Sha256    = $psd1Hash
        psm1Sha256    = $psm1Hash
        ps1Sha256     = $ps1Hash
        nupkgSha256   = $nupkgHash
        isolated      = $true
        builderScriptSha256 = $builderHash
    }
}

try {
    $record.tool = Confirm-ToolIdentity
    $record.builderScriptSha256 = $record.tool.builderScriptSha256
    Add-Check 'tool.ps2exe' 'PASS' ($record.tool.version + ' @ ' + $record.tool.moduleBase + ' cmd=' + $record.tool.command + ' module=' + $record.tool.commandModule)
    Add-Check 'tool.frozenHashes' 'PASS' 'ps2exe files + builder script match frozen hashes'
} catch {
    Add-Check 'tool.ps2exe' 'FAIL' $_.Exception.Message
    Add-Failure 'tool' $_.Exception.Message
    Exit-WithCode 1
}

# ---------------------------------------------------------------------------
# 3. 输入一致性：首次基准校验 → 二次读取建快照 → 快照再次对基准复核
# ---------------------------------------------------------------------------
$script:snapshot = @{}
try {
    $inputFail = 0
    foreach ($b in $baseline) {
        $p = Join-Path $SourceRoot $b.Rel
        if (-not (Test-Path -LiteralPath $p)) {
            $record.inputs += [ordered]@{ rel = $b.Rel; exists = $false; actualBytes = $null; actualSha = $null; match = $false }
            Add-Check ('input.' + $b.Rel) 'FAIL' 'missing'
            $inputFail++; continue
        }
        $bytes = (Get-Item -LiteralPath $p).Length
        $sha = Get-Sha256 $p
        $match = ($bytes -eq $b.Bytes -and $sha -eq $b.Sha)
        $record.inputs += [ordered]@{ rel = $b.Rel; exists = $true; actualBytes = $bytes; expectedBytes = $b.Bytes; actualSha = $sha; expectedSha = $b.Sha; match = $match }
        if (-not $match) { $inputFail++; Add-Check ('input.' + $b.Rel) 'FAIL' 'bytes/sha mismatch' }
        else { Add-Check ('input.' + $b.Rel) 'PASS' ($bytes.ToString() + ' B') }
    }
    if ($inputFail -gt 0) {
        Add-Failure 'inputs' ($inputFail.ToString() + ' input file(s) mismatch')
        Exit-WithCode 1
    }
    Add-Check 'inputs.all' 'PASS' '13/13 match frozen baseline'

    # 二次读取创建快照；建快照后再次逐项对冻结基准复核，防止两次读取之间文件被替换。
    $snapFail = 0
    foreach ($b in $baseline) {
        $p = Join-Path $SourceRoot $b.Rel
        $bytes = (Get-Item -LiteralPath $p).Length
        $sha = Get-Sha256 $p
        if ($bytes -ne $b.Bytes -or $sha -ne $b.Sha) { $snapFail++; continue }
        $script:snapshot[$b.Rel] = @{ Bytes = $bytes; Sha = $sha }
    }
    if ($snapFail -gt 0) {
        Add-Check 'snapshot.baselineRecheck' 'FAIL' ($snapFail.ToString() + ' file(s) changed between reads')
        Add-Failure 'inputs' 'snapshot baseline recheck failed'
        Exit-WithCode 1
    }
    Add-Check 'snapshot.first' 'PASS' '13 inputs snapshotted and re-checked against baseline'
} catch {
    Add-Failure 'inputs' $_.Exception.Message
    Exit-WithCode 1
}

# 复核目录副本与快照一致（postCopy / preInvoke，针对实际交给构建的 WorkRoot）。
function Confirm-CopiesMatchSnapshot($workDir) {
    $changed = @()
    foreach ($b in $baseline) {
        $p = Join-Path $workDir $b.Rel
        if (-not (Test-Path -LiteralPath $p)) { $changed += ($b.Rel + ' [copy missing]'); continue }
        $bytes = (Get-Item -LiteralPath $p).Length
        $sha = Get-Sha256 $p
        $s = $script:snapshot[$b.Rel]
        if ($null -eq $s -or $bytes -ne $s.Bytes -or $sha -ne $s.Sha) { $changed += $b.Rel }
    }
    return $changed
}

# 目录/文件集合纯判定（无文件系统依赖，可被自测直接调用同一函数体）：
# 比对预期与实际的文件、目录集合（Ordinal 大小写敏感），返回问题列表。
function Test-WorkRootDirSets($expectedFiles, $expectedDirs, $actualFiles, $actualDirs) {
    $problems = @()
    foreach ($n in $actualFiles)  { if (-not $expectedFiles.Contains($n))  { $problems += ('unregistered file: ' + $n) } }
    foreach ($k in $expectedFiles){ if (-not $actualFiles.Contains($k))   { $problems += ('missing file: ' + $k) } }
    foreach ($n in $actualDirs)   { if (-not $expectedDirs.Contains($n))  { $problems += ('unregistered directory: ' + $n) } }
    foreach ($k in $expectedDirs) { if (-not $actualDirs.Contains($k))    { $problems += ('missing directory: ' + $k) } }
    return $problems
}

# preInvoke 全目录结构复核：全树链接点 + 精确文件清单 + 精确目录清单 + 文件与父目录链接检查。
# 不只证明 13 个文件哈希正确，还要证明实际构建目录符合冻结结构（无未登记文件/目录，也不缺目录）。
function Confirm-WorkRootStructure($workDir) {
    $problems = @()
    $tree = Test-TreeReparse $workDir
    if ($tree.Incomplete) { $problems += 'TREE_SCAN_INCOMPLETE: workRoot cannot be fully enumerated' }
    if ($tree.Hit) { $problems += ('reparse point inside workRoot: ' + $tree.Hit) }

    # 预期文件集合（Ordinal 大小写敏感）。
    $expectedFiles = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    # 预期目录集合：由每个输入相对路径的父目录推导（如 lib/）。
    $expectedDirs = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($b in $baseline) {
        $rel = ($b.Rel -replace '\\', '/')
        [void]$expectedFiles.Add($rel)
        $parent = Split-Path -Parent $rel
        if (-not [string]::IsNullOrEmpty($parent)) { [void]$expectedDirs.Add(($parent -replace '\\', '/') + '/') }
    }

    $actualFiles = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    $actualDirs = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    try {
        $items = @(Get-ChildItem -LiteralPath $workDir -Recurse -Force -ErrorAction Stop)
    } catch {
        return @('TREE_SCAN_INCOMPLETE: workRoot enumeration error: ' + $_.Exception.Message)
    }
    foreach ($i in $items) {
        $rel = $i.FullName.Substring($workDir.TrimEnd('\').Length + 1) -replace '\\', '/'
        if (($i.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { $problems += ('reparse point item: ' + $rel) }
        if ($i.PSIsContainer) {
            [void]$actualDirs.Add($rel.TrimEnd('/') + '/')
        } else {
            [void]$actualFiles.Add($rel)
            # 文件父目录逐级链接检查。
            $anc = Test-AncestorReparse $i.FullName
            if ($anc) { $problems += ('ancestor reparse point for ' + $rel + ': ' + $anc) }
        }
    }
    # 集合比对交给纯判定函数（与自测共用同一函数体）。
    $problems += (Test-WorkRootDirSets $expectedFiles $expectedDirs $actualFiles $actualDirs)
    return $problems
}

# ---------------------------------------------------------------------------
# 4. 环境隔离：只读探针旧 EXE 与 runtime，不覆盖、不写入
# ---------------------------------------------------------------------------
try {
    $probe = [ordered]@{ oldExe = $null; runtimeDirs = @() }
    $desktop = [Environment]::GetFolderPath('Desktop')
    $oldExe = Join-Path $desktop ('clash测速软件\' + $exeName)
    if (Test-Path -LiteralPath $oldExe) {
        $probe.oldExe = [ordered]@{ path = $oldExe; bytes = (Get-Item $oldExe).Length; sha256 = Get-Sha256 $oldExe; action = 'PROBE_ONLY' }
    } else {
        $probe.oldExe = [ordered]@{ path = $oldExe; exists = $false; action = 'PROBE_ONLY' }
    }
    $runtimeBase = Join-Path $env:LOCALAPPDATA 'ClashAutoNode\runtime'
    if (Test-Path -LiteralPath $runtimeBase) {
        $probe.runtimeDirs = @(Get-ChildItem -LiteralPath $runtimeBase -Directory | ForEach-Object { $_.Name })
    }
    $record.environment = $probe
    Add-Check 'isolation.productionProbe' 'PASS' ('old exe probed only; runtime dirs: ' + ($probe.runtimeDirs -join ','))
} catch {
    Add-Failure 'isolation' $_.Exception.Message
    Exit-WithCode 1
}

# ---------------------------------------------------------------------------
# 5. 准备 WorkRoot：不存在则创建；已存在且为空则用；已存在且非空则停止，不自动删除；
#    目录树内任何链接点都拒绝。
# ---------------------------------------------------------------------------
try {
    $buildDir = [IO.Path]::GetFullPath($PSScriptRoot).TrimEnd('\')
    $workFull = [IO.Path]::GetFullPath($WorkRoot)
    $parentPrefix = $buildDir + [IO.Path]::DirectorySeparatorChar
    if (-not $workFull.StartsWith($parentPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw ('WorkRoot outside build dir: ' + $workFull)
    }
    if ([IO.Path]::GetFileName($workFull.TrimEnd('\')) -ne 'build_root') {
        throw ('WorkRoot directory name must be exactly build_root, got: ' + $workFull)
    }

    # R1：复制前再次确认 SourceRoot 相对快照未被替换。
    $srcChanged = @()
    foreach ($b in $baseline) {
        $p = Join-Path $SourceRoot $b.Rel
        $bytes = (Get-Item -LiteralPath $p).Length; $sha = Get-Sha256 $p
        $s = $script:snapshot[$b.Rel]
        if ($null -eq $s -or $bytes -ne $s.Bytes -or $sha -ne $s.Sha) { $srcChanged += $b.Rel }
    }
    if ($srcChanged.Count -gt 0) {
        Add-Check 'snapshot.preCopy' 'FAIL' ($srcChanged -join ',')
        Add-Failure 'inputs' 'changed between first check and copy'
        Exit-WithCode 1
    }
    Add-Check 'snapshot.preCopy' 'PASS' '13/13 unchanged before copy'

    # WorkRoot 策略：禁止脚本自行递归删除已有内容；非空即停止，清理由人工回滚流程处理。
    if (Test-Path -LiteralPath $workFull) {
        $tree = Test-TreeReparse $workFull
        if ($tree.Incomplete) { throw 'TREE_SCAN_INCOMPLETE: cannot fully enumerate workRoot; refusing to treat it as safe' }
        if ($tree.Hit) { throw ('reparse point inside workRoot rejected: ' + $tree.Hit) }
        $existing = @(Get-ChildItem -LiteralPath $workFull -Recurse -Force -ErrorAction Stop)
        if ($existing.Count -gt 0) {
            Add-Check 'workRoot.nonEmpty' 'FAIL' ('workRoot already contains ' + $existing.Count + ' item(s); refuse to auto-delete')
            Add-Failure 'workRoot' 'non-empty workRoot; manual rollback required'
            Exit-WithCode 1
        }
        Add-Check 'workRoot.existingEmpty' 'PASS' 'existing workRoot is empty, reuse allowed'
    } else {
        New-Item -ItemType Directory -Path $workFull -Force | Out-Null
        Add-Check 'workRoot.created' 'PASS' 'workRoot created'
    }

    foreach ($b in $baseline) {
        $src = Join-Path $SourceRoot $b.Rel
        $dst = Join-Path $workFull $b.Rel
        $dstDir = Split-Path -Parent $dst
        # 目标子目录逐级祖先链接守卫；不得通过新建目录顺入外部链接位置。
        $ancDst = Test-AncestorReparse $dstDir
        if ($ancDst) { throw ('target ancestor reparse point rejected: ' + $ancDst) }
        if (-not (Test-Path -LiteralPath $dstDir)) { New-Item -ItemType Directory -Path $dstDir -Force | Out-Null }
        if (Test-ReparsePoint $dstDir) { throw ('target directory reparse point rejected: ' + $dstDir) }
        Copy-Item -LiteralPath $src -Destination $dst -Force
        if (Test-ReparsePoint $dst) { throw ('copied file reparse point rejected: ' + $dst) }
        # 副本置只读，降低构建期间被外部进程替换的风险（不影响构建脚本读取）。
        (Get-Item -LiteralPath $dst).IsReadOnly = $true
    }

    # 复制后复核 WorkRoot 副本与快照一致。
    $copied = Confirm-CopiesMatchSnapshot $workFull
    if ($copied.Count -gt 0) {
        Add-Check 'snapshot.postCopy' 'FAIL' ($copied -join ',')
        Add-Failure 'inputs' 'copies mismatch snapshot after copy'
        Exit-WithCode 1
    }
    Add-Check 'snapshot.postCopy' 'PASS' '13/13 copies match snapshot'
    Add-Check 'workRoot.populate' 'PASS' ('13 inputs copied to ' + $workFull)
} catch {
    Add-Failure 'workRoot' $_.Exception.Message
    Exit-WithCode 1
}

# ---------------------------------------------------------------------------
# 6. 调用构建（子进程 5.1）。不以副本脚本自身退出码单独定论，以产物为准。
# ---------------------------------------------------------------------------
$exePath = Join-Path $WorkRoot $exeName
$stagePath = Join-Path $WorkRoot ($exeName + '.staging.exe')
try {
    # R1：调用前复核实际交给构建的 WorkRoot 副本（而非 SourceRoot）与快照一致。
    $preInvoke = Confirm-CopiesMatchSnapshot $WorkRoot
    if ($preInvoke.Count -gt 0) {
        Add-Check 'snapshot.preInvoke' 'FAIL' ($preInvoke -join ',')
        Add-Failure 'inputs' 'workRoot copies changed before builder invoke'
        Exit-WithCode 1
    }
    Add-Check 'snapshot.preInvoke' 'PASS' '13/13 workRoot copies unchanged before invoke'

    # 调用前最后一道目录安全闸门：全树链接点 + 精确文件/目录清单 + 文件与父目录链接检查。
    $structProblems = Confirm-WorkRootStructure $WorkRoot
    if ($structProblems.Count -gt 0) {
        Add-Check 'workRoot.structure' 'FAIL' ($structProblems -join '; ')
        Add-Failure 'workRoot' 'workRoot structure/link check failed before invoke'
        Exit-WithCode 1
    }
    Add-Check 'workRoot.structure' 'PASS' 'workRoot tree clean; exact 13-entry frozen structure verified before invoke'

    # 子进程会重新加载工具：调用前再次核对工具四文件 + 构建脚本冻结哈希，封堵时间窗口替换。
    $recheck = Confirm-ToolIdentity
    $record.tool = $recheck
    $record.builderScriptSha256 = $recheck.builderScriptSha256
    Add-Check 'tool.preInvokeRecheck' 'PASS' 'tool files and builder script re-verified before subprocess invoke'

    $ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argLine = '-NoProfile -ExecutionPolicy Bypass -File "' + $BuilderScript + '" -Root "' + $WorkRoot + '" -Ps2ExeModule "' + $Ps2ExeModule + '"'
    $proc = Start-Process -FilePath $ps51 -ArgumentList $argLine -NoNewWindow -Wait -PassThru -RedirectStandardOutput (Join-Path $WorkRoot 'builder.stdout.log') -RedirectStandardError (Join-Path $WorkRoot 'builder.stderr.log')
    $record.buildInvocation = [ordered]@{
        command     = $ps51 + ' ' + $argLine
        exitCode    = $proc.ExitCode
        stdoutLog   = Join-Path $WorkRoot 'builder.stdout.log'
        stderrLog   = Join-Path $WorkRoot 'builder.stderr.log'
        startedAt   = $record.startedAt
    }
    # 子进程退出码如实记录：非 0 不记 PASS，并置构建失败标志——最终整体结论绝不允许 PASS。
    if ($proc.ExitCode -eq 0) {
        Add-Check 'build.invoke' 'PASS' 'builder exited 0'
    } else {
        $script:buildInvocationFailed = $true
        Add-Check 'build.invoke' 'FAIL' ('builder exited ' + $proc.ExitCode)
        Add-Failure 'build' ('builder subprocess exit code ' + $proc.ExitCode)
    }
} catch {
    Add-Failure 'build' $_.Exception.Message
    Exit-WithCode 2
}

# ---------------------------------------------------------------------------
# 7. 产物完整性（L1 基础）：EXE 真实存在、非零、staging 无残留；同快照探针
# ---------------------------------------------------------------------------
$probeSnap = $null
try {
    if (-not (Test-Path -LiteralPath $exePath)) {
        $detail = 'EXE not produced after builder exit ' + $proc.ExitCode
        if (Test-Path -LiteralPath $stagePath) { $detail += '; staging kept but not promoted' }
        Set-LayerStatus 'l1' 'FAIL'
        Add-Check 'artifact.exists' 'FAIL' $detail
        Add-Failure 'artifact' 'EXE missing (not treated as success)'
        Exit-WithCode 2
    }
    # 统一同快照：复制到唯一受控探针后，哈希/大小/资源提取都来自这一份字节。
    $probeSnap = New-ProbeSnapshot $exePath
    if ($probeSnap.Bytes -le 0) {
        Set-LayerStatus 'l1' 'FAIL'
        Add-Check 'artifact.size' 'FAIL' 'EXE zero bytes'
        Add-Failure 'artifact' 'EXE zero bytes'
        if (Test-Path -LiteralPath $probeSnap.Temp) { try { Remove-Item -LiteralPath $probeSnap.Temp -Force -ErrorAction SilentlyContinue } catch {} }
        Exit-WithCode 2
    }
    if (Test-Path -LiteralPath $stagePath) {
        Set-LayerStatus 'l1' 'FAIL'
        Add-Check 'artifact.stagingClean' 'FAIL' 'staging residual after promotion'
        Add-Failure 'artifact' 'staging residual'
        if (Test-Path -LiteralPath $probeSnap.Temp) { try { Remove-Item -LiteralPath $probeSnap.Temp -Force -ErrorAction SilentlyContinue } catch {} }
        Exit-WithCode 2
    }
    $record.artifact = [ordered]@{
        path = $exePath; bytes = $probeSnap.Bytes; sha256 = $probeSnap.Sha
        identity = [ordered]@{ status = 'NOT_VERIFIED'; extraction = 'UNRELIABLE'; layers = [ordered]@{} }
    }
    Add-Check 'artifact.exists' 'PASS' ($probeSnap.Bytes.ToString() + ' B')
    Add-Check 'artifact.sha256' 'PASS' $probeSnap.Sha
} catch {
    Add-Failure 'artifact' $_.Exception.Message
    if ($null -ne $probeSnap -and (Test-Path -LiteralPath $probeSnap.Temp)) {
        try { Remove-Item -LiteralPath $probeSnap.Temp -Force -ErrorAction SilentlyContinue } catch {}
    }
    Exit-WithCode 2
}

# ---------------------------------------------------------------------------
# 8. 产物内联校验（L2）：资源身份 / 版本戳 / payload 严格集合 / 特征 / 禁止 token
# ---------------------------------------------------------------------------
try {
    $bundle = Read-ExeBundle $probeSnap.Temp
    $record.artifact.identity.resourceAllResources = $bundle.AllResources
    $record.artifact.identity.resourceCandidateCount = $bundle.CandidateCount
    $record.artifact.identity.resourceSelected = $bundle.Resource

    if ($bundle.Status -ne 'OK') {
        # R2：资源无法提取 / 歧义 / 不可读 / 读取异常 → NOT_VERIFIED，不判完整通过。
        $record.artifact.identity.status = 'NOT_VERIFIED'
        $record.verdict = 'NOT_VERIFIED'
        Set-LayerStatus 'l2' 'NOT_VERIFIED'
        Add-Check 'artifact.bundle' 'NOT_VERIFIED' ('embedded resource status=' + $bundle.Status)
        Add-Failure 'verify' ('embedded identity NOT VERIFIED: ' + $bundle.Status)
        Exit-WithCode 3
    }
    $record.artifact.identity.extraction = 'OK'

    # 8.1 版本一致性（L1 项：FileVersion / ProductVersion；L1 全部通过后才置 PASS）
    $vi = (Get-Item -LiteralPath $probeSnap.Temp).VersionInfo
    $fileVer = $vi.FileVersion
    $prodVer = $vi.ProductVersion
    $verOk = ($fileVer -eq $script:PublicVersion -and $prodVer -eq $script:PublicVersion)
    $record.artifact.versionInfo = [ordered]@{ fileVersion = $fileVer; productVersion = $prodVer; embeddedStamp = $null; expected = $script:PublicVersion }
    if (-not $verOk) {
        Set-LayerStatus 'l1' 'FAIL'
        Add-Check 'verify.publicVersion' 'FAIL' ("file=$fileVer product=$prodVer")
        Add-Failure 'verify' 'public version mismatch'
        Exit-WithCode 3
    }
        Set-LayerStatus 'l1' 'PASS'
    Add-Check 'verify.publicVersion' 'PASS' ("file=$fileVer product=$prodVer")

    # 8.2 内嵌戳（L2 项）
    $verLine = [regex]::Match($bundle.Text, "(?m)^\`$script:EmbeddedLibVersion = '([^']*)'")
    $actualStamp = if ($verLine.Success) { $verLine.Groups[1].Value } else { $null }
    $record.artifact.versionInfo.embeddedStamp = $actualStamp
    if ($actualStamp -ne $script:EmbeddedStamp) {
        Set-LayerStatus 'l2' 'FAIL'
        Add-Check 'verify.embeddedStamp' 'FAIL' ("actual=" + $actualStamp)
        Add-Failure 'verify' 'embedded stamp mismatch'
        Exit-WithCode 3
    }
    Add-Check 'verify.embeddedStamp' 'PASS' $actualStamp

    # 8.2b Bundle 主体一致性（L2）：内嵌 bundle 文本与冻结主脚本基准逐行比对（剥离两处注入行）。
    $bodyCheck = Test-BundleBody $bundle.Text
    $record.artifact.bundleBody = $bodyCheck
    if (-not $bodyCheck.present) {
        Set-LayerStatus 'l2' 'NOT_VERIFIED'
        Add-Check 'verify.bundleBody' 'NOT_VERIFIED' $bodyCheck.error
        Add-Failure 'verify' ('bundle body NOT VERIFIED: ' + $bodyCheck.error)
        Exit-WithCode 3
    } elseif (-not $bodyCheck.match) {
        Set-LayerStatus 'l2' 'FAIL'
        Add-Check 'verify.bundleBody' 'FAIL' $bodyCheck.error
        Add-Failure 'verify' ('bundle body mismatch: ' + $bodyCheck.error)
        Exit-WithCode 3
    }
    Add-Check 'verify.bundleBody' 'PASS' ('identical to frozen body; ' + $bodyCheck.strippedLines + ' lines; source ' + $bodyCheck.sourceBytes + ' B')

    # 8.3 payload 回解：严格 12 项集合（11 lib 模块 + tool.ico）+ 逐项字节/哈希（L2 项）
    $payloadLine = [regex]::Match($bundle.Text, "(?m)^\`$script:EmbeddedLibPayload = '([^']*)'")
    if (-not $payloadLine.Success) {
        Set-LayerStatus 'l2' 'FAIL'
        Add-Check 'verify.payload' 'FAIL' 'payload marker missing'
        Add-Failure 'verify' 'payload missing'
        Exit-WithCode 3
    }
    $parsed = Parse-PayloadEntries $payloadLine.Groups[1].Value
    if (-not $parsed.Parsed) {
        Set-LayerStatus 'l2' 'NOT_VERIFIED'
        Add-Check 'verify.payload' 'NOT_VERIFIED' ('payload zip unparseable: ' + $parsed.Error)
        Add-Failure 'verify' 'payload NOT VERIFIED: unparseable zip'
        Exit-WithCode 3
    }
    $set = Test-PayloadSet $parsed
    $record.artifact.payloadSet = [ordered]@{
        fileCount = $set.fileCount; expectedCount = $set.expectedCount
        duplicates = $set.duplicates; dirEntries = $set.dirEntries; badPath = $set.badPath
        unknown = $set.unknown; missing = $set.missing; strictOk = $set.strictOk
    }
    if (-not $set.strictOk) {
        Set-LayerStatus 'l2' 'FAIL'
        Add-Check 'verify.payloadSet' 'FAIL' ('duplicates=' + $set.duplicates + ' dirEntries=' + $set.dirEntries + ' badPath=' + $set.badPath + ' unknown=' + ($set.unknown -join ',') + ' missing=' + ($set.missing -join ','))
        Add-Failure 'verify' 'payload entry set not exact 13-item baseline'
        Exit-WithCode 3
    }

    $entries = $parsed.Map
    $payloadFail = 0
    $entryRecords = @()
    foreach ($b in $payloadBaseline) {
        $zipRel = ($b.Rel -replace '\\', '/')
        $e = $entries[$zipRel]
        if ($null -eq $e) { $entryRecords += [ordered]@{ rel = $zipRel; present = $false; match = $false }; $payloadFail++; continue }
        $ok = ($e.Bytes -eq $b.Bytes -and $e.Sha -eq $b.Sha)
        $entryRecords += [ordered]@{ rel = $zipRel; present = $true; bytes = $e.Bytes; sha = $e.Sha; match = $ok }
        if (-not $ok) { $payloadFail++ }
    }
    $record.artifact.entries = $entryRecords
    if ($payloadFail -gt 0) {
        Set-LayerStatus 'l2' 'FAIL'
        Add-Check 'verify.payloadEntries' 'FAIL' ($payloadFail.ToString() + ' entry/entries mismatch')
        Add-Failure 'verify' 'payload entry mismatch'
        Exit-WithCode 3
    }
    Add-Check 'verify.payloadEntries' 'PASS' '12/12 payload entries match baseline; entry set exact'

    # R2 三方对照：冻结基线 ↔ 首次输入快照 ↔ 内嵌 bundle 条目。
    $snapshotMatch = $true
    foreach ($b in $baseline) {
        $s = $script:snapshot[$b.Rel]
        if ($null -eq $s -or $s.Bytes -ne $b.Bytes -or $s.Sha -ne $b.Sha) { $snapshotMatch = $false }
    }
    $embeddedMatch = ($payloadFail -eq 0)
    $identityPass = ($snapshotMatch -and $embeddedMatch)
    if (-not $identityPass) {
        Set-LayerStatus 'l2' 'FAIL'
        Add-Check 'verify.identity' 'FAIL' 'three-way identity mismatch'
        Add-Failure 'verify' 'embedded identity mismatch'
        Exit-WithCode 3
    }
    Add-Check 'verify.identity' 'PASS' 'snapshot 13/13 agree; embedded payload 12/12 agree; L3 NOT_STARTED'

    # 8.4 F-04 特征保留（L2 项，在 bundle 主脚本文本上计数）
    $feat = [ordered]@{}
    foreach ($k in 'New-RemedialDecisionId', '$lastSwitchDecisionId', 'RelationKind', 'RMY-') {
        $feat[$k] = ([regex]::Matches($bundle.Text, [regex]::Escape($k))).Count
    }
    $featOk = ($feat['New-RemedialDecisionId'] -ge 1 -and $feat['$lastSwitchDecisionId'] -ge 1 -and $feat['RelationKind'] -ge 1 -and $feat['RMY-'] -ge 1)
    $record.artifact.features = $feat
    if (-not $featOk) {
        Set-LayerStatus 'l2' 'FAIL'
        Add-Check 'verify.f04Features' 'FAIL' ($feat | ConvertTo-Json -Compress)
        Add-Failure 'verify' 'F-04 features missing'
        Exit-WithCode 3
    }
    Add-Check 'verify.f04Features' 'PASS' ($feat | ConvertTo-Json -Compress)

    # 8.5 禁止 token：bundle 主体文本 + 解码后 12 项 payload 文件内容逐项扫描（不匹配 Base64 文本）。
    $tok = [ordered]@{}
    $tokFail = 0
    foreach ($t in $forbiddenTokens) {
        $bodyCount = ([regex]::Matches($bundle.Text, [regex]::Escape($t))).Count
        $hits = @()
        foreach ($b in $payloadBaseline) {
            $zipRel = ($b.Rel -replace '\\', '/')
            $e = $entries[$zipRel]
            if ($null -ne $e -and ([regex]::Matches($e.Text, [regex]::Escape($t))).Count -gt 0) { $hits += $zipRel }
        }
        $tok[$t] = [ordered]@{ bodyHits = $bodyCount; payload = $hits }
        if ($bodyCount -gt 0 -or $hits.Count -gt 0) { $tokFail++ }
    }
    $record.artifact.forbiddenTokens = $tok
    if ($tokFail -gt 0) {
        Set-LayerStatus 'l2' 'FAIL'
        Add-Check 'verify.forbiddenTokens' 'FAIL' ($tok | ConvertTo-Json -Compress)
        Add-Failure 'verify' 'forbidden token present in bundle body or decoded payload'
        Exit-WithCode 3
    }
    Add-Check 'verify.forbiddenTokens' 'PASS' '0 hits in bundle body and 12 decoded payload entries'

    # 所有 L2 检查完成后才置 PASS。
        Set-LayerStatus 'l2' 'PASS'
    $record.artifact.identity.status = 'PASS'
} catch {
    Add-Failure 'verify' $_.Exception.Message
    Exit-WithCode 3
} finally {
    if ($null -ne $probeSnap -and (Test-Path -LiteralPath $probeSnap.Temp)) {
        try { Remove-Item -LiteralPath $probeSnap.Temp -Force -ErrorAction SilentlyContinue } catch {}
    }
}

# ---------------------------------------------------------------------------
# 9. 完成：整体 verdict 由 L1 / L2 分层结果汇总（FAIL 优先，其次 NOT_VERIFIED）。
# 构建子进程非零退出时，即使产物存在且 L1/L2 通过，整体仍记 FAIL 并以非零退出。
# ---------------------------------------------------------------------------
if ($script:buildInvocationFailed) {
    Write-Output ('BUILD_FAILED  builder subprocess exited non-zero; L1=' + $script:l1Status + ' L2=' + $script:l2Status)
    Exit-WithCode 2
}

if ($script:l1Status -eq 'FAIL' -or $script:l2Status -eq 'FAIL') { $record.verdict = 'FAIL' }
elseif ($script:l1Status -eq 'NOT_VERIFIED' -or $script:l2Status -eq 'NOT_VERIFIED') { $record.verdict = 'NOT_VERIFIED' }
else { $record.verdict = 'PASS' }

Write-Output ('BUILD_OK  exe=' + $exePath + ' sha256=' + $probeSnap.Sha + ' L1=' + $script:l1Status + ' L2=' + $script:l2Status)
Exit-WithCode 0

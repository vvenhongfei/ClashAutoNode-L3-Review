#Requires -Version 5.1
<#
    BUILD_VERIFY.ps1 — 构建产物独立验证脚本（待审查）

    独立性原则：本脚本不读取、不依赖 BUILD_EXECUTE 的运行结论或 BUILD_RECORD 中的成功标记；
    基准哈希、版本、戳值均在本文件内联冻结，不可被外部参数覆盖。对被验证 EXE 全程只读：
    不回写、不移动、不删除、不启动。

    退出码：
      0 = 产物通过全部独立校验（L1 + L2）
      1 = 校验项不通过（FAIL），或产物缺失/不可读
      3 = 内嵌身份 NOT_VERIFIED（资源无法提取 / 歧义 / 不可读 / 异常 / payload 不可解析）；
          NOT_VERIFIED 既不等于 FAIL 也不等于 PASS
      4 = 验证报告未能落盘（记录可靠性失败；不得在报告未写入时返回成功）

    用法：
      powershell -NoProfile -ExecutionPolicy Bypass -File BUILD_VERIFY.ps1 -ExePath "<build_root>\ClashAutoNode-v2.6.11.0.exe"
#>

param(
    [Parameter(Mandatory = $true)][string]$ExePath,
    [string]$ReportDir = ''
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

# 冻结常量（不可被外部参数覆盖）。
$script:PublicVersion = '2.6.11.0'
$script:EmbeddedStamp = '2.6.11.0-f04-5ae59e87'

if (-not $ReportDir) { $ReportDir = Join-Path $PSScriptRoot 'records' }

# 内联基准（与 BUILD_EXECUTE.ps1 同源；不共享运行状态）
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
#   bodyBaseline    —— Bundle 主体主脚本 ClashSpeedTest-v2.ps1，作为 ps2exe 打包主体存在于
#                      EXE 主体资源文本中，不在内嵌 payload ZIP；由 Bundle 校验单独覆盖
#                      （逐行一致性 / 版本戳 / F-04 特征）。
#   payloadBaseline —— 内嵌 payload ZIP 严格集合：11 个 lib 模块 + tool.ico，共 12 项。
$bodyBaseline = @($baseline | Where-Object { $_.Rel -eq 'ClashSpeedTest-v2.ps1' })
$payloadBaseline = @($baseline | Where-Object { $_.Rel -ne 'ClashSpeedTest-v2.ps1' })

# 冻结主脚本基准（只读引用，用于 Bundle 主体逐行一致性比对；不写回、不修改）。
$repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
$bodySourcePath = Join-Path $repoRoot '14_exe_build_review\stage\release\src\ClashSpeedTest-v2.ps1'

$forbiddenTokens = @('CLASHAUTONODE_FAULT', 'CLASHAUTONODE_DEBUG', 'FAULT_INJECT', 'Mock-Controller', 'Set-MockMode')

$report = [ordered]@{
    schema          = 'clashautonode-verify-report/1'
    verifiedAt      = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    host            = $env:COMPUTERNAME
    psVersion       = $PSVersionTable.PSVersion.ToString()
    exePath         = $ExePath
    reportDir       = $null
    expected        = [ordered]@{ publicVersion = $script:PublicVersion; embeddedStamp = $script:EmbeddedStamp }
    artifact        = $null
    layers          = [ordered]@{ L1 = 'PENDING'; L2 = 'PENDING'; L3 = 'NOT_STARTED' }
    checks          = @()
    verdict         = 'UNKNOWN'
}

$script:l1 = 'PENDING'
$script:l2 = 'PENDING'
$script:probeDir = $null

# 分层状态转换：FAIL 最高，其后 NOT_VERIFIED、PASS、PENDING。
# 转换矩阵（只允许向更确定/更严重的方向走，禁止降级）：
#   PENDING → PASS / NOT_VERIFIED / FAIL 均允许；
#   PASS    → NOT_VERIFIED / FAIL 允许；
#   NOT_VERIFIED → FAIL 允许；
#   FAIL    → 任何其它状态一律禁止。
# 权重 FAIL=3 > NOT_VERIFIED=2 > PASS=1 > PENDING=0；新状态权重不低于当前才采纳。
function Set-LayerStatus($layer, $newStatus) {
    $order = @{ 'FAIL' = 3; 'NOT_VERIFIED' = 2; 'PASS' = 1; 'PENDING' = 0 }
    $cur = if ($layer -eq 'l1') { $script:l1 } else { $script:l2 }
    if ($order[$newStatus] -ge $order[$cur]) {
        if ($layer -eq 'l1') { $script:l1 = $newStatus } else { $script:l2 = $newStatus }
    }
}

function Add-Check($name, $status, $detail) {
    $report.checks += [ordered]@{ name = $name; status = $status; detail = $detail }
    Write-Output ("[{0}] {1} — {2}" -f $status, $name, $detail)
}

# ---------- R6 路径安全 ----------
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
    if (Test-ReparsePoint $full) { throw ($label + ': reparse point rejected: ' + $full) }
    return $full
}

# 报告目录安全回退：用户目录被守卫拒绝时回退到脚本内已验证的 records 目录；
# 两者都不可用时，Save-VerifyReport 失败并以退出码 4 结束，绝不写未验证路径。
$script:reportDir = $null
function Resolve-ReportDir($userDir) {
    $defaultDir = Join-Path $PSScriptRoot 'records'
    $safeDefault = $null
    try { $safeDefault = Assert-SafePath 'ReportDir(default)' $defaultDir $false } catch { $safeDefault = $null }
    if (-not [string]::IsNullOrWhiteSpace($userDir)) {
        try { return (Assert-SafePath 'ReportDir' $userDir $false) } catch {
            Add-Check 'reportDir.fallback' 'NOT_VERIFIED' ('ReportDir rejected; fallback to safe default: ' + $_.Exception.Message)
        }
    }
    if ($null -ne $safeDefault) { return $safeDefault }
    throw 'no verified safe report directory available'
}

function Save-VerifyReport {
    try {
        if ($null -eq $script:reportDir) { throw 'report directory not resolved' }
        if (-not (Test-Path -LiteralPath $script:reportDir)) { New-Item -ItemType Directory -Path $script:reportDir -Force | Out-Null }
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $json = Join-Path $script:reportDir ("VERIFY_REPORT-" + $stamp + "-" + [guid]::NewGuid().ToString('N').Substring(0, 8) + ".json")
        [System.IO.File]::WriteAllText($json, ($report | ConvertTo-Json -Depth 12), (New-Object System.Text.UTF8Encoding($false)))
        Write-Output ('REPORT=' + $json)
        return $true
    } catch {
        Write-Output ('REPORT_WRITE_FAILED: ' + $_.Exception.Message)
        return $false
    }
}

# 落盘前同步分层；PENDING 归一为 NOT_VERIFIED。
function Sync-Layers {
    $l1 = if ($script:l1 -eq 'PENDING') { 'NOT_VERIFIED' } else { $script:l1 }
    $l2 = if ($script:l2 -eq 'PENDING') { 'NOT_VERIFIED' } else { $script:l2 }
    $report.layers.L1 = $l1
    $report.layers.L2 = $l2
}

# 统一收尾：先同步分层并落报告；退出码按最终 verdict 映射（PASS=0 / FAIL=1 / NOT_VERIFIED=3）；
# 报告未成功落盘以退出码 4 结束。
function Finish {
    Sync-Layers
    if (-not (Save-VerifyReport)) { exit 4 }
    switch ($report.verdict) {
        'PASS'          { exit 0 }
        'NOT_VERIFIED'  { exit 3 }
        default         { exit 1 }
    }
}

# 同快照探针：原始 EXE → 唯一 TEMP 探针 → 对探针算哈希/大小 → 从同一探针提取资源。
function New-ProbeSnapshot($exePath) {
    $tmp = Join-Path $script:probeDir ('verify-' + [guid]::NewGuid().ToString('N') + '.exe')
    Copy-Item -LiteralPath $exePath -Destination $tmp -Force
    $bytes = (Get-Item -LiteralPath $tmp).Length
    $sha = (Get-FileHash -LiteralPath $tmp -Algorithm SHA256).Hash.ToLower()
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
        fileCount = $parsed.FileCount; expectedCount = $payloadBaseline.Count
        duplicates = $parsed.Duplicates; dirEntries = $parsed.DirEntries; badPath = $parsed.BadPath
        unknown = $unknown; missing = $missing; strictOk = $strictOk
    }
}

# Bundle 主体校验：内嵌 bundle 文本与冻结主脚本基准逐行一致性。
# 仅剥离两处注入行（EmbeddedLibVersion 版本戳、EmbeddedLibPayload 内嵌包），其余必须逐行一致。
function Test-BundleBody($bundleText) {
    $r = [ordered]@{
        present = $false; sourcePath = $bodySourcePath; sourceBytes = $null; sourceSha = $null
        sourceLines = 0; bundleLines = 0; strippedLines = 0
        injectionVersionCount = 0; injectionPayloadCount = 0; stampMatch = $false
        identical = $false; match = $false; error = $null
    }
    try {
        if (-not (Test-Path -LiteralPath $bodySourcePath)) { $r.error = 'frozen body source missing: ' + $bodySourcePath; return $r }
        $forbidden = Test-ForbiddenLocation $bodySourcePath
        if ($null -ne $forbidden) { $r.error = 'body source resolves to forbidden location: ' + $forbidden; return $r }
        $body = $bodyBaseline[0]
        $srcBytes = [System.IO.File]::ReadAllBytes($bodySourcePath)
        $srcSha = ([BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($srcBytes)) -replace '-', '').ToLower()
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
    } catch {
        $r.error = $_.Exception.Message
    }
    return $r
}

# R6：ExePath 与 ReportDir 统一做生产/runtime/链接保护；报告目录走安全回退。
try {
    $ExePath = Assert-SafePath 'ExePath' $ExePath $true
    $script:reportDir = Resolve-ReportDir $ReportDir
    $report.reportDir = $script:reportDir
    # 探针临时目录放在已验证报告目录下的独立子目录，纳入 R6 守卫；不使用可能被劫持的 %TEMP%。
    $script:probeDir = Assert-SafePath 'ProbeDir' (Join-Path $script:reportDir '.probe') $false
    if (-not (Test-Path -LiteralPath $script:probeDir)) { New-Item -ItemType Directory -Path $script:probeDir -Force | Out-Null }
} catch {
    Add-Check 'pathGuard' 'FAIL' $_.Exception.Message
    $report.verdict = 'FAIL'
    Finish
}

# 1. 产物存在性与完整性（L1 基础）：同快照探针
if (-not (Test-Path -LiteralPath $ExePath)) {
    Set-LayerStatus 'l1' 'FAIL'
    Add-Check 'artifact.exists' 'FAIL' 'EXE not found'
    $report.verdict = 'FAIL'
    Finish
}
$probeSnap = $null
try {
    $probeSnap = New-ProbeSnapshot $ExePath
    if ($probeSnap.Bytes -le 0) {
        Set-LayerStatus 'l1' 'FAIL'
        Add-Check 'artifact.size' 'FAIL' 'zero bytes'
        $report.verdict = 'FAIL'
        if (Test-Path -LiteralPath $probeSnap.Temp) { try { Remove-Item -LiteralPath $probeSnap.Temp -Force -ErrorAction SilentlyContinue } catch {} }
        Finish
    }
    $report.artifact = [ordered]@{ path = $ExePath; bytes = $probeSnap.Bytes; sha256 = $probeSnap.Sha }
    Add-Check 'artifact.exists' 'PASS' ($probeSnap.Bytes.ToString() + ' B')
    Add-Check 'artifact.sha256' 'PASS' $probeSnap.Sha
} catch {
    Set-LayerStatus 'l1' 'FAIL'
    Add-Check 'artifact.probe' 'FAIL' $_.Exception.Message
    $report.verdict = 'FAIL'
    if ($null -ne $probeSnap -and (Test-Path -LiteralPath $probeSnap.Temp)) { try { Remove-Item -LiteralPath $probeSnap.Temp -Force -ErrorAction SilentlyContinue } catch {} }
    Finish
}

# 2. 版本一致性（L1：FileVersion / ProductVersion；L1 全部通过后才置 PASS）
try {
    $vi = (Get-Item -LiteralPath $probeSnap.Temp).VersionInfo
    $fileVer = $vi.FileVersion
    $prodVer = $vi.ProductVersion
    $report.artifact.versionInfo = [ordered]@{ fileVersion = $fileVer; productVersion = $prodVer; embeddedStamp = $null }
    if ($fileVer -eq $script:PublicVersion -and $prodVer -eq $script:PublicVersion) {
        Add-Check 'publicVersion' 'PASS' ("file=$fileVer product=$prodVer")
        Set-LayerStatus 'l1' 'PASS'
    } else {
        Set-LayerStatus 'l1' 'FAIL'
        Add-Check 'publicVersion' 'FAIL' ("file=$fileVer product=$prodVer expected=$script:PublicVersion")
    }
} catch {
    Set-LayerStatus 'l1' 'FAIL'
    Add-Check 'publicVersion' 'FAIL' ('VersionInfo read exception: ' + $_.Exception.Message)
    $report.verdict = 'FAIL'
    if (Test-Path -LiteralPath $probeSnap.Temp) { try { Remove-Item -LiteralPath $probeSnap.Temp -Force -ErrorAction SilentlyContinue } catch {} }
    Finish
}

# 3. 内嵌 bundle 提取（R2：唯一资源判定 / 异常分类 / 资源清单落盘）
$bundle = Read-ExeBundle $probeSnap.Temp
$report.artifact.resourceAllResources = $bundle.AllResources
$report.artifact.resourceCandidateCount = $bundle.CandidateCount
$report.artifact.resourceSelected = $bundle.Resource
if ($bundle.Status -ne 'OK') {
    Set-LayerStatus 'l2' 'NOT_VERIFIED'
    # L1 若已 FAIL，整体 verdict 优先保留 FAIL，不被 NOT_VERIFIED 覆盖。
    $report.verdict = if ($script:l1 -eq 'FAIL') { 'FAIL' } else { 'NOT_VERIFIED' }
    Add-Check 'bundle.resource' 'NOT_VERIFIED' ('embedded resource status=' + $bundle.Status)
    if ($null -ne $probeSnap -and (Test-Path -LiteralPath $probeSnap.Temp)) {
        try { Remove-Item -LiteralPath $probeSnap.Temp -Force -ErrorAction SilentlyContinue } catch {}
    }
    Finish
}
Add-Check 'bundle.resource' 'PASS' $bundle.Resource

# 4. 内嵌戳（L2）
$verLine = [regex]::Match($bundle.Text, "(?m)^\`$script:EmbeddedLibVersion = '([^']*)'")
$actualStamp = if ($verLine.Success) { $verLine.Groups[1].Value } else { $null }
$report.artifact.versionInfo.embeddedStamp = $actualStamp
if ($actualStamp -eq $script:EmbeddedStamp) { Add-Check 'embeddedStamp' 'PASS' $actualStamp }
else { Set-LayerStatus 'l2' 'FAIL'; Add-Check 'embeddedStamp' 'FAIL' ("actual=" + $actualStamp) }

# 4b. Bundle 主体一致性（L2）：内嵌 bundle 文本与冻结主脚本基准逐行比对（剥离两处注入行）。
$bodyCheck = Test-BundleBody $bundle.Text
$report.artifact.bundleBody = $bodyCheck
if (-not $bodyCheck.present) {
    Set-LayerStatus 'l2' 'NOT_VERIFIED'
    Add-Check 'bundleBody' 'NOT_VERIFIED' $bodyCheck.error
} elseif (-not $bodyCheck.match) {
    Set-LayerStatus 'l2' 'FAIL'
    Add-Check 'bundleBody' 'FAIL' $bodyCheck.error
} else {
    Add-Check 'bundleBody' 'PASS' ('identical to frozen body; ' + $bodyCheck.strippedLines + ' lines; source ' + $bodyCheck.sourceBytes + ' B')
}

# 5. payload 条目哈希（L2）：严格 12 项集合（11 lib 模块 + tool.ico）+ 逐项比对
$entries = $null
$entryRecords = @()
$entryFail = 0
$payloadUsable = $false
$payloadLine = [regex]::Match($bundle.Text, "(?m)^\`$script:EmbeddedLibPayload = '([^']*)'")
if (-not $payloadLine.Success) {
    Set-LayerStatus 'l2' 'FAIL'
    Add-Check 'payload.marker' 'FAIL' 'payload marker missing'
} else {
    $parsed = Parse-PayloadEntries $payloadLine.Groups[1].Value
    if (-not $parsed.Parsed) {
        Set-LayerStatus 'l2' 'NOT_VERIFIED'
        Add-Check 'payload.parse' 'NOT_VERIFIED' ('payload zip unparseable: ' + $parsed.Error)
    } else {
        $set = Test-PayloadSet $parsed
        $report.artifact.payloadSet = [ordered]@{
            fileCount = $set.fileCount; expectedCount = $set.expectedCount
            duplicates = $set.duplicates; dirEntries = $set.dirEntries; badPath = $set.badPath
            unknown = $set.unknown; missing = $set.missing; strictOk = $set.strictOk
        }
        if (-not $set.strictOk) {
            Set-LayerStatus 'l2' 'FAIL'
            Add-Check 'payloadSet' 'FAIL' ('duplicates=' + $set.duplicates + ' dirEntries=' + $set.dirEntries + ' badPath=' + $set.badPath + ' unknown=' + ($set.unknown -join ',') + ' missing=' + ($set.missing -join ','))
        } else {
            $entries = $parsed.Map
            $payloadUsable = $true
            foreach ($b in $payloadBaseline) {
                $zipRel = ($b.Rel -replace '\\', '/')
                $e = $entries[$zipRel]
                if ($null -eq $e) {
                    $entryRecords += [ordered]@{ rel = $zipRel; present = $false; match = $false }
                    $entryFail++; continue
                }
                $ok = ($e.Bytes -eq $b.Bytes -and $e.Sha -eq $b.Sha)
                $entryRecords += [ordered]@{ rel = $zipRel; present = $true; bytes = $e.Bytes; sha = $e.Sha; match = $ok }
                if (-not $ok) { $entryFail++ }
            }
            $report.artifact.entries = $entryRecords
            if ($entryFail -gt 0) { Set-LayerStatus 'l2' 'FAIL'; Add-Check 'payloadEntries' 'FAIL' ($entryFail.ToString() + ' entry/entries mismatch') }
            else { Add-Check 'payloadEntries' 'PASS' '12/12 payload entries match baseline; entry set exact' }
        }
    }
}

# 6. F-04 特征（L2，bundle 主脚本文本计数）
$feat = [ordered]@{}
foreach ($k in 'New-RemedialDecisionId', '$lastSwitchDecisionId', 'RelationKind', 'RMY-') {
    $feat[$k] = ([regex]::Matches($bundle.Text, [regex]::Escape($k))).Count
}
$report.artifact.features = $feat
if ($feat['New-RemedialDecisionId'] -ge 1 -and $feat['$lastSwitchDecisionId'] -ge 1 -and $feat['RelationKind'] -ge 1 -and $feat['RMY-'] -ge 1) {
    Add-Check 'f04Features' 'PASS' ($feat | ConvertTo-Json -Compress)
} else {
    Set-LayerStatus 'l2' 'FAIL'
    Add-Check 'f04Features' 'FAIL' ($feat | ConvertTo-Json -Compress)
}

# 7. 禁止 token（L2：bundle 主体文本 + 解码后 12 项 payload 文件内容逐项扫描）
$tok = [ordered]@{}
$tokFail = 0
foreach ($t in $forbiddenTokens) {
    $bodyCount = ([regex]::Matches($bundle.Text, [regex]::Escape($t))).Count
    $hits = @()
    if ($payloadUsable -and $null -ne $entries) {
        foreach ($b in $payloadBaseline) {
            $zipRel = ($b.Rel -replace '\\', '/')
            $e = $entries[$zipRel]
            if ($null -ne $e -and ([regex]::Matches($e.Text, [regex]::Escape($t))).Count -gt 0) { $hits += $zipRel }
        }
    }
    $tok[$t] = [ordered]@{ bodyHits = $bodyCount; payload = $hits }
    if ($bodyCount -gt 0 -or $hits.Count -gt 0) { $tokFail++ }
}
$report.artifact.forbiddenTokens = $tok
if (-not $payloadUsable) {
    # payload 未解析 / 集合不合法：payload 部分不能用 0 次扫描等同于 0 次命中。
    Set-LayerStatus 'l2' 'NOT_VERIFIED'
    Add-Check 'forbiddenTokens' 'NOT_VERIFIED' 'payload not usable; payload token scan not performed'
} elseif ($tokFail -gt 0) {
    Set-LayerStatus 'l2' 'FAIL'
    Add-Check 'forbiddenTokens' 'FAIL' ($tok | ConvertTo-Json -Compress)
} else {
    Add-Check 'forbiddenTokens' 'PASS' '0 hits in bundle body and 12 decoded payload entries'
}

# 所有 L2 检查完成：未被置 FAIL / NOT_VERIFIED 时才允许置 PASS。
Set-LayerStatus 'l2' 'PASS'

# 8. 结论：L1 / L2 独立状态汇总；FAIL 优先；PENDING/NOT_VERIFIED 不得判 PASS。
if ($script:l1 -eq 'FAIL' -or $script:l2 -eq 'FAIL') { $report.verdict = 'FAIL' }
elseif ($script:l1 -eq 'PENDING' -or $script:l1 -eq 'NOT_VERIFIED' -or $script:l2 -eq 'PENDING' -or $script:l2 -eq 'NOT_VERIFIED') { $report.verdict = 'NOT_VERIFIED' }
else { $report.verdict = 'PASS' }

# 清理探针临时副本。
if ($null -ne $probeSnap -and (Test-Path -LiteralPath $probeSnap.Temp)) {
    try { Remove-Item -LiteralPath $probeSnap.Temp -Force -ErrorAction SilentlyContinue } catch {}
}

# 输出控制台结论前先同步分层到报告，避免控制台仍显示 PENDING 而 JSON 已是 PASS。
Sync-Layers
Write-Output ('VERIFY_VERDICT=' + $report.verdict + ' L1=' + $report.layers.L1 + ' L2=' + $report.layers.L2 + ' L3=' + $report.layers.L3)
Finish

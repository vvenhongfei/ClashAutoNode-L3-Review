#Requires -Version 5.1
<#
    BUILD_SELFTEST.ps1 — 第十二轮收敛自测（不参与构建流程，不读取/不写入生产环境）

    可信度说明：
      本脚本**不内联复制**主脚本的状态转换权重表或目录集合比对逻辑。运行时分别从
      BUILD_EXECUTE.ps1 与 BUILD_VERIFY.ps1 源码文本中提取各自实际定义的
      `Set-LayerStatus` 函数体；目录集合纯函数 `Test-WorkRootDirSets` 来自 EXECUTE。
      断言直接调用两份生产脚本的真实函数，而不是第二份并行实现。

    覆盖：
      A. 状态转换矩阵：分别对 EXECUTE、VERIFY 两份真实 Set-LayerStatus 跑同一套
         10 项单步转换 + 4 项顺序组合；并做两份函数行为一致性检查。
      B. WorkRoot 目录/文件集合判定：合法结构通过；额外空目录、缺失目录、大小写不同目录均拒绝。

    原则：EXECUTE 与 VERIFY 分别验证，不用一份脚本的测试结果替代另一份；即使当前两份
    函数代码相同，也不默认以后会一直相同。

    本自测不调用 ps2exe、不生成 EXE、不触碰 runtime。
#>

$ErrorActionPreference = 'Stop'
$failures = 0
$passes = 0

function Assert-True($cond, $label) {
    if ($cond) { $script:passes++; Write-Output ("[PASS] " + $label) }
    else { $script:failures++; Write-Output ("[FAIL] " + $label) }
}

# 从主脚本源码中按函数名提取整段函数定义（按大括号配对），返回可执行文本。
function Extract-Function($source, $name) {
    $head = "function $name("
    $start = $source.IndexOf($head)
    if ($start -lt 0) { throw ("function not found in source: " + $name) }
    $braceOpen = $source.IndexOf('{', $start)
    if ($braceOpen -lt 0) { throw ("function body brace not found: " + $name) }
    $depth = 0
    for ($i = $braceOpen; $i -lt $source.Length; $i++) {
        if ($source[$i] -eq '{') { $depth++ }
        elseif ($source[$i] -eq '}') {
            $depth--
            if ($depth -eq 0) { return $source.Substring($start, $i - $start + 1) }
        }
    }
    throw ("unbalanced braces in function: " + $name)
}

# ---------------------------------------------------------------------------
# 提取两份主脚本的真实函数体，重命名避免同名冲突后注入当前作用域。
# ---------------------------------------------------------------------------
$execScript = Join-Path $PSScriptRoot 'BUILD_EXECUTE.ps1'
$verScript  = Join-Path $PSScriptRoot 'BUILD_VERIFY.ps1'
if (-not (Test-Path -LiteralPath $execScript)) { throw ('main script not found: ' + $execScript) }
if (-not (Test-Path -LiteralPath $verScript))  { throw ('main script not found: ' + $verScript) }
$execSource = [IO.File]::ReadAllText($execScript)
$verSource  = [IO.File]::ReadAllText($verScript)

# EXECUTE 版状态函数（内部读写 $script:l1Status / $script:l2Status）。
$execStatus = (Extract-Function $execSource 'Set-LayerStatus') -replace 'function Set-LayerStatus\(', 'function Set-LayerStatusExec('
Invoke-Expression $execStatus
# VERIFY 版状态函数（内部读写 $script:l1 / $script:l2）。
$verStatus  = (Extract-Function $verSource 'Set-LayerStatus')  -replace 'function Set-LayerStatus\(', 'function Set-LayerStatusVerify('
Invoke-Expression $verStatus
# 目录集合纯函数仅 EXECUTE 定义。
$dirSetFn  = Extract-Function $execSource 'Test-WorkRootDirSets'
Invoke-Expression $dirSetFn

# 两份脚本各自的状态变量（自测作用域内预置）。
$script:l1Status = 'PENDING'; $script:l2Status = 'PENDING'
$script:l1 = 'PENDING';      $script:l2 = 'PENDING'

# ---------------------------------------------------------------------------
# A. 状态转换矩阵：同一套矩阵分别跑 EXECUTE、VERIFY 两份真实函数。
# ---------------------------------------------------------------------------
# 单步转换：当前状态 -> 新状态 => 期望最终状态。
$single = @(
    @('PENDING', 'PASS',           'PASS'),
    @('PENDING', 'NOT_VERIFIED',   'NOT_VERIFIED'),
    @('PENDING', 'FAIL',           'FAIL'),
    @('PASS',    'NOT_VERIFIED',   'NOT_VERIFIED'),
    @('PASS',    'FAIL',           'FAIL'),
    @('NOT_VERIFIED', 'FAIL',      'FAIL'),
    @('FAIL',    'PASS',           'FAIL'),
    @('FAIL',    'NOT_VERIFIED',   'FAIL'),
    @('FAIL',    'PENDING',        'FAIL'),
    @('PASS',    'PASS',            'PASS')
)

function Run-Matrix($tag) {
    $isExec = ($tag -eq 'EXECUTE')
    function Reset-All {
        if ($isExec) { $script:l1Status = 'PENDING'; $script:l2Status = 'PENDING' }
        else { $script:l1 = 'PENDING'; $script:l2 = 'PENDING' }
    }
    function Set-Layer($layer, $s) {
        if ($isExec) { Set-LayerStatusExec $layer $s } else { Set-LayerStatusVerify $layer $s }
    }
    function Read-L1 {
        if ($isExec) { return $script:l1Status } else { return $script:l1 }
    }
    function Read-L2 {
        if ($isExec) { return $script:l2Status } else { return $script:l2 }
    }

    foreach ($c in $single) {
        Reset-All
        # 先把该层置为用例初始态，再施加新状态，验证初始态 -> 新态的转换方向。
        if ($isExec) { $script:l1Status = $c[0] } else { $script:l1 = $c[0] }
        Set-Layer 'l1' $c[1]
        $got = Read-L1
        Assert-True ($got -eq $c[2]) ("[{0}] transition {1} -> {2} = {3} (got {4})" -f $tag, $c[0], $c[1], $c[2], $got)
    }
    # 顺序组合 1：先 NOT_VERIFIED 再 FAIL => FAIL。
    Reset-All; Set-Layer 'l2' 'NOT_VERIFIED'; Set-Layer 'l2' 'FAIL'
    Assert-True ((Read-L2) -eq 'FAIL') ("[{0}] sequence NOT_VERIFIED then FAIL ends FAIL" -f $tag)
    # 顺序组合 2：先 FAIL 再 NOT_VERIFIED => 仍 FAIL。
    Reset-All; Set-Layer 'l2' 'FAIL'; Set-Layer 'l2' 'NOT_VERIFIED'
    Assert-True ((Read-L2) -eq 'FAIL') ("[{0}] sequence FAIL then NOT_VERIFIED keeps FAIL" -f $tag)
    # 顺序组合 3：PASS -> NOT_VERIFIED -> FAIL => FAIL。
    Reset-All; Set-Layer 'l2' 'PASS'; Set-Layer 'l2' 'NOT_VERIFIED'; Set-Layer 'l2' 'FAIL'
    Assert-True ((Read-L2) -eq 'FAIL') ("[{0}] sequence PASS->NOT_VERIFIED->FAIL ends FAIL" -f $tag)
    # 顺序组合 4：全程通过 => PASS（合格 EXE 必须能落到 PASS，而非停在 PENDING）。
    Reset-All; Set-Layer 'l2' 'PASS'
    Assert-True ((Read-L2) -eq 'PASS') ("[{0}] all-pass sequence ends PASS (not stuck PENDING)" -f $tag)
}

Run-Matrix 'EXECUTE'
Run-Matrix 'VERIFY'

# 两份函数行为一致性检查：同一组初始态/新态序列，两份最终状态必须一致。
foreach ($c in $single) {
    $script:l1Status = $c[0]; $script:l1 = $c[0]
    Set-LayerStatusExec 'l1' $c[1]
    Set-LayerStatusVerify 'l1' $c[1]
    $same = ($script:l1Status -eq $script:l1)
    Assert-True $same ("consistency EXECUTE vs VERIFY on {0} -> {1}: both {2}" -f $c[0], $c[1], $script:l1)
}

# ---------------------------------------------------------------------------
# B. 目录/文件集合判定（直接调用主脚本实际 Test-WorkRootDirSets，逻辑保持不变）
# ---------------------------------------------------------------------------
function New-Set { New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal) }

$expectedFiles = New-Set
$expectedDirs  = New-Set
foreach ($r in @('ClashSpeedTest-v2.ps1', 'lib/Core.psm1', 'lib/Config.psm1', 'tool.ico')) {
    [void]$expectedFiles.Add($r)
    $parent = Split-Path -Parent $r
    if (-not [string]::IsNullOrEmpty($parent)) { [void]$expectedDirs.Add($parent.TrimEnd('/') + '/') }
}

# 场景 1：合法结构 => 无问题。
$f = New-Set; $d = New-Set
foreach ($r in @('ClashSpeedTest-v2.ps1', 'lib/Core.psm1', 'lib/Config.psm1', 'tool.ico')) { [void]$f.Add($r) }
[void]$d.Add('lib/')
$p = Test-WorkRootDirSets $expectedFiles $expectedDirs $f $d
Assert-True ($p.Count -eq 0) 'legal structure passes directory set check'

# 场景 2：额外空目录 extra/ => 拒绝。
$f = New-Set; $d = New-Set
foreach ($r in @('ClashSpeedTest-v2.ps1', 'lib/Core.psm1', 'lib/Config.psm1', 'tool.ico')) { [void]$f.Add($r) }
[void]$d.Add('lib/'); [void]$d.Add('extra/')
$p = Test-WorkRootDirSets $expectedFiles $expectedDirs $f $d
Assert-True ($p.Count -gt 0 -and ($p -join ';').Contains('unregistered directory: extra/')) 'rejects extra empty directory'

# 场景 3：缺失预期目录 lib/ => 拒绝。
$f = New-Set; $d = New-Set
foreach ($r in @('ClashSpeedTest-v2.ps1', 'tool.ico')) { [void]$f.Add($r) }
$p = Test-WorkRootDirSets $expectedFiles $expectedDirs $f $d
Assert-True ($p.Count -gt 0 -and ($p -join ';').Contains('missing directory: lib/')) 'rejects missing expected directory'

# 场景 4：大小写不同目录 LIB/ 与 lib/ 视为不同 => 拒绝。
$f = New-Set; $d = New-Set
foreach ($r in @('ClashSpeedTest-v2.ps1', 'lib/Core.psm1', 'lib/Config.psm1', 'tool.ico')) { [void]$f.Add($r) }
[void]$d.Add('LIB/')
$p = Test-WorkRootDirSets $expectedFiles $expectedDirs $f $d
Assert-True ($p.Count -gt 0 -and ($p -join ';').Contains('missing directory: lib/')) 'case-different directory LIB/ does not match lib/'

Write-Output ''
Write-Output ("SELFTEST RESULT: PASS=" + $passes + " FAIL=" + $failures)
if ($failures -gt 0) { exit 1 } else { exit 0 }

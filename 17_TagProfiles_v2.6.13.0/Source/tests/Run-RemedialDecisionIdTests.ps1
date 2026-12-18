#Requires -Version 5.1
param([string]$Only = '')
<#
    Run-RemedialDecisionIdTests.ps1 — F-04：补救决策 ID（RMY-）与 RECONCILE 关联专项测试

    被测对象：
      1) 新增的两个生产函数 New-RemedialDecisionId / Write-RemedialReconcile ——
         直接从 ClashSpeedTest-v2.ps1 的 worker here-string 里用 AST 抽原文执行，不复制实现；
      2) 真实 Executor.psm1 + 真实 mock HTTP 控制器：DUPLICATE_DECISION 拦截、首次未 PUT 的重试、
         RECONCILE 写入成功但 Preflight 拒绝时的语义；
      3) 源码接线（静态）：两个入口的序列 / 步骤 / Emit 是否携带同一个 RMY-，
         RECONCILE 是否严格在 Invoke-SwitchStep 之前，$lastSwitchDecisionId 是否只在成功分支更新。

    验证边界：
      - 不启动完整 worker（auto 循环需要真实测速），门禁语义仍由生产函数与真实 Executor 判定；
      - 3 秒吞吐样本是构造的，但接受判定走 Test-PreSwitchAcceptance 生产代码；
      - 不修改任何生产文件。

    退出码：0 = 全通过；1 = 有失败。
#>
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'lib\Selector.psm1') -Force
Import-Module (Join-Path $root 'lib\Core.psm1') -Force
Import-Module (Join-Path $root 'lib\Lock.psm1') -Force
Import-Module (Join-Path $root 'lib\ClashApi.psm1') -Force
Import-Module (Join-Path $root 'lib\Journal.psm1') -Force
Import-Module (Join-Path $root 'lib\Executor.psm1') -Force
Import-Module (Join-Path $root 'tests\Mock-Controller.psm1') -Force

$script:fail = 0
$script:pass = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail) {
    if ($Ok) { $script:pass++; "PASS $Name  ($Detail)" } else { $script:fail++; "FAIL $Name  ($Detail)" }
}

# ---------------------------------------------------------------- 0. 抽取生产函数原文
$mainPath = Join-Path $root 'ClashSpeedTest-v2.ps1'
$main = [IO.File]::ReadAllText($mainPath, [Text.Encoding]::UTF8)
$rxWorker = [regex]"(?ms)^\`$script:worker\w+ = @'\r?\n(.*?)\r?\n'@"
$workerText = (@($rxWorker.Matches($main) | ForEach-Object { $_.Groups[1].Value }) -join "`r`n")
$tokens = $null; $perr = $null
$ast = [System.Management.Automation.Language.Parser]::ParseInput($workerText, [ref]$tokens, [ref]$perr)
$need = @('New-RemedialDecisionId', 'Write-RemedialReconcile')
$loaded = @()
foreach ($fn in @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))) {
    if ($need -contains $fn.Name) { . ([scriptblock]::Create($fn.Extent.Text)); $loaded += $fn.Name }
}
$missingFns = @($need | Where-Object { $loaded -notcontains $_ })
Check 'F04-00 生产函数原文抽取完整' ($missingFns.Count -eq 0 -and @($perr).Count -eq 0) ('loaded=' + ($loaded -join ',') + ' missing=' + ($missingFns -join ',') + ' workerLen=' + $workerText.Length)

# ---------------------------------------------------------------- 环境
function New-F04Env {
    $mock = Start-MockController
    $dataRoot = Join-Path ([IO.Path]::GetTempPath()) ('cadf04-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $dataRoot -Force | Out-Null
    $arb = [hashtable]::Synchronized(@{ MeasureOwner = ''; GuardOwnsSwitch = $false; ManualSwitchSeq = 0L })
    $client = New-ClashApi -BaseUrl $mock.BaseUrl -Secret '' -TimeoutSec 5
    # mock 监听器刚起来时第一个请求可能被拒（启动时序，与 T10 的 accept 竞态无关），先探到可读再开测。
    for ($i = 0; $i -lt 50; $i++) {
        $g0 = Get-ProxyGroup -Client $client -GroupName 'GLOBAL'
        if ($null -ne $g0 -and $g0.Ok) { break }
        Start-Sleep -Milliseconds 100
    }
    return [pscustomobject]@{ Mock = $mock; Client = $client; DataRoot = $dataRoot; Arb = $arb }
}
function Close-F04Env($E) {
    Stop-MockController -Mock $E.Mock
    Remove-Item -LiteralPath $E.DataRoot -Recurse -Force -ErrorAction SilentlyContinue
}
function Get-JournalLines([string]$DataRoot) {
    $p = (Get-JournalPaths -DataRoot $DataRoot).Journal
    if (-not (Test-Path -LiteralPath $p)) { return @() }
    return @([IO.File]::ReadAllLines($p, [Text.Encoding]::UTF8) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $null -ne $_ })
}
function Get-Count([string]$DataRoot, [string]$Kind, [string]$DecisionId) {
    return @(Get-JournalLines $DataRoot | Where-Object { [string]$_.Kind -eq $Kind -and [string]$_.DecisionId -eq $DecisionId }).Count
}
function Get-CurrentSafe($E) {
    $g = Get-CurrentNode -Client $E.Client -GroupName 'GLOBAL'
    if ($g.Ok) { return [string]$g.Node }
    return ''
}
function Get-PutCount($E) { return @(Get-MockSwitches -Mock $E.Mock).Count }

# ---------------------------------------------------------------- 1. RMY ID 生成
$rx = '^RMY-\d{14}-(cached|fast)swap-[0-9a-f]{6}$'
$ids = New-Object System.Collections.Generic.List[string]
for ($i = 0; $i -lt 150; $i++) {
    $ids.Add((New-RemedialDecisionId 'cached_swap'))
    $ids.Add((New-RemedialDecisionId 'fast_swap'))
}
$badFmt = @($ids | Where-Object { $_ -notmatch $rx }).Count
$uniq = @($ids | Sort-Object -Unique).Count
Check 'F04-01 RMY ID 格式正确且每次唯一' (($badFmt -eq 0) -and ($uniq -eq $ids.Count)) ('n=' + $ids.Count + ' badFmt=' + $badFmt + ' uniq=' + $uniq + ' sample=' + $ids[0])
$noTag = New-RemedialDecisionId ''
Check 'F04-02 空触发词也不产生非法 ID' ([bool]($noTag -match '^RMY-\d{14}-[0-9a-f]{6}$')) ('id=' + $noTag)

# ---------------------------------------------------------------- 2. RECONCILE 写入
$E = New-F04Env
try {
    $id = New-RemedialDecisionId 'cached_swap'
    $rc = Write-RemedialReconcile -DataRoot $E.DataRoot -RemedialId $id -RemedialFor 'DEC-20261204010101-abcdef' -Trigger 'cached_swap' -BaselineNode 'Node-A' -TargetNode 'Node-B'
    $rec = @(Get-JournalLines $E.DataRoot | Where-Object { [string]$_.Kind -eq 'RECONCILE' })[-1]
    $okRec = ($null -ne $rc -and [bool]$rc.Ok -and $null -ne $rec -and
        [string]$rec.DecisionId -eq $id -and [string]$rec.RemedialFor -eq 'DEC-20261204010101-abcdef' -and
        [string]$rec.RemedialTrigger -eq 'cached_swap' -and [string]$rec.BaselineNode -eq 'Node-A' -and
        [string]$rec.TargetNode -eq 'Node-B' -and [string]$rec.RemedialStatus -eq 'PLANNED' -and
        [string]$rec.RelationKind -eq 'APPROX' -and [string]$rec.Reason -eq 'REMEDIAL_PLANNED')
    Check 'F04-03 RECONCILE 三字段与 PLANNED 状态正确' $okRec ('id=' + $id + ' for=' + [string]$rec.RemedialFor + ' trig=' + [string]$rec.RemedialTrigger + ' base=' + [string]$rec.BaselineNode + ' status=' + [string]$rec.RemedialStatus + ' reason=' + [string]$rec.Reason)

    $r1 = Write-RemedialReconcile -DataRoot '' -RemedialId (New-RemedialDecisionId 'fast_swap') -RemedialFor '' -Trigger 'fast_swap' -BaselineNode 'A' -TargetNode 'B'
    $r2 = Write-RemedialReconcile -DataRoot $E.DataRoot -RemedialId '' -RemedialFor '' -Trigger 'fast_swap' -BaselineNode 'A' -TargetNode 'B'
    $blocker = Join-Path $E.DataRoot 'not-a-dir'
    Set-Content -LiteralPath $blocker -Value 'x' -Encoding ASCII
    $idBad = New-RemedialDecisionId 'fast_swap'
    $r3 = Write-RemedialReconcile -DataRoot $blocker -RemedialId $idBad -RemedialFor '' -Trigger 'fast_swap' -BaselineNode 'A' -TargetNode 'B'
    $leak = Get-Count $E.DataRoot 'RECONCILE' $idBad
    Check 'F04-04 RECONCILE 写入失败必须返回失败且不落记录' ((-not [bool]$r1.Ok) -and (-not [bool]$r2.Ok) -and (-not [bool]$r3.Ok) -and ($leak -eq 0)) ('r1=' + [string]$r1.Reason + ' r2=' + [string]$r2.Reason + ' r3=' + [string]$r3.Reason + ' leak=' + $leak)
} finally { Close-F04Env $E }

# ---------------------------------------------------------------- 3. DUPLICATE_DECISION / 重试新 ID
$E = New-F04Env
try {
    $idA = New-RemedialDecisionId 'fast_swap'
    $p0 = Get-PutCount $E
    $st1 = Invoke-SwitchStep -Client $E.Client -GroupName 'GLOBAL' -NodeName 'Node-B' -DataRoot $E.DataRoot -Kind 'auto' -Arbiter $E.Arb -DecisionId $idA -SequenceId 'SQ-20261204010101-test' -StepOrder 1 -Verify
    $put1 = (Get-PutCount $E) - $p0
    $intent1 = Get-Count $E.DataRoot 'INTENT' $idA
    $result1 = Get-Count $E.DataRoot 'RESULT' $idA
    $st2 = Invoke-SwitchStep -Client $E.Client -GroupName 'GLOBAL' -NodeName 'Node-A' -DataRoot $E.DataRoot -Kind 'auto' -Arbiter $E.Arb -DecisionId $idA -SequenceId 'SQ-20261204010102-test' -StepOrder 1 -Verify
    $put2 = (Get-PutCount $E) - $p0
    $cur = Get-CurrentSafe $E
    Check 'F04-05 同 ID 已有 RESULT → DUPLICATE_DECISION，PUT 不增加' (([bool]$st1.Ok) -and ($put1 -eq 1) -and ([string]$st2.Reason -eq 'DUPLICATE_DECISION') -and ($put2 -eq 1) -and ($cur -eq 'Node-B')) ('st1=' + [string]$st1.Reason + ' st2=' + [string]$st2.Reason + ' put1=' + $put1 + ' put2=' + $put2 + ' cur=' + $cur + ' intent=' + $intent1 + ' result=' + $result1)
} finally { Close-F04Env $E }

# 首次未走到 PUT（Preflight 拒绝）后，同 ID 不被拦 —— 证明"重试必须换新 ID"只能靠生成策略
$E = New-F04Env
try {
    $idB = New-RemedialDecisionId 'cached_swap'
    $p0 = Get-PutCount $E
    $deny = { return [pscustomobject]@{ Ok = $false; Reason = 'current_moved' } }.GetNewClosure()
    $stA = Invoke-SwitchStep -Client $E.Client -GroupName 'GLOBAL' -NodeName 'Node-B' -DataRoot $E.DataRoot -Kind 'auto' -Arbiter $E.Arb -DecisionId $idB -SequenceId 'SQ-20261204010103-test' -StepOrder 1 -Verify -Preflight $deny
    $putAfterDeny = (Get-PutCount $E) - $p0
    $intentAfterDeny = Get-Count $E.DataRoot 'INTENT' $idB
    $stB = Invoke-SwitchStep -Client $E.Client -GroupName 'GLOBAL' -NodeName 'Node-B' -DataRoot $E.DataRoot -Kind 'auto' -Arbiter $E.Arb -DecisionId $idB -SequenceId 'SQ-20261204010104-test' -StepOrder 1 -Verify
    $putAfterSame = (Get-PutCount $E) - $p0
    $idC = New-RemedialDecisionId 'cached_swap'
    $stC = Invoke-SwitchStep -Client $E.Client -GroupName 'GLOBAL' -NodeName 'Node-A' -DataRoot $E.DataRoot -Kind 'auto' -Arbiter $E.Arb -DecisionId $idC -SequenceId 'SQ-20261204010105-test' -StepOrder 1 -Verify
    $putAfterNew = (Get-PutCount $E) - $p0
    Check 'F04-06 首次未 PUT 后同 ID 不被拦（重试必须新 ID 由生成策略保证）' (([string]$stA.Reason -eq 'PREFLIGHT_REJECTED') -and ($putAfterDeny -eq 0) -and ($intentAfterDeny -eq 0) -and ([bool]$stB.Ok) -and ($putAfterSame -eq 1) -and ([bool]$stC.Ok) -and ($putAfterNew -eq 2) -and ($idC -ne $idB) -and ($idC -ne $idA)) ('stA=' + [string]$stA.Reason + ' putDeny=' + $putAfterDeny + ' intentDeny=' + $intentAfterDeny + ' sameIdOk=' + [bool]$stB.Ok + ' putSame=' + $putAfterSame + ' newOk=' + [bool]$stC.Ok + ' putNew=' + $putAfterNew)
} finally { Close-F04Env $E }

# ---------------------------------------------------------------- 4. RECONCILE 成功但 Preflight 拒绝
$E = New-F04Env
try {
    $idD = New-RemedialDecisionId 'cached_swap'
    $p0 = Get-PutCount $E
    $rc = Write-RemedialReconcile -DataRoot $E.DataRoot -RemedialId $idD -RemedialFor 'DEC-20261204010106-abcdef' -Trigger 'cached_swap' -BaselineNode 'Node-A' -TargetNode 'Node-B'
    $deny = { return [pscustomobject]@{ Ok = $false; Reason = 'decision_changed' } }.GetNewClosure()
    $seq = New-SwitchSequence -DecisionId $idD -Trigger 'cached_swap' -DataRoot $E.DataRoot -SequenceType 'AUTO_SWITCH' -Group 'GLOBAL' -OriginalNode 'Node-A' -TargetNode 'Node-B' -LastKnownGood 'Node-A'
    $st = Invoke-SwitchStep -Client $E.Client -GroupName 'GLOBAL' -NodeName 'Node-B' -DataRoot $E.DataRoot -Kind 'auto' -Arbiter $E.Arb -DecisionId $idD -SequenceId $seq.SequenceId -StepOrder 1 -Verify -Preflight $deny
    $seq.Aborted = $true; $seq.Reason = 'PREFLIGHT_REJECTED'
    [void](Complete-SwitchSequence -Sequence $seq -SpeedVerified $false)
    $puts = (Get-PutCount $E) - $p0
    $intents = Get-Count $E.DataRoot 'INTENT' $idD
    $rcCount = Get-Count $E.DataRoot 'RECONCILE' $idD
    $cur = Get-CurrentSafe $E
    $idE = New-RemedialDecisionId 'cached_swap'
    Check 'F04-07 RECONCILE 已写但 Preflight 拒绝：不算成功、无 INTENT/PUT、下次换新 ID' (([bool]$rc.Ok) -and ([string]$st.Reason -eq 'PREFLIGHT_REJECTED') -and ($puts -eq 0) -and ($intents -eq 0) -and ($rcCount -eq 1) -and ($cur -eq 'Node-A') -and ($idE -ne $idD)) ('rc=' + $rcCount + ' puts=' + $puts + ' intents=' + $intents + ' cur=' + $cur + ' nextId=' + $idE)
} finally { Close-F04Env $E }

# ---------------------------------------------------------------- 5. UNKNOWN_OUTCOME 不更新成功决策 ID
$E = New-F04Env
try {
    $idF = New-RemedialDecisionId 'fast_swap'
    $env:CLASHAUTONODE_FAULT = 'RESULT'
    $st = Invoke-SwitchStep -Client $E.Client -GroupName 'GLOBAL' -NodeName 'Node-B' -DataRoot $E.DataRoot -Kind 'auto' -Arbiter $E.Arb -DecisionId $idF -SequenceId 'SQ-20261204010107-test' -StepOrder 1 -Verify
    $env:CLASHAUTONODE_FAULT = ''
    Check 'F04-08 UNKNOWN_OUTCOME 时成功条件不成立' (([bool]$st.UnknownOutcome) -and (-not [bool]$st.Ok) -and (-not ([bool]($st.Ok -and $st.Verified)))) ('reason=' + [string]$st.Reason + ' unknown=' + [bool]$st.UnknownOutcome + ' ok=' + [bool]$st.Ok)
} finally { $env:CLASHAUTONODE_FAULT = ''; Close-F04Env $E }

# ---------------------------------------------------------------- 6. 源码接线（静态）
function Get-Block([string]$Text, [string]$StartMark, [string]$EndMark) {
    $i = $Text.IndexOf($StartMark)
    if ($i -lt 0) { return '' }
    $j = $Text.IndexOf($EndMark, $i)
    if ($j -lt 0) { return $Text.Substring($i) }
    return $Text.Substring($i, $j - $i)
}
$blkCached = Get-Block $workerText '# ---- 第一次不合格的补救' '# ---- v2.6.11（D3）档案评估'
$blkFast = Get-Block $workerText '# ---- v2.6.10 快速通道 ----' 'if ($null -eq $fastNode)'
$cOk = ($blkCached -ne '' -and $blkFast -ne '')
Check 'F04-09 两个入口代码块定位成功' $cOk ('cachedLen=' + $blkCached.Length + ' fastLen=' + $blkFast.Length)

foreach ($pair in @(@{ Tag = 'cached_swap'; Blk = $blkCached; Var = '$rmy2'; Trig = 'cached_swap' }, @{ Tag = 'fast_swap'; Blk = $blkFast; Var = '$rmy3'; Trig = 'fast_swap' })) {
    $b = [string]$pair.Blk; $v = [string]$pair.Var
    $iGen = $b.IndexOf('New-RemedialDecisionId')
    $iSeq = $b.IndexOf("New-SwitchSequence -DecisionId $v")
    $iRc = $b.IndexOf('Write-RemedialReconcile')
    $iStep = $b.IndexOf('Invoke-SwitchStep')
    $iStepIdArg = $b.IndexOf("Invoke-SwitchStep -Client `$client -GroupName `$Group -NodeName")
    $stepLine = ''
    if ($iStepIdArg -ge 0) { $stepLine = ($b.Substring($iStepIdArg, [Math]::Min(400, $b.Length - $iStepIdArg)) -split "`r?`n")[0] }
    $seqOk = ($iGen -ge 0) -and ($iSeq -gt $iGen)
    $orderOk = ($iRc -gt $iSeq) -and ($iStep -gt $iRc)
    $stepHasId = ($stepLine -like ('*-DecisionId ' + $v + '*'))
    $emitHasId = ($b -match ('ReasonCode = .' + [string]$pair.Trig + '.+DecisionId = ' + [regex]::Escape($v) + ';'))
    Check ('F04-10 ' + $pair.Tag + ' 序列/步骤/RECONCILE 顺序与同一 ID') ($seqOk -and $orderOk -and $stepHasId -and $emitHasId) ('seqAfterGen=' + $seqOk + ' order(seq<rc<step)=' + $orderOk + ' stepHasId=' + $stepHasId + ' emitHasId=' + $emitHasId)
}

$emptyId = @([regex]::Matches($workerText, "-DecisionId ''")).Count
Check 'F04-11 两个入口不再有空 DecisionId' ($emptyId -eq 0) ('hits=' + $emptyId)

$assigns = @([regex]::Matches($main, '\$lastSwitchDecisionId = ')).Count
$initOk = ($main -match "(?m)^\`$lastSwitchDecisionId = ''\r?$")
$guarded = 0
foreach ($m in [regex]::Matches($main, '\$lastSwitchDecisionId = (?!'''')')) {
    $before = $main.Substring([Math]::Max(0, $m.Index - 400), [Math]::Min(400, $m.Index))
    if ($before -match ('if \(\$st\d?\.Ok -and \$st\d?\.Verified\)|if \(\$ok\)')) { $guarded++ }
}
Check 'F04-12 $lastSwitchDecisionId 只在成功分支更新（4 条路径）' ($initOk -and ($assigns -eq 5) -and ($guarded -eq 4)) ('assigns=' + $assigns + ' init=' + $initOk + ' guarded=' + $guarded)

$manualTouch = 0
foreach ($m in [regex]::Matches($main, '\$lastSwitchAt = \(Get-Date\)')) {
    $ctx = $main.Substring([Math]::Max(0, $m.Index - 300), [Math]::Min(600, $main.Length - [Math]::Max(0, $m.Index - 300)))
    if ($ctx -match '\$lastSwitchDecisionId') { $manualTouch++ }
}
Check 'F04-13 外部/手动切换路径不伪造成功决策 ID' ($manualTouch -eq 0) ('touched=' + $manualTouch)

# 四入口 Preflight 仍 4/4；唯一 PUT；Set-Node 定义唯一
$autoCalls = [regex]::Matches($workerText, "-Kind 'auto' -Arbiter")
$pfHits = 0
foreach ($m in $autoCalls) {
    $win = $workerText.Substring($m.Index, [Math]::Min(700, $workerText.Length - $m.Index))
    if ($win -match '-Preflight \$pf\d?') { $pfHits++ }
}
Check 'F04-14 四个自动入口仍全部携带 -Preflight' (($autoCalls.Count -eq 4) -and ($pfHits -eq 4)) ('auto=' + $autoCalls.Count + ' withPreflight=' + $pfHits)

$prodFiles = @(Get-ChildItem $root -Recurse -File -Include *.ps1, *.psm1 | Where-Object { $_.FullName -notlike '*\tests\*' })
$putSites = 0; $setNodeNew = 0; $mainSetNode = 0
foreach ($pf in $prodFiles) {
    $t = [IO.File]::ReadAllText($pf.FullName)
    $putSites += @([regex]::Matches($t, '\$put\s*=\s*Set-Node')).Count
    $setNodeNew += @([regex]::Matches($t, 'function Set-Node\b')).Count
}
$mainSetNode = @([regex]::Matches($main, 'Set-Node[^T]')).Count
Check 'F04-15 全仓仍只有一个生产 PUT 与一个 Set-Node 定义' (($putSites -eq 1) -and ($setNodeNew -eq 1) -and ($mainSetNode -eq 0)) ('put=' + $putSites + ' setNodeDef=' + $setNodeNew + ' mainCalls=' + $mainSetNode)

"TOTAL: PASS=$script:pass FAIL=$script:fail"
if ($script:fail -gt 0) { exit 1 }
exit 0

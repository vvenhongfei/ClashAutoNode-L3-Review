#Requires -Version 5.1
<#
    Run-GenerationTests.ps1  —  Generation 授权机制（契约 §3）离线单测
    用例编号沿用契约 §11.2 的 S38 / S39。不依赖网络、不碰真实数据目录。
    退出码：0 = 全通过；1 = 有失败。
#>

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'lib\Spec.psm1') -Force

$script:Pass = 0
$script:Fail = 0

function Check {
    param([string]$Id, [bool]$Cond, [string]$Detail = '')
    if ($Cond) {
        $script:Pass++
        Write-Output ("PASS | {0} | {1}" -f $Id, $Detail)
    } else {
        $script:Fail++
        Write-Output ("FAIL | {0} | {1}" -f $Id, $Detail)
    }
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('catgen-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null

function New-JournalAt {
    param([string]$Path, [int[]]$Generations)
    foreach ($g in $Generations) {
        Add-JournalRecord -Path $Path -Record @{ Kind = 'BEGIN'; DecisionId = ('D-' + $g); Generation = $g } | Out-Null
    }
}

try {
    # ---------- S38：store 丢失 / 落后于日志 ----------
    $store1 = Join-Path $tmp 'gen1.json'
    $jour1 = Join-Path $tmp 'journal1\transaction.jsonl'
    New-JournalAt -Path $jour1 -Generations @(5, 6, 7)

    $a1 = Initialize-GenerationAuthority -StorePath $store1 -JournalPath $jour1
    $obj1 = [System.IO.File]::ReadAllText($store1) | ConvertFrom-Json
    Check 'S38a' ($a1.Ok -and $a1.Generation -eq 8 -and $a1.Repaired -and [int]$obj1.Generation -eq 8) `
        ("store 缺失 + 日志到 7 -> gen={0} repaired={1} store={2}" -f $a1.Generation, $a1.Repaired, $obj1.Generation)

    # 基于修好的 store 再分配，必须单调 +1
    $arb = @{}
    $w1 = Request-WriteAuthorization -StorePath $store1 -JournalPath $jour1 -Arbiter $arb
    $w2 = Request-WriteAuthorization -StorePath $store1 -JournalPath $jour1 -Arbiter $arb
    Check 'S38b' ($w1.Ok -and $w2.Ok -and $w1.Generation -eq 9 -and $w2.Generation -eq 10 -and $arb['Generation'] -eq 10) `
        ("alloc={0},{1} arbiter={2}" -f $w1.Generation, $w2.Generation, $arb['Generation'])

    # 运行中 store 被删：下次取授权必须从日志 max 重新爬回，不能回退
    Remove-Item -LiteralPath $store1 -Force
    $w3 = Request-WriteAuthorization -StorePath $store1 -JournalPath $jour1 -Arbiter $arb
    Check 'S38c' ($w3.Ok -and $w3.Generation -eq 8) `
        ("store 删除后 alloc={0}（日志 max=7，故 8）" -f $w3.Generation)

    # ---------- S39：store 损坏 -> 禁止写入 ----------
    $store2 = Join-Path $tmp 'gen2.json'
    [System.IO.File]::WriteAllText($store2, '{ "Generation": ', (New-Object System.Text.UTF8Encoding($false)))
    $jour2 = Join-Path $tmp 'journal2\transaction.jsonl'
    New-JournalAt -Path $jour2 -Generations @(3)
    $arb2 = @{}
    $a2 = Initialize-GenerationAuthority -StorePath $store2 -JournalPath $jour2 -Arbiter $arb2
    $w4 = Request-WriteAuthorization -StorePath $store2 -JournalPath $jour2 -Arbiter $arb2
    Check 'S39' ((-not $a2.Ok) -and ($a2.Reason -eq 'GENERATION_STORE_MISMATCH') -and (-not $w4.Ok) -and
                 ($w4.Reason -eq 'GENERATION_STORE_MISMATCH') -and ($arb2['GenerationOk'] -eq $false)) `
        ("init={0} alloc={1} arbiterOk={2}" -f $a2.Reason, $w4.Reason, $arb2['GenerationOk'])

    # ---------- 日志中段损坏 -> 禁止自动写入（S36 的入口一半） ----------
    $store3 = Join-Path $tmp 'gen3.json'
    $jour3 = Join-Path $tmp 'journal3\transaction.jsonl'
    New-JournalAt -Path $jour3 -Generations @(1, 2)
    Add-Content -LiteralPath $jour3 -Value '{ broken' -Encoding UTF8
    New-JournalAt -Path $jour3 -Generations @(9)
    $a3 = Initialize-GenerationAuthority -StorePath $store3 -JournalPath $jour3
    Check 'S36a' ((-not $a3.Ok) -and ($a3.Reason -eq 'JOURNAL_MID_CORRUPT')) `
        ("init={0}" -f $a3.Reason)

    # ---------- 尾部撕裂：隔离后可正常分配 ----------
    $store4 = Join-Path $tmp 'gen4.json'
    $jour4 = Join-Path $tmp 'journal4\transaction.jsonl'
    New-JournalAt -Path $jour4 -Generations @(4, 5)
    Add-Content -LiteralPath $jour4 -Value '{"Seq":9,"Generat' -Encoding UTF8
    $a4 = Initialize-GenerationAuthority -StorePath $store4 -JournalPath $jour4
    Check 'S35a' ($a4.Ok -and $a4.Generation -eq 6) `
        ("尾部撕裂仍可用：gen={0} reason={1}" -f $a4.Generation, $a4.Reason)
}
finally {
    try { Remove-Item -LiteralPath $tmp -Recurse -Force } catch {}
}

Write-Output ''
Write-Output ("SUMMARY: {0} PASS, {1} FAIL" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 } else { exit 0 }

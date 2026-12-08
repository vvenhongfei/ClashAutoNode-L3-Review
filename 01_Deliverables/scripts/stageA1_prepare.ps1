# L3 R2 Stage-A step1: directories, read-only EXE copy, production baseline.
# Read-only on production assets; only writes under C:\ProgramData\ClashAutoNode-L3.
$ErrorActionPreference = 'Stop'
$root = 'C:\ProgramData\ClashAutoNode-L3'
$bin  = Join-Path $root 'bin'
$ev   = Join-Path $root 'evidence'
New-Item -ItemType Directory -Path $bin,$ev -Force | Out-Null

$src = 'C:\Users\Administrator\Desktop\ClashAutoNode-Work\15_exe_build\build_root\ClashAutoNode-v2.6.11.0.exe'
$dst = Join-Path $bin 'ClashAutoNode-v2.6.11.0.exe'
$expectedSha = '292e42f058f0c3717d626ef2a898bd98861249caa2234e1f4a3e27a12608d219'
$expectedSize = 505856

# 1) copy (never move/overwrite source)
Copy-Item -LiteralPath $src -Destination $dst -Force
$di = Get-Item -LiteralPath $dst
$sha = (Get-FileHash -LiteralPath $dst -Algorithm SHA256).Hash.ToLower()
"COPY size=$($di.Length) sha=$sha"
"COPY_MATCH=$($di.Length -eq $expectedSize -and $sha -eq $expectedSha)"

# make EXE read-only
Set-ItemProperty -LiteralPath $dst -Name IsReadOnly -Value $true

# 2) baseline: production data dir (recursive file hash + timestamps)
$la = Join-Path $env:LOCALAPPDATA 'ClashAutoNode'
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$baseCsv = Join-Path $ev ("prod_data_baseline_" + $stamp + ".csv")
$rows = @()
if (Test-Path -LiteralPath $la) {
  Get-ChildItem -LiteralPath $la -Recurse -File -Force -ErrorAction SilentlyContinue | ForEach-Object {
    $h = $null
    try { $h = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLower() } catch { $h = 'HASH_ERROR' }
    $rows += [pscustomobject]@{
      rel = $_.FullName.Substring($la.Length+1)
      size = $_.Length
      lastWrite = $_.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss.fff')
      sha256 = $h
    }
  }
}
$rows | Export-Csv -LiteralPath $baseCsv -NoTypeInformation -Encoding UTF8
"PROD_DATA_FILES=$($rows.Count) CSV=$baseCsv"

# 3) runtime dirs baseline (names + lastwrite; recursive file hash)
$rt = Join-Path $la 'runtime'
$rtCsv = Join-Path $ev ("prod_runtime_baseline_" + $stamp + ".csv")
$rtRows = @()
if (Test-Path -LiteralPath $rt) {
  Get-ChildItem -LiteralPath $rt -Recurse -File -Force -ErrorAction SilentlyContinue | ForEach-Object {
    $h = $null
    try { $h = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLower() } catch { $h = 'HASH_ERROR' }
    $rtRows += [pscustomobject]@{
      rel = $_.FullName.Substring($rt.Length+1)
      size = $_.Length
      lastWrite = $_.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss.fff')
      sha256 = $h
    }
  }
}
$rtRows | Export-Csv -LiteralPath $rtCsv -NoTypeInformation -Encoding UTF8
"PROD_RUNTIME_FILES=$($rtRows.Count) CSV=$rtCsv"

# 4) desktop old EXE
$old = Join-Path ([Environment]::GetFolderPath('Desktop')) 'clash测速软件\ClashAutoNode-v2.6.11.0.exe'
if (Test-Path -LiteralPath $old) {
  $oi = Get-Item -LiteralPath $old
  $osh = (Get-FileHash -LiteralPath $old -Algorithm SHA256).Hash.ToLower()
  "OLD_EXE size=$($oi.Length) sha=$osh lastWrite=$($oi.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss'))"
} else { "OLD_EXE=MISSING" }

# 5) runtime top-level version dirs
"RUNTIME_VERSIONS:"
if (Test-Path -LiteralPath $rt) { Get-ChildItem -LiteralPath $rt -Directory | ForEach-Object { "  " + $_.Name + "  lw=" + $_.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss') } }

# 6) ACL: disable inheritance on bin, keep Admins/SYSTEM; Users read+execute
$acl = Get-Acl -LiteralPath $bin
$acl.SetAccessRuleProtection($true, $false)
$admins = New-Object System.Security.AccessControl.FileSystemAccessRule('BUILTIN\Administrators','FullControl','ContainerInherit,ObjectInherit','None','Allow')
$sys    = New-Object System.Security.AccessControl.FileSystemAccessRule('NT AUTHORITY\SYSTEM','FullControl','ContainerInherit,ObjectInherit','None','Allow')
$users  = New-Object System.Security.AccessControl.FileSystemAccessRule('BUILTIN\Users','ReadAndExecute','ContainerInherit,ObjectInherit','None','Allow')
$acl.AddAccessRule($admins); $acl.AddAccessRule($sys); $acl.AddAccessRule($users)
Set-Acl -LiteralPath $bin -AclObject $acl
"BIN_ACL_SET"

# evidence: Admins/SYSTEM full, Users read (so test user can read reports if needed)
$aclE = Get-Acl -LiteralPath $ev
$aclE.SetAccessRuleProtection($true, $false)
$aclE.AddAccessRule($admins); $aclE.AddAccessRule($sys)
$aclE.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule('BUILTIN\Users','ReadAndExecute','ContainerInherit,ObjectInherit','None','Allow')))
Set-Acl -LiteralPath $ev -AclObject $aclE
"EVIDENCE_ACL_SET"

"DONE_STAGE_A1"

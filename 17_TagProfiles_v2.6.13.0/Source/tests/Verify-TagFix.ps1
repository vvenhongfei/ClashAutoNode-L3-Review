# Verify-TagFix.ps1 - verify v2.6.13.0 fixes (field-name alias / Active fallback / IDictionary)
# Pure-ASCII assertions to avoid any encoding issue.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'lib\Selector.psm1') -Force

$script:fail = 0
function Check([string]$name, [bool]$cond) {
    if ($cond) { Write-Output ("PASS  " + $name) }
    else { Write-Output ("FAIL  " + $name); $script:fail++ }
}

# ---- 1. field-name alias: report used Include/Exclude, code uses IncludeTags/ExcludeTags ----
$tp1 = [pscustomobject]@{
    Active   = 'Work'
    Profiles = @([pscustomobject]@{ Name = 'Work'; Include = @('JP'); Exclude = @('Backup') })
}
$r1 = Resolve-ActiveTagProfile $tp1
Check 'P1-1a Include alias recognized' ([bool](@($r1.IncludeTags) -contains 'JP'))
Check 'P1-1b Exclude alias recognized' ([bool](@($r1.ExcludeTags) -contains 'Backup'))
Check 'P1-1c Found=true' ([bool]$r1.Found)

# canonical name still wins over alias
$tp1b = [pscustomobject]@{
    Active   = 'Work'
    Profiles = @([pscustomobject]@{ Name = 'Work'; IncludeTags = @('US'); Include = @('IGNORED') })
}
$r1b = Resolve-ActiveTagProfile $tp1b
Check 'P1-1d canonical wins alias' ([bool]((@($r1b.IncludeTags) -contains 'US') -and -not (@($r1b.IncludeTags) -contains 'IGNORED')))

# ---- 2. Active fallback semantics ----
$tp2a = [pscustomobject]@{ Active = ''; Profiles = @([pscustomobject]@{ Name = 'All'; IncludeTags = @(); ExcludeTags = @() }) }
$r2a = Resolve-ActiveTagProfile $tp2a
Check 'P2-4a empty Active -> first profile' ([bool]($r2a.Found -and $r2a.Name -eq 'All'))

$tp2b = [pscustomobject]@{
    Active   = 'Ghost'
    Profiles = @([pscustomobject]@{ Name = 'Download'; IncludeTags = @('Fast'); ExcludeTags = @() })
}
$r2b = Resolve-ActiveTagProfile $tp2b
Check 'P2-4b missing Active -> Found=false' ([bool](-not $r2b.Found))
Check 'P2-4c missing Active -> empty no-filter' ([bool]((@($r2b.IncludeTags).Count -eq 0) -and (@($r2b.ExcludeTags).Count -eq 0)))

$tp2c = [pscustomobject]@{ Active = 'Download'; Profiles = @([pscustomobject]@{ Name = 'Download'; IncludeTags = @('Fast'); ExcludeTags = @() }) }
$r2c = Resolve-ActiveTagProfile $tp2c
Check 'P2-4d Active matches profile' ([bool]($r2c.Found -and $r2c.Name -eq 'Download' -and (@($r2c.IncludeTags) -contains 'Fast')))

$r2d = Resolve-ActiveTagProfile ([pscustomobject]@{ Active = ''; Profiles = @() })
Check 'P2-4e no profiles -> Found=false' ([bool](-not $r2d.Found))

# ---- 3. hashtable TagProfiles (IDictionary) ----
$tp3 = @{ Active = 'H'; Profiles = @(@{ Name = 'H'; IncludeTags = @('X'); ExcludeTags = @('Y') }) }
$r3 = Resolve-ActiveTagProfile $tp3
Check 'P2-1a hashtable profile resolve' ([bool]($r3.Found -and (@($r3.IncludeTags) -contains 'X')))

# ---- 4. Test-NodeTagAllowed semantic regression ----
$v = Test-NodeTagAllowed -NodeTags @('JP','Fast') -IncludeTags @('JP','US') -ExcludeTags @('Backup')
Check 'T02a Include OR hit' ([bool]$v.Ok)
$v = Test-NodeTagAllowed -NodeTags @('JP','Backup') -IncludeTags @('JP') -ExcludeTags @('Backup')
Check 'T06 Exclude wins' ([bool](-not $v.Ok))

Write-Output ''
Write-Output ('RESULT: ' + $(if ($script:fail -eq 0) { 'ALL PASS' } else { "$script:fail FAILED" }))
exit $(if ($script:fail -eq 0) { 0 } else { 1 })

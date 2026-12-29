<#
.SYNOPSIS
    Selftest of qdrant_snapshot_backup.ps1 decision blocks — REAL code extracted from the script,
    fake inputs. No Qdrant request, no snapshot, no network.

.DESCRIPTION
    Covers the decision blocks of qdrant_snapshot_backup.ps1 — REAL code extracted from the script,
    fake inputs:
      T1  orphan cleanup (2026-11-26): v1.20.2 returns creation_time NULL -> the UTC build time is
          taken from the snapshot NAME; today's leftover must be KEPT (the REUSE path needs it), only
          >48h goes. 2026-12-28: under -WhatIf nothing is deleted server-side (the block runs before
          the retention gate and used to delete on every dry-run of the evening pass).
      T2  transit volume (2026-11-26): candidates must keep snapshot + margin + max(floor GB, floor
          %) free, and the script REFUSES when no candidate qualifies (no silent fallback to %TEMP%).
      T3  NO-TRANSIT (2026-11-26): the server-side file is read in place only when it exists with
          the exact size the API reports; anything else falls back to the download.
      T4  POST answered with an error (2026-11-26): the snapshot the server stored during the call
          is the one used.
      T5  SERVER-VOLUME GUARD (2026-12-04): the F: snapshot volume is checked on its ARRIVAL state
          (free - expected artifact vs the floor), the creation is REFUSED when the floor would be
          breached, WhatIf only announces it, and an unmeasurable volume = unknown = no gesture.
      T6  UPLOAD TOKEN REFRESH (2026-12-04): the Drive access token lives 3599 s and a 277 Go upload
          takes ~9 h — the chunks ride the resumable session URI but the FINAL server-side listing
          used the start token -> 401 (rc=3) on 9 consecutive nights. The token is refreshed before
          that listing; the negative control reproduces the refusal.
      T8  WAIT AFTER A CLIENT TIMEOUT (2026-12-21): the 01:17Z run died at 28 800 s (FATAL) while the
          engine was still writing the archive. On a client timeout the run now polls the listing
          until the artifact of THAT call is finalised, within -CreateWaitSec and the run budget
          (3 h 43 to 5 h 18 were needed on 2026-12-21 after the 09:17:10Z timeout). An HTTP answer, another
          error or an exhausted wait still end FATAL.
      T9  EVENING-PASS REFERENCE DATE (2026-12-25): the day's copy lands AFTER the last sweep of the day
          (2026-12-24: UPLOAD_DONE 22:52 local, last sweep 19:17 local) and the calendar date has rolled
          over by the next sweep -> the old "a dir named TODAY" requirement could not be met at any sweep
          time. The evening pass now targets the NEWEST DELIVERED copy within -RetentionRefMaxAgeHours;
          a stale delivery is refused, the SA GATE still verifies the reference server-side, and only
          the dirs STRICTLY OLDER than it are deletion candidates (nightly rule unchanged).
      T10 EVENING-PASS KEEP SET (2026-12-28): -DailyKeep was IGNORED by the evening pass — with
          -DailyKeep 3 the dry-run rendered the same 13 deletions as with the default, in a path that
          deletes PERMANENTLY. The DailyKeep - 1 newest CONFIRMED copies older than the reference now
          join the keep set; an empty residue dir is not a copy and never takes a slot.
      T11 KEPT-COPY CONFIRMATION (2026-12-28, review of the first T10 patch): a keep slot was granted
          on a LOCAL test (a .snapshot file in the G: mirror) while an offsite delivery is a
          SERVER-SIDE property and the SA GATE verified the reference alone. Every kept copy is now
          confirmed where the truth of the destination lives; an UNCONFIRMED copy takes no slot and
          is protected from deletion; offsite, a dir without a snapshot file is never deleted.
      T12 BATCH CAP (2026-12-29, maintainer's letter "effacement par lots"): -RetentionMaxDeletes caps
          the day dirs ONE run deletes; the rest is left by name for the next run. 0 = no cap. Under
          -WhatIf nothing is deleted, so the dry-run still lists EVERY candidate.
    Extraction = text between two unique WHOLE lines of the script, so a refactor that moves or
    re-indents a block fails loudly here instead of silently testing stale code.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File snapshot_backup_selftest.ps1
    pwsh -NoProfile -File snapshot_backup_selftest.ps1
#>
[CmdletBinding()]
param(
    [string]$ScriptPath = ''
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
# Resolved here, not in the param default: $PSScriptRoot is EMPTY there under Windows PowerShell 5.1.
if ([string]::IsNullOrWhiteSpace($ScriptPath)) { $ScriptPath = Join-Path $PSScriptRoot '..\qdrant_snapshot_backup.ps1' }

$src = Get-Content -LiteralPath $ScriptPath -Raw
$lines = @($src -split "`r?`n")

function Find-Line {
    param([string]$Needle)
    $hits = @($lines | Where-Object { $_.TrimEnd() -ceq $Needle })
    if ($hits.Count -ne 1) { throw "marker line '$Needle' found $($hits.Count) time(s) in $ScriptPath (expected exactly 1)" }
    for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i].TrimEnd() -ceq $Needle) { return $i } }
}

function Get-Block {
    param([string]$From, [string]$Before)
    $a = Find-Line $From
    $b = Find-Line $Before
    if ($b -le $a) { throw "block '$From' must come before '$Before'" }
    return ($lines[$a..($b - 1)] -join "`n")
}

function Get-BlockThrough {
    # From a unique line to N lines after another unique line (for a block whose closing line is not unique).
    param([string]$From, [string]$Through, [int]$Extra = 0)
    $a = Find-Line $From
    $b = Find-Line $Through
    if ($b -le $a) { throw "block '$From' must come before '$Through'" }
    return ($lines[$a..($b + $Extra)] -join "`n")
}

$script:failures = 0
$script:checks = 0
function Assert {
    param([bool]$Cond, [string]$Label)
    $script:checks++
    if ($Cond) { Write-Host "  ok   $Label" } else { Write-Host "  FAIL $Label" -ForegroundColor Red; $script:failures++ }
}

# ---- mocks shared by the blocks (a function shadows the cmdlet of the same name) ----
$script:log = @()
function Write-Log { param([string]$Message, [string]$Level = 'INFO') $script:log += "[$Level] $Message" }
$script:deleted = @()
$script:getResult = $null
function Invoke-RestMethod {
    param($Uri, $Headers, $Method, $TimeoutSec)
    if ("$Method" -eq 'Delete') { $script:deleted += ("$Uri" -replace '^.*/', ''); return $null }
    return $script:getResult
}
# Fixed clock, UTC: the blocks call (Get-Date).ToUniversalTime().AddHours(-48).
function Get-Date { return [datetime]::SpecifyKind([datetime]'2026-11-26T12:00:00', 'Utc') }
$script:drives = @{}
function Get-DriveSpace {
    param([string]$Path)
    $root = [System.IO.Path]::GetPathRoot($Path)
    if (-not $script:drives.ContainsKey($root)) { throw "drive $root not found (fake)" }
    return $script:drives[$root]
}

[int64]$GB = 1GB
[int64]$SNAP = 247857645568

Write-Host 'T1  orphan cleanup (creation_time NULL -> name; today''s leftover kept)'
$t1 = Get-Block '    $orphCutoff = (Get-Date).ToUniversalTime().AddHours(-48)' '    # Always log the summary: a silent success is indistinguishable from "block never ran".'
$orphList = @{ result = @(
        [pscustomobject]@{ name = 'c-1-2026-11-26-01-17-06-0.snapshot'; creation_time = $null;                  size = $SNAP }   # today's leftover: KEEP (REUSE path)
        [pscustomobject]@{ name = 'c-1-2026-11-23-01-17-01-1.snapshot'; creation_time = $null;                  size = 1 }        # 3 days: DELETE
        [pscustomobject]@{ name = 'c-1-2026-11-24-13-00-00-0.snapshot'; creation_time = $null;                  size = 1 }        # 47 h old: KEEP
        [pscustomobject]@{ name = 'c-1-2026-11-24-11-59-59-0.snapshot'; creation_time = $null;                  size = 1 }        # 48 h + 1 s: DELETE
        [pscustomobject]@{ name = 'c-1-2026-11-20-10-00-00-0.snapshot'; creation_time = '2026-11-20T10:00:00Z'; size = 1 }        # creation_time present: DELETE
        [pscustomobject]@{ name = 'no-date-here.snapshot';             creation_time = $null;                  size = 1 }        # unparseable: SKIP
    ) }
$QdrantUrl = 'http://x'; $Collection = 'c'; $headers = @{}
. ([scriptblock]::Create($t1))
$expectDel = @('c-1-2026-11-20-10-00-00-0.snapshot', 'c-1-2026-11-23-01-17-01-1.snapshot', 'c-1-2026-11-24-11-59-59-0.snapshot')
$gotDel = (@($script:deleted | Sort-Object) -join ',')
Assert ($gotDel -eq (@($expectDel | Sort-Object) -join ',')) "deleted = exactly the 3 expired (got: $gotDel)"
Assert ($orphDeleted -eq 3) "orphDeleted = 3 (got $orphDeleted)"
# b) -WhatIf: a dry-run deletes NOTHING server-side (2026-12-28). This block runs before the
#    retention gate and used to issue a REAL DELETE on every dry-run of the evening pass.
$script:deleted = @(); $script:log = @()
$WhatIfPreference = $true
. ([scriptblock]::Create($t1))
$WhatIfPreference = $false
Assert ($script:deleted.Count -eq 0) "WhatIf: no server-side delete (got $($script:deleted.Count))"
Assert ($orphDeleted -eq 0) "WhatIf: orphDeleted = 0 (got $orphDeleted)"
$announced = @($script:log | Where-Object { $_ -match 'WhatIf: would delete server-side orphan snapshot' })
Assert (($announced.Count -eq 3) -and (@($announced | Where-Object { $_ -match '2026-11-23-01-17-01-1|2026-11-24-11-59-59|2026-11-20-10-00-00' }).Count -eq 3)) "WhatIf: the 3 expired snapshots are announced, not deleted (got $($announced.Count))"
# (the summary line "Orphan cleanup: N deleted of ..." sits AFTER the extracted block — it is
#  written by the nightly log, not by this unit)
# c) control: the same block, without WhatIf, deletes again (the b) result is not a dead block).
$script:deleted = @()
. ([scriptblock]::Create($t1))
Assert ($script:deleted.Count -eq 3) "control: without WhatIf the 3 expired snapshots are deleted (got $($script:deleted.Count))"

Write-Host 'T2  transit volume (floor = max(GB, %) ; REFUSE when no candidate)'
$t2 = Get-Block '            $noTransitVolume = $false' '            if (-not (Test-Path $TempDir)) { New-Item -ItemType Directory -Path $TempDir -Force | Out-Null }'
$script:TempMarginGB = 30; $script:TempFloorGB = 50; $script:TempFloorPct = 6
$script:TempDirFallbacks = @('F:\qdrant-tmp'); $env:TEMP = 'C:\Users\x\AppData\Local\Temp'

# a) the evening of 2026-11-26 IF the in-place path did not apply: C: 324.2 GiB free of 3722 GiB;
#    F: 793.7 GiB free of 7418 GiB BEFORE the build, minus the 231 GiB snapshot the build just wrote
#    (this check runs AFTER the snapshot exists) = 562.8 GiB.
$script:log = @(); $script:drives = @{}
$script:drives['C:\'] = @{ Free = [int64](324.2 * $GB); Total = [int64](3722.0 * $GB) }
$script:drives['F:\'] = @{ Free = [int64](562.8 * $GB); Total = [int64](7418.0 * $GB) }
$TempDir = ''; $snapSize = $SNAP
. ([scriptblock]::Create($t2))
Assert ($noTransitVolume -eq $true) 'a) no candidate -> refuse (C: and F: both too tight)'
Assert (@($script:log | Where-Object { $_ -match 'Temp candidate skipped' }).Count -eq 2) 'a) both candidates logged as skipped'
Assert (@($script:log | Where-Object { $_ -match 'Temp volume selected' }).Count -eq 0) 'a) no volume selected'

# a2) the floor is a share of the volume: on F: (7.4 TiB) 6 % = 445 GiB, so a 793.7 GiB volume
#     passes BEFORE a build but not after one — unlike a flat 50 GB floor.
$script:log = @(); $script:drives = @{}
$script:drives['C:\'] = @{ Free = [int64](0.5 * $GB); Total = [int64](3722.0 * $GB) }
$script:drives['F:\'] = @{ Free = [int64](793.7 * $GB); Total = [int64](7418.0 * $GB) }
$TempDir = ''; $snapSize = $SNAP
. ([scriptblock]::Create($t2))
Assert (($noTransitVolume -eq $false) -and ($TempDir -eq 'F:\qdrant-tmp')) "a2) F: with its pre-build 793.7 GiB qualifies (got '$TempDir')"

# b) premise: PR #63's rule (floor 50 GB alone) WOULD have picked C: on the very same volumes.
Assert (([int64](324.2 * $GB) -ge ($SNAP + [int64]30 * $GB + [int64]50 * $GB))) 'b) premise: a 50 GB floor alone would have picked C: (the hole this closes)'

# c) a volume with real room is picked; the first qualifying candidate wins.
$script:log = @(); $script:drives = @{}
$script:drives['C:\'] = @{ Free = [int64](324.2 * $GB); Total = [int64](3722.0 * $GB) }
$script:drives['F:\'] = @{ Free = [int64](1200.0 * $GB); Total = [int64](7418.0 * $GB) }
$TempDir = ''; $snapSize = $SNAP
. ([scriptblock]::Create($t2))
Assert (($noTransitVolume -eq $false) -and ($TempDir -eq 'F:\qdrant-tmp')) "c) F: picked when it has room (got '$TempDir')"

# d) %TEMP% picked when it genuinely has room.
$script:log = @(); $script:drives = @{}
$script:drives['C:\'] = @{ Free = [int64](900.0 * $GB); Total = [int64](3722.0 * $GB) }
$TempDir = ''; $snapSize = $SNAP
. ([scriptblock]::Create($t2))
Assert (($noTransitVolume -eq $false) -and ($TempDir -eq $env:TEMP)) "d) %TEMP% picked when it has room (got '$TempDir')"

# e) explicit -TempDir: the loop is skipped, no refusal flag.
$script:log = @(); $script:drives = @{}
$TempDir = 'E:\somewhere'; $snapSize = $SNAP
. ([scriptblock]::Create($t2))
Assert (($noTransitVolume -eq $false) -and ($TempDir -eq 'E:\somewhere')) 'e) explicit -TempDir left untouched'

Write-Host 'T3  NO-TRANSIT decision (in place only on collection + name + exact size)'
# The `if ($directPath) {` block closes on a shared line (`        } else {`), not a unique one: take
# it through its last statement and close the block ourselves, then run it as a full statement.
$t3 = Get-BlockThrough '        $directPath = $null' '            Write-Log "NO-TRANSIT: fan-out reads the server-side snapshot file itself (no download, no temp copy): $directPath"' 0
$t3 = $t3 + "`n" + '        }'
Assert (([scriptblock]::Create($t3)).Ast.EndBlock.Statements.Count -ge 2) 'T3 block parses as a statement list'
$work = Join-Path ([System.IO.Path]::GetTempPath()) ("snap-selftest-" + [guid]::NewGuid().ToString('N'))
$Collection = 'c'
$null = New-Item -ItemType Directory -Path (Join-Path $work $Collection) -Force
try {
    $name = 'c-1-2026-11-26-01-17-06-0.snapshot'
    $f = Join-Path (Join-Path $work $Collection) $name
    [System.IO.File]::WriteAllBytes($f, (New-Object byte[] 4096))
    $ServerSnapshotLocalRoot = $work

    $snapName = $name; $snapSize = [int64]4096; $script:log = @(); $directPath = 'unset'; $tmpIsServerSide = $false; $tmp = $null; $sourceFile = $null; $newSnapshotSize = 0
    . ([scriptblock]::Create($t3))
    Assert (($directPath -eq $f) -and $tmpIsServerSide -and ($tmp -eq $f) -and ($sourceFile -eq $f) -and ($newSnapshotSize -eq 4096)) 'a) exact size -> read in place'
    Assert (@($script:log | Where-Object { $_ -match '^\[INFO\] NO-TRANSIT' }).Count -eq 1) 'a) NO-TRANSIT logged'

    $snapName = $name; $snapSize = [int64]4097; $script:log = @(); $directPath = 'unset'; $tmpIsServerSide = $false
    . ([scriptblock]::Create($t3))
    Assert (($null -eq $directPath) -and (-not $tmpIsServerSide)) 'b) size differs by 1 byte -> download path'
    Assert (@($script:log | Where-Object { $_ -match 'differs from the API' }).Count -eq 1) 'b) mismatch warned'

    $snapName = 'c-1-2026-11-26-01-17-07-0.snapshot'; $snapSize = [int64]4096; $script:log = @(); $directPath = 'unset'; $tmpIsServerSide = $false
    . ([scriptblock]::Create($t3))
    Assert ($null -eq $directPath) 'c) file absent -> download path'

    $snapName = $name; $snapSize = [int64]4096; $ServerSnapshotLocalRoot = '-'; $script:log = @(); $directPath = 'unset'; $tmpIsServerSide = $false
    . ([scriptblock]::Create($t3))
    Assert ($null -eq $directPath) 'd) root ''-'' disables the in-place path'
} finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
}

Write-Host 'T4  POST answered with an error: use the snapshot the server stored during the call'
# The catch body of the POST, minus its FATAL else-branch (an `exit 1` cannot run inside a test).
# Run it inside a real catch so `$_` is the POST error, as in the script.
$t4 = Get-BlockThrough '            $postErr = $_.Exception.Message' '                $createResp = [pscustomobject]@{ result = [pscustomobject]@{ name = $stored.name; size = $stored.size } }' 0
$t4 = $t4 + "`n" + '            }'
$t4sb = [scriptblock]::Create($t4)
$QdrantUrl = 'http://x'; $headers = @{}
$old  = 'c-1-2026-11-25-01-17-01-0.snapshot'      # yesterday's leftover, listed before AND after
$new  = 'c-1-2026-11-26-11-59-58-0.snapshot'      # built during the call (fixed clock = 12:00:00Z)
$late = 'c-1-2026-11-26-12-00-30-0.snapshot'      # built during the call too, later
# Dot-sourced INLINE (not inside a function: assignments there would stay function-local).

# a) the server stored an artifact during the call -> it is ours
$beforeNames = @($old)
$script:getResult = @{ result = @([pscustomobject]@{ name = $old; size = 5 }, [pscustomobject]@{ name = $new; size = 188416 }) }
$createResp = $null; $script:log = @()
try { throw 'Le code d etat de la reponse n a pas abouti : 500 (Internal Server Error).' } catch { . $t4sb }
Assert (($null -ne $createResp) -and ($createResp.result.name -eq $new) -and ($createResp.result.size -eq 188416)) "a) the artifact stored during the call is used (got '$($createResp.result.name)')"
Assert (@($script:log | Where-Object { $_ -match 'BUT the server stored' }).Count -eq 1) 'a) warned'

# b) timeout class: nothing new server-side (the build is still running) -> not tolerated
$beforeNames = @($old)
$script:getResult = @{ result = @([pscustomobject]@{ name = $old; size = 5 }) }
$createResp = $null; $script:log = @()
try { throw 'HttpClient.Timeout of 14400 seconds' } catch { . $t4sb }
Assert ($null -eq $createResp) 'b) nothing new -> stays FATAL (branch not executed here)'

# c) an artifact of today that ALREADY existed before the call is not credited to this call
$beforeNames = @($old, $new)
$script:getResult = @{ result = @([pscustomobject]@{ name = $old; size = 5 }, [pscustomobject]@{ name = $new; size = 188416 }) }
$createResp = $null; $script:log = @()
try { throw 'boom 500' } catch { . $t4sb }
Assert ($null -eq $createResp) 'c) pre-existing snapshot not credited to the call'

# d) two stored during the call -> the latest
$beforeNames = @($old)
$script:getResult = @{ result = @([pscustomobject]@{ name = $old; size = 5 }, [pscustomobject]@{ name = $new; size = 1 }, [pscustomobject]@{ name = $late; size = 2 }) }
$createResp = $null; $script:log = @()
try { throw 'boom 500' } catch { . $t4sb }
Assert (($null -ne $createResp) -and ($createResp.result.name -eq $late)) "d) latest of the call wins (got '$($createResp.result.name)')"

Write-Host 'T5  SERVER-VOLUME GUARD (arrival state on the F: snapshot volume)'
# The block is extracted from the script: the guard must REFUSE a creation whose arrival state
# would breach the floor (max of -ServerFloorGB and -ServerFloorPct % of the volume), and must
# NOT act when the volume cannot be measured (deaf probe = unknown, not a measured state).
$t5 = Get-Block '    # ---- SERVER-VOLUME GUARD (arrival state, 2026-12-04) ----' '    if ($serverVolumeGuard -eq ''REFUSED'') {'
Assert ($t5 -match 'SERVER-VOLUME GUARD') 'T5 block extracted'
$script:log = @(); $script:drives = @{}
# 2026-12-04 measured: F: total 8 001.42 Go, 516.97 Go free (6.4610 %) with the 04/12 artifact
# still in place; the 04/12 artifact itself is 277 157 662 208 B.
$script:drives['F:\'] = @{ Free = [int64](516.97 * $GB); Total = [int64](8001.42 * $GB) }
$ServerSnapshotLocalRoot = 'F:\Backups\qdrant\myia-ai-01\server-snapshots'
$ServerFloorGB = 50; $ServerFloorPct = 5; $SnapshotGrowthPct = 10
$srvList = @{ result = @([pscustomobject]@{ name = 'c-1-2026-12-04-01-17-06-0.snapshot'; size = [int64]277157662208 }) }
$reuse = $null; $WhatIfPreference = $false; $serverVolumeGuard = 'unset'
. ([scriptblock]::Create($t5))
Assert ($serverVolumeGuard -eq 'REFUSED') "a) arrival would breach the floor -> refused (got '$serverVolumeGuard')"
Assert (@($script:log | Where-Object { $_ -match '^\[ERROR\] FATAL: SERVER-VOLUME GUARD' }).Count -eq 1) 'a) refusal logged as FATAL'
Assert (@($script:log | Where-Object { $_ -match 'SERVER-VOLUME GUARD: ok' }).Count -eq 0) 'a) not reported as ok'

# b) same volume, artifact gone (the fan-out deleted it after the upload): the guard passes.
$script:log = @(); $script:drives = @{}
$script:drives['F:\'] = @{ Free = [int64](794.13 * $GB); Total = [int64](8001.42 * $GB) }
$reuse = $null; $WhatIfPreference = $false; $serverVolumeGuard = 'unset'
. ([scriptblock]::Create($t5))
Assert ($serverVolumeGuard -eq 'PASS') "b) room for the artifact -> pass (got '$serverVolumeGuard')"
Assert (@($script:log | Where-Object { $_ -match 'SERVER-VOLUME GUARD: ok' }).Count -eq 1) 'b) pass logged'

# c) WhatIf: the refusal is announced, nothing is refused (a dry-run must not fail).
$script:log = @(); $script:drives = @{}
$script:drives['F:\'] = @{ Free = [int64](516.97 * $GB); Total = [int64](8001.42 * $GB) }
$reuse = $null; $WhatIfPreference = $true; $serverVolumeGuard = 'unset'
. ([scriptblock]::Create($t5))
Assert ($serverVolumeGuard -eq 'WOULD_REFUSE') "c) WhatIf -> would refuse (got '$serverVolumeGuard')"
Assert (@($script:log | Where-Object { $_ -match '^\[ERROR\]' }).Count -eq 0) 'c) no FATAL in WhatIf'

# d) the volume cannot be measured -> unknown, the guard does not act.
$script:log = @(); $script:drives = @{}
$ServerSnapshotLocalRoot = 'Z:\absent-volume'
$reuse = $null; $WhatIfPreference = $false; $serverVolumeGuard = 'unset'
. ([scriptblock]::Create($t5))
Assert ($serverVolumeGuard -eq 'PASS') "d) unmeasurable volume -> no gesture (got '$serverVolumeGuard')"
Assert (@($script:log | Where-Object { $_ -match 'measurement unknown, guard not applied' }).Count -eq 1) 'd) unknown measurement logged'
$ServerSnapshotLocalRoot = 'F:\Backups\qdrant\myia-ai-01\server-snapshots'

# e) a REUSEd snapshot creates nothing -> the guard does not even measure.
$script:log = @(); $script:drives = @{}
$reuse = [pscustomobject]@{ name = 'c-1-2026-12-04-01-17-06-0.snapshot'; size = [int64]277157662208 }
$WhatIfPreference = $false; $serverVolumeGuard = 'unset'
. ([scriptblock]::Create($t5))
Assert ($serverVolumeGuard -eq 'PASS') "e) reuse -> no guard run (got '$serverVolumeGuard')"
Assert (@($script:log | Where-Object { $_ -match 'SERVER-VOLUME GUARD' }).Count -eq 0) 'e) nothing logged under reuse'

# f) 2026-12-09 — NO server-side snapshot listed (NO-TRANSIT deletes the artifact at the end of
# every run) -> the reference size is recovered from the most recent nightly journal. Without
# this the projection was "free" alone and the guard could pass a creation landing below the floor.
$script:log = @(); $script:drives = @{}
$script:drives['F:\'] = @{ Free = [int64](700 * $GB); Total = [int64](8001.42 * $GB) }
$srvList = @{ result = @() }
$reuse = $null; $WhatIfPreference = $false; $serverVolumeGuard = 'unset'
$fakeLogs = Join-Path ([System.IO.Path]::GetTempPath()) ('qdrant-guard-selftest-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $fakeLogs -Force | Out-Null
Set-Content -LiteralPath (Join-Path $fakeLogs 'snapshot-backup-20261208.log') -Encoding utf8 -Value @(
    '[2026-12-08T06:17:03+01:00] [INFO] Snapshot created: name=c-1-2026-12-08-01-17-06-5.snapshot serverSize=301037046272',
    '[2026-12-08T06:17:03+01:00] [INFO] Backup done')
$LogDir = $fakeLogs
. ([scriptblock]::Create($t5))
Assert ($serverVolumeGuard -eq 'REFUSED') "f) journal reference used -> refused (got '$serverVolumeGuard')"
Assert (@($script:log | Where-Object { $_ -match 'artifact reference 301037046272 B' }).Count -eq 1) 'f) journal reference logged'
Assert (@($script:log | Where-Object { $_ -match '^\[ERROR\] FATAL: SERVER-VOLUME GUARD' }).Count -eq 1) 'f) refusal logged as FATAL'
if ($fakeLogs.StartsWith([System.IO.Path]::GetTempPath()) -and (Test-Path -LiteralPath $fakeLogs)) {
    Remove-Item -LiteralPath $fakeLogs -Recurse -Force
}

# g) no journal readable either -> unknown size, the floor alone is checked (fail-safe, as before).
$script:log = @(); $script:drives = @{}
$script:drives['F:\'] = @{ Free = [int64](700 * $GB); Total = [int64](8001.42 * $GB) }
$srvList = @{ result = @() }
$reuse = $null; $WhatIfPreference = $false; $serverVolumeGuard = 'unset'
$LogDir = 'Z:\absent-guard-logs'
. ([scriptblock]::Create($t5))
Assert ($serverVolumeGuard -eq 'PASS') "g) no reference anywhere -> floor only, pass (got '$serverVolumeGuard')"
Assert (@($script:log | Where-Object { $_ -match 'no journal reference' }).Count -eq 1) 'g) blind spot still announced'
$LogDir = ''

Write-Host 'T6  UPLOAD TOKEN REFRESH (gdrive_user_upload.ps1 : verification finale apres un envoi de ~9 h)'
# Le jeton d'acces Drive vit expires_in = 3599 s (mesure 04/12) alors que l'envoi d'un cliche de
# 277 Go dure ~9 h. Les PUT par tranches s'authentifient par l'URI de session resumable (pas
# d'en-tete Authorization) => l'envoi aboutit, mais la lecture server-side FINALE, faite avec le
# jeton du DEBUT, repondait 401 (rc=3) les 9 nuits du 18/11 au 04/12 : le run ne survivait que
# par la 2e tentative (ALREADY_THERE). Les blocs ci-dessous sont le code REEL de l'uploader ; les
# stubs reproduisent le 401 quand l'en-tete porte le jeton de depart (controle negatif).
$uploaderPath = Join-Path (Split-Path $ScriptPath -Parent) 'utilities\gdrive_user_upload.ps1'
$uplines = @((Get-Content -LiteralPath $uploaderPath -Raw) -split "`r?`n")
function Find-Upline {
    param([string]$Needle)
    $hits = @($uplines | Where-Object { $_.TrimEnd() -ceq $Needle })
    if ($hits.Count -ne 1) { throw "uploader marker '$Needle' found $($hits.Count) time(s) in $uploaderPath (expected exactly 1)" }
    for ($i = 0; $i -lt $uplines.Count; $i++) { if ($uplines[$i].TrimEnd() -ceq $Needle) { return $i } }
}
$t6fn  = $uplines[(Find-Upline 'function Update-Auth {')..((Find-Upline '$tokLen = Update-Auth') - 1)] -join "`n"
$t6fin = $uplines[(Find-Upline 'Write-Output "AUTH_REFRESHED: access token longueur $(Update-Auth) (before final verification)"')..(Find-Upline 'Write-Output "UPLOAD_DONE: $leaf server=$srvSize o en $([Math]::Round($sw.Elapsed.TotalMinutes,1)) min"')] -join "`n"
Assert ($t6fn -match 'oauth2\.googleapis\.com/token') 'a) Update-Auth asks Google for a token'
Assert ($t6fn -match 'grant_type=refresh_token') 'a) Update-Auth uses the refresh grant'
Assert ($t6fn -match '\$script:H = @\{ Authorization = "Bearer') 'a) Update-Auth sets the Authorization header'
Assert (@($uplines | Where-Object { $_ -match 'oauth2\.googleapis\.com/token' }).Count -eq 1) 'a) ONE token request left in the uploader (the inline one is gone)'
Assert ($t6fin -match 'Update-Auth') 'b) the final verification refreshes the token'

# --- comportement : le jeton de depart est refuse (le 401 mesure), le bloc REEL passe -----
$script:authCalls = 0
function Invoke-RestMethod {
    param($Method, $Uri, $ContentType, $Body, $TimeoutSec)
    $script:authCalls++
    return [pscustomobject]@{ access_token = "tok-$($script:authCalls)"; expires_in = 3599 }
}
$tk = [pscustomobject]@{ client_id = 'id'; client_secret = 'secret'; refresh_token = 'refresh' }
$script:H = @{ Authorization = 'Bearer tok-0' }
function Find-ChildByName([string]$Name, [string]$ParentId, [bool]$Folder) {
    if ($script:H.Authorization -eq 'Bearer tok-1') { throw '401 (Unauthorized)' }
    return @([pscustomobject]@{ size = 277157662208 })
}
. ([scriptblock]::Create($t6fn))
$null = Update-Auth
Assert ($script:H.Authorization -eq 'Bearer tok-1') 'c) the start token lands in the Authorization header'
$refused = $false
try { $null = Find-ChildByName 'x.snapshot' 'day' $false } catch { $refused = $true }
Assert $refused 'd) control: the start token is REFUSED by the listing (the 9-night failure)'
$leaf = 'x.snapshot'; $dayFolderId = 'day'; $localSize = 277157662208; $sw = [Diagnostics.Stopwatch]::StartNew()
$t6out = @(. ([scriptblock]::Create($t6fin)))
Assert ($script:authCalls -eq 2) "e) the final block refreshed the token exactly once (calls=$($script:authCalls))"
Assert (@($t6out | Where-Object { "$_" -match '^AUTH_REFRESHED: access token longueur 5 \(before final verification\)$' }).Count -eq 1) 'e) the refresh is announced with the token LENGTH only'
Assert ($srvSize -eq $localSize) "f) final size verified server-side (got $srvSize)"
# g) les deux postes d'appel gardent leur @() : sans lui, PS 5.1 deroule le resultat en un objet
#    unique sans Count -> "fichier absent apres upload" (exit 5) et idempotence sautee.
foreach ($m in @('$existing = @(Find-ChildByName $leaf $dayFolderId $false)', '$fin = @(Find-ChildByName $leaf $dayFolderId $false)')) {
    $n = @($uplines | Where-Object { $_.TrimEnd() -ceq $m }).Count
    Assert ($n -eq 1) "g) array kept at the call site: $m (found $n)"
}

Write-Host 'T7  UPLOAD TRANSPORT ERROR (gdrive_user_upload.ps1 : une exception de transport entre dans la reprise)'
# Mesure 07/12 : « Error while copying content to a stream » a 95 % de l'envoi a tue l'essai ENTIER
# (exception non attrapee sur SendAsync) => 281,3 Go deja recus perdus, essai 2/2 reparti de zero.
# Le bloc ci-dessous est le code REEL : il doit rendre une forme UNIQUE @{Status;Resp;Error} avec
# Status = 0 sur exception, pour que l'appelant emprunte sa sonde 308 + reprise a l'octet recu.
$t7a = Find-Upline 'function Send-Chunk([byte[]]$Bytes, [int]$Count, [string]$RangeHdr) {'
$t7b = Find-Upline '        return @{ Status = 0; Resp = $null; Error = $_.Exception.Message }'
$t7fn = $uplines[$t7a..($t7b + 2)] -join "`n"
. ([scriptblock]::Create($t7fn))
Assert ($t7fn -match '\} catch \{') 'a) Send-Chunk catches (the uncaught exception is the defect)'
Assert (@($uplines | Where-Object { $_ -match 'return @\{ Status =' }).Count -eq 2) 'a) both branches return the SAME shape'
Assert (@($uplines | Where-Object { $_ -match '\$respMsg\.StatusCode|\$probe\.StatusCode' }).Count -eq 0) 'a) no call site still reads a bare HttpResponseMessage'
Assert (@($uplines | Where-Object { $_ -match '^\s*\$status = \$r\.Status\s*$' }).Count -eq 1) 'a) chunk loop reads the status of the unique shape'
Assert (@($uplines | Where-Object { $_ -match '^\s*if \(\$probe\.Status -eq 308\) \{\s*$' }).Count -eq 1) 'a) resume probe checks Status (not StatusCode)'

# --- comportement : exception de transport -> Status 0, aucun throw ------------------
# PS 5.1 ne charge pas System.Net.Http par defaut (l'uploader, lui, exige PS 7) : le test
# charge l'assembly pour exercer le MEME code sous les deux moteurs.
if (-not ('System.Net.Http.HttpRequestMessage' -as [type])) { Add-Type -AssemblyName System.Net.Http }
$script:sessionUri = 'https://example.invalid/session'
$script:hc = [pscustomobject]@{}
$script:hc | Add-Member -MemberType ScriptMethod -Name SendAsync -Value {
    param($req)
    throw [System.Net.Http.HttpRequestException]::new('Error while copying content to a stream.')
}
$threw = $false; $r = $null
try { $r = Send-Chunk ([byte[]](1, 2, 3)) 3 'bytes 0-2/3' } catch { $threw = $true }
Assert (-not $threw) 'b) a transport exception does NOT escape (control: it killed the 07/12 run)'
Assert ($null -ne $r -and $r.Status -eq 0) "b) transport failure reported as Status 0 (got '$($r.Status)')"
Assert ($null -ne $r -and "$($r.Error)" -match 'copying content to a stream') 'b) the reason is carried, not swallowed'
Assert ($null -ne $r -and $null -eq $r.Resp) 'b) no response object on transport failure'

# --- comportement : 308 intact -> Status 308 + response ------------------------------
$script:hc = [pscustomobject]@{}
$script:hc | Add-Member -MemberType ScriptMethod -Name SendAsync -Value {
    param($req)
    return [System.Threading.Tasks.Task]::FromResult([pscustomobject]@{ StatusCode = 308 })
}
$r = Send-Chunk ([byte[]](1, 2, 3)) 3 'bytes 0-2/3'
Assert ($r.Status -eq 308) "c) a 308 still reports its status (got $($r.Status))"
Assert ($null -ne $r.Resp) 'c) the response object is handed to the caller (Range is read from it)'
Assert ($null -eq $r.Error) 'c) no error on the nominal path'

Write-Host 'T8  WAIT AFTER A CLIENT TIMEOUT (qdrant_snapshot_backup.ps1 : the 21/12 run died at 28 800 s while the engine was still busy)'
# Measured 2026-12-21: the 01:17Z run gave up at 09:17:10Z ("The request was canceled due to the
# configured HttpClient.Timeout of 28800 seconds elapsing.", FATAL) while the engine kept writing
# the archive (last write 12:01:32Z) and then checksummed it. GET .../snapshots lists FINALIZED
# snapshots only, so the artifact stayed invisible and the fan-out waited for a manual relaunch.
# The function below is the REAL code; clock, sleep and listing are fake.
$t8 = Get-Block 'function Wait-SnapshotAfterClientTimeout {' '# Destinations: list of @{ Name; Root } where Root/<date>/ holds the .snapshot files.'
Assert ($t8 -match '(?s)function Wait-SnapshotAfterClientTimeout \{.*return \$null\s*\}\s*$') 'a) T8 function extracted whole'
Assert (@($lines | Where-Object { $_ -match 'Wait-SnapshotAfterClientTimeout -ErrorRecord \$_ -PostErr \$postErr -BeforeNames \$beforeNames' }).Count -eq 1) 'a) the FATAL branch of the POST calls the wait'
Assert (@($lines | Where-Object { $_ -match 'FATAL: snapshot creation failed: \$postErr' }).Count -eq 1) 'a) ONE FATAL line on the POST, after the wait'
Assert (@($lines | Where-Object { $_ -match '^\$runStartUtc = ' }).Count -eq 1) 'a) the run start is stamped once'
foreach ($p in @('[int]$CreateWaitSec  = 21600,', '[int]$CreatePollSec  = 300,', '[int]$RunBudgetSec   = 50400,')) {
    Assert (@($lines | Where-Object { $_.Trim() -ceq $p }).Count -eq 1) "a) parameter declared once: $p"
}
. ([scriptblock]::Create($t8))
# Fakes: a clock that only the fake sleep advances, and a listing that answers from a queue.
$script:runStart  = [datetime]::SpecifyKind([datetime]'2026-12-21T01:17:01', 'Utc')   # schtask trigger
$script:postStart = [datetime]::SpecifyKind([datetime]'2026-12-21T01:17:04', 'Utc')   # POST sent
$script:gaveUp    = [datetime]::SpecifyKind([datetime]'2026-12-21T09:17:10', 'Utc')   # measured client timeout
$old = 'c-1-2026-12-20-01-17-01-0.snapshot'
$new = 'c-1-2026-12-21-01-17-09-5.snapshot'                                        # the artifact of the call (build time 01:17:09Z)
$SIZE = [int64]365347535360                                                       # the 21/12 archive, bytes
$emptyListing = @{ result = @() }
$fullListing  = @{ result = @([pscustomobject]@{ name = $new; creation_time = $null; size = $SIZE }) }
function Get-Date { return $script:now }
function Start-Sleep { param($Seconds) $script:sleeps += [int]$Seconds; $script:now = $script:now.AddSeconds([int]$Seconds) }
function Invoke-RestMethod {
    param($Uri, $Headers, $Method, $TimeoutSec)
    if ("$Method" -ne 'Get') { throw "unexpected $Method $Uri (fake)" }
    $script:polls++
    $item = $script:lastListing
    if ($script:queue.Count -gt 0) { $item = $script:queue[0]; $script:queue = @($script:queue | Select-Object -Skip 1) }
    if ($item -is [Exception]) { throw $item }
    return $item
}
function Reset-Wait { param([datetime]$Now = $script:gaveUp) $script:now = $Now; $script:sleeps = @(); $script:polls = 0; $script:queue = @(); $script:lastListing = $emptyListing; $script:log = @() }
function New-Err([Exception]$Exception) { return [System.Management.Automation.ErrorRecord]::new($Exception, 'irrelevant', [System.Management.Automation.ErrorCategory]::OperationTimeout, $null) }
$errP7  = New-Err ([System.Threading.Tasks.TaskCanceledException]::new('The request was canceled due to the configured HttpClient.Timeout of 28800 seconds elapsing.'))
$errP51 = New-Err ([System.Net.WebException]::new("L'operation a expire.", [System.Net.WebExceptionStatus]::Timeout))
# The PowerShell 7 shape on an HTTP answer: an exception carrying the response (HttpResponseMessage).
class FakeHttpAnswer : System.Exception { [object]$Response }
$exHttp = [FakeHttpAnswer]::new(); $exHttp.Response = [pscustomobject]@{ StatusCode = 500 }
$errHttp = New-Err $exHttp
function Invoke-Wait {
    param($Err, [string]$Msg, [object[]]$Before = @($old), [int]$WaitSec = 21600, [int]$PollSec = 300, [int]$BudgetSec = 50400, [datetime]$Start = $script:postStart)
    return Wait-SnapshotAfterClientTimeout -ErrorRecord $Err -PostErr $Msg -BeforeNames $Before -PostStartedUtc $Start -RunStartUtc $script:runStart -QdrantUrl 'http://x' -Headers @{ 'api-key' = 'fake' } -Collection 'c' -CreateTimeoutSec 28800 -CreateWaitSec $WaitSec -CreatePollSec $PollSec -RunBudgetSec $BudgetSec
}
$msg = 'The request was canceled due to the configured HttpClient.Timeout of 28800 seconds elapsing.'

# b) the 21/12 timeline: nothing listed twice, the artifact at the 3rd poll -> it is used.
Reset-Wait; $script:queue = @($emptyListing, $emptyListing); $script:lastListing = $fullListing
$r = Invoke-Wait $errP7 $msg
Assert (($null -ne $r) -and ($r.result.name -eq $new) -and ([int64]$r.result.size -eq $SIZE)) "b) the artifact listed after the timeout is handed over (got '$($r.result.name)')"
Assert (($script:sleeps -join ',') -eq '300,300,300') "b) three polls, 300 s apart (got '$($script:sleeps -join ',')')"
Assert (@($script:log | Where-Object { $_ -match '^\[WARN\] POST create snapshot: client gave up after 28806 s' }).Count -eq 1) 'b) the timeout and the wait are announced'
Assert (@($script:log | Where-Object { $_ -match 'for up to 21591 s' }).Count -eq 1) 'b) the wait is capped by the run budget (14 h - the 8 h already spent), not by -CreateWaitSec'
Assert (@($script:log | Where-Object { $_ -match '^\[INFO\] snapshot not listed yet' }).Count -eq 2) 'b) each empty poll is logged'
Assert (@($script:log | Where-Object { $_ -match 'BUT the server finished the snapshot' }).Count -eq 1) 'b) the recovery is logged once'

# c) nothing listed within -CreateWaitSec -> $null (the caller keeps FATAL, REUSE follows).
Reset-Wait
$r = Invoke-Wait $errP7 $msg -WaitSec 900
Assert ($null -eq $r) 'c) nothing listed in time -> $null'
Assert ((($script:sleeps | Measure-Object -Sum).Sum) -eq 900 -and $script:polls -eq 3) "c) waited exactly the budget: 900 s, 3 polls (got $(($script:sleeps | Measure-Object -Sum).Sum) s, $($script:polls) polls)"
Assert (@($script:log | Where-Object { $_ -match 'still not listed after 900 s' }).Count -eq 1) 'c) the give-up is logged'

# d) the server ANSWERED (500) and stored nothing: the build is over -> no wait.
Reset-Wait
$r = Invoke-Wait $errHttp 'Le code d etat de la reponse n a pas abouti : 500 (Internal Server Error).'
Assert (($null -eq $r) -and $script:sleeps.Count -eq 0 -and $script:polls -eq 0 -and $script:log.Count -eq 0) 'd) an HTTP status -> $null at once, no poll'

# e) not a timeout (the connection dropped early): old behaviour, no wait.
Reset-Wait -Now $script:postStart.AddSeconds(120)
$r = Invoke-Wait $errP7 'Underlying connection closed'
Assert (($null -eq $r) -and $script:sleeps.Count -eq 0) 'e) an early transport error -> $null at once'

# f) the clock reached -CreateTimeoutSec with an unrecognized message -> still a timeout.
Reset-Wait
$r = Invoke-Wait $errP7 'boom' -WaitSec 600 -PollSec 60
Assert (($null -eq $r) -and $script:polls -eq 10) "f) elapsed >= CreateTimeoutSec -> wait path (polls=$($script:polls))"

# g) French .NET wording (Windows PowerShell 5.1 on a French host), clock far from the timeout.
Reset-Wait -Now $script:postStart.AddSeconds(5); $script:lastListing = $fullListing
$r = Invoke-Wait $errP51 "L'operation a expire."
Assert (($null -ne $r) -and ($r.result.name -eq $new) -and $script:sleeps.Count -eq 1) 'g) the localized timeout is recognised by its message'

# h) an artifact that ALREADY existed before the call is never credited to it.
Reset-Wait; $script:lastListing = $fullListing
$r = Invoke-Wait $errP7 $msg -Before @($old, $new) -WaitSec 600
Assert (($null -eq $r) -and $script:polls -eq 2) 'h) a pre-existing snapshot is not credited'

# i) a snapshot built BEFORE the call started is not credited either.
Reset-Wait; $script:lastListing = @{ result = @([pscustomobject]@{ name = 'c-1-2026-12-21-01-16-59-5.snapshot'; creation_time = $null; size = $SIZE }) }
$r = Invoke-Wait $errP7 $msg -WaitSec 600
Assert (($null -eq $r) -and $script:polls -eq 2) 'i) a build time before the POST is not credited'

# j) no snapshot at all before the call (the usual nightly case: yesterday's is gone) -> binds and credits.
Reset-Wait; $script:lastListing = $fullListing
$r = Invoke-Wait $errP7 $msg -Before @()
Assert (($null -ne $r) -and ($r.result.name -eq $new)) 'j) an empty before-list binds and the artifact is credited'

# k) the run has no budget left (14 h old) -> no wait, even on a timeout.
Reset-Wait -Now ([datetime]::SpecifyKind([datetime]'2026-12-21T15:17:10', 'Utc'))
$r = Invoke-Wait $errP7 $msg
Assert (($null -eq $r) -and $script:sleeps.Count -eq 0 -and (@($script:log | Where-Object { $_ -match 'no budget left to wait' }).Count -eq 1)) 'k) a 14 h old run does not wait'

# l) -CreateWaitSec 0 disables the wait (the old behaviour).
Reset-Wait
$r = Invoke-Wait $errP7 $msg -WaitSec 0
Assert (($null -eq $r) -and $script:sleeps.Count -eq 0 -and $script:log.Count -eq 0) 'l) -CreateWaitSec 0 -> FATAL at once'

# m) a listing call that fails (engine busy) is tolerated: the next poll finds the artifact.
Reset-Wait; $script:queue = @(([System.Net.WebException]::new('busy', [System.Net.WebExceptionStatus]::Timeout))); $script:lastListing = $fullListing
$r = Invoke-Wait $errP7 $msg
Assert (($null -ne $r) -and ($r.result.name -eq $new) -and $script:sleeps.Count -eq 2) 'm) a failed listing poll does not end the wait'

Write-Host 'T9  EVENING-PASS REFERENCE DATE (2026-12-25: the day''s copy lands after the last sweep of the day)'
# Measured 2026-12-24: UPLOAD_DONE 21:52Z = 22:52 local while the last sweep is 19:17 local, and the
# next sweep (01:17 local) finds the calendar date rolled over -> the old "a dir named TODAY"
# requirement could not be met at ANY sweep time since 2026-12-21 (last rotation 2026-12-11).
# The evening pass now targets the newest DELIVERED copy within -RetentionRefMaxAgeHours, and only
# the dirs STRICTLY OLDER than that copy are deletion candidates. Both functions are the REAL code.
$t9a = Get-Block 'function Get-EveningPassRefDate {' '# ---- END Get-EveningPassRefDate ----'
$t9b = Get-Block 'function Get-RetentionDeleteCandidates {' '# ---- END Get-RetentionDeleteCandidates ----'
Assert ($t9a -match '(?s)^function Get-EveningPassRefDate \{.*\}\s*$') 'a) Get-EveningPassRefDate extracted whole'
Assert ($t9b -match '(?s)^function Get-RetentionDeleteCandidates \{.*\}\s*$') 'a) Get-RetentionDeleteCandidates extracted whole'
Assert (@($lines | Where-Object { $_ -match 'Get-EveningPassRefDate -Destinations \$destinations -MaxAgeHours \$RetentionRefMaxAgeHours -Now \(Get-Date\)' }).Count -eq 1) 'a) the evening pass computes its reference date once'
Assert (@($lines | Where-Object { $_ -match '^\s+\$newestKept = \$refDate\s*$' }).Count -eq 1) 'a) the SA GATE of the evening pass targets the reference copy'
Assert (@($lines | Where-Object { $_ -match 'Get-RetentionDeleteCandidates -DayDirs @\(\$dayDirs\)' }).Count -eq 1) 'a) the deletion loop iterates over the candidates'
Assert (@($lines | Where-Object { $_ -match 'if \(\$RetentionOnly -and \$eveningPassSkip\) \{' }).Count -eq 1) 'a) a pass without a fresh copy exits before any deletion'
Assert (@($lines | Where-Object { $_.Trim() -ceq '[int]$RetentionRefMaxAgeHours = 36,' }).Count -eq 1) 'a) parameter declared once (default 36 h)'
Assert (@($lines | Where-Object { $_ -match 'helper or key absent . evening pass SKIPPED \(fail-safe: nothing deleted\)' }).Count -eq 1) 'a) without the verifier the evening pass is SKIPPED (fail-safe)'
Assert (@($lines | Where-Object { $_ -match 'SA gate: helper or key absent . offsite retention proceeds WITHOUT server-side confirmation' }).Count -eq 1) 'a) the nightly pass keeps its legacy behaviour without the verifier'
. ([scriptblock]::Create($t9a))
. ([scriptblock]::Create($t9b))

$t9root = Join-Path ([System.IO.Path]::GetTempPath()) ('qdrant-refdate-selftest-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
# The offsite root as the 01:17 local sweep of 2026-12-25 sees it: the dir of the day, EMPTY (the
# nightly has just started; its upload comes ~10 h later), the copy delivered the day before at
# 22:52 local, an empty residue of a failed night, and two older delivered copies.
foreach ($day in @('2026-12-25', '2026-12-24', '2026-12-23', '2026-12-21', '2026-12-20')) {
    New-Item -ItemType Directory -Path (Join-Path $t9root $day) -Force | Out-Null
}
foreach ($day in @('2026-12-24', '2026-12-21', '2026-12-20')) {
    Set-Content -LiteralPath (Join-Path $t9root "$day\c-1-$day-01-17-13-0.snapshot") -Value 'fake' -Encoding utf8
}
$dests = @(@{ Name = 'offsite'; Root = $t9root })

# b) the 01:17 local sweep: the newest DELIVERED copy is yesterday's, 25.3 h from its midnight.
$r = Get-EveningPassRefDate -Destinations $dests -MaxAgeHours 36 -Now ([datetime]'2026-12-25T01:17:00')
Assert ($r -eq '2026-12-24') "b) 01:17 local -> the copy delivered the day before (got '$r')"
# c) the 07:17 local sweep still qualifies (31.3 h).
$r = Get-EveningPassRefDate -Destinations $dests -MaxAgeHours 36 -Now ([datetime]'2026-12-25T07:17:00')
Assert ($r -eq '2026-12-24') "c) 07:17 local -> same reference (got '$r')"
# d) the 13:17 local sweep is past the bound (37.3 h): nothing qualifies -> nothing is deleted.
$r = Get-EveningPassRefDate -Destinations $dests -MaxAgeHours 36 -Now ([datetime]'2026-12-25T13:17:00')
Assert ($null -eq $r) "d) 13:17 local -> out of bound, refused (got '$r')"
# e) exactly at the bound is accepted (the test is a strict 'greater than').
$r = Get-EveningPassRefDate -Destinations $dests -MaxAgeHours 36 -Now ([datetime]'2026-12-25T12:00:00')
Assert ($r -eq '2026-12-24') "e) exactly 36 h -> accepted (got '$r')"
# f) the day's dir holding a file (its upload in flight, 13:17 local) is the newest delivered one:
#    the SA GATE then refuses it server-side (size mismatch) — the refusal is not this function's.
$inflight = Join-Path $t9root '2026-12-25\c-1-2026-12-25-01-17-13-0.snapshot'
Set-Content -LiteralPath $inflight -Value 'partial' -Encoding utf8
$r = Get-EveningPassRefDate -Destinations $dests -MaxAgeHours 36 -Now ([datetime]'2026-12-25T13:17:00')
Assert ($r -eq '2026-12-25') "f) a file in the day's dir -> that copy is the reference (got '$r')"
Remove-Item -LiteralPath $inflight -Force
# g) no delivered copy at all (a root of empty dirs) -> $null; a missing root -> $null, no throw.
$r = Get-EveningPassRefDate -Destinations @(@{ Name = 'offsite'; Root = (Join-Path $t9root '2026-12-23') }) -MaxAgeHours 36 -Now ([datetime]'2026-12-25T01:17:00')
Assert ($null -eq $r) "g) empty dirs only -> refused (got '$r')"
$r = Get-EveningPassRefDate -Destinations @(@{ Name = 'offsite'; Root = 'Z:\absent-root' }) -MaxAgeHours 36 -Now ([datetime]'2026-12-25T01:17:00')
Assert ($null -eq $r) "g) missing root -> refused, no throw (got '$r')"
# h) several destinations: the newest delivered copy of ANY of them wins.
$t9local = Join-Path $t9root 'local-root'
New-Item -ItemType Directory -Path (Join-Path $t9local '2026-12-19') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $t9local '2026-12-19\c-1-2026-12-19-01-17-09-5.snapshot') -Value 'fake' -Encoding utf8
$r = Get-EveningPassRefDate -Destinations @(@{ Name = 'offsite'; Root = $t9root }, @{ Name = 'local'; Root = $t9local }) -MaxAgeHours 36 -Now ([datetime]'2026-12-25T01:17:00')
Assert ($r -eq '2026-12-24') "h) the newest delivered copy across destinations (got '$r')"
# i) a stale delivery (the newest copy is 2 days old at 01:17 local) -> refused, older ones neither.
$stale = Join-Path $t9root 'stale-root'
New-Item -ItemType Directory -Path (Join-Path $stale '2026-12-22'), (Join-Path $stale '2026-12-20') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $stale '2026-12-22\c.snapshot'), (Join-Path $stale '2026-12-20\c.snapshot') -Value 'fake' -Encoding utf8
$r = Get-EveningPassRefDate -Destinations @(@{ Name = 'offsite'; Root = $stale }) -MaxAgeHours 36 -Now ([datetime]'2026-12-25T01:17:00')
Assert ($null -eq $r) "i) a 2-day-old delivery is refused (got '$r')"

# j) deletion candidates, evening pass: the reference copy AND anything newer are never candidates.
$t9dirs = @(Get-ChildItem -Path $t9root -Directory | Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}$' })
$keep = New-Object System.Collections.Generic.HashSet[string]
[void]$keep.Add('2026-12-24')
$c = @(Get-RetentionDeleteCandidates -DayDirs $t9dirs -Keep $keep -RefDate '2026-12-24' -EveningPass $true)
$cNames = ((@($c | ForEach-Object { $_.Name }) | Sort-Object) -join ',')
Assert ($cNames -eq '2026-12-20,2026-12-21,2026-12-23') "j) evening pass -> only the dirs strictly older than the reference (got '$cNames')"
# k) deletion candidates, nightly pass: unchanged — every dir outside the keep set.
$keep2 = New-Object System.Collections.Generic.HashSet[string]
[void]$keep2.Add('2026-12-25')
$c = @(Get-RetentionDeleteCandidates -DayDirs $t9dirs -Keep $keep2 -RefDate '2026-12-25' -EveningPass $false)
$cNames = ((@($c | ForEach-Object { $_.Name }) | Sort-Object) -join ',')
Assert ($cNames -eq '2026-12-20,2026-12-21,2026-12-23,2026-12-24') "k) nightly pass -> every dir outside keep (got '$cNames')"
# l) a single dir outside the keep set comes back as ONE element (not an unwrapped object).
$c = @(Get-RetentionDeleteCandidates -DayDirs @($t9dirs | Where-Object { $_.Name -eq '2026-12-20' }) -Keep $keep2 -RefDate '2026-12-25' -EveningPass $false)
Assert (($c.Count -eq 1) -and ($c[0].Name -eq '2026-12-20')) "l) one dir in, one candidate out (got $($c.Count))"

if ($t9root.StartsWith([System.IO.Path]::GetTempPath()) -and (Test-Path -LiteralPath $t9root)) {
    Remove-Item -LiteralPath $t9root -Recurse -Force
}

Write-Host 'T10 EVENING-PASS KEEP SET (2026-12-28: -DailyKeep was IGNORED by the evening pass)'
# Measured 2026-12-28: with 14 dated copies off site, the dry-run of -RetentionOnly rendered the
# SAME "13 would delete, kept=1" with -DailyKeep 3 as with the default: the evening pass kept the
# reference copy alone and never read the parameter, in a path that deletes PERMANENTLY. The
# DailyKeep - 1 newest CONFIRMED copies older than the reference now join the keep set (the
# confirmation oracle is T11; here the local presence of a file plays it). The
# function under test is the REAL code, extracted from the script.
$t10 = Get-Block 'function Get-EveningPassOlderKept {' '# ---- END Get-EveningPassOlderKept ----'
Assert ($t10 -match '(?s)^function Get-EveningPassOlderKept \{.*\}\s*$') 'a) Get-EveningPassOlderKept extracted whole'
Assert (@($lines | Where-Object { $_ -match 'Get-EveningPassOlderKept -DayDirs @\(\$dayDirs\) -RefDate \$refDate -DailyKeep \$DailyKeep' }).Count -eq 1) 'a) the evening pass adds the older kept copies to its keep set'
Assert (@($lines | Where-Object { $_ -match '^\s+\[void\]\$keep\.Add\(\$refDate\)\s*$' }).Count -eq 1) 'a) the reference copy is still added first'
. ([scriptblock]::Create($t10))

$t10root = Join-Path ([System.IO.Path]::GetTempPath()) ('qdrant-keepset-selftest-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
# The offsite root as the evening sweep of 2026-12-28 sees it: the delivered reference copy (28/12),
# two older delivered copies, an EMPTY residue of an aborted upload (24/12), two older delivered
# copies and one much older one.
foreach ($day in @('2026-12-28', '2026-12-27', '2026-12-26', '2026-12-24', '2026-12-21', '2026-12-20', '2026-12-11')) {
    New-Item -ItemType Directory -Path (Join-Path $t10root $day) -Force | Out-Null
}
foreach ($day in @('2026-12-28', '2026-12-27', '2026-12-26', '2026-12-21', '2026-12-20', '2026-12-11')) {
    Set-Content -LiteralPath (Join-Path $t10root "$day\c-1-$day-01-17-13-0.snapshot") -Value 'fake' -Encoding utf8
}
$t10dirs = @(Get-ChildItem -Path $t10root -Directory | Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}$' })

# b) DailyKeep = 1 (the default): nothing older is kept — the historical behaviour.
$r = @(Get-EveningPassOlderKept -DayDirs $t10dirs -RefDate '2026-12-28' -DailyKeep 1)
Assert ($r.Count -eq 0) "b) DailyKeep=1 -> nothing older kept (got $($r.Count))"
# c) DailyKeep = 3: the 2 newest delivered copies older than the reference.
$r = @(Get-EveningPassOlderKept -DayDirs $t10dirs -RefDate '2026-12-28' -DailyKeep 3)
Assert ((($r | Sort-Object) -join ',') -eq '2026-12-26,2026-12-27') "c) DailyKeep=3 -> the 2 newest delivered older copies (got '$($r -join ',')')"
# d) DailyKeep = 4: the empty residue (24/12) is NOT a copy and does not take a slot.
$r = @(Get-EveningPassOlderKept -DayDirs $t10dirs -RefDate '2026-12-28' -DailyKeep 4)
Assert ((($r | Sort-Object) -join ',') -eq '2026-12-21,2026-12-26,2026-12-27') "d) an empty residue dir never counts as a copy (got '$($r -join ',')')"
# e) DailyKeep larger than the number of delivered copies: all of them are kept, no throw.
$r = @(Get-EveningPassOlderKept -DayDirs $t10dirs -RefDate '2026-12-28' -DailyKeep 10)
Assert ((($r | Sort-Object) -join ',') -eq '2026-12-11,2026-12-20,2026-12-21,2026-12-26,2026-12-27') "e) DailyKeep=10 -> every delivered older copy (got '$($r -join ',')')"
# f) DailyKeep <= 0: nothing kept, no throw (the parameter is never negative in practice).
$r = @(Get-EveningPassOlderKept -DayDirs $t10dirs -RefDate '2026-12-28' -DailyKeep 0)
Assert ($r.Count -eq 0) "f) DailyKeep=0 -> nothing kept (got $($r.Count))"
# g) a dir NEWER than the reference is never in the result.
$r = @(Get-EveningPassOlderKept -DayDirs $t10dirs -RefDate '2026-12-27' -DailyKeep 3)
Assert ((($r | Sort-Object) -join ',') -eq '2026-12-21,2026-12-26') "g) only the dirs strictly older than the reference (got '$($r -join ',')')"
# the function returns them NEWEST FIRST (the order the keep set is built in).
Assert (($r -join ',') -eq '2026-12-26,2026-12-21') "g) the kept copies come newest first (got '$($r -join ',')')"
# h) no day dir at all -> nothing kept, no throw.
$r = @(Get-EveningPassOlderKept -DayDirs @() -RefDate '2026-12-28' -DailyKeep 3)
Assert ($r.Count -eq 0) "h) no day dir -> nothing kept (got $($r.Count))"
# i) end to end on the REAL keep set: with DailyKeep=3 the candidates are the older dirs minus the
#    2 kept copies; with DailyKeep=1 the historical 13-candidate shape is unchanged.
$keep3 = New-Object System.Collections.Generic.HashSet[string]
[void]$keep3.Add('2026-12-28')
foreach ($x in @(Get-EveningPassOlderKept -DayDirs $t10dirs -RefDate '2026-12-28' -DailyKeep 3)) { [void]$keep3.Add($x) }
$c = @(Get-RetentionDeleteCandidates -DayDirs $t10dirs -Keep $keep3 -RefDate '2026-12-28' -EveningPass $true)
$cNames = ((@($c | ForEach-Object { $_.Name }) | Sort-Object) -join ',')
Assert ($cNames -eq '2026-12-11,2026-12-20,2026-12-21,2026-12-24') "i) DailyKeep=3 -> the 4 older dirs outside the keep set (got '$cNames')"
$keep1 = New-Object System.Collections.Generic.HashSet[string]
[void]$keep1.Add('2026-12-28')
$c = @(Get-RetentionDeleteCandidates -DayDirs $t10dirs -Keep $keep1 -RefDate '2026-12-28' -EveningPass $true)
$cNames = ((@($c | ForEach-Object { $_.Name }) | Sort-Object) -join ',')
Assert ($cNames -eq '2026-12-11,2026-12-20,2026-12-21,2026-12-24,2026-12-26,2026-12-27') "i) DailyKeep=1 -> the historical shape (got '$cNames')"
# j) edge cases asked by the review of 2026-12-28: no throw, nothing kept, and an empty reference
#    date deletes NOTHING (fail-safe).
$r = @(Get-EveningPassOlderKept -DayDirs $t10dirs -RefDate '' -DailyKeep 3)
Assert ($r.Count -eq 0) "j) empty reference date -> nothing kept (got $($r.Count))"
$c = @(Get-RetentionDeleteCandidates -DayDirs $t10dirs -Keep (New-Object System.Collections.Generic.HashSet[string]) -RefDate '' -EveningPass $true)
Assert ($c.Count -eq 0) "j) empty reference date -> no deletion candidate (got $($c.Count))"
$r = @(Get-EveningPassOlderKept -DayDirs $null -RefDate '2026-12-28' -DailyKeep 3)
Assert ($r.Count -eq 0) "j) null dir list -> nothing kept (got $($r.Count))"
$ghostDir = New-Object psobject -Property @{ Name = '2026-12-22'; FullName = (Join-Path $t10root '2026-12-22') }   # listed, gone before the check
$r = @(Get-EveningPassOlderKept -DayDirs @($ghostDir) -RefDate '2026-12-28' -DailyKeep 3)
Assert ($r.Count -eq 0) "j) a dir that vanished between listing and check takes no slot, no throw (got '$($r -join ',')')"
$oddDir = New-Object psobject -Property @{ Name = 'not-a-date'; FullName = (Join-Path $t10root 'not-a-date') }
$r = @(Get-EveningPassOlderKept -DayDirs @($oddDir) -RefDate '2026-12-28' -DailyKeep 3)
Assert ($r.Count -eq 0) "j) a non-date dir name is never a kept copy (got '$($r -join ',')')"
# k) the reference and anything NEWER are never deletion candidates (reviewer's case c).
New-Item -ItemType Directory -Path (Join-Path $t10root '2026-12-29') -Force | Out-Null
$t10dirs29 = @(Get-ChildItem -Path $t10root -Directory | Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}$' })
$keepRef = New-Object System.Collections.Generic.HashSet[string]
[void]$keepRef.Add('2026-12-28')
$c = @(Get-RetentionDeleteCandidates -DayDirs $t10dirs29 -Keep $keepRef -RefDate '2026-12-28' -EveningPass $true)
Assert (@($c | Where-Object { $_.Name -ge '2026-12-28' }).Count -eq 0) "k) the reference and anything newer are never candidates (got '$((@($c | ForEach-Object { $_.Name }) | Sort-Object) -join ',')')"
Assert ($c.Count -eq 6) "k) the six older dirs are candidates (got $($c.Count))"

if ($t10root.StartsWith([System.IO.Path]::GetTempPath()) -and (Test-Path -LiteralPath $t10root)) {
    Remove-Item -LiteralPath $t10root -Recurse -Force
}

Write-Host 'T11 KEPT-COPY CONFIRMATION (2026-12-28: a kept copy is CONFIRMED where the truth of the destination lives)'
# Review of the first T10 patch (2026-12-28): the keep slot was granted on a LOCAL test (a
# .snapshot file in the G: mirror) while an offsite delivery is a SERVER-SIDE property and the
# SA GATE verified the reference alone. A never-delivered copy could take a slot and push a REAL
# older copy into a PERMANENT deletion. Every kept copy is now confirmed server-side (offsite);
# an UNCONFIRMED copy takes no slot and is protected from deletion; an empty residue is neither.
# The function under test is the REAL code; the verifier is a fake child process that plays the
# SA verifier's exit codes (0 OK, 2 ABSENT/divergent, 3 auth/network).
$t11 = Get-Block 'function Get-RetentionCopyConfirmation {' '# ---- END Get-RetentionCopyConfirmation ----'
Assert ($t11 -match '(?s)^function Get-RetentionCopyConfirmation \{.*\}\s*$') 'a) Get-RetentionCopyConfirmation extracted whole'
. ([scriptblock]::Create($t11))
# a) the wiring lives in the main loop, which no unit test reaches: its lines are pinned here.
Assert (@($lines | Where-Object { $_ -match 'Get-RetentionCopyConfirmation -Root \$root -DirName \$dirName -SaVerifyPath \$saVerify' }).Count -eq 1) 'a) the offsite keep set is confirmed through Get-RetentionCopyConfirmation'
Assert (@($lines | Where-Object { $_ -match '-DailyKeep \$DailyKeep -Verify \$verifyBlock -Unconfirmed \$unconfirmed' }).Count -eq 1) 'a) the oracle and the unconfirmed list reach the keep-set builder'
Assert (@($lines | Where-Object { $_ -match "if \(\`$d\.Name -eq 'offsite' -and \`$saAvailable\) \{" }).Count -eq 1) 'a) the oracle is built for the offsite destination only, and only with the SA verifier'
Assert (@($lines | Where-Object { $_ -match 'foreach \(\$u in @\(\$unconfirmed\)\) \{ \[void\]\$protected\.Add\(\$u\) \}' }).Count -eq 1) 'a) unconfirmed copies join the protected set'
Assert (@($lines | Where-Object { $_ -match '-EveningPass \(\[bool\]\$RetentionOnly\) -Protected \$protected' }).Count -eq 1) 'a) protected copies are excluded from the deletion candidates'
Assert (@($lines | Where-Object { $_ -match 'if \(\(-not \$keep\.Contains\(\$x\.Name\)\) -and \(-not \$protected\.Contains\(\$x\.Name\)\)\)' }).Count -eq 1) 'a) the delete loop re-tests the protected set itself'
Assert (@($lines | Where-Object { $_ -match "if \(\(\`$d\.Name -eq 'offsite'\) -and \(@\(Get-ChildItem -Path \`$x\.FullName -Filter '\*\.snapshot'" }).Count -eq 1) 'a) offsite: a dir without a snapshot file is never deleted'

$t11root = Join-Path ([System.IO.Path]::GetTempPath()) ('qdrant-confirm-selftest-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $t11root -Force | Out-Null
$fakeVerifier = Join-Path $t11root 'fake_sa_verify.ps1'
$callLog = Join-Path $t11root 'verifier-calls.log'
@'
param([string]$SnapshotName = '', [long]$ExpectedSizeBytes = -1)
Add-Content -LiteralPath (Join-Path $PSScriptRoot 'verifier-calls.log') -Value "$SnapshotName|$ExpectedSizeBytes" -Encoding utf8
if ($SnapshotName -like 'ghost-*') { Write-Output 'SAVERIFY: ABSENT server-side'; exit 2 }
if ($SnapshotName -like 'down-*') { Write-Output 'ERROR: appel Drive echoue (simulated)'; exit 3 }
Write-Output 'SAVERIFY: OK'
exit 0
'@ | Set-Content -LiteralPath $fakeVerifier -Encoding utf8
function New-FakeDay {
    param([string]$Root, [string]$Day, [string]$File)
    $p = Join-Path $Root $Day
    New-Item -ItemType Directory -Path $p -Force | Out-Null
    if ($File) { [System.IO.File]::WriteAllText((Join-Path $p $File), '12345') }   # 5 bytes, no BOM
}
New-FakeDay $t11root '2026-12-27' 'ok-2026-12-27.snapshot'
New-FakeDay $t11root '2026-12-26' 'ghost-2026-12-26.snapshot'      # local file, ABSENT server-side
New-FakeDay $t11root '2026-12-24' ''                                 # empty residue
New-FakeDay $t11root '2026-12-21' 'down-2026-12-21.snapshot'       # verifier error (auth/network)
New-FakeDay $t11root '2026-12-20' 'ok-2026-12-20.snapshot'
$t11dirs = @(Get-ChildItem -Path $t11root -Directory | Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}$' })
# The unary comma + @() keeps ONE line an ARRAY: without it the caller receives a bare string
# (Get-Content unrolls a one-line file) and $calls[0] is its first CHARACTER (measured 2026-12-28).
function Get-VerifierCalls { if (Test-Path -LiteralPath $callLog) { return ,@((Get-Content -LiteralPath $callLog)) } else { return ,@() } }

# b) confirmed: the verifier is called with the file NAME and its exact local size.
$script:log = @()
$s = Get-RetentionCopyConfirmation -Root $t11root -DirName '2026-12-27' -SaVerifyPath $fakeVerifier
$calls = Get-VerifierCalls
Assert (($s -is [string]) -and ($s -ceq 'confirmed')) "b) verifier exit 0 -> 'confirmed' (got '$s')"
Assert (($calls.Count -eq 1) -and ($calls[0] -match 'ok-2026-12-27\.snapshot\|5$')) "b) called with the file name and its exact local size (got: $($calls -join ';')"
Assert (@($script:log | Where-Object { $_ -match 'SA gate \(keep check 2026-12-27\): SAVERIFY: OK' }).Count -eq 1) 'b) the verifier answer is logged'
# c) an empty dir is a residue: NO verifier call (nothing to confirm by name).
$s = Get-RetentionCopyConfirmation -Root $t11root -DirName '2026-12-24' -SaVerifyPath $fakeVerifier
Assert ($s -ceq 'nofile') "c) a dir without a snapshot file -> 'nofile' (got '$s')"
Assert ((Get-VerifierCalls).Count -eq 1) "c) and the verifier is not called for it (got $((Get-VerifierCalls).Count) call(s))"
# d) a file present locally but ABSENT (or divergent) server-side: NOT confirmed, flagged WARN.
$script:log = @()
$s = Get-RetentionCopyConfirmation -Root $t11root -DirName '2026-12-26' -SaVerifyPath $fakeVerifier
Assert ($s -ceq 'unconfirmed') "d) verifier exit 2 (ABSENT / size divergent) -> 'unconfirmed' (got '$s')"
Assert (@($script:log | Where-Object { $_ -match '^\[WARN\] SA gate \(keep check 2026-12-26\): copy NOT confirmed server-side \(rc=2\)' }).Count -eq 1) 'd) a WARN line names the copy and the code'
# e) a verifier failure (auth / network) is NOT a confirmation.
$s = Get-RetentionCopyConfirmation -Root $t11root -DirName '2026-12-21' -SaVerifyPath $fakeVerifier
Assert ($s -ceq 'unconfirmed') "e) verifier exit 3 (auth/network) -> 'unconfirmed' (got '$s')"
# f) the verifier itself missing: no throw, not confirmed.
$s = Get-RetentionCopyConfirmation -Root $t11root -DirName '2026-12-27' -SaVerifyPath (Join-Path $t11root 'no-such-verifier.ps1')
Assert ($s -ceq 'unconfirmed') "f) a missing verifier -> 'unconfirmed', no throw (got '$s')"
# g) the local destination: the local file IS the copy, the verifier is never called.
$n = (Get-VerifierCalls).Count
$s = Get-RetentionCopyConfirmation -Root $t11root -DirName '2026-12-26' -SaVerifyPath ''
Assert ($s -ceq 'confirmed') "g) local destination: a local file is confirmed (got '$s')"
$s = Get-RetentionCopyConfirmation -Root $t11root -DirName '2026-12-24' -SaVerifyPath ''
Assert ($s -ceq 'nofile') "g) local destination: an empty dir is a residue (got '$s')"
Assert ((Get-VerifierCalls).Count -eq $n) 'g) local destination: no verifier call'

# h) end to end through the keep-set builder: only CONFIRMED copies take a slot, the slot of an
#    unconfirmed copy goes to the NEXT confirmed one, the residue takes none.
Remove-Item -LiteralPath $callLog -Force -ErrorAction SilentlyContinue
$oracle = { param($dirName) Get-RetentionCopyConfirmation -Root $t11root -DirName $dirName -SaVerifyPath $fakeVerifier }
$unc = New-Object System.Collections.Generic.List[string]
$r = @(Get-EveningPassOlderKept -DayDirs $t11dirs -RefDate '2026-12-28' -DailyKeep 3 -Verify $oracle -Unconfirmed $unc)
Assert (($r -join ',') -ceq '2026-12-27,2026-12-20') "h) DailyKeep=3 -> the 2 newest CONFIRMED older copies, newest first (got '$($r -join ',')')"
Assert (($unc -join ',') -ceq '2026-12-26,2026-12-21') "h) the unconfirmed copies are reported in order (got '$($unc -join ',')')"
$calls = Get-VerifierCalls
Assert ((($calls | ForEach-Object { ($_ -split '\|')[0] }) -join ',') -match 'ok-2026-12-27\.snapshot,ghost-2026-12-26\.snapshot,down-2026-12-21\.snapshot,ok-2026-12-20\.snapshot$') "h) 4 verifier calls, newest first, none for the residue (got: $($calls -join ';')"
# i) an oracle that throws is not a confirmation (fail-safe), and costs no slot.
$unc = New-Object System.Collections.Generic.List[string]
$r = @(Get-EveningPassOlderKept -DayDirs $t11dirs -RefDate '2026-12-28' -DailyKeep 3 -Verify { param($dirName) throw 'boom' } -Unconfirmed $unc)
Assert ($r.Count -eq 0) "i) a throwing oracle keeps nothing (got $($r.Count))"
Assert ($unc.Count -eq 5) "i) and reports every dir as unconfirmed (got $($unc.Count))"
# j) protected copies are never candidates...
$keepP = New-Object System.Collections.Generic.HashSet[string]
[void]$keepP.Add('2026-12-28'); [void]$keepP.Add('2026-12-27'); [void]$keepP.Add('2026-12-20')
$protP = New-Object System.Collections.Generic.HashSet[string]
[void]$protP.Add('2026-12-26'); [void]$protP.Add('2026-12-21')
$c = @(Get-RetentionDeleteCandidates -DayDirs $t11dirs -Keep $keepP -RefDate '2026-12-28' -EveningPass $true -Protected $protP)
Assert ((@($c | ForEach-Object { $_.Name }) -join ',') -ceq '2026-12-24') "j) with the protected set only the residue is a candidate (got: $((@($c | ForEach-Object { $_.Name }) | Sort-Object) -join ',')"
# k) ...negative control: WITHOUT the protected set both unconfirmed copies WOULD be deleted.
$c = @(Get-RetentionDeleteCandidates -DayDirs $t11dirs -Keep $keepP -RefDate '2026-12-28' -EveningPass $true)
Assert (((@($c | ForEach-Object { $_.Name }) | Sort-Object) -join ',') -ceq '2026-12-21,2026-12-24,2026-12-26') "k) negative control: the unconfirmed copies are candidates without protection (got: $((@($c | ForEach-Object { $_.Name }) | Sort-Object) -join ',')"
# l) the nightly pass honours the protected set too, keep set unchanged.
$c = @(Get-RetentionDeleteCandidates -DayDirs $t11dirs -Keep $keepP -RefDate '2026-12-28' -EveningPass $false -Protected $protP)
Assert (((@($c | ForEach-Object { $_.Name }) | Sort-Object) -join ',') -ceq '2026-12-24') "l) nightly pass: protected copies excluded there too (got: $((@($c | ForEach-Object { $_.Name }) | Sort-Object) -join ',')"

if ($t11root.StartsWith([System.IO.Path]::GetTempPath()) -and (Test-Path -LiteralPath $t11root)) {
    Remove-Item -LiteralPath $t11root -Recurse -Force
}

# ---- T12 BATCH CAP OF THE ROTATION (2026-12-29) ---------------------------------------------
# Maintainer's letter of 2026-12-29 ("OK pour a)" + "effacement par lots"): the rotation to 3
# copies removes 11-12 permanent offsite copies at once. -RetentionMaxDeletes caps ONE run; the
# candidates beyond the cap are left for the next run, which recomputes the keep set and confirms
# it server-side again. Under -WhatIf nothing is deleted => the counter stays 0 => the dry-run
# still lists EVERY candidate (the split is only announced).
$t12 = Get-Block 'function Test-RetentionBatchLimit {' '# ---- END Test-RetentionBatchLimit ----'
Assert ($t12 -match '(?s)^function Test-RetentionBatchLimit \{.*\}\s*$') 'T12 function extracted whole'
Invoke-Expression $t12
Assert ((Test-RetentionBatchLimit -MaxDeletes 0 -Deleted 0) -eq $false) 'T12 no cap (0): the run never stops'
Assert ((Test-RetentionBatchLimit -MaxDeletes 0 -Deleted 99) -eq $false) 'T12 no cap (0): never stops, even after 99 deletions'
Assert ((Test-RetentionBatchLimit -MaxDeletes 3 -Deleted 0) -eq $false) 'T12 cap 3, 0 deleted: continue'
Assert ((Test-RetentionBatchLimit -MaxDeletes 3 -Deleted 2) -eq $false) 'T12 cap 3, 2 deleted: continue'
Assert ((Test-RetentionBatchLimit -MaxDeletes 3 -Deleted 3) -eq $true) 'T12 cap 3, 3 deleted: stop'
Assert ((Test-RetentionBatchLimit -MaxDeletes 3 -Deleted 4) -eq $true) 'T12 cap 3, 4 deleted: stop'
Assert (@($lines | Where-Object { $_ -match '\[int\]\$RetentionMaxDeletes\s*=\s*0' }).Count -eq 1) 'T12 the -RetentionMaxDeletes parameter is declared once'
Assert (@($lines | Where-Object { $_ -match 'Test-RetentionBatchLimit -MaxDeletes \$RetentionMaxDeletes -Deleted \$batchDeleted' }).Count -eq 1) 'T12 the deletion loop consults the cap once'
Assert (@($lines | Where-Object { $_ -match '\$batchDeleted\+\+' }).Count -eq 2) 'T12 the counter is incremented on both deletion paths'
Assert (@($lines | Where-Object { $_ -match 'BATCH LIMIT \(-RetentionMaxDeletes=' }).Count -eq 1) 'T12 the batch limit is logged with the names left for the next run'
Assert (@($lines | Where-Object { $_ -match '\$wouldDelete\+\+' }).Count -eq 1) 'T12 the dry-run counts the candidates it would delete'

Write-Host ("{0} checks, {1} failure(s) under PowerShell {2}" -f $script:checks, $script:failures, $PSVersionTable.PSVersion)
if ($script:failures -gt 0) { exit 1 }
exit 0

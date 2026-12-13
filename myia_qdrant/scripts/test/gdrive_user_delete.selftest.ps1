<#
.SYNOPSIS
    Selftest of gdrive_user_delete.ps1 mode 1 (Drive trash purge) - REAL code extracted from the
    script, fake Drive answers. No Drive request, no deletion.

.DESCRIPTION
      T1  Select-TrashSnapshots (2026-12-13): the purge used to select EVERY trashed item whose
          name contains 'snapshot'. The real dry-run of 2026-12-13 18:32Z listed 28 items and 26
          of them belonged to OTHER lanes (dashboard-snapshot.json x19,
          tier-rank-snapshot-20261130.md x5, snapshot_site_state.php, snapshot_before_upgrade.json)
          - "-Execute" would have deleted them PERMANENTLY. Only
          <collection>-<shard>-<date>-<n>.snapshot[.checksum] is selected now; the pattern is
          anchored (a sister collection sharing the prefix does not match) and regex-escaped.
      T2  mode 1 block, REAL exit codes, one CHILD process per case (the block calls "exit"):
          dry-run deletes nothing and exits 0, "-Execute" deletes exactly the selected IDs, the
          >10 guard refuses with exit 5, an empty selection exits 0 ("nothing to purge").
    Extraction = text between two unique WHOLE lines of the script, so a refactor that moves or
    re-indents a block fails loudly here instead of silently testing stale code.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File gdrive_user_delete.selftest.ps1
    pwsh -NoProfile -File gdrive_user_delete.selftest.ps1
#>
[CmdletBinding()]
param(
    [string]$ScriptPath = ''
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if ([string]::IsNullOrWhiteSpace($ScriptPath)) { $ScriptPath = Join-Path $PSScriptRoot '..\utilities\gdrive_user_delete.ps1' }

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

$script:failures = 0
$script:checks = 0
function Assert {
    param([bool]$Cond, [string]$Label)
    $script:checks++
    if ($Cond) { Write-Host "  ok   $Label" } else { Write-Host "  FAIL $Label" -ForegroundColor Red; $script:failures++ }
}

$COLL = 'roo_tasks_semantic_index'

# ---- the 28 trashed items the real dry-run of 2026-12-13 18:32Z listed (names and byte sizes) --
$real = @(
    @{ id = 'id-site-state';   name = 'snapshot_site_state.php';        size = 8004 }
    @{ id = 'id-before-upg';   name = 'snapshot_before_upgrade.json';   size = 42167 }
    @{ id = 'id-tier-1';       name = 'tier-rank-snapshot-20261130.md'; size = 30477 }
    @{ id = 'id-tier-2';       name = 'tier-rank-snapshot-20261130.md'; size = 19216 }
    @{ id = 'id-tier-3';       name = 'tier-rank-snapshot-20261130.md'; size = 14601 }
    @{ id = 'id-tier-4';       name = 'tier-rank-snapshot-20261130.md'; size = 13618 }
    @{ id = 'id-tier-5';       name = 'tier-rank-snapshot-20261130.md'; size = 5785 }
    @{ id = 'id-q17';          name = 'roo_tasks_semantic_index-4617949141625224-2026-11-17-01-17-01-0.snapshot'; size = 187702703616 }
    @{ id = 'id-q14';          name = 'roo_tasks_semantic_index-4617949141625224-2026-11-14-06-46-53-0.snapshot'; size = 162977464832 }
    @{ id = 'id-dash-01';      name = 'dashboard-snapshot.json';        size = 1891 }
    @{ id = 'id-dash-02';      name = 'dashboard-snapshot.json';        size = 1891 }
    @{ id = 'id-dash-03';      name = 'dashboard-snapshot.json';        size = 1891 }
    @{ id = 'id-dash-04';      name = 'dashboard-snapshot.json';        size = 1891 }
    @{ id = 'id-dash-05';      name = 'dashboard-snapshot.json';        size = 1891 }
    @{ id = 'id-dash-06';      name = 'dashboard-snapshot.json';        size = 1891 }
    @{ id = 'id-dash-07';      name = 'dashboard-snapshot.json';        size = 1891 }
    @{ id = 'id-dash-08';      name = 'dashboard-snapshot.json';        size = 1891 }
    @{ id = 'id-dash-09';      name = 'dashboard-snapshot.json';        size = 1891 }
    @{ id = 'id-dash-10';      name = 'dashboard-snapshot.json';        size = 1891 }
    @{ id = 'id-dash-11';      name = 'dashboard-snapshot.json';        size = 1891 }
    @{ id = 'id-dash-12';      name = 'dashboard-snapshot.json';        size = 1891 }
    @{ id = 'id-dash-13';      name = 'dashboard-snapshot.json';        size = 1891 }
    @{ id = 'id-dash-14';      name = 'dashboard-snapshot.json';        size = 1891 }
    @{ id = 'id-dash-15';      name = 'dashboard-snapshot.json';        size = 1891 }
    @{ id = 'id-dash-16';      name = 'dashboard-snapshot.json';        size = 1891 }
    @{ id = 'id-dash-17';      name = 'dashboard-snapshot.json';        size = 1891 }
    @{ id = 'id-dash-18';      name = 'dashboard-snapshot.json';        size = 1891 }
    @{ id = 'id-dash-19';      name = 'dashboard-snapshot.json';        size = 1891 }
)

Write-Host 'T1  Select-TrashSnapshots (only this collection''s snapshots; anchored and escaped)'
$t1 = Get-Block 'function Select-TrashSnapshots {' '# --- mode 1 : purge chirurgicale de la corbeille (uniquement nos snapshots) -------'
. ([scriptblock]::Create($t1))

# negative control: the filter that was live until 2026-12-13 selects all 28 items
$old = @($real | Where-Object { $_.name -like '*snapshot*' })
Assert ($old.Count -eq 28) "negative control: the old filter selected all 28 (got $($old.Count))"

$sel = Select-TrashSnapshots $real $COLL
Assert ($sel.Mine.Count -eq 2) "the real 28 items -> 2 of ours (got $($sel.Mine.Count))"
Assert ($sel.Foreign.Count -eq 26) "26 left intact (got $($sel.Foreign.Count))"
$mineNames = ((@($sel.Mine | ForEach-Object { $_.name }) | Sort-Object) -join ',')
$expectNames = ((@('roo_tasks_semantic_index-4617949141625224-2026-11-14-06-46-53-0.snapshot', 'roo_tasks_semantic_index-4617949141625224-2026-11-17-01-17-01-0.snapshot') | Sort-Object) -join ',')
Assert ($mineNames -eq $expectNames) "the 2 selected are the 14/11 and 17/11 snapshots (got: $mineNames)"
$sum = (@($sel.Mine | ForEach-Object { [long]$_.size }) | Measure-Object -Sum).Sum
Assert ($sum -eq 350680168448) "their total is 350 680 168 448 o (got $sum)"

$sister = @(
    @{ id = 'id-sister'; name = 'roo_tasks_semantic_index-archive-pre-drop-20260518-1-2026-05-18-00-00-00-0.snapshot'; size = 1 }
    @{ id = 'id-other';  name = 'ws-d2ffdbaa832aed16-1-2026-11-10-01-17-01-0.snapshot'; size = 1 }
)
$selS = Select-TrashSnapshots $sister $COLL
Assert ($selS.Mine.Count -eq 0 -and $selS.Foreign.Count -eq 2) "sister collection and other collection -> none of ours (got $($selS.Mine.Count)/$($selS.Foreign.Count))"

$suffix = @(
    @{ id = 'id-suf'; name = 'roo_tasks_semantic_index-1-2026-11-17-01-17-01-0.snapshot'; size = 1 }
    @{ id = 'id-ck';  name = 'roo_tasks_semantic_index-1-2026-11-17-01-17-01-0.snapshot.checksum'; size = 64 }
)
$selSuf = Select-TrashSnapshots $suffix $COLL
Assert ($selSuf.Mine.Count -eq 2) "snapshot and its .checksum sidecar are both ours (got $($selSuf.Mine.Count))"

$one = @(@{ id = 'id-one'; name = 'roo_tasks_semantic_index-1-2026-11-17-01-17-01-0.snapshot'; size = 1 })
$selOne = Select-TrashSnapshots $one $COLL
Assert ($selOne.Mine.Count -eq 1) "a single item stays countable under PS 5.1 (got $($selOne.Mine.Count))"

$selEmpty = Select-TrashSnapshots @() $COLL
Assert ($selEmpty.Mine.Count -eq 0 -and $selEmpty.Foreign.Count -eq 0) "empty list -> 0/0 (got $($selEmpty.Mine.Count)/$($selEmpty.Foreign.Count))"
$selNull = Select-TrashSnapshots @($null) $COLL
Assert ($selNull.Mine.Count -eq 0 -and $selNull.Foreign.Count -eq 0) "a \$null row is skipped (got $($selNull.Mine.Count)/$($selNull.Foreign.Count))"

$dots = @(@{ id = 'id-dot'; name = 'wsxd2ffdbaa832aed16-1-2026-11-10-01-17-01-0.snapshot'; size = 1 })
$selDots = Select-TrashSnapshots $dots 'ws.d2ffdbaa832aed16'
Assert ($selDots.Mine.Count -eq 0) "a '.' in the collection name is escaped, not a wildcard (got $($selDots.Mine.Count))"

Write-Host 'T2  mode 1 block, real exit codes (child process per case)'
$t2 = Get-Block 'function Remove-ApiFile([string]$FileId, [string]$Label) {' '$mDir = @(Find-Children $Machine $RootFolderId $true)'
Assert ($t2 -match 'if \(\$PurgeTrashSnapshots\)') 'T2 block contains the purge branch'
Assert ($t2 -match 'Select-TrashSnapshots \$items \$Collection') 'T2 block filters through Select-TrashSnapshots'

$engine = (Get-Process -Id $PID).Path
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("gdu_selftest_{0}.ps1" -f $PID)
function Get-ItemsLiteral {
    param($Items)
    $rows = @($Items | ForEach-Object { "@{{ id='{0}'; name='{1}'; size={2} }}" -f $_.id, $_.name, $_.size })
    return ($rows -join ",`n    ")
}
function Invoke-Case {
    param($Items, [bool]$Execute)
    $child = @"
param([switch]`$Execute)
`$ErrorActionPreference = 'Stop'
function Invoke-RestMethod { param(`$Uri, `$Headers, `$Method, `$TimeoutSec) return `$script:page }
function Invoke-WebRequest { param(`$Method, `$Uri, `$Headers, `$TimeoutSec) Write-Host ("FAKE_DELETE " + (`$Uri -replace '^.*/','')); return [pscustomobject]@{ StatusCode = 204 } }
`$Collection = '$COLL'
`$PurgeTrashSnapshots = `$true
`$script:H = @{}
`$script:page = [pscustomobject]@{ files = @(
    $(Get-ItemsLiteral $Items)
) }
$t2
Write-Output 'CHILD_END_WITHOUT_EXIT'
"@
    [System.IO.File]::WriteAllText($tmp, $child, (New-Object System.Text.UTF8Encoding($false)))
    # PS 5.1 refuses "-Execute:False" on a switch given to -File (it reads the string "False"):
    # the switch is passed only when wanted, so the child binds the same way under both engines.
    $sw = @(); if ($Execute) { $sw = @('-Execute') }
    $out = @(& $engine -NoProfile -ExecutionPolicy Bypass -File $tmp @sw 2>&1 | ForEach-Object { "$_" })
    return @{ Out = $out; Rc = $LASTEXITCODE }
}

$a = Invoke-Case $real $false
Assert ($a.Rc -eq 0) "a) dry-run exits 0 (got $($a.Rc))"
Assert (@($a.Out | Where-Object { $_ -match 'TRASH_SNAPSHOTS: 2 item\(s\) de roo_tasks_semantic_index' }).Count -eq 1) 'a) lists 2 of ours'
Assert (@($a.Out | Where-Object { $_ -match 'IGNORED: 26 ' }).Count -eq 1) 'a) reports the 26 left intact'
Assert (@($a.Out | Where-Object { $_ -match 'DRY-RUN' }).Count -eq 1) 'a) announces the dry-run'
Assert (@($a.Out | Where-Object { $_ -match 'FAKE_DELETE' }).Count -eq 0) 'a) deletes nothing'
Assert (@($a.Out | Where-Object { $_ -match 'CHILD_END_WITHOUT_EXIT' }).Count -eq 0) 'a) the block exits (no fall-through)'

$b = Invoke-Case $real $true
Assert ($b.Rc -eq 0) "b) -Execute exits 0 (got $($b.Rc))"
$del = @($b.Out | Where-Object { $_ -match '^FAKE_DELETE ' } | ForEach-Object { ($_ -replace '^FAKE_DELETE ', '').Trim() } | Sort-Object)
Assert ($del.Count -eq 2) "b) exactly 2 deletions (got $($del.Count))"
Assert (($del -join ',') -eq 'id-q14,id-q17') "b) deletes the 14/11 and 17/11 IDs, nothing else (got: $($del -join ','))"
Assert (@($b.Out | Where-Object { $_ -match 'PURGE_DONE: 2 items' }).Count -eq 1) 'b) PURGE_DONE 2'
Assert (@($b.Out | Where-Object { $_ -match 'id-dash-' }).Count -eq 0) 'b) no foreign ID ever named in a deletion'

$eleven = @()
1..11 | ForEach-Object { $eleven += @{ id = "id-m$_"; name = "roo_tasks_semantic_index-1-2026-11-$($_ + 9)-01-17-01-0.snapshot"; size = 1 } }
$c = Invoke-Case $eleven $true
Assert ($c.Rc -eq 5) "c) >10 guard exits 5 (got $($c.Rc))"
Assert (@($c.Out | Where-Object { $_ -match 'ERROR: 11 cliches' }).Count -eq 1) 'c) names the guard'
Assert (@($c.Out | Where-Object { $_ -match 'FAKE_DELETE' }).Count -eq 0) 'c) deletes nothing'

$d = Invoke-Case @($real[0], $real[1], $real[2]) $true
Assert ($d.Rc -eq 0) "d) nothing of ours -> exit 0 (got $($d.Rc))"
Assert (@($d.Out | Where-Object { $_ -match 'NOTHING_TO_PURGE' }).Count -eq 1) 'd) says nothing to purge'
Assert (@($d.Out | Where-Object { $_ -match 'FAKE_DELETE' }).Count -eq 0) 'd) deletes nothing'

$e = Invoke-Case @() $false
Assert ($e.Rc -eq 0) "e) empty trash -> exit 0 (got $($e.Rc))"
Assert (@($e.Out | Where-Object { $_ -match 'TRASH_SNAPSHOTS: 0 item\(s\)' }).Count -eq 1) 'e) lists 0 of ours'

Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue

Write-Host ''
Write-Host ("{0} checks, {1} failure(s) - engine: {2}" -f $script:checks, $script:failures, $engine)
if ($script:failures) { exit 1 }
exit 0
<#
.SYNOPSIS
    Qdrant snapshot backup (offsite GDrive + local copy) WITH anti-split-brain poison-guard.

.DESCRIPTION
    Canonical backup for the precious collection (roo_tasks_semantic_index).
    Consolidated into the fork 2026-05-21 — supersedes D:\roo-extensions\scripts\qdrant\backup-snapshot.ps1
    (which only lived in the wrong repo and had NO poison-guard).

    Pipeline:
      1. POISON-GUARD: GET /collections/<c>; abort (exit 2) if points_count < -MinPoints.
         => never snapshots a wiped/empty collection, never lets retention rotate out good backups.
      2. Create snapshot via REST (idempotent per day).
      3. Fan out ONE source file. Since Q68 the server-side snapshot directory is a local volume
         (/qdrant/snapshots bound to F:\\Backups\\qdrant\\<machine>\\server-snapshots), so when
         -ServerSnapshotLocalRoot resolves the finished artifact it is read IN PLACE — no download,
         no transit copy (2026-11-26: a 248 GB transit took C: to 2.5 %). Only if that fails:
         download to temp (-TempDir, else first candidate of %TEMP% + -TempDirFallbacks that keeps
         snapshot + -TempMarginGB + a floor of max(-TempFloorGB, -TempFloorPct %) free; refuses
         cleanly when no candidate qualifies). Distribution:
         offsite = DIRECT Drive API upload (gdrive_user_upload.ps1, NO G: transit — the DriveFS
         copy failed silently twice: 2026-09-03 and 2026-11-17, local copy complete but never
         delivered server-side; legacy DriveFS copy remains as fallback only),
         plus local copy to -LocalCopyDir unless skipped.
      4. SIZE-GUARD: if the new snapshot is < 50% of the largest existing one, SKIP retention and warn.
      5. Delete server-side snapshot.
      6. Retention: DailyKeep most recent + WeeklyKeep weekly Mondays (per destination).
         Defaults = 1 + 0 (user ruling 2026-11-17, keep=1 + Q29 doctrine). Historical: 3+0
         (2026-10-07, Q4 "A+B"), 7 daily + 4 weekly Mondays (original).
         OFFSITE DELETE = PERMANENT via Drive API AS THE USER (gdrive_user_delete.ps1 +
         .gdrive_oauth.json; files.delete has no trash). The service account stays READ-ONLY
         (gdrive_sa_verify.ps1 gates retention server-side): an SA can neither delete user
         files (canDelete=false, 403 — measured 2026-11-01) nor own uploads (zero storage
         quota on a consumer My Drive, 403 Storage Quota Exceeded — measured 2026-11-17).
         Without the OAuth token: legacy DriveFS trash + WARN (empty Drive trash manually).

.PARAMETER MinPoints
    Poison-guard floor. Default 100000 (roo_tasks_semantic_index ~380k as of 2026-05-21).

.PARAMETER LocalCopyDir
    Local backup directory on a different physical disk. Default 'D:\qdrant-backups'. Pass '' to skip.

.PARAMETER SharedPath
    GDrive offsite root. Default $env:ROOSYNC_SHARED_PATH. Pass '-' to skip the offsite leg.

.PARAMETER RetentionRefMaxAgeHours
    Evening pass (-RetentionOnly) only: maximum age, counted from the local midnight of its date,
    of the newest DELIVERED copy the pass may verify and keep. Default 36 (since 2026-12-25 the
    day's copy lands after the last sweep of the day, so "a dir named today" could never pass).

.PARAMETER DailyKeep
    Number of most recent daily copies kept, per destination. Default 1 (user ruling 2026-11-17).
    Honoured by BOTH passes since 2026-12-28: the nightly pass keeps the DailyKeep newest dirs; the
    evening pass (-RetentionOnly) keeps the verified reference copy plus the DailyKeep - 1 newest
    CONFIRMED copies older than it (confirmed SERVER-SIDE for the offsite destination, like the
    reference). Until then the evening pass kept the reference copy alone and ignored this value —
    measured 2026-12-28: with -DailyKeep 3 the same 13 deletions as with the default, in a path
    that deletes permanently. In the EVENING pass a copy the verifier cannot confirm takes no slot
    and is never deleted; a dir without a .snapshot file is not a copy (offsite: never deleted
    either — that one applies to both passes). The nightly pass keeps its historical rule and
    fills no protected set.

.NOTES
    API key read from myia_qdrant/.env.production (QDRANT__SERVICE__API_KEY). Never printed.
    Sister restore: qdrant_snapshot_restore.ps1
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$QdrantUrl   = $(if ($env:QDRANT_URL) { $env:QDRANT_URL } else { 'http://localhost:6333' }),
    [string]$ApiKey      = '',
    [string]$Collection  = 'roo_tasks_semantic_index',
    [string]$MachineId   = '',
    [string]$SharedPath  = '',
    [string]$LocalCopyDir = 'D:\qdrant-backups',
    # Transit temp (download ~210 Go/nuit) : param > $env:TEMP.
    # H:\qdrant-tmp n'est PLUS prefere automatiquement (2026-11-20) : le Seagate USB est
    # DEFAILLANT (51 blocs defectueux, 2 197 resets USB, journal NTFS en echec — Maintenance#354)
    # et a tue l'upload du 20/11 a 14 % sur une erreur CRC de lecture. Il peut se re-enumerer par
    # intermittence : un Test-Path 'H:\' vrai a 02:41 renverrait le transit sur un disque mourant.
    # D: = transit des autres lanes (consigne Maintenance 20/11) ; E: porte la VHDX.
    [string]$TempDir = '',
    # TEMP-GUARD : marge exigee au-dela de la taille du snapshot sur le volume temp.
    [int]$TempMarginGB = 30,
    # Volume(s) de repli pour le transit, essayes dans l'ordre quand -TempDir n'est pas fourni et
    # que le premier candidat (le temp de l'utilisateur) ne laisse pas la place voulue.
    [string[]]$TempDirFallbacks = @('F:\qdrant-tmp'),
    # Plancher laisse libre sur le volume de transit APRES le telechargement (2026-11-26 : le
    # transit de 247,9 Go a porte C: a 2,5 % pendant que Maintenance cherchait l'ecrivain).
    [int]$TempFloorGB = 50,
    # Same floor as a share of the transit volume; the LARGER of -TempFloorGB and -TempFloorPct
    # applies. 50 GB alone was no floor on 2026-11-26: C: holds 3.7 TiB, its 5 % STOP threshold
    # is ~186 GiB, so a transit could keep 50 GB free and still cause a disk crisis.
    [int]$TempFloorPct = 6,
    # Host directory bound to /qdrant/snapshots (Q68). When the finished server-side snapshot is
    # a file there with the size the API reports, the fan-out reads it IN PLACE: no download, no
    # transit copy. '-' disables (always download). Default F:\Backups\qdrant\<MachineId>\server-snapshots.
    [string]$ServerSnapshotLocalRoot = '',
    # SERVER-VOLUME GUARD (2026-12-04). Since Q68 the snapshot directory IS a local volume (F:) and
    # the build writes the WHOLE artifact there BEFORE the fan-out reads it in place, so the floor
    # has to hold on the ARRIVAL state, not only on the departure one. Plancher = the larger of
    # -ServerFloorGB and -ServerFloorPct % of the volume: 5 % of F: = 400.07 Go on 2026-12-04
    # (total 8 001.42 Go) = Maintenance's STOP threshold on that volume.
    # 2026-12-09: the artifact size the guard subtracts used to come ONLY from a server-side
    # snapshot listed at that instant — but NO-TRANSIT deletes the artifact at the end of every
    # run, so that list is empty every night and the guard was comparing FREE to the floor alone.
    # It now falls back to the `serverSize=` line of the most recent nightly journal.
    [int]$ServerFloorGB = 50,
    [int]$ServerFloorPct = 5,
    # Growth margin applied to the last known artifact size to estimate the arrival state.
    # Measured 2026-12-04: +2.4858 % per day (270 435 128 320 -> 277 157 662 208 B).
    [int]$SnapshotGrowthPct = 10,
    [int]$MinPoints      = 100000,
    # Client timeout on the snapshot CREATION call. 1800 s was the old margin ("builds in ~8 min
    # at ~2M pts / 26 GB", 2026-08-20). Measured 2026-11-26: the 01:17Z run gave up at 1800 s
    # while the server kept building and finished at 10 961 s (3 h 02) for a 248 GB snapshot —
    # the collection is ~16.5M pts and the build is dominated by cold-page paging. 14 400 s (4 h)
    # left ~57 min of margin over that measurement, and it was CROSSED on 2026-12-03: the POST
    # lived 21 881.6 s (6 h 04) for 270 435 128 320 B at 20.9M pts (data written at 06:06:46Z,
    # checksum ~1 h 15 later), so the run died client-side at 14 400 s while the engine finished.
    # 28 800 s (8 h) leaves ~1 h 55 of margin over that measurement; a build that outlasts even
    # that is still recovered by the REUSE path (name-date match), as on 2026-12-03.
    [int]$CreateTimeoutSec = 28800,
    # Wait after a CLIENT timeout on that call (2026-12-21). Measured that morning: the 01:17Z run
    # gave up at 28 800 s (09:17:10Z, FATAL) while the engine wrote the archive until 12:01:32Z and
    # then checksummed it; GET .../snapshots lists only FINALIZED snapshots, so the artifact stayed
    # invisible and the fan-out waited for a manual relaunch. The run now re-lists the collection
    # every -CreatePollSec until the artifact of THAT call appears or -CreateWaitSec elapses
    # (3 h 43 to 5 h 18 were needed on 2026-12-21 after the 09:17:10Z timeout). The schtask stops
    # its run at 24 h (ExecutionTimeLimit P1D): the wait never eats the upload's share of that
    # budget — it is capped at -RunBudgetSec minus the run's age (14 h leaves 10 h = the longest
    # upload measured, 9 h 44 on 2026-12-20). 0 disables the wait (old behaviour: FATAL at once).
    [int]$CreateWaitSec  = 21600,
    [int]$CreatePollSec  = 300,
    [int]$RunBudgetSec   = 50400,
    # Retention: user ruling 2026-11-17 (GO via Maintenance) = keep 1 offsite copy, with Q29
    # doctrine: the predecessor is deleted ONLY after the new copy is verified server-side.
    # At 03:17 today's copy is still uploading (DriveFS lags hours) -> offsite deletion is
    # DEFERRED to the evening pass (-RetentionOnly, run by the 19:45 sweep). Historical: 3
    # (2026-10-07, Q4 "A+B"), 7 daily + 4 weekly Mondays (original).
    [int]$DailyKeep      = 1,
    [int]$WeeklyKeep     = 0,
    # Evening pass: skip snapshot creation, run retention only (verify today's copy
    # server-side, then permanently delete the predecessors). Exits 0 with a marker if
    # today's backup is absent anywhere (fail-safe: nothing deleted).
    [switch]$RetentionOnly,
    # Evening pass: age bound of the copy the pass is allowed to verify and keep.
    # The day's copy now arrives AFTER the last sweep of the day (measured 2026-12-24:
    # UPLOAD_DONE 21:52Z = 22:52 local, last sweep 19:17 local) and the calendar date has
    # rolled over by the next sweep (01:17 local): the old "a dir named TODAY" requirement
    # could not be met at ANY sweep time since 2026-12-21. The pass now targets the newest
    # DELIVERED copy whose age (from the local midnight of its date) stays under this bound
    # — 36 h accepts the 01:17 and 07:17 local sweeps of the next day. A stale delivery
    # (2 days or more) is REFUSED: nothing deleted.
    [int]$RetentionRefMaxAgeHours = 36,
    # Rotation in batches (maintainer's letter of 2026-12-29: "OK pour a)" + "effacement par
    # lots"). The rotation to 3 copies removes 11-12 permanent offsite copies at once; with a cap
    # one run deletes at most N day dirs, logs BY NAME what is left for the next run, and the next
    # run recomputes the keep set (every kept copy confirmed server-side again). 0 = no cap (the
    # behaviour before 2026-12-29). Under -WhatIf nothing is deleted, so nothing is counted: the
    # dry-run keeps listing EVERY candidate.
    [int]$RetentionMaxDeletes = 0,
    [string]$LogDir      = ''
)

$ErrorActionPreference = 'Stop'
# 2026-11-07: Invoke-WebRequest progress rendering throttles large downloads 10-50x in an
# INTERACTIVE console (measured 0.68 MB/s vs ~55 MB/s hidden; disk/CPU exonerated by dd/docker
# stats). The schtask VBS launcher is hidden so it never paid this cost; manual console runs did.
$ProgressPreference = 'SilentlyContinue'
# Run age = time since this line (2026-12-21): bounds the wait after a client timeout on the
# snapshot-creation POST against the schtask's 24 h ExecutionTimeLimit (see Wait-SnapshotAfterClientTimeout).
$runStartUtc = (Get-Date).ToUniversalTime()

# ========== RESOLVE INPUTS ==========

if ([string]::IsNullOrWhiteSpace($MachineId)) {
    $MachineId = if ($env:COMPUTERNAME) { $env:COMPUTERNAME.ToLowerInvariant() } else { (hostname).ToLowerInvariant() }
}
if ([string]::IsNullOrWhiteSpace($ServerSnapshotLocalRoot)) {
    $ServerSnapshotLocalRoot = "F:\Backups\qdrant\$MachineId\server-snapshots"
}

# API key: param > env > fork .env.production (QDRANT__SERVICE__API_KEY). Never echoed.
if ([string]::IsNullOrWhiteSpace($ApiKey)) {
    $ApiKey = $env:QDRANT__SERVICE__API_KEY
    if ([string]::IsNullOrWhiteSpace($ApiKey)) { $ApiKey = $env:QDRANT_API_KEY }
    if ([string]::IsNullOrWhiteSpace($ApiKey)) {
        $envFile = Join-Path $PSScriptRoot '..\.env.production'
        if (Test-Path $envFile) {
            $line = (Get-Content $envFile | Where-Object { $_ -match '^QDRANT__SERVICE__API_KEY=' } | Select-Object -First 1)
            if ($line) { $ApiKey = ($line -replace '^QDRANT__SERVICE__API_KEY=', '').Trim().Trim('"').Trim("'") }
        }
    }
}
if ([string]::IsNullOrWhiteSpace($ApiKey)) {
    [Console]::Error.WriteLine('ERROR: API key not found (param / $env:QDRANT__SERVICE__API_KEY / .env.production).')
    exit 1
}

$headers   = @{ 'Content-Type' = 'application/json'; 'api-key' = $ApiKey }
$dlHeaders = @{ 'api-key' = $ApiKey }

if ([string]::IsNullOrWhiteSpace($LogDir)) { $LogDir = Join-Path $PSScriptRoot '..\backups\snapshot-logs' }
if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
$dateStamp = Get-Date -Format 'yyyyMMdd'
$today     = Get-Date -Format 'yyyy-MM-dd'
$logFile   = Join-Path $LogDir "snapshot-backup-$dateStamp.log"

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $ts = Get-Date -Format 'yyyy-MM-ddTHH:mm:ssK'
    $line = "[$ts] [$Level] $Message"
    Add-Content -Path $logFile -Value $line -Encoding utf8
    Write-Information $line -InformationAction Continue
}

# Free/total bytes of the volume hosting a path. Defined at script scope (2026-12-04) because the
# SERVER-VOLUME GUARD needs it BEFORE the snapshot creation, and the transit block below used to
# define it inline, where it did not exist yet at that point.
function Get-DriveSpace {
    param([string]$Path)
    $drv = New-Object System.IO.DriveInfo([System.IO.Path]::GetPathRoot($Path))
    return @{ Free = [int64]$drv.AvailableFreeSpace; Total = [int64]$drv.TotalSize }
}

# After the snapshot-creation POST timed out ON THE CLIENT, poll the listing until the artifact of
# THAT call is finalised (2026-12-21). The API only lists FINALIZED snapshots, and the engine goes on
# writing and then checksumming the archive after the client gave up, so the question "is it done?"
# is answered by GET .../snapshots: this returns the snapshot description once an artifact that was
# ABSENT before the call and whose name carries a build time >= the call start is listed — the same
# filter as the catch body of the POST. Returns $null when the server answered with an HTTP status
# (500 included: the build is over), when the error is not a client timeout, when the wait is
# disabled or its budget is used up, or when nothing was listed in time: the caller keeps its FATAL
# and the REUSE path catches the artifact on the next run.
function Wait-SnapshotAfterClientTimeout {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][object]$ErrorRecord,
        [Parameter(Mandatory = $true)][string]$PostErr,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$BeforeNames,
        [Parameter(Mandatory = $true)][datetime]$PostStartedUtc,
        [Parameter(Mandatory = $true)][datetime]$RunStartUtc,
        [Parameter(Mandatory = $true)][string]$QdrantUrl,
        [Parameter(Mandatory = $true)][hashtable]$Headers,
        [Parameter(Mandatory = $true)][string]$Collection,
        [int]$CreateTimeoutSec = 28800,
        [int]$CreateWaitSec   = 21600,
        [int]$CreatePollSec   = 300,
        [int]$RunBudgetSec    = 50400
    )
    $now = (Get-Date).ToUniversalTime()
    # The server answered with an HTTP status: the build is over, there is nothing to wait for.
    $ex = $ErrorRecord.Exception
    if ($ex -and $ex.PSObject.Properties['Response'] -and $ex.Response) { return $null }
    # A client timeout: the message says so (English or French .NET wording) or the clock reached
    # -CreateTimeoutSec without an HTTP answer.
    $postElapsed = ($now - $PostStartedUtc).TotalSeconds
    $timedOut = ($PostErr -match '(?i)timed?\s?out|cancell?ed|elapsing|expir|annul') -or ($postElapsed -ge ($CreateTimeoutSec - 30))
    if (-not $timedOut -or $CreateWaitSec -le 0) { return $null }
    # Never eat the upload's share of the schtask's 24 h (ExecutionTimeLimit P1D, read 2026-12-21).
    $runAge = ($now - $RunStartUtc).TotalSeconds
    $waitSec = [math]::Min($CreateWaitSec, $RunBudgetSec - $runAge)
    if ($waitSec -le 0) {
        $null = Write-Log "POST create snapshot: client gave up after $([int]$postElapsed) s, the snapshot is not listed, and the run has no budget left to wait ($([int]$runAge) s of $RunBudgetSec s)" 'WARN'
        return $null
    }
    $null = Write-Log "POST create snapshot: client gave up after $([int]$postElapsed) s and the snapshot is not listed yet — the engine may still be writing or checksumming the archive; polling the listing every $CreatePollSec s for up to $([int]$waitSec) s" 'WARN'
    $waitUntil = $now.AddSeconds($waitSec)
    while ((Get-Date).ToUniversalTime() -lt $waitUntil) {
        Start-Sleep -Seconds $CreatePollSec
        $stored = $null
        try {
            $afterList = Invoke-RestMethod -Uri "$QdrantUrl/collections/$Collection/snapshots" -Headers $Headers -Method Get -TimeoutSec 60
            $stored = @($afterList.result) | Where-Object {
                $n = "$($_.name)"
                ($BeforeNames -notcontains $n) -and ($n -match '-(\d{4}-\d\d-\d\d-\d\d-\d\d-\d\d)(?:-\d+)?\.snapshot$') -and
                    ([datetime]::SpecifyKind([datetime]::ParseExact($Matches[1], 'yyyy-MM-dd-HH-mm-ss', [Globalization.CultureInfo]::InvariantCulture), 'Utc') -ge $PostStartedUtc)
            } | Sort-Object -Property name -Descending | Select-Object -First 1
        } catch { $stored = $null }
        if ($stored) {
            $null = Write-Log "POST create snapshot timed out on the client BUT the server finished the snapshot — using it: name=$($stored.name) serverSize=$($stored.size) (POST error: $PostErr)" 'WARN'
            return [pscustomobject]@{ result = $stored }
        }
        $null = Write-Log "snapshot not listed yet — waited $([int]((Get-Date).ToUniversalTime() - $now).TotalSeconds) s of $([int]$waitSec) s" 'INFO'
    }
    $null = Write-Log "POST create snapshot: still not listed after $([int]$waitSec) s of waiting — giving up (the REUSE path picks the artifact up on the next run)" 'WARN'
    return $null
}

# Destinations: list of @{ Name; Root } where Root/<date>/ holds the .snapshot files.
$destinations = @()
if ([string]::IsNullOrWhiteSpace($SharedPath)) { $SharedPath = $env:ROOSYNC_SHARED_PATH }
if ($SharedPath -eq '-') {
    Write-Log 'Offsite leg skipped (-SharedPath -)' 'WARN'
} elseif ([string]::IsNullOrWhiteSpace($SharedPath)) {
    Write-Log 'Offsite leg skipped: $env:ROOSYNC_SHARED_PATH not set and -SharedPath not provided' 'WARN'
} elseif (-not (Test-Path $SharedPath)) {
    Write-Log "Offsite leg skipped: SharedPath does not exist: $SharedPath" 'WARN'
} else {
    $destinations += @{ Name = 'offsite'; Root = "$SharedPath/qdrant-snapshots/$MachineId/$Collection" }
}
if (-not [string]::IsNullOrWhiteSpace($LocalCopyDir)) {
    $destinations += @{ Name = 'local'; Root = "$LocalCopyDir/$MachineId/$Collection" }
}
if ($destinations.Count -eq 0) {
    [Console]::Error.WriteLine('ERROR: no backup destination (offsite skipped and LocalCopyDir empty).')
    exit 1
}

Write-Log "Backup start: machine=$MachineId collection=$Collection qdrant=$QdrantUrl dests=$([string]::Join(',', ($destinations | ForEach-Object { $_.Name })))"

# ========== POISON-GUARD ==========

try {
    $info = Invoke-RestMethod -Uri "$QdrantUrl/collections/$Collection" -Headers $headers -Method Get -TimeoutSec 60
} catch {
    Write-Log "FATAL: cannot read collection (qdrant down or gate-refused?): $($_.Exception.Message)" 'ERROR'
    [Console]::Error.WriteLine("Cannot read collection $Collection : $($_.Exception.Message)")
    exit 1
}
$pts = [int]$info.result.points_count
$status = $info.result.status
Write-Log "Collection state: points=$pts status=$status"
if ($pts -lt $MinPoints) {
    Write-Log "POISON-GUARD TRIPPED: points=$pts < MinPoints=$MinPoints. Aborting (no snapshot, no retention)." 'ERROR'
    [Console]::Error.WriteLine("POISON-GUARD: $Collection has only $pts points (< $MinPoints). Refusing to back up a possibly-wiped collection.")
    exit 2
}

# ========== ORPHAN CLEANUP ==========
# The server-side delete below only runs at the END of a successful run, so every failed/
# interrupted run leaves its snapshot behind (2026-08-22: 9 orphans / ~151 GB accumulated
# since May). Purge server-side snapshots older than 48h up-front; the margin avoids racing
# a concurrent live run. Offsite history is unaffected (retention runs on its own tree).

try {
    $orphList = Invoke-RestMethod -Uri "$QdrantUrl/collections/$Collection/snapshots" -Headers $headers -Method Get -TimeoutSec 60
    $orphCutoff = (Get-Date).ToUniversalTime().AddHours(-48)
    $orphDeleted = 0
    foreach ($s in @($orphList.result)) {
        # 2026-11-26: v1.20.2 returns creation_time NULL (measured on the 26/11 artifact), so the
        # Parse below threw for every snapshot and this cleanup had silently stopped deleting. Fall
        # back to the UTC build time carried by the NAME (...-yyyy-MM-dd-HH-mm-ss[-N].snapshot).
        $ct = $null
        if ($s.creation_time) {
            $ct = [datetime]::Parse("$($s.creation_time)", [Globalization.CultureInfo]::InvariantCulture).ToUniversalTime()
        } elseif ("$($s.name)" -match '-(\d{4}-\d\d-\d\d-\d\d-\d\d-\d\d)(?:-\d+)?\.snapshot$') {
            $ct = [datetime]::SpecifyKind([datetime]::ParseExact($Matches[1], 'yyyy-MM-dd-HH-mm-ss', [Globalization.CultureInfo]::InvariantCulture), 'Utc')
        }
        if ($null -eq $ct) { continue }
        if ($ct -lt $orphCutoff) {
            if ($WhatIfPreference) {
                # 2026-12-28: a dry-run deletes NOTHING. This block runs before the retention gate,
                # so every -WhatIf run of the evening pass issued a REAL server-side DELETE here
                # (measured that day: "0 deleted of 0" on four dry-runs — nothing was listed, so
                # nothing was lost; the gesture was there all the same).
                Write-Log "WhatIf: would delete server-side orphan snapshot $($s.name) ($([math]::Round($s.size/1GB,2)) GB, created $($ct.ToString('s'))Z)"
                continue
            }
            try {
                $null = Invoke-RestMethod -Uri "$QdrantUrl/collections/$Collection/snapshots/$($s.name)" -Headers $headers -Method Delete -TimeoutSec 300
                $orphDeleted++
                Write-Log "Orphan cleanup: deleted server-side snapshot $($s.name) ($([math]::Round($s.size/1GB,2)) GB, created $($ct.ToString('s'))Z)"
            } catch { Write-Log "WARN: orphan delete failed $($s.name): $($_.Exception.Message)" 'WARN' }
        }
    }
    # Always log the summary: a silent success is indistinguishable from "block never ran".
    Write-Log "Orphan cleanup: $orphDeleted deleted of $(@($orphList.result).Count) server-side snapshot(s) (cutoff 48h)"
} catch { Write-Log "WARN: orphan cleanup list failed (non-fatal): $($_.Exception.Message)" 'WARN' }

# ========== EVENING-PASS REFERENCE DATE (2026-12-25) ==========
# The evening pass (-RetentionOnly) used to require a destination dir named TODAY. Since the
# collection grew, the day's copy now arrives AFTER the last sweep of the day (measured
# 2026-12-24: UPLOAD_DONE 21:52Z = 22:52 local, while the last sweep is 19:17 local) and the
# calendar date has rolled over by the next sweep (01:17 local): the pass could not succeed at ANY
# sweep time since 2026-12-21 (12 days, 10 copies pending rotation).
# The pass now targets the newest DELIVERED copy (a day dir that really holds a .snapshot file)
# whose age stays within -RetentionRefMaxAgeHours. The SA GATE still has to confirm that copy
# SERVER-SIDE before anything is deleted ("verify the new before deleting the old"), and a copy
# whose age is out of bound is REFUSED (nothing deleted).

function Get-EveningPassRefDate {
    # Newest DELIVERED copy (day dir holding a .snapshot file) not older than $MaxAgeHours.
    # $null when nothing qualifies => the caller deletes nothing (fail-safe).
    param([object[]]$Destinations, [int]$MaxAgeHours, [datetime]$Now)
    $best = $null
    foreach ($d in $Destinations) {
        if (-not (Test-Path $d.Root)) { continue }
        $dirs = @(Get-ChildItem -Path $d.Root -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}$' } | Sort-Object Name -Descending)
        foreach ($dir in $dirs) {
            $file = Get-ChildItem -Path (Join-Path $d.Root $dir.Name) -Filter '*.snapshot' -File -ErrorAction SilentlyContinue | Select-Object -First 1
            if (-not $file) { continue }          # dir without file: not delivered
            $age = [math]::Round(($Now - [datetime]::ParseExact($dir.Name, 'yyyy-MM-dd', $null)).TotalHours, 2)
            if ($age -gt $MaxAgeHours) { break }  # too old: the older ones are older still
            if ((-not $best) -or ($dir.Name -gt $best)) { $best = $dir.Name }
            break
        }
    }
    return $best
}
# ---- END Get-EveningPassRefDate ----

function Get-RetentionDeleteCandidates {
    # Evening pass: only the dirs STRICTLY OLDER than the verified reference copy are candidates,
    # and the reference itself is kept. Nightly pass: every dir outside the keep set.
    # $Protected = copies that could NOT be confirmed (2026-12-28): they are never deleted, and
    # they do not consume a keep slot either (they are not in $Keep). Filled by the evening pass
    # only; it is empty in the nightly pass.
    param([object[]]$DayDirs, $Keep, [string]$RefDate, [bool]$EveningPass, $Protected)
    $isProtected = { param($n) if ($Protected -and $Protected.Contains($n)) { return $true } return $false }
    if ($EveningPass) {
        return @($DayDirs | Where-Object { ($_.Name -lt $RefDate) -and (-not $Keep.Contains($_.Name)) -and (-not (& $isProtected $_.Name)) })
    }
    return @($DayDirs | Where-Object { (-not $Keep.Contains($_.Name)) -and (-not (& $isProtected $_.Name)) })
}
# ---- END Get-RetentionDeleteCandidates ----

function Get-RetentionCopyConfirmation {
    # 2026-12-28: a kept copy must be CONFIRMED, not merely PRESENT locally.
    # For the offsite destination the truth is SERVER-SIDE: the upload is a direct Drive API
    # call (the G: tree is only a mirror of it), so a local .snapshot file can exist for a night
    # whose file was never delivered (silent DriveFS failure class, 2026-09-03 / 2026-11-17).
    # Such a dir must neither take a keep slot (it would push a REAL older copy out) nor be
    # deleted (it may be the only artifact of that night).
    # Returns one of three states:
    #   'nofile'       dir without a .snapshot file: not a copy (residue), deletable, no slot;
    #   'confirmed'    the copy exists where the destination's truth lives;
    #   'unconfirmed'  a file is present but its delivery could not be confirmed => protected
    #                  (by the evening pass, the only caller that builds a protected set).
    # -SaVerifyPath $null => the local destination: the local file IS the copy.
    param([string]$Root, [string]$DirName, [string]$SaVerifyPath)
    $file = @(Get-ChildItem -Path "$Root/$DirName" -Filter '*.snapshot' -File -ErrorAction SilentlyContinue | Select-Object -First 1)
    if ($file.Count -eq 0) { return 'nofile' }
    if (-not $SaVerifyPath) { return 'confirmed' }
    try {
        $out = & powershell.exe -NoProfile -File $SaVerifyPath -SnapshotName $file[0].Name -ExpectedSizeBytes $file[0].Length 2>&1
        $rc = $LASTEXITCODE
        foreach ($l in @($out)) { if ($l) { Write-Log "SA gate (keep check $DirName): $l" } }
        if ($rc -eq 0) { return 'confirmed' }
        Write-Log "SA gate (keep check $DirName): copy NOT confirmed server-side (rc=$rc) — no keep slot, protected from deletion" 'WARN'
        return 'unconfirmed'
    } catch {
        Write-Log "SA gate (keep check $DirName): verifier invocation failed: $($_.Exception.Message) — no keep slot, protected from deletion" 'WARN'
        return 'unconfirmed'
    }
}
# ---- END Get-RetentionCopyConfirmation ----

function Get-EveningPassOlderKept {
    # Evening pass (-RetentionOnly), since 2026-12-28: the DailyKeep - 1 newest CONFIRMED copies
    # STRICTLY OLDER than the reference date. The pass used to keep the reference copy alone and to
    # ignore -DailyKeep (measured 2026-12-28: the same 13 deletions with -DailyKeep 3 as with the
    # default). A dir without a .snapshot file (residue of an aborted upload) is not a copy: it
    # never counts and stays deletable. Returns nothing for DailyKeep <= 1, i.e. the historical
    # behaviour.
    # -Verify (scriptblock, optional): the confirmation oracle, called with the dir NAME; it
    # returns 'confirmed', 'unconfirmed' or 'nofile' (see Get-RetentionCopyConfirmation). Without
    # it the local presence of a .snapshot file decides (local destination). An UNCONFIRMED dir
    # takes no slot and is reported in -Unconfirmed (the caller then protects it from deletion);
    # an oracle that throws counts as unconfirmed (fail-safe).
    param([object[]]$DayDirs, [string]$RefDate, [int]$DailyKeep, [scriptblock]$Verify, [System.Collections.Generic.List[string]]$Unconfirmed)
    $n = $DailyKeep - 1
    if ($n -le 0) { return }
    $kept = New-Object System.Collections.Generic.List[string]
    foreach ($dir in @($DayDirs | Where-Object { $_.Name -lt $RefDate } | Sort-Object Name -Descending)) {
        $state = 'confirmed'
        if ($Verify) {
            try { $state = [string](& $Verify $dir.Name) } catch { $state = 'unconfirmed' }
        } else {
            $file = @(Get-ChildItem -Path $dir.FullName -Filter '*.snapshot' -File -ErrorAction SilentlyContinue)
            if ($file.Count -eq 0) { $state = 'nofile' }
        }
        if ($state -eq 'confirmed') {
            $kept.Add($dir.Name)
            if ($kept.Count -ge $n) { break }
        } elseif ($state -eq 'unconfirmed') {
            # NOT 'if ($Unconfirmed)': an EMPTY collection is FALSE in PowerShell — the list would
            # never be filled (measured 2026-12-28, selftest T11).
            if ($null -ne $Unconfirmed) { [void]$Unconfirmed.Add($dir.Name) }
        }
    }
    return $kept.ToArray()
}
# ---- END Get-EveningPassOlderKept ----

# Batch cap of the rotation (maintainer's letter of 2026-12-29: "effacement par lots"). One run
# may delete at most -RetentionMaxDeletes day dirs; the candidates beyond the cap are logged BY
# NAME and left for the next run, which recomputes the keep set and confirms it server-side again.
# Under -WhatIf nothing is deleted => $Deleted stays 0 => the dry-run lists EVERY candidate (no
# batch boundary); the split is only announced.
function Test-RetentionBatchLimit {
    param([int]$MaxDeletes = 0, [int]$Deleted = 0)
    return (($MaxDeletes -gt 0) -and ($Deleted -ge $MaxDeletes))
}
# ---- END Test-RetentionBatchLimit ----

$refDate = $today
$eveningPassSkip = $false
if ($RetentionOnly) {
    $ref = Get-EveningPassRefDate -Destinations $destinations -MaxAgeHours $RetentionRefMaxAgeHours -Now (Get-Date)
    if (-not $ref) {
        Write-Log "EVENING-PASS SKIPPED: no delivered copy within $RetentionRefMaxAgeHours h - nothing deleted (fail-safe)." 'WARN'
        $eveningPassSkip = $true
    } else {
        $refDate = $ref
        $refAgeHours = [math]::Round(((Get-Date) - [datetime]::ParseExact($refDate, 'yyyy-MM-dd', $null)).TotalHours, 2)
        Write-Log "EVENING-PASS reference date: $refDate (age $refAgeHours h, bound $RetentionRefMaxAgeHours h)"
    }
}

# ========== IDEMPOTENCY (per-destination) ==========
# Skip server snapshot only if EVERY destination already has today's. If some have it and some
# don't, copy the existing file to the missing ones (no need to re-snapshot the server).

$missing = @()
$existingTodayPath = $null
foreach ($d in $destinations) {
    $dayDir = "$($d.Root)/$refDate"
    $ex = @()
    if (Test-Path $dayDir) { $ex = @(Get-ChildItem -Path $dayDir -Filter '*.snapshot' -File -ErrorAction SilentlyContinue) }
    if ($ex.Count -gt 0) {
        if (-not $existingTodayPath) { $existingTodayPath = $ex[0].FullName }
        Write-Log "$($d.Name) already has the $refDate snapshot ($($ex[0].Name))"
    } else {
        $missing += $d
    }
}

$newSnapshotSize = 0L
$sourceFile = $null
$tmp = $null
# NO-TRANSIT: true when $tmp is the server-side snapshot file itself (read in place, never a copy).
$tmpIsServerSide = $false

if ($RetentionOnly -and $eveningPassSkip) {
    Write-Log 'EVENING-PASS SKIPPED: no fresh delivered copy to verify - nothing deleted (fail-safe).'
    Write-Log 'Backup done'
    exit 0
}

if ($RetentionOnly -and $missing.Count -gt 0) {
    Write-Log "EVENING-PASS SKIPPED: the $refDate snapshot absent from: $(($missing | ForEach-Object { $_.Name }) -join ', ') — nothing deleted (fail-safe)."
    Write-Log 'Backup done'
    exit 0
}

if ($missing.Count -eq 0) {
    Write-Log "Idempotent: all destinations have the $refDate snapshot."
} elseif ($existingTodayPath) {
    # Reuse the already-created snapshot; just fan it out to the missing destinations.
    $sourceFile = $existingTodayPath
    $newSnapshotSize = (Get-Item $sourceFile).Length
    Write-Log "Reusing existing snapshot for $($missing.Count) missing dest(s): $sourceFile ($newSnapshotSize bytes)"
} else {
    # No destination has today's. Before POSTing a NEW ~220 GB snapshot, check whether an
    # interrupted earlier run already left a COMPLETED one server-side (2026-11-23: the 02:17
    # run died on the 1800s HttpClient timeout while the server kept building — a naive rerun
    # stacks a second ~220 GB artifact inside the VHDX, the 19/11 failure class). Qdrant only
    # lists FINALIZED snapshots, so anything found here is restorable as-is.
    $reuse = $null
    $srvList = $null
    try {
        $srvList = Invoke-RestMethod -Uri "$QdrantUrl/collections/$Collection/snapshots" -Headers $headers -Method Get -TimeoutSec 60
        # creation_time is a UTC timestamp whose yyyy-MM-dd prefix equals the date embedded
        # in the snapshot NAME; nightly runs (03:17 local = 02:17 UTC) share the date in both
        # zones. String prefix = no timezone-parsing drift between PS 5.1 and 7.
        # 2026-11-26: creation_time came back NULL on v1.20.2 for the snapshot the engine really
        # built (measured on the 01:17Z artifact), so this filter never matched and a rerun would
        # have stacked a SECOND ~248 GB snapshot. Fall back to the UTC date embedded in the name.
        $todayUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')
        $reuse = @($srvList.result) | Where-Object {
            $ct = if ($_.creation_time) { "$($_.creation_time)" } else { '' }
            $nd = if ("$($_.name)" -match '-(\d{4}-\d\d-\d\d)-\d\d-\d\d-\d\d-') { $Matches[1] } else { '' }
            ($ct -ne '' -and $ct.StartsWith($today)) -or ($nd -ne '' -and ($nd -eq $today -or $nd -eq $todayUtc))
        } | Sort-Object -Property name -Descending | Select-Object -First 1
    } catch { Write-Log "WARN: reuse-check list failed (non-fatal, creating fresh): $($_.Exception.Message)" 'WARN' }

    # ---- SERVER-VOLUME GUARD (arrival state, 2026-12-04) ----
    # The Q68 snapshot directory is a LOCAL VOLUME (F:): the build writes the whole artifact there
    # BEFORE the fan-out reads it in place, so the floor must still hold AFTER the arrival — not
    # only before the departure. Measured 2026-12-04: F: = 8 001.42 Go total, 516.97 Go free
    # (6.4610 %) with the 04/12 artifact still in place; a second build would land it at ~3.18 %,
    # i.e. 145 851 166 413 B BELOW the 5 % floor Maintenance holds on this volume. The REUSE filter
    # only matches a snapshot dated TODAY, so the 04/12 artifact is NOT reused by the 05/12 run —
    # the only barrier was a convention. This guard makes it a rule: refuse the creation, rotate
    # nothing, exit 1. A volume that cannot be MEASURED is "unknown", not a measured state: the
    # guard then does not act (deaf-probe discipline) and says so.
    $serverVolumeGuard = 'PASS'
    if (-not $reuse) {
        $guardBase = 0L
        foreach ($gs in @($srvList.result)) { if ([int64]$gs.size -gt $guardBase) { $guardBase = [int64]$gs.size } }
        $guardExpected = [int64]($guardBase * (100.0 + $SnapshotGrowthPct) / 100.0)
        $guardFree = -1
        $guardFloor = 0L
        try {
            $guardSpace = Get-DriveSpace $ServerSnapshotLocalRoot
            $guardFree = [int64]$guardSpace.Free
            $guardFloor = [int64]([math]::Floor([double]$guardSpace.Total * $ServerFloorPct / 100.0))
            if ($guardFloor -lt ([int64]$ServerFloorGB * 1GB)) { $guardFloor = [int64]$ServerFloorGB * 1GB }
        } catch {
            Write-Log "WARN: SERVER-VOLUME GUARD could not measure $ServerSnapshotLocalRoot ($($_.Exception.Message)) — measurement unknown, guard not applied" 'WARN'
        }
        if ($guardBase -le 0) {
            # 2026-12-09 (7th nightly journal carrying the blind spot): since Q68 + NO-TRANSIT the
            # fan-out DELETES the artifact at the end of every run, so at guard time the server
            # lists NO snapshot at all -> guardBase stayed 0 -> guardExpected 0 -> the projection
            # was just "free", and the ~300 GB the build is about to write were never subtracted.
            # Measured: on 2026-12-09, F: had 737.5 GiB free and the floor is 372.6 GiB, so the
            # guard PASSED while the arrival state would be 737.5 - 285 = 452 GiB... only luck. On
            # a fuller volume it would have passed a creation landing BELOW the floor.
            # Fix: when the server lists nothing, take the reference size from the most recent
            # nightly JOURNAL (serverSize=<bytes>, written by this very script every night).
            # Local, no network, monotonic with the data. Nothing found = the previous behaviour.
            $guardRefSize = 0L
            $guardRefLog = $null
            try {
                $guardLogDir = (Get-Variable -Name LogDir -ValueOnly -ErrorAction SilentlyContinue)
                if ([string]::IsNullOrWhiteSpace($guardLogDir)) { $guardLogDir = Join-Path $PSScriptRoot '..\backups\snapshot-logs' }
                $guardCand = @(Get-ChildItem -Path $guardLogDir -Filter 'snapshot-backup-*.log' -ErrorAction Stop |
                               Sort-Object -Property Name -Descending | Select-Object -First 10)
                foreach ($f in $guardCand) {
                    $txt = Get-Content -LiteralPath $f.FullName -Raw
                    if (-not $txt) { continue }
                    $mm = [regex]::Matches($txt, 'serverSize=(\d+)')
                    if ($mm.Count -gt 0) {
                        $candidateSize = [int64]$mm[$mm.Count - 1].Groups[1].Value
                        if ($candidateSize -gt 0) { $guardRefSize = $candidateSize; $guardRefLog = $f.Name; break }
                    }
                }
            } catch {
                Write-Log "WARN: SERVER-VOLUME GUARD journal reference unreadable ($($_.Exception.Message)) — floor alone is checked" 'WARN'
            }
            if ($guardRefSize -gt 0) {
                $guardBase = $guardRefSize
                $guardExpected = [int64]($guardBase * (100.0 + $SnapshotGrowthPct) / 100.0)
                Write-Log "SERVER-VOLUME GUARD: no server-side snapshot listed — artifact reference $guardBase B taken from the most recent journal ($guardRefLog), growth margin $SnapshotGrowthPct %"
            }
        }
        if ($guardBase -le 0) {
            Write-Log "WARN: SERVER-VOLUME GUARD has no known artifact size (no server-side snapshot listed, no journal reference) — the floor alone is checked" 'WARN'
        }
        if ($guardFree -ge 0) {
            $guardProjected = $guardFree - $guardExpected
            if ($guardProjected -lt $guardFloor) {
                if ($WhatIfPreference) {
                    $serverVolumeGuard = 'WOULD_REFUSE'
                    Write-Log "WhatIf: SERVER-VOLUME GUARD would REFUSE the creation: free=$([math]::Round($guardFree/1GB,1)) GiB - expected artifact $guardExpected B = projected $([math]::Round($guardProjected/1GB,1)) GiB < floor $([math]::Round($guardFloor/1GB,1)) GiB (max of $ServerFloorGB GiB and $ServerFloorPct % of the volume)" 'WARN'
                } else {
                    $serverVolumeGuard = 'REFUSED'
                    Write-Log "FATAL: SERVER-VOLUME GUARD: creating a snapshot would leave the server volume with $([math]::Round($guardProjected/1GB,1)) GiB free < floor $([math]::Round($guardFloor/1GB,1)) GiB (free=$([math]::Round($guardFree/1GB,1)) GiB, expected artifact $guardExpected B, growth margin $SnapshotGrowthPct %) — creation REFUSED, nothing rotated" 'ERROR'
                }
            } else {
                Write-Log "SERVER-VOLUME GUARD: ok — free=$([math]::Round($guardFree/1GB,1)) GiB, expected artifact $guardExpected B, projected $([math]::Round($guardProjected/1GB,1)) GiB >= floor $([math]::Round($guardFloor/1GB,1)) GiB"
            }
        }
    }
    # ---- END SERVER-VOLUME GUARD ----

    if ($serverVolumeGuard -eq 'REFUSED') {
        Write-Log 'FATAL: SERVER-VOLUME GUARD refused the snapshot creation — nothing created, nothing rotated (the previous offsite copy is untouched).' 'ERROR'
        [Console]::Error.WriteLine('SERVER-VOLUME GUARD: creation refused (the arrival state would breach the floor on the server volume).')
        exit 1
    }

    $snapName = $null
    $snapSize = 0L
    $createdThisRun = $false
    if ($reuse) {
        $snapName = $reuse.name
        $snapSize = [int64]$reuse.size
        Write-Log "REUSE: today's server-side snapshot already exists (leftover from an interrupted run): name=$snapName serverSize=$snapSize — creation SKIPPED"
    } elseif ($PSCmdlet.ShouldProcess("$QdrantUrl/collections/$Collection/snapshots", 'POST create snapshot')) {
        $beforeNames = @(@($srvList.result) | ForEach-Object { "$($_.name)" })
        $postStartedUtc = (Get-Date).ToUniversalTime().AddSeconds(-5)
        $createResp = $null
        try {
            # -CreateTimeoutSec (default 14 400 s): measured 10 961 s on 2026-11-26 for 248 GB
            # at ~16.5M pts; the old 1800 s was tuned when the snapshot built in ~8 min.
            $createResp = Invoke-RestMethod -Uri "$QdrantUrl/collections/$Collection/snapshots" -Headers $headers -Method Post -TimeoutSec $CreateTimeoutSec
        } catch {
            # 2026-11-26 (measured, 5-point collection on the F: bind): the engine can answer 500
            # AFTER storing a complete snapshot — "failed to query resolved metadata <final path>:
            # No such file or directory" on the metadata query that follows the final rename. A 500
            # on the POST is therefore no proof of failure. Re-list: a snapshot that was absent
            # before the call and whose name carries the build time of this call IS our artifact
            # (the API only lists FINALIZED snapshots). Anything else stays FATAL — except a CLIENT
            # TIMEOUT (2026-12-21): the build is then still running server-side, and the else-branch
            # waits for the listing instead of dying (the REUSE path remains the fallback).
            $postErr = $_.Exception.Message
            $stored = $null
            try {
                $afterList = Invoke-RestMethod -Uri "$QdrantUrl/collections/$Collection/snapshots" -Headers $headers -Method Get -TimeoutSec 60
                $stored = @($afterList.result) | Where-Object {
                    $n = "$($_.name)"
                    ($beforeNames -notcontains $n) -and ($n -match '-(\d{4}-\d\d-\d\d-\d\d-\d\d-\d\d)(?:-\d+)?\.snapshot$') -and
                        ([datetime]::SpecifyKind([datetime]::ParseExact($Matches[1], 'yyyy-MM-dd-HH-mm-ss', [Globalization.CultureInfo]::InvariantCulture), 'Utc') -ge $postStartedUtc)
                } | Sort-Object -Property name -Descending | Select-Object -First 1
            } catch { }
            if ($stored) {
                Write-Log "POST create snapshot returned an error BUT the server stored a complete snapshot during the call — using it: name=$($stored.name) serverSize=$($stored.size) (POST error: $postErr)" 'WARN'
                $createResp = [pscustomobject]@{ result = [pscustomobject]@{ name = $stored.name; size = $stored.size } }
            } else {
                # 2026-12-21: a CLIENT timeout is not a failed build — the run waits for the listing
                # (Wait-SnapshotAfterClientTimeout) instead of dying while the engine is still busy.
                # Every other error, and a wait that found nothing, still end here: FATAL, and the
                # REUSE path catches the artifact on the next run.
                $createResp = Wait-SnapshotAfterClientTimeout -ErrorRecord $_ -PostErr $postErr -BeforeNames $beforeNames -PostStartedUtc $postStartedUtc -RunStartUtc $runStartUtc -QdrantUrl $QdrantUrl -Headers $headers -Collection $Collection -CreateTimeoutSec $CreateTimeoutSec -CreateWaitSec $CreateWaitSec -CreatePollSec $CreatePollSec -RunBudgetSec $RunBudgetSec
                if ($null -eq $createResp) { Write-Log "FATAL: snapshot creation failed: $postErr" 'ERROR'; exit 1 }
            }
        }
        $snapName = $createResp.result.name
        if ([string]::IsNullOrWhiteSpace($snapName)) { Write-Log 'FATAL: snapshot response missing name' 'ERROR'; exit 1 }
        $snapSize = [int64]$createResp.result.size
        $createdThisRun = $true
        Write-Log "Snapshot created: name=$snapName serverSize=$snapSize"
    } else {
        Write-Log 'WhatIf: would create + download snapshot, then distribute to all destinations'
    }

    if ($snapName) {
        # NO-TRANSIT (2026-11-26). Since Q68 the server-side snapshot directory IS a local volume
        # (F:\Backups\qdrant\<machine>\server-snapshots, bound to /qdrant/snapshots): the finished
        # artifact is already a file on this host. When it is reachable here with the size the API
        # reports, the fan-out reads THAT file — no ~248 GB download, no second copy, no transit
        # volume. The file is removed only AFTER the fan-out succeeded (see finally), so a failed
        # upload leaves a complete artifact that the REUSE path picks up on the next run instead of
        # dropping the only copy. Identity = collection + snapshot name (second-precision build
        # time + collection id) AND exact byte size; anything else falls back to the download.
        $directPath = $null
        if ($ServerSnapshotLocalRoot -ne '-') {
            $candPath = Join-Path (Join-Path $ServerSnapshotLocalRoot $Collection) $snapName
            if (Test-Path -LiteralPath $candPath -PathType Leaf) {
                $candLen = (Get-Item -LiteralPath $candPath).Length
                if ($snapSize -gt 0 -and $candLen -ne $snapSize) {
                    Write-Log "Server-side local file found but its size ($candLen) differs from the API ($snapSize) — HTTP download instead" 'WARN'
                } else {
                    $directPath = $candPath
                }
            }
        }
        if ($directPath) {
            $tmpIsServerSide = $true
            $tmp = $directPath
            $sourceFile = $directPath
            $newSnapshotSize = (Get-Item -LiteralPath $directPath).Length
            Write-Log "NO-TRANSIT: fan-out reads the server-side snapshot file itself (no download, no temp copy): $directPath"
        } else {
            # Choix du volume de transit AVANT le telechargement. Le TEMP-GUARD ne refusait que si la
            # place manquait ; il ne cherchait pas un autre volume. Le 26/11 le transit de 247,9 Go a
            # porte C: de ~74 % a 2,5 % (Maintenance en crise disque), alors que F: avait 793 Go libres.
            # Regle : le candidat doit garder snapSize + marge + plancher libres, sinon on passe au
            # suivant ; si AUCUN ne convient on REFUSE (exit 1). Plus de repli sur %TEMP% « quand meme » :
            # le soir du 26/11 C: etait remontee a 324 GiB, assez pour rechoisir C: et refaire tomber
            # le volume a 2,5 % au milieu de la campagne de recuperation disque.
            # Plancher = le plus grand de -TempFloorGB et de -TempFloorPct % du volume.
            # Get-DriveSpace est defini au niveau script (2026-12-04, pour la SERVER-VOLUME GUARD).
            $noTransitVolume = $false
            if ([string]::IsNullOrWhiteSpace($TempDir)) {
                $picked = $null
                foreach ($cand in (@($env:TEMP) + @($TempDirFallbacks))) {
                    if ([string]::IsNullOrWhiteSpace($cand)) { continue }
                    try {
                        $candSpace = Get-DriveSpace $cand
                        $candFree = [int64]$candSpace.Free
                        $candFloor = [int64]([math]::Floor([double]$candSpace.Total * $TempFloorPct / 100.0))
                        if ($candFloor -lt ([int64]$TempFloorGB * 1GB)) { $candFloor = [int64]$TempFloorGB * 1GB }
                    } catch { continue }
                    $candNeed = $snapSize + ([int64]$TempMarginGB * 1GB) + $candFloor
                    if ($snapSize -le 0 -or $candFree -ge $candNeed) { $picked = $cand; break }
                    Write-Log "Temp candidate skipped: $cand free=$([math]::Round($candFree/1GB,1)) GiB < need=$([math]::Round($candNeed/1GB,1)) GiB (snapshot + margin $TempMarginGB + floor $([math]::Round($candFloor/1GB,1)) GiB)" 'WARN'
                }
                if ($picked) {
                    $TempDir = $picked
                    Write-Log "Temp volume selected: $TempDir"
                } else {
                    $noTransitVolume = $true
                    $TempDir = $env:TEMP
                }
            }
            if (-not (Test-Path $TempDir)) { New-Item -ItemType Directory -Path $TempDir -Force | Out-Null }
            # TEMP-GUARD (2026-11-20): a ~210 GB download must never fill the temp volume (C: by
            # default = the whole machine). Refuse cleanly and exit 1 — nothing rotated.
            # On refusal: a snapshot CREATED this run is dropped server-side (nobody else wants it,
            # else it lingers 48h inside the VHDX until orphan cleanup); a REUSED one is KEPT — it
            # is the only completed artifact of an interrupted run, retryable with a larger -TempDir.
            $tempRoot = [System.IO.Path]::GetPathRoot((Resolve-Path -LiteralPath $TempDir).ProviderPath)
            $tempFree = [int64](New-Object System.IO.DriveInfo($tempRoot)).AvailableFreeSpace
            $tempNeed = $snapSize + ([int64]$TempMarginGB * 1GB)
            if ($noTransitVolume) {
                Write-Log "FATAL: TRANSIT-GUARD: no transit volume keeps snapshot $snapSize + margin $TempMarginGB GiB + floor (max of $TempFloorGB GiB and $TempFloorPct %) free — download REFUSED" 'ERROR'
            } else {
                Write-Log "Temp dir: $TempDir (free=$([math]::Round($tempFree/1GB,1)) GiB, need=$([math]::Round($tempNeed/1GB,1)) GiB incl. margin $TempMarginGB GiB)"
                if ($snapSize -gt 0 -and $tempFree -lt $tempNeed) {
                    Write-Log "FATAL: TEMP-GUARD: $TempDir has $tempFree bytes free < snapshot $snapSize + margin $TempMarginGB GiB — download REFUSED (pass -TempDir on a larger volume)" 'ERROR'
                }
            }
            if ($noTransitVolume -or ($snapSize -gt 0 -and $tempFree -lt $tempNeed)) {
                if ($createdThisRun) {
                    try {
                        $null = Invoke-RestMethod -Uri "$QdrantUrl/collections/$Collection/snapshots/$snapName" -Headers $headers -Method Delete -TimeoutSec 120
                        Write-Log "Server-side snapshot cleaned after TEMP-GUARD refusal: $snapName"
                    } catch { Write-Log "WARN: server-side cleanup after TEMP-GUARD failed (orphan cleanup will catch it at 48h): $($_.Exception.Message)" 'WARN' }
                } else {
                    Write-Log "TEMP-GUARD: reused server-side snapshot KEPT for retry ($snapName; orphan cleanup holds it 48h)" 'WARN'
                }
                exit 1
            }
            $tmp = Join-Path $TempDir $snapName
            try {
                Invoke-WebRequest -Uri "$QdrantUrl/collections/$Collection/snapshots/$snapName" -Headers $dlHeaders -OutFile $tmp -TimeoutSec 3600
            } catch { Write-Log "FATAL: download failed: $($_.Exception.Message)" 'ERROR'; exit 1 }
            $sourceFile = $tmp
            $newSnapshotSize = (Get-Item $tmp).Length
            Write-Log "Downloaded to temp: size=$newSnapshotSize bytes"
            # Server-side cleanup (non-fatal) — safe for BOTH paths: the download succeeded, so the
            # data now exists locally and is being fanned out below.
            try {
                $null = Invoke-RestMethod -Uri "$QdrantUrl/collections/$Collection/snapshots/$snapName" -Headers $headers -Method Delete -TimeoutSec 120
                Write-Log "Server-side snapshot cleaned: $snapName"
            } catch { Write-Log "WARN: server-side cleanup failed (non-fatal): $($_.Exception.Message)" 'WARN' }
        }
    }
}

# Fan out the source file (existing or freshly downloaded) to every missing destination.
# The copy is the step that actually moves the data, and it was the one fatal step with no catch.
# On 2026-08-15 it threw between the copy and its success log: $ErrorActionPreference='Stop' killed
# the script, and the hidden launcher (wscript //B) discarded stderr. The only surviving trace was
# the scheduler's exit code 1 -- an empty day directory offsite, a 26 GB temp file left behind
# because the cleanup below never ran, and no way to know what the error had been.
$copyFailed = $false
try {
    if ($sourceFile) {
        # Post-reboot GoogleDriveFS race: on 2026-08-28 the 03:17 run hit
        # DirectoryNotFoundException on G:\ (Drive not remounted yet ~45 min after a 02:30
        # reboot) and died keeping the temp as the only copy. Bounded wait for each
        # destination root before attempting the copy.
        foreach ($d in $missing) {
            $waited = 0
            while (-not (Test-Path $d.Root) -and $waited -lt 600) {
                Start-Sleep -Seconds 30
                $waited += 30
                Write-Log "Waiting for $($d.Name) destination root (not yet mounted, ${waited}s): $($d.Root)" 'WARN'
            }
            if (-not (Test-Path $d.Root)) {
                Write-Log "Destination root STILL absent after ${waited}s wait: $($d.Root) — copy will likely fail" 'ERROR'
            }
        }
        $snapLeaf = Split-Path $sourceFile -Leaf
        foreach ($d in $missing) {
            $dayDir = "$($d.Root)/$today"

            # ---- OFFSITE = UPLOAD DIRECT Drive API (2026-11-18, direction user 17/11) ----
            # Le transit DriveFS (copie vers G:) a echoue SILENCIEUSEMENT le 17/11 : copie
            # locale complete, JAMAIS livree cote serveur, cache purge (classe 2026-09-03) ;
            # le sauvetage API est mort a 89 % sur une LECTURE G: ("ressources systeme
            # insuffisantes"). L'offsite ne transite plus par G: : gdrive_user_upload.ps1 en
            # processus pwsh enfant (HttpClient + ByteArrayContent = octets exacts ; enfant
            # car ses exit quitteraient le parent). Idempotent par taille (ALREADY_THERE),
            # reprise 308/Range intra-session, verification finale server-side. Repli legacy
            # DriveFS si token/pwsh absents OU echec apres retries : au pire le statu quo.
            $directDone = $false
            if ($d.Name -eq 'offsite') {
                $uploader = Join-Path $PSScriptRoot 'utilities\gdrive_user_upload.ps1'
                $oauthTok = Join-Path $PSScriptRoot '..\.gdrive_oauth.json'
                $pwshExe  = (Get-Command pwsh -ErrorAction SilentlyContinue).Source
                if (-not $pwshExe -and (Test-Path "$env:ProgramFiles\PowerShell\7\pwsh.exe")) { $pwshExe = "$env:ProgramFiles\PowerShell\7\pwsh.exe" }
                if ((Test-Path $uploader) -and (Test-Path $oauthTok) -and $pwshExe) {
                    if ($PSCmdlet.ShouldProcess("Drive API $dayDir/$snapLeaf", 'direct upload snapshot (offsite, no G: transit)')) {
                        $maxUpload = 2
                        for ($attempt = 1; $attempt -le $maxUpload; $attempt++) {
                            # Chaque tentative repart de l'offset 0 (l'URI de session resumable
                            # n'est pas persistee entre processus) : ~188 Go a ~9 MiB/s ~ 6 h,
                            # 2 tentatives bornees puis repli DriveFS.
                            Write-Log "offsite direct upload attempt $attempt/$maxUpload : $sourceFile -> Drive API ($($d.Root)/$today)"
                            $out = & $pwshExe -NoProfile -File $uploader -Upload $sourceFile -Day $today -Machine $MachineId -Collection $Collection 2>&1
                            $rcUp = $LASTEXITCODE
                            $lastProg = ''
                            foreach ($l in @($out)) { $t = "$l"; if ($t -match '^PROGRESS:') { $lastProg = $t } elseif ($t) { Write-Log "upload: $t" } }
                            if ($rcUp -eq 0) { Write-Log "OFFSITE UPLOAD DONE (direct Drive API, no G: transit): $snapLeaf"; $directDone = $true; break }
                            if ($lastProg) { Write-Log "upload died after: $lastProg" 'WARN' }
                            Write-Log "offsite direct upload rc=$rcUp (attempt $attempt/$maxUpload)" 'WARN'
                            if ($attempt -lt $maxUpload) { Start-Sleep -Seconds 60 }
                        }
                        if (-not $directDone) { Write-Log "offsite direct upload FAILED after $maxUpload attempt(s) — legacy DriveFS copy follows (status quo)" 'WARN' }
                    } else { Write-Log 'WhatIf: would direct-upload snapshot to offsite via Drive API' }
                } else {
                    Write-Log 'offsite direct upload unavailable (uploader/token/pwsh absent) — legacy DriveFS copy' 'WARN'
                }
            }
            if ($directDone) { continue }

            if ($PSCmdlet.ShouldProcess("$dayDir/$snapLeaf", "copy snapshot to $($d.Name)")) {
                # Bounded retry: the root pre-wait above only covers "root absent at start".
                # On 2026-09-03 G: was MOUNTED but DriveFS degraded deeper (small reads OK,
                # big write threw DirectoryNotFoundException) -- a state a pre-check cannot
                # see. Retry the copy itself; DriveFS settled within minutes on both observed
                # classes (2026-08-28 mount race, 2026-09-03 degraded mount).
                $maxAttempts = 3
                $copied = $false
                for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
                    try {
                        if (-not (Test-Path $dayDir)) { New-Item -ItemType Directory -Path $dayDir -Force | Out-Null }
                        Copy-Item -Path $sourceFile -Destination "$dayDir/$snapLeaf" -Force
                        $copied = $true
                        break
                    } catch {
                        Write-Log "copy to $($d.Name) attempt $attempt/$maxAttempts failed: $($_.Exception.GetType().Name): $($_.Exception.Message)" 'ERROR'
                        if ($attempt -lt $maxAttempts) {
                            # A partial destination locked by DriveFS would fail the next
                            # overwrite too -- clear it (best effort) before waiting.
                            Remove-Item -LiteralPath "$dayDir/$snapLeaf" -Force -ErrorAction SilentlyContinue
                            Write-Log "retrying copy to $($d.Name) in 300s (DriveFS may settle)..." 'WARN'
                            Start-Sleep -Seconds 300
                        }
                    }
                }
                if (-not $copied) {
                    $copyFailed = $true
                    Write-Log "FATAL: copy to $($d.Name) failed after $maxAttempts attempts ($dayDir/$snapLeaf)" 'ERROR'
                    throw
                }
                Write-Log "Copied to $($d.Name): $dayDir/$snapLeaf"
            }
        }
    }
} finally {
    # Keep the temp when the copy failed: the server-side snapshot is already deleted by then, so
    # this file is the only remaining copy of today's backup. Deleting it to reclaim disk would
    # destroy the very thing the run exists to produce. Say where it is instead.
    if ($tmp -and (Test-Path -LiteralPath $tmp)) {
        if ($copyFailed) {
            Write-Log "Temp KEPT (copy failed; this is the only remaining copy of today's snapshot): $tmp" 'WARN'
        } elseif ($tmpIsServerSide) {
            # NO-TRANSIT: $tmp IS the server-side artifact, so it is removed only now that every
            # destination has its copy — through the API (the engine's own way, same as the download
            # path does right after its download); a host-side leftover is then cleared.
            if ($WhatIfPreference) {
                Write-Log "WhatIf: would clean the server-side snapshot after the fan-out: $snapName"
            } else {
                try {
                    $null = Invoke-RestMethod -Uri "$QdrantUrl/collections/$Collection/snapshots/$snapName" -Headers $headers -Method Delete -TimeoutSec 120
                    Write-Log "Server-side snapshot cleaned: $snapName"
                } catch { Write-Log "WARN: server-side cleanup failed (non-fatal): $($_.Exception.Message)" 'WARN' }
                if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
            }
        } else {
            Remove-Item $tmp -Force -ErrorAction SilentlyContinue
        }
    }
}

# ========== RETENTION (per destination), with SIZE-GUARD ==========

# Day dirs REALLY deleted by this run, all destinations together: the batch cap is global (a
# rotation touches the offsite root), not per destination.
$batchDeleted = 0

foreach ($d in $destinations) {
    $root = $d.Root
    if (-not (Test-Path $root)) { Write-Log "No root yet for $($d.Name) ($root); retention skipped"; continue }

    # SIZE-GUARD: if the new snapshot is anomalously small vs the biggest existing, skip retention.
    if ($newSnapshotSize -gt 0) {
        $maxExisting = (Get-ChildItem -Path $root -Recurse -Filter '*.snapshot' -File -ErrorAction SilentlyContinue |
            Measure-Object -Property Length -Maximum).Maximum
        if ($maxExisting -and $newSnapshotSize -lt ($maxExisting * 0.5)) {
            Write-Log "SIZE-GUARD ($($d.Name)): new=$newSnapshotSize < 50% of max=$maxExisting. Skipping retention (keeping all)." 'ERROR'
            continue
        }
    }

    $dayDirs = Get-ChildItem -Path $root -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}$' }
    $keep = New-Object System.Collections.Generic.HashSet[string]
    # Copies that could not be confirmed: never deleted, and they do not consume a keep slot.
    # EVENING PASS ONLY (2026-12-28): the nightly pass fills no protected set and keeps its
    # historical rule — the DailyKeep newest dirs, the SA GATE on the newest kept copy older than
    # today, and when the helper or the key is absent it proceeds WITHOUT server-side confirmation
    # as before. (Second independent review of the corrected patch, same day: the guarantee must
    # not be advertised beyond the pass that builds it.)
    $protected = New-Object System.Collections.Generic.HashSet[string]
    # SA verifier paths are needed by the keep set (confirmation of every kept copy) and by the
    # SA GATE below — computed once here (2026-12-28).
    $saVerify = Join-Path $PSScriptRoot 'utilities\gdrive_sa_verify.ps1'
    $saKey = Join-Path $PSScriptRoot '..\.gdrive_sa.json'
    $saAvailable = ((Test-Path $saVerify) -and (Test-Path $saKey))
    if ($RetentionOnly) {
        # The evening pass keeps the NEWEST DELIVERED copy (the one the SA GATE verifies), not the
        # newest DIR: the next night's run creates the day's dir while its upload is still in
        # flight (measured 2026-12-24: dir created ~10:30 local, UPLOAD_DONE 22:52 local).
        [void]$keep.Add($refDate)
        # 2026-12-28: -DailyKeep is honoured here too — the DailyKeep - 1 newest CONFIRMED copies
        # older than the reference join the keep set (before: silently ignored). For the offsite
        # destination the confirmation is SERVER-SIDE (the upload is a direct Drive API call, the
        # G: tree is only a mirror): a local file whose delivery cannot be confirmed does not take
        # a slot and is protected from deletion. Evening pass only (see the $protected comment).
        # A plain scriptblock on purpose (no GetNewClosure): a module closure does not see the
        # functions of the script scope; invoked with & it resolves $root, $saVerify and the
        # function through the ordinary scope chain.
        $verifyBlock = $null
        if ($d.Name -eq 'offsite' -and $saAvailable) {
            $verifyBlock = { param($dirName) Get-RetentionCopyConfirmation -Root $root -DirName $dirName -SaVerifyPath $saVerify }
        }
        $unconfirmed = New-Object System.Collections.Generic.List[string]
        foreach ($olderKept in @(Get-EveningPassOlderKept -DayDirs @($dayDirs) -RefDate $refDate -DailyKeep $DailyKeep -Verify $verifyBlock -Unconfirmed $unconfirmed)) { [void]$keep.Add($olderKept) }
        foreach ($u in @($unconfirmed)) { [void]$protected.Add($u) }
        Write-Log "EVENING-PASS keep set (DailyKeep=$DailyKeep): $(@($keep | Sort-Object -Descending) -join ', ')"
        if ($unconfirmed.Count -gt 0) {
            Write-Log "EVENING-PASS NOT CONFIRMED (no keep slot, never deleted): $(@($unconfirmed) -join ', ')" 'WARN'
        }
    } else {
        foreach ($x in ($dayDirs | Sort-Object Name -Descending | Select-Object -First $DailyKeep)) { [void]$keep.Add($x.Name) }
    }
    if ($WeeklyKeep -gt 0) {
        $mondays = $dayDirs | Where-Object {
            try { ([DateTime]::ParseExact($_.Name, 'yyyy-MM-dd', $null)).DayOfWeek -eq [DayOfWeek]::Monday } catch { $false }
        } | Sort-Object Name -Descending | Select-Object -First $WeeklyKeep
        foreach ($m in $mondays) { [void]$keep.Add($m.Name) }
    }

    # SA GATE (offsite only, 2026-11-01): before rotating cloud copies out, confirm SERVER-SIDE
    # (Drive API as the service account) that the newest kept snapshot actually made it to the
    # cloud. The G: copy completes locally at once; DriveFS uploads in the background (hours for
    # ~60 GB). A silent upload failure (degraded-mount class, 2026-09-03) must not let retention
    # delete the older cloud copies — the only confirmed-good offsite ones. Fail-safe direction:
    # on ABSENT/divergent/unverifiable, skip offsite retention this run (extra copies kept).
    if ($d.Name -eq 'offsite') {
        if ($saAvailable) {
            # Target: evening pass (-RetentionOnly) verifies the REFERENCE copy — the newest
            # delivered one (age bounded by -RetentionRefMaxAgeHours), which since 2026-12-25 is
            # NOT necessarily the dir named today (the day's copy now lands after the last sweep
            # of the day). That is the Q29 "verify the new before deleting the old" for keep=1.
            # Nightly pass targets the newest kept dir STRICTLY OLDER than today:
            # today's local copy is not uploaded yet at 01:17Z (the upload takes hours).
            if ($RetentionOnly) {
                $newestKept = $refDate
            } else {
                $newestKept = $keep | Where-Object { $_ -lt $today } | Sort-Object -Descending | Select-Object -First 1
            }
            $newestFile = if ($newestKept) { Get-ChildItem -Path "$root/$newestKept" -Filter '*.snapshot' -File -ErrorAction SilentlyContinue | Select-Object -First 1 } else { $null }
            if (-not $newestKept) {
                # keep=1 nightly: nothing verifiable yet (today still uploading) but older
                # copies exist -> DEFER the whole offsite deletion to the evening pass (Q29).
                $pendingDel = @($dayDirs | Where-Object { -not $keep.Contains($_.Name) })
                if ($pendingDel.Count -gt 0) {
                    Write-Log "SA gate: keep=$DailyKeep, today's copy not verifiable yet, $($pendingDel.Count) predecessor(s) pending — offsite retention DEFERRED to the evening pass (-RetentionOnly, Q29)" 'WARN'
                    continue
                }
                Write-Log "SA gate: no kept dir older than today yet — retention proceeds (nothing prior to confirm)"
            } elseif (-not $newestFile) {
                Write-Log "SA GATE: kept dir $newestKept has no snapshot file (unexpected) — retention SKIPPED this run (fail-safe)" 'WARN'
                continue
            } else {
                try {
                    $out = & powershell.exe -NoProfile -File $saVerify -SnapshotName $newestFile.Name -ExpectedSizeBytes $newestFile.Length 2>&1
                    $rc = $LASTEXITCODE
                    foreach ($l in @($out)) { if ($l) { Write-Log "SA gate: $l" } }
                    if ($rc -ne 0) {
                        Write-Log "SA GATE ($($d.Name)): newest kept snapshot NOT confirmed server-side (rc=$rc) — retention SKIPPED this run (fail-safe: keeping extra copies)" 'WARN'
                        continue
                    }
                } catch {
                    Write-Log "SA GATE ($($d.Name)): verifier invocation failed: $($_.Exception.Message) — retention SKIPPED this run (fail-safe)" 'WARN'
                    continue
                }
            }
        } else {
            if ($RetentionOnly) {
                # The evening pass exists to verify the new copy BEFORE deleting the old ones: without
                # the verifier there is no pass. The key and the OAuth token are gitignored, so a fresh
                # checkout or a worktree has neither (measured 2026-12-25: a dry-run from a worktree
                # logged "proceeds WITHOUT server-side confirmation").
                Write-Log "SA GATE ($($d.Name)): helper or key absent — evening pass SKIPPED (fail-safe: nothing deleted)" 'WARN'
                continue
            }
            Write-Log "SA gate: helper or key absent — offsite retention proceeds WITHOUT server-side confirmation" 'WARN'
        }
    }

    # PERMANENT DELETE (offsite, Q8-b pivot 2026-11-17) : DriveFS Remove-Item envoie chaque
    # rotation en CORBEILLE (~30-190 Go/nuit -> forfait 5 To sature, RX162). Avec un token
    # OAuth user present (.gdrive_oauth.json, consenti via gdrive_oauth_consent.ps1), la
    # suppression se fait via l'API Drive EN TANT QUE USER : files.delete = DEFINITIF, sans
    # corbeille (SA-uploader mesure IMPOSSIBLE le 17/11 : 403 Storage Quota Exceeded, un SA
    # ne peut pas posseder de fichiers sur un My Drive consommateur). Sans token : legacy
    # corbeille + WARN (le user vide la corbeille a la main).
    $permDelete = $null
    if ($d.Name -eq 'offsite') {
        $userDelete = Join-Path $PSScriptRoot 'utilities\gdrive_user_delete.ps1'
        $oauthToken = Join-Path $PSScriptRoot '..\.gdrive_oauth.json'
        if ((Test-Path $userDelete) -and (Test-Path $oauthToken)) { $permDelete = $userDelete }
        else { Write-Log "PERM-DELETE: helper ou token OAuth absent - rotations offsite partiront EN CORBEILLE (legacy)" 'WARN' }
    }

    $deleted = 0
    $wouldDelete = 0
    $batchLeft = @()
    $deleteCandidates = @(Get-RetentionDeleteCandidates -DayDirs @($dayDirs) -Keep $keep -RefDate $refDate -EveningPass ([bool]$RetentionOnly) -Protected $protected)
    foreach ($x in $deleteCandidates) {
        if ((-not $keep.Contains($x.Name)) -and (-not $protected.Contains($x.Name))) {
            # 2026-12-29: batch cap — stop here and name what is left for the next run.
            if (Test-RetentionBatchLimit -MaxDeletes $RetentionMaxDeletes -Deleted $batchDeleted) {
                $batchLeft += $x.Name
                continue
            }
            # 2026-12-28: offsite — NO deletion at all for a day dir that holds no local .snapshot
            # file. The delete is by DATE and irreversible, and a dir still empty in the DriveFS
            # mirror can be the image of a day folder whose delivered files are not listed yet. A
            # residue is not a copy (it never takes a keep slot): it is left alone, not deleted.
            if (($d.Name -eq 'offsite') -and (@(Get-ChildItem -Path $x.FullName -Filter '*.snapshot' -File -ErrorAction SilentlyContinue).Count -eq 0)) {
                Write-Log "Retention ($($d.Name)) $($x.Name): no snapshot file here — no deletion, left alone (a day whose server state cannot be compared is never deleted)"
                continue
            }
            if ($PSCmdlet.ShouldProcess($x.FullName, 'Remove old snapshot dir')) {
                if ($permDelete) {
                    # Fail-safe STRICT (relect. coord. 17/11) : si l'API echoue (token expire/revogue,
                    # reseau), on ne supprime NI definitivement NI via DriveFS — rien ne part en
                    # corbeille, les copies supplementaires restent. Un retour silencieux a la
                    # corbeille serait RX162 revu ; le sweep releve "perm-delete rc=" dans le log
                    # du jour et escalade ([ASK]) tant que le token n'est pas repare.
                    $rcPerm = -1
                    try {
                        $out = & powershell.exe -NoProfile -File $permDelete -DeleteDay $x.Name -Machine $MachineId -Collection $Collection 2>&1
                        $rcPerm = $LASTEXITCODE
                        foreach ($l in @($out)) { if ($l) { Write-Log "perm-delete: $l" } }
                    } catch { Write-Log "WARN: perm-delete invocation echouee $($x.Name): $($_.Exception.Message)" 'WARN' }
                    if ($rcPerm -eq 0) {
                        $deleted++
                        $batchDeleted++
                        Write-Log "Retention ($($d.Name)) deleted PERMANENTLY: $($x.Name)"
                        # Cache eviction DriveFS uniquement apres succes server-side (le dossier est
                        # deja supprime cote Drive ; ceci ne peut pas le ressusciter en corbeille).
                        try { Remove-Item -Path $x.FullName -Recurse -Force -ErrorAction SilentlyContinue } catch {}
                    } else {
                        Write-Log "WARN: perm-delete rc=$rcPerm pour $($x.Name) - RIEN supprime (fail-safe : ni definitif ni corbeille ; ESCALADE si recursif, token a re-consentir ?)" 'WARN'
                    }
                } else {
                    try { Remove-Item -Path $x.FullName -Recurse -Force; $deleted++; $batchDeleted++; Write-Log "Retention ($($d.Name)) deleted: $($x.Name)" }
                    catch { Write-Log "WARN: delete failed $($x.Name): $($_.Exception.Message)" 'WARN' }
                }
            } else { $wouldDelete++; Write-Log "WhatIf ($($d.Name)): would delete $($x.Name)" }
        }
    }
    if ($batchLeft.Count -gt 0) {
        Write-Log "Retention ($($d.Name)) BATCH LIMIT (-RetentionMaxDeletes=$RetentionMaxDeletes): $batchDeleted deleted this run, $($batchLeft.Count) left for the next run: $($batchLeft -join ', ')" 'WARN'
    } elseif (($RetentionMaxDeletes -gt 0) -and ($wouldDelete -gt $RetentionMaxDeletes)) {
        Write-Log "WhatIf (batch): -RetentionMaxDeletes=$RetentionMaxDeletes — the first batch stops after $RetentionMaxDeletes deletion(s); the remaining $($wouldDelete - $RetentionMaxDeletes) candidate(s) are deleted by the next runs"
    }
    Write-Log "Retention ($($d.Name)) complete: kept=$($keep.Count) deleted=$deleted$(if ($permDelete) { ' (permanent)' })"
}

Write-Log 'Backup done'
exit 0

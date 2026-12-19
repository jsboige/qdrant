# verify_qdrant_mount.selftest.ps1 -- fail-closed (jsboige/Maintenance#380).
#
# Executes the REAL guard against fake wsl.exe / docker.exe, in the current process so no
# real process (wsl, docker, schtasks, eventcreate) is ever launched: the fake commands are
# PowerShell functions, and the state writes are recorded in memory instead of the real
# scheduled-task log directory.
#
# Method: read the guard file, strip the functions that do I/O (Log, TryRemediate, WriteState,
# NotifyEvent) and replace them by in-memory versions, then Invoke-Expression the remaining
# REAL code. exit() is converted into a terminating throw so a test case cannot kill the host.
# Scenarios are built by wrapping the fake wsl.exe/docker.exe, never by editing the guard.
#
# Tests A-F requested by Maintenance#380 + healthy baseline, UNMOUNTED, wrong label, empty label.
# Tests K1-K13 (roo-extensions#2450 point 1): pause while a WSL backup holds the marker file.
# The marker is a fixture under .tmp (never the real one); Get-Process / Get-CimInstance are
# faked like wsl.exe/docker.exe, except K1/K8 which read the REAL current process.
# Exit code = number of failures. Run under BOTH powershell.exe (5.1, production) and pwsh.
param(
    [string]$Guard = (Join-Path $PSScriptRoot '..\host\verify_qdrant_mount.ps1')
)
$ErrorActionPreference = 'Stop'
$guardPath = (Resolve-Path $Guard).Path
$text = [IO.File]::ReadAllText($guardPath) -replace "`r", ""
$fail = 0

# --- tokens/parse of the shipped file (both editions) ---
$tokens = $null; $errors = $null
[System.Management.Automation.Language.Parser]::ParseFile($guardPath, [ref]$tokens, [ref]$errors) | Out-Null
Write-Host "[parse] errors=$($errors.Count)"
if ($errors.Count -gt 0) { $errors | ForEach-Object { Write-Host "    $($_.Message)" }; exit 1 }

# --- scenario: blind wsl.exe, as PowerShell captures it ---
# wsl.exe writes its failure text as UTF-16 on stdout, so the captured string carries a NUL
# between every character and never contains the PROBE_RAN marker. Built the same way.
$blindRaw = -join ('Wsl/Service/0x8007274c Une tentative de connexion a echoue.'.ToCharArray() | ForEach-Object { [string]$_ + [char]0 })

$stateDir = Join-Path $PSScriptRoot '..\..\..\.tmp\verify-selftest'
New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
$stateFile = Join-Path $stateDir 'qdrant-mount-state.json'
$markerFile = Join-Path $stateDir 'wsl-backup-docker-down.marker'
$seenFile = Join-Path $stateDir 'backup-marker-ignored.seen'
$selfStart = (Microsoft.PowerShell.Management\Get-Process -Id $PID).StartTime

# The guard body, minus the functions replaced below, exits turned into throws.
# The removed functions are kept aside: the REAL TryRemediate is executed at the end (code range).
$body = $text
$removed = @{}
foreach ($fn in 'Log', 'TryRemediate', 'WriteState', 'NotifyEvent') {
    $m = [regex]::Match($body, "(?m)^function $fn \{")
    if (-not $m.Success) { Write-Host "function $fn not found"; exit 1 }
    $depth = 0; $end = -1
    for ($i = $m.Index + $m.Length - 1; $i -lt $body.Length; $i++) {
        if ($body[$i] -eq '{') { $depth++ } elseif ($body[$i] -eq '}') { $depth--; if ($depth -eq 0) { $end = $i; break } }
    }
    if ($end -lt 0) { Write-Host "function $fn unterminated"; exit 1 }
    $removed[$fn] = $body.Substring($m.Index, $end - $m.Index + 1)
    $body = $body.Remove($m.Index, $end - $m.Index + 1)
}
$body = $body -replace '(?m)^(\s*)exit (\d+)\s*$', '$1throw "EXIT:$2"'

function Log { param($msg, $lvl = 'INFO') $script:Logs += "[$lvl] $msg" }
function TryRemediate { param([int]$ExitCode, [string]$Status) $script:Triggers += "exit=$ExitCode status=$Status" }
function WriteState { param([int]$ExitCode, [string]$Status, [hashtable]$Data = @{}) $script:State = @{ code = $ExitCode; status = $Status; data = $Data } }
function NotifyEvent { param([int]$EventId, [string]$Type = 'ERROR', [string]$Message) $script:Events += "id=$EventId type=$Type" }

# Fake commands: exactly the same call shapes as the guard uses.
$script:Mode = ''
function wsl.exe {
    $script:WslCalls++
    switch ($script:Mode) {
        'blind' { $global:LASTEXITCODE = -1; $script:Blind }
        'unmounted' { $global:LASTEXITCODE = 0; @('PROBE_RAN', 'UNMOUNTED') }
        default {
            $global:LASTEXITCODE = 0
            $a = ($args -join ' ')
            if ($a -match 'findmnt') { @('PROBE_RAN', '/dev/sdd') }
            elseif ($a -match 'blkid') {
                @('PROBE_RAN')
                if ($script:Mode -eq 'empty-label') { } elseif ($script:Mode -eq 'wrong-label') { 'other-label' } else { 'qdrant-e' }
            }
            elseif ($a -match 'ALIAS_SRV') {
                # D3 : Check 5, l'alias /srv/qdrant-e dans PID-1. AliasDeaf = sonde sourde ; sinon
                # les valeurs du cas (ALIAS_MNT = controle /mnt/qdrant-e dans PID-1, ALIAS_SRV = alias).
                if ($script:AliasDeaf) { $global:LASTEXITCODE = -1; $script:Blind }
                else { @('PROBE_RAN', "ALIAS_MNT=$($script:AliasMnt)", "ALIAS_SRV=$($script:AliasSrv)") }
            } else { @('PROBE_RAN') }
        }
    }
}
function docker.exe {
    $script:DockerCalls++
    $a = ($args -join ' ')
    if ($a -match '^inspect') {
        switch ($script:Docker) {
            'absent' { $global:LASTEXITCODE = 1; 'Error: No such object: qdrant_production'; return }
            'stopped' { $global:LASTEXITCODE = 0; 'false'; return }
            'bad-engine' { $global:LASTEXITCODE = 1; 'Cannot connect to the Docker daemon'; return }
            default {
                # Two distinct questions (D2): '{{.State.Running}}' then '{{.State.Restarting}}'.
                # Running stays TRUE during a restart loop, so an answer that ignored the format
                # string would read every healthy container as "restarting".
                $global:LASTEXITCODE = 0
                if ($a -match 'State\.Restarting') { if ($script:Docker -eq 'restarting') { 'true' } else { 'false' } } else { 'true' }
                return
            }
        }
    }
    if ($a -match '^exec') {
        if ($script:Docker -eq 'bad-exec') { $global:LASTEXITCODE = 1; 'Error response from daemon: container is not running'; return }
        # Text of the real state file, 12/12 03:08:53 -> 08:56:05 (174 probes): the loop began between the two inspects.
        if ($script:Docker -eq 'restarting-text') { $global:LASTEXITCODE = 1; 'docker.exe : Error response from daemon: Container 476929e07ddb is restarting, wait until the container is running'; return }
        $global:LASTEXITCODE = 0
        if ($a -match 'wc -l') { $script:Coll } elseif ($a -match 'df ') { if ($script:Docker -eq 'drift-device') { '/dev/sde' } else { '/dev/sdd' } }
    }
}
# 'real' = the real cmdlet on the pid written in the marker; 'none' = no such process;
# otherwise the fake process object built for the case.
function Get-Process {
    [CmdletBinding()] param([int]$Id)
    if ($script:Proc -eq 'real') { return (Microsoft.PowerShell.Management\Get-Process -Id $Id -ErrorAction SilentlyContinue) }
    if ($script:Proc -eq 'none') { return }
    return $script:Proc
}
# One unrelated wsl.exe is always listed, so the --export filter is exercised.
function Get-CimInstance {
    [CmdletBinding()] param([string]$ClassName, [string]$Filter, [int]$OperationTimeoutSec)
    $script:CimCalls++
    [pscustomobject]@{ Name = 'wsl.exe'; CommandLine = 'wsl.exe -d Ubuntu -- echo hello' }
    if ($script:Orphan) { [pscustomobject]@{ Name = 'wsl.exe'; CommandLine = 'wsl.exe --export Ubuntu F:\Backups\WSL-staging\Ubuntu.tar' } }
}

$cases = @(
    @{ Id = 'A1'; mode = 'blind'; docker = 'bad-engine'; coll = ''; prev = 0; exit = 5; trig = 0; esc = 0; note = 'sonde aveugle + Docker injoignable' },
    @{ Id = 'A2'; mode = 'blind'; docker = 'bad-engine'; coll = ''; prev = 1; exit = 5; trig = 0; esc = 0; note = '2e passe' },
    @{ Id = 'A3'; mode = 'blind'; docker = 'bad-engine'; coll = ''; prev = 2; exit = 5; trig = 0; esc = 1; note = '3e passe : ESCALADE, pas DRIFT' },
    @{ Id = 'A4'; mode = 'blind'; docker = 'bad-engine'; coll = ''; prev = 9; exit = 5; trig = 0; esc = 0; note = '10e passe : toujours PROBE_ERROR, jamais de remediation' },
    @{ Id = 'B';  mode = 'blind'; docker = 'healthy'; coll = '118'; prev = 0; exit = 0; trig = 0; status = 'OK_DOCKER_PROOF'; note = 'aveugle mais docker exec rend 118 => pas de derive' },
    @{ Id = 'C';  mode = 'healthy'; docker = 'bad-engine'; coll = ''; prev = 0; exit = 5; trig = 0; note = 'docker inspect en erreur => PROBE_ERROR' },
    @{ Id = 'D';  mode = 'healthy'; docker = 'bad-exec'; coll = ''; prev = 0; exit = 5; trig = 0; note = 'healthy + docker exec en echec => PROBE_ERROR, jamais -1 collections' },
    @{ Id = 'E';  mode = 'healthy'; docker = 'healthy'; coll = '3'; prev = 0; exit = 3; trig = 1; note = 'derive reelle : compteur LU 3 (< 50) => remediation' },
    @{ Id = 'E3'; mode = 'healthy'; docker = 'drift-device'; coll = '118'; prev = 0; exit = 4; trig = 1; note = 'derive reelle : device du conteneur != device du montage => remediation' },
    @{ Id = 'E2'; mode = 'blind'; docker = 'healthy'; coll = '3'; prev = 2; exit = 3; trig = 1; esc = 1; note = 'aveugle + compteur LU 3 : preuve positive de derive (code 3), meme apres escalation' },
    @{ Id = 'F';  mode = 'healthy'; docker = 'absent'; coll = ''; prev = 0; exit = 9; trig = 1; note = 'conteneur supprime => code 9 inchange' },
    @{ Id = 'G';  mode = 'healthy'; docker = 'healthy'; coll = '118'; prev = 0; exit = 0; trig = 0; status = 'OK'; note = 'baseline saine' },
    @{ Id = 'H';  mode = 'unmounted'; docker = 'healthy'; coll = '118'; prev = 0; exit = 1; trig = 1; note = 'Linux repond UNMOUNTED => vraie derive' },
    @{ Id = 'I';  mode = 'wrong-label'; docker = 'healthy'; coll = '118'; prev = 0; exit = 2; trig = 1; note = 'label different => derive' },
    @{ Id = 'J';  mode = 'empty-label'; docker = 'healthy'; coll = '118'; prev = 0; exit = 0; trig = 0; status = 'OK_DOCKER_PROOF'; note = 'blkid sans reponse = ILLISIBLE ; la preuve Docker tranche : pas de derive' },
    @{ Id = 'J2'; mode = 'empty-label'; docker = 'bad-exec'; coll = ''; prev = 0; exit = 5; trig = 0; note = 'blkid sans reponse + Docker illisible => PROBE_ERROR, jamais DRIFT_WRONG_LABEL' },
    # --- #2450 point 1 : marqueur de sauvegarde WSL ---
    @{ Id = 'K1';  mode = 'unmounted'; docker = 'healthy'; coll = '118'; prev = 0; exit = 6; trig = 0; status = 'PAUSED_BACKUP'; marker = 'self'; age = 0; proc = 'real'; calls0 = $true; pause = 1; note = "l'incident : backup vivant (pid reel) + Linux dirait UNMOUNTED => pause, 0 sonde, 0 remediation" },
    @{ Id = 'K2';  mode = 'healthy'; docker = 'absent'; coll = ''; prev = 0; exit = 6; trig = 0; status = 'PAUSED_BACKUP'; marker = 'fake'; age = 1; proc = 'ps-before'; calls0 = $true; pause = 1; note = 'Docker quitte par le backup : pas de code 9, pas de compose up' },
    @{ Id = 'K3';  mode = 'unmounted'; docker = 'healthy'; coll = '118'; prev = 0; exit = 1; trig = 1; marker = 'fake'; age = 1; proc = 'none'; orphan = $false; ignored = 1; note = 'pid mort, aucun export : marqueur perime signale, remediation normale' },
    @{ Id = 'K4';  mode = 'unmounted'; docker = 'healthy'; coll = '118'; prev = 0; exit = 6; trig = 0; status = 'PAUSED_BACKUP'; marker = 'fake'; age = 1; proc = 'none'; orphan = $true; calls0 = $true; pause = 1; note = 'pid mort mais wsl.exe --export vivant => pause' },
    @{ Id = 'K5';  mode = 'unmounted'; docker = 'healthy'; coll = '118'; prev = 0; exit = 6; trig = 0; status = 'PAUSED_BACKUP'; marker = 'nopid'; age = 1; calls0 = $true; pause = 1; note = 'marqueur sans pid, frais => pause' },
    @{ Id = 'K6';  mode = 'healthy'; docker = 'healthy'; coll = '118'; prev = 0; exit = 0; trig = 0; status = 'OK'; marker = 'nopid'; age = 780; ignored = 1; note = 'marqueur sans pid de 13 h : plafond, sondes normales' },
    @{ Id = 'K7';  mode = 'healthy'; docker = 'healthy'; coll = '118'; prev = 0; exit = 0; trig = 0; status = 'OK'; marker = 'fake'; age = 1; proc = 'other-before'; orphan = $false; ignored = 1; note = 'pid vivant mais pas powershell/pwsh : pas le backup' },
    @{ Id = 'K8';  mode = 'unmounted'; docker = 'healthy'; coll = '118'; prev = 0; exit = 1; trig = 1; marker = 'self'; age = 'before-proc'; proc = 'real'; orphan = $false; ignored = 1; note = 'pid recycle (processus reel ne APRES le marqueur) : pas de pause' },
    @{ Id = 'K9';  mode = 'unmounted'; docker = 'healthy'; coll = '118'; prev = 0; exit = 1; trig = 1; marker = 'fake'; age = 780; proc = 'ps-before'; ignored = 1; note = 'pid vivant mais marqueur de 13 h : plafond, remediation normale' },
    @{ Id = 'K10'; mode = 'healthy'; docker = 'healthy'; coll = '118'; prev = 0; prevStatus = 'PAUSED_BACKUP'; exit = 0; trig = 0; status = 'OK'; reprise = 1; note = 'marqueur retire apres une pause : REPRISE journalisee une fois' },
    @{ Id = 'K11'; mode = 'unmounted'; docker = 'healthy'; coll = '118'; prev = 0; prevStatus = 'PAUSED_BACKUP'; exit = 6; trig = 0; status = 'PAUSED_BACKUP'; marker = 'fake'; age = 30; proc = 'ps-before'; calls0 = $true; pause = 0; note = 'pause deja en cours : aucune nouvelle ligne PAUSE (une ligne par transition)' },
    @{ Id = 'K12'; mode = 'healthy'; docker = 'healthy'; coll = '118'; prev = 2; exit = 6; trig = 0; status = 'PAUSED_BACKUP'; marker = 'fake'; age = 1; proc = 'ps-before'; calls0 = $true; pause = 1; streak = 2; note = 'la pause conserve la serie de sondes aveugles (2), sans l incrementer' },
    @{ Id = 'K13'; mode = 'unmounted'; docker = 'healthy'; coll = '118'; prev = 0; exit = 1; trig = 1; marker = 'fake'; age = 1; proc = 'none'; orphan = $false; seenPre = $true; ignored = 0; note = 'marqueur perime deja signale : pas de seconde ligne IGNORE' },
    # --- panne du 12/12/2026 (D2) : conteneur en boucle de redemarrage = preuve Docker positive, plus un etat inconnu ---
    @{ Id = 'R1'; mode = 'healthy'; docker = 'restarting'; coll = ''; prev = 0; exit = 9; trig = 1; esc = 0; status = 'CONTAINER_RESTARTING'; streak = 1; ev = @('id=906 type=WARNING'); note = 'State.Restarting=true => code 9 + remediation des la 1re sonde (12/12 : 174 PROBE_ERROR, 0 remediation)' },
    @{ Id = 'R2'; mode = 'healthy'; docker = 'restarting'; coll = ''; prev = 1; exit = 9; trig = 1; esc = 0; status = 'CONTAINER_RESTARTING'; streak = 2; ev = @('id=906 type=WARNING'); note = '2e sonde consecutive en boucle : serie 2, pas d ESCALADE' },
    @{ Id = 'R3'; mode = 'healthy'; docker = 'restarting'; coll = ''; prev = 2; exit = 9; trig = 1; esc = 1; status = 'CONTAINER_RESTARTING'; streak = 3; ev = @('id=906 type=ERROR'); note = '3e sonde consecutive : ESCALADE (la remediation n a pas suffi), evenement 906 ERROR' },
    @{ Id = 'R4'; mode = 'healthy'; docker = 'restarting'; coll = ''; prev = 9; exit = 9; trig = 1; esc = 0; status = 'CONTAINER_RESTARTING'; streak = 10; ev = @('id=906 type=WARNING'); note = '10e sonde : toujours remediation, ESCALADE une seule fois (au rang exact)' },
    @{ Id = 'R5'; mode = 'blind'; docker = 'restarting'; coll = ''; prev = 2; exit = 9; trig = 1; esc = 1; status = 'CONTAINER_RESTARTING'; streak = 3; ev = @('id=905 type=WARNING'); note = 'sonde wsl sourde + boucle : la preuve Docker tranche (code 9), l ESCALADE nomme la sonde "mount"' },
    @{ Id = 'R6'; mode = 'healthy'; docker = 'restarting-text'; coll = ''; prev = 0; exit = 9; trig = 1; esc = 0; status = 'CONTAINER_RESTARTING'; streak = 1; ev = @('id=906 type=WARNING'); note = 'repli : docker exec rend "is restarting" (texte mesure le 12/12) => code 9' },
    @{ Id = 'R7'; mode = 'blind'; docker = 'restarting'; coll = ''; prev = 0; exit = 9; trig = 1; esc = 0; status = 'CONTAINER_RESTARTING'; streak = 1; ev = @(); note = 'sonde wsl sourde + boucle au 1er rang : remediation quand meme (pas d attente de serie)' },
    # --- panne du 12/12/2026 (D3) : alias /srv/qdrant-e dans PID-1 (Check 5) ---
    @{ Id = 'L1'; mode = 'healthy'; docker = 'healthy'; coll = '118'; prev = 0; asrv = 'MISSING'; exit = 7; trig = 1; esc = 0; status = 'ALIAS_PID1_ABSENT'; streak = 1; ev = @('id=907 type=WARNING'); note = 'signature mesuree du 12/12 (ALIAS_MNT=285, ALIAS_SRV=MISSING) => code 7 + remediation des la 1re sonde' },
    @{ Id = 'L2'; mode = 'healthy'; docker = 'healthy'; coll = '118'; prev = 2; asrv = '0'; exit = 7; trig = 1; esc = 1; status = 'ALIAS_PID1_ABSENT'; streak = 3; ev = @('id=907 type=ERROR'); note = '3e sonde consecutive : ESCALADE, evenement 907 ERROR' },
    @{ Id = 'L3'; mode = 'healthy'; docker = 'healthy'; coll = '118'; prev = 0; adeaf = $true; exit = 0; trig = 0; status = 'OK_DOCKER_PROOF'; streak = 1; ev = @(); note = 'sonde alias SOURDE : non mesure, la preuve Docker (118) tranche => aucun geste' },
    @{ Id = 'L4'; mode = 'healthy'; docker = 'healthy'; coll = '118'; prev = 0; amnt = ''; asrv = ''; exit = 0; trig = 0; status = 'OK_DOCKER_PROOF'; streak = 1; ev = @(); note = 'reponse Linux sans lignes ALIAS_* : non mesure => aucun geste' },
    @{ Id = 'L5'; mode = 'healthy'; docker = 'healthy'; coll = '118'; prev = 0; asrv = '7'; exit = 7; trig = 1; esc = 0; status = 'ALIAS_PID1_ABSENT'; streak = 1; ev = @('id=907 type=WARNING'); note = 'ALIAS_SRV=7 (sentinel lu != 285) : preuve negative, code 7' },
    @{ Id = 'L6'; mode = 'healthy'; docker = 'healthy'; coll = '118'; prev = 0; amnt = 'MISSING'; asrv = '285'; exit = 0; trig = 0; status = 'OK_DOCKER_PROOF'; streak = 1; ev = @(); note = 'controle ALIAS_MNT=MISSING : mesure douteuse => non mesure, aucun geste' }
)

foreach ($c in $cases) {
    $script:Mode = $c.mode; $script:Docker = $c.docker; $script:Coll = $c.coll
    # D3 : Check 5 (alias PID-1) -- valeurs par defaut saines, surchargees par le cas ('' = ligne vide).
    $script:AliasMnt = '285'; $script:AliasSrv = '285'; $script:AliasDeaf = [bool]$c.adeaf
    if ($null -ne $c.amnt) { $script:AliasMnt = [string]$c.amnt }
    if ($null -ne $c.asrv) { $script:AliasSrv = [string]$c.asrv }
    $script:Blind = $blindRaw
    $script:Logs = @(); $script:Triggers = @(); $script:Events = @(); $script:State = $null
    $script:WslCalls = 0; $script:DockerCalls = 0; $script:CimCalls = 0
    $script:Orphan = [bool]$c.orphan; $script:Proc = 'none'
    $rc = 0; $thrown = ''
    # The streak of consecutive blind probes is carried by the state file, as in the real task.
    if (Test-Path $stateFile) { Remove-Item $stateFile -Force }
    if ($c.prev -gt 0 -or $c.prevStatus) {
        $pStatus = 'PROBE_ERROR'; if ($c.prevStatus) { $pStatus = $c.prevStatus }
        $pDetails = @{}; if ($c.prev -gt 0) { $pDetails = @{ probe_error_streak = $c.prev } }
        [IO.File]::WriteAllText($stateFile, (@{ timestamp = '2026-11-24T00:00:00'; exit_code = 5; status = $pStatus; details = $pDetails } | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
    }
    # Backup marker fixture (same line format as backup_ubuntu_distro.ps1).
    if (Test-Path $markerFile) { Remove-Item $markerFile -Force }
    if (Test-Path $seenFile) { Remove-Item $seenFile -Force }
    if ($c.marker) {
        $lines = @('backup=2026-12-01T02:00:00Z', 'host=selftest', 'task=Backup-Ubuntu-WSL', 'distro=Ubuntu')
        if ($c.marker -eq 'self') { $lines += "pid=$PID" } elseif ($c.marker -eq 'fake') { $lines += 'pid=424242' }
        [IO.File]::WriteAllText($markerFile, (($lines -join "`r`n") + "`r`n"), [Text.UTF8Encoding]::new($false))
        # proc='real' points at THIS test process: its marker must be written after it was born
        # (age 0), as the backup writes it, otherwise the guard rightly reads a recycled pid (K8).
        if ($c.age -eq 'before-proc') { $mtime = $selfStart.AddMinutes(-5) } else { $mtime = (Get-Date).AddMinutes(-[double]$c.age) }
        (Get-Item -LiteralPath $markerFile).LastWriteTime = $mtime
        switch ($c.proc) {
            'real' { $script:Proc = 'real' }
            'ps-before' { $script:Proc = [pscustomobject]@{ Id = 424242; ProcessName = 'powershell'; StartTime = $mtime.AddMinutes(-1) } }
            'other-before' { $script:Proc = [pscustomobject]@{ Id = 424242; ProcessName = 'notepad'; StartTime = $mtime.AddMinutes(-1) } }
            default { $script:Proc = 'none' }
        }
        if ($c.seenPre) { [IO.File]::WriteAllText($seenFile, [string](Get-Item -LiteralPath $markerFile).LastWriteTimeUtc.Ticks) }
    }
    $argMap = @{
        Distro = 'Ubuntu'; MountPoint = '/mnt/qdrant-e'; ExpectedLabel = 'qdrant-e'
        MinCollections = 50; Container = 'qdrant_production'; Remediate = $true
        CooldownMinutes = 15; SelfTimeoutSeconds = 0; ProbeErrorEscalateAfter = 3
        LogDir = $stateDir; BackupMarkerPath = $markerFile; BackupMarkerMaxHours = 12
    }
    $sb = [ScriptBlock]::Create($body)
    try {
        & $sb @argMap | Out-Null
    } catch {
        $thrown = $_.Exception.Message
        if ($thrown -match '^EXIT:(\d+)$') { $rc = [int]$matches[1] } else { $rc = -99; Write-Host "      ERREUR: $thrown" }
    }
    $esc = @($script:Logs | Where-Object { $_ -match 'ESCALADE' }).Count
    $escExp = 0; if ($null -ne $c.esc) { $escExp = [int]$c.esc }
    $ok = ($rc -eq $c.exit) -and ($script:Triggers.Count -eq $c.trig) -and ($esc -eq $escExp)
    if ($c.status) { $ok = $ok -and ($script:State -and $script:State.status -eq $c.status) }
    if (($script:Logs -join ' ') -match 'DRIFT.*(tentative de connexion|Wsl/Service)') { $ok = $false }
    # the streak must grow by exactly one per blind pass
    if ($c.mode -eq 'blind' -and $script:State -and $script:State.data['probe_error_streak'] -ne ($c.prev + 1)) { $ok = $false }
    # the wsl.exe text may be kept as a diagnostic (details.raw) but never used as a state value
    foreach ($k in 'label', 'device', 'container_device', 'ubuntu_device', 'collections_seen') {
        if ($script:State -and "$($script:State.data[$k])" -match '(tentative de connexion|Wsl/Service)') { $ok = $false }
    }
    # #2450 : transitions journalisees (0 par defaut : sans marqueur, aucune ligne de pause).
    $nPause = @($script:Logs | Where-Object { $_ -match 'PAUSE : sauvegarde' }).Count
    $nReprise = @($script:Logs | Where-Object { $_ -match 'REPRISE : fin de la pause' }).Count
    $nIgnored = @($script:Logs | Where-Object { $_ -match 'Marqueur de sauvegarde IGNORE' }).Count
    $expPause = 0; if ($null -ne $c.pause) { $expPause = [int]$c.pause }
    $expReprise = 0; if ($null -ne $c.reprise) { $expReprise = [int]$c.reprise }
    $expIgnored = 0; if ($null -ne $c.ignored) { $expIgnored = [int]$c.ignored }
    $ok = $ok -and ($nPause -eq $expPause) -and ($nReprise -eq $expReprise) -and ($nIgnored -eq $expIgnored)
    # A pause must not touch wsl.exe (it would restart the VM) nor docker.
    if ($c.calls0 -and ($script:WslCalls -ne 0 -or $script:DockerCalls -ne 0)) { $ok = $false }
    # Anti-vacuity: a case that resumes the probes must really have called wsl.exe.
    if (-not $c.calls0 -and $rc -ne 6 -and $script:WslCalls -eq 0) { $ok = $false }
    if ($null -ne $c.streak -and -not ($script:State -and $script:State.data['probe_error_streak'] -eq $c.streak)) { $ok = $false }
    # D2 : the Windows events of a case, in order (an escalation is an ERROR event, a plain notice a WARNING).
    if ($null -ne $c.ev -and ((@($script:Events) -join ';') -ne (@($c.ev) -join ';'))) { $ok = $false }
    $shownStatus = ''; if ($script:State) { $shownStatus = $script:State.status }
    Write-Host ("[{0,-3}] exit={1,3} status={2} triggers={3} escalade={4} wsl={5} docker={6} pause={7} reprise={8} ignore={9} -> {10} ({11})" -f $c.Id, $rc, $shownStatus, $script:Triggers.Count, $esc, $script:WslCalls, $script:DockerCalls, $nPause, $nReprise, $nIgnored, $(if ($ok) { 'PASS' } else { 'FAIL' }), $c.note)
    if (-not $ok) { $fail++; $script:Logs | Select-Object -Last 8 | ForEach-Object { Write-Host "      $_" } }
    else { $script:Logs | Where-Object { $_ -match 'PROBE_ERROR|OK:|DRIFT|container|CONTAINER_RESTARTING|ALIAS_PID1_ABSENT|Docker prouve|PAUSE|REPRISE|IGNORE' } | ForEach-Object { Write-Host "      $_" } }
}
# --- REAL TryRemediate (D3) : eligible codes (1-4, 7, 9) + cooldown, from the text captured above ---
# schtasks.exe is a fake, Log a recorder, and the cooldown/log files live in the selftest state dir.
& {
    $Remediate = $true
    $RemediationTask = 'Mount-Qdrant-VHDX'
    $CooldownMinutes = 15
    $cooldownFile = Join-Path $stateDir 'remediation-cooldown.json'
    $remediationLog = Join-Path $stateDir 'verify-remediation.log'
    $script:RLogs = @(); $script:SchTasks = 0
    function Log { param($msg, $lvl = 'INFO') $script:RLogs += "[$lvl] $msg" }
    function schtasks.exe { $script:SchTasks++; $global:LASTEXITCODE = 0; 'SUCCESS: Attempted to run the scheduled task "Mount-Qdrant-VHDX".' }
    . ([ScriptBlock]::Create($removed['TryRemediate']))
    $tcases = @(
        @{ Code = 1; Exp = 1 }, @{ Code = 2; Exp = 1 }, @{ Code = 3; Exp = 1 }, @{ Code = 4; Exp = 1 },
        @{ Code = 7; Exp = 1 }, @{ Code = 9; Exp = 1 },
        @{ Code = 0; Exp = 0 }, @{ Code = 5; Exp = 0 }, @{ Code = 6; Exp = 0 }, @{ Code = 8; Exp = 0 }, @{ Code = 10; Exp = 0 }, @{ Code = 11; Exp = 0 }
    )
    foreach ($t in $tcases) {
        if (Test-Path $cooldownFile) { Remove-Item $cooldownFile -Force }
        $script:SchTasks = 0; $script:RLogs = @()
        TryRemediate -ExitCode $t.Code -Status 'SELFTEST'
        $ok = ($script:SchTasks -eq $t.Exp)
        if ($t.Exp -eq 1 -and -not (($script:RLogs -join ' ') -match 'REMEDIATE: declenche')) { $ok = $false }
        if ($t.Exp -eq 0 -and -not (($script:RLogs -join ' ') -match 'hors range remediate')) { $ok = $false }
        Write-Host ("[9] TryRemediate reel code={0,-2} schtasks={1} -> {2} ({3})" -f $t.Code, $script:SchTasks, $(if ($ok) { 'PASS' } else { 'FAIL' }), $(if ($t.Exp -eq 1) { 'eligible' } else { 'hors range' }))
        if (-not $ok) { $script:fail++; $script:RLogs | ForEach-Object { Write-Host "      $_" } }
    }
    # cooldown : a second eligible call inside the window must NOT re-trigger
    if (Test-Path $cooldownFile) { Remove-Item $cooldownFile -Force }
    $script:SchTasks = 0; $script:RLogs = @()
    TryRemediate -ExitCode 7 -Status 'ALIAS_PID1_ABSENT'
    $first = $script:SchTasks
    $script:SchTasks = 0; $script:RLogs = @()
    TryRemediate -ExitCode 7 -Status 'ALIAS_PID1_ABSENT'
    $ok = ($first -eq 1) -and ($script:SchTasks -eq 0) -and (($script:RLogs -join ' ') -match 'Cooldown actif')
    Write-Host ("[9] cooldown : 1er appel schtasks={0}, 2e appel schtasks={1} -> {2}" -f $first, $script:SchTasks, $(if ($ok) { 'PASS' } else { 'FAIL' }))
    if (-not $ok) { $script:fail++ }
    foreach ($f in $cooldownFile, $remediationLog) { if (Test-Path $f) { Remove-Item $f -Force } }
}
if (Test-Path $markerFile) { Remove-Item $markerFile -Force }
if (Test-Path $seenFile) { Remove-Item $seenFile -Force }
Write-Host "RESULTAT ($($PSVersionTable.PSVersion)) : $(if ($fail -eq 0) { 'TOUT PASS' } else { "$fail ECHEC(S)" }) sur $($cases.Count) cas"
exit $fail

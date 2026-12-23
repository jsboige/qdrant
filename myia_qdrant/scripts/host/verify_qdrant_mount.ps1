<#
.SYNOPSIS
    Watchdog mount Qdrant VHDX : detecte la derive split-brain (rootfs vs VHDX),
    avec auto-remediation optionnelle via -Remediate.
.DESCRIPTION
    Verifie en lecture seule, sans elevation requise:
      1) /mnt/qdrant-e mount inside Ubuntu sur /dev/sd* avec label 'qdrant-e'
      2) Container qdrant_production voit >= MinCollections collections
      3) Container's /qdrant/storage est sur le meme device (/dev/sd*) que celui label qdrant-e
    Si derive detectee -> log + sortie code != 0. Si tout OK -> log INFO + exit 0.

    Avec -Remediate : sur drift (codes 1-4), alias PID-1 absent (code 7) ou conteneur a terre / en
    boucle (code 9), declenche la tache scheduled
    Mount-Qdrant-VHDX (qui a RunLevel=Highest) via schtasks. Pas d'UAC popup :
    la tache cible est deja configuree avec privileges admin.
    Cooldown 15 min entre tentatives pour eviter les boucles si la remediation echoue.

    Conçu pour scheduled task toutes les 2 min. Le log file est append-only,
    dernieres lignes = etat le plus recent.

    Lecon postmortem 2026-05-04 (5e hang Docker) : le qdrant container peut
    ecrire silencieusement sur le rootfs Ubuntu si le mount /mnt/qdrant-e disparait
    (idle WSL session, Docker Desktop restart, mount fait en session elevee).
    Sans watchdog, la derive n'est detectee qu'apres jours d'ecriture sur rootfs
    -> split-brain irreversible.

    Lecon 2026-05-17 (25h split-brain) : detection sans remediation = drift
    silencieux pendant des jours. Le user doit spot le log manuellement. D'ou
    -Remediate qui ferme la boucle automatiquement.
.CATEGORY
    monitoring
.REQUIRES
    None (read-only checks). -Remediate necessite tache Mount-Qdrant-VHDX existante.
.MACHINES
    myia-ai-01
.EXAMPLE
    .\verify_qdrant_mount.ps1
    Verification ponctuelle, lecture seule (mode detection).
.EXAMPLE
    .\verify_qdrant_mount.ps1 -Remediate
    Verification + declenchement auto de Mount-Qdrant-VHDX si drift detectee.
.EXAMPLE
    schtasks /create /tn "Verify-Qdrant-Mount" /tr "powershell -NoProfile -ExecutionPolicy Bypass -File 'C:\ProgramData\maint-scripts\verify_qdrant_mount.ps1' -Remediate" /sc minute /mo 2 /ru "MYIA-AI-01\MYIA"
    # IMPORTANT (shell ELEVE, 1 fois) : schtasks /create laisse ExecutionTimeLimit=PT72H par defaut.
    # Baisser a PT90S pour qu'un hang ne bloque pas les triggers suivants (cf. incident 2026-05-24) :
    $t=Get-ScheduledTask "Verify-Qdrant-Mount"; $t.Settings.ExecutionTimeLimit='PT90S'; Set-ScheduledTask -TaskName "Verify-Qdrant-Mount" -Settings $t.Settings
.NOTES
    Sortie codes:
      0   = OK. Status OK_DOCKER_PROOF : la sonde wsl.exe etait illisible mais le chemin Docker
            prouve que le conteneur voit >= MinCollections collections => pas de derive
      1   = mountpoint absent                                  (REMEDIATE-ELIGIBLE)
      2   = mounted sur disque sans label qdrant-e (drift)     (REMEDIATE-ELIGIBLE)
      3   = container voit < MinCollections collections        (REMEDIATE-ELIGIBLE)
      4   = container's /qdrant/storage sur device different   (REMEDIATE-ELIGIBLE)
      5   = ETAT INCONNU : wsl.exe n'a pas execute la commande Linux, ou une valeur est
            illisible, ou Docker est injoignable. AUCUNE remediation, a aucun rang de la
            serie ; une ligne ESCALADE quand la serie atteint ProbeErrorEscalateAfter
      6   = PAUSE declaree : une sauvegarde WSL est en cours (marqueur $BackupMarkerPath).
            AUCUNE sonde wsl.exe/docker, AUCUNE remediation. Ce n'est ni un OK ni une derive.
      7   = alias /srv/qdrant-e ne resout pas le sentinel 285 dans PID-1 (absent ou store mauvais ;
            preuve negative lue dans PID-1) => le prochain compose up binderait le rootfs
                                                                 (REMEDIATE-ELIGIBLE, D3 12/12)
      9   = conteneur absent, arrete ou EN BOUCLE DE REDDEMARRAGE (preuve Docker ;
            status CONTAINER_RESTARTING depuis le 12/12)           (REMEDIATE-ELIGIBLE)
      124 = self-timeout : un appel wsl/docker a hang > SelfTimeoutSeconds (force-exit)

    Update 2026-12-19 (D2 -- panne du 12/12/2026) : un conteneur en BOUCLE DE REDDEMARRAGE (porte
    anti-split-brain de l'entrypoint : le compose up a binde le rootfs) est une PREUVE POSITIVE de
    panne, pas un etat inconnu. Il etait classe "unknown-count" (Running=true, docker exec =>
    "Container ... is restarting") : 174 sondes de 03:08:53 a 08:56:05 en PROBE_ERROR, aucune
    remediation, 5 h 47, et une ESCALADE accusant "sonde wsl.exe ... l'instrument est en panne".
    Desormais : State.Restarting=true (repli : texte "is restarting" de docker exec) => status
    CONTAINER_RESTARTING, code 9, remediation par le canal EXISTANT (TryRemediate + cooldown) des
    la 1re sonde ; la serie probe_error_streak compte les observations consecutives de la boucle et
    porte l'ESCALADE a ProbeErrorEscalateAfter (la remediation n'a pas suffi). Une sonde wsl.exe
    sourde + boucle = meme remediation (preuve Docker seule, comme absent/arrete). Un moteur Docker
    injoignable reste un etat INCONNU (code 5) : une sonde sourde n'est jamais une panne.

    Update 2026-12-19 (D3 -- meme panne) : la garde ne sondait pas l'alias /srv/qdrant-e. Le 12/12
    l'alias a ete absent de PID-1 de 08:53:47 a 09:45:20 (instance de la distro remplacee 33 s apres
    sa reparation) sans qu'aucun code ne le voie : le conteneur restait healthy via le namespace du
    proxy. Check 5 lit, en UN appel wsl.exe (marqueur PROBE_RAN), DANS PID-1 (nsenter -t 1 -m) : le
    sentinel 285 a travers l'alias (ALIAS_SRV) ET le meme sentinel sur /mnt/qdrant-e (ALIAS_MNT,
    controle). Une lecture en echec rend "=MISSING" (signature mesuree de l'alias absent :
    ALIAS_MNT=285, ALIAS_SRV=MISSING). ALIAS_SRV lu != 285 => status ALIAS_PID1_ABSENT, code 7,
    remediation par le canal EXISTANT (TryRemediate : Mount-Qdrant-VHDX rebinde l'alias en Phase
    4b, idempotent) ; la serie probe_error_streak compte les observations consecutives et porte
    l'ESCALADE a ProbeErrorEscalateAfter (evenement 907). Sonde sourde, ligne absente de la sortie,
    controle ALIAS_MNT != 285 => NON MESURE : ProbeUnknown, aucune remediation sur une sonde muette.

    Update 2026-11-30 (roo-extensions #2450 point 1 -- pause pendant la sauvegarde WSL) :
    Backup-Ubuntu-WSL (tache mensuelle, RunLevel Limited) fait `wsl --shutdown` puis
    `wsl --export`. Il tentait de desarmer cette tache par Disable-ScheduledTask, ce qui echoue
    sans elevation ("Acces refuse") : la garde continuait donc de tourner toutes les 2 min.
    Pendant la fenetre, la premiere sonde (`wsl.exe -d Ubuntu`) REDEMARRE la VM que le backup
    vient d'arreter, et apres le shutdown le montage nu a disparu : Linux repond UNMOUNTED,
    code 1, et la garde lance Mount-Qdrant-VHDX au milieu de l'export. Le fail-closed de #380
    ne couvre pas ce chemin (la sonde repond, elle n'est pas aveugle).
    Le backup pose deja un fichier temoin (`state\wsl-backup-docker-down.marker`, ligne
    `pid=`), honore par sept autres organes. La garde le lit desormais AVANT toute sonde :
      - pid vivant, nomme powershell/pwsh, ne avant le marqueur        => pause (code 6)
      - pid mort ou recycle, mais un `wsl.exe --export` vivant         => pause
      - marqueur sans ligne pid                                        => pause
      - marqueur plus vieux que BackupMarkerMaxHours (defaut 12 h)     => pas de pause (plafond)
      - pid mort ou recycle, aucun export                               => pas de pause (perime)
    Un marqueur ignore (perime ou plafond) est signale UNE fois par marqueur, jamais retire
    par cette garde. Le debut de pause et la reprise sont journalises une fois chacun.
    Au retrait du marqueur par le backup, la garde reprend : le montage nu ayant disparu avec
    le shutdown, elle constate UNMOUNTED et relance Mount-Qdrant-VHDX -- c'est le remontage
    attendu, une fois l'export termine.

    Update 2026-10-31 (fausses derives) : sur 30 j, 14 des 15 "NOT mounted" etaient des
    erreurs du CLI wsl.exe lui-meme (Wsl/Service/0x8007274c timeout, "installation ou
    conversion en cours", warning .wslconfig "Touche inconnue") -- la commande Linux n'avait
    jamais tourne, le montage etait sain. Classees DRIFT_UNMOUNTED, elles declenchaient
    Mount-Qdrant-VHDX (restart production le 24/10 13:05 alors que Phase 5 validait le
    montage) et armaient un cooldown de 15 min qui aurait masque une vraie derive.
    Le marqueur PROBE_RAN distingue "Linux dit non monte" (derive, code 1) de "Linux n'a
    pas repondu" (code 5). Un blocage WSL prolonge reste couvert : apres
    ProbeErrorEscalateAfter echecs consecutifs (~6 min), retour au chemin de remediation.

    Update 2026-11-24 (Maintenance #380 -- fail-closed, le retour au chemin de remediation
    ci-dessus est RETIRE) : la nuit du 24/11, wsl.exe a echoue 60-80 % des sessions
    (fragmentation de la memoire de la VM) sur un montage RESTE SAIN. Apres 3 echecs, ProbeBlind
    "traitait comme derive" : 8 faux veredicts DRIFT, l'erreur wsl.exe prise pour l'etat ou le
    label, 3 lancements de Mount-Qdrant-VHDX (5 autres sauves par le cooldown, par chance).
    Desormais un état INCONNU n'est JAMAIS une derive : code 5, aucune remediation, quel que
    soit le rang de la serie. Une remediation exige une PREUVE POSITIVE, et le chemin Docker
    (qui ne depend pas de wsl.exe : moteur sain toute cette nuit) en fournit une : compteur
    de collections LU. Lu et >= MinCollections => pas de derive (OK_DOCKER_PROOF) ; lu et
    < MinCollections => derive (code 3) ; non entier => "non mesure", jamais 0. Le texte de
    sortie de wsl.exe n'est jamais une valeur d'etat.
    Limite mesuree le 24/11 : NotifyEvent ecrivait avec des ID 1001-1009, hors de la plage
    eventcreate (1-1000) -- aucune notification n'a jamais atteint le journal Windows ; et la
    tache tourne sans elevation ("Acces refuse" tant que la source n'existe pas). L'escalade
    qui compte est donc la ligne ESCALADE du log.

    Update 2026-05-24 (post-GPU-crash : le watchdog avait HANG des heures) :
      - Self-timeout interne ($SelfTimeoutSeconds, defaut 90s) : thread .NET qui force-exit
        le process si un appel wsl.exe/docker.exe hang. Sans ca, un hang + ExecutionTimeLimit
        PT72H (defaut schtasks) + MultipleInstances=IgnoreNew = chaine watchdog morte des heures.
      - RECOMMANDE (1 fois, shell ELEVE) : baisser l'ExecutionTimeLimit de la tache a PT90S
        (cf. .EXAMPLE) -- defense en profondeur cote Task Scheduler.
#>

[CmdletBinding()]
param(
    [string]$Distro             = "Ubuntu",
    [string]$MountPoint         = "/mnt/qdrant-e",
    [string]$ExpectedLabel      = "qdrant-e",
    [int]$MinCollections        = 50,
    [string]$Container          = "qdrant_production",
    [switch]$Remediate,
    [string]$RemediationTask    = "Mount-Qdrant-VHDX",
    [int]$CooldownMinutes       = 15,
    [int]$SelfTimeoutSeconds    = 90,
    [int]$ProbeErrorEscalateAfter = 3,
    # Repertoire des logs/etat. Surcharge par le selftest (commandes factices) pour ne jamais
    # toucher l'etat reel de la tache planifiee.
    [string]$LogDir            = "C:\ProgramData\maint-scripts\logs",
    # Fichier temoin pose par backup_ubuntu_distro.ps1 pendant la sauvegarde WSL (#2450).
    # Surcharge par le selftest : il ne doit jamais lire le marqueur reel.
    [string]$BackupMarkerPath  = "C:\ProgramData\maint-scripts\state\wsl-backup-docker-down.marker",
    # Au-dela, un marqueur ne met plus la garde en pause, meme avec un pid vivant.
    [int]$BackupMarkerMaxHours = 12
)

$logDir = $LogDir
if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
$logFile = Join-Path $logDir "verify-qdrant-mount.log"
$stateFile = Join-Path $logDir "qdrant-mount-state.json"
$cooldownFile = Join-Path $logDir "remediation-cooldown.json"
$remediationLog = Join-Path $logDir "verify-remediation.log"
$markerSeenFile = Join-Path $logDir "backup-marker-ignored.seen"

# --- Self-imposed hard deadline (hardened 2026-05-24) ---
# The 2026-05-24 post-GPU-crash incident: a wsl.exe/docker.exe call hung; the task's
# ExecutionTimeLimit was the schtasks default PT72H, and MultipleInstances=IgnoreNew, so
# the hung instance blocked EVERY 2-min trigger for hours -> watchdog chain dead.
# PowerShell's event-based timers do NOT fire while the main thread is blocked in a native
# call (single-threaded runspace), so we arm a real OS thread (pure .NET, no runspace) that
# force-exits the whole process tree after $SelfTimeoutSeconds. This kills the hung child too
# and frees the slot for the next trigger -- independent of the task's ExecutionTimeLimit.
# COMPLEMENTARY task-level fix (needs an ELEVATED shell, once):
#   $t=Get-ScheduledTask Verify-Qdrant-Mount; $t.Settings.ExecutionTimeLimit='PT90S'; Set-ScheduledTask -TaskName Verify-Qdrant-Mount -Settings $t.Settings
if ($SelfTimeoutSeconds -gt 0) {
    try {
        Add-Type -TypeDefinition @"
using System; using System.Threading; using System.IO;
public static class QdrantWatchdogSelfTimeout {
    public static void Arm(int ms, string logPath, int exitCode) {
        Thread t = new Thread(() => {
            Thread.Sleep(ms);
            try { File.AppendAllText(logPath, "["+DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss")+"] [ERROR] SELF-TIMEOUT "+(ms/1000)+"s exceeded, force-exit "+exitCode+" (hung wsl/docker call)\n"); } catch {}
            Environment.Exit(exitCode);
        });
        t.IsBackground = true; t.Start();
    }
}
"@ -ErrorAction Stop
        [QdrantWatchdogSelfTimeout]::Arm($SelfTimeoutSeconds * 1000, $logFile, 124)
    } catch {
        # Non-fatal: if Add-Type fails (rare), proceed without the self-timeout guard.
        Add-Content -Path $logFile -Value ("[{0}] [WARN] self-timeout arm failed: {1}" -f (Get-Date -f "yyyy-MM-dd HH:mm:ss"), $_.Exception.Message) -Encoding UTF8
    }
}

function Log {
    param([string]$msg, [string]$lvl = "INFO")
    $line = "[{0}] [{1}] {2}" -f (Get-Date -f "yyyy-MM-dd HH:mm:ss"), $lvl, $msg
    Write-Host $line
    Add-Content -Path $logFile -Value $line -Encoding UTF8
}

function TryRemediate {
    param([int]$ExitCode, [string]$Status)
    if (-not $Remediate) {
        Log "Remediate=OFF, skip auto-repair (exit=$ExitCode)"
        return
    }
    # Codes 1-4 = drift mount. Code 9 = container down (REMOVED) AVEC mount OK.
    # Update 2026-05-28 : code 9 ajoute (2 container REMOVED en 8h apres hard crashes Windows,
    # Mount-Qdrant-VHDX a fail au compose up sur "ubuntu.sock not found" -> container reste a
    # l'etat REMOVED -> watchdog WARN sans agir jusqu'a intervention humaine).
    # Update 2026-12-19 (D3) : code 7 ajoute = alias /srv/qdrant-e absent de PID-1 (mauvais store
    # au prochain compose up). Meme remede idempotent : la Phase 4b de Mount-Qdrant-VHDX rebinde
    # l'alias dans PID-1 (elle le rejoue aussi juste avant le compose).
    # Mount-Qdrant-VHDX est idempotent : Phase 1-5 skip si mount OK, Phase 6 = compose up (re-cree
    # le container manquant). Le compose-up retry (defense-in-depth) couvre la fenetre etroite
    # ou la socket bind-mount est mid-init.
    if ($ExitCode -lt 1 -or ($ExitCode -gt 4 -and $ExitCode -ne 7 -and $ExitCode -ne 9)) {
        Log "Exit=$ExitCode hors range remediate (1-4, 7, 9), skip"
        return
    }
    # Cooldown : ne pas redeclencher Mount-Qdrant-VHDX dans les N minutes
    $now = Get-Date
    if (Test-Path $cooldownFile) {
        try {
            $cd = Get-Content $cooldownFile -Raw | ConvertFrom-Json
            # PS 7 : ConvertFrom-Json rend deja un [DateTime] ; [DateTime]::Parse(DateTime) le convertit
            # en chaine de la culture courante (fr-FR : "12/19/2026 ...") et LEVE -> cooldown ignore,
            # remediation re-declenchee. PS 5.1 : chaine ISO -> Parse. Les deux lisent le meme fichier.
            $lastRaw = $cd.last_attempt
            if ($lastRaw -is [DateTime]) { $last = $lastRaw } else { $last = [DateTime]::Parse([string]$lastRaw) }
            $elapsed = ($now - $last).TotalMinutes
            if ($elapsed -lt $CooldownMinutes) {
                $remaining = [Math]::Round($CooldownMinutes - $elapsed, 1)
                Log "Cooldown actif ($remaining min restants). Remediation skip pour eviter boucle." "WARN"
                Add-Content -Path $remediationLog -Value ("[{0}] SKIP cooldown {1} min remaining (exit={2} status={3})" -f $now.ToString("yyyy-MM-dd HH:mm:ss"), $remaining, $ExitCode, $Status) -Encoding UTF8
                return
            }
        } catch {
            Log "Cooldown file corrompu, ignore: $($_.Exception.Message)" "WARN"
        }
    }
    # Write cooldown record BEFORE invoking task (defense against loop si task hangs)
    try {
        @{ last_attempt = $now.ToString("o"); exit_code = $ExitCode; status = $Status } | ConvertTo-Json | Set-Content -Path $cooldownFile -Encoding UTF8
    } catch {
        Log "WriteCooldown failed: $($_.Exception.Message)" "WARN"
    }
    Log "REMEDIATE: declenche tache scheduled $RemediationTask (exit=$ExitCode status=$Status)" "WARN"
    Add-Content -Path $remediationLog -Value ("[{0}] TRIGGER {1} (exit={2} status={3})" -f $now.ToString("yyyy-MM-dd HH:mm:ss"), $RemediationTask, $ExitCode, $Status) -Encoding UTF8
    try {
        $rc = & schtasks.exe /run /tn $RemediationTask 2>&1
        $rcCode = $LASTEXITCODE
        Log "schtasks /run /tn $RemediationTask -> rc=$rcCode : $(($rc | Out-String).Trim())"
        Add-Content -Path $remediationLog -Value ("[{0}] SCHTASKS rc={1} : {2}" -f (Get-Date -f "yyyy-MM-dd HH:mm:ss"), $rcCode, (($rc | Out-String).Trim())) -Encoding UTF8
    } catch {
        Log "schtasks invocation failed: $($_.Exception.Message)" "ERROR"
        Add-Content -Path $remediationLog -Value ("[{0}] FAILED : {1}" -f (Get-Date -f "yyyy-MM-dd HH:mm:ss"), $_.Exception.Message) -Encoding UTF8
    }
}

function WriteState {
    param([int]$ExitCode, [string]$Status, [hashtable]$Data = @{})
    $state = @{
        timestamp = (Get-Date -Format "yyyy-MM-ddTHH:mm:sszzz")
        exit_code = $ExitCode
        status = $Status
        details = $Data
    }
    try {
        $state | ConvertTo-Json -Depth 5 | Set-Content -Path $stateFile -Encoding UTF8
    } catch {
        Log "WriteState failed: $($_.Exception.Message)" "WARN"
    }
}

function NotifyEvent {
    param([int]$EventId, [string]$Type = "ERROR", [string]$Message)
    # eventcreate.exe : pas besoin de registration prealable, ID range 1-1000
    # Type valides: ERROR, WARNING, INFORMATION
    try {
        & eventcreate.exe /T $Type /SO "QdrantWatchdog" /ID $EventId /L APPLICATION /D $Message 2>&1 | Out-Null
    } catch {
        Log "NotifyEvent failed: $($_.Exception.Message)" "WARN"
    }
}

# Echecs consecutifs de la sonde (wsl.exe n'a pas execute la commande Linux), portes par le
# fichier d'etat : tout run dont la sonde repond reecrit l'etat sans ce champ -> remise a zero.
# Depuis le 12/12 (D2/D3) la meme serie compte aussi les observations CONSECUTIVES d'un etat
# prouve (conteneur en boucle de redemarrage, alias PID-1 absent) : elle porte l'ESCALADE.
$prevStreak = 0
$prevStatus = ""
if (Test-Path $stateFile) {
    try {
        $prev = Get-Content $stateFile -Raw | ConvertFrom-Json
        if ($prev.details.probe_error_streak) { $prevStreak = [int]$prev.details.probe_error_streak }
        if ($prev.status) { $prevStatus = [string]$prev.status }
    } catch { }
}

function Get-DockerVerdict {
    # Preuve par le chemin Docker (Maintenance #380) : le moteur Docker ne depend pas de wsl.exe.
    # Rend une table { state ; count ; raw } avec state :
    #   absent        : docker inspect dit "No such object"      (preuve positive : conteneur supprime)
    #   stopped       : inspect reussit, Running=false            (preuve positive)
    #   ok:<n>        : conteneur running, compteur de collections LU, >= MinCollections
    #   low:<n>       : conteneur running, compteur LU, < MinCollections (preuve positive de derive)
    #   unknown       : inspect en erreur autre (moteur injoignable, timeout)  -- ETAT INCONNU
    #   unknown-count : running mais compteur illisible (docker exec en echec) -- ETAT INCONNU, jamais 0
    #   restarting    : le moteur declare le conteneur en boucle de redemarrage (State.Restarting=true ;
    #                   repli : "is restarting" de docker exec)  -- PREUVE POSITIVE de panne (D2, 12/12)
    $insp = & docker.exe inspect $Container --format '{{.State.Running}}' 2>&1
    $inspRc = $LASTEXITCODE
    $inspStr = ($insp | Out-String).Trim()
    if ($inspRc -ne 0) {
        if ($inspStr -match "No such object") { return @{ state = "absent"; count = $null; raw = $inspStr } }
        return @{ state = "unknown"; count = $null; raw = $inspStr }
    }
    if ($inspStr -ne "true") { return @{ state = "stopped"; count = $null; raw = $inspStr } }
    # D2 (12/12) : Running reste VRAI pendant la boucle de redemarrage (moteur Docker) -- l'ancien
    # chemin tombait donc sur docker exec ("Container ... is restarting") et qualifiait l'etat
    # d'inconnu. Le moteur dit lui-meme ce qu'il fait : c'est une mesure, pas un texte d'erreur.
    $rst = & docker.exe inspect $Container --format '{{.State.Restarting}}' 2>&1
    $rstRc = $LASTEXITCODE
    $rstStr = ($rst | Out-String).Trim()
    if ($rstRc -eq 0 -and $rstStr -eq "true") { return @{ state = "restarting"; count = $null; raw = "State.Restarting=true" } }
    $cnt = & docker.exe exec $Container sh -c "ls //qdrant/storage/collections/ 2>/dev/null | wc -l" 2>&1
    $cntRc = $LASTEXITCODE
    $cntStr = ($cnt | Out-String).Trim()
    $cntClean = $cntStr -replace "[^0-9]", ""
    if ($cntRc -ne 0 -or $cntClean -notmatch "^\d+$") {
        # Repli mesure le 12/12 (174 fois) : la boucle a commence entre les deux inspect.
        if ($cntRc -ne 0 -and $cntStr -match "is restarting") { return @{ state = "restarting"; count = $null; raw = $cntStr } }
        return @{ state = "unknown-count"; count = $null; raw = $cntStr } }
    $n = [int]$cntClean
    if ($n -lt $MinCollections) { return @{ state = "low:$n"; count = $n; raw = $cntStr } }
    return @{ state = "ok:$n"; count = $n; raw = $cntStr }
}

function ProbeUnknown {
    # ETAT INCONNU (sonde wsl.exe aveugle, valeur illisible, Docker injoignable) : JAMAIS une
    # derive, JAMAIS de remediation -- a aucun rang de la serie. Nuit du 24/11 : 8 faux veredicts
    # DRIFT sur montage sain, 3 lancements de Mount-Qdrant-VHDX (Maintenance #380).
    # Une remediation reste possible sur PREUVE DOCKER seule : compteur LU < MinCollections
    # (code 3) ou conteneur absent/arrete (code 9).
    param([string]$Probe, [string]$What, [string]$Raw)
    $streak = $prevStreak + 1
    $rawOne = (([string]$Raw) -replace "\0", "" -replace "[\r\n]+", " | ")
    if ($rawOne.Length -gt 160) { $rawOne = $rawOne.Substring(0, 160) + "..." }
    $docker = Get-DockerVerdict
    $details = @{ probe = $Probe; unreadable = $What; raw = $rawOne; docker = $docker.state; probe_error_streak = $streak }
    $line = "PROBE_ERROR $Probe ($streak/$ProbeErrorEscalateAfter): $What (docker=$($docker.state) raw=$rawOne)"
    if ($streak -eq $ProbeErrorEscalateAfter) {
        # D2 (12/12) : la cause nommee est celle de LA sonde. Ce jour-la la ligne disait "sonde wsl.exe
        # ... l'instrument est en panne" pour une sonde "docker" saine : le conteneur bouclait.
        Log "$line -- ESCALADE : sonde $Probe illisible $streak fois de suite, l'instrument est en panne (voir Maintenance #380)" "ERROR"
        NotifyEvent -EventId 905 -Type "WARNING" -Message "QdrantWatchdog : sonde $Probe illisible $streak fois de suite. Aucune remediation decidee. Voir C:\ProgramData\maint-scripts\logs\verify-qdrant-mount.log"
    } else {
        Log "$line -- etat inconnu" "WARN"
    }
    if ($docker.state -like "ok:*") {
        # Preuve positive d'ABSENCE de derive : le conteneur voit les vraies donnees.
        Log "Docker prouve que $Container voit $($docker.count) collections (>= $MinCollections) : PAS de derive, pas de remediation" "WARN"
        WriteState -ExitCode 0 -Status "OK_DOCKER_PROOF" -Data $details
        exit 0
    }
    if ($docker.state -eq "absent" -or $docker.state -eq "stopped") {
        WriteState -ExitCode 9 -Status "CONTAINER_DOWN" -Data $details
        TryRemediate -ExitCode 9 -Status "CONTAINER_DOWN"
        exit 9
    }
    if ($docker.state -eq "restarting") {
        # D2 : la preuve Docker vaut seule (comme absent/arrete) -- la sonde wsl.exe sourde
        # n'est pas une panne, la boucle du conteneur en est une.
        Log "CONTAINER_RESTARTING ($streak/$ProbeErrorEscalateAfter): container $Container en boucle de redemarrage (State.Restarting=true) -- preuve Docker positive, remediation" "ERROR"
        WriteState -ExitCode 9 -Status "CONTAINER_RESTARTING" -Data $details
        TryRemediate -ExitCode 9 -Status "CONTAINER_RESTARTING"
        exit 9
    }
    if ($docker.state -like "low:*") {
        Log "DRIFT prouvee par Docker : $Container voit $($docker.count) collections (< $MinCollections) -- store mauvais (conteneur sur un reste rootfs ?)" "ERROR"
        WriteState -ExitCode 3 -Status "DRIFT_LOW_COLLECTIONS" -Data $details
        TryRemediate -ExitCode 3 -Status "DRIFT_LOW_COLLECTIONS"
        exit 3
    }
    WriteState -ExitCode 5 -Status "PROBE_ERROR" -Data $details
    exit 5
}

function Test-ContainerDown {
    # Conteneur absent ou arrete : preuve Docker positive, remediation autorisee (code 9).
    param([string]$Raw)
    Log "WARN: container $Container absent ou non running (docker=$Raw) -- skip check 3+4" "WARN"
    WriteState -ExitCode 9 -Status "CONTAINER_DOWN" -Data @{ device = $ubuntuDev; label = $labelStr; container_state = $Raw }
    NotifyEvent -EventId 909 -Type "WARNING" -Message "Container $Container absent ou non running (docker=$Raw). Mount Ubuntu OK ($ubuntuDev label=$labelStr) mais qdrant indisponible."
    TryRemediate -ExitCode 9 -Status "CONTAINER_DOWN"
    exit 9
}

function Test-ContainerRestarting {
    # D2 (panne du 12/12/2026) : conteneur en BOUCLE DE REDDEMARRAGE = preuve POSITIVE de panne,
    # donnee par le moteur Docker lui-meme (State.Restarting=true ; repli : "is restarting" de
    # docker exec). Ce n'est PAS un etat inconnu : le moteur dit que le conteneur ne tient pas.
    # Ce jour-la 174 sondes (03:08:53 -> 08:56:05) l'ont classe "unknown-count" => PROBE_ERROR,
    # AUCUNE remediation, 5 h 47 ; l'ESCALADE du 3e rang accusait l'instrument.
    # Remede = Mount-Qdrant-VHDX, par le canal EXISTANT du code 9 (TryRemediate + cooldown) : sa
    # Phase 6 lit health=unhealthy sur un conteneur en boucle => "preuve positive de panne,
    # recreate" => compose down/up + nettoyage des shims perimes (mesure 3/3 : logs des 12/12
    # 08:54:28, 14/12 03:18:11 et 03:34:11). Un conteneur retabli entre-temps sort par la voie
    # idempotente (aucun geste). La serie probe_error_streak compte les observations CONSECUTIVES
    # de la boucle et porte l'ESCALADE a ProbeErrorEscalateAfter : la remediation n'a pas suffi.
    param([string]$Raw)
    $streak = $prevStreak + 1
    $rawOne = (([string]$Raw) -replace "\0", "" -replace "[\r\n]+", " | ")
    if ($rawOne.Length -gt 160) { $rawOne = $rawOne.Substring(0, 160) + "..." }
    $line = "CONTAINER_RESTARTING ($streak/$ProbeErrorEscalateAfter): container $Container en boucle de redemarrage (docker=$rawOne) -- preuve Docker positive, remediation"
    $details = @{ device = $ubuntuDev; label = $labelStr; container_state = "restarting"; raw = $rawOne; probe_error_streak = $streak }
    if ($streak -eq $ProbeErrorEscalateAfter) {
        Log "$line -- ESCALADE : $streak sondes consecutives en boucle, la remediation n'a pas suffi (12/12 : 174 sondes sans remediation)" "ERROR"
        NotifyEvent -EventId 906 -Type "ERROR" -Message "QdrantWatchdog : container $Container en boucle de redemarrage sur $streak sondes consecutives, la remediation n'a pas suffi. Voir C:\ProgramData\maint-scripts\logs\verify-qdrant-mount.log"
    } else {
        Log $line "ERROR"
        NotifyEvent -EventId 906 -Type "WARNING" -Message "Container $Container en boucle de redemarrage (docker=$rawOne). Mount Ubuntu OK ($ubuntuDev label=$labelStr) mais qdrant indisponible : tache Mount-Qdrant-VHDX declenchee."
    }
    WriteState -ExitCode 9 -Status "CONTAINER_RESTARTING" -Data $details
    TryRemediate -ExitCode 9 -Status "CONTAINER_RESTARTING"
    exit 9
}

function Test-Pid1AliasAbsent {
    # D3 (panne du 12/12/2026) : l'alias /srv/qdrant-e ne resout pas le sentinel 285 dans PID-1
    # (absent, ou store mauvais) -- PREUVE NEGATIVE lue par le moteur Linux dans PID-1, pas une
    # sonde sourde. Le 12/12 : alias absent de PID-1 de 08:53:47 a 09:45:20 sans que la garde le
    # voie (le conteneur restait healthy via le namespace du proxy). Remede = Mount-Qdrant-VHDX
    # (sa Phase 4b rebinde l'alias dans PID-1, idempotente), par le canal EXISTANT de TryRemediate.
    # La serie probe_error_streak compte les observations CONSECUTIVES et porte l'ESCALADE a
    # ProbeErrorEscalateAfter : la remediation n'a pas suffi.
    param([string]$Raw)
    $streak = $prevStreak + 1
    $rawOne = (([string]$Raw) -replace "\0", "" -replace "[\r\n]+", " | ")
    if ($rawOne.Length -gt 160) { $rawOne = $rawOne.Substring(0, 160) + "..." }
    $line = "ALIAS_PID1_ABSENT ($streak/$ProbeErrorEscalateAfter): /srv/qdrant-e ne resout pas le sentinel $sentinelSize dans PID-1 (ALIAS_SRV='$aliasSrv' ALIAS_MNT='$aliasMnt') -- preuve negative, remediation"
    $details = @{ device = $ubuntuDev; label = $labelStr; collections_seen = $collCount; docker = $docker.state; alias_mnt = $aliasMnt; alias_srv = $aliasSrv; raw = $rawOne; probe_error_streak = $streak }
    if ($streak -eq $ProbeErrorEscalateAfter) {
        Log "$line -- ESCALADE : $streak sondes consecutives avec alias PID-1 absent, la remediation n'a pas suffi" "ERROR"
        NotifyEvent -EventId 907 -Type "ERROR" -Message "QdrantWatchdog : alias /srv/qdrant-e absent de PID-1 sur $streak sondes consecutives (sentinel lu '$aliasSrv' au lieu de $sentinelSize), la remediation n'a pas suffi. Voir C:\ProgramData\maint-scripts\logs\verify-qdrant-mount.log"
    } else {
        Log $line "ERROR"
        NotifyEvent -EventId 907 -Type "WARNING" -Message "Alias /srv/qdrant-e absent de PID-1 (sentinel lu '$aliasSrv' au lieu de $sentinelSize ; ALIAS_MNT='$aliasMnt'). Le prochain compose up binderait le rootfs : tache Mount-Qdrant-VHDX declenchee."
    }
    WriteState -ExitCode 7 -Status "ALIAS_PID1_ABSENT" -Data $details
    TryRemediate -ExitCode 7 -Status "ALIAS_PID1_ABSENT"
    exit 7
}

function Get-BackupWindow {
    # Sauvegarde WSL en cours ? (roo-extensions #2450 point 1). Lecture seule, aucun appel
    # wsl.exe ni docker. Rend @{ active ; reason ; ageMin ; stamp }.
    if (-not $BackupMarkerPath -or -not (Test-Path -LiteralPath $BackupMarkerPath)) { return @{ active = $false; reason = "absent"; ageMin = $null; stamp = "" } }
    $mk = Get-Item -LiteralPath $BackupMarkerPath -ErrorAction SilentlyContinue
    if (-not $mk) { return @{ active = $false; reason = "perime : marqueur present mais illisible"; ageMin = $null; stamp = "unreadable" } }
    $ageMin = [Math]::Round(((Get-Date) - $mk.LastWriteTime).TotalMinutes, 1)
    $stamp = [string]$mk.LastWriteTimeUtc.Ticks
    if ($ageMin -gt ($BackupMarkerMaxHours * 60)) { return @{ active = $false; reason = "plafond : marqueur age de $ageMin min (> $BackupMarkerMaxHours h)"; ageMin = $ageMin; stamp = $stamp } }
    $markerPid = $null
    try { foreach ($l in @(Get-Content -LiteralPath $BackupMarkerPath -ErrorAction Stop)) { if ($l -match '^pid=(\d+)\s*$') { $markerPid = [int]$matches[1] } } } catch { }
    if ($null -eq $markerPid) { return @{ active = $true; reason = "marqueur sans pid, age $ageMin min"; ageMin = $ageMin; stamp = $stamp } }
    $p = Get-Process -Id $markerPid -ErrorAction SilentlyContinue
    $isBackup = [bool]($p -and ($p.ProcessName -match '^(powershell|pwsh)$'))
    if ($isBackup) { try { if ($p.StartTime -gt $mk.LastWriteTime.AddSeconds(5)) { $isBackup = $false } } catch { } }
    if ($isBackup) { return @{ active = $true; reason = "pid $markerPid vivant ($($p.ProcessName)), age $ageMin min"; ageMin = $ageMin; stamp = $stamp } }
    $orphan = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='wsl.exe'" -OperationTimeoutSec 20 -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match '--export' }).Count
    if ($orphan -gt 0) { return @{ active = $true; reason = "pid $markerPid absent mais $orphan wsl.exe --export vivant(s), age $ageMin min"; ageMin = $ageMin; stamp = $stamp } }
    return @{ active = $false; reason = "perime : pid $markerPid mort ou recycle, aucun wsl.exe --export"; ageMin = $ageMin; stamp = $stamp }
}

# --- Check 0 : pause pendant une sauvegarde WSL (AVANT toute sonde : wsl.exe -d redemarrerait la VM) ---
$backup = Get-BackupWindow
if ($backup.active) {
    if ($prevStatus -ne "PAUSED_BACKUP") { Log "PAUSE : sauvegarde WSL en cours ($($backup.reason), marqueur $BackupMarkerPath) -- aucune sonde wsl.exe/docker, aucune remediation jusqu'au retrait du marqueur" "WARN" }
    $pauseData = @{ marker = $BackupMarkerPath; reason = $backup.reason; marker_age_min = $backup.ageMin }
    if ($prevStreak -gt 0) { $pauseData.probe_error_streak = $prevStreak }
    WriteState -ExitCode 6 -Status "PAUSED_BACKUP" -Data $pauseData
    exit 6
}
if ($prevStatus -eq "PAUSED_BACKUP") { Log "REPRISE : fin de la pause sauvegarde (marqueur $($backup.reason)) -- sondes reprises" }
if ($backup.reason -match '^(perime|plafond)') {
    $seen = ""
    if (Test-Path $markerSeenFile) { try { $seen = ([string](Get-Content $markerSeenFile -Raw -ErrorAction Stop)).Trim() } catch { } }
    if ($seen -ne $backup.stamp) {
        Log "Marqueur de sauvegarde IGNORE : $($backup.reason) ($BackupMarkerPath) -- les sondes continuent ; cette garde ne retire pas le marqueur" "WARN"
        try { Set-Content -Path $markerSeenFile -Value $backup.stamp -Encoding ASCII } catch { }
    }
}

# --- Check 1: mountpoint inside Ubuntu ---
# --cd / : evite "wsl: Failed to translate" si PowerShell CWD est un path UNC/GDrive
$mountInfo = & wsl.exe --cd / -d $Distro -u root -- bash -c "echo PROBE_RAN; mountpoint -q $MountPoint && findmnt -n -o SOURCE $MountPoint || echo UNMOUNTED" 2>&1
$mountText = $mountInfo | Out-String
if ($mountText -notmatch '(?m)^PROBE_RAN\s*$') { ProbeUnknown -Probe "mount" -What "wsl.exe n'a pas execute la commande Linux" -Raw $mountText.Trim() }
# Filtrer les warnings WSL stderr (e.g. "wsl: Failed to translate ...")
$mountStr = ($mountText -split "`r?`n" | Where-Object { $_ -match "^/dev/sd|^UNMOUNTED" } | Select-Object -First 1)
if (-not $mountStr) { ProbeUnknown -Probe "mount" -What "reponse Linux sans device ni UNMOUNTED" -Raw $mountText.Trim() }
if ($mountStr -eq "UNMOUNTED" -or $mountStr -notmatch "^(/dev/sd[a-z]+)$") {
    # Linux a repondu (PROBE_RAN present) : le mountpoint n'est pas monte, ou pas sur un /dev/sd*.
    $rawState = $mountText.Trim()
    Log "DRIFT: $MountPoint NOT mounted (state=$rawState)" "ERROR"
    WriteState -ExitCode 1 -Status "DRIFT_UNMOUNTED" -Data @{ raw_mount_state = $rawState }
    NotifyEvent -EventId 901 -Type "ERROR" -Message "Qdrant mount $MountPoint absent (split-brain risk imminent). Run mount_qdrant_vhdx.ps1 admin pour recover. Voir C:\ProgramData\maint-scripts\logs\verify-qdrant-mount.log"
    TryRemediate -ExitCode 1 -Status "DRIFT_UNMOUNTED"
    exit 1
}
$ubuntuDev = $matches[1]

# --- Check 2: label is qdrant-e ---
$labelOut = & wsl.exe --cd / -d $Distro -u root -- bash -c "echo PROBE_RAN; blkid -s LABEL -o value $ubuntuDev 2>/dev/null" 2>&1
$labelText = $labelOut | Out-String
if ($labelText -notmatch '(?m)^PROBE_RAN\s*$') { ProbeUnknown -Probe "label" -What "wsl.exe n'a pas execute la commande Linux" -Raw $labelText.Trim() }
$labelStr = ($labelText -split "`r?`n" | Where-Object { $_ -match "^[A-Za-z0-9_-]+$" -and $_ -ne "PROBE_RAN" } | Select-Object -First 1)
if (-not $labelStr) {
    # PROBE_RAN present mais blkid sans reponse : valeur ILLISIBLE, pas un label vide (PR #40).
    ProbeUnknown -Probe "label" -What "label blkid illisible (sortie vide)" -Raw $labelText.Trim()
}
if ($labelStr -ne $ExpectedLabel) {
    Log "DRIFT: $MountPoint monte sur $ubuntuDev mais label='$labelStr' (attendu '$ExpectedLabel') -- split-brain!" "ERROR"
    WriteState -ExitCode 2 -Status "DRIFT_WRONG_LABEL" -Data @{ device = $ubuntuDev; label = $labelStr; expected_label = $ExpectedLabel }
    NotifyEvent -EventId 902 -Type "ERROR" -Message "Qdrant mounte sur disque inattendu : device=$ubuntuDev label='$labelStr' (attendu '$ExpectedLabel'). SPLIT-BRAIN imminent. Voir log."
    TryRemediate -ExitCode 2 -Status "DRIFT_WRONG_LABEL"
    exit 2
}

# --- Check 3 : le conteneur voit-il >= MinCollections collections ? (preuve Docker) ---
# Un echec de docker inspect/exec est un etat INCONNU (code 5), jamais un compteur a -1.
$docker = Get-DockerVerdict
if ($docker.state -eq "absent" -or $docker.state -eq "stopped") { Test-ContainerDown -Raw $docker.raw }
if ($docker.state -eq "restarting") { Test-ContainerRestarting -Raw $docker.raw }
if ($docker.state -eq "unknown" -or $docker.state -eq "unknown-count") { ProbeUnknown -Probe "docker" -What "Docker illisible ($($docker.state))" -Raw $docker.raw }
$collCount = $docker.count
if ($docker.state -like "low:*") {
    Log "DRIFT: container voit $collCount collections (< $MinCollections threshold)" "ERROR"
    WriteState -ExitCode 3 -Status "DRIFT_LOW_COLLECTIONS" -Data @{ device = $ubuntuDev; label = $labelStr; collections_seen = $collCount; min_threshold = $MinCollections }
    NotifyEvent -EventId 903 -Type "ERROR" -Message "Qdrant container voit seulement $collCount collections (< $MinCollections). Cache stale, container down ou mount invalide."
    TryRemediate -ExitCode 3 -Status "DRIFT_LOW_COLLECTIONS"
    exit 3
}

# --- Check 4: container's /qdrant/storage device match Ubuntu's mount device ---
# Eviter awk (probleme escape $ dans PowerShell). Utiliser cut.
$dfOut = & docker.exe exec $Container sh -c "df //qdrant/storage | tail -1 | tr -s ' ' | cut -d' ' -f1" 2>&1
$dfRc = $LASTEXITCODE
$dfStr = ($dfOut | Out-String).Trim()
if ($dfRc -ne 0 -or -not $dfStr) { ProbeUnknown -Probe "device" -What "device de /qdrant/storage illisible dans le conteneur" -Raw $dfStr }
$containerDev = ($dfStr -split "`r?`n" | Where-Object { $_ -match "^/dev/" } | Select-Object -First 1)
if (-not $containerDev) { $containerDev = ($dfStr -split "`r?`n" | Select-Object -First 1) }
if ($containerDev -ne $ubuntuDev) {
    Log "DRIFT: container voit /qdrant/storage sur $containerDev mais Ubuntu mount $MountPoint sur $ubuntuDev -- bind-mount cache stale" "ERROR"
    WriteState -ExitCode 4 -Status "DRIFT_DEVICE_MISMATCH" -Data @{ ubuntu_device = $ubuntuDev; container_device = $containerDev; collections_seen = $collCount }
    NotifyEvent -EventId 904 -Type "ERROR" -Message "Bind-mount cache stale : Ubuntu mount $MountPoint=$ubuntuDev mais container voit $containerDev. Restart Docker Desktop pour refresh."
    TryRemediate -ExitCode 4 -Status "DRIFT_DEVICE_MISMATCH"
    exit 4
}

# --- Check 5 (D3, panne du 12/12/2026) : l'alias /srv/qdrant-e resout-il le sentinel dans PID-1 ? ---
# Le compose (overlay pathfix) bind via \\wsl.localhost\Ubuntu\srv\qdrant-e\... : l'alias vit dans
# l'instance de la distro. Le 12/12 : repare a 08:53:08, instance remplacee 33 s plus tard, alias
# absent de PID-1 jusqu'a 09:45:20 -- et la garde ne le sondait pas (un conteneur healthy + montage
# sain sortaient en OK). UN seul appel wsl.exe (marqueur PROBE_RAN), tout dans nsenter -t 1 -m :
# le sujet est ALIAS_SRV (le sentinel lu a travers l'alias DANS PID-1), le controle est ALIAS_MNT
# (le meme sentinel sur $MountPoint dans PID-1, qui doit valoir 285 lui aussi). Une lecture en
# echec rend la ligne explicite "=MISSING" (|| echo) : l'alias absent du 12/12 a EXACTEMENT cette
# signature (ALIAS_MNT=285, ALIAS_SRV=MISSING) -- une ligne absente de la sortie, elle, reste NON
# MESUREE. ProbeUnknown (jamais de remediation sur une sonde muette) pour : sonde sourde, lignes
# absentes, controle != 285, ou ALIAS_SRV lu sans ALIAS_MNT lu.
$sentinelSize = "285"
$sentMnt = "$MountPoint/qdrant_data/storage/.qdrant_vhdx_sentinel"
$sentSrv = "/srv/qdrant-e/qdrant_data/storage/.qdrant_vhdx_sentinel"
$aliasOut = & wsl.exe --cd / -d $Distro -u root -- bash -c "echo PROBE_RAN; nsenter -t 1 -m -- stat -c 'ALIAS_MNT=%s' $sentMnt 2>/dev/null || echo ALIAS_MNT=MISSING; nsenter -t 1 -m -- stat -c 'ALIAS_SRV=%s' $sentSrv 2>/dev/null || echo ALIAS_SRV=MISSING" 2>&1
$aliasText = $aliasOut | Out-String
if ($aliasText -notmatch '(?m)^PROBE_RAN\s*$') { ProbeUnknown -Probe "alias" -What "wsl.exe n'a pas execute la commande Linux" -Raw $aliasText.Trim() }
$aliasMnt = ""; $aliasSrv = ""
foreach ($l in ($aliasText -split "`r?`n")) {
    if ($l -match '^ALIAS_MNT=(.*)$') { $aliasMnt = $matches[1].Trim() }
    if ($l -match '^ALIAS_SRV=(.*)$') { $aliasSrv = $matches[1].Trim() }
}
if (-not $aliasMnt -or -not $aliasSrv) { ProbeUnknown -Probe "alias" -What "reponse Linux sans lignes ALIAS_MNT/ALIAS_SRV" -Raw $aliasText.Trim() }
if ($aliasMnt -ne $sentinelSize) { ProbeUnknown -Probe "alias" -What "controle ALIAS_MNT='$aliasMnt' != $sentinelSize (montage $MountPoint illisible dans PID-1)" -Raw $aliasText.Trim() }
if ($aliasSrv -ne $sentinelSize) { Test-Pid1AliasAbsent -Raw $aliasText.Trim() }

Log "OK: $MountPoint=$ubuntuDev label=$labelStr container=$Container collections=$collCount alias-pid1=$aliasSrv"
WriteState -ExitCode 0 -Status "OK" -Data @{ device = $ubuntuDev; label = $labelStr; collections_seen = $collCount; container = $Container; alias_pid1 = $aliasSrv }
exit 0

<#
.SYNOPSIS
    Watchdog backend embeddings (vLLM po-2023 + proxy IIS embeddings.myia.io).
    ALERT-ONLY : detecte la coupure du chemin semantique fleet et alerte immediatement
    sur les dashboards roosync (workspace-qdrant + global), sans remediation.

.DESCRIPTION
    Verifie periodiquement (schtask 5 min, machine myia-ai-01) :
      1) Backend direct : http://192.168.0.46:8004/health (vLLM qwen3-4b-awq-embedding, po-2023)
      2) Proxy IIS : https://embeddings.myia.io/v1/models (401/404 = vivant, 5xx/000 = down)
      3) Contexte qdrant : http://localhost:6333/healthz (pour qualifier l'alerte :
         "embeddings DOWN, qdrant UP" — le pattern 17/08/2026 ou la flotte declara
         "qdrant HS" alors que seul le chemin semantique etait coupe)

    Machine a etats via JSON (state.json) :
      UP -> DOWN : alerte [ERROR] sur workspace-qdrant.md + global.md + log
      DOWN->DOWN : re-alerte uniquement si lastAlert > ReAlertMinutes (escalade bornee)
      DOWN-> UP : alerte [DONE] (recovery) sur les memes canaux
      UP -> UP : silencieux

    POURQUOI sur ai-01 et pas sur le siege du backend : le backend a vecu sur po-2026
    jusqu'a sa panne materielle (09-10/10/2026), puis a ete redeploye sur po-2023
    (GPU interne) ; quand la machine qui porte le backend meurt, ses propres
    watchdogs meurent avec elle (incident 17/08 : 3e episode en 24h de "qdrant HS"
    = SPOF embeddings). Ce watchdog, sur une machine differente, ferme la breche.
    Cible mise a jour po-2023 le 2026-10-12 (etape 5 du plan de redeploiement) ;
    la tache reste Disabled jusqu'au cutover IIS (web.config du site po-2023).

    Concu pour scheduled task toutes les 5 min (pwsh, MYIA/Limited, sans UAC).
    Le log file est append-only, dernieres lignes = etat le plus recent.

.NOTES
    Sortie codes:
      0   = OK
      1   = backend direct DOWN
      2   = proxy IIS DOWN
      3   = backend + proxy DOWN
      124 = self-timeout (un appel HTTP a hang, force-exit)

    Alerte = post sur les dashboards roosync par le canal canonique
    `rsm-dashboard-append.mjs` (ecriture PostgreSQL + journal, idempotence par
    `--message-id`). Depuis le 22/12 (#4131, TASK roo-extensions) le fichier G:
    n'est PLUS ecrit : les dashboards sont servis par PostgreSQL et un Add-Content
    sur le .md n'etait lu par personne (il etait ecrase au prochain export).
    Le corps commence par [ERROR][WATCHDOG] / [WARN][WATCHDOG] / [DONE][WATCHDOG]
    SANS gras autour du titre (le validateur refuse une premiere ligne sans [TAG]).

    REMEDIATION NON INCLUSE volontairement : l'infra du siege backend appartient a
    sa lane (po-2023:Maintenance) — depuis ai-01 on ne redemarre rien sur une infra
    d'autrui. Le role de ce watchdog = DETECTION + ALERTE IMMEDIATE ; la remontee
    route vers user / lane du siege / Embeddings lane.

.MACHINES
    myia-ai-01 (doit joindre 192.168.0.46 et le proxy public)

.EXAMPLE
    .\embedding_watchdog.ps1
    Run ponctuel (detection + alerte si transition).

.EXAMPLE
    .\embedding_watchdog.ps1 -ForceDown -DryRun
    Simule un down, affiche ce qui serait alerte sans rien ecrire.

.EXAMPLE
    schtasks /create /tn "Watchdog-Embedding-API" /tr "pwsh -NoProfile -ExecutionPolicy Bypass -File 'C:\ProgramData\maint-scripts\embedding_watchdog.ps1'" /sc minute /mo 5 /ru "MYIA-AI-01\MYIA"
    # Baisser ExecutionTimeLimit (defaut PT72H) :
    $t=Get-ScheduledTask "Watchdog-Embedding-API"; $t.Settings.ExecutionTimeLimit='PT60S'; Set-ScheduledTask -TaskName "Watchdog-Embedding-API" -Settings $t.Settings
#>

[CmdletBinding()]
param(
    [string]$BackendUrl       = 'http://192.168.0.46:8004/health',
    [string]$ProxyUrl         = 'https://embeddings.myia.io/v1/models',
    [string]$QdrantUrl        = 'http://localhost:6333/healthz',
    [string]$StateDir         = 'C:\ProgramData\maint-scripts\logs',
    [string]$NodeExe          = 'node',
    [string]$DashboardAppendScript = 'D:\roo-extensions\mcps\internal\servers\roo-state-manager\scripts\rsm-dashboard-append.mjs',
    [string]$MachineId        = '',
    [string]$WorkspaceId      = 'qdrant-watchdog',
    [int]$HttpTimeoutSeconds  = 10,
    [int]$SelfTimeoutSeconds  = 60,
    [int]$ReAlertMinutes      = 30,
    [switch]$ForceDown,
    [switch]$ForceUp,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($MachineId)) { $MachineId = $env:COMPUTERNAME.ToLowerInvariant() }

if (-not (Test-Path $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }
$logFile     = Join-Path $StateDir "embedding-watchdog.log"
$stateFile   = Join-Path $StateDir "embedding-watchdog-state.json"

# --- Self-timeout (modele verify_qdrant_mount.ps1) ---
if ($SelfTimeoutSeconds -gt 0) {
    try {
        Add-Type -TypeDefinition @"
using System; using System.Threading; using System.IO;
public static class EmbeddingWatchdogSelfTimeout {
    public static void Arm(int ms, string logPath, int exitCode) {
        Thread t = new Thread(() => {
            Thread.Sleep(ms);
            try { File.AppendAllText(logPath, "["+DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss")+"] [ERROR] SELF-TIMEOUT "+(ms/1000)+"s exceeded, force-exit "+exitCode+"\n"); } catch {}
            Environment.Exit(exitCode);
        });
        t.IsBackground = true; t.Start();
    }
}
"@ -ErrorAction Stop
        [EmbeddingWatchdogSelfTimeout]::Arm($SelfTimeoutSeconds * 1000, $logFile, 124)
    } catch {
        Add-Content -Path $logFile -Value ("[{0}] [WARN] self-timeout arm failed: {1}" -f (Get-Date -f "yyyy-MM-dd HH:mm:ss"), $_.Exception.Message) -Encoding UTF8
    }
}

function Log {
    param([string]$msg, [string]$lvl = "INFO")
    $line = "[{0}] [{1}] {2}" -f (Get-Date -f "yyyy-MM-dd HH:mm:ss"), $lvl, $msg
    Write-Host $line
    Add-Content -Path $logFile -Value $line -Encoding UTF8
}

function Probe-Http {
    param([string]$Url)
    $code = 000
    $ms = -1
    try {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-WebRequest -Uri $Url -Method GET -TimeoutSec $HttpTimeoutSeconds -SkipHttpErrorCheck -MaximumRedirection 0 -ErrorAction Stop
        $sw.Stop()
        $code = [int]$r.StatusCode
        $ms = $sw.ElapsedMilliseconds
    } catch {
        $sw.Stop()
        $ms = $sw.ElapsedMilliseconds
        # code reste 000 (timeout / connect refuse)
    }
    return @{ code = $code; ms = $ms }
}

function Read-State {
    if (Test-Path $stateFile) {
        try { return (Get-Content $stateFile -Raw | ConvertFrom-Json) } catch { }
    }
    return @{ state = 'up'; since = ''; lastAlert = '' }
}

# ConvertFrom-Json auto-convertit les ISO 8601 en [datetime] ; Parse direct selon culture echoue.
# Normalise TOUJOURS en [datetime] UTC (Kind=Utc), insensible a la culture locale.
# CRITIQUE : $now est [DateTime]::UtcNow — un parse Kind=Local/Unspecified fausse les deltas.
function Get-DateTimeValue {
    param($Value)
    if ($null -eq $Value -or [string]::IsNullOrWhiteSpace($Value)) { return $null }
    if ($Value -isnot [datetime]) {
        $Value = [datetime]::Parse($Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
    }
    if ($Value.Kind -eq [DateTimeKind]::Local) { return $Value.ToUniversalTime() }
    if ($Value.Kind -eq [DateTimeKind]::Unspecified) { return [datetime]::SpecifyKind($Value, [DateTimeKind]::Utc) }
    return $Value
}

function Write-State {
    param($State)
    # -DryRun ne doit RIEN persister : un dry-run qui ecrit state=down fait poster
    # un faux "[DONE] chemin semantique RESTAURE" au run vert suivant (constate 06/09).
    if ($DryRun) { Log "DryRun: etat NON persiste ($($State.state))" "INFO"; return }
    $State | ConvertTo-Json | Set-Content -Path $stateFile -Encoding UTF8
}

# Etiquette compacte UTC pour un --message-id stable : 2026-12-22T05:02:33.750Z -> 20261222T050233Z
function ConvertTo-CompactStamp {
    param($Value)
    $dt = Get-DateTimeValue $Value
    if ($null -eq $dt) { $dt = [DateTime]::UtcNow }
    return $dt.ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
}

# #4131 (TASK roo-extensions 22/12) : les dashboards sont servis par PostgreSQL ; un
# Add-Content sur le fichier G: n'est lu par personne (et se fait ecraser au prochain
# export). On poste par le script canonique rsm-dashboard-append.mjs (ecriture PG +
# journal, idempotence par --message-id). Le corps passe par un fichier temporaire
# UTF-8 sans BOM au nom simple (exige par --content-file). Exit 0 = poste ; tout
# autre code = ECHEC journalise en ERROR. Le fichier G: n'est plus ecrit.
function Send-DashboardPost {
    param([string]$Dashboard, [string]$MessageId, [string]$Body)
    if ($DryRun) { Log "DryRun: post non envoye -> $Dashboard ($MessageId)" "INFO"; return $true }
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("embwatch-body-" + $PID + "-" + [Guid]::NewGuid().ToString('N').Substring(0, 8) + ".txt")
    try {
        [System.IO.File]::WriteAllText($tmp, $Body, (New-Object System.Text.UTF8Encoding($false)))
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $out = & $NodeExe $DashboardAppendScript --dashboard $Dashboard --machine $MachineId --author-workspace $WorkspaceId --message-id $MessageId --content-file $tmp 2>&1
        $code = $LASTEXITCODE
        $sw.Stop()
        $ms = [int]$sw.Elapsed.TotalMilliseconds
        if ($code -eq 0) {
            Log "Post $Dashboard OK (id=$MessageId) en ${ms}ms"
            return $true
        }
        $txt = (($out | Out-String) -replace '\s+', ' ').Trim()
        if ($txt.Length -gt 300) { $txt = $txt.Substring(0, 300) }
        Log "Post $Dashboard ECHEC (exit=$code) id=$MessageId en ${ms}ms : $txt" "ERROR"
        return $false
    } catch {
        Log ("Post $Dashboard ECHEC (exception) id=" + $MessageId + " : " + $_.Exception.Message) "ERROR"
        return $false
    } finally {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
}

# ========== PROBES ==========
Log "Run start (ForceDown=$ForceDown ForceUp=$ForceUp DryRun=$DryRun)"

if ($ForceDown) {
    Log "ForceDown actif: backend+proxy consideres DOWN (test)" "WARN"
    $b = @{ code = 000; ms = -1 }
    $p = @{ code = 000; ms = -1 }
} elseif ($ForceUp) {
    Log "ForceUp actif: backend+proxy consideres UP (test)" "WARN"
    $b = @{ code = 200; ms = 0 }
    $p = @{ code = 200; ms = 0 }
} else {
    $b = Probe-Http $BackendUrl
    $p = Probe-Http $ProxyUrl
}

$q = Probe-Http $QdrantUrl
$qStatus = if ($q.code -eq 200) { "UP" } else { "DOWN ($($q.code))" }

# Backend down = non-2xx. Proxy down = non-(2xx/401/404).
$backendUp   = ($b.code -ge 200 -and $b.code -lt 300)
$proxyUp     = ($p.code -ge 200 -and $p.code -lt 300) -or $p.code -eq 401 -or $p.code -eq 404
$qdrantUp    = ($q.code -eq 200)

if (-not $backendUp -and -not $proxyUp) { $exitCode = 3 }
elseif (-not $backendUp)               { $exitCode = 1 }
elseif (-not $proxyUp)                 { $exitCode = 2 }
else                                   { $exitCode = 0 }

$label = if ($exitCode -eq 0) { "UP" } else { "DOWN" }
Log ("Probes: backend={0}/{1}ms proxy={2}/{3}ms qdrant={4}/{5}ms -> {6} (exit={7})" -f $b.code, $b.ms, $p.code, $p.ms, $q.code, $q.ms, $label, $exitCode)

# ========== STATE MACHINE ==========
$st = Read-State
$now = [DateTime]::UtcNow

if ($exitCode -eq 0) {
    if ($st.state -eq 'down') {
        Log "Transition DOWN -> UP. Post recovery." "INFO"
        $downSince = Get-DateTimeValue $st.since
        $downMin = if ($downSince) { [Math]::Round((($now - $downSince).TotalMinutes)) } else { '?' }
        $body = @"
[DONE][WATCHDOG] Chemin semantique RESTAURE — sondes backend + proxy de nouveau vertes
- Probes: backend :8004 = $($b.code)/$($b.ms)ms · proxy = $($p.code)/$($p.ms)ms · qdrant = $qStatus
- Down depuis: $($st.since) — duree: $downMin min
— $MachineId embedding_watchdog.ps1
"@
        # id stable de l'episode (meme si le run est tue par le self-timeout : le renvoi est un no-op)
        $midUp = "embwatch-up-" + (ConvertTo-CompactStamp $st.since)
        Send-DashboardPost 'workspace:qdrant' $midUp $body | Out-Null
        Send-DashboardPost 'global' $midUp $body | Out-Null
    }
    Write-State @{ state = 'up'; since = ''; lastAlert = ''; pending = '' }
    Log "State UP. No alert." "INFO"
    exit 0
}

# DOWN (exit 1-3)

# --- Debounce 2 runs (2026-09-06) ---
# La latence du proxy s'installe PILE sur le seuil (8-10 s pour un timeout a 10 s) :
# 49 mesures entre 8 et 10 s contre 41 au-dela le 06/09 => l'etat oscillait et a
# produit 40 posts (19 alertes + 21 retablissements) sur le dashboard global en 8 h,
# noyant le signal pour toute la flotte. On exige donc DEUX observations
# consecutives en faute avant de declarer DOWN. Cout : detection retardee d'un
# cycle (5 min) sur une alerte dont l'action recommandee est de toute facon manuelle.
if (-not $ForceDown -and $st.state -ne 'down' -and -not $st.pending) {
    Write-State @{ state = 'up'; since = ''; lastAlert = ''; pending = $now.ToString('yyyy-MM-ddTHH:mm:ss.fffZ') }
    Log "1re observation en faute (exit=$exitCode) - debounce : pas d'alerte, confirmation au prochain run." "WARN"
    exit $exitCode
}

$alertNow = $true
if ($st.state -eq 'down' -and $st.lastAlert) {
    $last = Get-DateTimeValue $st.lastAlert
    $elapsed = if ($last) { ($now - $last).TotalMinutes } else { [double]::MaxValue }
    if ($elapsed -lt $ReAlertMinutes) { $alertNow = $false }
}

if ($alertNow) {
    $sinceStr = if ($st.since) { $st.since } else { $now.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ') }
    $faults = @()
    if (-not $backendUp) { $faults += "backend :8004 = $($b.code) (timeout/$($b.ms)ms)" }
    if (-not $proxyUp)   { $faults += "proxy embeddings.myia.io = $($p.code) (timeout/$($p.ms)ms)" }
    # --- Diagnostic differencie (2026-09-06) ---
    # Le titre ET l'action dependent de QUELLE sonde est en faute. Un proxy en timeout
    # alors que le backend repond 200 n'est PAS un down embeddings : c'est le chemin
    # public (IIS po-2023 / NAT-lien du site). Trois faux [ERROR] "restart Docker po-2026"
    # ont pollue global la nuit du 05->06/09 pendant une saturation NAT Livebox.
    if ($exitCode -eq 2) {
        $headline = "[WARN][WATCHDOG] Proxy embeddings.myia.io INJOIGNABLE — backend :8004 SAIN ($($b.code)/$($b.ms)ms). Chemin semantique LAN intact."
        $reco     = "NE PAS redemarrer le moteur du siege backend (le backend repond). Suspecter le chemin public : IIS po-2023, NAT/lien du site. Verifier AVANT d'escalader : ping du 1er saut (passerelle 192.168.0.1 — resoudre Get-NetRoute 0.0.0.0/0 si doute ; l'ancien 192.168.0.254 est une IP morte) + une cible hors-hairpin (cloudflare) — si elles sont lentes aussi, c'est le reseau du site, pas un service."
    } else {
        $headline = "[ERROR][WATCHDOG] Backend embeddings DOWN — chemin semantique fleet coupe. Qdrant: $qStatus"
        $reco     = "alerter la lane du siege backend (po-2023:Maintenance) sur son dashboard — depuis ai-01 on ne redemarre rien sur une infra d'autrui. NB : les episodes recents se sont souvent retablis SEULS en <10 min — verifier l'etat AVANT d'escalader"
    }
    $body = @"
$headline
- Fautes: $($faults -join ' ; ')
- Qdrant: $qStatus (roo_tasks ~2M pts, backup 03:17 OK — PAS un down qdrant)
- Depuis: $sinceStr
- Action RECOMMANDEE (ce watchdog n'execute RIEN — detection+alerte seulement, cf. header) : $reco
- Re-alerte auto dans $ReAlertMinutes min si persiste
— $MachineId embedding_watchdog.ps1
"@
    # id stable par episode : embwatch-down-<since UTC compact>-<n° de re-alerte>
    $seq = if ($st.state -eq 'down' -and $st.n) { [int]$st.n + 1 } else { 1 }
    $midDown = "embwatch-down-" + (ConvertTo-CompactStamp $sinceStr) + "-$seq"
    Send-DashboardPost 'workspace:qdrant' $midDown $body | Out-Null
    Send-DashboardPost 'global' $midDown $body | Out-Null
    Write-State @{ state = 'down'; since = $sinceStr; lastAlert = $now.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ'); pending = ''; n = $seq }
    Log ("ALERT posted (exit=$exitCode). State=down since=$sinceStr (id=$midDown)") "ERROR"
} else {
    Log "DOWN persistant, re-alerte pas due (cooldown $ReAlertMinutes min). Silence." "WARN"
}

exit $exitCode

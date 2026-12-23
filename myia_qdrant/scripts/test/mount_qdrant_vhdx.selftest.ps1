# mount_qdrant_vhdx.selftest.ps1 -- non-regression du script de montage (host, elevated schtask).
#
# Defauts deja pris par ce script (un par semaine) : CRLF dans les payloads bash (31/10),
# ErrorActionPreference=Stop + stderr natif (03/11), alias /srv masque (02/11, 13/11),
# umount sur sonde sourde (23/11). Ce selftest execute le CODE REEL extrait du fichier
# (jamais une copie) contre un wsl.exe factice, et optionnellement le payload bash en vrai.
#
# Modes :
#   (defaut)          parse + tests unitaires (aucun processus wsl lance pour les unitaires)
#   -Real             + execution REELLE du payload sur l'alias courant (non destructif s'il est sain)
#   -Real -TestRepair + demontage/re-bind REEL de l'alias /srv/qdrant-e dans PID-1 (sans effet
#                     sur le conteneur ; ne pas lancer pendant un compose up)
# -Source <chemin>    teste la copie DEPLOYEE (C:\ProgramData\maint-scripts\...) au lieu du depot
# Exit code = nombre d'echecs. Interpreteur de production = powershell.exe 5.1 : tester les deux.
param([switch]$Real, [switch]$TestRepair, [string]$Source = '')
if ($TestRepair -and -not $Real) { $Real = $true }
$ErrorActionPreference = "Stop"
$src = if ($Source) { $Source } else { (Resolve-Path (Join-Path $PSScriptRoot '..\host\mount_qdrant_vhdx.ps1')).Path }
$probeSrvAlias = '/mnt/d/qdrant/myia_qdrant/scripts/monitoring/probe_srv_alias.sh'
$fail = 0

# --- 1) parse ---
$tokens = $null; $errors = $null
[System.Management.Automation.Language.Parser]::ParseFile($src, [ref]$tokens, [ref]$errors) | Out-Null
Write-Host "[1] parse ($($PSVersionTable.PSVersion)) errors=$($errors.Count)"
foreach ($e in $errors) { Write-Host "    $($e.Message) @ line $($e.Extent.StartLineNumber)"; $fail++ }

# --- 2) payload bash : syntaxe + cas sain REEL ---
$text = Get-Content -Raw -Encoding UTF8 $src
$m = [regex]::Match($text, "(?s)\`$aliasScript = @'\r?\n(.*?)\r?\n'@")
if (-not $m.Success) { Write-Host "[2] here-string aliasScript INTROUVABLE"; exit 1 }
$payload = $m.Groups[1].Value -replace "`r", ""
$b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($payload))
if ($Real) {
    $syn = & wsl.exe -d Ubuntu -u root -- nsenter -t 1 -m -- bash -c "echo $b64 | base64 -d | bash -n && echo SYNTAX_OK" 2>&1
    Write-Host "[2] bash -n : $syn"
    $real = & wsl.exe -d Ubuntu -u root -- nsenter -t 1 -m -- bash -c "echo $b64 | base64 -d | bash" 2>&1
    Write-Host "[2] execution reelle (alias attendu SAIN) : $real"
    if ("$real" -notmatch 'alias-ok:sain') { Write-Host "    FAIL : verdict inattendu"; $fail++ }
    $after = & wsl.exe -d Ubuntu -u root -- nsenter -t 1 -m -- stat -c '%s' /srv/qdrant-e/qdrant_data/storage/.qdrant_vhdx_sentinel 2>&1
    Write-Host "[2] sentinel via alias apres execution : $after"
    if ("$after".Trim() -ne '285') { Write-Host "    FAIL : sentinel != 285"; $fail++ }
}

# --- 2b) chemin de REPARATION en reel : alias demonte dans PID-1 (sans effet sur le conteneur,
# prouve de 18:21Z a 18:55Z), payload, attendu alias-ok:repare ---
if ($TestRepair) {
    $proxyBefore = (& wsl.exe -d Ubuntu -u root -- bash $probeSrvAlias 2>&1 | Out-String).Trim()
    Write-Host "[2b] proxy-alias avant : $proxyBefore"
    & wsl.exe -d Ubuntu -u root -- nsenter -t 1 -m -- umount /srv/qdrant-e 2>&1 | Out-Null
    $gone = (& wsl.exe -d Ubuntu -u root -- nsenter -t 1 -m -- stat -c '%s' /srv/qdrant-e/qdrant_data/storage/.qdrant_vhdx_sentinel 2>&1 | Out-String).Trim()
    Write-Host "[2b] alias PID-1 apres umount manuel : $gone"
    $real2 = & wsl.exe -d Ubuntu -u root -- nsenter -t 1 -m -- bash -c "echo $b64 | base64 -d | bash" 2>&1
    Write-Host "[2b] payload sur alias ABSENT : $real2"
    if ("$real2" -notmatch 'alias-ok:repare') { Write-Host "    FAIL : attendu alias-ok:repare"; $fail++ }
    $after2 = (& wsl.exe -d Ubuntu -u root -- nsenter -t 1 -m -- stat -c '%s' /srv/qdrant-e/qdrant_data/storage/.qdrant_vhdx_sentinel 2>&1 | Out-String).Trim()
    Write-Host "[2b] sentinel via alias apres reparation : $after2"
    if ($after2 -ne '285') { Write-Host "    FAIL : sentinel != 285"; $fail++ }
    $mi = & wsl.exe -d Ubuntu -u root -- nsenter -t 1 -m -- cat /proc/self/mountinfo 2>&1 | Select-String -Pattern 'qdrant-e|/srv'
    Write-Host "[2b] mountinfo PID-1 :"; $mi | ForEach-Object { Write-Host "      $(($_.Line -split ' - ')[0])" }
    $proxyAfter = (& wsl.exe -d Ubuntu -u root -- bash $probeSrvAlias 2>&1 | Out-String).Trim()
    Write-Host "[2b] proxy-alias apres : $proxyAfter"
    if ($proxyAfter -notmatch 'proxy-alias-ok') { Write-Host "    FAIL : alias proxy perdu"; $fail++ }
}

# --- 2c) logique du payload bash de scan proxy (Maintenance #376) : fixture /proc, aucun wsl ---
# Le payload REEL est decode dans un fichier, precede de readlink/nsenter factices, et execute par
# Git Bash sur une arborescence /proc fabriquee. Verifie : filtre docker-desktop-*, dedup par
# namespace, distinction ko (sentinel lue et != 285) / unk (stat en echec), compteur ns=0.
$pm = [regex]::Match($text, "(?s)\`$proxyAliasScript = @'\r?\n(.*?)\r?\n'@")
if (-not $pm.Success) { Write-Host "[2c] here-string proxyAliasScript INTROUVABLE"; exit 1 }
$proxyPayload = $pm.Groups[1].Value -replace "`r", ""
$bashExe = $null
# Ne JAMAIS prendre C:\WINDOWS\system32\bash.exe : c'est le lanceur WSL, il demarrerait une distro
# et ne resout pas les chemins Windows. Ce selftest n'a pas le droit de toucher WSL.
$bashCand = @('C:\Program Files\Git\bin\bash.exe', 'C:\Program Files\Git\usr\bin\bash.exe', 'C:\Program Files (x86)\Git\bin\bash.exe')
$gc = Get-Command bash.exe -ErrorAction SilentlyContinue | Where-Object { $_.Source -notlike '*\system32\*' } | Select-Object -First 1
if ($gc) { $bashCand += $gc.Source }
foreach ($cand in $bashCand) { if ($cand -and (Test-Path $cand)) { $bashExe = $cand; break } }
if (-not $bashExe) {
    Write-Host "[2c] SKIP : bash.exe introuvable -- logique du payload bash NON MESUREE"
} else {
    $fx = 'd:\qdrant\.tmp\m376_scan_fx'
    if ($fx -notlike '*m376_scan_fx') { Write-Host "[2c] chemin de fixture inattendu : $fx"; exit 1 }
    # Nettoyage best-effort : un shell dont le cwd est la fixture verrouille le dossier sous Windows ;
    # les fichiers sont de toute facon reecrits plus bas.
    if (Test-Path $fx) { try { Remove-Item -Recurse -Force $fx -ErrorAction Stop } catch { Write-Host "[2c] fixture existante non supprimable (cwd ouvert ailleurs) -- reecriture en place" } }
    foreach ($p in @(101, 102, 201, 202, 300)) { New-Item -ItemType Directory -Force (Join-Path $fx "proc\$p") | Out-Null }
    $fxU = $fx -replace '\\', '/'
    # Git Bash (MSYS) ne resout pas "d:/..." : il lui faut la forme POSIX "/d/...".
    $fxP = '/' + $fxU.Substring(0, 1).ToLower() + $fxU.Substring(2)
    $harness = @'
set -u
FX="__FX__"
SCEN="${SCEN:-ok}"
# Fixture : 101 et 102 partagent le ns 7001, 201 et 202 le ns 7002, 300 n'est pas un proxy.
readlink() {
  case "$*" in
    __FX__/proc/101/*|__FX__/proc/102/*) echo 'mnt:[7001]' ;;
    __FX__/proc/201/*|__FX__/proc/202/*) echo 'mnt:[7002]' ;;
    *) echo 'mnt:[9999]' ;;
  esac
}
nsenter() {
  nspid="$2"; shift
  case "$*" in
    *bash\ -c*) return 0 ;;
    *stat\ -c\ %s*)
      case "$SCEN" in
        ok)     echo 285 ;;
        repare) if [ -f "$FX/marker.$nspid" ]; then echo 285; else : > "$FX/marker.$nspid"; fi ;;
        ko)     if [ -f "$FX/marker.$nspid" ]; then echo 7;   else : > "$FX/marker.$nspid"; fi ;;
        unk)    if [ -f "$FX/marker.$nspid" ]; then return 1; else : > "$FX/marker.$nspid"; fi ;;
        *)      echo 285 ;;
      esac ;;
    *) return 0 ;;
  esac
}
'@
    $harness = $harness.Replace('__FX__', $fxP)
    $scanSh = Join-Path $fx 'scan.sh'
    # Le payload parcourt /proc/[0-9]* et derive le pid par ${d#/proc/} : on le fait pointer sur la
    # fixture (meme code, autre racine). Le marqueur @ROOT@ evite de re-prefixer le chemin deja pose.
    $fxPayload = $proxyPayload.Replace('${d#/proc/}', '${d#@ROOTPROC@}').Replace('/proc/', "$fxP/proc/").Replace('@ROOTPROC@', "$fxP/proc/")
    [System.IO.File]::WriteAllText($scanSh, ($harness + "`n" + $fxPayload + "`n"), (New-Object System.Text.UTF8Encoding($false)))
    function Set-Comms([string]$mode) {
        $map = if ($mode -eq 'proxy') { @{ '101' = 'docker-desktop'; '102' = 'docker-desktop-proxy'; '201' = 'docker-desktop'; '202' = 'docker-desktop-guest'; '300' = 'bash' } } else { @{ '101' = 'bash'; '102' = 'bash'; '201' = 'bash'; '202' = 'bash'; '300' = 'bash' } }
        foreach ($k in $map.Keys) { [System.IO.File]::WriteAllText((Join-Path $fx "proc\$k\comm"), $map[$k], (New-Object System.Text.UTF8Encoding($false))) }
    }
    $scenCases = @(
        @{ S = 'ok';     Exp = 'ns=2 ok=2 fixed=0 ko=0 unk=0'; Note = 'les 2 ns uniques resolvent (dedup 4 pids -> 2 ns)' },
        @{ S = 'repare'; Exp = 'ns=2 ok=0 fixed=2 ko=0 unk=0'; Note = 'alias mort dans les 2 ns -> re-bind -> fixed' },
        @{ S = 'ko';     Exp = 'ns=2 ok=0 fixed=0 ko=2 unk=0'; Note = 'sentinel LUE != 285 apres reparation -> preuve negative' },
        @{ S = 'unk';    Exp = 'ns=2 ok=0 fixed=0 ko=0 unk=2'; Note = 'stat en echec -> non mesure, jamais OK' },
        @{ S = 'aucun';  Exp = 'ns=0 ok=0 fixed=0 ko=0 unk=0'; Note = 'aucun ns docker-desktop -> angle mort explicite' }
    )
    foreach ($c in $scenCases) {
        Get-ChildItem $fx -Filter 'marker.*' -ErrorAction SilentlyContinue | Remove-Item
        Set-Comms $(if ($c.S -eq 'aucun') { 'aucun' } else { 'proxy' })
        $env:SCEN = $c.S
        $out = (& $bashExe "$fxP/scan.sh" 2>&1 | Out-String)
        $verdict = (($out -split "`r?`n") | Where-Object { $_ -match '^proxy-alias-scan-done:' } | Select-Object -First 1)
        $ok = $verdict -and ($verdict.Trim() -eq "proxy-alias-scan-done:$($c.Exp)")
        Write-Host ("[2c] scenario {0,-6} -> {1} ({2})" -f $c.S, $(if ($verdict) { $verdict.Trim() } else { '(aucune ligne de verdict)' }), $c.Note)
        if (-not $ok) { $fail++; Write-Host "    FAIL (attendu proxy-alias-scan-done:$($c.Exp))"; ($out -split "`r?`n") | ForEach-Object { Write-Host "      $_" } }
    }
    Remove-Item Env:\SCEN -ErrorAction SilentlyContinue
}

# --- 2d) probe_srv_alias.sh (D6, panne du 12/12/2026) : hors root = NON MESURE, jamais DEAD ---
# Le script REEL est execute par Git Bash (aucun wsl, aucun nsenter reel) :
#   (a) tel quel, non root (uid MSYS != 0) => verdict distinct NOT-MEASURED-NEED-ROOT, exit 3,
#       AUCUNE ligne proxy-alias-*/NO-PROXY-NS-FOUND (avant : faux "alias mort" sur alias sain) ;
#   (b) racine /proc reecrite sur la fixture de [2c] + id() factice rendant 0 => les verdicts
#       existants sont inchanges : ok / DEAD / NO-PROXY-NS-FOUND.
$probeSh = (Resolve-Path (Join-Path $PSScriptRoot '..\monitoring\probe_srv_alias.sh')).Path
$probeTxt = [IO.File]::ReadAllText($probeSh)
if ($probeTxt -match "`r") { Write-Host "[2d] FAIL : probe_srv_alias.sh contient des CR (CRLF) -- la charge bash serait empoisonnee"; $fail++ }
if (-not $bashExe -or -not $fx) {
    Write-Host "[2d] SKIP : bash.exe ou fixture [2c] indisponible -- probe_srv_alias.sh NON MESURE"
} else {
    $probeU = $probeSh -replace '\\', '/'
    $probeP = '/' + $probeU.Substring(0, 1).ToLower() + $probeU.Substring(2)
    # (a) tel quel, non root
    $outA = & $bashExe "$probeP" 2>&1 | Out-String
    $rcA = $LASTEXITCODE
    $okA = ($rcA -eq 3) -and ($outA -match 'NOT-MEASURED-NEED-ROOT') -and ($outA -notmatch 'proxy-alias-(ok|DEAD)|NO-PROXY-NS-FOUND')
    Write-Host ("[2d] non-root : exit={0} sortie='{1}' -> {2}" -f $rcA, $outA.Trim(), $(if ($okA) { 'PASS' } else { 'FAIL' }))
    if (-not $okA) { $fail++ }
    # (b) logique root : la meme source, racine /proc sur la fixture, id() factice a 0
    $h2 = @'
id() { echo 0; }
nsenter() {
  case "$*" in
    *stat*) case "$SCEN" in ok) echo 285 ;; dead) echo 7 ;; unk) return 1 ;; esac ;;
    *) return 0 ;;
  esac
}
'@
    $probeFx = $probeTxt.Replace('/proc/', "$fxP/proc/")
    $probeFxSh = Join-Path $fx 'probe_srv_fx.sh'
    [System.IO.File]::WriteAllText($probeFxSh, ($h2 + "`n" + $probeFx + "`n"), (New-Object System.Text.UTF8Encoding($false)))
    $p2cases = @(
        @{ S = 'ok';   Comms = 'proxy'; Exp = 'proxy-alias-ok:pid=';                 No = 'DEAD|NO-PROXY-NS-FOUND'; Note = 'alias sain dans le ns proxy => proxy-alias-ok x4, sentinel=285' },
        @{ S = 'dead'; Comms = 'proxy'; Exp = "proxy-alias-DEAD:pid=.*sentinel='7'"; No = 'proxy-alias-ok:';        Note = 'sentinel lu 7 != 285 => proxy-alias-DEAD (verdict inchange)' },
        @{ S = 'ok';   Comms = 'aucun'; Exp = 'NO-PROXY-NS-FOUND';                   No = 'proxy-alias-(ok|DEAD)';  Note = 'aucun processus docker-desktop => NO-PROXY-NS-FOUND (verdict inchange)' }
    )
    foreach ($c in $p2cases) {
        Set-Comms $c.Comms
        $env:SCEN = $c.S
        $out2 = (& $bashExe "$fxP/probe_srv_fx.sh" 2>&1 | Out-String)
        $ok2 = ($out2 -match $c.Exp) -and ($out2 -notmatch $c.No) -and ($out2 -notmatch 'NOT-MEASURED-NEED-ROOT')
        if ($c.Exp -eq 'proxy-alias-ok:pid=') { $ok2 = $ok2 -and (@(($out2 -split "`r?`n") | Where-Object { $_ -match '^proxy-alias-ok:pid=\S+ sentinel=285$' }).Count -eq 4) }
        Write-Host ("[2d] root {0,-5} comms={1,-5} -> {2} ({3})" -f $c.S, $c.Comms, $(if ($ok2) { 'PASS' } else { 'FAIL' }), $c.Note)
        if (-not $ok2) { $fail++; ($out2 -split "`r?`n") | ForEach-Object { Write-Host "      $_" } }
    }
    Remove-Item Env:\SCEN -ErrorAction SilentlyContinue
}

# --- 3) tests unitaires du code PS reel ---
# D3 (12/12) : le bloc est devenu la fonction Repair-Pid1Alias (appelee en Phase 4b, rejouee en Phase 6).
$startMark = 'function Repair-Pid1Alias {'
$endMark = '# --- Phase 5:'
$s = $text.IndexOf($startMark); $e = $text.IndexOf($endMark)
if ($s -lt 0 -or $e -lt 0) { Write-Host "[3] marqueurs de bloc INTROUVABLES"; exit 1 }
$block = $text.Substring($s, $e - $s)

function Log { param($msg, $lvl = 'INFO') $script:Logs += "[$lvl] $msg" }
$script:Mode = ''
$script:Calls = 0
function wsl.exe {
    # factice : simule wsl.exe selon $script:Mode ; ne lance AUCUN processus
    $script:Calls++
    $global:LASTEXITCODE = -1
    switch ($script:Mode) {
        'sain'    { $global:LASTEXITCODE = 0; 'alias-ok:sain' }
        'repare'  { $global:LASTEXITCODE = 0; 'alias-ok:repare' }
        'ko'      { $global:LASTEXITCODE = 0; 'alias-ko:0' }
        # Maintenance #376 : un ko n'arrete PAS la boucle, la tentative suivante repare.
        'ko1'     { if ($script:Calls -eq 1) { $global:LASTEXITCODE = 0; 'alias-ko:0' } else { $global:LASTEXITCODE = 0; 'alias-ok:repare' } }
        'sourd'   { }                                   # sortie vide, rc -1 (0x8007274c)
        'flaky'   { if ($script:Calls -eq 1) { } else { $global:LASTEXITCODE = 0; 'alias-ok:sain' } }
        'bruit'   { $global:LASTEXITCODE = -1; 'Une tentative de connexion a echoue'; ''; 'alias-ok:sain' }
    }
}
$Distro = 'Ubuntu'; $aliasPoint = '/srv/qdrant-e'; $MountPoint = '/mnt/qdrant-e'
$cases = @(
    @{ Mode = 'sain';   ExpCalls = 1; ExpLvl = 'OK';   ExpTxt = 'sain';          ExpKo = $false; ExpVrf = $true  },
    @{ Mode = 'repare'; ExpCalls = 1; ExpLvl = 'OK';   ExpTxt = 'repare';        ExpKo = $false; ExpVrf = $true  },
    @{ Mode = 'ko';     ExpCalls = 3; ExpLvl = 'ERR';  ExpTxt = 'NON VERIFIE';   ExpKo = $true;  ExpVrf = $false },
    @{ Mode = 'ko1';    ExpCalls = 2; ExpLvl = 'OK';   ExpTxt = 'repare';        ExpKo = $false; ExpVrf = $true  },
    @{ Mode = 'sourd';  ExpCalls = 3; ExpLvl = 'WARN'; ExpTxt = 'sonde sourde';  ExpKo = $false; ExpVrf = $false },
    @{ Mode = 'flaky';  ExpCalls = 2; ExpLvl = 'OK';   ExpTxt = 'sain';          ExpKo = $false; ExpVrf = $true  },
    @{ Mode = 'bruit';  ExpCalls = 1; ExpLvl = 'OK';   ExpTxt = 'sain';          ExpKo = $false; ExpVrf = $true  }
)
foreach ($c in $cases) {
    $script:Mode = $c.Mode; $script:Calls = 0; $script:Logs = @()
    $script:AliasKo = $false; $script:AliasKoDetail = ""; $script:AliasVerified = $false
    Invoke-Expression $block
    $last = $script:Logs | Select-Object -Last 1
    $ok = ($script:Calls -eq $c.ExpCalls) -and $last.StartsWith("[$($c.ExpLvl)]") -and ($last -like "*$($c.ExpTxt)*") -and ($script:AliasKo -eq $c.ExpKo) -and ($script:AliasVerified -eq $c.ExpVrf)
    Write-Host ("[3] cas {0,-7} appels={1} ko={2} verified={3} -> {4}" -f $c.Mode, $script:Calls, $script:AliasKo, $script:AliasVerified, $last)
    if (-not $ok) { Write-Host "    FAIL (attendu appels=$($c.ExpCalls), [$($c.ExpLvl)] *$($c.ExpTxt)*, ko=$($c.ExpKo), verified=$($c.ExpVrf))"; $fail++ }
}
# --- 3b) rejeu (D3, panne du 12/12/2026) : Repair-Pid1Alias -Replay, code REEL -- wsl.exe factice ---
# La Phase 6 rejoue la reparation quand Docker est pret. Un rejeu SOURD ne change RIEN (le verdict
# de la Phase 4b est conserve, positif comme negatif) ; un rejeu OK efface une preuve negative
# devenue perimee ; un rejeu KO en pose une (exit 11 par la Phase 6).
$r3cases = @(
    @{ Id = 'R1'; First = 'ko';    Replay = 'repare'; ExpKo = $false; ExpVrf = $true;  ExpCalls = 1; ExpLvl = 'OK';   ExpTxt = 'Rejeu Alias';  Note = 'preuve negative puis rejeu OK => KO efface, alias verifie' },
    @{ Id = 'R2'; First = 'sourd'; Replay = 'sain';   ExpKo = $false; ExpVrf = $true;  ExpCalls = 1; ExpLvl = 'OK';   ExpTxt = 'Rejeu Alias';  Note = 'sonde sourde puis rejeu OK => verifie' },
    @{ Id = 'R3'; First = 'ko';    Replay = 'sourd';  ExpKo = $true;  ExpVrf = $false; ExpCalls = 3; ExpLvl = 'WARN'; ExpTxt = 'conserve';    Note = 'preuve negative puis rejeu SOURD => KO conserve (sonde muette n efface rien)' },
    @{ Id = 'R4'; First = 'sain';  Replay = 'ko';     ExpKo = $true;  ExpVrf = $false; ExpCalls = 3; ExpLvl = 'ERR';  ExpTxt = 'Rejeu Alias';  Note = 'verifie puis rejeu KO => KO pose, verifie remis a faux' },
    @{ Id = 'R5'; First = 'sourd'; Replay = 'sourd';  ExpKo = $false; ExpVrf = $false; ExpCalls = 3; ExpLvl = 'WARN'; ExpTxt = 'conserve';    Note = 'sourd puis rejeu SOURD => toujours non mesure (ni ok ni ko)' }
)
foreach ($c in $r3cases) {
    $script:Mode = $c.First; $script:Calls = 0; $script:Logs = @()
    $script:AliasKo = $false; $script:AliasKoDetail = ""; $script:AliasVerified = $false
    Invoke-Expression $block
    $script:Mode = $c.Replay; $script:Calls = 0
    Repair-Pid1Alias -Replay
    $last = $script:Logs | Select-Object -Last 1
    $ok = ($script:Calls -eq $c.ExpCalls) -and $last.StartsWith("[$($c.ExpLvl)]") -and ($last -like "*$($c.ExpTxt)*") -and ($script:AliasKo -eq $c.ExpKo) -and ($script:AliasVerified -eq $c.ExpVrf)
    # le detail d'un KO efface est vide ; un KO garde le prefixe PID-1
    if (-not $c.ExpKo -and $script:AliasKoDetail -ne "") { $ok = $false }
    if ($c.ExpKo -and -not ($script:AliasKoDetail -like 'PID-1 :*')) { $ok = $false }
    if ($c.Replay -eq 'ko' -and -not ($script:AliasKoDetail -like '*rejeu*')) { $ok = $false }
    Write-Host ("[3b] cas {0,-3} {1,-5} -> rejeu {2,-6} appels={3} ko={4} verified={5} detail='{6}' -> {7} ({8})" -f $c.Id, $c.First, $c.Replay, $script:Calls, $script:AliasKo, $script:AliasVerified, $script:AliasKoDetail, $(if ($ok) { 'PASS' } else { 'FAIL' }), $c.Note)
    if (-not $ok) { $fail++; $script:Logs | ForEach-Object { Write-Host "      $_" } }
}
# --- 4) Phase 4 : label illisible => AUCUN umount (code PS reel extrait) ---
$p4s = $text.IndexOf('$mountInfo = & wsl.exe'); $p4e = $text.IndexOf('if ($needMount) {')
if ($p4s -lt 0 -or $p4e -lt 0) { Write-Host "[4] marqueurs Phase 4 INTROUVABLES"; exit 1 }
$p4 = $text.Substring($p4s, $p4e - $p4s)
$Label = 'qdrant-e'
$script:Umount = 0
function wsl.exe {
    $a = ($args -join ' ')
    $global:LASTEXITCODE = 0
    if ($a -match 'findmnt') { '/dev/sdd' }
    elseif ($a -match 'blkid') { if ($script:Mode -eq 'vide') { '' } else { $script:Mode } }
    elseif ($a -match 'umount') { $script:Umount++; 'UMOUNT-EXECUTE' }
}
$p4cases = @(
    @{ Mode = 'qdrant-e'; ExpUmount = 0; ExpNeed = $false; ExpTxt = 'deja monte' },
    @{ Mode = 'vide';    ExpUmount = 0; ExpNeed = $false; ExpTxt = 'sonde sourde' },
    @{ Mode = 'autre';   ExpUmount = 1; ExpNeed = $true;  ExpTxt = 'umount + remount' }
)
foreach ($c in $p4cases) {
    $script:Mode = $c.Mode; $script:Umount = 0; $script:Logs = @()
    Invoke-Expression $p4
    $last = $script:Logs | Select-Object -Last 1
    $ok = ($script:Umount -eq $c.ExpUmount) -and ($needMount -eq $c.ExpNeed) -and ($last -like "*$($c.ExpTxt)*")
    Write-Host ("[4] label={0,-9} umount appele={1} needMount={2} -> {3}" -f "'$($c.Mode)'", $script:Umount, $needMount, $last)
    if (-not $ok) { Write-Host "    FAIL (attendu umount=$($c.ExpUmount), needMount=$($c.ExpNeed), *$($c.ExpTxt)*)"; $fail++ }
}
# --- 5) Phase 6 : decision de restart fail-closed (Maintenance #380) ---
# Code REEL extrait (bloc "Preuve par le chemin Docker"), docker.exe factice, aucun compose.
$p6s = $text.IndexOf('# --- Preuve par le chemin Docker')
$p6e = $text.IndexOf('# Force restart pour rafraichir bind-mount cache')
if ($p6s -lt 0 -or $p6e -lt 0) { Write-Host "[5] marqueurs Phase 6 INTROUVABLES"; exit 1 }
$p6 = $text.Substring($p6s, $p6e - $p6s) -replace '(?m)^(\s*)exit (\d+)\s*$', '$1throw "EXIT:$2"'
function NotifyEvent { param([int]$EventId, [string]$Type = 'ERROR', [string]$Message) }
function FailExit { param([int]$Code, [int]$EventId, [string]$Message) $script:Logs += "[ERROR] $Message"; throw "EXIT:$Code" }
function docker.exe {
    $a = ($args -join ' ')
    if ($a -match 'State.Running') {
        switch ($script:Mode) {
            'absent'     { $global:LASTEXITCODE = 1; 'Error: No such object: qdrant_production'; return }
            'stopped'    { $global:LASTEXITCODE = 0; 'false'; return }
            'bad-engine' { $global:LASTEXITCODE = 1; 'Cannot connect to the Docker daemon'; return }
            default      { $global:LASTEXITCODE = 0; 'true'; return }
        }
    }
    if ($a -match 'State.Health.Status') { $global:LASTEXITCODE = 0; 'healthy'; return }
    if ($a -match 'wc -l') {
        if ($script:Mode -eq 'bad-exec') { $global:LASTEXITCODE = 1; 'Error response from daemon: exec failed'; return }
        $global:LASTEXITCODE = 0; $script:Coll; return
    }
    $global:LASTEXITCODE = 0
}
$p6cases = @(
    @{ Id = 'C';  Mode = 'bad-engine'; Coll = ''; Alias = $false; Ko = $false; Exit = 10; Note = 'moteur injoignable => refus, AUCUN compose' },
    @{ Id = 'D';  Mode = 'bad-exec';   Coll = ''; Alias = $false; Ko = $false; Exit = 10; Note = 'healthy + docker exec en echec => refus, AUCUN compose' },
    @{ Id = 'D2'; Mode = 'bad-exec';   Coll = ''; Alias = $true;  Ko = $false; Exit = 0;  Note = 'idem MAIS sentinel alias lu 285 => store prouve, exit 0 sans geste' },
    @{ Id = 'D3'; Mode = 'bad-exec';   Coll = ''; Alias = $false; Ko = $false; Exit = 10; Note = 'idem sans preuve => exit 10' },
    @{ Id = 'D5'; Mode = 'bad-exec';   Coll = ''; Alias = $false; Ko = $true;  Exit = 11; Note = '#376 : alias PROUVE KO => exit 11 (preuve negative avant non-mesure)' },
    @{ Id = 'F';  Mode = 'absent';     Coll = ''; Alias = $false; Ko = $false; Exit = 0;  Note = 'conteneur supprime => compose up voulu (chemin restart atteint)' },
    @{ Id = 'F2'; Mode = 'stopped';    Coll = ''; Alias = $false; Ko = $false; Exit = 0;  Note = 'conteneur arrete => compose up voulu' },
    @{ Id = 'G';  Mode = 'healthy';    Coll = '118'; Alias = $true;  Ko = $false; Exit = 0; Note = '#376 : healthy + 118 + alias verifie => idempotent, exit 0' },
    @{ Id = 'G2'; Mode = 'healthy';    Coll = '118'; Alias = $false; Ko = $false; Exit = 10; Note = '#376 : healthy + 118 SANS preuve d.alias => exit 10, pas de sortie OK' },
    @{ Id = 'G3'; Mode = 'healthy';    Coll = '118'; Alias = $false; Ko = $true;  Exit = 11; Note = '#376 : healthy + 118 + alias prouve KO => exit 11' },
    @{ Id = 'G4'; Mode = 'healthy';    Coll = '118'; Alias = $true;  Ko = $true;  Exit = 11; Note = '#376 : KO l.emporte sur la preuve positive du scan' },
    @{ Id = 'H';  Mode = 'healthy';    Coll = '3';   Alias = $false; Ko = $false; Exit = 0;  Note = 'healthy + compteur LU 3 => preuve positive, recreate voulu' },
    @{ Id = 'H2'; Mode = 'healthy';    Coll = '3';   Alias = $false; Ko = $true;  Exit = 0;  Note = '#376 : un alias KO ne bloque PAS la remise en route (porte sentinel)' },
    @{ Id = 'I';  Mode = 'healthy';    Coll = '';    Alias = $false; Ko = $false; Exit = 10; Note = 'compteur VIDE (aucun chiffre) => non mesure, refus' },
    @{ Id = 'I2'; Mode = 'healthy';    Coll = '';    Alias = $false; Ko = $true;  Exit = 11; Note = '#376 : compteur vide + alias prouve KO => exit 11' }
)
foreach ($c in $p6cases) {
    $script:Mode = $c.Mode; $script:Coll = $c.Coll; $script:Logs = @()
    $AliasVerified = $c.Alias
    $script:AliasKo = $c.Ko; $script:AliasKoDetail = $(if ($c.Ko) { 'test : preuve negative' } else { '' })
    $rc = 0; $err = ''
    try { & ([ScriptBlock]::Create($p6)) } catch { $err = $_.Exception.Message; if ($err -match '^EXIT:(\d+)$') { $rc = [int]$matches[1] } else { $rc = -99 } }
    $recreate = ($script:Logs -match 'compose up voulu|recreate voulu|preuve positive d.un mauvais store').Count -gt 0
    $expRecreate = $c.Id -match '^F|^H'
    $ok = ($rc -eq $c.Exit) -and ($recreate -eq $expRecreate)
    Write-Host ("[5] cas {0,-3} exit={1,3} recreate={2} -> {3} ({4})" -f $c.Id, $rc, $recreate, $(if ($ok) { 'PASS' } else { 'FAIL' }), $c.Note)
    if (-not $ok) { $fail++; Write-Host "    erreur: $err"; $script:Logs | ForEach-Object { Write-Host "      $_" } }
}
# --- 6) Phase 6 : verdict du scan de namespaces proxy (Maintenance #376) ---
# Code REEL extrait, wsl.exe factice qui rend la sortie du payload ; aucun nsenter lance.
$p6bs = $text.IndexOf('$proxyAliasOut = & wsl.exe')
$p6be = $text.IndexOf('if (-not (Test-Path $ComposePath)) {')
if ($p6bs -lt 0 -or $p6be -lt 0) { Write-Host "[6] marqueurs du verdict proxy INTROUVABLES"; exit 1 }
$p6b = $text.Substring($p6bs, $p6be - $p6bs)
$proxyAliasB64 = ''
function wsl.exe { $global:LASTEXITCODE = 0; $script:ScanOut }
$scanCases = @(
    @{ Id = 'all-ok'; Out = @('proxy-alias-ok:pid=2244 ns=mnt:[4026532221]', 'proxy-alias-scan-done:ns=2 ok=2 fixed=0 ko=0 unk=0'); Vrf = $true;  Ko = $false; Lvl = 'OK';   Txt = 'preuve positive' },
    @{ Id = 'fixed';  Out = @('proxy-alias:pid=1 ns=mnt:[1] avant='' apres=''285''', 'proxy-alias-scan-done:ns=2 ok=0 fixed=2 ko=0 unk=0');  Vrf = $true;  Ko = $false; Lvl = 'OK';   Txt = 'preuve positive' },
    @{ Id = 'ko';     Out = @('proxy-alias-ko:pid=9 ns=mnt:[9] apres=''7''', 'proxy-alias-scan-done:ns=2 ok=1 fixed=0 ko=1 unk=0');         Vrf = $false; Ko = $true;  Lvl = 'ERR';  Txt = 'preuve negative' },
    @{ Id = 'ns0';    Out = @('proxy-alias-scan-done:ns=0 ok=0 fixed=0 ko=0 unk=0');                                              Vrf = $false; Ko = $false; Lvl = 'WARN'; Txt = 'angle mort' },
    @{ Id = 'unk';    Out = @('proxy-alias-unk:pid=7 ns=mnt:[7] (stat rc=1 : non mesure)', 'proxy-alias-scan-done:ns=1 ok=0 fixed=0 ko=0 unk=1'); Vrf = $false; Ko = $false; Lvl = 'WARN'; Txt = 'pas une preuve' },
    @{ Id = 'aucune'; Out = @();                                                                                             Vrf = $false; Ko = $false; Lvl = 'WARN'; Txt = 'NON MESURE' }
)
foreach ($c in $scanCases) {
    $script:ScanOut = $c.Out; $script:Logs = @()
    $script:AliasVerified = $false; $script:AliasKo = $false; $script:AliasKoDetail = ''
    Invoke-Expression $p6b
    $last = $script:Logs | Select-Object -Last 1
    $ok = ($script:AliasVerified -eq $c.Vrf) -and ($script:AliasKo -eq $c.Ko) -and $last.StartsWith("[$($c.Lvl)]") -and ($last -like "*$($c.Txt)*")
    Write-Host ("[6] cas {0,-7} verified={1} ko={2} -> {3}" -f $c.Id, $script:AliasVerified, $script:AliasKo, $last)
    if (-not $ok) { $fail++; Write-Host "    FAIL (attendu verified=$($c.Vrf), ko=$($c.Ko), [$($c.Lvl)] *$($c.Txt)*)" }
}

# --- 7) sortie finale post-restart : un alias KO est signale meme quand le conteneur est sain ---
$m7 = [regex]::Match($text, '(?s)(if \(\$healthy\) \{\r?\n.*?container ne demarre pas correctement\."\r?\n\})')
if (-not $m7.Success) { Write-Host "[7] bloc final post-restart INTROUVABLE"; exit 1 }
$p7 = $m7.Groups[1].Value -replace '(?m)^(\s*)exit (\d+)\s*$', '$1throw "EXIT:$2"'
$healthy = $true
$finCases = @(
    @{ Id = 'J';  Ko = $false; Exit = 0;  Lvl = 'OK' },
    @{ Id = 'J2'; Ko = $true;  Exit = 11; Lvl = 'ERROR' }
)
foreach ($c in $finCases) {
    $script:Logs = @(); $script:AliasKo = $c.Ko; $script:AliasKoDetail = $(if ($c.Ko) { 'PID-1 : alias-ko:0 apres 3 tentative(s)' } else { '' })
    $rc = 0; $err = ''
    try { & ([ScriptBlock]::Create($p7)) } catch { $err = $_.Exception.Message; if ($err -match '^EXIT:(\d+)$') { $rc = [int]$matches[1] } else { $rc = -99 } }
    $last = $script:Logs | Select-Object -Last 1
    $ok = ($rc -eq $c.Exit) -and $last.StartsWith("[$($c.Lvl)]")
    Write-Host ("[7] cas {0,-3} exit={1,3} ko={2} -> {3}" -f $c.Id, $rc, $c.Ko, $last)
    if (-not $ok) { $fail++; Write-Host "    FAIL (attendu exit=$($c.Exit), [$($c.Lvl)])"; $script:Logs | ForEach-Object { Write-Host "      $_" } }
}
# --- 8) Phase 6 : attente Docker (D1, panne du 12/12) -- code REEL extrait, sondes factices ---
# Avant : budget compte en iterations (180 x 2 s + sondes = 9 min 12 s reelles, annoncees "apres
# 180s"), un seul essai, et exit 7 SANS compose des qu'une condition secondaire manquait -- alors
# que le moteur Docker repondait (03:08:53 -> 03:15:39). Start-Sleep, Test-Path, docker.exe et
# wsl.exe sont factices et LOCAUX au bloc ci-dessous ; la boucle tourne sur le chronometre REEL
# avec des fenetres de 0,3 s. Verifie : budget reel, reessai, moteur joignable => compose TENTE
# (aucun exit 7), moteur injoignable => exit 7 portant l'etat des trois conditions.
$p8s = $text.IndexOf('$dockerReady = $false')
$p8e = $text.IndexOf('# --- Phase 4b, rejeu')
if ($p8s -lt 0 -or $p8e -lt 0 -or $p8e -le $p8s) { Write-Host "[8] marqueurs de l attente Docker INTROUVABLES"; exit 1 }
$p8 = $text.Substring($p8s, $p8e - $p8s)
# [8b] D3 : ordre statique dans le fichier -- definition < attente Docker < rejeu unique < scan proxy.
$posDef = $text.IndexOf('function Repair-Pid1Alias {')
$posWait = $text.IndexOf('$dockerReady = $false')
$posReplay = $text.IndexOf('Repair-Pid1Alias -Replay')
$posScan = $text.IndexOf('$proxyAliasOut = & wsl.exe')
$nReplay = ([regex]::Matches($text, 'Repair-Pid1Alias -Replay')).Count
$nCall = ([regex]::Matches($text, '(?m)^Repair-Pid1Alias\s*$')).Count
$orderOk = ($posDef -ge 0) -and ($posDef -lt $posWait) -and ($posWait -lt $posReplay) -and ($posReplay -lt $posScan) -and ($nReplay -eq 1) -and ($nCall -eq 1)
Write-Host ("[8b] ordre statique : definition={0} attente={1} rejeu={2} scan-proxy={3} n_rejeu={4} n_appel={5} -> {6}" -f $posDef, $posWait, $posReplay, $posScan, $nReplay, $nCall, $(if ($orderOk) { 'PASS' } else { 'FAIL' }))
if (-not $orderOk) { $fail++ }
& {
    $Distro = 'Ubuntu'
    $DockerWaitSec = 0.3; $DockerRetrySec = 0.3      # fenetres reelles de 0,3 s au lieu de 180 s + 60 s
    function Start-Sleep { param($Seconds) $script:Sleeps++ }
    function Test-Path { [CmdletBinding()] param([string]$Path) [bool]$script:UncOk }
    # Le moteur repond a partir de la fenetre $script:EngineFromPass (9 = jamais).
    function docker.exe { $global:LASTEXITCODE = $(if ($script:EngineFromPass -le $pass) { 0 } else { 1 }) }
    function wsl.exe { $global:LASTEXITCODE = $(if ($script:SockOk) { 0 } else { 1 }) }
    function Log { param($msg, $lvl = 'INFO') $script:Logs8 += "[$lvl] $msg" }
    function FailExit { param([int]$Code, [int]$EventId, [string]$Message) $script:Logs8 += "[ERROR] $Message"; throw "EXIT:$Code" }
    $p8cases = @(
        @{ Id = 'P'; FromPass = 1; Unc = $true;  Sock = $true;  Exit = 0; Passes = 1; Lvl = 'INFO';  Txt = 'ready';            Note = 'les 3 conditions des la 1re fenetre => pret, 1 passe' },
        @{ Id = 'X'; FromPass = 1; Unc = $false; Sock = $true;  Exit = 0; Passes = 2; Lvl = 'WARN';  Txt = 'compose est TENTE'; Note = '12/12 : moteur OK, proxy UNC jamais pret => reessai puis compose TENTE, aucun exit 7' },
        @{ Id = 'S'; FromPass = 1; Unc = $true;  Sock = $false; Exit = 0; Passes = 2; Lvl = 'WARN';  Txt = 'compose est TENTE'; Note = 'idem, socket bind-mount jamais prete' },
        @{ Id = 'Z'; FromPass = 9; Unc = $true;  Sock = $true;  Exit = 7; Passes = 2; Lvl = 'ERROR'; Txt = 'moteur=KO';         Note = 'moteur jamais joignable => exit 7 APRES le reessai, etat des conditions dans le message' },
        @{ Id = 'R'; FromPass = 2; Unc = $true;  Sock = $true;  Exit = 0; Passes = 2; Lvl = 'INFO';  Txt = 'ready';            Note = 'reessai : moteur muet en fenetre 1, pret en fenetre 2' }
    )
    foreach ($c in $p8cases) {
        $script:EngineFromPass = $c.FromPass; $script:UncOk = $c.Unc; $script:SockOk = $c.Sock
        $script:Logs8 = @(); $script:Sleeps = 0
        $rc = 0; $err = ''
        try { . ([ScriptBlock]::Create($p8)) } catch { $err = $_.Exception.Message; if ($err -match '^EXIT:(\d+)$') { $rc = [int]$matches[1] } else { $rc = -99 } }
        $last = $script:Logs8 | Select-Object -Last 1
        $ok = ($rc -eq $c.Exit) -and ($dockerPasses -eq $c.Passes) -and $last.StartsWith("[$($c.Lvl)]") -and ($last -like "*$($c.Txt)*")
        # un parcours de 2 fenetres laisse la trace de la 1re fenetre epuisee
        if ($rc -eq 0 -and $c.Passes -gt 1 -and (($script:Logs8 -join ' ') -notmatch 'fenetre 1/2 epuisee')) { $ok = $false }
        Write-Host ("[8] cas {0,-2} exit={1,3} passes={2} -> {3} ({4})" -f $c.Id, $rc, $dockerPasses, $(if ($ok) { 'PASS' } else { 'FAIL' }), $c.Note)
        if (-not $ok) { $script:fail++; Write-Host "    FAIL (attendu exit=$($c.Exit), passes=$($c.Passes), [$($c.Lvl)] *$($c.Txt)*) erreur: $err" }
        $script:Logs8 | ForEach-Object { Write-Host "      $_" }
    }
}
Write-Host "RESULTAT : $(if ($fail -eq 0) { 'TOUT PASS' } else { "$fail ECHEC(S)" })"
exit $fail

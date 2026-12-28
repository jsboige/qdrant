---
name: qdrant-sweep
description: Sweep de surveillance 6h de la lane myia-ai-01:qdrant — healthz, point-count (floor 1.5M), montage VHDX + sentinel anti-split-brain, backup du jour, watchdogs, chemin sémantique (preuve par inférence réelle, mandat user 02/09), IP dynamique, inbox, puis synthèse [DONE] sur workspace-qdrant. À invoquer à chaque cycle de veille (cron 6h) ou manuellement.
---

# Sweep surveillance qdrant (lane myia-ai-01:qdrant)

Cadence : 6h (01:15 / 07:15 / 13:15 / 19:15). Durée typique ~5 min. Tout est en lecture, sauf les posts dashboard. Ne JAMAIS échoer de valeur de clé (longueurs uniquement).

## 1. Sondes locales (script canonique)

```powershell
& d:\qdrant\myia_qdrant\scripts\monitoring\qdrant_lane_sweep.ps1
```

Attendu : healthz ×3 = 200 · points roo_tasks_semantic_index > 1.5M · montage `/dev/sdX` avec `LABEL=qdrant-e` · `qdrant_production Up ... (healthy)` · `dns_qdrant` = `public_ip4`.

## 2. Sentinel anti-split-brain (chemin RÉEL, namespace PID-1)

Via Bash — **obligatoirement `MSYS_NO_PATHCONV=1`** (sinon Git Bash détourne `/mnt/...` vers `C:/Program Files/Git/mnt/...` et la sonde échoue à tort) :

```bash
MSYS_NO_PATHCONV=1 wsl -u root -- nsenter -t 1 -m -- ls -la /mnt/qdrant-e/qdrant_data/storage/.qdrant_vhdx_sentinel
```

Attendu : 285 o. PAS une session `wsl` fraîche (elle ne voit pas le namespace PID-1). Le sentinel vit SOUS `qdrant_data/storage/`, pas à la racine du montage.

**Alias `/srv/qdrant-e` (ajouté 02/11 — incident du jour : alias mort ~silencieux, tout `compose up` futur aurait trébuché sur la porte sentinel)** : vérifier AUSSI que le sentinel résout **à travers l'alias**, dans le ns PID-1 **et** dans le ns du proxy Docker Desktop (pid = `cat /proc/*/comm` → `docker-desktop-`) — le compose overlay pathfix bind via `\\wsl.localhost\Ubuntu\srv\qdrant-e\...` :

```bash
MSYS_NO_PATHCONV=1 wsl -u root -- nsenter -t 1 -m -- stat -c '%s' /srv/qdrant-e/qdrant_data/storage/.qdrant_vhdx_sentinel
```

Attendu : 285. Si absent : alias mort → le réparer (bind + make-shared, idempotent, cf. bloc Phase-4b de `mount_qdrant_vhdx.ps1`) :

```bash
MSYS_NO_PATHCONV=1 wsl -u root -- nsenter -t 1 -m -- bash -c 'mountpoint -q /srv/qdrant-e || mount --bind /mnt/qdrant-e /srv/qdrant-e; mount --make-shared /srv/qdrant-e'
```

…et vérifier que le script déployé (`C:\ProgramData\maint-scripts\`) contient toujours le bloc alias (dérive repo↔déployé = cause racine de l'incident 02/11, PR #13).

**Contrôle DANS le ns du proxy (ajouté 03/11 — le piège mesuré ce jour-là) :** l'alias doit résoudre dans **les deux** namespaces. Le proxy vit dans une COPIE privée : la propagation de PID-1 ne le traverse pas, un bind fait dans PID-1 n'y arrive pas. Le 03/11 l'alias était vivant dans PID-1 (sentinel 285) et **mort dans le ns du proxy** (il retombait sur un vieux répertoire rootfs, sentinel absente) — or c'est le proxy qui résout le chemin `\\wsl.localhost\Ubuntu\srv\qdrant-e\...` du compose overlay pathfix. Le prochain `compose up` aurait donc bindé le mauvais store.

```bash
MSYS_NO_PATHCONV=1 wsl -u root -- bash /mnt/d/qdrant/myia_qdrant/scripts/monitoring/probe_srv_alias.sh
```

Attendu : `proxy-alias-ok:pid=<pid> sentinel=285`. Les autres issues ne veulent **pas** la même chose (mesuré 12/12) :

- `proxy-alias-DEAD` = l'agent est vivant, l'alias est mort dans le ns du proxy → le réparer **dans ce ns** (même bind, mais `nsenter -t <pid proxy> -m -- mount --bind /mnt/qdrant-e /srv/qdrant-e; mount --make-shared /srv/qdrant-e`). Le script de montage le fait désormais tout seul (PR #16) — `Mount-Qdrant-VHDX` suffit — mais la réparation à la main reste possible.
- `NO-PROXY-NS-FOUND` = **l'agent « distro » de Docker Desktop dans Ubuntu est MORT** (`docker-desktop-user-distro proxy`, comm tronqué `docker-desktop-`) — **pas l'alias** : il n'y a plus de ns où réparer, et `Mount-Qdrant-VHDX` ne rend rien. Docker Desktop ne le surveille pas et ne le relance pas (12/12 : SIGTERM d'`earlyoom` à 17:23:24Z, trouvé par deux lanes, aucune sonde). **Lire avant tout geste**, sous `MSYS_NO_PATHCONV=1` (sans ce préfixe Git Bash réécrit `/qdrant/...` en `C:/Program Files/Git/qdrant/...` et la sonde échoue à tort — remesuré 13/12) :

  ```bash
  MSYS_NO_PATHCONV=1 wsl -d Ubuntu -u root -- grep -c 'docker-desktop-bind-mounts/Ubuntu' /proc/1/mountinfo   # shims de bind tenus dans PID-1 : 10-11 après une relance de l'agent, 2 mesurés le 13/12 — ils se montent à la demande au démarrage d'un conteneur, donc un compte bas n'est PAS une dérive
  MSYS_NO_PATHCONV=1 docker exec qdrant_production wc -c /qdrant/storage/.qdrant_vhdx_sentinel                     # sentinelle lue DEPUIS le conteneur (attendu 285 ; mesuré 13/12)
  ```

  puis chercher `docker-desktop-` dans le journal `earlyoom`. **Ce que l'agent mort casse (mesuré 12/12)** : les shims de bind disparaissent du mountinfo de PID-1, et toute **création** de conteneur à bind Ubuntu échoue (`Post "http://ipc/add-mount": … connect: connection refused`) ; les conteneurs déjà en marche ne sont pas affectés. Un **redémarrage** de conteneur monterait alors un répertoire **vide** — **déduit** du mécanisme des shims, non reproduit ; pour Qdrant la porte sentinelle refuse (fail-closed). **La relance manuelle de l'agent** (ligne exacte lue dans `com.docker.backend.exe.log`, annoncée avant le geste) rétablit alias et shims mais **pas la création** (`invalid cross distro token`) : seul Docker Desktop relançant SON agent la rend — 12/12 22:39Z, redémarrage du moteur (geste du user), qui redémarre tous les conteneurs. ⇒ **décision du propriétaire, jamais un geste de sweep** : la lane poste la preuve et la demande.
- `NOT-MEASURED-NEED-ROOT` (exit 3) = la sonde n'a **pas** tourné en root (`nsenter` refusé) : **rien n'est mesuré**, ce n'est ni un alias sain ni un alias mort — relancer avec `wsl -u root --` (D6, 19/12 : avant, hors root la sonde rendait un faux `proxy-alias-DEAD` + `NO-PROXY-NS-FOUND`).

⚠ Ne PAS essayer la variante inline à base de `for f in /proc/[0-9]*/comm` dans l'argument de `wsl.exe` : mesuré, elle renvoie une sortie VIDE (le parseur d'argv de Windows dégrade le script passé en `-c`). Passer par le script fichier ci-dessus — c'est la forme vérifiée.

**Sanité du script de montage (03/11) :** les payloads bash embarqués en base64 sont **empoisonnés CRLF** si le fichier est checké out avec `core.autocrlf=true` — le parseur bash rejette alors le payload (`syntax error near unexpected token `$'do\r''`) et la phase concernedé (scan de namespaces, nettoyage de shims) **ne s'exécute pas du tout**, silencieusement. Vérifier que le log de montage contient bien `ns-scan-done` (Phase 5b) : son absence = payload cassé. Le correctif est un `-replace "`r", ""` avant l'encodage base64 (idem `compact_qdrant_vhdx.ps1`).

## 3. Chemin sémantique (mandat user 02/09 — la lane qdrant EST garante du chemin)

a) **Preuve par inférence RÉELLE** — jamais `/health` seul (épisode #9 : /health restait 200 avec l'inférence morte). POST sur `{EMBEDDING_API_BASE_URL}/embeddings` avec Bearer `EMBEDDING_API_KEY` et `model` = `EMBEDDING_MODEL`, tous lus depuis `myia_qdrant/.env.production` sans jamais afficher la clé. Attendu : **dims=2560**. La preuve se fait **par le script** `./myia_qdrant/scripts/test/e2e_semantic_search.sh` — jamais par un `curl` écrit à la main avec la clé en argument : sur un siège Windows la ligne de commande d'un processus se lit sans élévation (depuis le 28/12, `lib/curl_secret_header.sh` passe l'en-tête par STDIN).

b) **KPI** : `roosync_search(action:"semantic", max_results:1, query:"qdrant down semantic broken embedding error")` → `fallback_used` doit être **false**.

Si fallback / `embedding_api_error` / rapport « sémantique cassée » circule : **décomposer** — épisode embedder vLLM po-2026:8004 (la plupart auto-résolus <10 min) ≠ crash ESM d'indexation MCP (la RECHERCHE reste verte) ≠ disque po-2026 ≠ Qdrant lui-même. Poster preuve + grille de lecture ; escalader roo-extensions si le code MCP est en cause. Attention : épisodes « proxy-only » (IIS) = backend :8004 reste 200 → NE PAS relancer Docker.

## 3 bis. Data plane — incident du 23/11 (lecture seule, à chaque sweep tant que l'escalade est ouverte)

**Vérité = trafic réel du client** : journal d'accès du conteneur, filtré sur la collection, sondes de lane exclues. Trois instruments versionnés (`myia_qdrant/scripts/diagnostics/`), lecture seule, stdin = journal :

```bash
docker logs qdrant_production --since 360m 2>&1 | python myia_qdrant/scripts/diagnostics/read_episodes.py roo_tasks_semantic_index      # défauts de lecture, fenêtre propre, par type
docker logs qdrant_production --since 360m 2>&1 | python myia_qdrant/scripts/diagnostics/write_concurrency.py roo_tasks_semantic_index   # écritures, et service pendant les lentes
docker logs qdrant_production 2>&1 | python myia_qdrant/scripts/diagnostics/query_idle_gap.py roo_tasks_semantic_index      # durée vecteur selon l'inactivité (journal COMPLET : n est petit)
```

**Critère de clôture** : 0 × 5xx ET 0 réponse > 5 s sur ≥ 60 min de trafic réel. Il se lit **avec la composition du trafic** :

- **Le KPI sémantique du 3b est par construction une requête « froide »** (6 h entre deux sweeps). Sa latence mesure le coût à froid (mesuré le 29/11 : 5,31 s puis 18,18 s), pas un régime établi. Il prouve le chemin (`fallback_used: false`) ; il ne se lit pas comme une latence de régime.
- **Une fenêtre propre sans requête vecteur ne prouve rien.** Mesuré sur 186 requêtes (dossier §10.31) : **6,8 % > 5 s** quand la requête vecteur précédente s'est terminée moins de 10 min avant, **66,7 %** à 10 min ou plus. La fenêtre « propre » de 361 min du 29/11 contenait 6 requêtes vecteur, dont 2 > 5 s.
- **Les écritures > 5 s ne sont pas un arrêt global** (les rapides sont servies pendant les lentes au rythme attendu : ratio 1,01 sur 40 h) — mais elles comptent dans le critère.
- **Aucun des trois instruments ne répond au critère à lui seul** : `read_episodes.py` compte les **lectures**, `write_concurrency.py` les **écritures**, `query_idle_gap.py` la latence vecteur. Le critère porte sur *tout* le trafic ⇒ mesurer la **plus longue fenêtre sans aucun défaut** avec `myia_qdrant/scripts/diagnostics/clean_window.py` **et vérifier qu'elle contient une requête vecteur**. Mesuré le 30/11 : la fenêtre sans défaut fait **21,3 min** et **n'en contient aucune** ; la fenêtre de lecture « propre » de **212,4 min** ne contient que deux requêtes **chaudes** (0,84 / 0,90 s) et c'est la première **froide** (17,81 s, après 3 h 32) qui la **ferme**. Un `5xx` sur `/snapshots` est le **POST de la passe de nuit**, pas du trafic client — l'instrument les imprime à part.
- **Aucun redémarrage** pour cette classe (mesuré inutile) ; **aucune requête vecteur de sonde** en dehors du KPI (une sonde est elle-même une charge froide).
- **Escalades de plus de 48 h** : l'organe ne les lit plus (#5002). Un `[REPAIRED]` ne se poste **que si le critère est tenu** ; sinon **re-poster une escalade `[DEGRADED]` consolidée** et la **vérifier sur une passe de l'organe** (`ouverte myia-ai-01|qdrant`).
- ⚠️ **La forme exacte de l'escalade, ou l'organe ne la voit pas (mesuré 04/12)** : l'organe n'accepte que **deux formes** — le **tag `degraded`** sur l'append, ou le jeton **`[DEGRADED]` CROCHETÉ** en premier token du corps. Un post qui commence par `DEGRADED …` **sans crochets** et qui est tagué `WARN` est **invisible** à l'organe — même si l'append a rendu `success: true`, même si le dashboard l'affiche et le persiste. ⇒ **poster avec `tags: ["degraded"]` ET un corps commençant par `[DEGRADED] …`**, puis **vérifier la ligne de la lane dans la passe d'organe** : l'append réussi ne prouve pas que l'organe l'a lue. (Code : `DEGRADED_RE` = `\[DEGRADED\](?![A-Za-z0-9_-])`, `is_declaration()` — deux formes, pas une.)
- ⚠️ **Une escalade consolidée ne ferme pas celle qu'elle remplace** (mesuré 12-13/12) : re-poster un `[DEGRADED]` à chaque sweep sans ranger les précédentes les laisse `ouverte` à l'organe — du 11/12 02:52Z au 13/12 07:34Z, la passe d'organe liste dix escalades de la lane. **Rangement, dans le même cycle et dans cet ordre** : (1) poster la `[DEGRADED]` consolidée **neuve** (forme ci-dessus, crossPost `global`) ; (2) poster un `[REPAIRED]` **ciblé**, corps commençant par « RANGEMENT, PAS UNE RÉPARATION », nommant l'escalade restée ouverte et portant **une ligne `scope: <messageId>` par escalade périmée** — plusieurs lignes `scope:` dans UN post (l'organe les concatère toutes), non indentée (4 espaces ou plus = du code, pas un marqueur), `HH:MMZ` **sans secondes** s'il s'agit d'une heure ; la prose ne scope jamais. Sans ligne `scope:` il fermerait **tout**, la neuve comprise. (3) **Relire la passe d'organe** : les périmées `close`, la neuve `ouverte` (13/12 13:45Z : pour la lane, 40 lignes `close` et 1 `ouverte` — celle postée à 13:43:57Z).
- **Chaque requête défectueuse porte son client : lire l'UA** (6e champ entre guillemets de la ligne, `$6` sous `awk -F'"'`). Le serveur ne voit qu'une adresse client : **l'UA est la seule attribution disponible, et elle nomme la bibliothèque, pas le siège.** Trois émetteurs de requêtes vecteur, comptés et publiés **séparément** — mesuré 13/12, 07:00:33 → 12:57:57Z, 126 réponses > 5 s : 124 `qdrant-js/1.20.0` (dont 2 = le KPI de cette lane), 1 `curl/8.14.1`, 1 `Python-urllib/3.11`. (a) **`qdrant-js/1.20.0`** = la bibliothèque du client RSM : recherches réelles, KPI d'une autre lane **et KPI de cette lane** — il ne s'en sépare que **par son instant** (4 `query?timeout=30` serrées, la première lente puis trois rapides : 5,18 / 0,44 / 0,21 / 0,27 s à 07:16Z ; 10,91 / 0,70 / 0,55 / 0,53 s à 12:56Z) ; (b) **`curl/8.14.1`** sur `POST …/points/search` = l'e2e de cette lane ; (c) **`Python-urllib/3.11`** = la vigie de `myia-po-2026:Embeddings` (RAPPORTÉ par elle le 13/12 07:51Z, journal concordant sur ses trois instants) : elle inventorie les collections (66, mesuré le 13/12) puis lance **une** `query` **sans `timeout`** — froide par construction ; `Python-urllib/3.14` est un autre client (`open-webui_knowledge`, aucune recherche sur la collection).
- **La chaleur n'est pas un état global du service** (mesuré 13/12) : une requête vecteur de **21,39 s** est partie **27 s** après la fin d'une requête de 0,30 s (26,9 s par script). La dose-réponse par inactivité (6,8 % / 66,7 % ci-dessus) est donc une **association**, pas une loi ; *supposé, non mesuré* : la chaleur est par pages touchées. Symétriquement, une « contre-mesure » lancée moins de 10 min après la requête vecteur d'un autre client (**81,7 s** mesuré le 13/12) mesure le chemin **chaud** — elle ne réfute pas la lecture d'une lenteur à froid.
- **Unités et horloges** : `VmSwap` est en kB — convertir par script (11 452 568 kB = 10,92 Gio), jamais de tête ; le journal de la nightly est en heure **locale**, le journal d'accès en **UTC**. Le journal d'accès couvre depuis le dernier **recreate** du conteneur, pas depuis son dernier démarrage : un **redémarrage** simple (12/12 22:39Z) ne le vide pas — dater sa **2e ligne** et le `StartedAt` du conteneur avant d'écrire « nouveau conteneur » ou « journal complet » (fenêtre glissante ≈ 3,4 j).
- **Les parcours de pages `ws-*` sont une charge attendue** (mesuré le 22/12) : 85 % des `scroll` du journal sont le comptage de couverture de `codebase_search` (RSM) sur ~70 collections d'index de code — pages de 256, plafond 1 200 pages, sans filtre, `qdrant-js/1.20.0` — et ils passent aussi dans les fenêtres sans défaut (3 parcours complets à ≤ 0,67 s par page). ⇒ filtrer sur la collection cible avant d'attribuer une charge ; pour « qui parcourt ? », lire la part `ws-*` avec `myia_qdrant/scripts/diagnostics/scroll_series.py` (journal en argument ou sur stdin). **Un épisode à 17:37Z = le tir du banc `Roo-Eval-Harness-2609`** (18:37 locales depuis le 19/12, 02:37 avant) : lire l'heure du tir avant d'invoquer la mémoire. Note : `myia_qdrant/docs/diagnostics/20261222_parcours_scroll_ws_codebase_search.md`.
- **Durée négative dans le journal = horloge murale de la VM qui recule** (mesuré le 22/12 : 64 lignes, 13:27:15 → 15:52:50Z, aucune dans cinq archives des 19 → 22/12 ; cause RAPPORTÉE par Maintenance, jsboige/Maintenance#657 : deux services calent l'horloge en sens contraire). **La durée imprimée est murale aussi — lu dans le code au tag v1.20.2 : `%T` = `OffsetDateTime::now_utc() - entry_time` (actix-web 4.19.0, `middleware/logger.rs:625-627`, via `Logger::default()` de `src/actix/mod.rs:127`).** Sur une telle plage **une durée positive peut aussi être fausse de la taille d'un saut** ; vérifié sans le journal seul : 24 écarts négatifs de 0,31 à 1,03 s, cadence 30-31 s, entre le début reconstitué d'une page de parcours `ws-*` (fin − durée) et la fin de la précédente. Les six instruments dont la regex finit par `([\d.]+)` ignorent ces lignes sans le dire (0,06 % ce jour-là) ; `scroll_series.py` compte la page et tient sa durée pour inconnue. Correctif chez Maintenance, sous arbitrage user ; nouveaux sauts plus petits signalés à 18:31 et 19:01Z.
- **Une purge `drop_caches` avec la mention « Force » dans `reclaim-wsl-memory.log` est un geste MANUEL**, pas la purge automatique : le 22/12 à 17:37:46Z elle tombe **pendant** l'épisode du banc et l'épisode suivant mélange les deux causes. La lire avant d'attribuer une lenteur.

**Swap et page faults (mesuré le 30/11, dossier §10.32) — deux instruments versionnés, lecture seule :**

```bash
bash myia_qdrant/scripts/diagnostics/swap_watch.sh d:/qdrant/.tmp/swap_watch_$(date -u +%Y%m%d).log 24000   # 1 ligne/min, ~6 h 40
python myia_qdrant/scripts/diagnostics/swap_sign_test.py roo_tasks_semantic_index <journal d'acces> <fichier swap_watch> [AAAA-MM-JJ]
```

- **Une requête vecteur froide se paie en swap-in** : mesuré, **8 minutes sur 8 avec requête vecteur font baisser le swap du processus** (−5,62 Gio) contre 1 % des minutes sans requête ; P(8/8 | sans effet) = 2,8 × 10⁻¹¹. Le débit de rapatriement mesuré est **~0,10 Gio/s** (0,099 / 0,107 / 0,077 sur les trois requêtes les plus lentes) : durée ≈ volume à rapatrier ÷ 0,1. Le budget client de 30 s tolère **2,4 à 3,3 Gio** — au-delà, abandon par le client (les deux 5xx du journal).
- **Le noyau ressort entre deux requêtes** ce que la requête a rapatrié : entrées 6,03 Gio / sorties 5,90 Gio / **net −0,13 Gio** sur 6 h. Un restart ne peut donc pas tenir (il vide le swap une fois).
- **La limite du conteneur n'est PAS la contrainte** : `memory.current` = 20,80 Gio sur 60 Gio (34,7 %), `memory.events` high/max/oom = **0**, `memory.pressure` ≈ 0, `memory.swap.max` non borné. C'est le **swap de la VM** qui est saturé (18,33 Gio sur 32, `swappiness` 60, `pgsteal_kswapd` 1 644 Gio). **Relever la limite du conteneur ne servirait à rien.**
- **Discipline de lecture** : ne jamais conclure sur le net du swap lu sur une seule minute (un `tail` pris sur une minute en hausse a fait annoncer « +0,79 Gio net » là où le net est ≈ 0) — sommer les intervalles par script.
- **Levier proposé, NON appliqué** : borner `memory.swap.max` du cgroup (0-2 Gio) pour garder l'anon résident (`memory.current` 20,80 → ≈ 31,6 Gio, sous 60 Gio). **Effet de bord VM** : ~10,8 Gio retirés aux autres conteneurs ⇒ **arbitrage user** (volet (d) de Q17), critère d'acceptation écrit avant le geste.

Dossier : `myia_qdrant/docs/incidents/incident_20261123_merge_loop.md` (§10.31 pour la mesure par inactivité).

## 4. Backup

Le log du jour (`myia_qdrant/backups/snapshot-logs/snapshot-backup-<yyyyMMdd>.log`) doit finir **"Backup done"** et contenir la ligne **orphan-cleanup**. Avant ~03:20, log absent = normal (schtask 03:17). Retry copie borné intégré (3×300 s, commit `38595c379`) ; en cas d'échec persistant, deux classes DriveFS connues : racine G: absente (pré-wait intégré) vs montée dégradée (retry la couvre). Jamais restaurer/dropper sans GO user.

**Rétention du soir (keep=1, arbitrage user 17/11) — devoir de lane au sweep du soir ; aucune tâche planifiée ne la fait.** (1) `pwsh -File myia_qdrant/scripts/utilities/gdrive_sa_verify.ps1 -SnapshotName <nom> -ExpectedSizeBytes <o>` sur la copie du jour → doit rendre `SAVERIFY: OK`. (2) Dry-run `-RetentionOnly -WhatIf -LocalCopyDir '' -SharedPath 'G:\Mon Drive\Backups-Cloud'` (via un lanceur `pwsh -File`), sortie **postée sur le dashboard AVANT le geste** — sous `-WhatIf` le script n'écrit pas son journal. (3) La passe réelle. (4) `SAVERIFY` **dans les deux sens** : gardée = `OK` (rc 0), supprimée = `ABSENT server-side` (rc 2). Lancer par `pwsh -File`, jamais par un relais `-Command` (le code de sortie de l'enfant y était perdu, PR #81).

**`-DailyKeep` est honoré par la passe du soir depuis le 28/12** : le jeu conservé = la copie de référence vérifiée **+ les `-DailyKeep - 1` copies confirmées les plus récentes qui la précèdent, chacune vérifiée CÔTÉ SERVEUR par le vérificateur SA comme la référence** (l'envoi offsite est un upload Drive API : un `.snapshot` vu dans le miroir G: ne prouve rien). Le journal porte, par copie gardée, `SA gate (keep check <date>): SAVERIFY: OK …`, puis `EVENING-PASS keep set (DailyKeep=N): …`. **Une place de garde s'obtient par une confirmation, jamais par un fichier local** (relecture indépendante du premier correctif, 28/12 : la place était accordée sur un fichier vu dans G: alors que le SA GATE ne vérifiait que la référence — une copie jamais livrée aurait pu prendre une place et pousser une VRAIE copie plus ancienne vers une suppression définitive) : un dossier sans `.snapshot` (résidu d'un envoi avorté) n'est pas une copie — pas de place, et offsite il n'est **jamais supprimé** (`no snapshot file here — no deletion, left alone`) ; une copie que le vérificateur ne peut pas confirmer **ne prend pas de place et n'est jamais supprimée** (`EVENING-PASS NOT CONFIRMED (no keep slot, never deleted): <dates>` — un WARN à résoudre, pas un levier de quota). **Portée : cette règle à trois états est celle de la passe du soir** — la nightly ne construit aucun ensemble protégé et garde sa règle historique (les `DailyKeep` répertoires les plus récents, SA GATE sur la plus récente copie gardée antérieure au jour ; sans le vérificateur elle poursuit sans confirmation, comme avant) ; seules la règle du résidu (hors site : un dossier sans `.snapshot` n'est jamais supprimé) et le garde `-WhatIf` valent pour les deux passes. **Avant ce correctif le paramètre était ignoré en silence par la passe du soir** (mesuré 28/12 : `-DailyKeep 3` rendait le même dry-run que la valeur par défaut, 13 suppressions ; après, 11 suppressions et `kept=3`, 27/12 et 26/12 confirmées à 401 484 554 752 o et 396 363 544 064 o) — pour une décision « garder N copies », passer `-DailyKeep N` **et relire les lignes `keep check` et `keep set` du dry-run avant de poster**. **Le dry-run ne supprime rien du tout depuis le 28/12** : le nettoyage d'orphelins s'exécute avant la porte de rétention et lançait son vrai `DELETE` serveur sous `-WhatIf` (quatre dry-runs ce jour-là : `0 deleted of 0`, rien de perdu, le geste était là tout de même).

**Depuis le 25/12 : la passe cible la copie la plus récente LIVRÉE, pas un dossier daté du jour** (`-RetentionRefMaxAgeHours`, 36 h par défaut). La copie du jour arrive après le dernier sweep (24/12 : 22:52 locales ; 21/12 : 02:00 la nuit suivante), donc **la passe se fait au sweep de 01:17 locales** (jusqu'à 07:17 locales) sur la copie de la veille : ligne attendue du dry-run `EVENING-PASS reference date: <veille> (age ~25.9 h, bound 36 h)`. Trois gardes : (a) **depuis un worktree ou un checkout neuf la passe est REFUSÉE** (clé SA et jeton OAuth gitignorés ⇒ `SA GATE … evening pass SKIPPED`) — la lancer depuis `D:\qdrant` ; (b) une copie de deux jours ou plus est refusée (rien supprimé) ; (c) **tant que F: est signalé `Full Repair Needed`, la lane ne lance pas la passe réelle** (précaution du 13/12 ; question Q30 au registre user) — dry-run seul, sortie postée.

**Tâche `Qdrant-Snapshot-Daily` désactivée pour cause de volume → RÉARMER (devoir de lane, PAS un cron).** La nightly tire à **02:17 locales** ; un build de plus empile ~270 Go sur F: (le cliché du jour y reste jusqu'à la fin de l'upload). **Au sweep de 6 h, vérifier l'état de la tâche et la réarmer SI ET SEULEMENT SI** : (1) aucun run de sauvegarde en vol — pas de `pwsh … qdrant_snapshot_backup.ps1` en cours **et** pas de `Backup done` absent dans le journal du jour ; (2) F: ≥ **550 Go libres** (un second build porterait sinon F: sous le seuil de 5 % de Maintenance). Si l'une des deux est fausse : **laisser désactivée**, le dire dans la synthèse, réessayer au sweep suivant. Geste de désarmement : dry-run **posté** (export XML + sha1) **puis** `Disable-ScheduledTask`, vérification par `Get-ScheduledTask … State` **et** `schtasks` (**jamais `NextRunTime`** — il reste rempli sur une tâche désactivée). Réarmement : `Enable-ScheduledTask` + revérifier `State=Ready`. **Un one-shot cron ne remplace pas ce devoir** — mesuré : `a38af9a3` est resté listé 11 h après son heure due sans avoir tiré.

**Garde d'ARRIVÉE dans le script (2026-12-04) — `SERVER-VOLUME GUARD` (`qdrant_snapshot_backup.ps1`).** Depuis Q68 le cliché est écrit **entièrement** sur F: *avant* le fan-out qui le lit en place : le plancher doit donc tenir à l'**arrivée**, pas seulement au départ. Le script refuse une création dont `libre − artefact attendu` passerait sous `max(50 Go, 5 % du volume)` : `FATAL: SERVER-VOLUME GUARD` dans le journal = **création refusée, rien pivoté, exit 1** (le clone de la veille reste sur F: et Drive n'est pas touché). Un volume **non mesurable** = inconnu = aucun geste (sonde sourde). Mesuré 04/12 : F: = 8 001.42 Go total, 516.97 Go libres (6.4610 %) pendant que le cliché du jour y dort — un second build l'aurait porté à ~3.18 %, sous le seuil. **Conséquences pour la lane** : (a) une tâche **désactivée** ne lance rien — la règle de réarmement ci-dessus reste un devoir de lane ; (b) un `FATAL: SERVER-VOLUME GUARD` = **pas de copie du jour** → le dire dans la synthèse et rejouer au sweep suivant ; (c) le garde ne remplace pas la rétention du soir (§4) — il empêche de PRODUIRE, il ne fait pas tourner.

## 5. Watchdogs & reboots

`Verify-Qdrant-Mount`, `Mount-Qdrant-VHDX`, `Watchdog-Embedding-API` : exit 0 attendu (état + dernières lignes `C:\ProgramData\maint-scripts\logs\`). Après TOUT reboot machine : vérifier la chaîne de récupération complète — drift détecté → `Mount-Qdrant-VHDX` → compose recreate → healthy (container peut monter ~3 min après l'exit 7 du mount = transient qualifié).

## 6. IP dynamique (Livebox Orange, *.myia.io via Gandi)

`dns_qdrant` ≠ `public_ip4` = **rotation IP** → c'EST ça la panne externe (pas le service) : poster [ERROR] + rappeler le workaround LAN (192.168.0.47:6333 direct).

Santé de l'updater : lire le log **canonique** `D:\roo-extensions\outputs\gandi-dns\gandi-dns-<yyyyMMdd>.log` (schtask `Gandi-DNS-Updater`, 15 min, PAT dans le trousseau Windows `Gandi-LiveDNS-PAT`) — attendu : `Rien a faire : apex et IP publique concordent` + `Fin (exit=0)`. ⚠️ **NE PAS** prendre `C:\ProgramData\maint-scripts\logs\update-gandi-dns.log` pour l'état canonique : c'est le **legacy** (token fichier, quarantainé 04/09) — ses `ERREUR: Aucun token Gandi` ne disent RIEN du canonique. Du 05/09 au 08/09 les sweeps ont mal attribué ce log (« auto-update désarmé » = FAUX — canonique sain, établi 08/09 avec roo-extensions, [[dr-me-migration-dynamic-ip]]). Canonique en erreur → [ASK] roo-extensions ; le check DNS↔IP du sweep reste la vérification indépendante. Ne JAMAIS provisionner de fichier token (ré-armerait le duplicat legacy).

## 7. Inbox & dashboards

Inbox : vérifier les HIGH pour pertinence lane AVANT `bulk_mark_read` (worker reports des autres lanes = hors-lane). `bulk_mark_read` en timeout = problème connu #2267 (pool volumineux, scan lent) — si listing/reply fonctionnent, ce n'est PAS une panne DriveFS ; rattraper au sweep suivant. Si notif `CLUSTER-HEALTH T#NN` → lire l'intercom global. DM adressé à la lane → répondre (ACK).

**Intégrité du dashboard (incident 03/11 — un dashboard « vide » n'est pas vide) :** le serveur écrit via `writeFile(tmp)` puis **`fs.copyFile(tmp, live)` — copy-in-place, jamais rename** (roo-extensions `tools/roosync/dashboard.js` L2412-2421). `copyFile` **pré-alloue la destination à la taille finale** puis copie ⇒ un writer tué au milieu laisse un fichier **de la bonne taille mais 100 % NUL**. Distinguer une écriture interrompue d'un dashboard réellement vide : taille finale exacte + zéros + un `*.md.<pid>.<seq>.tmp` **sain de même taille** dans `%TEMP%\rsm-dashboard-staging\`. Ce n'est **pas** une perte : PG est la source primaire (`UNIFIED_STORE_DASHBOARD_PG_PRIMARY=1`), le fichier GDrive n'est qu'un miroir. Réflexe : (1) vérifier PG (`roosync_dashboards.content` + `roosync_dashboard_messages`) avant de croire à une perte ; (2) restaurer depuis le staging sain (vérifier le sha1 des deux côtés) ; (3) **supprimer un verrou PG orphelin seulement après avoir vérifié que le pid est MORT** — un pid **recyclé** donne un faux positif de vivacité (mesuré : `append:workspace-Michelle`, pid 31928 = `msedge.exe`, 7 j) ; un verrou Append orphelin **fait hanger les lectures serveur** (>400 s) — c'est lui, pas le fichier NUL, qui bloque les lectures ; (4) **ne jamais `terminate()` un writer dont l'écriture est encore différée** (`writeVerification.gdriveDeferred: true`) — fermer stdin et attendre la fin.


## ALERTE point-count (< 1.5M)

Suspect **client drop+recreate**. NE JAMAIS restaurer/dropper sans GO user explicite → poster **[ASK]** sur workspace-qdrant avec la chaîne complète (heure, point-count, dernier snapshot sain). Le poison-guard backup empêche déjà la rotation des bons snapshots.

## Escalades (règle user 14/07)

Tout service dégradé, même hors-lane → escalade formelle **[ERROR]/[WARN] + [ASK] + crossPost global**, PAS une mention passagère dans un [DONE]. Vérifier le réel d'abord (5xx/000 = down ; 401 = clé stale, pas un down). Router vers la lane propriétaire, ne pas remédier hors-lane.

## 8. Clôture

Synthèse **[DONE]** sur workspace-qdrant (condensation auto OK). Y consigner : deltas points, épisodes embeddings, état backup (et rétention du soir faite ou reportée), cohérence DNS, **état du data plane (§3 bis : lectures, part de requêtes vecteur « froides », écritures)**, escalades en attente ([ASK]s ouverts), état du cron (re-arm avant expiration ~7 j — prompt = « invoque le skill qdrant-sweep »).

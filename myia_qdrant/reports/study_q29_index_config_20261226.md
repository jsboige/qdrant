# Q29 — Étude de l'index `roo_tasks_semantic_index` : état, coûts mesurés, config idéale et plan

**Lane :** `myia-ai-01:qdrant` · **Écrit :** 2026-12-26 (sweep de 12:17Z) · **Nature :** étude **lecture seule**
(aucun geste de production dans ce cycle : ni configuration de collection, ni image du moteur).

**Demande (Q29, lettre du mainteneur relayée par CoursIA le 26/12 08:40Z)** : « faire une étude plus
approfondie sur la meilleure façon de gérer notre index, en s'appuyant sur les pratiques recommandées,
OK pour mettre en place la config idéale, et faire une sync upstream et une MAJ de l'image au passage ».

**Ce que ce document est** : l'état mesuré de la collection, le mécanisme exact qui consomme son
quotidien (code lu aux tags v1.20.2 et v1.21.0), le contenu utile des versions amont, les options de
configuration avec leur coût et leur risque, et un **plan ordonné** (une valeur à la fois, critère
d'acceptation écrit avant, rollback nommé). Les gestes de production viendront dans des fenêtres
dédiées, annoncés avant, jamais pendant un envoi Drive en vol.

Horodatages : **UTC** (le conteneur est en UTC, vérifié). « Mesuré » = lu sur un instrument ; le reste
est qualifié.

---

## 1. État mesuré (2026-12-26 13:07Z, `GET /collections/roo_tasks_semantic_index`)

| Élément | Valeur |
|---|---|
| statut | `green`, `optimizer_status: ok` |
| points | **30 509 643** (`indexed_vectors_count` 30 529 999 = +20 356 vecteurs supprimés non purgés) |
| segments | **595** (594 indexés + 1 « plain » appendable de 473 vecteurs, `InRamChunkedMmap`) |
| shard | 1 shard, `replication_factor 1`, `write_consistency_factor 1`, `on_disk_payload: true` |
| vecteur | **2560 dims, Cosine** |
| `hnsw_config` | **m 32, ef_construct 200**, `full_scan_threshold` 10 000, `max_indexing_threads` 2, `on_disk: true` |
| `optimizer_config` | `indexing_threshold` **6 000 KB**, `max_segment_size` **512 000 KB**, `memmap_threshold` 250 000 KB, `default_segment_number` 0, `deleted_threshold` 0.2, `vacuum_min_vector_number` 1 000, `flush_interval_sec` 10, `max_optimization_threads: null` |
| `wal_config` | `wal_capacity_mb` 512, `wal_segments_ahead` 0, `wal_retain_closed` 1 |
| quantization | **binary `two_bits`, `pinned`** (depuis 26/11 16:52:30Z ; rollback = PATCH int8, cf. `bq_switch_20261126_two_bits.md`) |
| index de payload | 11 : `tool_name`, `contentHash`, `task_id`, `chunk_type`, `has_error` (bool), `workspace_name`, `source`, `model`, `workspace`, `timestamp` (datetime), `role` |
| image | `qdrant/qdrant:v1.20.2`, conteneur créé le 23/12 13:48:16Z (recréé après l'arrêt VM), `RestartCount 0` |

### 1.1 Le disque (census 13:09Z, dans le conteneur)

- **397,99 Gio apparents** pour la collection ; **371,8 Gio alloués** (`du`, 389 759 720 KB) ; le
  stockage entier (120 collections) = 453 Gio alloués.
- Composition : `matrix.dat` (vecteurs f32) **291,16 Gio = 30 530 700 vecteurs** ; pages de payload
  **55,22 Gio** ; quantized ≈ 19 Gio (640 o/vecteur) ; index de payload ≈ **26,5 Mo par segment au
  plafond** (≈ 15,8 Gio au total) ; `id_tracker` ≈ 1,47 Mo/segment ; `links_compressed.bin`
  6,24 Mo/segment.
- Tailles des 595 segments : p50 50 948, p90 51 244, max 101 891 vecteurs ; **592 segments au plafond
  de ~51 200 vecteurs** = `max_segment_size` 512 000 KB × 1024 ÷ 10 240 o/vecteur. Les plus petits
  indexés : 50 601–50 630. **Le nombre de segments est donc fixé par `max_segment_size`** (291 Gio de
  vecteurs ÷ 500 Mio = 596), pas par `default_segment_number`.
- Aucun lien physique entre segments (nlink = 1 sur les 594 `matrix.dat`), aucune zone creuse
  (291,3 Gio apparents = 291,3 Gio alloués).
- Système de fichiers : `/dev/sde` ext4 « qdrant-e », **907 138 564 KiB** (865 Gio) dont
  **296 041 920 KiB libres (282 Gio, 66 % utilisé)** ; `/qdrant/snapshots` = 9p `F:\`
  (**1 190,5 Gio libres** à 14:12Z, envoi du cliché du jour en vol → 73,6 % à 12:25Z).
- Un segment au plafond se construit en **7 s** (exemple `001d284c…`, 50 726 vecteurs, créé le
  17/12 14:16:10→17Z).

### 1.2 La télémétrie du moteur (13:07Z, `GET /telemetry?details_level=6`)

- `total_optimized_points` **44 765 492** depuis le démarrage (23/12 13:48:16Z) — 2,97 j.
- `vectors_size_bytes` 312 488 192 000 ; `payloads_size_bytes` 45 246 174 976 ; `num_points`
  30 516 425 ; `num_vectors` 30 537 168.
- Somme des `num_deleted_vectors` : **20 743** (ratio max 5,07 % par segment, très en dessous de
  `deleted_threshold` 0,2) ⇒ **aucun vacuum** n'est déclenché, et il n'y a pas eu de suppression de
  masse.
- Pool de recherche : `high_io`, 12 threads.
- **Ingest** : 30 496 983 points à 12:19Z → 30 509 643 à 13:07Z = **+12 660 en 48 min ⇒ ~15 800
  points/h (~380 000/jour)** ≈ 3,9 Go/jour de vecteurs bruts.

---

## 2. Ce que la collection fait de sa journée (mesuré le 26/12, 13:12–14:14Z)

### 2.1 Le turnover de l'optimiseur (le mécanisme, code v1.20.2)

`IndexingOptimizer::plan_optimizations` (`lib/shard/src/optimizers/indexing_optimizer.rs`, branche
« Find smallest indexed to check if we can reindex together ») : dès que le segment **plain**
appendable atteint `indexing_threshold_kb` (6 000 KB = **600 vecteurs** de 10 240 o), il est apparié
**au plus petit segment indexé qui a encore de la place** sous `max_segment_size`, et le couple est
**réécrit en entier** :

- `SegmentOptimizer::optimized_segment_builder` (`segment_optimizer.rs` l. 164–342) construit un
  segment neuf depuis la config (`Mmap`, HNSW, binaire two_bits) ;
- `SegmentBuilder::update` → `merge_from` (`segment_constructor/batched_reader.rs` l. 42–206) copie
  **chaque vecteur** (représentation native), les payloads et les identifiants — pas de lien
  physique, pas de copie par blocs.

Mesuré (séries 5 s et 2 min, `io.stat` du cgroup + `memory.stat` + contenu de `temp_segments` et
`segments/`) : **un événement toutes les ~90–120 s** — `temp_segments/<uuid>` apparaît (`du` 587 →
639 MB), `file` du cgroup **+1,14 Gio** et `file_mapped` **+1,15 Gio** (pages du segment en
croissance + du segment temporaire), puis le nouveau segment entre dans `segments/` (nseg 595 → 596
→ 597 → 595 : le temporaire remplace ses deux sources) et le cache retombe à 13,36 Gio. Le segment
en croissance change d'UUID à chaque pas et grossit de **~600 vecteurs (6,2–6,4 MB)** ; il court de
~0 à 51 200 vecteurs puis un arbre neuf repart.
Exemples : `54554fae…` 484,5 MB (14:08:55Z), `77a897f2…` 490,3 MB (14:10:50Z), `5bc06133…` 521 236 484 o
= 50 902 vecteurs (14:11:47Z) ; segment plain `a234917f…` 6 522 884 o = 637 vecteurs (14:13:32Z).

**Recoupement comptable** : 44 765 492 points « optimisés » en 2,97 j = 15,07 M/jour ; avec ~630
événements/jour (380 000 ÷ 600) et un segment en croissance de ~24 000 points en moyenne, on attend
15,1 M/jour. **Les deux chiffres concordent** : le modèle est celui-ci, pas un autre.

**Coût disque réel de ce turnover : faible.** Pendant un événement (14:11:43→14:12:04Z) : **23,5 MB
écrits, 15,9 MB lus**. Les pages du segment temporaire entrent dans le cache ; celles du segment
précédent, supprimé au pas suivant, sont abandonnées sans écriture. En régime, sur 61,5 min
(13:12:56→14:14:27Z, envoi Drive en vol) : **1,33 Gio écrits (31,2 Gio/jour), 1,22 Gio lus
(28,6 Gio/jour)**. Fenêtres plus calmes : 15–16 Gio/jour (14:11–14:14Z), 23 Gio/jour (13:14–13:24Z).
Série 2 min 13:30:54→14:04:26Z : 0,96 Gio écrits, 0,92 Gio lus, en rafales (579 MB en 118 s à
13:54:34→13:56:32Z, 101 MB à 13:44:42Z) entrecoupées de plages nulles.

**Ce que le turnover coûte vraiment** : CPU (reconstruction HNSW + 11 index de payload, 2 threads
d'indexation par segment, ~10 s par événement) et **brassage du cache fichier** (1,1 Gio par pas,
toutes les 1–2 min) contre un cache de seulement **13,0–13,4 Gio** (dont 12,6 Gio de `file_mapped`)
pour 291 Gio de vecteurs. Sur la fenêtre 13:12→13:48Z, `workingset_refault_file` n'a quasiment pas
bougé (+44). Mémoire du conteneur à 13:12Z : `anon` 29,3 Gio, `file` 13,4 Gio, `shmem` 0,
`file_dirty` 0–4 Mio, `oom_kill` 0.

### 2.2 Journal des écritures (WAL)

`…/0/wal` : fichiers de 512 Mio (`open-N`, `closed-N`). Rotation mesurée : `closed-3345290` fermé à
11:42:10Z, le suivant plein vers 13:50Z ⇒ **≈ 512 Mio par ~128 min ≈ 6,0 Go/jour**, cohérent avec
l'ingest (~3,9 Go/jour de vecteurs + payloads). `first-index` : `ack_index` 3 346 942.

### 2.3 Le cliché nocturne

Code v1.20.2 : `collection/snapshots.rs::create_snapshot` (l. 57–167) — archive écrite dans un
fichier temporaire de `global_temp_dir` (F:, cf. l'erreur du 26/12 04:20:20Z
`failed to store snapshot archive to /qdrant/snapshots/tmp/…`), puis déposée sous `snapshots_path` ;
`local_shard/snapshot.rs::snapshot_all_segments` (l. 356) → `proxy_all_segments_and_apply` (l. 428) :
**tous les segments sont proxifiés**, `flush_all_up_to(Sync)` puis chaque segment **streame ses
fichiers dans le tar** (`segment/snapshot.rs` l. 51–115, 273+) ; les écritures clients pendant la
construction vont dans un segment temporaire partagé ; un verrou de lecture **bloque les optimiseurs
pendant toute la construction**. Le 26/12 : construction 01:17:13Z → 04:20:20Z (≈ 3 h), cliché
**396 363 544 064 o** ; envoi direct Drive en vol (73,6 % à 12:25Z, 9,77 MB/s, fin estimée ~15:25Z).

### 2.4 L'écart cumulé — **ERRATUM du 27/12 : dépouillé par l'échantillonneur nocturne**

**Erratum (27/12).** La conclusion d'hier — « une construction de cliché écrit ~160–220 Gio sur le
disque de données » — est **retirée**. L'échantillonneur `io.stat`/`memory.stat` du cgroup (115
échantillons, 00:55:01 → 04:43:43Z, pas ~2 min) et le `stat` des 67 227 fichiers de la collection
montrent que, pendant la construction du cliché du 27/12 (**01:17:05 → 03:35:31Z**, 8 306 s, archive
401 484 554 752 o), le cgroup a **lu 187,74 GiB (23,15 MiB/s) et écrit 0,595 GiB seulement**
(30 113 écritures, 20,7 Kio chacune). Les postes nommés : vidage des métadonnées des 600 segments
au début (1 186 fichiers, 598,2 Mio), rotation WAL à 02:58:07Z (deux fichiers de 537 Mio apparents),
fin d'indexation d'un seul segment `540302fd…` à 03:34:20–36Z (112 fichiers, 658,3 Mio apparents).
**Une construction de cliché n'écrit pas 160–220 Gio sur le disque de données : 0,595 GiB mesurés
par le cgroup.** Détail : `q29_night_sampler_20261227.md`.

Ce qui reste vrai des chiffres d'hier : le **cumul cgroup** (2,97 j : 1 545 Gio lus / 574 Gio écrits)
et le calcul du résidu écrit (≈ 480–510 Gio). Ce qui change : ce résidu **n'est pas celui du
conteneur**. Le disque **dispositif** en voit plus que le cgroup :

| Compteur | Depuis | Lu | Écrit | Rapport |
|---|---|---|---|---|
| Dispositif `sde` (`/proc/diskstats`, boot VM 23/12 13:43:59Z → 27/12 05:07:01Z) | boot | **2 952,40 Go** | **1 132,23 Go** | — |
| Cgroup `8:64` du conteneur (créé 23/12 13:48:16Z → même instant) | création | **1 898,44 Go** | **651,49 Go** | — |
| **Dispositif / cgroup** | — | — | — | **1,555 lu · 1,738 écrit** |
| Cgroup racine (VM, `io.stat` racine 05:10:34Z − conteneur) | boot | ~1 054 Go | **~481 Go** | — |

Seul cgroup enfant > 1 Go sur `8:64` : le conteneur `qdrant_production`. Donc **~481 Go écrits depuis
le boot sont dans la racine du cgroup (I/O des threads du noyau, non imputés au conteneur)** — c'est
là qu'il faut Chercher le « résidu écrit ». Au même moment (05:07:01 → 05:09:02Z, 121 s) le
dispositif servait 441 Mio lus / 503 Mio écrits pendant que le cgroup n'en comptait que 16,2 / 12,8
Mio (27× et 39×), puis 0 octet jusqu'à 05:10:34Z. **L'échantillonneur ne nomme pas le processus qui
fait ces I/O : l'observation par thread (12 min, 05:16 → 05:28Z, `q29_vm_io_watch.sh`) est en cours
au moment de cette mise à jour.**

Deux autres corrections d'instrument :

- **`io.stat` du cgroup a une ligne `8:32` = swap** (`/dev/sdc`, `/proc/swaps` 33 554 432 Ko) :
  43,10 Go écrits / 31,43 Go lus depuis la création, **4 096 o par I/O exactement** (pages). L'analyse
  d'hier n'avait lu que `8:64`.
- **L'archive est un tar épars** (`lib/common/common/src/tar_ext.rs` l. 122,
  `.tap_mut(|tar| tar.sparse(true))`, v1.20.2 commit `23065a0b`) et `snapshot_files`
  (`lib/segment/src/segment/snapshot.rs` l. 273+) y ajoute les **fichiers bruts** : donc l'archive
  ≈ **Σ blocs alloués** (402,50 Go apparents alloués pour 432,46 Go apparents, 67 227 fichiers,
  600 segments) − WAL 0,92 = **401,58 Go** pour une archive de 401,48 Go (écart 0,1 Go). La moitié
  des lectures manquante au cgroup (187,74 GiB vus pour ~402 Go de blocs lus) est dans les I/O
  racine du même disque.

Conséquence pratique : **toute attribution « qui consomme le disque de données » doit lire
`/proc/diskstats` (dispositif), pas seulement `io.stat` du cgroup** ; les cumuls « régime
31 GiB/jour écrits / 29 lus » de l'étude sont des minima (dispositif = 1,555× / 1,738× plus).
Le 26/12 : construction 01:17:13Z → 04:20:20Z (≈ 3 h 03), archive 396 363 544 064 o ; le 27/12 :
8 254 s (2,29 h), archive 401 484 554 752 o, écrite à **46,39 Mio/s**.

---

## 3. Amont : ce que v1.20.3 / v1.20.4 / v1.21.0 apportent — et ce qu'elles ne changent pas

- **v1.20.3** (01/12) et **v1.20.4** (15/12, « Fix consensus getting stuck when deleting a named
  vector from a collection with deferred points ») : correctifs ciblés, rien qui touche notre usage.
- **v1.21.0** (21/12 17:30Z), notes de version lues ; ce qui nous concerne :
  - **#11587 + #12123 — « Less write amplification from the merge optimizer under continuous
    ingest »** : règle du « max-share » (`MAX_MERGE_INPUT_SHARE_PERCENT = 70` dans
    `merge_optimizer.rs`), `longest_balanced_prefix`, lot exempté jusqu'à un seuil d'indexation,
    exemption d'un lot qui atteint à lui seul le nombre de segments cible, `DEFAULT_MAX_SEGMENT_PER_CPU_KB`
    256 000 → 332 800. « Collections with an explicit `max_segment_size` are unaffected » (nous en
    avons un : 512 000).
  - **#11895, #11896, #12148 — absorption du segment temporaire** d'une optimisation ou d'un cliché
    dans le segment appendable (`lib/shard/src/segment_holder/absorb.rs`, nouveau ;
    `temp_segment_absorb_max_points`) ; #12148 corrige une perte de données trouvée par crasher.
  - **#11919, #12035, #12084** optimisation des grandes collections sur disque accélérée ;
    **#11820 / #12222 / #12227** PiPNN par défaut (`indexing_algorithm: auto`, « rien n'est
    reconstruit à la montée de version ») et reconstructions d'index plus rapides ;
    **#12152 / #12213** « ne pas bloquer les écritures pendant la recréation des optimiseurs » ;
    **#12031** optimisation bloquée sur des valeurs NaN/infinies ; **#12032** rejet des vecteurs
    NaN/infinis à l'écriture ; **#12046** limites HNSW (`m`/`payload_m` ≤ 2048, `ef_construct`
    ≤ 10 000 — **nos 32 / 200 restent admis**) ; #11554 `indexing_effort` ; #12171/#12180/#12272
    `rescoring_strategy`.
  - **Dépréciation à connaître** : en 1.22.0 l'image Docker devient *distroless* et **perd son
    shell** ⇒ nos instruments `docker exec … sh -c` du fork devront passer par autre chose (API,
    `/proc` côté VM) avant cette montée-là.
  - Notes de mise à niveau : « Collections created on 1.21 can be rolled back only to 1.20.2 or
    later » ; « Storage from before Qdrant 0.6.0 is no longer migrated » (`version.info` mesuré :
    `0.6.0`) ; page d'upgrade : `https://qdrant.tech/documentation/upgrades/#upgrading-to-v121`.
- **Ce que la montée NE change PAS (décide le reste du plan)** : `indexing_optimizer.rs` est
  **identique octet pour octet** entre v1.20.2 et v1.21.0 (taille 8 355 o, sha1
  `5fcf3b9b2fc7a206211cc34d7e13ca2a8f57e6ba` aux deux tags) ⇒ la règle d'appariement
  « plain 600 + plus petit indexé » qui produit le turnover de § 2.1 **survit à la montée**. Les
  correctifs v1.21 portent sur le **MergeOptimizer** (qui, chez nous, ne peut pas fusionner deux
  segments au plafond : 2 × 500 Mio > 512 000 KB) et sur le segment temporaire.

### État du fork par rapport à l'amont (26/12, après `git fetch upstream --tags`)

- base Rust du fork : **v1.20.0** (`222b2e44ab1c`, 21/10) ; `upstream/master` = **v1.21.0**
  (`59dc45d10`, 21/12) ⇒ **544 commits de retard**, 288 en avance.
- hors `myia_qdrant/`, le fork n'a modifié que `.gitignore` et `CLAUDE.md` (517 +/95 − au total)
  ⇒ une fusion amont est quasi mécanique (conflits attendus : ces deux fichiers seulement).
- l'image est **tirée de Docker Hub** (`qdrant/qdrant:v1.20.2`), pas construite depuis le fork : la
  « sync upstream » est un geste de propreté du dépôt, sans effet sur le moteur en marche.

---

## 4. Options de configuration (ce que « config idéale » veut dire ici)

| # | Levier | Effet attendu | Coût / risque | Réversible ? |
|---|---|---|---|---|
| A | **Image v1.20.2 → v1.21.0** | correctifs de fusion, absorption du temporaire, PiPNN par défaut (constructions plus rapides), corrections NaN ; **ne change pas le turnover** (§ 3) | une coupure (recréation) ; retour possible vers v1.20.2 | oui (re-pin du tag) |
| B | **`indexing_threshold` 6 000 → 51 200 KB** (600 → 5 120 vecteurs) | événements de réécriture **÷ ~8,5** (≈ 630/jour → ~75/jour) ; brassage du cache ÷ ~8 ; le segment plain monte à ~50 MB en RAM (balayage linéaire par requête : ~25 M de multiplications, de l'ordre de la ms) ; chaque pas réécrit le même volume | segment non indexé plus gros (latence de requête à surveiller) ; `max_segment_size` doit rester > 2 × seuil | oui (PATCH) |
| C | **`max_segment_size` 512 000 → 1 024 000 KB** | **595 → ~300 segments** : moitié moins de graphes HNSW à sonder par requête, ~8 Gio d'index de payload en moins ; graphe deux fois plus grand par segment (meilleure connectivité) | chaque pas de réécriture travaille sur ~1 Go (cache ×2) ; construction d'un segment plus longue (~15 s) | oui (PATCH ; effet progressif) |
| D | `hnsw_config` m 32 / ef_construct 200 | garde la qualité actuelle | m/ef_construct plus bas = recall en baisse ; plus haut = constructions plus lentes | oui (mais rebâtit les index) |
| E | `datatype: float16` | `matrix.dat` 291 → 146 Gio : moitié moins d'octets froids à relire au rescore | **recréation de la collection** (config de vecteur) ; changement lourd | non (re-création) |
| F | `default_segment_number`, `deleted_threshold`, vacuum | sans effet ici : le nombre de segments est fixé par `max_segment_size` (§ 1.1) ; supprimés 20 743 vecteurs (≤ 5 % par segment) ⇒ pas de vacuum | — | — |

**Recommandation de la lane** : **A puis B**, mesurés séparément ; **C** ensuite si B tient ses
critères ; **D** inchangé ; **E** seulement sur GO explicite, avec runbook de recréation (hors
périmètre de ce cycle).

---

## 5. Plan de déploiement ordonné (une valeur à la fois, mesure avant/après)

Préconditions communes à chaque étape : sauvegarde vérifiée (`SAVERIFY: OK` sur le dernier cliché) ;
**aucun envoi Drive en vol** ; fenêtre annoncée sur `workspace-qdrant` avant le geste ; `docs/`
`reports/` mis à jour ; rollback écrit à l'avance ; jamais pendant une construction de cliché.

### Étape 1 — Image v1.20.2 → v1.21.0 (A)
1. PR fork : tag dans `myia_qdrant/docker-compose.production*.yml` (+ students) — changement de
   code seul, aucun effet avant le geste.
2. Pré-vol : `SAVERIFY: OK` sur le cliché du jour ; `saverify` inventaire ; F: ≥ 550 Gio libres ;
   pas d'envoi en vol ; `docker inspect` : Created/StartedAt notés ; points avant.
3. Geste (fenêtre annoncée, ~5 min de coupure) : `compose down && up -d` (overlay pathfix, porte
   sentinelle inchangée) ; noter `Created` et l'heure.
4. **Critères d'acceptation** (mesurés à +30 min et +2 h) :
   - 120/120 collections récupérées, **0 erreur de récupération** ; `roo_tasks_semantic_index`
     `green`/`ok` ; points ≥ points avant − 0 (ingest en plus tolérée) ;
   - 594 + 1 segments (pas de vague de reconstruction : « rien n'est reconstruit à la montée ») ;
     binaire `two_bits` intact ; `shard_number 1` ; WAL relu sans erreur ;
   - data plane : 0 × 5xx, part des `PUT` > 5 s **non aggravée** vs la fenêtre de référence ;
   - chemin sémantique : inférence réelle 2560 dims, KPI `fallback_used: false` ;
   - recall : la référence archivée du 26/11 (0,946) re-mesurée par la même méthode ≥ **0,90** ;
     p90 vecteur ≤ 0,5 s (hors requête froide).
5. **Rollback** : re-pin `v1.20.2` + `compose down && up -d` (règle amont : une collection créée en
   1.21 ne redescend qu'à ≥ 1.20.2 ; les nôtres sont antérieures). Critère de rollback : perte de
   points, erreur de récupération, 5xx ou latence aggravée.

### Étape 2 — `indexing_threshold` 6 000 → 51 200 KB (B)
1. `PATCH /collections/roo_tasks_semantic_index` `{"optimizer_config":{"indexing_threshold":51200}}`
   (réversible ; aucun effet rétroactif : le segment plain en cours finit sa croissance sous l'ancien
   seuil ou bascule au prochain événement).
2. **Mesures avant/après** (mêmes instruments, 30 min chacun) : nombre d'événements d'optimiseur par
   heure (apparitions de `temp_segments/`), Gio écrits/lus par jour (`io.stat`), p90/p99 des
   `scroll`/`query` du journal d'accès, part des `PUT` > 5 s, `file`/`file_mapped` du cgroup,
   `total_optimized_points` par heure.
3. **Critères d'acceptation** : événements ÷ ≥ 5 ; écrits/jour non aggravés ; p90 vecteur non
   aggravé (les requêtes balaient un segment plain plus gros) ; 0 × 5xx ; points inchangés.
4. **Rollback** : PATCH `indexing_threshold: 6000`.

### Étape 3 — `max_segment_size` 512 000 → 1 024 000 KB (C), si B tient
Attendu : segments 595 → ~300 (par fusion progressive du MergeOptimizer, sur plusieurs heures) ;
mêmes critères ; rollback PATCH 512 000.

### Étape 4 — Fork : sync amont et tag de l'image (branche dédiée)
`git merge upstream/master` (544 commits, v1.20.0 → v1.21.0), conflits attendus sur `.gitignore` /
`CLAUDE.md` seulement ; PR distincte, sans effet sur le moteur en marche.

### Ce qui n'est PAS demandé au user
Aucune question ouverte n'est créée par cette étude : Q29 est close (lettre relayée) ; Q30 (disque F:
et rétention) et Q28 (levier mémoire) restent les seules ouvertes au registre.

---

## 6. Sources et reproductibilité

- Collection : `GET /collections/roo_tasks_semantic_index` (13:07Z), `GET /telemetry?details_level=6`
  (13:07Z, rerelu 14:07Z) — sorties dans `.tmp/_26dec_1217/q29_collection.json`, `q29_telemetry6.json`.
- Census : `find … -printf` + `du -sb`, 595 segments (`q29_census_*`).
- Séries : `q29_io_series.sh` (2 min, 13:30→14:14Z), `q29_dirty_series.sh` (10 s), `q29_mem_series.sh`
  (5 s), `q29_watch.log` (30 s, 13:14→13:24Z), `q29_recent.sh` (fichiers modifiés/créés depuis le
  23/12), `q29_night_series.sh` (27/12 00:55→04:45Z, armé).
- Journal d'accès 26 h : `access_26dec_1330_full.log` (25/12 11:40:12Z → 26/12 13:30:36Z).
- Code : tags `v1.20.2` et `v1.21.0` de `qdrant/qdrant` (fichiers dans `.tmp/_26dec_1217/src/…`,
  diffs `diff_*.diff`) ; notes de version `rel_v1.20.3.md`, `rel_v1.20.4.md`, `rel_v1.21.0.md` ;
  PR #11587, #12123, #11895, #11896, #12148, #11919, #12035, #12084, #12046, #11820.
- Rapport de référence quantization : `myia_qdrant/reports/bq_switch_20261126_two_bits.md`.

# Q29 — Dépouillement de l'échantillonneur nocturne du 27/12 (erratum du §2.4 de l'étude)

Date : 2026-12-27 (mesures 00:55 → 05:28Z). Étude : `study_q29_index_config_20261226.md` (§2.4).
Lane : myia-ai-01:qdrant. Tout est lecture seule ; aucune configuration touchée.

## Ce que l'échantillonneur devait trancher

L'étude du 26/12 laissait un écart non attribué : le cgroup de `qdrant_production` avait écrit
574 Gio en 2,97 j, dont le calcul laissait **≈ 480–510 Gio « résidu écrit »**, soit ~160–170 Gio par
construction de cliché, et le relevé du 23/12 (377,2 Gio lus / 238,0 Gio écrits) suggérait
~160–220 Gio écrits par construction. `q29_night_series.sh` (tâche de fond `bldujy2qg`) a échantillonné
toutes les ~2 min, du 27/12 00:55:01Z au 04:43:43Z (115 échantillons) : `io.stat` de `8:64` + `memory.stat`
du cgroup conteneur + `nseg`/`ntemp`.

## Le cliché du 27/12 (journal nightly, heure locale +1)

| Événement | Heure locale | UTC |
|---|---|---|
| Départ (30 708 977 points, green) | 02:17:02 | 01:17:02 |
| Archive stockée sur F: (mtime), **401 484 554 752 o** | 04:34:36 | 03:34:36 |
| `.checksum` (mtime) | 05:06:42 | 04:06:42 |
| NO-TRANSIT + envoi Drive tentative 1/2 | 05:06:41 | 04:06:41 |

Le POST create a répondu 500 mais le cliché est complet (erreur connue sur le bind F:, voir
`snapshot_backup_selftest.ps1` T-recovery). Construction : 01:17:02 → 03:34:36Z = **8 254 s (2,29 h)**,
archive écrite à **46,39 Mio/s**. Pour mémoire, 26/12 : 396 363 544 064 o, construction 01:17:13 →
04:20:20Z (3 h 03).

## Série de 115 échantillons (cgroup, `8:64` = sde)

| Phase | Intervalle (UTC) | Durée | Lu (cgroup) | Débit lu | Écrit (cgroup) | Débit écrit |
|---|---|---|---|---|---|---|
| P0 avant build | 00:55:01 → 01:17:05 | 1 324 s | 1,10 GiB (1,19 GB) | 0,85 MiB/s | 0,55 GiB (0,59 GB) | 0,43 MiB/s |
| **P1 build** | **01:17:05 → 03:35:31** | **8 306 s** | **187,74 GiB (201,59 GB)** | **23,15 MiB/s** | **0,595 GiB (0,639 GB)** | **0,07 MiB/s** |
| P2 somme de contrôle | 03:35:31 → 04:05:36 | 1 805 s | 0,45 GiB | 0,26 MiB/s | 1,06 GiB | 0,60 MiB/s |
| P3 envoi | 04:05:36 → 04:43:43 | 2 287 s | 0,91 GiB | 0,41 MiB/s | 0,74 GiB | 0,33 MiB/s |
| TOTAL | 00:55:01 → 04:43:43 | 13 722 s | 190,21 GiB (204,23 GB) | — | 2,95 GiB (3,16 GB) | — |

- P1 : 1 850 806 lectures (106,4 Kio/I/O en moyenne), 30 113 écritures (20,7 Kio/I/O) ; débit lu par
  pas : min 11,50 / p50 23,05 / p90 25,85 / max 31,39 Mio/s (n = 69).
- `memory.stat` pendant P1 : `anon` 29,56 → 28,40 GiB ; `file` 26,78 → 27,64 GiB ; **`file_mapped`
  26,75 → 0,25 GiB** (les index mmapés sont évincés du cache de pages par la construction).
- Effondrements du cache fichier (chute ≥ 10 GiB en un pas) : 01:57:13Z 29,32 → 1,84 ; 02:33:19Z
  29,35 → 5,61 ; 03:07:25Z 29,19 → 2,57 (en P1) ; 03:43:32Z 27,65 → 0,31 (après). `anon` 28,06–29,59 GiB ;
  anon+file max 57,86 GiB pour une limite conteneur de 60 GiB (64 424 509 440 o). `memory.events` :
  low 0, high 0, **max 8 088 529**, oom 0, oom_kill 0. `memory.pressure` : some 184 s, full 167 s.
  `file_dirty` max 7,3 MiB.
- `nseg` 599 → 600 (le segment `540302fd…`), `ntemp` 0 sur tous les échantillons.

## Ce qui a été écrit pendant la construction — postes nommés

`find … -type f -exec stat -c '%s %b %Y %n'` dans le conteneur : 67 227 fichiers, 600 segments ;
**apparent 432,46 Go, alloué 402,50 Go** (écart 29,96 Go : `payload_storage/page_2.dat` 13,68 Go de
trous ; 22 familles `payload_index/<id>-<champ>-null…` 0,63 Go apparentes chacune, allouées 0 ;
WAL 0,69 ; tracker 0,14). `matrix.dat` : 599 fichiers, 315,19 Go, aucun trou.

Fichiers modifiés entre 01:17:02Z et 04:40:00Z : **1 328 fichiers, 2,398 Go apparents / 1,680 Go
alloués**.

- 01:10–01:20Z : 1 186 fichiers, 598,2 Mio apparents — vidage des métadonnées des 600 segments au
  démarrage du build (600 × `payload_storage/tracker.dat` 0,632 Go ; 600 × `page_0/1/2.dat` 0,034 Go ;
  599 × `quantized.data` 0,031 Go ; `vector_index/links_compressed.bin` 0,005 Go ; index de payload).
- 02:58:07Z : rotation WAL — `wal/closed-3351239` (537 Mio) fermé, `wal/open-981` (537 Mio apparent,
  0 alloué) ouvert.
- 03:34:20–36Z : 112 fichiers, 658,3 Mio apparents / 617,0 Mio alloués — **un seul segment**
  `540302fd-0404-40a1-97e7-18b0a38621c1` : `matrix.dat` 0,500 Go (mtime 03:34:20Z), `payload_storage/page_*.dat`,
  `quantized.data`, `links_compressed.bin` (mtime 03:34:36Z) — fin de l'indexation d'un segment (et
  mtime du dernier fichier = mtime de l'archive).

**Conclusion : une construction de cliché n'écrit pas 160–220 GiB sur le disque de données ; le
cgroup mesure 0,595 GiB pendant la construction.**

## Taille de l'archive : le tar est épars (code v1.20.2, commit `23065a0b`)

- `lib/common/common/src/tar_ext.rs` l. 122 : `.tap_mut(|tar| tar.sparse(true))` — l'archive est un
  tar **épars**.
- `lib/segment/src/segment/snapshot.rs::snapshot_files` (l. 273+) ajoute les **fichiers bruts** :
  index vectoriels, `vector_storage` (dont `matrix.dat`), quantisés, index de payload, payload_storage,
  id_tracker, segment.json, version.info.
- Donc archive ≈ **Σ blocs alloués** − WAL : 402,50 − 0,92 = **401,58 Go** pour une archive de
  401,48 Go (écart 0,1 Go). La lecture correspondante (~402 Go de blocs) n'est vue qu'à **187,74 GiB**
  par le cgroup : le reste est dans les I/O racine (ci-dessous).

## Le compteur `io.stat` du cgroup ne voit qu'une partie du disque

`/proc/diskstats` de la VM (dispositif `sde`, LABEL qdrant-e) comparé à `io.stat` du cgroup (`8:64`) :

| Compteur | Depuis | Lu | Écrit | I/O lecture (moy.) | I/O écriture (moy.) |
|---|---|---|---|---|---|
| Dispositif `sde` (`/proc/diskstats`, boot VM 23/12 13:43:59Z → 27/12 05:07:01Z) | boot | **2 952,40 Go** (2 749,6 GiB) | **1 132,23 Go** (1 054,5 GiB) | 92 063 192 (31,3 Kio) | 8 457 597 (130,7 Kio) |
| Cgroup `8:64` du conteneur (créé 23/12 13:48:16Z → même instant) | création | 1 898,44 Go | 651,49 Go | 53,6 M | 4,4 M |
| **Rapport dispositif / cgroup** | — | **1,555** | **1,738** | — | — |

- `io.stat` du cgroup **racine** (VM) à 05:10:34Z : `8:64` r = 2 952 863 279 104, w = 1 132 754 714 624
  (= diskstats). Seul cgroup enfant > 1 Go sur `8:64` : `/sys/fs/cgroup/docker/fd4304f3…` (= le
  conteneur) ⇒ **~1 054 Go lus et ~481 Go écrits depuis le boot sont dans la racine du cgroup**
  (threads du noyau, non imputés au conteneur).
- Intervalle 05:07:01 → 05:09:02Z (121 s) : cgroup lu 16,2 Mio / écrit 12,8 Mio ; dispositif lu
  **441,1 Mio** / écrit **502,8 Mio** (5 124 lectures à 88,2 Kio, 2 776 écritures) → 27× / 39×.
  Puis 0 octet de 05:09:02 à 05:10:34Z.
- `io.stat` du conteneur : `8:32` = **swap** (`/dev/sdc`, type swap, `/proc/swaps` 33 554 432 Ko) —
  43,10 Go écrits / 31,43 Go lus depuis la création, **4 096 o par I/O exactement** (pages) ;
  `8:96` = sdg 0,4 Go ; `7:1` = loop 1,3 Mo. L'étude n'avait lu que `8:64`.
- VM à 05:07Z : MemAvailable 50,1 Go (47,8 GiB), SwapFree 16,1 GiB ; `pswpin` 150 765 056 pages,
  `pswpout` 197 241 159 pages (depuis le boot). Noyau `6.6.87.2-microsoft-standard-WSL2` ; `sde`
  read_ahead_kb 128, max_sectors_kb 1280, logical_block_size 512, scheduler `none`.

## Conséquence pour l'étude (§2.4 réécrite)

1. Une construction n'écrit pas 160–220 GiB dans le conteneur (0,595 GiB mesurés). Le « résidu écrit »
   de l'étude existe sur le **dispositif** : ~481 Go écrits depuis le boot hors cgroup conteneur
   (~120 Go par construction, 4 constructions depuis le 23/12) — dans les I/O racine (noyau).
2. La lecture d'une construction (187,74 GiB vus au cgroup) est la moitié des ~402 Go de blocs
   que l'archive éparse exige ; l'autre moitié est dans les I/O racine du même disque.
3. Les cumuls « régime 31 GiB/jour écrits / 29 lus » de l'étude sont des **minima** (dispositif =
   1,555× / 1,738× plus).
4. Toute attribution « qui consomme le disque de données » doit lire `/proc/diskstats`, pas seulement
   `io.stat` du cgroup.

## Observation par thread — premier observateur (namespace PID d'Ubuntu)

`q29_vm_io_watch.sh` (VM Ubuntu root, lecture seule, 05:15:47 → 05:27:47Z, pas 5 s, 138 pas,
730 threads visibles au dernier pas ; sortie `q29_vm_io_watch_long.out`) :

| Mesure sur 715 s | Lu | Écrit |
|---|---|---|
| Dispositif `sde` (`/proc/diskstats`) | 1 992,2 MiB | 1 633,3 MiB |
| Somme `/proc/<pid>/task/<tid>/io` des threads visibles (toutes cibles) | 12 401,3 MiB | 539,0 MiB |
| `sde` − threads (non attribué) | −10 409,1 MiB | 1 094,3 MiB |

- Rafales de `sde`, ~3 min d'écart : 05:21:32Z 439,1 MiB lus / 494,1 MiB écrits (3 662 / 922 I/O) ;
  05:24:24Z 411,4 / 406,9 (3 333 / 676) ; 05:27:26Z 453,7 / 506,3 (3 652 / 785) ; plus 05:23:42Z
  300,0 MiB lus (34 653 I/O, 8,8 Kio par I/O) et 05:16:44Z 215,0 MiB lus (55 040 I/O, 4 Kio par I/O).
  Pendant ces pas, la somme des threads visibles est **< 1 MiB** : aucun processus de la distro
  Ubuntu ne les porte.
- Ce que les threads visibles lisent (git 126,9 MiB, python 34-47 MiB sur les pas de rafale ; 12,4 GiB
  en 12 min, toutes cibles) va sur d'autres disques que `sde` (qui n'en voit que 2 GiB) ; `/proc` io
  ne se découpe pas par dispositif. Plus gros écrits visibles sur tout le créneau : systemd-journal
  10,1 MiB, containerd 1,8, dockerd 0,9.
- **Le processus qdrant n'est pas dans le namespace PID d'Ubuntu.** Sonde `q29_vm_pidns.sh` (entre
  05:27:47Z et 05:29:04Z, deux horloges lues) : 741 threads, PID 1 `systemd`, `containerd` 189,
  `dockerd` 288, `docker-desktop-` 2558 et des CLI `docker` — **aucun `qdrant`**. La distro
  `docker-desktop` (PID 1 `init(docker-des…`, 444 processus, 2 990 threads, même noyau
  `6.6.87.2-microsoft-standard-WSL2` et même `sde` dans `/proc/diskstats`) porte `qdrant`
  (`/proc/20952/comm`, `/proc/4241/comm`). Donc l'observateur Ubuntu ne voit pas les threads du
  conteneur et ne peut pas nommer les auteurs des rafales.
- Second observateur : `q29_dd_io_watch.sh` (sh POSIX, 360 s, pas 5 s, lancé **dans** la distro
  docker-desktop, lecture seule) — même format, sortie `q29_dd_io_watch.out`.

## Second observateur (docker-desktop, 05:29:28 → 05:35:29Z, 69 pas, 2 971 threads visibles)

| Mesure sur 355 s | Lu | Écrit |
|---|---|---|
| Dispositif `sde` (`/proc/diskstats`) | 531,4 MiB | 556,5 MiB |
| Somme `/proc/<pid>/task/<tid>/io` des threads visibles (dont `qdrant` pid 20952) | 22,2 MiB | 132,7 MiB |
| `sde` − threads | **509,3 MiB** | **423,8 MiB** |

- Pas majeur : 05:32:52Z — `sde` **459,4 MiB lus (3 776 I/O) / 420,4 MiB écrits (708 I/O)** ; pendant
  ce pas, les threads `update-N` du processus qdrant (pid 20952) portent < 10 MiB au total
  (update-10 2,6, update-16 0,7, update-67 0,7, update-3 0,7, update-43 0,6, update-49 0,6). Le pas
  suivant (05:32:57Z) : `sde` 6,9 / 110,4 MiB, et le thread **`optimization` de qdrant porte 4,9 lus /
  49,1 MiB écrits** (le reste non attribué). 05:35:08Z : 43,3 MiB lus (10 533 I/O, 4,2 Kio par I/O),
  0 écrit, sans thread.
- Plus gros écrits sur tout le créneau (toutes cibles) : `HTTP` 35,9 MiB (pid 32371), `update-18`
  (qdrant) 13,1, `ThreadPoolExecu` 7,9, apache2 4,6, postgres 4,3, mariadbd 3,7, containerd 3,5.
  Plus grosses lectures : `ThreadPoolExecu` 10,5 MiB, apache2 ~1 MiB.
- **Conclusion du second observateur : même dans le namespace qui voit qdrant, les rafales de
  ~420-500 MiB (lu et écrit) ne sont portées par aucun thread (`sde` 531/557 MiB contre 22/133 MiB
  pour la somme des 2 971 threads).** Ce sont des I/O qui ne s'imputent à aucune tâche visible
  (threads noyau / writeback, non comptés par `/proc/<tid>/io`) — cohérent avec le cgroup racine
  (≈ 481 Go écrits depuis le boot hors cgroup conteneur). Le processus qdrant, lui, bouge à
  l'échelle de quelques MiB par pas (threads `update-N`, `optimization`).
- Les rafales ne sont pas strictement périodiques (05:21:32, 05:24:24, 05:27:26, 05:32:52Z ; rien
  entre 05:29:49 et 05:31:49Z dans le second créneau). **Le processus qui les déclenche n'est pas
  nommé** ; c'est la seule question laissée ouverte par ce dépouillement.
- Note d'instrument : la distro `docker-desktop` n'a ni `bash` (`sh` = busybox), ni `/mnt/d` monté ;
  le script est passé sur stdin (`wsl -d docker-desktop -u root -- sh -s <fichier> <args>`) et sa
  sortie redirigée côté Windows.

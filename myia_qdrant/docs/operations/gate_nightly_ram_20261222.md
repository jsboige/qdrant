# Porte mémoire de la nightly — le minimum de RAM Windows entre 00:30 et 02:00 locales ne prédit PAS la réussite

Mesuré le 22/12/2026 vers 20:15Z, lecture seule. Deux sources croisées : la boîte noire de
Maintenance `D:\maint-blackbox\snapshot-AAAAMMJJ.csv` (colonne `ram_free_gb`, un relevé toutes les
2 min, heure **locale** ; `top5_procs_gb` porte `vmmemWSL` et `Memory Compression`) et les journaux
de la lane `myia_qdrant/backups/snapshot-logs/snapshot-backup-AAAAMMJJ.log` (heure locale).
Instruments versionnés avec cette note (`myia_qdrant/scripts/diagnostics/`, lecture seule, à lancer
avec `python -I`) — chaque chiffre du tableau se rejoue :

```bash
python myia_qdrant/scripts/diagnostics/ram_gate_nights.py 20261208-20261222    # min / max par fenêtre + journal nightly
python myia_qdrant/scripts/diagnostics/ram_vm_hourly.py 20261217-20261222      # RAM libre, vmmemWSL, Memory Compression par heure
python myia_qdrant/scripts/diagnostics/build_load_by_night.py 20261216-20261222 # charge client sur la fenêtre du build (dumps archivés)
python myia_qdrant/scripts/diagnostics/scroll_ua_hourly.py roo_tasks_semantic_index 2026-12-17 2026-12-22   # scrolls par User-Agent
python myia_qdrant/scripts/diagnostics/vector_reads_hourly.py 2026-12-20 00 11   # lectures et requêtes vecteur par heure UTC
```

## Pourquoi cette note

La nightly `Qdrant-Snapshot-Daily` (02:17 locales) est conditionnée depuis le 22/12 au verdict de la
porte mémoire du siège (VERT = 34,5 Go de RAM Windows disponibles), niveau que la machine
n'atteint presque plus ⇒ blocage sans fin. Maintenance propose le 22/12 au soir : **partir si le
minimum de `ram_free_gb` entre 00:30 et 02:00 locales est ≥ 25 Go**, fondé sur cinq nuits
(18-22/12). La lane a rejoué le croisement sur toute la série : les cinq chiffres sont reproduits au
dixième près, et **sept nuits avec une copie produite sous 25 Go** infirment le seuil comme
prédicteur. Maintenance a rectifié à 20:15Z : **le seuil protège la machine, il ne prédit pas la
réussite**.

Deux issues, à ne pas confondre : **copie produite et envoyée** (12 nuits : 08, 09, 10, 11, 13, 15,
16, 17, 18, 19, 20, 21/12 — le 21/12 par le chemin REUSE, après un build de plus de 8 h) et **build
resté sous 8 h** (11 nuits : les mêmes sauf le 21/12). Les 12, 14 et 22/12 n'ont laissé aucune copie.

## Le tableau (RAM Windows libre, heures locales)

| Nuit | min 00:30–01:07 (fenêtre jugée) | min 00:30–02:00 | min 02:15–09:00 | cliché créé | build | envoi | issue |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 08/12 | 19,10 | 13,83 | 14,82 | 06:00:13 | 223,2 min | 515,4 min | done |
| 09/12 | 17,33 | 17,33 | 20,25 | 06:17:03 | 240,0 min | 527,1 min | done |
| 10/12 | 22,06 | 15,51 | 7,42 | 06:22:59 | 245,9 min | 507,7 min | done |
| 11/12 | 22,58 | **7,14** | **1,74** | 05:47:40 | 210,7 min | 575,1 min | done |
| 12/12 | 23,14 | 17,52 | 14,55 | — | — | — | panne Windows Update |
| 13/12 | 21,45 | 21,45 | 17,54 | 05:47:08 | 210,1 min | 569 min | done |
| 14/12 | 27,45 | 27,45 | 24,47 | — | — | — | tuée par le redémarrage WU |
| 15/12 | 25,03 | 25,03 | 21,76 | 07:31:54 | 314,9 min | 584,7 min | done |
| 16/12 | 31,23 | 28,00 | 25,39 | 06:32:00 | 255,0 min | 592,4 min | done |
| 17/12 | 24,55 | 20,28 | 16,02 | 06:24:59 | 247,9 min | 548,2 min | done |
| 18/12 | 34,31 | 25,82 | 20,36 | 06:25:45 | 248,7 min | 571 min | done |
| 19/12 | 30,88 | 29,43 | 23,00 | 07:19:54 | 302,9 min | 570,7 min | done |
| 20/12 | 26,36 | 26,16 | 23,29 | 09:00:29 | 403,4 min | 584,3 min | done |
| 21/12 | 23,90 | 22,93 | **3,32** | — (timeout 28 800 s) | > 8 h | 669,7 min | cliché récupéré (REUSE), envoyé |
| 22/12 | 20,21 | 19,77 | **1,35** | — (timeout 28 800 s) | > 8 h | — | rien laissé, archive perdue au crash Docker |

## Ce qui tient et ce qui ne tient pas

- **Ce que chaque seuil aurait fait sur les 15 nuits** (calculé par script sur le tableau) :
  **25 Go** — 6 nuits laissées partir (14, 15, 16, 18, 19, 20/12 : 5 réussies + celle du 14/12,
  tuée par le redémarrage), **9 annulées, dont 7 nuits avec copie** (08, 09, 10, 11, 13, 17,
  21/12) ; la partition est la même sur 00:30–01:07 et sur 00:30–02:00. **15,3 Go** — sur la
  fenêtre réellement jugée (00:30–01:07, contrôle à 01:07) : 15 laissées partir, **0 annulée** ;
  sur 00:30–02:00 entier, il aurait annulé le 08/12 (13,83) et le 11/12 (7,14), toutes deux avec
  copie.
- **Le seuil de 25 Go avant le départ n'est pas un prédicteur** : 7 nuits avec copie en dessous
  (08, 09, 10, 11, 13, 17, 21/12 — celle du 21/12 par REUSE, après un build de plus de 8 h), la
  plus basse à **7,14 Go**. Une nuit avec copie sous 25 Go existe donc — réponse à la question
  posée par Maintenance.
- **Ce qui distingue les deux builds qui ont dépassé 8 h (21 et 22/12)** : la **mémoire PENDANT le
  build**. Windows tombe à 3,32 Go (21/12) et 1,35 Go (22/12), alors que tous les builds restés
  sous 8 h tiennent ≥ 7,42 Go dans la fenêtre 02:15–09:00, **sauf le 11/12 (1,74 Go, build en
  210,7 min)** ⇒ une association, pas une loi. `vmmemWSL` monte pendant les deux nuits (21/12 :
  112,6–124,4 Go de 04 h à 09 h ; 22/12 : 105,5–118,0 Go de 07 h à 08 h), mais le 17/12 (copie
  produite) tient aussi 90–103 Go de 06 h à 08 h avant de toucher 61,7 Go à 09 h : le niveau de la
  VM seul ne sépare pas. `Memory Compression` non plus (2,4 Go le 17/12 à 06 h et 07 h). Mécanisme
  de l'effondrement NON établi par la lane.
- **La charge client ne croît pas avec la durée du build** (PUT/min, `build_load_by_night.py`,
  dumps dédupliqués) : 17/12 **5,99** (247,9 min) · 18/12 **5,82** (248,7) · 19/12 **5,42**
  (302,9) · 20/12 **5,95** (403,4) · 21/12 **5,71** (753,3) · 22/12 **4,30** (482,5).
  **Un afflux d'écriture est écarté** comme cause de l'allongement 17 → 20/12.
- **La taille du cliché croît peu** (calculé par script) : **+1,44 % · +1,20 % · +1,68 % · +1,71 %**
  par nuit (320,5 → 325,1 → 329,0 → 334,5 → 340,3 Go, 17 → 21/12) quand la durée du build gagne
  **+0,3 % · +21,8 % · +33,2 %** ; du 17 au 20/12 : taille **+4,4 %**, durée **+62,7 %** ;
  **segments 528 (19/12 00:24Z) → 536 (20/12 06:21Z)**, 544 → 546 (21/12) — pas d'explosion
  de segments.
- **L'allongement 17 → 20/12 reste SANS cause établie.** Pistes mesurées non concluantes :
  - **20/12** : **0 écriture lente** sur 2 400 PUT dans la fenêtre du build (01:17:02 → 08:00:29Z,
    `build_load_by_night.py`) ; requêtes vecteur par heure UTC, 01Z → 06Z : **4 · 0 · 1 · 1 · 1 ·
    6**, dont > 5 s : 2 · 0 · 1 · 1 · 0 · 1 ; **lectures > 5 s par heure : 4 · 0 · 1 · 1 · 0 · 1**
    (`vector_reads_hourly.py`) ⇒ pas de tempête de lectures lentes observée.
    `Memory Compression` culmine à 20,1 Go à 02 h locales (et 25,1 Go le 19/12 à 02 h) : non
    discriminant.
  - **21/12** : le régime 408/400 de la voie d'écriture commence à **05:38:56Z** (06:38 locales),
    **après** la chute de mémoire de 05 h locales ; la nuit est dominée par ce blocage
    (6 h 22, rouverte 12:01:30Z), il n'explique pas le début.
  - **22/12** : **avalanche de `scroll` clients sur la cible** pendant le build — 2 158 dans
    l'heure 01Z (1 071 le 21/12, 372 le 17/12), **4 018 dans 02Z**, 574 dans 03Z, 1 080 dans 04Z,
    **3 544 dans 05Z**, 3 069 dans 06Z — pendant que les PUT tombent à 100 puis 103 par heure
    (heures 05Z et 06Z, contre 300-500 en régime). **Statuts sur la fenêtre du build
    (01:17:06 → 09:19:34Z) : 2 077 PUT (`build_load_by_night.py`) — 729 `wait=true` et 1 348
    `wait=false` ; 1 `wait=false` en 400 ; 112 > 5 s (111 en 200, 1 en 400) ; 0 × 408 ; AUCUN 200
    entre 58 et 62 s**
    ⇒ pas de `wait_timeout` à 60 s et pas de refus 408 : ce n'est PAS la forme du blocage du
    20→21/12 (408 = horloges épuisées) ; ce sont des écritures ralenties, pas tenues ni rejetées.
    **Ces scrolls ne sont PAS les parcours de couverture `codebase_search`** : ceux-ci portent sur
    les collections `ws-*`, pas sur `roo_tasks_semantic_index` ; origine non identifiée (une seule
    adresse client `172.18.0.1`). À rapprocher des rattrapages d'indexation RSM après le blocage
    d'écriture de la nuit précédente — SUPPOSÉ, non prouvé. **Origine mesurée plus tard dans la
    soirée : voir § suivant.**
- **Instrument** : `read_episodes.py` / `clean_window.py` sur les dumps archivés, déduplication par
  ligne exacte ; heures du journal nightly locales (+01:00), journal d'accès UTC.

## Ce que la soirée a ajouté (20:25Z — Maintenance, mesures croisées)

- **Les `scroll` de la nuit du 22/12 viennent en partie de l'indexation RSM** (phase
  « contentHash preflight », journalisée `scrollBatches`) : RAPPORTÉ par Maintenance pour le siège
  ai-01 seul, en supposant un lot = une requête scroll (code non lu par eux) : **01Z 144 / 2 158 ·
  02Z 350 / 4 018 · 04Z 1 / 1 080 · 05Z 17 / 3 544 · 06Z 73 / 3 069**. À 02Z ai-01 émettait 350
  contre **14 à 53** les nuits du 17 au 21/12 (fourchette corrigée par Maintenance). Le gros vient
  d'ailleurs — SUPPOSÉ : les indexeurs des autres machines via le proxy IIS (journaux IIS non lus,
  droits administrateur absents). Maintenance a proposé le champ `User-Agent` du journal d'accès pour
  séparer les clients ; mesuré par la lane, **il ne sépare aucun client** (point suivant).
- **Exécutions de CI CoursIA créées entre 02Z et 06Z** : **6 072 le 22/12** contre **1 801 à 3 251**
  les cinq nuits d'avant (RAPPORTÉ, fourchette corrigée) — plausible pour la croissance de la VM
  cette nuit-là ; **le 21/12 est dans la moyenne au moment où la VM grossit ⇒ la CI ne l'explique
  pas**. Aucun relevé par conteneur n'existe pour les nuits passées ; le premier est en cours.
- **Le `User-Agent` du journal d'accès ne sépare AUCUN client** (mesuré, `scroll_ua_hourly.py`,
  dumps archivés dédupliqués, heures 00Z → 09Z) : **100 % des `scroll` de la cible portent
  `qdrant-js/1.20.0`** — 17/12 : 4 800 sur 4 800 ; 22/12 : 17 635 sur 17 635 ; les `PUT /points`
  aussi (17/12 : 3 724 ; 22/12 : 2 886, tous `qdrant-js/1.20.0`). Avec l'adresse
  unique `172.18.0.1` (traduction Docker), **le serveur ne peut pas attribuer ces scrolls à un
  siège** : la réponse est côté client (journaux RSM des autres machines) ou dans les journaux IIS
  (droits administrateur).
- **Seuil révisé pour la nuit du 23 → 24/12 : 15,3 Go** de minimum entre 00:30 et la lecture de
  01:07 (= hors ROUGE de la porte mémoire) — à 25 Go, sept nuits avec copie auraient été annulées.
  **Cette nuit (22 → 23/12) : 25 Go, inchangé**, VM déjà à 123 Go (comme pendant les deux builds
  qui ont dépassé 8 h).
- **La réduction des runners CoursIA N'EST PAS ACQUISE** : Maintenance la demandera le 23/12 avec
  les relevés de la nuit, réponse donnée à la lane avant 20 h locales.

## Règle appliquée pour la nuit du 22 → 23/12

Posée par Maintenance (messages 20:15Z et 20:25Z), appliquée par la lane, **non présentée comme
mesurée** : au contrôle de **01:07 locales** (one-shot `f33e837d` — il remplace `462f9065`, dont le
texte portait l'ancienne règle « verdict ROUGE ou mémoire disponible < 25 Go »), lancer l'instrument
sur la série **00:30 → 01:07** ;
**minimum < 25 Go ⇒ dry-run posté puis `Disable-ScheduledTask`**, vérifié par `State` + `schtasks`
(jamais `NextRunTime`) ; réarmement au sweep de 06:17Z si aucun run en vol et F: ≥ 550 Go.
Le verdict est celui de l'instrument, rien d'autre : **exit 0 = la nightly part à 02:17 ; exit 1, 2
ou 3 = elle ne part pas** (dry-run posté, puis désarmement ; en 2 ou 3, Maintenance est prévenu :
accord donné pendant la soirée du 22/12 — « pas de mesure = pas de départ cette nuit »). Aucune
lecture de la soirée ne vaut décision : à 16–19 Go disponibles vers 20 h (minimum 9,07 Go mesuré
entre 20:30 et 21:13 locales), le départ est peu probable, mais seules les lectures de 00:30 → 01:07
tranchent.
**Nuit du 23 → 24/12 : seuil abaissé à 15,3 Go (hors ROUGE)** ; la réduction des runners CoursIA
(≈ 18 Go dans la VM) est **demandée, non acquise** — réponse attendue avant 20 h locales.
Maintenance relève la mémoire de chaque conteneur toutes les 15 min cette nuit.
Instrument de la lane, versionné : `python -I myia_qdrant/scripts/diagnostics/gate_ram_check.py
20261223 25 00:30 01:07` au contrôle de 01:07 (`… 20261223 25 00:30 02:00` au sweep de 06:17Z pour
la nuit écoulée). Il lit `D:\maint-blackbox\snapshot-<jour>.csv` et ne décide rien. Codes de sortie :
**0** = GO (minimum ≥ seuil) · **1** = HOLD (minimum < seuil) · **2** = aucune mesure (fichier absent,
aucun relevé dans la fenêtre, argument invalide) · **3** = série en retard (dernier relevé du jour de
plus de 10 min : mesure partielle ou sonde aveugle). 2 et 3 se traitent comme HOLD sans conclure.
Prouvé par exécution sur ses sept chemins (22/12 20:32Z) : fenêtre 20:30 → 21:13 du 22/12, 22 relevés,
minimum **9,07 Go à 21:09:29**, `HOLD`, exit 1 ; série en retard → exit 3 ; nuit du 18/12 → `GO`
25,82 Go, exit 0 ; nuit du 21/12 → `HOLD` 22,93 Go, exit 1.

### Deuxième série, pour la nuit du 23 → 24/12 seulement (`--fallback`)

Accord de Maintenance en soirée du 22/12 : **une série muette ne doit pas coûter une troisième nuit
sans copie**. Si la boîte noire manque ou retarde (code 2 ou 3), lire la série indépendante
`C:\ProgramData\maint-scripts\logs\commit-pressure\commit-<jour>.csv` (relevé toutes les **5 min**,
`ts_utc` en **UTC**, colonne `avail_gb`). Le fichier est nommé par jour **local** (mesuré :
`commit-20261222.csv` va de `2026-12-21T23:02:07Z` à `2026-12-22T21:12:12Z`) et ses lignes sont en
UTC, donc à cheval sur deux dates UTC : le lecteur les convertit en heure locale, garde le jour
demandé et la fenêtre 00:30 → 01:07 locales. Commande : `… gate_ram_check.py 20261224 15.3 00:30
01:07 --fallback` ; codes ajoutés **4 = GO** et **5 = HOLD** (décidés sur la série de secours) ;
**2 ou 3 = aucune des deux séries** ⇒ pas de départ, et Maintenance prévenu. Sans `--fallback`, la
série de secours n'est jamais lue (règle de la nuit du 22 → 23/12 = boîte noire seule).
**Biais mesuré de la série de secours** (9 nuits où les deux existent, 14 → 22/12) : même grandeur
(18/12 00:27 locales : boîte noire 41,62 Go, commit-pressure 41,0) mais sur 00:30 → 01:07 son
minimum est **+0,15 à +1,84 Go au-dessus** de celui de la boîte noire (moyenne +0,2) — les 5 min
ratent les creux brefs ; à 15,3 Go aucune classification ne change sur ces 9 nuits ; à 25 Go le
17/12 basculerait (boîte noire 24,55, commit-pressure 25,20).
Chemins prouvés par exécution 22/12 21:14–21:18Z : boîte noire cachée → 22/12 `HOLD` 20,10 Go
(exit 5), 15/12 `GO` 25,40 Go (exit 4), 08 et 13/12 aucune mesure (exit 2) ; secours en retard
(exit 3) ; boîte noire en retard + `--fallback` → décision sur la série de secours (exit 5) ;
boîte noire saine → secours jamais lu (exit 0).

Autres bornes inchangées : `-CreateTimeoutSec` = 28 800 s ; un dépassement se récupère par REUSE
(uniquement si le moteur n'a pas redémarré) ; jamais un second build en vol ; aucun lot lourd avant
la fin de l'envoi ; aucun arrêt d'un envoi en cours.

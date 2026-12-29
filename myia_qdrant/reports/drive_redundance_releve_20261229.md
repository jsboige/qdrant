# Relevé de redondance — ce qui n'existe qu'en un exemplaire, et ce qui remplit le Drive

**Lane :** myia-ai-01:qdrant · **Date de mesure :** 29/12/2026, horloges lues 00:41Z → 01:14Z
**Commanditaire :** Q30 (registre user, « Q-DISQUE-F ») — « Il faudrait analyse et assurer la redondance avec GDrive là où elle est critique, GDrive qui d'ailleurs a grossi un peu vite après mon achat de 10 To, on doit pouvoir rationaliser. »
**Objet :** les deux relevés demandés — (1) ce qui n'existe qu'en un exemplaire, (2) ce qui remplit le Drive par dossier.

Toutes les valeurs ci-dessous sont **mesurées**, jamais estimées. Les heures sont celles lues dans l'appel qui a produit le chiffre. Aucune clé n'est affichée (longueurs seules).

---

## 0. Méthode et limites (à lire avant les tableaux)

| Source | Ce qu'elle est | Limite |
|---|---|---|
| Miroir DriveFS `G:\Mon Drive` | rapide, taille apparente | **apparent**, pas alloué ; un fichier épars y compte sa taille logique |
| Inventaire SA (`gdrive_sa_verify.ps1 -Machine`) | **serveur**, compte de service | ne donne que le total + les 3 plus récents (le script limite la liste à 3) |
| `about?storageQuota` (`gdrive_quota.ps1`) | quota du compte, jeton OAuth user | mesure le compte, pas la répartition |
| `docker system df -v` | volumes Docker | **taille apparente** — un volume de 611,8 GB n'occupe que 33,4 GB sur le disque (fichiers épars) |
| `du -sm` dans le conteneur | taille **allouée** | la seule mesure de volume réel |

**Réconciliation (contrôle croisé, à l'octet près).** Inventaire serveur : `myia-ai-01` = **15 fichiers, 5 071 428 379 648 o**. Somme des 15 fichiers vus dans le miroir (14 clichés datés + 1 archive pré-drop) = **exactement le même total**, fichier par fichier reconstruisible : les 14 clichés datés font 5 064 258 292 224 o et l'archive pré-drop du 28/05/2026 fait 7 170 087 424 o. Le total serveur se réconcilie donc sans reste ⇒ **les 15 copies sont bien présentes côté serveur, aux tailles attendues**.

---

## 1. Ce qui n'existe qu'en un exemplaire (côté Qdrant)

| Élément | Exemplaires | Où | Régénérable ? | Verdict |
|---|---|---|---|---|
| **État courant de `roo_tasks_semantic_index`** (31,8 M points ; 120 collections en prod = 66 `ws-*` + 1 `roo_tasks_semantic_index` + 53 autres) | **1 vivant** | VHDX `E:\wsl-data\qdrant.vhdx` (916 207 960 064 o, taille fixe) ; store = **528 380 MB alloués** (collection live 398 395 MB, 389 GiB) | **Non** | **Critique, 1 exemplaire.** La jambe locale `D:\qdrant-backups\myia-ai-01` ne contient **aucun cliché** (marqueur `MOVED-TO-F.txt` du 20/11, 472 o) ; F: ne porte que le clone du jour, supprimé après fan-out. ⇒ si E: est perdu, l'état disponible est le dernier cliché **livré** (28/12), soit un **RPO ≤ 24 h**. |
| **Archive pré-drop du 28/05/2026** | **1** | hors site `Backups-Cloud/qdrant-snapshots/myia-ai-01/roo_tasks_semantic_index-archive-pre-drop-20260518/2026-05-28/` (7 170 087 424 o) | **Non** | **Exemplaire unique d'un état historique.** Ce n'est pas un doublon de la collection `roo_tasks_semantic_index.vhdx_stale_20260518` vivante sur E: (818 points, 27 MB alloués — mesuré) : le contenu de l'archive n'est pas vérifié (le vérifier exigerait une restauration). À ne pas détruire dans une passe de rotation (elle est hors du jeu des dossiers datés, mais c'est le cas à nommer). |
| **14 clichés datés hors site** (11/12 → 28/12, 314 → 409 Go) | 14 | Drive (`Backups-Cloud/qdrant-snapshots/…/<date>/`) | Non (le contenu, lui, est re-créable à partir du live) | Redondance **élargie** : c'est la masse qui remplit le Drive (4,61 Tio = 56,8 % du contenu du Drive). |
| **Chemin de sauvegarde « ce qui compte » de ma lane** (`RooSync\ai01-qdrant-backups\`, mandat 23/10) | **0 fichier** | Drive : `Backups-Cloud/qdrant-backups/` existe (`myia-ai-01` mtime 14/07/2026, `restore-staging` 28/09/2026) mais **est vide** ; le dossier `RooSync` **n'existe plus** à la racine du Drive | — | **La redondance RooSync de ma lane n'est pas matérialisée.** La seule hors site est l'arbre `qdrant-snapshots` ⇒ argument pour **3 copies**, pas 1. |
| **Index de code `ws-*`** (354 collections students ; **66 en production**) | 1 jeu | volume Docker `myia_qdrant_qdrant-students-storage` (33 372 MB alloués) / store prod sur E: | **Oui** (`codebase_search` reconstruit) | **Non critique.** Mais volume : 33,4 Go sur C: (students) + leur part sur E:. |
| **260 clichés students du 20/03/2026** | 1 jeu | volume `myia_qdrant_qdrant-students-snapshots` (26 696 MB alloués) | **Oui** (index de code, 9 mois) | **Non critique, 26,7 Go récupérables sur C:** — geste destructif, jamais sans GO. |
| **Journaux d'accès archivés** | 1 jeu | `D:\qdrant-backups\access-logs` (207 fichiers, 321 678 265 o) | Non (historique) | Non critique (forensique). Manifeste cohérent : 207 lignes de manifeste = 207 fichiers. |
| **Configs, scripts, runbooks, rapports** | ≥ 2 | git (`jsboige/qdrant`, dépôt **public**) + clone local | — | Redondants. Seuls les commits non poussés seraient à 1 exemplaire. |
| **Clé d'API students** | **1 exemplaire, et il est public** | blob GitHub `0bbf8592a…`, servi sans compte ; instance ouverte sur Internet | Non | **Q32** : c'est la fuite, pas la redondance. Rotation prévue au 29/12 06:17Z. |

**Lecture en une phrase :** le **seul** contenu réellement irremplaçable qui n'a qu'un exemplaire est **l'état courant du store de production** (E:) ; tout le reste du patrimoine Qdrant est soit déjà répliqué (14 clichés hors site), soit régénérable (index de code, journaux), soit réplicable par le code (git).

---

## 2. Ce qui remplit le Drive, par dossier

**Mesure :** énumération récursive du miroir DriveFS `G:\Mon Drive`, 29/12 **00:43Z → 01:07Z** (1 456,5 s ; 01:43 → 02:07 locales), puis passe L2 (sous-dossiers de `Backups-Cloud`, `MyIA`, `Backups`, `Loisirs`, `Downloads`) **00:55Z → 01:13Z** (1 083 s), **1 322 681 fichiers, 7 927,16 Gio** (taille **apparente**). Contrôle : `usageInDrive` du quota = **8 298,71 Gio** ⇒ l'écart de **371,55 Gio** est hors « Mon Drive » (dossiers partagés / Google Docs). Tailles apparentes : un fichier épars y compte sa taille logique.

| Dossier de premier niveau | Fichiers | Gio | Part |
|---|---:|---:|---:|
| **`Backups-Cloud`** (sauvegardes par lane) | 199 445 | **5 473,39** | **69,0 %** |
| `MyIA` | 660 932 | 840,44 | 10,6 % |
| `Loisirs` | 50 621 | 444,04 | 5,6 % |
| `Backups` | 1 661 | 421,42 | 5,3 % |
| `VMs` (9 fichiers) | 9 | 420,89 | 5,3 % |
| `Downloads` | 109 774 | 217,44 | 2,7 % |
| `Personnel` | 38 689 | 34,37 | 0,4 % |
| `Synchronisation` | 10 315 | 19,52 | 0,2 % |
| `Synchronisation (1)` | 214 485 | 15,09 | 0,2 % |
| `Images` | 9 226 | 14,22 | 0,2 % |
| `Aricie` | 5 305 | 11,41 | 0,1 % |
| `Suzon` | 1 611 | 5,13 | 0,1 % |
| `Admin` | 1 669 | 3,76 | 0,0 % |
| *(fichiers à la racine de « Mon Drive »)* | 17 | 2,84 | 0,0 % |
| `Maintenance` | 13 060 | 1,33 | 0,0 % |
| `Archives` / `Publique` / `Meet Recordings` / `Hardware` / `CardPen` / `ZZ-debris-*` / `projets` / `Colab Notebooks` / `journal` / `Meduline` / `Sauvegardes classeurs` / `Test-Agent-Artiste` / `Videos` / `Google Meet` / `AgentArtiste` / `Documents Sage One` / `Argumentum…` | ≈ 16 000 | ≈ 1,9 | 0,0 % |

**Lecture :** `Backups-Cloud` (les sauvegardes par lane) pèse **69 %** de « Mon Drive », et **mes seuls clichés Qdrant en font 59,5 %** (4 719,4 Gio sur 4,61 Tio). Le reste du Drive est très dilué : 660 932 fichiers pour 840 Gio dans `MyIA`, 109 774 dans `Downloads` (217 Gio), 214 485 dans `Synchronisation (1)` (15 Gio — beaucoup de petits fichiers).

### 2.1 `Backups-Cloud` — le détail par lane

| Sous-dossier | Fichiers | Gio | Lane / nature |
|---|---:|---:|---|
| **`qdrant-snapshots`** | 34 | **4 723,14** | **mien** — 15 clichés (14 datés + l'archive pré-drop) = **86,3 %** de `Backups-Cloud` |
| `WSL` | 2 | 248,66 | distributions WSL (hors ma lane) |
| `claudish` | 752 | 117,18 | claudish |
| `ai-01` | 318 | 103,63 | ai-01 (hors `qdrant-snapshots`) |
| `claude-transcripts` | 655 | 58,74 | transcriptions Claude |
| `postgres-backups` | 30 | 35,69 | bases PostgreSQL |
| `vllm_image_backups` | 3 | 25,45 | images vLLM |
| `nanoclaw` | 184 527 | 19,44 | nanoclaw (beaucoup de petits fichiers) |
| `po-2023-SD-essentiel` | 6 513 | 18,26 | po-2023 |
| `po2023-pt23-runs-20261228` | 130 | 17,42 | po-2023 (courses du 28/12) |
| `myia-po-2024` | 87 | 15,96 | po-2024 |
| `hermes-backups` | 6 | 14,32 | hermes-agent |
| `open-webui-legacy-20261207` | 50 | 7,62 | open-webui (archives) |
| `open-webui-weekly-older-30d-20261222` | 71 | 5,12 | open-webui (hebdo) |
| `open-webui-weekly-pre-20261001-20261215` | 78 | 5,00 | open-webui (hebdo) |
| `po-2026` | 22 | 2,34 | po-2026 |
| `worktree-preservation` | 35 | 1,99 | préservation de worktrees |
| `livresagites` | 3 | 1,23 | livres agités |
| `nanoclaw-deploy-backup-20260618` | 5 493 | 1,01 | nanoclaw (déploiement) |
| `po-2025` | 33 | 0,91 | po-2025 |
| `po2025-epita-caches` | 1 | 0,50 | po-2025 |
| `claude-file-history` | 9 | 0,20 | historique Claude |
| `vibe-patch-bank-20261021` | 209 | 0,01 | banque de patchs |
| `claude-lane-memory` | 350 | 0,01 | mémoire de lanes |
| `disk-recycle-2026-11-04` | 4 | 0 | corbeille disque (28/11) |
| `maintenance-lane-config` / `po2025-roo-extensions` / `myia-po-2027` | 32 | 0 | — |
| **`qdrant-backups`** | **0** | **0** | **VIDE** — voir ci-dessous |
| *(2 `.7z` à la racine)* | 2 | 49,55 | RooSync : `roo-sanctuaire-ai01-20260529-20260925.7z` (29,5 GiB) + `roo-traces-backup-20260925.7z` (20,1 GiB), datés du 25/09/2026 — **à arbitrer par le propriétaire de la lane RooSync**, pas par moi |

**Constat de ma propre lane :** `Backups-Cloud/qdrant-backups/` ne contient **aucun fichier** (sous-dossiers `myia-ai-01` — mtime 14/07/2026 — et `restore-staging` — 28/09/2026 — vides), et **le dossier `RooSync` n'existe plus à la racine du Drive**. La fiche « Backup GDrive « ce qui compte » (mandat 23/10) → `RooSync\ai01-qdrant-backups\` » **n'est plus matérialisée** : la seule redondance hors site de ma lane est donc l'arbre `qdrant-snapshots`. C'est un argument de plus pour **garder 3 copies** plutôt que 1 (Q30, option (b)).

### 2.2 Les autres dossiers qui pèsent (hors sauvegardes)

| Dossier / sous-dossier | Fichiers | Gio | Nature |
|---|---:|---:|---|
| `MyIA/IA` | 15 907 | 573,43 | documents IA |
| `Backups/Archives-Perso-2010-2019` | 5 | 267,62 | archives personnelles (**5 fichiers**) |
| `Loisirs/Musique` | 47 163 | 237,02 | musique |
| `VMs/aricie-vm-jesse.vhdx` | 1 | **420,00** | **image de VM en un seul fichier** (25/09/2024) |
| `MyIA/Comptes` | 492 622 | 57,64 | comptes |
| `Backups/aricie-po-jesse` | 1 654 | 153,80 | poste aricie-po-jesse |
| `Loisirs/Videos` | 440 | 137,60 | vidéos |
| `MyIA/Argumentum` | 8 005 | 131,37 | article |
| `Downloads/myia-po-jesse` | 271 | 101,32 | copie partielle (le `VMs` fait 420 GiB) |
| `Loisirs/Jeux` | 1 622 | 65,57 | jeux |
| `MyIA/Dev` | 4 165 | 22,57 | dev |
| `Downloads/Archive` | 5 123 | 42,21 | archives de téléchargement |
| `Downloads/aricie-vm-jesse` | 102 673 | 44,39 | **seconde** copie (partielle) de la VM |
| `MyIA/Formation` | 27 185 | 16,41 | formation |
| `MyIA/CoursIA` | 41 | 13,45 | cours |
| `MyIA/Projets` | 5 480 | 13,28 | projets |
| `MyIA/Serveurs` | 26 755 | 2,70 | serveurs |
| `Synchronisation (1)` | 214 485 | 15,09 | duplication de synchronisation (beaucoup de petits fichiers) |
| `Downloads` (racine) | 299 | 19,89 | fichiers téléchargés en vrac |

**Candidats de rationalisation hors Qdrant (à arbitrer par leur propriétaire, pas par ma lane) :** `VMs/aricie-vm-jesse.vhdx` (420,0 Gio, **un seul exemplaire**, 2024) ; les deux `.7z` RooSync de la racine de `Backups-Cloud` (49,55 Gio, 25/09) ; `Backups/Archives-Perso-2010-2019` (267,62 Gio en 5 fichiers) ; `Downloads/aricie-vm-jesse` (44,39 Gio) et `Downloads/myia-po-jesse` (101,32 Gio), qui sont des **copies partielles** de ce qui existe ailleurs.



---

## 3. Ce que la rotation (Q30, défaut (a) = `-DailyKeep 3`) change

| | Avant | Après (keep 3) |
|---|---|---|
| Copies hors site conservées | 14 (+1 archive pré-drop) | **3** (+1 archive pré-drop, hors périmètre) |
| Volume des clichés hors site | 4,606 Tio | **1,098 Tio** (28/12 : 408 919 603 712 o · 27/12 : 401 484 554 752 o · 26/12 : 396 363 544 064 o — les trois confirmées côté serveur) |
| Volume libéré | — | **3,508 Tio** (11 copies candidates) |
| Espace libre du compte Drive | 1 580,7 Gio (84,56 % utilisés, quota 10 995 116 277 760 o) | **≈ 5 173 Gio** |
| Copies supprimées | — | 11 (les 3 gardées sont confirmées **serveur**, jamais sur un fichier local) |

**Règle appliquée (inchangée, lue dans le code) :** une place de garde s'obtient par une **confirmation serveur** ; un dossier sans `.snapshot` (résidu d'un envoi avorté) n'est pas une copie — pas de place, et il n'est **jamais supprimé** hors site ; une copie non confirmable ne prend pas de place et n'est jamais supprimée. Le dry-run de la passe du soir supprime **rien** (le `-WhatIf` est désormais respecté par le nettoyage d'orphelins aussi).

---

## 4. Autres libérations identifiées (hors Qdrant, mais mesurées par cette lane)

- **Corbeille du compte Drive : 47 130 118 914 o (43,9 Gio)** — purgeable, hors périmètre de la rétention.
- **C: (VHDX Docker `docker_data.vhdx`, 861 569 810 432 o)** : le volume `qdrant-students-storage` est annoncé à 611,8 GB par `docker system df` mais n'occupe que **33 372 MB** ; `qdrant-students-snapshots` occupe **26 696 MB** pour 260 clichés de mars 2026. Aucune duplication de génération après le bump v1.21.0 (les 354 collections ont **exactement un** répertoire de shard chacune).
- **F:** : `HealthStatus = Warning`, `OperationalStatus = Full Repair Needed` (7 451,9 Gio totaux, 1 531,9 Gio libres) — porte l'archive po-2023 et le miroir Drive ; la rétention réelle reste **interdite** tant que ce n'est pas réparé.

---

## 5. Ce que la lane propose

1. **Rotation Q30 (a)**, keep 3, après réparation de F: — 3,508 Tio libérés, 3 copies **confirmées serveur** conservées. Le chemin RooSync de la lane étant **vide**, 3 copies (et non 1) sont la seule redondance effective.
2. **Purge de la corbeille Drive** (43,9 Gio) — geste ciblé, jamais de `emptyTrash` global.
3. **260 clichés students du 20/03/2026 (26,7 Go sur C:)** — donnée régénérable ; à porter au registre user comme question de rationalisation (geste destructif, hors-lane pour le Docker global).
4. **Candidats hors Qdrant à nommer devant le user** (chacun à 1 exemplaire ou en doublon) : `VMs/aricie-vm-jesse.vhdx` (420,0 Gio, 25/09/2024, **exemplaire unique**) ; `Downloads/aricie-vm-jesse` (44,4 Gio) et `Downloads/myia-po-jesse` (101,3 Gio) (copies partielles) ; les deux `.7z` RooSync (49,6 Gio) ; `Backups/Archives-Perso-2010-2019` (267,6 Gio en 5 fichiers) ; `Synchronisation (1)` (214 485 fichiers pour 15,1 Gio).
5. **Le registre Q32 reste prioritaire** : la clé students est l'élément le plus exposé du périmètre (1 exemplaire, sur une surface publique, instance ouverte sur Internet, 39 sondes externes en 18 h, **aucun client légitime identifié**).

## 6. Ce que ce relevé ne dit pas

- **Le contenu des copies n'est pas vérifié** : les tailles serveur et miroir concordent à l'octet, mais la *validité* d'un cliché (intégrité du snapshot, restaurabilité) ne s'obtient qu'en le restaurant — hors du périmètre d'un relevé de remplissage.
- **L'écart de 371,55 Gio** entre « Mon Drive » (7 927,16 Gio) et `usageInDrive` (8 298,71 Gio) n'est pas décomposé : la part « dossiers partagés » n'a pas été mesurée.
- **Les tailles du Drive sont celles que le quota compte** : la somme « Mon Drive » (7 927,16 Gio) est à 4,5 % sous `usageInDrive` (8 298,71 Gio), ce qui corrobore la mesure. La réserve apparent/alloué ne vaut que pour le **volume Docker** de la partie 4 (583 434 MB apparents pour 33 372 MB alloués, soit 17,5×) : là, `docker system df` **surestime** la place réelle.

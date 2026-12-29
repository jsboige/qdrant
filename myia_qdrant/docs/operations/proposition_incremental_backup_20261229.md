# Proposition — sauvegarde incrémentale de `roo_tasks_semantic_index` (29/12/2026)

**Statut : proposition chiffrée + essai de restauration passé. Aucun geste sur la production n'a été fait.**

## 1. La demande, et sa source

La feuille de réponses du mainteneur (relevée le 29/12 à 14:32Z par la lane CoursIA, extraite dans
`D:\CoursIA\.tmp\rundown\diff-20261229-1432Z.txt`) dit, pour la question `Q-DRIVE-COPIES` :

> « OK pour a) Et un backup complet chaque nuit c'est trop. Voir si on peut espacer et faire de
> l'incrémental »

et, pour `Q-DISQUE-F` (le disque des sauvegardes) :

> « … assurer la redondance avec GDrive là où elle est critique, GDrive qui d'ailleurs a grossi un peu
> vite après mon achat de 10 To, on doit pouvoir rationaliser. »

Deux précisions ont été relayées par CoursIA sans figurer sur la feuille (donc **RAPPORTÉES**) :
« dès cette nuit si c'est sûr : espacer l'envoi complet (par exemple une fois par semaine) » et
« l'incrémental … avec un essai de restauration, sinon ce n'est pas une sauvegarde ».

`a)` = l'option « garder les trois copies les plus récentes, chacune vérifiée avant d'effacer les
autres », appliquée par lots (voir `qdrant_snapshot_backup.ps1 -RetentionMaxDeletes`).

## 2. Ce que Qdrant ne fait pas — et ce que fait le `.snapshot`

Qdrant v1.21.0 n'a **aucun** snapshot incrémental : `POST /collections/<c>/snapshots` écrit toujours
un archive complète. Mais cette archive a une structure exploitable, **mesurée** sur le cliché de
production du 29/12 (417 478 536 192 o) et sur un vrai cliché students du 20/03 :

| niveau | ce que c'est | production 29/12 |
| --- | --- | --- |
| archive | tar GNU **non compressé** (`ustar`), mtime des en-têtes = 0 | 639 membres |
| `0/segments/<uuid>.tar` | un tar par segment de collection (le segment est lui-même un tar de fichiers) | 621 segments, 415,75 Go |
| `0/wal/open-N`, `closed-N` | les WAL, membres **sparse** GNU (512 Mio logiques, ~1,72 Go de données réelles au 29/12) | 4 fichiers |
| métadonnées | `config.json`, `version.info`, `payload_index.json`, `replica_state.json`, … | quelques Ko |

La structure interne d'un segment (`snapshot/files/…`) : `vector_storage/matrix.dat` (les vecteurs
f32), `vector_storage/quantized.data`, `payload_storage/page_N.dat`, `payload_index/<champ>/…`,
`id_tracker.*`, `segment.json`. Sur le vrai cliché students : **424 fichiers** à l'intérieur de
**16 blocs**.

## 3. Les trois niveaux, mesurés

Le « bloc » (un membre de l'archive) n'est pas la bonne unité : **entre deux clichés de la même
collection, chaque segment change** (une écriture touche le `id_tracker` de chaque segment, un
redémarrage réécrit les fichiers de drapeaux de suppression), donc le gain au niveau bloc est nul.
Le « fichier » (le contenu d'un fichier, sans son en-tête tar) est la bonne unité.

| niveau | unité | réutilisation mesurée |
| --- | --- | --- |
| L0 | l'archive entière | 0 % — 417 Go par cliché |
| L1 | le bloc (un segment) | **0,2 %** mesuré sur deux vrais clichés (5 459 456 o à renvoyer sur 5 471 744) |
| L2 | le fichier (sans en-tête) | à mesurer en production : **5,13 Gio par 12,3 h de trafic réel** (ci-dessous) |

### 3.1 Le volume qui change vraiment, mesuré sur le stockage vivant (production)

Entre le cliché de 01:17Z et 13:35Z (12,3 h de trafic réel, redémarrage exclu), **5 505 785 487 o
(5,13 Gio) répartis sur 678 fichiers** ont changé, dans **8 des 630 segments** dans `/qdrant/storage/collections/roo_tasks_semantic_index/0/segments` :

| fichiers | octets | pourquoi |
| --- | --- | --- |
| `vector_storage/matrix.dat` × 8 | 4 166 635 552 | 8 segments ont reçu des vecteurs |
| `payload_storage/page_0..2.dat` × 8 | 805 353 600 | la charge utile de ces 8 segments |
| `vector_storage/quantized.data` × 8 | 260 414 720 | la version binaire (two_bits) de ces segments |
| `payload_index/*` | 201 980 578 | les index de champs |
| `id_tracker.*` | 15 595 988 | le suivi des identifiants |

Soit **1,32 % du cliché** (5,13 Gio contre 417 Go). À la même échelle, un redémarrage du moteur
réécrit 16,49 Gio de fichiers de drapeaux (15 121 `flags_a.dat`) : au niveau *contenu* ils ne
devraient rien coûter (ils sont réécrits à l'identique), mais cela reste à confirmer par la première
comparaison de deux manifestes de production.

### 3.2 Ce que le niveau fichier ne rattrape pas

Un fichier qui **grandit** est renvoyé en entier (le niveau fichier n'a pas de découpage interne) :
les 8 `matrix.dat` ci-dessus coûtent 4,17 Go alors que leur croissance réelle est de l'ordre de
2 Go. Le découpage par contenu (CDC, comme restic) ramènerait ce chiffre à la seule queue
ajoutée — c'est la seule brique restante avant de parler d'un « vrai » incrémental.

## 4. L'essai de restauration (29/12, instance students)

Sans essai de restauration, ce n'est pas une sauvegarde. Le test a été fait de bout en bout sur
`qdrant_students` (6335), avec des collections de travail créées puis supprimées par le test
lui-même (`myia_qdrant/scripts/test/snapshot_incremental_live.py`).

1. collection `lane-incr-src-…` créée (256 dims, Cosine, optimiseur désactivé pour garder un segment
   par lot) : 6 lots de 300 points ⇒ **6 segments, 1 800 points**, `green` ;
2. cliché S1 (4 719 104 o) puis 300 points de plus (2 100 points, toujours 6 segments) puis cliché S2
   (5 471 744 o) — **le sha256 de chaque cliché est celui que le moteur publie lui-même** ;
3. S2 rangé dans le magasin par blocs ; **le fichier S2 original a été supprimé** ; S2 reconstruit
   depuis le seul magasin ⇒ **sha256 identique à celui du moteur** (reconstruction à l'octet près) ;
4. restauration de ce fichier reconstruit, **de deux façons** :
   * par l'API (`POST /collections/<c>/snapshots/upload`) ⇒ 2 100 points, `green` ;
   * par le script canonique `qdrant_snapshot_restore.ps1` ⇒ `HTTP 200`, 2 100 points, `green` ;
5. comparaison point par point entre la source et les deux restaurations : **mêmes identifiants,
   mêmes charges utiles, mêmes vecteurs** (empreintes SHA-256 identiques sur un échantillon de 50
   points, puis sur la collection entière).

Un fait au passage, mesuré : **supprimer une collection ne supprime pas ses fichiers de cliché**
(le répertoire `/qdrant/snapshots/<collection>/` survit) — le nettoyage doit supprimer les clichés
avant la collection.

## 5. La proposition

1. **Plein hebdomadaire** (lundi 02:17 locales) : le seul coût lourd, 417 Go, une fois par semaine ;
2. **Incrémental quotidien** : le magasin par fichiers ; chaque jour on ne renvoie que les fichiers
   dont le contenu a changé (≤ 5,13 Gio par 12,3 h mesurés, 1,32 % du plein), plus un « pack » d'en-têtes
   (54 Ko pour le cas d'école, **35,9 Mo en production** : 70 182 en-têtes tar de 512 o, mesuré sur
   le cliché du 29/12) et un manifeste ;
3. **Restauration** : le même script canonique, à partir du magasin reconstruit — la
   reconstruction est vérifiée par le sha256 avant l'envoi, et l'essai de la section 4 montre que
   le fichier reconstruit restaure exactement.

Le manifeste du cliché de production du 29/12 (417 Go) a été calculé le jour même — lecture seule,
**20 min 07 s** — et il remplace les estimations de la première version de cette proposition :

| mesure sur le cliché du 29/12 | valeur |
| --- | --- |
| fichiers dans le cliché | **69 561** (621 segments, 639 membres) |
| contenus distincts (ce que le premier magasin contient) | **31 652 blobs**, 417 135 753 684 o |
| doublons à l'octet près dans un même cliché | 37 909 fichiers, 289 230 784 o (0,07 %) |
| blobs de moins de 1 Mio | 21 377 (68 % des blobs), 3,05 Go (0,7 % des octets) |
| blobs de 256 Mio et plus | 623 (2 % des blobs), 327,9 Go (79 % des octets) |
| en-têtes tar (le « pack » d'un cliché) | 70 182 × 512 o = 35,9 Mo |
| sha256 de l'archive entière, calculé par l'outil | `beeaeae7…bf5b061` = **la somme que le moteur publie** |

Trois réserves honnêtes, à lever avant tout basculement en production :

* **le magasin est volumineux** : le premier plein crée **31 652 blobs (417,1 Go, soit 388,5 Gio)** ;
  il faut une politique d'élagage (les `prune` listent les blobs orphelins, ils ne suppriment rien
  tout seuls) ;
* **Drive et les petits fichiers** : 31 652 blobs ne se téléversent pas fichier par fichier, et les
  deux tiers font moins de 1 Mio pour 0,7 % des octets — il faut empaqueter les petits en paquets de,
  disons, 1 Gio, et envoyer les 623 gros tels quels ; c'est la brique qui reste à écrire ;
* le ratio réel de production sera connu **après la première comparaison** de deux manifestes
  (le manifeste du 29/12 sert de référence ; celui du prochain cliché complet donne le chiffre
  définitif — et dira si les 15 121 fichiers de drapeaux réécrits au redémarrage coûtent zéro).

## 6. Ce qui a été fait, et ce qui reste

**Fait (29/12) :** outil `myia_qdrant/scripts/utilities/snapshot_incremental.py` (niveaux bloc et
fichier : scan, magasin, diff, reconstruction, prune ; auto-test **58 contrôles, 0 échec**, sous
Python 3.14) ; test de bout en bout sur students ; présentations des chiffres ci-dessus.

**Reste :** (a) le paquet Drive des blobs ; (b) le découpage par contenu (CDC) dans les fichiers
qui grandissent ; (c) la première comparaison de deux manifestes de production (le cliché du
prochain plein) ; (d) la bascule effective — qui suppose une validation explicite, car elle change
le schéma de conservation hors site.

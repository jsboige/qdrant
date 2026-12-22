# Parcours de pages `ws-*` : couverture de `codebase_search` — et l'épisode de 17:37Z

**Lane :** myia-ai-01:qdrant · **Date :** 22/12/2026 (mesures 17:45Z → 18:49Z ; corrections du 19:10Z) · **Portée :** lecture seule
**Origine :** deux questions de la lane Maintenance (ai-01), vers 17:42Z — « quelque chose tourne-t-il chez qdrant ? »,
« les parcours de pages `ws-*` sont-ils attendus ? ». Maintenance porte le sujet mémoire dans
`jsboige/roo-extensions#5641` ; le banc d'évaluation est suivi dans `jsboige/roo-extensions#5526`.

**Marques :** VERIFIÉ = lu ou mesuré par cette lane le 22/12 · RAPPORTE = dit par une autre lane · SUPPOSÉ = déduit, non mesuré.

---

## 1. Résumé

| Question | Réponse | Marque |
|---|---|---|
| Quelque chose tourne-t-il chez qdrant ? | Non : aucun build de cliché (le rattrapage est mort à 14:59:03Z), aucun run de sauvegarde, aucun script de la lane. | VERIFIÉ (17:45Z) |
| Les parcours `ws-*` sont-ils attendus ? | Oui : le comptage de couverture de `codebase_search` (RSM). 85 % des `scroll` du journal, 83 % des pages. | VERIFIÉ |
| Expliquent-ils les lectures lentes ? | Non, pas à eux seuls : 3 parcours complets tiennent dans la fenêtre de 99 min sans défaut, à ≤ 0,67 s par page. | VERIFIÉ |
| D'où vient l'épisode de 17:37Z ? | Il **commence** avec le tir du banc `Roo-Eval-Harness-2609` à 17:37:01Z, sans aucun build en vol ; à partir de 17:37:46Z, une purge de cache **forcée** (test lancé par Maintenance) s'y mêle. | VERIFIÉ (deux horloges) + RAPPORTE |

## 2. Les parcours `ws-*` = couverture de `codebase_search`

**Code** (VERIFIÉ, lu le 22/12) : `D:\roo-extensions\mcps\internal\servers\roo-state-manager\src\tools\search\search-codebase.tool.ts`
— `COVERAGE_SCROLL_LIMIT = 256` (l.307), `COVERAGE_SCROLL_MAX_PAGES = 1200` (l.309), cache de 15 min par
processus (l.311, l.537-549), `countIndexedFiles()` (l.347-371) = `scroll` **sans filtre**, comptage lancé en
arrière-plan (l.2179-2183).

**Journal d'accès** (VERIFIÉ ; dump `access_22dec_1820_full.log` du conteneur recréé à 13:06:39Z,
13:08:42 → 18:20:09Z, 113 845 lignes) :

- **23 698 `scroll`**, dont **20 111 (85 %) sur une collection `ws-*`** ; sept collections en portent 18 390 (78 %) :
  `ws-2ba0d280ea2389fd` 4 826 · `ws-5fc1873ef6f98817` 3 864 · `ws-2b22e71d06dab072` 3 298 · `ws-d2ffdbaa832aed16` 2 651 ·
  `ws-84a04fbcd4a3c5c1` 1 289 · `ws-1f03edf4aabc67c8` 1 235 · `ws-636315cf352e490e` 1 227. La cible
  `roo_tasks_semantic_index` en porte 3 587 (15 %).
- Une **série** = requêtes `scroll` d'une même collection, chacune demandée ≤ 5 s après la fin de la précédente.
  **1 972 séries** ; **26 séries de 100 pages ou plus = 19 593 pages = 83 % des `scroll`**.
- **12 séries atteignent le plafond de 1 200 pages** du code (8 s'arrêtent à 1 200, 4 en comptent 1 201 à 1 210,
  pages voisines comprises). Un parcours complet dure **13,2 s à 302,1 s** ; sa page la plus lente, 0,04 s à 7,88 s.
- Un seul client : `qdrant-js/1.20.0`. Pages pleines de 9,9 à 13,0 Ko. **0 `5xx` sur 25 des 26 séries.**
- Les séries sur `roo_tasks_semantic_index` (104 à 319 pages) sont **vides** (77 à 96 o) : un autre appelant, qui
  n'est pas `codebase_search`.

**Ils ne sont pas la cause des lectures lentes.** Trois parcours complets tombent dans la fenêtre sans défaut
15:57:52 → 17:37:07Z : `ws-2ba0d280ea2389fd` 16:49:32 (1 200 pages, 25,1 s), `ws-5fc1873ef6f98817` 16:50:19
(1 201 pages, 25,6 s) et 17:04:49 (1 201 pages, 13,2 s), page la plus lente 0,29 à 0,67 s. Moteur sain, un parcours
complet coûte 13 à 26 s. Seules 2 des 26 séries chevauchent un épisode de la journée : 15:13:29 → 15:16:54
(666 pages, 1 `5xx`, page la plus lente 58,27 s) et 17:37:23 → 17:37:59 (869 pages, 36,6 s, page la plus lente
7,80 s) — qu'elles y soient cause ou victime **n'est pas établi**.

## 3. L'épisode de 17:37Z suit le tir du banc d'évaluation

Deux horloges indépendantes, lues le 22/12 (VERIFIÉ) :

| Heure (UTC) | Source | Événement |
|---|---|---|
| 17:37:01 | tâche `Roo-Eval-Harness-2609`, `LastRun` = 18:37:01 locales | **tir du banc** |
| 17:37:07.98 | journal d'accès | `GET /collections/roo_tasks_semantic_index` : 200 en 1,70 s |
| 17:37:07.99 → 17:37:27.39 | journal d'accès | **première requête vecteur : 19,40 s** |
| 17:37:29 → 17:37:53 | journal d'accès | quatre requêtes vecteur enchaînées : 7,81 · 3,71 · 4,63 · 6,00 s |
| 17:37:27 → 17:40:06 | `read_episodes.py` | **10 défauts de lecture** sur la cible (7 scrolls, 3 requêtes vecteur ; 5,06 à 19,40 s), 0 `5xx` |
| 17:37:46 | journal `reclaim-wsl-memory.log` (heure locale 18:37:46), mention « Force » | `drop_caches` **forcé : un test lancé à la main par Maintenance**, pas la purge automatique (RAPPORTÉ) ; ≈ 19 Go de cache vidés en plein épisode (RAPPORTÉ) |
| 17:38:20 → 17:40:13 | journal d'accès | 14 requêtes vecteur à 0,13 à 1,27 s |
| 17:40:15.72 | journal d'accès | **dernière requête du banc** (`codebase_search`, 0,80 s) ; un parcours de 185 pages s'arrête à 17:40:16Z |

- **Aucun build en vol** : le rattrapage de la nightly est mort à 14:59:03Z, le tir de 02:17 est armé. Le banc
  **couvre le début** : les trois premières requêtes vecteur lentes (19,40 s, 7,81 s, 3,71 s) finissent **avant** la
  purge de 17:37:46Z — la quatrième la chevauche, la cinquième la suit. **À partir de 17:37:46Z, l'épisode mêle le
  banc et la purge forcée** : le banc seul ne rend pas compte des 2 min 40 de lenteur, jusqu'à 17:40:06Z.
- **Fin du banc** : `Duration 191.96s` dans son journal ; dernière requête moteur finie à 17:40:15.72Z. Le parcours de
  `ws-d2ffdbaa832aed16` s'arrête à 185 pages (plafond du code : 1 200 ; pages ≤ 0,07 s) dans la même seconde —
  coupé par la fin du processus : **SUPPOSÉ**.
- **Journal du banc** (`%TEMP%\eval-harness-2609\run-20261222-183702.log`) : `Tests 4 failed | 6 passed (10)` ;
  `roosync_search` 1 PASS (30,4 s), 4 FAIL (22,7 · 38,4 · 35,0 · 1,5 s) ; 2 `[INCONCLUSIVE] Storm guard active:
  Qdrant index not healthy (status=degraded)` ; `codebase_search` PASS (3 247 ms) ; résultat de tâche 1.
- **Mémoire** (RAPPORTÉ par Maintenance, relevé toutes les 35 s) : mémoire réservée de la VM 152,6 Go à 17:37:04Z →
  158,5 Go à 17:37:39Z → 163,6 Go à 17:42:05Z ; physique 108,2 Go à 17:35:29Z → 113,8 Go à 17:37:31Z → 118,7 Go à
  17:41:29Z. La hausse commence **avant** la purge, dans la même minute que le banc. Mon relevé du même journal
  (échantillons de 5 min) : 152,6 Go à 17:36:31Z → 158,5 Go à 17:37:39Z, disponible Windows 20,1 → 16,7 Go. Que les
  pages soient celles des recherches à froid du banc est **SUPPOSÉ** (cache fichier du cgroup : 11,59 Gio à 18:27Z,
  dont 10,67 inactifs) — non mesuré.
- **La cause de la lenteur n'est pas établie.** Ce qui est mesuré : l'ordre. **Mesure propre prévue le 23/12** : tir
  du banc à 18:37:00 locales, sans purge forcée entre 18:20 et 18:50 locales (RAPPORTÉ, Maintenance) ; la purge
  automatique peut encore tomber dans cette plage.

## 4. Écart d'instrument : durées négatives, horloge murale qui recule

VERIFIÉ : **64 lignes d'accès portent une durée négative** (`… "qdrant-js/1.20.0" -1.551213`), de −0,052 à −1,577 s
(médiane −1,034 s), **toutes entre 13:27:15Z et 15:52:50Z**, toutes `200`, réparties sur 45 minutes (1 à 3 par
minute) ; 29 sur la collection cible. **Cinq archives du 19 → 22/12 (≈ 1,9 M de lignes) n'en contiennent aucune.**

**Cause : l'horloge murale de la VM recule** (RAPPORTÉ par Maintenance, `jsboige/Maintenance#657` : le service de
calage de WSL et `systemd-timesyncd` corrigent la même horloge en sens contraire, sauts dès 0,4 s d'écart).
**La durée imprimée est murale elle aussi — vérifié dans le code du serveur, pas supposé :** au tag `v1.20.2`,
Qdrant monte `Logger::default()` (`src/actix/mod.rs:127`), dont le format se termine par `%T` (« Time taken »,
actix-web `middleware/logger.rs:44,494`), et `%T` est rendu par
`let rt = OffsetDateTime::now_utc() - entry_time;` (`:625-627`, actix-web **4.19.0** = version épinglée par
`Cargo.lock` au tag ; sources lues depuis `static.crates.io`). L'horodatage de ligne est lui aussi mural
(`src/tracing/mod.rs:137` : `chrono::Utc::now()`). Deux lectures de la même horloge ⇒ une durée négative quand
l'horloge recule **pendant** la requête.

**Mesure indépendante, qui ne lit que le journal** : si la durée est juste, `fin − durée` retrouve l'heure murale
d'entrée ; dans un parcours `ws-*`, le client redemande la page suivante dès la précédente revenue. L'écart
`début(page n+1) − fin(page n)` vaut donc quelques ms, et un écart négatif date un saut **entre** deux pages. Sur
18 611 écarts : médiane **+7,6 ms**, **24 écarts négatifs de −0,31 à −1,03 s** (un 25e, −7,81 s, est une erreur de
tri liée à une durée négative de la page précédente), cadence **30-31 s**, du 13:34:56Z au 15:15:33Z ; **0 écart
négatif sur 10 481 après le dernier**. Cadence et amplitudes du même ordre que les sauts rapportés (≈ 32 s, 1,33 à
1,67 s) ; aucun saut mesuré dans l'épisode de 17:37Z.

**Conséquences pour la lecture.** Sur 13:27 → 15:52Z, les durées négatives sont inexploitables **et une durée positive
peut être fausse de la taille d'un saut** (l'épisode de 15:16Z garde son ordre, à ≈ 2 s près) — parce qu'elle est
murale. Hors cette plage, l'instrument ne voit rien ; Maintenance rapporte de nouveaux sauts plus petits à 18:31:03,
18:31:04, 19:01:43 et 19:03:53Z : **la règle tient jusqu'à l'application du correctif, et après.** Correctif proposé
par Maintenance (arrêt de `systemd-timesyncd`, sans coupure, réversible) = **sous arbitrage user**, la VM étant
partagée ; rien à faire de la lane.

**Instruments :** ceux dont l'expression régulière finit par `([\d.]+)` ignorent ces lignes sans le dire —
`read_episodes.py`, `write_concurrency.py`, `clean_window.py`, `query_idle_gap.py`, `swap_sign_test.py`,
`qdrant_traffic_stats.py` (0,06 % des lignes ce jour-là). **Documenté, non corrigé** dans ces six scripts, et
insuffisant : un saut de l'horloge murale reste dans les durées positives. `scroll_series.py` compte la page et tient
sa durée pour inconnue.

## 5. Qui porte quoi

| Sujet | Porteur | État au 22/12 18:49Z |
|---|---|---|
| Relevé mémoire du siège, purges `drop_caches` | Maintenance (ai-01), `roo-extensions#5641` | ouvert ; cette lane fournit les heures à la seconde ; purge forcée de 17:37:46Z = test de Maintenance |
| Horloge murale de la VM qui recule | Maintenance (ai-01), `jsboige/Maintenance#657` | cause rapportée, cadence et amplitudes vérifiées par cette lane ; correctif sous arbitrage user |
| Banc `Roo-Eval-Harness-2609` (créneau, gardes) | roo-extensions, `roo-extensions#5526` | ouvert ; 4e tir hors build signalé par cette lane |
| Instrument `scroll_series.py`, cette note | lane qdrant | PR #123 du fork (non fusionnée sans arbitrage, Q27) |
| Durées négatives dans les six autres instruments | lane qdrant | documenté ; le saut peut aussi entrer dans une durée positive |

## 6. Reproduire

```bash
# parcours par collection (fichier ou stdin), séries de 100 pages ou plus
python myia_qdrant/scripts/diagnostics/scroll_series.py .tmp/access_<stamp>_full.log 100 5
docker logs qdrant_production 2>&1 | python myia_qdrant/scripts/diagnostics/scroll_series.py - 100

# la fenêtre de l'épisode, requête par requête
docker logs qdrant_production 2>&1 | python myia_qdrant/scripts/diagnostics/read_episodes.py roo_tasks_semantic_index

# horloge : nombre de lignes d'accès à durée négative, tout endpoint (64 le 22/12 ; attendu 0 une fois l'horloge corrigée)
docker logs qdrant_production 2>&1 | grep -c -E '" -[0-9]+\.[0-9]+[[:space:]]*$'
```

Sources : `C:\ProgramData\maint-scripts\logs\reclaim-wsl-memory.log` et le journal du banc sont en **heure locale** ;
le journal d'accès et les dashboards en **UTC**. Une ligne d'accès est datée à sa **fin**. **La mention « Force » du
journal de purge signifie une purge forcée à la main**, pas la purge automatique — la lire avant d'attribuer l'effet.
L'horodatage du journal d'accès vient de l'**horloge murale** de la VM, qui peut reculer (§4). Le journal d'accès du
conteneur est une fenêtre glissante : archiver le dump (`D:\qdrant-backups\access-logs\`) avant qu'il tourne.

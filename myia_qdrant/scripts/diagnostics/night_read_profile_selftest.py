"""Auto-test de night_read_profile.py (instrument versionne, lecture seule).

usage: python night_read_profile_selftest.py

Sur un journal de SYNTHESE (dates, durees, UA) : le tableau rendu doit dire exactement ce que le
journal contient. Un instrument qui se trompe sur une entree qu'il connait est un instrument dont
on ne peut pas lire les chiffres.

Mesure 30/12/2026 — ce que cet auto-test a vu des sa premiere version utile : l'instrument
classifiait les ecritures par `path.endswith('/points')`, or le chemin reel porte une chaine de
requete (`PUT .../points?wait=false`) ; sur 72 h de journal reel cela laissait 14 553 ecritures
(dont 529 defauts) hors du profil et surestimait chaque fenetre « propre ».

L'auto-test ne lit QUE le journal synthetique : sans `--archive-dir` explicite, l'instrument lirait
les archives (.log.gz) a chacun de ses passages (mesure 30/12 : quatre passages > 300 s).
"""
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
INSTRUMENT = os.path.join(HERE, "night_read_profile.py")
COLL = "roo_tasks_semantic_index"
P = "/collections/%s/" % COLL

# Repertoire d'archives inexistant : l'instrument l'ignore (os.path.isdir) et ne lit que --extra.
NO_ARCHIVE = os.path.join(tempfile.gettempdir(), "night_read_profile_selftest_no_archive")


def line(ts, meth, path, status, size, ref, ua, dur):
    return ('%sZ  INFO actix_web::middleware::logger: 172.18.0.1 "%s %s HTTP/1.1" %d %d "%s" "%s" %s'
            % (ts, meth, path, status, size, ref, ua, dur))


def build_log():
    out = []
    # ---- nuit du 10/12 (00:00-06:00Z) : 7 lectures dont 2 defauts, 1 ecriture lente ----
    out.append(line("2026-12-10T00:10:00", "POST", P + "points/scroll", 200, 100, "-", "qdrant-js/1.20.0", "0.05"))
    out.append(line("2026-12-10T00:20:00", "POST", P + "points/query?timeout=30", 200, 100, "-", "qdrant-js/1.20.0", "0.30"))
    out.append(line("2026-12-10T00:30:00", "POST", P + "points/scroll", 200, 100, "-", "qdrant-js/1.20.0", "7.50"))   # > 5 s
    out.append(line("2026-12-10T01:37:10", "POST", P + "points/query?timeout=30", 200, 100, "-", "qdrant-js/1.20.0", "0.20"))
    out.append(line("2026-12-10T02:00:00", "POST", P + "points/scroll", 200, 100, "-", "qdrant-js/1.20.0", "0.10"))
    out.append(line("2026-12-10T03:00:00", "POST", P + "points/count", 500, 120, "-", "qdrant-js/1.20.0", "60.10"))  # 5xx ET > 5 s
    out.append(line("2026-12-10T03:10:00", "POST", P + "points/scroll", 200, 100, "-", "qdrant-js/1.20.0", "0.20"))
    # sonde de la lane : exclue (30 s ne doit compter ni dans les lectures ni dans les defauts)
    out.append(line("2026-12-10T04:00:00", "POST", P + "points/scroll", 200, 100, "lane-sweep-probe/1", "qdrant-js/1.20.0", "30.00"))
    # /snapshots : la passe de nuit, pas du trafic client
    out.append(line("2026-12-10T05:00:00", "POST", P + "snapshots", 200, 100, "-", "qdrant-js/1.20.0", "90.00"))
    # une ecriture lente, sous la forme REELLE du chemin (chaine de requete comprise)
    out.append(line("2026-12-10T05:30:00", "PUT", P + "points?wait=true", 200, 100, "-", "qdrant-js/1.20.0", "9.00"))

    # ---- nuit du 11/12 (00:00-06:00Z) : lectures saines, une ECRITURE lente ferme la fenetre ----
    out.append(line("2026-12-11T00:15:00", "POST", P + "points/scroll", 200, 100, "-", "qdrant-js/1.20.0", "0.05"))
    out.append(line("2026-12-11T01:00:00", "POST", P + "points/query?timeout=30", 200, 100, "-", "qdrant-js/1.20.0", "0.40"))
    out.append(line("2026-12-11T01:30:00", "POST", P + "points/scroll", 200, 100, "-", "qdrant-js/1.20.0", "0.10"))
    out.append(line("2026-12-11T02:00:00", "PUT", P + "points?wait=false", 200, 95, "-", "qdrant-js/1.20.0", "0.05"))
    out.append(line("2026-12-11T03:00:00", "PUT", P + "points?wait=true", 200, 96, "-", "qdrant-js/1.20.0", "12.00"))   # defaut d'ECRITURE
    out.append(line("2026-12-11T04:00:00", "POST", P + "points/scroll", 200, 100, "-", "qdrant-js/1.20.0", "0.10"))
    out.append(line("2026-12-11T05:00:00", "POST", P + "points/query", 200, 100, "-", "vigie-po2026/1.4", "0.50"))     # vecteur SANS timeout
    out.append(line("2026-12-11T05:30:00", "PUT", P + "index?wait=false", 200, 20, "-", "qdrant-js/1.20.0", "0.20"))    # ecriture : index
    out.append(line("2026-12-11T05:45:00", "POST", P + "points/payload?wait=true", 200, 20, "-", "qdrant-js/1.20.0", "0.30"))  # ecriture : payload
    out.append(line("2026-12-11T05:50:00", "POST", P + "points/search", 200, 100, "-", "qdrant-js/1.20.0", "0.20"))    # lecture : search
    # une ligne hors fenetre (17h) : comptee par le passage 17-20h, pas par 00-06h
    out.append(line("2026-12-11T17:40:00", "POST", P + "points/scroll", 200, 100, "-", "qdrant-js/1.20.0", "6.00"))
    return out


def run(log_lines, extra_args=()):
    fd, path = tempfile.mkstemp(suffix=".log")
    with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as fh:
        fh.write("\n".join(log_lines) + ("\n" if log_lines else ""))
    try:
        proc = subprocess.run([sys.executable, INSTRUMENT, "--collection", COLL,
                               "--archive-dir", NO_ARCHIVE,
                               "--min-coverage", "1",
                               "--extra", path] + list(extra_args),
                              capture_output=True, text=True)
        return proc.returncode, proc.stdout + proc.stderr
    finally:
        os.remove(path)


def cells(out, night):
    """Cellules de la ligne d'une nuit, sans les espaces de marge ; [] si la nuit est absente."""
    rows = [l for l in out.splitlines() if l.startswith(night + " ")]
    if not rows:
        return []
    return [c.strip() for c in rows[0].split("|")]


def main():
    checks = []

    def check(name, cond):
        checks.append((name, bool(cond)))

    check("le repertoire d'archives de l'auto-test n'existe pas (rien d'autre n'est lu)",
          not os.path.isdir(NO_ARCHIVE))

    rc, out = run(build_log())
    check("l'instrument rend exit 0", rc == 0)
    check("un seul fichier lu (le journal synthetique)", "fichiers lus: 1 " in out)

    # ---------------- nuit du 10/12 ----------------
    c = cells(out, "12-10")
    check("12-10 presente", bool(c))
    if c:
        lect = c[2].split()
        vect = c[3].split()
        ecrit = c[6].split()
        # lectures : scroll, query, scroll, query, scroll, count, scroll = 7 ; sonde et /snapshots exclues
        check("12-10 : 7 lectures, 2 defauts, 1 5xx, 2 > 5 s", lect == ["7/2", "1", "2"])
        check("12-10 : 2 vecteur (00:20 et 01:37), 0 > 5 s", vect == ["2", "0"])
        check("12-10 : chaine 01:37:10 en qdrant-js", c[4] == "01:37:10 qdrant-js")
        # defauts a 00:30 et 03:00 : la plus longue fenetre sans defaut est 00:30 -> 03:00 (150 min),
        # elle contient le vecteur de 01:37 ; la sonde de 04:00 (30 s) ne la ferme pas
        check("12-10 : fenetre propre 150.0 min (00:30 -> 03:00), 1 vect",
              c[5] == "150.0 min (00:30:00 -> 03:00:00), 1 vect")
        # l'ecriture PUT .../points?wait=true (9 s) : comptee, et lente
        check("12-10 : 1 ecriture (?wait=), 1 > 5 s", ecrit == ["1", "1"])
        check("12-10 : couverture = 8 requetes (7 lectures + 1 ecriture)", c[1] == "8")
        check("12-10 : mesurable", c[7] == "oui")

    # ---------------- nuit du 11/12 ----------------
    c = cells(out, "12-11")
    check("12-11 presente", bool(c))
    if c:
        lect = c[2].split()
        vect = c[3].split()
        ecrit = c[6].split()
        # scroll, query, scroll, scroll, query (sans timeout), search = 6 lectures ; aucune ecriture n'est une lecture
        check("12-11 : 6 lectures (dont le search), 0 defaut", lect == ["6/0", "0", "0"])
        check("12-11 : 2 vecteur (dont un sans timeout), 0 > 5 s", vect == ["2", "0"])
        check("12-11 : aucune requete vecteur dans la fenetre de chaine", c[4] == "aucune")
        # l'ECRITURE de 12 s a 03:00 ferme la fenetre : 00:15 -> 03:00 (165 min) puis 03:00 -> 05:50 (170 min).
        # Sans les ecritures l'instrument aurait rendu 335.0 min (00:15 -> 05:50).
        check("12-11 : une ecriture lente ferme la fenetre propre -> 170.0 min (03:00 -> 05:50), 1 vect",
              c[5] == "170.0 min (03:00:00 -> 05:50:00), 1 vect")
        check("12-11 : 4 ecritures (2 PUT points, PUT index, POST payload), 1 > 5 s", ecrit == ["4", "1"])
        check("12-11 : couverture = 10 requetes (6 lectures + 4 ecritures)", c[1] == "10")

    # une ligne rejouee (meme ligne dans deux dumps) est dedupliquee
    rc_dup, out_dup = run(build_log() + build_log()[:3] + build_log()[-1:])
    cd = cells(out_dup, "12-10")
    cd11 = cells(out_dup, "12-11")
    check("doublons dedupliques (12-10 inchangee)", bool(cd) and cd[2].split() == ["7/2", "1", "2"] and cd[1] == "8")
    check("doublons dedupliques (12-11 inchangee)", bool(cd11) and cd11[6].split() == ["4", "1"] and cd11[1] == "10")

    # ---------------- passage 17-20h ----------------
    rc2, out2 = run(build_log(), ("--from-hour", "17", "--to-hour", "20",
                                  "--chain-from", "17:30", "--chain-to", "17:50"))
    check("passage 17-20h : exit 0", rc2 == 0)
    check("passage 17-20h : une seule nuit (12-11), la 12-10 est absente",
          "12-11" in out2 and "12-10" not in out2)
    c = cells(out2, "12-11")
    check("passage 17-20h : 1 lecture, 1 defaut > 5 s, 0 vecteur, 0 ecriture, fenetre n/a",
          bool(c) and c[2].split() == ["1/1", "0", "1"] and c[3].split() == ["0", "0"]
          and c[5] == "n/a" and c[6].split() == ["0", "0"])

    # ---------------- couverture ----------------
    rc3, out3 = run(build_log(), ("--min-coverage", "1000"))
    c = cells(out3, "12-10")
    c_def = cells(out, "12-10")
    check("couverture < seuil : nuit rendue NON MESURABLE, pas « propre » (la meme nuit est « oui » sous le seuil de l'auto-test)",
          bool(c) and c[7].startswith("NON") and bool(c_def) and c_def[7] == "oui")

    # ---------------- journal vide ----------------
    rc4, out4 = run([])
    check("journal vide : 0 requete, 0 nuit, rien n'est mesure",
          rc4 == 0 and "requetes de la collection (dedupliquees): 0 " in out4 and "nuits: 0 " in out4)
    check("journal vide : aucune ligne de nuit dans le tableau",
          not any(l.startswith("12-") for l in out4.splitlines()))

    failed = [n for n, ok in checks if not ok]
    for n, ok in checks:
        if not ok:
            print("  FAIL %s" % n)
    print("selftest night_read_profile.py : %d controles, %d echec(s)" % (len(checks), len(failed)))
    return 0 if not failed else 1


if __name__ == "__main__":
    sys.exit(main())

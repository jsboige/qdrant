"""Auto-test de night_read_profile.py (instrument versionne, lecture seule).

usage: python night_read_profile_selftest.py

Sur un journal de SYNTHESE (dates de FIN, durees, UA) : le tableau rendu doit dire exactement ce
que le journal contient. Un instrument qui se trompe sur une entree qu'il connait est un
instrument dont on ne peut pas lire les chiffres.

Ce que cet auto-test a deja vu (30/12/2026), tous deux corriges le jour meme :
  - l'instrument classait les ecritures par `path.endswith('/points')`, or le chemin reel porte une
    chaine de requete (`PUT .../points?wait=false`) ; sur 72 h de journal reel cela laissait
    14 553 ecritures (dont 529 defauts) hors du profil et surestimait chaque fenetre « propre » ;
  - sa docstring datait les defauts par leur DEBUT et son code par leur FIN.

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
Q = "qdrant-js/1.20.0"

# Repertoire d'archives inexistant : l'instrument l'ignore (os.path.isdir) et ne lit que --extra.
NO_ARCHIVE = os.path.join(tempfile.gettempdir(), "night_read_profile_selftest_no_archive")


def line(ts, meth, path, status, size, ref, ua, dur):
    """Une ligne d'acces : `ts` est l'heure de FIN de la reponse."""
    return ('%sZ  INFO actix_web::middleware::logger: 172.18.0.1 "%s %s HTTP/1.1" %d %d "%s" "%s" %s'
            % (ts, meth, path, status, size, ref, ua, dur))


def build_log():
    out = []
    # ---- nuit du 09/12 : un defaut dont le DEBUT tombe dans la fenetre de protocole 01:37-01:43 ----
    # fin 01:39:00, 6 s -> debut 01:38:54
    out.append(line("2026-12-09T01:39:00", "POST", P + "points/scroll", 200, 100, "-", Q, "6.00"))
    # fin 01:40:00, 0.5 s -> debut 01:39:59.5 : 1re requete vecteur de la fenetre de chaine
    out.append(line("2026-12-09T01:40:00", "POST", P + "points/query", 200, 100, "-", "vigie-po2026/1.4", "0.50"))

    # ---- nuit du 10/12 (00:00-06:00Z) : 7 lectures dont 2 defauts, 1 ecriture lente ----
    out.append(line("2026-12-10T00:10:00", "POST", P + "points/scroll", 200, 100, "-", Q, "0.05"))
    out.append(line("2026-12-10T00:20:00", "POST", P + "points/query?timeout=30", 200, 100, "-", Q, "0.30"))
    out.append(line("2026-12-10T00:30:00", "POST", P + "points/scroll", 200, 100, "-", Q, "7.50"))   # > 5 s, debut 00:29:52
    out.append(line("2026-12-10T01:37:10", "POST", P + "points/query?timeout=30", 200, 100, "-", Q, "0.20"))
    out.append(line("2026-12-10T02:00:00", "POST", P + "points/scroll", 200, 100, "-", Q, "0.10"))
    out.append(line("2026-12-10T03:00:00", "POST", P + "points/count", 500, 120, "-", Q, "60.10"))  # 5xx ET > 5 s, debut 02:58:59.9
    out.append(line("2026-12-10T03:10:00", "POST", P + "points/scroll", 200, 100, "-", Q, "0.20"))
    # sonde de la lane : exclue (30 s ne doit compter ni dans les lectures ni dans les defauts)
    out.append(line("2026-12-10T04:00:00", "POST", P + "points/scroll", 200, 100, "lane-sweep-probe/1", Q, "30.00"))
    # /snapshots : la passe de nuit, pas du trafic client
    out.append(line("2026-12-10T05:00:00", "POST", P + "snapshots", 200, 100, "-", Q, "90.00"))
    # une ecriture lente, sous la forme REELLE du chemin (chaine de requete comprise) ; debut 05:29:51
    out.append(line("2026-12-10T05:30:00", "PUT", P + "points?wait=true", 200, 100, "-", Q, "9.00"))

    # ---- nuit du 11/12 (00:00-06:00Z) : lectures saines, une ECRITURE lente ferme la fenetre ----
    out.append(line("2026-12-11T00:15:00", "POST", P + "points/scroll", 200, 100, "-", Q, "0.05"))
    out.append(line("2026-12-11T01:00:00", "POST", P + "points/query?timeout=30", 200, 100, "-", Q, "0.40"))
    out.append(line("2026-12-11T01:30:00", "POST", P + "points/scroll", 200, 100, "-", Q, "0.10"))
    out.append(line("2026-12-11T02:00:00", "PUT", P + "points?wait=false", 200, 95, "-", Q, "0.05"))
    out.append(line("2026-12-11T03:00:00", "PUT", P + "points?wait=true", 200, 96, "-", Q, "12.00"))   # defaut d'ECRITURE, debut 02:59:48
    out.append(line("2026-12-11T04:00:00", "POST", P + "points/scroll", 200, 100, "-", Q, "0.10"))
    out.append(line("2026-12-11T05:00:00", "POST", P + "points/query", 200, 100, "-", "vigie-po2026/1.4", "0.50"))     # vecteur SANS timeout
    out.append(line("2026-12-11T05:30:00", "PUT", P + "index?wait=false", 200, 20, "-", Q, "0.20"))    # ecriture : index
    out.append(line("2026-12-11T05:45:00", "POST", P + "points/payload?wait=true", 200, 20, "-", Q, "0.30"))  # ecriture : payload
    out.append(line("2026-12-11T05:50:00", "POST", P + "points/search", 200, 100, "-", Q, "0.20"))    # lecture : search
    # SONDES DE LA LANE sur `POST points/search` : l'e2e (curl) et le script de sweep (PowerShell).
    # Elles ne doivent compter NI dans les lectures NI dans les defauts NI dans la borne de la fenetre.
    out.append(line("2026-12-11T05:55:00", "POST", P + "points/search", 200, 100, "-", "curl/8.14.1", "20.00"))
    out.append(line("2026-12-11T05:57:00", "POST", P + "points/search", 200, 100, "-",
                    "Mozilla/5.0 (Windows NT 10.0; PowerShell/7.5.2)", "25.00"))
    # une ligne hors fenetre (17h) : comptee par le passage 17-20h, pas par 00-06h
    out.append(line("2026-12-11T17:40:00", "POST", P + "points/scroll", 200, 100, "-", Q, "6.00"))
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
    check("l'en-tete porte la fenetre de protocole", "protocole 01:37-01:43" in out)

    # ---------------- nuit du 09/12 : defaut DANS la fenetre de protocole ----------------
    c = cells(out, "12-09")
    check("12-09 presente", bool(c))
    if c:
        check("12-09 : 2 lectures, 1 defaut, 0 5xx, 1 > 5 s", c[2].split() == ["2/1", "0", "1"])
        check("12-09 : chaine = la requete vecteur de 01:39:59 (par son DEBUT)", c[4] == "01:39:59 vigie-po2026")
        check("12-09 : 1 defaut dans la fenetre de protocole 01:37-01:43", c[8] == "1")
        check("12-09 : 1er defaut date par son debut (01:38:54, pas 01:39:00)", c[9] == "01:38:54 scroll 200 qdrant-js")
        check("12-09 : couverture = 2", c[1] == "2")

    # ---------------- nuit du 10/12 ----------------
    c = cells(out, "12-10")
    check("12-10 presente", bool(c))
    if c:
        lect = c[2].split()
        vect = c[3].split()
        ecrit = c[6].split()
        # lectures : scroll, query, scroll, query, scroll, count, scroll = 7 ; sonde et /snapshots exclues
        check("12-10 : 7 lectures, 2 defauts, 1 5xx, 2 > 5 s", lect == ["7/2", "1", "2"])
        check("12-10 : 2 vecteur, 0 > 5 s", vect == ["2", "0"])
        check("12-10 : chaine 01:37:09 en qdrant-js (debut, pas fin 01:37:10)", c[4] == "01:37:09 qdrant-js")
        # defauts aux debuts 00:29:52 et 02:58:59 (lectures) et 05:29:51 (ECRITURE). Trois fenetres :
        # 19.9 min, 149.1 min (le vecteur de 01:37 y est) et 150.9 min (aucun vecteur) : la plus longue
        # est celle-ci, et elle ne prouve rien — la table le dit par son « 0 vect » ; la sonde de 04:00
        # (30 s) ne ferme aucune fenetre.
        check("12-10 : fenetre propre 150.9 min (02:58:59 -> 05:29:51), 0 vect — la plus longue est SANS vecteur",
              c[5] == "150.9 min (02:58:59 -> 05:29:51), 0 vect")
        # l'ecriture PUT .../points?wait=true (9 s) : comptee, et lente
        check("12-10 : 1 ecriture (?wait=), 1 > 5 s", ecrit == ["1", "1"])
        check("12-10 : couverture = 8 requetes (7 lectures + 1 ecriture)", c[1] == "8")
        check("12-10 : mesurable", c[7] == "oui")
        check("12-10 : 0 defaut dans la fenetre de protocole", c[8] == "0")
        check("12-10 : 1er defaut = le scroll de 00:29:52 (fin 00:30:00 - 7,50 s)", c[9] == "00:29:52 scroll 200 qdrant-js")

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
        # l'ECRITURE de 12 s (debut 02:59:48) ferme la fenetre : 00:14:59 -> 02:59:48 (164.8 min) puis
        # 02:59:48 -> 05:50:00 (170.2 min, bornee par la FIN de la derniere reponse).
        # Sans les ecritures l'instrument aurait rendu une fenetre unique de ~335 min.
        check("12-11 : une ecriture lente ferme la fenetre propre -> 170.2 min (02:59:48 -> 05:50:00), 1 vect",
              c[5] == "170.2 min (02:59:48 -> 05:50:00), 1 vect")
        check("12-11 : 4 ecritures (2 PUT points, PUT index, POST payload), 1 > 5 s", ecrit == ["4", "1"])
        check("12-11 : couverture = 10 requetes (6 lectures + 4 ecritures)", c[1] == "10")
        check("12-11 : 0 defaut dans la fenetre de protocole", c[8] == "0")
        check("12-11 : 1er defaut = l'ECRITURE de 02:59:48 (aucun defaut de lecture)", c[9] == "02:59:48 PUT-points 200 qdrant-js")
        # sondes de la lane (curl + PowerShell sur POST points/search) : exclues des lectures,
        # des defauts ET de la borne de la fenetre (sinon la fenetre finirait a 05:57).
        check("12-11 : les sondes de la lane (curl, PowerShell) sont exclues : 6 lectures, 0 defaut",
              lect == ["6/0", "0", "0"])
        check("12-11 : les sondes de la lane ne ferment pas la fenetre propre (fin 05:50:00)",
              c[5] == "170.2 min (02:59:48 -> 05:50:00), 1 vect")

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
    check("passage 17-20h : une seule nuit (12-11), les 09 et 10/12 sont absentes",
          "12-11" in out2 and "12-10" not in out2 and "12-09" not in out2)
    c = cells(out2, "12-11")
    check("passage 17-20h : 1 lecture, 1 defaut > 5 s, 0 vecteur, 0 ecriture",
          bool(c) and c[2].split() == ["1/1", "0", "1"] and c[3].split() == ["0", "0"] and c[6].split() == ["0", "0"])
    check("passage 17-20h : fenetre nulle apres le defaut (debut 17:39:54 -> fin 17:40:00)",
          bool(c) and c[5] == "0.1 min (17:39:54 -> 17:40:00), 0 vect")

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

    # ---------------- CSV ----------------
    rc5, out5 = run(build_log(), ("--csv",))
    rows5 = [l for l in out5.splitlines() if l.startswith("2026-12-10,")]
    check("CSV : une ligne par nuit, 17 champs, memes comptes que la table",
          rc5 == 0 and len(rows5) == 1 and len(rows5[0].split(",")) == 17
          and rows5[0].split(",")[3] == "2" and rows5[0].split(",")[15] == "0")

    failed = [n for n, ok in checks if not ok]
    for n, ok in checks:
        if not ok:
            print("  FAIL %s" % n)
    print("selftest night_read_profile.py : %d controles, %d echec(s)" % (len(checks), len(failed)))
    return 0 if not failed else 1


if __name__ == "__main__":
    sys.exit(main())

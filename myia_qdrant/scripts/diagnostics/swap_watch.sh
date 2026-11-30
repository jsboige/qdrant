#!/bin/bash
# Echantillonneur de la residence memoire du processus qdrant (LECTURE SEULE).
# Une ligne par minute : heure UTC, VmRSS, VmSwap (kB), majflt du processus, swap du cgroup (octets).
# A croiser avec le journal d'acces par swap_sign_test.py : le journal donne l'instant et la duree
# d'une requete vecteur, ce fichier donne le VmSwap de part et d'autre.
#
# usage: swap_watch.sh <fichier-sortie> [duree-secondes, defaut 24000] [conteneur, defaut qdrant_production]
# - VmRSS / VmSwap sont en kB : convertir par script (11 452 568 kB = 10,92 Gio), jamais de tete.
# - aucune requete n'est emise au moteur : lecture de /proc et du cgroup seulement.
# - un appel docker exec qui echoue ecrit son erreur dans le fichier ; le parseur l'ignore,
#   l'intervalle suivant couvre deux minutes (le total telescopique reste exact).
OUT="${1:?usage: swap_watch.sh <fichier-sortie> [duree-s] [conteneur]}"
END=$(( $(date +%s) + ${2:-24000} ))
C="${3:-qdrant_production}"
while [ "$(date +%s)" -lt "$END" ]; do
  docker exec "$C" sh -c '
    pid=$(pidof qdrant | cut -d" " -f1)
    [ -n "$pid" ] || exit 0
    rss=$(awk "/^VmRSS:/ {print \$2}" /proc/$pid/status)
    swp=$(awk "/^VmSwap:/ {print \$2}" /proc/$pid/status)
    # /proc/<pid>/stat : on coupe apres la DERNIERE parenthese (un nom avec espace decalerait tout) ;
    # ensuite majflt est le 10e champ (12 - 2).
    set -- $(sed "s/.*) //" /proc/$pid/stat)
    printf "%s VmRSS=%s VmSwap=%s majflt=%s cgroup_swap=%s\n" \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$rss" "$swp" "${10}" "$(cat /sys/fs/cgroup/memory.swap.current)"
  ' >> "$OUT" 2>&1
  sleep 60
done
echo "SWAPWATCH: termine"

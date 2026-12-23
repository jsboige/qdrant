#!/bin/bash
# Probe: does the /srv/qdrant-e alias resolve the anti-split-brain sentinel
# INSIDE the Docker Desktop proxy mount namespace?
#
# Why this file exists (measured 03/11/2026): the pathfix overlay binds
# \\wsl.localhost\Ubuntu\srv\qdrant-e\... and it is the DD proxy -- not PID-1 --
# that resolves that path. The proxy lives in a PRIVATE COPY of the mount
# namespace, so PID-1 propagation does not reach it: the alias can be alive in
# PID-1 (sentinel 285) and dead in the proxy (pointing at a stale rootfs dir).
#
# Run from the Windows side (root is REQUIRED: nsenter needs setns):
#   MSYS_NO_PATHCONV=1 wsl -u root -- bash /mnt/d/qdrant/myia_qdrant/scripts/monitoring/probe_srv_alias.sh
#
# Verdicts (one line each):
#   proxy-alias-ok:pid=<pid> sentinel=285     the alias resolves inside the proxy ns
#   proxy-alias-DEAD:pid=<pid> sentinel='<sz>' (expected 285)   it does not
#   NO-PROXY-NS-FOUND ...                     no docker-desktop-* process matched
#   NOT-MEASURED-NEED-ROOT (uid=<n> ...)      NOT run as root (exit 3): nsenter cannot
#                                             enter the proxy ns, NOTHING was measured
#
# D6 (outage of 12/12/2026): without root, nsenter fails ("Operation not
# permitted") for every pid, the stat comes back empty and the old script printed
# proxy-alias-DEAD + NO-PROXY-NS-FOUND -- a FALSE "alias dead" verdict on a
# healthy alias. Non-root is a measurement failure, not a finding: distinct
# verdict, exit 3, and no DEAD / NO-PROXY line at all.
set -u
if [ "$(id -u)" != "0" ]; then
  echo "NOT-MEASURED-NEED-ROOT (uid=$(id -u) : nsenter ne peut pas entrer dans le ns du proxy ; relancer avec wsl -u root --)"
  exit 3
fi
expected=285
found=0
for f in /proc/[0-9]*/comm; do
  grep -q docker-desktop "$f" 2>/dev/null || continue
  p="${f#/proc/}"; p="${p%/comm}"
  sz=$(nsenter -t "$p" -m -- stat -c %s /srv/qdrant-e/qdrant_data/storage/.qdrant_vhdx_sentinel 2>/dev/null)
  if [ "$sz" = "$expected" ]; then
    echo "proxy-alias-ok:pid=$p sentinel=$sz"
    found=1
  else
    echo "proxy-alias-DEAD:pid=$p sentinel='${sz}' (expected $expected)"
  fi
done
if [ "$found" -eq 0 ]; then
  echo "NO-PROXY-NS-FOUND (Docker Desktop proxy not running, or alias absent everywhere)"
fi

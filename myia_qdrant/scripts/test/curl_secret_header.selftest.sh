#!/usr/bin/env bash
# Self-test of curl_secret (myia_qdrant/scripts/lib/curl_secret_header.sh) and of the e2e script
# that now uses it. Fake keys only; a local HTTP server on 127.0.0.1; nothing outside a temp
# directory is written.
#
# What it proves:
#   T1  the helper really sends the header (the server echoes the value it received);
#   T2  the header VALUE is NOT on the command line of the curl process (Win32_Process.CommandLine,
#       the surface the fix removes);
#   T3  CONTROL: the former form — the header name and value passed to curl as an argument — IS
#       read there, so T2's "not seen" is a measurement and not a blind probe;
#   T4  a value holding a double quote and a backslash arrives intact;
#   T5  the helper returns curl's exit status;
#   T6  the REAL e2e script, copied into a temp tree with a fake .env.production, passes end to end
#       against a fake stack (exit 0, expected lines, neither fake key in its output); sampled all
#       along the run, the curl command lines show every one of its five requests and neither fake
#       key appears in any sample;
#   T7  scan_collections_config.ps1 — run from its own default .env.production (fake) under every
#       PowerShell available (pwsh 7, Windows PowerShell 5.1) — lists the fake collections, writes
#       its JSON export, and its key is on the command line of NO sampled process;
#   T8  no live script under myia_qdrant/scripts/ (archive/ excepted) passes a secret header to curl
#       as an argument any more.
#
# Windows only: the probe reads Win32_Process.CommandLine.
# Usage:  bash myia_qdrant/scripts/test/curl_secret_header.selftest.sh   (from anywhere)
# Exit:   0 all checks pass · 1 at least one failure · 2 cannot run here (not Windows / tool missing)

set -uo pipefail

case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) ;;
  *) echo "SKIP: this self-test needs Windows (Win32_Process.CommandLine); nothing measured." >&2; exit 2 ;;
esac
for tool in curl python powershell.exe cygpath; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "SKIP: '$tool' not found on PATH; nothing measured." >&2
    exit 2
  fi
done

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$HERE/../lib/curl_secret_header.sh"
E2E="$HERE/e2e_semantic_search.sh"
if [[ ! -f "$LIB" ]]; then
  echo "FAIL: helper not found: $LIB" >&2
  exit 1
fi
# shellcheck source=/dev/null
. "$LIB"

T="$(mktemp -d "${TMPDIR:-/tmp}/curl_secret_selftest.XXXXXX")" || { echo "FAIL: mktemp" >&2; exit 1; }
SERVER_A_PID=""; SERVER_B_PID=""; LAST_SNAP_PID=""

cleanup() {
  [[ -n "$LAST_SNAP_PID" ]] && kill "$LAST_SNAP_PID" 2>/dev/null
  [[ -n "$SERVER_A_PID" ]] && kill "$SERVER_A_PID" 2>/dev/null
  [[ -n "$SERVER_B_PID" ]] && kill "$SERVER_B_PID" 2>/dev/null
  local f
  for f in probe.ps1 probe_all.ps1 server.py port_a port_b samples release snap_helper.txt snap_ctrl.txt \
           e2e_out.txt e2e_samples.txt e2e_rc server_a.log server_b.log scan_samples.txt \
           scan_pwsh.txt scan_pwsh.txt.rc scan_powershell.txt scan_powershell.txt.rc \
           tree/myia_qdrant/.env.production \
           tree/myia_qdrant/scripts/test/e2e_semantic_search.sh \
           tree/myia_qdrant/scripts/utilities/scan_collections_config.ps1 \
           tree/myia_qdrant/scripts/lib/curl_secret_header.sh; do
    rm -f -- "$T/$f"
  done
  rm -f -- "$T"/tree/myia_qdrant/diagnostics/collections_scan_*.json
  local d
  for d in tree/myia_qdrant/scripts/test tree/myia_qdrant/scripts/utilities tree/myia_qdrant/scripts/lib \
           tree/myia_qdrant/scripts tree/myia_qdrant/diagnostics tree/myia_qdrant tree; do
    rmdir -- "$T/$d" 2>/dev/null
  done
  rmdir -- "$T" 2>/dev/null
}
trap cleanup EXIT

checks=0; failc=0
pass()   { checks=$((checks + 1)); echo "  ok   $*"; }
fail()   { checks=$((checks + 1)); failc=$((failc + 1)); echo "  FAIL $*"; }
check()  { local label="$1"; shift; if "$@"; then pass "$label"; else fail "$label"; fi; }
refute() { local label="$1"; shift; if "$@"; then fail "$label"; else pass "$label"; fi; }

echo "curl_secret self-test (temp: $T)"

# ---- fixtures ---------------------------------------------------------
cat > "$T/probe.ps1" <<'PS'
Get-CimInstance Win32_Process -Filter "Name='curl.exe'" | ForEach-Object { $_.CommandLine }
PS
cat > "$T/probe_all.ps1" <<'PS'
Get-CimInstance Win32_Process -Filter "Name='curl.exe' OR Name='pwsh.exe' OR Name='powershell.exe'" | ForEach-Object { $_.CommandLine }
PS

# hold mode "release": every request waits until the file $T/release exists, then deletes it.
# hold mode "samples": every request waits until two sample ticks have been appended to $T/samples
# (so a snapshot is taken while the request is in flight).
cat > "$T/server.py" <<'PY'
import json, os, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

portfile, holdmode, samples, release = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]

def count_lines(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            return sum(1 for _ in f)
    except OSError:
        return 0

def hold():
    if holdmode == "none":
        return
    if holdmode == "release":
        deadline = time.time() + 25
        while time.time() < deadline:
            if os.path.exists(release):
                try:
                    os.remove(release)
                except OSError:
                    pass
                return
            time.sleep(0.05)
        return
    start = count_lines(samples)
    deadline = time.time() + 12
    while time.time() < deadline:
        if count_lines(samples) >= start + 2:
            return
        time.sleep(0.05)

class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass
    def _raw(self, text, code=200):
        body = text.encode("utf-8", "replace")
        self.send_response(code)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def _json(self, obj, code=200):
        self._raw(json.dumps(obj), code)
    def _handle(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n:
            self.rfile.read(n)
        hold()
        p = self.path.split("?")[0]
        if p == "/echo":
            self._raw(self.headers.get("api-key", ""))
        elif p == "/echo-x":
            self._raw(self.headers.get("X-Value", ""))
        elif p == "/models":
            self._json({"object": "list", "data": [{"id": "fake-model"}]})
        elif p == "/embeddings":
            self._json({"data": [{"embedding": [0.01] * 2560}]})
        elif p.startswith("/collections/") and p.endswith("/points/search"):
            self._json({"result": [{"id": i, "score": 0.9 - i * 0.01} for i in range(5)]})
        elif p.startswith("/collections/"):
            self._json({"result": {"status": "green", "points_count": 123, "vectors_count": 120,
                                   "config": {"params": {"vectors": {"size": 2560}},
                                              "optimizer_config": {"indexing_threshold": 20000,
                                                                   "max_segment_size": None}}}})
        elif p == "/collections":
            self._json({"result": {"collections": [{"name": "c_alpha"}, {"name": "c_beta"}]}})
        else:
            self._raw("unknown path", 404)
    do_GET = _handle
    do_POST = _handle

srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
with open(portfile, "w") as f:
    f.write(str(srv.server_address[1]))
srv.serve_forever()
PY

wait_file() {
  local f="$1" i=0
  while [[ ! -s "$f" && $i -lt 300 ]]; do sleep 0.05; i=$((i + 1)); done
  [[ -s "$f" ]]
}

python "$T/server.py" "$T/port_a" release "$T/samples" "$T/release" > "$T/server_a.log" 2>&1 &
SERVER_A_PID=$!
python "$T/server.py" "$T/port_b" samples "$T/samples" "$T/release" > "$T/server_b.log" 2>&1 &
SERVER_B_PID=$!

if ! wait_file "$T/port_a" || ! wait_file "$T/port_b"; then
  fail "fake servers did not start (see $T/server_a.log, $T/server_b.log)"
  echo "       $(head -c 300 "$T/server_a.log" 2>/dev/null) $(head -c 300 "$T/server_b.log" 2>/dev/null)"
  echo ""
  echo "curl_secret selftest: $checks checks, $failc failure(s)"
  exit 1
fi
PORT_A="$(cat "$T/port_a")"; PORT_B="$(cat "$T/port_b")"
echo "  fake stack on 127.0.0.1:$PORT_A (hold: release) and 127.0.0.1:$PORT_B (hold: samples)"

# Snapshot the curl.exe command lines while the wrapped command is in flight, then release.
run_held() {
  local snap="$1"; shift
  ( powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -w "$T/probe.ps1")" > "$snap" 2>/dev/null
    : > "$T/release" ) &
  LAST_SNAP_PID=$!
  "$@"
  local rc=$?
  wait "$LAST_SNAP_PID" 2>/dev/null
  LAST_SNAP_PID=""
  return $rc
}

# ---- T1 + T2: the helper sends the header; the value is not on the command line ----
SECRET_HELPER="fake-helper-secret-4f1c2a"
body="$(run_held "$T/snap_helper.txt" curl_secret api-key "$SECRET_HELPER" --max-time 30 "http://127.0.0.1:$PORT_A/echo")"
check "T1 helper: header received by the server (len ${#body}, expected ${#SECRET_HELPER})" test "$body" = "$SECRET_HELPER"
check "T2 helper: the probe really saw a curl process (not blind)" grep -q curl "$T/snap_helper.txt"
refute "T2 helper: the header value is on NO sampled curl command line" grep -qF -- "$SECRET_HELPER" "$T/snap_helper.txt"

# ---- T3: CONTROL — the former form is visible in the same probe ----
SECRET_CTRL="fake-control-secret-9b7e3d"
hdr="api-key: $SECRET_CTRL"
body="$(run_held "$T/snap_ctrl.txt" curl -s --max-time 30 -H "$hdr" "http://127.0.0.1:$PORT_A/echo")"
check "T3 control: header received by the server" test "$body" = "$SECRET_CTRL"
check "T3 control: the former form IS read on the curl command line (instrument is not blind)" grep -qF -- "$SECRET_CTRL" "$T/snap_ctrl.txt"

# ---- T4: escaping of a quote and a backslash ----
VAL='quo"te\back'
: > "$T/release"
body="$(curl_secret X-Value "$VAL" --max-time 30 "http://127.0.0.1:$PORT_A/echo-x")"
check "T4 escaping: quote and backslash arrive intact" test "$body" = "$VAL"

# ---- T5: exit status ----
curl_secret api-key "irrelevant" --max-time 3 "http://127.0.0.1:1/echo" >/dev/null 2>&1
rc=$?
check "T5 exit status: curl's failure propagates (rc=$rc != 0)" test "$rc" -ne 0

# ---- T6: the real e2e script against a fake stack ----
FAKE_EMBED_KEY="FAKE-EMBED-KEY-0123456789"
FAKE_QDRANT_KEY="FAKE-QDRANT-KEY-0123456789"
mkdir -p "$T/tree/myia_qdrant/scripts/test" "$T/tree/myia_qdrant/scripts/lib"
cp "$E2E" "$T/tree/myia_qdrant/scripts/test/e2e_semantic_search.sh"
cp "$LIB" "$T/tree/myia_qdrant/scripts/lib/curl_secret_header.sh"
cat > "$T/tree/myia_qdrant/.env.production" <<EOF
EMBEDDING_API_BASE_URL=http://127.0.0.1:$PORT_B
EMBEDDING_API_KEY=$FAKE_EMBED_KEY
EMBEDDING_MODEL=fake-model
EMBEDDING_DIMENSIONS=2560
QDRANT_URL=http://127.0.0.1:$PORT_B
QDRANT__SERVICE__API_KEY=$FAKE_QDRANT_KEY
EOF
: > "$T/samples"; : > "$T/e2e_samples.txt"

sample_tick() {
  echo x >> "$T/samples"
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -w "$T/probe.ps1")" >> "$T/e2e_samples.txt" 2>/dev/null || true
}

( bash "$T/tree/myia_qdrant/scripts/test/e2e_semantic_search.sh" > "$T/e2e_out.txt" 2>&1; echo "$?" > "$T/e2e_rc" ) &
BG=$!
t0=$(date +%s)
while [[ ! -f "$T/e2e_rc" ]]; do
  sample_tick
  if (( $(date +%s) - t0 > 120 )); then
    echo "  (e2e did not finish within 120 s — stopping the sampler)"
    break
  fi
done
wait "$BG" 2>/dev/null
e2e_rc="$(cat "$T/e2e_rc" 2>/dev/null || echo missing)"

check "T6 e2e exit 0 (rc=$e2e_rc)" test "$e2e_rc" = "0"
check "T6 e2e output: embedding dims=2560" grep -qF "embedding dims=2560" "$T/e2e_out.txt"
check "T6 e2e output: collection status=green points=123 dim=2560" grep -qF "collection status=green points=123 dim=2560" "$T/e2e_out.txt"
check "T6 e2e output: got 5 results" grep -qF "got 5 results" "$T/e2e_out.txt"

n_curl="$(grep -c curl "$T/e2e_samples.txt" 2>/dev/null || true)"
check "T6 sampler saw curl command lines during the run (n=${n_curl:-0} >= 5)" test "${n_curl:-0}" -ge 5
for needle in "/models" "/embeddings" "/collections/roo_tasks_semantic_index" "/points/search"; do
  check "T6 sampled argv shows a request to $needle" grep -qF -- "$needle" "$T/e2e_samples.txt"
done
check "T6 sampled argv shows the collection-info call (collection path, no /points/search)" \
  bash -c 'grep -F -- "$1" "$2" | grep -vF -- "/points/search" | grep -qF curl' _ "/collections/roo_tasks_semantic_index" "$T/e2e_samples.txt"
refute "T6 the fake Qdrant key is on NO sampled curl command line" grep -qF -- "$FAKE_QDRANT_KEY" "$T/e2e_samples.txt"
refute "T6 the fake embedding key is on NO sampled curl command line" grep -qF -- "$FAKE_EMBED_KEY" "$T/e2e_samples.txt"
refute "T6 the fake Qdrant key is absent from the e2e output" grep -qF -- "$FAKE_QDRANT_KEY" "$T/e2e_out.txt"
refute "T6 the fake embedding key is absent from the e2e output" grep -qF -- "$FAKE_EMBED_KEY" "$T/e2e_out.txt"

if [[ "$failc" -gt 0 ]]; then
  echo "  ---- e2e output (tail) ----"
  tail -n 15 "$T/e2e_out.txt" 2>/dev/null | sed 's/^/  | /'
fi

# ---- T7: scan_collections_config.ps1 against the fake stack, from its default .env.production ----
# The fake server holds each request for two sample ticks, so the script's own process is sampled
# while its requests are in flight.
SCAN="$HERE/../utilities/scan_collections_config.ps1"
if [[ ! -f "$SCAN" ]]; then
  fail "T7 scan script not found: $SCAN"
else
  mkdir -p "$T/tree/myia_qdrant/scripts/utilities" "$T/tree/myia_qdrant/diagnostics"
  cp "$SCAN" "$T/tree/myia_qdrant/scripts/utilities/scan_collections_config.ps1"
  scan_shells=""
  command -v pwsh.exe >/dev/null 2>&1 && scan_shells="$scan_shells pwsh.exe"
  command -v powershell.exe >/dev/null 2>&1 && scan_shells="$scan_shells powershell.exe"
  sample_tick_all() {
    echo x >> "$T/samples"
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -w "$T/probe_all.ps1")" >> "$T/scan_samples.txt" 2>/dev/null || true
  }
  # shellcheck disable=SC2086  # word splitting is intended: one shell name per word
  for shell_exe in $scan_shells; do
    out="$T/scan_${shell_exe%.exe}.txt"
    : > "$T/samples"; : > "$T/scan_samples.txt"
    ( cd "$T/tree" && "$shell_exe" -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -w "$T/tree/myia_qdrant/scripts/utilities/scan_collections_config.ps1")" \
        -QdrantUrl "http://127.0.0.1:$PORT_B" > "$out" 2>&1
      echo "$?" > "$out.rc" ) &
    BG=$!
    t0=$(date +%s)
    while [[ ! -f "$out.rc" ]]; do
      sample_tick_all
      if (( $(date +%s) - t0 > 120 )); then break; fi
    done
    wait "$BG" 2>/dev/null
    scan_rc="$(cat "$out.rc" 2>/dev/null || echo missing)"
    failc_before=$failc
    psver="$("$shell_exe" -NoProfile -Command '$PSVersionTable.PSVersion.ToString()' 2>/dev/null | tr -d '\r')"
    label="T7 scan script ($shell_exe ${psver:-version?}, default -EnvFile, fake stack)"
    check "$label: exit 0 (rc=$scan_rc)" test "$scan_rc" = "0"
    check "$label: lists the two fake collections" grep -qF "2 collections trouv" "$out"
    check "$label: summary line" grep -qF "Total collections analys" "$out"
    check "$label: JSON export written under <cwd>/myia_qdrant/diagnostics/" \
      bash -c 'ls "$1"/myia_qdrant/diagnostics/collections_scan_*.json >/dev/null 2>&1 && grep -qF c_alpha "$1"/myia_qdrant/diagnostics/collections_scan_*.json && grep -qF c_beta "$1"/myia_qdrant/diagnostics/collections_scan_*.json' _ "$T/tree"
    n_seen="$(grep -c 'scan_collections_config' "$T/scan_samples.txt" 2>/dev/null || true)"
    check "$label: the probe saw the script's own process (n=${n_seen:-0} >= 1, not blind)" test "${n_seen:-0}" -ge 1
    refute "$label: the fake Qdrant key is on NO sampled process command line" grep -qF -- "$FAKE_QDRANT_KEY" "$T/scan_samples.txt"
    if (( failc > failc_before )); then
      tail -n 12 "$out" 2>/dev/null | sed 's/^/  | /'
    fi
  done
fi

# ---- T8: no live script passes a secret header to curl as an argument ----
nfiles="$(find "$HERE/.." -type f \( -name '*.sh' -o -name '*.ps1' -o -name '*.py' \) -not -path '*/archive/*' | wc -l | tr -d ' ')"
hits="$(grep -rnE --include='*.sh' --include='*.ps1' --include='*.py' --exclude-dir=archive \
  -e '(-H|--header) +"(Authorization: *Bearer|api-key:) *\$\{?[A-Za-z_]' "$HERE/.." 2>/dev/null || true)"
check "T8 no live script passes a secret header to curl as an argument (scanned $nfiles files)" test -z "$hits"
if [[ -n "$hits" ]]; then
  echo "$hits" | sed 's/^/       /'
fi

echo ""
echo "curl_secret selftest: $checks checks, $failc failure(s)"
if [[ "$failc" -eq 0 ]]; then exit 0; else exit 1; fi

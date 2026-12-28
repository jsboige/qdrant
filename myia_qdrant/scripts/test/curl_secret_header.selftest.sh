#!/usr/bin/env bash
# Self-test of curl_secret (myia_qdrant/scripts/lib/curl_secret_header.sh) and of the two scripts
# that use it. Fake keys only; a local HTTP server on 127.0.0.1; nothing outside a temp directory
# is written.
#
# What it proves:
#   T1  the helper really sends the header (the fake stack answers only to the right key and
#       echoes the value it received);
#   T2  the header VALUE is NOT on the command line of the curl process (Win32_Process.CommandLine,
#       the surface the fix removes);
#   T3  CONTROL: the former form — the header name and value passed to curl as an argument — IS
#       read there, so T2's "not seen" is a measurement and not a blind probe;
#   T4  a value holding a double quote and a backslash arrives intact;
#   T5  the helper returns curl's exit status, and refuses a line break without sending anything;
#   T6  the REAL e2e script, copied into a temp tree with a fake .env.production, passes end to end
#       against the fake stack (exit 0, expected lines, neither fake key in its output); sampled all
#       along the run, the curl command lines show every one of its five requests and neither fake
#       key appears in any sample;
#   T7  scan_collections_config.ps1 — run from its own default .env.production (fake) under every
#       PowerShell available (pwsh 7, Windows PowerShell 5.1) — lists the fake collections, writes
#       its JSON export, its key is on the command line of NO sampled process, and a wrong key
#       ends the scan with exit 1 and the HTTP status in the message;
#   T8  no live file under myia_qdrant/scripts/ (archive/ excepted) passes or writes out a secret
#       header as an argument any more (three patterns, see P_STRING, P_VARHDR and P_SUBST; comment
#       lines are ignored, a non-secret header with an interpolated value is not flagged);
#   T9  CONTROL of T6: a script written in the former form, run the same way, HAS its key on the
#       sampled command lines;
#   T10 CONTROL of T4: the same value through a helper WITHOUT the escaping does not arrive intact;
#   T11 CONTROL of T8: the patterns match a file written in the former forms;
#   T12 CONTROL of T8: legitimate lines (non-secret header, in-process hashtables, the lowercase -h
#       of other tools, a comment) are NOT flagged — the patterns do not cry wolf.
#
# Windows only: the probes read Win32_Process.CommandLine.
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
SCAN="$HERE/../utilities/scan_collections_config.ps1"
for f in "$LIB" "$E2E" "$SCAN"; do
  if [[ ! -f "$f" ]]; then
    echo "FAIL: not found: $f" >&2
    exit 1
  fi
done
# shellcheck source=/dev/null
. "$LIB"

FAKE_EMBED_KEY="FAKE-EMBED-KEY-0123456789"
FAKE_QDRANT_KEY="FAKE-QDRANT-KEY-0123456789"
FAKE_OLD_KEY="FAKE-OLDFORM-KEY-0123456789"
FAKE_WRONG_KEY="FAKE-WRONG-KEY-0123456789"

T="$(mktemp -d "${TMPDIR:-/tmp}/curl_secret_selftest.XXXXXX")" || { echo "FAIL: mktemp" >&2; exit 1; }
SERVER_A_PID=""; SERVER_B_PID=""; LAST_SNAP_PID=""

cleanup() {
  [[ -n "$LAST_SNAP_PID" ]] && kill "$LAST_SNAP_PID" 2>/dev/null
  [[ -n "$SERVER_A_PID" ]] && kill "$SERVER_A_PID" 2>/dev/null
  [[ -n "$SERVER_B_PID" ]] && kill "$SERVER_B_PID" 2>/dev/null
  local f
  for f in probe.ps1 probe_all.ps1 server.py port_a port_b samples release requests.log \
           snap_helper.txt snap_ctrl.txt lib_noescape.sh mut.txt mut.err \
           e2e_out.txt e2e_samples.txt e2e_rc server_a.log server_b.log \
           wrong.env scan_samples.txt scan_wrong_pwsh.txt scan_wrong_powershell.txt \
           scan_pwsh.txt scan_pwsh.txt.rc scan_powershell.txt scan_powershell.txt.rc \
           old_out.txt old_rc old_samples.txt \
           ctl/scripts/former.sh ctl/scripts/legit.sh ctl/scripts/legit.ps1 \
           old/myia_qdrant/.env.production \
           old/myia_qdrant/scripts/test/oldform.sh \
           tree/myia_qdrant/.env.production \
           tree/myia_qdrant/scripts/test/e2e_semantic_search.sh \
           tree/myia_qdrant/scripts/utilities/scan_collections_config.ps1 \
           tree/myia_qdrant/scripts/lib/curl_secret_header.sh; do
    rm -f -- "$T/$f"
  done
  rm -f -- "$T"/tree/myia_qdrant/diagnostics/collections_scan_*.json
  local d
  for d in tree/myia_qdrant/scripts/test tree/myia_qdrant/scripts/utilities tree/myia_qdrant/scripts/lib \
           tree/myia_qdrant/scripts tree/myia_qdrant/diagnostics tree/myia_qdrant tree \
           ctl/scripts ctl old/myia_qdrant/scripts/test old/myia_qdrant/scripts old/myia_qdrant old; do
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

# The fake stack answers only to the keys given on its command line (401 otherwise, at once).
# hold mode "release": every request waits until the file $T/release exists, then deletes it.
# hold mode "samples": every request waits until two sample ticks have been appended to $T/samples
# (so a snapshot is taken while the request is in flight).
cat > "$T/server.py" <<'PY'
import json, os, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

portfile, holdmode, samples, release = sys.argv[1:5]
EXPECT_EMBED, EXPECT_QDRANT = sys.argv[5], sys.argv[6]
REQLOG = os.path.join(os.path.dirname(portfile), "requests.log")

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
        deadline = time.time() + 40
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
    def _unauthorised(self, p):
        if p in ("/models", "/embeddings"):
            return self.headers.get("Authorization", "") != "Bearer " + EXPECT_EMBED
        if p == "/collections" or p.startswith("/collections/"):
            return self.headers.get("api-key", "") != EXPECT_QDRANT
        return False
    def send_response(self, code, message=None):
        self.status = code
        super().send_response(code, message)
    def _handle(self):
        self.status = 0
        try:
            self._route()
        finally:
            with open(REQLOG, "a") as f:
                f.write("%s %s %s\n" % (self.command, self.path.split("?")[0], self.status))
    def _route(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n:
            self.rfile.read(n)
        p = self.path.split("?")[0]
        if self._unauthorised(p):
            self._json({"status": {"error": "Invalid API key"}}, 401)
            return
        hold()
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

python "$T/server.py" "$T/port_a" release "$T/samples" "$T/release" "$FAKE_EMBED_KEY" "$FAKE_QDRANT_KEY" > "$T/server_a.log" 2>&1 &
SERVER_A_PID=$!
python "$T/server.py" "$T/port_b" samples "$T/samples" "$T/release" "$FAKE_EMBED_KEY" "$FAKE_QDRANT_KEY" > "$T/server_b.log" 2>&1 &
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

probe() {  # probe <probe.ps1|probe_all.ps1> <append-to>
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -w "$T/$1")" >> "$2" 2>/dev/null
}
sample_tick() {  # sample_tick <append-to> — the counter moves BEFORE the probe runs
  echo x >> "$T/samples"
  probe probe.ps1 "$1" || true
}
sample_tick_all() {
  echo x >> "$T/samples"
  probe probe_all.ps1 "$1" || true
}
n_requests() { wc -l < "$T/requests.log" 2>/dev/null | tr -d ' ' || echo 0; }

# Run a command while snapshoting the curl.exe command lines, until the snapshot holds <needle>
# (this request's command line); then release the request. Prints the command's output.
run_held() {
  local snap="$1" needle="$2"; shift 2
  : > "$snap"
  ( i=0
    while ! grep -qF -- "$needle" "$snap" && (( i < 10 )); do
      probe probe.ps1 "$snap"
      i=$((i + 1))
    done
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
URL_A="http://127.0.0.1:$PORT_A/echo"
body="$(run_held "$T/snap_helper.txt" "$URL_A" curl_secret api-key "$SECRET_HELPER" --max-time 60 "$URL_A")"
check "T1 helper: header received by the server (len ${#body}, expected ${#SECRET_HELPER})" test "$body" = "$SECRET_HELPER"
check "T2 helper: the probe saw THIS request's curl process (not blind)" grep -qF -- "$URL_A" "$T/snap_helper.txt"
refute "T2 helper: the header value is on NO sampled curl command line" grep -qF -- "$SECRET_HELPER" "$T/snap_helper.txt"

# ---- T3: CONTROL — the former form is visible in the same probe ----
SECRET_CTRL="fake-control-secret-9b7e3d"
hdr="api-key: $SECRET_CTRL"
body="$(run_held "$T/snap_ctrl.txt" "$URL_A" curl -s --max-time 60 -H "$hdr" "$URL_A")"
check "T3 control: header received by the server" test "$body" = "$SECRET_CTRL"
check "T3 control: the probe saw this request's curl process" grep -qF -- "$URL_A" "$T/snap_ctrl.txt"
check "T3 control: the former form IS read on the curl command line (the probe is not blind)" grep -qF -- "$SECRET_CTRL" "$T/snap_ctrl.txt"

# ---- T4: escaping of a quote and a backslash ----
VAL='quo"te\back'
URL_X="http://127.0.0.1:$PORT_A/echo-x"
: > "$T/release"
body="$(curl_secret X-Value "$VAL" --max-time 30 "$URL_X")"
check "T4 escaping: quote and backslash arrive intact" test "$body" = "$VAL"

# ---- T5: exit status, and refusal of a line break ----
curl_secret api-key "irrelevant" --max-time 3 "http://127.0.0.1:1/echo" >/dev/null 2>&1
rc=$?
check "T5 exit status: curl's failure propagates (rc=$rc != 0)" test "$rc" -ne 0
before="$(grep -c '^GET /echo ' "$T/requests.log" 2>/dev/null || true)"
curl_secret api-key $'two\nlines' --max-time 10 "$URL_A" >/dev/null 2>"$T/mut.err"
rc=$?
after="$(grep -c '^GET /echo ' "$T/requests.log" 2>/dev/null || true)"
check "T5 line break in the value: refused with status 125 (rc=$rc)" test "$rc" = "125"
check "T5 line break in the value: no request reached the server (GET /echo before=$before after=$after)" test "$after" = "$before"
grep -q 'line break' "$T/mut.err"
check "T5 line break in the value: the refusal says why (stderr)" test "$?" = "0"

# ---- T6: the real e2e script against the fake stack ----
mkdir -p "$T/tree/myia_qdrant/scripts/test" "$T/tree/myia_qdrant/scripts/lib" \
         "$T/tree/myia_qdrant/scripts/utilities" "$T/tree/myia_qdrant/diagnostics"
cp "$E2E" "$T/tree/myia_qdrant/scripts/test/e2e_semantic_search.sh"
cp "$LIB" "$T/tree/myia_qdrant/scripts/lib/curl_secret_header.sh"
cp "$SCAN" "$T/tree/myia_qdrant/scripts/utilities/scan_collections_config.ps1"
cat > "$T/tree/myia_qdrant/.env.production" <<EOF
EMBEDDING_API_BASE_URL=http://127.0.0.1:$PORT_B
EMBEDDING_API_KEY=$FAKE_EMBED_KEY
EMBEDDING_MODEL=fake-model
EMBEDDING_DIMENSIONS=2560
QDRANT_URL=http://127.0.0.1:$PORT_B
QDRANT__SERVICE__API_KEY=$FAKE_QDRANT_KEY
EOF
: > "$T/samples"; : > "$T/e2e_samples.txt"
n0="$(n_requests)"

( bash "$T/tree/myia_qdrant/scripts/test/e2e_semantic_search.sh" > "$T/e2e_out.txt" 2>&1; echo "$?" > "$T/e2e_rc" ) &
BG=$!
t0=$(date +%s)
while [[ ! -f "$T/e2e_rc" ]]; do
  sample_tick "$T/e2e_samples.txt"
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
# The fake stack only answers 200 to the right keys: five requests, five 200, nothing else.
check "T6 the fake stack saw exactly five requests from the e2e, all answered 200" \
  bash -c 'tail -n +$1 "$2" | grep -c " 200$" | grep -qx 5 && [ "$(tail -n +$1 "$2" | wc -l)" -eq 5 ]' _ "$((n0 + 1))" "$T/requests.log"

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
if (( failc > 0 )); then
  echo "  ---- e2e output (tail) ----"
  tail -n 15 "$T/e2e_out.txt" 2>/dev/null | sed 's/^/  | /'
fi

# ---- T7: scan_collections_config.ps1 against the fake stack, from its default .env.production ----
# The fake server holds each authorised request for two sample ticks, so the script's own process
# is sampled while its requests are in flight.
scan_shells=""
command -v pwsh.exe >/dev/null 2>&1 && scan_shells="$scan_shells pwsh.exe"
command -v powershell.exe >/dev/null 2>&1 && scan_shells="$scan_shells powershell.exe"
SCAN_WIN="$(cygpath -w "$T/tree/myia_qdrant/scripts/utilities/scan_collections_config.ps1")"
URL_B="http://127.0.0.1:$PORT_B"
# shellcheck disable=SC2086  # word splitting is intended: one shell name per word
for shell_exe in $scan_shells; do
  short="${shell_exe%.exe}"
  out="$T/scan_$short.txt"
  : > "$T/samples"; : > "$T/scan_samples.txt"
  ( cd "$T/tree" && "$shell_exe" -NoProfile -ExecutionPolicy Bypass -File "$SCAN_WIN" -QdrantUrl "$URL_B" > "$out" 2>&1
    echo "$?" > "$out.rc" ) &
  BG=$!
  t0=$(date +%s)
  while [[ ! -f "$out.rc" ]]; do
    sample_tick_all "$T/scan_samples.txt"
    if (( $(date +%s) - t0 > 120 )); then break; fi
  done
  wait "$BG" 2>/dev/null
  scan_rc="$(cat "$out.rc" 2>/dev/null || echo missing)"
  psver="$("$shell_exe" -NoProfile -Command '$PSVersionTable.PSVersion.ToString()' 2>/dev/null | tr -d '\r')"
  label="T7 scan script ($shell_exe ${psver:-version?}, default -EnvFile, fake stack)"
  failc_before=$failc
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

  # Same script, a key the fake stack refuses: the scan must stop with exit 1 and say why.
  printf 'QDRANT__SERVICE__API_KEY=%s\n' "$FAKE_WRONG_KEY" > "$T/wrong.env"
  out="$T/scan_wrong_$short.txt"
  ( cd "$T/tree" && "$shell_exe" -NoProfile -ExecutionPolicy Bypass -File "$SCAN_WIN" -QdrantUrl "$URL_B" \
      -EnvFile "$(cygpath -w "$T/wrong.env")" > "$out" 2>&1 )
  scan_rc=$?
  label="T7 scan script ($shell_exe, wrong key)"
  check "$label: exit 1 (rc=$scan_rc)" test "$scan_rc" = "1"
  check "$label: the message carries the HTTP status (401)" grep -qF "401" "$out"
  refute "$label: the refused key is not echoed" grep -qF -- "$FAKE_WRONG_KEY" "$out"
done

# ---- T8: no live file passes or writes out a secret header as an argument ----------------
# Two patterns over every text file (binary files skipped), comment lines ignored:
#   P_STRING — a "<secret-looking header name>: …$variable" string, wherever it stands: the direct
#              form in any quoting style, the `hdr="api-key: $KEY"` indirection, a key echoed out;
#   P_VARHDR — a curl option -H / --header whose WHOLE value is a variable (`-H "$hdr"`,
#              `--header=$AUTH`, `-H $AUTH`). Case-sensitive on the option, so `grep -h`, `tar -h`
#              are not options of that kind. A non-secret header with an interpolated value
#              (`-H "X-Request-Id: $REQ_ID"`) is not flagged (T12);
#   P_SUBST — an option -H / --header whose value is a command substitution or a backtick
#              (`-H "$(printf 'api-key: %s' "$KEY")"`): the result lands on curl's command line;
#   P_PLACEHOLDER — an option -H / --header whose value carries a PLACEHOLDER that names a
#              secret (`-H "api-key: <YOUR_API_KEY>"`): the shape a guide actually writes, and
#              the one a reader completes by typing the real key. The option is anchored (the
#              value must belong to -H / --header), so an environment assignment that merely
#              shows a placeholder (`QDRANT__SERVICE__API_KEY="<YOUR_PRODUCTION_API_KEY>"`)
#              is not flagged (T12).
printf -v QC '["\x27"]'      # the class ["']
printf -v NQC '[^\x27"]'     # the class [^'"]
P_STRING="(api[-_]?key|authorization|cookie|access[-_]?token|auth[-_]?token|secret[-_]?key|client[-_]?secret|x-[a-z0-9-]*(key|token|auth|secret))${QC}?[[:space:]]*:${NQC}*\\$\\{?[A-Za-z_]"
P_VARHDR="(^|[[:space:]])(-H|--header)( +|=)${QC}?\\$\\{?[A-Za-z_]"
printf -v P_SUBST "(^|[[:space:]])(-H|--header)( +|=)${QC}?(\\$\\(|\x60)"
# the secret word, spelled out: the option stays case-sensitive, the word may be in any case
SECW='([Kk][Ee][Yy]|[Tt][Oo][Kk][Ee][Nn]|[Ss][Ee][Cc][Rr][Ee][Tt]|[Aa][Uu][Tt][Hh]|[Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd])'
printf -v P_PLACEHOLDER "(^|[[:space:]])(-H|--header)( +|=)${QC}?[^'\"]{0,120}<[^>\"']{0,80}${SECW}[^>\"']{0,80}>"
COMMENT_LINE=":[0-9]+:[[:space:]]*(#|//)"   # "<path>:<line>:<content>" whose content is a comment
# The scan covers the WHOLE MyIA tree, not only the scripts: a former form left in a live guide is
# as harmful as one in a script — the guide is what people copy. Dated records are excepted
# (historical, not to be run): archive/, diagnostics/ (the 2025 reports), docs/diagnostics/,
# reports/ (the benches), backups/ (logs), logs/ (the runtime logs). The live read-only analysers
# under scripts/diagnostics/ ARE scanned, as a second root: --exclude-dir takes them out with the
# dated ones (it filters the command-line root too, when the root is itself named diagnostics —
# hence the '/.' on the second root: its basename is then '.', so the 28 direct analysers are
# traversed while a nested diagnostics/ inside them is not). The count and the traversal must
# agree, file for file, in every checkout.
# The SECRET CARRIERS are excepted too (.env*, .gdrive_*.json): the scan prints the lines it
# matches, so a match inside a credential file would print a secret. Those files are gitignored
# and never committed — the net has nothing to teach there (control T13).
SCAN_ROOT="$(cd "$HERE/../.." && pwd)"   # canonical path
SCAN_ROOT2="$SCAN_ROOT/scripts/diagnostics"
EXCL=(--exclude-dir=archive --exclude-dir=reports --exclude-dir=backups --exclude-dir=diagnostics
      --exclude-dir=logs --exclude-dir=__pycache__ --exclude='.env*' --exclude='.gdrive_*'
      --exclude='curl_secret_header.selftest.sh')
EXCL_LIVE=(--exclude-dir=archive --exclude-dir=reports --exclude-dir=backups --exclude-dir=logs
      --exclude-dir=__pycache__ --exclude-dir=diagnostics
      --exclude='.env*' --exclude='.gdrive_*'
      --exclude='curl_secret_header.selftest.sh')
secret_argv_hits() {  # secret_argv_hits <root> <exclusion-array-name>: prints the offending
  local root="$1" excl_name="$2"   # "<path>:<line>:<content>" lines under the root given
  local -n ex="$excl_name"
  {
    grep -rniEI "${ex[@]}" -e "$P_STRING" "$root" 2>/dev/null
    grep -rnEI "${ex[@]}" -e "$P_VARHDR" "$root" 2>/dev/null
    grep -rnEI "${ex[@]}" -e "$P_SUBST" "$root" 2>/dev/null
    grep -rnEI "${ex[@]}" -e "$P_PLACEHOLDER" "$root" 2>/dev/null
  } | grep -vE "$COMMENT_LINE"
}
nfiles="$( { find "$SCAN_ROOT" -type f -not -path '*/archive/*' -not -path '*/reports/*' \
    -not -path '*/backups/*' -not -path '*/diagnostics/*' -not -path '*/logs/*' \
    -not -path '*/__pycache__/*' \
    -not -name '.env*' -not -name '.gdrive_*' \
    -not -name 'curl_secret_header.selftest.sh'
  find "$SCAN_ROOT2" -type f -not -path "$SCAN_ROOT2/diagnostics/*" -not -path '*/__pycache__/*' \
    -not -name '.env*' -not -name '.gdrive_*' \
    -not -name 'curl_secret_header.selftest.sh'; } | wc -l | tr -d ' ')"
hits="$( { secret_argv_hits "$SCAN_ROOT" EXCL; secret_argv_hits "$SCAN_ROOT2/." EXCL_LIVE; } | sort -u)"
check "T8 no live file passes or writes out a secret header as an argument (scanned $nfiles files under myia_qdrant/, dated records and secret carriers excepted)" test -z "$hits"
if [[ -n "$hits" ]]; then
  echo "$hits" | cut -c1-200 | sed 's/^/       /'
fi

# ---- T9: CONTROL of T6 — a script in the former form, run the same way ----
mkdir -p "$T/old/myia_qdrant/scripts/test"
printf 'QDRANT__SERVICE__API_KEY=%s\n' "$FAKE_OLD_KEY" > "$T/old/myia_qdrant/.env.production"
cat > "$T/old/myia_qdrant/scripts/test/oldform.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
source "\$(dirname "\$0")/../../.env.production"
hdr="api-key: \$QDRANT__SERVICE__API_KEY"
curl -s --max-time 20 -H "\$hdr" "$URL_B/echo"
EOF
: > "$T/samples"; : > "$T/old_samples.txt"
( bash "$T/old/myia_qdrant/scripts/test/oldform.sh" > "$T/old_out.txt" 2>&1; echo "$?" > "$T/old_rc" ) &
BG=$!
t0=$(date +%s)
while [[ ! -f "$T/old_rc" ]]; do
  sample_tick "$T/old_samples.txt"
  if (( $(date +%s) - t0 > 60 )); then break; fi
done
wait "$BG" 2>/dev/null
old_rc="$(cat "$T/old_rc" 2>/dev/null || echo missing)"
check "T9 control: the former-form script ran (rc=$old_rc, key echoed)" test "$(cat "$T/old_out.txt" 2>/dev/null)" = "$FAKE_OLD_KEY"
check "T9 control: the probe saw its curl process" grep -qF -- "$URL_B/echo" "$T/old_samples.txt"
check "T9 control: the former-form script's key IS on the sampled curl command lines" grep -qF -- "$FAKE_OLD_KEY" "$T/old_samples.txt"

# ---- T10: CONTROL of T4 — the same value through a helper WITHOUT the escaping ----
grep -v 'value=\${value' "$LIB" | sed 's/^curl_secret() {/curl_secret_noescape() {/' > "$T/lib_noescape.sh"
( . "$T/lib_noescape.sh"; : > "$T/release"; curl_secret_noescape X-Value "$VAL" --max-time 30 "$URL_X" ) > "$T/mut.txt" 2>/dev/null
check "T10 control: without the escaping the value does NOT arrive intact" test "$(cat "$T/mut.txt")" != "$VAL"

# ---- T11: CONTROL of T8 — the patterns match the former forms ----------------
mkdir -p "$T/ctl/scripts"
cat > "$T/ctl/scripts/former.sh" <<'EOF'
#!/usr/bin/env bash
# the forms the structural check must catch
curl -s -H "api-key: $KEY" "$URL"
curl -s --header 'Authorization: Bearer $TOKEN' "$URL" | head -c 100
hdr="api-key: $KEY"
curl -s -H "$hdr" "$URL"
curl -s -H "Authorization: $TOKEN" "$URL"
curl -s -H "X-Key: ${KEY}" "$URL"
curl -s --header="$AUTH" "$URL"
curl -s -H $AUTH "$URL"
curl -s -H "$(printf 'api-key: %s' "$KEY")" "$URL"
curl -s --header="$(build_auth "$TOKEN")" "$URL"
curl -s -H `printf 'api-key: %s' "$KEY"` "$URL"
curl -s -H "api-key: <YOUR_API_KEY>" "$URL"
curl -s --header "Authorization: Bearer <YOUR_TOKEN>" "$URL"
EOF
n_ctl="$(secret_argv_hits "$T/ctl" EXCL | grep -c .)"
check "T11 control: the patterns match a file written in the former forms (n=$n_ctl of 13 lines)" test "$n_ctl" -ge "13"

# ---- T12: CONTROL of T8 — legitimate lines are NOT flagged --------------------
cat > "$T/ctl/scripts/legit.sh" <<'EOF'
#!/usr/bin/env bash
# the former form was: curl -H "api-key: $KEY"  (a comment: ignored)
curl -s -H "Content-Type: application/json" "$URL"
curl -s -H "X-Request-Id: $REQ_ID" "$URL"
grep -h "$pattern" file
tar -h "$x" archive.tar
stamp="$(date -u +%s)"
curl -s -H "X-Trace: $(date -u +%s)" "$URL"
curl -s -H "X-Trace: <id>" "$URL"
QDRANT__SERVICE__API_KEY="<YOUR_PRODUCTION_API_KEY>"
EOF
cat > "$T/ctl/scripts/legit.ps1" <<'EOF'
$headers = @{ 'api-key' = $apiKey }
$h2 = @{ Authorization = "Bearer $token" }
$r = Invoke-RestMethod -Uri $u -Headers @{ 'api-key' = $apiKey } -TimeoutSec 30
EOF
legit_hits="$(secret_argv_hits "$T/ctl/scripts" EXCL | grep -v 'former.sh')"
check "T12 control: legitimate lines are not flagged (non-secret header, in-process hashtables, lowercase -h of other tools, comments, placeholder in a non-secret header, placeholder in an environment assignment)" test -z "$legit_hits"
if [[ -n "$legit_hits" ]]; then
  echo "$legit_hits" | cut -c1-200 | sed 's/^/       /'
fi

# ---- T13: CONTROL of T8 — a secret carrier is NOT scanned, and the net still works ---
# The scan prints the lines it matches: a match inside a live credential file would print a
# secret. The carriers (.env*, .gdrive_*.json) are gitignored and never committed, so the net
# excludes them — and the exclusion must not weaken it: the SAME line in an ordinary file is
# still caught (that is T11).
printf 'QDRANT__SERVICE__API_KEY=placeholder\napi-key: $KEY\n' > "$T/ctl/.env.production"
printf '{"private_key": "-----BEGIN PRIVATE KEY-----"}\n' > "$T/ctl/.gdrive_sa.json"
carrier_hits="$(secret_argv_hits "$T/ctl" EXCL | grep -c 'env.production\|gdrive_sa.json')"
check "T13 control: a secret carrier (.env.production, .gdrive_sa.json) is NOT scanned by the net" test "$carrier_hits" = "0"
same_line_caught="$(secret_argv_hits "$T/ctl/scripts" EXCL | grep -c 'former.sh')"
check "T13 control: the same former form in an ordinary file IS still caught" test "$same_line_caught" -ge "13"

echo ""
echo "curl_secret selftest: $checks checks, $failc failure(s)"
if [[ "$failc" -eq 0 ]]; then exit 0; else exit 1; fi

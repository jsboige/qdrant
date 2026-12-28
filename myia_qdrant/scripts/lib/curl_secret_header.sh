#!/usr/bin/env bash
# curl_secret: call curl with a secret header that never appears on a command line.
#
# Why (2026-12-28). On a Windows seat every process can read the command line of every
# other process without elevation (Win32_Process.CommandLine). A call such as
#   curl -H "api-key: <the key>" ...
# therefore hands the key to whatever runs during the request. The e2e semantic search
# test did this five times per run, at each sweep.
#
# How. curl reads the header from a configuration passed on STDIN (`--config -`), so it
# travels through a pipe and is in no argv. The other arguments are passed unchanged.
# STDIN is taken by the configuration: give a request body with -d "$body" or -d @file,
# never with -d @-.
#
# Usage (source this file first: it defines a function and runs nothing):
#   . "$(dirname "$0")/../lib/curl_secret_header.sh"
#   curl_secret api-key "$KEY" "$URL"
#   curl_secret Authorization "Bearer $TOKEN" -X POST "$URL" -d "$body"
#
# `curl_secret` adds `-s` (silent) like the calls it replaces, and returns curl's exit status.
# It refuses (message on stderr, status 125 — not a curl status) a header name or value that
# holds a line break: the break would end the configuration line.
# Self-test: myia_qdrant/scripts/test/curl_secret_header.selftest.sh

curl_secret() {
  local name="$1" value="$2"
  shift 2
  if [[ "$name" == *$'\n'* || "$name" == *$'\r'* || "$value" == *$'\n'* || "$value" == *$'\r'* ]]; then
    echo "curl_secret: a header name or value holds a line break — refused, no request sent" >&2
    return 125
  fi
  # In a curl configuration, inside double quotes, only backslash and double quote are escaped.
  name=${name//\\/\\\\}
  name=${name//\"/\\\"}
  value=${value//\\/\\\\}
  value=${value//\"/\\\"}
  printf 'header = "%s: %s"\n' "$name" "$value" | curl -s --config - "$@"
}

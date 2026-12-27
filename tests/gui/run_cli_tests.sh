#!/bin/sh
# Exercise the debug CLI without touching a user session or starting transfers.
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d "${TMPDIR:-/tmp}/cps-torrent-cli.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
nim c --parallelBuild:2 --hints:off -d:cliLogPath:"$work/cli.log" --nimcache:"${CPS_CI_NIMCACHE:-$work}/cache" -o:"$work/cli_debug" examples/gui/torrent/cli_debug.nim

cd "$work"
export HOME="$work/home"
export CPS_TORRENT_CLI_LOG="$work/isolated.log"
session="$HOME/Library/Application Support/CpsTorrent/session.json"
mkdir -p "$(dirname "$session")"
cat > "$session" <<'JSON'
{"settings":{"downloadDir":"do-not-create","portMappingEnabled":false,"dhtEnabled":false,
"lsdEnabled":false,"utpEnabled":false},"torrents":[{"path":"missing.torrent"},
{"magnetUri":"magnet:?xt=urn:btih:bad&dn=hidden-marker"}]}
JSON
cp "$session" session.before
printf '%s' 'd4:infod6:lengthi4e4:name4:demo12:piece lengthi4e6:pieces20:xxxxxxxxxxxxxxxxxxxxee' > demo.torrent
printf '%s' 'malformed' > bad.torrent

./cli_debug > result
grep -F '[OFFLINE] PASS' result
./cli_debug --offline > result
grep -F '[OFFLINE] PASS' result
./cli_debug --offline demo.torrent > result
grep -F '[OFFLINE] demo  4 B  files=1  pieces=1  hash=' result
if grep -F '[SESSION]' result; then exit 1; fi
hash=0123456789abcdef0123456789abcdef01234567
magnet="magnet:?xt=urn%3Abtih%3A$hash&dn=hidden-marker&tr=http%3A%2F%2F127.0.0.1%2Fannounce&so=0%2C2"
./cli_debug --offline "$magnet" > result
grep -F "[OFFLINE] Magnet  hash=$hash  trackers=1  selected=2" result
if grep -E 'SESSION|hidden-marker|magnet:\?' result; then exit 1; fi
bad='magnet:?xt=urn:btih:bad&dn=hidden-marker'
if ./cli_debug --offline "$bad" > result 2>&1; then exit 1; fi
if ./cli_debug --offline bad.torrent > result 2>&1; then exit 1; fi
if ./cli_debug --offline missing.torrent > result 2>&1; then exit 1; fi
if ./cli_debug --offline --session > result 2>&1; then exit 1; fi
if ./cli_debug --check-router --session > result 2>&1; then exit 1; fi
./cli_debug --help | grep -q -- '--check-router'
if ./cli_debug demo.torrent --offline > result 2>&1; then exit 1; fi
test ! -e cli.log

# A configured local list is mandatory in both live modes. Use malformed
# torrent inputs throughout so a regression cannot start a real transfer.
printf '%s\n' 'invalid-address' > malformed.txt
for list in missing.txt malformed.txt; do
  printf '{"settings":{"network":{"blocklistPath":"%s"}},"torrents":[{"path":"bad.torrent"}]}\n' "$list" > "$session"
  if ./cli_debug --session > result 2>&1; then exit 1; fi
  grep -F '[NETWORK]' result
  if grep -F 'Starting ' result; then exit 1; fi
  cp session.before "$session"
  if ./cli_debug bad.torrent --blocklist "$list" > result 2>&1; then exit 1; fi
  grep -F '[NETWORK]' result
  if grep -F 'Starting ' result; then exit 1; fi
done
if ./cli_debug --session --ban 192.0.2.1 > result 2>&1; then exit 1; fi
grep -F 'Transfer options require a single source' result
if ./cli_debug bad.torrent --disk-cache-mib 513 > result 2>&1; then exit 1; fi
grep -F 'diskCacheMiB' result
if ./cli_debug bad.torrent --disk-pending-mib 0 > result 2>&1; then exit 1; fi
grep -F 'diskPendingMiB' result
test ! -e isolated.log

# Both invalid live inputs must terminate with failure before any networking.
for arg in "$bad" --session; do
  if ./cli_debug "$arg" > result 2>&1; then exit 1; fi
  grep -F '[UI] ERROR' result
  grep -F '[CMD] Shutdown' result
  grep -F "Log: $work/isolated.log" result
  test -f isolated.log
  if grep -E 'NETWORK|hidden-marker|magnet:\?' result isolated.log; then exit 1; fi
done
test ! -e cli.log
cmp "$session" session.before
test ! -e do-not-create
test ! -e demo
echo "PASS: CLI file and magnet inspection, failed startup and session isolation"

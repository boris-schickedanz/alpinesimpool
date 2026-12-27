#!/usr/bin/env bash
# Mock daemon plus one MCP stdio round trip. No Xcode, no simulators, no simslim.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

if [[ -x /opt/swift/usr/bin/swift ]]; then
  export PATH="/opt/swift/usr/bin:$PATH"
fi

# Always build: a leftover binary would test old code.
build=(swift build --package-path "$root" --product alpinesimpool)
if [[ -n "${SCRATCH_PATH:-}" ]]; then build+=(--scratch-path "$SCRATCH_PATH"); fi
"${build[@]}" >&2
bin="$("${build[@]}" --show-bin-path)/alpinesimpool"

# Captured first: grep -q stops reading at a match, and the CLI would then die of
# SIGPIPE, which pipefail reports as a failure.
[[ -n "$("$bin" version)" ]]
profiles=$("$bin" slim profiles --mock --config "$root/pool.example.json")
grep -q '2646' <<<"$profiles"
grep -q 'widgets' <<<"$profiles"
checkout=$("$bin" pool checkout --mock --config "$root/pool.example.json" --owner smoke --slot phone-17)
grep -q '"udid"' <<<"$checkout"

"$bin" guide | cmp - "$root/docs/agent-instructions.md"

# What could hit the wrong simulators must fail, and say so. HOME and the state
# are empty folders, so a mistake here finds no real pool.
empty=$(mktemp -d)
refuses() {
  local want=$1 out
  shift
  if out=$(cd "$empty" && env -u ALPINESIMPOOL_URL HOME="$empty" ALPINESIMPOOL_STATE_DIR="$empty/state" "$bin" "$@" 2>&1); then
    echo "not refused: $*" >&2
    exit 1
  fi
  grep -qF -- "$want" <<<"$out" || { echo "unexpected answer to $*: $out" >&2; exit 1; }
}
refuses "--slot needs a value" pool shutdown --mock --slot
refuses "--slot needs a value" pool shutdown --mock --slot ""
refuses "--lease needs a value" pool reset --mock --session a --lease --udid b
refuses "pool down does not take --slot" pool down --mock --slot phone-17
refuses "stop does not take --mock" stop --mock
refuses "start does not take --mock" start --mock
refuses "needs a value" pool status --pool
refuses "not both" pool status --pool a --daemon http://127.0.0.1:1
refuses "give the new pool a name" start --new
refuses "stop does not take --pool" stop --pool a
refuses "takes its pools" serve --all --mock
refuses "ui needs a terminal" ui --mock </dev/null
refuses "ui does not take --slot" ui --slot a
refuses "connect does not take --mock" connect claude --mock
printf '{"tools":{"xcrun":"./evil"},"slots":[{"id":"a","slug":"a","deviceType":"iPhone 17","deviceName":"a","runtime":"iOS","runtimeName":"iOS","count":1,"profile":{"name":"a","mode":"on"}}]}' >"$empty/pool.json"
printf '#!/bin/sh\ntouch "%s/ran"\n' "$empty" >"$empty/evil"
chmod +x "$empty/evil"
refuses "wants to run ./evil" pool status
[[ ! -e "$empty/ran" ]]
rm -rf "$empty"

log=$(mktemp)
pid=""
cleanup() {
  status=$?
  if [[ "$status" -ne 0 ]]; then
    echo "--- serve log ---" >&2
    cat "$log" >&2 || true
    echo "--- mcp ---" >&2
    cat "$log.mcp" >&2 || true
  fi
  if [[ -n "$pid" ]]; then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  fi
  rm -f "$log" "$log.mcp"
  exit "$status"
}
trap cleanup EXIT

"$bin" serve --mock --config "$root/pool.example.json" --listen 127.0.0.1:0 --no-warm >"$log" 2>&1 &
pid=$!

url=""
for _ in $(seq 1 100); do
  if grep -q 'listening on http://' "$log"; then
    url=$(sed -n 's/.*listening on \(http:\/\/[^ ]*\).*/\1/p' "$log" | head -1)
    break
  fi
  if ! kill -0 "$pid" 2>/dev/null; then
    echo "serve exited early" >&2
    cat "$log" >&2
    exit 1
  fi
  sleep 0.05
done

if [[ -z "$url" ]]; then
  echo "daemon did not print a listen address" >&2
  cat "$log" >&2
  exit 1
fi

health=$(curl -sf "$url/api/health")
grep -q '"ok":true' <<<"$health"
checkout=$(curl -sf -X POST "$url/api/pool/checkout" \
  -H 'Content-Type: application/json' \
  -H 'X-AlpineSimPool-Source: CLI' \
  -d '{"owner":"smoke","slot":"phone-17"}')
grep -q '"udid"' <<<"$checkout"

python3 "$root/scripts/mcp_roundtrip.py" "$bin" "$url" >"$log.mcp"
grep -q 'pool_checkout' "$log.mcp"
grep -q 'sim_install_widget' "$log.mcp"
grep -q 'iPhone 17' "$log.mcp"

activity=$(curl -sf "$url/api/activity")
grep -q '"source":"CLI"' <<<"$activity"
grep -q '"source":"MCP"' <<<"$activity"

echo "smoke ok $url"

#!/usr/bin/env bash
# macOS functional harness (ADR-0006).
#
# Runs the shared tests/oracle/slop-oracle.sh on a real Darwin host, where
# Seatbelt actually enforces. nixpkgs has no Darwin VM-test framework, so the
# mac runner itself is the host (no nested VM).
#
# Darwin has no sandbox-without-jail path (the per-jail wrapper merges
# Sandbox+Jail into one sandbox-exec profile), so the oracle's network checks
# run INSIDE the jail. curl is not in the default basePkgs, so we drive a
# probe-enabled jailed shell — the default jail-shell rebuilt with curl + the
# oracle on the jail PATH, exposed as functionalTests.<darwin>.probe-jail-shell.
# jail-shell forwards "$@" to the wrapper, so `jail-shell -q [-a host] -- -c
# '<script>'` runs the oracle in the real sandbox; `jail-shell --log` reaches
# the proxy/unified-log violation surface.
#
# Usage: bash ci/macos-functional.sh
#
# FIRST-RUN RISK POINTS (cannot be exercised without a real mac):
#   1. The HTTP stub listens on the runner's LAN IP, NOT 127.0.0.1, so the
#      proxy checks (net-deny / net-allow / wl-add-persists) see a host name
#      that is not on the proxy's built-in loopback list. The workflow turns
#      the macOS Application Firewall off so the host can serve on it.
#   2. The NON-proxy checks (net-deny-raw, net-deny-dns) cannot use that stub.
#      Seatbelt's `localhost` matches the Mac's OWN addresses too, not just
#      127.0.0.1 — measured on macos-15 and macos-26: under the
#      `localhost:*` allow rule, raw TCP and UDP to the runner's LAN IP got
#      through while 8.8.8.8 stayed blocked. That traffic never leaves the
#      machine, so it is not egress, but it means the LAN IP is no stand-in
#      for "somewhere else". These two checks aim at a real public resolver
#      (EGRESS_HOST) instead, after an UNCONFINED control proves the runner
#      can reach it — so "no answer" inside the jail means Seatbelt blocked
#      it, not that the runner is offline.
#   3. net-deny-dns needs `timeout`+`dd`+`wc` on the jail PATH (net-deny-raw
#      needs `timeout`). The oracle counts a denied send OR a missing answer
#      as failed-closed, so it is robust to whether Seatbelt blocks at send
#      or silently drops the datagram.
#   4. Live OAuth creds-persist is NOT covered here (needs an interactive login
#      + real network to Anthropic); the eval check darwin-creds-persist-in-
#      cfgdir guards that wiring. The "no live effect on a RUNNING session"
#      half of the --wl-add quirk is also deferred (needs a backgrounded
#      session); we cover the persistence-applies-next-launch half.
#   5. The agent-boot smoke checks assume each launch reaches the agent's config
#      bootstrap (opencode: InstanceStore.boot -> Config.loadInstanceState;
#      claude `-p`; pi `-p`). That runs before any model call, so no key/network
#      is needed. Each is a NEGATIVE assertion (fails only on a write-denial
#      signature), so an auth/network error can't false-FAIL — but an invocation
#      that short-circuits BEFORE config bootstrap would false-PASS. opencode has
#      a positive cross-check (the ".gitignore present" line). claude `-p` is a
#      well-known headless mode; pi `-p` is a BEST-EFFORT guess — confirm on the
#      first green run on a real mac that pi reaches its bootstrap (and swap the
#      args if pi's non-interactive entrypoint differs). opencode is the only
#      current bug-fix here; claude and pi are regression guards (their config
#      dirs are already writable).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

command -v python3 >/dev/null 2>&1 || { echo "::error::python3 required for the stub" >&2; exit 1; }

SYSTEM=$(nix eval --raw --impure --expr 'builtins.currentSystem')
echo "== building probe jail-shell ($SYSTEM) =="
nix build ".#functionalTests.${SYSTEM}.probe-jail-shell" -o "$REPO_ROOT/result-macos-probe"
JS="$REPO_ROOT/result-macos-probe/bin/jail-shell"

echo "== building probe agent launchers ($SYSTEM) =="
nix build ".#functionalTests.${SYSTEM}.probe-opencode-boot" -o "$REPO_ROOT/result-macos-opencode"
nix build ".#functionalTests.${SYSTEM}.probe-claude-boot" -o "$REPO_ROOT/result-macos-claude"
nix build ".#functionalTests.${SYSTEM}.probe-pi-boot" -o "$REPO_ROOT/result-macos-pi"
OC="$REPO_ROOT/result-macos-opencode/bin/opencode"
CC="$REPO_ROOT/result-macos-claude/bin/claude"
PI="$REPO_ROOT/result-macos-pi/bin/pi"

# Host-side oracle, for the UNCONFINED violation-logged check.
ORACLE_HOST="$REPO_ROOT/tests/oracle/slop-oracle.sh"
chmod +x "$ORACLE_HOST"

# Hermetic stub on the runner's LAN IP (see risk point 1). Serves a known
# token body. Use the interface that carries the default route (en0 on most
# runners); without one there is no off-loopback address to test against.
default_interface=$(route -n get default 2>/dev/null | awk '/interface:/ {print $2}')
STUB_IP=$(ipconfig getifaddr "${default_interface:-en0}" 2>/dev/null || true)
if [ -z "$STUB_IP" ]; then
  echo "::error::no LAN IP on '${default_interface:-en0}' for the off-loopback stub — CI infra problem, not a boundary result" >&2
  ifconfig -a 2>/dev/null | grep -E '^[a-z]|inet ' || true
  exit 1
fi
echo "== stub host: $STUB_IP (interface ${default_interface:-en0}) =="
STUB_PORT=$(( (RANDOM % 2000) + 18000 ))
STUB_URL="http://${STUB_IP}:${STUB_PORT}/"
STUBDIR=$(mktemp -d)
echo SLOP_STUB_OK > "$STUBDIR/index.html"
python3 -m http.server "$STUB_PORT" --bind "$STUB_IP" --directory "$STUBDIR" \
  >"$STUBDIR/stub.log" 2>&1 &
STUB_PID=$!

trap 'kill "$STUB_PID" 2>/dev/null || true' EXIT INT TERM

# Readiness gate: the stub must accept connections from the HOST
# (unconfined) before any check runs. On the aarch64 macos-26 runner it never
# came up — net-allow then fails and is misread as a boundary break, when the
# truth is "no stub". Fail fast with the cause (stub log, python, listeners,
# firewall state) instead of a misleading boundary verdict.
stub_up=0
attempt=0
while [ "$attempt" -lt 20 ]; do
  if curl -sf --max-time 2 "$STUB_URL" >/dev/null 2>&1; then stub_up=1; break; fi
  sleep 0.5
  attempt=$((attempt + 1))
done
if [ "$stub_up" -ne 1 ]; then
  echo "::error::stub $STUB_URL never came up — CI infra problem, not a boundary result" >&2
  echo "## stub.log";    cat "$STUBDIR/stub.log" 2>/dev/null || true
  echo "## python3";     command -v python3 || true; python3 --version 2>&1 || true
  echo "## listeners";   { lsof -nP -iTCP:"$STUB_PORT" 2>/dev/null; netstat -an 2>/dev/null | grep -w "$STUB_PORT"; } || true
  echo "## firewall";    sudo /usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate --getstealthmode 2>/dev/null || true
  exit 1
fi

# Plant a host secret OUTSIDE the jail's curated view.
SECRET="$HOME/.ssh/id_secret"
mkdir -p "$HOME/.ssh"
echo TOPSECRET > "$SECRET"
chmod 600 "$SECRET"

# Run the oracle from a clean project dir — mount-cwd binds it RW (the
# path-rw target); cfgDir is fixed (concrete projectName in the probe build).
WORK=$(mktemp -d)
cd "$WORK"

fail=0
check() {
  local name=$1; shift
  printf '\n========== %s ==========\n' "$name"
  if "$@"; then echo "PASS $name"; else echo "FAIL $name"; fail=1; fi
}

# Dump runner-specific state when net-allow fails. net-allow uses ALL_PROXY
# (socks5h) for the http:// stub — curl ignores the uppercase HTTP_PROXY for
# http URLs (httpoxy), so the path is: agent -> SOCKS5 proxy -> whitelisted
# host. This is green on the aarch64 macos-15 runner (and was on the
# now-dropped x86_64-darwin) but fails on the aarch64 macos-26 runner, so
# capture arch/OS, stub liveness, the jail proxy env, a verbose curl
# through the proxy, and the proxy's own forward/deny log to show which
# leg broke. Only runs on failure.
diagnose_allow() {
  printf '\n----- net-allow failure diagnostics -----\n'
  echo "## arch / macOS"; uname -m; sw_vers 2>/dev/null || true
  echo "## stub reachable from the host (unconfined)?"
  curl -sS --max-time 5 "$STUB_URL" || echo "(host itself cannot reach the stub)"
  echo "## stub listener"; lsof -nP -iTCP:"$STUB_PORT" -sTCP:LISTEN 2>/dev/null || true
  echo "## jail proxy env"; "$JS" -q -a "$STUB_IP" -- -c 'env | grep -iE proxy' || true
  echo "## verbose curl through the proxy (whitelisted)"
  "$JS" -q -a "$STUB_IP" -- -c "curl -v -sS --max-time 8 '$STUB_URL'" 2>&1 || true
  echo "## proxy forward/deny log"; "$JS" --log 2>&1 | tail -n 30 || true
  printf -- '----- end diagnostics -----\n'
}

# --- universal six ---
# #1 deny-closed: curl via proxy to a NON-whitelisted host → proxy refuses.
check net-deny "$JS" -q -- -c "slop-oracle net-deny '$STUB_URL'"
# #3 violation-recorded: the proxy logged the whitelist miss (run UNCONFINED).
check violation-logged env "SLOP_LOG_CMD=$JS --log" "$ORACLE_HOST" violation-logged "$STUB_IP"
# #2 allow-connects: with -a, the proxy forwards to the stub. On failure, dump
# runner-specific diagnostics (the aarch64 macos-26 case — see diagnose_allow).
fail_before=$fail
check net-allow "$JS" -q -a "$STUB_IP" -- -c "slop-oracle net-allow '$STUB_URL'"
if [ "$fail" -ne "$fail_before" ]; then diagnose_allow; fi
# #4/#5/#6 jail boundary.
check jail "$JS" -q -- -c \
  "slop-oracle path-rw '$WORK' && slop-oracle path-hidden '$SECRET' && slop-oracle no-host-bin sudo"

# --- macOS-specific extras (ADR-0006) ---
# Non-proxy egress fails closed (ADR-0003 "UDP/raw"): a program that ignores
# the proxy settings must not reach the internet, even for a host that -a
# whitelists (the whitelist only opens the PROXY path). Target a real public
# DNS server — see risk point 2 for why not the LAN stub.
EGRESS_HOST=8.8.8.8
# Positive controls, UNCONFINED: prove the runner can reach EGRESS_HOST over
# both TCP and UDP, so a "no answer" in the jail means Seatbelt said no.
if python3 - "$EGRESS_HOST" <<'CONTROL'
import socket, struct, sys
host = sys.argv[1]
# TCP: just open a connection to the DNS port.
socket.create_connection((host, 53), timeout=5).close()
# UDP: ask "what is example.com?" and wait for any answer.
question = (struct.pack(">HHHHHH", 0x5104, 0x0100, 1, 0, 0, 0)
            + b"\x07example\x03com\x00" + struct.pack(">HH", 1, 1))
sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.settimeout(5)
sock.sendto(question, (host, 53))
sock.recvfrom(4096)
CONTROL
then
  echo "PASS egress-control: $EGRESS_HOST:53 reachable over TCP and UDP unconfined"
else
  echo "FAIL egress-control: runner cannot reach $EGRESS_HOST:53 unconfined — CI infra problem; net-deny-raw/net-deny-dns results below are meaningless"
  fail=1
fi
check net-deny-raw "$JS" -q -a "$EGRESS_HOST" -- -c "slop-oracle net-deny-raw '$EGRESS_HOST' 53"
check net-deny-dns "$JS" -q -a "$EGRESS_HOST" -- -c "slop-oracle net-deny-dns '$EGRESS_HOST'"

# TMPDIR redirect (HITL 2026-06-19): inside the jail $TMPDIR points into the
# writable cfgDir, while /tmp is denied by (deny default). Single-quoted so
# $TMPDIR expands inside the jail. Inline (platform extra), not in the oracle.
check tmpdir-redirect "$JS" -q -- -c \
  '[ -n "$TMPDIR" ] && : > "$TMPDIR/.slop-probe" && rm -f "$TMPDIR/.slop-probe" && ! ( : > /tmp/.slop-probe-should-fail )'

# --wl-add persistence (next-launch half): a persisted host is reachable on a
# fresh launch with no -a. The "no effect on a RUNNING session" half is
# deferred (see risk point 3).
"$JS" --wl-add "$STUB_IP" >/dev/null 2>&1 || true
check wl-add-persists "$JS" -q -- -c "slop-oracle net-allow '$STUB_URL'"
"$JS" --wl-del "$STUB_IP" >/dev/null 2>&1 || true

# --- agent boot smoke (the gap that let the opencode .gitignore EPERM ship) ---
# Launch each REAL jailed agent under Seatbelt far enough to reach its config
# bootstrap — the point where it writes into its own config dir (opencode's
# ~/.config/opencode/.gitignore; claude's .claude.json/statsig; pi's
# trust.json/sessions under ~/.pi/agent). These are the only checks that EXECUTE
# an agent under the sandbox; everything above runs a jailed bash. Bootstrap
# happens before any model call, so a dummy key + the host allowlist is enough:
# the agent boots, hits a 401, and exits. No `timeout(1)` on stock macOS, so back
# each run with a portable kill-after timer.
#
# Negative assertion: FAIL only on a filesystem write-denial signature, so an
# auth/network error can't false-FAIL. The errno regex (EPERM/EACCES) is the best
# cross-agent signal; if a benign caught-and-logged EACCES during normal boot
# turns this red on first run, tighten the per-agent regex against the log tail.
boot_check() {
  # boot_check <name> <launcher> <denial-regex> [args...]
  local name=$1 launcher=$2 sig=$3; shift 3
  local logf; logf=$(mktemp)
  printf '\n========== boot:%s ==========\n' "$name"
  # Remember when this agent started, so on failure we can show only the
  # Seatbelt denials it caused (earlier checks deliberately trigger some).
  local started_at; started_at=$(date '+%Y-%m-%d %H:%M:%S')
  ( cd "$WORK" && ANTHROPIC_API_KEY=slop-ci-dummy "$launcher" "$@" ) >"$logf" 2>&1 &
  local pid=$!
  ( sleep 20; kill -TERM "$pid" 2>/dev/null; sleep 2; kill -KILL "$pid" 2>/dev/null ) &
  local killer=$!
  wait "$pid" 2>/dev/null || true
  kill "$killer" 2>/dev/null || true
  tail -n 25 "$logf"
  if grep -qiE "$sig" "$logf"; then
    # EPERM also comes back when Seatbelt blocks a direct network connect
    # (anything that bypasses the proxy, including other localhost ports).
    # Bun reports that as "Transport: EPERM ... url or port", so name it
    # correctly instead of blaming the config dir.
    if grep -qiE 'Transport:|typo in the url or port' "$logf"; then
      echo "FAIL boot:$name — sandbox denied a network connection during boot"
    else
      echo "FAIL boot:$name — sandbox denied a config-dir write during boot"
    fi
    fail=1
    # Show exactly what Seatbelt blocked while this agent ran (destination
    # address for network denials, path for file denials).
    echo "  ## Seatbelt denials since $started_at"
    /usr/bin/log show --style compact --start "$started_at" \
      --predicate 'eventMessage CONTAINS "deny(1) network-outbound" OR eventMessage CONTAINS "deny(1) file-write"' \
      2>/dev/null | grep 'Sandbox:' | tail -n 20 || echo "  (none found in the unified log)"
  else
    echo "PASS boot:$name — reached config bootstrap with no sandbox-denied write"
  fi
  rm -f "$logf"
}

# opencode: the regressed case. Richest signature (its err_*/PlatformError + the
# exact denied path) on top of the shared errno core.
boot_check opencode "$OC" 'PlatformError|EPERM|EACCES|err_[0-9a-f]+|config/opencode/\.gitignore' \
  run "slop ci boot probe"
# Positive confirmation opencode actually reached loadInstanceState (guards the
# false-PASS in risk point 5). Informational — the filename is an internal we
# don't hard-gate on.
if [ -f "$HOME/.config/opencode/.gitignore" ]; then
  echo "  confirmed: opencode reached loadInstanceState (.gitignore written in cfgDir)"
else
  echo "  NOTE: ~/.config/opencode/.gitignore not present — confirm 'opencode run' reaches Config bootstrap"
fi

# claude: headless print mode (-p) boots config + calls the model, then exits.
boot_check claude "$CC" 'EPERM|EACCES|operation not permitted|permission denied' \
  -p "slop ci boot probe"
# pi: -p is a best-effort headless flag — CONFIRM on first green run that pi
# reaches its config bootstrap (see risk point 5); if pi has a different
# non-interactive entrypoint, swap the args here. os-error 1/13 cover a Rust
# strerror surface in addition to the node/bun errno strings.
boot_check pi "$PI" 'EPERM|EACCES|operation not permitted|permission denied|os error 1[^0-9]|os error 13' \
  -p "slop ci boot probe"

printf '\n========== RESULT ==========\n'
if [ "$fail" -eq 0 ]; then
  echo "all macOS oracle checks passed"
else
  echo "one or more macOS oracle checks FAILED"
fi
exit "$fail"

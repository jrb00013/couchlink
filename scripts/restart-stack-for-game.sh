#!/usr/bin/env bash
# Bring up (or retarget) the CouchLink online host stack for a specific game.
#   scripts/restart-stack-for-game.sh mk|bo2|pcsx2|<window-needle> [--hyperv]
#
# Default when the stack is already healthy: **hot-switch capture only**
# (scripts/switch-capture-for-game.sh) — join URL / cloudflared / TURN stay up.
# Full tear-down + new tunnel requires COUCHLINK_FORCE_RESTART=1.
#
# See issue #118 (2026-11-29): killing the whole stack just to move the
# capture HWND is how friends lost the join link and CF quick tunnels 429'd.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
case "${1:-}" in
  mk)  NEEDLE=30522; ALIAS=mk;;
  bo2) NEEDLE=31011; ALIAS=bo2;;
  pcsx2|mua|mua1) NEEDLE=pcsx2; ALIAS=pcsx2;;
  ""|-h|--help) sed -n '2,12p' "$0"; exit 2;;
  *)   NEEDLE="$1"; ALIAS="$1";;
esac
TRANSPORT=tcp; [ "${2:-}" = "--hyperv" ] && TRANSPORT=hyperv
LOG="/tmp/couchlink-stack-$(date +%Y%m%d-%H%M%S).log"
LOCK="${COUCHLINK_RESTART_LOCK:-/tmp/couchlink-restart-stack.lock}"
LOCK_WAIT="${COUCHLINK_RESTART_LOCK_WAIT:-180}"

print_join() {
  [ -s /tmp/couchlink-join-url.txt ] || return 1
  tr -d '\r\n' < /tmp/couchlink-join-url.txt | clip.exe 2>/dev/null || true
  host=$(sed 's#\(https://[^/]*\)/.*#\1#' /tmp/couchlink-join-url.txt)
  echo "tunnel: $(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$host/" 2>/dev/null)  (200 = reachable)"
  echo; echo "JOIN LINK (on clipboard):"; cat /tmp/couchlink-join-url.txt; echo
}

stack_healthy() {
  if [ -n "${COUCHLINK_RESTART_HEALTHY_HOOK:-}" ]; then
    # shellcheck disable=SC2086
    eval "$COUCHLINK_RESTART_HEALTHY_HOOK"
    return $?
  fi
  [ -s /tmp/couchlink-join-url.txt ] || return 1
  pgrep -x couchlink-host >/dev/null 2>&1 || return 1
  # signaling comm is truncated to 15 chars on Linux
  pgrep -x couchlink-signa >/dev/null 2>&1 || pgrep -x couchlink-signaling >/dev/null 2>&1 || return 1
  return 0
}

exec 9>"$LOCK"
if ! flock -n 9; then
  echo "==> another restart-stack is in progress — waiting (up to ${LOCK_WAIT}s)"
  if ! flock -w "$LOCK_WAIT" 9; then
    echo "error: timed out waiting for $LOCK" >&2
    exit 1
  fi
fi

if [ "${COUCHLINK_RESTART_DRY_RUN:-0}" = "1" ]; then
  echo "==> DRY_RUN: acquired restart lock ($LOCK); not stopping/starting stack"
  exit 0
fi

# Healthy stack + no force ⇒ retarget capture only (issue #118).
if stack_healthy && [ "${COUCHLINK_FORCE_RESTART:-0}" != "1" ]; then
  echo "==> stack healthy — hot-switching capture to '$NEEDLE' (COUCHLINK_FORCE_RESTART=1 for full tear-down)"
  scripts/switch-capture-for-game.sh "$ALIAS"
  print_join || true
  exit 0
fi

echo "==> building host + signaling from $(git rev-parse --abbrev-ref HEAD) @ $(git rev-parse --short HEAD)"
cargo build --release -p couchlink-host -p couchlink-signaling 2>&1 | grep -E '^error|Finished' | head -3

if stack_healthy && [ "${COUCHLINK_FORCE_RESTART:-0}" != "1" ]; then
  echo "==> stack already healthy after build — hot-switching capture"
  scripts/switch-capture-for-game.sh "$ALIAS"
  print_join
  exit 0
fi

echo "==> stopping old stack (exact-name matches only; never pkill -f a pattern this shell contains)"
for n in couchlink-signaling couchlink-signa couchlink-host turnserver cloudflared; do
  for p in $(pgrep -x "$n" 2>/dev/null); do kill "$p" 2>/dev/null || true; done
done
for port in 8443 9876; do
  for p in $(ss -ltnpH "sport = :$port" 2>/dev/null | grep -oE 'pid=[0-9]+' | cut -d= -f2 | sort -u); do kill "$p" 2>/dev/null || true; done
done
sleep 1
for port in 8443 9876; do
  if ss -ltnH "sport = :$port" 2>/dev/null | grep -q .; then
    echo "ERROR: port $port is still in use after stopping the old stack; refusing to start a second stack on top of it" >&2
    ss -ltnpH "sport = :$port" >&2
    exit 1
  fi
done
for p in $(pgrep -f '^bash \./scripts/run\.sh host' 2>/dev/null); do kill "$p" 2>/dev/null || true; done

echo "==> killing Windows capture AND its supervisor (the supervisor respawns it with a stale -Window)"
powershell.exe -NoProfile -Command "Get-CimInstance Win32_Process | ? { \$_.CommandLine -match 'start-win-capture\.ps1' } | % { taskkill /PID \$_.ProcessId /F /T | Out-Null }; Stop-Process -Name couchlink-win-capture -Force -EA SilentlyContinue" 2>&1 | tr -d '\r' | grep -v '^$' || true
sleep 4
rm -f /tmp/couchlink-join-url.txt /tmp/couchlink-win-capture.lock /tmp/couchlink-win-capture.cooling

echo "==> pinning capture window needle '$NEEDLE' in .env.couchlink + .run override"
[ -f .env.couchlink ] || cp .env.example .env.couchlink
if grep -q '^COUCHLINK_CAPTURE_WINDOW=' .env.couchlink; then
  sed -i "s/^COUCHLINK_CAPTURE_WINDOW=.*/COUCHLINK_CAPTURE_WINDOW=\"$NEEDLE\"/" .env.couchlink
else
  echo "COUCHLINK_CAPTURE_WINDOW=\"$NEEDLE\"" >> .env.couchlink
fi
mkdir -p .run
printf '%s' "$NEEDLE" >.run/capture-window-override

echo "==> starting host stack (capture transport: $TRANSPORT) -> $LOG"
COUCHLINK_CAPTURE_TRANSPORT="$TRANSPORT" COUCHLINK_CAPTURE_SOURCE=window COUCHLINK_CAPTURE_WINDOW="$NEEDLE" \
  setsid nohup ./scripts/run.sh host --online --force-cloudflare > "$LOG" 2>&1 < /dev/null &
disown
for _ in $(seq 1 40); do sleep 3; [ -s /tmp/couchlink-join-url.txt ] && break; done
[ -s /tmp/couchlink-join-url.txt ] || { echo "no join URL after 2 min; see $LOG" >&2; exit 1; }
tr -d '\r\n' < /tmp/couchlink-join-url.txt | clip.exe

if [ "$TRANSPORT" = tcp ]; then
  echo "==> waiting for capture to attach on :9876"
  ok=0; for _ in $(seq 1 20); do sleep 3; ss -tan 2>/dev/null | grep -q ':9876.*ESTAB' && { ok=1; break; }; done
  if [ "$ok" = 1 ]; then echo "capture ESTABLISHED"; else echo "WARNING: capture not attached; check 'tasklist.exe | grep couchlink-win-capture' and $LOG" >&2; fi
fi
if sed 's/\x1b\[[0-9;]*m//g' "$LOG" 2>/dev/null | grep -aq 'unknown variant `client_link_stats`'; then
  echo "WARNING: host cannot decode client_link_stats (stale/wrong-branch host binary): the link governor is blind. Rebuild and restart." >&2
fi
if [ -x scripts/capture-keeper.sh ]; then
  echo "==> starting capture-keeper (peak-bytes watchdog)"
  scripts/capture-keeper.sh --bg "$NEEDLE" >/dev/null 2>&1 || true
fi
print_join

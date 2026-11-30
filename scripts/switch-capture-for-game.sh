#!/usr/bin/env bash
# Hot-switch the live Windows capture target without tearing down the online
# stack (host / signaling / cloudflared / TURN stay up; join URL stays valid).
#
#   scripts/switch-capture-for-game.sh mk|bo2|pcsx2|<window-needle>
#
# Why this exists (issue #118 / live 2026-11-29): editing .env or calling
# ensure-win-capture alone is not enough. The running host still has the
# launch-time COUCHLINK_CAPTURE_WINDOW in its environ, and maybe_respawn
# relaunches win-capture with that stale needle within seconds — silently
# reverting MUA↔MK switches unless `.run/capture-window-override` is written
# under the *live* COUCHLINK_ROOT (same file the in-page SwitchCaptureWindow
# path already uses).
#
# Full stack tear-down remains `COUCHLINK_FORCE_RESTART=1 scripts/restart-stack-for-game.sh …`.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1

resolve_needle() {
  case "${1:-}" in
    mk) echo 30522 ;;
    bo2) echo 31011 ;;
    pcsx2|mua|mua1) echo pcsx2 ;;
    ""|-h|--help)
      sed -n '2,16p' "$0"
      exit 2
      ;;
    *) echo "$1" ;;
  esac
}

NEEDLE="$(resolve_needle "${1:-}")"

# Prefer the root the *running* host was launched with — override file only
# works if maybe_respawn reads the same path (capture/mod.rs).
detect_live_root() {
  if [[ -n "${COUCHLINK_ROOT:-}" && -d "${COUCHLINK_ROOT}" ]]; then
    printf '%s\n' "$COUCHLINK_ROOT"
    return 0
  fi
  local hp env_root
  hp="$(pgrep -x couchlink-host 2>/dev/null | head -1 || true)"
  if [[ -n "$hp" && -r "/proc/$hp/environ" ]]; then
    env_root="$(tr '\0' '\n' <"/proc/$hp/environ" | sed -n 's/^COUCHLINK_ROOT=//p' | head -1)"
    if [[ -n "$env_root" && -d "$env_root" ]]; then
      printf '%s\n' "$env_root"
      return 0
    fi
  fi
  printf '%s\n' "$ROOT"
}

LIVE_ROOT="$(detect_live_root)"
OVERRIDE_DIR="$LIVE_ROOT/.run"
OVERRIDE_FILE="$OVERRIDE_DIR/capture-window-override"

echo "==> hot-switch capture → needle='$NEEDLE' (live root: $LIVE_ROOT)"
mkdir -p "$OVERRIDE_DIR"
# No trailing newline issues for the Rust trim() reader / bash readers.
printf '%s' "$NEEDLE" >"$OVERRIDE_FILE"

# Keep .env in this checkout in sync for the next cold start (best-effort;
# may differ from LIVE_ROOT when ops ran from another worktree).
if [[ -f "$ROOT/.env.couchlink" ]] || [[ -f "$ROOT/.env.example" ]]; then
  [[ -f "$ROOT/.env.couchlink" ]] || cp "$ROOT/.env.example" "$ROOT/.env.couchlink"
  if grep -q '^COUCHLINK_CAPTURE_WINDOW=' "$ROOT/.env.couchlink"; then
    sed -i "s/^COUCHLINK_CAPTURE_WINDOW=.*/COUCHLINK_CAPTURE_WINDOW=\"$NEEDLE\"/" "$ROOT/.env.couchlink"
  else
    echo "COUCHLINK_CAPTURE_WINDOW=\"$NEEDLE\"" >>"$ROOT/.env.couchlink"
  fi
fi
if [[ "$LIVE_ROOT" != "$ROOT" && -f "$LIVE_ROOT/.env.couchlink" ]]; then
  if grep -q '^COUCHLINK_CAPTURE_WINDOW=' "$LIVE_ROOT/.env.couchlink"; then
    sed -i "s/^COUCHLINK_CAPTURE_WINDOW=.*/COUCHLINK_CAPTURE_WINDOW=\"$NEEDLE\"/" "$LIVE_ROOT/.env.couchlink"
  else
    echo "COUCHLINK_CAPTURE_WINDOW=\"$NEEDLE\"" >>"$LIVE_ROOT/.env.couchlink"
  fi
fi

# FORCE kills supervisor + exe and relaunches with the new -Window. Override
# file is also read inside ensure-win-capture so inherited pcsx2 env cannot win.
export COUCHLINK_ROOT="$LIVE_ROOT"
export COUCHLINK_CAPTURE_WINDOW="$NEEDLE"
export COUCHLINK_CAPTURE_SOURCE=window
export COUCHLINK_WIN_CAPTURE_FORCE=1
export COUCHLINK_SKIP_WIN_CAPTURE_BUILD="${COUCHLINK_SKIP_WIN_CAPTURE_BUILD:-1}"
bash "$LIVE_ROOT/scripts/ensure-win-capture.sh"

echo "==> waiting for capture ESTAB on :9876"
ok=0
for _ in $(seq 1 15); do
  if ss -tan 2>/dev/null | grep -q ':9876.*ESTAB'; then
    ok=1
    break
  fi
  sleep 1
done
if [[ "$ok" == 1 ]]; then
  echo "capture ESTABLISHED"
else
  echo "WARNING: no ESTAB on :9876 yet — check win-capture cmdline for --window $NEEDLE" >&2
fi

# Show what Windows actually launched (best-effort).
if command -v powershell.exe >/dev/null 2>&1; then
  powershell.exe -NoProfile -Command \
    "Get-CimInstance Win32_Process | ? { \$_.Name -eq 'couchlink-win-capture.exe' } | % { \$_.CommandLine }" \
    2>/dev/null | tr -d '\r' | grep -v '^$' || true
fi

if [[ -s /tmp/couchlink-join-url.txt ]]; then
  echo
  echo "JOIN LINK (unchanged — stack was not restarted):"
  cat /tmp/couchlink-join-url.txt
  echo
  tr -d '\r\n' </tmp/couchlink-join-url.txt | clip.exe 2>/dev/null || true
fi

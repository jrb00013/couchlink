#!/usr/bin/env bash
# From WSL: build (if needed) + launch couchlink-win-capture on Windows.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

is_wsl() {
  grep -qi microsoft /proc/version 2>/dev/null
}

spec="${COUCHLINK_WINDOWS_CAPTURE:-}"
if [[ -z "$spec" ]]; then
  if is_wsl; then
    spec="auto"
  else
    exit 0
  fi
fi
case "$spec" in
  0|false|local|off) exit 0 ;;
esac

if ! is_wsl; then
  echo "==> not WSL — start couchlink-win-capture manually if needed"
  exit 0
fi

if ! command -v powershell.exe >/dev/null 2>&1; then
  echo "error: powershell.exe not found — run scripts/start-win-capture.ps1 on Windows" >&2
  exit 1
fi

connect="${COUCHLINK_WIN_CAPTURE_CONNECT:-}"
if [[ -z "$connect" ]]; then
  if [[ "${COUCHLINK_CAPTURE_TRANSPORT:-hyperv}" == "tcp" ]]; then
    # Which address Windows should dial depends on the WSL networking mode.
    #
    # NAT mode: WSL has its own private eth0 and 127.0.0.1 on the Windows side
    # often hits a stuck wslrelay half-connection, so dial the eth0 address.
    #
    # Mirrored mode: the two share a network stack, so loopback is correct — and
    # `hostname -I` is actively wrong there. It returns whichever of a dozen
    # addresses sorts first, which was 10.66.0.1 (a WireGuard interface) — not
    # routable from Windows. win-capture then never connected, the host blocked
    # forever on its first frame, and the player saw only "waiting for host".
    if ip -6 addr show scope global 2>/dev/null | grep -q 'inet6 [23]'; then
      connect="127.0.0.1:9876"
    else
      wsl_ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
      if [[ -n "$wsl_ip" ]]; then
        connect="${wsl_ip}:9876"
      else
        connect="127.0.0.1:9876"
      fi
    fi
  else
    # Default transport: a Hyper-V socket over the VMBus channel WSL2 already
    # uses internally, instead of TCP over the vEthernet/NAT hop above.
    #
    # Live-tested 2026-08-19: binding Windows' AF_HYPERV listener to the
    # documented "any partition" wildcard VmId (HV_GUID_ZERO) does NOT work
    # for WSL2's utility VM — the guest's connect times out (os error 110).
    # The fix: give win-capture the *specific* WSL VM GUID to bind to.
    # `wslinfo --vm-id` returns exactly that, with no admin rights needed
    # (unlike `hcsdiag list`, which needs Hyper-V Administrators membership).
    # Set COUCHLINK_CAPTURE_TRANSPORT=tcp to fall back to the old path.
    if ! command -v wslinfo >/dev/null 2>&1; then
      echo "warning: wslinfo not found (WSL package too old for --vm-id) — falling back to TCP capture transport" >&2
      wsl_ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
      connect="${wsl_ip:-127.0.0.1}:9876"
    else
      vm_id="$(wslinfo --vm-id 2>/dev/null)"
      if [[ -z "$vm_id" ]]; then
        echo "warning: wslinfo --vm-id returned nothing — falling back to TCP capture transport" >&2
        wsl_ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
        connect="${wsl_ip:-127.0.0.1}:9876"
      else
        connect="hyperv:9877:${vm_id}"
      fi
    fi
  fi
fi
# Send frames at the stream resolution: the WSL virtual NIC, not the encoder,
# is what caps the frame rate when raw BGRA crosses it.
case "${COUCHLINK_PRESET:-1080p60}" in
  1080p60|hd60) wire_w=1920; wire_h=1080; bitrate_kbps=18000 ;;
  1080p30|hd30) wire_w=1920; wire_h=1080; bitrate_kbps=10000 ;;
  720p60)       wire_w=1280; wire_h=720;  bitrate_kbps=10000 ;;
  *)             wire_w=1280; wire_h=720;  bitrate_kbps=5000 ;;
esac
bitrate_kbps="${COUCHLINK_BITRATE_KBPS:-$bitrate_kbps}"
# Capture/encode cadence. Measured on an RTX 5080 at 720p: 60Hz gives
# capture->encoded p50 11-13ms, 120Hz gives p50 8-9ms — the beat is half the
# wait, so halving it halves that half. The cost is double the encode and
# roughly double the bitrate's worth of frames, so it is opt-in.
capture_fps="${COUCHLINK_CAPTURE_FPS:-60}"
# Encode metronome: Ricardo's amazing night was 5Mbps@~60. Auto-raising to 90
# at the same bitrate halved bits/frame and made motion feel behind/stuttery.
# Capture may still run 120 (handoff wait); encode stays 60 unless overridden.
if [[ -z "${COUCHLINK_ENCODE_FPS:-}" ]]; then
  export COUCHLINK_ENCODE_FPS=60
fi
encode_fps="${COUCHLINK_ENCODE_FPS:-$capture_fps}"
source_mode="${COUCHLINK_CAPTURE_SOURCE:-picker}"
window_title="${COUCHLINK_CAPTURE_WINDOW:-}"

# Live mid-session switch (scripts/switch-capture-for-game.sh + in-page
# SwitchCaptureWindow) writes `$ROOT/.run/capture-window-override`. That file
# must beat the host's *launch-time* inherited COUCHLINK_CAPTURE_WINDOW —
# otherwise maybe_respawn silently reverts MUA↔MK switches (issue #118,
# live 2026-11-29: env still said pcsx2 after .env was edited to 30522).
_override_file="${COUCHLINK_ROOT:-$ROOT}/.run/capture-window-override"
if [[ -f "$_override_file" ]]; then
  _override_title="$(tr -d '\r\n' <"$_override_file" | head -c 512)"
  if [[ -n "$_override_title" ]]; then
    window_title="$_override_title"
    export COUCHLINK_CAPTURE_WINDOW="$_override_title"
    export COUCHLINK_CAPTURE_SOURCE=window
    source_mode="window"
  fi
fi
if [[ -n "$window_title" ]]; then
  source_mode="window"
fi

# Framing overrides, empty unless set, so the capture exe keeps its own
# defaults (client-area crop on, cursor hidden). These exist so a window that
# ever measures wrong can be put back to full-frame from .env.couchlink,
# without rebuilding the Windows binary mid-session.
_framing_args=""
if [[ -n "${COUCHLINK_CAPTURE_CROP:-}" ]]; then
  _framing_args="${_framing_args},'-CropClientArea','${COUCHLINK_CAPTURE_CROP}'"
fi
if [[ -n "${COUCHLINK_CAPTURE_HIDE_CURSOR:-}" ]]; then
  _framing_args="${_framing_args},'-HideCursor','${COUCHLINK_CAPTURE_HIDE_CURSOR}'"
fi

build_ps1="$(wslpath -w "$ROOT/scripts/build-win-capture.ps1")"
start_ps1="$(wslpath -w "$ROOT/scripts/start-win-capture.ps1")"

# Every powershell.exe from WSL opens a *visible* conhost (the blue window)
# unless -WindowStyle Hidden is set. Host respawn calls this every 20s when
# capture is down — without Hidden that looks like "couchlink is still on."
psw() {
  powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass "$@"
}

if [[ "${COUCHLINK_SKIP_WIN_CAPTURE_BUILD:-0}" != "1" ]]; then
  echo "==> ensuring Windows capture binary is built…"
  if ! psw -File "$build_ps1" >/dev/null 2>&1; then
    # A failed build must not take capture down when a working binary is
    # already staged. This script is the host's respawn path (every 20s while
    # capture is down), so an unrelated, often transient build failure — a
    # locked target dir, a busy toolchain, a half-finished cargo run in
    # another terminal — otherwise turns a self-healing outage into a dead
    # session: the host relaunches forever, the build fails first every time,
    # and the staged exe that would have worked is never even tried. Observed
    # live 2026-09-07 mid-session, right after the emulator restarted.
    #
    # start-win-capture.ps1 stages the built exe to LOCALAPPDATA and launches
    # from there, so that copy is exactly what a successful run would have
    # used — falling back to it is the same binary, not a lesser one.
    staged_win="$(psw -Command '$p = Join-Path $env:LOCALAPPDATA "couchlink\bin\couchlink-win-capture.exe"; if (Test-Path $p) { $p }' 2>/dev/null | tr -d '\r')"
    if [[ -n "$staged_win" ]]; then
      echo "==> WARN: build failed — using the already-staged couchlink-win-capture.exe" >&2
      echo "         (rebuild later with ./scripts/build-win-capture.ps1; capture keeps running)" >&2
      export COUCHLINK_SKIP_WIN_CAPTURE_BUILD=1
    else
      echo "error: could not build couchlink-win-capture.exe, and none is staged" >&2
      echo "       install Rust on Windows (https://rustup.rs, MSVC toolchain), then retry: ./scripts/build-win-capture.ps1" >&2
      exit 1
    fi
  fi
fi

# Serialize launches — host maybe_respawn and start-host both call this and
# used to race into two win-capture.exe fighting over Hyper-V.
_LOCK=/tmp/couchlink-win-capture.lock
_COOL=/tmp/couchlink-win-capture.cooling
exec 9>"$_LOCK"
if ! flock -n 9; then
  echo "==> Windows capture launch already in progress — waiting"
  flock 9
fi

# Recent launch still settling (Start-Process is async) — do not stack another.
# FORCE respawn skips cooling: we intentionally just killed a stuck process.
_force="${COUCHLINK_WIN_CAPTURE_FORCE:-0}"
if [[ "$_force" != "1" && -f "$_COOL" ]]; then
  _cool_age=$(( $(date +%s) - $(stat -c %Y "$_COOL" 2>/dev/null || echo 0) ))
  if [[ "$_cool_age" -lt 20 ]]; then
    echo "==> Windows capture launched ${_cool_age}s ago — leaving it alone"
    exit 0
  fi
fi

# One healthy capture is enough. >1 means a race — kill and relaunch one.
# FORCE=1 (host maybe_respawn): the process may be alive but stuck on a
# half-open Hyper-V client, so "already running" would leave the host dark.
if command -v tasklist.exe >/dev/null 2>&1; then
  _cap_n=$(tasklist.exe /FI "IMAGENAME eq couchlink-win-capture.exe" 2>/dev/null \
    | grep -ci couchlink-win-capture || true)
  if [[ "$_force" != "1" && "$_cap_n" -eq 1 ]]; then
    echo "==> Windows capture already running (source=$source_mode) — leaving it alone"
    exit 0
  fi
  if [[ "$_force" == "1" && "$_cap_n" -ge 1 ]]; then
    echo "==> force-respawn: killing stuck win-capture ($_cap_n process(es))"
  fi
fi

if command -v powershell.exe >/dev/null 2>&1; then
  # Kill the *owning* PowerShell wrapper tree (start-win-capture.ps1), not
  # just the exe image. That wrapper has its own internal reattach loop
  # ("window closed - reattaching in 2s"), so killing only the exe by name
  # left the wrapper alive to instantly relaunch it with whatever -Window
  # title it was originally started with — sometimes hours/days stale.
  # Observed live 2026-09-15: a leftover wrapper kept winning the race against
  # every fresh launch, silently reverting the capture target every time.
  psw -Command "
    Get-CimInstance Win32_Process -Filter \"Name='powershell.exe'\" |
      Where-Object { \$_.CommandLine -like '*start-win-capture*' } |
      ForEach-Object { taskkill /PID \$_.ProcessId /T /F 2>\$null }
  " >/dev/null 2>&1 || true
fi
if command -v taskkill.exe >/dev/null 2>&1; then
  taskkill.exe /IM couchlink-win-capture.exe /F >/dev/null 2>&1 || true
  sleep 0.5
fi

# The picker UI lives on the capture exe, not this wrapper. Keep the
# PowerShell host Hidden so respawn/build never flash a blue console.
# Minimized still creates a conhost that pops then minimizes.

if [[ "${COUCHLINK_VERBOSE:-0}" == "1" ]]; then
  echo "==> starting Windows capture (source=$source_mode → $connect @ ${wire_w}x${wire_h} ${bitrate_kbps}kbps)"
fi

# docs/INCIDENT-2026-08-19-terminals-died.md, root cause #1: `Start-Process`
# here spawns win-capture as a descendant of *this* WSL session's process
# tree. Windows Terminal puts every tab's whole tree in one Job Object with
# kill-on-close, so a Start-Process child does not survive the terminal
# crashing — it goes down with it, silently, and nothing ever relaunches it.
# A Scheduled Task runs from the Task Scheduler service instead: it is never
# a member of that job, so a dead terminal (crash or a closed window) cannot
# take win-capture with it. `/IT` keeps it interactive (attached to the
# logged-on session), which the picker window needs to be visible/clickable.
#
# `schtasks /TR` silently truncates around ~262 characters (verified live:
# the full args + the `\\wsl.localhost\...` UNC path to start-win-capture.ps1
# blew past it and `-BitrateKbps 18000` came out the other end as `180` — a
# 100x bitrate cut with no error from schtasks at all). Fixed by writing the
# real argument list into a short local launcher script once, in a fixed,
# always-short local path, and pointing `/TR` at *that* instead — the task's
# command line is then constant-length regardless of how many capture args
# there are.
task_name="couchlink-win-capture"
# Picker must be visible/clickable. schtasks /IT + Hidden PowerShell often never
# surfaces GraphicsCapturePicker; launching the exe (or its Normal-style wrapper)
# with Start-Process does. Keep the Scheduled Task for desktop/window so mid-
# session respawn still survives a terminal crash.
_ps_style="Hidden"
[[ "$source_mode" == "picker" ]] && _ps_style="Normal"
psw -Command "
  \$argList = @('-NoProfile','-WindowStyle','$_ps_style','-ExecutionPolicy','Bypass','-File','$start_ps1','-Connect','$connect','-Source','$source_mode','-MaxWidth','$wire_w','-MaxHeight','$wire_h','-MaxFps','$encode_fps','-BitrateKbps','$bitrate_kbps'${_framing_args})
  if ('$window_title' -ne '') { \$argList += @('-Window','$window_title') }
  # Start-Process flattens -ArgumentList arrays WITHOUT quoting, so a window
  # title like 'Marvel - Ultimate Alliance' becomes argv tokens
  # ('Marvel','-','Ultimate','Alliance') and clap dies on unexpected '-'.
  # One quoted command string keeps the title intact.
  \$quoted = (\$argList | ForEach-Object { if (\$_ -match '\s') { '\"' + (\$_ -replace '\"','\"\"') + '\"' } else { \$_ } }) -join ' '
  \$localDir = Join-Path \$env:LOCALAPPDATA 'couchlink\bin'
  New-Item -ItemType Directory -Force -Path \$localDir | Out-Null
  \$launcher = Join-Path \$localDir 'run-capture.cmd'
  \$lines = @('@echo off', ('powershell.exe -NoProfile -WindowStyle $_ps_style -ExecutionPolicy Bypass ' + \$quoted))
  Set-Content -Path \$launcher -Value \$lines -Encoding ASCII
  Start-Process -WindowStyle $_ps_style powershell.exe -ArgumentList \$quoted
" >/dev/null

# Hold off concurrent ensure/respawn until the exe is visible (or we give up).
touch "$_COOL"

if [[ "$source_mode" == "window" && -n "$window_title" ]]; then
  echo "==> Windows capture launched (source=window, title~='$window_title')"
else
  echo "==> Windows capture launched (source=$source_mode — choose a window in the picker if it appears)"
fi
# Confirm the capture process actually came up. schtasks /Run can succeed while
# the task's PowerShell exits immediately (bad args, missing exe), and the host
# then sits without video — or, before the non-blocking connect fix, blocked
# forever waiting for a socket that never appears.
if command -v tasklist.exe >/dev/null 2>&1; then
  for _ in $(seq 1 25); do
    _cap_n=$(tasklist.exe /FI "IMAGENAME eq couchlink-win-capture.exe" 2>/dev/null \
      | grep -ci couchlink-win-capture || true)
    if [[ "$_cap_n" -eq 1 ]]; then
      exit 0
    fi
    if [[ "$_cap_n" -gt 1 ]]; then
      # Race leftover — keep the newest by killing all and failing closed;
      # next respawn (20s) will start a single instance under the lock.
      taskkill.exe /IM couchlink-win-capture.exe /F >/dev/null 2>&1 || true
      rm -f "$_COOL"
      echo "warning: multiple win-capture.exe detected — cleared; will retry on next respawn" >&2
      exit 0
    fi
    sleep 0.2
  done
  echo "warning: couchlink-win-capture.exe not visible yet — host will keep trying (picker may still appear)" >&2
fi
exit 0

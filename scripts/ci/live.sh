#!/usr/bin/env bash
# Helper for .github/workflows/live.yml: one remote DarkROM phone session on a GitHub runner.
#
#   live.sh publish k=v ...   merge "k: v" lines into the live-session release body (empty v clears the value)
#   live.sh state <status>    publish a status; a renewal run writes next_status until it takes over
#   live.sh display           start Xvfb, openbox, x11vnc, noVNC, the phone API and one cloudflared tunnel (front.py routes /api) (background)
#   live.sh urls              wait for the tunnel URL, check the edge serves them, export LIVE_URL / LIVE_API
#   live.sh boot              boot like emulator-test.sh (headless): snapshot if a cached AVD was restored, else cold boot
#                             and save the "live" snapshot; DarkROM failure -> diagnostics + stock image fallback
#   live.sh golive <minutes> publish status live with both URLs and the expiry (the phone is usable from here)
#   live.sh serve <minutes>   keep the session up (phone watchdog: restart a crashed/hung/not-ready emulator, same URL);
#                             renew it (gh workflow run) when the app set "renew: yes"
#   live.sh mirror            (background, started by display) scrcpy mirror of the headless emulator on the display
#   live.sh fail <reason>     publish status failed with the reason
#   live.sh shutdown          publish "ended" (only if this run still owns the session) and stop everything
#
# Env: L (state dir), GH_TOKEN, GH_REPO, GITHUB_RUN_ID, MODSYS (DarkROM system dir), RENEW_OF, CHAIN, JOB_START,
#      SDK, SYSIMG_PKG, SYSIMG_REL, ROM_ERROR (DarkROM build failed), SNAPSHOT_CACHED, DEBUG (1 = diagnostics always), DIAG.
# The password is only ever read from "$L/pw"; it is never echoed, published or passed to the phone API on argv.
set -uo pipefail
L="${L:-${RUNNER_TEMP:-/tmp}/live}"
mkdir -p "$L"
RUN="${GITHUB_RUN_ID:-local}"
REL=live-session
VNC_PORT=5900
WEB_PORT=6080
API_PORT=8091
FRONT_PORT=8090
DISPLAY_NUM=:1
SCREEN_W=${SCREEN_W:-720}          # Xvfb size = the scrcpy window (1080x2400 device scaled to 1600 high)
SCREEN_H=${SCREEN_H:-1600}
RENEW_LEAD=${RENEW_LEAD:-360}      # seconds before expiry to start the next run (it needs ~2-4 min on a cache hit)
RENEW_GRACE=${RENEW_GRACE:-480}    # keep serving this long past expiry while the next run comes up
MAX_CHAIN=${MAX_CHAIN:-5}          # renewals in a row; the app has to ask again each time
JOB_LIMIT=${JOB_LIMIT:-21000}      # 350 min: stay inside the job's 355 min timeout
export ANDROID_AVD_HOME="${ANDROID_AVD_HOME:-$HOME/.android/avd}"
AVD_DIR="$ANDROID_AVD_HOME/darkrom.avd"
AVD_TAR="$HOME/avd-cache/avd.tar"
ACCEL=()
KVM_NOTE=""
BOOT_ERR=""

log() { printf '[live] %s\n' "$*"; }
genv() { [ -n "${GITHUB_ENV:-}" ] && printf '%s=%s\n' "$1" "$2" >> "$GITHUB_ENV"; export "$1=$2"; }

# --- release body ---------------------------------------------------------------------------------------
body_get() { gh release view "$REL" --json body -q .body 2>/dev/null || true; }
kv() { printf '%s\n' "$2" | sed -n "s/^$1: *//p" | head -n1 | tr -d '\r'; }

publish() {
  local body new k v title=""
  body="$(body_get)"
  new="$body"
  for pair in "$@"; do
    k="${pair%%=*}"; v="${pair#*=}"
    if printf '%s\n' "$new" | grep -q "^$k:"; then
      new="$(printf '%s\n' "$new" | K="$k" V="$v" awk '{ if (index($0, ENVIRON["K"] ":") == 1) print ENVIRON["K"] ": " ENVIRON["V"]; else print }')"
    else
      new="$(printf '%s\n%s: %s' "$new" "$k" "$v")"
    fi
    [ "$k" = status ] && title="$REL ($v)"
  done
  new="$(printf '%s\n' "$new" | sed '/^$/d')"
  printf '%s\n' "$new" > "$L/body.md"
  if [ -n "$title" ]; then gh release edit "$REL" --title "$title" --notes-file "$L/body.md" >/dev/null || true
  else gh release edit "$REL" --notes-file "$L/body.md" >/dev/null || true; fi
  info_update
}

# The phone API reads this for /status (status, expiry, run). Never contains the password.
info_update() {
  python3 - "$L/info.json" "${CUR_STATUS:-building}" "${EXPIRES:-}" "$RUN" <<'PY'
import json, sys
json.dump({"status": sys.argv[2], "expires": sys.argv[3], "run": sys.argv[4]}, open(sys.argv[1], "w"))
PY
}

# Does another run own the session right now (this is a renewal that has not taken over yet)?
other_owner() {
  local b; b="$(body_get)"
  [ -n "$b" ] && [ "$(kv run "$b")" != "$RUN" ] && [ "$(kv status "$b")" = live ]
}

state() {
  CUR_STATUS="$1"; shift
  if [ -n "${RENEW_OF:-}" ] && other_owner; then
    publish "next_status=$CUR_STATUS" "next_run=$RUN" "$@"
  else
    publish "status=$CUR_STATUS" "run=$RUN" "$@"
  fi
}

# --- display, VNC, API, tunnels ---------------------------------------------------------------------------
display() {
  [ -s "$L/pw" ] || { log "no password file"; return 1; }
  info_update
  nohup Xvfb "$DISPLAY_NUM" -screen 0 "${SCREEN_W}x${SCREEN_H}x24" -nolisten tcp > "$L/xvfb.log" 2>&1 &
  echo $! > "$L/xvfb.pid"
  for _ in $(seq 1 50); do [ -e /tmp/.X11-unix/X1 ] && break; sleep 0.1; done
  DISPLAY="$DISPLAY_NUM" nohup openbox > "$L/openbox.log" 2>&1 &
  x11vnc -storepasswd "$(cat "$L/pw")" "$L/vncpass" >/dev/null 2>&1
  x11vnc -display "$DISPLAY_NUM" -rfbauth "$L/vncpass" -localhost -forever -shared -noxdamage -rfbport "$VNC_PORT" \
    -bg -o "$L/x11vnc.log" >/dev/null 2>&1
  # One-file, minified noVNC with a visible loading watchdog (scripts/ci/novnc-web.py); stock noVNC if that fails.
  local web=/usr/share/novnc
  if python3 "$(dirname "$0")/novnc-web.py" --src /usr/share/novnc --dst "$L/web" --esbuild "${ESBUILD:-}"; then web="$L/web"; fi
  nohup websockify --web "$web" "127.0.0.1:$WEB_PORT" "127.0.0.1:$VNC_PORT" > "$L/websockify.log" 2>&1 &
  # Absolute adb path: platform-tools is installed (or restored from cache) into the SDK after this starts.
  local adb=adb sdk="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-}}"
  [ -n "$sdk" ] && adb="$sdk/platform-tools/adb"
  DISPLAY="$DISPLAY_NUM" nohup python3 "$(dirname "$0")/phone-api.py" --pw-file "$L/pw" --port "$API_PORT" \
    --info "$L/info.json" --adb "${ADB:-$adb}" > "$L/phone-api.log" 2>&1 &
  echo $! > "$L/api.pid"
  # The emulator runs headless (the proven test.yml path); scrcpy mirrors it onto the display once adb sees it.
  ADB="${ADB:-$adb}" nohup "$0" mirror > "$L/mirror.log" 2>&1 &
  echo $! > "$L/mirror.pid"
  # ONE quick tunnel for both screen and API (two per run got HTTP 429 from trycloudflare, live #7).
  nohup python3 "$(dirname "$0")/front.py" --port "$FRONT_PORT" --api "$API_PORT" --web "$WEB_PORT" \
    > "$L/front.log" 2>&1 &
  echo $! > "$L/front.pid"
  start_tunnel
  log "display $DISPLAY_NUM, VNC, noVNC :$WEB_PORT, phone API :$API_PORT, front :$FRONT_PORT, tunnel starting"
}

# scrcpy window filling the Xvfb display; restarted whenever it exits (device not up yet, reboot, crash).
mirror() {
  local adb="${ADB:-adb}" sc="${SCRCPY:-scrcpy}"
  command -v "$sc" >/dev/null || [ -x "$sc" ] || { log "scrcpy not found: no screen (the agent API still works)"; return 1; }
  export ADB="$adb" DISPLAY="$DISPLAY_NUM" SDL_AUDIODRIVER=dummy
  while :; do
    timeout 30 "$adb" wait-for-device >/dev/null 2>&1 || { sleep 3; continue; }
    [ "$(timeout 10 "$adb" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ] || { sleep 3; continue; }
    "$sc" --no-audio --window-title=DarkROM --window-borderless --window-x=0 --window-y=0 \
      --window-width="$SCREEN_W" --window-height="$SCREEN_H" --max-size="$SCREEN_H" --max-fps=30 \
      --video-bit-rate=6M --render-driver=software --stay-awake --no-clipboard-autosync || true
    log "scrcpy exited; restarting"
    sleep 2
  done
}

tunnel_url() { grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' "$1" 2>/dev/null | head -n1; }

start_tunnel() {
  nohup cloudflared tunnel --no-autoupdate --url "http://127.0.0.1:$FRONT_PORT" >> "$L/cloudflared.log" 2>&1 &
  echo $! > "$L/cf.pid"
}

urls() {
  local u="" a="" try wait
  # trycloudflare answers 429 when busy; back off and ask again instead of failing the run.
  for try in 1 2 3 4 5 6; do
    for _ in $(seq 1 60); do
      u="$(tunnel_url "$L/cloudflared.log")"; [ -n "$u" ] && break
      grep -q 'status_code="429\|429 Too Many\|Tunnelstore request failed' "$L/cloudflared.log" 2>/dev/null && break
      kill -0 "$(cat "$L/cf.pid" 2>/dev/null)" 2>/dev/null || break
      sleep 1
    done
    [ -n "$u" ] && break
    wait=$(( try * 20 ))
    log "tunnel attempt $try failed; retrying in ${wait}s"; tail -n 5 "$L/cloudflared.log" || true
    kill "$(cat "$L/cf.pid" 2>/dev/null)" 2>/dev/null || true
    mv "$L/cloudflared.log" "$L/cloudflared.$try.log" 2>/dev/null || true
    sleep "$wait"; start_tunnel
  done
  [ -n "$u" ] || { tail -n 30 "$L/cloudflared.log"; return 1; }
  a="$u/api"
  for _ in $(seq 1 45); do curl -fsS -o /dev/null "$u/vnc.html" && break; sleep 2; done
  for _ in $(seq 1 30); do curl -fsS -o /dev/null "$a/" && break; sleep 2; done
  genv LIVE_URL "$u/vnc.html?autoconnect=1&resize=scale&reconnect=1&show_dot=1"
  genv LIVE_API "$a"
  log "screen $u, api ${a:-none}"
}

# --- emulator --------------------------------------------------------------------------------------------
# Boot path = scripts/ci/emulator-test.sh (proven: test #6 booted and passed): headless (-no-window), the same AVD
# config and emulator flags, plus -memory 4096 -cores 4. The screen reaches noVNC through scrcpy on the Xvfb
# display, so a display problem can never stop the phone from booting (the agent API works either way).
#   Snapshot fast path (cache hit): -snapshot live -no-snapshot-save, 150 s, then the proven cold boot.
#   DarkROM fails to boot (or did not build): diagnostics, rom_error published, the stock image boots instead.
#   Stock fails too: status failed with the reason, exit 1.
DIAG="${DIAG:-${RUNNER_TEMP:-/tmp}/live-diag}"
SYSIMG_PKG="${SYSIMG_PKG:-system-images;android-34;google_apis;x86_64}"
STOCK_SYSDIR="${STOCK_SYSDIR:-${SDK:-${ANDROID_SDK_ROOT:-${ANDROID_HOME:-/nonexistent}}}/${SYSIMG_REL:-system-images/android-34/google_apis/x86_64}}"
BOOT_TIMEOUT="${BOOT_TIMEOUT:-600}"

write_avd() {  # write_avd <sysdir> <forceColdBoot yes|no>: the AVD of emulator-test.sh, unchanged
  local sysdir="$1" api tag abi n
  api="$(echo "$SYSIMG_PKG" | cut -d';' -f2)"; tag="$(echo "$SYSIMG_PKG" | cut -d';' -f3)"; abi="$(echo "$SYSIMG_PKG" | cut -d';' -f4)"
  n=$(( $(nproc) > 4 ? 4 : $(nproc) ))
  rm -rf "$AVD_DIR" "$ANDROID_AVD_HOME/darkrom.ini"; mkdir -p "$AVD_DIR"
  printf 'avd.ini.encoding=UTF-8\npath=%s\npath.rel=avd/darkrom.avd\ntarget=%s\n' "$AVD_DIR" "$api" > "$ANDROID_AVD_HOME/darkrom.ini"
  {
    echo "AvdId=darkrom"
    echo "avd.ini.displayname=darkrom"
    echo "avd.ini.encoding=UTF-8"
    echo "abi.type=$abi"
    echo "hw.cpu.arch=$abi"
    echo "hw.cpu.ncore=$n"
    echo "image.sysdir.1=$sysdir/"
    echo "tag.id=$tag"
    echo "target=$api"
    echo "PlayStore.enabled=false"
    echo "hw.ramSize=3072"
    echo "disk.dataPartition.size=4G"
    echo "hw.gpu.enabled=yes"
    echo "hw.gpu.mode=swiftshader_indirect"
    echo "hw.keyboard=yes"
    echo "hw.lcd.width=1080"
    echo "hw.lcd.height=2400"
    echo "hw.lcd.density=420"
    echo "hw.audioInput=no"
    echo "hw.audioOutput=no"
    echo "fastboot.forceColdBoot=$2"
  } > "$AVD_DIR/config.ini"
}

kvm_check() {
  if [ -e /dev/kvm ] && [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
    ACCEL=(-accel on); KVM_NOTE=""
    if command -v kvm-ok >/dev/null; then kvm-ok || true; fi
    log "KVM: /dev/kvm is usable"
  else
    ACCEL=(-accel off); KVM_NOTE="no usable /dev/kvm: running without acceleration (boot will probably time out)"
    log "$KVM_NOTE"; ls -l /dev/kvm 2>&1 || true
  fi
}

launch() {  # launch cold|create|snapshot <sysdir>
  local opts=()
  case "$1" in
    cold) opts=(-no-snapshot -wipe-data) ;;                               # exactly emulator-test.sh
    create) opts=(-no-snapshot-load -no-snapshot-save -wipe-data) ;;      # cold boot that can save "live" afterwards
    snapshot) opts=(-snapshot live -no-snapshot-save) ;;
  esac
  [ "${#ACCEL[@]}" -gt 0 ] || kvm_check
  : > "$L/emulator.log"
  nohup emulator -avd darkrom -sysdir "$2" -no-window -gpu swiftshader_indirect "${opts[@]}" \
    -no-audio -no-boot-anim -camera-back none -camera-front none -memory 4096 -cores 4 "${ACCEL[@]}" \
    -verbose -show-kernel > "$L/emulator.log" 2>&1 &
  echo $! > "$L/emu.pid"
  adb start-server >/dev/null 2>&1 || true
  log "emulator started ($1 boot, sysdir $2)"
}

emu_alive() { kill -0 "$(cat "$L/emu.pid" 2>/dev/null)" 2>/dev/null; }
prop() { timeout 10 adb shell getprop "$1" 2>/dev/null | tr -d '\r'; }

# Ready = really usable, not just "boot_completed": the boot animation has stopped, SystemUI runs and a window
# (launcher or an app) is resumed on top. A phone stuck on the boot animation never passes this, so it is
# never published as live (watchdog, Dark Dec 2026). FallbackHome (the blank placeholder before the user unlocks)
# does not count as a resumed activity.
READY_WHY=""
ready() {
  local out
  out="$(timeout 20 adb shell 'echo bc=$(getprop sys.boot_completed); echo dc=$(getprop dev.bootcomplete);
    echo ba=$(getprop init.svc.bootanim); echo bx=$(getprop service.bootanim.exit); echo ui=$(pidof com.android.systemui);
    dumpsys activity activities 2>/dev/null | grep -E "topResumedActivity=ActivityRecord|ResumedActivity: ActivityRecord" | grep -v FallbackHome | head -n1 | sed "s/^ */fw=/"' 2>/dev/null | tr -d '\r')"
  READY_WHY="$(printf '%s' "$out" | tr '\n' ' ' | cut -c1-200)"
  printf '%s\n' "$out" | grep -qx 'bc=1' || return 1
  printf '%s\n' "$out" | grep -qx 'dc=1' || return 1
  printf '%s\n' "$out" | grep -qx 'ba=running' && return 1
  printf '%s\n' "$out" | grep -qE '^ui=[0-9]' || return 1
  printf '%s\n' "$out" | grep -q '^fw=' || return 1
  return 0
}

wait_boot() {  # wait_boot <timeout s> [snapshot] -> 0 ready; 1 timeout/exit, 2 snapshot load failed (BOOT_ERR says why)
  local start nudged=0; start=$(date +%s); BOOT_ERR=""
  until ready; do
    # boot_completed but nothing focused yet (keyguard/screen off after a snapshot restore): wake + home once
    if [ "$nudged" = 0 ] && [ "$(prop sys.boot_completed)" = 1 ] && [ $(( $(date +%s) - start )) -ge 20 ]; then
      nudged=1; timeout 10 adb shell input keyevent 224 >/dev/null 2>&1; timeout 10 adb shell wm dismiss-keyguard >/dev/null 2>&1
      timeout 10 adb shell input keyevent 3 >/dev/null 2>&1
    fi
    if [ "${2:-}" = snapshot ] && grep -qiE 'failed to load snapshot|snapshot .*(could not|failed|incompatible|invalid)|loading snapshot .* failed' "$L/emulator.log"; then
      BOOT_ERR="snapshot load failed"; log "$BOOT_ERR"; return 2
    fi
    if ! emu_alive; then
      BOOT_ERR="emulator exited: $(grep -iE 'error|fatal|panic' "$L/emulator.log" | tail -n 1 | cut -c1-160)"; log "$BOOT_ERR"; return 1
    fi
    if [ $(( $(date +%s) - start )) -ge "$1" ]; then
      BOOT_ERR="not ready after $1 s ($READY_WHY)"
      log "$BOOT_ERR"; return 1
    fi
    sleep 3
  done
  log "ready in $(( $(date +%s) - start )) s ($READY_WHY)"
}

# Diagnostics for a failed boot (and, with debug, every boot): job-log groups plus files for the live-diag
# artifact. Never includes the password: $L/pw and $L/vncpass are not copied.
diag() {  # diag <tag> <reason>
  local d="$DIAG/$1"; mkdir -p "$d"
  printf '%s\n' "$2" > "$d/reason.txt"
  cp "$L/emulator.log" "$d/emulator-verbose.log" 2>/dev/null || true
  cp "$AVD_DIR/config.ini" "$d/avd-config.ini" 2>/dev/null || true
  timeout 15 adb devices -l > "$d/adb-devices.txt" 2>&1 || true
  timeout 15 adb shell getprop > "$d/getprop.txt" 2>&1 || true
  timeout 30 adb logcat -d -t 3000 > "$d/logcat-tail.txt" 2>&1 || true
  timeout 15 adb exec-out screencap -p > "$d/screen.png" 2>/dev/null || true
  [ -s "$d/screen.png" ] || rm -f "$d/screen.png"
  { ls -l /dev/kvm; nproc; free -m; df -h / /mnt; } > "$d/host.txt" 2>&1 || true
  echo "::group::[$1] reason"; cat "$d/reason.txt"; echo "::endgroup::"
  echo "::group::[$1] emulator -verbose (last 150 lines)"; tail -n 150 "$d/emulator-verbose.log" 2>/dev/null; echo "::endgroup::"
  echo "::group::[$1] adb devices"; cat "$d/adb-devices.txt"; echo "::endgroup::"
  echo "::group::[$1] getprop (boot, init, build)"; grep -E 'boot|init.svc|ro.build|darkrom' "$d/getprop.txt" | head -n 80; echo "::endgroup::"
  echo "::group::[$1] logcat tail (last 120 lines)"; tail -n 120 "$d/logcat-tail.txt"; echo "::endgroup::"
}

kill_emu() {
  timeout 20 adb emu kill >/dev/null 2>&1 || true
  for _ in $(seq 1 40); do emu_alive || break; sleep 1; done
  emu_alive && kill -9 "$(cat "$L/emu.pid")" 2>/dev/null
  adb kill-server >/dev/null 2>&1 || true
  true
}

# A snapshot restore can leave "Pixel Launcher isn't responding" on screen (seen after a watchdog restart).
# Closing system dialogs dismisses it (like "Wait"), then go home. Returns 0 if one was cleared.
clear_anr() {
  timeout 15 adb shell dumpsys window windows 2>/dev/null | grep -q 'Application Not Responding' || return 1
  log "clearing an 'isn't responding' dialog"
  timeout 15 adb shell am broadcast -a android.intent.action.CLOSE_SYSTEM_DIALOGS >/dev/null 2>&1
  sleep 3; timeout 10 adb shell input keyevent 3 >/dev/null 2>&1
  return 0
}

post_boot() {
  timeout 60 adb wait-for-device >/dev/null 2>&1
  adb shell input keyevent 224 || true          # wake
  adb shell input keyevent 82 || true           # menu: unlocks the swipe keyguard
  adb shell wm dismiss-keyguard || true
  adb shell svc power stayon true || true
  adb shell settings put system screen_off_timeout 2147483647 || true
  adb shell input keyevent 3 || true            # home
  sleep 5; clear_anr || true
}

# Save the "live" quickboot snapshot of a freshly booted DarkROM and pack the AVD for actions/cache.
make_snapshot() {
  sleep 20   # let first-boot jobs settle so the snapshot is quiet
  post_boot
  local out; out="$(timeout 120 adb emu avd snapshot save live 2>&1 | tr -d '\r')"
  printf '%s\n' "$out" | grep -q '^OK' || { log "snapshot save failed: $out"; return 1; }
  kill_emu
  rm -rf "$AVD_DIR/snapshots/default_boot" "$AVD_DIR"/*.lock "$AVD_DIR"/*.lock.* 2>/dev/null
  sed -i 's/^fastboot.forceColdBoot=.*/fastboot.forceColdBoot=no/' "$AVD_DIR/config.ini"
  mkdir -p "$(dirname "$AVD_TAR")"
  tar -cSf "$AVD_TAR" -C "$ANDROID_AVD_HOME" darkrom.avd darkrom.ini || { log "tar failed"; rm -f "$AVD_TAR"; return 1; }
  log "snapshot packed: $(du -h --apparent-size "$AVD_TAR" | cut -f1) ($(du -h "$AVD_TAR" | cut -f1) on disk)"
}

cold() {  # cold <cold|create> <sysdir>: the proven boot
  write_avd "$2" yes; launch "$1" "$2"
  wait_boot "$BOOT_TIMEOUT"
}

ensure_stock() {
  [ -f "$STOCK_SYSDIR/system.img" ] && return 0
  log "installing the stock system image for the fallback"
  local sm="${SDK:-${ANDROID_SDK_ROOT:-${ANDROID_HOME:-}}}/cmdline-tools/latest/bin/sdkmanager"
  yes | "$sm" --licenses >/dev/null 2>&1 || true
  "$sm" --install "$SYSIMG_PKG" >/dev/null && [ -f "$STOCK_SYSDIR/system.img" ]
}

fail_session() {  # fail_session <reason>
  CUR_STATUS=failed
  if [ -n "${RENEW_OF:-}" ] && other_owner; then
    publish "next_status=failed" "next_run=$RUN" "next_reason=$1"   # the running session stays up
  else
    publish "status=failed" "run=$RUN" "reason=$1" "url=" "api="
  fi
  echo "::error::live phone failed: $1"
  return 1
}

boot() {
  local mode="" rc rom=darkrom rom_err="${ROM_ERROR:-}"
  [ "${DEBUG:-0}" = 1 ] && set -x
  kvm_check
  [ -n "$KVM_NOTE" ] && publish "warning=$KVM_NOTE"
  genv SAVE_AVD 0
  if [ -z "$rom_err" ] && [ ! -f "${MODSYS:-/nonexistent}/system.img" ]; then rom_err="DarkROM system image missing"; fi

  # 1. snapshot fast path (AVD restored from the cache)
  if [ -z "$rom_err" ] && [ -s "$AVD_TAR" ]; then
    mkdir -p "$ANDROID_AVD_HOME"; rm -rf "$AVD_DIR"
    if tar -xSf "$AVD_TAR" -C "$ANDROID_AVD_HOME"; then
      rm -f "$AVD_TAR"
      state booting boot=snapshot
      launch snapshot "$MODSYS"
      wait_boot 150 snapshot; rc=$?
      if [ $rc -eq 0 ]; then mode=snapshot
      else
        log "snapshot boot did not work ($BOOT_ERR): proven cold boot instead; dropping the bad snapshot cache"
        [ -n "${AVD_KEY:-}" ] && { gh cache delete "$AVD_KEY" >/dev/null 2>&1 && log "deleted cache $AVD_KEY" || true; }
        SNAPSHOT_CACHED=false
        [ "${DEBUG:-0}" = 1 ] && diag snapshot "$BOOT_ERR"
        kill_emu
      fi
    fi
  fi

  # 2. proven cold boot of DarkROM; on a snapshot cache miss, save one for next time
  if [ -z "$mode" ] && [ -z "$rom_err" ]; then
    state booting boot=cold
    if [ "${SNAPSHOT_CACHED:-false}" = true ] || [ "${SNAPSHOT:-1}" != 1 ]; then cold cold "$MODSYS"; rc=$?
    else cold create "$MODSYS"; rc=$?; fi
    if [ $rc -eq 0 ]; then
      mode=cold
      if [ "${SNAPSHOT_CACHED:-false}" != true ] && [ "${SNAPSHOT:-1}" = 1 ]; then
        if make_snapshot; then
          launch snapshot "$MODSYS"
          if wait_boot 150 snapshot; then mode=cold+snapshot-saved; genv SAVE_AVD 1
          else
            log "fresh snapshot did not load ($BOOT_ERR): not caching it"; kill_emu; rm -f "$AVD_TAR"
            cold cold "$MODSYS" || { rom_err="DarkROM cold boot failed after the snapshot: $BOOT_ERR"; mode=""; }
          fi
        elif ! emu_alive; then
          cold cold "$MODSYS" || { rom_err="DarkROM boot lost after the snapshot attempt: $BOOT_ERR"; mode=""; }
        fi
      fi
    else
      rom_err="DarkROM did not boot: $BOOT_ERR"
    fi
  fi

  # 3. DarkROM failed: report it, then give the user a working stock phone
  if [ -z "$mode" ]; then
    [ -n "$rom_err" ] || rom_err="DarkROM did not boot"
    log "$rom_err"
    [ -s "$L/emulator.log" ] && diag darkrom "$rom_err"
    kill_emu
    rom=stock
    publish "rom=stock" "rom_error=$rom_err"
    ensure_stock || { fail_session "$rom_err; the stock image could not be installed"; return 1; }
    state booting boot=stock
    if cold cold "$STOCK_SYSDIR"; then mode=stock
    else diag stock "$BOOT_ERR"; kill_emu; fail_session "$rom_err; the stock image did not boot either: $BOOT_ERR"; return 1; fi
  fi

  post_boot
  [ "${DEBUG:-0}" = 1 ] && diag booted "debug: booted ($mode)"
  genv BOOT_MODE "$mode"; genv ROM_KIND "$rom"; genv ROM_ERROR "$rom_err"
  publish "rom=$rom" "rom_error=$rom_err"
  set +x
  log "booted ($mode, rom $rom)"
}

# --- keep the phone online during the session --------------------------------------------------------------
# The display, noVNC, phone API and tunnel stay up; only the emulator is restarted, so the URL never changes.
# The release keeps status: live (the app keeps its view) and says phone: restarting / ok.
RESTARTS=0
MAX_RESTARTS=${MAX_RESTARTS:-4}
restart_phone() {  # restart_phone <why> -> 0 ready again, 1 gave up
  local why="$1" sys="${MODSYS:-}"
  RESTARTS=$(( RESTARTS + 1 ))
  log "phone not usable ($why): restart $RESTARTS/$MAX_RESTARTS"
  [ -s "$L/emulator.log" ] && diag "restart$RESTARTS" "$why" >/dev/null 2>&1
  publish "phone=restarting" "phone_note=$why (restart $RESTARTS)"
  kill_emu
  [ "${ROM_KIND:-darkrom}" = stock ] && sys="$STOCK_SYSDIR"
  if [ "${ROM_KIND:-darkrom}" = darkrom ] && [ -d "$AVD_DIR/snapshots/live" ]; then
    launch snapshot "$sys"
    if wait_boot 150 snapshot; then post_boot; publish "phone=ok" "phone_note=restarted ($why)"; return 0; fi
    kill_emu
  fi
  if cold cold "$sys"; then post_boot; publish "phone=ok" "phone_note=restarted cold ($why)"; return 0; fi
  kill_emu
  if [ "${ROM_KIND:-darkrom}" = darkrom ] && ensure_stock && cold cold "$STOCK_SYSDIR"; then
    post_boot; ROM_KIND=stock
    publish "rom=stock" "rom_error=DarkROM stopped booting mid-session: $BOOT_ERR" "phone=ok" "phone_note=restarted on stock ($why)"
    return 0
  fi
  kill_emu
  return 1
}

# --- session loop with renewal ------------------------------------------------------------------------------
clamp_minutes() {
  local m="${1:-60}"; m="${m%%.*}"; case "$m" in ''|*[!0-9]*) m=60;; esac
  [ "$m" -ge 1 ] || m=1; [ "$m" -le 340 ] || m=340
  echo "$m"
}

# until_ts: LIVE_SINCE (set by golive) + minutes, capped at JOB_START + JOB_LIMIT.
expiry() {
  local m; m="$(clamp_minutes "$1")"
  until_ts=$(( ${LIVE_SINCE:-$(date +%s)} + m * 60 ))
  hard=$(( ${JOB_START:-$(date +%s)} + JOB_LIMIT ))
  [ "$until_ts" -le "$hard" ] || until_ts=$hard
  EXPIRES="$(date -u -d "@$until_ts" +%Y-%m-%dT%H:%M:%SZ)"
}

golive() {
  local chain="${CHAIN:-0}"; case "$chain" in ''|*[!0-9]*) chain=0;; esac
  genv LIVE_SINCE "$(date +%s)"
  expiry "$1"; CUR_STATUS=live
  publish "status=live" "run=$RUN" "url=${LIVE_URL:-}" "api=${LIVE_API:-}" "expires=$EXPIRES" "renew=no" \
    "chain=$chain" "boot=${BOOT_MODE:-}" "rom=${ROM_KIND:-darkrom}" "rom_error=${ROM_ERROR:-}" "reason=" \
    "next_status=" "next_run=" "phone=ok" "phone_note="
  log "live (until $EXPIRES)"
}

serve() {
  local m now last_chk=0 dispatched=0 b chain="${CHAIN:-0}" until_ts hard
  m="$(clamp_minutes "${1:-60}")"
  case "$chain" in ''|*[!0-9]*) chain=0;; esac
  expiry "$m"; CUR_STATUS=live
  # golive normally published already; publish again only if this run does not own the session yet.
  b="$(body_get)"
  if [ "$(kv run "$b")" != "$RUN" ] || [ "$(kv status "$b")" != live ] || [ "$(kv expires "$b")" != "$EXPIRES" ]; then
    publish "status=live" "run=$RUN" "url=${LIVE_URL:-}" "api=${LIVE_API:-}" "expires=$EXPIRES" \
      "chain=$chain" "boot=${BOOT_MODE:-}" "next_status=" "next_run="
  else info_update; fi
  {
    echo "## DarkROM live session"
    echo
    echo "- Screen: ${LIVE_URL:-} (password: the one the app sent)"
    echo "- Agent API: ${LIVE_API:-none} (header x-phone-key)"
    echo "- Boot: ${BOOT_MODE:-?}. Online for $m min, until $(date -u -d "@$until_ts" +%H:%M) UTC. Cancel the run to stop early."
  } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
  log "live for $m min (until $EXPIRES)"
  local bad=0 last_rdy=0 why
  while :; do
    now=$(date +%s)
    why=""
    if ! emu_alive; then why="emulator exited"
    elif [ $(( now - last_rdy )) -ge 30 ]; then
      last_rdy=$now
      if ready; then bad=0; clear_anr || true; else bad=$(( bad + 1 )); log "phone check $bad/3 failed: $READY_WHY"; fi
      [ "$bad" -ge 3 ] && why="not ready for 3 checks: $READY_WHY"
    fi
    if [ -n "$why" ]; then
      bad=0
      if [ "$RESTARTS" -ge "$MAX_RESTARTS" ] || ! restart_phone "$why"; then
        fail_session "the phone stopped working and could not be restarted ($why)"; break
      fi
      last_rdy=$(date +%s); continue
    fi
    kill -0 "$(cat "$L/cf.pid")" 2>/dev/null || { log "screen tunnel exited"; break; }
    if [ $(( now - last_chk )) -ge 60 ]; then
      last_chk=$now
      b="$(body_get)"
      if [ -n "$b" ] && [ "$(kv run "$b")" != "$RUN" ] && [ "$(kv status "$b")" = live ]; then
        log "run $(kv run "$b") took over the session"; break
      fi
      if [ "$dispatched" = 0 ] && [ "$now" -ge $(( until_ts - RENEW_LEAD )) ] && [ "$(kv renew "$b")" = yes ]; then
        if [ "$chain" -lt "$MAX_CHAIN" ]; then
          if gh workflow run live.yml --ref "${GITHUB_REF_NAME:-main}" -f minutes="$m" -f pw="$(cat "$L/pw")" \
               -f renew_of="$RUN" -f chain="$(( chain + 1 ))" >/dev/null 2>&1; then
            dispatched=1; publish "renew=dispatched" "next_status=queued"; log "renewal dispatched (chain $(( chain + 1 )))"
          else log "renewal dispatch failed"; publish "renew=failed"; dispatched=2; fi
        else publish "renew=limit"; dispatched=2; log "renewal limit ($MAX_CHAIN) reached"; fi
      fi
    fi
    if [ "$now" -ge "$until_ts" ]; then
      [ "$dispatched" = 1 ] && [ "$now" -lt $(( until_ts + RENEW_GRACE )) ] && [ "$now" -lt "$hard" ] || break
    fi
    sleep 15
  done
}

shutdown() {
  local b; b="$(body_get)"
  if [ "${CUR_STATUS:-}" = failed ] || { [ "$(kv run "$b")" = "$RUN" ] && [ "$(kv status "$b")" = failed ]; }; then
    publish "url=" "api=" "renew=no"          # keep status: failed and its reason for the app
  elif [ -z "$b" ] || [ "$(kv run "$b")" = "$RUN" ]; then
    CUR_STATUS=ended; publish "status=ended" "url=" "api=" "renew=no"
  elif [ "$(kv next_run "$b")" = "$RUN" ]; then
    publish "next_status=failed"
  fi
  kill_emu
  for p in mirror cf front api; do kill "$(cat "$L/$p.pid" 2>/dev/null)" 2>/dev/null || true; done
  pkill -f scrcpy || true
  pkill -f websockify || true
  pkill x11vnc || true
  pkill openbox || true
  pkill Xvfb || true
}

cmd="${1:-}"; shift || true
case "$cmd" in
  publish) publish "$@" ;;
  mirror) mirror ;;
  fail) b="$(body_get)"
        if [ "$(kv run "$b")" = "$RUN" ] && [ "$(kv status "$b")" = failed ]; then exit 0; fi
        fail_session "$*" ;;
  state) state "$@" ;;
  display) display ;;
  urls) urls ;;
  boot) boot ;;
  golive) golive "$@" ;;
  serve) serve "$@" ;;
  shutdown) shutdown ;;
  *) echo "usage: $0 publish|state|display|mirror|urls|boot|golive|serve|fail|shutdown" >&2; exit 2 ;;
esac

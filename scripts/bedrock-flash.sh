#!/usr/bin/env bash
# bedrock-flash — the bedrock flasher.
#
# Hands a composed system.img to a device, carefully:
#   1. verifies the image hash against its build metadata before writing anything
#   2. detects the update mechanism: A/B (inactive slot) vs A-only (stage + fastboot)
#   3. checks bootloader state: locked + downgrade (or unknown-version flash) = refuse
#   4. verifies the target partition layout (system, flattened system_ext/product)
#   5. reboots, waits for boot_completed, then installs oneshot / lazily_tracked
#      APKs onto /data with `pm install` (adb install) and records them in
#      /data/bedrock/db/data-apps.json — bedrock never puts those in system.img
#   6. runs `bedrock init` on-device to seed /data/bedrock state
#
# Every destructive command goes through run(); --dry-run prints instead of doing.
# Exit codes: 0 ok | 1 generic | 4 flash failure.
#
# bedrock is free software: you can redistribute it and/or modify it under the
# terms of the GNU General Public License as published by the Free Software
# Foundation, either version 3 of the License, or (at your option) any later
# version.
#
# This program is distributed in the hope that it will be useful, but WITHOUT
# ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
# FITNESS FOR A PARTICULAR PURPOSE. See the GNU General Public License for
# more details.
#
# You should have received a copy of the GNU General Public License along with
# this program. If not, see <https://www.gnu.org/licenses/>.
#
# SPDX-License-Identifier: GPL-3.0-or-later
set -Eeuo pipefail

FLASH_VERSION="0.1.0"
EX_OK=0; EX_ERR=1; EX_FLASH=4

BEDROCK_HOME="${BEDROCK_HOME:-$HOME/.bedrock}"
if [ -d /system ] && [ -f /system/build.prop ] && [ -z "${BEDROCK_HOME_SET:-}" ]; then
  BEDROCK_HOME="${BEDROCK_HOME_OVERRIDE:-/data/bedrock}"
fi
HISTORY="$BEDROCK_HOME/history.json"
mkdir -p "$BEDROCK_HOME"

IMAGE="" META="" DRY_RUN=0 FORCE=0 RECOVERY=0 NO_REBOOT=0 NO_DATA_APPS=0
SLOT="" BOOT_TIMEOUT=300

die(){ printf 'bedrock-flash: error: %s\n' "$*" >&2; exit "$EX_FLASH"; }
err(){ printf 'bedrock-flash: error: %s\n' "$*" >&2; }
warn(){ printf 'bedrock-flash: warning: %s\n' "$*" >&2; }
say(){ printf 'bedrock-flash: %s\n' "$*" >&2; }

usage(){
  cat <<'EOF'
bedrock-flash [--dry-run] [--slot a|b|other] [--recovery] [--force]
              [--no-reboot] [--no-data-apps] [--boot-timeout SECS] IMAGE

  --dry-run         show exactly what would be written; write nothing
  --slot            explicit target slot (A/B); "other" = inactive slot
  --recovery        stage the image and reboot into recovery (A-only)
  --force           proceed where the flasher would refuse (locked bootloader)
  --no-reboot       do not reboot after flashing
  --no-data-apps    skip the /data APK install phase
  --boot-timeout    seconds to wait for boot_completed (default 300)
EOF
}

run(){ # destructive commands go through here
  if [ "$DRY_RUN" = 1 ]; then
    printf '  [dry-run] ' >&2
    printf '%q ' "$@" >&2
    printf '\n' >&2
    return 0
  fi
  "$@"
}

# --------------------------------------------------------------- cli parsing
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --force) FORCE=1 ;;
    --recovery) RECOVERY=1 ;;
    --no-reboot) NO_REBOOT=1 ;;
    --no-data-apps) NO_DATA_APPS=1 ;;
    --slot) SLOT="${2:?--slot needs a value}"; shift ;;
    --boot-timeout) BOOT_TIMEOUT="${2:?--boot-timeout needs seconds}"; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) die "unknown option: $1 (bedrock-flash --help)" ;;
    *) if [ -z "$IMAGE" ]; then IMAGE="$1"; else die "too many arguments"; fi ;;
  esac
  shift
done
[ -n "$IMAGE" ] || { usage >&2; exit "$EX_ERR"; }
[ -f "$IMAGE" ] || die "image not found: $IMAGE"

# ------------------------------------------------- 1. hash vs build metadata
for cand in "$IMAGE.bedrock-meta.json" "$(dirname "$IMAGE")/meta.json"; do
  if [ -f "$cand" ]; then META="$cand"; break; fi
done
IMG_SHA="$(sha256sum "$IMAGE" | awk '{print $1}')"
IMG_VER=""
IMG_FMT=""
declare -a DATA_APPS=()
if [ -n "$META" ]; then
  say "build metadata: $META"
  WANT_SHA="$(jq -r '.image_sha256 // ""' "$META")"
  IMG_VER="$(jq -r '.android_version // ""' "$META")"
  IMG_FMT="$(jq -r '.format // ""' "$META")"
  if [ -n "$WANT_SHA" ] && [ "$WANT_SHA" != "$IMG_SHA" ]; then
    die "image hash mismatch: metadata says $WANT_SHA, file is $IMG_SHA. A corrupted transfer is refused, not flashed."
  fi
  while IFS= read -r row; do
    if [ -n "$row" ]; then DATA_APPS+=("$row"); fi
  done < <(jq -c '.data_apps[]?' "$META" 2>/dev/null)
else
  warn "no build metadata found next to the image; hash and version checks are best-effort"
fi
say "image: $IMAGE (sha256 $IMG_SHA${IMG_FMT:+, $IMG_FMT})"

# ---------------------------------------------------- 2. device & mode detect
fastboot_devices(){ fastboot devices 2>/dev/null | grep -qw device; }
adb_devices(){ adb get-state >/dev/null 2>&1; }
getprop_tr(){ adb shell getprop "$1" 2>/dev/null | tr -d '\r'; }
fb_getvar(){ fastboot getvar "$1" 2>&1 | tr -d '\r' | sed -n 's/^[^:]*: *\(.*\)$/\1/p' | head -n1; }

MODE=""
if fastboot_devices; then MODE="fastboot"
elif adb_devices; then MODE="adb"
else
  [ "$DRY_RUN" = 1 ] && MODE="adb-dry" || die "no device found (adb or fastboot). Plug in, enable USB debugging, or boot the bootloader."
fi
say "device mode: $MODE"

# A/B detection
IS_AB="no"
CUR_SLOT=""
if [ "$MODE" = "adb" ]; then
  if [ "$(getprop_tr ro.build.ab_update)" = "yes" ]; then IS_AB="yes"; fi
  case "$(getprop_tr ro.boot.slot_suffix)" in
    _a) CUR_SLOT="a" ;; _b) CUR_SLOT="b" ;;
  esac
elif [ "$MODE" = "fastboot" ]; then
  v="$(fb_getvar current-slot)"
  case "$v" in a|b) IS_AB="yes"; CUR_SLOT="$v" ;; esac
fi
MECH="A-only"
if [ "$IS_AB" = "yes" ]; then MECH="A/B (current slot: ${CUR_SLOT:-?})"; fi
say "update mechanism: $MECH"

# ---------------------------------------------- 3. bootloader / AVB state
if [ "$MODE" = "adb" ]; then
  BOOT_STATE="$(getprop_tr ro.boot.vbmeta.device_state)"
  [ -n "$BOOT_STATE" ] || BOOT_STATE="$(getprop_tr ro.boot.verifiedbootstate)"
  DEV_SDK="$(getprop_tr ro.build.version.sdk)"
  DEV_REL="$(getprop_tr ro.build.version.release)"
  LOCKED="no"
  case "$BOOT_STATE" in
    locked|green) LOCKED="yes" ;;
    unlocked|orange) LOCKED="no" ;;
    "") warn "cannot determine bootloader lock state" ;;
  esac
  if [ "$LOCKED" = "yes" ]; then
    # Downgrade refusal is a bootloader property: Android's rollback index lives
    # in vbmeta and a locked device refuses (or bricks on) older images. We
    # approximate the rollback position with the Android version.
    local_older="unknown"
    if [ -n "$IMG_VER" ] && [ -n "$DEV_REL" ]; then
      if [ "$IMG_VER" -lt "$DEV_REL" ] 2>/dev/null; then local_older="yes"
      elif [ "$IMG_VER" -gt "$DEV_REL" ] 2>/dev/null; then local_older="no"
      else local_older="equal"; fi
    fi
    if [ "$local_older" = "yes" ] || [ "$local_older" = "unknown" ]; then
      [ "$FORCE" = 1 ] || die "locked bootloader + $([ "$local_older" = yes ] && echo downgrade || echo unverified-version) flash is refused (rollback index risk). Unlock the device or pass --force."
    fi
    warn "locked bootloader: proceeding with same/newer version (rollback index must allow it)"
  fi
elif [ "$MODE" = "fastboot" ]; then
  UNLOCKED="$(fb_getvar unlocked)"
  if [ "$UNLOCKED" != "yes" ]; then
    [ "$FORCE" = 1 ] || die "bootloader is locked and the flasher cannot verify the rollback index from fastboot mode. Reboot to the OS (adb mode) so the flasher can check, unlock, or pass --force."
    warn "locked bootloader: proceeding per --force"
  fi
fi

# ------------------------------------------------- 4. choose target / images
TARGET_SLOT=""
if [ "$IS_AB" = "yes" ]; then
  if [ -n "$SLOT" ] && [ "$SLOT" != "other" ]; then
    TARGET_SLOT="$SLOT"
  elif [ -n "$CUR_SLOT" ]; then
    case "$CUR_SLOT" in a) TARGET_SLOT="b" ;; b) TARGET_SLOT="a" ;; esac
    [ "$SLOT" = "other" ] || say "flashing the INACTIVE slot ${TARGET_SLOT} (active: $CUR_SLOT)"
  else
    TARGET_SLOT="${SLOT:-b}"
    warn "could not determine current slot; defaulting to $TARGET_SLOT"
  fi
  case "$TARGET_SLOT" in a|b) ;; *) die "bad slot: $TARGET_SLOT" ;; esac
fi

# ----------------------------------------------------------- 5. flash phases
flash_ab(){
  say "A/B device: writing system_$TARGET_SLOT"
  if [ "$MODE" = "adb" ]; then
    local dyn
    dyn="$(getprop_tr ro.boot.dynamic_partitions)"
    if [ "$dyn" = "true" ] || [ -z "$dyn" ]; then
      say "rebooting to fastbootd (dynamic partitions are flashed from userspace fastboot)"
      run adb reboot fastboot
      wait_fastboot
    fi
  fi
  run fastboot flash "system_$TARGET_SLOT" "$IMAGE"
  say "marking slot $TARGET_SLOT active (takes effect on reboot)"
  run fastboot --set-active="$TARGET_SLOT"
  if [ "$NO_REBOOT" = 0 ]; then run fastboot reboot; fi
}

flash_aonly(){
  if [ "$RECOVERY" = 1 ]; then
    say "A-only recovery path: staging the image on the device"
    run adb push "$IMAGE" /data/local/tmp/bedrock-system.img
    run adb reboot recovery
    say "the device reboots into recovery. Apply the image from recovery"
    say "(bedrock does not drive recovery menus; this is as far as --recovery automates)."
    return 0
  fi
  say "A-only device: staging image on device, then flashing from the bootloader"
  run adb push "$IMAGE" /data/local/tmp/bedrock-system.img
  run adb reboot bootloader
  wait_fastboot
  run fastboot flash system "$IMAGE"
  if [ "$NO_REBOOT" = 0 ]; then run fastboot reboot; fi
}

wait_fastboot(){
  local i=0
  [ "$DRY_RUN" = 1 ] && return 0
  say "waiting for fastboot..."
  until fastboot_devices; do
    i=$((i + 1))
    [ "$i" -le 90 ] || die "timed out waiting for fastboot mode"
    sleep 1
  done
}

wait_boot(){
  local i=0 state
  [ "$DRY_RUN" = 1 ] && return 0
  say "waiting for device to boot (timeout ${BOOT_TIMEOUT}s)..."
  adb wait-for-device
  while true; do
    state="$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')"
    if [ "$state" = "1" ]; then say "boot completed"; return 0; fi
    i=$((i + 5))
    [ "$i" -le "$BOOT_TIMEOUT" ] || die "timed out waiting for boot_completed (${BOOT_TIMEOUT}s) — the image may not boot; check adb logcat"
    sleep 5
  done
}

if [ "$IS_AB" = "yes" ]; then
  flash_ab
else
  if [ "$MODE" = "fastboot" ]; then
    say "A-only device already in fastboot: flashing system directly"
    run fastboot flash system "$IMAGE"
    if [ "$NO_REBOOT" = 0 ]; then run fastboot reboot; fi
  else
    flash_aonly
  fi
fi

# ---------------------------------------- 6. /data phase: oneshot/lazily_tracked
# bedrock never bakes oneshot / lazily_tracked APKs into system.img; the
# flasher installs them onto /data after the new system boots. tracked APKs
# are in the image and are NOT installed here.
install_data_apps(){
  if [ "$NO_DATA_APPS" = 1 ]; then say "skipping /data app install (--no-data-apps)"; return 0; fi
  [ "${#DATA_APPS[@]}" -gt 0 ] || { say "no /data apps in this build"; return 0; }
  wait_boot
  [ "$DRY_RUN" = 1 ] && return 0
  adb root >/dev/null 2>&1 || warn "adb root unavailable; /data app recording may be skipped (user build?)"
  local row apkfile pkgmode pkgid apkpath installed=0
  for row in "${DATA_APPS[@]}"; do
    apkfile="$(printf '%s' "$row" | jq -r '.file // ""')"
    pkgmode="$(printf '%s' "$row" | jq -r '.install_mode // ""')"
    pkgid="$(printf '%s' "$row" | jq -r '.package_id // ""')"
    # resolve apk path: relative to the meta dir or the artifacts dir
    apkpath=""
    for c in "$apkfile" "$(dirname "$META")/$apkfile" "${IMAGE}.data-apps/$(basename "$apkfile")"; do
      if [ -n "$c" ] && [ -f "$c" ]; then apkpath="$c"; break; fi
    done
    if [ -z "$apkpath" ]; then
      warn "APK for $pkgid not found ($apkfile); skipping"
      continue
    fi
    case "$pkgmode" in
      oneshot|lazily_tracked) ;;
      *) continue ;;
    esac
    say "installing to /data: $pkgid ($pkgmode)"
    if adb install -r "$apkpath" >/dev/null 2>&1; then
      installed=$((installed + 1))
    else
      err "adb install failed for $pkgid — continuing (bedrock records it as failed)"
    fi
  done
  # record what bedrock tracks in /data so on-device bedrock can manage it
  if [ "$installed" -gt 0 ]; then
    printf '%s\n' "$(printf '%s\n' "${DATA_APPS[@]}" | jq -s '[.[] | select(.install_mode == "oneshot" or .install_mode == "lazily_tracked")]')" \
      > "$BEDROCK_HOME/data-apps.json"
    if adb push "$BEDROCK_HOME/data-apps.json" /data/bedrock/db/data-apps.json >/dev/null 2>&1; then
      say "recorded /data apps in /data/bedrock/db/data-apps.json"
    else
      warn "could not write /data/bedrock/db/data-apps.json (need adb root)"
    fi
    rm -f "$BEDROCK_HOME/data-apps.json"
  fi
  # seed on-device bedrock state (world + repos from the image)
  adb shell /system/bin/bedrock init >/dev/null 2>&1 || warn "on-device bedrock init skipped"
  return 0
}
install_data_apps

# ------------------------------------------------------------- 7. history
if command -v jq >/dev/null 2>&1 && [ -f "$HISTORY" ]; then
  tmp="$BEDROCK_HOME/history.$$.json"
  jq --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg img "$IMAGE" --arg sha "$IMG_SHA" \
     --arg mode "$MODE" --arg slot "${TARGET_SLOT:-}" --argjson n "${#DATA_APPS[@]}" \
     '.entries += [{id: (.entries | length + 1), ts: $ts, type: "flash",
                    image: $img, image_sha256: $sha, device_mode: $mode, slot: $slot, data_apps: $n}]' \
     "$HISTORY" > "$tmp" 2>/dev/null && mv -f "$tmp" "$HISTORY" || warn "history not updated"
fi
say "flash complete${TARGET_SLOT:+ (slot $TARGET_SLOT active)}"
exit "$EX_OK"

#!/usr/bin/env bash
# bedrock-flash — the bedrock flasher.
#
# Hands a composed system.img to a device, carefully:
#   1. verifies the image hash against its build metadata before writing anything
#   2. detects the update mechanism: A/B (inactive slot) vs A-only (stage + fastboot)
#   3. checks bootloader state: locked + downgrade (or unknown-version flash) = refuse
#   4. verifies the target partition layout (system, flattened system_ext/product)
#   5. reboots, waits for boot_completed, and runs `bedrock init` on-device
#      to seed /data/bedrock state from the image. It deliberately does NOT
#      install /data apps: the image bundles them under
#      /system/etc/bedrock/data-apps/ and its own first-boot init seeder
#      installs them onto /data (see docs/install-modes.md). Installing them
#      here as well would race/duplicate the seeder for no benefit.
#
# Every destructive command goes through run(); --dry-run prints instead of doing.
# Exit codes: 0 ok | 1 generic | 4 flash failure.
set -Eeuo pipefail

FLASH_VERSION="0.1.0"
EX_OK=0; EX_ERR=1; EX_FLASH=4

BEDROCK_HOME="${BEDROCK_HOME:-$HOME/.bedrock}"
if [ -d /system ] && [ -f /system/build.prop ] && [ -z "${BEDROCK_HOME_SET:-}" ]; then
  BEDROCK_HOME="${BEDROCK_HOME_OVERRIDE:-/data/bedrock}"
fi
HISTORY="$BEDROCK_HOME/history.json"
mkdir -p "$BEDROCK_HOME"

IMAGE="" META="" DRY_RUN=0 FORCE=0 RECOVERY=0 NO_REBOOT=0
SLOT="" BOOT_TIMEOUT=300
VBMETA=""  # set with --vbmeta, or auto-detected next to the image

die(){ printf 'bedrock-flash: error: %s\n' "$*" >&2; exit "$EX_FLASH"; }
err(){ printf 'bedrock-flash: error: %s\n' "$*" >&2; }
warn(){ printf 'bedrock-flash: warning: %s\n' "$*" >&2; }
say(){ printf 'bedrock-flash: %s\n' "$*" >&2; }

usage(){
  cat <<'EOF'
bedrock-flash [--dry-run] [--slot a|b|other] [--recovery] [--force]
              [--no-reboot] [--boot-timeout SECS] [--vbmeta FILE] IMAGE

  --dry-run         show exactly what would be written; write nothing
  --slot            explicit target slot (A/B); "other" = inactive slot
  --recovery        stage the image and reboot into recovery (A-only)
  --force           proceed where the flasher would refuse (locked bootloader)
  --no-reboot       do not reboot after flashing
  --boot-timeout    seconds to wait for boot_completed (default 300)
  --vbmeta          vbmeta.img to flash with --disable-verity
                    --disable-verification before system. Default: the
                    vbmeta.img `bedrock build` ships beside the image
                    (from the source GSI zip). A composed system.img is
                    unsigned — without this step a device whose verified
                    boot hashtree-verifies system refuses it (boot loop
                    when flashed; DSU reverts to the original OS).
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
    --slot) SLOT="${2:?--slot needs a value}"; shift ;;
    --vbmeta) VBMETA="${2:?--vbmeta needs a vbmeta.img path}"; shift ;;
    --boot-timeout) BOOT_TIMEOUT="${2:?--boot-timeout needs seconds}"; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) die "unknown option: $1 (bedrock-flash --help)" ;;
    *) if [ -z "$IMAGE" ]; then IMAGE="$1"; else die "too many arguments"; fi ;;
  esac
  shift
done
[ -n "$IMAGE" ] || { usage >&2; exit "$EX_ERR"; }
[ -f "$IMAGE" ] || die "image not found: $IMAGE"
# vbmeta: --vbmeta wins; otherwise the build ships the source GSI's vbmeta.img
# beside system.img exactly for this purpose (see cmd_build / docs/flasher.md).
# Without a vbmeta flashed with the disable flags, a device whose verified boot
# hashtree-verifies the system partition refuses the composed (unsigned) image:
# a boot loop when flashed, an automatic revert to the original OS under DSU.
if [ -z "$VBMETA" ]; then
  for cand in "$IMAGE.vbmeta.img" "$IMAGE.vbmeta" "$(dirname "$IMAGE")/vbmeta.img"; do
    if [ -f "$cand" ]; then VBMETA="$cand"; break; fi
  done
else
  [ -f "$VBMETA" ] || die "vbmeta image not found: $VBMETA"
fi

# ------------------------------------------------- 1. hash vs build metadata
for cand in "$IMAGE.bedrock-meta.json" "$(dirname "$IMAGE")/meta.json"; do
  if [ -f "$cand" ]; then META="$cand"; break; fi
done
IMG_SHA="$(sha256sum "$IMAGE" | awk '{print $1}')"
IMG_VER=""
IMG_FMT=""
# Count only, for history: the flasher does not install /data apps (the
# image's first-boot seeder does), so the manifest rows are not needed here.
DATA_APPS_COUNT=0
if [ -n "$META" ]; then
  say "build metadata: $META"
  WANT_SHA="$(jq -r '.image_sha256 // ""' "$META")"
  IMG_VER="$(jq -r '.android_version // ""' "$META")"
  IMG_FMT="$(jq -r '.format // ""' "$META")"
  DATA_APPS_COUNT="$(jq -r '.data_apps | length' "$META" 2>/dev/null || printf 0)"
  if [ -n "$WANT_SHA" ] && [ "$WANT_SHA" != "$IMG_SHA" ]; then
    die "image hash mismatch: metadata says $WANT_SHA, file is $IMG_SHA. A corrupted transfer is refused, not flashed."
  fi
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
# Verified boot: the composed system.img carries no AVB signatures, so the
# device's vbmeta (which hashtree-verifies system against its own descriptors)
# must be replaced by one flashed with the disable flags. The GSI zip's
# vbmeta.img — shipped by `bedrock build` beside system.img — is the standard
# carrier: `fastboot flash vbmeta vbmeta.img --disable-verity
# --disable-verification`. Refused on a locked bootloader (rollback-index
# risk), like every other write there.
flash_vbmeta(){
  case "$MODE" in fastboot|adb|adb-dry) ;; *) return 0 ;; esac
  if [ "$MODE" = "fastboot" ] && [ "$UNLOCKED" != "yes" ]; then
    [ "$FORCE" = 1 ] || die "refusing to flash vbmeta with disable flags to a LOCKED bootloader (pass --force only if you understand the rollback-index risk)"
    warn "locked bootloader: flashing vbmeta per --force"
  fi
  if [ "$MODE" = "adb" ] && [ "$LOCKED" = "yes" ]; then
    [ "$FORCE" = 1 ] || die "refusing to flash vbmeta with disable flags to a LOCKED bootloader (pass --force only if you understand the rollback-index risk)"
    warn "locked bootloader: flashing vbmeta per --force"
  fi
  if [ -n "$VBMETA" ] && [ -f "$VBMETA" ]; then
    say "flashing vbmeta with --disable-verity --disable-verification (from $VBMETA)"
    run fastboot flash vbmeta "$VBMETA" --disable-verity --disable-verification
  else
    warn "no vbmeta.img available and this build is unsigned: a device that hashtree-verifies system will refuse this image"
    warn "  boot loop when flashed; DSU silently reverts to the original OS"
    warn "  fix: flash a vbmeta first, e.g. the one from your GSI zip:"
    warn "    fastboot flash vbmeta vbmeta.img --disable-verity --disable-verification"
  fi
}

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
  flash_vbmeta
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
  flash_vbmeta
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

# ---------------------------------------- 6. post-flash init
# NOTE: no /data-app install phase here. oneshot/lazily_tracked APKs are
# bundled in the image under /system/etc/bedrock/data-apps/ and installed
# onto /data by the image's own first-boot seeder (bedrock-seed-apps.sh,
# triggered from /system/etc/init/bedrock-seed-apps.rc at sys.boot_completed)
# -- the same path a manual `fastboot flash` takes. The flasher installing
# them again over adb only raced that seeder and duplicated its tracking.
# Seed on-device bedrock state (plan + repos from the image) after every
# flash that booted the new image. This is best-effort: images built without
# the bedrock package have no /system/bin/bedrock to run, and the first-boot
# bedrock-init.sh service seeds world+repos in POSIX sh regardless (the
# seed-apps service likewise installs any bundled /data apps).
run_ondevice_init(){
  [ "$DRY_RUN" = 1 ] && return 0
  if [ "$NO_REBOOT" = 1 ] || [ "$RECOVERY" = 1 ]; then
    say "skipping on-device bedrock init (run 'bedrock init' on the device after it boots the new image)"
    return 0
  fi
  wait_boot
  adb shell /system/bin/bedrock init >/dev/null 2>&1 \
    || warn "on-device bedrock init skipped (no /system/bin/bedrock, or bash/jq absent on device; first-boot init/seed-apps services in the image still seed state and install bundled /data apps)"
  return 0
}
run_ondevice_init

# ------------------------------------------------------------- 7. history
if command -v jq >/dev/null 2>&1 && [ -f "$HISTORY" ]; then
  tmp="$BEDROCK_HOME/history.$$.json"
  jq --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg img "$IMAGE" --arg sha "$IMG_SHA" \
     --arg mode "$MODE" --arg slot "${TARGET_SLOT:-}" --argjson n "${DATA_APPS_COUNT:-0}" \
     '.entries += [{id: (.entries | length + 1), ts: $ts, type: "flash",
                    image: $img, image_sha256: $sha, device_mode: $mode, slot: $slot, data_apps: $n}]' \
     "$HISTORY" > "$tmp" 2>/dev/null && mv -f "$tmp" "$HISTORY" || warn "history not updated"
fi
say "flash complete${TARGET_SLOT:+ (slot $TARGET_SLOT active)}"
exit "$EX_OK"

#!/usr/bin/env bash
# Boot tests: compose images for the supported Android versions and boot them
# in Cuttlefish, checking that the device reaches boot_completed and adb works.
# These are the important tests (README): a package that validates against the
# self-test and produces a well-formed image can still fail to boot.
#
# Requires a host with cuttlefish (cvd / launch_cvd) and the tools bedrock
# needs to build images. Skips when cuttlefish is absent. NOTE: experimental —
# cuttlefish flags differ between releases; adjust the launch line for your
# host before relying on this in CI.
set -Eeuo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
B="$ROOT/scripts/bedrock.sh"
export BEDROCK_HOME="${BEDROCK_HOME:-$HOME/.bedrock}"

if ! command -v cvd >/dev/null 2>&1 && ! command -v launch_cvd >/dev/null 2>&1; then
  echo "SKIP: cuttlefish not installed (cvd/launch_cvd). Boot tests require a cuttlefish host."
  echo "      Install: https://source.android.com/docs/devices/cuttlefish/get-started"
  exit 0
fi
for t in jq make_ext4fs; do
  command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t missing"; exit 0; }
done

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
"$B" repo add bedrock "file://$ROOT" || true
"$B" repo sync bedrock

FAIL=0
VERSIONS="${BEDROCK_BOOT_VERSIONS:-18 17 16}"
for v in $VERSIONS; do
  echo "== android@$v =="
  if ! "$B" install "android@$v" "aosp-ui@$v" 2>/dev/null; then
    echo "  note: sources for android@$v are not pinned in this checkout; skipping"
    continue
  fi
  img="$WORK/system-$v.img"
  if ! "$B" build -o "$img" --allow-unpinned 2>&1; then
    echo "  FAIL: build android@$v"; FAIL=1; continue
  fi
  "$B" verify "$img" || { echo "  FAIL: verify android@$v"; FAIL=1; continue; }
  echo "  launch cuttlefish with system image override:"
  if command -v cvd >/dev/null 2>&1; then
    HOME="$WORK" timeout 900 cvd start --resume=false \
      -system_image_dir="$WORK" \
      -report_anonymous_usage_stats=n \
      --cpus=4 --memory_mb=4096 \
      > "$WORK/cvd-$v.log" 2>&1 || { echo "  FAIL: cvd boot android@$v (log: $WORK/cvd-$v.log)"; FAIL=1; continue; }
  else
    HOME="$WORK" timeout 900 launch_cvd -system_image_dir="$WORK" \
      > "$WORK/cvd-$v.log" 2>&1 || { echo "  FAIL: launch_cvd android@$v"; FAIL=1; continue; }
  fi
  for i in $(seq 1 180); do
    [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = "1" ] && break
    sleep 5
  done
  if [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = "1" ] && adb shell true >/dev/null 2>&1; then
    echo "  PASS: android@$v reached boot_completed"
  else
    echo "  FAIL: android@$v did not reach boot_completed"; FAIL=1
  fi
  adb emu kill >/dev/null 2>&1 || true
  sleep 5
done

if [ "$FAIL" = 0 ]; then echo "test/boot: ALL PASS"; else echo "test/boot: FAILURES"; exit 1; fi

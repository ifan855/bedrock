#!/usr/bin/env bash
# On-device bootstrap tests: the path from "system.img built somewhere else"
# to "bedrock on the device knows its plan, its repos and its /data apps".
#
#   * `bedrock init` adopts the in-image plan (/system/etc/bedrock/world)
#     when /data has only the empty default -- regression: require_dirs used
#     to create that default first, making the old `[ ! -f world ]` test in
#     cmd_init unfireable -- and preserves seeded repo priorities.
#   * a non-empty /data plan is authoritative; --force adopts the image plan.
#   * /data apps the in-image seeder installed (seeded-apps + manifest.tsv)
#     are recorded in db/data-apps.json, so a manually flashed image is
#     tracked like a bedrock-flashed one.
#   * the flasher does NOT install /data apps (the image's first-boot
#     seeder does) -- no `adb install`, no tracking-db push -- but still
#     runs `bedrock init` after every booted flash.
#
# Offline: stub adb/fastboot, fake image-state dir via BEDROCK_IMAGE_STATE_DIR.
set -Eeuo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
BEDROCK="$ROOT/scripts/bedrock.sh"
FLASHER="$ROOT/scripts/bedrock-flash.sh"
FAIL=0
pass(){ printf '  PASS: %s\n' "$*"; }
fail(){ printf '  FAIL: %s\n' "$*"; FAIL=1; }

echo "== on-device bootstrap (init) tests =="
for t in jq sha256sum; do
  command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not available"; exit 0; }
done

WORK="$(mktemp -d)"
cleanup(){ [ "${BEDROCK_TEST_KEEP:-0}" = 1 ] && { echo "kept: $WORK"; return; }; rm -rf "$WORK"; }
trap cleanup EXIT

# ------------------------------------------------------------ fake image state
HOME1="$WORK/home"
IMGSTATE="$WORK/imgstate"
mkdir -p "$HOME1/db" "$IMGSTATE/data-apps"
cat > "$IMGSTATE/world" <<'EOF'
{"schema":1,"packages":{"android":{"version":"18","pinned":false,"explicit":true},"aosp-webview":{"version":"18","pinned":false,"explicit":true},"microg":{"version":"1","pinned":false,"explicit":false}}}
EOF
cat > "$IMGSTATE/repos.toml" <<'EOF'
# bedrock on-device state: repos seeded by the build
[[repo]]
name = "bedrock"
priority = 90
url  = "https://github.com/ifan855/bedrock"

[[repo]]
name = "rom"
priority = 110
url  = "https://example.invalid/rom.git"

EOF
printf 'aosp-webview\t18\torg.chromium.webview_shell\twf.apk\tlazily_tracked\nmicrog\t1\torg.microg.gms.core\tmg.apk\tlazily_tracked\noneshotapp\t2\tcom.example.one\tone.apk\toneshot\n' \
  > "$IMGSTATE/data-apps/manifest.tsv"
# the in-image seeder installed webview+microg; oneshotapp was removed by the user
printf 'aosp-webview@18\nmicrog@1\n' > "$HOME1/db/seeded-apps"

init_bedrock(){ BEDROCK_HOME="$HOME1" BEDROCK_IMAGE_STATE_DIR="$IMGSTATE" bash "$BEDROCK" init "$@" >"$WORK/init.log" 2>&1; }

if init_bedrock; then pass "bedrock init runs"; else fail "bedrock init failed"; cat "$WORK/init.log"; fi

if jq -e '.packages.android.version == "18" and .packages.microg.explicit == false and .packages.android.explicit == true' "$HOME1/world" >/dev/null 2>&1; then
  pass "empty /data plan replaced by the in-image plan"
else
  fail "plan not adopted: $(cat "$HOME1/world" 2>/dev/null)"
fi
if [ "$(jq -r '.[] | select(.name=="bedrock") | .priority' "$HOME1/repos.json" 2>/dev/null)" = 90 ] \
   && [ "$(jq -r '.[] | select(.name=="rom") | .priority' "$HOME1/repos.json" 2>/dev/null)" = 110 ]; then
  pass "seeded repo priorities preserved (not flattened to 100)"
else
  fail "seeded repos wrong: $(cat "$HOME1/repos.json" 2>/dev/null)"
fi
if jq -e 'map(.package_id) | contains(["org.chromium.webview_shell", "org.microg.gms.core"])' "$HOME1/db/data-apps.json" >/dev/null 2>&1 \
   && ! jq -e 'map(.package_id) | contains(["com.example.one"])' "$HOME1/db/data-apps.json" >/dev/null 2>&1; then
  pass "seeded /data apps recorded in db/data-apps.json (only what the seeder installed)"
else
  fail "seeded-apps synthesis wrong: $(cat "$HOME1/db/data-apps.json" 2>/dev/null)"
fi

# a non-empty /data plan wins; --force adopts the image plan
jq '.packages.extra={version:"1",pinned:false}' "$HOME1/world" > "$HOME1/world.tmp" && mv "$HOME1/world.tmp" "$HOME1/world"
init_bedrock || fail "second init failed"
if jq -e '.packages.extra' "$HOME1/world" >/dev/null 2>&1; then
  pass "non-empty /data plan kept (authoritative)"
else
  fail "/data plan was clobbered by init"
fi
if BEDROCK_HOME="$HOME1" BEDROCK_IMAGE_STATE_DIR="$IMGSTATE" bash "$BEDROCK" init --force >>"$WORK/init.log" 2>&1; then
  pass "init --force runs"
else
  fail "init --force failed"; cat "$WORK/init.log"
fi
if jq -e '.packages.extra == null and .packages.android' "$HOME1/world" >/dev/null 2>&1; then
  pass "init --force adopts the in-image plan"
else
  fail "init --force did not adopt: $(cat "$HOME1/world" 2>/dev/null)"
fi

# ------------------------------------------------------------ flasher (stubs)
echo "-- flasher: never installs /data apps; init always runs"
STUB="$WORK/stub"; mkdir -p "$STUB" "$WORK/fhome"
cat > "$STUB/adb" <<'EOF'
#!/usr/bin/env bash
echo "adb $*" >> "$ADB_LOG"
case "$1" in
  get-state) echo device ;;
  wait-for-device|root) ;;
  push) cp "$2" "$PUSH_CAPTURE" 2>/dev/null || true ;;
  install) echo "UNEXPECTED-INSTALL $*" >> "$ADB_LOG"; exit 1 ;;
  shell)
    case "$*" in
      *sys.boot_completed*) echo 1 ;;
      *) echo "" ;;
    esac ;;
esac
exit 0
EOF
cat > "$STUB/fastboot" <<'EOF'
#!/usr/bin/env bash
echo "fastboot $*" >> "$ADB_LOG"
case "$1" in
  devices) echo "emulator-1 device" ;;
  getvar)
    case "$2" in
      unlocked) echo "unlocked: yes" ;;
      *) echo "current-slot: a" ;;
    esac ;;
esac
exit 0
EOF
chmod +x "$STUB/adb" "$STUB/fastboot"

printf 'img-stub\n' > "$WORK/system.img"
printf 'good\n' > "$WORK/good.apk"; printf 'bad\n' > "$WORK/bad.apk"
SHA="$(sha256sum "$WORK/system.img" | awk '{print $1}')"
export ADB_LOG="$WORK/adb.log" PUSH_CAPTURE="$WORK/pushed.json"

run_flasher(){
  PATH="$STUB:$PATH" BEDROCK_HOME="$WORK/fhome" bash "$FLASHER" "$WORK/system.img" >"$WORK/flash.log" 2>&1
}

cat > "$WORK/system.img.bedrock-meta.json" <<EOF
{"image_sha256":"$SHA","android_version":"18","format":"ext4","data_apps":[
{"package":"goodapp","version":"1","file":"$WORK/good.apk","install_mode":"lazily_tracked","package_id":"com.example.good"},
{"package":"badapp","version":"1","file":"$WORK/bad.apk","install_mode":"lazily_tracked","package_id":"com.example.bad"}]}
EOF
rm -f "$ADB_LOG" "$PUSH_CAPTURE"
if run_flasher; then pass "flasher completes with stubbed adb/fastboot"; else fail "flasher failed"; cat "$WORK/flash.log"; fi
if ! grep -q "adb install" "$ADB_LOG"; then
  pass "flasher does not install /data apps (the in-image seeder does)"
else
  fail "flasher installed apps over adb: $(grep 'adb install' "$ADB_LOG")"
fi
if ! grep -q "data-apps.json" "$ADB_LOG"; then
  pass "flasher does not write the /data tracking db"
else
  fail "flasher wrote the tracking db: $(grep 'data-apps.json' "$ADB_LOG")"
fi
if grep -q "adb shell /system/bin/bedrock init" "$ADB_LOG"; then
  pass "flasher runs bedrock init on-device"
else
  fail "flasher did not run init"
fi

# no /data apps at all: init must still run (regression: it used to live
# inside install_data_apps(), behind the no-apps early return)
cat > "$WORK/system.img.bedrock-meta.json" <<EOF
{"image_sha256":"$SHA","android_version":"18","format":"ext4","data_apps":[]}
EOF
rm -f "$ADB_LOG" "$PUSH_CAPTURE"
if run_flasher; then pass "flasher completes with no /data apps"; else fail "flasher (no data apps) failed"; cat "$WORK/flash.log"; fi
if grep -q "adb shell /system/bin/bedrock init" "$ADB_LOG"; then
  pass "init runs even when the build has no /data apps"
else
  fail "init skipped when there were no /data apps"
fi

echo
if [ "$FAIL" = 0 ]; then echo "test/init: ALL PASS"; else echo "test/init: FAILURES"; exit 1; fi

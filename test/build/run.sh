#!/usr/bin/env bash
# End-to-end build test against a fixture "GSI": a small ext4 image zipped like
# a GSI distribution, plus a throwaway repo whose packages exercise
#   * image-root files (build.prop, init.rc)      -> what makes the image boot
#   * plain /system grabs                         -> what makes it usable
#   * partition = priv-app / data                 -> install location + divert
# It then runs repo add/sync, install, files, plan, build and verify, and checks
# the produced image by mounting it. Offline: every source is a file:// URL.
#
# Skips gracefully when the image tools are missing (see test/README).
set -Eeuo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
BEDROCK="$ROOT/scripts/bedrock.sh"
FAIL=0
pass(){ echo "  PASS: $*"; }
fail(){ echo "  FAIL: $*"; FAIL=1; }

echo "== end-to-end build test =="
for t in mke2fs zip unzip jq sha256sum getfattr fuse2fs; do
  if ! command -v "$t" >/dev/null 2>&1; then
    echo "SKIP: $t not available (install e2fsprogs, e2fsprogs-fuse, attr, zip, jq)"
    exit 0
  fi
done
if ! command -v make_ext4fs >/dev/null 2>&1; then
  if ! command -v fakeroot >/dev/null 2>&1; then
    echo "SKIP: no image builder (install make_ext4fs, or e2fsprogs + fakeroot)"
    exit 0
  fi
fi

WORK="$(mktemp -d)"
cleanup(){
  [ -n "${MNT:-}" ] && { fusermount3 -u "$MNT" 2>/dev/null || fusermount -u "$MNT" 2>/dev/null || umount "$MNT" 2>/dev/null; } || true
  # BEDROCK_TEST_KEEP=1 keeps the scratch dir for debugging
  [ "${BEDROCK_TEST_KEEP:-0}" = 1 ] && { echo "kept: $WORK"; return; }
  rm -rf "$WORK"
}
trap cleanup EXIT

# ---------------------------------------------------------------- fixture GSI
# The layout Google's GSI zips actually ship (Android 13 and up): a
# DEVICE-ROOT image. The image root is the device root /, holding
# compatibility symlinks (bin -> /system/bin, etc -> /system/etc) beside the
# real system tree under system/. Every grab below keeps its "running system"
# path (/system/...) — resolving them through those symlinks instead of the
# real tree is what made builds die with "extraction /system/bin did not
# produce a directory".
FS="$WORK/fsroot"
mkdir -p "$FS/apex" "$FS/system/bin" "$FS/system/etc/permissions" "$FS/system/fonts" \
         "$FS/system/framework" "$FS/system/priv-app/Settings" \
         "$FS/system/system_ext/priv-app/SystemUI" \
         "$FS/system/system_ext/priv-app/Launcher3QuickStep" \
         "$FS/system/lib64" "$FS/system/apex"
printf 'ro.build.version.release=18\nro.build.id=FIXTURE\n' > "$FS/system/build.prop"
printf 'import /init.environ.rc\n' > "$FS/system/init.rc"
printf '#!/system/bin/sh\necho init\n' > "$FS/system/bin/init"
printf 'shell stub\n' > "$FS/system/bin/sh"
printf '127.0.0.1 localhost\n' > "$FS/system/etc/hosts"
printf '<permissions/>\n' > "$FS/system/etc/permissions/platform.xml"
printf '<permissions fixture="google"/>\n' > "$FS/system/etc/permissions/privapp-permissions-google.xml"
printf 'font stub\n' > "$FS/system/fonts/Roboto-Regular.ttf"
printf 'jar stub\n' > "$FS/system/framework/framework.jar"
printf 'apk stub\n' > "$FS/system/framework/com.google.android.extensions.jar"
printf 'Settings apk stub\n' > "$FS/system/priv-app/Settings/Settings.apk"
# AOT caches alongside the APK, the way real GSIs ship app dirs: --no-odex
# must drop them (they re-derive on first boot), everything else keeps them.
mkdir -p "$FS/system/priv-app/Settings/oat/arm64"
printf 'odex stub\n' > "$FS/system/priv-app/Settings/oat/arm64/Settings.odex"
printf 'vdex stub\n' > "$FS/system/priv-app/Settings/oat/arm64/Settings.vdex"
printf 'SystemUI apk stub\n' > "$FS/system/system_ext/priv-app/SystemUI/SystemUI.apk"
printf 'Launcher apk stub\n' > "$FS/system/system_ext/priv-app/Launcher3QuickStep/Launcher3QuickStep.apk"
printf 'libc stub\n' > "$FS/system/lib64/libc.so"
printf 'apex stub\n' > "$FS/system/apex/com.android.runtime.apex"
printf 'capex stub\n' > "$FS/system/apex/com.android.other.capex"
# Google's arm64 GSIs ship every module TWICE: packed (.capex/.apex with a
# real payload) and flattened under system_ext/apex — and set the ext4
# shared_blocks feature so carrying both is nearly free for AOSP. The packed
# com.android.art.capex below gets a >256 KiB payload (a real module), and the
# flattened com.android.art tree exists beside it: the apex-dedup pass must
# drop the flattened duplicate and keep the packed form, while the flattened
# com.android.vndk.v28 (no packed counterpart in /system/apex) stays.
dd if=/dev/zero bs=1024 count=300 status=none | cat - <(printf 'payload\n') > "$FS/system/apex/com.android.art.capex"
mkdir -p "$FS/system/system_ext/apex/com.android.art/bin" \
         "$FS/system/system_ext/apex/com.android.vndk.v28"
printf 'real ART manifest\n' > "$FS/system/system_ext/apex/com.android.art/apex_manifest.pb"
printf 'dalvikvm stub\n' > "$FS/system/system_ext/apex/com.android.art/bin/dalvikvm64"
printf 'vndk manifest\n' > "$FS/system/system_ext/apex/com.android.vndk.v28/apex_manifest.pb"
printf 'vndk packed\n' > "$FS/system/system_ext/apex/com.android.vndk.v28.apex"
# GKI module partition content flattened into system (system_dlkm)
mkdir -p "$FS/system/system_dlkm/etc"
printf 'ro.system_dlkm.build.id=FIXTURE\n' > "$FS/system/system_dlkm/etc/build.prop"
ln -s /vendor "$FS/system/vendor"
chmod 0755 "$FS/system/bin/init" "$FS/system/bin/sh"
chmod 0644 "$FS/system/build.prop" "$FS/system/init.rc"
# the compatibility symlinks the real GSI carries at its image root: they
# answer "exists" for every /system path and must lose the resolution to the
# real tree under system/
ln -s /system/bin "$FS/bin"
ln -s /system/etc "$FS/etc"
ln -s /system/bin/init "$FS/init"

# a plain file fetched NATIVELY (inline file:// source, pinned sha256): no
# grabber involved — bedrock downloads, verifies and places it itself
printf 'drop-in stub\n' > "$WORK/drop-in.conf"
DROP_SHA="$(sha256sum "$WORK/drop-in.conf" | awk '{print $1}')"

LABEL="u:object_r:init_exec:s0"
setfattr -n security.selinux -v "$LABEL" "$FS/system/bin/init" 2>/dev/null || true

# the GSI's own file_contexts: rules for exactly two paths — deliberately no
# `/` root rule and no broad catchalls. The erofs build below must still label
# the root, the /init symlink and the bedrock-added files (none of which any
# rule covers): mkfs.erofs labels by rule matching only and leaves unmatched
# paths unlabeled, so bedrock appends exact per-path entries on top.
mkdir -p "$FS/system/etc/selinux"
cat > "$FS/system/etc/selinux/plat_file_contexts" <<'EOF'
/system/bin/init      u:object_r:init_exec:s0
/system/bin/sh        u:object_r:shell_exec:s0
EOF

# /system/bin/sh ships root:shell (0:2000) in a real image — bake that
# ownership into the fixture (under fakeroot, in the same session as the
# mke2fs that reads it) so the erofs build's fs_config application is checked
# against an owner other than the build user's own uid. Without fakeroot the
# fixture keeps the build user's own ownership (and the erofs section below,
# which needs fakeroot, skips).
if command -v fakeroot >/dev/null 2>&1; then
  fakeroot -- sh -c "chown -h 0:2000 '$FS/system/bin/sh' 2>/dev/null || true; mke2fs -q -F -t ext4 -b 4096 -d '$FS' '$WORK/system.img' 16384"   # 64 MiB
else
  mke2fs -q -F -t ext4 -b 4096 -d "$FS" "$WORK/system.img" 16384   # 64 MiB
fi
# a GSI zip also carries vbmeta.img, which is not a filesystem: the grabber must
# skip it instead of failing the whole build
printf 'not-a-filesystem' > "$WORK/vbmeta.img"
( cd "$WORK" && zip -q -r gsi.zip system.img vbmeta.img )
SHA="$(sha256sum "$WORK/gsi.zip" | awk '{print $1}')"

# ------------------------------------------------------------- fixture repo
REPO="$WORK/repo"
mkdir -p "$REPO/bedrock"
cat > "$REPO/repo.toml" <<'EOF'
schema = 1

[repo]
name        = "fixture"
description = "end-to-end build fixture"
priority    = 100

[repo.layout]
system_ext = "flattened"
product    = "flattened"
EOF

cat > "$REPO/sources.toml" <<EOF
schema = 1

[sources."gsi:18"]
kind    = "gsi"
url     = "file://$WORK/gsi.zip"
sha256  = "$SHA"
arch    = "arm64"
grabber = "gsi"
EOF

# base: the image-root files and the trees the boot chain needs. Without these
# the image cannot boot, whatever else is installed. The root-layer grab is what
# android-base carries: on a device-root source (like this fixture) it grabs
# /init and the compat symlinks and makes the build compose a device-root image.
cat > "$REPO/bedrock/base.pkg" <<'EOF'
schema = 1

[package]
name        = "base"
description = "fixture: image-root files and core trees"
license     = "Apache-2.0"

[[version]]
id      = "*"
depends = []

[[version.grab]]
source = "gsi:$version"
from   = "/"
to     = "/"
type   = "root"
args   = { optional = true }

[[version.grab]]
source = "gsi:$version"
from   = "/system/build.prop"
to     = "/system/build.prop"
type   = "file"

[[version.grab]]
source = "gsi:$version"
from   = "/system/init.rc"
to     = "/system/init.rc"
type   = "file"

[[version.grab]]
source = "gsi:$version"
from   = "/system/bin"
to     = "/system/bin"
type   = "tree"

[[version.grab]]
source = "gsi:$version"
from   = "/system/etc"
to     = "/system/etc"
type   = "tree"

[[version.grab]]
source = "gsi:$version"
from   = "/system/fonts"
to     = "/system/fonts"
type   = "tree"

[[version.grab]]
source = "gsi:$version"
from   = "/system/framework"
to     = "/system/framework"
type   = "tree"

[[version.grab]]
source = "gsi:$version"
from   = "/system/lib64"
to     = "/system/lib64"
type   = "tree"

[[version.grab]]
source = "gsi:$version"
from   = "/system/apex"
to     = "/system/apex"
type   = "tree"

# what makes the image actually boot: the flattened partition apex dirs carry
# the real module payloads (the packed /system/apex files are stubs). Optional:
# GSIs without them still build.
[[version.grab]]
source = "gsi:$version"
from   = "/system/system_ext/apex"
to     = "/system/system_ext/apex"
type   = "tree"
args   = { optional = true }

[[version.grab]]
source = "gsi:$version"
from   = "/system/product/apex"
to     = "/system/product/apex"
type   = "tree"
args   = { optional = true }

# GKI module partition content flattened into the system image, plus the
# /system/vendor compat symlink: optional the same way.
[[version.grab]]
source = "gsi:$version"
from   = "/system/system_dlkm"
to     = "/system/system_dlkm"
type   = "tree"
args   = { optional = true }

[[version.grab]]
source = "gsi:$version"
from   = "/system/vendor"
to     = "/system/vendor"
type   = "file"
args   = { optional = true }

# a path this GSI does not ship: optional grabs must not fail the build
[[version.grab]]
source = "gsi:$version"
from   = "/system/xbin"
to     = "/system/xbin"
type   = "tree"
args   = { optional = true }
EOF

# ui: a system_ext file grab, plus a grab whose destination is chosen by
# `partition` (the option added for the audit) instead of written out by hand.
cat > "$REPO/bedrock/ui.pkg" <<'EOF'
schema = 1

[package]
name        = "ui"
description = "fixture: SystemUI and a partition-placed Settings"
license     = "Apache-2.0"

[[version]]
id      = "*"
depends = ["base@$version"]

[[version.grab]]
source = "gsi:$version"
from   = "/system/system_ext/priv-app/SystemUI/SystemUI.apk"
to     = "/system/system_ext/priv-app/SystemUI/SystemUI.apk"
type   = "file"

# APEX modules by their mount-point spellings. /system/apex/com.android.runtime
# does not exist in the image (apexd mounts the packaged .apex file there at
# boot), and this image carries com.android.other only as a .capex — both
# grabs must resolve to the packaged files base's tree grab already placed
# (identical content, so the merge accepts them), and bedrock must adopt the
# .capex name the grabber reports instead of the declared .apex one.
[[version.grab]]
source = "gsi:$version"
from   = "/system/apex/com.android.runtime"
to     = "/system/apex/com.android.runtime"
type   = "tree"

[[version.grab]]
source = "gsi:$version"
from   = "/system/apex/com.android.other.apex"
to     = "/system/apex/com.android.other.apex"
type   = "file"

[[version.grab]]
source    = "gsi:$version"
partition = "priv-app"
from      = "/system/priv-app"
include   = ["Settings*"]
type      = "tree"
EOF

# dataapp: partition = data installs to /data by the flasher, never into the
# read-only image (partition supplies the container, the type and the mode).
cat > "$REPO/bedrock/dataapp.pkg" <<'EOF'
schema = 1

[package]
name        = "dataapp"
description = "fixture: an app that belongs on /data"
license     = "Apache-2.0"

[[version]]
id      = "*"
depends = ["base@$version"]

[[version.grab]]
source    = "gsi:$version"
partition = "data"
from      = "/system/framework/framework.jar"
to        = "framework.jar"
type      = "apk"
EOF

# native: an inline { kind = "file" } source is fetched by bedrock itself —
# download (cache keyed by sha256), verify the hash, place the file. A grabber
# exists only for sources that need pre-processing (GSI zips, git archives).
cat > "$REPO/bedrock/native.pkg" <<EOF
schema = 1

[package]
name        = "native"
description = "fixture: a direct file replacement fetched natively"
license     = "Apache-2.0"

[[version]]
id      = "*"
depends = ["base@\$version"]

[[version.grab]]
source = { kind = "file", url = "file://$WORK/drop-in.conf", sha256 = "$DROP_SHA" }
to     = "/system/etc/drop-in.conf"
type   = "file"
EOF

export BEDROCK_HOME="$WORK/home"
export BEDROCK_ALLOW_UNPINNED=0

# --------------------------------------------------------------- repo + plan
echo "-- repo add/sync"
if bash "$BEDROCK" repo add fixture "file://$REPO" >"$WORK/add.log" 2>&1; then
  pass "repo registered"
else
  fail "repo add"; sed 's/^/    /' "$WORK/add.log"
fi
if bash "$BEDROCK" repo sync fixture >"$WORK/sync.log" 2>&1; then
  pass "repo synced"
else
  fail "repo sync"; sed 's/^/    /' "$WORK/sync.log"
fi
if grep -q "parsed 4 packages" "$WORK/sync.log"; then
  pass "4 packages parsed"
else
  fail "unexpected package count"; sed 's/^/    /' "$WORK/sync.log"
fi

echo "-- files: partition option"
bash "$BEDROCK" files ui@18 > "$WORK/files.log" 2>&1 || true
if grep -q "^/system/priv-app " "$WORK/files.log"; then
  pass "partition = priv-app placed Settings in /system/priv-app"
else
  fail "partition = priv-app"; sed 's/^/    /' "$WORK/files.log"
fi
if grep -q "/system/system_ext/priv-app/SystemUI/SystemUI.apk" "$WORK/files.log"; then
  pass "explicit /system/system_ext path untouched"
else
  fail "system_ext path"; sed 's/^/    /' "$WORK/files.log"
fi
bash "$BEDROCK" files dataapp@18 > "$WORK/files-data.log" 2>&1 || true
if grep -q "^/data/app/framework.jar .*oneshot" "$WORK/files-data.log"; then
  pass "partition = data placed the app on /data"
else
  fail "partition = data"; sed 's/^/    /' "$WORK/files-data.log"
fi

echo "-- install + plan"
if bash "$BEDROCK" install base@18 ui@18 dataapp@18 native@18 >"$WORK/install.log" 2>&1; then
  pass "installed base@18 ui@18 dataapp@18 native@18"
else
  fail "install"; sed 's/^/    /' "$WORK/install.log"
fi
if bash "$BEDROCK" plan --json >"$WORK/plan.json" 2>"$WORK/plan.log"; then
  if [ "$(jq '.packages | length' "$WORK/plan.json")" = 4 ]; then
    pass "plan resolves 4 packages"
  else
    fail "plan package count: $(jq -c '[.packages[].name]' "$WORK/plan.json")"
  fi
else
  fail "plan"; sed 's/^/    /' "$WORK/plan.log"
fi

# ------------------------------------------------------------------- build
echo "-- build"
IMG="$WORK/out/system.img"
if bash "$BEDROCK" build -o "$IMG" >"$WORK/build.log" 2>&1; then
  pass "build succeeded"
else
  fail "build failed"; sed 's/^/    /' "$WORK/build.log"
fi
[ -s "$IMG" ] || fail "no image written"
# an optional grab that matches nothing is fine; a package that contributes
# nothing at all is reported
if grep -q "contributed no files" "$WORK/build.log"; then
  fail "a package contributed nothing: $(grep 'contributed no files' "$WORK/build.log" | head -n1)"
fi
# ui's APEX grabs overlap base's /system/apex tree, so the merge's comm runs
# on real overlapping path lists: under a UTF-8 locale a C-sorted list fed to
# a locale-collating comm used to warn "file 1 is not in sorted order" (and
# compute a wrong intersection). The grabs resolving at all is also the proof
# that mount-point spellings land on the packaged files.
if grep -q "not in sorted order" "$WORK/build.log"; then
  fail "comm sorted-order warning during merge: $(grep 'not in sorted order' "$WORK/build.log" | head -n1)"
else
  pass "no comm sorted-order warning during merge"
fi
if grep -q "APEX module mount point" "$WORK/build.log"; then
  pass "APEX mount-point grabs resolved to the packaged files"
else
  fail "APEX mount-point resolution did not happen"; sed 's/^/    /' "$WORK/build.log"
fi

echo "-- extracted GSI cache: unpacked once per build, dropped only after it"
# Every package grab below reads the same GSI zip: the grabber must unzip and
# sparse-convert it exactly once and serve the remaining grabs from the
# extracted system.img kept in the source's cache entry.
N_EXTRACT="$(grep -c "extracting GSI archive into the cache" "$WORK/build.log" || true)"
if [ "$N_EXTRACT" = 1 ]; then
  pass "GSI unzipped/converted exactly once for all grabs"
else
  fail "GSI extracted $N_EXTRACT time(s), want 1"; sed 's/^/    /' "$WORK/build.log"
fi
if grep -q "using cached extracted GSI images" "$WORK/build.log"; then
  pass "later grabs reused the extracted system.img"
else
  fail "later grabs did not reuse the extracted system.img"; sed 's/^/    /' "$WORK/build.log"
fi
# This build downloaded the GSI, so its entry (zip + extracted images) is
# removed now that the build is done — and not before (the grabs above needed it).
if [ ! -e "$BEDROCK_HOME/cache/files/$SHA" ]; then
  pass "downloaded GSI entry (zip + extracted images) removed after the build"
else
  fail "GSI cache entry left behind after build: $BEDROCK_HOME/cache/files/$SHA"
fi

echo "-- build --cache keeps the extracted GSI for the next build"
IMG2="$WORK/out2/system.img"
if bash "$BEDROCK" build --cache -o "$IMG2" >"$WORK/build-cache.log" 2>&1; then
  pass "second build (--cache) succeeded"
else
  fail "second build (--cache) failed"; sed 's/^/    /' "$WORK/build-cache.log"
fi
if [ -s "$BEDROCK_HOME/cache/files/$SHA/extracted/raw/system.img" ]; then
  pass "--cache kept the extracted system.img after the build"
else
  fail "--cache did not keep the extracted system.img"
fi
if grep -q "using cached extracted GSI images" "$WORK/build-cache.log"; then
  pass "later grabs of the --cache build reused the extracted system.img"
else
  fail "--cache build re-extracted per grab"; sed 's/^/    /' "$WORK/build-cache.log"
fi
if grep -q "not in sorted order" "$WORK/build-cache.log"; then
  fail "comm sorted-order warning during --cache build merge"
else
  pass "no comm sorted-order warning during --cache build"
fi

MNT="$WORK/mnt"
# Inspect the image: fuse2fs when FUSE is available, debugfs rdump otherwise
# (same fallback the grabber uses; labels are lost, content checks are not).
mounted=0
mkdir -p "$MNT"
if fuse2fs -o ro "$IMG" "$MNT" 2>/dev/null && [ -n "$(ls -A "$MNT" 2>/dev/null)" ]; then
  mounted=1
else
  (fusermount3 -u "$MNT" 2>/dev/null || fusermount -u "$MNT" 2>/dev/null || umount "$MNT" 2>/dev/null) || true
fi
if [ "$mounted" = 0 ] && command -v debugfs >/dev/null 2>&1; then
  rm -rf "$MNT"; mkdir -p "$MNT"
  if debugfs -R "rdump / $MNT" "$IMG" >/dev/null 2>&1; then mounted=1; fi
fi
if [ "$mounted" = 1 ]; then
  # the source GSI is device-root, so the composed image mirrors it: the system
  # tree under system/, the grabbed boot layer (init + compat symlinks) at the
  # partition root, flattened system_ext/product inside system/
  for f in system/build.prop system/init.rc system/bin/init system/etc/hosts \
           system/etc/drop-in.conf system/fonts/Roboto-Regular.ttf \
           system/system_ext/priv-app/SystemUI/SystemUI.apk \
           system/priv-app/Settings/Settings.apk system/framework/framework.jar \
           system/apex/com.android.runtime.apex system/apex/com.android.other.capex \
           system/apex/com.android.art.capex \
           system/system_ext/apex/com.android.vndk.v28.apex \
           system/system_ext/apex/com.android.vndk.v28/apex_manifest.pb \
           system/system_dlkm/etc/build.prop; do
    if [ -e "$MNT/$f" ]; then pass "image contains $f"; else fail "image is missing $f"; fi
  done
  # apex form dedup: the flattened com.android.art tree has a real packed
  # counterpart (>256 KiB) and must be dropped; the flattened vndk.v28 (no
  # packed counterpart in /system/apex) must survive
  if [ -e "$MNT/system/system_ext/apex/com.android.art" ]; then
    fail "apex dedup: flattened com.android.art kept despite a real packed counterpart"
  else
    pass "apex dedup: flattened com.android.art dropped (packed form ships)"
  fi
  if [ "$(cat "$MNT/system/etc/drop-in.conf" 2>/dev/null)" = "drop-in stub" ]; then
    pass "natively fetched file has the right content"
  else
    fail "natively fetched file content mismatch"
  fi
  if [ -e "$MNT/xbin" ]; then fail "optional grab created /xbin out of nothing"; else pass "optional grab skipped cleanly"; fi
  # the device-root boot layer: without it the image cannot boot (no /init for
  # the boot chain to exec, no /system/... after first-stage init pivots)
  if [ -e "$MNT/system/bin/init" ] && [ -L "$MNT/init" ] \
     && [ "$(readlink "$MNT/init" 2>/dev/null)" = "/system/bin/init" ]; then
    pass "device-root boot layer present (/init -> /system/bin/init)"
  else
    fail "device-root boot layer missing or wrong (init: $(ls -l "$MNT/init" 2>/dev/null || echo none))"
  fi
  if [ -L "$MNT/bin" ] && [ "$(readlink "$MNT/bin" 2>/dev/null)" = "/system/bin" ]; then
    pass "compat symlink /bin -> /system/bin"
  else
    fail "compat symlink /bin missing"
  fi
  if [ -d "$MNT/apex" ]; then
    pass "mount-point dir /apex at the partition root"
  else
    fail "no /apex mount point at the partition root"
  fi
  if [ -L "$MNT/system/vendor" ] && [ "$(readlink "$MNT/system/vendor" 2>/dev/null)" = "/vendor" ]; then
    pass "compat symlink /system/vendor -> /vendor"
  else
    fail "/system/vendor compat symlink missing or wrong"
  fi
  if [ ! -f "$MNT/build.prop" ]; then
    pass "build.prop sits under system/, not at the partition root"
  else
    fail "system content leaked to the partition root (build.prop)"
  fi
  (fusermount3 -u "$MNT" 2>/dev/null || fusermount -u "$MNT" 2>/dev/null || umount "$MNT" 2>/dev/null) || true
else
  fail "cannot inspect the built image (need fuse2fs or debugfs)"
fi

echo "-- ext4 image labels (matchpathcon fallback)"
# The label fallback used to read field 2 of matchpathcon -n's ONE-field output
# — "" for every lookup — so every path fell to the system_file default with no
# warning. init must carry the label its rule (or the source image) gives it,
# not the default. The label arrives declared (the fixture carries it, when the
# host can set security.selinux) or resolved (matchpathcon, when installed) —
# with neither, the host cannot resolve labels at all and the check degrades
# to the default it was always going to produce.
if command -v debugfs >/dev/null 2>&1; then
  got="$(debugfs -R 'ea_get /system/bin/init security.selinux' "$IMG" 2>/dev/null \
        | sed -n 's/.*= *"//;s/"$//p' | tr -d '\000' | head -n1)"
  # does the fixture IMAGE carry a label for init at all? mke2fs -d drops
  # xattrs, so a setfattr on the fsroot is not evidence — read the image. No
  # label there and no matchpathcon means the host cannot resolve labels, and
  # the image degrades to the documented system_file default.
  fx="$(debugfs -R 'ea_get /system/bin/init security.selinux' "$WORK/system.img" 2>/dev/null \
        | sed -n 's/.*= *"//;s/"$//p' | tr -d '\000')"
  if [ "$got" = "u:object_r:init_exec:s0" ]; then
    pass "ext4 image labels /system/bin/init init_exec"
  elif [ -z "$fx" ] && ! command -v matchpathcon >/dev/null 2>&1; then
    pass "ext4 label check degraded (no fixture label, no matchpathcon)"
    [ "$got" = "u:object_r:system_file:s0" ] || fail "ext4 /system/bin/init label is '$got' (neither init_exec nor the documented system_file default)"
  else
    fail "ext4 /system/bin/init label is '$got' (want u:object_r:init_exec:s0 — the matchpathcon fallback used to yield the system_file default)"
  fi
fi

echo "-- data-apps diversion"
DATA="$IMG.data-apps"
if [ -f "$DATA/manifest.jsonl" ]; then
  if jq -e 'select(.package == "dataapp") | .install_mode == "oneshot"' "$DATA/manifest.jsonl" >/dev/null 2>&1; then
    pass "dataapp diverted to /data as oneshot"
  else
    fail "dataapp manifest: $(cat "$DATA/manifest.jsonl")"
  fi
  if [ -f "$DATA/dataapp/g0-framework.jar" ]; then
    pass "dataapp payload staged in .data-apps/"
  else
    fail "dataapp payload missing from .data-apps/"
  fi
else
  fail "no data-apps manifest: partition = data did not divert the app"
fi

echo "-- fs_config paths are partition-relative (absolute)"
FSC="$(find "$BEDROCK_HOME/staging" -name fs_config -type f | head -n1)"
# uid/gid in fs_config are the *fixture image's* ownership — whoever built the
# fixture (0 under fakeroot, the runner otherwise). Read them out of the image
# itself rather than assuming anything: that is the exact thing fs_config must
# mirror. (stat on the fsroot would disagree whenever the fixture ran under
# fakeroot.)
FIX_UID="$(debugfs -R "stat /system/bin/init" "$WORK/system.img" 2>/dev/null | awk '/^User:/{print $2; exit}')"
FIX_GID="$(debugfs -R "stat /system/bin/init" "$WORK/system.img" 2>/dev/null | awk '/^Group:/{print $2; exit}')"
[ -n "$FIX_UID" ] || FIX_UID=0
[ -n "$FIX_GID" ] || FIX_GID=0
if [ -n "$FSC" ]; then
  # mode may be written 755 or 0755: both are the same octal to make_ext4fs
  if grep -q "^/system/bin/init $FIX_UID $FIX_GID 0*755" "$FSC"; then
    pass "fs_config: /system/bin/init $FIX_UID $FIX_GID 755 (ownership from the image)"
  else
    fail "fs_config has no '/system/bin/init $FIX_UID $FIX_GID 755' entry: $(grep -m3 'init' "$FSC" || true)"
  fi
  if grep -Eq "^/init [0-9]+ [0-9]+ 0*777" "$FSC"; then
    pass "fs_config covers the root layer (/init as a symlink, 777)"
  else
    fail "fs_config misses the root layer (/init): $(grep -m3 '^/init' "$FSC" || true)"
  fi
  if grep -q "^/system/system_ext/priv-app/SystemUI/SystemUI.apk $FIX_UID $FIX_GID" "$FSC"; then
    pass "fs_config covers system_ext content"
  else
    fail "fs_config misses system_ext content"
  fi
else
  fail "no fs_config written by the build"
fi

echo "-- metadata"
META="$IMG.bedrock-meta.json"
if [ -f "$META" ]; then
  if [ "$(jq '.plan.packages | length' "$META")" = 4 ]; then
    pass "meta records the 4-package plan"
  else
    fail "meta plan: $(jq -c '[.plan.packages[].name]' "$META")"
  fi
  if [ "$(jq '.data_apps | length' "$META")" = 1 ]; then
    pass "meta records the diverted data app"
  else
    fail "meta data_apps: $(jq -c '.data_apps' "$META")"
  fi
else
  fail "no build metadata written"
fi

echo "-- erofs build (--format erofs)"
# The whole class of bugs this guards against, all erofs-only, all invisible to
# the ext4 flow above:
#   * mkfs.erofs labels by rule matching ONLY: it discards the staging tree's
#     own security.selinux xattrs and leaves paths with no rule unlabeled
#     (unlabeled_t on an enforcing device). The fixture's contexts cover
#     exactly two paths — the root, /init and the bedrock-seeded files have no
#     rule at all, and must still come out labeled.
#   * ownership: mkfs.erofs applies no fs_config unless the distro build
#     advertises --fs-config-file (most do not); bedrock must apply it under
#     fakeroot instead, or every inode lands owned by the build user.
#     /system/bin/sh ships 0:2000 in the fixture image.
#   * meta must record format: erofs.
if command -v mkfs.erofs >/dev/null 2>&1 && command -v dump.erofs >/dev/null 2>&1 \
   && command -v fakeroot >/dev/null 2>&1; then
  EIMG="$WORK/out-erofs/system.img"
  if bash "$BEDROCK" build -o "$EIMG" --format erofs >"$WORK/build-erofs.log" 2>&1; then
    pass "erofs build succeeded"
  else
    fail "erofs build failed"; sed 's/^/    /' "$WORK/build-erofs.log"
  fi
  [ -s "$EIMG" ] || fail "no erofs image written"
  if [ "$(jq -r '.format // ""' "$EIMG.bedrock-meta.json" 2>/dev/null)" = "erofs" ]; then
    pass "meta records format erofs"
  else
    fail "erofs meta format: $(jq -r '.format // "?"' "$EIMG.bedrock-meta.json" 2>/dev/null)"
  fi
  # ownership from fs_config, not from the build user
  got="$(dump.erofs --path /system/bin/sh "$EIMG" 2>/dev/null | awk '/^Uid:/{print $2, $4}')"
  if [ "$got" = "0 2000" ]; then
    pass "erofs: /system/bin/sh owned 0:2000 (fs_config applied)"
  else
    fail "erofs: /system/bin/sh ownership '$got' (want 0 2000 — fs_config must be applied under fakeroot when mkfs.erofs lacks --fs-config-file)"
  fi
  # labels for paths no rule covers: the partition root, the boot layer's
  # /init symlink, the bedrock-seeded files, and a plain GSI file. dump.erofs
  # prints "Inode size: N   Xattr size: M" — M > 0 means the inode carries
  # xattrs; erofs pools identical labels into a shared store, so a shared
  # reference (small M) is as labeled as an inline value (large M).
  for p in / /init /system/etc/bedrock/world /system/etc/hosts; do
    sz="$(dump.erofs --path "$p" "$EIMG" 2>/dev/null | sed -n 's/.*Xattr size: //p')"
    if [ -n "$sz" ] && [ "$sz" -gt 0 ] 2>/dev/null; then
      pass "erofs: $p carries a SELinux label (xattr size $sz)"
    else
      fail "erofs: $p is unlabeled — mkfs.erofs leaves rule-less paths unlabeled, so bedrock must append an exact per-path entry"
    fi
  done
  if command -v fsck.erofs >/dev/null 2>&1 && fsck.erofs "$EIMG" >/dev/null 2>&1; then
    pass "fsck.erofs accepts the image"
  else
    fail "fsck.erofs rejects the built erofs image"
  fi
  # verify needs erofsfuse to mount erofs, and distro erofs-utils usually ship
  # without it — tolerate exactly that, nothing else
  if bash "$BEDROCK" verify "$EIMG" >"$WORK/verify-erofs.log" 2>&1; then
    pass "erofs verify OK"
  elif grep -q "erofsfuse" "$WORK/verify-erofs.log"; then
    pass "erofs verify skipped (no erofsfuse in this erofs-utils build)"
  else
    fail "erofs verify failed"; sed 's/^/    /' "$WORK/verify-erofs.log"
  fi
else
  echo "  SKIP: mkfs.erofs / dump.erofs not available (install erofs-utils)"
fi

echo "-- native fetch: a wrong pinned sha256 is refused"
sed "s/$DROP_SHA/deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef/" "$REPO/bedrock/native.pkg" \
  | sed 's/name        = "native"/name        = "native-bad"/' > "$REPO/bedrock/native-bad.pkg"
if bash "$BEDROCK" repo sync fixture >"$WORK/sync-bad.log" 2>&1 \
   && bash "$BEDROCK" install native-bad@18 >"$WORK/install-bad.log" 2>&1; then :; fi
if bash "$BEDROCK" build >"$WORK/build-bad.log" 2>&1; then
  fail "build with a wrong pinned sha256 succeeded"
else
  if grep -q "sha256 mismatch" "$WORK/build-bad.log"; then
    pass "wrong pinned sha256 refused"
  else
    fail "build failed for the wrong reason"; sed 's/^/    /' "$WORK/build-bad.log"
  fi
fi
rm -f "$REPO/bedrock/native-bad.pkg"
bash "$BEDROCK" repo sync fixture >"$WORK/sync3.log" 2>&1 || true

echo "-- verify"
if bash "$BEDROCK" verify "$IMG" >"$WORK/verify.log" 2>&1; then
  pass "verify OK"
else
  # Without FUSE (/dev/fuse) verify cannot mount the image at all; the content
  # checks above already ran over the debugfs fallback, so tolerate exactly that.
  if grep -q "could not mount" "$WORK/verify.log"; then
    pass "verify skipped (no FUSE in this environment; image inspected via debugfs)"
  # Without CAP_SYS_ADMIN the staging tree cannot carry security.selinux, so a
  # non-root run must fail for that reason and no other.
  elif grep -q "lack a security.selinux label" "$WORK/verify.log"; then
    pass "verify failed only on labeling (unprivileged run)"
    if grep -Eq "build.prop missing|init.rc missing|bin/init missing|missing from the system tree" "$WORK/verify.log"; then
      fail "verify found a real layout problem: $(grep -E 'build.prop|init.rc|bin/init|missing from' "$WORK/verify.log" | head -n3)"
    fi
  else
    fail "verify failed"; sed 's/^/    /' "$WORK/verify.log"
  fi
fi

echo "-- --no-odex drops AOT caches from the image"
bash "$BEDROCK" remove native-bad >"$WORK/remove-bad.log" 2>&1 || true
# The fixture carries an oat dir with odex/vdex under priv-app (the plan grabs
# priv-app), so a --no-odex build must ship none of it, and the fs_config must
# not mention the pruned paths either.
NOODEX="$WORK/out/system-no-odex.img"
if bash "$BEDROCK" build --no-odex -o "$NOODEX" >"$WORK/build-no-odex.log" 2>&1; then
  pass "--no-odex build succeeded"
else
  fail "--no-odex build failed"; sed 's/^/    /' "$WORK/build-no-odex.log"
fi
if debugfs -R 'ls -l "/system/priv-app/Settings"' "$NOODEX" 2>/dev/null | grep -q "oat"; then
  fail "--no-odex image still carries an oat dir"
else
  pass "--no-odex image has no oat dir"
fi
if debugfs -R 'ls -lR "/system/priv-app"' "$NOODEX" 2>/dev/null | grep -Eq "odex|vdex"; then
  fail "--no-odex image still carries odex/vdex"
else
  pass "--no-odex image has no odex/vdex"
fi
if grep -qE "no-odex: dropped [1-9]" "$WORK/build-no-odex.log"; then
  pass "--no-odex reports what it dropped"
else
  fail "--no-odex dropped nothing (fixture has no oat content?)"
fi

echo "-- --max-size clamps the image and is enforced"
MAXOK="$WORK/out/system-max.img"
if bash "$BEDROCK" build --max-size 128M -o "$MAXOK" >"$WORK/build-max.log" 2>&1; then
  pass "--max-size build succeeded"
else
  fail "--max-size build failed"; sed 's/^/    /' "$WORK/build-max.log"
fi
if [ -s "$MAXOK" ] && [ "$(stat -c %s "$MAXOK")" -le $((128 * 1024 * 1024)) ]; then
  pass "image within --max-size ($(stat -c %s "$MAXOK") bytes)"
else
  fail "image exceeds --max-size"
fi
MINTINY="$WORK/out/system-too-big.img"
if bash "$BEDROCK" build --max-size 1M -o "$MINTINY" >"$WORK/build-maxtiny.log" 2>&1; then
  fail "build with an impossible --max-size succeeded"
else
  if grep -q "cannot hold the content" "$WORK/build-maxtiny.log"; then
    pass "impossible --max-size refused with content guidance"
  else
    fail "impossible --max-size failed for the wrong reason"; sed 's/^/    /' "$WORK/build-maxtiny.log"
  fi
fi
if [ -e "$MINTINY" ]; then
  fail "refused --max-size build left an artifact behind"
else
  pass "refused --max-size build leaves no artifact"
fi

echo "-- --no-bundle skips the /data APK bundle"
NOBUNDLE="$WORK/out/system-no-bundle.img"
if bash "$BEDROCK" build --no-bundle -o "$NOBUNDLE" >"$WORK/build-nobundle.log" 2>&1; then
  if grep -q "no-bundle" "$WORK/build-nobundle.log"; then
    pass "--no-bundle build succeeded with a note"
  else
    pass "--no-bundle build succeeded"
  fi
else
  fail "--no-bundle build failed"; sed 's/^/    /' "$WORK/build-nobundle.log"
fi
# debugfs exits 0 even for a missing path; its output is the verdict
if debugfs -R 'ls -l "/system/etc/bedrock/data-apps"' "$NOBUNDLE" 2>&1 | grep -q "File not found"; then
  pass "--no-bundle image carries no data-apps bundle"
else
  fail "--no-bundle image still bundles data apps"
fi

echo "-- --keep-flattened-apex keeps both apex forms"
KEEPF="$WORK/out/system-keep-apex.img"
if bash "$BEDROCK" build --keep-flattened-apex -o "$KEEPF" >"$WORK/build-keepapex.log" 2>&1; then
  pass "--keep-flattened-apex build succeeded"
else
  fail "--keep-flattened-apex build failed"; sed 's/^/    /' "$WORK/build-keepapex.log"
fi
if debugfs -R "ls -l /system/system_ext/apex/com.android.art" "$KEEPF" 2>&1 | grep -q "apex_manifest"; then
  pass "--keep-flattened-apex image carries the flattened tree"
else
  fail "--keep-flattened-apex image lost the flattened tree"
fi
if grep -q "keep-flattened-apex: flattened apex trees kept" "$WORK/build-keepapex.log"; then
  pass "--keep-flattened-apex notes the choice"
else
  fail "--keep-flattened-apex choice not reported"
fi

echo "-- bedrock-dedup (only when the host utility is built)"
if command -v bedrock-dedup >/dev/null 2>&1; then
  DIMG="$WORK/out/system-dedup.img"
  cp "$IMG" "$DIMG"
  if bedrock-dedup "$DIMG" >"$WORK/dedup.log" 2>&1; then
    pass "bedrock-dedup ran clean"
  else
    fail "bedrock-dedup failed"; sed 's/^/    /' "$WORK/dedup.log"
  fi
  if e2fsck -fy "$DIMG" >/dev/null 2>&1 && e2fsck -fn "$DIMG" >/dev/null 2>&1; then
    pass "post-dedup fsck clean"
  else
    fail "post-dedup fsck failed"
  fi
  # content spot check: the deduped image must read back identically
  for f in system/bin/init system/build.prop system/priv-app/Settings/Settings.apk; do
    if debugfs -R "dump /$f $WORK/dedup-check" "$DIMG" >/dev/null 2>&1 \
       && debugfs -R "dump /$f $WORK/orig-check" "$IMG" >/dev/null 2>&1 \
       && cmp -s "$WORK/dedup-check" "$WORK/orig-check"; then
      pass "dedup preserved $f"
    else
      fail "dedup changed $f"
    fi
  done
  dumpe2fs -h "$DIMG" 2>/dev/null | grep -q shared_blocks \
    && pass "shared_blocks flag set like the source GSI" \
    || fail "shared_blocks flag missing"
else
  pass "bedrock-dedup not built; skipped (see tools/)"
fi

echo
if [ "$FAIL" = 0 ]; then echo "test/build: ALL PASS"; else echo "test/build: FAILURES"; exit 1; fi

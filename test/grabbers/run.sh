#!/usr/bin/env bash
# Runs the gsi grabber.
#
# Two sections, because they verify different things:
#
#   1. "extract backend, stubbed" runs everywhere: a stub debugfs stands in for
#      the real one and answers the commands the grabber uses (stat, rdump, and
#      a "-f" command file of stats) from a manifest, including file
#      capabilities. That is how the extraction path, the ownership and
#      capabilities it declares, and the resolution rules are tested without
#      e2fsprogs, root or FUSE.
#   2. "real tools" needs mke2fs: a fixture ext4 GSI, read with the real
#      extractor and (when FUSE is present) the mount backend. It is skipped
#      when the tools are missing, which is what happens on a machine without
#      e2fsprogs.
set -Eeuo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
GSI="$ROOT/grabbers/gsi.sh"
FAIL=0
pass(){ printf '  PASS: %s\n' "$*"; }
fail(){ printf '  FAIL: %s\n' "$*"; FAIL=1; }
show(){ sed 's/^/    /' "$1" 2>/dev/null | tail -n 12; }

for t in sha256sum jq curl; do
  command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not available"; exit 0; }
done

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "== grabber fixture test =="

# =========================================================== 1. stub extractor
# A "filesystem" is a directory plus a manifest of uid/gid/mode, and a file with
# an ext4 magic at offset 1080 is enough for the grabber to call it an image.
FS="$WORK/fs"
mkdir -p "$FS/bin" "$FS/etc" "$FS/priv-app/Foo" "$WORK/stub" "$WORK/cache" "$WORK/out"
printf '#!/system/bin/sh\necho init\n' > "$FS/bin/init"
printf 'ro.build.version.release=18\n' > "$FS/etc/build.prop"
printf 'extra\n' > "$FS/etc/extra.conf"
printf 'placeholder\n' > "$FS/priv-app/Foo/Foo.apk"
mkdir -p "$FS/apex/com.android.flat/bin"
printf 'art apex payload\n' > "$FS/apex/com.android.art.apex"
printf 'capex payload\n' > "$FS/apex/com.android.capexonly.capex"
printf 'flattened dex2oat\n' > "$FS/apex/com.android.flat/bin/dex2oat"
printf '#!/system/bin/toybox\n' > "$FS/bin/toybox"
printf 'bin\t0\t0\t040755\nbin/init\t0\t2000\t0100755\nbin/toybox\t0\t0\t0100755\netc\t0\t0\t040755\netc/build.prop\t0\t0\t0100644\netc/extra.conf\t0\t1000\t0100640\npriv-app\t0\t0\t040755\npriv-app/Foo\t0\t0\t040755\npriv-app/Foo/Foo.apk\t0\t0\t0100644\n' > "$FS/.meta"
# cap_net_bind_service (0x1000), vfs_cap_revision_2: the blob an ext4 inode
# carries in security.capability, which no unprivileged copy can reproduce
printf 'bin/toybox\t01 00 00 02 00 10 00 00 00 00 00 00 00 00 00 00 00 00 00 00\n' > "$FS/.caps"

cat > "$WORK/stub/debugfs" <<'STUB'
#!/usr/bin/env bash
# stub debugfs: the commands grabbers/gsi.sh uses, answered from a model.
#   -f FILE   run a command file, echoing each command the way the real one does
#   -R CMD    run one command
# The echo is part of the contract: the grabber's batched stat pass finds each
# path in the "debugfs: stat "<path>"" line that precedes its output.
set -euo pipefail
model="${STUB_FS:?}"; img=""; cmd=""; batch=""
while [ $# -gt 0 ]; do
  case "$1" in
    -R) cmd="$2"; shift 2 ;;
    -f) batch="$2"; shift 2 ;;
    -w) shift ;;
    *)  img="$1"; shift ;;
  esac
done
[ -f "$img" ] || { echo "debugfs: no such image" >&2; exit 1; }
trim(){ local p="${1#./}"; case "$p" in "."|"/") p="." ;; *) p="${p#/}" ;; esac; printf '%s' "$p"; }
attr_of(){ awk -F'\t' -v p="$(trim "$1")" '$1==p{print $2"\t"$3"\t"$4; f=1} END{if(!f) print "0\t0\t0644"}' "$model/.meta"; }
ino_of(){ awk -F'\t' -v p="$(trim "$1")" '$1==p{print 100+NR; f=1} END{if(!f) print 999}' "$model/.meta"; }
caps_of(){ awk -F'\t' -v p="$(trim "$1")" '$1==p{print $2}' "$model/.caps" 2>/dev/null || true; }
# the real debugfs stat prints the inode's type; the grabber's resolution
# reads it (a tree grab must land on a real directory, never a symlink)
type_of(){ local p="$model/$(trim "$1")"; if [ "$p" = "$model/." ] || [ -d "$p" ]; then printf directory; elif [ -L "$p" ]; then printf symlink; else printf regular; fi; }
run(){ # one command, prints what the real debugfs would print
  case "$1" in
    stat\ *)
      local rel uid gid mode cap
      rel="$(trim "$(printf '%s' "$1" | sed 's/^stat "\(.*\)"$/\1/')")"
      if [ "$rel" != "." ] && [ ! -e "$model/$rel" ] && [ ! -L "$model/$rel" ]; then
        echo "stat: File not found by ext2_lookup" >&2; return 1
      fi
      read -r uid gid mode <<< "$(attr_of "$rel")"
      # real debugfs prints "Mode:  0%03o": permission bits only, four digits
      printf 'Inode: %s   Type: %s    Mode:  0%03o   Flags: 0x0\nUser: %5s   Group: %5s   Size: 0\n' \
        "$(ino_of "$rel")" "$(type_of "$rel")" "$(( 8#${mode} & 07777 ))" "$uid" "$gid"
      cap="$(caps_of "$rel")"
      if [ -n "$cap" ]; then
        printf 'Extended attributes:\n  security.capability (20) = %s \n' "$cap"
      fi
      ;;
    rdump\ *)
      local src dst rel
      src="$(printf '%s' "$1" | sed 's/^rdump "\([^"]*\)" "\(.*\)"$/\1/')"
      dst="$(printf '%s' "$1" | sed 's/^rdump "\([^"]*\)" "\(.*\)"$/\2/')"
      rel="$(trim "$src")"
      # -L: the real rdump happily dumps a (dangling) symlink; the device-root
      # layout test below depends on the stub reproducing exactly that
      [ -e "$model/$rel" ] || [ -L "$model/$rel" ] || { echo "rdump: File not found" >&2; return 1; }
      # the dump-cache test counts rdumps per path in $STUB_LOG (if set)
      if [ -n "${STUB_LOG:-}" ]; then printf 'rdump %s\n' "$rel" >> "$STUB_LOG"; fi
      mkdir -p "$dst"
      if [ "$rel" = "." ]; then cp -a "$model/." "$dst/"; rm -f "$dst/.meta" "$dst/.caps"
      else cp -a "$model/$rel" "$dst/"; fi
      ;;
    ls\ *)
      # one line per entry, name in field 9 — the shape the grabber's root-layer
      # listing parses (mode fields are ignored there)
      local lsrc lrel
      lsrc="$(printf '%s' "$1" | sed 's/^ls -l "\(.*\)"$/\1/; s/^ls "\(.*\)"$/\1/')"
      lrel="$(trim "$lsrc")"
      if [ "$lrel" = "." ]; then lsrc="$model"; else lsrc="$model/$lrel"; fi
      [ -d "$lsrc" ] || { echo "ls: File not found" >&2; return 1; }
      local ent bn i=0
      while IFS= read -r -d '' ent; do
        bn="$(basename "$ent")"
        case "$bn" in .meta|.caps) continue ;; esac
        i=$((i + 1))
        printf '%6d 040755 (2)      0      0    4096  1-Jan-2009 08:00 %s\n' "$((100 + i))" "$bn"
      done < <(find "$lsrc" -mindepth 1 -maxdepth 1 -print0 | sort -z)
      ;;
    *) echo "stub debugfs: unsupported command: $1" >&2; return 1 ;;
  esac
}
if [ -n "$batch" ]; then
  # like the real thing: run every command, report "file not found" and carry on
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    printf 'debugfs: %s\n' "$line"
    run "$line" || true
  done < "$batch"
  exit 0
fi
[ -n "$cmd" ] || exit 1
printf 'debugfs: %s\n' "$cmd" >&2
run "$cmd"
STUB
chmod 0755 "$WORK/stub/debugfs"

# a "system.img": nothing but the ext4 magic the grabber sniffs for
python3 - "$WORK/system.img" <<'PY'
import sys
d = bytearray(4096)
d[1080:1082] = bytes([0x53, 0xef])
open(sys.argv[1], "wb").write(bytes(d))
PY
IMG_SHA="$(sha256sum "$WORK/system.img" | awk '{print $1}')"

# a bare image, not a zip: `bedrock build --gsi system.img` has to work
grab(){ # FROM TO MODE [extra env...] (extra env last, so it can override)
  local from="$1" to="$2" mode="$3"; shift 3
  rm -rf "$WORK/out" "$WORK/out.meta"; mkdir -p "$WORK/out"
  env STUB_FS="$FS" PATH="$WORK/stub:$PATH" \
    SOURCE_KIND=gsi SOURCE_URL="file://$WORK/system.img" SOURCE_SHA256="$IMG_SHA" \
    CACHE="$WORK/cache" OUT="$WORK/out" ANDROID_VERSION=18 \
    GRAB_ARGS='{}' GRAB_FROM="$from" GRAB_TO="$to" GRAB_MODE="$mode" \
    GRAB_META="$WORK/out.meta" "$@" \
    bash "$GSI" >"$WORK/grab.log" 2>&1
}

echo "-- extract backend: tree grab from a bare image (no zip, no mount)"
if grab /system/bin /system/bin tree; then
  pass "grabber read a bare system.img"
else
  fail "grabber failed"; show "$WORK/grab.log"
fi
if grep -q "extract" "$WORK/grab.log"; then pass "used the extract backend"; else fail "backend not reported"; fi
if [ "$(cat "$WORK/out/system/bin/init" 2>/dev/null | tail -n1)" = "echo init" ]; then
  pass "content extracted"
else
  fail "content wrong: $(cat "$WORK/out/system/bin/init" 2>/dev/null)"
fi
if [ -f "$WORK/out.meta" ] && grep -qx "init 0 2000 0755" "$WORK/out.meta"; then
  pass "ownership read back out of the image (root:shell, not 0:0)"
else
  fail "ownership not declared: $(tr '\n' ' ' < "$WORK/out.meta" 2>/dev/null)"
fi

echo "-- extract backend: nested tree, mode and ownership per path"
if grab /system/priv-app /system/priv-app tree \
   && [ -f "$WORK/out/system/priv-app/Foo/Foo.apk" ] \
   && grep -qx "Foo/Foo.apk 0 0 0644" "$WORK/out.meta"; then
  pass "nested paths carry their own uid/gid/mode"
else
  fail "nested grab wrong"; show "$WORK/grab.log"
fi

echo "-- extract backend: file capabilities come with the ownership"
if grab /system/bin /system/bin tree \
   && grep -qx "toybox 0 0 0755 capabilities=0x00001000" "$WORK/out.meta"; then
  pass "capability declared as capabilities=0x00001000"
else
  fail "capability lost: $(tr '\n' ' ' < "$WORK/out.meta" 2>/dev/null)"
fi

echo "-- extract backend: include filter still applies"
if grab /system/etc /system/etc tree GRAB_INCLUDE='build.prop' \
   && [ -f "$WORK/out/system/etc/build.prop" ] && [ ! -e "$WORK/out/system/etc/extra.conf" ]; then
  pass "include filter kept only build.prop"
else
  fail "include filter"; show "$WORK/grab.log"
fi

echo "-- extract backend: single file under a different name"
if grab /system/etc/build.prop /system/etc/g0-build.prop file \
   && [ -f "$WORK/out/system/etc/g0-build.prop" ] && [ ! -e "$WORK/out/system/etc/build.prop" ]; then
  pass "renamed to g0-build.prop"
else
  fail "rename not honoured: $(cd "$WORK/out" && find . -type f | tr '\n' ' ')"
fi

echo "-- APEX module mount point resolves to the packaged file"
# /system/apex/com.android.art exists only on a running device (apexd mounts
# the module there); the image carries com.android.art.apex. A tree grab of
# the mount-point spelling — the form that used to die with "path not found
# in the GSI" — must land the packaged file, suffix and all.
if grab /system/apex/com.android.art /system/apex/com.android.art tree \
   && [ -f "$WORK/out/system/apex/com.android.art.apex" ] \
   && [ ! -e "$WORK/out/system/apex/com.android.art" ] \
   && grep -qx "# bedrock-output: /system/apex/com.android.art.apex" "$WORK/out.meta"; then
  pass "mount-point tree grab landed com.android.art.apex and reported it to bedrock"
else
  fail "APEX mount-point grab"; show "$WORK/grab.log"
fi
if grab /apex/com.android.art /system/apex/com.android.art tree \
   && [ -f "$WORK/out/system/apex/com.android.art.apex" ]; then
  pass "/apex/<module> alias resolves to the packaged file"
else
  fail "/apex alias grab"; show "$WORK/grab.log"
fi
if grab /system/apex/com.android.capexonly /system/apex/com.android.capexonly tree \
   && [ -f "$WORK/out/system/apex/com.android.capexonly.capex" ]; then
  pass "compressed module landed as .capex (suffix preserved, not renamed to .apex)"
else
  fail "capex grab"; show "$WORK/grab.log"
fi
if grab /system/apex/com.android.capexonly.apex /system/apex/com.android.capexonly.apex file \
   && [ -f "$WORK/out/system/apex/com.android.capexonly.capex" ] \
   && [ ! -e "$WORK/out/system/apex/com.android.capexonly.apex" ]; then
  pass ".apex request against a .capex-only image landed the .capex under its real name"
else
  fail "apex->capex suffix resolution"; show "$WORK/grab.log"
fi
if grab /system/apex/com.android.flat /system/apex/com.android.flat tree \
   && [ -f "$WORK/out/system/apex/com.android.flat/bin/dex2oat" ]; then
  pass "flattened module directory still grabs as a tree"
else
  fail "flattened APEX grab"; show "$WORK/grab.log"
fi
if grab /system/apex/com.android.art/bin/dex2oat /system/apex/com.android.art/bin/dex2oat file; then
  fail "inside-payload grab claimed success on a packed image"
elif grep -q "inside the com.android.art APEX payload" "$WORK/grab.log"; then
  pass "inside-payload path fails with an actionable explanation, not a bare not-found"
else
  fail "inside-payload diagnostic missing"; show "$WORK/grab.log"
fi
if grab /system/apex/com.android.art/bin/dex2oat /system/apex/com.android.art/bin/dex2oat file GRAB_ARGS='{"optional":true}' \
   && grep -q "optional grab: /system/apex/com.android.art/bin/dex2oat not present" "$WORK/grab.log" \
   && grep -q "APEX payload" "$WORK/grab.log"; then
  pass "optional inside-payload grab skips cleanly"
else
  fail "optional inside-payload grab"; show "$WORK/grab.log"
fi
if grab /system/apex/com.android.nosuchmodule /system/apex/com.android.nosuchmodule tree; then
  fail "grab of a module the image does not carry claimed success"
elif grep -q "path not found in the GSI: /system/apex/com.android.nosuchmodule" "$WORK/grab.log" \
   && grep -q "tried:" "$WORK/grab.log"; then
  pass "missing APEX module reports the candidates it tried"
else
  fail "missing-module diagnostic"; show "$WORK/grab.log"
fi

echo "-- extract backend: zip of the same image"
( cd "$WORK" && zip -q gsi.zip system.img ) 2>/dev/null || true
if [ -f "$WORK/gsi.zip" ]; then
  ZIP_SHA="$(sha256sum "$WORK/gsi.zip" | awk '{print $1}')"
  rm -rf "$WORK/out" "$WORK/out.meta"; mkdir -p "$WORK/out"
  if STUB_FS="$FS" PATH="$WORK/stub:$PATH" SOURCE_KIND=gsi SOURCE_URL="file://$WORK/gsi.zip" \
     SOURCE_SHA256="$ZIP_SHA" CACHE="$WORK/cache2" OUT="$WORK/out" ANDROID_VERSION=18 \
     GRAB_ARGS='{}' GRAB_FROM=/system/etc GRAB_TO=/system/etc GRAB_MODE=tree \
     GRAB_META="$WORK/out.meta" bash "$GSI" >"$WORK/zip.log" 2>&1 \
     && [ -f "$WORK/out/system/etc/build.prop" ]; then
    pass "zip containing system.img"
  else
    fail "zip path"; show "$WORK/zip.log"
  fi
else
  echo "  note: zip not installed; zip path skipped"
fi

echo "-- extracted images are cached: the zip is unpacked once, not per grab"
# bedrock runs the grabber once per grab and a plan grabs one GSI dozens of
# times. The unpacked + converted system.img must therefore survive a grab
# in the source's cache entry and be read from there by the next one — which
# is also what keeps it around for the whole build (bedrock removes the entry
# only when the build is done, unless --cache).
if [ -f "$WORK/gsi.zip" ]; then
  rm -rf "$WORK/out" "$WORK/out.meta"; mkdir -p "$WORK/out"
  if STUB_FS="$FS" PATH="$WORK/stub:$PATH" SOURCE_KIND=gsi SOURCE_URL="file://$WORK/gsi.zip" \
     SOURCE_SHA256="$ZIP_SHA" CACHE="$WORK/cache2" OUT="$WORK/out" ANDROID_VERSION=18 \
     GRAB_ARGS='{}' GRAB_FROM=/system/bin GRAB_TO=/system/bin GRAB_MODE=tree \
     GRAB_META="$WORK/out.meta" bash "$GSI" >"$WORK/zip2.log" 2>&1 \
     && grep -q "using cached extracted GSI images" "$WORK/zip2.log" \
     && [ -s "$WORK/cache2/files/$ZIP_SHA/extracted/raw/system.img" ] \
     && [ "$(cat "$WORK/out/system/bin/init" 2>/dev/null | tail -n1)" = "echo init" ]; then
    pass "second grab reused the extracted system.img (no re-unzip), still there after the grab"
  else
    fail "extracted-image cache not reused"; show "$WORK/zip2.log"
  fi

  echo "-- a damaged extracted cache is rebuilt, not trusted"
  rm -f "$WORK/cache2/files/$ZIP_SHA/extracted/raw/system.img"
  rm -rf "$WORK/out" "$WORK/out.meta"; mkdir -p "$WORK/out"
  if STUB_FS="$FS" PATH="$WORK/stub:$PATH" SOURCE_KIND=gsi SOURCE_URL="file://$WORK/gsi.zip" \
     SOURCE_SHA256="$ZIP_SHA" CACHE="$WORK/cache2" OUT="$WORK/out" ANDROID_VERSION=18 \
     GRAB_ARGS='{}' GRAB_FROM=/system/etc GRAB_TO=/system/etc GRAB_MODE=tree \
     GRAB_META="$WORK/out.meta" bash "$GSI" >"$WORK/zip3.log" 2>&1 \
     && grep -q "extracting GSI archive into the cache" "$WORK/zip3.log" \
     && [ -s "$WORK/cache2/files/$ZIP_SHA/extracted/raw/system.img" ] \
     && [ -f "$WORK/out/system/etc/build.prop" ]; then
    pass "missing raw image -> re-extracted once, content intact"
  else
    fail "damaged extracted cache not rebuilt"; show "$WORK/zip3.log"
  fi
fi

echo "-- device-root layout: compat symlinks at the image root must never win"
# What Google's GSI zips ship (Android 13 and up): the image root is the
# DEVICE root /, the real system tree lives under system/, and bin/etc/init
# are symlinks pointing INTO the image — dangling on the build host, exactly
# like in the real GSI. Grabbing /system/bin through the image root would
# copy the dangling symlink and die with "extraction ... did not produce a
# directory"; the resolution has to find system/bin instead.
DR="$WORK/devroot"
mkdir -p "$DR/system/bin" "$DR/system/etc" "$DR/system/system_ext/priv-app/SysUI" "$DR/system/apex" \
         "$WORK/cache-d" "$WORK/out-d"
printf 'art apex payload\n' > "$DR/system/apex/com.android.art.apex"
printf 'real init\n' > "$DR/system/bin/init"
printf 'ro.build.version.release=18\n' > "$DR/system/etc/build.prop"
printf 'ui apk\n' > "$DR/system/system_ext/priv-app/SysUI/SysUI.apk"
ln -s /system/bin "$DR/bin"
ln -s /system/etc "$DR/etc"
ln -s /system/bin/init "$DR/init"
printf '.\t0\t0\t040755\nbin\t0\t0\t0120777\netc\t0\t0\t0120777\ninit\t0\t0\t0120777\nsystem/bin\t0\t2000\t040755\nsystem/bin/init\t0\t0\t0100755\nsystem/etc\t0\t0\t040755\nsystem/etc/build.prop\t0\t0\t0100644\nsystem/system_ext\t0\t0\t040755\nsystem/system_ext/priv-app\t0\t0\t040755\nsystem/system_ext/priv-app/SysUI\t0\t0\t040755\nsystem/system_ext/priv-app/SysUI/SysUI.apk\t0\t0\t0100644\n' > "$DR/.meta"
grabdr(){ # FROM TO MODE [env...]
  local from="$1" to="$2" mode="$3"; shift 3
  rm -rf "$WORK/out-d" "$WORK/out-d.meta"; mkdir -p "$WORK/out-d"
  env "$@" STUB_FS="$DR" PATH="$WORK/stub:$PATH" \
    SOURCE_KIND=gsi SOURCE_URL="file://$WORK/system.img" SOURCE_SHA256="$IMG_SHA" \
    CACHE="$WORK/cache-d" OUT="$WORK/out-d" ANDROID_VERSION=18 \
    GRAB_ARGS='{}' GRAB_FROM="$from" GRAB_TO="$to" GRAB_MODE="$mode" \
    GRAB_META="$WORK/out-d.meta" \
    bash "$GSI" >"$WORK/grabd.log" 2>&1
}
if grabdr /system/bin /system/bin tree \
   && grep -q "device-root image" "$WORK/grabd.log" \
   && [ ! -L "$WORK/out-d/system/bin" ] \
   && [ "$(cat "$WORK/out-d/system/bin/init" 2>/dev/null)" = "real init" ]; then
  pass "tree grab landed the real system/bin tree"
else
  fail "device-root tree grab"; show "$WORK/grabd.log"
fi
if [ -f "$WORK/out-d.meta" ] && grep -qx ". 0 2000 0755" "$WORK/out-d.meta" \
   && grep -Eq "^init 0 0 0755( context=[^ ]+)?$" "$WORK/out-d.meta"; then
  pass "device-root tree ownership read from the image"
else
  fail "device-root ownership: $(tr '\n' ' ' < "$WORK/out-d.meta" 2>/dev/null)"
fi
if grabdr /system/etc/build.prop /system/etc/build.prop file \
   && [ "$(cat "$WORK/out-d/system/etc/build.prop" 2>/dev/null)" = "ro.build.version.release=18" ]; then
  pass "file grab resolves under system/ in a device-root image"
else
  fail "device-root file grab"; show "$WORK/grabd.log"
fi
if grabdr /system/system_ext/priv-app /system/system_ext/priv-app tree \
   && [ -f "$WORK/out-d/system/system_ext/priv-app/SysUI/SysUI.apk" ]; then
  pass "flattened system_ext tree resolves under system/"
else
  fail "device-root system_ext grab"; show "$WORK/grabd.log"
fi
# the exact reported failure: Android 13+ device-root GSI, mount-point grab
if grabdr /system/apex/com.android.art /system/apex/com.android.art tree \
   && [ -f "$WORK/out-d/system/apex/com.android.art.apex" ] \
   && grep -q "APEX module mount point" "$WORK/grabd.log"; then
  pass "device-root: /system/apex/com.android.art mount point resolves to the packaged .apex under system/"
else
  fail "device-root APEX grab"; show "$WORK/grabd.log"
fi

echo "-- root-layer grab: the device-root boot layer"
# What android-base grabs so a composed image can mirror the source layout:
# every image-root entry beside the system tree itself (the compat symlinks,
# the mount-point dirs, root files) — and never a second copy of the tree.
if grabdr / / root \
   && [ -L "$WORK/out-d/init" ] && [ "$(readlink "$WORK/out-d/init" 2>/dev/null)" = "/system/bin/init" ] \
   && [ -L "$WORK/out-d/bin" ] && [ "$(readlink "$WORK/out-d/bin" 2>/dev/null)" = "/system/bin" ] \
   && [ ! -e "$WORK/out-d/system" ]; then
  pass "root grab landed the boot layer (init/bin/etc symlinks) without the system tree"
else
  fail "root-layer grab"; show "$WORK/grabd.log"
fi
if grep -q '^# bedrock-image-layout: device-root$' "$WORK/out-d.meta" 2>/dev/null \
   && grep -q '^init 0 0 0777' "$WORK/out-d.meta" 2>/dev/null \
   && grep -q '^\. 0 0 0755' "$WORK/out-d.meta" 2>/dev/null; then
  pass "root grab declared the device-root layout and per-entry metadata"
else
  fail "root-layer metadata: $(tr '\n' '|' < "$WORK/out-d.meta" 2>/dev/null)"
fi
# on a system-as-root source there is no separate layer: an optional root grab
# must match nothing, and a mandatory one must say why
rm -rf "$WORK/out-l" "$WORK/out-l.meta"; mkdir -p "$WORK/out-l"
if GRAB_ARGS='{"optional":true}' STUB_FS="$FS" PATH="$WORK/stub:$PATH" \
   SOURCE_KIND=gsi SOURCE_URL="file://$WORK/system.img" SOURCE_SHA256="$IMG_SHA" \
   CACHE="$WORK/cache" OUT="$WORK/out-l" ANDROID_VERSION=18 \
   GRAB_FROM=/ GRAB_TO=/ GRAB_MODE=root GRAB_META="$WORK/out-l.meta" \
   bash "$GSI" >"$WORK/grabl.log" 2>&1 \
   && [ ! -e "$WORK/out-l/bin" ]; then
  pass "optional root grab on a system-as-root source matches nothing"
else
  fail "optional root grab on system-as-root source"; show "$WORK/grabl.log"
fi
if ! GRAB_ARGS='{}' STUB_FS="$FS" PATH="$WORK/stub:$PATH" \
   SOURCE_KIND=gsi SOURCE_URL="file://$WORK/system.img" SOURCE_SHA256="$IMG_SHA" \
   CACHE="$WORK/cache" OUT="$WORK/out-l" ANDROID_VERSION=18 \
   GRAB_FROM=/ GRAB_TO=/ GRAB_MODE=root GRAB_META="$WORK/out-l.meta" \
   bash "$GSI" >"$WORK/grabl2.log" 2>&1 \
   && grep -q "no separate root layer" "$WORK/grabl2.log"; then
  pass "mandatory root grab on a system-as-root source is refused with an explanation"
else
  fail "mandatory root grab on system-as-root source"; show "$WORK/grabl2.log"
fi

echo "-- missing extractor is refused with an explanation"
if command -v debugfs >/dev/null 2>&1 || command -v fuse2fs >/dev/null 2>&1; then
  echo "  note: a real e2fsprogs is installed, so 'no extractor' cannot be simulated here"
else
  if PATH="$WORK/none:$PATH" STUB_FS="$FS" SOURCE_KIND=gsi SOURCE_URL="file://$WORK/system.img" \
     SOURCE_SHA256="$IMG_SHA" CACHE="$WORK/cache3" OUT="$WORK/out" GRAB_FROM=/system/etc \
     GRAB_TO=/system/etc GRAB_MODE=tree bash "$GSI" >"$WORK/notool.log" 2>&1; then
    fail "grabber claimed success with no filesystem tool"
  elif grep -q "install e2fsprogs" "$WORK/notool.log"; then
    pass "error says which package to install"
  else
    fail "unhelpful error"; show "$WORK/notool.log"
  fi
fi

echo "-- dumped subtrees are cached in the source entry, not re-extracted per grab"
# Regression: bedrock runs this grabber once per grab and a real plan dumps
# the same subtree dozens of times (26x /system/priv-app in a full plan).
# Each dump used to go to per-grab scratch that the exit trap deleted, so
# the image was re-read every time. The dumped object now stays in the
# source's cache entry for the whole build (and until bedrock drops the
# entry afterwards / --cache keeps it), and later grabs copy out of it.
RDUMP_LOG="$WORK/rdumps.log"; : > "$RDUMP_LOG"
if grab /system/etc /system/etc tree GRAB_INCLUDE='build.prop' \
   CACHE="$WORK/cache-dump" STUB_LOG="$RDUMP_LOG" \
   && [ -f "$WORK/out/system/etc/build.prop" ] && [ ! -e "$WORK/out/system/etc/extra.conf" ] \
   && [ "$(grep -cx 'rdump etc' "$RDUMP_LOG")" = 1 ]; then
  pass "first grab dumps etc from the image once (include filter applied)"
else
  fail "first filtered grab"; show "$WORK/grab.log"
fi
if grab /system/etc /other/etc tree \
   CACHE="$WORK/cache-dump" STUB_LOG="$RDUMP_LOG" \
   && grep -q "using cached extraction" "$WORK/grab.log" \
   && [ -f "$WORK/out/other/etc/build.prop" ] && [ -f "$WORK/out/other/etc/extra.conf" ] \
   && [ "$(grep -cx 'rdump etc' "$RDUMP_LOG")" = 1 ]; then
  pass "second grab copies the cached dump (no re-read) and the cache was not polluted by the first grab's filter"
else
  fail "cached dump reuse / filter pollution"; show "$WORK/grab.log"
fi
if grab /system/etc/build.prop /system/etc/g0-build.prop file \
   CACHE="$WORK/cache-dump" STUB_LOG="$RDUMP_LOG" \
   && [ -f "$WORK/out/system/etc/g0-build.prop" ] \
   && grab /system/etc/build.prop /system/etc/g1-build.prop file \
        CACHE="$WORK/cache-dump" STUB_LOG="$RDUMP_LOG" \
   && grep -q "using cached extraction" "$WORK/grab.log" \
   && [ -f "$WORK/out/system/etc/g1-build.prop" ] \
   && [ "$(grep -cx 'rdump etc/build.prop' "$RDUMP_LOG")" = 1 ]; then
  pass "single-file grabs are cached the same way (dumped once, copied out per grab)"
else
  fail "cached file grab"; show "$WORK/grab.log"
fi
if [ -d "$WORK/cache-dump/files/$IMG_SHA/dumps" ] && [ -n "$(ls "$WORK/cache-dump/files/$IMG_SHA/dumps/"*.complete 2>/dev/null)" ]; then
  pass "cached dumps live in the source entry (whole-build lifetime, dropped with it)"
else
  fail "dump cache not in the source entry: $(ls -R "$WORK/cache-dump/files" 2>/dev/null | head -n 20 | tr '\n' ' ')"
fi

echo "-- github grabber: archive extracted once into the source entry"
# Same repetition, smaller scale: the tarball was downloaded once but the
# whole archive was re-extracted per grab (bedrock + bedrock-flasher both
# grab the same archive). Stub curl serves a fixture tarball offline.
if command -v tar >/dev/null 2>&1; then
  mkdir -p "$WORK/ghsrc/repo-main/scripts" "$WORK/gh-stub"
  printf 'fixture-bedrock-binary\n' > "$WORK/ghsrc/repo-main/scripts/bedrock.sh"
  printf 'fixture-flasher\n' > "$WORK/ghsrc/repo-main/scripts/bedrock-flash.sh"
  tar -czf "$WORK/gh.tar.gz" -C "$WORK/ghsrc" repo-main
  GH_SHA="$(sha256sum "$WORK/gh.tar.gz" | awk '{print $1}')"
  cat > "$WORK/gh-stub/curl" <<'EOF'
#!/usr/bin/env bash
out=""
while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift 2 ;; *) shift ;; esac; done
[ -n "$out" ] && cp "$GH_FIXTURE" "$out"
EOF
  chmod 0755 "$WORK/gh-stub/curl"
  ghgrab(){ # FROM TO MODE
    rm -rf "$WORK/ghout"; mkdir -p "$WORK/ghout"
    env GH_FIXTURE="$WORK/gh.tar.gz" PATH="$WORK/gh-stub:$PATH" \
      SOURCE_KIND=github SOURCE_URL="https://github.com/example/repo" SOURCE_SHA256="$GH_SHA" \
      CACHE="$WORK/cache-gh" OUT="$WORK/ghout" ANDROID_VERSION=18 \
      GRAB_ARGS='{"ref":"main"}' GRAB_FROM="$1" GRAB_TO="$2" GRAB_MODE="$3" \
      bash "$ROOT/grabbers/github.sh" >"$WORK/gh.log" 2>&1
  }
  if ghgrab scripts/bedrock.sh /system/bin/bedrock file \
     && [ "$(cat "$WORK/ghout/system/bin/bedrock" 2>/dev/null)" = "fixture-bedrock-binary" ]; then
    pass "github grabber fetched and extracted the fixture archive"
  else
    fail "github grab failed"; show "$WORK/gh.log"
  fi
  if ghgrab scripts/bedrock-flash.sh /system/bin/bedrock-flash file \
     && grep -q "using cached extraction" "$WORK/gh.log" \
     && [ "$(cat "$WORK/ghout/system/bin/bedrock-flash" 2>/dev/null)" = "fixture-flasher" ] \
     && [ -f "$WORK/cache-gh/files/$GH_SHA/extracted.complete" ] \
     && [ -f "$WORK/cache-gh/files/$GH_SHA/extracted/repo-main/scripts/bedrock.sh" ]; then
    pass "second github grab reuses the cached extraction, still in the entry after the grab"
  else
    fail "github extraction cache not reused"; show "$WORK/gh.log"
  fi
else
  echo "  note: tar not available; github cache test skipped"
fi

# ============================================================== 2. real tools
if ! command -v mke2fs >/dev/null 2>&1; then
  echo "-- real ext4 image: SKIPPED (mke2fs not available; install e2fsprogs)"
  echo
  if [ "$FAIL" = 0 ]; then echo "test/grabbers: ALL PASS"; else echo "test/grabbers: FAILURES"; exit 1; fi
  exit 0
fi

echo "-- real ext4 image: extraction with the real debugfs"
FIX="$WORK/rfs"
mkdir -p "$FIX/bin" "$FIX/etc" "$FIX/priv-app/Foo"
printf '#!/system/bin/sh\necho init\n' > "$FIX/bin/init"
chmod 0755 "$FIX/bin/init"
printf 'ro.build.version.release=18\n' > "$FIX/etc/build.prop"
printf 'extra\n' > "$FIX/etc/extra.conf"
printf 'placeholder\n' > "$FIX/priv-app/Foo/Foo.apk"
[ "$(id -u)" = 0 ] && chown 0:2000 "$FIX/bin/init" 2>/dev/null || true
if command -v setfattr >/dev/null 2>&1; then
  setfattr -n security.selinux -v "u:object_r:system_file:s0" "$FIX/bin/init" 2>/dev/null || true
fi

printf '#!/system/bin/toybox\n' > "$FIX/bin/toybox"
chmod 0755 "$FIX/bin/toybox"
mke2fs -q -F -t ext4 -b 4096 -d "$FIX" "$WORK/real.img" 8192

# A capability is an inode xattr, so it can only be planted in the image (and
# only root could set it on the extracted copy). vfs_cap_data is five u32:
# magic_etc, permitted[0], inheritable[0], permitted[1], inheritable[1].
python3 - "$WORK/cap.bin" <<'PY'
import struct, sys
# revision 2, effective bit set, permitted = cap_net_bind_service (1 << 12)
open(sys.argv[1], "wb").write(struct.pack("<IIIII", 0x02000001, 0x00001000, 0, 0, 0))
PY
if debugfs -w -R "ea_set -f $WORK/cap.bin /bin/toybox security.capability" "$WORK/real.img" >/dev/null 2>&1; then
  CAPS_PLANTED=1
else
  CAPS_PLANTED=0
  echo "  note: could not plant a capability in the fixture image; caps not checked"
fi
REAL_SHA="$(sha256sum "$WORK/real.img" | awk '{print $1}')"

rgrab(){ # FROM TO MODE [env...]
  local from="$1" to="$2" mode="$3"; shift 3
  rm -rf "$WORK/rout" "$WORK/rout.meta"; mkdir -p "$WORK/rout"
  env "$@" SOURCE_KIND=gsi SOURCE_URL="file://$WORK/real.img" SOURCE_SHA256="$REAL_SHA" \
    CACHE="$WORK/rcache" OUT="$WORK/rout" ANDROID_VERSION=18 \
    GRAB_ARGS='{}' GRAB_FROM="$from" GRAB_TO="$to" GRAB_MODE="$mode" \
    GRAB_META="$WORK/rout.meta" \
    bash "$GSI" >"$WORK/real.log" 2>&1
}

if rgrab /system/bin /system/bin tree; then
  if [ "$(tail -n1 "$WORK/rout/system/bin/init" 2>/dev/null)" = "echo init" ]; then
    pass "real image: content extracted"
  else
    fail "real image: content wrong"
  fi
  if [ "$(stat -c %a "$WORK/rout/system/bin/init" 2>/dev/null)" = "755" ]; then
    pass "real image: mode preserved"
  else
    fail "real image: mode $(stat -c %a "$WORK/rout/system/bin/init" 2>/dev/null)"
  fi
  # the image's own uid/gid, whatever they are: root gets 0:2000 above, an
  # unprivileged fixture carries the build user's ids. Either way the numbers
  # must come from the image, not from a hardcoded default.
  WANT="init $(stat -c %u "$FIX/bin/init") $(stat -c %g "$FIX/bin/init") 0755"
  if grep -Eq "^${WANT}( context=[^ ]+)?$" "$WORK/rout.meta"; then
    pass "real image: uid/gid/mode declared ($WANT)"
  else
    fail "real image: ownership not declared (want '$WANT'): $(tr '\n' ' ' < "$WORK/rout.meta")"
  fi
  WANT="toybox $(stat -c %u "$FIX/bin/toybox") $(stat -c %g "$FIX/bin/toybox") 0755 capabilities=0x00001000"
  if [ "${CAPS_PLANTED:-0}" != 1 ]; then
    echo "  note: capability not planted; declaration not checked"
  elif grep -qx "$WANT" "$WORK/rout.meta"; then
    pass "real image: capability declared ($WANT)"
  else
    fail "real image: capability lost (want '$WANT'): $(tr '\n' ' ' < "$WORK/rout.meta")"
  fi
else
  fail "real image: grab failed"; show "$WORK/real.log"
fi

echo "-- real image: cached GSI reused (no re-download)"
rgrab /system/bin /system/bin tree || true
if grep -q "using cached GSI" "$WORK/real.log"; then pass "cache hit"; else fail "no cache hit"; show "$WORK/real.log"; fi

echo "-- real image: unpinned source refused"
if SOURCE_SHA256="" SOURCE_KIND=gsi SOURCE_URL="file://$WORK/real.img" CACHE="$WORK/rcache" \
   OUT="$WORK/rout" ANDROID_VERSION=18 GRAB_ARGS='{}' GRAB_FROM=/system/bin \
   GRAB_TO=/system/bin GRAB_MODE=tree bash "$GSI" >"$WORK/unpinned.log" 2>&1; then
  fail "unpinned source accepted"
else
  pass "unpinned source refused"
fi

echo "-- real image: optional grab skips cleanly"
if SOURCE_SHA256="$REAL_SHA" SOURCE_KIND=gsi SOURCE_URL="file://$WORK/real.img" CACHE="$WORK/rcache" \
   OUT="$WORK/rout" ANDROID_VERSION=18 GRAB_ARGS='{"optional": true}' \
   GRAB_FROM=/system/does-not-exist GRAB_TO=/system/x GRAB_MODE=file \
   bash "$GSI" >"$WORK/opt.log" 2>&1; then
  pass "optional grab skipped"
else
  fail "optional grab failed"; show "$WORK/opt.log"
fi

echo "-- real image: mount backend keeps xattrs, when FUSE is available"
if command -v fuse2fs >/dev/null 2>&1; then
  if rgrab /system/bin /system/bin tree BEDROCK_GSI_BACKEND=mount; then
    if command -v getfattr >/dev/null 2>&1; then
      ORIG="$( (getfattr -n security.selinux --only-values "$FIX/bin/init" 2>/dev/null || true) | tr -d '\n')"
      GOT="$( (getfattr -n security.selinux --only-values "$WORK/rout/system/bin/init" 2>/dev/null || true) | tr -d '\n')"
      if [ -z "$ORIG" ]; then
        echo "  note: fixture carries no SELinux label (setfattr needs root); preservation not checked"
      elif [ "$GOT" = "$ORIG" ]; then
        pass "mount backend preserved the SELinux label"
      else
        fail "mount backend lost the label ('$GOT')"
      fi
    fi
  else
    echo "  note: mount backend unavailable here (/dev/fuse?); not a failure"
    show "$WORK/real.log"
  fi
else
  echo "  note: fuse2fs not installed; mount backend not tested"
fi

echo "-- real ext4 image, device-root layout: what Google's GSI zips ship"
if command -v mke2fs >/dev/null 2>&1; then
  FIXD="$WORK/rfsd"
  mkdir -p "$FIXD/system/bin" "$FIXD/system/etc"
  printf 'real init\n' > "$FIXD/system/bin/init"
  chmod 0755 "$FIXD/system/bin/init"
  printf 'props\n' > "$FIXD/system/etc/build.prop"
  ln -s /system/bin "$FIXD/bin"
  ln -s /system/etc "$FIXD/etc"
  ln -s /system/bin/init "$FIXD/init"
  mke2fs -q -F -t ext4 -b 4096 -d "$FIXD" "$WORK/real-device.img" 8192
  RD_SHA="$(sha256sum "$WORK/real-device.img" | awk '{print $1}')"
  rgrabd(){ # FROM TO MODE [env...]
    local from="$1" to="$2" mode="$3"; shift 3
    rm -rf "$WORK/rout-d" "$WORK/rout-d.meta"; mkdir -p "$WORK/rout-d"
    env "$@" SOURCE_KIND=gsi SOURCE_URL="file://$WORK/real-device.img" SOURCE_SHA256="$RD_SHA" \
      CACHE="$WORK/rcache-d" OUT="$WORK/rout-d" ANDROID_VERSION=18 \
      GRAB_ARGS='{}' GRAB_FROM="$from" GRAB_TO="$to" GRAB_MODE="$mode" \
      GRAB_META="$WORK/rout-d.meta" \
      bash "$GSI" >"$WORK/real-d.log" 2>&1
  }
  if rgrabd /system/bin /system/bin tree \
     && grep -q "device-root image" "$WORK/real-d.log" \
     && [ ! -L "$WORK/rout-d/system/bin" ] \
     && [ "$(cat "$WORK/rout-d/system/bin/init" 2>/dev/null)" = "real init" ]; then
    pass "device-root ext4: /system/bin grabbed the real tree"
  else
    fail "device-root ext4: grab"; show "$WORK/real-d.log"
  fi
  # the fixture image carries the build user's own ids (mke2fs -d cannot chown
  # unprivileged), so the numbers to expect are whatever the fixture has; the
  # directory's mode depends on the creating umask, so read it back too
  WANT_DOT=". $(stat -c %u "$FIXD/system/bin") $(stat -c %g "$FIXD/system/bin") 0$(stat -c %a "$FIXD/system/bin")"
  WANT="init $(stat -c %u "$FIXD/system/bin/init") $(stat -c %g "$FIXD/system/bin/init") 0755"
  if grep -qx "$WANT_DOT" "$WORK/rout-d.meta" 2>/dev/null \
     && grep -qx "$WANT" "$WORK/rout-d.meta" 2>/dev/null; then
    pass "device-root ext4: ownership declared ($WANT)"
  else
    fail "device-root ext4: ownership missing: $(tr '\n' ' ' < "$WORK/rout-d.meta" 2>/dev/null)"
  fi
  if rgrabd /system/etc/build.prop /system/etc/build.prop file \
     && [ "$(cat "$WORK/rout-d/system/etc/build.prop" 2>/dev/null)" = "props" ]; then
    pass "device-root ext4: file grab"
  else
    fail "device-root ext4: file grab"; show "$WORK/real-d.log"
  fi
else
  echo "  note: mke2fs not available; device-root ext4 test skipped"
fi

echo "-- real erofs image, device-root layout: erofs-utils path"
if command -v mkfs.erofs >/dev/null 2>&1 && command -v fsck.erofs >/dev/null 2>&1; then
  FIXE="$WORK/rfse"
  mkdir -p "$FIXE/system/bin/open"
  printf 'real init\n' > "$FIXE/system/bin/init"; chmod 0755 "$FIXE/system/bin/init"
  printf 'mode probe\n' > "$FIXE/system/bin/modes"; chmod 0666 "$FIXE/system/bin/modes"
  printf 'nested\n' > "$FIXE/system/bin/open/leaf"
  chmod 0777 "$FIXE/system/bin/open"
  ln -s /system/bin "$FIXE/bin"
  mkfs.erofs "$WORK/real-erofs.img" "$FIXE" >/dev/null 2>&1
  RE_SHA="$(sha256sum "$WORK/real-erofs.img" | awk '{print $1}')"
  rm -rf "$WORK/rout-e" "$WORK/rout-e.meta"; mkdir -p "$WORK/rout-e"
  if SOURCE_KIND=gsi SOURCE_URL="file://$WORK/real-erofs.img" SOURCE_SHA256="$RE_SHA" \
     CACHE="$WORK/rcache-e" OUT="$WORK/rout-e" ANDROID_VERSION=18 GRAB_ARGS='{}' \
     GRAB_FROM=/system/bin GRAB_TO=/system/bin GRAB_MODE=tree \
     GRAB_META="$WORK/rout-e.meta" \
     bash "$GSI" >"$WORK/real-e.log" 2>&1 \
     && grep -q "device-root image" "$WORK/real-e.log" \
     && [ ! -L "$WORK/rout-e/system/bin" ] \
     && [ "$(cat "$WORK/rout-e/system/bin/init" 2>/dev/null)" = "real init" ]; then
    pass "device-root erofs: /system/bin grabbed the real tree"
  else
    fail "device-root erofs: grab"; show "$WORK/real-e.log"
  fi
  # fsck.erofs extracts with the build user's umask unless --preserve-perms;
  # the grabber asks for it, so the image's modes must survive
  if [ "$(stat -c %a "$WORK/rout-e/system/bin/modes" 2>/dev/null)" = "666" ] \
     && [ "$(stat -c %a "$WORK/rout-e/system/bin/open" 2>/dev/null)" = "777" ]; then
    pass "device-root erofs: modes survive the extraction"
  else
    fail "device-root erofs: modes $(stat -c %a "$WORK/rout-e/system/bin/modes" 2>/dev/null)/$(stat -c %a "$WORK/rout-e/system/bin/open" 2>/dev/null) (want 666/777)"
  fi
  # The whole-image tree fsck.erofs extracted is cached in the source's entry
  # and read (copied) from, never moved out of: a second grab of a subtree
  # *inside* the tree the first grab took must still find it there.
  rm -rf "$WORK/rout-e" "$WORK/rout-e.meta"; mkdir -p "$WORK/rout-e"
  if SOURCE_KIND=gsi SOURCE_URL="file://$WORK/real-erofs.img" SOURCE_SHA256="$RE_SHA" \
     CACHE="$WORK/rcache-e" OUT="$WORK/rout-e" ANDROID_VERSION=18 GRAB_ARGS='{}' \
     GRAB_FROM=/system/bin/open GRAB_TO=/system/bin/open GRAB_MODE=tree \
     GRAB_META="$WORK/rout-e.meta" \
     bash "$GSI" >"$WORK/real-e2.log" 2>&1 \
     && grep -q "using cached extracted GSI images" "$WORK/real-e2.log" \
     && [ -d "$WORK/rcache-e/files/$RE_SHA/erofs-full.system" ] \
     && [ "$(cat "$WORK/rout-e/system/bin/open/leaf" 2>/dev/null)" = "nested" ]; then
    pass "device-root erofs: overlapping grab read from the cached tree (copy, not move)"
  else
    fail "device-root erofs: overlapping grab"; show "$WORK/real-e2.log"
  fi
else
  echo "  note: erofs-utils not installed; erofs test skipped"
fi

echo
if [ "$FAIL" = 0 ]; then echo "test/grabbers: ALL PASS"; else echo "test/grabbers: FAILURES"; exit 1; fi

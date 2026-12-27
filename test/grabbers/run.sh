#!/usr/bin/env bash
# Runs the grabbers against a built fixture "GSI": a small ext4 system image
# zipped like a GSI distribution. Checks extraction, hash verification, and
# metadata preservation. Skips gracefully when the needed tools are absent.
set -Eeuo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
GSI="$ROOT/grabbers/gsi.sh"
FAIL=0

echo "== grabber fixture test =="
for t in mke2fs zip sha256sum jq; do
  if ! command -v "$t" >/dev/null 2>&1; then
    echo "SKIP: $t not available (install e2fsprogs, zip, jq to run this test)"
    exit 0
  fi
done
if ! command -v fuse2fs >/dev/null 2>&1 && ! command -v debugfs >/dev/null 2>&1; then
  echo "SKIP: neither fuse2fs nor debugfs available (install e2fsprogs-fuse)"
  exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
FIX="$WORK/fs"
CACHE="$WORK/cache"
OUT="$WORK/out"
mkdir -p "$FIX/bin" "$FIX/etc" "$FIX/priv-app/Foo" "$CACHE" "$OUT"

printf '#!/system/bin/sh\necho init\n' > "$FIX/bin/init"
chmod 0755 "$FIX/bin/init"
printf 'ro.build.version.release=18\n' > "$FIX/etc/build.prop"
printf 'extra\n' > "$FIX/etc/extra.conf"
printf 'placeholder\n' > "$FIX/priv-app/Foo/Foo.apk"

# xattrs when the tools exist
if command -v setfattr >/dev/null 2>&1; then
  setfattr -n security.selinux -v "u:object_r:system_file:s0" "$FIX/bin/init" 2>/dev/null || true
fi

mke2fs -q -F -t ext4 -b 4096 -d "$FIX" "$WORK/system.img" 8192
( cd "$WORK" && zip -q -r gsi.zip system.img )

SHA="$(sha256sum "$WORK/gsi.zip" | awk '{print $1}')"

export SOURCE_KIND=gsi SOURCE_URL="file://$WORK/gsi.zip" SOURCE_SHA256="$SHA"
export CACHE OUT ANDROID_VERSION=18 GRAB_ARGS='{}' GRAB_INCLUDE='' GRAB_EXCLUDE=''

echo "-- tree grab: /system/bin -> /system/bin"
if GRAB_FROM=/system/bin GRAB_TO=/system/bin GRAB_MODE=tree bash "$GSI" 2>&1; then
  if [ -f "$OUT/system/bin/init" ]; then echo "  PASS: extracted bin/init"; else echo "  FAIL: no output"; FAIL=1; fi
  if [ "$(cat "$OUT/system/bin/init" 2>/dev/null)" = "echo init" ] || grep -q "echo init" "$OUT/system/bin/init" 2>/dev/null; then
    echo "  PASS: content intact"
  else echo "  FAIL: content mismatch"; FAIL=1; fi
  if command -v getfattr >/dev/null 2>&1; then
    WANT_LABEL="u:object_r:system_file:s0"
    # getfattr exits nonzero when the attribute is absent; under pipefail+set -e
    # that would kill the script silently, so fold it into the pipeline instead.
    ORIG="$( (getfattr -n security.selinux --only-values "$FIX/bin/init" 2>/dev/null || true) | tr -d '\n')"
    if [ "$ORIG" = "$WANT_LABEL" ]; then
      LBL="$( (getfattr -n security.selinux --only-values "$OUT/system/bin/init" 2>/dev/null || true) | tr -d '\n')"
      if [ "$LBL" = "$WANT_LABEL" ]; then echo "  PASS: SELinux label preserved"
      else echo "  FAIL: SELinux label lost ('$LBL')"; FAIL=1; fi
    else
      echo "  note: fixture carries no SELinux label (setfattr unavailable); preservation check skipped"
    fi
  fi
else
  echo "  FAIL: grabber exited nonzero"; FAIL=1
fi

echo "-- cached GSI reused (no re-download)"
rm -rf "$OUT"; mkdir -p "$OUT"
# NB: do not pipe into `grep -q`: it exits on the first match and the grabber's
# remaining stderr then dies of SIGPIPE, which pipefail turns into a failure.
GLOG="$WORK/cache-hit.log"
if GRAB_FROM=/system/bin GRAB_TO=/system/bin GRAB_MODE=tree bash "$GSI" >"$GLOG" 2>&1 \
   && grep -q "using cached GSI" "$GLOG"; then
  echo "  PASS: cache hit"
else
  echo "  FAIL: no cache hit"; sed 's/^/    /' "$GLOG"; FAIL=1
fi

echo "-- unpinned source refused"
rm -rf "$OUT"; mkdir -p "$OUT"
GLOG="$WORK/unpinned.log"
if SOURCE_SHA256="" GRAB_FROM=/system/bin GRAB_TO=/system/bin GRAB_MODE=tree bash "$GSI" >"$GLOG" 2>&1; then
  echo "  FAIL: unpinned source accepted"; sed 's/^/    /' "$GLOG"; FAIL=1
else
  echo "  PASS: unpinned source refused"
fi

echo "-- optional grab skips cleanly"
rm -rf "$OUT"; mkdir -p "$OUT"
GLOG="$WORK/optional.log"
if SOURCE_SHA256="$SHA" GRAB_FROM=/system/does-not-exist GRAB_TO=/system/x GRAB_MODE=file GRAB_ARGS='{"optional": true}' \
   bash "$GSI" >"$GLOG" 2>&1; then
  echo "  PASS: optional grab skipped"
else
  echo "  FAIL: optional grab failed"; sed 's/^/    /' "$GLOG"; FAIL=1
fi

echo "-- include filter"
rm -rf "$OUT"; mkdir -p "$OUT"
GLOG="$WORK/include.log"
if SOURCE_SHA256="$SHA" GRAB_FROM=/system/etc GRAB_TO=/system/etc GRAB_MODE=tree GRAB_INCLUDE='build.prop' \
   bash "$GSI" >"$GLOG" 2>&1; then
  if [ -f "$OUT/system/etc/build.prop" ] && [ ! -e "$OUT/system/etc/extra.conf" ]; then
    echo "  PASS: include filter kept only build.prop"
  else echo "  FAIL: include filter"; FAIL=1; fi
else
  echo "  FAIL: include-filter grab failed"; sed 's/^/    /' "$GLOG"; FAIL=1
fi

echo "-- file grab under a different name"
# /data diversion names payloads g<N>-<basename>, so a single-file grab must
# honour GRAB_TO's name instead of dumping the source basename next to it.
rm -rf "$OUT"; mkdir -p "$OUT"
GLOG="$WORK/rename.log"
if SOURCE_SHA256="$SHA" GRAB_FROM=/system/etc/build.prop GRAB_TO=/system/etc/g0-build.prop GRAB_MODE=file \
   bash "$GSI" >"$GLOG" 2>&1; then
  if [ -f "$OUT/system/etc/g0-build.prop" ] && [ ! -e "$OUT/system/etc/build.prop" ]; then
    echo "  PASS: renamed to g0-build.prop"
  else
    echo "  FAIL: rename not honoured: $(cd "$OUT" && find . -type f | tr '\n' ' ')"; FAIL=1
  fi
else
  echo "  FAIL: renamed file grab failed"; sed 's/^/    /' "$GLOG"; FAIL=1
fi

echo
if [ "$FAIL" = 0 ]; then echo "test/grabbers: ALL PASS"; else echo "test/grabbers: FAILURES"; exit 1; fi

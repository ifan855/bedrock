#!/usr/bin/env bash
# bedrock grabber: gsi — reference implementation.
#
# Turns a GSI distribution zip into files on disk:
#   download (cache keyed by sha256) -> verify hash -> unzip -> sparse-to-raw ->
#   mount read-only (fuse2fs / erofsfuse, debugfs as last resort) -> extract the
#   requested path into $OUT with SELinux labels, file capabilities and
#   uid/gid/mode preserved.
#
# Why this exists: Google distributes GSIs as a zip containing one or more
# system images. To get files out of it you have to unzip the zip, convert the
# sparse image(s), mount them read-only, and only then do you have files. This
# grabber formalizes that workaround, caches every stage keyed by sha256, and
# resolves grab paths against the "running system" view of the GSI:
#   /system/...            -> system.img root
#   /system/system_ext/... -> system_ext content (flattened in system.img or in system_ext.img)
#   /system/product/...    -> product content  (same idea)
#
# Contract (see README.md, Grabbers): verify hash before use, preserve
# metadata, write only into $OUT, exit nonzero on any failure.
set -Eeuo pipefail

SOURCE_KIND="gsi"
SOURCE_URL="${SOURCE_URL:?SOURCE_URL missing}"
SOURCE_SHA256="${SOURCE_SHA256:-}"
GRAB_FROM="${GRAB_FROM:?GRAB_FROM missing}"
GRAB_TO="${GRAB_TO:?GRAB_TO missing}"
GRAB_MODE="${GRAB_MODE:-${GRAB_TYPE:-tree}}"
GRAB_INCLUDE="${GRAB_INCLUDE:-}"
GRAB_EXCLUDE="${GRAB_EXCLUDE:-}"
# NB: "${GRAB_ARGS:-{}}" would corrupt a caller-provided object — bash parses
# it as "${GRAB_ARGS:-{" plus a literal "}", doubling the closing brace.
GRAB_ARGS="${GRAB_ARGS:-}"
[ -n "$GRAB_ARGS" ] || GRAB_ARGS='{}'
ANDROID_VERSION="${ANDROID_VERSION:-unknown}"
OUT="${OUT:?OUT missing}"
CACHE="${CACHE:?CACHE missing}"

die(){ printf 'grabber[gsi]: ERROR: %s\n' "$*" >&2; exit 1; }
say(){ printf 'grabber[gsi]: %s\n' "$*" >&2; }

ARG_OPTIONAL="$(printf '%s' "$GRAB_ARGS" | jq -r '.optional // false' 2>/dev/null || printf false)"
ARG_ARCH="$(printf '%s' "$GRAB_ARGS" | jq -r '.arch // ""' 2>/dev/null || printf '')"

mkdir -p "$OUT" "$CACHE/files" "$CACHE/parts" "$CACHE/work"

# ---------------------------------------------------------------- 1. hash policy
if [ -z "$SOURCE_SHA256" ]; then
  if [ "${BEDROCK_ALLOW_UNPINNED:-0}" != "1" ]; then
    die "source is not hash-pinned (sha256 empty). Pin it in sources.toml (docs/sources.md) or set BEDROCK_ALLOW_UNPINNED=1."
  fi
  say "WARNING: proceeding with UNPINNED source per BEDROCK_ALLOW_UNPINNED=1"
fi
CACHE_KEY="$SOURCE_SHA256"
if [ -z "$CACHE_KEY" ]; then
  CACHE_KEY="unpinned-$(printf '%s' "$SOURCE_URL" | sha256sum | awk '{print $1}' | cut -c1-16)"
fi
CACHE_DIR="$CACHE/files/$CACHE_KEY"
ZIP_PATH="$CACHE_DIR/gsi.zip"
mkdir -p "$CACHE_DIR"

# ---------------------------------------------------------------- 2. download
if [ -f "$ZIP_PATH" ]; then
  say "using cached GSI: $ZIP_PATH"
else
  TMP="$CACHE/parts/gsi.$$.zip"
  say "downloading GSI (Android $ANDROID_VERSION): $SOURCE_URL"
  curl -fL --retry 3 --retry-delay 3 -o "$TMP" "$SOURCE_URL" \
    || { rm -f "$TMP"; die "download failed: $SOURCE_URL"; }
  if [ -n "$SOURCE_SHA256" ]; then
    GOT="$(sha256sum "$TMP" | awk '{print $1}')"
    if [ "$GOT" != "$SOURCE_SHA256" ]; then
      rm -f "$TMP"
      die "sha256 mismatch: expected $SOURCE_SHA256, got $GOT"
    fi
    say "sha256 verified: $GOT"
  else
    sha256sum "$TMP" | awk '{print $1}' > "$CACHE_DIR/download.sha256"
  fi
  mv -f "$TMP" "$ZIP_PATH"
fi

# ------------------------------------------------- 3. unzip, sparse->raw, mount
WORK="$CACHE/work/gsi-$$"
MNT="$WORK/mnt"
RAW="$WORK/raw"
mkdir -p "$WORK/unzip" "$RAW" "$MNT"
MOUNT_LIST=()
cleanup(){
  local m
  for m in "${MOUNT_LIST[@]:-}"; do
    [ -n "$m" ] || continue
    (fusermount3 -u "$m" 2>/dev/null || fusermount -u "$m" 2>/dev/null || umount "$m" 2>/dev/null) || true
  done
  rm -rf "$WORK"
  [ -z "${TMP_OUT_DIR:-}" ] || rm -rf "$TMP_OUT_DIR"
}
trap cleanup EXIT

command -v unzip >/dev/null 2>&1 || die "unzip is required"
unzip -oq "$ZIP_PATH" -d "$WORK/unzip" || die "unzip failed on $ZIP_PATH"

shopt -s nullglob
IMGS=( "$WORK/unzip"/*.img "$WORK/unzip"/*/*.img )
shopt -u nullglob
[ "${#IMGS[@]}" -gt 0 ] || die "no .img files found inside the GSI zip"

declare -A MOUNTED=()
for IMG in "${IMGS[@]}"; do
  BASE="$(basename "$IMG" .img)"
  [ -n "${MOUNTED[$BASE]:-}" ] && continue
  RAWIMG="$RAW/$BASE.img"
  MAGIC="$(head -c4 "$IMG" | od -An -tx1 | tr -d ' \n')"
  if [ "$MAGIC" = "3aff26ed" ]; then
    command -v simg2img >/dev/null 2>&1 \
      || die "the GSI ships a sparse image; install simg2img (android-sdk-libsparse-utils)"
    simg2img "$IMG" "$RAWIMG" || die "simg2img failed on $IMG"
  else
    cp -f "$IMG" "$RAWIMG"
  fi
  MP="$MNT/$BASE"
  mkdir -p "$MP"
  # offset 1024: erofs superblock magic (0xE0F5E1E2); offset 1080: ext4 magic (0xEF53)
  FMAGIC="$(dd if="$RAWIMG" bs=1 skip=1080 count=2 2>/dev/null | od -An -tx1 | tr -d ' \n')"
  EMAGIC="$(dd if="$RAWIMG" bs=1 skip=1024 count=4 2>/dev/null | od -An -tx1 | tr -d ' \n')"
  if [ "$EMAGIC" = "e2e1f5e0" ]; then
    # erofs image
    if command -v erofsfuse >/dev/null 2>&1; then
      erofsfuse "$RAWIMG" "$MP" 2>/dev/null || die "erofsfuse failed on $BASE.img"
      MOUNTED[$BASE]="$MP"; MOUNT_LIST+=("$MP")
    else
      die "$BASE.img is erofs; install erofs-utils (erofsfuse)"
    fi
  elif [ "$FMAGIC" = "53ef" ]; then
    if fuse2fs -o ro "$RAWIMG" "$MP" 2>/dev/null && [ -n "$(ls -A "$MP" 2>/dev/null)" ]; then
      MOUNTED[$BASE]="$MP"; MOUNT_LIST+=("$MP")
    else
      (fusermount3 -u "$MP" 2>/dev/null || fusermount -u "$MP" 2>/dev/null || umount "$MP" 2>/dev/null) || true
      if command -v debugfs >/dev/null 2>&1; then
        say "WARNING: fuse2fs unavailable for $BASE.img; falling back to debugfs (SELinux labels and capabilities will be LOST on this grab)"
        debugfs -R "rdump / $MP" "$RAWIMG" >/dev/null 2>&1 || die "debugfs rdump failed on $BASE.img"
        MOUNTED[$BASE]="$MP"; MOUNT_LIST+=("$MP")
      else
        die "cannot read $BASE.img: install fuse2fs (e2fsprogs-fuse) or debugfs"
      fi
    fi
  else
    # Not a filesystem image: GSI zips sometimes ship vbmeta.img (or a boot
    # image) next to system.img. That is not an error — skip it and keep going.
    say "skipping $BASE.img: not an ext4/erofs filesystem (magic at 1024: $EMAGIC)"
    rm -f "$RAWIMG"
  fi
done
[ "${#MOUNTED[@]}" -gt 0 ] || die "no mountable filesystem image inside the GSI zip (found: ${IMGS[*]##*/})"

# --------------------------------------- 4. resolve GRAB_FROM against the GSI
# Grab paths are "running system" paths. A GSI normally ships one system.img
# with system_ext/product flattened inside (image root == /system root), but a
# repo may also ship them as separate images; both layouts resolve here:
#   /system/system_ext/X  -> system.img:system_ext/X   then system_ext.img:X
#   /system/product/X     -> system.img:product/X      then product.img:X
# The flattened candidate keeps the system_ext//product/ prefix — dropping it
# would resolve to the *main* /etc, /framework, ... and silently grab the wrong
# tree.
resolve_candidates(){
  local f="$1"
  case "$f" in
    /system)              printf 'system\t.\n' ;;
    /system/system_ext/*) printf 'system\tsystem_ext/%s\nsystem_ext\t%s\n' "${f#/system/system_ext/}" "${f#/system/system_ext/}" ;;
    /system/product/*)    printf 'system\tproduct/%s\nproduct\t%s\n'       "${f#/system/product/}"     "${f#/system/product/}" ;;
    /system/vendor/*)     printf 'system\tvendor/%s\nvendor\t%s\n'         "${f#/system/vendor/}"      "${f#/system/vendor/}" ;;
    /system/*)            printf 'system\t%s\n'                            "${f#/system/}" ;;
    /system_ext/*)        printf 'system_ext\t%s\nsystem\tsystem_ext/%s\n' "${f#/system_ext/}" "${f#/system_ext/}" ;;
    /product/*)           printf 'product\t%s\nsystem\tproduct/%s\n'       "${f#/product/}"     "${f#/product/}" ;;
    /vendor/*)            printf 'vendor\t%s\nsystem\tvendor/%s\n'         "${f#/vendor/}"      "${f#/vendor/}" ;;
    /)                    printf 'system\t.\n' ;;
    *) return 1 ;;
  esac
}

SRC=""
SRC_REL=""
while IFS=$'\t' read -r MK REL; do
  [ -n "${MOUNTED[$MK]:-}" ] || continue
  if [ -e "${MOUNTED[$MK]}/$REL" ]; then
    SRC="${MOUNTED[$MK]}"; SRC_REL="$REL"; break
  fi
done < <(resolve_candidates "$GRAB_FROM")

if [ -z "$SRC" ]; then
  if [ "$ARG_OPTIONAL" = "true" ]; then
    say "optional grab: $GRAB_FROM not present in GSI for Android $ANDROID_VERSION; skipping"
    exit 0
  fi
  die "path not found in the GSI: $GRAB_FROM (Android $ANDROID_VERSION)"
fi
say "grabbing $GRAB_FROM (resolved inside: $SRC_REL)"

TARFLAGS=( --xattrs --xattrs-include='*' )
OUT_PATH="$OUT$GRAB_TO"

# -------------------------------------------------------- 5. glob match helpers
# Include/exclude globs match the full path relative to the grabbed tree root
# (patterns may contain "/", so "priv-app/GmsCore*" works), and a path is kept
# when the path itself or any ancestor matches. prune_tree() then keeps every
# matched path *and its parent directories* — a directory that only exists to
# hold matched paths must survive, otherwise the deepest pass removes the
# ancestor and takes the whole matched subtree with it.
shopt -s extglob nullglob
match_list(){ # $1 = path, $2 = newline separated patterns; returns 0 on match
  local p="$1" list="$2" pat
  [ -z "$list" ] && return 1
  while IFS= read -r pat; do
    [ -z "$pat" ] && continue
    # shellcheck disable=SC2254
    case "$p" in $pat) return 0 ;; esac
  done <<< "$list"
  return 1
}
ancestor_match(){
  local p="$1" list="$2" cur="$p"
  while :; do
    match_list "$cur" "$list" && return 0
    case "$cur" in */*) cur="${cur%/*}" ;; *) return 1 ;; esac
  done
}
keep_path(){ # $1 = path relative to tree root
  local p="$1"
  if [ -n "$GRAB_EXCLUDE" ] && ancestor_match "$p" "$GRAB_EXCLUDE"; then return 1; fi
  if [ -z "$GRAB_INCLUDE" ]; then return 0; fi
  ancestor_match "$p" "$GRAB_INCLUDE"
}
prune_tree(){ # TREE INCLUDE EXCLUDE
  local tree="$1" inc="$2" exc="$3" p cur
  [ -d "$tree" ] || return 0
  [ -n "$inc$exc" ] || return 0
  local -A keep=()
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    if [ -n "$exc" ] && ancestor_match "$p" "$exc"; then continue; fi
    if [ -z "$inc" ] || ancestor_match "$p" "$inc"; then
      cur="$p"
      while :; do
        keep["$cur"]=1
        case "$cur" in */*) cur="${cur%/*}" ;; *) break ;; esac
      done
    fi
  done < <( cd "$tree" && find . -mindepth 1 | sed 's|^\./||' )
  # second pass, deepest first, so emptied directories disappear cleanly
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    [ -n "${keep[$p]:-}" ] || rm -rf "$tree/$p"
  done < <( cd "$tree" && find . -mindepth 1 | sed 's|^\./||' | awk -F/ '{print NF, $0}' | sort -rn | cut -d' ' -f2- )
}

# ------------------------------------------------------------------ 6. extract
# A single-file grab may be asked for a different *name* than the source file
# (bedrock's /data diversion names every payload g<N>-<basename>), so extract
# into a scratch dir and move the file onto the requested name.
place_single(){ # SRCFILE DEST
  local srcf="$1" dest="$2" tmpd
  tmpd="$(dirname "$dest")/.gsi-file.$$"
  mkdir -p "$tmpd" "$(dirname "$dest")"
  ( cd "$(dirname "$srcf")" && tar "${TARFLAGS[@]}" -cf - -- "$(basename "$srcf")" ) \
    | ( cd "$tmpd" && tar "${TARFLAGS[@]}" -xf - )
  [ -e "$tmpd/$(basename "$srcf")" ] || { rm -rf "$tmpd"; die "could not extract $srcf"; }
  mv -f "$tmpd/$(basename "$srcf")" "$dest"
  rm -rf "$tmpd"
}

TMP_OUT_DIR=""
case "$GRAB_MODE" in
  file)
    [ -f "$SRC/$SRC_REL" ] || [ -L "$SRC/$SRC_REL" ] || die "$GRAB_FROM is not a file"
    place_single "$SRC/$SRC_REL" "$OUT_PATH"
    ;;
  tree)
    [ -d "$SRC/$SRC_REL" ] || die "$GRAB_FROM is not a directory"
    TMP_OUT_DIR="$OUT/.gsi-tmp.$$"
    mkdir -p "$TMP_OUT_DIR"
    ( cd "$SRC" && tar "${TARFLAGS[@]}" -cf - -- "$SRC_REL" ) \
      | ( cd "$TMP_OUT_DIR" && tar "${TARFLAGS[@]}" -xf - )
    TREE="$TMP_OUT_DIR/$SRC_REL"
    prune_tree "$TREE" "$GRAB_INCLUDE" "$GRAB_EXCLUDE"
    mkdir -p "$(dirname "$OUT_PATH")"
    if [ -z "$(ls -A "$TREE" 2>/dev/null)" ]; then
      if [ "$ARG_OPTIONAL" = "true" ]; then
        say "optional grab matched nothing after include/exclude filtering; skipping"
        exit 0
      fi
      die "include/exclude filters matched nothing under $GRAB_FROM"
    fi
    cp -a "$TREE/." "$OUT_PATH/"
    ;;
  apk)
    # APKs arriving via the gsi source (rare): treated as a single file grab.
    [ -f "$SRC/$SRC_REL" ] || [ -L "$SRC/$SRC_REL" ] || die "$GRAB_FROM is not a file"
    place_single "$SRC/$SRC_REL" "$OUT_PATH"
    ;;
  *) die "unknown GRAB_MODE '$GRAB_MODE' (expected file|tree|apk)" ;;
esac

rm -rf "${TMP_OUT_DIR:-}" 2>/dev/null || true
TMP_OUT_DIR=""
[ -e "$OUT_PATH" ] || die "grab produced no output at $OUT_PATH"
exit 0

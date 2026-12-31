#!/usr/bin/env bash
# bedrock grabber: gsi — reference implementation.
#
# Turns a GSI distribution into files on disk. Two ways to read the image, and
# the default needs neither root nor /dev/fuse:
#
#   extract (default)  read the image with debugfs (ext4) or fsck.erofs (erofs)
#                      and write the files out. No mount, no FUSE, no root.
#                      Content, modes and mtimes come out of the extractor; the
#                      image's real uid/gid are read back separately and handed
#                      to bedrock in $GRAB_META, which is where ownership ends up
#                      in the image (bedrock's fs_config), not the staging tree.
#   mount              mount read-only with fuse2fs/erofsfuse and tar the files
#                      out, which carries xattrs (SELinux labels, capabilities)
#                      as well. Opt in with BEDROCK_GSI_BACKEND=mount or
#                      `bedrock build --gsi-backend mount`.
#
# Why a grabber at all: Google distributes GSIs as a zip containing one or more
# filesystem images, so getting files out of a GSI means unpacking the zip,
# converting the sparse images, and reading a filesystem. This grabber
# formalizes that, caches every stage keyed by sha256, and resolves grab paths
# against the "running system" view of the GSI. The unpacked, converted images
# are cached in the source's cache entry and reused by every grab of that
# source — a build runs this grabber once per grab, but the zip is unpacked
# and sparse-converted only once (see section 3), and each subtree dumped out
# of an image is cached in the entry too, so a plan that grabs /system/app
# dozens of times reads it from the image once (see the dumped-subtree cache
# at fs_dump) — the entry, extracted images included, is dropped by bedrock
# only after the whole build finishes. GSIs
# ship system.img in one of two layouts (see the resolution rules at section 5):
#   /system/...            -> the system tree, wherever the image puts it
#   /system/system_ext/... -> system_ext content (flattened in system.img or in system_ext.img)
#   /system/product/...    -> product content  (same idea)
#
# The source may be a GSI zip or a bare filesystem image (bedrock build
# --gsi system.img), and SOURCE_URL is whatever the repo pins — or the
# local file / URL --gsi overrides it with. A local file is copied into the
# cache rather than fetched.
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
GRAB_META="${GRAB_META:-}"
BACKEND="${BEDROCK_GSI_BACKEND:-extract}"

die(){ printf 'grabber[gsi]: ERROR: %s\n' "$*" >&2; exit 1; }
say(){ printf 'grabber[gsi]: %s\n' "$*" >&2; }
warn(){ printf 'grabber[gsi]: WARNING: %s\n' "$*" >&2; }

# Resolve a SOURCE_URL that names a local file to a path on disk. Handles
# file:// URLs (what `bedrock build --gsi <path>` produces, localhost host and
# %XX escapes included) and bare paths (absolute, relative, ~-prefixed).
# Prints the path and returns 0 if it is a readable regular file; otherwise
# prints nothing and returns 1 (the source is remote, so callers should fetch
# it instead).
_local_source_path(){
  local u="$1" p
  case "$u" in
    file://localhost/*) p="${u#file://localhost}" ;;
    file://*)           p="${u#file://}" ;;
    *://*)              return 1 ;;   # a remote URL, not a local file
    *)                  p="$u" ;;     # bare path
  esac
  case "$p" in
    '~'|'~/'*) p="$HOME${p#\~}" ;;
  esac
  if [ "${p#*%}" != "$p" ]; then
    # decode %XX escapes (only a hand-written file:// URL needs this;
    # bedrock's own file:// URLs carry the path literally)
    local dec="" i c hex
    for ((i=0; i<${#p}; i++)); do
      c="${p:i:1}"
      if [ "$c" = "%" ] && [ $((i+2)) -lt ${#p} ]; then
        hex="${p:i+1:2}"
        case "$hex" in
          *[!0-9a-fA-F]*) dec+="$c" ;;
          *) dec+="$(printf '\\x%s' "$hex")"; i=$((i+2)) ;;
        esac
      else
        dec+="$c"
      fi
    done
    p="$dec"
  fi
  [ -f "$p" ] && { printf '%s' "$p"; return 0; }
  return 1
}

# "<size> <mtime>" of a file, for cache provenance/freshness checks.
_local_stat(){ stat -c '%s %Y' "$1" 2>/dev/null || true; }

# 0 if the cache entry in $1 was copied from the local file $2 and that file
# has not changed (same path, size and mtime) since. A marker written by a
# remote download, or left by a different local file, never matches — so a
# cached artifact fetched under the same sha256 earlier cannot stand in for
# the local file the user pointed at this time.
_local_cache_fresh(){ # CACHE_DIR PATH
  local marker="$1/local-source" mpath mstat
  [ -f "$marker" ] || return 1
  IFS=$'\t' read -r mpath mstat < "$marker" || return 1
  [ "$mpath" = "$2" ] || return 1
  [ "$mstat" = "$(_local_stat "$2")" ]
}

case "$BACKEND" in
  extract|mount) ;;
  *) warn "unknown BEDROCK_GSI_BACKEND '$BACKEND'; using extract"; BACKEND=extract ;;
esac

ARG_OPTIONAL="$(printf '%s' "$GRAB_ARGS" | jq -r '.optional // false' 2>/dev/null || printf false)"
ARG_ARCH="$(printf '%s' "$GRAB_ARGS" | jq -r '.arch // ""' 2>/dev/null || printf '')"

mkdir -p "$OUT" "$CACHE/files" "$CACHE/parts" "$CACHE/work"

# ---------------------------------------------------------------- 1. hash policy
if [ -z "$SOURCE_SHA256" ]; then
  if [ "${BEDROCK_ALLOW_UNPINNED:-0}" != "1" ]; then
    die "source is not hash-pinned (sha256 empty). Pin it in sources.toml (docs/sources.md), pass --gsi-sha256, or set BEDROCK_ALLOW_UNPINNED=1."
  fi
  say "WARNING: proceeding with UNPINNED source per BEDROCK_ALLOW_UNPINNED=1"
fi
# A local source (--gsi <path>) is copied into the cache, not fetched.
LOCAL_SRC="$(_local_source_path "$SOURCE_URL" || true)"
CACHE_KEY="$SOURCE_SHA256"
if [ -z "$CACHE_KEY" ]; then
  if [ -n "$LOCAL_SRC" ]; then
    # Unpinned local file: key by path+size+mtime so editing the file picks
    # up the new contents instead of serving a stale cache entry, and two
    # different local GSIs never collide in one cache slot.
    LOCAL_STAT="$(_local_stat "$LOCAL_SRC")"
    CACHE_KEY="unpinned-$(printf '%s\t%s' "$LOCAL_SRC" "$LOCAL_STAT" | sha256sum | awk '{print $1}' | cut -c1-16)"
  else
    CACHE_KEY="unpinned-$(printf '%s' "$SOURCE_URL" | sha256sum | awk '{print $1}' | cut -c1-16)"
  fi
fi
CACHE_DIR="$CACHE/files/$CACHE_KEY"
ZIP_PATH="$CACHE_DIR/gsi.zip"
mkdir -p "$CACHE_DIR"

# ---------------------------------------------------------------- 2. acquire
# A local source is copied, not fetched; a remote one is downloaded. Either
# way the bytes are verified against the pin (if any) before they are used.
# The cache is only trusted for a local source when the provenance marker
# recorded at copy time still matches the file on disk (see
# _local_cache_fresh), so a previously downloaded artifact cached under the
# same sha256 cannot silently replace the file the user named.
if [ -f "$ZIP_PATH" ] && { [ -z "$LOCAL_SRC" ] || _local_cache_fresh "$CACHE_DIR" "$LOCAL_SRC"; }; then
  say "using cached GSI: $ZIP_PATH"
else
  TMP="$CACHE/parts/gsi.$$.zip"
  if [ -n "$LOCAL_SRC" ]; then
    say "copying local GSI (Android $ANDROID_VERSION): $LOCAL_SRC"
    cp -f -- "$LOCAL_SRC" "$TMP" \
      || { rm -f "$TMP"; die "copy failed: $LOCAL_SRC"; }
  else
    say "downloading GSI (Android $ANDROID_VERSION): $SOURCE_URL"
    curl -fL --retry 3 --retry-delay 3 -o "$TMP" "$SOURCE_URL" \
      || { rm -f "$TMP"; die "download failed: $SOURCE_URL"; }
  fi
  GOT="$(sha256sum "$TMP" | awk '{print $1}')"
  if [ -n "$SOURCE_SHA256" ]; then
    if [ "$GOT" != "$SOURCE_SHA256" ]; then
      rm -f "$TMP"
      die "sha256 mismatch: expected $SOURCE_SHA256, got $GOT"
    fi
    say "sha256 verified: $GOT"
  else
    # a hash the user did not give is still worth handing back, so the next
    # build can be pinned instead of trusted
    printf '%s\n' "$GOT" > "$CACHE_DIR/download.sha256"
    if [ -n "$LOCAL_SRC" ]; then
      say "local GSI sha256: $GOT (pass --gsi-sha256 $GOT to pin it)"
    else
      say "downloaded sha256: $GOT (pass --gsi-sha256 $GOT to pin it)"
    fi
  fi
  mv -f "$TMP" "$ZIP_PATH"
  if [ -n "$LOCAL_SRC" ]; then
    printf '%s\t%s\n' "$LOCAL_SRC" "$(_local_stat "$LOCAL_SRC")" > "$CACHE_DIR/local-source" || true
  fi
fi

# ------------------------------------------- 3. unzip (or take a bare image)
# bedrock runs this grabber once per grab, and a plan grabs the same GSI
# dozens of times — so unzip + sparse-conversion happen ONCE per source, not
# once per grab. The images they produce are cached in $CACHE_DIR/extracted
# (raw/<base>.img plus a manifest), and every later grab reads from there.
# Living inside $CACHE_DIR is what ties them to the source's lifecycle: the
# entry survives the whole build no matter how many grabs it feeds, bedrock
# drops a newly downloaded entry only when the build is done (--cache keeps
# it, extracted images and all, for the next build), and `bedrock gc` removes
# it with the entry. Nothing here is deleted per grab.
#
# Only per-grab scratch — mounts, debugfs stat command files, the single-file
# temp — lives in $WORK and is removed on exit.
WORK="$CACHE/work/gsi-$$"
mkdir -p "$WORK"
MOUNT_LIST=()
EXTRACT_STAGE=""
cleanup(){
  local m
  for m in "${MOUNT_LIST[@]:-}"; do
    [ -n "$m" ] || continue
    (fusermount3 -u "$m" 2>/dev/null || fusermount -u "$m" 2>/dev/null || umount "$m" 2>/dev/null) || true
  done
  rm -rf "$WORK"
  [ -z "${EXTRACT_STAGE:-}" ] || rm -rf "$EXTRACT_STAGE"
  [ -z "${TMP_OUT_DIR:-}" ] || rm -rf "$TMP_OUT_DIR"
}
trap cleanup EXIT

EXTRACT_DIR="$CACHE_DIR/extracted"
RAW="$EXTRACT_DIR/raw"
declare -A RAWFILE=() KIND=() IBACKEND=()

# The cache is only trusted while it still describes the archive it was built
# from: source.stat records the zip's size+mtime at extraction time, and
# every image the manifest lists must still be there, non-empty. Anything
# else (first grab, a replaced archive, a deleted raw image) rebuilds it.
ZIP_STAT="$(_local_stat "$ZIP_PATH")"
_extracted_valid(){
  [ -f "$EXTRACT_DIR/source.stat" ] && [ -s "$EXTRACT_DIR/images.tsv" ] || return 1
  [ "$(cat "$EXTRACT_DIR/source.stat")" = "$ZIP_STAT" ] || return 1
  local b k f
  while IFS=$'\t' read -r b k f; do
    [ -n "$b" ] || continue
    case "$k" in ext4|erofs) ;; *) return 1 ;; esac
    case "$f" in ""|"."|".."|*/*) return 1 ;; esac   # the manifest holds bare names
    [ -s "$RAW/$f" ] || return 1
  done < "$EXTRACT_DIR/images.tsv"
  return 0
}
_load_extracted(){ # manifest -> RAWFILE/KIND
  RAWFILE=(); KIND=()
  local b k f
  while IFS=$'\t' read -r b k f; do
    [ -n "$b" ] || continue
    RAWFILE[$b]="$RAW/$f"; KIND[$b]="$k"
  done < "$EXTRACT_DIR/images.tsv"
}

if _extracted_valid; then
  _load_extracted
  say "using cached extracted GSI images: $EXTRACT_DIR"
else
  # Build the extraction in a staging dir inside $CACHE_DIR and publish it by
  # rename, manifest last: a grab killed mid-unzip leaves staging scratch
  # (removed by the exit trap), never a half-populated cache the next grab
  # would trust.
  EXTRACT_STAGE="$(mktemp -d "$CACHE_DIR/.extracted.XXXXXX")"
  mkdir -p "$EXTRACT_STAGE/unzip" "$EXTRACT_STAGE/raw"
  say "extracting GSI archive into the cache: $EXTRACT_DIR (reused by every grab of this source)"

  MAGIC4="$(head -c4 "$ZIP_PATH" | od -An -tx1 | tr -d ' \n')"
  if [ "$MAGIC4" = "504b0304" ]; then
    command -v unzip >/dev/null 2>&1 || die "unzip is required (zip, unzip)"
    unzip -oq "$ZIP_PATH" -d "$EXTRACT_STAGE/unzip" || die "unzip failed on $ZIP_PATH"
  else
    # not a zip: the user pointed straight at a filesystem image (`bedrock build
    # --gsi system.img`). Name it system.img so the resolutions below work.
    say "not a zip archive; treating the download as a bare filesystem image"
    cp -f "$ZIP_PATH" "$EXTRACT_STAGE/unzip/system.img"
  fi

  shopt -s nullglob
  IMGS=( "$EXTRACT_STAGE/unzip"/*.img "$EXTRACT_STAGE/unzip"/*/*.img )
  shopt -u nullglob
  [ "${#IMGS[@]}" -gt 0 ] || die "no .img files found inside the GSI zip"

  for IMG in "${IMGS[@]}"; do
    BASE="$(basename "$IMG" .img)"
    [ -n "${RAWFILE[$BASE]:-}" ] && continue
    RAWIMG="$EXTRACT_STAGE/raw/$BASE.img"
    MAGIC="$(head -c4 "$IMG" | od -An -tx1 | tr -d ' \n')"
    if [ "$MAGIC" = "3aff26ed" ]; then
      command -v simg2img >/dev/null 2>&1 \
        || die "the GSI ships a sparse image; install simg2img (android-sdk-libsparse-utils)"
      simg2img "$IMG" "$RAWIMG" || die "simg2img failed on $IMG"
    else
      cp -f "$IMG" "$RAWIMG"
    fi
    # offset 1024: erofs superblock magic (0xE0F5E1E2); offset 1080: ext4 magic (0xEF53)
    FMAGIC="$(dd if="$RAWIMG" bs=1 skip=1080 count=2 2>/dev/null | od -An -tx1 | tr -d ' \n')"
    EMAGIC="$(dd if="$RAWIMG" bs=1 skip=1024 count=4 2>/dev/null | od -An -tx1 | tr -d ' \n')"
    if [ "$EMAGIC" = "e2e1f5e0" ]; then
      KIND[$BASE]="erofs"
    elif [ "$FMAGIC" = "53ef" ]; then
      KIND[$BASE]="ext4"
    else
      # Not a filesystem image: GSI zips sometimes ship vbmeta.img (or a boot
      # image) next to system.img. That is not an error — skip it and keep going.
      # vbmeta.img is the one exception worth keeping: flashing a composed (and
      # therefore unsigned) system.img needs a vbmeta flashed with
      # --disable-verity --disable-verification, and the GSI zip's own vbmeta.img
      # is the standard carrier for those flags. The build ships it beside
      # system.img (see cmd_build); without it the device's existing vbmeta keeps
      # hashtree-verifying system against its own descriptors and the bootloader
      # refuses the composed image — a boot loop on A-only devices, and an
      # automatic revert to the original OS under DSU.
      if [ "$BASE" = "vbmeta" ]; then
        cp -f "$IMG" "$EXTRACT_STAGE/vbmeta.img"
        say "kept $BASE.img: the build ships it beside system.img for the --disable-verity flash"
      else
        say "skipping $BASE.img: not an ext4/erofs filesystem (magic at 1024: $EMAGIC)"
      fi
      rm -f "$RAWIMG"
      continue
    fi
    RAWFILE[$BASE]="$RAWIMG"
    printf '%s\t%s\t%s\n' "$BASE" "${KIND[$BASE]}" "$BASE.img" >> "$EXTRACT_STAGE/images.tsv"
  done
  [ -s "$EXTRACT_STAGE/images.tsv" ] || die "no readable filesystem image inside the GSI zip (found: ${IMGS[*]##*/})"
  # The unpacked members have served their purpose — every filesystem image is
  # converted into raw/ above — so they are not kept: holding the zip, its
  # unpacked (sparse) images and the raw images at once would triple the cache.
  rm -rf "$EXTRACT_STAGE/unzip"
  printf '%s\n' "$ZIP_STAT" > "$EXTRACT_STAGE/source.stat"

  rm -rf "$EXTRACT_DIR"
  mv "$EXTRACT_STAGE" "$EXTRACT_DIR"
  EXTRACT_STAGE=""
  _load_extracted
fi

# ------------------------------------------------------- 4. image access layer
# One interface, two backends. Everything below section 5 works the same either
# way, so nothing downstream has to know whether the bytes came from a mount or
# from an extractor.
#
#   fs_has   BASE PATH          is PATH present in image BASE
#   fs_dump  BASE PATH DESTDIR  write PATH into DESTDIR, print the result path
#   fs_meta  BASE PATH [TREE]  "relpath<TAB>uid<TAB>gid<TAB>mode[<TAB>capabilities=0x..]"

# --- pick a backend per image: extraction when the tool exists, otherwise the
# --- mount backend if FUSE does, and a message that says how to fix it if not.
for BASE in "${!RAWFILE[@]}"; do
  if [ "$BACKEND" = "mount" ]; then
    IBACKEND[$BASE]="mount"; continue
  fi
  case "${KIND[$BASE]}" in
    ext4)
      if command -v debugfs >/dev/null 2>&1; then IBACKEND[$BASE]="extract"
      elif command -v fuse2fs >/dev/null 2>&1; then
        IBACKEND[$BASE]="mount"; warn "debugfs not found; mounting $BASE.img with fuse2fs instead of extracting it"
      else
        die "cannot read $BASE.img: install e2fsprogs (debugfs, or fuse2fs for the mount backend)"
      fi ;;
    erofs)
      if command -v fsck.erofs >/dev/null 2>&1; then IBACKEND[$BASE]="extract"
      elif command -v erofsfuse >/dev/null 2>&1; then
        IBACKEND[$BASE]="mount"; warn "fsck.erofs not found; mounting $BASE.img with erofsfuse instead of extracting it"
      else
        die "cannot read $BASE.img (erofs): install erofs-utils (fsck.erofs, or erofsfuse for the mount backend)"
      fi ;;
  esac
done

# ---------------------------------------------------------------- mount backend
declare -A MOUNTED=()
mount_image(){ # BASE -> sets MOUNTED[BASE]
  local base="$1" mp raw
  [ -n "${MOUNTED[$base]:-}" ] && return 0
  raw="${RAWFILE[$base]}"
  mp="$WORK/mnt/$base"; mkdir -p "$mp"
  case "${KIND[$base]}" in
    erofs)
      erofsfuse "$raw" "$mp" 2>/dev/null || die "erofsfuse failed on $base.img" ;;
    ext4)
      fuse2fs -o ro "$raw" "$mp" 2>/dev/null && [ -n "$(ls -A "$mp" 2>/dev/null)" ] \
        || { (fusermount3 -u "$mp" 2>/dev/null || fusermount -u "$mp" 2>/dev/null || umount "$mp" 2>/dev/null) || true
             die "fuse2fs failed on $base.img"; } ;;
  esac
  MOUNTED[$base]="$mp"; MOUNT_LIST+=("$mp")
}

# -------------------------------------------------------------- extract backend
# debugfs reading is the whole trick: no mount, no root, no /dev/fuse. Two
# details make it usable rather than ornamental:
#   * "rdump" walks a subtree in one process and applies modes and mtimes on the
#     way out (its chown calls fail unprivileged, which is why ownership is read
#     separately instead of trusted from the staging tree);
#   * "stat" prints uid/gid, mode and every extended attribute for one inode,
#     which is the only cheap way to get the image's real uid/gid and file
#     capabilities without root.
_dbgfs(){ # IMG COMMAND
  # stderr flows through: _ext4_dump filters the expected unprivileged chown
  # noise out of it and shows the rest, so a failing rdump never dies silently
  debugfs -R "$2" "$1"
}
_ext4_has(){ # IMG PATH
  local out
  out="$(_dbgfs "$1" "stat \"$2\"" 2>&1 || true)"
  case "$out" in *"Inode:"*) return 0 ;; *) return 1 ;; esac
}
_ext4_isdir(){ # IMG PATH
  local out
  out="$(_dbgfs "$1" "stat \"$2\"" 2>&1 || true)"
  case "$out" in *"Type: directory"*) return 0 ;; *) return 1 ;; esac
}
_ext4_dump(){ # IMG PATH DESTDIR -> prints the extracted path
  local img="$1" p="${2#/}" dest="$3" out
  [ -n "$p" ] || p="/"
  # "Operation not permitted ... while changing ownership" is expected for every
  # file when we are not root; ownership is declared through $GRAB_META instead,
  # so that noise is filtered rather than treated as failure.
  out="$(_dbgfs "$img" "rdump \"$p\" \"$dest\"" 2>&1 || true)"
  printf '%s\n' "$out" \
    | grep -v 'Operation not permitted' \
    | grep -v 'while changing ownership' \
    | grep -v '^$' >&2 || true
  if [ "$p" = "/" ]; then printf '%s' "$dest"
  else printf '%s' "$dest/$(basename "$p")"; fi
}

# Ownership, mode and capabilities out of the image, in one pass.
#
# "debugfs stat" is the cheapest complete answer: it prints User/Group, the mode
# (permission bits, as "Mode:  0%03o"), every extended attribute — including
# security.capability, which no unprivileged copy can carry — and it echoes the
# command it ran, which is what makes a batched session parseable. A "-f" file
# of one stat per path therefore describes a whole subtree in a single process:
# no mount, no root, no /proc/self/fd tricks.
#
#   debugfs: stat "/system/bin/init"
#   Inode: 14   Type: regular    Mode:  0755   Flags: 0x80000
#   User:     0   Group:  2000   Project:     0   Size: 3
#   Extended attributes:
#     security.capability (20) = 01 00 00 02 00 20 00 00 ...
_ext4_meta(){ # IMG TOP TREE -> "rel<TAB>uid<TAB>gid<TAB>mode[<TAB>capabilities=0x..][<TAB>context=..]"
  local img="$1" top="${2#/}" tree="${3:-}" cmds out metapath pending eafile
  cmds="$(mktemp "$WORK/stat.XXXXXX")"
  out="$(mktemp "$WORK/statout.XXXXXX")"
  metapath="$(mktemp "$WORK/statmeta.XXXXXX")"
  pending="$(mktemp "$WORK/statpend.XXXXXX")"
  eafile="$(mktemp "$WORK/statea.XXXXXX")"
  {
    printf 'stat "/%s"\n' "$top"
    if [ -n "$tree" ] && [ -d "$tree" ]; then
      while IFS= read -r p; do
        [ -n "$p" ] || continue
        printf 'stat "/%s"\n' "${top:+$top/}$p"
      done < <( cd "$tree" && find . -mindepth 1 | sed 's|^\./||' )
    fi
  } > "$cmds"
  # a path that vanished between listing and stat is not a reason to lose the
  # rest: the awk only trusts blocks that carry an "Inode:" line
  debugfs -f "$cmds" "$img" >"$out" 2>/dev/null || true
  # stat prints xattr values only up to ~32 bytes; longer SELinux contexts
  # (u:object_r:keystore2_key_contexts_file:s0 and friends) show as
  # "security.selinux (42)" with no value. Those paths go through a second
  # ea_get pass, whose output carries the full value.
  awk -v base="/${top}" -v metafile="$metapath" -v pending="$pending" '
    function emit() {
      # no "Inode:" line means stat found nothing; declaring 0:0/0755 for a path
      # the image does not describe would be a fabrication, not a reading
      if (path == "" || !ok) { path = ""; mode = ""; caps = ""; ctx = ""; sel = 0; return }
      rel = path
      if (base != "/") {
        if (rel == base) rel = "."
        else if (index(rel, base "/") == 1) rel = substr(rel, length(base) + 2)
        else return
      } else if (rel == "/") rel = "."
      else rel = substr(rel, 2)
      if (mode == "") mode = "0755"
      printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\n", rel, path, uid, gid, mode, caps, ctx > metafile
      if (sel) print path > pending
      path = ""; mode = ""; caps = ""; ctx = ""; sel = 0
    }
    /^debugfs: stat "/ {
      emit()
      p = $0
      sub(/^debugfs: stat "/, "", p); sub(/"$/, "", p)
      path = p; uid = "0"; gid = "0"; ok = 0; sel = 0
      next
    }
    /^Inode: / { ok = 1; for (i = 1; i < NF; i++) if ($i == "Mode:") { mode = $(i + 1); break } next }
    /^User: /  { uid = $2; gid = $4; next }
    /security\.capability \(/ {
      # vfs_cap_data, little-endian u32s: magic|permitted[0]|inheritable[0]|permitted[1]|inheritable[1]
      if (NF >= 15) {
        lo = $11 $10 $9 $8
        hi = $19 $18 $17 $16
        if (hi == "" || hi == "00000000") caps = "capabilities=0x" lo
        else caps = "capabilities=0x" hi lo
      }
      next
    }
    /security\.selinux \(/ {
      # the image labels every inode; carrying the source label through means
      # bedrock can relabel the built image exactly as the GSI had it. debugfs
      # prints the value in quotes, with a literal "\000" suffix when the
      # source stored a NUL terminator; long values are omitted entirely.
      v = $0
      if (v ~ /= "/) {
        sub(/^[^"]*"/, "", v); sub(/"$/, "", v); sub(/\\000$/, "", v)
        if (v != "") ctx = v
      } else {
        sel = 1
      }
      next
    }
    END { emit() }
  ' "$out"
  if [ -s "$pending" ]; then
    {
      while IFS= read -r p; do
        [ -n "$p" ] || continue
        printf 'ea_get "%s" security.selinux\n' "$p"
      done < "$pending"
    } > "$cmds"
    debugfs -f "$cmds" "$img" >"$out" 2>/dev/null || true
    awk '
      /^debugfs: ea_get "/ { p = $0; sub(/^debugfs: ea_get "/, "", p); sub(/".*/, "", p); next }
      /^security\.selinux \([0-9]+\)[ \t]*=[ \t]*"/ {
        v = $0
        sub(/^[^"]*"/, "", v); sub(/"$/, "", v); sub(/\\000$/, "", v)
        printf "%s\t%s\n", p, v
      }
    ' "$out" > "$eafile"
  fi
  # stitch the two passes together and emit the declared lines. FILENAME
  # comparison, not NR==FNR: the ea_get pass may legitimately produce nothing,
  # and an empty first file would swallow the second into the lookup table.
  awk -v base="/${top}" -v eaf="$eafile" '
    BEGIN { FS = "\t"; OFS = "\t" }
    FILENAME == eaf { ea[$1] = $2; next }
    {
      rel = $1; uid = $3; gid = $4; mode = $5; caps = $6; ctx = $7
      if (ctx == "" && ($2 in ea)) ctx = ea[$2]
      printf "%s\t%s\t%s\t%s\t%s%s\n", rel, uid, gid, mode, caps, (ctx != "" ? "\tcontext=" ctx : "")
    }
  ' "$eafile" "$metapath"
  rm -f "$cmds" "$out" "$metapath" "$pending" "$eafile"
}

# erofs tools, for the record: fsck.erofs has never grown a --path option — it
# extracts the whole image or nothing — while dump.erofs answers single-path
# questions with --path and prints the entry type on its second line
# ("... directory", "... regular file", "... symlink file"). dump.erofs exits 0
# even for a missing path; the "Path : /..." line is what says the entry exists.
_erofs_path(){ # BASE PATH -> dump.erofs --path output, empty if the path is absent
  local base="$1" p="${2#/}" q out
  case "$p" in ""|"."|"/") q="/" ;; *) q="$p" ;; esac
  out="$(dump.erofs --path="$q" "${RAWFILE[$base]}" 2>/dev/null || true)"
  if printf '%s\n' "$out" | grep -Fxq "Path : /$q"; then
    printf '%s\n' "$out"
    return 0
  fi
  return 1
}
_erofs_isdir(){ # BASE PATH
  local base="$1" p="${2#/}" t out
  if command -v dump.erofs >/dev/null 2>&1; then
    out="$(_erofs_path "$base" "$p")" || return 1
    # the second output line ends in the entry type: "directory", "regular
    # file" or "symlink file"
    case "$out" in *" directory"*) return 0 ;; *) return 1 ;; esac
  fi
  if t="$(_erofs_full_tree "$base")"; then
    case "$p" in ""|"."|"/") return 0 ;; esac
    [ -d "$t/$p" ]; return
  fi
  return 1
}

# The whole-image tree fsck.erofs extracts. Cached in this source's cache
# entry ($CACHE_DIR/erofs-full.<base>), beside the raw image it came from, and
# shared by every grab of this image: extract once, then copy subtrees out of
# it per grab. Living under $CACHE_DIR ties it to the source's lifecycle —
# reused for the whole build (and across builds under --cache), removed with
# the entry when bedrock drops newly downloaded sources after the build, or
# by `bedrock gc`. A sibling "<tree>.complete" marker commits it: the tree
# itself is the image root, so no marker file can live inside it.
declare -A EROFSTREE=()
_erofs_full_tree(){ # BASE -> prints the extracted tree, or fails
  local base="$1" d tmp i
  [ -n "${EROFSTREE[$base]:-}" ] && { printf '%s' "${EROFSTREE[$base]}"; return 0; }
  d="$CACHE_DIR/erofs-full.$base"
  if [ ! -d "$d" ] || [ ! -f "$d.complete" ]; then
    rm -rf "$d" "$d.complete"
    local -a xa=()
    # --xattrs makes the extractor try to set security.* labels; only root can,
    # and the image labels what needs labeling anyway, so ask for it only as root.
    [ "$(id -u)" = 0 ] && xa=( --xattrs )
    for i in 1 2; do
      tmp="$d.tmp.$$.$i"; rm -rf "$tmp"; mkdir -p "$tmp"
      # --preserve-perms keeps the image's modes past the build user's umask;
      # try without it for old fsck.erofs versions that lack the flag
      if { [ "$i" = 1 ] && fsck.erofs --extract="$tmp" --preserve-perms "${xa[@]}" "${RAWFILE[$base]}" >/dev/null 2>&1; } \
         || { [ "$i" = 2 ] && fsck.erofs --extract="$tmp" "${xa[@]}" "${RAWFILE[$base]}" >/dev/null 2>&1; }; then
        mv -f "$tmp" "$d"
        : > "$d.complete"
        break
      fi
      rm -rf "$tmp"
      [ "$i" = 2 ] && return 1
    done
  fi
  EROFSTREE[$base]="$d"
  printf '%s' "$d"
}
_erofs_has(){ # BASE PATH
  local base="$1" p="${2#/}" t
  if command -v dump.erofs >/dev/null 2>&1; then
    _erofs_path "$base" "$p" >/dev/null
    return
  fi
  # no dump.erofs: answer from the full-extraction scratch
  if t="$(_erofs_full_tree "$base")"; then
    case "$p" in ""|"."|"/") return 0 ;; esac
    [ -e "$t/$p" ] || [ -L "$t/$p" ]
    return
  fi
  return 1
}
_erofs_dump(){ # BASE PATH DESTDIR -> prints the extracted path
  local base="$1" p="${2#/}" dest="$3" t bn
  t="$(_erofs_full_tree "$base")" || die "fsck.erofs failed to extract $p from $base.img"
  mkdir -p "$dest"
  if [ "$p" = "/" ] || [ "$p" = "." ]; then
    cp -a "$t/." "$dest/"; printf '%s' "$dest"
  elif [ -e "$t/$p" ] || [ -L "$t/$p" ]; then
    # land the object at dest/<last component>, the same shape debugfs rdump
    # produces, which is what the tree and file branches of section 7 expect.
    # Copy, never move: the tree is the cached whole-image extraction, and a
    # later grab may need this subtree — or something under it — again.
    bn="$(basename "$p")"
    rm -rf "$dest/${bn:?}"; cp -a "$t/$p" "$dest/$bn"; printf '%s' "$dest/$bn"
  else
    die "$p is missing from the fsck.erofs extraction of $base.img"
  fi
}

# ------------------------------------------------------------- the interface
fs_has(){ # BASE PATH
  local base="$1" p="${2#/}"
  case "${IBACKEND[$base]}" in
    mount) mount_image "$base" || return 1
           [ -e "${MOUNTED[$base]}/$p" ] || [ -L "${MOUNTED[$base]}/$p" ] ;;
    *) case "${KIND[$base]}" in
         ext4)  _ext4_has "${RAWFILE[$base]}" "$p" ;;
         erofs) _erofs_has "$base" "$p" ;;
         *) return 1 ;;
       esac ;;
  esac
}

fs_isdir(){ # BASE PATH -> 0 if PATH is a real directory in image BASE
  local base="$1" p="${2#/}"
  case "$p" in ""|"."|"/") return 0 ;; esac
  case "${IBACKEND[$base]}" in
    mount) mount_image "$base" || return 1
           [ -d "${MOUNTED[$base]}/$p" ] ;;
    *) case "${KIND[$base]}" in
         ext4)  _ext4_isdir "${RAWFILE[$base]}" "$p" ;;
         erofs) _erofs_isdir "$base" "$p" ;;
         *) return 1 ;;
       esac ;;
  esac
}

# ---- dumped-subtree cache
# bedrock runs this grabber once per grab, and a plan dumps the same subtree
# dozens of times (in a full aosp-apps + google plan: /system/priv-app 26x,
# /system/system_ext/priv-app 28x, /system/app 25x — each dump extracted into
# per-grab scratch, pruned to one package's files, copied out, and deleted by
# the exit trap). So the dumped object itself is cached in this source's
# entry ($CACHE_DIR/dumps/<key>): the image is read once per distinct
# (backend, image, path), later grabs copy out of the cache, and the copy —
# never the cached object — is what section 7 prunes or moves, so
# include/exclude filters cannot pollute what later grabs reuse. Living in
# the entry ties the cache's life to the source's: it survives the whole
# build, bedrock drops it with a newly downloaded entry when the build
# finishes (--cache keeps it for the next build), and `bedrock gc` removes
# it with the entry. The key carries the raw image's size+mtime, so a
# rebuilt extracted/ (new archive, damaged raw image) can never serve dumps
# of the old bytes. erofs/extract needs none of this: _erofs_dump already
# copies out of the whole-image tree cached in the entry.
_fs_dump_direct(){ # BASE PATH DESTDIR MODE -> prints the landed path, uncached
  local base="$1" p="$2" dest="$3" mode="$4"
  case "$mode" in
    mount)
      mount_image "$base" || return 1
      ( cd "${MOUNTED[$base]}" && tar --xattrs --xattrs-include='*' -cf - -- "$p" ) \
        | ( cd "$dest" && tar --xattrs --xattrs-include='*' -xf - ) \
        || return 1
      # tar preserves the path's own layout under dest, so the dumped object
      # sits at dest/<p> (device-root candidates like system/bin are nested) —
      # report where it really landed, not where a basename would put it
      if [ "$p" = "." ]; then printf '%s' "$dest"
      else printf '%s' "$dest/$p"; fi ;;
    extract)
      # an image-root grab (".") is rdump's "/" form: contents land in dest
      if [ "$p" = "." ]; then p="/"; fi
      _ext4_dump "${RAWFILE[$base]}" "$p" "$dest" ;;
  esac
}
_dump_cache_out(){ # CACHED_OBJECT PATH DESTDIR MODE -> prints the landed path
  local obj="$1" p="$2" dest="$3" mode="$4" target
  mkdir -p "$dest"
  case "$mode" in
    mount)
      if [ "$p" = "." ]; then cp -a "$obj/." "$dest/"; printf '%s' "$dest"; return 0; fi
      target="$dest/$p" ;;
    *) # extract: rdump shape, dest/<basename> (contents in dest for the root)
      if [ "$p" = "." ] || [ "$p" = "/" ]; then cp -a "$obj/." "$dest/"; printf '%s' "$dest"; return 0; fi
      target="$dest/$(basename "$p")" ;;
  esac
  mkdir -p "$(dirname "$target")"
  rm -rf "$target"; cp -a "$obj" "$target"; printf '%s' "$target"
}
_fs_dump_cached(){ # BASE PATH DESTDIR MODE -> prints the landed path
  local base="$1" p="$2" dest="$3" mode="$4"
  local raw="${RAWFILE[$base]}" dumpsdir="$CACHE_DIR/dumps" key obj stage landed
  mkdir -p "$dumpsdir"
  key="$(printf '%s|%s|%s|%s|%s|%s' "$mode" "${KIND[$base]}" "$base" "$p" \
          "$(_local_stat "$raw")" "$CACHE_KEY" | sha256sum | awk '{print $1}')"
  obj="$dumpsdir/$key"
  if [ -f "$obj.complete" ] && { [ -e "$obj" ] || [ -L "$obj" ]; }; then
    say "using cached extraction: $base.img:$p"
    _dump_cache_out "$obj" "$p" "$dest" "$mode"
    return 0
  fi
  # Dump into per-grab scratch (the exit trap removes $WORK, staging
  # included, if this grab dies) and publish by rename, marker last: a grab
  # killed mid-dump never leaves a half-populated object the next grab
  # would trust.
  stage="$(mktemp -d "$WORK/dump-stage.XXXXXX")"
  landed="$(_fs_dump_direct "$base" "$p" "$stage" "$mode")" \
    || { rm -rf "$stage"; return 1; }
  if [ ! -e "$landed" ] && [ ! -L "$landed" ]; then rm -rf "$stage"; return 1; fi
  _ensure_movable "$landed"
  rm -rf "$obj" "$obj.complete"
  mv -f "$landed" "$obj" || { rm -rf "$stage"; return 1; }
  : > "$obj.complete"
  rm -rf "$stage"
  _dump_cache_out "$obj" "$p" "$dest" "$mode"
}

# A dump that lands as a read-only directory (the source image carries 0555
# dirs) cannot be renamed on some filesystems — rename can require write access
# to the directory itself. Every dumped object is bedrock's own copy whose exact
# mode travels in $GRAB_META (re-applied from fs_config at image build), so
# making the copy user-writable before it is moved costs nothing and keeps the
# pipeline working everywhere.
_ensure_movable(){ # LANDED_PATH
  if [ -d "$1" ] && [ ! -L "$1" ]; then
    find "$1" -type d -exec chmod u+w {} + 2>/dev/null || true
  fi
}

fs_dump(){ # BASE PATH DESTDIR -> prints the extracted path
  local base="$1" p="${2#/}" dest="$3"
  [ -n "$p" ] || p="."
  mkdir -p "$dest"
  case "${IBACKEND[$base]}" in
    mount) _fs_dump_cached "$base" "$p" "$dest" mount ;;
    *)
      case "${KIND[$base]}" in
        ext4)  _fs_dump_cached "$base" "$p" "$dest" extract ;;
        erofs) _erofs_dump "$base" "$p" "$dest" ;;
        *) return 1 ;;
      esac ;;
  esac
}

fs_meta(){ # BASE PATH [TREE] -> "rel<TAB>uid<TAB>gid<TAB>mode[<TAB>capabilities=0x..][<TAB>context=..]"
  local base="$1" p="${2#/}" tree="${3:-}" ck cd
  [ -n "$p" ] || p=""
  # one process per image, but several packages grab overlapping subtrees of the
  # same image, so the answer is cached by image + path. The cache lives in
  # this source's entry ($CACHE_DIR/meta), so it shares the entry's lifecycle:
  # kept for the whole build, dropped with it afterwards unless --cache.
  # Include/exclude are part of the key: _fs_meta_uncached stats the *pruned*
  # tree (section 8 passes $NEW), so two grabs of one subtree with different
  # filters must not share an answer — otherwise the first grab's filter decides
  # what every later grab of that subtree gets to declare.
  ck="$(printf '%s|%s|%s|%s|%s' "$CACHE_KEY" "$base" "$p" "$GRAB_INCLUDE" "$GRAB_EXCLUDE" \
        | sha256sum | awk '{print $1}')"
  cd="$CACHE_DIR/meta"
  mkdir -p "$cd"
  if [ -s "$cd/$ck.tsv" ]; then cat "$cd/$ck.tsv"; return 0; fi
  _fs_meta_uncached "$base" "$p" "$tree" | tee "$cd/$ck.tsv"
  return 0
}

_fs_meta_uncached(){ # BASE PATH [TREE]
  local base="$1" p="${2#/}" tree="${3:-}"
  [ -n "$p" ] || p=""
  case "${IBACKEND[$base]}" in
    mount)
      mount_image "$base" || return 0
      ( cd "${MOUNTED[$base]}" || exit 0
        find "${p:-.}" -mindepth 1 -printf '%P\t%U\t%G\t%m\n' 2>/dev/null || true ) ;;
    *)
      case "${KIND[$base]}" in
        ext4)  _ext4_meta "${RAWFILE[$base]}" "$p" "$tree" ;;
        *)     return 0 ;;   # erofs: modes travel with the extraction, owners do not
      esac ;;
  esac
}

# --------------------------------------- 5. resolve GRAB_FROM against the GSI
# Grab paths are "running system" paths. GSIs ship system.img in one of two
# layouts, and both resolve here:
#
#   device-root (what Google's GSI zips ship — Android 13 and up): the image
#     root is the DEVICE root /, holding compatibility symlinks (bin ->
#     /system/bin, etc -> /system/etc, init -> /system/bin/init, ...) beside
#     the real system tree under system/. Resolving /system/X against the
#     image root would grab those symlinks instead of the tree — rdump copies
#     the dangling symlink itself and the build dies with "extraction of
#     /system/bin did not produce a directory". So /system/* maps to system/*
#     inside the image:
#       /system/bin            -> system.img:system/bin
#       /system/system_ext/X   -> system.img:system/system_ext/X  then system_ext.img:X
#       /system/product/X      -> system.img:system/product/X     then product.img:X
#
#   system-as-root (older GSIs, third-party zips): the image root *is* /system,
#     so /system/X maps to image root X:
#       /system/bin            -> system.img:bin
#       /system/system_ext/X   -> system.img:system_ext/X  then system_ext.img:X
#
# The layout is detected once from the system image (image-root "system" is a
# real directory = device-root). The flattened candidate keeps the
# system_ext//product/ prefix — dropping it would resolve to the *main* /etc,
# /framework, ... and silently grab the wrong tree. On top of the mapping, a
# TREE grab only accepts a candidate that is a real directory in the image, so
# a compatibility symlink can never win the resolution: the walk falls through
# to the next candidate (the real tree, or a separate partition image) instead.
#
# APEX modules are the one place where a "running system" path does not exist
# in the image at all. /apex/<module> (bind-mounted at
# /system/apex/<module> on some builds) is a mount point apexd creates at
# boot; taking paths from a running device (adb ls /system/apex) therefore
# produces grabs the image can never satisfy — this is exactly how
# "path not found in the GSI: /system/apex/com.android.art" happened. The
# image packs each module as a FILE inside an apex directory
# (apex/<module>.apex, or apex/<module>.capex when compressed, Android 12+),
# or, on flattened-APEX builds, as the expanded directory apex/<module>/.
# A grab of the module ROOT — bare name, .apex or .capex, under /system/apex,
# a flattened partition's apex dir, or /apex — is therefore resolved to, in
# order: the exact path as written, the .apex sibling file, the .capex
# sibling file, then the flattened directory. A packed file keeps its real
# suffix at the destination (section 8 reports the landed path to bedrock,
# which adopts it in place of the declared one). The one form that still
# cannot resolve on a packed image is a path INSIDE a module
# (/apex/<module>/bin/dex2oat): that lives inside the packed payload
# (apex_payload.img), so it resolves only where the module is flattened in
# the image; on packed images the error says to grab the module instead.
SYSTEM_DEVICE_ROOT=0
if [ -n "${RAWFILE[system]:-}" ] && fs_isdir system "system"; then
  SYSTEM_DEVICE_ROOT=1
  say "system.img is a device-root image: /system paths resolve under system/ inside the image"
fi

# --------------------------------- 5b. root-layer grabs (device-root sources)
# GRAB_MODE=root grabs the image-root layer that surrounds the system tree on a
# device-root image: the compatibility symlinks (bin -> /system/bin, etc ->
# /system/etc, init -> /system/bin/init, ...), the mount-point directories
# (apex, linkerconfig, odm, ...) and the root files (init.environ.rc). Without
# it a composed image is content-at-root: no /init for the boot chain to exec,
# no /system/... paths after first-stage init pivots — an unbootable image.
# On a system-as-root source (image root IS /system) there is no separate layer;
# an optional root grab then matches nothing and the build stays content-at-root.
if [ "$GRAB_MODE" = "root" ]; then
  if [ "$SYSTEM_DEVICE_ROOT" != 1 ]; then
    if [ "$ARG_OPTIONAL" = "true" ]; then
      say "optional root grab: source image has no device-root layer (its image root is /system); skipping"
      exit 0
    fi
    die "root grab on a system-as-root source image: the image root is the /system content, there is no separate root layer"
  fi
  ROOT_TMP="$WORK/root.$$"
  mkdir -p "$ROOT_TMP"
  # list the image root. Android root-entry names contain no spaces; the awk
  # joins fields 9.. anyway, and . / .. / the system tree itself are excluded.
  ROOT_ENTRIES=""
  case "${IBACKEND[system]}" in
    mount) mount_image system || die "could not mount system.img"
           ROOT_ENTRIES="$( cd "${MOUNTED[system]}" && ls -A | grep -vx 'system' || true )" ;;
    *)
      case "${KIND[system]}" in
        ext4)  ROOT_ENTRIES="$(_dbgfs "${RAWFILE[system]}" 'ls -l "/"' 2>/dev/null \
                 | awk 'NF >= 9 && $9 != "." && $9 != ".." && $9 != "system" { name = $9; for (i = 10; i <= NF; i++) name = name " " $i; print name }' \
                 | LC_ALL=C sort -u || true)" ;;
        erofs) ROOT_ENTRIES="$( t="$(_erofs_full_tree system)" && cd "$t" && ls -A | grep -vx 'system' || true )" ;;
      esac ;;
  esac
  n=0
  for e in $ROOT_ENTRIES; do
    landed="$(fs_dump system "/$e" "$ROOT_TMP")" || die "could not extract image-root entry /$e from system.img"
    [ -e "$landed" ] || [ -L "$landed" ] || continue
    _ensure_movable "$landed"
    mkdir -p "$OUT"
    rm -rf "$OUT/$e"
    mv -f "$landed" "$OUT/$e"
    n=$((n + 1))
  done
  rm -rf "$ROOT_TMP"
  if [ "$n" = 0 ]; then
    if [ "$ARG_OPTIONAL" = "true" ]; then
      say "optional root grab: image root carried no grabbable entries; skipping"
      exit 0
    fi
    die "root grab produced nothing (image root has no entries beside system/)"
  fi
  # report the layout + per-entry metadata so bedrock composes a device-root
  # image with the source's ownership/modes/labels. #-lines are comments to
  # bedrock's meta parser, so older versions simply ignore the marker.
  if [ -n "$GRAB_META" ]; then
    printf '# bedrock-output: /\n' > "$GRAB_META" || true
    printf '# bedrock-image-layout: device-root\n' >> "$GRAB_META" || true
    case "${IBACKEND[system]}" in
      mount) meta="$( cd "${MOUNTED[system]}" && find . -mindepth 1 -name system -prune -o -printf '%P\t%U\t%G\t%m\n' 2>/dev/null || true )" ;;
      *)     meta="$(fs_meta system "/" "$OUT" 2>/dev/null || true)" ;;
    esac
    #
    if [ -n "$meta" ]; then
      while IFS=$'\t' read -r mrel muid mgid mmode mrest; do
        [ -n "${mmode:-}" ] || continue
        case "$mrel" in
          .|"") target="$OUT" ;;
          *)    target="$OUT/$mrel" ;;
        esac
        [ -e "$target" ] || [ -L "$target" ] || continue
        printf '%s %s %s %s%s\n' "$mrel" "$muid" "$mgid" "$mmode" "${mrest:+ $mrest}" >> "$GRAB_META"
      done <<< "$meta"
      say "grabbed image-root layer: $n entr(ies), metadata declared"
    fi
  fi
  exit 0
fi

resolve_candidates(){
  local f="$1"
  if [ "$SYSTEM_DEVICE_ROOT" = 1 ]; then
    case "$f" in
      /system)              printf 'system\tsystem\n' ;;
      /system/system_ext/*) printf 'system\tsystem/system_ext/%s\nsystem_ext\t%s\n' "${f#/system/system_ext/}" "${f#/system/system_ext/}" ;;
      /system/product/*)    printf 'system\tsystem/product/%s\nproduct\t%s\n'    "${f#/system/product/}"     "${f#/system/product/}" ;;
      /system/vendor/*)     printf 'system\tsystem/vendor/%s\nvendor\t%s\n'      "${f#/system/vendor/}"      "${f#/system/vendor/}" ;;
      /system/*)            printf 'system\tsystem/%s\n'                         "${f#/system/}" ;;
      /system_ext/*)        printf 'system_ext\t%s\nsystem\tsystem/system_ext/%s\n' "${f#/system_ext/}" "${f#/system_ext/}" ;;
      /product/*)           printf 'product\t%s\nsystem\tsystem/product/%s\n'    "${f#/product/}"            "${f#/product/}" ;;
      /vendor/*)            printf 'vendor\t%s\nsystem\tsystem/vendor/%s\n'      "${f#/vendor/}"             "${f#/vendor/}"             ;;
      /apex/*)              printf 'system\tsystem/apex/%s\nsystem\tsystem/system_ext/apex/%s\nsystem\tsystem/product/apex/%s\nsystem\tsystem/vendor/apex/%s\nsystem_ext\tapex/%s\nproduct\tapex/%s\nvendor\tapex/%s\n' "${f#/apex/}" "${f#/apex/}" "${f#/apex/}" "${f#/apex/}" "${f#/apex/}" "${f#/apex/}" "${f#/apex/}" ;;
      /)                    printf 'system\tsystem\n' ;;
      *) return 1 ;;
    esac
  else
    case "$f" in
      /system)              printf 'system\t.\n' ;;
      /system/system_ext/*) printf 'system\tsystem_ext/%s\nsystem_ext\t%s\n' "${f#/system/system_ext/}" "${f#/system/system_ext/}" ;;
      /system/product/*)    printf 'system\tproduct/%s\nproduct\t%s\n'       "${f#/system/product/}"     "${f#/system/product/}" ;;
      /system/vendor/*)     printf 'system\tvendor/%s\nvendor\t%s\n'         "${f#/system/vendor/}"      "${f#/system/vendor/}" ;;
      /system/*)            printf 'system\t%s\n'                            "${f#/system/}" ;;
      /system_ext/*)        printf 'system_ext\t%s\nsystem\tsystem_ext/%s\n' "${f#/system_ext/}" "${f#/system_ext/}" ;;
      /product/*)           printf 'product\t%s\nsystem\tproduct/%s\n'       "${f#/product/}"     "${f#/product/}" ;;
      /vendor/*)            printf 'vendor\t%s\nsystem\tvendor/%s\n'             "${f#/vendor/}"             "${f#/vendor/}"             ;;
      /apex/*)              printf 'system\tapex/%s\nsystem_ext\tapex/%s\nproduct\tapex/%s\nvendor\tapex/%s\n' "${f#/apex/}" "${f#/apex/}" "${f#/apex/}" "${f#/apex/}" ;;
      /)                    printf 'system\t.\n' ;;
      *) return 1 ;;
    esac
  fi
}

CANDS=()
TRIED=""
while IFS=$'\t' read -r MK REL; do
  [ -n "$MK" ] || continue
  CANDS+=("$MK"$'\t'"$REL")
  [ -n "$TRIED" ] && TRIED="$TRIED, "
  TRIED="$TRIED$MK.img:${REL:-/}"
done < <(resolve_candidates "$GRAB_FROM" || true)

SRC_BASE=""
SRC_REL=""
EFF_MODE="$GRAB_MODE"
EFF_TO="$GRAB_TO"
for cand in "${CANDS[@]}"; do
  IFS=$'\t' read -r MK REL <<< "$cand"
  [ -n "${RAWFILE[$MK]:-}" ] || continue
  if fs_has "$MK" "$REL"; then
    # a tree grab must land on a real directory: an image-root compatibility
    # symlink also answers fs_has, but dumping it would copy the dangling link
    # itself rather than the tree it points into
    if [ "$GRAB_MODE" != "tree" ] || fs_isdir "$MK" "$REL"; then
      SRC_BASE="$MK"; SRC_REL="$REL"; break
    fi
  fi
done

# ---- APEX module fallback (see the section-5 comment) ----
if [ -z "$SRC_BASE" ]; then
  APEX_MODULE=""
  APEX_FROM_BASE=""
  case "$GRAB_FROM" in
    */apex/*)
      _apex_rest="${GRAB_FROM##*/apex/}"
      case "$_apex_rest" in
        */*) : ;;   # inside a module: only real on flattened builds (tried above)
        *)
          APEX_FROM_BASE="$_apex_rest"
          APEX_MODULE="${_apex_rest%.apex}"
          APEX_MODULE="${APEX_MODULE%.capex}"
          ;;
      esac
      ;;
  esac
  if [ -n "$APEX_MODULE" ] && [ "$GRAB_MODE" != "apk" ]; then
    for _suffix in .apex .capex ""; do
      [ -n "$SRC_BASE" ] && break
      for cand in "${CANDS[@]}"; do
        IFS=$'\t' read -r MK REL <<< "$cand"
        [ -n "${RAWFILE[$MK]:-}" ] || continue
        case "$REL" in
          */*) _vrel="${REL%/*}/$APEX_MODULE$_suffix" ;;
          *)   _vrel="$APEX_MODULE$_suffix" ;;
        esac
        [ -n "$TRIED" ] && TRIED="$TRIED, "
        TRIED="$TRIED$MK.img:$_vrel"
        if [ -n "$_suffix" ]; then
          # the packaged module file. Include/exclude filters describe the
          # *expanded* module, so they cannot be honoured against the packed
          # file — a filtered tree grab falls through to the flattened form.
          if [ -n "$GRAB_INCLUDE$GRAB_EXCLUDE" ] && [ "$GRAB_MODE" = "tree" ]; then continue; fi
          if fs_has "$MK" "$_vrel" && ! fs_isdir "$MK" "$_vrel"; then
            SRC_BASE="$MK"; SRC_REL="$_vrel"; EFF_MODE=file; break
          fi
        else
          # the flattened module directory (or a bare-name request in file
          # mode, which is a package bug either way and stays unresolved)
          if { [ "$GRAB_MODE" = "tree" ] || [ "$APEX_FROM_BASE" != "$APEX_MODULE" ]; } \
             && fs_has "$MK" "$_vrel" && fs_isdir "$MK" "$_vrel"; then
            SRC_BASE="$MK"; SRC_REL="$_vrel"; EFF_MODE=tree; break
          fi
        fi
      done
    done
  fi
  if [ -n "$SRC_BASE" ]; then
    say "$GRAB_FROM is an APEX module mount point: the image packs it as $SRC_REL in $SRC_BASE.img; grabbing the packaged module"
    # keep the destination's real suffix when `to` mirrors `from`
    # (.apex requested, .capex shipped — or the bare mount point): a packed
    # APEX renamed to the wrong suffix is one apexd will not activate.
    _to_base="$(basename "$GRAB_TO")"
    case "$_to_base" in
      "$APEX_FROM_BASE"|"$APEX_MODULE"|"$APEX_MODULE.apex"|"$APEX_MODULE.capex")
        _to_dir="$(dirname "$GRAB_TO")"
        if [ "$_to_dir" = "." ]; then EFF_TO="$(basename "$SRC_REL")"
        else EFF_TO="$_to_dir/$(basename "$SRC_REL")"; fi
        ;;
    esac
  fi
fi

if [ -z "$SRC_BASE" ]; then
  _hint=""
  case "$GRAB_FROM" in
    */apex/*)
      _apex_rest="${GRAB_FROM##*/apex/}"
      case "$_apex_rest" in
        */*)
          _mod="${_apex_rest%%/*}"
          _mod="${_mod%.apex}"; _mod="${_mod%.capex}"
          _hint=" — $_apex_rest is inside the $_mod APEX payload: the image packs that module as a file under an apex directory and apexd mounts it at /apex/$_mod at runtime, so paths inside it do not exist in the image; grab the module file or its apex directory instead"
          ;;
        *)
          _hint=" — for an APEX module this looked for the flattened directory and the .apex/.capex packaged files in every apex directory; a bare module name is a runtime mount point, not an image path"
          if [ -n "$GRAB_INCLUDE$GRAB_EXCLUDE" ] && [ "$GRAB_MODE" = "tree" ]; then
            _hint="$_hint (include/exclude filters describe the expanded module, so they cannot be matched against the packed file — grab the module file unfiltered, or the flattened directory)"
          fi
          ;;
      esac
      ;;
  esac
  if [ "$ARG_OPTIONAL" = "true" ]; then
    say "optional grab: $GRAB_FROM not present in GSI for Android $ANDROID_VERSION; skipping$_hint"
    exit 0
  fi
  die "path not found in the GSI: $GRAB_FROM (Android $ANDROID_VERSION) (tried: ${TRIED:-no candidates for this path})$_hint"
fi
say "grabbing $GRAB_FROM (from $SRC_BASE.img: ${SRC_REL:-/}, ${IBACKEND[$SRC_BASE]})"

# -------------------------------------------------------- 6. glob match helpers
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
  local p="$1" list="$2" cur=""
  cur="$p"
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

# ------------------------------------------------------------------ 7. extract
TMP_OUT_DIR=""
OUT_PATH="$OUT$EFF_TO"
NEW=""
case "$EFF_MODE" in
  file|apk)
    # A single-file grab may be asked for a different *name* than the source file
    # (bedrock's /data diversion names every payload g<N>-<basename>), so extract
    # into a scratch dir and move the file onto the requested name.
    TMP_OUT_DIR="$WORK/single.$$"
    mkdir -p "$TMP_OUT_DIR"
    NEW="$(fs_dump "$SRC_BASE" "$SRC_REL" "$TMP_OUT_DIR")" || die "could not extract $GRAB_FROM from $SRC_BASE.img"
    [ -e "$NEW" ] || [ -L "$NEW" ] || die "extraction produced nothing for $GRAB_FROM"
    mkdir -p "$(dirname "$OUT_PATH")"
    rm -rf "$OUT_PATH"
    mv -f "$NEW" "$OUT_PATH"
    ;;
  tree)
    TMP_OUT_DIR="$WORK/tree.$$"
    mkdir -p "$TMP_OUT_DIR"
    NEW="$(fs_dump "$SRC_BASE" "$SRC_REL" "$TMP_OUT_DIR")" || die "could not extract $GRAB_FROM from $SRC_BASE.img"
    [ -d "$NEW" ] || die "extraction of $GRAB_FROM did not produce a directory"
    prune_tree "$NEW" "$GRAB_INCLUDE" "$GRAB_EXCLUDE"
    mkdir -p "$OUT_PATH"
    if [ -z "$(ls -A "$NEW" 2>/dev/null)" ]; then
      if [ "$ARG_OPTIONAL" = "true" ]; then
        say "optional grab matched nothing after include/exclude filtering; skipping"
        exit 0
      fi
      die "include/exclude filters matched nothing under $GRAB_FROM"
    fi
    cp -a "$NEW/." "$OUT_PATH/"
    ;;
  *) die "unknown GRAB_MODE '$GRAB_MODE' (expected file|tree|apk)" ;;
esac

# --------------------------------------------- 8. ownership, for bedrock to apply
# The staging tree cannot carry uid/gid without root, so the numbers the image
# needs are declared instead: bedrock writes them into fs_config, which is what
# make_ext4fs/mkfs.erofs actually apply. Without this an unprivileged extraction
# silently turns root:shell into the build user — or worse, into 0:0.
if [ -n "$GRAB_META" ]; then
  # report where the output actually landed, relative to $OUT: resolution may
  # have landed it elsewhere than the declared GRAB_TO (an APEX module mount
  # point resolves to the packaged .apex/.capex file, suffix and all).
  # bedrock adopts this path when the declared one does not exist; the meta
  # parser skips #-lines, so older bedrock versions simply ignore it.
  printf '# bedrock-output: %s\n' "$EFF_TO" > "$GRAB_META" || true
  meta=""
  if [ "$EFF_MODE" = "tree" ]; then
    meta="$(fs_meta "$SRC_BASE" "$SRC_REL" "$NEW")" || meta=""
  else
    # one file (possibly renamed by GRAB_TO): the image says what it is
    meta="$(fs_meta "$SRC_BASE" "$SRC_REL" "" 2>/dev/null || true)"
  fi
  # only paths that survived include/exclude are worth declaring
  if [ -n "$meta" ]; then
    kept=0
    while IFS=$'\t' read -r mrel muid mgid mmode mrest; do
      [ -n "${mmode:-}" ] || continue
      case "$mrel" in
        .) target="$OUT_PATH" ;;
        *) target="$OUT_PATH/$mrel" ;;
      esac
      [ -e "$target" ] || [ -L "$target" ] || continue
      printf '%s %s %s %s%s\n' "$mrel" "$muid" "$mgid" "$mmode" "${mrest:+ $mrest}" >> "$GRAB_META"
      kept=$((kept + 1))
    done <<< "$meta"
    [ "$kept" -gt 0 ] && say "declared ownership/labels for $kept path(s) from the image"
  fi
fi

rm -rf "${TMP_OUT_DIR:-}" 2>/dev/null || true
TMP_OUT_DIR=""
# -L beside -e: the extracted object may be a symlink the image carries
# dangling in the image itself (/system/vendor -> /vendor, dex2oat -> the ART
# apex) — test(1) reports -e false for those, and "produced no output" would
# silently drop them from the build.
[ -e "$OUT_PATH" ] || [ -L "$OUT_PATH" ] || die "grab produced no output at $OUT_PATH"
exit 0

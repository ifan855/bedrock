#!/usr/bin/env bash
# bedrock grabber: file — downloads a single file from a URL and places it.
# Unpinned sources are refused unless BEDROCK_ALLOW_UNPINNED=1.
#
# SPDX-License-Identifier: Apache-2.0
set -Eeuo pipefail

SOURCE_URL="${SOURCE_URL:?SOURCE_URL missing}"
SOURCE_SHA256="${SOURCE_SHA256:-}"
GRAB_TO="${GRAB_TO:?GRAB_TO missing}"
OUT="${OUT:?OUT missing}"
CACHE="${CACHE:?CACHE missing}"

die(){ printf 'grabber[file]: ERROR: %s\n' "$*" >&2; exit 1; }
say(){ printf 'grabber[file]: %s\n' "$*" >&2; }

if [ -z "$SOURCE_SHA256" ]; then
  if [ "${BEDROCK_ALLOW_UNPINNED:-0}" != "1" ]; then
    die "file source is not hash-pinned. Pin sha256 for '$SOURCE_URL' (docs/sources.md) or set BEDROCK_ALLOW_UNPINNED=1."
  fi
  say "WARNING: proceeding with UNPINNED file source per BEDROCK_ALLOW_UNPINNED=1"
fi
CACHE_KEY="$SOURCE_SHA256"
[ -n "$CACHE_KEY" ] || CACHE_KEY="unpinned-$(printf '%s' "$SOURCE_URL" | sha256sum | awk '{print $1}' | cut -c1-16)"
CACHE_DIR="$CACHE/files/$CACHE_KEY"
mkdir -p "$CACHE_DIR" "$OUT" "$CACHE/parts"
F="$CACHE_DIR/file.bin"

if [ -f "$F" ]; then
  say "using cached file: $F"
else
  TMP="$CACHE/parts/file.$$.bin"
  say "downloading: $SOURCE_URL"
  curl -fL --retry 3 --retry-delay 3 -o "$TMP" "$SOURCE_URL" || { rm -f "$TMP"; die "download failed: $SOURCE_URL"; }
  GOT="$(sha256sum "$TMP" | awk '{print $1}')"
  if [ -n "$SOURCE_SHA256" ] && [ "$GOT" != "$SOURCE_SHA256" ]; then
    rm -f "$TMP"; die "sha256 mismatch: expected $SOURCE_SHA256, got $GOT"
  fi
  printf '%s\n' "$GOT" > "$CACHE_DIR/download.sha256"
  mv -f "$TMP" "$F"
fi

OUT_PATH="$OUT$GRAB_TO"
mkdir -p "$(dirname "$OUT_PATH")"
cp -p "$F" "$OUT_PATH"
[ -e "$OUT_PATH" ] || die "grab produced no output at $OUT_PATH"
exit 0

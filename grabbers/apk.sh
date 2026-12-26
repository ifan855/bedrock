#!/usr/bin/env bash
# bedrock grabber: apk — downloads an APK from a URL and places it.
# The APK is verified against SOURCE_SHA256 and cached keyed by that hash.
# Unpinned APK sources are refused unless BEDROCK_ALLOW_UNPINNED=1.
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

SOURCE_URL="${SOURCE_URL:?SOURCE_URL missing}"
SOURCE_SHA256="${SOURCE_SHA256:-}"
GRAB_TO="${GRAB_TO:?GRAB_TO missing}"
OUT="${OUT:?OUT missing}"
CACHE="${CACHE:?CACHE missing}"

die(){ printf 'grabber[apk]: ERROR: %s\n' "$*" >&2; exit 1; }
say(){ printf 'grabber[apk]: %s\n' "$*" >&2; }

if [ -z "$SOURCE_SHA256" ]; then
  if [ "${BEDROCK_ALLOW_UNPINNED:-0}" != "1" ]; then
    die "APK source is not hash-pinned. Pin sha256 for '$SOURCE_URL' (docs/sources.md) or set BEDROCK_ALLOW_UNPINNED=1."
  fi
  say "WARNING: proceeding with UNPINNED APK per BEDROCK_ALLOW_UNPINNED=1"
fi
CACHE_KEY="$SOURCE_SHA256"
[ -n "$CACHE_KEY" ] || CACHE_KEY="unpinned-$(printf '%s' "$SOURCE_URL" | sha256sum | awk '{print $1}' | cut -c1-16)"
CACHE_DIR="$CACHE/files/$CACHE_KEY"
mkdir -p "$CACHE_DIR" "$OUT" "$CACHE/parts"
APK="$CACHE_DIR/file.apk"

if [ -f "$APK" ]; then
  say "using cached APK: $APK"
else
  TMP="$CACHE/parts/apk.$$.bin"
  say "downloading APK: $SOURCE_URL"
  curl -fL --retry 3 --retry-delay 3 -o "$TMP" "$SOURCE_URL" || { rm -f "$TMP"; die "download failed: $SOURCE_URL"; }
  GOT="$(sha256sum "$TMP" | awk '{print $1}')"
  if [ -n "$SOURCE_SHA256" ] && [ "$GOT" != "$SOURCE_SHA256" ]; then
    rm -f "$TMP"; die "sha256 mismatch: expected $SOURCE_SHA256, got $GOT"
  fi
  printf '%s\n' "$GOT" > "$CACHE_DIR/download.sha256"
  # sanity: an APK is a zip archive
  head -c2 "$TMP" | od -An -c | grep -q 'P   K' || { rm -f "$TMP"; die "downloaded file is not a zip/APK"; }
  mv -f "$TMP" "$APK"
fi

OUT_PATH="$OUT$GRAB_TO"
mkdir -p "$(dirname "$OUT_PATH")"
cp -p "$APK" "$OUT_PATH"
chmod 0644 "$OUT_PATH"
[ -e "$OUT_PATH" ] || die "grab produced no output at $OUT_PATH"
exit 0

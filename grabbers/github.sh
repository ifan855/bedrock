#!/usr/bin/env bash
# bedrock grabber: github — downloads a repository archive at a ref and extracts
# a path from it. Used for bedrock's own package and for third-party repos that
# pull from git. Same contract as the gsi grabber, minus SELinux labels (git
# archives carry no SELinux metadata; bedrock's labeling pass handles that).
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
SOURCE_REF="${SOURCE_REF:-}"
GRAB_FROM="${GRAB_FROM:?GRAB_FROM missing}"
GRAB_TO="${GRAB_TO:?GRAB_TO missing}"
GRAB_MODE="${GRAB_MODE:-${GRAB_TYPE:-file}}"
GRAB_INCLUDE="${GRAB_INCLUDE:-}"
GRAB_EXCLUDE="${GRAB_EXCLUDE:-}"
# NB: "${GRAB_ARGS:-{}}" would corrupt a caller-provided object — bash parses
# it as "${GRAB_ARGS:-{" plus a literal "}", doubling the closing brace.
GRAB_ARGS="${GRAB_ARGS:-}"
[ -n "$GRAB_ARGS" ] || GRAB_ARGS='{}'
OUT="${OUT:?OUT missing}"
CACHE="${CACHE:?CACHE missing}"

die(){ printf 'grabber[github]: ERROR: %s\n' "$*" >&2; exit 1; }
say(){ printf 'grabber[github]: %s\n' "$*" >&2; }

REF="$(printf '%s' "$GRAB_ARGS" | jq -r '.ref // ""' 2>/dev/null || printf '')"
[ -n "$REF" ] || REF="$SOURCE_REF"
[ -n "$REF" ] || REF="main"

OWNER="$(printf '%s' "$SOURCE_URL" | sed -E 's#https?://github\.com/([^/]+)/([^/]+).*#\1#')"
REPO="$(printf  '%s' "$SOURCE_URL" | sed -E 's#https?://github\.com/([^/]+)/([^/]+).*#\2#')"
REPO="${REPO%.git}"
[ -n "$OWNER" ] && [ -n "$REPO" ] || die "cannot parse owner/repo from SOURCE_URL: $SOURCE_URL"

if [ -z "$SOURCE_SHA256" ]; then
  say "WARNING: unpinned github source ($OWNER/$REPO@$REF); pin sha256 in sources.toml when possible"
fi
CACHE_KEY="$SOURCE_SHA256"
[ -n "$CACHE_KEY" ] || CACHE_KEY="github-${OWNER}-${REPO}-${REF}"
CACHE_DIR="$CACHE/files/$CACHE_KEY"
mkdir -p "$CACHE_DIR" "$OUT" "$CACHE/parts"
TARBALL="$CACHE_DIR/repo.tar.gz"

if [ -f "$TARBALL" ]; then
  say "using cached archive: $TARBALL"
else
  TMP="$CACHE/parts/gh.$$.tar.gz"
  URL="https://codeload.github.com/$OWNER/$REPO/tar.gz/$REF"
  say "downloading $OWNER/$REPO@$REF"
  curl -fL --retry 3 --retry-delay 3 -o "$TMP" "$URL" || { rm -f "$TMP"; die "download failed: $URL"; }
  if [ -n "$SOURCE_SHA256" ]; then
    GOT="$(sha256sum "$TMP" | awk '{print $1}')"
    [ "$GOT" = "$SOURCE_SHA256" ] || { rm -f "$TMP"; die "sha256 mismatch: expected $SOURCE_SHA256, got $GOT"; }
  fi
  tar -tzf "$TMP" >/dev/null 2>&1 || { rm -f "$TMP"; die "not a valid tar.gz archive"; }
  mv -f "$TMP" "$TARBALL"
fi

WORK="$(mktemp -d "$CACHE/work/gh-XXXXXX")"
cleanup(){ rm -rf "$WORK"; [ -z "${TMP_OUT_DIR:-}" ] || rm -rf "$TMP_OUT_DIR"; }
trap cleanup EXIT
mkdir -p "$WORK/extract"
tar -xzf "$TARBALL" -C "$WORK/extract"

# archive members live under a single root dir like "<repo>-<ref>/"
ROOT="$(cd "$WORK/extract" && ls -A | head -n1)"
[ -n "$ROOT" ] || die "empty archive"
SRC="$WORK/extract/$ROOT/$GRAB_FROM"
case "$GRAB_FROM" in
  /*) die "GRAB_FROM for github sources is archive-relative (no leading slash): $GRAB_FROM" ;;
esac
[ -e "$SRC" ] || die "path not in archive $OWNER/$REPO@$REF: $GRAB_FROM"

TARFLAGS=( --xattrs --xattrs-include='*' )
OUT_PATH="$OUT$GRAB_TO"
TMP_OUT_DIR=""

shopt -s extglob nullglob
match_list(){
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
keep_path(){
  local p="$1"
  if [ -n "$GRAB_EXCLUDE" ] && ancestor_match "$p" "$GRAB_EXCLUDE"; then return 1; fi
  if [ -z "$GRAB_INCLUDE" ]; then return 0; fi
  ancestor_match "$p" "$GRAB_INCLUDE"
}

case "$GRAB_MODE" in
  file)
    [ -f "$SRC" ] || die "$GRAB_FROM is not a file in the archive"
    mkdir -p "$(dirname "$OUT_PATH")"
    cp -p "$SRC" "$OUT_PATH"
    ;;
  tree)
    [ -d "$SRC" ] || die "$GRAB_FROM is not a directory in the archive"
    TMP_OUT_DIR="$(mktemp -d "$OUT/.gh-tmp-XXXXXX")"
    cp -a "$SRC" "$TMP_OUT_DIR/tree"
    TREE="$TMP_OUT_DIR/tree"
    while IFS= read -r p; do
      p="${p#./}"
      [ -n "$p" ] || continue
      keep_path "$p" || rm -rf "$TREE/$p"
    done < <( cd "$TREE" && find . -mindepth 1 | sed 's|^\./||' | awk -F/ '{print NF, $0}' | sort -rn | cut -d' ' -f2- )
    mkdir -p "$(dirname "$OUT_PATH")"
    [ -n "$(ls -A "$TREE" 2>/dev/null)" ] || { say "include/exclude matched nothing; nothing copied"; exit 0; }
    cp -a "$TREE/." "$OUT_PATH/"
    ;;
  *) die "unknown GRAB_MODE '$GRAB_MODE' (expected file|tree)" ;;
esac

rm -rf "$TMP_OUT_DIR" 2>/dev/null || true
TMP_OUT_DIR=""
[ -e "$OUT_PATH" ] || die "grab produced no output at $OUT_PATH"
exit 0

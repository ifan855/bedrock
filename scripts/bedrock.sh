#!/usr/bin/env bash
# bedrock — a package manager for composing Android system images without
# compiling Android from source.  See README.md.
#
# This is the whole of bedrock on a PC: one bash script. It manages repos,
# resolves a plan (the "world"), runs grabbers, assembles system.img, verifies
# it and hands it to the flasher (scripts/bedrock-flash.sh). It also runs
# on-device from /system/bin/bedrock with state in /data/bedrock.
set -Eeuo pipefail

BEDROCK_VERSION="0.2.0"
BEDROCK_REPO_RAW="${BEDROCK_REPO_RAW:-https://raw.githubusercontent.com/ifan855/bedrock/main}"

# --------------------------------------------------------------- payload shim
# Split self-update layout (see README, Self-update): /system/bin/bedrock is a
# thin, stable shim that execs the /data payload when one exists, falling back
# to the in-image copy. On a PC there is no /data payload and this is a no-op.
_self="${BASH_SOURCE[0]:-$0}"
if [ -z "${BEDROCK_NO_PAYLOAD:-}" ] && [ "$_self" != "${BEDROCK_PAYLOAD_SELF:-}" ]; then
  case "$_self" in
    /system/bin/bedrock|/bin/bedrock|/system/xbin/bedrock)
      if [ -x /data/bedrock/current/bedrock ]; then
        BEDROCK_PAYLOAD_SELF="$_self" exec /data/bedrock/current/bedrock "$@"
      fi
      ;;
  esac
fi

# ------------------------------------------------------------------- identity
_on_device=0
if [ -d /system ] && [ -f /system/build.prop ]; then _on_device=1; fi

_bedrock_home_given="${BEDROCK_HOME:-}"
if [ -n "$_bedrock_home_given" ]; then
  BEDROCK_HOME="$_bedrock_home_given"
elif [ "$_on_device" = 1 ]; then
  BEDROCK_HOME="/data/bedrock"
else
  BEDROCK_HOME="$HOME/.bedrock"
fi

BEDROCK_STATE="$BEDROCK_HOME"
BEDROCK_REPOS_DIR="$BEDROCK_HOME/repos"
BEDROCK_REPOS_JSON="$BEDROCK_HOME/repos.json"
BEDROCK_WORLD="$BEDROCK_HOME/world"
BEDROCK_CACHE="$BEDROCK_HOME/cache"
BEDROCK_STAGING="$BEDROCK_HOME/staging"
BEDROCK_HISTORY="$BEDROCK_HOME/history.json"
BEDROCK_TMP="$BEDROCK_HOME/tmp"
BEDROCK_LOG="$BEDROCK_HOME/logs"

# exit codes: 0 ok | 1 generic | 2 plan conflict | 3 verification | 4 flash
EX_OK=0; EX_ERR=1; EX_CONFLICT=2; EX_VERIFY=3; EX_FLASH=4

die(){ local code="${2:-$EX_ERR}"; printf 'bedrock: error: %s\n' "$*"; exit "$code"; }
die2(){ printf 'bedrock: plan conflict: %s\n' "$*" >&2; exit "$EX_CONFLICT"; }
warn(){ printf 'bedrock: warning: %s\n' "$*" >&2; }
note(){ printf 'bedrock: note: %s\n' "$*" >&2; }
info(){ if [ "${BEDROCK_VERBOSE:-0}" = 1 ]; then printf 'bedrock: %s\n' "$*" >&2; fi; }
say(){ printf '%s\n' "$*" >&2; }
need(){ command -v "$1" >/dev/null 2>&1 || die "required tool '$1' not found ($2)"; }

bedrock_require_dirs(){
  mkdir -p "$BEDROCK_REPOS_DIR" "$BEDROCK_CACHE/files" "$BEDROCK_CACHE/parts" \
           "$BEDROCK_CACHE/work" "$BEDROCK_STAGING" "$BEDROCK_TMP" "$BEDROCK_LOG"
  [ -f "$BEDROCK_WORLD" ] || printf '{"schema":1,"packages":{}}\n' > "$BEDROCK_WORLD"
  [ -f "$BEDROCK_REPOS_JSON" ] || printf '[]\n' > "$BEDROCK_REPOS_JSON"
  [ -f "$BEDROCK_HISTORY" ] || printf '{"schema":1,"entries":[]}\n' > "$BEDROCK_HISTORY"
}

# ------------------------------------------------------------------ utilities
_jq(){ jq "$@"; }
json_read(){ # FILE QUERY -> raw string
  jq -r "$2" "$1" 2>/dev/null || printf ''
}
json_valid(){ printf '%s' "$1" | jq -e . >/dev/null 2>&1; }

_ver_lt(){ # dotted numeric compare: _ver_lt A B -> 0 if A < B
  local a b IFS=. ; read -r -a a <<< "$1"; read -r -a b <<< "$2"
  local i
  for i in 0 1 2 3; do
    local x="${a[i]:-0}" y="${b[i]:-0}"
    if [ "$x" -lt "$y" ] 2>/dev/null; then return 0; fi
    if [ "$x" -gt "$y" ] 2>/dev/null; then return 1; fi
  done
  return 1
}
_ver_gt(){ _ver_lt "$2" "$1"; }

history_append(){ # TYPE JSON-EXTRA...
  local type="$1" extra="${2:-\{\}}"
  local tmp="$BEDROCK_TMP/history.$$.json"
  jq --arg t "$type" --argjson e "$extra" --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
     '.entries += [{id: (.entries | length + 1), ts: $ts, type: $t} + $e]' \
     "$BEDROCK_HISTORY" > "$tmp" && mv -f "$tmp" "$BEDROCK_HISTORY"
}

world_write(){ # JSON-STRING
  printf '%s\n' "$1" > "$BEDROCK_WORLD"
}
world_read(){ cat "$BEDROCK_WORLD"; }

world_get(){ # NAME -> {"version":..,"pinned":..} or ""
  jq -r --arg n "$1" '.packages[$n] // empty | tojson' "$BEDROCK_WORLD"
}
world_names(){
  jq -r '.packages | keys[]' "$BEDROCK_WORLD" 2>/dev/null || true
}
# World entries carry an `explicit` flag. Entries the user selected
# (`bedrock install`) are explicit:true -- they are the plan's intent and
# the roots resolution starts from. Entries materialized into a seeded
# (in-image) world because a build actually copied them in -- dependencies
# of explicit packages -- are explicit:false: they record installed reality
# and pin the version that was installed, but they are not independent
# intent. Legacy entries without the flag are explicit (all worlds written
# before this field existed were roots-only).
world_explicit_names(){
  jq -r '.packages | to_entries[] | select(.value.explicit != false) | .key' "$BEDROCK_WORLD" 2>/dev/null || true
}
# After removing packages: drop implicit entries that are no longer
# reachable from any explicit root (e.g. `remove aosp-ui` on a device whose
# world was adopted from an image should not leave aosp-systemui orphaned
# in the plan forever). Best effort: if the remaining plan does not
# resolve, the world is left unchanged for the user to inspect.
_world_prune_implicit(){
  local hasimplicit
  hasimplicit="$(jq -r '[.packages | to_entries[] | select(.value.explicit == false)] | length' "$BEDROCK_WORLD" 2>/dev/null || printf 0)"
  [ "$hasimplicit" != 0 ] || return 0
  local roots=() name ver closure wjson removed="" n
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    ver="$(jq -r --arg n "$name" '.packages[$n].version // ""' "$BEDROCK_WORLD")"
    roots+=("$name@$ver")
  done < <(world_explicit_names)
  [ ${#roots[@]} -gt 0 ] || return 0
  closure="$(
    R_EXPLICIT=()
    _resolve_roots "${roots[@]}" >/dev/null 2>&1 || exit 1
    printf '%s\n' "${R_ORDER[@]}"
  )" || { warn "could not resolve the remaining plan; not pruning dependencies"; return 0; }
  wjson="$(world_read)"
  while IFS= read -r n; do
    [ -n "$n" ] || continue
    [ "$(jq -r --arg n "$n" 'if .packages[$n].explicit == null then "true" else .packages[$n].explicit end' <<< "$wjson")" = "false" ] || continue
    printf '%s\n' "$closure" | grep -qxF "$n" && continue
    wjson="$(jq --arg n "$n" 'del(.packages[$n])' <<< "$wjson")"
    removed="${removed:+$removed }$n"
  done < <(jq -r '.packages | keys[]' <<< "$wjson")
  [ -n "$removed" ] || return 0
  world_write "$wjson"
  say "pruned dependencies no longer required: $removed"
}

# =========================================================== TOML subset parser
# Supports exactly what .pkg / sources.toml / repo.toml need:
#   [table], [[array-of-tables]], bare keys, values:
#   "strings", [ "arrays", "of", "strings" ], { inline = "tables" }, true/false, integers.
# Emits records on stdout, TAB separated:
#   T\t<path>                       plain table header
#   A\t<arraypath>\t<index>         array-of-tables header
#   K\t<path>\t<key>\t<jsonvalue>   key = value (value already JSON-encoded)
_toml_parse(){
  local file="$1"
  [ -f "$file" ] || { printf 'bedrock: error: missing file %s\n' "$file" >&2; return 1; }
  declare -gA TOML_ARR_COUNT=( )
  declare -gA TOML_ARR_LAST=( )
  local curpath="" line buf="" key val seg path is_arr
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    if [ -n "$buf" ]; then
      line="$buf
$line"
      buf=""
    fi
    _toml_strip_comment "$line"; line="$_REPLY"
    # trim
    line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"
    [ -z "$line" ] && continue
    case "$line" in
      "[["*"]]")
        path="${line#"[["}"; path="${path%"]]"}"
        _toml_segments "$path"; seg="$_REPLY"
        TOML_ARR_COUNT[$seg]=$(( ${TOML_ARR_COUNT[$seg]:-0} + 1 ))
        TOML_ARR_LAST[$seg]="${TOML_ARR_COUNT[$seg]}"
        _toml_render "$seg" "${TOML_ARR_LAST[$seg]}"
        curpath="$_REPLY"
        printf 'A\t%s\t%s\n' "$seg" "${TOML_ARR_LAST[$seg]}"
        ;;
      "["*"]")
        path="${line#"["}"; path="${path%"]"}"
        _toml_segments "$path"; seg="$_REPLY"
        curpath="$seg"
        printf 'T\t%s\n' "$seg"
        ;;
      *"="*)
        key="${line%%=*}"
        key="${key#"${key%%[![:space:]]*}"}"; key="${key%"${key##*[![:space:]]}"}"
        val="${line#*=}"
        val="${val#"${val%%[![:space:]]*}"}"
        # multi-line arrays/inline tables: buffer until brackets/braces balance
        while ! _toml_balanced "$val"; do
          IFS= read -r line || true
          [ -n "$line" ] || break
          _toml_strip_comment "$line"; line="$_REPLY"
          line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"
          val="$val $line"
        done
        _toml_json_value "$val" || die "unsupported TOML value for '$key': $val"
        val="$_REPLY"
        printf 'K\t%s\t%s\t%s\n' "$curpath" "$key" "$val"
        ;;
      *)
        die "cannot parse line in ${file}: ${line}"
        ;;
    esac
  done < "$file"
}

_toml_strip_comment(){ # keep quotes intact, stop at first # outside a string
  local s="$1" out="" i c inq=0
  # Fast paths: a line with no '#' is returned as-is, and a line whose text
  # before '#' holds no quote can simply be cut. Only lines with both a quote
  # and a '#' need the character scan (this parser runs over every .pkg line).
  case "$s" in
    *'#'*)
      case "${s%%#*}" in
        *'"'*) ;;
        *) _REPLY="${s%%#*}"; return 0 ;;
      esac
      ;;
    *) _REPLY="$s"; return 0 ;;
  esac
  for ((i=0; i<${#s}; i++)); do
    c="${s:i:1}"
    if [ "$inq" = 1 ]; then
      out+="$c"
      if [ "$c" = '\' ]; then out+="${s:i+1:1}"; i=$((i+1)); fi
      [ "$c" = '"' ] && inq=0
    else
      if [ "$c" = '#' ]; then break; fi
      [ "$c" = '"' ] && inq=1
      out+="$c"
    fi
  done
  _REPLY="$out"
}

_toml_segments(){ # "sources."gsi:18"" -> TAB-joined segments "sources\tgsi:18"
  local s="$1" segs=() cur="" i c inq=0
  for ((i=0; i<${#s}; i++)); do
    c="${s:i:1}"
    case "$c" in
      '"') if [ "$inq" = 0 ]; then inq=1; else inq=0; fi ;;
      '.') if [ "$inq" = 0 ]; then segs+=("$cur"); cur=""; else cur+="$c"; fi ;;
      *) cur+="$c" ;;
    esac
  done
  segs+=("$cur")
  local IFS=.; _REPLY="${segs[*]}"   # dot-joined; quoted segments never contain dots here
}

_toml_render(){ # array path + index -> rendered context path "version[2]" or "version[2].grab[0]"
  local seg="$1" idx="$2" parent leaf base
  case "$seg" in
    *.*) parent="${seg%.*}"; leaf="${seg##*.}" ;;
    *)   parent="";        leaf="$seg" ;;
  esac
  if [ -n "$parent" ]; then
    if [ -n "${TOML_ARR_LAST[$parent]:-}" ]; then
      base="${parent}[${TOML_ARR_LAST[$parent]}]"
    else
      base="$parent"
    fi
    _REPLY="${base}.${leaf}[${idx}]"
  else
    _REPLY="${leaf}[${idx}]"
  fi
}

_toml_balanced(){ # count [] {} outside quotes
  local s="$1" i c inq=0 depth=0
  # Fast path (no backslash escapes): string state can be derived from the
  # parity of quote characters, and the brackets can be counted with parameter
  # expansion instead of a per-character loop.
  case "$s" in
    *\\*) ;;
    *)
      local q="${s//[^\"]/}"
      [ $(( ${#q} % 2 )) -eq 0 ] || return 1
      # count each bracket kind by removing it and comparing lengths
      local t="${s//\"/}" n x
      n=${#t}; depth=0
      x="${t//\[/}";   depth=$(( depth + n - ${#x} ))
      x="${t//\]/}";   depth=$(( depth - (n - ${#x}) ))
      x="${t//\{/}";   depth=$(( depth + n - ${#x} ))
      x="${t//\}/}";   depth=$(( depth - (n - ${#x}) ))
      [ "$depth" -eq 0 ]
      return $?
      ;;
  esac
  for ((i=0; i<${#s}; i++)); do
    c="${s:i:1}"
    if [ "$inq" = 1 ]; then
      [ "$c" = '\' ] && { i=$((i+1)); continue; }
      [ "$c" = '"' ] && inq=0
    else
      case "$c" in
        '"') inq=1 ;;
        '['|'{') depth=$((depth+1)) ;;
        ']'|'}') depth=$((depth-1)) ;;
      esac
    fi
  done
  [ "$depth" -le 0 ] && [ "$inq" = 0 ]
}

_toml_json_value(){ # encode a raw TOML value as JSON
  # Pure-bash for everything a .pkg actually uses (strings, arrays of strings,
  # booleans, integers, flat inline tables). A jq process per value made
  # `repo sync` take minutes once the package set grew to a few hundred grabs;
  # anything unusual still falls back to jq for validation.
  local v="$1"
  case "$v" in
    '"'*)
      # a plain quoted string: first and last byte are a double quote
      if [ "${#v}" -ge 2 ] && [ "${v:0:1}" = '"' ] && [ "${v:${#v}-1:1}" = '"' ]; then
        _REPLY="$v"; return 0
      fi
      return 1
      ;;
    '['*)
      local el='("[^"]*"|-?[0-9]+|true|false)'
      if [[ "$v" =~ ^\[[[:space:]]*\]$ ]] \
         || [[ "$v" =~ ^\[[[:space:]]*${el}([[:space:]]*,[[:space:]]*${el})*[[:space:]]*\]$ ]]; then
        _REPLY="$v"; return 0
      fi
      printf '%s' "$v" | jq -e 'type == "array"' >/dev/null 2>&1 || return 1
      _REPLY="$v"; return 0
      ;;
    '{'*)
      local inner="${v#\{}" out="" pair k2 v2
      inner="${inner%\}}"
      [[ "$inner" != *'{'* && "$inner" != *'['* ]] || return 1
      local -a pairs=()
      IFS=',' read -r -a pairs <<< "$inner"
      for pair in "${pairs[@]}"; do
        pair="${pair#"${pair%%[![:space:]]*}"}"; pair="${pair%"${pair##*[![:space:]]}"}"
        [ -n "$pair" ] || continue
        [[ "$pair" == *=* ]] || return 1
        k2="${pair%%=*}"; k2="${k2//[[:space:]]/}"
        v2="${pair#*=}"; v2="${v2#"${v2%%[![:space:]]*}"}"; v2="${v2%"${v2##*[![:space:]]}"}"
        _toml_json_value "$v2" || return 1
        out+="${out:+,}\"$k2\":$_REPLY"
      done
      _REPLY="{$out}"; return 0
      ;;
    true|false)
      _REPLY="$v"; return 0 ;;
    *)
      [[ "$v" =~ ^-?[0-9]+$ ]] || return 1
      _REPLY="$v"; return 0 ;;
  esac
}
# ============================================================ repo management
# repos.json: [ {name,url,priority,key,last_sync} ]
_repo_entry(){ # NAME -> entry json or ""
  jq -r --arg n "$1" '.[] | select(.name == $n) | tojson' "$BEDROCK_REPOS_JSON" 2>/dev/null || true
}
_repo_priority(){ # NAME -> number
  jq -r --arg n "$1" '.[] | select(.name == $n) | (.priority // 100)' "$BEDROCK_REPOS_JSON" 2>/dev/null || printf 100
}
_repo_url(){ # NAME -> url
  jq -r --arg n "$1" '.[] | select(.name == $n) | .url // ""' "$BEDROCK_REPOS_JSON" 2>/dev/null || printf ''
}

cmd_repo_add(){
  local name="" url="" prio=100 key=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --priority) prio="${2:?--priority needs a number}"; shift 2 ;;
      --key) key="${2:?--key needs a file}"; [ -f "$key" ] || die "key file not found: $key"; key="$(readlink -f "$key")"; shift 2 ;;
      -*) die "unknown repo add option: $1" ;;
      *) if [ -z "$name" ]; then name="$1"; elif [ -z "$url" ]; then url="$1"; else die "too many arguments"; fi; shift ;;
    esac
  done
  [ -n "$name" ] && [ -n "$url" ] || die "usage: bedrock repo add NAME URL [--priority N] [--key FILE]"
  [[ "$name" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "repo name must be lowercase alnum/dash: '$name'"
  [ -z "$(_repo_entry "$name")" ] || die "repo '$name' already registered (bedrock repo remove $name first)"
  printf '[{"name":"%s","url":"%s","priority":%s,"key":"%s","last_sync":null}]\n' \
      "$name" "$url" "$prio" "$key" > "$BEDROCK_TMP/newrepo.json"
  local tmp="$BEDROCK_TMP/repos.$$.json"
  jq -s 'add' "$BEDROCK_REPOS_JSON" "$BEDROCK_TMP/newrepo.json" > "$tmp" && mv -f "$tmp" "$BEDROCK_REPOS_JSON"
  say "repo '$name' registered ($url, priority $prio). Run: bedrock repo sync $name"
}

cmd_repo_remove(){
  local name="${1:?usage: bedrock repo remove NAME}"
  [ -n "$(_repo_entry "$name")" ] || die "repo '$name' is not registered"
  local tmp="$BEDROCK_TMP/repos.$$.json"
  jq --arg n "$name" 'map(select(.name != $n))' "$BEDROCK_REPOS_JSON" > "$tmp" && mv -f "$tmp" "$BEDROCK_REPOS_JSON"
  rm -rf "$BEDROCK_REPOS_DIR/$name"
  say "repo '$name' removed (cached data left in place; bedrock gc cleans it)"
}

cmd_repo_list(){
  if [ "${JSON_OUT:-0}" = 1 ]; then cat "$BEDROCK_REPOS_JSON"; return; fi
  jq -r '.[] | [.name, (.priority|tostring), (.last_sync // "never"), .url] | @tsv' "$BEDROCK_REPOS_JSON" \
    | awk -F'\t' 'BEGIN{printf "%-16s %-9s %-20s %s\n","NAME","PRIORITY","SYNCED","URL"}
                  {printf "%-16s %-9s %-20s %s\n",$1,$2,$3,$4}'
}

cmd_repo_priority(){
  local name="${1:?usage: bedrock repo priority NAME N}" n="${2:?usage: bedrock repo priority NAME N}"
  [[ "$n" =~ ^[0-9]+$ ]] || die "priority must be a number"
  [ -n "$(_repo_entry "$name")" ] || die "repo '$name' is not registered"
  local tmp="$BEDROCK_TMP/repos.$$.json"
  jq --arg n "$name" --argjson p "$n" 'map(if .name == $n then .priority = $p else . end)' \
     "$BEDROCK_REPOS_JSON" > "$tmp" && mv -f "$tmp" "$BEDROCK_REPOS_JSON"
}

_sync_one_repo(){ # NAME
  local name="$1" url; url="$(_repo_url "$name")"
  [ -n "$url" ] || die "repo '$name' has no url"
  local dest="$BEDROCK_REPOS_DIR/$name"
  case "$url" in
    file://*|/*)
      local src="${url#file://}"
      [ -d "$src" ] || die "local repo path not found: $src"
      rm -rf "$dest"; mkdir -p "$(dirname "$dest")"
      cp -a "$src" "$dest"
      ;;
    *)
      need git "repo sync requires git"
      if [ -d "$dest/.git" ]; then
        git -C "$dest" fetch --depth 1 origin >/dev/null 2>&1 || warn "fetch failed for $name; keeping last synced copy"
        git -C "$dest" reset --hard -q FETCH_HEAD >/dev/null 2>&1 || true
      else
        rm -rf "$dest"
        git clone --depth 1 "$url" "$dest" >/dev/null 2>&1 || die "git clone failed: $url"
      fi
      ;;
  esac
  _parse_repo_into_index "$name" "$dest"
  local tmp="$BEDROCK_TMP/repos.$$.json"
  jq --arg n "$name" --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
     'map(if .name == $n then .last_sync = $ts else . end)' "$BEDROCK_REPOS_JSON" > "$tmp" \
     && mv -f "$tmp" "$BEDROCK_REPOS_JSON"
}

cmd_repo_sync(){
  local names=("$@")
  if [ ${#names[@]} -eq 0 ]; then mapfile -t names < <(jq -r '.[].name' "$BEDROCK_REPOS_JSON"); fi
  [ ${#names[@]} -gt 0 ] || die "no repos registered; add one with: bedrock repo add bedrock $BEDROCK_REPO_RAW"
  local n
  for n in "${names[@]}"; do
    _sync_one_repo "$n"
    say "synced repo '$n'"
  done
}

# ------------------------------------------------------- repo content parsing
_verify_repo_signatures(){
  local name="$1" dir="$2" keyfile declared f sig
  keyfile="$(_repo_entry "$name" | jq -r '.key // ""')"
  [ -n "$keyfile" ] || return 0
  [ -f "$keyfile" ] || die "signing key configured but file missing: $keyfile"
  command -v openssl >/dev/null 2>&1 || die "openssl required for repo signature verification"
  declared="$(jq -r '.repo.signing.public_key // ""' "$dir/repo.json" 2>/dev/null || true)"
  [ -n "$declared" ] || warn "repo '$name' has no signing key declared in repo.toml; verification is meaningless without one"
  for f in "$dir"/bedrock/*.pkg; do
    [ -f "$f" ] || continue
    sig="$f.sig"
    [ -f "$sig" ] || die "signed repo: missing signature for $(basename "$f")"
    openssl dgst -sha256 -verify "$keyfile" -signature "$sig" "$f" >/dev/null 2>&1 \
      || die "signature verification FAILED for $(basename "$f")"
  done
  say "  signatures verified against $keyfile"
}

_parse_sources_toml(){ # FILE -> JSON {"name":{...}}
  local recs; recs="$(_toml_parse "$1")" || return 1
  local -A F=() ; local -a NAMES=()
  local t p k v cur="" name
  while IFS=$'\t' read -r t p k v; do
    case "$t" in
      T) cur="$p" ;;
      K)
        if [ "$p" = "" ]; then
          [ "$k" = "schema" ] && [ "$v" = "1" ] || { printf 'unsupported top-level key in sources.toml: %s\n' "$k" >&2; return 1; }
          continue
        fi
        case "$p" in sources.*) ;; *) continue ;; esac
        name="${p#sources.}"
        [ -n "${F[$name|_seen]:-}" ] || NAMES+=("$name")
        F[$name|_seen]=1
        F[$name|$k]="$v"
        ;;
    esac
  done <<< "$recs"
  local out="" n keys
  for n in "${NAMES[@]}"; do
    keys=""
    local kk
    for kk in url sha256 kind arch grabber ref; do
      [ -n "${F[$n|$kk]:-}" ] || continue
      keys+="${keys:+,}$(printf '%s' "$kk" | jq -Rs . | tr -d '\n'):${F[$n|$kk]}"
    done
    out+="${out:+,}$(printf '%s' "$n" | jq -Rs . | tr -d '\n')":{$keys}
  done
  printf '{%s}' "$out"
}

_parse_generic_toml(){ # FILE -> JSON document (tables only, no arrays)
  local recs; recs="$(_toml_parse "$1")" || return 1
  local -A G=() ; local -a PATHS=()
  local t p k v
  while IFS=$'\t' read -r t p k v; do
    case "$t" in
      T) [ -n "${G[$p|_seen]:-}" ] || PATHS+=("$p"); G[$p|_seen]=1 ;;
      K)
        if [ "$p" = "" ]; then
          [ "$k" = "schema" ] && [ "$v" = "1" ] || { printf 'unsupported top-level key: %s\n' "$k" >&2; return 1; }
          continue
        fi
        G["$p|$k"]="$v" ;;
    esac
  done <<< "$recs"
  local out="" p keys kk
  for p in "${PATHS[@]}"; do
    keys=""
    for kk in "${!G[@]}"; do
      [[ "$kk" == "$p|"* ]] || continue
      [[ "$kk" == *"|_seen" ]] && continue
      keys+="${keys:+,}\"${kk#"$p|"}\":${G[$kk]}"
    done
    out+="$p|{$keys}|"
  done
  printf '%s' "$out" | jq -Rs '
    split("|") | map(select(length > 0)) as $a
    | (reduce (range(0; ($a | length) / 2 | floor)) as $i
        ({}; .[$a[2*$i]] = ($a[2*$i+1] | fromjson))) as $t
    | $t
    | reduce ($t | keys[]) as $k ({};
        setpath(($k | split(".")); ($t[$k])))
  '
}

_parse_pkg_file(){ # FILE NAMESTEM REPODIR REPO_NAME PRIORITY -> JSON package object
  local file="$1" stem="$2" repodir="$3" reponame="$4" priop="$5"
  local recs; recs="$(_toml_parse "$file")" || return 1

  local -A PKGF=()
  local -A V_ID=() V_DEP=() V_COMPAT=() V_CONF=()
  local -A V_OVR=() V_SIGN=() V_PAP=() V_PPP=()
  local -A G_F=()
  local -A V_GRABS=()      # version index -> ordered grab indices
  local -A V_GRAB_SEEN=()
  local vi=-1 gj=-1 vi_list=""
  local t p k v idx gidx
  while IFS=$'\t' read -r t p k v; do
    case "$t" in
      A)
        case "$p" in
          version) vi="$k"; gj=-1; vi_list+="${vi_list:+ }$k" ;;
          version.grab) gj="$k" ;;
        esac
        ;;
      K)
        case "$p" in
          package) PKGF["$k"]="$v" ;;
          version\[*\].grab\[*\])
            idx="${p#version\[}"; idx="${idx%%]*}"
            gidx="${p##*.grab\[}"; gidx="${gidx%\]}"
            G_F["$idx,$gidx|$k"]="$v"
            if [ -z "${V_GRAB_SEEN[$idx,$gidx]:-}" ]; then
              V_GRAB_SEEN[$idx,$gidx]=1
              V_GRABS[$idx]+="${V_GRABS[$idx]:+ }$gidx"
            fi
            ;;
          version\[*\])
            idx="${p#version\[}"; idx="${idx%\]}"
            case "$k" in
              id)        V_ID[$idx]="$v" ;;
              depends)   V_DEP[$idx]="$v" ;;
              compat)    V_COMPAT[$idx]="$v" ;;
              conflicts) V_CONF[$idx]="$v" ;;
              overrides) V_OVR[$idx]="$v" ;;
              sign)      V_SIGN[$idx]="$v" ;;
              privapp_package)     V_PAP[$idx]="$v" ;;
              privapp_permissions) V_PPP[$idx]="$v" ;;
            esac
            ;;
        esac
        ;;
    esac
  done <<< "$recs"

  local name; name="$(printf '%s' "${PKGF[name]:-}" | jq -r . 2>/dev/null || true)"
  [ -n "$name" ] || { printf '%s: package has no name\n' "$file" >&2; return 1; }
  [ "$name" = "$stem" ] || { printf '%s: package name "%s" does not match file stem "%s"\n' "$file" "$name" "$stem" >&2; return 1; }

  # ---- build versions array (JSON) with grabs ----
  local versions_json="[" i j g keys first=1
  for i in $(printf '%s' "$vi_list" | tr ' ' '\n' | sort -n | uniq); do
    local gid gdep gcompat gconf garr=""
    gid="${V_ID[$i]:-}"
    [ -n "$gid" ] || { printf '%s: version #%s has no id\n' "$file" "$i" >&2; return 1; }
    gdep="${V_DEP[$i]:-[]}"
    gcompat="${V_COMPAT[$i]:-null}"
    gconf="${V_CONF[$i]:-[]}"
    # overrides / sign / privapp_* are optional per version. overrides declares
    # that this package may overwrite files owned by the listed packages (the
    # explicit alternative to last-writer-wins); sign names a key from the
    # repo's [signing] table; privapp_* describe the privileged permissions a
    # priv-app APK of this package needs, so the build can emit the whitelist
    # and enforce it.
    local govr gsign gpriv
    govr="${V_OVR[$i]:-[]}"
    case "$govr" in
      "[]") ;;
      *) printf '%s' "$govr" | jq -e 'type == "array" and all(.[]; type == "string")' >/dev/null 2>&1 \
           || { printf '%s: version %s: overrides must be a list of package names\n' "$file" "$gid" >&2; return 1; } ;;
    esac
    gsign="${V_SIGN[$i]:-null}"
    case "$gsign" in
      null) ;;
      \"*\") ;;
      *) printf '%s: version %s: sign must be a key name (sign = "platform")\n' "$file" "$gid" >&2; return 1 ;;
    esac
    gpriv="null"
    if [ -n "${V_PAP[$i]:-}" ]; then
      gpriv="{\"package\":${V_PAP[$i]},\"permissions\":${V_PPP[$i]:-[]}}"
    elif [ -n "${V_PPP[$i]:-}" ]; then
      printf '%s: version %s: privapp_permissions needs privapp_package (whose permissions are these?)\n' "$file" "$gid" >&2
      return 1
    fi
    # grabs for this version (one jq process for all of them: a per-grab jq
    # made syncing this repo take minutes)
    local gk gkidx raws="" raw
    for gkidx in ${V_GRABS[$i]:-}; do
      gk="$i,$gkidx"
      keys=""
      local field
      for field in source partition from to type mode install_mode include exclude grabber args; do
        v="${G_F[$gk|$field]:-}"
        [ -n "$v" ] || continue
        # field names are [a-z_]+ by construction: quoting them with jq would be
        # one extra process per field per grab, for nothing
        keys+="${keys:+,}\"$field\":$v"
      done
      [ -n "$keys" ] || continue
      raw="{$keys}"
      local gpart=""
      case "$keys" in
        *'"partition":'*)
          gpart="${keys#*\"partition\":}"
          gpart="${gpart%%,*}"
          gpart="${gpart//\"/}"
          gpart="${gpart// /}"
          ;;
      esac
      case "$gpart" in
        "") ;;
        system|app|priv-app|product|product/app|product/priv-app|\
        system_ext|system_ext/app|system_ext/priv-app|data) ;;
        *) printf '%s: grab in version %s has unknown partition "%s" (expected: system, app, priv-app, product, product/app, product/priv-app, system_ext, system_ext/app, system_ext/priv-app, data)\n' \
             "$file" "$gid" "$gpart" >&2; return 1 ;;
      esac
      case "$raw" in
        *'"source":null'*) printf '%s: grab in version %s is missing source\n' "$file" "$gid" >&2; return 1 ;;
      esac
      case "$raw" in
        *'"to":'*|*'"partition":'*) ;;
        *) printf '%s: grab in version %s needs "to" (or "partition" to derive it)\n' "$file" "$gid" >&2; return 1 ;;
      esac
      raws+="${raws:+,}$raw"
    done
    garr="[]"
    if [ -n "$raws" ]; then
      garr="$(printf '[%s]' "$raws" | jq -c --arg pkgname "$name" '
        # partition = where a grab lands, expressed as a container path:
        #   system / app (system app) / priv-app / product[,/app,/priv-app]
        #   system_ext[,/app,/priv-app] / data (bundled in /system, seeded to /data on first boot)
        # "to" is relative to the container unless it starts with "/", and "from"
        # defaults to the container as written under the running system.
        def container($p):
          if $p == null then null else
          { "system":            "/system",
            "app":               "/system/app",
            "priv-app":          "/system/priv-app",
            "product":           "/system/product",
            "product/app":       "/system/product/app",
            "product/priv-app":  "/system/product/priv-app",
            "system_ext":        "/system/system_ext",
            "system_ext/app":    "/system/system_ext/app",
            "system_ext/priv-app": "/system/system_ext/priv-app",
            "data":              "/data/app" }[$p] // null end;
        map(. as $g
        | ($g.partition // null) as $p
        | (container($p)) as $c
        | ($g.to // (if $p == null then null elif $p == "data" then $pkgname else "" end)) as $to0
        | (if $to0 == null then null
           elif ($to0 | startswith("/")) then $to0
           elif $to0 == "" then $c
           else ($c + "/" + $to0) end) as $to
        | ($g.from // (if $p == null or $p == "data" then null else $c end)) as $from
        | { source: $g.source }
        + (if $to != null then {to: $to} else {} end)
        + (if $from != null then {from: $from} else {} end)
        + { type: ($g.type // $g.mode // (if $p == "data" then "apk" else "file" end)) }
        + (if $p == "data" then { install_mode: ($g.install_mode // "oneshot") }
           elif $g.install_mode != null then { install_mode: $g.install_mode }
           else {} end)
        + (if $p != null then { partition: $p } else {} end)
        + { include: ($g.include // []), exclude: ($g.exclude // []) }
        + (if $g.grabber != null then { grabber: $g.grabber } else {} end)
        + { args: ($g.args // {}) })
      ')" || { printf '%s: cannot parse grabs in version %s (duplicate key or bad value?)\n' "$file" "$gid" >&2; return 1; }
      [ -n "$garr" ] || { printf '%s: cannot parse grabs in version %s\n' "$file" "$gid" >&2; return 1; }
    fi
    if [ "$first" = 1 ]; then first=0; else versions_json+=","; fi
    versions_json+="{\"id\":$gid,\"depends\":$gdep,\"compat\":$gcompat,\"conflicts\":$gconf,\"overrides\":$govr,\"sign\":$gsign,\"privapp\":$gpriv,\"grabs\":$garr}"
    first=0
  done
  versions_json+="]"

  printf '%s' "$versions_json" > "$BEDROCK_TMP/pkg-versions.json"
  _expand_star_versions "$name" "$repodir" || return 1

  local pj keys=""
  for k in name description license; do
    [ -n "${PKGF[$k]:-}" ] || continue
    keys+="${keys:+,}$(printf '%s' "$k" | jq -Rs . | tr -d '\n'):${PKGF[$k]}"
  done
  pj="$(jq -c --argjson o "{$keys}" \
        --slurpfile vers "$BEDROCK_TMP/pkg-versions.json" \
        --arg repo "$reponame" --argjson prio "$priop" '
    {name: .name, description: (.description // ""), license: (.license // ""),
     repo: $repo, priority: $prio,
     versions: ($vers[0] | map({(.id): .}) | add // {})}
    | (if ($o | has("homepage")) then . + {homepage: $o.homepage} else . end)
  ' <<< "{$keys}")"
  printf '%s' "$pj"
}

_pkg_source_prefix(){ # FILE -> source prefix ("gsi") when the file's grabs reference $version
  _toml_parse "$1" 2>/dev/null | awk -F'\t' \
    '$1 == "K" && $3 == "source" { v = $4; gsub(/^"/, "", v); gsub(/"$/, "", v); if (v ~ /\$version/) { p = v; sub(/\$version$/, "", p); sub(/:$/, "", p); print p; exit } }'
}

_pkg_dep_with_version(){ # FILE -> first dependency name whose spec contains $version
  _toml_parse "$1" 2>/dev/null | awk -F'\t' \
    '$1 == "K" && $3 == "depends" && $4 ~ /\$version/ { if (match($4, /"[^"@]+@\$version"/)) { s = substr($4, RSTART + 1, RLENGTH - 2); sub(/@\$version$/, "", s); print s; exit } }'
}

_pkg_version_ids_from_file(){ # FILE -> newline list of the version ids it spells out
  _toml_parse "$1" 2>/dev/null | awk -F'\t' \
    '$1 == "K" && $3 == "id" { v = $4; gsub(/^"/, "", v); gsub(/"$/, "", v); print v }' | sort -u
}

# ---- id="*" expansion -------------------------------------------------------
# A [[version]] with id = "*" applies to every version the package has a source
# for: the sources referenced by its grabs (e.g. "gsi:$version") or, for pure
# metapackages, the versions of a dependency whose spec contains $version —
# walking the dependency chain until a package with a $version source shows up
# (microg -> android -> android-base -> gsi).
_expand_star_versions(){ # PKG_NAME REPODIR  (reads/writes $BEDROCK_TMP/pkg-versions.json)
  local pkgname="$1" repodir="$2"
  local needs_star
  needs_star="$(jq '[.[] | select(.id == "*")] | length' "$BEDROCK_TMP/pkg-versions.json")"
  [ "$needs_star" -gt 0 ] || return 0

  local sources_json="$repodir/sources.json"
  local pass a star vers prefix pfx_arr verlist vid clone
  for pass in 1 2 3; do
    needs_star="$(jq '[.[] | select(.id == "*")] | length' "$BEDROCK_TMP/pkg-versions.json")"
    [ "$needs_star" -gt 0 ] || return 0
    star="$(jq -c '[.[] | select(.id == "*")][0]' "$BEDROCK_TMP/pkg-versions.json")"
    # 1) try a source prefix from grabs:  "gsi:$version"
    prefix="$(printf '%s' "$star" | jq -r '
      [.. | objects | .source? | select(type == "string")]
      | map(select(test("\\$version")))
      | map(capture("^(?<p>[^:]+):\\$version$").p)[0] // empty')"
    if [ -n "$prefix" ]; then
      verlist="$(jq -r --arg p "$prefix" '[keys[] | select(startswith($p + ":")) | sub("^" + $p + ":"; "")] | sort_by(if test("^-?[0-9]+$") then tonumber else . end)' "$sources_json" 2>/dev/null || printf '[]')"
      if [ "$(printf '%s' "$verlist" | jq 'length')" -gt 0 ]; then
        _subst_star "$star" "$verlist" && continue
      fi
    fi
    # 2) fall back to a dependency: the candidate versions are the versions of
    # the dependency the star version points at (the first dep whose spec
    # contains $version, then its own, and so on). A dep that spells out its
    # version ids is used directly (android: a metapackage with explicit
    # per-version depends); otherwise the versions of the source its grabs
    # reference are used ("gms-gsi:$version" -> gms-gsi:8..18). This works
    # mid-sync, before packages.json exists.
    verlist="[]"
    local depname depfile depids dprefix="" cur next seen=" "
    local -a pending=()
    depname="$(printf '%s' "$star" | jq -r '
      [.depends[]? | select(type == "string" and test("\\$version"))]
      | map(capture("^(?<n>[^@]+)@\\$version$").n)[0] // empty')"
    [ -n "$depname" ] && pending+=("$depname")
    while [ "${#pending[@]}" -gt 0 ] && [ "$(printf '%s' "$verlist" | jq 'length')" -eq 0 ]; do
      cur="${pending[0]}"; pending=("${pending[@]:1}")
      case "$seen" in *" $cur "*) continue ;; esac
      seen="$seen$cur "
      depfile="$repodir/bedrock/$cur.pkg"
      [ -f "$depfile" ] || continue
      depids="$(_pkg_version_ids_from_file "$depfile")"
      if [ -n "$depids" ]; then
        verlist="$(printf '%s\n' "$depids" | jq -R . | jq -s 'map(select(. != "*")) | sort_by(if test("^-?[0-9]+$") then tonumber else . end)')"
        [ "$(printf '%s' "$verlist" | jq 'length')" -gt 0 ] && continue
      fi
      dprefix="$(_pkg_source_prefix "$depfile")"
      if [ -n "$dprefix" ]; then
        verlist="$(jq -r --arg p "$dprefix" '[keys[] | select(startswith($p + ":")) | sub("^" + $p + ":"; "")] | sort_by(if test("^-?[0-9]+$") then tonumber else . end)' "$sources_json" 2>/dev/null || printf '[]')"
        [ "$(printf '%s' "$verlist" | jq 'length')" -gt 0 ] && continue
      fi
      next="$(_pkg_dep_with_version "$depfile")"
      [ -n "$next" ] && pending+=("$next")
    done
    if [ "$(printf '%s' "$verlist" | jq 'length')" -gt 0 ]; then
      _subst_star "$star" "$verlist" && continue
    fi
    if [ "$pass" = 3 ]; then
      printf '%s: cannot expand id="*" (no sources or dependencies reference $version)\n' "$pkgname" >&2
      return 1
    fi
  done
}

_subst_star(){ # STAR-VERSION-JSON VERSION-LIST-JSON ; replaces pkg-versions.json
  local star="$1" verlist="$2" out="" v clone
  while IFS= read -r v; do
    clone="$(jq -c --arg v "$v" '
      def subv($x): if type == "string" then sub("\\$version"; $x)
                    elif type == "array" then map(subv($x))
                    elif type == "object" then map_values(subv($x))
                    else . end;
      subv($v) | .id = $v
    ' <<< "$star")"
    out+="${out:+,}$clone"
  done < <(printf '%s' "$verlist" | jq -r '.[]')
  jq -c --argjson star "$star" --argjson expanded "[$out]" \
    '[.[] | select(.id != "*")] + $expanded
     | sort_by(.id | if test("^-?[0-9]+$") then tonumber else . end)' \
    "$BEDROCK_TMP/pkg-versions.json" > "$BEDROCK_TMP/pkg-versions.new.json" \
    && mv -f "$BEDROCK_TMP/pkg-versions.new.json" "$BEDROCK_TMP/pkg-versions.json"
}

_parse_repo_into_index(){ # NAME REPODIR
  local name="$1" dir="$2"
  [ -d "$dir/bedrock" ] || die "repo '$name' has no bedrock/ directory ($dir)"
  local sources_json="{}"
  if [ -f "$dir/sources.toml" ]; then
    sources_json="$(_parse_sources_toml "$dir/sources.toml")" || die "cannot parse $dir/sources.toml"
  fi
  printf '%s\n' "$sources_json" > "$dir/sources.json"
  local repo_json='{"repo":{}}'
  if [ -f "$dir/repo.toml" ]; then
    repo_json="$(_parse_generic_toml "$dir/repo.toml")" || die "cannot parse $dir/repo.toml"
  fi
  printf '%s\n' "$repo_json" > "$dir/repo.json"
  _verify_repo_signatures "$name" "$dir"

  local pkgs="" f bn one priop
  priop="$(_repo_priority "$name")"
  first_pkg=1
  for f in "$dir"/bedrock/*.pkg; do
    [ -f "$f" ] || continue
    bn="$(basename "$f" .pkg)"
    one="$(_parse_pkg_file "$f" "$bn" "$dir" "$name" "$priop")" \
      || die "cannot parse package file $f"
    pkgs+="${pkgs:+,}$one"
  done
  [ -n "$pkgs" ] || die "repo '$name' has no package files under bedrock/"
  printf '[%s]' "$pkgs" > "$dir/packages.json"
  say "  parsed $(printf '%s' "$pkgs" | jq '[.[]]|length' <<< "[$pkgs]") packages from '$name'"
}
# ============================================================== package index
_build_index(){
  local d parts="" idx="$BEDROCK_TMP/index.json"
  for d in "$BEDROCK_REPOS_DIR"/*/packages.json; do
    [ -f "$d" ] || continue
    parts+="${parts:+ }\"$d\""
  done
  [ -n "$parts" ] || die "no synced repos. Run: bedrock repo add <name> <url> && bedrock repo sync"
  # shellcheck disable=SC2086
  eval "jq -s 'add' $parts > '$idx'"
}
_require_index(){ _build_index; }

# highest priority repo wins; equal priority on the same package is an error
_pick_pkg_meta(){ # NAME -> meta json on stdout, return 1 if unknown
  local n="$1"
  local arr
  arr="$(jq -c --arg n "$n" '[.[] | select(.name == $n)] | sort_by(-(.priority))' "$BEDROCK_TMP/index.json")"
  local len; len="$(jq 'length' <<< "$arr")"
  [ "$len" -ge 1 ] || return 1
  if [ "$len" -ge 2 ]; then
    local p0 p1
    p0="$(jq '.[0].priority' <<< "$arr")"; p1="$(jq '.[1].priority' <<< "$arr")"
    [ "$p0" != "$p1" ] || die2 "repos '$(jq -r '.[0].repo, .[1].repo' <<< "$arr" | paste -sd, -)' both ship '$n' at priority $p0; the resolver refuses to guess. Raise one with: bedrock repo priority NAME N"
  fi
  jq -c '.[0]' <<< "$arr"
}

_pkg_version_ids(){ # META -> newline list of version ids, newest-agnostic
  jq -r '.versions | keys[]' <<< "$1"
}

# pick a version: exact want, else newest whose compat window fits $2 (framework)
_pick_version(){ # META WANTVER FRAMEWORK -> version obj json
  local meta="$1" want="$2" fw="${3:-}" ids id best="" bestid=""
  if [ -n "$want" ]; then
    local vj; vj="$(jq -c --arg v "$want" '.versions[$v] // empty' <<< "$meta")"
    [ -n "$vj" ] \
      || die "package '$(jq -r .name <<< "$meta")' has no version '$want' (available: $(jq -r '.versions|keys|join(", ")' <<< "$meta"))"
    printf '%s' "$vj"
    return 0
  fi
  while IFS= read -r id; do
    # compat window
    if [ -n "$fw" ]; then
      local cmin cmax
      cmin="$(jq -r --arg v "$id" '.versions[$v].compat.framework_min // empty' <<< "$meta")"
      cmax="$(jq -r --arg v "$id" '.versions[$v].compat.framework_max // empty' <<< "$meta")"
      if [ -n "$cmin" ] && _ver_lt "$fw" "$cmin"; then continue; fi
      if [ -n "$cmax" ] && _ver_gt "$fw" "$cmax"; then continue; fi
    fi
    if [ -z "$bestid" ] || _ver_gt "$id" "$bestid"; then
      best="$(jq -c --arg v "$id" '.versions[$v]' <<< "$meta")"; bestid="$id"
    fi
  done < <(_pkg_version_ids "$meta")
  [ -n "$bestid" ] || return 1
  printf '%s' "$best"
}

# ================================================================== resolver
declare -gA R_VER=() R_META=() R_VISITING=() R_WORLD_PIN=()
declare -ga R_ORDER=()
declare -g R_FW=""
declare -ga R_EXPLICIT=()

_resolver_visit(){ # NAME WANTVER REQUIRED_BY
  local name="$1" want="$2" by="${3:-explicit}"
  [ -z "${R_VISITING[$name]:-}" ] || die2 "dependency cycle involving '$name'"
  R_VISITING[$name]=1
  local meta
  meta="$(_pick_pkg_meta "$name")" || die "unknown package '$name' (required by '$by'); run bedrock search to see what your repos ship"
  # A bare dependency (no exact @ver in the parent's depends) honours the
  # version recorded in the world file. That is what makes a seeded
  # installed-world -- roots plus explicit:false dependencies with their
  # installed versions -- rebuild to the same closure instead of drifting
  # to whatever is newest compatible today. Exact pins in `depends` still
  # win over world pins.
  [ -n "$want" ] || want="${R_WORLD_PIN[$name]:-}"
  local verobj ver
  verobj="$(_pick_version "$meta" "$want" "$R_FW")" \
    || die2 "no version of '$name' is compatible with framework '${R_FW:-unknown}' (repo: $(jq -r .repo <<< "$meta"))"
  ver="$(jq -r .id <<< "$verobj")"
  if [ -n "${R_VER[$name]:-}" ] && [ "${R_VER[$name]}" != "$ver" ]; then
    die2 "'$name' is already in the plan at ${R_VER[$name]}, but '$by' requires $name@$ver. Version-locked base packages move together: change android@N or use exact pins."
  fi
  # Already fully resolved on an earlier visit: its deps were traversed then,
  # so don't walk them again. Without this, diamond-heavy graphs (every
  # google-*/aosp-* package depends on android@N, which now pulls the Tier 0
  # packages) re-traverse the whole subtree per referencing package.
  if [ -n "${R_VER[$name]:-}" ]; then unset "R_VISITING[$name]"; return 0; fi
  R_VER[$name]="$ver"
  R_META[$name]="$meta"
  R_ORDER+=("$name")
  [ "$name" != "android" ] || R_FW="$ver"
  local dep dname dver
  while IFS= read -r dep; do
    [ -n "$dep" ] || continue
    if [[ "$dep" == *"@"* ]]; then dname="${dep%@*}"; dver="${dep#*@}"; else dname="$dep"; dver=""; fi
    _resolver_visit "$dname" "$dver" "$name@$ver"
  done < <(jq -r '.depends[]? // empty' <<< "$verobj")
  unset "R_VISITING[$name]"
}

_resolver_finish(){
  # conflicts across the resolved set
  local n c meta cjson
  for n in "${R_ORDER[@]}"; do
    meta="${R_META[$n]}"
    while IFS= read -r c; do
      [ -n "$c" ] || continue
      [ -z "${R_VER[$c]:-}" ] || die2 "'$n@${R_VER[$n]}' conflicts with '$c@${R_VER[$c]}' — both are in the plan."
    done < <(jq -r --arg v "${R_VER[$n]}" '.versions[$v].conflicts[]? // empty' <<< "$meta")
  done
  # explicit picks outside their compat window are refused (README: resolver refuses)
  local name want
  for name in "${R_EXPLICIT[@]:-}"; do
    [ -n "$name" ] || continue
    want="${R_VER[$name]}"
    local meta="${R_META[$name]}"
    local cmin cmax
    cmin="$(jq -r --arg v "$want" '.versions[$v].compat.framework_min // empty' <<< "$meta")"
    cmax="$(jq -r --arg v "$want" '.versions[$v].compat.framework_max // empty' <<< "$meta")"
    [ -n "$R_FW" ] || continue
    if [ -n "$cmin" ] && _ver_lt "$R_FW" "$cmin"; then
      die2 "'$name@$want' declares framework_min=$cmin but the plan's framework is android@$R_FW."
    fi
    if [ -n "$cmax" ] && _ver_gt "$R_FW" "$cmax"; then
      die2 "'$name@$want' declares framework_max=$cmax but the plan's framework is android@$R_FW."
    fi
  done
}

_resolve_roots(){ # ARGS: list of "name" or "name@ver"; R_EXPLICIT filled by caller
  _require_index
  declare -gA R_VER=() R_META=() R_VISITING=() R_WORLD_PIN=()
  declare -ga R_ORDER=()
  R_FW=""
  # World-file version pins for bare dependencies (see _resolver_visit).
  if [ -f "$BEDROCK_WORLD" ]; then
    local _wn _wv
    while IFS=$'\t' read -r _wn _wv; do
      [ -n "$_wn" ] && [ -n "$_wv" ] && R_WORLD_PIN["$_wn"]="$_wv"
    done < <(jq -r '.packages // {} | to_entries[] | [.key, (.value.version // "")] | @tsv' "$BEDROCK_WORLD" 2>/dev/null || true)
  fi
  local spec name want
  for spec in "$@"; do
    if [[ "$spec" == *"@"* ]]; then name="${spec%@*}"; want="${spec#*@}"; else name="$spec"; want=""; fi
    _resolver_visit "$name" "$want" "explicit"
  done
  _resolver_finish
}

# build plan.json from resolved state (+ grabbed source resolution happens at build time)
_plan_to_json(){
  local out="[" n first=1 meta verobj
  for n in "${R_ORDER[@]}"; do
    meta="${R_META[$n]}"
    verobj="$(jq -c --arg v "${R_VER[$n]}" '.versions[$v]' <<< "$meta")"
    [ "$first" = 1 ] && first=0 || out+=","
    out+="$(jq -c --argjson meta "$meta" --argjson v "$verobj" --arg ver "${R_VER[$n]}" \
      '{name: .meta.name, version: $ver, repo: .meta.repo, priority: .meta.priority,
        description: .meta.description, depends: (.v.depends // []),
        compat: (.v.compat // null), conflicts: (.v.conflicts // []),
        overrides: (.v.overrides // []), sign: (.v.sign // null),
        privapp: (.v.privapp // null), grabs: (.v.grabs // [])}' \
      <<< "{\"meta\": $meta, \"v\": $verobj}")"
  done
  out+="]"
  local notes="[]" warnings="[]"
  # GMS provider note
  if [ -z "${R_VER[google]:-}" ] && [ -z "${R_VER[microg]:-}" ]; then
    notes="$(jq -c '. + ["no GMS provider in the plan (google or microg): Play Services and the Play Store will not be present. That is a valid choice — add one explicitly if you want it."]' <<< "$notes")"
  fi
  # source health: unpinned hashes, sources with no URL at all (retired GSIs),
  # and optional grabs (a plan that silently loses files when the source lacks them)
  local unpinned=0 nourl=0 noptional=0 ndata=0 nsys=0 g srcname ssha surl srepo_name nopts=""
  for n in "${R_ORDER[@]}"; do
    srepo_name="$(jq -r .repo <<< "${R_META[$n]}")"
    while IFS= read -r g; do
      [ -n "$g" ] || continue
      case "$(printf '%s' "$g" | jq -r '.install_mode // ""')" in
        oneshot|lazily_tracked) ndata=$((ndata + 1)) ;;
        *) nsys=$((nsys + 1)) ;;
      esac
      srcname="$(printf '%s' "$g" | jq -r '.source | if type == "string" then . else "" end')"
      if [ -n "$srcname" ]; then
        ssha="$(jq -r --arg s "$srcname" '.[$s].sha256 // ""' "$BEDROCK_REPOS_DIR/$srepo_name/sources.json" 2>/dev/null || printf '')"
        surl="$(jq -r --arg s "$srcname" '.[$s].url // ""' "$BEDROCK_REPOS_DIR/$srepo_name/sources.json" 2>/dev/null || printf '')"
        [ -n "$ssha" ] || unpinned=$((unpinned + 1))
        [ -n "$surl" ] || nourl=$((nourl + 1))
      else
        printf '%s' "$g" | jq -e '.source | type == "object" and ((.sha256 // "") == "")' >/dev/null 2>&1 \
          && unpinned=$((unpinned + 1))
        printf '%s' "$g" | jq -e '.source | type == "object" and ((.url // "") == "")' >/dev/null 2>&1 \
          && nourl=$((nourl + 1))
      fi
      if printf '%s' "$g" | jq -e '.args.optional == true' >/dev/null 2>&1; then
        noptional=$((noptional + 1))
        case " $nopts " in *" $n "*) ;; *) nopts+="${nopts:+ }$n" ;; esac
      fi
    done < <(jq -r --arg v "${R_VER[$n]}" '.versions[$v].grabs[]? | tojson' <<< "${R_META[$n]}")
  done
  if [ "$unpinned" -gt 0 ]; then
    notes="$(jq -c --arg n "$unpinned" '. + [$n + " source(s) in this plan are not hash-pinned. Build refuses them unless BEDROCK_ALLOW_UNPINNED=1. Pin them (docs/sources.md)."]' <<< "$notes")"
  fi
  if [ "$nourl" -gt 0 ]; then
    warnings="$(jq -c --arg n "$nourl" '. + [$n + " source(s) in this plan have no URL pinned (retired GSIs / unpinned mirrors): the build will stop when it reaches them. Pin a URL+sha256 in sources.toml, or drop those versions from the plan (docs/sources.md)."]' <<< "$warnings")"
  fi
  if [ "$noptional" -gt 0 ]; then
    # name a few packages, not all of them: the note has to stay readable
    local shown="${nopts}" nshown npkgs
    npkgs="$(_count_words "$nopts")"
    if [ "$npkgs" -gt 8 ]; then
      shown="$(_first_words "$nopts" 8) and $((npkgs - 8)) more"
    fi
    notes="$(jq -c --arg n "$noptional" --arg p "$shown" '. + [$n + " grab(s) are optional (" + $p + "): if the source lacks them the build skips them, so the image can be missing files this plan claims to provide — build warns when a whole package ends up empty."]' <<< "$notes")"
  fi
  if [ "$ndata" -gt 0 ] && [ "$nsys" = 0 ]; then
    notes="$(jq -c --arg n "$ndata" '. + ["app-only plan (" + $n + " /data app grab(s)): when a device is reachable, build installs them live and skips composing system.img entirely — apps never need one."]' <<< "$notes")"
  elif [ "$ndata" -gt 0 ]; then
    notes="$(jq -c --arg n "$ndata" '. + ["mixed plan: the " + $n + " /data app grab(s) are live-installed onto the device first, then the system.img is composed."]' <<< "$notes")"
  fi
  jq -n --arg fw "${R_FW:-none}" --argjson packages "$out" --argjson notes "$notes" --argjson warnings "$warnings" \
    '{schema: 1, android_version: $fw, packages: $packages, notes: $notes, warnings: $warnings}' \
    > "$BEDROCK_TMP/plan.json"
  # static write-overlap warnings (build re-checks the real paths)
  local coll
  coll="$(_static_collisions "$BEDROCK_TMP/plan.json")"
  if [ "$(printf '%s' "$coll" | jq 'length' 2>/dev/null || printf 0)" -gt 0 ]; then
    jq --argjson c "$coll" '.notes += $c' "$BEDROCK_TMP/plan.json" > "$BEDROCK_TMP/plan.new.json" \
      && mv -f "$BEDROCK_TMP/plan.new.json" "$BEDROCK_TMP/plan.json"
  fi
}

# ------------------------------------------------------------ write collisions
# Two packages claiming the same destination is the failure mode that produces a
# silently wrong image: every grab overwrites, so the last package in resolver
# order wins and nothing says so. The build catches the real thing (it sees the
# actual paths after grabbing); this is the part decidable from the plan alone,
# so `bedrock plan` can warn before a 20 minute build.
#
# Decidable statically: a file grab whose destination equals another package's
# file destination, or that lands inside another package's tree grab and matches
# that grab's include/exclude filters. tree-vs-tree overlap is not guessed —
# one union glob can legitimately cover disjoint subtrees.
_static_collisions(){ # PLAN.JSON -> JSON array of note strings
  local plan="$1"
  local -a nm=() ov=() ty=() to=() inc=() exc=()
  local a b c d e f i=0
  # \x1f, not a tab: IFS collapses runs of whitespace, so an empty field in a
  # tab-separated row silently shifts every later column by one.
  while IFS=$'\x1f' read -r a b c d e f; do
    [ -n "$a" ] || continue
    nm[i]="$a"; ov[i]="$b"; ty[i]="$c"; to[i]="$d"; inc[i]="$e"; exc[i]="$f"
    i=$((i + 1))
  done < <(jq -r '
    .packages[] as $p | $p.grabs[]?
    | select((.install_mode // "") != "oneshot" and (.install_mode // "") != "lazily_tracked")
    | [ $p.name,
        (($p.overrides // []) | join(";")),
        (.type // "file"),
        (.to // ""),
        ((.include // []) | join(";")),
        ((.exclude // []) | join(";")) ] | join("\u001f")' "$plan" 2>/dev/null)

  local total="$i" out="[]" notes=0
  local file_idx tree_idx rel path
  [ "$total" -ge 2 ] || { printf '[]'; return 0; }
  for ((a = 0; a < total; a++)); do
    for ((b = a + 1; b < total; b++)); do
      [ "${nm[a]}" = "${nm[b]}" ] && continue
      file_idx=""; tree_idx=""
      # same destination, both plain files
      if [ "${ty[a]}" != tree ] && [ "${ty[b]}" != tree ]; then
        [ -n "${to[a]}" ] && [ "${to[a]}" = "${to[b]}" ] && { file_idx="$a"; tree_idx="$b"; rel=""; }
      fi
      # a file landing inside the other's tree grab
      if [ -z "$file_idx" ] && [ "${ty[a]}" = tree ] && [ "${ty[b]}" != tree ] && [ -n "${to[a]}" ]; then
        case "${to[b]}" in
          "${to[a]}"/*) file_idx="$b"; tree_idx="$a"; rel="${to[b]#"${to[a]}"/}" ;;
        esac
      fi
      if [ -z "$file_idx" ] && [ "${ty[b]}" = tree ] && [ "${ty[a]}" != tree ] && [ -n "${to[b]}" ]; then
        case "${to[a]}" in
          "${to[b]}"/*) file_idx="$a"; tree_idx="$b"; rel="${to[a]#"${to[b]}"/}" ;;
        esac
      fi
      [ -n "$file_idx" ] || continue
      # the tree's filters decide whether the file is even in scope
      if [ -n "$rel" ]; then
        if [ -n "${exc[tree_idx]}" ] && _ancestor_match "$rel" "$(printf '%s' "${exc[tree_idx]}" | tr ';' '\n')"; then
          continue
        fi
        if [ -n "${inc[tree_idx]}" ]; then
          _ancestor_match "$rel" "$(printf '%s' "${inc[tree_idx]}" | tr ';' '\n')" || continue
        fi
      fi
      # a declared override is not a collision — it is the fix for one
      case ";${ov[file_idx]};" in *";${nm[tree_idx]};"*) continue ;; esac
      case ";${ov[tree_idx]};" in *";${nm[file_idx]};"*) continue ;; esac
      path="${to[file_idx]}"
      [ -n "$rel" ] && path="${to[tree_idx]}/$rel"
      notes=$((notes + 1))
      [ "$notes" -le 5 ] || continue
      out="$(jq -c --arg t "${nm[file_idx]}" --arg w "${nm[tree_idx]}" --arg p "$path" \
        '. + [$t + " and " + $w + " both provide " + $p + " — the later package in the plan overwrites the earlier one. Declare overrides = [\"" + $w + "\"] on " + $t + " (or remove one) to make the winner explicit."]' <<< "$out")"
    done
  done
  if [ "$notes" -gt 5 ]; then
    out="$(jq -c --arg n "$((notes - 5))" '. + [$n + " more write overlap(s) not shown."]' <<< "$out")"
  fi
  printf '%s' "$out"
}

_count_words(){ # TEXT -> number of words
  local w=0 x
  for x in $1; do w=$((w + 1)); done
  printf '%s' "$w"
}
_first_words(){ # TEXT N -> first N words
  local n="$2" w=0 out="" x
  for x in $1; do
    [ "$w" -lt "$n" ] || break
    out+="${out:+ }$x"; w=$((w + 1))
  done
  printf '%s' "$out"
}

# ============================================================= world (plan)
_parse_spec(){ # "name@ver" -> NAME VER (globals _spec_name/_spec_ver)
  _spec_name="${1%@*}"
  if [[ "$1" == *"@"* ]]; then _spec_ver="${1#*@}"; else _spec_ver=""; fi
}

cmd_install(){
  [ $# -ge 1 ] || die "usage: bedrock install PKG[@VER]..."
  local specs=("$@") spec
  # Packages named on the command line are being (re)installed, so the version
  # stored for them in the plan is dropped before resolving: without that,
  # `install android@15` on a plan holding android@18 is reported as a conflict
  # instead of being the upgrade/downgrade the user asked for.
  local -A replacing=()
  for spec in "${specs[@]}"; do
    _parse_spec "$spec"
    replacing["$_spec_name"]=1
  done
  # resolve world (explicit roots only -- implicit dependency entries in
  # an adopted seeded world are version pins, not independent roots) +
  # the new specs
  local roots=() name ver
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    [ -n "${replacing[$name]:-}" ] && continue
    ver="$(jq -r --arg n "$name" '.packages[$n].version // ""' "$BEDROCK_WORLD")"
    roots+=("$name@$ver")
  done < <(world_explicit_names)
  R_EXPLICIT=()
  for spec in "${specs[@]}"; do
    _parse_spec "$spec"
    roots+=("$spec")
    R_EXPLICIT+=("$_spec_name")
  done
  _resolve_roots "${roots[@]}"
  # write world entries
  local world_json="$(world_read)"
  for spec in "${specs[@]}"; do
    _parse_spec "$spec"
    ver="${R_VER[$_spec_name]}"
    world_json="$(jq --arg n "$_spec_name" --arg v "$ver" \
      '.packages[$n] = {version: $v, pinned: false, explicit: true}' <<< "$world_json")"
  done
  world_write "$world_json"
  for spec in "${specs[@]}"; do
    _parse_spec "$spec"
    say "installed ${_spec_name}@${R_VER[$_spec_name]} into the plan (nothing built yet — run: bedrock plan)"
  done
}

cmd_remove(){
  [ $# -ge 1 ] || die "usage: bedrock remove PKG..."
  local world_json="$(world_read)" n
  for n in "$@"; do
    [ -n "$(world_get "$n")" ] || warn "'$n' is not in the plan"
    world_json="$(jq --arg n "$n" 'del(.packages[$n])' <<< "$world_json")"
  done
  world_write "$world_json"
  # Dependencies recorded in an adopted seeded world that nothing explicit
  # requires any more are pruned, so removing a root actually removes its
  # exclusive dependencies from the plan.
  _world_prune_implicit || true
  # honesty: show what the remaining plan now requires
  local roots=() name ver broken=0
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    ver="$(jq -r --arg n "$name" '.packages[$n].version // ""' "$BEDROCK_WORLD")"
    roots+=("$name@$ver")
  done < <(world_explicit_names)
  if [ ${#roots[@]} -gt 0 ]; then
    if ! ( R_EXPLICIT=(); _resolve_roots "${roots[@]}" ) 2>/dev/null; then
      warn "the remaining plan no longer resolves (a removed package was a dependency). bedrock plan will show the conflict."
    fi
  fi
  say "removed from plan: $*"
}

cmd_upgrade(){
  local targets=("$@")
  if [ ${#targets[@]} -eq 0 ]; then mapfile -t targets < <(world_names); fi
  [ ${#targets[@]} -gt 0 ] || die "plan is empty; nothing to upgrade"
  # android upgrades first: it sets the framework window for everything else
  local android_cur android_new=""
  android_cur="$(jq -r '.packages.android.version // ""' "$BEDROCK_WORLD")"
  local pinned_android
  pinned_android="$(jq -r '.packages.android.pinned // false' "$BEDROCK_WORLD")"
  local t name ver world_json="$(world_read)" changed=()
  if [ "$pinned_android" != "true" ] && [ -n "$android_cur" ]; then
    # newest android version available
    _require_index
    local meta; meta="$(_pick_pkg_meta android)" || true
    if [ -n "$meta" ]; then
      local best="" id
      while IFS= read -r id; do
        if [ -z "$best" ] || _ver_gt "$id" "$best"; then best="$id"; fi
      done < <(_pkg_version_ids "$meta")
      [ -n "$best" ] && android_new="$best"
    fi
    # upgrade android when 'upgrade all', or when android is listed
    local want_android=1
    if [ $# -gt 0 ]; then
      want_android=0
      for t in "${targets[@]}"; do case "$t" in android|android@*) want_android=1 ;; esac; done
    fi
    if [ "$want_android" = 1 ] && [ -n "$android_new" ] && [ "$android_new" != "$android_cur" ]; then
      world_json="$(jq --arg v "$android_new" '.packages.android.version = $v' <<< "$world_json")"
      changed+=("android@$android_new")
    fi
  fi
  # framework = android version after upgrade
  local fw; fw="$(jq -r '.packages.android.version // ""' <<< "$world_json")"
  for t in "${targets[@]}"; do
    case "$t" in android|android@*) continue ;; esac
    _parse_spec "$t"; name="$_spec_name"
    [ -n "$(jq -r --arg n "$name" '.packages[$n].version // ""' <<< "$world_json")" ] || { warn "'$name' is not in the plan; install it first"; continue; }
    if [ "$(jq -r --arg n "$name" '.packages[$n].pinned // false' <<< "$world_json")" = "true" ]; then say "holding pinned $name"; continue; fi
    _require_index
    local meta; meta="$(_pick_pkg_meta "$name")" || die "unknown package '$name'"
    local best="" id cmin cmax
    while IFS= read -r id; do
      cmin="$(jq -r --arg v "$id" '.versions[$v].compat.framework_min // empty' <<< "$meta")"
      cmax="$(jq -r --arg v "$id" '.versions[$v].compat.framework_max // empty' <<< "$meta")"
      if [ -n "$fw" ] && [ -n "$cmin" ] && _ver_lt "$fw" "$cmin"; then continue; fi
      if [ -n "$fw" ] && [ -n "$cmax" ] && _ver_gt "$fw" "$cmax"; then continue; fi
      if [ -z "$best" ] || _ver_gt "$id" "$best"; then best="$id"; fi
    done < <(_pkg_version_ids "$meta")
    [ -n "$best" ] || { warn "no compatible upgrade of '$name' for framework ${fw:-unknown}"; continue; }
    local cur; cur="$(jq -r --arg n "$name" '.packages[$n].version' <<< "$world_json")"
    if [ "$best" != "$cur" ]; then
      world_json="$(jq --arg n "$name" --arg v "$best" '.packages[$n].version = $v' <<< "$world_json")"
      changed+=("$name@$best")
    fi
  done
  # validate the new plan
  local roots=() rn rv
  while IFS= read -r rn; do
    [ -n "$rn" ] || continue
    rv="$(jq -r --arg n "$rn" '.packages[$n].version // ""' <<< "$world_json")"
    roots+=("$rn@$rv")
  done < <(jq -r '.packages | to_entries[] | select(.value.explicit != false) | .key' <<< "$world_json")
  R_EXPLICIT=()
  _resolve_roots "${roots[@]}"
  world_write "$world_json"
  if [ ${#changed[@]} -gt 0 ]; then
    printf '%s\n' "${changed[@]}" | sed 's/^/upgraded /'
    say "plan updated. Run: bedrock plan   (then: bedrock apply)"
  else
    say "nothing to upgrade"
  fi
}

cmd_downgrade(){
  [ $# -ge 1 ] || die "usage: bedrock downgrade PKG@VER"
  local spec="$1"
  [[ "$spec" == *"@"* ]] || die "downgrade needs an exact pin: bedrock downgrade PKG@VER"
  _parse_spec "$spec"
  local world_json="$(world_read)"
  [ -n "$(jq -r --arg n "$_spec_name" '.packages[$n].version // ""' <<< "$world_json")" ] \
    || die "'$_spec_name' is not in the plan"
  world_json="$(jq --arg n "$_spec_name" --arg v "$_spec_ver" '.packages[$n].version = $v' <<< "$world_json")"
  local roots=() rn rv
  while IFS= read -r rn; do
    [ -n "$rn" ] || continue
    rv="$(jq -r --arg n "$rn" '.packages[$n].version // ""' <<< "$world_json")"
    roots+=("$rn@$rv")
  done < <(jq -r '.packages | to_entries[] | select(.value.explicit != false) | .key' <<< "$world_json")
  R_EXPLICIT=()
  _resolve_roots "${roots[@]}"
  world_write "$world_json"
  say "downgraded $_spec_name@$_spec_ver. Read bedrock plan carefully — downgrades can lose app data (see README)."
}

cmd_pin(){
  [ $# -ge 1 ] || die "usage: bedrock pin PKG[@VER]"
  local spec="$1" world_json="$(world_read)"
  _parse_spec "$spec"
  local cur; cur="$(jq -r --arg n "$_spec_name" '.packages[$n].version // ""' <<< "$world_json")"
  if [ -n "$_spec_ver" ]; then
    world_json="$(jq --arg n "$_spec_name" --arg v "$_spec_ver" '.packages[$n] = {version: $v, pinned: true, explicit: true}' <<< "$world_json")"
  elif [ -n "$cur" ]; then
    world_json="$(jq --arg n "$_spec_name" '.packages[$n].pinned = true' <<< "$world_json")"
  else
    die "'$_spec_name' is not in the plan; pin with an explicit version: bedrock pin PKG@VER"
  fi
  world_write "$world_json"
  say "pinned $_spec_name@${_spec_ver:-$cur}"
}

cmd_unpin(){
  [ $# -ge 1 ] || die "usage: bedrock unpin PKG"
  local world_json="$(world_read)"
  [ -n "$(jq -r --arg n "$1" '.packages[$n].version // ""' <<< "$world_json")" ] || die "'$1' is not in the plan"
  world_json="$(jq --arg n "$1" '.packages[$n].pinned = false' <<< "$world_json")"
  world_write "$world_json"
  say "unpinned $1"
}

# ================================================================== queries
cmd_search(){
  [ $# -ge 1 ] || die "usage: bedrock search QUERY"
  _require_index
  local q="$*"
  if [ "${JSON_OUT:-0}" = 1 ]; then
    jq -c --arg q "$q" '[.[] | select((.name | ascii_downcase | contains($q | ascii_downcase)) or (.description | ascii_downcase | contains($q | ascii_downcase)))]
      | map({name, description, repo, priority, versions: (.versions | keys)})' "$BEDROCK_TMP/index.json"
    return
  fi
  printf '%-22s %-9s %s\n' "PACKAGE" "REPO" "DESCRIPTION"
  jq -r --arg q "$q" '.[] | select((.name | ascii_downcase | contains($q | ascii_downcase)) or (.description | ascii_downcase | contains($q | ascii_downcase)))
    | [.name, .repo, .description] | @tsv' "$BEDROCK_TMP/index.json" \
    | awk -F'\t' '{printf "%-22s %-9s %s\n", $1, $2, $3}'
}

cmd_list(){
  local mode="installed"
  [ "${1:-}" = "--available" ] && mode="available"
  [ "${1:-}" = "--installed" ] && mode="installed"
  [ "${1:-}" = "--upgradable" ] && mode="upgradable"
  case "$mode" in
    installed)
      if [ "${JSON_OUT:-0}" = 1 ]; then jq -c '.packages' "$BEDROCK_WORLD"; return; fi
      local n
      while IFS= read -r n; do
        [ -n "$n" ] || continue
        printf '%s@%s%s%s\n' "$n" "$(jq -r --arg n "$n" '.packages[$n].version' "$BEDROCK_WORLD")" \
          "$(jq -r --arg n "$n" 'if .packages[$n].pinned then "  [pinned]" else "" end' "$BEDROCK_WORLD")" \
          "$(jq -r --arg n "$n" 'if .packages[$n].explicit == false then "  (dependency)" else "" end' "$BEDROCK_WORLD")"
      done < <(world_names)
      ;;
    available)
      _require_index
      if [ "${JSON_OUT:-0}" = 1 ]; then
        jq -c '[.[] | {name, repo, priority, versions: (.versions | keys)}]' "$BEDROCK_TMP/index.json"; return
      fi
      _require_index
      jq -r '.[] | [.name, .repo, (.versions | keys | join(", "))] | @tsv' "$BEDROCK_TMP/index.json" \
        | awk -F'\t' '{printf "%-22s %-9s %s\n", $1, $2, substr($3, 1, 60)}'
      ;;
    upgradable)
      _require_index
      local n cur meta best id cmin cmax fw
      fw="$(jq -r '.packages.android.version // ""' "$BEDROCK_WORLD")"
      while IFS= read -r n; do
        [ -n "$n" ] || continue
        cur="$(jq -r --arg n "$n" '.packages[$n].version' "$BEDROCK_WORLD")"
        meta="$(_pick_pkg_meta "$n")" || continue
        best=""
        while IFS= read -r id; do
          cmin="$(jq -r --arg v "$id" '.versions[$v].compat.framework_min // empty' <<< "$meta")"
          cmax="$(jq -r --arg v "$id" '.versions[$v].compat.framework_max // empty' <<< "$meta")"
          if [ -n "$fw" ] && [ -n "$cmin" ] && _ver_lt "$fw" "$cmin"; then continue; fi
          if [ -n "$fw" ] && [ -n "$cmax" ] && _ver_gt "$fw" "$cmax"; then continue; fi
          if [ -z "$best" ] || _ver_gt "$id" "$best"; then best="$id"; fi
        done < <(_pkg_version_ids "$meta")
        if [ -n "$best" ] && _ver_gt "$best" "$cur"; then
          printf '%s: %s -> %s%s\n' "$n" "$cur" "$best" \
            "$(jq -r --arg n "$n" 'if .packages[$n].pinned then "  (pinned — unpin first)" else "" end' "$BEDROCK_WORLD")"
        fi
      done < <(world_names)
      ;;
  esac
}

cmd_info(){
  [ $# -ge 1 ] || die "usage: bedrock info PKG[@VER]"
  _require_index
  local spec="$1" name want
  _parse_spec "$spec"; name="$_spec_name"; want="$_spec_ver"
  local meta; meta="$(_pick_pkg_meta "$name")" || die "unknown package '$name'"
  local verobj
  if [ -n "$want" ]; then
    verobj="$(jq -c --arg v "$want" '.versions[$v] // empty' <<< "$meta")"
    [ -n "$verobj" ] || die "package '$name' has no version '$want'"
  else
    verobj="$(_pick_version "$meta" "" "${R_FW:-}")" || verobj="$(jq -c '[.versions | to_entries | sort_by(.key | if (.key|test("^-?[0-9]+$")) then (.key|tonumber) else .key end)][-1].value' <<< "$meta")"
    want="$(jq -r .id <<< "$verobj")"
  fi
  if [ "${JSON_OUT:-0}" = 1 ]; then
    jq -c --argjson meta "$meta" --argjson v "$verobj" '{meta: $meta, version: $v}' <<< "{\"meta\": $meta, \"v\": $verobj}"
    return
  fi
  say "package:  $name"
  say "repo:     $(jq -r .repo <<< "$meta") (priority $(jq -r .priority <<< "$meta"))"
  say "description: $(jq -r .description <<< "$meta")"
  say "license:  $(jq -r '.license // "-"' <<< "$meta")"
  say "versions: $(jq -r '.versions | keys | sort_by(if test("^-?[0-9]+$") then tonumber else . end) | join(", ")' <<< "$meta")"
  say ""
  say "version $want:"
  say "  depends: $(jq -r '.depends | if length == 0 then "-" else join(", ") end' <<< "$verobj")"
  say "  compat:  $(jq -r '.compat // "-" | if type == "object" then "framework \(.framework_min)-\(.framework_max)" else . end' <<< "$verobj")"
  say "  conflicts: $(jq -r '.conflicts | if length == 0 then "-" else join(", ") end' <<< "$verobj")"
  say "  files:"
  jq -r '.grabs[]? | "    [\(.type // "file")]\(if .install_mode then " (\(.install_mode))" else "" end) \(.source | if type == "string" then . else (.kind + " inline") end): \(.from // "-")  ->  \(.to)' <<< "$verobj"
}

cmd_files(){
  [ $# -ge 1 ] || die "usage: bedrock files PKG[@VER]"
  _require_index
  local spec="$1"; _parse_spec "$spec"
  local meta; meta="$(_pick_pkg_meta "$_spec_name")" || die "unknown package '$_spec_name'"
  local verobj
  if [ -n "$_spec_ver" ]; then
    verobj="$(jq -c --arg v "$_spec_ver" '.versions[$v] // empty' <<< "$meta")"
    [ -n "$verobj" ] || die "package '$_spec_name' has no version '$_spec_ver'"
  else
    verobj="$(_pick_version "$meta" "" "${R_FW:-}")" || die "cannot pick a version for '$_spec_name'"
  fi
  # "from"/include make the difference visible: since packages carry one grab
  # per partition, the same container can appear several times with different
  # filters, and a plain list of "to" paths looks like duplicates.
  if [ "$(jq -r '.grabs | length' <<< "$verobj")" -eq 0 ]; then
    say "$_spec_name has no grabs of its own (it is a metapackage: what it pulls in is its content — try: bedrock depends $_spec_name)"
    return 0
  fi
  local widened=0
  if [ "$(jq -r '.grabs | length' <<< "$verobj")" -gt 1 ]; then widened=1; fi
  jq -r --argjson wide "$widened" '
    .grabs[]?
    | [ .to, (.type // "file"), (.install_mode // ""), (.args.package_id // ""),
        (if $wide == 1 then
           ((if .from != null then "from " + .from else "" end)
            + (if (.include // []) | length > 0 then " include " + ((.include) | join(",")) else "" end)
            + (if (.exclude // []) | length > 0 then " exclude " + ((.exclude) | join(",")) else "" end))
         else "" end) ]
    | @tsv' <<< "$verobj" \
    | awk -F'\t' '{printf "%-52s %-6s %-15s %-22s %s\n", $1, $2, $3, $4, $5}' \
    | sed 's/[[:space:]]*$//'
}

cmd_depends(){
  [ $# -ge 1 ] || die "usage: bedrock depends PKG[@VER]"
  R_EXPLICIT=()
  _resolve_roots "$@"
  local n
  for n in "${R_ORDER[@]}"; do
    printf '%s@%s  (repo: %s)\n' "$n" "${R_VER[$n]}" "$(jq -r .repo <<< "${R_META[$n]}")"
  done
}

cmd_rdepends(){
  [ $# -ge 1 ] || die "usage: bedrock rdepends PKG"
  _require_index
  jq -r --arg n "$1" '
    .[] | select([.versions[]?.depends[]? | select((. == $n) or (. | startswith($n + "@")))] | length > 0)
    | "\(.name) (repo: \(.repo))"' "$BEDROCK_TMP/index.json" | sort -u
}
# ==================================================================== plan
# Rows for /data apps that the in-image first-boot seeder installed. The
# seeder (/system/bin/bedrock-seed-apps.sh) records "pkg@ver" keys in
# /data/bedrock/db/seeded-apps, and the image carries the metadata needed to
# turn those keys back into tracking rows: /system/etc/bedrock/data-apps/
# manifest.tsv (pkg, ver, package_id, file, install_mode). This matters when
# the image was flashed without bedrock ever running `init` on the device
# (plain `fastboot flash`, or a device without bash/jq): no live-install or
# init wrote data-apps.json, so without this the app
# would be installed on /data but invisible to bedrock's tracking.
_seeded_data_apps_rows(){ # MANIFEST.TSV SEEDED-APPS -> JSON array
  local manifest="$1" seeded="$2" tab rowsf key pkg ver pid fname mode
  if [ ! -f "$manifest" ] || [ ! -f "$seeded" ]; then printf '[]'; return 0; fi
  tab="$(printf '\t')"
  rowsf="$BEDROCK_TMP/seeded-rows.$$.jsonl"; : > "$rowsf"
  while IFS="$tab" read -r pkg ver pid fname mode; do
    [ -n "$pkg" ] && [ -n "$pid" ] || continue
    mode="${mode%$'\r'}"; fname="${fname%$'\r'}"
    key="$pkg@$ver"
    grep -qxF "$key" "$seeded" 2>/dev/null || continue
    jq -cn --arg p "$pkg" --arg v "$ver" --arg f "/system/etc/bedrock/data-apps/$fname" \
       --arg m "${mode:-lazily_tracked}" --arg id "$pid" \
       '{package: $p, version: $v, file: $f, install_mode: $m, package_id: $id}' >> "$rowsf"
  done < "$manifest"
  if [ -s "$rowsf" ]; then jq -sc '.' "$rowsf"; else printf '[]'; fi
  rm -f "$rowsf"
  return 0
}

# lazily_tracked apps the user uninstalled on-device are dropped from tracking.
# The tracking db (/data/bedrock/db/data-apps.json) lives on the DEVICE, not on
# the PC that built the image: a PC reads it (and, when it is absent, the
# seeded-apps record) over adb; on-device bedrock reads its own files and
# asks PackageManager directly with `pm path`.
_plan_drop_uninstalled(){
  local db="" entry pid n wjson removed=0
  local statedir="${BEDROCK_IMAGE_STATE_DIR:-/system/etc/bedrock}"
  if [ "$_on_device" = 1 ]; then
    [ -f "$BEDROCK_HOME/db/data-apps.json" ] && db="$(cat "$BEDROCK_HOME/db/data-apps.json" 2>/dev/null)"
    if ! json_valid "$db" || [ "$(printf '%s' "$db" | jq 'length' 2>/dev/null || printf 0)" = 0 ]; then
      db="$(_seeded_data_apps_rows "$statedir/data-apps/manifest.tsv" "$BEDROCK_HOME/db/seeded-apps")"
    fi
  else
    command -v adb >/dev/null 2>&1 || return 0
    adb get-state >/dev/null 2>&1 || return 0
    db="$(adb root >/dev/null 2>&1; adb shell cat /data/bedrock/db/data-apps.json 2>/dev/null | tr -d '\r')"
    if ! json_valid "$db" || [ "$(printf '%s' "$db" | jq 'length' 2>/dev/null || printf 0)" = 0 ]; then
      # No init-written db (e.g. the image was flashed by hand): fall back
      # to what the in-image seeder recorded on the device.
      local mf="$BEDROCK_TMP/seeded-manifest.$$.tsv" sf="$BEDROCK_TMP/seeded-apps.$$.txt"
      adb shell cat /data/bedrock/db/seeded-apps 2>/dev/null | tr -d '\r' > "$sf" || true
      adb shell cat /system/etc/bedrock/data-apps/manifest.tsv 2>/dev/null | tr -d '\r' > "$mf" || true
      db="$(_seeded_data_apps_rows "$mf" "$sf")"
      rm -f "$mf" "$sf"
    fi
  fi
  json_valid "$db" || return 0
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    [ "$(printf '%s' "$entry" | jq -r '.install_mode')" = "lazily_tracked" ] || continue
    pid="$(printf '%s' "$entry" | jq -r '.package_id // ""')"
    n="$(printf '%s' "$entry" | jq -r '.package // ""')"
    [ -n "$pid" ] && [ -n "$n" ] || continue
    [ -n "$(world_get "$n")" ] || continue
    local pmpath=""
    if [ "$_on_device" = 1 ]; then
      pmpath="$(pm path "$pid" 2>/dev/null | tr -d '\r')"
    else
      pmpath="$(adb shell pm path "$pid" 2>/dev/null | tr -d '\r')"
    fi
    if [ -z "$pmpath" ]; then
      wjson="$(world_read)"
      world_write "$(jq --arg n "$n" 'del(.packages[$n])' <<< "$wjson")"
      removed=$((removed + 1))
      note "dropped '$n' from tracking: uninstalled on-device (lazily_tracked)"
    fi
  done < <(printf '%s' "$db" | jq -c '.[]?')
  return 0
}

cmd_plan(){
  local roots=() name ver
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    ver="$(jq -r --arg n "$name" '.packages[$n].version // ""' "$BEDROCK_WORLD")"
    roots+=("$name@$ver")
  done < <(world_explicit_names)
  [ ${#roots[@]} -gt 0 ] || die "plan is empty. Install something: bedrock install android@18 aosp-ui@18"
  R_EXPLICIT=()
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    R_EXPLICIT+=("$name")
  done < <(world_explicit_names)
  _resolve_roots "${roots[@]}"
  _plan_to_json
  _plan_drop_uninstalled || true

  if [ "${JSON_OUT:-0}" = 1 ]; then cat "$BEDROCK_TMP/plan.json"; return; fi
  local n
  say "PLAN (android ${R_FW:-none}) — what 'bedrock build' would produce:"
  while IFS= read -r n; do
    [ -n "$n" ] || continue
    say "  $n@${R_VER[$n]}  (repo: $(jq -r .repo <<< "${R_META[$n]}"))"
  done < <(printf '%s\n' "${R_ORDER[@]}")
  local note
  while IFS= read -r note; do
    [ -n "$note" ] || continue
    say "  note: $note"
  done < <(jq -r '.notes[]' "$BEDROCK_TMP/plan.json")
  while IFS= read -r note; do
    [ -n "$note" ] || continue
    say "  WARNING: $note"
  done < <(jq -r '.warnings[]' "$BEDROCK_TMP/plan.json")
  local na=0
  na="$(jq '[.packages[].grabs[]? | select(.install_mode == "oneshot" or .install_mode == "lazily_tracked")] | length' "$BEDROCK_TMP/plan.json")"
  if [ "$na" -gt 0 ]; then say "  data apps: $na APK(s) will be bundled in /system and installed to /data on first boot (oneshot/lazily_tracked)"; fi
  say "next: bedrock build -o system.img"
  return 0
}

# ==================================================================== build
_host_system_root(){ # prints host root or ""
  if [ -n "${BEDROCK_HOST_SYSTEM_ROOT:-}" ]; then printf '%s' "$BEDROCK_HOST_SYSTEM_ROOT"; return; fi
  if [ "$_on_device" = 1 ]; then printf '/'; return; fi
  printf ''
}
_host_framework(){ # prints host android version or ""
  local root="$1"
  [ -n "$root" ] || return 0
  if [ "$root" = "/" ] && [ "$_on_device" = 1 ]; then
    getprop ro.build.version.release 2>/dev/null | tr -d '\r' || true
    return 0
  fi
  sed -n 's/^ro.build.version.release=//p' "$root/system/build.prop" 2>/dev/null | head -n1 | tr -d '\r' || true
}

# resolve a "running system" path against the host root (same candidates the
# gsi grabber uses for flattened vs separate system_ext/product)
_host_resolve(){ # ROOT FROM -> existing path or ""
  local root="$1" f="$2" cand
  local -a cands=()
  case "$f" in
    /system)              cands+=("${root%/}/system" "${root%/}") ;;
    /system/system_ext/*) cands+=("${root%/}/system/system_ext/${f#/system/system_ext/}" "${root%/}/system_ext/${f#/system/system_ext/}") ;;
    /system/product/*)    cands+=("${root%/}/system/product/${f#/system/product/}"     "${root%/}/product/${f#/system/product/}") ;;
    /system/vendor/*)     cands+=("${root%/}/system/vendor/${f#/system/vendor/}"       "${root%/}/vendor/${f#/system/vendor/}") ;;
    /system/*)            cands+=("${root%/}${f}") ;;
    /system_ext/*)        cands+=("${root%/}/system_ext/${f#/system_ext/}" "${root%/}/system/system_ext/${f#/system_ext/}") ;;
    /product/*)           cands+=("${root%/}/product/${f#/product/}" "${root%/}/system/product/${f#/product/}") ;;
    /vendor/*)            cands+=("${root%/}/vendor/${f#/vendor/}" "${root%/}/system/vendor/${f#/vendor/}") ;;
    /)                    cands+=("${root%/}") ;;
    *) return 0 ;;
  esac
  for cand in "${cands[@]}"; do
    [ -e "$cand" ] && { printf '%s' "$cand"; return 0; }
  done
  printf ''
}

# copy from host preserving xattrs/ownership metadata, applying include/exclude
_copy_from_host(){ # SRCPATH OUTPATH MODE INCLUDE EXCLUDE
  local src="$1" outp="$2" mode="$3" inc="$4" exc="$5"
  mkdir -p "$(dirname "$outp")"
  if [ "$mode" = "tree" ] && [ -d "$src" ]; then
    ( cd "$(dirname "$src")" && tar --xattrs --xattrs-include='*' -cf - -- "$(basename "$src")" ) \
      | ( cd "$(dirname "$outp")" && tar --xattrs --xattrs-include='*' -xf - )
    _prune_tree "$outp" "$inc" "$exc"
  else
    ( cd "$(dirname "$src")" && tar --xattrs --xattrs-include='*' -cf - -- "$(basename "$src")" ) \
      | ( cd "$(dirname "$outp")" && tar --xattrs --xattrs-include='*' -xf - )
  fi
}

# Merge one package's staging root into the image tree, refusing to let two
# packages write the same path to different content. Without this, every grab
# overwrites and the winner is whichever package the resolver happened to visit
# last (alphabetical for the top-level plan entries) — a wrong image with a
# green build. Identical bytes are fine (a shared file), and a package can
# declare `overrides = ["name"]` to say "yes, I mean to replace theirs".
_merge_pkg_tree(){ # PKGROOT TREE PKGNAME OVERRIDES(';'-separated)
  local root="$1" tree="$2" pkg="$3" ovr="${4:-}"
  [ -d "$root" ] || return 0
  # /data payloads are moved out before this point; never part of the image
  rm -rf "$root/bedrock-data-apps"
  mkdir -p "$tree"
  local commf="$BEDROCK_TMP/merge.$$.txt" ownf="$BEDROCK_TMP/own.$$.txt"
  local skipf="$BEDROCK_TMP/skip.$$.txt"; : > "$skipf"
  # LC_ALL=C on comm itself, not just on the sorts producing its inputs:
  # comm collates in the ambient locale, so under e.g. en_US.UTF-8 a
  # C-sorted list reads as "file 1 is not in sorted order" to comm — and
  # worse than the warning, its intersection comes out wrong, letting real
  # path collisions between packages slip through the check below.
  LC_ALL=C comm -12 \
    <(cd "$root" && find . -mindepth 1 | sed 's|^\./||' | LC_ALL=C sort) \
    <(cd "$tree" && find . -mindepth 1 | sed 's|^\./||' | LC_ALL=C sort) > "$commf" || true
  local rel tgt owner
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    tgt="$tree/$rel"
    if [ -d "$root/$rel" ] && [ -d "$tgt" ]; then continue; fi
    if [ -d "$root/$rel" ] || [ -d "$tgt" ]; then
      local mine other
      if [ -d "$root/$rel" ]; then mine=directory; else mine=file; fi
      if [ -d "$tgt" ]; then other=directory; else other=file; fi
      rm -f "$commf" "$skipf"
      die2 "'$pkg' wants '/$rel' to be a $mine, but ${PKG_OWNER[$rel]:-an earlier package} already made it a $other"
    fi
    owner="${PKG_OWNER[$rel]:-}"
    [ "$owner" = "$pkg" ] && continue     # two grabs of the same package
    if cmp -s "$root/$rel" "$tgt" 2>/dev/null; then continue; fi
    # overrides declares intent, not order: "acme overrides aosp" must mean
    # acme's file wins whether acme is merged before or after aosp.
    case ";${ovr};" in
      *";${owner};"*)
        note "'$pkg' overrides ${owner}: /$rel"
        continue ;;
    esac
    case ";${PKG_OVERRIDES[$owner]:-};" in
      *";${pkg};"*)
        printf '%s\n' "$rel" >> "$skipf"
        note "${owner} overrides '$pkg': keeping ${owner}'s /$rel"
        continue ;;
    esac
    rm -f "$commf" "$skipf"
    die2 "'$pkg' and ${owner:-an earlier package} both write /$rel with different content; whichever package the resolver visits last would silently win. Declare overrides on '$pkg' (or on '$owner') to say which one is meant."
  done < "$commf"
  rm -f "$commf"
  # paths an earlier package owns by declaration never get overwritten
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    rm -rf "${root:?}/$rel"
  done < "$skipf"
  rm -f "$skipf"
  cp -a "$root/." "$tree/"
  ( cd "$root" && find . -mindepth 1 | sed 's|^\./||' ) > "$ownf"
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    # FIRST contributor owns the path. A later filtered re-grab of a subtree
    # (aosp-keyboard re-grabbing /system/lib for libjni_latinime, android-runtime
    # re-grabbing /system/bin for app_process) recreates the parent directories in
    # its own staging root; letting it overwrite ownership of the dir itself means
    # _declared_fs_config and _declared_contexts drop the first grabber's declared
    # rows for that path (owner no longer matches), and the build falls back to
    # staging-tree stat — dir modes drift to the build umask (0775 under 0002)
    # and labels fall to the system_file default instead of the source's own
    # (system_lib_file on a real GSI's lib dirs). The first grab of a subtree is
    # the full one; keep its metadata authoritative.
    : "${PKG_OWNER[$rel]:=$pkg}"
  done < "$ownf"
  rm -f "$ownf"
  PKG_OVERRIDES["$pkg"]="$ovr"
}

_glob_match_list(){ # PATH PATTERNS(newline) -> 0 on match
  local p="$1" list="$2" pat
  [ -z "$list" ] && return 1
  while IFS= read -r pat; do
    [ -z "$pat" ] && continue
    # shellcheck disable=SC2254
    case "$p" in $pat) return 0 ;; esac
  done <<< "$list"
  return 1
}
_ancestor_match(){ # PATH PATTERNS -> 0 when path or any ancestor matches
  local cur="$1" list="$2"
  while :; do
    _glob_match_list "$cur" "$list" && return 0
    case "$cur" in */*) cur="${cur%/*}" ;; *) return 1 ;; esac
  done
}
_prune_tree(){ # TREE INCLUDE EXCLUDE
  # Keep every path that matches an include glob (or sits below one) and every
  # directory on the way down to it. A parent-only directory that does not
  # match on its own must survive, otherwise removing it later takes the
  # matched subtree with it — "priv-app/GmsCore*" needs "priv-app" retained.
  local tree="$1" inc="$2" exc="$3" p cur
  [ -d "$tree" ] || return 0
  [ -n "$inc$exc" ] || return 0
  local -A keep=()
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    if [ -n "$exc" ] && _ancestor_match "$p" "$exc"; then continue; fi
    if [ -z "$inc" ] || _ancestor_match "$p" "$inc"; then
      cur="$p"
      while :; do
        keep["$cur"]=1
        case "$cur" in */*) cur="${cur%/*}" ;; *) break ;; esac
      done
    fi
  done < <( cd "$tree" && find . -mindepth 1 | sed 's|^\./||' )
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    [ -n "${keep[$p]:-}" ] || rm -rf "$tree/$p"
  done < <( cd "$tree" && find . -mindepth 1 | sed 's|^\./||' \
            | awk -F/ '{print NF, $0}' | sort -rn | cut -d' ' -f2- )
}

_locate_grabber(){ # NAME PKG_REPO_DIR -> path
  local name="$1" repodir="$2" d script_dir
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)" || script_dir=""
  case "$name" in
    https://*|http://*)
      [ "${BEDROCK_ALLOW_REMOTE_GRABBERS:-0}" = 1 ] \
        || die "refusing remote grabber '$name' (a repo grabber runs as you). Set BEDROCK_ALLOW_REMOTE_GRABBERS=1 if you trust it."
      need curl "fetching remote grabber"
      mkdir -p "$BEDROCK_CACHE/tools"
      local dest="$BEDROCK_CACHE/tools/$(printf '%s' "$name" | sha256sum | cut -c1-16).sh"
      curl -fsSL -o "$dest" "$name" || die "cannot fetch grabber: $name"
      printf '%s' "$dest"; return 0 ;;
  esac
  for d in "$repodir/grabbers" "${BEDROCK_GRABBERS_DIR:-}" "$script_dir/../grabbers" "/system/etc/bedrock/grabbers"; do
    [ -n "$d" ] || continue
    [ -f "$d/$name.sh" ] && { printf '%s' "$d/$name.sh"; return 0; }
  done
  die "grabber '$name' not found (repo grabbers/, BEDROCK_GRABBERS_DIR, or builtin)"
}

_source_sha_check(){ # SHA KIND [USER-SUPPLIED]
  local sha="$1" kind="$2" byuser="${3:-0}"
  [ -n "$sha" ] && return 0
  if [ "$byuser" = 1 ]; then
    # the user pointed at this artifact themselves (--gsi); there is no repo to
    # pin it in, so the hash is not a gate — it is a receipt, printed below
    warn "the source you gave is not hash-pinned; the downloaded sha256 is printed for you to pin with --gsi-sha256 next time"
    return 0
  fi
  if [ "$kind" = "github" ]; then
    warn "unpinned github source; pin its sha256 when you can (docs/sources.md)"
    return 0
  fi
  if [ "${BEDROCK_ALLOW_UNPINNED:-0}" != "1" ] && [ "${_ALLOW_UNPINNED:-0}" != "1" ]; then
    die "source is not hash-pinned (sha256 empty). Pin it in sources.toml (docs/sources.md), or allow with --allow-unpinned / BEDROCK_ALLOW_UNPINNED=1."
  fi
  warn "proceeding with UNPINNED source"
}

# ------------------------------------------------------------- native fetching
# APKs and direct single-file replacements from fetchable URLs are handled by
# bedrock itself: download (cache keyed by sha256), verify the hash, place the
# file. No grabber involved — grabbers exist only for sources that need
# pre-processing (a GSI zip, a git archive) or custom logic.
_bedrock_fetch(){ # KIND URL SHA OUTDIR DEST IS_APK
  local kind="$1" url="$2" sha="$3" outdir="$4" dest="$5" apkp="${6:-0}"
  _source_sha_check "$sha" "$kind"
  local cache_key="$sha"
  [ -n "$cache_key" ] || cache_key="unpinned-$(printf '%s' "$url" | sha256sum | awk '{print $1}' | cut -c1-16)"
  local cache_dir="$BEDROCK_CACHE/files/$cache_key"
  local cached="$cache_dir/file"
  mkdir -p "$cache_dir" "$outdir" "$BEDROCK_CACHE/parts"
  if [ -f "$cached" ]; then
    info "cached download reused: $cache_dir"
  else
    local tmp="$BEDROCK_CACHE/parts/dl.$$.bin" got
    say "  downloading ($kind): $url"
    curl -fL --retry 3 --retry-delay 3 -o "$tmp" "$url" || { rm -f "$tmp"; die "download failed: $url"; }
    got="$(sha256sum "$tmp" | awk '{print $1}')"
    if [ -n "$sha" ] && [ "$got" != "$sha" ]; then
      rm -f "$tmp"; die "sha256 mismatch for $url: expected $sha, got $got"
    fi
    if [ "$apkp" = 1 ] && [ "$(head -c2 "$tmp" | od -An -c | tr -d ' \n')" != "PK" ]; then
      rm -f "$tmp"; die "downloaded file is not an APK (zip): $url"
    fi
    printf '%s\n' "$got" > "$cache_dir/download.sha256"
    mv -f "$tmp" "$cached"
  fi
  mkdir -p "$(dirname "$outdir$dest")"
  cp -f "$cached" "$outdir$dest"
  chmod 0644 "$outdir$dest"
}

# -------------------------------------------------------------- live /data apps
# /data apps (oneshot / lazily_tracked) never need a new system.img. When a
# device is reachable they are installed straight onto /data — `pm install` on
# the device itself, `adb install` from a PC. An app-only plan therefore skips
# image composition entirely; a mixed plan live-installs first and composes
# the image afterwards. Rows left in the manifest failed and are retried by
# the image's first-boot seeder after the next image build + flash.
#
# "System unchanged" is decided by a content signature: every build seeds
# /system/etc/bedrock/sys-signature (a hash over the plan's system-side
# packages). When the plan's signature equals the running image's, the system
# side is identical — apps update live and no image is composed.
_plan_sys_signature(){ # PLAN.JSON -> sha256 over the system-side packages
  # The plan is the whole input: if the user selected the `bedrock` package
  # it is a system-side package here and its version is in the signature;
  # if they did not, no bedrock binary is in the image (only the seeded
  # configuration snapshot is), so there is nothing extra to sign for.
  jq -r '[.packages[]
    | select((.grabs | length) > 0)
    | select([.grabs[] | ((.install_mode // "") | select(. != "oneshot" and . != "lazily_tracked"))] | length > 0)
    | .name + "@" + .version] | sort | join(" ")' "$1" \
    | sha256sum | awk '{print $1}'
}

_image_sys_signature(){ # -> the running image's system signature, or ""
  # Best effort only: "unknown" (empty) simply means "compose the image", so
  # this must never fail. No adb, no device, a device running a non-bedrock
  # image (no sys-signature file to cat), or an adb error are all ordinary.
  # The adb pipeline in particular must not propagate its exit status: under
  # pipefail + set -e an unguarded failure here silently killed cmd_build
  # right after the grab phase (prepared tree, no image, no error), because
  # the caller's assignment takes the pipeline's status.
  local sigfile="/system/etc/bedrock/sys-signature"
  if [ "$_on_device" = 1 ]; then
    [ -f "$sigfile" ] || return 0
    cat "$sigfile" 2>/dev/null || true
  else
    command -v adb >/dev/null 2>&1 || return 0
    adb shell cat "$sigfile" 2>/dev/null | tr -d '\r' || true
  fi
  return 0
}

_live_install_apps(){ # MANIFEST.JSONL -> prints the installed rows as a JSON array
  local manifest="$1" row apkpath pkgmode pkgid pkgname pkgver live_ok
  local -a kept=() installed_rows=()
  local installed=0 failed=0
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    pkgname="$(printf '%s' "$row" | jq -r '.package // ""')"
    pkgver="$(printf '%s' "$row" | jq -r '.version // ""')"
    pkgmode="$(printf '%s' "$row" | jq -r '.install_mode // ""')"
    pkgid="$(printf '%s' "$row" | jq -r '.package_id // ""')"
    apkpath="$(printf '%s' "$row" | jq -r '.file // ""')"
    if [ ! -f "$apkpath" ]; then
      kept+=("$row"); warn "live install: APK missing for $pkgid ($apkpath); left in the manifest"
      continue
    fi
    if [ "$_on_device" = 1 ]; then
      pm install -r "$apkpath" >/dev/null 2>&1 && live_ok=1 || live_ok=0
    else
      adb install -r "$apkpath" >/dev/null 2>&1 && live_ok=1 || live_ok=0
    fi
    if [ "$live_ok" = 1 ]; then
      installed=$((installed + 1)); installed_rows+=("$row")
      say "  live-installed onto /data: $pkgid ($pkgname@$pkgver, $pkgmode)"
    else
      failed=$((failed + 1)); kept+=("$row")
      warn "live install failed for $pkgid — left in the manifest (an image build + flash will retry it)"
    fi
  done < <(jq -c '.' "$manifest" 2>/dev/null)
  if [ "${#kept[@]}" -gt 0 ]; then printf '%s\n' "${kept[@]}" > "$manifest"; else : > "$manifest"; fi
  [ "$failed" -gt 0 ] && warn "$failed live install(s) failed"
  local out="[]"
  [ "${#installed_rows[@]}" -gt 0 ] && out="$(printf '%s\n' "${installed_rows[@]}" | jq -s '.')"
  printf '%s' "$out"
  return 0
}

# merge installed rows into the on-device tracking db (best effort)
_db_record_live_apps(){ # ROWS-JSON
  [ "$1" != "[]" ] || return 0
  local db="/data/bedrock/db/data-apps.json"
  if [ "$_on_device" = 1 ]; then
    mkdir -p "$(dirname "$db")" 2>/dev/null || true
    local merged="$1"
    if [ -f "$db" ]; then
      merged="$(jq -c --argjson new "$1" '. + $new | unique_by(.package_id)' "$db" 2>/dev/null || printf '%s' "$1")"
    fi
    printf '%s\n' "$merged" > "$db" && return 0
    warn "could not update $db"
  else
    command -v adb >/dev/null 2>&1 || return 0
    local localdb="$BEDROCK_TMP/data-apps.json"
    adb shell cat /data/bedrock/db/data-apps.json 2>/dev/null | tr -d '\r' > "$localdb" || printf '[]\n' > "$localdb"
    json_valid "$(cat "$localdb")" || printf '[]\n' > "$localdb"
    jq -c --argjson new "$1" '. + $new | unique_by(.package_id)' "$localdb" > "$localdb.new" 2>/dev/null \
      && mv -f "$localdb.new" "$localdb" \
      || printf '%s\n' "$1" > "$localdb"
    if adb push "$localdb" /data/bedrock/db/data-apps.json >/dev/null 2>&1; then
      rm -f "$localdb"; return 0
    fi
    rm -f "$localdb"
    warn "could not update /data/bedrock/db/data-apps.json (needs adb root)"
  fi
  return 0
}

# "512M" / "2G" / bytes -> bytes. KiB-style units (1000 vs 1024): bedrock
# targets filesystem images where every tool counts 1024, so K/M/G are
# KiB/MiB/GiB here, matching du, mke2fs and fastboot's own arithmetic.
_parse_size(){ # STRING -> bytes on stdout; nonzero rc on garbage
  local s="${1^^}" n unit
  case "$s" in
    *KIB) n="${s%KIB}"; unit=1024 ;;
    *MIB) n="${s%MIB}"; unit=$((1024 * 1024)) ;;
    *GIB) n="${s%GIB}"; unit=$((1024 * 1024 * 1024)) ;;
    *K)   n="${s%K}";   unit=1024 ;;
    *M)   n="${s%M}";   unit=$((1024 * 1024)) ;;
    *G)   n="${s%G}";   unit=$((1024 * 1024 * 1024)) ;;
    *)    n="$s";       unit=1 ;;
  esac
  [[ "$n" =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' $(( n * unit ))
}

cmd_build(){
  local outfile="" keep_cache=0 fmt="auto" sparse=0 mode
  local max_size_bytes="" no_odex=0 no_bundle=0 keep_flattened_apex=0 no_dedup=0 no_avb_footer=0
  local -a ident_over=()
  # --gsi: build from the GSI the user has in front of them instead of the URLs
  # the repos pin. A URL, or a path (a zip or a bare system.img); with no
  # --gsi-sha256 the download is accepted and its hash printed back.
  local gsi_url="" gsi_sha="" gsi_backend=""
  while [ $# -gt 0 ]; do
    case "$1" in
      -o) outfile="${2:?}"; shift 2 ;;
      --cache) keep_cache=1; shift ;;
      --format) fmt="${2:?}"; shift 2 ;;
      --sparse) sparse=1; shift ;;
      --no-odex) no_odex=1; shift ;;
      --no-bundle) no_bundle=1; shift ;;
      --keep-flattened-apex) keep_flattened_apex=1; shift ;;
      --no-dedup) no_dedup=1; shift ;;
      --no-avb-footer) no_avb_footer=1; shift ;;
      --max-size) max_size_bytes="$(_parse_size "${2:?--max-size needs a size (bytes, or N K/M/G)}")" \
        || die "--max-size: not a size (bytes, or N K/M/G — got '${2:-}')" \
        ; shift 2 ;;
      --allow-unpinned) _ALLOW_UNPINNED=1; shift ;;
      --no-live-apks) BEDROCK_NO_LIVE_APKS=1; shift ;;
      --identity) ident_over+=("${2:?--identity needs key=value}"); shift 2 ;;
      --gsi) gsi_url="${2:?--gsi needs a URL or a path to a GSI zip/image}"; shift 2 ;;
      --gsi-sha256) gsi_sha="${2:?--gsi-sha256 needs a sha256}"; shift 2 ;;
      --gsi-backend) gsi_backend="${2:?--gsi-backend needs extract or mount}"; shift 2 ;;
      *) die "unknown build option: $1" ;;
    esac
  done
  case "${gsi_backend:-}" in
    "") ;;
    extract|mount) export BEDROCK_GSI_BACKEND="$gsi_backend" ;;
    *) die "--gsi-backend expects extract or mount (got '$gsi_backend')" ;;
  esac
  if [ -n "$gsi_url" ] && [ -n "$gsi_sha" ]; then
    case "$gsi_sha" in
      *[!0-9a-fA-F]*) die "--gsi-sha256 must be a hex sha256 (got '$gsi_sha')" ;;
    esac
    [ "${#gsi_sha}" = 64 ] || die "--gsi-sha256 must be 64 hex characters (got ${#gsi_sha})"
  fi
  if [ -n "$gsi_url" ]; then
    case "$gsi_url" in
      file://*)
        # names a local file; say so now if it is not there, instead of
        # letting the grabber treat a missing file:// as a remote source
        # and curl it.
        local fp; fp="${gsi_url#file://localhost}"; fp="${fp#file://}"
        case "$fp" in *%*) ;; *) [ -f "$fp" ] || die "--gsi: no such file: $gsi_url" ;; esac
        ;;
      *://*) ;;
      *)
        # a path is what a local GSI looks like (absolute, ./relative,
        # bare relative, ~-prefixed); keep it absolute for the grabber
        local p; p="${gsi_url/#\~/$HOME}"
        [ -f "$p" ] || die "--gsi: no such file: $gsi_url"
        gsi_url="file://$(cd "$(dirname "$p")" && printf '%s/%s' "$PWD" "$(basename "$p")")"
        ;;
    esac
  fi

  # resolve the plan
  local roots=() name ver
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    ver="$(jq -r --arg n "$name" '.packages[$n].version // ""' "$BEDROCK_WORLD")"
    roots+=("$name@$ver")
  done < <(world_explicit_names)
  [ ${#roots[@]} -gt 0 ] || die "plan is empty; nothing to build"
  R_EXPLICIT=()
  while IFS= read -r name; do [ -n "$name" ] || continue; R_EXPLICIT+=("$name"); done < <(world_explicit_names)
  _resolve_roots "${roots[@]}"
  _plan_to_json

  local TS S TREE DIV DATAAPPS SYS_PRODUCED=0 LIVE_ONLY=0 live_rows='[]' INSTALLED_WORLD
  # partition layout of the composed image, decided by what the source carries:
  # a root-layer grab on a device-root GSI reports "device-root" (see gsi.sh
  # section 5b) and the build mirrors it; anything else composes content-at-root.
  local _IMG_LAYOUT="system-as-root"
  TS="$(date +%Y%m%d-%H%M%S)"
  S="$BEDROCK_STAGING/build-$TS"
  TREE="$S/tree"; DIV="$S/diverted"; DATAAPPS="$S/data-apps"
  INSTALLED_WORLD="$S/installed-world.json"
  mkdir -p "$TREE" "$DIV" "$DATAAPPS"
  # The installed world is built up gradually below, one entry per package
  # as it is actually copied into the staging tree (see the grab loop).
  printf '{"schema":1,"packages":{}}\n' > "$INSTALLED_WORLD"
  # A grabber is the only thing that sees the source's own metadata, so it may
  # declare ownership/mode/caps for what it produced (see _grab_meta_note).
  local GRABMETA="$BEDROCK_TMP/grabmeta"
  rm -rf "$GRABMETA"; mkdir -p "$GRABMETA"; : > "$GRABMETA/declared.tsv"
  say "build $TS: assembling $(jq '.packages | length' "$BEDROCK_TMP/plan.json") package(s) into $S"

  # cache lifecycle: remember which cache keys exist before this build
  local keys_before
  keys_before="$(ls "$BEDROCK_CACHE/files" 2>/dev/null | sort | tr '\n' ' ')"

  # host system reuse: on-device (or BEDROCK_HOST_SYSTEM_ROOT) a same-version
  # host system can satisfy GSI grabs without any download
  local HOST_ROOT HOST_FW
  HOST_ROOT="$(_host_system_root)"
  HOST_FW="$(_host_framework "$HOST_ROOT")"

  # live /data app installs need a device: on-device itself, or adb from a PC
  local _device_reachable=0
  if [ "$_on_device" = 1 ] || { command -v adb >/dev/null 2>&1 && adb get-state >/dev/null 2>&1; }; then
    _device_reachable=1
  fi

  # ---- grab phase
  local npkg n grab pkgname pkgver pkgrepo grabsrc srckind srcurl srcsha grabber_name gpath
  npkg="$(jq '.packages | length' "$BEDROCK_TMP/plan.json")"
  # image path -> package that wrote it, for write-collision detection. Each
  # package grabs into its own staging dir and is merged into $TREE afterwards,
  # so a second package writing the same path is visible instead of silently
  # overwriting (see _merge_pkg_tree).
  local -A PKG_OWNER=() PKG_OVERRIDES=()
  local gsi_noted=0
  local i=0
  while [ "$i" -lt "$npkg" ]; do
    pkgname="$(jq -r ".packages[$i].name" "$BEDROCK_TMP/plan.json")"
    pkgver="$(jq -r ".packages[$i].version" "$BEDROCK_TMP/plan.json")"
    pkgrepo="$(jq -r ".packages[$i].repo" "$BEDROCK_TMP/plan.json")"
    local PKGROOT="$S/pkg/$pkgname@$pkgver"
    local pkg_overrides
    pkg_overrides="$(jq -r ".packages[$i].overrides // [] | join(\";\")" "$BEDROCK_TMP/plan.json")"
    rm -rf "$PKGROOT"; mkdir -p "$PKGROOT"
    local ngrab=0
    ngrab="$(jq -r ".packages[$i].grabs | length" "$BEDROCK_TMP/plan.json")"
    local pkg_produced=0
    local j=0
    while [ "$j" -lt "$ngrab" ]; do
      n="$BEDROCK_TMP/grab.json"
      jq -c ".packages[$i].grabs[$j]" "$BEDROCK_TMP/plan.json" > "$n"
      grabsrc="$(jq -c .source "$n")"
      # resolve named sources against the package's repo sources.json
      if jq -e 'type == "string"' <<< "$grabsrc" >/dev/null; then
        local sname; sname="$(jq -r . <<< "$grabsrc")"
        [ -f "$BEDROCK_REPOS_DIR/$pkgrepo/sources.json" ] || die "package $pkgname references source '$sname' but repo '$pkgrepo' has no sources.json (run bedrock repo sync)"
        grabsrc="$(jq -c --arg s "$sname" '.[$s] // empty' "$BEDROCK_REPOS_DIR/$pkgrepo/sources.json")"
        [ -n "$grabsrc" ] || die "source '$sname' (package $pkgname) is not defined in repo '$pkgrepo' sources.toml"
      fi
      # kind may be omitted when the grabber names it (sources.toml entries
      # that only say grabber = "gsi"); without the fallback srckind is the
      # string "null" and the --gsi override below never fires.
      srckind="$(jq -r '.kind // .grabber // ""' <<< "$grabsrc")"
      srcurl="$(jq -r '.url // ""' <<< "$grabsrc")"
      srcsha="$(jq -r '.sha256 // ""' <<< "$grabsrc")"
      local user_gsi=0
      if [ -n "$gsi_url" ] && [ "$srckind" = "gsi" ]; then
        srcurl="$gsi_url"; user_gsi=1
        if [ -n "$gsi_sha" ]; then srcsha="$gsi_sha"
        else srcsha=""; fi
        if [ "$gsi_noted" = 0 ]; then
          note "building from the GSI you named, not the repos': $srcurl"
          gsi_noted=1
        fi
      fi
      [ -n "$srcurl" ] || die "source $(jq -r '.source' <<< "$(jq -c . "$n")") for $pkgname has no URL pinned (Google retired old GSIs; pin a mirror — docs/sources.md)"
      _source_sha_check "$srcsha" "$srckind" "$user_gsi"

      local gtype gmode ginstall gfrom gto ginc gexc gopt gpid
      gtype="$(jq -r '.type // "file"' "$n")"
      gmode="$gtype"
      ginstall="$(jq -r '.install_mode // ""' "$n")"
      gfrom="$(jq -r '.from // ""' "$n")"
      gto="$(jq -r '.to' "$n")"
      ginc="$(jq -r '(.include // []) | join("\n")' "$n")"
      gexc="$(jq -r '(.exclude // []) | join("\n")' "$n")"
      gopt="$(jq -r '.args.optional // false' "$n")"
      gpid="$(jq -r '.args.package_id // ""' "$n")"

      # ---- diversion: oneshot / lazily_tracked land on /data, not in the image
      # Every grab lands in this package's own staging root; the merge into
      # $TREE happens once, with collision checks, after all its grabs.
      local OUTDIR="$PKGROOT" EFTO="$gto" diverted=0
      case "$ginstall" in
        oneshot|lazily_tracked)
          OUTDIR="$PKGROOT"; EFTO="/bedrock-data-apps/$pkgname@$pkgver/g$j-$(basename "$gto")"
          diverted=1 ;;
      esac

      # ---- host-system fast path
      # Not for root-layer grabs: the host's live root (mounted /apex, tmpfs
      # /dev, generated /linkerconfig) is not the image's root layer, and a
      # mode=root grab resolved against the host root would tar the whole
      # filesystem. The grabber reads the layer from the source image instead.
      local host_done=0 hostsrc=""
      if [ "$gmode" != "root" ] && [ "$srckind" = "gsi" ] && [ -z "$gsi_url" ] && [ -n "$HOST_ROOT" ] && [ -n "$HOST_FW" ] \
         && [ "$(printf '%s' "$pkgver" | cut -d. -f1)" = "$(printf '%s' "$HOST_FW" | cut -d. -f1)" ]; then
        hostsrc="$(_host_resolve "$HOST_ROOT" "$gfrom")"
        if [ -n "$hostsrc" ]; then
          info "host system satisfies $pkgname grab ($gfrom) — no GSI download"
          _copy_from_host "$hostsrc" "$OUTDIR$EFTO" "$gmode" "$ginc" "$gexc"
          host_done=1
        elif [ "$gopt" = "true" ]; then
          info "optional grab $gfrom absent on host system — skipping (no GSI download)"
          host_done=1
        fi
      fi

      if [ "$host_done" = 0 ]; then
        grabber_name="$(jq -r '.grabber // ""' "$n")"
        [ -n "$grabber_name" ] || grabber_name="$(jq -r ".grabber // \"$srckind\"" <<< "$grabsrc")"
        case "$grabber_name" in
          ""|apk|file|url|native)
            # No preprocessing needed: bedrock fetches the URL itself. A
            # grabber named apk/file is honoured as a legacy alias of this
            # native path, so older third-party repos keep working.
            say "  grab $pkgname@$pkgver [native/$gtype] $gfrom -> $gto"
            _bedrock_fetch "$srckind" "$srcurl" "$srcsha" "$OUTDIR" "$EFTO" \
              "$([ "$srckind" = apk ] && printf 1 || printf 0)"
            ;;
          *)
            gpath="$(_locate_grabber "$grabber_name" "$BEDROCK_REPOS_DIR/$pkgrepo")"
            local gargs
            gargs="$(jq -c '.args // {}' "$n")"
            say "  grab $pkgname@$pkgver [$grabber_name/$gtype] $gfrom -> $gto"
            SOURCE_KIND="$srckind" \
            SOURCE_URL="$srcurl" \
            SOURCE_SHA256="$srcsha" \
            SOURCE_REF="$(jq -r '.ref // ""' <<< "$grabsrc")" \
            GRAB_FROM="$gfrom" \
            GRAB_TO="$EFTO" \
            GRAB_MODE="$gmode" \
            GRAB_INCLUDE="$ginc" \
            GRAB_EXCLUDE="$gexc" \
            GRAB_ARGS="$gargs" \
            GRAB_META="$GRABMETA/$pkgname@$pkgver.g$j" \
            BEDROCK_ALLOW_UNPINNED="$([ "${_ALLOW_UNPINNED:-0}" = 1 ] || [ "$user_gsi" = 1 ] && printf 1 || printf '%s' "${BEDROCK_ALLOW_UNPINNED:-0}")" \
            ANDROID_VERSION="$pkgver" \
            OUT="$OUTDIR" \
            CACHE="$BEDROCK_CACHE" \
            bash "$gpath" || die "grabber failed for $pkgname@$pkgver ($gfrom)"
            ;;
        esac
      fi

      # A grabber may land output at a resolved name other than the declared
      # destination — the gsi grabber resolves an APEX module mount point
      # (/system/apex/com.android.art) to the packaged file the image actually
      # carries (com.android.art.apex, or .capex when compressed) — and
      # reports the landed path as a "# bedrock-output:" line in its meta
      # file. Adopt it: the produced-check, the ownership declaration and the
      # /data diversion below all name paths from $EFTO and must name the
      # file that exists. Grabbers that report nothing keep $EFTO as-is.
      if [ ! -e "$OUTDIR$EFTO" ] && [ ! -L "$OUTDIR$EFTO" ] && [ -f "$GRABMETA/$pkgname@$pkgver.g$j" ]; then
        local _adjout
        _adjout="$(sed -n 's/^# bedrock-output:[[:space:]]*//p' "$GRABMETA/$pkgname@$pkgver.g$j" | head -n 1)"
        case "$_adjout" in
          /*) case "$_adjout" in
                */../*|*/..) ;;
                *) [ -e "$OUTDIR$_adjout" ] && EFTO="$_adjout" ;;
              esac ;;
        esac
      fi
      # a root-layer grab reports the source's partition layout; the composed
      # image mirrors it (a device-root GSI must compose a device-root image)
      if [ -f "$GRABMETA/$pkgname@$pkgver.g$j" ]; then
        case "$(sed -n 's/^# bedrock-image-layout:[[:space:]]*//p' "$GRABMETA/$pkgname@$pkgver.g$j" | head -n 1)" in
          device-root) _IMG_LAYOUT="device-root" ;;
        esac
      fi

      # output must exist unless optional and nothing matched
      # (the same path check covers diverted grabs: they are written under
      # $DIV first and moved to data-apps/ afterwards)
      # -L beside -e: the produced object may be a symlink that dangles in the
      # image itself (see the grabber's matching fix)
      if [ -e "$OUTDIR$EFTO" ] || [ -L "$OUTDIR$EFTO" ]; then
        pkg_produced=1
        [ "$diverted" = 1 ] || SYS_PRODUCED=1
        if [ "$diverted" = 0 ] && [ -f "$GRABMETA/$pkgname@$pkgver.g$j" ]; then
          _grab_meta_note "$pkgname" "$EFTO" "$GRABMETA/$pkgname@$pkgver.g$j" \
            >> "$GRABMETA/declared.tsv"
        fi
      elif [ "$gopt" != "true" ]; then
        die "grab produced no output: $gfrom -> $gto"
      fi

      if [ "$diverted" = 1 ]; then
        local srcmv
        srcmv="$OUTDIR$EFTO"
        mkdir -p "$DATAAPPS/$pkgname"
        mv -f "$srcmv" "$DATAAPPS/$pkgname/" 2>/dev/null || true
        local apkfile
        apkfile="$(find "$DATAAPPS/$pkgname/$(basename "$EFTO")" -name '*.apk' | head -n1)"
        [ -n "$apkfile" ] || apkfile="$DATAAPPS/$pkgname/$(basename "$EFTO")"
        if [ "$gopt" != "true" ] || [ -e "$DATAAPPS/$pkgname/$(basename "$EFTO")" ]; then
          jq -cn --arg p "$pkgname" --arg v "$pkgver" --arg f "$apkfile" \
             --arg m "$ginstall" --arg id "$gpid" \
             '{package: $p, version: $v, file: $f, install_mode: $m, package_id: $id}' \
             >> "$DATAAPPS/manifest.jsonl"
        fi
      fi
      j=$((j + 1))
    done
    # A package whose grabs are all optional (the per-partition union packages)
    # can legitimately match nothing — but a whole package contributing nothing
    # to the image is a bug worth surfacing, not a silent no-op.
    if [ "$ngrab" -gt 0 ] && [ "$pkg_produced" = 0 ]; then
      warn "package $pkgname@$pkgver contributed no files (no grab matched anything in its sources)"
    fi
    _merge_pkg_tree "$PKGROOT" "$TREE" "$pkgname" "$pkg_overrides"
    rm -rf "$PKGROOT"
    # Record installed reality, gradually, as each package is copied in.
    # The builder's world holds only explicit roots (intent); the world
    # seeded into the image must reflect what this image actually contains:
    # every resolved package -- dependencies included -- that produced
    # output, or a metapackage (no grabs of its own; its content is its
    # deps). A package whose grabs are all optional and matched nothing
    # produced no files and is deliberately NOT recorded: the image does
    # not contain it, so its world must not claim it. Diverted /data
    # packages count (they are bundled in the image for the seeder, and
    # live-installed ones are recorded in the tracking db).
    if [ "$ngrab" = 0 ] || [ "$pkg_produced" = 1 ]; then
      local _iw_explicit=false _iw_pinned=false
      if [ -n "$(world_get "$pkgname")" ]; then
        _iw_explicit=true
        _iw_pinned="$(jq -r --arg n "$pkgname" '.packages[$n].pinned // false' "$BEDROCK_WORLD")"
      fi
      jq --arg n "$pkgname" --arg v "$pkgver" --argjson e "$_iw_explicit" --argjson p "$_iw_pinned" \
         '.packages[$n] = {version: $v, pinned: $p, explicit: $e}' "$INSTALLED_WORLD" > "$INSTALLED_WORLD.tmp" \
        && mv -f "$INSTALLED_WORLD.tmp" "$INSTALLED_WORLD"
    fi
    i=$((i + 1))
  done

  # GMS provider enforcement note is produced by plan; build simply reports
  if [ -z "${R_VER[google]:-}" ] && [ -z "${R_VER[microg]:-}" ]; then
    note "no GMS provider selected (google/microg) — building without it, as chosen"
  fi

  # ---- live APK updates (apps never need a new system.img)
  # When a device is reachable, /data apps are installed straight onto the
  # device. An app-only plan skips image composition entirely, and a plan whose
  # system side matches the running image (signature equality) likewise needs
  # no image. A real system change live-installs the apps FIRST, then composes
  # the image (--no-live-apks forces the image-only path; without a device
  # everything behaves as before).
  local plan_sys_sig img_sig
  plan_sys_sig="$(_plan_sys_signature "$BEDROCK_TMP/plan.json")"
  img_sig="$(_image_sys_signature)"
  if [ "${BEDROCK_NO_LIVE_APKS:-0}" != "1" ] && [ "$_device_reachable" = 1 ]; then
    if [ -s "$DATAAPPS/manifest.jsonl" ]; then
      if [ "$SYS_PRODUCED" = 0 ]; then
        say "app-only plan: installing APK(s) live onto /data — no system.img needed"
        live_rows="$(_live_install_apps "$DATAAPPS/manifest.jsonl")"
        _db_record_live_apps "$live_rows"
        LIVE_ONLY=1
      elif [ -n "$img_sig" ] && [ "$img_sig" = "$plan_sys_sig" ]; then
        say "system unchanged (plan matches the running image): installing APK(s) live, no system.img needed"
        live_rows="$(_live_install_apps "$DATAAPPS/manifest.jsonl")"
        _db_record_live_apps "$live_rows"
        LIVE_ONLY=1
      else
        say "mixed plan: live-installing APK(s) onto /data first, then composing the image"
        live_rows="$(_live_install_apps "$DATAAPPS/manifest.jsonl")"
        _db_record_live_apps "$live_rows"
      fi
    elif [ -n "$img_sig" ] && [ "$img_sig" = "$plan_sys_sig" ]; then
      say "plan matches the running image — nothing to update (no /data apps, no system changes)"
      history_append noop "$(jq -n --arg id "$TS" '{what: $id}')"
      _cache_drop_new "$keys_before" "$keep_cache"
      _LAST_IMAGE=""
      return 0
    fi
  fi
  if [ "$LIVE_ONLY" = 1 ]; then
    history_append live-update "$(jq -n --arg id "$TS" --argjson apps "$live_rows" '{what: $id, apps: $apps}')"
    _cache_drop_new "$keys_before" "$keep_cache"
    _LAST_IMAGE=""
    say "live app update complete — no system.img composed (apps do not need one)"
    return 0
  fi

  # ownership a grabber declared for its own output (beats stat, which is the
  # build user's uid when the build is unprivileged), plus the source image's
  # own SELinux labels, declared per path
  local declared_fs="$BEDROCK_TMP/declared_fs.tsv" declared_ctx="$BEDROCK_TMP/declared_ctx.tsv"
  _declared_fs_config "$GRABMETA" "$declared_fs"
  _declared_contexts "$GRABMETA" "$declared_ctx"

  # ---- identity / signing / priv-app whitelists / sepolicy fragments
  # These run before labelling so the files they add or change are labeled like
  # everything else, and identity runs before privapp because the identity's
  # build.type decides whether privapp enforcement applies.
  local base_repo
  base_repo="$(jq -r '[.packages[] | select(.name == "android")][0].repo // ""' "$BEDROCK_TMP/plan.json")"
  [ -n "$base_repo" ] || base_repo="$(jq -r '.packages[0].repo // ""' "$BEDROCK_TMP/plan.json")"
  local ident_json; ident_json="$(_identity_from_plan "$BEDROCK_TMP/plan.json")"
  local ov kv
  for ov in ${ident_over[@]+"${ident_over[@]}"}; do
    kv="${ov%%=*}"; [ "$kv" != "$ov" ] || die "--identity expects key=value (got '$ov')"
    case "$kv" in
      brand|manufacturer|product|device|model|display_id|build_id|incremental|type|tags) ;;
      *) die2 "--identity $kv is not settable (settable: brand manufacturer product device model display_id build_id incremental type tags)" ;;
    esac
    ident_json="$(jq -c --arg k "$kv" --arg v "${ov#*=}" '. + {($k): $v}' <<< "$ident_json")"
  done
  _apply_identity "$TREE" "$ident_json" "$TS"
  _apply_privapp "$TREE" "$base_repo"
  _apply_signing "$TREE"
  _apply_sepolicy "$TREE" "$base_repo"

  # ---- bundle /data APKs + first-boot init script into /system
  # So a standalone system.img build (and any factory reset) carries the apps
  # and seeds them into /data once on boot without overwriting later updates.
  # The /data APK bundle is what makes a standalone image self-seeding on a
  # factory reset — and it is also hundreds of MB of payload a tight DSU budget
  # does not have to carry. --no-bundle skips it (apps then install live or by
  # hand); without it the bundle ships as before.
  if [ "$no_bundle" = 1 ]; then
    note "--no-bundle: /data APKs are not bundled into the image (install them live or by hand)"
  else
    _seed_data_apps "$TREE" "$DATAAPPS"
  fi

  # ---- seed on-device bedrock state into the image
  # Unconditional: the configuration snapshot (world, sys-signature,
  # repos.toml, grabbers, first-boot scripts) is copied into every composed
  # image whether or not the bedrock package was selected. (The bedrock
  # binary itself is package content -- see _seed_image_state.)
  # Before labeling, deliberately: everything seeded here must get an
  # fs_config entry and, where the image's file_contexts provide one, a
  # SELinux label like any other file. Seeding after _label_and_fsconfig
  # shipped these paths with builder-side defaults and no fs_config record
  # for verify/image builders to apply.
  _seed_image_state "$TREE" "$plan_sys_sig" "$INSTALLED_WORLD"

  # ---- apex form dedup. The source GSI ships every module twice: as a packed
  # .apex/.capex file under /system/apex AND as a flattened tree under
  # /system/system_ext/apex. AOSP's image builder sets the ext4 shared_blocks
  # feature, so carrying both forms costs AOSP almost nothing at the block
  # level (0.18 GiB packed + 0.60 GiB flattened share most of their blocks in a
  # 1.77 GiB fs that holds 2.22 GiB of file content) — but a composed image
  # stores every block physically, and apexd prefers the packed form when its
  # payload is real, so the flattened tree of a packed module is dead weight:
  # 0.23 GiB here. Drop it (packed-only is what every stock GSI ships); modules
  # with no packed counterpart (the legacy VNDK apexes, the cts shim
  # prebuilts) are untouched, and a packed file is only trusted when it is big
  # enough to carry a real payload — a stub does not outvote the flattened
  # tree. Opt out with --keep-flattened-apex.
  if [ "$keep_flattened_apex" = 1 ]; then
    note "--keep-flattened-apex: flattened apex trees kept beside the packed modules"
  else
    local apex_freed=0 apex_pruned=0 mod pmod pf
    while IFS= read -r mod; do
      [ -n "$mod" ] || continue
      [ -d "$TREE/system/system_ext/apex/$mod" ] || continue
      pf=""
      for pmod in "$TREE/system/apex/$mod.capex" "$TREE/system/apex/$mod.apex"; do
        [ -f "$pmod" ] || continue
        if [ "$(stat -c %s "$pmod")" -gt 262144 ]; then pf="$pmod"; break; fi
      done
      [ -n "$pf" ] || continue
      apex_freed=$((apex_freed + $(du -sk "$TREE/system/system_ext/apex/$mod" | cut -f1)))
      apex_pruned=$((apex_pruned + 1))
      rm -rf "$TREE/system/system_ext/apex/$mod"
    done < <(find "$TREE/system/system_ext/apex" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null)
    if [ "$apex_pruned" -gt 0 ]; then
      note "apex dedup: dropped ${apex_pruned} flattened module tree(s) (${apex_freed} KiB) whose packed form ships in /system/apex — apexd activates the packed module. Rekeep with --keep-flattened-apex."
    fi
  fi

  # ---- content levers for tight budgets (DSU's dynamic partition comes out of
  # super's unallocated space, which is small on many devices). --no-odex drops
  # every AOT cache — oat/ directories, *.odex and *.vdex: they are all
  # derivable artifacts the device regenerates on first boot, and they routinely
  # account for hundreds of MB across a fully populated app set. Pruned before
  # labeling so fs_config and the SELinux pass only see what ships.
  if [ "$no_odex" = 1 ]; then
    local odex_dirs odex_files
    odex_dirs="$(find "$TREE" -type d -name oat | wc -l)"
    odex_files="$(find "$TREE" -type f \( -name '*.odex' -o -name '*.vdex' \) | wc -l)"
    find "$TREE" -type d -name oat -prune -exec rm -rf {} + 2>/dev/null || true
    find "$TREE" -type f \( -name '*.odex' -o -name '*.vdex' \) -delete 2>/dev/null || true
    note "--no-odex: dropped ${odex_dirs} oat dir(s) and ${odex_files} odex/vdex file(s) — re-derived on first boot (slower first boot is expected)"
  fi

  # ---- labeling + fs_config
  # The image mirrors the SOURCE's partition layout: a device-root source GSI
  # (what Google has shipped since Android 13) composes a device-root image —
  # the staging tree root IS the partition, with the grabbed root layer (init
  # and the compat symlinks) beside the real tree under system/. A legacy
  # system-as-root source composes content-at-root as before. The layout flag
  # is set by the root-layer grab when the source image carries that layer.
  local fsconfig="$S/fs_config"
  _label_and_fsconfig "$TREE" "$fsconfig" "${_IMG_LAYOUT:-system-as-root}"

  # ---- assemble the image
  local img="$S/system.img" ctx imgsrc
  # hand the builder the image's own merged context files (plat + system_ext +
  # product) — consulting only plat is how a boot loop starts
  ctx="$BEDROCK_TMP/merged_file_contexts"
  : > "$ctx"
  while IFS= read -r _ctxf; do
    [ -n "$_ctxf" ] && cat "$_ctxf" >> "$ctx"
  done < <(_fs_context_files "$TREE")
  [ -s "$ctx" ] || ctx=""
  # erofs labeling input: the merged contexts above PLUS an exact escaped
  # per-path entry for every inode (see _erofs_contexts). mkfs.erofs labels by
  # rule matching only — it discards the tree's own labels and leaves a path
  # without a rule UNLABELED (unlabeled_t on an enforcing device) — so the
  # image's own rules alone are not enough for a bootable image.
  local ectx=""
  if [ "$fmt" = "erofs" ]; then
    ectx="$BEDROCK_TMP/erofs_file_contexts"
    _erofs_contexts "$TREE" "$fsconfig" "$declared_ctx" "${_IMG_LAYOUT:-system-as-root}" "$ectx"
  fi
  if [ "${_IMG_LAYOUT:-system-as-root}" = "device-root" ]; then
    imgsrc="$TREE"
  else
    imgsrc="$TREE/system"
  fi
  _build_image "$imgsrc" "$img" "$fmt" "$fsconfig" "$ctx" "$sparse" "$ectx" "$max_size_bytes"
  [ -s "$img" ] || die "image builder produced nothing"
  # --max-size is a promise about the device, so it is enforced on the artifact
  # for every builder (mke2fs clamps up front; make_ext4fs and mkfs.erofs size
  # on their own and are checked here).
  if [ -n "$max_size_bytes" ]; then
    local built_sz
    built_sz="$(stat -c %s "$img")"
    if [ "$built_sz" -gt "$max_size_bytes" ]; then
      rm -f "$img"
      die "composed image is ${built_sz} bytes, over --max-size ${max_size_bytes}: the device refuses an over-budget image (flashed: outright refusal; DSU: the install never completes and the next boot is the original OS). Rebuild with --no-odex and --no-bundle, or with a smaller plan."
    fi
    say "image footprint: ${built_sz} bytes — within --max-size (${max_size_bytes})"
  fi
  # ---- source-shaped storage: dedup + hole punch + shrink. AOSP's image
  # builder stores the source GSI with the ext4 shared_blocks feature and
  # sparse zero regions — 2.22 GiB of file content in 1.77 GiB on the pinned
  # Android 13 arm64 GSI — and a composed image written by mke2fs pays for
  # every byte physically. bedrock-dedup (tools/, compile with `make`) walks
  # the built image and restores the source's storage shape: duplicate blocks
  # are re-mapped onto their first occurrence, zero runs are punched into
  # holes, unreferenced blocks are freed, the shared_blocks flag is set —
  # content is preserved byte for byte (holes read as zeros; labels, modes
  # and ownership live on inodes). e2fsck reconciles the bitmaps and
  # resize2fs -M shrinks the filesystem to the content minimum.
  #
  # What actually counts for a DSU install is the FILESYSTEM SIZE (the image's
  # apparent size): adb push and every DSU loader materialize holes back into
  # zeros, so hole-punched files save host disk, not the device's install
  # budget. The budget itself is gsid's: a default DSU install is /data-backed
  # (fiemap), and it refuses unless free(/data) > image size + one full super
  # partition (VAB reservation) — see docs/flasher.md. The dedup remaps help
  # there (freed blocks are what lets resize2fs -M shrink further); the hole
  # punching only makes the file on the PC smaller. Opt out with --no-dedup.
  if [ "$_BUILT_FORMAT" = "ext4" ] && [ "$sparse" = 0 ] && [ "$no_dedup" = 0 ] \
     && command -v bedrock-dedup >/dev/null 2>&1; then
    local dedup_before dedup_after rsz_before
    dedup_before="$(stat -c %s "$img")"
    if bedrock-dedup "$img"; then
      e2fsck -fy "$img" >/dev/null 2>&1 || true
      if ! e2fsck -fn "$img" >/dev/null 2>&1; then
        rm -f "$img"
        die "the image failed fsck after bedrock-dedup — report it, and rebuild with --no-dedup in the meantime"
      fi
      if command -v resize2fs >/dev/null 2>&1; then
        rsz_before="$(stat -c %s "$img")"
        resize2fs -M "$img" >/dev/null 2>&1 \
          || warn "resize2fs -M could not shrink the image; keeping the pre-dedup size"
        if [ "$(stat -c %s "$img")" = "$rsz_before" ]; then
          # resize2fs also exits 0 on "The filesystem is already N (4k)
          # blocks long. Nothing to do!" — a silent no-op. flex_bg + the
          # auto-sized inode tables mkfs lays down trigger exactly that
          # (calculate_minimum_resize_size returns the current size), which
          # is why _mke2fs_dedup_flags disables flex_bg; this tripwire
          # notices if a future mkfs default ever brings the trap back and
          # the image starts shipping oversized again.
          if dumpe2fs -h "$img" 2>/dev/null | \
             awk '/^Block count:/{t=$3} /^Free blocks:/{f=$3} END{exit !(t>0 && f*50>t)}'; then
            warn "resize2fs -M shrank nothing although the filesystem is over 2% free — the image ships larger than the content needs, and an over-budget image is exactly what a DSU install refuses. Report this (see _mke2fs_dedup_flags)."
          fi
        fi
      fi
      dedup_after="$(stat -c %s "$img")"
      say "bedrock-dedup: image file $dedup_before -> $dedup_after bytes"
    else
      rm -f "$img"
      die "bedrock-dedup failed — rebuild with --no-dedup, or remove it from PATH"
    fi
  fi

  if [ "$_BUILT_FORMAT" = "ext4" ]; then
    # authoritative labeling: the grabber-declared labels from the source image,
    # then the image's own file_contexts for what bedrock added. mkfs.erofs and
    # make_ext4fs labeled from $ctx already; the mke2fs path needs this pass.
    _label_image "$img" "${_IMG_LAYOUT:-system-as-root}" "$TREE" "$fsconfig" "$declared_ctx" \
      || die "image labeling failed"
  fi

  # ---- AVB hashtree footer: the last image step, over the final bytes. A
  # DSU boot mounts the system image as a standalone AVB image and cannot
  # mount one without a footer (see _avb_footer) — this is the step that
  # makes the image DSU-bootable at all. Opt out with --no-avb-footer when
  # the image is only ever direct-flashed alongside the shipped vbmeta.
  # On-device builds keep going without the footer when no signer can run
  # there (the bedrock-avb package's prebuilt is missing): the direct-flash
  # path they feed does not need it, and verify reports what is missing.
  if [ "$no_avb_footer" = 1 ]; then
    note "--no-avb-footer: DSU cannot boot this image on a stock-vbmeta device; direct flash with the shipped vbmeta still works"
  elif [ "$sparse" = 1 ]; then
    warn "--sparse: skipping the AVB hashtree footer (the signer needs a raw image) — a sparse image cannot DSU-boot; flash it directly instead"
  else
    local frc=0
    _avb_footer "$img" "$TREE" || frc=$?
    if [ "$frc" != 0 ] && [ "$_on_device" != 1 ]; then
      die "the image has no AVB hashtree footer, and DSU cannot boot it without one (see the messages above). Install a C compiler so tools/bedrock-avb.c can build (or run make -C tools), or pass --no-avb-footer when this image is only ever direct-flashed with the shipped vbmeta"
    fi
    # the ceiling was checked before the footer; the tree + vbmeta + final
    # block are part of the footprint a DSU install pays for, so re-check
    if [ -n "$max_size_bytes" ] && [ "$(stat -c %s "$img")" -gt "$max_size_bytes" ]; then
      die "the image with its AVB footer is $(stat -c %s "$img") bytes, over --max-size ${max_size_bytes} (the tree + vbmeta add ~1%). Rebuild with --no-odex and --no-bundle, a slightly larger ceiling, or --no-avb-footer when this image is only ever direct-flashed."
    fi
  fi

  # ---- metadata + artifacts
  local sha
  sha="$(sha256sum "$img" | awk '{print $1}')"
  # The source GSI's vbmeta.img (kept by the gsi grabber when the zip carries
  # one) travels with the image: flashing a composed system.img on a device
  # whose verified boot still hashtree-verifies the system partition needs
  #   fastboot flash vbmeta vbmeta.img --disable-verity --disable-verification
  # and the GSI's own vbmeta.img is the standard carrier for those flags —
  # bedrock-flash.sh uses it automatically when it sits beside the image.
  # Without that step the bootloader refuses the unsigned image: a boot loop on
  # A-only devices, an automatic revert to the original OS under DSU. No image
  # content fix can change that; see docs/flasher.md.
  local vbmeta_src
  vbmeta_src="$(find "$BEDROCK_CACHE/files" -maxdepth 3 -path '*/extracted/vbmeta.img' -type f 2>/dev/null | head -n 1 || true)"
  if [ -n "$vbmeta_src" ]; then
    cp -f "$vbmeta_src" "$img.vbmeta.img"
    say "shipped $(basename "$vbmeta_src") beside the image: flash it with --disable-verity --disable-verification (bedrock-flash does this automatically)"
  fi
  # Footprint bound, made visible. The image's apparent size is what a DSU
  # install has to budget for (adb push materializes holes, so du-style
  # "allocated" numbers and hole-punched files do not reduce it — only
  # shrinking the filesystem does, which is what the resize2fs -M step above
  # is for). A default DSU install is /data-backed and gsid refuses it unless
  # free(/data) > image size + one full super partition; a device that
  # DSU-boots the source GSI therefore accepts any image at or below the
  # source's own footprint and nothing larger is guaranteed. An over-budget
  # install fails before any boot — the next boot is the original OS, the
  # most confusing possible presentation of "not enough space". A fixed-size
  # system partition refuses the flash outright. This check is the tripwire.
  local src_img img_sz src_sz
  src_img="$(find "$BEDROCK_CACHE/files" -maxdepth 3 -path '*/extracted/raw/system.img' -type f 2>/dev/null | head -n 1 || true)"
  if [ -n "$src_img" ]; then
    img_sz="$(stat -c %s "$img")"
    src_sz="$(stat -c %s "$src_img")"
    if [ "$img_sz" -gt "$src_sz" ]; then
      warn "composed image is larger than the source GSI's system partition ($img_sz > $src_sz bytes)"
      warn "  DSU refuses the install (free(/data) must exceed image + super size) and it reads as"
      warn "  'boots the original OS'; a fixed-size system partition refuses the flash. The image"
      warn "  carries a subset of the source's content — if it outgrew the source, investigate"
      warn "  before flashing."
    else
      say "image footprint: $img_sz bytes (source GSI system partition: $src_sz)"
    fi
  fi
  local data_apps="[]"
  if [ -s "$DATAAPPS/manifest.jsonl" ]; then
    data_apps="$(jq -s '.' "$DATAAPPS/manifest.jsonl")"
  fi
  # fs_config travels with the image: it is what the build *intended*, and
  # `verify` checks the image against it instead of against a guess.
  local fsc_sha fsc_sha=""
  [ -f "$fsconfig" ] && fsc_sha="$(sha256sum "$fsconfig" | awk '{print $1}')"
  local meta="$S/system.img.bedrock-meta.json"
  jq -n --arg id "$TS" --arg created "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
     --arg sha "$sha" --arg fmt "$_BUILT_FORMAT" --arg fw "${R_FW:-none}" \
     --arg layout "${_IMG_LAYOUT:-system-as-root}" \
     --argjson data_apps "$data_apps" --argjson plan "$(jq -c '.' "$BEDROCK_TMP/plan.json")" \
     --arg world "$(cat "$BEDROCK_WORLD")" \
     --arg installed_world "$(cat "$INSTALLED_WORLD" 2>/dev/null || printf '{"schema":1,"packages":{}}')" \
     --argjson identity "${_IDENTITY_JSON:-null}" --argjson signing "${_SIGNING_JSON:-null}" \
     --argjson privapp "${_PRIVAPP_JSON:-null}" \
     --argjson fsc_entries "${_FSC_ENTRIES:-0}" --arg fsc_sha "$fsc_sha" \
     --argjson fsc_trusted "$([ "${_FSC_TRUSTED:-0}" = 1 ] && printf true || printf false)" \
     --argjson fsc_caps "${_FSC_CAPS:-0}" --argjson fsc_declared "${_FSC_DECLARED:-0}" \
     --arg builder_version "$BEDROCK_VERSION" \
     '{build_id: $id, created: $created, image: "system.img", image_sha256: $sha,
       format: $fmt, android_version: $fw, layout: $layout, data_apps: $data_apps,
       builder_version: $builder_version,
       identity: $identity, signing: $signing, privapp: $privapp,
       fs_config: {entries: $fsc_entries, sha256: $fsc_sha,
                   ownership_preserved: $fsc_trusted, files_with_capabilities: $fsc_caps,
                   declared_by_grabber: $fsc_declared},
       world_snapshot: ($world | fromjson), installed_world: ($installed_world | fromjson), plan: $plan}' > "$meta"

  if [ -n "$outfile" ]; then
    mkdir -p "$(dirname "$outfile")"
    cp -f "$img" "$outfile"
    cp -f "$meta" "$outfile.bedrock-meta.json"
    [ -s "$fsconfig" ] && cp -f "$fsconfig" "$outfile.bedrock-fs_config"
    [ -s "$img.vbmeta.img" ] && cp -f "$img.vbmeta.img" "$outfile.vbmeta.img"
    rm -rf "$outfile.data-apps"; cp -a "$DATAAPPS" "$outfile.data-apps"
    _LAST_IMAGE="$outfile"
    say "wrote $(readlink -f "$outfile") (+ .bedrock-meta.json, .bedrock-fs_config, .data-apps/)"
  else
    # "$img" sits next to its metadata already ($S/system.img + .bedrock-meta.json)
    [ -s "$fsconfig" ] && cp -f "$fsconfig" "$img.bedrock-fs_config" 2>/dev/null || true
    _LAST_IMAGE="$img"
    say "wrote $img"
  fi

  history_append build "$(jq -n --arg id "$TS" --arg img "${outfile:-$img}" --arg sha "$sha" \
    --argjson plan "$(jq -c '.' "$BEDROCK_TMP/plan.json")" --arg fw "${R_FW:-none}" \
    '{what: $id, image: $img, image_sha256: $sha, android_version: $fw, plan: $plan}')"

  # ---- cache lifecycle: by default sources downloaded during this build are
  # removed after it; --cache keeps them for the next build. Entries that were
  # cached before the build are never touched. A source's entry holds
  # everything derived from it (the GSI grabber's extracted images included),
  # so this one removal — only ever called once the whole build is done,
  # never per grab — is what deletes the extracted copies too.
  _cache_drop_new "$keys_before" "$keep_cache"
  return 0
}

_cache_drop_new(){ # KEYS_BEFORE KEEP_FLAG
  local keys_before="$1" keep_cache="$2" keys_after newkey
  keys_after="$(ls "$BEDROCK_CACHE/files" 2>/dev/null | sort | tr '\n' ' ')"
  if [ "$keep_cache" = 0 ]; then
    for newkey in $keys_after; do
      case " $keys_before " in *" $newkey "*) continue ;; esac
      rm -rf "$BEDROCK_CACHE/files/$newkey"
      info "removed downloaded source cache entry: $newkey (use --cache to keep)"
    done
  else
    info "cache kept (--cache)"
  fi
}

# ------------------------------------------------- labeling + fs_config dump
_le_hex(){ # "aabbccdd" (little-endian bytes) -> "ddccbbaa"
  local h="$1"; printf '%s%s%s%s' "${h:6:2}" "${h:4:2}" "${h:2:2}" "${h:0:2}"
}
_capability_value(){ # FILE -> "0x..." (fs_config capability mask) or ""
  # security.capability is a struct vfs_cap_data (little-endian):
  #   magic_etc(u32) permitted[0](u32) inheritable[0](u32) permitted[1](u32) inheritable[1](u32)
  # fs_config's "capabilities=" value is the 64-bit permitted set, so it has to
  # be reassembled — handing make_ext4fs the raw xattr blob (or the wrong key
  # name) silently drops every capability.
  local f="$1" v magic rev p0 p1 lo hi
  command -v getfattr >/dev/null 2>&1 || return 0
  v="$( (getfattr -n security.capability --only-values "$f" 2>/dev/null || true) | od -An -v -tx1 | tr -d ' \n')"
  [ -n "$v" ] && [ "${#v}" -ge 16 ] || return 0
  magic="${v:0:8}"; rev="${magic:6:2}"
  case "$rev" in 01|02|03) ;; *) return 0 ;; esac
  p0="${v:8:8}"; p1="${v:24:8}"
  lo="$(_le_hex "$p0")"; hi="$(_le_hex "$p1")"
  if [ "$rev" = "01" ]; then
    printf '0x%s' "$lo"
  elif [ "$hi" = "00000000" ]; then
    printf '0x%s' "$lo"
  else
    printf '0x%s%s' "$hi" "$lo"
  fi
}
# Can the staging tree's uid/gid be believed? Extraction by an unprivileged user
# cannot chown, so every file ends up owned by the build user and the source's
# ownership is gone — writing that into fs_config would bake 1000:1000 into
# every file (worse than the old root:root). Only a privileged extraction
# carries real ownership, so that is the condition under which it is used.
_ownership_trusted(){
  [ "${BEDROCK_TRUST_STAGING_OWNERSHIP:-0}" = 1 ] && return 0
  [ "$(id -u)" = 0 ] && return 0
  return 1
}

# Labels are resolved against every context file the image itself ships, not
# just plat_file_contexts: a file that belongs in system_ext or product has a
# rule in that partition's file_contexts, and labeling it system_file because
# only plat was consulted is how a boot loop starts.
_fs_context_files(){ # TREE -> newline list of context files present in the image
  local t="$1" p
  for p in \
    "$t/system/etc/selinux/plat_file_contexts" \
    "$t/system/system_ext/etc/selinux/system_ext_file_contexts" \
    "$t/system/product/etc/selinux/product_file_contexts"; do
    [ -f "$p" ] && printf '%s\n' "$p"
  done
  return 0
}

# matchpathcon -n prints the context with NO path column ("u:object_r:..."),
# and "<<none>>" is its no-match marker. Reading that one-field output as two
# fields (`awk '{print $2}'`) yields "" for every lookup, so every path fell to
# the system_file default with no warning. One parsing point for every caller.
# Always exits 0: an assignment like `label="$(...)"` inherits the substitution's
# status, and a 1 here would end the whole build under `set -e` — silently.
_matchpathcon_lookup(){ # CTXFILE PATH -> label on stdout, empty on no rule
  local out
  out="$(matchpathcon -n -f "$1" "$2" 2>/dev/null || true)"
  case "$out" in
    ""|"<<none>>") ;;
    *) printf '%s\n' "$out" ;;
  esac
  return 0
}

# file_contexts entries are regexes: escape a literal path's metacharacters so
# the entry matches that path and nothing else.
_ctx_escape(){ # PATH -> regex-escaped path
  printf '%s' "$1" | awk '{ gsub(/[][\\.*^$()+?{}|]/, "\\\\&"); print }'
}

# The contexts file handed to mkfs.erofs --file-contexts. mkfs.erofs labels by
# rule matching only: it DISCARDS the staging tree's own security.selinux
# xattrs, and a path with no rule lands with no label at all — unlabeled_t on
# an enforcing device, where the boot chain cannot even exec init. The image's
# own file_contexts (plat + system_ext + product) are included verbatim, then
# an exact escaped per-path entry is appended for every inode the build
# recorded, in the same priority order the ext4 labeling uses: the label the
# grabber read out of the source image first, the image's own rules
# (matchpathcon) second, the system_file default last. Exact entries outrank
# broad rules in libselinux's best-match, so the erofs image comes out labeled
# exactly like the GSI it was sliced from — like the ext4 image, not merely
# "labeled enough".
_erofs_contexts(){ # TREE FS_CONFIG DECLCTX LAYOUT OUT
  local tree="$1" fsc="$2" declctx="$3" layout="$4" out="$5"
  local -A DCTX=()
  local p c uid gid mode rest
  if [ -f "$declctx" ]; then
    while IFS=$'\t' read -r p c; do
      [ -n "$p" ] && [ -n "$c" ] && DCTX["$p"]="$c"
    done < "$declctx"
  fi
  : > "$out"
  while IFS= read -r c; do
    [ -n "$c" ] && cat "$c" >> "$out"
  done < <(_fs_context_files "$tree")
  # a matchpathcon probe file (same rules), when the tool is present
  local mctx=""
  if command -v matchpathcon >/dev/null 2>&1 && [ -s "$out" ]; then
    mctx="$out.probe"; cp -f "$out" "$mctx"
  fi
  # the partition root: mkfs.erofs matches "/" for it. A root-layer grab
  # declares "." (the device-root partition root); on the content-at-root
  # layout the image root is the source's /system directory, declared under
  # "system". Neither found: rootfs, what a device-root image carries.
  local rootkey="system"
  [ "$layout" = "device-root" ] && rootkey="."
  local rootlabel="${DCTX[$rootkey]:-}"
  if [ -z "$rootlabel" ] && [ -n "$mctx" ]; then
    rootlabel="$(_matchpathcon_lookup "$mctx" "/")"
  fi
  [ -n "$rootlabel" ] || rootlabel="u:object_r:rootfs:s0"
  printf '%s\t%s\n' "/" "$rootlabel" >> "$out"
  # one exact entry per fs_config path
  while read -r p uid gid mode rest; do
    [ -n "$p" ] || continue
    case "$p" in \#*) continue ;; esac
    [ "$p" != "." ] || continue
    # fs_config paths are partition-relative; erofs matches image paths. On
    # device-root the partition root is the image root (fs path == image
    # path); on content-at-root the image root is the system tree itself, so
    # "/system" IS "/" and "/bin/init" stays "/bin/init".
    local ep
    if [ "$layout" = "device-root" ]; then
      ep="$p"
    elif [ "$p" = "/system" ]; then
      ep="/"
    else
      ep="/${p#/system/}"
    fi
    [ "$ep" != "/" ] || continue        # the root entry is written above
    # tree-relative spelling for the declared-context lookup
    local tp="system${p#/}"
    [ "$layout" = "device-root" ] && tp="${p#/}"
    # runtime path ("/system/...") for the rule lookup on both layouts
    local rtp
    if [ "$layout" = "device-root" ]; then rtp="$p"; else rtp="/system${p#/system/}"; fi
    local lbl="${DCTX[$tp]:-}"
    [ -n "$lbl" ] || { [ -n "$mctx" ] && lbl="$(_matchpathcon_lookup "$mctx" "$rtp")"; }
    [ -n "$lbl" ] || lbl="u:object_r:system_file:s0"
    printf '%s\t%s\n' "$(_ctx_escape "$ep")" "$lbl" >> "$out"
  done < "$fsc"
  rm -f "$mctx" 2>/dev/null || true
  return 0
}

# A tarball keeps uid/gid/mode/caps in its headers even when an unprivileged
# user extracts it, but the extracted files do not: chown fails and every path
# ends up owned by the build user. The grabber is the only party that sees the
# source's real metadata, so it may hand it to bedrock instead of losing it.
# Contract ($GRAB_META, one line per produced path):
#   <path> <uid> <gid> <mode> [capabilities=0x..] [context=<selinux label>]
# <path> is relative to the grab's destination ("." = the destination itself).
# A root-layer grab reports destination "/" and tree-root-relative paths.
_grab_meta_note(){ # PKG DEST METAFILE -> "pkg<TAB>treepath<TAB>uid<TAB>gid<TAB>mode<TAB>caps<TAB>ctx"
  local pkg="$1" dest="$2" mf="$3" trel rel uid gid mode caps ctx
  # the staging tree is laid out exactly like the image's /system content, so
  # a grab destination "/system/bin" is the tree path "system/bin"; a root-layer
  # grab's destination "/" is the tree root itself
  trel="${dest#/}"
  trel="${trel%/}"
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    [ -n "${line//[[:space:]]/}" ] || continue
    read -r rel uid gid mode caps ctx <<< "$line"
    case "$rel" in
      .|"") wp="${trel:-.}" ;;   # the destination itself; "." = the partition root (root-layer grab)
      *)    wp="${trel:+$trel/}${rel#/}" ;;
    esac
    [ -n "$wp" ] || wp="."
    if ! [[ "$uid" =~ ^[0-9]+$ && "$gid" =~ ^[0-9]+$ && "$mode" =~ ^[0-7]{1,4}$ ]]; then
      warn "grabber metadata for $pkg: bad line '$line' (want: path uid gid mode [capabilities=0x..] [context=..])"
      continue
    fi
    case "${caps:-}" in
      "") ;;
      capabilities=0x*|capabilities=0X*) caps="capabilities=${caps#capabilities=}" ;;
      context=*)
        # no capabilities on this line: the fifth token is the context
        ctx="${caps#context=}"; caps="" ;;
      *) warn "grabber metadata for $pkg: ignoring capability field '$caps' (want capabilities=0x..)"; caps="" ;;
    esac
    case "${ctx:-}" in
      "") ;;
      context=*) ctx="${ctx#context=}" ;;
      *) ;;   # bare value: already stripped by the caps handoff above
    esac
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$pkg" "$wp" "$uid" "$gid" "$mode" "$caps" "$ctx"
  done < "$mf"
  return 0
}

# Only the package that actually owns a path may describe it: a file another
# package overrode would otherwise keep the loser's uid/gid. The TSV carries
# empty fields (a path with no capabilities), and bash read collapses
# consecutive IFS-whitespace, silently shifting columns — so awk splits the
# TSV and re-joins it on \x1f, which read preserves empties of.
_declared_fs_config(){ # GRABMETA_DIR OUT
  local gm="$1" out="$2" pkg tpath uid gid mode caps
  : > "$out"
  [ -f "$gm/declared.tsv" ] || return 0
  while IFS=$'\x1f' read -r pkg tpath uid gid mode caps _; do
    [ -n "$tpath" ] || continue
    [ "$tpath" != "." ] || continue   # the partition root is labeled, not fs_config'd
    [ "${PKG_OWNER[$tpath]:-}" = "$pkg" ] || continue
    printf '%s %s %s %s%s\n' "$tpath" "$uid" "$gid" "$mode" \
      "${caps:+ $caps}" >> "$out"
  done < <(awk -F'\t' '{ OFS="\x1f"; print $1, $2, $3, $4, $5, $6, $7 }' "$gm/declared.tsv")
  return 0
}

# The source image's own SELinux labels, as declared by the grabber that read
# them out of the image. Applied verbatim to the built image after mkfs, so the
# composed image is labeled exactly like the GSI it was sliced from — no host
# matchpathcon, no privilege needed.
_declared_contexts(){ # GRABMETA_DIR OUT
  local gm="$1" out="$2" pkg tpath uid gid mode caps ctx
  : > "$out"
  [ -f "$gm/declared.tsv" ] || return 0
  while IFS=$'\x1f' read -r pkg tpath uid gid mode caps ctx _; do
    [ -n "$tpath" ] || continue
    [ -n "$ctx" ] || continue
    [ "${PKG_OWNER[$tpath]:-}" = "$pkg" ] || continue
    printf '%s\t%s\n' "$tpath" "$ctx" >> "$out"
  done < <(awk -F'\t' '{ OFS="\x1f"; print $1, $2, $3, $4, $5, $6, $7 }' "$gm/declared.tsv")
  return 0
}

_label_and_fsconfig(){ # TREE FS_CONFIG_OUT LAYOUT("device-root"|"system-as-root")
  local tree="$1" fsc="$2" layout="${3:-system-as-root}"
  local f rel label uid gid mode caps imgpath decl decl_caps
  : > "$fsc"
  local have_getfattr=0 have_setfattr=0 have_matchpathcon=0
  command -v getfattr >/dev/null 2>&1 && have_getfattr=1 || true
  command -v setfattr >/dev/null 2>&1 && have_setfattr=1 || true
  command -v matchpathcon >/dev/null 2>&1 && have_matchpathcon=1 || true
  local trusted=0; _ownership_trusted && trusted=1
  # merge the image's own context files into one lookup table
  local ctxfile="" c
  if [ "$have_matchpathcon" = 1 ]; then
    ctxfile="$BEDROCK_TMP/file_contexts.$$"
    : > "$ctxfile"
    while IFS= read -r c; do
      [ -n "$c" ] && cat "$c" >> "$ctxfile"
    done < <(_fs_context_files "$tree")
    [ -s "$ctxfile" ] || { rm -f "$ctxfile"; ctxfile=""; }
  fi
  # metadata a grabber declared for its own output: authoritative, because only
  # the source knows, and it survives an unprivileged extraction
  local -A DECL=()
  local declared=0 dp du dg dm dc
  if [ -f "$BEDROCK_TMP/declared_fs.tsv" ]; then
    while IFS= read -r dl; do
      [ -n "${dl//[[:space:]]/}" ] || continue
      dc=""
      case "$dl" in *" capabilities="*) dc="${dl##* capabilities=}"; dl="${dl% capabilities=*}" ;; esac
      read -r dp du dg dm dl <<< "$dl"
      [ -n "${dm:-}" ] || continue
      DECL["$dp"]="$du $dg $dm${dc:+ capabilities=$dc}"
    done < "$BEDROCK_TMP/declared_fs.tsv"
  fi
  # The /system directory itself is not part of any grab (the root-layer grab
  # excludes it; nothing else grabs the tree root), so without help it lands in
  # fs_config as the staging default — 0775 under a 0002 umask, the build user's
  # uid otherwise. The GSI's own /system dir is 0755 root:root; force that.
  if [ "$layout" = "device-root" ] && [ -d "$tree/system" ] && [ -z "${DECL[system]:-}" ]; then
    DECL[system]="0 0 755"
  fi
  local unlabeled=0 norule=0 entries=0 caps_files=0
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    rel="${f#"$tree"/}"
    decl="${DECL[$rel]:-}"
    # fs_config paths are absolute, relative to the partition. On a device-root
    # build the partition root is the staging tree root, so "tree/system/bin/init"
    # is "/system/bin/init" and the root layer ("tree/init") is "/init". On the
    # legacy content-at-root layout the image root is the content of tree/system,
    # so the system/ prefix is stripped ("bin/init" -> "/bin/init").
    if [ "$layout" = "device-root" ]; then
      rel="/$rel"
    else
      rel="/${rel#system/}"
    fi
    uid=0; gid=0; mode=""; caps=""
    if [ -n "$decl" ]; then
      # declared by the grabber that produced this path: it saw the source, so
      # this is real metadata even though the extraction was unprivileged
      read -r uid gid mode caps <<< "$decl"
      caps="${caps#capabilities=}"
      declared=$((declared + 1))
    else
      if [ "$trusted" = 1 ]; then
        # real ownership from the source, preserved by a privileged extraction:
        # /system/bin/* is root:shell, not root:root, and losing that is a
        # silent difference between this image and the one it was sliced from.
        uid="$(stat -c '%u' "$f" 2>/dev/null || printf 0)"
        gid="$(stat -c '%g' "$f" 2>/dev/null || printf 0)"
      fi
      if [ -L "$f" ]; then
        mode=777
      else
        mode="$(stat -c '%a' "$f" 2>/dev/null || printf 644)"
      fi
      if [ "$have_getfattr" = 1 ] && [ ! -L "$f" ]; then
        caps="$(_capability_value "$f")"
      fi
    fi
    # symlinks carry no meaningful mode: whatever the source spelled on the
    # symlink inode (GSIs ship 0644/0750 spellings), the ext4 image stores
    # symlinks as 0777 and that is what the kernel and `bedrock verify` read
    # back — record 777 so fs_config states image reality.
    [ -L "$f" ] && mode=777
    [ -n "$caps" ] && caps_files=$((caps_files + 1))
    printf '%s %s %s %s%s\n' "$rel" "$uid" "$gid" "$mode" \
      "${caps:+ capabilities=$caps}" >> "$fsc"
    entries=$((entries + 1))
    # SELinux labeling for files that arrived without a label (APK grabs, etc.)
    if [ "$have_getfattr" = 1 ] && [ ! -L "$f" ] \
       && [ -z "$( (getfattr -n security.selinux --only-values "$f" 2>/dev/null || true) | tr -d '\n')" ]; then
      if [ "$have_setfattr" = 0 ]; then
        unlabeled=$((unlabeled + 1)); continue
      fi
      # the path as the device sees it at runtime, matching GSI file_contexts
      # entries: /system/... on both layouts (the partition is /system when the
      # image is content-at-root, and a real directory inside a device-root image)
      if [ "$layout" = "device-root" ]; then
        imgpath="$rel"
      else
        imgpath="/system${rel#/}"
      fi
      label=""
      if [ -n "$ctxfile" ]; then
        # no rule is an expected outcome (handled below: count it and use
        # the default label), so a failed lookup must yield "" here rather
        # than fail the whole build under pipefail + set -e.
        # _matchpathcon_lookup: matchpathcon -n prints the context alone, and
        # "<<none>>" means no rule. (The old `awk '{print $2}'` read field 2
        # of a one-field line — "" for every lookup, so every file silently
        # fell to the system_file default.)
        label="$(_matchpathcon_lookup "$ctxfile" "$imgpath")"
        [ -n "$label" ] || norule=$((norule + 1))
      else
        norule=$((norule + 1))
      fi
      [ -n "$label" ] || label="u:object_r:system_file:s0"
      # The tree xattr is a pre-pass for mkfs.ext4 -d's copy; the authoritative
      # pass is _label_image's debugfs ea_set, which runs on every fs_config
      # path (= every tree path) after mkfs and writes the value NUL-terminated
      # the way AOSP stores it — so this setfattr's value need not be (and,
      # since setfattr takes text, cannot be) NUL-terminated itself.
      setfattr -n security.selinux -v "$label" "$f" 2>/dev/null || unlabeled=$((unlabeled + 1))
    fi
  done < <(find "$tree" -mindepth 1)
  [ -z "$ctxfile" ] || rm -f "$ctxfile"
  if [ "$unlabeled" -gt 0 ]; then
    warn "$unlabeled file(s) could not be labeled (install libselinux1-utils matchpathcon + attr; labeling security.selinux needs root)"
    warn "unlabeled files make 'bedrock verify' fail and an enforcing device fail to boot"
  fi
  if [ "$norule" -gt 0 ]; then
    note "$norule file(s) had no SELinux rule of their own and were labeled system_file. That is the default label and is expected for most files. It is generally harmless: image builders re-derive labels from file_contexts when they write the image (make_ext4fs -S, mkfs.erofs --file-contexts). Check only if a path that needs a dedicated domain received the default."
  fi
  if [ "$trusted" = 0 ] && [ "$entries" -gt 0 ]; then
    warn "ownership not preserved: this build is unprivileged, so uid/gid cannot be read back from the source"
    warn "  ${declared} path(s) came from grabber metadata; the other $((entries - declared)) are written as 0:0."
    warn "  /system/bin/* is root:shell (gid 2000) in a real image. Run bedrock as root (or in a"
    warn "  container) to preserve ownership, set BEDROCK_TRUST_STAGING_OWNERSHIP=1 to override, or"
    warn "  have the grabber declare ownership in \$GRAB_META."
  fi
  _FSC_ENTRIES="$entries"
  _FSC_TRUSTED="$trusted"
  _FSC_CAPS="$caps_files"
  _FSC_DECLARED="$declared"
  return 0
}

# First-boot seeding that needs neither bash nor jq (a stock GSI has
# /system/bin/sh only; full on-device bedrock needs bash+jq installed on the
# device by other means). This POSIX-sh service copies the seeded world into
# /data/bedrock when /data has no plan yet (or only the empty default), and
# registers seeded repos when repos.json is empty. It runs at
# sys.boot_completed, so a *manual* `fastboot flash` gets the same bootstrap
# as a bedrock-flash. cmd_init (full bedrock) does the same job robustly
# and additionally adopts the plan with --force / records seeded /data apps.
_seed_firstboot_init(){ # TREE
  local tree="$1"
  local bindir="$tree/system/bin" initdir="$tree/system/etc/init"
  mkdir -p "$bindir" "$initdir"
  cat > "$bindir/bedrock-init.sh" <<'EOF'
#!/system/bin/sh
# Seed /data/bedrock from the in-image state (first boot after flashing).
# POSIX sh on purpose: the full bedrock binary needs bash+jq, which a stock
# GSI may not ship. Adopt the image plan only when /data has none (missing
# or the empty default); a non-empty /data plan is the user's authoritative
# intent. `--force` adopts the image plan regardless.
IMG=/system/etc/bedrock
STATE=/data/bedrock
mkdir -p "$STATE/db" 2>/dev/null || exit 0

adopt=0
[ "$1" = "--force" ] && adopt=1
if [ -f "$IMG/world" ]; then
  if [ ! -f "$STATE/world" ]; then
    adopt=1
  elif grep -Eq '"packages"[[:space:]]*:[[:space:]]*\{[[:space:]]*\}' "$STATE/world" 2>/dev/null; then
    adopt=1
  fi
  if [ "$adopt" = 1 ]; then
    cp "$IMG/world" "$STATE/world.tmp.$$" 2>/dev/null && mv "$STATE/world.tmp.$$" "$STATE/world" 2>/dev/null || true
  fi
fi

if [ -f "$IMG/repos.toml" ]; then
  [ -f "$STATE/repos.json" ] || printf '[]\n' > "$STATE/repos.json"
  if grep -Eq '^[[:space:]]*\[[[:space:]]*\][[:space:]]*$' "$STATE/repos.json" 2>/dev/null; then
    entries="$(sed -n 's/^name *= *"\([^"]*\)".*/\1\tNAME/p; s/^priority *= *\([0-9][0-9]*\).*/\1\tPRIO/p; s/^url *= *"\([^"]*\)".*/\1\tURL/p' "$IMG/repos.toml" \
      | awk -F'\t' '
        function esc(s){ gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); return s }
        $2=="NAME" { n=$1 }
        $2=="PRIO" { p=$1 }
        $2=="URL"  { if (p=="") p=100; printf "{\"name\":\"%s\",\"url\":\"%s\",\"priority\":%s,\"key\":\"\",\"last_sync\":null}\n", esc(n), esc($1), p; n=""; p="" }
      ')"
    if [ -n "$entries" ]; then
      printf '[%s]\n' "$(printf '%s\n' "$entries" | awk '{printf "%s%s", sep, $0; sep=","}')" > "$STATE/repos.json.tmp.$$" \
        && mv "$STATE/repos.json.tmp.$$" "$STATE/repos.json" 2>/dev/null || true
    fi
  fi
fi
exit 0
EOF
  chmod 0755 "$bindir/bedrock-init.sh"
  cat > "$initdir/bedrock-init.rc" <<'EOF'
on property:sys.boot_completed=1
    start bedrock_init

service bedrock_init /system/bin/sh /system/bin/bedrock-init.sh
    user root
    group root
    oneshot
    disabled
EOF
  chmod 0644 "$initdir/bedrock-init.rc"
}

_seed_image_state(){ # TREE SYS_SIGNATURE [INSTALLED_WORLD] — writes /system/etc/bedrock/{world,sys-signature,repos.toml,grabbers}
  local tree="$1" syssig="${2:-}" instworld="${3:-}" rname rurl rprio
  local d="$tree/system/etc/bedrock"
  mkdir -p "$d/grabbers"
  # The seeded world is installed reality (full resolved closure as copied
  # in during the build, dependencies included), not the builder's
  # roots-only intent world. Fall back to the builder world when no
  # installed-world was recorded (e.g. a build that never got that far).
  if [ -n "$instworld" ] && [ -f "$instworld" ] && json_valid "$(cat "$instworld")"; then
    cp -f "$instworld" "$d/world"
  else
    cp -f "$BEDROCK_WORLD" "$d/world"
  fi
  printf '%s\n' "$syssig" > "$d/sys-signature"
  {
    printf '# bedrock on-device state: repos seeded by the build\n'
    # priority must survive the trip into the image: cmd_init/the first-boot
    # seeder re-register these repos in /data, and two repos re-registered
    # at the same default priority make the resolver refuse to choose.
    while IFS=$'\t' read -r rname rurl rprio; do
      [ -n "$rname" ] || continue
      printf '[[repo]]\nname = "%s"\npriority = %s\nurl  = "%s"\n\n' "$rname" "${rprio:-100}" "$rurl"
    done < <(jq -r '.[] | [.name, .url, ((.priority // 100) | tostring)] | @tsv' "$BEDROCK_REPOS_JSON")
  } > "$d/repos.toml"
  local gdir; gdir="$(_builtin_grabbers_dir)"
  if [ -n "$gdir" ]; then cp -f "$gdir"/*.sh "$d/grabbers/" 2>/dev/null || true; fi
  # The configuration snapshot above is seeded unconditionally -- whether
  # or not the bedrock package was selected. The bedrock *binary* is not:
  # it lands in the image only when the user put the `bedrock` (and, for the
  # flasher, `bedrock-flasher`) package in the plan and its grab produced
  # /system/bin/bedrock. Say which happened, so a build log never implies
  # on-device bedrock exists when it does not.
  if [ -e "$tree/system/bin/bedrock" ]; then
    say "  bedrock package selected: /system/bin/bedrock is in the image"
  else
    say "  bedrock not in plan: configuration seeded into /system/etc/bedrock, no /system/bin/bedrock"
  fi
  _seed_firstboot_init "$tree"
}

_seed_data_apps(){ # TREE DATAAPPS — bundle /data APKs + first-boot init script into /system
  local tree="$1" dataapps="$2"
  local manifest="$dataapps/manifest.jsonl"
  [ -s "$manifest" ] || return 0

  local appdir="$tree/system/etc/bedrock/data-apps"
  local initdir="$tree/system/etc/init"
  local bindir="$tree/system/bin"
  mkdir -p "$appdir" "$initdir" "$bindir"

  local tsv="$appdir/manifest.tsv"
  : > "$tsv"

  local pkg ver file pid mode bn copied=0
  while IFS=$'\t' read -r pkg ver file pid mode; do
    [ -n "$file" ] && [ -f "$file" ] || continue
    bn="$(basename "$file")"
    cp -f "$file" "$appdir/$pkg-$bn"
    # 5th column (install_mode) is what lets bedrock reconstruct tracking
    # rows from this manifest + the seeder's record after a manual flash.
    printf '%s\t%s\t%s\t%s\t%s\n' "$pkg" "$ver" "$pid" "$pkg-$bn" "${mode:-lazily_tracked}" >> "$tsv"
    copied=$((copied + 1))
  done < <(jq -r '[.package, .version, .file, (.package_id // ""), (.install_mode // "")] | @tsv' "$manifest")

  [ "$copied" -gt 0 ] || return 0

  cat > "$bindir/bedrock-seed-apps.sh" <<'EOF'
#!/system/bin/sh
# Seed bundled /data APKs on first boot (or after a factory reset).
# Records each installed key in /data/bedrock/db/seeded-apps so later boots
# do not re-push or overwrite user updates/uninstalls.

MANIFEST="/system/etc/bedrock/data-apps/manifest.tsv"
APPDIR="/system/etc/bedrock/data-apps"
STATE_DIR="/data/bedrock/db"
STATE_FILE="$STATE_DIR/seeded-apps"

[ -f "$MANIFEST" ] || exit 0
mkdir -p "$STATE_DIR"
touch "$STATE_FILE"

while IFS="$(printf '\t')" read -r pkg ver pid fname mode; do
  [ -n "$fname" ] || continue
  key="${pkg}@${ver}"
  if grep -qxF "$key" "$STATE_FILE" 2>/dev/null; then
    continue
  fi
  apk="$APPDIR/$fname"
  [ -f "$apk" ] || continue
  if pm install -r "$apk" >/dev/null 2>&1; then
    printf '%s\n' "$key" >> "$STATE_FILE"
  fi
done < "$MANIFEST"
EOF
  chmod 0755 "$bindir/bedrock-seed-apps.sh"

  cat > "$initdir/bedrock-seed-apps.rc" <<'EOF'
on property:sys.boot_completed=1
    start bedrock_seed_apps

service bedrock_seed_apps /system/bin/sh /system/bin/bedrock-seed-apps.sh
    user root
    group root
    oneshot
    disabled
EOF
  chmod 0644 "$initdir/bedrock-seed-apps.rc"
  say "bundled $copied /data APK(s) into /system/etc/bedrock/data-apps with first-boot init script"
}

_builtin_grabbers_dir(){
  local script_dir
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)" || script_dir=""
  local d
  for d in "${BEDROCK_GRABBERS_DIR:-}" "$script_dir/../grabbers" "/system/etc/bedrock/grabbers"; do
    [ -n "$d" ] && [ -d "$d" ] && { printf '%s' "$d"; return 0; }
  done
  # A PC-installed bedrock (~/.local/bin) has no sibling grabbers/ tree, but
  # the synced default repo ships them. Without this fallback an image
  # built from an installed bedrock seeds an empty grabbers/ and on-device
  # rebuilds cannot run the gsi/github grabbers until a repo is synced.
  for d in "$BEDROCK_REPOS_DIR"/*/grabbers; do
    [ -n "$d" ] && [ -f "$d/gsi.sh" ] && { printf '%s' "$d"; return 0; }
  done
  printf ''
}

# ================================================================ identity
# A ROM may rename the image. It may not misdescribe the code inside it: the
# Android version, SDK, security patch, zygote ABI and CPU properties are facts
# about the GSI the packages were sliced from, not branding, so they are not
# settable here. Everything else is derived from a small declared set so the
# fingerprint, description and per-partition copies cannot disagree.
_IDENTITY_IMMUTABLE="version_release version_sdk security_patch zygote cpu_abi cpu_abilist build_flavor"

_build_props(){ # TREE -> newline list of build.prop files in the image
  find "$1/system" -maxdepth 3 -name build.prop -type f 2>/dev/null | LC_ALL=C sort
}

_prop_get(){ # FILE KEY -> last value, or ""
  sed -n "s/^$2=//p" "$1" 2>/dev/null | tail -n1 || true
}

_prop_get_any(){ # KEY FILES... -> last value across the files, or ""
  local k="$1" f v="" ; shift
  for f in "$@"; do
    [ -f "$f" ] || continue
    local x; x="$(_prop_get "$f" "$k")"
    [ -n "$x" ] && v="$x"
  done
  printf '%s' "$v"
}

_prop_set(){ # FILE KEY VALUE — rewrite in place, append when the key is absent
  local f="$1" k="$2" v="$3" tmp
  if grep -q "^$k=" "$f" 2>/dev/null; then
    tmp="$f.bedrock.$$"
    awk -v k="$k" -v v="$v" 'index($0, k "=") == 1 { print k "=" v; next } { print }' "$f" > "$tmp" \
      && mv -f "$tmp" "$f"
  else
    printf '%s=%s\n' "$k" "$v" >> "$f"
  fi
}

_prop_set_all(){ # KEY VALUE FILES... — rewrite every file that defines it, else append to the first
  local k="$1" v="$2" f found=0 ; shift 2
  for f in "$@"; do
    [ -f "$f" ] || continue
    if grep -q "^$k=" "$f" 2>/dev/null; then _prop_set "$f" "$k" "$v"; found=1; fi
  done
  [ "$found" = 1 ] && return 0
  for f in "$@"; do [ -f "$f" ] && { _prop_set "$f" "$k" "$v"; return 0; }; done
  return 0
}

_slug(){ printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '-' | sed 's/-*$//'; }

_identity_of_repo(){ # REPO -> identity JSON ({} when the repo declares none)
  local rjson="$BEDROCK_REPOS_DIR/$1/repo.json"
  [ -f "$rjson" ] || { printf '{}'; return 0; }
  jq -c '.identity // {}' "$rjson" 2>/dev/null || printf '{}'
}

# Identity belongs to the ROM, and a ROM can be one repo or a base repo plus an
# app repo, so every repo in the plan may declare [identity]. Two repos
# declaring the same key differently is a conflict, not a silent last-wins.
_identity_from_plan(){ # PLAN.JSON -> merged identity JSON
  local plan="$1" out="{}" rname j one
  while IFS= read -r rname; do
    [ -n "$rname" ] || continue
    j="$(_identity_of_repo "$rname")"
    [ "$j" = "{}" ] && continue
    out="$(jq -c --argjson new "$j" '
      reduce ($new | to_entries[]) as $e (.;
        if (has($e.key) and .[$e.key] != $e.value)
        then . + {"__conflict__": ((.__conflict__ // []) + [$e.key + "=" + (.[$e.key]|tostring) + " vs " + ($e.value|tostring)])}
        else . + {($e.key): $e.value} end)' <<< "$out")"
  done < <(jq -r '[.packages[].repo] | unique | .[]' "$plan")
  if [ "$(jq -r 'has("__conflict__")' <<< "$out")" = true ]; then
    die2 "two repos in this plan declare different [identity] values: $(jq -r '.__conflict__ | join(", ")' <<< "$out"). Identity is one thing per image; fix one of the repos or use --identity."
  fi
  printf '%s' "$out"
}

# Fingerprint-safe token: no '/', ':', spaces (they are separators).
_fp_token(){ printf '%s' "$1" | tr ' /:' '__-'; }

_apply_identity(){ # TREE IDENTITY_JSON BUILD_TS -> 0 ok, 2 refused
  local tree="$1" ident="$2" ts="$3"
  [ -n "$ident" ] || ident="{}"
  [ "$ident" = "{}" ] && { _IDENTITY_JSON="null"; return 0; }
  # refuse the immutable ones loudly rather than silently ignoring them
  local bad
  for bad in $_IDENTITY_IMMUTABLE; do
    if [ "$(jq -r --arg k "$bad" 'has($k)' <<< "$ident")" = true ]; then
      die2 "identity.$bad is not settable: it describes the code the image was composed from (the GSI), not the ROM's name. Set it by choosing a different base, not by rewriting build.prop."
    fi
  done
  local -a props=()
  while IFS= read -r f; do [ -n "$f" ] && props+=("$f"); done < <(_build_props "$tree")
  [ ${#props[@]} -gt 0 ] || { warn "identity declared but the image has no build.prop yet; skipping"; _IDENTITY_JSON="null"; return 0; }

  local brand manufacturer product device model display_id build_id incremental type tags
  brand="$(jq -r '.brand // ""' <<< "$ident")"
  manufacturer="$(jq -r '.manufacturer // ""' <<< "$ident")"
  product="$(jq -r '.product // ""' <<< "$ident")"
  device="$(jq -r '.device // ""' <<< "$ident")"
  model="$(jq -r '.model // ""' <<< "$ident")"
  display_id="$(jq -r '.display_id // ""' <<< "$ident")"
  build_id="$(jq -r '.build_id // ""' <<< "$ident")"
  incremental="$(jq -r '.incremental // ""' <<< "$ident")"
  type="$(jq -r '.type // ""' <<< "$ident")"
  tags="$(jq -r '.tags // ""' <<< "$ident")"

  # base values from the image itself
  local base_release base_id base_inc base_type base_tags base_brand base_device base_product
  base_release="$(_prop_get_any ro.build.version.release "${props[@]}")"
  base_id="$(_prop_get_any ro.build.id "${props[@]}")"
  base_inc="$(_prop_get_any ro.build.version.incremental "${props[@]}")"
  base_type="$(_prop_get_any ro.build.type "${props[@]}")"
  base_tags="$(_prop_get_any ro.build.tags "${props[@]}")"
  base_brand="$(_prop_get_any ro.product.brand "${props[@]}")"
  base_device="$(_prop_get_any ro.product.device "${props[@]}")"
  base_product="$(_prop_get_any ro.product.name "${props[@]}")"
  [ -n "$base_release" ] || die2 "identity: the image has no ro.build.version.release; is this really an Android system image?"

  [ -n "$brand" ]        || brand="$base_brand"
  [ -n "$product" ]      || product="$base_product"
  [ -n "$device" ]       || device="$base_device"
  [ -n "$manufacturer" ] || manufacturer="$brand"
  [ -n "$build_id" ]     || build_id="$base_id"
  [ -n "$incremental" ]  || incremental="$base_inc"
  [ -n "$type" ]         || type="$base_type"
  [ -n "$tags" ]         || tags="$base_tags"
  [ -n "$incremental" ]  || incremental="$(printf '%s' "$ts" | tr -d '-')"
  [ -n "$build_id" ]     || build_id="$incremental"
  [ -n "$display_id" ]   || display_id="$build_id"

  case "$type" in
    user|userdebug) ;;
    eng) die2 "identity.type=eng is refused: this image is composed from a prebuilt base and cannot be an eng build" ;;
    *) die2 "identity.type must be user or userdebug (got '$type')" ;;
  esac
  # the fingerprint is colon/slash separated: a value containing either would
  # produce a fingerprint no consumer can parse
  local t
  for t in "$brand" "$product" "$device" "$build_id" "$incremental" "$type" "$tags"; do
    case "$t" in
      *:*|*/*|*" "*) die2 "identity value '$t' contains a space, ':' or '/', which would corrupt ro.build.fingerprint" ;;
    esac
  done

  local fp desc
  fp="$(printf '%s/%s/%s:%s/%s/%s:%s/%s' \
        "$(_fp_token "$brand" | tr 'A-Z' 'a-z')" "$(_fp_token "$product" | tr 'A-Z' 'a-z')" \
        "$(_fp_token "$device" | tr 'A-Z' 'a-z')" "$base_release" "$build_id" "$incremental" "$type" "$tags")"
  desc="$(printf '%s-%s %s %s %s %s' "$product" "$type" "$base_release" "$build_id" "$incremental" "$tags")"

  # rewrite wherever the key already lives; append to the image's main
  # build.prop only when nothing defined it. Nothing is duplicated across
  # partitions, so the value cannot depend on which build.prop wins at boot.
  _prop_set_all ro.build.fingerprint "$fp" "${props[@]}"
  _prop_set_all ro.build.description "$desc" "${props[@]}"
  _prop_set_all ro.build.id "$build_id" "${props[@]}"
  _prop_set_all ro.build.display.id "$display_id" "${props[@]}"
  _prop_set_all ro.build.version.incremental "$incremental" "${props[@]}"
  _prop_set_all ro.build.type "$type" "${props[@]}"
  _prop_set_all ro.build.tags "$tags" "${props[@]}"
  _prop_set_all ro.product.brand "$brand" "${props[@]}"
  _prop_set_all ro.product.name "$product" "${props[@]}"
  _prop_set_all ro.product.device "$device" "${props[@]}"
  _prop_set_all ro.product.model "$model" "${props[@]}"
  _prop_set_all ro.product.manufacturer "$manufacturer" "${props[@]}"
  # per-partition identity (Android 10+): Build.FINGERPRINT is the canonical
  # one, but Build.getFingerprint(partition) and the ro.product.<part>.*
  # namespaces are read by real apps. Rewriting only /system/build.prop
  # leaves an image whose identity depends on which partition you ask.
  local part
  for part in system system_ext product; do
    _prop_set_all "ro.$part.build.fingerprint" "$fp" "${props[@]}"
    _prop_set_all "ro.product.$part.brand" "$brand" "${props[@]}"
    _prop_set_all "ro.product.$part.name" "$product" "${props[@]}"
    _prop_set_all "ro.product.$part.device" "$device" "${props[@]}"
    _prop_set_all "ro.product.$part.model" "$model" "${props[@]}"
    _prop_set_all "ro.product.$part.manufacturer" "$manufacturer" "${props[@]}"
  done

  # type is a behaviour switch, not a label: derive the properties it controls
  # so they cannot contradict it.
  local debuggable secure adbsecure privapp
  case "$type" in
    user)      debuggable=0; secure=1; adbsecure=1; privapp=enforce ;;
    userdebug) debuggable=1; secure=1; adbsecure=1; privapp=log ;;
  esac
  _prop_set_all ro.debuggable "$debuggable" "${props[@]}"
  _prop_set_all ro.secure "$secure" "${props[@]}"
  _prop_set_all ro.adb.secure "$adbsecure" "${props[@]}"
  _prop_set_all ro.control_privapp_permissions "$privapp" "${props[@]}"
  if [ "$type" = user ]; then
    warn "identity.type=user: this is a real behaviour change, not a rename"
    warn "  adb root stops working, so tracking-db reads/writes and on-device bedrock degrade"
    warn "  ro.control_privapp_permissions=enforce is derived, and build refuses undeclared priv-apps"
  fi

  local changed
  changed="$(jq -cn --arg b "$brand" --arg p "$product" --arg d "$device" --arg m "$model" \
                     --arg fp "$fp" --arg t "$type" --arg g "$tags" --arg i "$incremental" \
    '{brand: $b, product: $p, device: $d, model: $m, fingerprint: $fp, type: $t, tags: $g, incremental: $i}')"
  _IDENTITY_JSON="$changed"
  note "identity: $(printf '%s' "$changed" | jq -r '.fingerprint')"
  return 0
}

# ================================================================= signing
# bedrock creates no trust and holds no secret. Two things live here:
#   1. signing APKs whose package declares `sign = "<key>"`, with a key the
#      repo publishes (on a GSI base the platform cert is AOSP's public test
#      key — anyone can sign with it, which is the point);
#   2. checking that the key matches the base image's own platform cert. A
#      mismatch is silent at boot (the app installs, then never gets its
#      signature-level permissions), so it is checked here instead.
_cert_sha256(){ # PEM/DER cert file -> normalized sha256 fingerprint
  command -v openssl >/dev/null 2>&1 || return 1
  openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null \
    | sed 's/^.*=//; s/://g' | tr 'A-F' 'a-f'
}

_apk_signers(){ # APK -> newline list of signer cert sha256, or return 2 when unknown
  command -v apksigner >/dev/null 2>&1 || return 2
  apksigner verify --print-certs "$1" 2>/dev/null \
    | sed -n 's/^Signer #1 certificate SHA-256 digest: *//p' | tr 'A-F' 'a-f'
}

_signing_key(){ # REPO KEYNAME -> "pk8<TAB>cert" or ""
  local repo="$1" name="$2" base="" cand
  local rjson="$BEDROCK_REPOS_DIR/$repo/repo.json"
  [ -f "$rjson" ] || return 0
  base="$(jq -r --arg k "$name" '.signing[$k] // ""' "$rjson" 2>/dev/null || printf '')"
  [ -n "$base" ] || return 0
  local -a cands=()
  case "$base" in
    /*) cands+=("$base") ;;
    *)  cands+=("$BEDROCK_REPOS_DIR/$repo/$base") ;;
  esac
  [ -n "${BEDROCK_KEYS:-}" ] && cands+=("$BEDROCK_KEYS/$name")
  for cand in "${cands[@]}"; do
    if [ -f "$cand.pk8" ] && [ -f "$cand.x509.pem" ]; then
      printf '%s\t%s\n' "$cand.pk8" "$cand.x509.pem"
      return 0
    fi
    if [ -f "$cand.pk8" ] && [ -f "${cand}.x509" ]; then
      printf '%s\t%s\n' "$cand.pk8" "${cand}.x509"
      return 0
    fi
  done
  return 0
}

_apply_signing(){ # TREE -> 0 ok, 2 refused; sets _SIGNING_JSON
  local tree="$1" npkg i
  _SIGNING_JSON="null"
  npkg="$(jq '.packages | length' "$BEDROCK_TMP/plan.json")"
  local -A seen_key=()
  local platform_cert="" signed=0 checked=0
  i=0
  while [ "$i" -lt "$npkg" ]; do
    local pkg sign repo
    pkg="$(jq -r ".packages[$i].name" "$BEDROCK_TMP/plan.json")"
    sign="$(jq -r ".packages[$i].sign // \"\"" "$BEDROCK_TMP/plan.json")"
    repo="$(jq -r ".packages[$i].repo" "$BEDROCK_TMP/plan.json")"
    if [ -n "$sign" ]; then
      local pair pk8 cert
      pair="$(_signing_key "$repo" "$sign")"
      [ -n "$pair" ] || die2 "'$pkg' declares sign = \"$sign\", but repo '$repo' has no [signing].$sign key (expected a .pk8 and a .x509.pem, in the repo or in \$BEDROCK_KEYS)"
      pk8="${pair%%$'\t'*}"; cert="${pair##*$'\t'}"
      [ -f "$pk8" ] && [ -f "$cert" ] || die2 "signing key '$sign' for '$pkg' is incomplete: need $pk8 and $cert"
      local csha; csha="$(_cert_sha256 "$cert")"
      [ -n "$csha" ] || die2 "cannot read the signing certificate $cert (is openssl installed?)"
      [ "$sign" = platform ] && platform_cert="$csha"
      # the APKs this package places in the image
      local j ngrab gto gtype target
      ngrab="$(jq -r ".packages[$i].grabs | length" "$BEDROCK_TMP/plan.json")"
      j=0
      while [ "$j" -lt "$ngrab" ]; do
        gto="$(jq -r ".packages[$i].grabs[$j].to // \"\"" "$BEDROCK_TMP/plan.json")"
        gtype="$(jq -r ".packages[$i].grabs[$j].type // \"file\"" "$BEDROCK_TMP/plan.json")"
        j=$((j + 1))
        [ "$gtype" = tree ] && continue
        case "$gto" in *.apk) ;; *) continue ;; esac
        target="$tree$gto"
        [ -f "$target" ] || target="$tree/${gto#/system/}"
        [ -f "$target" ] || continue
        command -v apksigner >/dev/null 2>&1 \
          || die "package '$pkg' declares sign = \"$sign\" but apksigner is not installed (Android build-tools/cmdline-tools; it needs java)"
        local cur; cur="$(_apk_signers "$target")"
        if [ "$cur" = "$csha" ]; then
          info "already signed with $sign: $gto"
        else
          apksigner sign --key "$pk8" --cert "$cert" "$target" 2>/dev/null \
            || die "apksigner failed for $gto (package $pkg)"
          signed=$((signed + 1))
          note "signed with $sign: $gto"
        fi
      done
    fi
    i=$((i + 1))
  done
  [ "$platform_cert" != "" ] || return 0

  # does the key match the base's own platform cert?
  local fw="$tree/system/framework/framework-res.apk" sigrc=0
  if [ -f "$fw" ]; then
    local have=""
    have="$(_apk_signers "$fw")" || sigrc=$?
    if [ "$sigrc" = 0 ] && [ -n "$have" ]; then
      checked=1
      case "$have" in
        "$platform_cert") : ;;
        *) die2 "the [signing].platform certificate is NOT the platform cert of the base image. Anything signed with it gets no signature-level permissions (SystemUI's STATUS_BAR_SERVICE among them) and will fail at boot. Use the base's own platform key, or compose on a base you built with your key." ;;
      esac
    else
      warn "cannot read the platform cert from $fw: install apksigner to have the key/base match checked"
    fi
  else
    warn "no framework-res.apk in the image; the platform key could not be checked against the base"
  fi
  # A test-key base is a public key base: say so once, because the failure mode
  # is silent and people assume signature permissions are a boundary there.
  local tags
  tags="$(jq -r '.tags // ""' <<< "${_IDENTITY_JSON:-null}" 2>/dev/null || printf '')"
  if [ -z "$tags" ]; then
    local -a bp=(); local f
    while IFS= read -r f; do [ -n "$f" ] && bp+=("$f"); done < <(_build_props "$tree")
    tags="$(_prop_get_any ro.build.tags "${bp[@]:-/dev/null}")"
  fi
  if [ "$tags" = test-keys ]; then
    note "platform cert is a test key (ro.build.tags=test-keys): it is public by design, so signature permissions here are a convention, not a boundary"
  fi
  _SIGNING_JSON="$(jq -cn --arg c "$platform_cert" --argjson n "$signed" --argjson k "$checked" \
    '{platform_cert: $c, apks_signed: $n, base_checked: ($k == 1)}')"
  return 0
}

# ============================================================ privapp-permissions
# Privileged (signature|privileged) permissions are granted to a priv-app that
# is listed in etc/permissions/privapp-permissions-*.xml — no signature needed.
# bedrock emits that file for a package that declares what it needs, so a ROM
# author never has to hand-write XML, and refuses to leave the whitelist missing
# when the image enforces it (that is a boot loop, not a warning).
_apply_privapp(){ # TREE BASEREPO -> 0 ok, 2 refused; sets _PRIVAPP_JSON
  local tree="$1" base_repo="${2:-}" npkg i wrote=0 declared=""
  _PRIVAPP_JSON="null"
  npkg="$(jq '.packages | length' "$BEDROCK_TMP/plan.json")"
  local -a props=(); local f
  while IFS= read -r f; do [ -n "$f" ] && props+=("$f"); done < <(_build_props "$tree")
  local mode
  mode="$(_prop_get_any ro.control_privapp_permissions "${props[@]:-/dev/null}")"
  i=0
  while [ "$i" -lt "$npkg" ]; do
    local pkg priv
    pkg="$(jq -r ".packages[$i].name" "$BEDROCK_TMP/plan.json")"
    priv="$(jq -c ".packages[$i].privapp // null" "$BEDROCK_TMP/plan.json")"
    if [ "$priv" != null ] && [ "$priv" != "" ]; then
      local idir="$tree/system/etc/permissions"
      mkdir -p "$idir"
      local file="$idir/privapp-permissions-$(_slug "$pkg").xml"
      {
        printf '<?xml version="1.0" encoding="utf-8"?>\n'
        printf '<!-- generated by bedrock from %s: privapp_package + privapp_permissions -->\n' "$pkg"
        printf '<permissions>\n'
        printf '    <privapp-permissions package="%s">\n' "$(jq -r '.package' <<< "$priv")"
        jq -r '.permissions[]? | "        <permission name=\"" + . + "\"/>"' <<< "$priv"
        printf '    </privapp-permissions>\n'
        printf '</permissions>\n'
      } > "$file"
      wrote=$((wrote + 1))
      declared+="${declared:+,}$pkg"
      [ -n "$(jq -r '.package' <<< "$priv")" ] || die2 "'$pkg' declares privapp_permissions without privapp_package"
    elif [ "$(jq -r ".packages[$i].repo" "$BEDROCK_TMP/plan.json")" != "$base_repo" ]; then
      # Content that comes with the base already has the base's own
      # privapp-permissions XML; a package from another repo that drops an APK
      # into priv-app and says nothing is the author's own addition, and under
      # enforcement an unwhitelisted privileged permission is a boot loop.
      local j ngrab gto gtype
      ngrab="$(jq -r ".packages[$i].grabs | length" "$BEDROCK_TMP/plan.json")"
      j=0
      while [ "$j" -lt "$ngrab" ]; do
        gto="$(jq -r ".packages[$i].grabs[$j].to // \"\"" "$BEDROCK_TMP/plan.json")"
        gtype="$(jq -r ".packages[$i].grabs[$j].type // \"file\"" "$BEDROCK_TMP/plan.json")"
        j=$((j + 1))
        [ "$gtype" = tree ] && continue
        case "$gto" in
          */priv-app/*.apk)
            case "$mode" in
              enforce) die2 "'$pkg' puts $gto in priv-app without declaring privapp_package/privapp_permissions, and this image sets ro.control_privapp_permissions=enforce: the privileged permissions it uses would be denied and the app (or the boot) fails. Declare them, or drop the package." ;;
              *) warn "'$pkg' adds a priv-app ($gto) without a privapp_permissions declaration; its privileged permissions will not be whitelisted" ;;
            esac
            ;;
        esac
      done
    fi
    i=$((i + 1))
  done
  _PRIVAPP_JSON="$(jq -cn --argjson w "$wrote" --arg m "$mode" '{whitelists_written: $w, enforcement: (if $m == "" then "unspecified" else $m end)}')"
  return 0
}

# ================================================================ SELinux
# What is physically possible without an AOSP build: file_contexts,
# property_contexts and seapp_contexts are *text files on the device*, so a repo
# can ship fragments and they are honoured. What is not: new types, domains,
# allow rules, mac_permissions.xml — those need checkpolicy and source, so the
# fragments are validated against the image's own compiled policy (plat_sepolicy
# .cil, also plain text) and a fragment naming a type that does not exist is
# refused instead of boot-looping.
_context_types(){ # FILE -> newline list of selinux types referenced in the context field
  grep -o 'u:object_r:[A-Za-z0-9_]*' "$1" 2>/dev/null | sed 's/^u:object_r://' | LC_ALL=C sort -u
}

_cil_files(){ # TREE -> newline list of CIL policy files in the image
  find "$1/system" -maxdepth 5 -name '*sepolicy*.cil' -type f 2>/dev/null | LC_ALL=C sort
}

_apply_sepolicy(){ # TREE BASEREPO -> 0 ok, 2 refused
  local tree="$1" repo="$2" dir
  dir="$BEDROCK_REPOS_DIR/$repo/sepolicy"
  [ -d "$dir" ] || return 0
  local -a cils=(); local c
  while IFS= read -r c; do [ -n "$c" ] && cils+=("$c"); done < <(_cil_files "$tree")
  if [ ${#cils[@]} -eq 0 ]; then
    warn "repo ships sepolicy/ fragments but the image has no compiled policy (plat_sepolicy.cil); refusing to guess"
    return 0
  fi
  local kind target frag
  for kind in file_contexts property_contexts seapp_contexts; do
    frag="$dir/$kind"
    [ -f "$frag" ] || continue
    case "$kind" in
      file_contexts)    target="$tree/system/etc/selinux/plat_file_contexts" ;;
      property_contexts) target="$tree/system/etc/selinux/plat_property_contexts" ;;
      seapp_contexts)   target="$tree/system/etc/selinux/plat_seapp_contexts" ;;
    esac
    [ -f "$target" ] || die2 "repo ships sepolicy/$kind but the image has no $(basename "$target") to append it to"
    local t undef=""
    while IFS= read -r t; do
      [ -n "$t" ] || continue
      local found=0 cf
      for cf in "${cils[@]}"; do
        # CIL declares types as "(type name)" and types are also referenced in
        # block-qualified form; grep both
        if grep -qE "\(type ${t}\)|\(type ${t}\b" "$cf" 2>/dev/null; then found=1; break; fi
      done
      [ "$found" = 1 ] || undef+="${undef:+ }$t"
    done < <(_context_types "$frag")
    if [ -n "$undef" ]; then
      die2 "sepolicy/$kind references SELinux type(s) the image's compiled policy does not define: $undef. Adding a type means compiling policy, which a prebuilt base cannot do; use an existing type."
    fi
    printf '\n# --- added by bedrock from repo sepolicy/%s ---\n' "$kind" >> "$target"
    cat "$frag" >> "$target"
    note "sepolicy: appended $(basename "$frag") to $(basename "$target")"
  done
  return 0
}

# ----------------------------------------------------------- image assembly
# "capabilities=0x.." -> setcap's textual form ("cap_net_bind_service,cap_net_raw=ep").
# Android's fs_config stores the *permitted* set and marks it effective, which
# is exactly what setcap's =ep does. Names instead of numbers because setcap
# only accepts named capabilities.
_CAP_NAMES=(cap_chown cap_dac_override cap_dac_read_search cap_fowner cap_fsetid cap_kill cap_setgid cap_setuid cap_setpcap cap_linux_immutable cap_net_bind_service cap_net_broadcast cap_net_admin cap_net_raw cap_ipc_lock cap_ipc_owner cap_sys_module cap_sys_rawio cap_sys_chroot cap_sys_ptrace cap_sys_pacct cap_sys_admin cap_sys_boot cap_sys_nice cap_sys_resource cap_sys_time cap_sys_tty_config cap_mknod cap_lease cap_audit_write cap_audit_control cap_setfcap cap_mac_override cap_mac_admin cap_syslog cap_wake_alarm cap_block_suspend cap_audit_read cap_perfmon cap_bpf cap_checkpoint_restore)
_cap_to_text(){ # HEXMASK -> "cap_a,cap_b=ep" ("" when empty or unrepresentable)
  local mask="$1" out="" i bit
  [ -n "$mask" ] || return 0
  mask="${mask#0x}"; mask="${mask#0X}"
  [[ "$mask" =~ ^[0-9a-fA-F]+$ ]] || return 0
  # decimalize first: a padded hex mask like 0x000000c0 (what real GSIs carry
  # for run-as and friends) parses as bad OCTAL in ((...)), and every
  # capability was silently dropped
  mask=$((16#$mask))
  for i in "${!_CAP_NAMES[@]}"; do
    bit=$(( 1 << i ))
    if (( ( mask & bit ) != 0 )); then
      out+="${out:+,}${_CAP_NAMES[$i]}"
    fi
  done
  # bits beyond the named table (>= 41) would be silently dropped; say so
  if (( mask >= (1 << ${#_CAP_NAMES[@]}) )); then
    printf 'cap_mask_0x%x=ep' "$mask" 2>/dev/null || return 1
    return 0
  fi
  [ -n "$out" ] && printf '%s=ep' "$out"
  return 0
}

_apply_fs_config_to_tree(){ # FSC ROOT — runs *inside* fakeroot for the mke2fs path
  local fsc="$1" root="$2" path uid gid mode rest capstext
  local have_setcap=0
  command -v setcap >/dev/null 2>&1 && have_setcap=1 || true
  [ -f "$fsc" ] || return 0
  local caps_failed=0 caps_total=0
  while read -r path uid gid mode rest; do
    [ -n "$path" ] || continue
    case "$path" in \#*) continue ;; esac
    # fs_config paths are absolute (partition-relative); the staging tree is
    # the partition content, so strip the leading slash
    path="${path#/}"
    [ -n "$path" ] && { [ -e "$root/$path" ] || [ -L "$root/$path" ]; } || continue
    chown -h "$uid:$gid" "$root/$path" 2>/dev/null || true
    # chmod on a symlink would follow it; symlinks carry no mode in the image
    # (fs_config records 777 for them, which is what the fs reports anyway)
    [ -L "$root/$path" ] || chmod "$mode" "$root/$path" 2>/dev/null || true
    if [ -n "$rest" ] && [ "$have_setcap" = 1 ] && [ ! -L "$root/$path" ] && [ -f "$root/$path" ]; then
      capstext="$(_cap_to_text "${rest#capabilities=}")"
      if [ -n "$capstext" ]; then
        caps_total=$((caps_total + 1))
        if ! setcap "$capstext" "$root/$path" 2>/dev/null; then
          caps_failed=$((caps_failed + 1))
        fi
      fi
    fi
  done < "$fsc"
  # Setting security.capability needs CAP_SETFCAP in the initial user
  # namespace: present for root in most containers, absent for a plain
  # unprivileged build. A silent loss here ships binaries (run-as,
  # simpleperf_app_runner) without the GSI's capabilities.
  if [ "$caps_failed" -gt 0 ]; then
    printf 'bedrock: warning: %d of %d file capability set(s) could not be applied (setcap failed — unprivileged builds cannot write security.capability). Those files lose the source capabilities; run the build as root (or in a container) to preserve them.\n' \
      "$caps_failed" "$caps_total" >&2
  fi
}

# Match the SOURCE GSI's on-disk ext4 format, not the host mkfs's defaults.
# dumpe2fs -h on the pinned Android 13 arm64 GSI shows what it carries:
#   ext_attr dir_index filetype extent sparse_super large_file huge_file
#   uninit_bg dir_nlink extra_isize shared_blocks
# — no 64bit, no flex_bg, no metadata_csum, no resize_inode, no orphan_file,
# no metadata_csum_seed, no journal (AOSP's images have shipped this feature
# set for years). A modern distro mkfs.ext4 enables every one of those
# extras by default. Disabling them matters twice over:
#
#   a) orphan_file needs a kernel with orphan-file support (Linux 6.6) to
#      mount — a Treble device on 4.14/4.19/5.10/5.15 refuses the image
#      outright. The other extras are old enough for any Treble kernel, but
#      a device that demonstrably mounts the source GSI should meet *no*
#      on-disk feature it has never seen: bit-compatible metadata semantics
#      is the only compatibility guarantee a prebuilt composer can make.
#
#   b) resize2fs -M. With flex_bg + the auto-sized inode tables mkfs lays
#      down, calculate_minimum_resize_size() returns the CURRENT size and
#      resize2fs exits with "The filesystem is already N (4k) blocks long.
#      Nothing to do!" — rc 0, no shrink, nothing visible unless you look.
#      The image then ships at the sizing formula's ceiling (content*1.143
#      + 64 MiB) instead of the content minimum: ~25% larger than the source
#      GSI, comfortably over DSU's install budget on devices where the
#      source itself only just fits (gsid refuses an install unless
#      free(/data) > image + one full super partition; see docs/flasher.md).
#      Without flex_bg the same tree, same inodes, shrinks on the spot
#      (measured: 160123 -> 127898 blocks).
#
# Probe, never guess: older mke2fs rejects unknown -O entries outright, so
# fall back to the features the installed mke2fs does know (flex_bg/64bit/
# metadata_csum/resize_inode are 1.43-era; orphan_file/metadata_csum_seed are
# 1.47-era and only need disabling on mke2fs new enough to default them).
_mke2fs_dedup_flags(){ # -> prints mke2fs -O flags or ""
  local probe
  probe="$(mktemp -d)/probe.img"
  if mke2fs -q -F -t ext4 -b 1024 -O '^orphan_file,^metadata_csum_seed,^flex_bg,^64bit,^metadata_csum,^resize_inode' "$probe" 1024 >/dev/null 2>&1; then
    printf '%s' '-O ^orphan_file,^metadata_csum_seed,^flex_bg,^64bit,^metadata_csum,^resize_inode'
  elif mke2fs -q -F -t ext4 -b 1024 -O '^flex_bg,^64bit,^metadata_csum,^resize_inode' "$probe" 1024 >/dev/null 2>&1; then
    printf '%s' '-O ^flex_bg,^64bit,^metadata_csum,^resize_inode'
  fi
  rm -rf "$(dirname "$probe")" 2>/dev/null || true
}

_mke2fs_no_journal(){ # -> "-O ^has_journal" (Android system images carry no journal)
  printf '%s' '-O ^has_journal'
}

# Build an erofs image the way the ext4 path builds its own: fs_config
# (ownership, modes, capabilities) applied to the staging tree and the mkfs
# itself, both inside ONE fakeroot session — fakeroot's ownership database
# lives only for the session, so chowns in a first session are invisible to an
# mkfs.erofs run in a second one, and every inode would land owned by the
# build user instead of the GSI's root:shell etc. Used when the installed
# mkfs.erofs does not advertise --fs-config-file, which applies the same file
# natively.
_erofs_from_tree(){ # SRC OUT FS_CONFIG CONTEXTS
  local src="$1" out="$2" fsc="$3" ctx="$4"
  local helper="$BEDROCK_TMP/apply-fs-config-erofs.$$.sh"
  {
    printf '%s\n' '#!/usr/bin/env bash'
    declare -f _apply_fs_config_to_tree _cap_to_text
    printf '_CAP_NAMES=('
    printf '"%s" ' "${_CAP_NAMES[@]}"
    printf ')\n'
    printf 'set -e\n'
    if [ -n "$fsc" ] && [ -f "$fsc" ]; then
      printf '_apply_fs_config_to_tree %q %q\n' "$fsc" "$src"
    fi
    printf 'mkfs.erofs --quiet'
    if [ -n "$ctx" ]; then printf ' --file-contexts=%q' "$ctx"; fi
    printf ' %q.tmp %q\n' "$out" "$src"
  } > "$helper"
  fakeroot -- bash "$helper" || die "mkfs.erofs failed"
  rm -f "$helper"
  [ -s "${out}.tmp" ] || die "mkfs.erofs produced an empty image"
  mv -f "${out}.tmp" "$out"
  return 0
}

# mkfs.erofs grows features across releases, and SELinux support is a build
# option, so never hand it a flag it does not advertise — an unknown option is a
# hard error that aborts the whole build ("unrecognized option: --file-contexts").
# Probe once per feature and pass the flag only when it is present.
_erofs_supports(){ # FEATURE (e.g. file-contexts) -> 0 when the installed mkfs.erofs advertises --FEATURE
  local feat="$1" out
  out="$(mkfs.erofs --help 2>&1; printf '\n'; mkfs.erofs -h 2>&1)"
  printf '%s\n' "$out" | grep -q -- "--$feat"
}

# Build an ext4 image by populating it straight from the staging tree with the
# e2fsprogs tool named TOOL (mkfs.ext4 or mke2fs — the same back end).
#
# fs_config application (ownership, modes, file capabilities) and the mkfs
# itself MUST run in ONE fakeroot session: fakeroot's ownership database lives
# only for the session, so chowns done in a first session would be invisible
# to a mkfs running in a second one — every inode would land as the build
# user (or 0:0) instead of the GSI's root:shell etc. The tree's own SELinux
# xattrs (present only where the host allowed setting them) are copied by -d;
# the authoritative labels are applied to the image afterwards by _label_image.
_ext4_from_tree(){ # TOOL SRC OUT FS_CONFIG SPARSE [MAX-BYTES]
  local tool="$1" src="$2" out="$3" fsc="$4" sparse="$5" max_bytes="${6:-}"
  # size: content + ~15% slack + 64 MiB, in 4K blocks. The slack covers the
  # inode tables, the SELinux ea blocks and fsck working space, and keeps the
  # image AT OR BELOW the source GSI's footprint — that bound matters: the DSU
  # loader carves the dynamic partition from super's unallocated space, so an
  # image larger than the GSI the device demonstrably DSU-boots is an install
  # that silently fails or a boot that reverts to the original OS, and a
  # fixed-size system partition is an outright flash refusal. The old x1.5
  # estimate did exactly that (a composed image came out ~0.5 GiB larger than
  # the 1.77-GiB Android 13 arm64 GSI it was sliced from); x1.25 was still
  # flush against that bound on a full plan.
  local du_kb size_kb
  du_kb="$(du -sk "$src" | cut -f1)"
  size_kb=$(( du_kb + du_kb / 7 + 65536 ))
  # --max-size: a hard ceiling the user gave because the target refuses bigger
  # images (a DSU install is /data-backed and gsid refuses it unless
  # free(/data) > image + one full super partition; a fixed-size system
  # partition refuses the flash outright). An over-budget install fails
  # silently, presenting as "DSU boots the original OS". Clamp the slack down
  # when the budget demands it; refuse loudly when the content itself cannot
  # fit, with the levers that actually shrink content.
  if [ -n "$max_bytes" ]; then
    local max_kb=$(( max_bytes / 1024 ))
    local min_kb=$(( du_kb + du_kb / 20 + 16384 ))
    if [ "$max_kb" -lt "$min_kb" ]; then
      die "--max-size ${max_bytes} bytes cannot hold the content: the staging tree is ${du_kb} KiB and needs at least ~${min_kb} KiB. Shrink the content: build with --no-odex (AOT caches re-derive on first boot), --no-bundle (skip the /data APK bundle), or drop app packages from the plan."
    fi
    if [ "$size_kb" -gt "$max_kb" ]; then
      say "clamping image size to --max-size (${max_kb} KiB; the content-based estimate was ${size_kb} KiB)"
      size_kb=$max_kb
    fi
  fi
  local size_blocks=$(( size_kb / 4 ))
  local helper="$BEDROCK_TMP/apply-fs-config.$$.sh"
  local dedup
  dedup="$(_mke2fs_dedup_flags) $(_mke2fs_no_journal)"
  {
    printf '%s\n' '#!/usr/bin/env bash'
    declare -f _apply_fs_config_to_tree _cap_to_text
    printf '_CAP_NAMES=('
    printf '"%s" ' "${_CAP_NAMES[@]}"
    printf ')\n'
    printf 'set -e\n'
    if [ -n "$fsc" ] && [ -f "$fsc" ]; then
      printf '_apply_fs_config_to_tree "%s" "%s"\n' "$fsc" "$src"
    fi
    printf '%s -q -F -t ext4 -b 4096 %s -d "%s" "%s.tmp" %s\n' "$tool" "$dedup" "$src" "$out" "$size_blocks"
  } > "$helper"
  fakeroot -- bash "$helper" || die "$tool failed"
  rm -f "$helper"
  [ -s "${out}.tmp" ] || die "$tool produced an empty image"
  mv -f "${out}.tmp" "$out"
  if [ "$sparse" = 1 ]; then
    say "note: --sparse is only honoured by make_ext4fs; $tool writes a raw image"
  fi
  return 0
}

_build_image(){ # SRCDIR OUT FORMAT FS_CONFIG CONTEXTS [SPARSE] [EROFS-CONTEXTS] [MAX-BYTES]
  local src="$1" out="$2" fmt="$3" fsc="$4" ctx="$5" sparse="${6:-0}" ectx="${7:-}" max_bytes="${8:-}"
  _BUILT_FORMAT=""
  case "$fmt" in
    auto) fmt="ext4" ;;
    ext4|erofs) ;;
    *) die "unknown --format '$fmt' (ext4|erofs|auto)" ;;
  esac
  if [ "$fmt" = "ext4" ]; then
    # Preferred: mkfs.ext4 (e2fsprogs), populating straight from the staging
    # tree with -d. The tree already carries the SELinux xattrs and (under
    # fakeroot) the fs_config ownership/modes bedrock computed, and -d copies
    # them, so the image is correctly labeled without a make_ext4fs -S pass.
    if command -v mkfs.ext4 >/dev/null 2>&1; then
      if command -v fakeroot >/dev/null 2>&1; then
        say "building ext4 image with mkfs.ext4 -d"
        _ext4_from_tree mkfs.ext4 "$src" "$out" "$fsc" "$sparse" "$max_bytes"
        _BUILT_FORMAT="ext4"
        return 0
      fi
      warn "mkfs.ext4 found but ownership would be wrong without fakeroot; skipping"
    fi
    # Android's make_ext4fs: applies file_contexts (-S) and fs_config (-C)
    # natively and honours --sparse. Used when mkfs.ext4 is unavailable.
    if command -v make_ext4fs >/dev/null 2>&1; then
      say "building ext4 image with make_ext4fs"
      # -s makes an Android *sparse* image: fastboot accepts it, but nothing
      # that mount()s the file (verify, diff) can read it. Raw is the default.
      local -a args=( -T 0 -L system -a system )
      [ "$sparse" = 1 ] && args=( -s "${args[@]}" )
      if [ -n "$fsc" ] && [ -f "$fsc" ]; then args+=( -C "$fsc" ); fi
      if [ -n "$ctx" ]; then args+=( -S "$ctx" ); fi
      make_ext4fs "${args[@]}" "$out" "$src" || die "make_ext4fs failed"
      _BUILT_FORMAT="ext4"
      return 0
    fi
    # Last resort: mke2fs (same back end as mkfs.ext4) with -d.
    if command -v mke2fs >/dev/null 2>&1; then
      if command -v fakeroot >/dev/null 2>&1; then
        say "building ext4 image with mke2fs -d"
        _ext4_from_tree mke2fs "$src" "$out" "$fsc" "$sparse" "$max_bytes"
        _BUILT_FORMAT="ext4"
        return 0
      fi
      warn "mke2fs found but ownership would be wrong without fakeroot; skipping"
    fi
    die "no ext4 image builder available. Install mkfs.ext4 (+ fakeroot), or make_ext4fs, or use --format erofs with mkfs.erofs (erofs-utils)."
  fi
  # erofs
  if command -v mkfs.erofs >/dev/null 2>&1; then
    say "building erofs image with mkfs.erofs"
    note "erofs output needs a device kernel with EROFS support — a kernel that cannot mount erofs bootloops with this image no matter what bedrock puts in it (ext4 output has no such requirement)"
    # --file-contexts (SELinux) and --fs-config-file (ownership/mode/caps) are
    # both optional: --file-contexts needs erofs-utils built with SELinux, and
    # --fs-config-file arrived in 1.3. Passing either to a build that does not
    # advertise it is a hard error, so probe first. When --file-contexts is
    # unavailable the staging tree's own security.selinux xattrs (applied by
    # _label_and_fsconfig) are preserved by erofs instead.
    # $ectx (the augmented contexts file from _erofs_contexts) beats the plain
    # merged $ctx: mkfs.erofs discards the tree's own labels and labels by
    # rule matching only, so paths without a rule would land UNLABELED, and
    # paths whose source label came from rules the source image did not ship
    # would get the broad rule's label instead of the source's own.
    local erofs_ctx=""
    if [ -n "$ectx" ] && _erofs_supports file-contexts; then
      erofs_ctx="$ectx"
    elif [ -n "$ectx" ]; then
      warn "mkfs.erofs lacks --file-contexts (rebuild erofs-utils with SELinux support); relying on the staging tree's security.selinux xattrs"
    fi
    if [ -n "$fsc" ] && [ -f "$fsc" ] && _erofs_supports fs-config-file; then
      # native fs_config: mkfs.erofs applies ownership/mode/caps itself
      local -a eargs=( --quiet )
      [ -n "$erofs_ctx" ] && eargs+=( --file-contexts="$erofs_ctx" )
      eargs+=( --fs-config-file="$fsc" )
      mkfs.erofs "${eargs[@]}" "$out" "$src" || die "mkfs.erofs failed"
      _BUILT_FORMAT="erofs"
      return 0
    fi
    # no native fs_config (most distro erofs-utils ship without it): apply it
    # to the tree and build in the same fakeroot session. Without it every
    # inode lands owned by the build user — the GSI's root:shell, the 0:0
    # defaults, the root dir's own uid all lost, and the capabilities with
    # them — which `verify` refuses and no enforcing device should trust.
    if command -v fakeroot >/dev/null 2>&1; then
      _erofs_from_tree "$src" "$out" "$fsc" "$erofs_ctx"
      _BUILT_FORMAT="erofs"
      return 0
    fi
    die "no way to apply fs_config to an erofs image: mkfs.erofs lacks --fs-config-file and fakeroot is missing. Install fakeroot (or erofs-utils built with fs_config support); an image whose every inode is owned by the build user is not shippable."
  fi
  die "no erofs image builder available. Install erofs-utils (mkfs.erofs)."
}

# ------------------------------------------------------- labeling the image
# Label every inode of the built ext4 image with debugfs ea_set — no mount, no
# root, one process. Labels come, in order:
#   1. what the grabber declared (read straight out of the source image's
#      inodes: the composed image is labeled exactly like the GSI it was
#      sliced from), then
#   2. matchpathcon against the image's own merged file_contexts (for files
#      bedrock added itself), then
#   3. the system_file default.
# This is what makes an unprivileged build bootable on an enforcing device:
# without it every inode is unlabeled and init cannot even exec itself.
# Values are written with debugfs's \000 escape so the xattr carries the
# trailing NUL exactly the way AOSP's image builders (e2fsdroid, make_ext4fs)
# and the source GSI store it — security.selinux is a C string on disk. The
# kernel's security_context_to_sid_core() is length-aware and would parse a
# NUL-less value too, but byte-matching the source leaves nothing to chance
# on kernels and userspace that assume the terminator (and `verify` checks
# it, so a regression cannot ship silently).
_label_image(){ # IMG LAYOUT TREE FSC DECLCTX
  local img="$1" layout="$2" tree="$3" fsc="$4" declctx="$5"
  local -A DCTX=()
  local p c
  if [ -f "$declctx" ]; then
    while IFS=$'\t' read -r p c; do
      [ -n "$p" ] && [ -n "$c" ] && DCTX["$p"]="$c"
    done < "$declctx"
  fi
  # sparse images (make_ext4fs --sparse) are not debugfs-readable; that path
  # labels via -S already
  local magic
  magic="$(dd if="$img" bs=4 count=1 2>/dev/null | od -An -tx1 | tr -d ' \n')"
  if [ "$magic" = "3aff26ed" ]; then
    say "image is sparse (make_ext4fs --sparse): labels came from -S, no debugfs relabeling"
    return 0
  fi
  if ! command -v debugfs >/dev/null 2>&1; then
    warn "debugfs not found: cannot label the built image"
    warn "unlabeled images fail to boot on enforcing devices — install e2fsprogs"
    return 1
  fi
  # merged contexts for the matchpathcon fallback
  local ctxfile="" cf have_matchpathcon=0
  command -v matchpathcon >/dev/null 2>&1 && have_matchpathcon=1 || true
  if [ "$have_matchpathcon" = 1 ]; then
    ctxfile="$BEDROCK_TMP/label-contexts.$$"
    : > "$ctxfile"
    while IFS= read -r cf; do
      [ -n "$cf" ] && cat "$cf" >> "$ctxfile"
    done < <(_fs_context_files "$tree")
    [ -s "$ctxfile" ] || { rm -f "$ctxfile"; ctxfile=""; }
  fi
  local script="$BEDROCK_TMP/label.$$.debugfs"
  local labeled=0 defaulted=0
  {
    # the partition root itself: rootfs on a device-root image (what the GSI
    # carries), and declared via the root-layer grab's "." entry
    if [ "$layout" = "device-root" ]; then
      c="${DCTX[.]:-u:object_r:rootfs:s0}"
      printf 'ea_set "/" security.selinux "%s\\000"\n' "$c"
    fi
    while read -r p uid gid mode rest; do
      [ -n "$p" ] || continue
      case "$p" in \#*) continue ;; esac
      [ "$p" != "." ] || continue
      # declared keys are tree-relative ("system/bin/init"); fs_config paths are
      # partition-relative ("/system/bin/init") — same file, two spellings
      c="${DCTX[$p]:-}"
      [ -n "$c" ] || c="${DCTX[${p#/}]:-}"
      if [ -z "$c" ] && [ -n "$ctxfile" ]; then
        # the path as the device sees it at runtime: /system/... on both layouts
        # (_matchpathcon_lookup: -n prints the context alone; the old
        # `awk '{print $2}'` always read "" out of it)
        if [ "$layout" = "device-root" ]; then
          c="$(_matchpathcon_lookup "$ctxfile" "$p")"
        else
          c="$(_matchpathcon_lookup "$ctxfile" "/system${p#/}")"
        fi
      fi
      if [ -z "$c" ]; then
        c="u:object_r:system_file:s0"
        defaulted=$((defaulted + 1))
      fi
      printf 'ea_set "%s" security.selinux "%s\\000"\n' "$p" "$c"
      labeled=$((labeled + 1))
    done < "$fsc"
  } > "$script"
  if [ "$labeled" = 0 ]; then
    rm -f "$script" "$ctxfile"
    warn "no fs_config entries: nothing to label"
    return 0
  fi
  local out
  if out="$(debugfs -w -f "$script" "$img" 2>&1)"; then
    # debugfs exits 0 and keeps processing even when an individual ea_set fails
    # (an unreadable image, an inode without ea space, a race with the fsck
    # clean-up): the return code alone cannot be trusted. Anything in the output
    # that is not the echoed command itself is a per-command failure — count it,
    # sample it, and say what it means for the device.
    local errs=0 line
    while IFS= read -r line; do
      case "$line" in
        "debugfs: ea_set "*|"debugfs "[0-9]*.[0-9]*" ("*|"") ;;
        *) errs=$((errs + 1)) ;;
      esac
    done <<< "$out"
    if [ "$errs" -gt 0 ]; then
      warn "debugfs relabeling reported $errs problem(s) the exit code did not:"
      printf '%s\n' "$out" | grep -v '^debugfs: ea_set ' | grep -v '^debugfs: *$' | grep -v '^debugfs [0-9]' | grep -v '^$' | head -5 >&2 || true
      warn "a partly unlabeled image will not boot on an enforcing device — check those paths"
    fi
    say "labeled $labeled path(s) in the image (debugfs ea_set; $defaulted defaulted to system_file)"
  else
    warn "debugfs labeling reported errors:"
    printf '%s\n' "$out" | grep -v '^debugfs: ' | grep -v '^$' | head -5 >&2 || true
    warn "an unlabeled image will not boot on an enforcing device"
    rm -f "$script" "$ctxfile"
    return 1
  fi
  rm -f "$script" "$ctxfile"
  return 0
}

# ------------------------------------------------ AVB hashtree footer (DSU)
# Every GSI worth the name carries one, and for DSU it is not optional.
# A DSU boot never touches the device's vbmeta — the user is right about
# that — but first-stage init mounts the DSU system image as a *standalone*
# AVB image: TransformFstabForDsu (fs_mgr_fstab.cpp) gives the DSU fstab
# entry avb_keys=/avb, and FirstStageMountVBootV2::SetUpDmVerity then loads
# the vbmeta from the image's OWN footer (AvbHandle::LoadAndVerifyVbmeta on
# the standalone path). An image without a footer fails that load with
# "Failed to load offline vbmeta for /system", the /system mount is refused,
# init panics — three boot attempts later the DSU session is abandoned and
# the original OS boots. From the outside that reads as exactly "the image
# does not boot", with no message anywhere saying why, and it is why content
# fixes never moved the needle: the image was never mounted at all.
#
# The footer is produced by tools/bedrock-avb — a single freestanding C
# file (no libc, no OpenSSL, no python: raw syscalls and its own RSA/SHA256,
# the public AOSP AVB test key embedded) whose output is byte-identical to
# AOSP's python avbtool for the same inputs. That is deliberate: it must run
# on a PC with nothing but a C compiler, and inside a composed image, where
# Android has neither python nor a compiler. The key is the public test pair
# from external/avb/test/data/testkey_rsa2048.pem (exponent 65537 — libavb
# hardcodes it, so any other test key silently produces unbootable images):
# an unlocked device accepts an unknown key on the standalone path
# (fs_avb.cpp: allow_verification_error) and sets up dm-verity from the
# image's own descriptor, which is self-consistent by construction. A locked
# device only accepts the vendor's own key, so no unsigned composer can
# DSU-boot there — that is by design, not fixable here. Direct flashing keeps
# the alternative: the shipped vbmeta flashed with
# --disable-verity --disable-verification (bedrock-flash does), which makes
# first-stage init skip standalone verification entirely.
_avb_tool_path(){ # -> prints the path to a bedrock-avb binary, or ""
  # 1. on PATH (user-compiled, like bedrock-dedup)
  command -v bedrock-avb >/dev/null 2>&1 && { command -v bedrock-avb; return 0; }
  local script_dir d
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)" || script_dir=""
  # 2. a checkout or a synced repo next to this script
  for d in "$script_dir/../tools" "$BEDROCK_REPOS_DIR"/*/tools; do
    [ -x "$d/bedrock-avb" ] && { printf '%s\n' "$d/bedrock-avb"; return 0; }
  done
  # 3. inside a composed image (the bedrock-avb package ships it there, for
  #    on-device builds; Android has no python and no compiler, so a prebuilt
  #    arm64 binary is the only thing that can run there)
  [ -x "/system/etc/bedrock/tools/bedrock-avb" ] && { printf '%s\n' "/system/etc/bedrock/tools/bedrock-avb"; return 0; }
  # 4. one auto-built by an earlier run (see below)
  [ -x "$BEDROCK_HOME/tools/bedrock-avb" ] && { printf '%s\n' "$BEDROCK_HOME/tools/bedrock-avb"; return 0; }
  # 5. build it from source (one freestanding C file, no dependencies: no
  #    libc, no OpenSSL — the AOSP test key is embedded). Cached in
  #    $BEDROCK_HOME/tools so a checkout without a compiler still works
  #    afterwards.
  for d in "$script_dir/../tools" "$BEDROCK_REPOS_DIR"/*/tools; do
    if [ -f "$d/bedrock-avb.c" ] && command -v cc >/dev/null 2>&1; then
      mkdir -p "$BEDROCK_HOME/tools" 2>/dev/null || return 0
      if cc -O2 -static -nostdlib -no-pie -ffreestanding -fno-stack-protector \
           -fno-builtin -o "$BEDROCK_HOME/tools/bedrock-avb" "$d/bedrock-avb.c" 2>/dev/null; then
        say "built $BEDROCK_HOME/tools/bedrock-avb from $d/bedrock-avb.c (no dependencies)"
        printf '%s\n' "$BEDROCK_HOME/tools/bedrock-avb"
        return 0
      fi
      warn "could not compile bedrock-avb.c (is the C compiler sane?)"
      return 0
    fi
  done
  return 0
}

_avb_footer(){ # IMG TREE -> 0 ok, 1 skipped (tooling missing), 2 tool failed
  local img="$1" tree="$2"
  local avbtool; avbtool="$(_avb_tool_path)"
  if [ -z "$avbtool" ]; then
    warn "bedrock-avb not found: the image ships WITHOUT an AVB hashtree footer"
    warn "  it builds from tools/bedrock-avb.c with 'make -C tools' (or any C compiler;"
    warn "  the build does that automatically when one is available). The bedrock-avb"
    warn "  package ships a prebuilt into images for on-device builds."
    return 1
  fi
  # The build props travel into the vbmeta the way AOSP's do; the SPL prop is
  # what the standalone-image rollback check compares against the running
  # system. GSI system/build.prop often carries these only under the
  # partition-namespaced ro.system.build.* keys (the source GSI's own footer
  # carries all three), so fall back to the namespaced key instead of
  # dropping the prop. (The rollback *index* the source footer carries is
  # deliberately not mirrored: userspace standalone verification never reads
  # it — fs_avb.cpp's read_rollback_index is a no-op returning 0.)
  local -a props=() bps=()
  local f v
  while IFS= read -r f; do [ -n "$f" ] && bps+=("$f"); done < <(_build_props "$tree")
  if [ ${#bps[@]} -gt 0 ]; then
    v="$(_prop_get_any ro.build.version.release "${bps[@]}")"
    [ -z "$v" ] && v="$(_prop_get_any ro.system.build.version.release "${bps[@]}")"
    [ -n "$v" ] && props+=(--prop "com.android.build.system.os_version:$v")
    v="$(_prop_get_any ro.build.fingerprint "${bps[@]}")"
    [ -z "$v" ] && v="$(_prop_get_any ro.system.build.fingerprint "${bps[@]}")"
    [ -n "$v" ] && props+=(--prop "com.android.build.system.fingerprint:$v")
    v="$(_prop_get_any ro.build.version.security_patch "${bps[@]}")"
    [ -z "$v" ] && v="$(_prop_get_any ro.system.build.version.security_patch "${bps[@]}")"
    [ -n "$v" ] && props+=(--prop "com.android.build.system.security_patch:$v")
  fi
  local fsz rc=0
  fsz="$(stat -c %s "$img")"
  # the tool is idempotent (an existing footer is erased first) and sizes the
  # result itself — no partition-size estimate, no retry loop
  "$avbtool" sign --image "$img" ${props[@]+"${props[@]}"} || rc=$?
  if [ "$rc" = 0 ]; then
    say "AVB hashtree footer: $fsz -> $(stat -c %s "$img") bytes — DSU mounts the image as a standalone AVB image"
    return 0
  fi
  warn "bedrock-avb sign failed (rc=$rc): the image ships WITHOUT an AVB hashtree footer"
  warn "  DSU cannot boot a footer-less image on a stock device; direct flash with the"
  warn "  shipped vbmeta (--disable-verity) still works"
  return 2
}

# =================================================================== verify
_MOUNT_TMP=""          # temp raw copy when the image was sparse
_MOUNT_RO="ext4"       # erofs | ext4, so cleanup knows what it mounted
_unmount_image(){ # MNTDIR
  local mnt="$1"
  (fusermount3 -u "$mnt" 2>/dev/null || fusermount -u "$mnt" 2>/dev/null || umount "$mnt" 2>/dev/null) || true
}
_mount_image(){ # IMG MNTDIR -> 0 when mounted (read-only)
  # Accepts raw ext4, Android sparse ext4 (simg2img first) and erofs
  # (erofsfuse) — a build can legitimately produce any of the three, and a
  # verifier that only understands raw ext4 silently rejects the others.
  local img="$1" mnt="$2" magic emagic
  _MOUNT_TMP=""
  mkdir -p "$mnt"
  magic="$(head -c4 "$img" | od -An -tx1 | tr -d ' \n')"
  if [ "$magic" = "3aff26ed" ]; then
    command -v simg2img >/dev/null 2>&1 || return 2
    _MOUNT_TMP="$(mktemp /tmp/bedrock-raw.XXXXXX)"
    simg2img "$img" "$_MOUNT_TMP" || { rm -f "$_MOUNT_TMP"; _MOUNT_TMP=""; return 1; }
    img="$_MOUNT_TMP"
  fi
  emagic="$(dd if="$img" bs=1 skip=1024 count=4 2>/dev/null | od -An -tx1 | tr -d ' \n')"
  if [ "$emagic" = "e2e1f5e0" ]; then
    _MOUNT_RO="erofs"
    command -v erofsfuse >/dev/null 2>&1 || return 2
    erofsfuse "$img" "$mnt" >/dev/null 2>&1 || return 1
  else
    _MOUNT_RO="ext4"
    command -v fuse2fs >/dev/null 2>&1 || return 2
    fuse2fs -o ro "$img" "$mnt" >/dev/null 2>&1 || return 1
  fi
  if [ -z "$(ls -A "$mnt" 2>/dev/null)" ]; then
    _unmount_image "$mnt"
    return 1
  fi
  return 0
}
_mount_failed_msg(){ # RC IMG
  local rc="$1" img="$2"
  case "$rc" in
    2) if [ "$_MOUNT_RO" = "erofs" ]; then
         printf 'need erofsfuse (erofs-utils) to inspect %s' "$img"
       elif [ "$_MOUNT_TMP" != "" ]; then
         printf 'need simg2img (android-sdk-libsparse-utils) or fuse2fs to inspect %s' "$img"
       else
         printf 'need fuse2fs (e2fsprogs-fuse) to inspect %s' "$img"
       fi ;;
    *) printf 'could not mount %s (corrupt image, or missing fuse2fs/erofsfuse)' "$img" ;;
  esac
}

cmd_verify(){
  local img="${1:?usage: bedrock verify FILE.img}"
  [ -f "$img" ] || die "image not found: $img"
  local mnt
  mnt="$(mktemp -d /tmp/bedrock-verify.XXXXXX)"
  local fail=0
  local rc=0
  _mount_image "$img" "$mnt" || rc=$?
  if [ "$rc" != 0 ]; then
    rm -rf "$mnt"
    die "cannot verify '$img': $(_mount_failed_msg "$rc" "$img")" "$EX_VERIFY"
  fi
  trap '_unmount_image "$mnt"; rm -rf "$mnt" 2>/dev/null; [ -z "${_MOUNT_TMP:-}" ] || rm -f "$_MOUNT_TMP"' EXIT

  # layout: a device-root image (what a device-root GSI composes into) has the
  # system tree under system/ beside the boot layer (init, compat symlinks,
  # apex, linkerconfig); a content-at-root image IS the system tree. SYSROOT is
  # where the system tree lives; ROOTD is what the boot chain sees as the
  # partition root.
  local ROOTD="$mnt" SYSROOT="$mnt" DEVROOT=0
  if [ -d "$mnt/system/bin" ] && [ -e "$mnt/system/bin/init" ]; then
    DEVROOT=1; SYSROOT="$mnt/system"
    say "layout: device-root image (system tree under /system, boot layer at the partition root)"
  elif [ -d "$mnt/system/bin" ]; then
    SYSROOT="$mnt/system"
  fi
  if [ "$DEVROOT" = 1 ]; then
    [ -e "$mnt/init" ] || [ -L "$mnt/init" ] || { fail=1; warn "layout: /init missing from the partition root (first-stage init has nothing to exec)"; }
    [ -d "$mnt/apex" ] || warn "layout: no /apex mount point at the partition root (apexd has nowhere to activate modules)"
    [ -d "$mnt/linkerconfig" ] || warn "layout: no /linkerconfig directory at the partition root (unusual for Android 10+)"
  fi

  local checks=() skipped=()
  local missing=0 f label
  # --- labels: present, and resolvable from the image's *own* context files
  local -A EXPECT=()
  local have_matchpathcon=0 ctxfile="" plist pout
  command -v matchpathcon >/dev/null 2>&1 && have_matchpathcon=1 || true
  if [ "$have_matchpathcon" = 1 ]; then
    local c
    ctxfile="$(mktemp)"; : > "$ctxfile"
    for c in "$SYSROOT/etc/selinux/plat_file_contexts" \
             "$SYSROOT/system_ext/etc/selinux/system_ext_file_contexts" \
             "$SYSROOT/product/etc/selinux/product_file_contexts"; do
      [ -f "$c" ] && cat "$c" >> "$ctxfile"
    done
    if [ -s "$ctxfile" ]; then
      plist="$(mktemp)"; pout="$(mktemp)"
      while IFS= read -r f; do
        [ -n "$f" ] || continue
        # the path as the device sees it at runtime: /system/... on both layouts
        if [ "$DEVROOT" = 1 ]; then
          printf '%s\n' "${f#"$mnt"}"
        else
          printf '/system/%s\n' "${f#"$ROOTD"/}"
        fi
      done < <(find "$mnt" -mindepth 1 -type f) > "$plist"
      # WITHOUT -n: every line then carries its path ("<path>\t<context>").
      # With -n matchpathcon prints the bare context, which the two-column
      # parse below reads as f=<context>, label="" — the EXPECT map ended up
      # empty on every host and "wrong label" could never fire.
      xargs -a "$plist" -n 150 matchpathcon -f "$ctxfile" 2>/dev/null > "$pout" || true
      # matchpathcon prints "<path>\t<context>"; "<<none>>" is its no-match marker
      while IFS=$'\t' read -r f label; do
        [ -n "${label:-}" ] || continue
        case "$label" in "<<none>>") continue ;; esac
        EXPECT["$f"]="$label"
      done < "$pout"
      rm -f "$plist" "$pout"
    else
      rm -f "$ctxfile"; ctxfile=""
    fi
  fi
  local badlabel=0 nonul=0 vtmp
  vtmp="$(mktemp)"
  if command -v getfattr >/dev/null 2>&1; then
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      local got ipath
      getfattr -n security.selinux --only-values "$f" >"$vtmp" 2>/dev/null || true
      got="$(tr -d '\n' <"$vtmp")"
      if [ -z "$got" ]; then
        missing=$((missing + 1))
        if [ "$missing" -le 10 ]; then warn "no SELinux label: ${f#"$mnt"}"; fi
        continue
      fi
      # security.selinux is a C string on disk: AOSP's image builders and the
      # source GSI both store the context NUL-terminated. Bash command
      # substitution strips NUL bytes (so `got` above can never see it), hence
      # this check on the raw tail of the value. The kernel tolerates a
      # NUL-less value, but matching AOSP exactly is the guarantee a composed
      # image wants — and without this check, the difference is invisible to
      # every other comparison in this verify pass.
      if [ "$(tail -c1 "$vtmp" 2>/dev/null | od -An -tx1 | tr -d ' \n')" != "00" ]; then
        nonul=$((nonul + 1))
        if [ "$nonul" -le 10 ]; then warn "SELinux label not NUL-terminated (AOSP stores contexts with a trailing NUL): ${f#"$mnt"}"; fi
      fi
      if [ "$DEVROOT" = 1 ]; then
        ipath="${f#"$mnt"}"
      else
        ipath="/system/${f#"$ROOTD"/}"
      fi
      if [ -n "${EXPECT[$ipath]:-}" ] && [ "${EXPECT[$ipath]}" != "$got" ]; then
        badlabel=$((badlabel + 1))
        if [ "$badlabel" -le 10 ]; then warn "wrong label: $ipath is $got, the image's file_contexts says ${EXPECT[$ipath]}"; fi
      fi
    done < <(find "$mnt" -mindepth 1 -type f)
    rm -f "$vtmp"
    if [ "$missing" -gt 0 ]; then fail=1; warn "$missing file(s) lack a security.selinux label"; fi
    if [ "$nonul" -gt 0 ]; then
      fail=1; warn "$nonul label(s) are not NUL-terminated — the kernel parses them, but AOSP, the source GSI and anything assuming a C string do not have to"
    fi
    if [ "$badlabel" -gt 0 ]; then
      fail=1; warn "$badlabel file(s) carry a label their own file_contexts does not assign"
    fi
    checks+=("labels(${#EXPECT[@]} resolvable)")
    [ -n "$ctxfile" ] && rm -f "$ctxfile"
    [ "$have_matchpathcon" = 1 ] || skipped+=("label-resolution(no matchpathcon)")
  else
    warn "getfattr missing: SELinux label check skipped"
    skipped+=("labels(no getfattr)")
  fi

  # layout: the files the boot chain needs before anything else can run
  local d
  for d in bin etc framework; do
    if [ ! -e "$SYSROOT/$d" ] && [ ! -L "$SYSROOT/$d" ]; then
      fail=1; warn "layout: '$d' missing from the system tree"
    fi
  done
  [ -e "$SYSROOT/bin/init" ] || { fail=1; warn "layout: /system/bin/init missing (second-stage init has nothing to exec)"; }
  [ -d "$SYSROOT/etc/selinux" ] || { warn "layout: /system/etc/selinux missing (unusual)"; }
  # build.prop and init.rc are not optional: without build.prop init has no
  # ro.* properties (zygote never starts), without init.rc every service is gone.
  if [ ! -s "$SYSROOT/build.prop" ] && [ ! -s "$SYSROOT/etc/build.prop" ]; then
    fail=1; warn "bootability: build.prop missing from the system tree (no system properties at boot)"
  fi
  if [ ! -s "$SYSROOT/init.rc" ] && [ ! -s "$SYSROOT/etc/init/hw/init.rc" ]; then
    fail=1; warn "bootability: init.rc missing (init has no service definitions)"
  fi
  if [ ! -d "$SYSROOT/apex" ]; then
    warn "layout: no /system/apex directory (expected on Android 10+)"
  fi
  # the AVB hashtree footer every GSI carries: first-stage init mounts a DSU
  # system image as a standalone AVB image and refuses one without a footer
  # (see _avb_footer in the build for the full chain). The footer's magic sits
  # at the start of the last 64 bytes of the file. On-device builds produce
  # one when the bedrock-avb package's prebuilt is in the image; without it
  # their direct-flash path does not need one, so that case reports as
  # skipped instead of failed.
  if [ "$(tail -c 64 "$img" 2>/dev/null | head -c 4)" = "AVBf" ]; then
    checks+=("avb-footer")
  elif [ "${_on_device:-0}" = 1 ]; then
    skipped+=("avb-footer(no bedrock-avb in the image — direct-flash only; select the bedrock-avb package or add the footer on a PC to DSU-boot this image)")
  else
    fail=1; warn "bootability: no AVB hashtree footer — DSU cannot mount this image (a stock-vbmeta device refuses it; only a direct flash with a --disable-verity vbmeta can boot it)"
  fi
  # the UI is what makes an image usable, not just bootable
  if ! find "$SYSROOT" -maxdepth 4 -type d \( -name 'SystemUI' -o -name 'SystemUI*' \) 2>/dev/null | grep -q .; then
    warn "usable: no SystemUI in the image (install aosp-ui@N for a status bar, launcher and settings)"
  fi

  # --- fs_config: the image must match what the build said it intended
  local meta="${img}.bedrock-meta.json"
  local fscf=""
  for f in "${img}.bedrock-fs_config" "$(dirname "$img")/fs_config" "$(dirname "$img")/system.img.bedrock-fs_config"; do
    [ -f "$f" ] && { fscf="$f"; break; }
  done
  if [ -z "$fscf" ]; then
    skipped+=("fs_config(no .bedrock-fs_config next to the image)")
  else
    local no_owner=0 mperm=0 mown=0 mseen=0
    # a fuse mount presents every file as the mounting user, so uid/gid can
    # only be compared against the image when we can actually read them
    [ "$(id -u)" = 0 ] || no_owner=1
    while read -r f uid gid mode rest; do
      [ -n "$f" ] || continue
      case "$f" in \#*) continue ;; esac
      # fs_config paths are absolute (partition-relative); older builds wrote
      # them system-tree-relative, which lands on the same file. -L beside -e:
      # absolute symlinks dangle under a non-root fuse mount (their targets
      # resolve against the HOST root, not the mount), and test(1) calls -e
      # false for them — they are in the image just the same.
      if [ ! -e "$mnt/${f#/}" ] && [ ! -L "$mnt/${f#/}" ]; then
        mperm=$((mperm + 1)); [ "$mperm" -le 5 ] && warn "fs_config: $f is in fs_config but not in the image"
        continue
      fi
      mseen=$((mseen + 1))
      local got
      if [ -L "$mnt/${f#/}" ]; then
        # fs_config records 777 for symlinks (what the image stores — see
        # _label_and_fsconfig); the source's spelling is irrelevant
        if ! [[ "$mode" =~ ^[0-7]{1,4}$ ]] || [ "$((8#$mode))" -ne 511 ]; then
          mperm=$((mperm + 1))
        fi
        continue
      fi
      got="$(stat -c '%a' "$mnt/${f#/}" 2>/dev/null || printf '')"
      # fs_config spells modes the way the source did (0755 — a leading zero);
      # stat drops it (755). Compare numerically, not as strings; a foreign
      # fs_config with a non-octal mode falls back to the string compare.
      if [[ "$mode" =~ ^[0-7]{1,4}$ ]] && [[ "$got" =~ ^[0-7]{1,4}$ ]]; then
        if [ "$((8#$got))" != "$((8#$mode))" ]; then
          mperm=$((mperm + 1))
          [ "$mperm" -le 5 ] && warn "fs_config: $f is mode $got, build said $mode"
        fi
      elif [ "$got" != "$mode" ]; then
        mperm=$((mperm + 1))
        [ "$mperm" -le 5 ] && warn "fs_config: $f is mode $got, build said $mode"
      fi
      if [ "$no_owner" = 0 ]; then
        local gw
        gw="$(stat -c '%u %g' "$mnt/${f#/}" 2>/dev/null || printf '')"
        if [ "$gw" != "$uid $gid" ]; then
          mown=$((mown + 1))
          [ "$mown" -le 5 ] && warn "fs_config: $f is $gw, build said $uid $gid"
        fi
      fi
    done < "$fscf"
    if [ "$mperm" -gt 0 ]; then fail=1; warn "$mperm path(s) differ from the recorded fs_config in mode (or are missing)"; fi
    if [ "$mown" -gt 0 ]; then fail=1; warn "$mown path(s) differ from the recorded fs_config in ownership"; fi
    checks+=("fs_config($mseen paths)")
    [ "$(id -u)" = 0 ] || skipped+=("fs_config-ownership(needs root to read uid/gid from the image)")
  fi

  # --- identity: one fingerprint, and it describes this Android version
  local -a bprops=()
  while IFS= read -r f; do [ -n "$f" ] && bprops+=("$f"); done \
    < <(find "$SYSROOT" -maxdepth 3 -name build.prop -type f 2>/dev/null | LC_ALL=C sort)
  if [ ${#bprops[@]} -gt 0 ]; then
    local fp0="" rel="" fpx
    fp0="$(sed -n 's/^ro.build.fingerprint=//p' "${bprops[0]}" | tail -n1)"
    rel="$(sed -n 's/^ro.build.version.release=//p' "${bprops[0]}" | tail -n1)"
    if [ -n "$fp0" ]; then
      for f in "${bprops[@]}"; do
        fpx="$(sed -n 's/^ro.build.fingerprint=//p' "$f" | tail -n1)"
        [ -n "$fpx" ] && [ "$fpx" != "$fp0" ] && { fail=1; warn "identity: ${f#"$SYSROOT"} says $fpx, ${bprops[0]#"$SYSROOT"} says $fp0"; }
        case "$fp0" in
          *:*/*:*) ;;
          *) fail=1; warn "identity: ro.build.fingerprint '$fp0' is not brand/product/device:release/id/inc:type/tags" ;;
        esac
      done
      checks+=("identity")
    fi
    if [ -f "$meta" ]; then
      local mrel; mrel="$(jq -r '.android_version // ""' "$meta" 2>/dev/null || printf '')"
      if [ -n "$mrel" ] && [ "$mrel" != none ] && [ -n "$rel" ] && [ "$mrel" != "$rel" ]; then
        fail=1; warn "identity: build.prop says Android $rel, the build metadata says $mrel"
      fi
    fi
  fi

  _unmount_image "$mnt"
  rm -rf "$mnt" 2>/dev/null || true
  [ -z "${_MOUNT_TMP:-}" ] || rm -f "$_MOUNT_TMP"
  trap - EXIT
  local summary
  summary="ran: ${checks[*]:-none}"
  [ ${#skipped[@]} -gt 0 ] && summary="$summary; skipped: ${skipped[*]}"
  if [ "$fail" = 0 ]; then
    say "verify OK: $img"
    say "  $summary"
    [ "${JSON_OUT:-0}" = 1 ] && printf '{"ok":true,"image":"%s","checks":%s,"skipped":%s}\n' \
      "$img" "$(printf '%s' "${checks[*]:-}" | jq -Rc 'split(" ")|map(select(.!=""))')" \
      "$(printf '%s' "${skipped[*]:-}" | jq -Rc 'split(" ")|map(select(.!=""))')"
    return 0
  fi
  die "verification FAILED for $img ($summary)" "$EX_VERIFY"
}

# ===================================================================== diff
cmd_diff(){
  [ $# -ge 2 ] || die "usage: bedrock diff A.img B.img"
  local a="$1" b="$2"
  local ma mb
  ma="$(mktemp -d /tmp/bedrock-diff-a.XXXXXX)"
  mb="$(mktemp -d /tmp/bedrock-diff-b.XXXXXX)"
  local rca=0 rcb=0 tmpa="" tmpb=""
  _mount_image "$a" "$ma" || rca=$?; tmpa="$_MOUNT_TMP"
  _mount_image "$b" "$mb" || rcb=$?; tmpb="$_MOUNT_TMP"
  if [ "$rca" != 0 ] || [ "$rcb" != 0 ]; then
    [ "$rca" = 0 ] && _unmount_image "$ma"
    [ "$rcb" = 0 ] && _unmount_image "$mb"
    rm -rf "$ma" "$mb" "$tmpa" "$tmpb"
    die "diff: $(_mount_failed_msg "$(( rca != 0 ? rca : rcb ))" "$a")"
  fi
  local listA listB
  listA="$(mktemp)"; listB="$(mktemp)"
  # LC_ALL=C throughout: sort/comm/join must all collate the same way, and
  # it must not depend on the caller's locale (see _merge_pkg_tree).
  ( cd "$ma" && find . -mindepth 1 -type f -exec sha256sum {} \; ) | sed "s|\./|$a |" | LC_ALL=C sort > "$listA"
  ( cd "$mb" && find . -mindepth 1 -type f -exec sha256sum {} \; ) | sed "s|\./|$b |" | LC_ALL=C sort > "$listB"
  _unmount_image "$ma"; _unmount_image "$mb"
  rm -rf "$ma" "$mb"; rm -f "$tmpa" "$tmpb"
  say "added in B:"
  awk '{print $1, $2}' "$listB" | LC_ALL=C sort > "$listB.k"
  awk '{print $1, $2}' "$listA" | LC_ALL=C sort > "$listA.k"
  LC_ALL=C comm -13 "$listA.k" "$listB.k" | head -50 | sed 's/^/  + /'
  say "removed in B:"
  LC_ALL=C comm -23 "$listA.k" "$listB.k" | head -50 | sed 's/^/  - /'
  say "changed:"
  LC_ALL=C join -j 1 <(awk '{print $2, $1}' "$listA" | LC_ALL=C sort) <(awk '{print $2, $1}' "$listB" | LC_ALL=C sort) \
    | awk '$2 != $3 {print "  ~ " $1}' | head -50
  rm -f "$listA" "$listB" "$listA.k" "$listB.k"
}
# ==================================================================== flash
cmd_flash(){
  [ $# -ge 1 ] || die "usage: bedrock flash FILE [--dry-run] [--slot a|b|other] [--recovery] [--force]"
  local script_dir self
  self="${BASH_SOURCE[0]}"
  script_dir="$(cd "$(dirname "$self")" && pwd)"
  local d f
  for f in "${BEDROCK_FLASHER:-}" "/system/bin/bedrock-flash" \
           "$HOME/.local/bin/bedrock-flash" \
           "$script_dir/bedrock-flash.sh" \
           "$script_dir/../scripts/bedrock-flash.sh" \
           "/system/etc/bedrock/grabbers/../../bin/bedrock-flash"; do
    [ -n "$f" ] || continue
    [ -f "$f" ] && { info "using flasher: $f"; bash "$f" "$@"; return; }
  done
  die "bedrock-flash not found. Install it next to bedrock (it ships as bedrock-flasher.pkg) or set BEDROCK_FLASHER."
}

# ==================================================================== apply
cmd_apply(){
  local noflash=0 args=()
  local a
  for a in "$@"; do
    case "$a" in
      --no-flash) noflash=1 ;;
      *) args+=("$a") ;;
    esac
  done
  say "apply: build"
  cmd_build "${args[@]}"
  local img="${_LAST_IMAGE:-}"
  if [ -z "$img" ]; then
    say "apply: live app update applied — nothing to flash"
    return 0
  fi
  say "apply: verify"
  cmd_verify "$img"
  if [ "$noflash" = 1 ]; then
    say "apply: stopping before flash (--no-flash). Image: $img"
    return 0
  fi
  say "apply: flash"
  cmd_flash "$img"
}

# ================================================================== history
cmd_history(){
  if [ "${JSON_OUT:-0}" = 1 ]; then cat "$BEDROCK_HISTORY"; return; fi
  jq -r '.entries[] | [.id, .ts, .type, (.image // ""), (.image_sha256 // "")] | @tsv' "$BEDROCK_HISTORY" \
    | awk -F'\t' 'BEGIN{printf "%-5s %-20s %-7s %-30s %s\n","ID","TIME","TYPE","IMAGE","SHA256"}
                  {printf "%-5s %-20s %-7s %-30s %s\n",$1,$2,$3,substr($4,1,30),substr($5,1,16)}'
}

cmd_rollback(){
  local id="${1:?usage: bedrock rollback ID}"
  local entry
  entry="$(jq -c --argjson id "$id" '.entries[] | select(.id == $id) // empty' "$BEDROCK_HISTORY")"
  [ -n "$entry" ] || die "no history entry with id $id (bedrock history)"
  local img
  img="$(printf '%s' "$entry" | jq -r '.image // ""')"
  [ -f "$img" ] || die "image for entry $id no longer exists: $img"
  local meta="$img.bedrock-meta.json"
  if [ -f "$meta" ]; then
    local w; w="$(jq -c '.world_snapshot // empty' "$meta")"
    if [ -n "$w" ] && world_write "$w"; then say "plan restored from build snapshot"; fi
  fi
  say "re-flashing $img"
  cmd_flash "$img"
}

# =============================================================== self-update
cmd_self_update(){
  need curl "self-update"
  local tmp; tmp="$(mktemp -d)"
  local base="$BEDROCK_REPO_RAW"
  say "fetching bedrock $base (current: $BEDROCK_VERSION)"
  # keep the repo layout in $tmp: the .sha256 files record repo-relative paths
  # ("scripts/bedrock.sh"), so the check has to run from a matching tree.
  mkdir -p "$tmp/scripts"
  curl -fsSL -o "$tmp/scripts/bedrock.sh" "$base/scripts/bedrock.sh" || die "cannot download bedrock.sh"
  curl -fsSL -o "$tmp/scripts/bedrock.sh.sha256" "$base/scripts/bedrock.sh.sha256" || die "cannot download checksum"
  curl -fsSL -o "$tmp/scripts/bedrock-flash.sh" "$base/scripts/bedrock-flash.sh" || die "cannot download bedrock-flash.sh"
  curl -fsSL -o "$tmp/scripts/bedrock-flash.sh.sha256" "$base/scripts/bedrock-flash.sh.sha256" || die "cannot download checksum"
  ( cd "$tmp" && sha256sum -c scripts/bedrock.sh.sha256 --quiet \
               && sha256sum -c scripts/bedrock-flash.sh.sha256 --quiet ) \
    || die "downloaded files failed checksum verification — refusing to update"
  local newver
  newver="$(sed -n 's/^BEDROCK_VERSION="\(.*\)"/\1/p' "$tmp/scripts/bedrock.sh" | head -n1)"
  [ -n "$newver" ] || die "downloaded script has no version"
  if [ "$newver" = "$BEDROCK_VERSION" ]; then
    say "already at $BEDROCK_VERSION — nothing to do"
    rm -rf "$tmp"; return 0
  fi
  if [ "$_on_device" = 1 ] && [ -d /data ]; then
    mkdir -p /data/bedrock/current
    [ -f /data/bedrock/current/bedrock ] && cp -f /data/bedrock/current/bedrock /data/bedrock/current/bedrock.prev
    cp -f "$tmp/scripts/bedrock.sh" /data/bedrock/current/bedrock
    cp -f "$tmp/scripts/bedrock-flash.sh" /data/bedrock/current/bedrock-flash
    chmod 0755 /data/bedrock/current/bedrock /data/bedrock/current/bedrock-flash
    say "payload updated to $newver in /data/bedrock/current — takes effect immediately (split layout)"
  else
    local bin="$HOME/.local/bin"
    mkdir -p "$bin"
    [ -f "$bin/bedrock" ] && cp -f "$bin/bedrock" "$bin/bedrock.prev"
    cp -f "$tmp/scripts/bedrock.sh" "$bin/bedrock"
    cp -f "$tmp/scripts/bedrock-flash.sh" "$bin/bedrock-flash"
    chmod 0755 "$bin/bedrock" "$bin/bedrock-flash"
    say "updated to $newver in $bin — takes effect on the next run"
  fi
  rm -rf "$tmp"
}

# ======================================================================= gc
cmd_gc(){
  # resolve the plan (best effort) to find referenced source hashes
  local referenced="" rn rv roots=()
  while IFS= read -r rn; do
    [ -n "$rn" ] || continue
    rv="$(jq -r --arg n "$rn" '.packages[$n].version // ""' "$BEDROCK_WORLD")"
    roots+=("$rn@$rv")
  done < <(world_explicit_names)
  if [ ${#roots[@]} -gt 0 ]; then
    if R_EXPLICIT=(); _resolve_roots "${roots[@]}" 2>/dev/null; then
      local n g srcname ssha srepo_name
      for n in "${R_ORDER[@]}"; do
        srepo_name="$(jq -r .repo <<< "${R_META[$n]}")"
        while IFS= read -r g; do
          [ -n "$g" ] || continue
          srcname="$(printf '%s' "$g" | jq -r '.source | if type == "string" then . else "" end')"
          if [ -n "$srcname" ]; then
            ssha="$(jq -r --arg s "$srcname" '.[$s].sha256 // ""' "$BEDROCK_REPOS_DIR/$srepo_name/sources.json" 2>/dev/null || printf '')"
          else
            ssha="$(printf '%s' "$g" | jq -r '.source.sha256 // ""')"
          fi
          [ -n "$ssha" ] && referenced="$referenced $ssha"
        done < <(jq -r --arg v "${R_VER[$n]}" '.versions[$v].grabs[]? | tojson' <<< "${R_META[$n]}")
      done
    fi
  fi
  local removed=0 key
  for key in "$BEDROCK_CACHE/files"/*; do
    [ -d "$key" ] || continue
    key="$(basename "$key")"
    case "$key" in unpinned-*) continue ;; esac  # unpinned entries: cannot tell; keep
    case " $referenced " in *" $key "*) continue ;; esac
    rm -rf "$BEDROCK_CACHE/files/$key"; removed=$((removed + 1))
  done
  say "gc: removed $removed cache entr(y/ies)"
  # Extracted GSI images now live inside their files/<key> entry, so the loop
  # above (and _cache_drop_new after a build) removes them with it. Sweep the
  # places they used to live — parts/erofs-full.* whole-image trees and the
  # meta/ ownership cache were never deleted — and per-grab work dirs left
  # behind by killed grabs.
  local stale swept=0
  for stale in "$BEDROCK_CACHE"/parts/erofs-full.* "$BEDROCK_CACHE"/meta \
               "$BEDROCK_CACHE"/work/gsi-* "$BEDROCK_CACHE"/work/gh-*; do
    [ -e "$stale" ] || continue
    rm -rf "$stale"; swept=1
  done
  [ "$swept" = 0 ] || say "gc: swept legacy/stale extracted-image scratch"
  # staging: keep the newest 3 builds
  local builds
  # no builds yet: the unmatched glob makes ls fail, which must mean
  # "nothing to remove", not a failed gc (pipefail + set -e)
  builds="$(ls -1d "$BEDROCK_STAGING"/build-* 2>/dev/null | sort | head -n -3 || true)"
  local b n=0
  for b in $builds; do rm -rf "$b"; n=$((n + 1)); done
  say "gc: removed $n old staging build(s) (kept newest 3)"
}

# ==================================================================== doctor
cmd_doctor(){
  local hard_fail=0
  local out="" k
  _chk(){ # HARD(0/1) NAME CMD
    if command -v "$3" >/dev/null 2>&1; then
      printf '  ok      %s\n' "$2"
      out+="{\"check\": \"$2\", \"ok\": true},"
    else
      if [ "$1" = 1 ]; then printf '  MISSING %s (required)\n' "$2"; hard_fail=1;
      else printf '  missing %s (optional; some features disabled)\n' "$2"; fi
      out+="{\"check\": \"$2\", \"ok\": false},"
    fi
  }
  say "bedrock doctor (home: $BEDROCK_HOME, device: $_on_device)"
  # hard requirements
  if [ "${BASH_VERSINFO[0]:-0}" -ge 4 ]; then printf '  ok      bash %s\n' "$BASH_VERSION"
  else printf '  MISSING bash >= 4 (have %s)\n' "$BASH_VERSION"; hard_fail=1; fi
  _chk 1 "curl" curl
  _chk 1 "jq" jq
  _chk 1 "tar" tar
  # GSI pipeline
  _chk 0 "unzip (gsi grabber)" unzip
  _chk 0 "simg2img (sparse GSIs)" simg2img
  _chk 0 "fuse2fs (mount/extract/verify)" fuse2fs
  _chk 0 "debugfs (extraction fallback)" debugfs
  # AVB footer: DSU-bootability. bedrock-avb is one C file in tools/; found
  # prebuilt, on PATH, or buildable with any C compiler.
  if [ -n "$(_avb_tool_path)" ]; then
    printf '  ok      bedrock-avb (AVB hashtree footer — DSU)\n'
    out+='{"check": "bedrock-avb (AVB footer)", "ok": true},'
  else
    printf '  missing bedrock-avb (tools/bedrock-avb.c, needs any C compiler to build — or make -C tools) — images build WITHOUT an AVB hashtree footer and DSU cannot boot them on a stock device\n'
    out+='{"check": "bedrock-avb (AVB footer)", "ok": false},'
  fi
  # image builders (any one)
  if command -v make_ext4fs >/dev/null 2>&1 || command -v mkfs.erofs >/dev/null 2>&1 \
     || { command -v mke2fs >/dev/null 2>&1 && command -v fakeroot >/dev/null 2>&1; }; then
    printf '  ok      image builder (make_ext4fs | mkfs.erofs | mke2fs+fakeroot)\n'
    out+='{"check": "image builder", "ok": true},'
  else
    printf '  MISSING image builder — install make_ext4fs / erofs-utils / e2fsprogs+fakeroot\n'; hard_fail=1
    out+='{"check": "image builder", "ok": false},'
  fi
  if command -v mkfs.erofs >/dev/null 2>&1; then
    printf '  note    erofs output (--format erofs) needs a device kernel with EROFS support; a kernel without it cannot mount the image at all (bootloop) — ext4 output has no such requirement\n'
    out+='{"check": "erofs kernel support", "ok": true, "note": "device-side requirement"},'
  fi
  _chk 0 "getfattr (label checks)" getfattr
  _chk 0 "setfattr (labeling)" setfattr
  _chk 0 "matchpathcon (labeling)" matchpathcon
  _chk 0 "git (repo sync)" git
  _chk 0 "adb (flasher, data apps)" adb
  _chk 0 "fastboot (flasher)" fastboot
  # repos
  local nsynced=0 nrepos=0
  nrepos="$(jq 'length' "$BEDROCK_REPOS_JSON" 2>/dev/null || printf 0)"
  if [ -f "$BEDROCK_TMP/index.json" ] || ls "$BEDROCK_REPOS_DIR"/*/packages.json >/dev/null 2>&1; then nsynced=1; fi
  if [ "$nrepos" -gt 0 ] && [ "$nsynced" = 1 ]; then printf '  ok      repos (%d registered, synced)\n' "$nrepos"
  elif [ "$nrepos" -gt 0 ]; then printf '  MISSING repos registered but not synced (bedrock repo sync)\n'; hard_fail=1
  else printf '  MISSING no repos registered (bedrock repo add bedrock %s)\n' "$BEDROCK_REPO_RAW"; hard_fail=1; fi
  # unpinned sources
  local unp=0 sjson s
  for sjson in "$BEDROCK_REPOS_DIR"/*/sources.json; do
    [ -f "$sjson" ] || continue
    while IFS= read -r s; do
      [ -z "$s" ] && continue
      [ -z "$(jq -r '.sha256 // ""' <<< "$s")" ] && unp=$((unp + 1))
    done < <(jq -c '.[]' "$sjson" 2>/dev/null)
  done
  if [ "$unp" -gt 0 ]; then printf '  note    %d source(s) are not hash-pinned; build refuses them (docs/sources.md)\n' "$unp"
  else printf '  ok      all sources hash-pinned\n'; fi
  # device
  if command -v adb >/dev/null 2>&1 && adb get-state >/dev/null 2>&1; then
    printf '  ok      device reachable over adb\n'
    out+='{"check": "device", "ok": true},'
  else
    printf '  note    no device reachable over adb (flash/apply need one)\n'
    out+='{"check": "device", "ok": false},'
  fi
  # home writable
  if [ -w "$BEDROCK_HOME" ]; then printf '  ok      %s writable\n' "$BEDROCK_HOME"
  else printf '  MISSING %s not writable\n' "$BEDROCK_HOME"; hard_fail=1; fi

  if [ "${JSON_OUT:-0}" = 1 ]; then
    printf '{"ok": %s, "checks": [%s]}\n' "$([ "$hard_fail" = 0 ] && printf true || printf false)" "$(printf '%s' "$out" | sed 's/,$//')"
  fi
  return "$hard_fail"
}

# ==================================================================== init
# On-device bootstrap: seed $BEDROCK_HOME (/data/bedrock on a device) from
# the in-image state the build wrote to /system/etc/bedrock (see
# _seed_image_state). Rules:
#   * plan (world): adopted from the image when /data has no plan yet --
#     "no plan" includes the empty default bedrock_require_dirs creates,
#     which is why this must compare package sets, not file existence
#     (the old `[ ! -f world ]` test could never fire after require_dirs);
#     a non-empty /data plan is authoritative and is never clobbered.
#     --force adopts the image plan anyway (e.g. an image built on another
#     PC and flashed to a device that already had a different plan).
#   * repos: seeded repos are registered (with their build-time priority)
#     when none are registered, or, with --force, any that are missing.
#   * /data apps the in-image seeder installed are recorded in the tracking
#     db, so a manually flashed image is tracked exactly like a
#     bedrock-flashed one.
# The first-boot /system/bin/bedrock-init.sh service does the world/repos
# part in POSIX sh for devices without bash; this is the full version.
cmd_init(){
  local force=0
  case "${1:-}" in
    "") ;;
    --force) force=1 ;;
    *) die "usage: bedrock init [--force]" ;;
  esac
  bedrock_require_dirs
  local statedir="${BEDROCK_IMAGE_STATE_DIR:-/system/etc/bedrock}"
  if [ -f "$statedir/world" ]; then
    if json_valid "$(cat "$statedir/world")"; then
      local cur_pkgs seeded_pkgs
      cur_pkgs="$(jq -c '.packages // {}' "$BEDROCK_WORLD" 2>/dev/null || printf '{}')"
      seeded_pkgs="$(jq -c '.packages // {}' "$statedir/world" 2>/dev/null || printf '{}')"
      if [ "$cur_pkgs" != "$seeded_pkgs" ] && { [ "$force" = 1 ] || [ "$cur_pkgs" = "{}" ]; }; then
        cp -f "$statedir/world" "$BEDROCK_WORLD"
        say "seeded plan from $statedir/world"
      elif [ "$cur_pkgs" != "$seeded_pkgs" ]; then
        warn "in-image plan differs from $BEDROCK_WORLD; keeping the /data plan (authoritative)"
        warn "  run 'bedrock init --force' to adopt the plan this image was built with"
      fi
    else
      warn "ignoring malformed seeded plan $statedir/world"
    fi
  fi
  if [ -f "$statedir/repos.toml" ] \
     && { [ "$(jq 'length' "$BEDROCK_REPOS_JSON" 2>/dev/null || printf 0)" = 0 ] || [ "$force" = 1 ]; }; then
    local name prio url
    : > "$BEDROCK_TMP/seed.jsonl"
    while IFS=$'\t' read -r name prio url; do
      [ -n "$name" ] && [ -n "$url" ] || continue
      [ -n "$(_repo_entry "$name")" ] && continue
      [[ "$prio" =~ ^[0-9]+$ ]] || prio=100
      printf '{"name":"%s","url":"%s","priority":%s,"key":"","last_sync":null}\n' "$name" "$url" "$prio" >> "$BEDROCK_TMP/seed.jsonl"
      say "registered seeded repo '$name' (priority $prio)"
    done < <(sed -n 's/^name *= *"\([^"]*\)".*/\1\tNAME/p; s/^priority *= *\([0-9][0-9]*\).*/\1\tPRIO/p; s/^url *= *"\([^"]*\)".*/\1\tURL/p' "$statedir/repos.toml" \
             | awk -F'\t' '{if ($2=="NAME") {n=$1; p=""} else if ($2=="PRIO") p=$1; else if ($2=="URL") print n "\t" (p=="" ? 100 : p) "\t" $1}')
    if [ -s "$BEDROCK_TMP/seed.jsonl" ]; then
      # NB: `jq -s add` cannot merge these (an array + objects); slurpfile
      # gives [registered-array, seeded-objects...] in the shape we need.
      jq -n --slurpfile cur "$BEDROCK_REPOS_JSON" --slurpfile seed "$BEDROCK_TMP/seed.jsonl" \
           '$cur[0] + $seed' > "$BEDROCK_TMP/repos.$$.json" \
        && mv -f "$BEDROCK_TMP/repos.$$.json" "$BEDROCK_REPOS_JSON"
    fi
  fi
  # Record /data apps the in-image seeder installed (manual-flash path).
  local rows dbdir="$BEDROCK_HOME/db"
  rows="$(_seeded_data_apps_rows "$statedir/data-apps/manifest.tsv" "$dbdir/seeded-apps")"
  if [ "$rows" != "[]" ] && json_valid "$rows"; then
    mkdir -p "$dbdir"
    printf '[]\n' > "$dbdir/data-apps.json.tmp.$$"
    if [ -f "$dbdir/data-apps.json" ] && json_valid "$(cat "$dbdir/data-apps.json")"; then
      cp -f "$dbdir/data-apps.json" "$dbdir/data-apps.json.tmp.$$"
    fi
    if jq -c --argjson new "$rows" '. + $new | unique_by(.package_id)' "$dbdir/data-apps.json.tmp.$$" \
         > "$dbdir/data-apps.json.new.$$" 2>/dev/null; then
      mv -f "$dbdir/data-apps.json.new.$$" "$dbdir/data-apps.json"
      say "recorded $(printf '%s' "$rows" | jq 'length') seeded /data app(s) in $dbdir/data-apps.json"
    fi
    rm -f "$dbdir/data-apps.json.tmp.$$" "$dbdir/data-apps.json.new.$$"
  fi
  say "bedrock initialized (state in $BEDROCK_HOME)"
}

# ================================================================== version
cmd_version(){
  if [ "${JSON_OUT:-0}" = 1 ]; then printf '{"version": "%s"}\n' "$BEDROCK_VERSION"; return; fi
  printf 'bedrock %s\n' "$BEDROCK_VERSION"
}

# ===================================================================== help
cmd_help(){
  cat <<'EOF'
bedrock — compose Android system images from packages. See README.md.

  repo add NAME URL [--priority N] [--key FILE]   register a repo
  repo remove NAME | repo list | repo sync [N...] | repo priority NAME N
  search QUERY            search packages across synced repos
  info PKG[@VER]          package metadata, versions, deps, files
  list [--available|--installed|--upgradable]
  files PKG[@VER]         files a package contributes to the image
  depends PKG[@VER]       resolved dependency tree
  rdepends PKG            what depends on this package
  install PKG[@VER]...    add to the plan (never touches an image)
  remove PKG...           remove from the plan
  upgrade [PKG...]        newest compatible versions
  downgrade PKG@VER       move to an older version
  pin PKG[@VER] / unpin PKG
  plan [--json]           dry-run: what build would do (warnings live here)
  build [-o FILE] [--cache] [--format ext4|erofs|auto] [--sparse] [--allow-unpinned]
        [--no-live-apks]   compose system.img from the plan (raw image by default);
                           /data apps are installed live when a device is reachable
                           (an app-only plan needs no image at all). Sources and
                           their extracted images are cached for the whole build
                           and removed when it finishes; --cache keeps them
        [--max-size SIZE]  hard ceiling on the image (bytes, or N K/M/G). The
                           device it targets refuses over-budget images: a fixed
                           system partition refuses the flash, and DSU - whose
                           dynamic partition is carved from super's unallocated
                           space, a small fixed pool - fails the install
                           silently, which reads as "DSU boots the original OS".
                           mke2fs clamps its sizing to fit; the artifact is
                           checked against the ceiling for every builder
        [--no-odex]        drop AOT caches (oat/ dirs, *.odex, *.vdex) from the
                           image - they re-derive on first boot; hundreds of MB
                           on a fully populated app set
        [--no-bundle]      do not bundle the /data APKs into the image (the
                           self-seeding factory-reset behaviour is skipped)
        [--no-dedup]       skip bedrock-dedup (tools/, built with `make`): the
                           host utility that re-maps duplicate blocks, punches
                           holes for zero runs and shrinks the image to the
                           source's storage shape; without it the image keeps
                           the mkfs-time size
        [--gsi URL|PATH] [--gsi-sha256 HEX]
                           build from your own GSI instead of the URLs the repos
                           pin: a URL, or a path to a GSI zip or a bare system.img.
                           Without --gsi-sha256 the download is accepted and its
                           sha256 printed so you can pin it next time
        [--gsi-backend extract|mount]
                           how a GSI image is read: extract (default; no root, no
                           /dev/fuse) or mount (fuse2fs/erofsfuse; keeps xattrs)
  verify FILE             bootability checks (SELinux labels, fs_config, layout)
  diff A.img B.img        file-level image diff
  flash FILE [--dry-run] [--slot a|b|other] [--recovery] [--force]
  apply [--no-flash]      plan -> build -> verify -> flash, one step
  history [--json] / rollback ID
  self-update             update bedrock itself
  gc                      remove cached GSIs and stale staging builds
  doctor [--json]         environment checks
  init [--force]          seed on-device state from /system/etc/bedrock (adopts the
                          in-image plan when /data has none; --force replaces it)
  version

Exit codes: 0 ok | 1 error | 2 plan conflict | 3 verification | 4 flash.
Machine-readable output: pass --json (plan/list/info/search/history/doctor/version/repo list).
EOF
}

# ============================================================ curl | sh self-install
_bedrock_self_install(){
  local bin="${BEDROCK_INSTALL_DIR:-$HOME/.local/bin}"
  mkdir -p "$bin"
  say "installing bedrock into $bin"
  local base="$BEDROCK_REPO_RAW"
  need curl "installer"
  curl -fsSL -o "$bin/bedrock" "$base/scripts/bedrock.sh" || die "cannot download bedrock.sh"
  curl -fsSL -o "$bin/bedrock.sh.sha256" "$base/scripts/bedrock.sh.sha256" || true
  curl -fsSL -o "$bin/bedrock-flash" "$base/scripts/bedrock-flash.sh" || die "cannot download bedrock-flash.sh"
  curl -fsSL -o "$bin/bedrock-flash.sh.sha256" "$base/scripts/bedrock-flash.sh.sha256" || true
  chmod 0755 "$bin/bedrock" "$bin/bedrock-flash"
  if [ -f "$bin/bedrock.sh.sha256" ]; then
    # check from a tree that mirrors the repo layout, as the .sha256 files
    # record repo-relative paths
    local t; t="$(mktemp -d)"
    mkdir -p "$t/scripts"
    cp -f "$bin/bedrock" "$t/scripts/bedrock.sh"
    cp -f "$bin/bedrock-flash" "$t/scripts/bedrock-flash.sh"
    cp -f "$bin"/*.sha256 "$t/scripts/" 2>/dev/null || true
    ( cd "$t" && sha256sum -c scripts/bedrock.sh.sha256 --quiet ) \
      || warn "checksum mismatch — verify the script yourself"
    rm -rf "$t"
  else
    warn "checksum file unavailable — verify the script yourself"
  fi
  say "installed. If $bin is on your PATH, run: bedrock --help"
  case ":$PATH:" in *":$bin:"*) ;; *) warn "$bin is not on your PATH; add it to use bedrock directly" ;; esac
  exit 0
}

# ==================================================================== main
main(){
  # installer mode: `curl .../bedrock.sh | sh`
  if [ "$#" -eq 0 ] && [ ! -t 0 ]; then _bedrock_self_install; fi
  bedrock_require_dirs

  local cmd="${1:-help}"
  [ "$#" -gt 0 ] && shift
  [ -n "$cmd" ] || cmd="help"

  # global --json: pull it out of the arg list, set JSON_OUT
  JSON_OUT=0
  local args=() a
  for a in "$@"; do
    if [ "$a" = "--json" ]; then JSON_OUT=1; else args+=("$a"); fi
  done
  set -- "${args[@]}"

  case "$cmd" in
    repo)
      local sub="${1:-list}"
      [ "$#" -gt 0 ] && shift
      case "$sub" in
        add)      cmd_repo_add "$@" ;;
        remove)   cmd_repo_remove "$@" ;;
        list)     cmd_repo_list ;;
        sync)     cmd_repo_sync "$@" ;;
        priority) cmd_repo_priority "$@" ;;
        *) die "unknown repo subcommand: $sub (add|remove|list|sync|priority)" ;;
      esac
      ;;
    install)  cmd_install "$@" ;;
    remove)   cmd_remove "$@" ;;
    upgrade)  cmd_upgrade "$@" ;;
    downgrade) cmd_downgrade "$@" ;;
    pin)      cmd_pin "$@" ;;
    unpin)    cmd_unpin "$@" ;;
    search)   cmd_search "$@" ;;
    info)     cmd_info "$@" ;;
    list)     cmd_list "$@" ;;
    files)    cmd_files "$@" ;;
    depends)  cmd_depends "$@" ;;
    rdepends) cmd_rdepends "$@" ;;
    plan)     cmd_plan ;;
    build)    cmd_build "$@" ;;
    verify)   cmd_verify "$@" ;;
    diff)     cmd_diff "$@" ;;
    flash)    cmd_flash "$@" ;;
    apply)    cmd_apply "$@" ;;
    history)  cmd_history ;;
    rollback) cmd_rollback "$@" ;;
    self-update) cmd_self_update ;;
    gc)       cmd_gc ;;
    doctor)   cmd_doctor ;;
    init)     cmd_init "$@" ;;
    version)  cmd_version ;;
    help|--help|-h) cmd_help ;;
    *) die "unknown command: $cmd (bedrock help)" ;;
  esac
}

main "$@"

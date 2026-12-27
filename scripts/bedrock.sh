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
        #   system_ext[,/app,/priv-app] / data (installed to /data by the flasher)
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
    versions_json+="{\"id\":$gid,\"depends\":$gdep,\"compat\":$gcompat,\"conflicts\":$gconf,\"grabs\":$garr}"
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
declare -gA R_VER=() R_META=() R_VISITING=()
declare -ga R_ORDER=()
declare -g R_FW=""
declare -ga R_EXPLICIT=()

_resolver_visit(){ # NAME WANTVER REQUIRED_BY
  local name="$1" want="$2" by="${3:-explicit}"
  [ -z "${R_VISITING[$name]:-}" ] || die2 "dependency cycle involving '$name'"
  R_VISITING[$name]=1
  local meta
  meta="$(_pick_pkg_meta "$name")" || die "unknown package '$name' (required by '$by'); run bedrock search to see what your repos ship"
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
  declare -gA R_VER=() R_META=() R_VISITING=()
  declare -ga R_ORDER=()
  R_FW=""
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
        compat: (.v.compat // null), conflicts: (.v.conflicts // []), grabs: (.v.grabs // [])}' \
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
  # resolve world (all stored versions are exact pins of the plan) + the new specs
  local roots=() name ver
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    [ -n "${replacing[$name]:-}" ] && continue
    ver="$(jq -r --arg n "$name" '.packages[$n].version // ""' "$BEDROCK_WORLD")"
    roots+=("$name@$ver")
  done < <(world_names)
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
      '.packages[$n] = {version: $v, pinned: false}' <<< "$world_json")"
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
  # honesty: show what the remaining plan now requires
  local roots=() name ver broken=0
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    ver="$(jq -r --arg n "$name" '.packages[$n].version // ""' "$BEDROCK_WORLD")"
    roots+=("$name@$ver")
  done < <(world_names)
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
    rv="$(jq -r --arg n "$rn" '.packages[$rn].version // ""' <<< "$world_json")"
    roots+=("$rn@$rv")
  done < <(jq -r '.packages | keys[]' <<< "$world_json")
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
    rv="$(jq -r --arg n "$rn" '.packages[$rn].version // ""' <<< "$world_json")"
    roots+=("$rn@$rv")
  done < <(jq -r '.packages | keys[]' <<< "$world_json")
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
    world_json="$(jq --arg n "$_spec_name" --arg v "$_spec_ver" '.packages[$n] = {version: $v, pinned: true}' <<< "$world_json")"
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
        printf '%s@%s%s\n' "$n" "$(jq -r --arg n "$n" '.packages[$n].version' "$BEDROCK_WORLD")" \
          "$(jq -r --arg n "$n" 'if .packages[$n].pinned then "  [pinned]" else "" end' "$BEDROCK_WORLD")"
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
# lazily_tracked apps the user uninstalled on-device are dropped from tracking
_plan_drop_uninstalled(){
  command -v adb >/dev/null 2>&1 || return 0
  adb get-state >/dev/null 2>&1 || return 0
  local db
  db="$(adb root >/dev/null 2>&1; adb shell cat /data/bedrock/db/data-apps.json 2>/dev/null | tr -d '\r')"
  json_valid "$db" || return 0
  local n removed=0 entry pid wjson
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    [ "$(printf '%s' "$entry" | jq -r '.install_mode')" = "lazily_tracked" ] || continue
    pid="$(printf '%s' "$entry" | jq -r '.package_id // ""')"
    n="$(printf '%s' "$entry" | jq -r '.package // ""')"
    [ -n "$pid" ] && [ -n "$n" ] || continue
    [ -n "$(world_get "$n")" ] || continue
    if [ -z "$(adb shell pm path "$pid" 2>/dev/null | tr -d '\r')" ]; then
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
  done < <(world_names)
  [ ${#roots[@]} -gt 0 ] || die "plan is empty. Install something: bedrock install android@18 aosp-ui@18"
  R_EXPLICIT=()
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    R_EXPLICIT+=("$name")
  done < <(world_names)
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
  if [ "$na" -gt 0 ]; then say "  data apps: $na APK(s) will be installed to /data by the flasher after flashing (oneshot/lazily_tracked)"; fi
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
    getprop ro.build.version.release 2>/dev/null | tr -d '\r'
    return 0
  fi
  sed -n 's/^ro.build.version.release=//p' "$root/system/build.prop" 2>/dev/null | head -n1 | tr -d '\r'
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

_source_sha_check(){ # SHA KIND -> dies unless allowed
  local sha="$1" kind="$2"
  [ -n "$sha" ] && return 0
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
# the flasher after the next image build + flash.
#
# "System unchanged" is decided by a content signature: every build seeds
# /system/etc/bedrock/sys-signature (a hash over the plan's system-side
# packages). When the plan's signature equals the running image's, the system
# side is identical — apps update live and no image is composed.
_plan_sys_signature(){ # PLAN.JSON -> sha256 over the system-side packages
  jq -r '[.packages[]
    | select((.grabs | length) > 0)
    | select([.grabs[] | ((.install_mode // "") | select(. != "oneshot" and . != "lazily_tracked"))] | length > 0)
    | .name + "@" + .version] | sort | join(" ")' "$1" \
    | sha256sum | awk '{print $1}'
}

_image_sys_signature(){ # -> the running image's system signature, or ""
  local sigfile="/system/etc/bedrock/sys-signature"
  if [ "$_on_device" = 1 ]; then
    [ -f "$sigfile" ] || return 0
    cat "$sigfile"
  else
    command -v adb >/dev/null 2>&1 || return 0
    adb shell cat "$sigfile" 2>/dev/null | tr -d '\r'
  fi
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

cmd_build(){
  local outfile="" keep_cache=0 fmt="auto" sparse=0 mode
  while [ $# -gt 0 ]; do
    case "$1" in
      -o) outfile="${2:?}"; shift 2 ;;
      --cache) keep_cache=1; shift ;;
      --format) fmt="${2:?}"; shift 2 ;;
      --sparse) sparse=1; shift ;;
      --allow-unpinned) _ALLOW_UNPINNED=1; shift ;;
      --no-live-apks) BEDROCK_NO_LIVE_APKS=1; shift ;;
      *) die "unknown build option: $1" ;;
    esac
  done
  # resolve the plan
  local roots=() name ver
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    ver="$(jq -r --arg n "$name" '.packages[$n].version // ""' "$BEDROCK_WORLD")"
    roots+=("$name@$ver")
  done < <(world_names)
  [ ${#roots[@]} -gt 0 ] || die "plan is empty; nothing to build"
  R_EXPLICIT=()
  while IFS= read -r name; do [ -n "$name" ] || continue; R_EXPLICIT+=("$name"); done < <(world_names)
  _resolve_roots "${roots[@]}"
  _plan_to_json

  local TS S TREE DIV DATAAPPS SYS_PRODUCED=0 LIVE_ONLY=0 live_rows='[]'
  TS="$(date +%Y%m%d-%H%M%S)"
  S="$BEDROCK_STAGING/build-$TS"
  TREE="$S/tree"; DIV="$S/diverted"; DATAAPPS="$S/data-apps"
  mkdir -p "$TREE" "$DIV" "$DATAAPPS"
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
  local i=0
  while [ "$i" -lt "$npkg" ]; do
    pkgname="$(jq -r ".packages[$i].name" "$BEDROCK_TMP/plan.json")"
    pkgver="$(jq -r ".packages[$i].version" "$BEDROCK_TMP/plan.json")"
    pkgrepo="$(jq -r ".packages[$i].repo" "$BEDROCK_TMP/plan.json")"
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
      srckind="$(jq -r .kind <<< "$grabsrc")"
      srcurl="$(jq -r '.url // ""' <<< "$grabsrc")"
      srcsha="$(jq -r '.sha256 // ""' <<< "$grabsrc")"
      [ -n "$srcurl" ] || die "source $(jq -r '.source' <<< "$(jq -c . "$n")") for $pkgname has no URL pinned (Google retired old GSIs; pin a mirror — docs/sources.md)"
      _source_sha_check "$srcsha" "$srckind"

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
      local OUTDIR="$TREE" EFTO="$gto" diverted=0
      case "$ginstall" in
        oneshot|lazily_tracked)
          OUTDIR="$DIV"; EFTO="/bedrock-data-apps/$pkgname@$pkgver/g$j-$(basename "$gto")"
          diverted=1 ;;
      esac

      # ---- host-system fast path
      local host_done=0 hostsrc=""
      if [ "$srckind" = "gsi" ] && [ -n "$HOST_ROOT" ] && [ -n "$HOST_FW" ] \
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
            ANDROID_VERSION="$pkgver" \
            OUT="$OUTDIR" \
            CACHE="$BEDROCK_CACHE" \
            bash "$gpath" || die "grabber failed for $pkgname@$pkgver ($gfrom)"
            ;;
        esac
      fi

      # output must exist unless optional and nothing matched
      # (the same path check covers diverted grabs: they are written under
      # $DIV first and moved to data-apps/ afterwards)
      if [ -e "$OUTDIR$EFTO" ]; then
        pkg_produced=1
        [ "$diverted" = 1 ] || SYS_PRODUCED=1
      elif [ "$gopt" != "true" ]; then
        die "grab produced no output: $gfrom -> $gto"
      fi

      if [ "$diverted" = 1 ]; then
        local srcmv
        srcmv="$DIV/bedrock-data-apps/$pkgname@$pkgver/$(basename "$EFTO")"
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

  # ---- labeling + fs_config
  local fsconfig="$S/fs_config"
  _label_and_fsconfig "$TREE" "$fsconfig"

  # ---- seed on-device bedrock state into the image
  _seed_image_state "$TREE" "$plan_sys_sig"

  # ---- assemble the image
  local img="$S/system.img" ctx
  ctx="$TREE/system/etc/selinux/plat_file_contexts"
  [ -f "$ctx" ] || ctx=""
  _build_image "$TREE/system" "$img" "$fmt" "$fsconfig" "$ctx" "$sparse"
  [ -s "$img" ] || die "image builder produced nothing"

  # ---- metadata + artifacts
  local sha
  sha="$(sha256sum "$img" | awk '{print $1}')"
  local data_apps="[]"
  if [ -s "$DATAAPPS/manifest.jsonl" ]; then
    data_apps="$(jq -s '.' "$DATAAPPS/manifest.jsonl")"
  fi
  local meta="$S/system.img.bedrock-meta.json"
  jq -n --arg id "$TS" --arg created "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
     --arg sha "$sha" --arg fmt "$_BUILT_FORMAT" --arg fw "${R_FW:-none}" \
     --argjson data_apps "$data_apps" --argjson plan "$(jq -c '.' "$BEDROCK_TMP/plan.json")" \
     --arg world "$(cat "$BEDROCK_WORLD")" \
     '{build_id: $id, created: $created, image: "system.img", image_sha256: $sha,
       format: $fmt, android_version: $fw, data_apps: $data_apps,
       world_snapshot: ($world | fromjson), plan: $plan}' > "$meta"

  if [ -n "$outfile" ]; then
    mkdir -p "$(dirname "$outfile")"
    cp -f "$img" "$outfile"
    cp -f "$meta" "$outfile.bedrock-meta.json"
    rm -rf "$outfile.data-apps"; cp -a "$DATAAPPS" "$outfile.data-apps"
    _LAST_IMAGE="$outfile"
    say "wrote $(readlink -f "$outfile") (+ .bedrock-meta.json, .data-apps/)"
  else
    _LAST_IMAGE="$img"
    say "wrote $img"
  fi

  history_append build "$(jq -n --arg id "$TS" --arg img "${outfile:-$img}" --arg sha "$sha" \
    --argjson plan "$(jq -c '.' "$BEDROCK_TMP/plan.json")" --arg fw "${R_FW:-none}" \
    '{what: $id, image: $img, image_sha256: $sha, android_version: $fw, plan: $plan}')"

  # ---- cache lifecycle: by default sources downloaded during this build are
  # removed after it; --cache keeps them for the next build. Entries that were
  # cached before the build are never touched.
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
_label_and_fsconfig(){ # TREE FS_CONFIG_OUT
  local tree="$1" fsc="$2" f rel label uid gid mode caps imgpath
  : > "$fsc"
  local have_getfattr=0 have_setfattr=0 have_matchpathcon=0
  command -v getfattr >/dev/null 2>&1 && have_getfattr=1 || true
  command -v setfattr >/dev/null 2>&1 && have_setfattr=1 || true
  command -v matchpathcon >/dev/null 2>&1 && have_matchpathcon=1 || true
  local ctxfile=""
  if [ -f "$tree/system/etc/selinux/plat_file_contexts" ]; then ctxfile="$tree/system/etc/selinux/plat_file_contexts"; fi
  local unlabeled=0
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    rel="${f#"$tree"/}"
    # fs_config paths are relative to the *image* root, and the image root is
    # the content of tree/system — so "tree/system/bin/init" is "bin/init".
    rel="${rel#system/}"
    # Target ownership is root:root — GSI system content is root-owned, and a
    # non-root staging tree cannot carry real uids; make_ext4fs -C applies this
    # file at mkfs time, so record the intended values, not the staging user's.
    uid=0; gid=0
    mode="$(stat -c '%a' "$f")"
    caps=""
    if [ "$have_getfattr" = 1 ]; then
      caps="$(_capability_value "$f")"
    fi
    printf '%s %s %s %s%s\n' "$rel" "$uid" "$gid" "$mode" \
      "${caps:+ capabilities=$caps}" >> "$fsc"
    # SELinux labeling for files that arrived without a label (APK grabs, etc.)
    if [ "$have_getfattr" = 1 ] && [ -z "$( (getfattr -n security.selinux --only-values "$f" 2>/dev/null || true) | tr -d '\n')" ]; then
      if [ "$have_setfattr" = 0 ]; then
        unlabeled=$((unlabeled + 1)); continue
      fi
      # image-root path with /system prefix, matching GSI file_contexts entries
      imgpath="/system/$rel"
      label=""
      if [ "$have_matchpathcon" = 1 ] && [ -n "$ctxfile" ]; then
        label="$(matchpathcon -n -f "$ctxfile" "$imgpath" 2>/dev/null | awk '{print $2}')"
      fi
      [ -n "$label" ] || label="u:object_r:system_file:s0"
      setfattr -n security.selinux -v "$label" "$f" 2>/dev/null || unlabeled=$((unlabeled + 1))
    fi
  done < <(find "$tree" -mindepth 1)
  if [ "$unlabeled" -gt 0 ]; then
    warn "$unlabeled file(s) could not be labeled (install libselinux1-utils matchpathcon + attr; labeling security.selinux needs root)"
    warn "unlabeled files make 'bedrock verify' fail and an enforcing device fail to boot"
  fi
}

_seed_image_state(){ # TREE SYS_SIGNATURE — writes /system/etc/bedrock/{world,sys-signature,repos.toml,grabbers}
  local tree="$1" syssig="${2:-}" rname rurl
  local d="$tree/system/etc/bedrock"
  mkdir -p "$d/grabbers"
  cp -f "$BEDROCK_WORLD" "$d/world"
  printf '%s\n' "$syssig" > "$d/sys-signature"
  {
    printf '# bedrock on-device state: repos seeded by the build\n'
    while IFS=$'\t' read -r rname rurl; do
      [ -n "$rname" ] || continue
      printf '[[repo]]\nname = "%s"\nurl  = "%s"\n\n' "$rname" "$rurl"
    done < <(jq -r '.[] | [.name, .url] | @tsv' "$BEDROCK_REPOS_JSON")
  } > "$d/repos.toml"
  local gdir; gdir="$(_builtin_grabbers_dir)"
  if [ -n "$gdir" ]; then cp -f "$gdir"/*.sh "$d/grabbers/" 2>/dev/null || true; fi
}

_builtin_grabbers_dir(){
  local script_dir
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)" || script_dir=""
  local d
  for d in "${BEDROCK_GRABBERS_DIR:-}" "$script_dir/../grabbers" "/system/etc/bedrock/grabbers"; do
    [ -n "$d" ] && [ -d "$d" ] && { printf '%s' "$d"; return 0; }
  done
  printf ''
}

# ----------------------------------------------------------- image assembly
_apply_fs_config_to_tree(){ # FSC ROOT — runs *inside* fakeroot for the mke2fs path
  local fsc="$1" root="$2" path uid gid mode rest
  [ -f "$fsc" ] || return 0
  while read -r path uid gid mode rest; do
    [ -n "$path" ] || continue
    case "$path" in \#*) continue ;; esac
    [ -e "$root/$path" ] || [ -L "$root/$path" ] || continue
    chown -h "$uid:$gid" "$root/$path" 2>/dev/null || true
    chmod "$mode" "$root/$path" 2>/dev/null || true
  done < "$fsc"
}
_build_image(){ # SRCDIR OUT FORMAT FS_CONFIG CONTEXTS [SPARSE]
  local src="$1" out="$2" fmt="$3" fsc="$4" ctx="$5" sparse="${6:-0}"
  _BUILT_FORMAT=""
  case "$fmt" in
    auto) fmt="ext4" ;;
    ext4|erofs) ;;
    *) die "unknown --format '$fmt' (ext4|erofs|auto)" ;;
  esac
  if [ "$fmt" = "ext4" ]; then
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
    if command -v mke2fs >/dev/null 2>&1; then
      if command -v fakeroot >/dev/null 2>&1; then
        say "building ext4 image with fakeroot + mke2fs -d"
        # size: content estimate x1.5 + 64 MiB headroom, in 4K blocks
        local size_kb=$(( ($(du -sk "$src" | cut -f1) * 3 / 2) + 65536 ))
        local size_blocks=$(( size_kb / 4 ))
        local helper="$BEDROCK_TMP/apply-fs-config.$$.sh"
        {
          printf '%s\n' '#!/usr/bin/env bash'
          declare -f _apply_fs_config_to_tree
          printf 'set -e\n_apply_fs_config_to_tree "$1" "$2"\n'
        } > "$helper"
        if [ -n "$fsc" ] && [ -f "$fsc" ]; then
          fakeroot -- bash "$helper" "$fsc" "$src" \
            || warn "could not apply fs_config ownership/modes to the staging tree"
        fi
        rm -f "$helper"
        fakeroot -- bash -c "mke2fs -q -F -t ext4 -b 4096 -d '$src' '${out}.tmp' $size_blocks" \
          || die "mke2fs failed"
        mv -f "${out}.tmp" "$out"
        [ "$sparse" = 1 ] && say "note: --sparse is only honoured by make_ext4fs; mke2fs writes a raw image"
        _BUILT_FORMAT="ext4"
        return 0
      fi
      warn "mke2fs found but ownership would be wrong without fakeroot; skipping"
    fi
    die "no ext4 image builder available. Install make_ext4fs, or (fakeroot + e2fsprogs), or use --format erofs with mkfs.erofs (erofs-utils)."
  fi
  # erofs
  if command -v mkfs.erofs >/dev/null 2>&1; then
    say "building erofs image with mkfs.erofs"
    local -a eargs=( --quiet )
    if [ -n "$ctx" ]; then eargs+=( --file-contexts="$ctx" ); fi
    # mkfs.erofs >= 1.3 understands --fs-config-file (ownership/mode/caps);
    # older builds only do --file-contexts, so probe before passing it.
    if [ -n "$fsc" ] && [ -f "$fsc" ] \
       && { mkfs.erofs --help 2>&1 | grep -q -- '--fs-config-file' || mkfs.erofs -h 2>&1 | grep -q -- '--fs-config-file'; }; then
      eargs+=( --fs-config-file="$fsc" )
    fi
    mkfs.erofs "${eargs[@]}" "$out" "$src" || die "mkfs.erofs failed"
    _BUILT_FORMAT="erofs"
    return 0
  fi
  die "no erofs image builder available. Install erofs-utils (mkfs.erofs)."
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

  # image root: content may sit at / (system-as-root) or under /system (legacy)
  local ROOTD="$mnt"
  [ -d "$mnt/system/bin" ] && [ ! -d "$mnt/bin" ] && ROOTD="$mnt/system"

  local missing=0 f label
  if command -v getfattr >/dev/null 2>&1; then
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      if [ -z "$( (getfattr -n security.selinux --only-values "$f" 2>/dev/null || true) | tr -d '\n')" ]; then
        missing=$((missing + 1))
        if [ "$missing" -le 10 ]; then warn "no SELinux label: ${f#"$mnt"}"; fi
      fi
    done < <(find "$ROOTD" -mindepth 1 -type f)
    if [ "$missing" -gt 0 ]; then fail=1; warn "$missing file(s) lack a security.selinux label"; fi
  else
    warn "getfattr missing: SELinux label check skipped"
  fi

  # layout: the files the boot chain needs before anything else can run
  local d
  for d in bin etc framework; do
    if [ ! -e "$ROOTD/$d" ] && [ ! -L "$ROOTD/$d" ]; then
      fail=1; warn "layout: '$d' missing from the image root"
    fi
  done
  [ -e "$ROOTD/bin/init" ] || { fail=1; warn "layout: /bin/init missing"; }
  [ -d "$ROOTD/etc/selinux" ] || { warn "layout: /etc/selinux missing (unusual)"; }
  # build.prop and init.rc are not optional: without build.prop init has no
  # ro.* properties (zygote never starts), without init.rc every service is gone.
  if [ ! -s "$ROOTD/build.prop" ] && [ ! -s "$ROOTD/system/build.prop" ] && [ ! -s "$ROOTD/etc/build.prop" ]; then
    fail=1; warn "bootability: build.prop missing from the image root (no system properties at boot)"
  fi
  if [ ! -s "$ROOTD/init.rc" ] && [ ! -s "$ROOTD/etc/init/hw/init.rc" ] && [ ! -s "$ROOTD/system/etc/init/hw/init.rc" ]; then
    fail=1; warn "bootability: init.rc missing (init has no service definitions)"
  fi
  if [ ! -d "$ROOTD/apex" ] && [ ! -d "$ROOTD/system/apex" ]; then
    warn "layout: no /apex directory (expected on Android 10+)"
  fi
  # the UI is what makes an image usable, not just bootable
  if ! find "$ROOTD" -maxdepth 4 -type d \( -name 'SystemUI' -o -name 'SystemUI*' \) 2>/dev/null | grep -q .; then
    warn "usable: no SystemUI in the image (install aosp-ui@N for a status bar, launcher and settings)"
  fi

  # fs_config spot checks (from build metadata when present)
  local meta="${img}.bedrock-meta.json"
  if [ -f "$meta" ]; then
    local want
    want="$(stat -c '%u:%g:%a' "$ROOTD/bin/init" 2>/dev/null || printf '')"
    if [ "$want" != "0:0:755" ] && [ -n "$want" ]; then fail=1; warn "fs_config: /bin/init is $want, expected 0:0:755"; fi
  fi

  _unmount_image "$mnt"
  rm -rf "$mnt" 2>/dev/null || true
  [ -z "${_MOUNT_TMP:-}" ] || rm -f "$_MOUNT_TMP"
  trap - EXIT
  if [ "$fail" = 0 ]; then
    say "verify OK: $img"
    [ "${JSON_OUT:-0}" = 1 ] && printf '{"ok":true,"image":"%s"}\n' "$img"
    return 0
  fi
  die "verification FAILED for $img" "$EX_VERIFY"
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
  ( cd "$ma" && find . -mindepth 1 -type f -exec sha256sum {} \; ) | sed "s|\./|$a |" | sort > "$listA"
  ( cd "$mb" && find . -mindepth 1 -type f -exec sha256sum {} \; ) | sed "s|\./|$b |" | sort > "$listB"
  _unmount_image "$ma"; _unmount_image "$mb"
  rm -rf "$ma" "$mb"; rm -f "$tmpa" "$tmpb"
  say "added in B:"
  awk '{print $1, $2}' "$listB" | sort > "$listB.k"
  awk '{print $1, $2}' "$listA" | sort > "$listA.k"
  comm -13 "$listA.k" "$listB.k" | head -50 | sed 's/^/  + /'
  say "removed in B:"
  comm -23 "$listA.k" "$listB.k" | head -50 | sed 's/^/  - /'
  say "changed:"
  join -j 1 <(awk '{print $2, $1}' "$listA" | sort) <(awk '{print $2, $1}' "$listB" | sort) \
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
    rv="$(jq -r --arg n "$rn" '.packages[$rn].version // ""' "$BEDROCK_WORLD")"
    roots+=("$rn@$rv")
  done < <(world_names)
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
  # staging: keep the newest 3 builds
  local builds
  builds="$(ls -1d "$BEDROCK_STAGING"/build-* 2>/dev/null | sort | head -n -3)"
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
  # image builders (any one)
  if command -v make_ext4fs >/dev/null 2>&1 || command -v mkfs.erofs >/dev/null 2>&1 \
     || { command -v mke2fs >/dev/null 2>&1 && command -v fakeroot >/dev/null 2>&1; }; then
    printf '  ok      image builder (make_ext4fs | mkfs.erofs | mke2fs+fakeroot)\n'
    out+='{"check": "image builder", "ok": true},'
  else
    printf '  MISSING image builder — install make_ext4fs / erofs-utils / e2fsprogs+fakeroot\n'; hard_fail=1
    out+='{"check": "image builder", "ok": false},'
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
cmd_init(){
  # on-device bootstrap: seed /data/bedrock from the in-image state (README: On-device bedrock)
  bedrock_require_dirs
  if [ -f /system/etc/bedrock/world ] && [ ! -f "$BEDROCK_WORLD" ]; then
    cp -f /system/etc/bedrock/world "$BEDROCK_WORLD"
    say "seeded plan from /system/etc/bedrock/world"
  fi
  if [ -f /system/etc/bedrock/repos.toml ] && [ "$(jq 'length' "$BEDROCK_REPOS_JSON")" = 0 ]; then
    local name url
    while IFS=$'\t' read -r name url; do
      [ -n "$name" ] || continue
      [ -n "$(_repo_entry "$name")" ] && continue
      printf '{"name":"%s","url":"%s","priority":100,"key":"","last_sync":null}\n' "$name" "$url" >> "$BEDROCK_TMP/seed.jsonl"
      say "registered seeded repo '$name'"
    done < <(sed -n 's/^name *= *"\(.*\)"/\1\tNAME/p; s/^url *= *"\(.*\)"/\1\tURL/p' /system/etc/bedrock/repos.toml \
             | awk -F'\t' '{if ($2=="NAME") n=$1; if ($2=="URL") print n "\t" $1}')
    if [ -s "$BEDROCK_TMP/seed.jsonl" ]; then
      jq -s 'add' "$BEDROCK_REPOS_JSON" "$BEDROCK_TMP/seed.jsonl" > "$BEDROCK_TMP/repos.$$.json" \
        && mv -f "$BEDROCK_TMP/repos.$$.json" "$BEDROCK_REPOS_JSON"
    fi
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
                           (an app-only plan needs no image at all)
  verify FILE             bootability checks (SELinux labels, fs_config, layout)
  diff A.img B.img        file-level image diff
  flash FILE [--dry-run] [--slot a|b|other] [--recovery] [--force]
  apply [--no-flash]      plan -> build -> verify -> flash, one step
  history [--json] / rollback ID
  self-update             update bedrock itself
  gc                      remove cached GSIs and stale staging builds
  doctor [--json]         environment checks
  init                    seed on-device state from /system/etc/bedrock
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
    init)     cmd_init ;;
    version)  cmd_version ;;
    help|--help|-h) cmd_help ;;
    *) die "unknown command: $cmd (bedrock help)" ;;
  esac
}

main "$@"

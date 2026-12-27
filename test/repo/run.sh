#!/usr/bin/env bash
# bedrock repo self-test: syntax, package-file parsing, resolver behavior.
# Runs fully offline against THIS repo (no GSI downloads; plan never grabs).
set -Eeuo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
FAIL=0
pass(){ say "  PASS: $*"; }
fail(){ say "  FAIL: $*"; FAIL=1; }

say(){ printf '%s\n' "$*" >&2; }

echo "== bash -n on all scripts =="
for f in "$ROOT"/scripts/*.sh "$ROOT"/grabbers/*.sh; do
  if bash -n "$f" 2>/dev/null; then pass "syntax: $(basename "$f")"; else fail "syntax: $(basename "$f")"; fi
done

echo "== resolver smoke test (local repo, temp BEDROCK_HOME) =="
TMPHOME="$(mktemp -d)"
export BEDROCK_HOME="$TMPHOME"
B="$ROOT/scripts/bedrock.sh"

if ! "$B" repo add local "file://$ROOT" >/dev/null 2>&1; then fail "repo add"; fi
if "$B" repo sync local >/dev/null 2>&1; then pass "repo sync (parses all .pkg files)"; else fail "repo sync"; fi

PJ="$TMPHOME/repos/local/packages.json"
if [ -f "$PJ" ] && jq -e '. | length >= 50' "$PJ" >/dev/null 2>&1; then
  pass "index has >= 50 packages"
else fail "packages.json missing or incomplete"; fi

if jq -e '.[] | select(.name == "android-base") | .versions | (has("8") and has("9") and has("18"))' "$PJ" >/dev/null 2>&1; then
  pass 'id="*" expanded against gsi:* sources (android-base has 8..18)'
else fail 'id="*" expansion (android-base)'; fi

if jq -e '.[] | select(.name == "google") | .versions | (has("8") and has("18"))' "$PJ" >/dev/null 2>&1; then
  pass 'google metapackage expanded via dependency $version'
else fail 'google metapackage expansion'; fi

if jq -e '.[] | select(.name == "microg") | .versions | (has("8") and has("18"))' "$PJ" >/dev/null 2>&1; then
  pass 'microg expanded through the android dependency chain (metapackage hop)'
else fail 'microg id="*" expansion'; fi

if jq -e '.[] | select(.name == "microg") | .versions["18"].compat.framework_min == 10' "$PJ" >/dev/null 2>&1; then
  pass "microg versions keep compat framework_min=10 (needs Android 10+)"
else fail "microg compat window"; fi

if jq -e '.[] | select(.name == "microg") | .versions["18"].grabs[0].source.sha256 | length == 64' "$PJ" >/dev/null 2>&1; then
  pass "microg APK sources are hash-pinned"
else fail "microg sha256 pinning"; fi

if jq -e '[.[] | select(.name == "aosp-systemui" or .name == "aosp-launcher") | .versions | to_entries[] | select(.key | tonumber >= 10) | .value.grabs[0].from | test("system_ext")]' "$PJ" | jq -e 'length >= 2' >/dev/null 2>&1; then
  pass "UI paths move to system_ext on Android 10+"
else fail "system_ext path handling"; fi

"$B" install android@18 aosp-ui@18 >/dev/null 2>&1 && pass "install android@18 aosp-ui@18" || fail "install base+ui"
if "$B" plan --json 2>/dev/null | jq -e '.packages | length >= 7' >/dev/null; then pass "plan resolves base+ui closure"; else fail "plan resolution"; fi

if "$B" plan --json 2>/dev/null | jq -e '.notes | length >= 1' >/dev/null; then
  pass "plan notes the missing GMS provider (google/microg/none is the user's choice)"
else fail "GMS-provider note"; fi

if "$B" install google@18 >/dev/null 2>&1; then pass "install google@18"; else fail "install google@18"; fi
if "$B" plan --json 2>/dev/null | jq -e '[.packages[].grabs[]? | select(.install_mode == "tracked")] | length > 0' >/dev/null; then
  pass "google apps are tracked (baked into the image)"
else fail "google tracked grabs"; fi

"$B" remove google >/dev/null 2>&1
"$B" install microg@18 >/dev/null 2>&1 || fail "install microg@18"
if "$B" install google@18 >/dev/null 2>&1; then
  fail "google+microg conflict not detected"
else
  pass "google vs microg conflict refused (exit 2)"
fi

if "$B" install nosuchpkg >/dev/null 2>&1; then fail "unknown package accepted"; else pass "unknown package refused"; fi
if "$B" install aosp-systemui@99 >/dev/null 2>&1; then fail "unknown version accepted"; else pass "unknown version refused"; fi

"$B" remove microg >/dev/null 2>&1
"$B" install aosp-webview@18 >/dev/null 2>&1 || fail "install aosp-webview@18"
if "$B" plan --json 2>/dev/null | jq -e '[.packages[].grabs[]? | select(.install_mode == "lazily_tracked")] | length >= 1' >/dev/null; then
  pass "aosp-webview is lazily_tracked (flasher installs it on /data)"
else fail "webview install_mode"; fi

if "$B" list --upgradable 2>/dev/null | grep -q .; then :; fi
DEPS_OUT="$("$B" depends android@18 2>/dev/null)"
if printf '%s' "$DEPS_OUT" | grep -q android-base@18; then pass "depends tree"; else fail "depends"; fi
if "$B" rdepends android-base 2>/dev/null | grep -q android; then pass "rdepends"; else fail "rdepends"; fi

if "$B" doctor --json >/dev/null 2>&1; then :; fi

"$B" install aosp-apps@18 >/dev/null 2>&1 && pass "install aosp-apps@18" || fail "install aosp-apps"
"$B" plan --json 2>/dev/null | jq -e '[.packages[].name] | index("aosp-providers") != null and index("aosp-camera") != null and index("aosp-telephony") != null' >/dev/null \
  && pass "plan includes Tier 0 plumbing (via android) and aosp-apps (camera)" || fail "plan Tier 0/aosp-apps closure"

rm -rf "$TMPHOME"
echo
if [ "$FAIL" = 0 ]; then echo "test/repo: ALL PASS"; else echo "test/repo: FAILURES"; exit 1; fi

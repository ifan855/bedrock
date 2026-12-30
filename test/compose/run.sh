#!/usr/bin/env bash
# Compose tests: the parts of `bedrock build` that decide *what* the image
# contains, without needing an ext4/erofs filesystem at all.
#
#   * write collisions      two packages claiming one path, and `overrides`
#   * identity              repo [identity] -> build.prop, derived properties
#   * privapp               generated whitelist, enforcement under type=user
#   * ownership             fs_config uid/gid when the staging tree can be trusted
#
# A fixture "GSI" is a plain directory and a repo-shipped grabber copies out of
# it, so nothing here downloads, mounts or forks mkfs. The image builder is
# stubbed: these tests assert on the staging tree the build prepares, which is
# exactly what the real builder consumes.
set -Eeuo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
BEDROCK="$ROOT/scripts/bedrock.sh"
FAIL=0
pass(){ printf '  PASS: %s\n' "$*"; }
fail(){ printf '  FAIL: %s\n' "$*"; FAIL=1; }
show(){ sed 's/^/    /' "$1" 2>/dev/null | tail -n 12; }

for t in jq sha256sum cp tar find sed; do
  command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not available"; exit 0; }
done

WORK="$(mktemp -d)"
cleanup(){
  [ "${BEDROCK_TEST_KEEP:-0}" = 1 ] && { echo "kept: $WORK"; return 0; }
  rm -rf "$WORK"
}
trap cleanup EXIT

# ---------------------------------------------------------------- fixture GSI
export FIXTURE_ROOT="$WORK/fixture"
FX="$FIXTURE_ROOT"
mkdir -p "$FX/system/bin" "$FX/system/etc/permissions" "$FX/system/framework"
printf 'not really an apk\n' > "$FX/system/framework/framework-res.apk"
printf '#!/system/bin/init\n' > "$FX/system/bin/init"
chmod 0755 "$FX/system/bin/init"
printf '#!/system/bin/sh\n' > "$FX/system/bin/sh"
chmod 0700 "$FX/system/bin/sh"
# A stand-in bedrock binary for section 7's package-selection checks. It
# must NOT live under $FX/system/bin: the base package grabs that tree, so
# a stub there would land in every image regardless of selection.
mkdir -p "$FX/payloads"
printf '#!/system/bin/sh\necho fixture-bedrock\n' > "$FX/payloads/bedrock"
chmod 0755 "$FX/payloads/bedrock"
cat > "$FX/system/build.prop" <<'EOF'
ro.build.version.release=18
ro.build.version.sdk=38
ro.build.id=BASE.1
ro.build.version.incremental=1
ro.build.type=userdebug
ro.build.tags=test-keys
ro.product.brand=google
ro.product.name=aosp_arm64
ro.product.device=generic
ro.product.model=AOSP on ARM64
ro.build.fingerprint=google/aosp_arm64/generic:18/BASE.1/1:userdebug/test-keys
ro.debuggable=1
ro.control_privapp_permissions=log
EOF
printf 'acme installer apk\n' > "$FX/acme.apk"
printf 'aosp installer apk\n' > "$FX/aosp.apk"

# stub image builder: the real one needs e2fsprogs, this test does not
mkdir -p "$WORK/stub"
cat > "$WORK/stub/make_ext4fs" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
args=("$@"); out="${args[-2]}"; src="${args[-1]}"
printf 'stub-image\n' > "$out"
[ -d "$src" ]
EOF
chmod 0755 "$WORK/stub/make_ext4fs"

# ------------------------------------------------------- two repos, one ROM
# "fixture" provides the base (the package named `android`); "rom" is the ROM
# author's own repo. Identity lives in the base repo, applications in the ROM
# repo, which is how a real setup is split.
SHA_FIX="$(printf 'a%.0s' $(seq 1 64))"

mk_fixture_repo(){
  local R="$1"
  mkdir -p "$R/bedrock" "$R/grabbers"
  cat > "$R/grabbers/fixture.sh" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
[ -n "${FIXTURE_ROOT:-}" ] || { echo "FIXTURE_ROOT missing" >&2; exit 1; }
src="$FIXTURE_ROOT/${GRAB_FROM#/}"
if [ ! -e "$src" ]; then
  case "${GRAB_ARGS:-}" in *'"optional":true'*|*'"optional": true'*) exit 0 ;; esac
  echo "fixture grabber: no such path $GRAB_FROM" >&2
  exit 1
fi
[ -n "${SEEN_LOG:-}" ] && printf '%s\t%s\t%s\n' "$GRAB_FROM" "$SOURCE_URL" "$SOURCE_SHA256" >> "$SEEN_LOG"
case "$GRAB_MODE" in
  tree)
    mkdir -p "$OUT$GRAB_TO"; cp -a "$src/." "$OUT$GRAB_TO/"
    # the source's own metadata: /system/bin/init is root:shell in a real image
    # and no unprivileged extraction can preserve that, so declare it here
    [ -n "${GRAB_META:-}" ] && printf 'init 0 2000 755\n' > "$GRAB_META"
    ;;

  *)    mkdir -p "$(dirname "$OUT$GRAB_TO")"; cp -a "$src" "$OUT$GRAB_TO" ;;
esac
EOF
  chmod 0755 "$R/grabbers/fixture.sh"
  cat > "$R/sources.toml" <<EOF
schema = 1

[sources.fixture]
kind    = "file"
url     = "https://example.invalid/fixture"
sha256  = "$SHA_FIX"
grabber = "fixture"

[sources.upstream]
kind    = "gsi"
url     = "https://example.invalid/upstream-gsi.zip"
sha256  = "$SHA_FIX"
grabber = "fixture"
EOF
}

BASE_REPO="$WORK/fixture-repo"
mk_fixture_repo "$BASE_REPO"
cat > "$BASE_REPO/repo.toml" <<'EOF'
schema = 1

[repo]
name        = "fixture"
description = "compose fixture base"
priority    = 100

[identity]
brand       = "Acme"
product     = "acme_os"
device      = "acme_one"
model       = "Acme One"
build_id    = "ACME.20261228"
incremental = "2026122801"
type        = "userdebug"
EOF
cat > "$BASE_REPO/bedrock/android.pkg" <<'EOF'
schema = 1

[package]
name        = "android"
description = "fixture base system"
license     = "Apache-2.0"

[[version]]
id = "18"

[[version.grab]]
source = "fixture"
from   = "/system/build.prop"
to     = "/system/build.prop"
type   = "file"

[[version.grab]]
source = "fixture"
from   = "/system/bin"
to     = "/system/bin"
type   = "tree"
EOF

ROM_REPO="$WORK/rom-repo"
mk_fixture_repo "$ROM_REPO"
cat > "$ROM_REPO/repo.toml" <<'EOF'
schema = 1

[repo]
name        = "rom"
description = "the ROM author's own packages"
priority    = 100
EOF
cat > "$ROM_REPO/bedrock/acme.pkg" <<'EOF'
schema = 1

[package]
name        = "acme"
description = "our own package installer"
license     = "proprietary"

[[version]]
id      = "18"
depends = ["android@18"]

[[version.grab]]
source = "fixture"
from   = "/acme.apk"
to     = "/system/priv-app/PackageInstaller/PackageInstaller.apk"
type   = "apk"
EOF
cat > "$ROM_REPO/bedrock/aosp.pkg" <<'EOF'
schema = 1

[package]
name        = "aosp"
description = "the base's own package installer"
license     = "Apache-2.0"

[[version]]
id      = "18"
depends = ["android@18"]

[[version.grab]]
source = "fixture"
from   = "/aosp.apk"
to     = "/system/priv-app/PackageInstaller/PackageInstaller.apk"
type   = "apk"
EOF

export BEDROCK_HOME="$WORK/home"
export PATH="$WORK/stub:$PATH"
export BEDROCK_ALLOW_UNPINNED=0

sync_all(){
  bash "$BEDROCK" repo sync fixture >"$WORK/sync.log" 2>&1 || return 1
  bash "$BEDROCK" repo sync rom >>"$WORK/sync.log" 2>&1 || return 1
}
last_tree(){ ls -1d "$BEDROCK_HOME"/staging/build-* 2>/dev/null | LC_ALL=C sort | tail -n1; }
build(){ sleep 1; bash "$BEDROCK" build -o "$WORK/out/system.img" >"$WORK/build.log" 2>&1; }
prop(){ sed -n "s/^$1=//p" "$BP" 2>/dev/null | tail -n1; }

echo "== compose tests =="
if bash "$BEDROCK" repo add fixture "file://$BASE_REPO" >"$WORK/add.log" 2>&1 \
   && bash "$BEDROCK" repo add rom "file://$ROM_REPO" >>"$WORK/add.log" 2>&1 \
   && sync_all; then
  pass "two repos registered and synced"
else
  fail "repo add/sync"; show "$WORK/add.log"; show "$WORK/sync.log"
fi

# --------------------------------------------------- 1. collision is refused
echo "-- write collisions"
bash "$BEDROCK" install android@18 acme@18 aosp@18 >"$WORK/install.log" 2>&1 || fail "install (collision case)"
if bash "$BEDROCK" plan --json 2>/dev/null | jq -e '.notes[] | select(test("both provide"))' >/dev/null 2>&1; then
  pass "plan warns that two packages provide the same path"
else
  fail "plan did not report the write overlap"
fi
if build; then
  fail "build accepted two packages writing the same path"
elif grep -q "both write /system/priv-app/PackageInstaller/PackageInstaller.apk with different content" "$WORK/build.log"; then
  pass "build refuses the collision and names both packages"
else
  fail "build failed for the wrong reason"; show "$WORK/build.log"
fi

# ------------------------------------------------- 2. overrides resolves it
echo "-- overrides"
sed -i 's/^depends = \["android@18"\]$/depends = ["android@18"]\noverrides = ["aosp"]/' "$ROM_REPO/bedrock/acme.pkg"
sync_all || fail "re-sync after adding overrides"
if build; then
  pass "overrides lets a package replace another's file"
else
  fail "overrides did not resolve the collision"; show "$WORK/build.log"
fi
TREE="$(last_tree)/tree"
if [ "$(cat "$TREE/system/priv-app/PackageInstaller/PackageInstaller.apk" 2>/dev/null)" = "acme installer apk" ]; then
  pass "the overriding package's content is what lands in the image"
else
  fail "wrong file won the override"
fi
if grep -q "overrides .aosp" "$WORK/build.log"; then
  pass "build reports the override instead of hiding it"
else
  fail "override not reported"
fi

# --------------------------------------------------------------- 3. identity
echo "-- identity"
BP="$TREE/system/build.prop"
if [ "$(prop ro.build.fingerprint)" = "acme/acme_os/acme_one:18/ACME.20261228/2026122801:userdebug/test-keys" ]; then
  pass "fingerprint derived from [identity]"
else
  fail "fingerprint is '$(prop ro.build.fingerprint)'"
fi
if [ "$(prop ro.build.id)" = "ACME.20261228" ] && [ "$(prop ro.build.version.incremental)" = "2026122801" ]; then
  pass "build.id and incremental from [identity]"
else
  fail "build.id/incremental not applied"
fi
if [ "$(prop ro.product.brand)" = "Acme" ] && [ "$(prop ro.product.device)" = "acme_one" ]; then
  pass "product brand/device from [identity]"
else
  fail "product identity not applied"
fi
if [ "$(prop ro.build.version.release)" = 18 ] && [ "$(prop ro.build.version.sdk)" = 38 ] \
   && [ "$(prop ro.build.version.security_patch)" = "" ]; then
  pass "code-describing properties left alone"
else
  fail "release/sdk were modified"
fi
if [ "$(prop ro.debuggable)" = 1 ] && [ "$(prop ro.control_privapp_permissions)" = log ]; then
  pass "userdebug derives ro.debuggable=1 and privapp=log"
else
  fail "userdebug derivation wrong"
fi
if bash "$BEDROCK" build -o "$WORK/out2/system.img" --identity version_release=19 >"$WORK/bad.log" 2>&1; then
  fail "an immutable identity key was accepted"
elif grep -q "not settable" "$WORK/bad.log"; then
  pass "--identity refuses code-describing keys"
else
  fail "immutable key refused for the wrong reason"; show "$WORK/bad.log"
fi
if sleep 1 && bash "$BEDROCK" build -o "$WORK/out2/system.img" --identity model="Two Words OK" >"$WORK/b3.log" 2>&1; then
  pass "--identity accepts a per-build override"
else
  fail "--identity override failed"; show "$WORK/b3.log"
fi

# ---------------------------------------------------------------- 4. privapp
echo "-- privapp permissions"
WL="$TREE/system/etc/permissions/privapp-permissions-acme.xml"
if [ ! -f "$WL" ]; then pass "no whitelist written when nothing is declared"; else fail "unexpected whitelist"; fi
if grep -q "adds a priv-app" "$WORK/build.log"; then
  pass "a priv-app without a declaration is warned about"
else
  fail "missing priv-app warning"
fi

bash "$BEDROCK" remove aosp >"$WORK/rm.log" 2>&1 || fail "remove aosp"
sed -i 's/^overrides = \["aosp"\]$/overrides = ["aosp"]\nprivapp_package = "com.acme.installer"\nprivapp_permissions = ["android.permission.INSTALL_PACKAGES"]/' "$ROM_REPO/bedrock/acme.pkg"
sed -i 's/^type        = "userdebug"$/type        = "user"/' "$BASE_REPO/repo.toml"
sync_all || fail "re-sync after declaring privapp permissions"
if build; then
  pass "type=user with a declared priv-app builds"
else
  fail "declared priv-app refused"; show "$WORK/build.log"
fi
TREE="$(last_tree)/tree"; BP="$TREE/system/build.prop"
WL="$TREE/system/etc/permissions/privapp-permissions-acme.xml"
if [ -f "$WL" ] && grep -q 'package="com.acme.installer"' "$WL" && grep -q 'INSTALL_PACKAGES' "$WL"; then
  pass "whitelist generated for the declared package"
else
  fail "whitelist not generated: $(tr '\n' ' ' < "$WL" 2>/dev/null)"
fi
if [ "$(prop ro.control_privapp_permissions)" = enforce ] && [ "$(prop ro.debuggable)" = 0 ]; then
  pass "type=user derives ro.debuggable=0 and privapp enforcement"
else
  fail "type=user derivation wrong (debuggable=$(prop ro.debuggable) privapp=$(prop ro.control_privapp_permissions))"
fi

cat > "$ROM_REPO/bedrock/sneaky.pkg" <<'EOF'
schema = 1

[package]
name        = "sneaky"
description = "priv-app with no declaration"
license     = "Apache-2.0"

[[version]]
id      = "18"
depends = ["android@18"]

[[version.grab]]
source = "fixture"
from   = "/aosp.apk"
to     = "/system/priv-app/Sneaky/Sneaky.apk"
type   = "apk"
EOF
sync_all || fail "re-sync with sneaky"
bash "$BEDROCK" install sneaky@18 >"$WORK/i2.log" 2>&1 || fail "install sneaky"
if build; then
  fail "undeclared priv-app accepted while privapp enforcement is on"
elif grep -q "without declaring privapp_package" "$WORK/build.log"; then
  pass "undeclared priv-app refused under enforcement"
else
  fail "refused for the wrong reason"; show "$WORK/build.log"
fi
bash "$BEDROCK" remove sneaky >/dev/null 2>&1 || true

# --------------------------------------------------------------- 5. ownership
echo "-- fs_config ownership"
if build; then
  pass "build after cleanup"
else
  fail "build after cleanup failed"; show "$WORK/build.log"
fi
FSC="$(last_tree)/fs_config"
if [ -f "$FSC" ] && grep -q "^/bin/init 0 2000 755" "$FSC"; then
  pass "grabber-declared ownership survives an unprivileged build"
else
  fail "expected bin/init at 0:2000: $(grep -m1 "^/bin/init" "$FSC" 2>/dev/null)"
fi
if [ -f "$FSC" ] && grep -q "^/bin/sh 0 0 700" "$FSC"; then
  pass "undeclared paths still fall back to 0:0"
else
  fail "expected bin/sh at 0:0: $(grep -m1 "^/bin/sh" "$FSC" 2>/dev/null)"
fi
if jq -e '.fs_config.declared_by_grabber == 1' "$WORK/out/system.img.bedrock-meta.json" >/dev/null 2>&1; then
  pass "metadata records how much ownership came from the grabber"
else
  fail "metadata does not count grabber-declared paths"
fi
if grep -q "ownership not preserved" "$WORK/build.log"; then
  pass "unprivileged ownership loss is reported, not silent"
else
  fail "no ownership warning"
fi
if BEDROCK_TRUST_STAGING_OWNERSHIP=1 bash -c "sleep 1; bash '$BEDROCK' build -o '$WORK/out/system.img'" >"$WORK/b4.log" 2>&1; then
  FSC="$(last_tree)/fs_config"
  if grep -q "^/bin/sh $(id -u) $(id -g) 700" "$FSC"; then
    pass "trusted build reads ownership from the staging tree"
  else
    fail "trusted build did not use real ownership: $(grep -m1 "^/bin/sh" "$FSC")"
  fi
else
  fail "trusted-ownership build failed"; show "$WORK/b4.log"
fi
if jq -e '.fs_config.ownership_preserved == true' "$WORK/out/system.img.bedrock-meta.json" >/dev/null 2>&1; then
  pass "metadata records that ownership was preserved"
else
  fail "metadata does not record ownership_preserved"
fi

# ------------------------------------------------------------ 6. your own GSI
echo "-- build from your own GSI"
cat > "$ROM_REPO/bedrock/probe.pkg" <<'EOF'
schema = 1

[package]
name        = "probe"
description = "content that comes from the upstream GSI source"
license     = "Apache-2.0"

[[version]]
id      = "18"
depends = ["android@18"]

[[version.grab]]
source = "upstream"
from   = "/system/framework"
to     = "/system/probe"
type   = "tree"
EOF
sync_all || fail "re-sync with the probe package"
bash "$BEDROCK" install probe@18 >"$WORK/i3.log" 2>&1 || fail "install probe"
: > "$WORK/mine.zip"
MINE_SHA="$(printf 'b%.0s' $(seq 1 64))"
if SEEN_LOG="$WORK/seen.log" bash "$BEDROCK" build --gsi "file://$WORK/mine.zip" \
     --gsi-sha256 "$MINE_SHA" -o "$WORK/out3/system.img" >"$WORK/gsi.log" 2>&1; then
  pass "build accepts --gsi URL"
else
  fail "build with --gsi failed"; show "$WORK/gsi.log"
fi
if grep -q "probe\.zip\|mine.zip" "$WORK/seen.log" 2>/dev/null \
   && grep -q "$MINE_SHA" "$WORK/seen.log" 2>/dev/null; then
  pass "the gsi source saw the URL and sha you gave"
else
  fail "grabber did not see the override: $(tr '\n' ' ' < "$WORK/seen.log" 2>/dev/null)"
fi
if grep -q "example.invalid/fixture" "$WORK/seen.log" 2>/dev/null; then
  pass "--gsi does not touch sources that are not a GSI"
else
  fail "--gsi overrode a non-gsi source"
fi
if SEEN_LOG="$WORK/seen2.log" bash "$BEDROCK" build --gsi "$WORK/mine.zip" \
     -o "$WORK/out4/system.img" >"$WORK/gsi2.log" 2>&1 \
   && grep -q "file://$WORK/mine.zip" "$WORK/seen2.log" 2>/dev/null; then
  pass "a local path becomes a file:// URL, and an unpinned one is accepted"
else
  fail "local --gsi path"; show "$WORK/gsi2.log"
fi
if bash "$BEDROCK" build --gsi "$WORK/nope.zip" -o "$WORK/out5/system.img" >"$WORK/gsi3.log" 2>&1; then
  fail "a missing --gsi path was accepted"
elif grep -q "no such file" "$WORK/gsi3.log"; then
  pass "a missing --gsi path is refused"
else
  fail "unhelpful error for a missing --gsi path"; show "$WORK/gsi3.log"
fi
if bash "$BEDROCK" build --gsi "file://$WORK/mine.zip" --gsi-sha256 abc \
     -o "$WORK/out5/system.img" >"$WORK/gsi4.log" 2>&1; then
  fail "a short --gsi-sha256 was accepted"
elif grep -q "64 hex" "$WORK/gsi4.log"; then
  pass "a malformed --gsi-sha256 is refused"
else
  fail "unhelpful error for a bad --gsi-sha256"; show "$WORK/gsi4.log"
fi
bash "$BEDROCK" remove probe >/dev/null 2>&1 || true

# --------------------------------------- 7. config always, bedrock when selected
# The build configuration snapshot must be copied into every composed image
# whether or not the bedrock package was selected; the bedrock *binary*
# lands only when the user selects it.
echo "-- seeded configuration (always) + bedrock binary (only when selected)"
cat > "$ROM_REPO/bedrock/bedrock.pkg" <<'EOF'
schema = 1

[package]
name        = "bedrock"
description = "fixture bedrock binary"
license     = "GPL-3.0-or-later"

[[version]]
id      = "18"
depends = ["android@18"]

[[version.grab]]
source = "fixture"
from   = "/payloads/bedrock"
to     = "/system/bin/bedrock"
type   = "file"
EOF
sync_all || fail "re-sync with bedrock package"

# (a) bedrock NOT selected: configuration seeded, no binary
if build; then
  pass "build without bedrock selected"
else
  fail "build without bedrock selected failed"; show "$WORK/build.log"
fi
TREE="$(last_tree)/tree"
if [ ! -e "$TREE/system/bin/bedrock" ]; then
  pass "no /system/bin/bedrock when the bedrock package is not selected"
else
  fail "/system/bin/bedrock present without selecting bedrock: $(cat "$TREE/system/bin/bedrock" 2>/dev/null | head -n1)"
fi
if [ ! -e "$TREE/system/bin/bedrock-flash" ]; then
  pass "no /system/bin/bedrock-flash when bedrock-flasher is not selected"
else
  fail "/system/bin/bedrock-flash present without selecting bedrock-flasher"
fi
if jq -e '.packages.android and .packages.acme' "$TREE/system/etc/bedrock/world" >/dev/null 2>&1; then
  pass "plan snapshot seeded into /system/etc/bedrock/world regardless"
else
  fail "seeded world wrong: $(cat "$TREE/system/etc/bedrock/world" 2>/dev/null)"
fi
if [ -s "$TREE/system/etc/bedrock/sys-signature" ]; then pass "sys-signature seeded regardless"; else fail "sys-signature missing"; fi
if grep -q "^priority = " "$TREE/system/etc/bedrock/repos.toml" 2>/dev/null; then
  pass "seeded repos.toml preserves repo priority"
else
  fail "seeded repos.toml lost priority: $(cat "$TREE/system/etc/bedrock/repos.toml" 2>/dev/null)"
fi
if [ -f "$TREE/system/bin/bedrock-init.sh" ] && [ -f "$TREE/system/etc/init/bedrock-init.rc" ] \
   && head -n1 "$TREE/system/bin/bedrock-init.sh" | grep -q '^#!/system/bin/sh'; then
  pass "POSIX-sh first-boot seeder + init rc seeded regardless"
else
  fail "first-boot seeder missing"
fi
if [ -d "$TREE/system/etc/bedrock/grabbers" ]; then pass "grabbers dir seeded regardless"; else fail "grabbers dir missing"; fi
FSC="$(last_tree)/fs_config"
if grep -q "^/etc/bedrock/world " "$FSC" && grep -q "^/bin/bedrock-init.sh " "$FSC"; then
  pass "seeded configuration is labeled/fs_configged (seeded before labeling)"
else
  fail "seeded configuration missing from fs_config: $(grep -E 'bedrock' "$FSC" 2>/dev/null | head -n5)"
fi
if grep -q "^bin/bedrock " "$FSC"; then
  fail "fs_config lists bin/bedrock although the binary was not installed"
else
  pass "fs_config has no bin/bedrock when not selected"
fi
if jq -e '.builder_version | length > 0' "$WORK/out/system.img.bedrock-meta.json" >/dev/null 2>&1; then
  pass "metadata records builder version"
else
  fail "metadata lacks builder_version"
fi

# (a2) dependencies are recorded as installed (explicit:false); the
# builder's world (intent) is unchanged by a build
cat > "$ROM_REPO/bedrock/wrapper.pkg" <<'EOF'
schema = 1

[package]
name        = "wrapper"
description = "fixture metapackage depending on acme"
license     = "Apache-2.0"

[[version]]
id      = "18"
depends = ["acme@18"]
EOF
cat > "$ROM_REPO/bedrock/emptydep.pkg" <<'EOF'
schema = 1

[package]
name        = "emptydep"
description = "fixture package whose only grab is optional and absent"
license     = "Apache-2.0"

[[version]]
id      = "18"
depends = ["android@18"]

[[version.grab]]
source = "fixture"
from   = "/missing-thing"
to     = "/system/etc/emptydep.conf"
type   = "file"
args   = { optional = true }
EOF
sync_all || fail "re-sync with wrapper/emptydep"
bash "$BEDROCK" remove acme >"$WORK/rm-acme.log" 2>&1 || fail "remove acme (make it a mere dependency)"
bash "$BEDROCK" install wrapper@18 >"$WORK/i-wrap.log" 2>&1 || fail "install wrapper"
if build; then
  pass "build with acme pulled in only as a dependency"
else
  fail "build with wrapper failed"; show "$WORK/build.log"
fi
TREE="$(last_tree)/tree"
if jq -e '.packages.wrapper.explicit == true and .packages.acme.explicit == false and .packages.acme.version == "18" and .packages.android' "$TREE/system/etc/bedrock/world" >/dev/null 2>&1; then
  pass "seeded world records dependencies as installed (explicit:false)"
else
  fail "seeded world missing dependency entries: $(cat "$TREE/system/etc/bedrock/world" 2>/dev/null)"
fi
if jq -e '.packages.wrapper and (.packages.acme == null)' "$BEDROCK_HOME/world" >/dev/null 2>&1; then
  pass "builder world unchanged by build (roots-only intent)"
else
  fail "builder world mutated by build: $(cat "$BEDROCK_HOME/world" 2>/dev/null)"
fi
# Adopting the seeded world (the on-device path), then removing the root
# that pulled acme in, prunes the now-orphaned implicit dependency.
cp "$TREE/system/etc/bedrock/world" "$BEDROCK_HOME/world"
bash "$BEDROCK" remove wrapper >"$WORK/rm-wrap.log" 2>&1 || fail "remove wrapper"
if jq -e '(.packages.wrapper == null) and (.packages.acme == null) and .packages.android' "$BEDROCK_HOME/world" >/dev/null 2>&1; then
  pass "remove prunes orphaned implicit dependencies from an adopted world"
else
  fail "adopted world not pruned correctly: $(cat "$BEDROCK_HOME/world" 2>/dev/null)"
fi
bash "$BEDROCK" install acme@18 >"$WORK/i-acme2.log" 2>&1 || fail "reinstall acme as explicit root"

# (a3) a package whose grabs are all optional and matched nothing is NOT
# recorded as installed (it contributed no files to the image)
bash "$BEDROCK" install emptydep@18 >"$WORK/i-empty.log" 2>&1 || fail "install emptydep"
if build; then
  pass "build with all-optional-empty package"
else
  fail "build with emptydep failed"; show "$WORK/build.log"
fi
TREE="$(last_tree)/tree"
if jq -e '.packages.emptydep == null and .packages.acme and .packages.android' "$TREE/system/etc/bedrock/world" >/dev/null 2>&1; then
  pass "all-optional-empty package excluded from seeded installed world"
else
  fail "seeded world wrong for emptydep: $(cat "$TREE/system/etc/bedrock/world" 2>/dev/null)"
fi
if jq -e '.packages.emptydep' "$BEDROCK_HOME/world" >/dev/null 2>&1; then
  pass "builder world still lists emptydep as intent"
else
  fail "builder world lost emptydep intent"
fi
bash "$BEDROCK" remove emptydep >/dev/null 2>&1 || true

# (b) bedrock selected: its grab installs /system/bin/bedrock
bash "$BEDROCK" install bedrock@18 >"$WORK/i-bedrock.log" 2>&1 || fail "install bedrock@18"
if build; then
  pass "build with bedrock selected"
else
  fail "build with bedrock selected failed"; show "$WORK/build.log"
fi
TREE="$(last_tree)/tree"
if grep -q "fixture-bedrock" "$TREE/system/bin/bedrock" 2>/dev/null; then
  pass "selected bedrock package installs /system/bin/bedrock"
else
  fail "selected bedrock package did not install /system/bin/bedrock"
fi
if [ -x "$TREE/system/bin/bedrock" ]; then pass "/system/bin/bedrock is executable"; else fail "/system/bin/bedrock not executable"; fi
if jq -e '.packages.android and .packages.bedrock' "$TREE/system/etc/bedrock/world" >/dev/null 2>&1; then
  pass "configuration still seeded when bedrock is selected"
else
  fail "seeded world wrong with bedrock selected"
fi
bash "$BEDROCK" remove bedrock >/dev/null 2>&1 || true

# --------------------------------------- 8. adb present but unusable
# Regression: _image_sys_signature ran `adb shell cat <sys-signature>` and
# let its exit status propagate. With adb installed but no device (or a
# device running a non-bedrock image, which has no sys-signature to cat),
# that pipeline failed under pipefail + set -e and silently killed the
# build right after the grab phase: tree prepared, GMS note printed, no
# image, no error. The signature probe is best-effort ("unknown" just
# means "compose the image") and must never fail a build. This suite runs
# without adb normally, which is how the bug survived it.
echo "-- adb present but failing"
mkdir -p "$WORK/fakeadb"
cat > "$WORK/fakeadb/adb" <<'EOF'
#!/usr/bin/env bash
# adb exists but nothing answers: no device attached
echo "error: no devices/emulators found" >&2
exit 1
EOF
chmod 0755 "$WORK/fakeadb/adb"
if PATH="$WORK/fakeadb:$PATH" build; then
  pass "build succeeds when adb is installed but no device answers"
else
  fail "build died with a failing adb (silent exit after the grab phase?)"; show "$WORK/build.log"
fi
if [ -s "$WORK/out/system.img" ] && grep -q "no GMS provider selected" "$WORK/build.log"; then
  pass "image written past the GMS note with a failing adb"
else
  fail "no image written with a failing adb"
fi
# device reachable, but running an image with no bedrock state to read
cat > "$WORK/fakeadb/adb" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  get-state) echo device; exit 0 ;;
  *) exit 1 ;;   # shell cat of sys-signature fails: not a bedrock image
esac
EOF
chmod 0755 "$WORK/fakeadb/adb"
if PATH="$WORK/fakeadb:$PATH" build; then
  pass "build succeeds when a device answers but has no sys-signature"
else
  fail "build died when the device had no sys-signature"; show "$WORK/build.log"
fi
if [ -s "$WORK/out/system.img" ]; then
  pass "image written when the device has no sys-signature"
else
  fail "no image written when the device has no sys-signature"
fi

echo
if [ "$FAIL" = 0 ]; then echo "test/compose: ALL PASS"; else echo "test/compose: FAILURES"; exit 1; fi

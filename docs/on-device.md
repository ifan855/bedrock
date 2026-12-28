# On-device bedrock

bedrock can run inside the image it built; that is how on-device upgrades,
downgrades and rollbacks work.

## Layout

```
/system/bin/bedrock                 # only if the bedrock package was selected
/system/bin/bedrock-flash           # only if the bedrock-flasher package was selected
/system/bin/bedrock-init.sh         # POSIX-sh first-boot seeder
/system/etc/init/bedrock-init.rc    # runs bedrock-init.sh at sys.boot_completed
/system/etc/bedrock/repos.toml      # repos (name, url, priority) seeded by the image (read-only)
/system/etc/bedrock/world           # installed packages as of build time (deps included, read-only)
/system/etc/bedrock/sys-signature   # system-content signature of this image (read-only)
/system/etc/bedrock/grabbers/       # builtin grabbers (read-only)
/system/etc/bedrock/data-apps/      # bundled /data APKs + manifest.tsv (pkg,ver,pid,file,mode)
/data/bedrock/                      # state, updated by bedrock (read-write)
  ├── world                         # authoritative plan
  ├── repos.json, repos/            # synced repos
  ├── cache/                        # downloaded GSIs, archives and APKs
  ├── staging/                      # composed images awaiting flash
  ├── db/data-apps.json             # /data apps bedrock tracks (see install-modes)
  ├── db/seeded-apps                # "pkg@ver" keys the in-image seeder installed
  ├── current/                      # self-update payload (/current/bedrock)
  └── history.json                  # builds and flashes
```

## How bedrock gets into the image

Only through the packages:

- **`bedrock`** (`bedrock/bedrock.pkg`): selecting it (`bedrock install
  bedrock`) grabs `scripts/bedrock.sh` to `/system/bin/bedrock`. Deliberately
  unpinned (bedrock cannot pin a hash of itself), so such builds need
  `--allow-unpinned` and get whatever the source ref held at build time.
- **`bedrock-flasher`**: likewise installs `/system/bin/bedrock-flash`.

Nothing else installs a bedrock binary. In particular the builder's own
script is *not* auto-copied into the image.

## Where the configuration lives

The builder's `$BEDROCK_HOME` (`world`, `repos.json`, synced `repos/`,
`cache/`, `staging/`, `history.json`) is authoritative for building. But
**every composed image carries a snapshot of that configuration regardless
of whether the `bedrock` package was selected**: `_seed_image_state` writes
`/system/etc/bedrock/{world,sys-signature,repos.toml,grabbers}` (and the
first-boot scripts) into the staging tree before labeling/fs_config, so
the paths are labeled and recorded like any other file. The in-image
`world` is *installed reality*, not the builder's intent: the build records
each package in it as the package is copied into the staging tree, so it
holds the full resolved closure — dependencies included, marked
`explicit: false` at their installed versions — and excludes packages that
contributed no files (all-optional grabs). The builder's own world stays
roots-only intent. `sys-signature` is the plan's system-side
hash; `repos.toml` keeps name/url/**priority**; `grabbers/` carries the
builtin grabbers when the builder could locate them (its own tree, or a
synced repo's). Beside the image (not in it), `system.img.bedrock-meta.json`
records the resolved plan, both world snapshots (`world_snapshot` = builder
intent, `installed_world` = seeded reality) and the /data-app manifest.

Consequences worth knowing: an image built without the `bedrock` package
still describes itself fully, but no bedrock runs on-device until a later
image that selects the package is flashed; and a PC building from its own
`~/.bedrock/world` will happily diverge from the snapshot of an image it
did not build — see the tracking section below.

## Bootstrap

`/data/bedrock` is seeded from the in-image state by whichever runs first:

- the **first-boot service** `/system/bin/bedrock-init.sh` (POSIX sh — a
  stock GSI has no bash/jq, and full on-device bedrock needs both), at
  `sys.boot_completed`, and
- **`bedrock init`** (full bedrock), which the flasher runs on-device after
  the new image boots, or which you run by hand.

Rules: the in-image plan is adopted only when `/data/bedrock/world` is
missing or still the empty default. A non-empty /data plan is authoritative
and is never clobbered — that is what makes on-device plan edits survive a
rebuild+flash of your own image. An adopted world may contain
`explicit: false` dependency entries: resolution starts from the explicit
roots and honours the recorded dependency versions as pins, and
`bedrock remove` prunes implicit entries that nothing explicit requires
any more, so removing a metapackage on-device does not leave its exclusive
dependencies orphaned in the plan. To adopt the plan an image built
*elsewhere* carries (PC A built it, the device already had a different
plan): `bedrock init --force` (or `/system/bin/bedrock-init.sh --force`
where bash is absent). Seeded repos are registered with their build-time
priorities when none are registered (or with `--force`, any that are
missing). `bedrock init` additionally records the /data apps the in-image
seeder installed (see below) into the tracking db.

`bedrock` detects on-device execution (`/system/build.prop` present) and
uses `/data/bedrock` as its home automatically.

## Split self-update

The in-image `/system/bin/bedrock` doubles as a shim (its first lines): it execs `/data/bedrock/current/bedrock`
when that payload exists, falling back to the in-image copy. `bedrock
self-update` writes the new payload to `/data/bedrock/current/` — an ordinary
atomic file write — so it takes effect immediately, no reboot. The shim in
/system changes only when the image changes. `BEDROCK_NO_PAYLOAD=1` bypasses
the payload (debugging).

## How apps are tracked (built here, built elsewhere, flashed by hand)

Tracking is not one database; it is three, and which one matters depends on
the install mode (see docs/install-modes.md):

- **`tracked` (in system.img):** tracked by the *installed world* — every
  resolved package that was actually copied into the image (roots and
  dependencies), recorded during the build into `/system/etc/bedrock/world`
  and into `system.img.bedrock-meta.json` (`installed_world`, alongside the
  builder-intent `world_snapshot` and resolved `plan`).
  There is no on-device registry and no PackageManager enforcement; on the
  next rebuild the app is included iff it is in the then-authoritative
  world. On-device that world comes from the bootstrap rules above; on a PC
  it is that PC's `~/.bedrock/world` — the two diverge silently unless the
  image is flashed through bedrock (flasher `init` / first-boot seeding) or
  `init --force` is used to adopt the image's plan.
- **`lazily_tracked` / live-installed `oneshot` (on /data):** recorded in
  `/data/bedrock/db/data-apps.json` (package, version, package_id,
  install_mode) by whoever installed them — `bedrock build` live installs,
  or `bedrock init` reconstructing rows from the first-boot seeder's
  record. The **flasher does not install /data apps** (the in-image seeder
  does, for every flash path alike) and therefore records nothing. The db
  lives **on the device**: PC bedrock reads it over `adb` (needs `adb root`)
  for `bedrock plan`'s uninstalled-drop check; on-device bedrock reads it
  locally and asks `pm path` directly.
- **First-boot seeding (the install path for every flash):** the image bundles the
  /data APKs under `/system/etc/bedrock/data-apps/`; at `sys.boot_completed`
  `bedrock-seed-apps.sh` installs each once and records `pkg@ver` in
  `/data/bedrock/db/seeded-apps`. `bedrock init` (or PC bedrock over adb,
  as a fallback when the db is absent) joins that record with the in-image
  `manifest.tsv` — which carries install_mode — to rebuild the tracking
  rows. Without that join, a hand-flashed image's /data apps would be
  installed but invisible to bedrock.

`oneshot` rows are recorded when installed but never acted on: uninstalling
a oneshot app is the user's business, per docs/install-modes.md.

## What works on-device

- plan editing: install/remove/upgrade/downgrade/pin (they edit
  `/data/bedrock/world`)
- **live app updates**: /data apps (oneshot, lazily_tracked) install straight
  onto the running system with `pm install -r`. An app-only plan never composes
  a system.img; when the plan's system-content signature matches the running
  image (`/system/etc/bedrock/sys-signature`), apps update live with no image
  either. Only a real system change builds an image — after installing the
  apps live first.
- build: composes into `/data/bedrock/staging`; the **host-system fast path**
  shines here — every grab that the running system can satisfy itself is
  copied off the device's own /system, so a rebuild often needs **no GSI
  download at all**
- flash/apply: same flasher; A/B devices stage the inactive slot, A-only
  devices need a reboot into fastboot

## What does not work on-device

- Installing or removing a *tracked* app in a running system. A running
  Android cannot write /system: install/remove edit the plan; apply composes
  and flashes. There is no live system-APK install.
- Enforcing `tracked` at the package-manager level. tracked is a build-time
  database declaration, not a PackageManager policy. A user with root can
  uninstall anything; treat tracked as "bedrock manages this across updates".

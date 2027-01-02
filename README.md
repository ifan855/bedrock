# bedrock

**A package manager for composing Android system images without compiling Android from source.**

bedrock lets you build a custom Android system.img by composing packages — a base system grabbed from a Google GSI, an optional UI, optional apps — and then flash it. No AOSP tree, no repo sync, no 4-hour build. You describe what you want; bedrock pulls the pieces from a trusted GSI, assembles an image, verifies it, and flashes it.

```sh
bedrock repo add bedrock https://github.com/ifan855/bedrock
bedrock repo sync
bedrock install android@18 aosp-ui
bedrock build -o system.img
bedrock verify system.img
bedrock flash system.img
```

That produces a bootable Android 18 system image with AOSP's UI, on any Treble-compliant device, without touching a line of AOSP source.

---

## Table of contents

- [What bedrock is](#what-bedrock-is)
- [What bedrock is not](#what-bedrock-is-not)
- [How it works](#how-it-works)
- [Install](#install)
- [Quick start](#quick-start)
- [Command reference](#command-reference)
- [Repositories](#repositories)
- [Package files](#package-files)
- [Grabbers](#grabbers)
- [Sources](#sources)
- [Install modes](#install-modes)
- [Upgrading and downgrading](#upgrading-and-downgrading)
- [Self-update](#self-update)
- [Building and flashing](#building-and-flashing)
- [Making it yours](#making-it-yours)
- [Verification](#verification)
- [Security model](#security-model)
- [On-device bedrock](#on-device-bedrock)
- [Repository layout](#repository-layout)
- [Contributing](#contributing)
- [License](#license)

---

## What bedrock is

bedrock is a system-image composer. Its unit of work is a **plan** — a set of packages at pinned versions — and its output is a system.img. Everything in between is dependency resolution, file grabbing, and image assembly.

The core insight is that a GSI already contains everything a working Android system needs: init, the framework, ART, the APEX modules, the system apps. You don't need to build Android to get a working Android system — you need to reassemble one. bedrock's job is to slice a GSI into named, versioned packages and let you recompose them, add to them, or swap parts of them.

- **Base packages** (`android-base`, `android-runtime`, `android-framework`, `android-apex`) are grabbed from a trusted GSI and version-locked to the `android` metapackage. Installing `android@18` pulls all four at version 18.
- **UI packages** (`aosp-ui` and its dependencies — SystemUI, Launcher, Settings, Keyboard) are grabbed from the same GSI, or from another repo.
- **App packages** (WebView, the `google` family, microG) are APKs, grabbed from anywhere a repo points at.
- **Custom ROM repos are just bedrock repos.** If you maintain a ROM, you publish a repo; users add it and receive your updates as package updates.

Because base content comes from a GSI, versions 8 through 18 are all supported from the same tool. Because packages are versioned and pinned, upgrading from Android 15 to 18 is a resolver operation, not a rebuild.

## What bedrock is not

- **Not a full ROM builder.** bedrock produces system.img only. Kernel, boot, vendor, odm, firmware, device trees, and vbmeta are out of scope — you supply those, or your device already has them.
- **Not a source-free way to patch AOSP.** You can swap, add, remove, and recombine what a GSI ships. You cannot change framework code. If you need to modify AOSP behavior, build from source.
- **Not for non-Treble devices.** GSI-based boot requires Project Treble. bedrock assumes a Treble-compliant device, full stop. There is no compatibility shim for pre-Treble hardware.
- **Not a package manager for running systems in the traditional sense.** bedrock composes images and never writes into a live /system. It can run on-device and stage updates; app-only updates are installed straight onto /data without an image. (See [On-device bedrock](#on-device-bedrock).)

## How it works

```
  repo (git)                    plan                    image
  ┌──────────────┐         ┌──────────────┐        ┌──────────────┐
  │ bedrock/     │  sync   │ world        │ build  │ system.img   │
  │  *.pkg       │ ──────► │ android@18   │ ─────► │              │
  │ sources.toml │         │ aosp-ui@18   │        │  /system/... │
  │ grabbers/    │         └──────────────┘        └──────────────┘
  └──────────────┘                │                       │
        ▲                         │ verify                │ flash
        │                         ▼                       ▼
        │                  ┌──────────────┐        ┌──────────────┐
        └──── sync ────────│ checks:      │        │  flasher     │
                           │  xattrs      │        │  A/B or      │
                           │  fs_config   │        │  recovery    │
                           │  layout      │        └──────────────┘
                           └──────────────┘
```

1. **Repos** are git repositories containing a `bedrock/` directory of package files, a `sources.toml`, and optionally `grabbers/`. `bedrock repo add` registers one; `bedrock repo sync` fetches it.
2. **Packages** are versioned recipes. Each version says what to grab, from where, and where to put it. Dependencies are declared per version.
3. **The plan** (called the *world*) is the set of packages at pinned versions that the next build will contain. `install`, `remove`, `upgrade`, `downgrade`, and `pin` edit the plan. None of them touch an image. The builder's world records only the packages you selected (intent, `explicit: true`); dependencies are resolved at plan/build time. The world *seeded into the image* is different — it is installed reality, recorded package-by-package as the build copies each one in: dependencies included (`explicit: false`, at the versions actually installed), and packages whose grabs all matched nothing (optional grabs) excluded, since the image does not contain them.
4. **Build** resolves the plan, runs each package's grabber against its source, and assembles a system.img from the staging tree.
5. **Verify** checks that the produced image is bootable: every file has a SELinux label, every file's uid/gid/mode/caps match what the policy expects, and the partition layout is coherent.
6. **Flash** hands the image to the flasher, which detects whether the device is A/B or A-only and stages it accordingly.

The plan is the only state that matters. Everything else is cache.

## Install

### On a PC (build host)

bedrock is a shell script. Fetch it and run it.

```sh
curl -fsSL https://raw.githubusercontent.com/ifan855/bedrock/main/scripts/bedrock.sh | sh
```

This installs bedrock into `~/.local/bin` (or `$BEDROCK_HOME/bin`) and creates `~/.bedrock`. Requires:

- bash ≥ 5
- `curl`, `jq`, `tar` with xattr support (`--xattrs`)
- `simg2img` for GSIs that ship a sparse image, and one filesystem reader:
  `debugfs` (e2fsprogs) for ext4 and `fsck.erofs` (erofs-utils) for erofs.
  Neither needs root or `/dev/fuse`; `fuse2fs`/`erofsfuse` are only needed if
  you opt into the mount backend
- `mkfs.erofs` or `make_ext4fs` for writing images
- any C compiler for the AVB footer signer (`tools/bedrock-avb.c` — a single
  freestanding file with no dependencies: no libc, no OpenSSL, no python). The
  build compiles it automatically on first use; `make -C tools` builds it by
  hand. Without it `build` refuses rather than ship an image DSU cannot
  mount (pass `--no-avb-footer` for a direct-flash-only image). The
  `bedrock-avb` package ships a prebuilt arm64 binary into images so
  on-device builds can sign too
- **optional but recommended:** `bedrock-dedup` (in `tools/`; build with `make`, needs libext2fs headers — Arch: `e2fsprogs`, Debian: `libext2fs-dev`). AOSP's builder stores the source GSI with ext4 `shared_blocks` and sparse zero regions — 2.22 GiB of content in a 1.77 GiB fs on the pinned Android 13 arm64 GSI — while a composed image written by mke2fs stores every byte physically. The utility re-maps duplicate blocks, punches holes for zero runs, sets the same feature flag and shrinks the image file; `build` runs it automatically when it is on PATH and reconciles with e2fsck afterwards (opt out with `--no-dedup`)
- ~4 GB free disk for the GSI cache (the downloaded zip plus its extracted images and the subtrees dumped from them, held for the duration of a build)

### On a device

Every composed image carries a snapshot of the build configuration — plan, repos, signature, grabbers — in `/system/etc/bedrock/`, whether or not you add the `bedrock` package. The bedrock *binary* itself (`/system/bin/bedrock`, plus `/system/bin/bedrock-flash`) lands in the image only when you select the `bedrock` package (`bedrock install bedrock`), which grabs it from the repo. Runtime state lives in `/data/bedrock`. See [On-device bedrock](#on-device-bedrock).

## Quick start

### Build a system image on your PC

```sh
# 1. Register the default repo
bedrock repo add bedrock https://github.com/ifan855/bedrock

# 2. Sync it (downloads package files and sources.toml; does not download GSIs)
bedrock repo sync

# 3. Inspect what's available
bedrock search android
bedrock info android@18

# 4. Plan an install
bedrock install android@18 aosp-ui@18

# 5. See exactly what the build will do
bedrock plan

# 6. Compose the image
bedrock build -o system.img

# 7. Check it
bedrock verify system.img

# 8. Flash it
bedrock flash system.img
```

The first build downloads the GSI referenced by `android@18` (about 1 GB) into the cache, unpacks and converts it once, and reuses those extracted images for every grab in the build; they are removed with the downloaded entry when the build finishes, unless you pass `--cache`, in which case later builds reuse them too.

### Build from your own GSI

You do not have to accept the URL a repo pins. Point the build at your own GSI — a URL, or a path to a GSI zip or a bare `system.img` — and every `gsi` source in the plan reads from it instead:

```sh
bedrock build --gsi https://example.org/my-gsi.zip -o system.img
bedrock build --gsi ./out/system.img -o system.img       # a local file, no URL
bedrock build --gsi https://example.org/my-gsi.zip --gsi-sha256 <hex> -o system.img
```

Nothing else changes: the packages, the identity, the signing keys and the plan stay the repos'. `--gsi` replaces the bytes, not the recipe — which is how you build your OS on a base you made yourself. Without `--gsi-sha256` the download is accepted and the hash printed, so the next build can pin it.

### Add an app

```sh
bedrock install aosp-webview@18
bedrock apply               # plan → build → verify → flash, one step
```

On-device (or with a device attached over adb), app packages install straight onto /data — an app-only plan never composes a system.img at all.

### The full experience: Google apps

The default repo ships a complete Google family grabbed from Google's GMS-flavored GSI — Play Services (`google-gmscore`), the **Play Store** (`google-vending`), Calendar, Contacts with the account sync adapter, the Google text-to-speech engine, and the GMS extension services Play Services needs. One metapackage pulls it all in:

`aosp-apps` bundles the remaining AOSP apps (Camera, Gallery, Dialer, Contacts, Calendar, Clock, Messaging, Music, DocumentsUI and the Tier 2 additions) from the plain GSI, and the Tier 0 providers/telephony plumbing rides along with `android` itself:

```sh
bedrock install android@18 aosp-ui@18 aosp-apps@18 google@18
bedrock plan                # review what lands in the image
bedrock apply
```

If you want a de-Googled device instead, `microg` is the open reimplementation (microG Services + FakeStore as the Play Store shim) and conflicts with `google` — a plan contains exactly one of the two, or neither.

### Use a custom ROM

```sh
bedrock repo add myrom https://example.com/myrom-bedrock-repo
bedrock repo sync myrom
bedrock upgrade
bedrock plan
bedrock apply
```

### Downgrade on a device with bedrock installed

```sh
bedrock install android@15 aosp-ui@15
bedrock plan                # warns: 3 apps have minSdk > 15 and will be removed
bedrock apply               # stages the image; flasher writes the inactive slot
```

## Command reference

bedrock is a single command with subcommands. Every subcommand exits nonzero on failure and prints a machine-readable result under `--json`.

### Repositories

| Command | What it does |
| --- | --- |
| `bedrock repo add NAME URL [--priority N] [--key FILE]` | Register a repository. `priority` breaks ties when two repos ship the same package. |
| `bedrock repo remove NAME` | Unregister. Does not delete cached data. |
| `bedrock repo list` | Show registered repos, priorities, and last-synced times. |
| `bedrock repo sync [NAME...]` | Fetch package files and sources.toml from one or all repos. Does not download GSIs. |
| `bedrock repo priority NAME N` | Change a repo's priority. |

### Querying

| Command | What it does |
| --- | --- |
| `bedrock search QUERY` | Search package names and descriptions across synced repos. |
| `bedrock info PKG[@VER]` | Show package metadata, available versions, dependencies, and what files it contributes. |
| `bedrock list [--available\|--installed\|--upgradable]` | List packages. |
| `bedrock files PKG[@VER]` | Show the exact file list this package puts into the image. |
| `bedrock depends PKG[@VER]` | Show the resolved dependency tree. |
| `bedrock rdepends PKG[@VER]` | Show what depends on this package. |

### Editing the plan

| Command | What it does |
| --- | --- |
| `bedrock install PKG[@VER]...` | Add packages to the plan. `@VER` pins; bare name lets the resolver choose. |
| `bedrock remove PKG...` | Remove packages from the plan. |
| `bedrock upgrade [PKG...]` | Upgrade specified packages (or all) to the newest available compatible version. |
| `bedrock downgrade PKG@VER` | Downgrade a package to a specific version. |
| `bedrock pin PKG@VER` | Hold a package at its current version; the resolver will not upgrade it. |
| `bedrock unpin PKG` | Release a pin. |

None of these commands build or write an image. They edit `~/.bedrock/world` (or `/data/bedrock/world` on-device).

### Building

| Command | What it does |
| --- | --- |
| `bedrock plan [--json]` | Dry-run. Print what build would produce: packages installed, upgraded, removed, and any warnings. This is the honesty surface — minSdk conflicts, framework API mismatches, data-loss predictions, and size estimates all appear here. |
| `bedrock build [-o FILE] [--cache] [--format ext4|erofs|auto] [--sparse] [--allow-unpinned] [--no-live-apks]` | Compose a system.img from the plan. Default output is `$BEDROCK_HOME/staging/system.img`. /data apps are installed live when a device is reachable: an app-only plan needs no image at all, and a mixed plan live-installs first. `--no-live-apks` forces the image-only path. |
| `bedrock verify FILE` | Check an image for bootability: SELinux labels, fs_config, layout. |
| `bedrock diff A.img B.img` | Show what differs between two images — file additions, removals, and changes. |

### Flashing and recovery

| Command | What it does |
| --- | --- |
| `bedrock flash FILE` | Hand an image to the flasher. The flasher detects the device's update mechanism and flashes accordingly. |
| `bedrock apply [--no-flash]` | plan → build → verify → flash in one step. `--no-flash` stops before flashing. |
| `bedrock history` | Show past builds and flashes with IDs. |
| `bedrock rollback [ID]` | Re-flash a previous image and restore its plan. |

### Maintenance

| Command | What it does |
| --- | --- |
| `bedrock self-update` | Update bedrock itself. See [Self-update](#self-update). |
| `bedrock gc` | Remove cached GSIs and staging images not referenced by the current plan or history. |
| `bedrock doctor` | Check the environment: required tools present, cache healthy, repos synced, device reachable. |
| `bedrock version` | Print version. |

### Conventions

- `install` never writes to an image. Only `build` and `flash` (and `apply`, which does both) touch images or slots.
- `plan` is where warnings live. If you run `apply` without reading `plan`, you accept its warnings. Use `--json` to script around them.
- `@VER` is an exact pin. Bare names resolve to the newest version compatible with the rest of the plan.
- Exit codes follow the usual convention: 0 success, 1 generic error, 2 plan conflict, 3 verification failure, 4 flash failure.

## Repositories

A bedrock repository is a git repository with a `bedrock/` directory. That's the whole requirement.

```
<repo>/
├── bedrock/                    # package files, one per package
│   ├── android.pkg
│   ├── android-base.pkg
│   └── ...
├── sources.toml                # named sources (GSI URLs, archives) referenced by packages
├── repo.toml                   # repo metadata: name, priority, signing key
├── grabbers/                   # optional custom grabbers
│   └── my-grabber.sh
└── README.md
```

The default repo — [ifan855/bedrock](https://github.com/ifan855/bedrock) — ships the core packages, the AOSP Tier 0 system plumbing (`aosp-providers`, `aosp-telephony`, `aosp-system-apps`), the AOSP UI (`aosp-ui`) and app (`aosp-apps`) bundles, the `google` family and `microg`, and bedrock itself, covering Android 8 through 18.

### Adding a repository

```sh
bedrock repo add myrom https://example.com/myrom-bedrock-repo --priority 50
bedrock repo sync myrom
```

Priorities matter when two repos ship a package with the same name. Higher priority wins. Equal priority is an error, not a silent pick — the resolver refuses to guess.

### Authoring a repository

If you maintain a custom ROM, publishing a repo is how your users get your updates:

1. Create a git repository with a `bedrock/` directory.
2. Add package files for the packages you want to ship — your UI, your apps, or overrides of base packages.
3. Add a `sources.toml` with the URLs and hashes of any sources your packages reference.
4. Optionally add `grabbers/` for custom sources.
5. Tell your users to `bedrock repo add yourrom <url>`.

Updates are git pushes. When your users run `bedrock repo sync && bedrock upgrade`, they get your new versions. Going from your UI version 1 on Android 15 to your UI version 2 on Android 18 is a single `bedrock install android@18 my-ui@2` and `bedrock apply`.

## Package files

A package file is a TOML file named `<package-name>.pkg` in a repo's `bedrock/` directory. It defines one package, all of its versions, and for each version what to grab, from where, and where to put it.

```toml
schema = 1

[package]
name        = "android-framework"
description = "Android framework jars and services"
license     = "Apache-2.0"

[[version]]
id      = "*"
depends = []

[[version.grab]]
source = "gsi:$version"
from   = "/system/framework"
to     = "/system/framework"
mode   = "tree"
```

### Fields

**`[package]`** — identity and metadata. `name` must match the filename stem, and `license` names the license of the content the package delivers — not bedrock's own (see [License](#license)).

**`[[version]]`** — one per supported version. `id` is a version string (`"8"`, `"18"`) or `"*"` for a rule that applies to every version the package has a source for. When `id = "*"`, `$version` in any string field is substituted with the concrete version at sync time.

- `depends` — a list of `name@ver` (exact pin) or `name` (resolver picks the newest compatible version). Use exact pins for version-locked base packages.
- `compat` — declared framework API window: `{ framework_min = 18, framework_max = 18 }`. The resolver refuses to install a package outside its window.
- `conflicts` — packages that cannot coexist with this one.
- `overrides` — `["other"]`: this package deliberately writes paths `other` also writes. Without it, two packages writing the same path with different content is a build error naming both (see [write collisions](#write-collisions)). The declaration is symmetric and order-independent: either side may declare it.
- `sign` — which key in the repo's `[signing]` table replaces an APK's signature (see [Signing](#signing)). Default: leave the APK exactly as it came.
- `privapp_package` / `privapp_permissions` — the APK's package name and the permissions it needs as a privileged app. Together they generate `privapp-permissions-<package>.xml`; they are required for a priv-app this repo adds when the image enforces privapp permissions (see [Privileged permissions](#privileged-permissions)).

**`[[version.grab]]`** — one per file, directory, or APK the version contributes. A version can have any number of grab entries.

- `source` — a named source from `sources.toml` (`"gsi:18"`), or an inline table `{ kind = "apk", url = "...", sha256 = "..." }`. APKs and single files from fetchable URLs are fetched by bedrock itself (download, sha256-verified, cached); no grabber is involved. `$version` is substituted.
- `type` — `file` (default), `tree` (a directory), or `apk`.
- `from` / `to` — path inside the source and path inside the image. Both are absolute (with `partition`, `to` may be relative to the container).
- `partition` — optional: the container the grab lands in (`system`, `app`, `priv-app`, `product`, `product/app`, `product/priv-app`, `system_ext`, `system_ext/app`, `system_ext/priv-app`, `data`). bedrock derives `to` and (unless given) `from` from it, so a package does not repeat `/system/priv-app` in every grab. `data` also implies `type = "apk"` and `install_mode = "oneshot"`. Omitting it keeps explicit paths. See [Repository layout](#repository-layout) / docs/layout.md.
- `include` / `exclude` — globs applied to tree grabs. An empty include means everything.
- `install_mode` — for APKs: `oneshot`, `tracked`, or `lazily_tracked`. See [Install modes](#install-modes).
- `args` — free-form table passed to the grabber as `GRAB_ARGS`. Grabber-specific.

### Examples

**A version-locked metapackage.** `android` contributes no files of its own; it exists to pin the base packages together.

```toml
schema = 1

[package]
name        = "android"
description = "Android base system"
license     = "Apache-2.0"

[[version]]
id      = "18"
depends = [
  "android-base@18",
  "android-runtime@18",
  "android-framework@18",
  "android-apex@18",
]

[[version]]
id      = "17"
depends = [
  "android-base@17",
  "android-runtime@17",
  "android-framework@17",
  "android-apex@17",
]
```

**A package whose shape changes across versions.** ART lives in different places before and after Android 10, so `android-runtime` has real per-version entries.

```toml
schema = 1

[package]
name        = "android-runtime"
description = "ART: libart, dex2oat, app_process"
license     = "Apache-2.0"

[[version]]
id      = "8"
depends = []

[[version.grab]]
source  = "gsi:8"
from    = "/system/lib64"
to      = "/system/lib64"
type    = "tree"
include = ["libart*", "libdex*", "libandroid_runtime*"]

[[version.grab]]
source  = "gsi:8"
from    = "/system/bin"
to      = "/system/bin"
type    = "tree"
include = ["dex2oat", "app_process*"]

[[version]]
id      = "12"
depends = ["android-apex@12"]

# ART is an APEX from Android 12: in the image it is the packaged *file*
# com.android.art.apex (or .capex), never the /system/apex/com.android.art
# directory — that is a mount point apexd creates at boot, so grabbing it
# fails with "path not found in the GSI". android-apex@12 already grabs the
# whole /system/apex tree with the real filenames; this grab is the explicit
# form, and the gsi grabber resolves either suffix to what the image carries.
[[version.grab]]
source = "gsi:12"
from   = "/system/apex/com.android.art.apex"
to     = "/system/apex/com.android.art.apex"
type   = "file"
```

**An APK package.** Install mode determines how bedrock tracks it.

```toml
schema = 1

[package]
name        = "aosp-systemui"
description = "AOSP SystemUI"
license     = "Apache-2.0"

[[version]]
id      = "18"
depends = ["android@18"]
compat  = { framework_min = 18, framework_max = 18 }

[[version.grab]]
type         = "apk"
source       = "gsi:18"
from         = "/system/system_ext/priv-app/SystemUI/SystemUI.apk"
to           = "/system/system_ext/priv-app/SystemUI/SystemUI.apk"
install_mode = "tracked"
```

**A UI metapackage.** `aosp-ui` exists to bundle the pieces that make a usable home screen.

```toml
schema = 1

[package]
name        = "aosp-ui"
description = "AOSP user interface bundle"
license     = "Apache-2.0"

[[version]]
id      = "18"
depends = [
  "aosp-systemui@18",
  "aosp-launcher@18",
  "aosp-keyboard@18",
  "aosp-settings@18",
]
```

### Schema

Package files are validated when the repo is synced: the parser refuses unknown fields where it can, every grab must resolve to a source and a destination, and unknown `partition` values are a sync error. There is no separate JSON Schema to validate against — `test/repo/run.sh` (repo sync + resolver against this repo) is the validation gate.

## Grabbers

Grabbers are optional preprocessors. bedrock itself handles the two source shapes that need no pre-processing — APKs and single files from fetchable URLs — natively: download into the cache (keyed by sha256), verify the hash, place the file. A grabber runs only when a source needs pre-processing, or when a grab names one explicitly. bedrock ships two:

| Grabber | Source kind | What it does |
| --- | --- | --- |
| `gsi` | `gsi` | Downloads a GSI zip, unzips it once and extracts files from the cached, converted system image, reading each inode's uid/gid/mode and file capabilities into `$GRAB_META` instead of needing a mount. |
| `github` | `github` | Downloads a repository archive at a ref and extracts a path from it. Used for bedrock's own package and for third-party repos that pull from git. |

Anything else — a URL that needs decoding, an archive in an exotic format, a paid CDN — is a custom grabber. Sources of kind `apk` or `file` never invoke one; the grabber names `apk` and `file` are honoured as legacy aliases of the native path, so older third-party repos keep working.

### Writing a grabber

A grabber is an executable shell script in `grabbers/`. bedrock runs it with everything it needs in the environment, and it writes its output into `$OUT`.

```
SOURCE_KIND      # gsi | github | apk | file | ...
SOURCE_URL
SOURCE_SHA256
GRAB_FROM        # /system/framework
GRAB_TO          # /system/framework
GRAB_MODE        # file | tree
GRAB_INCLUDE     # newline-separated globs (empty = all)
GRAB_EXCLUDE     # newline-separated globs
GRAB_ARGS        # JSON object, grabber-specific
ANDROID_VERSION  # 18
OUT              # destination directory (staging tree)
GRAB_META        # optional file to declare ownership/mode/caps (see below)
CACHE            # shared cache directory, keyed by sha256
```

A grabber must:

1. **Verify the source hash** against `SOURCE_SHA256` before using it. Fail loudly on mismatch. (The native path does this for apk/file sources.)
2. **Preserve metadata.** SELinux labels (`security.selinux`) and fs_config (uid, gid, mode, capabilities) must travel with the files. Use `tar --xattrs --xattrs-include='*'` or an equivalent that does not strip them. Do not use plain `cp` — it loses labels.
3. **Declare what only you can see.** An unprivileged extraction cannot `chown`, so a tarball's uid/gid is lost by the time bedrock looks at the staging tree, and capabilities live in xattrs that many extractors drop. The grabber saw the source: it may write `$GRAB_META` with one line per path it produced, and bedrock uses that instead of `stat`:

   ```
   <path> <uid> <gid> <mode> [capabilities=0x..] [context=<selinux label>]
   ```

   `<path>` is relative to the grab's destination (`.` means the destination itself), so a grab of `/system/bin` that declares `init 0 2000 755` produces `/system/bin/init 0 2000 755` in fs_config. A grabber that also declares `context=` gives bedrock the source's own SELinux label for the path, and the built image is relabeled with it verbatim after mkfs (`debugfs ea_set`, one process) — the composed image then carries exactly the labels the GSI had, no `matchpathcon` and no privilege needed. The shipped `gsi` grabber does exactly this: it reads uid/gid, mode, `security.capability` and `security.selinux` back out of the image it just extracted (batched `debugfs stat` plus an `ea_get` pass for contexts too long for `stat` to print, one process per pass for the whole subtree), because an unprivileged extraction cannot carry any of them itself. `0x..` is the permitted capability mask, exactly as fs_config wants it (not the raw xattr). Only the package that ends up owning a path may describe it — a file another package overrode keeps the winner's metadata. Nothing else about the build changes if a grabber writes nothing.
4. **Write only into `$OUT`.** Never modify `$CACHE` or anything outside `$OUT`.
5. **Exit nonzero on any failure.** bedrock aborts the build.

The `gsi` grabber is the reference implementation. It downloads the GSI into `$CACHE` (keyed by sha256), unzips and converts a sparse image to raw if needed — once per source, with the extracted images kept in the cache entry and reused by every grab — and reads the requested path out of them, resolving `/system/...` against whichever layout the system.img uses; each path dumped out of an image is itself cached in the entry, so the dozens of grabs a plan makes of the same directories read the image once and copy out thereafter: Google's GSI zips ship a **device-root** image (image root = device root `/`, compatibility symlinks beside the real tree under `system/`), older GSIs and third-party zips ship **system-as-root** (image root = /system). See [Which layout the system.img uses](docs/layout.md#which-layout-the-systemimg-uses). Two backends, and the default needs neither root nor `/dev/fuse`:

| Backend | How | Needs | Carries |
| --- | --- | --- | --- |
| `extract` (default) | `debugfs` (ext4) / `fsck.erofs` (erofs) reads the filesystem and writes the files out | e2fsprogs or erofs-utils | content, modes, mtimes, and — declared through `$GRAB_META` — the image's real uid/gid and file capabilities |
| `mount` | `fuse2fs` / `erofsfuse` mount read-only, then `tar --xattrs` | FUSE | everything above plus xattrs: SELinux labels and file capabilities |

Pick one with `bedrock build --gsi-backend mount` or `BEDROCK_GSI_BACKEND=mount`. Extraction is the default because it works in the environments a build actually runs in — a container, CI, a phone — where a FUSE mount is unavailable or needs privileges nobody should have to grant. What extraction cannot *copy* is xattrs, and the two that matter are both recovered without a mount: SELinux labels are assigned at image build from the image's own `file_contexts` (see [Where the policy comes from](#where-the-policy-comes-from)), and file capabilities are read straight out of the inode — `debugfs stat` prints `security.capability` — and declared in `$GRAB_META`, which is exactly what `fs_config` consumes. `mount` is still the more literal reading, and the one to pick when you want the source's labels byte for byte, including paths the packaged policy does not describe.

### Custom grabbers

A repo can ship its own grabbers in `grabbers/`. They are available to packages in that repo after `bedrock repo sync`. Grabbers from a URL are also supported: a package's `[[version.grab]]` can specify a `grabber = "https://..."` field, which bedrock fetches and executes. This is intended — a ROM author who needs a new source can ship the grabber with the repo. See [Security model](#security-model) for the trust implications.

## Sources

`sources.toml` is the repo-level index of sources that packages reference by name. It exists so that thirty packages don't each repeat the same GSI URL.

```toml
schema = 1

[sources."gsi:18"]
kind    = "gsi"
url     = "https://dl.google.com/developers/android/18/gsis/arm64/gsi_arm64.tgz"
sha256  = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
arch    = "arm64"
grabber = "gsi"
```

Any package in the repo can then say `source = "gsi:18"`. For a source used by exactly one package, inline it instead:

```toml
[[version.grab]]
source       = { kind = "apk", url = "https://example.com/MyApp.apk", sha256 = "..." }
to           = "/system/priv-app/MyApp/MyApp.apk"
install_mode = "tracked"
```

Pin the hash for every source. GSI URLs are not permanent — Google has retired old artifacts — and a repo that pins hashes can keep working by mirroring. A repo without hashes breaks silently when a URL rots.

The default repo pins the direct `dl.google.com` artifact for every GSI it ships (Android 13-18), with the sha256 Google publishes on the GSI releases page. Android 8-12 artifacts are retired upstream; those entries carry `url = ""` until a mirror is pinned.

## Install modes

APK packages declare an install mode on their grab entry.

### `oneshot`

Install once. Not tracked. If the user uninstalls it on-device, bedrock does not know and does not reinstall it on the next image. Use for apps that are baked into the image and never managed.

### `tracked`

Install the APK and record it in bedrock's database. bedrock manages it: updates come from bedrock, not from the package manager on-device. The app cannot be uninstalled without `bedrock remove`. Version changes are bedrock's decision, not the system's. Use for system apps you want to control — SystemUI, Launcher, Settings.

### `lazily_tracked`

Install the APK and record it. If the app is uninstalled on-device, or if its on-disk version suddenly changes (someone sideloaded an update), bedrock drops the record and stops managing it. Use for optional apps where user choice is fine — WebView, Gapps packages.

Install mode is a build-time declaration. On-device enforcement of `tracked` depends on how much control bedrock has over the running system; see [On-device bedrock](#on-device-bedrock).

### Live installs

`oneshot` and `lazily_tracked` APKs land on /data, and /data is writable while the system runs — so they never require an image. When a device is reachable (bedrock running on the device, or a PC with the device over adb), `bedrock build` and `bedrock apply`:

- **app-only plan** — every grab is a /data app: the APKs are installed directly (`pm install` / `adb install -r`) and **no system.img is composed at all**.
- **system unchanged** — the plan's system side matches the running image (each build seeds a content signature into the image): apps install live, no image.
- **mixed plan** — the /data apps install live **first**, then the image is composed; apps already installed live are dropped from the bundled manifest, so the image's first-boot seeder does not reinstall them. (The flasher never installs /data apps — the seeder is the only post-flash installer.)

`--no-live-apks` forces the old image-only path. Without a reachable device, everything behaves as before (apps bundled into the image for the seeder, and staged next to it).

## Upgrading and downgrading

Because base packages are version-locked and every package declares its version, moving between Android versions is a plan edit, not a rebuild.

### Upgrade

```sh
bedrock install android@18 aosp-ui@18
bedrock plan
bedrock apply
```

`plan` shows every package that will be installed, upgraded, or removed. Read it before `apply`. It warns about:

- Packages that cannot be installed on the target framework version (declared compat window or APK minSdk).
- Packages that will be removed because no compatible version exists.
- Packages whose data is likely to be lost (see below).
- Image size change.

### Downgrade

Downgrading is the same operation in reverse:

```sh
bedrock install android@15 aosp-ui@15
bedrock plan
bedrock apply
```

Downgrades lose data in ways upgrades do not. Android's framework databases, encryption keys, and app data are versioned, and a package built against a newer framework may have migrated its data in a way an older framework cannot read. bedrock predicts this per app and tells you in `plan`:

- **Cannot install.** APKs whose minSdkVersion exceeds the target framework version are removed. This is exact.
- **Likely data loss.** Apps whose targetSdkVersion or compileSdkVersion is newer than the target framework, or whose versionCode would decrease. bedrock offers to wipe their data during the flash. This is heuristic — treat it as a warning, not a guarantee.
- **Everything else.** bedrock preserves app data across the flash. Framework data may still not survive; keep a backup.

Downgrades require an unlocked bootloader with verified boot disabled. Android Verified Boot has a rollback index in vbmeta; flashing an older image with a lower index is refused by the bootloader, or on some devices bricks. bedrock checks for this during flash and refuses to proceed on a locked device. This is a device property, not something bedrock can work around.

### Pinning

```sh
bedrock pin android-runtime@18
bedrock upgrade
```

Pinned packages are held at their current version. `upgrade` will not move them, and the resolver will not pick versions that require moving them.

## Self-update

bedrock does not write to /system. It composes images. So self-update is an image update, and it uses the same mechanism as every other update:

1. The `bedrock` package in a repo gets a new version.
2. The running bedrock installs the new `bedrock` package, which composes a new image whose `/system/bin/bedrock` is the new script.
3. The image is verified and handed to the flasher, which stages it in the inactive slot (or stages it for recovery flashing).
4. On reboot, the new bedrock runs.

No special casing. The old bedrock only needs to be functional enough to compose and stage, which it is.

### Instant self-update (optional)

For a no-reboot self-update, bedrock supports a split layout: the in-image `/system/bin/bedrock` doubles as a shim (its first lines) and execs `/data/bedrock/current/bedrock` when a payload exists, falling back to the in-image copy. A new image carries whatever bedrock the `bedrock` package grabbed at build time (see [On-device bedrock](#on-device-bedrock)), so after a rebuild+flash the in-image copy and the payload can legitimately be different versions; the payload wins while both exist. The payload lives in /data, where updates are ordinary file writes — download to a new directory, fsync, atomically rename.

```sh
bedrock self-update          # updates the /data payload only; takes effect immediately
```

In this mode the shim in /system changes only when the image changes, and the payload changes whenever bedrock updates itself. The two can be at different versions; the shim is compatible with any payload version it has been built against.

This is opt-in because it adds a component and a version-skew surface. If you don't need instant updates, use the image-path update and nothing else.

## Building and flashing

### Build

```sh
bedrock build -o system.img
```

`build` resolves the plan, runs each package's source handling in dependency order, assembles a staging tree, and writes the image. APKs and single files from fetchable URLs are fetched natively (download, sha256-verified, cached); GSI and github sources run their grabbers. Between the staging tree and the image, in this order: the plan's [identity](#identity) is written into every `build.prop`, [priv-app whitelists](#privileged-permissions) are generated, APKs a package asked for are [re-signed](#signing), the repo's [SELinux fragments](#selinux) are appended, and every path is labeled from the image's own `file_contexts` and recorded in `fs_config` with the ownership the build could [actually establish](#ownership). Files a package adds (third-party APKs, custom files) are labeled against the file_contexts of the Android version in the plan; files that already carry a label keep it.

`--gsi URL|PATH` builds from a GSI you name instead of the ones the repos pin (see [Build from your own GSI](#build-from-your-own-gsi)), and `--gsi-backend extract|mount` chooses how that image is read (see [Grabbers](#grabbers)).

Before composing anything, `build` applies the live-update rule: /data apps are installed straight onto the device when one is reachable — an app-only plan or an unchanged system side means **no system.img is prepared at all**; a mixed plan live-installs first and then composes. See [Install modes](#install-modes).

The image is written in the format the target device expects — sparse ext4 or erofs — based on the device's system partition. On a PC with no device attached, build uses the format of the source GSI unless `--format` is given. `--sparse` asks for an Android sparse ext4 image (fastboot-friendly, but nothing that mounts the file — `verify`, `diff` — can read it back; the default is raw). `--allow-unpinned` builds against sources with an empty `sha256`, which is otherwise refused. `--max-size SIZE` (bytes, or `N K/M/G`) is a hard ceiling for devices that refuse over-budget images — a fixed-size system partition refuses the flash, and a DSU install is /data-backed: gsid refuses it unless `free(/data) > image size + one full super partition`, which fails silently and reads as "DSU boots the original OS". mke2fs clamps its sizing to fit and the artifact is checked against the ceiling for every builder; when the content itself cannot fit, `build` refuses with the levers that shrink content. `--no-odex` drops AOT caches (`oat/` dirs, `*.odex`, `*.vdex` — all re-derived on first boot; ~80 MiB on the pinned Android 13 GSI, more when the base carries preoptimized apps) and `--no-bundle` skips the /data APK bundle. As the final step `build` appends the AVB hashtree footer the image needs to be DSU-bootable at all (see the verified-boot note below; `--no-avb-footer` skips it, `--sparse` cannot carry it). `--format erofs` needs a device kernel with EROFS support (most Treble-era 4.14 kernels lack it) — a kernel that cannot mount erofs bootloops no matter what the image contains, so `build` notes it and `doctor` reports it; ext4 has no such requirement.

Build says what it could not do instead of shipping a silent hole: a grab marked optional that matched nothing is skipped, and a package whose grabs *all* matched nothing is reported as `contributed no files`.

### Plan

```sh
bedrock plan            # what build would do, and the warnings that matter
bedrock plan --json
```

`plan` is free (it never downloads) and is where the diagnostics live: sources whose URL Google retired (`WARNING`), and notes for unpinned sources and for optional grabs — each listing the packages affected. Exit code 2 means the plan has a conflict.

### Flash

```sh
bedrock flash system.img
```

`flash` delegates to the flasher. The flasher:

1. **Detects the device's update mechanism.** A/B devices get the new image written to the inactive slot and the slot marked active on reboot. A-only devices get the image staged in /data or /cache and a reboot into recovery/fastboot, which flashes it.
2. **Checks the bootloader state.** Locked bootloader + downgrade = refuse (see [Downgrade](#downgrade)). Locked bootloader + upgrade with a newer rollback index = refuse unless `--force`.
3. **Checks the target partition layout.** `system`, `system_ext`, and `product` are written where the device expects them. On devices where system_ext and product are separate partitions, the flasher requires the build to have produced them (see [Repository layout](#repository-layout) note on system_ext).
4. **Verifies the image hash before writing.** A corrupted transfer is refused, not flashed.
5. **Runs `bedrock init` on-device after the new image boots** (best-effort). It does not install /data apps — the image bundles them and its first-boot init seeder installs them on /data.

### Flash modes

```sh
bedrock flash --slot a system.img       # explicit slot (A/B)
bedrock flash --recovery system.img     # force recovery flashing (A-only)
bedrock flash --dry-run system.img      # show what would be written, write nothing
```

## Making it yours

Assembling someone else's GSI is not the goal — a ROM is a thing with its own name, its own identity, its own set of privileged apps. These are the parts of the image bedrock takes control of, and the parts it deliberately does not.

### Identity

A repo declares the identity its builds carry, in `repo.toml`:

```toml
[identity]
brand       = "Acme"
product     = "acme_os"
device      = "acme_one"
model       = "Acme One"
build_id    = "ACME.20261228"
incremental = "2026122801"
type        = "user"
tags        = "release-keys"
```

`build` writes these into every `build.prop` in the image and derives the rest — `ro.product.<part>.*`, `ro.<part>.build.fingerprint`, `ro.build.fingerprint` as `brand/product/device:release/id/incremental:type/tags`, `ro.debuggable` from `type`, `ro.control_privapp_permissions` from `type`. The Android version, SDK level, security patch, zygote ABI and build flavour are **not** settable: they describe the code in the image, and claiming otherwise is a lie the framework acts on. Declaring one is an error, not a warning.

Every repo in the plan may declare `[identity]` — a ROM is often one base repo plus an app repo — and two repos declaring the same key differently is a conflict, not a silent last-wins. `bedrock build --identity model="Something Else"` overrides a single key for one build without editing anyone's repo.

The fingerprint is what packages key off, so changing `build_id` changes what Android thinks of itself. That is the point: two images with the same fingerprint are the same OS, and an app that pins it will notice when they are not.

### Signing

A system image needs its APKs signed, because Android checks signatures at runtime: an app may only be replaced in place by one signed with the same certificate, and `signature`-level permissions are granted by certificate equality alone.

bedrock signs with keys the **repo** declares, or not at all:

```toml
# repo.toml
[signing]
platform = "keys/platform"     # relative to the repo root: keys/platform.pk8 + keys/platform.x509.pem
release  = "keys/release"
```

```toml
# a package that needs re-signing
[[version]]
id   = "18"
sign = "platform"
```

That is the whole mechanism. Nothing is signed by default — an APK is copied byte-for-byte unless a package says otherwise — and bedrock never generates a key, never stores one, and never asks for one. Reproducing a build needs the repo, and if the repo publishes its keys (the AOSP test keys are public, so most repos can), anyone can reproduce it, byte for byte. If a repo keeps its keys private, its users get the same thing they get from every Android OEM: builds nobody else can make.

The AOSP platform test key is published in **this** repository, in `keys/` (`platform.pk8` + `platform.x509.pem`, taken verbatim from AOSP `build/target/product/security/`, certificate SHA-256 `C8:A2:E9:BC:…:19:2A:B8`), and `repo.toml` maps it to the name `platform`:

```toml
[signing]
platform = "keys/platform"
```

Copy both files into your own repo (they are public — that is the point) or point `[signing].platform` at an absolute path, and a modified SystemUI or Settings needs no secret at all: sign it with the same key AOSP signed the base's apps with and the replacement is accepted in place. `build` checks the `platform` certificate against the base image's own platform certificate and refuses to sign with a different one, because a SystemUI signed with anything else gets no `signature`-level permissions and fails at boot. Keep the package name and the install path too — the path is what decides the app's SELinux domain.

What this means, stated plainly:

- **bedrock gates no privilege on a secret.** Nothing in `bedrock` refuses an app, permission, or capability because a key is unknown. Privilege is decided by owner, mode, setuid, capabilities and SELinux, all applied by root at install time — the same way it works on Linux.
- **A signature is an identity, not a permission slip.** It says "this replaces that", which the framework already enforced. It does not grant root, does not bypass SELinux, and does not stop the person flashing the image from doing anything.
- **`signature|privileged` permissions need no key at all.** A privileged app gets them from a `privapp-permissions` whitelist (below). Only pure `signature` permissions compare certificates.

### Privileged permissions

A privileged app (anything in `/system/priv-app`) that declares `signature|privileged` permissions needs a `privapp-permissions-*.xml` whitelist entry, or the permission is denied — and under `ro.control_privapp_permissions=enforce` (which `type = "user"` implies) a denial can take the boot with it. So a package that adds a priv-app declares both:

```toml
[[version]]
id                  = "18"
privapp_package     = "com.acme.installer"
privapp_permissions = ["android.permission.INSTALL_PACKAGES", "android.permission.DELETE_PACKAGES"]
```

`build` writes `/system/etc/permissions/privapp-permissions-com.acme.installer.xml` and records it in the image metadata. A priv-app from another repo that declares nothing is a build error when enforcement is on (it would boot-loop) and a warning when it is not. Content that comes with the base is exempt: the base ships its own whitelists.

### Write collisions

Two packages writing the same path is how an image silently loses a file. bedrock refuses it: if the content differs, the build stops and names both packages and the path. When the overlap is intended, say so once, on either side:

```toml
[[version]]
id        = "18"
overrides = ["aosp-ui"]
```

The note `'acme-systemui' overrides 'aosp-ui': /system/priv-app/SystemUI/SystemUI.apk` is then part of the build log, so the winner is never an accident of dependency order. Identical content from two packages is not a collision — that is just two packages shipping the same bytes.

### SELinux

The image's policy is compiled into the base; a prebuilt GSI cannot compile new policy. What it *can* do is carry extra rules, and bedrock accepts them in the repo:

```
sepolicy/file_contexts
sepolicy/property_contexts
sepolicy/seapp_contexts
sepolicy/*.cil
```

`build` appends the context files to the image's own `plat_*_contexts` and drops the `.cil` fragments in for the platform to compile at boot. Every SELinux type a fragment names must already exist in the image's compiled policy — a new type needs a policy compile, so a fragment that invents one is a build error, not a device that fails to boot.

#### Where the policy comes from

A GSI's policy is *files*, not just inode attributes: `/system/etc/selinux/` holds `plat_file_contexts`, `plat_property_contexts`, `plat_sepolicy.cil`, and often `precompiled_sepolicy`. `bedrock`'s `base` package grabs `/system/etc` like any other directory, so all of it lands in the staging tree, and the `sepolicy` fragments above are appended to the copy in that tree. Nothing about reading the GSI by extraction changes that — a file is a file whether it was copied out by `debugfs`, `tar` or `cp`.

Labels are then re-derived rather than trusted: `build` hands the image's own merged `file_contexts` to the image builder (`make_ext4fs -S`, `mkfs.erofs --file-contexts`), and after mkfs relabels every inode of the built ext4 image with `debugfs ea_set` — from the labels the grabber read out of the source image's own inodes first, then from the packaged policy, then the `system_file` default. So the answer to "the extractor dropped `security.selinux`, is the image unlabeled?" is no: an unprivileged build still produces a fully labeled, bootable image.

The same three-level priority feeds the erofs build, which needs it more: `mkfs.erofs --file-contexts` labels by *rule matching only* — it discards whatever `security.selinux` the staging tree carries, and a path no rule matches lands with no label at all (`unlabeled_t` on an enforcing device; a GSI's shipped `plat_file_contexts` does not cover everything its build actually labeled — `/dsp`, `/firmware`, `/persist` on Google's own GSIs). So for erofs, `build` also appends an exact, regex-escaped per-path entry for every inode to the contexts file it hands the mkfs — source-declared label first, the image's own rules second, `system_file` last. The erofs image comes out labeled exactly like the ext4 one; ext4 gets the same entries for free from the `debugfs ea_set` pass.

Ownership travels the same road for both formats: fs_config is applied to the tree under one `fakeroot` session with the mkfs itself (`mkfs.erofs` when the installed build does not advertise `--fs-config-file` — most distro builds do not — `mkfs.ext4`/`mke2fs` always), so an erofs image keeps the GSI's `root:shell` and `root:root` instead of landing owned by the build user.

Two honest limits, all reported rather than glossed over:

- **a path the packaged policy does not match and the grabber did not label keeps the `system_file` default** — the mount backend would have copied whatever the source inode had. A GSI whose labels disagree with its own `plat_file_contexts` is a broken GSI, but read it with `--gsi-backend mount` if you need the bytes as they are;
- **erofs images need an erofs-capable device kernel** (most Treble-era 4.14 kernels lack it; `build` and `doctor` both say so). That is a device-side requirement no image content can fix: a kernel that cannot mount erofs bootloops with a perfectly labeled image. Use `--format ext4` for such devices;
- **every composed image now carries an AVB hashtree footer, and that is what makes DSU able to boot it.** A DSU boot never touches the device's vbmeta — but first-stage init mounts the DSU system image as a *standalone* AVB image (`avb_keys=/avb` on the DSU fstab entry) and reads the vbmeta out of the image's **own footer**. An image without one fails with `Failed to load offline vbmeta for /system`, the mount is refused, and after three boot attempts the device silently reverts to the original OS — reading, from the outside, as "the image doesn't boot" with nothing anywhere saying why. Every GSI you have ever DSU'd carries such a footer; bedrock now appends one as the final build step (`tools/bedrock-avb` — a single freestanding C file, no dependencies, output byte-identical to AOSP's python avbtool; the public AOSP AVB test key; sha256 hashtree like the source GSI; ~1.2% size overhead; auto-compiled on first use). On an unlocked device the unknown key is tolerated (`allow_verification_error`) and dm-verity is set up from the image's own, self-consistent hashtree. `--no-avb-footer` opts out; `verify` checks the footer is there. (On-device builds sign too, via the prebuilt arm64 binary the `bedrock-avb` package ships into the image; without that package they ship without a footer for their direct-flash path, and `verify` reports that as a skip, not a failure.)
- **an unsigned system.img flashed directly still needs verified boot disabled at flash time.** The footer's key is not the device vendor's, so a *direct* flash onto a device whose vbmeta hashtree-verifies the system partition is refused no matter how correct the content is — a boot loop when flashed (A-only), a silent revert to the original OS under DSU (A/B). `build` therefore ships the source GSI zip's `vbmeta.img` beside the output and `flash` writes it with `--disable-verity --disable-verification` first; see docs/flasher.md. If you flash by hand, that fastboot step is not optional;
- **why a composed image is bigger than its source, measured — and what was done about it.** The pinned Android 13 arm64 GSI stores 2.22 GiB of file content in a 1.77 GiB filesystem: its builder sets the ext4 `shared_blocks` feature (block-level dedup across inodes), so duplicated content — apex modules shipped both packed and flattened, AOT caches, zero-padded regions — costs AOSP almost nothing. A composed image cannot use that trick for free: every byte is stored physically. bedrock recovers what it can by default (the flattened apex tree of a module that ships with a real packed payload is dropped — apexd prefers packed; ~0.23 GiB on the pinned GSI), bedrock-dedup re-maps duplicate blocks and punches zero runs the way AOSP stores them, and `resize2fs -M` shrinks the filesystem to the content minimum so the image lands at or below the source's footprint. (That last step used to be a silent no-op: with mkfs's default `flex_bg` plus its auto-sized inode tables, resize2fs reports "Nothing to do!" and exits 0 — the flags fix and the build's tripwire are in `_mke2fs_dedup_flags`; the build now warns if the shrink ever fails to shrink again.) `--no-odex`, `--no-bundle` and `--max-size` take it from there. A plan that covers the whole GSI *plus* bundled apps has a hard floor near the source's logical content; below that, drop app packages from the plan. Note the DSU budget is **free(/data) minus one super partition** (gsid's own check; the image's *apparent* size is what counts — holes are materialized on push), not raw storage — see docs/flasher.md;
- **an erofs-utils built without SELinux support** cannot take `--file-contexts`; the build then relies on the staging tree's own labels, which an unprivileged host cannot set — `build` warns, and `verify` will refuse the image rather than pass an unlabeled one silently.

### Ownership

`/system/bin/*` is root:shell, `/system/priv-app` APKs are root:root, and an unprivileged extraction loses both, because `chown` fails and every file ends up owned by the build user. bedrock does not paper over this with a hardcoded `0:0`:

- run as root (or in a container, or on a rooted device) and the source's real ownership is preserved;
- have the grabber declare it in `$GRAB_META` (see [Writing a grabber](#writing-a-grabber)) and it is used even unprivileged;
- otherwise `build` says so: `ownership not preserved: ... N path(s) came from grabber metadata; the other M are written as 0:0`, and the image metadata records `ownership_preserved: false`.

`BEDROCK_TRUST_STAGING_OWNERSHIP=1` forces the staging tree's ownership to be believed (useful when you extracted it yourself as root).

### Reproducibility

Two builds of the same plan from the same sources should produce the same content; the image file itself is not yet bit-identical, for reasons that are all filesystem bookkeeping rather than content:

- **staging mtimes** come from the extraction, not from a fixed timestamp;
- **the ext4 UUID, features and inode order** are chosen by `make_ext4fs`/`mke2fs` per invocation;
- **`created` in the build metadata** is the wall clock;
- **downloads are not normalised** (`unzip` keeps the archive's own mtimes where the grabber keeps them).

`fs_config` and the metadata's `plan`/`identity` describe exactly what went in, so content differences are visible even when the files are not comparable byte for byte.

### Overlays are Magisk's job

bedrock does not write to `/data`. A privileged app that lives on `/data`, a systemless module, a `mount --bind` over a `/system` file — that is an overlay, and overlays are [Magisk](https://github.com/topjohnwu/Magisk)'s territory, with a different model (a running system, a mounted overlay, a device you control) than an image being composed. bedrock makes images. Use both if you want both; they do not conflict, because they never touch the same thing.

## Verification

bedrock verify compares a finished image against the intent the build recorded next to it. It is a consistency check, not a proof:

```sh
bedrock verify system.img
```

What it checks, and against what:

- **SELinux labels.** Every file has a `security.selinux` xattr, and where the image ships its own `file_contexts` (plat, system_ext, product), a label that disagrees with them is reported. A label it cannot resolve is not a failure of the image alone — with no `matchpathcon` on the host, resolution is skipped and said to be skipped.
- **fs_config.** The modes in the image match `<img>.bedrock-fs_config`; uid/gid are compared too when verify runs as root (a fuse mount shows every file as the mounting user, so ownership is unverifiable otherwise, and that is reported as `skipped`, not `ok`).
- **Identity.** One `ro.build.fingerprint` across every `build.prop` in the image, in the `brand/product/device:release/id/inc:type/tags` shape, and not contradicting the build metadata's Android version.
- **Layout.** `/bin`, `/etc`, `/framework` exist, `/bin/init` exists, `build.prop` and `init.rc` are present, and no `/apex` is a warning (expected on Android 10+ only).

What it does **not** check, and cannot:

- **Whether the device boots.** No static check knows that. A missing vendor blob, an ABI the kernel rejects, a policy denial at the first `exec`, a partition table the bootloader distrusts — all of those look fine on disk.
- **Whether the image is what a GSI contained byte for byte.** `verify` reads the metadata `build` wrote, so a build that was wrong about ownership is verified as consistently wrong. `diff` against a source GSI is the check for provenance, not `verify`.
- **That repositories, downloads, or grabbers were honest.** That is the security model's problem, below.
- **Anything about the boot, vendor or vbmeta images.** They are not bedrock's output.

The summary line says what actually ran: `ran: labels(…) fs_config(…) identity; skipped: fs_config-ownership(needs root …)`. A skipped check is never counted as a pass.

`verify` runs automatically inside `apply` and before `flash`. If you build with `bedrock build` and flash manually with fastboot, run `verify` yourself. Exit code 2 means the image failed a check it could perform.

## Security model

bedrock's trust model is simple and explicit: a repo is trusted to do anything bedrock can do. If you install a ROM, you trust the repo that made it. There is no sandbox between a repo and the image.

Given that, the security work is about integrity and blast radius, not distrust:

- **Hashes on every source.** `sources.toml` pins sha256 for every GSI, archive, and APK. This is a checksum, not a trust decision — it catches a corrupted download and a tampered mirror. A repo without hashes is a repo that breaks when a URL changes.
- **Repo signing (optional).** `repo.toml` can declare an ed25519 signing key. bedrock verifies package files against it on repo sync. This protects against a compromised repo host or a MITM, not against a malicious repo author — the repo author has the key.
- **Grabbers from URLs are trusted.** A repo that ships a grabber can ship code that runs on your machine as you, with your network access and your filesystem. That is the point — a custom ROM author who needs a new source should be able to ship the grabber. Do not add repos you would not run `curl | sh` from.
- **Self-update is signed if the repo is signed.** bedrock checks the hash and signature of the new bedrock script before replacing it, and keeps the previous version for rollback. The self-update path is the one place bedrock is both the updater and the updated; treat it accordingly.
- **Signing is identity, not a gate.** A signature says which app replaces which; it is not a capability. **bedrock gates no privilege on a secret**: privilege comes from owner, mode, setuid, capabilities and SELinux, applied when the image is written. A key is never required to install a privileged app, and a build that needs a private key to reproduce is a build its users cannot check. See [Signing](#signing).
- **Downgrade protection is a bootloader property.** bedrock cannot stop a downgrade attack against a device that has verified boot disabled. The rollback index in vbmeta is the defense; bedrock honors it and refuses to flash a lower index on a locked bootloader.

There is no second trusted source. Base packages (`android*`) come from the trusted bedrock repo or from a repo the user has chosen to trust instead. If a third-party repo overrides `android`, the user has chosen to trust that override; bedrock's job is to make that choice visible in `plan`, not to prevent it.

## On-device bedrock

bedrock can run inside the image it built. This is how on-device upgrades, downgrades, and rollbacks work.

### Layout

```
/system/bin/bedrock                 # only if the bedrock package was selected
/system/bin/bedrock-flash           # only if the bedrock-flasher package was selected
/system/bin/bedrock-init.sh         # POSIX-sh first-boot seeder (/system/etc/init/bedrock-init.rc)
/system/etc/bedrock/world           # installed packages as of build time (deps included, read-only)
/system/etc/bedrock/sys-signature   # system-content signature of this image (read-only)
/system/etc/bedrock/repos.toml      # repos (name, url, priority) seeded by the image (read-only)
/system/etc/bedrock/grabbers/       # builtin grabbers (read-only)
/system/etc/bedrock/data-apps/      # bundled /data APKs + manifest.tsv (first-boot seeding)
/data/bedrock/                      # state, updated by bedrock (read-write)
  ├── world                         # authoritative plan
  ├── repos.json, repos/            # registered + synced repos
  ├── cache/                        # downloaded GSIs, archives and APKs
  ├── staging/                      # composed images awaiting flash
  ├── db/data-apps.json             # /data apps bedrock tracks (lazily_tracked + live-installed)
  ├── db/seeded-apps                # keys the in-image seeder installed
  ├── current/                      # self-update payload (split layout, see Self-update)
  └── history.json                  # builds and flashes
```

**How bedrock gets into the image.** Only via the `bedrock` *package*: add `bedrock` to the plan (`bedrock install bedrock`) and the build grabs `scripts/bedrock.sh` to `/system/bin/bedrock` (likewise `bedrock-flasher` for `/system/bin/bedrock-flash`). The grab is deliberately unpinned — bedrock cannot pin a hash of itself — so such builds need `--allow-unpinned` and get whatever the source ref held that day. Not selecting the package means no bedrock binary on the device; everything else below still happens.

**Where configuration lives.** The builder is authoritative while building: `world` (the plan — only the packages you selected, as intent), `repos.json` + synced `repos/`, `cache/`, `staging/` and `history.json` under `$BEDROCK_HOME` (`~/.bedrock` on a PC, `/data/bedrock` on-device). **Regardless of whether bedrock was selected**, every composed image carries a read-only snapshot of that configuration (`/system/etc/bedrock/{world,sys-signature,repos.toml,grabbers}` plus the first-boot scripts), seeded before labeling so it gets proper fs_config/SELinux treatment — with one deliberate difference: the seeded `world` is *installed reality*, built up during the build as each package is copied in. It contains the full resolved closure, dependencies included and marked `explicit: false` at their installed versions (the resolver honours those as pins on rebuild, so an adopted world rebuilds to the same set), and it excludes packages that contributed no files (all-optional grabs). Removing a root from an adopted world prunes its now-orphaned dependencies. That snapshot is how a later bedrock install — or PC bedrock over adb — learns what the image was built from. `system.img.bedrock-meta.json` (beside the image, not in it) additionally records the resolved plan, both world snapshots (`world_snapshot` = builder intent, `installed_world` = seeded reality) and the /data-app manifest rows.

**Bootstrap — how the device adopts the builder's plan.** Three triggers, same rules: (a) the first-boot `bedrock-init.sh` service (POSIX sh, no bash/jq needed) runs at `sys.boot_completed`; (b) the flasher runs `bedrock init` on-device after the new image boots; (c) run `bedrock init` by hand. The in-image plan is adopted only when `/data/bedrock/world` is missing or still the empty default; a non-empty /data plan is authoritative and is never clobbered — except by `bedrock init --force`, which adopts the image's plan (the cross-device case: an image built on PC A, flashed to a device that already had a different plan). Seeded repos keep their build-time priorities. Note full on-device bedrock still needs `bash` and `jq` on the device; the first-boot seeder deliberately does not.

### What works on-device

- **Plan editing.** `install`, `remove`, `upgrade`, `downgrade`, `pin` all work; they edit `/data/bedrock/world`.
- **Live app updates.** /data apps (oneshot, lazily_tracked) install straight onto the running system with `pm install` — an app-only plan never composes a system.img. When the plan's system side matches the running image (see `/system/etc/bedrock/sys-signature`), apps update live and no image is built either; when the system really changes, apps install first and the image is composed after.
- **Build.** `build` works; it composes into `/data/bedrock/staging`.
- **Flash.** `apply` works if the flasher can write the inactive slot (A/B) or stage into recovery (A-only). This is the same flasher as on a PC.
- **Self-update.** Works via the split layout described in [Self-update](#self-update).

### What does not work on-device

- **Installing tracked apps into a running system.** A running Android cannot write to /system, so installing an APK into the system partition happens by flashing a new image, not by live install. `install` adds the package to the plan; `apply` composes and flashes. There is no live system-APK install.
- **Removing an app from a running system.** Same reason: `remove` edits the plan; `apply` composes and flashes an image without it.
- **Forcing tracked enforcement at the package-manager level.** bedrock's tracked mode is a build-time database declaration, not a PackageManager policy. A user with root can uninstall anything. Treat `tracked` as "bedrock manages this across updates," not "the OS prevents its removal."

## Repository layout

### The bedrock repo

```
bedrock/
├── bedrock/                        # package files
│   ├── android.pkg                 # versioned metapackage, 8–18
│   ├── android-base.pkg
│   ├── android-framework.pkg
│   ├── android-runtime.pkg
│   ├── android-apex.pkg
│   ├── android-product.pkg         # product partition config trees (10+)
│   ├── android-systemext.pkg       # system_ext partition config trees (10+)
│   ├── aosp-providers.pkg          # Tier 0 content providers (in android meta)
│   ├── aosp-telephony.pkg          # Tier 0 telephony stack (in android meta)
│   ├── aosp-system-apps.pkg        # Tier 0 privileged support apps (in android meta)
│   ├── aosp-printing.pkg           # optional printing stack
│   ├── aosp-ui.pkg
│   ├── aosp-systemui.pkg
│   ├── aosp-launcher.pkg
│   ├── aosp-keyboard.pkg
│   ├── aosp-settings.pkg
│   ├── aosp-webview.pkg
│   ├── aosp-apps.pkg               # AOSP apps metapackage (Tier 1 + Tier 2)
│   ├── aosp-camera.pkg             # Camera2
│   ├── aosp-gallery.pkg            # Gallery2
│   ├── aosp-dialer.pkg             # Dialer (+ aosp-contacts/-calendar/-clock/
│   ├── aosp-messaging.pkg          #   -music/-documentsui, themepicker,
│   ├── google.pkg                  # GApps metapackage
│   ├── google-framework.pkg        # GMS framework bits: permissions, sysconfig
│   ├── google-gmscore.pkg          # Google Play Services
│   ├── google-vending.pkg          # Google Play Store
│   ├── google-calendar.pkg         # Google Calendar + sync adapter
│   ├── google-contacts.pkg         # Google Contacts + sync adapter
│   ├── google-tts.pkg              # Speech Services by Google
│   ├── google-extservices.pkg      # GMS extension services
│   ├── microg.pkg                  # microG Services + FakeStore
│   ├── bedrock.pkg
│   └── bedrock-flasher.pkg
├── sources.toml                    # GSI URLs and hashes, arm64, 8–18
├── repo.toml                       # repo metadata, [identity], [signing] keys
├── keys/
│   ├── platform.pk8                # AOSP public test key (published on purpose)
│   └── platform.x509.pem
├── grabbers/
│   ├── gsi.sh
│   └── github.sh
├── scripts/
│   └── bedrock.sh                  # bootstrap installer
├── test/
│   ├── repo/                       # package parsing + resolver self-test
│   ├── grabbers/                   # grabber fixture tests
│   ├── build/                      # end-to-end build test
│   └── boot/                       # cuttlefish / qemu boot tests
├── docs/
└── README.md
```

### A third-party repo

```
my-rom-repo/
├── bedrock/
│   ├── my-ui.pkg
│   ├── my-apps.pkg
│   └── android.pkg                 # optional override of the base
├── sources.toml
├── repo.toml
├── grabbers/                       # optional custom grabbers
│   └── my-grabber.sh
└── README.md
```

### A note on system_ext and product

Android 10 and later may ship system_ext and product as separate partitions or flattened into system.img. bedrock's position is that the image being built is the source of truth: if the source GSI has them flattened, the composed image has them flattened; if they are separate images, the repo must ship packages for them and the flasher must write them. A repo that supports both layouts declares it in `repo.toml` and the flasher picks based on the device. This is the one partition-layout decision bedrock does not defer.

## Contributing

### Adding a package

1. Create `bedrock/<name>.pkg` following the [package file format](#package-files).
2. Add any new sources to `sources.toml` with a pinned sha256.
3. Validate: `bash test/repo/run.sh` (repo sync + resolver against this repo — the validation gate for package files).
4. Build a test image with your package in the plan: `bedrock install <name>@<ver> && bedrock build`.
5. Verify: `bedrock verify system.img`.
6. Boot it in Cuttlefish or QEMU: `test/boot/run.sh system.img`.
7. Open a pull request.

### Adding a grabber

1. Copy the closest built-in grabber from `grabbers/`.
2. Implement the contract: verify hash, preserve xattrs and fs_config, write only into `$OUT`, exit nonzero on failure.
3. Add a test in `test/grabbers/` that runs it against a known source and checks the output.
4. Document it in the grabber table.

### Testing

- `test/repo/` parses every package file and runs the resolver against this repo (repo add -> sync -> install -> plan, conflict cases included).
- `test/grabbers/` runs the grabbers against a fixture and checks the output tree, xattrs, and fs_config.
- `test/build/` composes an image from a fixture GSI end-to-end (including a natively fetched file and a refused wrong hash) and inspects it.
- `test/boot/` composes images for every supported Android version, boots them in Cuttlefish, and checks that the device reaches `boot_completed` and that `adb shell` works.

The boot tests are the important ones. A package that passes the repo self-test and produces a well-formed image can still fail to boot. Nothing ships without booting.

## License

bedrock is free software, released under the **GNU General Public License v3.0** (`GPL-3.0-or-later`). See [LICENSE](LICENSE).

Everything bedrock itself is — the `bedrock` script, the flasher, the grabbers, and the package recipes in `bedrock/` — is GPL-3.0-or-later. One thing deliberately is not: the *content* bedrock composes into images. The GPL covers the tool and its recipes, not the artifacts it downloads and reassembles.

Each package file says which is which: the `license` field in `[package]` names the license of the content that package delivers — Apache-2.0 for the AOSP base and UI packages and for microG/FakeStore, Google's proprietary terms for the GMS apps, and GPL-3.0-or-later only for bedrock's own packages. If you redistribute an image you built, the upstream licenses of everything in it come with it.

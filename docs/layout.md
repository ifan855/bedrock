# system_ext and product: the one layout decision bedrock does not defer

Android 10+ may ship `system_ext` and `product` as separate partitions or
flattened into system.img. bedrock's position (README, "A note on
system_ext and product"): **the image being built is the source of truth** —
if the source GSI has them flattened, the composed image has them flattened;
if they are separate images, the repo must ship packages for them and the
flasher must write them.

## This repo: flattened

Google's GSI distribution ships system_ext and product flattened inside
system.img. The default repo therefore declares:

```toml
[repo.layout]
system_ext = "flattened"
product    = "flattened"
```

and grab paths are written the way they appear under a running system:

- `/system/system_ext/priv-app/SystemUI/SystemUI.apk`
- `/system/system_ext/priv-app/Launcher3QuickStep/...`
- `/system/priv-app/Settings/Settings.apk`

## How the grabber resolves them

The `gsi` grabber unzips the GSI zip, converts sparse images, reads each
`*.img` (extracting with debugfs/fsck.erofs, or mounting it via FUSE), and
resolves every grab path against a merged view — trying the flattened layout
first, then a separate image:

```
/system/system_ext/X  ->  system.img:/system_ext/X   (flattened)
                       ->  system_ext.img:/X         (separate)
/system/product/X     ->  system.img:/product/X
                       ->  product.img:/X
```

So a repo can switch layouts by shipping the separate images without touching
package files.

## APEX modules: packaged files, not mounted directories

APEX modules are the one case where a path seen on a *running* system does
not exist in the image at all. `/apex/<module>` — bind-mounted at
`/system/apex/<module>` on some builds — is a mount point `apexd` creates
at boot. The image instead packs each module as a **file** inside an apex
directory:

```
/system/apex/com.android.art.apex     (or .capex when the APEX is compressed)
/system/apex/com.android.conscrypt.apex
...
```

(Flattened-APEX builds instead carry the expanded directory
`apex/<module>/`.) Resolving package paths from a running device
(`adb ls /system/apex`) therefore produces grabs no image can satisfy —
`path not found in the GSI: /system/apex/com.android.art` was exactly that.

The rules the `gsi` grabber applies, for a grab of the module *root*
(bare name, `.apex`, or `.capex`; under `/system/apex`, a flattened
partition's `apex/` dir, or `/apex/`):

1. the exact path as written (a flattened directory, or the exact file);
2. the `.apex` sibling file;
3. the `.capex` sibling file;
4. the flattened `<module>` directory.

A packed file keeps its real suffix at the destination — the grabber
reports the landed path to bedrock (a `# bedrock-output:` line in the grab
metadata), which adopts it in place of the declared `to`, so a `.capex`
image never gets its payload mislabeled as `.apex`.

## The packed files can be payload-less stubs: grab the flattened dirs too

On Google's arm64 GSIs since Android 12 (verified on the pinned `gsi:13`
image), the packed `/system/apex/*.capex|apex` files are **stubs**: small
zips holding `AndroidManifest.xml`, `apex_build_info.pb`, `apex_manifest.pb`
and `apex_pubkey` — **no `apex_payload.img`**. The real module content exists
only as flattened directories under a partition apex dir, on the Android 13
GSI:

```
/system/system_ext/apex/com.android.art/{apex_manifest.pb, bin/, lib64/, ...}
```

An image that only grabs `/system/apex` therefore ships every module in name
only: apexd has no payload to activate — no ART, no runtime, no conscrypt,
no tzdata — zygote cannot start and the device boot loops (under DSU the
boot never completes and the original OS comes back). That tree also holds
the modules packed nowhere else (the VNDK apexes `com.android.vndk.v28..v32`
and the prebuilt cts shim), which vendors older than the GSI need to link.

`android-apex` grabs `/system/apex` **and** every partition apex directory
(`/system/system_ext/apex`, `/system/product/apex`, `/system/vendor/apex`,
each optional so GSIs without them still build). When both spellings are
present, apexd resolves the duplicate to the same module versions (the stub
manifests carry the versions of the flattened modules beside them), so the
composed image boots exactly like the GSI it was sliced from.

Paths *inside* a module (`/apex/com.android.art/bin/dex2oat`) live inside
the packed payload (`apex_payload.img`). They resolve only on flattened
images, where they are plain paths; on packed images the grab fails with a
message naming this, and the fix is to grab the module file (or the whole
apex directory) instead.

The robust package-level pattern — what this repo's packages do — is to
grab the whole apex directory once (`android-apex`: `from = "/system/apex"`),
preserving whatever filenames the image carries, and let packages that need
a module depend on it rather than grabbing the mount point. That is how
MediaProvider and PermissionController already work, and how
`android-runtime` gets the ART APEX on Android 12+.

## Which layout the system.img uses

The mapping above needs one more input: where the system tree lives inside
system.img. GSI zips ship it in one of two layouts, and the grabber detects
which per image (does image-root `system` exist as a real directory?):

- **device-root** — what Google's GSI zips have shipped since Android 13. The
  image root is the *device* root `/`, holding compatibility symlinks
  (`bin -> /system/bin`, `etc -> /system/etc`, `init -> /system/bin/init`,
  ...) beside the real system tree under `system/`. Resolving `/system/bin`
  against the image root would grab the dangling `bin` symlink and fail with
  `extraction /system/bin did not produce a directory`, so `/system/X`
  resolves to `system.img:system/X`:

  ```
  /system/bin            ->  system.img:system/bin
  /system/system_ext/X   ->  system.img:system/system_ext/X   (flattened)
  /system/product/X      ->  system.img:system/product/X      (flattened)
  ```

- **system-as-root** — older GSIs and third-party zips. The image root *is*
  /system, so `/system/X` resolves to `system.img:X`.

Either way the separate-image candidates (`system_ext.img:/X`,
`product.img:/X`, `vendor.img:/X`) stay last in the list, and a tree grab
never lands on a symlink: a candidate must be a real directory in the image,
so the compatibility symlinks cannot win even if a zip carries both.

## Where files land in the built image

The staging tree mirrors the running-system layout (`tree/system/...`). The
built image mirrors the **source's** partition layout:

- **device-root source** (Google's GSI zips since Android 13): the composed
  image is device-root too. The partition root is the device root — the
  grabbed boot layer (`/init -> /system/bin/init` and the compat symlinks,
  the `/apex`, `/linkerconfig`, ... mount points, `init.environ.rc`) sits
  beside the real tree under `system/`, exactly like the source GSI. The boot
  layer comes from `android-base`'s root-layer grab (`from = "/"`,
  `type = "root"`), and the grabber reports the layout it saw; the build
  mirrors it and records it in the build metadata (`layout`).
- **system-as-root source** (older GSIs, third-party zips): the image root is
  the content of `tree/system/` — content-at-root — as before. The root-layer
  grab matches nothing on such sources (it is optional), so nothing is
  synthesized.

Flattened system_ext content appears under `system/system_ext/...` on a
device-root image and at the image root on a content-at-root one — always the
way the source GSI lays it out. `bedrock verify` detects which layout the
image uses and checks the boot layer against it: a device-root image must
carry `/init` at the partition root, a content-at-root image must carry
`bin/init` — an image that satisfies neither cannot boot.

## Choosing where a grab lands: `partition`

Writing the destination out by hand means repeating the same prefix in every
grab of a package (`/system/priv-app/X`, `/system/product/priv-app/Y`, ...) and
getting the `from` side wrong when a path moves between releases. A grab can
instead declare the container it belongs to:

```toml
[[version.grab]]
source    = "gsi:$version"
partition = "priv-app"
from      = "/system/priv-app"       # optional: defaults to the container
to        = "Settings"               # relative to the container: /system/priv-app/Settings
include   = ["Settings*"]
type      = "tree"
```

`partition` is optional and expands at sync time:

| partition             | container            |
|-----------------------|----------------------|
| `system`              | `/system`            |
| `app`                 | `/system/app`        |
| `priv-app`            | `/system/priv-app`   |
| `product`             | `/system/product`    |
| `product/app`         | `/system/product/app`|
| `product/priv-app`    | `/system/product/priv-app` |
| `system_ext`          | `/system/system_ext` |
| `system_ext/app`      | `/system/system_ext/app` |
| `system_ext/priv-app` | `/system/system_ext/priv-app` |
| `data`                | `/data/app`          |

Rules: `to` is joined to the container unless it starts with `/`; `from`
defaults to the container (written as it appears under a running system); an
unknown value is a sync error, never a silent fallback. `partition = "data"`
additionally implies `type = "apk"` and `install_mode = "oneshot"` — the app is
diverted out of the image and installed onto /data by the flasher (see
docs/install-modes.md). Omitting `partition` keeps the old behaviour, so
package files that spell out both paths keep working unchanged.

Packages in this repo that used to sweep several containers with one union glob
(`from = "/system"` + `include = ["app/Foo*", "priv-app/Bar*"]`) now carry one
grab per partition, each `optional = true`. The union had to disappear: a glob
cannot express "different destination per partition", and one missed match in a
union glob failed the whole grab. The cost is that a package can now match
nothing at all — `bedrock build` warns `package ... contributed no files` in
that case rather than shipping a silent hole.

## Third-party repos

A repo that supports both layouts declares it in `repo.toml` (`layout`), and
the flasher writes `system_ext`/`product` partitions only when the build
produced them. If your ROM ships separate images, add packages whose grabs
target the separate images and set the layout accordingly — the resolver and
flasher follow the declaration.

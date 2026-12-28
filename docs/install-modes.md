# Install modes

APK grabs declare an install mode. The mode decides **where the app lands**:

| install_mode    | lands on   | managed by | uninstalled on-device means |
|-----------------|------------|------------|------------------------------|
| `tracked`       | system.img | bedrock    | nothing (root can, bedrock re-adds on next build) |
| `oneshot`       | /data      | nobody     | bedrock does not know or care |
| `lazily_tracked`| /data      | bedrock, loosely | bedrock drops the record |

## tracked — in the image

The APK or app directory is grabbed into the staging tree and baked into
system.img under its `to` path. Updates come from bedrock; version changes are
bedrock's decision. Use for system components you want controlled: SystemUI,
Launcher, Settings, the GMS priv-apps from `google-*`.

## oneshot and lazily_tracked — on /data

These are **not** installed as system apps from the image. `bedrock build`
diverts them out of the staging tree, bundles the APKs into the image under
`/system/etc/bedrock/data-apps/` (with `manifest.tsv`), and ships a
first-boot init seeder (`/system/etc/init/bedrock-seed-apps.rc`) that
installs them onto /data at `sys.boot_completed`. The **flasher does not
install them** — it only writes the image; the seeder is the single install
path, identical for a bedrock-flashed image and a manual
`fastboot flash`.
Rationale: these are apps where user choice is fine (WebView, Gapps
packages, microG); installing them on /data means the system package manager
can uninstall them like ordinary apps.

### Live installs (no image needed)

/data is writable while the system runs, so these apps never *require* an
image. When a device is reachable — bedrock running on the device itself, or a
PC with the device attached over adb — `bedrock build` / `bedrock apply`
install them directly (`pm install -r` on-device, `adb install -r` from a PC):

- **app-only plan** (every grab is a /data app): the APKs are installed live
  and **no system.img is composed at all**.
- **system unchanged**: every build seeds a system-content signature into the
  image it produces (`/system/etc/bedrock/sys-signature`, a hash over the
  plan's system-side packages). When the current plan's signature equals the
  running image's, only the apps changed — they install live, no image.
- **mixed plan** (apps + a real system change): the apps install live **first**,
  then the image is composed. Rows for apps that installed live are removed
  from the manifest, so the image's first-boot seeder does not install them
  a second time; rows for failed installs stay in the manifest, are bundled
  into the image, and the seeder installs them on first boot.

`bedrock build --no-live-apks` forces the image-only path. Without a reachable
device nothing changes: apps are bundled into the image for its seeder (and
staged next to the image with their manifest).
Installed apps are recorded in `/data/bedrock/db/data-apps.json` — **on the
device** (best effort from a PC, needs `adb root`). Live installs record the
rows they installed. For seeder-installed apps, the seeder's record
(`/data/bedrock/db/seeded-apps`) plus the in-image manifest let
`bedrock init` — and PC bedrock over adb, as a fallback — reconstruct the
same rows. `bedrock plan` reads the db (locally on-device, over adb from a
PC) to drop lazily_tracked entries the user uninstalled.

- `oneshot`: installed once, not tracked. If the user removes it, bedrock does
  not know and does not reinstall it on the next image.
- `lazily_tracked`: recorded in `/data/bedrock/db/data-apps.json`. `bedrock
  plan` checks the device (best-effort, via adb) and **drops the record** when
  the app is uninstalled on-device or its on-disk version changed.

Note the consequences: a `/data` WebView provider may not be selectable as the
system provider on every device, and microG's FakeStore needs signature
spoofing (or privileged install) for full functionality. Choose `tracked` when
you need the app to be a real system component.

## Choosing the destination with `partition`

`install_mode` says *whether* a grab is tracked; the grab's destination says
where it would land, and `partition` is shorthand for the common containers
(`app`, `priv-app`, `product/priv-app`, `system_ext/app`, `data`, ...). It
expands to `to`/`from` at sync time and is optional — see docs/layout.md for the
table. `partition = "data"` implies `type = "apk"` and `install_mode =
"oneshot"`, so this is all a /data app needs:

```toml
[[version.grab]]
source    = "gsi:$version"
partition = "data"
from      = "/system/priv-app/SomeApp/SomeApp.apk"
to        = "SomeApp.apk"
```

The `to` name is the bundled file name; the payload is staged under
`<image>.data-apps/<package>/` with a `manifest.jsonl` entry (and bundled
into the image under `/system/etc/bedrock/data-apps/` for the seeder).

## Which packages use what (this repo)

- `aosp-systemui`, `aosp-launcher`, `aosp-keyboard`, `aosp-settings`:
  `tracked` (system components).
- `google-gmscore`, `google-vending`, `google-calendar`, `google-framework`:
  `tracked` (GMS priv-apps must be in the image).
- `google-extservices`: `tracked` (the extensions framework jar must be in the
  image; as a /data app it was never on the classpath).
- `aosp-webview`: `lazily_tracked` (README: user choice is fine) → /data.
- `microg`: `lazily_tracked` (GmsCore + FakeStore) → /data, declared with
  `partition = "data"`.

## minSdk / compat

bedrock refuses packages whose declared `compat` window excludes the plan's
framework version, and warns when a downgrade leaves packages with no
compatible version. APK minSdkVersion is not parsed (no aapt dependency);
declare `compat` honestly in package files.

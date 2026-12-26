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

These are **not** baked into the image. `bedrock build` diverts them out of the
staging tree into a `data-apps` payload next to the image, and the **flasher
installs them onto /data** (`adb install`) after the new system boots — see
docs/flasher.md. Rationale: these are apps where user choice is fine (WebView,
Gapps packages, microG); installing them on /data means the system package
manager can uninstall them like ordinary apps.

- `oneshot`: installed once, not tracked. If the user removes it, bedrock does
  not know and does not reinstall it on the next image.
- `lazily_tracked`: recorded in `/data/bedrock/db/data-apps.json`. `bedrock
  plan` checks the device (best-effort, via adb) and **drops the record** when
  the app is uninstalled on-device or its on-disk version changed.

Note the consequences: a `/data` WebView provider may not be selectable as the
system provider on every device, and microG's FakeStore needs signature
spoofing (or privileged install) for full functionality. Choose `tracked` when
you need the app to be a real system component.

## Which packages use what (this repo)

- `aosp-systemui`, `aosp-launcher`, `aosp-keyboard`, `aosp-settings`:
  `tracked` (system components).
- `google-gmscore`, `google-vending`, `google-calendar`, `google-framework`:
  `tracked` (GMS priv-apps must be in the image).
- `aosp-webview`: `lazily_tracked` (README: user choice is fine) → /data.
- `microg`: `lazily_tracked` (GmsCore + FakeStore) → /data.

## minSdk / compat

bedrock refuses packages whose declared `compat` window excludes the plan's
framework version, and warns when a downgrade leaves packages with no
compatible version. APK minSdkVersion is not parsed (no aapt dependency);
declare `compat` honestly in package files.

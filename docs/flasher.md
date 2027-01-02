# The flasher

`bedrock flash` delegates to `scripts/bedrock-flash.sh` (shipped in images as
`/system/bin/bedrock-flash` via the `bedrock-flasher` package, when selected). It is the
safety-sensitive piece of bedrock; every destructive command goes through
`run()`, and `--dry-run` prints exactly what would have happened.

## What it does, in order

1. **Hash check.** Reads `<image>.bedrock-meta.json` (written by `bedrock
   build`) and refuses to flash unless the file's sha256 matches. A corrupted
   transfer is refused, not flashed.
2. **Mechanism detection.** `adb`/`fastboot` presence decides the transport;
   `ro.build.ab_update` (or `fastboot getvar current-slot`) decides A/B vs
   A-only.
3. **Lock state.** `ro.boot.vbmeta.device_state` / `ro.boot.verifiedbootstate`
   (adb mode) or `fastboot getvar unlocked`.
   - locked + downgrade → refuse. Android Verified Boot's rollback index lives
     in vbmeta; flashing an older image on a locked device is refused by the
     bootloader or bricks. bedrock approximates the rollback position with the
     Android version (image vs `ro.build.version.release`).
   - locked + version cannot be determined (fastboot mode) → refuse unless
     `--force`.
   - These are device properties; bedrock cannot work around a locked
     bootloader, and does not try.
4. **Slot selection.** A/B devices get the image written to the *inactive*
   slot (`fastboot flash system_<other>`), which is then marked active.
   Dynamic-partition devices are flashed from **fastbootd** (the flasher
   reboots there first — logical partitions cannot be flashed from the
   bootloader).
5. **A-only path.** The image is staged on the device
   (`/data/local/tmp`), the device reboots to the bootloader, and
   `fastboot flash system` runs. `--recovery` stages the image and reboots to
   recovery instead (bedrock does not drive recovery menus; that is as far as
   automation goes).
6. **Post-flash init.** After flashing, the flasher waits for
   `sys.boot_completed` and runs `bedrock init` on-device (best-effort: an
   image built without the `bedrock` package has no binary to run; the
   in-image first-boot services seed state and install bundled /data apps
   regardless). The flasher deliberately does **not** install
   `oneshot` / `lazily_tracked` APKs: they are bundled in the image under
   `/system/etc/bedrock/data-apps/` and installed onto /data by the image's
   first-boot seeder — see docs/install-modes.md. (Apps live-installed by a
   `bedrock build` before composition are excluded from that bundle, so
   they are not installed twice.)
7. **History.** Appends to `history.json` (`bedrock history`,
   `bedrock rollback ID`).

## Flags

```
bedrock flash --dry-run system.img     # show what would be written, write nothing
bedrock flash --slot a system.img      # explicit slot (A/B); "other" = inactive
bedrock flash --recovery system.img    # force recovery staging (A-only)
bedrock flash --force system.img       # override the lock-state refusals
```

## What the flasher does NOT do

- It does not flash boot/vendor/dtbo — bedrock composes system.img only; you
  supply the rest.
- It does not bypass verified boot on its own initiative — but see below: a
  composed system.img is unsigned, and that has consequences you must handle
  once, explicitly.
- It does not touch a running /system. Composition plus flash is the only
  write path, on a PC and on-device alike.

## Verified boot: why the flasher flashes vbmeta

Verified boot enters twice, and the two paths need different things.

**DSU: the image carries its own AVB footer.** A DSU boot never touches the
device's vbmeta, but first-stage init mounts the DSU system image as a
*standalone* AVB image — `TransformFstabForDsu` puts `avb_keys=/avb` on the
DSU fstab entry, and `FirstStageMountVBootV2::SetUpDmVerity` loads the vbmeta
from **the image's own footer** (the `AVBf` magic at the end of the file). An
image without one fails `LoadAndVerifyVbmeta`, logs
`Failed to load offline vbmeta for /system`, and the /system mount is
refused: init panics, three boot attempts later the DSU session is abandoned,
and the device boots the original OS. From the outside that is exactly
"the image doesn't boot", with no message anywhere saying why — which is why
content fixes (labels, ownership, layout, size) never moved the needle: the
image was never mounted at all. Every GSI you have ever DSU'd carries such a
footer (AOSP appends one when it builds the image), and `bedrock build`
appends one now too — `tools/bedrock-avb`, a single freestanding C file (no
libc, no OpenSSL, no python — raw syscalls and its own RSA/SHA256), whose
output is byte-identical to AOSP's python avbtool. It signs with the public
AOSP AVB test key and a sha256 hashtree like the source GSI's, ~1.2% size
overhead. On an unlocked
device the test key is tolerated (`allow_verification_error` in
`fs_mgr/libfs_avb/fs_avb.cpp`) and dm-verity runs off the image's own,
self-consistent hashtree. On a **locked** device only the vendor's own key
is accepted, so no unsigned composer can DSU-boot there — by design.
(On-device builds sign through the prebuilt arm64 binary the `bedrock-avb`
package ships into the image — Android has no python and no compiler, so a
prebuilt is the only thing that can run there. Without that package,
on-device builds ship without a footer for their direct-flash path, which
`verify` reports as a skip.)

**Direct flash: disable verified boot at flash time.** The footer's key is
not the device vendor's, so a bootloader whose vbmeta hashtree-verifies the
system partition refuses the image no matter how correct the content is:

- **flashed:** the bootloader rejects the partition; on an A-only device that
  is a boot loop, on A/B devices the bootloader falls back to the other slot;

The standard GSI recipe is to flash a vbmeta with the disable flags alongside
the system image:

```
fastboot flash vbmeta vbmeta.img --disable-verity --disable-verification
fastboot flash system system.img
```

`bedrock build` ships the source GSI zip's own `vbmeta.img` beside the output
(`system.img.vbmeta.img`), and `bedrock-flash` flashes it automatically with
`--disable-verity --disable-verification` before writing system (opt out by
not shipping it; override with `--vbmeta FILE`). Flashing vbmeta to a locked
bootloader is refused, like every other write there. If no vbmeta.img is
available the flasher warns with the manual command instead of proceeding
silently.

## DSU: the budget is /data free space minus one super, not super's leftovers

A **default** DSU install does not touch super at all: `gsid` writes the
image into `/data/gsi/dsu/` as a fiemap-backed image and maps it through
dm-linear at boot (that is what `IImageManager::Open("dsu/…")` in
first-stage init mounts). The install's space check (AOSP
`system/gsid/partition_installer.cpp`, `PerformSanityChecks`) is:

```
free(/data)  >  image size + super partition size
```

The extra full super's worth of free space is deliberate — reserving it keeps
a DSU session from disabling virtual A/B snapshots. `getprop ro.boot.dynamic_partitions`
and `ls -l /dev/block/by-name/super` tell you the super size; `df /data`
(or the storage screen) the free space. When the image crosses that budget,
the install does not fail loudly either: gsid refuses it, the loader's
progress simply ends, and the next boot is the original OS — which reads as
"DSU boots my old system", not as an error.

Two consequences worth internalizing:

- **The image's *apparent* size is the budget**, nothing smaller. `adb push`
  materializes holes into real zeros, and the DSU loader creates the backing
  image at the pushed file's size — a hole-punched file that `du` reports as
  1.6 GB still installs as a 2.4 GB image. Only shrinking the *filesystem*
  helps; bedrock's build does that with `resize2fs -M` (see the
  `_mke2fs_dedup_flags` comment in scripts/bedrock.sh for the flex_bg trap
  that used to make that step a silent no-op).
- **A device that DSU-boots the source GSI accepts anything at or below the
  source's own footprint** — and nothing larger is guaranteed. Composed
  images are therefore held to the source GSI's system partition size (the
  build checks and says so). If the content cannot fit under it:

```
bedrock build --no-odex --no-bundle --max-size 1700M -o system.img
```

`--no-odex` drops every AOT cache (re-derived on first boot; typically
hundreds of MB on a populated app set), `--no-bundle` skips the /data APK
bundle (install them live or by hand instead), and `--max-size` clamps the
filesystem sizing and refuses the build — with those levers spelled out —
when the content itself cannot fit. Never flash a device an image bigger
than the last size you have seen it accept.

Some loaders and installs do go to other places — external storage (an SD/USB
install dir, which gsid also accepts) or, on some devices, a dynamic partition
carved out of super's unallocated space; the budget above is the common case
and the one a stock loader hits. Bisecting empirically still works:

```
cp system-gsi.img system-padded.img
truncate -s <candidate-size> system-padded.img   # same content, bigger file
```

If the padded source stops installing/booting at a size your composed image
exceeds, your composed image has to come down to that budget — content, not
luck.

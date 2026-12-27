# The flasher

`bedrock flash` delegates to `scripts/bedrock-flash.sh` (shipped in images as
`/system/bin/bedrock-flash` via the `bedrock-flasher` package). It is the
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
6. **/data phase.** After flashing, the flasher waits for `sys.boot_completed`
   and installs every `oneshot` / `lazily_tracked` APK **onto /data** with
   `adb install`. These APKs are deliberately *not* in system.img — see
   docs/install-modes.md. Apps that were already live-installed by a previous
   `bedrock build` (the mixed-plan flow) are absent from the manifest and are
   not installed again. It records what remains in
   `/data/bedrock/db/data-apps.json` (needs `adb root`; GSI builds are
   userdebug so this works) and runs `bedrock init` on-device.
7. **History.** Appends to `history.json` (`bedrock history`,
   `bedrock rollback ID`).

## Flags

```
bedrock flash --dry-run system.img     # show what would be written, write nothing
bedrock flash --slot a system.img      # explicit slot (A/B); "other" = inactive
bedrock flash --recovery system.img    # force recovery staging (A-only)
bedrock flash --no-data-apps system.img
bedrock flash --force system.img       # override the lock-state refusals
```

## What the flasher does NOT do

- It does not flash boot/vendor/dtbo/vbmeta — bedrock composes system.img
  only; you supply the rest.
- It does not bypass verified boot. If your build changes the boot chain you
  must handle vbmeta yourself.
- It does not touch a running /system. Composition plus flash is the only
  write path, on a PC and on-device alike.

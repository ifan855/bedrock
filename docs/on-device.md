# On-device bedrock

bedrock can run inside the image it built; that is how on-device upgrades,
downgrades and rollbacks work.

## Layout

```
/system/bin/bedrock                 # thin shim (in the image)
/system/bin/bedrock-flash           # flasher (in the image)
/system/etc/bedrock/repos.toml      # default repos seeded by the image (read-only)
/system/etc/bedrock/world           # plan as of build time (read-only)
/system/etc/bedrock/sys-signature   # system-content signature of this image (read-only)
/system/etc/bedrock/grabbers/       # builtin grabbers (read-only)
/data/bedrock/                      # state, updated by bedrock (read-write)
  ├── world                         # authoritative plan
  ├── repos.json, repos/            # synced repos
  ├── cache/                        # downloaded GSIs, archives and APKs
  ├── staging/                      # composed images awaiting flash
  ├── db/data-apps.json             # oneshot/lazily_tracked records
  └── history.json                  # builds and flashes
```

## Bootstrap

`bedrock init` seeds `/data/bedrock` from the in-image state: copies
`/system/etc/bedrock/world` when `/data/bedrock/world` does not exist, and
registers the repos from `/system/etc/bedrock/repos.toml`. After that, /data
is authoritative. The flasher runs `bedrock init` automatically after flashing;
you can also run it by hand (over `adb root`).

`bedrock` detects on-device execution (`/system/build.prop` present) and uses
`/data/bedrock` as its home automatically.

## Split self-update

`/system/bin/bedrock` is a thin shim: it execs `/data/bedrock/current/bedrock`
when that payload exists, falling back to the in-image copy. `bedrock
self-update` writes the new payload to `/data/bedrock/current/` — an ordinary
atomic file write — so it takes effect immediately, no reboot. The shim in
/system changes only when the image changes. `BEDROCK_NO_PAYLOAD=1` bypasses
the payload (debugging).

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

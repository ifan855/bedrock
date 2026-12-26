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

The `gsi` grabber unzips the GSI zip, converts sparse images, mounts each
`*.img` read-only, and resolves every grab path against a merged view —
trying the flattened layout first, then a separate image:

```
/system/system_ext/X  ->  system.img:/system_ext/X   (flattened)
                       ->  system_ext.img:/X         (separate)
/system/product/X     ->  system.img:/product/X
                       ->  product.img:/X
```

So a repo can switch layouts by shipping the separate images without touching
package files.

## Where files land in the built image

The staging tree mirrors the running-system layout (`tree/system/...`). The
built image's root is the content of `tree/system/` — system-as-root — so
flattened system_ext content appears at the image root as `system_ext/...`,
exactly like the source GSI. `bedrock verify` checks this layout.

## Third-party repos

A repo that supports both layouts declares it in `repo.toml` (`layout`), and
the flasher writes `system_ext`/`product` partitions only when the build
produced them. If your ROM ships separate images, add packages whose grabs
target the separate images and set the layout accordingly — the resolver and
flasher follow the declaration.

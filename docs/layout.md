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

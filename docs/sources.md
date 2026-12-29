# Sources and hash pinning

`sources.toml` is the repo-level index of sources packages reference by name.
Every source **must** pin a sha256. An empty `sha256 = ""` means *unpinned*:
`bedrock build` refuses to fetch it unless you pass `--allow-unpinned` or set
`BEDROCK_ALLOW_UNPINNED=1`. This is a checksum, not a trust decision — it
catches a corrupted download and a tampered mirror, and it makes the cache
keyed correctly (cache entries live in `~/.bedrock/cache/files/<sha256>/`).

## Pinning a hash

```sh
curl -fL '<url>' -o gsi.zip
sha256sum gsi.zip      # paste into sources.toml, then delete the file (or let bedrock cache it)
```

Or let bedrock do the work once and keep the artifact:

```sh
BEDROCK_ALLOW_UNPINNED=1 bedrock build --cache -o system.img
# the downloaded file is now in ~/.bedrock/cache/files/<computed-sha>/gsi.zip
sha256sum ~/.bedrock/cache/files/<computed-sha>/gsi.zip
```

## What this repo pins today

Google publishes GSIs (plain and GMS-flavored) through its release pages
(https://developer.android.com/topic/generic-system-image/releases). Every
entry for Android 13-18 points at the **direct `dl.google.com` artifact** and
is pinned with **the sha256 Google publishes alongside it**:

- Android 13 (T3B3.230413.003), Android 14 (UP1A.231005.007), Android 15
  (AP3A.241005.015), Android 16 (BP2A.250605.031.A3), Android 17
  (CP2A.260605.012), Android 18 beta 2 (DP21.261204.009) — plain and GMS
  variants, arm64.
- The `flash.android.com/preview/...` pages for the same releases are Google's
  license click-through download entries — a browser page, not something a
  fetcher can pull directly — which is why the direct artifacts are pinned
  instead.
- Android 8-12: Google has retired those artifacts; `url = ""` until you pin a
  mirror. A mirror is fine — a mirror *without* a pinned hash is not.

Google retires artifacts without notice; if a link above dies, pin a mirror
(see below).

GMS variants (`gms-*` packages) grab from `gms-gsi:N`. Those are exactly the
GMS-flavored GSIs Google distributes; a MindTheGapps/OpenGapps-style zip works
too — pin whatever you trust.

## APKs and single files

Sources of kind `apk` and `file` are fetched by bedrock itself (download,
sha256 verify, cache keyed by the hash) — no grabber involved. The same pinning
rule applies: every APK this repo ships (microG's GmsCore and FakeStore) is
pinned to the exact release and the sha256 published on its release page.

## Cache behavior

- A cached GSI is reused: same sha256, no download.
- A GSI zip is unpacked and sparse-converted **once per source**, not once per
  grab: the extracted images (and, for erofs, the whole-image tree) stay in
  the source's cache entry (`cache/files/<sha256>/extracted/`, …) and every
  grab of that source reads from them. Each subtree dumped out of an image
  likewise stays extracted in the entry (`…/dumps/`): a plan grabs the same
  directories dozens of times, so they are read from the image once and
  copied out per grab. The `github` grabber caches its extracted archive in
  its entry the same way.
- After a successful build bedrock **removes the GSIs it downloaded during that
  build** — extracted images included — unless you pass `--cache` (or
  `BEDROCK_KEEP_CACHE=1`). The removal happens only once the whole build is
  done, never between grabs. Cache entries that existed before the build are
  never touched by this cleanup.
- `bedrock gc` removes entries not referenced by the current plan.
- `bedrock build` also skips the GSI entirely when every grab can be satisfied
  from the **host system**: on-device (or with `BEDROCK_HOST_SYSTEM_ROOT=`),
  grabs from a GSI whose version matches the host's Android version are copied
  straight off the running system, with metadata preserved. If nothing needs
  the GSI, nothing is downloaded.

## Mirrors

Point `sources.toml` at your mirror and pin the hash:

```toml
[sources."gsi:14"]
kind    = "gsi"
url     = "https://mirror.example.com/gsi/udc-gsi.zip"
sha256  = "<64 hex chars>"
arch    = "arm64"
grabber = "gsi"
```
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

Google publishes GSIs (plain and GMS-flavored) through its release pages; the
URLs in `sources.toml` are the entries Google lists for Android 13-18. Notes:

- Android 18 (Daifuku beta 2): both `gsi:18` and `gms-gsi:18` point at the direct
  dl.google.com artifact and are pinned with
  the sha256 Google publishes alongside the artifact.
- Android 13-17: URLs are Google's official distribution entries (a license click-through
  page, not a direct zip); **hashes are empty** — download, mirror and pin
  them from the checksums Google publishes (or your mirror) before building.
- Android 8-12: Google has retired those artifacts; `url = ""` until you pin a
  mirror. A mirror is fine — a mirror *without* a pinned hash is not.

GMS variants (`gms-*` packages) grab from `gms-gsi:N`. Those are exactly the
GMS-flavored GSIs Google distributes; a MindTheGapps/OpenGapps-style zip works
too — pin whatever you trust.

## Cache behavior

- A cached GSI is reused: same sha256, no download.
- After a successful build bedrock **removes the GSIs it downloaded during that
  build**, unless you pass `--cache` (or `BEDROCK_KEEP_CACHE=1`). Cache entries
  that existed before the build are never touched by this cleanup.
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

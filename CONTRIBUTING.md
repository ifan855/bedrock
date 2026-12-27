# Contributing to bedrock

The README is the spec; this file tells you how to change the code and the
package repo to match it.

## Adding a package

1. Create `bedrock/<name>.pkg` following the package file format (README,
   "Package files").
2. Add any new sources to `sources.toml` **with a pinned sha256**. Unpinned
   sources make `bedrock build` refuse; that is by design.
3. Validate: `bash test/repo/run.sh` — repo sync parses every package file
   (the parser refuses unknown grabs, unknown partitions, missing sources) and
   runs the resolver against this repo.
4. Build a test image with your package in the plan:
   `bedrock install <name>@<ver> && bedrock build`.
5. Verify: `bedrock verify system.img`.
6. Boot it in Cuttlefish or QEMU: `test/boot/run.sh system.img`.
7. Open a pull request.

Paths in package files are hand-derived from GSI layouts. Document the
provenance of each path in a comment — "where does this file live" is the
hardest question to answer later.

## Adding a grabber

Grabbers are optional preprocessors: APK and single-file sources are fetched
natively, and the built-in `gsi`/`github` grabbers cover the sources that need
pre-processing. Add one only for a source shape neither handles.

1. Copy the closest built-in grabber from `grabbers/`.
2. Implement the contract (README, "Grabbers"): verify the source hash before
   use, preserve SELinux labels and fs_config metadata (`tar --xattrs
   --xattrs-include='*'` or equivalent — never plain `cp`), write only into
   `$OUT`, exit nonzero on any failure.
3. Add a test in `test/grabbers/run.sh` that runs it against a known fixture
   and checks the output tree, xattrs, and fs_config.
4. Document it in the grabber table in the README.

## Testing

- `test/repo/run.sh` — parses every package file; full resolver smoke test
  (repo add -> sync -> install -> plan), including conflict cases. Runs in CI.
- `test/grabbers/run.sh` — runs grabbers against a built fixture ext4 image;
  checks extraction, hash verification and metadata preservation. Skips
  gracefully when e2fsprogs/fuse2fs/attr are missing.
- `test/build/run.sh` — end-to-end build against a fixture GSI: image-root
  files, partition placement, a natively fetched file, a refused wrong hash,
  and the /data app diversion. Falls back to debugfs where FUSE is missing.
- `test/boot/run.sh` — composes images for every supported Android version,
  boots them in Cuttlefish, and checks that the device reaches
  `boot_completed` and `adb shell` works. Requires cuttlefish; never ships
  without booting. These are the important tests.

## The flasher

`scripts/bedrock-flash.sh` is the most safety-sensitive file in the repo.
Every destructive command goes through `run()`; `--dry-run` must always print
exactly what would have happened. Changes to slot selection, lock-state checks
or the /data app install phase deserve a second reviewer.

## Repository layout

See README ("Repository layout") — it is normative. Keep `repo.toml`,
`sources.toml`, `grabbers/` and `scripts/` where they are; third party repos
only strictly need `bedrock/`, but copying this layout is the supported path.

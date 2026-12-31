# bedrock-dedup — offline block-level deduplication for ext4 images.
# Needs libext2fs (Arch: e2fsprogs ships /usr/include/ext2fs; Debian/Ubuntu:
# libext2fs-dev). Build with `make`, put bedrock-dedup on PATH, and
# `bedrock build` will use it automatically on ext4 images (opt out with
# --no-dedup).
CC      ?= cc
CFLAGS  ?= -O2 -Wall -Wextra
LDLIBS  ?= -lext2fs -lcom_err

bedrock-dedup: bedrock-dedup.c
	$(CC) $(CFLAGS) -o $@ $< $(LDLIBS)

clean:
	rm -f bedrock-dedup

.PHONY: clean

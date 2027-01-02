# bedrock tools.
#
# bedrock-dedup — offline block-level deduplication for ext4 images.
# Needs libext2fs (Arch: e2fsprogs ships /usr/include/ext2fs; Debian/Ubuntu:
# libext2fs-dev). Build with `make`, put bedrock-dedup on PATH, and
# `bedrock build` will use it automatically on ext4 images (opt out with
# --no-dedup).
#
# bedrock-avb — appends the AVB hashtree footer that makes an image
# DSU-bootable at all (first-stage init mounts a DSU system image as a
# standalone AVB image and refuses one without a footer). One freestanding
# source file: no libc, no OpenSSL, no python — it runs on a plain Linux and
# inside a composed image (the bedrock-avb package ships a prebuilt arm64
# binary there; Android has no python and no compiler). `bedrock build`
# compiles it automatically when it is missing and a C compiler exists, so
# building by hand is optional. Its output is byte-identical to AOSP's
# python avbtool (external/avb) for the same inputs, signed with the public
# AOSP AVB test key embedded in the source.
CC      ?= cc
CFLAGS  ?= -O2 -Wall -Wextra
LDLIBS  ?= -lext2fs -lcom_err

# freestanding flags: entry stub and syscalls are in the source itself.
# The same flags build it for any arch (see the .aarch64 target).
AVB_CFLAGS = -O2 -static -nostdlib -no-pie -ffreestanding -fno-stack-protector -fno-builtin -Wall -Wextra

all: bedrock-dedup bedrock-avb

bedrock-dedup: bedrock-dedup.c
	$(CC) $(CFLAGS) -o $@ $< $(LDLIBS)

bedrock-avb: bedrock-avb.c
	$(CC) $(AVB_CFLAGS) -o $@ $<

# the device binary (this repo's GSIs are arm64): cross-compile with
# aarch64-linux-gnu-gcc and commit the result — devices have no compiler.
bedrock-avb.aarch64: bedrock-avb.c
	aarch64-linux-gnu-gcc $(AVB_CFLAGS) -o $@ $<

clean:
	rm -f bedrock-dedup bedrock-avb

.PHONY: clean all

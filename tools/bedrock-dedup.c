/*
 * bedrock-dedup — make a composed ext4 Android image store its content the
 * way AOSP's image builder stores the source GSI: sparsely and deduplicated.
 *
 * The problem, measured on the pinned Android 13 arm64 GSI
 * (aosp_arm64-exp-T3B3.230413.003): its filesystem holds 2.22 GiB of logical
 * file content in 1.77 GiB of physical blocks. Composing an image from an
 * extracted tree writes every byte physically — mke2fs -d materializes sparse
 * zero regions — and the composed image lands ~0.55 GiB heavier than the
 * source it was sliced from. (The source also sets the ext4 shared_blocks
 * ro-compat feature; per-block content sharing turns out to be negligible in
 * it — 437,708 mapped blocks hashed to 437,708 unique values — so the savings
 * come from holes, and this tool reproduces holes.)
 *
 * What this tool does to an already-built, already-labeled ext4 image:
 *
 *   1. scans every regular inode's extents, hashing every mapped block
 *      (batched reads along extent runs);
 *   2. re-maps duplicate blocks onto their first occurrence (extent surgery
 *      through the public libext2fs API — replace/insert touch no bitmaps,
 *      so all accounting stays here);
 *   3. punches holes for all-zero runs: the unmapped logical range reads
 *      back as zeros, and the physical blocks are freed;
 *   4. frees every physical block nothing references any more
 *      (ext2fs_block_alloc_stats2 — the official accounting path), sets
 *      EXT4_FEATURE_RO_COMPAT_SHARED_BLOCKS like the source, and writes.
 *
 * Content is preserved byte for byte: holes read as zeros, xattrs (SELinux
 * labels, capabilities), modes and ownership live on inodes and are never
 * touched. Run `e2fsck -fy` afterwards to settle the bitmaps (bedrock does),
 * then `resize2fs -M` to shrink the image file itself.
 *
 * Build:  cc -O2 -o bedrock-dedup bedrock-dedup.c -lext2fs -lcom_err
 *         (needs libext2fs headers: Arch "e2fsprogs", Debian "libext2fs-dev")
 * Usage:  bedrock-dedup IMAGE
 *
 * SPDX-License-Identifier: MIT
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <errno.h>

#include <ext2fs/ext2fs.h>

/* ---------------------------------------------------------------- SHA-256 */
typedef struct { uint32_t s[8]; uint64_t len; uint8_t buf[64]; size_t n; } sha256;
static const uint32_t K[64] = {
	0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
	0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
	0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
	0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
	0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
	0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
	0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
	0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2 };
#define ROR(x,n) (((x)>>(n))|((x)<<(32-(n))))
static void sha256_init(sha256 *c){ c->s[0]=0x6a09e667;c->s[1]=0xbb67ae85;c->s[2]=0x3c6ef372;c->s[3]=0xa54ff53a;
	c->s[4]=0x510e527f;c->s[5]=0x9b05688c;c->s[6]=0x1f83d9ab;c->s[7]=0x5be0cd19; c->len=0; c->n=0; }
static void sha256_block(sha256 *c, const uint8_t *p){
	uint32_t w[64], a,b,cc,d,e,f,g,h,t1,t2; int i;
	for (i=0;i<16;i++) w[i]=((uint32_t)p[i*4]<<24)|((uint32_t)p[i*4+1]<<16)|((uint32_t)p[i*4+2]<<8)|p[i*4+3];
	for (i=16;i<64;i++){ uint32_t s0=ROR(w[i-15],7)^ROR(w[i-15],18)^(w[i-15]>>3);
		uint32_t s1=ROR(w[i-2],17)^ROR(w[i-2],19)^(w[i-2]>>10); w[i]=w[i-16]+s0+w[i-7]+s1; }
	a=c->s[0];b=c->s[1];cc=c->s[2];d=c->s[3];e=c->s[4];f=c->s[5];g=c->s[6];h=c->s[7];
	for (i=0;i<64;i++){
		uint32_t S1=ROR(e,6)^ROR(e,11)^ROR(e,25), ch=(e&f)^((~e)&g);
		t1=h+S1+ch+K[i]+w[i];
		uint32_t S0=ROR(a,2)^ROR(a,13)^ROR(a,22), maj=(a&b)^(a&cc)^(b&cc);
		t2=S0+maj; h=g;g=f;f=e;e=d+t1;d=cc;cc=b;b=a;a=t1+t2;
	}
	c->s[0]+=a;c->s[1]+=b;c->s[2]+=cc;c->s[3]+=d;c->s[4]+=e;c->s[5]+=f;c->s[6]+=g;c->s[7]+=h;
}
static void sha256_update(sha256 *c, const uint8_t *p, size_t n){
	c->len += n;
	while (n) { size_t t = 64 - c->n; if (t > n) t = n;
		memcpy(c->buf + c->n, p, t); c->n += t; p += t; n -= t;
		if (c->n == 64) { sha256_block(c, c->buf); c->n = 0; } }
}
static void sha256_final(sha256 *c, uint8_t out[32]){
	uint64_t bits = c->len * 8; size_t i = c->n;
	c->buf[i++] = 0x80;
	if (i > 56) { memset(c->buf+i, 0, 64-i); sha256_block(c, c->buf); i = 0; }
	memset(c->buf+i, 0, 56-i);
	for (int j = 0; j < 8; j++) c->buf[56+j] = (uint8_t)(bits >> (56 - 8*j));
	sha256_block(c, c->buf); c->n = 0;
	for (int j = 0; j < 8; j++) { out[j*4]=c->s[j]>>24; out[j*4+1]=c->s[j]>>16; out[j*4+2]=c->s[j]>>8; out[j*4+3]=c->s[j]; }
}

/* ------------------------------------------------------------- data model */
typedef struct { ext2_ino_t ino; blk64_t lblk; blk64_t phys; uint8_t hash[32];
	unsigned char zero; } mapping;

static mapping *maps = NULL;
static size_t nmaps = 0, maps_cap = 0;

/* Canonical-block table and free-candidate table are APPENDED to while the
 * image is scanned and sorted once, right before their first lookup: the
 * original insertion-sort-on-add was O(n^2) over ~500k blocks on a full
 * system image — minutes of pure memmove. (Sorted-order among equal-hash
 * entries is arbitrary; the content is identical by definition of the hash,
 * so which duplicate becomes canonical does not matter.) */
typedef struct { uint8_t hash[32]; blk64_t phys; } canonent;
static canonent *canon = NULL;
static size_t ncanon = 0, canon_cap = 0;

struct free_cand { blk64_t phys; size_t refs; };
static struct free_cand *freed_cand = NULL;
static size_t nfreed_cand = 0, freed_cand_cap = 0;

static uint64_t stat_logical = 0, stat_remapped = 0, stat_freed = 0, stat_punched = 0;
static unsigned touched_inodes = 0;

static uint8_t ZERO_HASH[32];          /* sha256 of one zero block */

static int canon_cmp(const void *pa, const void *pb)
{
	return memcmp(((const canonent *)pa)->hash, ((const canonent *)pb)->hash, 32);
}

static int canon_find(const uint8_t *h, blk64_t *out)
{
	size_t lo = 0, hi = ncanon;
	while (lo < hi) {
		size_t mid = (lo + hi) / 2;
		int c = memcmp(canon[mid].hash, h, 32);
		if (c == 0) { *out = canon[mid].phys; return 1; }
		if (c < 0) lo = mid + 1; else hi = mid;
	}
	return 0;
}
static void canon_add(const uint8_t *h, blk64_t phys)
{
	if (ncanon == canon_cap) {
		canon_cap = canon_cap ? canon_cap * 2 : 65536;
		canon = realloc(canon, canon_cap * sizeof(*canon));
		if (!canon) { fprintf(stderr, "bedrock-dedup: out of memory\n"); exit(1); }
	}
	memcpy(canon[ncanon].hash, h, 32);
	canon[ncanon].phys = phys;
	ncanon++;
}
/* sort, then drop duplicate hashes (keep one entry per unique content) */
static void canon_finalize(void)
{
	size_t w, r;
	qsort(canon, ncanon, sizeof(canonent), canon_cmp);
	for (w = 0, r = 0; r < ncanon; r++) {
		if (w && memcmp(canon[w-1].hash, canon[r].hash, 32) == 0) continue;
		canon[w++] = canon[r];
	}
	ncanon = w;
}
static void maps_add(ext2_ino_t ino, blk64_t lblk, blk64_t phys, const uint8_t *h, unsigned char zero)
{
	if (nmaps == maps_cap) {
		maps_cap = maps_cap ? maps_cap * 2 : 65536;
		maps = realloc(maps, maps_cap * sizeof(*maps));
		if (!maps) { fprintf(stderr, "bedrock-dedup: out of memory\n"); exit(1); }
	}
	maps[nmaps].ino = ino; maps[nmaps].lblk = lblk; maps[nmaps].phys = phys;
	memcpy(maps[nmaps].hash, h, 32); maps[nmaps].zero = zero;
	nmaps++;
}

static int cand_cmp(const void *pa, const void *pb)
{
	const struct free_cand *a = pa, *b = pb;
	return (a->phys < b->phys) ? -1 : (a->phys > b->phys);
}

/* register a physical block (delta 0: mark it exists). Append-only; call
 * cand_finalize() before the first delta lookup */
static void cand_register(blk64_t phys)
{
	if (nfreed_cand == freed_cand_cap) {
		freed_cand_cap = freed_cand_cap ? freed_cand_cap * 2 : 65536;
		freed_cand = realloc(freed_cand, freed_cand_cap * sizeof(*freed_cand));
		if (!freed_cand) { fprintf(stderr, "bedrock-dedup: out of memory\n"); exit(1); }
	}
	freed_cand[nfreed_cand].phys = phys;
	freed_cand[nfreed_cand].refs = 0;
	nfreed_cand++;
}
static void cand_finalize(void)
{
	size_t w, r;
	qsort(freed_cand, nfreed_cand, sizeof(*freed_cand), cand_cmp);
	for (w = 0, r = 0; r < nfreed_cand; r++) {
		if (w && freed_cand[w-1].phys == freed_cand[r].phys) {
			freed_cand[w-1].refs += freed_cand[r].refs;
			continue;
		}
		freed_cand[w++] = freed_cand[r];
	}
	nfreed_cand = w;
}

/* adjust a physical block's refcount (delta +1/-1). Sorted-array lookup;
 * a miss is ignored exactly like the delta paths always have. */
static void cand_ref(blk64_t phys, int delta)
{
	size_t lo = 0, hi = nfreed_cand;
	while (lo < hi) {
		size_t m = (lo + hi) / 2;
		if (freed_cand[m].phys < phys) lo = m + 1;
		else if (freed_cand[m].phys > phys) hi = m;
		else { freed_cand[m].refs += delta; return; }
	}
}

/* ---- position-aware extent primitives (public libext2fs API only;
 * replace/insert touch no bitmaps, so block accounting stays in this tool) */

static int ex_open_goto(ext2_filsys fs, ext2_ino_t ino, blk64_t lblk,
			ext2_extent_handle_t *h, struct ext2fs_extent *ext)
{
	errcode_t r = ext2fs_extent_open2(fs, ino, NULL, h);
	if (r) return r;
	r = ext2fs_extent_goto2(*h, 0, lblk);
	if (r) { ext2fs_extent_free(*h); *h = NULL; return r; }
	r = ext2fs_extent_get(*h, EXT2_EXTENT_CURRENT, ext);
	if (r) { ext2fs_extent_free(*h); *h = NULL; }
	return r;
}

/* re-map ONE logical block onto newphys (dedup). The extent containing lblk
 * is split into [head][lblk->newphys][tail] as the position requires. */
static int remap_block(ext2_filsys fs, ext2_ino_t ino, blk64_t lblk, blk64_t newphys)
{
	ext2_extent_handle_t h = NULL;
	struct ext2fs_extent ext, piece;
	errcode_t r = ex_open_goto(fs, ino, lblk, &h, &ext);
	if (r) goto out;

	blk64_t e_lblk = ext.e_lblk, e_len = ext.e_len, e_pblk = ext.e_pblk;
	unsigned e_flags = ext.e_flags;
	blk64_t before = lblk - e_lblk;
	blk64_t after  = e_lblk + e_len - (lblk + 1);

	if (e_len == 1) {
		piece.e_lblk = e_lblk; piece.e_len = 1; piece.e_pblk = newphys;
		piece.e_flags = e_flags & ~EXT2_EXTENT_FLAGS_UNINIT;
		r = ext2fs_extent_replace(h, 0, &piece);
	} else if (before == 0) {
		piece.e_lblk = e_lblk; piece.e_len = 1; piece.e_pblk = newphys;
		piece.e_flags = e_flags & ~EXT2_EXTENT_FLAGS_UNINIT;
		r = ext2fs_extent_replace(h, 0, &piece);
		if (!r) {
			piece.e_lblk = e_lblk + 1; piece.e_len = after;
			piece.e_pblk = e_pblk + 1;
			piece.e_flags = e_flags;
			r = ext2fs_extent_insert(h, EXT2_EXTENT_INSERT_AFTER, &piece);
		}
	} else if (after == 0) {
		piece.e_lblk = e_lblk; piece.e_len = before; piece.e_pblk = e_pblk;
		piece.e_flags = e_flags;
		r = ext2fs_extent_replace(h, 0, &piece);
		if (!r) {
			piece.e_lblk = lblk; piece.e_len = 1; piece.e_pblk = newphys;
			piece.e_flags = e_flags & ~EXT2_EXTENT_FLAGS_UNINIT;
			r = ext2fs_extent_insert(h, EXT2_EXTENT_INSERT_AFTER, &piece);
		}
	} else {
		piece.e_lblk = e_lblk; piece.e_len = before; piece.e_pblk = e_pblk;
		piece.e_flags = e_flags;
		r = ext2fs_extent_replace(h, 0, &piece);
		if (!r) {
			piece.e_lblk = lblk; piece.e_len = 1; piece.e_pblk = newphys;
			piece.e_flags = e_flags & ~EXT2_EXTENT_FLAGS_UNINIT;
			r = ext2fs_extent_insert(h, EXT2_EXTENT_INSERT_AFTER, &piece);
		}
		if (!r) r = ext2fs_extent_goto2(h, 0, lblk);
		if (!r) {
			piece.e_lblk = lblk + 1; piece.e_len = after;
			piece.e_pblk = e_pblk + before + 1;
			piece.e_flags = e_flags;
			r = ext2fs_extent_insert(h, EXT2_EXTENT_INSERT_AFTER, &piece);
		}
	}
out:
	if (h) ext2fs_extent_free(h);
	if (r) {
		fprintf(stderr, "bedrock-dedup: remap op failed (ino %u lblk %llu): %s\n",
			ino, (unsigned long long)lblk, error_message(r));
		return -1;
	}
	ext2fs_fix_extents_checksums(fs, ino, NULL);
	return 0;
}

/* punch the logical range [ls, le] (inclusive): the covered extent portions
 * are removed, creating sparse holes that read back as zeros. The removed
 * range's physical blocks are returned for the caller to free. */
static int punch_range(ext2_filsys fs, ext2_ino_t ino, blk64_t ls, blk64_t le,
		       blk64_t *freed_start, blk64_t *freed_len)
{
	ext2_extent_handle_t h = NULL;
	struct ext2fs_extent ext, piece;
	errcode_t r;

	*freed_len = 0;
	while (ls <= le) {
		blk64_t e_lblk, e_len, e_pblk, end, before, after;
		unsigned e_flags;
		r = ex_open_goto(fs, ino, ls, &h, &ext);
		if (r) goto out;
		e_lblk = ext.e_lblk; e_len = ext.e_len; e_pblk = ext.e_pblk;
		e_flags = ext.e_flags;
		end = e_lblk + e_len - 1;
		if (end > le) end = le;
		before = ls - e_lblk;
		after  = e_lblk + e_len - 1 - end;
		/* the removed portion is [ls..end] */
		*freed_start = e_pblk + (ls - e_lblk);
		*freed_len  = end - ls + 1;

		if (before == 0 && after == 0) {
			r = ext2fs_extent_delete(h, 0);
		} else if (before == 0) {
			piece.e_lblk = end + 1; piece.e_len = after;
			piece.e_pblk = e_pblk + (end + 1 - e_lblk);
			piece.e_flags = e_flags;
			r = ext2fs_extent_replace(h, 0, &piece);
		} else if (after == 0) {
			piece.e_lblk = e_lblk; piece.e_len = before; piece.e_pblk = e_pblk;
			piece.e_flags = e_flags;
			r = ext2fs_extent_replace(h, 0, &piece);
		} else {
			piece.e_lblk = e_lblk; piece.e_len = before; piece.e_pblk = e_pblk;
			piece.e_flags = e_flags;
			r = ext2fs_extent_replace(h, 0, &piece);
			if (!r) {
				piece.e_lblk = end + 1; piece.e_len = after;
				piece.e_pblk = e_pblk + (end + 1 - e_lblk);
				piece.e_flags = e_flags;
				r = ext2fs_extent_insert(h, EXT2_EXTENT_INSERT_AFTER, &piece);
			}
		}
		ext2fs_extent_free(h); h = NULL;
		if (r) goto out;
		ext2fs_fix_extents_checksums(fs, ino, NULL);
		ls = end + 1;
	}
	return 0;
out:
	if (h) ext2fs_extent_free(h);
	if (r) {
		fprintf(stderr, "bedrock-dedup: punch op failed (ino %u lblk %llu): %s\n",
			ino, (unsigned long long)ls, error_message(r));
		return -1;
	}
	return 0;
}

int main(int argc, char **argv)
{
	errcode_t r;
	ext2_filsys fs;
	ext2_inode_scan scan;
	ext2_ino_t ino;
	struct ext2_inode inode;

	if (argc != 2) {
		fprintf(stderr, "usage: bedrock-dedup IMAGE\n");
		return 2;
	}
	r = ext2fs_open(argv[1], EXT2_FLAG_RW, 0, 0, unix_io_manager, &fs);
	if (r) { fprintf(stderr, "bedrock-dedup: cannot open %s: %s\n", argv[1], error_message(r)); return 1; }

	unsigned bs = fs->blocksize;
	uint8_t *zb = calloc(bs, 1);
	uint8_t *buf = malloc(bs * 256);
	if (!zb || !buf) { fprintf(stderr, "bedrock-dedup: out of memory\n"); return 1; }
	sha256 zc; sha256_init(&zc);
	sha256_update(&zc, zb, bs); sha256_final(&zc, ZERO_HASH);
	free(zb);

	/* ---- pass 1: walk extents, hash every mapped block ---- */
	r = ext2fs_open_inode_scan(fs, 0, &scan);
	if (r) { fprintf(stderr, "bedrock-dedup: inode scan failed: %s\n", error_message(r)); return 1; }
	while (1) {
		r = ext2fs_get_next_inode(scan, &ino, &inode);
		if (r) break;
		if (ino == 0) break;                                /* terminal state */
		if (inode.i_links_count == 0) continue;
		if ((inode.i_mode & 0xF000) != 0x8000) continue;
		if (inode.i_flags & EXT4_INLINE_DATA_FL) continue;
		if (!(inode.i_flags & EXT4_EXTENTS_FL)) continue;

		blk64_t nblk = (inode.i_size + bs - 1) / bs;
		if (nblk == 0) continue;
		if (nblk > ext2fs_blocks_count(fs->super)) continue;

		ext2_extent_handle_t h = NULL;
		r = ext2fs_extent_open2(fs, ino, &inode, &h);
		if (r) continue;
		struct ext2fs_extent ext;
		int gone = 0;
		while (!gone) {
			r = ext2fs_extent_get(h, EXT2_EXTENT_NEXT, &ext);
			if (r == EXT2_ET_EXTENT_NO_NEXT) { gone = 1; break; }
			if (r) { gone = 1; break; }
			if (ext.e_flags & EXT2_EXTENT_FLAGS_UNINIT) continue;
			
			blk64_t lend = ext.e_lblk + ext.e_len;
			if (lend > nblk) lend = nblk;
			if (ext.e_lblk >= lend) continue;

			blk64_t l = ext.e_lblk;
			while (l < lend) {
				blk64_t run = lend - l;
				if (run > 256) run = 256;
				r = io_channel_read_blk64(fs->io, ext.e_pblk + (l - ext.e_lblk), run, buf);
				if (r) { gone = 1; break; }
				for (blk64_t k = 0; k < run; k++) {
					uint8_t *b = buf + k * bs;
					uint8_t hh[32]; sha256 c; sha256_init(&c);
					sha256_update(&c, b, bs); sha256_final(&c, hh);
					unsigned char iszero = (memcmp(hh, ZERO_HASH, 32) == 0);
					maps_add(ino, l + k, ext.e_pblk + (l - ext.e_lblk) + k, hh, iszero);
					stat_logical += bs;
				}
				l += run;
			}
			if (gone) break;
		}
		ext2fs_extent_free(h);
	}
	ext2fs_close_inode_scan(scan);
	fprintf(stderr, "bedrock-dedup: %zu mapped block(s), %.2f GiB logical\n",
		nmaps, (double)stat_logical / 1073741824.0);

	/* ---- canonical block per content hash (dedup) ---- */
	for (size_t i = 0; i < nmaps; i++)
		canon_add(maps[i].hash, maps[i].phys);
	canon_finalize();
	fprintf(stderr, "bedrock-dedup: %zu unique content hash(es)\n", ncanon);

	/* ---- register every original physical block ---- */
	for (size_t i = 0; i < nmaps; i++)
		cand_register(maps[i].phys);
	cand_finalize();

	/* ---- pass 2: re-map duplicate blocks onto their canonical block ---- */
	size_t i = 0;
	unsigned long remaps_done = 0;
	while (i < nmaps) {
		ext2_ino_t cur = maps[i].ino;
		unsigned did = 0;
		for (; i < nmaps && maps[i].ino == cur; i++) {
			blk64_t c;
			if (!canon_find(maps[i].hash, &c)) continue;
			if (c == maps[i].phys) continue;
			if (remap_block(fs, cur, maps[i].lblk, c) != 0) {
				fprintf(stderr, "bedrock-dedup: remap failed: inode %u block %llu\n",
					cur, (unsigned long long)maps[i].lblk);
				return 1;
			}
			maps[i].phys = c;
			stat_remapped += bs;
			did = 1;
			if (++remaps_done % 500 == 0)
				fprintf(stderr, "bedrock-dedup: %lu block(s) re-mapped\n", remaps_done);
		}
		if (did) touched_inodes++;
	}
	fprintf(stderr, "bedrock-dedup: remapped %.2f GiB across %u inode(s)\n",
		(double)stat_remapped / 1073741824.0, touched_inodes);

	/* ---- pass 3: punch holes for all-zero runs ---- */
	i = 0;
	unsigned long punched_runs = 0;
	while (i < nmaps) {
		ext2_ino_t cur = maps[i].ino;
		unsigned did = 0;
		for (; i < nmaps && maps[i].ino == cur; i++) {
			if (!maps[i].zero) continue;
			if (maps[i].phys == 0) continue;    /* already punched */
			/* the run extends over consecutive zero blocks of this inode */
			blk64_t run_start = maps[i].lblk, run_end = run_start + 1;
			size_t j = i;
			while (j + 1 < nmaps && maps[j+1].ino == cur &&
			       maps[j+1].zero && maps[j+1].lblk == run_end) {
				j++; run_end++;
			}
			size_t run_len = run_end - run_start;
			blk64_t freed_start = 0, freed_len = 0;
			if (punch_range(fs, cur, run_start, run_end - 1, &freed_start, &freed_len) != 0)
				return 1;
			for (blk64_t p = freed_start; p < freed_start + freed_len; p++)
				cand_ref(p, -1);   /* punched: drop the registration */
			for (size_t k = i; k <= j; k++)
				maps[k].phys = 0;
			stat_punched += bs * run_len;
			did = 1;
			punched_runs++;
			i = j;   /* the for-loop's i++ moves past the run */
		}
		if (did) touched_inodes++;
	}
	fprintf(stderr, "bedrock-dedup: punched %lu zero run(s), %.2f GiB\n",
		punched_runs, (double)stat_punched / 1073741824.0);

	/* ---- free every physical block nothing references any more ---- */
	r = ext2fs_read_block_bitmap(fs);
	if (r) { fprintf(stderr, "bedrock-dedup: cannot read bitmaps: %s\n", error_message(r)); return 1; }
	for (size_t b = 0; b < nmaps; b++)
		if (maps[b].phys)
			cand_ref(maps[b].phys, +1);
	for (size_t a = 0; a < nfreed_cand; a++) {
		if (freed_cand[a].refs == 0) {
			ext2fs_block_alloc_stats2(fs, freed_cand[a].phys, 0);
			stat_freed += bs;
		}
	}
	fprintf(stderr, "bedrock-dedup: freed %.2f GiB\n", (double)stat_freed / 1073741824.0);

	/* ---- feature flag + write ---- */
	ext2fs_set_feature_shared_blocks(fs->super);
	ext2fs_mark_super_dirty(fs);
	ext2fs_write_bitmaps(fs);
	r = ext2fs_close2(fs, 0);
	if (r) { fprintf(stderr, "bedrock-dedup: close failed: %s\n", error_message(r)); return 1; }

	printf("bedrock-dedup: %s: logical %.2f GiB, dedup %.2f GiB, holes %.2f GiB, freed %.2f GiB, inodes %u\n",
		argv[1], (double)stat_logical / 1073741824.0,
		(double)stat_remapped / 1073741824.0,
		(double)stat_punched / 1073741824.0,
		(double)stat_freed / 1073741824.0, touched_inodes);

	free(buf); free(maps); free(canon); free(freed_cand);
	return 0;
}

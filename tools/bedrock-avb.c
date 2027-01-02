/*
 * bedrock-avb — append, erase and verify the AVB hashtree footer a DSU boot
 * requires, with no runtime dependencies at all.
 *
 * Why this exists: a DSU boot mounts the system image as a *standalone* AVB
 * image. First-stage init (FirstStageMountVBootV2::SetUpDmVerity) loads the
 * vbmeta out of the image's own footer — the AVBf magic in the last 64 bytes
 * — and refuses the mount when there is none ("Failed to load offline vbmeta
 * for /system"): init panics, three boot attempts later the DSU session is
 * abandoned and the device reverts to the original OS. Every GSI AOSP
 * builds carries such a footer. This tool appends the same structure to a
 * composed image: a sha256 Merkle hashtree over the filesystem bytes, a
 * vbmeta blob signed with the public AOSP test key, and the footer that
 * points at it. On an unlocked device the unknown key is tolerated
 * (fs_avb.cpp: allow_verification_error) and dm-verity runs off the image's
 * own, self-consistent hashtree. A locked device only accepts the vendor's
 * key — no unsigned composer can DSU-boot there, by design.
 *
 * The output is byte-identical to what AOSP's avbtool (Python) produces for
 * the same inputs — the structures below are ported from avbtool 1.2.0
 * (external/avb/avbtool.py, Apache-2.0) — but it needs no Python, no
 * cryptography module and no OpenSSL, because it must also run where those
 * cannot: on a PC with a plain C compiler, and inside a composed image,
 * where Android has neither Python nor a compiler. One freestanding source
 * file, raw Linux syscalls only, builds for x86_64 and aarch64 alike:
 *
 *   cc -O2 -static -nostdlib -no-pie -ffreestanding -fno-stack-protector \
 *      -fno-builtin -o bedrock-avb bedrock-avb.c
 *
 * (aarch64: aarch64-linux-gnu-gcc with the same flags)
 *
 * Modes:
 *   bedrock-avb sign   --image IMG [--prop k:v]... [--salt HEX]
 *                       [--partition-size N] [--max-size N]
 *                       [--release-string STR]
 *       Appends hashtree + vbmeta + footer. Idempotent: an existing footer
 *       is erased first. The salt defaults to empty, so identical input
 *       bytes produce identical output. --partition-size N pads the image
 *       to exactly N bytes (avbtool's layout); by default the image grows
 *       by tree + vbmeta + one final block. --max-size N refuses to exceed
 *       the ceiling instead.
 *   bedrock-avb erase  --image IMG
 *       Truncates back to the pre-footer size (from the footer).
 *   bedrock-avb verify --image IMG
 *       Checks footer, vbmeta hash, RSA signature, and recomputes the root
 *       digest over the image bytes. Exit 0 valid, 1 not.
 *
 * The signing key embedded below is the public AOSP AVB test key — the
 * *public* test key pair AOSP ships in external/avb/test/data/
 * (testkey_rsa2048.pem). AOSP publishes it on purpose: signing an image for
 * a device that accepts unknown keys must not require a secret — and only
 * unlocked devices accept unknown keys at all.
 *
 * Copyright 2027 the bedrock authors.
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

typedef unsigned char u8;
typedef unsigned int u32;
typedef unsigned long long u64;

/* ======================= freestanding runtime ========================= */

#if defined(__x86_64__)
static long sysc(long n, long a, long b, long c, long d, long e, long f){
  long ret;
  register long r10 __asm__("r10") = d;
  register long r8  __asm__("r8")  = e;
  register long r9  __asm__("r9")  = f;
  __asm__ volatile("syscall"
                   : "=a"(ret)
                   : "a"(n), "D"(a), "S"(b), "d"(c), "r"(r10), "r"(r8), "r"(r9)
                   : "rcx", "r11", "memory");
  return ret;
}
#define SYS_read       0
#define SYS_write      1
#define SYS_close      3
#define SYS_lseek      8
#define SYS_pread64   17
#define SYS_pwrite64  18
#define SYS_ftruncate 77
#define SYS_openat   257
#define SYS_exit      60
#elif defined(__aarch64__)
static long sysc(long n, long a, long b, long c, long d, long e, long f){
  register long x8 __asm__("x8") = n;
  register long x0 __asm__("x0") = a;
  register long x1 __asm__("x1") = b;
  register long x2 __asm__("x2") = c;
  register long x3 __asm__("x3") = d;
  register long x4 __asm__("x4") = e;
  register long x5 __asm__("x5") = f;
  __asm__ volatile("svc #0"
                   : "=r"(x0)
                   : "r"(x8), "r"(x0), "r"(x1), "r"(x2), "r"(x3), "r"(x4), "r"(x5)
                   : "memory");
  return x0;
}
#define SYS_read       63
#define SYS_write      64
#define SYS_openat     56
#define SYS_close      57
#define SYS_lseek      62
#define SYS_pread64    67
#define SYS_pwrite64   68
#define SYS_ftruncate  46
#define SYS_exit       93
#else
#error "bedrock-avb supports x86_64 and aarch64 only"
#endif

#define AT_FDCWD (-100)
#define O_RDWR   2

static long sys_open(const char *path){
  return sysc(SYS_openat, AT_FDCWD, (long)path, O_RDWR, 0, 0, 0);
}
static long sys_write(int fd, const void *buf, u64 n){
  return sysc(SYS_write, fd, (long)buf, n, 0, 0, 0);
}
static long sys_pread(int fd, void *buf, u64 n, u64 off){
  return sysc(SYS_pread64, fd, (long)buf, n, off, 0, 0);
}
static long sys_pwrite(int fd, const void *buf, u64 n, u64 off){
  return sysc(SYS_pwrite64, fd, (long)buf, n, off, 0, 0);
}
static long sys_lseek(int fd, u64 off, int whence){
  return sysc(SYS_lseek, fd, off, whence, 0, 0, 0);
}
static long sys_ftruncate(int fd, u64 len){
  return sysc(SYS_ftruncate, fd, len, 0, 0, 0, 0);
}
static void sys_exit(int code){
  sysc(SYS_exit, code, 0, 0, 0, 0, 0);
  for(;;);
}

/* The compiler may emit calls to these even in freestanding code (aggregate
 * copies); without them the link fails. */
void *memcpy(void *d, const void *s, u64 n){
  u8 *dd = d; const u8 *ss = s;
  while(n--) *dd++ = *ss++;
  return d;
}
void *memset(void *d, int c, u64 n){
  u8 *dd = d;
  while(n--) *dd++ = (u8)c;
  return d;
}
int memcmp(const void *a, const void *b, u64 n){
  const u8 *aa = a, *bb = b;
  while(n--){
    if(*aa != *bb) return (int)*aa - (int)*bb;
    aa++; bb++;
  }
  return 0;
}

/* ------------------------------ tiny stdio --------------------------- */

static u64 slen(const char *s){ u64 n=0; while(s[n]) n++; return n; }
static int cmp(const char *a, const char *b){
  while(*a && *a == *b){ a++; b++; }
  return (int)(u8)*a - (int)(u8)*b;
}
static int wr(int fd, const void *s, u64 n){
  const char *p = s;
  u64 done = 0;
  while(done < n){
    long r = sys_write(fd, p + done, n - done);
    if(r <= 0) return -1;
    done += (u64)r;
  }
  return 0;
}
static void out(const char *s){ wr(1, s, slen(s)); }
static void err(const char *s){ wr(2, s, slen(s)); }
static void outu_(u64 v){
  char b[24]; int i=24;
  if(!v){ out("0"); return; }
  while(v){ b[--i]=(char)('0'+(v%10)); v/=10; }
  wr(1, b+i, (u64)(24-i));
}
static void outhex_(const u8 *p, u64 n){
  const char *h="0123456789abcdef";
  char b[2];
  for(u64 i=0;i<n;i++){ b[0]=h[p[i]>>4]; b[1]=h[p[i]&15]; wr(1,b,2); }
}
static int hexval(char c){
  if(c>='0'&&c<='9') return c-'0';
  if(c>='a'&&c<='f') return c-'a'+10;
  if(c>='A'&&c<='F') return c-'A'+10;
  return -1;
}
static void die(const char *msg, const char *arg, int rc){
  err("bedrock-avb: "); err(msg);
  if(arg) err(arg);
  err("\n");
  sys_exit(rc);
}

static u64 round_mult(u64 n, u64 m){ return ((n + m - 1) / m) * m; }

/* big-endian put/get */
static void be32p(u8 *p, u32 v){
  p[0]=(u8)(v>>24); p[1]=(u8)(v>>16); p[2]=(u8)(v>>8); p[3]=(u8)v;
}
static void be64p(u8 *p, u64 v){
  be32p(p, (u32)(v>>32)); be32p(p+4, (u32)v);
}
static u32 be32g(const u8 *p){
  return ((u32)p[0]<<24)|((u32)p[1]<<16)|((u32)p[2]<<8)|(u32)p[3];
}
static u64 be64g(const u8 *p){
  return ((u64)be32g(p)<<32)|be32g(p+4);
}

/* ================================ SHA-256 ============================= */
/* FIPS 180-4, verified against sha256sum. */

typedef struct { u32 h[8]; u64 len; u8 buf[64]; u64 buflen; } sha256_ctx;

static const u32 K256[64] = {
  0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
  0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
  0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
  0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
  0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
  0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
  0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
  0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2
};
#define ROR(x,n) (((x)>>(n))|((x)<<(32-(n))))
static void sha256_block(sha256_ctx *c, const u8 *p){
  u32 w[64], a,b,cc,d,e,f,g,h; int i;
  for(i=0;i<16;i++) w[i]=be32g(p+4*i);
  for(i=16;i<64;i++){
    u32 s0=ROR(w[i-15],7)^ROR(w[i-15],18)^(w[i-15]>>3);
    u32 s1=ROR(w[i-2],17)^ROR(w[i-2],19)^(w[i-2]>>10);
    w[i]=w[i-16]+s0+w[i-7]+s1;
  }
  a=c->h[0];b=c->h[1];cc=c->h[2];d=c->h[3];e=c->h[4];f=c->h[5];g=c->h[6];h=c->h[7];
  for(i=0;i<64;i++){
    u32 S1=ROR(e,6)^ROR(e,11)^ROR(e,25);
    u32 ch=(e&f)^((~e)&g);
    u32 t1=h+S1+ch+K256[i]+w[i];
    u32 S0=ROR(a,2)^ROR(a,13)^ROR(a,22);
    u32 mj=(a&b)^(a&cc)^(b&cc);
    u32 t2=S0+mj;
    h=g; g=f; f=e; e=d+t1; d=cc; cc=b; b=a; a=t1+t2;
  }
  c->h[0]+=a;c->h[1]+=b;c->h[2]+=cc;c->h[3]+=d;
  c->h[4]+=e;c->h[5]+=f;c->h[6]+=g;c->h[7]+=h;
}
static void sha256_init(sha256_ctx *c){
  c->h[0]=0x6a09e667;c->h[1]=0xbb67ae85;c->h[2]=0x3c6ef372;c->h[3]=0xa54ff53a;
  c->h[4]=0x510e527f;c->h[5]=0x9b05688c;c->h[6]=0x1f83d9ab;c->h[7]=0x5be0cd19;
  c->len=0; c->buflen=0;
}
static void sha256_update(sha256_ctx *c, const u8 *p, u64 n){
  c->len += n;
  if(c->buflen){
    u64 take = 64 - c->buflen; if(take > n) take = n;
    memcpy(c->buf + c->buflen, p, take);
    c->buflen += take; p += take; n -= take;
    if(c->buflen == 64){ sha256_block(c, c->buf); c->buflen = 0; }
  }
  while(n >= 64){ sha256_block(c, p); p += 64; n -= 64; }
  if(n){ memcpy(c->buf, p, n); c->buflen = n; }
}
static void sha256_final(sha256_ctx *c, u8 *out32){
  u64 bits = c->len * 8;              /* capture before padding updates len */
  u8 tail[72]; u64 tlen = 0;
  tail[tlen++] = 0x80;
  while(((c->buflen + tlen) & 63) != 56) tail[tlen++] = 0;
  be64p(tail + tlen, bits); tlen += 8;
  sha256_update(c, tail, tlen);       /* flushes every buffered byte */
  for(int i=0;i<8;i++) be32p(out32+4*i, c->h[i]);
}

/* =========================== bignum (RSA-2048) ======================== */
/* Fixed 64-limb (2048-bit) little-endian u32 arrays, wide 128-limb
 * products, binary long-division reduction. Enough for one RSA signature
 * and one verification — clarity beats speed. */

#define BN_LIMBS 64
typedef struct { u32 d[BN_LIMBS]; } bn;
typedef struct { u32 d[BN_LIMBS*2]; } bnw;

static int bn_top(const bn *a){
  for(int i=BN_LIMBS-1;i>=0;i--) if(a->d[i]) return i+1;
  return 0;
}
static void bn_zero(bn *a){ memset(a,0,sizeof(bn)); }
static int bn_cmp(const bn *a, const bn *b){
  for(int i=BN_LIMBS-1;i>=0;i--){
    if(a->d[i]<b->d[i]) return -1;
    if(a->d[i]>b->d[i]) return 1;
  }
  return 0;
}
static void bn_sub(bn *a, const bn *b){        /* a -= b, assumes a >= b */
  u64 borrow=0;
  for(int i=0;i<BN_LIMBS;i++){
    u64 t = (u64)a->d[i] - b->d[i] - borrow;
    a->d[i]=(u32)t; borrow = t>>63;
  }
}
static u32 bn_add(bn *a, const bn *b){        /* a += b, returns carry */
  u64 carry=0;
  for(int i=0;i<BN_LIMBS;i++){
    u64 t=(u64)a->d[i]+b->d[i]+carry;
    a->d[i]=(u32)t; carry=t>>32;
  }
  return (u32)carry;
}
static void bn_mul(const bn *a, const bn *b, bnw *w){
  memset(w,0,sizeof(bnw));
  for(int i=0;i<BN_LIMBS;i++){
    if(!a->d[i]) continue;
    u64 carry=0;
    for(int j=0;j<BN_LIMBS;j++){
      u64 t=(u64)a->d[i]*b->d[j] + w->d[i+j] + carry;
      w->d[i+j]=(u32)t; carry=t>>32;
    }
    w->d[i+BN_LIMBS]=(u32)carry;
  }
}
/* r = w mod m — binary long division, remainder kept in mlen+1 limbs. */
static void bn_mod(const bnw *w, const bn *m, bn *r){
  int mlen = bn_top(m);
  if(mlen==0){ bn_zero(r); return; }
  u32 rem[BN_LIMBS+1];
  memset(rem,0,sizeof(rem));
  int top = BN_LIMBS*2*32-1;              /* top bit of the 128-limb dividend */
  while(top>=0 && !(w->d[top/32] & (1u<<(top%32)))) top--;
  for(int bit=top; bit>=0; bit--){
    /* rem = rem << 1 | dividend bit, over mlen+1 limbs */
    u32 carry = (u32)((w->d[bit/32]>>(bit%32))&1);
    for(int i=0;i<=mlen;i++){
      u32 nv = (rem[i]<<1)|carry;
      carry = rem[i]>>31;
      rem[i]=nv;
    }
    /* subtract m when rem >= m (rem < 2m here) */
    int ge;
    if(rem[mlen]) ge=1;
    else{
      ge=1;                              /* assume equal until proven below */
      for(int i=mlen-1;i>=0;i--){
        if(rem[i]!=m->d[i]){ ge = rem[i]>m->d[i]; break; }
      }
    }
    if(ge){
      u64 borrow=0;
      for(int i=0;i<mlen;i++){
        u64 t=(u64)rem[i]-m->d[i]-borrow;
        rem[i]=(u32)t; borrow=t>>63;
      }
      rem[mlen]-=(u32)borrow;
    }
  }
  bn_zero(r);
  memcpy(r->d, rem, sizeof(u32)*mlen);
}
static void bn_mulmod(const bn *a, const bn *b, const bn *m, bn *r){
  bnw w; bn_mul(a,b,&w); bn_mod(&w,m,r);
}
static void bn_modexp(const bn *base, const bn *exp, const bn *m, bn *r){
  bn result; bn_zero(&result); result.d[0]=1;
  int top=bn_top(exp);
  for(int limb=top-1; limb>=0; limb--){
    for(int bit=31; bit>=0; bit--){
      bn t;
      bn_mulmod(&result,&result,m,&t); result=t;         /* square */
      if(exp->d[limb] & (1u<<bit)){
        bn_mulmod(&result,base,m,&t); result=t;          /* multiply */
      }
    }
  }
  *r=result;
}
static int bn_from_hex(bn *a, const char *hex){
  bn_zero(a);
  u64 n=slen(hex);
  if(n > BN_LIMBS*8) return -1;
  for(u64 i=0;i<n;i++){
    char c=hex[n-1-i];
    u32 v;
    if(c>='0'&&c<='9') v=(u32)(c-'0');
    else if(c>='a'&&c<='f') v=(u32)(c-'a'+10);
    else if(c>='A'&&c<='F') v=(u32)(c-'A'+10);
    else return -1;
    a->d[i/8] |= v << (4*(i%8));
  }
  return 0;
}
static void bn_from_be(bn *a, const u8 *p, u64 n){   /* n <= 256 bytes */
  bn_zero(a);
  for(u64 i=0;i<n;i++)
    a->d[(n-1-i)/4] |= ((u32)p[i]) << (8*((n-1-i)%4));
}
static void bn_to_be(const bn *a, u8 *p, u64 n){     /* n bytes big-endian */
  for(u64 i=0;i<n;i++)
    p[i]=(u8)(a->d[(n-1-i)/4] >> (8*((n-1-i)%4)));
}

/* -------- the public AOSP AVB test key (RSA-2048, exponent 65537) ------
 * This is external/avb/test/data/testkey_rsa2048.pem from AOSP — the key
 * avbtool's own tests use, published openly. NOT the platform/APK signing
 * testkey (build/make/target/product/security/testkey.pk8), which looks
 * similar but carries exponent 3 — libavb hardcodes 65537, so a key with
 * any other exponent produces vbmetas no device can verify. */
static const char *KEY_N =
  "C65551DD3224A2E00EBC7EFDBDA2538058697EF54A4087959054593D55CAFF36"
  "341AFAE1E0902A1A32685BF3DFAD0BF9B1D0F7EAAB471F76BE1B984B67A362FA"
  "DFE6B5F8EE73165FB8B182DE4989D53DD7A842998175C8D8847BBD54A8226444"
  "BC3406103C89C2D1F32C036591B1A0D1C82156159948202774EF017A76A50B6B"
  "FDE3FAED0DF90F7A41FA76053749FE344F4B0149E498F7898ECD36AA391DA97D"
  "5D6B5A52D17569A8DF7CDE1C1BF9D9195BB7474CB9702EADE5D6887CED926E46"
  "0810B576033E09AC4DB62CCD1200BDD4A703D31B910823365B11FEAF5969B33C"
  "8824372D61BAC599511897F92342969F872ECDB24D5FA924F245DAE26526264D";
static const char *KEY_P =
  "EB3B9FB619A8D69A82EA2F7C875146CC7166BD72240C83B2BEB0DF2188983658"
  "8EEE1CE1663DE5EB0EDA43F7140E29D1CEC5850179A0E6F5AC1B8710FA77E9CA"
  "4BE1A19E2BCEDC6AA4DFABADD6640BA3A13669AFD2E90516E42FBC3FC46EE3A5"
  "0FDC96903CB07CC7190B3F9DE971A0EB42EC4D75F0589182F0FF8DD8653322FD";
static const char *KEY_Q =
  "D7D7BF2A0DD69A657D3DB147C40E8D267E437E52FFE480B4CB819C7C77974A87"
  "D9B6C18DCBCCD4C3435A39D10F269886246E8BE280EEDA9F89BD3DF97A41DE0E"
  "43E8EBFB96CFCB771D12FD5726556B626B61CAF32F222C6B68928059290E4068"
  "55F689053CFAD0B887AF469C96102AA37080253387CFA01D7E58E3AA03893991";
static const char *KEY_DP =
  "6293B1F255FE73307CFC36BA30DAD698864D4FC6AD64B12C0ECD80344551C434"
  "8871309924877BFA6D56FA74686B270B4D6368C19D7ED84ACBBD1D74F801986F"
  "B62CEFD5A0F62758698F721A7F659D9B0CCC08AE2DEC88BD7712AA08EF00A955"
  "5AB84E4053AE821BCD5AF165F39632A164823253E24CBB6DEC20AC08AB202AE1";
static const char *KEY_DQ =
  "60748A7A199B087E481C94A7B486A82F468794E1347781C8C994CF409414E8FA"
  "92A168179CB69971F51C51F009EC3E86DBAB071A1E721F02E283CE3939984BCA"
  "6630A59C55C5E070076F20059D1CD9132F5791616173CD13E6B46964EEC2EEA7"
  "719AED9A88A8B13375772F7FF4539F2A50B1036EE6C7330F5B1210133EE748F1";
static const char *KEY_QI =
  "710488C9BF86BF53E3585B422FCB61A9D69E5170D6E7BEA2C2AE17C6D742EC67"
  "9C736E153FDCFBDFC0BD6860A86E9B3841EEFA9FC83EB626E2D04C625C2CCA1E"
  "275C2C8680324B6CB21FCCAC0A0160AD1FD2F09F20D584EA30187F6C85D47EB1"
  "6DC4C3DEF179FD362801F8565340344981578B1036A596BEC62B7059B6ACE74B";

/* s = m^d mod n via CRT-Garner; m and s are 256-byte values. */
static void rsa_sign(const bn *m, bn *s){
  static bn n,p,q,dp,dq,qi;
  bn_from_hex(&n,KEY_N); bn_from_hex(&p,KEY_P); bn_from_hex(&q,KEY_Q);
  bn_from_hex(&dp,KEY_DP); bn_from_hex(&dq,KEY_DQ); bn_from_hex(&qi,KEY_QI);
  bn m1,m2,d,h,hq;
  bn_modexp(m,&dp,&p,&m1);
  bn_modexp(m,&dq,&q,&m2);
  /* d = (m1 - m2) mod p */
  if(bn_cmp(&m1,&m2) >= 0){ d=m1; bn_sub(&d,&m2); }
  else{ d=p; bn_sub(&d,&m2); bn_add(&d,&m1); if(bn_cmp(&d,&p)>=0) bn_sub(&d,&p); }
  /* h = qinv * d mod p ; s = m2 + h*q  (h < p, so h*q < p*q = n) */
  bn_mulmod(&d,&qi,&p,&h);
  bn_mulmod(&h,&q,&n,&hq);
  *s=m2; bn_add(s,&hq);
}
/* verify: s^65537 mod n == m ? */
static int rsa_verify(const bn *s, const bn *m){
  bn n,e,r;
  bn_from_hex(&n,KEY_N);
  bn_zero(&e); e.d[0]=65537;
  bn_modexp(s,&e,&n,&r);
  return bn_cmp(&r,m)==0;
}

/* ============================ AVB structures ========================== */

#define FOOTER_SIZE 64
#define VBMETA_HDR  256
#define HT_FIXED    180            /* tag+nbf + fields + 60 reserved bytes */
#define PROP_FIXED  32
#define KEY_BLOB_SIZE (8 + 2*256)   /* num_bits + n0inv + n + rr           */
#define MAX_VBMETA 8192
#define MAX_PROPS 16
#define BLOCK 4096
#define HASH_LEN 32
#define LEVEL_BUFSZ (64u*1024*1024) /* one hashtree level; ~5 GiB images   */
#define MAX_LEVELS 32
#define NOWRITE ((u64)-1)

static u8 levelbuf[LEVEL_BUFSZ];
static u8 vbmeta[MAX_VBMETA];
static u8 g_salt[64];  static u64 g_saltlen = 0;    /* default: empty */
static char g_release[48];

static const char RELEASE_DEFAULT[] = "bedrock-avb 1.0.0";

struct prop { const char *k; const char *v; };
static struct prop g_props[MAX_PROPS];
static int g_nprops = 0;
static int g_fd = -1;
static int g_verify_tree = 0;   /* generate_tree: compare stored tree, not write */

/* salted block hasher: sha256(salt || block, zero-padded to BLOCK) */
static void hash_block(u8 *out32, const u8 *data, u64 len){
  static const u8 zeros[BLOCK];
  sha256_ctx c; sha256_init(&c);
  if(g_saltlen) sha256_update(&c, g_salt, g_saltlen);
  sha256_update(&c, data, len);
  if(len < BLOCK) sha256_update(&c, zeros, BLOCK-len);
  sha256_final(&c, out32);
}

/* tree geometry: sizes per level (padded to BLOCK), bottom-up like avbtool */
static u64 tree_geometry(u64 image_size, u64 *level_size, u64 *level_off,
                         int *num_levels){
  u64 size = image_size; int n = 0;
  if(image_size == 0) return 0;
  while(size > BLOCK){
    if(n >= MAX_LEVELS) return 0;      /* image too large */
    u64 nb = (size + BLOCK - 1)/BLOCK;
    level_size[n++] = round_mult(nb*HASH_LEN, BLOCK);
    size = level_size[n-1];
  }
  *num_levels = n;
  u64 tree_size = 0;
  for(int i=0;i<n;i++) tree_size += level_size[i];
  /* level i is stored at the sum of the sizes of the levels above it */
  for(int i=0;i<n;i++){
    u64 o=0;
    for(int m=i+1;m<n;m++) o += level_size[m];
    level_off[i]=o;
  }
  return tree_size;
}

/* Merkle tree over the first image_size bytes. write_at >= 0: persist the
 * levels into the image at write_at (sign). NOWRITE: root only (verify).
 * Port of avbtool generate_hash_tree. 0 ok, -1 error. */
static int generate_tree(u64 image_size, u64 write_at, u8 *root_digest){
  u64 level_size[MAX_LEVELS], level_off[MAX_LEVELS];
  int num_levels;
  u64 tree_size = tree_geometry(image_size, level_size, level_off, &num_levels);
  if(image_size == 0) return -1;
  (void)tree_size;

  u8 block[BLOCK];
  if(image_size == BLOCK){
    if(sys_pread(g_fd, block, BLOCK, 0) != BLOCK) return -1;
    hash_block(root_digest, block, BLOCK);
    return 0;
  }
  u64 src_size = image_size;
  for(int level_num=0; level_num<num_levels; level_num++){
    if(level_size[level_num] > LEVEL_BUFSZ) return -1;
    u64 out_off=0, remaining=src_size;
    while(remaining > 0){
      u64 take = remaining < BLOCK ? remaining : BLOCK;
      const u8 *src;
      if(level_num == 0){
        if(sys_pread(g_fd, block, BLOCK, src_size-remaining) != BLOCK)
          return -1;                        /* image is block-aligned */
        src = block;
      } else {
        src = levelbuf + (src_size - remaining);
      }
      hash_block(levelbuf + out_off, src, take);
      out_off += HASH_LEN;
      remaining -= take;
    }
    /* pad the level to a BLOCK multiple (levelbuf is zero-filled) */
    for(u64 i=out_off; i<level_size[level_num]; i++) levelbuf[i]=0;
    if(write_at != NOWRITE){
      u64 off = write_at + level_off[level_num];
      if(g_verify_tree){
        /* verify mode: the stored tree bytes must match the recompute */
        u8 cmp_[1u<<20];
        for(u64 done=0; done<level_size[level_num];){
          u64 take = level_size[level_num]-done;
          if(take > sizeof(cmp_)) take = sizeof(cmp_);
          if(sys_pread(g_fd, cmp_, take, off+done) != (long)take) return -1;
          if(memcmp(cmp_, levelbuf+done, take) != 0) return -2;
          done += take;
        }
      } else {
        for(u64 done=0; done<level_size[level_num];){
          u64 take = level_size[level_num]-done;
          if(take > (1u<<20)) take = 1u<<20;
          if(sys_pwrite(g_fd, levelbuf+done, take, off+done) != (long)take)
            return -1;
          done += take;
        }
      }
    }
    src_size = level_size[level_num];
    if(num_levels == 1 || (level_num+1 == num_levels)){
      /* topmost level: root = sha256(salt || padded level) */
      sha256_ctx c; sha256_init(&c);
      if(g_saltlen) sha256_update(&c, g_salt, g_saltlen);
      sha256_update(&c, levelbuf, level_size[level_num]);
      sha256_final(&c, root_digest);
      return 0;
    }
  }
  return -1;                              /* unreachable */
}

/* assemble header + auth + aux into vbmeta[]; returns its length */
static u64 build_vbmeta(u64 image_size, u64 tree_offset, u64 tree_size,
                        const u8 *root_digest){
  u8 *desc = vbmeta + VBMETA_HDR + 320;    /* aux starts after the auth block */
  u64 dlen = 0;
  /* hashtree descriptor first (avbtool's order) */
  {
    const char *pn = "system"; const u64 pnlen = 6;
    u64 nbf  = HT_FIXED + pnlen + g_saltlen + HASH_LEN - 16;
    u64 nbfp = round_mult(nbf, 8);
    u8 *d = desc + dlen;
    memset(d, 0, 16 + nbfp);
    be64p(d, 1);                          /* tag: hashtree */
    be64p(d+8, nbfp);
    be32p(d+16, 1);                       /* dm_verity_version */
    be64p(d+20, image_size);
    be64p(d+28, tree_offset);
    be64p(d+36, tree_size);
    be32p(d+44, BLOCK);                   /* data_block_size */
    be32p(d+48, BLOCK);                   /* hash_block_size */
    memcpy(d+72, "sha256", 6);            /* hash_algorithm[32] */
    be32p(d+104, (u32)pnlen);
    be32p(d+108, (u32)g_saltlen);
    be32p(d+112, HASH_LEN);
    memcpy(d+HT_FIXED, pn, pnlen);
    if(g_saltlen) memcpy(d+HT_FIXED+pnlen, g_salt, g_saltlen);
    memcpy(d+HT_FIXED+pnlen+g_saltlen, root_digest, HASH_LEN);
    dlen += 16 + nbfp;
  }
  /* property descriptors */
  for(int i=0;i<g_nprops;i++){
    u64 klen = slen(g_props[i].k), vlen = slen(g_props[i].v);
    u64 nbf  = PROP_FIXED + klen + vlen + 2 - 16;
    u64 nbfp = round_mult(nbf, 8);
    u8 *d = desc + dlen;
    memset(d, 0, 16 + nbfp);
    be64p(d, 0);                          /* tag: property */
    be64p(d+8, nbfp);
    be64p(d+16, klen);
    be64p(d+24, vlen);
    memcpy(d+32, g_props[i].k, klen);     /* + NUL already zeroed */
    memcpy(d+33+klen, g_props[i].v, vlen);
    dlen += 16 + nbfp;
  }
  /* public key blob: num_bits, n0inv, n, rr (avbtool RSAPublicKey.encode) */
  bn n; bn_from_hex(&n, KEY_N);
  if(bn_top(&n) != BN_LIMBS) die("embedded test key is not 2048-bit", 0, 2);
  u8 *keyblob = desc + dlen;
  be32p(keyblob, 2048);
  u32 n0 = n.d[0], x = n0;                /* x -> n0^-1 mod 2^32 (Newton) */
  for(int i=0;i<5;i++) x *= (u32)2 - n0*x;
  be32p(keyblob+4, (u32)(0u - x));
  bn_to_be(&n, keyblob+8, 256);
  {
    /* r = 2^2048 mod n by a squaring ladder (2^(2^11) = 2^2048): a doubling
     * loop would need the carry out of bit 2047 that a 64-limb add drops. */
    bn x,t; bn_zero(&x); x.d[0]=2;
    for(int i=0;i<11;i++){ bn_mulmod(&x,&x,&n,&t); x=t; }
    bn_mulmod(&x,&x,&n,&t);               /* rr = (2^2048)^2 mod n */
    bn_to_be(&t, keyblob+8+256, 256);
  }
  u64 desc_size = dlen;
  u64 aux_size  = round_mult(desc_size + KEY_BLOB_SIZE, 64);
  u64 auth_size = round_mult(HASH_LEN + 256, 64);          /* = 320 */
  memset(keyblob + KEY_BLOB_SIZE, 0, aux_size - desc_size - KEY_BLOB_SIZE);
  /* header */
  memset(vbmeta, 0, VBMETA_HDR);
  memcpy(vbmeta, "AVB0", 4);
  be32p(vbmeta+4, 1);                     /* required libavb version 1.0 */
  be64p(vbmeta+12, auth_size);
  be64p(vbmeta+20, aux_size);
  be32p(vbmeta+28, 1);                    /* SHA256_RSA2048 */
  be64p(vbmeta+32, 0);                    /* hash_offset */
  be64p(vbmeta+40, HASH_LEN);             /* hash_size */
  be64p(vbmeta+48, HASH_LEN);             /* signature_offset */
  be64p(vbmeta+56, 256);                  /* signature_size */
  be64p(vbmeta+64, desc_size);            /* public_key_offset */
  be64p(vbmeta+72, KEY_BLOB_SIZE);        /* public_key_size */
  be64p(vbmeta+80, desc_size + KEY_BLOB_SIZE); /* pkmd offset (avbtool: pubkey end) */
  be64p(vbmeta+88, 0);                    /* pkmd size */
  be64p(vbmeta+96, 0);                    /* descriptors_offset */
  be64p(vbmeta+104, desc_size);
  be64p(vbmeta+112, 0);                   /* rollback index */
  be32p(vbmeta+120, 0);                   /* flags */
  be32p(vbmeta+124, 0);                   /* rollback index location */
  for(u64 i=0;i<47 && g_release[i];i++) vbmeta[128+i]=(u8)g_release[i];
  /* auth: hash = sha256(header || aux); signature = RSA over it */
  u8 *auth = vbmeta + VBMETA_HDR;
  memset(auth, 0, auth_size);
  {
    static const u8 digestinfo[19] = {
      0x30,0x31,0x30,0x0d,0x06,0x09,0x60,0x86,0x48,0x01,0x65,
      0x03,0x04,0x02,0x01,0x05,0x00,0x04,0x20
    };
    sha256_ctx c; sha256_init(&c);
    sha256_update(&c, vbmeta, VBMETA_HDR);
    sha256_update(&c, desc, aux_size);
    u8 digest[HASH_LEN];
    sha256_final(&c, digest);
    memcpy(auth, digest, HASH_LEN);
    u8 em[256];
    em[0]=0; em[1]=1;
    memset(em+2, 0xff, 202);
    em[204]=0;
    memcpy(em+205, digestinfo, 19);
    memcpy(em+224, digest, HASH_LEN);
    bn m,s;
    bn_from_be(&m, em, 256);
    rsa_sign(&m, &s);
    bn_to_be(&s, auth+HASH_LEN, 256);
  }
  return VBMETA_HDR + auth_size + aux_size;
}

/* ================================ modes =============================== */

static u64 file_size(void){
  return (u64)sys_lseek(g_fd, 0, 2 /* SEEK_END */);
}
static int read_footer(u64 *osize, u64 *voff, u64 *vsz){
  u8 f[FOOTER_SIZE];
  u64 fsz = file_size();
  if(fsz < FOOTER_SIZE) return -1;
  if(sys_pread(g_fd, f, FOOTER_SIZE, fsz-FOOTER_SIZE) != FOOTER_SIZE) return -1;
  if(memcmp(f, "AVBf", 4) != 0) return -1;
  *osize = be64g(f+12); *voff = be64g(f+20); *vsz = be64g(f+28);
  return 0;
}
static void zero_fill(u64 from, u64 to){
  static const u8 zeros[BLOCK];
  for(u64 off=from; off<to; ){
    u64 take = to-off; if(take > BLOCK) take = BLOCK;
    if(sys_pwrite(g_fd, zeros, take, off) != (long)take)
      die("cannot zero-fill the image", 0, 1);
    off += take;
  }
}

static void mode_sign(u64 partition_size, u64 max_size){
  u64 osize, voff, vsz;
  if(read_footer(&osize,&voff,&vsz) == 0){        /* idempotent */
    if(sys_ftruncate(g_fd, osize) != 0)
      die("cannot truncate back to the original image size", 0, 1);
  }
  osize = file_size();
  /* pad the image to a block multiple, like avbtool */
  u64 padded = round_mult(osize, BLOCK);
  if(padded != osize){
    zero_fill(osize, padded);
    if(file_size() != padded) die("cannot pad the image", 0, 1);
  }
  u64 level_size[MAX_LEVELS], level_off[MAX_LEVELS]; int num_levels;
  u64 tree_size = tree_geometry(padded, level_size, level_off, &num_levels);
  if(padded == 0) die("image is empty", 0, 1);
  if(padded > LEVEL_BUFSZ*128 && tree_size == 0 && padded > BLOCK)
    die("image too large for the hashtree buffer", 0, 1);
  u64 tree_offset = padded;
  u8 root[HASH_LEN];
  if(generate_tree(padded, tree_offset, root) != 0)
    die("cannot generate the hashtree", "is the image readable?", 1);
  u64 vlen = build_vbmeta(padded, tree_offset, tree_size, root);
  u64 vbmeta_off  = tree_offset + tree_size;
  u64 vbmeta_pad  = round_mult(vlen, BLOCK);
  if(vbmeta_pad > MAX_VBMETA) die("vbmeta too large", 0, 1);
  memset(vbmeta + vlen, 0, vbmeta_pad - vlen);
  if(sys_pwrite(g_fd, vbmeta, vbmeta_pad, vbmeta_off) != (long)vbmeta_pad)
    die("cannot write the vbmeta blob", 0, 1);
  u64 end = vbmeta_off + vbmeta_pad;
  u64 final_size;
  if(partition_size){
    if(partition_size % BLOCK)
      die("--partition-size must be a multiple of 4096", 0, 2);
    if(end + BLOCK > partition_size)
      die("--partition-size is too small for tree+vbmeta+footer", 0, 2);
    final_size = partition_size;
  } else {
    final_size = end + BLOCK;                     /* footer block */
  }
  zero_fill(end, final_size - FOOTER_SIZE);       /* real zeros, not holes */
  u8 f[FOOTER_SIZE];
  memset(f, 0, FOOTER_SIZE);
  memcpy(f, "AVBf", 4);
  be32p(f+4, 1); be32p(f+8, 0);
  be64p(f+12, osize);                             /* pre-padding size */
  be64p(f+20, vbmeta_off);
  be64p(f+28, vlen);
  if(sys_pwrite(g_fd, f, FOOTER_SIZE, final_size - FOOTER_SIZE) != FOOTER_SIZE)
    die("cannot write the footer", 0, 1);
  if(max_size && final_size > max_size){
    err("bedrock-avb: the image with its footer is ");
    outu_(final_size);
    err(" bytes, over --max-size\n");
    sys_exit(1);
  }
  out("AVB hashtree footer: "); outu_(osize); out(" -> "); outu_(final_size);
  out(" bytes (tree "); outu_(tree_size); out(" + vbmeta "); outu_(vlen);
  out(" + footer, AOSP test key)\n");
}

static void mode_erase(void){
  u64 osize, voff, vsz;
  if(read_footer(&osize,&voff,&vsz) != 0)
    die("no AVB footer on this image", 0, 1);
  if(sys_ftruncate(g_fd, osize) != 0)
    die("cannot truncate back to the original image size", 0, 1);
  out("erased footer; image is "); outu_(osize); out(" bytes\n");
}

static void mode_verify(void){
  u64 osize, voff, vsz;
  if(read_footer(&osize,&voff,&vsz) != 0)
    die("no AVB footer on this image", "DSU cannot boot it", 1);
  if(vsz > MAX_VBMETA) die("vbmeta too large", 0, 1);
  if(sys_pread(g_fd, vbmeta, vsz, voff) != (long)vsz)
    die("cannot read the vbmeta blob", 0, 1);
  if(memcmp(vbmeta, "AVB0", 4) != 0)
    die("vbmeta magic is not AVB0", 0, 1);
  u64 auth_size = be64g(vbmeta+12);
  u64 aux_size  = be64g(vbmeta+20);
  if(be32g(vbmeta+28) != 1)
    die("algorithm is not SHA256_RSA2048", 0, 1);
  { /* auth hash: sha256(header || aux) */
    sha256_ctx c; sha256_init(&c);
    sha256_update(&c, vbmeta, VBMETA_HDR);
    sha256_update(&c, vbmeta + VBMETA_HDR + auth_size, aux_size);
    u8 digest[HASH_LEN];
    sha256_final(&c, digest);
    if(memcmp(digest, vbmeta + VBMETA_HDR, HASH_LEN) != 0)
      die("vbmeta hash does not match header+aux", 0, 1);
  }
  { /* signature: s^65537 == EM */
    static const u8 digestinfo[19] = {
      0x30,0x31,0x30,0x0d,0x06,0x09,0x60,0x86,0x48,0x01,0x65,
      0x03,0x04,0x02,0x01,0x05,0x00,0x04,0x20
    };
    u8 em[256];
    em[0]=0; em[1]=1; memset(em+2,0xff,202); em[204]=0;
    memcpy(em+205, digestinfo, 19);
    memcpy(em+224, vbmeta + VBMETA_HDR, HASH_LEN);
    bn s,m;
    bn_from_be(&s, vbmeta + VBMETA_HDR + HASH_LEN, 256);
    bn_from_be(&m, em, 256);
    if(!rsa_verify(&s,&m))
      die("vbmeta signature does not verify with the AOSP test key", 0, 1);
  }
  /* descriptors: hashtree + properties */
  u64 dcur = 0, dend = be64g(vbmeta+104);
  const u8 *aux = vbmeta + VBMETA_HDR + auth_size;
  u64 image_size=0, tree_offset=0, tree_size=0, salt_len=0;
  const u8 *salt = 0, *root_desc = 0;
  int found_ht = 0;
  while(dcur + 16 <= dend){
    u64 tag = be64g(aux+dcur);
    u64 nbf = be64g(aux+dcur+8);
    if(nbf > dend || dcur + 16 + nbf > dend)
      die("descriptor overruns the aux block", 0, 1);
    const u8 *d = aux + dcur + 16;
    if(tag == 1){
      found_ht = 1;
      image_size = be64g(d+4);
      tree_offset = be64g(d+12);
      tree_size = be64g(d+20);
      u64 pnlen = be32g(d+88);
      salt_len = be32g(d+92);
      u64 rdlen = be32g(d+96);
      salt = d + (HT_FIXED-16) + pnlen;          /* d is past tag+nbf (16B) */
      root_desc = d + (HT_FIXED-16) + pnlen + salt_len;
      if(rdlen != HASH_LEN) die("unexpected root digest length", 0, 1);
      out("  hashtree: image "); outu_(image_size); out(", tree at ");
      outu_(tree_offset); out(" ("); outu_(tree_size); out(" bytes)");
      if(salt_len){ out(", salt "); outhex_(salt, salt_len); }
      out("\n");
    } else if(tag == 0){
      u64 klen = be64g(d), vlen = be64g(d+8);
      out("\n  prop: ");
      wr(1, d+16, klen);
      out(" -> ");
      wr(1, d+16+klen+1, vlen);
    }
    dcur += 16 + nbf;
  }
  if(!found_ht) die("no hashtree descriptor in the vbmeta", 0, 1);
  /* recompute the root digest over the image bytes */
  if(salt_len > sizeof(g_salt)) die("salt too long", 0, 1);
  memcpy(g_salt, salt, salt_len); g_saltlen = salt_len;
  u8 root[HASH_LEN];
  g_verify_tree = 1;
  if(generate_tree(image_size, tree_offset, root) != 0)
    die("the stored hashtree does not match the image content", 0, 1);
  if(memcmp(root, root_desc, HASH_LEN) != 0)
    die("root digest does not match the image content", 0, 1);
  out("\nAVB footer valid ("); outu_(file_size());
  out(" bytes; original image "); outu_(osize);
  out(")\n");
}

/* ============================== entry ================================= */

static u64 parse_num(const char *s){
  u64 v=0;
  while(*s >= '0' && *s <= '9'){ v = v*10 + (u64)(*s - '0'); s++; }
  if(*s=='K' || *s=='k'){ v *= 1024; s++; }
  else if(*s=='M' || *s=='m'){ v *= 1024*1024; s++; }
  else if(*s=='G' || *s=='g'){ v *= 1024*1024*1024; s++; }
  if(*s) die("not a number: ", s, 2);
  return v;
}
/* entry stubs: hand argc/argv to a normal C function — reading the stack
 * from inside a compiled function is not reliable (prologue may move rsp) */
#if defined(__x86_64__)
__asm__(
  ".global _start\n"
  "_start:\n"
  "  xorl %ebp, %ebp\n"
  "  movq (%rsp), %rdi\n"          /* argc */
  "  leaq 8(%rsp), %rsi\n"        /* argv */
  "  andq $-16, %rsp\n"           /* call pushes 8: avb_main enters with rsp%16==8 */
  "  call avb_main\n"
  "  movl %eax, %edi\n"
  "  movl $60, %eax\n"             /* SYS_exit */
  "  syscall\n"
);
#else
__asm__(
  ".global _start\n"
  "_start:\n"
  "  ldr x0, [sp]\n"               /* argc */
  "  add x1, sp, #8\n"             /* argv */
  "  adr x30, avb_exit\n"         /* avb_main's ret lands on the exit stub */
  "  b avb_main\n"
  "avb_exit:\n"
  "  mov x8, #93\n"               /* SYS_exit; x0 = avb_main's return code */
  "  svc #0\n"
);
#endif

__attribute__((used))
static long avb_main(u64 argc, char **argv){
  { const char *r = RELEASE_DEFAULT;
    u64 i; for(i=0; r[i] && i<47; i++) g_release[i]=r[i];
    g_release[i]=0; }

  if(argc < 2){
    err("usage: bedrock-avb sign --image IMG [--prop k:v]... [--salt HEX]\n"
        "                 [--partition-size N] [--max-size N] [--release-string STR]\n"
        "       bedrock-avb erase  --image IMG\n"
        "       bedrock-avb verify --image IMG\n");
    return 2;
  }
  const char *img = 0, *mode = argv[1];
  u64 partition_size = 0, max_size = 0;
  for(u64 i=2;i<argc;i++){
    const char *a = argv[i];
    if(a[0]!='-' || a[1]!='-') die("unexpected argument: ", a, 2);
    a += 2;
    if(cmp(a,"image")==0){ if(++i>=argc) die("--image needs a path",0,2); img=argv[i]; }
    else if(cmp(a,"prop")==0){
      if(++i>=argc) die("--prop needs k:v",0,2);
      if(g_nprops >= MAX_PROPS) die("too many --prop",0,2);
      char *c = argv[i];
      while(*c && *c!=':') c++;
      if(!*c) die("--prop needs k:v (missing ':'): ",argv[i],2);
      *c = 0;                             /* split k:v in place */
      g_props[g_nprops].k = argv[i];
      g_props[g_nprops].v = c+1;
      g_nprops++;
    }
    else if(cmp(a,"salt")==0){
      if(++i>=argc) die("--salt needs a hex string",0,2);
      const char *h=argv[i];
      u64 n=slen(h);
      if(!n || n%2 || n/2 > sizeof(g_salt)) die("--salt is not a sane hex string",0,2);
      for(u64 j=0;j<n/2;j++){
        int hi=hexval(h[2*j]), lo=hexval(h[2*j+1]);
        if(hi<0||lo<0) die("--salt is not hex",0,2);
        g_salt[j]=(u8)((hi<<4)|lo);
      }
      g_saltlen = n/2;
    }
    else if(cmp(a,"partition-size")==0){ if(++i>=argc) die("--partition-size needs N",0,2); partition_size=parse_num(argv[i]); }
    else if(cmp(a,"max-size")==0){ if(++i>=argc) die("--max-size needs N",0,2); max_size=parse_num(argv[i]); }
    else if(cmp(a,"release-string")==0){
      if(++i>=argc) die("--release-string needs STR",0,2);
      u64 n=slen(argv[i]); if(n>47) die("--release-string is too long (max 47)",0,2);
      for(u64 j=0;j<n;j++) g_release[j]=argv[i][j];
      g_release[n]=0;
    }
    else die("unknown option: --", a, 2);
  }
  if(!img) die("--image IMG is required",0,2);

  g_fd = (int)sys_open(img);
  if(g_fd < 0) die("cannot open the image (read-write): ", img, 1);

  if(cmp(mode,"sign")==0)         mode_sign(partition_size, max_size);
  else if(cmp(mode,"erase")==0)   mode_erase();
  else if(cmp(mode,"verify")==0) mode_verify();
  else die("unknown mode (sign, erase, verify): ", mode, 2);

  sysc(SYS_close, g_fd, 0,0,0,0,0);
  return 0;
}


/* Hackintosh Reborn boot loader, step 1b: read the XNU kernel and load it into memory. */
#include <stdint.h>
typedef uint16_t c16; typedef uint64_t u64; typedef uint32_t u32;
typedef u64 status; typedef void *handle;
typedef struct { u32 a; uint16_t b, c; uint8_t d[8]; } guid;
typedef struct out { void *reset; status (*print)(struct out *, const c16 *); } out;
typedef struct file {
    u64 rev;
    status (*open)(struct file *, struct file **, const c16 *, u64, u64);
    void *close, *del;
    status (*read)(struct file *, u64 *, void *);
    void *write, *getpos;
    status (*setpos)(struct file *, u64);
} file;
typedef struct { u64 rev; status (*open_volume)(void *, file **); } fs;
typedef struct { u32 rev; handle parent; void *st; handle device; } image;
typedef struct { char hdr[24]; void *f[44]; } services;
typedef struct {
    char hdr[24]; c16 *vendor; u32 rev;
    handle in_h; void *in; handle out_h; out *con; handle err_h; out *err;
    services *rt, *bs;
} systab;

static out *con;
static void print(const char *s) {
    c16 b[2] = {0, 0};
    for (; *s; s++) {
        if (*s == '\n') { b[0] = '\r'; con->print(con, b); }
        b[0] = *s; con->print(con, b);
    }
}
static void hex(u64 v) {
    char s[19] = "0x";
    for (int i = 0; i < 16; i++) s[2 + i] = "0123456789abcdef"[(v >> (60 - 4 * i)) & 15];
    s[18] = 0; print(s);
}
static u32 get32(const uint8_t *p) { return *(const u32 *)p; }
static u64 get64(const uint8_t *p) { return *(const u64 *)p; }

static uint8_t buf[65536];


#define VBASE 0xffffff8000000000ULL
#define MAXSEG 32
static struct seg { u64 addr, vsize, off, fsize; } segs[MAXSEG];
static int nseg;
static uint8_t map[65536];

static void load_kernel(systab *st, file *k, u64 entry) {
    u64 low = ~0ULL, high = 0;
    for (int i = 0; i < nseg; i++) {
        struct seg *g = &segs[i];
        if (!g->vsize) continue;
        if (g->addr < VBASE || g->fsize > g->vsize || g->addr - VBASE > 0x40000000 || g->vsize > 0x10000000) {
            print("Bad segment\n"); return;
        }
        if (g->addr < low) low = g->addr;
        if (g->addr + g->vsize > high) high = g->addr + g->vsize;
    }
    if (entry < low || entry >= high) { print("Entry is outside the kernel\n"); return; }

    u64 pages = (high - low + 4095) / 4096, mem = 0;
    status (*alloc)(int, int, u64, u64 *) = (void *)st->bs->f[2];
    if (alloc(0, 2, pages, &mem)) { print("Not enough memory\n"); return; }
    uint8_t *m = (uint8_t *)mem;
    for (u64 i = 0; i < pages * 4096; i++) m[i] = 0;
    for (int i = 0; i < nseg; i++) {
        struct seg *g = &segs[i];
        u64 n = g->fsize;
        if (!g->vsize || !n) continue;
        if (k->setpos(k, g->off) || k->read(k, &n, m + (g->addr - low)) || n != g->fsize) {
            print("Read error\n"); return;
        }
    }
    print("Loaded at: "); hex(mem); print("  size: "); hex(pages * 4096);
    print("\nFinal address must be: "); hex(low - VBASE); print(" to "); hex(high - VBASE);
    print("\nFirst bytes at entry: "); hex(get64(m + (entry - low))); print("\n");

    /* which parts of the final address range does the firmware keep for itself? */
    u64 size = sizeof map, key, dsize; u32 ver;
    status (*getmap)(u64 *, void *, u64 *, u64 *, u32 *) = (void *)st->bs->f[4];
    if (getmap(&size, map, &key, &dsize, &ver)) { print("Cannot read memory map\n"); return; }
    int busy = 0;
    for (u64 off = 0; off < size; off += dsize) {
        u32 type = get32(map + off);
        u64 a = get64(map + off + 8), b = a + get64(map + off + 24) * 4096;
        if (a < high - VBASE && b > low - VBASE && !((type >= 1 && type <= 4) || type == 7)) {
            print("  reserved: "); hex(a); print(" to "); hex(b); print(" type "); hex(type); print("\n");
            busy++;
        }
    }
    print(busy ? "Note: some of that range is reserved\n" : "Final range is free\n");
    print("STEP 1B OK\n");
}

static void show_kernel(handle img, systab *st) {
    guid li = {0x5B1B31A1, 0x9562, 0x11d2, {0x8E,0x3F,0x00,0xA0,0xC9,0x69,0x72,0x3B}};
    guid sf = {0x964E5B22, 0x6459, 0x11d2, {0x8E,0x39,0x00,0xA0,0xC9,0x69,0x72,0x3B}};
    status (*proto)(handle, guid *, void **) = (void *)st->bs->f[16];
    image *me; fs *vol; file *root, *k;
    if (proto(img, &li, (void **)&me) || proto(me->device, &sf, (void **)&vol) ||
        vol->open_volume(vol, &root)) { print("Cannot open disk\n"); return; }
    if (root->open(root, &k, u"kernel", 1, 0)) { print("File 'kernel' not found\n"); return; }

    u64 n = 32;
    if (k->read(k, &n, buf) || n != 32 || get32(buf) != 0xfeedfacf) { print("Not a 64-bit Mach-O file\n"); return; }
    u32 cpu = get32(buf + 4), type = get32(buf + 12), ncmds = get32(buf + 16), size = get32(buf + 20);
    if (cpu != 0x01000007) { print("Not an x86_64 kernel\n"); return; }
    if (type != 2) { print("Not an executable kernel\n"); return; }
    n = size;
    if (size > sizeof buf || k->read(k, &n, buf) || n != size) { print("Bad load commands\n"); return; }

    print("Kernel found. Segments (name, address, size):\n");
    u64 entry = 0; u32 off = 0;
    for (u32 i = 0; i < ncmds && off + 8 <= size; i++) {
        const uint8_t *c = buf + off;
        u32 cmd = get32(c), len = get32(c + 4);
        if (len < 8 || len > size - off) { print("Bad load command\n"); return; }
        if (cmd == 0x19 && len >= 72) {
            if (nseg == MAXSEG) { print("Too many segments\n"); return; }
            segs[nseg++] = (struct seg){ get64(c + 24), get64(c + 32), get64(c + 40), get64(c + 48) };
            char name[17] = {0};
            for (int j = 0; j < 16; j++) name[j] = c[8 + j];
            print("  "); print(name); print("  "); hex(get64(c + 24)); print("  "); hex(get64(c + 32)); print("\n");
        }
        if (cmd == 5 && len >= 16 + 17 * 8 && get32(c + 8) == 4) entry = get64(c + 16 + 16 * 8);
        off += len;
    }
    if (entry) { print("Entry point: "); hex(entry); print("\nSTEP 1A OK\n"); load_kernel(st, k, entry); }
    else print("Entry point not found\n");
}

status efi_main(handle img, systab *st) {
    con = st->con;
    print("\nHackintosh Reborn boot loader\n");
    show_kernel(img, st);
    void (*reset)(int, status, u64, void *) = (void *)st->rt->f[10];
    void (*stall)(u64) = (void *)st->bs->f[28];
    stall(10000000);
    reset(2, 0, 0, 0); /* shut down */
    return 0;
}

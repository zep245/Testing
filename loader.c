/* Hackintosh Reborn boot loader, step 1d: start XNU and give it what it needs. */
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


/* ---- step 1c: give XNU its boot information and jump to it ---- */
__asm__(
".text\n.globl tramp_start\n.globl tramp_end\n"
"tramp_start:\n.code64\n"                 /* Windows ABI: rcx=src rdx=dwords r8=bootargs r9=entry */
"  cli\n  cld\n"
"  movq %rcx,%rsi\n  movl %edx,%ecx\n  movl %r8d,%ebx\n  movl %r9d,%ebp\n"
"  leaq tr_gdt(%rip),%rax\n  movq %rax,tr_gdtr+2(%rip)\n  lgdt tr_gdtr(%rip)\n"
"  leaq tr_stack(%rip),%rsp\n"
"  pushq $0x08\n  leaq tr32(%rip),%rax\n  pushq %rax\n  lretq\n"
".code32\ntr32:\n"
"  movw $0x10,%ax\n  movw %ax,%ds\n  movw %ax,%es\n  movw %ax,%ss\n  movw %ax,%fs\n  movw %ax,%gs\n"
"  pushl %ecx\n"
"  movl %cr4,%eax\n  andl $~0x20000,%eax\n  movl %eax,%cr4\n"      /* PCIDE off */
"  movl %cr0,%eax\n  andl $0x7fffffff,%eax\n  movl %eax,%cr0\n"    /* paging off */
"  movl $0xc0000080,%ecx\n  movl %ecx,%edi\n  rdmsr\n  andl $~0x100,%eax\n  wrmsr\n"
"  xorl %eax,%eax\n  movl %eax,%cr4\n"
"  popl %ecx\n  movl $0x100000,%edi\n  rep movsl\n"
"  movw $0x3f8,%dx\n  movb $'J',%al\n  outb %al,%dx\n  movb $10,%al\n  outb %al,%dx\n"
"  movl %ebx,%eax\n  jmpl *%ebp\n"
".balign 8\ntr_gdt: .quad 0, 0x00cf9a000000ffff, 0x00cf92000000ffff\n"
"tr_gdtr: .word 23\n  .quad 0\n"
".balign 16\n  .space 64\ntr_stack:\n"
".code64\ntramp_end:\n");

extern char tramp_start[], tramp_end[];

#define KBASE 0x100000ULL
static uint8_t tree[1024]; static u32 tlen;
static void put32(uint8_t *p, u32 v) { *(u32 *)p = v; }
static void put64(uint8_t *p, u64 v) { *(u64 *)p = v; }
static void node(u32 props, u32 kids) { put32(tree + tlen, props); put32(tree + tlen + 4, kids); tlen += 8; }
static void prop(const char *name, const void *data, u32 len) {
    for (int i = 0; name[i]; i++) tree[tlen + i] = name[i];
    put32(tree + tlen + 32, len); tlen += 36;
    for (u32 i = 0; i < len; i++) tree[tlen + i] = ((const uint8_t *)data)[i];
    tlen += (len + 3) & ~3u;
}
/* smallest device tree: / -> chosen (random-seed), efi -> platform (FSBFrequency) */
static void build_tree(u64 rd, u64 rdsize) {
    uint8_t seed[64]; u64 fsb = 100000000, t = __builtin_ia32_rdtsc();
    for (int i = 0; i < 64; i++) { t = t * 6364136223846793005ULL + __builtin_ia32_rdtsc(); seed[i] = t >> 33; }
    node(1, 2); prop("name", "device-tree", 12);
    node(2, rdsize ? 1 : 0); prop("name", "chosen", 7); prop("random-seed", seed, 64);
    if (rdsize) {                                   /* tell XNU where the RAM disk is */
        u64 where[2] = { rd, rdsize };
        node(2, 0); prop("name", "memory-map", 11); prop("RAMDisk", where, 16);
    }
    node(1, 1); prop("name", "efi", 4);
    node(2, 0); prop("name", "platform", 9); prop("FSBFrequency", &fsb, 8);
}

static uint8_t efimap[65536];
#define RD_MAX (16u << 20)
static uint8_t *rd_data; static u64 rd_size;        /* RAM disk, if a 'ramdisk' file exists */
static void read_ramdisk(systab *st, file *root) {
    file *f; u64 mem = 0, n = RD_MAX;
    status (*alloc)(int, int, u64, u64 *) = (void *)st->bs->f[2];
    if (root->open(root, &f, u"ramdisk", 1, 0)) return;
    if (alloc(0, 2, RD_MAX / 4096, &mem)) { print("No memory for RAM disk\n"); return; }
    rd_data = (uint8_t *)mem;
    for (u64 i = 0; i < RD_MAX; i++) rd_data[i] = 0;
    if (f->read(f, &n, rd_data) || !n || n == RD_MAX) { print("Bad RAM disk\n"); return; }
    rd_size = (n + 4095) & ~4095ULL;
    print("RAM disk loaded, size "); hex(rd_size); print("\n");
}

/* XNU finds the ACPI tables (CPU list and more) through the EFI system table.
 * Give it a copy without runtime services, with a matching checksum. */
static u32 crc32(const uint8_t *p, u32 n) {
    u32 c = ~0u;
    while (n--) { c ^= *p++; for (int i = 0; i < 8; i++) c = (c >> 1) ^ (0xedb88320u & -(c & 1)); }
    return ~c;
}
static void copy_systab(uint8_t *to, systab *st) {
    u32 n = get32((uint8_t *)st + 12);               /* header size */
    if (n > 4096) n = 4096;
    for (u32 i = 0; i < n; i++) to[i] = ((uint8_t *)st)[i];
    put64(to + 88, 0);                               /* RuntimeServices */
    put32(to + 16, 0); put32(to + 16, crc32(to, n));
}
static void start_kernel(handle img, systab *st, u64 mem, u64 low, u64 high, u64 entry) {
    u64 end = high - VBASE;                         /* physical end of the kernel */
    u64 args = (end + 4095) & ~4095ULL, dt = args + 4096, mm = dt + 4096;
    u64 est = mm + sizeof efimap;
    u64 rd = est + 4096;
    u64 top = rd + rd_size;
    if (low - VBASE != KBASE) { print("Unexpected kernel base\n"); return; }
    build_tree(rd, rd_size);

    /* one temporary block: kernel image, then boot_args, device tree, memory map */
    status (*alloc)(int, int, u64, u64 *) = (void *)st->bs->f[2];
    u64 tmp = 0xffffffff, tr = 0xffffffff, total = top - KBASE;
    if (alloc(1, 2, total / 4096 + 1, &tmp) || alloc(1, 1, 1, &tr)) { print("No memory for jump\n"); return; }
    if (tmp < top || tr < top) { print("Temporary memory overlaps kernel\n"); return; }
    uint8_t *t = (uint8_t *)tmp;
    for (u64 i = 0; i < total; i++) t[i] = 0;
    for (u64 i = 0; i < high - low; i++) t[i] = ((uint8_t *)mem)[i];
    for (u32 i = 0; i < tlen; i++) t[dt - KBASE + i] = tree[i];
    copy_systab(t + (est - KBASE), st);
    for (u64 i = 0; i < rd_size; i++) t[rd - KBASE + i] = rd_data[i];
    for (long i = 0; i < tramp_end - tramp_start; i++) ((uint8_t *)tr)[i] = tramp_start[i];

    uint8_t *a = t + (args - KBASE);                /* offsets follow pexpert/i386/boot.h */
    *(uint16_t *)(a + 2) = 2;                       /* Version */
    a[4] = 64;                                      /* efiMode */
    const char *cmd = "-v serial=3 debug=0x14e keepsyms=1 kt_fixed_zones=200";
    int len = 0;
    for (; cmd[len]; len++) a[8 + len] = cmd[len];
    if (rd_size) { const char *r = " rd=md0"; for (int i = 0; r[i]; i++) a[8 + len++] = r[i]; }

    print("Jumping to XNU...\n");
    u64 size, key, dsize; u32 ver;
    status (*getmap)(u64 *, void *, u64 *, u64 *, u32 *) = (void *)st->bs->f[4];
    status (*leave)(handle, u64) = (void *)st->bs->f[26];
    int tries = 0;
    for (;;) {
        size = sizeof efimap;
        if (getmap(&size, efimap, &key, &dsize, &ver)) return;
        if (!leave(img, key)) break;
        if (++tries == 3) return;
    }

    /* from here on the firmware is gone: no more print() */
    u64 total_ram = 0;
    for (u64 off = 0; off < size; off += dsize) {
        uint8_t *d = efimap + off;
        u32 type = get32(d);
        u64 from = get64(d + 8), pages = get64(d + 24), to = from + pages * 4096;
        if ((type >= 1 && type <= 7) || type == 9 || type == 10) total_ram += pages * 4096;
        if (from < top && to > KBASE) put32(d, 2);  /* used by the kernel */
        else if (type == 5 || type == 6) put32(d, 0); /* no runtime services yet */
        put64(d + 32, get64(d + 32) & ~(1ULL << 63)); /* so XNU does not map runtime areas */
    }
    for (u64 i = 0; i < size; i++) t[mm - KBASE + i] = efimap[i];
    put32(a + 1032, mm); put32(a + 1036, size); put32(a + 1040, dsize); put32(a + 1044, ver);
    put32(a + 1072, dt); put32(a + 1076, tlen);     /* device tree */
    put32(a + 1080, KBASE); put32(a + 1084, top - KBASE); /* kaddr, ksize */
    put32(a + 1104, est);                           /* efiSystemTable */
    put64(a + 1144, total_ram);                     /* PhysicalMemorySize */
    put64(a + 1152, 100000000);                     /* FSBFrequency */

    ((void (*)(u64, u64, u64, u64))tr)(tmp, total / 4, args, entry - VBASE);
}

static void load_kernel(handle img, systab *st, file *k, u64 entry) {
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
    start_kernel(img, st, mem, low, high, entry);
    print("Jump failed\n");
}

static void show_kernel(handle img, systab *st) {
    guid li = {0x5B1B31A1, 0x9562, 0x11d2, {0x8E,0x3F,0x00,0xA0,0xC9,0x69,0x72,0x3B}};
    guid sf = {0x964E5B22, 0x6459, 0x11d2, {0x8E,0x39,0x00,0xA0,0xC9,0x69,0x72,0x3B}};
    status (*proto)(handle, guid *, void **) = (void *)st->bs->f[16];
    image *me; fs *vol; file *root, *k;
    if (proto(img, &li, (void **)&me) || proto(me->device, &sf, (void **)&vol) ||
        vol->open_volume(vol, &root)) { print("Cannot open disk\n"); return; }
    read_ramdisk(st, root);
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
    if (entry) { print("Entry point: "); hex(entry); print("\nSTEP 1A OK\n"); load_kernel(img, st, k, entry); }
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

#!/bin/bash
# usage: boot/test.sh path/to/kernel   (run on Linux)
set -e
[ -f "$1" ] || { echo "kernel file not found"; exit 1; }
mkdir -p out
clang -target x86_64-unknown-windows -ffreestanding -fshort-wchar -mno-red-zone -mno-stack-arg-probe -O2 -Wall -c boot/loader.c -o out/loader.obj
lld-link /subsystem:efi_application /entry:efi_main /nodefaultlib /out:out/BOOTX64.EFI out/loader.obj
rm -f out/disk.img
truncate -s 256M out/disk.img
mformat -i out/disk.img -F ::
mmd -i out/disk.img ::/EFI ::/EFI/BOOT
mcopy -i out/disk.img out/BOOTX64.EFI ::/EFI/BOOT/
mcopy -i out/disk.img "$1" ::/kernel

# our first program: a tiny shell. XNU runs the RAM disk itself as /sbin/launchd (mockfs)
cat > out/shell.c <<'C'
/* Hackintosh Reborn shell: one static program, no libSystem, no dyld */
typedef unsigned long size_t;
static long sys(long n, long a, long b, long c) {
    long r; unsigned char failed;
    register long r10 __asm__("r10") = 0;
    __asm__ volatile("syscall; setc %1" : "=a"(r), "=qm"(failed), "+d"(c)
                     : "a"(0x2000000 | n), "D"(a), "S"(b), "r"(r10) : "rcx", "r11", "r8", "r9", "memory");
    return failed ? -r : r;
}
static void say_to(long con, const char *s) { size_t n = 0; while (s[n]) n++; sys(4, con, (long)s, n); }
static int is(const char *a, const char *b) { while (*a && *a == *b) a++, b++; return *a == *b; }

__attribute__((section(".text.start"), force_align_arg_pointer, noreturn)) void _start(void) {
    char line[128];
#define say(s) say_to(con, s)
    long con = sys(5, (long)"/dev/console", 2, 0);              /* open, read+write */
    say("\n*** Hello from Hackintosh Reborn userland! ***\nType 'help' for commands.\n\n");
    for (;;) {
        say("reborn> ");
        long n = sys(3, con, (long)line, sizeof line - 1);  /* read one line */
        if (n <= 0) continue;
        while (n && (line[n - 1] == '\n' || line[n - 1] == '\r')) n--;
        line[n] = 0;
        if (!n) continue;
        if (is(line, "help"))        say("commands: help, about, echo <text>, reboot\n");
        else if (is(line, "about"))  say("Hackintosh Reborn: our own boot loader, XNU kernel and shell\n");
        else if (line[0] == 'e' && line[1] == 'c' && line[2] == 'h' && line[3] == 'o' && line[4] == ' ') {
            say(line + 5); say("\n");
        } else if (is(line, "reboot")) { say("rebooting...\n"); sys(55, 0, 0, 0); say("reboot failed\n"); }
        else { say("unknown command: "); say(line); say("\n"); }
    }
}
C
cat > out/shell.ld <<'LD'
SECTIONS { . = 0x100000000 + 0x200; .text : { *(.text.start) *(.text*) *(.rodata*) } /DISCARD/ : { *(.note*) *(.comment) *(.eh_frame) } }
LD
clang -target x86_64-linux-gnu -ffreestanding -fno-pic -mcmodel=large -fno-stack-protector -fno-asynchronous-unwind-tables -mno-red-zone -O1 -Wall -c out/shell.c -o out/shell.o
ld -m elf_x86_64 -T out/shell.ld -e _start out/shell.o -o out/shell.elf
objcopy -O binary out/shell.elf out/shell.bin
python3 - <<'PY'
import struct
code = open("out/shell.bin", "rb").read()
base = 0x100000000
start = 0x200                                # code starts here (same as in shell.ld)
size = (start + len(code) + 4095) // 4096 * 4096
def segment(name, addr, vsize, off, fsize, prot):
    return struct.pack("<II16sQQQQIIII", 0x19, 72, name, addr, vsize, off, fsize, prot, prot, 0, 0)
regs = [0] * 21
regs[16] = base + start                      # first instruction
cmds = (segment(b"__PAGEZERO", 0, base, 0, 0, 0) + segment(b"__TEXT", base, size, 0, size, 5)
        + struct.pack("<IIII21Q", 5, 184, 4, 42, *regs))
header = struct.pack("<8I", 0xfeedfacf, 0x01000007, 3, 2, 3, len(cmds), 1, 0) + cmds
image = header.ljust(start, b"\0") + code
open("out/ramdisk", "wb").write(image.ljust(size, b"\0"))
PY
mcopy -i out/disk.img out/ramdisk ::/ramdisk
cp /usr/share/OVMF/OVMF_VARS_4M.fd out/vars.fd
cat > out/where.py <<'PY'
# After 45 s, ask the virtual CPU where it is and turn addresses into kernel function names.
import socket, time, re, struct, bisect, sys
VBASE = 0xffffff8000000000
# the serial line: record everything, and type commands when the shell asks
ser = socket.socket(socket.AF_UNIX)
for _ in range(50):
    try: ser.connect("out/ser.sock"); break
    except OSError: time.sleep(0.2)
ser.settimeout(1)
commands = ["help", "about", "echo it works", "reboot"]
seen = b""; asked = 0; end = time.time() + 120
with open("out/serial.log", "wb") as log:
    while time.time() < end:
        try: chunk = ser.recv(4096)
        except socket.timeout: continue
        if not chunk: break
        log.write(chunk); log.flush(); seen += chunk
        if seen.count(b"reborn> ") > asked and commands:
            asked += 1; time.sleep(1)
            for ch in commands.pop(0) + "\n":
                ser.sendall(ch.encode()); time.sleep(0.05)
        if b"rebooting..." in seen: end = min(end, time.time() + 8)
s = socket.socket(socket.AF_UNIX); s.connect("out/mon.sock"); s.settimeout(3)
def ask(cmd):
    s.sendall((cmd + "\n").encode()); time.sleep(1); got = b""
    try:
        while not got.rstrip().endswith(b"(qemu)"): got += s.recv(65536)
    except OSError: pass
    text = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", got.decode(errors="replace")).replace("\r", "")
    return "\n".join(l for l in text.split("\n")[1:] if l.strip() != "(qemu)")
def symbols(path):
    d = open(path, "rb").read(); off = 32; out = []
    for _ in range(struct.unpack_from("<I", d, 16)[0]):
        cmd, size = struct.unpack_from("<II", d, off)
        if cmd == 2:
            so, n, st, _ = struct.unpack_from("<IIII", d, off + 8)
            for i in range(n):
                x, typ, _, _, val = struct.unpack_from("<IBBHQ", d, so + 16 * i)
                if typ & 0xe0 == 0 and typ & 0x0e == 0x0e and val >= VBASE:
                    out.append((val, d[st + x:d.index(b"\0", st + x)].decode(errors="replace")))
        off += size
    return sorted(out)
syms = symbols(sys.argv[1]); keys = [v for v, _ in syms]
def name(a):
    if a < 0x2000000: a += VBASE      # still running at the physical address
    i = bisect.bisect_right(keys, a) - 1
    return f"{syms[i][1]}+{a - keys[i]:#x}" if i >= 0 and a - keys[i] < 0x10000 else None
regs = ask("info registers"); code = ask("x/6i $pc"); stack = ask("x/48gx $sp")
print("\n--- Where the CPU is ---"); print("Kernel symbols:", len(syms))
print("\n".join(l for l in regs.split("\n") if re.match(r"(RIP|EIP|RSP|ESP|CR[0234]|EFER)", l) or "EFER=" in l))
m = re.search(r"[RE]IP=([0-9a-f]+)", regs)
if m: print("Function:", name(int(m.group(1), 16)))
print(code); print("Names found on the stack:")
for w in re.findall(r"0x([0-9a-f]{16})", stack):
    v = int(w, 16)
    if v >= VBASE and name(v): print("  ", w, name(v))
# 1) the first CPU errors (exceptions) that happened inside the kernel
print("\n--- First errors inside the kernel ---")
seen = 0
log = open("out/qemu.log", errors="replace").read().split("\n")
for i, line in enumerate(log):
    m = re.search(r"v=([0-9a-f]{2}) e=([0-9a-f]+) i=(\d) cpl=\d IP=[0-9a-f]+:([0-9a-f]+)", line)
    if not m or int(m.group(1), 16) > 31 or m.group(3) != "0": continue
    ip = int(m.group(4), 16)
    if not (ip >= VBASE or 0x100000 <= ip < 0x2000000): continue
    cr2 = re.search(r"CR2=([0-9a-f]+)", " ".join(log[i:i + 25]))
    print("error", int(m.group(1), 16), "code", m.group(2), "at", hex(ip), name(ip), "address touched:", cr2.group(1) if cr2 else "?")
    print("\n".join(l for l in log[i + 1:i + 12] if re.match(r"(RAX|RSI|R8 |R12)", l)))
    seen += 1
    if seen == 4: break
if not seen: print("none")
# 2) text messages that the stopped kernel still holds on its stack
print("\n--- Messages found on the stack ---")
data = open(sys.argv[1], "rb").read(); segs = []; off = 32
for _ in range(struct.unpack_from("<I", data, 16)[0]):
    cmd, size = struct.unpack_from("<II", data, off)
    if cmd == 0x19:
        va, vs, fo, fs = struct.unpack_from("<QQQQ", data, off + 24)
        segs.append((va, fs, fo))
    off += size
shown = set()
for w in re.findall(r"0x([0-9a-f]{16})", ask("x/600gx $sp")):
    v = int(w, 16)
    for va, fs, fo in segs:
        if va <= v < va + fs and v not in shown:
            shown.add(v)
            x = re.match(rb"[\x20-\x7e\n\t]{6,200}\x00", data[fo + v - va:fo + v - va + 201])
            if x: print("  ", repr(x.group(0)[:-1].decode()))
s.sendall(b"quit\n")
PY
rm -f out/mon.sock out/ser.sock out/serial.log
qemu-system-x86_64 -machine q35 -m 2G -cpu Penryn,vendor=GenuineIntel -display none \
  -no-reboot -no-shutdown -d int,cpu_reset -D out/qemu.log -serial unix:out/ser.sock,server=on,wait=on -monitor unix:out/mon.sock,server,nowait -net none \
  -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,file=out/vars.fd \
  -drive format=raw,file=out/disk.img &
qpid=$!
python3 out/where.py "$1" > out/where.log 2>&1 || true
kill $qpid 2>/dev/null || true
cat out/where.log >> out/serial.log
cat out/serial.log
grep -aq "reborn> " out/serial.log

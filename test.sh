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

# our first program. XNU runs the RAM disk itself as /sbin/launchd (mockfs)
cat > out/init.s <<'ASM'
.text
    movl $0x2000005, %eax        # open("/dev/console", read+write)
    leaq path(%rip), %rdi
    movl $2, %esi
    xorl %edx, %edx
    syscall
    movq %rax, %rdi
    movl $0x2000004, %eax        # write(console, message, length)
    leaq msg(%rip), %rsi
    movl $(end - msg), %edx
    syscall
wait:
    movl $0x200005d, %eax        # select() with nothing to wait for: sleep forever
    xorl %edi, %edi
    xorl %esi, %esi
    xorl %edx, %edx
    xorl %r10d, %r10d
    xorl %r8d, %r8d
    syscall
    jmp wait
path: .asciz "/dev/console"
msg:  .ascii "\n*** Hello from Hackintosh Reborn userland! ***\n\n"
end:
ASM
clang -target x86_64-linux-gnu -c out/init.s -o out/init.o
objcopy -O binary -j .text out/init.o out/init.bin
python3 - <<'PY'
import struct
code = open("out/init.bin", "rb").read()
base = 0x100000000
def segment(name, addr, vsize, off, fsize, prot):
    return struct.pack("<II16sQQQQIIII", 0x19, 72, name, addr, vsize, off, fsize, prot, prot, 0, 0)
regs = [0] * 21
cmds_len = 72 * 2 + 184
start = 32 + cmds_len
regs[16] = base + start
cmds = (segment(b"__PAGEZERO", 0, base, 0, 0, 0) + segment(b"__TEXT", base, 4096, 0, 4096, 5)
        + struct.pack("<IIII21Q", 5, 184, 4, 42, *regs))
image = struct.pack("<8I", 0xfeedfacf, 0x01000007, 3, 2, 3, len(cmds), 1, 0) + cmds + code
open("out/ramdisk", "wb").write(image.ljust(4096, b"\0"))
PY
mcopy -i out/disk.img out/ramdisk ::/ramdisk
cp /usr/share/OVMF/OVMF_VARS_4M.fd out/vars.fd
cat > out/where.py <<'PY'
# After 45 s, ask the virtual CPU where it is and turn addresses into kernel function names.
import socket, time, re, struct, bisect, sys
VBASE = 0xffffff8000000000
time.sleep(45)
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
rm -f out/mon.sock
qemu-system-x86_64 -machine q35 -m 2G -cpu Penryn,vendor=GenuineIntel -display none \
  -no-reboot -no-shutdown -d int,cpu_reset -D out/qemu.log -serial file:out/serial.log -monitor unix:out/mon.sock,server,nowait -net none \
  -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,file=out/vars.fd \
  -drive format=raw,file=out/disk.img &
qpid=$!
python3 out/where.py "$1" > out/where.log 2>&1 || true
kill $qpid 2>/dev/null || true
cat out/where.log >> out/serial.log
cat out/serial.log
grep -aq "Jumping to XNU" out/serial.log

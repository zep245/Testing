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
s.sendall(b"quit\n")
PY
rm -f out/mon.sock
qemu-system-x86_64 -machine q35 -m 2G -cpu Haswell-noTSX,vendor=GenuineIntel -display none \
  -no-reboot -no-shutdown -serial file:out/serial.log -monitor unix:out/mon.sock,server,nowait -net none \
  -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,file=out/vars.fd \
  -drive format=raw,file=out/disk.img &
qpid=$!
python3 out/where.py "$1" > out/where.log 2>&1 || true
kill $qpid 2>/dev/null || true
cat out/where.log >> out/serial.log
cat out/serial.log
grep -aq "Jumping to XNU" out/serial.log

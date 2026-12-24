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
timeout 90 qemu-system-x86_64 -machine q35 -m 2G -cpu Haswell-noTSX,vendor=GenuineIntel -no-reboot -d cpu_reset -D out/qemu.log -display none -serial stdio -monitor none -net none \
  -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,file=out/vars.fd \
  -drive format=raw,file=out/disk.img | tee out/serial.log || true
{ echo; echo '--- CPU state at last reset ---'; grep -aE '^(RIP=|EIP=|CR0=)|Triple' out/qemu.log | tail -n 6; } | tee -a out/serial.log
grep -aq "Jumping to XNU" out/serial.log

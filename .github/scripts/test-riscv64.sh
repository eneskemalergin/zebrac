#!/usr/bin/env bash
# Runs the unit tests on a riscv64 Linux kernel in QEMU. User-mode emulation is not
# enough: it refuses MADV_DONTFORK, which keeps saved samples out of measured programs.
set -euo pipefail

release=https://dl-cdn.alpinelinux.org/alpine/v3.25/releases/riscv64
root_file=alpine-minirootfs-3.25.1-riscv64.tar.gz
root_sha256=a063c755016f21902d3fee36674737e9dffd2008b610eeefe59221512c93cd72
image_file=alpine-standard-3.25.1-riscv64.iso
image_sha256=e4cafbbe47e37585e21937be67d65c4b03e57db650cdd8a5589579a3d0704182

work=$(mktemp -d)
mkdir "$work/root"
for file in "$root_file" "$image_file"; do
    curl --fail --silent --show-error --location --retry 3 --output "$work/$file" "$release/$file"
done
printf '%s  %s\n' "$root_sha256" "$work/$root_file" "$image_sha256" "$work/$image_file" | sha256sum --check
tar -xzf "$work/$root_file" -C "$work/root"
bsdtar -xf "$work/$image_file" -C "$work" boot/vmlinuz-lts
gunzip <"$work/boot/vmlinuz-lts" >"$work/kernel"

mkdir "$work/root/tests"
sed -n '/test_roots = /,/};/s/.*"\(src\/.*\.zig\)".*/\1/p' build.zig | while read -r source; do
    for mode in Debug ReleaseFast; do
        zig test "$source" -O"$mode" -target riscv64-linux --test-no-exec \
            -femit-bin="$work/root/tests/$(basename "$source" .zig)-$mode"
    done
done

zig build -Dtarget=riscv64-linux --prefix "$work/root/usr"

cat >"$work/root/init" <<'EOF'
#!/bin/sh
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs dev /dev
mount -t tmpfs tmp /tmp
cd /tmp
uname -srm
failed=0
for test in /tests/*; do
    echo "== ${test##*/}"
    "$test" </dev/null 2>&1 || failed=1
done
echo "== zebrac itself"
zebrac -d 500 /bin/true "sleep 0.01" 2>&1 || failed=1
[ "$failed" = 0 ] && echo "riscv64 tests: all passed"
poweroff -f
EOF
chmod +x "$work/root/init"
(cd "$work/root" && find . | cpio --quiet -o -H newc | gzip -1) >"$work/initrd"

timeout 600 qemu-system-riscv64 -machine virt -cpu rv64 -smp 2 -m 2G -nographic -no-reboot \
    -kernel "$work/kernel" -initrd "$work/initrd" -append "console=ttyS0 quiet panic=-1" | tee "$work/log"
grep -q "riscv64 tests: all passed" "$work/log"

#!/usr/bin/env bash
set -euo pipefail

here=$(dirname "$(realpath "$0")")
linux=$(realpath "$here/../..")
vm=$linux/asahi-vm
tmp=$(mktemp -d "$here/../.hijack.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
mkdir "$tmp/input"
version=$(sed -n 's/^BEDROCK_VERSION=//p' "$here/../Makefile")
cp "$here/../asahi-bedrock-$version-aarch64.sh" "$tmp/input/installer"
cp "${MKFS_FAT:-/usr/bin/mkfs.fat}" "$tmp/input/mkfs.fat"
cat >"$tmp/input/command.sh" <<'GUEST'
printf 'apple,t8112\0' >/tmp/compatible
mount --bind /tmp/compatible /sys/firmware/devicetree/base/compatible
mkdir -p /boot/efi
truncate -s 32M /tmp/esp
./mkfs.fat /tmp/esp
mount -o loop /tmp/esp /boot/efi
dd if=/dev/zero of=/swapfile bs=1M count=64
chmod 600 /swapfile
mkswap /swapfile
swapon /swapfile
echo '/swapfile none swap defaults 0 0' >>/etc/fstab
cat >/guest.new <<'CHECK'
set -eo pipefail
cat /proc/swaps
grep -q " /etc fuse.etcfs " /proc/mounts
grep -q " /bedrock/cross fuse.crossfs " /proc/mounts
grep -q "^/bedrock/swapfile " /etc/fstab
grep -q "^/bedrock/swapfile " /proc/swaps
getent passwd systemd-network
systemctl is-system-running --wait
test -f /usr/share/dbus-1/system-services/org.freedesktop.systemd1.service
services=$(ls -1 /bedrock/cross/dbus-system)
if grep -Fxq org.freedesktop.systemd1.service <<<"$services"; then exit 1; fi
journalctl -b -u dbus.service --no-pager >/tmp/dbus.log
if grep -q "Ignoring duplicate name" /tmp/dbus.log; then cat /tmp/dbus.log; exit 1; fi
systemctl is-active systemd-networkd.service
/bedrock/bin/brl list
/bedrock/bin/bpt --version
systemctl show bedrock.mount -p LazyUnmount | grep -Fx LazyUnmount=yes
systemctl is-active bedrock-stop-fuse-filesystems.service
test "$(cat /proc/1/comm)" = systemd
test ! -e /bedrock/complete-hijack-install
systemctl is-active bedrock-swapfile.swap
check_firmware() {
	test "$(cat /sys/module/firmware_class/parameters/path)" = /lib/firmware/vendor
	test "$(findmnt -rn -M /lib/firmware/vendor -o SOURCE)" = vendorfw
	test "$(cat /lib/firmware/vendor/apple/test.bin)" = "$(cat /proc/sys/kernel/random/boot_id)"
}
check_firmware
/bedrock/bin/brl apply
check_firmware
# an empty mount directory must not override cross firmware
umount /lib/firmware/vendor
/bedrock/bin/brl apply
test "$(cat /sys/module/firmware_class/parameters/path)" = /bedrock/cross/firmware
if [[ -f /secondary ]]; then
	test "$(readlink /bedrock/run/init-alias)" = /bedrock/strata/secondary
	/bedrock/bin/strat primary /bin/true
	systemctl is-active getty@tty1.service
	pid=$(systemctl show -p MainPID --value getty@tty1.service)
	test "$(cat "/proc/$pid/comm")" = agetty
	echo SECONDARY_OK
else
	test ! -e /run/systemd/system/getty.target.wants/getty@tty1.service
	/bedrock/bin/brl import secondary /var/second
	test "$(grep -c " /bedrock/strata/secondary/sys " /proc/1/mountinfo)" = 1
	/bedrock/bin/strat secondary /bin/true
	sed -i 's|^default =.*|default = secondary:/sbin/init|' /bedrock/etc/bedrock.conf
	echo BOOT_OK
fi
CHECK
mv /guest.new /guest
# start the second systemd root without a display manager or enabled getty
mkdir /var/second
rsync -a --exclude=/usr/lib/modules /bin /sbin /lib /usr /etc /guest /var/second/
touch /var/second/secondary
printf 'Not reversible!\n' | sh installer --hijack --no-snapshot primary
sed -i 's/^timeout = .*/timeout = 1/' /bedrock/etc/bedrock.conf
umount /boot/efi
umount /sys/firmware/devicetree/base/compatible
GUEST
tar -C "$tmp/input" -cf "$tmp/data" .
cp --sparse=always "$vm/base.raw" "$tmp/root"
chmod u+w "$tmp/root"
cd "$vm"
boot_guest() {
	timeout 160 bash "$1" "$tmp/log" offline \
		-drive file="$tmp/root",format=raw,if=none,id=root -device virtio-blk-device,drive=root \
		-drive file="$tmp/data",format=raw,if=none,readonly=on,id=data -device virtio-blk-device,drive=data |
		tee "$tmp/result" || { cat "$tmp/log"; return 1; }
	grep -q "^$2" "$tmp/result" || { cat "$tmp/log"; return 1; }
	if grep -Ei "failed (unmounting|deactivating swap)" "$tmp/log"; then return 1; fi
}
boot_guest ./boot VM_EXIT=0
sed '/^cp \/guest/,$d' ram/init >"$tmp/init"
cat >>"$tmp/init" <<'INIT'
# the asahi late hook mounts firmware on the original root before switch_root
/busybox mkdir -p /newroot/lib/firmware/vendor
mount -t tmpfs -o mode=0755 vendorfw /newroot/lib/firmware/vendor
/busybox mkdir /newroot/lib/firmware/vendor/apple
echo "$(</proc/sys/kernel/random/boot_id)" >/newroot/lib/firmware/vendor/apple/test.bin
# reproduce initramfs handoff without an initial console on the first boot
if [[ -e /newroot/bedrock/complete-hijack-install ]]; then
	exec switch_root /newroot /sbin/init 0<&- 1>&- 2>&-
fi
exec switch_root /newroot /sbin/init
INIT
chmod 755 "$tmp/init"
cp initrd "$tmp/initrd"
cp "$here/../build/aarch64/bedrock/libexec/busybox" "$tmp/"
(cd "$tmp"; printf "%s\n" init busybox | cpio -o -H newc --owner=0:0 >>initrd)
ln -s "$vm/qemu" "$vm/Image" "$tmp/"
cd "$tmp"
boot_guest "$vm/boot" BOOT_OK
boot_guest "$vm/boot" SECONDARY_OK

# attach the converted disk to a separate rescue system
mkdir rescue
cp "$here/../uninstall.py" rescue/
cat >rescue/command.sh <<'RESCUE'
set -eu
mkdir -p /mnt
mount /dev/vdc /mnt
if python3 -I uninstall.py /; then exit 1; fi
mount -t tmpfs tmpfs /mnt/home
if python3 -I uninstall.py /mnt; then exit 1; fi
umount /mnt/home
python3 -I uninstall.py /mnt
test -x /mnt/bedrock/bin/brl
inode=$(stat -c %i /mnt/bedrock/swapfile)
echo preserved >/mnt/home/check
mkdir /mnt/bedrock/strata/other
echo keep >/mnt/bedrock/strata/other/check
mv /mnt/bedrock/strata/primary/usr/bin/init /mnt/bedrock/strata/primary/usr/bin/init.orig
if python3 -I uninstall.py /mnt --apply; then exit 1; fi
test -x /mnt/bedrock/bin/brl
mv /mnt/bedrock/strata/primary/usr/bin/init.orig /mnt/bedrock/strata/primary/usr/bin/init
python3 -I uninstall.py /mnt --apply
test ! -e /mnt/bedrock
python3 -I -c 'import os; assert "user.bedrock.stratum" not in os.listxattr("/mnt")'
test "$(cat /mnt/home/check)" = preserved
test "$(cat /mnt/.asahi-removed-*/previous/bedrock/strata/other/check)" = keep
test "$(stat -c %i /mnt/swapfile)" = "$inode"
test -x /mnt/sbin/init
cat >/mnt/guest <<'CHECK'
set -eo pipefail
test ! -e /bedrock
test "$(cat /proc/1/comm)" = systemd
test -d /lib/modules/"$(uname -r)"
test "$(cat /home/check)" = preserved
if grep /bedrock/ /etc/passwd /etc/profile /etc/shells; then exit 1; fi
getent passwd root
systemctl is-active swapfile.swap
systemctl is-system-running --wait
echo ARCH_RESTORED
CHECK
umount /mnt
RESCUE
tar -C rescue -cf rescue.tar .
cd "$vm"
timeout 200 ./boot "$tmp/rescue.log" offline \
	-drive file="$tmp/root",format=raw,if=none,id=target -device virtio-blk-device,drive=target \
	-drive file=base.raw,format=raw,if=none,snapshot=on,id=root -device virtio-blk-device,drive=root \
	-drive file="$tmp/rescue.tar",format=raw,if=none,readonly=on,id=data -device virtio-blk-device,drive=data |
	tee "$tmp/rescue.result"
grep -q '^VM_EXIT=0' "$tmp/rescue.result"
cd "$tmp"
boot_guest "$vm/boot" ARCH_RESTORED

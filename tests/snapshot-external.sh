#!/usr/bin/env bash
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
linux="$(cd "${here}/../.." && pwd)"
userland="${USERLAND:-${here}/..}"
vm="${VM:-${linux}/asahi-vm/vm}"
tmp="$(mktemp -d "${here}/.snapshot-test.XXXXXXXX")"
export TMPDIR="$tmp"
mkdir "$tmp/input"
trap 'rm -rf -- "${tmp}"' EXIT
cp "${userland}"/asahi-bedrock-*-aarch64.sh "${tmp}/input/installer"
cp "${MKFS_FAT:-/usr/bin/mkfs.fat}" "${tmp}/input/mkfs.fat"

if [ "${1:-}" = --hijack ]; then
	touch "${tmp}/input/test-hijack"
fi

# shellcheck disable=SC2016
timeout 240 "${vm}" --offline --src "${tmp}/input" run '
printf "apple,t8112\\0" >/tmp/compatible
mount --bind /tmp/compatible /sys/firmware/devicetree/base/compatible
mkdir -p /boot/efi /home/test/dev
truncate -s 32M /tmp/esp
src/mkfs.fat /tmp/esp
mount -o loop /tmp/esp /boot/efi
echo test >/boot/efi/marker

# keep the backing file out of the root archive
truncate -s 3G /work/disk
loop=$(losetup -f --show /work/disk)
rm /work/disk
mkfs.ext4 -q "$loop"
mount "$loop" /home/test/dev
chmod 777 /home/test/dev
sha256sum /sbin/init /etc/fstab >/tmp/before
if [ -e src/test-hijack ]; then
	printf "Not reversible!\\n" | sh src/installer --hijack --snapshot-mount /home/test/dev arch
	test -e /bedrock/complete-hijack-install
	test ! -e /bedrock/var/asahi/hijack
else
	sh src/installer --snapshot /home/test/dev
	sha256sum -c /tmp/before
	test ! -e /bedrock
fi
cd /home/test/dev/asahi-bedrock-*
sha256sum -c SHA256SUMS
grep -q "^/boot/efi" boot-mounts
tar -xOf boot.tar boot/efi/marker | grep -qx test
tar -tf root.tar > /tmp/entries
grep -qx ./etc/fstab /tmp/entries
if grep -q "^./home/test/dev/." /tmp/entries; then exit 1; fi
echo EXTERNAL_SNAPSHOT_OK
'

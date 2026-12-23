#!/usr/bin/env bash
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
userland="${USERLAND:-${here}/..}"
common="${userland}/src/slash-bedrock/share/common-code"

if [ ! -r "${common}" ]; then
	echo "missing ${common}" >&2
	exit 1
fi
# shellcheck disable=SC1090
. "${common}"
trap - EXIT

if [ "$(id -u)" != "0" ]; then
	echo "skip: recovery boot mount test requires root"
	exit 0
fi
for tool in losetup mkfs.ext4 mount umount dd; do
	if ! command -v "${tool}" >/dev/null 2>&1; then
		echo "skip: ${tool} is missing"
		exit 0
	fi
done
if ! blkid_path="$(asahi_util_blkid)"; then
	echo "skip: util-linux blkid is missing"
	exit 0
fi

tmp="$(mktemp -d)"
mounts=()
loop=""
cleanup() {
	for mount_point in "${mounts[@]}"; do
		umount "${mount_point}" >/dev/null 2>&1 || true
	done
	if [ -n "${loop}" ]; then
		losetup -d "${loop}" >/dev/null 2>&1 || true
	fi
	rm -rf -- "${tmp}"
}
trap cleanup EXIT

failures=0

fail() {
	echo "fail: $*" >&2
	failures=$((failures + 1))
}

pass() {
	echo "ok: $*"
}

source_root="${tmp}/source"
mkdir -p "${source_root}/sbin" "${source_root}/etc" "${source_root}/boot/efi/EFI/BOOT"
printf 'NAME=Test\n' >"${source_root}/etc/os-release"
printf 'old-init\n' >"${source_root}/sbin/init"
printf 'kernel\n' >"${source_root}/boot/vmlinuz-test"
printf 'efi\n' >"${source_root}/boot/efi/EFI/BOOT/BOOTAA64.EFI"
staging="${tmp}/snapshot"
if ! asahi_create_snapshot "${source_root}" "${staging}" old /boot; then
	fail "snapshot creation failed"
	exit 1
fi

image="${tmp}/boot.img"
dd if=/dev/zero of="${image}" bs=1M count=32 status=none
mkfs.ext4 -q -F "${image}"
loop="$(losetup -f --show "${image}")"
uuid="$("${blkid_path}" -s UUID -o value "${loop}")"
if [ -z "${uuid}" ]; then
	fail "cannot read UUID from ${loop}"
	exit 1
fi

boot_snapshot="${tmp}/snapshot-boot"
cp -a "${staging}" "${boot_snapshot}"
printf '/boot\t%s\n' "${uuid}" >"${boot_snapshot}/boot-mounts"
chmod 600 "${boot_snapshot}/boot-mounts"
(
	cd "${boot_snapshot}" || exit 1
	sha256sum METADATA root.tar boot.tar mountinfo boot-mounts >SHA256SUMS
	chmod 600 SHA256SUMS
) || exit 1

make_target() {
	local target="$1"
	mkdir -p "${target}/bedrock/strata/old" "${target}/etc" "${target}/boot" "${target}/sbin"
	printf 'UUID=x / ext4 defaults 0 1\n' >"${target}/etc/fstab"
	printf 'converted\n' >"${target}/bedrock/strata/old/marker"
	printf 'keep\n' >"${target}/marker"
}

target="${tmp}/target"
make_target "${target}"
mount "${loop}" "${target}/boot"
mounts+=("${target}/boot")
mkdir -p "${target}/bedrock/var/asahi/hijack"
cp -a "${boot_snapshot}" "${target}/bedrock/var/asahi/hijack/test"
if asahi_restore_snapshot "${target}" "${target}/bedrock/var/asahi/hijack/test"; then
	pass "restore with a mounted /boot"
else
	fail "restore with a mounted /boot failed"
fi
if [ -f "${target}/etc/os-release" ] && grep -qx 'NAME=Test' "${target}/etc/os-release" &&
	[ -f "${target}/boot/vmlinuz-test" ] && [ -f "${target}/boot/efi/EFI/BOOT/BOOTAA64.EFI" ]; then
	pass "root and mounted /boot were restored"
else
	fail "root or mounted /boot contents are missing"
fi
if [ ! -e "${target}/bedrock" ] && [ ! -e "${target}/marker" ]; then
	pass "converted root was replaced"
else
	fail "converted root or marker remains"
fi

bad_target="${tmp}/bad-target"
make_target "${bad_target}"
mount "${loop}" "${bad_target}/boot"
mounts+=("${bad_target}/boot")
printf 'keep-boot\n' >"${bad_target}/boot/keep"
bad_snapshot="${tmp}/snapshot-bad"
cp -a "${boot_snapshot}" "${bad_snapshot}"
printf '/boot\t00000000-0000-0000-0000-000000000000\n' >"${bad_snapshot}/boot-mounts"
chmod 600 "${bad_snapshot}/boot-mounts"
(
	cd "${bad_snapshot}" || exit 1
	sha256sum METADATA root.tar boot.tar mountinfo boot-mounts >SHA256SUMS
	chmod 600 SHA256SUMS
) || exit 1
mkdir -p "${bad_target}/bedrock/var/asahi/hijack"
cp -a "${bad_snapshot}" "${bad_target}/bedrock/var/asahi/hijack/test"
if asahi_restore_snapshot "${bad_target}" "${bad_target}/bedrock/var/asahi/hijack/test"; then
	fail "restore accepted a wrong boot UUID"
else
	pass "restore refused a wrong boot UUID"
fi
if [ -f "${bad_target}/marker" ] && [ -f "${bad_target}/bedrock/strata/old/marker" ] &&
	[ -f "${bad_target}/boot/keep" ]; then
	pass "failed restore left the target unchanged"
else
	fail "failed restore changed the target"
fi

umount "${mounts[1]}"
umount "${mounts[0]}"
mounts=()
volume="${tmp}/dev"
mkdir "${volume}"
if asahi_external_snapshot "${source_root}" "${volume}" old; then
	fail "accepted unmounted snapshot destination"
fi
mount "${loop}" "${volume}"
mounts+=("${volume}")
chmod 777 "${volume}"
ln -s "${volume}" "${tmp}/alias"
for invalid in "${tmp}/alias" "${volume}/.." / /boot; do
	if asahi_external_snapshot "${source_root}" "${invalid}" old; then
		fail "accepted unsafe destination ${invalid}"
	fi
done
external="$(asahi_external_snapshot "${source_root}" "${volume}" old)"
test "$(stat -c %u:%a "${external}")" = 0:700
(cd "${external}" && sha256sum -c SHA256SUMS)
make_target "${tmp}/external-target"
asahi_restore_snapshot "${tmp}/external-target" "${external}"
cmp "${source_root}/sbin/init" "${tmp}/external-target/sbin/init"
cmp "${source_root}/boot/vmlinuz-test" "${tmp}/external-target/boot/vmlinuz-test"
test -f "${external}/root.tar"
pass "external snapshot restored from a separate filesystem"
mount -o remount,ro "${volume}"
if asahi_external_snapshot "${source_root}" "${volume}" old; then
	fail "accepted a read-only snapshot destination"
fi

if [ "${failures}" -ne 0 ]; then
	echo "${failures} recovery boot mount checks failed" >&2
	exit 1
fi

echo "recovery boot mount checks passed"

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

tmp="$(mktemp -d)"
trap 'rm -rf -- "${tmp}"' EXIT
failures=0

fail() {
	echo "fail: $*" >&2
	failures=$((failures + 1))
}

pass() {
	echo "ok: $*"
}

source_root="${tmp}/source"
mkdir -p "${source_root}/bin" "${source_root}/sbin" "${source_root}/etc" "${source_root}/boot/grub" \
	"${source_root}/boot/efi/EFI/BOOT" "${source_root}/bedrock/strata/old" \
	"${source_root}/var/lib/asahi-bedrock/hijack-inside"
printf 'NAME=Test\n' >"${source_root}/etc/os-release"
printf 'old-init\n' >"${source_root}/sbin/init"
printf 'kernel\n' >"${source_root}/boot/vmlinuz-test"
printf 'initramfs\n' >"${source_root}/boot/initramfs-test.img"
printf 'grub\n' >"${source_root}/boot/grub/grub.cfg"
printf 'efi\n' >"${source_root}/boot/efi/EFI/BOOT/BOOTAA64.EFI"
printf 'bedrock\n' >"${source_root}/bedrock/strata/old/marker"
printf 'staging\n' >"${source_root}/var/lib/asahi-bedrock/hijack-inside/file"
printf 'secret\n' >"${source_root}/etc/secret"
chmod 0600 "${source_root}/etc/secret"
ln -s ../etc/os-release "${source_root}/os-release-link"

staging="${source_root}/var/lib/asahi-bedrock/hijack-test"
if ! asahi_create_snapshot "${source_root}" "${staging}" old /boot; then
	fail "snapshot creation failed"
	exit 1
fi
pass "snapshot created"

for file in METADATA root.tar boot.tar mountinfo SHA256SUMS boot-mounts; do
	if [ ! -f "${staging}/${file}" ]; then
		fail "snapshot lacks ${file}"
	fi
done
if grep -qx 'format=1' "${staging}/METADATA" && grep -qx 'source=old' "${staging}/METADATA"; then
	pass "snapshot metadata"
else
	fail "snapshot metadata is wrong"
fi
if [ -f "${staging}/boot-mounts" ] && [ ! -s "${staging}/boot-mounts" ]; then
	pass "synthetic root records no boot mounts"
else
	fail "synthetic root boot-mounts is not empty"
fi
if (cd "${staging}" && sha256sum -c SHA256SUMS >/dev/null); then
	pass "snapshot checksums"
else
	fail "snapshot checksum verification"
fi

root_listing="${tmp}/root.list"
tar -tf "${staging}/root.tar" >"${root_listing}"
for expected in './etc/os-release' './sbin/init' './os-release-link' './etc/secret'; do
	if ! grep -Fxq "${expected}" "${root_listing}"; then
		fail "root archive lacks ${expected}"
	fi
done
for excluded in './boot/vmlinuz-test' './bedrock/strata/old/marker' './var/lib/asahi-bedrock/hijack-test/METADATA'; do
	if grep -Fxq "${excluded}" "${root_listing}"; then
		fail "root archive includes ${excluded}"
	fi
done
pass "root archive contents"

boot_listing="$(tar -tf "${staging}/boot.tar")"
if echo "${boot_listing}" | grep -Fxq 'boot/vmlinuz-test' &&
	echo "${boot_listing}" | grep -Fxq 'boot/efi/EFI/BOOT/BOOTAA64.EFI'; then
	pass "boot archive contents"
else
	fail "boot archive is missing boot files"
fi

if [ "$(id -u)" = "0" ]; then
	target="${tmp}/target"
	mkdir -p "${target}/bedrock/strata/old" "${target}/etc" "${target}/boot" "${target}/sbin"
	printf 'UUID=x / ext4 defaults 0 1\n' >"${target}/etc/fstab"
	printf 'converted\n' >"${target}/bedrock/strata/old/marker"
	printf 'bedrock init\n' >"${target}/sbin/init" 2>/dev/null || true
	printf 'extra\n' >"${target}/extra-file"

	snapshot_inside="${target}/bedrock/var/asahi/hijack/test"
	mkdir -p "${snapshot_inside}"
	cp -a "${staging}/." "${snapshot_inside}/"

	if ! asahi_restore_snapshot "${target}" "${snapshot_inside}"; then
		fail "restore failed"
	else
		pass "restore command"
	fi
	if [ -f "${target}/etc/os-release" ] && grep -qx 'NAME=Test' "${target}/etc/os-release"; then
		pass "restored os-release"
	else
		fail "os-release was not restored"
	fi
	if [ -f "${target}/sbin/init" ] && grep -qx 'old-init' "${target}/sbin/init"; then
		pass "restored init"
	else
		fail "init was not restored"
	fi
	if [ -L "${target}/os-release-link" ]; then
		pass "restored symlink"
	else
		fail "symlink was not restored"
	fi
	if [ -f "${target}/boot/vmlinuz-test" ] && [ -f "${target}/boot/efi/EFI/BOOT/BOOTAA64.EFI" ]; then
		pass "restored boot files"
	else
		fail "boot files were not restored"
	fi
	if [ ! -e "${target}/bedrock" ] && [ ! -e "${target}/extra-file" ]; then
		pass "removed converted root and extra files"
	else
		fail "converted root or extra files remain"
	fi
	if [ "$(stat -c '%a' "${target}/etc/secret")" = "600" ]; then
		pass "restored file mode"
	else
		fail "file mode was not restored"
	fi

	if [ -x /bedrock/bin/brl ]; then
		cli_target="${tmp}/cli-target"
		mkdir -p "${cli_target}/bedrock/strata/old" "${cli_target}/etc" "${cli_target}/boot" "${cli_target}/sbin"
		printf 'UUID=x / ext4 defaults 0 1\n' >"${cli_target}/etc/fstab"
		printf 'converted\n' >"${cli_target}/bedrock/strata/old/marker"
		cli_snapshot="${cli_target}/bedrock/var/asahi/hijack/test"
		mkdir -p "${cli_snapshot}"
		cp -a "${staging}/." "${cli_snapshot}/"
		if ! /bedrock/bin/brl asahi restore "${cli_target}" "${cli_snapshot}"; then
			fail "brl asahi restore failed"
		elif ! [ -f "${cli_target}/etc/os-release" ]; then
			fail "brl asahi restore did not restore the root"
		else
			pass "brl asahi restore command"
		fi
	fi
else
	echo "skip: restore requires root; run this test in the asahi vm"
fi

if [ "${failures}" -ne 0 ]; then
	echo "${failures} snapshot checks failed" >&2
	exit 1
fi

echo "snapshot checks passed"

#!/usr/bin/env bash
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
linux="$(cd "${here}/../.." && pwd)"
userland="${USERLAND:-${here}/..}"
vm="${VM:-${linux}/asahi-vm/vm}"
staged="${STAGED:-${userland}/build/aarch64/bedrock}"

if [ ! -x "${vm}" ]; then
	echo "missing ${vm}" >&2
	exit 1
fi
if [ ! -x "${staged}/libexec/brl-asahi-check-elf" ]; then
	echo "missing ${staged}/libexec/brl-asahi-check-elf; build userland first" >&2
	exit 1
fi
if ! ls "${userland}"/asahi-bedrock-*-aarch64.sh >/dev/null 2>&1; then
	echo "no aarch64 installer in ${userland}; run make SKIPSIGN=true or make GPGID=..." >&2
	exit 1
fi
installer="$(ls -t "${userland}"/asahi-bedrock-*-aarch64.sh | head -n1)"

tmp="$(mktemp -d)"
trap 'rm -rf -- "${tmp}"' EXIT
cp -a "${staged}" "${tmp}/bedrock"
cp -a "${here}" "${tmp}/tests"
mkdir -p "${tmp}/userland/src"
cp -a "${userland}/src/slash-bedrock" "${tmp}/userland/src/slash-bedrock"
cp -a "${installer}" "${tmp}/installer"

status=0
timeout 240 "${vm}" --offline --src "${tmp}" run '
set -e
sh /work/src/installer --help >/tmp/help
grep -q Usage /tmp/help
grep -q "Asahi Bedrock" /tmp/help
grep -q -- --snapshot-mount /tmp/help
for op in --snapshot --hijack --update --force-update; do
	if sh /work/src/installer "${op}"; then
		echo "installer did not refuse ${op}" >&2
		exit 1
	fi
done
test ! -e /bedrock
test ! -e /var/lib/asahi-bedrock
test ! -e /true
cp -a /work/src/bedrock /bedrock
/bedrock/bin/brl --help >/tmp/brl-help
grep -q asahi /tmp/brl-help
grep -q "Asahi Bedrock" /tmp/brl-help
release=$(/bedrock/bin/brl version)
. /bedrock/etc/os-release
test "$NAME" = "Asahi Bedrock"
test "$PRETTY_NAME" = "$release"
case "$release" in
	"Asahi Bedrock $VERSION_ID "*) ;;
	*) exit 1 ;;
esac
/bedrock/bin/brl asahi --help | grep -q check-elf
/bedrock/bin/brl asahi check-elf /usr/bin/bash
if /bedrock/bin/brl asahi info; then
	echo "info accepted the dummy Device Tree" >&2
	exit 1
fi
unshare -m bash /work/src/tests/fetch-list.sh
USERLAND=/work/src/userland bash /work/src/tests/platform.sh
USERLAND=/work/src/userland bash /work/src/tests/snapshot.sh
USERLAND=/work/src/userland bash /work/src/tests/snapshot-boot.sh
/bedrock/bin/bpt --version
unshare -m bash /work/src/tests/shutdown.sh
echo VM_TESTS_OK
' || status=$?
exit "${status}"

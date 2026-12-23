#!/usr/bin/env bash
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
linux="$(cd "${here}/../.." && pwd)"
userland="${USERLAND:-${here}/..}"
staged="${STAGED:-${userland}/build/aarch64/bedrock}"
vm="${VM:-${linux}/asahi-vm/vm}"
tmp="$(mktemp -d)"
trap 'rm -rf -- "${tmp}"' EXIT

cp -a "${staged}" "${tmp}/bedrock"
cp -L "${FASTFETCH:-/usr/bin/fastfetch}" "${tmp}/fastfetch"
cp -L /usr/lib/libyyjson.so.0 "${tmp}/"
# shellcheck disable=SC2016
timeout 120 "${vm}" --offline --src "${tmp}" run '
cp -R src/bedrock /
cp src/fastfetch /usr/bin/
cp src/libyyjson.so.0 /usr/lib/
export PATH=/bedrock/bin:/usr/bin
mkdir -p /bedrock/strata/bedrock/etc /bedrock/run/enabled_strata
cp /bedrock/etc/os-release /bedrock/strata/bedrock/etc/
root=/bedrock/strata/debian
mkdir -p "$root"/{usr,bedrock,proc,sys,dev,etc,work,tmp}
for dir in usr bedrock proc sys dev; do
	mount --bind "/$dir" "$root/$dir"
done
ln -s usr/bin "$root/bin"
ln -s usr/lib "$root/lib"
printf "NAME=Debian\\nID=debian\\nPRETTY_NAME=Debian\\n" >"$root/etc/os-release"
/bedrock/libexec/setfattr -n user.bedrock.stratum -v arch /
touch /bedrock/run/enabled_strata/debian

fastfetch --pipe true >/tmp/global
head -4 /tmp/global
grep -Fq "##  **" /tmp/global
grep -Fq "OS: Asahi Bedrock" /tmp/global
strat --arg0 sh local /bin/sh -c "fastfetch --pipe true -s os" >/tmp/automatic
grep -Fq "OS: Asahi Bedrock" /tmp/automatic
strat debian fastfetch --pipe true -s os >/tmp/local
head -4 /tmp/local
grep -Fq "OS: Debian" /tmp/local
strat debian sh -c "fastfetch --pipe true -s os" >/tmp/shell
diff /tmp/local /tmp/shell
strat -r debian /usr/bin/fastfetch --pipe true -s os >/tmp/native
diff /tmp/native /tmp/local
fastfetch --config none --pipe true -s os >/tmp/override
if grep -Fq "##  **" /tmp/override; then exit 1; fi
status=0
PATH=/bedrock/bin fastfetch || status=$?
test "$status" = 127
echo FASTFETCH_OK
'

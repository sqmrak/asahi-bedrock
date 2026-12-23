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

soc() {
	local name="$1" expected_status="$2" expected="$3"
	shift 3
	local file="${tmp}/${name}"
	printf '%b' "$1" >"${file}"
	set +e
	output="$(asahi_soc_from_compatible <"${file}" 2>&1)"
	status=$?
	set -e
	if [ "${status}" != "${expected_status}" ]; then
		fail "${name}: status ${status}, expected ${expected_status} (${output})"
		return
	fi
	if [ -n "${expected}" ] && [ "${output}" != "${expected}" ]; then
		fail "${name}: output '${output}', expected '${expected}'"
		return
	fi
	pass "${name}"
}

soc "m2" 0 "$(printf 'apple,t8112\tM2')" 'apple,t8112\0apple,arm-platform\0'
soc "generic-before-soc" 0 "$(printf 'apple,t8112\tM2')" 'apple,arm-platform\0apple,t8112\0'
soc "m1" 0 "$(printf 'apple,t8103\tM1')" 'apple,t8103\0apple,arm-platform\0'
soc "m3-max" 0 "$(printf 'apple,t6034\tM3 Max')" 'apple,t6034\0apple,arm-platform\0'
soc "other-arm" 1 "" 'linux,dummy-virt\0'
soc "intel" 1 "" 'GenuineIntel\0'
soc "unknown-apple" 1 "" 'apple,t9999\0'
soc "prefix-only" 1 "" 'apple,t8112x\0'
soc "empty" 2 "" ''
soc "truncated" 2 "" 'apple,t8112'
soc "m4-not-supported" 1 "" 'apple,t8132\0apple,arm-platform\0'
soc "m3-ultra-not-supported" 1 "" 'apple,t6032\0apple,arm-platform\0'

check_page() {
	local value="$1" expected_status="$2"
	set +e
	asahi_validate_page_size "${value}" >/dev/null 2>&1
	status=$?
	set -e
	if [ "${status}" != "${expected_status}" ]; then
		fail "page ${value}: status ${status}, expected ${expected_status}"
	else
		pass "page ${value}: status ${status}"
	fi
}

check_page 16384 0
check_page 4096 1
check_page 65536 1
check_page "" 2
check_page "16384x" 2

fake="${tmp}/bin"
mkdir -p "${fake}"
cat >"${fake}/getconf" <<'EOF'
#!/bin/sh
printf '4096\n'
EOF
chmod +x "${fake}/getconf"
output="$(PATH="${fake}:${PATH}" asahi_page_size)"
if [ "${output}" != "4096" ]; then
	fail "fake getconf returned '${output}'"
else
	pass "fake getconf page size"
fi

if [ "${failures}" -ne 0 ]; then
	echo "${failures} platform checks failed" >&2
	exit 1
fi

echo "platform checks passed"

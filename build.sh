#!/usr/bin/env bash
# Usage: ./build.sh build | test | run [openvoid arguments]
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
flags=(-vet -strict-style)

build() {
	mkdir -p "$root/build"
	nice -n 19 odin build "$root/src" -out:"$root/build/openvoid" "${flags[@]}"
}

run_tests() {
	mkdir -p "$root/build"
	local home
	home="$(mktemp -d "$root/build/test-home.XXXXXX")"
	# Expanded now, because `home` is out of scope when the trap runs.
	# shellcheck disable=SC2064
	trap "rm -rf '$home'" EXIT
	# One thread, because some tests change the environment.
	HOME="$home" nice -n 19 odin test "$root/tests" -out:"$root/build/tests" "${flags[@]}" \
		-define:ODIN_TEST_THREADS=1 \
		-define:ODIN_TEST_FANCY=false \
		-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
}

case "${1:-}" in
build) build ;;
test) run_tests ;;
run)
	shift
	build
	exec "$root/build/openvoid" "$@"
	;;
*)
	echo "usage: $0 build | test | run [openvoid arguments]" >&2
	exit 2
	;;
esac

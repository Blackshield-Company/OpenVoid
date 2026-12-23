#!/usr/bin/env bash
# Usage: ./build.sh build | test | run [openvoid arguments]
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
flags=(-vet -strict-style)

mkdir -p "$root/build"

# Arguments: name of the program, optimization
build() {
	nice -n 19 odin build "$root/src" -out:"$root/build/$1" "-o:$2" "${flags[@]}"
}

run_tests() {
	# Some tests run the program itself. Two compilers at once.
	build openvoid-test minimal &
	local program=$! compiled=0
	nice -n 19 odin build "$root/tests" -build-mode:test -out:"$root/build/tests" "${flags[@]}" \
		-define:ODIN_TEST_THREADS=1 \
		-define:ODIN_TEST_FANCY=false \
		-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true || compiled=$?
	wait "$program"
	((compiled == 0)) || exit "$compiled"

	local home
	home="$(mktemp -d "$root/build/test-home.XXXXXX")"
	# Expanded now, because `home` is out of scope when the trap runs.
	# shellcheck disable=SC2064
	trap "rm -rf '$home'" EXIT
	# One thread, because some tests change the environment.
	HOME="$home" OPENVOID_BIN="$root/build/openvoid-test" nice -n 19 "$root/build/tests"
}

case "${1:-}" in
build) build openvoid speed ;;
test) run_tests ;;
run)
	shift
	build openvoid speed
	exec "$root/build/openvoid" "$@"
	;;
*)
	echo "usage: $0 build | test | run [openvoid arguments]" >&2
	exit 2
	;;
esac

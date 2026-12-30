#!/usr/bin/env bash
# Usage: ./build.sh build | arm64 | test | run [openvoid arguments]
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
flags=(-vet -strict-style)

mkdir -p "$root/build"

# Arguments: name of the program, optimization
build() {
	nice -n 19 odin build "$root/src" -out:"$root/build/$1" "-o:$2" "${flags[@]}"
}

# The program for Linux on 64-bit ARM, built on any other Linux. Odin does not link
# for other processors, so `zig cc` does; it has glibc for them. libcurl comes from the
# computer that runs the program: here a library without content only lends its names.
build_arm64() {
	local objects="$root/build/arm64" target=aarch64-linux-gnu.2.34
	export ZIG_GLOBAL_CACHE_DIR="$root/build/zig-cache" ZIG_LOCAL_CACHE_DIR="$root/build/zig-cache"
	command -v zig >/dev/null || { echo "$0: arm64 needs zig" >&2; exit 1; }
	rm -rf "$objects"
	mkdir -p "$objects"
	nice -n 19 odin build "$root/src" -target:linux_arm64 -build-mode:obj -out:"$objects/openvoid" -o:speed "${flags[@]}"
	nm -u "$objects"/*.o | sed -n 's/^ *U \(curl_[a-z_]*\)$/void \1(void) {}/p' | sort -u >"$objects/curl.c"
	nice -n 19 zig cc -target "$target" -shared -Wl,-soname,libcurl.so.4 -o "$objects/libcurl.so" "$objects/curl.c"
	nice -n 19 zig cc -target "$target" -s -o "$root/build/openvoid-arm64" "$objects"/*.o -L"$objects" -lcurl -lm -lpthread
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
arm64) build_arm64 ;;
test) run_tests ;;
run)
	shift
	build openvoid speed
	exec "$root/build/openvoid" "$@"
	;;
*)
	echo "usage: $0 build | arm64 | test | run [openvoid arguments]" >&2
	exit 2
	;;
esac

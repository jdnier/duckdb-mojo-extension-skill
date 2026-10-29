#!/bin/sh
# Run every Mojo test file. There is no `mojo test`; each tests/test_*.mojo is a
# program whose main() runs TestSuite.discover_tests.
#
# Usage: sh scripts/run_mojo_tests.sh [address|thread]
#
# With a sanitizer, each test is compiled with `mojo build` (`mojo run` takes no
# --sanitize flag) into build/asan/ or build/tsan/ and run; a report makes the
# binary exit non-zero, which fails the run. The runtime is the upstream one from
# the pixi `compiler-rt` package (macOS only for now). Xcode's runtime is Apple's
# build and lacks the `__asan_version_mismatch_check_v8` symbol Mojo's
# instrumentation references.
set -eu

cd "$(dirname "$0")/.."

case "${1:-}" in
    '') sanitizer= ;;
    address) sanitizer=address; short=asan; shared=--shared-libasan ;;
    thread) sanitizer=thread; short=tsan; shared= ;;
    *) echo "usage: $0 [address|thread]" >&2; exit 2 ;;
esac
if [ -n "$sanitizer" ]; then
    rt="$CONDA_PREFIX/lib/libclang_rt.${short}_osx_dynamic.dylib"
    if [ ! -f "$rt" ]; then
        echo "missing $rt (pixi add compiler-rt)" >&2
        exit 2
    fi
    mkdir -p "build/$short"
fi

status=0
for f in tests/test_*.mojo; do
    if [ -z "$sanitizer" ]; then
        echo "== $f"
        mojo run -I . "$f" || status=1
        continue
    fi
    echo "== $f ($sanitizer)"
    out="build/$short/$(basename "$f" .mojo)"
    # $shared is unquoted on purpose: empty for thread, so it adds no argument.
    # Mojo already puts $CONDA_PREFIX/lib on the rpath, where the runtime is found.
    if mojo build -I . --sanitize "$sanitizer" $shared -Xlinker "$rt" "$f" -o "$out"; then
        "$out" || status=1
    else
        status=1
    fi
done
exit $status

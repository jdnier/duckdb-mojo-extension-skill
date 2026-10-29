#!/bin/sh
# Run pytest against a sanitized build of the extension.
#
# Usage: sh scripts/run_pytest_sanitized.sh address|thread <name> [pytest args]
#
# Build first (sh scripts/build_ext.sh --sanitize address|thread <name> <source>);
# this script points the tests at build/asan/<name>.duckdb_extension (or build/tsan/)
# through $DUCKDB_EXTENSION, and the tests check that the file they loaded is that one.
#
# Python and DuckDB are not instrumented, so the sanitizer runtime has to be in the
# process before either starts: DYLD_INSERT_LIBRARIES, or the extension aborts with
# "Interceptors are not working". macOS drops DYLD_* variables on the way through its
# protected binaries (/bin/sh, env, the shell pixi activates), so the variable is set
# here, on the Python command itself, and not by the caller.
#
# halt_on_error makes the first report fail the run. abort_on_error=0 makes it exit
# (ASan with 1, TSan with 66) instead of calling abort(), the macOS default: when the
# report came from Python's thread, the SIGABRT went to faulthandler, which printed
# the Python stack, and the process then hung with DuckDB's workers spinning.
#
# --capture=sys: pytest's default capture redirects file descriptor 2 to a temporary
# file, so a sanitizer report (written straight to fd 2) is lost when the process
# aborts, leaving only faulthandler's stack. Capturing at the Python level lets the
# report reach the terminal.
set -eu

cd "$(dirname "$0")/.."

case "${1:-}" in
    address) short=asan ;;
    thread) short=tsan ;;
    *) echo "usage: $0 address|thread <name> [pytest args]" >&2; exit 2 ;;
esac
if [ $# -lt 2 ]; then
    echo "usage: $0 address|thread <name> [pytest args]" >&2
    exit 2
fi
name=$2
shift 2

rt="$CONDA_PREFIX/lib/libclang_rt.${short}_osx_dynamic.dylib"
if [ ! -f "$rt" ]; then
    echo "missing $rt (pixi add compiler-rt)" >&2
    exit 2
fi

export DUCKDB_EXTENSION="build/$short/$name.duckdb_extension"
export ASAN_OPTIONS="halt_on_error=1:abort_on_error=0${ASAN_OPTIONS:+:$ASAN_OPTIONS}"
export TSAN_OPTIONS="halt_on_error=1:abort_on_error=0${TSAN_OPTIONS:+:$TSAN_OPTIONS}"
export DYLD_INSERT_LIBRARIES="$rt"
exec python -m pytest --capture=sys "$@"

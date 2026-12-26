#!/bin/sh
# Build a Mojo DuckDB extension: a Mojo shared library plus DuckDB's 512-byte
# metadata footer.
#
# Usage: sh scripts/build_ext.sh [--sanitize address|thread] <name> <source.mojo> [out_dir]
#   (run under the environment with mojo and the pinned duckdb, e.g.
#    `pixi run sh scripts/build_ext.sh myext duckdb_ext/myext.mojo`; paths are
#    relative to the project root)
#
# Output: <out_dir>/<name>.duckdb_extension. out_dir defaults to build/, or with
# --sanitize to build/asan/ or build/tsan/. A sanitized build loads only into a
# Python that has the matching runtime preloaded (scripts/run_pytest_sanitized.sh
# does this). The sanitizer runtime is the upstream one from the pixi
# `compiler-rt` package; macOS only for now.
#
# DuckDB derives the entry point from the file stem, so <source.mojo> must
# `@export` a function named <name>_init_c_api_v2. The footer declares:
#   - ABI C_STRUCT_UNSTABLE, which selects the v2 entry point and table. DuckDB
#     2.0.0 has no stable V2 surface: it refuses a C_STRUCT footer with "the V2 C
#     API has no stable surface yet";
#   - the exact DuckDB version, which C_STRUCT_UNSTABLE requires. DuckDB compares
#     it with ExtensionHelper::GetVersionDirectoryName(): the version tag for a
#     release (v2.0.0), the source id for a dev build. Rebuild after every bump;
#   - the platform string of the DuckDB that will load it.
# Both are read from the installed duckdb.
#
# The footer is written by append_extension_metadata.py from
# duckdb/extension-ci-tools, which DuckDB's own extension templates use. That
# repository has no license yet (duckdb/extension-ci-tools#454), so the script is
# not copied into the project: it is downloaded from a pinned commit into build/
# and checked against its SHA-256 before it runs.
set -eu

usage() {
    echo "usage: $0 [--sanitize address|thread] <name> <source.mojo> [out_dir]" >&2
    exit 2
}

cd "$(dirname "$0")/.."

# $sanitize is left unquoted below on purpose: empty for the default build, so it
# adds no arguments.
sanitize=
default_out=build
if [ "${1:-}" = --sanitize ]; then
    [ $# -ge 2 ] || usage
    case $2 in
        address) default_out=build/asan
            rt=$CONDA_PREFIX/lib/libclang_rt.asan_osx_dynamic.dylib
            sanitize="--sanitize address --shared-libasan -Xlinker $rt" ;;
        thread) default_out=build/tsan
            rt=$CONDA_PREFIX/lib/libclang_rt.tsan_osx_dynamic.dylib
            sanitize="--sanitize thread -Xlinker $rt" ;;
        *) usage ;;
    esac
    if [ ! -f "$rt" ]; then
        echo "missing $rt (pixi add compiler-rt)" >&2
        exit 2
    fi
    shift 2
fi
if [ $# -lt 2 ] || [ $# -gt 3 ]; then
    usage
fi
name=$1
source=$2
out_dir=${3:-$default_out}
mkdir -p build "$out_dir"

FOOTER_COMMIT=20bad04ce694ea3f4052efb51c1a177dc9891bfd
FOOTER_SHA256=4613b2b5b284a2820927508375078cd433f6ed6c7a2ad832dbc6278d35ae21fa
FOOTER_SCRIPT=build/append_extension_metadata.py
if [ ! -f "$FOOTER_SCRIPT" ]; then
    # $$ keeps builds running side by side out of each other's partial download.
    curl -fsSL -o "$FOOTER_SCRIPT.$$" \
        "https://raw.githubusercontent.com/duckdb/extension-ci-tools/$FOOTER_COMMIT/scripts/append_extension_metadata.py"
    mv "$FOOTER_SCRIPT.$$" "$FOOTER_SCRIPT"
fi
python -c "
import hashlib, sys
path, expected = sys.argv[1], sys.argv[2]
if hashlib.sha256(open(path, 'rb').read()).hexdigest() != expected:
    sys.exit(f'{path} does not match the pinned SHA-256; delete it and rebuild')
" "$FOOTER_SCRIPT" "$FOOTER_SHA256"

mojo build --emit shared-lib -I . $sanitize "$source" -o "$out_dir/lib$name.so"
python -c "import duckdb; print(duckdb.sql('PRAGMA platform').fetchall()[0][0])" \
    > "$out_dir/platform.txt"
python -c "
import re
import duckdb
version, source_id = duckdb.sql('SELECT library_version, source_id FROM pragma_version()').fetchall()[0]
print(version if re.fullmatch(r'v[0-9]+[.][0-9]+[.][0-9]+', version) else source_id)
" > "$out_dir/duckdb_version.txt"
python "$FOOTER_SCRIPT" \
    --library-file "$out_dir/lib$name.so" \
    --extension-name "$name" \
    --out-file "$out_dir/$name.duckdb_extension" \
    --duckdb-platform-file "$out_dir/platform.txt" \
    --duckdb-version "$(cat "$out_dir/duckdb_version.txt")" \
    --extension-version v0.1.0 \
    --abi-type C_STRUCT_UNSTABLE > /dev/null
echo "built $out_dir/$name.duckdb_extension (DuckDB $(cat "$out_dir/duckdb_version.txt"), $(cat "$out_dir/platform.txt"))"

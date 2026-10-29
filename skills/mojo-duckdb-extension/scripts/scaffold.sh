#!/bin/sh
# Scaffold a Mojo DuckDB extension into a project directory.
#
# Usage: sh scaffold.sh <project_dir> <extension_name>
#   (run under an environment that has mojo and the pinned duckdb 2.x package,
#    e.g. `pixi run sh <skill-dir>/scripts/scaffold.sh . myext`)
#
# Creates, without overwriting anything:
#   duckdb_ext/        api.mojo, vectors.mojo, <name>.mojo, word_count.mojo (example),
#                      capi_used.txt, capi/ (headers for the installed duckdb),
#                      capi_v2.mojo (generated)
#   scripts/           gen_capi_v2.py, build_ext.sh, run_mojo_tests.sh,
#                      run_pytest_sanitized.sh
#   tests/             Mojo tests over fake vectors
#   python/tests/      pytest: the loaded extension, and the generated bindings
set -eu

if [ $# -ne 2 ]; then
    echo "usage: $0 <project_dir> <extension_name>" >&2
    exit 2
fi
project=$1
name=$2
skill="$(cd "$(dirname "$0")/.." && pwd)"

case $name in
    [a-z]*) ;;
    *) echo "error: extension name must start with a lowercase letter: $name" >&2; exit 2 ;;
esac
if printf '%s' "$name" | grep -q '[^a-z0-9_]'; then
    echo "error: extension name may only use a-z, 0-9 and _: $name" >&2
    exit 2
fi

mkdir -p "$project"
cd "$project"

# Refuse to overwrite: list every destination first.
dests=$(cd "$skill/assets/template" && find . -type f ! -path '*/__pycache__/*' | sed "s/__EXT__/$name/g")
dests="$dests
./scripts/gen_capi_v2.py
./scripts/build_ext.sh
./scripts/run_mojo_tests.sh
./scripts/run_pytest_sanitized.sh"
clash=0
for d in $dests; do
    if [ -e "$d" ]; then
        echo "error: $d already exists" >&2
        clash=1
    fi
done
if [ $clash -ne 0 ]; then
    echo "nothing written; move those files or scaffold into another directory" >&2
    exit 1
fi

(cd "$skill/assets/template" && find . -type f ! -path '*/__pycache__/*') | while read -r src; do
    dest=$(printf '%s' "$src" | sed "s/__EXT__/$name/g")
    mkdir -p "$(dirname "$dest")"
    sed "s/__EXT__/$name/g" "$skill/assets/template/$src" > "$dest"
done
mkdir -p scripts
cp "$skill/scripts/gen_capi_v2.py" "$skill/scripts/build_ext.sh" "$skill/scripts/run_mojo_tests.sh" \
    "$skill/scripts/run_pytest_sanitized.sh" scripts/

sh "$skill/scripts/fetch_duckdb_headers.sh" duckdb_ext/capi
python scripts/gen_capi_v2.py --capi-dir duckdb_ext/capi --used duckdb_ext/capi_used.txt \
    > duckdb_ext/capi_v2.mojo

cat <<EOM
scaffolded extension '$name' in $(pwd)
next:
  sh scripts/run_mojo_tests.sh                       # kernel tests, no DuckDB
  sh scripts/build_ext.sh $name duckdb_ext/$name.mojo # build/$name.duckdb_extension
  pytest -q python/tests                             # load it in DuckDB
then under the sanitizers (pixi add compiler-rt first):
  sh scripts/run_mojo_tests.sh address
  sh scripts/build_ext.sh --sanitize address $name duckdb_ext/$name.mojo
  sh scripts/run_pytest_sanitized.sh address $name -q python/tests
  (and the same two lines with thread)
EOM

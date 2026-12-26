#!/bin/sh
# Vendor the DuckDB v2 C API headers that match the installed duckdb Python package.
#
# Usage: sh fetch_duckdb_headers.sh <capi_dir>
#   (run where `python` imports the pinned duckdb, e.g. under `pixi run`)
#
# The table offsets and struct layouts an extension uses are only valid for the
# headers of the exact DuckDB build that loads it. DuckDB reports the commit it
# was built from (pragma_version().source_id); this script resolves that short
# hash to a full commit through the GitHub API and downloads
# src/include/duckdb_v2.h and src/include/duckdb_extension_v2.h from it, then
# records the provenance in <capi_dir>/SOURCE.md.
set -eu

if [ $# -ne 1 ]; then
    echo "usage: $0 <capi_dir>" >&2
    exit 2
fi
capi_dir=$1
mkdir -p "$capi_dir"

info=$(python -c "
import duckdb
version, source_id = duckdb.sql('SELECT library_version, source_id FROM pragma_version()').fetchall()[0]
print(duckdb.__version__, version, source_id)
")
set -- $info
wheel=$1
library=$2
short=$3

download() {
    curl -sfL "$@" && return
    echo "error: could not download the DuckDB $library headers from GitHub." >&2
    echo "Check the network and try again; GitHub also limits anonymous API" \
        "requests to 60 an hour." >&2
    exit 1
}

commit=$(download "https://api.github.com/repos/duckdb/duckdb/commits/$short")
sha=$(printf '%s' "$commit" | python -c "import json, sys; print(json.load(sys.stdin)['sha'])")

base="https://raw.githubusercontent.com/duckdb/duckdb/$sha/src/include"
for f in duckdb_v2.h duckdb_extension_v2.h; do
    download -o "$capi_dir/$f" "$base/$f"
done
if ! grep -q 'duckdb_ext_api_v2' "$capi_dir/duckdb_extension_v2.h"; then
    echo "error: $capi_dir/duckdb_extension_v2.h has no duckdb_ext_api_v2 table;" \
        "is this a DuckDB 2.x build with the v2 C API?" >&2
    exit 1
fi

cat > "$capi_dir/SOURCE.md" <<EOF
# Vendored DuckDB v2 C API headers

- Repository: https://github.com/duckdb/duckdb
- Commit: $sha
- Matches: duckdb Python package $wheel (library $library, source_id $short)
- Files: \`src/include/duckdb_v2.h\`, \`src/include/duckdb_extension_v2.h\` (MIT)

Bump together with the duckdb pin, then regenerate capi_v2.mojo and rerun every test.
EOF
echo "vendored headers for duckdb $wheel ($library, commit $sha)"

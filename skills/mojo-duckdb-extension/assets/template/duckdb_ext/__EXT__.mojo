"""The __EXT__ DuckDB extension: entry point and exec callbacks.

    LOAD 'build/__EXT__.duckdb_extension';
    SELECT word_count(body) FROM messages;   -- VARCHAR -> BIGINT

DuckDB finds `__EXT___init_c_api_v2` by the file stem of the .duckdb_extension
file, so the export name and the name passed to scripts/build_ext.sh must match.

To add a function: write a kernel over view parts (like word_count.mojo) with
tests first, add an exec callback like `word_count_exec`, and register it in the
entry point with its parameter and return types.
"""

from duckdb_ext.api import (
    ErrOut,
    ExecFn,
    ExtInput,
    Handle,
    api_slot,
    init_api,
    register_scalar,
)
from duckdb_ext.capi_v2 import LOGICAL_TYPE_ID_BIGINT, LOGICAL_TYPE_ID_VARCHAR
from duckdb_ext.word_count import word_count_vector


def word_count_exec(info: Handle, context: Handle, err: ErrOut) abi("C"):
    """One chunk (up to 2048 rows), on any of DuckDB's threads: no shared mutable state."""
    var slot = api_slot()
    if not slot:
        return  # no table, so no way to report; cannot happen after a successful LOAD
    var api = slot.value()
    try:
        var count = api[].row_count(info)
        var view = api[].view(api[].arg(info, 0))
        var result = api[].result(info)
        word_count_vector(
            view.data_ptr(),
            view.validity_ptr(),
            view.sel_ptr(),
            count,
            api[].data_mut(result).unsafe_bitcast[Int64](),
            api[].validity_mut(result),
        )
    except e:
        api[].report(err, String(e))


@export
def __EXT___init_c_api_v2(input: Pointer[ExtInput, MutUntrackedOrigin]) abi("C"):
    var api = init_api(input)
    if not api:
        return
    try:
        # A string literal inside a tuple is not converted implicitly: say StaticString.
        var text: List[Tuple[StaticString, Int32]] = [(StaticString("text"), LOGICAL_TYPE_ID_VARCHAR)]
        var word_count: ExecFn = word_count_exec
        register_scalar(
            api.value(), input[].extension, input[].context, "word_count", text, LOGICAL_TYPE_ID_BIGINT, word_count
        )
    except e:
        api.value().report(input[].err, String(e))

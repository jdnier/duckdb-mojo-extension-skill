"""Read DuckDB vector views in place: no DuckDB calls, so testable with fake vectors.

A view (see `api.VectorView`) is `data`, `validity`, `sel` and a row count:

- row `i` reads element `row_index(sel, i)`: `sel[i]`, or `i` when `sel` is NULL
  (FLAT). CONSTANT vectors have an all-zero `sel`; DICTIONARY vectors a real one.
- the row is NULL when bit `row_index(sel, i)` of `validity` is clear. A NULL
  `validity` means every row is valid. Index validity through `sel`, never by `i`.
- VARCHAR/BLOB elements are 16 bytes: a UInt32 length, then the bytes inline if
  the length is at most 12, else a 4-byte prefix and an 8-byte pointer at offset 8.
- fixed-width elements are a plain array of the type (BIGINT = Int64, UBIGINT =
  UInt64, DOUBLE = Float64, ...).

Kernels write results a whole 64-bit validity word at a time (see the example
kernel), so the result mask never needs clearing between chunks.
"""

from duckdb_ext.capi_v2 import BYTES_INLINED_INLINED, BYTES_POINTER_PTR, BYTES_SIZE

# Strings up to this many bytes live inside the 16-byte entry after the length.
comptime INLINE_CAPACITY = BYTES_SIZE - BYTES_INLINED_INLINED


@always_inline
def row_index(sel: OptionalPointer[UInt32, ImmutAnyOrigin], i: Int) -> Int:
    if sel:
        return Int(sel.value().unsafe_offset(i)[])
    return i


@always_inline
def is_valid(validity: OptionalPointer[UInt64, ImmutAnyOrigin], idx: Int) -> Bool:
    if not validity:
        return True
    var word = validity.value().unsafe_offset(idx // 64)[]
    return (word >> UInt64(idx % 64)) & 1 == 1


@always_inline
def string_at(data: Pointer[UInt8, ImmutAnyOrigin], idx: Int) -> Span[UInt8, ImmutAnyOrigin]:
    """The bytes of string element `idx`: inline after the length, or behind a pointer."""
    var entry = data.unsafe_offset(BYTES_SIZE * idx)
    var length = Int(entry.unsafe_bitcast[UInt32]()[])
    var start: Pointer[UInt8, ImmutAnyOrigin]
    if length <= INLINE_CAPACITY:
        start = entry.unsafe_offset(BYTES_INLINED_INLINED)
    else:
        start = entry.unsafe_offset(BYTES_POINTER_PTR).unsafe_bitcast[Pointer[UInt8, ImmutAnyOrigin]]()[]
    return Span(unsafe_ptr=start, length=length)


@always_inline
def value_at[dtype: DType](data: Pointer[UInt8, ImmutAnyOrigin], idx: Int) -> Scalar[dtype]:
    """Fixed-width element `idx` of a view whose data is an array of `dtype`."""
    return data.unsafe_bitcast[Scalar[dtype]]().unsafe_offset(idx)[]

"""Build DuckDB-shaped vectors in a List so kernels can be tested without DuckDB."""


def add_inline(mut entries: List[UInt8], text: String):
    """Append one 16-byte string entry holding `text` inline (at most 12 bytes)."""
    var n = text.byte_length()
    for i in range(4):
        entries.append(UInt8((n >> (8 * i)) & 0xFF))
    var bytes = text.as_bytes()
    for i in range(12):
        entries.append(bytes[i] if i < n else 0)


def add_pointer(mut entries: List[UInt8], text: String):
    """Append one entry in pointer form: length, 4-byte prefix, 8-byte address.

    The entry points into `text`, so keep `text` alive while the entries are read.
    """
    var n = text.byte_length()
    for i in range(4):
        entries.append(UInt8((n >> (8 * i)) & 0xFF))
    var bytes = text.as_bytes()
    for i in range(4):
        entries.append(bytes[i])
    var addr = Int(text.unsafe_ptr())
    for i in range(8):
        entries.append(UInt8((addr >> (8 * i)) & 0xFF))


def imm[T: AnyType](p: Pointer[T, _]) -> Pointer[T, ImmutAnyOrigin]:
    """Kernels take AnyOrigin pointers, as DuckDB's raw pointers are."""
    return p.unsafe_mut_cast[False]().unsafe_origin_cast[ImmutAnyOrigin]()


def mut_ptr[T: AnyType](p: Pointer[mut=True, T, _]) -> Pointer[T, MutAnyOrigin]:
    return p.unsafe_origin_cast[MutAnyOrigin]()


def optional[T: AnyType](values: List[T]) -> OptionalPointer[T, ImmutAnyOrigin]:
    """An empty list stands for NULL: DuckDB's "all valid" / "identity selection"."""
    if len(values) == 0:
        return None
    return imm(values.unsafe_ptr())

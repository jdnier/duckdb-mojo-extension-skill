"""The DuckDB side of the __EXT__ extension: C types, the API table, registration.

Every DuckDB call goes through `duckdb_ext_api_v2`, a table of function pointers
that `get_api` hands the entry point. Offsets into it come from `capi_v2.mojo`,
generated from the vendored headers by scripts/gen_capi_v2.py. To call a DuckDB
function that is not here yet: add its name to capi_used.txt, regenerate, add a
field to `Api` (and to `from_table` and `empty_api`), and add a wrapper method
whose C function type matches the header exactly.

Rules this file follows (each prevents a crash or a compile error):
- C function types are `def(...) abi("C") thin -> R`.
- A pointer to a local is `Pointer(to=x)`, and the C function type names its origin,
  `origin_of(x)`: that keeps `x` alive until the call returns. An untracked origin
  there would let Mojo reuse `x`'s stack slot before DuckDB reads it.
- Untracked origins are only for memory DuckDB owns: handles, vectors, its error slot.
- Handles are `Optional[Pointer]`: Mojo's `Pointer` cannot be NULL.
- DuckDB frees the table when LOAD returns, so `init_api` copies the addresses
  into a `_Global` slot; Mojo 1.3 has no module-level variables.
- Strings and identifiers (`duckdb_v2_str`, `{ptr, len}`) are passed by pointer.
"""

from std.ffi import _Global
from std.sys import size_of

from duckdb_ext.capi_v2 import (
    ERROR_API,
    EXTENSION_INPUT_SIZE,
    FUNCTION_PARAMETER_KIND_POSITIONAL_ONLY,
    OFF_CONTEXT_GET_FACTORY,
    OFF_ERROR_INFO_SET_CODE,
    OFF_ERROR_INFO_SET_TEXT,
    OFF_EXTENSION_REGISTER_SCALAR_FUNCTION,
    OFF_FACTORY_CREATE_TYPE_FROM_ID,
    OFF_FUNCTION_SIGNATURE_ADD_PARAMETER,
    OFF_FUNCTION_SIGNATURE_SET_RETURN_TYPE,
    OFF_LOGICAL_TYPE_DESTROY,
    OFF_SCALAR_FUNCTION_CREATE,
    OFF_SCALAR_FUNCTION_DESTROY,
    OFF_SCALAR_FUNCTION_EXEC_GET_ARG,
    OFF_SCALAR_FUNCTION_EXEC_GET_RESULT,
    OFF_SCALAR_FUNCTION_EXEC_GET_ROW_COUNT,
    OFF_SCALAR_FUNCTION_GET_SIGNATURE,
    OFF_SCALAR_FUNCTION_SET_EXEC_CALLBACK,
    OFF_SCALAR_FUNCTION_SET_NAME,
    OFF_VECTOR_FLAT_GET_VALIDITY_MUTABLE,
    OFF_VECTOR_FLATTEN,
    OFF_VECTOR_GET_DATA_MUTABLE,
    OFF_VECTOR_GET_VECTOR_TYPE,
    OFF_VECTOR_GET_VIEW,
    STR_SIZE,
    VECTOR_TYPE_OTHER,
    VECTOR_VIEW_SIZE,
)

comptime API_VERSION: StaticString = "v2.0.0"

# --- C types ------------------------------------------------------------------

comptime Handle = Optional[MutPointer[NoneType, MutUnsafeUntrackedOrigin]]
comptime OutHandle[o: MutOrigin] = MutPointer[Handle, o]  # a local: origin_of(it)
comptime ErrSlot = Optional[MutPointer[Handle, MutUnsafeUntrackedOrigin]]  # always None here
comptime ErrOut = MutPointer[Handle, MutUnsafeUntrackedOrigin]  # the live slot DuckDB hands us
comptime CStr[o: ImmOrigin] = ImmPointer[Int8, o]
# duckdb_v2_str and duckdb_v2_identifier_t, {ptr, len}; `o` is the origin of the bytes.
comptime Str[o: ImmOrigin] = Tuple[CStr[o], UInt64]
# How the API takes them, by pointer; `o` is the origin of the Str itself.
comptime StrPtr[o: MutOrigin, bytes: ImmOrigin = ImmStaticOrigin] = MutPointer[Str[bytes], o]
comptime Code = Int32  # DUCKDB_V2_ERROR; 0 is success

comptime GetApiFn = def(Handle, CStr[ImmStaticOrigin]) abi("C") thin -> Handle
comptime ExecFn = def(Handle, Handle, ErrOut) abi("C") thin -> None


struct ExtInput:
    """Mirror of `struct duckdb_v2_extension_input`."""

    var get_api: GetApiFn
    var extension: Handle
    var context: Handle
    var err: ErrOut


@fieldwise_init
struct VectorView(Copyable, Movable):
    """Mirror of `struct duckdb_v2_vector_view`: borrowed pointers into a vector.

    `data` is the vector's element array (16-byte string entries for VARCHAR,
    a typed array for fixed-width types). `validity` is NULL when every row is
    valid; `sel` is NULL for a FLAT vector, all zeros for a CONSTANT one, and the
    dictionary indices for a DICTIONARY one. Row `i` reads element `sel[i]`
    (or `i`), and its validity bit is bit `sel[i]` too.
    """

    var data: Optional[ImmPointer[UInt8, ImmUnsafeUntrackedOrigin]]
    var validity: Optional[ImmPointer[UInt64, ImmUnsafeUntrackedOrigin]]
    var sel: Optional[ImmPointer[UInt32, ImmUnsafeUntrackedOrigin]]
    var count: UInt64

    def data_ptr(self) raises -> ImmPointer[UInt8, ImmUnsafeUntrackedOrigin]:
        guard case .some(data) = self.data else:
            raise Error("__EXT__: vector view has no data")
        return data


def empty_view() -> VectorView:
    return VectorView(None, None, None, 0)


@inline(.always)
def c_str(s: StaticString) -> CStr[ImmStaticOrigin]:
    return s.unsafe_ptr().unsafe_bitcast[Int8]()


@inline(.always)
def str_of(s: StaticString) -> Str[ImmStaticOrigin]:
    return (c_str(s), UInt64(s.byte_length()))


@inline(.always)
def as_fn[F: TrivialRegisterPassable](addr: Int) -> F:
    """Reinterpret a function address from DuckDB's table as a callable C function."""
    return Pointer(to=addr).unsafe_bitcast[F]()[]


def check(call: StaticString, code: Code) raises:
    if code != 0:
        raise Error("__EXT__: duckdb_v2_", call, " failed with code ", code)


# --- the API table ------------------------------------------------------------


@fieldwise_init
struct Api(Copyable, Movable):
    """The DuckDB function addresses this extension calls, copied out of the table.

    Each method is one C call: cast the stored address to the C function type,
    call it, turn a non-zero DUCKDB_V2_ERROR into a Mojo Error. Optional `err`
    out-parameters get `None`, so DuckDB allocates no error detail.
    """

    var get_factory: Int
    var create_type_from_id: Int
    var set_code: Int
    var set_text: Int
    var add_parameter: Int
    var set_return_type: Int
    var type_destroy: Int
    var fn_create: Int
    var fn_destroy: Int
    var exec_get_arg: Int
    var exec_get_result: Int
    var exec_get_row_count: Int
    var fn_get_signature: Int
    var fn_register: Int
    var fn_set_exec_callback: Int
    var fn_set_name: Int
    var validity_mutable: Int
    var flatten: Int
    var data_mutable: Int
    var vector_type: Int
    var get_view: Int

    @staticmethod
    def from_table(table: Int) -> Self:
        def at(offset: Int) {imm table} -> Int:
            return Pointer[Int, ImmUnsafeUntrackedOrigin](unsafe_from_address=table + offset)[]

        return Self(
            get_factory=at(OFF_CONTEXT_GET_FACTORY),
            create_type_from_id=at(OFF_FACTORY_CREATE_TYPE_FROM_ID),
            set_code=at(OFF_ERROR_INFO_SET_CODE),
            set_text=at(OFF_ERROR_INFO_SET_TEXT),
            add_parameter=at(OFF_FUNCTION_SIGNATURE_ADD_PARAMETER),
            set_return_type=at(OFF_FUNCTION_SIGNATURE_SET_RETURN_TYPE),
            type_destroy=at(OFF_LOGICAL_TYPE_DESTROY),
            fn_create=at(OFF_SCALAR_FUNCTION_CREATE),
            fn_destroy=at(OFF_SCALAR_FUNCTION_DESTROY),
            exec_get_arg=at(OFF_SCALAR_FUNCTION_EXEC_GET_ARG),
            exec_get_result=at(OFF_SCALAR_FUNCTION_EXEC_GET_RESULT),
            exec_get_row_count=at(OFF_SCALAR_FUNCTION_EXEC_GET_ROW_COUNT),
            fn_get_signature=at(OFF_SCALAR_FUNCTION_GET_SIGNATURE),
            fn_register=at(OFF_EXTENSION_REGISTER_SCALAR_FUNCTION),
            fn_set_exec_callback=at(OFF_SCALAR_FUNCTION_SET_EXEC_CALLBACK),
            fn_set_name=at(OFF_SCALAR_FUNCTION_SET_NAME),
            validity_mutable=at(OFF_VECTOR_FLAT_GET_VALIDITY_MUTABLE),
            flatten=at(OFF_VECTOR_FLATTEN),
            data_mutable=at(OFF_VECTOR_GET_DATA_MUTABLE),
            vector_type=at(OFF_VECTOR_GET_VECTOR_TYPE),
            get_view=at(OFF_VECTOR_GET_VIEW),
        )

    # -- registration --

    def factory(self, context: Handle) raises -> Handle:
        """The context's factory, which creates types and functions.

        Borrowed: valid while the context is (the entry point's, here), never destroyed.
        """
        var f = Handle()
        check(
            "context_get_factory",
            as_fn[def(Handle, OutHandle[origin_of(f)], ErrSlot) abi("C") thin -> Code](self.get_factory)(
                context, Pointer(to=f), None
            ),
        )
        return f

    def create_type(self, factory: Handle, type_id: Int32) raises -> Handle:
        var t = Handle()
        check(
            "factory_create_type_from_id",
            as_fn[def(Handle, Int32, Handle, Handle, UInt64, OutHandle[origin_of(t)], ErrSlot) abi("C") thin -> Code](
                self.create_type_from_id
            )(factory, type_id, None, None, 0, Pointer(to=t), None),
        )
        return t

    def destroy_type(self, mut t: Handle):
        _ = as_fn[def(OutHandle[origin_of(t)]) abi("C") thin -> Code](self.type_destroy)(Pointer(to=t))

    def create_function(self, factory: Handle) raises -> Handle:
        var f = Handle()
        check(
            "scalar_function_create",
            as_fn[def(Handle, OutHandle[origin_of(f)], ErrSlot) abi("C") thin -> Code](self.fn_create)(
                factory, Pointer(to=f), None
            ),
        )
        return f

    def destroy_function(self, mut f: Handle):
        _ = as_fn[def(OutHandle[origin_of(f)]) abi("C") thin -> Code](self.fn_destroy)(Pointer(to=f))

    def set_name(self, f: Handle, name: StaticString) raises:
        var ident = str_of(name)
        check(
            "scalar_function_set_name",
            as_fn[def(Handle, StrPtr[origin_of(ident)], ErrSlot) abi("C") thin -> Code](self.fn_set_name)(
                f, Pointer(to=ident), None
            ),
        )

    def signature(self, f: Handle) raises -> Handle:
        var sig = Handle()
        check(
            "scalar_function_get_signature",
            as_fn[def(Handle, OutHandle[origin_of(sig)], ErrSlot) abi("C") thin -> Code](self.fn_get_signature)(
                f, Pointer(to=sig), None
            ),
        )
        return sig

    def add_param(
        self, sig: Handle, name: StaticString, type: Handle, kind: Int32 = FUNCTION_PARAMETER_KIND_POSITIONAL_ONLY
    ) raises:
        """Add a parameter with no default value.

        `kind` is a `FUNCTION_PARAMETER_KIND_*`. POSITIONAL_ONLY, the default, is how
        DuckDB's own scalar functions behave: the name is documentation, not SQL syntax.
        """
        var ident = str_of(name)
        check(
            "function_signature_add_parameter",
            as_fn[def(Handle, StrPtr[origin_of(ident)], Handle, Handle, Int32, ErrSlot) abi("C") thin -> Code](
                self.add_parameter
            )(sig, Pointer(to=ident), type, None, kind, None),
        )

    def set_returns(self, sig: Handle, type: Handle) raises:
        check(
            "function_signature_set_return_type",
            as_fn[def(Handle, Handle, ErrSlot) abi("C") thin -> Code](self.set_return_type)(sig, type, None),
        )

    def set_exec_callback(self, f: Handle, callback: ExecFn) raises:
        check(
            "scalar_function_set_exec_callback",
            as_fn[def(Handle, ExecFn, ErrSlot) abi("C") thin -> Code](self.fn_set_exec_callback)(f, callback, None),
        )

    def register(self, extension: Handle, f: Handle) raises:
        check(
            "extension_register_scalar_function",
            as_fn[def(Handle, Handle, ErrSlot) abi("C") thin -> Code](self.fn_register)(extension, f, None),
        )

    # -- execution --

    def row_count(self, info: Handle) raises -> Int:
        var n: UInt64 = 0
        check(
            "scalar_function_exec_get_row_count",
            as_fn[def(Handle, MutPointer[UInt64, origin_of(n)], ErrSlot) abi("C") thin -> Code](
                self.exec_get_row_count
            )(info, Pointer(to=n), None),
        )
        return Int(n)

    def arg(self, info: Handle, index: UInt64) raises -> Handle:
        var v = Handle()
        check(
            "scalar_function_exec_get_arg",
            as_fn[def(Handle, UInt64, OutHandle[origin_of(v)], ErrSlot) abi("C") thin -> Code](self.exec_get_arg)(
                info, index, Pointer(to=v), None
            ),
        )
        return v

    def result(self, info: Handle) raises -> Handle:
        var v = Handle()
        check(
            "scalar_function_exec_get_result",
            as_fn[def(Handle, OutHandle[origin_of(v)], ErrSlot) abi("C") thin -> Code](self.exec_get_result)(
                info, Pointer(to=v), None
            ),
        )
        return v

    def view(self, vector: Handle) raises -> VectorView:
        """A readable view of `vector`, flattening it first if it is FSST, SEQUENCE or SHREDDED.

        Arguments are NOT flattened before the callback in the v2 API: a view can be
        FLAT, CONSTANT or DICTIONARY, and the kernel must honour `sel` and `validity`.
        """
        var kind: Int32 = 0
        check(
            "vector_get_vector_type",
            as_fn[def(Handle, MutPointer[Int32, origin_of(kind)], ErrSlot) abi("C") thin -> Code](self.vector_type)(
                vector, Pointer(to=kind), None
            ),
        )
        if kind == VECTOR_TYPE_OTHER:
            check("vector_flatten", as_fn[def(Handle, ErrSlot) abi("C") thin -> Code](self.flatten)(vector, None))
        var v = empty_view()
        check(
            "vector_get_view",
            as_fn[def(Handle, MutPointer[VectorView, origin_of(v)], ErrSlot) abi("C") thin -> Code](self.get_view)(
                vector, Pointer(to=v), None
            ),
        )
        return v^

    def data_mut(self, vector: Handle) raises -> MutPointer[UInt8, MutUnsafeUntrackedOrigin]:
        """The result vector's element array; bitcast it to the result's element type."""
        var p = Optional[MutPointer[UInt8, MutUnsafeUntrackedOrigin]]()
        check(
            "vector_get_data_mutable",
            as_fn[def(Handle, MutPointer[type_of(p), origin_of(p)], ErrSlot) abi("C") thin -> Code](self.data_mutable)(
                vector, Pointer(to=p), None
            ),
        )
        return p.value()

    def validity_mut(self, vector: Handle) raises -> MutPointer[UInt64, MutUnsafeUntrackedOrigin]:
        """The result's validity words (allocated on first use); bit set means valid."""
        var p = Optional[MutPointer[UInt64, MutUnsafeUntrackedOrigin]]()
        check(
            "vector_flat_get_validity_mutable",
            as_fn[def(Handle, MutPointer[type_of(p), origin_of(p)], ErrSlot) abi("C") thin -> Code](
                self.validity_mutable
            )(vector, Pointer(to=p), None),
        )
        return p.value()

    # -- errors --

    def report(self, err: ErrOut, message: String):
        """Fail the load or the query: fill DuckDB's live error slot."""
        _ = as_fn[def(Handle, Code) abi("C") thin -> Code](self.set_code)(err[], ERROR_API)
        var bytes = message.unsafe_ptr().unsafe_bitcast[Int8]()
        var text = (bytes, UInt64(message.byte_length()))
        _ = as_fn[def(Handle, MutPointer[type_of(text), origin_of(text)]) abi("C") thin -> Code](self.set_text)(
            err[], Pointer(to=text)
        )


def empty_api() -> Api:
    """The slot's value before LOAD: every address zero."""
    return Api(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)


# The slot name is process-wide: two extensions sharing a name would share (and
# corrupt) one slot, since each Api struct has its own layout. Keep it unique.
comptime API = _Global["__EXT__.duckdb_api_v2", empty_api]


def api_slot() -> Optional[MutPointer[Api, MutUnsafeUntrackedOrigin]]:
    """The API copy stored at LOAD; for exec callbacks."""
    try:
        return API.get_or_create_ptr().unsafe_origin_cast[MutUnsafeUntrackedOrigin]()
    except:
        return None


def init_api(input: Pointer[ExtInput, MutUnsafeUntrackedOrigin]) -> Optional[Api]:
    """Fetch DuckDB's table once and store a copy for the callbacks.

    `None` means the load has already failed: either `get_api` refused (DuckDB
    recorded why, and the error slot must not be touched) or the copy could not
    be stored (reported through the error slot here).
    """
    comptime assert size_of[ExtInput]() == EXTENSION_INPUT_SIZE, "ExtInput layout"
    comptime assert size_of[VectorView]() == VECTOR_VIEW_SIZE, "VectorView layout"
    comptime assert size_of[Str[ImmStaticOrigin]]() == STR_SIZE, "duckdb_v2_str layout"

    var table = input[].get_api(input[].extension, c_str(API_VERSION))
    if not table:
        return None
    var api = Api.from_table(Int(table.value()))
    try:
        API.get_or_create_ptr()[] = api.copy()
    except e:
        api.report(input[].err, String(e))
        return None
    return api^


def register_scalar(
    api: Api,
    extension: Handle,
    context: Handle,
    name: StaticString,
    params: List[Tuple[StaticString, Int32]],
    returns: Int32,
    callback: ExecFn,
) raises:
    """Register a scalar function: (parameter name, LOGICAL_TYPE_ID_*) pairs -> return type.

    Parameters are positional-only. `context` is the entry point's; its factory
    creates the function and types, and `extension` registers the function.
    """
    var factory = api.factory(context)
    var f = api.create_function(factory)
    var types = List[Handle]()
    try:
        api.set_name(f, name)
        var sig = api.signature(f)
        for p in params:
            types.append(api.create_type(factory, p[1]))
            api.add_param(sig, p[0], types[len(types) - 1])
        types.append(api.create_type(factory, returns))
        api.set_returns(sig, types[len(types) - 1])
        api.set_exec_callback(f, callback)
        api.register(extension, f)
    finally:
        for ref t in types:
            api.destroy_type(t)
        api.destroy_function(f)

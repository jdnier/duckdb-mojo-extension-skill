# C interop from Mojo without C

Each rule here is verified on Mojo 1.3.0 with DuckDB 2.0.1: the template compiles
without warnings and passes its tests. Newer Mojo versions may change spellings; if a
rule fails to compile, re-probe rather than guess.

## Contents
1. Function pointers
2. Pointers, origins and lifetimes
3. Process-wide state
4. Writing a wrapper: C type to Mojo type
5. Struct layouts
6. Other compiler notes

## 1. Function pointers

```mojo
comptime GetApiFn = def(Handle, CStr[ImmStaticOrigin]) abi("C") thin -> Handle   # a C function type
var f = Pointer(to=addr).unsafe_bitcast[GetApiFn]()[]                # address -> callable
var cb: ExecFn = my_exec_callback                                    # Mojo fn -> C pointer
```

- **Why `thin`:** a C function pointer is one machine address. A Mojo function type
  without `thin` (`def(A) -> R`) describes a closure, which may carry captured
  variables along with its code, so it is not one address. `thin` declares a function
  with no captures, which is what C expects. Without it, a Mojo `abi("C")` function
  does not convert to the type ("cannot implicitly convert ... thin"). Callbacks are
  therefore module-level functions, never closures.
- Any Mojo function DuckDB calls is declared `def name(...) abi("C")`. Only the entry
  point needs `@export` (DuckDB looks it up by symbol name); callbacks are passed as
  values.
- Calls through a function-typed value do **no implicit conversions** of arguments:
  origins and mutability must match the type exactly, so the type names the origin of
  the local being passed (section 2).

## 2. Pointers, origins and lifetimes

- **A pointer to a local: `Pointer(to=x)`, typed with `origin_of(x)`.** A pointer's
  origin tells the compiler which variable it points into, and so how long that variable
  must live. The C function type has to spell the pointer type, so it names the local:
  `def(Handle, OutHandle[origin_of(f)], ErrSlot) abi("C") thin -> Code`. This is what
  Mojo's C interop guide does with `external_call`, and it keeps `f` alive through the
  call. Name the wrong local and it does not compile.
- **Untracked origins (`MutUnsafeUntrackedOrigin`, `ImmUnsafeUntrackedOrigin`) are for
  memory DuckDB owns**: handles, vector data, the callback's error slot, struct fields
  that hold them. Never cast a pointer to a local to one. It ties the pointer to nothing,
  so the compiler may end the local's life before the C call reads it and reuse its
  stack slot. This is silent: in one case a function was registered under another
  string's name (`create`).
- **An origin covers the call, not what happens after it.** If C keeps the pointer, keep
  the value alive until C is done with it (a `_Global`, or `_ = x^` after the last use).
- **Not `MutAnyOrigin` / `ImmAnyOrigin`.** This skill used them before Mojo 1.3. They keep
  every local alive but turn off aliasing checks and accept a pointer to the wrong local,
  and Modular plans to remove them.
- `Pointer` is non-null. Nullable C pointers and handles are `Optional[Pointer[T, O]]`:
  same ABI, and `None` passes NULL. Unwrap with `if case .some(p) = x:` or
  `guard case .some(p) = x else:`.
- Renamed in 1.3 (the old names warn or still work): `OptionalPointer[T, O]` is
  `Optional[Pointer[T, O]]`, `ImmutAnyOrigin` is `ImmAnyOrigin`, `MutUntrackedOrigin` is
  `MutUnsafeUntrackedOrigin`. `UnsafePointer`, `Pointer.bitcast` and `Pointer.load` are
  gone: use `Pointer`, `unsafe_bitcast[T]()`, `p.unsafe_offset(i)[]`, and for SIMD
  `p.unsafe_load[width=W]()`.

## 3. Process-wide state

DuckDB hands the API table to the entry point at LOAD and frees it when LOAD returns,
but the exec callbacks, which run later on worker threads, need its addresses. They
have to be copied somewhere that outlives LOAD. Module-level `var` is a compile error
("global variables are not supported"), so they go in a slot the Mojo runtime owns
and finds by name. The name must be unique per extension because the slot belongs to
the process: two extensions loaded together would otherwise share one.

```mojo
from std.ffi import _Global

def empty_api() -> Api: ...
comptime API = _Global["myext.duckdb_api_v2", empty_api]   # name must be unique per extension
API.get_or_create_ptr()[] = api.copy()                     # raises; call inside try
```

`_Global` is private stdlib API (underscore) and could change in a Mojo release. It
was read concurrently from DuckDB worker threads without problems. Store only data
written once at LOAD and read-only afterwards; the callbacks run in parallel.

## 4. Writing a wrapper: C type to Mojo type

Read the declaration in `duckdb_v2.h` and translate each parameter:

| C (header) | Mojo in the function type | notes |
|---|---|---|
| `DUCKDB_V2_ERROR` return | `Int32` (`Code`) | 0 is success; wrap in `check(...)` |
| any `*_handle` (opaque) | `Handle` = `Optional[MutPointer[NoneType, MutUnsafeUntrackedOrigin]]` | |
| `*_handle *out` (out-param) | `OutHandle[origin_of(x)]` = `MutPointer[Handle, origin_of(x)]` | pass `Pointer(to=x)` |
| `duckdb_v2_error_info_handle *err` (optional) | `ErrSlot` = `Optional[MutPointer[Handle, MutUnsafeUntrackedOrigin]]` | pass `None` |
| the callback's `err` parameter | `ErrOut` = `MutPointer[Handle, MutUnsafeUntrackedOrigin]` | live slot; fill with `report` |
| `idx_t`, `uint64_t` | `UInt64` | includes argument indices (`exec_get_arg` takes `idx_t` since 2.0.0) |
| `uint32_t` | `UInt32` | |
| C `enum` | `Int32` | values in `capi_v2.mojo` (e.g. `FUNCTION_PARAMETER_KIND_*` for `add_parameter`) |
| `duckdb_v2_factory_handle` | `Handle` | borrowed from `context_get_factory`; never destroyed |
| `const char *` | `CStr[o]` = `ImmPointer[Int8, o]`; `ImmStaticOrigin` for literals | NUL-terminate if the API expects it; `StaticString` literals are |
| `T *out` (scalar out-param) | `MutPointer[T, origin_of(x)]` | pass `Pointer(to=x)` |
| `void **out` | `MutPointer[type_of(p), origin_of(p)]`, for `var p = Optional[MutPointer[UInt8, MutUnsafeUntrackedOrigin]]()` | the memory is DuckDB's, the variable `p` is yours |
| `const duckdb_v2_str *` / `const identifier_t *` | `StrPtr[origin_of(x)]`, a pointer to `Str[o]` = `Tuple[CStr[o], UInt64]` | build with `str_of(name)`, pass `Pointer(to=x)`; verified via `set_name`, `add_parameter`, `error_info_set_text` |
| struct by pointer | `MutPointer[MirrorStruct, origin_of(x)]` | mirror declared field by field, `comptime assert size_of` against the generated `*_SIZE` |
| function pointer argument | the `def(...) abi("C") thin -> R` type | |
| `bool` | `Bool` (1 byte) | unverified at this boundary; probe |

DuckDB 2.0 passes every string and identifier by pointer. A 16-byte struct such as
`duckdb_v2_str` passed by value would be two integer arguments `(ptr, len)` on arm64
and x86-64 SysV; if one appears in a later header, read it and probe. Structs larger
than 16 bytes, or with float fields, passed **by value** follow other ABI rules; do not
guess, probe.

## 5. Struct layouts

`gen_capi_v2.py` computes C layouts (sizes and field offsets) for the structs in its
`STRUCTS` list. Mirror a struct in Mojo field by field, in order, then
`comptime assert size_of[Mirror]() == <NAME>_SIZE` inside a function body (not at
module scope). Mirrors used so far: `ExtInput` (extension_input), `VectorView`
(vector_view), `Str` = `Tuple[CStr, UInt64]` (str / identifier).

## 6. Other compiler notes

- `out` is a keyword and cannot name an argument (use `results`).
- `var x: T` declared before a `try` and assigned inside it is rejected; restructure
  (e.g. a helper returning `Optional`).
- A struct field and a method cannot share a name.
- An `_` origin cannot be inferred from a literal `None`: pass a typed empty
  `Optional[ImmPointer[T, ImmUnsafeUntrackedOrigin]]()`.
- A string literal inside a tuple does not convert implicitly:
  `[(StaticString("name"), TYPE_ID)]`.
- `bitcast[DType.uint8, 64](SIMD[DType.uint64, 8](x))` reinterprets lanes
  little-endian (byte r of lane q -> lane 8q + r).
- `mojo run` (JIT) is ~15 % slower than a `mojo build` binary; benchmark built code.

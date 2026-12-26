---
name: mojo-duckdb-extension
description: Build a native DuckDB 2.x extension written entirely in Mojo (no C shim, no Python, no Arrow) through DuckDB's v2 C extension API, so SQL calls Mojo directly on all threads and Mojo reads DuckDB's vectors in place. Scaffolds a working extension (entry point, API table, exec callbacks, bindings generated from DuckDB's headers, build with the metadata footer, Mojo and pytest tests, AddressSanitizer and ThreadSanitizer builds), then guides adding scalar functions test-first. Use this whenever someone wants to call Mojo from DuckDB or SQL, replace a slow DuckDB Python UDF with native code, write or debug a `*_init_c_api_v2` entry point or a `.duckdb_extension` in Mojo, read DuckDB vectors/validity/selection vectors from Mojo, or hit crashes, wrong names, or load errors in such an extension, even if they only say "make this UDF fast" or "DuckDB plugin in Mojo". Use together with the mojo-syntax skill.
---

# Native DuckDB extensions in Mojo

A DuckDB 2.x extension is a shared library that exports `<name>_init_c_api_v2`.
DuckDB hands that entry point a table of ~640 C function pointers; every DuckDB
call the extension makes goes through an entry of the table at a fixed byte offset.
Mojo can do all of this itself: call C function pointers, export a C entry point,
and give DuckDB a pointer to a Mojo callback. This skill packages a working setup,
the rules that keep it from crashing DuckDB, and the tests that guard it.

Load Modular's **mojo-syntax** skill before writing any Mojo: models write outdated
Mojo from memory, and it corrects that. If it is not installed, tell the user (it is
at https://mojolang.org/docs/tools/skills/). Until it is, write new Mojo by following
this skill's template and compile after every change. mojo-syntax targets the newest
Mojo; this skill is pinned to Mojo 1.3. Where the two disagree, the template and
`references/ffi-rules.md` win: they compile and pass their tests on 1.3.

## What is verified and what is not

Verified end to end (built, loaded, tested) on Mojo 1.3.0, `duckdb==2.0.1`, macOS
arm64, last on 2026-12-26:

| capability | status |
|---|---|
| scalar function, VARCHAR in, fixed-width number out | verified (FLAT, CONSTANT, DICTIONARY, NULLs, 1M rows on all threads) |
| scalar function, fixed-width number in (UBIGINT) | verified the same way |
| several parameters | wrapper exists (`register_scalar`); not yet run with two or more |
| VARCHAR/BLOB **results** (writing strings) | not verified: needs the arena API, see `references/vectors.md` |
| table functions, aggregates, bind callbacks, constant-argument folding, user data | not verified: in the header; probe first (`references/probes.md`) |
| FSST (`OTHER`) input vectors | verified in a SimHash extension built with this skill: `Api.view` flattens them. DuckDB 2.0 produces them only from files in a storage format before v1.3.0 read with `enable_fsst_vectors` (`references/vectors.md`); not in the template's tests |
| error text reported from a callback (`report`) | verified by a probe extension: text (incl. non-ASCII) reaches SQL as `InvalidInputException`, on all threads; not in the template's tests |
| AddressSanitizer and ThreadSanitizer builds, Mojo and pytest tests under them | verified on macOS, with planted bugs caught; see "Sanitizers" |
| Linux / x86-64 build | not done (sanitizers included: other runtime names, `LD_PRELOAD`) |

Treat anything not verified as unknown. Probe it in a throwaway extension before
building on it: a wrong assumption at this boundary crashes DuckDB rather than
raising.

## Prerequisites

A pixi (or similar) environment with Mojo 1.3, Python, pytest, and a **pinned**
DuckDB 2.x build. Pin an exact version, for two reasons: the extension's offsets are
only valid for the headers of the DuckDB that loads it, and DuckDB 2.0's V2 C API has
no stable surface yet, so DuckDB itself loads a V2 extension only into the exact
version it was built for. Pin Mojo to one minor version too: a new minor version can
rename or remove standard-library names the template uses.

A complete `pixi.toml` for a new project (add the tasks from "Sanitizers"):

```toml
[workspace]
name = "myext"
channels = ["https://conda.modular.com/max", "conda-forge"]
platforms = ["osx-arm64"]   # the only platform verified so far

[dependencies]
mojo = ">=1.3.0,<1.4"   # bump deliberately: rerun every test, fix new warnings
python = ">=3.12"
pytest = "*"
compiler-rt = ">=23.1.4,<24"   # sanitizer runtimes (macOS); see "Sanitizers"

[pypi-dependencies]
duckdb = "==2.0.1"   # bump deliberately: refetch headers, regenerate, rebuild, retest
```

Everything below runs inside that environment (`pixi run ...`). DuckDB also has an
older extension API, v1, which this skill does not cover; "Rebuilding for each DuckDB
release" says when it is the better choice.

## Workflow

### 1. Scaffold

```sh
pixi run sh <skill-dir>/scripts/scaffold.sh . <name>
```

`<skill-dir>` is the directory this `SKILL.md` is in.

`<name>` is lowercase `[a-z][a-z0-9_]*`; it becomes the entry point
`<name>_init_c_api_v2`, the output `build/<name>.duckdb_extension`, and the unique
name of the process-wide API slot. It cannot be the name of a template module (`api`,
`vectors`, `word_count`, `capi_v2`). The script refuses to overwrite files, and writes
nothing if a download fails, so it can be rerun. It creates:

- `duckdb_ext/api.mojo`: C types, the `Api` struct (one wrapper method per DuckDB
  call), `init_api`, `register_scalar`. Reusable as is.
- `duckdb_ext/vectors.mojo`: pure helpers to read views (`row_index`, `is_valid`,
  `string_at`, `value_at`).
- `duckdb_ext/<name>.mojo`: the entry point and exec callbacks. Your code goes here.
- `duckdb_ext/word_count.mojo`: an example kernel, `word_count(VARCHAR) -> BIGINT`.
- `duckdb_ext/capi/`: the headers of the installed DuckDB, fetched by commit
  (`scripts/fetch_duckdb_headers.sh`), and `capi_used.txt` plus the generated
  `capi_v2.mojo` (offsets, enums, struct layouts).
- `scripts/`: `gen_capi_v2.py`, `build_ext.sh` (downloads DuckDB's footer script
  from a pinned commit into `build/` and checks its SHA-256: that repository has no
  license yet, so it is not copied into projects), `run_mojo_tests.sh`,
  `run_pytest_sanitized.sh`.
- `tests/` (Mojo, fake vectors) and `python/tests/` (pytest: the loaded extension,
  and guards on the generated bindings).

### 2. Get the baseline green before changing anything

```sh
pixi run sh scripts/run_mojo_tests.sh
pixi run sh scripts/build_ext.sh <name> duckdb_ext/<name>.mojo
pixi run pytest -q python/tests
# the same under AddressSanitizer, then ThreadSanitizer (needs compiler-rt)
pixi run sh scripts/run_mojo_tests.sh address
pixi run sh scripts/build_ext.sh --sanitize address <name> duckdb_ext/<name>.mojo
pixi run sh scripts/run_pytest_sanitized.sh address <name> -q python/tests
pixi run sh scripts/build_ext.sh --sanitize thread <name> duckdb_ext/<name>.mojo
pixi run sh scripts/run_pytest_sanitized.sh thread <name> -q python/tests
```

If this fails, fix the environment first (see Troubleshooting); the template passes
as shipped. "Sanitizers" below suggests pixi tasks for these.

### 3. Add a scalar function, test-first

Keep the logic in a kernel that makes no DuckDB calls, so it is testable without
DuckDB. This is where most new Mojo gets written: have mojo-syntax loaded, and
compile after each change. The pattern, copied from `word_count.mojo`:

1. **Kernel tests first** (`tests/test_<fn>.mojo`, using `tests/fake_vectors.mojo`):
   flat, NULLs read through a selection vector, an all-zero selection (constant),
   more than 64 rows (validity words), and for strings both inline (up to 12 bytes)
   and pointer form (13 and up). For fixed-width input, build the values in a
   `List` and pass `values.unsafe_ptr().unsafe_bitcast[UInt8]()` as `data`.
   Run red.
2. **Kernel** in its own module: takes the view parts (`data`, `validity`, `sel`,
   `count`) and output pointers (results, result validity). For row `i`, read
   element `row_index(sel, i)`; the row is NULL if that element's validity bit is
   clear. Write result validity a whole 64-bit word at a time (see
   `word_count_vector`) so the mask never needs clearing. Pointer arguments are
   `ImmPointer[T, _]` or `MutPointer[T, _]`, nullable ones `Optional[ImmPointer[T, _]]`.
   Run green.
3. **DuckDB-level tests** in `python/tests/test_<name>.py`, before the callback
   exists: the registered signature, literals (including edge values), NULL,
   constant over many rows, a dictionary-encoded parquet column with a NULL in the
   dictionary, and a million rows from a stored table (its scan runs on several
   threads; a query straight over `range()` runs on one) compared with a Python
   oracle or a DuckDB built-in. Copy the existing tests; a kernel that ignores `sel`
   passes flat tests and fails only the dictionary one. DuckDB picks the vector shape
   itself, so a test that claims a shape asserts it with `vector_type(x)`, as the
   template's do (shapes by source: `references/vectors.md`). Where a Python oracle
   exists, a Hypothesis test over generated columns through each source finds what
   hand-picked cases miss; keep deterministic tests for the size boundaries, which
   Hypothesis rarely draws. Run red (function not found).
4. **Exec callback** in `<name>.mojo`, shaped exactly like `word_count_exec`:
   `api_slot()`, then `row_count`, `view(arg(info, k))` per argument, `result`,
   `data_mut(result).unsafe_bitcast[<result type>]()`, `validity_mut(result)`, call
   the kernel, and `report` any Error. It must be `abi("C")` and must not touch
   shared mutable state: DuckDB calls it concurrently from its worker threads.
5. **Register** it in the entry point with `register_scalar(...)`: a
   `List[Tuple[StaticString, Int32]]` of (parameter name, `LOGICAL_TYPE_ID_*`) pairs
   (write `StaticString("name")` inside the tuple), the return type id, and the
   callback assigned to a variable typed `ExecFn`. Rebuild; run everything green.
6. **Run the sanitized builds** (step 2's last five commands, or the `check` task
   below). The callback and kernel are unsafe code at a C boundary; a green plain run
   says little about out-of-bounds reads or races.

Element layouts for reading and writing are in `references/vectors.md` (fixed-width
types are plain arrays; VARCHAR is 16-byte entries).

### 4. Call a DuckDB API function that `api.mojo` does not wrap yet

1. Add the full name (`duckdb_v2_...`) to `duckdb_ext/capi_used.txt` and regenerate:
   `pixi run python scripts/gen_capi_v2.py --capi-dir duckdb_ext/capi --used duckdb_ext/capi_used.txt > duckdb_ext/capi_v2.mojo`.
2. Add an `Int` field to `Api`, fill it in `from_table` (`at(OFF_...)`) and add a `0`
   to `empty_api`.
3. Write the wrapper: read the declaration in `duckdb_ext/capi/duckdb_v2.h` and spell
   its C type exactly, using the mapping in `references/ffi-rules.md`. Pass `None` for
   optional `err` out-parameters. Wrap the return code in `check(...)`.
4. If the call is outside the verified list above, probe it first
   (`references/probes.md`).

### 5. Build, load, share

- Build: `scripts/build_ext.sh <name> <source.mojo>`. It runs `mojo build --emit
  shared-lib` and appends the 512-byte footer: ABI `C_STRUCT_UNSTABLE`, the exact
  DuckDB version (`v2.0.0`; a dev build's source id), and the platform string, all
  read from the installed duckdb. The result loads only into that DuckDB release (see
  "Rebuilding for each DuckDB release").
- Load: `duckdb.connect(config={'allow_unsigned_extensions': 'true'})` then
  `LOAD 'build/<name>.duckdb_extension'`. The extension is unsigned.
- The library links the Mojo runtime (`libKGENCompilerRTShared`,
  `libAsyncRTMojoBindings`) through an absolute rpath into the build environment.
  It works on the build machine; sharing it needs a plan for those libraries and a
  build per platform.

## Rebuilding for each DuckDB release

A V2 extension loads only into the exact DuckDB release it was built for, patch releases
included. DuckDB enforces this because the V2 API is not stable yet, and the reason is
real: 2.0.1 added 21 entries at the start of the function table, which moved every offset
after them. To move to a new release: bump the `duckdb` pin, then

```sh
pixi run sh <skill-dir>/scripts/fetch_duckdb_headers.sh duckdb_ext/capi
pixi run python scripts/gen_capi_v2.py --capi-dir duckdb_ext/capi --used duckdb_ext/capi_used.txt > duckdb_ext/capi_v2.mojo
pixi run check
```

DuckDB says it will mark the V2 API stable after testing it in the field; no date is
given. Until then the way to avoid rebuilds is DuckDB's older **v1 C API**, which is
stable. A probe extension (`BIGINT -> BIGINT`, built once in Mojo against v1.2.0 of that
API with a `C_STRUCT` footer) loaded unchanged into DuckDB
1.2.2, 1.4.5, 1.5.6, 2.0.0, 2.0.1 and a 2.1 development build, and gave right answers
over a million rows in each. Consider v1 when an extension must outlive DuckDB upgrades
or be shared. This skill has no template for it: the entry point (`<name>_init_c_api`),
function table and calls all differ, and NULLs, strings and vector shapes were not
probed.

## Sanitizers

Mojo's `unsafe_*` pointer operations are unchecked, and DuckDB calls the callback
from several threads at once. AddressSanitizer (ASan) reports out-of-bounds and
use-after-free accesses where they happen; ThreadSanitizer (TSan) reports
unsynchronised accesses from two threads. Both instrument only the Mojo code (DuckDB
and Python are not rebuilt), so a sanitized run costs about 2-2.5x, not the usual
5-15x. In a scaffolded extension, ASan catches a read one element past the result
buffer and TSan a racing write to the `_Global` slot, each failing its task within
seconds (the negative controls below).

Suggested pixi tasks (replace `<name>`):

```toml
[tasks]
test-mojo = "sh scripts/run_mojo_tests.sh"
test-mojo-asan = "sh scripts/run_mojo_tests.sh address"
build-ext = "sh scripts/build_ext.sh <name> duckdb_ext/<name>.mojo"
build-ext-asan = "sh scripts/build_ext.sh --sanitize address <name> duckdb_ext/<name>.mojo"
build-ext-tsan = "sh scripts/build_ext.sh --sanitize thread <name> duckdb_ext/<name>.mojo"
test-ext = { cmd = "pytest -q python/tests", depends-on = ["build-ext"] }
test-ext-asan = { cmd = "sh scripts/run_pytest_sanitized.sh address <name> -q python/tests", depends-on = ["build-ext-asan"] }
test-ext-tsan = { cmd = "sh scripts/run_pytest_sanitized.sh thread <name> -q python/tests", depends-on = ["build-ext-tsan"] }
check = { depends-on = ["test-mojo", "test-mojo-asan", "test-ext", "test-ext-asan", "test-ext-tsan"] }
```

What ASan can see in DuckDB's memory (measured on DuckDB 2.0.0):

| access | seen? |
|---|---|
| past a vector's capacity (2048 rows): result data, result validity (256 bytes), a dictionary's `sel` (8 KiB) and validity (sized to the dictionary), a CONSTANT vector's 16-byte entry | yes: each is its own allocation. Test a full 2048-row chunk, a constant and a small dictionary |
| past `count` but within capacity (any chunk shorter than 2048 rows) | no |
| past the end of a pointer-form string (13 bytes and up) | no: DuckDB's string heap is carved from large blocks. The Mojo kernel tests catch it, where each string is an exact-size buffer |
| past a CONSTANT vector's `sel` | no: it points at DuckDB's static `ConstantVector::ZERO_VECTOR` |
| a pointer to a local handed to C with an untracked origin (the stack-slot bug) | no: DuckDB reads it, uninstrumented, and the extension may still pass every test. `tests/test_c_pointers.mojo` catches it |

TSan sees a race only when DuckDB really runs the callback on two threads: scan a
stored table of a million rows (a row group per task). A query computed straight over
`range(n)` or a cross join with it runs on one thread, where TSan sees no race at all.

Traps the scripts handle:

- The sanitizer runtime comes from conda-forge's `compiler-rt` (upstream LLVM).
  Xcode's is Apple's build, without the `__asan_version_mismatch_check_v8` symbol
  Mojo's instrumentation references, and linking fails.
- The extension loads into uninstrumented Python, which needs the runtime preloaded
  (`DYLD_INSERT_LIBRARIES`), or it aborts with "Interceptors are not working". macOS
  strips `DYLD_*` variables through protected binaries (`/bin/sh`, `env`, the shell
  pixi starts), so `run_pytest_sanitized.sh` sets it on the Python command itself.
  Setting it before `pixi run` does nothing.
- pytest's default `--capture=fd` swallows the report when the process dies; the
  runner uses `--capture=sys`.
- `abort_on_error=0`: on macOS the sanitizers call `abort()` after a report by
  default. When the report comes from Python's own thread (DuckDB uses it as a worker
  too), the SIGABRT goes to Python's faulthandler and the process can hang with
  DuckDB's threads spinning. With the option set, ASan exits with 1 and TSan with 66.
- The tests load `$DUCKDB_EXTENSION` when the runner sets it and check, through dyld's
  list of loaded images, that this is the file mapped into the process: a sanitized
  run that quietly loaded the plain build would pass and check nothing.

**Negative controls.** After changing a build script, the runner or the preload,
plant a bug in a scratch copy (never the real tree) and check that the sanitized
tasks fail. An over-read must be volatile, or the optimizer deletes the unused load
(`std.benchmark.keep` does not prevent it). In the exec callback, after the kernel:

```mojo
# ASan: one element past the result buffer (capacity 2048)
_ = api[].data_mut(result).unsafe_bitcast[Int64]().unsafe_offset(2048).unsafe_load[volatile=True]()
# TSan: an unsynchronised read-modify-write of the shared Api slot
var p = api.unsafe_bitcast[Int]()
p.unsafe_store[volatile=True](p.unsafe_load[volatile=True]())
```

## The three rules at the C boundary (code in `references/ffi-rules.md`)

**1. C function types are `thin`: `def(A, B) abi("C") thin -> R`.** A C function
pointer is one machine address. A Mojo function type without `thin` describes a
closure, which may carry captured variables with its code, so it does not convert
("cannot implicitly convert ... thin"). `thin` means no captures, which is exactly a
C function pointer. Every DuckDB function called through the API table and every
callback handed to DuckDB uses such a type, and callbacks are module-level
`abi("C")` functions.

**2. Process-wide state lives in a named `_Global` slot.** DuckDB passes the API table
to the entry point at LOAD and frees it when LOAD returns; the exec callbacks run later
on worker threads and need its addresses. Mojo 1.3 has no module-level `var`, so
`init_api` copies the addresses into `std.ffi._Global[name, init]`, a slot the Mojo
runtime owns and finds by name. Name it uniquely per extension (the template uses
`<name>.duckdb_api_v2`): the slot belongs to the process, and two extensions loaded
together would otherwise share it. Write it once at LOAD; afterwards the callbacks only
read it, concurrently. `_Global` is private stdlib API and could change in a release.

**3. A pointer to a local names the local's origin.** An origin tells the compiler which
variable a pointer points into, and so how long that variable must live. Write the
pointer as `Pointer(to=x)` and put `origin_of(x)` in the C function type:

```mojo
var f = Handle()
as_fn[def(Handle, OutHandle[origin_of(f)], ErrSlot) abi("C") thin -> Code](self.get_factory)(
    context, Pointer(to=f), None
)
```

That keeps `f` alive until the call returns, and the compiler rejects a pointer to any
other local. With an untracked origin (`MutUnsafeUntrackedOrigin`) it may end the
local's life before the C call reads it and reuse its stack slot. DuckDB then reads
whatever the slot holds, which need not crash but gives wrong data, for example a
function registered under another string's name. Untracked origins are right only for
memory DuckDB owns: handles, vector data, its error slot. An origin covers the call and
no longer: if DuckDB keeps a pointer after the call returns, keep the value alive
yourself. Do not reach for `MutAnyOrigin`: it also keeps locals alive, but turns off
these checks, and Modular plans to remove it. `tests/test_c_pointers.mojo` guards this
rule; rerun it after every Mojo upgrade.

## Other rules that prevent crashes

- **Arguments are not flattened for you.** A view is FLAT, CONSTANT or DICTIONARY;
  honour `sel` and index validity through it. `OTHER` (FSST etc.) must be flattened
  first (`Api.view` does).
- **Strings and identifiers are passed by pointer** (`const duckdb_v2_str *`):
  `StrPtr` to a local `Str` tuple.
- **Types and functions come from a factory**: `api.factory(context)` (borrowed,
  never destroyed), then `create_type(factory, ...)` / `create_function(factory)`;
  register with `register(extension, f)`.
- **Do not mark a function INFALLIBLE** if its callback can report errors; DuckDB
  turns a reported error into an internal error for infallible functions.
- **If `get_api` returns NULL, return without touching the error slot**; DuckDB
  has already recorded why.

## Performance notes

Measured on a SimHash extension (Apple M1 Max, one thread, a million stored rows, Mojo
1.3, DuckDB 2.0.1): a query over two-character strings took 6 ns per row, hashing
included, and 15 ns over strings of about 13 characters. So the boundary is close to
free and the kernel decides speed. What mattered, in order: no heap allocation per
row (a per-string `List` cost more than all the arithmetic), compile-time parameters
so small loops unroll, SIMD where the operation has a native vector instruction.
DuckDB parallelises by row group (122,880 rows), so small tables run on one thread
whatever the thread setting. Benchmark compiled code (`mojo build`), with a warm-up,
best of several runs.

## Troubleshooting

| symptom | likely cause |
|---|---|
| `LOAD`: "did not initialize the C API struct" | entry point never called `get_api` (or crashed before) |
| `LOAD`: IO error / no entry point found | file stem and exported `<name>_init_c_api_v2` differ, or footer missing |
| `LOAD`: "the V2 C API has no stable surface yet" | footer ABI is `C_STRUCT`; build with the skill's `build_ext.sh` (`C_STRUCT_UNSTABLE`) |
| `LOAD`: "built specifically for DuckDB version 'X'" | built against another DuckDB than the one loading it; rebuild (and refetch headers) for this version |
| `AttributeError: Relations no longer have fetchone()` | DuckDB 2.0 Python: `duckdb.sql(...)` returns a relation; use `.fetchall()` (`con.execute(...).fetchone()` still works) |
| function registered under a garbage or wrong name | an argument pointer had an untracked origin; use `Pointer(to=x)` with `origin_of(x)` in the function type |
| crash inside a DuckDB call | wrong offset (stale `capi_v2.mojo`: rerun the generator; the freshness test catches it) or a C type that does not match the header |
| right values for flat input, wrong for parquet/joins | kernel ignores `sel`, or reads validity by row instead of through `sel` |
| NULLs leak into results or valid rows read NULL | result validity not written for every row; write whole words |
| "global variables are not supported" | module-level `var`; use `_Global` |
| "cannot implicitly convert ... thin" | missing `thin` in the function type |
| "value passed ... cannot be converted" in a call through a function value | indirect calls do no origin conversion: the function type must name the origin of the local being passed (`origin_of(x)`) |
| "no matching function" on `[("name", TYPE_ID)]` | a string literal inside a tuple needs `StaticString("name")` |
| query error "`<name>: duckdb_v2_... failed with code N`" | a wrapped DuckDB call returned an error; `N` is a `DUCKDB_V2_ERROR` value in `capi_v2.mojo` |
| "vector_get_view failed with code 2001" | an `OTHER` (FSST) vector reached `vector_get_view` unflattened; keep `Api.view`'s flatten |
| sanitized build: "Interceptors are not working" | the runtime is not preloaded into Python; run pytest through `run_pytest_sanitized.sh`, not with `DYLD_INSERT_LIBRARIES` set in front of `pixi run` |
| sanitized build: link error naming `__asan_version_mismatch_check_v8` | linked against Xcode's runtime; use `compiler-rt` from conda-forge (`build_ext.sh` does) |
| sanitized pytest dies with only "Fatal Python error: Aborted" | fd capture swallowed the report; use `--capture=sys` (the runner does) |
| sanitized pytest hangs at full CPU after a report | `abort()` from Python's thread; set `abort_on_error=0` (the runner does) |
| `test_loads_the_extension_at_extension_path` fails | the run loaded another file than `$DUCKDB_EXTENSION`; build the sanitized extension first |

## Reference files

- `references/ffi-rules.md`: Mojo 1.3 spellings for C interop, the C-to-Mojo type
  mapping for writing wrappers, and why each rule exists. Read before writing a wrapper.
- `references/vectors.md`: vector kinds, element layouts per type, validity and
  selection, writing results, and the unverified recipe for VARCHAR results.
- `references/probes.md`: how to verify an API or behaviour this skill has not
  verified, with the probes that established the current setup.

# Probing what is not verified yet

A wrong assumption at the C boundary crashes DuckDB or silently corrupts results, so
new territory (a new API call, a new function kind, a new type, a new platform) gets
a probe before real code builds on it.

## How to probe

1. **Throwaway extension**: a separate directory (or `probes/`), scaffolded or copied
   from the template, with a distinct extension name so its `_Global` slot does not
   collide. Keep it tiny: one function that exercises exactly the unknown.
2. **Make the result observable from SQL**: a function returning a known constant
   (`SELECT probe() = 42`), a registered name you can query in `duckdb_functions()`,
   or a value computed both in Mojo and by a DuckDB built-in.
3. **Instrument temporarily**: `print(...)` from the callback shows up in the Python
   process's stdout. To check which vector shape a query hands the function, no
   instrumentation is needed: `vector_type(x)` in SQL reports it.
4. **Read DuckDB's implementation, not just the header**, when behaviour matters:
   `src/main/capi/v2/*.cpp` at the vendored commit (the commit is in
   `duckdb_ext/capi/SOURCE.md`). Two facts in this skill come from there: `get_api`
   returns a pointer into load state that dies when LOAD returns, and a callback
   error on an INFALLIBLE function becomes an internal error.
5. **Record the outcome**: what compiled, what the SQL returned, what spelling the
   compiler forced. Add it to the project's notes and, if general, to this skill.
6. **Stop and ask** before falling back to a C shim if a probe cannot be made to work;
   the point of this setup is that no C is needed.

## The probes behind this skill (passed on DuckDB 2.0.0 unless noted)

| probe | question | observable |
|---|---|---|
| entry point | can Mojo export `<name>_init_c_api_v2` and call `get_api` through a struct field? | LOAD succeeds; `duckdb_extensions()` shows it loaded |
| global | can the table address survive between the entry point and later calls? | module `var` rejected; `_Global` read back the value from a second export |
| callback | can DuckDB call a Mojo `abi("C")` exec callback? | `SELECT probe_answer()` = 42, also over 1M rows on all threads |
| error reporting | does `report` (`error_info_set_code` + `set_text` by pointer) from a callback surface as a SQL error? | `always_fails(VARCHAR)` raised `InvalidInputException` with the exact text, non-ASCII included, on 1 row and on 100k rows across threads; the connection kept working |
| origins | does naming a local's own origin in the C function type keep it alive, without AnyOrigin? | two locals passed to an `abi("C")` function at `-O3` (Mojo 1.3): right values with `origin_of(x)`, garbage with an untracked origin; now `tests/test_c_pointers.mojo` |
| v1 API | does an extension built on DuckDB's stable v1 C API load into several releases? | one `C_STRUCT` build loaded into DuckDB 1.2.2, 1.4.5, 1.5.6, 2.0.0, 2.0.1 and a 2.1 development build. The v1 table also dies when LOAD returns: keeping its address crashed 1.x |
| FSST inputs | what produces FSST vectors in 2.x, and does the `vector_flatten` path work? | from DuckDB's source: only the older `fsst` compression, on pre-v1.3.0 storage, read with `enable_fsst_vectors`. A probe build that raised on OTHER received them; with the flatten, results matched the oracle (recipe in `vectors.md`) |

## Candidate probes for unverified areas

- **VARCHAR results**: `my_upper(VARCHAR) -> VARCHAR` against DuckDB's `upper`, via
  `vector_get_arena` + `arena_allocate` (recipe in `vectors.md`).
- **Two or more arguments**: `add(BIGINT, BIGINT) -> BIGINT` with NULLs in either
  argument and one constant argument.
- **Bind callback / constant arguments**: `scalar_function_set_bind_callback`, then
  `function_bind_get_arg_value` (shared by all function kinds since 2.0.0) to read a
  constant parameter once per query.
- **Table function**: `table_function_create(factory, ...)` and
  `extension_register_table_function`; start with a function that emits a fixed
  range of integers.
- **Aggregate**: `aggregate_function_create(factory, ...)` with a sum; needs state
  create/update/combine/finalize callbacks.
- **Named parameters**: `add_param(..., kind=FUNCTION_PARAMETER_KIND_STANDARD)` or
  `NAMED_ONLY`, then call with `f(x := ...)`; new in 2.0.0, not run.
- **Linux x86-64**: rebuild, rerun every test; the footer platform string changes per
  platform, and the Mojo runtime libraries need a plan (see SKILL.md, step 5). The
  sanitizer scripts are macOS-only: Linux needs the runtimes' Linux names and
  `LD_PRELOAD` in place of `DYLD_INSERT_LIBRARIES`, and `loaded_images()` in the
  template's tests reads dyld's list (on Linux, `/proc/self/maps`).

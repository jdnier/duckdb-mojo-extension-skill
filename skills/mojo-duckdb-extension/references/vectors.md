# DuckDB vectors from Mojo (v2 C API)

## Contents
1. Vector kinds and views
2. Element layouts by type
3. Validity and selection
4. Writing fixed-width results
5. Writing VARCHAR results (unverified recipe)
6. Row count, constants, threads

## 1. Vector kinds and views

DuckDB passes data in chunks of up to 2048 rows. `vector_get_vector_type` reports:

| kind | meaning | view |
|---|---|---|
| FLAT (1) | one element per row | `sel` NULL |
| CONSTANT (2) | one element stands for every row | `sel` all zeros |
| DICTIONARY (3) | distinct elements + per-row indices | `sel` = indices into `data` |
| OTHER (0) | FSST, SEQUENCE, SHREDDED | `vector_get_view` rejects it; `vector_flatten` first |

In the v2 API **inputs are not flattened before the callback**. `vector_get_view`
fills `{data, validity, sel, count}` with borrowed pointers into DuckDB's memory,
valid for the callback. Reading a DICTIONARY view may flatten its child in place;
that is DuckDB's documented side effect, not a problem.

DuckDB picks the shape; `vector_type(x)` in SQL reports the one a function receives,
so a test that claims a shape should assert it. Measured on 2.0.0 (VARCHAR, in the
a SimHash extension built with this skill):

| source | shape the function receives |
|---|---|
| an Arrow table or a pandas DataFrame | FLAT |
| `unnest` of a list | DICTIONARY at any size; a list of only NULLs is one CONSTANT NULL |
| a stored table before `CHECKPOINT` | FLAT |
| a checkpointed table (`DICT_FSST`, the default) | DICTIONARY for full 2048-row chunks, CONSTANT for a chunk of only NULLs, FLAT for a shorter tail |
| a parquet column of few values | DICTIONARY at 64 rows and more, FLAT at 1 and 3 (sizes between not checked) |
| a parameter in a `LATERAL` subquery over `range(n)` | FLAT up to 64 rows, CONSTANT from 65 (a short last chunk is FLAT) |
| a one-row subquery cross-joined with `range(n)` | FLAT at 10 rows, CONSTANT at 100 and more |
| a literal argument, `f('abc')` | folded into one call at plan time |

**FSST (OTHER) vectors** come only from the older `fsst` compression, which 2.0 uses
only for files in a storage format before v1.3.0: a file written by DuckDB 1.2 or
earlier, or one attached with `STORAGE_VERSION 'v1.2.0'`. On newer storage
`force_compression = 'fsst'` silently falls back to `Uncompressed`, and `DICT_FSST`
never scans as FSST. The scan emits FSST vectors only with `SET enable_fsst_vectors =
true` (default false), for a column without NULLs, and for chunks that lie inside one
segment (a chunk crossing a segment boundary scans FLAT; segment sizes vary between
writes of the same rows). A recipe that produced them:

```python
con.execute(f"ATTACH '{path}' AS old (STORAGE_VERSION 'v1.2.0')")
con.execute("SET force_compression = 'fsst'")
con.execute(
    'CREATE TABLE old.t AS SELECT * FROM unnest(?) WITH ORDINALITY u(c, i)', [rows]
)
con.execute('CHECKPOINT old')
con.execute('RESET force_compression')
con.execute('DETACH old')
con.execute(f"ATTACH '{path}' AS old (READ_ONLY)")
con.execute('SET enable_fsst_vectors = true')
# SELECT vector_type(c), f(c) FROM old.t ORDER BY i: FSST_VECTOR for 4097 short names
```

The C API reports them as OTHER, and `vector_get_view` fails on them with error code
2001; `Api.view` calls `vector_flatten` first. The flatten is in place and does not
change what other expressions in the same projection see.

## 2. Element layouts by type

| logical type | element in `data` | status |
|---|---|---|
| VARCHAR, BLOB | 16-byte entry (below) | verified (VARCHAR) |
| BIGINT | `Int64` | verified as a result |
| UBIGINT | `UInt64` | verified as input and result |
| TINYINT/SMALLINT/INTEGER | `Int8`/`Int16`/`Int32` | expected; not run |
| UTINYINT/USMALLINT/UINTEGER | `UInt8`/`UInt16`/`UInt32` | expected; not run |
| FLOAT/DOUBLE | `Float32`/`Float64` | expected; not run |
| BOOLEAN | 1 byte | expected; not run |
| HUGEINT/UHUGEINT | `{lower: UInt64, upper: Int64/UInt64}` | header struct; not run |
| DECIMAL, ENUM | typed leaf arrays whose width follows the type (header, `vector_get_view` docs) | not run |
| LIST/MAP, STRUCT/ARRAY/UNION | list entries / children | not run |

String entry (`duckdb_v2_bytes`, 16 bytes; offsets in `capi_v2.mojo` as `BYTES_*`):
a `UInt32` length at 0; if length <= 12 the bytes follow inline at offset 4; else a
4-byte prefix at 4 and an 8-byte pointer at 8. `vectors.string_at` implements this.

## 3. Validity and selection

- Row `i` reads element `idx = sel[i]` (or `i` when `sel` is NULL).
- The row is NULL when bit `idx % 64` of word `idx / 64` of `validity` is clear.
  `validity` is NULL when every element is valid. **Index validity by `idx`, not
  `i`**: in a DICTIONARY vector the NULL is an element of the dictionary.
- DuckDB's default NULL handling ("NULL in, NULL out") does not stop NULL rows from
  reaching the callback in a vectorised chunk; the kernel must handle them.
- With several arguments, each has its own view; a row is NULL if any argument's
  element is NULL (for default NULL handling). Several arguments are not yet verified.

## 4. Writing fixed-width results

The result vector (`exec_get_result`) is FLAT. `vector_get_data_mutable` gives its
element array (bitcast to the result type); `vector_flat_get_validity_mutable` gives
its validity words, allocating them on first use. Write every row's value and every
row's validity bit; writing whole 64-bit words per 64 rows (see the example kernel)
avoids stale bits when DuckDB reuses the vector. Write exactly `row_count` rows.

## 5. Writing VARCHAR results (unverified recipe)

Not built or tested. From the header, the steps would be:

1. `vector_get_arena(result, &arena, err)`: the string arena of the result vector
   (allocated on first use; borrowed, never destroyed).
2. For each string longer than 12 bytes: `arena_allocate(arena, len, &ptr, err)`,
   copy the bytes, and write a 16-byte entry with length, 4-byte prefix and `ptr`.
   Strings of 12 bytes or fewer go inline in the entry, zero-padded.
3. The bytes must be valid UTF-8 for VARCHAR (`validate_utf8` exists).

Probe this in a throwaway extension (a function returning `upper(text)` compared
with DuckDB's `upper`, inline and pointer lengths, NULLs, 1M rows) before relying on it.

## 6. Row count, constants, threads

- `exec_get_row_count` is the number of rows to write. With all-constant arguments
  the function may be invoked for a single row and the engine expands the result.
- The exec callback runs on any of DuckDB's worker threads, concurrently. Keep it
  free of shared mutable state. DuckDB parallelises by row group (122,880 rows), so
  small tables use one thread, and so does a query computed straight from `range(n)`
  or a cross join with it. A test meant to run the callback concurrently (for
  ThreadSanitizer) scans a stored table of a million rows.

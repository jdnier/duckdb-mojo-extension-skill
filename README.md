# duckdb-mojo-extension-skill

An agent skill for writing native DuckDB extensions in [Mojo](https://www.modular.com/mojo),
with no C, C++ or Python between SQL and your code.

You describe a function (say, a slow Python UDF you want to replace), and the agent
scaffolds a working extension, adds your function test-first, and builds a
`.duckdb_extension` file that DuckDB loads with `LOAD`. DuckDB then calls your Mojo code
directly, on all of its worker threads, and the code reads DuckDB's column vectors in
place. The boundary is cheap: in a SimHash extension built this way (a separate project,
not published), a query over a million two-character strings took 6 ns per row on one
thread of an M1 Max, the hashing included.

The skill is `skills/mojo-duckdb-extension/`. `SKILL.md` is what an agent reads, and
`references/` holds the details it loads when needed. The scripts and template work
without an agent too.

## How it creates an extension

A DuckDB 2.x extension is a shared library exporting `<name>_init_c_api_v2`. DuckDB calls
that entry point with a table of about 640 C function pointers, and every call the
extension makes into DuckDB goes through that table. Mojo can do all of this itself: it
exports C entry points, calls C function pointers, and hands DuckDB a Mojo function as a
callback. The skill sets it up in five parts:

1. **Bindings generated from DuckDB's own headers.** `scaffold.sh` fetches the C API
   headers for the exact DuckDB release installed, and `gen_capi_v2.py` generates
   `capi_v2.mojo`: the byte offset of each function the extension uses, plus enums and
   struct layouts. No offset is counted by hand, and a test fails if the generated file
   is stale.
2. **Entry point.** The exported function copies the addresses it needs out of the
   table, which DuckDB frees once `LOAD` returns, into a process-wide slot named for the
   extension.
3. **Registration.** Each scalar function is registered with its parameter types,
   return type, and a Mojo exec callback.
4. **Exec callback.** DuckDB calls it once per chunk of up to 2048 rows. It gets a view
   of each argument (data, validity mask, selection vector, row count), passes those to
   a *kernel* (the computation itself, kept apart from this plumbing; see
   [What "kernel" means here](docs/kernels.md)), and writes results and NULLs into
   DuckDB's result vector. Arguments arrive FLAT, CONSTANT or DICTIONARY, and the
   kernel honors all three. FSST-compressed vectors are flattened first.
5. **Build.** `mojo build --emit shared-lib`, then DuckDB's 512-byte metadata footer:
   the ABI, the exact DuckDB version and the platform.

A scaffolded project looks like this:

```
duckdb_ext/
  api.mojo           C types, the Api wrapper (one method per DuckDB call), registration
  vectors.mojo       pure helpers for reading vector views
  <name>.mojo        entry point and exec callbacks: your code goes here
  word_count.mojo    an example kernel, word_count(VARCHAR) -> BIGINT
  capi/, capi_used.txt, capi_v2.mojo   headers and the generated bindings
scripts/             build_ext.sh, gen_capi_v2.py, run_mojo_tests.sh, run_pytest_sanitized.sh
tests/               Mojo tests of the kernels over fake vectors
python/tests/        pytest: the loaded extension, and the generated bindings
```

## The approach

- **Kernels apart from the boundary.** A kernel takes raw pointers and a row count, and
  makes no DuckDB calls, so it is tested over fake vectors without DuckDB. The exec
  callback stays a few lines of glue.
- **One typed wrapper per DuckDB call.** Each method of `Api` spells the C signature
  from the header exactly and checks the return code. Errors reach SQL as ordinary
  exceptions, not crashes.
- **Rules for the C boundary**, each preventing a crash or a silent wrong answer. The
  three that matter most are below; `SKILL.md` lists the rest, and
  `references/ffi-rules.md` gives the code for each.
- **Probe before building on anything unverified.** Unverified capabilities are marked
  as such, and `references/probes.md` shows how to test one in a throwaway extension.
- **Test-first workflow** for each new function: kernel tests, the kernel, SQL tests,
  then the callback and registration.

## Three rules at the C boundary

Mojo can talk to C without any C, but three of its rules are easy to get wrong and
fail badly when broken: one at compile time, one at load time, and one silently.

**C function pointers are `thin` functions.** A C function pointer is one machine
address. A Mojo function type written `def(A, B) -> R` describes a closure, which may
carry captured variables along with its code, so it is not one address and does not
convert to a C function pointer. Adding `thin` declares a function with no captures:
`def(A, B) abi("C") thin -> R` is exactly a C function pointer. That is the type of
every entry in DuckDB's API table that the extension calls, and of every callback it
hands DuckDB. The exec callbacks are plain module-level `abi("C")` functions for the
same reason. Leave out `thin` and the compiler refuses the conversion ("cannot
implicitly convert ... thin").

**Process-wide state goes in a named `_Global` slot.** DuckDB passes the API table to
the entry point once, at `LOAD`, and frees it when `LOAD` returns. The exec callbacks
run later, on DuckDB's worker threads, and need those addresses. Mojo 1.3 has no
module-level variables ("global variables are not supported"), so the entry point
copies the addresses into `std.ffi._Global[name, init]`, a slot the Mojo runtime owns
and finds by name. Two consequences:
- The name must be unique to the extension (the template uses
  `<name>.duckdb_api_v2`). The slot belongs to the process, so two extensions loaded
  into one DuckDB would otherwise share one slot.
- The slot is written once, at `LOAD`, and only read afterwards: the callbacks read it
  concurrently from every thread. `_Global` is private standard-library API (the
  underscore), so a Mojo release could change it.

**A pointer to a local names the local's origin.** A Mojo pointer's *origin* tells the
compiler which variable it points into, so the compiler knows how long that variable
must stay alive. The template passes `Pointer(to=x)` and writes `origin_of(x)` into the C
function's type, which keeps `x` alive until the call returns; a pointer to the wrong
local does not compile. An *untracked* origin says the pointer is tied to nothing, and
the compiler may then end a local variable's life at its last tracked use, before the C
call that reads it through the pointer, and reuse its stack slot for something else.
DuckDB reads whatever is in the slot by then. It may not crash; it gets wrong data, such
as a function registered under the name of a different string. Untracked origins are
right only for memory that DuckDB owns. (Older Mojo code uses `MutAnyOrigin` here. It
keeps locals alive too, but switches off the compiler's checks, and Modular plans to
remove it.)

## Testing guards

| guard | what it catches |
|---|---|
| Kernel tests over fake vectors: flat, selection vectors, constants, more than 64 rows, inline and pointer-form strings | logic errors; reading validity by row instead of through the selection |
| A test that passes two locals to a C function | a pointer that does not keep its variable alive, including after a Mojo upgrade |
| Tests of the generated bindings | offsets stale after a DuckDB bump; struct layouts that don't match the header |
| SQL tests through each vector shape. DuckDB picks the shape, so each test asserts with `vector_type()` the shape it claims | a kernel that ignores the selection vector; a test that never reaches the shape it was written for |
| A million rows scanned from a stored table | errors that show only across chunks, validity words or DuckDB's threads |
| AddressSanitizer builds of the kernel tests and the extension | reads and writes past DuckDB's buffers, use after free |
| ThreadSanitizer build of the extension | data races in callbacks and shared state |
| A check that a sanitized run loaded the sanitized file | a "sanitized" run that silently tested the plain build |
| `pixi run check` | runs all of the above in one command |

Sanitizers instrument only the Mojo code: DuckDB and Python are not rebuilt, so a
sanitized run takes about 2-2.5x as long as a plain one. `SKILL.md` also says what ASan
can and cannot see in DuckDB's memory, and how to plant a bug to confirm each sanitizer
task still catches one.

## Requirements and status

- macOS on Apple silicon. The Linux build is not done yet; the sanitizer scripts are
  macOS-specific.
- Mojo 1.3 and [pixi](https://pixi.sh). The sanitizer runtimes come from conda-forge's
  `compiler-rt`.
- For an agent, Modular's `mojo-syntax` skill. The template and scripts work without
  it, but your kernels are new Mojo code, and models write outdated Mojo from memory:
  old imports, removed keywords, renamed pointer types. `mojo-syntax` corrects that.
  It targets the newest Mojo, and this skill Mojo 1.3. Where they disagree, this
  skill's template and `references/ffi-rules.md` win, and compiling settles it.
- DuckDB 2.0.1, pinned exactly. DuckDB's V2 C API has no stable surface yet, so an
  extension loads only into the DuckDB release it was built for: rebuild after every
  DuckDB upgrade, patch releases included. DuckDB's older v1 C API is stable and avoids
  this, but this skill does not cover it; `SKILL.md`, "Rebuilding for each DuckDB
  release", compares the two.
- Verified: scalar functions with VARCHAR or fixed-width input and fixed-width output,
  every vector shape, NULLs, all threads, errors reported to SQL, and FSST inputs.
  Not verified yet: string results, several parameters, table functions, aggregates
  and bind callbacks. `SKILL.md` has the full table.
- A built extension links the Mojo runtime through an absolute path into the build
  environment. It works on the machine that built it; sharing it needs a plan for
  those libraries.

## Install

Install Modular's [Mojo skills](https://mojolang.org/docs/tools/skills/), which include
`mojo-syntax`, then this one (`npx` comes with [Node.js](https://nodejs.org)):

```sh
npx skills add modular/skills -g
npx skills add jdnier/duckdb-mojo-extension-skill -g
```

`-g` installs for all your projects, into `~/.agents/skills`, the directory agents share.
Claude Code reads only its own directory, so select it when the installer asks which
agents to install for, and it adds the link. `npx skills update -g` fetches newer
versions later.

To work from a clone instead:

```sh
git clone https://github.com/jdnier/duckdb-mojo-extension-skill
mkdir -p ~/.agents/skills
ln -s "$PWD/duckdb-mojo-extension-skill/skills/mojo-duckdb-extension" ~/.agents/skills/
```

## Use

Ask your agent, for example "write a DuckDB extension in Mojo that computes X" or "make
this DuckDB UDF native". By hand, `SKILL.md` has the `pixi.toml` to start from and the
commands: scaffold, run the tests, build, and run the tests again under ASan and TSan.

## Developing the skill

```sh
pixi run test   # scaffold an extension as SKILL.md describes, run its checks, plant bugs
pixi run lint
```

`pixi run test` creates a project in a temporary directory from the `pixi.toml` snippets
in `SKILL.md`, scaffolds it, and runs its `check` task. It then plants the two bugs from
`SKILL.md`'s negative controls and expects the ASan and TSan tasks to fail. It takes
about a minute, plus the first install of Mojo and DuckDB into that project.
`pixi run pytest tests/test_scripts.py` runs only the fast tests of the shell scripts.

## Related

[duckdb.mojo](https://github.com/sbrunk/duckdb.mojo) is a Mojo library for DuckDB:
queries, UDFs and extensions, also on the V2 C API. Use it for a maintained dependency
with a higher-level API; use this skill for a small extension whose boundary code lives
in your project and is tested there.

## Third-party code

- DuckDB's C API headers (MIT) are downloaded into each new project at scaffold time,
  from the commit of the installed DuckDB release.
- DuckDB's footer script, `append_extension_metadata.py` from
  [duckdb/extension-ci-tools](https://github.com/duckdb/extension-ci-tools), is
  downloaded by `build_ext.sh` from a pinned commit and checked against its SHA-256. It
  is not included here: that repository has no license yet
  ([#454](https://github.com/duckdb/extension-ci-tools/issues/454)).

## License

MIT; see `LICENSE`.

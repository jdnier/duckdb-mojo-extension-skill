# What "kernel" means here

The README and `SKILL.md` mention *kernels*. The word is common in GPU programming and
rarely explained, so here is what it means and why this skill is organized around it.

A **kernel** is the small, hot function that does the actual computation over a batch of
data, kept apart from the code that gets the data in and the results out. The term comes
from numerical computing ("compute kernel"): the kernel is the core, everything around
it is plumbing.

## You already use kernels in Python

`np.add(a, b)` is a Python call, but the work happens in a tight C loop inside NumPy that
adds one array element after another. That loop is the kernel. The Python layer checks
types, allocates the output array and calls it; this is all plumbing.

The difference between `df.apply(f)` and a vectorized pandas operation is the same. With
`apply`, Python calls `f` once per value. A vectorized operation calls one kernel per
column, and the kernel loops over every value itself. The per-call overhead is paid once
per column instead of once per value, which is most of why vectorized code is fast.

## Kernels in a DuckDB extension

DuckDB is vectorized in the same way. It does not call an extension's function once per
row; it calls it once per chunk of up to 2048 rows. This skill splits that call in two:

- **The exec callback** is the plumbing. It asks DuckDB for the row count and a view of
  each argument, gets the result vector, calls the kernel, and reports any error back to
  SQL. It is a few lines, all DuckDB API calls.
- **The kernel** is the computation. The template's example, in
  [`word_count.mojo`](../skills/mojo-duckdb-extension/assets/template/duckdb_ext/word_count.mojo):

  ```mojo
  def word_count_vector(
      data, validity, sel, count,     # the input strings, which are NULL, the row count
      results, results_validity,      # where to write the answers and the NULLs
  ): ...
  ```

  It gets plain pointers and a row count, loops over the rows, counts words and writes
  answers. It never calls DuckDB.

The split pays off in four ways:

- **Testing without DuckDB.** The kernel sees only pointers, so its tests hand it "fake
  vectors": ordinary buffers laid out the way DuckDB lays out its own. Every vector
  shape, NULL pattern and string length can be tested in milliseconds, with no database
  involved.
- **Measuring speed.** The kernel can be timed alone, apart from the plumbing. The
  plumbing costs little: in a SimHash extension built this way, a whole query over
  two-character strings took 6 ns per row, hashing included, and 15 ns per row over
  strings of about 13 characters. The kernel decides how fast the extension is.
- **Containing the unsafe code.** Raw pointer reads, where an out-of-bounds bug would
  live, sit in the kernel. That is where AddressSanitizer's attention goes, including
  tests with exact-size buffers that catch over-reads DuckDB's own memory layout would
  hide.
- **Knowing where your code goes.** Adding a function to an extension mostly means
  writing a new kernel; the callback is copied from the template.

## Kernels on a GPU

The same split exists on a GPU, with one difference: the kernel runs on thousands of
threads at once, each handling one item of the data.

- **The host code** runs on the CPU and is the plumbing. It allocates GPU memory, copies
  the data over, *launches* the kernel with a number of threads, and copies the results
  back.
- **The kernel** is written once, as if it handled a single item. Each thread works out
  which item is its own from its thread and block numbers:

  ```mojo
  def add_one_kernel(data: ..., n: Int64):
      var i = block_idx.x * block_dim.x + thread_idx.x   # "which item am I?"
      if i < n:
          data[i] += 1
  ```

  The host launches it with at least `n` threads, and they all run that body together.

A CPU kernel is a function containing a loop over the rows. A GPU kernel is the *body*
of that loop, and the GPU runs every pass of it at the same time.

## Other meanings

"Kernel" also names unrelated things, which is part of why it is confusing:

- the **operating-system kernel**, the core of macOS or Linux;
- a **Jupyter kernel**, the process that runs a notebook's code;
- a **convolution kernel**, the small grid of weights in an image filter or a
  convolutional neural network;
- **kernel methods** in machine learning, such as kernel SVMs.

None of those is meant here. In this repository, a kernel is the inner computation,
apart from the plumbing.

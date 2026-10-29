"""Example kernel: word_count(VARCHAR) -> BIGINT over a DuckDB string view.

Replace with your own function; keep the shape. The kernel takes the view's raw
parts plus output pointers and makes no DuckDB calls, so tests can drive it with
vectors built in a List (tests/test_word_count.mojo).
"""

from duckdb_ext.vectors import is_valid, row_index, string_at


@always_inline
def is_space(b: UInt8) -> Bool:
    """ASCII whitespace, as Python's bytes.split() sees it."""
    return b == 0x20 or (b >= 0x09 and b <= 0x0D)


def count_words(text: Span[UInt8, _]) -> Int64:
    """Runs of non-whitespace bytes: len(text.split()) for Python bytes."""
    var words: Int64 = 0
    var in_word = False
    for b in text:
        if is_space(b):
            in_word = False
        elif not in_word:
            in_word = True
            words += 1
    return words


def word_count_vector(
    data: Pointer[UInt8, ImmutAnyOrigin],
    validity: OptionalPointer[UInt64, ImmutAnyOrigin],
    sel: OptionalPointer[UInt32, ImmutAnyOrigin],
    count: Int,
    results: Pointer[Int64, MutAnyOrigin],
    results_validity: Pointer[UInt64, MutAnyOrigin],
):
    """Count words in each of `count` rows; NULL in, NULL out.

    The result validity is written a whole 64-bit word at a time, so it needs
    no clearing even when DuckDB reuses the result vector.
    """
    var word: UInt64 = 0
    for i in range(count):
        var idx = row_index(sel, i)
        var bit = UInt64(i % 64)
        if is_valid(validity, idx):
            results.unsafe_offset(i)[] = count_words(string_at(data, idx))
            word |= UInt64(1) << bit
        else:
            results.unsafe_offset(i)[] = 0
        if bit == 63 or i == count - 1:
            results_validity.unsafe_offset(i // 64)[] = word
            word = 0

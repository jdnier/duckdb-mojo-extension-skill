"""Tests for the example kernel, duckdb_ext.word_count, against fake vectors."""

from std.testing import assert_equal, TestSuite

from duckdb_ext.word_count import count_words, word_count_vector
from tests.fake_vectors import add_inline, add_pointer, imm, mut_ptr, optional


def run(entries: List[UInt8], validity: List[UInt64], sel: List[UInt32], count: Int) -> Tuple[List[Int64], List[UInt64]]:
    var results = List[Int64](length=count, fill=-1)
    var results_validity = List[UInt64](length=(count + 63) // 64, fill=0)
    word_count_vector(
        imm(entries.unsafe_ptr()),
        optional(validity),
        optional(sel),
        count,
        mut_ptr(results.unsafe_ptr()),
        mut_ptr(results_validity.unsafe_ptr()),
    )
    return (results^, results_validity^)


def test_count_words() raises:
    assert_equal(count_words(String("").as_bytes()), 0)
    assert_equal(count_words(String("  \t\n").as_bytes()), 0)
    assert_equal(count_words(String(" hello  big\tworld\n").as_bytes()), 3)


def test_flat_vector_with_inline_and_pointer_strings() raises:
    var long_text = String("the quick brown fox")
    var entries = List[UInt8]()
    add_inline(entries, "one two")
    add_pointer(entries, long_text)
    var got = run(entries, List[UInt64](), List[UInt32](), 2)
    assert_equal(got[0][0], 2)
    assert_equal(got[0][1], 4)
    assert_equal(got[1][0] & 0b11, UInt64(0b11))
    _ = long_text^


def test_nulls_are_read_through_the_selection() raises:
    # Dictionary [a b, NULL, c]; rows read elements 1, 2, 0, 1.
    var entries = List[UInt8]()
    add_inline(entries, "a b")
    add_inline(entries, "")
    add_inline(entries, "c")
    var validity: List[UInt64] = [0b101]
    var sel: List[UInt32] = [1, 2, 0, 1]
    var got = run(entries, validity, sel, 4)
    assert_equal(got[1][0] & 0b1111, UInt64(0b0110))
    assert_equal(got[0][1], 1)
    assert_equal(got[0][2], 2)


def test_constant_vector_is_all_zero_selection() raises:
    var entries = List[UInt8]()
    add_inline(entries, "x y z")
    var sel: List[UInt32] = [0, 0, 0]
    var got = run(entries, List[UInt64](), sel, 3)
    for i in range(3):
        assert_equal(got[0][i], 3)


def test_validity_words_span_more_than_64_rows() raises:
    var entries = List[UInt8]()
    var validity: List[UInt64] = [0, 0, 0]
    for i in range(130):
        add_inline(entries, "w " * (i % 5))
        if i % 3 != 0:
            validity[i // 64] |= UInt64(1) << UInt64(i % 64)
    var got = run(entries, validity, List[UInt32](), 130)
    for i in range(130):
        var valid = (got[1][i // 64] >> UInt64(i % 64)) & 1 == 1
        assert_equal(valid, i % 3 != 0)
        if valid:
            assert_equal(got[0][i], Int64(i % 5))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()

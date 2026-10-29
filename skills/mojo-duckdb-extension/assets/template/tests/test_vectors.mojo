"""Tests for duckdb_ext.vectors against fake vectors."""

from std.testing import assert_equal, assert_false, assert_true, TestSuite

from duckdb_ext.vectors import is_valid, row_index, string_at, value_at
from tests.fake_vectors import add_inline, add_pointer, imm, optional


def test_row_index_without_selection_is_identity() raises:
    assert_equal(row_index(optional(List[UInt32]()), 5), 5)


def test_row_index_follows_selection() raises:
    var sel: List[UInt32] = [2, 0, 2]
    assert_equal(row_index(optional(sel), 0), 2)
    assert_equal(row_index(optional(sel), 1), 0)


def test_no_validity_means_valid() raises:
    assert_true(is_valid(optional(List[UInt64]()), 100))


def test_validity_bits_across_words() raises:
    var validity: List[UInt64] = [0b101, UInt64(1) << 3]
    assert_true(is_valid(optional(validity), 0))
    assert_false(is_valid(optional(validity), 1))
    assert_true(is_valid(optional(validity), 67))
    assert_false(is_valid(optional(validity), 66))


def test_string_inline_up_to_12_bytes() raises:
    var entries = List[UInt8]()
    add_inline(entries, "")
    add_inline(entries, "abcdefghijkl")
    assert_equal(len(string_at(imm(entries.unsafe_ptr()), 0)), 0)
    assert_equal(String(unsafe_from_utf8=string_at(imm(entries.unsafe_ptr()), 1)), "abcdefghijkl")


def test_string_pointer_form_from_13_bytes() raises:
    var text = String("abcdefghijklm")
    var entries = List[UInt8]()
    add_pointer(entries, text)
    assert_equal(String(unsafe_from_utf8=string_at(imm(entries.unsafe_ptr()), 0)), text)
    _ = text^  # the entry points into text's buffer


def test_fixed_width_values() raises:
    var values: List[Int64] = [7, -3, 1 << 40]
    var data = imm(values.unsafe_ptr()).unsafe_bitcast[UInt8]()
    assert_equal(value_at[DType.int64](data, 1), -3)
    assert_equal(value_at[DType.int64](data, 2), 1 << 40)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()

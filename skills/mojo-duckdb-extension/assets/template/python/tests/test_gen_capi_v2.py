"""Guards for the generated bindings, duckdb_ext/capi_v2.mojo.

A wrong offset or layout crashes DuckDB instead of raising, so these run on
every test pass, including after a header bump.
"""

from pathlib import Path

import pytest

import gen_capi_v2

ROOT = Path(__file__).resolve().parents[2]
CAPI = ROOT / 'duckdb_ext' / 'capi'
EXT_HEADER = (CAPI / 'duckdb_extension_v2.h').read_text()
API_HEADER = (CAPI / 'duckdb_v2.h').read_text()


def test_checked_in_bindings_are_current() -> None:
    used = gen_capi_v2.read_used(ROOT / 'duckdb_ext' / 'capi_used.txt')
    expected = gen_capi_v2.render(EXT_HEADER, API_HEADER, used)
    generated = (ROOT / 'duckdb_ext' / 'capi_v2.mojo').read_text()
    assert generated == expected, 'rerun scripts/gen_capi_v2.py'


def test_every_table_member_is_a_function_pointer() -> None:
    # table_offsets raises on any other member; offsets are then index * 8.
    offsets = gen_capi_v2.table_offsets(EXT_HEADER)
    assert sorted(offsets.values()) == [8 * i for i in range(len(offsets))]


def test_non_pointer_member_is_rejected() -> None:
    header = """typedef struct {
	DUCKDB_V2_ERROR(*duckdb_v2_a)(idx_t x);
	idx_t not_a_function;
} duckdb_ext_api_v2;"""
    with pytest.raises(ValueError, match='not_a_function'):
        gen_capi_v2.table_offsets(header)


def test_preprocessor_lines_in_table_are_skipped() -> None:
    # DuckDB 2.0.0 wraps the whole table in `#if DUCKDB_V2_API_ALLOW_UNSTABLE`.
    header = """typedef struct {
#if DUCKDB_V2_API_ALLOW_UNSTABLE
	DUCKDB_V2_ERROR(*duckdb_v2_a)(idx_t x);
	DUCKDB_V2_ERROR(*duckdb_v2_b)(idx_t x);
#endif
} duckdb_ext_api_v2;"""
    assert gen_capi_v2.table_offsets(header) == {'duckdb_v2_a': 0, 'duckdb_v2_b': 8}


@pytest.mark.parametrize(
    ('struct', 'size'),
    [
        ('duckdb_v2_extension_input', 32),
        ('duckdb_v2_vector_view', 32),
        ('duckdb_v2_bytes', 16),
        ('duckdb_v2_str', 16),
    ],
)
def test_struct_sizes(struct: str, size: int) -> None:
    assert gen_capi_v2.struct_layout(API_HEADER, struct)[0] == size


def test_unknown_used_entry_is_rejected() -> None:
    with pytest.raises(KeyError):
        gen_capi_v2.render(EXT_HEADER, API_HEADER, ['duckdb_v2_no_such_fn'])

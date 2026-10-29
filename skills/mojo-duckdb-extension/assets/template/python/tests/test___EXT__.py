"""Tests for the __EXT__ DuckDB extension (build/__EXT__.duckdb_extension).

Each test reaches the exec callback through a different vector shape: FLAT,
CONSTANT (a constant argument), DICTIONARY (a low-cardinality parquet column),
NULLs, inline and pointer-form strings, and many rows across DuckDB's threads.
"""

import ctypes
import os
from collections.abc import Iterator
from pathlib import Path

import duckdb
import pytest

DEFAULT_EXTENSION = (
    Path(__file__).resolve().parents[2] / 'build' / '__EXT__.duckdb_extension'
)


def extension_path() -> Path:
    """The extension under test: $DUCKDB_EXTENSION (a sanitized build, set by
    scripts/run_pytest_sanitized.sh), or the default build."""
    return Path(os.environ.get('DUCKDB_EXTENSION', DEFAULT_EXTENSION))


def loaded_images() -> list[str]:
    """Paths of every library mapped into this process (macOS dyld)."""
    libc = ctypes.CDLL(None)
    libc._dyld_get_image_name.restype = ctypes.c_char_p
    return [
        libc._dyld_get_image_name(i).decode() for i in range(libc._dyld_image_count())
    ]


def words(text: str) -> int:
    """The oracle: what word_count should return."""
    return len(text.encode().split())


@pytest.fixture
def con() -> Iterator[duckdb.DuckDBPyConnection]:
    con = duckdb.connect(config={'allow_unsigned_extensions': 'true'})
    con.execute(f"LOAD '{extension_path()}'")
    yield con
    con.close()


def test_extension_path_honors_environment(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    built = tmp_path / 'asan' / '__EXT__.duckdb_extension'
    monkeypatch.setenv('DUCKDB_EXTENSION', str(built))
    assert extension_path() == built


def test_loads_the_extension_at_extension_path(
    con: duckdb.DuckDBPyConnection,
) -> None:
    # A sanitized run that quietly loaded the plain build would pass every test
    # and check nothing, so ask the dynamic loader which file is mapped.
    assert str(extension_path().resolve()) in loaded_images()


def test_registered_signature(con: duckdb.DuckDBPyConnection) -> None:
    # The parameter name crosses the C boundary as a pointer to a 16-byte
    # {ptr, len} struct, so a correct name also checks that layout.
    got = con.execute(
        """SELECT parameters, parameter_types, return_type
        FROM duckdb_functions() WHERE function_name = 'word_count'"""
    ).fetchall()
    assert got == [(['text'], ['VARCHAR'], 'BIGINT')]


@pytest.mark.parametrize(
    'text',
    [
        '',
        'one',
        'twelve bytes',
        'thirteen byte',
        ' a  b\tc\nd ',
        'zoë über 名前',
        'x ' * 200,
    ],
)
def test_inline_pointer_and_non_ascii_strings(
    con: duckdb.DuckDBPyConnection, text: str
) -> None:
    # 12 bytes is the last inline length; 13 and up live behind a pointer.
    assert con.execute('SELECT word_count(?)', [text]).fetchone() == (words(text),)


def test_null_rows(con: duckdb.DuckDBPyConnection) -> None:
    got = con.execute(
        "SELECT word_count(t) FROM (VALUES ('a b'), (NULL), ('c')) v(t)"
    ).fetchall()
    assert got == [(2,), (None,), (1,)]


def test_constant_argument_over_many_rows(con: duckdb.DuckDBPyConnection) -> None:
    # DuckDB picks the shape; vector_type() reports the one a function receives.
    query = "SELECT DISTINCT {} FROM range(5000), (SELECT 'a b c' AS c)"
    assert con.execute(query.format('vector_type(c)')).fetchall() == [
        ('CONSTANT_VECTOR',)
    ]
    assert con.execute(query.format('word_count(c)')).fetchall() == [(3,)]


def test_dictionary_encoded_parquet_column(
    con: duckdb.DuckDBPyConnection, tmp_path: Path
) -> None:
    # Few distinct values over many rows: the parquet reader hands DuckDB a
    # DICTIONARY vector, and the NULL's validity bit must be read through `sel`.
    values = ['one two', None, 'a much longer sentence with words', 'solo']
    path = tmp_path / 'dict.parquet'
    con.execute(
        f"""COPY (SELECT (?)[1 + i % 4] AS t, i FROM range(10000) r(i))
        TO '{path}' (FORMAT parquet)""",
        [values],
    )
    shapes = con.execute(
        f"SELECT DISTINCT vector_type(t) FROM read_parquet('{path}')"
    ).fetchall()
    assert shapes == [('DICTIONARY_VECTOR',)]
    got = con.execute(
        f"SELECT i, word_count(t) FROM read_parquet('{path}') ORDER BY i"
    ).fetchall()
    expected = [
        (i, None if values[i % 4] is None else words(values[i % 4]))
        for i in range(10000)
    ]
    assert got == expected


def test_many_rows_on_default_threads(con: duckdb.DuckDBPyConnection) -> None:
    # A stored table is scanned in parallel, a row group (122,880 rows) per task,
    # so the callback runs on several of DuckDB's threads at once and
    # ThreadSanitizer can see a race in it. Computing straight from range() runs
    # on one thread: TSan missed a race planted in the callback that way.
    con.execute(
        """CREATE TABLE t AS
        SELECT i, repeat('w ', (i % 7)::INT) AS t FROM range(1000000) r(i)"""
    )
    got = con.execute(
        'SELECT count(*), count(*) FILTER (word_count(t) != i % 7) FROM t'
    ).fetchone()
    assert got == (1_000_000, 0)

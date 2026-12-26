"""Pointers to locals must stay valid while a C function reads or writes them.

`api.mojo` relies on this for every string and out-parameter it hands DuckDB: the C
function type names the local's own origin, which keeps the local alive through the
call. Spell the origin as an untracked one instead and the optimizer may reuse the
stack slot first, so C reads garbage without crashing. Rerun after a Mojo upgrade.
"""

from std.testing import assert_equal, TestSuite

from duckdb_ext.api import Str, StrPtr, as_fn, str_of

comptime LengthsFn[a: MutOrigin, b: MutOrigin, total: MutOrigin] = def(
    StrPtr[a], StrPtr[b], MutPointer[UInt64, total]
) abi("C") thin -> Int32
comptime Unowned = MutUnsafeUntrackedOrigin


def lengths(a: StrPtr[Unowned], b: StrPtr[Unowned], total: MutPointer[UInt64, Unowned]) abi("C") -> Int32:
    """Stands in for DuckDB: reads two strings, writes an out-parameter."""
    total[] = a[][1] * 1000 + b[][1]
    return Int32(a[][0][]) * 1000 + Int32(b[][0][])


@inline(.never)
def address_of_lengths() -> Int:
    var f: LengthsFn[Unowned, Unowned, Unowned] = lengths
    return Pointer(to=f).unsafe_bitcast[Int]()[]


@inline(.never)
def make(name: StaticString) -> Str[ImmStaticOrigin]:
    return str_of(name)


def test_locals_stay_alive_through_a_c_call() raises:
    var first = make("Abc")
    var second = make("Bcdefgh")
    var total: UInt64 = 0
    var call = as_fn[LengthsFn[origin_of(first), origin_of(second), origin_of(total)]](address_of_lengths())
    var first_bytes = call(Pointer(to=first), Pointer(to=second), Pointer(to=total))
    assert_equal(first_bytes, 65 * 1000 + 66)
    assert_equal(total, 3007)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()

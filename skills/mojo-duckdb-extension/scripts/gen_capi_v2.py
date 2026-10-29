"""Generate capi_v2.mojo from vendored DuckDB v2 C API headers.

Usage:
    python scripts/gen_capi_v2.py --capi-dir duckdb_ext/capi \
        --used duckdb_ext/capi_used.txt > duckdb_ext/capi_v2.mojo

A Mojo DuckDB extension reaches DuckDB only through the `duckdb_ext_api_v2` table
of function pointers, so what Mojo needs from the headers is numbers: the byte
offset of each table entry it calls, enum values, and C struct layouts. A wrong
number crashes DuckDB instead of raising, which is why they are generated (and
tested) rather than counted by hand.

`--used` names one table entry per line (full `duckdb_v2_...` names; blank lines
and `#` comments are ignored). An unknown name is an error.
"""

import argparse
import re
import sys
from pathlib import Path

ENUMS = [
    'DUCKDB_V2_ERROR',
    'DUCKDB_V2_FUNCTION_PARAMETER_KIND',
    'DUCKDB_V2_FUNCTION_PROPERTY_KEY',
    'DUCKDB_V2_FUNCTION_PROPERTY_VALUE',
    'DUCKDB_V2_LOGICAL_TYPE_ID',
    'DUCKDB_V2_VECTOR_TYPE',
]

STRUCTS = [
    'duckdb_v2_bytes',
    'duckdb_v2_extension_input',
    'duckdb_v2_str',
    'duckdb_v2_vector_view',
]

POINTER_SIZE = 8
FUNCTION_POINTER = re.compile(r'\(\*(\w+)\)')


def table_offsets(ext_header: str) -> dict[str, int]:
    """Byte offset of every member of the `duckdb_ext_api_v2` function-pointer table.

    Offsets are only `index * 8` if every member is a function pointer, so any
    other member is an error rather than a silently shifted table.

    Preprocessor lines are dropped: DuckDB 2.0.0 guards the whole table with one
    `#if DUCKDB_V2_API_ALLOW_UNSTABLE`, and extensions are built against all of it.
    """
    start = ext_header.index('typedef struct {') + len('typedef struct {')
    end = ext_header.index('} duckdb_ext_api_v2;')
    body = re.sub(r'//[^\n]*|^\s*#[^\n]*', '', ext_header[start:end], flags=re.M)
    offsets = {}
    for member in body.split(';'):
        member = ' '.join(member.split())
        if not member:
            continue
        match = FUNCTION_POINTER.search(member)
        if match is None:
            raise ValueError(f'table member is not a function pointer: {member}')
        offsets[match.group(1)] = len(offsets) * POINTER_SIZE
    return offsets


def enum_values(api_header: str, enum_name: str) -> dict[str, int]:
    """Members of `typedef enum <enum_name> {...}` with their integer values."""
    start = api_header.index(f'typedef enum {enum_name} {{')
    end = api_header.index(f'}} {enum_name};', start)
    body = re.sub(r'//[^\n]*', '', api_header[start:end])
    return {
        name: int(value, 0)
        for name, value in re.findall(r'(\w+)\s*=\s*(-?(?:0x)?[0-9A-Fa-f]+)', body)
    }


SCALAR_SIZES = {
    'bool': 1,
    'char': 1,
    'uint8_t': 1,
    'int8_t': 1,
    'uint16_t': 2,
    'int16_t': 2,
    'uint32_t': 4,
    'int32_t': 4,
    'uint64_t': 8,
    'int64_t': 8,
    'idx_t': 8,
}


def field_size_align(decl: str) -> tuple[int, int]:
    """Size and alignment of one C field declaration on a 64-bit target."""
    decl = decl.replace('const ', '').strip()
    if (
        '*' in decl
        or decl.endswith(('_fn', '_handle'))
        or decl.split()[0].endswith(('_fn', '_handle'))
    ):
        return POINTER_SIZE, POINTER_SIZE
    type_name, name = decl.rsplit(maxsplit=1)
    count = 1
    if (array := re.fullmatch(r'\w+\[(\d+)\]', name)) is not None:
        count = int(array.group(1))
    if type_name not in SCALAR_SIZES:
        raise ValueError(f'unknown field type: {decl}')
    size = SCALAR_SIZES[type_name]
    return size * count, size


def field_name(decl: str) -> str:
    return re.sub(r'\[\d+\]$', '', decl.replace('*', ' ').split()[-1])


def align_up(n: int, align: int) -> int:
    return (n + align - 1) // align * align


def struct_layout(api_header: str, struct_name: str) -> tuple[int, dict[str, int]]:
    """Size and field offsets of `struct <struct_name> {...}`, by C layout rules.

    A struct whose only member is a union of anonymous structs (`duckdb_v2_bytes`)
    reports each union arm's fields as `arm.field`, all arms starting at offset 0.
    """
    opening = f'struct {struct_name} {{'
    start = api_header.index(opening) + len(opening)
    end = api_header.index('\n};', start)
    body = re.sub(r'//[^\n]*|/\*.*?\*/', '', api_header[start:end], flags=re.S)
    if 'union {' not in body:
        size, _, fields = flat_layout(body)
        return size, fields
    size, fields = 0, {}
    for arm_body, arm in re.findall(r'struct\s*\{([^{}]*)\}\s*(\w+)\s*;', body):
        arm_size, _, arm_fields = flat_layout(arm_body)
        size = max(size, arm_size)
        fields |= {f'{arm}.{name}': offset for name, offset in arm_fields.items()}
    return size, fields


def flat_layout(body: str) -> tuple[int, int, dict[str, int]]:
    """Size, alignment and field offsets of a struct body with no nested aggregates."""
    offset, max_align, fields = 0, 1, {}
    for decl in body.split(';'):
        decl = ' '.join(decl.split())
        if not decl:
            continue
        size, align = field_size_align(decl)
        offset = align_up(offset, align)
        fields[field_name(decl)] = offset
        offset += size
        max_align = max(max_align, align)
    return align_up(offset, max_align), max_align, fields


def const_name(c_name: str) -> str:
    return c_name.removeprefix('duckdb_v2_').removeprefix('DUCKDB_V2_').upper()


def render(ext_header: str, api_header: str, used: list[str]) -> str:
    """The text of capi_v2.mojo."""
    offsets = table_offsets(ext_header)
    out = [
        '# Generated by scripts/gen_capi_v2.py from the vendored headers. Do not edit;',
        '# rerun it after bumping the vendored headers or editing capi_used.txt.',
        '"""DuckDB v2 C extension API numbers: table offsets, enums, layouts."""',
        '',
        '# Byte offsets into the duckdb_ext_api_v2 table (8-byte function pointers).',
        f'comptime TABLE_ENTRIES = {len(offsets)}',
    ]
    out += [f'comptime OFF_{const_name(name)} = {offsets[name]}' for name in used]
    for enum in ENUMS:
        out += ['', f'# enum {enum}']
        for name, value in enum_values(api_header, enum).items():
            if not name.endswith('MAX_ENUM'):
                out.append(f'comptime {const_name(name)}: Int32 = {value}')
    for struct in STRUCTS:
        size, fields = struct_layout(api_header, struct)
        prefix = const_name(struct)
        out += ['', f'# struct {struct}: size, then field byte offsets']
        out.append(f'comptime {prefix}_SIZE = {size}')
        for field, offset in fields.items():
            field_const = field.replace('.', '_').upper()
            out.append(f'comptime {prefix}_{field_const} = {offset}')
    return '\n'.join(out) + '\n'


def read_used(path: Path) -> list[str]:
    """Table entry names from a file: one per line, `#` comments and blanks ignored."""
    names = []
    for line in path.read_text().splitlines():
        line = line.split('#', 1)[0].strip()
        if line:
            names.append(line)
    return names


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    ap.add_argument('--capi-dir', type=Path, required=True, help='dir with the headers')
    ap.add_argument('--used', type=Path, required=True, help='table entries to emit')
    args = ap.parse_args()
    ext_header = (args.capi_dir / 'duckdb_extension_v2.h').read_text()
    api_header = (args.capi_dir / 'duckdb_v2.h').read_text()
    sys.stdout.write(render(ext_header, api_header, read_used(args.used)))


if __name__ == '__main__':
    main()

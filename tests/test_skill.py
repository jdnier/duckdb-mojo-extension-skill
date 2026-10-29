"""End-to-end tests of the skill, following SKILL.md as a user would.

A fresh project gets the pixi.toml from SKILL.md (its Prerequisites and suggested
tasks), is scaffolded with scripts/scaffold.sh, and must pass its `check` task. The
bugs SKILL.md tells you to plant as negative controls must then fail the sanitizer
tasks. Each step runs `pixi run` in the scaffolded project, which installs its own
environment on first use.
"""

import os
import re
import signal
import subprocess
from collections.abc import Iterator
from contextlib import contextmanager
from pathlib import Path

import pytest

SKILL = Path(__file__).resolve().parents[1] / 'skills' / 'mojo-duckdb-extension'
GUIDE = (SKILL / 'SKILL.md').read_text()
NAME = 'smoke'


def code_block(heading: str, lang: str) -> str:
    """The first ```lang block after `heading` in SKILL.md."""
    start = GUIDE.index(heading)
    match = re.compile(rf'```{lang}\n(.*?)```', re.S).search(GUIDE, start)
    assert match, f'no {lang} block after {heading!r}'
    return match.group(1)


def pixi_run(project: Path, *args: str, timeout: int = 900) -> tuple[int, str]:
    """`pixi run ARGS` in `project`; the return code and the combined output.

    The variables of the environment running these tests are dropped, so the
    project activates its own. On timeout the whole process group is killed: a
    sanitized Python can ignore milder signals.
    """
    env = {k: v for k, v in os.environ.items() if not k.startswith(('PIXI_', 'CONDA_'))}
    proc = subprocess.Popen(
        ['pixi', 'run', *args],
        cwd=project,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        start_new_session=True,
    )
    try:
        out, _ = proc.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        out, _ = proc.communicate()
        pytest.fail(f'pixi run {" ".join(args)} timed out after {timeout} s:\n{out}')
    return proc.returncode, out


@pytest.fixture(scope='module')
def project(tmp_path_factory: pytest.TempPathFactory) -> Path:
    root = tmp_path_factory.mktemp('project')
    manifest = code_block('## Prerequisites', 'toml')
    tasks = code_block('Suggested pixi tasks', 'toml').replace('<name>', NAME)
    (root / 'pixi.toml').write_text(f'{manifest}\n{tasks}')
    rc, out = pixi_run(root, 'sh', str(SKILL / 'scripts' / 'scaffold.sh'), '.', NAME)
    assert rc == 0, out
    return root


@contextmanager
def planted(project: Path, lines: list[str]) -> Iterator[None]:
    """Insert `lines` into the exec callback, after the kernel call, then restore."""
    source = project / 'duckdb_ext' / f'{NAME}.mojo'
    clean = source.read_text()
    anchor = '            api[].validity_mut(result),\n        )\n'
    assert clean.count(anchor) == 1
    indented = ''.join(f'        {line}\n' for line in lines)
    source.write_text(clean.replace(anchor, anchor + indented))
    try:
        yield
    finally:
        source.write_text(clean)


def plants() -> dict[str, list[str]]:
    """SKILL.md's negative controls, keyed by the sanitizer meant to catch each."""
    lines = code_block('**Negative controls.**', 'mojo').splitlines()
    starts = [i for i, line in enumerate(lines) if line.startswith('# ')]
    ends = [*starts[1:], len(lines)]
    blocks = [lines[a:b] for a, b in zip(starts, ends, strict=True)]
    return {block[0].split(':')[0].removeprefix('# '): block for block in blocks}


def test_scaffolded_extension_passes_check(project: Path) -> None:
    rc, out = pixi_run(project, 'check')
    assert rc == 0, out


def test_asan_task_fails_on_planted_overread(project: Path) -> None:
    with planted(project, plants()['ASan']):
        rc, out = pixi_run(project, 'test-ext-asan')
    assert 'ERROR: AddressSanitizer: heap-buffer-overflow' in out, out
    assert rc == 1, out


def test_tsan_task_fails_on_planted_race(project: Path) -> None:
    with planted(project, plants()['TSan']):
        rc, out = pixi_run(project, 'test-ext-tsan')
    assert 'WARNING: ThreadSanitizer: data race' in out, out
    assert rc == 66, out

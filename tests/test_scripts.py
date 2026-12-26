"""Fast tests of the shell scripts, with stand-ins for the tools they call.

No Mojo, DuckDB or network: `python`, `curl` and `mojo` are small shell scripts put
first on PATH, so each test controls exactly what fails and when.
"""

import os
import subprocess
from pathlib import Path

import pytest

SKILL = Path(__file__).resolve().parents[1] / 'skills' / 'mojo-duckdb-extension'
SCAFFOLD = SKILL / 'scripts' / 'scaffold.sh'
BUILD = SKILL / 'scripts' / 'build_ext.sh'


def install_tool(tools: Path, name: str, body: str) -> None:
    tools.mkdir(exist_ok=True)
    tool = tools / name
    tool.write_text(f'#!/bin/sh\n{body}\n')
    tool.chmod(0o755)


def environment(tools: Path) -> dict[str, str]:
    return {**os.environ, 'PATH': f'{tools}:{os.environ["PATH"]}'}


def scaffold(tools: Path, project: Path, name: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ['sh', str(SCAFFOLD), str(project), name],
        env=environment(tools),
        capture_output=True,
        text=True,
        timeout=30,
    )


def files_in(directory: Path) -> list[str]:
    return sorted(
        str(p.relative_to(directory)) for p in directory.rglob('*') if p.is_file()
    )


@pytest.mark.parametrize('name', ['api', 'capi_v2', 'vectors', 'word_count'])
def test_scaffold_rejects_a_name_the_template_uses(tmp_path: Path, name: str) -> None:
    # duckdb_ext/<name>.mojo would be both the entry point and a template module,
    # and one of the two would be silently lost.
    project = tmp_path / 'project'
    install_tool(tmp_path / 'tools', 'python', 'echo 2.0.1 v2.0.1 8d78114e90')
    install_tool(tmp_path / 'tools', 'curl', 'exit 22')
    done = scaffold(tmp_path / 'tools', project, name)
    assert done.returncode == 2, done.stderr
    assert f'{name}.mojo' in done.stderr
    assert files_in(project) == []


def test_scaffold_can_be_retried_after_a_failed_download(tmp_path: Path) -> None:
    project = tmp_path / 'project'
    install_tool(tmp_path / 'tools', 'python', 'echo 2.0.1 v2.0.1 8d78114e90')
    install_tool(tmp_path / 'tools', 'curl', 'exit 22')
    for _ in range(2):
        done = scaffold(tmp_path / 'tools', project, 'demo')
        assert done.returncode == 1, done.stderr
        assert 'could not download' in done.stderr
        assert 'already exists' not in done.stderr
        assert files_in(project) == []


def test_two_builds_can_download_the_footer_script_at_once(tmp_path: Path) -> None:
    # pixi or a user may build the plain and sanitized extensions side by side.
    tools, project = tmp_path / 'tools', tmp_path / 'project'
    install_tool(tools, 'python', 'echo v2.0.1')
    install_tool(tools, 'mojo', 'exit 0')
    # curl -fsSL -o FILE URL: both downloads overlap, then finish together.
    install_tool(tools, 'curl', 'echo partial > "$3"; sleep 1; echo done > "$3"')
    (project / 'scripts').mkdir(parents=True)
    script = project / 'scripts' / 'build_ext.sh'
    script.write_text(BUILD.read_text())
    builds = [
        subprocess.Popen(
            ['sh', str(script), 'demo', 'demo.mojo', out],
            env=environment(tools),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        for out in ('build/a', 'build/b')
    ]
    for build in builds:
        out, _ = build.communicate(timeout=30)
        assert build.returncode == 0, out


def test_template_ties_every_pointer_to_its_variable() -> None:
    # AnyOrigin is deprecated upstream and hides a pointer to the wrong local; a local
    # cast to an untracked origin may be gone before DuckDB reads it (SKILL.md, rule 3).
    for source in (SKILL / 'assets' / 'template').rglob('*.mojo'):
        text = source.read_text()
        assert 'AnyOrigin' not in text, source
        assert 'to=' not in ''.join(
            line for line in text.splitlines() if 'unsafe_origin_cast' in line
        ), source

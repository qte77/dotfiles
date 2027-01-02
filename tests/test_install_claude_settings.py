"""install.sh warns when an existing Claude settings.json differs from the repository copy (#80).

The file is seeded once and never overwritten, so later repository changes only reach a machine
through this warning. Both install paths are covered: outside Codespaces (~/.claude/settings.json)
and in Codespaces ($WORKSPACES_DIR/.claude-files/settings.json).

Run: uv run --no-project --with pytest pytest tests. HOME and WORKSPACES_DIR point into tmp_path;
PATH has no uv, so the agent SDK step skips and nothing is downloaded.
"""

import pathlib
import subprocess

import pytest

REPO = pathlib.Path(__file__).resolve().parent.parent
SOURCE = REPO / ".claude" / "settings.json"
LOCAL = '{"mine": true}\n'

PATHS = [
    pytest.param({}, "home/.claude/settings.json", id="outside-codespaces"),
    pytest.param({"CODESPACES": "true"}, "ws/.claude-files/settings.json", id="codespaces"),
]


def install(tmp_path, extra_env):
    home = tmp_path / "home"
    home.mkdir(exist_ok=True)
    ws = tmp_path / "ws"
    ws.mkdir(exist_ok=True)
    env = {
        "PATH": "/usr/bin:/bin",
        "HOME": str(home),
        "WORKSPACES_DIR": str(ws),
        **extra_env,
    }
    return subprocess.run(
        ["bash", str(REPO / "install.sh")],
        env=env,
        capture_output=True,
        text=True,
        cwd=tmp_path,
    )


@pytest.mark.parametrize(("extra_env", "settings"), PATHS)
def test_differing_settings_warn_and_stay(tmp_path, extra_env, settings):
    target = tmp_path / settings
    target.parent.mkdir(parents=True)
    target.write_text(LOCAL)

    r = install(tmp_path, extra_env)

    assert r.returncode == 0, r.stderr
    assert target.read_text() == LOCAL
    assert f"warning: {target} differs from {SOURCE}" in r.stderr
    assert f'diff -u "{target}" "{SOURCE}"' in r.stderr


@pytest.mark.parametrize(("extra_env", "settings"), PATHS)
def test_fresh_install_copies_settings_without_warning(tmp_path, extra_env, settings):
    r = install(tmp_path, extra_env)

    assert r.returncode == 0, r.stderr
    assert (tmp_path / settings).read_bytes() == SOURCE.read_bytes()
    assert "settings.json differs" not in r.stderr

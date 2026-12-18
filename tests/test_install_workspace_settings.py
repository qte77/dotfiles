"""install.sh seeds $WORKSPACES_DIR/.vscode/settings.json and never overwrites it.

Run: uv run --no-project --with pytest pytest tests. HOME and WORKSPACES_DIR point into tmp_path;
PATH has no uv, so the agent SDK step skips and nothing is downloaded.
"""

import pathlib
import subprocess

REPO = pathlib.Path(__file__).resolve().parent.parent
SOURCE = REPO / ".config" / "workspaces" / "settings.json"


def install(tmp_path, workspaces, bashrc=None):
    home = tmp_path / "home"
    home.mkdir()
    if bashrc is not None:
        (home / ".bashrc").write_text(bashrc)
    env = {
        "PATH": "/usr/bin:/bin",
        "HOME": str(home),
        "WORKSPACES_DIR": str(workspaces),
    }
    return subprocess.run(
        ["bash", str(REPO / "install.sh")],
        env=env,
        capture_output=True,
        text=True,
        cwd=tmp_path,
    )


def test_settings_are_copied_when_there_is_no_file(tmp_path):
    ws = tmp_path / "ws"
    ws.mkdir()
    r = install(tmp_path, ws)
    assert r.returncode == 0, r.stderr
    target = ws / ".vscode" / "settings.json"
    assert target.read_bytes() == SOURCE.read_bytes()
    # Reason: VS Code writes to this file; a symlink would change the dotfiles checkout.
    assert not target.is_symlink()


def test_an_existing_file_is_kept(tmp_path):
    ws = tmp_path / "ws"
    target = ws / ".vscode" / "settings.json"
    target.parent.mkdir(parents=True)
    target.write_text('{"mine": true}\n')
    r = install(tmp_path, ws)
    assert r.returncode == 0, r.stderr
    assert target.read_text() == '{"mine": true}\n'
    assert "VS Code settings" not in r.stderr


def test_no_workspaces_directory_is_created(tmp_path):
    ws = tmp_path / "no-ws"
    r = install(tmp_path, ws)
    assert r.returncode == 0, r.stderr
    assert not ws.exists()


def test_a_blocked_vscode_folder_only_warns(tmp_path):
    ws = tmp_path / "ws"
    ws.mkdir()
    (ws / ".vscode").write_text("in the way\n")
    rc = tmp_path / "home" / ".bashrc"
    r = install(tmp_path, ws, bashrc="")
    assert r.returncode == 0, r.stderr
    assert "warning: VS Code settings not copied" in r.stderr
    # The steps after the copy still ran.
    assert "disk-cleanup.sh repair" in rc.read_text()
    assert "Dotfiles installed from" in r.stdout

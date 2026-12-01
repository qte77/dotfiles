"""Behaviour of scripts/install-agent-sdk.sh (run: uv run --no-project --with pytest pytest tests).

`uv` and `python3.13` are shell stubs in tmp_path; nothing is downloaded or installed. Each stub
appends its argv to calls.log. A successful stub `pip install` writes the requested version to
installed.flag; the python stub answers the script's SDK probe from that file (or from
STUB_SDK_VERSION / STUB_SDK_BROKEN before any install), so the post-install check is exercised too.
The probe itself runs on a real interpreter in its own tests.
"""

import pathlib
import re
import shutil
import subprocess

import pytest

REPO = pathlib.Path(__file__).resolve().parent.parent
SCRIPT = REPO / "scripts" / "install-agent-sdk.sh"
SYSTEM_PATH = "/usr/bin:/bin"

UV_STUB = r"""#!/bin/bash
echo "uv $*" >> "$STUB_DIR/calls.log"
if [[ "$1 $2 $3" == "python find --no-config" ]]; then
  [[ -n "${STUB_MANAGED:-}" ]] || exit 2
  echo "$STUB_MANAGED"
  exit 0
fi
if [[ "$1 $2 $3" == "pip install --no-config" ]]; then
  want="${*: -1}"
  [[ "${STUB_PIP_RC:-0}" == 0 && -z "${STUB_PIP_NOOP:-}" ]] &&
    echo "${want#claude-agent-sdk==}" > "$STUB_DIR/installed.flag"
  exit "${STUB_PIP_RC:-0}"
fi
exit 99
"""

PY_STUB = r"""#!/bin/bash
echo "python3.13 ${*//$'\n'/ }" >> "$STUB_DIR/calls.log"
case "$*" in
  *"import claude_agent_sdk"*)
    pin="${*: -1}"
    if [[ -e "$STUB_DIR/installed.flag" ]]; then
      have="$(cat "$STUB_DIR/installed.flag")"
    else
      have="${STUB_SDK_VERSION:-}"
      [[ -n "${STUB_SDK_BROKEN:-}" && "$have" == "$pin" ]] && exit 1
    fi
    [[ -n "$have" ]] || exit 4
    [[ "$have" == "$pin" ]] || exit 5
    exit 0 ;;
  *getusersitepackages*)
    [[ -n "${STUB_NO_USER_SITE:-}" ]] && exit 3
    echo "$STUB_DIR/user-site"
    exit 0 ;;
esac
exit 98
"""


def stubs(tmp_path, *, uv=True, py=True):
    d = tmp_path / "bin"
    d.mkdir()
    for name, body, on in (("uv", UV_STUB, uv), ("python3.13", PY_STUB, py)):
        if on:
            (d / name).write_text(body)
            (d / name).chmod(0o755)
    return d


def run_in(tmp_path, d, script=SCRIPT, **stub_env):
    env = {
        "PATH": f"{d}:{SYSTEM_PATH}",
        "HOME": str(tmp_path / "home"),
        "STUB_DIR": str(tmp_path),
        "STUB_MANAGED": str(d / "python3.13"),
    }
    env.update(stub_env)
    (tmp_path / "home").mkdir(exist_ok=True)
    log = tmp_path / "calls.log"
    log.unlink(missing_ok=True)
    r = subprocess.run(
        ["bash", str(script)], env=env, capture_output=True, text=True, cwd=tmp_path
    )
    return r, (log.read_text().splitlines() if log.exists() else [])


def run(tmp_path, *, uv=True, py=True, **kw):
    return run_in(tmp_path, stubs(tmp_path, uv=uv, py=py), **kw)


def pip_calls(calls):
    return [c for c in calls if c.startswith("uv pip ")]


def pinned_version():
    m = re.findall(r'^SDK_VERSION="([^"]+)"$', SCRIPT.read_text(), re.M)
    assert len(m) == 1, "the pin must be one constant"
    return m[0]


def test_system_path_has_no_python313():
    # Reason: the skip tests rely on python3.13 coming only from the stub dir.
    assert not any(
        (pathlib.Path(p) / "python3.13").exists() for p in SYSTEM_PATH.split(":")
    )


def test_installs_the_pinned_sdk_into_the_user_site_of_the_managed_python(tmp_path):
    r, calls = run(tmp_path)
    assert r.returncode == 0, r.stderr
    managed = tmp_path / "bin" / "python3.13"
    assert pip_calls(calls) == [
        f"uv pip install --no-config --no-cache --link-mode=copy --python {managed} "
        f"--target {tmp_path}/user-site claude-agent-sdk=={pinned_version()}"
    ]
    # Reason: the import check after the install must run, not just the pip call.
    assert (
        calls[-1].startswith("python3.13 ") and "import claude_agent_sdk" in calls[-1]
    )


def test_second_run_is_a_no_op(tmp_path):
    run(tmp_path)
    r, calls = run_in(tmp_path, tmp_path / "bin")
    assert r.returncode == 0, r.stderr
    assert pip_calls(calls) == []
    assert "already" in r.stdout


def test_skips_when_the_pinned_sdk_already_imports(tmp_path):
    r, calls = run(tmp_path, STUB_SDK_VERSION=pinned_version())
    assert r.returncode == 0, r.stderr
    assert pip_calls(calls) == []
    assert pinned_version() in r.stdout


def test_replaces_another_installed_version_with_the_pin(tmp_path):
    r, calls = run(tmp_path, STUB_SDK_VERSION="0.0.1")
    assert r.returncode == 0, r.stderr
    (call,) = pip_calls(calls)
    assert call.endswith(f"claude-agent-sdk=={pinned_version()}")
    assert "--reinstall" not in call


def test_reinstalls_a_pinned_sdk_that_no_longer_imports(tmp_path):
    r, calls = run(tmp_path, STUB_SDK_VERSION=pinned_version(), STUB_SDK_BROKEN="1")
    assert r.returncode == 0, r.stderr
    (call,) = pip_calls(calls)
    assert " --reinstall " in call


def test_a_reinstall_that_does_not_repair_exits_non_zero(tmp_path):
    r, calls = run(
        tmp_path,
        STUB_SDK_VERSION=pinned_version(),
        STUB_SDK_BROKEN="1",
        STUB_PIP_NOOP="1",
    )
    assert len(pip_calls(calls)) == 1
    assert r.returncode != 0
    assert "warning" in r.stderr


def test_every_uv_call_ignores_uv_config_files(tmp_path):
    # Reason: a uv.toml or pyproject.toml in the directory install.sh runs in must not change
    # the index or other install settings.
    _, calls = run(tmp_path)
    uv_calls = [c for c in calls if c.startswith("uv ")]
    assert len(uv_calls) == 2
    assert all(c.split()[3] == "--no-config" for c in uv_calls)


def test_skips_without_uv(tmp_path):
    r, calls = run(tmp_path, uv=False)
    assert r.returncode == 0, r.stderr
    assert calls == []
    assert "skip" in r.stdout


def test_skips_without_a_managed_python313(tmp_path):
    r, calls = run(tmp_path, STUB_MANAGED="")
    assert r.returncode == 0, r.stderr
    assert pip_calls(calls) == []
    assert not any(c.startswith("python3.13 ") for c in calls)


def test_skips_when_python313_is_not_on_path(tmp_path):
    r, calls = run(tmp_path, py=False, STUB_MANAGED="/opt/uv/bin/python3.13")
    assert r.returncode == 0, r.stderr
    assert pip_calls(calls) == []


def test_skips_when_python313_on_path_is_not_the_managed_one(tmp_path):
    other = tmp_path / "managed" / "python3.13"
    other.parent.mkdir()
    other.write_text("#!/bin/bash\nexit 97\n")
    other.chmod(0o755)
    r, calls = run(tmp_path, STUB_MANAGED=str(other))
    assert r.returncode == 0, r.stderr
    assert pip_calls(calls) == []
    assert not any(c.startswith("python3.13 ") for c in calls)


def test_accepts_a_symlink_to_the_managed_python(tmp_path):
    # Reason: uv puts ~/.local/bin/python3.13 on PATH as a symlink to the managed install.
    d = stubs(tmp_path)
    real = tmp_path / "managed" / "python3.13"
    real.parent.mkdir()
    (d / "python3.13").rename(real)
    (d / "python3.13").symlink_to(real)
    r, calls = run_in(tmp_path, d, STUB_MANAGED=str(real))
    assert r.returncode == 0, r.stderr
    assert len(pip_calls(calls)) == 1


def test_skips_when_the_user_site_is_disabled(tmp_path):
    r, calls = run(tmp_path, STUB_NO_USER_SITE="1")
    assert r.returncode == 0, r.stderr
    assert pip_calls(calls) == []


def test_failed_install_exits_non_zero_with_a_warning(tmp_path):
    r, _ = run(tmp_path, STUB_PIP_RC="1")
    assert r.returncode != 0
    assert "warning" in r.stderr


def test_install_that_still_does_not_import_exits_non_zero(tmp_path):
    r, calls = run(tmp_path, STUB_PIP_NOOP="1")
    assert len(pip_calls(calls)) == 1
    assert r.returncode != 0
    assert "warning" in r.stderr


def test_install_sh_survives_a_failing_sdk_install(tmp_path):
    # Reason: install.sh runs under `set -euo pipefail`; a failed SDK install must not abort it.
    r, calls = run(
        tmp_path,
        script=REPO / "install.sh",
        STUB_PIP_RC="1",
        WORKSPACES_DIR=str(tmp_path / "no-ws"),
    )
    assert len(pip_calls(calls)) == 1
    assert r.returncode == 0, r.stderr
    assert "Dotfiles installed" in r.stdout
    assert "warning" in r.stderr


def user_site_probe():
    m = re.search(
        r"""site="\$\("\$on_path" -P -c '(.*?)' 2>/dev/null\)\"""",
        SCRIPT.read_text(),
        re.S,
    )
    assert m, "user-site probe not found in the script"
    return m.group(1)


def test_user_site_probe_reports_the_user_site_or_exits_when_disabled(tmp_path):
    # Reason: the stubs cannot run Python, so the probe runs on a real interpreter here; not the
    # pytest one, because a venv interpreter always has the user site disabled.
    python = shutil.which("python3", path=SYSTEM_PATH)
    if python is None:
        pytest.skip("no python3 outside the test venv")
    cmd = [python, "-P", "-c", user_site_probe()]
    base = {"HOME": str(tmp_path), "PYTHONUSERBASE": str(tmp_path / "ub")}
    on = subprocess.run(cmd, env=base, capture_output=True, text=True)
    assert on.returncode == 0, on.stderr
    assert on.stdout.startswith(str(tmp_path / "ub"))
    off = subprocess.run(
        cmd, env={**base, "PYTHONNOUSERSITE": "1"}, capture_output=True, text=True
    )
    assert off.returncode == 3
    assert off.stdout == ""


def sdk_probe():
    m = re.search(r"^SDK_PROBE='(.*?)'$", SCRIPT.read_text(), re.S | re.M)
    assert m, "SDK probe not found in the script"
    return m.group(1)


def fake_sdk(root, version, *, importable=True):
    # Reason: a dist-info with METADATA is what importlib.metadata reads; the package dir is what
    # `import` needs. Leaving the package out models an install that kept only its metadata.
    dist = root / f"claude_agent_sdk-{version}.dist-info"
    dist.mkdir(parents=True)
    (dist / "METADATA").write_text(
        f"Metadata-Version: 2.1\nName: claude-agent-sdk\nVersion: {version}\n"
    )
    if importable:
        (root / "claude_agent_sdk").mkdir()
        (root / "claude_agent_sdk" / "__init__.py").write_text("")


@pytest.mark.parametrize(
    ("installed", "importable", "expected"),
    [(None, True, 4), ("0.0.1", True, 5), ("PIN", True, 0), ("PIN", False, 1)],
)
def test_sdk_probe_on_a_real_interpreter(tmp_path, installed, importable, expected):
    python = shutil.which("python3", path=SYSTEM_PATH)
    if python is None:
        pytest.skip("no python3 outside the test venv")
    pin = pinned_version()
    site = tmp_path / "site"
    site.mkdir()
    if installed:
        fake_sdk(site, pin if installed == "PIN" else installed, importable=importable)
    # Reason: -P still honours PYTHONPATH, which puts the fake site on sys.path; -s drops the real
    # user site so an SDK installed on this machine cannot change the result.
    r = subprocess.run(
        [python, "-s", "-P", "-c", sdk_probe(), pin],
        env={"HOME": str(tmp_path), "PYTHONPATH": str(site)},
        capture_output=True,
        text=True,
    )
    assert r.returncode == expected, r.stderr

"""Behaviour of scripts/disk-cleanup.sh (run: uv run --no-project --with pytest pytest tests).

Every run is sandboxed: HOME, WORKSPACES and CLAUDE_CONFIG_DIR point into tmp_path.
"""

import os
import pathlib
import shutil
import subprocess
import time

import pytest

SCRIPT = (
    pathlib.Path(__file__).resolve().parent.parent / "scripts" / "disk-cleanup.sh"
)
OLD = time.time() - 48 * 3600  # older than the 24h active-session cutoff
IDLE = time.time() - 8 * 24 * 3600  # older than the 168h archive idle cutoff


def run(tmp_path, *args, path=None, extra_env=None):
    env = {
        "PATH": f"{path}:{os.environ['PATH']}" if path else os.environ["PATH"],
        "HOME": str(tmp_path / "home"),
        "WORKSPACES": str(tmp_path / "ws"),
        "CLAUDE_CONFIG_DIR": str(tmp_path / "claude"),
        "TMPDIR": str(tmp_path / "tmp"),
        **(extra_env or {}),
    }
    for d in ("home", "ws", "claude", "tmp"):
        (tmp_path / d).mkdir(exist_ok=True)
    return subprocess.run(
        ["bash", str(SCRIPT), *args], env=env, capture_output=True, text=True
    )


def idle_binary(dest):
    """Copy the system shell to `dest`, so a process can run from that path.

    Not /bin/sleep: where it is a multi-call binary that checks its own name
    (uutils coreutils on Ubuntu 26.04), a renamed copy refuses to run.
    """
    dest.write_bytes(pathlib.Path(os.path.realpath("/bin/sh")).read_bytes())
    dest.chmod(0o755)


def start_idle(exe, argv0):
    """Run `exe` until killed; the builtin `read` keeps /proc/PID/exe on it."""
    return subprocess.Popen(
        [argv0, "-c", "read x"], executable=str(exe), stdin=subprocess.PIPE
    )


def stop(proc):
    proc.kill()
    proc.wait()
    proc.stdin.close()


def session(tmp_path, project, sid, age):
    """A main transcript plus its session dir, both last written at `age`."""
    proj = tmp_path / "claude" / "projects" / project
    proj.mkdir(parents=True, exist_ok=True)
    t = proj / f"{sid}.jsonl"
    t.write_text('{"type":"user","message":"hello"}\n' * 500)
    d = proj / sid
    d.mkdir()
    for p in (t, d):
        os.utime(p, (age, age))
    return t


def archives(tmp_path):
    return sorted((tmp_path / "ws" / ".claude-archive" / "transcripts").rglob("*.zst"))


def test_tier_1_is_accepted_explicitly(tmp_path):
    r = run(tmp_path, "--dry-run", "1")
    assert r.returncode == 0, r.stderr
    assert "Tier 1" in r.stdout


def test_archive_leaves_transcripts_alone_without_the_flag(tmp_path):
    t = session(tmp_path, "-p", "s1", IDLE)
    r = run(tmp_path, "archive")
    assert r.returncode == 0, r.stderr
    assert t.exists()
    assert archives(tmp_path) == []


def test_archive_transcripts_compresses_idle_ones_losslessly(tmp_path):
    t = session(tmp_path, "-p", "s1", IDLE)
    original = t.read_bytes()
    r = run(tmp_path, "archive", "--transcripts")
    assert r.returncode == 0, r.stderr
    assert not t.exists()
    [a] = archives(tmp_path)
    assert a.parent.name == "-p" and a.name.startswith("s1.")
    assert oct(a.stat().st_mode & 0o777) == "0o600"
    restored = subprocess.run(["zstd", "-dc", str(a)], capture_output=True).stdout
    assert restored == original


def test_archive_transcripts_keeps_recent_sessions(tmp_path):
    t = session(tmp_path, "-p", "s1", time.time())
    r = run(tmp_path, "archive", "--transcripts")
    assert r.returncode == 0, r.stderr
    assert t.exists()
    assert archives(tmp_path) == []


def test_archive_transcripts_dry_run_changes_nothing(tmp_path):
    t = session(tmp_path, "-p", "s1", IDLE)
    r = run(tmp_path, "archive", "--transcripts", "--dry-run")
    assert r.returncode == 0, r.stderr
    assert t.exists()
    assert "would compress" in r.stdout


def test_archive_transcripts_keeps_a_session_whose_process_is_alive(tmp_path):
    # Idle for 8 days but still open in a running Claude process (here: this test's own pid).
    t = session(tmp_path, "-p", "s1", IDLE)
    reg = tmp_path / "claude" / "sessions"
    reg.mkdir()
    (reg / f"{os.getpid()}.json").write_text(
        f'{{"pid":{os.getpid()},"sessionId":"s1","cwd":"/x"}}'
    )
    r = run(tmp_path, "archive", "--transcripts")
    assert r.returncode == 0, r.stderr
    assert t.exists()
    assert archives(tmp_path) == []


def test_archive_transcripts_also_runs_when_subagents_are_archived(tmp_path):
    t = session(tmp_path, "-p", "s1", IDLE)
    sub = t.with_suffix("") / "subagents"
    sub.mkdir()
    (sub / "agent-a.jsonl").write_text('{"x":1}\n')
    for p in (sub / "agent-a.jsonl", sub, t.with_suffix("")):
        os.utime(p, (IDLE, IDLE))
    r = run(tmp_path, "archive", "--transcripts")
    assert r.returncode == 0, r.stderr
    assert not t.exists()
    assert len(archives(tmp_path)) == 1


def test_tier_1_keeps_an_old_claude_version_that_is_running(tmp_path):
    versions = tmp_path / "home" / ".local" / "share" / "claude" / "versions"
    versions.mkdir(parents=True)
    old, cur = versions / "1.0.0", versions / "2.0.0"
    for v in (old, cur):
        idle_binary(v)
    stale = versions / "0.9.0"
    stale.write_bytes(b"x")
    bindir = tmp_path / "bin"
    bindir.mkdir()
    (bindir / "claude").symlink_to(cur)
    # Its command line starts `claude`, as a live session reads `claude --resume`.
    proc = start_idle(old, "claude")
    try:
        os.environ["PATH"] = f"{bindir}:{os.environ['PATH']}"
        r = run(tmp_path, "--dry-run", "1")
    finally:
        stop(proc)
        os.environ["PATH"] = os.environ["PATH"].split(":", 1)[1]
    assert r.returncode == 0, r.stderr
    assert f"keep    {old}" in r.stdout
    assert f"would remove {stale}" in r.stdout


def uv_python(tmp_path):
    """A uv-managed interpreter under the sandbox HOME."""
    interp = (
        tmp_path / "home/.local/share/uv/python/cpython-3.12-linux/bin/python3.12"
    )
    interp.parent.mkdir(parents=True)
    interp.write_text("")
    return interp


def make_venv(v, interp):
    """A venv at v as uv writes it: bin/python links to interp, pyvenv.cfg names its home."""
    (v / "bin").mkdir(parents=True)
    (v / "bin" / "python").symlink_to(interp)
    (v / "pyvenv.cfg").write_text(f"home = {interp.parent}\nversion_info = 3.12\n")
    return v


def venv(tmp_path, repo, interp, age):
    v = make_venv(tmp_path / "ws" / repo / ".venv", interp)
    os.utime(v, (age, age))
    return v


def test_tier_4_keeps_uv_python_while_a_kept_venv_uses_it(tmp_path):
    interp = uv_python(tmp_path)
    v = venv(tmp_path, "busy", interp, time.time())
    r = run(tmp_path, "--dry-run", "--no-sizes", "4")
    assert r.returncode == 0, r.stderr
    uvpy = tmp_path / "home/.local/share/uv/python"
    assert f"keep    {uvpy}" in r.stdout
    assert str(v) in r.stdout.split(f"keep    {uvpy}")[1].splitlines()[0]
    assert f"would remove {uvpy}" not in r.stdout


def test_tier_4_keeps_uv_python_while_a_uv_tool_uses_it(tmp_path):
    interp = uv_python(tmp_path)
    tool = tmp_path / "home/.local/share/uv/tools/sometool/bin"
    tool.mkdir(parents=True)
    (tool / "python").symlink_to(interp)
    r = run(tmp_path, "--dry-run", "--no-sizes", "4")
    assert r.returncode == 0, r.stderr
    assert f"keep    {tmp_path / 'home/.local/share/uv/python'}" in r.stdout


def test_tier_4_removes_uv_python_when_only_purged_venvs_use_it(tmp_path):
    interp = uv_python(tmp_path)
    v = venv(tmp_path, "idle", interp, OLD)
    r = run(tmp_path, "--dry-run", "--no-sizes", "4")
    assert r.returncode == 0, r.stderr
    assert f"would remove {v}" in r.stdout
    assert f"would remove {tmp_path / 'home/.local/share/uv/python'}" in r.stdout


def stub_tools(tmp_path):
    """Stub uv, npm and pnpm that only log their arguments, so no real cache is touched."""
    bindir = tmp_path / "stubs"
    bindir.mkdir()
    log = tmp_path / "calls.log"
    for tool in ("uv", "npm", "pnpm"):
        f = bindir / tool
        f.write_text(f'#!/bin/sh\necho "{tool} $*" >> {log}\n')
        f.chmod(0o755)
    return bindir, log


def test_tier_3_prunes_the_pnpm_store_after_removing_pnpm_node_modules(tmp_path):
    bindir, log = stub_tools(tmp_path)
    nm = tmp_path / "ws/app/node_modules"
    (nm / ".pnpm").mkdir(parents=True)
    (nm / ".modules.yaml").write_text("layoutVersion: 5\n")
    os.utime(nm, (OLD, OLD))
    r = run(tmp_path, "--no-sizes", "3", path=bindir)
    assert r.returncode == 0, r.stderr
    assert not nm.exists()
    out = r.stdout
    t3 = out[out.index("Tier 3"):]
    assert "pnpm store prune" in t3
    assert log.read_text().count("pnpm store prune") == 2  # Tier 1, then after Tier 3


def test_tier_3_dry_run_says_pnpm_node_modules_free_space_only_after_prune(tmp_path):
    bindir, log = stub_tools(tmp_path)
    nm = tmp_path / "ws/app/node_modules"
    (nm / ".pnpm").mkdir(parents=True)
    os.utime(nm, (OLD, OLD))
    r = run(tmp_path, "--dry-run", "--no-sizes", "3", path=bindir)
    assert r.returncode == 0, r.stderr
    assert nm.exists()
    assert "1 pnpm-linked node_modules" in r.stdout
    assert not log.exists()


def test_tier_3_does_not_prune_when_no_pnpm_node_modules_were_removed(tmp_path):
    bindir, log = stub_tools(tmp_path)
    nm = tmp_path / "ws/app/node_modules"
    (nm / "left-pad").mkdir(parents=True)
    os.utime(nm, (OLD, OLD))
    r = run(tmp_path, "--no-sizes", "3", path=bindir)
    assert r.returncode == 0, r.stderr
    assert not nm.exists()
    # Tier 3 includes Tier 1, which prunes once on its own; Tier 3 adds no second prune.
    t3 = r.stdout[r.stdout.index("Tier 3"):]
    assert "pnpm store prune" not in t3
    assert "pnpm-linked" not in t3
    assert log.read_text().count("pnpm store prune") == 1


def test_tier_4_keeps_uv_python_while_a_local_bin_link_uses_it(tmp_path):
    interp = uv_python(tmp_path)
    bindir = tmp_path / "home/.local/bin"
    bindir.mkdir(parents=True)
    (bindir / "python3.12").symlink_to(interp)
    r = run(tmp_path, "--dry-run", "--no-sizes", "4")
    assert r.returncode == 0, r.stderr
    assert f"keep    {tmp_path / 'home/.local/share/uv/python'}" in r.stdout


def test_tier_4_keeps_uv_python_while_an_agent_worktree_venv_uses_it(tmp_path):
    # Repos sit up to 3 levels under WORKSPACES, like find_git_repos scans them.
    interp = uv_python(tmp_path)
    wt_venv = venv(tmp_path, "org/team/repo/.claude/worktrees/agent-1", interp, OLD)
    r = run(tmp_path, "--dry-run", "--no-sizes", "4")
    assert r.returncode == 0, r.stderr
    uvpy = tmp_path / "home/.local/share/uv/python"
    assert f"keep    {uvpy}" in r.stdout
    assert str(wt_venv.parent) in r.stdout.split(f"keep    {uvpy}")[1].splitlines()[0]


def test_tier_4_keeps_uv_python_while_a_process_runs_from_it(tmp_path):
    interp = uv_python(tmp_path)
    idle_binary(interp)
    proc = start_idle(interp, str(interp))
    try:
        r = run(tmp_path, "--dry-run", "--no-sizes", "4")
    finally:
        stop(proc)
    assert r.returncode == 0, r.stderr
    assert f"running pid {proc.pid}" in r.stdout


@pytest.mark.parametrize(
    "where",
    ["ws/app/.venv-extra", "ws/some app/svc/env", "home/.venvs/tool"],
)
def test_tier_4_keeps_uv_python_while_a_venv_not_named_dotvenv_uses_it(tmp_path, where):
    # Tier 4 deletes only dirs named .venv, so these venvs survive the run and
    # would break if their interpreter went.
    interp = uv_python(tmp_path)
    v = make_venv(tmp_path / where, interp)
    r = run(tmp_path, "--dry-run", "--no-sizes", "4")
    assert r.returncode == 0, r.stderr
    uvpy = tmp_path / "home/.local/share/uv/python"
    assert f"keep    {uvpy}" in r.stdout
    assert str(v) in r.stdout.split(f"keep    {uvpy}")[1].splitlines()[0]
    assert f"would remove {uvpy}" not in r.stdout


@pytest.mark.skipif(os.geteuid() == 0, reason="root reads a mode-0 dir")
def test_tier_4_keeps_uv_python_when_the_venv_scan_fails(tmp_path):
    uv_python(tmp_path)
    locked = tmp_path / "ws/locked"
    locked.mkdir(parents=True)
    locked.chmod(0)
    try:
        r = run(tmp_path, "--dry-run", "--no-sizes", "4")
    finally:
        locked.chmod(0o755)
    assert r.returncode == 0, r.stderr
    uvpy = tmp_path / "home/.local/share/uv/python"
    assert f"keep    {uvpy}" in r.stdout
    assert "check failed" in r.stdout.split(f"keep    {uvpy}")[1].splitlines()[0]
    assert f"would remove {uvpy}" not in r.stdout


def test_tier_4_keeps_uv_python_when_its_path_cannot_be_resolved(tmp_path):
    uvpy = tmp_path / "home/.local/share/uv/python"
    uvpy.parent.mkdir(parents=True)
    uvpy.symlink_to(uvpy)  # a link loop: readlink -f fails
    r = run(tmp_path, "--dry-run", "--no-sizes", "4")
    assert r.returncode == 0, r.stderr
    assert f"keep    {uvpy}" in r.stdout
    assert "check failed" in r.stdout.split(f"keep    {uvpy}")[1].splitlines()[0]


def pnpm_node_modules(root):
    nm = root / "node_modules"
    (nm / ".pnpm").mkdir(parents=True)
    os.utime(nm, (OLD, OLD))
    return nm


def test_tier_3_does_not_prune_while_pnpm_runs(tmp_path):
    bindir, log = stub_tools(tmp_path)
    nm = pnpm_node_modules(tmp_path / "ws/app")
    busy = tmp_path / "busy/pnpm"
    busy.parent.mkdir()
    busy.write_text("sleep 30\n")
    proc = subprocess.Popen(["sh", str(busy)])
    try:
        r = run(tmp_path, "--no-sizes", "3", path=bindir)
    finally:
        proc.kill()
        proc.wait()
    assert r.returncode == 0, r.stderr
    assert not nm.exists()
    assert "(pnpm running)" in r.stdout[r.stdout.index("Tier 3"):]
    assert "pnpm store prune" not in (log.read_text() if log.exists() else "")


def test_tier_3_with_defer_asks_to_prune_once_deletes_finish(tmp_path):
    bindir, log = stub_tools(tmp_path)
    pnpm_node_modules(tmp_path / "ws/app")
    r = run(tmp_path, "--defer", "--no-sizes", "3", path=bindir)
    assert r.returncode == 0, r.stderr
    assert "run pnpm store prune once they finish" in r.stdout


def git(*args, cwd):
    subprocess.run(
        ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid",
         "-c", "commit.gpgsign=false", *args],
        cwd=cwd, check=True, capture_output=True,
    )


def test_tier_3_prunes_the_pnpm_store_after_removing_an_agent_worktree(tmp_path):
    bindir, log = stub_tools(tmp_path)
    repo = tmp_path / "ws/repo"
    repo.mkdir(parents=True)
    git("init", "-q", "-b", "main", cwd=repo)
    (repo / ".gitignore").write_text("node_modules/\n.claude/\n")
    git("add", ".gitignore", cwd=repo)
    git("commit", "-q", "-m", "init", cwd=repo)
    wt = repo / ".claude/worktrees/agent-1"
    git("worktree", "add", "-q", "-b", "agent-1", str(wt), cwd=repo)
    pnpm_node_modules(wt)
    index = repo / ".git/worktrees/agent-1/index"
    os.utime(index, (OLD, OLD))
    r = run(tmp_path, "--no-sizes", "3", path=bindir)
    assert r.returncode == 0, r.stderr
    assert not wt.exists()
    out = r.stdout
    assert "1 pnpm-linked node_modules" in out
    # The prune comes after the worktree purge that freed the packages.
    assert out.rindex("pnpm store prune") > out.index("Tier 3: leftover agent worktrees")


def test_archive_transcripts_keeps_sessions_idle_less_than_a_week(tmp_path):
    # Idle past the 24h active cutoff but within SESSION_IDLE_H (168h by default).
    t = session(tmp_path, "-p", "s1", OLD)
    r = run(tmp_path, "archive", "--transcripts")
    assert r.returncode == 0, r.stderr
    assert t.exists()
    assert archives(tmp_path) == []


def test_archive_transcripts_idle_cutoff_can_be_lowered(tmp_path):
    t = session(tmp_path, "-p", "s1", OLD)
    r = run(tmp_path, "archive", "--transcripts", extra_env={"SESSION_IDLE_H": "24"})
    assert r.returncode == 0, r.stderr
    assert not t.exists()
    assert len(archives(tmp_path)) == 1


def test_archive_rejects_a_non_numeric_idle_cutoff(tmp_path):
    t = session(tmp_path, "-p", "s1", OLD)
    r = run(tmp_path, "archive", "--transcripts", extra_env={"SESSION_IDLE_H": "1w"})
    assert r.returncode == 2
    assert "SESSION_IDLE_H must be a whole number" in r.stderr
    assert t.exists()
    assert archives(tmp_path) == []


def test_tiers_ignore_the_archive_idle_cutoff(tmp_path):
    r = run(tmp_path, "--dry-run", "1", extra_env={"SESSION_IDLE_H": "1w"})
    assert r.returncode == 0, r.stderr
    assert "SESSION_IDLE_H" not in r.stderr


def stale_agent_worktree(tmp_path):
    """A repo with one agent worktree that Tier 3 may remove."""
    repo = tmp_path / "ws/repo"
    repo.mkdir(parents=True)
    git("init", "-q", "-b", "main", cwd=repo)
    (repo / ".gitignore").write_text("node_modules/\n.venv/\n.claude/\n")
    git("add", ".gitignore", cwd=repo)
    git("commit", "-q", "-m", "init", cwd=repo)
    wt = repo / ".claude/worktrees/agent-1"
    git("worktree", "add", "-q", "-b", "agent-1", str(wt), cwd=repo)
    index = repo / ".git/worktrees/agent-1/index"
    os.utime(index, (OLD, OLD))
    return wt


def test_tier_4_dry_run_ignores_venvs_of_worktrees_tier_3_would_remove(tmp_path):
    # A real run removes the worktree in Tier 3 first, so its venv no longer
    # keeps the interpreter; the dry run must report the same outcome.
    interp = uv_python(tmp_path)
    wt = stale_agent_worktree(tmp_path)
    make_venv(wt / ".venv", interp)
    r = run(tmp_path, "--dry-run", "--no-sizes", "3", "4")
    assert r.returncode == 0, r.stderr
    assert f"would remove {wt}" in r.stdout
    assert f"would remove {tmp_path / 'home/.local/share/uv/python'}" in r.stdout


@pytest.mark.skipif(os.geteuid() == 0, reason="root ignores directory permissions")
def test_tier_4_failed_venv_purge_stops_before_uv_python(tmp_path):
    # The uv check skips the venvs this run removes (PURGED_VENVS); that is only
    # safe while a failed removal ends the run (set -e) before the check.
    interp = uv_python(tmp_path)
    v = venv(tmp_path, "idle", interp, OLD)
    v.chmod(0o555)  # rm -rf cannot unlink pyvenv.cfg, so the venv survives
    try:
        r = run(tmp_path, "--no-sizes", "4")
    finally:
        v.chmod(0o755)
    assert r.returncode != 0
    assert (v / "pyvenv.cfg").exists()
    assert (tmp_path / "home/.local/share/uv/python").exists()


def test_tier_4_scans_a_symlinked_workspaces_root(tmp_path):
    interp = uv_python(tmp_path)
    real = tmp_path / "real-ws"
    real.mkdir()
    (tmp_path / "ws").symlink_to(real)
    make_venv(real / "proj" / "env", interp)
    r = run(tmp_path, "--dry-run", "--no-sizes", "4")
    assert r.returncode == 0, r.stderr
    assert f"keep    {tmp_path / 'home/.local/share/uv/python'}" in r.stdout


def with_subagents(transcript, age):
    """Give the session of `transcript` one subagent transcript last written at `age`."""
    d = transcript.with_suffix("")
    sub = d / "subagents"
    sub.mkdir()
    (sub / "agent-a.jsonl").write_text('{"x":1}\n')
    for p in (sub / "agent-a.jsonl", sub, d):
        os.utime(p, (age, age))
    return sub


def register_live(tmp_path, sid):
    """Register `sid` as open in a running Claude process (here: this test's own pid)."""
    reg = tmp_path / "claude" / "sessions"
    reg.mkdir(exist_ok=True)
    (reg / f"{os.getpid()}.json").write_text(
        f'{{"pid":{os.getpid()},"sessionId":"{sid}","cwd":"/x"}}'
    )


def subagent_archives(tmp_path):
    return sorted((tmp_path / "ws/.claude-archive/subagents").rglob("*.zst"))


@pytest.mark.parametrize("cutoff", [None, "0"])
def test_archive_subagents_keeps_a_session_whose_process_is_alive(tmp_path, cutoff):
    live = with_subagents(session(tmp_path, "-p", "live", IDLE), IDLE)
    ended = with_subagents(session(tmp_path, "-p", "ended", IDLE), IDLE)
    register_live(tmp_path, "live")
    env = {"SESSION_IDLE_H": cutoff} if cutoff else {}
    r = run(tmp_path, "archive", extra_env=env)
    assert r.returncode == 0, r.stderr
    assert (live / "agent-a.jsonl").exists()
    assert not ended.exists()
    [a] = subagent_archives(tmp_path)
    assert a.name.startswith("ended.")
    assert "1 active kept" in r.stdout


def test_archive_subagents_dry_run_leaves_out_a_session_whose_process_is_alive(tmp_path):
    with_subagents(session(tmp_path, "-p", "live", IDLE), IDLE)
    register_live(tmp_path, "live")
    r = run(tmp_path, "archive", "--dry-run")
    assert r.returncode == 0, r.stderr
    assert "would archive" not in r.stdout


# What a failed or half-finished write leaves behind, e.g. on a full disk.
BROKEN_RECORDS = ["", '{"pid":1', '{"pid":1,"sess', '{"pid":1,"sessionId":"s', '{"sessionId":"x"}']


@pytest.mark.parametrize("record", BROKEN_RECORDS)
@pytest.mark.parametrize("flags", [[], ["--dry-run"]])
def test_archive_keeps_everything_while_a_running_process_has_a_broken_record(
    tmp_path, record, flags
):
    t = session(tmp_path, "-p", "s1", IDLE)
    sub = with_subagents(t, IDLE)
    reg = tmp_path / "claude" / "sessions"
    reg.mkdir()
    (reg / f"{os.getpid()}.json").write_text(record)
    r = run(tmp_path, "archive", "--transcripts", *flags)
    assert r.returncode == 0, r.stderr
    assert t.exists()
    assert (sub / "agent-a.jsonl").exists()
    assert archives(tmp_path) == subagent_archives(tmp_path) == []
    assert "would" not in r.stdout
    assert f"sessions/{os.getpid()}.json" in r.stdout
    assert "every session is kept" in r.stdout


def test_archive_ignores_a_broken_record_of_an_ended_process(tmp_path):
    sub = with_subagents(session(tmp_path, "-p", "s1", IDLE), IDLE)
    ended = subprocess.Popen(["true"])
    ended.wait()
    reg = tmp_path / "claude" / "sessions"
    reg.mkdir()
    (reg / f"{ended.pid}.json").write_text("")
    (reg / "notes.json").write_text("")
    r = run(tmp_path, "archive")
    assert r.returncode == 0, r.stderr
    assert not sub.exists()
    assert "every session is kept" not in r.stdout


@pytest.mark.parametrize("broken", [False, True])
def test_archive_subagents_keeps_a_session_resumed_while_packing(tmp_path, broken):
    # The session registers as live only once zstd runs, after the first check.
    sub = with_subagents(session(tmp_path, "-p", "s1", IDLE), IDLE)
    reg = tmp_path / "claude" / "sessions"
    reg.mkdir()
    record = reg / f"{os.getpid()}.json"
    entry = "" if broken else f'{{"pid":{os.getpid()},"sessionId":"s1"}}'
    bindir = tmp_path / "bin"
    bindir.mkdir()
    stub = bindir / "zstd"
    stub.write_text(
        f"#!/bin/sh\nprintf '%s' '{entry}' > '{record}'\n"
        f'exec {shutil.which("zstd")} "$@"\n'
    )
    stub.chmod(0o755)
    r = run(tmp_path, "archive", path=bindir)
    assert r.returncode == 0, r.stderr
    assert record.exists()
    assert (sub / "agent-a.jsonl").exists()
    assert subagent_archives(tmp_path) == []


def stale_node_modules(parent):
    nm = parent / "node_modules"
    nm.mkdir(parents=True)
    os.utime(nm, (OLD, OLD))
    return nm


@pytest.mark.parametrize("linked", [False, True])
def test_tiers_3_and_4_skip_a_claude_dir_inside_the_scanned_tree(tmp_path, linked):
    interp = uv_python(tmp_path)
    claude = tmp_path / "ws" / "claude-data"
    kept_nm = stale_node_modules(claude / "backup" / "proj")
    kept_venv = claude / "backup" / "proj" / ".venv"
    make_venv(kept_venv, interp)
    os.utime(kept_venv, (OLD, OLD))
    gone = stale_node_modules(tmp_path / "ws" / "other")
    configured = claude
    if linked:
        configured = tmp_path / "claude-link"
        configured.symlink_to(claude)
    r = run(
        tmp_path, "--no-sizes", "3", "4",
        path=stub_tools(tmp_path)[0],
        extra_env={"CLAUDE_CONFIG_DIR": str(configured)},
    )
    assert r.returncode == 0, r.stderr
    assert kept_nm.exists()
    assert kept_venv.exists()
    assert not gone.exists()
    # The skipped venv still counts as a user of the uv interpreters.
    assert (tmp_path / "home/.local/share/uv/python").exists()


@pytest.mark.parametrize("name", ["data[1]", "a\\b", "c*d", "e?f"])
def test_tier_3_takes_glob_characters_in_the_claude_dir_literally(tmp_path, name):
    ws = tmp_path / "ws"
    kept = stale_node_modules(ws / name / "backup")
    # Siblings the unescaped name would match as a pattern.
    gone = [stale_node_modules(ws / sibling) for sibling in ("data1", "ab", "cxd", "exf")]
    r = run(
        tmp_path, "--no-sizes", "3",
        path=stub_tools(tmp_path)[0],
        extra_env={"CLAUDE_CONFIG_DIR": str(ws / name)},
    )
    assert r.returncode == 0, r.stderr
    assert kept.exists()
    assert not any(g.exists() for g in gone)


def test_tier_3_skips_the_claude_dir_when_the_tree_root_is_a_link_with_a_slash(tmp_path):
    real = tmp_path / "real-ws"
    kept = stale_node_modules(real / "claude-data" / "backup")
    gone = stale_node_modules(real / "other")
    (tmp_path / "ws").symlink_to(real)
    r = run(
        tmp_path, "--no-sizes", "3",
        path=stub_tools(tmp_path)[0],
        extra_env={
            "WORKSPACES": f"{tmp_path / 'ws'}/",
            "CLAUDE_CONFIG_DIR": str(real / "claude-data"),
        },
    )
    assert r.returncode == 0, r.stderr
    assert kept.exists()
    assert not gone.exists()


def test_tier_1_keeps_the_codeburn_cache(tmp_path):
    cache = tmp_path / "home/.cache/codeburn"
    cache.mkdir(parents=True)
    (cache / "daily.json").write_text("{}")
    pip = tmp_path / "home/.cache/pip"
    pip.mkdir()
    r = run(tmp_path, "--no-sizes", "1", path=stub_tools(tmp_path)[0])
    assert r.returncode == 0, r.stderr
    assert (cache / "daily.json").exists()
    assert not pip.exists()


def test_help_lists_every_environment_variable(tmp_path):
    r = run(tmp_path, "--help")
    assert r.returncode == 0, r.stderr
    for name in (
        "WORKSPACES", "OFFLOAD_ROOT", "ARCHIVE_DIR", "SESSION_IDLE_H", "CLAUDE_CONFIG_DIR",
    ):
        assert f"{name}=<" in r.stdout

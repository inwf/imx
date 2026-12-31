import fcntl
import json
from pathlib import Path
import stat

import pexpect
import pytest

from test_workspaces import active, leave, saved, spawn_workspace, ws_rows


def workspace_files(sessions):
    return Path(sessions.environment["XDG_STATE_HOME"]) / "imx/workspaces"


def test_workspace_uses_private_xdg_state_and_rejects_overwrite(sessions):
    state = sessions.path / "custom state"
    client = spawn_workspace(sessions, state=state)
    client.expect_prompt()
    active(sessions)
    directory = workspace_files(sessions)
    assert directory == state / "imx/workspaces"
    assert not (sessions.home / ".local/state/imx/workspaces").exists()
    assert stat.S_IMODE(directory.stat().st_mode) == 0o700
    for suffix in ("json", "lock"):
        assert stat.S_IMODE((directory / f"dev.{suffix}").stat().st_mode) == 0o600
    first = (directory / "dev.json").read_bytes()
    assert len(first) < 4096
    assert sessions.run("ws", "rename", "dev", "next", check=False).returncode != 0
    leave(client)
    other = spawn_workspace(sessions, "other", state=state)
    other.expect_prompt()
    leave(other)
    second = (directory / "other.json").read_bytes()
    output = sessions.run("ws", "rename", "dev", "other", check=False)
    assert output.returncode != 0 and "WorkspaceAlreadyExists" in output.stderr
    assert (directory / "dev.json").read_bytes() == first
    assert (directory / "other.json").read_bytes() == second
    sessions.run("ws", "rename", "dev", "renamed")
    assert (directory / "renamed.json").read_bytes() == first
    sessions.run("ws", "rm", "renamed")
    assert [row["NAME"] for row in ws_rows(sessions)] == ["other"]
    assert len(sessions.sessions()) == 2


def test_xdg_omitted_uses_home_for_saved_workspaces(sessions):
    client = spawn_workspace(sessions)
    client.expect_prompt()
    leave(client)
    sessions.environment.pop("XDG_STATE_HOME")
    assert [row["NAME"] for row in ws_rows(sessions)] == ["dev"]


@pytest.mark.parametrize("rename,action", [(True, "\r"), (False, "t")])
def test_stale_picker_entry_does_not_recreate_a_workspace(sessions, rename, action):
    target = spawn_workspace(sessions, "build")
    target.expect_prompt()
    leave(target)
    client = spawn_workspace(sessions)
    client.expect_prompt()
    client.send("\x1bsk")
    client.expect_screen("Enter: open")
    client.expect_screen("  build")
    if rename:
        sessions.run("ws", "rename", "build", "renamed")
    else:
        sessions.run("ws", "rm", "build")
    client.send(action)
    client.expect_screen("WorkspaceNotFound")
    client.expect_screen("0: shell-2")
    assert not list(workspace_files(sessions).glob("build.*"))
    assert len(sessions.sessions()) == 2
    if rename:
        client.send("\x1b]")
        client.expect_screen("[renamed]")
        client.expect_screen("0: shell-1")
    leave(client)


def test_second_client_waits_for_the_first_committed_layout(sessions):
    sessions.run("ls")
    gate = sessions.home / ".local/state/imx/integration.lock"
    gate.touch(mode=0o600)
    with gate.open() as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        editor = spawn_workspace(sessions)
        editor.expect_screen("0: starting")
        viewer = spawn_workspace(sessions)
        assert viewer.expect([pexpect.EOF, pexpect.TIMEOUT], timeout=0.05) == 1
        assert not (workspace_files(sessions) / "dev.json").exists()
    editor.expect_prompt()
    viewer.expect_screen("[read]")
    assert len(sessions.sessions()) == 1
    leave(viewer)
    leave(editor)


def test_workspace_locks_disappear_with_each_client(sessions):
    editor = spawn_workspace(sessions)
    editor.expect_prompt()
    active(sessions)
    viewers = [spawn_workspace(sessions) for _ in range(3)]
    for client in viewers:
        client.expect_screen("[read]")
    assert ws_rows(sessions)[0]["CLIENTS"] == "4"
    viewers[1].close(force=True)
    editor.close(force=True)
    sessions.wait(lambda: ws_rows(sessions)[0]["CLIENTS"] == "2")
    assert "WorkspaceBusy" in sessions.run("ws", "rm", "dev", check=False).stderr
    replacement = spawn_workspace(sessions)
    replacement.expect_prompt()
    assert ws_rows(sessions)[0]["CLIENTS"] == "3"
    for child in (replacement, viewers[0], viewers[2]):
        leave(child)
    assert ws_rows(sessions)[0]["CLIENTS"] == "0"


def test_workspace_rejects_an_incompatible_whole_file_lock_without_spinning(sessions):
    client = spawn_workspace(sessions)
    client.expect_prompt()
    leave(client)
    with (workspace_files(sessions) / "dev.lock").open("r+") as lock:
        fcntl.lockf(lock, fcntl.LOCK_EX)
        blocked = spawn_workspace(sessions)
        blocked.expect("WorkspaceBusy", timeout=3)
        blocked.expect(pexpect.EOF)
    assert ws_rows(sessions)[0]["ONLINE"] == "1"


@pytest.mark.parametrize("damage", ["truncated", "future", "duplicate", "missing_focus", "geometry", "id", "oversize"])
def test_invalid_workspace_never_replaces_a_valid_session_or_another_layout(sessions, damage):
    client = spawn_workspace(sessions)
    client.expect_prompt()
    leave(client)
    original = saved(sessions)
    path = workspace_files(sessions) / "broken.json"
    if damage == "future":
        original["version"] += 1
    if damage == "duplicate":
        original["panes"] *= 2
        original["geometry"]["boxes"] = [[0, 0, 50, 24], [50, 0, 100, 24]]
    if damage == "missing_focus":
        original["focus"] = 100
    if damage == "geometry":
        original["geometry"]["boxes"][0][0] = 65535
    if damage == "id":
        original["panes"][0]["session_id"] = "../" * 10 + "aa"
    contents = json.dumps(original)
    if damage == "truncated":
        contents = contents[:-5]
    if damage == "oversize":
        contents += " " * (1024 * 1024)
    path.write_text(contents)
    path.chmod(0o600)
    rows = ws_rows(sessions)
    assert [row["NAME"] for row in rows] == ["broken", "dev"]
    assert rows[0]["UPDATED"] == "invalid"
    assert rows[1]["ONLINE"] == "1"
    before = sessions.sessions()
    bad = spawn_workspace(sessions, "broken")
    bad.expect(pexpect.EOF)
    bad.close()
    assert bad.exitstatus != 0
    assert path.read_text() == contents
    assert sessions.sessions() == before
    sessions.run("ws", "rm", "broken")
    assert not path.exists()


@pytest.mark.parametrize("kind", ["symlink", "hardlink", "permissions", "lock_symlink", "directory_symlink"])
def test_workspace_rejects_unsafe_storage(sessions, kind):
    client = spawn_workspace(sessions)
    client.expect_prompt()
    leave(client)
    directory = workspace_files(sessions)
    target = directory / "dev.json"
    before = target.read_bytes()
    if kind == "directory_symlink":
        original = directory.with_name("saved")
        directory.rename(original)
        directory.symlink_to(original, target_is_directory=True)
    elif kind == "lock_symlink":
        lock = directory / "dev.lock"
        lock.unlink()
        lock.symlink_to(target)
    elif kind == "permissions":
        target.chmod(0o644)
    else:
        original = directory / "saved"
        target.rename(original)
        if kind == "hardlink":
            target.hardlink_to(original)
        else:
            target.symlink_to(original)
    assert sessions.run("ws", "rm", "dev", check=False).returncode != 0
    unsafe = spawn_workspace(sessions)
    unsafe.expect(pexpect.EOF)
    unsafe.close()
    assert unsafe.exitstatus != 0
    assert target.read_bytes() == before

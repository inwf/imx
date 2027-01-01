from contextlib import contextmanager
import fcntl
import io
import json
import os
import socket
import struct
import time
import uuid

import pexpect
import pytest

from conftest import ScreenProcess
from test_rename import request_failure
from test_workspaces import attach, leave, saved, spawn_workspace, ws_rows


@contextmanager
def managed(sessions, *arguments):
    """Run a pane's client against a real PTY and capture its control messages."""
    address = f"imx-test-{uuid.uuid4().hex}"
    with socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET) as listener:
        listener.bind("\0" + address)
        listener.listen()
        listener.settimeout(5)
        command = list(arguments) if arguments[0] == "attach" else ["__workspace", *arguments]
        child = ScreenProcess(
            str(sessions.binary), command, cwd=str(sessions.path),
            env=dict(sessions.environment, IMX_PANE=address, IMX_WORKSPACE=address, IMX_PANE_READ_ONLY="1",
                     IMX_PANE_BINDING="1"),
            dimensions=(12, 60), encoding="utf-8", timeout=5,
        )
        sessions.clients.append(child)
        control, _ = listener.accept()
        with control:
            control.settimeout(5)
            yield child, control, json.loads(control.recv(8192))


def test_managed_session_names_and_switch_notifications(sessions):
    sessions.spawn("shell-1")
    with managed(sessions, "attach", "shell-2") as (child, control, state):
        assert state["session"] == "shell-2"
        assert not state["read_only"]
        child.expect_prompt()
        child.sendline("imx rename editor")
        renamed = json.loads(control.recv(8192))
        assert renamed == {**state, "session": "editor"}
        child.sendline("imx attach target")
        switched = json.loads(control.recv(8192))
        assert switched["session"] == "target"
        assert switched["session_id"] != state["session_id"]
        assert (sessions.runtime / f"identity-{switched['session_id']}.name").read_text() == "target\n"
        child.sendline("imx read editor")
        observed = json.loads(control.recv(8192))
        assert observed == {**renamed, "read_only": True, "requested_read_only": True}


def test_workspace_restore_follows_identity_and_does_not_resize_an_existing_writer(sessions):
    with managed(sessions, "attach", "shell-2") as (child, _, state):
        child.expect_prompt()
        child.send("\x1b\\")
        child.expect(pexpect.EOF)
    name = state["session"]
    sessions.run("rename", name, "original")
    sessions.spawn(name)
    with managed(sessions, "restore", state["session_id"]) as (writer, _, restored):
        assert restored == {**state, "session": "original"}
        pid = next(s["PID"] for s in sessions.sessions() if s["NAME"] == "original")

        def tty_size():
            with open(f"/proc/{pid}/fd/0", "rb") as tty:
                return os.get_terminal_size(tty.fileno())

        writer.setwinsize(20, 100)
        sessions.wait(lambda: tty_size() == (100, 20))
        with managed(sessions, "restore", state["session_id"]) as (_, _, observer):
            assert observer == {**restored, "read_only": True}
            assert tty_size() == (100, 20)
        with managed(sessions, "takeover", state["session_id"]) as (_, _, takeover):
            assert takeover == restored
            assert tty_size() == (60, 12)


@pytest.mark.parametrize("mode", [2, 3, 4])
def test_workspace_rejects_an_unrelated_session_before_resizing_or_terminating_it(sessions, mode):
    child = sessions.spawn("dev")
    sid = "a" * 32
    body = struct.pack("<HH", 20, 10) + b"dev\0/\0/bin/sh\0TERM=xterm\0"
    assert request_failure(sessions, "dev", 26, bytes([mode]) + sid.encode() + body) == b"SessionNotFound"
    target = json.dumps({"name": "dev", "expected_id": sid}).encode()
    assert request_failure(sessions, "dev", 27, target) == b"SessionNotFound"
    assert "22 78" in sessions.command(child, "stty size")


def test_workspace_drain_waits_for_input_across_independent_channels(sessions):
    with managed(sessions, "attach", "shell-2") as (child, control, _):
        child.expect_prompt()
        setup = "stty raw -echo; printf 'DRAIN_%s' READY; exec cat > received\n"
        child.send(setup)
        child.expect_screen("DRAIN_READY")
        packet = "a" * 32768 + "\x1b["
        control.sendall(b"drain" + struct.pack("<Q", len(setup) + len(packet)))
        child.send(packet)
        child.expect(pexpect.EOF)
        path = sessions.path / "received"
        sessions.wait(lambda: path.exists() and path.stat().st_size == len(packet))
        assert path.read_bytes() == packet.encode()


def test_workspaces_create_independent_shells_concurrently(sessions):
    sessions.spawn("shell-1")
    existing = sessions.sessions()[0]
    gate = sessions.home / ".local/state/imx/integration.lock"
    names = ["one", "two", "three", "four"]
    with gate.open() as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        clients = [spawn_workspace(sessions, name) for name in names]
        for child in clients:
            child.expect_prompt()
    for child in clients:
        leave(child)
    assert sessions.sessions() == [existing]
    records = [saved(sessions, name)["panes"][0] for name in names]
    assert all(r["session_id"] is None and not r["session"] for r in records)


def test_workspace_switch_and_close_follow_renamed_session(sessions):
    child = spawn_workspace(sessions)
    child.expect_prompt()
    child.sendline("imx attach target")
    child.expect_screen("0: target")
    child.sendline("printf 'target-%s\\n' ready")
    child.expect_screen("target-ready")
    leave(child)
    record = saved(sessions)["panes"][0]
    assert record["session"] == "target"
    sessions.run("rename", "target", "renamed")
    replacement = sessions.spawn("target")
    # 恢复已有终端不需要持有 shell 集成锁，也不会重写启动脚本。
    with (sessions.home / ".local/state/imx/integration.lock").open() as gate:
        fcntl.flock(gate, fcntl.LOCK_EX)
        restored = spawn_workspace(sessions)
        restored.expect_screen("0: renamed")
    restored.expect_screen("target-ready")
    restored.send("\x1bw")
    restored.expect_screen("Terminate session renamed")
    restored.send("\r")
    restored.expect(pexpect.EOF)
    assert {s["NAME"] for s in sessions.sessions()} == {"target"}
    assert "ALIVE" in sessions.command(replacement, "printf 'ALIVE\\n'")


def test_reused_name_cannot_restore_or_close_an_unrelated_session(sessions):
    child = spawn_workspace(sessions)
    child.expect_prompt()
    attach(child, "shell-1")
    leave(child)
    sessions.run("kill", "shell-1")
    replacement = sessions.spawn("shell-1")
    before = sessions.sessions()
    assert ws_rows(sessions)[0]["ONLINE"] == "0"
    restored = spawn_workspace(sessions)
    restored.expect_screen("Session ended")
    restored.send("\x1bw")
    restored.expect(pexpect.EOF)
    assert sessions.sessions() == before
    assert "ALIVE" in sessions.command(replacement, "printf 'ALIVE\\n'")


@contextmanager
def switch_with_pending_paste(sessions, output_bytes=0):
    other = spawn_workspace(sessions, "ops")
    other.expect_prompt()
    leave(other)
    child = spawn_workspace(sessions)
    child.expect_prompt()
    attach(child, "paste")
    child.sendline("stty raw -echo; printf '\\033[?2004hPASTE_%s' READY; "
                   "while [[ ! -e drain ]]; do sleep 0.01; done; "
                   f"printf '%*s' {output_bytes} ''; exec cat >received")
    child.expect_screen("PASTE_READY")
    packet = "\x1b[200~" + "x" * (384 * 1024) + "\x1b[201~"
    try:
        child.send(packet + "\x1b]")
        child.wait_screen(lambda: "[ops]" in child.screen.display[-1])
        child.expect_screen("0: shell ")
        yield child, packet
    finally:
        (sessions.path / "drain").touch()


@pytest.mark.parametrize("output_bytes,delay", [(0, 0), (512 * 1024, 0), (0, 12)],
                         ids=["read-first", "write-first", "reader-paused"])
def test_switch_workspace_drains_a_large_paste(sessions, output_bytes, delay):
    with switch_with_pending_paste(sessions, output_bytes) as (child, packet):
        if delay:
            # 旧连接曾在切换 10 秒后被强制关闭。期间新工作区必须能处理输入。
            child.sendline("printf 'new-%s\\n' responsive")
            child.expect_screen("new-responsive", timeout=2)
            time.sleep(delay)
    path = sessions.path / "received"
    # 切换已在放行前完成。Debug 后台逐字处理 512 KiB 输出可能需要十几秒。
    sessions.wait(lambda: path.exists() and path.stat().st_size >= len(packet), timeout=30)
    assert path.read_bytes() == packet.encode()
    leave(child)
    sessions.wait(lambda: all(s["CLIENTS"] == "0" for s in sessions.sessions()))


def test_takeover_drains_pending_paste_in_background_workspace(sessions):
    with switch_with_pending_paste(sessions) as (child, packet):
        replacement = spawn_workspace(sessions, takeover=True)
        replacement.expect_screen("[dev]")
        child.sendline("printf 'still-%s\\n' responsive")
        child.expect_screen("still-responsive")
        assert "[ops]" in child.screen.display[-1]
    path = sessions.path / "received"
    sessions.wait(lambda: path.exists() and path.stat().st_size >= len(packet), timeout=30)
    assert path.read_bytes() == packet.encode()
    replacement.expect_screen("0: paste ")
    leave(replacement)
    leave(child)


@pytest.mark.parametrize("cancel", [False, True])
def test_exit_with_pending_paste_waits_for_delivery_or_explicit_cancel(sessions, cancel):
    with switch_with_pending_paste(sessions) as (child, packet):
        output = io.StringIO()
        child.logfile_read = output
        child.send("\x1bsl")
        child.expect_screen("Ctrl+C to discard", timeout=4)
        # xterm 在 modifyOtherKeys 模式下把 Ctrl+C 编码为 CSI 27;5;99~。
        before_prompt = output.getvalue().partition("Ctrl+C to discard")[0]
        assert before_prompt.rfind("\x1b[>4;0m") > before_prompt.rfind("\x1b[>4;2m")
        if cancel:
            child.send("\x03")
            child.expect(pexpect.EOF, timeout=3)
    if not cancel:
        child.expect(pexpect.EOF)
        path = sessions.path / "received"
        sessions.wait(lambda: path.exists() and path.stat().st_size >= len(packet))
        assert path.read_bytes() == packet.encode()
    child.close()
    assert child.exitstatus == (1 if cancel else 0)
    sessions.wait(lambda: all(s["CLIENTS"] == "0" for s in sessions.sessions()))

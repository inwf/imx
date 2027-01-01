import os
import signal

import psutil

from test_workspaces import active, attach, leave, spawn_workspace


def sizes(sessions):
    result = {}
    for row in sessions.sessions():
        with open(f"/proc/{row['PID']}/fd/0", "rb") as tty:
            result[row["NAME"]] = os.get_terminal_size(tty.fileno())
    return result


def stamp(child, label):
    child.sendline(f"printf '\\033[2J\\033[H\\033[32mpreview-%s\\033[0m\\n' {label}")
    child.expect_screen(f"preview-{label}")


def test_picker_streams_selected_layout_and_session_without_attaching_or_resizing(sessions):
    ops = spawn_workspace(sessions, "ops", cols=120, rows=32)
    ops.expect_prompt()
    attach(ops, "shell-1")
    stamp(ops, "left")
    ops.send("\x1bd")
    ops.expect_screen("1: shell ")
    attach(ops, "shell-2", 1)
    stamp(ops, "right")
    dev = spawn_workspace(sessions)
    dev.expect_prompt()
    before = sessions.sessions()
    original_sizes = sizes(sessions)

    dev.send("\x1bsj")
    dev.expect_screen("Workspaces")
    dev.expect_screen("preview-left")
    dev.expect_screen("preview-right")
    rows = dev.screen.display
    assert any("preview-left" in row[:50] for row in rows)
    assert any("preview-right" in row[50:] for row in rows)
    stamp(ops, "updated")
    dev.expect_screen("preview-updated")
    assert sessions.sessions() == before
    assert sizes(sessions) == original_sizes

    dev.send("\t")
    dev.expect_screen("Enter: split right")
    dev.expect_screen("preview-left")
    assert not any("preview-updated" in row for row in dev.screen.display)
    dev.send("j")
    dev.expect_screen("preview-updated")
    stamp(ops, "changed")
    dev.expect_screen("preview-changed")
    assert sessions.sessions() == before
    assert sizes(sessions) == original_sizes
    dev.send("q")
    dev.wait_screen(lambda: "[dev]" in dev.screen.display[-1])
    leave(dev)
    leave(ops)


def test_picker_remains_responsive_when_one_preview_backend_stalls(sessions):
    ops = spawn_workspace(sessions, "ops")
    ops.expect_prompt()
    attach(ops, "shell-1")
    ops.send("\x1bd")
    ops.expect_screen("1: shell ")
    attach(ops, "shell-2", 1)
    stamp(ops, "responsive")
    leave(ops)
    pid = next(s["PID"] for s in sessions.sessions() if s["NAME"] == "shell-1")
    backend = psutil.Process(int(pid)).ppid()
    dev = spawn_workspace(sessions)
    dev.expect_prompt()
    os.kill(backend, signal.SIGSTOP)
    try:
        dev.send("\x1bsj")
        dev.expect_screen("preview-responsive", timeout=2)
        dev.send("q")
        dev.wait_screen(lambda: "[dev]" in dev.screen.display[-1], timeout=2)
    finally:
        os.kill(backend, signal.SIGCONT)
    leave(dev)


def test_workspace_preview_rejects_name_reuse_after_listing(sessions):
    ops = spawn_workspace(sessions, "ops")
    ops.expect_prompt()
    attach(ops, "shell-1")
    stamp(ops, "original")
    leave(ops)
    dev = spawn_workspace(sessions)
    dev.expect_prompt()
    dev.send("\x1bs")
    dev.expect_screen("Workspaces")
    sessions.run("rename", "shell-1", "renamed")
    replacement = sessions.spawn("shell-1")
    stamp(replacement, "unrelated")
    dev.send("j")
    dev.expect_screen("Unavailable")
    assert not any("preview-unrelated" in row for row in dev.screen.display)
    dev.send("q")
    dev.wait_screen(lambda: "[dev]" in dev.screen.display[-1])
    dev.send("\x1bsj")
    dev.expect_screen("preview-original")
    dev.send("q")
    dev.wait_screen(lambda: "[dev]" in dev.screen.display[-1])
    leave(dev)


def test_preview_survives_resize_and_closes_its_descriptors(sessions):
    source = sessions.spawn("alpha")
    stamp(source, "start")
    dev = spawn_workspace(sessions)
    dev.expect_prompt()
    active(sessions)
    process = psutil.Process(dev.pid)
    descriptors = process.num_fds()
    dev.send("\x1bs\t")
    dev.expect_screen("preview-start")
    dev.setwinsize(3, 9)
    dev.wait_screen(lambda: dev.screen.columns == 9)
    dev.setwinsize(16, 55)
    dev.expect_screen("preview-start")
    stamp(source, "resized")
    dev.expect_screen("preview-resized")
    dev.send("q")
    dev.wait_screen(lambda: "[dev]" in dev.screen.display[-1])
    sessions.wait(lambda: process.num_fds() == descriptors)
    leave(dev)


def test_session_picker_follows_previewed_identity_after_rename(sessions):
    original = sessions.spawn("alpha")
    stamp(original, "original")
    dev = spawn_workspace(sessions)
    dev.expect_prompt()
    dev.send("\x1bs\t")
    dev.expect_screen("preview-original")
    sessions.run("rename", "alpha", "renamed")
    replacement = sessions.spawn("alpha")
    stamp(replacement, "replacement")
    dev.send("\r")
    dev.expect_screen("1: renamed [read]")
    dev.expect_screen("preview-original")
    assert not any("preview-replacement" in row for row in dev.screen.display)
    leave(dev)
    dev = spawn_workspace(sessions)
    dev.expect_screen("1: renamed [read]")
    dev.expect_screen("preview-original")
    leave(dev)


def test_session_picker_keeps_detached_slot_when_selection_ends(sessions):
    source = sessions.spawn("alpha")
    stamp(source, "old")
    dev = spawn_workspace(sessions)
    dev.expect_prompt()
    dev.send("\x1bd")
    dev.expect_screen("1: shell ")
    attach(dev, "shell-2", 1)
    leave(dev)
    dev = spawn_workspace(sessions)
    dev.expect_screen("1: shell-2")
    dev.send("\x1b\\")
    dev.expect_screen("Detached")
    dev.send("s")
    dev.expect_screen("preview-old")
    sessions.run("kill", "alpha")
    replacement = sessions.spawn("alpha")
    stamp(replacement, "new")
    dev.send("\r")
    dev.expect_screen("SessionNotFound")
    dev.expect_screen("Detached")
    dev.send("\r")
    # 分离时标题仍有会话名，等恢复后的 shell 真正响应再离开。
    dev.sendline("printf 'resumed-%s\\n' connection")
    dev.expect_screen("resumed-connection")
    dev.expect_screen("1: shell-2")
    leave(dev)

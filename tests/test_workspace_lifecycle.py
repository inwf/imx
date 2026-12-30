import fcntl
import os
import select
import signal
import subprocess
import termios
import time

import psutil
import pytest

from test_panes import PaneTerminal


@pytest.mark.parametrize("nonblocking", [False, True])
def test_workspace_restores_shared_terminal_descriptor(sessions, nonblocking):
    master, slave = os.openpty()
    try:
        termios.tcsetwinsize(slave, (24, 80))
        os.set_blocking(slave, not nonblocking)
        flags = fcntl.fcntl(slave, fcntl.F_GETFL)
        attrs = termios.tcgetattr(slave)
        with subprocess.Popen([sessions.binary], stdin=slave, stdout=slave, stderr=slave,
                              cwd=sessions.path, env=sessions.environment, start_new_session=True) as workspace:
            try:
                assert select.select([master], [], [], 5)[0]
                assert not os.get_blocking(slave)
                workspace.send_signal(signal.SIGTERM)
                assert workspace.wait(timeout=5) == 0
            finally:
                if workspace.poll() is None:
                    workspace.kill()
        assert termios.tcgetattr(slave) == attrs
        assert fcntl.fcntl(slave, fcntl.F_GETFL) == flags
    finally:
        os.close(slave)
        os.close(master)


@pytest.mark.parametrize("rows, cols", [(0, 0), (30, 513), (257, 100)])
def test_temporary_invalid_resize_preserves_workspace(sessions, rows, cols):
    terminal = PaneTerminal(sessions, name=None)
    terminal.split()
    terminal.visible("1: shell")
    terminal.child.setwinsize(rows, cols)
    time.sleep(0.1)
    terminal.child.setwinsize(32, 120)
    terminal.screen.resize(lines=32, columns=120)
    terminal.wait(lambda: terminal.screen.display[0].count("┌") == 2 and terminal.screen.display[0].endswith("┐"))
    terminal.command("stty size", "right-size", "30 58\n")
    terminal.focus(0)
    terminal.command("stty size", "left-size", "30 58\n")


def test_early_pty_eof_does_not_block_other_panes(sessions):
    terminal = PaneTerminal(sessions, name=None)
    terminal.split()
    terminal.visible("1: shell")
    marker = sessions.path / "waiting"
    terminal.child.sendline("exec sh -c 'echo $$ >waiting; exec sleep 30' </dev/null >/dev/null 2>&1")
    terminal.wait(lambda: marker.exists() and marker.read_text().strip().isdigit())
    process = psutil.Process(int(marker.read_text()))
    try:
        sessions.wait(lambda: process.name() == "sleep")
        terminal.child.send("\x1b0printf responsive >result\r")
        sessions.wait(lambda: (sessions.path / "result").exists(), timeout=2)
        assert (sessions.path / "result").read_text() == "responsive"
    finally:
        if process.is_running():
            process.terminate()
    terminal.wait(lambda: "1: shell" not in terminal.screen.display[0])
    terminal.command("stty size", "remaining-size", "28 98\n")


def test_session_close_does_not_wait_for_startup_lock(sessions):
    terminal = PaneTerminal(sessions)
    with (sessions.runtime / "session-dev.lock").open("r") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        terminal.child.send("\x1bw")
        terminal.child.expect_screen("Terminate session dev and its programs?", timeout=1.5)
        terminal.child.send("\x1b[27u")
        terminal.child.wait_screen(lambda: "Terminate session" not in terminal.child.screen.display[-1])
    terminal.command("printf alive", "result", "alive")


def test_expired_escape_can_create_a_pane(sessions):
    config = sessions.home / ".config/imx/config.toml"
    config.parent.mkdir(parents=True)
    config.write_text("[keybindings]\nsplit_right = { key = 'Escape' }\n")
    terminal = PaneTerminal(sessions, name=None)
    terminal.child.send("\x1b")
    terminal.visible("1: shell")
    terminal.command("printf ready", "result", "ready")


def test_close_timeout_keeps_other_panes_usable(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.focus(0)
    backend = psutil.Process(int(sessions.sessions()[0]["PID"])).parent()
    terminal.child.send("\x1bw")
    terminal.visible("Terminate session dev and its programs?")
    backend.suspend()
    try:
        sessions.wait(lambda: backend.status() == psutil.STATUS_STOPPED)
        terminal.child.send("\r")
        terminal.focus(1)
        terminal.command("printf ready", "before-timeout", "ready")
        terminal.visible("SessionCloseTimeout")
        terminal.command("printf ready", "after-timeout", "ready")
    finally:
        backend.resume()
    terminal.command("printf ready", "after-resume", "ready")

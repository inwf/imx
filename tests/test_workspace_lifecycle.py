import fcntl
import os
import select
import signal
import subprocess
import termios
import time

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

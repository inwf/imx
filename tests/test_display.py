import io
import shlex
import signal

import pexpect
import psutil
import pyte
import pytest

from conftest import ScreenProcess
from test_prompt import setup_shell
from test_panes import PaneTerminal
from test_pane_resize import origin


@pytest.mark.parametrize("action", ["exit", "detach", "shortcut", "kill", "terminate"])
@pytest.mark.parametrize("modes", [
    "",
    "\\033[4;12r",
    "\\033[4;12r\\033[?6h",
    "\\033[?7l\\033[4h",
    "\\033(0\\033]8;;https://example.com\\033\\\\",
    "\\033]2;unfinished",
])
def test_return_to_outer_shell_restores_display(sessions, action, modes):
    rc, _ = setup_shell(sessions, "bash")
    capture = io.StringIO()
    outer = ScreenProcess(
        "/bin/bash", ["--noprofile", "--rcfile", str(rc), "-i"],
        env=sessions.environment, cwd=str(sessions.home), encoding="utf-8",
        dimensions=(24, 80), timeout=10,
    )
    sessions.clients.append(outer)
    outer.delaybeforesend = 0
    outer.logfile_read = capture
    outer.expect_prompt("BASE:~> ")
    outer.sendline("stty -echo; stty -g > ../before; imx attach dev")
    outer.expect_prompt("[dev] BASE:~> ")
    outer.sendline("stty -echo; PS1='INNER> '; PROMPT_COMMAND=")
    outer.expect_prompt("INNER> ")
    if action in ("exit", "detach"):
        command = "exit" if action == "exit" else "imx detach"
        outer.sendline(f"printf '{modes}'; {command}")
    else:
        ready = sessions.path / "mode-ready"
        outer.sendline(f"printf '{modes}'; touch {shlex.quote(str(ready))}; sleep 600")
        sessions.wait(ready.exists)
        if action == "shortcut":
            outer.send("\x1b\\")
        elif action == "kill":
            sessions.run("kill", "dev")
        else:
            frontend, = psutil.Process(outer.pid).children()
            frontend.send_signal(signal.SIGTERM)
    outer.expect_prompt("BASE:~> ")
    screen = pyte.HistoryScreen(80, 24)
    stream = pyte.Stream(screen)
    stream.feed(capture.getvalue())
    assert screen.cursor.y == 0
    assert screen.margins is None or screen.margins == (0, 23)
    assert screen.display[0].startswith("BASE:~> ")
    assert all(not row.strip() for row in screen.display[1:])
    assert any("INNER> " in "".join(cell.data for _, cell in sorted(row.items())) for row in screen.history.top)

    start = len(capture.getvalue())
    outer.sendline("stty -g > ../after; seq 1 30; printf '%100s\\n' WRAP_END; printf 'q#AFTER_EXIT\\nSECOND_LINE\\n'")
    outer.expect_exact("q#AFTER_EXIT\r\nSECOND_LINE\r\n")
    outer.expect_prompt("BASE:~> ")
    stream.feed(capture.getvalue()[start:])
    assert screen.cursor.y == 23
    assert screen.display[-1].startswith("BASE:~> ")
    assert any("WRAP_END" in row for row in screen.display)
    assert any("q#AFTER_EXIT" in row for row in screen.display)
    assert any("SECOND_LINE" in row for row in screen.display)
    assert (sessions.path / "before").read_text() == (sessions.path / "after").read_text()


@pytest.mark.parametrize("modes", [
    "\\033[4;12r\\033[?6h",
    "\\033[?7l\\033[4h",
    "\\033(0",
    "\\033]2;unfinished",
])
def test_switch_redraws_target_after_source_display_modes(sessions, modes):
    target = sessions.spawn("target")
    sessions.command(target, "printf '\\033[2J\\033[H\\033[1;31mTARGET_FIRST\\033[0m\\r\\nTARGET_SECOND\\r\\n'")
    target.send("\x1b\\")
    target.expect(pexpect.EOF)
    source = sessions.spawn("source")
    capture = io.StringIO()
    source.logfile_read = capture
    source.sendline(f"printf '{modes}'; imx attach target")
    source.expect_exact("TARGET_FIRST")
    source.expect_prompt("IMX_PROMPT> ")
    screen = pyte.Screen(80, 24)
    pyte.Stream(screen).feed(capture.getvalue())
    assert screen.display[1][1:].startswith("TARGET_FIRST")
    assert screen.display[2][1:].startswith("TARGET_SECOND")
    assert screen.buffer[1][1].bold
    assert screen.buffer[1][1].fg != "default"
    assert screen.margins is None or screen.margins == (0, 23)
    assert "SESSION=target" in sessions.command(source, "printf 'SESSION=%s\\n' \"$IMX_SESSION\"")


@pytest.mark.parametrize("rows, cols", [(12, 40), (40, 120)])
def test_detach_uses_resized_terminal_dimensions(sessions, rows, cols):
    child = sessions.spawn()
    child.setwinsize(rows, cols)
    sessions.wait(lambda: f"{rows - 2} {cols - 2}" in sessions.command(child, "stty size"))
    capture = io.StringIO()
    child.logfile_read = capture
    sessions.command(child, "printf '\\033[3;8r\\033[?6h\\033[?7l'")
    child.send("\x1b\\")
    child.expect(pexpect.EOF)
    screen = pyte.Screen(cols, rows)
    pyte.Stream(screen).feed(capture.getvalue())
    assert screen.cursor.y == 0
    assert screen.cursor.x == 0
    assert screen.margins is None or screen.margins == (0, rows - 1)


@pytest.mark.parametrize("shell", ["bash", "zsh", "fish"])
@pytest.mark.parametrize("action", ["exit", "detach", "shortcut"])
@pytest.mark.parametrize("number, direction", [(0, "right"), (1, "right"), (1, "down")])
@pytest.mark.parametrize("directory_name", [None, "d" * 39, "d" * 46])
def test_session_exit_returns_to_top_of_its_pane(sessions, shell, action, number, direction, directory_name):
    setup_shell(sessions, shell)
    terminal = PaneTerminal(sessions, initialize=False)
    if directory_name is not None:
        directory = sessions.home / directory_name
        directory.mkdir()
        terminal.child.sendline(f"cd {shlex.quote(str(directory))}; printf '\\nDISPLAY_DIRECTORY_READY\\n'")
        terminal.child.expect_screen("DISPLAY_DIRECTORY_READY")
    terminal.split(direction)
    terminal.visible("1: shell")
    width = 50 if direction == "right" else 100
    height = 30 if direction == "right" else 15

    def contents(number):
        left, top = origin(terminal, number)
        return [row[left + 1:left + width - 1] for row in terminal.screen.display[top + 1:top + height - 1]]

    def prompt_state(number):
        lines = contents(number)
        left, top = origin(terminal, number)
        cursor = terminal.screen.cursor
        x, y = cursor.x - left - 1, cursor.y - top - 1
        if cursor.hidden or not lines[0].strip() or not (0 <= x < width - 2 and 0 <= y < height - 2):
            return None
        text = "".join(lines)
        end = y * (width - 2) + x
        # 提示符末尾的空格填满一行时，光标可能等待换行，也可能已到下一行开头。
        if x == width - 3 and text[:end + 1].endswith("> "):
            end += 1
        if not text[:end].endswith("> "):
            return None
        return lines, end

    terminal.wait(lambda: "> " in "".join(contents(1)))
    terminal.child.send("\x0c")
    terminal.wait(lambda: prompt_state(1) is not None)
    expected = prompt_state(1)
    if number == 1:
        terminal.child.sendline("imx attach test")
        terminal.visible("1: test")
    else:
        terminal.focus(0)
    terminal.child.sendline("printf '\\033[10;1HSESSION_%s\\n' BOTTOM")
    terminal.visible("SESSION_BOTTOM")
    if action == "shortcut":
        terminal.child.send("\x1b\\")
    else:
        terminal.child.sendline("exit" if action == "exit" else "imx detach")
    terminal.visible(f"{number}: shell")
    terminal.wait(lambda: prompt_state(number) == expected)
    terminal.command("printf ready", "after-detach", "ready")

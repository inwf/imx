import copy
import io
import json
import shlex
import sys
import time

import pexpect
import psutil
import pytest

from conftest import ROOT, ScreenProcess, SessionEnvironment, TerminalScreen, TerminalStream


class PaneTerminal:
    def __init__(self, sessions, name="dev", initialize=True, child=None):
        self.sessions = sessions
        self.child = child if child is not None else sessions.spawn(name, initialize=initialize, rows=30, cols=100)
        if child is None and not initialize:
            self.child.sendline("printf '\\nPANE_%s\\n' READY")
            self.child.expect_screen("PANE_READY")
        self.capture = io.StringIO()
        self.child.logfile_read = self.capture
        rows, cols = self.child.getwinsize()
        self.screen = copy.deepcopy(self.child.screen) if isinstance(self.child, ScreenProcess) else TerminalScreen(cols, rows)
        self.stream = TerminalStream(self.screen)
        self.offset = 0

    def pump(self):
        try:
            self.child.read_nonblocking(65536, timeout=0.02)
        except pexpect.TIMEOUT:
            pass
        output = self.capture.getvalue()
        self.stream.feed(output[self.offset:])
        self.offset = len(output)

    def wait(self, condition):
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            self.pump()
            if condition():
                return
        raise AssertionError(f"终端状态未满足条件：{self.screen.display!r}\n{self.capture.getvalue()[-3000:]!r}")

    def visible(self, value):
        self.wait(lambda: any(value in row for row in self.screen.display))

    def confirm_termination(self, name, key="\r"):
        self.visible(f"Terminate session {name} and its programs?")
        self.child.send(key)

    def split(self, direction="right"):
        self.child.send("\x1bd" if direction == "right" else "\x1bD")

    def focused(self, number):
        self.wait(lambda: any(
            (column := row.find(f" {number}: ")) >= 0 and self.screen.buffer[line][column].bold
            for line, row in enumerate(self.screen.display)
        ))

    def focus(self, number):
        assert 0 <= number <= 9
        self.child.send(f"\x1b{number}")
        self.focused(number)

    def click(self, col, row=3):
        self.child.send(f"\x1b[<0;{col};{row}M\x1b[<0;{col};{row}m")

    def command(self, command, filename, expected):
        path = self.sessions.path / filename
        completed = self.sessions.path / f"done-{time.monotonic_ns()}"
        self.child.sendline(f"{command} > {shlex.quote(str(path))} && printf done > {shlex.quote(str(completed))}")
        self.wait(completed.exists)
        assert path.read_text() == expected, command


def test_bare_imx_opens_a_plain_shell_and_splits_without_sessions(sessions):
    sessions.environment["IMX_TEST_VALUE"] = "继承环境变量"
    terminal = PaneTerminal(sessions, name=None)
    terminal.visible("0: shell")
    assert terminal.screen.buffer[0][0].data == "┌"
    assert (sessions.home / ".config/imx/config.toml").is_file()
    terminal.command("pwd", "initial-directory", f"{sessions.path}\n")
    terminal.command("printf '%s|%s|%s' \"$IMX_TEST_VALUE\" \"$IMX_SESSION\" \"$IMX_SESSION_ID\"",
                     "initial-environment", "继承环境变量||")
    assert not sessions.sessions()
    terminal.child.sendline("imx")
    terminal.visible("No sessions.")
    terminal.child.expect_prompt("IMX_PROMPT> ")
    terminal.child.sendline("mkdir 'split here' && cd 'split here'")
    terminal.child.expect_prompt("IMX_PROMPT> ")
    terminal.split()
    terminal.visible("1: shell")
    terminal.command("pwd", "split-directory", f"{sessions.path}/split here\n")
    terminal.split("down")
    terminal.visible("2: shell")
    terminal.command("stty size", "lower-right", "13 48\n")
    terminal.focus(0)
    terminal.child.sendline("exit")
    terminal.wait(lambda: "0: shell" not in terminal.screen.display[0])
    terminal.focus(1)
    terminal.command("stty size", "remaining", "13 98\n")
    assert not sessions.sessions()


def test_bare_imx_lists_sessions_in_plain_pane_and_returns_after_detach(sessions):
    child = sessions.spawn(name=None, cols=180)
    child.sendline("imx attach dev")
    child.expect_screen("0: dev")
    child.expect_prompt()
    child.send("\x1b\\")
    child.expect_screen("0: shell")
    child.expect_prompt("IMX_PROMPT> ")
    sessions.wait(lambda: sessions.sessions()[0]["CLIENTS"] == "0")
    row = sessions.sessions()[0]
    listings = []
    for command in ("imx", "imx ls", "imx list"):
        output = sessions.command(child, f"printf '\\033[2J\\033[H'; {command}")
        header, session = output.splitlines()[:2]
        assert header.split() == ["NAME", "PID", "CLIENTS", "CREATED", "STATUS", "DIRECTORY"]
        assert session.split() == " ".join(row.values()).split()
        listings.append((header, session))
    assert listings[0] == listings[1] == listings[2]
    child.sendline("exit")
    child.expect(pexpect.EOF)
    assert sessions.sessions() == [row]


def test_panes_inherit_directory_and_attach_independent_sessions(sessions):
    terminal = PaneTerminal(sessions)
    directory = sessions.path / "current directory"
    directory.mkdir()
    sessions.command(terminal.child, f"cd {shlex.quote(str(directory))}")
    terminal.split()
    terminal.visible("1: shell")
    assert terminal.screen.buffer[0][50].fg == "969cd5"
    assert terminal.screen.buffer[0][54].fg == "969cd5"
    terminal.command("pwd", "right-directory", f"{directory}\n")
    terminal.command("printf '%s' \"$IMX_SESSION\"", "right-unattached", "")
    assert [row["NAME"] for row in sessions.sessions()] == ["dev"]

    terminal.child.sendline("imx attach test")
    terminal.visible("1: test")
    terminal.command("printf '%s' \"$IMX_SESSION\"", "right-session", "test")
    terminal.focus(0)
    terminal.command("printf '%s' \"$IMX_SESSION\"", "left-session", "dev")
    terminal.focus(1)
    terminal.child.send("\x1b\\")
    terminal.visible("1: shell")
    terminal.command("pwd", "detached-directory", f"{directory}\n")
    sessions.wait(lambda: {row["NAME"]: row["CLIENTS"] for row in sessions.sessions()} == {"dev": "1", "test": "0"})

    terminal.focus(0)
    terminal.child.send("\x1b\\")
    terminal.visible("0: shell")
    terminal.command("pwd", "left-detached-directory", f"{directory}\n")
    assert all(row["CLIENTS"] == "0" for row in sessions.sessions())


def test_nested_splits_resize_and_close_without_ending_sessions(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.split("down")
    terminal.visible("2: shell")
    terminal.command("stty size", "third-size", "13 48\n")
    terminal.child.sendline("exit")
    terminal.wait(lambda: all("2: shell" not in row for row in terminal.screen.display))
    terminal.command("stty size", "second-size", "28 48\n")
    terminal.screen.resize(lines=12, columns=40)
    terminal.child.setwinsize(12, 40)
    terminal.command("stty size", "small-size", "10 18\n")
    terminal.screen.resize(lines=30, columns=100)
    terminal.child.setwinsize(30, 100)
    terminal.command("stty size", "restored-size", "28 48\n")
    terminal.child.close(force=True)
    sessions.wait(lambda: sessions.sessions()[0]["CLIENTS"] == "0")
    assert sessions.sessions()[0]["NAME"] == "dev"


def test_configured_split_shortcuts(sessions):
    path = sessions.home / ".config/imx/config.toml"
    path.parent.mkdir(parents=True)
    path.write_text("[keybindings]\nsplit_right = { key = 'F6' }\nsplit_down = { key = 'F7' }\n")
    terminal = PaneTerminal(sessions)
    terminal.child.send("\x1b[17~")
    terminal.visible("1: shell")
    terminal.child.send("\x1b[18~")
    terminal.visible("2: shell")


@pytest.mark.parametrize("right, down", [
    ("\x1bd", "\x1bD"),
    ("\x1b[100;3u", "\x1b[100;4u"),
    ("\x1b[27;3;100~", "\x1b[27;4;68~"),
])
def test_default_split_shortcuts_across_terminal_encodings(sessions, right, down):
    terminal = PaneTerminal(sessions)
    terminal.child.send(right)
    terminal.visible("1: shell")
    terminal.command("stty size", "right-size", "28 48\n")
    terminal.child.send(down)
    terminal.visible("2: shell")
    terminal.command("stty size", "down-size", "13 48\n")


def test_directional_focus_follows_pane_geometry_and_stays_at_edges(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.split("down")
    terminal.visible("2: shell")
    for direction, number in [("D", 0), ("C", 1), ("B", 2)]:
        terminal.child.send(f"\x1b[1;3{direction}")
        terminal.focused(number)
    terminal.focus(0)
    terminal.split("down")
    terminal.visible("3: shell")
    for direction, number in [("A", 0), ("C", 1), ("B", 2), ("D", 3), ("D", 3), ("B", 3), ("A", 0)]:
        terminal.child.send(f"\x1b[1;3{direction}")
        terminal.focused(number)
    terminal.command("printf '%s' \"$IMX_SESSION\"", "focused-session", "dev")


def test_numbered_focus_matches_titles_after_closing_panes(sessions):
    terminal = PaneTerminal(sessions)
    terminal.screen.resize(lines=90, columns=240)
    terminal.child.setwinsize(90, 240)
    terminal.split()
    terminal.visible("1: shell")
    for number, (source, direction) in enumerate([(1, "down"), (0, "down"), (0, "right"), (1, "right"), (2, "right"), (3, "right"), (0, "down"), (1, "down")], start=2):
        terminal.focus(source)
        terminal.split(direction)
        terminal.visible(f"{number}: shell")
    terminal.split()
    terminal.visible("10: shell")
    terminal.focus(9)
    terminal.child.send("\x1b[1;3C")
    terminal.focused(10)
    for number in range(10):
        terminal.focus(number)
    terminal.focus(1)
    terminal.child.send("\x1bw")
    terminal.wait(lambda: all(" 1: " not in row for row in terminal.screen.display))
    terminal.focus(9)
    terminal.child.send("\x1b1")
    terminal.command("printf ready", "missing-number", "ready")
    terminal.focused(9)
    terminal.focus(0)


def test_new_panes_reuse_the_smallest_available_number(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.split("down")
    terminal.visible("2: shell")
    identities = set()
    for iteration in range(12):
        terminal.focus(1)
        terminal.child.send("\x1bw")
        terminal.wait(lambda: all(" 1: " not in row for row in terminal.screen.display))
        terminal.visible("2: shell")
        terminal.focus(0)
        terminal.split("down")
        terminal.visible("1: shell")
        terminal.focus(2)
        terminal.focus(1)
        identity = sessions.path / f"pane-identity-{iteration}"
        terminal.child.sendline(f"printf '%s' \"$IMX_PANE\" > {shlex.quote(str(identity))}")
        terminal.wait(lambda: identity.exists() and identity.read_text() != "")
        assert identity.read_text() not in identities
        identities.add(identity.read_text())
        terminal.command("printf '%s' \"$IMX_SESSION\"", f"plain-shell-{iteration}", "")
    terminal.focus(0)
    terminal.child.send("\x1bw")
    terminal.confirm_termination("dev")
    terminal.wait(lambda: all(" 0: " not in row for row in terminal.screen.display))
    terminal.focus(2)
    terminal.split("down")
    terminal.visible("0: shell")
    for number in (1, 2, 0):
        terminal.focus(number)


@pytest.mark.parametrize("mode, left, right, first, second", [
    ("legacy", "\x1b[1;3D", "\x1b[1;3C", "\x1b0", "\x1b1"),
    ("kitty", "\x1b[57350;3u", "\x1b[57351;3u", "\x1b[48;3u", "\x1b[49;3u"),
    ("modify", "\x1b[1;3D", "\x1b[1;3C", "\x1b[27;3;48~", "\x1b[27;3;49~"),
])
def test_focus_shortcuts_in_fullscreen_applications(sessions, mode, left, right, first, second):
    terminal = PaneTerminal(sessions)
    destination = sessions.path / "focus-application.bin"
    terminal.child.sendline(shlex.join([sys.executable, str(ROOT / "tests/pane_app.py"), str(destination), mode]))
    terminal.wait(destination.exists)
    terminal.split()
    terminal.visible("1: shell")
    for shortcut, number in [(left, 0), (right, 1), (first, 0), (second, 1)]:
        terminal.child.send(shortcut)
        terminal.focused(number)
    terminal.command("printf ready", "focused-shell", "ready")
    assert destination.read_bytes() == b""


def test_configured_focus_shortcuts(sessions):
    path = sessions.home / ".config/imx/config.toml"
    path.parent.mkdir(parents=True)
    path.write_text("[keybindings]\nfocus_0 = { key = 'F9' }\nfocus_left = { key = 'F10' }\n")
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.child.send("\x1b[20~")
    terminal.focused(0)
    terminal.focus(1)
    terminal.child.send("\x1b[21~")
    terminal.focused(0)


@pytest.mark.parametrize("color", [None, "#33aAfF", "#000000", "#FFFFFF"])
@pytest.mark.parametrize("mouse", [False, True])
def test_configured_border_color_follows_focus(sessions, color, mouse):
    path = sessions.home / ".config/imx/config.toml"
    path.parent.mkdir(parents=True)
    path.write_text(f"[panes]\nmouse = {str(mouse).lower()}\n" + ("" if color is None else f'focused_border_color = "{color}"\n'))
    child = sessions.spawn(rows=30, cols=100)
    red, green, blue = bytes.fromhex((color or "#969CD5")[1:])
    expected = f"\x1b[38;2;{red};{green};{blue}m"
    child.send("\x1bd")
    child.expect_exact(expected)
    child.expect_exact("1:")
    ready = sessions.path / "border-ready"
    child.sendline(f"printf ready > {shlex.quote(str(ready))}")
    sessions.wait(lambda: ready.exists() and ready.read_text() == "ready")
    second = "\x1b[<0;55;3M\x1b[<0;55;3m" if mouse else "\x1b1"
    for shortcut, title in [("\x1b0", "0: dev"), (second, "1: shell"), ("\x1b0", "0: dev")]:
        child.send(shortcut)
        child.expect_exact(expected)
        child.expect_exact(title)
    child.send("\x1b\\")
    sessions.wait(lambda: sessions.sessions()[0]["CLIENTS"] == "0")
    child.expect_screen("0: shell")
    destination = sessions.path / "colored-shell"
    child.sendline(f"printf ready > {shlex.quote(str(destination))}")
    sessions.wait(lambda: destination.exists() and destination.read_text() == "ready")


def test_directional_focus_reveals_panes_in_a_small_terminal(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.screen.resize(lines=6, columns=15)
    terminal.child.setwinsize(6, 15)
    terminal.child.send("\x1b[1;3D")
    terminal.focused(0)
    terminal.command("printf '%s' \"$IMX_SESSION\"", "small-focused-session", "dev")
    terminal.child.send("\x1b[1;3C")
    terminal.focused(1)


@pytest.mark.parametrize("initial", [False, True])
@pytest.mark.parametrize("mode, shortcut", [
    ("legacy", "\x1bw"),
    ("kitty", "\x1b[119;3u"),
    ("modify", "\x1b[27;3;119~"),
])
def test_close_shortcut_terminates_focused_session_and_jobs(sessions, initial, mode, shortcut):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.child.sendline("imx attach test")
    terminal.visible("1: test")
    target, remaining, pane_id = ("dev", "test", 0) if initial else ("test", "dev", 1)
    if initial:
        terminal.focus(0)
    row = next(row for row in sessions.sessions() if row["NAME"] == target)
    shell_pid = int(row["PID"])
    backend_pid = psutil.Process(shell_pid).ppid()
    background = sessions.path / "background-pid"
    terminal.child.sendline(f"sleep 600 & printf '%s' $! > {shlex.quote(str(background))}")
    terminal.wait(lambda: background.exists() and background.read_text().isdigit())
    background_pid = int(background.read_text())
    destination = sessions.path / "close-application.bin"
    terminal.child.sendline(shlex.join([sys.executable, str(ROOT / "tests/pane_app.py"), str(destination), mode]))
    terminal.wait(lambda: destination.with_suffix(".json").exists() and destination.exists())
    application_pid = json.loads(destination.with_suffix(".json").read_text())["pid"]
    terminal.visible("PANE_APPLICATION")
    terminal.child.send(shortcut)
    terminal.confirm_termination(target, {"legacy": "\r", "kitty": "\x1b[13u", "modify": "\x1b[27;1;13~"}[mode])
    terminal.wait(lambda: all(f" {pane_id}: " not in row for row in terminal.screen.display))
    sessions.wait(lambda: {row["NAME"]: row["CLIENTS"] for row in sessions.sessions()} == {remaining: "1"})
    sessions.wait(lambda: all(not psutil.pid_exists(pid) for pid in [shell_pid, background_pid, application_pid, backend_pid]))
    terminal.command("printf '%s' \"$IMX_SESSION\"", "remaining-session", remaining)


@pytest.mark.parametrize("initial", [False, True])
def test_detach_then_close_in_one_write_preserves_session(sessions, initial):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.child.sendline("imx attach test")
    terminal.visible("1: test")
    target, remaining, pane_id = ("dev", "test", 0) if initial else ("test", "dev", 1)
    if initial:
        terminal.focus(0)
    pid = int(next(row for row in sessions.sessions() if row["NAME"] == target)["PID"])
    terminal.child.send("\x1b\\\x1bw")
    terminal.wait(lambda: all(f" {pane_id}: " not in row for row in terminal.screen.display))
    sessions.wait(lambda: {row["NAME"]: row["CLIENTS"] for row in sessions.sessions()} == {target: "0", remaining: "1"})
    assert psutil.pid_exists(pid)
    terminal.command("printf '%s' \"$IMX_SESSION\"", "remaining-session", remaining)


@pytest.mark.parametrize("columns,custom_color,foreground", [(100, None, "000000"), (42, "203050", "ffffff")])
def test_cancel_session_close_keeps_zoom_size_output_and_input(sessions, columns, custom_color, foreground):
    if custom_color:
        config = sessions.home / ".config/imx/config.toml"
        config.parent.mkdir(parents=True)
        config.write_text(f"[panes]\nfocused_border_color = '#{custom_color}'\n")
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.focus(0)
    terminal.child.send("\x1bz")
    terminal.visible("[zoom]")
    terminal.screen.resize(lines=30, columns=columns)
    terminal.child.setwinsize(30, columns)
    capture = sessions.path / "keys.bin"
    trigger = sessions.path / "print-now"
    command = shlex.join([sys.executable, str(ROOT / "tests/pane_app.py"), str(capture), "legacy"])
    terminal.child.sendline(f"(while [ ! -e {trigger} ]; do sleep 0.05; done; printf '\\r\\nLIVE_OUTPUT') & {command}")
    terminal.visible("PANE_APPLICATION")
    terminal.wait(lambda: capture.exists() and capture.with_suffix(".json").exists())
    size = capture.with_suffix(".json").stat().st_mtime_ns
    terminal.child.send("\x1bw")
    terminal.visible("Terminate session dev and its programs?")
    assert "Esc: cancel" in terminal.screen.display[-1]
    assert "[zoom]" in terminal.screen.display[0]
    border_color = terminal.screen.buffer[0][0].fg
    assert border_color == (custom_color or "969cd5")
    for cell in (terminal.screen.buffer[0][4], terminal.screen.buffer[29][0]):
        assert cell.bg == border_color
        assert cell.fg == foreground
    terminal.child.send("y\x1b[200~Y\r\x1bOM\x1b[57414u\x1b[201~\x1b[121;2:3u\x1bd\x1b[<0;10;3M")
    terminal.child.send("\x1b[57414;1:3u\x1b[57414;5u")
    assert "Enter: confirm" in terminal.screen.display[-1]
    trigger.touch()
    terminal.visible("LIVE_OUTPUT")
    assert "Esc: cancel" in terminal.screen.display[-1]
    terminal.child.send("\x1b")
    terminal.wait(lambda: terminal.screen.display[-1].startswith("╚═"))
    assert "[zoom]" in terminal.screen.display[0]
    assert capture.with_suffix(".json").stat().st_mtime_ns == size
    terminal.child.send("x")
    terminal.wait(lambda: capture.read_bytes() == b"x")


def test_rename_cancels_pending_close(sessions):
    terminal = PaneTerminal(sessions)
    terminal.child.send("\x1bw")
    terminal.visible("Terminate session dev")
    sessions.run("rename", "dev", "renamed")
    terminal.visible("0: renamed")
    assert "Esc: cancel" not in terminal.screen.display[-1]
    terminal.child.send("\x1bw")
    terminal.confirm_termination("renamed")
    terminal.child.expect(pexpect.EOF)
    assert sessions.sessions() == []


def test_close_session_shared_with_another_pane(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.child.sendline("imx attach dev")
    terminal.visible("1: dev")
    sessions.wait(lambda: sessions.sessions()[0]["CLIENTS"] == "2")
    terminal.child.send("\x1bw")
    terminal.confirm_termination("dev")
    terminal.child.expect(pexpect.EOF)
    assert sessions.sessions() == []


@pytest.mark.parametrize("key, shortcut", [("F8", "\x1b[19~"), ("Escape", "\x1b")])
def test_configured_close_shortcut(sessions, key, shortcut):
    path = sessions.home / ".config/imx/config.toml"
    path.parent.mkdir(parents=True)
    path.write_text(f"[keybindings]\nclose_pane = {{ key = '{key}' }}\n")
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.child.send(shortcut)
    terminal.wait(lambda: all(" 1: " not in row for row in terminal.screen.display))
    assert sessions.sessions()[0]["CLIENTS"] == "1"
    terminal.child.send(shortcut)
    terminal.visible("Terminate session dev")
    terminal.child.send("\x1b")
    terminal.wait(lambda: terminal.screen.display[-1].startswith("└─"))
    terminal.command("printf alive", "configured-close-cancelled", "alive")


def test_closing_pane_waits_for_backend_without_blocking_other_panes(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.child.sendline("imx attach test")
    terminal.visible("1: test")
    row = next(row for row in sessions.sessions() if row["NAME"] == "test")
    backend = psutil.Process(psutil.Process(int(row["PID"])).ppid())
    backend.suspend()
    try:
        terminal.child.send("\x1bw")
        terminal.confirm_termination("test")
        terminal.wait(lambda: "Esc: cancel" not in terminal.screen.display[-1])
        terminal.child.send("\x1b[1;3D")
        terminal.command("printf responsive", "healthy-pane", "responsive")
    finally:
        backend.resume()
    terminal.wait(lambda: all(" 1: " not in row for row in terminal.screen.display))
    sessions.wait(lambda: [row["NAME"] for row in sessions.sessions()] == ["dev"])


@pytest.mark.parametrize("enter", [
    pytest.param("\r", id="enter"),
    pytest.param("\x1b[57414u", id="kitty-keypad-enter"),
    pytest.param("\x1b[57414;129u", id="kitty-keypad-enter-numlock"),
    pytest.param("\x1bOM", id="application-keypad-enter"),
])
def test_close_shortcut_before_splitting_ends_session(sessions, enter):
    child = sessions.spawn()
    child.send("\x1bw")
    child.expect_screen("Terminate session dev and its programs?")
    child.send(enter)
    child.expect(pexpect.EOF)
    child.close()
    assert child.exitstatus == 0
    assert sessions.sessions() == []


def test_close_uses_attached_sessions_runtime_directory(sessions):
    other = SessionEnvironment()
    try:
        terminal = PaneTerminal(sessions)
        terminal.split()
        terminal.visible("1: shell")
        terminal.child.sendline(f"IMX_DIR={shlex.quote(str(other.runtime))} imx attach dev")
        terminal.visible("1: dev")
        assert other.sessions()[0]["CLIENTS"] == "1"
        terminal.child.send("\x1bw")
        terminal.confirm_termination("dev")
        terminal.wait(lambda: all(" 1: " not in row for row in terminal.screen.display))
        assert other.sessions() == []
        assert sessions.sessions()[0]["CLIENTS"] == "1"
        terminal.command("printf '%s' \"$IMX_SESSION\"", "remaining-session", "dev")
    finally:
        other.cleanup()


@pytest.mark.parametrize("mode, encoded", [
    ("legacy", b"\x01"),
    ("kitty", b"\x1b[97;5u"),
    ("modify", b"\x1b[27;5;97~"),
])
def test_pane_terminal_modes_mouse_coordinates_and_detach(sessions, mode, encoded):
    terminal = PaneTerminal(sessions)
    sessions.command(terminal.child, "printf '\\033[3J\\033[2J\\033[HLEFT_SESSION\\n'")
    terminal.split()
    terminal.visible("1: shell")
    terminal.child.sendline("imx attach test")
    terminal.visible("1: test")
    destination = sessions.path / "application.bin"
    terminal.child.sendline(shlex.join([sys.executable, str(ROOT / "tests/pane_app.py"), str(destination), mode]))
    terminal.wait(lambda: destination.with_suffix(".json").exists() and destination.exists())
    terminal.visible("PANE_APPLICATION")
    state = json.loads(destination.with_suffix(".json").read_text())
    assert (state["rows"], state["cols"]) == (28, 48)
    assert "LEFT_SESSION" in terminal.screen.display[1][:50]
    assert "PANE_APPLICATION" in terminal.screen.display[1][50:]
    assert terminal.screen.buffer[2][52].bg != "default"
    assert terminal.screen.buffer[2][52].bg == terminal.screen.buffer[1][52].bg

    terminal.child.send("\x1b[97;5u")
    terminal.wait(lambda: destination.read_bytes() == encoded)
    terminal.child.send("\x1b[57414u")
    keypad_enter = b"\x1b[57414u" if mode == "kitty" else b"\r"
    terminal.wait(lambda: destination.read_bytes() == encoded + keypad_enter)
    terminal.click(55)
    terminal.wait(lambda: b"\x1b[<0;4;2M\x1b[<0;4;2m" in destination.read_bytes())
    terminal.child.send("\x1b[<0;55;3M\x1b[<32;3;3M\x1b[<0;3;3m")
    terminal.wait(lambda: b"\x1b[<0;4;2M\x1b[<0;1;2m" in destination.read_bytes())
    paste = "\x1b[200~pasted 中文\x1bw\x1bd\x1bD\x1b[119;3u\x1b0\x1b[1;3D\x1b[201~"
    terminal.child.send(paste)
    terminal.wait(lambda: paste.encode() in destination.read_bytes())
    terminal.child.send("\x1b[119;3:3u")
    terminal.child.send("\x1b[97;5u")
    terminal.wait(lambda: destination.read_bytes().endswith(encoded))
    assert {row["NAME"] for row in sessions.sessions()} == {"dev", "test"}
    terminal.child.send("\x1b\\")
    terminal.visible("1: shell")
    assert psutil.pid_exists(state["pid"])
    sessions.wait(lambda: {row["NAME"]: row["CLIENTS"] for row in sessions.sessions()} == {"dev": "1", "test": "0"})


def test_detaching_one_pane_preserves_other_connection_to_same_session(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.child.sendline("imx attach dev")
    terminal.visible("1: dev")
    sessions.wait(lambda: sessions.sessions()[0]["CLIENTS"] == "2")
    terminal.child.send("\x1b\\")
    terminal.visible("1: shell")
    sessions.wait(lambda: sessions.sessions()[0]["CLIENTS"] == "1")
    terminal.focus(0)
    terminal.command("printf '%s' \"$IMX_SESSION\"", "remaining-session", "dev")


@pytest.mark.parametrize("close", ["exit\r", "\x1bw"])
def test_exiting_pane_terminates_its_ordinary_shell_jobs(sessions, close):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    path = sessions.path / "ordinary-job"
    terminal.child.sendline(f"sleep 600 & printf '%s' $! > {shlex.quote(str(path))}")
    terminal.wait(lambda: path.exists() and path.read_text().isdigit())
    pid = int(path.read_text())
    assert psutil.pid_exists(pid)
    terminal.child.send(close)
    terminal.wait(lambda: all("1: shell" not in row for row in terminal.screen.display))
    sessions.wait(lambda: not psutil.pid_exists(pid))
    assert sessions.sessions()[0]["NAME"] == "dev"


@pytest.mark.parametrize("split", [False, True], ids=["initial", "split"])
@pytest.mark.parametrize("close", ["exit\r", "\x04"], ids=["exit", "ctrl-d"])
@pytest.mark.parametrize("early_eof", [False, True], ids=["normal", "pty-eof-first"])
def test_exiting_pane_terminates_redirected_jobs(sessions, split, close, early_eof):
    terminal = PaneTerminal(sessions, name="dev" if split else None)
    if split:
        dev = sessions.sessions()[0]
        terminal.split()
        terminal.visible("1: shell")

    path = sessions.path / "job.pid"
    if early_eof:
        # 两种退出方式都触发 EXIT，重定向后主进程存活到伪终端关闭之后。
        terminal.child.sendline("trap 'exec sleep 0.2 </dev/null >/dev/null 2>&1' EXIT")
    terminal.child.sendline("sleep 40 </dev/null >task.log 2>&1 & echo $! >job.pid")
    terminal.wait(lambda: path.exists() and path.read_text().strip().isdigit())
    job = psutil.Process(int(path.read_text()))
    try:
        sessions.wait(lambda: job.name() == "sleep")
        terminal.child.send(close)
        if split:
            terminal.wait(lambda: all("1: shell" not in row for row in terminal.screen.display))
            assert sessions.sessions() == [dev]
            terminal.command("printf '%s' \"$IMX_SESSION\"", "remaining-session", "dev")
        else:
            terminal.child.expect(pexpect.EOF)
            terminal.child.close()
            assert terminal.child.exitstatus == 0
        assert not job.is_running(), f"窗格关闭后仍有后台进程 {job.pid}"
    finally:
        if job.is_running():
            job.terminate()


@pytest.mark.parametrize("shell", ["/bin/bash", "/usr/bin/zsh", "/usr/bin/fish"])
def test_new_pane_starts_selected_shell_in_current_directory(sessions, shell):
    sessions.environment["SHELL"] = shell
    terminal = PaneTerminal(sessions, initialize=False)
    directory = sessions.path / "窗格 directory"
    directory.mkdir()
    terminal.child.sendline(f"cd {shlex.quote(str(directory))}")
    sessions.wait(lambda: sessions.sessions()[0]["DIRECTORY"] == str(directory))
    terminal.split()
    terminal.visible("1: shell")
    terminal.command("pwd", "shell-directory", f"{directory}\n")


def test_split_and_following_input_in_one_write(sessions):
    terminal = PaneTerminal(sessions)
    path = sessions.path / "following-input"
    terminal.child.send(f"\x1bdprintf preserved > {shlex.quote(str(path))}\r")
    terminal.wait(lambda: path.exists() and path.read_text() == "preserved")


def test_pane_detaches_while_its_backend_is_paused(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.child.sendline("imx attach test")
    terminal.visible("1: test")
    rows = {row["NAME"]: row for row in sessions.sessions()}
    backend = psutil.Process(psutil.Process(int(rows["test"]["PID"])).ppid())
    backend.suspend()
    try:
        terminal.child.send("\x1b\\")
        terminal.visible("1: shell")
        terminal.focus(0)
        terminal.command("printf responsive", "healthy-pane", "responsive")
    finally:
        backend.resume()


def test_pane_reaps_completed_session_backends(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.child.sendline("imx attach test")
    terminal.visible("1: test")
    rows = {row["NAME"]: row for row in sessions.sessions()}
    backend_pid = psutil.Process(int(rows["test"]["PID"])).ppid()
    terminal.child.sendline("exit")
    terminal.visible("1: shell")
    sessions.wait(lambda: not psutil.pid_exists(backend_pid))


def test_switching_in_a_pane_updates_its_title_and_split_directory(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.child.sendline("imx attach second")
    terminal.visible("1: second")
    directory = sessions.path / "switched directory"
    directory.mkdir()
    terminal.child.sendline(f"cd {shlex.quote(str(directory))}; imx attach third")
    terminal.visible("1: third")
    terminal.split("down")
    terminal.visible("2: shell")
    terminal.command("pwd", "switched-directory", f"{directory}\n")
    assert {row["NAME"]: row["CLIENTS"] for row in sessions.sessions()} == {"dev": "1", "second": "0", "third": "1"}
    terminal.focus(1)
    terminal.child.send("\x1bw")
    terminal.confirm_termination("third")
    terminal.wait(lambda: all(" 1: " not in row for row in terminal.screen.display))
    sessions.wait(lambda: {row["NAME"]: row["CLIENTS"] for row in sessions.sessions()} == {"dev": "1", "second": "0"})
    terminal.command("printf ready", "remaining-shell", "ready")


def test_configured_detach_and_mouse_focus(sessions):
    path = sessions.home / ".config/imx/config.toml"
    path.parent.mkdir(parents=True)
    path.write_text("[panes]\nmouse = true\n[keybindings]\ndetach = { key = 'F12' }\n")
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.child.sendline("imx attach second")
    terminal.visible("1: second")
    right_style = terminal.screen.buffer[0][50]
    assert right_style.bold
    terminal.click(3)
    terminal.wait(lambda: terminal.screen.buffer[0][0].bold)
    assert not terminal.screen.buffer[0][50].bold
    terminal.child.send("\x1b[24~")
    terminal.visible("0: shell")
    assert {row["NAME"]: row["CLIENTS"] for row in sessions.sessions()} == {"dev": "0", "second": "1"}


def test_small_terminal_preserves_panes_and_rejects_extra_splits(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.screen.resize(lines=6, columns=15)
    terminal.child.setwinsize(6, 15)
    terminal.command("stty size", "minimum-size", "4 10\n")
    terminal.split()
    terminal.visible("Not enough spac")
    terminal.screen.resize(lines=30, columns=100)
    terminal.child.setwinsize(30, 100)
    terminal.command("stty size", "enlarged-size", "28 48\n")
    terminal.visible("0: dev")
    terminal.visible("1: shell")
    assert all("2: shell" not in row for row in terminal.screen.display)


def test_output_in_one_pane_preserves_other_pane_input_and_close_cleanup(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    path = sessions.path / "ordinary-background-job"
    terminal.child.sendline(f"sleep 600 & printf '%s' $! > {shlex.quote(str(path))}")
    terminal.wait(lambda: path.exists() and path.read_text().isdigit())
    job = psutil.Process(int(path.read_text()))
    terminal.focus(0)
    terminal.child.sendline("yes CONTINUOUS_OUTPUT")
    terminal.visible("CONTINUOUS_OUTPUT")
    terminal.focus(1)
    terminal.command("printf responsive", "output-responsive", "responsive")
    terminal.child.close(force=True)
    sessions.wait(lambda: not job.is_running())
    sessions.wait(lambda: sessions.sessions()[0]["CLIENTS"] == "0")
    assert sessions.sessions()[0]["NAME"] == "dev"


def test_idle_panes_wait_for_events(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.command("printf ready", "idle-ready", "ready")
    time.sleep(0.2)
    terminal.pump()
    frontend = psutil.Process(terminal.child.pid)
    before = frontend.num_ctx_switches().voluntary
    time.sleep(1)
    after = frontend.num_ctx_switches().voluntary
    assert after - before <= 2


@pytest.mark.parametrize("close", ["exit\r", "\x04", "\x1bw"])
def test_closing_bare_imx_returns_to_outer_shell(sessions, close):
    outer = ScreenProcess("/bin/bash", ["--noprofile", "--norc"], env=sessions.environment,
                          cwd=str(sessions.path), dimensions=(30, 100), encoding="utf-8", timeout=10)
    sessions.clients.append(outer)
    outer.delaybeforesend = 0
    outer.expect_prompt()
    outer.sendline("stty -g > before; imx && stty -g > after && printf 'OUTER_%s\\n' READY")
    outer.expect_screen("0: shell")
    outer.expect_prompt()
    outer.send(close)
    outer.expect_screen("OUTER_READY")
    outer.expect_prompt()
    assert (sessions.path / "before").read_text() == (sessions.path / "after").read_text()
    assert not sessions.sessions()


@pytest.mark.parametrize("close", ["exit\r", "\x1bw"])
def test_closing_last_pane_restores_outer_terminal(sessions, close):
    outer = ScreenProcess("/bin/bash", ["--noprofile", "--norc"], env=sessions.environment,
                          cwd=str(sessions.path), dimensions=(30, 100), encoding="utf-8", timeout=10)
    sessions.clients.append(outer)
    outer.delaybeforesend = 0
    outer.expect_prompt()
    outer.sendline("stty -g > pane-before; imx attach dev; printf 'WORKSPACE_CLOSED\\n'")
    outer.expect_screen("0: dev")
    outer.expect_prompt()
    terminal = PaneTerminal(sessions, child=outer)
    terminal.split()
    terminal.visible("1: shell")
    outer.send(close)
    terminal.wait(lambda: all("1: shell" not in row for row in terminal.screen.display))
    outer.send("\x1b\\")
    outer.expect_exact("WORKSPACE_CLOSED\r\n")
    terminal.wait(lambda: terminal.screen.display[0].startswith("WORKSPACE_CLOSED"))
    outer.sendline("stty -g > pane-after; printf '\\nOUTER_RESTORED\\n'")
    outer.expect_exact("\r\nOUTER_RESTORED\r\n")
    assert (sessions.path / "pane-before").read_text() == (sessions.path / "pane-after").read_text()
    assert sessions.sessions()[0]["CLIENTS"] == "0"


@pytest.mark.parametrize("binding", ["split_right", "split_down", "close_pane", "focus_left", *[f"focus_{number}" for number in range(10)], "resize_left", "resize_right", "resize_up", "resize_down", "shrink_left", "shrink_right", "shrink_up", "shrink_down"])
def test_conflicting_shortcuts_report_configuration_option(sessions, binding):
    path = sessions.home / ".config/imx/config.toml"
    path.parent.mkdir(parents=True)
    path.write_text(f"[keybindings]\n{binding} = {{ key = '\\', alt = true }}\n")
    try:
        result = sessions.run("list", check=False)
        assert result.returncode != 0
        assert f"keybindings.{binding}" in result.stderr
        assert "conflicts with keybindings.detach" in result.stderr
    finally:
        path.unlink()

import shlex
import subprocess
import time
import uuid

import pexpect
import psutil
import pytest

from test_panes import PaneTerminal
from test_pane_resize import drag, make_grid, origin
from test_pane_selection import select, selected, text_terminal
from test_pane_copy import copy_text
from test_prompt import configuration
from test_readonly import observe
from test_workspaces import attach, spawn_workspace


def reload_terminal(terminal, success=True):
    name = uuid.uuid4().hex
    output = terminal.sessions.path / f"reload-{name}.out"
    status = terminal.sessions.path / f"reload-{name}.status"
    terminal.child.sendline(f"imx reload > {shlex.quote(str(output))} 2>&1; printf '%s' \"$?\" > {shlex.quote(str(status))}")
    terminal.wait(lambda: status.exists() and status.stat().st_size > 0)
    assert status.read_text() == ("0" if success else "1"), output.read_text()
    result = output.read_text()
    if success:
        assert result == "Configuration reloaded.\n"
    return result


def pane_environment(terminal):
    name = f"workspace-{uuid.uuid4().hex}"
    target = terminal.sessions.path / name
    terminal.child.sendline(f"printf '%s' \"$IMX_WORKSPACE\" > {shlex.quote(str(target))}")
    terminal.wait(lambda: target.exists() and target.stat().st_size > 0)
    return dict(terminal.sessions.environment, IMX_WORKSPACE=target.read_text())


def test_reload_workspace_label_and_shortcuts_without_restarting(sessions):
    child = spawn_workspace(sessions)
    child.expect_prompt()
    child.wait_screen(lambda: "[dev]" in child.screen.display[-1])
    attach(child, "reloadable")
    pid = sessions.sessions()[0]["PID"]
    path = configuration(sessions)
    path.write_text("[workspace]\nshow_name = false\n")
    child.sendline("imx reload")
    child.wait_screen(lambda: "[dev]" not in child.screen.display[-1])
    child.expect_prompt()
    path.write_text("[workspace]\nname_color = '#92Ab01'\n[keybindings]\nworkspace_select = { key = 'F6' }\n")
    child.sendline("imx reload")
    child.wait_screen(lambda: "[dev]" in child.screen.display[-1])
    index = child.screen.display[-1].index("[dev]") + 1
    assert child.screen.buffer[child.screen.lines - 1][index].fg == "92ab01"
    child.expect_prompt()
    child.send("\x1b[17~")
    child.expect_screen("Workspaces")
    child.send("l")
    child.expect(pexpect.EOF)
    assert sessions.sessions()[0]["PID"] == pid


def test_reload_inside_session_updates_split_and_detach_without_restarting(sessions):
    terminal = PaneTerminal(sessions)
    pid = sessions.sessions()[0]["PID"]
    sessions.command(terminal.child, "export RELOAD_VALUE=preserved; printf 'RELOAD_HISTORY\\n'")
    terminal.command("printf '%s' \"$IMX_WORKSPACE\"", "session-workspace-variable", "")
    configuration(sessions).write_text("[keybindings]\nsplit_right = { key = 'F6' }\ndetach = { key = 'F12' }\n")
    reload_terminal(terminal)
    terminal.child.send("\x1b[17~")
    terminal.visible("1: shell")
    terminal.focus(0)
    terminal.command("printf '%s' \"$RELOAD_VALUE\"", "value-after-reload", "preserved")
    assert "RELOAD_HISTORY" in sessions.run("cat", "dev").stdout
    assert sessions.sessions()[0]["PID"] == pid
    terminal.child.send("\x1b[24~")
    terminal.visible("0: shell")
    sessions.wait(lambda: sessions.sessions()[0]["CLIENTS"] == "0")


def test_reload_from_plain_pane_updates_existing_and_new_connections(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    configuration(sessions).write_text("[panes]\nmouse = true\nfocused_border_color = '#123456'\n[keybindings]\ndetach = { key = 'F12' }\n")
    reload_terminal(terminal)
    terminal.wait(lambda: terminal.screen.buffer[0][50].fg == "123456")
    terminal.click(5, 3)
    terminal.focused(0)
    terminal.child.send("\x1b[24~")
    terminal.visible("0: shell")
    configuration(sessions).write_text("[keybindings]\ndetach = { key = 'F11' }\n")
    terminal.child.sendline("imx attach second")
    terminal.visible("0: second")
    terminal.command("printf ready", "second-ready", "ready")
    terminal.child.send("\x1b[24~")
    terminal.visible("0: shell")
    sessions.wait(lambda: all(row["CLIENTS"] == "0" for row in sessions.sessions()))


def test_reload_move_preview_colors_and_opacity(sessions, mouse_mode):
    path = configuration(sessions)
    custom = (
        "[panes]\nmouse = true\nmove_source_color = '#0A0b0C'\n"
        "move_target_color = '#F0C080'\nmove_blocked_color = '#661122'\n"
    )
    path.write_text(custom + "move_preview_opacity = 50\n")
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    environment = pane_environment(terminal)
    drag(terminal, (100, 1), (25, 30), release=False)
    terminal.visible("↓ Move below")
    assert terminal.screen.buffer[0][50].fg == "0a0b0c"
    assert terminal.screen.buffer[0][53].fg == "ffffff"
    assert terminal.screen.buffer[0][0].fg == "f0c080"
    assert terminal.screen.buffer[0][3].fg == "000000"
    assert terminal.screen.buffer[14][24].bg == "default"
    assert terminal.screen.buffer[15][24].bg == "786040"

    path.write_text("[panes]\nmouse = true\nmove_target_color = '#1040AE'\nmove_preview_opacity = 100\n")
    subprocess.run([str(sessions.binary), "reload"], env=environment, check=True, capture_output=True, timeout=5)
    terminal.wait(lambda: terminal.screen.buffer[0][0].data == "┌" and not terminal.screen.cursor.hidden)
    assert terminal.screen.buffer[15][24].bg == "default"
    terminal.child.send("\x1b[<0;25;30m")

    path.write_text(custom + "move_preview_opacity = 101\n")
    assert "panes.move_preview_opacity" in reload_terminal(terminal, success=False)
    assert origin(terminal, 1) == (50, 0)
    drag(terminal, (100, 1), (25, 15), release=False)
    terminal.visible("↔ Swap")
    assert terminal.screen.buffer[0][50].fg == "54e1ce"
    assert terminal.screen.buffer[0][0].fg == "1040ae"
    assert terminal.screen.buffer[15][24].bg == "1040ae"
    terminal.child.send("\x1b[<0;100;1m")
    terminal.wait(lambda: not terminal.screen.cursor.hidden)

    path.write_text(custom + "move_preview_opacity = 0\n")
    reload_terminal(terminal)
    terminal.screen.resize(lines=5, columns=24)
    terminal.child.setwinsize(5, 24)
    terminal.wait(lambda: origin(terminal, 1) == (12, 0))
    drag(terminal, (13, 1), (6, 1), release=False)
    terminal.visible("NO ROOM")
    assert terminal.screen.buffer[0][0].fg == "661122"
    terminal.child.send("\x1b[<32;12;3M")
    terminal.visible("→ Right")
    assert terminal.screen.buffer[0][0].fg == "f0c080"
    assert terminal.screen.buffer[2][9].bg == "default"
    terminal.child.send("\x1b[<0;12;3m")
    terminal.wait(lambda: not terminal.screen.cursor.hidden)


def test_reload_changes_only_the_invoking_interface_of_a_shared_session(sessions):
    first = PaneTerminal(sessions)
    second = PaneTerminal(sessions, initialize=False)
    configuration(sessions).write_text("[keybindings]\nsplit_right = { key = 'F6' }\n")
    reload_terminal(second)
    second.child.send("\x1b[17~")
    second.visible("1: shell")
    first.split()
    first.visible("1: shell")
    assert sessions.sessions()[0]["CLIENTS"] == "2"


def test_close_confirmation_can_be_enabled_and_disabled_at_runtime(sessions):
    path = configuration(sessions)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("[panes]\nconfirm_session_close = false\n")
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    environment = pane_environment(terminal)
    terminal.focus(0)
    terminal.child.send("\x1bw")
    terminal.wait(lambda: origin(terminal, 0) is None)
    assert sessions.sessions() == []

    terminal.child.sendline("imx attach second")
    terminal.visible("1: second")
    path.write_text("[panes]\n")
    reload_terminal(terminal)
    terminal.child.send("\x1bw")
    terminal.visible("Terminate session second")

    path.write_text("[panes]\nconfirm_session_close = false\n")
    subprocess.run([str(sessions.binary), "reload"], env=environment, check=True, capture_output=True, timeout=5)
    terminal.wait(lambda: "Esc: cancel" not in terminal.screen.display[-1])
    terminal.command("printf alive", "pending-close-cancelled", "alive")
    terminal.child.send("\x1bw")
    terminal.child.expect(pexpect.EOF)
    assert sessions.sessions() == []


def test_reload_preserves_zoom_and_applies_gaps_to_existing_layout(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.split("down")
    terminal.visible("2: shell")
    terminal.child.send("\x1bz")
    terminal.visible("[zoom]")
    configuration(sessions).write_text("[panes]\nhorizontal_gap = 4\nvertical_gap = 2\nfocused_border_color = '#abcdef'\n")
    reload_terminal(terminal)
    terminal.wait(lambda: terminal.screen.buffer[0][0].fg == "abcdef")
    assert "[zoom]" in terminal.screen.display[0]
    terminal.child.send("\x1bz")
    terminal.wait(lambda: origin(terminal, 1) == (52, 0) and origin(terminal, 2) == (52, 16))
    terminal.focused(2)
    terminal.command("stty size", "reloaded-size", "12 46\n")
    terminal.split()
    terminal.visible("3: shell")
    assert origin(terminal, 3) == (78, 16)


@pytest.mark.parametrize("contents, message", [
    ("[panes\n", "InvalidConfiguration"),
    ("[panes]\nmouse = 'true'\n", "panes.mouse"),
    ("[panes]\nconfirm_session_close = 'false'\n", "panes.confirm_session_close: expected a boolean"),
    ("[panes]\nfocused_border_color = '#abcdef'\n[keybindings]\ndetach = { key = 'd', alt = true }\n", "DuplicateKeybinding"),
    (None, "FileNotFound"),
])
def test_invalid_reload_reports_error_and_preserves_running_interface(sessions, contents, message):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    path = configuration(sessions)
    original = path.read_text()
    try:
        if contents is None:
            path.unlink()
        else:
            path.write_text(contents)
        result = reload_terminal(terminal, success=False)
        assert str(path) in result and message in result
        assert terminal.screen.buffer[0][50].fg == "969cd5"
        terminal.split("down")
        terminal.visible("2: shell")
        terminal.command("printf alive", "after-invalid-reload", "alive")
        if contents is None:
            assert not path.exists()
    finally:
        path.write_text(original)


def test_reload_rejects_gaps_exceeding_supported_layout(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split("down")
    terminal.visible("1: shell")
    configuration(sessions).write_text("[panes]\nvertical_gap = 255\nfocused_border_color = '#abcdef'\n")
    result = reload_terminal(terminal, success=False)
    assert "ReloadLayoutTooLarge" in result
    assert origin(terminal, 1) == (0, 15)
    assert terminal.screen.buffer[15][0].fg == "969cd5"
    terminal.command("stty size", "unchanged-size", "13 98\n")


@pytest.mark.parametrize("primary", ["down", "right"])
def test_reload_rejects_gaps_that_prevent_restoring_separators(sessions, mouse_mode, primary):
    terminal = PaneTerminal(sessions)
    make_grid(terminal, primary)
    horizontal = primary == "down"
    for number, source in [(4, 0), (5, 2)]:
        terminal.focus(source)
        terminal.split("right" if horizontal else "down")
        terminal.visible(f"{number}: shell")
    drag(terminal, (14, 15) if horizontal else (50, 4), (14, 18) if horizontal else (53, 4))
    terminal.wait(lambda: origin(terminal, 1) == ((0, 18) if horizontal else (53, 0)))
    initial = [origin(terminal, n) for n in range(6)]
    terminal.child.sendline("original_pid=$$")
    environment = pane_environment(terminal)
    rows, cols = (10, 100) if horizontal else (30, 24)
    terminal.screen.resize(lines=rows, columns=cols)
    terminal.child.setwinsize(rows, cols)
    terminal.wait(lambda: origin(terminal, 1) == ((0, 5) if horizontal else (12, 0)))
    field = "horizontal_gap = 160" if horizontal else "vertical_gap = 80"
    configuration(sessions).write_text(f"[panes]\nmouse = true\n{field}\n")
    result = subprocess.run([str(sessions.binary), "reload"], env=environment, capture_output=True, text=True, timeout=5)
    terminal.screen.resize(lines=30, columns=100)
    terminal.child.setwinsize(30, 100)
    terminal.command('test "$original_pid" = "$$" && printf alive', "restored-shell", "alive")
    assert result.returncode == 1 and "ReloadLayoutTooLarge" in result.stderr
    terminal.wait(lambda: [origin(terminal, n) for n in range(6)] == initial)


def test_oversized_configuration_diagnostic_preserves_interface(sessions):
    terminal = PaneTerminal(sessions)
    path = configuration(sessions)
    original = path.read_text()
    try:
        path.write_text("x" * 10000 + " = true\n")
        result = reload_terminal(terminal, success=False)
        assert "Configuration error" in result and len(result) <= 8192
        terminal.command("printf alive", "large-error-alive", "alive")
    finally:
        path.write_text(original)


def test_reload_copy_binding_preserves_selection(sessions, mouse_mode):
    terminal = text_terminal(sessions)
    select(terminal, (2, 2), (7, 2))
    selected(terminal, "alpha")
    terminal.focus(1)
    configuration(sessions).write_text("[panes]\nmouse = true\n[keybindings]\ncopy_selection = { key = 'y', alt = true }\n")
    reload_terminal(terminal)
    terminal.focus(0)
    selected(terminal, "alpha")
    copy_text(terminal, "alpha", "\x1by")


def test_reload_uses_interface_configuration_path(sessions):
    terminal = PaneTerminal(sessions)
    configuration(sessions).write_text("[keybindings]\nsplit_right = { key = 'F6' }\n")
    alternative = sessions.path / "different-config"
    (alternative / "imx").mkdir(parents=True)
    (alternative / "imx/config.toml").write_text("[invalid\n")
    terminal.child.sendline(f"export XDG_CONFIG_HOME={shlex.quote(str(alternative))}")
    reload_terminal(terminal)
    terminal.child.send("\x1b[17~")
    terminal.visible("1: shell")


def test_reload_updates_readonly_mouse_and_detach_without_resizing_source(sessions):
    writer = sessions.spawn(rows=30, cols=100)
    sessions.command(writer, "printf '\\033[3J\\033[2J\\033[H'; printf 'HISTORY-%03d\\n' {1..100}")
    observer = observe(sessions, rows=30, cols=100)
    observer.split()
    observer.visible("1: shell")
    configuration(sessions).write_text("[panes]\nmouse = true\n[keybindings]\ndetach = { key = 'F12' }\n")
    reload_terminal(observer)
    observer.child.send("\x1b[<64;5;5M" * 100)
    observer.visible("HISTORY-001")
    assert "28 98" in sessions.command(writer, "stty size")
    observer.focus(0)
    observer.child.send("\x1b[24~")
    observer.visible("0: shell")
    sessions.wait(lambda: sessions.sessions()[0]["CLIENTS"] == "1")
    assert writer.isalive()


def test_reload_turns_mouse_off_and_restores_default_bindings(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    configuration(sessions).write_text("[panes]\nmouse = true\n[keybindings]\nsplit_down = { key = 'F6' }\n")
    reload_terminal(terminal)
    terminal.click(5, 3)
    terminal.focused(0)
    configuration(sessions).write_text("")
    reload_terminal(terminal)
    terminal.click(75, 3)
    terminal.command("printf '%s' \"$IMX_SESSION\"", "mouse-disabled-focus", "dev")
    terminal.split("down")
    terminal.visible("2: shell")


def test_reload_to_escape_detach_preserves_session(sessions):
    terminal = PaneTerminal(sessions)
    configuration(sessions).write_text("[keybindings]\ndetach = { key = 'Escape' }\n")
    reload_terminal(terminal)
    terminal.child.send("\x1b")
    terminal.child.expect(pexpect.EOF)
    sessions.wait(lambda: sessions.sessions()[0]["CLIENTS"] == "0")


def test_reload_after_switch_and_rename_routes_to_current_interface(sessions):
    terminal = PaneTerminal(sessions)
    terminal.child.sendline("imx attach second")
    terminal.visible("[second]")
    terminal.child.sendline("imx rename renamed")
    terminal.visible("[renamed]")
    configuration(sessions).write_text("[keybindings]\nsplit_right = { key = 'F6' }\n")
    reload_terminal(terminal)
    terminal.child.send("\x1b[17~")
    terminal.visible("1: shell")
    terminal.visible("0: renamed")


def test_timed_out_reload_is_not_applied_after_interface_resumes(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    environment = pane_environment(terminal)
    configuration(sessions).write_text("[panes]\nfocused_border_color = '#abcdef'\n")
    frontend = psutil.Process(terminal.child.pid)
    frontend.suspend()
    try:
        started = time.monotonic()
        result = subprocess.run([str(sessions.binary), "reload"], env=environment, capture_output=True, text=True, timeout=5)
        assert result.returncode == 1 and "ReloadTimeout" in result.stderr
        assert time.monotonic() - started < 4
    finally:
        frontend.resume()
    terminal.command("printf ready", "after-timeout", "ready")
    assert terminal.screen.buffer[0][50].fg == "969cd5"
    reload_terminal(terminal)
    terminal.wait(lambda: terminal.screen.buffer[0][50].fg == "abcdef")


def test_workspace_reload_updates_detach_for_the_previous_interface(sessions):
    child = sessions.spawn("original", initialize=False)
    child.expect_prompt()
    child.sendline("imx ws dev")
    child.expect_screen("0: shell ")
    configuration(sessions).write_text("[keybindings]\ndetach = { key = 'F12' }\n")
    child.sendline("imx reload")
    child.expect_screen("Configuration reloaded.")
    child.sendline("imx ws leave")
    child.expect_screen("0: original")
    child.send("\x1b[24~")
    child.expect(pexpect.EOF)
    sessions.wait(lambda: all(s["CLIENTS"] == "0" for s in sessions.sessions()))
    assert [s["NAME"] for s in sessions.sessions()] == ["original"]

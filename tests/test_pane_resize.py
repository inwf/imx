import json
import os
import resource
import shlex
import sys
import time

import psutil
import pytest

from conftest import ROOT
from test_panes import PaneTerminal


pytestmark = pytest.mark.usefixtures("mouse_mode")


def origin(terminal, number):
    for line, row in enumerate(terminal.screen.display):
        column = row.find(f" {number}: ")
        if column >= 0:
            return column - 2, line
    return None


def drag(terminal, start, end, release=True, alt=False):
    button = 8 if alt else 0
    terminal.child.send(f"\x1b[<{button};{start[0]};{start[1]}M\x1b[<{button + 32};{end[0]};{end[1]}M")
    if release:
        terminal.child.send(f"\x1b[<{button};{end[0]};{end[1]}m")


def make_grid(terminal, primary):
    secondary = "down" if primary == "right" else "right"
    terminal.split(primary)
    terminal.visible("1: shell")
    terminal.split(secondary)
    terminal.visible("2: shell")
    terminal.focus(0)
    terminal.split(secondary)
    terminal.visible("3: shell")
    return (1, 3) if primary == "right" else (3, 1)


def test_outer_border_click_preserves_layout_in_scrolled_terminal(sessions):
    terminal = PaneTerminal(sessions)
    for number in (1, 2):
        terminal.split()
        terminal.visible(f"{number}: shell")
    terminal.focus(0)
    terminal.screen.resize(lines=30, columns=24)
    terminal.child.setwinsize(30, 24)
    terminal.wait(lambda: origin(terminal, 1) == (12, 0))
    terminal.child.send("\x1b[<0;19;1M")
    terminal.focused(1)
    assert origin(terminal, 1) == (12, 0)
    terminal.child.send("\x1b[<0;19;1m")
    terminal.wait(lambda: origin(terminal, 1) == (0, 0) and origin(terminal, 2) == (12, 0))
    terminal.command("stty size", "middle-pane", "28 10\n")


@pytest.mark.parametrize("primary", ["right", "down"])
def test_independent_segments_fit_at_minimum_size(sessions, primary):
    terminal = PaneTerminal(sessions)
    upper_right, lower_left = make_grid(terminal, primary)
    direction = "down" if primary == "right" else "right"
    for number, source in [(4, 0), (5, 2)]:
        terminal.focus(source)
        terminal.split(direction)
        terminal.visible(f"{number}: shell")
    terminal.focus(0)
    if direction == "right":
        rows, cols = 30, 36
        positions = {0: (0, 0), 4: (12, 0), upper_right: (24, 0),
                     lower_left: (0, 15), 2: (12, 15), 5: (24, 15)}
    else:
        rows, cols = 15, 100
        positions = {0: (0, 0), 4: (0, 5), lower_left: (0, 10),
                     upper_right: (50, 0), 2: (50, 5), 5: (50, 10)}
    terminal.screen.resize(lines=rows, columns=cols)
    terminal.child.setwinsize(rows, cols)
    terminal.command("stty size", "minimum", "13 10\n" if direction == "right" else "3 48\n")
    assert {n: origin(terminal, n) for n in positions} == positions
    terminal.screen.resize(lines=30, columns=100)
    terminal.child.setwinsize(30, 100)
    terminal.wait(lambda: origin(terminal, 5) == ((75, 15) if direction == "right" else (50, 22)))
    assert origin(terminal, 4) == ((25, 0) if direction == "right" else (0, 7))


@pytest.mark.parametrize("primary", ["right", "down"])
def test_close_preserves_independent_row_proportions(sessions, primary):
    terminal = PaneTerminal(sessions)
    upper_right, lower_left = make_grid(terminal, primary)
    drag(terminal, (50, 22), (70, 22))
    terminal.wait(lambda: origin(terminal, 2) == (70, 15))
    terminal.focus(upper_right)
    terminal.screen.resize(lines=30, columns=24)
    terminal.child.setwinsize(30, 24)
    terminal.wait(lambda: origin(terminal, 2) == (12, 15))
    terminal.child.send("\x1bw")
    terminal.wait(lambda: origin(terminal, upper_right) is None)
    terminal.screen.resize(lines=30, columns=100)
    terminal.child.setwinsize(30, 100)
    terminal.focus(lower_left)
    terminal.command("stty size", "restored-lower-left", "13 68\n")
    assert origin(terminal, 2) == (70, 15)
    terminal.focus(0)
    terminal.command("stty size", "expanded-upper", "13 98\n")


@pytest.mark.parametrize("primary", ["right", "down"])
def test_close_preserves_other_axis_proportions(sessions, primary):
    terminal = PaneTerminal(sessions)
    terminal.split(primary)
    terminal.visible("1: shell")
    horizontal = primary == "right"
    drag(terminal, (50, 8) if horizontal else (25, 15), (70, 8) if horizontal else (25, 20))
    terminal.wait(lambda: origin(terminal, 1) == ((70, 0) if horizontal else (0, 20)))
    terminal.split("down" if horizontal else "right")
    terminal.visible("2: shell")
    rows, cols = (30, 24) if horizontal else (10, 100)
    terminal.screen.resize(lines=rows, columns=cols)
    terminal.child.setwinsize(rows, cols)
    terminal.wait(lambda: origin(terminal, 2) == ((12, 15) if horizontal else (50, 5)))
    terminal.child.send("\x1bw")
    terminal.wait(lambda: origin(terminal, 2) is None)
    terminal.focused(1)
    terminal.screen.resize(lines=30, columns=100)
    terminal.child.setwinsize(30, 100)
    terminal.command("stty size", "restored", "28 28\n" if horizontal else "8 98\n")
    assert origin(terminal, 1) == ((70, 0) if horizontal else (0, 20))


@pytest.mark.parametrize("primary", ["right", "down"])
@pytest.mark.parametrize("gap", [0, 2])
def test_local_edges_and_relocation_ignore_split_order(sessions, primary, gap):
    config = sessions.home / ".config/imx/config.toml"
    config.write_text(f"[panes]\nmouse = true\nhorizontal_gap = {gap}\nvertical_gap = {gap}\n")
    terminal = PaneTerminal(sessions)
    upper_right, lower_left = make_grid(terminal, primary)
    terminal.focus(lower_left)
    terminal.child.sendline("IMX_MOVING_SHELL=$$")
    x, y = (100 + gap) // 2, (30 + gap) // 2
    drag(terminal, (x - gap, 23), (x - gap + 12, 23))
    terminal.wait(lambda: origin(terminal, 2) == (x + 12, y))
    assert origin(terminal, upper_right) == (x, 0)
    terminal.command("stty size", "wide", f"{28 - y} {x - gap + 10}\n")
    drag(terminal, (25, y + 1), (25, 1))
    terminal.wait(lambda: origin(terminal, lower_left) == (0, 0))
    terminal.command("stty size", "full-height", f"28 {x - gap + 10}\n")
    assert origin(terminal, 0) == (x + 12, 0)
    assert origin(terminal, 2) == (x + 12, y)
    destination = origin(terminal, upper_right)
    assert destination[0] > x + 12 and destination[1] == 0
    drag(terminal, (1, 30), (94, 7))
    terminal.wait(lambda: origin(terminal, lower_left) == destination and origin(terminal, upper_right) == (0, 0))
    terminal.focused(lower_left)
    terminal.command("stty size", "relocated", f"{y - gap - 2} {98 - destination[0]}\n")
    terminal.command('test "$IMX_MOVING_SHELL" = "$$" && printf same', "same-shell", "same")


@pytest.mark.parametrize("primary", ["right", "down"])
def test_drag_across_endpoint_only_resizes_the_original_separator(sessions, primary):
    terminal = PaneTerminal(sessions)
    upper_right, lower_left = make_grid(terminal, primary)
    terminal.focus(lower_left)
    drag(terminal, (50, 23), (75, 7), release=False)
    terminal.wait(lambda: origin(terminal, 2) == (75, 15))
    assert origin(terminal, lower_left) == (0, 15)
    assert origin(terminal, upper_right) == (50, 0)
    terminal.child.send("\x1b[<32;65;23M")
    terminal.wait(lambda: origin(terminal, 2) == (65, 15))
    assert origin(terminal, lower_left) == (0, 15)
    assert origin(terminal, upper_right) == (50, 0)
    terminal.child.send("\x1b[<0;75;7m")
    terminal.wait(lambda: origin(terminal, 2) == (75, 15))
    terminal.command("stty size", "resized", "13 73\n")
    drag(terminal, (75, 23), (50, 23))
    terminal.wait(lambda: origin(terminal, 2) == (50, 15))
    drag(terminal, (50, 16), (75, 7))
    terminal.wait(lambda: origin(terminal, lower_left) == (50, 0) and origin(terminal, upper_right) == (0, 15))
    terminal.focused(lower_left)
    drag(terminal, (75, 15), (75, 20))
    terminal.wait(lambda: origin(terminal, 2) == (50, 20))
    assert origin(terminal, upper_right) == (0, 15)
    terminal.command("stty size", "top-right-size", "18 48\n")


@pytest.mark.parametrize("corner", [(1, 16), (50, 16), (1, 30), (50, 30)])
def test_corner_preview_tracks_target_and_swaps_on_release(sessions, corner):
    terminal = PaneTerminal(sessions)
    make_grid(terminal, "down")
    terminal.focus(1)
    terminal.child.sendline("original_pid=$$; printf 'SOURCE-%s\\n' READY")
    terminal.visible("SOURCE-READY")
    terminal.focus(0)
    drag(terminal, corner, (75, 7), release=False)
    terminal.visible("MOVE  1 ↔ 3")
    terminal.visible("↔ Swap")
    assert origin(terminal, 1) == (0, 15)
    assert origin(terminal, 3) == (50, 0)
    assert terminal.screen.buffer[15][0].data == "╔"
    assert terminal.screen.buffer[15][0].fg == "54e1ce"
    assert terminal.screen.buffer[0][50].data == "╔"
    assert terminal.screen.buffer[0][50].fg == "969cd5"
    assert terminal.screen.buffer[0][53].bg == "969cd5"
    assert terminal.screen.buffer[1][51].bg == "262735"
    assert terminal.screen.buffer[13][98].bg == "262735"
    assert terminal.screen.buffer[28][48].bg == "default"
    assert terminal.screen.cursor.hidden
    terminal.child.send("\x1b[<32;75;22M")
    terminal.wait(lambda: "MOVE  1 ↔ 2" in terminal.screen.display[29] and "↔ Swap" in terminal.screen.display[29])
    assert terminal.screen.buffer[0][50].data == "┌"
    assert terminal.screen.buffer[0][53].bg == "default"
    assert terminal.screen.buffer[13][98].bg == "default"
    assert terminal.screen.buffer[28][98].bg == "262735"
    terminal.child.send("\x1b[<0;75;7m")
    terminal.wait(lambda: origin(terminal, 1) == (50, 0) and origin(terminal, 3) == (0, 15))
    terminal.focused(1)
    terminal.command('test "$original_pid" = "$$" && stty size', "swap-size", "13 48\n")
    assert "MOVE" not in "".join(terminal.screen.display)
    assert "↔ Swap" not in "".join(terminal.screen.display)
    assert terminal.screen.buffer[28][98].bg == "default"
    assert any("SOURCE-READY" in row[51:] for row in terminal.screen.display[:15])


@pytest.mark.parametrize("close_on_escape", [False, True])
def test_holding_escape_during_corner_drag_preserves_preview_and_application(sessions, close_on_escape):
    if close_on_escape:
        config = sessions.home / ".config/imx/config.toml"
        config.write_text("[panes]\nmouse = true\n[keybindings]\nclose_pane = { key = 'Escape' }\n")
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    destination = sessions.path / "corner-input.bin"
    terminal.child.sendline(shlex.join([sys.executable, str(ROOT / "tests/pane_app.py"), str(destination), "kitty"]))
    terminal.wait(lambda: destination.exists() and "\x1b[=31u" in terminal.capture.getvalue())
    pid = json.loads(destination.with_suffix(".json").read_text())["pid"]
    drag(terminal, (100, 1), (25, 15), release=False)
    terminal.visible("↔ Swap")
    terminal.child.send("\x1b[27;1:1u")
    time.sleep(0.5)
    terminal.child.send("\x1b[27;1:2u\x1b[27;1:3u\x1b[13u")
    terminal.wait(lambda: destination.stat().st_size > 0 or origin(terminal, 1) is None)
    assert psutil.pid_exists(pid)
    assert destination.read_bytes() == b"\x1b[13u"
    assert "↔ Swap" in terminal.screen.display[-1]
    terminal.child.send("\x1b[<32;75;15M\x1b[<0;75;15m")
    terminal.wait(lambda: terminal.screen.buffer[0][0].data == "┌")
    assert origin(terminal, 1) == (50, 0)
    terminal.child.send("\x1b[27;1:1u")
    if close_on_escape:
        terminal.wait(lambda: origin(terminal, 1) is None and not psutil.pid_exists(pid))
    else:
        terminal.wait(lambda: destination.read_bytes() == b"\x1b[13u\x1b[27u")


def test_move_preview_uses_current_colors_after_terminal_reset(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    colors = r"\033]10;rgb:ff/00/00\007\033]11;rgb:00/00/ff\007"
    for marker, changes, background, preview, inverse in [
        ("A", "", "default", "262735", "e5e6f5"),
        ("B", colors, "0000ff", "2627f5", "e52735"),
        ("C", r"\033]110\007\033]111\007", "default", "262735", "e5e6f5"),
        ("D", colors, "0000ff", "2627f5", "e52735"),
        ("E", r"\033]111\007", "default", "262735", "e52735"),
        ("F", r"\033]110\007", "default", "262735", "e5e6f5"),
    ]:
        terminal.child.sendline(rf"printf '{changes}\033[2J\033[16;25H\033[7m{marker}\033[0m\033[H'")
        terminal.wait(lambda: terminal.screen.buffer[16][75].data == marker)
        assert terminal.screen.buffer[15][75].bg == background
        drag(terminal, (1, 1), (75, 15), release=False)
        terminal.visible("↔ Swap")
        assert terminal.screen.buffer[15][75].bg == preview
        assert terminal.screen.buffer[16][75].reverse
        assert terminal.screen.buffer[16][75].fg == inverse
        terminal.child.send("\x1b[<0;1;1m")
        terminal.wait(lambda: terminal.screen.buffer[0][50].data == "┌" and not terminal.screen.cursor.hidden)
        assert terminal.screen.buffer[15][75].bg == background
        terminal.focus(1)


@pytest.mark.parametrize("cancel", ["return", "gap", "focus", "resize"])
def test_cancel_corner_drag_keeps_layout_and_clears_preview(sessions, cancel):
    config = sessions.home / ".config/imx/config.toml"
    config.write_text("[panes]\nmouse = true\nhorizontal_gap = 4\n")
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    drag(terminal, (53, 30), (24, 8), release=False)
    terminal.visible("MOVE  1 ↔ 0")
    assert terminal.screen.buffer[8][24].bg == "262735"
    end = (24, 8)
    if cancel == "focus":
        terminal.focus(0)
    elif cancel == "resize":
        terminal.screen.resize(lines=32, columns=100)
        terminal.child.setwinsize(32, 100)
        terminal.wait(lambda: terminal.screen.buffer[31][0].data == "└")
    else:
        end = (75, 8) if cancel == "return" else (50, 8)
        terminal.child.send(f"\x1b[<32;{end[0]};{end[1]}M")
        terminal.visible("Drag to another pane")
        assert terminal.screen.buffer[0][0].data == "┌"
        assert terminal.screen.buffer[8][24].bg == "default"
    terminal.child.send(f"\x1b[<0;{end[0]};{end[1]}m")
    terminal.wait(lambda: not terminal.screen.cursor.hidden and terminal.screen.buffer[0][0].data == "┌")
    terminal.command("stty size", "after-cancel", "30 46\n" if cancel == "resize" else "28 46\n")
    assert origin(terminal, 0) == (0, 0)
    assert origin(terminal, 1) == (52, 0)
    assert "MOVE" not in "".join(terminal.screen.display)
    assert "↔ Swap" not in "".join(terminal.screen.display)
    assert terminal.screen.buffer[8][24].bg == "default"
    terminal.wait(lambda: not terminal.screen.cursor.hidden)


@pytest.mark.parametrize("start", [(25, 1), (1, 8), (75, 30), (100, 22)])
def test_outer_edge_drag_cannot_swap_panes(sessions, start):
    terminal = PaneTerminal(sessions)
    make_grid(terminal, "down")
    end = (75, 22) if start[0] <= 50 else (25, 8)
    drag(terminal, start, end)
    terminal.command("stty size", "outer-size", "13 48\n")
    assert origin(terminal, 0) == (0, 0)
    assert origin(terminal, 2) == (50, 15)


def test_corner_drop_on_another_corner_exchanges_panes(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    drag(terminal, (50, 8), (70, 8))
    terminal.wait(lambda: origin(terminal, 1) == (70, 0))
    drag(terminal, (71, 1), (70, 30), release=False)
    terminal.visible("MOVE  1 ↔ 0")
    terminal.visible("↔ Swap")
    terminal.command("stty size", "preview-size", "28 28\n")
    terminal.child.send("\x1b[<0;70;30m")
    terminal.wait(lambda: origin(terminal, 1) == (0, 0) and origin(terminal, 0) == (70, 0))
    terminal.command("stty size", "swapped-size", "28 68\n")


@pytest.mark.parametrize("primary", ["right", "down"])
def test_crossing_follows_drag_direction_and_double_click_is_local(sessions, primary):
    terminal = PaneTerminal(sessions)
    upper_right, lower_left = make_grid(terminal, primary)
    drag(terminal, (51, 16), (52, 21), alt=True)
    terminal.wait(lambda: origin(terminal, lower_left) == (0, 20) and origin(terminal, 2) == (50, 20))
    drag(terminal, (50, 20), (60, 21), alt=True)
    terminal.wait(lambda: origin(terminal, upper_right) == (60, 0) and origin(terminal, 2) == (60, 20))
    terminal.click(60, 25)
    terminal.click(60, 25)
    terminal.wait(lambda: origin(terminal, 2) == (50, 20))
    assert origin(terminal, upper_right) == (60, 0)


@pytest.mark.parametrize("start,drop,side,expected", [
    ((100, 1), (25, 1), "↑ Move above", {0: (0, 15), 1: (0, 0)}),
    ((100, 1), (25, 30), "↓ Move below", {0: (0, 0), 1: (0, 15)}),
    ((100, 1), (1, 15), "← Move left", {0: (50, 0), 1: (0, 0)}),
    ((100, 1), (50, 15), "→ Move right", {0: (0, 0), 1: (50, 0)}),
    ((53, 1), (25, 3), "↑ Move above", {0: (0, 15), 1: (0, 0)}),
    ((100, 2), (25, 28), "↓ Move below", {0: (0, 0), 1: (0, 15)}),
    ((51, 29), (5, 15), "← Move left", {0: (50, 0), 1: (0, 0)}),
    ((98, 30), (46, 15), "→ Move right", {0: (0, 0), 1: (50, 0)}),
])
def test_move_corner_to_split_target(sessions, start, drop, side, expected):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.child.sendline("original_pid=$$")
    drag(terminal, start, drop, release=False)
    terminal.wait(lambda: side in terminal.screen.display[29][:50] and "MOVE  1 " in terminal.screen.display[29][50:])
    assert origin(terminal, 1) == (50, 0)
    terminal.child.send(f"\x1b[<0;{drop[0]};{drop[1]}m")
    terminal.wait(lambda: {n: origin(terminal, n) for n in expected} == expected)
    terminal.focused(1)
    size = "13 98\n" if expected[0][0] == expected[1][0] else "28 48\n"
    terminal.command('test "$original_pid" = "$$" && stty size', "moved-size", size)
    assert terminal.screen.buffer[7][12].bg == "default"
    assert terminal.screen.buffer[22][36].bg == "default"
    terminal.child.send("\x1bw")
    terminal.wait(lambda: origin(terminal, 1) is None and origin(terminal, 0) == (0, 0))
    terminal.command("stty size", "remaining-size", "28 98\n")


def test_corner_preview_follows_each_edge_and_restores_the_previous_area(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.child.send("\x1b[<0;100;1M")
    terminal.visible("Drag to another pane")
    for x, y, label, columns, rows in [
        (50, 15, "→ Move right", range(25, 49), range(1, 29)),
        (25, 30, "↓ Move below", range(1, 49), range(15, 29)),
        (25, 15, "↔ Swap", range(1, 49), range(1, 29)),
        (1, 15, "← Move left", range(1, 25), range(1, 29)),
        (25, 1, "↑ Move above", range(1, 49), range(1, 15)),
        (45, 27, "↔ Swap", range(1, 49), range(1, 29)),
        (49, 29, "→ Move right", range(25, 49), range(1, 29)),
        (48, 29, "↓ Move below", range(1, 49), range(15, 29)),
        (50, 30, "↔ Swap", range(1, 49), range(1, 29)),
    ]:
        terminal.child.send(f"\x1b[<32;{x};{y}M")
        terminal.visible(label)
        for row in range(1, 29):
            for col in range(1, 49):
                expected = "262735" if col in columns and row in rows else "default"
                assert terminal.screen.buffer[row][col].bg == expected, (label, col, row)
    terminal.child.send("\x1b[<0;100;1m")
    terminal.wait(lambda: terminal.screen.buffer[0][0].data == "┌" and not terminal.screen.cursor.hidden)
    assert all(terminal.screen.buffer[row][col].bg == "default" for row in range(1, 29) for col in range(1, 49))
    assert origin(terminal, 1) == (50, 0)


def test_corner_preview_at_minimum_size_rejects_impossible_split(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.screen.resize(lines=5, columns=24)
    terminal.child.setwinsize(5, 24)
    terminal.wait(lambda: origin(terminal, 1) == (12, 0))
    drag(terminal, (13, 1), (6, 1), release=False)
    terminal.visible("NO ROOM")
    assert terminal.screen.buffer[0][0].fg == "ff8987"
    assert terminal.screen.buffer[2][5].bg == "default"
    terminal.child.send("\x1b[<0;6;1m")
    terminal.wait(lambda: terminal.screen.buffer[0][0].data == "┌")
    assert origin(terminal, 1) == (12, 0)
    drag(terminal, (13, 1), (6, 3), release=False)
    terminal.wait(lambda: "↔ Swap" in terminal.screen.display[4][:12] and "MOVE" in terminal.screen.display[4][12:])
    terminal.child.send("\x1b[<0;6;3m")
    terminal.wait(lambda: origin(terminal, 1) == (0, 0) and origin(terminal, 0) == (12, 0))


@pytest.mark.parametrize("direction", ["right", "down"])
@pytest.mark.parametrize("edge", [0, 1])
def test_drag_resizes_live_and_preserves_proportions(sessions, direction, edge):
    terminal = PaneTerminal(sessions)
    terminal.split(direction)
    terminal.visible("1: shell")
    horizontal = direction == "right"
    start = (50 + edge, 8) if horizontal else (25, 15 + edge)
    end = (65 + edge, 8) if horizontal else (25, 20 + edge)
    drag(terminal, start, end, release=False)
    terminal.wait(lambda: origin(terminal, 1) == ((65, 0) if horizontal else (0, 20)))
    terminal.focused(1)
    terminal.command("stty size", "live-size", "28 33\n" if horizontal else "8 98\n")
    terminal.child.send(f"\x1b[<0;{end[0]};{end[1]}m")
    terminal.focus(0)
    terminal.command("stty size", "first-size", "28 63\n" if horizontal else "18 98\n")
    terminal.focus(1)

    terminal.screen.resize(lines=6, columns=15)
    terminal.child.setwinsize(6, 15)
    terminal.command("stty size", "minimum-size", "4 10\n" if horizontal else "3 13\n")
    terminal.screen.resize(lines=60, columns=200)
    terminal.child.setwinsize(60, 200)
    terminal.wait(lambda: origin(terminal, 1) == ((130, 0) if horizontal else (0, 40)))
    terminal.command("stty size", "expanded-size", "58 68\n" if horizontal else "18 198\n")
    terminal.focus(0)
    terminal.command("stty size", "expanded-first-size", "58 128\n" if horizontal else "38 198\n")


@pytest.mark.parametrize("direction", ["right", "down"])
def test_drag_clamps_to_nested_pane_minimums(sessions, direction):
    terminal = PaneTerminal(sessions)
    terminal.split(direction)
    terminal.visible("1: shell")
    terminal.split(direction)
    terminal.visible("2: shell")
    horizontal = direction == "right"
    start = (50, 8) if horizontal else (25, 15)
    end = (100, 8) if horizontal else (25, 30)
    drag(terminal, start, end)
    terminal.wait(lambda: origin(terminal, 1) == ((76, 0) if horizontal else (0, 20)))
    terminal.command("stty size", "third-minimum", "28 10\n" if horizontal else "3 98\n")
    terminal.focus(1)
    terminal.command("stty size", "second-minimum", "28 10\n" if horizontal else "3 98\n")

    start = (76, 8) if horizontal else (25, 20)
    end = (1, 8) if horizontal else (25, 1)
    drag(terminal, start, end)
    terminal.wait(lambda: origin(terminal, 1) == ((12, 0) if horizontal else (0, 5)))
    terminal.command("stty size", "second-expanded", "28 42\n" if horizontal else "10 98\n")
    terminal.focus(2)
    terminal.command("stty size", "third-expanded", "28 42\n" if horizontal else "11 98\n")
    terminal.focus(0)
    terminal.command("stty size", "first-minimum", "28 10\n" if horizontal else "3 98\n")


def test_drag_nested_separator_and_intersection(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.split("down")
    terminal.visible("2: shell")
    terminal.focus(0)
    terminal.split("down")
    terminal.visible("3: shell")

    drag(terminal, (50, 15), (65, 20), alt=True)
    terminal.wait(lambda: origin(terminal, 2) == (65, 15))
    assert origin(terminal, 3) == (0, 15)
    drag(terminal, (80, 16), (80, 21))
    terminal.wait(lambda: origin(terminal, 2) == (65, 20))
    assert origin(terminal, 3) == (0, 15)
    terminal.focused(3)
    terminal.command("stty size", "unchanged-left", "13 63\n")
    terminal.focus(2)
    terminal.command("stty size", "nested-bottom", "8 33\n")
    terminal.focus(1)
    terminal.command("stty size", "nested-top", "18 33\n")


def test_drag_uses_final_release_position_and_preserves_click_size(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.child.send("\x1b[<0;50;8M\x1b[<0;61;8m")
    terminal.wait(lambda: origin(terminal, 1) == (61, 0))
    terminal.click(62, 8)
    terminal.command("stty size", "clicked-size", "28 37\n")
    terminal.focused(1)


def test_queued_drag_reports_preserve_release_and_keyboard_order(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.child.send("\x1b[<0;50;8M\x1b[<32;65;8M\x1b[<0;50;8m")
    terminal.command("stty size", "original-size", "28 48\n")
    terminal.child.send("\x1b[<0;50;8M\x1b[<32;55;8M\x1b[<32;66;8M\x1b0\x1b[<0;75;8m")
    terminal.focused(0)
    terminal.wait(lambda: origin(terminal, 1) == (66, 0))
    terminal.command("stty size", "left-size", "28 64\n")


@pytest.mark.parametrize("limit", [resource.RLIMIT_AS, resource.RLIMIT_DATA, resource.RLIMIT_NPROC],
                         ids=["address-space", "data", "threads"])
def test_drag_preserves_shells_with_limited_worker_resources(sessions, limit):
    terminal = PaneTerminal(sessions)
    make_grid(terminal, "down")
    for number in range(4):
        terminal.focus(number)
        terminal.child.sendline(
            "original_pid=$$; printf '%04d history\\n' {1..500}; "
            f"printf 'READY-%s\\n' {number}"
        )
        terminal.visible(f"READY-{number}")

    # 仅限制工作区进程。按实际占用预留重排空间，兼容不同架构和构建模式。
    workspace = psutil.Process(terminal.child.pid)
    memory = workspace.memory_info()
    soft = {
        resource.RLIMIT_AS: memory.vms + 3 * 1024 * 1024,
        resource.RLIMIT_DATA: memory.data + 3 * 1024 * 1024,
        resource.RLIMIT_NPROC: 0,
    }[limit]
    _, hard = resource.prlimit(workspace.pid, limit)
    resource.prlimit(workspace.pid, limit, (soft, hard))
    for start, target in ((50, 52), (52, 50)):
        drag(terminal, (start, 15), (target, 15), alt=True)
        terminal.wait(lambda: origin(terminal, 2) == (target, 15) and origin(terminal, 3) == (target, 0))
        for number in range(4):
            terminal.focus(number)
            width = target - 2 if number < 2 else 98 - target
            terminal.command('test "$original_pid" = "$$" && stty size', f"size-{number}", f"13 {width}\n")


def test_drag_reflows_idle_panes_and_preserves_live_sizes_across_reads(sessions):
    terminal = PaneTerminal(sessions)
    make_grid(terminal, "down")
    for number in range(4):
        terminal.focus(number)
        terminal.child.sendline(
            f"tty > tty-{number}; printf '%04d long line of history\\n' {{1..800}}; "
            f"printf '\\033[2J\\033[H%032d%sEND-{number}' 0 中; exec sleep 60"
        )
        terminal.visible(f"END-{number}")
    terminals = []
    try:
        for number in range(4):
            path = (sessions.path / f"tty-{number}").read_text().strip()
            terminals.append(os.open(path, os.O_RDONLY | os.O_NOCTTY))
        terminal.child.send("\x1b[<8;50;15M")
        for target in (65, 35, 50):
            terminal.child.send("\x1b[<32;51;15M\x1b[<32;52;15M" * 512 + f"\x1b[<32;{target};15M")
            terminal.wait(lambda: origin(terminal, 2) == (target, 15) and origin(terminal, 3) == (target, 0))
            widths = [target - 2] * 2 + [98 - target] * 2
            terminal.wait(lambda: [os.get_terminal_size(tty).columns for tty in terminals] == widths)
            for number, width in enumerate(widths):
                start = (0 if number < 2 else target) + 1
                column = start if width == 33 else start + 32
                terminal.wait(lambda: any(
                    terminal.screen.buffer[y][column].data == "中" and f"中END-{number}" in row
                    for y, row in enumerate(terminal.screen.display)
                ))
        terminal.child.send("\x1b[<0;50;15m")
    finally:
        for tty in terminals:
            os.close(tty)


@pytest.mark.parametrize("number", [0, 1], ids=["named", "plain"])
def test_long_history_shows_one_shot_resize_updates_before_mouse_release(sessions, number):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.focus(number)
    # 程序只在收到 SIGWINCH 时刷新，不依赖定时输出唤醒工作区。
    program = r"""
import os, signal
def draw(*_):
    cols = os.get_terminal_size(1).columns
    os.write(1, f"\x1b[2J\x1b[HRESIZED-{cols}".encode())
signal.signal(signal.SIGWINCH, draw)
draw()
while True:
    signal.pause()
"""
    script = shlex.join([sys.executable, "-c", program])
    terminal.child.sendline("printf '%04d history\\n' {1..800}; exec " + script)
    terminal.visible("RESIZED-48")
    terminal.child.send("\x1b[<0;50;8M")
    for target in (61, 39, 50):
        terminal.child.send(f"\x1b[<32;{target};8M")
        width = target - 2 if number == 0 else 98 - target
        column = 1 if number == 0 else target + 1
        terminal.wait(lambda: terminal.screen.display[1][column:].startswith(f"RESIZED-{width}"))
    terminal.child.send("\x1b[<0;50;8m")


def test_drag_updates_four_panes_with_continuous_synchronized_output(sessions):
    terminal = PaneTerminal(sessions)
    make_grid(terminal, "down")
    for number in range(4):
        terminal.focus(number)
        terminal.child.sendline(
            "printf '%04d history\\n' {1..800}; printf '\\033[?1049h'; "
            f"while true; do printf '\\033[?2026h\\033[2J\\033[HPTY-{number} '; stty size; "
            "printf '\\033[?2026l'; sleep 0.05; done"
        )
        terminal.visible(f"PTY-{number} 13 48")
    terminal.child.send("\x1b[<8;50;15M")
    for target, released in ((61, False), (39, False), (52, True)):
        terminal.child.send(f"\x1b[<0;{target};15m" if released else f"\x1b[<32;{target};15M")
        for number in range(4):
            width = target - 2 if number < 2 else 98 - target
            column = 1 if number < 2 else target + 1
            row = 1 if number in (0, 3) else 16
            terminal.wait(lambda: terminal.screen.display[row][column:].startswith(f"PTY-{number} 13 {width}"))


def test_double_click_centers_only_the_selected_nested_split(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.split("down")
    terminal.visible("2: shell")
    drag(terminal, (50, 8), (60, 8))
    drag(terminal, (80, 15), (80, 20))
    terminal.wait(lambda: origin(terminal, 2) == (60, 20))
    terminal.click(80, 20)
    terminal.command("stty size", "after-single", "8 38\n")
    time.sleep(0.5)
    terminal.click(80, 20)
    terminal.command("stty size", "after-timeout", "8 38\n")
    terminal.click(84, 21)
    terminal.click(84, 21)
    terminal.wait(lambda: origin(terminal, 2) == (60, 15))
    terminal.focused(2)
    terminal.command("stty size", "after-double", "13 38\n")


@pytest.mark.parametrize("direction", ["right", "down"])
@pytest.mark.parametrize("divide_first", [False, True])
def test_double_click_equalizes_neighboring_panes(sessions, direction, divide_first):
    terminal = PaneTerminal(sessions)
    terminal.screen.resize(lines=48, columns=120)
    terminal.child.setwinsize(48, 120)
    terminal.split(direction)
    terminal.visible("1: shell")
    if divide_first:
        terminal.focus(0)
    terminal.split(direction)
    terminal.visible("2: shell")

    horizontal = direction == "right"
    divider = (60, 8) if horizontal else (8, 24)
    terminal.click(*divider)
    terminal.click(*divider)
    terminal.focused(2)
    numbers = (0, 2, 1) if divide_first else (0, 1, 2)
    shares = (2, 3, 3) if divide_first else (3, 3, 2)
    start = 0
    for number, share in zip(numbers, shares):
        expected = (start, 0) if horizontal else (0, start)
        terminal.wait(lambda: origin(terminal, number) == expected)
        terminal.focus(number)
        span = share * (15 if horizontal else 6)
        size = f"46 {span - 2}\n" if horizontal else f"{span - 2} 118\n"
        terminal.command("stty size", f"centered-{number}", size)
        start += span


def test_double_click_shared_border_uses_neighbors_at_pointer(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.split("down")
    terminal.visible("2: shell")
    terminal.focus(1)
    terminal.split()
    terminal.visible("3: shell")

    terminal.click(50, 8)
    terminal.click(50, 8)
    terminal.wait(lambda: origin(terminal, 1) == (37, 0) and origin(terminal, 2) == (37, 15))
    assert origin(terminal, 3) == (75, 0)
    terminal.click(37, 22)
    terminal.click(37, 22)
    terminal.wait(lambda: origin(terminal, 1) == (50, 0) and origin(terminal, 2) == (50, 15))
    assert origin(terminal, 3) == (75, 0)
    terminal.focused(3)


def test_drag_with_scrolled_small_terminal(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.split("down")
    terminal.visible("2: shell")
    terminal.screen.resize(lines=30, columns=15)
    terminal.child.setwinsize(30, 15)
    terminal.wait(lambda: origin(terminal, 2) == (3, 15))
    drag(terminal, (8, 15), (8, 20))
    terminal.wait(lambda: origin(terminal, 2) == (3, 20))
    terminal.command("stty size", "small-drag-size", "8 10\n")
    terminal.screen.resize(lines=30, columns=100)
    terminal.child.setwinsize(30, 100)
    terminal.wait(lambda: origin(terminal, 2) == (50, 20))
    terminal.command("stty size", "restored-drag-size", "8 48\n")


def test_closing_pane_during_drag_cancels_capture(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.split("down")
    terminal.visible("2: shell")
    drag(terminal, (80, 15), (80, 20))
    terminal.wait(lambda: origin(terminal, 2) == (50, 20))
    terminal.focus(0)
    terminal.child.send("\x1b[<0;80;20M\x1bw")
    terminal.confirm_termination("dev")
    terminal.wait(lambda: origin(terminal, 0) is None and origin(terminal, 2) == (0, 20))
    terminal.child.send("\x1b[<32;80;24M\x1b[<0;80;24m")
    terminal.command("stty size", "after-close", "18 98\n")
    assert origin(terminal, 2) == (0, 20)
    drag(terminal, (80, 20), (80, 24))
    terminal.wait(lambda: origin(terminal, 2) == (0, 24))


@pytest.mark.parametrize("action", ["resize", "split", "focus"])
def test_layout_changes_during_drag_cancel_capture(sessions, action):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.child.send("\x1b[<0;50;8M")
    if action == "resize":
        terminal.command("printf ready", "drag-started", "ready")
        terminal.screen.resize(lines=30, columns=120)
        terminal.child.setwinsize(30, 120)
        terminal.wait(lambda: origin(terminal, 1) == (60, 0))
        expected = "28 58\n"
    elif action == "split":
        terminal.split("down")
        terminal.visible("2: shell")
        expected = "13 48\n"
    else:
        terminal.focus(0)
        expected = "28 48\n"
    terminal.child.send("\x1b[<32;80;8M\x1b[<0;80;8m")
    terminal.command("stty size", "after-change", expected)
    assert origin(terminal, 1) == ((60, 0) if action == "resize" else (50, 0))


def test_separator_drag_resizes_application_without_forwarding_mouse_events(sessions):
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.child.sendline("imx attach test")
    terminal.visible("1: test")
    destination = sessions.path / "resize-application.bin"
    terminal.child.sendline(shlex.join([sys.executable, str(ROOT / "tests/pane_app.py"), str(destination), "legacy"]))
    terminal.wait(lambda: destination.with_suffix(".json").exists() and destination.exists())
    terminal.visible("PANE_APPLICATION")
    drag(terminal, (50, 8), (65, 8), release=False)
    terminal.wait(lambda: json.loads(destination.with_suffix(".json").read_text())["cols"] == 33)
    terminal.child.send("\x1b[<0;65;8m")
    terminal.click(70, 3)
    terminal.wait(lambda: destination.read_bytes() == b"\x1b[<0;4;2M\x1b[<0;4;2m")
    drag(terminal, (70, 3), (20, 3))
    terminal.wait(lambda: destination.read_bytes().endswith(b"\x1b[<0;4;2M\x1b[<0;1;2m"))
    assert origin(terminal, 1) == (65, 0)
    assert json.loads(destination.with_suffix(".json").read_text())["cols"] == 33

import pytest

from test_panes import PaneTerminal
from test_pane_resize import drag, origin


def configure(sessions, horizontal, vertical, mouse=False):
    path = sessions.home / ".config/imx/config.toml"
    path.parent.mkdir(parents=True)
    path.write_text(f"[panes]\nhorizontal_gap = {horizontal}\nvertical_gap = {vertical}\nmouse = {str(mouse).lower()}\n")


@pytest.mark.parametrize("direction", ["right", "down"])
@pytest.mark.parametrize("divide_first", [False, True])
def test_nested_equal_panes_keep_fixed_gaps_on_resize(sessions, direction, divide_first):
    configure(sessions, 12, 2)
    terminal = PaneTerminal(sessions)
    terminal.split(direction)
    terminal.visible("1: shell")
    if divide_first:
        terminal.focus(0)
    terminal.split(direction)
    terminal.visible("2: shell")
    horizontal = direction == "right"
    terminal.command("stty size", "before", "28 14\n" if horizontal else "4 98\n")
    terminal.screen.resize(lines=58, columns=188)
    terminal.child.setwinsize(58, 188)
    terminal.command("stty size", "after", "56 36\n" if horizontal else "11 186\n")
    numbers = (0, 2, 1) if divide_first else (0, 1, 2)
    spans = (38, 38, 88) if horizontal else (13, 13, 28)
    position = 0
    for number, span in zip(numbers, spans if divide_first else reversed(spans)):
        assert origin(terminal, number) == ((position, 0) if horizontal else (0, position))
        terminal.focus(number)
        expected = f"56 {span - 2}\n" if horizontal else f"{span - 2} 186\n"
        terminal.command("stty size", f"resized-{number}", expected)
        position += span + (12 if horizontal else 2)


@pytest.mark.parametrize("direction", ["right", "down"])
def test_equal_local_split_uses_mapped_outer_separator(sessions, direction):
    horizontal = direction == "right"
    configure(sessions, 20 if horizontal else 0, 0 if horizontal else 5, mouse=True)
    terminal = PaneTerminal(sessions)
    if not horizontal:
        terminal.screen.resize(lines=40, columns=100)
        terminal.child.setwinsize(40, 100)
        terminal.command("stty size", "tall-terminal", "38 98\n")
    terminal.split(direction)
    terminal.visible("1: shell")
    drag(terminal, (40, 8) if horizontal else (20, 17), (20, 8) if horizontal else (20, 10))
    terminal.wait(lambda: origin(terminal, 1) == ((40, 0) if horizontal else (0, 15)))
    terminal.split("down" if horizontal else "right")
    terminal.visible("2: shell")
    terminal.focus(1)
    terminal.split(direction)
    terminal.visible("3: shell")
    rows, cols = (30, 260) if horizontal else (110, 100)
    terminal.screen.resize(lines=rows, columns=cols)
    terminal.child.setwinsize(rows, cols)
    terminal.wait(lambda: origin(terminal, 1) == ((80, 0) if horizontal else (0, 35)))
    assert origin(terminal, 3) == ((180, 0) if horizontal else (0, 75))
    for number in (1, 3):
        terminal.focus(number)
        terminal.command("stty size", f"local-{number}", "13 78\n" if horizontal else "33 48\n")


def test_gaps_preserve_nested_layout_focus_and_terminal_sizes(sessions):
    configure(sessions, 4, 2)
    terminal = PaneTerminal(sessions)
    terminal.split()
    terminal.visible("1: shell")
    terminal.split("down")
    terminal.visible("2: shell")
    assert origin(terminal, 1) == (52, 0)
    assert origin(terminal, 2) == (52, 16)
    assert all(not row[48:52].strip() for row in terminal.screen.display)
    assert all(not row[52:].strip() for row in terminal.screen.display[14:16])
    terminal.command("stty size", "nested-size", "12 46\n")
    for direction, number in [("D", 0), ("C", 1), ("B", 2)]:
        terminal.child.send(f"\x1b[1;3{direction}")
        terminal.focused(number)

    terminal.screen.resize(lines=60, columns=200)
    terminal.child.setwinsize(60, 200)
    terminal.wait(lambda: origin(terminal, 2) == (102, 31))
    terminal.command("stty size", "expanded-size", "27 96\n")
    assert all(not row[98:102].strip() for row in terminal.screen.display)
    assert all(not row[102:].strip() for row in terminal.screen.display[29:31])

    terminal.screen.resize(lines=6, columns=15)
    terminal.child.setwinsize(6, 15)
    terminal.wait(lambda: origin(terminal, 2) == (3, 1))
    terminal.command("stty size", "minimum-size", "3 10\n")
    terminal.screen.resize(lines=30, columns=100)
    terminal.child.setwinsize(30, 100)
    terminal.wait(lambda: origin(terminal, 2) == (52, 16))
    terminal.child.send("\x1bw")
    terminal.wait(lambda: origin(terminal, 2) is None)
    terminal.command("stty size", "remaining-size", "28 46\n")
    terminal.child.send("\x1bw")
    terminal.wait(lambda: origin(terminal, 1) is None)
    terminal.command("stty size", "full-size", "28 98\n")


@pytest.mark.parametrize("direction", ["right", "down"])
@pytest.mark.parametrize("position", range(6))
def test_gap_and_borders_drag_without_jumping(sessions, direction, position):
    configure(sessions, 4, 4, mouse=True)
    terminal = PaneTerminal(sessions)
    terminal.split(direction)
    terminal.visible("1: shell")
    horizontal = direction == "right"
    start = (48 + position, 8) if horizontal else (25, 13 + position)
    end = (start[0] + 10, 8) if horizontal else (25, start[1] + 3)
    terminal.click(*start)
    terminal.command("stty size", "before-drag", "28 46\n" if horizontal else "11 98\n")
    assert origin(terminal, 1) == ((52, 0) if horizontal else (0, 17))
    drag(terminal, start, end)
    terminal.wait(lambda: origin(terminal, 1) == ((62, 0) if horizontal else (0, 20)))
    terminal.focused(1)
    terminal.command("stty size", "after-drag", "28 36\n" if horizontal else "8 98\n")
    if horizontal:
        terminal.click(70, 3)
    else:
        terminal.click(25, 23)
    terminal.focused(1)
    terminal.focus(0)
    terminal.command("stty size", "first-size", "28 56\n" if horizontal else "14 98\n")
    if horizontal:
        assert all(not row[58:62].strip() for row in terminal.screen.display)
    else:
        assert all(not row.strip() for row in terminal.screen.display[16:20])

    terminal.screen.resize(lines=60, columns=200)
    terminal.child.setwinsize(60, 200)
    terminal.wait(lambda: origin(terminal, 1) == ((122, 0) if horizontal else (0, 38)))


@pytest.mark.parametrize("direction, gap", [("right", 77), ("down", 21), ("right", 255), ("down", 255)])
def test_gap_rejects_split_without_enough_space(sessions, direction, gap):
    configure(sessions, gap if direction == "right" else 0, gap if direction == "down" else 0)
    terminal = PaneTerminal(sessions)
    terminal.split(direction)
    terminal.visible("Not enough space to split this pane.")
    terminal.command("printf ready", "still-responsive", "ready")
    assert origin(terminal, 1) is None
    assert [row["NAME"] for row in sessions.sessions()] == ["dev"]


@pytest.mark.parametrize("direction, gap", [("right", 76), ("down", 20)])
def test_gap_allows_exact_minimum_pane_space(sessions, direction, gap):
    configure(sessions, gap if direction == "right" else 0, gap if direction == "down" else 0)
    terminal = PaneTerminal(sessions)
    terminal.split(direction)
    terminal.focused(1)
    terminal.command("stty size", "minimum-size", "28 10\n" if direction == "right" else "3 98\n")
    terminal.focus(0)
    terminal.command("stty size", "first-minimum", "28 10\n" if direction == "right" else "3 98\n")


@pytest.mark.parametrize("direction", ["right", "down"])
@pytest.mark.parametrize("gap", [1, 3])
def test_odd_gap_preserves_remaining_terminal_cells(sessions, direction, gap):
    configure(sessions, gap, gap)
    terminal = PaneTerminal(sessions)
    terminal.split(direction)
    terminal.visible("1: shell")
    available = (100 if direction == "right" else 30) - gap
    first = available // 2
    second = available - first
    assert origin(terminal, 1) == ((first + gap, 0) if direction == "right" else (0, first + gap))
    terminal.command("stty size", "second-size", f"28 {second - 2}\n" if direction == "right" else f"{second - 2} 98\n")
    terminal.focus(0)
    terminal.command("stty size", "first-size", f"28 {first - 2}\n" if direction == "right" else f"{first - 2} 98\n")


@pytest.mark.parametrize("direction", ["right", "down"])
def test_double_click_centers_split_and_keeps_equal_ratio(sessions, direction):
    configure(sessions, 3, 3, mouse=True)
    terminal = PaneTerminal(sessions)
    terminal.split(direction)
    terminal.visible("1: shell")
    horizontal = direction == "right"
    start = (50, 8) if horizontal else (25, 15)
    end = (60, 8) if horizontal else (25, 19)
    drag(terminal, start, end)
    terminal.wait(lambda: origin(terminal, 1) == ((61, 0) if horizontal else (0, 20)))
    terminal.click(*end)
    terminal.click(*end)
    terminal.wait(lambda: origin(terminal, 1) == ((51, 0) if horizontal else (0, 16)))
    terminal.focused(1)
    terminal.command("stty size", "centered-size", "28 47\n" if horizontal else "12 98\n")
    terminal.screen.resize(lines=61, columns=201)
    terminal.child.setwinsize(61, 201)
    terminal.wait(lambda: origin(terminal, 1) == ((102, 0) if horizontal else (0, 32)))


@pytest.mark.parametrize("direction", ["right", "down"])
def test_gap_drag_preserves_nested_minimums(sessions, direction):
    configure(sessions, 2, 2, mouse=True)
    terminal = PaneTerminal(sessions)
    terminal.split(direction)
    terminal.visible("1: shell")
    terminal.split(direction)
    terminal.visible("2: shell")
    horizontal = direction == "right"
    start = (51, 8) if horizontal else (25, 16)
    end = (100, 8) if horizontal else (25, 30)
    drag(terminal, start, end)
    terminal.wait(lambda: origin(terminal, 1) == ((74, 0) if horizontal else (0, 18)))
    terminal.command("stty size", "third-minimum", "28 10\n" if horizontal else "3 98\n")
    terminal.focus(1)
    terminal.command("stty size", "second-minimum", "28 10\n" if horizontal else "3 98\n")
    terminal.focus(0)
    terminal.command("stty size", "first-expanded", "28 70\n" if horizontal else "14 98\n")


@pytest.mark.parametrize("key", ["horizontal_gap", "vertical_gap"])
@pytest.mark.parametrize("value", ["-1", "256", "1.5", "true", "'2'", "[]", "{}"])
def test_invalid_gap_reports_configuration_field(sessions, key, value):
    path = sessions.home / ".config/imx/config.toml"
    path.parent.mkdir(parents=True)
    path.write_text(f"[panes]\n{key} = {value}\n")
    try:
        result = sessions.run("list", check=False)
        assert result.returncode != 0
        assert f"panes.{key}: expected an integer from 0 to 255" in result.stderr
    finally:
        path.unlink()

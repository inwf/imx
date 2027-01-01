import csv
import io
import json
import os
import shutil
import signal
import time

import pexpect
import psutil
import pytest

from conftest import ScreenProcess


def spawn_workspace(sessions, name="dev", *, rows=24, cols=100, takeover=False, state=None, cwd=None):
    sessions.environment["XDG_STATE_HOME"] = str(state or sessions.home / ".local/state")
    (sessions.home / ".hushlogin").touch()
    child = ScreenProcess(
        str(sessions.binary), ["ws", *(["takeover"] if takeover else []), name],
        cwd=str(cwd or sessions.path), env=sessions.environment, dimensions=(rows, cols),
        encoding="utf-8", timeout=10,
    )
    child.delaybeforesend = 0
    sessions.clients.append(child)
    return child


def ws_rows(sessions):
    return list(csv.DictReader(io.StringIO(sessions.run("ws").stdout), delimiter="\t"))


def leave(child):
    child.send("\x1bsl")
    child.expect(pexpect.EOF)
    child.close()
    assert child.exitstatus == 0


def saved(sessions, name="dev"):
    return json.loads((sessions.home / f".local/state/imx/workspaces/{name}.json").read_text())


def active(sessions, count=1, *, online=0, name="dev"):
    sessions.wait(lambda: any(row["NAME"] == name and row["PANES"] == str(count)
                              and row["ONLINE"] == str(online) for row in ws_rows(sessions)))


def attach(child, name, number=0):
    child.sendline(f"imx attach {name}")
    child.expect_screen(f"{number}: {name} ")


def start_local_job(sessions, child):
    child.sendline("sleep 180 & echo $$ $! >local.pids")
    child.expect_prompt()
    shell, job = (sessions.path / "local.pids").read_text().split()
    return psutil.Process(int(shell)), psutil.Process(int(job))


def test_completed_attach_keeps_local_shell_and_job_across_switch(sessions):
    ops = spawn_workspace(sessions, "ops")
    ops.expect_prompt()
    leave(ops)
    child = spawn_workspace(sessions)
    child.expect_prompt()
    shell, job = start_local_job(sessions, child)
    attach(child, "api")
    active(sessions, online=1)
    child.send("\x1b]")
    child.expect_screen("[ops]")
    child.send("\x1b[")
    child.expect_screen("[dev]")
    child.expect_screen("0: api ")
    assert shell.is_running() and job.is_running()
    child.send("\x1b\\")
    child.expect_screen("0: shell ")
    child.sendline("printf 'local-%s-%s\\n' $$ $!")
    child.expect_screen(f"local-{shell.pid}-{job.pid}")
    active(sessions)
    leave(child)
    assert not shell.is_running() and not job.is_running()


def test_shared_session_detach_keeps_destination_binding(sessions):
    ops = spawn_workspace(sessions, "ops")
    ops.expect_prompt()
    attach(ops, "api")
    leave(ops)
    original = saved(sessions, "ops")["panes"]
    child = spawn_workspace(sessions)
    child.expect_prompt()
    attach(child, "api")
    child.send("\x1b]")
    child.expect_screen("[ops]")
    child.expect_screen("0: api ")
    child.send("\x1b\\")
    child.expect(pexpect.EOF, timeout=3)
    assert saved(sessions, "ops")["panes"] == original
    assert saved(sessions)["panes"] == original
    assert [s["NAME"] for s in sessions.sessions()] == ["api"]


@pytest.mark.parametrize("outer", [False, True])
def test_foreground_takeover_returns_to_background_workspace(sessions, outer):
    if outer:
        child = sessions.spawn(None, initialize=False)
        child.expect_prompt()
        child.sendline("export OUTER=kept; imx ws dev")
        child.expect_screen("[dev]")
    else:
        child = spawn_workspace(sessions)
    child.expect_prompt()
    shell, job = start_local_job(sessions, child)
    child.sendline("imx ws ops")
    child.expect_screen("[ops]")
    active(sessions, name="ops")
    takeover = spawn_workspace(sessions, "ops", takeover=True)
    takeover.expect_prompt()
    child.wait_screen(lambda: "[dev]" in child.screen.display[-1], timeout=3)
    assert shell.is_running() and job.is_running()
    assert {row["NAME"]: row["CLIENTS"] for row in ws_rows(sessions)} == {"dev": "1", "ops": "1"}
    assert sessions.run("ws", "rm", "dev", check=False).returncode != 0
    child.sendline("printf 'resumed-%s\\n' $$")
    child.expect_screen(f"resumed-{shell.pid}")
    leave(takeover)
    if outer:
        child.send("\x1bsl")
        child.wait_screen(lambda: "[dev]" not in child.screen.display[-1])
        child.sendline("printf 'outer-%s\\n' \"$OUTER\"")
        child.expect_screen("outer-kept")
    else:
        leave(child)


def test_plain_workspace_splits_save_only_layout_and_focus(sessions):
    child = spawn_workspace(sessions)
    child.expect_prompt()
    child.send("\x1bd")
    child.expect_screen("1: shell ")
    child.send("\x1bD")
    child.expect_screen("2: shell ")
    child.sendline("export TEMP_VALUE=original; imx")
    child.expect_screen("No sessions.")
    active(sessions, 3)
    before = saved(sessions)
    assert before["focus"] == 2
    assert all(p["session_id"] is None and not p["session"] for p in before["panes"])
    assert sessions.run("ls").stdout == "No sessions.\n"
    leave(child)

    restored = spawn_workspace(sessions)
    restored.expect_prompt()
    restored.sendline("printf 'fresh-%s\\n' \"${TEMP_VALUE-unset}\"")
    restored.expect_screen("fresh-unset")
    assert restored.screen.cursor.x > restored.screen.columns // 2
    assert restored.screen.cursor.y > restored.screen.lines // 2
    leave(restored)
    assert saved(sessions) == before
    assert sessions.sessions() == []


def test_local_shell_keeps_running_and_drains_output_while_away(sessions):
    child = spawn_workspace(sessions)
    child.expect_prompt()
    child.sendline("export LOCAL_VALUE=left; echo $$ >left.pid; imx ws ops")
    child.expect_screen("[ops]")
    child.sendline("export LOCAL_VALUE=right; echo $$ >right.pid; imx ws dev")
    child.expect_screen("[dev]")
    child.sendline("printf 'back-%s-%s\\n' \"$LOCAL_VALUE\" $$")
    child.expect_screen("back-left-" + (sessions.path / "left.pid").read_text().strip())
    child.sendline("echo waiting; while [ ! -e go ]; do sleep .01; done; "
                   "seq 20000; touch done; printf 'job-%s\\n' finished")
    child.expect_screen("waiting")
    child.send("\x1b]")
    child.expect_screen("[ops]")
    child.sendline("touch go; printf 'back-%s-%s\\n' \"$LOCAL_VALUE\" $$")
    child.expect_screen("back-right-" + (sessions.path / "right.pid").read_text().strip())
    sessions.wait(lambda: (sessions.path / "done").exists())
    child.setwinsize(28, 120)
    child.send("\x1b[")
    child.expect_screen("job-finished")
    child.sendline("stty size")
    child.expect_screen("26 118")
    child.send("\x1bd")
    child.expect_screen("1: shell ")
    active(sessions, 2)
    leave(child)
    assert sessions.sessions() == []
    assert all(row["CLIENTS"] == "0" for row in ws_rows(sessions))


@pytest.mark.parametrize("command", ["attach", "read"])
def test_manual_detach_returns_to_local_shell_and_clears_binding(sessions, command):
    if command == "read":
        sessions.spawn("api")
    child = spawn_workspace(sessions)
    child.expect_prompt()
    child.sendline(f"export LOCAL_VALUE=here; imx {command} api")
    child.expect_screen("0: api [read]" if command == "read" else "0: api ")
    active(sessions, online=1)
    assert saved(sessions)["panes"][0]["read_only"] == (command == "read")
    child.send("\x1b\\")
    child.expect_screen("0: shell ")
    child.sendline("printf 'local-%s\\n' \"$LOCAL_VALUE\"")
    child.expect_screen("local-here")
    active(sessions)
    leave(child)
    assert saved(sessions)["panes"][0]["session_id"] is None
    restored = spawn_workspace(sessions)
    restored.expect_prompt()
    restored.expect_screen("0: shell ")
    assert [s["NAME"] for s in sessions.sessions()] == ["api"]
    leave(restored)


def test_attach_completing_in_background_updates_only_its_own_layout(sessions):
    child = spawn_workspace(sessions)
    child.expect_prompt()
    child.sendline("imx ws ops")
    child.expect_screen("[ops]")
    child.sendline("imx ws dev")
    child.expect_screen("[dev]")
    child.sendline("export LOCAL_VALUE=kept; while [ ! -e go ]; do sleep .01; done; imx attach api")
    child.send("\x1b]")
    child.expect_screen("[ops]")
    (sessions.path / "go").touch()
    sessions.wait(lambda: any(row["CLIENTS"] == "1" for row in sessions.sessions()))
    sessions.wait(lambda: saved(sessions)["panes"][0]["session"] == "api", timeout=3)
    assert saved(sessions, "ops")["panes"][0]["session_id"] is None
    child.send("\x1b[")
    child.expect_screen("0: api ")
    child.send("\x1b\\")
    child.expect_screen("0: shell ")
    child.sendline("printf 'local-%s\\n' \"$LOCAL_VALUE\"")
    child.expect_screen("local-kept")
    leave(child)


def test_takeover_of_background_workspace_preserves_foreground(sessions):
    child = spawn_workspace(sessions)
    child.expect_prompt()
    child.sendline("export LOCAL_VALUE=private; imx ws ops")
    child.expect_screen("[ops]")
    child.sendline("export LOCAL_VALUE=foreground; echo ready")
    child.expect_prompt()
    assert sessions.run("ws", "rm", "dev", check=False).returncode != 0
    takeover = spawn_workspace(sessions, takeover=True)
    takeover.expect_prompt()
    takeover.sendline("printf 'new-%s\\n' \"${LOCAL_VALUE-unset}\"")
    takeover.expect_screen("new-unset")
    child.sendline("printf 'kept-%s\\n' \"$LOCAL_VALUE\"")
    child.expect_screen("kept-foreground")
    child.send("\x1b[")
    child.expect_screen("Local shell")
    child.expect_screen("[read]")
    leave(child)
    leave(takeover)
    assert sessions.sessions() == []


def test_workspace_create_split_and_restore(sessions):
    c = spawn_workspace(sessions)
    c.expect_prompt()
    attach(c, "left")
    c.sendline("printf 'saved-%s\\n' left")
    c.expect_screen("saved-left")
    c.send("\x1bd")
    c.expect_screen("1: shell ")
    attach(c, "right", 1)
    c.sendline("printf 'saved-%s\\n' right")
    c.expect_screen("saved-right")
    c.send("\x1bD")
    c.expect_screen("2: shell ")
    attach(c, "bottom", 2)
    c.sendline("printf 'saved-%s\\n' bottom")
    c.expect_screen("saved-bottom")
    active(sessions, 3, online=3)
    c.send("\x1b1")
    leave(c)
    rows = ws_rows(sessions)
    assert rows == [dict(NAME="dev", PANES="3", ONLINE="3", CLIENTS="0", UPDATED=rows[0]["UPDATED"])]
    original = saved(sessions)
    assert original["focus"] == 1
    before = [row["PID"] for row in sessions.sessions()]
    c = spawn_workspace(sessions)
    for label in ("saved-left", "saved-right", "saved-bottom"):
        c.expect_screen(label)
    assert [row["PID"] for row in sessions.sessions()] == before
    assert c.screen.cursor.x >= 50 and c.screen.cursor.y < 12
    c.send("\x1bz")
    c.expect_screen("[zoom]")
    assert "[dev]" in c.screen.display[-1]
    leave(c)
    assert saved(sessions)["geometry"] == original["geometry"]


@pytest.mark.parametrize("cols", [79, 80, 81, 150])
def test_workspace_name_centered_on_border_not_in_pty(sessions, cols):
    c = spawn_workspace(sessions, cols=cols)
    c.expect_prompt()
    c.send("\x1bd")
    c.expect_screen("1: shell ")
    attach(c, "shell-2", 1)
    c.wait_screen(lambda: "[dev]" in c.screen.display[-1])
    bottom = c.screen.display[-1]
    assert bottom.index("[dev]") == (cols - 5) // 2
    assert bottom.count("[dev]") == 1
    assert all("[dev]" not in line for line in c.screen.display[:-1])
    assert "[dev]" not in sessions.run("cat", "shell-2").stdout
    c.send("\x1bw")
    c.expect_screen("Terminate session shell-2")
    assert "[dev]" not in c.screen.display[-1]
    c.send("\x1b")
    c.wait_screen(lambda: "[dev]" in c.screen.display[-1])
    leave(c)


def test_detach_reconnect_and_close(sessions):
    c = spawn_workspace(sessions)
    c.expect_prompt()
    attach(c, "shell-1")
    c.send("\x1bd")
    c.expect_screen("1: shell ")
    attach(c, "shell-2", 1)
    leave(c)
    c = spawn_workspace(sessions)
    c.expect_screen("0: shell-1")
    c.expect_screen("1: shell-2")
    c.send("\x1b\\")
    c.expect_screen("Detached")
    sessions.wait(lambda: [s["CLIENTS"] for s in sessions.sessions()] == ["1", "0"])
    c.send("\r")
    c.expect_screen("1: shell-2")
    sessions.wait(lambda: [s["CLIENTS"] for s in sessions.sessions()] == ["1", "1"])
    c.send("\x1bw")
    c.expect_screen("Terminate session shell-2")
    c.send("\r")
    sessions.wait(lambda: [s["NAME"] for s in sessions.sessions()] == ["shell-1"])
    c.wait_screen(lambda: "shell-2" not in c.screen.display[0])
    c.send("\x1b\\")
    c.expect(pexpect.EOF)
    assert sessions.sessions()[0]["CLIENTS"] == "0"
    c = spawn_workspace(sessions)
    c.expect_prompt()
    c.send("\x1bw")
    c.expect_screen("Terminate session shell-1")
    c.send("\r")
    c.expect(pexpect.EOF)
    assert sessions.sessions() == []
    assert saved(sessions)["panes"] == []


def test_switch_workspaces_from_shell_and_picker(sessions):
    c = spawn_workspace(sessions)
    c.expect_prompt()
    c.sendline("imx ws")
    c.expect_screen("* dev")
    c.sendline("imx ws ops")
    c.expect_screen("[ops]")
    c.expect_screen("0: shell ")
    c.send("\x1bs")
    c.expect_screen("Workspaces")
    c.send("k\r")
    c.wait_screen(lambda: "[dev]" in c.screen.display[-1])
    c.expect_screen("0: shell ")
    c.send("\x1b]")
    c.wait_screen(lambda: "[ops]" in c.screen.display[-1])
    c.send("\x1b[")
    c.wait_screen(lambda: "[dev]" in c.screen.display[-1])
    c.sendline("imx ws leave")
    c.expect(pexpect.EOF)
    assert sessions.sessions() == []
    sessions.run("ws", "rename", "ops", "new")
    assert [row["NAME"] for row in ws_rows(sessions)] == ["dev", "new"]
    sessions.run("ws", "rm", "dev")
    assert sessions.sessions() == []
    assert [row["NAME"] for row in ws_rows(sessions)] == ["new"]


def test_editor_viewer_and_takeover(sessions):
    editor = spawn_workspace(sessions)
    editor.expect_prompt()
    active(sessions)
    viewer = spawn_workspace(sessions, cols=65, rows=16)
    viewer.expect_screen("[read]")
    viewer.expect_screen("Local shell")
    assert ws_rows(sessions)[0]["CLIENTS"] == "2"
    assert sessions.run("ws", "rm", "dev", check=False).returncode != 0
    viewer.send("\x1bd")
    viewer.expect_screen("Read-only workspace")
    assert sessions.sessions() == []
    viewer.send("\x1bst")
    editor.expect(pexpect.EOF)
    viewer.expect_prompt()
    assert "[read]" not in viewer.screen.display[0]
    viewer.sendline("printf 'editor-%s\\n' ok")
    viewer.expect_screen("editor-ok")
    leave(viewer)


def test_named_workspace_preserves_plain_shells_and_returns_without_nesting(sessions):
    c = sessions.spawn(None, initialize=False, cols=110)
    c.expect_prompt()
    c.sendline("export MY_TOKEN=kept; printf 'original-%s\\n' left")
    c.expect_screen("original-left")
    c.send("\x1bd")
    c.expect_screen("1: shell")
    c.sendline("printf 'original-%s\\n' right")
    c.expect_screen("original-right")
    c.sendline("imx ws project")
    c.wait_screen(lambda: "[project]" in c.screen.display[-1])
    c.expect_screen("0: shell ")
    assert "1: shell" not in c.screen.display[0]
    c.send("\x1bsl")
    c.expect_screen("original-right")
    c.expect_screen("original-left")
    c.send("\x1b0")
    c.sendline("printf 'value-%s\\n' \"$MY_TOKEN\"")
    c.expect_screen("value-kept")
    assert "[project]" not in c.screen.display[-1]
    assert sessions.sessions() == []


def test_adding_shared_session_from_picker_does_not_start_extra_shells(sessions):
    c = spawn_workspace(sessions)
    c.expect_prompt()
    c.sendline("imx attach database")
    c.expect_screen("0: database")
    c.sendline("imx ws ops")
    c.wait_screen(lambda: "[ops]" in c.screen.display[-1])
    c.expect_screen("0: shell ")
    c.send("\x1bs\t")
    c.expect_screen("Enter: split right")
    c.send("\r")
    c.expect_screen("1: database")
    active(sessions, 2, online=1, name="ops")
    assert len(sessions.sessions()) == 1
    assert saved(sessions, "ops")["panes"][1]["session_id"] == saved(sessions)["panes"][0]["session_id"]
    c.send("\x1b[")
    c.wait_screen(lambda: "[dev]" in c.screen.display[-1])
    c.expect_screen("0: database")
    assert "[read]" not in c.screen.display[0]
    c.send("\x1bw")
    c.expect_screen("Terminate session database")
    c.send("\r")
    c.expect(pexpect.EOF)
    c = spawn_workspace(sessions, "ops")
    c.expect_screen("Session ended")
    assert sessions.sessions() == []
    c.send("\r")
    c.expect_screen("1: shell ")
    active(sessions, 2, name="ops")
    assert saved(sessions, "ops")["panes"][1]["session_id"] is None
    leave(c)


def test_drag_saves_only_on_release_and_restores_proportions(sessions, mouse_mode):
    c = spawn_workspace(sessions, rows=30, cols=120)
    c.expect_prompt()
    c.send("\x1bd")
    c.expect_screen("1: shell ")
    active(sessions, 2)
    before = saved(sessions)
    c.send("\x1b[<0;60;10M\x1b[<32;78;10M")
    c.wait_screen(lambda: c.screen.display[0][78] == "┌")
    time.sleep(0.1)
    assert saved(sessions) == before
    c.send("\x1b[<0;78;10m")
    sessions.wait(lambda: saved(sessions)["geometry"] != before["geometry"])
    # 右上角拖动到右窗格内部，底部名称不能拦截分屏操作。
    c.send("\x1b[<0;78;1M\x1b[<32;99;14M")
    c.expect_screen("Swap")
    c.send("\x1b[<0;99;14m")
    c.wait_screen(lambda: c.screen.display[0].startswith("┌─ 1: shell "))
    leave(c)
    geometry = saved(sessions)["geometry"]
    c = spawn_workspace(sessions, rows=17, cols=70)
    c.expect_screen("1: shell ")
    c.expect_screen("0: shell ")
    c.setwinsize(30, 120)
    c.wait_screen(lambda: len(c.screen.display[0]) == 120 and c.screen.display[0][78] == "┌")
    assert c.screen.display[0].startswith("┌─ 1: shell ")
    assert c.screen.display[-1].index("[dev]") == 57
    leave(c)
    assert saved(sessions)["geometry"] == geometry


def test_workspace_survives_abrupt_disconnect(sessions):
    c = spawn_workspace(sessions)
    c.expect_prompt()
    attach(c, "shell-1")
    c.send("\x1bd")
    c.expect_screen("1: shell ")
    active(sessions, 2, online=1)
    pids = [s["PID"] for s in sessions.sessions()]
    os.kill(c.pid, signal.SIGKILL)
    c.expect(pexpect.EOF)
    sessions.wait(lambda: all(s["CLIENTS"] == "0" for s in sessions.sessions()))
    restored = spawn_workspace(sessions)
    restored.expect_screen("0: shell-1")
    restored.expect_screen("1: shell ")
    assert pids == [s["PID"] for s in sessions.sessions()]
    leave(restored)


def test_long_name_stays_on_bottom_border_in_narrow_view(sessions):
    c = spawn_workspace(sessions, "x" * 64, rows=6, cols=16)
    c.expect_screen("0: shell ")
    c.wait_screen(lambda: "…" in c.screen.display[-1])
    assert c.screen.display[-1].startswith("└") and c.screen.display[-1].endswith("┘")
    c.setwinsize(24, 100)
    c.wait_screen(lambda: "[" + "x" * 64 + "]" in c.screen.display[-1])
    leave(c)


def test_two_workspaces_share_session_but_keep_independent_sizes(sessions):
    a = spawn_workspace(sessions)
    a.expect_prompt()
    a.sendline("imx attach shared")
    a.expect_screen("0: shared")
    leave(a)
    b = spawn_workspace(sessions, "ops", cols=66)
    b.expect_prompt()
    b.sendline("imx attach shared")
    b.expect_screen("0: shared")
    b.sendline("printf 'size-%s\\n' \"$(stty size)\"")
    b.expect_screen("size-22 64")
    a = spawn_workspace(sessions)
    a.expect_screen("0: shared [read]")
    a.setwinsize(20, 140)
    b.sendline("printf 'again-%s\\n' \"$(stty size)\"")
    b.expect_screen("again-22 64")
    a.send("\x1bw")
    a.expect(pexpect.EOF)
    assert any(s["NAME"] == "shared" and s["CLIENTS"] == "1" for s in sessions.sessions())
    leave(b)


def test_workspace_creation_and_splits_inherit_real_directory(sessions):
    c = spawn_workspace(sessions)
    c.expect_prompt()
    c.sendline("mkdir 'my work' && cd 'my work' && imx ws files")
    c.wait_screen(lambda: "[files]" in c.screen.display[-1])
    c.expect_screen("0: shell ")
    c.send("\x1bd")
    c.expect_screen("1: shell ")
    c.sendline("printf 'dir-%s\\n' \"$PWD\" > cwd")
    marker = sessions.path / "my work/cwd"
    sessions.wait(lambda: marker.exists() and marker.stat().st_size > 0)
    assert marker.read_text().strip() == f"dir-{marker.parent}"
    leave(c)


def test_sixteen_live_sessions_restore_with_stable_numbers_and_layout(sessions):
    c = spawn_workspace(sessions, rows=64, cols=224)
    c.expect_prompt()
    attach(c, "shell-1")
    for depth in range(4):
        for n in range(1 << depth):
            next_pane = (1 << depth) + n
            c.send(f"\x1b{n}\x1b" + ("D" if depth % 2 else "d"))
            c.expect_screen(f"{next_pane}: shell ")
            attach(c, f"shell-{next_pane + 1}", next_pane)
            c.sendline(f"printf '%s\\n' {{1..40}}; printf 'pane-%s-ok\\n' {next_pane}")
            c.expect_screen(f"pane-{next_pane}-ok")
    active(sessions, 16, online=16)
    leave(c)
    original = saved(sessions)
    before = {s["NAME"]: s["PID"] for s in sessions.sessions()}
    assert len(before) == 16
    c = spawn_workspace(sessions, rows=52, cols=190)
    c.wait_screen(lambda: sum(row.count("-ok") for row in c.screen.display) >= 15)
    assert {s["NAME"]: s["PID"] for s in sessions.sessions()} == before
    assert saved(sessions)["geometry"] == original["geometry"]
    leave(c)


def test_slow_restore_does_not_block_other_panes_or_switching(sessions):
    c = spawn_workspace(sessions)
    c.expect_prompt()
    attach(c, "slow")
    c.send("\x1bd")
    c.expect_screen("1: shell ")
    leave(c)
    pid = int(sessions.sessions()[0]["PID"])
    server = psutil.Process(pid).ppid()
    os.kill(server, signal.SIGSTOP)
    try:
        c = spawn_workspace(sessions)
        c.expect_screen("1: shell ", timeout=2)
        c.sendline("printf 'other-%s\\n' ready")
        c.expect_screen("other-ready", timeout=2)
        c.sendline("imx ws fast")
        c.wait_screen(lambda: "[fast]" in c.screen.display[-1], timeout=2)
    finally:
        os.kill(server, signal.SIGCONT)
    c.expect_screen("0: shell ")
    leave(c)


def test_takeover_from_plain_pane_restores_original_shell(sessions):
    editor = spawn_workspace(sessions)
    editor.expect_prompt()
    active(sessions)
    plain = sessions.spawn(None, initialize=False)
    plain.expect_prompt()
    plain.sendline("printf 'plain-%s\\n' ready")
    plain.expect_screen("plain-ready")
    plain.sendline("imx ws takeover dev")
    plain.expect_screen("0: shell ")
    editor.expect(pexpect.EOF)
    plain.sendline("printf 'owner-%s\\n' ok")
    plain.expect_screen("owner-ok")
    plain.sendline("imx ws leave")
    plain.expect_screen("plain-ready")
    assert "[dev]" not in plain.screen.display[-1]
    assert sessions.sessions() == []


def test_viewer_can_reconnect_detached_slot_without_taking_over(sessions):
    editor = spawn_workspace(sessions)
    editor.expect_prompt()
    editor.send("\x1bd")
    editor.expect_screen("1: shell ")
    attach(editor, "shell-2", 1)
    active(sessions, 2, online=1)
    viewer = spawn_workspace(sessions)
    viewer.expect_screen("1: shell-2 [read]")
    viewer.send("\x1b\\")
    viewer.expect_screen("Detached")
    assert "S: select" not in "".join(viewer.screen.display)
    viewer.send("\r")
    viewer.expect_screen("1: shell-2 [read]")
    editor.sendline("printf 'still-%s\\n' writable")
    viewer.expect_screen("still-writable")
    leave(viewer)
    leave(editor)


def saved_pair(sessions):
    pair = spawn_workspace(sessions, "ops")
    pair.expect_prompt()
    attach(pair, "shell-1")
    pair.send("\x1bd")
    pair.expect_screen("1: shell ")
    attach(pair, "shell-2", 1)
    pair.sendline("printf 'original-%s\\n' right")
    pair.expect_screen("original-right")
    leave(pair)
    snapshot = saved(sessions, "ops")
    assert len(snapshot["panes"]) == 2
    return snapshot


@pytest.mark.parametrize("plain", [False, True])
def test_restore_survives_missing_launch_directory(sessions, plain):
    original = saved_pair(sessions)
    project = sessions.path / "project"
    project.mkdir()
    if plain:
        c = sessions.spawn(None, initialize=False, prefix=("env", "-C", str(project)))
    else:
        c = spawn_workspace(sessions, cwd=project)
    c.expect_prompt()
    change = "rmdir project" if plain else "mv project renamed"
    c.sendline(f"export ORIGIN=kept; cd .. && {change} && imx ws ops")
    c.expect_screen("original-right")
    c.expect_screen("0: shell-1")
    c.send("\x1b\\")
    c.expect_screen("Detached")
    c.send("\r")
    c.sendline("printf 'retry-%s\\n' ok")
    c.expect_screen("retry-ok")
    if plain:
        c.sendline("imx ws leave")
        c.expect_screen("0: shell ")
        c.sendline("printf 'plain-%s\\n' \"$ORIGIN\"")
        c.expect_screen("plain-kept")
    else:
        leave(c)
    after = saved(sessions, "ops")
    for key in ("panes", "focus", "geometry"):
        assert after[key] == original[key]


def test_failed_workspace_exec_keeps_layout_and_allows_retry(sessions):
    original = saved_pair(sessions)
    # 临时副本只能影响此界面启动的连接进程，后台和发出命令的 CLI 仍使用原程序。
    binary = sessions.path / "interface"
    shutil.copy2(sessions.binary, binary)
    c = ScreenProcess(str(binary), [], cwd=str(sessions.path), env=sessions.environment,
                      dimensions=(24, 100), encoding="utf-8", timeout=10)
    sessions.clients.append(c)
    c.expect_prompt()
    binary.chmod(0o600)
    c.sendline("imx ws ops")
    c.wait_screen(lambda: sum(line.count("Session unavailable") for line in c.screen.display) == 2)
    c.send("\x1b0")
    sessions.wait(lambda: saved(sessions, "ops")["focus"] == 0)
    for key in ("panes", "geometry"):
        assert saved(sessions, "ops")[key] == original[key]
    binary.chmod(0o700)
    c.send("\r")
    c.sendline("printf 'left-%s\\n' back")
    c.expect_screen("left-back")
    c.send("\x1b1\r")
    c.expect_screen("original-right")
    c.sendline("imx ws leave")
    c.expect_screen("0: shell ")
    assert saved(sessions, "ops")["panes"] == original["panes"]

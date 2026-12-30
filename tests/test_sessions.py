from concurrent.futures import ThreadPoolExecutor
import csv
from datetime import datetime, timedelta, timezone
import io
import json
import os
import shutil
import signal
import socket
import struct
import subprocess
import sys
import termios
import unicodedata

import pexpect
import psutil
import pyte
import pytest

from conftest import BINARY, ROOT, ScreenProcess
from test_prompt import configuration


def test_commands_and_empty_list(sessions):
    for args in [(), ("list",), ("ls",)]:
        assert sessions.run(*args).stdout == "No sessions.\n"
    assert not list(sessions.runtime.glob("*.sock"))
    assert sessions.run("-v").stdout == "imx 0.24.1\n"
    help_text = sessions.run("help").stdout
    for command in ["attach", "read", "list", "cat", "detach", "kill", "update", "uninstall", "-v", "help"]:
        assert command in help_text
    for args in [("attach",), ("cat", "missing"), ("kill", "missing"), ("detach",), ("unknown",), ("attach", "../bad"), ("-v", "extra"), ("update", "extra")]:
        result = sessions.run(*args, check=False)
        assert result.returncode != 0
        assert result.stderr.startswith("imx: ")


def test_attach_directory_environment_and_aliases(sessions):
    sessions.environment["IMX_TEST_VALUE"] = "真实环境变量"
    child = sessions.spawn()
    output = sessions.command(child, "printf '%s|%s|%s\\n' \"$PWD\" \"$IMX_SESSION\" \"$IMX_TEST_VALUE\"")
    assert f"{sessions.path}|dev|真实环境变量" in output
    baseline = sessions.run("list").stdout
    assert sessions.run("ls").stdout == baseline
    assert sessions.run().stdout == baseline
    assert sessions.sessions()[0]["CLIENTS"] == "1"


def test_outer_terminal_lists_sessions_for_explicit_commands_and_redirects(sessions):
    sessions.spawn("dev")
    listing = sessions.run("ls").stdout
    outer = ScreenProcess("/bin/bash", ["--noprofile", "--norc"], env=sessions.environment,
                          cwd=str(sessions.path), dimensions=(24, 180), encoding="utf-8", timeout=10)
    sessions.clients.append(outer)
    outer.delaybeforesend = 0
    outer.expect_prompt()
    outer.sendline("stty -echo; PS1='IMX_PROMPT> '")
    outer.expect_prompt("IMX_PROMPT> ")
    for command in ("imx ls", "imx list", "imx </dev/null"):
        output = sessions.command(outer, f"printf '\\033[2J\\033[H'; {command}")
        header, row = output.splitlines()[:2]
        assert header.split() == ["NAME", "PID", "CLIENTS", "CREATED", "STATUS", "DIRECTORY"]
        assert row.split() == listing.splitlines()[1].split()
    sessions.command(outer, "imx > redirected")
    assert (sessions.path / "redirected").read_text() == listing


@pytest.mark.parametrize("hours", [0, 14, -12])
def test_session_creation_time(sessions, hours):
    sessions.environment["TZ"] = f"UTC{-hours:+d}"
    zone = timezone(timedelta(hours=hours))
    before = datetime.now(zone).replace(microsecond=0)
    child = sessions.spawn()
    after = datetime.now(zone).replace(microsecond=0)
    listing = sessions.run("ls").stdout
    reader = csv.DictReader(io.StringIO(listing), delimiter="\t")
    assert reader.fieldnames == ["NAME", "PID", "CLIENTS", "CREATED", "STATUS", "DIRECTORY"]
    row = next(reader)
    created = row["CREATED"]
    recorded = [datetime.strptime(f"{year} {created}", "%Y %m-%d %H:%M:%S").replace(tzinfo=zone)
                for year in {before.year, after.year}]
    assert any(before <= value <= after for value in recorded)
    assert len(created) == 14
    assert row["NAME"] == "dev" and row["DIRECTORY"] == str(sessions.path)
    assert sessions.run("list").stdout == listing
    assert sessions.run().stdout == listing

    child.send("\x1b\\")
    child.expect(pexpect.EOF)
    sessions.wait(lambda: sessions.sessions()[0]["CLIENTS"] == "0")
    sessions.environment["TZ"] = "UTC0"
    attached = sessions.spawn(initialize=False)
    attached.expect_prompt("IMX_PROMPT> ")
    assert sessions.sessions()[0]["CREATED"] == created
    assert sessions.sessions()[0]["PID"] == row["PID"]


@pytest.mark.parametrize("created_format", [None, "%Y-%m-%d %H:%M:%S", "%Y年%m月%d日"])
def test_terminal_session_list_columns(sessions, created_format):
    if created_format is not None:
        path = configuration(sessions)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(f"[list]\ncreated_format = '{created_format}'\n")
    original = sessions.path
    clients = []
    for name, directory in [("a", "短目录"), ("session-with-a-long-name", "project with a longer directory"), ("combining", "cafe\u0301")]:
        sessions.path = original / directory
        sessions.path.mkdir()
        clients.append(sessions.spawn(name=name, cols=240))
    sessions.path = original
    rows = sessions.sessions()
    headings = ["NAME", "PID", "CLIENTS", "CREATED", "STATUS", "DIRECTORY"]
    baseline = None
    for invocation in ("imx", "imx ls", "imx list"):
        output = sessions.command(clients[0], invocation)
        assert "\t" not in output
        screen = clients[0].screen
        header_line = max(index for index, line in enumerate(screen.display) if all(heading in line for heading in headings))
        output = screen.display[header_line:header_line + len(rows) + 1]
        if baseline is None:
            baseline = output
        else:
            assert output == baseline
        positions = [screen.display[header_line].index(heading) for heading in headings] + [239]
        for line, row in enumerate(rows, start=header_line + 1):
            for index, heading in enumerate(headings):
                text = "".join(screen.buffer[line][column].data
                               for column in range(positions[index], positions[index + 1])).rstrip()
                assert text == unicodedata.normalize("NFC", row[heading])
    assert sessions.run("ls").stdout.count("\t") == 5 * (len(rows) + 1)


def test_session_list_after_executable_replacement(sessions):
    installed = sessions.path / "bin/imx"
    installed.parent.mkdir()
    shutil.copy2(BINARY, installed)
    sessions.binary = installed
    sessions.environment["PATH"] = f"{installed.parent}:{sessions.environment['PATH']}"
    child = sessions.spawn(cols=240)
    original_pid = sessions.sessions()[0]["PID"]
    replacement = installed.parent / "replacement"
    shutil.copy2(BINARY, replacement)
    replacement.replace(installed)
    for invocation in ("imx", "imx ls", "imx list"):
        output = sessions.command(child, invocation)
        assert "\t" not in output
        assert all(heading in output for heading in ["NAME", "PID", "CLIENTS", "CREATED", "STATUS", "DIRECTORY"])
        assert original_pid in output
        assert "imx: " not in output
    assert sessions.sessions()[0]["PID"] == original_pid
    path = configuration(sessions)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("[list]\ncreated_format = '%Y-%m-%d %H:%M:%S'\n")
    created = sessions.sessions()[0]["CREATED"]
    assert len(created) == 19
    for invocation in ("imx", "imx ls", "imx list"):
        output = sessions.command(child, invocation)
        assert "\t" not in output
        assert created in output
        assert original_pid in output


def test_detach_and_reattach_preserves_shell_and_history(sessions):
    child = sessions.spawn()
    sessions.command(child, "export IMX_VALUE=retained; printf '历史输出\\n'")
    original_pid = sessions.sessions()[0]["PID"]
    child.send("\x1b\\")
    child.expect(pexpect.EOF)
    sessions.wait(lambda: sessions.sessions()[0]["CLIENTS"] == "0")
    assert "历史输出" in sessions.run("cat", "dev").stdout
    other = sessions.spawn(initialize=False)
    other.expect_prompt("IMX_PROMPT> ")
    assert "retained" in sessions.command(other, "printf '%s\\n' \"$IMX_VALUE\"")
    assert sessions.sessions()[0]["PID"] == original_pid


def test_detach_command_from_inside_session(sessions):
    child = sessions.spawn()
    child.sendline("imx detach")
    child.expect(pexpect.EOF)
    sessions.wait(lambda: sessions.sessions()[0]["CLIENTS"] == "0")
    assert sessions.run("cat", "dev").returncode == 0


def test_closed_terminal_preserves_session(sessions):
    child = sessions.spawn()
    original_pid = sessions.sessions()[0]["PID"]
    child.close(force=True)
    sessions.wait(lambda: sessions.sessions()[0]["CLIENTS"] == "0")
    assert sessions.sessions()[0]["PID"] == original_pid


def test_history_overwrites_color_and_unicode(sessions):
    child = sessions.spawn()
    sessions.command(child, "printf '\\033[2J\\033[H旧内容\\r\\033[2K\\033[32m新内容\\033[0m\\n'")
    history = sessions.run("cat", "dev").stdout
    assert "新内容" in history
    assert "旧内容" not in history
    assert "\x1b" not in history


def test_terminal_resize_and_multiple_clients(sessions):
    first = sessions.spawn()
    second = sessions.spawn(initialize=False, rows=30, cols=100)
    second.expect_prompt("IMX_PROMPT> ")
    assert "28 98" in sessions.command(second, "stty size")
    second.setwinsize(40, 120)
    assert "38 118" in sessions.command(second, "stty size")
    assert sessions.sessions()[0]["CLIENTS"] == "2"
    second.send("\x1b\\")
    second.expect(pexpect.EOF)
    sessions.wait(lambda: sessions.sessions()[0]["CLIENTS"] == "1")
    first.expect_prompt("IMX_PROMPT> ")
    assert "22 78" in sessions.command(first, "stty size")


def test_kill_terminates_shell_and_background_jobs(sessions):
    child = sessions.spawn()
    output = sessions.command(child, "sleep 600 & printf '\\nCHILD_PID=%s\\n' \"$!\"")
    lines = output.splitlines()
    job_pid = int(next(line.split("=", 1)[1] for line in lines if line.startswith("CHILD_PID=")))
    shell_pid = int(sessions.sessions()[0]["PID"])
    assert psutil.pid_exists(job_pid)
    sessions.run("kill", "dev")
    child.expect(pexpect.EOF)
    assert not psutil.pid_exists(shell_pid)
    assert not psutil.pid_exists(job_pid)
    assert sessions.sessions() == []


def test_shell_exit_flushes_last_output(sessions):
    child = sessions.spawn()
    child.sendline("printf 'FINAL_OUTPUT\\n'; exit")
    child.expect_exact("FINAL_OUTPUT")
    child.expect(pexpect.EOF)
    sessions.wait(lambda: sessions.sessions() == [])


def test_scrollback_is_bounded(sessions):
    child = sessions.spawn()
    sessions.command(child, "seq 1 30000")
    history = sessions.run("cat", "dev").stdout
    assert "30000\n" in history
    assert len(history.splitlines()) <= 10024
    assert not history.startswith("1\n")


def test_snapshot_restores_active_screen(sessions):
    child = sessions.spawn()
    sessions.command(child, "printf '\\033[2J\\033[H\\033[31mSCREEN_MARKER\\033[0m\\033[5;8H定位内容'")
    before = sessions.run("cat", "dev").stdout
    child.send("\x1b\\")
    child.expect(pexpect.EOF)
    attached = sessions.spawn(initialize=False)
    restored = sessions.command(attached, "printf 'VIEW_CONNECTED\\n'")
    screen = pyte.Screen(80, 24)
    pyte.Stream(screen).feed(restored)
    assert any("SCREEN_MARKER" in line for line in screen.display)
    assert any("定位内容" in line for line in screen.display)
    assert "SCREEN_MARKER" in before
    assert "定位内容" in sessions.run("cat", "dev").stdout


@pytest.mark.parametrize("alternate", [False, True])
def test_attach_and_detach_preserve_terminal_colors(sessions, alternate):
    initial = io.StringIO()
    child = sessions.spawn(initialize=False)
    child.logfile_read = initial
    child.expect_prompt()
    child.sendline("stty -echo; PS1='IMX_PROMPT> '; PROMPT_COMMAND=; printf '\\nINITIAL%s\\n' IZED")
    child.expect_screen("INITIALIZED")
    child.expect_prompt("IMX_PROMPT> ")
    if alternate:
        sessions.command(child, "printf '\\033[?1049h'")
    sessions.command(child, "printf '\\033[2J\\033[H\\033[1;31mINDEXED\\033[0m\\n\\033[38;2;18;52;86mRGB\\033[0m\\n'")
    child.send("\x1b\\")
    child.expect(pexpect.EOF)
    sessions.wait(lambda: sessions.sessions()[0]["CLIENTS"] == "0")

    replay = io.StringIO()
    attached = sessions.spawn(initialize=False)
    attached.logfile_read = replay
    attached.expect_prompt("IMX_PROMPT> ")
    screen = pyte.Screen(80, 24)
    pyte.Stream(screen).feed(replay.getvalue())
    assert screen.buffer[1][1].bold
    assert screen.buffer[1][1].fg != "default"
    assert screen.buffer[2][1].fg == "123456"
    attached.sendline("imx detach")
    attached.expect(pexpect.EOF)
    restored = replay.getvalue()
    assert "INDEXED" in restored and "RGB" in restored
    for text in (initial.getvalue(), restored):
        for sequence in ("\x1b]4;", "\x1b]10;", "\x1b]11;", "\x1b]12;", "\x1b]104", "\x1b]110", "\x1b]111", "\x1b]112"):
            assert sequence not in text


def test_creation_race_uses_single_daemon_and_session(sessions):
    def launch(_):
        master, slave = os.openpty()
        termios.tcsetwinsize(slave, (24, 80))
        process = subprocess.Popen(
            [str(BINARY), "attach", "dev"], stdin=slave, stdout=slave, stderr=slave,
            env=sessions.environment, cwd=sessions.path, start_new_session=True,
        )
        os.close(slave)
        return process, master

    with ThreadPoolExecutor(max_workers=8) as pool:
        clients = list(pool.map(launch, range(8)))
    sessions.wait(lambda: len(sessions.sessions()) == 1 and sessions.sessions()[0]["CLIENTS"] == "8")
    sessions.run("kill", "dev")
    for process, master in clients:
        assert process.wait(timeout=10) == 0
        os.close(master)


def test_bad_protocol_does_not_terminate_sessions(sessions):
    child = sessions.spawn()
    for length, tag, version in [(131073, 2, 1), (0, 999, 1), (0, 2, 2)]:
        with socket.socket(socket.AF_UNIX) as connection:
            connection.connect(str(sessions.runtime / "session-dev.sock"))
            connection.sendall(struct.pack("<IHH", length, tag, version))
            connection.settimeout(3)
            assert connection.recv(4096)
    assert "ALIVE" in sessions.command(child, "printf 'ALIVE\\n'")


def test_detached_terminal_answers_queries(sessions):
    child = sessions.spawn()
    result_path = sessions.path / "query.json"
    command = f"{sys.executable} {ROOT / 'tests/terminal_query.py'} {result_path}"
    child.sendline(command)
    child.send("\x1b\\")
    child.expect(pexpect.EOF)
    sessions.wait(result_path.exists)
    result = json.loads(result_path.read_text())
    assert result["response"] == "1b5b313b3152"


@pytest.mark.parametrize("shell, error", [
    ("/missing/bash", "ShellExecFailed"),
    ("/missing/imx-shell", "UnsupportedPromptShell"),
])
def test_invalid_shell_fails_without_creating_session(sessions, shell, error):
    sessions.environment["SHELL"] = shell
    child = sessions.spawn(initialize=False)
    child.expect_exact(error)
    child.expect(pexpect.EOF)
    assert sessions.sessions() == []


def test_runtime_directory_permissions(sessions):
    sessions.runtime.mkdir()
    sessions.runtime.chmod(0o755)
    result = sessions.run("list", check=False)
    assert result.returncode != 0
    assert "UnsafeRuntimeDirectory" in result.stderr
    sessions.runtime.chmod(0o700)


def test_frontend_restores_terminal_attributes(sessions):
    child = ScreenProcess(
        "/bin/bash", ["--noprofile", "--norc"], env=sessions.environment,
        cwd=str(sessions.path), dimensions=(24, 80), encoding="utf-8", timeout=10,
    )
    sessions.clients.append(child)
    child.sendline("stty -g > before; imx attach attributes")
    child.expect_screen("0: attributes")
    child.expect_prompt()
    child.send("\x1b\\")
    child.expect_prompt()
    child.sendline("stty -g > after; printf '\\nATTRIBUTES_SAVED\\n'")
    child.expect_exact("\r\nATTRIBUTES_SAVED\r\n")
    assert (sessions.path / "before").read_text() == (sessions.path / "after").read_text()


def test_vim_survives_detach_and_restores_document(sessions):
    document = sessions.path / "document.txt"
    document.write_text("VIM_DOCUMENT_MARKER\n真实文档内容\n")
    child = sessions.spawn()
    sessions.command(child, "printf 'BEFORE_VIM\\n'")
    child.sendline("vim -u NONE -i NONE -n document.txt")
    child.expect_screen("VIM_DOCUMENT_MARKER")
    child.send("\x1b\\")
    child.expect(pexpect.EOF)
    assert "VIM_DOCUMENT_MARKER" in sessions.run("cat", "dev").stdout
    attached = sessions.spawn(initialize=False)
    attached.expect_screen("VIM_DOCUMENT_MARKER")
    attached.send(":q!\r")
    attached.expect_prompt("IMX_PROMPT> ")
    assert "BEFORE_VIM" in sessions.run("cat", "dev").stdout


@pytest.mark.parametrize("size", [(24, 80), (160, 320)])
def test_slow_terminal_detaches_without_stopping_output(sessions, size):
    child = sessions.spawn(rows=size[0], cols=size[1])
    done = sessions.path / "slow-output.done"
    ready = sessions.path / "slow-output.ready"
    gate = sessions.path / "slow-output.gate"
    os.mkfifo(gate)
    child.sendline(f"printf READY > '{ready}'; read -r start < '{gate}'; seq 1 1000000; printf DONE > '{done}'")
    sessions.wait(ready.exists)
    os.kill(child.pid, signal.SIGSTOP)
    try:
        with gate.open("w") as stream:
            stream.write("start\n")
        sessions.wait(done.exists, timeout=30)
        sessions.wait(lambda: sessions.sessions()[0]["CLIENTS"] == "0")
        assert "1000000\n" in sessions.run("cat", "dev").stdout
    finally:
        os.kill(child.pid, signal.SIGCONT)
    child.expect(pexpect.EOF)
    child.close()
    restored = sessions.spawn(initialize=False, rows=size[0], cols=size[1])
    restored.expect_prompt("IMX_PROMPT> ")
    assert "AFTER_OUTPUT" in sessions.command(restored, "printf 'AFTER_OUTPUT\\n'")

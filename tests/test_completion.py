import fcntl
import re

import pexpect
import pytest

from completion_shell import COMPLETION_FILES, CompletionShell
from conftest import ScreenProcess
from test_install import downloaded, native_package
from test_prompt import configuration
from test_uninstall import installation


def test_completion_queries_leave_unused_runtime_untouched(sessions):
    sessions.environment.pop("XDG_STATE_HOME", None)
    assert sessions.run("__complete", "commands", "a").stdout == "attach\n"
    assert sessions.run("__complete", "commands", "l").stdout == "list\nls\n"
    assert sessions.run("__complete", "commands", "s").stdout == "select\n"
    assert sessions.run("__complete", "commands", "-").stdout.splitlines() == ["-h", "--help", "-v", "--version"]
    assert sessions.run("__complete", "commands", "missing").stdout == ""
    assert sessions.run("__complete", "sessions", "").stdout == ""
    assert sessions.run("__complete", "commands", "w").stdout == "ws\n"
    assert sessions.run("__complete", "ws", "r").stdout == "rename\nrm\n"
    assert sessions.run("__complete", "workspaces", "").stdout == ""
    assert not sessions.runtime.exists()
    assert not (sessions.home / ".local/state/imx").exists()
    assert not configuration(sessions).parent.exists()
    sessions.runtime.mkdir(mode=0o700)
    assert sessions.run("__complete", "sessions", "").stdout == ""
    assert not list(sessions.runtime.iterdir())


@pytest.mark.parametrize("arguments", [[], ["commands"], ["unknown", ""], ["sessions", "", "extra"]])
def test_completion_rejects_invalid_arguments(sessions, arguments):
    result = sessions.run("__complete", *arguments, check=False)
    assert result.returncode == 1
    assert result.stdout == ""
    assert "InvalidArguments" in result.stderr
    assert not sessions.runtime.exists()


def test_completion_queries_return_current_filtered_names(sessions):
    names = ["zulu", "alpha-test", "alpha-dev", "-dash", ".hidden", "0-start", "upper_X"]
    for name in names:
        sessions.spawn(name)
    assert sessions.run("__complete", "sessions", "").stdout.splitlines() == sorted(names)
    assert sessions.run("__complete", "sessions", "alpha-").stdout == "alpha-dev\nalpha-test\n"
    assert sessions.run("__complete", "sessions", "missing").stdout == ""
    assert sessions.run("__complete", "sessions", "a" * 65).stdout == ""
    path = configuration(sessions)
    path.write_text("[list]\ncreated_format = '%Y年%m月%d日'\n")
    assert sessions.run("__complete", "sessions", "").stdout.splitlines() == sorted(names)
    sessions.spawn("new-live")
    assert sessions.run("__complete", "sessions", "new").stdout == "new-live\n"
    sessions.run("kill", "new-live")
    assert sessions.run("__complete", "sessions", "new").stdout == ""
    path.write_text("[completion]\nenabled = false\n")
    assert sessions.run("__complete", "commands", "").stdout == ""
    assert sessions.run("__complete", "sessions", "").stdout == ""


def test_live_session_leaves_startup_file_available_for_record_locking(sessions):
    sessions.spawn("dev")
    with (sessions.runtime / "session-dev.lock").open("r+") as startup:
        fcntl.lockf(startup, fcntl.LOCK_EX | fcntl.LOCK_NB)
        assert sessions.run("__complete", "sessions", "").stdout == "dev\n"


@pytest.mark.parametrize("shell", ["bash", "zsh", "fish"])
def test_native_tab_completes_workspaces_independently_of_sessions(installation, shell):
    installation.environment["XDG_STATE_HOME"] = str(installation.path / "workspace state")
    child = ScreenProcess(str(installation.binary), ["ws", "project"], cwd=str(installation.path),
                          env=installation.environment, encoding="utf-8", timeout=10)
    installation.clients.append(child)
    child.expect_prompt()
    child.send("\x1b\\")
    child.expect(pexpect.EOF)
    with CompletionShell(installation.environment, shell, installation.binary.parent.parent) as terminal:
        assert terminal.complete("imx w\t") == "imx ws "
        assert terminal.complete("imx ws --he\t") == "imx ws --help "
        assert terminal.complete("imx ws tak\t") == "imx ws takeover "
        for command in ["ws", "ws rm", "ws takeover", "ws rename"]:
            assert terminal.complete(f"imx {command} proj\t") == f"imx {command} project "
        assert terminal.complete("imx ws sh\t") == "imx ws sh"
        assert terminal.complete("imx attach proj\t") == "imx attach proj"
        installation.run("ws", "rename", "--", "project", "-dash")
        assert terminal.complete("imx ws -- -d\t") == "imx ws -- -dash "
        assert terminal.complete("imx ws rm -- -d\t") == "imx ws rm -- -dash "
        configuration(installation).write_text("[completion]\nenabled = false\n")
        assert terminal.complete("imx ws -- -d\t") == "imx ws -- -d"


@pytest.mark.parametrize("shell", ["bash", "zsh", "fish"])
def test_native_tab_completes_commands_and_live_sessions(installation, shell):
    names = ["alpha-dev", "alpha-test", "beta", "docs.v1", "-dash", ".hidden", "0-start", "upper_X"]
    for name in names:
        installation.spawn(name)
    (installation.home / "alpha-file").write_text("用户文件")
    prefix = installation.binary.parent.parent
    with CompletionShell(installation.environment, shell, prefix) as terminal:
        assert terminal.complete("imx a\t") == "imx attach "
        assert terminal.complete("imx rea\t") == "imx read "
        assert terminal.complete("imx sel\t") == "imx select "
        assert terminal.complete("imx rel\t") == "imx reload "
        assert terminal.complete("imx reload --he\t") == "imx reload --help "
        assert terminal.complete("imx help rel\t") == "imx help reload "
        assert terminal.complete("imx select --he\t") == "imx select --help "
        assert terminal.complete("imx attach \t") == "imx attach "
        display = terminal.display()
        for name in [value for value in names if not value.startswith("-")]:
            assert name in display
        terminal.child.send("b\t")
        assert terminal.buffer() == "imx attach beta "
        for command in ["attach", "read", "cat", "kill"]:
            assert terminal.complete(f"imx {command} d\t") == f"imx {command} docs.v1 "
            assert terminal.complete(f"imx {command} alpha-\t") == f"imx {command} alpha-"
            assert terminal.complete(f"imx {command} missing\t") == f"imx {command} missing"
        for prefix_text, name in [(".h", ".hidden"), ("0", "0-start"), ("u", "upper_X")]:
            assert terminal.complete(f"imx attach {prefix_text}\t") == f"imx attach {name} "
        assert terminal.complete("imx attach -d\t") == "imx attach -d"
        assert terminal.complete("imx --ver\t") == "imx --version "
        assert terminal.complete("imx --he\t") == "imx --help "
        assert terminal.complete("imx attach --he\t") == "imx attach --help "
        assert terminal.complete("imx read --he\t") == "imx read --help "
        assert terminal.complete("imx read b\t") == "imx read beta "
        assert terminal.complete("imx read -- -d\t") == "imx read -- -dash "
        assert terminal.complete("imx read beta a\t") == "imx read beta a"
        assert terminal.complete("imx help rea\t") == "imx help read "
        assert terminal.complete("imx update --ch\t") == "imx update --check "
        assert terminal.complete("imx update --fo\t") == "imx update --force "
        assert terminal.complete("imx help at\t") == "imx help attach "
        assert terminal.complete("imx attach -- -d\t") == "imx attach -- -dash "
        assert terminal.complete("imx attach beta a\t") == "imx attach beta a"
        assert terminal.complete("imx list a\t") == "imx list a"
        installation.spawn("gamma-live")
        assert terminal.complete("imx cat g\t") == "imx cat gamma-live "
        installation.run("kill", "gamma-live")
        assert terminal.complete("imx cat g\t") == "imx cat g"
        path = configuration(installation)
        path.write_text("[completion]\nenabled = false\n")
        assert terminal.complete("imx a\t") == "imx a"
        assert terminal.complete("imx attach b\t") == "imx attach b"
        path.write_text("[completion]\nenabled = true\n[list]\ncreated_format = '%Y'\n")
        assert terminal.complete("imx a\t") == "imx attach "
        assert terminal.complete("imx cat b\t") == "imx cat beta "


@pytest.mark.parametrize("shell", ["bash", "zsh", "fish"])
def test_curl_install_update_and_uninstall_completion(downloaded, shell):
    prefix = downloaded.path / "completion install"
    downloaded.binary = prefix / "bin/imx"
    downloaded.environment["IMX_PREFIX"] = str(prefix)
    assert downloaded.install().returncode == 0
    for name in COMPLETION_FILES:
        file = prefix / name
        assert file.is_file()
        assert file.stat().st_mode & 0o777 == 0o644
    downloaded.environment["PATH"] = f"{prefix}/bin:{downloaded.environment['PATH']}"
    session = downloaded.spawn("download-live")
    with CompletionShell(downloaded.environment, shell, prefix) as terminal:
        assert terminal.complete("imx a\t") == "imx attach "
        assert terminal.complete("imx attach d\t") == "imx attach download-live "
        downloaded.run("update", "--force")
        assert terminal.complete("imx cat d\t") == "imx cat download-live "
    downloaded.run("uninstall")
    session.expect(pexpect.EOF)
    assert all(not (prefix / name).exists() for name in COMPLETION_FILES)
    assert not prefix.exists()


@pytest.mark.parametrize("shell", ["bash", "zsh", "fish"])
@pytest.mark.parametrize("command", ["attach", "read", "cat", "kill"])
def test_session_candidates_display_without_empty_rows(installation, shell, command):
    names = ["dev", "test", "worker"]
    for name in names:
        installation.spawn(name)
    with CompletionShell(installation.environment, shell, installation.binary.parent.parent) as terminal:
        assert terminal.complete(f"imx {command} \t") == f"imx {command} "
        lines = terminal.display().splitlines()
        candidate_rows = [
            index for index, line in enumerate(lines)
            if any(re.search(rf"\b{re.escape(name)}\b", line) for name in names)
        ]
        assert candidate_rows
        for name in names:
            assert any(re.search(rf"\b{re.escape(name)}\b", lines[index]) for index in candidate_rows)
        assert all(line.strip() for line in lines[candidate_rows[0]:candidate_rows[-1] + 1])
        terminal.child.send("t\t")
        assert terminal.buffer() == f"imx {command} test "


@pytest.mark.parametrize("columns", [32, 100])
@pytest.mark.parametrize("long_names", [False, True])
def test_bash_session_candidates_preserve_prompt_and_display(installation, columns, long_names):
    alpha = "alpha-" + "a" * 58 if long_names else "alpha"
    beta = "beta-" + "b" * 59 if long_names else "beta"
    installation.spawn(alpha)
    installation.spawn(beta)
    with CompletionShell(installation.environment, "bash", installation.binary.parent.parent, columns=columns) as terminal:
        terminal.child.sendline("PS1='\\[\\e[32m\\]目录提示:\\w\\[\\e[0m\\]\\n会话> '")
        terminal.read()
        terminal.child.send("imx attach \t")
        display = terminal.display()
        assert "alpha" in display and "beta" in display
        assert "会话> imx attach" in display
        terminal.child.send("\t")
        terminal.read()
        terminal.child.send("b\t")
        lines = terminal.display().splitlines()
        active = max(index for index, line in enumerate(lines) if "会话> imx attach" in line)
        assert "".join(lines[active:]).rstrip() == f"会话> imx attach {beta}"
        assert terminal.buffer() == f"imx attach {beta} "
        terminal.child.sendcontrol("h")
        terminal.child.sendcontrol("h")
        terminal.child.send("z")
        assert terminal.buffer() == f"imx attach {beta[:-1]}z"
        lines = terminal.display().splitlines()
        active = max(index for index, line in enumerate(lines) if "会话> imx attach" in line)
        assert "".join(lines[active:]).rstrip() == f"会话> imx attach {beta[:-1]}z"

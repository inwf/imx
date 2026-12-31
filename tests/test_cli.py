import pytest

from test_prompt import configuration


@pytest.mark.parametrize("arguments", [("help",), ("-h",), ("--help",), ("-v",), ("--version",)])
def test_information_flags_leave_runtime_and_configuration_untouched(sessions, arguments):
    result = sessions.run(*arguments)
    assert result.stderr == ""
    assert result.stdout
    assert not configuration(sessions).exists()
    assert not sessions.runtime.exists()
    assert not (sessions.home / ".local/state/imx").exists()


@pytest.mark.parametrize("command", ["attach", "read", "list", "ls", "ws", "select", "cat", "detach", "kill", "rename", "reload", "update", "uninstall", "help"])
def test_command_help_precedes_configuration_and_execution(sessions, command):
    path = configuration(sessions)
    path.parent.mkdir(parents=True)
    path.write_text("[invalid configuration\n")
    try:
        results = [sessions.run(*arguments) for arguments in [
            (command, "--help"), (command, "-h"), ("help", command),
        ]]
        assert all(result.stderr == "" for result in results)
        assert len({result.stdout for result in results}) == 1
        assert f"Usage: imx {command}" in results[0].stdout
        assert path.read_text() == "[invalid configuration\n"
        assert not sessions.runtime.exists()
        assert not (sessions.home / ".local/state/imx").exists()
    finally:
        path.unlink()


@pytest.mark.parametrize("arguments, message", [
    (("attach",), "Missing session name"),
    (("attach", "dev", "extra"), "extra"),
    (("attach", "--unknown"), "--unknown"),
    (("attach", "--help=true"), "does not take a value"),
    (("attach", "../bad"), "Invalid session name '../bad'"),
    (("read",), "Missing session name"),
    (("read", "dev", "extra"), "extra"),
    (("read", "--unknown"), "--unknown"),
    (("read", "../bad"), "Invalid session name '../bad'"),
    (("unknown",), "Unknown command 'unknown'"),
    (("help", "unknown"), "Unknown command 'unknown'"),
    (("--version", "extra"), "without other arguments"),
    (("update", "extra"), "extra"),
    (("rename",), "Missing new session name"),
    (("rename", "old", "new", "extra"), "extra"),
    (("rename", "old", "../bad"), "Invalid session name '../bad'"),
    (("rename", "new"), "NotInsideSession"),
    (("reload", "extra"), "extra"),
    (("reload", "--unknown"), "--unknown"),
    (("reload",), "ReloadOutsideWorkspace"),
    (("ws", "dev", "extra"), "extra"),
    (("ws", "rename", "dev"), "Missing workspace name"),
    (("ws", "rename", "dev", "leave"), "Invalid workspace name 'leave'"),
    (("ws", "rm"), "Missing workspace name"),
    (("ws", "rm", "../bad"), "Invalid workspace name '../bad'"),
    (("ws", "leave", "extra"), "extra"),
    (("ws", "takeover", "dev", "extra"), "extra"),
    (("ws", "dev"), "TerminalRequired"),
    (("ws", "takeover", "dev"), "TerminalRequired"),
    (("ws", "--", "-dash"), "TerminalRequired"),
    (("ws", "--", "rm", "dev"), "Unexpected argument"),
    (("ws", "--", "leave"), "Invalid workspace name 'leave'"),
    (("ws", "--unknown"), "--unknown"),
    (("ws", ".."), "Invalid workspace name '..'"),
])
def test_argument_errors_are_specific_and_leave_runtime_untouched(sessions, arguments, message):
    result = sessions.run(*arguments, check=False)
    assert result.returncode == 1
    assert result.stdout == ""
    assert message in result.stderr
    assert not configuration(sessions).exists()
    assert not sessions.runtime.exists()


def test_read_requires_an_interactive_terminal(sessions):
    result = sessions.run("read", "dev", check=False)
    assert result.returncode == 1
    assert "TerminalRequired" in result.stderr
    assert not configuration(sessions).exists()
    assert not sessions.runtime.exists()


@pytest.mark.parametrize("name", ["--help", "-h", "-dash"])
def test_separator_allows_session_names_that_look_like_options(sessions, name):
    session = sessions.spawn(name)
    assert "SESSION_ALIVE" in sessions.command(session, "printf 'SESSION_ALIVE\\n'")
    assert "SESSION_ALIVE" in sessions.run("cat", "--", name).stdout
    sessions.run("kill", "--", name)
    sessions.wait(lambda: not sessions.sessions())


@pytest.mark.parametrize("contents, key, message", [
    ("[unknown]\nvalue = 1\n", "unknown", "unknown configuration option"),
    ("prompt = false\n", "prompt", "expected a table"),
    ("[prompt]\nshow_session = 'true'\n", "prompt.show_session", "expected a boolean"),
    ("[list]\ncreated_format = 12\n", "list.created_format", "expected a string"),
    ("[keybindings]\ndetach = { key = 'x', ctrl = 'true' }\n", "keybindings.detach.ctrl", "expected a boolean"),
    ("[keybindings]\ndetach = { key = 'x', control = true }\n", "keybindings.detach.control", "unknown configuration option"),
    ("[keybindings]\ndetach = {}\n", "keybindings.detach.key", "required key is missing"),
    ("[panes]\nfocused_border_color = 12\n", "panes.focused_border_color", "expected a string in #RRGGBB format"),
    ("[panes]\nfocused_border_color = '#abc'\n", "panes.focused_border_color", "expected # followed by six hexadecimal digits (#RRGGBB)"),
    ("[panes]\nmove_source_color = true\n", "panes.move_source_color", "expected a string in #RRGGBB format"),
    ("[panes]\nmove_target_color = 'gold'\n", "panes.move_target_color", "expected # followed by six hexadecimal digits (#RRGGBB)"),
    ("[panes]\nmove_blocked_color = '#abc'\n", "panes.move_blocked_color", "expected # followed by six hexadecimal digits (#RRGGBB)"),
    ("[panes]\nmove_preview_opacity = 101\n", "panes.move_preview_opacity", "expected an integer from 0 to 100"),
    ("workspace = false\n", "workspace", "expected a table"),
    ("[workspace]\nshow_name = 0\n", "workspace.show_name", "expected a boolean"),
    ("[workspace]\nname_color = true\n", "workspace.name_color", "expected a string in #RRGGBB format"),
    ("[workspace]\nname_color = 'gold'\n", "workspace.name_color", "expected # followed by six hexadecimal digits"),
    ("[workspace]\nunknown = true\n", "workspace.unknown", "unknown configuration option"),
    ("[keybindings]\nworkspace_previous = { key = ']', alt = true }\n", "keybindings.workspace_next", "shortcut conflicts with keybindings.workspace_previous"),
])
def test_configuration_errors_identify_file_option_and_requirement(sessions, contents, key, message):
    path = configuration(sessions)
    path.parent.mkdir(parents=True)
    path.write_text(contents)
    try:
        result = sessions.run("list", check=False)
        assert result.returncode == 1
        assert result.stdout == ""
        assert f"{path}: {key}: {message}" in result.stderr
        assert len(result.stderr.splitlines()) == 1
        assert not sessions.runtime.exists()
    finally:
        path.unlink()


def test_toml_syntax_errors_include_the_configuration_path(sessions):
    path = configuration(sessions)
    path.parent.mkdir(parents=True)
    path.write_text("[prompt\n")
    try:
        result = sessions.run("list", check=False)
        assert result.returncode == 1
        assert str(path) in result.stderr
        assert "InvalidConfiguration" in result.stderr
        assert not sessions.runtime.exists()
    finally:
        path.unlink()

<div align="center">
  <img src="docs/assets/logo.svg" alt="imx logo" width="80" height="80" />
  <h1>imx</h1>
  <p><strong>Keep your terminal sessions running.</strong></p>
  <p>A lightweight terminal session manager for Linux.<br />Disconnect while programs keep running. Reattach to restore your screen and retained history.</p>
  <p>
    <a href="#quick-start"><strong>Quick start</strong></a> ·
    <a href="#how-it-works">How it works</a> ·
    <a href="#resource-usage">Resource usage</a> ·
    <a href="#documentation">Documentation</a> ·
    <a href="README.zh-CN.md">简体中文</a>
  </p>
  <p>
    <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-3b7c57?style=flat-square" alt="MIT License" /></a>
    <a href="install.sh"><img src="https://img.shields.io/badge/Linux-x86__64%20%7C%20ARM64-FCC624?style=flat-square&logo=linux&logoColor=black" alt="Linux, x86_64 and ARM64" /></a>
    <a href=".zig-version"><img src="https://img.shields.io/badge/Zig-0.17.0-F7A41D?style=flat-square&logo=zig&logoColor=white" alt="Zig 0.17.0" /></a>
    <a href="https://github.com/inwf/imx/releases"><img src="https://img.shields.io/github/v/release/inwf/imx?style=flat-square" alt="Latest release" /></a>
  </p>
</div>


## Built for sessions that outlast the connection

Close a terminal window or disconnect SSH while your session's shell and programs keep running on the host. imx restores the screen and retained history when you return.

Each session has an independent backend process with one event loop thread. The backend starts when its session is created and exits once that session and its connections end. While idle it waits on `epoll` for kernel events. Other sessions remain available when one backend is paused or crashes.

<table>
  <tr>
    <td width="33%" valign="top">
      <h3>Persistent sessions</h3>
      Close the terminal or lose the SSH connection. The shell and its programs keep running while you are away.
    </td>
    <td width="33%" valign="top">
      <h3>Screen restoration</h3>
      Reattach to restore the screen, colors, and retained history. Full-screen programs such as Vim come back as you left them.
    </td>
    <td width="33%" valign="top">
      <h3>Readable output</h3>
      Read a session's retained history and active screen as plain text from any terminal with <code>imx cat</code>.
    </td>
  </tr>
  <tr>
    <td valign="top">
      <h3>Shared connections</h3>
      Several terminals can attach to one session at once. Use <code>imx read</code> to observe its output and history while preserving program input and terminal size.
    </td>
    <td valign="top">
      <h3>Session prompt</h3>
      Turn on one option and new Bash, Zsh, and Fish shells show <code>[dev]</code> before your existing prompt, keeping its path, colors, and theme.
    </td>
    <td valign="top">
      <h3>Tab completion</h3>
      Complete commands and the names of current sessions in Bash, Zsh, and Fish. The installer puts the completion files in place.
    </td>
  </tr>
  <tr>
    <td valign="top">
      <h3>One configuration file</h3>
      First use creates a TOML file for the session prompt, completion, and the <code>CREATED</code> time format. The <a href="config.example.toml">full configuration template</a> also documents custom keybindings, with English and Chinese comments. Syntax, option names, and value types are checked.
    </td>
    <td valign="top">
      <h3>Session isolation</h3>
      Each session runs in its own backend with one event loop thread. A paused or crashed backend leaves other sessions available.
    </td>
    <td valign="top">
      <h3>Direct installation</h3>
      Releases ship static musl executables for x86_64 and ARM64 together with completion files. The installer selects the architecture, checks SHA256, and <code>imx update</code> upgrades in place.
    </td>
  </tr>
</table>


## Quick start

### 1. Install

**Linux 5.9 or newer** on **x86_64** or **ARM64**. The install script requires Bash, curl, GNU tar, GNU coreutils, and GNU findutils.

```bash
curl -fsSL https://github.com/inwf/imx/releases/latest/download/install.sh | bash
```

| Installed        | Location                                                     |
| ---------------- | ------------------------------------------------------------ |
| Executable       | `/usr/local/bin/imx`                                         |
| License files    | `/usr/local/share/licenses/imx/`                             |
| Completion files | `share/bash-completion/`, `share/zsh/`, and `share/fish/` under `/usr/local` |

By default, the script installs under `/usr/local` whenever `PATH` includes `/usr/local/bin`. If that directory is absent from `PATH` and `/usr/bin` is present, it installs under `/usr`. It invokes `sudo` when system directories need administrator permissions. Confirm the installation with `imx -v`.

Installation and `imx update` show English status messages for release lookup, downloading, verification, extraction, and installation. Package downloads display a progress bar with the actual percentage when standard error is connected to a terminal, including installation through `curl ... | bash`. Redirecting standard error to a log keeps the status messages as plain lines. A message announces required administrator permissions before `sudo` runs.

Open a new shell afterwards to load completion. Bash 4.4 or newer needs `bash-completion` enabled, Zsh needs `compinit` initialized, and Fish loads the file automatically. The [usage guide](docs/usage.md#tab-补全) covers loading completion by hand and custom prefixes.

<details>
<summary><strong>Choose an installation directory or version</strong></summary>


Set `IMX_PREFIX` to install under a different prefix. Its `bin/` directory must already be on your `PATH`, or you can invoke the executable by its full path:

```bash
curl -fsSL https://github.com/inwf/imx/releases/latest/download/install.sh | IMX_PREFIX="$HOME/apps/imx" bash
"$HOME/apps/imx/bin/imx" -v
```

To install a specific release such as `v0.24.3`, include the version in both the download URL and the installer arguments.

```bash
curl -fsSL https://github.com/inwf/imx/releases/download/v0.24.3/install.sh | bash -s -- v0.24.3
```

The installer places the license and completion files under the same prefix and removes its temporary download and extraction files when it finishes. System installations provide the Fish completion file under both `/usr/local` and `/usr`. With a custom prefix, Bash and Fish find the completion files through `XDG_DATA_DIRS` and Zsh through `fpath`.

</details>

<details>
<summary><strong>Build from source</strong></summary>


Requires **Zig 0.17.0**, Bash, curl, and GNU tar. Build preparation fetches the pinned compiler dependencies from HTTPS source archives and verifies their Zig package hashes. Zig downloads and verifies the remaining dependencies pinned in `build.zig.zon`.

```bash
git clone https://github.com/inwf/imx.git
cd imx
bash scripts/fetch-dependencies.sh
zig build
./zig-out/bin/imx attach dev
```

The default build produces a static executable using musl and writes the completion files under `zig-out/share/`. Build modes, cross-compilation, tests, and GitHub Actions are covered in the [development guide](docs/development.md).

</details>

### 2. Open a pane or start a session

Run `imx` in an interactive terminal to open a bordered shell pane in the current directory. Press **Alt+D** to split left and right or **Alt+Shift+D** to split top and bottom. This starts a plain shell with your current environment. Closing the pane ends its programs.

To keep a program running after you disconnect, start a named session from the outer terminal or from a plain shell pane.

```bash
imx attach dev
```

Run commands as usual. Closing the terminal, losing the SSH connection, or pressing the default shortcut **`Alt+\`** detaches your connection while the shell and its programs keep running. Set `keybindings.detach` in the configuration file to change the shortcut.

The shortcut also works in applications that enable the Kitty keyboard protocol or xterm's modifyOtherKeys mode. Pasted content is passed through without triggering shortcuts when bracketed paste is active.

### 3. Come back

```bash
imx attach dev   # reattach; the screen and history return
imx ls           # list all sessions
imx select       # choose a session with a live preview
imx cat dev      # read retained output from any terminal
imx kill dev     # terminate the session
```

Reattaching restores the screen, colors, and retained history. Full-screen programs such as Vim return with the document as you left it.

Use `imx read dev` to observe an existing session. Keyboard input, pasted text, mouse events, and local window resizing do not affect its programs. **PageUp/PageDown** and **Up/Down** browse retained history, **Home** goes to its beginning, **End** follows live output, and **Left/Right** pan horizontally. The view follows the program cursor when the source is larger than the local window. The footer identifies read-only connections. Press **q** or **Esc** to exit and keep the session running; **Alt+W** and the detach shortcut also preserve the session. Inside a session, this command switches the current connection to read-only viewing, including when the name stays the same.

Exiting or detaching restores normal terminal display and input modes, moves the previous screen into scrollback, and places the outer shell prompt at the top left. In split mode this applies within the affected pane. Closing the last pane also returns to the top left of the outer terminal.

To switch sessions, run `imx attach dev2` inside `dev1`. The current terminal moves to `dev2`, and both sessions keep their programs and history. If the target does not exist, it is created using the current directory, environment, and `$SHELL`. Run `imx attach dev1` to return. Other terminals attached to `dev1` stay connected. See [session switching](docs/usage.md#切换会话) for connection selection, error handling, and version requirements.

`imx select` opens a session list with each session's current working directory and a live preview. Move with **Up/Down** or **j/k**, attach with **Enter** or **Space**, and cancel with **Esc** or **q**. With `panes.mouse = true`, click a session to select and preview it, double-click to attach, or use the wheel in the list to move the selection. Use the wheel over the preview's contents to browse retained history, three lines at a time. Scrolling up pauses live following; scrolling to the bottom resumes it. Each preview keeps its own history position through new output and window resizing; selecting another session starts its live preview. History scrolling requires a session backend started with a version that supports it. Inside a session, confirmation switches the current connection. Only the selected session is previewed, with updates capped at 10 frames per second and no repeated refreshes while idle. Previewing preserves session sizes and connection counts. Long directories are clipped to their list row. See [interactive selection](docs/usage.md#交互选择会话) for details.

Directories are queried when the session list opens or changes. Selecting a session or receiving a preview update refreshes its directory; idle selectors stop querying. The directory column is hidden when the terminal is narrower than 20 columns.

> [!IMPORTANT]
> Sessions and history are held in memory. A backend exiting releases its session; restarting the host releases all sessions.

### 4. Split panes

`imx` opens a pane titled `0: shell`. Running `imx` again inside any pane lists sessions, just like `imx ls`. The list includes named sessions only.

Press **Alt+D** to split the focused pane left and right, or **Alt+Shift+D** to split it top and bottom. Alt corresponds to Option on macOS. Each new pane starts a plain shell in the focused pane's current directory. A highlighted border marks the focused pane.

Run `imx attach <name>` in a plain shell pane to connect to a session. Its name appears in the title. Detaching returns you to that shell. If you started the interface with `imx attach <name>` and the initial pane is the only pane, detaching returns you to the outer terminal.

A new pane shows `starting` while its directory is queried and its shell starts. Other panes remain usable, and typed input is queued for the new shell. Startup has a two-second deadline; a failure closes the new pane and displays the reason. Alt+W also cancels a pending pane.

Use **Alt+Arrow** to focus a neighboring pane. Pane numbers start at **0**; **Alt+0** through **Alt+9** select the matching number shown in a pane's title. Pane numbers stay unchanged when another pane closes, and new panes reuse the smallest available number. A missing neighbor or number keeps the current focus. These shortcuts also select plain shell panes; use arrows for numbers above 9, or click with mouse mode enabled.

Press **Alt+Z** to temporarily zoom the focused pane to fill the interface; a double-line border and `[zoom]` in its title indicate this state. Press it again to restore the single-line borders, layout, proportions, and focus. Other panes retain their terminal dimensions and keep receiving output. Resizing the terminal keeps the pane zoomed; restoring the layout recalculates it using the saved proportions. Focusing another pane, splitting, using a pane resize shortcut, or closing the focused pane restores the split layout before the action. With only one pane, the shortcut leaves the display unchanged.

Mouse mode defaults to off (`panes.mouse = false`). At ordinary shell prompts, drag to make a native terminal selection and use the terminal's copy shortcut, such as Command+C in iTerm2. Native selections may span multiple panes. Set `panes.mouse = true` to enable clicking to focus panes, scrolling pane history, dragging separators, and selecting text within a pane. Run `imx reload` in the current interface to apply changes. Applications that request mouse input still receive it; with mouse mode off, only the focused pane receives mouse events. In iTerm2, Option+drag makes a native selection while an application is using the mouse.

With mouse mode enabled, drag a separator border away from the corners or the gap between its borders to resize panes. The gesture stays on that separator even if the pointer moves past its endpoint. Programs receive their updated terminal dimensions while you drag. The current layout determines which edges move, regardless of split order.

- In a two-by-two grid, drag the lower half of the vertical separator to widen the bottom-left pane independently of the top row. Hold **Alt** and drag the intersection horizontally to adjust both rows, or vertically to adjust both columns. Your terminal must forward Alt+drag to imx.
- To extend a corner pane along a whole side of the window, pull its inner border all the way to the opposite window edge. For example, pull the top border of the bottom-left pane to the top of the window to fill the left side.

Drag **any corner** to move a pane. You can start on the corner itself, up to two columns along the horizontal border, or one row along the vertical border. A teal double border marks the original pane. The highlighted area in the target pane follows the pointer and defaults to lavender blue.

- In the center of the target pane or exactly on a corner, the whole pane lights up and `↔ Swap` appears. Release to exchange positions.
- Near an edge, the corresponding half lights up. In a 50-column, 15-row pane, each side covers five columns and the top and bottom each cover two rows, including the borders. The label shows `← Move left`, `→ Move right`, `↑ Move above`, or `↓ Move below`. Release to split the available space equally. A red `NO ROOM` warning means the layout will stay as it is.

To cancel, drag back to the original pane or into a gap and release the mouse button. Each pane keeps its number, shell, session, and history.

Double-click either edge of a separator or the gap between its edges to equalize the two panes next to the pointer. With three panes measuring 60, 30, and 30 columns, double-clicking the first separator gives widths of 45, 45, and 30. A horizontal separator equalizes heights. Panes sharing the same separator move with it, subject to their minimum sizes.

Press **Alt+Shift+Arrow** to grow the focused pane toward the arrow, or **Alt+Ctrl+Arrow** to shrink it by moving the opposite edge in the arrow direction. For example, Alt+Shift+Up moves the top edge up, and Alt+Ctrl+Down moves the top edge down. Each keypress moves the selected separator by one column or row. These shortcuts work with mouse mode off, preserve focus, and notify programs of their updated terminal dimensions.

Keyboard resizing follows the same edges as mouse resizing. At a T-junction, panes sharing a continuous edge move together to keep every pane rectangular. Keyboard resizing stops at the outer boundary or the minimum size of 12 columns and 5 rows per pane, including borders. Gaps stay fixed and proportions are retained when the terminal resizes.

Set `panes.horizontal_gap` for blank columns between side-by-side pane borders and `panes.vertical_gap` for blank rows between top and bottom pane borders. Both default to `0` and accept integers from `0` to `255`. Gaps stay fixed during terminal resizing and support dragging when mouse mode is enabled. Run `imx reload` to apply changes to existing and new splits.

With mouse mode enabled, drag over text to highlight a selection within its pane. Double-click selects a word; triple-click selects a line. Dragging beyond the top or bottom scrolls through history. Applications that handle mouse input keep receiving it; hold Shift while dragging to select text. Keyboard reporting follows the focused program, preserving normal input-method text entry at shell prompts.

In the split interface, press **Alt+A** to select all retained history and screen content in the focused pane. This works with mouse mode off and while the pane is zoomed. Fullscreen applications select their active screen. Read-only panes select the source content, including retained history, without resizing or sending input to the session. Then press **Alt+C** to copy the selection.

Press **Alt+C** to copy the focused pane's selected text and keep it highlighted. Copying preserves Unicode, indentation, and explicit line breaks, joins soft-wrapped lines, and omits pane borders and text styling. The outer terminal must support and allow OSC 52 clipboard writes; this also works over SSH. Selecting text leaves the clipboard unchanged. With no selected text, the copy shortcut leaves the clipboard unchanged.

Panes can be split repeatedly. With mouse mode enabled, scrolling the mouse wheel reads a pane's history when its application is not handling mouse input. Press **Alt+W** to close the focused pane. By default, the bottom border shows the writable session's name and asks for confirmation. Press **Enter** to terminate the session and its programs and disconnect other clients. **Esc** cancels. Set `panes.confirm_session_close = false` to terminate the session immediately on **Alt+W**. To leave the session running, detach with `Alt+\` (default). Closing a read-only pane preserves its session. Closing a plain shell pane terminates its programs. At a plain shell prompt, `exit` or `Ctrl+D` on an empty command line also closes the pane. Closing the last pane exits the interface.

In a regular interface, closing the terminal discards the layout and terminates plain shells. Named sessions keep running. Set `keybindings.split_right`, `keybindings.split_down`, and `keybindings.close_pane` to use other shortcuts.

### 5. Keep a layout across connections

Run `imx ws dev` in the outer terminal. The name `[dev]` appears in the center of the bottom border. New workspaces and splits made with **Alt+D** or **Alt+Shift+D** start plain shells. They stay out of `imx ls` and keep running as you switch workspaces in the same interface.

To keep a program running after you leave or disconnect from SSH, run `imx attach api` in its pane before starting the program. When you run `imx ws dev` again, imx restores the layout and focus, reconnects to live sessions and starts fresh shells in the other plain panes.

```bash
imx ws            # list saved workspaces
imx ws dev        # open or return to dev
imx ws leave      # leave workspaces, end local shells and keep named sessions running
```

**Alt+S** opens the workspace selector. Press **Tab** to choose an existing session for a new pane. A second client opens the same workspace read-only and sees `Local shell` in plain panes. To take over, select the workspace and press **t**. This disconnects the previous editor and starts fresh local shells. The same session can appear in several layouts. **Alt+W** terminates a writable session everywhere after confirmation by default. Use **`Alt+\`** to detach just the current connection.

Workspace files hold the layout and session references. After a host reboot, the layout remains and the old processes are gone. See [workspaces](docs/usage.md#命名工作区) for sharing, read-only access and recovery.

### 6. Make it yours

Running `imx`, `imx ls`, `imx list`, `imx attach <name>`, `imx read <name>`, or `imx ws <name>` automatically creates `~/.config/imx/config.toml` when it is missing. The file includes session prompt, completion, `CREATED` format, and pane settings with comments in English and Simplified Chinese. If `XDG_CONFIG_HOME` is set to a nonempty value, the file is created at `$XDG_CONFIG_HOME/imx/config.toml`. Existing files keep their contents and permissions.

The generated file contains the following defaults:

```toml
[prompt]
show_session = true

[list]
created_format = "%m-%d %H:%M:%S"

[completion]
enabled = true

[workspace]
show_name = true
name_color = "#969CD5"

[panes]
mouse = false
confirm_session_close = true
focused_border_color = "#969CD5"
move_source_color = "#54E1CE"
move_target_color = "#969CD5"
move_blocked_color = "#FF8987"
move_preview_opacity = 25
```

The [full configuration template](config.example.toml) lists every option with concise English and Chinese comments; active entries use built-in defaults. Copy the `[keybindings]` entries you want to customize into your configuration. Detailed behavior and when changes take effect are covered below and in the [usage guide](docs/usage.md#配置文件与会话提示符).

After editing pane settings or shortcuts, run this command from a session or plain shell pane in the current interface:

```bash
imx reload
```

It reloads all shortcuts, workspace labels and pane settings, including move preview colors and opacity, for that interface and its read-only panes. It reads the configuration path selected when the interface started and preserves sessions, history, focus, zoom, and layout proportions. Invalid or missing configuration leaves the current settings in place and reports an error. Other interfaces keep their settings. The interface and its clients must support reload. Invoking the command inside a session also requires backend support. See [reloading configuration](docs/usage.md#重新加载配置) for details.

- **`prompt.show_session`** shows `[dev] ` before the prompt of new Bash, Zsh, and Fish shells inside sessions, keeping the prompt's path, colors, and theme. The next `imx attach` installs the integration between `# BEGIN imx shell integration` and `# END imx shell integration` markers in your shell startup files. Set the option to `false` and attach again to remove it. The default is `true`, including when the option is omitted.
- **`list.created_format`** formats the `CREATED` column with `strftime` fields. The default shows `10-30 14:05:09`; `%Y-%m-%d %H:%M:%S` adds the year.
- **`completion.enabled`** switches Tab completion of command, session and workspace names. The default is `true`.
- **`workspace.show_name`** displays the workspace name in the bottom border by default. **`workspace.name_color`** sets its color, initially `"#969CD5"`.
- **`keybindings.workspace_select`**, **`workspace_previous`** and **`workspace_next`** open the selector or switch workspaces. Defaults are Alt+S, `Alt+[` and `Alt+]`.
- **`panes.mouse`** enables imx mouse focus, separator resizing, history scrolling, pane text selection, and session selection and preview history scrolling in `imx select`. The default is `false`, including when omitted. At shell prompts, the terminal handles selection and copying while this option is off. A new `imx select` reads the current setting when opened.
- **`panes.focused_border_color`** sets the focused pane's border and title color with a `"#RRGGBB"` string. The default is `"#969CD5"`, including when omitted. It applies to attached sessions and plain shell panes.
- **`panes.move_source_color`**, **`panes.move_target_color`**, and **`panes.move_blocked_color`** set the colors of the original pane, the target preview, and the insufficient space warning during a corner drag. Each accepts a `"#RRGGBB"` string. Labels use black or white text for contrast.
- **`panes.move_preview_opacity`** controls how much of the target color is blended into the existing background. It accepts an integer from `0` to `100` and defaults to `25`. At `0`, only borders and labels appear. At `100`, the highlighted background uses the solid target color.
- **`panes.horizontal_gap` / `panes.vertical_gap`** set blank columns / rows between adjacent pane borders. Both default to `0` and accept integers from `0` to `255`.
- **`keybindings.split_right`**, **`keybindings.split_down`** split the focused pane horizontally across the screen or vertically down it. Defaults are Alt+D and Alt+Shift+D. Use Option on macOS. A new pane inherits the current directory and starts a plain shell.
- **`panes.confirm_session_close`** asks for confirmation before closing a pane terminates its writable session. Press **Enter** to confirm. Defaults to `true`.
- **`keybindings.close_pane`** closes the focused pane. Read-only connections preserve their session. The default is Alt+W.
- **`keybindings.zoom_pane`** temporarily zooms the focused pane and restores the layout when repeated. The default is Alt+Z.
- **`keybindings.select_all`** selects all content in the focused pane with Alt+A by default. Configure another binding and run `imx reload` to apply it. In iTerm2, set the Option key to send Esc+ so Alt shortcuts reach imx.
- **`keybindings.copy_selection`** copies selected pane text with Alt+C by default. For example, `copy_selection = { key = 'y', alt = true }` uses Alt+Y. Terminal shortcuts such as Command+C must be configured in the terminal to send a key sequence to imx.
- **`keybindings.focus_left`**, **`focus_right`**, **`focus_up`**, **`focus_down`** select a neighboring pane with Alt+Arrow. **`keybindings.focus_0`** through **`focus_9`** select panes numbered 0 through 9 with Alt+0 through Alt+9.
- **`keybindings.resize_left`**, **`resize_right`**, **`resize_up`**, **`resize_down`** grow the focused pane toward the arrow with Alt+Shift+Arrow, moving the edge on that side by one column or row.
- **`keybindings.shrink_left`**, **`shrink_right`**, **`shrink_up`**, **`shrink_down`** shrink the focused pane with Alt+Ctrl+Arrow, moving the opposite edge in the arrow direction by one column or row.
- **`keybindings.detach`** sets the shortcut that detaches the current connection. For example, `{ key = 'x', ctrl = true }` uses `Ctrl+x`, and `{ key = 'F12' }` uses F12. `key` accepts a single character or a supported key name; `ctrl`, `alt`, `shift`, and `super` are booleans and default to `false` within an explicit binding. ASCII letter names are case-insensitive; use `shift = true` to require Shift. Switching sessions keeps the current binding; after a reload, new connections in the same interface inherit its reloaded shortcuts. See [keybindings](docs/usage.md#快捷键配置) for supported names and terminal encoding behavior.

Syntax errors, unknown options, and wrong value types are reported when you attach or list sessions. Diagnostics include the configuration path and, for option errors, the full option name and its requirements. The [configuration section](docs/usage.md#配置文件与会话提示符) of the usage guide lists the startup files and describes how they are edited.

## How it works

`imx` commands talk to each session's backend over its own Unix socket in a private runtime directory. Each backend owns its session's PTY and keeps a live terminal model with Ghostty's `ghostty-vt` library: screen contents, colors, and scrollback. Reattaching replays that model to your terminal, and `imx cat` formats the same state as plain text.

The interactive client manages a PTY and a terminal model for each pane. libvaxis renders the panes and their borders, while Ghostty encodes keyboard and mouse input for each pane's active terminal modes. Ordinary pane shells live with this client. Named workspaces save the layout automatically. Each session backend runs independently.

| Command                     | Purpose                                                      |
| --------------------------- | ------------------------------------------------------------ |
| `imx`                       | Open a plain shell pane. Inside imx or with input or output redirected, list sessions. |
| `imx attach dev`            | Create or attach to `dev`; inside a session, switch the current terminal to `dev` |
| `imx read dev`              | Observe existing `dev` with local history browsing; preserve program input and size |
| `imx list`, `imx ls`        | List all sessions                                            |
| `imx ws`                    | List saved workspaces |
| `imx ws dev`                | Create, restore or switch to the workspace named `dev` |
| `imx ws leave`              | Leave the current workspace while sessions keep running |
| `imx ws takeover dev`       | Take control of `dev`. Omit the name for the current workspace |
| `imx ws rename dev work`    | Rename an idle workspace |
| `imx ws rm dev`             | Delete an idle workspace's layout and keep the sessions |
| `imx select`               | Interactively choose a session with a live preview           |
| `imx cat dev`               | Print retained history and the active screen as text         |
| `imx detach`                | Run inside a session to detach all of its connections        |
| `imx kill dev`              | Terminate the session, including its shell, foreground jobs, and background jobs |
| `imx rename work`           | Rename the current session to `work`                         |
| `imx rename dev work`       | Rename session `dev` to `work`                               |
| `imx update`                | Check for and install a newer published release in the current installation directory |
| `imx uninstall`             | Terminate the current user's sessions and remove the installation |
| `imx -v`, `imx --version`    | Print the version                                            |
| `imx help`, `imx --help`     | Print help; `imx -h` also works                              |

Every command accepts `-h` and `--help`, including `imx attach --help` and `imx update --help`. `imx help attach` shows the same command help. Help and version queries work without an interactive terminal and do not read configuration or start sessions. Use `--` before session names beginning with a hyphen, for example `imx attach -- -dash`, `imx cat -- -dash`, and `imx kill -- -dash`. Tab completion includes help and version options and session names after `--`.

A session's life:

1. **Attach.** Creating `dev` with `imx attach dev` starts its backend and runs the shell selected by `$SHELL` with the current working directory and environment. Attaching to an existing session preserves its state.
2. **Detach.** Closing the terminal, a dropped connection, the configured shortcut (default `Alt+\`), or `imx detach` inside the session all leave the session running.
3. **Return or finish.** `imx attach dev` restores the screen and history. The session ends when the shell exits or with `imx kill dev`.

Session lists include `NAME`, `PID`, `CLIENTS`, `CREATED`, `STATUS`, and `DIRECTORY`, in that order. `CLIENTS` counts both writable and read-only connections. Terminal output uses column widths calculated from the headings and session contents; piped or redirected output is tab-separated. `DIRECTORY` shows the session shell's current actual directory, following `cd` and directory renames. Special characters are escaped to preserve the output structure; see [session lists](docs/usage.md#会话列表) for details.

`CREATED` shows the creation time in the backend's local timezone, by default as `MM-DD HH:mm:ss` such as `10-30 14:05:09`. Each list command reads `list.created_format`, so format changes apply to existing sessions on the next query. Reattaching keeps the creation time.

List queries run concurrently with a shared one-second deadline. `STATUS` shows `running`, `unresponsive`, or `error:<error name>`; unavailable fields show `-`. Connecting to a backend and waiting for command responses use two-second timeouts.

`imx rename work` renames the current session; `imx rename dev work` renames the specified session. Programs, history, directories, creation times, and connections are preserved. Connected pane titles update immediately. With prompt integration enabled, Bash, Zsh, and Fish refresh the name and `IMX_SESSION` at the next prompt. An occupied name is rejected. See [renaming sessions](docs/usage.md#重命名会话) for details and backend version requirements.

### Limits

| Item            | Behavior                                                     |
| --------------- | ------------------------------------------------------------ |
| Session names   | 1-64 characters: ASCII letters, digits, dots, underscores, and hyphens; `.` and `..` are reserved |
| History         | 10,000-line target within a 2 MiB budget, trimmed in complete terminal pages |
| Terminal size   | The latest writable connection sets the size, up to 512 columns × 256 rows. A running workspace keeps the last valid size while the terminal reports zero or exceeds these limits. |
| Session input queue | 256 KiB per session. Large pastes pause while the foreground program catches up and resume as it reads. |
| Backend output queues | Per connection: at least 256 KiB, allowing 128 bytes per screen cell, up to 16 MiB; memory is allocated as needed. Connections exceeding the limit are disconnected while the session keeps running |
| Pane rendering queue | Up to 16 MiB for a complete screen update; rendering waits for queued output to drain |

Pane rendering updates changed rows and reuses UTF-8 and frame buffers. Focus changes and the focused pane's first output after a keystroke can refresh as soon as the previous frame has been sent. Continuous background output is combined at 16 ms intervals. Idle clients wait for events.

OSC 8 hyperlinks remain clickable in split panes, zoomed panes, retained history, and session previews when the outer terminal supports hyperlinks.

### Shell integration

| Shell | Prompt integration                                           | Completion file under the prefix                             |
| ----- | ------------------------------------------------------------ | ------------------------------------------------------------ |
| Bash  | `~/.bashrc` and the first readable login file among `.bash_profile`, `.bash_login`, and `.profile` | `share/bash-completion/completions/imx`                      |
| Zsh   | `.zshrc` and `.zlogin` in `$ZDOTDIR`, or in `$HOME` when it is unset | `share/zsh/site-functions/_imx` and `share/zsh/vendor-completions/_imx` |
| Fish  | `$XDG_CONFIG_HOME/fish/config.fish`, or `~/.config/fish/config.fish` | `share/fish/vendor_completions.d/imx.fish`                   |

The integration scripts and the record of edited files live in `~/.local/state/imx/shell/`. `imx attach` adds or removes only the marked block in each startup file and leaves your other content in place; a block that was edited by hand is reported instead of changed. On each Tab press, session name completion checks a file lock held by each live session backend. Names remain available while a backend is paused, and the kernel releases its lock when it exits. Older backends are queried through their existing protocol.

### Runtime directory

The runtime directory is chosen in this order: `$IMX_DIR`, then `$XDG_RUNTIME_DIR/imx`, then `~/.local/state/imx/run`. It is private to the current user (mode `0700`), and each backend verifies connecting processes with `SO_PEERCRED`. Each session has a socket (`session-<name>.sock`), a startup lock (`session-<name>.lock`), and a backend error log (`session-<name>.log`). The backend holds a lock on a separate file, `session-<name>.live`, while the session is running.

| Variable          | Purpose                                                      |
| ----------------- | ------------------------------------------------------------ |
| `HOME`            | Must be an absolute path; stores runtime directory records and provides the default runtime and configuration directories |
| `SHELL`           | Shell used for new sessions; `/bin/sh` when unset            |
| `IMX_SESSION`     | Session name; prompt integration refreshes it after renaming |
| `IMX_SESSION_ID`  | Stable internal session identifier used by commands across renames; set automatically |
| `IMX_WORKSPACE`   | Internal interface address for configuration reloads and workspace commands |
| `IMX_DIR`         | Absolute runtime directory; overrides `XDG_RUNTIME_DIR`      |
| `XDG_RUNTIME_DIR` | When `IMX_DIR` is unset, `imx/` under this directory is used |
| `XDG_STATE_HOME`  | Stores named layouts in `imx/workspaces/`. Defaults to `~/.local/state` |
| `XDG_CONFIG_HOME` | Holds `imx/config.toml` and the Fish configuration directory |
| `XDG_DATA_DIRS`   | Lets Bash and Fish find completion files under a custom prefix |
| `ZDOTDIR`         | Selects the Zsh startup files for the prompt integration     |
| `IMX_PREFIX`      | Installation prefix for the install script                   |

## Update and uninstall

```bash
imx update
imx update --check
imx update --force
imx uninstall
```

`imx update` checks the latest published version and installs it when it is newer. Matching versions print `Already up to date`; an installed version newer than the published release is preserved. `imx update --check` only reports the result, without downloading a package, creating configuration or runtime files, or requesting administrator permissions. Successful checks exit with status 0, including when an update is available. `imx update --force` installs the latest published release even when the installed version is equal or newer. `--check` and `--force` cannot be combined.

Installation uses the current installation prefix, detects the architecture, and verifies SHA256 checksums. The installer uses the exact release tag found during the version check. Updates can run inside or outside a session. Existing backends keep running the version they started with, preserving their programs and history; newly created independent backends use the updated executable.

When upgrading from v0.4.1, the existing shared backend continues to manage its runtime directory until all of its sessions end. Sessions created afterwards use independent backends. See [updating](docs/usage.md#更新) for this transition and [session switching](docs/usage.md#切换会话) for client and backend version requirements.

`imx uninstall` terminates the current user's sessions and removes the executable, installed license and completion files, the configuration file, the recorded shell integration, and recorded runtime files. It removes recognized idle workspace layouts from the current state directory. User files in working directories are preserved.

<details>
<summary><strong>What update and uninstall touch</strong></summary>


- Update keeps the current installation prefix, whether it is a system directory, a custom `IMX_PREFIX`, or reached through a symlink. A failed or canceled download, a checksum mismatch, or a canceled `sudo` prompt leaves the installation and all sessions untouched. Download and extraction directories are removed when installation finishes or receives SIGINT, SIGHUP, or SIGTERM.
- Uninstall terminates sessions through Linux session IDs and pidfd, then cleans up the socket, lock files, license and completion files, the configuration file, the integration blocks it recorded in shell startup files, and every recorded runtime directory. When imx was reached through a symlink, the real executable and the links used to call it are removed. An integration block that was edited by hand stops the uninstall and is reported with its path.
- Both operate on the current user only. Sessions and runtime files of other users are untouched, and a system-installed executable and its license and completion files are shared.

</details>

## Resource usage

Measured on 2026-11-01 with the development build supporting independent session backends and panes, on x86_64 WSL2 Linux, using the default build mode and an 80×24 terminal:

| Idle sessions | Backend memory (PSS) | Backend processes | Backend threads |
| ------------- | -------------------- | ----------------- | --------------- |
| 1             | 2.26 MiB             | 1                 | 1               |
| 10            | 4.86 MiB             | 10                | 10              |
| 100           | 30.96 MiB            | 100               | 100             |

The table totals all imx backends; shells and session programs consume additional memory. A connected client with one pane used about 2.19 MiB PSS across its manager and connection process. Two panes attached to separate sessions in a 100×30 terminal used about 4.07 MiB across three client processes. The static executable was about 2.67 MiB. Generating and processing 500,000 lines of output (about 3.89 MB) took about 0.55 s, using about 0.24 s of backend CPU time. Backend CPU time did not increase across the 5-second idle samples in each row above; the two-pane client also recorded no CPU time increase during its idle sample.

With another session producing continuous output, 100 commands in a healthy session had a median response time of 1.00 ms and a maximum of 2.10 ms. With a paused backend, a list query took about 1,003 ms. In a separate two-session benchmark, median name completion time over 31 invocations was 1.15 ms with both backends running and 1.20 ms with one paused (previously 1.30 ms and 251.88 ms, respectively).

See the [performance guide](docs/performance.md) for the measurement environment, capacity limits, and instructions for measuring on your own machine.

On 2026-11-02, a 240×60 terminal with 2, 4, or 8 panes was measured while one pane updated a line 2,000 times with a 1 ms wait between updates. Across three runs per layout, median client CPU time was 0.21, 0.21, and 0.23 s; client PSS was 8.54, 9.49, and 9.43 MiB. Run `tests/benchmark_panes.py` with the test environment to reproduce this measurement.

On 2026-11-03, switching focus 200 times between two panes in a 240×60 terminal used a median of 0.18 seconds of workspace process CPU time across three runs. Focus changes reuse cached pane contents and redraw when the visible region changes. Run `tests/benchmark_focus.py` to repeat the measurement.

On the same system, 30 updates to a 238×50 live preview of a colored terminal screen transferred a median of 133,307 bytes and used 0.01 seconds of backend CPU time across three runs. Previews send changed rows and reuse rendering buffers. Run `tests/benchmark_select.py` to repeat the measurement.

## Documentation

| Looking for                                                  | Start here                               |
| ------------------------------------------------------------ | ---------------------------------------- |
| 中文介绍与快速开始                                           | [简体中文 README](README.zh-CN.md)       |
| Session behavior, configuration, shell integration, completion, history, environment variables, and uninstalling | [Usage guide](docs/usage.md)             |
| Resource limits, measurements, and benchmarking              | [Performance guide](docs/performance.md) |
| Building, testing, contributing, and publishing releases     | [Development guide](docs/development.md) |

The detailed guides linked above are in Simplified Chinese.

## Development

```bash
bash scripts/fetch-dependencies.sh   # Prepare compiler dependencies
zig fmt --check build.zig src   # Formatting check
zig build                       # Build zig-out/bin/imx and the completion files
zig build test                  # Unit tests
mkdir -p work/runtime
TMPDIR="$PWD/work/runtime" uv run --frozen --project tests pytest -q tests   # Integration tests: real PTY, Bash, Zsh, Fish, and Vim
```

Integration tests drive a real PTY with Bash, Zsh, Fish, and Vim, and exercise completion through each shell's own loading mechanism. The [development guide](docs/development.md) covers the full test setup, the shell script checks, and the system installation tests that use `sudo`.

| Area     | Technologies                                                 |
| -------- | ------------------------------------------------------------ |
| Core     | Zig 0.17.0 · Ghostty `ghostty-vt` · tomlc17 · musl static build · `epoll`, `signalfd`, pidfd, and PTYs |
| Shells   | Bash · Zsh · Fish · bash-completion                          |
| Tests    | Python 3.12+ · pytest · pexpect · pyte · uv                  |
| Releases | GitHub Actions · SHA256-verified packages with completion files · installer reused by `imx update` |

## License

imx is released under the [MIT License](LICENSE).

Third-party projects used by imx:

- [zmx](https://github.com/neurosnap/zmx): terminal history formatting and state restoration are adapted from it. MIT License.
- [Ghostty](https://github.com/ghostty-org/ghostty): terminal processing uses its `ghostty-vt` library. MIT License.
- [tomlc17](https://github.com/cktan/tomlc17): parses the configuration file. MIT License.
- [zig-clap](https://github.com/Hejsil/zig-clap): parses command-line arguments. MIT License.

Copyright notices and the complete set of third-party licenses are in [NOTICE](NOTICE) and [licenses/](licenses/), including those of the libraries bundled with `ghostty-vt`.

<p align="center"><sub>If imx keeps your sessions alive, a <a href="https://github.com/inwf/imx">GitHub star</a> helps others find it.</sub></p>

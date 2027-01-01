# Changelog

## 0.24.3 (2027-01-01)

### Changed

- New workspaces and panes created with **Alt+D** or **Alt+Shift+D** now start plain shells. Splitting a pane no longer adds `shell-*` sessions to `imx ls`.
- Plain shells and their jobs keep running while you switch workspaces in the same interface. Leaving with `imx ws leave` or disconnecting ends those shells. Reopening restores the layout and focus and starts fresh shells in plain panes.

### Fixed

- After running `imx attach api`, you can switch away, switch back and press `Alt+\` to return to the original shell. Other workspaces that share `api` keep their own session links and cannot inherit that shell.
- Taking over a workspace leaves jobs in other workspaces running. If the foreground workspace is taken over, the previous editor returns to the most recently used workspace that still has local panes.

### Upgrading

- To keep a program running across disconnects, run `imx attach <name>` in its pane before starting the program. Existing sessions, including `shell-*` sessions created by v0.24.2, remain available and reconnect by ID.

## 0.24.2 (2027-01-01)

### Added

- Run `imx ws dev` to create or reopen a workspace. imx saves pane positions, proportions, focus and session references. Run `imx ws` to list workspaces and `imx ws leave` to leave your sessions running.
- Press **Alt+S** to preview workspaces. Press **Tab** to add an existing session to the right with **Enter** or below with **D**. A session can appear in several workspaces, each with its own layout.
- The workspace name appears in the center of the bottom border. Configure `workspace.show_name` and `workspace.name_color`, then run `imx reload` to apply changes.
- A second terminal opens the same workspace read-only. Use `imx ws takeover dev` to take control. Switching workspaces lets pending pastes finish in the background.

### Upgrading

- **Alt+W** still asks for confirmation by default before terminating a writable session, which closes it everywhere. Use `Alt+\` to detach only the current connection.
- Sessions started by earlier versions remain accessible through `imx attach`. Create new sessions with this version to use workspace restore. After a host restart, saved layouts reopen with placeholders for ended sessions.

## 0.24.1 (2026-12-30)

### Performance

- Dragging pane borders with long scrollback histories is smoother. In a four-pane Codex CLI benchmark with 2,000 lines of history per pane, the 95th percentile for a visible border update fell from 10.601 ms to 1.669 ms.
- Large bracketed pastes now travel in chunks. In the same test environment, median time to paste 256 KiB fell from 25.982 ms to 5.276 ms in a plain pane and from 26.099 ms to 6.312 ms in a named session.

### Fixed

- Large pastes pause while the foreground program is busy and resume when it reads again. Detaching immediately after a paste preserves the final bytes and the closing paste marker, even if the program prints a burst of output before reading.
- Other panes stay responsive when a shell closes its terminal before exiting or a session takes time to close. If the backend has not replied after six seconds, the pane displays `SessionCloseTimeout`. The backend may still complete the request when it resumes.
- A temporary zero or out-of-range terminal size now preserves the workspace until the next valid resize. Exiting imx restores the original blocking mode when input and output share a terminal.

## 0.24.0 (2026-12-29)

### Added

- Run `imx` in an interactive terminal to open a bordered shell pane in the current directory. Press **Alt+D** to split left and right or **Alt+Shift+D** to split top and bottom. Use `imx attach dev` in a pane to start or join a named session that keeps running after you detach.

### Changed

- Inside a pane or session, or when standard input or output is redirected, `imx` still prints the same six-column session list as `imx ls`. Use `imx ls` or `imx list` from any terminal to list named sessions. Plain shell panes stay out of the list.
- With `panes.mouse = true`, you can start moving a pane up to two columns along a horizontal border or one row along a vertical border from any corner. Drop near an edge to place the pane on that side. The drop areas scale with the target pane. Drop in the center or exactly on a corner to swap positions.
- The target preview now defaults to lavender blue (`#969CD5`). Set `panes.move_target_color` to choose a different color.

### Fixed

- Closing a plain shell pane with `exit` or **Ctrl+D** now ends background jobs even when they redirect all three standard streams and the terminal closes before the shell exits. Other panes and their sessions keep running.

## 0.23.0 (2026-12-27)

### Changed

- With `panes.mouse = true`, drag a straight edge or separator gap to resize panes. Drag any corner to move a pane. Release over the target's content or a corner to swap positions, or over a straight edge to place the pane on that side. Release over the original pane or a gap to cancel.
- Hold **Alt** while dragging a four-way intersection. Drag horizontally to adjust both rows or vertically to adjust both columns.

### Added

- Double borders mark the original and target panes. The preview highlights the whole target for a swap or the corresponding half for a directional move. Arrows show where the pane will go. A `NO ROOM` warning appears when the split would leave too little space.
- Customize the preview with `move_source_color`, `move_target_color`, `move_blocked_color`, and `move_preview_opacity` under `[panes]`. Run `imx reload` to apply changes. Opacity defaults to 25% and accepts integers from 0 to 100.

### Performance

- Pane borders follow the latest mouse position while long terminal histories reflow. In a 200×60 terminal with four Codex CLI sign-in screens and 2,000 lines of history per pane, median border update time for a one-column drag fell from 10.626 to 1.526 ms. With 8,192 queued mouse reports, it fell from 239.186 to 2.528 ms.

### Fixed

- Dragging a separator past its endpoint keeps resizing the original separator and preserves pane positions.
- Resizing panes with long histories keeps sessions running when the system limits memory or cannot start additional worker threads.

## 0.22.0 (2026-12-26)

### Added

- With `panes.mouse = true`, drag a pane's outer border into another pane to swap their positions, or drop it on a border to split the space with that pane. The moving pane keeps its number, shell, session, and history.
- Extend a corner pane along an entire side of the window by dragging its inner border to the opposite window edge. For example, drag the top border of the bottom-left pane to the top of the window to fill the left side.

### Changed

- Mouse and keyboard resizing follow the current pane boundaries regardless of split order. In a two-by-two grid, drag the lower half of the vertical separator to resize only the bottom row. Drag the intersection horizontally to adjust both rows or vertically to adjust both columns.

### Fixed

- Resizing the terminal preserves equal shares within each region with fixed gaps. Closing or resizing a pane in a temporarily smaller terminal preserves the proportions of independent rows and columns.
- `imx reload` checks whether the saved layout can be restored with the requested gaps. If the layout would exceed the supported dimensions, it reports `ReloadLayoutTooLarge` and keeps the current configuration and running shells.

## 0.21.4 (2026-12-07)

### Performance

- Dragging a pane separator now applies the latest mouse position from each input read. In a 100×30 Bash terminal, median time to display the final position of 256 queued motion reports fell from 596.582 to 3.227 ms. A single motion report still took about 2.9 ms.
- Alt+Z redraws less of the screen when zooming a pane or restoring the split layout. In a 160×40 idle Bash terminal, median zoom latency fell from 1.521 to 1.053 ms and restore latency from 1.561 to 1.106 ms. With 1,000 lines of prior output, zoom latency fell from 3.657 to 3.167 ms and restore latency from 3.587 to 3.072 ms.

## 0.21.3 (2026-12-07)

### Performance

- Typing, changing pane focus and switching session previews now trigger prompt screen updates. In an 80×24 Bash terminal, median typing latency fell from 16.284 to 0.687 ms and preview switching from 101.328 to 1.073 ms.
- Session name completion can identify live sessions even when a backend is paused. With one paused backend, median completion time fell from 251.876 to 1.199 ms. Older backends remain discoverable through the existing protocol.
- Concurrent `imx cat` readers share a history snapshot. With 160 readers, total proportional memory use for the backend and readers fell from 149.69 to 26.75 MiB.
- Smaller terminal code and reusable pane text buffers reduce interactive memory use. Installed disk usage on x86_64 fell from 3,144 to 2,648 KiB.

### Fixed

- Opening the selector while a session is starting now retries its first preview if the socket appears before the backend registers the session.
- The session selector displays the first preview after the complete snapshot arrives and refreshes the working directory when an idle backend responds after a timeout.
- Session completion uses a separate file for its lifetime lock, keeping the startup lock available on filesystems that implement `flock` with record locks.

## 0.21.1 (2026-11-30)

### Fixed

- Double-clicking a separator now equalizes the two panes beside the pointer. For example, three panes measuring 60, 30, and 30 columns become 45, 45, and 30 when the first separator is double-clicked. Horizontal separators follow the same rule for height. Shared borders respect each pane's minimum size.
- Keypad Enter now confirms writable-session closure after Alt+W in terminals that send a distinct keypad key, including the Kitty keyboard protocol and application keypad mode.

## 0.21.0 — 2026-11-26

### Changed

- In the writable-session close prompt, press Enter to terminate the session and its programs or Esc to cancel. This changes the confirmation key from uppercase Y to Enter. Confirmation remains enabled by default.
- The close prompt and target pane title now use the focused pane's border color as their background, including custom `panes.focused_border_color` values. Text automatically uses black or white for contrast.

## 0.20.0 — 2026-11-22

### Added

- Closing a writable session with Alt+W or a custom close shortcut now highlights the target pane and shows its session name on the bottom border. Press uppercase Y to terminate the session and its programs, or Esc or Enter to cancel. Output continues while the prompt is open.
- The new `panes.confirm_session_close` setting defaults to `true`. Set it to `false` and run `imx reload` to close writable sessions immediately. Disabling confirmation cancels any pending prompt.

### Upgrade notes

- Open a new connection with the updated executable to use the confirmation prompt. Existing sessions keep their programs and history.

## 0.19.0 — 2026-11-19

### Added

- With `panes.mouse = true`, double-click either edge of a pane separator or the gap between its edges to center it. The selected split shares its available width or height equally, respecting minimum pane sizes and preserving focus. The equal ratio is retained when the terminal resizes.

## 0.18.0 — 2026-11-13

### Changed

- Attaching to a session immediately displays a highlighted pane border with its number and session name. Programs use the area inside the border, and resizing updates their terminal dimensions. Pane selection and copying are available immediately.
- Alt+D and Alt+Shift+D split the focused pane. Detaching a standalone session connection returns to the outer terminal while keeping the session running; detaching within a split layout returns that pane to its shell.
- Returning to the outer terminal preserves its existing contents and the session's final screen in history, and restores the terminal's display and input modes.

### Fixed

- Plain text input, including uppercase letters used by Vim, retains its original bytes when the application does not request all keys through the Kitty keyboard protocol.
- Terminal response queue overflow reports an error and closes the affected session or pane while keeping other sessions and panes usable.
- Temporary history and screen snapshot allocations return their pages to the operating system after transmission or disconnection, preventing retained memory after repeated requests.

### Build and release

- Compilation caches use GitHub's automatic eviction for unused or over-quota cache entries.

### Upgrade notes

- Start a new connection with the updated executable to use the bordered interface. Existing sessions keep their programs and history. The backend overflow and snapshot memory fixes apply to sessions started with the updated executable.

## 0.17.0 — 2026-11-11

### Added

- `imx select` shows each session shell's working directory beside its name. Directories are queried when the list opens or changes, and the selected directory refreshes when selection or preview content changes. Automatic directory and preview updates share a limit of 10 frames per second, and idle selectors stop querying.
- Session names and long paths are clipped within separate columns with an ellipsis, preserving complete Unicode characters. Control characters in paths are escaped, and terminals narrower than 20 columns hide the directory column.
- Directory queries run asynchronously. An unavailable or unresponsive session displays `Unavailable`, while keyboard and mouse navigation and cancellation remain available.

### Build and release

- Codeberg-hosted compiler dependencies use fixed-commit HTTPS source archives and retain their pinned Zig package hashes. Build preparation fetches and verifies both `arocc` versions used by the direct and Ghostty compiler dependencies.

### Upgrade notes

- Run `imx select` with the updated executable to use the directory column. Existing sessions keep their programs, history, terminal sizes, and connections.

## 0.16.0 — 2026-11-08

### Added

- `imx reload` reloads the current interface's shortcuts, mouse mode, focused border color, and pane gaps from a session or plain shell pane. It updates existing writable and read-only panes, preserves running programs, history, focus, zoom, and layout proportions, and validates the configuration before applying changes. New connections in that interface inherit the reloaded settings; other interfaces retain their settings.
- Alt+A selects all retained history and screen content in the focused pane after splitting, with mouse mode on or off and while zoomed. Configure it with `keybindings.select_all`; Alt+C copies the selection on request. Read-only connections select source content and retained history, including text outside the visible area, and omit the read-only footer when copying. Fullscreen applications select their active screen.

### Fixed

- Restoring session screens and history preserves soft-wrapped lines, so copying after reconnecting or through a read-only connection joins automatic wraps while retaining explicit line breaks, Unicode text, and indentation.

### Upgrade notes

- Start a new interface with the updated executable to use the new shortcuts and reload command. `imx reload` inside a session also requires an updated backend; existing sessions keep their original backend. A new interface connected to an older backend can reload its settings from a plain shell pane. Older clients or backends report an unsupported-reload error when applicable.
- The outer terminal must send Alt shortcuts to imx; in iTerm2, configure Option to send Esc+. Copying requires the terminal to support and allow OSC 52. Alt+A selects text, and Alt+C requests copying.

## 0.15.0 — 2026-11-07

### Added

- `imx select` supports mouse-wheel history browsing over the preview contents when `panes.mouse = true`. Each wheel event moves three lines; scrolling up pauses live following and returning to the bottom resumes it. Preview connections retain independent positions through new output and window resizing, and selecting another session opens its live preview.
- `imx read` accepts `q` and `Esc` to exit while keeping the session and its programs running. When started from a split pane's ordinary shell, exiting returns to that shell. The footer and command help show the exit keys.
- Alt+C copies selected text from the focused pane to the system clipboard through OSC 52 and keeps the selection highlighted. Configure the shortcut with `keybindings.copy_selection`. Copying preserves Unicode, indentation and explicit line breaks, joins soft-wrapped lines, and omits pane borders and text styling. Mouse selection alone leaves the clipboard unchanged.

### Upgrade notes

- Preview history scrolling requires a session backend started with this version. Existing sessions continue using their original backend; older backends show an unsupported-scrolling message while session selection and attachment remain available.
- Clipboard copying requires the outer terminal to support and allow OSC 52, including over SSH. Restart the interface to use the new copy shortcut or apply a custom binding. Terminal-owned shortcuts such as Command+C require a terminal mapping that sends a key sequence to imx.

## 0.14.0 — 2026-11-05

### Added

- `imx select` supports mouse navigation when `panes.mouse = true`: single-click a session to select and preview it, double-click to enter it, or use the wheel in the list to move the selection. Mouse selection also works inside sessions and split panes.

### Changed

- Temporarily zoomed panes use double-line borders while retaining the `[zoom]` title marker and configured focus color. Restoring the split layout returns the borders to single lines.

### Build and release

- GitHub Actions caches Zig, dependencies, and compilation results separately for x86_64 and ARM64. Main-branch builds refresh caches weekly.
- Version releases reuse successful main-branch build artifacts for the exact same commit. The release workflow waits for an ongoing main-branch check and verifies package versions and SHA256 checksums before publishing.

## 0.13.0 — 2026-11-04

### Added

- `imx read <name>` opens a read-only connection to an existing session. Inside a session, it switches the current connection to read-only viewing. Keyboard input, pasted text, and mouse events stay local; resizing the viewing window leaves the program's terminal size unchanged.
- Read-only connections support local history browsing with PageUp/PageDown, Up/Down, and Home; End follows live output, and Left/Right pan horizontally. Closing or detaching a read-only pane preserves the session and other connections.
- Bash, Zsh, and Fish provide command, help, and session-name completion for `imx read`.

### Fixed

- OSC 8 hyperlinks remain clickable in split panes, zoomed panes, retained history, and session previews. Links stay associated with their text through redraws, scrolling, and terminal resizing.

### Upgrade notes

- Read-only viewing requires a backend and pane interface that support it. Existing sessions continue running after an update; older backends and clients report an unsupported-feature error when a read-only connection is requested.

## 0.12.0 — 2026-11-04

### Added

- `imx rename <new-name>` renames the current session; `imx rename <old-name> <new-name>` renames a specified session. Programs, history, directories, creation times, terminal sizes, and connections are preserved. Pane titles and completion candidates update, and shell prompt integration refreshes the name at the next prompt.
- Alt+Z temporarily zooms the focused pane. Press it again to restore the layout and proportions. Other panes keep running, and resizing the terminal preserves zoom. Configure the shortcut with `keybindings.zoom_pane`.

### Changed

- Pane numbers start at 0. Alt+0 through Alt+9 select the corresponding pane, and numbered shortcuts use `keybindings.focus_0` through `focus_9`.
- The default focused pane border and title color is `#969CD5`. Newly generated configuration files include `panes.focused_border_color`.

### Upgrade notes

- For custom numbered shortcuts, change each old `focus_N` key to `focus_(N-1)` to keep targeting the same pane position. For example, rename `focus_1` to `focus_0` and `focus_10` to `focus_9`. `focus_10` is no longer accepted.
- Session renaming requires a backend started with this version. Existing older backends report `RenameUnsupportedByBackend`; sessions created with the updated program support the command.
- Existing configuration files retain their contents. An omitted `panes.focused_border_color` uses the new default; an explicitly configured color remains in effect.

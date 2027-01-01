import argparse
import codecs
import hashlib
import json
import os
from pathlib import Path
import select
import shlex
import shutil
import statistics
import subprocess
import time

from conftest import BINARY, ROOT, SessionEnvironment


def distribution(values):
    return {"median_ms": statistics.median(values),
            "p95_ms": statistics.quantiles(values, n=100, method="inclusive")[94],
            "samples_ms": values}


def drag_payload(current, target, reports, y, button):
    positions = []
    for i in range(reports - 1):
        offset = 15 - abs(15 - (i + 1) % 30)
        positions.append(current + offset if target > current else current - offset)
    positions.append(target)
    return "".join(f"\x1b[<{button + 32};{x};{y}M" for x in positions).encode()


def pane_widths(target, panes):
    return [target - 2 if n in (0, 3) else 198 - target for n in range(panes)]


def measure(samples, history, panes, plain, reports, workspace=False, all_sessions=False):
    if history:
        subprocess.run(["git", "rev-parse", "--verify", "v0.22.0^{commit}"], cwd=ROOT,
                       check=True, stdout=subprocess.DEVNULL)
    sessions = SessionEnvironment()
    terminals = []
    try:
        config = sessions.home / ".config/imx/config.toml"
        config.parent.mkdir(parents=True)
        config.write_text("[panes]\nmouse = true\n")
        codex = shutil.which("codex")
        assert codex, "Install Codex CLI to run this benchmark"
        sessions.environment.pop("OPENAI_API_KEY", None)
        sessions.environment.pop("CODEX_API_KEY", None)
        if workspace:
            from test_workspaces import spawn_workspace
            child = spawn_workspace(sessions, rows=60, cols=200)
            child.expect_prompt()
        else:
            child = sessions.spawn(rows=60, cols=200)
        child.send("\x1bd")
        child.expect_screen("1: shell")
        if panes == 4:
            child.send("\x1bD")
            child.expect_screen("2: shell")
            child.send("\x1b0\x1bD")
            child.expect_screen("3: shell")
        if all_sessions or workspace:
            for number in range(0 if workspace else 1, panes):
                child.send(f"\x1b{number}")
                child.sendline(f"imx attach bench-{number}")
                child.expect_screen(f"{number}: bench-{number}")
        if plain:
            child.send("\x1b0\x1b\\")
            child.expect_screen("0: shell")
        for number in range(panes):
            child.send(f"\x1b{number}")
            tty = sessions.path / f"tty-{number}"
            home = sessions.home / f"codex-{number}"
            home.mkdir()
            launch = shlex.join(["env", f"CODEX_HOME={home}", codex, "--no-daemon", "--no-alt-screen",
                                 "-c", "check_for_update_on_startup=false"])
            fill = f"git -C {shlex.quote(str(ROOT))} log -p --color=always v0.22.0 | head -n {history}; " if history else ""
            child.sendline(f"tty > {tty.name}; {fill}exec {launch}")
            child.wait_screen(lambda: tty.exists() and tty.stat().st_size > 0)
            terminals.append(os.open(tty.read_text().strip(), os.O_RDONLY | os.O_NOCTTY))
        child.wait_screen(lambda: sum(row.count("Sign in with ChatGPT") for row in child.screen.display) == panes, timeout=30)

        if workspace:
            child.wait_screen(lambda: "[dev]" in child.screen.display[-1])
            assert len(sessions.sessions()) == panes
        fd = child.child_fd
        decoder = codecs.getincrementaldecoder("utf-8")()
        screen = child.screen
        y = 30 if panes == 4 else 8
        end = 101 if reports == 1 else 116
        # 四窗格交点按住 Alt 拖动，让上下两排同时调整宽度。
        button = 8 if panes == 4 else 0
        moves = [(target, drag_payload(current, target, reports, y, button), pane_widths(target, panes))
                 for current, target in ((100, end), (end, 100))]
        os.set_blocking(fd, False)
        os.write(fd, f"\x1b[<{button};100;{y}M".encode())
        times = []
        sizes = []
        # 连续拖动和单次移动分开测量，轮询 PTY 尺寸的时间不会计入画面延迟。
        for step in range(samples * 2):
            isolated = step >= samples
            if isolated:
                time.sleep(0.06)
                while select.select([fd], [], [], 0)[0]:
                    child.stream.feed(decoder.decode(os.read(fd, 65536)))
            target, payload, expected = moves[step % 2]
            assert screen.buffer[0][target].data != "┌"
            start = time.perf_counter_ns()
            sent = os.write(fd, payload)
            while sent < len(payload):
                assert select.select([], [fd], [], 10)[1]
                sent += os.write(fd, payload[sent:])
                assert time.perf_counter_ns() - start < 10_000_000_000
            if isolated:
                while [os.get_terminal_size(tty).columns for tty in terminals] != expected:
                    assert time.perf_counter_ns() - start < 2_000_000_000
                sizes.append((time.perf_counter_ns() - start) / 1_000_000)
            frame = bytearray()
            while True:
                assert select.select([fd], [], [], 10)[0]
                data = os.read(fd, 65536)
                received = time.perf_counter_ns()
                assert data and received - start < 10_000_000_000
                frame.extend(data)
                if b"\x1b[?2026l" not in frame:
                    continue
                child.stream.feed(decoder.decode(frame))
                frame.clear()
                # 工作区名称覆盖底部交点。四窗格用下排的上边框确认两排都已更新。
                bottom = screen.buffer[30][target].data == "┌" if panes == 4 and (workspace or all_sessions) else (
                    "[dev]" in screen.display[-1] if workspace else screen.buffer[59][target].data == "└")
                if (screen.buffer[0][target].data == "┌" and bottom
                        and (2026 << 5) not in screen.mode):
                    break
            if not isolated:
                times.append((received - start) / 1_000_000)
        os.write(fd, f"\x1b[<{button};99;{y}m".encode())
        sessions.wait(lambda: [os.get_terminal_size(tty).columns for tty in terminals] == pane_widths(99, panes))
        return {"border": distribution(times), "pty": distribution(sizes)}
    finally:
        for tty in terminals:
            os.close(tty)
        sessions.cleanup()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--samples", type=int, default=30)
    parser.add_argument("--history-lines", type=int, default=2000)
    parser.add_argument("--panes", type=int, choices=(2, 4), default=4)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--workspace", action="store_true", help="Run inside a named workspace")
    mode.add_argument("--all-sessions", action="store_true", help="Attach every pane to an independent session")
    mode.add_argument("--plain", action="store_true", help="Detach the first pane before launching Codex")
    parser.add_argument("--reports", type=int, default=1)
    parser.add_argument("--report", type=Path, required=True)
    args = parser.parse_args()
    if args.samples < 2 or args.samples % 2 or args.history_lines < 0 or not 1 <= args.reports <= 8192:
        parser.error("samples must be even and at least 2, history-lines nonnegative and reports in 1..8192")
    result = measure(args.samples, args.history_lines, args.panes, args.plain, args.reports, args.workspace, args.all_sessions)
    result.update(binary=str(BINARY), sha256=hashlib.sha256(BINARY.read_bytes()).hexdigest(),
                  codex=subprocess.check_output(["codex", "--version"], text=True).strip(),
                  history_lines=args.history_lines, panes=args.panes, plain=args.plain, reports=args.reports,
                  workspace=args.workspace, all_sessions=args.all_sessions)
    args.report.write_text(json.dumps(result, indent=2) + "\n")
    for metric in ("border", "pty"):
        print(f"{metric}, {args.panes} panes, {args.history_lines} lines: median {result[metric]['median_ms']:.3f} ms, "
              f"p95 {result[metric]['p95_ms']:.3f} ms")

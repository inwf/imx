import argparse
import codecs
import hashlib
import json
import os
from pathlib import Path
import select
import statistics
import time

from conftest import BINARY, SessionEnvironment


def measure(count, history):
    sessions = SessionEnvironment()
    try:
        child = sessions.spawn(rows=40, cols=160)
        child.send("\x1bd")
        child.expect_screen("1: shell")
        child.expect_prompt()
        fill = f"printf '%06d %080d\\n' {{1..{history * 2}}}; " if history else ""
        child.sendline("stty -echo; PS1=''; PROMPT_COMMAND=; tty > zoom-tty; " + fill + "printf 'ZOOM_%s\\n' READY")
        child.expect_screen("ZOOM_READY")
        decoder = codecs.getincrementaldecoder("utf8")()
        fd = child.child_fd
        samples = {"zoom": [], "restore": []}
        for iteration in range(2 * count):
            zoom = iteration % 2 == 0
            started = time.perf_counter_ns()
            assert os.write(fd, b"\x1bz") == 2
            chunk = bytearray()
            while True:
                assert select.select([fd], [], [], 5)[0], (iteration, child.screen.display)
                data = os.read(fd, 65536)
                received = time.perf_counter_ns()
                assert data and received - started < 5_000_000_000
                chunk.extend(data)
                if b"\x1b[?2026l" not in chunk:
                    continue
                child.stream.feed(decoder.decode(chunk))
                chunk.clear()
                screen = child.screen
                left = 0 if zoom else 80
                if (screen.buffer[0][left].data == ("╔" if zoom else "┌")
                        and screen.buffer[39][159].data == ("╝" if zoom else "┘")
                        and "1: shell" in screen.display[0][left:]
                        and (2026 << 5) not in screen.mode
                        and any("ZOOM_READY" in row[left:] for row in screen.display)):
                    break
            samples["zoom" if zoom else "restore"].append((received - started) / 1_000_000)
            tty = os.open((sessions.path / "zoom-tty").read_text().strip(), os.O_RDONLY | os.O_NOCTTY)
            try:
                assert os.get_terminal_size(tty) == (158 if zoom else 78, 38)
            finally:
                os.close(tty)
        return samples
    finally:
        sessions.cleanup()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--samples", type=int, default=30)
    parser.add_argument("--report", required=True, type=Path)
    args = parser.parse_args()
    if args.samples < 2:
        parser.error("samples must be at least 2")
    result = {"binary": str(BINARY), "sha256": hashlib.sha256(BINARY.read_bytes()).hexdigest(), "samples_ms": {}}
    for history in (0, 1000):
        timings = measure(args.samples, history)
        result["samples_ms"][history] = timings
        for action, values in timings.items():
            p95 = statistics.quantiles(values, n=100, method="inclusive")[94]
            print(f"{history} lines, {action}: median {statistics.median(values):.3f} ms, p95 {p95:.3f} ms", flush=True)
    args.report.write_text(json.dumps(result, indent=2) + "\n")

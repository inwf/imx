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


def measure(samples, history_lines):
    sessions = SessionEnvironment()
    try:
        config = sessions.home / ".config/imx/config.toml"
        config.parent.mkdir(parents=True)
        config.write_text("[panes]\nmouse = true\n")
        child = sessions.spawn(rows=30, cols=100)
        child.send("\x1bd")
        child.expect_screen("1: shell")
        child.expect_prompt()
        child.sendline(f"stty -echo; printf '%06d %080d\\n' {{1..{2 * history_lines}}}; printf 'RESIZE_%s\\n' READY")
        child.expect_screen("RESIZE_READY")
        fd = child.child_fd
        decoder = codecs.getincrementaldecoder("utf-8")()
        screen = child.screen
        current = 50
        os.write(fd, b"\x1b[<0;50;8M")
        results = {}
        for count in (1, 16, 256):
            times = []
            for iteration in range(samples):
                target = (51 if count == 1 else 66) if iteration % 2 == 0 else 50
                direction = 1 if target > current else -1
                # 积压测试在两端之间来回移动，最后一个坐标才到达目标列。
                span = abs(target - current)
                positions = []
                for index in range(count - 1):
                    step = (index + 1) % (2 * (span - 1))
                    positions.append(current + direction * min(step, 2 * (span - 1) - step))
                positions.append(target)
                payload = "".join(f"\x1b[<32;{x};8M" for x in positions).encode()
                assert screen.buffer[0][target].data != "┌"
                start = time.perf_counter_ns()
                assert os.write(fd, payload) == len(payload)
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
                    if (screen.buffer[0][target].data == "┌" and screen.buffer[29][target].data == "└"
                            and (2026 << 5) not in screen.mode):
                        break
                times.append((received - start) / 1_000_000)
                current = target
            results[count] = {"median_ms": statistics.median(times),
                              "p95_ms": statistics.quantiles(times, n=100, method="inclusive")[94],
                              "samples_ms": times}
        child.sendline("stty size > resize-dimensions")
        dimensions = sessions.path / "resize-dimensions"
        sessions.wait(lambda: dimensions.exists() and dimensions.read_text() == "28 48\n")
        os.write(fd, f"\x1b[<0;{current};8m".encode())
        return results
    finally:
        sessions.cleanup()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--samples", type=int, default=30)
    parser.add_argument("--history-lines", type=int, default=1000)
    parser.add_argument("--report", type=Path, required=True)
    args = parser.parse_args()
    if args.samples < 2 or args.samples % 2 or args.history_lines < 1:
        parser.error("samples must be even and at least 2, and history-lines must be positive")
    results = measure(args.samples, args.history_lines)
    args.report.write_text(json.dumps({"binary": str(BINARY), "sha256": hashlib.sha256(BINARY.read_bytes()).hexdigest(),
                                      "history_lines": args.history_lines, "results": results}, indent=2) + "\n")
    for count, distribution in results.items():
        print(f"{count} reports: median {distribution['median_ms']:.3f} ms, p95 {distribution['p95_ms']:.3f} ms")

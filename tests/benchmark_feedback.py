import argparse
import codecs
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import select
import statistics
import time

from conftest import BINARY, SessionEnvironment
from test_select import selector


def measure(count):
    sessions = SessionEnvironment()
    try:
        child = sessions.spawn(rows=24, cols=80)
        child.sendline("stty echo; PS1='LAT> '")
        child.expect_prompt("LAT> ")
        screen = child.screen
        fd = child.child_fd
        decoder = codecs.getincrementaldecoder("utf-8")()

        def timed(key, visible):
            assert not visible()
            started = time.perf_counter_ns()
            os.write(fd, key)
            while True:
                assert select.select([fd], [], [], 3)[0], screen.display
                data = os.read(fd, 65536)
                received = time.perf_counter_ns()
                assert data
                child.stream.feed(decoder.decode(data))
                if visible() and (2026 << 5) not in screen.mode:
                    return (received - started) / 1_000_000
                assert received - started < 3_000_000_000, screen.display

        x, y = screen.cursor.x, screen.cursor.y
        samples = {}
        for name, delay in (("typing", 0), ("after_idle", 0.05)):
            values = []
            for index in range(count):
                insert = index % 2 == 0
                if delay:
                    time.sleep(delay)
                values.append(timed(b"x" if insert else b"\x7f", lambda: (
                    screen.buffer[y][x].data == ("x" if insert else " ")
                    and screen.cursor.x == x + int(insert) and screen.cursor.y == y)))
            samples[name] = values

        child.send("\x1bd")
        child.expect_screen("1: shell")
        child.expect_prompt()
        columns = [screen.display[0].index(f" {number}: ") + 1 for number in (0, 1)]
        values = []
        for index in range(count):
            target = index % 2
            values.append(timed(f"\x1b{target}".encode(), lambda: (
                screen.buffer[0][columns[target]].bold and not screen.buffer[0][columns[1 - target]].bold)))
        samples["focus"] = values
        child.sendline("while :; do printf '\\rBUSY%06d' \"$((++n))\"; sleep 0.005; done")
        child.wait_screen(lambda: any(re.search(r"BUSY\d{6}", line) for line in screen.display))
        timed(b"\x1b0", lambda: screen.buffer[0][columns[0]].bold)
        x, y = screen.cursor.x, screen.cursor.y
        values = []
        for index in range(count):
            insert = index % 2 == 0
            values.append(timed(b"x" if insert else b"\x7f", lambda: (
                screen.buffer[y][x].data == ("x" if insert else " ")
                and screen.cursor.x == x + int(insert) and screen.cursor.y == y)))
        samples["typing_with_background_output"] = values
        child.send("\x1b1")
        child.sendcontrol("c")
        child.expect_prompt()
        for name, label in (("alpha", "ALPHA"), ("beta", "BRAVO")):
            writer = sessions.spawn(name)
            sessions.command(writer, f"printf '\\033[2J\\033[H{label}\\n'")
        picker = selector(sessions, rows=24, cols=80)
        picker.visible("ALPHA")
        child = picker.child
        screen = child.screen
        fd = child.child_fd
        decoder = codecs.getincrementaldecoder("utf-8")()
        y, row = next((i, row) for i, row in enumerate(screen.display) if "ALPHA" in row)
        x = row.index("ALPHA")
        values = []
        for index in range(count):
            forward = index % 2 == 0
            label = "BRAVO" if forward else "ALPHA"
            values.append(timed(b"j" if forward else b"k", lambda: (
                "".join(screen.buffer[y][x+i].data for i in range(len(label))) == label)))
        samples["switch_preview"] = values
        return {name: {"median_ms": statistics.median(values),
                       "p95_ms": statistics.quantiles(values, n=100, method="inclusive")[94],
                       "samples_ms": values} for name, values in samples.items()}
    finally:
        sessions.cleanup()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--samples", type=int, default=120)
    parser.add_argument("--report", type=Path, required=True)
    args = parser.parse_args()
    if args.samples < 2 or args.samples % 2:
        parser.error("--samples must be even and at least 2")
    result = {"kernel": platform.release(), "binary": str(BINARY),
              "sha256": hashlib.sha256(BINARY.read_bytes()).hexdigest(), "results": measure(args.samples)}
    args.report.write_text(json.dumps(result, indent=2) + "\n")
    for name, values in result["results"].items():
        print(f"{name}: median {values['median_ms']:.3f} ms, p95 {values['p95_ms']:.3f} ms")

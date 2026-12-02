"""Collect latency and complete PS statistics for the DDR descriptor-ring firmware."""
import argparse
import csv
from datetime import datetime
import json
from pathlib import Path
from queue import Empty, Queue
import re
import socket
import struct
import subprocess
from threading import Event, Thread
from time import perf_counter, sleep
from PIL import Image
import serial

PC_DIR = Path(__file__).resolve().parents[2]
STAT_FIELDS = ("rx_us", "pl_us", "qmax", "qfull", "errmem", "retry", "desc", "hold_max_us", "axierr")
TIMING = re.compile(
    rb"rx=(\d+) us, pl=(\d+) us, qmax=(\d+), qfull=(\d+), errmem=(\d+), "
    rb"retry=(\d+), desc=(\d+), hold_max=(\d+) us, axierr=(\d+)")
EXPECTED = {"test_1.png": 7, "test_2.png": 2, "test_3.png": 1}


def parse_timing(line):
    """Reject old rx/pl-only logs and report PS frame errors promptly."""
    match = TIMING.search(line)
    if match:
        return dict(zip(STAT_FIELDS, map(int, match.groups())))
    if b"frame_error:" in line or b"rx=" in line:
        raise RuntimeError("PS error or incompatible firmware: " + line.decode(errors="replace").strip())
    return None


def receive_timing(uart, timings, stop):
    try:
        while not stop.is_set():
            stats = parse_timing(uart.readline())
            if stats is not None:
                timings.put(stats)
    except Exception as error:
        timings.put(error)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ip", default="10.4.162.19")
    parser.add_argument("--port", type=int, default=6001)
    parser.add_argument("--uart", default="COM4")
    parser.add_argument("--baud", type=int, default=115200)
    parser.add_argument("--trials", type=int, default=100)
    parser.add_argument("--timeout", type=float, default=30)
    parser.add_argument("--firmware-commit", default="unverified")
    parser.add_argument("--output", type=Path, help="New directory; existing data is never overwritten")
    parser.add_argument("images", nargs="*", type=Path,
                        default=[PC_DIR / "test_dataset" / f"test_{n}.png" for n in (1, 2, 3)])
    args = parser.parse_args()
    if args.trials < 1 or args.timeout <= 0:
        parser.error("trials and timeout must be positive")
    packets = []
    for path in args.images:
        with Image.open(path) as image:
            if not (28 <= image.width <= 1920 and 28 <= image.height <= 1080):
                parser.error(f"Unsupported image size: {path}")
            packets.append((path, b"RGB8" + struct.pack("<II", *image.size) + image.convert("RGB").tobytes()))
    output = args.output or Path(__file__).with_name("results") / datetime.now().strftime("%Y%m%d_%H%M%S_%f")
    try:
        output.mkdir(parents=True, exist_ok=False)
    except FileExistsError:
        parser.error(f"Output already exists; refusing to overwrite: {output}")
    revision = subprocess.run(["git", "-C", str(Path(__file__).resolve().parents[6]), "rev-parse", "HEAD"],
                              capture_output=True, text=True, check=True).stdout.strip()
    metadata = dict(started_at=datetime.now().astimezone().isoformat(),
                    implementation="ddr_descriptor_ring", pc_commit=revision,
                    firmware_commit=args.firmware_commit, ip=args.ip, port=args.port,
                    uart=args.uart, baud=args.baud, trials_per_image=args.trials,
                    images=[str(p.resolve()) for p in args.images], status="running")
    metadata["pc_dirty"] = bool(subprocess.run(
        ["git", "-C", str(Path(__file__).resolve().parents[6]), "status", "--porcelain", "--untracked-files=no"],
        capture_output=True, text=True, check=True).stdout.strip())
    metadata["completed_frames"] = 0
    (output / "run.json").write_text(json.dumps(metadata, ensure_ascii=False, indent=2), encoding="utf-8")
    timings, stop = Queue(), Event()
    completed = 0
    try:
        with serial.Serial(args.uart, args.baud, timeout=1) as uart:
            uart.reset_input_buffer()
            worker = Thread(target=receive_timing, args=(uart, timings, stop))
            worker.start()
            try:
                with socket.create_connection((args.ip, args.port), timeout=args.timeout) as conn, \
                        (output / "delay.csv").open("x", newline="", encoding="utf-8") as delay:
                    writer = csv.DictWriter(delay, fieldnames=("image", "trial", "result", "expected", "pc_us") + STAT_FIELDS)
                    writer.writeheader()
                    for index, (path, packet) in enumerate(packets):
                        if index:
                            sleep(1)
                        for trial in range(1, args.trials + 1):
                            start = perf_counter()
                            conn.sendall(packet)
                            result = conn.recv(1)
                            pc_us = round((perf_counter() - start) * 1_000_000)
                            if not result:
                                raise ConnectionError("PS closed the TCP connection")
                            try:
                                stats = timings.get(timeout=args.timeout)
                            except Empty as error:
                                raise TimeoutError("No complete PS statistics; check UART and firmware") from error
                            if isinstance(stats, Exception):
                                raise stats
                            writer.writerow(dict(image=path.name, trial=trial, result=result[0],
                                                 expected=EXPECTED.get(path.name, ""), pc_us=pc_us, **stats))
                            delay.flush()
                            completed += 1
                            if stats["axierr"] or stats["qmax"] > 256 or (path.name in EXPECTED and result[0] != EXPECTED[path.name]):
                                raise RuntimeError(f"Frame failed: {path.name}, class={result[0]}, axierr={stats['axierr']}")
                            print(f"{path.name} [{trial}/{args.trials}]: class={result[0]}, pc={pc_us} us")
            finally:
                stop.set()
                worker.join()
        metadata["status"] = "passed"
    except KeyboardInterrupt:
        metadata["status"] = "interrupted"
        raise
    except Exception as error:
        metadata.update(status="failed", error=str(error))
        raise
    finally:
        metadata["completed_frames"] = completed
        (output / "run.json").write_text(json.dumps(metadata, ensure_ascii=False, indent=2), encoding="utf-8")
        print(f"Results: {output.resolve()}")


if __name__ == "__main__":
    main()

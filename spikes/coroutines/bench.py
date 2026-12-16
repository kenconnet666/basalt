"""比较有栈、无栈和线程。先构建再计时，不设跨机器的速度门槛。"""
import argparse
from collections import defaultdict
import csv
import ctypes
import os
from pathlib import Path
import re
import statistics
import subprocess
import sys
import tempfile
import threading

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
WINDOWS = os.name == "nt"


def memory(process):
    """驻留集之外，Windows 取私有提交量，Linux 取虚拟地址空间。两者不能横向比较。"""
    if WINDOWS:
        class Counters(ctypes.Structure):
            _fields_ = [("size", ctypes.c_uint32), ("faults", ctypes.c_uint32)] + [
                (name, ctypes.c_size_t) for name in
                "peak_rss rss peak_paged paged peak_nonpaged nonpaged pagefile peak_pagefile private".split()]

        counters = Counters()
        counters.size = ctypes.sizeof(counters)
        ok = ctypes.windll.psapi.GetProcessMemoryInfo(ctypes.c_void_p(int(process._handle)),
                                                      ctypes.byref(counters), counters.size)
        if not ok:
            raise ctypes.WinError()
        return counters.rss, counters.private
    proc = Path("/proc") / str(process.pid)

    def read(file, field):
        text = (proc / file).read_text()
        return int(re.search(rf"^{field}:\s+(\d+)", text, re.M)[1]) * 1024
    return read("smaps_rollup", "Rss"), read("status", "VmSize")


def measure_memory(exe, mode):
    # 由子进程在明确的生命周期边界暂停。避免定时采样错过峰值，或把等待采样算进计时。
    with subprocess.Popen([exe, mode, "memory"], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
        timer = threading.Timer(60, child.kill)
        timer.start()
        try:
            values = {}
            for label in ("baseline", "held", "drained", "closed"):
                line = child.stdout.readline().decode().strip()
                if line != label:
                    raise RuntimeError(f"expected {label}, got {line}")
                values[label] = memory(child)
                child.stdin.write(b"x")
                child.stdin.flush()
            if child.wait() != 0:
                raise RuntimeError("memory probe failed")
            return values
        finally:
            timer.cancel()
            if child.poll() is None:
                child.kill()


def measure(exe, *args):
    result = subprocess.run([exe, *args], capture_output=True, text=True, timeout=120)
    if result.returncode:
        raise RuntimeError(f"{exe} {args}: {result.stderr[-1200:]}")
    return [list(map(int, line.split()[2:])) for line in result.stdout.splitlines()]


def build(compiler, out, std):
    out.mkdir()
    env = dict(os.environ, BASALT_DAEMON="0", BASALT_HOME=str(ROOT), BASALT_STD=str(std / "core"))
    exes = []
    for name in ("scheduling", "echo"):
        exe = out / (name + (".exe" if WINDOWS else ""))
        subprocess.run([compiler, "build", HERE / (name + ".bsl"), "--release",
                        f"--out-dir={out}/obj", "-o", exe], cwd=ROOT, env=env, check=True, timeout=180)
        exes.append(exe)
    return exes


def sample(exes, record):
    scheduling, echo = exes
    switch = measure(scheduling, "switch")
    if len(switch) != 10:
        raise RuntimeError("missing coroutine measurements")
    for row in switch[1:]:
        for i, mode in enumerate(("task", "fiber")):
            record("roundtrip", mode, "ns", row[i] / 1_000_000)
            record("create_run_free", mode, "ns", row[i+2] / 10_000)
        record("create_run_free", "thread", "ns", row[4] / 128)
        record("32x1_5ms", "thread", "ms", row[5] / 1_000_000)
    for mode in ("task", "fiber", "small"):
        timers = measure(scheduling, mode)
        if len(timers) != 10:
            raise RuntimeError("missing timer measurements")
        for i, row in enumerate(timers):
            for j, metric in enumerate(("256x8_0ms", "32x1_5ms", "1024x1_5ms")):
                record(("first_" if i == 0 else "") + metric, mode, "ms", row[j] / 1_000_000)
        for _ in range(5):
            data = measure_memory(scheduling, mode)
            for state in ("held", "drained", "closed"):
                for j, metric in enumerate(("resident", "private_commit" if WINDOWS else "virtual")):
                    value = data[state][j] - data["baseline"][j]
                    record(f"{state}_{metric}", mode, "MiB", value / (1024 * 1024))
    tcp = measure(echo)
    if len(tcp) != 12:
        raise RuntimeError("missing TCP measurements")
    for row in tcp[2:]:
        record("tcp_4096", "task", "ms", row[0] / 1_000_000)
        record("tcp_4096", "fiber", "ms", row[1] / 1_000_000)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compiler", type=Path)
    parser.add_argument("--baseline-std", type=Path, help="对照版本的 std 目录，两版使用同一编译器")
    parser.add_argument("--csv", type=Path)
    args = parser.parse_args()
    if sys.platform not in ("win32", "linux"):
        parser.error("memory sampling requires Windows or Linux")
    if args.baseline_std and not (args.baseline_std / "core/index.bsl").is_file():
        parser.error("invalid baseline std directory")
    data = defaultdict(list)
    with tempfile.TemporaryDirectory(prefix="basalt-co-") as work:
        compiler = args.compiler.resolve()
        versions = {}
        if args.baseline_std:
            versions["before"] = build(compiler, Path(work) / "before", args.baseline_std.resolve())
        versions["current"] = build(compiler, Path(work) / "current", ROOT / "std")
        # 交替顺序，以同一份可执行文件跑两轮，降低后台负载和冷热顺序造成的偏差。
        for label in [*versions, *reversed(versions)]:
            print(f"measuring {label}", flush=True)
            sample(versions[label], lambda metric, mode, unit, v: data[label, metric, mode, unit].append(v))
    print("task = stackless, fiber = stackful (evented 256 KiB), small = evented 32 KiB")
    for key, values in sorted(data.items()):
        print(*key, f"median={statistics.median(values):.4f}", f"n={len(values)}")
    if args.csv:
        with args.csv.open("w", encoding="utf-8", newline="") as file:
            writer = csv.writer(file)
            writer.writerow(["platform", "version", "metric", "mode", "unit", "sample", "value"])
            for key, values in data.items():
                for i, value in enumerate(values, 1):
                    writer.writerow([sys.platform, *key, i, value])


if __name__ == "__main__":
    main()
